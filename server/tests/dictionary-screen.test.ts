import { EventEmitter } from "node:events";
import { cpSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { applyImmutable, type Op } from "@earendil-works/chord/delta";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import { bindOppiHost, type OppiDurableHost } from "../src/durable-extension-api.js";
import { PluginHost } from "../src/plugin-host.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import { SERVER_FEATURE_DEFAULTS } from "../src/server-features.js";
import { DictationDictionaryStore } from "../src/storage/dictation-dictionary-store.js";
import type { ScreenPage, ScreensClientMessage, ScreensServerMessage } from "../src/types.js";
import { screenPageToSend } from "../src/shared/plugin-screens.js";
import { listPage, phrasePath } from "../plugins/dictionary-screen/pages.js";
import { makeTempDir } from "./harness/temp-dir.js";

/** The server's real dictionary store, in a temporary data dir; `provider` is server dictation's. */
const dataDir = makeTempDir("oppi-dictionary-screen-");
const store = new DictationDictionaryStore(dataDir);
let provider: string | null = "xai";

bindOppiHost({
  files: { internalUrls: {} },
  mcp: () => undefined,
  skills: () => undefined,
  dictionary: () => ({
    get: (workspaceId: string | null) => store.get(workspaceId),
    replace: (workspaceId: string | null, revision: number, phrases: string[]) =>
      store.replace(workspaceId, revision, phrases),
    provider: () => provider,
  }),
} as unknown as OppiDurableHost);

let host: PluginHost;
beforeAll(async () => {
  const base = makeTempDir("oppi-dictionary-screen-host-");
  const builtInDir = join(base, "built-in");
  mkdirSync(builtInDir, { recursive: true });
  writeFileSync(
    join(builtInDir, "package.json"),
    JSON.stringify({
      name: "test-built-ins",
      private: true,
      chord: { plugins: ["./dictionary-screen"] },
    }),
  );
  cpSync(
    fileURLToPath(new URL("../plugins/dictionary-screen", import.meta.url)),
    join(builtInDir, "dictionary-screen"),
    { recursive: true },
  );
  host = new PluginHost({
    builtInDir,
    agentDir: join(base, "agent"),
    required: new Set(),
    core: { first: [CodingTools], afterBuiltIns: [] },
  });
  expect((await host.load()).errors).toEqual([]);
});
afterAll(() => host.close());

class FakeSocket extends EventEmitter {
  readonly OPEN = 1;
  readyState = 1;
  readonly sent: ScreensServerMessage[] = [];
  send(text: string): void {
    this.sent.push(JSON.parse(text) as ScreensServerMessage);
  }
}

function connect(scope: string) {
  const mux = new ScreensStreamMux({
    views: async () => host.views(),
    features: () => SERVER_FEATURE_DEFAULTS,
    workspaceExists: (id) => id === "w1",
  });
  const ws = new FakeSocket();
  mux.handleWebSocket(ws as never);
  const send = (message: ScreensClientMessage) =>
    ws.emit("message", Buffer.from(JSON.stringify(message)), false);
  const page = (watch: string): ScreenPage | undefined => {
    let value: unknown;
    for (const message of ws.sent) {
      if (message.type === "value" && message.watch === watch) value = message.value;
      if (message.type === "ops" && message.watch === watch)
        value = applyImmutable(value, message.ops as Op[]);
    }
    return value as ScreenPage | undefined;
  };
  const watch = (watchId: string, pageId: string) =>
    send({ type: "watch", watch: watchId, entry: "oppi.dictionary", scope, page: pageId, v: 1 });
  let calls = 0;
  /** Sends `action` from `watchId` and resolves with its result. */
  const act = async (
    watchId: string,
    action: string,
    values: Record<string, string> = {},
  ): Promise<ScreensServerMessage> => {
    const call = `c${++calls}`;
    send({
      type: "act",
      watch: watchId,
      call,
      action,
      row: action,
      values: Object.entries(values).map(([field, value]) => ({ field, value })),
    });
    return vi.waitFor(() => {
      const result = ws.sent.find((m) => m.type === "result" && m.call === call);
      if (!result) throw new Error("no result yet");
      return result;
    });
  };
  return { ws, page, watch, act };
}

const titles = (page: ScreenPage | undefined, sectionId: string) =>
  page?.sections
    .find((s) => s.id === sectionId)
    ?.rows.map((r) => (r.kind === "item" ? r.title : r.kind === "text" ? r.text : r.id));

const listFor = (workspaceId: string | null) => store.get(workspaceId).phrases;

describe("Dictation Dictionary plugin screen", () => {
  it("fits both full lists of 256-byte phrases in the page budget, dropping captions first", () => {
    // 100 phrases a list, each 256 UTF-8 bytes, as the store allows.
    const full = (tag: string) =>
      Array.from({ length: 100 }, (_, i) => `${tag}${i} `.padEnd(256, "x"));
    const lists = {
      global: { revision: 1, phrases: full("g") },
      workspace: { revision: 1, phrases: full("w") },
    };
    const rows = (page: ReturnType<typeof listPage>) =>
      page.sections.flatMap((s) => s.rows).filter((r) => r.kind === "item");
    for (const provider of ["http", "xai"]) {
      const page = listPage({ ...lists, provider });
      expect([provider, screenPageToSend(page).problem]).toEqual([provider, undefined]);
      expect(rows(page)).toHaveLength(200);
      // The take keeps the first 32 (8192 bytes); the other 168 lose their mark, and the note
      // says so.
      expect(rows(page).filter((r) => r.kind === "item" && r.status)).toEqual([]);
      expect(page.sections.find((s) => s.id === "note")?.rows[0]).toMatchObject({
        text: expect.stringContaining("too long to mark every excluded phrase"),
      });
    }
    // A list that fits keeps every caption.
    const short = listPage({
      global: { revision: 1, phrases: ["Oppi", "kiwi"] },
      workspace: { revision: 1, phrases: ["kiwi"] },
      provider: "http",
    });
    expect(rows(short).filter((r) => r.kind === "item" && r.status)).toHaveLength(1);
  });

  it("adds, renames, moves and deletes phrases in a workspace's scope, saving each at once", async () => {
    store.replace(null, store.get(null).revision, ["Oppi", "kiwi"]);
    store.replace("w1", store.get("w1").revision, ["Yuwp"]);
    const c = connect("workspace:w1");
    c.watch("list", "list");
    await vi.waitFor(() => expect(titles(c.page("list"), "global")).toEqual(["Oppi", "kiwi"]));
    expect(titles(c.page("list"), "workspace")).toEqual(["Yuwp"]);
    expect(c.page("list")?.search).toEqual({ prompt: "Search Phrases" });

    // Add to All Workspaces from the workspace; a phrase already there is refused with its list.
    c.watch("add", "add");
    await vi.waitFor(() => expect(c.page("add")?.submit?.action).toBe("add"));
    expect(await c.act("add", "add", { phrase: "  Herdr ", list: "global" })).toMatchObject({
      ok: true,
      nav: { kind: "pop" },
    });
    expect(listFor(null)).toEqual(["Oppi", "kiwi", "Herdr"]);
    // The sheet closed on its `pop`, and its watch with it: the next Add opens it again.
    c.watch("add", "add");
    expect(await c.act("add", "add", { phrase: "kiwi", list: "global" })).toMatchObject({
      ok: false,
      message: "\u201ckiwi\u201d is already in All Workspaces.",
    });
    // The workspace list takes it: in both, the All Workspaces copy is left out of a take.
    expect(await c.act("add", "add", { phrase: "kiwi", list: "workspace" })).toMatchObject({
      ok: true,
    });
    await vi.waitFor(() => expect(titles(c.page("list"), "workspace")).toEqual(["Yuwp", "kiwi"]), {
      timeout: 3000,
    });
    const global = c.page("list")?.sections.find((s) => s.id === "global")?.rows ?? [];
    expect(global[1]).toMatchObject({
      title: "kiwi",
      status: { text: "Excluded: already selected in This Workspace", tone: "warning" },
      push: phrasePath("global", "kiwi"),
    });

    // Renamed in place keeps the list's order.
    c.watch("oppi", phrasePath("global", "Oppi"));
    await vi.waitFor(() =>
      expect(c.page("oppi")?.sections[0]?.rows[0]).toMatchObject({ kind: "field", value: "Oppi" }),
    );
    expect(await c.act("oppi", "save", { phrase: "OppiCore", list: "global" })).toMatchObject({
      ok: true,
      nav: { kind: "pop" },
    });
    expect(listFor(null)).toEqual(["OppiCore", "kiwi", "Herdr"]);

    // Moved to the workspace's list: added there, then gone from All Workspaces.
    c.watch("herdr", phrasePath("global", "Herdr"));
    await vi.waitFor(() => expect(c.page("herdr")?.title).toBe("Edit Phrase"));
    expect(await c.act("herdr", "save", { phrase: "Herdr", list: "workspace" })).toMatchObject({
      ok: true,
    });
    expect([listFor(null), listFor("w1")]).toEqual([
      ["OppiCore", "kiwi"],
      ["Yuwp", "kiwi", "Herdr"],
    ]);

    // A refused phrase names the store's reason and changes nothing.
    c.watch("yuwp", phrasePath("workspace", "Yuwp"));
    await vi.waitFor(() => expect(c.page("yuwp")?.title).toBe("Edit Phrase"));
    expect(
      await c.act("yuwp", "save", { phrase: "x".repeat(257), list: "workspace" }),
    ).toMatchObject({ ok: false, message: "Dictionary phrase exceeds 256 UTF-8 bytes" });
    expect(await c.act("yuwp", "delete")).toMatchObject({ ok: true, nav: { kind: "pop" } });
    expect(listFor("w1")).toEqual(["kiwi", "Herdr"]);

    // Delete Workspace Phrases empties only this workspace's list.
    expect(await c.act("list", "forget")).toMatchObject({ ok: true });
    expect([listFor(null), listFor("w1")]).toEqual([["OppiCore", "kiwi"], []]);
    await vi.waitFor(() =>
      expect(titles(c.page("list"), "workspace")).toEqual(["No phrases yet."]),
    );
    c.ws.emit("close");
  });

  it("shows All Workspaces alone on the server and follows a change made elsewhere", async () => {
    provider = null;
    store.replace(null, store.get(null).revision, ["Oppi"]);
    const c = connect("server");
    c.watch("list", "list");
    await vi.waitFor(() => expect(titles(c.page("list"), "global")).toEqual(["Oppi"]));
    expect(c.page("list")?.sections.map((s) => s.id)).toEqual(["global", "note"]);

    // `oppi dictionary add` writes the same store; the open page reads it.
    store.addMany(null, ["Rex"]);
    await vi.waitFor(() => expect(titles(c.page("list"), "global")).toEqual(["Oppi", "Rex"]), {
      timeout: 3000,
    });

    // A phrase's page closes once its phrase is gone.
    c.watch("rex", phrasePath("global", "Rex"));
    await vi.waitFor(() => expect(c.page("rex")?.title).toBe("Edit Phrase"));
    store.remove(null, "Rex");
    await vi.waitFor(
      () => expect(c.ws.sent).toContainEqual({ type: "ended", watch: "rex", reason: "gone" }),
      { timeout: 3000 },
    );
    c.ws.emit("close");
  });
});
