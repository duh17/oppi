// What Tailscale on this computer says of itself and of the addresses it serves. Two questions, both read only, asked while
// the owner's page is open; its output goes nowhere but into the few fields below. This plugin never changes anything there.

import { execFile } from "node:child_process";
import { constants } from "node:fs";
import { access } from "node:fs/promises";
import type { JsonRecord } from "../core/oppi.js";
import { PLACES } from "./tailscale-paths.ts";

/** Why there is no address by Tailscale yet. `odd`: it answered something this plugin doesn't know. */
export type Missing = "absent" | "notRunning" | "stopped" | "signedOut" | "needsApproval" | "starting" | "noNames" | "noCertificates" | "old" | "odd";
export type Tailscale =
  | { readonly kind: Missing }
  | {
      readonly kind: "ready";
      /** This computer's name in its tailnet, `orchard-mac.example.ts.net`. */
      readonly name: string;
      /** The address that leads to our gate already. `open`: to everybody on the internet, by Funnel. */
      readonly served?: { readonly url: string; readonly open: boolean };
      /** The command that makes one, at a port nothing else is served at, or closes `served` to the internet. */
      readonly offer?: { readonly url: string; readonly command: string };
      /** Where the address asked about leads now, when that isn't our gate. */
      readonly elsewhere?: string;
    };

const ANSWER_MS = 5_000;
const OUTPUT_MAX = 4 * 1024 * 1024;
/** `serve --bg --https` as it is written here. */
const OLDEST = [1, 52] as const;
/** The first free one is offered. The first three can be opened by Funnel, so that is what most people's guides name. */
const PORTS = [8443, 443, 10_000, ...Array.from({ length: 20 }, (_, more) => 8444 + more)];

/** What the command printed. */
type Asked = { readonly ok: boolean; readonly out: string; readonly words: string };
const ask = (path: string, args: readonly string[]): Promise<Asked> =>
  new Promise((resolve) => {
    const { HOME, PATH, USER, TMPDIR } = process.env;
    // Without the last one the Mac's app may open its window instead of answering.
    const env = { ...Object.fromEntries(Object.entries({ HOME, PATH, USER, TMPDIR }).filter(([, value]) => value !== undefined)), TAILSCALE_BE_CLI: "1" };
    execFile(path, [...args], { timeout: ANSWER_MS, killSignal: "SIGKILL", maxBuffer: OUTPUT_MAX, env, windowsHide: true }, (error, out, words) => resolve({ ok: error === null, out, words }));
  });

const record = (value: unknown): JsonRecord => (typeof value === "object" && value !== null && !Array.isArray(value) ? (value as JsonRecord) : {});
const parsed = (text: string): JsonRecord | undefined => {
  try {
    const value: unknown = JSON.parse(text);
    return typeof value === "object" && value !== null && !Array.isArray(value) ? (value as JsonRecord) : undefined;
  } catch {
    return undefined;
  }
};

/** `status --json`: this computer's name, or what is missing. */
export function statusOf({ ok, out, words }: Asked): { readonly name: string } | Missing {
  const status = parsed(out);
  if (status === undefined) return !ok && /failed to connect|is tailscale(d)? running|not running/i.test(words) ? "notRunning" : "odd";
  switch (status.BackendState) {
    case "Running":
      break;
    case "Stopped":
      return "stopped";
    case "NeedsLogin":
      return "signedOut";
    case "NeedsMachineAuth":
      return "needsApproval";
    case "Starting":
      return "starting";
    case "NoState":
      return "notRunning";
    default:
      return "odd";
  }
  const version = /^(\d+)\.(\d+)/.exec(String(status.Version));
  if (version === null) return "odd";
  const [major, minor] = [Number(version[1]), Number(version[2])];
  if (major < OLDEST[0] || (major === OLDEST[0] && minor < OLDEST[1])) return "old";
  if (record(status.CurrentTailnet).MagicDNSEnabled === false) return "noNames";
  const name = String(record(status.Self).DNSName ?? "").replace(/\.$/, "").toLowerCase();
  if (!/^[a-z0-9-]+(\.[a-z0-9-]+)+$/.test(name)) return "odd";
  const { CertDomains: domains } = status;
  return Array.isArray(domains) && domains.includes(name) ? { name } : "noCertificates";
}

/** The port on this computer that `target` leads to; NaN for anything else. */
const portOf = (target: unknown) => Number(/^https?(?:\+insecure)?:\/\/(?:127\.0\.0\.1|localhost|\[::1\]):(\d+)\/?$/.exec(String(target))?.[1] ?? /^(\d+)$/.exec(String(target))?.[1] ?? Number.NaN);
const urlOf = (name: string, port: number) => `https://${name}${port === 443 ? "" : `:${port}`}`;

/**
 * `serve status --json`: the address at `name` that leads to port `gate` here, `wanted` before others, else a free one to
 * offer. Undefined when it says what this plugin doesn't know: then nothing is offered, for a command could take the place
 * of something.
 */
export function servedOf(out: string, { name, gate, wanted }: { readonly name: string; readonly gate: number; readonly wanted?: string | undefined }): { url?: string; open: boolean; free?: number; elsewhere?: string } | undefined {
  const answer = parsed(/^(null)?$/.test(out.trim()) ? "{}" : out);
  if (answer === undefined || Object.keys(answer).some((key) => !["TCP", "Web", "AllowFunnel", "Foreground", "Services", "ETag"].includes(key))) return undefined;
  // What a command in an open terminal serves counts as much.
  const parts = [answer, ...Object.values(record(answer.Foreground)).map(record)];
  const taken = new Set(parts.flatMap(({ TCP, Web }) => [...Object.keys(record(TCP)), ...Object.keys(record(Web)).map((at) => at.slice(at.lastIndexOf(":") + 1))]).map(Number));
  const webs = parts.flatMap(({ Web }) => Object.entries(record(Web)));
  const ours = webs.flatMap(([at, web]) => {
    const target = record(record(record(web).Handlers)["/"]).Proxy;
    const port = Number(at.slice(at.lastIndexOf(":") + 1));
    return at.slice(0, at.lastIndexOf(":")).toLowerCase() === name ? [{ at, port, target }] : [];
  });
  const open = (at: string) => parts.some(({ AllowFunnel }) => record(AllowFunnel)[at] === true);
  const leading = ours.filter(({ target }) => portOf(target) === gate);
  const at = wanted === undefined ? undefined : ours.find(({ port }) => urlOf(name, port) === wanted);
  const found = leading.find(({ port }) => urlOf(name, port) === wanted) ?? leading.find(({ port }) => port === PORTS[0]) ?? leading[0];
  const free = PORTS.find((port) => !taken.has(port));
  return {
    ...(found ? { url: urlOf(name, found.port), open: open(found.at) } : { open: false }),
    ...(free === undefined ? {} : { free }),
    ...(at && portOf(at.target) !== gate ? { elsewhere: Number.isNaN(portOf(at.target)) ? "" : String(portOf(at.target)) } : {}),
  };
}

const there = (path: string) => access(path, constants.X_OK).then(
  () => true,
  () => false,
);

/** Tailscale as it is now, for the gate at port `gate`. `wanted`: an address to look at first. */
export async function tailscaleNow(gate: number, wanted?: string): Promise<Tailscale> {
  let place: (typeof PLACES)[number] | undefined;
  for (const each of PLACES) if (place === undefined && (await there(each.path))) place = each;
  if (place === undefined) return { kind: "absent" };
  const status = statusOf(await ask(place.path, ["status", "--json", "--peers=false"]));
  if (typeof status === "string") return { kind: status };
  const { name } = status;
  const serve = await ask(place.path, ["serve", "status", "--json"]);
  const now = serve.ok ? servedOf(serve.out, { name, gate, wanted }) : undefined;
  if (now === undefined) return { kind: "odd" };
  // The Mac's app may be told by its user; anywhere else only root may, or whom root named.
  const app = PLACES.at(-1);
  const call = app !== undefined && app.call === app.path && (await there(app.path)) ? place.call : `sudo ${place.call}`;
  const command = (port: number) => `${call} serve --bg --https=${port} http://127.0.0.1:${gate}`;
  const { url, open, free, elsewhere } = now;
  // Served again without Funnel, the same address is closed to the internet.
  const offer = url !== undefined ? (open ? { url, port: Number(new URL(url).port || 443) } : undefined) : free === undefined ? undefined : { url: urlOf(name, free), port: free };
  return {
    kind: "ready",
    name,
    ...(url === undefined ? {} : { served: { url, open } }),
    ...(offer === undefined ? {} : { offer: { url: offer.url, command: command(offer.port) } }),
    ...(elsewhere === undefined ? {} : { elsewhere }),
  };
}
