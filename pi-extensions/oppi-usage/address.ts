// Where a provider's requests go, told by its address alone, never by its name.

import { isLoopback } from "@earendil-works/pi-roam/v1";

/** Private IPv4 and IPv6 ranges, as `URL.hostname` writes them. */
const PRIVATE = /^(0\.0\.0\.0|10(\.\d+){3}|192\.168(\.\d+){2}|172\.(1[6-9]|2\d|3[01])(\.\d+){2}|169\.254(\.\d+){2}|\[(::|f[cd][0-9a-f]{2}:.*|fe[89ab][0-9a-f]:.*)\])$/;

/** `own`: the provider's own servers. `local`: this computer or its network. */
export function placeOf(address: string, hosts: readonly string[]): "own" | "local" | "other" {
  const url = URL.parse(address);
  if (url === null) return "other";
  if (isLoopback(url) || PRIVATE.test(url.hostname)) return "local";
  return url.protocol === "https:" && url.port === "" && hosts.includes(url.hostname) ? "own" : "other";
}
