import { createLogger } from "../logger.js";
import { safeErrorMessage } from "../log-utils.js";
import { fitPushBody } from "../push/envelope.js";
import type { PushNotification, PushSender } from "../push/push-sender.js";
import type { DeviceRecord } from "../types.js";
import type { VaultApprovalPayload } from "../types/vault.js";
import type { VaultPendingApprovalSummary } from "./approvals.js";
import type { VaultBrokerStatus } from "./types.js";

const log = createLogger({ base: { component: "vault_push" } });

/** Default broker poll interval for credential changes and pending approvals. */
export const VAULT_PUSH_POLL_INTERVAL_MS = 10_000;
/** Shortest gap between alert polls for one provider (matches SessionPushNotifier). */
export const VAULT_PUSH_COOLDOWN_MS = 60_000;
/** Maximum individual vault alerts sent in one poll before folding excess into a single summary. */
export const VAULT_PUSH_MAX_ALERTS_PER_POLL = 3;
const VAULT_SUMMARY_PROVIDER_ID = "summary";
const VALID_PROVIDER_ID_PATTERN = /^[a-z0-9._-]{1,80}$/;

export interface VaultPushBrokerClient {
  status(): Promise<VaultBrokerStatus>;
  approvals(): Promise<VaultPendingApprovalSummary[]>;
}

export interface VaultPushStorage {
  listDevices(): DeviceRecord[];
}

export interface VaultPushNotifierOptions {
  pollIntervalMs?: number;
  cooldownMs?: number;
  maxAlertsPerPoll?: number;
  now?: () => number;
}

type VaultAlertKind = "put" | "delete" | "approval_waiting";

interface VaultAlert {
  providerId: string;
  kind: VaultAlertKind;
}

function sanitizeProviderId(
  value: string | undefined,
  knownProviders?: ReadonlySet<string>,
): string {
  if (typeof value !== "string") return "unknown";
  const trimmed = value.trim();
  if (!VALID_PROVIDER_ID_PATTERN.test(trimmed)) return "unknown";
  if (knownProviders && knownProviders.size > 0 && !knownProviders.has(trimmed)) {
    return "unknown";
  }
  return trimmed;
}

/**
 * Extracts only the provider id from a broker-written approval payload.
 * Never reads key suffixes, account names, origins, headers, or other row values.
 */
export function providerIdFromApprovalPayload(
  payloadB64: string,
  knownProviders?: ReadonlySet<string>,
): string {
  try {
    const raw = Buffer.from(payloadB64, "base64").toString("utf8");
    const parsed = JSON.parse(raw) as Partial<VaultApprovalPayload>;
    if (
      parsed.v !== 1 ||
      parsed.type !== "oppi-vault-approval" ||
      !Array.isArray(parsed.display?.rows)
    ) {
      return "unknown";
    }
    const providerRow = parsed.display.rows.find(
      (row) => row?.label === "Provider" && typeof row.value === "string",
    );
    return sanitizeProviderId(providerRow?.value, knownProviders);
  } catch {
    return "unknown";
  }
}

function vaultAlertBody(providerId: string, kind: VaultAlertKind): string {
  switch (kind) {
    case "put":
      return `${providerId}: credential stored.`;
    case "delete":
      return `${providerId}: credential removed.`;
    case "approval_waiting":
      return `${providerId}: approval waiting.`;
  }
}

function vaultSummaryBody(excessCount: number): string {
  return excessCount === 1 ? "1 more vault change." : `${excessCount} more vault changes.`;
}

type VaultChangedNotification = Extract<PushNotification, { event: "vault_changed" }>;

function buildVaultNotification(providerId: string, bodyText: string): VaultChangedNotification {
  const subject = {
    event: "vault_changed" as const,
    providerId,
    title: "Credential Vault",
  };
  const body = fitPushBody(subject, bodyText, "");
  return { ...subject, body };
}

/**
 * Polls the vault broker's non-secret status (`recentChanges`, `changeCount`) and pending
 * approvals list, sending sealed `vault_changed` push alerts to active paired devices registered
 * for it. Never receives or sends a credential value, and never attaches an approve action.
 */
export class VaultPushNotifier {
  private readonly pollIntervalMs: number;
  private readonly cooldownMs: number;
  private readonly maxAlertsPerPoll: number;
  private readonly now: () => number;
  private baselineSet = false;
  private lastBrokerStartId: string | undefined;
  private lastChangeCount = 0;
  private seenApprovalIds = new Set<string>();
  private readonly lastSentAt = new Map<string, number>();
  private readonly heldAlerts = new Map<string, VaultAlertKind>();
  private timer: ReturnType<typeof setInterval> | undefined;
  private inFlight: Promise<void> | undefined;
  private pendingRepoll = false;
  private stopped = false;

  constructor(
    private readonly broker: VaultPushBrokerClient,
    private readonly push: Pick<PushSender, "registrations" | "send" | "relays">,
    private readonly storage: VaultPushStorage,
    options: VaultPushNotifierOptions = {},
  ) {
    this.pollIntervalMs = Math.max(250, options.pollIntervalMs ?? VAULT_PUSH_POLL_INTERVAL_MS);
    this.cooldownMs = Math.max(0, options.cooldownMs ?? VAULT_PUSH_COOLDOWN_MS);
    this.maxAlertsPerPoll = Math.max(1, options.maxAlertsPerPoll ?? VAULT_PUSH_MAX_ALERTS_PER_POLL);
    this.now = options.now ?? Date.now;
  }

  /**
   * Captures the initial baseline from the broker without pushing historical changes, then
   * starts periodic polling. No-op when push mode is off.
   */
  async start(): Promise<void> {
    if (this.stopped || this.timer || !this.push.relays()) return;
    await this.poll();
    if (this.stopped) return;
    this.timer = setInterval(() => {
      void this.poll();
    }, this.pollIntervalMs);
    this.timer.unref();
  }

  stop(): void {
    this.stopped = true;
    this.pendingRepoll = false;
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = undefined;
    }
  }

  /** Trigger an immediate poll (for example right after a server-relayed vault write). */
  nudge(): void {
    if (this.stopped || !this.push.relays()) return;
    void this.poll();
  }

  /** Run one serialized poll pass; overlapping calls coalesce into a single follow-up pass. */
  poll(): Promise<void> {
    if (this.stopped || !this.push.relays()) return Promise.resolve();
    if (this.inFlight) {
      this.pendingRepoll = true;
      return this.inFlight;
    }
    const run = this.drainPolls().finally(() => {
      if (this.inFlight === run) this.inFlight = undefined;
    });
    this.inFlight = run;
    return run;
  }

  private async drainPolls(): Promise<void> {
    do {
      this.pendingRepoll = false;
      await this.pollOnce();
    } while (this.pendingRepoll && !this.stopped);
  }

  private async pollOnce(): Promise<void> {
    if (this.stopped || !this.push.relays()) return;
    let status: VaultBrokerStatus;
    try {
      status = await this.broker.status();
    } catch (error: unknown) {
      log.debug("vault.push_poll_status_failed", { error: safeErrorMessage(error) });
      return;
    }

    let approvals: VaultPendingApprovalSummary[] = [];
    if (status.pendingApprovalCount > 0) {
      try {
        approvals = await this.broker.approvals();
      } catch (error: unknown) {
        log.debug("vault.push_poll_approvals_failed", { error: safeErrorMessage(error) });
        return;
      }
    }

    const knownProviders = new Set(status.knownProviders);
    const alerts: VaultAlert[] = [];

    if (!this.baselineSet) {
      // Do not replay historical credential changes already present at server start,
      // but alert once on approvals already waiting for the owner.
      this.lastBrokerStartId = status.brokerStartId;
      this.lastChangeCount = status.changeCount;
      this.baselineSet = true;
    } else {
      const brokerRestarted =
        typeof status.brokerStartId === "string" &&
        status.brokerStartId.length > 0 &&
        this.lastBrokerStartId !== undefined &&
        status.brokerStartId !== this.lastBrokerStartId;
      if (brokerRestarted) {
        this.lastBrokerStartId = status.brokerStartId;
        this.lastChangeCount = 0;
        this.seenApprovalIds.clear();
      } else if (this.lastBrokerStartId === undefined && status.brokerStartId) {
        this.lastBrokerStartId = status.brokerStartId;
      }

      // Recent credential changes (newest first in broker status; send oldest-new first).
      const delta =
        brokerRestarted || status.changeCount < this.lastChangeCount
          ? status.changeCount
          : status.changeCount - this.lastChangeCount;
      this.lastChangeCount = status.changeCount;
      if (delta > 0) {
        const count = Math.min(delta, status.recentChanges.length);
        const added = status.recentChanges.slice(0, count).reverse();
        for (const change of added) {
          if (change.type !== "put" && change.type !== "delete") continue;
          alerts.push({
            providerId: sanitizeProviderId(change.providerId, knownProviders),
            kind: change.type,
          });
        }
      }
    }

    // Newly queued pending approvals (and approvals already pending at server start).
    if (approvals.length === 0) {
      this.seenApprovalIds.clear();
    } else {
      const currentIds = new Set(approvals.map((entry) => entry.id));
      const newApprovals = approvals.filter((entry) => !this.seenApprovalIds.has(entry.id));
      this.seenApprovalIds = currentIds;
      for (const approval of newApprovals) {
        alerts.push({
          providerId: providerIdFromApprovalPayload(approval.payloadB64, knownProviders),
          kind: "approval_waiting",
        });
      }
    }

    const coalesced = this.coalesceAlerts(alerts);
    if ((coalesced.length === 0 && this.heldAlerts.size === 0) || this.stopped) return;
    await this.sendAlerts(coalesced);
  }

  private coalesceAlerts(alerts: readonly VaultAlert[]): VaultAlert[] {
    if (alerts.length <= 1) return [...alerts];
    const byKey = new Map<string, VaultAlert>();
    for (const alert of alerts) {
      const key = `${alert.providerId}\0${alert.kind}`;
      byKey.delete(key);
      byKey.set(key, alert);
    }
    return [...byKey.values()];
  }

  private collapseLatestPerProvider(alerts: readonly VaultAlert[]): VaultAlert[] {
    const byProvider = new Map<string, VaultAlert>();
    for (const alert of alerts) {
      byProvider.delete(alert.providerId);
      byProvider.set(alert.providerId, alert);
    }
    return [...byProvider.values()];
  }

  private selectReadyAlerts(alerts: readonly VaultAlert[], now: number): VaultAlert[] {
    if (this.cooldownMs > 0) {
      for (const [providerId, at] of this.lastSentAt) {
        if (now - at >= this.cooldownMs) this.lastSentAt.delete(providerId);
      }
    } else {
      this.lastSentAt.clear();
    }

    const ready: VaultAlert[] = [];
    const newAlertProviders = new Set(alerts.map((alert) => alert.providerId));

    for (const [providerId, kind] of this.heldAlerts) {
      if (this.cooldownMs > 0 && this.lastSentAt.has(providerId)) continue;
      this.heldAlerts.delete(providerId);
      if (!newAlertProviders.has(providerId)) {
        ready.push({ providerId, kind });
      }
    }

    for (const alert of alerts) {
      if (this.cooldownMs > 0 && this.lastSentAt.has(alert.providerId)) {
        this.heldAlerts.set(alert.providerId, alert.kind);
        continue;
      }
      this.heldAlerts.delete(alert.providerId);
      ready.push(alert);
    }

    return ready;
  }

  private capPollAlerts(ready: readonly VaultAlert[]): {
    individual: VaultAlert[];
    excessProviders: string[];
  } {
    if (ready.length <= this.maxAlertsPerPoll) {
      return { individual: [...ready], excessProviders: [] };
    }
    const collapsed = this.collapseLatestPerProvider(ready);
    if (collapsed.length <= this.maxAlertsPerPoll) {
      return { individual: collapsed, excessProviders: [] };
    }
    const individual = collapsed.slice(0, this.maxAlertsPerPoll);
    const excessProviders = collapsed.slice(this.maxAlertsPerPoll).map((alert) => alert.providerId);
    return { individual, excessProviders };
  }

  private async sendAlerts(alerts: readonly VaultAlert[]): Promise<void> {
    const active = new Set(
      this.storage
        .listDevices()
        .filter((device) => device.revokedAt === undefined)
        .map((device) => device.id),
    );
    const registrations = this.push
      .registrations("vault_changed")
      .filter((entry) => active.has(entry.deviceId));
    if (registrations.length === 0) {
      this.heldAlerts.clear();
      return;
    }

    const now = this.now();
    const ready = this.selectReadyAlerts(alerts, now);
    if (ready.length === 0) return;

    const { individual, excessProviders } = this.capPollAlerts(ready);
    if (this.cooldownMs > 0) {
      for (const alert of individual) {
        this.lastSentAt.set(alert.providerId, now);
      }
      for (const providerId of excessProviders) {
        this.lastSentAt.set(providerId, now);
      }
    }

    const notifications: VaultChangedNotification[] = individual.map((alert) =>
      buildVaultNotification(alert.providerId, vaultAlertBody(alert.providerId, alert.kind)),
    );
    if (excessProviders.length > 0) {
      notifications.push(
        buildVaultNotification(VAULT_SUMMARY_PROVIDER_ID, vaultSummaryBody(excessProviders.length)),
      );
    }

    for (const notification of notifications) {
      if (this.stopped) return;
      await Promise.all(
        registrations.map((registration) =>
          this.push.send(registration, notification).catch((error: unknown) => {
            log.warn("push.vault_changed_failed", {
              providerId: notification.providerId,
              device: registration.deviceId,
              error: safeErrorMessage(error),
            });
          }),
        ),
      );
    }
  }
}
