import { appendFileSync, chmodSync, readFileSync, writeFileSync } from "node:fs";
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

type Page = { title: string; sections: { id: string; rows: Record<string, unknown>[] }[] };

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
  type Tile = { link: string; title?: string };
  return ((page as Page | undefined)?.sections ?? []).flatMap((section) =>
    ((section.rows[0]?.items as Tile[] | undefined) ?? []).map((tile) =>
      [`${section.id}:`, tile.link, tile.title].filter(Boolean).join(" "),
    ),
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
  : { next: 1, sessions: {}, programs: {}, screens: {} };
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
const print = (value) => process.stdout.write(JSON.stringify(value) + "\\n");
let save = false;
const block = flag("-b");
const session = flag("-s");
const verb = words[0] === "window" || words[0] === "block" ? words[0] + " " + words[1] : words[0];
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
  print({ session_id: created, initial_windows: [{ block_ids: [open(created)] }] });
} else if (verb === "block ls" && words.includes("-A")) {
  process.stdout.write(Object.values(state.sessions).flat().map((id) => id + "\\n").join(""));
} else if (verb === "block inspect") {
  const owner = Object.keys(state.sessions).find((id) => state.sessions[id].includes(words[2]));
  if (!owner) missing("block", words[2]);
  print({ session_id: owner, block: { block_id: words[2] } });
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
if (save) fs.writeFileSync(file, JSON.stringify(state));
`;
  writeFileSync(join(dir, "rex"), script);
  chmodSync(join(dir, "rex"), 0o755);
  return {
    dir,
    calls: () =>
      readFileSync(join(dir, "calls.jsonl"), "utf8")
        .trim()
        .split("\n")
        .map((line) => JSON.parse(line) as string[]),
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
      const file = join(dir, "state.json");
      const state = JSON.parse(readFileSync(file, "utf8")) as {
        sessions: Record<string, string[]>;
      };
      state.sessions[session] = [...(state.sessions[session] ?? []), block];
      writeFileSync(file, JSON.stringify(state));
      emit(held, "block_closed", { block_id: block });
    },
    /** The pane's program reports an OSC 7501 program status record. */
    report(block, record) {
      const file = join(dir, "state.json");
      const state = JSON.parse(readFileSync(file, "utf8")) as {
        sessions: Record<string, string[]>;
        status?: Record<string, object[]>;
      };
      state.status = { ...state.status, [block]: [record] };
      writeFileSync(file, JSON.stringify(state));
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
    const file = join(dir, "state.json");
    const state = JSON.parse(readFileSync(file, "utf8")) as { sessions: Record<string, string[]> };
    const held = Object.keys(state.sessions).find((id) => state.sessions[id]!.includes(block))!;
    state.sessions[held] = state.sessions[held]!.filter((candidate) => candidate !== block);
    writeFileSync(file, JSON.stringify(state));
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
  const { tool, args } = JSON.parse(textOf(last)) as { tool: string; args: object };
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
        `files: oppi://file?session=${chat.id}&path=notes/plan.md`,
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
        `files: oppi://file?session=${chat.id}&path=out/report.pdf`,
        `files: oppi://file?session=${chat.id}&path=notes/plan.md`,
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
      expect(first).toEqual({
        isError: false,
        text: [
          'Started "Reviewer" as pane-1.',
          "Rex session_id: session:fake-1",
          "Rex block_id: block:fake-2",
          "Open it: oppi://terminal/rex?session=session:fake-1&block=block:fake-2",
        ].join("\n"),
      });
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
        text: `pane-1 (Reviewer), its last 60 lines at most:\n$ ${tricky.join(" ")}\n-h; echo $HOME\n<enter>`,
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
