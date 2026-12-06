/**
 * Pairing codes (`oppi pair --code`): 12 Crockford base32 characters, 60 random bits, typed on
 * the device with the server address. `POST /pair/code` trades the code for the signed invite
 * over the code slot's pairing token; each enrollment with that token spends one of the code's
 * uses (one by default, up to `MAX_PAIRING_CODE_USES`), and the last one clears the slot.
 *
 * Only the code's hash is stored and compared. There is no per-code failure count: an attacker
 * who could burn a code by guessing wrong would lock out the person it was minted for. Guessing
 * is bounded instead by the code's 60 bits and the per-source limits on `POST /pair/code`.
 */

import { createHash, randomInt, timingSafeEqual } from "node:crypto";

/** Crockford base32 digits: no I, L, O or U. */
const ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
const PAIRING_CODE_LENGTH = 12;
/** Long enough to type a code and an address on a phone. */
export const DEFAULT_PAIRING_CODE_TTL_MS = 10 * 60_000;
/**
 * Most devices one code may pair (`--max-uses`). One paired device already has full access, so
 * the bound does not change what a leaked code grants; it caps how many devices the owner must
 * find and revoke afterwards. Ten covers a review panel or a small team's hand-off.
 */
export const MAX_PAIRING_CODE_USES = 10;

/** A fresh code, ungrouped. */
export function generatePairingCode(): string {
  let code = "";
  for (let index = 0; index < PAIRING_CODE_LENGTH; index += 1) code += ALPHABET[randomInt(32)];
  return code;
}

/** `XXXX-XXXX-XXXX`, the form people read and type. */
export function formatPairingCode(code: string): string {
  return [code.slice(0, 4), code.slice(4, 8), code.slice(8)].join("-");
}

/**
 * The code as typed, in canonical form: uppercase, spaces and dashes removed, and the Crockford
 * look-alikes read as digits (O as 0, I and L as 1). Undefined unless 12 base32 digits remain.
 */
export function normalizePairingCode(input: string): string | undefined {
  const code = input.toUpperCase().replace(/[\s-]/g, "").replace(/O/g, "0").replace(/[IL]/g, "1");
  if (code.length !== PAIRING_CODE_LENGTH) return undefined;
  for (const char of code) if (!ALPHABET.includes(char)) return undefined;
  return code;
}

export function hashPairingCode(normalizedCode: string): string {
  return `sha256:${createHash("sha256").update(normalizedCode, "utf8").digest("hex")}`;
}

/** Whether `candidate`, as typed, is the code `codeHash` was made from. Constant time. */
export function pairingCodeMatches(candidate: string, codeHash: string): boolean {
  const normalized = normalizePairingCode(candidate);
  const actual = Buffer.from(hashPairingCode(normalized ?? ""), "utf8");
  const expected = Buffer.from(codeHash, "utf8");
  return (
    actual.length === expected.length &&
    timingSafeEqual(actual, expected) &&
    normalized !== undefined
  );
}
