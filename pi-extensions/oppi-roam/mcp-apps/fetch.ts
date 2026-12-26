// How this plugin reaches an MCP server: by https at a public address, or at this computer itself where a person's own
// settings name that. The address is looked at after its name is resolved, for the very connection that is made, so no name
// that points into a private network, now or in a moment, leads there; and again at each redirect.

import { lookup as resolve } from "node:dns";
import { Agent as HttpAgent, type IncomingMessage, request as httpRequest } from "node:http";
import { Agent as HttpsAgent, request as httpsRequest } from "node:https";
import { BlockList, isIP, type LookupFunction } from "node:net";
import { Readable } from "node:stream";

const REDIRECTS_MAX = 3;

const LOOPBACK = new BlockList();
LOOPBACK.addSubnet("127.0.0.0", 8, "ipv4");
LOOPBACK.addAddress("::1", "ipv6");
/** What isn't on the public internet, or no single computer there (IANA's special-purpose registries). */
const SPECIAL = new BlockList();
for (const [net, bits] of [["0.0.0.0", 8], ["10.0.0.0", 8], ["100.64.0.0", 10], ["127.0.0.0", 8], ["169.254.0.0", 16], ["172.16.0.0", 12], ["192.0.0.0", 24], ["192.0.2.0", 24], ["192.88.99.0", 24], ["192.168.0.0", 16], ["198.18.0.0", 15], ["198.51.100.0", 24], ["203.0.113.0", 24], ["224.0.0.0", 3]] as const) SPECIAL.addSubnet(net, bits, "ipv4");
/** Of the public range, those that carry an IPv4 address or are for tests and documents. */
for (const [net, bits] of [["2001::", 23], ["2001:db8::", 32], ["2002::", 16], ["3fff::", 20]] as const) SPECIAL.addSubnet(net, bits, "ipv6");
const PUBLIC6 = new BlockList();
PUBLIC6.addSubnet("2000::", 3, "ipv6");

export const isLoopbackAddress = (address: string): boolean => isIP(address) !== 0 && LOOPBACK.check(address, isIP(address) === 6 ? "ipv6" : "ipv4");
export function isPublicAddress(address: string): boolean {
  const family = isIP(address);
  if (family === 4) return !SPECIAL.check(address, "ipv4");
  return family === 6 && PUBLIC6.check(address, "ipv6") && !SPECIAL.check(address, "ipv6");
}
const hostOf = ({ hostname }: URL) => hostname.replace(/^\[|\]$/g, "");
/** Whether `url` names this computer itself, by a name or an address that can mean nothing else. */
export const isHere = (url: URL): boolean => hostOf(url) === "localhost" || isLoopbackAddress(hostOf(url));

export class Unreachable extends Error {}

/** Why no request goes to `url`; undefined when one may. `here`: it is a server on this computer that a person's settings name. */
export function urlProblem(url: URL, here: boolean): string | undefined {
  if (url.username || url.password) return "its address has a password in it";
  if (here) return isHere(url) && ["http:", "https:"].includes(url.protocol) ? undefined : "it leads away from this computer";
  if (url.protocol !== "https:") return "its address isn't https";
  const host = hostOf(url);
  if (isHere(url) || (isIP(host) && !isPublicAddress(host))) return "its address is in a private network";
  return undefined;
}

/** Resolves a name for one connection, and refuses it when any address it has isn't one that may be reached. */
const lookupFor =
  (here: boolean): LookupFunction =>
  (host, options, done) =>
    resolve(host, { ...options, all: true }, (error, addresses) => {
      if (error) return done(error, "", 0);
      const isRight = here ? isLoopbackAddress : isPublicAddress;
      const [first] = addresses;
      if (first === undefined || !addresses.every(({ address }) => isRight(address))) return done(new Unreachable("its address is in a private network"), "", 0);
      if ((options as { all?: boolean }).all) return done(null, addresses as never);
      done(null, first.address, first.family);
    });

/**
 * A `fetch` for one errand at an MCP server. `most`: the bytes it may answer in all. `signal` ends all of it. `close` lets the
 * connections go.
 */
export function guardedFetch({ here, most, signal }: { here: boolean; most: number; signal: AbortSignal }) {
  const agents = { "https:": new HttpsAgent({ keepAlive: true }), "http:": new HttpAgent({ keepAlive: true }) };
  let left = most;
  const once = (url: URL, method: string, headers: Headers, body: string | undefined, stop: AbortSignal) =>
    new Promise<IncomingMessage>((done, fail) => {
      const problem = urlProblem(url, here);
      if (problem) return fail(new Unreachable(problem));
      const isPlain = url.protocol === "http:";
      const asked = (isPlain ? httpRequest : httpsRequest)(url, {
        method,
        headers: { ...Object.fromEntries(headers), "accept-encoding": "identity", ...(body === undefined ? {} : { "content-length": String(Buffer.byteLength(body)) }) },
        agent: agents[isPlain ? "http:" : "https:"],
        lookup: lookupFor(here),
        signal: stop,
      });
      asked.on("response", done).on("error", fail).end(body);
    });
  const go = async (input: string | URL | Request, init: RequestInit = {}): Promise<Response> => {
    const { method = "GET", body } = init;
    if (body !== undefined && body !== null && typeof body !== "string") throw new Unreachable("only text goes to an MCP server");
    const stop = init.signal ? AbortSignal.any([signal, init.signal]) : signal;
    let url = new URL(input instanceof Request ? input.url : input);
    for (let hops = 0; ; hops += 1) {
      const answer = await once(url, method, new Headers(init.headers), body ?? undefined, stop);
      const { statusCode: status = 500, headers } = answer;
      if (status < 300 || status >= 400) {
        if (headers["content-encoding"] && headers["content-encoding"] !== "identity") {
          answer.destroy();
          throw new Unreachable("it answered in an encoding it wasn't asked for");
        }
        answer.on("data", (chunk: Buffer) => {
          left -= chunk.length;
          if (left < 0) answer.destroy(new Unreachable("it answered too much"));
        });
        const given = new Headers();
        for (const [name, value] of Object.entries(headers)) for (const each of [value ?? []].flat()) given.append(name, each);
        const isEmpty = status === 204 || status === 205;
        if (isEmpty) answer.resume();
        return new Response(isEmpty ? null : (Readable.toWeb(answer) as ReadableStream<Uint8Array>), { status, headers: given });
      }
      answer.resume();
      // Only those that send the same request again: the others would make it another.
      if (![307, 308].includes(status) || headers.location === undefined || hops >= REDIRECTS_MAX) throw new Unreachable("it sends requests elsewhere");
      const next = new URL(headers.location, url);
      // Another port of this computer is another program, which nobody named.
      if (here && next.origin !== url.origin) throw new Unreachable("it sends requests elsewhere");
      url = next;
    }
  };
  return {
    fetch: go,
    close: () => {
      for (const agent of Object.values(agents)) agent.destroy();
    },
  };
}
