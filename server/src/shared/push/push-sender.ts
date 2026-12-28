/**
 * Seals one notification per paired device and hands it to the relay
 * (protocol/push/spec.md §5). A device without a push registration gets nothing: there is
 * no plaintext path.
 */

import { createHash, createHmac, type KeyObject } from "node:crypto";
import type { EventLog } from "../event-log.js";
import type { PushConfig, PushEvent, PushRegistration } from "../types.js";
import {
  type PushPlaintext,
  type PushSubject,
  type SealedPushEnvelope,
  sealPushEnvelope,
} from "./envelope.js";
import { xwingSealUnavailable } from "./hpke.js";
import { type PushSealSuite, pushSealSuitesFor } from "./suites.js";
import {
  type LiveActivityPush,
  type LiveActivitySendResult,
  RelayClient,
  type RelaySendResult,
} from "./relay-client.js";

/** What a push was, as the metric names it. */
type PushNotificationKind = PushEvent | `live_activity_${LiveActivityPush["event"]}`;

/** Where the outcome of each push is counted: in the server, its telemetry. */
export interface PushMetrics {
  /** A property, not a method, so TypeScript compares its parameters strictly. */
  record: (
    name: "server.push",
    fields: { send_ms?: number },
    tags: {
      result: (RelaySendResult | LiveActivitySendResult)["status"] | "failed" | "throttled";
      notification: PushNotificationKind;
      suite?: PushSealSuite;
    },
  ) => void;
}

/** Alerts expire at the relay's maximum TTL. */
const PUSH_TTL_SECONDS = 3600;

/**
 * After a relay refuses an X-Wing envelope, how long the server seals 0x02 before trying 0x03
 * again. A relay older than suite 0x03 refuses its 2,306-character envelope (spec §3.2); a
 * self-hosted one may be updated at any time, and one refused try every 6 hours costs nothing.
 */
export const XWING_RELAY_RETRY_MS = 6 * 60 * 60 * 1000;

/** How a relay that predates suite 0x03 answers its envelope: wrong length, or unknown byte 0. */
function refusedEnvelopeShape(
  result: RelaySendResult | LiveActivitySendResult | { status: "failed" },
): result is { status: "rejected"; httpStatus: number; error?: string } {
  return (
    result.status === "rejected" &&
    ((result.httpStatus === 413 && result.error === "envelope_size") ||
      (result.httpStatus === 400 && result.error === "bad_envelope"))
  );
}

/**
 * Pushes one device may get from this server (protocol/push/spec.md §5), alerts and Live
 * Activity from one daily pool as at the relay, so the server stops asking before the relay
 * refuses. Live Activity starts and updates stop at `liveActivityPerDay`, leaving the rest to
 * alerts; a start needs two free slots (its own and its end's). Routine alerts stop at
 * `routinePerDay` and `routinePerMinute`; the rest is kept for alerts that wait on the user
 * (`blocked`, `pairing_approval`), so a busy day of failed runs, agent messages, and card
 * updates never hides an approval. An end is never refused for the day's `perDay` but has an
 * overdraft of `liveActivityEndOverdraft` more, as at the relay, so a failing end cannot
 * repeat all day; a card left up after its work finished stays wrong until Apple's 8 h limit.
 */
export const PUSH_DEVICE_BUDGET = {
  perDay: 100,
  routinePerDay: 90,
  liveActivityPerDay: 70,
  liveActivityEndOverdraft: 8,
  perMinute: 10,
  routinePerMinute: 8,
} as const;

type DeviceUsage = {
  /** UTC day `YYYY-MM-DD`, the relay's quota day. */
  day: string;
  /** Alerts and Live Activity pushes together. */
  dayCount: number;
  /** Alerts only; a Live Activity has no per-minute budget here (the notifier sends one a minute). */
  minuteStart: number;
  minuteCount: number;
  /** No alerts before this time: the relay answered 429 with Retry-After. */
  alertsPausedUntil: number;
  /** The same for a Live Activity start or update. */
  liveActivityPausedUntil: number;
  /** The same for an end, which the relay holds to a more generous daily limit. */
  endPausedUntil: number;
};

/**
 * In memory only: a restart starts a fresh budget, and the relay still enforces its own. An
 * alert counts when it is sent. A Live Activity push counts only once the relay has counted
 * it (it reached APNs, or the relay says the quota is full), so a relay that was unreachable
 * or refused before APNs costs nothing; the notifier sends one Live Activity push per device
 * at a time, so checking before and counting after cannot race. A `429` pauses only its own
 * kind: an update refused for the full day must not hold back an approval or the end that
 * removes the finished card.
 */
class DeviceBudget {
  private readonly usage = new Map<string, DeviceUsage>();

  takeAlert(deviceId: string, waitsOnUser: boolean, now: number): boolean {
    const usage = this.current(deviceId, now);
    if (now < usage.alertsPausedUntil) return false;
    if (now - usage.minuteStart >= 60_000) {
      usage.minuteStart = now;
      usage.minuteCount = 0;
    }
    const perDay = waitsOnUser ? PUSH_DEVICE_BUDGET.perDay : PUSH_DEVICE_BUDGET.routinePerDay;
    const perMinute = waitsOnUser
      ? PUSH_DEVICE_BUDGET.perMinute
      : PUSH_DEVICE_BUDGET.routinePerMinute;
    if (usage.dayCount >= perDay || usage.minuteCount >= perMinute) return false;
    usage.dayCount += 1;
    usage.minuteCount += 1;
    return true;
  }

  allowsLiveActivity(deviceId: string, event: LiveActivityPush["event"], now: number): boolean {
    const usage = this.current(deviceId, now);
    switch (event) {
      case "update":
        return (
          now >= usage.liveActivityPausedUntil &&
          usage.dayCount < PUSH_DEVICE_BUDGET.liveActivityPerDay
        );
      case "start":
        return (
          now >= usage.liveActivityPausedUntil &&
          usage.dayCount <= PUSH_DEVICE_BUDGET.liveActivityPerDay - 2
        );
      case "end":
        return (
          now >= usage.endPausedUntil &&
          usage.dayCount < PUSH_DEVICE_BUDGET.perDay + PUSH_DEVICE_BUDGET.liveActivityEndOverdraft
        );
    }
  }

  chargeLiveActivity(deviceId: string, now: number): void {
    this.current(deviceId, now).dayCount += 1;
  }

  pauseAlerts(deviceId: string, until: number): void {
    const usage = this.usage.get(deviceId);
    if (usage) usage.alertsPausedUntil = Math.max(usage.alertsPausedUntil, until);
  }

  pauseLiveActivity(deviceId: string, event: LiveActivityPush["event"], until: number): void {
    const usage = this.usage.get(deviceId);
    if (!usage) return;
    if (event === "end") usage.endPausedUntil = Math.max(usage.endPausedUntil, until);
    else usage.liveActivityPausedUntil = Math.max(usage.liveActivityPausedUntil, until);
  }

  private current(deviceId: string, now: number): DeviceUsage {
    const day = new Date(now).toISOString().slice(0, 10);
    let usage = this.usage.get(deviceId);
    if (!usage) {
      usage = {
        day,
        dayCount: 0,
        minuteStart: now,
        minuteCount: 0,
        alertsPausedUntil: 0,
        liveActivityPausedUntil: 0,
        endPausedUntil: 0,
      };
      this.usage.set(deviceId, usage);
    }
    if (usage.day !== day) {
      usage.day = day;
      usage.dayCount = 0;
    }
    return usage;
  }
}

/** The relay counted this send against the phone's Live Activity quota, or says it is full. */
function relayCountedLiveActivity(result: LiveActivitySendResult | { status: "failed" }): boolean {
  switch (result.status) {
    case "delivered":
      return true;
    case "unavailable":
      return result.charged;
    case "rejected":
      return result.httpStatus === 429;
    default:
      return false;
  }
}

/** What one push says, before its timestamp. */
export type PushNotification = {
  title: string;
  subtitle?: string;
  body: string;
} & PushSubject;

/**
 * A Live Activity push before sealing: the card's top line is the Needs you alert of what has
 * waited longest, which `sendLiveActivity` seals to each phone like an alert.
 */
export type LiveActivityCardPush = Omit<LiveActivityPush, "top"> & { top?: PushNotification };

export interface PushSenderStorage {
  getConfig(): { push?: PushConfig };
  getPushRegistrations(): PushRegistration[];
  removePushRegistration(deviceId: string, sendToken?: string): PushRegistration | null;
}

export interface PushSenderOptions {
  /** The server's Ed25519 identity key. */
  signingKey: KeyObject;
  metrics?: PushMetrics;
  log?: EventLog;
  fetch?: typeof fetch;
  now?: () => number;
  /** How many pruned send tokens to remember (default GONE_SEND_TOKENS_MAX). */
  goneSendTokensMax?: number;
}

/**
 * Oppi's relay. Only it holds the APNs key of the team that signs App Store and TestFlight
 * builds, so it is the default; `push.relays` is for people who sign the app themselves.
 */
export const OPPI_PUSH_RELAY = "https://push.oppi.chaosdonkey.dev";

/**
 * `[primary, standby]` unless the operator set `push.mode` to `off`. Relay mode is the default
 * because the server sends nothing until a phone turns push on for it.
 */
export function activePushRelays(config: { push?: PushConfig }): string[] | undefined {
  const push = config.push;
  if (push?.mode === "off") return undefined;
  return push?.relays && push.relays.length > 0 ? push.relays : [OPPI_PUSH_RELAY];
}

/**
 * Tells the relay that these registrations' send permissions are no longer used (spec §5).
 * Resolves to the registrations whose release failed; the relay's DELETE is idempotent, so a
 * failure is real: that send token stays usable at the relay until the app revokes it.
 */
export async function releasePushPermissions(
  relays: readonly string[],
  registrations: PushRegistration[],
  fetchImpl?: typeof fetch,
): Promise<PushRegistration[]> {
  const client = new RelayClient(relays, { fetch: fetchImpl });
  const released = await Promise.all(
    registrations.map((registration) =>
      client.deletePermission(registration.sendToken).catch(() => false),
    ),
  );
  return registrations.filter((_, index) => !released[index]);
}

/** What sealing or sending threw, for the log, which redacts it: these errors' own words name no key or token. */
function errorText(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

function sendTokenHash(sendToken: string): string {
  return createHash("sha256").update(sendToken, "utf8").digest("base64url");
}

/** Stable per device and session, unlinkable across devices (spec §5). */
export function pushCollapseId(sendToken: string, collapseKey: string): string {
  const key = createHash("sha256").update(sendToken, "utf8").digest();
  return createHmac("sha256", key)
    .update(`oppi-push-collapse-v1\n${collapseKey}`, "utf8")
    .digest()
    .subarray(0, 16)
    .toString("base64url");
}

/**
 * Session alerts collapse per session, an agent's message and a stream start apart from them so
 * a later question never replaces what the user has not read; pairing pushes per approval or
 * enrolled device.
 */
function pushCollapseKey(notification: PushNotification): string {
  switch (notification.event) {
    case "pairing_approval":
      return `pairing:${notification.approvalId}`;
    case "device_enrolled":
      return `device:${notification.deviceId}`;
    case "plugin_disabled":
      return `plugin_disabled:${notification.plugin}`;
    case "notify":
      return `notify:${notification.sessionId}`;
    case "live_stream_started":
      return `live_stream:${notification.sessionId}`;
    default:
      return notification.sessionId;
  }
}

/** Copied field by field so only the plaintext fields reach the phone. */
function pushPlaintext(notification: PushNotification, ts: number): PushPlaintext {
  const text = {
    title: notification.title,
    ...(notification.subtitle ? { subtitle: notification.subtitle } : {}),
    body: notification.body,
  };
  switch (notification.event) {
    case "pairing_approval":
      return { v: 1, ts, event: notification.event, approvalId: notification.approvalId, ...text };
    case "device_enrolled":
      return { v: 1, ts, event: notification.event, deviceId: notification.deviceId, ...text };
    case "plugin_disabled":
      return { v: 1, ts, event: notification.event, plugin: notification.plugin, ...text };
    default:
      return {
        v: 1,
        ts,
        event: notification.event,
        ...(notification.kind ? { kind: notification.kind } : {}),
        sessionId: notification.sessionId,
        ...(notification.workspaceId ? { workspaceId: notification.workspaceId } : {}),
        ...(notification.parentSessionIds
          ? { parentSessionIds: notification.parentSessionIds }
          : {}),
        ...(notification.link ? { link: notification.link } : {}),
        ...text,
      };
  }
}

/** How many pruned send tokens the server remembers. One entry is a 32-byte hash. */
const GONE_SEND_TOKENS_MAX = 256;

export class PushSender {
  private readonly now: () => number;
  private readonly budget = new DeviceBudget();
  /**
   * The `push` config block as it was at startup. `ConfigStore.mutate` reloads `config.json`
   * on every locked write, so reading it live would apply a `push.mode` edit at a random later
   * moment instead of at the restart the docs promise. The per-device `events` and
   * `liveActivity` come from each registration, not from this block.
   */
  private readonly pushRelays: readonly string[] | undefined;
  /**
   * Hashes of send tokens the primary relay answered `410` for, oldest first. In memory: after
   * a restart the phone may register the dead token once more, and the next send's `410`
   * teaches the server again, so persisting would save one relay call and need a new config key.
   */
  private readonly goneSendTokens = new Set<string>();
  /**
   * Whether this runtime can seal X-Wing (WebCrypto ML-KEM-768: Bun, Node 24.7+). Found once, by
   * one seal, the first time a phone could get 0x03; a runtime without it seals 0x02.
   */
  private xwingRuntime: Promise<boolean> | undefined;
  /** No 0x03 before this time: a relay refused an X-Wing envelope (`XWING_RELAY_RETRY_MS`). */
  private xwingRelayRetryAt = 0;

  constructor(
    private readonly storage: PushSenderStorage,
    private readonly options: PushSenderOptions,
  ) {
    this.now = options.now ?? Date.now;
    const relays = activePushRelays(storage.getConfig());
    this.pushRelays = relays && [...relays];
  }

  /** Relay origins from startup config (a change to `push` needs a server restart). */
  relays(): readonly string[] | undefined {
    return this.pushRelays;
  }

  /** True when the primary relay retired this send token (`410`): registering it again is futile. */
  isSendTokenGone(sendToken: string): boolean {
    return this.goneSendTokens.has(sendTokenHash(sendToken));
  }

  /**
   * Registrations that can receive pushes now: none while push is off. With `event`, only the
   * phones that listed it and can open an envelope suite this server seals, so a caller that
   * offers an alert (the notify tool) never offers one only an older app could get. Live
   * Activity pushes carry no envelope and list without `event`.
   */
  registrations(event?: PushEvent): PushRegistration[] {
    if (!this.relays()) return [];
    const registrations = this.storage.getPushRegistrations();
    return event
      ? registrations.filter(
          (entry) => entry.events.includes(event) && pushSealSuitesFor(entry).length > 0,
        )
      : registrations;
  }

  /**
   * The suite to seal for `registration` now: the first it can open, skipping X-Wing while this
   * runtime cannot seal it or a relay refused it lately. Undefined when none is left.
   */
  private async sealSuite(registration: PushRegistration): Promise<PushSealSuite | undefined> {
    for (const suite of pushSealSuitesFor(registration)) {
      if (suite !== "xwing-aes-256-gcm") return suite;
      if (this.now() >= this.xwingRelayRetryAt && (await this.xwingSealable())) return suite;
    }
    return undefined;
  }

  private xwingSealable(): Promise<boolean> {
    this.xwingRuntime ??= xwingSealUnavailable().then((reason) => {
      if (reason === undefined) return true;
      this.options.log?.warn("push.xwing_unavailable", { error: reason, sealing: "aes-256-gcm" });
      return false;
    });
    return this.xwingRuntime;
  }

  /**
   * Seals `plaintext` to `registration` in `suite` and hands the envelope to `deliver`. When a
   * relay refuses an X-Wing envelope's shape it predates suite 0x03: the same push goes once
   * more as 0x02, if the phone opens that, and pushes seal 0x02 for `XWING_RELAY_RETRY_MS`. A
   * refused push costs nothing at the relay, and this push's budget was taken once.
   */
  private async sealAndDeliver<Result extends RelaySendResult | LiveActivitySendResult>(
    registration: PushRegistration,
    suite: PushSealSuite,
    plaintext: PushPlaintext,
    deliver: (envelope: SealedPushEnvelope) => Promise<Result>,
  ): Promise<{ result: Result; suite: PushSealSuite }> {
    const seal = (sealing: PushSealSuite): Promise<SealedPushEnvelope> => {
      const key =
        sealing === "xwing-aes-256-gcm" ? registration.pqPublicKey : registration.publicKey;
      if (key === undefined) throw new Error(`registration has no ${sealing} key`);
      return sealPushEnvelope({
        suite: sealing,
        recipientPublicKey: Buffer.from(key, "base64url"),
        plaintext,
        signingKey: this.options.signingKey,
      });
    };
    const result = await deliver(await seal(suite));
    if (suite !== "xwing-aes-256-gcm" || !refusedEnvelopeShape(result)) return { result, suite };

    this.xwingRelayRetryAt = this.now() + XWING_RELAY_RETRY_MS;
    this.options.log?.warn("push.xwing_refused_by_relay", {
      httpStatus: result.httpStatus,
      error: result.error,
      retryAfterMinutes: XWING_RELAY_RETRY_MS / 60_000,
    });
    if (!pushSealSuitesFor(registration).includes("aes-256-gcm")) return { result, suite };
    return { result: await deliver(await seal("aes-256-gcm")), suite: "aes-256-gcm" };
  }

  /**
   * Seal and send to one device within its budget. Prunes the registration when the primary
   * relay answers `410`. Never throws. Null, sending nothing, for a phone that did not list
   * the event (it could show only the fixed fallback) or can open no envelope suite this server
   * seals now (an app that predates the suite; it registers again to get alerts), so the relay
   * never carries a push that phone would show as the fallback.
   */
  async send(
    registration: PushRegistration,
    notification: PushNotification,
  ): Promise<RelaySendResult | { status: "failed" } | { status: "throttled" } | null> {
    const relays = this.relays();
    if (
      !relays ||
      !registration.events.includes(notification.event) ||
      !this.isCurrent(registration)
    ) {
      return null;
    }
    const suite = await this.sealSuite(registration);
    if (!suite) return null;
    const startedAt = this.now();
    const waitsOnUser =
      notification.event === "blocked" || notification.event === "pairing_approval";
    if (!this.budget.takeAlert(registration.deviceId, waitsOnUser, startedAt)) {
      this.options.log?.info("push.device_budget_exhausted", { alert: notification.event });
      this.options.metrics?.record(
        "server.push",
        {},
        { result: "throttled", notification: notification.event },
      );
      return { status: "throttled" };
    }

    let result: RelaySendResult | { status: "failed" };
    let sealed: PushSealSuite | undefined;
    try {
      const client = new RelayClient(relays, { fetch: this.options.fetch });
      const collapseId = pushCollapseId(registration.sendToken, pushCollapseKey(notification));
      ({ result, suite: sealed } = await this.sealAndDeliver(
        registration,
        suite,
        pushPlaintext(notification, this.now()),
        (envelope) =>
          client.push(registration.sendToken, { envelope, collapseId, ttl: PUSH_TTL_SECONDS }),
      ));
    } catch (err: unknown) {
      this.options.log?.warn("push.seal_or_send_failed", { error: errorText(err) });
      result = { status: "failed" };
    }

    if (result.status === "rejected" && result.retryAfterSeconds !== undefined) {
      this.budget.pauseAlerts(registration.deviceId, this.now() + result.retryAfterSeconds * 1000);
    }
    this.settle(registration, result, startedAt, notification.event, sealed);
    return result;
  }

  /**
   * Send one Live Activity push to a device that accepts them, within its budget. Prunes
   * the registration on a primary `410`, like `send`. Never throws.
   *
   * The top line goes sealed to the phone's push key like an alert, in the same suite, and only
   * to a phone that can open it (it listed `blocked` and a suite this server seals); any other
   * phone's card shows the counts alone.
   */
  async sendLiveActivity(
    registration: PushRegistration,
    card: LiveActivityCardPush,
  ): Promise<LiveActivitySendResult | { status: "failed" } | { status: "throttled" } | null> {
    const relays = this.relays();
    if (!relays || !registration.liveActivity || !this.isCurrent(registration)) return null;
    const startedAt = this.now();
    const event = `live_activity_${card.event}` as const;
    if (!this.budget.allowsLiveActivity(registration.deviceId, card.event, startedAt)) {
      this.options.log?.info("push.device_budget_exhausted", { alert: event });
      this.options.metrics?.record("server.push", {}, { result: "throttled", notification: event });
      return { status: "throttled" };
    }
    const { top, ...rest } = card;
    const push: LiveActivityPush = rest;
    const suite =
      top && registration.events.includes(top.event)
        ? await this.sealSuite(registration)
        : undefined;
    let result: LiveActivitySendResult | { status: "failed" };
    let sealed: PushSealSuite | undefined;
    try {
      const client = new RelayClient(relays, { fetch: this.options.fetch });
      if (top && suite) {
        ({ result, suite: sealed } = await this.sealAndDeliver(
          registration,
          suite,
          pushPlaintext(top, this.now()),
          (envelope) => client.liveActivity(registration.sendToken, { ...push, top: envelope }),
        ));
      } else {
        result = await client.liveActivity(registration.sendToken, push);
      }
    } catch (err: unknown) {
      this.options.log?.warn("push.seal_or_send_failed", { error: errorText(err) });
      result = { status: "failed" };
    }
    if (relayCountedLiveActivity(result)) {
      this.budget.chargeLiveActivity(registration.deviceId, startedAt);
    }
    if (result.status === "rejected" && result.retryAfterSeconds !== undefined) {
      this.budget.pauseLiveActivity(
        registration.deviceId,
        push.event,
        this.now() + result.retryAfterSeconds * 1000,
      );
    }
    this.settle(registration, result, startedAt, event, sealed);
    return result;
  }

  /** False for a device revoked or re-registered since the caller listed registrations. */
  private isCurrent(registration: PushRegistration): boolean {
    return this.storage
      .getPushRegistrations()
      .some(
        (entry) =>
          entry.deviceId === registration.deviceId &&
          entry.keyId === registration.keyId &&
          entry.sendToken === registration.sendToken,
      );
  }

  /**
   * Prune on a primary `410`, log what was not delivered, and record the result, with the suite
   * of the envelope the relay last got when there was one: three things can drop a push to
   * 0x02 (an app or registration without X-Wing, a runtime without ML-KEM, an older relay), and
   * the metric is where that shows.
   */
  private settle(
    registration: PushRegistration,
    result: RelaySendResult | LiveActivitySendResult | { status: "failed" },
    startedAt: number,
    event: PushNotificationKind,
    suite?: PushSealSuite,
  ): void {
    if (result.status === "gone" && result.prune) {
      this.storage.removePushRegistration(registration.deviceId, registration.sendToken);
      this.rememberGoneSendToken(registration.sendToken);
      this.options.log?.info("push.registration_pruned", { device: registration.deviceId });
    } else if (result.status !== "delivered" && result.status !== "no_activity") {
      this.options.log?.warn("push.not_delivered", {
        status: result.status,
        ...(result.status === "rejected"
          ? { httpStatus: result.httpStatus, error: result.error }
          : {}),
      });
    }
    this.options.metrics?.record(
      "server.push",
      { send_ms: this.now() - startedAt },
      { result: result.status, notification: event, ...(suite ? { suite } : {}) },
    );
  }

  private rememberGoneSendToken(sendToken: string): void {
    const hash = sendTokenHash(sendToken);
    this.goneSendTokens.delete(hash);
    this.goneSendTokens.add(hash);
    if (this.goneSendTokens.size > (this.options.goneSendTokensMax ?? GONE_SEND_TOKENS_MAX)) {
      const oldest = this.goneSendTokens.values().next().value;
      if (oldest !== undefined) this.goneSendTokens.delete(oldest);
    }
  }

  /** Best effort: tell the relay a forgotten registration's permission is no longer used. */
  releasePermission(registration: PushRegistration): void {
    const relays = this.relays();
    if (!relays) return;
    void releasePushPermissions(relays, [registration], this.options.fetch).then((failed) => {
      if (failed.length > 0)
        this.options.log?.warn("push.permission_release_failed", { device: registration.deviceId });
    });
  }
}
