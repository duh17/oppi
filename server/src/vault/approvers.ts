import { createHash, createPublicKey, randomBytes, type KeyObject } from "node:crypto";
import {
  chmodSync,
  closeSync,
  fsyncSync,
  lstatSync,
  mkdirSync,
  openSync,
  readFileSync,
  renameSync,
  writeSync,
} from "node:fs";
import { dirname } from "node:path";
import { XWING_PUBLIC_KEY_BYTES } from "../push/hpke.js";
import { VaultError } from "./errors.js";
import { vaultApproversFileTrusted, vaultBrokerFileTrusted, type VaultPaths } from "./paths.js";

/** Crockford Base32 alphabet (32 unambiguous characters, omitting I, L, O, U). */
const CROCKFORD_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
const CROCKFORD_SET = new Set(CROCKFORD_ALPHABET);
const ENROLLMENT_CODE_DOMAIN = Buffer.from("oppi-vault-enroll-v1\0", "utf8");

/** SPKI DER header for an uncompressed 65-byte P-256 (prime256v1) public key. */
const P256_SPKI_PREFIX = Buffer.from("3059301306072a8648ce3d020106082a8648ce3d030107034200", "hex");

export const P256_X963_BYTES = 65;
export const MAX_ENROLLMENT_CANDIDATES = 8;
export const ENROLLMENT_CANDIDATE_TTL_MS = 10 * 60 * 1000;

const HEX_32 = /^[0-9a-f]{32}$/;
const PRINTABLE_ASCII_WITH_SPACE = /^[\x20-\x7e]+$/;

export interface VaultBrokerKeyInfo {
  brokerKeyId: string;
  publicKeyB64: string;
}

export interface VaultApprover {
  id: string;
  label: string;
  publicKeyX963B64: string;
  enrolledAt: number;
  brokerKeyId: string;
}

export interface VaultApproverCandidate {
  publicKeyX963B64: string;
  label: string;
  createdAt: number;
  expiresAt: number;
}

export type VaultApproversState =
  | { status: "none"; gated: false; approvers: [] }
  | { status: "active"; gated: true; approvers: VaultApprover[] }
  | { status: "untrusted"; gated: true; approvers: []; error: string };

function atomicWriteFile(path: string, content: string, mode: number): void {
  mkdirSync(dirname(path), { recursive: true, mode: mode === 0o644 ? 0o755 : 0o700 });
  const temp = `${path}.${process.pid}.${randomBytes(4).toString("hex")}.tmp`;
  const fd = openSync(temp, "w", mode);
  try {
    writeSync(fd, Buffer.from(content, "utf8"));
    fsyncSync(fd);
  } finally {
    closeSync(fd);
  }
  try {
    chmodSync(temp, mode);
  } catch {
    /* keep created permissions when chmod is not permitted */
  }
  renameSync(temp, path);
}

/** First 16 bytes of SHA-256 of the raw 1,216-byte X-Wing public key, as 32 lowercase hex chars. */
export function brokerKeyIdForPublicKey(publicKey: Uint8Array): string {
  if (publicKey.length !== XWING_PUBLIC_KEY_BYTES) {
    throw new VaultError("bad_request", "Broker X-Wing public key must be 1216 bytes");
  }
  return createHash("sha256").update(publicKey).digest().subarray(0, 16).toString("hex");
}

/** Parse and curve-validate a 65-byte uncompressed X9.63 P-256 public key. */
export function parseP256PublicKeyX963(raw: Uint8Array): KeyObject {
  if (raw.length !== P256_X963_BYTES || raw[0] !== 0x04) {
    throw new VaultError(
      "bad_request",
      "Approver public key must be a 65-byte uncompressed P-256 key",
    );
  }
  try {
    return createPublicKey({
      key: Buffer.concat([P256_SPKI_PREFIX, raw]),
      format: "der",
      type: "spki",
    });
  } catch {
    throw new VaultError("bad_request", "Approver public key is not a valid P-256 curve point");
  }
}

/** Strictly decode a base64-encoded 65-byte uncompressed P-256 public key. */
export function decodeP256PublicKeyX963Base64(value: string): Buffer {
  if (
    typeof value !== "string" ||
    !/^[A-Za-z0-9+/]+={0,2}$/.test(value) ||
    value.length % 4 !== 0
  ) {
    throw new VaultError("bad_request", "Approver public key must be valid base64");
  }
  const raw = Buffer.from(value, "base64");
  if (raw.toString("base64") !== value) {
    throw new VaultError("bad_request", "Approver public key has non-canonical base64 encoding");
  }
  parseP256PublicKeyX963(raw);
  return raw;
}

/** First 16 bytes of SHA-256 of the 65-byte X9.63 P-256 public key, as 32 lowercase hex chars. */
export function approverIdForPublicKey(publicKeyX963: Uint8Array): string {
  parseP256PublicKeyX963(publicKeyX963);
  return createHash("sha256").update(publicKeyX963).digest().subarray(0, 16).toString("hex");
}

/** Printable ASCII device label (1..64 chars). */
export function validateApproverLabel(label: string): string {
  if (typeof label !== "string") {
    throw new VaultError("bad_request", "Approver label is required");
  }
  const trimmed = label.trim();
  if (trimmed.length === 0 || trimmed.length > 64) {
    throw new VaultError("bad_request", "Approver label must be between 1 and 64 characters");
  }
  if (!PRINTABLE_ASCII_WITH_SPACE.test(trimmed)) {
    throw new VaultError("bad_request", "Approver label must be printable ASCII");
  }
  return trimmed;
}

/** Encode the first 10 bytes (80 bits) as 16 Crockford Base32 chars grouped 4x4. */
function encodeCrockford80Bits(bytes: Uint8Array): string {
  if (bytes.length < 10) {
    throw new Error("Need at least 10 bytes for an 80-bit Crockford code");
  }
  const chars: string[] = [];
  for (let offset = 0; offset < 10; offset += 5) {
    const b0 = bytes[offset] ?? 0;
    const b1 = bytes[offset + 1] ?? 0;
    const b2 = bytes[offset + 2] ?? 0;
    const b3 = bytes[offset + 3] ?? 0;
    const b4 = bytes[offset + 4] ?? 0;
    const indices = [
      (b0 >> 3) & 31,
      ((b0 & 7) << 2) | (b1 >> 6),
      (b1 >> 1) & 31,
      ((b1 & 1) << 4) | (b2 >> 4),
      ((b2 & 15) << 1) | (b3 >> 7),
      (b3 >> 2) & 31,
      ((b3 & 3) << 3) | (b4 >> 5),
      b4 & 31,
    ];
    for (const idx of indices) {
      chars.push(CROCKFORD_ALPHABET.charAt(idx));
    }
  }
  const raw = chars.join("");
  return `${raw.slice(0, 4)}-${raw.slice(4, 8)}-${raw.slice(8, 12)}-${raw.slice(12, 16)}`;
}

/**
 * 80-bit enrollment code binding the broker's X-Wing public key B and the phone's P-256 key P:
 * `Crockford-base32(SHA-256("oppi-vault-enroll-v1\0" || B || P_x963))[:16]` formatted 4x4.
 */
export function computeEnrollmentCode(
  brokerPublicKey: Uint8Array,
  candidatePublicKeyX963: Uint8Array,
): string {
  if (brokerPublicKey.length !== XWING_PUBLIC_KEY_BYTES) {
    throw new VaultError("bad_request", "Broker public key must be 1216 bytes");
  }
  parseP256PublicKeyX963(candidatePublicKeyX963);
  const digest = createHash("sha256")
    .update(ENROLLMENT_CODE_DOMAIN)
    .update(brokerPublicKey)
    .update(candidatePublicKeyX963)
    .digest();
  return encodeCrockford80Bits(digest);
}

/** Normalize a typed enrollment code (ignores hyphens/whitespace, maps I/L->1, O->0). */
export function normalizeEnrollmentCode(input: string): string {
  if (typeof input !== "string") {
    throw new VaultError("bad_request", "Enrollment code is required");
  }
  const stripped = input
    .toUpperCase()
    .replace(/[\s-]+/g, "")
    .replace(/[IL]/g, "1")
    .replace(/O/g, "0");
  if (stripped.length !== 16) {
    throw new VaultError(
      "bad_request",
      "Enrollment code must be 16 Crockford Base32 characters (XXXX-XXXX-XXXX-XXXX)",
    );
  }
  for (const ch of stripped) {
    if (!CROCKFORD_SET.has(ch)) {
      throw new VaultError("bad_request", `Enrollment code contains invalid character: ${ch}`);
    }
  }
  return `${stripped.slice(0, 4)}-${stripped.slice(4, 8)}-${stripped.slice(8, 12)}-${stripped.slice(12, 16)}`;
}

/** Write the broker's X-Wing public key into the broker's home (0600) for root to read. */
export function writeBrokerPublicKeyFile(
  paths: VaultPaths,
  publicKey: Uint8Array,
): VaultBrokerKeyInfo {
  const brokerKeyId = brokerKeyIdForPublicKey(publicKey);
  const publicKeyB64 = Buffer.from(publicKey).toString("base64");
  const payload = `${JSON.stringify({ version: 1, brokerKeyId, publicKeyB64 }, null, 2)}\n`;
  atomicWriteFile(paths.brokerPublicKeyPath, payload, 0o600);
  return { brokerKeyId, publicKeyB64 };
}

/** Read the broker's X-Wing public key from the broker's home (root CLI). */
export function readBrokerPublicKeyFile(
  paths: VaultPaths,
  options: { expectedRoleUid?: number } = {},
): {
  brokerKeyId: string;
  publicKey: Buffer;
  publicKeyB64: string;
} {
  try {
    lstatSync(paths.brokerPublicKeyPath);
  } catch (error) {
    if ((error as NodeJS.ErrnoException | undefined)?.code === "ENOENT") {
      throw new VaultError(
        "unavailable",
        "Broker public key file is missing; start the vault broker first",
      );
    }
    throw new VaultError("unavailable", "Broker public key file could not be inspected");
  }
  const trust = vaultBrokerFileTrusted(paths, paths.brokerPublicKeyPath, options.expectedRoleUid);
  if (!trust.trusted) {
    throw new VaultError("unavailable", `Broker public key file is untrusted (${trust.error})`);
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(paths.brokerPublicKeyPath, "utf8"));
  } catch {
    throw new VaultError("unavailable", "Broker public key file is unreadable or corrupt");
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new VaultError("unavailable", "Broker public key file is corrupt");
  }
  const record = parsed as Record<string, unknown>;
  if (record.version !== 1 || typeof record.publicKeyB64 !== "string") {
    throw new VaultError("unavailable", "Broker public key file has an unsupported format");
  }
  const publicKey = Buffer.from(record.publicKeyB64, "base64");
  if (
    publicKey.length !== XWING_PUBLIC_KEY_BYTES ||
    publicKey.toString("base64") !== record.publicKeyB64
  ) {
    throw new VaultError("unavailable", "Broker public key file has an invalid X-Wing key");
  }
  const brokerKeyId = brokerKeyIdForPublicKey(publicKey);
  if (record.brokerKeyId !== brokerKeyId) {
    throw new VaultError("unavailable", "Broker public key id does not match public key");
  }
  return { brokerKeyId, publicKey, publicKeyB64: record.publicKeyB64 };
}

/** Read unexpired enrollment candidates written by the broker. */
export function readApproverCandidates(
  paths: VaultPaths,
  now: () => number = Date.now,
  options: { expectedRoleUid?: number; strictTrust?: boolean } = {},
): VaultApproverCandidate[] {
  try {
    lstatSync(paths.candidatesPath);
  } catch (error) {
    if ((error as NodeJS.ErrnoException | undefined)?.code === "ENOENT") {
      return [];
    }
    if (options.strictTrust) {
      throw new VaultError("unavailable", "Approver candidates file could not be inspected");
    }
    return [];
  }
  const trust = vaultBrokerFileTrusted(paths, paths.candidatesPath, options.expectedRoleUid);
  if (!trust.trusted) {
    if (options.strictTrust) {
      throw new VaultError("unavailable", `Approver candidates file is untrusted (${trust.error})`);
    }
    return [];
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(paths.candidatesPath, "utf8"));
  } catch {
    return [];
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) return [];
  const record = parsed as { version?: unknown; candidates?: unknown };
  if (record.version !== 1 || !Array.isArray(record.candidates)) return [];
  const currentTime = now();
  const valid: VaultApproverCandidate[] = [];
  for (const entry of record.candidates) {
    if (typeof entry !== "object" || entry === null || Array.isArray(entry)) continue;
    const item = entry as Partial<VaultApproverCandidate>;
    if (
      typeof item.publicKeyX963B64 !== "string" ||
      typeof item.label !== "string" ||
      typeof item.createdAt !== "number" ||
      typeof item.expiresAt !== "number" ||
      !Number.isFinite(item.createdAt) ||
      !Number.isFinite(item.expiresAt) ||
      item.expiresAt <= currentTime
    ) {
      continue;
    }
    try {
      decodeP256PublicKeyX963Base64(item.publicKeyX963B64);
      const label = validateApproverLabel(item.label);
      valid.push({
        publicKeyX963B64: item.publicKeyX963B64,
        label,
        createdAt: item.createdAt,
        expiresAt: item.expiresAt,
      });
    } catch {
      continue;
    }
  }
  return valid;
}

/** Record an enrollment candidate in the broker's home (mode 0600, max 8, 10-minute expiry). */
export function recordApproverCandidate(
  paths: VaultPaths,
  input: { publicKeyX963: string; label: string },
  now: () => number = Date.now,
): { id: string; label: string; expiresAt: number } {
  const publicKey = decodeP256PublicKeyX963Base64(input.publicKeyX963);
  const label = validateApproverLabel(input.label);
  const currentTime = now();
  const expiresAt = currentTime + ENROLLMENT_CANDIDATE_TTL_MS;
  const existing = readApproverCandidates(paths, () => currentTime).filter(
    (candidate) => candidate.publicKeyX963B64 !== input.publicKeyX963,
  );
  existing.push({
    publicKeyX963B64: input.publicKeyX963,
    label,
    createdAt: currentTime,
    expiresAt,
  });
  existing.sort((left, right) => left.createdAt - right.createdAt);
  while (existing.length > MAX_ENROLLMENT_CANDIDATES) {
    existing.shift();
  }
  const payload = `${JSON.stringify({ version: 1, candidates: existing }, null, 2)}\n`;
  atomicWriteFile(paths.candidatesPath, payload, 0o600);
  return {
    id: approverIdForPublicKey(publicKey),
    label,
    expiresAt,
  };
}

/**
 * Read root-owned `approvers.json`, failing closed on any trust or parse failure:
 * - Missing (`ENOENT`): `status: "none", gated: false` (slice 1 behaviour).
 * - Exists and trusted with >=1 valid approver: `status: "active", gated: true`.
 * - Exists and untrusted (not regular file, wrong owner/mode in production) or corrupt:
 *   `status: "untrusted", gated: true, approvers: []` -> gates everything and accepts no approvals.
 */
export function readVaultApprovers(paths: VaultPaths): VaultApproversState {
  let stat;
  try {
    stat = lstatSync(paths.approversPath);
  } catch (error) {
    if ((error as NodeJS.ErrnoException | undefined)?.code === "ENOENT") {
      return { status: "none", gated: false, approvers: [] };
    }
    return {
      status: "untrusted",
      gated: true,
      approvers: [],
      error: "approvers.json could not be inspected",
    };
  }
  if (!stat.isFile()) {
    return {
      status: "untrusted",
      gated: true,
      approvers: [],
      error: "approvers.json is not a regular file",
    };
  }
  if (!vaultApproversFileTrusted(paths)) {
    return {
      status: "untrusted",
      gated: true,
      approvers: [],
      error: "approvers.json is not root-owned or is writable by non-root",
    };
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(paths.approversPath, "utf8"));
  } catch {
    return {
      status: "untrusted",
      gated: true,
      approvers: [],
      error: "approvers.json is corrupt JSON",
    };
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    return {
      status: "untrusted",
      gated: true,
      approvers: [],
      error: "approvers.json must be an object",
    };
  }
  const record = parsed as { version?: unknown; approvers?: unknown };
  if (record.version !== 1 || !Array.isArray(record.approvers)) {
    return {
      status: "untrusted",
      gated: true,
      approvers: [],
      error: "approvers.json has an invalid version or approvers list",
    };
  }
  const approvers: VaultApprover[] = [];
  const seenIds = new Set<string>();
  for (const entry of record.approvers) {
    if (typeof entry !== "object" || entry === null || Array.isArray(entry)) {
      return {
        status: "untrusted",
        gated: true,
        approvers: [],
        error: "approvers.json contains a malformed entry",
      };
    }
    const item = entry as Partial<VaultApprover>;
    if (
      typeof item.id !== "string" ||
      !HEX_32.test(item.id) ||
      typeof item.publicKeyX963B64 !== "string" ||
      typeof item.label !== "string" ||
      typeof item.enrolledAt !== "number" ||
      !Number.isFinite(item.enrolledAt) ||
      item.enrolledAt <= 0 ||
      typeof item.brokerKeyId !== "string" ||
      !HEX_32.test(item.brokerKeyId)
    ) {
      return {
        status: "untrusted",
        gated: true,
        approvers: [],
        error: "approvers.json contains an invalid approver entry",
      };
    }
    let publicKey: Buffer;
    let label: string;
    try {
      publicKey = decodeP256PublicKeyX963Base64(item.publicKeyX963B64);
      label = validateApproverLabel(item.label);
    } catch {
      return {
        status: "untrusted",
        gated: true,
        approvers: [],
        error: "approvers.json contains an invalid public key or label",
      };
    }
    const expectedId = approverIdForPublicKey(publicKey);
    if (item.id !== expectedId || seenIds.has(item.id)) {
      return {
        status: "untrusted",
        gated: true,
        approvers: [],
        error: "approvers.json contains a mismatched or duplicate approver id",
      };
    }
    seenIds.add(item.id);
    approvers.push({
      id: item.id,
      label,
      publicKeyX963B64: item.publicKeyX963B64,
      enrolledAt: item.enrolledAt,
      brokerKeyId: item.brokerKeyId,
    });
  }
  if (approvers.length === 0) {
    return { status: "none", gated: false, approvers: [] };
  }
  return { status: "active", gated: true, approvers };
}

/** Write root-owned `approvers.json` atomically. */
export function writeVaultApprovers(paths: VaultPaths, approvers: readonly VaultApprover[]): void {
  const mode = paths.mode === "test" ? 0o600 : 0o644;
  const payload = `${JSON.stringify({ version: 1, approvers }, null, 2)}\n`;
  atomicWriteFile(paths.approversPath, payload, mode);
}
