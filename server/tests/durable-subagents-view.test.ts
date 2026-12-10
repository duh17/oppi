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
import type { ConversationId } from "@earendil-works/pi-durable";
import { SubagentDismissals, Subagents } from "../plugins/subagents/contract.js";
import type { Subagent } from "../plugins/subagents/subagents.js";
import {
  launchedSubagents,
  loadSubagents,
  STOP,
  subagentsPage,
  subagentsSummary,
  subagentsView,
} from "../plugins/subagents/view.js";
import { oppiHost } from "../src/durable-extension-api.js";
import {
  announceViewListings,
  CHAT_INDEX_ID,
  serveViewSessions,
  ViewError,
  type ViewSessionTarget,
} from "../src/plugin-views.js";
import { SCREEN_PAGE_MAX_BYTES } from "../src/plugin-screens.js";
import { SessionRuntimes } from "../src/runtime-router.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import { SERVER_FEATURE_DEFAULTS } from "../src/server-features.js";
import { SessionLifecycleService } from "../src/session-lifecycle-service.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import type { Session } from "../src/types.js";
import { featuresOn } from "./harness/durable-features.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { screensClient, type FakeScreensSocket } from "./harness/screens-client.js";
import { makeTempDir } from "./harness/temp-dir.js";

// The subagents view of a durable chat, drawn from the rows its watcher writes: the pill's words,
// the page's sections, and Stop, Dismiss and Clear Failed as the app sends them. The children are
// real child Sessions of real chats, answered by a scripted model.

beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);

type Row = Record<string, unknown> & {
  id: string;
  kind: string;
  title?: string;
  subtitle?: string;
  since?: number;
  link?: string;
  status?: { text: string; tone?: string };
  detail?: Row[];
  action?: { id: string; title?: string; confirm?: { title: string } };
  actions?: { id: string; title?: string; symbol?: string; values?: Record<string, string> }[];
};
type Page = {
  summary?: { status?: { text: string; tone?: string } };
  sections: { id: string; header?: string; collapsed?: boolean; rows: Row[] }[];
};

function child(id: string, state: Subagent["state"], overrides: Partial<Subagent> = {}): Subagent {
  return {
    id,
    title: id,
    subtitle: id.slice(0, 8),
    link: `oppi://session/${id}`,
    state,
    ...(state === "success" ? { finishedAt: 9_000 } : { since: 1_000 }),
    ...overrides,
  };
}

describe("the subagents page", () => {
  it("counts children that need you, work or failed in the pill, most urgent first", () => {
    const status = (rows: Subagent[]) => subagentsSummary(rows).status;
    expect(status([child("a", "running"), child("b", "running")])).toEqual({
      text: "2 working",
      tone: "accent",
    });
    expect(status([child("a", "warning")])).toEqual({ text: "1 needs you", tone: "warning" });
    expect(status([child("a", "warning"), child("b", "warning")])).toEqual({
      text: "2 need you",
      tone: "warning",
    });
    expect(status([child("a", "error")])).toEqual({ text: "1 failed", tone: "danger" });
    // The pill says the one most urgent thing; its subtitle counts every live child.
    const mixed = [
      child("a", "running"),
      child("b", "error"),
      child("c", "warning"),
      child("d", "running"),
      child("e", "success"),
    ];
    expect(status(mixed)).toEqual({ text: "1 failed", tone: "danger" });
    expect(subagentsSummary(mixed).subtitle).toBe("1 failed \u00b7 1 needs you \u00b7 2 working");
    expect(status(mixed.filter((row) => row.state !== "error"))).toEqual({
      text: "1 needs you",
      tone: "warning",
    });
    // Every live child counts, however many: the page lists them all.
    const ten = Array.from({ length: 10 }, (_, i) => child(`w${i}`, "running"));
    expect(status(ten)?.text).toBe("10 working");
    expect(subagentsSummary(ten).subtitle).toBe("10 working");
    // The pill counts the working run that started first.
    const running = [
      child("a", "running", { since: 5_000 }),
      child("b", "running", { since: 2_000 }),
    ];
    expect(subagentsSummary(running)).toMatchObject({ title: "Subagents", since: 2_000 });
    expect(subagentsSummary([child("a", "error")]).since).toBeUndefined();
  });

  it("shows a quiet N done pill with no status tint when every child has finished", () => {
    const done = [
      child("a", "success"),
      child("b", "success", { dismissed: true }),
      child("c", "success", { stopped: true }),
    ];
    expect(subagentsSummary(done)).toEqual({
      title: "Subagents",
      symbol: "person.2",
      status: { text: "3 done", tone: "secondary" },
    });
    expect(subagentsSummary([])).toEqual({
      title: "Subagents",
      symbol: "person.2",
    });
  });

  it("maps launched child sessions from program status and skips ids already in subagent rows", () => {
    const statuses = new Map([
      ["spawned-1", { state: "working" as const, message: "spawned", since: 1_000 }],
      ["lead-work", { state: "working" as const, message: "oppi-lead-1", since: 2_000 }],
      ["lead-compact", { state: "working" as const, message: "Compacting context", since: 2_500 }],
      ["lead-ask", { state: "blocked" as const, message: "Approve deploy?", since: 3_000 }],
      ["lead-err", { state: "error" as const, message: "Quota exceeded", since: 4_000 }],
      ["lead-done", { state: "done" as const, message: "oppi-lead-done", since: 5_000 }],
      ["lead-idle", { state: "idle" as const, since: 6_000 }],
    ]);
    const names = new Map<string, string | undefined>([
      ["spawned-1", "spawned"],
      ["lead-work", "oppi-lead-1"],
      ["lead-compact", "oppi-lead-2"],
      ["lead-ask", "oppi-lead-3"],
      ["lead-err", "oppi-lead-4"],
      ["lead-done", "oppi-lead-done"],
      ["lead-idle", "oppi-lead-idle"],
    ]);
    const rows = launchedSubagents(statuses, names, new Set(["spawned-1"]));
    expect(rows.map((r) => r.id)).not.toContain("spawned-1");
    expect(rows).toHaveLength(6);
    const byId = new Map(rows.map((r) => [r.id, r]));
    expect(byId.get("lead-work")).toEqual({
      id: "lead-work",
      title: "oppi-lead-1",
      subtitle: "leadwork",
      link: "oppi://session/lead-work",
      state: "running",
      since: 2_000,
    });
    expect(byId.get("lead-compact")).toMatchObject({
      title: "oppi-lead-2",
      state: "running",
      activity: "Compacting context",
      since: 2_500,
    });
    expect(byId.get("lead-ask")).toMatchObject({
      title: "oppi-lead-3",
      state: "warning",
      activity: "Approve deploy?",
      since: 3_000,
    });
    expect(byId.get("lead-err")).toMatchObject({
      title: "oppi-lead-4",
      state: "error",
      activity: "Quota exceeded",
      finishedAt: 4_000,
    });
    expect(byId.get("lead-done")).toMatchObject({
      title: "oppi-lead-done",
      state: "success",
      finishedAt: 5_000,
    });
    expect(byId.get("lead-idle")).toMatchObject({
      title: "oppi-lead-idle",
      state: "success",
      finishedAt: 6_000,
    });
  });

  it("lists Needs You, Working, and Recent folded, each row opening its child", () => {
    const rows = [
      child("work", "running", {
        activity: "Running bash",
        model: "faux/faux-1",
        answer: "The previous answer.",
        branch: "subagent/work",
        icon: { kind: "emoji", value: "\u{1F98A}" },
      }),
      child("ask", "warning", { activity: "Which file?" }),
      child("fail", "error", { activity: "Quota exceeded", finishedAt: 4_000, took: 3_000 }),
      child("done", "success", { answer: "All done." }),
      child("halted", "success", { stopped: true }),
    ];
    const page = subagentsPage({ rows }) as Page;
    expect(page.sections.map((s) => [s.header, s.collapsed ?? false])).toEqual([
      ["Needs You", false],
      ["Working", false],
      ["Recent", true],
    ]);
    const [needsYou, working, recent] = page.sections;
    // A failure is dismissed on its row; a question is stopped.
    // The row's swipe offers that action, with its values; there is no inline button.
    expect(needsYou!.rows.map((r) => [r.id, r.actions])).toEqual([
      ["ask", [{ id: STOP, values: { child: "ask" } }]],
      ["fail", [{ id: "dismiss", values: { child: "fail" } }]],
    ]);
    expect(needsYou!.rows.map((r) => r.action)).toEqual([undefined, undefined]);
    expect(needsYou!.rows[1]).toMatchObject({
      subtitle: "Quota exceeded",
      status: { text: "Failed \u00b7 took 3s", tone: "danger" },
    });
    // A failed run ended: it says how long it took, and nothing counts up. A question waits on.
    expect(needsYou!.rows[1]!.since).toBeUndefined();
    expect(needsYou!.rows[0]!.since).toBe(1_000);
    // One failure: no Clear Failed.
    expect(needsYou!.rows.some((r) => r.kind === "button")).toBe(false);
    // What the child is doing, how long, its state and model, its Stop swipe, and its link.
    expect(working!.rows[0]).toMatchObject({
      id: "work",
      title: "work",
      subtitle: "Running bash",
      status: { text: "Working \u00b7 faux-1", tone: "accent" },
      since: 1_000,
      link: "oppi://session/work",
      actions: [{ id: STOP, values: { child: "work" } }],
      // Its Agent's icon leads it; an app without icons draws the symbol.
      symbol: "person",
      icon: { kind: "emoji", value: "\u{1F98A}" },
    });
    expect(working!.rows[0]!.action).toBeUndefined();
    // A child spawned without a saved Agent's icon keeps the person.
    expect(needsYou!.rows[0]).toMatchObject({ symbol: "person" });
    expect(needsYou!.rows[0]!.icon).toBeUndefined();
    // Its detail: the answer, then the session id and branch, selectable to copy.
    expect(working!.rows[0]!.detail).toEqual([
      {
        kind: "markdown",
        id: "work.answer",
        markdown: "The previous answer.\n\n`faux/faux-1`",
      },
      {
        kind: "text",
        id: "work.session",
        text: "work",
        mono: true,
        selectable: true,
        style: "footnote",
      },
      {
        kind: "text",
        id: "work.branch",
        text: "subagent/work",
        mono: true,
        selectable: true,
        style: "footnote",
      },
    ]);
    // Finished: newest first, no button and no count.
    expect(recent!.rows.map((r) => [r.id, r.status?.text, r.action, r.actions, r.since])).toEqual([
      ["done", "Done", undefined, undefined, undefined],
      ["halted", "Stopped", undefined, undefined, undefined],
    ]);
    expect(recent!.rows[1]!.subtitle).toBe("Stopped");
  });

  it("offers Clear Failed once two children fail", () => {
    const page = subagentsPage({
      rows: [child("a", "error", { finishedAt: 1 }), child("b", "error", { finishedAt: 2 })],
    }) as Page;
    expect(page.sections[0]!.rows.at(-1)).toEqual({
      kind: "button",
      id: "clear-failed",
      action: "clear-failed",
    });
  });

  it("keeps a page of the most children and the longest answers under the page budget", () => {
    // Twelve children a section, each answer 1,500 characters of three bytes each.
    const long = "\u8a66".repeat(1_500);
    const rows = [
      ...Array.from({ length: 14 }, (_, i) => child(`fail-${i}`, "error", { answer: long })),
      ...Array.from({ length: 14 }, (_, i) =>
        child(`work-${i}`, "running", { answer: long, activity: "\u8a66".repeat(120) }),
      ),
      ...Array.from({ length: 30 }, (_, i) =>
        child(`done-${i}`, "success", { answer: long, finishedAt: i }),
      ),
    ];
    const page = subagentsPage({ rows, threadSessionId: "parent" }) as Page;
    expect(Buffer.byteLength(JSON.stringify(page))).toBeLessThanOrEqual(SCREEN_PAGE_MAX_BYTES);
    const listed = page.sections.flatMap((s) => s.rows.filter((r) => r.kind === "item"));
    // Twelve of each section, and the rest counted in a row that opens the thread.
    expect(listed.filter((r) => r.id.startsWith("fail-"))).toHaveLength(12);
    expect(listed.filter((r) => r.id.startsWith("work-"))).toHaveLength(12);
    expect(listed.filter((r) => r.id.startsWith("done-"))).toHaveLength(12);
    expect(listed.at(-1)).toMatchObject({
      id: "more",
      title: "22 more in Thread",
      link: "oppi://thread/parent",
    });
    // A page with room keeps each answer whole.
    const roomy = subagentsPage({ rows: [child("fail", "error", { answer: long })] }) as Page;
    expect(roomy.sections[0]!.rows[0]!.detail![0]).toMatchObject({ markdown: long });
  });
});

// ---------------------------------------------------------------------------------------------
// Real chats
// ---------------------------------------------------------------------------------------------

function textOf(message: Message | undefined): string {
  if (!message) return "";
  if (typeof message.content === "string") return message.content;
  return message.content.flatMap((part) => (part.type === "text" ? [part.text] : [])).join("");
}

/** Model calls parked until a test releases them, or the call is aborted. */
const parked: Array<() => void> = [];

/**
 * The parent spawns the children its prompt names (`Spawn work fail-1`), in the background. A
 * child whose name starts `fail` fails; any other works until released or stopped.
 */
const scripted: FauxResponseFactory = async (transcript, options) => {
  const last = transcript.messages.findLast((message) => message.role !== "system")!;
  const text = textOf(last);
  if (last.role === "toolResult" || text.includes("[session")) return fauxAssistantMessage("NOTED");
  if (text.startsWith("Spawn "))
    return fauxAssistantMessage(
      text
        .slice("Spawn ".length)
        .split(" ")
        .map((name) =>
          fauxToolCall("subagent", { action: "spawn", name, task: `CHILD_TASK ${name}` }),
        ),
      { stopReason: "toolUse" },
    );
  if (text.includes("CHILD_TASK fail"))
    return fauxAssistantMessage("", {
      stopReason: "error",
      errorMessage: "Bad request: the provider refused the tool schema",
    });
  await new Promise<void>((resolve) => {
    parked.push(resolve);
    options?.signal?.addEventListener("abort", () => resolve(), { once: true });
  });
  return fauxAssistantMessage("CHILD_DONE");
};

const managers: SessionManager[] = [];
const sockets: FakeScreensSocket[] = [];
const previousAgentDir = process.env.PI_CODING_AGENT_DIR;

beforeEach(() => {
  process.env.PI_CODING_AGENT_DIR = makeTempDir("oppi-subagents-view-agent-");
});
afterEach(async () => {
  for (const release of parked.splice(0)) release();
  for (const ws of sockets.splice(0)) ws.terminate();
  serveViewSessions(undefined);
  announceViewListings(undefined);
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
});

/** A server on `dir`: its sessions, the views' stream, and the owner's Stop as the server wires it. */
function serve(storage: Storage) {
  const manager = new SessionManager(storage);
  managers.push(manager);
  const lifecycle = new SessionLifecycleService({
    storage,
    sessions: manager,
    sessionRuntimes: new SessionRuntimes(storage, manager, {} as never),
    ensureSessionContextWindow: (session: Session) => session,
  });
  manager.ownerStop = async (sessionId) => {
    await lifecycle.stopSession(storage.getSession(sessionId)!);
  };
  serveViewSessions(manager.viewSessions());
  const screens = new ScreensStreamMux({
    views: () => manager.pluginViews(),
    features: () => SERVER_FEATURE_DEFAULTS,
    workspaceExists: () => true,
  });
  announceViewListings(() => screens.featuresChanged());
  return { manager, screens };
}

async function fixture() {
  const dir = makeTempDir("oppi-subagents-view-test-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider();
  faux.setResponses(Array.from({ length: 80 }, () => scripted));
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
  const storage = new Storage(dir);
  storage.mutateConfig(() => ({
    experimental: { serverDurable: true, durableExtensions: featuresOn() },
  }));
  const workspace = storage.createWorkspace({ name: "Subagents", hostMount: dir });
  let server = serve(storage);
  await server.manager.resumeDurableSessions();

  /** A durable chat in the workspace, started: its own Session and its own store. */
  const chat = async (name: string) => {
    const session = storage.createSession(name, "faux/faux-1");
    session.serverDurable = { storeId: session.id };
    session.workspaceId = workspace.id;
    storage.saveSession(session);
    await server.manager.startSession(session.id, workspace);
    const target = (): ViewSessionTarget => {
      const found = server.manager.viewSessions().find(session.id);
      if (!found || !("target" in found) || !found.target) throw new Error("no target");
      return found.target;
    };
    return {
      session,
      target,
      /** The children this chat spawned, by name, once each has its Session. */
      async children(): Promise<Record<string, { sessionId: string; conversationId: number }>> {
        const { conversation } = target();
        const doc = await conversation.snapshot(Subagents, conversation.conversationId, context);
        return Object.fromEntries(
          Object.entries(doc?.children ?? {}).flatMap(([childName, record]) =>
            record.sessionId
              ? [
                  [
                    childName,
                    { sessionId: record.sessionId, conversationId: record.conversationId },
                  ],
                ]
              : [],
          ),
        );
      },
      spawn: (names: string[]) => server.manager.sendPrompt(session.id, `Spawn ${names.join(" ")}`),
    };
  };
  return {
    storage,
    manager: () => server.manager,
    chat,
    app() {
      const client = screensClient(server.screens);
      sockets.push(client.ws);
      return client;
    },
    /** Close the server and serve the same data dir again. */
    async restart() {
      await Promise.all(managers.splice(0).map((manager) => manager.close()));
      serveViewSessions(undefined);
      server = serve(new Storage(dir));
      await server.manager.resumeDurableSessions();
    },
  };
}

type App = ReturnType<Awaited<ReturnType<typeof fixture>>["app"]>;

function watch(app: App, id: string, entry: string, session: Session) {
  app.send({ type: "watch", watch: id, entry, scope: `session:${session.id}`, page: "list", v: 1 });
}

/** The chat's pills as `title · status`. */
function pills(page: unknown): string[] {
  return ((page as Page | undefined)?.sections[0]?.rows ?? []).map((row) =>
    [row.title, row.status?.text].filter(Boolean).join(" \u00b7 "),
  );
}

function row(page: unknown, id: string): Row | undefined {
  return (page as Page | undefined)?.sections.flatMap((s) => s.rows).find((r) => r.id === id);
}

async function act(app: App, watchId: string, call: string, action: string, rowId?: string) {
  const seen = app.ws.sent.length;
  app.send({ type: "act", watch: watchId, call, action, ...(rowId ? { row: rowId } : {}) });
  return app.frame("result", seen);
}

describe("the subagents view of a chat", () => {
  it("counts its children in the pill, stops a working one after asking, and keeps failures cleared across a restart", async () => {
    const f = await fixture();
    const parent = await f.chat("Parent");
    await parent.spawn(["work", "fail-1", "fail-2"]);
    const app = f.app();
    watch(app, "i1", CHAT_INDEX_ID, parent.session);
    await vi.waitFor(
      () => expect(pills(app.replica("i1"))).toEqual(["Subagents \u00b7 2 failed"]),
      { timeout: 20_000 },
    );
    expect(row(app.replica("i1"), "subagents")?.status?.tone).toBe("danger");
    const { work, "fail-1": fail1, "fail-2": fail2 } = await parent.children();

    watch(app, "w1", "subagents", parent.session);
    await vi.waitFor(() => expect(row(app.replica("w1"), work!.sessionId)).toBeDefined());
    const page = app.replica("w1") as Page;
    expect(page.sections.map((s) => s.header)).toEqual(["Needs You", "Working"]);
    // The working child: its Stop, in its swipe only, asks first, and its row opens it.
    const stop = { id: STOP, title: "Stop", confirm: { title: "Stop this subagent?" } };
    expect(row(page, work!.sessionId)).toMatchObject({
      title: "work",
      link: `oppi://session/${work!.sessionId}`,
      since: expect.any(Number),
      actions: [{ ...stop, symbol: "stop", values: { child: work!.sessionId } }],
    });
    expect(row(page, work!.sessionId)?.action).toBeUndefined();
    // Both failures, each with Dismiss in its swipe only, and Clear Failed for both.
    expect(row(page, fail1!.sessionId)?.actions?.[0]?.id).toBe("dismiss");
    expect(row(page, fail2!.sessionId)?.actions?.[0]?.id).toBe("dismiss");
    expect(row(page, fail1!.sessionId)?.action).toBeUndefined();
    expect(row(page, fail2!.sessionId)?.action).toBeUndefined();
    expect(row(page, "clear-failed")).toMatchObject({ kind: "button", title: "Clear Failed" });

    expect(await act(app, "w1", "c1", "clear-failed")).toEqual({
      type: "result",
      call: "c1",
      ok: true,
    });
    await vi.waitFor(() =>
      expect(pills(app.replica("i1"))).toEqual(["Subagents \u00b7 1 working"]),
    );
    // Both dismissed on their own Sessions, which read idle; the view's old document stays empty.
    for (const failed of [fail1!, fail2!])
      expect(f.storage.getSession(failed.sessionId)?.programStatus?.state).toBe("idle");
    const { conversation } = parent.target();
    expect(
      (await conversation.snapshot(SubagentDismissals, conversation.conversationId, context))
        ?.dismissed ?? {},
    ).toEqual({});

    // Stop: the working child's Session stops, and with nothing live the pill stays quietly as
    // `3 done` with no status tint.
    expect(await act(app, "w1", "c2", STOP, work!.sessionId)).toEqual({
      type: "result",
      call: "c2",
      ok: true,
    });
    await vi.waitFor(() => expect(f.storage.getSession(work!.sessionId)?.status).toBe("stopped"), {
      timeout: 10_000,
    });
    await vi.waitFor(() => expect(pills(app.replica("i1"))).toEqual(["Subagents \u00b7 3 done"]), {
      timeout: 10_000,
    });
    expect(row(app.replica("i1"), "subagents")?.status).toEqual({
      text: "3 done",
      tone: "secondary",
    });
    expect(row(app.replica("i1"), "subagents")?.since).toBeUndefined();

    // After a restart the children's Sessions say the same: the failures stay dismissed and the
    // pill stays quietly at `3 done`.
    await f.restart();
    const after = await loadSubagents(parent.target().conversation, context);
    expect(after?.rows).toHaveLength(3);
    expect(after?.rows.filter((item) => item.state === "error")).toEqual([]);
    expect(subagentsSummary(after!.rows).status).toEqual({ text: "3 done", tone: "secondary" });
    for (const failed of [fail1!, fail2!]) {
      expect(f.storage.getSession(failed.sessionId)?.programStatus?.state).toBe("idle");
      expect(after?.rows.find((item) => item.id === failed.sessionId)).toMatchObject({
        state: "success",
        dismissed: true,
      });
    }
  }, 60_000);

  it("lists launched child sessions beside spawned ones without duplicates and counts them in the pill", async () => {
    const f = await fixture();
    const parent = await f.chat("Orchestrator");
    const app = f.app();
    watch(app, "i1", CHAT_INDEX_ID, parent.session);
    // A chat with no children has no pill.
    await vi.waitFor(() => expect(app.replica("i1")).toBeDefined());
    expect(pills(app.replica("i1"))).toEqual([]);
    expect(await loadSubagents(parent.target().conversation, context)).toBeUndefined();

    // A Session launched with this chat as its parent outside the `subagent` tool (e.g. `oppi agent launch`).
    const lead = f.storage.createSession("oppi-lead-2026-12-10", "faux/faux-1");
    lead.workspaceId = parent.session.workspaceId;
    lead.launch = {
      source: "agent",
      parentSessionId: parent.session.id,
      status: "launching",
      requestedAt: Date.now(),
    };
    lead.programStatus = {
      state: "working",
      message: "oppi-lead-2026-12-10",
      since: 2_000,
    };
    f.storage.saveSession(lead);
    f.manager().emit("program_status_change", lead);

    await vi.waitFor(
      () => expect(pills(app.replica("i1"))).toEqual(["Subagents \u00b7 1 working"]),
      { timeout: 10_000 },
    );
    expect(row(app.replica("i1"), "subagents")?.status).toEqual({
      text: "1 working",
      tone: "accent",
    });

    watch(app, "w1", "subagents", parent.session);
    await vi.waitFor(() => expect(row(app.replica("w1"), lead.id)).toBeDefined());
    expect(row(app.replica("w1"), lead.id)).toMatchObject({
      id: lead.id,
      title: "oppi-lead-2026-12-10",
      link: `oppi://session/${lead.id}`,
      status: { text: "Working", tone: "accent" },
      since: 2_000,
      actions: [{ id: STOP, values: { child: lead.id } }],
    });

    // Spawn a regular subagent child too: it is in both `oppi.subagents` and `childSessions`,
    // and must appear only once.
    await parent.spawn(["scout"]);
    await vi.waitFor(
      () => expect(pills(app.replica("i1"))).toEqual(["Subagents \u00b7 2 working"]),
      { timeout: 20_000 },
    );
    const { scout } = await parent.children();
    expect(scout).toBeDefined();

    // Release the spawned child so it finishes while the launched lead keeps working.
    for (const release of parked.splice(0)) release();
    await vi.waitFor(
      () => expect(pills(app.replica("i1"))).toEqual(["Subagents \u00b7 1 working"]),
      { timeout: 10_000 },
    );
    const state = (await loadSubagents(parent.target().conversation, context))!;
    expect(state.rows.map((r) => r.id).sort()).toEqual([lead.id, scout!.sessionId].sort());
    const page = subagentsPage(state) as Page;
    expect(page.sections.map((s) => [s.header, s.collapsed ?? false])).toEqual([
      ["Working", false],
      ["Recent", true],
    ]);
    expect(page.sections[0]!.rows.map((r) => r.id)).toEqual([lead.id]);
    expect(page.sections[1]!.rows.map((r) => r.id)).toEqual([scout!.sessionId]);

    // When the launched lead also finishes, the pill stays quietly as `2 done` with no status tint.
    const finishedLead: Session = {
      ...lead,
      programStatus: { state: "done", message: "oppi-lead-2026-12-10", since: 9_000 },
    };
    f.storage.saveSession(finishedLead);
    f.manager().emit("program_status_change", finishedLead);
    await vi.waitFor(() => expect(pills(app.replica("i1"))).toEqual(["Subagents \u00b7 2 done"]), {
      timeout: 10_000,
    });
    expect(row(app.replica("i1"), "subagents")?.status).toEqual({
      text: "2 done",
      tone: "secondary",
    });
    expect(row(app.replica("i1"), "subagents")?.since).toBeUndefined();
  }, 60_000);

  it("keeps two chats' children apart: Stop reaches only the chat's own child, though their conversation ids are the same", async () => {
    const f = await fixture();
    const a = await f.chat("Chat A");
    const b = await f.chat("Chat B");
    await Promise.all([a.spawn(["helper"]), b.spawn(["helper"])]);
    const app = f.app();
    // Each chat's pill, then its page, as the app opens it from the pill.
    watch(app, "ia", CHAT_INDEX_ID, a.session);
    watch(app, "ib", CHAT_INDEX_ID, b.session);
    await vi.waitFor(
      () => {
        expect(pills(app.replica("ia"))).toEqual(["Subagents \u00b7 1 working"]);
        expect(pills(app.replica("ib"))).toEqual(["Subagents \u00b7 1 working"]);
      },
      { timeout: 20_000 },
    );
    watch(app, "wa", "subagents", a.session);
    watch(app, "wb", "subagents", b.session);
    const childA = (await a.children()).helper!;
    const childB = (await b.children()).helper!;
    // Each chat's store numbers its own conversations: the two children share an id.
    expect(childA.conversationId).toBe(childB.conversationId as ConversationId);
    expect(childA.sessionId).not.toBe(childB.sessionId);
    await vi.waitFor(() => {
      expect(row(app.replica("wa"), childA.sessionId)?.status?.text).toMatch(/^Working/u);
      expect(row(app.replica("wb"), childB.sessionId)?.status?.text).toMatch(/^Working/u);
    });
    // Chat A's page lists only its own child.
    expect(row(app.replica("wa"), childB.sessionId)).toBeUndefined();

    // The host refuses another chat's child, and so does A's own Stop, even handed B's id.
    const targetA = a.target();
    expect(await oppiHost().stopSubagent(targetA.conversation, childB.sessionId, context)).toBe(
      false,
    );
    const stateA = (await loadSubagents(targetA.conversation, context))!;
    await expect(
      subagentsView.actions![STOP]!.run(
        { values: { child: childB.sessionId } },
        { at: { page: "list", target: targetA }, state: stateA },
        context,
      ),
    ).rejects.toBeInstanceOf(ViewError);

    expect(await act(app, "wa", "c1", STOP, childA.sessionId)).toEqual({
      type: "result",
      call: "c1",
      ok: true,
    });
    await vi.waitFor(() => expect(f.storage.getSession(childA.sessionId)?.status).toBe("stopped"), {
      timeout: 10_000,
    });
    await new Promise((resolve) => setTimeout(resolve, 1_000));
    expect(f.storage.getSession(childB.sessionId)?.status).not.toBe("stopped");
    expect(row(app.replica("wb"), childB.sessionId)?.status?.text).toMatch(/^Working/u);
  }, 60_000);
});
