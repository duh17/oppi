// A real Pi Roam in memory with this plugin and the made-up ones, and phones on its screens socket.

import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { cpSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { isAbsolute, join, resolve } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { BACKGROUND_CONTEXT as context, type Context, type Ctx, isChordError, type NativeWatchable, PI_WORKSPACE, type PiRoamPrincipal, until, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ServerRuntime, ThingKinds } from "@earendil-works/pi-roam/v1/server";
import { callAnswer, type TestServer, testServer } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { type View, Views } from "../contract.ts";
import { Chosen } from "../icons/chosen.ts";
import { Extras } from "../pairing/extras.ts";
import type { Agents } from "../phone/agents.ts";
import { type Display, Displays, type Kinds, type Roam as Items } from "../phone/items.ts";
import { Fingerprint } from "../phone/links.ts";
import type { AsServer } from "../phone/session.ts";
import { PhoneSide } from "../phone/phones.ts";
import { type Screens, screensSocket } from "../phone/screens.ts";
import { type Checked, composeViews, viewsNow } from "../phone/views.ts";
import { openGate } from "./port.ts";

const ROOT = join(import.meta.dirname, "..");
const some = (name: string) => Array.from({ length: 60 }, (_, at) => `${name}-${at + 1}`);
/** What an app says its person allowed, with whatever goes to a model: every made-up provider of these tests. */
export const ALLOWED = { providers: ["faux", ...some("faux"), ...some("subfaux"), "acme", "acme-2", "alpha", "beta", "gamma", "hand", "thinker", "barn-models"].map((id) => ({ id })) };

type Handle<T> = Awaited<ReturnType<NativeWatchable<T>["watch"]>>;
/** A value a test changes, followed as Roam's are. */
export function changing<T>(value: T) {
  const listeners = new Set<Parameters<Handle<T>["start"]>[0]>();
  const tell = (call: Parameters<Parameters<Handle<T>["start"]>[0]>[0]) => {
    for (const listener of listeners) void listener(call, context);
  };
  const source = {
    value,
    watch: async (): Promise<Handle<T>> => ({
      value: source.value,
      start: (listener) => void listeners.add(listener),
      stop: async () => ({ kind: "stopped" }),
      closed: new Promise(() => {}),
    }),
    set: (now: T) => {
      source.value = now;
      tell({ kind: "value", value: now });
    },
    fail: (error: unknown) => tell({ kind: "failed", error }),
  };
  return source;
}
type Switch = ReturnType<typeof changing<boolean>>;
/** A view of ours as the parts of this plugin get it. */
export const checkedView = (value: View): Checked => composeViews([{ plugin: "oppi", value }] as never, { report: ({ message }) => assert.fail(message) })[0]!.view;

/** Makes a stopped Pi's data that of a version from before the ticks for agents' questions and project icons. */
export function beforeTicks(dataDir: string): void {
  const store = new DatabaseSync(join(dataDir, "server/store.sqlite"));
  const { name } = store.prepare("SELECT name FROM sqlite_schema WHERE type = 'table' AND name LIKE '%oppi.mobile.extras-chosen'").get() as { name: string };
  store.exec(`DELETE FROM "${name}"`);
  store.close();
}

/** `plugins`: the made-up ones by name, others by their path. */
export const roam = (...plugins: string[]) => start(plugins, false);
/** The same, once `prepare` changed the copy of this plugin, given its folder. */
export const prepared = (prepare: (folder: string) => void, ...plugins: string[]) => start(plugins, false, prepare);
/** The same, but this plugin can be switched off, as an owner may: one under test is required. Its files are in `shared/oppi`. */
export const switchable = (...plugins: string[]) => start(plugins, true);
async function start(plugins: readonly string[], shared: boolean, prepare: (folder: string) => void = () => {}) {
  const dir = mkdtempSync(join(tmpdir(), "oppi-roam-test-"));
  // Copies: Pi Roam refuses a plugin folder it lies in itself, and a test changes them.
  cpSync(ROOT, join(dir, shared ? "shared/oppi" : "oppi"), { recursive: true, filter: (path) => !/\/(node_modules|test|scripts)$/.test(path) });
  prepare(join(dir, "oppi"));
  for (const name of plugins) if (!isAbsolute(name)) cpSync(join(ROOT, "test/plugins", name), join(dir, name), { recursive: true });
  let server = await testServer({ plugins: [...(shared ? [] : ["oppi"]), ...plugins].map((name) => resolve(dir, name)), ...(shared ? { sharedRoot: join(dir, "shared") } : {}) }, context);
  const kinds = { kinds: server.host.usableRegistry(ThingKinds), displays: server.host.usableRegistry(Displays), icons: server.host.usableRegistry(Chosen) } as Kinds & Pick<Items, "icons">;
  const as = <T>(principal: PiRoamPrincipal, work: (ctx: Ctx<PiRoamPrincipal>) => Promise<T>) => server.host.root(work, context, { principal });
  const phones: Awaited<ReturnType<typeof phone>>[] = [];
  return {
    get server() {
      return server;
    },
    kinds,
    dir,
    as,
    /** The same Pi in a new process, as far as it can tell. Its phones are gone. `between`: while it is stopped, given its data folder. */
    restart: async (between: (dataDir: string) => void = () => {}) => {
      await Promise.all(phones.splice(0).map((each) => each.close()));
      await server.stop(context);
      between(server.dataDir);
      server = await server.restart(context);
    },
    /** Agents' questions and project icons as where this plugin ran before it had ticks for them: on. */
    ranBefore: () =>
      server.host.root(async (ctx) => {
        const extras = await ctx.get(Extras, {});
        await until(extras.decided, (known) => known, ctx);
        await extras.decide({ before: true }, ctx);
      }, context),
    /** `displays` stand in for what plugins contribute. */
    phone: async (principal: PiRoamPrincipal, { displays = [], ...options }: { webPages?: Switch; displays?: Display[]; kept?: number } = {}) => {
      const stand = {
        get value() {
          return new Map([...kinds.displays.value, ...displays.map((each) => [each.kind, { value: each, plugin: "test" as string }] as const)]);
        },
        watch: (ctx: Context) => kinds.displays.watch(ctx),
      };
      const made = await phone(server, displays.length ? { ...kinds, displays: stand } : kinds, principal, options);
      phones.push(made);
      return made;
    },
    /** Runs `work` with place `place` held as `principal`. */
    at: <T>(principal: PiRoamPrincipal, place: string, work: (held: Place, ctx: Ctx<PiRoamPrincipal>) => Promise<T>) =>
      as(principal, async (ctx) => work((await ctx.get(Workspace, { workspace: place as WorkspaceId })) as unknown as Place, ctx)),
    /**
     * Waits until the worker of a session just archived is gone. Pi Roam cuts off one that takes seconds to close, as on
     * a busy computer: its file's log then stays beside the file for good, so the files don't say when that is.
     */
    ended: async (session: string) => {
      for (const end = Date.now() + 20_000; session in (await server.workers(context)); await new Promise((resolve) => setTimeout(resolve, 40)))
        if (Date.now() > end) throw new Error("Never came: the end of its worker");
    },
    /** This Pi's, as the links the plugin writes name it. */
    fingerprint: () => server.host.usableRegistry(Fingerprint)?.value ?? assert.fail("no fingerprint"),
    /** What went wrong in Roam; not a read cut off because its phone left the page meanwhile. */
    errors: () => server.errors.filter((each) => !(each.kind === "host" && each.error.kind === "transaction_cancelled" && isChordError(each.error.error, "released"))),
    close: async () => {
      await Promise.all(phones.map((each) => each.close()));
      await server.close(context);
      rmSync(dir, { recursive: true, force: true });
    },
  };
}
/**
 * A run a test holds: `call`, as a made-up agent's answer, keeps it going until `release`. The mark "working" is gone
 * faster than a page tells it on a computer that is busy or quick. `started` waits for its command itself: how the
 * phone hears of it, in one frame or several, depends on how busy the computer is.
 */
export function heldRun() {
  const dir = mkdtempSync(join(homedir(), "held-"));
  const [on, go] = [join(dir, "on"), join(dir, "go")];
  return {
    call: callAnswer("bash", { command: `touch '${on}'; until [ -e '${go}' ]; do sleep 0.05; done` }),
    started: async () => {
      for (const end = Date.now() + 20_000; !existsSync(on); await new Promise((resolve) => setTimeout(resolve, 20)))
        if (Date.now() > end) throw new Error("The held command never started.");
    },
    release: () => writeFileSync(go, ""),
  };
}
export type Roam = Awaited<ReturnType<typeof roam>>;
/** Gives phones an address at `server`'s Pi, and answers the port they come in by, open. `pick`: how a port is found. */
export async function phonePort(server: TestServer, pick?: () => Promise<number>): Promise<number> {
  const side = await server.host.registry(PhoneSide, context);
  const { config } = (await server.host.registry(ServerRuntime, context)).value;
  const set = async (port: number) => {
    writeFileSync(join(server.dataDir, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port }), { mode: 0o600 });
    await config.check(context);
  };
  return openGate(set, () => side.value?.gate.value, pick);
}
export const GLOBAL: string = PI_WORKSPACE;
/** An app event stream's `Agents` where no plugin has any. */
export const NO_AGENTS: Agents = { host: { root: () => Promise.reject(new Error("nobody to ask")) }, given: () => [] };
/** Nor here, where Roam itself answers. */
export const noAgentsAt = ({ server }: Roam): Agents => ({ host: { root: (work, ctx, options) => server.host.root(work as never, ctx, options as never) }, given: () => [] });
/** Work as the server of `roam`, for a chat's cards. */
export const asServerAt = ({ server }: Roam): AsServer => (work) => server.host.root((root) => work(root as Ctx), context);
/** A chat's `LocalMachine` where a test reads no files of it. */
export const LOCAL = { home: "/none", dataDir: "/none" };

/** `Workspace`'s methods an owner has, by plain ids. */
type Call<A, R = null> = (args: A, ctx: Ctx<PiRoamPrincipal>) => Promise<R>;
export type Place = {
  makeWorkspace: Call<{ kind: string; name: string; input: object }, { workspace: string }>;
  makeThing: Call<{ kind: string; name: string; input: object }, { thing: string }>;
  moveWorkspace: Call<{ workspace: string; to: string }>;
  archiveWorkspace: Call<{ workspace: string; archived: boolean }>;
  setName: Call<{ name: string }>;
  renameThing: Call<{ thing: string; name: string }>;
  removeThing: Call<{ thing: string }>;
  hideThing: Call<{ thing: string; shown: boolean }>;
  setRole: Call<{ party: object; role: string }>;
  unsetRole: Call<{ party: object }>;
  raise: Call<{ type: string; input: object; why: string }, unknown>;
};

/** One phone's screens socket: `watch` answers the newest frame of a page once `is` holds for it. */
async function phone(server: TestServer, kinds: Kinds & Pick<Items, "icons">, principal: PiRoamPrincipal, { webPages = changing(false), kept }: { webPages?: Switch; kept?: number }) {
  const frames: JsonRecord[] = [];
  const told = new EventEmitter();
  const socket = Object.assign(new EventEmitter(), {
    OPEN: 1,
    readyState: 1,
    bufferedAmount: 0,
    send: (words: string) => {
      frames.push(JSON.parse(words) as JsonRecord);
      told.emit("frame");
    },
  });
  const closed = new AbortController();
  const screens: Screens = {
    ...kinds,
    settings: webPages,
    webPages: () => webPages.value,
    host: server.host,
    views: viewsNow(server.host.usableRegistry(Views)!, server.host.usableRegistry(ServerRuntime)!, undefined, kept),
    server: () => server.host.usableRegistry(Fingerprint)?.value,
    local: () => ({ home: server.home, dataDir: server.dataDir }),
  };
  const raw = (words: string) => socket.emit("message", words);
  const say = (frame: JsonRecord) => raw(JSON.stringify(frame));
  const running = server.host.root(
    async (ctx) => {
      await screensSocket(socket as never, undefined as never, ctx, screens);
      told.emit("ready");
      await new Promise((resolve) => closed.signal.addEventListener("abort", resolve));
    },
    context,
    { principal },
  );
  await new Promise((resolve) => told.once("ready", resolve));
  let count = 0;
  return {
    frames,
    raw,
    say,
    watch: (entry: string, page: string, draws: string[] = ["file", "page", "dressed"], scope = "server") => {
      const watch = `w${(count += 1)}`;
      say({ type: "watch", watch, entry, scope, page, v: 1, draws });
      const newest = () => frames.findLast((frame) => frame.watch === watch);
      return {
        frames: () => frames.filter((frame) => frame.watch === watch),
        end: () => say({ type: "unwatch", watch }),
        /** Taps a button, or changes a row; answers the result. */
        act: async (action: string, row?: string, values: Record<string, unknown> = {}, sharing: object = ALLOWED): Promise<JsonRecord> => {
          const call = `c${(count += 1)}`;
          say({ type: "act", watch, call, action, ...(row ? { row } : {}), values: Object.entries(values).map(([field, value]) => ({ field, value })), sharing });
          for (const end = Date.now() + 10_000; ; ) {
            const result = frames.find((frame) => frame.type === "result" && frame.call === call);
            if (result) return result;
            if (Date.now() > end) throw new Error(`No result of ${action}`);
            await new Promise((resolve) => setTimeout(resolve, 20));
          }
        },
        until: async (is: (value: any, frame: JsonRecord) => unknown): Promise<any> => {
          for (const end = Date.now() + 10_000; ; ) {
            const frame = newest();
            if (frame && is(frame.value ?? {}, frame)) return frame.value;
            if (Date.now() > end) throw new Error(`Never came; the newest: ${JSON.stringify(frame)}`);
            await new Promise((resolve) => setTimeout(resolve, 20));
          }
        },
      };
    },
    close: async () => {
      socket.readyState = 3;
      socket.emit("close");
      closed.abort();
      await running;
    },
  };
}
