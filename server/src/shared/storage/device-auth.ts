import {
  createHash,
  createPublicKey,
  randomBytes,
  timingSafeEqual,
  verify as cryptoVerify,
  type webcrypto,
} from "node:crypto";
import { generateId } from "../id.js";
import type {
  AccessTokenRecord,
  DevicePairingInfo,
  DevicePublicKey,
  DeviceRecord,
  PairingCodeSlot,
  PairingMethod,
  PairingTokenOrigin,
  PushRegistration,
} from "../types.js";

/** The config fields device pairing and authentication own. */
export interface DeviceAuthConfig {
  authDevices?: DeviceRecord[];
  authAccessTokens?: AccessTokenRecord[];
  pairingToken?: string;
  pairingTokenExpiresAt?: number;
  pairingTokenOrigin?: PairingTokenOrigin;
  pairingCode?: PairingCodeSlot;
  pushRegistrations?: PushRegistration[];
}

/** Where those fields are kept. `mutate` reads the latest, changes and writes under one lock. */
export interface DeviceAuthConfigStore {
  getConfig: () => DeviceAuthConfig;
  mutate: (mutator: (latest: DeviceAuthConfig) => Partial<DeviceAuthConfig>) => unknown;
}

/** Longest pairing invite life. Bounds how long a leaked single-use link can pair a device. */
export const MAX_PAIRING_TOKEN_TTL_MS = 30 * 86_400_000;

export const REFRESH_AUDIENCE = "oppi:refresh:v1";
export const ACCESS_TOKEN_TTL_MS = 10 * 60 * 1000;

/**
 * Test-only: an E2E harness server (`OPPI_E2E_UI_HARNESS=1`) shortens access tokens to
 * `OPPI_E2E_ACCESS_TOKEN_TTL_MS`, so a soak sees many expiries in minutes. Ignored elsewhere,
 * and never lengthens a token.
 */
function accessTokenTtlMs(): number {
  if (process.env["OPPI_E2E_UI_HARNESS"] !== "1") return ACCESS_TOKEN_TTL_MS;
  const override = Number(process.env["OPPI_E2E_ACCESS_TOKEN_TTL_MS"]);
  return Number.isSafeInteger(override) && override > 0 && override < ACCESS_TOKEN_TTL_MS
    ? override
    : ACCESS_TOKEN_TTL_MS;
}
export const CHALLENGE_TTL_MS = 60 * 1000;
export const CLOCK_SKEW_MS = 30 * 1000;
/** Private WebSocket close code: live stream authority expired. */
export const WS_CLOSE_AUTH_EXPIRED = 4001;
export const WS_CLOSE_REASON_AUTH_EXPIRED = "auth_expired";
export const MAX_OUTSTANDING_CHALLENGES = 10_000;
export const MAX_CHALLENGES_PER_DEVICE = 4;
export const MAX_ACTIVE_ACCESS_TOKENS_PER_DEVICE = 8;
export const MAX_REFRESHES_PER_MINUTE_PER_DEVICE = 12;
/** At most one `lastUsedAt` config write per device in this window, from ordinary requests. */
const DEVICE_LAST_USED_WRITE_INTERVAL_MS = 60_000;

type ChallengeNonceState = { deviceId: string; expiresAt: number; used: boolean };

export type AccessTokenValidation =
  | {
      ok: true;
      deviceId: string;
      scope: DeviceRecord["scope"];
      expiresAt: number;
      /** How the device was paired (`"local"` devices are refused on network listeners). */
      pairingMethod?: PairingMethod;
    }
  | {
      ok: false;
      code: "unknown_token" | "expired" | "revoked" | "evicted";
      deviceId?: string;
    };

export type RefreshResult =
  | { ok: true; accessToken: string; expiresAt: number }
  | {
      ok: false;
      code:
        | "unknown_device"
        | "revoked"
        | "unknown_nonce"
        | "nonce_reused"
        | "nonce_expired"
        | "bad_signature"
        | "rate_limited";
    };

export type Challenge = { nonce: string; audience: string; expiresAt: number };

export type PairingTokenConsumption =
  | { status: "consumed"; origin: PairingTokenOrigin }
  | { status: "refused"; origin: PairingTokenOrigin }
  | { status: "invalid" };

export type EnrollResult = {
  deviceId: string;
  accessToken: string;
  expiresAt: number;
  refreshChallenge: Challenge;
};

export type LocalEnrollResult =
  | { kind: "enrolled"; result: EnrollResult }
  | { kind: "reused"; deviceId: string; refreshChallenge: Challenge }
  | { kind: "conflict" }
  | { kind: "revoked" };

function secureTokenEquals(left: string, right: string): boolean {
  const leftBytes = Buffer.from(left, "utf8");
  const rightBytes = Buffer.from(right, "utf8");
  return leftBytes.length === rightBytes.length && timingSafeEqual(leftBytes, rightBytes);
}

function tokenHash(token: string): string {
  return `sha256:${createHash("sha256").update(token, "utf8").digest("hex")}`;
}

function isDevicePublicKey(value: unknown): value is DevicePublicKey {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const record = value as Record<string, unknown>;
  return (
    record.kty === "EC" &&
    record.crv === "P-256" &&
    typeof record.x === "string" &&
    record.x.length > 0 &&
    typeof record.y === "string" &&
    record.y.length > 0
  );
}

function importDevicePublicKey(publicKey: DevicePublicKey): ReturnType<typeof createPublicKey> {
  return createPublicKey({
    key: publicKey as webcrypto.JsonWebKey,
    format: "jwk",
  });
}

/** The canonical P-256 key a pairing request offers, or null when it is not a usable key. */
export function parseDevicePublicKey(value: unknown): DevicePublicKey | null {
  if (!isDevicePublicKey(value)) return null;
  const publicKey: DevicePublicKey = { kty: "EC", crv: "P-256", x: value.x, y: value.y };
  try {
    importDevicePublicKey(publicKey);
  } catch {
    return null;
  }
  return publicKey;
}

export const MAX_DEVICE_NAME_CODE_POINTS = 64;

/**
 * One line of display text: control characters (newlines included) and bidi overrides become
 * spaces, runs of whitespace collapse, and the result keeps at most `maxCodePoints`. A name or
 * source shown on a lock screen must not fake a second line or reorder what follows it.
 */
export function sanitizeDisplayText(value: string, maxCodePoints: number): string {
  const oneLine = value
    .replace(/[\p{Cc}\u202A-\u202E\u2066-\u2069\u2028\u2029]/gu, " ")
    .replace(/\s+/gu, " ")
    .trim();
  return Array.from(oneLine).slice(0, maxCodePoints).join("").trim();
}

/** Anything a reader can see: not only spaces, controls, zero-width characters and fillers. */
const VISIBLE = /[^\p{Z}\p{Cc}\p{Default_Ignorable_Code_Point}\u2800]/u;

export function normalizeDeviceName(value: unknown): string {
  const name =
    typeof value === "string" ? sanitizeDisplayText(value, MAX_DEVICE_NAME_CODE_POINTS) : "";
  return VISIBLE.test(name) ? name : "Device";
}

function derLength(length: number): Buffer {
  return length < 0x80 ? Buffer.from([length]) : Buffer.from([0x81, length]);
}

function derInteger(unsigned: Buffer): Buffer {
  let index = 0;
  while (index < unsigned.length - 1 && unsigned[index] === 0) index += 1;
  let body = unsigned.subarray(index);
  if ((body[0] ?? 0) & 0x80) body = Buffer.concat([Buffer.from([0]), body]);
  return Buffer.concat([Buffer.from([0x02]), derLength(body.length), body]);
}

function rawP1363ToDer(signature: Buffer): Buffer {
  if (signature.length !== 64) throw new Error("ECDSA signature must be 64 bytes");
  const parts = [derInteger(signature.subarray(0, 32)), derInteger(signature.subarray(32))];
  const body = Buffer.concat(parts);
  return Buffer.concat([Buffer.from([0x30]), derLength(body.length), body]);
}

export function verifyDeviceSignature(
  publicKey: DevicePublicKey,
  data: Buffer,
  signature: Buffer,
): boolean {
  try {
    return cryptoVerify("sha256", data, importDevicePublicKey(publicKey), rawP1363ToDer(signature));
  } catch {
    return false;
  }
}

export class DeviceAuthStore {
  private readonly challenges = new Map<string, ChallengeNonceState>();
  private readonly refreshesByDevice = new Map<string, number[]>();

  constructor(private readonly configStore: DeviceAuthConfigStore) {}

  private unexpiredAccessTokens(records: AccessTokenRecord[], now: number): AccessTokenRecord[] {
    return records.filter((record) => now - CLOCK_SKEW_MS <= record.expiresAt);
  }

  private boundedAccessTokens(records: AccessTokenRecord[], now: number): AccessTokenRecord[] {
    const byDevice = new Map<string, Array<{ record: AccessTokenRecord; index: number }>>();
    for (const [index, record] of records.entries()) {
      if (now - CLOCK_SKEW_MS > record.expiresAt) continue;
      const deviceRecords = byDevice.get(record.deviceId) ?? [];
      deviceRecords.push({ record, index });
      byDevice.set(record.deviceId, deviceRecords);
    }
    return [...byDevice.values()].flatMap((deviceRecords) =>
      deviceRecords
        .sort(
          (left, right) =>
            right.record.createdAt - left.record.createdAt || right.index - left.index,
        )
        .slice(0, MAX_ACTIVE_ACCESS_TOKENS_PER_DEVICE)
        .map(({ record }) => record),
    );
  }

  private refreshRateLimited(deviceId: string, now: number): boolean {
    const windowStart = now - 60_000;
    const recent = (this.refreshesByDevice.get(deviceId) ?? []).filter(
      (timestamp) => timestamp > windowStart,
    );
    this.refreshesByDevice.set(deviceId, recent);
    return recent.length >= MAX_REFRESHES_PER_MINUTE_PER_DEVICE;
  }

  private static generateAccessToken(): string {
    return `at_${generateId(24)}`;
  }

  private static generateDeviceId(): string {
    return `dev_${generateId(16)}`;
  }

  private static generateNonce(): string {
    return randomBytes(32).toString("base64url");
  }

  /**
   * Validate and consume the outstanding `pt_` token of the invite slot or the pairing-code slot
   * in one locked write (reloaded from disk, so a CLI-minted invite or code counts). A code spends
   * one use per consume and is cleared with its last, so concurrent pairings never exceed the
   * uses it was minted with. A `devicePublicKey` the same code already enrolled is a replay: it
   * is `invalid`, like a used code, and spends nothing. `admit` sees how the token was minted and
   * the active device count inside that lock; when it refuses, the token is left in place. A
   * wrong or expired candidate is `invalid`. An invite from before origins were recorded reports
   * the longest TTL, so it is treated as a long-lived invite.
   */
  consumePairingToken(
    candidate: string,
    admit: (origin: PairingTokenOrigin, activeDeviceCount: number) => boolean = () => true,
    devicePublicKey?: DevicePublicKey,
  ): PairingTokenConsumption {
    let result: PairingTokenConsumption = { status: "invalid" };
    this.configStore.mutate((config) => {
      const now = Date.now();
      const code = config.pairingCode;
      let origin: PairingTokenOrigin;
      let cleared: Partial<typeof config>;
      if (config.pairingToken && secureTokenEquals(candidate, config.pairingToken)) {
        if (
          typeof config.pairingTokenExpiresAt === "number" &&
          now > config.pairingTokenExpiresAt
        ) {
          return {};
        }
        origin = config.pairingTokenOrigin ?? { method: "invite", ttlMs: MAX_PAIRING_TOKEN_TTL_MS };
        cleared = {
          pairingToken: undefined,
          pairingTokenExpiresAt: undefined,
          pairingTokenOrigin: undefined,
        };
      } else if (code && secureTokenEquals(candidate, code.pairingToken)) {
        if (now > code.expiresAt) return {};
        const codeId = code.origin.codeId;
        if (
          devicePublicKey &&
          codeId &&
          (config.authDevices ?? []).some(
            (device) =>
              device.pairing?.codeId === codeId &&
              device.publicKey.x === devicePublicKey.x &&
              device.publicKey.y === devicePublicKey.y,
          )
        ) {
          return {};
        }
        origin = code.origin;
        cleared = {
          pairingCode: code.usesLeft > 1 ? { ...code, usesLeft: code.usesLeft - 1 } : undefined,
        };
      } else {
        return {};
      }
      const activeDeviceCount = (config.authDevices ?? []).filter(
        (device) => device.revokedAt === undefined,
      ).length;
      // Decided under the same lock as the consume: a refused token stays usable.
      if (!admit(origin, activeDeviceCount)) {
        result = { status: "refused", origin };
        return {};
      }
      result = { status: "consumed", origin };
      return cleared;
    });
    return result;
  }

  /**
   * Consume an invite and enroll without the approval policy. Storage-level primitive for
   * fixtures and the E2E harness; network pairing goes through `DevicePairing`.
   */
  enrollViaPairing(
    candidate: string,
    deviceInput: { publicKey: unknown; name?: unknown },
  ): EnrollResult | null {
    const publicKey = parseDevicePublicKey(deviceInput.publicKey);
    if (!publicKey) return null;
    const consumed = this.consumePairingToken(candidate, undefined, publicKey);
    if (consumed.status !== "consumed") return null;
    const origin = consumed.origin;
    return this.enrollDevice({
      publicKey,
      name: normalizeDeviceName(deviceInput.name),
      pairing: {
        method: origin.method,
        ...(origin.source ? { source: origin.source } : {}),
        ...(origin.codeId ? { codeId: origin.codeId } : {}),
      },
    });
  }

  /** Store a new device and issue its first access token and refresh challenge. */
  enrollDevice(input: {
    publicKey: DevicePublicKey;
    name: string;
    pairing: DevicePairingInfo;
  }): EnrollResult {
    const now = Date.now();
    const device: DeviceRecord = {
      id: DeviceAuthStore.generateDeviceId(),
      name: input.name,
      publicKey: input.publicKey,
      scope: "device",
      createdAt: now,
      lastUsedAt: now,
      pairing: input.pairing,
    };
    const accessToken = DeviceAuthStore.generateAccessToken();
    const access: AccessTokenRecord = {
      id: `tok_${generateId(16)}`,
      tokenHash: tokenHash(accessToken),
      deviceId: device.id,
      scope: device.scope,
      createdAt: now,
      expiresAt: now + accessTokenTtlMs(),
      lastUsedAt: now,
    };
    this.configStore.mutate((config) => ({
      authDevices: [...(config.authDevices ?? []), device],
      authAccessTokens: this.unexpiredAccessTokens(
        [...(config.authAccessTokens ?? []), access],
        now,
      ),
    }));
    const refreshChallenge = this.issueChallenge(device.id);
    if (!refreshChallenge) throw new Error("failed to issue refresh challenge");
    return {
      deviceId: device.id,
      accessToken,
      expiresAt: access.expiresAt,
      refreshChallenge,
    };
  }

  /**
   * Enroll a device over the local owner Unix socket (`POST /auth/local-enroll`).
   *
   * - Any device with the same key enrolled by another method: returns `{ kind: "conflict" }` (409).
   * - Active device with the same key and `pairing.method === "local"`: returns
   *   `{ kind: "reused", deviceId, refreshChallenge }` with NO access token so the caller
   *   must still prove possession of the private key via `POST /auth/refresh`.
   * - Revoked local device with the same key: returns `{ kind: "revoked" }` (403).
   * - Fresh key: creates a new `"local"` device and returns `{ kind: "enrolled", result }`.
   */
  enrollLocalDevice(input: { publicKey: DevicePublicKey; name: string }): LocalEnrollResult {
    const now = Date.now();
    const accessToken = DeviceAuthStore.generateAccessToken();
    let outcome: "enrolled" | "reused" | "conflict" | "revoked" = "enrolled";
    let deviceId = "";
    let expiresAt = now + accessTokenTtlMs();

    this.configStore.mutate((config) => {
      const devices = config.authDevices ?? [];
      const matchingKey = devices.filter(
        (device) =>
          device.publicKey.x === input.publicKey.x && device.publicKey.y === input.publicKey.y,
      );

      if (matchingKey.some((device) => device.pairing?.method !== "local")) {
        outcome = "conflict";
        return {};
      }

      const matchingActiveLocal = matchingKey.find(
        (device) => device.revokedAt === undefined && device.pairing?.method === "local",
      );
      if (matchingActiveLocal) {
        deviceId = matchingActiveLocal.id;
        outcome = "reused";
        return {};
      }

      if (matchingKey.some((device) => device.revokedAt !== undefined)) {
        outcome = "revoked";
        return {};
      }

      const device: DeviceRecord = {
        id: DeviceAuthStore.generateDeviceId(),
        name: input.name,
        publicKey: input.publicKey,
        scope: "device",
        createdAt: now,
        lastUsedAt: now,
        pairing: { method: "local" },
      };
      deviceId = device.id;
      expiresAt = now + accessTokenTtlMs();
      const access: AccessTokenRecord = {
        id: `tok_${generateId(16)}`,
        tokenHash: tokenHash(accessToken),
        deviceId: device.id,
        scope: device.scope,
        createdAt: now,
        expiresAt,
        lastUsedAt: now,
      };
      return {
        authDevices: [...devices, device],
        authAccessTokens: this.unexpiredAccessTokens(
          [...(config.authAccessTokens ?? []), access],
          now,
        ),
      };
    });

    const resolvedOutcome = outcome as "enrolled" | "reused" | "conflict" | "revoked";
    if (resolvedOutcome === "conflict") {
      return { kind: "conflict" };
    }
    if (resolvedOutcome === "revoked") {
      return { kind: "revoked" };
    }
    const refreshChallenge = this.issueChallenge(deviceId);
    if (!refreshChallenge) throw new Error("failed to issue refresh challenge");
    if (resolvedOutcome === "reused") {
      return { kind: "reused", deviceId, refreshChallenge };
    }
    return {
      kind: "enrolled",
      result: {
        deviceId,
        accessToken,
        expiresAt,
        refreshChallenge,
      },
    };
  }

  issueChallenge(deviceId: string): Challenge | null {
    const device = (this.configStore.getConfig().authDevices ?? []).find(
      (item) => item.id === deviceId,
    );
    if (!device || device.revokedAt !== undefined || !device.publicKey) return null;

    const now = Date.now();
    // Map order is issue order, so the first live nonces are the device's oldest.
    const liveForDevice: string[] = [];
    for (const [nonce, state] of this.challenges) {
      if (state.used || now - CLOCK_SKEW_MS > state.expiresAt) {
        this.challenges.delete(nonce);
        continue;
      }
      if (state.deviceId === deviceId) liveForDevice.push(nonce);
    }
    // Anyone who knows a device id can ask for its challenges. Evicting the oldest instead of
    // refusing keeps the real device's newest challenge usable during such a flood.
    const excess = liveForDevice.length - MAX_CHALLENGES_PER_DEVICE + 1;
    for (const nonce of liveForDevice.slice(0, Math.max(0, excess))) {
      this.challenges.delete(nonce);
    }

    const nonce = DeviceAuthStore.generateNonce();
    const expiresAt = now + CHALLENGE_TTL_MS;
    if (this.challenges.size >= MAX_OUTSTANDING_CHALLENGES) {
      const oldest = this.challenges.keys().next().value;
      if (oldest) this.challenges.delete(oldest);
    }
    this.challenges.set(nonce, { deviceId, expiresAt, used: false });
    return { nonce, audience: REFRESH_AUDIENCE, expiresAt };
  }

  refresh(input: { deviceId: string; nonce: string; signature: unknown }): RefreshResult {
    const config = this.configStore.getConfig();
    const device = (config.authDevices ?? []).find((item) => item.id === input.deviceId);
    if (!device) return { ok: false, code: "unknown_device" };
    if (device.revokedAt !== undefined) return { ok: false, code: "revoked" };
    if (!device.publicKey) return { ok: false, code: "unknown_device" };
    const state = this.challenges.get(input.nonce);
    if (!state || state.deviceId !== input.deviceId) return { ok: false, code: "unknown_nonce" };
    if (state.used) return { ok: false, code: "nonce_reused" };
    if (Date.now() - CLOCK_SKEW_MS > state.expiresAt) return { ok: false, code: "nonce_expired" };
    // A failed signature uses up the nonce, so each challenge allows one verification attempt.
    const signature =
      typeof input.signature === "string" ? Buffer.from(input.signature, "base64url") : null;
    if (
      !signature ||
      signature.length !== 64 ||
      !verifyDeviceSignature(
        device.publicKey,
        Buffer.from(`${REFRESH_AUDIENCE}.${input.nonce}`),
        signature,
      )
    ) {
      this.challenges.set(input.nonce, { ...state, used: true });
      return { ok: false, code: "bad_signature" };
    }
    const now = Date.now();
    if (this.refreshRateLimited(device.id, now)) {
      return { ok: false, code: "rate_limited" };
    }
    this.challenges.set(input.nonce, { ...state, used: true });
    const accessToken = DeviceAuthStore.generateAccessToken();
    const access: AccessTokenRecord = {
      id: `tok_${generateId(16)}`,
      tokenHash: tokenHash(accessToken),
      deviceId: device.id,
      scope: device.scope,
      createdAt: now,
      expiresAt: now + accessTokenTtlMs(),
      lastUsedAt: now,
    };
    this.configStore.mutate((latest) => ({
      authDevices: (latest.authDevices ?? []).map((item) =>
        item.id === device.id ? { ...item, lastUsedAt: now } : item,
      ),
      authAccessTokens: this.unexpiredAccessTokens(
        [...(latest.authAccessTokens ?? []), access],
        now,
      ),
    }));
    this.refreshesByDevice.set(device.id, [...(this.refreshesByDevice.get(device.id) ?? []), now]);
    return { ok: true, accessToken, expiresAt: access.expiresAt };
  }

  validateAccessToken(candidate: string): AccessTokenValidation {
    const config = this.configStore.getConfig();
    const now = Date.now();
    const existing = config.authAccessTokens ?? [];
    const unexpired = this.unexpiredAccessTokens(existing, now);
    if (unexpired.length !== existing.length) {
      this.configStore.mutate((latest) => ({
        authAccessTokens: this.unexpiredAccessTokens(latest.authAccessTokens ?? [], now),
      }));
    }
    const bounded = this.boundedAccessTokens(unexpired, now);
    const candidateHash = tokenHash(candidate);
    const access = existing.find((item) => secureTokenEquals(item.tokenHash, candidateHash));
    if (!access) return { ok: false, code: "unknown_token" };
    if (now - CLOCK_SKEW_MS > access.expiresAt) {
      return { ok: false, code: "expired", deviceId: access.deviceId };
    }
    if (!bounded.some((item) => item.id === access.id)) {
      return { ok: false, code: "evicted", deviceId: access.deviceId };
    }
    const device = (config.authDevices ?? []).find((item) => item.id === access.deviceId);
    if (!device || device.revokedAt !== undefined) {
      return { ok: false, code: "revoked", deviceId: access.deviceId };
    }
    if (now - (device.lastUsedAt ?? 0) >= DEVICE_LAST_USED_WRITE_INTERVAL_MS) {
      this.touchDevice(device.id, now);
    }
    return {
      ok: true,
      deviceId: device.id,
      scope: device.scope,
      expiresAt: access.expiresAt,
      ...(device.pairing?.method ? { pairingMethod: device.pairing.method } : {}),
    };
  }

  /** Record that the device was just used, so device lists show its real last-seen time. */
  private touchDevice(deviceId: string, now: number): void {
    this.configStore.mutate((latest) => {
      const devices = latest.authDevices ?? [];
      const device = devices.find((item) => item.id === deviceId);
      if (!device || device.revokedAt !== undefined) return {};
      if (now - (device.lastUsedAt ?? 0) < DEVICE_LAST_USED_WRITE_INTERVAL_MS) return {};
      return {
        authDevices: devices.map((item) =>
          item.id === deviceId ? { ...item, lastUsedAt: now } : item,
        ),
      };
    });
  }

  /**
   * Revoke a device. When the pairing code that paired it is still outstanding, clear that code in
   * the same write, so whoever holds it cannot pair again. Null for an unknown or already-revoked
   * device.
   */
  revokeDevice(deviceId: string): { pairingCodeRevoked: boolean } | null {
    let result: { pairingCodeRevoked: boolean } | null = null;
    this.configStore.mutate((config) => {
      const target = (config.authDevices ?? []).find((device) => device.id === deviceId);
      if (!target || target.revokedAt !== undefined) return {};
      const codeId = target.pairing?.codeId;
      const pairingCodeRevoked =
        codeId !== undefined && config.pairingCode?.origin.codeId === codeId;
      result = { pairingCodeRevoked };
      return {
        ...(pairingCodeRevoked ? { pairingCode: undefined } : {}),
        authDevices: (config.authDevices ?? []).map((device) =>
          device.id === deviceId ? { ...device, revokedAt: Date.now() } : device,
        ),
        authAccessTokens: (config.authAccessTokens ?? []).filter(
          (item) => item.deviceId !== deviceId,
        ),
        // A revoked device stops receiving pushes in the same write.
        pushRegistrations: (config.pushRegistrations ?? []).filter(
          (item) => item.deviceId !== deviceId,
        ),
      };
    });
    return result;
  }

  listDevices(): DeviceRecord[] {
    return this.configStore.getConfig().authDevices ?? [];
  }
}
