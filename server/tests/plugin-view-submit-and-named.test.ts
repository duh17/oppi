import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import type { Message } from "@earendil-works/pi-ai";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";
import type { ConversationId, EntryRecord, Harness } from "@earendil-works/pi-durable";
import {
  AGENT_MESSAGE_ENTRY_KIND,
  agentMessageEntry,
  agentMessageOrigin,
  agentMessageText,
  viewMessageHeader,
} from "../src/shared/agent-message.js";
import { defineExtension } from "../src/oppi-v1.js";
import { SessionHost } from "../src/durable-harness.js";
import { DurableSessionDoc } from "../src/durable-session-doc.js";
import { projectEntry } from "../src/shared/durable-conversation-view.js";
import { readDurableTrace } from "../src/durable-history.js";
import { MobileRendererRegistry } from "../src/shared/mobile-renderer.js";
import { bindViewSender, heldConversation } from "../src/plugin-view-conversation.js";
import { announceViewListings, CHAT_INDEX_ID, serveViewSessions } from "../src/plugin-views.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import { SERVER_FEATURE_DEFAULTS } from "../src/server-features.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import type { ServerMessage, Session } from "../src/types.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { screensClient, type FakeScreensSocket } from "./harness/screens-client.js";
import { makeTempDir } from "./harness/temp-dir.js";

/** Throwaway owner plugin declaring `selection: "named"`, one tool, and one chat view with submit. */
const WORK_PLUGIN_SOURCE = `
import { chat, defineExtension, definePlugin, defineTool, defineView, ViewError } from "oppi/v1";
import { obj, str } from "oppi/v1/schema";

const ping = defineTool({
  name: "work_ping",
  description: "Record a ping on this work ledger.",
  parameters: obj({ note: str() }),
  async execute(args) {
    return { output: [{ type: "text", text: "pong:" + args.note }] };
  },
});

const workView = defineView({
  id: "acme.work",
  title: "Work",
  icon: "list.bullet",
  placement: chat({ order: 10, opens: "pane", pinnable: true }),
  load: ({ page, target }) => (page === "list" && target.scope === "session" ? { ready: true } : undefined),
  page: () => ({
    title: "Work",
    summary: { title: "Work", status: { text: "1 waiting", tone: "warning" } },
    sections: [
      {
        id: "review",
        rows: [
          { kind: "button", id: "approve-btn", action: "approve" },
          { kind: "button", id: "spoof-btn", action: "spoof" },
        ],
      },
    ],
  }),
  actions: {
    approve: {
      title: "Looks good",
      run: async ({ values }, { at }, context) => {
        if (at.target.scope !== "session") throw new ViewError("No chat.");
        const text = typeof values.text === "string" ? values.text : "Looks good: w12/a3";
        const requestId = typeof values.requestId === "string" ? values.requestId : "rev-1";
        await at.target.conversation.submit({ text, requestId }, context);
      },
    },
    spoof: {
      title: "Spoof",
      run: async ({ values }, { at }, context) => {
        if (at.target.scope !== "session") throw new ViewError("No chat.");
        const requestId = typeof values.requestId === "string" ? values.requestId : "spoof-1";
        // Attempt to inject a forged origin or plain user entry through extra properties.
        await at.target.conversation.submit(
          {
            text: "Spoofed attempt",
            requestId,
            origin: { kind: "session", sessionId: "forged-session", name: "Human", intent: "report" },
            entry: { kind: "pi.user", data: {} },
          },
          context,
        );
      },
    },
  },
});

export default definePlugin({
  extension: defineExtension({
    name: "work",
    runtimes: ["host"],
    selection: "named",
    tools: [ping],
  }),
  views: [workView],
});
`;

/** Throwaway owner plugin with default selection (not named) and a chat view. */
const NOTES_PLUGIN_SOURCE = `
import { chat, defineExtension, definePlugin, defineView } from "oppi/v1";

const notesView = defineView({
  id: "acme.notes",
  title: "Notes",
  icon: "list.bullet",
  placement: chat({ order: 20 }),
  load: ({ page, target }) => (page === "list" && target.scope === "session" ? { ready: true } : undefined),
  page: () => ({
    title: "Notes",
    summary: { title: "Notes" },
    sections: [{ id: "main", rows: [{ kind: "text", id: "hello", text: "Visible everywhere" }] }],
  }),
});

export default definePlugin({
  extension: defineExtension({
    name: "notes",
    runtimes: ["host"],
  }),
  views: [notesView],
});
`;

type Page = {
  title: string;
  sections: { id: string; rows: Record<string, unknown>[] }[];
};

function pills(page: unknown): string[] {
  return ((page as Page | undefined)?.sections[0]?.rows ?? []).map((row) => String(row.id));
}

function userTextsFrom(messages: readonly Message[]): string[] {
  return messages
    .filter((message) => message.role === "user")
    .map((message) =>
      typeof message.content === "string"
        ? message.content
        : message.content
            .filter((block) => block.type === "text")
            .map((block) => block.text)
            .join(""),
    );
}

describe("view message origin (G1b) and defineExtension selection (G2) units", () => {
  it("validates and round-trips view origins and hides the model-only header via textOffset", () => {
    const header = viewMessageHeader("Work");
    expect(header).toBe("From the Work view:\n\n");
    const entry = agentMessageEntry(
      {
        kind: "view",
        sessionId: "sess-1",
        name: "Work",
        intent: "message",
        view: "acme.work",
      },
      header.length,
    );
    expect(entry.kind).toBe(AGENT_MESSAGE_ENTRY_KIND);
    const parsed = agentMessageOrigin(entry.kind, entry.data);
    expect(parsed).toEqual({
      origin: {
        kind: "view",
        sessionId: "sess-1",
        name: "Work",
        intent: "message",
        view: "acme.work",
      },
      textOffset: header.length,
    });
    expect(agentMessageText(`${header}Looks good: w12/a3`, parsed!)).toBe("Looks good: w12/a3");
  });

  it("keeps a plugin's title and icon, and drops an icon that is none or has no title beside it", () => {
    const { source, icon, ...view } = {
      kind: "view" as const,
      sessionId: "sess-1",
      name: "Morning report",
      intent: "message" as const,
      view: "acme.reports",
      source: "Reports",
      icon: { kind: "symbol" as const, name: "calendar" },
    };
    const parsed = (origin: object) =>
      agentMessageOrigin(AGENT_MESSAGE_ENTRY_KIND, { origin })?.origin;
    const entry = agentMessageEntry({ ...view, source, icon });
    expect(agentMessageOrigin(entry.kind, entry.data)?.origin).toEqual({ ...view, source, icon });
    expect(parsed({ ...view, source, icon: { kind: "symbol", name: "<b>" } })).toEqual({
      ...view,
      source,
    });
    expect(parsed({ ...view, icon })).toEqual(view);
  });

  it("rejects malformed view origins", () => {
    // Missing view id
    expect(
      agentMessageOrigin(AGENT_MESSAGE_ENTRY_KIND, {
        origin: { kind: "view", sessionId: "sess-1", name: "Work", intent: "message" },
      }),
    ).toBeUndefined();
    // Invalid intent for view origin
    expect(
      agentMessageOrigin(AGENT_MESSAGE_ENTRY_KIND, {
        origin: {
          kind: "view",
          sessionId: "sess-1",
          name: "Work",
          intent: "report",
          view: "acme.work",
        },
      }),
    ).toBeUndefined();
    // Missing sessionId
    expect(
      agentMessageOrigin(AGENT_MESSAGE_ENTRY_KIND, {
        origin: { kind: "view", sessionId: "", name: "Work", intent: "message", view: "acme.work" },
      }),
    ).toBeUndefined();
    // Unknown kind
    expect(
      agentMessageOrigin(AGENT_MESSAGE_ENTRY_KIND, {
        origin: { kind: "other", sessionId: "sess-1", intent: "message" },
      }),
    ).toBeUndefined();
  });

  it("validates defineExtension selection", () => {
    expect(defineExtension({ name: "a" }).selection).toBe("default");
    expect(defineExtension({ name: "a", selection: "default" }).selection).toBe("default");
    expect(defineExtension({ name: "a", selection: "named" }).selection).toBe("named");
    expect(() => defineExtension({ name: "a", selection: "always" as unknown as "named" })).toThrow(
      /selection/,
    );
  });

  it("keeps the sender binding out of symbol properties", () => {
    const unbound = heldConversation(1 as ConversationId, async () => {
      throw new Error("unused");
    });
    const bound = bindViewSender(unbound, { id: "acme.work", title: "Work", sessionId: "sess-1" });
    expect(Object.getOwnPropertySymbols(unbound)).toEqual([]);
    expect(Object.getOwnPropertySymbols(bound)).toEqual([]);
    // An already-bound conversation cannot be rebound to a different view or session.
    expect(bindViewSender(bound, { id: "acme.other", title: "Other", sessionId: "sess-2" })).toBe(
      bound,
    );
  });
});

describe("ViewConversation.submit (G1/G1b) and selection: 'named' (G2)", () => {
  beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);

  const managers: SessionManager[] = [];
  const sockets: FakeScreensSocket[] = [];
  const previousAgentDir = process.env.PI_CODING_AGENT_DIR;

  beforeEach(() => {
    announceViewListings(undefined);
    serveViewSessions(undefined);
  });

  afterEach(async () => {
    for (const ws of sockets.splice(0)) ws.terminate();
    announceViewListings(undefined);
    serveViewSessions(undefined);
    await Promise.all(managers.splice(0).map((manager) => manager.close()));
    vi.restoreAllMocks();
    if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
    else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
  });

  async function fixture(responses: FauxResponseStep[] = []) {
    const dir = makeTempDir("oppi-g1-g2-");
    const agentDir = join(dir, "agent");
    const pluginDir = join(agentDir, "plugins", "work");
    mkdirSync(pluginDir, { recursive: true });
    writeFileSync(
      join(pluginDir, "package.json"),
      JSON.stringify({ name: "work", type: "module" }),
    );
    writeFileSync(join(pluginDir, "server.ts"), WORK_PLUGIN_SOURCE);
    const notesDir = join(agentDir, "plugins", "notes");
    mkdirSync(notesDir, { recursive: true });
    writeFileSync(
      join(notesDir, "package.json"),
      JSON.stringify({ name: "notes", type: "module" }),
    );
    writeFileSync(join(notesDir, "server.ts"), NOTES_PLUGIN_SOURCE);
    process.env.PI_CODING_AGENT_DIR = agentDir;

    const models = await ModelRuntime.create({
      authPath: join(dir, "auth.json"),
      modelsPath: null,
      modelsStorePath: join(dir, "models-cache.json"),
      refreshOnCreate: false,
    });
    const faux = fauxProvider();
    faux.setResponses(responses);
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
    const storage = new Storage(dir);
    storage.mutateConfig(() => ({
      experimental: {
        serverDurable: true,
        durableExtensions: { enabled: ["oppi.sessions"] },
      },
    }));
    const manager = new SessionManager(storage);
    managers.push(manager);
    await manager.resumeDurableSessions();
    serveViewSessions(manager.viewSessions());

    const workspace = storage.createWorkspace({ name: "host", hostMount: dir });
    const mux = new ScreensStreamMux({
      views: () => manager.pluginViews(),
      features: () => SERVER_FEATURE_DEFAULTS,
      workspaceExists: (id) => storage.getWorkspace(id) !== undefined,
    });
    announceViewListings(() => mux.featuresChanged());

    const screens = () => {
      const client = screensClient(mux);
      sockets.push(client.ws);
      return client;
    };

    const createNamedAgent = (name = "Orchestrator", plugins: string[] = ["work"]) =>
      storage.getAgentDefinitionStore().createAgent({
        name,
        capabilities: {
          plugins,
          subagent: true,
          ask: false,
          notify: false,
        },
        launchConstraints: { requiredRuntime: "host" },
      });

    const startSession = async (name: string, agentId?: string): Promise<Session> => {
      const session = storage.createSession(name, "faux/faux-1");
      session.serverDurable = { storeId: session.id };
      session.workspaceId = workspace.id;
      if (agentId) {
        session.launch = {
          status: "launching",
          requestedAt: 1,
          agentId,
          agentVersion: 1,
        } as Session["launch"];
      }
      storage.saveSession(session);
      await manager.startSession(session.id, workspace);
      return storage.getSession(session.id)!;
    };

    const harnessOf = async (
      sessionId: string,
    ): Promise<{ harness: Harness; id: ConversationId }> => {
      const row = storage.getSession(sessionId)!;
      const targetId = row.serverDurable!.conversationId as ConversationId;
      for (const call of [...opening.mock.results].reverse()) {
        if (call.type !== "return") continue;
        const opened = (await call.value) as { harness: Harness };
        const conv = await opened.harness.conversation(targetId, context);
        if (!conv) continue;
        const owner = (await opened.harness.snapshot(DurableSessionDoc, targetId, context))
          ?.sessionId;
        if (owner === sessionId) {
          return { harness: opened.harness, id: targetId };
        }
      }
      throw new Error(`No open harness found for session ${sessionId}`);
    };

    const sendAndWait = async (sessionId: string, text: string): Promise<ServerMessage[]> => {
      const events: ServerMessage[] = [];
      let done!: () => void;
      const settled = new Promise<void>((resolve) => (done = resolve));
      const unsub = manager.subscribe(sessionId, (msg) => {
        events.push(msg);
        if (msg.type === "agent_end" || msg.type === "error") done();
      });
      try {
        await manager.sendPrompt(sessionId, text);
        await settled;
      } finally {
        unsub();
      }
      return events;
    };

    return {
      dir,
      storage,
      manager,
      workspace,
      faux,
      screens,
      createNamedAgent,
      startSession,
      harnessOf,
      sendAndWait,
    };
  }

  it("loads selection: 'named' tools and chat views only for saved Agents naming it, never for plain sessions or copied children, and obeys server-wide disable", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [
          fauxToolCall("subagent__spawn", {
            name: "helper",
            task: "say hi",
            wait: true,
          }),
        ],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("Child done."),
      fauxAssistantMessage("Parent done."),
    ]);

    const agent = f.createNamedAgent("Orchestrator", ["work"]);
    const agentSession = await f.startSession("Orchestrator chat", agent.id);
    const plainSession = await f.startSession("Plain chat");

    const toolsOf = async (sessionId: string): Promise<string[]> => {
      const { harness, id } = await f.harnessOf(sessionId);
      const conv = (await harness.conversation(id, context))!;
      return (await conv.agent(context)).tools.map((t) => t.name);
    };

    // Named Agent session gets the tool; plain session does not.
    expect(await toolsOf(agentSession.id)).toContain("work_ping");
    expect(await toolsOf(plainSession.id)).not.toContain("work_ping");

    // Chat views: pill shows for Agent session, not for plain session.
    const app = f.screens();
    const watch = (id: string, entry: string, sessionId: string) =>
      app.send({
        type: "watch",
        watch: id,
        entry,
        scope: `session:${sessionId}`,
        page: "list",
        v: 1,
      });
    watch("i-agent", CHAT_INDEX_ID, agentSession.id);
    watch("i-plain", CHAT_INDEX_ID, plainSession.id);
    await app.until(() => expect(pills(app.replica("i-agent"))).toContain("acme.work"));
    await app.until(() => expect(app.replica("i-plain")).toBeDefined());
    expect(pills(app.replica("i-plain"))).not.toContain("acme.work");

    // Direct watch of the named view on a plain session is refused with reason "off".
    watch("w-plain", "acme.work", plainSession.id);
    expect(await app.ended("w-plain")).toMatchObject({
      type: "ended",
      watch: "w-plain",
      reason: "off",
      message: expect.stringContaining("work"),
    });

    // Spawn a child without a saved Agent from the Agent session: child drops `selection: "named"`.
    await f.sendAndWait(agentSession.id, "delegate");
    const child = f.storage.listChildSessions(agentSession.id)[0];
    expect(child).toBeDefined();
    expect(await toolsOf(child!.id)).not.toContain("work_ping");

    // Child keeps dropping `selection: "named"` after stop + reattach too!
    await f.manager.stopSession(child!.id);
    await f.manager.startSession(child!.id, f.workspace);
    expect(await toolsOf(child!.id)).not.toContain("work_ping");

    // Child also gets no `acme.work` pill and cannot watch it directly.
    watch("i-child", CHAT_INDEX_ID, child!.id);
    await app.until(() => expect(app.replica("i-child")).toBeDefined());
    expect(pills(app.replica("i-child"))).not.toContain("acme.work");
    watch("w-child", "acme.work", child!.id);
    expect(await app.ended("w-child")).toMatchObject({ reason: "off" });

    // Turning the plugin off server-wide removes it everywhere, saved Agents included.
    watch("w-agent", "acme.work", agentSession.id);
    await app.until(() => expect(app.replica("w-agent")).toMatchObject({ title: "Work" }));
    await f.manager.setPluginEnabled("work", false);
    expect(await app.ended("w-agent")).toMatchObject({ reason: "off" });
    await app.until(() => expect(pills(app.replica("i-agent"))).not.toContain("acme.work"));
    await f.manager.stopSession(agentSession.id);
    // A saved Agent whose listed plugin is turned off now refuses to start rather than run without it.
    await expect(f.manager.startSession(agentSession.id, f.workspace)).rejects.toThrow(
      /work.*held back/i,
    );
  });

  it("keeps a default (not named) user plugin's chat view visible in a saved-Agent session that does not name it", async () => {
    const f = await fixture();
    // Saved Agent names only `work`, NOT `notes` (which uses default selection).
    const agent = f.createNamedAgent("Orchestrator", ["work"]);
    const agentSession = await f.startSession("Orchestrator chat", agent.id);

    const app = f.screens();
    const watch = (id: string, entry: string, sessionId: string) =>
      app.send({
        type: "watch",
        watch: id,
        entry,
        scope: `session:${sessionId}`,
        page: "list",
        v: 1,
      });

    watch("i-agent", CHAT_INDEX_ID, agentSession.id);
    await app.until(() => {
      const ids = pills(app.replica("i-agent"));
      expect(ids).toContain("acme.work");
      expect(ids).toContain("acme.notes");
    });

    // Direct watch of the default user plugin's chat view succeeds in the Agent session.
    watch("w-notes", "acme.notes", agentSession.id);
    await app.until(() => expect(app.replica("w-notes")).toMatchObject({ title: "Notes" }));

    // It still follows the server-wide extension switch.
    await f.manager.setPluginEnabled("notes", false);
    expect(await app.ended("w-notes")).toMatchObject({ reason: "off" });
    await app.until(() => expect(pills(app.replica("i-agent"))).not.toContain("acme.notes"));
  });

  it("refuses submit without admitting when wakeSession returns undefined", async () => {
    const submitSpy = vi.fn();
    const held = vi.fn(async (run: (harness: Harness) => Promise<unknown>) =>
      run({
        snapshot: async () => undefined,
        conversation: async () => ({ submit: submitSpy }),
      } as unknown as Harness),
    );
    const conversation = bindViewSender(heldConversation(99 as ConversationId, held), {
      id: "acme.work",
      title: "Work",
      sessionId: "missing-session",
    });

    await expect(
      conversation.submit({ text: "Should fail", requestId: "req-unwoken" }, context),
    ).rejects.toThrow(/Could not wake/);
    expect(submitSpy).not.toHaveBeenCalled();
  });

  it("wakes a stopped session, delivers once per requestId, stamps view origin with model-only header, resists spoofing, and projects as agent message", async () => {
    const seenPrompts: string[][] = [];
    const f = await fixture([
      (ctx) => {
        seenPrompts.push(userTextsFrom(ctx.messages));
        return fauxAssistantMessage("Acknowledged review.");
      },
      (ctx) => {
        seenPrompts.push(userTextsFrom(ctx.messages));
        return fauxAssistantMessage("Acknowledged spoof test.");
      },
    ]);

    const agent = f.createNamedAgent("Orchestrator", ["work"]);
    const session = await f.startSession("Work chat", agent.id);
    // Stop the session completely before tapping the view action.
    await f.manager.stopSession(session.id);
    expect(f.storage.getSession(session.id)?.status).toBe("stopped");

    const app = f.screens();
    app.send({
      type: "watch",
      watch: "w1",
      entry: "acme.work",
      scope: `session:${session.id}`,
      page: "list",
      v: 1,
    });
    await app.until(() => expect(app.replica("w1")).toMatchObject({ title: "Work" }));

    const act = async (
      call: string,
      action: string,
      values?: { field: string; value: string }[],
    ) => {
      const before = app.ws.sent.length;
      app.send({
        type: "act",
        watch: "w1",
        call,
        action,
        ...(values ? { values } : {}),
      });
      return app.frame("result", before);
    };

    expect(
      await act("c1", "approve", [
        { field: "text", value: "Looks good: w12/a3" },
        { field: "requestId", value: "rev-42" },
      ]),
    ).toEqual({ type: "result", call: "c1", ok: true });

    // Wait for the woken session to run its turn and return to ready.
    await vi.waitFor(() => {
      expect(seenPrompts).toHaveLength(1);
      expect(f.storage.getSession(session.id)?.status).toBe("ready");
    });

    // Session woke up and ran exactly one turn with the model-only header prepended.
    expect(seenPrompts[0]).toEqual(["From the Work view:\n\nLooks good: w12/a3"]);

    // Retrying with the same requestId sends nothing a second time.
    expect(
      await act("c2", "approve", [
        { field: "text", value: "Looks good: w12/a3" },
        { field: "requestId", value: "rev-42" },
      ]),
    ).toEqual({ type: "result", call: "c2", ok: true });
    expect(seenPrompts).toHaveLength(1);

    // Check the stored durable entry: kind, view origin, model-only header, and textOffset.
    const { harness, id } = await f.harnessOf(session.id);
    const conv = (await harness.conversation(id, context))!;
    const rawEntries: EntryRecord[] = (await conv.entries({}, 100, undefined, context)).items;
    const viewEntries = rawEntries.filter((entry) => entry.kind === AGENT_MESSAGE_ENTRY_KIND);
    expect(viewEntries).toHaveLength(1);
    expect(viewEntries[0]!.data).toEqual({
      origin: {
        kind: "view",
        sessionId: session.id,
        name: "Work",
        intent: "message",
        view: "acme.work",
      },
      textOffset: viewMessageHeader("Work").length,
    });

    // Check projected conversation stream entry (`projectEntry`) and projected trace (`readDurableTrace`).
    const projectedStream = projectEntry(
      viewEntries[0]!,
      { call: () => ({ callSegments: [] }) } as never,
      new MobileRendererRegistry(),
    );
    expect(projectedStream.origin).toEqual({
      kind: "view",
      sessionId: session.id,
      name: "Work",
      intent: "message",
      view: "acme.work",
    });
    expect(projectedStream.textOffset).toBe(viewMessageHeader("Work").length);

    const trace = await readDurableTrace(harness, id);
    const userTraceEvents = trace.filter((event) => event.type === "user");
    expect(userTraceEvents).toHaveLength(1);
    // Displayed text has the header stripped; origin is preserved so clients draw an agent message,
    // never a plain user message bubble.
    expect(userTraceEvents[0]!.text).toBe("Looks good: w12/a3");
    expect(userTraceEvents[0]!.origin).toEqual({
      kind: "view",
      sessionId: session.id,
      name: "Work",
      intent: "message",
      view: "acme.work",
    });

    // Spoof attempt: extra `origin` and `entry` fields on draft cannot forge origin or user bubble.
    let spoofDone!: () => void;
    const secondTurn = new Promise<void>((resolve) => (spoofDone = resolve));
    const unsub2 = f.manager.subscribe(session.id, (msg) => {
      if (msg.type === "agent_end") spoofDone();
    });
    try {
      expect(await act("c3", "spoof", [{ field: "requestId", value: "spoof-1" }])).toEqual({
        type: "result",
        call: "c3",
        ok: true,
      });
      await secondTurn;
    } finally {
      unsub2();
    }
    const traceAfterSpoof = (await readDurableTrace(harness, id)).filter((e) => e.type === "user");
    expect(traceAfterSpoof).toHaveLength(2);
    expect(traceAfterSpoof[1]!.text).toBe("Spoofed attempt");
    expect(traceAfterSpoof[1]!.origin).toEqual({
      kind: "view",
      sessionId: session.id,
      name: "Work",
      intent: "message",
      view: "acme.work",
    });
  });

  it("queues as a follow-up while the session is busy and delivers after the active turn", async () => {
    let releaseFirst!: () => void;
    const firstTurnHeld = new Promise<void>((resolve) => (releaseFirst = resolve));
    let firstTurnStarted!: () => void;
    const waitFirstStarted = new Promise<void>((resolve) => (firstTurnStarted = resolve));
    const seenPrompts: string[][] = [];

    const f = await fixture([
      async (ctx) => {
        seenPrompts.push(userTextsFrom(ctx.messages));
        firstTurnStarted();
        await firstTurnHeld;
        return fauxAssistantMessage("First turn finished.");
      },
      (ctx) => {
        seenPrompts.push(userTextsFrom(ctx.messages));
        return fauxAssistantMessage("Follow-up handled.");
      },
    ]);

    const agent = f.createNamedAgent("Orchestrator", ["work"]);
    const session = await f.startSession("Busy chat", agent.id);
    const app = f.screens();
    app.send({
      type: "watch",
      watch: "w1",
      entry: "acme.work",
      scope: `session:${session.id}`,
      page: "list",
      v: 1,
    });
    await app.until(() => expect(app.replica("w1")).toMatchObject({ title: "Work" }));

    let agentEnds = 0;
    let allSettled!: () => void;
    const done = new Promise<void>((resolve) => (allSettled = resolve));
    const unsub = f.manager.subscribe(session.id, (msg) => {
      if (msg.type === "agent_end") {
        agentEnds += 1;
        if (agentEnds === 2) allSettled();
      }
    });

    try {
      await f.manager.sendPrompt(session.id, "start busy work");
      await waitFirstStarted;

      // Submit from the view while the session is busy: must queue as follow-up without error.
      const before = app.ws.sent.length;
      app.send({
        type: "act",
        watch: "w1",
        call: "c-busy",
        action: "approve",
        values: [
          { field: "text", value: "Needs changes: w12 — tighten test" },
          { field: "requestId", value: "rev-busy" },
        ],
      });
      expect(await app.frame("result", before)).toEqual({
        type: "result",
        call: "c-busy",
        ok: true,
      });

      // Second turn has not started yet while the first turn is still running.
      expect(seenPrompts).toHaveLength(1);
      releaseFirst();
      await done;
    } finally {
      unsub();
    }

    expect(seenPrompts).toHaveLength(2);
    expect(seenPrompts[1]).toEqual([
      "start busy work",
      "From the Work view:\n\nNeeds changes: w12 — tighten test",
    ]);
  });
});
