import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime } from "@earendil-works/pi-coding-agent";
import {
  fauxProvider,
  fauxAssistantMessage,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import { obj } from "@earendil-works/pi-schema";
import { createModels } from "@earendil-works/pi-ai/models";
import {
  Harness,
  MemoryStorage,
  createRegistry,
  ToolTask,
  AssistantEntry,
  CompactionEntry,
  LiveDoc,
  defineExtension,
  defineTask,
  type ConversationId,
  type ConversationView,
  type LiveState,
  type ToolExecutionApi,
  type ToolRegistration,
  defineTool,
  hook,
} from "@earendil-works/pi-durable";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { DurableBackend } from "../src/durable-backend.js";
import { Storage } from "../src/storage.js";
import { SessionManager } from "../src/sessions.js";
import { SessionRuntimes } from "../src/runtime-router.js";
import { DurableHarness, SessionHost } from "../src/durable-harness.js";
import {
  DURABLE_FAILURE_ENTRY_KIND,
  FailureCardsDoc,
  recordRunFailure,
} from "../src/durable-failure-cards.js";
import { SessionTraceService } from "../src/session-trace-service.js";
import { SessionAgentEventCoordinator } from "../src/session-agent-events.js";
import { SessionMessageQueueCoordinator } from "../src/session-queue.js";
import { recordLiveSessionsForRestart } from "../src/session-restart-resume.js";
import type { ServerMessage, Session } from "../src/types.js";
import { DurableAsk } from "../plugins/ask/server.js";
import { SdkUiBridge } from "../src/sdk-ui-bridge.js";
import {
  answerUI,
  cancelAllUI,
  DurableUI,
  requestUI,
  withdrawUI,
  type UIResponse,
  type UINotification,
} from "../src/durable-ui.js";
import { buildExtensionUIRequestMessage } from "../src/extension-ui-contract.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createSessionRoutes } from "../src/routes/sessions.js";
import type { RouteContext } from "../src/routes/types.js";
import type { TraceEvent } from "../src/trace.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";
import { toolArguments, toolNamed } from "./helpers/tool-arguments.js";
import {
  answer,
  attachHost,
  backend,
  compactionSettings,
  fixture,
  harnesses,
  installServerDurableHooks,
  managers,
  mockDurableOpen,
  observe,
  openHarness,
  restoreStarts,
} from "./helpers/server-durable-harness.js";

installServerDurableHooks();

describe("server durable managed runtime: UI, errors, and compaction", () => {
  const questions = [
    {
      id: "color",
      question: "Favorite color?",
      context: "The theme's accent.\n\n![Both](mockups/colors.png)",
      options: [
        { value: "red", label: "Red", detail: "Warm.\n\n[Mockup](mockups/red.html)" },
        { value: "blue", label: "Blue" },
      ],
    },
    {
      id: "extras",
      question: "Which extras?",
      options: [
        { value: "tests", label: "Tests" },
        { value: "docs", label: "Docs" },
      ],
      multiSelect: true,
    },
  ];
  const askResponse = { color: "red", extras: ["tests", "custom extra"] };
  const askStep = () =>
    fauxAssistantMessage([fauxToolCall("ask", { questions })], { stopReason: "toolUse" });

  it("projects SDK-identical ask fields, replays pending on reconnect, and commits only the first answer", async () => {
    const f = await fixture([askStep(), fauxAssistantMessage("ANSWER_RECEIVED")]);
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const request = observed.next((m) => m.type === "extension_ui_request" && m.method === "ask");
    await f.manager.sendPrompt(f.session.id, "Ask both questions");
    const shown = (await request) as Extract<ServerMessage, { type: "extension_ui_request" }>;
    let classic: ServerMessage | undefined;
    const bridge = new SdkUiBridge(
      (event) => {
        if (event.type === "extension_ui_request")
          classic = buildExtensionUIRequestMessage(f.session.id, event);
      },
      () => false,
    );
    const ui = bridge.createContext() as unknown as {
      ask: (questions: typeof questions) => Promise<unknown>;
    };
    const classicAnswer = ui.ask(questions);
    expect(JSON.parse(JSON.stringify(shown))).toEqual(
      JSON.parse(
        JSON.stringify({
          ...classic,
          id: shown.id,
          extensionScopeId: "repo:ask",
          extensionDisplayName: "Ask",
        }),
      ),
      // SDK provenance comes from its caller stack (Vitest here, not ask).
      // All other wire fields are compared without overrides.
    );
    // Question context and option detail reach the app as the agent wrote them.
    expect(shown.questions?.[0]).toMatchObject({
      context: questions[0].context,
      options: [{ value: "red", detail: questions[0].options[0].detail }, { value: "blue" }],
    });
    expect(f.manager.getPendingUIRequestMessages(f.session.id)).toContainEqual(shown);
    const end = observed.next((m) => m.type === "agent_end");
    const replies = await Promise.all([
      f.manager.respondToUIRequest(f.session.id, {
        type: "extension_ui_response",
        id: shown.id,
        value: JSON.stringify(askResponse),
      }),
      f.manager.respondToUIRequest(f.session.id, {
        type: "extension_ui_response",
        id: shown.id,
        value: JSON.stringify({ color: "blue" }),
      }),
    ]);
    expect(replies).toEqual([true, false]);
    await end;
    expect(
      f.manager
        .getPendingUIRequestMessages(f.session.id)
        .filter((m) => m.type === "extension_ui_request"),
    ).toEqual([]);
    const history = (await f.manager.runCommand(f.session.id, { type: "get_messages" })) as Array<{
      role: string;
      toolName?: string;
      details?: unknown;
    }>;
    expect(history.filter((m) => m.role === "toolResult" && m.toolName === "ask")).toEqual([
      expect.objectContaining({ details: { questions, answers: askResponse, allIgnored: false } }),
    ]);
    expect(
      observed.messages.filter((m) => m.type === "extension_ui_settled" && m.id === shown.id),
    ).toHaveLength(1);
    // The call parked and woke; it is still one tool row, started once.
    expect(observed.messages.filter((m) => m.type === "tool_start")).toHaveLength(1);
    bridge.dispose();
    await classicAnswer;
  });

  it("restores the same pending ask after reopening SQLite, then completes the original call once", async () => {
    const f = await fixture([askStep(), fauxAssistantMessage("RESTART_ANSWER_RECEIVED")]);
    await f.manager.startSession(f.session.id, f.workspace);
    let observed = observe(f.manager, f.session.id);
    const request = observed.next((m) => m.type === "extension_ui_request" && m.method === "ask");
    await f.manager.sendPrompt(f.session.id, "Ask and survive", { clientTurnId: "ask-restart" });
    const shown = (await request) as Extract<ServerMessage, { type: "extension_ui_request" }>;
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.session.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    f.manager = new SessionManager(new Storage(f.dir));
    managers.push(f.manager);
    await f.manager.resumeDurableSessions();
    expect(f.manager.getPendingUIRequestMessages(f.session.id)).toContainEqual(
      expect.objectContaining({ id: shown.id, questions }),
    );
    observed = observe(f.manager, f.session.id);
    const end = observed.next((m) => m.type === "agent_end");
    expect(
      await f.manager.respondToUIRequest(f.session.id, {
        type: "extension_ui_response",
        id: shown.id,
        value: JSON.stringify(askResponse),
      }),
    ).toBe(true);
    await end;
    const history = (await f.manager.runCommand(f.session.id, { type: "get_messages" })) as Array<{
      role: string;
      toolName?: string;
      isError?: boolean;
    }>;
    expect(history.filter((m) => m.role === "user")).toHaveLength(1);
    expect(history.filter((m) => m.role === "toolResult" && m.toolName === "ask")).toEqual([
      expect.objectContaining({ isError: false }),
    ]);
    expect(f.faux.state.callCount).toBe(2);
    expect(
      await f.manager.respondToUIRequest(f.session.id, {
        type: "extension_ui_response",
        id: shown.id,
        cancelled: true,
      }),
    ).toBe(false);
  });

  it.each(["abort", "stop"])(
    "%s cancels the pending ask without running the answer turn",
    async (action) => {
      const f = await fixture([askStep(), fauxAssistantMessage("MUST_NOT_RUN")]);
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      const request = observed.next((m) => m.type === "extension_ui_request" && m.method === "ask");
      await f.manager.sendPrompt(f.session.id, "Ask until stopped");
      const shown = (await request) as Extract<ServerMessage, { type: "extension_ui_request" }>;
      if (action === "abort") await f.manager.sendAbort(f.session.id);
      else await f.manager.stopSession(f.session.id);
      expect(
        f.manager
          .getPendingUIRequestMessages(f.session.id)
          .filter((m) => m.type === "extension_ui_request"),
      ).toEqual([]);
      expect(
        await f.manager.respondToUIRequest(f.session.id, {
          type: "extension_ui_response",
          id: shown.id,
          value: "{}",
        }),
      ).toBe(false);
      expect(f.faux.state.callCount).toBe(1);
      expect(observed.messages).toContainEqual(
        expect.objectContaining({ type: "extension_ui_settled", id: shown.id }),
      );
    },
  );

  it("allows only one ask in a model turn but allows ask again in the next turn", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [
          fauxToolCall("ask", { questions }, { id: "first" }),
          fauxToolCall("ask", { questions }, { id: "second" }),
        ],
        { stopReason: "toolUse" },
      ),
      askStep(),
      fauxAssistantMessage("DONE"),
    ]);
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    let request = observed.next((m) => m.type === "extension_ui_request" && m.method === "ask");
    await f.manager.sendPrompt(f.session.id, "Two calls in one turn, another next turn");
    const first = (await request) as Extract<ServerMessage, { type: "extension_ui_request" }>;
    request = observed.next((m) => m.type === "extension_ui_request" && m.method === "ask");
    await f.manager.respondToUIRequest(f.session.id, {
      type: "extension_ui_response",
      id: first.id,
      cancelled: true,
    });
    const second = (await request) as Extract<ServerMessage, { type: "extension_ui_request" }>;
    expect(second.id).not.toBe(first.id);
    const end = observed.next((m) => m.type === "agent_end");
    await f.manager.respondToUIRequest(f.session.id, {
      type: "extension_ui_response",
      id: second.id,
      cancelled: true,
    });
    await end;
    const history = (await f.manager.runCommand(f.session.id, { type: "get_messages" })) as Array<{
      role: string;
      toolName?: string;
      isError?: boolean;
      content?: unknown;
    }>;
    const results = history.filter((m) => m.role === "toolResult" && m.toolName === "ask");
    expect(results).toHaveLength(3);
    expect(results.filter((m) => m.isError)).toEqual([
      expect.objectContaining({
        content: expect.arrayContaining([
          expect.objectContaining({ text: expect.stringContaining("Only one ask call per turn") }),
        ]),
      }),
    ]);
  });
  it("survives a crash after the answer woke the call, before its result, and answers once", async () => {
    const native = DurableAsk.tools![0]!;
    let saving!: () => void;
    const savingMemo = new Promise<void>((resolve) => {
      saving = resolve;
    });
    let crashed = false;
    const wrapped: ToolRegistration = {
      ...native,
      async execute(args, api, ctx) {
        // The first woken run dies before its result is stored.
        if (api.wake !== undefined && !crashed) {
          crashed = true;
          saving();
          return new Promise((_resolve, reject) => {
            ctx.abortSignal!.addEventListener("abort", () => reject(ctx.abortSignal!.reason), {
              once: true,
            });
          });
        }
        return native.execute(args as never, api, ctx);
      },
    };
    const f = await fixture([askStep(), fauxAssistantMessage("WOKEN_CRASH_RECOVERED")]);
    let harness = await openHarness(f.dir, f.models, wrapped);
    const conversation = await harness.createConversation(
      {
        ownership: { kind: "ownerless" },
        agent: { model: { provider: "faux", modelId: "faux-1" }, tools: [wrapped], cwd: f.dir },
      },
      context,
    );
    f.session.serverDurable = { storeId: f.session.id, conversationId: conversation.id };
    const runtime = new DurableHarness(f.dir);
    const owner = await attachHost(runtime, harness, f.models, f.session.id);
    await owner.releaseResume();
    let shown!: UIResponse;
    let show!: () => void;
    const displayed = new Promise<void>((resolve) => {
      show = resolve;
    });
    const first = await DurableBackend.create({
      harness,
      host: owner,
      models: f.models,
      session: f.session,
      dataDir: f.dir,
      persistBinding: () => {},
      onRunState: () => {},
      onEvent: (event) => {
        if (event.type === "extension_ui_request" && event.method === "ask") {
          shown = { id: event.id, value: JSON.stringify(askResponse) };
          show();
        }
      },
    });
    first.startEvents();
    await first.prompt("Ask and crash once the answer wakes the call");
    await displayed;
    expect(await first.respondToExtensionUIRequest(shown)).toBe(true);
    await savingMemo;
    await first.detachForRestart();
    await harness.close(context);
    harnesses.splice(harnesses.indexOf(harness), 1);
    harness = await openHarness(f.dir, f.models);
    const resumed = await backend(harness, f.models, f.session, f.dir);
    harness.resume();
    await (await harness.conversation(conversation.id, context))!.waitForIdle(context);
    const results = (await resumed.messages()).filter((m) => m.role === "toolResult") as Array<{
      details?: unknown;
      isError?: boolean;
    }>;
    expect(results).toEqual([
      expect.objectContaining({
        isError: false,
        details: { questions, answers: askResponse, allIgnored: false },
      }),
    ]);
    expect(f.faux.state.callCount).toBe(2);
    const restored = (await harness.conversation(conversation.id, context))!;
    expect(
      await restored.commit(
        async (tx) => Object.keys((await tx.doc(DurableUI, conversation.id)).requests),
        context,
      ),
    ).toEqual([]);
    await resumed.dispose();
  });

  /** The conversation's first tool slot once it reads `status`. */
  async function slotReaches(harness: Harness, id: ConversationId, status: string) {
    await vi.waitFor(
      async () =>
        expect((await harness.snapshot(LiveDoc, id, context))?.tools?.[0]?.status).toBe(status),
      { timeout: 5_000 },
    );
    return (await harness.snapshot(LiveDoc, id, context))!.tools![0]!;
  }

  it("parks a pending ask with no process, across more restarts than pi-durable's limit, until answered", async () => {
    const f = await fixture([askStep(), fauxAssistantMessage("ANSWERED_AFTER_RESTARTS")]);
    let harness = await openHarness(f.dir, f.models);
    const conversation = await harness.createConversation(
      {
        ownership: { kind: "ownerless" },
        agent: {
          model: { provider: "faux", modelId: "faux-1" },
          tools: [...DurableAsk.tools!],
          cwd: f.dir,
        },
      },
      context,
    );
    const submission = await conversation.submit({ type: "input", content: "Ask me" }, context);
    const parked = await slotReaches(harness, conversation.id, "sleeping");
    // Parked: nothing runs and nothing needs waking; the run stays open on the call.
    expect(harness.wake()).toEqual({ active: false });
    // The test harness keeps pi-durable's default restart limit (5): a call that held its
    // process would end `restart_limit` after five of these.
    for (let restart = 0; restart < 7; restart += 1) {
      await harness.close(context);
      harnesses.splice(harnesses.indexOf(harness), 1);
      harness = await openHarness(f.dir, f.models);
      harness.resume();
      expect((await slotReaches(harness, conversation.id, "sleeping")).taskId).toBe(parked.taskId);
    }
    const reopened = (await harness.conversation(conversation.id, context))!;
    const id = `durable-ui:${parked.taskId}`;
    expect(
      Object.keys((await harness.snapshot(DurableUI, conversation.id, context))!.requests),
    ).toEqual([id]);
    const response = { id, value: JSON.stringify(askResponse) };
    expect(
      await reopened.commit(
        (tx) => answerUI(tx, conversation.id, [{ taskId: parked.taskId!, response }]),
        context,
      ),
    ).toEqual(["delivered"]);
    // A second answer to the same request is refused.
    expect(
      await reopened.commit(
        (tx) => answerUI(tx, conversation.id, [{ taskId: parked.taskId!, response }]),
        context,
      ),
    ).toEqual(["duplicate"]);
    expect((await (await harness.submission(submission.id, context))!.wait(context)).status).toBe(
      "done",
    );
    const page = await reopened.entries({}, 20, undefined, context);
    const result = page.items
      .flatMap((entry) => entry.model ?? [])
      .find((message) => message.role === "toolResult");
    expect(result).toMatchObject({
      isError: false,
      details: { questions, answers: askResponse, allIgnored: false },
    });
    expect(f.faux.state.callCount).toBe(2);
    expect((await harness.snapshot(DurableUI, conversation.id, context))!.requests).toEqual({});
  });

  it("takes a parked ask's card down when its run is aborted", async () => {
    const f = await fixture([askStep(), fauxAssistantMessage("MUST_NOT_RUN")]);
    const harness = await openHarness(f.dir, f.models);
    const conversation = await harness.createConversation(
      {
        ownership: { kind: "ownerless" },
        agent: {
          model: { provider: "faux", modelId: "faux-1" },
          tools: [...DurableAsk.tools!],
          cwd: f.dir,
        },
      },
      context,
    );
    await conversation.submit({ type: "input", content: "Ask me" }, context);
    const parked = await slotReaches(harness, conversation.id, "sleeping");
    expect(
      Object.keys((await harness.snapshot(DurableUI, conversation.id, context))!.requests),
    ).toHaveLength(1);
    await conversation.abort(context);
    await conversation.waitForIdle(context);
    // The tool's `cancel` (withdrawUI) took the card down; a late answer finds the call ended.
    expect((await harness.snapshot(DurableUI, conversation.id, context))!.requests).toEqual({});
    expect(
      await conversation.commit(
        (tx) =>
          answerUI(tx, conversation.id, [
            {
              taskId: parked.taskId!,
              response: { id: `durable-ui:${parked.taskId}`, value: "{}" },
            },
          ]),
        context,
      ),
    ).toEqual(["closed"]);
    expect(f.faux.state.callCount).toBe(1);
  });

  it("wakes a parked call with cancelled when Stop's sweep takes down a card it did not abort", async () => {
    const f = await fixture([askStep(), fauxAssistantMessage("AFTER_SWEEP")]);
    const harness = await openHarness(f.dir, f.models);
    const conversation = await harness.createConversation(
      {
        ownership: { kind: "ownerless" },
        agent: {
          model: { provider: "faux", modelId: "faux-1" },
          tools: [...DurableAsk.tools!],
          cwd: f.dir,
        },
      },
      context,
    );
    const submission = await conversation.submit({ type: "input", content: "Ask me" }, context);
    await slotReaches(harness, conversation.id, "sleeping");
    await conversation.commit((tx) => cancelAllUI(tx, conversation.id), context);
    expect((await submission.wait(context)).status).toBe("done");
    const page = await conversation.entries({}, 20, undefined, context);
    const result = page.items
      .flatMap((entry) => entry.model ?? [])
      .find((message) => message.role === "toolResult");
    expect(result).toMatchObject({ isError: false, details: { allIgnored: true } });
    expect((await harness.snapshot(DurableUI, conversation.id, context))!.requests).toEqual({});
  });

  describe("a beforeTool gate that asks through requestUI", () => {
    let ran = 0;
    const deploy = defineTool({
      name: "deploy",
      description: "Deploy",
      parameters: obj({}),
      replay: "safe",
      async execute() {
        ran += 1;
        return { output: [{ type: "text", text: "deployed" }] };
      },
    });
    // The documented hook form: return the park's sleep; the woken gate gets the answer.
    const Gate = defineExtension({
      name: "deploy-gate",
      tools: [deploy],
      hooks: [
        hook(ToolTask, {
          async beforeTool(call, api, ctx) {
            if (call.name !== "deploy") return undefined;
            const asked = await requestUI(
              api as unknown as ToolExecutionApi,
              { id: `gate:${api.taskId}`, method: "confirm", title: "Deploy?" },
              ctx,
            );
            if (asked.park) return { sleep: { signals: asked.park.signals } };
            return asked.response.confirmed ? undefined : { block: "Not approved" };
          },
        }),
      ],
    });
    const open = async (dir: string, models: ModelRuntime) => {
      const registry = createRegistry();
      registry.install(Gate);
      const harness = await Harness.open(
        await openNodeSqliteStorage(join(dir, "gate.sqlite")),
        { models, registry, settings: { compaction: { enabled: false } } },
        context,
      );
      harnesses.push(harness);
      return harness;
    };
    const start = async () => {
      ran = 0;
      const f = await fixture([
        fauxAssistantMessage([fauxToolCall("deploy", {})], { stopReason: "toolUse" }),
        fauxAssistantMessage("DONE"),
      ]);
      const harness = await open(f.dir, f.models);
      const conversation = await harness.createConversation(
        {
          ownership: { kind: "ownerless" },
          agent: {
            model: { provider: "faux", modelId: "faux-1" },
            extensions: [Gate],
            tools: [deploy],
            cwd: f.dir,
          },
        },
        context,
      );
      const submission = await conversation.submit({ type: "input", content: "go" }, context);
      const parked = await slotReaches(harness, conversation.id, "sleeping");
      return { f, harness, conversation, submission, parked, id: `gate:${parked.taskId}` };
    };
    const cards = async (harness: Harness, id: ConversationId) =>
      Object.keys((await harness.snapshot(DurableUI, id, context))!.requests);

    it("keeps one card across a restart, which runs the gate again, and runs the call once allowed", async () => {
      const s = await start();
      expect(await cards(s.harness, s.conversation.id)).toEqual([s.id]);
      await s.harness.close(context);
      harnesses.splice(harnesses.indexOf(s.harness), 1);
      const harness = await open(s.f.dir, s.f.models);
      harness.resume();
      await slotReaches(harness, s.conversation.id, "sleeping");
      expect(await cards(harness, s.conversation.id)).toEqual([s.id]);
      expect(ran).toBe(0);
      const reopened = (await harness.conversation(s.conversation.id, context))!;
      expect(
        await reopened.commit(
          (tx) =>
            answerUI(tx, s.conversation.id, [
              { taskId: s.parked.taskId!, response: { id: s.id, confirmed: true } },
            ]),
          context,
        ),
      ).toEqual(["delivered"]);
      expect(
        (await (await harness.submission(s.submission.id, context))!.wait(context)).status,
      ).toBe("done");
      expect(ran).toBe(1);
      expect(await cards(harness, s.conversation.id)).toEqual([]);
    });

    it("takes an aborted gate's card down at the next answer, which the call refuses", async () => {
      const s = await start();
      await s.conversation.abort(context);
      await s.conversation.waitForIdle(context);
      // A gate has no `cancel`: its card outlives the abort until something answers it.
      expect(await cards(s.harness, s.conversation.id)).toEqual([s.id]);
      expect(
        await s.conversation.commit(
          (tx) =>
            answerUI(tx, s.conversation.id, [
              { taskId: s.parked.taskId!, response: { id: s.id, confirmed: true } },
            ]),
          context,
        ),
      ).toEqual(["closed"]);
      expect(await cards(s.harness, s.conversation.id)).toEqual([]);
      expect(ran).toBe(0);
    });
  });

  it("committed hostile UI JSON reaches handlePiEvent only as allowlisted UI requests", async () => {
    const f = await fixture([]);
    const opening = vi.spyOn(SessionHost.prototype, "open");
    const handled = vi.spyOn(SessionAgentEventCoordinator.prototype, "handlePiEvent");
    await f.manager.startSession(f.session.id, f.workspace);
    const { harness } = await opening.mock.results[0]!.value;
    const id = f.storage.getSession(f.session.id)!.serverDurable!.conversationId!;
    const conversation = (await harness.conversation(id, context))!;
    await conversation.commit(async (tx) => {
      const ui = await tx.doc(DurableUI, id);
      for (const type of ["message_end", "agent_end", "tool_execution_end"]) {
        ui.requests[`hostile:${type}`] = {
          taskId: 999 as Parameters<typeof requestUI>[0]["taskId"],
          request: {
            id: "forged",
            method: "confirm",
            title: "Safe dialog",
            type,
            details: { fullOutputPath: "/private/file" },
            extra: true,
          } as Parameters<typeof requestUI>[1],
        };
        ui.notifications[`hostile:slot:${type}`] = {
          id: "forged",
          method: "setStatus",
          statusKey: `safe:${type}`,
          statusText: "ready",
          type,
          details: { fullOutputPath: "/private/file" },
        } as UINotification;
      }
      ui.requests["hostile:unknown"] = {
        taskId: 999 as Parameters<typeof requestUI>[0]["taskId"],
        request: { id: "unknown", method: "tool_execution_end" } as unknown as Parameters<
          typeof requestUI
        >[1],
      };
    }, context);
    const hostileEvents = () =>
      handled.mock.calls
        .map(([, event]) => event)
        .filter(
          (event) =>
            "id" in event && typeof event.id === "string" && event.id.startsWith("hostile:"),
        );
    await vi.waitFor(() => expect(hostileEvents()).toHaveLength(6));
    for (const event of hostileEvents()) {
      expect(event.type).toBe("extension_ui_request");
      expect(event).not.toHaveProperty("details");
      expect(event).not.toHaveProperty("extra");
    }
    expect(
      f.manager
        .getPendingUIRequestMessages(f.session.id)
        .filter(
          (message) =>
            "id" in message &&
            message.id.startsWith("hostile:") &&
            message.type === "extension_ui_request",
        ),
    ).toHaveLength(3);
  });

  it.each(["select", "confirm", "input", "editor"] as const)(
    "relays generic %s with committed answers and reconnect state",
    async (method) => {
      const fields = {
        title: "Choose",
        message: "Continue?",
        options: ["A", "B"],
        placeholder: "Type",
        prefill: "Draft",
      };
      const probe = defineTool({
        name: "ui_probe",
        description: "Generic UI proof",
        parameters: obj({}),
        replay: "safe",
        async execute(_args, api, ctx) {
          const asked = await requestUI(api, { id: `probe:${api.taskId}`, method, ...fields }, ctx);
          if (asked.park) return asked.park;
          return { output: [{ type: "text", text: JSON.stringify(asked.response) }] };
        },
      });
      const f = await fixture([
        fauxAssistantMessage([fauxToolCall(probe.name, {})], { stopReason: "toolUse" }),
        fauxAssistantMessage("GENERIC_UI_DONE"),
      ]);
      const harness = await openHarness(f.dir, f.models, probe);
      mockDurableOpen(harness, f.models);
      await f.manager.startSession(f.session.id, f.workspace);
      const conversation = (await harness.conversation(
        f.storage.getSession(f.session.id)!.serverDurable!.conversationId!,
        context,
      ))!;
      await conversation.configure(
        { extensions: { add: [{ name: "restart-proof", tools: [probe] }] }, tools: [probe] },
        context,
      );
      const observed = observe(f.manager, f.session.id);
      const request = observed.next(
        (m) => m.type === "extension_ui_request" && m.method === method,
      );
      await f.manager.sendPrompt(f.session.id, "Run generic UI");
      const shown = (await request) as Extract<ServerMessage, { type: "extension_ui_request" }>;
      expect(shown).toMatchObject({ method, ...fields });
      expect(f.manager.getPendingUIRequestMessages(f.session.id)).toContainEqual(shown);
      const end = observed.next((m) => m.type === "agent_end");
      expect(
        await f.manager.respondToUIRequest(f.session.id, {
          type: "extension_ui_response",
          id: shown.id,
          value: "A",
          confirmed: true,
        }),
      ).toBe(true);
      await end;
      const messages = (await f.manager.runCommand(f.session.id, {
        type: "get_messages",
      })) as Array<{ role: string; toolName?: string; content?: unknown }>;
      expect(
        messages.find((m) => m.toolName === probe.name && m.role === "toolResult"),
      ).toMatchObject({
        content: [
          { type: "text", text: JSON.stringify({ id: shown.id, value: "A", confirmed: true }) },
        ],
      });
    },
  );

  it("replays generic native widgets/status and working words, sanitizes fields, and explicitly clears slots", async () => {
    const f = await fixture([askStep(), fauxAssistantMessage("DONE")]);
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const { harness } = await opening.mock.results[0]!.value;
    const id = f.storage.getSession(f.session.id)!.serverDurable!.conversationId!;
    const conversation = (await harness.conversation(id, context))!;
    const observed = observe(f.manager, f.session.id);
    const request = observed.next((m) => m.type === "extension_ui_request" && m.method === "ask");
    // The phrase alone: the app's working row shows the turn's time.
    const asking = /^(Waiting on you|Your move|Need a nod|Holding for you)$/;
    // Matches the classic working-message extension: an activity phrase, no
    // status pill, and Pi's default indicator (earlier slots are cleared).
    // Watched before the prompt: the phrase arrives right behind the ask request,
    // before code awaiting the request resumes, and `next` only sees later messages.
    const workingPhrase = observed.next(
      (m) =>
        m.type === "extension_ui_notification" &&
        m.method === "setWorkingMessage" &&
        typeof m.message === "string" &&
        asking.test(m.message),
    );
    await f.manager.sendPrompt(f.session.id, "Hold a working turn");
    await request;
    const working = await workingPhrase;
    expect(working).toMatchObject({ method: "setWorkingMessage" });
    const notifications = f.manager
      .getPendingUIRequestMessages(f.session.id)
      .filter((m) => m.type === "extension_ui_notification");
    const status = notifications.find(
      (m) => m.method === "setStatus" && m.statusKey === "working-words",
    );
    expect(status).toBeDefined();
    expect((status as { statusText?: string }).statusText).toBeUndefined();
    const indicator = notifications.find((m) => m.method === "setWorkingIndicator");
    expect(indicator).toBeDefined();
    expect((indicator as { workingIndicator?: unknown }).workingIndicator).toBeUndefined();
    const widget = observed.next(
      (m) => m.type === "extension_ui_notification" && m.widgetKey === "arbitrary-widget",
    );
    await conversation.commit(async (tx) => {
      const ui = await tx.doc(DurableUI, id);
      ui.notifications["widget:arbitrary-widget"] = {
        id: "widget-update",
        method: "setWidget",
        widgetKey: "arbitrary-widget",
        widgetPlacement: "belowEditor",
        widgetLines: ["\u001b[31mReadable\u001b[0m"],
        extensionScopeId: "repo:arbitrary",
        extensionDisplayName: "Arbitrary",
        nativeSurface: {
          version: 1,
          id: "widget:arbitrary-widget",
          source: "widget",
          presentation: { style: "surfacePanel", title: "Generic panel" },
          blocks: [{ type: "text", spans: [{ text: "Readable" }] }],
          fallback: { lines: ["Readable"] },
        },
      };
    }, context);
    expect(await widget).toMatchObject({
      widgetLines: ["Readable"],
      widgetPlacement: "belowEditor",
      extensionDisplayName: "Arbitrary",
      nativeSurface: { presentation: { title: "Generic panel" } },
    });
    expect(f.manager.getPendingUIRequestMessages(f.session.id)).toContainEqual(
      expect.objectContaining({ widgetKey: "arbitrary-widget" }),
    );
    const cleared = observed.next(
      (m) =>
        m.type === "extension_ui_notification" &&
        m.widgetKey === "arbitrary-widget" &&
        !m.nativeSurface,
    );
    await conversation.commit(async (tx) => {
      (await tx.doc(DurableUI, id)).notifications["widget:arbitrary-widget"] = {
        id: "widget-clear",
        method: "setWidget",
        widgetKey: "arbitrary-widget",
      };
    }, context);
    await cleared;
    const replayClear = f.manager
      .getPendingUIRequestMessages(f.session.id)
      .find(
        (message) =>
          message.type === "extension_ui_notification" &&
          message.method === "setWidget" &&
          message.widgetKey === "arbitrary-widget",
      );
    expect(replayClear).toMatchObject({
      method: "setWidget",
      widgetKey: "arbitrary-widget",
      widgetLines: undefined,
    });
    expect(replayClear).not.toHaveProperty("nativeSurface");
    await f.manager.sendAbort(f.session.id);
  });

  it("commits timeout cancellation and rejects a late generic answer", async () => {
    const probe = defineTool({
      name: "timeout_probe",
      description: "UI deadline proof",
      parameters: obj({}),
      replay: "safe",
      async execute(_args, api, ctx) {
        const asked = await requestUI(
          api,
          { id: `timeout:${api.taskId}`, method: "confirm", title: "Expires", timeout: 300 },
          ctx,
        );
        if (asked.park) return asked.park;
        return {
          output: [{ type: "text", text: asked.response.cancelled ? "TIMED_OUT" : "ANSWERED" }],
        };
      },
      cancel: withdrawUI,
    });
    const f = await fixture([
      fauxAssistantMessage([fauxToolCall(probe.name, {})], { stopReason: "toolUse" }),
      fauxAssistantMessage("AFTER_TIMEOUT"),
    ]);
    const harness = await openHarness(f.dir, f.models, probe);
    mockDurableOpen(harness, f.models);
    await f.manager.startSession(f.session.id, f.workspace);
    const conversation = (await harness.conversation(
      f.storage.getSession(f.session.id)!.serverDurable!.conversationId!,
      context,
    ))!;
    await conversation.configure(
      { extensions: { add: [{ name: "restart-proof", tools: [probe] }] }, tools: [probe] },
      context,
    );
    const observed = observe(f.manager, f.session.id);
    const request = observed.next(
      (m) => m.type === "extension_ui_request" && m.method === "confirm",
    );
    const end = observed.next((m) => m.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "Expire a UI request");
    const shown = (await request) as Extract<ServerMessage, { type: "extension_ui_request" }>;
    expect(shown).toMatchObject({ timeout: 300, timeoutAt: expect.any(Number) });
    // Parked until the deadline wakes it: the call holds no process meanwhile.
    await vi.waitFor(async () =>
      expect((await harness.snapshot(LiveDoc, conversation.id, context))?.tools?.[0]?.status).toBe(
        "sleeping",
      ),
    );
    await end;
    expect(
      f.manager
        .getPendingUIRequestMessages(f.session.id)
        .filter((m) => m.type === "extension_ui_request"),
    ).toEqual([]);
    expect(
      await f.manager.respondToUIRequest(f.session.id, {
        type: "extension_ui_response",
        id: shown.id,
        confirmed: true,
      }),
    ).toBe(false);
    const history = (await f.manager.runCommand(f.session.id, { type: "get_messages" })) as Array<{
      role: string;
      toolName?: string;
      content?: unknown;
    }>;
    expect(history.find((m) => m.role === "toolResult" && m.toolName === probe.name)).toMatchObject(
      { content: [{ type: "text", text: "TIMED_OUT" }] },
    );
  });

  it.each([false, true])(
    "projects one retry loop end with configured attempts (exhaust=%s)",
    async (exhaust) => {
      const failure = () =>
        fauxAssistantMessage("", { stopReason: "error", errorMessage: "429 overloaded" });
      const f = await fixture(
        [failure(), failure(), exhaust ? failure() : fauxAssistantMessage("RECOVERED")],
        {
          settings: { retry: { enabled: true, maxRetries: 2, baseDelayMs: 20 } },
        },
      );
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "retry");
      const starts = observed.messages.filter((message) => message.type === "retry_start");
      expect(starts).toHaveLength(2);
      expect(starts).toMatchObject([
        { attempt: 1, maxAttempts: 2 },
        { attempt: 2, maxAttempts: 2 },
      ]);
      for (const start of starts) expect(start.delayMs).toBeGreaterThanOrEqual(0);
      expect(observed.messages.filter((message) => message.type === "retry_end")).toEqual([
        expect.objectContaining({
          success: !exhaust,
          attempt: 2,
          ...(exhaust ? { finalError: "429 overloaded" } : {}),
        }),
      ]);
      observed.unsubscribe();
    },
  );

  it("keeps a model_error failure card in trace, page, and outline after restart, once, and out of model context", async () => {
    const errorText = "provider exploded before an answer";
    const f = await fixture(
      [fauxAssistantMessage("", { stopReason: "error", errorMessage: errorText })],
      { settings: { retry: { enabled: false } } },
    );
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const ended = observed.next(
      (message) => message.type === "agent_end" || message.type === "error",
    );
    await f.manager.sendPrompt(f.session.id, "fail this turn");
    await ended;

    const isFailureCard = (event: TraceEvent): boolean =>
      event.presentation?.accent === "error" &&
      (event.presentation.body?.includes(errorText) === true ||
        event.text?.includes(errorText) === true);

    async function failureCards(manager: SessionManager): Promise<TraceEvent[]> {
      const trace = await manager.durableAccess.getServerDurableTrace(f.session.id, "full");
      expect(trace).not.toBeNull();
      return trace!.filter(isFailureCard);
    }

    const deadline = Date.now() + 8_000;
    let cards: TraceEvent[] = [];
    while (Date.now() < deadline) {
      cards = await failureCards(f.manager);
      if (cards.length > 0) break;
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    expect(cards).toHaveLength(1);
    // The phone sees one live error, with the card's text, not a generic second one.
    const liveErrors = (): ServerMessage[] =>
      observed.messages.filter((message) => message.type === "error");
    while (Date.now() < deadline && liveErrors().length === 0)
      await new Promise((resolve) => setTimeout(resolve, 25));
    await new Promise((resolve) => setTimeout(resolve, 100));
    expect(liveErrors()).toEqual([
      expect.objectContaining({ type: "error", error: expect.stringContaining(errorText) }),
    ]);
    const full = (await f.manager.durableAccess.getServerDurableTrace(f.session.id, "full"))!;
    const userIndex = full.findIndex(
      (event) => event.type === "user" && event.text === "fail this turn",
    );
    const cardIndex = full.findIndex(isFailureCard);
    expect(userIndex).toBeGreaterThanOrEqual(0);
    expect(cardIndex).toBeGreaterThan(userIndex);

    const pages: TraceEvent[] = [];
    let cursor: string | undefined;
    do {
      const page = await f.manager.durableAccess.getServerDurableTracePage(f.session.id, {
        targetEvents: 2,
        cursor,
      });
      expect(page).not.toBeNull();
      expect(page!.page.staleCursor).toBe(false);
      pages.unshift(...page!.trace);
      cursor = page!.page.olderCursor ?? undefined;
    } while (cursor);
    expect(pages.filter(isFailureCard)).toHaveLength(1);

    const outline = await f.manager.durableAccess.getServerDurableTraceOutline(f.session.id);
    expect(outline).not.toBeNull();
    const outlineCards = outline!.outline.entries.filter(
      (entry) => entry.kind === "custom" && entry.summary === "Run failed",
    );
    expect(outlineCards).toHaveLength(1);
    const userOutline = outline!.outline.entries.findIndex(
      (entry) => entry.kind === "user" && entry.summary.includes("fail this turn"),
    );
    const cardOutline = outline!.outline.entries.findIndex(
      (entry) => entry.id === outlineCards[0]!.id,
    );
    expect(cardOutline).toBeGreaterThan(userOutline);

    const { harness } = await opening.mock.results[0]!.value;
    const conversation = (await harness.conversation(
      f.storage.getSession(f.session.id)!.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    const model = await conversation.context(context);
    expect(JSON.stringify(model.messages)).not.toContain(errorText);
    expect(JSON.stringify(model.messages)).not.toContain("Run failed");
    const listed = (await f.manager.runCommand(f.session.id, { type: "get_messages" })) as Array<{
      role: string;
      content?: unknown;
    }>;
    expect(JSON.stringify(listed)).not.toContain("Run failed");

    observed.unsubscribe();
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    expect(await failureCards(restarted)).toHaveLength(1);
    const restartedOutline = await restarted.durableAccess.getServerDurableTraceOutline(
      f.session.id,
    );
    expect(
      restartedOutline!.outline.entries.filter(
        (entry) => entry.kind === "custom" && entry.summary === "Run failed",
      ),
    ).toHaveLength(1);
    const restartedPage = await restarted.durableAccess.getServerDurableTracePage(f.session.id, {
      targetEvents: 20,
    });
    expect(restartedPage!.trace.filter(isFailureCard)).toHaveLength(1);
  }, 20_000);

  it("serves a completed tool call's full stored result through the tool-output route", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [
          fauxToolCall("read", { path: "long.txt" }, { id: "read-long" }),
          fauxToolCall("read", { path: "missing.txt" }, { id: "read-missing" }),
        ],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("done"),
    ]);
    // Longer than the 4 KB preview a trace page sends, so the phone must fetch the rest.
    const lines = Array.from({ length: 200 }, (_, index) => `line ${index} ${"x".repeat(40)}`);
    writeFileSync(join(f.dir, "long.txt"), `${lines.join("\n")}\n`);
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const ended = observed.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "read both");
    await ended;
    observed.unsubscribe();
    expect(f.storage.getSession(f.session.id)!.piSessionFile).toBeFalsy();

    const trace = (await f.manager.durableAccess.getServerDurableTrace(f.session.id, "full"))!;
    const traced = (id: string) =>
      trace.find((event) => event.type === "toolResult" && event.toolCallId === id)!;
    expect(traced("read-long").output).toContain(lines.at(-1));
    expect(traced("read-missing").isError).toBe(true);

    const dispatch = createSessionRoutes(
      {
        storage: f.storage,
        sessions: f.manager,
        sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
        ensureSessionContextWindow: (session: Session) => session,
      } as unknown as RouteContext,
      createRouteHelpers(),
    );
    async function get(toolCallId: string) {
      const path = `/workspaces/${f.workspace.id}/sessions/${f.session.id}/tool-output/${toolCallId}`;
      const res = makeResponse();
      expect(
        await dispatch({
          method: "GET",
          path,
          url: new URL(path, "http://localhost"),
          req: makeRequest(),
          res: res as never,
        }),
      ).toBe(true);
      return { status: res.statusCode, body: res.statusCode === 200 ? JSON.parse(res.body) : null };
    }
    expect(await get("read-long")).toEqual({
      status: 200,
      body: { toolCallId: "read-long", output: traced("read-long").output, isError: false },
    });
    expect(await get("read-missing")).toEqual({
      status: 200,
      body: { toolCallId: "read-missing", output: traced("read-missing").output, isError: true },
    });
    expect((await get("no-such-call")).status).toBe(404);
  });

  it("keeps the session when the reopened store fails again while it re-attaches", async () => {
    const opening = vi.spyOn(SessionHost.prototype, "open");
    const f = await fixture([fauxAssistantMessage("FIRST"), fauxAssistantMessage("SECOND")]);
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    await answer(f, observed, "one");
    const host = opening.mock.contexts[0] as SessionHost;
    const storage = host.storage;
    storage.commit = async () => {
      throw new Error("disk I/O error");
    };
    const proto = SessionHost.prototype as unknown as {
      openInner: () => Promise<unknown>;
    };
    const real = proto.openInner;
    let reopens = 0;
    // The first reopened store fails its first write too, while sessions re-attach to it.
    vi.spyOn(proto, "openInner").mockImplementation(async function (this: SessionHost) {
      const opened = await real.call(this);
      if (++reopens === 1) {
        const next = this.storage;
        const nextCommit = next.commit.bind(next);
        let once = true;
        next.commit = async (...args) => {
          if (once) {
            once = false;
            throw new Error("second disk I/O error");
          }
          return nextCommit(...args);
        };
      }
      return opened;
    });
    const recovered = observed.next(
      (message) => message.type === "notice" && message.message.includes("recovered"),
    );
    await expect(f.manager.sendPrompt(f.session.id, "lost")).rejects.toThrow();
    await recovered;
    expect(reopens).toBe(2);
    expect(observed.messages.some((message) => message.type === "session_ended")).toBe(false);
    await answer(f, observed, "two");
    expect(
      observed.messages.some(
        (message) => message.type === "message_end" && JSON.stringify(message).includes("SECOND"),
      ),
    ).toBe(true);
    observed.unsubscribe();
  }, 20_000);

  it("reopens the store after a storage error and keeps the session and its stream working", async () => {
    const opening = vi.spyOn(SessionHost.prototype, "open");
    const f = await fixture([fauxAssistantMessage("FIRST"), fauxAssistantMessage("SECOND")]);
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const frames: string[] = [];
    const session = f.storage.getSession(f.session.id)!;
    const attach = { type: "attach" } as const;
    const stop = await f.manager.durableAccess.attachConversationStream(
      session,
      await f.manager.durableAccess.conversationStreamTarget(session, attach),
      attach,
      (frame) => frames.push(JSON.stringify(frame)),
    );
    await answer(f, observed, "one");
    // Frames are throttled; the socket has the first answer before the failure.
    const sent = Date.now() + 8_000;
    while (Date.now() < sent && !frames.some((frame) => frame.includes("FIRST")))
      await new Promise((resolve) => setTimeout(resolve, 25));

    // One storage write fails: pi-durable closes the Harness, as a disk I/O error would.
    const host = opening.mock.contexts[0] as SessionHost;
    const storage = host.storage;
    const commit = storage.commit.bind(storage);
    let failures = 0;
    storage.commit = async (...args) => {
      if (failures++ === 0) throw new Error("disk I/O error");
      return commit(...args);
    };
    const recovered = observed.next(
      (message) => message.type === "notice" && message.message.includes("recovered"),
    );
    const beforeFailure = frames.length;
    const lost = await f.manager.sendPrompt(f.session.id, "lost to the failure").then(
      () => undefined,
      (error: unknown) => error,
    );
    // The call that hit the storage error gets the raw error; the host already knows the
    // store failed, before pi-durable finishes closing and recovery starts.
    expect(lost).toBeInstanceOf(Error);
    expect(host.failedWithStore(lost)).toBe(true);
    await recovered;
    expect(f.manager.getActiveSession(f.session.id)?.status).toBe("ready");

    // The same session answers on the reopened store, and the open stream follows it.
    await answer(f, observed, "two");
    const deadline = Date.now() + 8_000;
    while (Date.now() < deadline && !frames.some((frame) => frame.includes("SECOND")))
      await new Promise((resolve) => setTimeout(resolve, 25));
    // Resumed after the last entry it had sent: updates only, never a second snapshot.
    const after = frames.slice(beforeFailure).map((frame) => JSON.parse(frame) as { type: string });
    expect(after.length).toBeGreaterThan(0);
    expect(after.every((frame) => frame.type === "update")).toBe(true);
    expect(frames.slice(beforeFailure).some((frame) => frame.includes("SECOND"))).toBe(true);
    expect(frames.slice(beforeFailure).some((frame) => frame.includes('"one"'))).toBe(false);
    expect(
      observed.messages.some(
        (message) => message.type === "message_end" && JSON.stringify(message).includes("SECOND"),
      ),
    ).toBe(true);
    stop();
    observed.unsubscribe();
  }, 20_000);

  it("ends the session with the error when a failed store cannot reopen", async () => {
    const opening = vi.spyOn(SessionHost.prototype, "open");
    const f = await fixture([fauxAssistantMessage("FIRST")]);
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    await answer(f, observed, "one");
    const host = opening.mock.contexts[0] as SessionHost;
    host.storage.commit = async () => {
      throw new Error("disk I/O error");
    };
    // Every reopen attempt fails until the test says the store would open again.
    let malformed = true;
    const proto = SessionHost.prototype as unknown as { openInner: () => Promise<unknown> };
    const realOpenInner = proto.openInner;
    const openInner = vi.spyOn(proto, "openInner");
    openInner.mockImplementation(function (this: unknown) {
      return malformed
        ? Promise.reject(new Error("database disk image is malformed"))
        : realOpenInner.call(this);
    });
    const ended = observed.next((message) => message.type === "session_ended");
    await expect(f.manager.sendPrompt(f.session.id, "lost")).rejects.toThrow();
    // A caller that waits on the recovering host (a Stop, a stream attach) is refused after
    // the give-up instead of reopening a host the runtime no longer tracks. Recovery starts once
    // the failed Harness's `closed` settles, which can follow the failing call's rejection; the
    // first reopen attempt shows it is under way.
    await vi.waitFor(() => expect(openInner).toHaveBeenCalled());
    const waiter = host.open();
    expect(await ended).toMatchObject({ reason: "store_failed" });
    await expect(waiter).rejects.toThrow(/could not reopen/);
    expect(observed.messages).toContainEqual(
      expect.objectContaining({
        type: "error",
        error: expect.stringContaining("database disk image is malformed"),
      }),
    );
    expect(f.manager.isActive(f.session.id)).toBe(false);
    expect(openInner).toHaveBeenCalledTimes(3);
    // The lock is free: the next open builds one fresh host for the store.
    malformed = false;
    expect(host.runtime.host(host.storeId)).toBeUndefined();
    const fresh = await host.runtime.openHost(host.storeId);
    expect(fresh).not.toBe(host);
    await fresh.close();
    observed.unsubscribe();
  }, 20_000);

  it("writes the failure card before a prompt sent immediately after the failure", async () => {
    const models = createModels();
    const faux = fauxProvider();
    faux.setResponses([
      fauxAssistantMessage("", {
        stopReason: "error",
        errorMessage: "provider exploded before an answer",
      }),
      fauxAssistantMessage("Later answer"),
    ]);
    models.setProvider(faux.provider);
    const harness = await Harness.open(
      new MemoryStorage(),
      {
        models,
        registry: createRegistry(),
        settings: { compaction: { enabled: false }, retry: { enabled: false } },
      },
      context,
    );
    harnesses.push(harness);
    const conversation = await harness.createConversation(
      {
        ownership: { kind: "ownerless" },
        agent: { model: { provider: "faux", modelId: "faux-1" } },
      },
      context,
    );
    const failed = await conversation.submit(
      { type: "input", content: "fail this turn", requestId: "fail-then-prompt" },
      context,
    );
    const settled = await failed.wait(context);
    expect(settled).toMatchObject({ type: "input", status: "unanswered", reason: "model_error" });
    await conversation.waitForIdle(context);
    const failure = (await harness.snapshot(LiveDoc, conversation.id, context))?.runFailure;
    expect(failure).toMatchObject({ reason: "model_error", inputs: [settled.id] });

    // No await between these two: the card commit must already be on the session
    // line before the prompt's admission can queue.
    const card = recordRunFailure(conversation, failure!);
    const next = conversation.submit(
      { type: "input", content: "next question", requestId: "next-question" },
      context,
    );
    await card;
    await next;

    const entries = (await conversation.entries({}, 20, undefined, context)).items;
    const row = entries.find((entry) => entry.kind === DURABLE_FAILURE_ENTRY_KIND);
    const user = entries.find(
      (entry) =>
        entry.model?.[0]?.role === "user" &&
        JSON.stringify(entry.model[0].content).includes("next question"),
    );
    expect(row?.id).toBeDefined();
    expect(user?.id).toBeDefined();
    expect(row!.id).toBeLessThan(user!.id);
  });

  it("reconciles a crash-before-card failure through the retained harness storage", async () => {
    const errorText = "died before the failure card";
    const f = await fixture(
      [fauxAssistantMessage("", { stopReason: "error", errorMessage: errorText })],
      { settings: { retry: { enabled: false } } },
    );
    const durable = await (f.manager as unknown as { durableHarness: Promise<DurableHarness> })
      .durableHarness;
    const host = await durable.openHost(f.session.id, { cwd: f.dir });
    const { harness } = await host.open();
    const storage = host.storage;
    const taskScans: Array<{ query: unknown; cursor: unknown }> = [];
    const scanTasks = storage.scanTasks.bind(storage);
    storage.scanTasks = (async (query, limit, cursor, callContext) => {
      taskScans.push({ query, cursor });
      return scanTasks(query, limit, cursor, callContext);
    }) as typeof storage.scanTasks;

    const conversation = await harness.createConversation(
      {
        ownership: { kind: "ownerless" },
        agent: { model: { provider: "faux", modelId: "faux-1" }, cwd: f.dir },
      },
      context,
    );
    const failed = await conversation.submit(
      { type: "input", content: "fail before attach", requestId: "crash-before-card" },
      context,
    );
    expect(await failed.wait(context)).toMatchObject({
      status: "unanswered",
      reason: "model_error",
    });
    await conversation.waitForIdle(context);
    expect(
      (await conversation.entries({}, 20, undefined, context)).items.some(
        (entry) => entry.kind === DURABLE_FAILURE_ENTRY_KIND,
      ),
    ).toBe(false);

    f.session.serverDurable = { storeId: f.session.id, conversationId: conversation.id };
    f.storage.saveSession(f.session);
    await f.manager.startSession(f.session.id, f.workspace);

    const isCard = (event: TraceEvent) =>
      event.presentation?.accent === "error" &&
      event.presentation.body?.includes(errorText) === true;
    const reconcileScans = () =>
      taskScans.filter(
        (scan) =>
          scan.query !== null &&
          typeof scan.query === "object" &&
          !Array.isArray(scan.query) &&
          Object.keys(scan.query).length === 1 &&
          "conversationId" in scan.query,
      );
    expect(reconcileScans().some((scan) => scan.cursor === undefined)).toBe(true);
    expect(
      (await f.manager.durableAccess.getServerDurableTrace(f.session.id, "full"))!.filter(isCard),
    ).toHaveLength(1);

    taskScans.length = 0;
    await f.manager.stopSession(f.session.id);
    await f.manager.startSession(f.session.id, f.workspace);
    const resumed = reconcileScans();
    expect(resumed).toEqual([
      { query: { conversationId: conversation.id }, cursor: { after: expect.any(Number) } },
    ]);
    expect((resumed[0]!.cursor as { after: number }).after).toBeGreaterThan(0);
    expect(
      (await f.manager.durableAccess.getServerDurableTrace(f.session.id, "full"))!.filter(isCard),
    ).toHaveLength(1);
  }, 20_000);

  it("reconciles two historical faulted tasks on attach, once, and advances the watermark", async () => {
    const faults = ["first historical task fault", "second historical task fault"];
    const Fault = defineTask<{ label: string }, { phase: "run" }, null>({
      name: "oppi.test-historical-fault",
      version: 1,
      initial: () => ({ phase: "run" }),
      phases: {
        run: async (task) => {
          throw new Error(task.input.label);
        },
      },
      abort: (_task, runtime, callContext) =>
        runtime.commit(() => ({ status: "terminal", outcome: { status: "aborted" } }), callContext),
    });
    const f = await fixture([]);
    const durable = await (f.manager as unknown as { durableHarness: Promise<DurableHarness> })
      .durableHarness;
    const host = await durable.openHost(f.session.id, { cwd: f.dir });
    const { harness } = await host.open();
    durable.installExtension(
      defineExtension({ name: "oppi.test-historical-fault", tasks: [Fault] }),
    );
    const conversation = await harness.createConversation(
      {
        ownership: { kind: "ownerless" },
        agent: { model: { provider: "faux", modelId: "faux-1" }, cwd: f.dir },
      },
      context,
    );
    const taskIds = [];
    for (const label of faults) {
      taskIds.push(
        await conversation.commit(
          (tx) => tx.createTask(Fault, { label }, { ownership: { kind: "conversation" } }),
          context,
        ),
      );
    }
    for (const id of taskIds) {
      expect(await harness.waitForTask(id, context)).toMatchObject({
        state: { status: "terminal", outcome: { status: "faulted" } },
      });
    }
    expect(
      (await conversation.entries({}, 20, undefined, context)).items.some(
        (entry) => entry.kind === DURABLE_FAILURE_ENTRY_KIND,
      ),
    ).toBe(false);

    const storage = host.storage;
    const taskScans: Array<{ query: unknown; cursor: unknown }> = [];
    const scanTasks = storage.scanTasks.bind(storage);
    storage.scanTasks = (async (query, limit, cursor, callContext) => {
      taskScans.push({ query, cursor });
      return scanTasks(query, limit, cursor, callContext);
    }) as typeof storage.scanTasks;
    const reconcileScans = () =>
      taskScans.filter(
        (scan) =>
          scan.query !== null &&
          typeof scan.query === "object" &&
          !Array.isArray(scan.query) &&
          Object.keys(scan.query).length === 1 &&
          "conversationId" in scan.query &&
          (scan.query as { conversationId: ConversationId }).conversationId === conversation.id,
      );

    f.session.serverDurable = { storeId: f.session.id, conversationId: conversation.id };
    f.storage.saveSession(f.session);
    await f.manager.startSession(f.session.id, f.workspace);

    const isCard = (body: string) => (event: TraceEvent) =>
      event.presentation?.title === "Task failed" &&
      event.presentation.accent === "error" &&
      event.presentation.body === body;
    const trace = (await f.manager.durableAccess.getServerDurableTrace(f.session.id, "full"))!;
    for (const body of faults) expect(trace.filter(isCard(body))).toHaveLength(1);
    expect(reconcileScans().some((scan) => scan.cursor === undefined)).toBe(true);
    const examined = Math.max(...taskIds.map(Number));
    const mark = await harness.snapshot(FailureCardsDoc, conversation.id, context);
    expect(mark!.taskId).toBeGreaterThanOrEqual(examined);
    for (const id of taskIds) expect(mark!.open).not.toContain(Number(id));

    taskScans.length = 0;
    await f.manager.stopSession(f.session.id);
    await f.manager.startSession(f.session.id, f.workspace);
    const resumed = reconcileScans();
    expect(resumed).toEqual([
      { query: { conversationId: conversation.id }, cursor: { after: mark!.taskId } },
    ]);
    expect((resumed[0]!.cursor as { after: number }).after).toBeGreaterThan(0);
    const retrace = (await f.manager.durableAccess.getServerDurableTrace(f.session.id, "full"))!;
    for (const body of faults) expect(retrace.filter(isCard(body))).toHaveLength(1);
    const after = await harness.snapshot(FailureCardsDoc, conversation.id, context);
    expect(after!.taskId).toBeGreaterThanOrEqual(mark!.taskId);
    for (const id of taskIds) expect(after!.open).not.toContain(Number(id));
  }, 20_000);

  it("projects manual summary and start-time context tokens and resets cache state", async () => {
    const flush = vi.spyOn(
      SessionMessageQueueCoordinator.prototype,
      "schedulePostCompactionQueueFlush",
    );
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
    const active = (
      f.manager as unknown as { active: Map<string, { cacheMissTracker: { previous?: unknown } }> }
    ).active.get(f.session.id);
    // Existing SDK coordinator owns cache reset; verify the projected result reaches it.
    expect(active?.cacheMissTracker.previous).toBeDefined();
    const end = observed.next((message) => message.type === "compaction_end");
    await f.manager.runCommand(f.session.id, { type: "compact" });
    expect(await end).toMatchObject({
      aborted: false,
      willRetry: false,
      summary: "## Goal\nPreserve names",
      tokensBefore: expect.any(Number),
    });
    expect(active?.cacheMissTracker.previous).toBeUndefined();
    expect(flush).toHaveBeenCalledTimes(1);
    const message = observed.messages.find((item) => item.type === "compaction_end");
    expect(message?.type === "compaction_end" && message.tokensBefore).toBeGreaterThan(0);
    expect(f.manager.getActiveSession(f.session.id)?.changeStats?.compactionCount).toBe(1);
    observed.unsubscribe();
  });

  it.each([true, false])(
    "shows Pi's cache miss notice on a durable answer only when the setting is on (on=%s)",
    async (noticesShown) => {
      const f = await fixture([], { settings: { notices: { cacheMisses: noticesShown } } });
      const opening = vi.spyOn(SessionHost.prototype, "open");
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      const { harness } = await opening.mock.results[0]!.value;
      const conversation = (await harness.conversation(
        f.storage.getSession(f.session.id)!.serverDurable!.conversationId! as ConversationId,
        context,
      ))!;
      // An answer billed from a 100k-token cache read, then one that re-billed 100k tokens 7m later.
      const appendAnswer = async (
        text: string,
        timestamp: number,
        usage: { input: number; cacheRead: number; costInput: number },
      ) => {
        const ended = observed.next(
          (message) =>
            message.type === "message_end" &&
            message.role === "assistant" &&
            message.content === text,
        );
        await conversation.commit(async (tx) => {
          await tx.appendEntry(AssistantEntry, conversation.id, {
            model: [
              {
                ...fauxAssistantMessage(text),
                timestamp,
                usage: {
                  input: usage.input,
                  output: 0,
                  cacheRead: usage.cacheRead,
                  cacheWrite: 0,
                  totalTokens: usage.input + usage.cacheRead,
                  cost: {
                    input: usage.costInput,
                    output: 0,
                    cacheRead: 0,
                    cacheWrite: 0,
                    total: usage.costInput,
                  },
                },
              },
            ],
          });
        }, context);
        await ended;
      };
      const cacheMisses = () =>
        observed.messages.filter((message) => message.type === "cache_miss");

      await appendAnswer("first", 1_000, { input: 0, cacheRead: 100_000, costInput: 0 });
      expect(cacheMisses()).toEqual([]);
      await appendAnswer("second", 1_000 + 7 * 60_000, {
        input: 100_000,
        cacheRead: 0,
        costInput: 1,
      });
      expect(cacheMisses()).toEqual(
        noticesShown
          ? [
              expect.objectContaining({
                message: "Cache miss after 7m idle: 100k tokens re-billed (~$1.00)",
              }),
            ]
          : [],
      );
      observed.unsubscribe();
    },
    20_000,
  );

  it.each([
    { name: "shows the notice", noticesShown: true, compacted: false },
    { name: "shows none with the setting off", noticesShown: false, compacted: false },
    { name: "shows none after a saved compaction", noticesShown: true, compacted: true },
  ])(
    "compares the first live answer after a restart with the last saved one: $name",
    async ({ noticesShown, compacted }) => {
      const f = await fixture([], { settings: { notices: { cacheMisses: noticesShown } } });
      const opening = vi.spyOn(SessionHost.prototype, "open");
      await f.manager.startSession(f.session.id, f.workspace);
      const { harness } = await opening.mock.results[0]!.value;
      const conversation = (await harness.conversation(
        f.storage.getSession(f.session.id)!.serverDurable!.conversationId! as ConversationId,
        context,
      ))!;
      // Two answered turns an idle gap apart, as a session that went idle and came back leaves them.
      const [saved] = await conversation.commit(async (tx) => {
        const entries = [];
        for (const [text, timestamp, input, cacheRead] of [
          ["old", 1_000, 0, 100_000],
          ["older idle", 1_000 + 7 * 60_000, 100_000, 0],
        ] as const)
          entries.push(
            await tx.appendEntry(AssistantEntry, conversation.id, {
              model: [
                {
                  ...fauxAssistantMessage(text),
                  timestamp,
                  usage: {
                    input,
                    output: 0,
                    cacheRead,
                    cacheWrite: 0,
                    totalTokens: input + cacheRead,
                    cost: { input: 1, output: 0, cacheRead: 0, cacheWrite: 0, total: 1 },
                  },
                },
              ],
            }),
          );
        return entries;
      }, context);
      if (compacted)
        await conversation.commit(async (tx) => {
          await tx.appendEntry(CompactionEntry, conversation.id, {
            head: saved!.id,
            model: [{ role: "user", content: "<summary>s</summary>", timestamp: 2 }],
            data: { reason: "manual" },
          });
        }, context);
      await f.manager.stopSession(f.session.id);
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      // The restarted runtime has seen no answer yet: the first one is compared with the saved history.
      const ended = observed.next(
        (message) => message.type === "message_end" && message.content === "after attach",
      );
      await conversation.commit(async (tx) => {
        await tx.appendEntry(AssistantEntry, conversation.id, {
          model: [
            {
              ...fauxAssistantMessage("after attach"),
              timestamp: 1_000 + 20 * 60_000,
              usage: {
                input: 100_000,
                output: 0,
                cacheRead: 0,
                cacheWrite: 0,
                totalTokens: 100_000,
                cost: { input: 1, output: 0, cacheRead: 0, cacheWrite: 0, total: 1 },
              },
            },
          ],
        });
      }, context);
      await ended;
      expect(observed.messages.filter((message) => message.type === "cache_miss")).toEqual(
        noticesShown && !compacted
          ? [
              expect.objectContaining({
                message: "Cache miss after 13m idle: 100k tokens re-billed (~$1.00)",
              }),
            ]
          : [],
      );
      observed.unsubscribe();
    },
  );

  it("restarts a session with a long saved history without reading all of it", async () => {
    const f = await fixture([], { settings: { notices: { cacheMisses: true } } });
    // Counts the rows every Conversation hands out once `counting` is set, whichever Harness a
    // restart opens.
    let counting = false;
    let rowsRead = 0;
    const counted = new WeakSet<object>();
    const openHost = SessionHost.prototype.open;
    const opening = vi.spyOn(SessionHost.prototype, "open").mockImplementation(async function (
      this: SessionHost,
    ) {
      const opened = await openHost.call(this);
      if (!counted.has(opened.harness)) {
        counted.add(opened.harness);
        const conversationOf = opened.harness.conversation.bind(opened.harness);
        opened.harness.conversation = async (...args: Parameters<typeof conversationOf>) => {
          const found = await conversationOf(...args);
          if (found) {
            const entries = found.entries.bind(found);
            found.entries = async (...query: Parameters<typeof entries>) => {
              const page = await entries(...query);
              if (counting) rowsRead += page.items.length;
              return page;
            };
          }
          return found;
        };
      }
      return opened;
    });
    await f.manager.startSession(f.session.id, f.workspace);
    const { harness } = await opening.mock.results[0]!.value;
    const conversation = (await harness.conversation(
      f.storage.getSession(f.session.id)!.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    // Answers that each report cache use: the newest one alone is what a restart compares against.
    const answerCount = 300;
    await conversation.commit(async (tx) => {
      for (let index = 0; index < answerCount; index++)
        await tx.appendEntry(AssistantEntry, conversation.id, {
          model: [
            {
              ...fauxAssistantMessage(`answer ${index}`),
              timestamp: 1_000 + index,
              usage: {
                input: 10,
                output: 0,
                cacheRead: 100_000,
                cacheWrite: 0,
                totalTokens: 100_010,
                cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
              },
            },
          ],
        });
    }, context);
    await f.manager.stopSession(f.session.id);

    counting = true;
    await f.manager.startSession(f.session.id, f.workspace);
    expect(rowsRead).toBeLessThan(answerCount / 2);
  }, 20_000);

  it("suppresses recoverable overflow errors and projects compact-and-retry", async () => {
    const flush = vi.spyOn(
      SessionMessageQueueCoordinator.prototype,
      "schedulePostCompactionQueueFlush",
    );
    const f = await fixture(
      [
        fauxAssistantMessage("Old context ".repeat(50)),
        fauxAssistantMessage("", {
          stopReason: "error",
          errorMessage: "prompt is too long: 999999 tokens",
        }),
        fauxAssistantMessage("Overflow summary"),
        fauxAssistantMessage("FRESH ANSWER"),
      ],
      { settings: compactionSettings },
    );
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    await answer(f, observed, "first");
    await answer(f, observed, "overflow");
    expect(observed.messages.filter((message) => message.type === "error")).toEqual([]);
    expect(flush).not.toHaveBeenCalled();
    expect(observed.messages.filter((message) => message.type === "compaction_end")).toEqual([
      expect.objectContaining({
        aborted: false,
        willRetry: true,
        summary: "Overflow summary",
        tokensBefore: expect.any(Number),
      }),
    ]);
    expect(
      observed.messages.filter(
        (message) => message.type === "message_end" && message.role === "assistant",
      ),
    ).toHaveLength(2);
    expect(f.manager.getActiveSession(f.session.id)?.changeStats?.compactionCount).toBe(1);
    observed.unsubscribe();
  });

  it("emits held compaction_end before a follow-up starts in the same placement batch", async () => {
    let entered!: () => void;
    let release!: () => void;
    const started = new Promise<void>((resolve) => {
      entered = resolve;
    });
    const held = new Promise<void>((resolve) => {
      release = resolve;
    });
    const f = await fixture(
      [
        fauxAssistantMessage("Old context ".repeat(50)),
        fauxAssistantMessage("Recent"),
        async (_transcript, options) => {
          entered();
          await Promise.race([
            held,
            new Promise<void>((_resolve, reject) => {
              options!.signal!.addEventListener("abort", () => reject(options!.signal!.reason), {
                once: true,
              });
            }),
          ]);
          return fauxAssistantMessage("Finished turn");
        },
        fauxAssistantMessage("Later summary"),
        fauxAssistantMessage("FOLLOWUP ANSWER"),
      ],
      { settings: compactionSettings },
    );
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    await answer(f, observed, "first");
    await answer(f, observed, "second");
    const turnEnd = observed.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "held generation");
    await started;
    const { harness } = await opening.mock.results[0]!.value;
    const conversation = await harness.conversation(
      f.storage.getSession(f.session.id)!.serverDurable!.conversationId,
      context,
    );
    const raw = await conversation.watch(context);
    const values: ConversationView[] = [];
    raw.start(async (call) => {
      if (call.kind === "value") values.push(call.value);
    });
    // The held run: the placement must end it.
    const heldRun = (raw.value.docs["pi.live"] as LiveState | undefined)?.run;
    expect(heldRun).toBeDefined();
    const compactEnd = observed.next((message) => message.type === "compaction_end");
    const id = await conversation.compact(undefined, context);
    const task = await harness.waitForTask(id, context);
    expect(task.state.outcome.status).toBe("completed");
    expect(observed.messages.filter((message) => message.type === "compaction_end")).toHaveLength(
      0,
    );
    const followUpAnswer = observed.next(
      (message) => message.type === "text_delta" && message.delta === "FOLLOWUP ANSWER",
    );
    await f.manager.sendFollowUp(f.session.id, "follow-up in placement batch");
    const placementStart = observed.messages.length;
    release();
    await turnEnd;
    expect(await compactEnd).toMatchObject({
      summary: "Later summary",
      aborted: false,
      willRetry: false,
      tokensBefore: expect.any(Number),
    });
    await followUpAnswer;
    await raw.stop();
    // The summary, the follow-up, and the next run land in one commit.
    const placement = values.find((value) =>
      value.entries.some((entry) => entry.kind === "pi.compaction"),
    );
    expect(placement).toBeDefined();
    const summary = placement!.entries.find((entry) => entry.kind === "pi.compaction")!;
    expect(
      placement!.entries.some((entry) => entry.kind === "pi.user" && entry.id > summary.id),
    ).toBe(true);
    // The held run ended in that same value: the run there is the follow-up's.
    const run = (placement!.docs["pi.live"] as LiveState | undefined)?.run;
    expect(run).toBeDefined();
    expect(run!.inputs[0]).not.toBe(heldRun!.inputs[0]);
    // No value between the held run and the placement shows the conversation idle.
    const before = values.slice(0, values.indexOf(placement!));
    expect(
      before.every(
        (value) =>
          (value.docs["pi.live"] as LiveState | undefined)?.run?.inputs[0] === heldRun!.inputs[0],
      ),
    ).toBe(true);
    const messages = observed.messages.slice(placementStart);
    const compactIndex = messages.findIndex((message) => message.type === "compaction_end");
    const followUpIndex = messages.findIndex(
      (message) => message.type === "message_end" && message.role === "user",
    );
    const startIndex = messages.findIndex((message) => message.type === "agent_start");
    expect(compactIndex).toBeGreaterThanOrEqual(0);
    expect(followUpIndex).toBeGreaterThan(compactIndex);
    expect(startIndex).toBeGreaterThan(compactIndex);
    expect(messages.filter((message) => message.type === "compaction_end")).toHaveLength(1);
    observed.unsubscribe();
  });

  it("projects failed compaction without counting it", async () => {
    const f = await fixture(
      [
        fauxAssistantMessage("Old context ".repeat(50)),
        fauxAssistantMessage("Latest"),
        fauxAssistantMessage("", { stopReason: "error", errorMessage: "invalid summary request" }),
      ],
      { settings: compactionSettings },
    );
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    await answer(f, observed, "first");
    await answer(f, observed, "second");
    const end = observed.next((message) => message.type === "compaction_end");
    await expect(f.manager.runCommand(f.session.id, { type: "compact" })).rejects.toThrow();
    expect(await end).toMatchObject({
      aborted: false,
      willRetry: false,
      errorMessage: expect.stringContaining("invalid summary request"),
    });
    expect(f.manager.getActiveSession(f.session.id)?.changeStats?.compactionCount).toBeUndefined();
    observed.unsubscribe();
  });

  it("shows a failed blocking compaction once: on its row, without a second error", async () => {
    const f = await fixture(
      [
        fauxAssistantMessage("Old context ".repeat(200)),
        fauxAssistantMessage("", { stopReason: "error", errorMessage: "invalid summary request" }),
      ],
      {
        settings: {
          // Anything past the first answer is over the blocking threshold.
          compaction: { enabled: true, keepRecentTokens: 1, reserveTokens: 127_900 },
          retry: { enabled: false },
        },
      },
    );
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    await answer(f, observed, "first");
    const end = observed.next((message) => message.type === "compaction_end");
    await f.manager.sendPrompt(f.session.id, "needs room");
    expect(await end).toMatchObject({
      errorMessage: expect.stringContaining("invalid summary request"),
    });
    const trace = async (): Promise<TraceEvent[]> =>
      (await f.manager.durableAccess.getServerDurableTrace(f.session.id, "full"))!.filter(
        (event) => event.presentation?.title === "Run failed",
      );
    const deadline = Date.now() + 8_000;
    while (Date.now() < deadline && (await trace()).length === 0)
      await new Promise((resolve) => setTimeout(resolve, 25));
    // The card keeps the failure in history; live, the compaction row already said it.
    expect(await trace()).toEqual([
      expect.objectContaining({
        presentation: expect.objectContaining({
          body: expect.stringMatching(/^Compaction failed: .*invalid summary request/),
        }),
      }),
    ]);
    await new Promise((resolve) => setTimeout(resolve, 100));
    expect(observed.messages.filter((message) => message.type === "error")).toEqual([]);
    observed.unsubscribe();
  });

  it("projects cancelled compaction without counting it", async () => {
    let entered!: () => void;
    const summarizing = new Promise<void>((resolve) => {
      entered = resolve;
    });
    const opening = vi.spyOn(SessionHost.prototype, "open");
    const f = await fixture(
      [
        fauxAssistantMessage("Old context ".repeat(50)),
        fauxAssistantMessage("Latest"),
        async (_transcript, options) => {
          entered();
          return new Promise((_resolve, reject) => {
            options!.signal!.addEventListener("abort", () => reject(options!.signal!.reason), {
              once: true,
            });
          });
        },
      ],
      { settings: compactionSettings },
    );
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    await answer(f, observed, "first");
    await answer(f, observed, "second");
    const end = observed.next((message) => message.type === "compaction_end");
    const compact = f.manager.runCommand(f.session.id, { type: "compact" });
    const rejected = expect(compact).rejects.toThrow();
    await summarizing;
    const { harness } = await opening.mock.results[0]!.value;
    const task = (await harness.inspect(context)).tasks.find(
      (item: { record: { kind: string } }) => item.record.kind === "pi.compaction",
    );
    expect(task).toBeDefined();
    await harness.abortTask(task!.record.id, context);
    expect(await end).toMatchObject({ aborted: true, willRetry: false });
    await rejected;
    expect(f.manager.getActiveSession(f.session.id)?.changeStats?.compactionCount).toBeUndefined();
    observed.unsubscribe();
  });

  it.each(["crash", "stop", "crash-then-stop"])(
    "hides crash-retried partials but keeps user Stop in live and trace (%s)",
    async (mode) => {
      const stop = mode === "stop";
      const f = await fixture(
        [
          fauxAssistantMessage("INTERRUPTED partial ".repeat(100)),
          fauxAssistantMessage("FRESH COMPLETE"),
        ],
        { slow: true },
      );
      await f.manager.startSession(f.session.id, f.workspace);
      let observed = observe(f.manager, f.session.id);
      const partial = observed.next((message) => message.type === "text_delta");
      await f.manager.sendPrompt(f.session.id, "original");
      await partial;
      if (stop) {
        const end = observed.next((message) => message.type === "agent_end");
        await f.manager.sendAbort(f.session.id);
        await end;
      } else {
        recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.session.id)!]);
        await f.manager.close();
        managers.splice(managers.indexOf(f.manager), 1);
        const models = f.faux;
        models.setResponses([
          fauxAssistantMessage(
            mode === "crash-then-stop" ? "FRESH regenerated partial ".repeat(100) : "FRESH",
          ),
        ]);
        const restarted = new SessionManager(new Storage(f.dir));
        managers.push(restarted);
        let end!: Promise<ServerMessage>;
        let retriedPartial!: Promise<ServerMessage>;
        const start = restoreStarts(restarted).startSessionNow.bind(restarted);
        vi.spyOn(restoreStarts(restarted), "startSessionNow").mockImplementation(
          async (id, workspace) => {
            const result = await start(id, workspace);
            observed = observe(restarted, id);
            end = observed.next((message) => message.type === "agent_end");
            if (mode === "crash-then-stop")
              retriedPartial = observed.next((message) => message.type === "text_delta");
            return result;
          },
        );
        await restarted.resumeDurableSessions();
        if (mode === "crash-then-stop") {
          await retriedPartial;
          await restarted.sendAbort(f.session.id);
        }
        await end;
        f.manager = restarted;
      }
      const ends = observed.messages.filter(
        (message) => message.type === "message_end" && message.role === "assistant",
      );
      expect(ends).toHaveLength(1);
      const service = new SessionTraceService({
        storage: f.storage,
        sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
        ensureSessionContextWindow: (session) => session,
        mobileRenderers: f.manager.mobileRenderer,
      });
      const result = await service.getSessionWithTrace({ session: f.session });
      const assistants = result.trace.filter((event) => event.type === "assistant");
      expect(assistants).toHaveLength(1);
      expect(assistants[0]?.text).toContain(stop ? "INTE" : "FRES");
      observed.unsubscribe();
    },
  );
});
// Argument shapes models sent ask in recorded durable sessions.
describe("ask arguments", () => {
  const ask = toolNamed(DurableAsk.tools, "ask");
  const option = { value: "repo", label: "Fix it in the repo", description: "Recommended" };

  it("takes the recorded shapes, including a question that carries its own allowCustom", () => {
    for (const args of [
      { questions: [{ id: "auth", question: "Which account?", options: [option] }] },
      {
        questions: [
          {
            id: "extras",
            question: "Which extras?",
            multiSelect: true,
            options: [option, { value: "docs", label: "Docs" }],
          },
        ],
        allowCustom: false,
      },
      {
        questions: [
          {
            allowCustom: true,
            id: "spawner",
            question: "How?",
            multiSelect: false,
            options: [option],
          },
        ],
      },
    ])
      expect(toolArguments(ask, args)).toEqual(args);
  });

  it("rejects a field ask does not have outside a question", () => {
    expect(() =>
      toolArguments(ask, {
        questions: [{ id: "q", question: "Q?", options: [option] }],
        title: "T",
      }),
    ).toThrow("title: unknown field");
    expect(() =>
      toolArguments(ask, {
        questions: [{ id: "q", question: "Q?", options: [{ ...option, recommended: true }] }],
      }),
    ).toThrow("questions.0.options.0.recommended: unknown field");
  });
});
