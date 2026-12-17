import { createHash } from "node:crypto";
import { HPKE_TAG_BYTES, XWING_ENC_BYTES, hpkeOpenXWing, hpkeSealXWing } from "../push/hpke.js";
import { brokerKeyIdForPublicKey } from "./approvers.js";
import { VaultError } from "./errors.js";

const SEAL_INFO_PREFIX = "oppi-vault-seal-v1";
const MAX_SEALED_CIPHERTEXT_BYTES = 64 * 1024;
const STRICT_BASE64 = /^[A-Za-z0-9+/]+={0,2}$/;

/** HPKE `info` binding the seal to the vault seal domain and broker key id. */
export function vaultSealInfo(brokerKeyId: string): Buffer {
  return Buffer.from(`${SEAL_INFO_PREFIX}${brokerKeyId}`, "utf8");
}

/** HPKE `aad` binding the seal to the target provider id. */
export function vaultSealAad(providerId: string): Buffer {
  return Buffer.from(providerId, "utf8");
}

/** Lowercase hex SHA-256 of `enc || ct`, carried in the approval payload as `sealedDigest`. */
export function computeSealedDigest(enc: Uint8Array, ciphertext: Uint8Array): string {
  return createHash("sha256").update(enc).update(ciphertext).digest("hex");
}

function decodeStrictBase64(value: string, label: string): Buffer {
  if (
    typeof value !== "string" ||
    value.length === 0 ||
    value.length % 4 !== 0 ||
    !STRICT_BASE64.test(value)
  ) {
    throw new VaultError("bad_request", `${label} must be valid base64`);
  }
  const decoded = Buffer.from(value, "base64");
  if (decoded.toString("base64") !== value) {
    throw new VaultError("bad_request", `${label} has non-canonical base64 encoding`);
  }
  return decoded;
}

/** Seal an API key to a broker's X-Wing public key (used by tests and CLI helpers). */
export async function sealApiKeyForBroker(input: {
  brokerPublicKey: Uint8Array;
  providerId: string;
  apiKey: string;
}): Promise<{ enc: string; ct: string; sealedDigest: string }> {
  const brokerKeyId = brokerKeyIdForPublicKey(input.brokerPublicKey);
  const plaintext = Buffer.from(JSON.stringify({ v: 1, key: input.apiKey }), "utf8");
  const { enc, ciphertext } = await hpkeSealXWing({
    recipientPublicKey: input.brokerPublicKey,
    info: vaultSealInfo(brokerKeyId),
    aad: vaultSealAad(input.providerId),
    plaintext,
  });
  return {
    enc: enc.toString("base64"),
    ct: ciphertext.toString("base64"),
    sealedDigest: computeSealedDigest(enc, ciphertext),
  };
}

/**
 * Open an X-Wing HPKE-sealed API key inside the broker. Validates lengths, decrypts with
 * `info = "oppi-vault-seal-v1" || brokerKeyId` and `aad = providerId`, parses `{ v: 1, key }`,
 * and returns the trimmed API key alongside `sealedDigest = SHA-256(enc || ct)`.
 */
export async function openSealedApiKey(input: {
  brokerSeed: Uint8Array;
  brokerKeyId: string;
  providerId: string;
  encB64: string;
  ctB64: string;
}): Promise<{ apiKey: string; sealedDigest: string }> {
  const enc = decodeStrictBase64(input.encB64, "enc");
  if (enc.length !== XWING_ENC_BYTES) {
    throw new VaultError("bad_request", `Sealed key enc must be ${XWING_ENC_BYTES} bytes`);
  }
  const ct = decodeStrictBase64(input.ctB64, "ct");
  if (ct.length < HPKE_TAG_BYTES || ct.length > MAX_SEALED_CIPHERTEXT_BYTES) {
    throw new VaultError("bad_request", "Sealed key ciphertext has an invalid length");
  }
  const sealedDigest = computeSealedDigest(enc, ct);
  let plaintext: Buffer;
  try {
    plaintext = await hpkeOpenXWing({
      recipientPrivateKey: input.brokerSeed,
      enc,
      info: vaultSealInfo(input.brokerKeyId),
      aad: vaultSealAad(input.providerId),
      ciphertext: ct,
    });
  } catch {
    throw new VaultError(
      "bad_request",
      "Could not decrypt sealed API key for this broker and provider",
    );
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(plaintext.toString("utf8"));
  } catch {
    throw new VaultError("bad_request", "Sealed API key payload is not valid JSON");
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new VaultError("bad_request", "Sealed API key payload must be an object");
  }
  const record = parsed as { v?: unknown; key?: unknown };
  if (record.v !== 1 || typeof record.key !== "string") {
    throw new VaultError("bad_request", "Sealed API key payload must have v: 1 and a string key");
  }
  const apiKey = record.key.trim();
  if (apiKey.length === 0) {
    throw new VaultError("bad_request", "Sealed API key cannot be empty");
  }
  return { apiKey, sealedDigest };
}
