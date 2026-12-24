import { generateKeyPairSync } from "node:crypto";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import {
  PUSH_ENVELOPE_LAYOUTS,
  PUSH_ENVELOPE_SUITE_BYTES,
  PUSH_MAX_PLAINTEXT_JSON_BYTES,
  encodePushPlaintextJSON,
  pushKeyId,
  sealPushEnvelope,
  type PushPlaintext,
} from "../src/shared/push/envelope.js";
import { hpkeOpen, hpkeOpenXWing, xwingPublicKey } from "../src/shared/push/hpke.js";
import type { PushSealSuite } from "../src/shared/push/suites.js";
import { openPushEnvelopeForTest } from "./helpers/push-envelope-open.js";

const vectorsDir = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "../../protocol/push/vectors",
);

interface TestKey {
  privateKey: string;
  publicKey: string;
  keyId: string;
}

interface HpkeCase {
  plaintext: string;
  aad: string;
  enc: string;
  ciphertext: string;
}

interface CryptoKitVectors {
  info: string;
  recipient: TestKey;
  cases: HpkeCase[];
  xwing: { recipient: TestKey; cases: HpkeCase[] };
}

const cryptokit = JSON.parse(
  readFileSync(path.join(vectorsDir, "cryptokit-hpke.json"), "utf8"),
) as CryptoKitVectors;
const info = Buffer.from(cryptokit.info, "base64url");
const keys = {
  "aes-256-gcm": cryptokit.recipient,
  "xwing-aes-256-gcm": cryptokit.xwing.recipient,
} satisfies Record<PushSealSuite, TestKey>;
const privateKey = (suite: PushSealSuite) => Buffer.from(keys[suite].privateKey, "base64url");
const publicKey = (suite: PushSealSuite) => Buffer.from(keys[suite].publicKey, "base64url");
const hpkeInput = (suite: PushSealSuite, vector: HpkeCase) => ({
  recipientPrivateKey: privateKey(suite),
  info,
  aad: Buffer.from(vector.aad, "base64url"),
  enc: Buffer.from(vector.enc, "base64url"),
  ciphertext: Buffer.from(vector.ciphertext, "base64url"),
});

function plaintext(overrides: Partial<PushPlaintext> = {}): PushPlaintext {
  return {
    v: 1,
    ts: 1_760_000_000_000,
    event: "blocked",
    kind: "permission",
    sessionId: "s_1",
    title: "Needs Approval",
    subtitle: "Fix the flaky test",
    body: "Waiting for your approval.",
    ...overrides,
  };
}

describe("push envelope v1 against CryptoKit", () => {
  it("opens every HPKE message CryptoKit sealed to the X25519 push key", () => {
    expect(cryptokit.cases.length).toBeGreaterThan(0);
    for (const vector of cryptokit.cases) {
      const opened = hpkeOpen(hpkeInput("aes-256-gcm", vector));
      expect(opened.toString("base64url")).toBe(vector.plaintext);
    }
  });

  it("opens every HPKE message CryptoKit sealed to the X-Wing push key", async () => {
    expect(cryptokit.xwing.cases.length).toBeGreaterThan(0);
    for (const vector of cryptokit.xwing.cases) {
      const opened = await hpkeOpenXWing(hpkeInput("xwing-aes-256-gcm", vector));
      expect(opened.toString("base64url")).toBe(vector.plaintext);
    }
  });

  it("derives the same key ids as CryptoKit, and the X-Wing public key from its seed", async () => {
    expect(pushKeyId(publicKey("aes-256-gcm"))).toBe(cryptokit.recipient.keyId);
    expect(pushKeyId(publicKey("xwing-aes-256-gcm"))).toBe(cryptokit.xwing.recipient.keyId);
    expect(await xwingPublicKey(privateKey("xwing-aes-256-gcm"))).toEqual(
      publicKey("xwing-aes-256-gcm"),
    );
  });
});

describe("sealPushEnvelope", () => {
  const { privateKey: signingKey, publicKey: serverPublicKey } = generateKeyPairSync("ed25519");
  const suites: PushSealSuite[] = ["aes-256-gcm", "xwing-aes-256-gcm"];

  it.each(suites)(
    "seals %s at one fixed size that verifies and opens to the plaintext",
    async (suite) => {
      const short = await sealPushEnvelope({
        suite,
        recipientPublicKey: publicKey(suite),
        plaintext: plaintext({ subtitle: "a" }),
        signingKey,
      });
      const long = await sealPushEnvelope({
        suite,
        recipientPublicKey: publicKey(suite),
        plaintext: plaintext({ subtitle: "b".repeat(300) }),
        signingKey,
      });
      const { envelopeBytes } = PUSH_ENVELOPE_LAYOUTS[suite];
      expect(Buffer.from(short, "base64url")).toHaveLength(envelopeBytes);
      expect(Buffer.from(long, "base64url")).toHaveLength(envelopeBytes);
      // Byte 0 names the suite, and `kid` the key of that suite.
      expect(Buffer.from(short, "base64url")[0]).toBe(PUSH_ENVELOPE_SUITE_BYTES[suite]);
      expect(Buffer.from(short, "base64url").subarray(1, 17).toString("base64url")).toBe(
        keys[suite].keyId,
      );

      const opened = await openPushEnvelopeForTest(short, {
        recipientPrivateKey: privateKey(suite),
        serverPublicKey,
      });
      expect(opened).toEqual(plaintext({ subtitle: "a" }));
    },
  );

  it("rejects a signature by another server key", async () => {
    const sealed = await sealPushEnvelope({
      suite: "xwing-aes-256-gcm",
      recipientPublicKey: publicKey("xwing-aes-256-gcm"),
      plaintext: plaintext(),
      signingKey,
    });
    const other = generateKeyPairSync("ed25519").publicKey;
    await expect(
      openPushEnvelopeForTest(sealed, {
        recipientPrivateKey: privateKey("xwing-aes-256-gcm"),
        serverPublicKey: other,
      }),
    ).rejects.toThrow("signature");
  });

  it("refuses a key that is not the suite's kind", async () => {
    for (const [suite, key] of [
      ["aes-256-gcm", publicKey("xwing-aes-256-gcm")],
      ["xwing-aes-256-gcm", publicKey("aes-256-gcm")],
      ["aes-256-gcm", Buffer.concat([publicKey("aes-256-gcm"), Buffer.alloc(1)])],
    ] as const) {
      await expect(
        sealPushEnvelope({ suite, recipientPublicKey: key, plaintext: plaintext(), signingKey }),
      ).rejects.toThrow(`${PUSH_ENVELOPE_LAYOUTS[suite].publicKeyBytes}-byte`);
    }
  });
});

describe("encodePushPlaintextJSON", () => {
  it("shortens a long session name first and keeps the rest", () => {
    const encoded = encodePushPlaintextJSON(plaintext({ subtitle: "名".repeat(400) }));
    expect(encoded.length).toBeLessThanOrEqual(PUSH_MAX_PLAINTEXT_JSON_BYTES);
    const decoded = JSON.parse(encoded.toString("utf8")) as PushPlaintext;
    expect(decoded.subtitle?.startsWith("名")).toBe(true);
    expect(decoded.body).toBe("Waiting for your approval.");
  });

  it("drops the session name, then shortens the body, when the body alone is too long", () => {
    const encoded = encodePushPlaintextJSON(plaintext({ body: "x".repeat(700) }));
    expect(encoded.length).toBeLessThanOrEqual(PUSH_MAX_PLAINTEXT_JSON_BYTES);
    const decoded = JSON.parse(encoded.toString("utf8")) as PushPlaintext;
    expect(decoded.subtitle).toBeUndefined();
    expect(decoded.body.length).toBeGreaterThan(300);
  });
});
