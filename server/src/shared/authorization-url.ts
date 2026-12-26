import { isLoopbackHostname } from "./loopback-host.js";

/**
 * Authorization URLs are opened in a browser on the server or the phone.
 * Allow https anywhere and http only on loopback (local OAuth callback servers).
 */
export function isSafeAuthorizationUrl(value: string): boolean {
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return false;
  }
  if (url.protocol === "https:") return true;
  return url.protocol === "http:" && isLoopbackHostname(url.hostname);
}
