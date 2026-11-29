import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { hpkeOpen, hpkeSeal, x25519PublicKey } from "../src/push/hpke.js";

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
  readFileSync(
    new URL("./fixtures/hpke-cfrg-x25519-aes256gcm.json", import.meta.url),
    "utf8",
  ),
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
