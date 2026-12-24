// A reporter's requests: it says what to ask, and the sign-in is put on here, so a mistake in a reporter sends it nowhere else.

import { createHmac, randomBytes } from "node:crypto";

/** One request's sign-in, as Pi Roam gave it. */
export type Auth = { readonly apiKey?: string; readonly headers: Readonly<Record<string, string>> };

export type SignedInit = {
  /** GET unless given. */
  readonly method?: "GET" | "POST";
  readonly headers?: Readonly<Record<string, string>>;
  readonly body?: string;
  /** The header that takes the key as it is ("x-api-key"); left out: `authorization`, after "Bearer". */
  readonly keyHeader?: string;
};
/** Asks `target`, an address or a path on the provider's own server. Any status is an answer; a redirect is a failure. */
export type SignedRequest = (target: string, init?: SignedInit) => Promise<Response>;

/** An answer longer than this is a failure. */
const LIMIT_BYTES = 262_144;
/** A server that takes longer to say anything is taken for one that is away. */
const PROBE_MS = 3_000;
/** For this process alone: a digest says whether two sign-ins are one, and nothing to anybody else. */
const DIGEST_KEY = randomBytes(32);

/** Requests with `auth` to `hosts` alone, a path to the first of them, until `signal`. No error has a word of the sign-in. */
export function requestsTo(hosts: readonly string[], auth: Auth, signal: AbortSignal): SignedRequest {
  return async (target, { method = "GET", headers, body, keyHeader } = {}) => {
    const url = URL.parse(target, `https://${hosts[0]}`);
    if (url === null || url.protocol !== "https:" || url.port !== "" || url.username !== "" || url.password !== "" || !hosts.includes(url.hostname)) throw new Error("usage: not a server this sign-in may go to");
    try {
      const sent = new Headers(headers);
      if (auth.apiKey) sent.set(keyHeader ?? "authorization", keyHeader === undefined ? `Bearer ${auth.apiKey}` : auth.apiKey);
      for (const [name, value] of Object.entries(auth.headers)) sent.set(name, value);
      const response = await fetch(url, { method, headers: sent, redirect: "error", signal, ...(body === undefined ? {} : { body }) });
      const parts: Uint8Array[] = [];
      let size = 0;
      for await (const part of response.body ?? []) {
        size += part.length;
        if (size > LIMIT_BYTES) throw new Error("too long");
        parts.push(part);
      }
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
