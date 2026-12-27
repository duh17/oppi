// A small MCP client of the plugin's own, for servers by address without a sign-in: Pi Roam's keeps from other plugins what
// a tool says of its view (`_meta`), and gives no way to read a resource (DEVELOP.md, "What Pi Roam would have to pass on").
// Each errand is a connection of its own, bounded in time and size. All a server answers is a stranger's.

import { McpAuthRequiredError, McpClient, McpError, StreamableHttpTransport } from "@earendil-works/pi-roam/v1/server";
import type { JsonRecord } from "../core/oppi.js";
import { guardedFetch, Unreachable } from "./fetch.ts";

export const MB = 1024 * 1024;
/** The protocol's name for the extension, the version this host speaks, and the one type of page it has (SEP-1865). */
export const EXTENSION = "io.modelcontextprotocol/ui";
export const VERSION = "2026-01-26";
export const PAGE_TYPE = "text/html;profile=mcp-app";
/** What a page may have, and any other answer. */
export const PAGE_MAX = 5 * MB;
export const ANSWER_MAX = MB;
/** JSON writes a page longer than it is, and a server may say other things beside it. */
const WIRE_MAX = { page: 2 * PAGE_MAX + MB, answer: 2 * MB };
const LONGEST_MS = 15_000;
/** How long a server's list of tools counts, and the fault that it couldn't be read. */
const TOOLS_MS = 10 * 60_000;
const FAULT_MS = 60_000;
const SERVERS_MAX = 200;
/** Errands to all servers together at once. The next ones wait for their turn. */
const ERRANDS_MAX = 8;
/** Of them at one server, so that a slow one leaves room for others, and those that wait for it. */
const AT_SERVER_MAX = 4;
const WAITING_MAX = 10;

/** `url` as it stands in a person's settings; `here`: it is on this computer. */
export type Server = { readonly url: string; readonly here: boolean };
export type Tool = JsonRecord & { readonly name: string };

export const isRecord = (value: unknown): value is JsonRecord => typeof value === "object" && value !== null && !Array.isArray(value);
const uiOf = ({ _meta }: Tool): JsonRecord => (isRecord(_meta) && isRecord(_meta.ui) ? _meta.ui : {});
/** The page of `tool`'s view; undefined when it has none. */
export function pageOf(tool: Tool): string | undefined {
  const uri = uiOf(tool).resourceUri ?? (isRecord(tool._meta) ? tool._meta["ui/resourceUri"] : undefined);
  return typeof uri === "string" && uri.startsWith("ui://") && uri.length <= 2048 ? uri : undefined;
}
/** Why a view may not call `tool`, in words; undefined when it may: it is for views, and only reads. */
export function callProblem(tool: Tool): string | undefined {
  const { visibility = ["model", "app"] } = uiOf(tool);
  if (!Array.isArray(visibility) || !visibility.includes("app")) return `“${tool.name}” isn't for views.`;
  if (!isRecord(tool.annotations) || tool.annotations.readOnlyHint !== true) return `“${tool.name}” may change something, and a view may only read.`;
  return undefined;
}

/** Why an errand came to nothing, in words for people: what the server says itself, or what kept us from asking. */
export function faultOf(error: unknown): { readonly code: number; readonly message: string } {
  if (error instanceof McpError) return { code: Number.isInteger(error.code) ? error.code : -32000, message: String(error.message).slice(0, 500) };
  const said = (words: string) => ({ code: -32000, message: words });
  if (error instanceof McpAuthRequiredError) return said("This server asks for a sign-in, which its views can't use yet.");
  for (let at = error; at instanceof Error; at = at.cause) {
    if (at instanceof Unreachable) return said(`This server can't be asked: ${at.message}.`);
    if (at.name === "TimeoutError" || at.name === "AbortError") return said("This server took too long to answer.");
  }
  return said("This server didn't answer.");
}

/** Lets `ERRANDS_MAX` run at once, `AT_SERVER_MAX` of them at one server; the others wait, the first come first. */
class Turns {
  #running = 0;
  readonly #at = new Map<string, number>();
  readonly #waiting: { readonly server: string; readonly go: () => void }[] = [];

  /** Runs `work` in its turn. Refused where `WAITING_MAX` wait for `server`, unless it `mustRun`. */
  async run<T>(server: string, mustRun: boolean, work: () => Promise<T>): Promise<T> {
    if (this.#hasRoom(server)) this.#count(server, 1);
    else if (!mustRun && this.#waiting.filter((each) => each.server === server).length >= WAITING_MAX) throw new Unreachable("too much is asked at once");
    else await new Promise<void>((go) => this.#waiting.push({ server, go }));
    try {
      return await work();
    } finally {
      this.#count(server, -1);
      // One that ends makes room for one.
      const next = this.#waiting.findIndex((each) => this.#hasRoom(each.server));
      if (next >= 0) {
        const [{ server: at, go }] = this.#waiting.splice(next, 1) as [{ server: string; go: () => void }];
        this.#count(at, 1);
        go();
      }
    }
  }

  #hasRoom(server: string): boolean {
    return this.#running < ERRANDS_MAX && (this.#at.get(server) ?? 0) < AT_SERVER_MAX;
  }

  #count(server: string, more: number): void {
    this.#running += more;
    const now = (this.#at.get(server) ?? 0) + more;
    if (now > 0) this.#at.set(server, now);
    else this.#at.delete(server);
  }
}

export class McpServers {
  readonly #turns = new Turns();
  /** The pages being read now: whoever wants one that is, gets that one. */
  readonly #pages = new Map<string, Promise<JsonRecord>>();
  readonly #version: string;
  readonly #tools = new Map<string, { readonly at: number; readonly tools: Promise<readonly Tool[]>; failed?: true }>();

  constructor(version: string) {
    this.#version = version;
  }

  #errand<T>(server: Server, most: number, ask: (client: McpClient, signal: AbortSignal) => Promise<T>, stop?: AbortSignal, mustRun = false): Promise<T> {
    return this.#turns.run(server.url, mustRun, () => this.#go(server, most, ask, stop));
  }

  async #go<T>({ url, here }: Server, most: number, ask: (client: McpClient, signal: AbortSignal) => Promise<T>, stop?: AbortSignal): Promise<T> {
    const limit = AbortSignal.timeout(LONGEST_MS);
    const signal = stop ? AbortSignal.any([limit, stop]) : limit;
    const { fetch, close } = guardedFetch({ here, most, signal });
    const client = new McpClient({ name: "oppi", title: "Oppi", version: this.#version, capabilities: { extensions: { [EXTENSION]: { mimeTypes: [PAGE_TYPE] } } }, requestTimeoutMs: LONGEST_MS });
    const over = new Promise<never>((_, reject) => {
      const end = () => reject(signal.reason instanceof Error ? signal.reason : new DOMException("ended", "AbortError"));
      if (signal.aborted) end();
      else signal.addEventListener("abort", end, { once: true });
    });
    over.catch(() => {});
    try {
      const asking = client.connect(new StreamableHttpTransport({ url, fetch: fetch as never, openGetStream: false, maxMessageBytes: most, reconnect: { maxRetries: 0 } })).then(() => ask(client, signal));
      asking.catch(() => {});
      return await Promise.race([asking, over]);
    } finally {
      // Its farewell to the server isn't waited for.
      void client.close().catch(() => {}).finally(close);
      setTimeout(close, 1_000).unref();
    }
  }

  /** `server`'s tools as it lists them. `anew`: not from what it said some minutes ago. */
  tools(server: Server, anew = false): Promise<readonly Tool[]> {
    const known = this.#tools.get(server.url);
    if (known && Date.now() - known.at < (known.failed ? FAULT_MS : TOOLS_MS) && !(anew && Date.now() - known.at > 1_000)) return known.tools;
    const reading: { readonly at: number; readonly tools: Promise<readonly Tool[]>; failed?: true } = {
      at: Date.now(),
      // There is one at most for a server, and a call's view waits for it: a refusal of our own would count as the server's.
      tools: this.#errand(server, WIRE_MAX.answer, async (client, signal) => (await client.listTools({ signal })) as unknown as readonly Tool[], undefined, true),
    };
    reading.tools.catch(() => (reading.failed = true));
    this.#tools.delete(server.url);
    this.#tools.set(server.url, reading);
    for (const oldest of this.#tools.keys()) if (this.#tools.size > SERVERS_MAX) this.#tools.delete(oldest);
    return reading.tools;
  }

  read(server: Server, uri: string, stop?: AbortSignal): Promise<JsonRecord> {
    return this.#errand(server, WIRE_MAX.answer, async (client, signal) => (await client.readResource(uri, { signal })) as unknown as JsonRecord, stop);
  }

  /** The same for a view's page, which may be large. It goes on when one who waits for it leaves. */
  page(server: Server, uri: string): Promise<JsonRecord> {
    const key = `${server.url}\n${uri}`;
    const known = this.#pages.get(key);
    if (known) return known;
    const reading = this.#errand(server, WIRE_MAX.page, async (client, signal) => (await client.readResource(uri, { signal })) as unknown as JsonRecord).finally(() => this.#pages.delete(key));
    this.#pages.set(key, reading);
    return reading;
  }

  call(server: Server, name: string, args: JsonRecord, stop?: AbortSignal): Promise<JsonRecord> {
    return this.#errand(server, WIRE_MAX.answer, async (client, signal) => (await client.callTool(name, args, { signal })) as unknown as JsonRecord, stop);
  }
}
