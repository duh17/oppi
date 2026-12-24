import { generateKeyPairSync, sign as cryptoSign } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { Storage } from "../src/storage.js";
import { redactLogString } from "../src/shared/log-redact.js";
import {
  ACCESS_TOKEN_TTL_MS,
  CLOCK_SKEW_MS,
  MAX_ACTIVE_ACCESS_TOKENS_PER_DEVICE,
  MAX_CHALLENGES_PER_DEVICE,
  normalizeDeviceName,
  REFRESH_AUDIENCE,
} from "../src/shared/storage/device-auth.js";
import type { DevicePublicKey } from "../src/types.js";

let dataDir: string;
let storage: Storage;

beforeEach(() => {
  dataDir = mkdtempSync(join(tmpdir(), "oppi-device-auth-"));
  storage = new Storage(dataDir);
});

afterEach(() => {
  rmSync(dataDir, { recursive: true, force: true });
});

type DeviceKey = {
  publicKeyJwk: DevicePublicKey;
  sign: (data: Buffer) => string;
};

function makeDeviceKey(): DeviceKey {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  return {
    publicKeyJwk: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y },
    sign: (data: Buffer) =>
      cryptoSign("sha256", data, { key: privateKey, dsaEncoding: "ieee-p1363" }).toString(
        "base64url",
      ),
  };
}

function signChallenge(key: DeviceKey, nonce: string): string {
  return key.sign(Buffer.from(`${REFRESH_AUDIENCE}.${nonce}`, "utf8"));
}

function enroll(key: DeviceKey = makeDeviceKey()) {
  const pairingToken = storage.issuePairingToken(60_000);
  const result = storage.enrollViaPairing(pairingToken, {
    publicKey: key.publicKeyJwk,
    name: "iPhone",
  });
  if (!result) throw new Error("enrollment failed");
  return result;
}
describe("device names", () => {
  it("calls a device whose name shows nothing Device, and keeps joined emoji whole", () => {
    for (const blank of ["", " \n", "\u200b\u200f", "\u3164", "\u2800\ufe0f", 7]) {
      expect(normalizeDeviceName(blank)).toBe("Device");
    }
    for (const name of ["iPad", "\u200fנייד", "👩‍👩‍👧", "电话"]) {
      expect(normalizeDeviceName(name)).toBe(name);
    }
  });
});

describe("device-auth refresh", () => {
  it("refreshes one device and prunes older refresh history", () => {
    const key = makeDeviceKey();
    const enrolled = enroll(key);
    const issued = [enrolled.accessToken];

    for (let index = 0; index < MAX_ACTIVE_ACCESS_TOKENS_PER_DEVICE + 3; index += 1) {
      const challenge = storage.issueChallenge(enrolled.deviceId);
      if (!challenge) throw new Error("no challenge");
      const result = storage.refresh({
        deviceId: enrolled.deviceId,
        nonce: challenge.nonce,
        signature: signChallenge(key, challenge.nonce),
      });
      if (!result.ok) throw new Error(`refresh failed: ${result.code}`);
      issued.push(result.accessToken);
    }

    const retained =
      storage
        .getConfig()
        .authAccessTokens?.filter((token) => token.deviceId === enrolled.deviceId) ?? [];
    expect(retained.length).toBeGreaterThan(MAX_ACTIVE_ACCESS_TOKENS_PER_DEVICE);
    expect(storage.validateAccessToken(issued.at(-1) as string).ok).toBe(true);
    expect(storage.validateAccessToken(issued[0])).toMatchObject({
      ok: false,
      code: "evicted",
      deviceId: enrolled.deviceId,
    });
  });

  it("mints a distinct nonce per challenge so concurrent refreshers do not share one", () => {
    const key = makeDeviceKey();
    const enrolled = enroll(key);
    const first = storage.issueChallenge(enrolled.deviceId);
    const second = storage.issueChallenge(enrolled.deviceId);
    if (!first || !second) throw new Error("no challenge");
    expect(first.nonce).not.toBe(second.nonce);

    const firstRefresh = storage.refresh({
      deviceId: enrolled.deviceId,
      nonce: first.nonce,
      signature: signChallenge(key, first.nonce),
    });
    const secondRefresh = storage.refresh({
      deviceId: enrolled.deviceId,
      nonce: second.nonce,
      signature: signChallenge(key, second.nonce),
    });
    expect(firstRefresh.ok).toBe(true);
    expect(secondRefresh.ok).toBe(true);
  });

  it("evicts the oldest live challenge once the per-device cap is reached", () => {
    const key = makeDeviceKey();
    const enrolled = enroll(key);
    const issued = [enrolled.refreshChallenge];
    while (issued.length < MAX_CHALLENGES_PER_DEVICE) {
      const challenge = storage.issueChallenge(enrolled.deviceId);
      if (!challenge) throw new Error("no challenge");
      issued.push(challenge);
    }
    const newest = storage.issueChallenge(enrolled.deviceId);
    if (!newest) throw new Error("a full device must still get a challenge");
    const [oldest, secondOldest] = issued;
    if (!oldest || !secondOldest) throw new Error("missing challenge");
    const refreshWith = (nonce: string) =>
      storage.refresh({
        deviceId: enrolled.deviceId,
        nonce,
        signature: signChallenge(key, nonce),
      });
    expect(refreshWith(oldest.nonce)).toEqual({ ok: false, code: "unknown_nonce" });
    expect(refreshWith(newest.nonce).ok).toBe(true);
    expect(refreshWith(secondOldest.nonce).ok).toBe(true);
  });

  it("rejects a replayed nonce", () => {
    const key = makeDeviceKey();
    const enrolled = enroll(key);
    const challenge = storage.issueChallenge(enrolled.deviceId);
    if (!challenge) throw new Error("no challenge");

    const signature = signChallenge(key, challenge.nonce);
    const first = storage.refresh({
      deviceId: enrolled.deviceId,
      nonce: challenge.nonce,
      signature,
    });
    expect(first.ok).toBe(true);

    const replay = storage.refresh({
      deviceId: enrolled.deviceId,
      nonce: challenge.nonce,
      signature,
    });
    expect(replay).toEqual({ ok: false, code: "nonce_reused" });
  });

  it.each([
    ["a signature from another key", (nonce: string) => signChallenge(makeDeviceKey(), nonce)],
    ["a wrong-length signature", () => Buffer.alloc(32).toString("base64url")],
    ["a non-string signature", () => 42],
  ])("uses up the nonce after %s so a valid signature cannot follow", (_label, badSignature) => {
    const key = makeDeviceKey();
    const enrolled = enroll(key);
    const challenge = storage.issueChallenge(enrolled.deviceId);
    if (!challenge) throw new Error("no challenge");
    const tokensBefore = storage.getConfig().authAccessTokens?.length;

    const failed = storage.refresh({
      deviceId: enrolled.deviceId,
      nonce: challenge.nonce,
      signature: badSignature(challenge.nonce),
    });
    expect(failed).toEqual({ ok: false, code: "bad_signature" });

    const retry = storage.refresh({
      deviceId: enrolled.deviceId,
      nonce: challenge.nonce,
      signature: signChallenge(key, challenge.nonce),
    });
    expect(retry).toEqual({ ok: false, code: "nonce_reused" });
    expect(storage.getConfig().authAccessTokens?.length).toBe(tokensBefore);

    const fresh = storage.issueChallenge(enrolled.deviceId);
    if (!fresh) throw new Error("no challenge");
    const recovered = storage.refresh({
      deviceId: enrolled.deviceId,
      nonce: fresh.nonce,
      signature: signChallenge(key, fresh.nonce),
    });
    expect(recovered.ok).toBe(true);
  });

  it("keeps a nonce usable when another device presents it", () => {
    const key = makeDeviceKey();
    const enrolled = enroll(key);
    const other = enroll();
    const challenge = storage.issueChallenge(enrolled.deviceId);
    if (!challenge) throw new Error("no challenge");

    const foreign = storage.refresh({
      deviceId: other.deviceId,
      nonce: challenge.nonce,
      signature: "not-a-signature",
    });
    expect(foreign).toEqual({ ok: false, code: "unknown_nonce" });

    const owner = storage.refresh({
      deviceId: enrolled.deviceId,
      nonce: challenge.nonce,
      signature: signChallenge(key, challenge.nonce),
    });
    expect(owner.ok).toBe(true);
  });

  it("rejects an unknown or expired nonce (server restart clears nonces)", () => {
    const key = makeDeviceKey();
    const enrolled = enroll(key);
    const result = storage.refresh({
      deviceId: enrolled.deviceId,
      nonce: "stale-nonce",
      signature: signChallenge(key, "stale-nonce"),
    });
    expect(result).toEqual({ ok: false, code: "unknown_nonce" });
  });

  it("rejects refresh for a revoked device", () => {
    const key = makeDeviceKey();
    const enrolled = enroll(key);
    const challenge = storage.issueChallenge(enrolled.deviceId);
    if (!challenge) throw new Error("no challenge");
    storage.revokeDevice(enrolled.deviceId);

    const result = storage.refresh({
      deviceId: enrolled.deviceId,
      nonce: challenge.nonce,
      signature: signChallenge(key, challenge.nonce),
    });
    expect(result).toEqual({ ok: false, code: "revoked" });
  });
});

describe("access-token validation", () => {
  it("expires access tokens after the TTL plus skew window", () => {
    vi.useFakeTimers();
    try {
      vi.setSystemTime(new Date("2026-01-01T00:00:00Z"));
      const enrolled = enroll();
      expect(storage.validateAccessToken(enrolled.accessToken).ok).toBe(true);

      vi.setSystemTime(new Date(Date.now() + ACCESS_TOKEN_TTL_MS + CLOCK_SKEW_MS + 1));
      expect(storage.validateAccessToken(enrolled.accessToken)).toMatchObject({
        ok: false,
        code: "expired",
        deviceId: enrolled.deviceId,
      });
    } finally {
      vi.useRealTimers();
    }
  });

  it("accepts tokens within the clock-skew window", () => {
    vi.useFakeTimers();
    try {
      vi.setSystemTime(new Date("2026-01-01T00:00:00Z"));
      const enrolled = enroll();
      vi.setSystemTime(new Date(Date.now() + ACCESS_TOKEN_TTL_MS + CLOCK_SKEW_MS - 1));
      expect(storage.validateAccessToken(enrolled.accessToken).ok).toBe(true);
    } finally {
      vi.useRealTimers();
    }
  });

  it("reports evicted for a still-unexpired token pushed out of the live window", () => {
    const key = makeDeviceKey();
    const enrolled = enroll(key);
    const issued = [enrolled.accessToken];
    for (let index = 0; index < MAX_ACTIVE_ACCESS_TOKENS_PER_DEVICE; index += 1) {
      const challenge = storage.issueChallenge(enrolled.deviceId);
      if (!challenge) throw new Error("no challenge");
      const result = storage.refresh({
        deviceId: enrolled.deviceId,
        nonce: challenge.nonce,
        signature: signChallenge(key, challenge.nonce),
      });
      if (!result.ok) throw new Error(`refresh failed: ${result.code}`);
      issued.push(result.accessToken);
    }
    expect(storage.validateAccessToken(issued[0])).toMatchObject({
      ok: false,
      code: "evicted",
      deviceId: enrolled.deviceId,
    });
    expect(storage.validateAccessToken(issued.at(-1) as string).ok).toBe(true);
  });

  it("rejects unknown tokens and owner sk_ tokens", () => {
    expect(storage.validateAccessToken("at_nonexistent")).toEqual({
      ok: false,
      code: "unknown_token",
    });
    // The owner token is never an access token.
    storage.ensurePaired();
    expect(storage.validateAccessToken(storage.getToken() as string)).toEqual({
      ok: false,
      code: "unknown_token",
    });
  });

  it("rejects access tokens after device revocation", () => {
    const enrolled = enroll();
    expect(storage.validateAccessToken(enrolled.accessToken).ok).toBe(true);
    storage.revokeDevice(enrolled.deviceId);
    // Revocation prunes the device's access tokens; the token no longer exists.
    expect(storage.validateAccessToken(enrolled.accessToken)).toEqual({
      ok: false,
      code: "unknown_token",
    });
  });
});

describe("per-device revocation", () => {
  it("revokes one device without invalidating another", () => {
    const first = enroll();
    const second = enroll();

    expect(storage.revokeDevice(first.deviceId)).toEqual({ pairingCodeRevoked: false });
    expect(storage.validateAccessToken(first.accessToken)).toEqual({
      ok: false,
      code: "unknown_token",
    });
    expect(storage.validateAccessToken(second.accessToken).ok).toBe(true);
    expect(storage.revokeDevice(first.deviceId)).toBeNull(); // idempotent
  });
});

describe("owner credential persistence", () => {
  it("does not publish rotated in-memory state when persistence fails", () => {
    const enrolled = enroll();
    const oldOwner = storage.ensurePaired();
    const configPath = storage.getConfigPath();

    rmSync(configPath);
    mkdirSync(configPath);

    expect(() => storage.rotateToken()).toThrow();
    expect(storage.getToken()).toBe(oldOwner);
    expect(storage.validateAccessToken(enrolled.accessToken).ok).toBe(true);
  });
});

describe("redaction", () => {
  it("redacts access tokens and legacy device tokens from log strings", () => {
    const secret = "at_abcdefghijklmnopqrstuvwxyz";
    const redacted = redactLogString(`Bearer ${secret} failed`, 4096);
    expect(redacted).not.toContain(secret);
    expect(redacted).toContain("[REDACTED]");

    const dt = "dt_abcdefghijklmnopqrstuvwxyz";
    expect(redactLogString(`token=${dt}`, 4096)).not.toContain(dt);

    const sk = "sk_abcdefghijklmnopqrstuvwxyz";
    expect(redactLogString(`Authorization: Bearer ${sk}`, 4096)).not.toContain(sk);
  });
});
