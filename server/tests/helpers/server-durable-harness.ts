import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeAll, beforeEach, expect, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import {
  fauxProvider,
  fauxToolCall,
  type FauxModelDefinition,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";
import { obj } from "@earendil-works/pi-schema";
import {
  Harness,
  createRegistry,
  ToolTask,
  AssistantEntry,
  LiveDoc,
  type ConversationId,
  type ConversationRetryPolicy,
  type Storage as DurableStorage,
  type ToolRegistration,
} from "@earendil-works/pi-durable";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { DurableBackend } from "../../src/durable-backend.js";
import { Storage } from "../../src/storage.js";
import { SessionManager } from "../../src/sessions.js";
import { DurableHarness, SessionHost } from "../../src/durable-harness.js";
import { queueOrphanedSessionsForRestart } from "../../src/session-restart-resume.js";
import type { ServerMessage, Session, Workspace } from "../../src/types.js";
import type { ServerTelemetry } from "../../src/telemetry/server-telemetry.js";
import { DurableAsk } from "../../plugins/ask/server.js";
import { DurableWorkingWords } from "../../plugins/working-words/server.js";
import { DurableBackgroundJobs } from "../../plugins/background-jobs/server.js";
import { createRouteHelpers } from "../../src/routes/http.js";
import { createSessionRoutes } from "../../src/routes/sessions.js";
import type { RouteContext } from "../../src/routes/types.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "../harness/durable-boot.js";
import { featuresOn } from "../harness/durable-features.js";
import { makeRequest, makeResponse } from "../harness/route-test-helpers.js";
import { makeTempDir } from "../harness/temp-dir.js";

export const TURN_METRICS = new Set([
  "server.turn",
  "server.turn_ttft",
  "server.turn_usage",
  "server.tool_call",
  "server.compaction",
  "server.auto_retry",
]);

export const compactionSettings = {
  compaction: { enabled: true, keepRecentTokens: 1, reserveTokens: 100, backgroundTokens: 0 },
  retry: { enabled: true, maxRetries: 2, baseDelayMs: 20 },
};

export const managers: SessionManager[] = [];
export const harnesses: Harness[] = [];
const harnessStorage = new WeakMap<Harness, DurableStorage>();

/** Register per-file plugin boot, isolated PI_CODING_AGENT_DIR, and manager/harness teardown. */
export function installServerDurableHooks(): void {
  const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
  beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);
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
}

export async function fixture(
  responses: FauxResponseStep[],
  options?: {
    slow?: boolean;
    settings?: Parameters<typeof SettingsManager.inMemory>[0];
    /** The workspace's folder, when not the fixture's data folder. */
    hostMount?: string;
    metrics?: ServerTelemetry;
    /** The faux provider's models, when more than `faux-1`. */
    fauxModels?: FauxModelDefinition[];
  },
) {
  const dir = makeTempDir("oppi-server-durable-test-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider({
    ...(options?.slow ? { tokensPerSecond: 10, tokenSize: { min: 1, max: 1 } } : {}),
    ...(options?.fauxModels ? { models: options.fauxModels } : {}),
  });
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

export function observe(manager: SessionManager, sessionId: string) {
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

export async function answer(
  f: Awaited<ReturnType<typeof fixture>>,
  observed: ReturnType<typeof observe>,
  text: string,
) {
  const end = observed.next((message) => message.type === "agent_end");
  await f.manager.sendPrompt(f.session.id, text);
  await end;
}

/** The statuses the session's summaries told a subscriber, in order, without repeats. */
export function statusesOf(messages: readonly ServerMessage[]): string[] {
  const statuses: string[] = [];
  for (const message of messages) {
    const status = message.type === "session_summary" ? message.summary.status : undefined;
    if (status && status !== statuses.at(-1)) statuses.push(status);
  }
  return statuses;
}

export async function openHarness(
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
export async function crashImage(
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

export type RestoreStart = (sessionId: string, workspace?: Workspace) => Promise<Session>;

/** The start a startup restore makes for each queued session, for `vi.spyOn` to wrap. */
export function restoreStarts(manager: SessionManager): { startSessionNow: RestoreStart } {
  return manager as unknown as { startSessionNow: RestoreStart };
}

/** Enrolled as an `engine: "durable"` create leaves it: durable, not yet bound. */
export function createDurableSession(storage: Storage, name: string): Session {
  const session = storage.createSession(name, "faux/faux-1");
  session.serverDurable = { storeId: session.id };
  storage.saveSession(session);
  return session;
}

/** The sessions routes over `manager`, with the runtime router's stop, as the server builds them. */
export function sessionRoute(manager: SessionManager, storage: Storage) {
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

export function attachHost(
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
export function mockDurableOpen(harness: Harness, models: ModelRuntime) {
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

export async function backend(
  harness: Harness,
  models: ModelRuntime,
  session: Session,
  dataDir: string,
) {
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

export async function crashedQueuedTools(f: Awaited<ReturnType<typeof fixture>>) {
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
