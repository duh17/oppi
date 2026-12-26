import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { afterAll, afterEach, describe, expect, it, vi } from "vitest";

// Loggers read the level when their module loads; the commit hook runs tests at `error`.
const previousLogLevel = vi.hoisted(() => {
  const previous = process.env.OPPI_LOG_LEVEL;
  process.env.OPPI_LOG_LEVEL = "info";
  return previous;
});
afterAll(() => {
  if (previousLogLevel === undefined) delete process.env.OPPI_LOG_LEVEL;
  else process.env.OPPI_LOG_LEVEL = previousLogLevel;
});

import { PluginHost } from "../src/plugin-host.js";
import { SCREEN_PAGE_MAX_BYTES } from "../src/shared/plugin-screens.js";
import type { ViewConversation } from "../src/plugin-view-conversation.js";
import {
  announceViewListings,
  CHAT_INDEX_ID,
  serveViews,
  serveViewSessions,
  viewSwitchesChanged,
  type ViewSession,
} from "../src/plugin-views.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import { SERVER_FEATURE_DEFAULTS } from "../src/server-features.js";
import type { ScreensClientMessage } from "../src/types.js";
import { FakeScreensSocket, screensClient } from "./harness/screens-client.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createIdentityRoutes } from "../src/routes/identity.js";
import type { RouteContext } from "../src/routes/types.js";
import { makeResponse, makeUnconfiguredVoiceBackendHealth } from "./harness/route-test-helpers.js";
import { makeTempDir } from "./harness/temp-dir.js";

const hosts: PluginHost[] = [];
const sockets: FakeScreensSocket[] = [];
afterEach(async () => {
  // A closed socket releases its watches before the host goes.
  for (const ws of sockets.splice(0)) ws.terminate();
  await Promise.all(hosts.splice(0).map((host) => host.close()));
  serveViewSessions(undefined);
  announceViewListings(undefined);
});

function write(path: string, text: string): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, text);
}

/**
 * A plugin whose view lists the words `add` gave each page, and can break its own page on purpose.
 * Without `feature` it offers only its view: no extension, and a workspace scope too. `menu` lists
 * it in the server menu, while `globalThis.menuListed` says so.
 */
function viewPlugin(id: string, order: number, feature?: string, menu = false): string {
  const placement = menu
    ? `serverMenu({ order: ${order}, listedWhen: () => globalThis.menuListed === true })`
    : `sidebar({ order: ${order}${feature ? `, feature: ${JSON.stringify(feature)}` : ", workspace: true"} })`;
  return `
import { defineExtension, definePlugin, defineView, serverMenu, sidebar } from "oppi/v1";
/** Each page's words and what its next draw does, by scope and page. */
const pages = new Map();
const scopeOf = ({ target }) => target.scope === "server" ? "server" : "workspace:" + target.workspaceId;
const of = (at) => {
  const key = scopeOf(at) + "|" + at.page;
  if (!pages.has(key)) pages.set(key, { words: [], mode: "ok" });
  return pages.get(key);
};
const set = (mode) => ({ title: mode, run: (_input, { at }) => { of(at).mode = mode; } });
const view = defineView({
  id: ${JSON.stringify(id)}, title: "Things", icon: "list.bullet", placement: ${placement},
  load: (at) => (of(at).mode === "gone" ? undefined : { ...of(at), words: [...of(at).words] }),
  page: ({ words, mode }, at) => ({ title: at.page + " in " + scopeOf(at), sections: [{ id: "main",
    rows: mode === "huge" ? [{ kind: "text", id: "x", text: "x".repeat(${SCREEN_PAGE_MAX_BYTES}) }]
      : mode === "unknown-kind" ? [{ kind: "chart", id: "c" }]
      : words.map((word, i) => ({ kind: "text", id: "w" + i, text: word })) }] }),
  actions: {
    add: { title: "Add", run: ({ values }, { at }) => { of(at).mode = "ok"; of(at).words.push(String(Object.values(values)[0])); } },
    slow: { title: "Slow", run: async (_input, { at }) => { await new Promise((resolve) => setTimeout(resolve, 100)); of(at).words.push("slow"); } },
    huge: set("huge"),
    "unknown-kind": set("unknown-kind"),
    gone: set("gone"),
    leave: { title: "Leave", run: () => ({ nav: { kind: "pop" } }) },
  },
});
export default definePlugin({
  ${feature ? `extension: defineExtension({ name: ${JSON.stringify(id)} }),` : ""}
  views: [view],
});
`;
}

/**
 * The view host's own test bed: a count the test holds (`globalThis.counter`), whose load can
 * break and wait, and whose `bump` button takes its title, role, confirmation and `pending` from
 * its action. Its jobs, whose Stop is an item's action, show while the count is under 100.
 * `version` stands for a plugin's code: a reload changes the page's title. Without `watches` the
 * view has no `watch`.
 */
function counterPlugin(version = 1, watches = true): string {
  const watch = `
  watch: (at, changed) => {
    counter.watching.push(at.page);
    counter.changed = changed;
    return () => { counter.watching.splice(counter.watching.indexOf(at.page), 1); };
  },`;
  return `
import { definePlugin, defineView, sidebar, ViewError } from "oppi/v1";
const counter = globalThis.counter;
export const view = defineView({
  id: "test.counter", title: "Counter", icon: "list.bullet",
  placement: sidebar({ order: 40, workspace: true }),
  load: async (at) => {
    counter.loads.push(at.page);
    await counter.loadGate;
    if (counter.broken) throw new Error("the store is down");
    return counter.value;
  },
  page: (n) => ({ title: "Count v${version}", sections: [{ id: "main", rows: [
    { kind: "value", id: "n", label: "Count", value: String(n) },
    { kind: "button", id: "bump", action: "bump" },
    ...(n < 100 ? [
      { kind: "item", id: "job", title: "Job", action: { id: "stop", values: { job: "j1" } } },
      { kind: "item", id: "job2", title: "Job 2", action: { id: "stop", values: { job: "j2" } } },
    ] : []),
    { kind: "item", id: "log", title: "Log", action: { id: "inspect", values: { log: "l1" } } },
    { kind: "item", id: "pane", title: "Pane", actions: [{ id: "close", values: { pane: "p1" } }] },
  ] }] }),
  actions: {
    bump: { title: "Bump", pending: "Bumping\u2026", role: "destructive",
      confirm: { title: "Bump the count?", button: "Bump" },
      run: async () => { await counter.runGate; counter.value += 1; } },
    inspect: { title: "Inspect", run: () => undefined },
    stop: { title: "Stop", pending: "Stopping\u2026", role: "destructive",
      confirm: { title: "Stop the job?", button: "Stop" },
      run: async (input) => { await counter.runGate; counter.stopped.push(input); } },
    close: { title: "Close", symbol: "xmark.circle", pending: "Closing\u2026", role: "destructive",
      confirm: { title: "Close the pane?", button: "Close" },
      run: async (input) => { await counter.runGate; counter.closed.push(input); } },
    refuse: { title: "Refuse", run: () => { throw new ViewError("Not now."); } },
    crash: { title: "Crash", run: () => { throw new Error("the action broke"); } },
  },${watches ? watch : ""}
});
export default definePlugin({ views: [view] });
`;
}

/**
 * A chat view: each chat's notes by `<view id>|<session id>` (`globalThis.notes`), so it needs no
 * conversation and works in a Classic chat; a chat without notes has no view. Its summary counts the notes;
 * `add` adds the value it is sent. With `extension`, its plugin has that switch and allows only
 * the host runtime, and its view opens in a wide pane and is pinnable. It records each chat it loads for, and whether it had a conversation
 * (`globalThis.chatLoads`), and each page it watches, by `<key>|<page>`, with its `changed`
 * (`globalThis.chatWatches`).
 */
function chatPlugin(id: string, order: number, extension?: string): string {
  return `
import { chat, defineExtension, definePlugin, defineView } from "oppi/v1";
const notes = () => globalThis.notes;
const key = (target) => ${JSON.stringify(id)} + "|" + target.sessionId;
const of = (target) => notes().get(key(target));
const view = defineView({
  id: ${JSON.stringify(id)}, title: ${JSON.stringify(id)}, icon: "list.bullet",
  placement: chat({ order: ${order}${extension ? ', opens: "pane", size: "wide", pinnable: true' : ""} }),
  load: ({ target }) => {
    globalThis.chatLoads.push(${JSON.stringify(id)} + " " + target.sessionId + (target.conversation ? " conversation" : ""));
    return of(target)?.length ? { words: [...of(target)] } : undefined;
  },
  page: ({ words }) => ({
    title: ${JSON.stringify(id)},
    summary: { title: ${JSON.stringify(id)}, status: { text: words.length + " notes", tone: "accent" } },
    sections: [{ id: "notes", rows: words.map((word, i) => ({ kind: "text", id: "n" + i, text: word })) }],
  }),
  actions: {
    add: { title: "Add", run: ({ values }, { at }) => {
      const list = of(at.target) ?? [];
      list.push(String(values.note));
      notes().set(key(at.target), list);
    } },
  },
  watch: (at, changed) => {
    const watching = key(at.target) + "|" + at.page;
    globalThis.chatWatches.set(watching, changed);
    return () => globalThis.chatWatches.delete(watching);
  },
});
export default definePlugin({
  ${extension ? `extension: defineExtension({ name: ${JSON.stringify(extension)}, runtimes: ["host"] }),` : ""}
  views: [view],
});
`;
}

/** What the counter plugin reads and the test steers. */
interface Counter {
  value: number;
  broken: boolean;
  loads: string[];
  watching: string[];
  /** What each `stop` ran with: the row and the values the host gave it. */
  stopped: unknown[];
  /** What each `close`, the pane's swipe action, ran with. */
  closed: unknown[];
  loadGate?: Promise<void>;
  runGate?: Promise<void>;
  changed?: () => void;
}

function resetCounter(): Counter {
  const counter: Counter = {
    value: 0,
    broken: false,
    loads: [],
    watching: [],
    stopped: [],
    closed: [],
  };
  (globalThis as { counter?: Counter }).counter = counter;
  return counter;
}

async function loadedHost() {
  const counter = resetCounter();
  (globalThis as { notes?: Map<string, string[]> }).notes = new Map();
  const chatLoads: string[] = [];
  (globalThis as { chatLoads?: string[] }).chatLoads = chatLoads;
  const chatWatches = new Map<string, () => void>();
  (globalThis as { chatWatches?: Map<string, () => void> }).chatWatches = chatWatches;
  /** The extensions switched off; every other is on. */
  const switchedOff = new Set<string>();
  const base = makeTempDir("oppi-screens-");
  const builtInDir = join(base, "built-in");
  const agentDir = join(base, "agent");
  write(
    join(builtInDir, "package.json"),
    JSON.stringify({
      name: "test-built-ins",
      private: true,
      chord: { plugins: ["./things", "./first", "./menu", "./counter", "./notes", "./tasks"] },
    }),
  );
  for (const [dir, source] of [
    ["things", viewPlugin("test.things", 20, "mcp")],
    ["first", viewPlugin("test.first", 10)],
    ["menu", viewPlugin("test.menu", 30, undefined, true)],
    ["counter", counterPlugin()],
    ["notes", chatPlugin("test.notes", 20)],
    ["tasks", chatPlugin("test.tasks", 10, "test-tasks")],
  ] as const) {
    write(join(builtInDir, dir, "package.json"), JSON.stringify({ name: dir }));
    write(join(builtInDir, dir, "server.ts"), source);
  }
  const host = new PluginHost({
    builtInDir,
    agentDir,
    required: new Set(),
    enabled: (name) => !switchedOff.has(name),
    core: { first: [CodingTools], afterBuiltIns: [] },
  });
  hosts.push(host);
  const report = await host.load();
  expect(report.errors).toEqual([]);
  /** Gives the counter plugin new code and reloads every plugin. */
  const reloadCounter = async (version: number, watches = true): Promise<void> => {
    write(join(builtInDir, "counter", "server.ts"), counterPlugin(version, watches));
    expect((await host.reload()).errors).toEqual([]);
  };
  return Object.assign(host, { reloadCounter, counter, switchedOff, chatLoads, chatWatches });
}

/** A screens stream over `host`'s views, and one app's socket on it. */
function streamOf(host: PluginHost, options: { pingIntervalMs?: number } = {}) {
  /** The server's switches the stream reads; a test turns one off and calls `featuresChanged`. */
  const features = { ...SERVER_FEATURE_DEFAULTS };
  const mux = new ScreensStreamMux({
    views: async () => host.views(),
    features: () => features,
    workspaceExists: (id) => id === "ws1",
    ...options,
  });
  const client = screensClient(mux);
  sockets.push(client.ws);
  return { mux, features, ...client };
}

async function connect(options: { pingIntervalMs?: number } = {}) {
  const host = await loadedHost();
  return { host, ...streamOf(host, options) };
}

/** `/server/info` as an app reads it, with `pluginViews` as the server's views. */
async function serverInfo(pluginViews: () => Promise<unknown>, config: object = {}) {
  const ctx = {
    storage: {
      getConfig: () => config,
      listWorkspaces: () => [],
      listSessions: () => [],
      getDataDir: () => makeTempDir("oppi-screens-info-"),
    },
    sessions: { durableSessionsAvailable: () => false, pluginViews },
    sessionRuntimes: { getActiveSessionIds: () => new Set() },
    skillRegistry: { list: () => [] },
    getModelCatalog: () => [],
    voiceBackendHealth: makeUnconfiguredVoiceBackendHealth(),
    serverStartedAt: Date.now(),
  } as unknown as RouteContext;
  const res = makeResponse();
  await createIdentityRoutes(
    ctx,
    createRouteHelpers(),
  )({
    method: "GET",
    path: "/server/info",
    url: new URL("http://localhost/server/info"),
    req: {} as never,
    res: res as never,
  });
  return JSON.parse(res.body) as Record<string, unknown> & {
    capabilities: Record<string, unknown>;
  };
}

const watch = (overrides: Partial<Extract<ScreensClientMessage, { type: "watch" }>> = {}) =>
  ({
    type: "watch",
    watch: "w1",
    entry: "test.things",
    scope: "server",
    page: "list",
    v: 1,
    ...overrides,
  }) as const;

describe("plugin screens", () => {
  it("answers /server/info while the plugins load, then lists the views by placement and order", async () => {
    let loads = 0;

    // Nothing loaded yet, and a load that never ends: the answer comes anyway, with no entries,
    // and it started the load. No `serverMenu` yet, so an app keeps its own Usage page meanwhile.
    serveViews(undefined);
    const loading = await serverInfo(() => {
      loads += 1;
      return new Promise(() => undefined);
    });
    expect(loading.capabilities.screens).toEqual({ v: 1, entries: [] });
    expect(loading.sidebar).toEqual([]);
    expect(loading).not.toHaveProperty("serverMenu");
    await vi.waitFor(() => expect(loads).toBe(1));

    // Loaded: the views, the sidebar's with `at`. The load's end tells apps to read `/server/info`
    // again.
    let told = 0;
    announceViewListings(() => (told += 1));
    const host = await loadedHost().finally(() => announceViewListings(undefined));
    expect(told).toBe(1);
    const menu = globalThis as { menuListed?: boolean };
    menu.menuListed = false;
    const loaded = await serverInfo(async () => host.views());
    const things = { title: "Things", icon: "list.bullet" };
    expect(loaded.sidebar).toEqual([
      { id: "test.first", ...things, order: 10, scopes: ["server", "workspace"], at: "sidebar" },
      {
        id: "test.things",
        ...things,
        order: 20,
        scopes: ["server"],
        at: "sidebar",
        feature: "mcp",
      },
      {
        id: "test.counter",
        title: "Counter",
        icon: "list.bullet",
        order: 40,
        scopes: ["server", "workspace"],
        at: "sidebar",
      },
    ]);
    // The server menu's view is never in `sidebar`, which an older app lists whole; while its
    // `listedWhen` says no it is in no list, but the stream still serves it. Chat views are apart
    // too, by order, each saying what it opens in, and `pinnable` only where the view opts in; the
    // chat index leads what the stream serves.
    expect(loaded.serverMenu).toEqual([]);
    const chatEntry = { icon: "list.bullet", scopes: ["session"], at: "chat" };
    expect(loaded.chat).toEqual([
      {
        id: "test.tasks",
        title: "test.tasks",
        ...chatEntry,
        order: 10,
        opens: "pane",
        size: "wide",
        pinnable: true,
      },
      {
        id: "test.notes",
        title: "test.notes",
        ...chatEntry,
        order: 20,
        opens: "drawer",
        size: "regular",
      },
    ]);
    // Off by default: the entry leaves the field out, which an app reads as no Pin.
    expect(loaded.chat[1]).not.toHaveProperty("pinnable");
    const served = ["test.things", "test.first", "test.menu", "test.counter", "test.notes"];
    expect(loaded.capabilities.screens).toEqual({
      v: 1,
      entries: [CHAT_INDEX_ID, ...served, "test.tasks"],
    });
    menu.menuListed = true;
    const listed = await serverInfo(async () => host.views());
    expect(listed.serverMenu).toEqual([
      { id: "test.menu", ...things, order: 30, scopes: ["server"], at: "serverMenu" },
    ]);
    expect(listed.sidebar).toEqual(loaded.sidebar);
    // A plugin that offers only views is no extension: sessions and the lists skip it.
    expect(host.plugins.map((plugin) => plugin.name)).toEqual(["things", "tasks"]);
    expect(loaded.features).toEqual(SERVER_FEATURE_DEFAULTS);

    // A view whose plugin's extension is off is neither listed nor served.
    host.switchedOff.add("test-tasks");
    const tasksOff = await serverInfo(async () => host.views());
    expect((tasksOff.chat as { id: string }[]).map((entry) => entry.id)).toEqual(["test.notes"]);
    expect(tasksOff.capabilities.screens).toEqual({ v: 1, entries: [CHAT_INDEX_ID, ...served] });
    host.switchedOff.clear();

    // A view whose feature is off is not listed, nor served; the switches say which are off.
    const mcpOff = await serverInfo(async () => host.views(), { features: { mcp: false } });
    expect((mcpOff.sidebar as { id: string }[]).map((entry) => entry.id)).toEqual([
      "test.first",
      "test.counter",
    ]);
    expect(mcpOff.capabilities.screens).toEqual({
      v: 1,
      entries: [CHAT_INDEX_ID, ...served.slice(1), "test.tasks"],
    });
    expect(mcpOff.features).toEqual({ ...SERVER_FEATURE_DEFAULTS, mcp: false });
    delete menu.menuListed;
  });

  it("ends the watches of an entry whose feature turns off, and refuses new ones while it is off", async () => {
    const c = await connect();
    c.send(watch());
    c.send(watch({ watch: "w2", entry: "test.first" }));
    await vi.waitFor(() => expect(c.ws.sent.filter((m) => m.type === "value")).toHaveLength(2));

    c.features.mcp = false;
    c.mux.featuresChanged();
    expect(c.ws.sent.filter((m) => m.type === "ended")).toEqual([
      { type: "ended", watch: "w1", reason: "off" },
    ]);
    c.send(watch({ watch: "w3" }));
    await vi.waitFor(() =>
      expect(c.ws.sent.at(-1)).toEqual({ type: "ended", watch: "w3", reason: "off" }),
    );

    // The other entry's watch still runs.
    c.send({
      type: "act",
      watch: "w2",
      call: "c1",
      action: "add",
      values: [{ field: "w", value: "on" }],
    });
    expect(await c.frame("result")).toEqual({ type: "result", call: "c1", ok: true });
  });

  it("counts a watch from its message, so the limit holds while the plugins load", async () => {
    const mux = new ScreensStreamMux({
      views: () => new Promise(() => undefined),
      features: () => SERVER_FEATURE_DEFAULTS,
      workspaceExists: () => true,
    });
    const ws = new FakeScreensSocket();
    mux.handleWebSocket(ws as never);
    for (let n = 1; n <= 65; n++)
      ws.emit("message", Buffer.from(JSON.stringify(watch({ watch: `w${n}` }))), false);
    await vi.waitFor(() =>
      expect(ws.sent).toEqual([{ type: "failed", watch: "w65", message: "Too many open screens" }]),
    );
    ws.terminate();
  });

  it("sends a watched page whole, then each change as ops on it", async () => {
    const c = await connect();
    c.send(watch());
    // Every page shows loading until its view's first load answers.
    expect((await c.frame("value")).value).toEqual({
      title: "",
      state: { kind: "loading" },
      sections: [],
    });
    await c.settled("w1", { title: "list in server", sections: [{ id: "main", rows: [] }] });
    expect(c.ws.sent.filter((m) => m.type === "value")).toHaveLength(1);

    const before = c.ws.sent.length;
    c.send({
      type: "act",
      watch: "w1",
      call: "c1",
      action: "add",
      values: [{ field: "word", value: "hello" }],
    });
    expect(await c.frame("result", before)).toEqual({ type: "result", call: "c1", ok: true });
    // Only the new row travels, not the page; a kind every app draws carries no computed floor.
    const row = { kind: "text", id: "w0", text: "hello" };
    expect((await c.frame("ops", before)).ops).toEqual([
      ["p", ["sections", 0, "rows"], 0, 0, [row]],
    ]);
    await c.settled("w1", { title: "list in server", sections: [{ id: "main", rows: [row] }] });
  });

  it("answers each act with its own result, failures and navigation included", async () => {
    const c = await connect();
    c.send(watch());
    await c.frame("value");
    c.send({ type: "act", watch: "w1", call: "c1", action: "nope" });
    c.send({ type: "act", watch: "w1", call: "c2", action: "leave" });
    c.send({ type: "act", watch: "other", call: "c3", action: "add" });
    await vi.waitFor(() => expect(c.ws.sent.filter((m) => m.type === "result")).toHaveLength(3));
    const results = Object.fromEntries(
      c.ws.sent.flatMap((m) => (m.type === "result" ? [[m.call, m]] : [])),
    );
    expect(results.c1).toEqual({
      type: "result",
      call: "c1",
      ok: false,
      message: "Unknown action nope",
    });
    expect(results.c2).toEqual({ type: "result", call: "c2", ok: true, nav: { kind: "pop" } });
    expect(results.c3).toMatchObject({ ok: false, message: "This page is not open." });
  });

  it("refuses a page over budget or outside the vocabulary, and diffs the next good one against the last sent", async () => {
    const c = await connect();
    c.send(watch());
    await c.settled("w1", { title: "list in server", sections: [{ id: "main", rows: [] }] });
    let seen = c.ws.sent.length;
    c.send({ type: "act", watch: "w1", call: "c1", action: "huge" });
    expect((await c.frame("failed", seen)).message).toMatch(/budget is 65536/);
    seen = c.ws.sent.length;
    c.send({ type: "act", watch: "w1", call: "c2", action: "unknown-kind" });
    expect((await c.frame("failed", seen)).message).toMatch(
      /row kind "chart" is not one this server knows/,
    );

    // The app still holds the last good page; the next good one is diffed against it.
    expect(c.replica("w1")).toEqual({
      title: "list in server",
      sections: [{ id: "main", rows: [] }],
    });
    c.send({
      type: "act",
      watch: "w1",
      call: "c3",
      action: "add",
      values: [{ field: "w", value: "ok" }],
    });
    await c.settled("w1", {
      title: "list in server",
      sections: [{ id: "main", rows: [{ kind: "text", id: "w0", text: "ok" }] }],
    });
  });

  it("ends a watch whose page goes, and one the server cannot serve", async () => {
    const c = await connect();
    c.send(watch());
    await c.frame("value");
    c.send({ type: "act", watch: "w1", call: "c1", action: "gone" });
    expect(await c.frame("ended")).toEqual({ type: "ended", watch: "w1", reason: "gone" });

    const seen = c.ws.sent.length;
    c.send(watch({ watch: "a", entry: "test.unknown" }));
    c.send(watch({ watch: "b", v: 2 }));
    c.send(watch({ watch: "c", scope: "workspace:w1" }));
    c.send(watch({ watch: "d", page: "a/b/c/d" }));
    await vi.waitFor(() => expect(c.ws.sent.length).toBe(seen + 4));
    expect(
      Object.fromEntries(c.ws.sent.slice(seen).map((m) => [(m as { watch: string }).watch, m])),
    ).toEqual({
      a: { type: "ended", watch: "a", reason: "gone" },
      b: { type: "ended", watch: "b", reason: "unsupported" },
      c: { type: "ended", watch: "c", reason: "unsupported" },
      d: { type: "ended", watch: "d", reason: "unsupported" },
    });
  });

  it("serves a workspace scope to an entry that has one, for a workspace that exists", async () => {
    const c = await connect();
    c.send(watch({ entry: "test.first", scope: "workspace:ws1" }));
    await c.settled("w1", { title: "list in workspace:ws1", sections: [{ id: "main", rows: [] }] });
    c.send(watch({ watch: "w2", entry: "test.first", scope: "workspace:gone" }));
    c.send(watch({ watch: "w3", entry: "test.first", scope: "workspace:" }));
    await vi.waitFor(() =>
      expect(c.ws.sent.filter((m) => m.type === "ended")).toEqual([
        { type: "ended", watch: "w2", reason: "gone" },
        { type: "ended", watch: "w3", reason: "unsupported" },
      ]),
    );
  });

  it("runs an act sent while its page opens, and finishes one whose page is unwatched meanwhile", async () => {
    const c = await connect();
    // The act follows the watch at once, before the plugins answered.
    c.send(watch());
    c.send({
      type: "act",
      watch: "w1",
      call: "c1",
      action: "add",
      values: [{ field: "w", value: "early" }],
    });
    expect(await c.frame("result")).toEqual({ type: "result", call: "c1", ok: true });

    // A change in flight is the person's: leaving the page does not cancel it.
    const seen = c.ws.sent.length;
    c.send({ type: "act", watch: "w1", call: "c2", action: "slow" });
    c.send({ type: "unwatch", watch: "w1" });
    // It wrote its page after the unwatch: an aborted act would fail here.
    expect(await c.frame("result", seen)).toEqual({ type: "result", call: "c2", ok: true });
  });

  it("keeps a socket that answers pings and drops one the network lost", async () => {
    const c = await connect({ pingIntervalMs: 10 });
    c.send(watch());
    await c.frame("value");
    // Answered pings: still open after many intervals.
    await vi.waitFor(() => expect(c.ws.pings).toBeGreaterThan(5));
    expect(c.ws.readyState).toBe(c.ws.OPEN);

    // The app is gone without a close: the third missed pong terminates the socket.
    c.ws.answersPings = false;
    const before = c.ws.pings;
    await vi.waitFor(() => expect(c.ws.readyState).not.toBe(c.ws.OPEN));
    expect(c.ws.pings - before).toBeLessThanOrEqual(3);
    const pings = c.ws.pings;
    await new Promise((resolve) => setTimeout(resolve, 50));
    expect(c.ws.pings).toBe(pings);
  });

  it("logs each connect, watch and close as metadata, never a page or a form's values", async () => {
    const lines: Record<string, unknown>[] = [];
    const stderr = vi.spyOn(process.stderr, "write").mockImplementation((chunk) => {
      for (const line of String(chunk).split("\n"))
        if (line.startsWith("{")) lines.push(JSON.parse(line) as Record<string, unknown>);
      return true;
    });
    try {
      const c = await connect();
      c.send(watch());
      c.send(watch({ watch: "w2", entry: "test.first", scope: "workspace:ws1", page: "add" }));
      await c.frame("value");
      c.send({
        type: "act",
        watch: "w1",
        call: "c1",
        action: "add",
        values: [{ field: "w", value: "secret-draft" }],
      });
      await c.frame("result");
      c.ws.readyState = 3;
      c.ws.emit("close", 1001);

      const screens = lines.filter((line) => line.component === "screens_stream");
      const connId = screens[0]?.connId;
      // The time and the duration vary; every other field is the line's whole content.
      const shown = screens.map((line) =>
        Object.fromEntries(
          Object.entries(line).filter(([key]) => key !== "ts" && key !== "durationMs"),
        ),
      );
      expect(shown).toEqual([
        {
          level: "info",
          event: "ws.screens_stream_connected",
          component: "screens_stream",
          connId,
          path: "/screens/stream",
        },
        {
          level: "info",
          event: "screens.watch",
          component: "screens_stream",
          connId,
          watch: "w1",
          entry: "test.things",
          scope: "server",
          page: "list",
        },
        {
          level: "info",
          event: "screens.watch",
          component: "screens_stream",
          connId,
          watch: "w2",
          entry: "test.first",
          scope: "workspace:ws1",
          page: "add",
        },
        {
          level: "info",
          event: "ws.screens_stream_closed",
          component: "screens_stream",
          connId,
          code: 1001,
          watches: 2,
        },
      ]);
      expect(typeof screens[3]?.durationMs).toBe("number");
      expect(JSON.stringify(lines)).not.toContain("secret-draft");
    } finally {
      stderr.mockRestore();
    }
  });
});

/** The log's JSON lines while `run` runs. */
async function logged(run: () => Promise<void>): Promise<Record<string, unknown>[]> {
  const lines: Record<string, unknown>[] = [];
  const stderr = vi.spyOn(process.stderr, "write").mockImplementation((chunk) => {
    for (const line of String(chunk).split("\n"))
      if (line.startsWith("{")) lines.push(JSON.parse(line) as Record<string, unknown>);
    return true;
  });
  try {
    await run();
  } finally {
    stderr.mockRestore();
  }
  return lines;
}

/** A held promise the test lets go of. */
function gate(): { promise: Promise<void>; open: () => void } {
  let open: () => void = () => undefined;
  const promise = new Promise<void>((resolve) => (open = resolve));
  return { promise, open };
}

describe("the view host", () => {
  /** One of the counter's jobs, its Stop as the `stop` action completes it, with `changes`. */
  const job = (id: string, title: string, value: string, changes: object = {}) => ({
    kind: "item",
    id,
    title,
    action: {
      id: "stop",
      values: { job: value },
      title: "Stop",
      role: "destructive",
      confirm: { title: "Stop the job?", button: "Stop" },
      ...changes,
    },
  });
  /**
   * The counter's page at `n`, its button and its items' buttons as their actions complete them,
   * and `button`'s, the first job's (`stop`), the second's (`stop2`) and the pane's swipe action's
   * (`close`) changes.
   */
  const counterPage = (
    n: number,
    button: object = {},
    title = "Count v1",
    stop: object = {},
    stop2: object = {},
    close: object = {},
  ) => ({
    title,
    sections: [
      {
        id: "main",
        rows: [
          { kind: "value", id: "n", label: "Count", value: String(n) },
          {
            kind: "button",
            id: "bump",
            action: "bump",
            title: "Bump",
            role: "destructive",
            confirm: { title: "Bump the count?", button: "Bump" },
            ...button,
          },
          job("job", "Job", "j1", stop),
          job("job2", "Job 2", "j2", stop2),
          {
            kind: "item",
            id: "log",
            title: "Log",
            action: { id: "inspect", values: { log: "l1" }, title: "Inspect" },
          },
          {
            kind: "item",
            id: "pane",
            title: "Pane",
            actions: [
              {
                id: "close",
                values: { pane: "p1" },
                symbol: "xmark.circle",
                title: "Close",
                role: "destructive",
                confirm: { title: "Close the pane?", button: "Close" },
                ...close,
              },
            ],
          },
        ],
      },
    ],
  });
  const loadingPage = { title: "", state: { kind: "loading" }, sections: [] };
  const counter = watch({ entry: "test.counter" });

  it("shows loading while the first load runs, then draws the page from load and page", async () => {
    const c = await connect();
    const loading = gate();
    c.host.counter.loadGate = loading.promise;
    c.send(counter);
    await vi.waitFor(() => expect(c.host.counter.loads).toEqual(["list"]));
    expect(c.replica("w1")).toEqual(loadingPage);
    loading.open();
    await c.settled("w1", counterPage(0));
  });

  it("runs an action, shows its pending title meanwhile, then loads and draws again", async () => {
    const c = await connect();
    c.send(counter);
    await c.settled("w1", counterPage(0));
    const running = gate();
    c.host.counter.runGate = running.promise;
    const seen = c.ws.sent.length;
    c.send({ type: "act", watch: "w1", call: "c1", action: "bump", row: "bump" });
    await c.settled("w1", counterPage(0, { title: "Bumping\u2026", disabled: true }));
    running.open();
    expect(await c.frame("result", seen)).toEqual({ type: "result", call: "c1", ok: true });
    await c.settled("w1", counterPage(1));
  });

  it("runs an item's action with the values its row carries on the page, never the app's", async () => {
    const c = await connect();
    c.send(counter);
    await c.settled("w1", counterPage(0));
    const running = gate();
    c.host.counter.runGate = running.promise;
    const seen = c.ws.sent.length;
    // An app that sends values of its own for the row gets the row's.
    c.send({
      type: "act",
      watch: "w1",
      call: "c1",
      action: "stop",
      row: "job",
      values: [{ field: "job", value: "someone-else" }],
    });
    await c.settled(
      "w1",
      counterPage(0, {}, "Count v1", { title: "Stopping\u2026", disabled: true }),
    );
    running.open();
    expect(await c.frame("result", seen)).toEqual({ type: "result", call: "c1", ok: true });
    expect(c.host.counter.stopped).toEqual([{ row: "job", values: { job: "j1" } }]);
    await c.settled("w1", counterPage(0));
  });

  it("refuses an item's action for no row, a row of another action, or a row that is no item", async () => {
    const c = await connect();
    c.send(counter);
    await c.settled("w1", counterPage(0));
    const values = [{ field: "job", value: "someone-else" }];
    c.send({ type: "act", watch: "w1", call: "c1", action: "stop", values });
    c.send({ type: "act", watch: "w1", call: "c2", action: "stop", row: "log", values });
    c.send({ type: "act", watch: "w1", call: "c3", action: "stop", row: "bump", values });
    await vi.waitFor(() => expect(c.ws.sent.filter((m) => m.type === "result")).toHaveLength(3));
    for (const call of ["c1", "c2", "c3"])
      expect(c.ws.sent).toContainEqual({
        type: "result",
        call,
        ok: false,
        message: "That row has no such action.",
      });
    expect(c.host.counter.stopped).toEqual([]);
  });

  it("runs an item's swipe action as its button: the row's values, its pending on that row", async () => {
    const c = await connect();
    c.send(counter);
    // The page lends the swipe action its view action's title, symbol, role and confirm.
    await c.settled("w1", counterPage(0));
    const running = gate();
    c.host.counter.runGate = running.promise;
    const seen = c.ws.sent.length;
    c.send({
      type: "act",
      watch: "w1",
      call: "c1",
      action: "close",
      row: "pane",
      values: [{ field: "pane", value: "someone-else" }],
    });
    await c.settled(
      "w1",
      counterPage(0, {}, "Count v1", {}, {}, { title: "Closing\u2026", disabled: true }),
    );
    running.open();
    expect(await c.frame("result", seen)).toEqual({ type: "result", call: "c1", ok: true });
    expect(c.host.counter.closed).toEqual([{ row: "pane", values: { pane: "p1" } }]);
    await c.settled("w1", counterPage(0));
  });

  it("refuses a swipe action for a row that does not carry it, and for no row", async () => {
    const c = await connect();
    c.send(counter);
    await c.settled("w1", counterPage(0));
    const values = [{ field: "pane", value: "p1" }];
    c.send({ type: "act", watch: "w1", call: "c1", action: "close", row: "job", values });
    c.send({ type: "act", watch: "w1", call: "c2", action: "close", values });
    await vi.waitFor(() => expect(c.ws.sent.filter((m) => m.type === "result")).toHaveLength(2));
    for (const call of ["c1", "c2"])
      expect(c.ws.sent).toContainEqual({
        type: "result",
        call,
        ok: false,
        message: "That row has no such action.",
      });
    expect(c.host.counter.closed).toEqual([]);
  });

  it("keeps an action an item named off the app's values once no item on the page shows it", async () => {
    const c = await connect();
    c.send(counter);
    await c.settled("w1", counterPage(0));
    // The jobs finish: no item on the page names `stop` any more.
    c.host.counter.value = 100;
    c.send({ type: "act", watch: "w1", call: "c0", action: "refresh" });
    await vi.waitFor(() => expect(JSON.stringify(c.replica("w1"))).not.toContain('"id":"stop"'));
    // An app holding the page from before sends Stop with values of its own, or with none.
    const values = [{ field: "job", value: "someone-else" }];
    c.send({ type: "act", watch: "w1", call: "c1", action: "stop", row: "job", values });
    c.send({ type: "act", watch: "w1", call: "c2", action: "stop", values });
    await vi.waitFor(() => expect(c.ws.sent.filter((m) => m.type === "result")).toHaveLength(3));
    for (const call of ["c1", "c2"])
      expect(c.ws.sent).toContainEqual({
        type: "result",
        call,
        ok: false,
        message: "That row has no such action.",
      });
    expect(c.host.counter.stopped).toEqual([]);
  });

  it("shows one item's run as pending on that item alone, while others of its action stay", async () => {
    const c = await connect();
    c.send(counter);
    await c.settled("w1", counterPage(0));
    const first = gate();
    c.host.counter.runGate = first.promise;
    const pending = { title: "Stopping\u2026", disabled: true };
    c.send({ type: "act", watch: "w1", call: "c1", action: "stop", row: "job" });
    await c.settled("w1", counterPage(0, {}, "Count v1", pending));
    // A second job's Stop while the first runs: each shows its own, and the first ending leaves
    // the second still pending.
    const second = gate();
    c.host.counter.runGate = second.promise;
    c.send({ type: "act", watch: "w1", call: "c2", action: "stop", row: "job2" });
    await c.settled("w1", counterPage(0, {}, "Count v1", pending, pending));
    first.open();
    await vi.waitFor(() => expect(c.host.counter.stopped).toHaveLength(1));
    await c.settled("w1", counterPage(0, {}, "Count v1", {}, pending));
    second.open();
    await c.settled("w1", counterPage(0));
    expect(c.host.counter.stopped).toEqual([
      { row: "job", values: { job: "j1" } },
      { row: "job2", values: { job: "j2" } },
    ]);
  });

  it("answers a refusal in its words, and a crash with its message and the plugin in the log", async () => {
    const c = await connect();
    c.send(counter);
    await c.settled("w1", counterPage(0));
    const lines = await logged(async () => {
      c.send({ type: "act", watch: "w1", call: "c1", action: "refuse" });
      c.send({ type: "act", watch: "w1", call: "c2", action: "crash" });
      await vi.waitFor(() => expect(c.ws.sent.filter((m) => m.type === "result")).toHaveLength(2));
    });
    const results = c.ws.sent.filter((m) => m.type === "result");
    expect(results).toContainEqual({ type: "result", call: "c1", ok: false, message: "Not now." });
    expect(results).toContainEqual({
      type: "result",
      call: "c2",
      ok: false,
      message: "the action broke",
    });
    // A refusal is the person's answer, not a fault: only the crash is logged.
    expect(lines.filter((line) => line.component === "views")).toEqual([
      expect.objectContaining({
        level: "warn",
        event: "views.action_failed",
        plugin: "counter",
        view: "test.counter",
        page: "list",
        action: "crash",
        error: "the action broke",
      }),
    ]);
  });

  it("shows a throw from load as failed, naming the plugin in the log; Retry loads again", async () => {
    const c = await connect();
    c.host.counter.broken = true;
    const lines = await logged(async () => {
      c.send(counter);
      await c.settled("w1", {
        title: "",
        state: { kind: "failed", title: "Couldn't Load Counter", message: "the store is down" },
        sections: [],
      });
    });
    expect(lines).toContainEqual(
      expect.objectContaining({
        level: "warn",
        event: "views.load_failed",
        plugin: "counter",
        view: "test.counter",
        error: "the store is down",
      }),
    );

    // Retry (the app's `refresh`) shows loading while it loads again.
    c.host.counter.broken = false;
    const loading = gate();
    c.host.counter.loadGate = loading.promise;
    c.send({ type: "act", watch: "w1", call: "c1", action: "refresh" });
    await c.settled("w1", loadingPage);
    loading.open();
    expect(await c.frame("result")).toEqual({ type: "result", call: "c1", ok: true });
    await c.settled("w1", counterPage(0));
  });

  it("draws again on a pull to refresh, when its watch says so, and for whoever `changed` names", async () => {
    const c = await connect();
    c.send(counter);
    await c.settled("w1", counterPage(0));
    // A pull reads the view's source again.
    c.host.counter.value = 1;
    c.send({ type: "act", watch: "w1", call: "c1", action: "refresh" });
    await c.settled("w1", counterPage(1));
    // The page's watch runs from its first drawing and draws it again when it says so.
    await vi.waitFor(() => expect(c.host.counter.watching).toEqual(["list"]));
    c.host.counter.value = 2;
    c.host.counter.changed?.();
    await c.settled("w1", counterPage(2));

    // `view.changed(where)` draws only the pages it names; with nothing, every one.
    c.send({ ...counter, watch: "w2", scope: "workspace:ws1" });
    await c.settled("w2", counterPage(2));
    const { view } = c.host
      .views()
      .views()
      .find((hosted) => hosted.view.id === "test.counter")!;
    c.host.counter.value = 3;
    const loads = c.host.counter.loads.length;
    view.changed({ target: { scope: "workspace", workspaceId: "ws1" } });
    await c.settled("w2", counterPage(3));
    expect(c.host.counter.loads.length).toBe(loads + 1);
    expect(c.replica("w1")).toEqual(counterPage(2));
    view.changed();
    await c.settled("w1", counterPage(3));

    // Leaving every page stops their watches.
    c.send({ type: "unwatch", watch: "w1" });
    c.send({ type: "unwatch", watch: "w2" });
    await vi.waitFor(() => expect(c.host.counter.watching).toEqual([]));
  });

  it("tells apps when a view's changed() moves what the server menu lists, and only then", async () => {
    const menu = globalThis as { menuListed?: boolean };
    menu.menuListed = false;
    const host = await loadedHost();
    let told = 0;
    announceViewListings(() => (told += 1));
    try {
      const { view } = host
        .views()
        .views()
        .find((hosted) => hosted.view.id === "test.menu")!;
      // Nothing it lists moved: nobody hears.
      view.changed();
      await new Promise((resolve) => setImmediate(resolve));
      expect(told).toBe(0);
      // Its `listedWhen` now says yes: apps read `/server/info` again, once for a burst.
      menu.menuListed = true;
      view.changed();
      view.changed();
      await vi.waitFor(() => expect(told).toBe(1));
      await new Promise((resolve) => setImmediate(resolve));
      expect(told).toBe(1);
      menu.menuListed = false;
      view.changed();
      await vi.waitFor(() => expect(told).toBe(2));
    } finally {
      announceViewListings(undefined);
      delete menu.menuListed;
    }
  });

  it("keeps a watched page across a reload of its plugin, drawn and watched by the new code", async () => {
    const c = await connect();
    c.send(counter);
    await c.settled("w1", counterPage(0));
    await vi.waitFor(() => expect(c.host.counter.watching).toEqual(["list"]));

    await c.host.reloadCounter(2);
    await c.settled("w1", counterPage(0, {}, "Count v2"));
    // One watch, the new code's, which draws the page again.
    expect(c.host.counter.watching).toEqual(["list"]);
    c.host.counter.value = 4;
    c.host.counter.changed?.();
    await c.settled("w1", counterPage(4, {}, "Count v2"));

    // Code without a watch stops it; code that has one again starts it on the open page.
    await c.host.reloadCounter(3, false);
    await c.settled("w1", counterPage(4, {}, "Count v3"));
    expect(c.host.counter.watching).toEqual([]);
    await c.host.reloadCounter(4);
    await c.settled("w1", counterPage(4, {}, "Count v4"));
    expect(c.host.counter.watching).toEqual(["list"]);
    c.host.counter.value = 5;
    c.host.counter.changed?.();
    await c.settled("w1", counterPage(5, {}, "Count v4"));
    expect(c.ws.sent.filter((m) => m.type === "ended" || m.type === "failed")).toEqual([]);
  });
});

describe("chat views", () => {
  /** Stands for a durable chat's conversation: the views here only say whether they had one. */
  const conversation = { conversationId: 7 } as unknown as ViewConversation;
  const durable = (sessionId: string, runtime: "host" | "sandbox"): ViewSession => ({
    target: { scope: "session", sessionId, conversation },
    runtime,
  });
  /** Two durable chats, one in a sandbox workspace, and a Classic chat, which has no target. */
  const chats = new Map<string, ViewSession>([
    ["a", durable("a", "host")],
    ["b", durable("b", "host")],
    ["boxed", durable("boxed", "sandbox")],
    ["classic", { runtime: "host" }],
  ]);

  /** A stream whose `session:<id>` scopes name `chats`, its notes, and the views by id. */
  async function connectChats() {
    const c = await connect();
    serveViewSessions({
      find: (id) => chats.get(id),
      // A conversation's `api` names its chat here as the server's DurableSessionDoc does.
      of: async (api) => (api as unknown as { sessionId?: string }).sessionId,
    });
    // As the server wires it: what views offer moved, so watches no longer offered end.
    announceViewListings(() => c.mux.featuresChanged());
    const notes = (globalThis as unknown as { notes: Map<string, string[]> }).notes;
    const view = (id: string) =>
      c.host
        .views()
        .views()
        .find((hosted) => hosted.view.id === id)!.view;
    return { ...c, notes, view };
  }

  const index = (chat: string, id = "i1") =>
    watch({ watch: id, entry: CHAT_INDEX_ID, scope: `session:${chat}` });
  /** A chat view's item on its chat's index: its summary, opening the view. */
  const item = (view: string, chat: string, notes: number) => ({
    kind: "item",
    id: view,
    title: view,
    symbol: "list.bullet",
    status: { text: `${notes} notes`, tone: "accent" },
    link: `oppi://panel?session=${chat}&id=${view}`,
  });
  const indexPage = (...rows: object[]) => ({ title: "Chat", sections: [{ id: "views", rows }] });

  it("refuses a chat the server does not have in words, and a scope a view does not serve", async () => {
    const c = await connectChats();
    c.send(index("nobody"));
    c.send(watch({ watch: "w2", entry: "test.notes", scope: "server" }));
    c.send(watch({ watch: "w3", entry: "test.first", scope: "session:a" }));
    c.send(watch({ watch: "w4", entry: "test.notes", scope: "session:" }));
    expect(await c.ended("i1")).toEqual({
      type: "ended",
      watch: "i1",
      reason: "gone",
      message: "No session nobody on this server.",
    });
    for (const id of ["w2", "w3", "w4"])
      expect(await c.ended(id)).toEqual({ type: "ended", watch: id, reason: "unsupported" });
  });

  it("lists a chat's live views by order then id, from their summaries, each opening its view", async () => {
    const c = await connectChats();
    c.notes.set("test.notes|a", ["one", "two"]);
    c.notes.set("test.tasks|a", ["three"]);
    c.notes.set("test.notes|b", ["four"]);
    c.send(index("a"));
    c.send(index("b", "i2"));
    // `tasks` sorts first by its order; each item opens its view in its own chat.
    await c.settled("i1", indexPage(item("test.tasks", "a", 1), item("test.notes", "a", 2)));
    // A view whose load answers nothing (no notes here) has no item.
    await c.settled("i2", indexPage(item("test.notes", "b", 1)));
    // Each view loaded for its chat, with that chat's conversation.
    expect(c.host.chatLoads).toEqual(
      expect.arrayContaining(["test.notes a conversation", "test.notes b conversation"]),
    );

    // The view's own page, in the chat it is for.
    c.send(watch({ watch: "w1", entry: "test.notes", scope: "session:a" }));
    await c.settled("w1", {
      title: "test.notes",
      summary: { title: "test.notes", status: { text: "2 notes", tone: "accent" } },
      sections: [
        {
          id: "notes",
          rows: [
            { kind: "text", id: "n0", text: "one" },
            { kind: "text", id: "n1", text: "two" },
          ],
        },
      ],
    });
  });

  it("draws the index again after an action, changed() for the chat, and a tool's changed(api)", async () => {
    const c = await connectChats();
    c.notes.set("test.notes|a", ["one"]);
    c.send(index("a"));
    c.send(index("b", "i2"));
    await c.settled("i1", indexPage(item("test.notes", "a", 1)));
    await c.settled("i2", indexPage());

    // An action on the view's page shows on the chat's pill too.
    c.send(watch({ watch: "w1", entry: "test.notes", scope: "session:a" }));
    await vi.waitFor(() => expect(c.replica("w1")).toMatchObject({ title: "test.notes" }));
    c.send({
      type: "act",
      watch: "w1",
      call: "c1",
      action: "add",
      values: [{ field: "note", value: "two" }],
    });
    expect(await c.frame("result")).toEqual({ type: "result", call: "c1", ok: true });
    await c.settled("i1", indexPage(item("test.notes", "a", 2)));

    // `changed` for one chat: a view that had nothing there now has an item; the other chat's
    // index is not loaded again.
    const loadsOfB = () => c.host.chatLoads.filter((line) => line.includes(" b ")).length;
    const before = loadsOfB();
    c.notes.set("test.tasks|a", ["three"]);
    c.view("test.tasks").changed({ target: { scope: "session", sessionId: "a" } });
    await c.settled("i1", indexPage(item("test.tasks", "a", 1), item("test.notes", "a", 2)));
    expect(loadsOfB()).toBe(before);

    // A tool's `api` names its chat through its conversation.
    c.notes.set("test.notes|b", ["four"]);
    c.view("test.notes").changed({ conversationId: 7, sessionId: "b" } as never);
    await c.settled("i2", indexPage(item("test.notes", "b", 1)));

    // Its load answers nothing again: the item goes.
    c.notes.delete("test.tasks|a");
    c.view("test.tasks").changed();
    await c.settled("i1", indexPage(item("test.notes", "a", 2)));
  });

  it("offers a chat view only while its extension is on and allows the chat's runtime", async () => {
    const c = await connectChats();
    for (const chat of ["a", "boxed"]) {
      c.notes.set(`test.tasks|${chat}`, ["one"]);
      c.notes.set(`test.notes|${chat}`, ["two"]);
    }
    c.send(index("a"));
    c.send(index("boxed", "i2"));
    const both = indexPage(item("test.tasks", "a", 1), item("test.notes", "a", 1));
    await c.settled("i1", both);
    // `tasks` allows only host sessions: a sandbox chat lists the views-only plugin's alone.
    await c.settled("i2", indexPage(item("test.notes", "boxed", 1)));
    c.send(watch({ watch: "w1", entry: "test.tasks", scope: "session:boxed" }));
    expect(await c.ended("w1")).toEqual({
      type: "ended",
      watch: "w1",
      reason: "off",
      message: "test-tasks does not run in sandbox sessions.",
    });

    // Switched off: gone from the index, and an open page of it ends in words.
    c.send(watch({ watch: "w2", entry: "test.tasks", scope: "session:a" }));
    await vi.waitFor(() => expect(c.replica("w2")).toMatchObject({ title: "test.tasks" }));
    c.host.switchedOff.add("test-tasks");
    viewSwitchesChanged();
    await c.settled("i1", indexPage(item("test.notes", "a", 1)));
    expect(await c.ended("w2")).toEqual({
      type: "ended",
      watch: "w2",
      reason: "off",
      message:
        "test-tasks is turned off on this server: `oppi extensions enable test-tasks` turns it on.",
    });

    // On again: back on the index.
    c.host.switchedOff.delete("test-tasks");
    viewSwitchesChanged();
    await c.settled("i1", both);
  });

  it("follows each chat view's own watch while the index is watched", async () => {
    const c = await connectChats();
    c.send(index("a"));
    await c.settled("i1", indexPage());
    // The index watches each of the chat's views at its first page, as the view's page would.
    await vi.waitFor(() =>
      expect([...c.host.chatWatches.keys()].sort()).toEqual([
        "test.notes|a|list",
        "test.tasks|a|list",
      ]),
    );
    c.notes.set("test.notes|a", ["one"]);
    c.host.chatWatches.get("test.notes|a|list")!();
    await c.settled("i1", indexPage(item("test.notes", "a", 1)));

    // Leaving the chat stops them.
    c.send({ type: "unwatch", watch: "i1" });
    await vi.waitFor(() => expect(c.host.chatWatches.size).toBe(0));
  });

  it("answers a Classic chat's index cleanly, with no views, and refuses its chat views in words", async () => {
    const c = await connectChats();
    // Even with state a view would show, a Classic chat has none of its chat views.
    c.notes.set("test.notes|classic", ["one"]);
    c.send(index("classic"));
    c.send(watch({ watch: "w1", entry: "test.notes", scope: "session:classic" }));
    await c.settled("i1", indexPage());
    expect(await c.ended("w1")).toEqual({
      type: "ended",
      watch: "w1",
      reason: "gone",
      message: "Chat views need a durable session.",
    });
    // A pull draws the same empty index; no view was loaded or watched for that chat.
    c.send({ type: "act", watch: "i1", call: "c1", action: "refresh" });
    expect(await c.frame("result")).toEqual({ type: "result", call: "c1", ok: true });
    expect(c.replica("i1")).toEqual(indexPage());
    expect(
      c.ws.sent.filter((m) => m.type === "failed" || (m.type === "ended" && m.watch === "i1")),
    ).toEqual([]);
    expect(c.host.chatLoads.filter((line) => line.includes(" classic"))).toEqual([]);
    expect([...c.host.chatWatches.keys()].filter((key) => key.includes("|classic|"))).toEqual([]);
  });
});

describe("owner plugins' views", () => {
  /**
   * The owner's plugin `my-board`: a sidebar view and a chat view over the words the test holds
   * (`globalThis.owner`), which both fail to load while `broken`. Its extension allows host chats.
   * `version` 2 retitles the board and adds a second sidebar view.
   */
  function ownerPlugin(version: 1 | 2): string {
    const board = version === 1 ? "Board" : "Board v2";
    return `
import { chat, defineExtension, definePlugin, defineView, sidebar } from "oppi/v1";
const owner = () => globalThis.owner;
const read = () => {
  if (owner().broken) throw new Error("the owner's store is down");
  return [...owner().words];
};
const text = (words) => words.map((word, i) => ({ kind: "text", id: "w" + i, text: word }));
const board = defineView({
  id: "my.board", title: ${JSON.stringify(board)}, icon: "list.bullet",
  placement: sidebar({ order: 5 }),
  load: read,
  page: (words) => ({ title: ${JSON.stringify(board)}, sections: [{ id: "main", rows: text(words) }] }),
});
const notes = defineView({
  id: "my.notes", title: "Notes", icon: "list.bullet",
  placement: sidebar({ order: 6 }),
  load: read,
  page: (words) => ({ title: "Notes", sections: [{ id: "main", rows: text(words) }] }),
});
const pill = defineView({
  id: "my.pill", title: "Pill", icon: "list.bullet",
  placement: chat({ order: 1 }),
  load: ({ target }) => (target.conversation ? read() : undefined),
  page: (words) => ({
    title: "Pill",
    summary: { title: "Pill", status: { text: words.length + " words", tone: "accent" } },
    sections: [{ id: "main", rows: text(words) }],
  }),
});
export default definePlugin({
  extension: defineExtension({ name: "my-board", runtimes: ["host"] }),
  views: [board, pill${version === 2 ? ", notes" : ""}],
});
`;
  }

  /** A server with one built-in view and the owner's `my-board`, whose words are `owner.words`. */
  async function ownerHost() {
    const owner = { words: ["one"], broken: false };
    (globalThis as { owner?: typeof owner }).owner = owner;
    const switchedOff = new Set<string>();
    const base = makeTempDir("oppi-owner-views-");
    const builtInDir = join(base, "built-in");
    const agentDir = join(base, "agent");
    write(
      join(builtInDir, "package.json"),
      JSON.stringify({ name: "test-built-ins", private: true, chord: { plugins: ["./first"] } }),
    );
    write(join(builtInDir, "first/package.json"), JSON.stringify({ name: "first" }));
    write(join(builtInDir, "first/server.ts"), viewPlugin("test.first", 10));
    const pluginDir = join(agentDir, "plugins/my-board");
    write(join(pluginDir, "package.json"), JSON.stringify({ name: "my-board" }));
    write(join(pluginDir, "server.ts"), ownerPlugin(1));
    const host = new PluginHost({
      builtInDir,
      agentDir,
      required: new Set(),
      enabled: (name) => !switchedOff.has(name),
      core: { first: [CodingTools], afterBuiltIns: [] },
    });
    hosts.push(host);
    expect((await host.load()).errors).toEqual([]);
    const conversation = { conversationId: 7 } as unknown as ViewConversation;
    serveViewSessions({
      find: (id) =>
        id === "a"
          ? { target: { scope: "session", sessionId: "a", conversation }, runtime: "host" }
          : undefined,
      of: async () => undefined,
    });
    const view = (id: string) =>
      host
        .views()
        .views()
        .find((hosted) => hosted.view.id === id)!.view;
    return { host, owner, switchedOff, view, pluginDir };
  }

  const boardPage = (title: string, ...words: string[]) => ({
    title,
    sections: [
      { id: "main", rows: words.map((word, i) => ({ kind: "text", id: `w${i}`, text: word })) },
    ],
  });
  const sidebarEntry = (id: string, title: string, order: number) => ({
    id,
    title,
    icon: "list.bullet",
    order,
    scopes: ["server"],
    at: "sidebar",
  });

  it("lists and serves an owner plugin's sidebar view, hides it with its switch, and follows a reload", async () => {
    const o = await ownerHost();
    const c = streamOf(o.host);
    announceViewListings(() => c.mux.featuresChanged());

    const info = await serverInfo(async () => o.host.views());
    expect(info.sidebar).toEqual([
      sidebarEntry("my.board", "Board", 5),
      { ...sidebarEntry("test.first", "Things", 10), scopes: ["server", "workspace"] },
    ]);
    expect(info.capabilities.screens).toEqual({
      v: 1,
      entries: [CHAT_INDEX_ID, "test.first", "my.board", "my.pill"],
    });
    c.send(watch({ entry: "my.board" }));
    await c.settled("w1", boardPage("Board", "one"));

    // Its extension off: neither listed nor served, and its open page ends in words.
    o.switchedOff.add("my-board");
    viewSwitchesChanged();
    const off = await serverInfo(async () => o.host.views());
    expect((off.sidebar as { id: string }[]).map((entry) => entry.id)).toEqual(["test.first"]);
    expect(await c.ended("w1")).toEqual({
      type: "ended",
      watch: "w1",
      reason: "off",
      message:
        "my-board is turned off on this server: `oppi extensions enable my-board` turns it on.",
    });
    o.switchedOff.clear();
    viewSwitchesChanged();

    // New code, no restart: a reload retitles the open page and lists the new view, and apps
    // hear that `/server/info` moved.
    c.send(watch({ watch: "w2", entry: "my.board" }));
    await c.settled("w2", boardPage("Board", "one"));
    let told = 0;
    announceViewListings(() => (told += 1));
    write(join(o.pluginDir, "server.ts"), ownerPlugin(2));
    expect((await o.host.reload()).errors).toEqual([]);
    await c.settled("w2", boardPage("Board v2", "one"));
    await vi.waitFor(() => expect(told).toBe(1));
    const reloaded = await serverInfo(async () => o.host.views());
    expect(reloaded.sidebar).toEqual([
      sidebarEntry("my.board", "Board v2", 5),
      sidebarEntry("my.notes", "Notes", 6),
      { ...sidebarEntry("test.first", "Things", 10), scopes: ["server", "workspace"] },
    ]);
  });

  it("puts an owner plugin's chat view in a durable chat's index, and shows its throw as a failed page with Retry", async () => {
    const o = await ownerHost();
    const c = streamOf(o.host);
    const index = (status: object) => ({
      title: "Chat",
      sections: [
        {
          id: "views",
          rows: [
            {
              kind: "item",
              id: "my.pill",
              title: "Pill",
              symbol: "list.bullet",
              status,
              link: "oppi://panel?session=a&id=my.pill",
            },
          ],
        },
      ],
    });
    c.send(watch({ watch: "i1", entry: CHAT_INDEX_ID, scope: "session:a" }));
    await c.settled("i1", index({ text: "1 words", tone: "accent" }));

    // Its store breaks: the pill says so, and each page fails in words, naming the plugin in the log.
    o.owner.broken = true;
    const lines = await logged(async () => {
      o.view("my.pill").changed();
      await c.settled(
        "i1",
        index({ text: "Couldn't load", symbol: "exclamationmark.triangle", tone: "danger" }),
      );
      c.send(watch({ watch: "w1", entry: "my.pill", scope: "session:a" }));
      c.send(watch({ watch: "w2", entry: "my.board" }));
      const failed = (title: string) => ({
        title: "",
        state: {
          kind: "failed",
          title: `Couldn't Load ${title}`,
          message: "the owner's store is down",
        },
        sections: [],
      });
      await c.settled("w1", failed("Pill"));
      await c.settled("w2", failed("Board"));
    });
    expect(lines).toContainEqual(
      expect.objectContaining({ event: "views.load_failed", plugin: "my-board", view: "my.board" }),
    );

    // Retry loads again.
    o.owner.broken = false;
    c.send({ type: "act", watch: "w2", call: "c1", action: "refresh" });
    expect(await c.frame("result")).toEqual({ type: "result", call: "c1", ok: true });
    await c.settled("w2", boardPage("Board", "one"));
  });
});
