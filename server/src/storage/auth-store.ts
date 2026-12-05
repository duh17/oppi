import { hostname } from "node:os";
import { generateId } from "../id.js";
import { pairingCodeMatches } from "../pairing-code.js";
import type { PairingCodeSlot, PairingTokenOrigin, PushRegistration } from "../types.js";
import type { ConfigStore } from "./config-store.js";

/** Longest pairing invite life. Bounds how long a leaked single-use link can pair a device. */
export const MAX_PAIRING_TOKEN_TTL_MS = 30 * 86_400_000;

export function generatePairingToken(): string {
  return `pt_${generateId(24)}`;
}

/** What `POST /pair/code` hands out for a code, or why it refused. */
export type PairingCodeClaim =
  { ok: true; invite: string; label?: string } | { ok: false; reason: "unknown" | "expired" };

export class AuthStore {
  constructor(private readonly configStore: ConfigStore) {}

  private static generateOwnerToken(): string {
    return `sk_${generateId(24)}`;
  }

  /** The owner token exists: first-run setup has run. No device need have enrolled. */
  hasOwnerToken(): boolean {
    return !!this.configStore.getConfig().token;
  }

  /** At least one enrolled device is not revoked. An owner token alone is not a pairing. */
  isPaired(): boolean {
    return (this.configStore.getConfig().authDevices ?? []).some(
      (device) => device.revokedAt === undefined,
    );
  }

  getToken(): string | undefined {
    return this.configStore.getConfig().token;
  }

  ensurePaired(): string {
    const config = this.configStore.mutate((current) => {
      if (current.token) return {};
      return { token: AuthStore.generateOwnerToken() };
    });
    if (!config.token) throw new Error("Failed to ensure owner token");
    return config.token;
  }

  /** New owner token; every paired device is revoked and loses its push registration. */
  rotateToken(): string {
    const token = AuthStore.generateOwnerToken();
    const revokedAt = Date.now();
    this.configStore.mutate((config) => ({
      token,
      pairingToken: undefined,
      pairingTokenExpiresAt: undefined,
      pairingTokenOrigin: undefined,
      pairingCode: undefined,
      authDevices: (config.authDevices ?? []).map((device) => ({ ...device, revokedAt })),
      authAccessTokens: [],
      pushRegistrations: [],
    }));
    return token;
  }

  /**
   * Replace the outstanding invite. `origin` records how it was minted (a `/pair/tailscale`
   * proof or an owner invite) so pairing can decide whether an existing device must approve.
   */
  issuePairingToken(
    ttlMs: number = 90_000,
    origin: Omit<PairingTokenOrigin, "ttlMs"> = { method: "invite" },
  ): string {
    // Reject before writing: an invalid ttl must not replace the outstanding invite.
    if (!Number.isFinite(ttlMs) || ttlMs > MAX_PAIRING_TOKEN_TTL_MS) {
      throw new Error("Pairing token ttl must be finite and at most 30d");
    }
    const pairingToken = generatePairingToken();
    const effectiveTtlMs = Math.max(1_000, ttlMs);
    this.configStore.updateConfig({
      pairingToken,
      pairingTokenExpiresAt: Date.now() + effectiveTtlMs,
      pairingTokenOrigin: {
        method: origin.method,
        ttlMs: effectiveTtlMs,
        ...(origin.source ? { source: origin.source } : {}),
      },
    });
    return pairingToken;
  }

  /** Invalidate the outstanding pairing invite without issuing a replacement. */
  clearPairingToken(): void {
    this.configStore.updateConfig({
      pairingToken: undefined,
      pairingTokenExpiresAt: undefined,
      pairingTokenOrigin: undefined,
    });
  }

  /** Replace the outstanding pairing code. The invite slot is left alone. */
  setPairingCode(slot: PairingCodeSlot): void {
    if (slot.expiresAt - Date.now() > MAX_PAIRING_TOKEN_TTL_MS) {
      throw new Error("Pairing code ttl must be at most 30d");
    }
    this.configStore.updateConfig({ pairingCode: slot });
  }

  /** Invalidate the outstanding pairing code. False when none was stored. */
  clearPairingCode(): boolean {
    let cleared = false;
    this.configStore.mutate((config) => {
      if (!config.pairingCode) return {};
      cleared = true;
      return { pairingCode: undefined };
    });
    return cleared;
  }

  /**
   * The signed invite for a typed code, read from disk (the CLI mints codes in another
   * process). Does not use the code up: a device may fetch the invite again until `/pair`
   * accepts its token or queues it for approval.
   */
  claimPairingCode(candidate: string): PairingCodeClaim {
    let claim: PairingCodeClaim = { ok: false, reason: "unknown" };
    this.configStore.mutate((config) => {
      const slot = config.pairingCode;
      if (!slot || !pairingCodeMatches(candidate, slot.codeHash)) return {};
      if (Date.now() > slot.expiresAt) {
        claim = { ok: false, reason: "expired" };
        return {};
      }
      claim = {
        ok: true,
        invite: slot.inviteToken,
        ...(slot.origin.label ? { label: slot.origin.label } : {}),
      };
      return {};
    });
    return claim;
  }

  getOwnerName(): string {
    return hostname().split(".")[0] || "owner";
  }

  getPushRegistrations(): PushRegistration[] {
    return this.configStore.getConfig().pushRegistrations ?? [];
  }

  /**
   * Store a device's push registration, replacing its previous one. Returns the replaced
   * registration when its send token differs (the caller releases it at the relay), `null`
   * when there was none, and `false`, storing nothing, when the device is unknown or revoked
   * when the write runs.
   */
  setPushRegistration(
    registration: Omit<PushRegistration, "registeredAt">,
  ): PushRegistration | null | false {
    let result: PushRegistration | null | false = false;
    this.configStore.mutate((config) => {
      const device = (config.authDevices ?? []).find((item) => item.id === registration.deviceId);
      if (!device || device.revokedAt !== undefined) return {};
      const existing = (config.pushRegistrations ?? []).find(
        (entry) => entry.deviceId === registration.deviceId,
      );
      result = existing && existing.sendToken !== registration.sendToken ? existing : null;
      const kept = (config.pushRegistrations ?? []).filter(
        (entry) => entry.deviceId !== registration.deviceId,
      );
      return {
        pushRegistrations: [...kept, { ...registration, registeredAt: Date.now() }],
      };
    });
    return result;
  }

  /**
   * Forget a device's registration. With `sendToken`, only when it still holds that token, so
   * a stale relay `410` cannot remove a newer registration. Returns the removed registration.
   */
  removePushRegistration(deviceId: string, sendToken?: string): PushRegistration | null {
    let removed: PushRegistration | null = null;
    this.configStore.mutate((config) => {
      const registrations = config.pushRegistrations ?? [];
      const match = registrations.find(
        (entry) =>
          entry.deviceId === deviceId && (sendToken === undefined || entry.sendToken === sendToken),
      );
      if (!match) return {};
      removed = match;
      return { pushRegistrations: registrations.filter((entry) => entry !== match) };
    });
    return removed;
  }
}
