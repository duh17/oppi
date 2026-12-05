import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import type { Message } from "@earendil-works/pi-ai";
import {
  fauxProvider,
  fauxAssistantMessage,
  fauxToolCall,
  type FauxResponseFactory,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { SqliteStorage } from "@earendil-works/pi-durable/storage/sqlite";
import {
  AgentDoc,
  InboxDoc,
  LiveDoc,
  type ConversationId,
  type Harness,
  type TaskId,
  type ToolExecutionApi,
} from "@earendil-works/pi-durable";
import { createDurableSessions } from "../plugins/subagents/server.js";
import {
  SUBAGENT_WIDGET_TASK,
  SubagentDismissals,
  SubagentPill,
  Subagents,
  ensureSubagentWidget,
} from "../plugins/subagents/contract.js";
import {
  DISMISS,
  loadSubagents,
  subagentsPage,
  subagentsView,
  type SubagentsState,
} from "../plugins/subagents/view.js";
import { isLive, rowDetail, widgetChrome, type Subagent } from "../plugins/subagents/subagents.js";
import type { ViewSessionTarget } from "../src/plugin-views.js";
import { DurableJobs } from "../plugins/background-jobs/contract.js";
import { ACTIVITY_INTERVAL_MS, WATCH_INVOCATION_MS } from "../plugins/subagents/widget.js";
import { collected } from "./helpers/collected.js";
import { OppiAgentDoc } from "../src/durable-agent.js";
import { createWorkspaceWorktree, listWorkspaceWorktrees } from "../src/worktrees.js";
import { CONTEXT_NOTE_ENTRY_KIND } from "../src/durable-ui.js";
import { DurableThreads } from "../src/durable-threads.js";
import { DurableHarness, DurableRuntime, SessionHost } from "../src/durable-harness.js";
import { durableStoreDir, durableStoreSqlitePath } from "../src/durable-store.js";
import { BasePromptDoc, ProjectContextDoc } from "../plugins/project-context/contract.js";
import { AgentLaunchService, DelegationPolicyError } from "../src/agent-launch-service.js";
import { createAgentRoutes } from "../src/routes/agents.js";
import { createAgentScheduleDispatchHooks } from "../src/agent-schedule-dispatch.js";
import type {
  ExistingSessionDispatchInput,
  NewSessionDispatchInput,
} from "../src/agent-schedules.js";
import { SessionManager } from "../src/sessions.js";
import { durableStoreId } from "../src/session-runtime-capabilities.js";
import { SessionRuntimes } from "../src/runtime-router.js";
import { readDurableTrace } from "../src/durable-history.js";
import { serverResourceId } from "../src/server-resource-id.js";
import { Storage } from "../src/storage.js";
import { importPiDist } from "../src/pi-private.js";
import { MODEL_PROVIDER_REQUIRED, RequiredModelUnavailableError } from "../src/model-resolution.js";
import { recordLiveSessionsForRestart } from "../src/session-restart-resume.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createIdentityRoutes } from "../src/routes/identity.js";
import { createSessionRoutes } from "../src/routes/sessions.js";
import type { RouteContext } from "../src/routes/types.js";
import type { ServerConfig, ServerMessage, Session } from "../src/types.js";
import {
  makeRequest,
  makeResponse,
  makeUnconfiguredVoiceBackendHealth,
} from "./harness/route-test-helpers.js";
import { featuresOn } from "./harness/durable-features.js";
import { makeTempDir } from "./harness/temp-dir.js";
import { toolArguments, toolNamed } from "./helpers/tool-arguments.js";

const managers: SessionManager[] = [];
const gates: Array<() => void> = [];
const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
beforeEach(() => {
  process.env.PI_CODING_AGENT_DIR = makeTempDir("oppi-durable-sessions-agent-");
});
afterEach(async () => {
  // Release any model call a test left parked so shutdown can finish.
  for (const open of gates.splice(0)) open();
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
});

/** A scripted model call parks on `wait()` until the test opens it, or the call is aborted. */
function gate() {
  let open!: () => void;
  const opened = new Promise<void>((resolve) => {
    open = resolve;
  });
  gates.push(open);
  return {
    open,
    wait: (signal?: AbortSignal) =>
      Promise.race([
        opened,
        new Promise<void>((resolve) =>
          signal?.addEventListener("abort", () => resolve(), { once: true }),
        ),
      ]),
  };
}

function textOf(message: Message | undefined): string {
  if (!message) return "";
  if (typeof message.content === "string") return message.content;
  return message.content.flatMap((part) => (part.type === "text" ? [part.text] : [])).join("");
}

/** The scripted model answers each request by its newest non-system message. */
function model(
  route: (input: {
    last: Message;
    text: string;
    signal?: AbortSignal;
  }) => ReturnType<FauxResponseFactory>,
) {
  const step: FauxResponseFactory = (transcript, options) => {
    const last = transcript.messages.findLast((message) => message.role !== "system")!;
    return route({ last, text: textOf(last), signal: options?.signal });
  };
  return Array.from({ length: 60 }, () => step) as FauxResponseStep[];
}

const toolCall = (name: string, args: Record<string, unknown>) =>
  fauxAssistantMessage([fauxToolCall(name, args)], { stopReason: "toolUse" });
const subagentCall = (action: string, args: Record<string, unknown> = {}) =>
  toolCall("subagent", { action, ...args });
const spawnCall = (args: Record<string, unknown>) => subagentCall("spawn", args);

/** Run git in `cwd` for a test fixture's repo, as the worktree tests do. */
function gitIn(cwd: string, args: string[]): string {
  return execFileSync("git", args, { cwd, encoding: "utf8" }).trim();
}

/** A repository of its own with one commit: the folder of a second workspace. */
function otherRepo(): string {
  const repo = join(makeTempDir("oppi-durable-other-ws-"), "repo");
  mkdirSync(repo, { recursive: true });
  gitIn(repo, ["init", "--initial-branch=main"]);
  gitIn(repo, ["config", "user.email", "oppi-test@example.invalid"]);
  gitIn(repo, ["config", "user.name", "Oppi Test"]);
  writeFileSync(join(repo, "README.md"), "other\n");
  gitIn(repo, ["add", "README.md"]);
  gitIn(repo, ["commit", "-m", "initial"]);
  return repo;
}

async function fixture(
  responses: FauxResponseStep[],
  options?: {
    /** `experimental.serverDurable`, true unless given; "unset" leaves it out of the config. */
    serverDurable?: boolean | "unset";
    /** The server's `profile`; unset unless given. */
    profile?: ServerConfig["profile"];
    tokensPerSecond?: number;
    git?: boolean;
    /**
     * How the server starts, until `signIn()`: with no provider at all (a new install), or with
     * the default model's provider signed out.
     */
    provider?: "none" | "signed-out";
    /** Over the Pi settings every session reads; `undefined` takes a default out. */
    settings?: Record<string, unknown>;
  },
) {
  const dir = makeTempDir("oppi-durable-sessions-test-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider({
    models: [{ id: "faux-1" }, { id: "faux-2" }],
    ...(options?.tokensPerSecond ? { tokensPerSecond: options.tokensPerSecond } : {}),
  });
  faux.setResponses(responses);
  // The faux provider answers without a key; the signed-out one needs the key `signIn()` saves.
  if (options?.provider === "signed-out")
    models.registerNativeProvider({
      ...faux.provider,
      auth: {
        apiKey: {
          name: "Faux",
          resolve: async ({ credential }) => (credential?.key ? { auth: {} } : undefined),
        },
      },
    });
  else if (!options?.provider) models.registerNativeProvider(faux.provider);
  const signIn = async () => {
    if (options?.provider === "none") models.registerNativeProvider(faux.provider);
    await models.setRuntimeApiKey("faux", "test-only-faux-credential");
    await models.refresh({ allowNetwork: false });
  };
  if (options?.provider) await models.refresh({ allowNetwork: false });
  else await signIn();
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
  // A git workspace: its own checkout inside the data dir, so the worktrees Oppi manages
  // (`<dataDir>/worktrees/...`) stay outside the repo.
  const repo = join(dir, "repo");
  if (options?.git) {
    mkdirSync(repo, { recursive: true });
    gitIn(repo, ["init", "--initial-branch=main"]);
    gitIn(repo, ["config", "user.email", "oppi-test@example.invalid"]);
    gitIn(repo, ["config", "user.name", "Oppi Test"]);
    writeFileSync(join(repo, "README.md"), "main checkout\n");
    gitIn(repo, ["add", "README.md"]);
    gitIn(repo, ["commit", "-m", "initial"]);
  }
  const storage = new Storage(dir);
  // These tests exercise `ask`, background jobs, and `subagent`, which ship off.
  storage.mutateConfig(() => ({
    experimental: {
      ...(options?.serverDurable === "unset"
        ? {}
        : { serverDurable: options?.serverDurable ?? true }),
      durableExtensions: featuresOn(),
    },
    ...(options?.profile ? { profile: options.profile } : {}),
  }));
  const workspace = storage.createWorkspace({
    name: "Durable threads",
    hostMount: options?.git ? repo : dir,
  });
  const session = (name: string) => {
    const created = storage.createSession(name, "faux/faux-1");
    created.serverDurable = { storeId: created.id };
    created.workspaceId = workspace.id;
    storage.saveSession(created);
    return created;
  };
  const parent = session("Parent");
  const manager = new SessionManager(storage);
  managers.push(manager);
  await manager.resumeDurableSessions();
  const openHost = async (sessionId: string): Promise<SessionHost> => {
    const storeId = storage.getSession(sessionId)?.serverDurable?.storeId ?? sessionId;
    for (const candidate of [...managers].reverse()) {
      const runtime = await (candidate as unknown as { durableHarness?: Promise<DurableHarness> })
        .durableHarness;
      const host = runtime?.host(storeId);
      if (host?.isOpen) return host;
    }
    throw new Error(`store ${storeId} is not open`);
  };
  const openStore = async (sessionId: string): Promise<Harness> =>
    (await (await openHost(sessionId)).open()).harness;
  return {
    dir,
    repo,
    storage,
    workspace,
    manager,
    parent,
    session,
    models,
    signIn,
    openHost,
    openStore,
    harness: () => openStore(parent.id),
    /** The parent session's store host. */
    owner: () => openHost(parent.id),
    /** Oppi's thread host bound to the newest runtime. */
    threads: async () => {
      for (const candidate of [...managers].reverse()) {
        const runtime = await (candidate as unknown as { durableHarness?: Promise<DurableHarness> })
          .durableHarness;
        if (runtime?.boundThreads) return runtime.boundThreads;
      }
      throw new Error("thread host is not bound");
    },
  };
}
type Fixture = Awaited<ReturnType<typeof fixture>>;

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
              `Expected event; observed ${messages.map((message) => message.type).join(",")}`,
            ),
          );
        }, 10_000);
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

const conversationOf = (storage: Storage, session: Session | string) =>
  storage.getSession(typeof session === "string" ? session : session.id)!.serverDurable!
    .conversationId as ConversationId;

/**
 * The one test that waits on the pill's rows: it starts ten children, one of them again, and reads
 * the pill, a plugin document the widget writes on its own tick, a pass at a time rather than on an
 * event. That is about a second idle, and several times that while other suites load the host.
 */
const MANY_SESSIONS_TIMEOUT_MS = 30_000;

async function until(check: () => boolean | Promise<boolean>, what: string): Promise<void> {
  for (let tries = 0; tries < 500; tries += 1) {
    if (await check()) return;
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  throw new Error(`Timed out waiting for ${what}`);
}

type ToolResult = {
  toolName: string;
  isError?: boolean;
  details?: Record<string, unknown>;
  text: string;
};
/** The tool results of a conversation, oldest first. */
async function toolResults(harness: Harness, id: ConversationId): Promise<ToolResult[]> {
  const page = await (await harness.conversation(id, context))!.entries(
    {},
    200,
    undefined,
    context,
  );
  return page.items.toReversed().flatMap((entry) => {
    const message = entry.model?.[0];
    if (message?.role !== "toolResult") return [];
    return [
      {
        toolName: message.toolName,
        isError: message.isError,
        details: message.details as Record<string, unknown> | undefined,
        text: textOf(message),
      },
    ];
  });
}
/** The `subagent` call of a conversation's current tool round, from its `pi.live`. */
const subagentSlot = async (harness: Harness, id: ConversationId) =>
  (await harness.snapshot(LiveDoc, id, context))?.tools?.find((slot) => slot.name === "subagent");
const userTexts = async (harness: Harness, id: ConversationId): Promise<string[]> =>
  (await (await harness.conversation(id, context))!.entries({}, 200, undefined, context)).items
    .toReversed()
    .flatMap((entry) => (entry.model?.[0]?.role === "user" ? [textOf(entry.model[0])] : []));
/** The children's reports a parent received, oldest first, as the model reads them. */
const reports = async (harness: Harness, id: ConversationId): Promise<string[]> =>
  (await userTexts(harness, id)).filter((text) => text.includes("finished, no reply needed"));

/** Request ids of a conversation's submissions, oldest first, read from the Harness database. */
function requestIds(
  storage: Storage,
  dir: string,
  session: Session | string,
  prefix: string,
): string[] {
  const row = storage.getSession(typeof session === "string" ? session : session.id)!;
  const storeId = row.serverDurable?.storeId;
  const id = row.serverDurable?.conversationId as ConversationId | undefined;
  if (!storeId || id === undefined) return [];
  // Not readOnly: once the store has closed, its WAL-mode file has no -shm, and the macOS
  // system SQLite that Bun's node:sqlite uses cannot open it read-only (Node's bundled one can).
  const db = new DatabaseSync(durableStoreSqlitePath(dir, storeId));
  try {
    return (
      db
        .prepare(
          "SELECT request_id FROM submissions WHERE conversation_id = ? AND request_id LIKE ? ORDER BY id",
        )
        .all(id, `${prefix}%`) as Array<{ request_id: string }>
    ).map((row) => row.request_id);
  } finally {
    db.close();
  }
}

describe("durable-native threads", () => {
  it("runs a foreground child as a bound Session: parent busy until it is idle", async () => {
    const childGate = gate();
    let childStarted!: () => void;
    const started = new Promise<void>((resolve) => (childStarted = resolve));
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK scout", name: "Scout", wait: true });
        childStarted();
        await childGate.wait(signal);
        return fauxAssistantMessage("CHILD_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const parentEnd = observe(f.manager, f.parent.id).next(
      (message) => message.type === "agent_end",
    );
    await f.manager.sendPrompt(f.parent.id, "Delegate the scouting");
    await started;
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);

    // The child is a Session bound to its own conversation, owned by the parent's tool call.
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    expect(child.name).toBe("Scout");
    expect(child.workspaceId).toBe(f.workspace.id);
    expect(child.launch?.parentSessionId).toBe(f.parent.id);
    expect(f.manager.isActive(child.id)).toBe(true);
    const childConversation = conversationOf(f.storage, child);
    const record = await harness.commit((tx) => tx.conversation(childConversation), context);
    expect(record?.owner?.conversationId).toBe(parentConversation);

    // Busy until the child is idle.
    expect((await harness.snapshot(LiveDoc, parentConversation, context))?.run).toBeDefined();
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();

    childGate.open();
    await parentEnd;
    const [result] = await toolResults(harness, parentConversation);
    expect(result).toMatchObject({
      toolName: "subagent",
      text: "CHILD_ANSWER",
      details: { name: "Scout", conversationId: childConversation, sessionId: child.id },
    });
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeUndefined();
  });

  it("aborts a foreground child with its parent's Stop", async () => {
    const childGate = gate();
    let childStarted!: () => void;
    const started = new Promise<void>((resolve) => (childStarted = resolve));
    const f = await fixture(
      model(async ({ text, signal }) => {
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK park", name: "Parked", wait: true });
        childStarted();
        await childGate.wait(signal);
        return fauxAssistantMessage("NEVER_ANSWERED");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate and wait");
    await started;
    const harness = await f.harness();
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();

    await f.manager.sendAbort(f.parent.id);

    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeUndefined();
    expect(
      (await harness.snapshot(LiveDoc, conversationOf(f.storage, f.parent), context))?.run,
    ).toBeUndefined();
    // The child Session stays: its lane keeps its history.
    expect(f.storage.getSession(child.id)).toBeDefined();
  });

  it("returns a background spawn at once and delivers the child's report as one follow-up", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK later", name: "Later" });
        await childGate.wait(signal);
        return fauxAssistantMessage("BACKGROUND_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const parentEvents = observe(f.manager, f.parent.id);
    const parentEnd = parentEvents.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    await parentEnd;
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);

    // The parent is idle while the child still works; the child is owned through the anchor.
    await until(
      async () => (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
      "parent idle",
    );
    // The reporter attaches the child, then delivers the task, which parks on the gate.
    await until(
      async () => (await harness.snapshot(LiveDoc, childConversation, context))?.run !== undefined,
      "the child working",
    );
    expect((await harness.snapshot(LiveDoc, parentConversation, context))?.run).toBeUndefined();
    const [spawned] = await toolResults(harness, parentConversation);
    expect(spawned?.details).toMatchObject({ background: true, sessionId: child.id });
    const record = await harness.commit((tx) => tx.conversation(childConversation), context);
    expect(record?.owner?.conversationId).toBe(parentConversation);
    const anchor = await harness.getTask(record!.owner!.taskId, context);
    expect(anchor?.background).toBe(true);

    childGate.open();
    await until(
      async () =>
        (await userTexts(harness, parentConversation)).some((text) =>
          text.includes("BACKGROUND_ANSWER"),
        ),
      "the report",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const reports = (await userTexts(harness, parentConversation)).filter((text) =>
      text.includes("finished, no reply needed"),
    );
    expect(reports).toEqual([
      `[session Later (${child.id}) finished, no reply needed] BACKGROUND_ANSWER`,
    ]);

    // The model reads the header; the transcript shows the child's answer, attributed to it.
    const report = { kind: "session", sessionId: child.id, name: "Later", intent: "report" };
    const parentTrace = await readDurableTrace(harness, parentConversation, "full");
    expect(parentTrace.filter((event) => event.origin)).toEqual([
      expect.objectContaining({ type: "user", text: "BACKGROUND_ANSWER", origin: report }),
    ]);
    expect(
      parentEvents.messages.filter(
        (message) => message.type === "message_end" && message.role === "user",
      ),
    ).toEqual([
      expect.not.objectContaining({ origin: expect.anything() }),
      expect.objectContaining({ content: "BACKGROUND_ANSWER", origin: report }),
    ]);
    // The child's task is the parent's message.
    const childTrace = await readDurableTrace(harness, childConversation, "full");
    expect(childTrace.find((event) => event.type === "user")).toMatchObject({
      text: "CHILD_TASK later",
      origin: { kind: "session", sessionId: f.parent.id, intent: "task" },
    });
  });

  it("keeps a background child running through its busy parent's Stop", async () => {
    const childGate = gate();
    const parentGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") {
          await parentGate.wait(signal);
          return fauxAssistantMessage("STARTED");
        }
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK later", name: "Later" });
        await childGate.wait(signal);
        return fauxAssistantMessage("SURVIVOR_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "spawn result",
    );
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    // The parent is mid-turn (parked on its next model call) and the child is working.
    expect((await harness.snapshot(LiveDoc, parentConversation, context))?.run).toBeDefined();

    await f.manager.sendAbort(f.parent.id);

    expect((await harness.snapshot(LiveDoc, parentConversation, context))?.run).toBeUndefined();
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();
    childGate.open();
    await until(
      async () =>
        (await userTexts(harness, parentConversation)).some((text) =>
          text.includes("SURVIVOR_ANSWER"),
        ),
      "the report after Stop",
    );
  });

  it("shows children in a pill that links to each child and follows its runs, also after the watcher retires", async () => {
    const childGate = gate();
    const againGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK pill", name: "Scout" });
        await (text.includes("CHILD_TASK pill") ? childGate : againGate).wait(signal);
        return fauxAssistantMessage("PILL_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(() => f.storage.listSessions().length === 2, "the child session");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const rows = async () => pillRowsOf(harness, parentConversation);
    const row = async () => (await rows())[0];

    // A row's state, model and link are one write: take one snapshot per poll and wait on every
    // field the assertions read, not on a state that landed first.
    await until(async () => {
      const drawn = (await rows())[0];
      return drawn?.state === "running" && rowDetail(drawn) === "faux-1" && pillShown(await rows());
    }, "a working row with the child's model");
    expect(await row()).toMatchObject({
      id: child.id,
      title: "Scout",
      link: `oppi://session/${child.id}`,
    });
    expect(rowDetail((await row())!)).toBe("faux-1");
    expect((await row())?.since).toEqual(expect.any(Number));
    // The chat's subagents view reads those rows: its pill counts the working child.
    const target = chatTarget(f);
    const drawn = await subagentsView.load(
      { page: "list", target, summary: true },
      undefined,
      context,
    );
    expect(drawn && subagentsView.page(drawn, { page: "list", target })?.summary?.status).toEqual({
      text: "1 working",
      tone: "accent",
    });

    // Done, and nothing else is live: the pill goes away.
    childGate.open();
    await until(async () => !pillShown(await rows()), "the pill gone once nothing is live");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    // An idle store retires the watcher as a ticker (here: aborted directly); attaching the
    // parent again brings it back.
    const widgetTask = async () =>
      (await harness.snapshot(Subagents, parentConversation, context))?.widget;
    const retired = await widgetTask();
    await harness.abortTask(retired!, context);
    await f.manager.stopSession(f.parent.id);
    await f.manager.startSession(f.parent.id, f.workspace);
    // A watcher, not merely none: an aborted task reads as no watcher for a moment before the
    // attach replaces it.
    await until(async () => {
      const current = await widgetTask();
      return current !== undefined && current !== retired;
    }, "a new watcher");
    // The child stopped once it answered; the phone opens it from its row and messages it. The
    // row's Done follows the child's run, and its stop is a later event: a resume that overtakes
    // the stop races the auto-stop that is still deciding, so wait for the stop itself.
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child to stop");
    await f.manager.startSession(child.id, f.workspace);
    await f.manager.sendPrompt(child.id, "Once more");
    await until(
      async () => (await row())?.state === "running",
      "the new watcher follows the child",
    );
    againGate.open();
    await until(async () => !pillShown(await rows()), "done again");
  });

  it(
    "counts every child in the pill, keeps an old working child in its rows, lists the finished ones under Recent and Earlier, and moves one that starts again to Working",
    async () => {
      const slowGate = gate();
      const againGate = gate();
      const names = Array.from({ length: 10 }, (_, index) => `C${index}`);
      const f = await fixture(
        model(async ({ last, text, signal }) => {
          if (text.includes("[session")) return fauxAssistantMessage("NOTED");
          if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
          if (text.includes("Delegate many"))
            return fauxAssistantMessage(
              names.map((name) =>
                fauxToolCall("subagent", { action: "spawn", name, task: `CHILD_TASK ${name}` }),
              ),
              { stopReason: "toolUse" },
            );
          if (text.includes("CHILD_TASK C0")) await slowGate.wait(signal);
          if (text.includes("AGAIN please")) await againGate.wait(signal);
          return fauxAssistantMessage("CHILD_OK");
        }),
      );
      await f.manager.startSession(f.parent.id, f.workspace);
      await f.manager.sendPrompt(f.parent.id, "Delegate many");
      const harness = await f.harness();
      const parentConversation = conversationOf(f.storage, f.parent);
      const rows = async () => pillRowsOf(harness, parentConversation);
      const byName = (name: string) =>
        f.storage.listSessions().find((session) => session.name === name)!;
      const finished = async () => (await rows()).filter((row) => row.state === "success").length;

      // The oldest child is still working; nine others finished, newest first under Recent. Every
      // child has a row, so none links the thread.
      await until(
        async () => widgetChrome(await rows()).subtitle === "1 working" && (await finished()) === 9,
        "nine children done",
      );
      expect(drawnHeadings(await rows())).toEqual(["Working", "Recent"]);
      const shown = drawnRows(await rows());
      expect(shown).toHaveLength(10);
      expect(shown[0]).toBe(byName("C0").id);
      expect(JSON.stringify(drawnPage(await rows()))).not.toContain("oppi://thread");
      // A finished row discloses its answer.
      expect(JSON.stringify(drawnPage(await rows()))).toContain("CHILD_OK");

      // An older finished child starts again: it moves to Working, and the count stays whole.
      const recent = shown.slice(1, 4);
      const hidden = names.slice(1).find((name) => !recent.includes(byName(name).id))!;
      const again = byName(hidden);
      // Its row's Done follows its run and its auto-stop comes later, as in the test above: a
      // resume that overtakes the stop finds it still busy, so wait for the stop itself.
      await until(() => f.storage.getSession(again.id)?.status === "stopped", "the child to stop");
      await f.manager.startSession(again.id, f.workspace);
      await f.manager.sendPrompt(again.id, "AGAIN please");
      // Two working, that one among them: a child that ends late can count as working a moment,
      // so wait for the exact first two rows, not just the count: the finish of a late child can
      // otherwise slip between the wait and what it promises and sort before the restarted child
      // (its interrupted run ended earlier than the new one began).
      await until(async () => {
        const now = await rows();
        return (
          widgetChrome(now).subtitle === "2 working" &&
          drawnRows(now).slice(0, 2).join() === [byName("C0").id, again.id].join()
        );
      }, "two working");
      slowGate.open();
      againGate.open();
      await until(async () => !pillShown(await rows()), "all done: the pill goes away");
    },
    MANY_SESSIONS_TIMEOUT_MS,
  );

  it("restarts its watch invocation without scanning the children's answers again", async () => {
    const names = Array.from({ length: 6 }, (_, index) => `D${index}`);
    const againGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate many"))
          return fauxAssistantMessage(
            names.map((name) =>
              fauxToolCall("subagent", { action: "spawn", name, task: `CHILD_TASK ${name}` }),
            ),
            { stopReason: "toolUse" },
          );
        if (text.includes("Once more")) await againGate.wait(signal);
        return fauxAssistantMessage("CHILD_OK");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate many");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const rows = async () => pillRowsOf(harness, parentConversation);
    const byName = (name: string) =>
      f.storage.listSessions().find((session) => session.name === name)!;
    const watcher = async () => {
      const id = (await harness.snapshot(Subagents, parentConversation, context))?.widget;
      return (await harness.inspect(context)).tasks.find(({ record }) => record.id === id)?.record;
    };
    const carried = async () =>
      Object.values(
        (
          (await watcher())?.state as {
            checkpoint?: { children?: Record<string, { busy: boolean }> };
          }
        )?.checkpoint?.children ?? {},
      );
    await until(
      async () => (await carried()).filter((child) => !child.busy).length === 6,
      "six children done",
    );
    await until(async () => !pillShown(await rows()), "all done: the pill goes away");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const first = (await watcher())?.id;

    const again = byName("D0");
    const answerScans = vi.spyOn(SqliteStorage.prototype, "scanEntries");
    const others = new Set(names.slice(1).map((name) => conversationOf(f.storage, byName(name))));
    // The invocation has run its length: the next pass (the child's run starting) ends it.
    const now = Date.now.bind(Date);
    vi.spyOn(Date, "now").mockImplementation(() => now() + WATCH_INVOCATION_MS);
    await f.manager.startSession(again.id, f.workspace);
    await f.manager.sendPrompt(again.id, "Once more");
    const row = async () => (await rows()).find((r) => r.id === again.id);
    await until(async () => (await row())?.state === "running", "the child working");
    againGate.open();
    await until(async () => !pillShown(await rows()), "the child done again");
    await until(async () => (await watcher())?.id === first, "the same watcher");

    // The new invocation read none of the other children's answers.
    const scanned = answerScans.mock.calls.filter(
      ([query, limit]) => limit === 50 && others.has(query.conversationId as ConversationId),
    );
    expect(scanned).toHaveLength(0);
    // What the watcher derived is in its checkpoint, to start the next invocation from.
    const checkpoint = (await watcher())?.state as {
      checkpoint?: { children?: Record<string, { busy: boolean; answer?: { provider: string } }> };
    };
    expect(Object.keys(checkpoint.checkpoint?.children ?? {})).toHaveLength(6);
    expect(
      Object.values(checkpoint.checkpoint?.children ?? {}).map((c) => c.answer?.provider),
    ).toEqual(Array(6).fill("faux"));
  });

  it("keeps a busy child's start time when its watch invocation restarts mid-run", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK busy", name: "Busy" });
        if (last.role === "toolResult" && last.toolName === "subagent")
          return fauxAssistantMessage("STARTED");
        // The child: one tool call, so its transcript grows past what the watcher read, then a
        // long answer.
        if (last.role === "toolResult") {
          await childGate.wait(signal);
          return fauxAssistantMessage("BUSY_DONE");
        }
        return toolCall("bash", { command: "echo working" });
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const row = async () => (await pillRowsOf(harness, parentConversation))[0];
    await until(async () => (await row())?.state === "running", "a working row");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    // The child's bash call and its result are in its transcript: newer than the watcher's read.
    await until(
      async () =>
        (
          await harness.commit(
            (tx) => tx.scanEntries({ conversationId: childConversation }, 20),
            context,
          )
        ).items.some((entry) => entry.model?.[0]?.role === "toolResult"),
      "the child's tool result",
    );
    const since = (await row())?.since;
    expect(since).toEqual(expect.any(Number));

    // The invocation has run its length: the next pass ends it, and the next invocation starts
    // from the checkpoint while the child still works.
    const now = Date.now.bind(Date);
    vi.spyOn(Date, "now").mockImplementation(() => now() + WATCH_INVOCATION_MS);
    const nudge = (key: string) =>
      harness.commit(async (tx) => {
        (await tx.doc(Subagents, parentConversation)).calls[key] = "Busy";
      }, context);
    await nudge("noise-end");
    await new Promise((resolve) => setTimeout(resolve, 1_000));
    await nudge("noise-next");
    await new Promise((resolve) => setTimeout(resolve, 1_000));
    expect(await row()).toMatchObject({ state: "running", since });
    childGate.open();
    await until(async () => !pillShown(await pillRowsOf(harness, parentConversation)), "done");
  });

  it("reads a carried child's answer again when it ran and ended between two invocations", async () => {
    const names = ["F0", "F1", "F2"];
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate many"))
          return fauxAssistantMessage(
            names.map((name) =>
              fauxToolCall("subagent", { action: "spawn", name, task: `CHILD_TASK ${name}` }),
            ),
            { stopReason: "toolUse" },
          );
        return fauxAssistantMessage("CHILD_OK");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate many");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const watcherOf = async (open: Harness = harness) =>
      (await open.snapshot(Subagents, parentConversation, context))?.widget;
    // The checkpoint holds each child's answer and where it was read.
    type Carried = { busy: boolean; answer?: { line?: string } };
    const carriedOf = async (open: Harness, widget: number) =>
      (
        (await open.inspect(context)).tasks.find(({ record }) => record.id === widget)?.record
          .state as { checkpoint?: { children?: Record<string, Carried> } }
      ).checkpoint?.children ?? {};
    await until(async () => {
      const widget = await watcherOf();
      if (widget === undefined) return false;
      const children = Object.values(await carriedOf(harness, widget));
      return children.length === 3 && children.every((child) => !child.busy && child.answer);
    }, "the carried children, all done");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const child = f.storage.listSessions().find((session) => session.name === "F0")!;
    const childConversation = conversationOf(f.storage, child);
    const widget = (await watcherOf())!;

    // A restart whose checkpoint is older than the child: it ran and ended in between (here the
    // checkpoint says the answer said something else, and was read before the child's entries).
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.parent.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const storeId = f.storage.getSession(f.parent.id)!.serverDurable!.storeId!;
    const db = new DatabaseSync(durableStoreSqlitePath(f.dir, storeId));
    try {
      db.prepare("UPDATE tasks SET record = json_set(record, ?, 1, ?, 'STALE') WHERE id = ?").run(
        `$.state.checkpoint.children.${childConversation}.head`,
        `$.state.checkpoint.children.${childConversation}.answer.line`,
        widget,
      );
    } finally {
      db.close();
    }
    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    await restarted.resumeDurableSessions();

    const reopened = await f.harness();
    const carriedLine = async () =>
      (await carriedOf(reopened, widget))[String(childConversation)]?.answer?.line;
    // The watcher's first pass after the restart reads the child again, as its newest entry is
    // not the one the checkpoint read at, and writes what it read to the checkpoint.
    await until(async () => (await carriedLine()) !== "STALE", "the first pass after the restart");
    expect(await carriedLine()).toBe("CHILD_OK");
    // The same watcher went on from its checkpoint.
    expect(await watcherOf(reopened)).toBe(widget);
  });

  it("does not look again at every pass for the documents of an idle child that has none", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK real", name: "Real" });
        return fauxAssistantMessage("CHILD_OK");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(
      async () =>
        (await harness.snapshot(Subagents, parentConversation, context))?.children.Real
          ?.sessionId !== undefined,
      "the child",
    );
    // A child with a Session but no run yet and nothing starting it: it has no `pi.live`.
    const ghost = await harness.commit(async (tx) => {
      const created = await tx.createConversation({ ownership: { kind: "ownerless" } });
      (await tx.doc(Subagents, parentConversation)).children.Ghost = {
        conversationId: created.id,
        sessionId: "ghost-session",
        background: true,
      };
      return created.id;
    }, context);
    const lookups = vi.spyOn(SqliteStorage.prototype, "findDocument");
    const dialogLookups = () =>
      lookups.mock.calls.filter(([address]) => {
        const where = address as { kind?: string; scope?: { conversationId?: number } };
        return where.kind === "oppi.extension-ui" && where.scope?.conversationId === ghost;
      }).length;
    // The watcher has looked for the ghost's documents once.
    await until(() => dialogLookups() >= 1, "both children");
    // Passes the pill makes for other reasons.
    for (let index = 0; index < 6; index += 1) {
      await harness.commit(async (tx) => {
        (await tx.doc(Subagents, parentConversation)).calls[`noise-${index}`] = "Real";
      }, context);
      await new Promise((resolve) => setTimeout(resolve, 40));
    }
    expect(dialogLookups()).toBeLessThanOrEqual(2);
  });

  it("lets its tickers release an uninstalled extension once their invocations ran their length, and keeps following the child", async () => {
    const childGate = gate();
    const againGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK phase", name: "Long" });
        await (text.includes("CHILD_TASK phase") ? childGate : againGate).wait(signal);
        return fauxAssistantMessage("PHASE_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    // Installed before the pill watcher and the child's working-words ticker are reserved, so the
    // snapshots they run with hold it, as they hold the MCP extension of every session alive then.
    const host = await f.owner();
    const probe = ((): WeakRef<object> => {
      const extension = { name: "test.retained-extension" };
      host.runtime.installExtension(extension);
      return new WeakRef(extension);
    })();
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const rows = async () => pillRowsOf(harness, parentConversation);
    const row = async () => (await rows())[0];
    const watcher = async () => {
      const id = (await harness.snapshot(Subagents, parentConversation, context))?.widget;
      return (await harness.inspect(context)).tasks.find(({ record }) => record.id === id)?.record;
    };
    await until(async () => (await row())?.state === "running", "a working row");
    const first = await watcher();
    host.runtime.uninstallExtension({ name: "test.retained-extension" });

    // The invocations have run their length: their next passes (the child's answer, the parent's
    // report turn) end them.
    const now = Date.now.bind(Date);
    vi.spyOn(Date, "now").mockImplementation(() => now() + WATCH_INVOCATION_MS);
    childGate.open();

    // Done, and nothing else is live: the pill goes away.
    await until(async () => !pillShown(await rows()), "the answer's end");
    await until(
      async () =>
        (await userTexts(harness, parentConversation)).some((t) => t.includes("[session")),
      "the report",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    expect(await collected(probe)).toBe(true);

    // The same watcher goes on in its next invocation: one task, not a replacement.
    await until(
      async () => (await watcher())?.state.status === "running",
      "the watcher running again",
    );
    expect((await watcher())?.id).toBe(first?.id);
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await f.manager.startSession(child.id, f.workspace);
    await f.manager.sendPrompt(child.id, "Once more");
    await until(async () => (await row())?.state === "running", "the next run's row");
    againGate.open();
    await until(async () => !pillShown(await rows()), "done again");
  });

  it("writes what a working child does only while its page is on screen, at most every two seconds", async () => {
    let gatePath = "";
    // About ten seconds at 40 tokens a second: several activity intervals.
    const answer = Array.from({ length: 100 }, (_, index) => `progress line ${index + 1}`).join(
      "\n",
    );
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult" && last.toolName === "bash")
          return fauxAssistantMessage(answer);
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK activity", name: "Busy" });
        return toolCall("bash", {
          command: `for i in $(seq 1 400); do [ -f '${gatePath}' ] && break; echo waiting $i; sleep 0.05; done`,
        });
      }),
      { tokensPerSecond: 40 },
    );
    gatePath = join(f.dir, "activity-gate");
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(() => f.storage.listSessions().length === 2, "the child session");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    const rows = async () => pillRowsOf(harness, parentConversation);
    const row = async () => (await rows())[0];
    await until(async () => (await row())?.state === "running", "a working row");
    // The page on screen, as the app's watch opens it: the view the plugin host serves, which
    // shares its module with the watcher (the test's own import is another copy).
    const target = chatTarget(f);
    const served = (await f.manager.pluginViews())!
      .views()
      .find(({ view }) => view.id === subagentsView.id)!.view;
    const open = () => served.watch!({ page: "list", target }, () => undefined, context);
    let close = open();

    // A running tool: its name, the row's second line. Its output streams without a write, as
    // the activity holds.
    const activity = async () => (await row())?.activity;
    await until(async () => (await activity()) === "Running bash", "the running tool");

    // Off screen, with only the pill watching, the answer streams and the row keeps what it said:
    // nothing reads the line.
    close();
    const pill = served.watch!({ page: "list", target, summary: true }, () => undefined, context);
    writeFileSync(gatePath, "");
    await new Promise((resolve) => setTimeout(resolve, ACTIVITY_INTERVAL_MS + 1_500));
    expect((await row())?.state).toBe("running");
    expect(await activity()).toBe("Running bash");

    // On screen again: the current line at once, then in writes at least the interval apart.
    const widgetWrites: number[] = [];
    let liveChanges = 0;
    let lastWidget: string | undefined;
    // Streamed progress is a deferred commit, stored (and published) later: count it as
    // memory adopts it.
    const live = await harness.observeDoc(
      LiveDoc,
      childConversation,
      { advance: () => (liveChanges += 1), end: () => {} },
      context,
    );
    const commits = harness.observeCommits({
      advance: (publication) => {
        for (const change of publication.changes) {
          if (change.type !== "document" || change.record.key !== undefined) continue;
          if (
            change.conversationId !== parentConversation ||
            change.record.kind !== SubagentPill.definition.kind
          )
            continue;
          const drawn = JSON.stringify(
            change.kind === "change" ? (change.value as { rows?: unknown }).rows : undefined,
          );
          if (drawn !== lastWidget) widgetWrites.push(Date.now());
          lastWidget = drawn;
        }
      },
      end: () => {},
    });
    const unsubscribe = (): void => {
      live?.detach();
      commits.detach();
    };
    const openedAt = Date.now();
    close = open();
    // A write takes the partial as it is, so the line can be cut mid-word ("progress li").
    const lines = answer.split("\n");
    await until(async () => {
      const shown = await activity();
      return !!shown && shown !== "Running bash" && lines.some((line) => line.startsWith(shown));
    }, "a line of the streaming answer");
    // Done, and nothing else is live: the pill goes away.
    await until(async () => !pillShown(await rows()), "the run's end");
    close();
    pill();
    unsubscribe();
    // The answer streamed through many `pi.live` commits, and the row followed in a few writes.
    // A write pass begins at least 2 s after the previous one began (the interval the title
    // names), so however long the stream itself took, that many writes must fit in the time from
    // opening the page to the last write: `floor(elapsed / 2 s) + 1`, with slack for timer
    // jitter. Load can only delay a pass, never add one, so the bound loosens under load instead
    // of failing. The literal, not the plugin's constant: a test reading the same constant would
    // widen its own bound with a shorter throttle and could not see one.
    expect(liveChanges).toBeGreaterThan(10);
    expect(widgetWrites.length).toBeGreaterThanOrEqual(3);
    expect(widgetWrites.length).toBeLessThanOrEqual(
      Math.floor((widgetWrites.at(-1)! - openedAt) / 2_000) + 3,
    );
  }, 30_000);

  it("shows a child stopped before its first answer as done, not working", async () => {
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK quiet", name: "Quiet" });
        await gate().wait(signal);
        return fauxAssistantMessage("NEVER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(() => f.storage.listSessions().length === 2, "the child session");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const rows = async () => pillRowsOf(harness, parentConversation);
    const state = async () => (await rows())[0]?.state;
    await until(async () => (await state()) === "running", "a working row");

    // Stopped: finished, not working and not failed, so nothing is live and the pill goes away.
    await f.manager.sendAbort(child.id);
    await until(async () => !pillShown(await rows()), "the pill gone");
  });

  it("dismisses a failed child through the view's own action, keeps it dismissed as the child runs, and needs you again when it fails again", async () => {
    const busyGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate many"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent", {
                action: "spawn",
                name: "Failing",
                task: "CHILD_TASK failing",
              }),
              fauxToolCall("subagent", { action: "spawn", name: "Busy", task: "CHILD_TASK busy" }),
            ],
            { stopReason: "toolUse" },
          );
        // The second child keeps working, so the pill stays while the first is dismissed.
        if (text.includes("CHILD_TASK busy")) {
          await busyGate.wait(signal);
          return fauxAssistantMessage("BUSY_DONE");
        }
        // The failing child: its first run fails, "Carry on" answers, "Fail again" fails again.
        if (text.includes("Carry on")) return fauxAssistantMessage("CARRIED_ON");
        return fauxAssistantMessage("", {
          stopReason: "error",
          errorMessage: "Bad request: the provider refused the tool schema",
        });
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate many");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const rows = async () => pillRowsOf(harness, parentConversation);
    const byName = (name: string) =>
      f.storage.listSessions().find((session) => session.name === name)!;
    const failing = async () => (await rows()).find((row) => row.id === byName("Failing").id);
    await until(async () => (await failing())?.state === "error", "a failed row");
    const child = byName("Failing");
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child to stop");

    // The owner taps Dismiss: the view's own action, on the state the page was drawn from, with
    // the chat's real target — the path a tap takes.
    const target = chatTarget(f);
    const state: SubagentsState = (await loadSubagents(target.conversation, context))!;
    const ended = (await failing())?.finishedAt;
    expect(ended).toEqual(expect.any(Number));
    await subagentsView.actions![DISMISS]!.run(
      { row: child.id, values: { child: child.id, ended: String(ended) } },
      { at: { page: "list", target }, state },
      context,
    );

    // Saved at the failure's own end, not at the tap's clock, and the row keeps its error.
    const stored = (await harness.snapshot(SubagentDismissals, parentConversation, context))
      ?.dismissed;
    expect(stored?.[child.id]).toBe(ended);
    // The view's own read of both documents: the dismissal applied to the watcher's rows.
    const shown = async () => loadSubagents(target.conversation, context);
    const shownRow = async () => (await shown())?.rows.find((row) => row.id === child.id);
    expect(await shownRow()).toMatchObject({
      state: "success",
      dismissed: true,
      activity: "Bad request: the provider refused the tool schema",
    });
    expect((await shownRow())?.since).toBeUndefined();
    expect(drawnHeadings((await shown())?.rows ?? [])).not.toContain("Needs You");

    // The child runs again and answers: the watcher's updates never make it need you.
    await f.manager.startSession(child.id, f.workspace);
    await f.manager.sendPrompt(child.id, "Carry on");
    await until(async () => (await failing())?.state === "success", "the child's answer");
    await until(async () => (await shownRow())?.state === "success", "the drawn answer row");
    expect((await shownRow())?.dismissed).toBeUndefined();
    expect(drawnHeadings((await shown())?.rows ?? [])).not.toContain("Needs You");

    // A run that ends after the dismissal fails: Needs You again, with Dismiss back. The child
    // auto-stopped when it answered, so it is started again for the second task.
    await f.manager.startSession(child.id, f.workspace);
    await f.manager.sendPrompt(child.id, "Fail again");
    await until(async () => (await shownRow())?.state === "error", "the failure again");
    const again = (await shown())?.rows ?? [];
    expect(drawnHeadings(again)).toContain("Needs You");
    expect(drawnPage(again).sections[0]?.rows[0]).toMatchObject({
      id: child.id,
      actions: [{ id: DISMISS }],
    });
    expect(drawnPage(again).sections[0]?.rows[0]?.action).toBeUndefined();
    busyGate.open();
  }, 30_000);

  it("keeps a failed child under Needs You with its error until the owner stops it", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK failing", name: "Failing" });
        return fauxAssistantMessage("", {
          stopReason: "error",
          errorMessage: "Bad request: the provider refused the tool schema",
        });
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const rows = async () => pillRowsOf(harness, parentConversation);
    await until(async () => (await rows())[0]?.state === "error", "a failed row");
    expect(widgetChrome(await rows()).subtitle).toBe("1 failed");
    expect(drawnHeadings(await rows())).toEqual(["Needs You"]);
    expect((await rows())[0]).toMatchObject({
      activity: "Bad request: the provider refused the tool schema",
      since: expect.any(Number),
    });
    // The child settles and stops by itself; that does not dismiss the failure.
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child to stop");
    expect((await rows())[0]?.state).toBe("error");

    // The owner's Stop does: nothing is live, so the pill goes away.
    await f.manager.recordOwnerStop(child.id);
    await until(async () => !pillShown(await rows()), "the failure dismissed");
  });

  it("keeps a child whose Session was deleted in a reattached pill, in list, and in wait", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn gone"))
          return spawnCall({ task: "CHILD_TASK gone", name: "Gone" });
        if (text.includes("Spawn kept"))
          return spawnCall({ task: "CHILD_TASK kept", name: "Kept" });
        if (text.includes("List them")) return subagentCall("list");
        if (text.includes("Wait for Gone")) return subagentCall("wait", { names: ["Gone"] });
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const ask = async (prompt: string, results: number) => {
      await f.manager.sendPrompt(f.parent.id, prompt);
      await until(
        async () => (await toolResults(harness, parentConversation)).length === results,
        prompt,
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
      return (await toolResults(harness, parentConversation))[results - 1]!;
    };
    // Every child the watcher follows is in its checkpoint, by conversation.
    const followed = async () => {
      const id = (await harness.snapshot(Subagents, parentConversation, context))?.widget;
      const record = (await harness.inspect(context)).tasks.find((task) => task.record.id === id);
      return Object.keys(
        (record?.record.state as { checkpoint?: { children?: Record<string, unknown> } })
          ?.checkpoint?.children ?? {},
      ).sort();
    };
    await ask("Spawn gone", 1);
    await until(async () => (await reports(harness, parentConversation)).length === 1, "report");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const gone = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await until(() => f.storage.getSession(gone.id)?.status === "stopped", "the child stopping");
    f.storage.deleteSession(gone.id);

    // A new watcher sees the child for the first time, with no Session behind it.
    const widgetTask = async () =>
      (await harness.snapshot(Subagents, parentConversation, context))?.widget;
    const retired = await widgetTask();
    await harness.abortTask(retired!, context);
    await f.manager.stopSession(f.parent.id);
    await f.manager.startSession(f.parent.id, f.workspace);
    // A watcher, not merely none: an aborted task reads as no watcher for a moment.
    await until(async () => {
      const current = await widgetTask();
      return current !== undefined && current !== retired;
    }, "a new watcher");
    await ask("Spawn kept", 2);
    // Gone's Session is deleted: its conversation id comes from the children list.
    const children = (await harness.snapshot(Subagents, parentConversation, context))!.children;
    const expected = [children.Kept!.conversationId, children.Gone!.conversationId]
      .map(String)
      .sort();
    await until(
      async () => JSON.stringify(await followed()) === JSON.stringify(expected),
      "both children followed",
    );

    const list = await ask("List them", 3);
    expect(list.isError).toBeFalsy();
    expect(list.text).toContain("Gone | idle |");
    expect(list.text).toContain(`session: ${gone.id}`);
    // wait reports the missing Session in Gone's own line instead of failing the call.
    const waited = await ask("Wait for Gone", 4);
    expect(waited.text).toMatch(new RegExp(`^Gone: Session ${gone.id}`));
  });

  it("resumes a running child after a restart because its Session keeps it in resumeIds", async () => {
    let childCalls = 0;
    const firstCall = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK long", name: "Long" });
        childCalls += 1;
        if (childCalls === 1) {
          // Interrupted by the shutdown: the answer must come from the resumed run.
          await firstCall.wait(signal);
          throw new Error("interrupted by shutdown");
        }
        return fauxAssistantMessage("RESUMED_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    await until(() => childCalls === 1, "the child's first model call");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const parentConversation = conversationOf(f.storage, f.parent);
    const childConversation = conversationOf(f.storage, child);
    await until(
      async () => (await toolResults(await f.harness(), parentConversation)).length === 1,
      "spawn result",
    );

    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.parent.id)!,
      f.manager.getActiveSession(child.id)!,
    ]);
    expect(f.storage.listRestartResume().map((entry) => entry.sessionId)).toContain(child.id);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);

    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    expect(restarted.isActive(child.id)).toBe(true);
    const harness = await f.harness();
    await until(
      async () =>
        (await userTexts(harness, parentConversation)).some((text) =>
          text.includes("RESUMED_ANSWER"),
        ),
      "the resumed child's report",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    // Delivered once on each side despite the rerun.
    expect(childCalls).toBe(2);
    expect(
      (await userTexts(harness, childConversation)).filter((text) => text === "CHILD_TASK long"),
    ).toHaveLength(1);
    expect(requestIds(f.storage, f.dir, child.id, "oppi-spawn:")).toHaveLength(1);
    expect(requestIds(f.storage, f.dir, f.parent.id, "oppi-report:")).toHaveLength(1);
    expect(
      (await userTexts(harness, parentConversation)).filter((text) =>
        text.includes("finished, no reply needed"),
      ),
    ).toHaveLength(1);
  });

  it("stops a child's current work by name; the child stays usable, and wait returns its answer", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ task: "CHILD_TASK work", name: "Worker" });
        if (text.includes("Stop nobody")) return subagentCall("stop", { name: "Nobody" });
        if (text.includes("Stop it")) return subagentCall("stop", { name: "Worker" });
        if (text.includes("Ask again"))
          return subagentCall("send", { name: "Worker", message: "SECOND_TASK" });
        if (text.includes("Wait for it")) return subagentCall("wait", { names: ["Worker"] });
        if (text.includes("List them")) return subagentCall("list");
        if (text.includes("CHILD_TASK")) {
          await childGate.wait(signal);
          return fauxAssistantMessage("CHILD_DONE");
        }
        if (text.includes("SECOND_TASK")) return fauxAssistantMessage("SECOND_ANSWER");
        return fauxAssistantMessage("OTHER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    let results = 0;
    const call = async (prompt: string): Promise<ToolResult> => {
      await f.manager.sendPrompt(f.parent.id, prompt);
      results += 1;
      await until(
        async () =>
          (await toolResults(harness, parentConversation)).length === results &&
          (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
        prompt,
      );
      return (await toolResults(harness, parentConversation))[results - 1]!;
    };
    await call("Spawn it");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();

    expect(await call("Stop nobody")).toMatchObject({
      toolName: "subagent",
      isError: true,
      text: "No subagent named Nobody.",
    });
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();

    expect(await call("Stop it")).toMatchObject({
      text: "Stopped Worker.",
      details: { name: "Worker", sessionId: child.id },
    });
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeUndefined();

    // Stopped, not removed: its transcript stays and it takes new work, whose answer comes back.
    expect((await call("Ask again")).text).toMatch(/^Sent to Worker \(steer\)\./);
    await until(async () => (await reports(harness, parentConversation)).length === 1, "report");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    // The phone opens each child from the row's ids.
    const ids = { name: "Worker", conversationId: childConversation, sessionId: child.id };
    expect(await call("Wait for it")).toMatchObject({
      text: "Worker: SECOND_ANSWER",
      details: { children: [ids] },
    });
    expect(await userTexts(harness, childConversation)).toEqual(["CHILD_TASK work", "SECOND_TASK"]);
    const listed = await call("List them");
    expect(listed.text).toBe(
      `Worker | idle | agent: none | model: faux/faux-1 | session: ${child.id}`,
    );
    expect(listed.details).toEqual({ children: [ids] });
    // The stopped task has no report; the message after it has one.
    expect(await reports(harness, parentConversation)).toEqual([
      `[session Worker (${child.id}) finished, no reply needed] SECOND_ANSWER`,
    ]);
  });

  it("stops only the caller's own child when another store has the same name and conversation id", async () => {
    const ownerGate = gate();
    const strangerGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Owner spawn"))
          return spawnCall({ task: "OWNER_CHILD work", name: "Worker" });
        if (text.includes("Stranger spawn"))
          return spawnCall({ task: "STRANGER_CHILD work", name: "Worker" });
        if (text.includes("Stranger stop")) return subagentCall("stop", { name: "Worker" });
        if (text.includes("OWNER_CHILD")) {
          await ownerGate.wait(signal);
          return fauxAssistantMessage("OWNER_DONE");
        }
        if (text.includes("STRANGER_CHILD")) {
          await strangerGate.wait(signal);
          return fauxAssistantMessage("STRANGER_DONE");
        }
        return fauxAssistantMessage("OTHER");
      }),
    );
    const stranger = f.session("Stranger");
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.startSession(stranger.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Owner spawn");
    await f.manager.sendPrompt(stranger.id, "Stranger spawn");
    const ownerHarness = await f.harness();
    const strangerHarness = await f.openStore(stranger.id);
    const ownerConversation = conversationOf(f.storage, f.parent);
    const strangerConversation = conversationOf(f.storage, stranger);
    await until(
      async () => (await toolResults(ownerHarness, ownerConversation)).length === 1,
      "owner spawn",
    );
    await until(
      async () => (await toolResults(strangerHarness, strangerConversation)).length === 1,
      "stranger spawn",
    );
    const ownerChild = f.storage
      .listSessions()
      .find((session) => session.launch?.parentSessionId === f.parent.id)!;
    const strangerChild = f.storage
      .listSessions()
      .find((session) => session.launch?.parentSessionId === stranger.id)!;
    const ownerChildConversation = conversationOf(f.storage, ownerChild);
    const strangerChildConversation = conversationOf(f.storage, strangerChild);
    expect(ownerChildConversation).toBe(strangerChildConversation);
    expect(ownerChild.serverDurable?.storeId).not.toBe(strangerChild.serverDurable?.storeId);

    await until(
      async () =>
        (await ownerHarness.snapshot(LiveDoc, ownerChildConversation, context))?.run !== undefined,
      "owner child running",
    );
    await until(
      async () =>
        (await strangerHarness.snapshot(LiveDoc, strangerChildConversation, context))?.run !==
        undefined,
      "stranger child running",
    );

    await f.manager.sendPrompt(stranger.id, "Stranger stop");
    await until(
      async () => (await toolResults(strangerHarness, strangerConversation)).length === 2,
      "stranger stop",
    );
    expect((await toolResults(strangerHarness, strangerConversation))[1]).toMatchObject({
      toolName: "subagent",
      text: "Stopped Worker.",
      details: { sessionId: strangerChild.id },
    });
    expect(
      (await ownerHarness.snapshot(LiveDoc, ownerChildConversation, context))?.run,
    ).toBeDefined();
    expect(
      (await strangerHarness.snapshot(LiveDoc, strangerChildConversation, context))?.run,
    ).toBeUndefined();
  });

  it("records the oppi-send request id when a session messages its child, and reserves the prefix", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ task: "CHILD_TASK quick", name: "Quick" });
        if (text.includes("Message it"))
          return subagentCall("send", { name: "Quick", message: "HELLO_CHILD", followUp: true });
        if (text.includes("Wait for it")) return subagentCall("wait", { names: ["Quick"] });
        return fauxAssistantMessage("CHILD_REPLY");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "spawn");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    await until(async () => (await reports(harness, parentConversation)).length === 1, "report");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    await f.manager.sendPrompt(f.parent.id, "Message it now");
    await until(async () => (await toolResults(harness, parentConversation)).length === 2, "send");
    const sent = (await toolResults(harness, parentConversation))[1]!;
    expect(sent.text).toMatch(/^Sent to Quick \(followUp\)\./);
    const parentStore = f.storage.getSession(f.parent.id)!.serverDurable!.storeId!;
    const sendRequestId = String(sent.details?.requestId);
    const sendPrefix = `oppi-send:${parentStore}:${parentConversation}:`;
    expect(sendRequestId.startsWith(sendPrefix)).toBe(true);
    expect(sendRequestId.slice(sendPrefix.length)).toMatch(/^\d+$/);
    const receipt = await harness.commit(
      (tx) => tx.submissionByRequest(childConversation, sent.details!.requestId as string),
      context,
    );
    expect(receipt?.type).toBe("input");
    expect(requestIds(f.storage, f.dir, child.id, "oppi-send:")).toEqual([sent.details!.requestId]);
    expect(await userTexts(harness, childConversation)).toContain("HELLO_CHILD");
    const childTrace = await readDurableTrace(harness, childConversation, "full");
    expect(childTrace.find((event) => event.text === "HELLO_CHILD")?.origin).toEqual({
      kind: "session",
      sessionId: f.parent.id,
      name: f.parent.name,
      intent: "message",
    });
    // Spawn and send each report their answer.
    await until(async () => (await reports(harness, parentConversation)).length === 2, "reports");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    await f.manager.sendPrompt(f.parent.id, "Wait for it please");
    await until(async () => (await toolResults(harness, parentConversation)).length === 3, "wait");
    expect((await toolResults(harness, parentConversation))[2]).toMatchObject({
      toolName: "subagent",
      text: "Quick: CHILD_REPLY",
    });

    // Clients cannot occupy the namespace.
    await f.manager.startSession(child.id, f.workspace);
    await expect(
      f.manager.sendPrompt(child.id, "spoof", { clientTurnId: "oppi-send:1" }),
    ).rejects.toThrow("reserved durable requestId namespace");
  });

  it("stores a message another session sent through the CLI as that session's, with the header kept for the model", async () => {
    const f = await fixture(model(async () => fauxAssistantMessage("NOTED")));
    const sender = f.session("Lead");
    await f.manager.startSession(f.parent.id, f.workspace);
    const events = observe(f.manager, f.parent.id);
    const harness = await f.harness();
    const conversation = conversationOf(f.storage, f.parent);
    const send = async (text: string, count: number) => {
      await f.manager.sendPrompt(f.parent.id, text);
      await until(
        () => events.messages.filter((message) => message.type === "agent_end").length === count,
        text,
      );
    };

    // What `oppi session send` and `oppi session create` write from a managed caller.
    const header = `This is a message from session ${sender.id}: `;
    await send(`${header}REPORT_BODY`, 1);
    // A header that names no session this server has is someone's own typing.
    await send("This is a message from session not-a-session: TYPED", 2);

    // The model still reads which session to inspect.
    expect(await userTexts(harness, conversation)).toEqual([
      `${header}REPORT_BODY`,
      "This is a message from session not-a-session: TYPED",
    ]);
    // People see the sender's message, in history and live, without the header.
    const origin = { kind: "session", sessionId: sender.id, name: "Lead", intent: "message" };
    const users = (await readDurableTrace(harness, conversation, "full")).filter(
      (event) => event.type === "user",
    );
    expect(users).toEqual([
      expect.objectContaining({ text: "REPORT_BODY", origin }),
      expect.not.objectContaining({ origin: expect.anything() }),
    ]);
    expect(users[1]?.text).toBe("This is a message from session not-a-session: TYPED");
    expect(
      events.messages.filter(
        (message) => message.type === "message_end" && message.role === "user",
      ),
    ).toEqual([
      expect.objectContaining({ content: "REPORT_BODY", origin }),
      expect.not.objectContaining({ origin: expect.anything() }),
    ]);
    events.unsubscribe();
  });

  it("parks a foreground spawn on its child's answer through a restart, with the same child and Session", async () => {
    let childCalls = 0;
    const firstCall = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK foreground", name: "Fg", wait: true });
        childCalls += 1;
        if (childCalls === 1) {
          await firstCall.wait(signal);
          throw new Error("interrupted by shutdown");
        }
        return fauxAssistantMessage("FG_RESUMED");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate and wait");
    await until(() => childCalls === 1, "the child's first model call");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const parentConversation = conversationOf(f.storage, f.parent);
    // The call holds no process while the child answers: a restart runs none of its code.
    await until(
      async () =>
        (await subagentSlot(await f.harness(), parentConversation))?.status === "sleeping",
      "the spawn parked",
    );

    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.parent.id)!,
      f.manager.getActiveSession(child.id)!,
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const reopened = new Storage(f.dir);
    const restarted = new SessionManager(reopened);
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    const harness = await f.harness();
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "tool result",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    expect((await toolResults(harness, parentConversation))[0]).toMatchObject({
      text: "FG_RESUMED",
      details: { sessionId: child.id },
    });
    // One child, one Session: the rerun found them instead of making more.
    expect(reopened.listSessions().filter((session) => session.id !== f.parent.id)).toHaveLength(1);
    expect(childCalls).toBe(2);
  });

  /**
   * A parent whose child is busy in its first model call: that call waits for the restart, which
   * cuts it off, and the child's rerun answers `answer`.
   */
  async function busyChildFixture(answer: string) {
    let childCalls = 0;
    const firstCall = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK busy", name: "Busy" });
        if (text.includes("Wait for Busy")) return subagentCall("wait", { names: ["Busy"] });
        childCalls += 1;
        if (childCalls === 1) {
          await firstCall.wait(signal);
          throw new Error("interrupted by shutdown");
        }
        return fauxAssistantMessage(answer);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    await until(() => childCalls === 1, "the child's first model call");
    const parentConversation = conversationOf(f.storage, f.parent);
    await (await (await f.harness()).conversation(parentConversation, context))!.waitForIdle(
      context,
    );
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const restart = async () => {
      recordLiveSessionsForRestart(f.storage, [
        f.manager.getActiveSession(f.parent.id)!,
        f.manager.getActiveSession(child.id)!,
      ]);
      await f.manager.close();
      managers.splice(managers.indexOf(f.manager), 1);
      const restarted = new SessionManager(new Storage(f.dir));
      managers.push(restarted);
      await restarted.resumeDurableSessions();
      return f.harness();
    };
    return { f, child, parentConversation, restart, childCalls: () => childCalls };
  }

  it("parks a background child's reporter while the child answers its task, and reports the answer after a restart", async () => {
    const { f, child, parentConversation, restart, childCalls } =
      await busyChildFixture("BUSY_ANSWER");
    const harness = await f.harness();
    const reporter = (await harness.snapshot(Subagents, parentConversation, context))!.children
      .Busy!.reporter!;
    await until(
      async () => (await harness.getTask(reporter, context))?.state.status === "sleeping",
      "the reporter parked on the delivery",
    );

    const reopened = await restart();
    await until(
      async () => (await reports(reopened, parentConversation)).length === 1,
      "the report",
    );
    expect(await reports(reopened, parentConversation)).toEqual([
      `[session Busy (${child.id}) finished, no reply needed] BUSY_ANSWER`,
    ]);
    expect(childCalls()).toBe(2);
  });

  it("parks wait on a busy child through a restart, and returns the answer the child gives after it", async () => {
    const { f, parentConversation, restart, childCalls } = await busyChildFixture("BUSY_ANSWER");
    await f.manager.sendPrompt(f.parent.id, "Wait for Busy");
    // The call holds no process while the child works.
    await until(
      async () =>
        (await subagentSlot(await f.harness(), parentConversation))?.status === "sleeping",
      "the wait parked",
    );

    const reopened = await restart();
    await until(
      async () => (await toolResults(reopened, parentConversation)).length === 2,
      "the wait result",
    );
    expect((await toolResults(reopened, parentConversation))[1]).toMatchObject({
      toolName: "subagent",
      text: "Busy: BUSY_ANSWER",
    });
    // wait took the answer, so it is not also reported.
    await (await reopened.conversation(parentConversation, context))!.waitForIdle(context);
    expect(await reports(reopened, parentConversation)).toEqual([]);
    expect(childCalls()).toBe(2);
  });

  it("keeps a multi-child wait's finished child through a restart while it waits on the other", async () => {
    let busyCalls = 0;
    const firstCall = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Delegate both"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent", { action: "spawn", name: "Quick", task: "QUICK_TASK" }),
              fauxToolCall("subagent", { action: "spawn", name: "Busy", task: "BUSY_TASK" }),
            ],
            { stopReason: "toolUse" },
          );
        if (text.includes("Wait for both"))
          return subagentCall("wait", { names: ["Quick", "Busy"] });
        if (text.includes("QUICK_TASK")) return fauxAssistantMessage("QUICK_ANSWER");
        busyCalls += 1;
        if (busyCalls === 1) {
          await firstCall.wait(signal);
          throw new Error("interrupted by shutdown");
        }
        return fauxAssistantMessage("BUSY_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const parentConversation = conversationOf(f.storage, f.parent);
    const harness = await f.harness();
    await f.manager.sendPrompt(f.parent.id, "Delegate both");
    await until(async () => (await reports(harness, parentConversation)).length === 1, "Quick");
    await until(() => busyCalls === 1, "Busy's first model call");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    await f.manager.sendPrompt(f.parent.id, "Wait for both");
    await until(
      async () => (await subagentSlot(harness, parentConversation))?.status === "sleeping",
      "the wait parked on Busy",
    );

    const sessions = f.storage.listSessions().filter((session) => session.id !== f.parent.id);
    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.parent.id)!,
      ...sessions.flatMap((session) => f.manager.getActiveSession(session.id) ?? []),
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    const reopened = await f.harness();
    await until(
      async () => (await toolResults(reopened, parentConversation)).length === 3,
      "the wait result",
    );
    expect((await toolResults(reopened, parentConversation))[2]).toMatchObject({
      toolName: "subagent",
      text: "Quick: QUICK_ANSWER\n\nBusy: BUSY_ANSWER",
    });
    expect(busyCalls).toBe(2);
  });

  /**
   * Make the next `activate` of a child first submit what a release before parks did: the same
   * request id (`requestIdOf`) without `notify`. The new submit then returns that record.
   */
  function submitLegacyFirst(f: Fixture, requestIdOf: () => Promise<string>, content: string) {
    const threads = DurableThreads.prototype as unknown as {
      activate(sessionId: string, submit: () => Promise<unknown>): Promise<unknown>;
    };
    const original = threads.activate;
    const spy = vi.spyOn(threads, "activate").mockImplementation(async function (
      this: unknown,
      sessionId,
      submit,
    ) {
      spy.mockRestore();
      const harness = await f.harness();
      const child = await harness.conversation(conversationOf(f.storage, sessionId), context);
      await child!.submit({ type: "input", content, requestId: await requestIdOf() }, context);
      return original.call(this, sessionId, submit);
    });
  }

  it("finishes a foreground spawn whose task a release before parks submitted", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK legacy", name: "Legacy", wait: true });
        return fauxAssistantMessage("LEGACY_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    submitLegacyFirst(
      f,
      async () => `oppi-spawn:${(await subagentSlot(harness, parentConversation))!.taskId}`,
      "CHILD_TASK legacy",
    );
    await f.manager.sendPrompt(f.parent.id, "Delegate and wait");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "the spawn result",
    );
    expect((await toolResults(harness, parentConversation))[0]).toMatchObject({
      toolName: "subagent",
      text: "LEGACY_ANSWER",
    });
  });

  it("reports the answer to a background task a release before parks submitted", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK legacy", name: "Legacy" });
        return fauxAssistantMessage("LEGACY_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    submitLegacyFirst(
      f,
      async () =>
        `oppi-spawn:${(await harness.snapshot(Subagents, parentConversation, context))!.children.Legacy!.reporter}`,
      "CHILD_TASK legacy",
    );
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const child = async () =>
      f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await until(
      async () => (await reports(harness, parentConversation)).length === 1,
      "the report",
    );
    expect(await reports(harness, parentConversation)).toEqual([
      `[session Legacy (${(await child()).id}) finished, no reply needed] LEGACY_ANSWER`,
    ]);
  });

  it("reruns a worktree spawn after a restart into one child and one worktree", async () => {
    let childCalls = 0;
    const firstCall = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "subagent") return fauxAssistantMessage("PARENT_DONE");
        if (toolName === "bash") return fauxAssistantMessage("TREE_RESUMED");
        if (text.includes("Delegate"))
          return spawnCall({ name: "Tree", task: "TREE_TASK", worktree: "new", wait: true });
        childCalls += 1;
        if (childCalls === 1) {
          await firstCall.wait(signal);
          throw new Error("interrupted by shutdown");
        }
        // A file the worktree keeps, so it survives the end of the child and can be counted.
        return toolCall("bash", { command: "printf 'kept\\n' > resume.txt" });
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate it");
    await until(() => childCalls === 1, "the child's first model call");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const parentConversation = conversationOf(f.storage, f.parent);
    expect(child.worktreeId).toMatch(/^wt_/);

    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.parent.id)!,
      f.manager.getActiveSession(child.id)!,
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const reopened = new Storage(f.dir);
    const restarted = new SessionManager(reopened);
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    const harness = await f.harness();
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "tool result",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    expect((await toolResults(harness, parentConversation))[0]).toMatchObject({
      text: expect.stringContaining("TREE_RESUMED"),
      details: { sessionId: child.id },
    });
    // One child, one Session, one worktree: the rerun found the child instead of branching again.
    expect(reopened.listSessions().filter((session) => session.id !== f.parent.id)).toHaveLength(1);
    const worktrees = await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir });
    expect(worktrees.map((tree) => tree.id)).toEqual(["main", child.worktreeId]);
    expect(existsSync(join(worktrees[1]!.path, "resume.txt"))).toBe(true);
  });

  it("gives a child no subagent tool without the grant; a granted child's subtree spawns two levels down", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Delegate plain"))
          return spawnCall({ name: "Plain", task: "PLAIN_TASK", wait: true });
        if (text.includes("Delegate lead"))
          return spawnCall({
            name: "Lead",
            task: "LEAD_TASK",
            wait: true,
            allowNestedDelegation: true,
          });
        // The plain child tries anyway; the lead's subtree really spawns.
        if (text.includes("PLAIN_TASK")) return spawnCall({ name: "Grand", task: "GRAND_TASK" });
        if (text.includes("LEAD_TASK"))
          return spawnCall({ name: "Mid", task: "MID_TASK", wait: true });
        if (text.includes("MID_TASK"))
          return spawnCall({ name: "Leaf", task: "LEAF_TASK", wait: true });
        return fauxAssistantMessage("LEAF_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const rowNamed = (name: string) =>
      f.storage.listSessions().find((session) => session.name === name);
    const agentOf = async (session: Session) =>
      (await harness.conversation(conversationOf(f.storage, session), context))!.agent(context);
    const toolsOf = async (session: Session) =>
      (await agentOf(session)).tools.map((tool) => tool.name);

    await f.manager.sendPrompt(f.parent.id, "Delegate plain");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "plain spawn",
    );
    const plain = rowNamed("Plain")!;
    const plainConversation = conversationOf(f.storage, plain);
    expect(plain.launch?.allowsNestedDelegation).toBeUndefined();
    expect(await toolsOf(plain)).not.toContain("subagent");
    // Nor its guidance: the extension is not selected, also after the child attached.
    expect((await agentOf(plain)).sections.map((section) => section.key)).not.toContain("sessions");
    expect(await toolsOf(f.parent)).toContain("subagent");
    const [refused] = await toolResults(harness, plainConversation);
    expect(refused).toMatchObject({ toolName: "subagent", isError: true });
    expect(
      (
        await harness.commit(
          (tx) => tx.scanConversations({ ownerConversationId: plainConversation }, 10),
          context,
        )
      ).items,
    ).toHaveLength(0);

    await f.manager.sendPrompt(f.parent.id, "Delegate lead");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 2,
      "lead spawn",
    );
    const [lead, mid, leaf] = ["Lead", "Mid", "Leaf"].map((name) => rowNamed(name)!);
    // The grant passes down; each row's parent is its direct parent.
    expect(lead!.launch).toMatchObject({
      parentSessionId: f.parent.id,
      allowsNestedDelegation: true,
    });
    expect(mid!.launch).toMatchObject({ parentSessionId: lead!.id, allowsNestedDelegation: true });
    expect(leaf!.launch).toMatchObject({ parentSessionId: mid!.id, allowsNestedDelegation: true });
    expect(await toolsOf(leaf!)).toContain("subagent");
    expect((await toolResults(harness, conversationOf(f.storage, mid!)))[0]).toMatchObject({
      text: "LEAF_ANSWER",
      details: { name: "Leaf", sessionId: leaf!.id },
    });
    // Clients build the thread from these launch edges: every row's chain ends at the parent.
    const byId = new Map(f.storage.listSessions().map((session) => [session.id, session]));
    const chain = (id: string): string[] => {
      const up: string[] = [];
      for (let at = byId.get(id); at; at = byId.get(at.launch?.parentSessionId ?? ""))
        up.push(at.id);
      return up;
    };
    expect(chain(leaf!.id)).toEqual([leaf!.id, mid!.id, lead!.id, f.parent.id]);
    expect(chain(plain.id)).toEqual([plain.id, f.parent.id]);
  });

  it("refuses a grant from a sandbox parent, before any child exists", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Grant"))
          return spawnCall({ name: "Granted", task: "T", allowNestedDelegation: true });
        return fauxAssistantMessage("OK");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await harness.commit(async (tx) => {
      const runtime = await tx.doc(DurableRuntime, parentConversation);
      runtime.kind = "sandbox";
      runtime.workspaceId = f.workspace.id;
    }, context);
    (await f.owner()).bindSandboxEnv(parentConversation, new NodeExecutionEnv({ cwd: f.dir }));

    await f.manager.sendPrompt(f.parent.id, "Grant it");
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "grant");
    expect((await toolResults(harness, parentConversation))[0]).toMatchObject({
      toolName: "subagent",
      isError: true,
      text: expect.stringContaining("Sandbox sessions cannot authorize nested delegation"),
    });
    expect(f.storage.listSessions().map((session) => session.id)).toEqual([f.parent.id]);
  });

  it("runs a worktree child in its own checkout and leaves the parent's clean", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("WORKER_DONE");
        if (toolName === "subagent") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ name: "Worker", task: "WORK_COMMIT", worktree: "new", wait: true });
        return toolCall("bash", {
          command:
            "pwd && printf 'work\\n' > work.txt && git add work.txt && " +
            "git commit -qm work && git rev-parse --short HEAD",
        });
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate it");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "spawn");
    const [result] = await toolResults(harness, parentConversation);
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    const worktreeId = child.worktreeId!;
    expect(worktreeId).toMatch(/^wt_/);
    expect(child.launch?.target?.worktreeId).toBe(worktreeId);
    const worktree = (await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).find(
      (candidate) => candidate.id === worktreeId,
    )!;
    expect(worktree.branch).toBe("subagent/worker");
    expect(worktree.path).toContain(join("worktrees", f.workspace.id));
    // The child ran in the worktree: its bash `pwd` is there, and the file it committed is not
    // in the parent's checkout.
    expect((await toolResults(harness, childConversation))[0]!.text.trim().split("\n")[0]).toBe(
      worktree.path,
    );
    expect((await harness.snapshot(AgentDoc, childConversation, context))?.cwd).toBe(worktree.path);
    expect(existsSync(join(worktree.path, "work.txt"))).toBe(true);
    expect(existsSync(join(f.repo, "work.txt"))).toBe(false);
    expect(gitIn(f.repo, ["status", "--porcelain"])).toBe("");
    // Its answer reports the worktree, one commit past its base, clean, and it stays: a commit
    // is something to review or land.
    expect(result).toMatchObject({ toolName: "subagent" });
    expect(result!.text).toContain("WORKER_DONE");
    expect(result!.text).toContain(`worktree: ${worktree.branch} \u00b7 ${worktreeId}`);
    expect(result!.text).toContain("1 commit ahead");
    expect(result!.text).toContain("clean");
    expect(existsSync(worktree.path)).toBe(true);
    expect(gitIn(f.repo, ["branch", "--list", "subagent/worker"])).toContain("subagent/worker");
  });

  it("keeps a worktree child's checkout so a later message still runs there", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("CHILD_OK");
        if (toolName === "subagent") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Spawn"))
          return spawnCall({ name: "Quiet", task: "QUIET_TASK", worktree: "new" });
        if (text.includes("Again"))
          return subagentCall("send", { name: "Quiet", message: "AGAIN_TASK" });
        if (text.includes("AGAIN_TASK")) return toolCall("bash", { command: "pwd" });
        return fauxAssistantMessage("CHILD_OK");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await until(
      async () => (await reports(harness, parentConversation)).length === 1,
      "the child's report",
    );
    // Its first answer wrote nothing, and nothing takes the checkout away: the worktree and
    // the branch are still there for the correction that may follow.
    const quiet = f.storage.listSessions().find((session) => session.name === "Quiet")!;
    const worktree = (await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).find(
      (candidate) => candidate.id === quiet.worktreeId,
    )!;
    expect(worktree.branch).toBe("subagent/quiet");
    expect(existsSync(worktree.path)).toBe(true);
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    await f.manager.sendPrompt(f.parent.id, "Again please");
    await until(
      async () =>
        (await userTexts(harness, parentConversation)).some((text) =>
          text.includes("could not start:"),
        ) === false && (await toolResults(harness, conversationOf(f.storage, quiet))).length === 1,
      "the follow-up run in the child's worktree",
    );
    // The correction ran in the same checkout, not in the parent's.
    expect((await toolResults(harness, conversationOf(f.storage, quiet)))[0]!.text.trim()).toBe(
      worktree.path,
    );
    expect(existsSync(worktree.path)).toBe(true);
    expect(gitIn(f.repo, ["status", "--porcelain"])).toBe("");
  });

  it(
    "tells a wake of a child whose worktree was removed once, and the owner's resume puts the worktree back where it was",
    async () => {
      // Every request, so the child's system prompt and context can be read as the model got them.
      const requests: Array<{ system: string; users: string[] }> = [];
      const route = ({ last, text }: { last: Message; text: string }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("WORKER_DONE");
        if (toolName === "subagent") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ name: "Worker", task: "WORK_COMMIT", worktree: "new", wait: true });
        if (text.includes("Again"))
          return subagentCall("send", { name: "Worker", message: "MORE_WORK" });
        if (text.includes("WORK_COMMIT"))
          return toolCall("bash", {
            command:
              "printf 'work\\n' > work.txt && git add work.txt && git commit -qm work && " +
              "printf 'scratch\\n' > scratch.txt",
          });
        if (text.includes("WHERE")) return toolCall("bash", { command: "pwd" });
        return fauxAssistantMessage("PARENT_DONE");
      };
      const f = await fixture(
        Array.from({ length: 60 }, (): FauxResponseFactory => (transcript) => {
          const last = transcript.messages.findLast((message) => message.role !== "system")!;
          requests.push({
            // The prompt as the provider gets it: each system message's text and named sections.
            system: JSON.stringify(
              transcript.messages.flatMap((message) =>
                message.role === "system" ? [[message.content, message.sections]] : [],
              ),
            ),
            users: transcript.messages
              .filter((message) => message.role === "user")
              .map((message) => textOf(message)),
          });
          return route({ last, text: textOf(last) });
        }),
        { git: true },
      );
      const childRequests = () =>
        requests.filter((request) => request.users[0]?.includes("WORK_COMMIT"));
      await f.manager.startSession(f.parent.id, f.workspace);
      const parentEvents = observe(f.manager, f.parent.id);
      // The spawn waits for its child's answer, so the parent's turn ends after the spawn's result:
      // the turn's end is the product's own signal that the child has answered.
      const spawned = parentEvents.next((message) => message.type === "agent_end");
      await f.manager.sendPrompt(f.parent.id, "Delegate it");
      await spawned;
      const harness = await f.harness();
      const parentConversation = conversationOf(f.storage, f.parent);
      // The spawn answered once, with the child's answer, before the parent's turn ended.
      expect(await toolResults(harness, parentConversation)).toHaveLength(1);
      const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
      const childConversation = conversationOf(f.storage, child);
      const worktree = (await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).find(
        (candidate) => candidate.id === child.worktreeId,
      )!;
      const tip = gitIn(worktree.path, ["rev-parse", "HEAD"]);
      // Its parent's record holds the commit the child had at its answer: what a restore starts
      // a deleted branch from, once that commit landed.
      expect(
        (await harness.snapshot(Subagents, parentConversation, context))?.children.Worker?.progress,
      ).toMatchObject({ ahead: 1, head: tip });
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
      // Oppi stops a child once it settles, and the wake below needs it stopped. Checked before
      // subscribing, so a stop that already happened is not waited for again.
      if (f.manager.isActive(child.id))
        await observe(f.manager, child.id).next((message) => message.type === "session_ended");
      const agentBefore = await harness.snapshot(AgentDoc, childConversation, context);
      const [firstChildRequest] = childRequests();

      // The branch lands by fast-forward, main moves on, and cleanup takes the worktree and the
      // branch.
      gitIn(f.repo, ["merge", "--ff-only", "subagent/worker"]);
      gitIn(f.repo, ["commit", "--allow-empty", "-m", "later work on main"]);
      gitIn(f.repo, ["worktree", "remove", "--force", worktree.path]);
      gitIn(f.repo, ["branch", "-D", "subagent/worker"]);

      // A message from its parent cannot start it. The parent hears why once, nothing tries
      // again, and the child's conversation is untouched.
      const starts = vi.spyOn(f.manager, "startSession");
      // The reporter answers the failed wake with one report in the parent's conversation, and the
      // server broadcasts that user message: wait for the report itself, not for its text to show.
      const reported = parentEvents.next(
        (message) =>
          message.type === "message_end" &&
          message.role === "user" &&
          message.content.includes("could not start:"),
      );
      await f.manager.sendPrompt(f.parent.id, "Again please");
      await reported;
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
      const failures = async () =>
        (await userTexts(harness, parentConversation)).filter((text) =>
          text.includes("could not start:"),
        );
      expect(await failures()).toHaveLength(1);
      expect(starts.mock.calls.filter(([id]) => id === child.id)).toHaveLength(1);
      expect(f.manager.isActive(child.id)).toBe(false);
      expect(existsSync(worktree.path)).toBe(false);
      expect(await userTexts(harness, childConversation)).toHaveLength(1);

      // The owner's Resume, as the app and `oppi session resume` send it.
      const dispatch = createSessionRoutes(
        {
          storage: f.storage,
          sessions: f.manager,
          sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
          ensureSessionContextWindow: (session: Session) => session,
        } as unknown as RouteContext,
        createRouteHelpers(),
      );
      const resume = async () => {
        const path = `/workspaces/${f.workspace.id}/sessions/${child.id}/resume`;
        const res = makeResponse();
        await dispatch({
          method: "POST",
          path,
          url: new URL(path, "http://localhost"),
          req: makeRequest() as never,
          res: res as never,
        });
        return res;
      };
      expect((await resume()).statusCode).toBe(200);

      // The same worktree id at the same path, on a branch of the old name, at the commit the
      // branch landed as (not at main's newer HEAD). Only the uncommitted file is gone.
      const restored = (await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).find(
        (candidate) => candidate.id === child.worktreeId,
      )!;
      expect(restored).toMatchObject({ path: worktree.path, branch: "subagent/worker" });
      expect(gitIn(worktree.path, ["rev-parse", "HEAD"])).toBe(tip);
      expect(gitIn(f.repo, ["rev-parse", "HEAD"])).not.toBe(tip);
      expect(existsSync(join(worktree.path, "work.txt"))).toBe(true);
      expect(existsSync(join(worktree.path, "scratch.txt"))).toBe(false);
      expect(f.storage.getSession(child.id)?.worktreeId).toBe(child.worktreeId);
      // Its agent is as it was: same working directory, same instructions.
      expect(await harness.snapshot(AgentDoc, childConversation, context)).toEqual(agentBefore);
      // One note in its context, and no turn of its own: the child still waits for input.
      const notes = async () =>
        (
          await (await harness.conversation(childConversation, context))!.entries(
            {},
            200,
            undefined,
            context,
          )
        ).items
          .filter((entry) => entry.kind === CONTEXT_NOTE_ENTRY_KIND)
          .map((entry) => textOf(entry.model?.[0]));
      const [note, ...moreNotes] = await notes();
      expect(moreNotes).toEqual([]);
      // It names where the child works and the commit its branch was created again from.
      expect(note).toContain(worktree.path);
      expect(note).toContain("subagent/worker");
      expect(note).toContain(tip.slice(0, 12));
      expect(childRequests()).toHaveLength(2);

      // A second resume finds the worktree there and says nothing more. Nor does handing the
      // same note over again (a write that was stored but whose answer was lost).
      expect((await resume()).statusCode).toBe(200);
      const [noteId] = requestIds(f.storage, f.dir, child, "oppi-worktree-restored:");
      expect(await f.manager.appendContextNote(child.id, { id: noteId!, text: note! })).toBe(true);
      expect(await notes()).toEqual([note]);

      // Its next turn runs in the recreated checkout, with the note before the new message and
      // the system prompt it always had.
      const answered = observe(f.manager, child.id).next((message) => message.type === "agent_end");
      await f.manager.sendPrompt(child.id, "WHERE are you");
      await answered;
      const results = await toolResults(harness, childConversation);
      expect(results).toHaveLength(2);
      expect(results[1]!.text.trim()).toBe(worktree.path);
      const resumedRequest = childRequests().find((request) =>
        request.users.at(-1)?.includes("WHERE"),
      )!;
      expect(resumedRequest.users.slice(-2)).toEqual([note, expect.stringContaining("WHERE")]);
      expect(resumedRequest.system).toBe(firstChildRequest!.system);
      expect(resumedRequest.system).toContain(worktree.path);
    },
  );

  it("gives concurrent spawns of one name distinct worktrees", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "subagent") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Twins"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent", {
                action: "spawn",
                name: "Twin",
                task: "TWIN_A",
                worktree: "new",
                wait: true,
              }),
              fauxToolCall("subagent", {
                action: "spawn",
                name: "twin",
                task: "TWIN_B",
                worktree: "new",
                wait: true,
              }),
            ],
            { stopReason: "toolUse" },
          );
        return fauxAssistantMessage("CHILD_OK");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Twins, please");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 2,
      "both spawns",
    );
    // A spawn that refuses (its branch taken, a worktree id still referenced) answers with an error
    // result and makes no Session, so the child rows below would only show one child. Its own answer
    // carries the reason: check both before the rows, so a red names what the spawn said.
    const spawns = await toolResults(harness, parentConversation);
    for (const spawn of spawns) expect(spawn.isError, spawn.text).toBeFalsy();
    const children = f.storage
      .listSessions()
      .filter((session) => session.id !== f.parent.id)
      .sort((lhs, rhs) => (lhs.name < rhs.name ? -1 : 1));
    // Both names slug to `subagent/twin`; each spawn holds its branch, so neither takes the
    // other's checkout.
    expect(children.map((session) => session.name)).toEqual(["Twin", "twin"]);
    expect(new Set(children.map((session) => session.worktreeId)).size).toBe(2);
    const worktrees = await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir });
    const branches = worktrees
      .filter((tree) => !tree.isMain)
      .map((tree) => tree.branch)
      .sort();
    expect(branches).toEqual(["subagent/twin", "subagent/twin-2"]);
    const paths: string[] = [];
    for (const session of children) {
      const worktree = worktrees.find((tree) => tree.id === session.worktreeId)!;
      expect(worktree.path).toContain(join("worktrees", f.workspace.id));
      // Each child was bound to its own checkout, not to the one the other spawn made.
      expect(
        (await harness.snapshot(AgentDoc, conversationOf(f.storage, session), context))?.cwd,
      ).toBe(worktree.path);
      paths.push(worktree.path);
    }
    expect(new Set(paths).size).toBe(2);
  });

  it("lists a worktree child's branch, commits ahead, and dirt", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("CHILD_OK");
        if (toolName === "subagent") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Spawn"))
          return spawnCall({ name: "Dirty", task: "DIRTY_TASK", worktree: "new" });
        if (text.includes("Show them")) return subagentCall("list");
        if (text.includes("DIRTY_TASK")) return fauxAssistantMessage("CHILD_OK");
        return fauxAssistantMessage("PARENT_DONE");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "the child's report",
    );
    const child = f.storage.listSessions().find((session) => session.name === "Dirty")!;
    const worktree = (await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).find(
      (candidate) => candidate.id === child.worktreeId,
    )!;
    writeFileSync(join(worktree.path, "dirty.txt"), "x\n");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    await f.manager.sendPrompt(f.parent.id, "Show them");
    await until(async () => (await toolResults(harness, parentConversation)).length === 2, "list");
    const [listed] = (await toolResults(harness, parentConversation)).filter((result) =>
      result.text.includes("Dirty |"),
    );
    expect(listed!.text).toContain(`worktree: subagent/dirty \u00b7 ${worktree.id}`);
    expect(listed!.text).toContain("0 commits ahead");
    expect(listed!.text).toContain("dirty");
    expect(existsSync(worktree.path)).toBe(true);
  });

  it("narrows a child's tools and never widens them", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "subagent") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("RO_TASK") || text.includes("NARROW_TASK"))
          return fauxAssistantMessage("CHILD_OK");
        if (text.includes("Read only"))
          return spawnCall({ name: "Solo", task: "RO_TASK", readOnly: true, wait: true });
        if (text.includes("Narrow"))
          return spawnCall({
            name: "Narrow",
            task: "NARROW_TASK",
            tools: ["edit", "subagent", "not_a_tool"],
            excludeTools: ["write"],
            wait: true,
          });
        return fauxAssistantMessage("PARENT_DONE");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const toolsOf = async (session: Session) =>
      (
        await (await harness.conversation(conversationOf(f.storage, session), context))!.agent(
          context,
        )
      ).tools
        .map((tool) => tool.name)
        .sort();
    await f.manager.sendPrompt(f.parent.id, "Read only please");
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "solo");
    const solo = f.storage.listSessions().find((session) => session.name === "Solo")!;
    expect(await toolsOf(solo)).toEqual(["bash", "read"]);
    // The task says what readOnly means, and that bash is not a sandbox.
    const [soloTask] = await userTexts(harness, conversationOf(f.storage, solo));
    expect(soloTask).toContain("[Read-only subagent:");
    expect(soloTask).toContain("not a sandbox");
    expect(soloTask).toContain("RO_TASK");
    // The parent keeps its own tools; a named tool it lacks is dropped, never added.
    expect(await toolsOf(f.parent)).toEqual(
      expect.arrayContaining(["read", "bash", "edit", "write"]),
    );
    await f.manager.sendPrompt(f.parent.id, "Narrow it");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 2,
      "narrow",
    );
    const narrow = f.storage.listSessions().find((session) => session.name === "Narrow")!;
    expect(await toolsOf(narrow)).toEqual(["edit"]);
  });

  it("adopts a worktree by id and refuses another workspace's", async () => {
    const other = join(makeTempDir("oppi-durable-other-ws-"), "repo");
    mkdirSync(other, { recursive: true });
    gitIn(other, ["init", "--initial-branch=main"]);
    gitIn(other, ["config", "user.email", "oppi-test@example.invalid"]);
    gitIn(other, ["config", "user.name", "Oppi Test"]);
    writeFileSync(join(other, "README.md"), "other\n");
    gitIn(other, ["add", "README.md"]);
    gitIn(other, ["commit", "-m", "initial"]);
    let adoptedId = "";
    let strangerId = "";
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("REVIEWER_DONE");
        if (toolName === "subagent") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Review the worker"))
          return spawnCall({
            name: "Reviewer",
            task: "REVIEW_TASK",
            worktree: adoptedId,
            wait: true,
          });
        if (text.includes("Borrow the stranger"))
          return spawnCall({ name: "Stranger", task: "T", worktree: strangerId, wait: true });
        if (text.includes("REVIEW_TASK")) return toolCall("bash", { command: "pwd" });
        return fauxAssistantMessage("PARENT_DONE");
      }),
      { git: true },
    );
    const adopted = await createWorkspaceWorktree(
      f.workspace,
      { branch: "review/worker-source" },
      { dataDir: f.dir },
    );
    const otherWorkspace = f.storage.createWorkspace({ name: "Other", hostMount: other });
    const stranger = await createWorkspaceWorktree(
      otherWorkspace,
      { branch: "review/stranger" },
      { dataDir: f.dir },
    );
    adoptedId = adopted.id;
    strangerId = stranger.id;
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Review the worker's source");
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "adopt");
    const reviewer = f.storage.listSessions().find((session) => session.name === "Reviewer")!;
    expect(reviewer.worktreeId).toBe(adopted.id);
    expect((await toolResults(harness, conversationOf(f.storage, reviewer)))[0]!.text.trim()).toBe(
      adopted.path,
    );
    expect(existsSync(adopted.path)).toBe(true);

    await f.manager.sendPrompt(f.parent.id, "Borrow the stranger's");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 2,
      "refusal",
    );
    const refused = (await toolResults(harness, parentConversation))[1]!;
    expect(refused).toMatchObject({ toolName: "subagent", isError: true });
    expect(refused.text).toContain("is not a worktree of workspace");
    expect(existsSync(stranger.path)).toBe(true);
  });

  it("runs a child in another workspace's main checkout, shows it in the parent's pill and list, and wakes the parent with its answer", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("REMOTE_DONE");
        if (toolName === "subagent") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ name: "Remote", task: "REMOTE_TASK", workspace: "Other" });
        if (text.includes("Show them")) return subagentCall("list");
        if (text.includes("Again"))
          return subagentCall("send", { name: "Remote", message: "AGAIN_TASK" });
        return toolCall("bash", { command: "pwd" });
      }),
      { git: true },
    );
    const repo = otherRepo();
    const other = f.storage.createWorkspace({ name: "Other", hostMount: repo });
    // The parent runs in a worktree of its own workspace, which its child must not inherit.
    const own = await createWorkspaceWorktree(
      f.workspace,
      { branch: "lead/own" },
      { dataDir: f.dir },
    );
    f.parent.worktreeId = own.id;
    f.storage.saveSession(f.parent);
    // Its project's own system prompt files, which its trusted checkout puts in its base prompt.
    mkdirSync(join(own.path, ".pi"), { recursive: true });
    writeFileSync(join(own.path, ".pi", "SYSTEM.md"), "OWN_PROJECT_SYSTEM_PROMPT");
    writeFileSync(join(own.path, ".pi", "APPEND_SYSTEM.md"), "OWN_PROJECT_APPEND_PROMPT");
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const parentBase = (await harness.snapshot(BasePromptDoc, parentConversation, context))!;
    expect(parentBase.preamble).toContain("OWN_PROJECT_SYSTEM_PROMPT");
    expect(parentBase.addendum).toContain("OWN_PROJECT_APPEND_PROMPT");
    const parentAnswers = async () =>
      (
        await (await harness.conversation(parentConversation, context))!.entries(
          {},
          200,
          undefined,
          context,
        )
      ).items.flatMap((entry) =>
        entry.model?.[0]?.role === "assistant" ? [textOf(entry.model[0])] : [],
      );
    await f.manager.sendPrompt(f.parent.id, "Delegate it");
    await until(
      async () => (await reports(harness, parentConversation)).length === 1,
      "the child's report",
    );

    // The child is a Session of the other workspace, in the parent's store and thread.
    const child = f.storage.listSessions().find((session) => session.name === "Remote")!;
    expect(child).toMatchObject({
      workspaceId: other.id,
      launch: {
        parentSessionId: f.parent.id,
        target: { workspaceId: other.id, runtime: "host" },
      },
    });
    expect(child.worktreeId).toBeUndefined();
    expect(child.launch?.target?.worktreeId).toBeUndefined();
    expect(durableStoreId(child)).toBe(durableStoreId(f.storage.getSession(f.parent.id)!));
    const childConversation = conversationOf(f.storage, child);
    // It ran in that workspace's main checkout, and its instructions say so.
    const ranIn = (await toolResults(harness, childConversation))[0]!.text.trim();
    expect(realpathSync(ranIn)).toBe(realpathSync(repo));
    const childAgent = await harness.snapshot(AgentDoc, childConversation, context);
    const childBase = await harness.snapshot(BasePromptDoc, childConversation, context);
    expect(realpathSync(childAgent!.cwd!)).toBe(realpathSync(repo));
    // Its prompt starts from Pi's base for that workspace, not from its parent's project files.
    expect(childBase?.preamble).toMatch(/^You are a coding assistant running inside pi/);
    expect(childBase?.preamble).not.toContain("OWN_PROJECT_SYSTEM_PROMPT");
    expect(childBase?.addendum ?? "").not.toContain("OWN_PROJECT_APPEND_PROMPT");

    // Its answer came back as a report, and the report woke the parent.
    expect((await reports(harness, parentConversation))[0]).toContain("REMOTE_DONE");
    await until(async () => (await parentAnswers()).includes("NOTED"), "the parent's turn");
    // The parent's record names where it runs, and the pill has its row.
    expect(
      (await harness.snapshot(Subagents, parentConversation, context))?.children.Remote,
    ).toMatchObject({ sessionId: child.id, workspace: { id: other.id, name: "Other" } });
    await until(
      async () => (await pillRowsOf(harness, parentConversation))[0]?.state === "success",
      "the child's finished row",
    );
    expect((await pillRowsOf(harness, parentConversation))[0]).toMatchObject({
      id: child.id,
      title: "Remote",
      link: `oppi://session/${child.id}`,
    });

    // `list` names the workspace, and `send` reaches the child where it runs.
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    await f.manager.sendPrompt(f.parent.id, "Show them");
    await until(
      async () =>
        (await toolResults(harness, parentConversation)).some((result) =>
          result.text.includes("Remote |"),
        ),
      "list",
    );
    const listed = (await toolResults(harness, parentConversation)).find((result) =>
      result.text.includes("Remote |"),
    )!;
    expect(listed.text).toContain(`session: ${child.id} | workspace: Other`);
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    await f.manager.sendPrompt(f.parent.id, "Again please");
    await until(
      async () => (await reports(harness, parentConversation)).length === 2,
      "the answer to the message",
    );
    const again = (await toolResults(harness, childConversation))[1]!.text.trim();
    expect(realpathSync(again)).toBe(realpathSync(repo));
    // Nothing of it touched the parent's workspace.
    expect(await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).toHaveLength(2);
    expect(await listWorkspaceWorktrees(other, { dataDir: f.dir })).toHaveLength(1);
  });

  it("branches a child's new worktree in another workspace from that workspace's HEAD", async () => {
    let otherId = "";
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("WORKER_DONE");
        if (toolName === "subagent") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({
            name: "Worker",
            task: "WORK_COMMIT",
            workspace: otherId,
            worktree: "new",
            wait: true,
          });
        return toolCall("bash", {
          command: "pwd && printf 'work\\n' > work.txt && git add work.txt && git commit -qm work",
        });
      }),
      { git: true },
    );
    const repo = otherRepo();
    const other = f.storage.createWorkspace({ name: "Other", hostMount: repo });
    otherId = other.id;
    // The parent's HEAD is a commit the other repository does not have.
    writeFileSync(join(f.repo, "ahead.txt"), "ahead\n");
    gitIn(f.repo, ["add", "ahead.txt"]);
    gitIn(f.repo, ["commit", "-m", "ahead"]);
    const otherHead = gitIn(repo, ["rev-parse", "HEAD"]);
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate it");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "spawn");
    const [result] = await toolResults(harness, parentConversation);
    expect(result!.isError, result!.text).toBeFalsy();
    const child = f.storage.listSessions().find((session) => session.name === "Worker")!;
    expect(child.workspaceId).toBe(other.id);
    expect(child.worktreeId).toMatch(/^wt_/);
    // The worktree is the other workspace's, on a branch of its repository from its HEAD.
    const worktree = (await listWorkspaceWorktrees(other, { dataDir: f.dir })).find(
      (candidate) => candidate.id === child.worktreeId,
    )!;
    expect(worktree.branch).toBe("subagent/worker");
    expect(worktree.path).toContain(join("worktrees", other.id));
    expect(gitIn(worktree.path, ["rev-parse", "HEAD~1"])).toBe(otherHead);
    expect(
      (await harness.snapshot(Subagents, parentConversation, context))?.children.Worker?.worktree,
    ).toMatchObject({ id: worktree.id, base: otherHead });
    // The child ran and committed there, and its answer reports that worktree.
    const ranIn = (await toolResults(harness, conversationOf(f.storage, child)))[0]!.text
      .trim()
      .split("\n")[0]!;
    expect(realpathSync(ranIn)).toBe(realpathSync(worktree.path));
    expect(result!.text).toContain("WORKER_DONE");
    expect(result!.text).toContain(`worktree: subagent/worker \u00b7 ${worktree.id}`);
    expect(result!.text).toContain("1 commit ahead");
    // Neither main checkout changed, and the parent's repository got no branch or worktree.
    expect(gitIn(repo, ["status", "--porcelain"])).toBe("");
    expect(existsSync(join(repo, "work.txt"))).toBe(false);
    expect(gitIn(f.repo, ["status", "--porcelain"])).toBe("");
    expect(gitIn(f.repo, ["branch", "--list", "subagent/worker"])).toBe("");
    expect(await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).toHaveLength(1);
  });

  it("resolves a spawn's workspace by id or unique name and refuses the ones it may not reach", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Reach"))
          return spawnCall({ name: "Lost", task: "LOST_TASK", workspace: "Nowhere" });
        return fauxAssistantMessage("OK");
      }),
      { git: true },
    );
    const other = f.storage.createWorkspace({ name: "Other", hostMount: otherRepo() });
    const twins = ["a", "b"].map((suffix) =>
      f.storage.createWorkspace({
        name: "Twin",
        hostMount: makeTempDir(`oppi-durable-twin-${suffix}-`),
      }),
    );
    const box = f.storage.createWorkspace({
      name: "Box",
      hostMount: makeTempDir("oppi-durable-box-"),
      runtime: "sandbox",
    });
    const mine = await createWorkspaceWorktree(
      f.workspace,
      { branch: "review/mine" },
      { dataDir: f.dir },
    );
    const theirs = await createWorkspaceWorktree(
      other,
      { branch: "review/theirs" },
      { dataDir: f.dir },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const parent = (await harness.conversation(parentConversation, context))!;
    const agent = await parent.agent(context);
    const sessions = (await f.threads()).forCaller(await f.owner(), parentConversation);

    const elsewhere = { id: other.id, name: "Other" };
    await expect(sessions.resolveWorkspace(other.id)).resolves.toEqual(elsewhere);
    await expect(sessions.resolveWorkspace(" Other ")).resolves.toEqual(elsewhere);
    // The caller's own workspace is no other one: the spawn runs as without `workspace`.
    await expect(sessions.resolveWorkspace(f.workspace.id)).resolves.toBeUndefined();
    await expect(sessions.resolveWorkspace(f.workspace.name)).resolves.toBeUndefined();
    await expect(sessions.resolveWorkspace("Nowhere")).rejects.toThrow(
      "Workspace not found: Nowhere",
    );
    // An ambiguous name says so and offers the ids, whichever order the store lists them in.
    const ambiguous = await sessions
      .resolveWorkspace("Twin")
      .catch((error: Error) => error.message);
    expect(ambiguous).toContain("Workspace reference is ambiguous: 2 workspaces are named Twin");
    for (const twin of twins) expect(ambiguous).toContain(twin.id);
    // A sandbox workspace takes no child, by name or by an id handed straight to the host.
    const sandboxed = "Workspace Box is a sandbox workspace";
    await expect(sessions.resolveWorkspace("Box")).rejects.toThrow(sandboxed);
    await expect(sessions.resolveAgent({ workspaceId: box.id }, agent)).rejects.toThrow(sandboxed);
    await expect(sessions.planWorktree("new", "Boxed", "call-box", box.id)).rejects.toThrow(
      sandboxed,
    );
    // A worktree id is one of the target workspace's, never one of the caller's.
    await expect(
      sessions.planWorktree({ id: mine.id }, "Mine", "call-mine", other.id),
    ).rejects.toThrow(`Worktree ${mine.id} is not a worktree of workspace Other`);
    await expect(
      sessions.planWorktree({ id: theirs.id }, "Theirs", "call-theirs", other.id),
    ).resolves.toEqual({ mode: "adopt", id: theirs.id, workspaceId: other.id });

    // A refusal is the spawn's error result, and no child exists.
    await f.manager.sendPrompt(f.parent.id, "Reach out");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "the refusal",
    );
    expect((await toolResults(harness, parentConversation))[0]).toMatchObject({
      toolName: "subagent",
      isError: true,
      text: expect.stringContaining("Workspace not found: Nowhere"),
    });
    expect(f.storage.listSessions().map((session) => session.id)).toEqual([f.parent.id]);

    // A sandbox session reaches no workspace but its own, and learns of no other one.
    await parent.waitForIdle(context);
    await harness.commit(async (tx) => {
      const runtime = await tx.doc(DurableRuntime, parentConversation);
      runtime.kind = "sandbox";
      runtime.workspaceId = f.workspace.id;
    }, context);
    const confined = "A sandbox session can only spawn children in its own workspace";
    await expect(sessions.resolveWorkspace("Other")).rejects.toThrow(confined);
    await expect(sessions.resolveWorkspace("Nowhere")).rejects.toThrow(confined);
    await expect(sessions.resolveWorkspace(f.workspace.name)).resolves.toBeUndefined();
    await expect(sessions.resolveAgent({ workspaceId: other.id }, agent)).rejects.toThrow(confined);
  });

  it("gives a nested child its parent's worktree", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "subagent") return fauxAssistantMessage("LEAD_ANSWER");
        if (text.includes("Delegate lead"))
          return spawnCall({
            name: "Lead",
            task: "LEAD_TASK",
            worktree: "new",
            wait: true,
            allowNestedDelegation: true,
          });
        if (text.includes("LEAD_TASK"))
          return spawnCall({ name: "Mid", task: "MID_TASK", wait: true });
        return fauxAssistantMessage("MID_ANSWER");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate lead");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "lead");
    const lead = f.storage.listSessions().find((session) => session.name === "Lead")!;
    const mid = f.storage.listSessions().find((session) => session.name === "Mid")!;
    const cwdOf = async (session: Session) =>
      (await harness.snapshot(AgentDoc, conversationOf(f.storage, session), context))?.cwd;
    expect(lead.worktreeId).toMatch(/^wt_/);
    expect(mid.worktreeId).toBe(lead.worktreeId);
    expect(mid.launch?.parentSessionId).toBe(lead.id);
    // The nested child runs in the same checkout, under the same path.
    expect(await cwdOf(mid)).toBe(await cwdOf(lead));
    expect(await cwdOf(mid)).toContain(join("worktrees", f.workspace.id));
  });

  it("refuses a worktree from a sandbox parent before any child exists", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Worktree it"))
          return spawnCall({ name: "Sand", task: "SAND_TASK", worktree: "new" });
        return fauxAssistantMessage("OK");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await harness.commit(async (tx) => {
      const runtime = await tx.doc(DurableRuntime, parentConversation);
      runtime.kind = "sandbox";
      runtime.workspaceId = f.workspace.id;
    }, context);
    (await f.owner()).bindSandboxEnv(parentConversation, new NodeExecutionEnv({ cwd: f.dir }));

    await f.manager.sendPrompt(f.parent.id, "Worktree it");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "worktree refusal",
    );
    expect((await toolResults(harness, parentConversation))[0]).toMatchObject({
      toolName: "subagent",
      isError: true,
      text: expect.stringContaining("sandbox session cannot spawn a worktree child"),
    });
    expect(f.storage.listSessions().map((session) => session.id)).toEqual([f.parent.id]);
    expect(await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).toHaveLength(1);
  });

  it("fails a worktree child closed when its worktree is gone, never in the main checkout", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "subagent") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Spawn"))
          return spawnCall({ name: "Gone", task: "GONE_TASK", worktree: "new" });
        if (text.includes("Message it"))
          return subagentCall("send", { name: "Gone", message: "AGAIN" });
        return fauxAssistantMessage("CHILD_OK");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await until(
      async () => (await reports(harness, parentConversation)).length === 1,
      "the child's report",
    );
    const child = f.storage.listSessions().find((session) => session.name === "Gone")!;
    const worktree = (await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).find(
      (candidate) => candidate.id === child.worktreeId,
    )!;
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    rmSync(worktree.path, { recursive: true, force: true });

    await f.manager.sendPrompt(f.parent.id, "Message it");
    await until(
      async () =>
        (await userTexts(harness, parentConversation)).some((text) =>
          text.includes("could not start:"),
        ),
      "the failure report",
    );
    const failure = (await userTexts(harness, parentConversation)).find((text) =>
      text.includes("could not start:"),
    )!;
    expect(failure).toContain("Gone");
    expect(failure).toContain("worktree is no longer available");
    // Nothing ran in the main checkout instead.
    expect(gitIn(f.repo, ["status", "--porcelain"])).toBe("");
    expect(existsSync(join(f.repo, "work.txt"))).toBe(false);
  });

  it("steers a busy child or queues after its answer, and reports both answers once it settles", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ name: "Busy", task: "BUSY_TASK" });
        if (text.includes("Steer it"))
          return subagentCall("send", { name: "Busy", message: "STEER_MSG" });
        if (text.includes("Queue it"))
          return subagentCall("send", { name: "Busy", message: "QUEUE_MSG", followUp: true });
        // The task's run calls a tool, so the steer joins that run after it.
        if (text.includes("BUSY_TASK")) {
          await childGate.wait(signal);
          return toolCall("read", { path: "BUSY_FILE" });
        }
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    for (const [prompt, results] of [
      ["Spawn it", 1],
      ["Steer it", 2],
      ["Queue it", 3],
    ] as const) {
      await f.manager.sendPrompt(f.parent.id, prompt);
      await until(
        async () =>
          (await toolResults(harness, parentConversation)).length === results &&
          (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
        prompt,
      );
    }
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    // Each send's reporter delivers it after the call returns.
    const inbox = async () =>
      (await harness.snapshot(InboxDoc, childConversation, context))?.items.map((item) => [
        item.mode,
        item.mode === "write" ? undefined : item.content,
      ]);
    await until(async () => (await inbox())?.length === 2, "both messages queued");
    expect(await inbox()).toEqual([
      ["steer", "STEER_MSG"],
      ["followUp", "QUEUE_MSG"],
    ]);

    childGate.open();
    await until(async () => (await reports(harness, parentConversation)).length > 0, "the report");
    await until(
      async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
      "the parent's reporters to end",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    expect(await userTexts(harness, childConversation)).toEqual([
      "BUSY_TASK",
      "STEER_MSG",
      "QUEUE_MSG",
    ]);
    // The task and the steer end in one answer; the queued message's run starts as it ends, so
    // the child settles after that one: one report carries both, each once.
    expect(await reports(harness, parentConversation)).toEqual([
      `[session Busy (${child.id}) finished, no reply needed; 2 answers, oldest first] ` +
        "ANSWER STEER_MSG\n\n---\n\nANSWER QUEUE_MSG",
    ]);
  });

  it("reports the answer to a message sent to an idle background child as a follow-up", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ name: "Idle", task: "IDLE_TASK" });
        if (text.includes("Ask it"))
          return subagentCall("send", { name: "Idle", message: "IDLE_QUESTION" });
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const settle = async (count: number, what: string) => {
      await until(async () => (await reports(harness, parentConversation)).length === count, what);
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    };
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await settle(1, "the spawn's report");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);

    await f.manager.sendPrompt(f.parent.id, "Ask it");
    await settle(2, "the send's report");

    const header = `[session Idle (${child.id}) finished, no reply needed] `;
    expect(await reports(harness, parentConversation)).toEqual([
      `${header}ANSWER IDLE_TASK`,
      `${header}ANSWER IDLE_QUESTION`,
    ]);
    const childTrace = await readDurableTrace(harness, childConversation, "full");
    expect(childTrace.find((event) => event.text === "IDLE_QUESTION")?.origin).toMatchObject({
      sessionId: f.parent.id,
      intent: "message",
    });
    const parentTrace = await readDurableTrace(harness, parentConversation, "full");
    expect(parentTrace.filter((event) => event.origin).map((event) => event.text)).toEqual([
      "ANSWER IDLE_TASK",
      "ANSWER IDLE_QUESTION",
    ]);
  });

  it("stops a child once it answers; a restart leaves it stopped, and send and wait still reach it", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ name: "Idle", task: "IDLE_TASK" });
        if (text.includes("Ask it"))
          return subagentCall("send", { name: "Idle", message: "LATER_QUESTION" });
        if (text.includes("Wait for it")) return subagentCall("wait", { names: ["Idle"] });
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const parentConversation = conversationOf(f.storage, f.parent);
    const settle = async (count: number, what: string) => {
      const harness = await f.harness();
      await until(async () => (await reports(harness, parentConversation)).length === count, what);
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    };
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await settle(1, "the spawn's report");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);

    // One settle with nothing pending stops it. Of its conversation only the working-words
    // ticker is left, which the store fence may abort and the next attach starts again; no job
    // or reporter whose loss would drop an answer.
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child stopping");
    expect(f.manager.isActive(child.id)).toBe(false);
    expect(f.storage.getSession(child.id)?.launch?.autoStop).toBe(true);
    expect(await (await f.owner()).pendingWakers(childConversation)).toEqual([]);
    const childTasks = (await (await f.harness()).inspect(context)).tasks.filter(
      ({ record }) => record.conversationId === childConversation,
    );
    expect(childTasks.map(({ record }) => record.kind)).toEqual(["oppi.working-words"]);

    // A restart resumes the parent, not the stopped child.
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.parent.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    expect(restarted.isActive(f.parent.id)).toBe(true);
    expect(restarted.isActive(child.id)).toBe(false);
    expect(f.storage.getSession(child.id)?.status).toBe("stopped");

    // send attaches it again; its answer comes back once, and it stops again.
    await restarted.sendPrompt(f.parent.id, "Ask it");
    await settle(2, "the send's report");
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "stopping again");
    const header = `[session Idle (${child.id}) finished, no reply needed] `;
    expect(await reports(await f.harness(), parentConversation)).toEqual([
      `${header}ANSWER IDLE_TASK`,
      `${header}ANSWER LATER_QUESTION`,
    ]);
    expect(await userTexts(await f.harness(), childConversation)).toEqual([
      "IDLE_TASK",
      "LATER_QUESTION",
    ]);

    // wait on the stopped child returns its latest answer.
    await restarted.sendPrompt(f.parent.id, "Wait for it");
    const harness = await f.harness();
    await until(
      async () =>
        (await toolResults(harness, parentConversation)).some(
          (result) => result.text === "Idle: ANSWER LATER_QUESTION",
        ),
      "the wait",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    expect(await reports(harness, parentConversation)).toHaveLength(2);
  });

  it("tells the parent when a stopped child cannot start for its message", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ name: "Idle", task: "IDLE_TASK" });
        if (text.includes("Ask it"))
          return subagentCall("send", { name: "Idle", message: "LOST_QUESTION" });
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await until(async () => (await reports(harness, parentConversation)).length === 1, "report");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child stopping");

    // Its sandbox VM, say, does not boot any more.
    const start = f.manager.startSession.bind(f.manager);
    vi.spyOn(f.manager, "startSession").mockImplementation((sessionId, workspace) =>
      sessionId === child.id
        ? Promise.reject(new Error("VM did not boot"))
        : start(sessionId, workspace),
    );
    await f.manager.sendPrompt(f.parent.id, "Ask it");

    const failure = `[session Idle (${child.id}) failed: could not start: VM did not boot]`;
    await until(
      async () => (await userTexts(harness, parentConversation)).includes(failure),
      "the failure report",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    expect(
      (await userTexts(harness, parentConversation)).filter((text) => text === failure),
    ).toHaveLength(1);
    expect(await userTexts(harness, conversationOf(f.storage, child))).toEqual(["IDLE_TASK"]);
    expect(f.manager.isActive(child.id)).toBe(false);
  });

  it("returns the answer to a send from a wait right after it, not the previous answer", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ name: "Quick", task: "FIRST_TASK" });
        // Send, then wait, in one answer.
        if (text.includes("Ask and wait"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent", { action: "send", name: "Quick", message: "SECOND_Q" }),
              fauxToolCall("subagent", { action: "wait", names: ["Quick"] }),
            ],
            { stopReason: "toolUse" },
          );
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await until(async () => (await reports(harness, parentConversation)).length === 1, "report");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    // The child stopped after its answer; the send and the wait reach it all the same.
    const quick = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await until(() => f.storage.getSession(quick.id)?.status === "stopped", "the child stopping");

    await f.manager.sendPrompt(f.parent.id, "Ask and wait");
    await until(async () => (await toolResults(harness, parentConversation)).length === 3, "wait");
    expect((await toolResults(harness, parentConversation))[2]).toMatchObject({
      toolName: "subagent",
      text: "Quick: ANSWER SECOND_Q",
    });
    // Once everything settled, the parent read the answer once, as the wait result: the send's
    // reporter posted no report of it.
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    await until(
      async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
      "the reporters to end",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    expect(await reports(harness, parentConversation)).toEqual([
      `[session Quick (${child.id}) finished, no reply needed] ANSWER FIRST_TASK`,
    ]);
    expect(
      (await toolResults(harness, parentConversation)).filter((result) =>
        result.text.includes("ANSWER SECOND_Q"),
      ),
    ).toHaveLength(1);
    expect(
      (await userTexts(harness, conversationOf(f.storage, child))).filter(
        (text) => text === "SECOND_Q",
      ),
    ).toEqual(["SECOND_Q"]);
  });

  it("does not send again what a foreground spawn of a server before returned", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn it"))
          return spawnCall({ name: "Fg", task: "FG_TASK", wait: true });
        if (text.includes("Ask it"))
          return subagentCall("send", { name: "Fg", message: "LATER_QUESTION" });
        if (text.includes("Wait for it")) return subagentCall("wait", { names: ["Fg"] });
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const settle = async (what: string, done: () => Promise<boolean>) => {
      await until(done, what);
      await until(
        async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
        `${what}: the reporters to end`,
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    };
    // A server before recorded nothing of what a foreground spawn returned.
    const asBefore = () =>
      harness.commit(async (tx) => {
        delete (await tx.doc(Subagents, parentConversation)).children.Fg!.reported;
      }, context);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await settle("the spawn", async () =>
      (await toolResults(harness, parentConversation)).some(
        (result) => result.text === "ANSWER FG_TASK",
      ),
    );
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await asBefore();

    await f.manager.sendPrompt(f.parent.id, "Ask it");
    await settle(
      "the send's report",
      async () => (await reports(harness, parentConversation)).length > 0,
    );
    expect(await reports(harness, parentConversation)).toEqual([
      `[session Fg (${child.id}) finished, no reply needed] ANSWER LATER_QUESTION`,
    ]);

    await asBefore();
    await f.manager.sendPrompt(f.parent.id, "Wait for it");
    await settle("the wait", async () =>
      (await toolResults(harness, parentConversation)).some((result) =>
        result.text.startsWith("Fg: "),
      ),
    );
    expect(
      (await toolResults(harness, parentConversation)).map((result) => result.text).at(-1),
    ).toBe("Fg: ANSWER LATER_QUESTION");
  });

  it("keeps an answer of a multi-child wait that is aborted while another child works", async () => {
    const held = gate();
    let bStarted!: () => void;
    const bStarting = new Promise<void>((resolve) => (bStarted = resolve));
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn A")) return spawnCall({ name: "A", task: "A_TASK" });
        if (text.includes("Spawn B")) return spawnCall({ name: "B", task: "B_TASK" });
        if (text.includes("Ask both"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent", { action: "send", name: "A", message: "QA" }),
              fauxToolCall("subagent", { action: "send", name: "B", message: "QB" }),
              fauxToolCall("subagent", { action: "wait", names: ["A", "B"] }),
            ],
            { stopReason: "toolUse" },
          );
        if (text === "QB") {
          bStarted();
          await held.wait(signal);
        }
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const settle = async (count: number) => {
      await until(
        async () => (await reports(harness, parentConversation)).length === count,
        "report",
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    };
    await f.manager.sendPrompt(f.parent.id, "Spawn A");
    await settle(1);
    await f.manager.sendPrompt(f.parent.id, "Spawn B");
    await settle(2);
    const childA = f.storage.listSessions().find((session) => session.name === "A")!;

    await f.manager.sendPrompt(f.parent.id, "Ask both");
    await bStarting;
    // A answered QA and its report reached the parent's queue (the parent is busy in the round),
    // after the report of its task.
    const reportOfA = `oppi-report:${conversationOf(f.storage, childA)}:`;
    await until(
      () => requestIds(f.storage, f.dir, f.parent.id, reportOfA).length === 2,
      "A's report",
    );
    await new Promise((resolve) => setTimeout(resolve, 300));
    // Abort the wait call alone, while B still works; the parent's run goes on.
    const waitCall = (await harness.snapshot(LiveDoc, parentConversation, context))?.tools?.[2];
    expect(waitCall?.status).not.toBe("done");
    await harness.abortTask(waitCall!.taskId!, context);
    held.open();

    // The aborted wait returned no answer, so A's answer still reaches the parent, once.
    await settle(4);
    const childB = f.storage.listSessions().find((session) => session.name === "B")!;
    const header = (name: string, id: string) =>
      `[session ${name} (${id}) finished, no reply needed] `;
    expect((await reports(harness, parentConversation)).toSorted()).toEqual(
      [
        `${header("A", childA.id)}ANSWER A_TASK`,
        `${header("A", childA.id)}ANSWER QA`,
        `${header("B", childB.id)}ANSWER B_TASK`,
        `${header("B", childB.id)}ANSWER QB`,
      ].toSorted(),
    );
  });

  it("holds wait on a child idle while its own subagent works, and ends that wait with the parent's Stop", async () => {
    const held = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session Grand")) return fauxAssistantMessage("LEAD_DONE");
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("LEAD_WAITING");
        if (text.includes("Delegate lead"))
          return spawnCall({ name: "Lead", task: "LEAD_TASK", allowNestedDelegation: true });
        if (text.includes("Wait for Lead")) return subagentCall("wait", { names: ["Lead"] });
        if (text.includes("LEAD_TASK")) return spawnCall({ name: "Grand", task: "GRAND_TASK" });
        if (text.includes("GRAND_TASK")) {
          await held.wait(signal);
          return fauxAssistantMessage("GRAND_DONE");
        }
        return fauxAssistantMessage("OTHER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Delegate lead");
    await until(
      () => f.storage.listSessions().some((session) => session.name === "Grand"),
      "Grand's session",
    );
    const lead = f.storage.listSessions().find((session) => session.name === "Lead")!;
    const leadConversation = conversationOf(f.storage, lead);
    // Lead answered and is idle; its only pending waker is its reporter of Grand, still working.
    await until(
      async () =>
        (await harness.snapshot(LiveDoc, leadConversation, context))?.run === undefined &&
        (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
      "Lead and the parent idle",
    );
    expect(await (await f.owner()).pendingWakers(leadConversation)).toHaveLength(1);
    // Grand ends on its own, so Lead's answer meanwhile is interim and held.
    expect(await reports(harness, parentConversation)).toEqual([]);

    await f.manager.sendPrompt(f.parent.id, "Wait for Lead");
    const slot = async () =>
      (await harness.snapshot(LiveDoc, parentConversation, context))?.tools?.find(
        (candidate) => candidate.name === "subagent",
      );
    // Parked until Lead changes, with no process.
    await until(async () => (await slot())?.status === "sleeping", "the wait call parked");
    await new Promise((resolve) => setTimeout(resolve, 500));
    expect((await slot())?.status).toBe("sleeping");
    expect(await toolResults(harness, parentConversation)).toHaveLength(1);
    // Deciding that Lead waits on its own subagent wrote nothing for jobs it never started.
    expect(await harness.snapshot(DurableJobs, leadConversation, context)).toBeUndefined();

    await f.manager.sendAbort(f.parent.id);
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    // The parent is idle while Grand still works; the aborted wait returned no answer of Lead.
    expect(await (await f.owner()).pendingWakers(leadConversation)).toHaveLength(1);
    expect(
      (await toolResults(harness, parentConversation)).filter((result) =>
        result.text.includes("LEAD_"),
      ),
    ).toEqual([]);

    // Grand's answer wakes Lead, whose answers then reach the parent as its one report.
    held.open();
    await until(
      async () => (await reports(harness, parentConversation)).length === 1,
      "Lead's report after Grand",
    );
    expect(await reports(harness, parentConversation)).toEqual([
      `[session Lead (${lead.id}) finished, no reply needed; 2 answers, oldest first] ` +
        "LEAD_WAITING\n\n---\n\nLEAD_DONE",
    ]);
  });

  describe("a child that answers while its background job runs", () => {
    /**
     * Builder's model: on its task it starts `command()` as a job (with `start`'s extra
     * arguments), ends that turn (once `turn` resolves), then answers on its receipt (`receipt`).
     * The parent calls `wait` once `beforeWait` resolves.
     */
    const jobModel = (
      command: () => string,
      turn?: Promise<void>,
      start: Record<string, unknown> = {},
      receipt = () => fauxAssistantMessage("BUILD_DONE"),
      beforeWait?: Promise<void>,
    ) =>
      model(async ({ last, text }) => {
        if (text.includes("DIRECT_QUESTION")) return fauxAssistantMessage("DIRECT_ANSWER");
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (text.includes("Break Builder"))
          return subagentCall("send", { name: "Builder", message: "FAIL_ME" });
        if (last.role === "user" && text.includes("FAIL_ME"))
          return fauxAssistantMessage("", { stopReason: "error", errorMessage: "provider down" });
        if (last.role === "toolResult" && last.toolName === "background_job") {
          await turn;
          return fauxAssistantMessage("WAITING_ON_JOB");
        }
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate")) return spawnCall({ name: "Builder", task: "BUILD_TASK" });
        if (text.includes("Build in the foreground"))
          return spawnCall({ name: "Builder", task: "BUILD_TASK", wait: true });
        if (text.includes("Wait for Builder")) {
          await beforeWait;
          return subagentCall("wait", { names: ["Builder"] });
        }
        if (text.includes("List them")) return subagentCall("list");
        if (text.includes("BUILD_TASK"))
          return toolCall("background_job", { action: "start", command: command(), ...start });
        // The job's receipt, finished or interrupted.
        if (text.includes("Background job bash-1")) return receipt();
        return fauxAssistantMessage("OTHER");
      });
    /** A job command that runs until the gate file exists. */
    const gated = (gatePath: string) =>
      `for i in $(seq 1 400); do [ -f '${gatePath}' ] && break; sleep 0.05; done; echo JOB_OUTPUT`;

    async function jobFixture() {
      let command = "";
      const f = await fixture(jobModel(() => command));
      const gatePath = join(f.dir, "job-gate");
      command = gated(gatePath);
      await f.manager.startSession(f.parent.id, f.workspace);
      await f.manager.sendPrompt(f.parent.id, "Delegate the build");
      const parentConversation = conversationOf(f.storage, f.parent);
      const harness = await f.harness();
      await until(
        async () => (await reports(harness, parentConversation)).length === 1,
        "the first report",
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
      const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
      return { f, child, parentConversation, open: () => writeFileSync(gatePath, "") };
    }

    /** Waits for both reports and for the parent to let go of the child, then checks them. */
    async function expectTwoReports(
      f: Fixture,
      child: Session,
      parentConversation: ConversationId,
    ): Promise<void> {
      const harness = await f.harness();
      await until(
        async () => (await reports(harness, parentConversation)).length >= 2,
        "the report after the job",
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
      // Nothing of the child holds the parent awake any more.
      await until(
        async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
        "the parent's reporter to end",
      );
      const header = `[session Builder (${child.id}) finished, no reply needed] `;
      expect(await reports(harness, parentConversation)).toEqual([
        `${header}WAITING_ON_JOB`,
        `${header}BUILD_DONE`,
      ]);
      expect(requestIds(f.storage, f.dir, f.parent.id, "oppi-report:")).toHaveLength(2);
    }

    it("reports its answer after the job's receipt turn, once, and stops only after that turn", async () => {
      const { f, child, parentConversation, open } = await jobFixture();
      // The parent's reporter waits on the child's job, so the parent's idle timeout holds.
      expect(await (await f.owner()).hasPendingWake(parentConversation)).toBe(true);
      // The child settled with its job running: it stays attached for the receipt. Decide again
      // as a settle does, and watch that decision end at its wake check.
      const internals = f.manager as unknown as {
        active: Map<string, { sdkBackend: { hasPendingWake(): Promise<boolean> } }>;
        lifecycleCoordinator: { handleSessionSettled(key: string): void };
        autoStopSession(sessionId: string, guard: unknown): Promise<boolean>;
      };
      expect(f.manager.isActive(child.id)).toBe(true);
      // `oppi session wait` reads this through the events snapshot: the child is not settled.
      expect(await f.manager.awaitsNextTurn(child.id)).toBe(true);
      const wake = vi.spyOn(internals.active.get(child.id)!.sdkBackend, "hasPendingWake");
      const autoStop = vi.spyOn(internals, "autoStopSession");
      internals.lifecycleCoordinator.handleSessionSettled(child.id);
      expect(wake).toHaveBeenCalledOnce();
      // The decision awaited this promise first, so it has returned once the test sees it.
      expect(await wake.mock.results[0]!.value).toBe(true);
      expect(autoStop).not.toHaveBeenCalled();
      expect(f.manager.isActive(child.id)).toBe(true);
      expect(f.storage.getSession(child.id)?.status).toBe("ready");
      autoStop.mockRestore();

      open();
      await expectTwoReports(f, child, parentConversation);
      await until(
        () => f.storage.getSession(child.id)?.status === "stopped",
        "the child stopping after its receipt turn",
      );
      expect(f.manager.isActive(child.id)).toBe(false);
    });

    /**
     * `text` is `answer` and then a note that names the job still running, which it still is.
     */
    const expectAnswerNamingRunningJob = async (
      f: Fixture,
      child: Session,
      text: string,
      answer: string,
    ) => {
      expect(text.startsWith(`${answer}\n\n`)).toBe(true);
      expect(text.slice(answer.length)).toContain("bash-1");
      const harness = await f.harness();
      expect(
        (await harness.snapshot(DurableJobs, conversationOf(f.storage, child), context))?.jobs,
      ).toMatchObject([{ id: "bash-1", status: "running" }]);
    };

    it("returns the child's answer from wait with a note while only its job runs, and the job's end still wakes it", async () => {
      const { f, child, parentConversation, open } = await jobFixture();
      const harness = await f.harness();
      const childConversation = conversationOf(f.storage, child);
      await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
      await until(
        async () => (await toolResults(harness, parentConversation)).length === 2,
        "the wait result",
      );
      const waited = (await toolResults(harness, parentConversation))[1]!;
      expect(waited.toolName).toBe("subagent");
      expect(waited.isError).toBeFalsy();
      await expectAnswerNamingRunningJob(f, child, waited.text, "Builder: WAITING_ON_JOB");
      // The child still waits on its job.
      expect(await (await f.owner()).pendingWakers(childConversation)).toHaveLength(1);

      // Its end wakes the child, whose answer arrives as a report.
      open();
      await expectTwoReports(f, child, parentConversation);
    });

    it("holds wait while the child is busy in a turn, even with its job running, and returns once it ends that turn", async () => {
      let command = "";
      const turn = gate();
      const f = await fixture(jobModel(() => command, turn.wait()));
      const gatePath = join(f.dir, "job-gate");
      command = gated(gatePath);
      await f.manager.startSession(f.parent.id, f.workspace);
      const harness = await f.harness();
      const parentConversation = conversationOf(f.storage, f.parent);
      await f.manager.sendPrompt(f.parent.id, "Delegate the build");
      await until(() => f.storage.listSessions().length === 2, "the child session");
      const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
      const childConversation = conversationOf(f.storage, child);
      // The child started its job and is still in that turn.
      await until(
        async () =>
          (await harness.snapshot(DurableJobs, childConversation, context))?.jobs[0]?.status ===
          "running",
        "the child's job",
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

      await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
      const slot = async () =>
        (await harness.snapshot(LiveDoc, parentConversation, context))?.tools?.find(
          (candidate) => candidate.name === "subagent",
        );
      await until(async () => (await slot())?.status === "sleeping", "the wait call parked");
      await new Promise((resolve) => setTimeout(resolve, 500));
      expect((await slot())?.status).toBe("sleeping");
      expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();
      expect(await toolResults(harness, parentConversation)).toHaveLength(1);

      turn.open();
      await until(
        async () => (await toolResults(harness, parentConversation)).length === 2,
        "the wait result",
      );
      await expectAnswerNamingRunningJob(
        f,
        child,
        (await toolResults(harness, parentConversation))[1]!.text,
        "Builder: WAITING_ON_JOB",
      );

      // wait took that answer, so only the answer after the job's receipt is reported.
      writeFileSync(gatePath, "");
      await until(
        async () => (await reports(harness, parentConversation)).length === 1,
        "the report after the job",
      );
      expect(await reports(harness, parentConversation)).toEqual([
        `[session Builder (${child.id}) finished, no reply needed] BUILD_DONE`,
      ]);
    });

    it("returns the child's answer from spawn with wait with a note while only its job runs; a later wait returns its answer after the job", async () => {
      let command = "";
      const f = await fixture(jobModel(() => command));
      const gatePath = join(f.dir, "job-gate");
      command = gated(gatePath);
      await f.manager.startSession(f.parent.id, f.workspace);
      await f.manager.sendPrompt(f.parent.id, "Build in the foreground");
      const harness = await f.harness();
      const parentConversation = conversationOf(f.storage, f.parent);
      await until(
        async () => (await toolResults(harness, parentConversation)).length === 1,
        "the spawn result",
      );
      const spawned = (await toolResults(harness, parentConversation))[0]!;
      expect(spawned.toolName).toBe("subagent");
      const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
      await expectAnswerNamingRunningJob(f, child, spawned.text, "WAITING_ON_JOB");
      const childConversation = conversationOf(f.storage, child);
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

      writeFileSync(gatePath, "");
      await until(
        async () =>
          (await harness.snapshot(DurableJobs, childConversation, context))?.jobs[0]?.status !==
          "running",
        "the job's end",
      );
      await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
      await until(
        async () => (await toolResults(harness, parentConversation)).length === 2,
        "the wait result",
      );
      expect((await toolResults(harness, parentConversation))[1]).toMatchObject({
        toolName: "subagent",
        text: "Builder: BUILD_DONE",
      });
    });

    it("shows the child as working in its pill and list while its job runs, and done after", async () => {
      const { f, child, parentConversation, open } = await jobFixture();
      const harness = await f.harness();
      const rows = async () => pillRowsOf(harness, parentConversation);
      const row = async () => (await rows())[0];

      // It says which job it waits on.
      await until(
        async () => String((await row())?.activity).startsWith("Waiting on a background job: "),
        "the waiting row",
      );
      expect(await row()).toMatchObject({ state: "running" });
      expect(rowDetail((await row())!)).toBe("faux-1");
      expect(widgetChrome(await rows()).subtitle).toBe("1 working");
      await f.manager.sendPrompt(f.parent.id, "List them");
      await until(
        async () => (await toolResults(harness, parentConversation)).length === 2,
        "the list result",
      );
      expect((await toolResults(harness, parentConversation))[1]?.text).toContain(
        "Builder | waiting on background work |",
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

      open();
      await until(async () => !pillShown(await rows()), "done: the pill goes away");
      await expectTwoReports(f, child, parentConversation);
    });

    it("shows the child as working in a pill whose watcher starts while the parent has no execution env", async () => {
      const { f, child, parentConversation, open } = await jobFixture();
      const harness = await f.harness();
      const rows = async () => pillRowsOf(harness, parentConversation);
      const row = async () => (await rows())[0];
      const waiting = async () => String((await row())?.activity).startsWith("Waiting on");
      await until(waiting, "the waiting row");
      // A sandbox parent with no VM attached: the server refuses to build its env. The pill's
      // rows are cleared so the new watcher's first pass is what it shows.
      const setRuntime = (kind: "host" | "sandbox") =>
        harness.commit(async (tx) => {
          (await tx.doc(DurableRuntime, parentConversation)).kind = kind;
        }, context);
      await setRuntime("sandbox");
      const retired = (await harness.snapshot(Subagents, parentConversation, context))?.widget;
      await harness.abortTask(retired!, context);
      await harness.waitForTask(retired!, context);
      const host = await f.owner();
      await harness.commit(async (tx) => {
        (await tx.doc(SubagentPill, parentConversation)).rows = [];
        await ensureSubagentWidget(
          tx,
          parentConversation,
          host.runtime.installedTask(SUBAGENT_WIDGET_TASK),
        );
      }, context);

      await until(async () => (await row()) !== undefined, "the new watcher's row");
      expect(await row()).toMatchObject({ state: "running" });
      expect(await waiting()).toBe(true);

      // The parent's follower needs its env again after the job.
      await setRuntime("host");
      open();
      await until(async () => !pillShown(await rows()), "done: the pill goes away");
      await expectTwoReports(f, child, parentConversation);
    });

    it("reports its answer once when a restart interrupts the job its parked follower waits on", async () => {
      const { f, child, parentConversation } = await jobFixture();
      // The parent's reporter follows the child with no process while the job runs.
      const harness = await f.harness();
      await until(async () => {
        const follower = (await harness.snapshot(Subagents, parentConversation, context))?.children
          .Builder?.follower;
        return (
          follower !== undefined &&
          (await harness.getTask(follower, context))?.state.status === "sleeping"
        );
      }, "the follower parked");

      recordLiveSessionsForRestart(f.storage, [
        f.manager.getActiveSession(f.parent.id)!,
        f.manager.getActiveSession(child.id)!,
      ]);
      await f.manager.close();
      managers.splice(managers.indexOf(f.manager), 1);
      const restarted = new SessionManager(new Storage(f.dir));
      managers.push(restarted);
      await restarted.resumeDurableSessions();

      await expectTwoReports(f, child, parentConversation);
    });

    it("keeps following its child after a long run of crashes", async () => {
      const { f, child, parentConversation } = await jobFixture();
      // Cut off by 9 crashes in a row while it waited; pi-durable's default would park it at 5.
      await restartWithFollower(f, [child], parentConversation, "$.restarts", 9);
      await expectTwoReports(f, child, parentConversation);
    });

    it("ends a wait on a child busy in its receipt turn with the parent's Stop, and leaves nothing waiting on the child", async () => {
      const receiptTurn = gate();
      let command = "";
      const f = await fixture(
        model(async ({ last, text, signal }) => {
          if (text.includes("[session")) return fauxAssistantMessage("NOTED");
          if (last.role === "toolResult" && last.toolName === "background_job")
            return fauxAssistantMessage("WAITING_ON_JOB");
          if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
          if (text.includes("Delegate")) return spawnCall({ name: "Builder", task: "BUILD_TASK" });
          if (text.includes("Wait for Builder"))
            return subagentCall("wait", { names: ["Builder"] });
          if (text.includes("BUILD_TASK"))
            return toolCall("background_job", { action: "start", command });
          // The job's receipt: the child's turn that the parent's wait then finds it in.
          if (text.includes("Background job bash-1")) {
            await receiptTurn.wait(signal);
            return fauxAssistantMessage("BUILD_DONE");
          }
          return fauxAssistantMessage("OTHER");
        }),
      );
      command = gated(join(f.dir, "job-gate"));
      await f.manager.startSession(f.parent.id, f.workspace);
      await f.manager.sendPrompt(f.parent.id, "Delegate the build");
      const parentConversation = conversationOf(f.storage, f.parent);
      const harness = await f.harness();
      await until(
        async () => (await reports(harness, parentConversation)).length === 1,
        "the first report",
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
      const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
      const childConversation = conversationOf(f.storage, child);
      // The job ends and its receipt starts a turn of the child that stays open.
      writeFileSync(join(f.dir, "job-gate"), "");
      await until(
        async () =>
          (await harness.snapshot(LiveDoc, childConversation, context))?.run !== undefined,
        "the child's receipt turn",
      );

      await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
      // The wait parks until the child's turn ends, registered with the pill's watcher.
      await until(
        async () => (await subagentSlot(harness, parentConversation))?.status === "sleeping",
        "the wait parked on the child",
      );
      const waitTask = (await subagentSlot(harness, parentConversation))!.taskId!;
      const registered = async () =>
        (
          (await harness.snapshot(Subagents, parentConversation, context))?.followers?.[
            String(childConversation)
          ] ?? []
        ).some((entry) => entry.task === waitTask);
      expect(await registered()).toBe(true);
      await f.manager.sendAbort(f.parent.id);
      // Stop does not cascade to a background child, whose turn goes on: the parent's Stop must
      // not wait for it, and it ends the parked wait.
      const idle = (await harness.conversation(parentConversation, context))!.waitForIdle(context);
      const outcome = await Promise.race([
        idle.then(() => "idle"),
        new Promise<string>((resolve) => setTimeout(() => resolve("still waiting"), 5_000)),
      ]);
      expect(outcome).toBe("idle");
      expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();
      expect((await harness.getTask(waitTask, context))?.state.status).toBe("terminal");
      expect(
        (await toolResults(harness, parentConversation)).filter((result) =>
          result.text.includes("BUILD_"),
        ),
      ).toEqual([]);

      // The child's turn is unaffected; its answer reaches the parent as a report, and the turn's
      // end drops the ended wait's registration.
      receiptTurn.open();
      await until(
        async () => (await reports(harness, parentConversation)).length === 2,
        "the report after the receipt turn",
      );
      await until(async () => !(await registered()), "the ended wait's registration dropped");
    });

    it("lets the parent idle when its follower cannot run", async () => {
      const { f, child, parentConversation, open } = await jobFixture();
      // Stored by a newer Oppi than this one: no installed definition takes it.
      const follower = await restartWithFollower(f, [child], parentConversation, "$.version", 99);
      const harness = await f.harness();
      const inspected = async () =>
        (await harness.inspect(context)).tasks.find(({ record }) => record.id === follower)?.state;
      // Parked, it runs nothing until the child changes; the job's end wakes it, and then no
      // definition can run it.
      open();
      await until(async () => (await inspected())?.kind === "blocked", "the follower woken");
      expect(await inspected()).toMatchObject({ kind: "blocked", reason: "task_too_old" });
      // A blocked task never ends by itself, so it must not hold the parent's idle timeout.
      expect(await (await f.owner()).hasPendingWake(parentConversation)).toBe(false);
    });

    describe("with a job that ends on its own", () => {
      /**
       * Builder starts a gated job with a timeout and ends its turn, idle while it runs; it
       * answers the job's receipt with `receipt`. The parent calls `wait` once `beforeWait`
       * resolves.
       */
      async function timedJobFixture(
        receipt?: () => ReturnType<typeof fauxAssistantMessage>,
        beforeWait?: Promise<void>,
      ) {
        let command = "";
        const f = await fixture(
          jobModel(() => command, undefined, { timeout: 600 }, receipt, beforeWait),
        );
        const gatePath = join(f.dir, "job-gate");
        command = gated(gatePath);
        await f.manager.startSession(f.parent.id, f.workspace);
        await f.manager.sendPrompt(f.parent.id, "Delegate the build");
        const harness = await f.harness();
        const parentConversation = conversationOf(f.storage, f.parent);
        await until(() => f.storage.listSessions().length === 2, "the child session");
        const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
        const childConversation = conversationOf(f.storage, child);
        await until(async () => {
          const newest = (
            await (await harness.conversation(childConversation, context))!.entries(
              {},
              1,
              undefined,
              context,
            )
          ).items[0]?.model?.[0];
          return (
            newest?.role === "assistant" &&
            textOf(newest) === "WAITING_ON_JOB" &&
            (await harness.snapshot(LiveDoc, childConversation, context))?.run === undefined
          );
        }, "the child idle after its job's start");
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
        return { f, harness, child, parentConversation, childConversation, gatePath };
      }

      it("holds the answer it gives while the job runs and reports it in full with its answer after", async () => {
        const { f, harness, child, parentConversation, childConversation, gatePath } =
          await timedJobFixture();
        // Idle with its job running: its answer is held.
        expect(
          (await harness.snapshot(DurableJobs, childConversation, context))?.jobs,
        ).toMatchObject([{ id: "bash-1", status: "running", timeout: 600 }]);
        await new Promise((resolve) => setTimeout(resolve, 500));
        expect(await reports(harness, parentConversation)).toEqual([]);

        writeFileSync(gatePath, "");
        await until(
          async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
          "the parent's reporter to end",
        );
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
        // The held answer may be the child's final one: its text is in the one report.
        expect(await reports(harness, parentConversation)).toEqual([
          `[session Builder (${child.id}) finished, no reply needed; 2 answers, oldest first] ` +
            "WAITING_ON_JOB\n\n---\n\nBUILD_DONE",
        ]);
        expect(requestIds(f.storage, f.dir, f.parent.id, "oppi-report:")).toHaveLength(1);
      });

      it("reports once after the run its job's result starts as its answering run ends", async () => {
        const turn = gate();
        const f = await fixture(jobModel(() => "echo JOB_OUTPUT", turn.wait(), { timeout: 600 }));
        await f.manager.startSession(f.parent.id, f.workspace);
        await f.manager.sendPrompt(f.parent.id, "Delegate the build");
        const harness = await f.harness();
        const parentConversation = conversationOf(f.storage, f.parent);
        await until(() => f.storage.listSessions().length === 2, "the child session");
        const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
        const childConversation = conversationOf(f.storage, child);
        // The job ends while the child is still in the turn that started it: its result waits in
        // the child's inbox and starts the next run as that turn's answer ends it.
        await until(
          async () =>
            ((await harness.snapshot(InboxDoc, childConversation, context))?.items.length ?? 0) > 0,
          "the job's result queued",
        );
        turn.open();
        await until(
          async () => (await reports(harness, parentConversation)).length > 0,
          "the report",
        );
        await until(
          async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
          "the parent's reporter to end",
        );
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
        expect(await reports(harness, parentConversation)).toEqual([
          `[session Builder (${child.id}) finished, no reply needed; 2 answers, oldest first] ` +
            "WAITING_ON_JOB\n\n---\n\nBUILD_DONE",
        ]);
      });

      it("reports the held answer with the failure of the run on the job's receipt", async () => {
        const { f, harness, child, parentConversation, gatePath } = await timedJobFixture(() =>
          fauxAssistantMessage("", { stopReason: "error", errorMessage: "provider down" }),
        );
        writeFileSync(gatePath, "");
        await until(
          async () => (await reports(harness, parentConversation)).length === 1,
          "the report after the failed receipt run",
        );
        await until(
          async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
          "the parent's reporter to end",
        );
        expect(await reports(harness, parentConversation)).toEqual([
          `[session Builder (${child.id}) finished, no reply needed] WAITING_ON_JOB\n\n` +
            `[session Builder (${child.id}) failed: provider down]`,
        ]);
      });

      it("returns that failure from a wait that withdraws its report", async () => {
        const parentTurn = gate();
        const { f, harness, child, parentConversation, gatePath } = await timedJobFixture(
          () => fauxAssistantMessage("", { stopReason: "error", errorMessage: "provider down" }),
          parentTurn.wait(),
        );
        // The parent is busy deciding to wait while the child's report queues behind it.
        await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
        writeFileSync(gatePath, "");
        await until(
          async () =>
            ((await harness.snapshot(InboxDoc, parentConversation, context))?.items.length ?? 0) >
            0,
          "the report queued in the parent",
        );
        parentTurn.open();
        await until(
          async () => (await toolResults(harness, parentConversation)).length === 2,
          "the wait result",
        );
        expect((await toolResults(harness, parentConversation))[1]!.text).toBe(
          `Builder: WAITING_ON_JOB\n\n[session Builder (${child.id}) failed: provider down]`,
        );
        await until(
          async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
          "the parent's reporter to end",
        );
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
        expect(await reports(harness, parentConversation)).toEqual([]);
      });

      it("keeps a worktree line a child without a worktree ends its withdrawn answer with", async () => {
        const parentTurn = gate();
        const { f, harness, parentConversation, gatePath } = await timedJobFixture(
          () => fauxAssistantMessage("BUILD_DONE\n\n[worktree: x]"),
          parentTurn.wait(),
        );
        await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
        writeFileSync(gatePath, "");
        await until(
          async () =>
            ((await harness.snapshot(InboxDoc, parentConversation, context))?.items.length ?? 0) >
            0,
          "the report queued in the parent",
        );
        parentTurn.open();
        await until(
          async () => (await toolResults(harness, parentConversation)).length === 2,
          "the wait result",
        );
        expect((await toolResults(harness, parentConversation))[1]!.text).toBe(
          "Builder: WAITING_ON_JOB\n\n---\n\nBUILD_DONE\n\n[worktree: x]",
        );
        await until(
          async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
          "the parent's reporter to end",
        );
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
        expect(await reports(harness, parentConversation)).toEqual([]);
      });

      it("returns every answer the parent has not read from wait, oldest first", async () => {
        const { f, harness, child, parentConversation, childConversation, gatePath } =
          await timedJobFixture();
        // A second answer while the job still runs, to a message the parent did not send.
        await f.manager.sendPrompt(child.id, "DIRECT_QUESTION");
        await until(
          async () =>
            (await harness.snapshot(LiveDoc, childConversation, context))?.run === undefined &&
            (await userTexts(harness, childConversation)).includes("DIRECT_QUESTION"),
          "the child's direct answer",
        );
        expect(await reports(harness, parentConversation)).toEqual([]);

        await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
        await until(
          async () => (await toolResults(harness, parentConversation)).length === 2,
          "the wait result",
        );
        await expectAnswerNamingRunningJob(
          f,
          child,
          (await toolResults(harness, parentConversation))[1]!.text,
          "Builder: WAITING_ON_JOB\n\n---\n\nDIRECT_ANSWER",
        );
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

        // wait took both, so the report after the job carries only the answer after it.
        writeFileSync(gatePath, "");
        await until(
          async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
          "the parent's reporter to end",
        );
        expect(await reports(harness, parentConversation)).toEqual([
          `[session Builder (${child.id}) finished, no reply needed] BUILD_DONE`,
        ]);
      });

      it("still returns the held answer from wait at once, with its note, and reports only the answer after", async () => {
        const { f, harness, child, parentConversation, gatePath } = await timedJobFixture();
        await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
        await until(
          async () => (await toolResults(harness, parentConversation)).length === 2,
          "the wait result",
        );
        await expectAnswerNamingRunningJob(
          f,
          child,
          (await toolResults(harness, parentConversation))[1]!.text,
          "Builder: WAITING_ON_JOB",
        );
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

        writeFileSync(gatePath, "");
        await until(
          async () => (await reports(harness, parentConversation)).length === 1,
          "the report after the job",
        );
        // wait took the held answer, so the report counts none.
        expect(await reports(harness, parentConversation)).toEqual([
          `[session Builder (${child.id}) finished, no reply needed] BUILD_DONE`,
        ]);
      });

      it("reports a failed run at once while the job still runs", async () => {
        const { f, harness, child, parentConversation, childConversation, gatePath } =
          await timedJobFixture();
        await f.manager.sendPrompt(f.parent.id, "Break Builder");
        const failed = `[session Builder (${child.id}) failed: `;
        await until(
          async () =>
            (await userTexts(harness, parentConversation)).some((text) => text.includes(failed)),
          "the failure report",
        );
        expect(
          (await harness.snapshot(DurableJobs, childConversation, context))?.jobs[0]?.status,
        ).toBe("running");
        // The answer held before the failure goes with it.
        const [report, ...more] = await reports(harness, parentConversation);
        expect(more).toEqual([]);
        const start = `[session Builder (${child.id}) finished, no reply needed] WAITING_ON_JOB\n\n${failed}`;
        expect(report?.slice(0, start.length)).toBe(start);
        writeFileSync(gatePath, "");
      });
    });
  });

  /**
   * Restart the server with the parent's follower of Builder stored with `value` at `path` of
   * its task record. Returns the follower's id.
   */
  async function restartWithFollower(
    f: Fixture,
    children: Session[],
    parentConversation: ConversationId,
    path: string,
    value: number,
  ): Promise<TaskId> {
    const harness = await f.harness();
    const followerOf = async () =>
      (await harness.snapshot(Subagents, parentConversation, context))?.children.Builder?.follower;
    // A reporter becomes the follower in its first follow round.
    await until(async () => (await followerOf()) !== undefined, "the follower");
    const follower = (await followerOf())!;
    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.parent.id)!,
      ...children.map((child) => f.manager.getActiveSession(child.id)!),
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const storeId = f.storage.getSession(f.parent.id)!.serverDurable!.storeId!;
    const db = new DatabaseSync(durableStoreSqlitePath(f.dir, storeId));
    try {
      db.prepare("UPDATE tasks SET record = json_set(record, ?, ?) WHERE id = ?").run(
        path,
        value,
        follower,
      );
    } finally {
      db.close();
    }
    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    return follower;
  }

  it("leads a child's row with the icon of the saved Agent it was spawned as", async () => {
    const gateOpen = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent", {
                action: "spawn",
                name: "Fox",
                task: "CHILD_TASK fox",
                agent: "Fox",
              }),
              fauxToolCall("subagent", {
                action: "spawn",
                name: "Plain",
                task: "CHILD_TASK plain",
              }),
            ],
            { stopReason: "toolUse" },
          );
        await gateOpen.wait(signal);
        return fauxAssistantMessage("CHILD_OK");
      }),
    );
    f.storage
      .getAgentDefinitionStore()
      .createAgent({ name: "Fox", icon: { kind: "emoji", value: "\u{1F98A}" } });
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate both");
    const harness = await f.harness();
    const rows = async () => pillRowsOf(harness, conversationOf(f.storage, f.parent));
    await until(async () => (await rows()).length === 2, "both children");
    const byTitle = async (title: string) => (await rows()).find((row) => row.title === title);
    // The name alone is the title; the Agent's icon is its own field, which the page leads with.
    expect((await byTitle("Fox"))?.icon).toEqual({ kind: "emoji", value: "\u{1F98A}" });
    expect((await byTitle("Plain"))?.icon).toBeUndefined();
    const page = drawnPage(await rows());
    const items = page.sections.flatMap((section) => section.rows);
    expect(items.find((row) => row.kind === "item" && row.title === "Fox")).toMatchObject({
      symbol: "person",
      icon: { kind: "emoji", value: "\u{1F98A}" },
    });
    gateOpen.open();
  });

  it("spawns a saved Agent as its AgentChange: model, tools, replaced instructions without project context", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Review it"))
          return spawnCall({ name: "Rev", task: "REVIEW_TASK", agent: "Reviewer", wait: true });
        if (text.includes("Fence it"))
          return spawnCall({ name: "Fence", task: "T", agent: "Fenced", wait: true });
        if (text.includes("List them")) return subagentCall("list");
        return fauxAssistantMessage("REVIEWED");
      }),
    );
    writeFileSync(join(f.dir, "AGENTS.md"), "PROJECT_RULES_MARKER");
    const agents = f.storage.getAgentDefinitionStore();
    const reviewer = agents.createAgent({
      name: "Reviewer",
      instructions: { mode: "replace", text: "REVIEWER_PROMPT" },
      sessionDefaults: { model: "faux/faux-2", thinkingLevel: "high" },
      capabilities: { tools: ["read", "bash"], ask: true, plugins: [], mcp: {} },
    });
    agents.createAgent({
      name: "Fenced",
      launchConstraints: { allowedWorkspaceIds: ["elsewhere"] },
    });
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    let results = 0;
    const call = async (prompt: string): Promise<ToolResult> => {
      await f.manager.sendPrompt(f.parent.id, prompt);
      results += 1;
      await until(
        async () =>
          (await toolResults(harness, parentConversation)).length === results &&
          (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
        prompt,
      );
      return (await toolResults(harness, parentConversation))[results - 1]!;
    };

    expect(await call("Review it")).toMatchObject({ text: "REVIEWED" });
    const child = f.storage.listSessions().find((session) => session.name === "Rev")!;
    const childConversation = conversationOf(f.storage, child);
    const stored = await harness.snapshot(AgentDoc, childConversation, context);
    expect(stored).toMatchObject({
      model: { provider: "faux", modelId: "faux-2" },
      thinkingLevel: "high",
    });
    // The read-only tier's tools, plus the `ask` toggle; never a writer.
    expect(stored?.tools).toEqual(expect.arrayContaining(["read", "ask"]));
    expect(stored?.tools).not.toContain("write");
    expect(stored?.tools).not.toContain("edit");
    expect(await harness.snapshot(BasePromptDoc, childConversation, context)).toEqual({
      preamble: "REVIEWER_PROMPT",
    });
    expect(await harness.snapshot(OppiAgentDoc, childConversation, context)).toMatchObject({
      agent: { id: reviewer.id, version: 1, name: "Reviewer", icon: { kind: "default" } },
      spawn: false,
      grant: false,
      replacePrompt: true,
    });
    // Both read the project's AGENTS.md: prompt text is not a context switch, only
    // `context.contextFiles` is (the reviewer's replaced prompt no longer hides it).
    expect(
      (await harness.snapshot(ProjectContextDoc, parentConversation, context))?.projectContext,
    ).toContain("PROJECT_RULES_MARKER");
    expect(
      (await harness.snapshot(ProjectContextDoc, childConversation, context))?.projectContext,
    ).toContain("PROJECT_RULES_MARKER");
    // A launch records the model; its capabilities compile in the session, not on the row.
    expect(child.launch).toMatchObject({
      agentId: reviewer.id,
      agentVersion: 1,
      model: "faux/faux-2",
    });

    const fenced = await call("Fence it");
    expect(fenced).toMatchObject({ isError: true });
    expect(fenced.text).toContain("Start it as a top-level session instead");
    expect(
      f.storage
        .listSessions()
        .map((session) => session.name)
        .sort(),
    ).toEqual(["Parent", "Rev"]);
    expect((await call("List them")).text).toBe(
      `Rev | idle | agent: Reviewer | model: faux/faux-2 | session: ${child.id}`,
    );
  });

  it("refuses a spawn whose model is not in the catalog, naming close matches; accepts an alias", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Retired"))
          return spawnCall({ name: "Old", task: "T", model: "faux/faux-2", wait: true });
        if (text.includes("Typo"))
          return spawnCall({ name: "Typo", task: "T", model: "faux/fuax-1", wait: true });
        if (text.includes("Alias"))
          return spawnCall({ name: "Alias", task: "T", model: "faux-1:low", wait: true });
        return fauxAssistantMessage("CHILD_DONE");
      }),
    );
    // The catalog is Pi's enabled models: faux-2 stays in the registry, as a retired model does.
    vi.mocked(SettingsManager.create).mockImplementation(() =>
      SettingsManager.inMemory({
        defaultProvider: "faux",
        defaultModel: "faux-1",
        enabledModels: ["faux/faux-1"],
        compaction: { enabled: false },
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    let results = 0;
    const call = async (prompt: string): Promise<ToolResult> => {
      await f.manager.sendPrompt(f.parent.id, prompt);
      results += 1;
      await until(
        async () =>
          (await toolResults(harness, parentConversation)).length === results &&
          (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
        prompt,
      );
      return (await toolResults(harness, parentConversation))[results - 1]!;
    };

    for (const [prompt, requested] of [
      ["Retired", "faux/faux-2"],
      ["Typo", "faux/fuax-1"],
    ]) {
      const refused = await call(prompt!);
      expect(refused).toMatchObject({ isError: true });
      expect(refused.text).toContain(
        `Model "${requested}" is not in the model catalog. Close matches: faux/faux-1`,
      );
    }
    expect(f.storage.listSessions().map((session) => session.name)).toEqual(["Parent"]);

    expect(await call("Alias")).toMatchObject({ text: "CHILD_DONE" });
    const child = f.storage.listSessions().find((session) => session.name === "Alias")!;
    expect(
      await harness.snapshot(AgentDoc, conversationOf(f.storage, child), context),
    ).toMatchObject({ model: { provider: "faux", modelId: "faux-1" } });
  });

  it("does not start new host turns from a background report once its parent is stopped", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK later", name: "Later" });
        await childGate.wait(signal);
        return fauxAssistantMessage("LATE_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(
      async () =>
        (await toolResults(harness, parentConversation)).length === 1 &&
        (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
      "idle parent with a background child",
    );
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);

    await f.manager.stopSession(f.parent.id);

    // The child is not the parent's to stop.
    expect(f.manager.isActive(f.parent.id)).toBe(false);
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();
    childGate.open();
    // The child answers and stops; with nothing attached and nothing live, the store closes.
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "child stopped");
    await new Promise((resolve) => setTimeout(resolve, 300));

    // No report reached the stopped parent, so no turn of it started.
    expect(requestIds(f.storage, f.dir, f.parent.id, "oppi-report:")).toEqual([]);
  });

  it("does not adopt a Session row that is not bound to the child's conversation", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ task: "CHILD_TASK work", name: "Worker" });
        await childGate.wait(signal);
        return fauxAssistantMessage("OK");
      }),
    );
    const stranger = f.session("Stranger");
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.startSession(stranger.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "spawn");
    const child = f.storage
      .listSessions()
      .find((session) => session.id !== f.parent.id && session.id !== stranger.id)!;
    const childConversation = conversationOf(f.storage, child);
    const sessions = (await f.threads()).forCaller(await f.owner(), parentConversation);
    // The row holding the child's key is now one a client made: it points elsewhere, or nowhere.
    for (const serverDurable of [
      { conversationId: conversationOf(f.storage, stranger) },
      undefined,
    ]) {
      f.storage.saveSession({ ...child, serverDurable });
      await expect(
        sessions.materialize({ conversationId: childConversation, name: "Again" }),
      ).rejects.toThrow(/not bound to the child conversation/);
    }
    expect(f.storage.listSessions()).toHaveLength(3);
    f.storage.saveSession(child);
    await expect(
      sessions.materialize({ conversationId: childConversation, name: "Again" }),
    ).resolves.toBe(child.id);
  });

  it("keeps the surviving children in one thread after their parent's Session is deleted", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn one")) return spawnCall({ task: "CHILD_TASK one", name: "One" });
        if (text.includes("Spawn two")) return spawnCall({ task: "CHILD_TASK two", name: "Two" });
        await childGate.wait(signal);
        return fauxAssistantMessage("OK");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const spawn = async (prompt: string, results: number) => {
      await f.manager.sendPrompt(f.parent.id, prompt);
      await until(
        async () =>
          (await toolResults(harness, parentConversation)).length === results &&
          (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
        prompt,
      );
    };
    await spawn("Spawn one", 1);
    await spawn("Spawn two", 2);
    const children = f.storage.listSessions().filter((session) => session.id !== f.parent.id);
    expect(children).toHaveLength(2);

    await f.manager.stopSession(f.parent.id);
    f.storage.deleteSession(f.parent.id);

    // The children keep their launch edge to the deleted parent: a client roots each at itself.
    for (const child of children) {
      expect(f.storage.getSession(child.id)?.launch?.parentSessionId).toBe(f.parent.id);
    }
    expect(f.storage.getSession(f.parent.id)).toBeUndefined();
  });

  it("deleting a parent leaves its background child's running turn to finish, unreported", async () => {
    let childStarted!: () => void;
    const started = new Promise<void>((resolve) => {
      childStarted = resolve;
    });
    const childGate = gate();
    let childAborted = false;
    let reported = false;
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) {
          reported = true;
          return fauxAssistantMessage("NOTED");
        }
        if (text.includes("CHILD_TASK")) {
          childStarted();
          await childGate.wait(signal);
          childAborted = signal?.aborted === true;
          return fauxAssistantMessage("CHILD_ANSWER");
        }
        if (last.role === "toolResult") return fauxAssistantMessage("SPAWNED");
        return spawnCall({ task: "CHILD_TASK long", name: "Long" });
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    await started;
    const harness = await f.harness();
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    const parentConversation = conversationOf(f.storage, f.parent);
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();

    const dispatch = createSessionRoutes(
      {
        storage: f.storage,
        sessions: f.manager,
        sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
        ensureSessionContextWindow: (session: Session) => session,
      } as unknown as RouteContext,
      createRouteHelpers(),
    );
    const path = `/workspaces/${f.workspace.id}/sessions/${f.parent.id}`;
    const res = makeResponse();
    await dispatch({
      method: "DELETE",
      path,
      url: new URL(path, "http://localhost"),
      req: makeRequest() as never,
      res: res as never,
    });
    expect(res.statusCode).toBe(200);

    // Delete aborts the parent conversation's work: its reporter and the anchor that owns the
    // background child end, but the abort does not reach into the child's conversation. Its
    // running turn goes on and answers; nobody reports that answer to the deleted parent.
    const live = (await harness.inspect(context)).tasks.map(({ record }) => record);
    expect(live.filter((task) => task.conversationId === parentConversation)).toEqual([]);
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();
    childGate.open();
    // The child answers, settles and auto-stops; with nothing left the store closes too.
    await until(() => !f.manager.isActive(child.id), "the child to answer and stop");
    expect(childAborted).toBe(false);
    const trace = (await f.manager.durableAccess.getServerDurableTrace(child.id, "full"))!;
    expect(trace.filter((event) => event.type === "assistant").at(-1)?.text).toBe("CHILD_ANSWER");
    expect(reported).toBe(false);
    expect(f.storage.getSession(f.parent.id)).toBeUndefined();
    expect(f.storage.getSession(child.id)).toBeDefined();
  });

  it("deletes a session tree's store with its last Session and leaves other stores alone", async () => {
    const f = await fixture(
      model(({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK scout", name: "Scout", wait: true });
        if (text.includes("CHILD_TASK")) return fauxAssistantMessage("CHILD_ANSWER");
        return fauxAssistantMessage("SIBLING_ANSWER");
      }),
    );
    const sibling = f.session("Sibling");
    const ask = async (sessionId: string, prompt: string) => {
      await f.manager.startSession(sessionId, f.workspace);
      const end = observe(f.manager, sessionId).next((message) => message.type === "agent_end");
      await f.manager.sendPrompt(sessionId, prompt);
      await end;
    };
    await ask(f.parent.id, "Delegate the scouting");
    await ask(sibling.id, "Hello sibling");
    const child = f.storage
      .listSessions()
      .find((session) => session.launch?.parentSessionId === f.parent.id)!;
    expect(durableStoreId(child)).toBe(f.parent.id);
    const treeStore = durableStoreDir(f.dir, f.parent.id);
    const siblingStore = durableStoreSqlitePath(f.dir, sibling.id);
    expect(existsSync(durableStoreSqlitePath(f.dir, f.parent.id))).toBe(true);
    expect(existsSync(siblingStore)).toBe(true);

    const dispatch = createSessionRoutes(
      {
        storage: f.storage,
        sessions: f.manager,
        sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
        ensureSessionContextWindow: (session: Session) => session,
      } as unknown as RouteContext,
      createRouteHelpers(),
    );
    const remove = async (sessionId: string) => {
      const path = `/workspaces/${f.workspace.id}/sessions/${sessionId}`;
      const res = makeResponse();
      await dispatch({
        method: "DELETE",
        path,
        url: new URL(path, "http://localhost"),
        req: makeRequest() as never,
        res: res as never,
      });
      expect(res.statusCode).toBe(200);
    };
    const transcript = async (sessionId: string) =>
      ((await f.manager.durableAccess.getServerDurableTrace(sessionId, "full")) ?? [])
        .filter((event) => event.type === "assistant")
        .map((event) => event.text);

    // The child's conversation lives in its parent's store: deleting the parent keeps it.
    await remove(f.parent.id);
    expect(existsSync(treeStore)).toBe(true);
    expect(await transcript(child.id)).toEqual(["CHILD_ANSWER"]);

    // The tree's last Session takes the store with it; another tree's store stays.
    await remove(child.id);
    expect(existsSync(treeStore)).toBe(false);
    expect(existsSync(siblingStore)).toBe(true);
    expect(await transcript(sibling.id)).toEqual(["SIBLING_ANSWER"]);
  });
});

describe("durable host caller identity", () => {
  /** The model of these tests: bash prints the caller identity its env carries; "Delegate" spawns. */
  const probingModel = (spawnArgs: Record<string, unknown> = {}) =>
    model(({ last, text }) => {
      const toolName = (last as { toolName?: string }).toolName;
      if (toolName === "bash") return fauxAssistantMessage("CHECKED");
      if (toolName === "subagent") return fauxAssistantMessage("PARENT_DONE");
      if (text.includes("Delegate"))
        return spawnCall({ name: "Probe", task: "PROBE_TASK", ...spawnArgs });
      return toolCall("bash", { command: 'printf "%s" "$OPPI_CALLER_SESSION_ID"' });
    });

  /** The launch service `oppi session create` goes through, over the fixture's Storage. */
  const launchService = (f: Fixture) =>
    new AgentLaunchService({
      storage: f.storage,
      sessions: {
        startSession: (sessionId, workspace) => f.manager.startSession(sessionId, workspace),
        sendPrompt: (sessionId, message) => f.manager.sendPrompt(sessionId, message),
      },
      ensureSessionContextWindow: (session) => session,
    });

  /**
   * Run the parent's bash, spawn a child, and return both sessions with the caller identity each
   * host env gave its bash. The parent's bash runs first so the child's id can only be its own.
   */
  async function probe(f: Fixture) {
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const parentBash = async () =>
      (await toolResults(harness, parentConversation)).find((result) => result.toolName === "bash");
    await f.manager.sendPrompt(f.parent.id, "Check the caller");
    await until(async () => (await parentBash()) !== undefined, "the parent's bash");
    await f.manager.sendPrompt(f.parent.id, "Delegate the check");
    await until(() => f.storage.listSessions().length === 2, "the child session");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    const childBash = async () =>
      (await toolResults(harness, childConversation)).find((result) => result.toolName === "bash");
    await until(async () => (await childBash()) !== undefined, "the child's bash");
    return {
      child,
      parentCaller: (await parentBash())!.text,
      childCaller: (await childBash())!.text,
    };
  }

  it("gives a conversation's host bash its own session's caller identity, not its owner's", async () => {
    const f = await fixture(probingModel());
    const { child, parentCaller, childCaller } = await probe(f);

    expect(parentCaller).toBe(f.parent.id);
    // The child's bash attributes a launch to the child, not to the session that spawned it.
    expect(childCaller).toBe(child.id);
    expect(childCaller).not.toBe(parentCaller);
  });

  it("refuses the launch a child without the grant asks for through its bash", async () => {
    const f = await fixture(probingModel());
    const { child, childCaller } = await probe(f);

    // `oppi session create` run from that bash: the caller id is the parent of the launch.
    await expect(
      launchService(f).launch({
        agent: { name: "Grandchild" },
        target: { workspace: f.workspace },
        parentSessionId: childCaller,
        prompt: "no",
      }),
    ).rejects.toThrow(DelegationPolicyError);
    expect(
      f.storage
        .listSessions()
        .map((session) => session.id)
        .sort(),
    ).toEqual([f.parent.id, child.id].sort());
  });

  it("parents the launch a child with the grant asks for through its bash", async () => {
    const f = await fixture(probingModel({ allowNestedDelegation: true }));
    const { child, childCaller } = await probe(f);

    const result = await launchService(f).launch({
      agent: { name: "Grandchild" },
      target: { workspace: f.workspace },
      parentSessionId: childCaller,
    });
    if (result.kind !== "created") throw new Error(`unexpected ${result.kind}`);
    // The caller is the child, so the launch is parented and takes the child's auto-stop default.
    expect(result.session.launch).toMatchObject({
      parentSessionId: child.id,
      allowsNestedDelegation: true,
      autoStop: true,
    });
    expect(f.storage.listSessions().map((session) => session.id)).toContain(result.session.id);
  });
});

describe("a durable session on a server with no usable model", () => {
  const noDefault = { defaultProvider: undefined, defaultModel: undefined };

  it.each([
    // A new install: no provider and no Pi default, so the session starts without a model, and
    // after sign-in takes the first enabled one, not the registry's first.
    {
      provider: "none" as const,
      settings: { ...noDefault, enabledModels: ["faux/faux-2"] },
      refusedFor: "unknown",
      takes: "faux-2",
    },
    // Pi's default model is configured and its provider signed out: the session starts on it.
    { provider: "signed-out" as const, settings: {}, refusedFor: "faux", takes: "faux-1" },
  ])(
    "starts, refuses a prompt with a code and Pi's own words, and answers once a provider is signed in: $provider",
    async ({ provider, settings, refusedFor, takes }) => {
      const f = await fixture([fauxAssistantMessage("ANSWER_AFTER_SIGN_IN")], {
        provider,
        settings,
      });
      // What a first session is: it names no model.
      const session = f.storage.createSession("First session");
      session.serverDurable = { storeId: session.id };
      session.workspaceId = f.workspace.id;
      f.storage.saveSession(session);
      const transcript = async () =>
        (await f.manager.durableAccess.getServerDurableTrace(session.id, "full")) ?? [];

      // Opening the chat starts the session, as it starts a classic one.
      expect((await f.manager.startSession(session.id, f.workspace)).status).toBe("ready");

      // The text classic Pi refuses the same prompt with (`AgentSession.prompt`).
      const { formatNoApiKeyFoundMessage } = await importPiDist("core/auth-guidance.js", [
        "formatNoApiKeyFoundMessage",
      ]);
      const refusal = (formatNoApiKeyFoundMessage as (provider: string) => string)(refusedFor);
      await expect(f.manager.sendPrompt(session.id, "Hello")).rejects.toMatchObject({
        code: MODEL_PROVIDER_REQUIRED,
        message: refusal,
      });
      // Refused before anything was stored, and the session stays open for the next try.
      expect(await transcript()).toEqual([]);
      expect(f.manager.isActive(session.id)).toBe(true);

      await f.signIn();
      const end = observe(f.manager, session.id).next((message) => message.type === "agent_end");
      await f.manager.sendPrompt(session.id, "Hello again");
      await end;
      expect(
        (await transcript())
          .filter((event) => event.type === "assistant")
          .map((event) => event.text),
      ).toEqual(["ANSWER_AFTER_SIGN_IN"]);
      const agent = await (
        await f.openStore(session.id)
      ).snapshot(AgentDoc, conversationOf(f.storage, session), context);
      expect(agent?.model).toEqual({ provider: "faux", modelId: takes });
      // The session row names it too, as the row of a session that started with a model does.
      await until(
        () => f.storage.getSession(session.id)?.model === `faux/${takes}`,
        "the session row's model",
      );
    },
  );

  /** What a new session of `f` starts on, named `model` on its row or naming none. */
  async function startsOn(
    f: Fixture,
    row: { model?: string; required?: boolean } = {},
  ): Promise<{ model?: string; thinkingLevel?: string }> {
    const session = f.storage.createSession("First model", row.model);
    session.serverDurable = { storeId: session.id };
    session.workspaceId = f.workspace.id;
    if (row.required) session.launch = { modelPolicy: "required" };
    f.storage.saveSession(session);
    await f.manager.startSession(session.id, f.workspace);
    const agent = await (
      await f.openStore(session.id)
    ).snapshot(AgentDoc, conversationOf(f.storage, session), context);
    return {
      ...(agent?.model ? { model: `${agent.model.provider}/${agent.model.modelId}` } : {}),
      ...(agent?.thinkingLevel ? { thinkingLevel: agent.thinkingLevel } : {}),
    };
  }

  // As a classic session picks its first model (`SdkBackend.create`).
  it.each([
    {
      because: "the first admitted model, when enabledModels leave Pi's default out",
      settings: { enabledModels: ["faux/faux-2"] },
      starts: "faux-2",
    },
    {
      because: "Pi's default, when enabledModels admit it",
      settings: { defaultModel: "faux-2", enabledModels: ["faux/*"] },
      starts: "faux-2",
    },
    {
      because: "the first admitted model, without a default",
      settings: { ...noDefault, enabledModels: ["faux/faux-2"] },
      starts: "faux-2",
    },
    {
      because: "the model a plain pattern matches, as Pi resolves it",
      settings: { ...noDefault, enabledModels: ["ux-2"] },
      starts: "faux-2",
    },
    {
      because:
        "Pi's choice with no default (the first available), when enabledModels admit nothing",
      settings: { ...noDefault, enabledModels: ["other/none"] },
      starts: "faux-1",
    },
  ])("starts a session that names no model on $because", async ({ settings, starts }) => {
    expect((await startsOn(await fixture([], { settings }))).model).toBe(`faux/${starts}`);
  });

  it("starts a new install's first session on the model Pi chose for its provider", async () => {
    // The state after Model Providers: a built-in provider signed in, no Pi default, no
    // enabledModels. The provider's first catalog entry is not the model Pi starts on.
    const f = await fixture([], { provider: "none", settings: noDefault });
    await f.models.setRuntimeApiKey("openai", "test-only-openai-credential");
    await f.models.refresh({ allowNetwork: false });
    const { defaultModelPerProvider } = await importPiDist("core/model-resolver.js", [
      "defaultModelPerProvider",
    ]);
    const chosen = (defaultModelPerProvider as Record<string, string>).openai;
    expect(f.models.getAvailableSnapshot()[0]?.id).not.toBe(chosen);

    expect((await startsOn(f)).model).toBe(`openai/${chosen}`);
  });

  // As classic: a session's own level, else the pattern's, else the model's, else Pi's default.
  it.each([
    {
      because: "the level its enabledModels pattern names",
      settings: { enabledModels: ["faux/faux-2:high"] },
      starts: { model: "faux/faux-2", thinkingLevel: "high" },
    },
    {
      because: "the level Pi's settings keep for its model",
      settings: { modelThinkingLevels: { "faux/faux-1": "low" } },
      starts: { model: "faux/faux-1", thinkingLevel: "low" },
    },
    {
      because: "Pi's default level, when neither names one",
      settings: { defaultThinkingLevel: "medium", modelThinkingLevels: { "faux/faux-2": "low" } },
      starts: { model: "faux/faux-1", thinkingLevel: "medium" },
    },
  ])("starts a session that names no thinking level on $because", async ({ settings, starts }) => {
    expect(await startsOn(await fixture([], { settings }))).toEqual(starts);
  });

  it("starts a session on Pi's built-in thinking level when its settings keep none", async () => {
    // A new install's Pi settings name no level; a classic session then starts on Pi's own.
    const { DEFAULT_THINKING_LEVEL } = await importPiDist("core/defaults.js", [
      "DEFAULT_THINKING_LEVEL",
    ]);
    const f = await fixture([], { settings: { defaultThinkingLevel: undefined } });
    expect((await startsOn(f)).thinkingLevel).toBe(DEFAULT_THINKING_LEVEL);
  });

  it("falls back, as classic does, when the model a session names does not resolve", async () => {
    // A quick-action session inherits its source session's model, which may be gone by now.
    const f = await fixture([]);
    expect((await startsOn(f, { model: "faux/retired" })).model).toBe("faux/faux-1");
  });

  it("fails a launch that requires a model no provider can serve", async () => {
    const f = await fixture([], { provider: "none" });
    const start = startsOn(f, { model: "faux/faux-1", required: true });
    await expect(start).rejects.toBeInstanceOf(RequiredModelUnavailableError);
  });
});

describe("durable engine on create requests", () => {
  async function route(
    f: Fixture,
    method: "GET" | "POST",
    path: string,
    body?: Record<string, unknown>,
  ) {
    const routeContext = {
      storage: f.storage,
      sessions: f.manager,
      sessionRuntimes: f.manager,
      ensureSessionContextWindow: (session: Session) => session,
    } as unknown as RouteContext;
    const res = makeResponse();
    const url = new URL(`http://localhost${path}`);
    const routes =
      path === "/server/info"
        ? createIdentityRoutes(
            {
              ...routeContext,
              skillRegistry: { list: () => [] },
              getModelCatalog: () => [],
              voiceBackendHealth: makeUnconfiguredVoiceBackendHealth(),
              serverStartedAt: Date.now(),
              serverVersion: "test",
              piVersion: "test",
            } as unknown as RouteContext,
            createRouteHelpers(),
          )
        : path.startsWith("/agents/")
          ? createAgentRoutes(routeContext, createRouteHelpers())
          : createSessionRoutes(routeContext, createRouteHelpers());
    // List handlers read their query from req.url.
    const req = Object.assign(makeRequest(body), { url: path });
    await routes({ method, path: url.pathname, url, req: req as never, res: res as never });
    return { status: res.statusCode, body: JSON.parse(res.body) as Record<string, unknown> };
  }

  it("starts durable only on request, binds on the first prompt, and its child stays durable", async () => {
    const f = await fixture(
      model(({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK scout", name: "Scout", wait: true });
        return fauxAssistantMessage("CHILD_ANSWER");
      }),
    );
    const created = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
      prompt: "Delegate the scouting",
      engine: "durable",
    });
    expect(created.status).toBe(201);
    const sessionId = (created.body.session as Session).id;
    const conversation = conversationOf(f.storage, sessionId);
    expect(conversation).toBeDefined();
    const harness = await f.openStore(sessionId);
    await until(
      async () =>
        (await toolResults(harness, conversation)).length === 1 &&
        (await harness.snapshot(LiveDoc, conversation, context))?.run === undefined,
      "the durable parent finishing its spawn",
    );
    expect(await userTexts(harness, conversation)).toEqual(["Delegate the scouting"]);

    const child = f.storage
      .listSessions()
      .find((session) => session.launch?.parentSessionId === sessionId)!;
    expect(conversationOf(f.storage, child)).toBeDefined();

    // Every summary the app reads names the engine, workspace list rows included.
    const list = await route(f, "GET", `/workspaces/${f.workspace.id}/sessions?status=active`);
    const rows = list.body.active as Array<{ id: string; engine?: string }>;
    expect(rows.find((row) => row.id === sessionId)?.engine).toBe("durable");

    // Stopped rows come from the SQLite projection, not the live runtime. The child stopped
    // once it answered.
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child stopping");
    await f.manager.stopSession(sessionId);
    const stopped = await route(
      f,
      "GET",
      `/workspaces/${f.workspace.id}/sessions?status=stopped&sinceMs=0&untilMs=${Date.now() + 60_000}`,
    );
    const stoppedRows = stopped.body.stopped as Array<{ id: string; engine?: string }>;
    expect(stoppedRows.find((row) => row.id === sessionId)?.engine).toBe("durable");
    expect(stoppedRows.find((row) => row.id === child.id)?.engine).toBe("durable");
  });

  it("launches a saved Agent durable through the one resolver, and records it in meta.json", async () => {
    const f = await fixture(model(() => fauxAssistantMessage("AGENT_ANSWER")));
    const agents = f.storage.getAgentDefinitionStore();
    const agent = agents.createAgent({
      name: "Scout",
      instructions: { mode: "append", text: "SCOUT_RULES" },
      sessionDefaults: { model: "faux/faux-2" },
      // A read-only Agent: the compiled policy (no write/edit) is what reaches the session.
      capabilities: { tools: ["read", "bash"], subagent: true, plugins: [], mcp: {} },
    });
    const created = await route(f, "POST", `/agents/${agent.id}/sessions`, {
      prompt: { text: "Scout around" },
      target: { workspaceId: f.workspace.id },
      engine: "durable",
    });
    expect(created.status).toBe(201);
    const sessionId = (created.body.session as Session).id;
    const conversation = conversationOf(f.storage, sessionId);
    const harness = await f.openStore(sessionId);
    await until(
      async () => (await userTexts(harness, conversation)).includes("Scout around"),
      "the agent's first prompt",
    );
    const stored = await harness.snapshot(AgentDoc, conversation, context);
    expect(stored?.model).toEqual({ provider: "faux", modelId: "faux-2" });
    expect(stored?.tools).toContain("subagent");
    expect(stored?.tools).toContain("bash");
    expect(stored?.tools).not.toContain("write");
    expect(stored?.tools).not.toContain("edit");
    // Pi's own base prompt in `preamble`, then the Agent's append in `addendum`.
    expect(await harness.snapshot(BasePromptDoc, conversation, context)).toMatchObject({
      preamble: expect.stringMatching(/^You are a coding assistant running inside pi/),
      addendum: "SCOUT_RULES",
    });
    expect(await harness.snapshot(OppiAgentDoc, conversation, context)).toMatchObject({
      agent: { id: agent.id, version: 1, name: "Scout" },
      spawn: true,
      grant: false,
      tools: { excluded: expect.arrayContaining(["write", "edit"]) },
    });
    const meta = JSON.parse(
      readFileSync(join(durableStoreDir(f.dir, sessionId), "meta.json"), "utf8"),
    ) as { agent?: unknown };
    expect(meta.agent).toEqual({ id: agent.id, version: 1 });

    // A selection the durable engine cannot fully honor still starts: MCP and tool search
    // come with `builtin:mcp`, codemode with `builtin:codemode`, a Pi package whose durable
    // version Oppi bundles is that built-in, and classic-only Extensions are named as skipped.
    // The twin is a link to a checkout of the built-in `ask` plugin: a package of its name.
    const agentDir = process.env.PI_CODING_AGENT_DIR!;
    const twin = join(agentDir, "extensions", "my-ask");
    mkdirSync(twin, { recursive: true });
    writeFileSync(
      join(twin, "package.json"),
      JSON.stringify({ name: "ask", pi: { extensions: ["./index.ts"] } }),
    );
    writeFileSync(join(twin, "index.ts"), "export default function () {}\n");
    writeFileSync(join(twin, "server.ts"), "export default {};\n");
    const classicOnly = join(agentDir, "extensions", "commit-trailer.ts");
    writeFileSync(classicOnly, "export default function () {}\n");
    expect((await f.manager.reloadDurableExtensions())?.skipped).toEqual([
      expect.objectContaining({ entry: realpathSync(twin), plugin: "ask" }),
    ]);
    // An Agent names servers, not Pi built-ins: MCP comes with the servers it admits, and a name
    // that cannot load is a statement about plugins, never a silent skip.
    writeFileSync(
      join(agentDir, "mcp.json"),
      JSON.stringify({
        mcpServers: { notes: { command: process.execPath, args: ["-e", "process.exit(0)"] } },
      }),
    );
    const plugged = agents.createAgent({
      name: "Plugged",
      capabilities: { plugins: [], mcp: { notes: "all" } },
    });
    const started = await route(f, "POST", `/agents/${plugged.id}/sessions`, {
      prompt: { text: "Plugged in" },
      target: { workspaceId: f.workspace.id },
      engine: "durable",
    });
    expect(started.status).toBe(201);
    const pluggedId = (started.body.session as Session).id;
    const pluggedConversation = conversationOf(f.storage, pluggedId);
    const pluggedHarness = await f.openStore(pluggedId);
    await until(
      async () => (await userTexts(pluggedHarness, pluggedConversation)).includes("Plugged in"),
      "the plugged agent's first prompt",
    );
    expect(
      (await pluggedHarness.snapshot(OppiAgentDoc, pluggedConversation, context))?.extensions,
    ).toEqual({ packages: [], mcp: true, codemode: true });
    // Nothing is skipped, so the row carries no launch warning to keep across attaches.
    expect(f.storage.getSession(pluggedId)?.warnings ?? []).toEqual([]);
    await f.manager.stopSession(pluggedId);
    await f.manager.startSession(pluggedId, f.workspace);
    expect(f.storage.getSession(pluggedId)?.warnings ?? []).toEqual([]);
  });

  it("checks a saved Agent's workspaces for the other workspace its session spawns a child in", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        // No `agent`: the child would be a copy of its parent, the Agent included.
        if (text.includes("Reach"))
          return spawnCall({ name: "Away", task: "AWAY_TASK", workspace: "Other", wait: true });
        return fauxAssistantMessage("AWAY_ANSWER");
      }),
      { git: true },
    );
    const repo = otherRepo();
    const other = f.storage.createWorkspace({ name: "Other", hostMount: repo });
    const agents = f.storage.getAgentDefinitionStore();
    const agent = agents.createAgent({
      name: "Homebody",
      instructions: { mode: "append", text: "HOMEBODY_RULES" },
      capabilities: { tools: ["read", "bash"], subagent: true, plugins: [], mcp: {} },
      launchConstraints: { allowedWorkspaceIds: [f.workspace.id] },
    });
    const created = await route(f, "POST", `/agents/${agent.id}/sessions`, {
      prompt: { text: "Reach out" },
      target: { workspaceId: f.workspace.id },
      engine: "durable",
    });
    expect(created.status).toBe(201);
    const sessionId = (created.body.session as Session).id;
    const conversation = conversationOf(f.storage, sessionId);
    const harness = await f.openStore(sessionId);
    const spawned = async (count: number) => {
      await until(
        async () =>
          (await toolResults(harness, conversation)).length === count &&
          (await harness.snapshot(LiveDoc, conversation, context))?.run === undefined,
        `spawn ${count}`,
      );
      return (await toolResults(harness, conversation))[count - 1]!;
    };

    // The Agent may not run in the other workspace, so neither may a child that would run as it.
    const refused = await spawned(1);
    expect(refused).toMatchObject({ toolName: "subagent", isError: true });
    expect(refused.text).toContain("Agent Homebody cannot run in this host workspace (Other)");
    expect(f.storage.listSessions().some((session) => session.name === "Away")).toBe(false);

    // Once the Agent permits that workspace, the child runs there as the Agent.
    agents.updateAgent(agent.id, {
      launchConstraints: { allowedWorkspaceIds: [f.workspace.id, other.id] },
    });
    await f.manager.sendPrompt(sessionId, "Reach out again");
    expect(await spawned(2)).toMatchObject({ toolName: "subagent", text: "AWAY_ANSWER" });
    const child = f.storage.listSessions().find((session) => session.name === "Away")!;
    expect(child).toMatchObject({ workspaceId: other.id, launch: { agentId: agent.id } });
    const childAgent = await harness.snapshot(AgentDoc, conversationOf(f.storage, child), context);
    expect(realpathSync(childAgent!.cwd!)).toBe(realpathSync(repo));
    expect(
      (await harness.snapshot(BasePromptDoc, conversationOf(f.storage, child), context))?.addendum,
    ).toMatch(/HOMEBODY_RULES$/);
  });

  it("starts a plain durable session with only the tools its --tools or --no-tools names", async () => {
    const f = await fixture(model(() => fauxAssistantMessage("PLAIN_ANSWER")));
    for (const [policy, expected] of [
      [{ tools: ["read"] }, ["read"]],
      [{ noTools: "all" }, []],
    ] as const) {
      const created = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
        prompt: "Look around",
        engine: "durable",
        ...policy,
      });
      expect(created.status).toBe(201);
      const sessionId = (created.body.session as Session).id;
      const conversation = conversationOf(f.storage, sessionId);
      const harness = await f.openStore(sessionId);
      await until(
        async () => (await userTexts(harness, conversation)).includes("Look around"),
        "the plain session's first prompt",
      );
      expect((await harness.snapshot(AgentDoc, conversation, context))?.tools).toEqual(expected);
    }
  });

  it("keeps a tool an Agent turned off out of its durable session when it attaches again", async () => {
    const f = await fixture(model(() => fauxAssistantMessage("QUIET_ANSWER")));
    const agent = f.storage.getAgentDefinitionStore().createAgent({
      name: "Quiet",
      capabilities: { ask: false },
    });
    const created = await route(f, "POST", `/agents/${agent.id}/sessions`, {
      prompt: { text: "Work quietly" },
      target: { workspaceId: f.workspace.id },
      engine: "durable",
    });
    expect(created.status).toBe(201);
    const sessionId = (created.body.session as Session).id;
    const conversation = conversationOf(f.storage, sessionId);
    const tools = async () =>
      (await (await f.openStore(sessionId)).snapshot(AgentDoc, conversation, context))?.tools;
    await until(
      async () =>
        (await userTexts(await f.openStore(sessionId), conversation)).includes("Work quietly"),
      "the agent's first prompt",
    );
    expect(await tools()).toContain("read");
    expect(await tools()).not.toContain("ask");

    await f.manager.stopSession(sessionId);
    await f.manager.startSession(sessionId, f.workspace);
    expect(await tools()).toContain("read");
    expect(await tools()).not.toContain("ask");
  });

  it.each([true, false])(
    "runs a durable-only Agent's schedule durable, never classic (durable on: %s)",
    async (durableOn) => {
      const f = await fixture(
        model(() => fauxAssistantMessage("SCHEDULED_ANSWER")),
        {
          serverDurable: durableOn,
        },
      );
      const agent = f.storage.getAgentDefinitionStore().createAgent({
        name: "Gemini",
        launchConstraints: { requiredEngine: "durable" },
      });
      const launch = createAgentScheduleDispatchHooks(
        { storage: f.storage, sessions: f.manager, ensureSessionContextWindow: (s) => s },
        "test-runner",
      ).launchNewSession({
        run: { id: "run-1", idempotencyKey: "schedule-run-1", slotKey: "slot-1" },
        schedule: { id: "schedule-1" },
        action: {
          type: "new_session",
          workspaceId: f.workspace.id,
          prompt: "Nightly check",
          agentId: agent.id,
        },
      } as unknown as NewSessionDispatchInput);
      if (!durableOn) {
        await expect(launch).rejects.toThrow(
          "Agent Gemini runs only on the durable engine, and durable sessions are off on this server",
        );
        const agentSessions = f.storage
          .listSessions()
          .filter((s) => s.launch?.agentId === agent.id);
        expect(agentSessions).not.toHaveLength(0);
        expect(agentSessions.every((s) => s.serverDurable !== undefined)).toBe(true);
        return;
      }
      const result = (await launch) as { sessionId: string };
      expect(conversationOf(f.storage, result.sessionId)).toBeDefined();
    },
  );

  it("runs a durable new-session schedule as its saved Agent", async () => {
    const f = await fixture(model(() => fauxAssistantMessage("SCHEDULED_ANSWER")));
    const agent = f.storage.getAgentDefinitionStore().createAgent({
      name: "Nightly",
      instructions: { mode: "replace", text: "NIGHTLY_PROMPT" },
    });
    const hooks = createAgentScheduleDispatchHooks(
      {
        storage: f.storage,
        sessions: f.manager,
        ensureSessionContextWindow: (session) => session,
      },
      "test-runner",
    );
    const result = (await hooks.launchNewSession({
      run: { id: "run-1", idempotencyKey: "schedule-run-1", slotKey: "slot-1" },
      schedule: { id: "schedule-1" },
      action: {
        type: "new_session",
        workspaceId: f.workspace.id,
        prompt: "Nightly check",
        agentId: agent.id,
        engine: "durable",
      },
    } as unknown as NewSessionDispatchInput)) as { sessionId: string };
    const conversation = conversationOf(f.storage, result.sessionId);
    expect(conversation).toBeDefined();
    const harness = await f.openStore(result.sessionId);
    const stored = await harness.snapshot(AgentDoc, conversation, context);
    expect(await harness.snapshot(BasePromptDoc, conversation, context)).toEqual({
      preamble: "NIGHTLY_PROMPT",
    });
    expect(stored?.instructions).toMatch(/^Working directory: [^\n]+$/);
    expect(await harness.snapshot(OppiAgentDoc, conversation, context)).toMatchObject({
      agent: { id: agent.id, version: 1, name: "Nightly" },
      replacePrompt: true,
    });
    expect(f.storage.getSession(result.sessionId)?.launch).toMatchObject({
      source: "schedule",
      agentId: agent.id,
    });
  });

  describe("existing-session schedule delivery", () => {
    const dispatch = (f: Fixture, sessionId: string, prompt: string, streamingBehavior?: "steer") =>
      createAgentScheduleDispatchHooks(
        {
          storage: f.storage,
          sessions: f.manager,
          ensureSessionContextWindow: (session) => session,
        },
        "test-runner",
      ).sendExistingSessionInput({
        run: { id: `run-${prompt}`, idempotencyKey: `schedule-run-${prompt}`, slotKey: prompt },
        schedule: { id: "schedule-1" },
        action: {
          type: "existing_session",
          workspaceId: f.workspace.id,
          sessionId,
          prompt,
          ...(streamingBehavior ? { streamingBehavior } : {}),
        },
      } as unknown as ExistingSessionDispatchInput);
    const inbox = async (f: Fixture, sessionId: string) =>
      (
        await (
          await f.openStore(sessionId)
        ).snapshot(InboxDoc, conversationOf(f.storage, sessionId), context)
      )?.items.map((item) => [item.mode, item.mode === "write" ? undefined : item.content]);

    it("Auto queues a follow-up behind a busy durable session instead of failing", async () => {
      const turnGate = gate();
      const f = await fixture(
        model(async ({ text, signal }) => {
          if (text.includes("LONG_TURN")) await turnGate.wait(signal);
          return fauxAssistantMessage(`ANSWER ${text}`);
        }),
      );
      await f.manager.startSession(f.parent.id, f.workspace);
      await f.manager.sendPrompt(f.parent.id, "LONG_TURN");
      const harness = await f.harness();
      const conversation = conversationOf(f.storage, f.parent);
      await until(
        async () => (await harness.snapshot(LiveDoc, conversation, context))?.run !== undefined,
        "the long turn running",
      );

      await expect(dispatch(f, f.parent.id, "SCHEDULED")).resolves.toEqual({
        sessionId: f.parent.id,
        promptDispatch: "delivered",
      });
      expect(await inbox(f, f.parent.id)).toEqual([["followUp", "SCHEDULED"]]);

      turnGate.open();
      await until(
        async () => (await userTexts(harness, conversation)).includes("SCHEDULED"),
        "the follow-up running after the turn",
      );
    });

    it("Auto sends a plain prompt to an idle durable session", async () => {
      const f = await fixture(model(({ text }) => fauxAssistantMessage(`ANSWER ${text}`)));
      await f.manager.startSession(f.parent.id, f.workspace);
      await dispatch(f, f.parent.id, "SCHEDULED");
      const harness = await f.harness();
      await until(
        async () =>
          (await userTexts(harness, conversationOf(f.storage, f.parent))).includes("SCHEDULED"),
        "the prompt running",
      );
      expect(await inbox(f, f.parent.id)).toEqual([]);
    });

    it("Auto resolves a race between two sends: one prompt, one follow-up, no failure", async () => {
      const turnGate = gate();
      const f = await fixture(
        model(async ({ text, signal }) => {
          if (text.includes("FIRST")) await turnGate.wait(signal);
          return fauxAssistantMessage(`ANSWER ${text}`);
        }),
      );
      await f.manager.startSession(f.parent.id, f.workspace);
      // Both see an idle session when they are issued; only one can start the turn.
      const results = await Promise.allSettled([
        dispatch(f, f.parent.id, "FIRST"),
        dispatch(f, f.parent.id, "SECOND"),
      ]);
      expect(results.map((result) => result.status)).toEqual(["fulfilled", "fulfilled"]);
      expect(await inbox(f, f.parent.id)).toEqual([["followUp", "SECOND"]]);
      turnGate.open();
    });

    it("an explicit Steer still steers a busy session", async () => {
      const turnGate = gate();
      const f = await fixture(
        model(async ({ text, signal }) => {
          if (text.includes("LONG_TURN")) {
            await turnGate.wait(signal);
            return toolCall("read", { path: "FILE" });
          }
          return fauxAssistantMessage(`ANSWER ${text}`);
        }),
      );
      await f.manager.startSession(f.parent.id, f.workspace);
      await f.manager.sendPrompt(f.parent.id, "LONG_TURN");
      const harness = await f.harness();
      await until(
        async () =>
          (await harness.snapshot(LiveDoc, conversationOf(f.storage, f.parent), context))?.run !==
          undefined,
        "the long turn running",
      );
      await dispatch(f, f.parent.id, "REDIRECT", "steer");
      expect(await inbox(f, f.parent.id)).toEqual([["steer", "REDIRECT"]]);
    });
  });

  /** Creates a session with `engine` (or none) and returns whether it was enrolled durable. */
  async function createdDurable(f: Fixture, body: Record<string, unknown>): Promise<boolean> {
    const created = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, body);
    expect(created.status).toBe(201);
    const session = f.storage.getSession((created.body.session as Session).id)!;
    return session.serverDurable !== undefined;
  }

  it("starts a create that names no engine durable, and one that names classic classic", async () => {
    const f = await fixture([]);
    expect(await createdDurable(f, { name: "Engine omitted" })).toBe(true);
    expect(await createdDurable(f, { name: "Engine classic", engine: "classic" })).toBe(false);

    const list = await route(f, "GET", `/workspaces/${f.workspace.id}/sessions?status=active`);
    const rows = list.body.active as Array<{ name?: string; engine?: string }>;
    const engineOf = (name: string) => rows.find((row) => row.name === name)?.engine;
    expect(engineOf("Engine omitted")).toBe("durable");
    expect(engineOf("Engine classic")).toBeUndefined();

    // What Build 59 and older read to offer the engine choice is gone: they omit `engine` for a
    // Classic launch, which this server would start durable.
    const capabilities = (await route(f, "GET", "/server/info")).body.capabilities;
    expect(capabilities.sessionEngines).toEqual({ version: 1, default: "durable" });
    expect(capabilities).not.toHaveProperty("durableSessions");
  });

  describe("under the durable-only profile", () => {
    // Durable Sessions off in the config: the profile turns it on regardless.
    const durableOnly = () => fixture([], { serverDurable: false, profile: "durable-only" });

    it("starts every create durable and says Durable is its only engine", async () => {
      const f = await durableOnly();
      expect(await createdDurable(f, { name: "Engine omitted" })).toBe(true);
      expect(await createdDurable(f, { name: "Engine durable", engine: "durable" })).toBe(true);

      const info = await route(f, "GET", "/server/info");
      expect(info.body.capabilities.sessionEngines).toEqual({
        version: 1,
        default: "durable",
        engines: ["durable"],
      });
      expect(info.body.capabilities).not.toHaveProperty("profile");
    });

    it("applies a profile written while the server runs only at the next restart", async () => {
      const f = await fixture([]);
      f.storage.mutateConfig(() => ({ profile: "durable-only" }));

      const info = await route(f, "GET", "/server/info");
      expect(info.body.capabilities.sessionEngines).toEqual({ version: 1, default: "durable" });
      expect(await createdDurable(f, { name: "Still classic", engine: "classic" })).toBe(false);
    });

    it.each([
      { what: "a classic create", body: { engine: "classic" }, says: "classic engine is off" },
      { what: "an Incognito create", body: { ephemeral: true }, says: "Incognito sessions" },
      {
        what: "an Incognito create that names durable",
        body: { ephemeral: true, engine: "durable" },
        says: "Incognito sessions",
      },
      {
        what: "a terminal Pi session import that names classic",
        body: { piSessionFile: "/tmp/never-read.jsonl", engine: "classic" },
        says: "classic engine is off",
      },
    ])("refuses $what before saving a session", async ({ body, says }) => {
      const f = await durableOnly();
      const before = f.storage.listSessions().length;
      const created = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
        prompt: "Should not start",
        ...body,
      });
      expect(created.status).toBe(409);
      expect(created.body.error).toContain(says);
      expect(created.body.error).toContain("durable-only");
      expect(f.storage.listSessions()).toHaveLength(before);
    });

    it("refuses to resume a classic session it already holds", async () => {
      const f = await durableOnly();
      const classic = f.storage.createSession("Classic from before", "faux/faux-1");
      classic.workspaceId = f.workspace.id;
      classic.status = "stopped";
      f.storage.saveSession(classic);

      const resumed = await route(
        f,
        "POST",
        `/workspaces/${f.workspace.id}/sessions/${classic.id}/resume`,
      );
      expect(resumed.status).toBe(409);
      expect(resumed.body.error).toContain("classic engine is off");
      expect(f.storage.getSession(classic.id)?.status).toBe("stopped");
      expect(f.manager.getActiveSession(classic.id)).toBeUndefined();

      const before = f.storage.listSessions().length;
      const forked = await route(
        f,
        "POST",
        `/workspaces/${f.workspace.id}/sessions/${classic.id}/fork`,
        { entryId: "any-entry" },
      );
      expect(forked.status).toBe(409);
      expect(forked.body.error).toContain("classic engine is off");
      expect(f.storage.listSessions()).toHaveLength(before);
    });
  });

  it("keeps what the durable engine cannot carry classic when no engine is named", async () => {
    const f = await fixture([]);
    expect(await createdDurable(f, { ephemeral: true })).toBe(false);
  });

  it.each([false, "unset"] as const)(
    "starts every create classic while Durable Sessions is off (serverDurable %s), and rejects one that names durable",
    async (serverDurable) => {
      const f = await fixture([], { serverDurable });
      expect(await createdDurable(f, { name: "Engine omitted" })).toBe(false);
      const before = f.storage.listSessions().length;
      const created = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
        prompt: "Should not start",
        engine: "durable",
      });
      expect(created.status).toBe(409);
      expect(created.body.error).toContain("experimental.serverDurable");
      expect(f.storage.listSessions()).toHaveLength(before);
      const invalid = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
        engine: "fast",
      });
      expect(invalid.status).toBe(400);
      const info = await route(f, "GET", "/server/info");
      expect(info.body.capabilities.sessionEngines).toEqual({ version: 1, default: "classic" });
    },
  );

  it("refuses durable requests the durable engine cannot run, before saving a session", async () => {
    const f = await fixture([]);
    const before = f.storage.listSessions().length;

    const incognito = await route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
      prompt: "Should not start",
      engine: "durable",
      ephemeral: true,
    });
    expect(incognito.status).toBe(400);
    expect(incognito.body.error).toContain("Incognito sessions");
    expect(f.storage.listSessions()).toHaveLength(before);
  });

  it("refuses an idempotent replay that names the other engine, and answers one that names none", async () => {
    const f = await fixture([]);
    const create = (launchIdempotencyKey: string, engine?: string) =>
      route(f, "POST", `/workspaces/${f.workspace.id}/sessions`, {
        launchIdempotencyKey,
        ...(engine ? { engine } : {}),
      });

    expect((await create("durable-key", "durable")).status).toBe(201);
    expect((await create("durable-key", "durable")).status).toBe(200);
    const classicReplay = await create("durable-key", "classic");
    expect(classicReplay.status).toBe(409);
    expect(classicReplay.body.error).toContain("different engine");

    const classic = await create("classic-key", "classic");
    expect(classic.status).toBe(201);
    const durableReplay = await create("classic-key", "durable");
    expect(durableReplay.status).toBe(409);
    expect(durableReplay.body.error).toContain("different engine");

    // A replay that names no engine asks for the server's default, which is durable here. It
    // gets the session its key made: the default may have changed since the first request.
    const defaulted = await create("classic-key");
    expect(defaulted.status).toBe(200);
    expect((defaulted.body.session as Session).id).toBe((classic.body.session as Session).id);
  });
});

describe("subagent stop replay", () => {
  it("does not abort again when a crash came after the stop decided to abort", async () => {
    const memos = new Map<string, unknown>();
    let aborts = 0;
    const child = { conversationId: 7 as ConversationId, sessionId: "child", background: true };
    // The tool against a minimal call API whose memos survive a rerun, as the Harness keeps them.
    const api = {
      conversationId: 1 as ConversationId,
      snapshot: async () => ({ children: { Worker: child }, calls: {} }),
      conversation: async () => ({
        abort: async () => {
          aborts += 1;
          // The process dies once the abort has reached the child, before the call returns.
          if (aborts === 1) throw new Error("crash after abort");
        },
      }),
      memo: async (name: string, ...rest: unknown[]) => {
        if (rest.length === 1) return memos.get(name);
        if (!memos.has(name)) memos.set(name, rest[0]);
        return memos.get(name);
      },
    } as unknown as ToolExecutionApi;
    const [subagent] = createDurableSessions(() => undefined).tools!;
    const stop = () => subagent!.execute({ action: "stop", name: "Worker" }, api, context);

    await expect(stop()).rejects.toThrow("crash after abort");
    // The rerun reports the stop without aborting the child's newer work.
    expect(await stop()).toMatchObject({ details: { name: "Worker", sessionId: "child" } });
    expect(aborts).toBe(1);
  });
});

// Argument shapes models sent subagent in recorded durable sessions.
describe("subagent arguments", () => {
  const subagent = toolNamed(createDurableSessions(() => undefined).tools, "subagent");

  it("takes every recorded action and spawn option, and rejects a field the tool does not have", () => {
    for (const args of [
      { action: "list" },
      { action: "stop", name: "worker" },
      { action: "wait", names: ["review", "worker"] },
      { action: "send", name: "review", message: "Re-review please." },
      { action: "send", name: "worker", message: "Note on your baseline.", followUp: true },
      { action: "spawn", name: "pill-review", task: "Review the change." },
      {
        action: "spawn",
        name: "review",
        task: "Review commit 50706be54.",
        model: "anthropic/claude-opus-5-5",
        thinking: "high",
        readOnly: true,
        wait: true,
      },
      {
        action: "spawn",
        name: "worker",
        task: "Implement slice 1.",
        agent: "Worker",
        worktree: "new",
        tools: ["read", "bash", "edit", "write"],
        excludeTools: ["subagent"],
      },
      { action: "spawn", name: "reviewer", task: "Review.", worktree: "wt_night-experience-2" },
      { action: "spawn", name: "remote", task: "Fix.", workspace: "kypu", worktree: "new" },
      { action: "spawn", name: "ios", task: "Build.", worktree: { branch: "subagent/ios" } },
      {
        action: "spawn",
        name: "ios",
        task: "Build.",
        worktree: { branch: "subagent/ios", base: "subagent/core" },
      },
      {
        action: "spawn",
        name: "triage",
        task: "Triage tonight's run.",
        agent: "Night Shift Triage",
        allowNestedDelegation: true,
      },
    ])
      expect(toolArguments(subagent, args)).toEqual(args);
    expect(() =>
      toolArguments(subagent, { action: "spawn", name: "w", task: "t", timeout: 600 }),
    ).toThrow("timeout: unknown field");
    expect(() =>
      toolArguments(subagent, {
        action: "spawn",
        name: "w",
        task: "t",
        worktree: { branch: "b", path: "/tmp/b" },
      }),
    ).toThrow("worktree.path: unknown field");
  });
});

/** The parent chat as its subagents view's target: what the app's watch and taps reach. */
function chatTarget(f: Fixture): ViewSessionTarget {
  const found = f.manager.viewSessions().find(f.parent.id);
  if (!found || !("target" in found) || !found.target) throw new Error("the chat is no target");
  return found.target;
}

/** Whether the chat shows the subagents pill: some child needs you or works. */
const pillShown = (rows: readonly Subagent[]): boolean => rows.some(isLive);

/** The page the view draws for `rows`. */
function drawnPage(rows: Subagent[], threadSessionId?: string) {
  return subagentsPage({ rows, ...(threadSessionId ? { threadSessionId } : {}) });
}

/** The page's child rows in order, section by section. */
function drawnRows(rows: Subagent[]): string[] {
  return drawnPage(rows).sections.flatMap((section) => section.rows.map((row) => row.id));
}

/** The section headers a drawn page shows, in order. */
function drawnHeadings(rows: Subagent[], threadSessionId?: string): string[] {
  return drawnPage(rows, threadSessionId).sections.map((section) => section.header ?? "");
}

/** The pill's rows as its watcher wrote them: what the version 2 surface draws from. */
async function pillRowsOf(harness: Harness, parent: ConversationId): Promise<Subagent[]> {
  return (await harness.snapshot(SubagentPill, parent, context))?.rows ?? [];
}
