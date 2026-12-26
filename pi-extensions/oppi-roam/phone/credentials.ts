// Which files hold credentials: Oppi's rule, by a file's path and by what a private key starts with. A session's worker
// loads this too, so it takes the rule alone, not all of `core/oppi.js`.

export { hasHomeCredentialName, isCredentialPath, type ProtectedRoots } from "../core/credentials.js";

/** A private key under any name says so in its first line. Key files are small: only those are looked into. */
export const PRIVATE_KEY = /^\s*-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----/;
export const KEY_FILE_MAX = 64 * 1024;
/** How much of a file's start tells whether it is a key. */
export const KEY_START = 128;
export const isPrivateKey = (start: Uint8Array): boolean => PRIVATE_KEY.test(Buffer.from(start.subarray(0, KEY_START)).toString("latin1"));
/** Whether a file of `size` bytes that begins with `start` is a private key. */
export const holdsKey = (start: Uint8Array, size: number): boolean => size <= KEY_FILE_MAX && isPrivateKey(start);
