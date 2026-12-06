import { execFileSync } from "node:child_process";
import { mkdirSync, existsSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import {
  fauxProvider,
  fauxAssistantMessage,
  fauxText,
  fauxToolCall,
  fauxThinking,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";
import { obj } from "@earendil-works/pi-schema";
import { createModels } from "@earendil-works/pi-ai/models";
import {
  Harness,
  MemoryStorage,
  createRegistry,
  ToolTask,
  AssistantEntry,
  AgentDoc,
  UserEntry,
  CompactionEntry,
  InboxDoc,
  LiveDoc,
  defineDocFamily,
  defineExtension,
  defineTask,
  type ConversationId,
  type ConversationRetryPolicy,
  type ConversationView,
  type LiveState,
  type EntryId,
  type Storage as DurableStorage,
  type ToolExecutionApi,
  type ToolRegistration,
  defineTool,
  hook,
} from "@earendil-works/pi-durable";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import {
  getCurrentSystemMessage,
  getCurrentSystemPrompt,
} from "@earendil-works/pi-ai/utils/transcript";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { SdkBackend } from "../src/sdk-backend.js";
import { resolveSandboxGuestCwd } from "../src/workspace-folder.js";
import type { GondolinVm } from "../src/gondolin-ops.js";
import { DurableBackend, DurableNotSupportedError } from "../src/durable-backend.js";
import {
  declareProviderPromptReporter,
  dropProviderPromptSource,
  providerPromptSource,
} from "../src/prompt-sections.js";
import { Storage } from "../src/storage.js";
import { SessionManager } from "../src/sessions.js";
import { SessionRuntimes } from "../src/runtime-router.js";
import type { WorkspaceRuntime } from "../src/workspace-runtime.js";
import { DurableHarness, DurableRuntime, SessionHost } from "../src/durable-harness.js";
import { durableStoreDir, durableStoreLockPath } from "../src/durable-store.js";
import { OppiAgentDoc } from "../src/durable-agent.js";
import {
  DURABLE_FAILURE_ENTRY_KIND,
  FailureCardsDoc,
  recordRunFailure,
} from "../src/durable-failure-cards.js";
import { SessionTraceService } from "../src/session-trace-service.js";
import { readDurableSessionEntries, readDurableTrace } from "../src/durable-history.js";
import { DurableBranchesDoc } from "../src/durable-branches.js";
import { SessionAgentEventCoordinator } from "../src/session-agent-events.js";
import { SessionStopCoordinator } from "../src/session-stop.js";
import { shareAvailability } from "../src/session-share.js";
import { SessionMessageQueueCoordinator } from "../src/session-queue.js";
import {
  queueOrphanedSessionsForRestart,
  recordLiveSessionsForRestart,
} from "../src/session-restart-resume.js";
import type {
  ChatAttachmentRef,
  PromptContextItem,
  ServerMessage,
  Session,
  Workspace,
} from "../src/types.js";
import { renderPromptContext } from "../src/prompt-context.js";
import type { ProgramStatusSync } from "../src/program-status.js";
import type { ServerTelemetry } from "../src/telemetry/server-telemetry.js";
import { LayoutFiles } from "../src/layout-files.js";
import { DurableClassicEvents, type ClassicFrame } from "../src/durable-classic-events.js";
import { DurableAsk } from "../plugins/ask/server.js";
import { DurableWorkingWords } from "../plugins/working-words/server.js";
import { DurableBackgroundJobs } from "../plugins/background-jobs/server.js";
import { DurableJobs } from "../plugins/background-jobs/contract.js";
import { GondolinExecutionEnv } from "../src/durable-gondolin-env.js";
import { SdkUiBridge } from "../src/sdk-ui-bridge.js";
import {
  answerUI,
  cancelAllUI,
  DurableUI,
  DurableInputCards,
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
import type { TracePageResult } from "../src/trace-paging.js";
import type { TraceOutlineResult } from "../src/trace-outline.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";
import { featuresOn } from "./harness/durable-features.js";
import { makeTempDir } from "./harness/temp-dir.js";
import { imageSize, pngFixture } from "./harness/image-fixtures.js";
import { IMAGE_MAX_EDGE } from "../src/coding-tools.js";
import { toolArguments, toolNamed } from "./helpers/tool-arguments.js";

const TURN_METRICS = new Set([
  "server.turn",
  "server.turn_ttft",
  "server.turn_usage",
  "server.tool_call",
  "server.compaction",
  "server.auto_retry",
]);

const managers: SessionManager[] = [];
const harnesses: Harness[] = [];
const harnessStorage = new WeakMap<Harness, DurableStorage>();
// Durable sessions discover Skills and AGENTS files under the agent dir: never the developer's.
const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
beforeEach(() => {
  process.env.PI_CODING_AGENT_DIR = makeTempDir("oppi-server-durable-agent-");
});
afterEach(async () => {
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  await Promise.all(harnesses.splice(0).map((harness) => harness.close(context)));
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
});

async function fixture(
  responses: FauxResponseStep[],
  options?: {
    slow?: boolean;
    settings?: Parameters<typeof SettingsManager.inMemory>[0];
    /** The workspace's folder, when not the fixture's data folder. */
    hostMount?: string;
    metrics?: ServerTelemetry;
  },
) {
  const dir = makeTempDir("oppi-server-durable-test-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider(
    options?.slow ? { tokensPerSecond: 10, tokenSize: { min: 1, max: 1 } } : {},
  );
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
      ...options?.settings,
    }),
  );
  const storage = new Storage(dir);
  // These tests exercise `ask`, background jobs, and `subagent`, which ship off.
  storage.mutateConfig(() => ({
    experimental: { serverDurable: true, durableExtensions: featuresOn() },
  }));
  const workspace = storage.createWorkspace({
    name: "Durable proof",
    hostMount: options?.hostMount ?? dir,
  });
  const session = createDurableSession(storage, "Durable proof");
  session.workspaceId = workspace.id;
  storage.saveSession(session);
  const manager = new SessionManager(storage, options?.metrics);
  managers.push(manager);
  await manager.resumeDurableSessions();
  return { dir, models, faux, storage, workspace, session, manager };
}

function observe(manager: SessionManager, sessionId: string) {
  const messages: ServerMessage[] = [];
  const pending = new Set<{
    predicate: (message: ServerMessage) => boolean;
    resolve: (message: ServerMessage) => void;
  }>();
  const unsubscribe = manager.subscribe(sessionId, (message) => {
    messages.push(message);
    for (const waiter of pending)
      if (waiter.predicate(message)) {
        pending.delete(waiter);
        waiter.resolve(message);
      }
  });
  return {
    messages,
    unsubscribe,
    next(predicate: (message: ServerMessage) => boolean): Promise<ServerMessage> {
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
          pending.delete(waiter);
          reject(
            new Error(
              `Expected durable projection event; observed ${messages.map((message) => message.type).join(",")}`,
            ),
          );
        }, 8_000);
        const waiter = {
          predicate,
          resolve: (message: ServerMessage) => {
            clearTimeout(timer);
            resolve(message);
          },
        };
        pending.add(waiter);
      });
    },
  };
}

/** The statuses the session's summaries told a subscriber, in order, without repeats. */
function statusesOf(messages: readonly ServerMessage[]): string[] {
  const statuses: string[] = [];
  for (const message of messages) {
    const status = message.type === "session_summary" ? message.summary.status : undefined;
    if (status && status !== statuses.at(-1)) statuses.push(status);
  }
  return statuses;
}

async function openHarness(
  dir: string,
  models: ModelRuntime,
  tool?: ToolRegistration,
  retry?: Partial<ConversationRetryPolicy>,
): Promise<Harness> {
  const registry = createRegistry();
  registry.install(CodingTools);
  registry.install(DurableAsk);
  registry.install(DurableWorkingWords);
  registry.install(DurableBackgroundJobs);
  if (tool) registry.install({ name: "restart-proof", tools: [tool] });
  const storage = await openNodeSqliteStorage(join(dir, "restart.sqlite"));
  const harness = await Harness.open(
    storage,
    {
      models,
      registry,
      env: ({ cwd }) => new NodeExecutionEnv({ cwd: cwd ?? dir }),
      settings: { compaction: { enabled: false }, ...(retry ? { retry } : {}) },
    },
    context,
  );
  harnessStorage.set(harness, storage);
  harnesses.push(harness);
  return harness;
}

/**
 * Once `conversationId`'s request is in flight in storage, the store's files as a dead process
 * leaves them, in a new directory: no close, which would resend the request instead.
 */
async function crashImage(
  harness: Harness,
  conversationId: ConversationId,
  dir: string,
): Promise<string> {
  await vi.waitFor(
    async () => {
      const live = await harness.snapshot(LiveDoc, conversationId, context);
      const task = live?.run && (await harness.getTask(live.run.taskId, context));
      expect((task?.state as { checkpoint?: { phase?: string } })?.checkpoint?.phase).toBe(
        "request",
      );
      expect(live?.generation?.message).toBeDefined();
    },
    { timeout: 5_000 },
  );
  const crashed = makeTempDir("oppi-server-durable-crash-");
  for (const suffix of ["", "-wal", "-shm"])
    if (existsSync(join(dir, `restart.sqlite${suffix}`)))
      writeFileSync(
        join(crashed, `restart.sqlite${suffix}`),
        readFileSync(join(dir, `restart.sqlite${suffix}`)),
      );
  return crashed;
}

type RestoreStart = (sessionId: string, workspace?: Workspace) => Promise<Session>;

/** The start a startup restore makes for each queued session, for `vi.spyOn` to wrap. */
function restoreStarts(manager: SessionManager): { startSessionNow: RestoreStart } {
  return manager as unknown as { startSessionNow: RestoreStart };
}

/** Enrolled as an `engine: "durable"` create leaves it: durable, not yet bound. */
function createDurableSession(storage: Storage, name: string): Session {
  const session = storage.createSession(name, "faux/faux-1");
  session.serverDurable = { storeId: session.id };
  storage.saveSession(session);
  return session;
}

/** The sessions routes over `manager`, with the runtime router's stop, as the server builds them. */
function sessionRoute(manager: SessionManager, storage: Storage) {
  const dispatch = createSessionRoutes(
    {
      storage,
      sessions: manager,
      sessionRuntimes: Object.assign(Object.create(manager) as SessionManager, {
        stopSessionIfActive: async (sessionId: string) => {
          if (manager.isActive(sessionId)) await manager.stopSession(sessionId);
        },
      }),
      ensureSessionContextWindow: (session: Session) => session,
    } as unknown as RouteContext,
    createRouteHelpers(),
  );
  return async (method: string, path: string, body?: unknown) => {
    const res = makeResponse();
    await dispatch({
      method,
      path,
      url: new URL(path, "http://localhost"),
      req: makeRequest(body),
      res: res as never,
    });
    return res;
  };
}

function attachHost(
  runtime: DurableHarness,
  harness: Harness,
  models: ModelRuntime,
  storeId: string,
): Promise<SessionHost> {
  const storage = harnessStorage.get(harness);
  if (!storage) throw new Error("test harness has no retained storage");
  return runtime.attachOpened(
    storeId,
    { harness, storage, models },
    { createdAt: Date.now(), cwd: runtime.dataDir },
  );
}

/** Prototype `openHost` mocks skip session.sqlite, so retain the harness storage on the runtime. */
function mockDurableOpen(harness: Harness, models: ModelRuntime) {
  let current = harness;
  const spy = vi.spyOn(DurableHarness.prototype, "openHost").mockImplementation(async function (
    this: DurableHarness,
    storeId: string,
  ) {
    const existing = this.host(storeId);
    if (existing?.isOpen) {
      await existing.open();
      return existing;
    }
    const host = await attachHost(this, current, models, storeId);
    await this.onHostOpened?.(host);
    return host;
  });
  return Object.assign(spy, {
    use(next: Harness) {
      current = next;
    },
  });
}

async function backend(harness: Harness, models: ModelRuntime, session: Session, dataDir: string) {
  const runtime = new DurableHarness(dataDir);
  // Background jobs and `ask` ship off: these tests turn them on, as the fixture's config does.
  runtime.bind({ extensionSwitches: featuresOn });
  const host = await attachHost(
    runtime,
    harness,
    models,
    session.serverDurable?.storeId ?? session.id,
  );
  await host.releaseResume();
  const result = await DurableBackend.create({
    harness,
    host,
    models,
    session,
    dataDir,
    persistBinding: () => {},
    onEvent: () => {},
    onRunState: () => {},
  });
  result.startEvents();
  return result;
}

async function crashedQueuedTools(f: Awaited<ReturnType<typeof fixture>>) {
  const sessions = [f.session, createDurableSession(f.storage, "Queued tool B")];
  const secondWorkspace = f.storage.createWorkspace({
    name: "Second crash workspace",
    hostMount: f.dir,
  });
  const effects: number[] = [];
  let recovering = false;
  let count = 0;
  let allEntered!: () => void;
  const entered = new Promise<void>((resolve) => {
    allEntered = resolve;
  });
  const tool: ToolRegistration = {
    name: "startup_counter",
    description: "Controlled tool recovery",
    parameters: obj({}),
    replay: "safe",
    async execute(_args, api, callContext) {
      if (!recovering) {
        if (++count === sessions.length) allEntered();
        await new Promise<void>((_resolve, reject) => {
          callContext.abortSignal!.addEventListener(
            "abort",
            () => reject(callContext.abortSignal!.reason),
            { once: true },
          );
        });
      }
      effects.push(api.conversationId);
      return { output: [{ type: "text", text: "counted" }] };
    },
  };
  let harness = await openHarness(f.dir, f.models, tool);
  const tasks = [];
  for (const [index, session] of sessions.entries()) {
    const conversation = await harness.createConversation(
      {
        ownership: { kind: "ownerless" },
        agent: { model: { provider: "faux", modelId: "faux-1" }, tools: [tool], cwd: f.dir },
      },
      context,
    );
    session.workspaceId = index === 0 ? f.workspace.id : secondWorkspace.id;
    // One store, as the one Harness `mockDurableOpen` serves: startup restores both together.
    session.serverDurable = { storeId: sessions[0]!.id, conversationId: conversation.id };
    session.status = "busy";
    f.storage.saveSession(session);
    tasks.push(
      await conversation.commit(async (tx) => {
        const assistant = await tx.appendEntry(AssistantEntry, conversation.id, {
          model: [
            {
              role: "assistant",
              content: [fauxToolCall(tool.name, {}, { id: "startup" })],
              api: "faux",
              provider: "faux",
              model: "faux-1",
              usage: {
                input: 0,
                output: 0,
                cacheRead: 0,
                cacheWrite: 0,
                totalTokens: 0,
                cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
              },
              stopReason: "toolUse",
              timestamp: 1,
            },
          ],
        });
        return tx.createTask(
          ToolTask,
          { assistant: assistant.id, callId: "startup" },
          { ownership: { kind: "conversation" } },
        );
      }, context),
    );
  }
  harness.resume();
  await entered;
  await harness.close(context);
  harnesses.splice(harnesses.indexOf(harness), 1);
  recovering = true;
  harness = await openHarness(f.dir, f.models, tool);
  mockDurableOpen(harness, f.models);
  vi.spyOn(f.storage, "listSessions").mockImplementation(() =>
    sessions.map((session) => f.storage.getSession(session.id)!),
  );
  queueOrphanedSessionsForRestart(f.storage);
  return { sessions, secondWorkspace, effects, harness, tasks };
}

describe("server durable managed runtime", () => {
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

  const compactionSettings = {
    compaction: { enabled: true, keepRecentTokens: 1, reserveTokens: 100, backgroundTokens: 0 },
    retry: { enabled: true, maxRetries: 2, baseDelayMs: 20 },
  };

  async function answer(
    f: Awaited<ReturnType<typeof fixture>>,
    observed: ReturnType<typeof observe>,
    text: string,
  ) {
    const end = observed.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, text);
    await end;
  }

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
  it("enrolls sandbox sessions without SDK fallback, reads guest images and refuses runtime changes", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [
          fauxToolCall("write", { path: "note.txt", content: "guest only" }),
          fauxToolCall("read", { path: "image.png" }),
        ],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("done"),
    ]);
    f.workspace.runtime = "sandbox";
    f.storage.updateWorkspace(f.workspace.id, { runtime: "sandbox" });
    const root = resolveSandboxGuestCwd(f.workspace);
    const png = Buffer.from(
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
      "base64",
    );
    const files = new Map<string, Buffer>([[`${root}/image.png`, png]]);
    const vm: GondolinVm = {
      fs: {
        mkdir: async () => {},
        access: async (path) => {
          if (path !== root && !files.has(path)) throw new Error("ENOENT");
        },
        readFile: async (path) => {
          const bytes = files.get(path);
          if (!bytes) throw new Error("ENOENT");
          return bytes;
        },
        writeFile: async (path, content) => {
          files.set(path, Buffer.from(content));
        },
      },
      exec: (argv) =>
        Object.assign(
          Promise.resolve({
            ok: true,
            exitCode: 0,
            stdout: argv.includes("oppi-realpath") ? `${argv.at(-1)}\0` : "",
            stdoutBuffer: argv.includes("oppi-realpath")
              ? Buffer.from(`${argv.at(-1)}\0`)
              : Buffer.alloc(0),
          }),
          {
            async *output() {},
            write() {},
            end() {},
          },
        ),
    };
    const ensure = vi.spyOn(SdkBackend, "ensureSandboxWorkspaceVm").mockResolvedValue(vm);
    const sdk = vi.spyOn(SdkBackend, "create");
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const { harness } = await opening.mock.results[0]!.value;
    const id = f.storage.getSession(f.session.id)!.serverDurable!.conversationId as ConversationId;
    const conversation = (await harness.conversation(id, context))!;
    const agent = await conversation.agent(context);
    expect(agent.cwd).toBe(root);
    expect(agent.tools.map((tool) => tool.name)).toEqual([
      "read",
      "write",
      "edit",
      "bash",
      "ask",
      "background_job",
      "sqlite_schema",
      "sqlite_query",
      "subagent",
    ]);
    const settled = await (
      await conversation.submit({ type: "input", content: "write and read" }, context)
    ).wait(context);
    expect(settled.status).toBe("done");
    expect(files.get(`${root}/note.txt`)?.toString()).toBe("guest only");
    expect(existsSync(join(f.dir, "note.txt"))).toBe(false);
    const page = await conversation.entries({}, 40, undefined, context);
    const image = page.items
      .flatMap((entry) => entry.model ?? [])
      .find((message) => message.role === "toolResult" && message.toolName === "read");
    expect(image).toMatchObject({
      isError: false,
      content: expect.arrayContaining([
        expect.objectContaining({ type: "image", mimeType: "image/png" }),
      ]),
    });
    expect(ensure).toHaveBeenCalledOnce();
    expect(sdk).not.toHaveBeenCalled();
    await f.manager.stopSession(f.session.id);
    f.workspace.runtime = "host";
    f.storage.updateWorkspace(f.workspace.id, { runtime: "host" });
    await expect(f.manager.startSession(f.session.id, f.workspace)).rejects.toThrow(
      "cannot switch execution runtime",
    );
    expect(sdk).not.toHaveBeenCalled();
  });

  it.each(["live", "stopped", "workspace-gone"] as const)(
    "real startup fences user-stopped background jobs and resumes idle live ones (%s)",
    async (mode) => {
      // A queued session whose workspace is gone is fenced like a stopped one.
      const stopped = mode === "stopped";
      const fenced = mode !== "live";
      const f = await fixture([
        fauxAssistantMessage(
          [fauxToolCall("background_job", { action: "start", command: "controlled startup job" })],
          { stopReason: "toolUse" },
        ),
        fauxAssistantMessage("STARTED"),
        fauxAssistantMessage("INTERRUPTED_RESULT_RECEIVED"),
      ]);
      let entered!: () => void;
      const started = new Promise<void>((resolve) => {
        entered = resolve;
      });
      let executions = 0;
      vi.spyOn(NodeExecutionEnv.prototype, "exec").mockImplementation(
        async (_command, _options, execContext) => {
          executions++;
          entered();
          // Harness detach models process loss, not a successful guest/host kill.
          return await new Promise((_resolve, reject) => {
            execContext.abortSignal!.addEventListener(
              "abort",
              () => reject(execContext.abortSignal!.reason),
              { once: true },
            );
          });
        },
      );
      let harness = await openHarness(f.dir, f.models);
      const first = await backend(harness, f.models, f.session, f.dir);
      const id = f.session.serverDurable!.conversationId! as ConversationId;
      let root = (await harness.conversation(id, context))!;
      await first.prompt("Start a conversation-owned job");
      await started;
      await root.waitForIdle(context);
      const job = (await harness.snapshot(DurableJobs, id, context))!.jobs[0]!;
      f.session.status = "ready";
      f.storage.saveSession(f.session);
      const opening = mockDurableOpen(harness, f.models);
      if (stopped) {
        await f.manager.startSession(f.session.id, f.workspace);
        await f.manager.stopSession(f.session.id);
        expect(f.storage.getSession(f.session.id)?.status).toBe("stopped");
        // Ordinary Stop preserves the running execution in this process.
        expect((await harness.getTask(job.taskId, context))?.abortRequested).toBe(false);
      }
      await first.detachForRestart();
      await f.manager.close();
      managers.splice(managers.indexOf(f.manager), 1);
      await harness.close(context);
      harnesses.splice(harnesses.indexOf(harness), 1);
      harness = await openHarness(f.dir, f.models);
      opening.use(harness);
      expect((await harness.inspect(context)).scheduling).toBe("paused");
      const storage = new Storage(f.dir);
      queueOrphanedSessionsForRestart(storage);
      expect(storage.listRestartResume().map((entry) => entry.sessionId)).toEqual(
        stopped ? [] : [f.session.id],
      );
      if (mode === "workspace-gone") storage.deleteWorkspace(f.workspace.id);
      const restarted = new SessionManager(storage);
      managers.push(restarted);
      await restarted.resumeDurableSessions();
      // A stopped session is not in the resume queue, so startup does not open
      // its store. The leftover job is fenced on the next open.
      if (stopped)
        expect(
          await restarted.durableAccess.getServerDurableTracePage(f.session.id, {}),
        ).not.toBeNull();
      root = (await harness.conversation(id, context))!;
      await harness.waitForTask(job.taskId, context);
      await root.waitForIdle(context);
      const reports = (await root.context(context)).messages.filter(
        (message) =>
          message.role === "user" &&
          JSON.stringify(message.content).includes("Background job bash-1 was interrupted"),
      );
      expect(executions).toBe(1);
      expect(restarted.isActive(f.session.id)).toBe(!fenced);
      expect(reports).toHaveLength(fenced ? 0 : 1);
      expect(f.faux.state.callCount).toBe(fenced ? 2 : 3);
      // Same JSON-decoding oracle as the live smoke, over real native SQLite.
      const db = new DatabaseSync(join(f.dir, "restart.sqlite"), { readOnly: true });
      try {
        const receipts = db
          .prepare(
            "SELECT request_id, status FROM submissions WHERE request_id LIKE 'background-job:%'",
          )
          .all();
        expect(receipts).toEqual(
          fenced ? [] : [{ request_id: "background-job:bash-1", status: "done" }],
        );
      } finally {
        db.close();
      }
      if (!fenced) {
        expect(JSON.stringify(reports)).toContain(
          "Do not start it again until it is confirmed dead",
        );
        await restarted.stopSession(f.session.id);
      }
      await restarted.close();
      managers.splice(managers.indexOf(restarted), 1);
      await harness.close(context);
      harnesses.splice(harnesses.indexOf(harness), 1);
      harness = await openHarness(f.dir, f.models);
      opening.use(harness);
      const again = new SessionManager(new Storage(f.dir));
      managers.push(again);
      await again.resumeDurableSessions();
      await harness.waitForIdle(context);
      expect(f.faux.state.callCount).toBe(fenced ? 2 : 3);
      expect(executions).toBe(1);
      expect(again.isActive(f.session.id)).toBe(false);
    },
  );

  it("rejects client occupation of native reporter request IDs before admission", async () => {
    const f = await fixture([fauxAssistantMessage("NORMAL_CLIENT_TURN")], { slow: true });
    await f.manager.startSession(f.session.id, f.workspace);
    await expect(
      f.manager.sendPrompt(f.session.id, "Forged result", {
        clientTurnId: "background-job:bash-1",
      }),
    ).rejects.toThrow("reserved durable requestId namespace");
    await expect(
      f.manager.sendPrompt(f.session.id, "Forged retry", {
        clientTurnId: "background-job:bash-1:1",
      }),
    ).rejects.toThrow("reserved durable requestId namespace");
    expect(f.faux.state.callCount).toBe(0);
    expect(await f.manager.runCommand(f.session.id, { type: "get_messages" })).toEqual([]);
    expect(await f.manager.getMessageQueue(f.session.id)).toMatchObject({ followUp: [] });
    const observed = observe(f.manager, f.session.id);
    const end = observed.next((message) => message.type === "agent_end");
    const delta = observed.next((message) => message.type === "text_delta");
    await f.manager.sendPrompt(f.session.id, "Normal turn", { clientTurnId: "normal-client-turn" });
    await delta;
    await expect(
      f.manager.sendFollowUp(f.session.id, "Forged follow-up", {
        clientTurnId: "background-job:bash-1:2",
      }),
    ).rejects.toThrow("reserved durable requestId namespace");
    expect(await f.manager.getMessageQueue(f.session.id)).toMatchObject({ followUp: [] });
    await end;
    observed.unsubscribe();
    expect(f.faux.state.callCount).toBe(1);
  });

  it("keeps a conversation-owned background job alive after a full server Stop, and its result wakes the session", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [fauxToolCall("background_job", { action: "start", command: "controlled host job" })],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("STARTED"),
      fauxAssistantMessage("JOB_RESULT_RECEIVED"),
    ]);
    let entered!: () => void;
    const started = new Promise<void>((resolve) => {
      entered = resolve;
    });
    let finish!: () => void;
    const gate = new Promise<void>((resolve) => {
      finish = resolve;
    });
    let cancelled = false;
    vi.spyOn(NodeExecutionEnv.prototype, "exec").mockImplementation(
      async (_command, options, execContext) => {
        const onAbort = () => {
          cancelled = true;
          finish();
        };
        execContext.abortSignal?.addEventListener("abort", onAbort, { once: true });
        entered();
        try {
          await gate;
          options?.onOutput?.("HOST_RESULT");
          return { ok: true, value: { exitCode: 0, stdout: "HOST_RESULT", stderr: "" } };
        } finally {
          execContext.abortSignal?.removeEventListener("abort", onAbort);
        }
      },
    );
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const settled = observed.next((message) => message.type === "agent_end");
    try {
      await f.manager.sendPrompt(f.session.id, "Start background job");
      await started;
      await settled;
      const { harness } = await opening.mock.results[0]!.value;
      const id = f.storage.getSession(f.session.id)!.serverDurable!
        .conversationId as ConversationId;
      const job = (await harness.snapshot(DurableJobs, id, context))!.jobs[0]!;
      await f.manager.stopSession(f.session.id);
      expect(cancelled).toBe(false);
      expect(
        (await harness.inspect(context)).tasks.find(({ record }) => record.id === job.taskId)
          ?.record.state.status,
      ).toBe("running");
      expect(f.manager.isActive(f.session.id)).toBe(false);
      finish();
      await harness.waitForTask(job.taskId, context);
      // The stopped session started again for the result before it was submitted.
      expect(f.manager.isActive(f.session.id)).toBe(true);
      await (await harness.conversation(id, context))!.waitForIdle(context);
      expect(f.faux.state.callCount).toBe(3);
      const history = (await f.manager.runCommand(f.session.id, {
        type: "get_messages",
      })) as Array<{ role: string; content: unknown }>;
      expect(
        history.filter(
          (message) =>
            message.role === "user" &&
            JSON.stringify(message.content).includes("Background job bash-1"),
        ),
      ).toHaveLength(0);
      const conversation = (await harness.conversation(id, context))!;
      const modelHistory = (await conversation.context(context)).messages;
      expect(
        modelHistory.filter(
          (message) =>
            message.role === "user" && JSON.stringify(message.content).includes("HOST_RESULT"),
        ),
      ).toHaveLength(1);
      const trace = await readDurableTrace(harness, id, "full");
      expect(
        trace.filter((event) => event.presentation?.title === "Background job bash-1"),
      ).toEqual([
        expect.objectContaining({
          type: "system",
          presentation: expect.objectContaining({ status: "completed" }),
        }),
      ]);
      expect(JSON.stringify(trace)).not.toContain("HOST_RESULT");
      const output = trace.find((event) => event.presentation?.output)!.presentation!.output!;
      const dispatch = createSessionRoutes(
        {
          storage: f.storage,
          sessions: f.manager,
          sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
          ensureSessionContextWindow: (session: Session) => session,
        } as unknown as RouteContext,
        createRouteHelpers(),
      );
      for (const [path, status] of [
        [
          `/workspaces/${f.workspace.id}/sessions/${f.session.id}/input-card-output/${output.entryId}`,
          200,
        ],
        [`/workspaces/wrong/sessions/${f.session.id}/input-card-output/${output.entryId}`, 404],
        [`/workspaces/${f.workspace.id}/sessions/${f.session.id}/input-card-output/999999`, 404],
      ] as const) {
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
        expect(res.statusCode).toBe(status);
        if (status === 200) expect(JSON.parse(res.body)).toEqual({ output: "HOST_RESULT" });
      }
      expect(
        history.filter(
          (message) =>
            message.role === "assistant" &&
            JSON.stringify(message.content).includes("JOB_RESULT_RECEIVED"),
        ),
      ).toHaveLength(1);
    } finally {
      finish();
      observed.unsubscribe();
    }
  });

  it("auto-stops an idle autoStop session whose job result a Stop kept queued", async () => {
    let holding!: () => void;
    const held = new Promise<void>((resolve) => {
      holding = resolve;
    });
    const f = await fixture([
      fauxAssistantMessage(
        [fauxToolCall("background_job", { action: "start", command: "controlled host job" })],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("STARTED"),
      async (_transcript, options) => {
        holding();
        await new Promise<void>((_resolve, reject) => {
          options!.signal!.addEventListener("abort", () => reject(options!.signal!.reason), {
            once: true,
          });
        });
        return fauxAssistantMessage("Must not finish the interrupted turn");
      },
      fauxAssistantMessage("JOB_RESULT_RECEIVED"),
    ]);
    const row = f.storage.getSession(f.session.id)!;
    row.launch = { ...row.launch, autoStop: true };
    f.storage.saveSession(row);
    let entered!: () => void;
    const started = new Promise<void>((resolve) => {
      entered = resolve;
    });
    let finish!: () => void;
    const gate = new Promise<void>((resolve) => {
      finish = resolve;
    });
    vi.spyOn(NodeExecutionEnv.prototype, "exec").mockImplementation(async (_command, options) => {
      entered();
      await gate;
      options?.onOutput?.("HOST_RESULT");
      return { ok: true, value: { exitCode: 0, stdout: "HOST_RESULT", stderr: "" } };
    });
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    try {
      const settled = observed.next((message) => message.type === "agent_settled");
      await f.manager.sendPrompt(f.session.id, "Start background job");
      await started;
      await settled;
      // The running job holds the session: its result will wake it.
      expect(f.manager.isActive(f.session.id)).toBe(true);
      const { harness } = await opening.mock.results[0]!.value;
      const id = f.storage.getSession(f.session.id)!.serverDurable!
        .conversationId as ConversationId;
      await f.manager.sendPrompt(f.session.id, "Hold a turn");
      await held;
      const job = (await harness.snapshot(DurableJobs, id, context))!.jobs[0]!;
      finish();
      // The runner ends once the result is admitted, queued behind the held turn.
      await harness.waitForTask(job.taskId, context);
      await f.manager.sendAbort(f.session.id);
      // Stop keeps the result queued for the next message, and it does not hold the session.
      await vi.waitFor(() => expect(f.manager.isActive(f.session.id)).toBe(false), {
        timeout: 8_000,
      });
      expect(f.faux.state.callCount).toBe(3);
      // Its idle store closed with it; opening it again fences the stopped conversation, and the
      // result, which starts no run, stays for the next message.
      await f.manager.startSession(f.session.id, f.workspace);
      const { harness: reopened } = await opening.mock.results.at(-1)!.value;
      expect(reopened).not.toBe(harness);
      expect((await reopened.snapshot(InboxDoc, id, context))!.items).toEqual([
        expect.objectContaining({ mode: "followUp", onAbort: "keep" }),
      ]);
      // The next message joins the kept result: one turn reads the result, then the message, and
      // answers once. The model never spends a turn on the result before it sees the message.
      const next = observe(f.manager, f.session.id);
      const settledAgain = next.next((message) => message.type === "agent_settled");
      await f.manager.sendPrompt(f.session.id, "Next message");
      await settledAgain;
      next.unsubscribe();
      expect(f.faux.state.callCount).toBe(4);
      const messages = (await (await reopened.conversation(id, context))!.context(context))
        .messages;
      const result = messages.findIndex((message) =>
        JSON.stringify(message.content).includes("HOST_RESULT"),
      );
      expect(
        messages.slice(result).map((message) => {
          const text = JSON.stringify(message.content);
          return text.includes("HOST_RESULT")
            ? "result"
            : text.includes("Next message")
              ? "next"
              : text.includes("JOB_RESULT_RECEIVED")
                ? "answer"
                : message.role;
        }),
      ).toEqual(["result", "next", "answer"]);
    } finally {
      finish();
      observed.unsubscribe();
    }
  });

  it("kills a deleted session's background job instead of starting a turn nobody watches", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [fauxToolCall("background_job", { action: "start", command: "controlled host job" })],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("STARTED"),
      fauxAssistantMessage("UNATTENDED_TURN"),
    ]);
    let entered!: () => void;
    const started = new Promise<void>((resolve) => {
      entered = resolve;
    });
    let cancelled = false;
    vi.spyOn(NodeExecutionEnv.prototype, "exec").mockImplementation(
      async (_command, _options, execContext) => {
        entered();
        await new Promise<void>((resolve) => {
          execContext.abortSignal?.addEventListener(
            "abort",
            () => {
              cancelled = true;
              resolve();
            },
            { once: true },
          );
        });
        return { ok: false, error: { code: "aborted", message: "aborted" } } as never;
      },
    );
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const settled = observed.next((message) => message.type === "agent_settled");
    await f.manager.sendPrompt(f.session.id, "Start background job");
    await started;
    await settled;
    observed.unsubscribe();
    const { harness } = await opening.mock.results[0]!.value;
    const id = f.storage.getSession(f.session.id)!.serverDurable!.conversationId as ConversationId;
    const job = (await harness.snapshot(DurableJobs, id, context))!.jobs[0]!;
    // A fork keeps the store open after the source goes, so the job's runner would live on.
    const { messages: forkPoints } = (await f.manager.runCommand(f.session.id, {
      type: "get_fork_messages",
    })) as { messages: Array<{ entryId: string }> };
    const route = sessionRoute(f.manager, f.storage);
    const base = `/workspaces/${f.workspace.id}/sessions/${f.session.id}`;
    const forked = await route("POST", `${base}/fork`, { entryId: forkPoints[0]!.entryId });
    expect(forked.statusCode).toBe(201);
    const fork = (JSON.parse(forked.body) as { session: Session }).session;
    const storeId = f.storage.getSession(f.session.id)!.serverDurable!.storeId;
    expect(storeId).toBeDefined();
    expect(fork.serverDurable?.storeId).toBe(storeId);

    expect((await route("DELETE", base)).statusCode).toBe(200);
    // The job was killed and its runner ended without a report; no turn ran for it.
    expect(cancelled).toBe(true);
    await harness.waitForTask(job.taskId, context);
    expect((await harness.snapshot(DurableJobs, id, context))!.jobs[0]).toMatchObject({
      status: "cancelled",
      delivered: true,
    });
    await (await harness.conversation(id, context))!.waitForIdle(context);
    expect(f.faux.state.callCount).toBe(2);
    expect(f.storage.getSession(f.session.id)).toBeUndefined();
  });

  it("deletes a session whose store cannot open", async () => {
    const f = await fixture([]);
    await f.manager.startSession(f.session.id, f.workspace);
    await f.manager.stopSession(f.session.id);
    // Close every store, then corrupt this one's database: opening it now fails.
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    writeFileSync(
      join(durableStoreDir(f.dir, f.session.id), "session.sqlite"),
      "not a sqlite file",
    );
    const storage = new Storage(f.dir);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    expect(storage.getSession(f.session.id)?.serverDurable?.conversationId).toBeDefined();

    const deleted = await sessionRoute(restarted, storage)(
      "DELETE",
      `/workspaces/${f.workspace.id}/sessions/${f.session.id}`,
    );
    expect(deleted.statusCode).toBe(200);
    expect(storage.getSession(f.session.id)).toBeUndefined();
  });

  it("does not confirm cancellation when the sandbox environment cannot prove the guest stopped", async () => {
    const f = await fixture([]);
    const harness = await openHarness(f.dir, f.models);
    const runtime = new DurableHarness(f.dir);
    const owner = await attachHost(runtime, harness, f.models, f.session.id);
    await owner.releaseResume();
    const conversation = await harness.createConversation(
      { ownership: { kind: "ownerless" } },
      context,
    );
    const env = new GondolinExecutionEnv({} as GondolinVm, "workspace", "/workspace/project");
    const confirmation = vi
      .spyOn(env, "confirmCancelledCalls")
      .mockRejectedValue(new Error("Guest cancellation was not confirmed"));
    owner.bindSandboxEnv(conversation.id, env);
    await expect(owner.abortConversation(conversation.id)).rejects.toThrow(
      "Guest cancellation was not confirmed",
    );
    expect(confirmation).toHaveBeenCalledOnce();
  });

  it("gates an early HTTP-equivalent open and prompt before bootstrap even begins", async () => {
    const f = await fixture([]);
    const crashed = await crashedQueuedTools(f);
    const early = new SessionManager(f.storage);
    managers.push(early);
    const a = crashed.sessions[0]!;
    await early.startSession(a.id, f.workspace);
    await expect(early.sendPrompt(a.id, "Early launch prompt")).rejects.toMatchObject({
      code: "server_durable_startup_pending",
      retryable: true,
    });
    expect(f.storage.listRestartResume().map((entry) => entry.sessionId)).toContain(a.id);
    await early.stopSession(a.id);
    expect(crashed.effects).toEqual([]);
    expect((await crashed.harness.inspect(context)).scheduling).toBe("paused");
    await early.resumeDurableSessions();
    await Promise.all(crashed.tasks.map((id) => crashed.harness.waitForTask(id, context)));
    expect(crashed.effects).toEqual([crashed.sessions[1]!.serverDurable!.conversationId]);
  });

  it("keeps admission gated until an in-flight paused cancellation mark commits", async () => {
    const f = await fixture([]);
    const crashed = await crashedQueuedTools(f);
    const runtime = new DurableHarness(f.dir);
    const owner = await attachHost(
      runtime,
      crashed.harness,
      f.models,
      crashed.sessions[0]!.serverDurable?.storeId ?? crashed.sessions[0]!.id,
    );
    let admit!: () => void;
    let marking!: () => void;
    const allowed = new Promise<void>((resolve) => {
      admit = resolve;
    });
    const started = new Promise<void>((resolve) => {
      marking = resolve;
    });
    const abortTask = crashed.harness.abortTask.bind(crashed.harness);
    vi.spyOn(crashed.harness, "abortTask").mockImplementation(async (...args) => {
      if (args[0] === crashed.tasks[1]) {
        marking();
        await allowed;
      }
      return abortTask(...args);
    });
    const a = crashed.sessions[0]!;
    const active = await DurableBackend.create({
      harness: crashed.harness,
      host: owner,
      models: f.models,
      session: a,
      dataDir: f.dir,
      persistBinding: () => {},
      onEvent: () => {},
      onRunState: () => {},
    });
    const stopped = owner.abortConversations(
      new Set([crashed.sessions[1]!.serverDurable!.conversationId! as ConversationId]),
    );
    await started;
    const released = owner.releaseResume();
    try {
      await expect(active.prompt("Do not resume before the stop mark")).rejects.toMatchObject({
        code: "server_durable_startup_pending",
        retryable: true,
      });
      expect(crashed.effects).toEqual([]);
      expect((await crashed.harness.inspect(context)).scheduling).toBe("paused");
    } finally {
      admit();
      await stopped;
      await released;
      await active.detachForRestart();
    }
    await Promise.all(crashed.tasks.map((id) => crashed.harness.waitForTask(id, context)));
    expect(crashed.effects).toEqual([a.serverDurable!.conversationId]);
  });

  it.each(["stop", "agent-launch prompt"])(
    "keeps shared scheduling paused during an attached %s while the next workspace disappears",
    async (action) => {
      const f = await fixture([]);
      const crashed = await crashedQueuedTools(f);
      const [a, b] = crashed.sessions;
      // Input sent while the store restores waits for the restore instead of being refused.
      let prompted: Promise<unknown> | undefined;
      let promptSettled = false;
      const start = restoreStarts(f.manager).startSessionNow.bind(f.manager);
      vi.spyOn(restoreStarts(f.manager), "startSessionNow").mockImplementation(
        async (id, workspace) => {
          const result = await start(id, workspace);
          expect(id).toBe(a!.id);
          if (action === "stop") await f.manager.stopSession(a!.id);
          else {
            prompted = f.manager
              .sendPrompt(a!.id, "Launch input during startup", {
                clientTurnId: "startup-launch",
              })
              .then(
                () => undefined,
                (error: unknown) => error,
              )
              .finally(() => {
                promptSettled = true;
              });
            expect(f.storage.listRestartResume().map((entry) => entry.sessionId)).toContain(a!.id);
          }
          // If a broken stop enabled scheduling, join B's already-enabled work
          // before resolving B's workspace. Never enable a paused scheduler here.
          if ((await crashed.harness.inspect(context)).scheduling === "running")
            await crashed.harness.waitForTask(crashed.tasks[1]!, context);
          expect(crashed.effects).toEqual([]);
          expect((await crashed.harness.inspect(context)).scheduling).toBe("paused");
          // It existed at the first fence and disappears after A has been exposed.
          f.storage.deleteWorkspace(crashed.secondWorkspace.id);
          expect(f.storage.listRestartResume().map((entry) => entry.sessionId)).toContain(b!.id);
          expect(promptSettled).toBe(false);
          return result;
        },
      );
      await f.manager.resumeDurableSessions();
      if (action !== "stop")
        expect(await prompted).not.toMatchObject({ code: "server_durable_startup_pending" });
      await Promise.all(crashed.tasks.map((id) => crashed.harness.waitForTask(id, context)));
      expect(crashed.effects).toEqual(action === "stop" ? [] : [a!.serverDurable!.conversationId]);
      expect(f.manager.isActive(b!.id)).toBe(false);
    },
  );

  it("starts when a queued session's worktree is gone, fencing that session's work", async () => {
    const f = await fixture([]);
    const crashed = await crashedQueuedTools(f);
    const [a, b] = crashed.sessions;
    // B was queued in a worktree that no longer exists (removed while the server was down).
    f.storage.saveSession({ ...f.storage.getSession(b!.id)!, worktreeId: "wt_removed" });

    await f.manager.resumeDurableSessions();
    await Promise.all(crashed.tasks.map((id) => crashed.harness.waitForTask(id, context)));
    expect(f.manager.isActive(a!.id)).toBe(true);
    expect(f.manager.isActive(b!.id)).toBe(false);
    // A's interrupted tool resumes; B's stays aborted, as for a session whose workspace is gone.
    expect(crashed.effects).toEqual([a!.serverDurable!.conversationId]);
    expect(f.storage.listRestartResume()).toEqual([]);
  });

  it("never starts a queued session with no workspace, as a server with Oppi Control queued one", async () => {
    const f = await fixture([]);
    const crashed = await crashedQueuedTools(f);
    const [a, b] = crashed.sessions;
    // A former Oppi Control row reads back with no workspace; it once resumed without one.
    f.storage.saveSession({ ...f.storage.getSession(b!.id)!, workspaceId: undefined });

    await f.manager.resumeDurableSessions();
    await Promise.all(crashed.tasks.map((id) => crashed.harness.waitForTask(id, context)));
    expect(f.manager.isActive(a!.id)).toBe(true);
    expect(f.manager.isActive(b!.id)).toBe(false);
    expect(crashed.effects).toEqual([a!.serverDurable!.conversationId]);
    expect(f.storage.listRestartResume()).toEqual([]);
  });

  it.each([
    [
      "corrupt",
      (storeDir: string) => writeFileSync(join(storeDir, "session.sqlite"), "not a sqlite file"),
    ],
    ["missing", (storeDir: string) => rmSync(storeDir, { recursive: true, force: true })],
  ])(
    "starts when a queued session's %s store cannot open, stopping only that session",
    async (_damage, damage) => {
      const f = await fixture([]);
      const broken = createDurableSession(f.storage, "Unopenable store");
      broken.workspaceId = f.workspace.id;
      f.storage.saveSession(broken);
      await f.manager.startSession(f.session.id, f.workspace);
      await f.manager.startSession(broken.id, f.workspace);
      recordLiveSessionsForRestart(f.storage, [
        f.manager.getActiveSession(f.session.id)!,
        f.manager.getActiveSession(broken.id)!,
      ]);
      await f.manager.close();
      managers.splice(managers.indexOf(f.manager), 1);
      damage(durableStoreDir(f.dir, broken.id));

      const storage = new Storage(f.dir);
      const restarted = new SessionManager(storage);
      managers.push(restarted);
      await restarted.resumeDurableSessions();

      expect(restarted.isActive(f.session.id)).toBe(true);
      expect(restarted.isActive(broken.id)).toBe(false);
      expect(storage.listRestartResume()).toEqual([]);
      const row = storage.getSession(broken.id)!;
      expect(row.status).toBe("stopped");
      expect(row.warnings?.join("\n")).toContain("could not resume after the server restarted");
    },
  );

  it("starts when a queued session's store opens but its startup fence fails", async () => {
    const f = await fixture([]);
    const broken = createDurableSession(f.storage, "Unfenceable store");
    broken.workspaceId = f.workspace.id;
    f.storage.saveSession(broken);
    await f.manager.startSession(f.session.id, f.workspace);
    await f.manager.startSession(broken.id, f.workspace);
    // A stopped session of the same store: the fence has work to abort there.
    const leftover = createDurableSession(f.storage, "Stopped in the same store");
    leftover.serverDurable = { storeId: broken.id, conversationId: 99 };
    f.storage.saveSession(leftover);
    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.session.id)!,
      f.manager.getActiveSession(broken.id)!,
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);

    const abort = SessionHost.prototype.abortConversations;
    vi.spyOn(SessionHost.prototype, "abortConversations").mockImplementation(function (
      this: SessionHost,
      ...args
    ) {
      if (this.storeId === broken.id) return Promise.reject(new Error("fence failed"));
      return abort.apply(this, args);
    });
    const storage = new Storage(f.dir);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    await restarted.resumeDurableSessions();

    expect(restarted.isActive(f.session.id)).toBe(true);
    expect(restarted.isActive(broken.id)).toBe(false);
    expect(storage.listRestartResume()).toEqual([]);
    expect(storage.getSession(broken.id)?.warnings?.join("\n")).toContain("fence failed");
  });

  it("resumes a queued session once a crashed server's store lock goes stale", async () => {
    const f = await fixture([]);
    await f.manager.startSession(f.session.id, f.workspace);
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.session.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    // A server that crashed while holding the store left its lock, last refreshed just before.
    const lockPath = durableStoreLockPath(f.dir, f.session.id);
    mkdirSync(lockPath);
    const refreshed = new Date(Date.now() - 1_500);
    utimesSync(lockPath, refreshed, refreshed);

    const storage = new Storage(f.dir);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    await restarted.resumeDurableSessions();

    expect(restarted.isActive(f.session.id)).toBe(true);
    expect(storage.getSession(f.session.id)?.warnings ?? []).toEqual([]);
  });

  it("restores a client's session first, once, while the background restore is busy", async () => {
    const f = await fixture([fauxAssistantMessage("Back already")]);
    // Enough other stores to keep every background worker busy.
    const others = Array.from({ length: 4 }, (_, index) => {
      const session = createDurableSession(f.storage, `Queued ${index}`);
      session.workspaceId = f.workspace.id;
      f.storage.saveSession(session);
      return session;
    });
    for (const session of [f.session, ...others])
      await f.manager.startSession(session.id, f.workspace);
    recordLiveSessionsForRestart(
      f.storage,
      [f.session, ...others].map((session) => f.manager.getActiveSession(session.id)!),
    );
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);

    const storage = new Storage(f.dir);
    // Least recent, so the background pass reaches the tapped session last.
    storage.saveSession({ ...storage.getSession(f.session.id)!, lastActivity: 1 });
    let releaseOthers!: () => void;
    const othersReleased = new Promise<void>((resolve) => {
      releaseOthers = resolve;
    });
    const openHost = DurableHarness.prototype.openHost;
    vi.spyOn(DurableHarness.prototype, "openHost").mockImplementation(async function (
      this: DurableHarness,
      ...args
    ) {
      if (args[0] !== f.session.id) await othersReleased;
      return openHost.apply(this, args);
    });
    const create = vi.spyOn(DurableBackend, "create");
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    const background = restarted.resumeDurableSessions();

    // The app opens the session twice at once (a reconnect racing the tap).
    const [first, second] = await Promise.all([
      restarted.startSession(f.session.id, f.workspace),
      restarted.startSession(f.session.id, f.workspace),
    ]);
    expect(first).toBe(second);
    expect(others.some((session) => restarted.isActive(session.id))).toBe(false);
    // Its store is restored, so input is admitted while the others still wait.
    const observed = observe(restarted, f.session.id);
    const end = observed.next((message) => message.type === "agent_end");
    await restarted.sendPrompt(f.session.id, "Still there?");
    await end;
    observed.unsubscribe();

    releaseOthers();
    await background;
    expect([f.session, ...others].every((session) => restarted.isActive(session.id))).toBe(true);
    const started = create.mock.calls.map(([options]) => options.session.id);
    expect(started.filter((id) => id === f.session.id)).toHaveLength(1);
    expect(storage.listRestartResume()).toEqual([]);
  });

  /** A restarted manager over `f`'s queued session, whose store opens only once released. */
  async function restartWithBlockedStore(f: Awaited<ReturnType<typeof fixture>>) {
    await f.manager.startSession(f.session.id, f.workspace);
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.session.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    let release!: () => void;
    const released = new Promise<void>((resolve) => {
      release = resolve;
    });
    let reached!: () => void;
    const blocked = new Promise<void>((resolve) => {
      reached = resolve;
    });
    const openHost = DurableHarness.prototype.openHost;
    vi.spyOn(DurableHarness.prototype, "openHost").mockImplementation(async function (
      this: DurableHarness,
      ...args
    ) {
      if (args[0] === f.session.id) {
        reached();
        await released;
      }
      return openHost.apply(this, args);
    });
    const storage = new Storage(f.dir);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    return { storage, restarted, release, blocked };
  }

  it("delivers input sent to a session once its restore ends", async () => {
    const f = await fixture([fauxAssistantMessage("Back with an answer")]);
    const { restarted, release, blocked } = await restartWithBlockedStore(f);
    const background = restarted.resumeDurableSessions();
    await blocked;

    const sent = restarted.sendPrompt(f.session.id, "Are you back?").then(
      () => "sent",
      (error: unknown) => String(error),
    );
    await new Promise((resolve) => setTimeout(resolve, 50));
    expect(restarted.isActive(f.session.id)).toBe(false);
    release();

    expect(await sent).toBe("sent");
    await background;
    await vi.waitFor(async () => {
      const history = await restarted.runCommand(f.session.id, { type: "get_messages" });
      expect(JSON.stringify(history)).toContain("Back with an answer");
    });
  });

  it("keeps the restart queue when the server closes during a restore", async () => {
    const f = await fixture([]);
    const { storage, restarted, release, blocked } = await restartWithBlockedStore(f);
    const background = restarted.resumeDurableSessions();
    await blocked;

    await restarted.close();
    managers.splice(managers.indexOf(restarted), 1);
    release();
    await background;

    expect(storage.listRestartResume().map((entry) => entry.sessionId)).toEqual([f.session.id]);
    expect(storage.getSession(f.session.id)?.warnings ?? []).toEqual([]);
  });

  it("finishes startup when a store's restore throws after attaching", async () => {
    const f = await fixture([]);
    const broken = createDurableSession(f.storage, "Restore throws");
    broken.workspaceId = f.workspace.id;
    f.storage.saveSession(broken);
    await f.manager.startSession(f.session.id, f.workspace);
    await f.manager.startSession(broken.id, f.workspace);
    // A stopped session of the same store: each fence of it has work to abort.
    const leftover = createDurableSession(f.storage, "Stopped in the same store");
    leftover.serverDurable = { storeId: broken.id, conversationId: 99 };
    f.storage.saveSession(leftover);
    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.session.id)!,
      f.manager.getActiveSession(broken.id)!,
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);

    const storage = new Storage(f.dir);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    // The fence after the session attached fails once; the restore throws there.
    let thrown = false;
    const fences: string[] = [];
    const abort = SessionHost.prototype.abortConversations;
    vi.spyOn(SessionHost.prototype, "abortConversations").mockImplementation(function (
      this: SessionHost,
      ...args
    ) {
      if (this.storeId === broken.id) {
        fences.push(restarted.isActive(broken.id) ? "attached" : "before");
        if (!thrown && restarted.isActive(broken.id)) {
          thrown = true;
          return Promise.reject(new Error("fence failed after attach"));
        }
      }
      return abort.apply(this, args);
    });
    await restarted.resumeDurableSessions();

    expect(thrown).toBe(true);
    expect(storage.listRestartResume()).toEqual([]);
    expect(restarted.isActive(f.session.id)).toBe(true);
    expect(restarted.isActive(broken.id)).toBe(true);
    // Startup fenced the store again before it released it, and finished.
    expect(fences.filter((fence) => fence === "attached")).toHaveLength(2);
    const runtime = await (restarted as unknown as { durableHarness: Promise<DurableHarness> })
      .durableHarness;
    expect(runtime.startupHeld).toBe(false);
    expect(runtime.openHosts().some((host) => host.isResumeHeld)).toBe(false);
  });

  it.each(["prompt", "steer", "follow-up"])(
    "preserves restart intent when an inactive startup %s fails admission",
    async (kind) => {
      const f = await fixture([]);
      const crashed = await crashedQueuedTools(f);
      const b = crashed.sessions[1]!;
      const send =
        kind === "prompt"
          ? f.manager.sendPrompt.bind(f.manager)
          : kind === "steer"
            ? f.manager.sendSteer.bind(f.manager)
            : f.manager.sendFollowUp.bind(f.manager);
      await expect(send(b.id, "Not admitted")).rejects.toThrow("Session not active");
      expect(f.storage.listRestartResume().map((entry) => entry.sessionId)).toContain(b.id);
      await f.manager.resumeDurableSessions();
      await Promise.all(crashed.tasks.map((id) => crashed.harness.waitForTask(id, context)));
      expect(new Set(crashed.effects)).toEqual(
        new Set(crashed.sessions.map((session) => session.serverDurable!.conversationId)),
      );
    },
  );

  it.each(["follow-up", "steer", "prompt-followUp", "prompt-steer"])(
    "publishes one rich image chip for native %s, including inbox refresh and failed-submit rollback",
    async (kind) => {
      const f = await fixture(
        [
          fauxAssistantMessage(
            "A long streaming answer leaves time for deterministic native queue admission.",
          ),
        ],
        { slow: true },
      );
      const harness = await openHarness(f.dir, f.models);
      mockDurableOpen(harness, f.models);
      const creating = vi.spyOn(harness, "createConversation");
      await f.manager.startSession(f.session.id, f.workspace);
      const conversation = await creating.mock.results[0]!.value;
      const submit = conversation.submit.bind(conversation);
      let rejectNext = false;
      vi.spyOn(conversation, "submit").mockImplementation(async (...args) => {
        if (rejectNext) {
          rejectNext = false;
          throw new Error("native admission rejected");
        }
        return submit(...args);
      });
      vi.spyOn(harness, "conversation").mockResolvedValue(conversation);
      const png = pngFixture();
      writeFileSync(join(f.dir, "queue.png"), png);
      const attachment: ChatAttachmentRef = {
        type: "attachment",
        id: "image-proof",
        source: "workspace",
        name: "queue.png",
        mimeType: "image/png",
        kind: "image",
        sizeBytes: png.length,
        workspacePath: "queue.png",
      };
      const projection = observe(f.manager, f.session.id);
      const delta = projection.next((message) => message.type === "text_delta");
      await f.manager.sendPrompt(f.session.id, "Stream");
      await delta;
      const send = (text: string, id: string) => {
        const opts = { clientTurnId: id, attachments: [attachment] };
        if (kind === "follow-up") return f.manager.sendFollowUp(f.session.id, text, opts);
        if (kind === "steer") return f.manager.sendSteer(f.session.id, text, opts);
        return f.manager.sendPrompt(f.session.id, text, {
          ...opts,
          streamingBehavior: kind === "prompt-steer" ? "steer" : "followUp",
        });
      };
      const before = projection.messages.length;
      f.storage.queueRestartResume([{ sessionId: f.session.id, wasBusy: true }], Date.now());
      rejectNext = true;
      await expect(send("Failed rich input", "failed-image-turn")).rejects.toThrow(
        "native admission rejected",
      );
      expect(f.storage.listRestartResume().map((entry) => entry.sessionId)).toContain(f.session.id);
      const failedFrames = projection.messages
        .slice(before)
        .filter((message) => message.type === "queue_state");
      for (const frame of failedFrames)
        expect([...frame.queue.steering, ...frame.queue.followUp]).toEqual([]);
      const acceptedAt = projection.messages.length;
      const richFrame = projection.next(
        (message) =>
          message.type === "queue_state" &&
          [...message.queue.steering, ...message.queue.followUp].some(
            (item) => item.message === "Rich input",
          ),
      );
      await send("Rich input", "rich-image-turn");
      await richFrame;
      expect(f.storage.listRestartResume()).toEqual([]);
      const inbox = await harness.snapshot(InboxDoc, conversation.id, context);
      expect(inbox!.items).toHaveLength(1);
      expect(inbox!.items[0]).toMatchObject({
        content: expect.arrayContaining([
          { type: "image", data: png.toString("base64"), mimeType: "image/png" },
        ]),
      });
      // Force another native inbox update, with no Oppi enqueue involved.
      const transient = await conversation.submit(
        { type: "input", content: "Native refresh tick", whenBusy: "followUp" },
        context,
      );
      const refreshed = projection.next(
        (message) =>
          message.type === "queue_state" &&
          [...message.queue.steering, ...message.queue.followUp].length === 1,
      );
      await transient.abort(context);
      await refreshed;
      const receipt = (await harness.inspect(context)).submissions.find(
        (record) => record.requestId === "rich-image-turn",
      )!;
      const frames = projection.messages
        .slice(acceptedAt)
        .filter((message) => message.type === "queue_state");
      expect(frames.length).toBeGreaterThan(0);
      for (const frame of frames) {
        const rich = [...frame.queue.steering, ...frame.queue.followUp].filter(
          (item) => item.id === String(receipt.id),
        );
        expect(rich).toHaveLength(1);
        expect(rich[0]).toMatchObject({ message: "Rich input", attachments: [attachment] });
        expect(
          [...frame.queue.steering, ...frame.queue.followUp].filter((item) =>
            item.message.includes("queue.png"),
          ),
        ).toEqual([]);
      }
      await f.manager.sendAbort(f.session.id);
      projection.unsubscribe();
    },
  );

  it("projects a tool-using prompt through the existing pipeline and keeps the client turn id unique", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [
          fauxThinking("Inspect with a tool"),
          fauxToolCall(
            "write",
            { path: "proof.txt", content: "DURABLE_TOOL_OK" },
            { id: "proof-write" },
          ),
        ],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("DURABLE_FINAL_OK"),
    ]);
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    const end = projection.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "Write proof.txt, then report success", {
      clientTurnId: "apple-turn-1",
    });
    await end;
    expect(readFileSync(join(f.dir, "proof.txt"), "utf8")).toBe("DURABLE_TOOL_OK");
    expect(projection.messages.map((message) => message.type)).toEqual(
      expect.arrayContaining([
        "agent_start",
        "thinking_delta",
        "tool_start",
        "tool_end",
        "text_delta",
        "message_end",
        "agent_end",
      ]),
    );
    expect(projection.messages).toContainEqual(
      expect.objectContaining({
        type: "message_end",
        role: "assistant",
        content: "DURABLE_FINAL_OK",
        entryId: expect.any(String),
      }),
    );
    const count = f.manager.getActiveSession(f.session.id)!.messageCount;
    await f.manager.sendPrompt(f.session.id, "Write proof.txt, then report success", {
      clientTurnId: "apple-turn-1",
    });
    expect(f.manager.getActiveSession(f.session.id)!.messageCount).toBe(count);
    const history = (await f.manager.runCommand(f.session.id, { type: "get_messages" })) as {
      role: string;
    }[];
    expect(history.filter((message) => message.role === "user")).toHaveLength(1);
    expect(f.faux.state.callCount).toBe(2);
    expect(f.storage.getSession(f.session.id)?.serverDurable?.conversationId).toBeGreaterThan(0);
    projection.unsubscribe();
  });

  it("persists model and thinking configuration on the conversation and reports usage", async () => {
    const f = await fixture([fauxAssistantMessage("CONFIG_OK")]);
    await f.manager.startSession(f.session.id, f.workspace);
    expect(
      await f.manager.runCommand(f.session.id, {
        type: "set_model",
        provider: "faux",
        modelId: "faux-1",
      }),
    ).toMatchObject({ success: true, provider: "faux", id: "faux-1" });
    expect(
      await f.manager.runCommand(f.session.id, { type: "set_thinking_level", level: "high" }),
    ).toEqual({ level: "high" });
    const snapshot = await f.manager.runCommand(f.session.id, { type: "get_state" });
    expect(snapshot).toMatchObject({
      model: { provider: "faux", id: "faux-1" },
      thinkingLevel: "high",
      isStreaming: false,
    });
    const projection = observe(f.manager, f.session.id);
    const end = projection.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "Report configuration");
    await end;
    const stats = await f.manager.runCommand(f.session.id, { type: "get_session_stats" });
    expect(stats).toMatchObject({
      userMessages: 1,
      assistantMessages: 1,
      totalMessages: expect.any(Number),
      tokens: { total: expect.any(Number) },
      cacheWaste: { missedTokens: 0, missCount: 0 },
      modelBreakdown: [expect.objectContaining({ provider: "faux", model: "faux-1" })],
      contextComposition: {
        piSystemPromptTokens: expect.any(Number),
        agentsTokens: 0,
        agentsFiles: [],
        skillsListingTokens: 0,
        // Offered tools sit under the extension that registers them; the client
        // matches a path-less extension row to its tools by name.
        tools: expect.arrayContaining([
          expect.objectContaining({
            inContext: true,
            source: { kind: "extension", name: DurableAsk.name },
          }),
        ]),
      },
      loadedResources: {
        skills: [],
        extensions: expect.arrayContaining([{ name: DurableAsk.name, path: "" }]),
      },
    });
    const composition = (stats as { contextComposition: { piSystemPromptTokens: number } })
      .contextComposition;
    expect(composition.piSystemPromptTokens).toBeGreaterThan(0);
    projection.unsubscribe();
  });

  it("presents AGENTS files and Skills like an SDK session, expands /skill:, and reloads them", async () => {
    vi.spyOn(shareAvailability, "available").mockReturnValue(true);
    const prompts: string[] = [];
    const users: string[] = [];
    const capture =
      (text: string): FauxResponseStep =>
      (transcript) => {
        prompts.push(getCurrentSystemPrompt(transcript.messages));
        const user = transcript.messages.findLast((message) => message.role === "user");
        users.push(
          typeof user?.content === "string" ? user.content : JSON.stringify(user?.content),
        );
        return fauxAssistantMessage(text);
      };
    const f = await fixture([capture("FIRST"), capture("SECOND")]);
    const skillDir = join(process.env.PI_CODING_AGENT_DIR!, "skills", "release-notes");
    mkdirSync(skillDir, { recursive: true });
    writeFileSync(
      join(skillDir, "SKILL.md"),
      "---\nname: release-notes\ndescription: Write release notes.\n---\nList user-visible changes only.\n",
    );
    writeFileSync(join(f.dir, "AGENTS.md"), "Use tabs.");
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);

    let end = projection.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "/skill:release-notes for 1.2");
    await end;
    expect(prompts[0]).toContain(
      `<project_context>\nProject-specific instructions and guidelines:\n\n<project_instructions path="${join(f.dir, "AGENTS.md")}">\nUse tabs.\n</project_instructions>\n</project_context>`,
    );
    expect(prompts[0]).toContain("<name>release-notes</name>");
    expect(prompts[0]).toContain(`<location>${join(skillDir, "SKILL.md")}</location>`);
    expect(users[0]).toBe(
      `<skill name="release-notes" location="${join(skillDir, "SKILL.md")}">\nReferences are relative to ${skillDir}.\n\nList user-visible changes only.\n</skill>\n\nfor 1.2`,
    );
    // Only what a durable session runs: no fork, tree, new, resume, templates or extension commands.
    const listed = (await f.manager.runCommand(f.session.id, { type: "get_commands" })) as {
      commands: Array<{ name: string; source: string }>;
    };
    expect(listed.commands.map((command) => command.name).sort()).toEqual([
      "compact",
      "reload",
      "share",
      "skill:release-notes",
    ]);
    expect(listed.commands).toContainEqual(
      expect.objectContaining({ name: "skill:release-notes", source: "skill" }),
    );
    expect(await f.manager.runCommand(f.session.id, { type: "get_session_stats" })).toMatchObject({
      contextComposition: {
        agentsFiles: [{ path: join(f.dir, "AGENTS.md"), chars: "Use tabs.".length }],
        skillsListingTokens: expect.any(Number),
      },
      loadedResources: {
        skills: [{ name: "release-notes", description: "Write release notes.", path: skillDir }],
      },
    });

    // Reload replaces the stored sections; the next request sends the new context.
    writeFileSync(join(f.dir, "AGENTS.md"), "Use spaces.");
    await f.manager.runCommand(f.session.id, { type: "reload" });
    end = projection.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "Again");
    await end;
    expect(prompts[1]).toContain("Use spaces.");
    expect(prompts[1]).not.toContain("Use tabs.");
    projection.unsubscribe();
  });

  it("shows each durable session the rows its own provider reports, not another session's", async () => {
    const f = await fixture([fauxAssistantMessage("A"), fauxAssistantMessage("B")]);
    // A provider an extension streams itself, as the tiering extension does for Anthropic: the
    // durable sessions reach it through the server's shared runtime, so the registration and the
    // report are the same shape they have in a live server.
    const stream = f.faux.provider.streamSimple;
    f.models.registerProvider("tiers", {
      name: "Tiers",
      api: f.faux.api as never,
      baseUrl: "https://tiers.example.invalid",
      apiKey: "test-only-tiers-credential",
      models: [
        {
          id: "tier-model",
          name: "Tier Model",
          reasoning: false,
          input: ["text"],
          cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
          contextWindow: 200_000,
          maxTokens: 8_000,
        },
      ],
      streamSimple: (model, transcript, options) => stream(model, transcript, options),
    });
    const source = providerPromptSource("durable-two-sessions");
    declareProviderPromptReporter(
      {
        providerId: "tiers",
        name: "Tiers",
        // One report per provider identity, which is what the stream code sees as `sessionId`.
        sections: (sessionId) =>
          sessionId === undefined
            ? undefined
            : [{ key: "base", source: "Base prompt", text: `Prompt of ${sessionId}.` }],
      },
      source,
    );
    f.session.model = "tiers/tier-model";
    f.storage.saveSession(f.session);
    const second = createDurableSession(f.storage, "Durable proof two");
    second.model = "tiers/tier-model";
    second.workspaceId = f.workspace.id;
    f.storage.saveSession(second);
    try {
      const rows = async (sessionId: string) => {
        const stats = (await f.manager.runCommand(sessionId, {
          type: "get_session_stats",
        })) as {
          contextComposition: {
            piSystemPromptChars: number;
            promptSections: Array<{ key: string; chars?: number; group?: string; source: object }>;
          };
        };
        const text = (
          (await f.manager.runCommand(sessionId, { type: "get_prompt_section", key: "base" })) as {
            text: string;
          }
        ).text;
        return { ...stats.contextComposition, text };
      };

      for (const session of [f.session, second]) {
        await f.manager.startSession(session.id, f.workspace);
        const projection = observe(f.manager, session.id);
        const end = projection.next((message) => message.type === "agent_end");
        await f.manager.sendPrompt(session.id, "Hello");
        await end;
        projection.unsubscribe();
      }

      const first = await rows(f.session.id);
      const other = await rows(second.id);
      for (const report of [first, other]) {
        expect(report.promptSections).toEqual([
          {
            key: "base",
            chars: report.text.length,
            group: "base",
            source: { kind: "provider", name: "Base prompt" },
          },
        ]);
        // The window's split counts the prompt the model got, which here is only the report.
        expect(report.piSystemPromptChars).toBe(report.text.length);
      }
      expect(first.text).toMatch(/^Prompt of \S+\.$/);
      expect(other.text).toMatch(/^Prompt of \S+\.$/);
      // Two sessions of one provider: each reads the report its own request produced.
      expect(first.text).not.toBe(other.text);
    } finally {
      dropProviderPromptSource(source);
    }
  });

  it("lists the prompt the model got section by section, with each one's source and text", async () => {
    let sent: Record<string, string | null> = {};
    const f = await fixture([
      (transcript) => {
        sent = getCurrentSystemMessage(transcript.messages)?.sections ?? {};
        return fauxAssistantMessage("SECTIONS");
      },
    ]);
    writeFileSync(join(f.dir, "AGENTS.md"), "Use tabs.");
    await f.manager.startSession(f.session.id, {
      ...f.workspace,
      systemPrompt: "Answer in haiku.",
    });
    const projection = observe(f.manager, f.session.id);
    const end = projection.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "Hello");
    await end;
    projection.unsubscribe();

    const stats = (await f.manager.runCommand(f.session.id, { type: "get_session_stats" })) as {
      contextComposition: {
        promptSections: Array<{ key: string; chars?: number; source: object }>;
      };
    };
    const rows = stats.contextComposition.promptSections;
    // Every section the model got, in its order; Oppi's appends one row each.
    expect([...new Set(rows.map((row) => row.key.split("/")[0]))]).toEqual(Object.keys(sent));
    const byKey = new Map(rows.map((row) => [row.key, row]));
    expect(byKey.get("project_context")).toEqual({
      key: "project_context",
      chars: sent.project_context!.length,
      source: { kind: "agents", name: "" },
    });
    expect(byKey.get("oppi_append/workspace")).toEqual({
      key: "oppi_append/workspace",
      chars: sent.oppi_append!.length,
      source: { kind: "workspace", name: "" },
    });
    // No Agent: Pi's base prompt opens the prompt, before Oppi's appends and plugin guidelines,
    // and the working directory closes it.
    expect(rows[0]?.key).toBe("preamble");
    expect(byKey.get("preamble")?.source).toEqual({ kind: "pi", name: "" });
    expect(rows.at(-1)).toEqual({
      key: "instructions",
      chars: sent.instructions!.length,
      source: { kind: "pi", name: "" },
    });
    expect(byKey.get("ask-guidelines")?.source).toEqual({ kind: "plugin", name: DurableAsk.name });
    // The text is read on demand and is exactly what the model got.
    expect(
      await f.manager.runCommand(f.session.id, {
        type: "get_prompt_section",
        key: "project_context",
      }),
    ).toEqual({ key: "project_context", text: sent.project_context });
    expect(
      await f.manager.runCommand(f.session.id, {
        type: "get_prompt_section",
        key: "oppi_append/workspace",
      }),
    ).toEqual({ key: "oppi_append/workspace", text: sent.oppi_append });
    await expect(
      f.manager.runCommand(f.session.id, { type: "get_prompt_section", key: "missing" }),
    ).rejects.toThrow(/no section "missing"/);
  });

  it("stores pane context in the user message the model reads and shows only the typed text", async () => {
    const users: string[] = [];
    const f = await fixture([
      (transcript) => {
        const user = transcript.messages.findLast((message) => message.role === "user");
        users.push(
          typeof user?.content === "string" ? user.content : JSON.stringify(user?.content),
        );
        return fauxAssistantMessage("Renamed.");
      },
    ]);
    const context: PromptContextItem[] = [
      {
        id: "c1",
        source: "file",
        path: "Sources/App.swift",
        startLine: 12,
        endLine: 14,
        quote: "let total = items.count",
        note: "Rename total.",
      },
      {
        id: "c2",
        source: "file",
        path: "docs/field-guide.pdf",
        startPage: 2,
        quote: "Tents go above the tree line.",
        note: "Still true?",
      },
    ];
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    const end = projection.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.session.id, "Please fix these.", {
      context,
      clientTurnId: "context-turn",
    });
    await end;

    // The model reads the block, then the typed text, in the stored user message.
    expect(users).toEqual([`${renderPromptContext(context)}\n\nPlease fix these.`]);
    // Live and in history, the transcript shows the typed text and each place with its quote
    // and note, never the rendered block.
    expect(
      projection.messages.find(
        (message) => message.type === "message_end" && message.role === "user",
      ),
    ).toMatchObject({ content: "Please fix these.", context });
    const trace = (await f.manager.durableAccess.getServerDurableTrace(f.session.id, "full"))!;
    const user = trace.find((event) => event.type === "user")!;
    expect(user).toMatchObject({ text: "Please fix these.", context });
    expect(JSON.stringify(user)).not.toContain("<pane-context>");

    // A resend of the same turn is the same input; other context under its id is a conflict.
    await expect(
      f.manager.sendPrompt(f.session.id, "Please fix these.", {
        context,
        clientTurnId: "context-turn",
      }),
    ).resolves.toBeUndefined();
    await expect(
      f.manager.sendPrompt(f.session.id, "Please fix these.", {
        context: context.slice(0, 1),
        clientTurnId: "context-turn",
      }),
    ).rejects.toThrow("clientTurnId conflict");
    expect(f.faux.state.callCount).toBe(1);
    projection.unsubscribe();
  });

  it("lists, previews, and branches a message with pane context by its typed text", async () => {
    const f = await fixture([fauxAssistantMessage("FIRST"), fauxAssistantMessage("SECOND")]);
    await f.manager.startSession(f.session.id, f.workspace);
    const ask = async (text: string, context?: PromptContextItem[]) => {
      const observed = observe(f.manager, f.session.id);
      const settled = observed.next((message) => message.type === "agent_settled");
      await f.manager.sendPrompt(f.session.id, text, context ? { context } : undefined);
      await settled;
      observed.unsubscribe();
    };
    await ask("first question");
    await ask("Rename it.", [
      { source: "file", path: "a.ts", startLine: 2, quote: "let x = 1", note: "This one." },
    ]);

    // Fork points: the typed text, never the model-only block.
    const { messages } = (await f.manager.runCommand(f.session.id, {
      type: "get_fork_messages",
    })) as { messages: Array<{ entryId: string; text: string }> };
    expect(messages.map((point) => point.text)).toEqual(["first question", "Rename it."]);

    // The session tree's preview of the same row.
    const tree = (await f.manager.runCommand(f.session.id, {
      type: "get_session_tree",
      filterMode: "no-tools",
    })) as { nodes: Array<{ id: string; textPreview?: string }> };
    expect(tree.nodes.map((node) => node.textPreview)).toEqual([
      "first question",
      "FIRST",
      "Rename it.",
      "SECOND",
    ]);

    // Branching at it gives the composer back the typed text.
    expect(
      await f.manager.runCommand(f.session.id, {
        type: "navigate_tree",
        targetId: messages[1]!.entryId,
      }),
    ).toEqual({ cancelled: false, editorText: "Rename it." });
  });

  it("shows a queued input's pane context in the queue, quotes included, until Stop takes it back", async () => {
    const f = await fixture([fauxAssistantMessage("A long answer that keeps the turn busy.")], {
      slow: true,
    });
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    const delta = projection.next((message) => message.type === "text_delta");
    await f.manager.sendPrompt(f.session.id, "Stream slowly");
    await delta;
    const context: PromptContextItem[] = [
      { id: "c1", source: "file", path: "a.ts", startLine: 3, quote: "x = 1", note: "Why?" },
    ];
    await f.manager.sendFollowUp(f.session.id, "Then this.", { context, clientTurnId: "q1" });
    expect((await f.manager.getMessageQueue(f.session.id)).followUp).toEqual([
      expect.objectContaining({ message: "Then this.", context }),
    ]);
    expect((await f.manager.takeMessageQueue(f.session.id)).followUp).toEqual([
      expect.objectContaining({ message: "Then this.", context }),
    ]);
    await f.manager.sendAbort(f.session.id);
    projection.unsubscribe();
  });

  it("aborts a stream and queued follow-up using native inbox withdrawal, then remains stopped after reopening", async () => {
    const f = await fixture(
      [fauxAssistantMessage("A long answer that must be interrupted before it finishes.")],
      { slow: true },
    );
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    const delta = projection.next((message) => message.type === "text_delta");
    await f.manager.sendPrompt(f.session.id, "Stream slowly", { clientTurnId: "stop-turn" });
    await delta;
    await f.manager.sendFollowUp(f.session.id, "Do not run this", { clientTurnId: "queued-turn" });
    expect((await f.manager.getMessageQueue(f.session.id)).followUp).toHaveLength(1);
    const confirmed = projection.next((message) => message.type === "stop_confirmed");
    await f.manager.sendAbort(f.session.id);
    await confirmed;
    // The stop confirms at the run's end, then the run settles the session ready.
    await vi.waitFor(() => expect(statusesOf(projection.messages).at(-1)).toBe("ready"));
    const confirmedAt = projection.messages.findIndex(
      (message) => message.type === "stop_confirmed",
    );
    expect(statusesOf(projection.messages.slice(0, confirmedAt))).not.toContain("ready");
    expect(await f.manager.getMessageQueue(f.session.id)).toMatchObject({
      steering: [],
      followUp: [],
    });
    expect(
      projection.messages.filter((message) => message.type === "queue_state").at(-1),
    ).toMatchObject({ queue: { steering: [], followUp: [] } });
    expect(projection.messages.filter((message) => message.type === "stop_failed")).toHaveLength(0);
    await f.manager.stopSession(f.session.id);
    projection.unsubscribe();
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const storage = new Storage(f.dir);
    queueOrphanedSessionsForRestart(storage);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    expect(restarted.isActive(f.session.id)).toBe(false);
    expect(storage.getSession(f.session.id)?.status).toBe("stopped");
    expect(f.faux.state.callCount).toBe(1);
    await restarted.startSession(f.session.id, f.workspace);
    await expect(
      restarted.sendPrompt(f.session.id, "Do not run this", { clientTurnId: "queued-turn" }),
    ).resolves.toBeUndefined();
    await expect(
      restarted.sendPrompt(f.session.id, "Changed withdrawn input", {
        clientTurnId: "queued-turn",
      }),
    ).rejects.toThrow("clientTurnId conflict");
    expect((await restarted.getMessageQueue(f.session.id)).followUp).toEqual([]);
    expect(f.faux.state.callCount).toBe(1);
  });

  it("reserves internal request IDs before client prompt admission", async () => {
    const f = await fixture([fauxAssistantMessage("Normal client prompt accepted")]);
    const harness = await openHarness(f.dir, f.models);
    const runtime = await backend(harness, f.models, f.session, f.dir);
    const accepted = vi.fn();
    await expect(
      runtime.prompt("Preempt a continuation", {
        clientTurnId: "oppi-spawn:known-task",
        onPreflightAccepted: accepted,
      }),
    ).rejects.toThrow("reserved durable requestId namespace");
    expect(accepted).not.toHaveBeenCalled();
    expect(await runtime.messages()).toHaveLength(0);
    expect(f.faux.state.callCount).toBe(0);
    await runtime.prompt("Normal prompt", { clientTurnId: "ordinary-client-id" });
    await harness.waitForIdle(context);
    expect((await runtime.messages()).filter((m) => m.role === "user")).toHaveLength(1);
    await runtime.dispose();
  });

  it("reads messages and the system prompt from the whole active context of a long conversation", async () => {
    const f = await fixture([fauxAssistantMessage("First answer")]);
    const harness = await openHarness(f.dir, f.models);
    const runtime = await backend(harness, f.models, f.session, f.dir);
    await runtime.prompt("First prompt", { clientTurnId: "long-context" });
    await harness.waitForIdle(context);
    const before = await runtime.getSessionStats();
    expect(before.contextComposition?.piSystemPromptChars).toBeGreaterThan(0);
    const id = f.session.serverDurable!.conversationId! as ConversationId;
    const conversation = (await harness.conversation(id, context))!;
    // Far more entries than a conversation view window holds (newest 50 to 100).
    await conversation.commit(async (tx) => {
      for (let index = 0; index < 150; index += 1)
        await tx.appendEntry(id, {
          kind: "pi.user",
          model: [{ role: "user", content: `filler ${index}`, timestamp: index }],
        });
    }, context);
    const messages = await runtime.messages();
    expect(messages.filter((message) => message.role === "user")).toHaveLength(151);
    expect(messages[0]).toMatchObject({ role: "user", content: "First prompt" });
    const stats = await runtime.getSessionStats();
    expect(stats.userMessages).toBe(151);
    expect(stats.contextComposition?.piSystemPromptChars).toBe(
      before.contextComposition?.piSystemPromptChars,
    );
    await runtime.dispose();
  });

  describe("tree navigation", () => {
    type TreeNode = {
      id: string;
      parentId: string | null;
      role?: string;
      textPreview?: string;
      isLeafPath: boolean;
    };
    async function ask(manager: SessionManager, sessionId: string, text: string) {
      const observed = observe(manager, sessionId);
      const settled = observed.next((message) => message.type === "agent_settled");
      await manager.sendPrompt(sessionId, text);
      await settled;
      observed.unsubscribe();
    }
    async function tree(f: Awaited<ReturnType<typeof fixture>>) {
      const result = (await f.manager.runCommand(f.session.id, {
        type: "get_session_tree",
        filterMode: "no-tools",
      })) as { leafId: string | null; nodes: TreeNode[] };
      const byText = (text: string) => result.nodes.find((node) => node.textPreview === text)!;
      return { ...result, byText };
    }
    const navigate = (f: Awaited<ReturnType<typeof fixture>>, targetId: string) =>
      f.manager.runCommand(f.session.id, { type: "navigate_tree", targetId }) as Promise<{
        cancelled: boolean;
        editorText?: string;
      }>;
    const bound = (f: Awaited<ReturnType<typeof fixture>>) =>
      f.storage.getSession(f.session.id)!.serverDurable!.conversationId!;
    async function branchesOf(f: Awaited<ReturnType<typeof fixture>>) {
      const durable = await (f.manager as unknown as { durableHarness: Promise<DurableHarness> })
        .durableHarness;
      const { harness } = await (await durable.openHost(f.session.id, { cwd: f.dir })).open();
      return {
        harness,
        record: await harness.snapshot(DurableBranchesDoc, f.session.id, context),
      };
    }
    const context_ = async (f: Awaited<ReturnType<typeof fixture>>) =>
      (await f.manager.durableAccess.getServerDurableTrace(f.session.id, "context"))!
        .filter((event) => event.type === "user" || event.type === "assistant")
        .map((event) => `${event.type}:${event.text}`);

    it("branches the same session at earlier messages and shows every branch in one tree", async () => {
      const f = await fixture([
        fauxAssistantMessage("ANSWER_ONE"),
        fauxAssistantMessage("ANSWER_TWO"),
        fauxAssistantMessage("BRANCH_ANSWER"),
        fauxAssistantMessage("AFTER_ONE_ANSWER"),
        fauxAssistantMessage("FRESH_ANSWER"),
      ]);
      await f.manager.startSession(f.session.id, f.workspace);
      await ask(f.manager, f.session.id, "first question");
      await ask(f.manager, f.session.id, "second question");
      const root = bound(f);
      const linear = await tree(f);
      expect(linear.nodes.map((node) => node.textPreview)).toEqual([
        "first question",
        "ANSWER_ONE",
        "second question",
        "ANSWER_TWO",
      ]);
      expect(linear.leafId).toBe(linear.byText("ANSWER_TWO").id);
      const ids = {
        first: linear.byText("first question").id,
        answerOne: linear.byText("ANSWER_ONE").id,
        second: linear.byText("second question").id,
        answerTwo: linear.byText("ANSWER_TWO").id,
      };

      // A user message: the session continues before it, in a new branch of the same session,
      // and its text comes back for the composer.
      expect(await navigate(f, ids.second)).toEqual({
        cancelled: false,
        editorText: "second question",
      });
      const branch = bound(f);
      expect(branch).not.toBe(root);
      expect((await branchesOf(f)).record).toEqual({
        conversation: branch,
        branches: [root, branch],
      });
      expect(await context_(f)).toEqual(["user:first question", "assistant:ANSWER_ONE"]);
      await ask(f.manager, f.session.id, "branch question");
      expect(await context_(f)).toEqual([
        "user:first question",
        "assistant:ANSWER_ONE",
        "user:branch question",
        "assistant:BRANCH_ANSWER",
      ]);

      // Both branches in one tree: the new one hangs below the answer it continues from, and
      // the earlier branch stays, off the current path.
      const forked = await tree(f);
      expect(forked.byText("branch question").parentId).toBe(ids.answerOne);
      expect(forked.byText("second question").parentId).toBe(ids.answerOne);
      expect(forked.byText("ANSWER_TWO").isLeafPath).toBe(false);
      expect(forked.byText("BRANCH_ANSWER").isLeafPath).toBe(true);
      expect(forked.leafId).toBe(forked.byText("BRANCH_ANSWER").id);
      // The earlier branch's own history is untouched.
      const { harness } = await branchesOf(f);
      const rootEntries = await readDurableSessionEntries(harness, root as ConversationId);
      expect(rootEntries.map((entry) => entry.id)).toContain(ids.answerTwo);
      expect(JSON.stringify(rootEntries)).not.toContain("branch question");

      // Another message at the end of an existing branch switches back to it: no new branch.
      expect(await navigate(f, ids.answerTwo)).toEqual({ cancelled: false });
      expect(bound(f)).toBe(root);
      expect((await branchesOf(f)).record?.branches).toEqual([root, branch]);
      expect(await context_(f)).toEqual([
        "user:first question",
        "assistant:ANSWER_ONE",
        "user:second question",
        "assistant:ANSWER_TWO",
      ]);
      // Choosing where the session already is changes nothing.
      expect(await navigate(f, ids.answerTwo)).toEqual({ cancelled: false });
      expect(bound(f)).toBe(root);

      // Another message no branch ends at: a new branch continues after it.
      await navigate(f, ids.answerOne);
      const afterOne = bound(f);
      expect([root, branch]).not.toContain(afterOne);
      await ask(f.manager, f.session.id, "after one");
      expect(await context_(f)).toEqual([
        "user:first question",
        "assistant:ANSWER_ONE",
        "user:after one",
        "assistant:AFTER_ONE_ANSWER",
      ]);

      // The first message: a fresh conversation, still this session's branch; choosing it
      // again finds that empty branch instead of making another.
      expect(await navigate(f, ids.first)).toEqual({
        cancelled: false,
        editorText: "first question",
      });
      const fresh = bound(f);
      expect(await context_(f)).toEqual([]);
      await navigate(f, ids.answerTwo);
      expect(await navigate(f, ids.first)).toMatchObject({ editorText: "first question" });
      expect(bound(f)).toBe(fresh);
      expect((await branchesOf(f)).record?.branches).toEqual([root, branch, afterOne, fresh]);
      await ask(f.manager, f.session.id, "fresh question");
      const all = await tree(f);
      expect(all.byText("fresh question").parentId).toBeNull();
      expect(all.nodes.filter((node) => node.parentId === ids.answerOne)).toHaveLength(3);
      expect(all.leafId).toBe(all.byText("FRESH_ANSWER").id);

      await expect(navigate(f, "999999")).rejects.toThrow("not in this session's tree");
      await expect(
        f.manager.runCommand(f.session.id, {
          type: "navigate_tree",
          targetId: ids.answerOne,
          summarize: true,
        }),
      ).rejects.toBeInstanceOf(DurableNotSupportedError);
    }, 20_000);

    it("navigates only an idle session, and keeps the branch left the session's", async () => {
      const f = await fixture([fauxAssistantMessage("ANSWER_ONE")], { slow: true });
      await f.manager.startSession(f.session.id, f.workspace);
      await ask(f.manager, f.session.id, "first question");
      const root = bound(f);
      const answerOne = (await tree(f)).byText("ANSWER_ONE").id;
      f.faux.setResponses([
        fauxAssistantMessage(`LONG_ANSWER ${"x".repeat(30)}`),
        fauxAssistantMessage("NEW_BRANCH_ANSWER"),
      ]);
      const observed = observe(f.manager, f.session.id);
      const streaming = observed.next((message) => message.type === "text_delta");
      const settled = observed.next((message) => message.type === "agent_settled");
      await f.manager.sendPrompt(f.session.id, "long question");
      await streaming;
      // As classic: a tree navigation waits for an idle session.
      await expect(navigate(f, answerOne)).rejects.toThrow("requires an idle session");
      expect(bound(f)).toBe(root);
      await settled;
      observed.unsubscribe();

      await navigate(f, answerOne);
      const branch = bound(f);
      expect(f.storage.getSession(f.session.id)!.serverDurable?.branches).toEqual([root, branch]);
      // Stored, so a stop's fence after a restart still reaches the branch left.
      expect(new Storage(f.dir).getSession(f.session.id)!.serverDurable?.branches).toEqual([
        root,
        branch,
      ]);
      // Work still landing on the branch left (a background job, a subagent's report) finds
      // the session that owns it.
      expect(f.storage.findSessionByDurableConversation(f.session.id, root)?.id).toBe(f.session.id);
      await ask(f.manager, f.session.id, "new question");
      const { harness } = await branchesOf(f);
      const left = JSON.stringify(await readDurableSessionEntries(harness, root as ConversationId));
      expect(left).not.toContain("new question");
      expect(await context_(f)).toEqual([
        "user:first question",
        "assistant:ANSWER_ONE",
        "user:new question",
        "assistant:NEW_BRANCH_ANSWER",
      ]);
    }, 30_000);

    it("refuses a navigation once the store admitted a prompt the status does not show yet", async () => {
      const f = await fixture([fauxAssistantMessage("ANSWER_ONE")], { slow: true });
      await f.manager.startSession(f.session.id, f.workspace);
      await ask(f.manager, f.session.id, "first question");
      const root = bound(f);
      const answerOne = (await tree(f)).byText("ANSWER_ONE").id;
      const backend = (
        f.manager as unknown as {
          active: Map<string, { sdkBackend: DurableBackend }>;
        }
      ).active.get(f.session.id)!.sdkBackend;
      f.faux.setResponses([fauxAssistantMessage("ANSWER_TWO")]);
      const settled = observe(f.manager, f.session.id).next((m) => m.type === "agent_settled");
      // Admitted, before its run's start reaches the session: only the store knows.
      await backend.prompt("second question");
      await expect(backend.navigateTree(answerOne)).rejects.toThrow("requires an idle session");
      expect(bound(f)).toBe(root);
      await settled;
    }, 20_000);

    it("ends the session when it cannot attach to the new branch", async () => {
      const f = await fixture([fauxAssistantMessage("ANSWER_ONE")]);
      await f.manager.startSession(f.session.id, f.workspace);
      await ask(f.manager, f.session.id, "first question");
      const observed = observe(f.manager, f.session.id);
      vi.spyOn(DurableBackend, "create").mockRejectedValueOnce(new Error("sandbox VM gone"));
      await expect(navigate(f, (await tree(f)).byText("first question").id)).rejects.toThrow(
        "sandbox VM gone",
      );
      expect(observed.messages).toContainEqual(
        expect.objectContaining({
          type: "error",
          error: expect.stringContaining("could not switch branches: sandbox VM gone"),
        }),
      );
      expect(f.manager.isActive(f.session.id)).toBe(false);
      observed.unsubscribe();
    }, 20_000);

    it("binds a restarted session to the branch its record names", async () => {
      const f = await fixture([fauxAssistantMessage("ANSWER_ONE"), fauxAssistantMessage("LATER")]);
      await f.manager.startSession(f.session.id, f.workspace);
      await ask(f.manager, f.session.id, "first question");
      const root = bound(f);
      await navigate(f, (await tree(f)).byText("first question").id);
      const branch = bound(f);
      await f.manager.stopSession(f.session.id);
      // A crash after the navigation's commit, before the row was saved.
      const row = f.storage.getSession(f.session.id)!;
      row.serverDurable = { ...row.serverDurable, conversationId: root, branches: undefined };
      f.storage.saveSession(row);
      await f.manager.startSession(f.session.id, f.workspace);
      expect(bound(f)).toBe(branch);
      await ask(f.manager, f.session.id, "later question");
      expect(await context_(f)).toEqual(["user:later question", "assistant:LATER"]);
    }, 20_000);
  });

  /** A run that fails after its one retry, with a follow-up queued during the backoff. */
  async function failWithQueuedFollowUp(options?: { autoStop?: boolean }) {
    const f = await fixture(
      [
        fauxAssistantMessage("", { stopReason: "error", errorMessage: "429 overloaded" }),
        fauxAssistantMessage("", { stopReason: "error", errorMessage: "429 still overloaded" }),
        fauxAssistantMessage("FOLLOW_UP_ANSWER"),
      ],
      { settings: { retry: { enabled: true, maxRetries: 1, baseDelayMs: 1_000 } } },
    );
    if (options?.autoStop) {
      const row = f.storage.getSession(f.session.id)!;
      row.launch = { ...row.launch, autoStop: true };
      f.storage.saveSession(row);
    }
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const backoff = observed.next((message) => message.type === "retry_start");
    await f.manager.sendPrompt(f.session.id, "fail twice");
    await backoff;
    await f.manager.sendPrompt(f.session.id, "queued behind the failure", {
      streamingBehavior: "followUp",
    });
    return { f, observed };
  }

  it("starts a follow-up queued behind a run that fails, after its error, as classic does", async () => {
    const { f, observed } = await failWithQueuedFollowUp();
    // Retries run out and the run fails; nothing else is sent, yet the follow-up is answered.
    await observed.next(
      (message) =>
        message.type === "message_end" && JSON.stringify(message).includes("FOLLOW_UP_ANSWER"),
    );
    await vi.waitFor(() =>
      expect(observed.messages.some((message) => message.type === "agent_settled")).toBe(true),
    );
    expect(f.faux.state.callCount).toBe(3);
    expect(observed.messages.filter((message) => message.type === "retry_end")).toEqual([
      expect.objectContaining({ success: false, finalError: "429 still overloaded" }),
    ]);
    expect((await f.manager.getMessageQueue(f.session.id)).followUp).toEqual([]);
    // Settled once, after the follow-up's run: the failed run hands over to it.
    const types = observed.messages.map((message) => message.type);
    expect(types.filter((type) => type === "agent_settled")).toHaveLength(1);
    expect(types.lastIndexOf("agent_settled")).toBeGreaterThan(types.lastIndexOf("agent_start"));
    // Status holds busy from the failed run into the follow-up's, then settles ready once.
    expect(statusesOf(observed.messages)).toEqual(["busy", "ready"]);
    expect(f.manager.getActiveSession(f.session.id)?.status).toBe("ready");

    // The failure card is the failed run's last row, before the input it did not cause.
    const harness = (
      f.manager as unknown as { active: Map<string, { sdkBackend: { harness: Harness } }> }
    ).active.get(f.session.id)!.sdkBackend.harness;
    const id = f.storage.getSession(f.session.id)!.serverDurable!.conversationId as ConversationId;
    const page = await (await harness.conversation(id, context))!.entries(
      {},
      500,
      undefined,
      context,
    );
    const entries = [...page.items].reverse();
    const at = (match: (entry: (typeof entries)[number]) => boolean): number =>
      entries.findIndex(match);
    const failedAnswer = entries.findLastIndex(
      (entry) =>
        entry.model?.[0]?.role === "assistant" &&
        (entry.model[0] as { stopReason?: string }).stopReason === "error",
    );
    const card = at((entry) => entry.kind === DURABLE_FAILURE_ENTRY_KIND);
    const queued = at((entry) =>
      JSON.stringify(entry.model ?? []).includes("queued behind the failure"),
    );
    const answered = at((entry) => JSON.stringify(entry.model ?? []).includes("FOLLOW_UP_ANSWER"));
    expect(failedAnswer).toBeGreaterThanOrEqual(0);
    expect([failedAnswer < card, card < queued, queued < answered]).toEqual([true, true, true]);
    observed.unsubscribe();
  });

  it("runs the follow-up queued behind a failed run before an autoStop session stops", async () => {
    const { f, observed } = await failWithQueuedFollowUp({ autoStop: true });
    const answered = observed.next(
      (message) =>
        message.type === "message_end" && JSON.stringify(message).includes("FOLLOW_UP_ANSWER"),
    );
    await answered;
    expect(f.faux.state.callCount).toBe(3);
    // Then it settles, once, and stops as autoStop asks.
    await vi.waitFor(() => expect(f.manager.isActive(f.session.id)).toBe(false), {
      timeout: 8_000,
    });
    expect(observed.messages.filter((message) => message.type === "agent_settled")).toHaveLength(1);
    observed.unsubscribe();
  });

  describe("program status", () => {
    /**
     * Each program status change the session told the push and Live Activity notifiers, as
     * `state kind message`. Pushes and Live Activity updates follow these changes alone.
     */
    function programStatusesOf(manager: SessionManager, sessionId: string): string[] {
      const told: string[] = [];
      manager.on("program_status_change", (session: Session, change: ProgramStatusSync) => {
        if (session.id !== sessionId) return;
        const { state, kind, message } = change.current;
        told.push([state, kind, message].filter(Boolean).join(" "));
      });
      return told;
    }

    async function settled(f: Awaited<ReturnType<typeof fixture>>): Promise<void> {
      await vi.waitFor(() => {
        const active = f.manager.getActiveSession(f.session.id);
        expect(active?.status).toBe("ready");
        expect(active?.programStatus?.state).not.toBe("working");
      });
    }

    it("works, then is done when a run answers", async () => {
      const f = await fixture([fauxAssistantMessage("ANSWER")]);
      await f.manager.startSession(f.session.id, f.workspace);
      const told = programStatusesOf(f.manager, f.session.id);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "question");
      await settled(f);
      expect(told).toEqual(["working Durable proof", "done Durable proof"]);
      observed.unsubscribe();
    });

    it("stays working through retries and fails with the last error", async () => {
      const failure = (text: string) =>
        fauxAssistantMessage("", { stopReason: "error", errorMessage: text });
      const f = await fixture(
        [failure("429 overloaded"), failure("429 overloaded again"), failure("429 gave up")],
        { settings: { retry: { enabled: true, maxRetries: 2, baseDelayMs: 20 } } },
      );
      await f.manager.startSession(f.session.id, f.workspace);
      const told = programStatusesOf(f.manager, f.session.id);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "retry");
      await settled(f);
      expect(told).toEqual(["working Durable proof", "error 429 gave up"]);
      observed.unsubscribe();
    });

    it("is done after a stopped run", async () => {
      const f = await fixture([fauxAssistantMessage("A long answer cut off by a stop.")], {
        slow: true,
      });
      await f.manager.startSession(f.session.id, f.workspace);
      const told = programStatusesOf(f.manager, f.session.id);
      const observed = observe(f.manager, f.session.id);
      const delta = observed.next((message) => message.type === "text_delta");
      await f.manager.sendPrompt(f.session.id, "Stream slowly");
      await delta;
      await f.manager.sendAbort(f.session.id);
      await settled(f);
      expect(told).toEqual(["working Durable proof", "done Durable proof"]);
      observed.unsubscribe();
    });

    it("stays working from a failed run into the follow-up it continues with", async () => {
      const { f, observed } = await failWithQueuedFollowUp();
      const told = programStatusesOf(f.manager, f.session.id);
      await observed.next(
        (message) =>
          message.type === "message_end" && JSON.stringify(message).includes("FOLLOW_UP_ANSWER"),
      );
      await settled(f);
      expect(told).toEqual(["done Durable proof"]);
      observed.unsubscribe();
    });

    it("shows a manual compaction, then done or its error", async () => {
      const f = await fixture(
        [
          fauxAssistantMessage("Old context ".repeat(50)),
          fauxAssistantMessage("Latest"),
          fauxAssistantMessage("## Goal\nSummary"),
          fauxAssistantMessage("More context ".repeat(50)),
          fauxAssistantMessage("", { stopReason: "error", errorMessage: "invalid summary" }),
        ],
        { settings: compactionSettings },
      );
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "first");
      await answer(f, observed, "second");
      await settled(f);
      const told = programStatusesOf(f.manager, f.session.id);
      await f.manager.runCommand(f.session.id, { type: "compact" });
      await settled(f);
      expect(told).toEqual(["working Compacting context", "done Durable proof"]);
      told.length = 0;
      await answer(f, observed, "third");
      await settled(f);
      const end = observed.next((message) => message.type === "compaction_end");
      await expect(f.manager.runCommand(f.session.id, { type: "compact" })).rejects.toThrow();
      await end;
      await settled(f);
      expect(told).toEqual([
        "working Durable proof",
        "done Durable proof",
        "working Compacting context",
        "error Summarization failed: invalid summary",
      ]);
      observed.unsubscribe();
    });

    it("runs a follow-up sent during a manual compaction without failing on the compaction", async () => {
      let entered!: () => void;
      let release!: () => void;
      const summarizing = new Promise<void>((resolve) => {
        entered = resolve;
      });
      const held = new Promise<void>((resolve) => {
        release = resolve;
      });
      const f = await fixture(
        [
          fauxAssistantMessage("Old context ".repeat(50)),
          fauxAssistantMessage("Latest"),
          async () => {
            entered();
            await held;
            return fauxAssistantMessage("", {
              stopReason: "error",
              errorMessage: "invalid summary",
            });
          },
          fauxAssistantMessage("QUEUED ANSWER"),
        ],
        { settings: compactionSettings },
      );
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "first");
      await answer(f, observed, "second");
      await settled(f);
      const told = programStatusesOf(f.manager, f.session.id);
      const compact = expect(
        f.manager.runCommand(f.session.id, { type: "compact" }),
      ).rejects.toThrow();
      await summarizing;
      await f.manager.sendPrompt(f.session.id, "queued behind the compaction", {
        streamingBehavior: "followUp",
      });
      const answered = observed.next(
        (message) => message.type === "message_end" && JSON.stringify(message).includes("QUEUED"),
      );
      release();
      await compact;
      await answered;
      await settled(f);
      // The follow-up's run starts while the compaction runs; its answer, not the failed
      // compaction, is the outcome.
      expect(told).toEqual([
        "working Compacting context",
        "working Durable proof",
        "done Durable proof",
      ]);
      observed.unsubscribe();
    });

    it("tells a compaction that failed before a new run in the same value first", async () => {
      // A value that ends an idle compaction and shows a new run: the watch folds commits into
      // one value, which a live session cannot be made to do on cue, so the test hands the
      // backend that frame itself.
      let listener!: (frame: ClassicFrame) => Promise<void>;
      const start = DurableClassicEvents.prototype.start;
      vi.spyOn(DurableClassicEvents.prototype, "start").mockImplementation(function (
        this: DurableClassicEvents,
        next,
      ) {
        listener = next;
        return start.call(this, next);
      });
      const f = await fixture([fauxAssistantMessage("ANSWER")]);
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "first");
      await settled(f);
      const told = programStatusesOf(f.manager, f.session.id);
      const frame = (fields: Partial<ClassicFrame>): ClassicFrame => ({
        events: [],
        appended: [],
        placed: [],
        compactionsEnded: [],
        inboxChanged: false,
        runStarted: false,
        newRun: false,
        runEnded: false,
        settled: false,
        taskFailures: [],
        ...fields,
      });
      await listener(frame({ compacting: true }));
      await listener(
        frame({
          compacting: false,
          compactionsEnded: [
            { reason: "manual", aborted: false, errorMessage: "Summarization failed: boom" },
          ],
          runStarted: true,
          newRun: true,
          events: [{ type: "agent_start" }] as ClassicFrame["events"],
        }),
      );
      // The run settles without an answer: its outcome is its own, not the compaction's.
      await listener(
        frame({
          runEnded: true,
          settled: true,
          events: [
            { type: "agent_end", messages: [], willRetry: false },
            { type: "agent_settled" },
          ] as ClassicFrame["events"],
        }),
      );
      expect(told).toEqual([
        "working Compacting context",
        "error Summarization failed: boom",
        "working Durable proof",
        "done Durable proof",
      ]);
      observed.unsubscribe();
    });

    it("is idle after a cancelled manual compaction", async () => {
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
      await settled(f);
      const told = programStatusesOf(f.manager, f.session.id);
      const end = observed.next((message) => message.type === "compaction_end");
      const rejected = expect(
        f.manager.runCommand(f.session.id, { type: "compact" }),
      ).rejects.toThrow();
      await summarizing;
      const { harness } = await opening.mock.results[0]!.value;
      const task = (await harness.inspect(context)).tasks.find(
        (item: { record: { kind: string } }) => item.record.kind === "pi.compaction",
      );
      await harness.abortTask(task!.record.id, context);
      await end;
      await rejected;
      await settled(f);
      expect(told).toEqual(["working Compacting context", "idle"]);
      observed.unsubscribe();
    });

    it("fails a run whose blocking compaction fails, with the compaction's error", async () => {
      const f = await fixture(
        [
          fauxAssistantMessage("Old context ".repeat(200)),
          fauxAssistantMessage("", { stopReason: "error", errorMessage: "invalid summary" }),
        ],
        {
          settings: {
            compaction: { enabled: true, keepRecentTokens: 1, reserveTokens: 127_900 },
            retry: { enabled: false },
          },
        },
      );
      await f.manager.startSession(f.session.id, f.workspace);
      const observed = observe(f.manager, f.session.id);
      await answer(f, observed, "first");
      await settled(f);
      const told = programStatusesOf(f.manager, f.session.id);
      const end = observed.next((message) => message.type === "compaction_end");
      await f.manager.sendPrompt(f.session.id, "needs room");
      await end;
      await settled(f);
      expect(told).toEqual([
        "working Durable proof",
        "working Compacting context",
        "working Durable proof",
        "error Summarization failed: invalid summary",
      ]);
      observed.unsubscribe();
    });

    it("shows a run's overflow compaction, then done with its retried answer", async () => {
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
      await settled(f);
      const told = programStatusesOf(f.manager, f.session.id);
      await answer(f, observed, "overflow");
      await settled(f);
      expect(told).toEqual([
        "working Durable proof",
        "working Compacting context",
        "working Durable proof",
        "done Durable proof",
      ]);
      observed.unsubscribe();
    });
  });

  it("records turn telemetry, change stats, git status and layout cards for its tool calls", async () => {
    const repo = makeTempDir("oppi-server-durable-repo-");
    execFileSync("git", ["init", "-q"], { cwd: repo });
    const metrics: string[] = [];
    const telemetry = {
      record(name: string, fields: Record<string, unknown>, tags: Record<string, unknown>) {
        if (!TURN_METRICS.has(name)) return;
        // Durations vary run to run: only whether one was measured.
        const shown = { ...fields, ...("duration_ms" in fields ? { duration_ms: "ms" } : {}) };
        metrics.push(`${name} ${JSON.stringify(shown)} ${JSON.stringify(tags)}`);
      },
    } as unknown as ServerTelemetry;
    const call = (name: string, args: Record<string, unknown>, id: string) =>
      fauxAssistantMessage([fauxToolCall(name, args, { id })], { stopReason: "toolUse" });
    const f = await fixture(
      [
        call("write", { path: "note.txt", content: "hello\n" }, "write-note"),
        call("edit", { path: "note.txt", edits: [{ oldText: "hello", newText: "world" }] }, "edit"),
        call("edit", { path: "note.txt", edits: [{ oldText: "absent", newText: "x" }] }, "miss"),
        call("bash", { command: "echo hi" }, "bash"),
        call("write", { path: ".oppi/layouts/board.json", content: "{}" }, "layout"),
        fauxAssistantMessage([fauxThinking("Done thinking."), fauxText("DONE")]),
        fauxAssistantMessage("", { stopReason: "error", errorMessage: "429 overloaded" }),
        fauxAssistantMessage("RECOVERED"),
        fauxAssistantMessage("## Goal\nSummary"),
      ],
      { settings: compactionSettings, hostMount: repo, metrics: telemetry },
    );
    f.manager.layoutFiles = new LayoutFiles(f.storage, { emitWorkspaceLayoutsChanged() {} });
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const layout = observed.next((message) => message.type === "layout_proposal");
    await answer(f, observed, "work");
    await layout;
    await observed.next((message) => message.type === "git_status");
    await answer(f, observed, "retry");
    const compacted = observed.next((message) => message.type === "compaction_end");
    await f.manager.runCommand(f.session.id, { type: "compact" });
    await compacted;
    await vi.waitFor(() => expect(f.manager.getActiveSession(f.session.id)?.status).toBe("ready"));

    const summaryStats: string[] = [];
    for (const message of observed.messages) {
      if (message.type !== "session_summary") continue;
      const shown = JSON.stringify(message.summary.changeStats ?? null);
      if (shown !== summaryStats.at(-1)) summaryStats.push(shown);
    }
    const tags = '{"runtime":"durable","provider":"faux","model":"faux-1","thinking":"off"';
    const usage = (output: number) =>
      `server.turn_usage {"input_tokens":0,"output_tokens":${output},"cost_usd_micros":0} ${tags}}`;
    const tool = (name: string, status: string) =>
      `server.tool_call {"duration_ms":"ms"} ${tags},"tool":"${name}","status":"${status}"}`;
    const ttft = `server.turn_ttft {"duration_ms":"ms"} ${tags}}`;
    expect(metrics).toEqual([
      usage(12),
      tool("write", "ok"),
      usage(18),
      tool("edit", "ok"),
      usage(18),
      tool("edit", "error"),
      usage(7),
      tool("bash", "ok"),
      usage(14),
      tool("write", "ok"),
      ttft,
      usage(5),
      `server.turn {"duration_ms":"ms","tool_calls":5} ${tags},"status":"ok"}`,
      `server.auto_retry {"attempt":1} ${tags}}`,
      usage(0),
      ttft,
      usage(3),
      `server.turn {"duration_ms":"ms","tool_calls":0} ${tags},"status":"ok"}`,
      `server.compaction {"duration_ms":"ms"} ${tags},"status":"ok"}`,
    ]);
    const changedFiles = ["note.txt", ".oppi/layouts/board.json"];
    expect(f.manager.getActiveSession(f.session.id)?.changeStats).toEqual({
      changedFiles,
      compactionCount: 1,
      filesChanged: 2,
      mutatingToolCalls: 4,
    });
    // Each change reaches the session list as it happens.
    const stats = (calls: number, files: string[], compactions?: number) =>
      JSON.stringify({
        mutatingToolCalls: calls,
        ...(compactions ? { compactionCount: compactions } : {}),
        filesChanged: files.length,
        changedFiles: files,
      });
    expect(summaryStats).toEqual([
      "null",
      stats(1, ["note.txt"]),
      stats(2, ["note.txt"]),
      stats(3, ["note.txt"]),
      stats(4, changedFiles),
      stats(4, changedFiles, 1),
    ]);
    const gitStatus = observed.messages.filter((message) => message.type === "git_status");
    expect(gitStatus.at(-1)).toMatchObject({
      worktreeId: "main",
      status: {
        isGitRepo: true,
        files: [
          { path: ".oppi/", status: "??" },
          { path: "note.txt", status: "??", addedLines: 1 },
        ],
      },
    });
    expect(observed.messages.filter((message) => message.type === "layout_proposal")).toMatchObject(
      [
        {
          toolCallId: "layout",
          name: "board",
          path: ".oppi/layouts/board.json",
          worktreeId: "main",
          file: { state: "invalid" },
        },
      ],
    );
    observed.unsubscribe();
  });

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

  it("rebinds SQLite state and resumes the same unfinished submission without a continuation user message", async () => {
    const f = await fixture(
      [
        fauxAssistantMessage(
          "An interrupted streaming response that remains pending across a close.",
        ),
      ],
      { slow: true },
    );
    // Real Harness close models process loss without a recorded Oppi shutdown.
    let harness = await openHarness(f.dir, f.models);
    const first = await backend(harness, f.models, f.session, f.dir);
    const conversation = (await harness.conversation(
      f.session.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    const events = await conversation.watch(context);
    let partial!: () => void;
    const started = new Promise<void>((resolve) => {
      partial = resolve;
    });
    events.start(async (call) => {
      if (
        call.kind === "value" &&
        (call.value.docs["pi.live"] as LiveState | undefined)?.generation?.message
      )
        partial();
    });
    await first.prompt("Continue exactly this original turn", { clientTurnId: "restart-turn" });
    await expect(
      first.prompt("Conflicting live text", { clientTurnId: "restart-turn" }),
    ).rejects.toThrow("clientTurnId conflict");
    await started;
    const persisted = JSON.parse(JSON.stringify(f.session)) as Session;
    await events.stop();
    await harness.close(context);
    harnesses.splice(harnesses.indexOf(harness), 1);
    f.faux.setResponses([fauxAssistantMessage("RESUMED_EXACTLY_ONCE")]);
    // Fast provider for the resumed answer; the faux response may still stream.
    harness = await openHarness(f.dir, f.models);
    const resumed = await backend(harness, f.models, persisted, f.dir);
    expect(persisted.serverDurable).toEqual(f.session.serverDurable);
    harness.resume();
    const rebound = (await harness.conversation(
      persisted.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    await rebound.waitForIdle(context);
    expect((await resumed.messages()).filter((message) => message.role === "user")).toHaveLength(1);
    expect(
      (await resumed.messages()).filter(
        (message) =>
          message.role === "assistant" &&
          Array.isArray(message.content) &&
          message.content.some((block: { text?: string }) => block.text === "RESUMED_EXACTLY_ONCE"),
      ),
    ).toHaveLength(1);
    const accepted = vi.fn();
    await resumed.prompt("Continue exactly this original turn", {
      clientTurnId: "restart-turn",
      onPreflightAccepted: accepted,
    });
    expect(accepted).not.toHaveBeenCalled();
    await expect(
      resumed.prompt("Different text", {
        clientTurnId: "restart-turn",
        onPreflightAccepted: accepted,
      }),
    ).rejects.toThrow("clientTurnId conflict");
    expect(accepted).not.toHaveBeenCalled();
    expect(f.faux.state.callCount).toBe(2);
    await resumed.dispose();
  }, 15_000);

  // pi-durable charges a request a crash cut off as a failed attempt instead of resending it.
  // With a retry left the backoff resends it; with none the run ends `interrupted`, and the
  // backend continues it, so the turn still gets its answer and no failure card.
  it.each([
    ["retries", { enabled: true, baseDelayMs: 1 }],
    ["continues once no retry is left", { enabled: false }],
  ] as const)(
    "answers a turn a crash cut off mid-answer: %s",
    async (_label, retry) => {
      const f = await fixture(
        [fauxAssistantMessage("A long answer the host dies in the middle of. ".repeat(20))],
        { slow: true },
      );
      const harness = await openHarness(f.dir, f.models);
      const first = await backend(harness, f.models, f.session, f.dir);
      const id = f.session.serverDurable!.conversationId! as ConversationId;
      const conversation = (await harness.conversation(id, context))!;
      await first.prompt("Answer this once", { clientTurnId: "crash-turn" });
      const crashed = await crashImage(harness, conversation.id, f.dir);
      await first.dispose();
      f.faux.setResponses([fauxAssistantMessage("ANSWERED_AFTER_CRASH")]);
      const reopened = await openHarness(crashed, f.models, undefined, retry);
      const resumed = await backend(reopened, f.models, f.session, crashed);
      const rebound = (await reopened.conversation(id, context))!;
      await vi.waitFor(
        async () => {
          const messages = await resumed.messages();
          expect(
            messages.filter(
              (message) =>
                message.role === "assistant" &&
                JSON.stringify(message.content).includes("ANSWERED_AFTER_CRASH"),
            ),
          ).toHaveLength(1);
        },
        { timeout: 10_000 },
      );
      await rebound.waitForIdle(context);
      const messages = await resumed.messages();
      expect(messages.filter((message) => message.role === "user")).toHaveLength(1);
      const entries = (await rebound.entries({}, 50, undefined, context)).items;
      expect(entries.some((entry) => entry.kind === DURABLE_FAILURE_ENTRY_KIND)).toBe(false);
      await resumed.dispose();
    },
    20_000,
  );

  /** A store whose run a crash cut off and pi-durable then ended `interrupted`, with nothing attached. */
  async function interruptedWithoutSession(
    f: Awaited<ReturnType<typeof fixture>>,
    id: ConversationId,
    crashed: string,
  ): Promise<Harness> {
    const reopened = await openHarness(crashed, f.models, undefined, { enabled: false });
    reopened.resume();
    await vi.waitFor(
      async () => {
        const live = await reopened.snapshot(LiveDoc, id, context);
        expect(live?.run).toBeUndefined();
        expect(live?.runFailure?.reason).toBe("interrupted");
      },
      { timeout: 10_000 },
    );
    return reopened;
  }

  it("continues a run a crash cut off before any session attached, once one attaches", async () => {
    const f = await fixture(
      [fauxAssistantMessage("A long answer the host dies in the middle of. ".repeat(20))],
      { slow: true },
    );
    const harness = await openHarness(f.dir, f.models);
    const first = await backend(harness, f.models, f.session, f.dir);
    const id = f.session.serverDurable!.conversationId! as ConversationId;
    await first.prompt("Answer this once", { clientTurnId: "attach-crash-turn" });
    const crashed = await crashImage(harness, id, f.dir);
    await first.dispose();
    f.faux.setResponses([fauxAssistantMessage("ANSWERED_ON_ATTACH")]);
    const reopened = await interruptedWithoutSession(f, id, crashed);
    const resumed = await backend(reopened, f.models, f.session, crashed);
    await vi.waitFor(
      async () => expect(JSON.stringify(await resumed.messages())).toContain("ANSWERED_ON_ATTACH"),
      { timeout: 10_000 },
    );
    const conversation = (await reopened.conversation(id, context))!;
    await conversation.waitForIdle(context);
    const entries = (await conversation.entries({}, 50, undefined, context)).items;
    expect(entries.some((entry) => entry.kind === DURABLE_FAILURE_ENTRY_KIND)).toBe(false);
    await resumed.dispose();
  }, 20_000);

  it("continues a crash-cut run once, then shows a card when its continue is cut off too", async () => {
    const long = "A long answer the host dies in the middle of. ".repeat(20);
    const f = await fixture([fauxAssistantMessage(long)], { slow: true });
    const harness = await openHarness(f.dir, f.models);
    const first = await backend(harness, f.models, f.session, f.dir);
    const id = f.session.serverDurable!.conversationId! as ConversationId;
    await first.prompt("Answer this once", { clientTurnId: "twice-crash-turn" });
    const crashedOnce = await crashImage(harness, id, f.dir);
    await first.dispose();
    // The continue streams slowly too, and the host dies in the middle of it as well.
    f.faux.setResponses([fauxAssistantMessage(long)]);
    const second = await openHarness(crashedOnce, f.models, undefined, { enabled: false });
    const continuing = await backend(second, f.models, f.session, crashedOnce);
    const crashedTwice = await crashImage(second, id, crashedOnce);
    await continuing.dispose();
    const calls = f.faux.state.callCount;
    f.faux.setResponses([fauxAssistantMessage("MUST_NOT_RUN")]);
    const third = await interruptedWithoutSession(f, id, crashedTwice);
    const failure = (await third.snapshot(LiveDoc, id, context))!.runFailure!;
    const records = await Promise.all(
      failure.inputs.map(async (input) =>
        (await third.submission(input, context))!.status(context),
      ),
    );
    // The run the second crash ended was Oppi's continue.
    expect(records.some((record) => record.type === "continue")).toBe(true);
    const resumed = await backend(third, f.models, f.session, crashedTwice);
    const conversation = (await third.conversation(id, context))!;
    await vi.waitFor(
      async () => {
        const entries = (await conversation.entries({}, 50, undefined, context)).items;
        const cards = entries.filter((entry) => entry.kind === DURABLE_FAILURE_ENTRY_KIND);
        expect(cards).toHaveLength(1);
        expect(JSON.stringify(cards[0]!.data)).toContain("interrupted");
      },
      { timeout: 10_000 },
    );
    await new Promise((resolve) => setTimeout(resolve, 300));
    expect((await third.snapshot(LiveDoc, id, context))?.run).toBeUndefined();
    expect(f.faux.state.callCount).toBe(calls);
    expect(JSON.stringify(await resumed.messages())).not.toContain("MUST_NOT_RUN");
    await resumed.dispose();
  }, 30_000);

  it("marks two crashed stopped conversations while paused before the third runs its tool", async () => {
    const f = await fixture([]);
    const sessions = [
      f.session,
      createDurableSession(f.storage, "stopped-2"),
      createDurableSession(f.storage, "continue-3"),
    ];
    const effects: number[] = [];
    let recoveredAll!: () => void;
    const allRecovered = new Promise<void>((resolve) => {
      recoveredAll = resolve;
    });
    let recovering = false;
    let entered = 0;
    let allEntered!: () => void;
    const started = new Promise<void>((resolve) => {
      allEntered = resolve;
    });
    const tool: ToolRegistration = {
      name: "side_effect_counter",
      description: "Deterministic restart probe",
      parameters: obj({}),
      replay: "safe",
      async execute(_args, api, callContext) {
        if (!recovering) {
          if (++entered === 3) allEntered();
          await new Promise<void>((_resolve, reject) => {
            callContext.abortSignal!.addEventListener(
              "abort",
              () => reject(callContext.abortSignal!.reason),
              { once: true },
            );
          });
        }
        effects.push(api.conversationId);
        if (effects.length === 3) recoveredAll();
        return { output: [{ type: "text", text: "counted" }] };
      },
    };
    let harness = await openHarness(f.dir, f.models, tool);
    const taskIds = [];
    for (const [index, session] of sessions.entries()) {
      const conversation = await harness.createConversation(
        {
          ownership: { kind: "ownerless" },
          agent: { model: { provider: "faux", modelId: "faux-1" }, tools: [tool], cwd: f.dir },
        },
        context,
      );
      session.workspaceId = f.workspace.id;
      session.serverDurable = {
        storeId: sessions[0]!.id,
        conversationId: conversation.id,
      };
      session.status = index === 2 ? "busy" : "stopping";
      f.storage.saveSession(session);
      if (index < 2)
        await conversation.commit(async (tx) => {
          const inbox = await tx.doc(InboxDoc, conversation.id);
          const input = await tx.createSubmission({
            conversationId: conversation.id,
            type: "input",
            status: "queued",
            requestId: `stopped-input-${index}`,
          });
          inbox.items.push({ id: input.id, mode: "followUp", content: "Never deliver" });
        }, context);
      taskIds.push(
        await conversation.commit(async (tx) => {
          const assistant = await tx.appendEntry(AssistantEntry, conversation.id, {
            model: [
              {
                role: "assistant",
                content: [fauxToolCall(tool.name, {}, { id: "counter" })],
                api: "faux",
                provider: "faux",
                model: "faux-1",
                usage: {
                  input: 0,
                  output: 0,
                  cacheRead: 0,
                  cacheWrite: 0,
                  totalTokens: 0,
                  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
                },
                stopReason: "toolUse",
                timestamp: 1,
              },
            ],
          });
          return tx.createTask(
            ToolTask,
            { assistant: assistant.id, callId: "counter" },
            { ownership: { kind: "conversation" } },
          );
        }, context),
      );
    }
    harness.resume();
    await started;
    await harness.close(context);
    harnesses.splice(harnesses.indexOf(harness), 1);
    recovering = true;
    harness = await openHarness(f.dir, f.models, tool);
    expect((await harness.inspect(context)).scheduling).toBe("paused");
    const idle = f.storage.createSession("Already idle stopped conversation", "faux/faux-1");
    idle.status = "stopped";
    idle.serverDurable = {
      storeId: sessions[0]!.id,
      conversationId: (
        await harness.createConversation({ ownership: { kind: "ownerless" } }, context)
      ).id,
    };
    f.storage.saveSession(idle);
    // The idle cleanup is first. A delayed next handle read is a plausible
    // startup interleaving: if cleanup enabled scheduling, tools can run before
    // the remaining stopped conversations have been marked.
    vi.spyOn(f.storage, "listSessions").mockImplementation(() =>
      [idle, ...sessions].map((session) => structuredClone(session)),
    );
    const conversation = harness.conversation.bind(harness);
    vi.spyOn(harness, "conversation").mockImplementation(async (id, callContext) => {
      if (
        id === sessions[0]!.serverDurable!.conversationId &&
        (await harness.inspect(context)).scheduling === "running"
      )
        await allRecovered;
      return conversation(id, callContext);
    });
    mockDurableOpen(harness, f.models);
    queueOrphanedSessionsForRestart(f.storage);
    await f.manager.resumeDurableSessions();
    await Promise.all(taskIds.map((id) => harness.waitForTask(id, context)));
    expect(effects).toEqual([sessions[2]!.serverDurable!.conversationId]);
    expect((await harness.inspect(context)).submissions).toEqual([]);
    expect(f.manager.isActive(sessions[0]!.id)).toBe(false);
    expect(f.manager.isActive(sessions[1]!.id)).toBe(false);
    expect(f.manager.isActive(sessions[2]!.id)).toBe(true);
  });

  it("rechecks the restart queue after an earlier attach so a startup stop wins", async () => {
    const f = await fixture([]);
    const harness = await openHarness(f.dir, f.models);
    const second = createDurableSession(f.storage, "Stop during startup");
    for (const session of [f.session, second]) {
      await backend(harness, f.models, session, f.dir);
      session.workspaceId = f.workspace.id;
      session.status = "busy";
      f.storage.saveSession(session);
    }
    mockDurableOpen(harness, f.models);
    queueOrphanedSessionsForRestart(f.storage);
    const ordered = f.storage
      .listSessions()
      .filter((session) => session.serverDurable?.conversationId !== undefined);
    const stopped = ordered[1]!;
    const start = restoreStarts(f.manager).startSessionNow.bind(f.manager);
    const starts = vi
      .spyOn(restoreStarts(f.manager), "startSessionNow")
      .mockImplementation(async (id, workspace) => {
        await f.manager.stopSession(stopped.id);
        return start(id, workspace);
      });
    await f.manager.resumeDurableSessions();
    expect(starts.mock.calls.map(([id]) => id)).toEqual([ordered[0]!.id]);
    expect(f.manager.isActive(stopped.id)).toBe(false);
  });

  it.each(["startEvents", "resume"] as const)(
    "leaves no live runtime behind when %s fails after the session registered",
    async (failing) => {
      const f = await fixture([]);
      const dispose = vi.spyOn(DurableBackend.prototype, "dispose");
      const failure = new Error(`${failing} failed`);
      if (failing === "startEvents")
        vi.spyOn(DurableBackend.prototype, "startEvents").mockRejectedValueOnce(failure);
      else vi.spyOn(SessionHost.prototype, "resume").mockRejectedValueOnce(failure);

      await expect(f.manager.startSession(f.session.id, f.workspace)).rejects.toBe(failure);

      // The session is not live, its backend is gone, and its workspace slot is free.
      expect(f.manager.isActive(f.session.id)).toBe(false);
      expect(dispose).toHaveBeenCalled();
      expect((dispose.mock.contexts[0] as DurableBackend).isDisposed).toBe(true);
      const runtime = (f.manager as unknown as { runtimeManager: WorkspaceRuntime }).runtimeManager;
      expect(runtime.getWorkspaceSessionCount(f.workspace.id)).toBe(0);
      expect(f.storage.getSession(f.session.id)?.status).toBe("stopped");
    },
  );

  it("ends a row stopped without registering when a stop wins the durable start race", async () => {
    const f = await fixture([]);
    const realCreate = DurableBackend.create.bind(DurableBackend);
    let releaseGate!: () => void;
    const gate = new Promise<void>((resolve) => {
      releaseGate = resolve;
    });
    let createCalled!: () => void;
    const creating = new Promise<void>((resolve) => {
      createCalled = resolve;
    });
    vi.spyOn(DurableBackend, "create").mockImplementation(async (config) => {
      createCalled();
      await gate;
      return realCreate(config);
    });
    const savedStatuses: Array<Session["status"]> = [];
    const realSaveSession = f.storage.saveSession.bind(f.storage);
    vi.spyOn(f.storage, "saveSession").mockImplementation((session) => {
      savedStatuses.push(session.status);
      return realSaveSession(session);
    });

    const start = f.manager.startSession(f.session.id, f.workspace);
    await creating;
    const stop = f.manager.stopSession(f.session.id);
    releaseGate();
    const [startedSession] = await Promise.all([start, stop]);

    // The start resolves rather than rejects: a stop that wins the race is a cooperative
    // return, not a failure.
    expect(startedSession.status).toBe("stopped");
    expect(f.manager.isActive(f.session.id)).toBe(false);
    expect(f.storage.getSession(f.session.id)?.status).toBe("stopped");
    // The start never registers a runtime: the row is never saved `ready` on the way to
    // `stopped`, and none of the live-session stop machinery (which needs a registered
    // runtime) runs either.
    expect(savedStatuses).not.toContain("ready");
  });

  it("still fences a stopped conversation that a focused socket once watched", async () => {
    const f = await fixture([]);
    // A socket that subscribed to startup dialogs and left, with no start of its own.
    const leftover = createDurableSession(f.storage, "Watched, then stopped");
    leftover.serverDurable = { storeId: f.session.id, conversationId: 99 };
    f.storage.saveSession(leftover);
    f.manager.subscribeStartupUI(leftover.id, () => {})();
    leftover.status = "stopped";
    f.storage.saveSession(leftover);
    const abort = vi.spyOn(SessionHost.prototype, "abortConversations");

    await f.manager.startSession(f.session.id, f.workspace);

    expect(abort).toHaveBeenCalledWith(new Set([99]), { background: true });
    await f.manager.stopSession(f.session.id);
  });

  it("persists a busy sandbox restart attachment until its original submission settles once", async () => {
    let finishReply!: () => void;
    const replyGate = new Promise<void>((resolve) => {
      finishReply = resolve;
    });
    let generating!: () => void;
    const generationStarted = new Promise<void>((resolve) => {
      generating = resolve;
    });
    const f = await fixture([
      fauxAssistantMessage(
        [fauxToolCall("bash", { command: "controlled guest tool" }, { id: "sandbox-restart" })],
        { stopReason: "toolUse" },
      ),
      async () => {
        generating();
        await replyGate;
        return fauxAssistantMessage("SANDBOX_RECOVERED");
      },
    ]);
    f.workspace.runtime = "sandbox";
    f.storage.updateWorkspace(f.workspace.id, { runtime: "sandbox" });
    const result = { ok: true, exitCode: 0, stdout: "", stdoutBuffer: Buffer.alloc(0) };
    let stopGuest!: () => void;
    const guestStopped = new Promise<void>((resolve) => {
      stopGuest = resolve;
    });
    let guestCalls = 0;
    let markGuestStarted!: () => void;
    const guestStarted = new Promise<void>((resolve) => {
      markGuestStarted = resolve;
    });
    const vm: GondolinVm = {
      fs: {
        mkdir: async () => {},
        access: async () => {},
        readFile: async () => Buffer.alloc(0),
        writeFile: async () => {},
      },
      exec: (argv) => {
        const tool = argv.includes("oppi-exec");
        if (tool) guestCalls++;
        if (argv.includes("oppi-kill")) stopGuest();
        return Object.assign(tool ? guestStopped.then(() => result) : Promise.resolve(result), {
          async *output() {
            if (tool) {
              yield { stream: "stdout" as const, data: Buffer.from("42 12345\n") };
              yield { stream: "stdout" as const, data: Buffer.from("MID_TOOL\n") };
              markGuestStarted();
              await guestStopped;
            }
          },
          write() {},
          end() {},
        });
      },
    };
    vi.spyOn(SdkBackend, "ensureSandboxWorkspaceVm").mockResolvedValue(vm);
    const sdk = vi.spyOn(SdkBackend, "create");
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    // Native background jobs retain final output only. Synchronize on guest
    // execution, not CodingTools' former streaming-output projection.
    await f.manager.sendPrompt(f.session.id, "Keep this original turn", {
      clientTurnId: "sandbox-restart-turn",
    });
    await guestStarted;
    const { harness } = await opening.mock.results[0]!.value;
    const id = f.storage.getSession(f.session.id)!.serverDurable!.conversationId! as ConversationId;
    const placed = (await harness.inspect(context)).submissions.find(
      (item) => item.conversationId === id,
    )!;
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.session.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    projection.unsubscribe();
    const storage = new Storage(f.dir);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    let observed!: ReturnType<typeof observe>;
    let end!: Promise<ServerMessage>;
    // The row saved once the attachment found the run, before startup resumes scheduling and
    // before any state read: a crash there must find it busy.
    const savedAtResume: Array<string | undefined> = [];
    const resume = SessionHost.prototype.resume;
    vi.spyOn(SessionHost.prototype, "resume").mockImplementation(function (this: SessionHost) {
      savedAtResume.push(storage.getSession(f.session.id)?.status);
      return resume.call(this);
    });
    const start = restoreStarts(restarted).startSessionNow.bind(restarted);
    vi.spyOn(restoreStarts(restarted), "startSessionNow").mockImplementation(
      async (sessionId, workspace) => {
        const session = await start(sessionId, workspace);
        observed = observe(restarted, sessionId);
        end = observed.next((message) => message.type === "agent_end");
        return session;
      },
    );
    try {
      await restarted.resumeDurableSessions();
      await generationStarted;
      expect(new Set(savedAtResume)).toEqual(new Set(["busy"]));
      // GET /sessions reads persisted state, not the in-memory event projection.
      // No save-debounce delay or extra continuation input may be required.
      expect(restarted.isActive(f.session.id)).toBe(true);
      expect(restarted.getActiveSession(f.session.id)?.status).toBe("busy");
      expect(storage.getSession(f.session.id)?.status).toBe("busy");
      await restarted.refreshSessionState(f.session.id);
      expect(storage.getSession(f.session.id)?.status).toBe("busy");
      finishReply();
      await end;
      const resumed = (await opening.mock.results.at(-1)!.value).harness;
      expect(await (await resumed.submission(placed.id, context))!.status(context)).toMatchObject({
        status: "done",
      });
      const conversation = (await resumed.conversation(id, context))!;
      const entries = (await conversation.entries({}, 100, undefined, context)).items;
      expect(entries.filter((entry) => entry.kind === "pi.user")).toHaveLength(1);
      expect(
        entries
          .flatMap((entry) => entry.model ?? [])
          .filter((message) => message.role === "assistant" && message.stopReason === "stop"),
      ).toHaveLength(1);
      expect(
        entries.filter(
          (entry) =>
            entry.kind === "pi.tool-result" &&
            entry.data?.diagnostics?.some(
              (diagnostic: { code: string }) => diagnostic.code === "interrupted",
            ),
        ),
      ).toHaveLength(1);
      expect(guestCalls).toBe(1);
      expect(sdk).not.toHaveBeenCalled();
      expect(restarted.getActiveSession(f.session.id)?.status).toBe("ready");
    } finally {
      finishReply();
      observed?.unsubscribe();
    }
  });

  it("continues the same submission once after graceful shutdown mid-tool", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [
          fauxToolCall(
            "bash",
            { command: "printf 'once\\n' >> graceful-effects.log; printf 'MID_TOOL\\n'; sleep 60" },
            { id: "graceful-bash" },
          ),
        ],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("GRACEFUL_RESUMED"),
    ]);
    let markStarted!: () => void;
    const marker = new Promise<void>((resolve) => {
      markStarted = resolve;
    });
    const exec = NodeExecutionEnv.prototype.exec;
    vi.spyOn(NodeExecutionEnv.prototype, "exec").mockImplementation(
      function (command, options, execContext) {
        return exec.call(
          this,
          command,
          {
            ...options,
            onOutput: (text, stream) => {
              options?.onOutput?.(text, stream);
              if (text.includes("MID_TOOL")) markStarted();
            },
          },
          execContext,
        );
      },
    );
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    await f.manager.sendPrompt(f.session.id, "Continue the original submission", {
      clientTurnId: "graceful-turn",
    });
    await marker;
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.session.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    projection.unsubscribe();
    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    let observed!: ReturnType<typeof observe>;
    let end!: Promise<ServerMessage>;
    const start = restoreStarts(restarted).startSessionNow.bind(restarted);
    vi.spyOn(restoreStarts(restarted), "startSessionNow").mockImplementation(
      async (id, workspace) => {
        const result = await start(id, workspace);
        observed = observe(restarted, id);
        end = observed.next((message) => message.type === "agent_end");
        return result;
      },
    );
    await restarted.resumeDurableSessions();
    await end;
    const history = (await restarted.runCommand(f.session.id, { type: "get_messages" })) as {
      role: string;
      content: unknown;
    }[];
    expect(history.filter((message) => message.role === "user")).toHaveLength(1);
    expect(
      history.filter(
        (message) =>
          message.role === "assistant" &&
          JSON.stringify(message.content).includes("GRACEFUL_RESUMED"),
      ),
    ).toHaveLength(1);
    expect(readFileSync(join(f.dir, "graceful-effects.log"), "utf8")).toBe("once\n");
    const count = restarted.getActiveSession(f.session.id)!.messageCount;
    await restarted.sendPrompt(f.session.id, "Continue the original submission", {
      clientTurnId: "graceful-turn",
    });
    expect(restarted.getActiveSession(f.session.id)!.messageCount).toBe(count);
    await expect(
      restarted.sendPrompt(f.session.id, "Conflicting retry", { clientTurnId: "graceful-turn" }),
    ).rejects.toThrow("clientTurnId conflict");
    observed.unsubscribe();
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
