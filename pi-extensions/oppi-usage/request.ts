// A reporter's requests: it says what to ask, and the sign-in is put on here, so a mistake in a reporter sends it nowhere else.

import { createHmac, randomBytes } from "node:crypto";
import { refusalOf } from "./report.ts";

/** One request's sign-in, as Pi Roam gave it. */
export type Auth = { readonly apiKey?: string; readonly headers: Readonly<Record<string, string>> };

export type SignedInit = {
  /** GET unless given. */
  readonly method?: "GET" | "POST";
  readonly headers?: Readonly<Record<string, string>>;
  readonly body?: string;
  /** The header that takes the key as it is ("x-api-key"); left out: `authorization`, after "Bearer". */
  readonly keyHeader?: string;
  /**
   * Headers whose value the sign-in itself holds, when it is a JSON Web Token: each with the way to that claim. One that
   * isn't there is left out. A reporter names it and never sees it.
   */
  readonly claimHeaders?: Readonly<Record<string, readonly string[]>>;
};
/** Asks `target`, an address or a path on the provider's own server. Any status is an answer; a redirect is a failure. */
export type SignedRequest = (target: string, init?: SignedInit) => Promise<Response>;

/** Whether `at` is less than `ms` ago; a clock set back makes nothing last longer. */
export const within = (at: number | undefined, ms: number): boolean => at !== undefined && Date.now() >= at && Date.now() - at < ms;

/** The addresses that refused one sign-in: since when, for how long, and with which status. */
export type Refused = Map<string, { readonly at: number; readonly ms: number; readonly status: number }>;

/** An answer longer than this is a failure. */
const LIMIT_BYTES = 262_144;
/** A server that takes longer to say anything is taken for one that is away. */
const PROBE_MS = 3_000;
/** For this process alone: a digest says whether two sign-ins are one, and nothing to anybody else. */
const DIGEST_KEY = randomBytes(32);

/** The text at `path` in what the token `token` says of itself; `undefined`: there is none that fits a header. */
function claimOf(token: string, path: readonly string[]): string | undefined {
  try {
    let value: unknown = JSON.parse(Buffer.from(token.split(".")[1] ?? "", "base64url").toString());
    for (const key of path) value = (value as Record<string, unknown>)[key];
    return typeof value === "string" && /^[\w.:-]{1,128}$/.test(value) ? value : undefined;
  } catch {
    return undefined;
  }
}

/**
 * Requests with `auth` to `hosts` alone, a path to the first of them, until `signal`. No error has a word of the sign-in.
 * An address in `refused` isn't asked again before its time: it answers as it did, with the seconds left.
 */
export function requestsTo(hosts: readonly string[], auth: Auth, signal: AbortSignal, refused: Refused): SignedRequest {
  return async (target, { method = "GET", headers, body, keyHeader, claimHeaders = {} } = {}) => {
    const url = URL.parse(target, `https://${hosts[0]}`);
    if (url === null || url.protocol !== "https:" || url.port !== "" || url.username !== "" || url.password !== "" || !hosts.includes(url.hostname)) throw new Error("usage: not a server this sign-in may go to");
    const no = method === "GET" ? refused.get(url.href) : undefined;
    if (no !== undefined && within(no.at, no.ms)) return new Response(null, { status: no.status, headers: { "retry-after": `${Math.ceil((no.at + no.ms - Date.now()) / 1_000)}` } });
    try {
      const sent = new Headers(headers);
      if (auth.apiKey) sent.set(keyHeader ?? "authorization", keyHeader === undefined ? `Bearer ${auth.apiKey}` : auth.apiKey);
      for (const [name, path] of Object.entries(claimHeaders)) {
        const claim = claimOf(auth.apiKey ?? "", path);
        if (claim === undefined) sent.delete(name);
        else sent.set(name, claim);
      }
      for (const [name, value] of Object.entries(auth.headers)) sent.set(name, value);
      const response = await fetch(url, { method, headers: sent, redirect: "error", signal, ...(body === undefined ? {} : { body }) });
      const parts: Uint8Array[] = [];
      let size = 0;
      for await (const part of response.body ?? []) {
        size += part.length;
        if (size > LIMIT_BYTES) throw new Error("too long");
        parts.push(part);
      }
      const at = Date.now();
      const refusal = method === "GET" ? refusalOf({ refused: response.status, retryAfter: response.headers.get("retry-after") }, at) : undefined;
      if (refusal !== undefined) refused.set(url.href, { at, ms: refusal.ms, status: response.status });
      return new Response(size === 0 ? null : Buffer.concat(parts, size), { status: response.status, headers: response.headers });
    } catch {
      throw new Error("usage: the request failed");
    }
  };
}

/** Whether every one of `hosts` answers now, asked without a sign-in. */
export async function allAnswer(hosts: readonly string[], signal: AbortSignal): Promise<boolean> {
  const soon = AbortSignal.any([signal, AbortSignal.timeout(PROBE_MS)]);
  const answers = async (host: string) => (await fetch(`https://${host}/`, { method: "HEAD", redirect: "manual", signal: soon })).status < 500;
  return (await Promise.all(hosts.map((host) => answers(host).catch(() => false)))).every(Boolean);
}

/** Tells one sign-in at `host` from another, without keeping it. */
export const digestOf = (host: string, { apiKey, headers }: Auth): string => createHmac("sha256", DIGEST_KEY).update(JSON.stringify([host, apiKey, headers])).digest("base64");
