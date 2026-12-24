import { generateKeyPairSync, sign } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import {
  checkPushRegistration,
  pushRegistrationMessage,
  pushRegistrationPqMessage,
} from "../src/shared/push/registration.js";
import { Storage } from "../src/storage.js";
import type { DevicePublicKey } from "../src/types.js";

const vectors = JSON.parse(
  readFileSync(
    new URL("../../protocol/push/vectors/server-envelopes.json", import.meta.url),
    "utf8",
  ),
) as {
  registrationSignature: {
    input: {
      deviceId: string;
      serverFingerprint: string;
      keyId: string;
      publicKey: string;
      sendToken: string;
      relay: string;
      issuedAt: number;
    };
    message: string;
  };
  registrationPqSignature: {
    input: {
      deviceId: string;
      serverFingerprint: string;
      keyId: string;
      publicKey: string;
      pqKeyId: string;
      pqPublicKey: string;
      sendToken: string;
      relay: string;
      issuedAt: number;
    };
    message: string;
  };
};

describe("push registration signature", () => {
  it("signs the bytes in the committed vector the Apple client also builds", () => {
    const { input, message } = vectors.registrationSignature;
    expect(
      pushRegistrationMessage({ ...input, publicKey: Buffer.from(input.publicKey, "base64url") }),
    ).toEqual(Buffer.from(message, "base64url"));
  });

  function signedRegistration(body: Record<string, unknown> = {}) {
    const keys = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const jwk = keys.publicKey.export({ format: "jwk" }) as { x: string; y: string };
    const devicePublicKey: DevicePublicKey = { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y };
    const { input } = vectors.registrationSignature;
    const signature = sign(
      "sha256",
      pushRegistrationMessage({ ...input, publicKey: Buffer.from(input.publicKey, "base64url") }),
      { key: keys.privateKey, dsaEncoding: "ieee-p1363" },
    ).toString("base64url");
    return checkPushRegistration({
      body: { ...input, signature, ...body },
      deviceId: input.deviceId,
      devicePublicKey,
      serverFingerprint: input.serverFingerprint,
      primaryRelay: input.relay,
      now: input.issuedAt,
    });
  }

  it("keeps the events this server sends and ignores names it does not know", () => {
    expect(
      signedRegistration({ events: ["notify", "done", "blocked", "notify", "future_event"] }),
    ).toMatchObject({ ok: true, events: ["notify", "blocked"] });
  });

  it("keeps the suites this server knows and ignores the rest", () => {
    expect(
      signedRegistration({
        events: ["blocked"],
        suites: ["aes-256-gcm", "rot13", "aes-256-gcm", "chacha20-poly1305"],
      }),
    ).toMatchObject({ ok: true, suites: ["aes-256-gcm", "chacha20-poly1305"] });
  });

  it("accepts a registration that names no suites, which then gets no alert", () => {
    expect(signedRegistration({ events: ["blocked"] })).toMatchObject({ ok: true, suites: [] });
    expect(signedRegistration({ events: ["blocked"], suites: "aes-256-gcm" })).toMatchObject({
      ok: false,
      status: 400,
    });
  });

  it("refuses a registration that does not list its events", () => {
    expect(signedRegistration()).toMatchObject({ ok: false, status: 400 });
    expect(signedRegistration({ events: "blocked" })).toMatchObject({ ok: false, status: 400 });
    expect(signedRegistration({ events: ["blocked", 1] })).toMatchObject({
      ok: false,
      status: 400,
    });
  });

  it("rejects a stale issuedAt even when the device signed it", () => {
    const keys = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const jwk = keys.publicKey.export({ format: "jwk" }) as { x: string; y: string };
    const devicePublicKey: DevicePublicKey = { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y };
    const { input } = vectors.registrationSignature;
    const issuedAt = input.issuedAt;
    const signature = sign(
      "sha256",
      pushRegistrationMessage({
        ...input,
        publicKey: Buffer.from(input.publicKey, "base64url"),
        issuedAt,
      }),
      { key: keys.privateKey, dsaEncoding: "ieee-p1363" },
    ).toString("base64url");
    const body = { ...input, issuedAt, signature, events: ["blocked"] };
    const check = (now: number) =>
      checkPushRegistration({
        body,
        deviceId: input.deviceId,
        devicePublicKey,
        serverFingerprint: input.serverFingerprint,
        primaryRelay: input.relay,
        now,
      });

    expect(check(issuedAt + 60_000).ok).toBe(true);
    expect(check(issuedAt + 11 * 60_000)).toMatchObject({ ok: false, status: 401 });
  });
});

describe("post-quantum push key in the registration", () => {
  const { input, message } = vectors.registrationPqSignature;
  const bytes = (value: string) => Buffer.from(value, "base64url");
  /** Another X-Wing key: what a proxy on the paired channel would put in. */
  const swapped = JSON.parse(
    readFileSync(
      new URL("../../protocol/push/vectors/cryptokit-hpke.json", import.meta.url),
      "utf8",
    ),
  ).xwing.other as { publicKey: string; keyId: string };

  function register(
    options: {
      body?: Record<string, unknown>;
      signed?: { pqKeyId: string; pqPublicKey: string };
    } = {},
  ) {
    const keys = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const jwk = keys.publicKey.export({ format: "jwk" }) as { x: string; y: string };
    const devicePublicKey: DevicePublicKey = { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y };
    const signWith = (bytesToSign: Buffer) =>
      sign("sha256", bytesToSign, { key: keys.privateKey, dsaEncoding: "ieee-p1363" }).toString(
        "base64url",
      );
    const signedPq = options.signed ?? input;
    return checkPushRegistration({
      body: {
        ...input,
        signature: signWith(
          pushRegistrationMessage({ ...input, publicKey: bytes(input.publicKey) }),
        ),
        pqSignature: signWith(
          pushRegistrationPqMessage({
            ...input,
            pqKeyId: signedPq.pqKeyId,
            pqPublicKey: bytes(signedPq.pqPublicKey),
          }),
        ),
        events: ["blocked"],
        suites: ["aes-256-gcm", "xwing-aes-256-gcm"],
        ...options.body,
      },
      deviceId: input.deviceId,
      devicePublicKey,
      serverFingerprint: input.serverFingerprint,
      primaryRelay: input.relay,
      now: input.issuedAt,
    });
  }

  it("signs the bytes in the committed vector the Apple client also builds", () => {
    expect(pushRegistrationPqMessage({ ...input, pqPublicKey: bytes(input.pqPublicKey) })).toEqual(
      bytes(message),
    );
  });

  it("keeps an X-Wing key the device signed, beside the X25519 key", () => {
    expect(register()).toMatchObject({
      ok: true,
      keyId: input.keyId,
      suites: ["aes-256-gcm", "xwing-aes-256-gcm"],
      pq: { keyId: input.pqKeyId, publicKey: input.pqPublicKey },
    });
    // Without one, the registration is what an older app sends.
    const plain = register({
      body: { pqKeyId: undefined, pqPublicKey: undefined, pqSignature: undefined },
    });
    expect(plain).toMatchObject({ ok: true });
    expect(plain).not.toHaveProperty("pq");
  });

  it("refuses an X-Wing key that is incomplete or not one", () => {
    expect(register({ body: { pqSignature: undefined } })).toMatchObject({
      ok: false,
      status: 400,
    });
    expect(register({ body: { pqKeyId: undefined } })).toMatchObject({ ok: false, status: 400 });
    // An X25519 key in the X-Wing field, with its own kid.
    expect(
      register({ body: { pqKeyId: input.keyId, pqPublicKey: input.publicKey } }),
    ).toMatchObject({ ok: false, status: 400 });
    expect(register({ body: { pqKeyId: swapped.keyId } })).toMatchObject({
      ok: false,
      status: 400,
    });
  });

  it("refuses an X-Wing key the device did not sign", () => {
    // A proxy swaps in its own key and kid; the device signed the original.
    expect(
      register({ body: { pqKeyId: swapped.keyId, pqPublicKey: swapped.publicKey } }),
    ).toMatchObject({ ok: false, status: 401, error: "bad_signature" });
    // The device's first signature is sound, the second is over another key.
    expect(
      register({ signed: { pqKeyId: swapped.keyId, pqPublicKey: swapped.publicKey } }),
    ).toMatchObject({ ok: false, status: 401, error: "bad_signature" });
    expect(register({ body: { pqSignature: "AAAA" } })).toMatchObject({
      ok: false,
      status: 401,
    });
  });
});

describe("push registration storage", () => {
  let dataDir: string;
  let storage: Storage;

  beforeEach(() => {
    dataDir = mkdtempSync(join(tmpdir(), "oppi-push-registration-"));
    storage = new Storage(dataDir);
    storage.ensurePaired();
  });

  afterEach(() => rmSync(dataDir, { recursive: true, force: true }));

  function enroll(): string {
    const jwk = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({
      format: "jwk",
    }) as { x: string; y: string };
    const enrolled = storage.enrollViaPairing(storage.issuePairingToken(), {
      publicKey: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y },
    });
    if (!enrolled) throw new Error("enrollment failed");
    return enrolled.deviceId;
  }

  function register(deviceId: string, keyId = "kid-1", sendToken = "osp1.r.p.one") {
    return storage.setPushRegistration({
      deviceId,
      keyId,
      publicKey: "pk",
      sendToken,
      events: ["blocked"],
      suites: ["aes-256-gcm"],
    });
  }

  it("revoking a device removes only its push registration", () => {
    const phone = enroll();
    const ipad = enroll();
    register(phone);
    register(ipad, "kid-ipad", "osp1.r.p.ipad");

    expect(storage.revokeDevice(phone)).toEqual({ pairingCodeRevoked: false });

    expect(storage.getPushRegistrations().map((entry) => entry.deviceId)).toEqual([ipad]);
    expect(register(phone)).toBe(false);
  });

  it("keeps an X-Wing key across a reload, and drops one stored without its kid", () => {
    const phone = enroll();
    storage.setPushRegistration({
      deviceId: phone,
      keyId: "kid-1",
      publicKey: "pk",
      sendToken: "osp1.r.p.one",
      events: ["blocked"],
      suites: ["aes-256-gcm", "xwing-aes-256-gcm"],
      pqKeyId: "pq-kid",
      pqPublicKey: "pq-pk",
    });
    expect(new Storage(dataDir).getPushRegistrations()[0]).toMatchObject({
      suites: ["aes-256-gcm", "xwing-aes-256-gcm"],
      pqKeyId: "pq-kid",
      pqPublicKey: "pq-pk",
    });

    storage.setPushRegistration({
      ...storage.getPushRegistrations()[0]!,
      pqKeyId: "",
    });
    const reloaded = new Storage(dataDir).getPushRegistrations()[0];
    expect(reloaded).not.toHaveProperty("pqKeyId");
    expect(reloaded).not.toHaveProperty("pqPublicKey");
  });

  it("drops a stored event this server does not send, keeping the rest", () => {
    const configPath = join(dataDir, "config.json");
    const raw = JSON.parse(readFileSync(configPath, "utf8")) as Record<string, unknown>;
    raw.pushRegistrations = [
      {
        deviceId: "dev_old",
        keyId: "kid-old",
        publicKey: "pk-old",
        sendToken: "osp1.r.p.old",
        registeredAt: 1,
        events: ["blocked", "vault_changed"],
        suites: ["aes-256-gcm"],
      },
    ];
    writeFileSync(configPath, JSON.stringify(raw));

    expect(new Storage(dataDir).getPushRegistrations()).toEqual([
      expect.objectContaining({ deviceId: "dev_old", events: ["blocked"] }),
    ]);
  });

  it("a 410 for an old send token does not remove a newer registration", () => {
    const phone = enroll();
    register(phone, "kid-1", "osp1.r.p.old");
    register(phone, "kid-1", "osp1.r.p.new");

    expect(storage.removePushRegistration(phone, "osp1.r.p.old")).toBeNull();
    expect(storage.getPushRegistrations()).toHaveLength(1);
  });
});
