/**
 * The HPKE suites a push envelope can carry (protocol/push/spec.md §2.1). Byte 0 names one, and
 * each has one envelope length (`PUSH_ENVELOPE_LAYOUTS`).
 *
 * A phone lists the suites it can open in `PUT /me/push-registration` `suites`. The server seals
 * each push with the first of `PUSH_SEAL_SUITES` that the phone can open (`pushSealSuitesFor`)
 * and this server can seal at the moment (`PushSender`), and sends nothing to a registration
 * that can open none of them.
 */
import type { PushRegistration, PushSuite } from "../types.js";

/** Every suite, oldest first. */
export const PUSH_SUITES: readonly PushSuite[] = [
  "chacha20-poly1305",
  "aes-256-gcm",
  "xwing-aes-256-gcm",
];

/**
 * The suites this server seals, preferred first: X-Wing, the post-quantum hybrid, then
 * AES-256-GCM over X25519. `node:crypto` (Bun and Node) has no ChaCha20-Poly1305.
 */
export const PUSH_SEAL_SUITES = [
  "xwing-aes-256-gcm",
  "aes-256-gcm",
] as const satisfies readonly PushSuite[];

export type PushSealSuite = (typeof PUSH_SEAL_SUITES)[number];

/**
 * The suites in `PUSH_SEAL_SUITES` order that `registration` can open: the ones it listed whose
 * key it registered. X-Wing needs `pqPublicKey`; the X25519 key is always there.
 */
export function pushSealSuitesFor(
  registration: Pick<PushRegistration, "suites" | "pqPublicKey">,
): PushSealSuite[] {
  return PUSH_SEAL_SUITES.filter(
    (suite) =>
      registration.suites.includes(suite) &&
      (suite !== "xwing-aes-256-gcm" || registration.pqPublicKey !== undefined),
  );
}

/**
 * The suites a phone listed that this server can name, deduplicated; undefined unless `value`
 * is an array of strings. Names this server does not know are dropped: a newer app may list a
 * suite this server cannot seal with.
 */
export function parsePushSuites(value: unknown): PushSuite[] | undefined {
  if (!Array.isArray(value) || !value.every((entry) => typeof entry === "string")) {
    return undefined;
  }
  return [...new Set<string>(value)].filter((entry): entry is PushSuite =>
    (PUSH_SUITES as readonly string[]).includes(entry),
  );
}
