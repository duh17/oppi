import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  hpkeOpen,
  hpkeOpenXWing,
  hpkeSeal,
  hpkeSealXWing,
  x25519PublicKey,
  xwingDecapsulate,
  xwingPublicKey,
} from "../src/shared/push/hpke.js";

interface KnownAnswer {
  mode: number;
  kem_id: number;
  kdf_id: number;
  aead_id: number;
  info: string;
  skRm: string;
  pkRm: string;
  skEm: string;
  enc: string;
  encryption: { aad: string; pt: string; ct: string };
}

const vector = JSON.parse(
  readFileSync(new URL("./fixtures/hpke-cfrg-x25519-aes256gcm.json", import.meta.url), "utf8"),
) as KnownAnswer;
const hex = (value: string) => Buffer.from(value, "hex");

describe("HPKE base mode, X25519 / HKDF-SHA256 / AES-256-GCM", () => {
  it("is the CFRG vector for this suite", () => {
    expect([vector.mode, vector.kem_id, vector.kdf_id, vector.aead_id]).toEqual([0, 0x20, 1, 2]);
    expect(x25519PublicKey(hex(vector.skRm)).toString("hex")).toBe(vector.pkRm);
  });

  it("seals to the published enc and ciphertext", () => {
    const sealed = hpkeSeal({
      recipientPublicKey: hex(vector.pkRm),
      info: hex(vector.info),
      aad: hex(vector.encryption.aad),
      plaintext: hex(vector.encryption.pt),
      ephemeralPrivateKey: hex(vector.skEm),
    });
    expect(sealed.enc.toString("hex")).toBe(vector.enc);
    expect(sealed.ciphertext.toString("hex")).toBe(vector.encryption.ct);
  });

  it("opens the published ciphertext and refuses altered inputs", () => {
    const input = {
      recipientPrivateKey: hex(vector.skRm),
      enc: hex(vector.enc),
      info: hex(vector.info),
      aad: hex(vector.encryption.aad),
      ciphertext: hex(vector.encryption.ct),
    };
    expect(hpkeOpen(input).toString("hex")).toBe(vector.encryption.pt);

    const flipped = Buffer.from(input.ciphertext);
    flipped[0] ^= 0x01;
    expect(() => hpkeOpen({ ...input, ciphertext: flipped })).toThrow();
    expect(() => hpkeOpen({ ...input, aad: Buffer.from("Count-1") })).toThrow();
    expect(() => hpkeOpen({ ...input, info: Buffer.alloc(0) })).toThrow();
    expect(() => hpkeOpen({ ...input, ciphertext: input.ciphertext.subarray(0, 15) })).toThrow(
      "too short",
    );
  });
});

/** The KEM part of the HPKE working group's X-Wing entry; see the fixture's `_source`. */
interface XWingKnownAnswer {
  mode: number;
  kem_id: number;
  kdf_id: number;
  skRm: string;
  pkRm: string;
  enc: string;
  shared_secret: string;
}

const xwing = JSON.parse(
  readFileSync(new URL("./fixtures/hpke-wg-xwing-hkdf-sha256.json", import.meta.url), "utf8"),
) as XWingKnownAnswer;

describe("X-Wing (ML-KEM-768 + X25519), the HPKE working group's vector", () => {
  it("is the vector for this KEM", () => {
    expect([xwing.mode, xwing.kem_id, xwing.kdf_id]).toEqual([0, 0x647a, 1]);
  });

  it("derives the published public key from the 32-byte seed", async () => {
    expect((await xwingPublicKey(hex(xwing.skRm))).toString("hex")).toBe(xwing.pkRm);
  });

  it("decapsulates the published enc to the published shared secret", async () => {
    expect((await xwingDecapsulate(hex(xwing.skRm), hex(xwing.enc))).toString("hex")).toBe(
      xwing.shared_secret,
    );
  });
});

describe("HPKE base mode, X-Wing / HKDF-SHA256 / AES-256-GCM", () => {
  const info = Buffer.from("oppi-push-envelope-v1");
  const aad = Buffer.from("version || kid");
  const plaintext = Buffer.from("sealed with ML-KEM-768 and X25519");

  it("opens what it sealed to the vector's key, and refuses altered inputs", async () => {
    const sealed = await hpkeSealXWing({
      recipientPublicKey: hex(xwing.pkRm),
      info,
      aad,
      plaintext,
    });
    expect(sealed.enc).toHaveLength(1120);
    const input = {
      recipientPrivateKey: hex(xwing.skRm),
      enc: sealed.enc,
      info,
      aad,
      ciphertext: sealed.ciphertext,
    };
    expect(await hpkeOpenXWing(input)).toEqual(plaintext);

    // One flip in the ML-KEM ciphertext, one in the X25519 one: either half changes the secret.
    for (const offset of [5, 1100]) {
      const enc = Buffer.from(sealed.enc);
      enc[offset] ^= 0x01;
      await expect(hpkeOpenXWing({ ...input, enc })).rejects.toThrow();
    }
    await expect(hpkeOpenXWing({ ...input, aad: Buffer.from("other") })).rejects.toThrow();
    await expect(hpkeOpenXWing({ ...input, info: Buffer.alloc(0) })).rejects.toThrow();
  });

  it("refuses to seal to an X25519-sized key", async () => {
    await expect(
      hpkeSealXWing({ recipientPublicKey: Buffer.alloc(32, 9), info, aad, plaintext }),
    ).rejects.toThrow("1216");
  });
});

describe("HPKE X25519 validation (RFC 9180 section 7.1.4)", () => {
  // A low-order point: every scalar maps it to the all-zero shared secret.
  const zeroPoint = Buffer.alloc(32);

  it("refuses to seal to a low-order public key", () => {
    expect(() =>
      hpkeSeal({
        recipientPublicKey: zeroPoint,
        info: Buffer.alloc(0),
        aad: Buffer.alloc(0),
        plaintext: Buffer.from("x"),
      }),
    ).toThrow("shared secret");
  });

  it("refuses to open a low-order enc", () => {
    expect(() =>
      hpkeOpen({
        recipientPrivateKey: hex(vector.skRm),
        enc: zeroPoint,
        info: hex(vector.info),
        aad: hex(vector.encryption.aad),
        ciphertext: hex(vector.encryption.ct),
      }),
    ).toThrow("shared secret");
  });
});
