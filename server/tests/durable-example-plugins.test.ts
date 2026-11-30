import { writeFileSync } from "node:fs";
import { join } from "node:path";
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
import { createRouteHelpers } from "../src/routes/http.js";
import { createServerResourceRoutes } from "../src/routes/server-resources.js";
import type { RouteContext } from "../src/routes/types.js";
import { announceViewListings, CHAT_INDEX_ID, serveViewSessions } from "../src/plugin-views.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import { SERVER_FEATURE_PRESETS } from "../src/server-features.js";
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
      features: () => SERVER_FEATURE_PRESETS.all,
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
    await vi.waitFor(() => expect(app.replica("i1")).toMatchObject({ title: "Chat" }));
    await vi.waitFor(() => expect(app.replica("i2")).toMatchObject({ title: "Chat" }));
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
    await vi.waitFor(() => expect(pills(app.replica("i1"))).toEqual([pill(chat, 2)]));
    await vi.waitFor(() => expect(pills(app.replica("i2"))).toEqual([pill(other, 1)]));

    app.send({
      type: "watch",
      watch: "w1",
      entry: "example-board",
      scope: `session:${chat.id}`,
      page: "list",
      v: 1,
    });
    await vi.waitFor(() =>
      expect(boardRows(app.replica("w1"))).toEqual(["Write the notes: open", "Ship it: open"]),
    );
    // Done on the first item: committed to the chat's conversation, then the board and its pill
    // are drawn again. The other chat's board is its own.
    app.send({ type: "act", watch: "w1", call: "c1", action: "done", row: "item-1" });
    expect(await app.frame("result")).toEqual({ type: "result", call: "c1", ok: true });
    await vi.waitFor(() =>
      expect(boardRows(app.replica("w1"))).toEqual(["Write the notes: done", "Ship it: open"]),
    );
    await vi.waitFor(() => expect(pills(app.replica("i1"))).toEqual([pill(chat, 1)]));
    expect(pills(app.replica("i2"))).toEqual([pill(other, 1)]);

    // Chat views need a durable session: a Classic chat's index answers, with no pill.
    const classic = f.classic("Classic");
    index("i3", classic);
    await vi.waitFor(() => expect(app.replica("i3")).toMatchObject({ title: "Chat" }));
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
    await vi.waitFor(() =>
      expect(boardRows(after.replica("w1"))).toEqual(["Write the notes: done", "Ship it: open"]),
    );
    await vi.waitFor(() => expect(pills(after.replica("i1"))).toEqual([pill(chat, 1)]));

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
    await vi.waitFor(() =>
      expect(boardRows(after.replica("w1"))).toEqual(["Write the notes: done", "Ship it: done"]),
    );
    await vi.waitFor(() => expect(pills(after.replica("i1"))).toEqual([pill(chat, 0)]));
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
    await vi.waitFor(() => expect(pills(app.replica("i1"))).toEqual([pill("1 place")]));
    await vi.waitFor(() =>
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
    await vi.waitFor(() =>
      expect(shelfTiles(app.replica("w1"))).toEqual([
        `files: oppi://file?session=${chat.id}&path=out/report.pdf`,
        `files: oppi://file?session=${chat.id}&path=notes/plan.md`,
        `subagents: oppi://session/${child.id} Review the plan`,
      ]),
    );
    await vi.waitFor(() => expect(pills(app.replica("i1"))).toEqual([pill("3 places")]));

    // Switched off: no pill, and the open shelf ends in words.
    expect(await f.switchRow("oppi-example-shelf", false)).toMatchObject({ status: 200 });
    await vi.waitFor(() => expect(pills(app.replica("i1"))).toEqual([]));
    expect(await app.ended("w1")).toMatchObject({
      reason: "off",
      message: expect.stringContaining("example-shelf"),
    });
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
