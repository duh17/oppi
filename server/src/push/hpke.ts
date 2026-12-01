/**
 * HPKE (RFC 9180) base mode, single shot, with HKDF-SHA256 0x0001, AES-256-GCM 0x0002, and one
 * of two KEMs:
 *
 * - DHKEM(X25519, HKDF-SHA256) 0x0020, for envelope suite 0x02. CryptoKit has no named constant
 *   for that pair; PushEnvelope.swift builds it with
 *   `HPKE.Ciphersuite(kem: .Curve25519_HKDF_SHA256, kdf: .HKDF_SHA256, aead: .AES_GCM_256)`.
 * - X-Wing 0x647a (ML-KEM-768 with X25519), for envelope suite 0x03:
 *   draft-connolly-cfrg-xwing-kem-11, which draft-ietf-hpke-pq-05 names MLKEM768-X25519 under
 *   the same id. CryptoKit: `HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256`.
 *
 * `node:crypto` X25519, HMAC-SHA256, SHA3-256, and AES-256-GCM, and WebCrypto ML-KEM-768,
 * composed as the RFC and the X-Wing draft specify; no primitive math here. The AEAD is
 * `createCipheriv("aes-256-gcm")`, which Bun and Node both have: Bun's has no
 * ChaCha20-Poly1305, which is why the envelope's older suite could not stay on the server once
 * the third-party cipher went. ML-KEM goes through WebCrypto (`subtle.encapsulateBits`), the
 * one ML-KEM API Bun and Node 24.7+ share; it is asynchronous, so X-Wing sealing is too. A
 * runtime without it (Node before 24.7) fails `xwingSealUnavailable`, and the server seals
 * suite 0x02 there instead.
 *
 * Checked against the CFRG's test vector for DHKEM(X25519)/AES-256-GCM (RFC 9180 Appendix A
 * has none for this suite) and the HPKE working group's X-Wing vector, in
 * tests/push-hpke.test.ts. Single shot means sequence number 0, so the nonce is `base_nonce`
 * (§5.2) and no context outlives one call.
 */

import {
  createCipheriv,
  createDecipheriv,
  createHash,
  createHmac,
  createPrivateKey,
  createPublicKey,
  diffieHellman,
  generateKeyPairSync,
  subtle,
  type KeyObject,
  type webcrypto,
} from "node:crypto";

/** Npk, Nsk, Nenc, and Nsecret of DHKEM(X25519, HKDF-SHA256) (§7.1). */
export const HPKE_X25519_KEY_BYTES = 32;
const HPKE_KEY_BYTES = 32; // Nk for AES-256-GCM (§7.3)
const HPKE_NONCE_BYTES = 12; // Nn
export const HPKE_TAG_BYTES = 16; // Nt

const MODE_BASE = 0x00;
const KEM_X25519 = 0x0020;
const KEM_XWING = 0x647a;
const KDF_ID = 0x0001;
const AEAD_ID = 0x0002;
const LABEL_VERSION = Buffer.from("HPKE-v1", "ascii");

function i2osp(value: number, length: number): Buffer {
  const out = Buffer.alloc(length);
  out.writeUIntBE(value, 0, length);
  return out;
}

const X25519_KEM_SUITE_ID = Buffer.concat([Buffer.from("KEM", "ascii"), i2osp(KEM_X25519, 2)]); // §4.1

/** §5.1: the KEM is part of the suite id, so the two suites' keys never coincide. */
function hpkeSuiteId(kemId: number): Buffer {
  return Buffer.concat([
    Buffer.from("HPKE", "ascii"),
    i2osp(kemId, 2),
    i2osp(KDF_ID, 2),
    i2osp(AEAD_ID, 2),
  ]);
}
const X25519_HPKE_SUITE_ID = hpkeSuiteId(KEM_X25519);
const XWING_HPKE_SUITE_ID = hpkeSuiteId(KEM_XWING);

// HKDF (RFC 5869) over HMAC-SHA256. An empty salt is an empty HMAC key, which HMAC pads to
// the same block as RFC 5869's HashLen zero bytes.
function extract(salt: Uint8Array, ikm: Uint8Array): Buffer {
  return createHmac("sha256", salt).update(ikm).digest();
}

function expand(prk: Uint8Array, info: Uint8Array, length: number): Buffer {
  const blocks: Buffer[] = [];
  let previous = Buffer.alloc(0);
  for (let counter = 1; blocks.length * 32 < length; counter++) {
    previous = createHmac("sha256", prk)
      .update(previous)
      .update(info)
      .update(Buffer.of(counter))
      .digest();
    blocks.push(previous);
  }
  return Buffer.concat(blocks).subarray(0, length);
}

// §4: LabeledExtract and LabeledExpand.
function labeledExtract(suiteId: Buffer, salt: Uint8Array, label: string, ikm: Uint8Array): Buffer {
  return extract(salt, Buffer.concat([LABEL_VERSION, suiteId, Buffer.from(label, "ascii"), ikm]));
}

function labeledExpand(
  suiteId: Buffer,
  prk: Uint8Array,
  label: string,
  info: Uint8Array,
  length: number,
): Buffer {
  const labeledInfo = Buffer.concat([
    i2osp(length, 2),
    LABEL_VERSION,
    suiteId,
    Buffer.from(label, "ascii"),
    info,
  ]);
  return expand(prk, labeledInfo, length);
}

// X25519 keys as KeyObjects, from raw 32-byte strings (RFC 8410 DER wrappers).
const X25519_PKCS8_PREFIX = Buffer.from("302e020100300506032b656e04220420", "hex");
const X25519_SPKI_PREFIX = Buffer.from("302a300506032b656e032100", "hex");

function x25519Private(raw: Uint8Array): KeyObject {
  if (raw.length !== HPKE_X25519_KEY_BYTES) throw new Error("X25519 private key must be 32 bytes");
  return createPrivateKey({
    key: Buffer.concat([X25519_PKCS8_PREFIX, raw]),
    format: "der",
    type: "pkcs8",
  });
}

/** §7.1.1 DeserializePublicKey: any 32-byte string; §7.1.4 checks the DH output instead. */
function x25519Public(raw: Uint8Array): KeyObject {
  if (raw.length !== HPKE_X25519_KEY_BYTES) throw new Error("X25519 public key must be 32 bytes");
  return createPublicKey({
    key: Buffer.concat([X25519_SPKI_PREFIX, raw]),
    format: "der",
    type: "spki",
  });
}

/** §7.1.1 SerializePublicKey. */
function rawPublicKey(key: KeyObject): Buffer {
  const { x } = createPublicKey(key).export({ format: "jwk" });
  if (typeof x !== "string") throw new Error("X25519 key has no public part");
  return Buffer.from(x, "base64url");
}

/** The raw X25519 public key of a raw private key. */
export function x25519PublicKey(privateKey: Uint8Array): Buffer {
  return rawPublicKey(x25519Private(privateKey));
}

/** DH with the §7.1.4 check: abort on an all-zero shared secret (a low-order public key). */
function dh(privateKey: KeyObject, publicKey: KeyObject): Buffer {
  let shared: Buffer;
  try {
    shared = diffieHellman({ privateKey, publicKey });
  } catch {
    // OpenSSL also refuses an all-zero X25519 result; same failure either way.
    throw new Error("X25519 shared secret is invalid");
  }
  if (shared.every((byte) => byte === 0)) throw new Error("X25519 shared secret is invalid");
  return shared;
}

/** §4.1 ExtractAndExpand. */
function extractAndExpand(dhOutput: Buffer, kemContext: Buffer): Buffer {
  const eaePrk = labeledExtract(X25519_KEM_SUITE_ID, Buffer.alloc(0), "eae_prk", dhOutput);
  return labeledExpand(
    X25519_KEM_SUITE_ID,
    eaePrk,
    "shared_secret",
    kemContext,
    HPKE_X25519_KEY_BYTES,
  );
}

/** §5.1 KeySchedule for mode_base (empty psk and psk_id); the exporter secret is unused. */
function keySchedule(
  suiteId: Buffer,
  sharedSecret: Buffer,
  info: Uint8Array,
): { key: Buffer; nonce: Buffer } {
  const pskIdHash = labeledExtract(suiteId, Buffer.alloc(0), "psk_id_hash", Buffer.alloc(0));
  const infoHash = labeledExtract(suiteId, Buffer.alloc(0), "info_hash", info);
  const context = Buffer.concat([Buffer.of(MODE_BASE), pskIdHash, infoHash]);
  const secret = labeledExtract(suiteId, sharedSecret, "secret", Buffer.alloc(0));
  return {
    key: labeledExpand(suiteId, secret, "key", context, HPKE_KEY_BYTES),
    nonce: labeledExpand(suiteId, secret, "base_nonce", context, HPKE_NONCE_BYTES),
  };
}

/** §6.1 SealBase for AES-256-GCM: ciphertext ‖ tag, as §5.2 Seal returns it. */
function aeadSeal(key: Buffer, nonce: Buffer, aad: Uint8Array, plaintext: Uint8Array): Buffer {
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  cipher.setAAD(aad);
  const ciphertext = Buffer.concat([cipher.update(plaintext), cipher.final()]);
  return Buffer.concat([ciphertext, cipher.getAuthTag()]);
}

/** §6.1 OpenBase for AES-256-GCM; `final` rejects a wrong key, `enc`, aad, or ciphertext. */
function aeadOpen(key: Buffer, nonce: Buffer, aad: Uint8Array, sealed: Uint8Array): Buffer {
  if (sealed.length < HPKE_TAG_BYTES) throw new Error("HPKE ciphertext too short");
  const split = sealed.length - HPKE_TAG_BYTES;
  const decipher = createDecipheriv("aes-256-gcm", key, nonce);
  decipher.setAAD(aad);
  decipher.setAuthTag(sealed.subarray(split));
  return Buffer.concat([decipher.update(sealed.subarray(0, split)), decipher.final()]);
}

/**
 * §6.1 SealBase with DHKEM(X25519): `enc` (32 bytes) and the ciphertext (plaintext length + 16).
 * `ephemeralPrivateKey` is fixed only by a known-answer test; production omits it and gets a
 * fresh key (§4.1 Encap, GenerateKeyPair).
 */
export function hpkeSeal(input: {
  recipientPublicKey: Uint8Array;
  info: Uint8Array;
  aad: Uint8Array;
  plaintext: Uint8Array;
  ephemeralPrivateKey?: Uint8Array;
}): { enc: Buffer; ciphertext: Buffer } {
  const pkR = x25519Public(input.recipientPublicKey);
  const skE = input.ephemeralPrivateKey
    ? x25519Private(input.ephemeralPrivateKey)
    : generateKeyPairSync("x25519").privateKey;
  // §4.1 Encap.
  const enc = rawPublicKey(skE);
  const kemContext = Buffer.concat([enc, input.recipientPublicKey]);
  const sharedSecret = extractAndExpand(dh(skE, pkR), kemContext);

  const { key, nonce } = keySchedule(X25519_HPKE_SUITE_ID, sharedSecret, input.info);
  return { enc, ciphertext: aeadSeal(key, nonce, input.aad, input.plaintext) };
}

/**
 * §6.1 OpenBase with DHKEM(X25519). Throws when the key, `enc`, or ciphertext is wrong. Tests
 * and tools only.
 */
export function hpkeOpen(input: {
  recipientPrivateKey: Uint8Array;
  enc: Uint8Array;
  info: Uint8Array;
  aad: Uint8Array;
  ciphertext: Uint8Array;
}): Buffer {
  const skR = x25519Private(input.recipientPrivateKey);
  // §4.1 Decap.
  const kemContext = Buffer.concat([input.enc, rawPublicKey(skR)]);
  const sharedSecret = extractAndExpand(dh(skR, x25519Public(input.enc)), kemContext);

  const { key, nonce } = keySchedule(X25519_HPKE_SUITE_ID, sharedSecret, input.info);
  return aeadOpen(key, nonce, input.aad, input.ciphertext);
}

// X-Wing, draft-connolly-cfrg-xwing-kem-11 (section numbers below are the draft's).

/** §5.1: the public key is the ML-KEM-768 encapsulation key (1,184 bytes), then X25519's (32). */
export const XWING_PUBLIC_KEY_BYTES = 1216;
/** §5.1: `enc` is the ML-KEM-768 ciphertext (1,088 bytes), then the ephemeral X25519 key (32). */
export const XWING_ENC_BYTES = 1120;
/** §5.2: the private key is a 32-byte seed (CryptoKit's `seedRepresentation`). */
const XWING_SEED_BYTES = 32;
const MLKEM768_PUBLIC_KEY_BYTES = 1184;
const MLKEM768_CIPHERTEXT_BYTES = 1088;
const ML_KEM_768 = { name: "ML-KEM-768" };
/** §5.3 XWingLabel, the six ASCII bytes `\.//^\`. */
const XWING_LABEL = Buffer.from("5c2e2f2f5e5c", "hex");

/** §5.3 Combiner. */
function xwingCombiner(ssM: Uint8Array, ssX: Uint8Array, ctX: Uint8Array, pkX: Uint8Array): Buffer {
  return createHash("sha3-256")
    .update(ssM)
    .update(ssX)
    .update(ctX)
    .update(pkX)
    .update(XWING_LABEL)
    .digest();
}

/**
 * §5.4 Encapsulate: X25519 to the key's last 32 bytes, as DHKEM does, and ML-KEM-768 to its
 * first 1,184. X-Wing is not a DHKEM, so its shared secret is HPKE's, with no ExtractAndExpand
 * (§5.6).
 */
async function xwingEncapsulate(
  publicKey: Uint8Array,
): Promise<{ sharedSecret: Buffer; enc: Buffer }> {
  if (publicKey.length !== XWING_PUBLIC_KEY_BYTES) {
    throw new Error("X-Wing public key must be 1216 bytes");
  }
  const pkM = publicKey.subarray(0, MLKEM768_PUBLIC_KEY_BYTES);
  const pkX = publicKey.subarray(MLKEM768_PUBLIC_KEY_BYTES);
  const ekX = generateKeyPairSync("x25519").privateKey;
  const ctX = rawPublicKey(ekX);
  const ssX = dh(ekX, x25519Public(pkX));
  const mlKemKey = await subtle.importKey("raw-public", pkM, ML_KEM_768, false, [
    "encapsulateBits",
  ]);
  const { sharedKey, ciphertext } = await subtle.encapsulateBits(ML_KEM_768, mlKemKey);
  const ctM = Buffer.from(ciphertext);
  if (ctM.length !== MLKEM768_CIPHERTEXT_BYTES) throw new Error("unexpected ML-KEM-768 output");
  return {
    sharedSecret: xwingCombiner(Buffer.from(sharedKey), ssX, ctX, pkX),
    enc: Buffer.concat([ctM, ctX]),
  };
}

/** §5.2 expandDecapsulationKey: SHAKE256 of the seed gives ML-KEM-768's (d, z), then X25519's key. */
async function xwingExpand(
  seed: Uint8Array,
): Promise<{ mlKem: webcrypto.CryptoKey; skX: KeyObject; pkX: Buffer }> {
  if (seed.length !== XWING_SEED_BYTES) throw new Error("X-Wing private key must be 32 bytes");
  const expanded = createHash("shake256", { outputLength: 96 }).update(seed).digest();
  const mlKem = await subtle.importKey("raw-seed", expanded.subarray(0, 64), ML_KEM_768, true, [
    "decapsulateBits",
  ]);
  const skX = x25519Private(expanded.subarray(64, 96));
  return { mlKem, skX, pkX: rawPublicKey(skX) };
}

/** §5.2 the public key of a 32-byte seed. Tests and tools only. */
export async function xwingPublicKey(seed: Uint8Array): Promise<Buffer> {
  const { mlKem, pkX } = await xwingExpand(seed);
  const publicKey = await subtle.getPublicKey(mlKem, ["encapsulateBits"]);
  return Buffer.concat([Buffer.from(await subtle.exportKey("raw-public", publicKey)), pkX]);
}

/** §5.5 Decapsulate. Tests and tools only. */
export async function xwingDecapsulate(seed: Uint8Array, enc: Uint8Array): Promise<Buffer> {
  if (enc.length !== XWING_ENC_BYTES) throw new Error("X-Wing enc must be 1120 bytes");
  const { mlKem, skX, pkX } = await xwingExpand(seed);
  const ctM = enc.subarray(0, MLKEM768_CIPHERTEXT_BYTES);
  const ctX = enc.subarray(MLKEM768_CIPHERTEXT_BYTES);
  const ssM = await subtle.decapsulateBits(ML_KEM_768, mlKem, ctM);
  return xwingCombiner(Buffer.from(ssM), dh(skX, x25519Public(ctX)), ctX, pkX);
}

/** §6.1 SealBase with X-Wing: `enc` (1,120 bytes) and the ciphertext (plaintext length + 16). */
export async function hpkeSealXWing(input: {
  recipientPublicKey: Uint8Array;
  info: Uint8Array;
  aad: Uint8Array;
  plaintext: Uint8Array;
}): Promise<{ enc: Buffer; ciphertext: Buffer }> {
  const { sharedSecret, enc } = await xwingEncapsulate(input.recipientPublicKey);
  const { key, nonce } = keySchedule(XWING_HPKE_SUITE_ID, sharedSecret, input.info);
  return { enc, ciphertext: aeadSeal(key, nonce, input.aad, input.plaintext) };
}

/**
 * §6.1 OpenBase with X-Wing; `recipientPrivateKey` is the 32-byte seed. Throws when the key,
 * `enc`, or ciphertext is wrong. Tests and tools only.
 */
export async function hpkeOpenXWing(input: {
  recipientPrivateKey: Uint8Array;
  enc: Uint8Array;
  info: Uint8Array;
  aad: Uint8Array;
  ciphertext: Uint8Array;
}): Promise<Buffer> {
  const sharedSecret = await xwingDecapsulate(input.recipientPrivateKey, input.enc);
  const { key, nonce } = keySchedule(XWING_HPKE_SUITE_ID, sharedSecret, input.info);
  return aeadOpen(key, nonce, input.aad, input.ciphertext);
}

/**
 * Seals one message with X-Wing to a fresh key pair: the whole path a push takes. Resolves to why
 * this runtime cannot (Node before 24.7 has no WebCrypto ML-KEM), or undefined when it can.
 */
export async function xwingSealUnavailable(): Promise<string | undefined> {
  try {
    const { publicKey } = (await subtle.generateKey(ML_KEM_768, true, [
      "encapsulateBits",
      "decapsulateBits",
    ])) as webcrypto.CryptoKeyPair;
    const pkM = Buffer.from(await subtle.exportKey("raw-public", publicKey));
    const pkX = rawPublicKey(generateKeyPairSync("x25519").privateKey);
    await hpkeSealXWing({
      recipientPublicKey: Buffer.concat([pkM, pkX]),
      info: Buffer.alloc(0),
      aad: Buffer.alloc(0),
      plaintext: Buffer.alloc(0),
    });
    return undefined;
  } catch (error: unknown) {
    return error instanceof Error ? error.message : String(error);
  }
}
