// Which files hold credentials: Oppi's rule, by a file's path and by what a private key starts with. A session's worker
// loads this too, so it takes the rule alone, not all of `core/oppi.js`.

export { isCredentialPath, type ProtectedRoots } from "../core/credentials.js";

/** A private key under any name says so in its first line. Key files are small: only those are looked into. */
const PRIVATE_KEY = /^\s*-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----/;
export const KEY_FILE_MAX = 64 * 1024;
export const isPrivateKey = (start: Uint8Array): boolean => PRIVATE_KEY.test(Buffer.from(start.subarray(0, 128)).toString("latin1"));
