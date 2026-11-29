/**
 * The HPKE AEAD suites a push envelope can carry (protocol/push/spec.md §2.1). Every suite uses
 * a 16-byte tag, so an envelope is 641 bytes whichever one sealed it.
 *
 * A phone lists the suites it can open in `PUT /me/push-registration` `suites`; the server seals
 * with `PUSH_SEAL_SUITE` and sends nothing to a registration that does not list it.
 */
import type { PushSuite } from "../types.js";

/** Every suite, oldest first. */
export const PUSH_SUITES: readonly PushSuite[] = ["chacha20-poly1305", "aes-256-gcm"];

/** The suite this server seals with. `node:crypto` (Bun and Node) has no ChaCha20-Poly1305. */
export const PUSH_SEAL_SUITE: PushSuite = "aes-256-gcm";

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
