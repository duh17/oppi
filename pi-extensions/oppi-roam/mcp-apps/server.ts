// Views of MCP servers (MCP Apps, SEP-1865) on Pi Roam's server: any tool of an MCP server whose definition names a page
// (`_meta.ui.resourceUri`) has a view of each of its calls, without the agent's or the server's doing anything for it. The
// worker tells of a call as it ends (`worker.ts`); here it is found out whether its tool has a page, and kept if so. Then the
// app is the host: it gets the call's input and result as they were, and its requests go on to the MCP server as they
// are, within what a view may do. Everything a server says and a view asks is a stranger's.
//
// Off until the owner ticks it (`pairing/extras.ts`): then no server is asked anything and nothing more is kept, and what
// was kept is shown to nobody, until it is on again or too old.

import { createHash } from "node:crypto";
import { allow, constant, contribute, type Ctx, deny, type FacetHost, type PersonId, type PiRoamPrincipal, reportError, type SessionId, untilAborted, withTicks } from "@earendil-works/pi-roam/v1";
import { ThisDevice } from "@earendil-works/pi-roam/v1/environments";
import { McpServerKind } from "@earendil-works/pi-roam/v1/mcp";
import { callerKey, isJsonValue, McpError, OneThing, ServerRuntime, SessionAccess, Things } from "@earendil-works/pi-roam/v1/server";
import { McpViews } from "../contract.ts";
import { type Entry, type JsonRecord, KeyedMutex, oppiVersion, SourceRateLimiter } from "../core/oppi.js";
import { Extras } from "../pairing/extras.ts";
import { refused } from "../phone/follow.ts";
import { PhoneCapabilities } from "../phone/phones.ts";
import { nameOf } from "../phone/plugin-senders.ts";
import { oppiMobile } from "../plugin.ts";
import { ANSWER_MAX, callProblem, EXTENSION, faultOf, isRecord, McpServers, PAGE_MAX, PAGE_TYPE, pageOf, type Tool, VERSION } from "./client.ts";
import { type Called, type Known, McpCalls } from "./contract.ts";
import { isHere, urlProblem } from "./fetch.ts";
import { policyProblem } from "./reach.ts";
import { type Brief, type Kept, McpAppStore, serveMcpAppStore } from "./store.ts";

const STATE_MAX = 64 * 1024;
const ARGUMENTS_MAX = 64 * 1024;
/** What one person's view may ask in a minute, beside its page, and at once. */
const ASKS_A_MINUTE = 30;
const SAVES_A_MINUTE = 60;
const PAGES_A_MINUTE = 10;
const AT_ONCE = 2;
/** Pages one person has under way, of all views. */
const PAGES_AT_ONCE = 4;
/** How long, or how much more, before all that is kept is looked at again. */
const SWEEP_MS = 10 * 60_000;
const DAY_MS = 86_400_000;
const SWEEP_BYTES = 16 * 1024 * 1024;
/** So many of a chat's are listed for other plugins. */
const LISTED_MAX = 200;
/** One tool result names so many at most. */
const NAMED_MAX = 4;

/** What the app is told of it, by the protocol's own name. */
const MCP_APPS = { [EXTENSION]: { version: VERSION, mimeTypes: [PAGE_TYPE], viewState: { maxBytes: STATE_MAX } } };

/** Whether the owner lets this Pi have views. */
const isOn = async (ctx: Ctx) => (await ctx.get(Extras, {})).mcpViews.value.on;

/** A call's view as the app names it: by nothing that tells what it is, and the same whenever the chat is read. */
const viewId = (session: string, call: string) => createHash("sha256").update(`${session}\n${call}`).digest("base64url").slice(0, 22);
/** Whether agents call tool `tool` of the server they know as `part` by `name`, as Pi Roam names it (pi-mcp's `createMcpToolName`). */
export function isNamed(name: string, part: string, tool: string): boolean {
  const plain = `mcp__${part}__${tool}`.replace(/[^A-Za-z0-9_]/g, "_");
  const hash = createHash("sha256").update(`${part}\0${tool}`).digest("hex").slice(0, 8);
  return name === plain || name === `${plain.slice(0, 64 - hash.length - 1)}_${hash}`;
}
const sizeOf = (value: unknown) => Buffer.byteLength(JSON.stringify(value) ?? "null");

/** The ids of the calls of MCP servers in a tool result that went well, in their order: its own, or those a script made. */
export function mcpCallsOf({ kind, model }: Entry): readonly string[] {
  if (kind !== "pi.tool-result") return [];
  return (model ?? []).flatMap(({ role, toolName, toolCallId, details, isError }) => {
    if (role !== "toolResult" || typeof toolCallId !== "string") return [];
    if (String(toolName).startsWith("mcp__")) return isError === true ? [] : [toolCallId];
    if (toolName !== "codemode" || !isRecord(details) || !Array.isArray(details.calls)) return [];
    return (details.calls as unknown[]).flatMap((call) => (isRecord(call) && String(call.name).startsWith("mcp__") && call.status === "ok" ? [`${toolCallId}/c${String(call.id)}`] : []));
  });
}

/** `host`: of its address, with its port, for a person to know it by; the name is only what the settings call it. */
export type AppServer = { readonly id: string; readonly name: string; readonly host: string };
/** What a tool result says of a view (`McpAppRef` in Oppi's `types/mcp-apps.ts`). */
export type AppRef = { readonly id: string; readonly server: AppServer; readonly tool: string; readonly resourceUri: string };
/** A JSON-RPC answer, and the HTTP status of one that is too much. */
export type Answered = { readonly status: number; readonly value: JsonRecord };
export type Opened = { readonly server: AppServer; readonly tool: JsonRecord; readonly arguments: JsonRecord; readonly result: JsonRecord; readonly viewState: JsonRecord | null; readonly mayAsk: boolean };
/**
 * What the caller may have a view do: `ask` its server and keep something. Only who may write in the chat does, for an MCP
 * server is asked with this computer's rights, as the chat's agents ask it. `why`: why not, in words.
 */
export type Rights = { readonly ask: true } | { readonly ask: false; readonly why: string };
export const MAY_ASK: Rights = { ask: true };
export const ONLY_READS: Rights = { ask: false, why: "You may only read this chat, so its views can't ask for more." };
export const IS_OVER: Rights = { ask: false, why: "This chat is archived. Restore it to use its views." };

class Refusal extends Error {
  readonly code: number;
  constructor(code: number, message: string) {
    super(message);
    this.code = code;
  }
}

/** One for a whole server: `serve` declares it, the phone's part reads by it. */
export class McpApps {
  readonly #servers = new McpServers(oppiVersion);
  /** Told of each call that is kept, with its session. */
  readonly #heard = new Set<(session: string, call: string) => void>();
  readonly #asks = new SourceRateLimiter(60_000, ASKS_A_MINUTE);
  readonly #saves = new SourceRateLimiter(60_000, SAVES_A_MINUTE);
  readonly #reads = new SourceRateLimiter(60_000, PAGES_A_MINUTE);
  readonly #running = new Map<string, number>();
  #swept = { at: 0, bytes: 0 };
  /** A person's saves of one view, one after the other as they came. */
  readonly #saving = new KeyedMutex();
  /** The names this Pi answers to. */
  own: () => readonly string[] = () => [];

  serve(host: FacetHost<PiRoamPrincipal>): void {
    serveMcpAppStore(host);
    contribute(host, oppiMobile.id("mcp-apps"), (own) => {
      const { mcpViews } = own.get(Extras, {});
      const store = own.get(McpAppStore, {});
      const offered = own.writable<JsonRecord>({});
      own.contribute(PhoneCapabilities, offered);
      own.on(mcpViews, ({ value: { on } }) => offered.set(on ? MCP_APPS : {}));
      // What is too old goes also where no new call comes, as while it is off.
      own.onLive(async (ctx) => {
        const sweep = () => void store.sweep({ at: Date.now() }, ctx).catch((error: unknown) => ctx.abortSignal?.aborted || reportError("oppi.mobile: what is kept for views", error));
        sweep();
        const daily = setInterval(sweep, DAY_MS);
        try {
          await untilAborted(ctx);
        } finally {
          clearInterval(daily);
        }
      });
    });
    host.serve(
      McpCalls,
      ({ session }, _principal, _admitted, own) => {
        const runtime = own.registry(ServerRuntime);
        return {
          on: own.derive([own.get(Extras, {}).mcpViews], ([{ on }]) => on),
          ended: async (called, ctx) => {
            // As the server: the worker is Pi Roam's own, and only it gets here.
            await runtime.value.host.root((root) => this.#ended(session, called, root as Ctx), ctx).catch((error: unknown) => reportError("oppi.mobile: the view of a tool's call", error));
            return null;
          },
        };
      },
      { admit: ({ session }, principal) => constant(principal.kind === "worker" && principal.session === session ? allow({}) : deny("oppi.mobile: a session's own agents only")) },
    );
  }

  /** Serves `McpViews` (`../contract.ts`). */
  offer(host: FacetHost<PiRoamPrincipal>): void {
    host.serve(
      McpViews,
      ({ session }, principal, _admitted, own) => {
        const { answer } = own.get(SessionAccess, { session, callerKey: callerKey(principal) });
        const rights = () => (answer.value?.ticks.includes("send") ? MAY_ASK : ONLY_READS);
        const { mcpViews } = own.get(Extras, {});
        const rows = own.liveQuery(own.get(McpAppStore, {}).calls.ofSession, { session }, { first: LISTED_MAX });
        return {
          views: own.derive([rows, mcpViews], ([{ rows: all }, { on }]) => (on ? all : []).map((brief) => ({ ...refOf(brief), call: brief.call, name: brief.name }))),
          open: async ({ id }, ctx) => (await this.open(session, id, rights(), ctx as Ctx)) ?? null,
          ask: async ({ id, request }, ctx) => (await this.ask(session, id, request, rights(), ctx as Ctx))?.value ?? null,
        };
      },
      {
        // As long as they may read the chat, and no longer.
        admit: ({ session }, principal, own) => {
          const no = deny("oppi.mobile: there is no such chat to read");
          if (principal.kind !== "person") return constant(no);
          return own.derive([own.get(SessionAccess, { session, callerKey: callerKey(principal) }).answer], ([answer]) => (answer?.ticks.includes("read") ? allow({}) : no));
        },
      },
    );
  }

  /** The server a call went to, where this plugin may ask it: by address, without a sign-in, and on no other computer. */
  async #serverOf(known: Known, ctx: Ctx): Promise<Kept["server"] | undefined> {
    const from = async (): Promise<{ readonly seed: string; readonly name: string; readonly url: string } | undefined> => {
      if (known.kind === "file") return { seed: `file:${known.name}`, name: known.name, url: known.url };
      const held = await ctx.get(McpServerKind.contract, { workspace: known.workspace, thing: known.thing as never });
      const edit = withTicks(held, "edit");
      const transport = edit?.transport.value;
      if (edit === undefined || transport?.kind !== "http" || edit.signedIn.value || edit.source.value !== null) return undefined;
      return { seed: `thing:${known.thing}`, name: held.name.value, url: transport.url };
    };
    const found = await from();
    const url = found && URL.parse(found.url);
    if (!found || !url) return undefined;
    const here = isHere(url);
    if (urlProblem(url, here) !== undefined) return undefined;
    // `localhost` in a file of another computer is that one.
    if (here && known.kind === "file" && (await ctx.get(OneThing, { kind: ThisDevice.name })).thing.value !== known.machine) return undefined;
    // Another address is another server: the person is asked anew.
    const id = createHash("sha256").update(`${found.seed}\n${url.href}`).digest("base64url").slice(0, 22);
    return { id, name: nameOf(found.name) ?? url.host, url: url.href, here, kind: known.kind };
  }

  async #ended(session: SessionId, { call, name, part, known, arguments: given, result, at }: Called, ctx: Ctx): Promise<void> {
    if (!(await isOn(ctx))) return;
    const server = await this.#serverOf(known, ctx);
    if (server === undefined || !isRecord(result)) return;
    // One that can't be asked has no views. Whoever wants to know why asks it in Pi Roam, where its state is shown.
    const tools = await this.#servers.tools(server).catch(() => []);
    const tool = tools.find((each) => typeof each.name === "string" && isNamed(name, part, each.name));
    const page = tool && pageOf(tool);
    if (tool === undefined || page === undefined || !isJsonValue(tool) || sizeOf(tool) > ANSWER_MAX) return;
    // Turned off while the server was asked.
    if (!(await isOn(ctx))) return;
    const store = await ctx.get(McpAppStore, {});
    await store.keep({ kept: { id: viewId(session, call), session, call, name, server, tool: tool.name, page, definition: tool, arguments: given, result }, at }, ctx);
    // Deleted while the server was asked: its clean-up may have come before the write.
    if ((await (await ctx.get(Things, {})).archivedOf({ workspaces: [session] }, ctx)).length === 0) return void (await store.drop({ session }, ctx));
    await this.#sweep(sizeOf(result) + sizeOf(given), ctx);
    for (const heard of this.#heard) heard(session, call);
  }

  /** After `bytes` more: now and then it is looked whether all together are too much. */
  async #sweep(bytes: number, ctx: Ctx): Promise<void> {
    this.#swept.bytes += bytes;
    const now = Date.now();
    if (now - this.#swept.at < SWEEP_MS && this.#swept.bytes < SWEEP_BYTES) return;
    this.#swept = { at: now, bytes: 0 };
    await (await ctx.get(McpAppStore, {})).sweep({ at: now }, ctx);
  }

  /** Calls `heard` with each call of `session` that is kept, until the answered function is called. */
  hear(session: string, heard: (call: string) => void): () => void {
    const listener = (of: string, call: string) => void (of === session && heard(call));
    this.#heard.add(listener);
    return () => void this.#heard.delete(listener);
  }

  /** The views of the calls `calls` in `session`, by the call; none while they are off. Checks nobody: the caller read the chat they stand in. */
  async named(session: string, calls: readonly string[], ctx: Ctx): Promise<ReadonlyMap<string, AppRef>> {
    const refs = new Map<string, AppRef>();
    if (!(await isOn(ctx))) return refs;
    const store = await ctx.get(McpAppStore, {});
    const ids = calls.map((call) => viewId(session, call));
    for (let from = 0; from < ids.length; from += 500) for (const brief of await store.briefs({ ids: ids.slice(from, from + 500) }, ctx)) refs.set(brief.call, refOf(brief));
    return refs;
  }

  /** The call behind view `id` of `session`, whose chat the caller may read; undefined when it isn't kept, is another chat's, or views are off. */
  async #kept(session: string, id: string, ctx: Ctx): Promise<Kept | undefined> {
    if (!(await isOn(ctx))) return undefined;
    const kept = await (await ctx.get(McpAppStore, {})).read({ id }, ctx);
    return kept?.session === session ? kept : undefined;
  }

  /** What the view of `id` starts from, for the person of `ctx`. */
  async open(session: string, id: string, rights: Rights, ctx: Ctx): Promise<Opened | undefined> {
    const kept = await this.#kept(session, id, ctx);
    const person = personOf(ctx);
    if (kept === undefined || person === undefined) return undefined;
    const viewState = await (await ctx.get(McpAppStore, {})).viewState({ id, person }, ctx);
    return { server: serverOf(kept), tool: kept.definition, arguments: kept.arguments, result: kept.result, viewState, mayAsk: rights.ask };
  }

  /**
   * One request of view `id`, as JSON-RPC, and its answer; undefined where there is no such view. Its page comes to whoever
   * may read the chat, all else goes by `rights`.
   */
  async ask(session: string, id: string, asked: unknown, rights: Rights, ctx: Ctx): Promise<Answered | undefined> {
    const kept = await this.#kept(session, id, ctx);
    const person = personOf(ctx);
    if (kept === undefined || person === undefined) return undefined;
    const request = isRecord(asked) ? asked : {};
    const { id: number = null, method, params = {} } = request;
    const answer = (value: JsonRecord, status = 200): Answered => ({ status, value: { jsonrpc: "2.0", id: typeof number === "string" || typeof number === "number" ? number : null, ...value } });
    const refuse = (code: number, message: string, status?: number) => answer({ error: { code, message } }, status);
    if (request.jsonrpc !== "2.0" || typeof method !== "string" || !["string", "number"].includes(typeof number) || !isRecord(params)) return refuse(-32600, "This is no request of the protocol's.");
    const isPage = method === "resources/read" && params.uri === kept.page;
    const isSave = method === "ui/set-view-state";
    const key = isPage ? `p ${person}` : `${isSave ? "s" : "a"} ${person} ${id}`;
    const now = this.#running.get(key) ?? 0;
    const limiter = isPage ? this.#reads : isSave ? this.#saves : this.#asks;
    if (now >= (isPage ? PAGES_AT_ONCE : AT_ONCE) || limiter.tooMany(`${person} ${id}`)) return refuse(-32000, "This view asks for too much at once. Try again in a moment.", 429);
    this.#running.set(key, now + 1);
    try {
      return answer({ result: await this.#run(kept, method, params, person, isPage, rights, ctx) });
    } catch (error) {
      if (error instanceof Refusal) return refuse(error.code, error.message);
      if (ctx.abortSignal?.aborted) throw error;
      const { code, message } = faultOf(error);
      return refuse(code, message);
    } finally {
      const left = this.#running.get(key)! - 1;
      if (left > 0) this.#running.set(key, left);
      else this.#running.delete(key);
    }
  }

  /** The page of a kept call's view. Servers give a new version another address, so for one that is gone it is the tool's page of now. */
  async #page({ server, tool: name, page }: Kept): Promise<JsonRecord> {
    const read = async (uri: string) => {
      // Alone: whoever shows it must find no other in its place.
      return { contents: [pageAt(await this.#servers.page(server, uri), uri, this.own())] };
    };
    try {
      return await read(page);
    } catch (error) {
      if (!(error instanceof McpError)) throw error;
      const tool = (await this.#servers.tools(server, true)).find((each) => each.name === name);
      const now = tool && pageOf(tool);
      if (now === undefined || now === page) throw error;
      return read(now);
    }
  }

  async #run(kept: Kept, method: string, params: JsonRecord, person: PersonId, isPage: boolean, rights: Rights, ctx: Ctx): Promise<JsonRecord> {
    const { server } = kept;
    const requireAsk = () => {
      if (!rights.ask) throw new Refusal(-32000, rights.why);
    };
    switch (method) {
      case "resources/read": {
        const { uri } = params;
        if (typeof uri !== "string" || uri === "" || uri.length > 2048) throw new Refusal(-32602, "`uri` is no resource's.");
        if (isPage) return this.#page(kept);
        requireAsk();
        const read = await this.#servers.read(server, uri, ctx.abortSignal);
        if (sizeOf(read) > ANSWER_MAX) throw new Refusal(-32000, "This resource is larger than 1 MB.");
        return read;
      }
      case "tools/call": {
        requireAsk();
        const { name, arguments: given = {} } = params;
        if (typeof name !== "string" || !isRecord(given)) throw new Refusal(-32602, "`name` or `arguments` is wrong.");
        if (sizeOf(given) > ARGUMENTS_MAX) throw new Refusal(-32602, "`arguments` are larger than 64 KB.");
        const find = async (anew: boolean): Promise<Tool | undefined> => (await this.#servers.tools(server, anew)).find((each) => each.name === name);
        const tool = (await find(false)) ?? (await find(true));
        const problem = tool === undefined ? `This server has no tool “${name.slice(0, 100)}”.` : callProblem(tool);
        if (problem) throw new Refusal(-32000, problem);
        const result = await this.#servers.call(server, name, given, ctx.abortSignal);
        if (sizeOf(result) > ANSWER_MAX) throw new Refusal(-32000, "The answer is larger than 1 MB.");
        return result;
      }
      case "ui/set-view-state": {
        requireAsk();
        const { state } = params;
        if (state !== null && !isRecord(state)) throw new Refusal(-32602, "`state` must be an object, or null.");
        if (sizeOf(state) > STATE_MAX) throw new Refusal(-32602, "View state too large");
        await this.#saving.withLock(`${person} ${kept.id}`, async () => void (await (await ctx.get(McpAppStore, {})).setState({ id: kept.id, person, state }, ctx)));
        return {};
      }
      default:
        throw new Refusal(-32601, `A view can't ask for “${method.slice(0, 100)}” here.`);
    }
  }
}

const serverOf = ({ server: { id, name, url } }: Brief): AppServer => ({ id, name, host: new URL(url).host });
const refOf = (brief: Brief): AppRef => ({ id: brief.id, server: serverOf(brief), tool: brief.tool, resourceUri: brief.page });
const personOf = ({ principal }: Ctx): PersonId | undefined => ((principal as PiRoamPrincipal | undefined)?.kind === "person" ? (principal as Extract<PiRoamPrincipal, { kind: "person" }>).person : undefined);

/** The page at `uri` in what a server answered. Refuses, in words, what is no page a view is made of, or wants to reach what none may. */
function pageAt({ contents }: JsonRecord, uri: string, own: readonly string[]): JsonRecord {
  const page = Array.isArray(contents) ? (contents as unknown[]).find((each) => isRecord(each) && each.uri === uri) : undefined;
  if (!isRecord(page)) throw new Refusal(-32000, "This server has no page for this view.");
  if (String(page.mimeType).toLowerCase().replaceAll(" ", "") !== PAGE_TYPE) throw new Refusal(-32000, "This view's page is of a kind that Oppi doesn't show.");
  const bytes = typeof page.text === "string" ? Buffer.byteLength(page.text) : typeof page.blob === "string" ? Buffer.byteLength(page.blob, "base64") : 0;
  if (bytes === 0) throw new Refusal(-32000, "This view's page is empty.");
  if (bytes > PAGE_MAX) throw new Refusal(-32000, "This view's page is larger than 5 MB.");
  const problem = policyProblem(isRecord(page._meta) ? page._meta.ui : undefined, own);
  if (problem) throw new Refusal(-32000, `This view can't be shown: ${problem}.`);
  return page;
}

/** The views in one chat, for its reader. */
export class ChatApps {
  readonly #session: string;
  readonly #apps: McpApps | undefined;
  readonly #ctx: Ctx;
  /** By call. */
  readonly #refs = new Map<string, AppRef>();

  constructor(session: string, apps: McpApps | undefined, ctx: Ctx) {
    this.#session = session;
    this.#apps = apps;
    this.#ctx = ctx;
  }

  /** Reads the views of `entries` that aren't known yet. Never throws: the chat opens without them. */
  async learn(entries: readonly Entry[]): Promise<void> {
    const calls = entries.flatMap(mcpCallsOf).filter((call) => !this.#refs.has(call));
    if (this.#apps === undefined || calls.length === 0) return;
    try {
      for (const [call, ref] of await this.#apps.named(this.#session, calls, this.#ctx)) this.#refs.set(call, ref);
    } catch (error) {
      if (!this.#ctx.abortSignal?.aborted && !refused(error)) reportError("oppi.mobile: the views in a chat", error, this.#ctx);
    }
  }

  /** Those of entry `entry`, as far as they are known. */
  of(entry: Entry): readonly AppRef[] {
    return mcpCallsOf(entry).flatMap((call) => this.#refs.get(call) ?? []).slice(0, NAMED_MAX);
  }

  /** Calls `heard` with each call whose view is kept from now on. */
  hear(heard: (call: string) => void): () => void {
    return this.#apps?.hear(this.#session, heard) ?? (() => {});
  }
}
