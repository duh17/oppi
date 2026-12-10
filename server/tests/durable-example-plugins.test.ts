import {
  appendFileSync,
  chmodSync,
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { spawnSync } from "node:child_process";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import type { Message } from "@earendil-works/pi-ai";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
  type FauxResponseFactory,
} from "@earendil-works/pi-ai/providers/faux";
import type { ConversationId, Harness } from "@earendil-works/pi-durable";
import { SessionHost } from "../src/durable-harness.js";
import {
  ServerResourceService,
  type ServerExtensionSummary,
} from "../src/server-resource-service.js";
import { SessionManager } from "../src/sessions.js";
import { recordLiveSessionsForRestart } from "../src/session-restart-resume.js";
import { Storage } from "../src/storage.js";
import { iconAssetIdOf } from "../src/storage/icon-asset-store.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createServerResourceRoutes } from "../src/routes/server-resources.js";
import type { RouteContext } from "../src/routes/types.js";
import { announceViewListings, CHAT_INDEX_ID, serveViewSessions } from "../src/plugin-views.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import { SERVER_FEATURE_DEFAULTS } from "../src/server-features.js";
import type { ServerMessage, Session, Workspace } from "../src/types.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";
import { makeTempDir } from "./harness/temp-dir.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { screensClient, type FakeScreensSocket } from "./harness/screens-client.js";

// The first durable runtime in a worker imports every built-in plugin; boot that once here, on
// its own budget, instead of inside whichever test runs first.
beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);

// The example plugins Oppi ships off (server/plugins/example-*), driven as the owner would: their
// rows on the extension list turn them on, and a durable session's model calls their tools.

/** In install order (`plugins/package.json`). */
const EXAMPLE_TOOLS = [
  "example_bookmark_add",
  "example_bookmark_list",
  "example_board_add",
  "example_release_notes",
];

type Page = {
  title: string;
  sections: { id: string; layout?: string; rows: Record<string, unknown>[] }[];
};

/** A chat's index as the app holds it: each item as `title · status`, opening its view. */
function pills(page: unknown): string[] {
  return ((page as Page | undefined)?.sections[0]?.rows ?? []).map((row) => {
    const status = (row.status as { text: string } | undefined)?.text;
    return [row.title, status, row.link].filter(Boolean).join(" · ");
  });
}

/** The board's rows as `title: open|done`: an open one has a Done button. */
function boardRows(page: unknown): string[] {
  return ((page as Page | undefined)?.sections[0]?.rows ?? []).map(
    (row) => `${row.title as string}: ${row.action ? "open" : "done"}`,
  );
}

/** The shelf's tiles as `group: link title?`, in the order the page draws them. */
function shelfTiles(page: unknown): string[] {
  return ((page as Page | undefined)?.sections ?? [])
    .filter((section) => section.layout === "tiles")
    .flatMap((section) =>
      section.rows.map((tile) => [`${section.id}:`, tile.link, tile.title].join(" ")),
    );
}

/** The Rex panes drawer's rows as `title · status · link`, `-` for a row with no link. */
function paneRows(page: unknown): string[] {
  return ((page as Page | undefined)?.sections ?? []).flatMap((section) =>
    section.rows
      .filter((row) => row.kind === "item")
      .map(
        (row) =>
          (section.id === "ended" ? "Ended: " : "") +
          [row.title, (row.status as { text: string }).text, row.link ?? "-"].join(" · "),
      ),
  );
}

/** What each Rex panes row leads with: the mark file its image icon is, a symbol tile, or none. */
function paneIcons(page: unknown, marks: Record<string, string>): string[] {
  type Icon = { kind: string; assetId?: string; name?: string };
  return ((page as Page | undefined)?.sections[0]?.rows ?? []).map((row) => {
    const icon = row.icon as Icon | undefined;
    if (!icon) return `symbol ${row.symbol as string}`;
    return icon.kind === "image" ? (marks[icon.assetId!] ?? icon.assetId!) : `tile ${icon.name}`;
  });
}

/** Where the stand-in `rex` keeps a Rex session's events, one JSON line each. */
const rexEventsFile = (dir: string, session: string): string =>
  join(dir, `events-${session.replace(/[^a-z0-9-]/gi, "_")}.ndjson`);

/**
 * A stand-in `rex` in a folder of its own, put first on PATH: it records each argument list it
 * gets in `calls.jsonl` and keeps sessions, blocks and what was typed in `state.json`, answering
 * as Rex does (JSON with `--json`, exit 3 for a target it does not have). `events -s` streams the
 * lines the test appends to that session's events file, after one as it connects.
 */
function fakeRex(): {
  dir: string;
  calls(): string[][];
  sessions(): string[];
  blocks(session: string): string[];
  setClients(session: string, clients: object[]): void;
  addExtraBlock(session: string, block: string): void;
  end(block: string, exitCode: number): void;
  moveTo(block: string, session: string): void;
  report(block: string, record: object): void;
} {
  const dir = makeTempDir("oppi-fake-rex-");
  const script = `#!${process.execPath}
const fs = require("node:fs");
const path = require("node:path");
const dir = path.dirname(process.argv[1]);
const file = path.join(dir, "state.json");
const argv = process.argv.slice(2);
fs.appendFileSync(path.join(dir, "calls.jsonl"), JSON.stringify(argv) + "\\n");
const state = fs.existsSync(file)
  ? JSON.parse(fs.readFileSync(file, "utf8"))
  : { next: 1, sessions: {}, labels: {}, clients: {}, programs: {}, screens: {} };
const args = [...argv];
while (args[0] && (args[0].startsWith("--autostart") || args[0] === "--timeout"))
  args.splice(0, args[0] === "--timeout" ? 2 : 1);
const dash = args.indexOf("--");
const words = dash < 0 ? args : args.slice(0, dash);
const rest = dash < 0 ? [] : args.slice(dash + 1);
const flag = (name) => (words.includes(name) ? words[words.indexOf(name) + 1] : undefined);
const missing = (kind, id) => {
  process.stderr.write("Error: " + kind + ' target "' + id + '" not found\\n');
  process.exit(3);
};
const live = (block) => Object.values(state.sessions).some((blocks) => blocks.includes(block));
const open = (session) => {
  const block = "block:fake-" + state.next++;
  state.sessions[session].push(block);
  state.programs[block] = rest[0] ? path.basename(rest[0]) : "zsh";
  state.screens[block] = ["$ " + rest.join(" ")];
  return block;
};
const emit = (sess, type, payload) => {
  const events = path.join(dir, "events-" + sess.replace(/[^a-z0-9-]/gi, "_") + ".ndjson");
  fs.appendFileSync(events, JSON.stringify({ type: "session_event", payload: { session_id: sess, event: { type, payload } } }) + "\\n");
};
const saveState = () => {
  const tmp = file + "." + process.pid + ".tmp";
  fs.writeFileSync(tmp, JSON.stringify(state));
  fs.renameSync(tmp, file);
};
const print = (value) => process.stdout.write(JSON.stringify(value) + "\\n");
let save = false;
const block = flag("-b");
const session = flag("-s");
const verb = words[0] === "window" || words[0] === "block" || words[0] === "session" ? words[0] + " " + words[1] : words[0];
if (verb === "events") {
  if (!state.sessions[session]) missing("session", session);
  print({ type: "session_event", payload: { session_id: session, event: { type: "client_connected", payload: {} } } });
  const events = path.join(dir, "events-" + session.replace(/[^a-z0-9-]/gi, "_") + ".ndjson");
  // Only events from now on, as Rex streams them.
  let sent = fs.existsSync(events) ? fs.readFileSync(events, "utf8").length : 0;
  setInterval(() => {
    const text = fs.existsSync(events) ? fs.readFileSync(events, "utf8") : "";
    process.stdout.write(text.slice(sent));
    sent = text.length;
  }, 20);
} else if (verb === "new") {
  save = true;
  const created = "session:fake-" + state.next++;
  state.sessions[created] = [];
  state.labels = state.labels || {};
  state.labels[created] = words[1] || "oppi-chat";
  state.clients = state.clients || {};
  state.clients[created] = [];
  print({ session_id: created, initial_windows: [{ block_ids: [open(created)] }] });
} else if (verb === "session inspect") {
  const target = words[2];
  if (!state.sessions[target]) missing("session", target);
  const blocks = state.sessions[target];
  // Real Rex 1.0.2 omits "windows" completely when a session has no windows left.
  const payload = {
    revision: 1,
    session_id: target,
    label: (state.labels || {})[target] || "",
    clients: (state.clients || {})[target] || [],
  };
  if (blocks.length > 0) {
    payload.active_window_id = "window:" + blocks[0];
    payload.windows = blocks.map((id) => ({
      window_id: "window:" + id,
      label: "Window",
      focused_block_id: id,
      layers: [{ layer_id: "layer:" + id, kind: "tiled", bounds: [0, 0, 1, 1], blocks: [{ block_id: id }] }],
    }));
  }
  print(payload);
} else if (verb === "kill") {
  const target = words[1];
  if (!state.sessions[target]) missing("session", target);
  save = true;
  delete state.sessions[target];
} else if (verb === "block ls" && words.includes("-A")) {
  process.stdout.write(Object.values(state.sessions).flat().map((id) => id + "\\n").join(""));
} else if (verb === "block inspect") {
  const owner = Object.keys(state.sessions).find((id) => state.sessions[id].includes(words[2]));
  if (!owner) missing("block", words[2]);
  print({ session_id: owner, block: { block_id: words[2] } });
} else if (verb === "block close") {
  const owner = Object.keys(state.sessions).find((id) => state.sessions[id].includes(words[2]));
  if (!owner) missing("block", words[2]);
  save = true;
  state.sessions[owner] = state.sessions[owner].filter((id) => id !== words[2]);
  saveState();
  save = false;
  emit(owner, "block_closed", { block_id: words[2] });
} else if (verb === "run") {
  if (!state.sessions[session]) missing("session", session);
  save = true;
  print({ block_ids: [open(session)] });
} else {
  if (!live(block)) missing("block", block);
  save = verb === "send" || verb === "send-key";
  if (verb === "block call" && words.at(-1) === "program_status")
    print({ records: (state.status ?? {})[block] ?? [] });
  else if (verb === "block call")
    print({ last_exit: null, child: { name: "login" }, foreground: { name: state.programs[block] } });
  else if (verb === "send") state.screens[block].push(rest.join(" "));
  else if (verb === "send-key") state.screens[block].push("<" + words.at(-1) + ">");
  else if (verb === "capture") process.stdout.write(state.screens[block].join("\\n") + "\\n");
}
// Only a call that changes Rex writes: reads run alongside the tools' calls.
if (save) saveState();
`;
  writeFileSync(join(dir, "rex"), script);
  chmodSync(join(dir, "rex"), 0o755);
  const stateFile = join(dir, "state.json");
  const readState = (): {
    sessions: Record<string, string[]>;
    clients?: Record<string, object[]>;
    status?: Record<string, object[]>;
  } => JSON.parse(readFileSync(stateFile, "utf8"));
  const writeState = (state: object): void => {
    const tmp = `${stateFile}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(state));
    renameSync(tmp, stateFile);
  };
  return {
    dir,
    calls: () =>
      readFileSync(join(dir, "calls.jsonl"), "utf8")
        .trim()
        .split("\n")
        .map((line) => JSON.parse(line) as string[]),
    sessions: () => Object.keys(readState().sessions),
    blocks: (session) => readState().sessions[session] ?? [],
    setClients(session, clients) {
      const state = readState();
      state.clients = { ...state.clients, [session]: clients };
      writeState(state);
    },
    addExtraBlock(session, block) {
      const state = readState();
      state.sessions[session] = [...(state.sessions[session] ?? []), block];
      writeState(state);
    },
    /** The pane's program exits with `exitCode`: Rex closes its block. */
    end(block, exitCode) {
      const held = take(block);
      emit(held, "block_event", {
        block_id: block,
        name: "child_exited",
        payload: { exit_code: exitCode },
      });
      emit(held, "block_closed", { block_id: block });
    },
    /**
     * The person moves the pane's tab to another Rex session; the block keeps its id, and its old
     * session reports it closed, as Rex does.
     */
    moveTo(block, session) {
      const held = take(block);
      const state = readState();
      state.sessions[session] = [...(state.sessions[session] ?? []), block];
      writeState(state);
      emit(held, "block_closed", { block_id: block });
    },
    /** The pane's program reports an OSC 7501 program status record. */
    report(block, record) {
      const state = readState();
      state.status = { ...state.status, [block]: [record] };
      writeState(state);
      const held = Object.keys(state.sessions).find((id) => state.sessions[id]!.includes(block))!;
      emit(held, "block_event", {
        block_id: block,
        name: "program_status_changed",
        payload: { id: "", record, reason: "report" },
      });
    },
  };

  /** Removes `block` from its session; returns that session. */
  function take(block: string): string {
    const state = readState();
    const held = Object.keys(state.sessions).find((id) => state.sessions[id]!.includes(block))!;
    state.sessions[held] = state.sessions[held]!.filter((candidate) => candidate !== block);
    writeState(state);
    return held;
  }

  function emit(session: string, type: string, payload: object): void {
    const line = {
      type: "session_event",
      payload: { session_id: session, event: { type, payload } },
    };
    appendFileSync(rexEventsFile(dir, session), `${JSON.stringify(line)}\n`);
  }
}

/** `harness`, whose conversations take 20 ms to open, as on a slow disk. */
function slowToOpenConversations(harness: Harness): Harness {
  return new Proxy(harness, {
    get(target, name) {
      const value: unknown = Reflect.get(target, name, target);
      if (name === "conversation")
        return async (...args: Parameters<Harness["conversation"]>) => {
          await new Promise((resolve) => setTimeout(resolve, 20));
          return target.conversation(...args);
        };
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
}

const managers: SessionManager[] = [];
const sockets: FakeScreensSocket[] = [];
const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
beforeEach(() => {
  // No owner plugins: only Oppi's built-ins load.
  process.env.PI_CODING_AGENT_DIR = makeTempDir("oppi-example-plugins-agent-");
});
afterEach(async () => {
  for (const ws of sockets.splice(0)) ws.terminate();
  serveViewSessions(undefined);
  announceViewListings(undefined);
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
});

function textOf(message: Message | undefined): string {
  if (!message) return "";
  if (typeof message.content === "string") return message.content;
  return message.content.flatMap((part) => (part.type === "text" ? [part.text] : [])).join("");
}

/** The model calls the tool a prompt names as JSON (`{ tool, args }`); its result ends the turn. */
const callsPromptedTool: FauxResponseFactory = (transcript) => {
  const last = transcript.messages.findLast((message) => message.role !== "system")!;
  if (last.role === "toolResult") return fauxAssistantMessage("DONE");
  const text = textOf(last);
  if (!text.startsWith("{")) return fauxAssistantMessage("NOTED");
  const { tool, args } = JSON.parse(text) as { tool: string; args: object };
  return fauxAssistantMessage([fauxToolCall(tool, args)], { stopReason: "toolUse" });
};

async function fixture() {
  const dir = makeTempDir("oppi-example-plugins-test-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider();
  faux.setResponses(Array.from({ length: 40 }, () => callsPromptedTool));
  models.registerNativeProvider(faux.provider);
  await models.setRuntimeApiKey("faux", "test-only-faux-credential");
  await models.refresh({ allowNetwork: false });
  vi.spyOn(ModelRuntime, "create").mockResolvedValue(models);
  vi.spyOn(SettingsManager, "create").mockImplementation(() =>
    SettingsManager.inMemory({
      defaultProvider: "faux",
      defaultModel: "faux-1",
      defaultThinkingLevel: "off",
      compaction: { enabled: false },
    }),
  );
  const opening = vi.spyOn(SessionHost.prototype, "open");
  let storage = new Storage(dir);
  storage.mutateConfig(() => ({ experimental: { serverDurable: true } }));
  const workspace = storage.createWorkspace({ name: "Examples", hostMount: dir });

  let manager!: SessionManager;
  let screens!: ScreensStreamMux;
  let route!: (
    method: string,
    path: string,
    body?: unknown,
  ) => Promise<{ status: number; body: Record<string, unknown> }>;
  /** A SessionManager over the data dir, as a server (re)start makes one. */
  const start = async (): Promise<void> => {
    manager = new SessionManager(storage);
    managers.push(manager);
    await manager.resumeDurableSessions();
    // `WS /screens/stream` as the server wires it: chats are this manager's sessions, and a
    // switched extension ends the watches of views it no longer offers.
    serveViewSessions(manager.viewSessions());
    const views = manager;
    screens = new ScreensStreamMux({
      views: () => views.pluginViews(),
      features: () => SERVER_FEATURE_DEFAULTS,
      workspaceExists: () => true,
    });
    const mux = screens;
    announceViewListings(() => mux.featuresChanged());
    const serverResources = new ServerResourceService({
      dataDir: dir,
      agentDir: process.env.PI_CODING_AGENT_DIR!,
      plugins: manager,
    });
    const routes = createServerResourceRoutes(
      {
        sessions: manager,
        serverResources,
        refreshModelCatalog: async () => undefined,
      } as unknown as RouteContext,
      createRouteHelpers(),
    );
    route = async (method, path, body) => {
      const res = makeResponse();
      const req = makeRequest(body);
      if (body !== undefined) req.headers = { "content-type": "application/json" };
      const url = new URL(`http://localhost${path}`);
      expect(await routes({ method, path: url.pathname, url, req, res })).toBe(true);
      return { status: res.statusCode, body: JSON.parse(res.body) as Record<string, unknown> };
    };
  };
  await start();

  const f = {
    dir,
    workspace,
    get storage(): Storage {
      return storage;
    },
    get manager(): SessionManager {
      return manager;
    },
    /** Stop the server and start a new one over the same data dir. */
    async restart(): Promise<void> {
      await manager.close();
      managers.splice(managers.indexOf(manager), 1);
      storage = new Storage(dir);
      await start();
    },
    /** An app connected to `WS /screens/stream` on the server running now. */
    screens() {
      const client = screensClient(screens);
      sockets.push(client.ws);
      return client;
    },
    /** A Classic session in the workspace, stored and never started. */
    classic(name: string): Session {
      const session = storage.createSession(name, "faux/faux-1");
      session.workspaceId = workspace.id;
      storage.saveSession(session);
      return session;
    },
    /** A durable session in `ws`, started. */
    async session(name: string, ws: Workspace = workspace): Promise<Session> {
      const session = storage.createSession(name, "faux/faux-1");
      session.serverDurable = { storeId: session.id };
      session.workspaceId = ws.id;
      storage.saveSession(session);
      await manager.startSession(session.id, ws);
      return session;
    },
    /** The SessionHost of `session`'s store, as last opened. */
    host(session: Session): SessionHost {
      const index = opening.mock.contexts.findLastIndex((host) => host.storeId === session.id);
      return opening.mock.contexts[index]!;
    },
    /** The Harness of `session`'s store, as last opened. */
    async harness(session: Session): Promise<Harness> {
      const index = opening.mock.contexts.findLastIndex((host) => host.storeId === session.id);
      return (await opening.mock.results[index]!.value).harness;
    },
    conversation(session: Session): ConversationId {
      return storage.getSession(session.id)!.serverDurable!.conversationId as ConversationId;
    },
    /** The example tools `session`'s agent offers now. */
    async offered(session: Session): Promise<string[]> {
      const conversation = await (
        await f.harness(session)
      ).conversation(f.conversation(session), context);
      return (await conversation!.agent(context)).tools
        .map((tool) => tool.name)
        .filter((name) => EXAMPLE_TOOLS.includes(name));
    },
    async reattach(session: Session): Promise<void> {
      await manager.stopSession(session.id);
      await manager.startSession(session.id, workspace);
    },
    /** One turn whose model calls `tool` with `args`; resolves to that call's result. */
    async call(session: Session, tool: string, args: object = {}) {
      const ended = new Promise<void>((resolve) => {
        const unsubscribe = manager.subscribe(session.id, (message: ServerMessage) => {
          if (message.type !== "agent_end") return;
          unsubscribe();
          resolve();
        });
      });
      await manager.sendPrompt(session.id, JSON.stringify({ tool, args }));
      await ended;
      const page = await (await (
        await f.harness(session)
      ).conversation(f.conversation(session), context))!.entries({}, 200, undefined, context);
      const result = page.items
        .map((entry) => entry.model?.[0])
        .find((message) => message?.role === "toolResult");
      expect(result).toMatchObject({ toolName: tool });
      return { isError: result!.role === "toolResult" && result!.isError, text: textOf(result) };
    },
    async rows(): Promise<ServerExtensionSummary[]> {
      const listed = await route("GET", "/server/resources/extensions?plugins=true");
      expect(listed.status).toBe(200);
      return listed.body.extensions as ServerExtensionSummary[];
    },
    /** Switch a row as the Extensions page and `oppi extensions enable|disable` do. */
    async switchRow(name: string, enabled: boolean) {
      const row = (await f.rows()).find((candidate) => candidate.name === name)!;
      return route("PUT", `/server/resources/extensions/${row.id}/enabled`, { enabled });
    },
  };
  return f;
}

describe("example plugins", () => {
  it("ship off, and their rows turn them on and off again for sessions", async () => {
    const f = await fixture();
    const examples = (await f.rows()).filter((row) => row.name.startsWith("oppi-example-"));
    expect(examples).toEqual([
      expect.objectContaining({ name: "oppi-example-board", source: "built-in", state: "off" }),
      expect.objectContaining({ name: "oppi-example-bookmarks", source: "built-in", state: "off" }),
      expect.objectContaining({
        name: "oppi-example-datasource",
        source: "built-in",
        state: "off",
      }),
      expect.objectContaining({
        name: "oppi-example-release-notes",
        source: "built-in",
        state: "off",
      }),
      expect.objectContaining({ name: "oppi-example-shelf", source: "built-in", state: "off" }),
    ]);
    expect(examples.map((row) => row.plugin)).toEqual([
      expect.objectContaining({ required: false, enabled: false }),
      expect.objectContaining({ required: false, enabled: false }),
      expect.objectContaining({ required: false, enabled: false }),
      expect.objectContaining({ required: false, enabled: false }),
      expect.objectContaining({ required: false, enabled: false }),
    ]);
    const session = await f.session("Examples off");
    expect(await f.offered(session)).toEqual([]);

    for (const name of [
      "oppi-example-board",
      "oppi-example-bookmarks",
      "oppi-example-release-notes",
    ])
      expect(await f.switchRow(name, true)).toMatchObject({
        status: 200,
        body: { name, state: "on" },
      });
    // Kept apart from `disabled`, which a default-on plugin uses.
    expect(f.storage.getConfig().experimental?.durableExtensions).toEqual({
      enabled: ["example-board", "example-bookmarks", "example-release-notes"],
    });
    await f.reattach(session);
    expect(await f.offered(session)).toEqual(EXAMPLE_TOOLS);

    expect(await f.switchRow("oppi-example-bookmarks", false)).toMatchObject({
      status: 200,
      body: { state: "off" },
    });
    expect(f.storage.getConfig().experimental?.durableExtensions).toEqual({
      enabled: ["example-board", "example-release-notes"],
    });
    await f.reattach(session);
    expect(await f.offered(session)).toEqual(["example_board_add", "example_release_notes"]);
    // A stray `disabled` entry does not turn a default-off example on.
    f.storage.mutateConfig(() => ({
      experimental: { serverDurable: true, durableExtensions: { disabled: ["example-board"] } },
    }));
    await f.reattach(session);
    expect(await f.offered(session)).toEqual([]);
  }, 30_000);

  it("bookmarks: saved links survive a server restart and belong to their chat", async () => {
    const f = await fixture();
    await f.manager.setPluginEnabled("example-bookmarks", true);
    const chat = await f.session("Bookmarks");
    expect(await f.call(chat, "example_bookmark_list")).toEqual({
      isError: false,
      text: "No bookmarks yet.",
    });
    expect(
      await f.call(chat, "example_bookmark_add", { url: "https://example.com", title: "Example" }),
    ).toEqual({ isError: false, text: "Saved https://example.com. 1 bookmark(s) in total." });
    expect(await f.call(chat, "example_bookmark_add", { url: "https://oppi.dev" })).toEqual({
      isError: false,
      text: "Saved https://oppi.dev. 2 bookmark(s) in total.",
    });

    await f.restart();
    await f.manager.startSession(chat.id, f.workspace);
    expect(await f.call(chat, "example_bookmark_list")).toEqual({
      isError: false,
      text: "1. Example <https://example.com>\n2. https://oppi.dev <https://oppi.dev>",
    });
    const other = await f.session("Another chat");
    expect(await f.call(other, "example_bookmark_list")).toEqual({
      isError: false,
      text: "No bookmarks yet.",
    });
  });

  it("board: a chat view per chat, a tool's change and a tap's commit draw its pill, and a restart draws it from the saved board", async () => {
    const f = await fixture();
    await f.manager.setPluginEnabled("example-board", true);
    const chat = await f.session("Board");
    const other = await f.session("Another board");
    const app = f.screens();
    const index = (id: string, session: Session) =>
      app.send({
        type: "watch",
        watch: id,
        entry: CHAT_INDEX_ID,
        scope: `session:${session.id}`,
        page: "list",
        v: 1,
      });
    index("i1", chat);
    index("i2", other);
    // No items, no board: neither chat has a pill.
    await app.until(() => expect(app.replica("i1")).toMatchObject({ title: "Chat" }));
    await app.until(() => expect(app.replica("i2")).toMatchObject({ title: "Chat" }));
    expect(pills(app.replica("i1"))).toEqual([]);

    expect(await f.call(chat, "example_board_add", { title: "Write the notes" })).toEqual({
      isError: false,
      text: 'Added "Write the notes". 1 item(s) on the board.',
    });
    await f.call(chat, "example_board_add", { title: "Ship it" });
    await f.call(other, "example_board_add", { title: "Other chat item" });
    // The tool's `board.changed(api)` draws its own chat's pill, opening the board there.
    const pill = (session: Session, open: number) =>
      `Board · ${open} open · oppi://panel?session=${session.id}&id=example-board`;
    await app.until(() => expect(pills(app.replica("i1"))).toEqual([pill(chat, 2)]));
    await app.until(() => expect(pills(app.replica("i2"))).toEqual([pill(other, 1)]));

    app.send({
      type: "watch",
      watch: "w1",
      entry: "example-board",
      scope: `session:${chat.id}`,
      page: "list",
      v: 1,
    });
    await app.until(() =>
      expect(boardRows(app.replica("w1"))).toEqual(["Write the notes: open", "Ship it: open"]),
    );
    // Done on the first item: committed to the chat's conversation, then the board and its pill
    // are drawn again. The other chat's board is its own.
    app.send({ type: "act", watch: "w1", call: "c1", action: "done", row: "item-1" });
    expect(await app.frame("result")).toEqual({ type: "result", call: "c1", ok: true });
    await app.until(() =>
      expect(boardRows(app.replica("w1"))).toEqual(["Write the notes: done", "Ship it: open"]),
    );
    await app.until(() => expect(pills(app.replica("i1"))).toEqual([pill(chat, 1)]));
    expect(pills(app.replica("i2"))).toEqual([pill(other, 1)]);

    // Chat views need a durable session: a Classic chat's index answers, with no pill.
    const classic = f.classic("Classic");
    index("i3", classic);
    await app.until(() => expect(app.replica("i3")).toMatchObject({ title: "Chat" }));
    expect(pills(app.replica("i3"))).toEqual([]);

    // After a restart, with the chat stopped, both are drawn from the saved board.
    await f.manager.stopSession(chat.id);
    await f.restart();
    const after = f.screens();
    after.send({
      type: "watch",
      watch: "w1",
      entry: "example-board",
      scope: `session:${chat.id}`,
      page: "list",
      v: 1,
    });
    after.send({
      type: "watch",
      watch: "i1",
      entry: CHAT_INDEX_ID,
      scope: `session:${chat.id}`,
      page: "list",
      v: 1,
    });
    await after.until(() =>
      expect(boardRows(after.replica("w1"))).toEqual(["Write the notes: done", "Ship it: open"]),
    );
    await after.until(() => expect(pills(after.replica("i1"))).toEqual([pill(chat, 1)]));

    // Done on the stopped chat's board. Nothing else holds its store, which closes once idle, so
    // the commit must hold it throughout: a conversation that takes a moment to open (here 20 ms)
    // would otherwise find the store closed under it.
    const use = SessionHost.prototype.use;
    vi.spyOn(SessionHost.prototype, "use").mockImplementation(function (this: SessionHost, fn) {
      return use.call(this, (harness, host) => fn(slowToOpenConversations(harness), host));
    });
    const seen = after.ws.sent.length;
    after.send({ type: "act", watch: "w1", call: "c2", action: "done", row: "item-2" });
    expect(await after.frame("result", seen)).toEqual({ type: "result", call: "c2", ok: true });
    await after.until(() =>
      expect(boardRows(after.replica("w1"))).toEqual(["Write the notes: done", "Ship it: done"]),
    );
    await after.until(() => expect(pills(after.replica("i1"))).toEqual([pill(chat, 0)]));
  });

  it("shelf: a chat view of the chat's files and subagents, drawn again after its tools, following its switch", async () => {
    const f = await fixture();
    await f.manager.setPluginEnabled("example-shelf", true);
    const chat = await f.session("Shelf");
    await f.call(chat, "write", { path: "notes/plan.md", content: "# Plan" });
    const app = f.screens();
    const watch = (id: string, entry: string, session: Session) =>
      app.send({
        type: "watch",
        watch: id,
        entry,
        scope: `session:${session.id}`,
        page: "list",
        v: 1,
      });
    watch("i1", CHAT_INDEX_ID, chat);
    watch("w1", "example-shelf", chat);
    const pill = (places: string) =>
      `Shelf · ${places} · oppi://panel?session=${chat.id}&id=example-shelf`;
    await app.until(() => expect(pills(app.replica("i1"))).toEqual([pill("1 place")]));
    await app.until(() =>
      expect(shelfTiles(app.replica("w1"))).toEqual([
        `files: oppi://file?session=${chat.id}&path=notes/plan.md plan.md`,
      ]),
    );

    // A subagent, then a PDF: after that round of tools its hook says the shelf changed, and the
    // open shelf and the pill follow, the PDF first, the subagent in its own group.
    const child = f.storage.createSession("Review the plan", "faux/faux-1");
    child.workspaceId = f.workspace.id;
    child.launch = { source: "agent", parentSessionId: chat.id };
    f.storage.saveSession(child);
    await f.call(chat, "write", { path: join(f.dir, "out", "report.pdf"), content: "%PDF-1.4" });
    await app.until(() =>
      expect(shelfTiles(app.replica("w1"))).toEqual([
        `files: oppi://file?session=${chat.id}&path=out/report.pdf report.pdf`,
        `files: oppi://file?session=${chat.id}&path=notes/plan.md plan.md`,
        `subagents: oppi://session/${child.id} Review the plan`,
      ]),
    );
    await app.until(() => expect(pills(app.replica("i1"))).toEqual([pill("3 places")]));

    // Switched off: no pill, and the open shelf ends in words.
    expect(await f.switchRow("oppi-example-shelf", false)).toMatchObject({ status: 200 });
    await app.until(() => expect(pills(app.replica("i1"))).toEqual([]));
    expect(await app.ended("w1")).toMatchObject({
      reason: "off",
      message: expect.stringContaining("example-shelf"),
    });
  });

  it("rex-panes: starts and drives panes with the agent's words as arguments, lists each chat's own, and its pill and rows follow Rex's events", async () => {
    const rex = fakeRex();
    const path = process.env.PATH;
    process.env.PATH = `${rex.dir}${delimiter}${path}`;
    try {
      const f = await fixture();
      await f.manager.setPluginEnabled("rex-panes", true);
      const chat = await f.session("Rex panes");
      const other = await f.session("Another chat");

      // Each word reaches Rex as one argument, after `--`: nothing reads `$(…)` or `;`.
      const tricky = ["claude", "--append-system-prompt", "$(touch pwned); echo hi"];
      const first = await f.call(chat, "rex_start", { command: tricky, name: "Reviewer" });
      expect(first.isError).toBe(false);
      const claudeSessionMatch = /Added --session-id ([0-9a-f-]+)\./i.exec(first.text);
      expect(claudeSessionMatch).not.toBeNull();
      const claudeSessionId = claudeSessionMatch![1]!;
      expect(first.text).toBe(
        [
          'Started "Reviewer" as pane-1.',
          "Rex session_id: session:fake-1",
          "Rex block_id: block:fake-2",
          "Open it: oppi://terminal/rex?session=session:fake-1&block=block:fake-2",
          "Provider: Anthropic.",
          `Added --session-id ${claudeSessionId}.`,
        ].join("\n"),
      );
      // The chat's second pane is a tab in its Rex session, named after its program.
      expect((await f.call(chat, "rex_start", { command: ["bash"] })).text).toContain(
        'Started "bash" as pane-2.',
      );
      expect(await f.call(chat, "rex_send", { pane: "pane-1", text: "-h; echo $HOME" })).toEqual({
        isError: false,
        text: "Sent to pane-1 and pressed Return.",
      });
      expect(await f.call(chat, "rex_read", { pane: "pane-1" })).toEqual({
        isError: false,
        text: `pane-1 (Reviewer), its last 60 lines at most:\n$ ${[...tricky, "--session-id", claudeSessionId].join(" ")}\n-h; echo $HOME\n<enter>`,
      });
      // The tools' calls, after the global options; the view's reads of Rex run alongside them.
      const calls = rex
        .calls()
        .map((args) => args.slice(3))
        .filter((args) => args[0] !== "events" && args[0] !== "block");
      expect(calls).toEqual([
        [
          "new",
          // Named after the chat where the server names sessions.
          expect.stringMatching(/^oppi-/),
          "--window=Reviewer",
          "-c",
          f.dir,
          "--json",
          "--",
          ...tricky,
          "--session-id",
          claudeSessionId,
        ],
        [
          "run",
          "-s",
          "session:fake-1",
          "--label",
          "bash",
          "--focus=false",
          "-c",
          f.dir,
          "--json",
          "--",
          "bash",
        ],
        ["send", "-b", "block:fake-2", "--", "-h; echo $HOME"],
        ["send-key", "-b", "block:fake-2", "enter"],
        ["capture", "-b", "block:fake-2", "--trim"],
      ]);

      // Another chat has panes of its own: none.
      expect(await f.call(other, "rex_read", { pane: "pane-1" })).toEqual({
        isError: true,
        text: expect.stringContaining("This chat has started no Rex panes."),
      });
      expect(await f.call(chat, "rex_send", { pane: "pane-9", text: "hi" })).toEqual({
        isError: true,
        text: expect.stringContaining(
          'This chat has no pane "pane-9". Its panes: pane-1 (Reviewer), pane-2 (bash).',
        ),
      });

      const app = f.screens();
      const watch = (id: string, entry: string, session: Session) =>
        app.send({
          type: "watch",
          watch: id,
          entry,
          scope: `session:${session.id}`,
          page: "list",
          v: 1,
        });
      const pill = (open: string) =>
        `Rex Panes · ${open} · oppi://panel?session=${chat.id}&id=rex-panes`;
      const link = (block: string, session = "session:fake-1") =>
        `oppi://terminal/rex?session=${session}&block=${block}`;
      watch("i1", CHAT_INDEX_ID, chat);
      watch("i2", CHAT_INDEX_ID, other);
      watch("w1", "rex-panes", chat);
      await app.until(() => expect(pills(app.replica("i1"))).toEqual([pill("2 open")]));
      await app.until(() => expect(app.replica("i2")).toMatchObject({ title: "Chat" }));
      expect(pills(app.replica("i2"))).toEqual([]);
      // Newest first, each opening its pane, with what it runs now.
      await app.until(() =>
        expect(paneRows(app.replica("w1"))).toEqual([
          `bash · Running · bash · ${link("block:fake-3")}`,
          `Reviewer · Running · claude · ${link("block:fake-2")}`,
        ]),
      );
      // Claude Code's row leads with its mark, which the server serves from its icon store; the
      // shell's with a terminal tile.
      const claude = readFileSync(
        new URL("../plugins/rex-panes/marks/harness/claude-code.png", import.meta.url),
      );
      const marks = { [iconAssetIdOf(claude)]: "claude-code.png" };
      expect(paneIcons(app.replica("w1"), marks)).toEqual(["tile terminal", "claude-code.png"]);
      expect(f.storage.getIconAssetStore().read(iconAssetIdOf(claude)).bytes).toEqual(claude);

      // The programs report their status: the pill and the drawer follow Rex's events, with no
      // tool call between.
      rex.report("block:fake-2", { state: "blocked", kind: "permission" });
      rex.report("block:fake-3", { state: "working" });
      await app.until(() =>
        expect(pills(app.replica("i1"))).toEqual([pill("1 needs you · 1 working")]),
      );
      await app.until(() =>
        expect(paneRows(app.replica("w1"))).toEqual([
          `bash · Working · ${link("block:fake-3")}`,
          `Reviewer · Needs you · permission · ${link("block:fake-2")}`,
        ]),
      );

      // The person moves Reviewer's tab to another Rex session, and bash exits 0, so Rex closes
      // its pane. Reviewer still needs the person, found by its block id, and opens where it is
      // now; bash has ended with its exit code and nothing to open, not an error, under Ended.
      rex.moveTo("block:fake-2", "session:elsewhere");
      rex.end("block:fake-3", 0);
      await app.until(() => expect(pills(app.replica("i1"))).toEqual([pill("1 needs you")]));
      await app.until(() =>
        expect(paneRows(app.replica("w1"))).toEqual([
          `Reviewer · Needs you · permission · ${link("block:fake-2", "session:elsewhere")}`,
          "Ended: bash · Ended · exit 0 · -",
        ]),
      );
      expect(await f.call(chat, "rex_read", { pane: "pane-2" })).toEqual({
        isError: false,
        text: "pane-2 has ended: Rex no longer has its pane.",
      });

      // The last open pane exits 3 in its new session: the pill goes, and the open drawer still
      // lists both under Ended, the last to end first, with their exit codes.
      rex.end("block:fake-2", 3);
      await app.until(() => expect(pills(app.replica("i1"))).toEqual([]));
      await app.until(() =>
        expect(paneRows(app.replica("w1"))).toEqual([
          "Ended: Reviewer · Ended · exit 3 · -",
          "Ended: bash · Ended · exit 0 · -",
        ]),
      );

      // After a restart, the drawer lists the same panes from the chat's document.
      await f.manager.stopSession(chat.id);
      await f.restart();
      const after = f.screens();
      after.send({
        type: "watch",
        watch: "w1",
        entry: "rex-panes",
        scope: `session:${chat.id}`,
        page: "list",
        v: 1,
      });
      await after.until(() =>
        expect(paneRows(after.replica("w1"))).toEqual([
          "Ended: Reviewer · Ended · -",
          "Ended: bash · Ended · -",
        ]),
      );

      // Clear Ended takes both off the chat's list; the next pane still gets a new id.
      const seen = after.ws.sent.length;
      after.send({
        type: "act",
        watch: "w1",
        call: "c1",
        action: "clear-ended",
        row: "clear-ended",
      });
      expect(await after.frame("result", seen)).toEqual({ type: "result", call: "c1", ok: true });
      await f.manager.startSession(chat.id, f.workspace);
      expect((await f.call(chat, "rex_start", { command: ["bash"] })).text).toContain(
        'Started "bash" as pane-3.',
      );
    } finally {
      // The plugin's shared monitor: end its `rex events` children with the test.
      (globalThis as { [key: symbol]: { stop(): void } | undefined })[
        Symbol.for("oppi.rex-panes.monitor")
      ]?.stop();
      process.env.PATH = path;
    }
  });

  it("rex-panes agy subagent: brief launch, waking report task, transcript result, Turns subpage, Stop, and blocked/error/exit reports", async () => {
    const rex = fakeRex();
    const fakeHome = makeTempDir("oppi-rex-agy-home-");
    const customCwd = makeTempDir("oppi-rex-agy-cwd-");
    const path = process.env.PATH;
    const prevHome = process.env.HOME;
    process.env.PATH = `${rex.dir}${delimiter}${path}`;
    process.env.HOME = fakeHome;

    const convId = "e69d9e29-4c83-4d96-8595-3ef65875a955";
    const sampleTranscript = readFileSync(
      new URL("../plugins/rex-panes/testdata/agy-transcript.jsonl", import.meta.url),
      "utf8",
    );
    const sampleStatusline = JSON.parse(
      readFileSync(
        new URL("../plugins/rex-panes/testdata/agy-statusline.json", import.meta.url),
        "utf8",
      ),
    ) as Record<string, unknown>;

    const waitFor = async <T>(
      fn: () => Promise<T | undefined>,
      what: string,
      ms = 8_000,
    ): Promise<T> => {
      const deadline = Date.now() + ms;
      for (;;) {
        const val = await fn();
        if (val !== undefined) return val;
        if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
        await new Promise((r) => setTimeout(r, 30));
      }
    };

    const userInputs = async (
      f: Awaited<ReturnType<typeof fixture>>,
      session: Session,
    ): Promise<string[]> => {
      const conv = await (await f.harness(session)).conversation(f.conversation(session), context);
      const page = await conv!.entries({}, 200, undefined, context);
      return page.items
        .map((entry) => entry.model?.[0])
        .filter((m): m is Message => m?.role === "user")
        .map((m) => textOf(m))
        .reverse();
    };

    const wakingTasksOf = async (
      f: Awaited<ReturnType<typeof fixture>>,
      session: Session,
    ): Promise<number[]> => f.host(session).pendingWakers(f.conversation(session));

    try {
      const f = await fixture();
      await f.manager.setPluginEnabled("rex-panes", true);
      const chat = await f.session("Agy lead");

      // 1. Start agy with cwd override and file-backed brief.
      const launched = await f.call(chat, "rex_start", {
        command: ["agy", "--model", "gemini-4-neon-high", "--dangerously-skip-permissions"],
        name: "agy-worker",
        cwd: customCwd,
        brief: "Count the files and reply.",
      });
      expect(launched.isError).toBe(false);
      expect(launched.text).toContain('Started "agy-worker" as pane-1.');
      expect(launched.text).toContain("Provider: Google (where the brief goes).");
      expect(launched.text).toContain("trustedWorkspaces");
      expect(launched.text).toContain("statusLine");
      expect(launched.text).toContain("Watching launch brief (report task");

      // Verify Rex received `-c <customCwd>`, `--settings`, and `-i "Read <brief.md> and do it."`.
      const launchCall = rex
        .calls()
        .map((args) => args.slice(3))
        .find((args) => args[0] === "new")!;
      expect(launchCall).toContain(customCwd);
      const settingsIdx = launchCall.indexOf("--settings");
      expect(settingsIdx).toBeGreaterThan(0);
      const settings = JSON.parse(launchCall[settingsIdx + 1]!) as {
        trustedWorkspaces: string[];
        statusLine: { type: string; command: string; stack_with_default: boolean };
      };
      expect(settings.trustedWorkspaces).toEqual([customCwd]);
      expect(settings.statusLine.stack_with_default).toBe(true);
      const iIdx = launchCall.indexOf("-i");
      const briefPathMatch = /^Read (.+\/brief\.md) and do it\.$/.exec(launchCall[iIdx + 1]!);
      expect(briefPathMatch).not.toBeNull();
      const briefPath = briefPathMatch![1]!;
      expect(readFileSync(briefPath, "utf8")).toBe("Count the files and reply.");
      expect(statSync(briefPath).mode & 0o777).toBe(0o600);

      // Pending report task is in the session's waking list.
      const pending1 = await waitFor(async () => {
        const list = await wakingTasksOf(f, chat);
        return list.length > 0 ? list : undefined;
      }, "pending report task");
      expect(pending1).toHaveLength(1);

      // `rex_send` with `wait: true` is refused while a report is outstanding; plain send works.
      const waitRefused = await f.call(chat, "rex_send", {
        pane: "pane-1",
        text: "ping",
        wait: true,
      });
      expect(waitRefused.isError).toBe(true);
      expect(waitRefused.text).toContain(`task ${pending1[0]}`);
      const plainSend = await f.call(chat, "rex_send", { pane: "pane-1", text: "steer" });
      expect(plainSend.isError).toBe(false);

      // Run the real sidecar script with sample JSON + an extra email field (must be stripped).
      const paneDir = briefPath.slice(0, briefPath.lastIndexOf("/"));
      const sidecarPath = join(paneDir, "sidecar.json");
      const helperPath = new URL("../plugins/rex-panes/agy-statusline.mjs", import.meta.url)
        .pathname;
      const scRun = spawnSync(process.execPath, [helperPath, sidecarPath], {
        input: JSON.stringify({ ...sampleStatusline, email: "secret@example.com" }),
        encoding: "utf8",
      });
      expect(scRun.status).toBe(0);
      expect(readFileSync(sidecarPath, "utf8")).not.toContain("secret@example.com");

      // Write sample transcript with current timestamps so turn 2 matches this launch's `since`.
      const logsDir = join(
        fakeHome,
        ".gemini",
        "antigravity-cli",
        "brain",
        convId,
        ".system_generated",
        "logs",
      );
      mkdirSync(logsDir, { recursive: true });
      const nowIso = new Date().toISOString();
      const freshTranscript = sampleTranscript
        .replaceAll("2026-12-10T02:02:00Z", nowIso)
        .replaceAll("2026-12-10T02:02:09Z", nowIso);
      writeFileSync(join(logsDir, "transcript.jsonl"), freshTranscript);

      // Only a connected `cli` client and a `lost` app client: NOT attached, so `done` closes the
      // pane and empty `session:fake-1` is pruned automatically.
      rex.setClients("session:fake-1", [
        { info: { kind: "cli" }, connection_state: "connected" },
        { info: { kind: "app" }, connection_state: "lost" },
      ]);

      let eventClock = Date.now();
      const tick = (ms = 20): string => {
        eventClock = Math.max(eventClock + ms, Date.now() + ms);
        return new Date(eventClock).toISOString();
      };

      // Startup blocked:auth blip (30 ms) must NOT end the turn; idle -> working -> done does.
      rex.report("block:fake-2", {
        state: "blocked",
        kind: "auth",
        msg: "Sign in required",
        updated_at: tick(50),
        owner: { pid: 9001, name: "agy" },
      });
      await new Promise((r) => setTimeout(r, 40));
      rex.report("block:fake-2", {
        state: "idle",
        updated_at: tick(40),
        owner: { pid: 9001, name: "agy" },
      });
      rex.report("block:fake-2", {
        state: "working",
        updated_at: tick(20),
        owner: { pid: 9001, name: "agy" },
      });
      rex.report("block:fake-2", {
        state: "done",
        msg: "rex-panes",
        updated_at: tick(40),
        owner: { pid: 9001, name: "agy" },
      });

      // Follow-up arrives with the transcript's final answer + resume command, and the waking task settles.
      const report1 = await waitFor(async () => {
        const inputs = await userInputs(f, chat);
        return inputs.find((msg) => msg.includes("pane-1 (agy-worker) reported Done"));
      }, "first report follow-up");
      expect(report1).toContain("rex-panes\n5\nfinished");
      expect(report1).toContain(
        `\n\nClosing the pane; resume with: \`cd ${customCwd} && agy -r ${convId} --model gemini-4-neon-high --dangerously-skip-permissions\``,
      );
      expect(report1).not.toContain("Target directory evaluation");

      await waitFor(async () => {
        const list = await wakingTasksOf(f, chat);
        return list.length === 0 ? true : undefined;
      }, "waking list cleared after delivery");

      // Both the finished agy pane AND the now-empty `oppi-` Rex session are cleaned up.
      await waitFor(
        async () => (!rex.sessions().includes("session:fake-1") ? true : undefined),
        "empty oppi- session killed after last pane closed",
      );

      // Ended row keeps its final Done status, answer-only Result preview, Model, Details, and copyable Resume block.
      const app = f.screens();
      app.send({
        type: "watch",
        watch: "w1",
        entry: "rex-panes",
        scope: `session:${chat.id}`,
        page: "list",
        v: 1,
      });
      await app.until(() => {
        const page = app.replica("w1") as Page | undefined;
        const endedSection = page?.sections.find((s) => s.id === "ended");
        const row = endedSection?.rows[0];
        expect(row).toMatchObject({
          id: "pane-1",
          title: "agy-worker",
          status: { text: expect.stringMatching(/^Done · \d+ s$/), tone: "success" },
        });
        const detail = row?.detail as Record<string, unknown>[] | undefined;
        expect(detail?.map((d) => d.id)).toEqual([
          "pane-1.result",
          "pane-1.model",
          "pane-1.details",
          "pane-1.resume",
        ]);
        expect(detail?.[0]).toEqual({
          kind: "markdown",
          id: "pane-1.result",
          markdown: "**Result**\n\nrex-panes\n5\nfinished",
        });
        expect(detail?.[3]).toEqual({
          kind: "markdown",
          id: "pane-1.resume",
          markdown: `**Resume**\n\n\`\`\`bash\ncd ${customCwd} && agy -r ${convId} --model gemini-4-neon-high --dangerously-skip-permissions\n\`\`\``,
        });
      });

      app.send({
        type: "watch",
        watch: "turns1",
        entry: "rex-panes",
        scope: `session:${chat.id}`,
        page: "pane/pane-1",
        v: 1,
      });
      await app.until(() => {
        const page = app.replica("turns1") as Page | undefined;
        expect(page?.title).toBe("agy-worker · Details");
        expect(page?.sections.map((s) => s.id)).toEqual([
          "brief",
          "summary",
          "turn-1",
          "turn-2",
          "pane",
        ]);
        expect(page?.sections.some((s) => s.header === "Result")).toBe(false);
        const serialized = JSON.stringify(page);
        expect(serialized).toContain("Count the files and reply.");
        expect(serialized).toContain("rex-panes");
        expect(serialized).toContain("List top-level TypeScript files");
        expect(serialized).toContain("read_file ×2");
        expect(serialized).toContain(
          "agy --model gemini-4-neon-high --dangerously-skip-permissions",
        );
        expect(serialized).toContain(
          `cd ${customCwd} && agy -r ${convId} --model gemini-4-neon-high --dangerously-skip-permissions`,
        );
        expect(serialized).not.toContain("--settings");
        expect(serialized).not.toContain("Target directory evaluation");
        expect(serialized).not.toContain("CommandLine");
      });

      // 2. Starting a new pane after empty session cleanup creates a fresh `oppi-` session.
      // With a connected `app` client attached, `done` leaves the pane open and says so.
      const second = await f.call(chat, "rex_start", {
        command: ["agy", "--model", "gemini-4-neon-high", "--dangerously-skip-permissions"],
        name: "agy-live",
        cwd: customCwd,
      });
      expect(second.isError).toBe(false);
      expect(second.text).toContain('Started "agy-live" as pane-2.');
      const sess2 = /Rex session_id: (\S+)/.exec(second.text)![1]!;
      const block2 = /Rex block_id: (\S+)/.exec(second.text)![1]!;
      expect(sess2).not.toBe("session:fake-1");

      // Record sidecar conversation id for pane-2 and mark an `app` client as connected.
      const launch2Call = rex
        .calls()
        .map((args) => args.slice(3))
        .findLast((args) => args[0] === "new")!;
      const settings2 = JSON.parse(launch2Call[launch2Call.indexOf("--settings") + 1]!) as {
        statusLine: { command: string };
      };
      const sidecar2Path = /"([^"]+sidecar\.json)"/.exec(settings2.statusLine.command)![1]!;
      const pane2Dir = sidecar2Path.slice(0, sidecar2Path.lastIndexOf("/"));
      expect(
        spawnSync(process.execPath, [helperPath, sidecar2Path], {
          input: JSON.stringify(sampleStatusline),
          encoding: "utf8",
        }).status,
      ).toBe(0);
      rex.setClients(sess2, [{ info: { kind: "app" }, connection_state: "connected" }]);

      // Answering a pane sitting on `blocked:question` with `rex_send { report: true }` is NOT
      // ended by the old blocked state (even if repainted), and reports `done` after working -> done.
      rex.report(block2, {
        state: "blocked",
        kind: "question",
        msg: "Which file should I count lines in?",
        updated_at: tick(20),
        owner: { pid: 9001, name: "agy" },
      });
      await app.until(() => {
        const row = (app.replica("w1") as Page | undefined)?.sections[0]?.rows[0];
        expect(row?.status).toMatchObject({
          text: "Needs you · Which file should I count lines in?",
        });
      });

      // Refresh transcript timestamp for pane-2's turn so C4 confirms this turn in the transcript
      // and the attached-app check decides to leave the pane open.
      const nowIso2 = new Date().toISOString();
      writeFileSync(
        join(logsDir, "transcript.jsonl"),
        sampleTranscript
          .replaceAll("2026-12-10T02:02:00Z", nowIso2)
          .replaceAll("2026-12-10T02:02:09Z", nowIso2),
      );

      const ansSend = await f.call(chat, "rex_send", {
        pane: "pane-2",
        text: "1",
        report: true,
      });
      expect(ansSend.isError).toBe(false);
      // Repaint the same blocked:question right after sending: must NOT end the turn!
      rex.report(block2, {
        state: "blocked",
        kind: "question",
        msg: "Which file should I count lines in?",
        updated_at: tick(20),
        owner: { pid: 9001, name: "agy" },
      });
      await new Promise((r) => setTimeout(r, 100));
      rex.report(block2, {
        state: "working",
        updated_at: tick(20),
        owner: { pid: 9001, name: "agy" },
      });
      rex.report(block2, {
        state: "done",
        msg: "counted 42 lines",
        updated_at: tick(20),
        owner: { pid: 9001, name: "agy" },
      });
      const report2 = await waitFor(async () => {
        const inputs = await userInputs(f, chat);
        return inputs.find((msg) => msg.includes("pane-2 (agy-live) reported Done"));
      }, "report after answering blocked:question");
      expect(report2).toContain("Left the pane open: you are attached to it.");
      expect(report2).not.toContain("Needs you");
      expect(rex.blocks(sess2)).toContain(block2);

      // Remove transcript so subsequent turns exercise msg + screen fallback cleanly.
      rmSync(join(logsDir, "transcript.jsonl"));

      // 3. Error, blocked (held 2 s), and exited are each reported and never auto-close the pane.
      await f.call(chat, "rex_send", { pane: "pane-2", text: "cause error", report: true });
      rex.report(block2, {
        state: "working",
        updated_at: tick(20),
        owner: { pid: 9001, name: "agy" },
      });
      rex.report(block2, {
        state: "error",
        msg: "model not specified",
        updated_at: tick(20),
        owner: { pid: 9001, name: "agy" },
      });
      await waitFor(async () => {
        const inputs = await userInputs(f, chat);
        return inputs.find(
          (msg) => msg.includes("reported Error") && msg.includes("model not specified"),
        );
      }, "error report");
      expect(rex.blocks(sess2)).toContain(block2);

      await f.call(chat, "rex_send", { pane: "pane-2", text: "ask me", report: true });
      rex.report(block2, {
        state: "blocked",
        kind: "permission",
        msg: "Trust this folder?",
        updated_at: tick(20),
        owner: { pid: 9001, name: "agy" },
      });
      await waitFor(async () => {
        const inputs = await userInputs(f, chat);
        return inputs.find((msg) => msg.includes("Needs you · permission: Trust this folder?"));
      }, "blocked report after 2 s hold");
      expect(rex.blocks(sess2)).toContain(block2);

      // 4b. Server restart mid-turn: a turn that finishes while the server is down is still
      // reported once after restart (never doubled).
      await f.call(chat, "rex_send", { pane: "pane-2", text: "survive restart", report: true });
      await waitFor(async () => {
        const list = await wakingTasksOf(f, chat);
        return list.length > 0 ? list : undefined;
      }, "pending report before restart");
      recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(chat.id)!]);
      await f.restart();
      // While the server is down / restarting, Rex finishes the turn with a `done` newer than `since`.
      rex.report(block2, {
        state: "done",
        msg: "finished-during-restart",
        updated_at: tick(200),
        owner: { pid: 9001, name: "agy" },
      });
      await waitFor(async () => {
        const inputs = await userInputs(f, chat);
        return inputs.find((msg) => msg.includes("finished-during-restart"));
      }, "report delivered after server restart");
      await waitFor(async () => {
        const list = await wakingTasksOf(f, chat);
        return list.length === 0 ? true : undefined;
      }, "waking list empty after restart delivery");
      const restartMatches = (await userInputs(f, chat)).filter((msg) =>
        msg.includes("finished-during-restart"),
      );
      expect(restartMatches).toHaveLength(1);

      // 5. Stop aborts a pending report task (does not report after Stop).
      await f.call(chat, "rex_send", { pane: "pane-2", text: "will stop", report: true });
      await waitFor(async () => {
        const list = await wakingTasksOf(f, chat);
        return list.length > 0 ? list : undefined;
      }, "pending report before Stop");
      await f.manager.stopSession(chat.id);
      await waitFor(async () => {
        const list = await wakingTasksOf(f, chat);
        return list.length === 0 ? true : undefined;
      }, "report aborted on Stop");

      // Re-attach session; add a user-opened tab to `sess2` so `sess2` survives when `pane-2` exits.
      await f.manager.startSession(chat.id, f.workspace);
      rex.addExtraBlock(sess2, "block:user-tab");
      const appAfter = f.screens();
      appAfter.send({
        type: "watch",
        watch: "w2",
        entry: "rex-panes",
        scope: `session:${chat.id}`,
        page: "list",
        v: 1,
      });
      await f.call(chat, "rex_send", { pane: "pane-2", text: "exit now", report: true });
      await waitFor(async () => {
        const list = await wakingTasksOf(f, chat);
        return list.length > 0 ? list : undefined;
      }, "pending report before exit");
      rex.report(block2, {
        state: "working",
        updated_at: tick(20),
        owner: { pid: 9001, name: "agy" },
      });
      rex.end(block2, 7);
      await waitFor(async () => {
        const inputs = await userInputs(f, chat);
        return inputs.find((msg) => msg.includes("Ended · exit 7"));
      }, "exited report");
      // Because `block:user-tab` is still in `sess2`, `sess2` stays alive.
      await new Promise((r) => setTimeout(r, 150));
      expect(rex.sessions()).toContain(sess2);

      // Clear Ended removes both ended panes and deletes their `oppi-rex-*` folders.
      await appAfter.until(() =>
        expect(paneRows(appAfter.replica("w2"))).toEqual([
          "Ended: agy-live · Ended · exit 7 · -",
          expect.stringMatching(/^Ended: agy-worker · Done · \d+ s · -$/),
        ]),
      );
      const seen = appAfter.ws.sent.length;
      appAfter.send({
        type: "act",
        watch: "w2",
        call: "clear-agy",
        action: "clear-ended",
        row: "clear-ended",
      });
      expect(await appAfter.frame("result", seen)).toEqual({
        type: "result",
        call: "clear-agy",
        ok: true,
      });
      expect(existsSync(paneDir)).toBe(false);
      expect(existsSync(pane2Dir)).toBe(false);
    } finally {
      (globalThis as { [key: symbol]: { stop(): void } | undefined })[
        Symbol.for("oppi.rex-panes.monitor")
      ]?.stop();
      process.env.PATH = path;
      if (prevHome === undefined) delete process.env.HOME;
      else process.env.HOME = prevHome;
      // Clean up any leftover pane temp dirs in vitest's TMPDIR so the temp guard stays clean.
      for (const entry of readdirSync(tmpdir())) {
        if (entry.startsWith("oppi-rex-")) {
          rmSync(join(tmpdir(), entry), { recursive: true, force: true });
        }
      }
    }
  }, 30_000);

  it("rex-panes claude adapter: transcript end without Rex hook (launch + follow-up), hooked Turns and auto-close, and missing-cwd resume note", async () => {
    const rex = fakeRex();
    const claudeConfigDir = makeTempDir("oppi-rex-claude-cfg-");
    const noHookCwd = makeTempDir("oppi-rex-claude-nohook-");
    const hookCwd = makeTempDir("oppi-rex-claude-hook-");
    const path = process.env.PATH;
    const prevClaudeDir = process.env.CLAUDE_CONFIG_DIR;
    process.env.PATH = `${rex.dir}${delimiter}${path}`;
    process.env.CLAUDE_CONFIG_DIR = claudeConfigDir;

    const claudeFixture = readFileSync(
      new URL("../plugins/rex-panes/testdata/claude-transcript.jsonl", import.meta.url),
      "utf8",
    );

    const atomicWrite = (target: string, body: string): void => {
      const tmp = `${target}.${process.pid}.${Date.now()}.tmp`;
      writeFileSync(tmp, body);
      renameSync(tmp, target);
    };

    const waitFor = async <T>(
      fn: () => Promise<T | undefined>,
      what: string,
      ms = 8_000,
    ): Promise<T> => {
      const deadline = Date.now() + ms;
      for (;;) {
        const val = await fn();
        if (val !== undefined) return val;
        if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
        await new Promise((r) => setTimeout(r, 30));
      }
    };

    const userInputs = async (
      f: Awaited<ReturnType<typeof fixture>>,
      session: Session,
    ): Promise<string[]> => {
      const conv = await (await f.harness(session)).conversation(f.conversation(session), context);
      const page = await conv!.entries({}, 200, undefined, context);
      return page.items
        .map((entry) => entry.model?.[0])
        .filter((m): m is Message => m?.role === "user")
        .map((m) => textOf(m))
        .reverse();
    };

    const wakingTasksOf = async (
      f: Awaited<ReturnType<typeof fixture>>,
      session: Session,
    ): Promise<number[]> => f.host(session).pendingWakers(f.conversation(session));

    try {
      const f = await fixture();
      await f.manager.setPluginEnabled("rex-panes", true);
      const chat = await f.session("Claude lead");

      // 1. No-hook claude pane (NO OSC 7501): must NOT end early after 2 s quiet or on mid-turn
      //    tool_use text; ends ONLY when the transcript records `stop_reason: "end_turn"`, on both
      //    launch and follow-up.
      const noHookLaunch = await f.call(chat, "rex_start", {
        command: ["claude", "--add-dir", "/tmp"],
        name: "claude-no-hook",
        cwd: noHookCwd,
        model: "opus",
        unattended: true,
        brief: "Inspect docs without Rex hook.",
      });
      expect(noHookLaunch.isError).toBe(false);
      expect(noHookLaunch.text).toContain('Started "claude-no-hook" as pane-1.');
      expect(noHookLaunch.text).toContain("Provider: Anthropic (where the brief goes).");
      expect(noHookLaunch.text).toContain("Added --model opus.");
      expect(noHookLaunch.text).toContain(
        "Added --dangerously-skip-permissions (unattended mode).",
      );
      const noHookSessionId = /Added --session-id ([0-9a-f-]+)\./i.exec(noHookLaunch.text)![1]!;
      const noHookBlock = /Rex block_id: (\S+)/.exec(noHookLaunch.text)![1]!;
      const rexSession = /Rex session_id: (\S+)/.exec(noHookLaunch.text)![1]!;

      // Verify `--` precedes the positional launch brief so `--add-dir` cannot swallow it.
      const firstNewCall = rex
        .calls()
        .map((args) => args.slice(3))
        .find((args) => args[0] === "new")!;
      expect(firstNewCall.at(-2)).toBe("--");
      expect(firstNewCall.at(-1)).toMatch(/^Read .+\/brief\.md and do it\.$/);

      // Keep pane-1 open across turns by marking an app client attached.
      rex.setClients(rexSession, [{ info: { kind: "app" }, connection_state: "connected" }]);

      // Wait > 2 s with no OSC 7501 and no transcript yet: must NOT end early on quiet!
      await new Promise((r) => setTimeout(r, 2_150));
      expect(await wakingTasksOf(f, chat)).toHaveLength(1);
      expect((await userInputs(f, chat)).some((m) => m.includes("pane-1 (claude-no-hook)"))).toBe(
        false,
      );

      // Write mid-turn text + tool_use (stop_reason: "tool_use", not "end_turn"): must NOT end!
      const noHookProj = join(
        claudeConfigDir,
        "projects",
        realpathSync(noHookCwd).replace(/[^a-zA-Z0-9]/g, "-"),
      );
      mkdirSync(noHookProj, { recursive: true });
      const noHookFile = join(noHookProj, `${noHookSessionId}.jsonl`);
      const t1Iso = new Date().toISOString();
      const turn1Mid = [
        JSON.stringify({
          type: "user",
          timestamp: t1Iso,
          message: { role: "user", content: "Read brief.md and do it." },
        }),
        JSON.stringify({
          type: "assistant",
          timestamp: t1Iso,
          message: {
            id: "msg_mid1",
            role: "assistant",
            model: "claude-opus-5-5",
            stop_reason: "tool_use",
            content: [
              { type: "text", text: "Checking files first..." },
              { type: "tool_use", id: "toolu_1", name: "Read", input: { file_path: "README.md" } },
            ],
          },
        }),
      ].join("\n");
      atomicWrite(noHookFile, `${turn1Mid}\n`);
      await new Promise((r) => setTimeout(r, 2_150));
      expect(await wakingTasksOf(f, chat)).toHaveLength(1);

      // Write Turn 1 final `stop_reason: "end_turn"` answer -> launch turn ends by transcript!
      const turn1Done = JSON.stringify({
        type: "assistant",
        timestamp: new Date().toISOString(),
        message: {
          id: "msg_done1",
          role: "assistant",
          model: "claude-opus-5-5",
          stop_reason: "end_turn",
          content: [{ type: "text", text: "Launch turn answer from transcript." }],
        },
      });
      atomicWrite(noHookFile, `${turn1Mid}\n${turn1Done}\n`);

      const launchReport = await waitFor(async () => {
        const inputs = await userInputs(f, chat);
        return inputs.find((msg) => msg.includes("pane-1 (claude-no-hook) finished"));
      }, "transcript-end report for no-hook claude launch");
      expect(launchReport).toContain("Launch turn answer from transcript.");
      expect(launchReport).not.toContain("Checking files first...");
      expect(launchReport).toContain("Left the pane open: you are attached to it.");
      expect(rex.blocks(rexSession)).toContain(noHookBlock);

      await waitFor(async () => {
        const list = await wakingTasksOf(f, chat);
        return list.length === 0 ? true : undefined;
      }, "waking list cleared after launch transcript report");

      // Follow-up turn on the same no-hook pane: Turn 1's end_turn and Turn 2's tool_use must NOT
      // end it; Turn 2's `end_turn` ends it and delivers Turn 2's answer.
      const followSend = await f.call(chat, "rex_send", {
        pane: "pane-1",
        text: "Now summarize.",
        report: true,
      });
      expect(followSend.isError).toBe(false);

      const t2Iso = new Date().toISOString();
      const turn2Mid = [
        JSON.stringify({
          type: "user",
          timestamp: t2Iso,
          message: { role: "user", content: "Now summarize." },
        }),
        JSON.stringify({
          type: "assistant",
          timestamp: t2Iso,
          message: {
            id: "msg_mid2",
            role: "assistant",
            model: "claude-opus-5-5",
            stop_reason: "tool_use",
            content: [
              { type: "text", text: "Let me double check..." },
              { type: "tool_use", id: "toolu_2", name: "Read", input: {} },
            ],
          },
        }),
      ].join("\n");
      atomicWrite(noHookFile, `${turn1Mid}\n${turn1Done}\n${turn2Mid}\n`);
      await new Promise((r) => setTimeout(r, 2_150));
      expect(await wakingTasksOf(f, chat)).toHaveLength(1);

      const turn2Done = JSON.stringify({
        type: "assistant",
        timestamp: new Date().toISOString(),
        message: {
          id: "msg_done2",
          role: "assistant",
          model: "claude-opus-5-5",
          stop_reason: "end_turn",
          content: [{ type: "text", text: "Follow-up summary complete." }],
        },
      });
      atomicWrite(noHookFile, `${turn1Mid}\n${turn1Done}\n${turn2Mid}\n${turn2Done}\n`);

      const followReport = await waitFor(async () => {
        const inputs = await userInputs(f, chat);
        return inputs.find((msg) => msg.includes("Follow-up summary complete."));
      }, "transcript-end report for no-hook claude follow-up");
      expect(followReport).toContain("pane-1 (claude-no-hook) finished");
      expect(followReport).not.toContain("Let me double check...");

      await waitFor(async () => {
        const list = await wakingTasksOf(f, chat);
        return list.length === 0 ? true : undefined;
      }, "waking list cleared after follow-up transcript report");

      // 2. Claude-shaped pane with OSC 7501 records: auto-closes ONLY once the transcript proves
      //    the turn (not when the transcript is missing).
      const hookLaunch = await f.call(chat, "rex_start", {
        command: ["claude"],
        name: "claude-hooked",
        cwd: hookCwd,
        model: "opus",
        unattended: true,
        brief: "Check README and reply.",
      });
      expect(hookLaunch.isError).toBe(false);
      const hookSessionId = /Added --session-id ([0-9a-f-]+)\./i.exec(hookLaunch.text)![1]!;
      const hookBlock = /Rex block_id: (\S+)/.exec(hookLaunch.text)![1]!;

      // Unattached session (CLI only).
      rex.setClients(rexSession, [{ info: { kind: "cli" }, connection_state: "connected" }]);

      let clock = Date.now();
      const tick = (ms = 20): string => {
        clock = Math.max(clock + ms, Date.now() + ms);
        return new Date(clock).toISOString();
      };

      // Turn 1: OSC 7501 working -> done WITHOUT a transcript yet -> reports, leaves pane open.
      rex.report(hookBlock, {
        state: "working",
        updated_at: tick(20),
        owner: { pid: 7777, name: "claude" },
      });
      rex.report(hookBlock, {
        state: "done",
        msg: "done without transcript",
        updated_at: tick(30),
        owner: { pid: 7777, name: "claude" },
      });
      const noTranscriptReport = await waitFor(async () => {
        const inputs = await userInputs(f, chat);
        return inputs.find(
          (msg) =>
            msg.includes("pane-2 (claude-hooked) reported Done") &&
            msg.includes("not found in the tracked conversation transcript"),
        );
      }, "done report without transcript");
      expect(noTranscriptReport).not.toContain("Closing the pane");
      expect(rex.blocks(rexSession)).toContain(hookBlock);

      // Turn 2: write fixture transcript atomically for the preset id, then emit working -> done.
      const send2 = await f.call(chat, "rex_send", {
        pane: "pane-2",
        text: "Reply with the word ok.",
        report: true,
      });
      expect(send2.isError).toBe(false);

      const realHookCwd = realpathSync(hookCwd);
      const slug = realHookCwd.replace(/[^a-zA-Z0-9]/g, "-");
      const projectDir = join(claudeConfigDir, "projects", slug);
      mkdirSync(projectDir, { recursive: true });
      const nowIso = new Date().toISOString();
      const freshClaudeTranscript = claudeFixture
        .replaceAll("11111111-2222-4333-8444-555555555555", hookSessionId)
        .replaceAll("2026-12-10T15:26:00.000Z", nowIso)
        .replaceAll("2026-12-10T15:26:01.761Z", nowIso);
      atomicWrite(join(projectDir, `${hookSessionId}.jsonl`), freshClaudeTranscript);

      rex.report(hookBlock, {
        state: "working",
        updated_at: tick(20),
        owner: { pid: 7777, name: "claude" },
      });
      rex.report(hookBlock, {
        state: "done",
        msg: "ok",
        updated_at: tick(30),
        owner: { pid: 7777, name: "claude" },
      });

      const provenReport = await waitFor(async () => {
        const inputs = await userInputs(f, chat);
        return inputs.find(
          (msg) =>
            msg.includes("pane-2 (claude-hooked) reported Done") &&
            msg.includes("Closing the pane; resume with:"),
        );
      }, "transcript-proven done report");
      expect(provenReport).toContain(
        `cd ${hookCwd} && claude --resume ${hookSessionId} --model opus --dangerously-skip-permissions`,
      );
      expect(provenReport).not.toContain("SECRET_CLAUDE_THINKING");
      expect(provenReport).not.toContain("SECRET_CLAUDE_TOOL_RESULT");

      // Pane auto-closed once transcript proved the turn.
      await waitFor(
        async () => (!rex.blocks(rexSession).includes(hookBlock) ? true : undefined),
        "claude pane auto-closed after transcript proof",
      );

      // Drawer and Details page show Result, Turns (without thinking/tool results), and Resume.
      const app = f.screens();
      app.send({
        type: "watch",
        watch: "list1",
        entry: "rex-panes",
        scope: `session:${chat.id}`,
        page: "list",
        v: 1,
      });
      app.send({
        type: "watch",
        watch: "turns1",
        entry: "rex-panes",
        scope: `session:${chat.id}`,
        page: "pane/pane-2",
        v: 1,
      });
      await app.until(() => {
        const list = app.replica("list1") as Page | undefined;
        const endedRow = list?.sections.find((s) => s.id === "ended")?.rows[0];
        const detail = endedRow?.detail as Record<string, unknown>[] | undefined;
        expect(detail?.map((d) => d.id)).toEqual([
          "pane-2.result",
          "pane-2.details",
          "pane-2.resume",
        ]);
      });
      await app.until(() => {
        const page = app.replica("turns1") as Page | undefined;
        expect(page?.sections.map((s) => s.id)).toEqual([
          "brief",
          "summary",
          "turn-1",
          "turn-2",
          "pane",
        ]);
        const serialized = JSON.stringify(page);
        expect(serialized).toContain("README covers adapters and tests.");
        expect(serialized).toContain(
          `cd ${hookCwd} && claude --resume ${hookSessionId} --model opus --dangerously-skip-permissions`,
        );
        expect(serialized).not.toContain("SECRET_CLAUDE_THINKING");
        expect(serialized).not.toContain("SECRET_CLAUDE_TOOL_RESULT");
        expect(serialized).not.toContain("COMPACT_SUMMARY_MUST_NOT_APPEAR");
        expect(serialized).not.toContain("META_MESSAGE_MUST_NOT_APPEAR");
        expect(serialized).not.toContain("LOCAL_COMMAND_MUST_NOT_APPEAR");
        expect(serialized).not.toContain("HOOK_FEEDBACK_MUST_NOT_APPEAR");
        expect(serialized).not.toContain("SIDECHAIN_");
      });

      // 3. Close the drawer, delete the pane's cwd, and reopen: Resume disappears from the drawer
      //    and Details says plainly why.
      app.ws.terminate();
      rmSync(hookCwd, { recursive: true, force: true });
      const appAfterDelete = f.screens();
      appAfterDelete.send({
        type: "watch",
        watch: "list2",
        entry: "rex-panes",
        scope: `session:${chat.id}`,
        page: "list",
        v: 1,
      });
      appAfterDelete.send({
        type: "watch",
        watch: "turns2",
        entry: "rex-panes",
        scope: `session:${chat.id}`,
        page: "pane/pane-2",
        v: 1,
      });
      await appAfterDelete.until(() => {
        const list = appAfterDelete.replica("list2") as Page | undefined;
        const endedRow = list?.sections.find((s) => s.id === "ended")?.rows[0];
        const detail = endedRow?.detail as Record<string, unknown>[] | undefined;
        expect(detail?.map((d) => d.id)).toEqual(["pane-2.result", "pane-2.details"]);
      });
      await appAfterDelete.until(() => {
        const page = appAfterDelete.replica("turns2") as Page | undefined;
        const paneSection = page?.sections.find((s) => s.id === "pane");
        expect(paneSection?.rows.some((r) => r.id === "pane.resume")).toBe(false);
        expect(paneSection?.rows).toContainEqual({
          kind: "text",
          id: "pane.resume-unavailable",
          text: `Can't resume: ${hookCwd} no longer exists.`,
          style: "footnote",
          tone: "secondary",
        });
      });
    } finally {
      (globalThis as { [key: symbol]: { stop(): void } | undefined })[
        Symbol.for("oppi.rex-panes.monitor")
      ]?.stop();
      process.env.PATH = path;
      if (prevClaudeDir === undefined) delete process.env.CLAUDE_CONFIG_DIR;
      else process.env.CLAUDE_CONFIG_DIR = prevClaudeDir;
      for (const entry of readdirSync(tmpdir())) {
        if (entry.startsWith("oppi-rex-")) {
          rmSync(join(tmpdir(), entry), { recursive: true, force: true });
        }
      }
    }
  }, 30_000);

  it("rex-panes pi adapter: preset session id, provider, transcript-proven Turns and auto-close, and missing-cwd resume note", async () => {
    const rex = fakeRex();
    const piCwd = makeTempDir("oppi-rex-pi-cwd-");
    const path = process.env.PATH;
    process.env.PATH = `${rex.dir}${delimiter}${path}`;
    const piAgentDir = process.env.PI_CODING_AGENT_DIR!;

    const piFixture = readFileSync(
      new URL("../plugins/rex-panes/testdata/pi-transcript.jsonl", import.meta.url),
      "utf8",
    );

    const atomicWrite = (target: string, body: string): void => {
      const tmp = `${target}.${process.pid}.${Date.now()}.tmp`;
      writeFileSync(tmp, body);
      renameSync(tmp, target);
    };

    const waitFor = async <T>(
      fn: () => Promise<T | undefined>,
      what: string,
      ms = 8_000,
    ): Promise<T> => {
      const deadline = Date.now() + ms;
      for (;;) {
        const val = await fn();
        if (val !== undefined) return val;
        if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
        await new Promise((r) => setTimeout(r, 30));
      }
    };

    const userInputs = async (
      f: Awaited<ReturnType<typeof fixture>>,
      session: Session,
    ): Promise<string[]> => {
      const conv = await (await f.harness(session)).conversation(f.conversation(session), context);
      const page = await conv!.entries({}, 200, undefined, context);
      return page.items
        .map((entry) => entry.model?.[0])
        .filter((m): m is Message => m?.role === "user")
        .map((m) => textOf(m))
        .reverse();
    };

    try {
      const f = await fixture();
      await f.manager.setPluginEnabled("rex-panes", true);
      const chat = await f.session("Pi lead");

      const launched = await f.call(chat, "rex_start", {
        command: ["pi", "--thinking", "high"],
        name: "pi-worker",
        cwd: piCwd,
        model: "anthropic/claude-opus-5-5:high",
        unattended: true,
        brief: "Check package name and reply.",
      });
      expect(launched.isError).toBe(false);
      expect(launched.text).toContain('Started "pi-worker" as pane-1.');
      expect(launched.text).toContain("Provider: the model pi runs (where the brief goes).");
      expect(launched.text).toContain("Added --model anthropic/claude-opus-5-5:high.");
      expect(launched.text).toContain("Added --approve (trusts project-local files for this run).");
      const piSessionFile = /Added --session (\S+\.jsonl)\./.exec(launched.text)![1]!;
      const piSessionId = /([0-9a-f-]{36})\.jsonl$/i.exec(piSessionFile)![1]!;
      const piBlock = /Rex block_id: (\S+)/.exec(launched.text)![1]!;
      const rexSession = /Rex session_id: (\S+)/.exec(launched.text)![1]!;

      const launchCall = rex
        .calls()
        .map((args) => args.slice(3))
        .find((args) => args[0] === "new")!;
      expect(launchCall.at(-2)).toBe("--");
      expect(launchCall.at(-1)).toMatch(/^Read .+\/brief\.md and do it\.$/);

      rex.setClients(rexSession, [{ info: { kind: "cli" }, connection_state: "connected" }]);

      let clock = Date.now();
      const tick = (ms = 20): string => {
        clock = Math.max(clock + ms, Date.now() + ms);
        return new Date(clock).toISOString();
      };

      // Turn 1: OSC 7501 working -> done WITHOUT transcript -> reports and leaves pane open.
      rex.report(piBlock, {
        state: "working",
        updated_at: tick(20),
        owner: { pid: 8888, name: "pi" },
      });
      rex.report(piBlock, {
        state: "done",
        msg: "no transcript yet",
        updated_at: tick(30),
        owner: { pid: 8888, name: "pi" },
      });
      const missingReport = await waitFor(async () => {
        const inputs = await userInputs(f, chat);
        return inputs.find(
          (msg) =>
            msg.includes("pane-1 (pi-worker) reported Done") &&
            msg.includes("not found in the tracked conversation transcript"),
        );
      }, "pi done report without transcript");
      expect(missingReport).not.toContain("Closing the pane");
      expect(rex.blocks(rexSession)).toContain(piBlock);

      // Turn 2: write scrubbed pi fixture atomically, send follow-up, emit working -> done -> auto-closes.
      const send2 = await f.call(chat, "rex_send", {
        pane: "pane-1",
        text: "Reply with the word ok.",
        report: true,
      });
      expect(send2.isError).toBe(false);

      const realPiCwd = realpathSync(piCwd);
      const slug = `--${realPiCwd.replace(/^[/\\]/, "").replace(/[/\\:]/g, "-")}--`;
      const sessDir = join(piAgentDir, "sessions", slug);
      mkdirSync(sessDir, { recursive: true });
      const nowIso = new Date().toISOString();
      const freshPiTranscript = piFixture
        .replaceAll("22222222-3333-4444-8555-666666666666", piSessionId)
        .replaceAll("2026-12-10T15:26:00.000Z", nowIso)
        .replaceAll("2026-12-10T15:26:01.771Z", nowIso);
      expect(piSessionFile).toBe(join(sessDir, `${piSessionId}.jsonl`));
      atomicWrite(piSessionFile, freshPiTranscript);

      rex.report(piBlock, {
        state: "working",
        updated_at: tick(20),
        owner: { pid: 8888, name: "pi" },
      });
      rex.report(piBlock, {
        state: "done",
        msg: "ok",
        updated_at: tick(30),
        owner: { pid: 8888, name: "pi" },
      });

      const provenReport = await waitFor(async () => {
        const inputs = await userInputs(f, chat);
        return inputs.find(
          (msg) =>
            msg.includes("pane-1 (pi-worker) reported Done") &&
            msg.includes("Closing the pane; resume with:"),
        );
      }, "pi transcript-proven done report");
      expect(provenReport).toContain(
        `cd ${piCwd} && pi --session ${piSessionFile} --thinking high --model anthropic/claude-opus-5-5:high --approve`,
      );
      expect(provenReport).not.toContain("SECRET_PI_SYSTEM_PROMPT");
      expect(provenReport).not.toContain("SECRET_PI_THINKING");
      expect(provenReport).not.toContain("SECRET_PI_TOOL_RESULT");

      await waitFor(
        async () => (!rex.blocks(rexSession).includes(piBlock) ? true : undefined),
        "pi pane auto-closed after transcript proof",
      );

      const app = f.screens();
      app.send({
        type: "watch",
        watch: "list1",
        entry: "rex-panes",
        scope: `session:${chat.id}`,
        page: "list",
        v: 1,
      });
      app.send({
        type: "watch",
        watch: "turns1",
        entry: "rex-panes",
        scope: `session:${chat.id}`,
        page: "pane/pane-1",
        v: 1,
      });
      await app.until(() => {
        const list = app.replica("list1") as Page | undefined;
        const endedRow = list?.sections.find((s) => s.id === "ended")?.rows[0];
        const detail = endedRow?.detail as Record<string, unknown>[] | undefined;
        expect(detail?.map((d) => d.id)).toEqual([
          "pane-1.result",
          "pane-1.details",
          "pane-1.resume",
        ]);
      });
      await app.until(() => {
        const page = app.replica("turns1") as Page | undefined;
        expect(page?.sections.map((s) => s.id)).toEqual([
          "brief",
          "summary",
          "turn-1",
          "turn-2",
          "pane",
        ]);
        const serialized = JSON.stringify(page);
        expect(serialized).toContain("The package name is rex-panes.");
        expect(serialized).toContain(
          `cd ${piCwd} && pi --session ${piSessionFile} --thinking high --model anthropic/claude-opus-5-5:high --approve`,
        );
        expect(serialized).not.toContain("SECRET_PI_SYSTEM_PROMPT");
        expect(serialized).not.toContain("SECRET_PI_THINKING");
        expect(serialized).not.toContain("SECRET_PI_TOOL_RESULT");
      });

      app.ws.terminate();
      rmSync(piCwd, { recursive: true, force: true });
      const appAfterDelete = f.screens();
      appAfterDelete.send({
        type: "watch",
        watch: "list2",
        entry: "rex-panes",
        scope: `session:${chat.id}`,
        page: "list",
        v: 1,
      });
      appAfterDelete.send({
        type: "watch",
        watch: "turns2",
        entry: "rex-panes",
        scope: `session:${chat.id}`,
        page: "pane/pane-1",
        v: 1,
      });
      await appAfterDelete.until(() => {
        const list = appAfterDelete.replica("list2") as Page | undefined;
        const endedRow = list?.sections.find((s) => s.id === "ended")?.rows[0];
        const detail = endedRow?.detail as Record<string, unknown>[] | undefined;
        expect(detail?.map((d) => d.id)).toEqual(["pane-1.result", "pane-1.details"]);
      });
      await appAfterDelete.until(() => {
        const page = appAfterDelete.replica("turns2") as Page | undefined;
        const paneSection = page?.sections.find((s) => s.id === "pane");
        expect(paneSection?.rows.some((r) => r.id === "pane.resume")).toBe(false);
        expect(paneSection?.rows).toContainEqual({
          kind: "text",
          id: "pane.resume-unavailable",
          text: `Can't resume: ${piCwd} no longer exists.`,
          style: "footnote",
          tone: "secondary",
        });
      });
    } finally {
      (globalThis as { [key: symbol]: { stop(): void } | undefined })[
        Symbol.for("oppi.rex-panes.monitor")
      ]?.stop();
      process.env.PATH = path;
      for (const entry of readdirSync(tmpdir())) {
        if (entry.startsWith("oppi-rex-")) {
          rmSync(join(tmpdir(), entry), { recursive: true, force: true });
        }
      }
    }
  }, 30_000);

  it("release-notes: returns the top of the workspace's CHANGELOG.md, and an error without one", async () => {
    const f = await fixture();
    await f.manager.setPluginEnabled("example-release-notes", true);
    writeFileSync(
      join(f.dir, "CHANGELOG.md"),
      ["# Changelog", "", "## 1.2.0", "- Faster", "## 1.1.0", "- Older"].join("\n"),
    );
    const chat = await f.session("Release notes");
    expect(await f.call(chat, "example_release_notes", { lines: 4 })).toEqual({
      isError: false,
      text: "# Changelog\n\n## 1.2.0\n- Faster\n",
    });

    const emptyDir = makeTempDir("oppi-example-plugins-empty-");
    const empty = f.storage.createWorkspace({ name: "No changelog", hostMount: emptyDir });
    const missing = await f.call(await f.session("Missing", empty), "example_release_notes");
    expect(missing.isError).toBe(true);
    expect(missing.text).toContain("CHANGELOG.md");
  });
});
