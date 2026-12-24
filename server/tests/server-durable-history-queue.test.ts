import { mkdirSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { fauxAssistantMessage } from "@earendil-works/pi-ai/providers/faux";
import {
  Harness,
  AgentDoc,
  UserEntry,
  CompactionEntry,
  InboxDoc,
  LiveDoc,
  defineDocFamily,
  type ConversationId,
} from "@earendil-works/pi-durable";
import { SdkBackend } from "../src/sdk-backend.js";
import { DurableBackend } from "../src/durable-backend.js";
import { Storage } from "../src/storage.js";
import { SessionManager } from "../src/sessions.js";
import { SessionRuntimes } from "../src/runtime-router.js";
import { DurableHarness, DurableRuntime, SessionHost } from "../src/durable-harness.js";
import { OppiAgentDoc } from "../src/durable-agent-doc.js";
import { SessionTraceService } from "../src/session-trace-service.js";
import { SessionStopCoordinator } from "../src/session-stop.js";
import {
  readDurableSearchTranscript,
  readDurableSessionEntries,
  readDurableTrace,
  readDurableTracePage,
} from "../src/durable-history.js";
import { projectEntry } from "../src/shared/durable-conversation-view.js";
import { MobileRendererRegistry } from "../src/shared/mobile-renderer.js";
import type { ChatAttachmentRef, PromptContextItem, Session } from "../src/types.js";
import { DurableAsk } from "../plugins/ask/server.js";
import { DurableInputCards } from "../src/durable-ui.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createSessionRoutes } from "../src/routes/sessions.js";
import type { RouteContext } from "../src/routes/types.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";
import { imageSize, pngFixture } from "./harness/image-fixtures.js";
import { IMAGE_MAX_EDGE } from "../src/coding-tools.js";
import {
  answer,
  attachHost,
  backend,
  compactionSettings,
  createDurableSession,
  fixture,
  installServerDurableHooks,
  managers,
  mockDurableOpen,
  observe,
  openHarness,
} from "./helpers/server-durable-harness.js";

installServerDurableHooks();

describe("server durable managed runtime: history, forks, and queue", () => {
  it("exports a durable session to Pi's HTML page with its turns and prompt", async () => {
    const f = await fixture([fauxAssistantMessage("EXPORT_ANSWER")]);
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    await answer(f, observed, "EXPORT_QUESTION");
    observed.unsubscribe();

    const active = (
      f.manager as unknown as {
        active: Map<string, { sdkBackend: { exportToHtml(path: string): Promise<string> } }>;
      }
    ).active.get(f.session.id)!;
    const out = join(f.dir, "export.html");
    expect(await active.sdkBackend.exportToHtml(out)).toBe(out);
    const encoded = /id="session-data"[^>]*>([^<]+)</.exec(readFileSync(out, "utf8"))?.[1];
    const data = JSON.parse(Buffer.from(encoded!.trim(), "base64").toString("utf8")) as {
      entries: Array<{ id: string; parentId: string | null; message?: { role: string } }>;
      leafId: string;
      systemPrompt: string;
      tools: Array<{ name: string }>;
    };
    expect(JSON.stringify(data.entries)).toContain("EXPORT_QUESTION");
    expect(JSON.stringify(data.entries)).toContain("EXPORT_ANSWER");
    expect(data.entries.map((entry) => entry.message?.role)).toEqual(["user", "assistant"]);
    expect(data.entries[1]).toMatchObject({ parentId: data.entries[0]!.id });
    expect(data.leafId).toBe(data.entries[1]!.id);
    expect(data.systemPrompt).toContain("<instructions>\nWorking directory: ");
    expect(data.tools.map((tool) => tool.name)).toContain("bash");

    // The phone's Share reaches the same exporter; a durable session has no Pi session file.
    await expect(
      f.manager.runCommand(f.session.id, { type: "share_session", action: "prepare" }),
    ).resolves.toMatchObject({ phase: "prepared", artifact: { format: "html" } });
  });

  it("keeps the sender's AI permissions out of everything that leaves the server", async () => {
    const f = await fixture([fauxAssistantMessage("FIRST_ANSWER"), fauxAssistantMessage("DONE")]);
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const sharing = { providers: [{ id: "faux" }, { id: "lab", hosts: ["private.example.net"] }] };
    const send = async (text: string, context?: PromptContextItem[]) => {
      const end = observed.next((message) => message.type === "agent_end");
      await f.manager.sendPrompt(f.session.id, text, { sharing, ...(context ? { context } : {}) });
      await end;
    };
    await send("PLAIN_MESSAGE");
    await send("COMMENTED_MESSAGE", [
      {
        source: "file",
        path: "notes.md",
        startLine: 1,
        endLine: 1,
        quote: "a",
        note: "MY_COMMENT",
      },
    ]);
    observed.unsubscribe();

    const { sdkBackend } = (
      f.manager as unknown as {
        active: Map<string, { sdkBackend: { exportToHtml(path: string): Promise<string> } }>;
      }
    ).active.get(f.session.id)!;
    const out = join(f.dir, "commented.html");
    await sdkBackend.exportToHtml(out);
    const html = readFileSync(out, "utf8");
    const encoded = /id="session-data"[^>]*>([^<]+)</.exec(html)?.[1];
    const exported = Buffer.from(encoded!.trim(), "base64").toString("utf8");
    expect(exported).toContain("COMMENTED_MESSAGE");
    expect(exported).toContain("MY_COMMENT");

    const { harness, id } = (await f.manager.durableAccess.withDurableConversation(
      f.session.id,
      async (harness, id) => ({ harness, id }),
    ))!;
    const conversation = (await harness.conversation(id, context))!;
    const { items } = await conversation.entries({}, 50, undefined, context);
    // The store keeps them, for the side models that read the message later.
    expect(JSON.stringify(items).split("private.example.net")).toHaveLength(3);
    const leaving = {
      page: html,
      export: exported,
      entries: await readDurableSessionEntries(harness, id),
      trace: await readDurableTrace(harness, id, "full"),
      tracePage: await readDurableTracePage(harness, id, {}),
      search: await readDurableSearchTranscript(harness, id),
      tree: await f.manager.runCommand(f.session.id, { type: "get_session_tree" }),
      stream: items.map((entry) =>
        projectEntry(entry, new MobileRendererRegistry(), { call: () => ({}) } as never),
      ),
      events: observed.messages,
    };
    for (const [name, value] of Object.entries(leaving))
      expect(JSON.stringify(value), name).not.toContain("private.example.net");
  });

  it("exports a compacted durable session without a made-up token count", async () => {
    const f = await fixture(
      [
        fauxAssistantMessage("Earlier context ".repeat(50)),
        fauxAssistantMessage("Latest context"),
        fauxAssistantMessage("## Goal\nPreserve names"),
      ],
      { settings: compactionSettings },
    );
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    await answer(f, observed, "first");
    await answer(f, observed, "second");
    await f.manager.runCommand(f.session.id, { type: "compact" });
    observed.unsubscribe();

    const active = (
      f.manager as unknown as {
        active: Map<string, { sdkBackend: { exportToHtml(path: string): Promise<string> } }>;
      }
    ).active.get(f.session.id)!;
    const out = join(f.dir, "compacted.html");
    await active.sdkBackend.exportToHtml(out);
    const encoded = /id="session-data"[^>]*>([^<]+)</.exec(readFileSync(out, "utf8"))?.[1];
    const entries = (
      JSON.parse(Buffer.from(encoded!.trim(), "base64").toString("utf8")) as {
        entries: Array<Record<string, unknown>>;
      }
    ).entries;
    // Pi's page formats `compaction.tokensBefore` as a number; durable never recorded one.
    expect(entries.some((entry) => entry.type === "compaction")).toBe(false);
    expect(entries).toContainEqual(
      expect.objectContaining({
        type: "custom_message",
        customType: "compaction",
        content: "## Goal\nPreserve names",
      }),
    );
    expect(JSON.stringify(entries)).toContain("Earlier context");
  });

  it("has nothing to export before the first turn", async () => {
    const f = await fixture([]);
    await f.manager.startSession(f.session.id, f.workspace);
    await expect(
      f.manager.runCommand(f.session.id, { type: "share_session", action: "prepare" }),
    ).rejects.toThrow("Nothing to export yet");
  });

  it("forks a durable session at a user message into an independent durable session that survives restart", async () => {
    const f = await fixture([
      fauxAssistantMessage("ANSWER_ONE"),
      fauxAssistantMessage("ANSWER_TWO"),
      fauxAssistantMessage("ANSWER_THREE"),
      fauxAssistantMessage("FORK_ANSWER"),
      fauxAssistantMessage("SOURCE_ANSWER"),
      fauxAssistantMessage("FRESH_FORK_ANSWER"),
      fauxAssistantMessage("RESUMED_FORK_ANSWER"),
    ]);
    await f.manager.startSession(f.session.id, f.workspace);
    await f.manager.runCommand(f.session.id, { type: "set_thinking_level", level: "high" });
    async function ask(manager: SessionManager, sessionId: string, text: string) {
      const observed = observe(manager, sessionId);
      const end = observed.next((message) => message.type === "agent_end");
      await manager.sendPrompt(sessionId, text);
      await end;
      observed.unsubscribe();
    }
    await ask(f.manager, f.session.id, "first question");
    await ask(f.manager, f.session.id, "second question");
    await ask(f.manager, f.session.id, "third question");

    // The ids the phone lists as fork points are the ids of the user rows in the trace.
    const { messages: forkPoints } = (await f.manager.runCommand(f.session.id, {
      type: "get_fork_messages",
    })) as { messages: Array<{ entryId: string; text: string }> };
    expect(forkPoints.map((point) => point.text)).toEqual([
      "first question",
      "second question",
      "third question",
    ]);
    const sourceTrace = (await f.manager.durableAccess.getServerDurableTrace(
      f.session.id,
      "full",
    ))!;
    expect(sourceTrace.filter((event) => event.type === "user").map((event) => event.id)).toEqual(
      forkPoints.map((point) => point.entryId),
    );
    const sourceConversation = f.storage.getSession(f.session.id)!.serverDurable!.conversationId!;
    const sourceBefore = JSON.stringify(sourceTrace);

    const dispatch = createSessionRoutes(
      {
        storage: f.storage,
        sessions: f.manager,
        sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
        ensureSessionContextWindow: (session: Session) => session,
      } as unknown as RouteContext,
      createRouteHelpers(),
    );
    async function fork(entryId: string) {
      const path = `/workspaces/${f.workspace.id}/sessions/${f.session.id}/fork`;
      const res = makeResponse();
      await dispatch({
        method: "POST",
        path,
        url: new URL(path, "http://localhost"),
        req: makeRequest({ entryId }),
        res: res as never,
      });
      return res;
    }
    expect((await fork("999999")).statusCode).toBe(404);
    expect((await fork("not-an-entry")).statusCode).toBe(404);

    // Like classic fork, the branch point is the entry before the chosen user message.
    const res = await fork(forkPoints[1]!.entryId);
    expect(res.statusCode).toBe(201);
    const forked = (JSON.parse(res.body) as { session: Session }).session;
    expect(forked).toMatchObject({
      name: "Fork: Durable proof",
      workspaceId: f.workspace.id,
      serverDurable: { conversationId: expect.any(Number) },
    });
    expect(forked.serverDurable!.conversationId).not.toBe(sourceConversation);
    expect(forked.piSessionFile).toBeUndefined();

    const forkTrace = async (manager: SessionManager) =>
      (await manager.durableAccess.getServerDurableTrace(forked.id, "full"))!
        .filter((event) => event.type === "user" || event.type === "assistant")
        .map((event) => `${event.type}:${event.text}`);
    expect(await forkTrace(f.manager)).toEqual(["user:first question", "assistant:ANSWER_ONE"]);

    await ask(f.manager, forked.id, "fork follow-up");
    expect(await forkTrace(f.manager)).toEqual([
      "user:first question",
      "assistant:ANSWER_ONE",
      "user:fork follow-up",
      "assistant:FORK_ANSWER",
    ]);
    // The source neither saw the fork's turn nor lost its own history, and still runs.
    expect(
      JSON.stringify(await f.manager.durableAccess.getServerDurableTrace(f.session.id, "full")),
    ).toBe(sourceBefore);
    await ask(f.manager, f.session.id, "source follow-up");
    expect(JSON.stringify(await forkTrace(f.manager))).not.toContain("source follow-up");

    // The first user message has no earlier entry: the fork starts empty but keeps the
    // source's agent and runtime.
    const freshRes = await fork(forkPoints[0]!.entryId);
    expect(freshRes.statusCode).toBe(201);
    const fresh = (JSON.parse(freshRes.body) as { session: Session }).session;
    expect(
      (await f.manager.durableAccess.getServerDurableTrace(fresh.id, "full"))!.filter(
        (e) => e.type === "user" || e.type === "assistant",
      ),
    ).toEqual([]);
    const durable = await (f.manager as unknown as { durableHarness: Promise<DurableHarness> })
      .durableHarness;
    const { harness: live } = await (
      await durable.openHost(fresh.serverDurable?.storeId ?? f.session.id, { cwd: f.dir })
    ).open();
    const stored = async (id: number) => ({
      agent: await live.snapshot(AgentDoc, id as ConversationId, context),
      runtime: await live.snapshot(DurableRuntime, id as ConversationId, context),
    });
    const freshState = await stored(fresh.serverDurable!.conversationId!);
    expect(freshState.agent).toMatchObject({
      model: { provider: "faux", modelId: "faux-1" },
      thinkingLevel: "high",
      cwd: expect.any(String),
    });
    // Attaching rewrites the extension selection as an `{ add }` edit, so compare the rest.
    const { model, thinkingLevel, cwd, instructions } = (await stored(sourceConversation)).agent!;
    expect(freshState.agent).toMatchObject({
      model,
      thinkingLevel,
      cwd,
      ...(instructions !== undefined ? { instructions } : {}),
    });
    expect(freshState.runtime).toEqual({ kind: "host" });
    await ask(f.manager, fresh.id, "fresh question");
    expect(
      (await f.manager.durableAccess.getServerDurableTrace(fresh.id, "full"))!
        .filter((e) => e.type === "user" || e.type === "assistant")
        .map((e) => `${e.type}:${e.text}`),
    ).toEqual(["user:fresh question", "assistant:FRESH_FORK_ANSWER"]);

    // A new server process attaches the same forked conversation from storage.
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const restarted = new SessionManager(f.storage);
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    await restarted.startSession(forked.id, f.workspace);
    expect(await forkTrace(restarted)).toHaveLength(4);
    await ask(restarted, forked.id, "after restart");
    expect((await forkTrace(restarted)).slice(-2)).toEqual([
      "user:after restart",
      "assistant:RESUMED_FORK_ANSWER",
    ]);
  }, 20_000);

  it("keeps runtime and agent on both fork shapes", async () => {
    const f = await fixture([]);
    const runtime = new DurableHarness(f.dir);
    const harness = await openHarness(f.dir, f.models);
    const owner = await attachHost(runtime, harness, f.models, f.session.id);
    const source = await harness.createConversation(
      {
        ownership: { kind: "ownerless" },
        agent: {
          model: { provider: "faux", modelId: "faux-1" },
          thinkingLevel: "high",
          cwd: f.dir,
        },
        init: async (tx, id) => {
          const runtime = await tx.doc(DurableRuntime, id);
          runtime.kind = "sandbox";
          runtime.workspaceId = "workspace-1";
          // The Agent setup the source launched with: Extensions, MCP off, no project context.
          Object.assign(await tx.doc(OppiAgentDoc, id), {
            spawn: false,
            grant: false,
            extensions: { packages: ["pkg"], mcp: false },
            projectContext: false,
          });
        },
      },
      context,
    );
    const [first, second] = await source.commit(
      async (tx) => [
        await tx.appendEntry(UserEntry, source.id, {
          model: [{ role: "user", content: "one", timestamp: 1 }],
        }),
        await tx.appendEntry(UserEntry, source.id, {
          model: [{ role: "user", content: "two", timestamp: 2 }],
        }),
      ],
      context,
    );
    const sandbox = { kind: "sandbox", workspaceId: "workspace-1" };
    const history = async (id: ConversationId) =>
      (await (await harness.conversation(id, context))!.entries({}, 10, undefined, context)).items;

    // Mid-transcript: the fork ends before the chosen user message.
    const midId = (await owner.forkConversation(source.id, second!.id))!;
    expect((await history(midId)).map((entry) => entry.id)).toEqual([first!.id]);
    expect(await harness.snapshot(DurableRuntime, midId, context)).toEqual(sandbox);

    // First message: nothing earlier, so a fresh conversation with the source's stored agent.
    const freshId = (await owner.forkConversation(source.id, first!.id))!;
    expect(await history(freshId)).toEqual([]);
    expect(await harness.snapshot(DurableRuntime, freshId, context)).toEqual(sandbox);
    expect(await harness.snapshot(AgentDoc, freshId, context)).toEqual(
      await harness.snapshot(AgentDoc, source.id, context),
    );
    expect(await harness.snapshot(AgentDoc, freshId, context)).toMatchObject({
      thinkingLevel: "high",
      cwd: f.dir,
    });
    // Both shapes launch as the source: the saved Agent setup is not dropped at the first message.
    const launched = await harness.snapshot(OppiAgentDoc, source.id, context);
    expect(launched).toMatchObject({ extensions: { mcp: false }, projectContext: false });
    expect(await harness.snapshot(OppiAgentDoc, midId, context)).toEqual(launched);
    expect(await harness.snapshot(OppiAgentDoc, freshId, context)).toEqual(launched);
  });

  it("forks at a compaction entry by keeping the summary, not the compacted transcript", async () => {
    const f = await fixture([]);
    const runtime = new DurableHarness(f.dir);
    const harness = await openHarness(f.dir, f.models);
    const owner = await attachHost(runtime, harness, f.models, f.session.id);
    const source = await harness.createConversation({ ownership: { kind: "ownerless" } }, context);
    const [first, second] = await source.commit(
      async (tx) => [
        await tx.appendEntry(UserEntry, source.id, {
          model: [{ role: "user", content: "old question", timestamp: 1 }],
        }),
        await tx.appendEntry(UserEntry, source.id, {
          model: [{ role: "user", content: "kept question", timestamp: 2 }],
        }),
      ],
      context,
    );
    const [compaction] = await source.commit(
      async (tx) => [
        await tx.appendEntry(CompactionEntry, source.id, {
          head: second!.id,
          model: [
            {
              role: "user",
              content: [{ type: "text", text: "<summary>\nOLD_SUMMARY\n</summary>" }],
              timestamp: 3,
            },
          ],
          data: { reason: "manual" },
        }),
      ],
      context,
    );
    const history = async (id: ConversationId) =>
      (await (await harness.conversation(id, context))!.entries({}, 10, undefined, context)).items;

    // The compaction summary is user-role but not a user message: the branch includes it.
    const forkId = (await owner.forkConversation(source.id, compaction!.id))!;
    expect((await history(forkId)).map((entry) => entry.id)).toEqual([
      compaction!.id,
      second!.id,
      first!.id,
    ]);
    // A real user message after it still branches before itself.
    const [after] = await source.commit(
      async (tx) => [
        await tx.appendEntry(UserEntry, source.id, {
          model: [{ role: "user", content: "after", timestamp: 4 }],
        }),
      ],
      context,
    );
    const afterId = (await owner.forkConversation(source.id, after!.id))!;
    expect((await history(afterId))[0]!.id).toBe(compaction!.id);
  });

  it("lists exactly the trace user rows as fork points, including media-only messages", async () => {
    const f = await fixture([]);
    const harness = await openHarness(f.dir, f.models);
    mockDurableOpen(harness, f.models);
    await f.manager.startSession(f.session.id, f.workspace);
    const conversationId = f.storage.getSession(f.session.id)!.serverDurable!
      .conversationId as ConversationId;
    const source = (await harness.conversation(conversationId, context))!;
    const bytes = "QUJD".repeat(1024);
    const [typed] = await source.commit(
      async (tx) => [
        await tx.appendEntry(UserEntry, conversationId, {
          model: [{ role: "user", content: "typed", timestamp: 1 }],
        }),
        await tx.appendEntry(UserEntry, conversationId, {
          model: [
            {
              role: "user",
              content: [{ type: "image", data: bytes, mimeType: "image/png" }],
              timestamp: 2,
            },
          ],
        }),
      ],
      context,
    );
    await source.commit(
      async (tx) => [
        await tx.appendEntry(CompactionEntry, conversationId, {
          head: typed!.id,
          model: [
            {
              role: "user",
              content: [{ type: "text", text: "<summary>\nS\n</summary>" }],
              timestamp: 3,
            },
          ],
          data: { reason: "manual" },
        }),
      ],
      context,
    );

    const { messages: points } = (await f.manager.runCommand(f.session.id, {
      type: "get_fork_messages",
    })) as { messages: Array<{ entryId: string; text: string }> };
    const userRows = (await f.manager.durableAccess.getServerDurableTrace(
      f.session.id,
      "full",
    ))!.filter((event) => event.type === "user");
    expect(points.map((point) => point.entryId)).toEqual(userRows.map((event) => event.id));
    expect(points.map((point) => point.text)).toEqual(["typed", "[Image]"]);
    expect(JSON.stringify(points)).not.toContain(bytes);

    // Each listed point forks: the image-only message branches before itself.
    const forkId = await f.manager.durableAccess.forkServerDurableConversation(
      f.session.id,
      points[1]!.entryId,
    );
    expect(forkId).toBeDefined();
    const fork = (await harness.conversation(forkId!, context))!;
    expect((await fork.entries({}, 10, undefined, context)).items.map((e) => e.id)).toEqual([
      Number(points[0]!.entryId),
    ]);
  });

  it.each(["follow_up", "prompt followUp"] as const)(
    "publishes durable queue_item_started by submission identity without text reconciliation (%s)",
    async (send) => {
      const f = await fixture(
        [
          fauxAssistantMessage(
            "A long streaming answer leaves time for deterministic native queue admission.",
          ),
          fauxAssistantMessage("Answered the queued input."),
        ],
        { slow: true },
      );
      const harness = await openHarness(f.dir, f.models);
      mockDurableOpen(harness, f.models);
      await f.manager.startSession(f.session.id, f.workspace);
      const projection = observe(f.manager, f.session.id);
      await f.manager.sendPrompt(f.session.id, "start");
      const started = projection.next((message) => message.type === "queue_item_started");
      // The session's message count right before, and right at, the placement broadcast.
      const countNow = () => f.manager.getActiveSession(f.session.id)!.messageCount;
      let countBefore = countNow();
      let placementCountDelta: number | undefined;
      const unsubscribeCount = f.manager.subscribe(f.session.id, (message) => {
        if (message.type === "queue_item_started" && placementCountDelta === undefined)
          placementCountDelta = countNow() - countBefore;
        countBefore = countNow();
      });
      if (send === "follow_up") {
        await f.manager.sendFollowUp(f.session.id, "same", { clientTurnId: "queued-delivery" });
      } else {
        await f.manager.sendPrompt(f.session.id, "same", {
          clientTurnId: "queued-delivery",
          streamingBehavior: "followUp",
        });
      }
      const queue = await f.manager.getMessageQueue(f.session.id);
      expect(queue.followUp).toHaveLength(1);
      const event = await started;
      unsubscribeCount();
      // Counted as the session's message once, when it is placed.
      expect(placementCountDelta).toBe(1);
      expect(f.manager.getActiveSession(f.session.id)!.lastMessage).toBe("same");
      expect(event).toMatchObject({
        type: "queue_item_started",
        kind: "follow_up",
        item: queue.followUp[0],
      });
      expect(event.type === "queue_item_started" && event.queueVersion).toBeGreaterThan(
        queue.version,
      );
      projection.unsubscribe();
    },
  );

  it("removes identical-text durable submissions independently and restores raw attachment metadata", async () => {
    const f = await fixture(
      [fauxAssistantMessage("A long streaming answer leaves the queue pending.")],
      { slow: true },
    );
    const harness = await openHarness(f.dir, f.models);
    mockDurableOpen(harness, f.models);
    const creating = vi.spyOn(harness, "createConversation");
    await f.manager.startSession(f.session.id, f.workspace);
    const conversation = await creating.mock.results[0]!.value;
    writeFileSync(join(f.dir, "notes.txt"), "note");
    const attachment: ChatAttachmentRef = {
      type: "attachment",
      id: "notes",
      source: "workspace",
      name: "notes.txt",
      mimeType: "text/plain",
      sizeBytes: 4,
      workspacePath: "notes.txt",
    };
    const projection = observe(f.manager, f.session.id);
    const started = projection.next((message) => message.type === "text_delta");
    await f.manager.sendPrompt(f.session.id, "Stream");
    await started;
    await f.manager.sendFollowUp(f.session.id, "same", { clientTurnId: "one" });
    await f.manager.sendFollowUp(f.session.id, "same", {
      clientTurnId: "two",
      attachments: [attachment],
    });
    const before = await f.manager.getMessageQueue(f.session.id);
    const inbox = await harness.snapshot(InboxDoc, conversation.id, context);
    expect(before.followUp.map((item) => item.id)).toEqual(
      inbox!.items.filter((item) => item.mode === "followUp").map((item) => String(item.id)),
    );
    expect(before.followUp.map((item) => item.message)).toEqual(["same", "same"]);
    expect(before.followUp[1]!.attachments).toEqual([attachment]);
    const receipt = await harness.submission(Number(before.followUp[0]!.id) as never, context);
    const waiting = receipt!.wait(context);
    const removed = await f.manager.removeQueuedMessage(f.session.id, before.followUp[0]!.id);
    expect(removed.followUp.map((item) => item.id)).toEqual([before.followUp[1]!.id]);
    expect(await waiting).toMatchObject({ status: "unanswered", reason: "aborted" });
    const taken = await f.manager.takeMessageQueue(f.session.id);
    expect(taken.followUp).toEqual([before.followUp[1]]);
    expect(await f.manager.getMessageQueue(f.session.id)).toMatchObject({
      steering: [],
      followUp: [],
    });
    await f.manager.sendAbort(f.session.id);
    projection.unsubscribe();
  });

  it("never lists a report admitted after a queue read's card transaction", async () => {
    const f = await fixture([]);
    const harness = await openHarness(f.dir, f.models);
    const b = await backend(harness, f.models, f.session, f.dir);
    const native = (
      b as unknown as { conversation: Awaited<ReturnType<typeof harness.conversation>> }
    ).conversation!;
    vi.spyOn(harness, "conversation").mockResolvedValue(native);
    const commit = native.commit.bind(native);
    const one = await commit(async (tx) => {
      await tx.doc(DurableInputCards, native.id);
      const submission = await tx.createSubmission({
        conversationId: native.id,
        type: "input",
        status: "queued",
      });
      (await tx.doc(InboxDoc, native.id)).items.push({
        id: submission.id,
        mode: "followUp",
        content: "user input",
      });
      return submission.id;
    }, context);
    let admitReport = true;
    const afterRead = async () => {
      if (!admitReport) return;
      admitReport = false;
      // Deterministic barrier: publication is between the committed card read
      // and its caller continuing. No sleeps or scheduler timing assumptions.
      await commit(async (tx) => {
        const report = await tx.createSubmission({
          conversationId: native.id,
          type: "input",
          status: "queued",
          requestId: "background-job:race",
        });
        (await tx.doc(DurableInputCards, native.id)).requests["background-job:race"] = {
          title: "Background result",
          body: "done",
          at: 1,
        };
        (await tx.doc(InboxDoc, native.id)).items.push({
          id: report.id,
          mode: "followUp",
          content: "internal report",
        });
      }, context);
    };
    // Cover both the former harness-only card read and the atomic conversation
    // read: the new code must return its detached inbox, not a later view.
    const harnessCommit = harness.commit.bind(harness);
    vi.spyOn(harness, "commit").mockImplementation(async (change, ctx) => {
      const result = await harnessCommit(change, ctx);
      await afterRead();
      return result;
    });
    vi.spyOn(native, "commit").mockImplementation(async (change, ctx) => {
      const result = await commit(change, ctx);
      await afterRead();
      return result;
    });
    const queue = await b.nativeMessageQueue();
    expect(admitReport).toBe(false);
    expect((await harness.snapshot(InboxDoc, native.id, context))!.items).toHaveLength(2);
    expect(queue.followUp.map((item) => item.id)).toEqual([String(one)]);
    expect((await b.nativeMessageQueue()).followUp).toEqual(queue.followUp);
    await b.dispose();
  });

  it("versions a queue read below a placement that commits during its display reads", async () => {
    const f = await fixture([]);
    const harness = await openHarness(f.dir, f.models);
    const b = await backend(harness, f.models, f.session, f.dir);
    const native = (
      b as unknown as { conversation: Awaited<ReturnType<typeof harness.conversation>> }
    ).conversation!;
    const queued = await native.commit(async (tx) => {
      const submission = await tx.createSubmission({
        conversationId: native.id,
        type: "input",
        status: "queued",
      });
      (await tx.doc(InboxDoc, native.id)).items.push({
        id: submission.id,
        mode: "followUp",
        content: "queued then placed",
      });
      return submission.id;
    }, context);
    // The run places the item while the first read resolves its display, and a newer queue
    // read (as the placement's own update does) versions the emptied inbox.
    const submission = harness.submission.bind(harness);
    let newer: Awaited<ReturnType<typeof b.nativeMessageQueue>> | undefined;
    vi.spyOn(harness, "submission").mockImplementation(async (id, ctx) => {
      if (!newer) {
        await native.commit(async (tx) => {
          const entry = await tx.appendEntry(native.id, {
            kind: "pi.user",
            model: [{ role: "user", content: "queued then placed", timestamp: 1 }],
          });
          tx.placeSubmission(queued, entry.id);
          const inbox = await tx.doc(InboxDoc, native.id);
          inbox.items.splice(
            inbox.items.findIndex((item) => item.id === queued),
            1,
          );
        }, context);
        newer = await b.nativeMessageQueue();
      }
      return submission(id, ctx);
    });
    const stale = await b.nativeMessageQueue();
    expect(stale.followUp.map((item) => item.id)).toEqual([String(queued)]);
    expect(newer?.followUp).toEqual([]);
    expect(stale.version).toBeLessThan(newer!.version);
    await b.dispose();
  });

  it("preserves generated input cards during Remove and take, and omits placement that wins the withdrawal race", async () => {
    const f = await fixture([]);
    const harness = await openHarness(f.dir, f.models);
    const b = await backend(harness, f.models, f.session, f.dir);
    const conversation = (await harness.conversation(
      f.session.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    vi.spyOn(harness, "conversation").mockResolvedValue(
      (b as unknown as { conversation: typeof conversation }).conversation,
    );
    const ids = await conversation.commit(async (tx) => {
      const one = await tx.createSubmission({
        conversationId: conversation.id,
        type: "input",
        status: "queued",
      });
      const two = await tx.createSubmission({
        conversationId: conversation.id,
        type: "input",
        status: "queued",
      });
      const report = await tx.createSubmission({
        conversationId: conversation.id,
        type: "input",
        status: "queued",
        requestId: "background-job:test",
      });
      const cards = await tx.doc(DurableInputCards, conversation.id);
      cards.requests["background-job:test"] = { title: "Background result", body: "done", at: 1 };
      const inbox = await tx.doc(InboxDoc, conversation.id);
      inbox.items.push(
        { id: one.id, mode: "steer", content: "one" },
        { id: two.id, mode: "followUp", content: "two" },
        { id: report.id, mode: "followUp", content: "generated report" },
      );
      return { one: one.id, two: two.id, report: report.id };
    }, context);
    await b.withRuntimeLifecycleTransaction("remove", (permit) =>
      b.withdrawNativeQueue(String(ids.one), permit),
    );
    expect(
      (await harness.submission(ids.report, context)) &&
        (await (await harness.submission(ids.report, context))!.status(context)),
    ).toMatchObject({ status: "queued" });
    const native = (b as unknown as { conversation: typeof conversation }).conversation;
    const commit = native.commit.bind(native);
    let intercept = true;
    vi.spyOn(native, "commit").mockImplementation(async (change, ctx) => {
      if (intercept) {
        intercept = false;
        await commit(async (tx) => {
          const entry = await tx.appendEntry(conversation.id, {
            kind: "pi.user",
            model: [{ role: "user", content: "two", timestamp: 1 }],
          });
          tx.placeSubmission(ids.two, entry.id);
          const inbox = await tx.doc(InboxDoc, conversation.id);
          inbox.items.splice(
            inbox.items.findIndex((item) => item.id === ids.two),
            1,
          );
        }, ctx);
      }
      return commit(change, ctx);
    });
    const taken = await b.withRuntimeLifecycleTransaction("take", (permit) =>
      b.withdrawNativeQueue(undefined, permit),
    );
    expect(taken).toMatchObject({ steering: [], followUp: [] });
    expect(
      (await harness.snapshot(InboxDoc, conversation.id, context))!.items.map((item) => item.id),
    ).toEqual([ids.report]);
    expect(await (await harness.submission(ids.two, context))!.status(context)).toMatchObject({
      status: "placed",
    });
    await b.detachForRestart();
  });

  it("reopens durable queue attachment metadata from SQLite without an Oppi queue copy", async () => {
    const f = await fixture([]);
    let harness = await openHarness(f.dir, f.models);
    let b = await backend(harness, f.models, f.session, f.dir);
    const conversation = (await harness.conversation(
      f.session.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    // A parked run keeps admission queued without starting a provider request.
    await conversation.commit(async (tx) => {
      (await tx.doc(LiveDoc, conversation.id)).run = {
        taskId: 999 as never,
        inputs: [998 as never],
        turns: 0,
      };
    }, context);
    const attachment: ChatAttachmentRef = {
      type: "attachment",
      id: "a",
      source: "workspace",
      name: "notes.txt",
      mimeType: "text/plain",
      sizeBytes: 4,
      workspacePath: "notes.txt",
    };
    await b.prompt("materialized bytes", {
      streamingBehavior: "followUp",
      clientTurnId: "reload-metadata",
      queueDisplay: { message: "raw composer", attachments: [attachment] },
    });
    const before = await b.nativeMessageQueue();
    expect(before.followUp[0]).toMatchObject({
      message: "raw composer",
      attachments: [attachment],
    });
    await b.detachForRestart();
    await harness.close(context);
    harness = await openHarness(f.dir, f.models);
    b = await backend(harness, f.models, f.session, f.dir);
    expect((await b.nativeMessageQueue()).followUp).toEqual(before.followUp);
    const taken = await b.withRuntimeLifecycleTransaction("take", (permit) =>
      b.withdrawNativeQueue(undefined, permit),
    );
    expect(taken.followUp).toEqual(before.followUp);
    await b.detachForRestart();
  });

  it("fits a decodable phone image and keeps one the server cannot decode as it was sent", async () => {
    const seen: { mimeType: string; data: string }[] = [];
    const f = await fixture([
      (transcript) => {
        for (const message of transcript.messages)
          if (message.role === "user" && Array.isArray(message.content))
            for (const block of message.content)
              if (block.type === "image") seen.push({ mimeType: block.mimeType, data: block.data });
        return fauxAssistantMessage("SEEN");
      },
    ]);
    const harness = await openHarness(f.dir, f.models);
    const b = await backend(harness, f.models, f.session, f.dir);
    // A HEIC's `ftyp` box with a token payload: Photon has no HEIC decoder.
    const heic = {
      type: "image" as const,
      data: Buffer.concat([
        Buffer.from([0, 0, 0, 0x18]),
        Buffer.from("ftypheic\0\0\0\0mif1heic", "latin1"),
        Buffer.alloc(256, 7),
      ]).toString("base64"),
      mimeType: "image/heic",
    };
    await b.prompt("Look at these", {
      images: [
        heic,
        {
          type: "image",
          data: pngFixture({ width: 4000, height: 3000 }).toString("base64"),
          mimeType: "image/png",
        },
      ],
    });
    await harness.waitForIdle(context);
    expect(seen).toHaveLength(2);
    expect(seen[0]).toEqual({ mimeType: heic.mimeType, data: heic.data });
    expect(imageSize(seen[1]!.data)).toEqual({ width: IMAGE_MAX_EDGE, height: 1176 });
    await b.detachForRestart();
  });

  it("stores a queued image prompt's content once and still refuses a changed replay after withdrawal", async () => {
    const f = await fixture([]);
    const harness = await openHarness(f.dir, f.models);
    const b = await backend(harness, f.models, f.session, f.dir);
    const conversation = (await harness.conversation(
      f.session.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    await conversation.commit(async (tx) => {
      (await tx.doc(LiveDoc, conversation.id)).run = {
        taskId: 999 as never,
        inputs: [998 as never],
        turns: 0,
      };
    }, context);
    // Real images within the model's limits, which fitting keeps as they are; several KB each.
    const image = (fill: string) => ({
      type: "image" as const,
      data: pngFixture({ width: 1500, height: fill === "a" ? 1500 : 1499 }).toString("base64"),
      mimeType: "image/png",
    });
    const send = (data: ReturnType<typeof image>) =>
      b.prompt("Look at this", {
        streamingBehavior: "followUp",
        clientTurnId: "image-turn",
        images: [data],
      });
    const requestRecordBytes = () => {
      const db = new DatabaseSync(join(f.dir, "restart.sqlite"), { readOnly: true });
      try {
        return (
          db
            .prepare(
              "SELECT coalesce(sum(length(r.content)), 0) AS bytes FROM document_revisions r JOIN documents d ON d.id = r.document_id WHERE d.kind = 'oppi.request-content'",
            )
            .get() as { bytes: number }
        ).bytes;
      } finally {
        db.close();
      }
    };

    await send(image("a"));
    // The inbox item holds the image; the request record keeps only its fingerprint and display.
    expect((await b.nativeMessageQueue()).followUp).toMatchObject([{ message: "Look at this" }]);
    expect(requestRecordBytes()).toBeGreaterThan(0);
    expect(requestRecordBytes()).toBeLessThan(1024);

    const taken = await b.withRuntimeLifecycleTransaction("take", (permit) =>
      b.withdrawNativeQueue(undefined, permit),
    );
    expect(taken.followUp).toMatchObject([{ message: "Look at this" }]);
    // Withdrawn, only the fingerprint can tell an identical replay from a changed image.
    await expect(send(image("a"))).resolves.toEqual({ duplicate: true });
    await expect(send(image("b"))).rejects.toThrow("clientTurnId conflict");
    expect((await b.nativeMessageQueue()).followUp).toEqual([]);
    await b.detachForRestart();
  });

  it("checks a withdrawn replay against the full content an older store recorded", async () => {
    const f = await fixture([]);
    const harness = await openHarness(f.dir, f.models);
    const b = await backend(harness, f.models, f.session, f.dir);
    const conversation = (await harness.conversation(
      f.session.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    await conversation.commit(async (tx) => {
      (await tx.doc(LiveDoc, conversation.id)).run = {
        taskId: 999 as never,
        inputs: [998 as never],
        turns: 0,
      };
    }, context);
    // Real images within the model's limits, which fitting keeps as they are.
    const image = (fill: string) => ({
      type: "image" as const,
      data: pngFixture({ width: 8, height: fill === "a" ? 8 : 9 }).toString("base64"),
      mimeType: "image/png",
    });
    const content = [{ type: "text" as const, text: "Older input" }, image("a")];
    // What an earlier server stored for a queued input: the content JSON itself.
    const RequestContentV1 = defineDocFamily<{ content: string; display?: string }, null>({
      kind: "oppi.request-content",
      version: 1,
      family: true,
      scope: "conversation",
      history: "latest",
      fork: "initial",
      initial: () => ({ content: "" }),
      checkpointWhen: () => false,
    });
    await conversation.commit(async (tx) => {
      (await tx.doc(RequestContentV1, conversation.id, "older-turn", null)).content =
        JSON.stringify(content);
    }, context);
    await conversation.submit(
      { type: "input", content, requestId: "older-turn", whenBusy: "followUp" },
      context,
    );
    const taken = await b.withRuntimeLifecycleTransaction("take", (permit) =>
      b.withdrawNativeQueue(undefined, permit),
    );
    expect(taken.followUp).toMatchObject([{ message: "Older input" }]);
    const send = (data: ReturnType<typeof image>) =>
      b.prompt("Older input", {
        streamingBehavior: "followUp",
        clientTurnId: "older-turn",
        images: [data],
      });
    await expect(send(image("a"))).resolves.toEqual({ duplicate: true });
    await expect(send(image("b"))).rejects.toThrow("clientTurnId conflict");
    await b.detachForRestart();
  });

  it("pages and outlines live and stopped durable history across compaction without scheduling reads", async () => {
    const f = await fixture([
      fauxAssistantMessage("answer one"),
      fauxAssistantMessage("answer two"),
      fauxAssistantMessage("answer three"),
    ]);
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    for (const prompt of ["turn one", "turn two", "turn three"]) {
      const ended = observed.next((message) => message.type === "agent_end");
      await f.manager.sendPrompt(f.session.id, prompt);
      await ended;
    }
    const { harness } = await opening.mock.results[0]!.value;
    const conversation = (await harness.conversation(
      f.storage.getSession(f.session.id)!.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    const history = await conversation.entries({}, 100, undefined, context);
    await conversation.commit(async (tx) => {
      await tx.appendEntry(conversation.id, {
        kind: "pi.compaction",
        head: history.items[0]!.id,
        model: [{ role: "user", content: "<summary>earlier turns</summary>", timestamp: 7 }],
      });
    }, context);
    const service = new SessionTraceService({
      storage: f.storage,
      sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
      ensureSessionContextWindow: (session) => session,
      mobileRenderers: f.manager.mobileRenderer,
    });
    const resume = vi.spyOn(harness, "resume");
    for (const stopped of [false, true]) {
      if (stopped) await f.manager.stopSession(f.session.id);
      resume.mockClear();
      const full = await service.getSessionWithTrace({ session: f.session, traceView: "full" });
      expect(
        full.trace.filter((event) => event.type === "user").map((event) => event.text),
      ).toEqual(["turn one", "turn two", "turn three"]);
      expect(full.trace.at(-1)?.type).toBe("compaction");
      const pages = [];
      let cursor: string | undefined;
      do {
        const result = (await service.getSessionTracePage({
          session: f.session,
          targetEvents: 2,
          cursor,
        }))!;
        expect(result.page.staleCursor).toBe(false);
        expect(result.trace.length).toBeGreaterThan(0);
        pages.unshift(...result.trace);
        cursor = result.page.olderCursor ?? undefined;
      } while (cursor);
      expect(pages).toEqual(full.trace);
      const outline = await service.getSessionTraceOutline({ session: f.session });
      expect(outline.outline.entries.map((entry) => entry.kind)).toEqual([
        "user",
        "assistant",
        "user",
        "assistant",
        "user",
        "assistant",
        "compaction",
      ]);
      for (const entry of outline.outline.entries) {
        const around = (await service.getSessionTracePage({
          session: f.session,
          targetEvents: 2,
          aroundEntryId: entry.id,
        }))!;
        expect(around.trace.map((event) => event.id)).toContain(entry.id);
      }
      const stale = (await service.getSessionTracePage({ session: f.session, cursor: "invalid" }))!;
      expect(stale.page.staleCursor).toBe(true);
      expect(resume).not.toHaveBeenCalled();
    }
    observed.unsubscribe();
  });

  it("bounds durable page reads for 2,000 entries and keeps cursors valid after append", async () => {
    const f = await fixture([]);
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const { harness } = await opening.mock.results[0]!.value;
    const conversation = (await harness.conversation(
      f.storage.getSession(f.session.id)!.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    await conversation.commit(async (tx) => {
      for (let index = 0; index < 2_000; index++)
        await tx.appendEntry(conversation.id, {
          kind: "pi.user",
          model: [{ role: "user", content: `entry ${index}`, timestamp: index }],
        });
    }, context);
    vi.spyOn(harness, "conversation").mockResolvedValue(conversation);
    const reads = vi.spyOn(conversation, "entries");
    const resume = vi.spyOn(harness, "resume");
    const service = new SessionTraceService({
      storage: f.storage,
      sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
      ensureSessionContextWindow: (session) => session,
      mobileRenderers: f.manager.mobileRenderer,
    });
    const timings: number[] = [];
    let cursor: string | undefined;
    const events = [];
    let version: string | undefined;
    do {
      const start = performance.now();
      const page = (await service.getSessionTracePage({
        session: f.session,
        targetEvents: 100,
        cursor,
      }))!;
      timings.push(performance.now() - start);
      expect(page.trace).toHaveLength(100);
      expect(page.page.staleCursor).toBe(false);
      version ??= page.page.traceVersion;
      expect(page.page.traceVersion).toBe(version);
      events.unshift(...page.trace);
      cursor = page.page.olderCursor ?? undefined;
    } while (cursor);
    expect(events.map((event) => event.text)).toEqual(
      Array.from({ length: 2_000 }, (_, index) => `entry ${index}`),
    );
    // One bounded window + one latest-entry read per page, not twenty full rescans.
    expect(reads).toHaveBeenCalledTimes(40);
    expect(reads.mock.calls.every(([, limit]) => limit <= 101)).toBe(true);
    const latest = (await service.getSessionTracePage({ session: f.session, targetEvents: 2 }))!;
    await conversation.commit(async (tx) => {
      await tx.appendEntry(conversation.id, {
        kind: "pi.user",
        model: [{ role: "user", content: "appended", timestamp: 2000 }],
      });
    }, context);
    const older = (await service.getSessionTracePage({
      session: f.session,
      targetEvents: 2,
      cursor: latest.page.olderCursor!,
    }))!;
    expect(older.trace.map((event) => event.text)).toEqual(["entry 1996", "entry 1997"]);
    expect(older.page.staleCursor).toBe(false);
    expect(older.page.traceVersion).not.toBe(latest.page.traceVersion);
    const outlineStart = performance.now();
    const outline = await service.getSessionTraceOutline({ session: f.session });
    const outlineMs = performance.now() - outlineStart;
    expect(outline.outline.itemCount).toBe(2001);
    expect(resume).not.toHaveBeenCalled();
    process.stdout.write(
      `Durable 2000-entry perf: pages=${timings.length} min=${Math.min(...timings).toFixed(2)} max=${Math.max(...timings).toFixed(2)} avg=${(timings.reduce((a, b) => a + b, 0) / timings.length).toFixed(2)}ms outline=${outlineMs.toFixed(2)}ms\n`,
    );
  });

  it("loads trace for an active durable session without Pi tree metadata", async () => {
    const f = await fixture([]);
    await f.manager.startSession(f.session.id, f.workspace);
    const service = new SessionTraceService({
      storage: f.storage,
      sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
      ensureSessionContextWindow: (session) => session,
      mobileRenderers: f.manager.mobileRenderer,
    });
    expect(await f.manager.refreshSessionState(f.session.id)).toMatchObject({ leafId: null });
    await expect(service.getSessionWithTrace({ session: f.session })).resolves.toMatchObject({
      session: { id: f.session.id },
      trace: [],
    });
  });

  it("refreshes the phone queue from durable inbox updates while busy", async () => {
    const f = await fixture(
      [fauxAssistantMessage("A deliberately long stream so queued input remains pending.")],
      { slow: true },
    );
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    const started = projection.next((message) => message.type === "text_delta");
    await f.manager.sendPrompt(f.session.id, "Stream");
    await started;
    const { harness } = await opening.mock.results[0]!.value;
    const conversation = (await harness.conversation(
      f.storage.getSession(f.session.id)!.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    const queued = projection.next(
      (message) =>
        message.type === "queue_state" &&
        message.queue.followUp.some((item) => item.message === "Native follow-up"),
    );
    await conversation.submit(
      { type: "input", content: "Native follow-up", whenBusy: "followUp" },
      context,
    );
    await queued;
    expect(
      (await f.manager.getMessageQueue(f.session.id)).followUp.map((item) => item.message),
    ).toEqual(["Native follow-up"]);
    await f.manager.sendAbort(f.session.id);
    projection.unsubscribe();
  });

  it("reports a failed emergency stop and retains the view when durable abort rejects", async () => {
    const f = await fixture([]);
    const harness = await openHarness(f.dir, f.models);
    const conversation = await harness.createConversation(
      { ownership: { kind: "ownerless" } },
      context,
    );
    f.session.serverDurable = { storeId: f.session.id, conversationId: conversation.id };
    vi.spyOn(conversation, "abort").mockRejectedValue(new Error("abort commit rejected"));
    vi.spyOn(harness, "conversation").mockResolvedValue(conversation);
    const activeBackend = await backend(harness, f.models, f.session, f.dir);
    const active = { session: f.session, sdkBackend: activeBackend, pendingStop: undefined };
    const broadcast = vi.fn();
    const ended = vi.fn();
    const coordinator = new SessionStopCoordinator(
      {
        getActiveSession: () => active,
        persistSessionNow: () => {},
        broadcast,
        handleSessionEnd: ended,
      },
      100,
      100,
    );
    coordinator.beginPendingStop(f.session.id, active, "terminate", "user");
    await coordinator.forceTerminateSessionProcess(
      f.session.id,
      active,
      "user",
      undefined,
      undefined,
      () => activeBackend.captureEmergencyDisposalForStop()(100),
    );
    expect(ended).not.toHaveBeenCalled();
    expect(broadcast.mock.calls.map(([, message]) => message)).toContainEqual(
      expect.objectContaining({
        type: "stop_failed",
        reason: "Force stop failed: abort commit rejected",
      }),
    );
    expect(broadcast.mock.calls.some(([, message]) => message.type === "stop_confirmed")).toBe(
      false,
    );
    expect(activeBackend.isDisposed).toBe(false);
    expect(await activeBackend.messages()).toEqual([]);
    await activeBackend.detachForRestart();
  });

  it("keeps a main-checkout session's stored cwd when its workspace is gone", async () => {
    const f = await fixture([]);
    const checkout = join(f.dir, "gone-checkout");
    mkdirSync(checkout, { recursive: true });
    const harness = await openHarness(f.dir, f.models);
    const conversation = await harness.createConversation(
      {
        ownership: { kind: "ownerless" },
        agent: {
          model: { provider: "faux", modelId: "faux-1" },
          tools: DurableAsk.tools ?? [],
          cwd: checkout,
        },
      },
      context,
    );
    const session = createDurableSession(f.storage, "Main checkout");
    // An HTTP create stores the main checkout's id (`normalizeSessionWorktreeId`), and its
    // workspace can disappear later, which resolves the work root to $HOME.
    session.workspaceId = "ws-gone";
    session.worktreeId = "main";
    session.serverDurable = { storeId: session.id, conversationId: conversation.id };
    f.storage.saveSession(session);
    const previousHome = process.env.HOME;
    const home = join(f.dir, "home");
    mkdirSync(home, { recursive: true });
    process.env.HOME = home;
    try {
      const bound = await backend(harness, f.models, session, f.dir);
      const stored = await harness.snapshot(AgentDoc, conversation.id, context);
      expect(homedir()).toBe(home);
      // The attach kept the stored checkout instead of writing $HOME into the conversation.
      expect(stored?.cwd).toBe(checkout);
      expect(stored?.cwd).not.toBe(home);
      await bound.detachForRestart();
    } finally {
      if (previousHome === undefined) delete process.env.HOME;
      else process.env.HOME = previousHome;
    }
  });

  it("keeps existing sessions on the SDK path without opening durable storage", async () => {
    const f = await fixture([]);
    f.storage.mutateConfig(() => ({ experimental: { serverDurable: false } }));
    const existing = f.storage.createSession("Existing");
    expect(existing.serverDurable).toBeUndefined();
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    expect(existsSync(join(f.dir, "durable"))).toBe(false);
    f.storage.mutateConfig(() => ({ experimental: { serverDurable: true } }));
    expect(f.storage.getSession(existing.id)?.serverDurable).toBeUndefined();
  });

  describe("with experimental.serverDurable turned off after sessions were bound", () => {
    // The owner flips the flag off to go back to classic sessions; the durable rows
    // already bound to a conversation must keep their history and resume.
    async function boundThenFlagOff() {
      const f = await fixture([
        fauxAssistantMessage("BOUND_ANSWER"),
        fauxAssistantMessage("SECOND"),
      ]);
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      const ended = observed.next((message) => message.type === "agent_end");
      await f.manager.sendPrompt(f.session.id, "bound prompt");
      await ended;
      observed.unsubscribe();
      await f.manager.stopSession(f.session.id);
      await f.manager.close();
      managers.splice(managers.indexOf(f.manager), 1);
      const storage = new Storage(f.dir);
      storage.mutateConfig(() => ({ experimental: { serverDurable: false } }));
      const conversationId = storage.getSession(f.session.id)!.serverDurable!.conversationId;
      expect(conversationId).toBeDefined();
      const manager = new SessionManager(storage);
      managers.push(manager);
      // Server startup: with a bound row the Harness must exist and release its resume hold.
      await manager.resumeDurableSessions();
      return { ...f, storage, manager, conversationId: conversationId! };
    }

    it("reads trace history and resumes the bound conversation on DurableBackend", async () => {
      const f = await boundThenFlagOff();
      const full = await f.manager.durableAccess.getServerDurableTrace(f.session.id, "full");
      expect(full?.filter((event) => event.type === "user").map((event) => event.text)).toEqual([
        "bound prompt",
      ]);
      const page = await f.manager.durableAccess.getServerDurableTracePage(f.session.id, {
        targetEvents: 50,
      });
      expect(page?.trace.some((event) => event.type === "user")).toBe(true);
      await expect(
        f.manager.durableAccess.getServerDurableTraceOutline(f.session.id),
      ).resolves.not.toBeNull();

      const sdkCreate = vi.spyOn(SdkBackend, "create");
      await f.manager.startSession(f.session.id, f.workspace);
      expect(sdkCreate).not.toHaveBeenCalled();
      const active = f.manager.getActiveSession(f.session.id)!;
      expect(active).toBeDefined();
      const history = (await f.manager.runCommand(f.session.id, { type: "get_messages" })) as {
        role: string;
        content: unknown;
      }[];
      expect(
        history.some(
          (message) =>
            message.role === "assistant" &&
            JSON.stringify(message.content).includes("BOUND_ANSWER"),
        ),
      ).toBe(true);
      expect(f.storage.getSession(f.session.id)?.serverDurable?.conversationId).toBe(
        f.conversationId,
      );
      // Continuing the resumed conversation works, still bound to the same one.
      const observed = observe(f.manager, f.session.id);
      const ended = observed.next((message) => message.type === "agent_end");
      await f.manager.sendPrompt(f.session.id, "second prompt");
      await ended;
      observed.unsubscribe();
      await f.manager.stopSession(f.session.id);
    });

    it("stops an inactive bound session through the durable harness", async () => {
      const f = await boundThenFlagOff();
      const abort = vi.spyOn(SessionHost.prototype, "abortConversations");
      await f.manager.stopSession(f.session.id);
      expect(abort).toHaveBeenCalledWith(new Set([f.conversationId]));
    });

    it("starts new sessions classic and drops an unbound enrollment", async () => {
      const f = await boundThenFlagOff();
      const fresh = f.storage.createSession("Classic", "faux/faux-1");
      expect(fresh.serverDurable).toBeUndefined();
      const enrolled = f.storage.createSession("Enrolled earlier", "faux/faux-1");
      enrolled.serverDurable = {};
      enrolled.workspaceId = f.workspace.id;
      f.storage.saveSession(enrolled);
      const sdkCreate = vi
        .spyOn(SdkBackend, "create")
        .mockResolvedValue({ dispose: async () => {} } as SdkBackend);
      const opening = vi.spyOn(SessionHost.prototype, "open");
      await f.manager.startSession(enrolled.id, f.workspace);
      expect(sdkCreate).toHaveBeenCalledOnce();
      expect(opening).not.toHaveBeenCalled();
      expect(f.storage.getSession(enrolled.id)?.serverDurable).toBeUndefined();
      // The stub backend cannot run the real stop flow during teardown.
      (f.manager as unknown as { active: Map<string, unknown> }).active.clear();
    });
  });
});
