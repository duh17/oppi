import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { join } from "node:path";
import { afterEach, beforeAll, beforeEach, vi } from "vitest";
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
import {
  LiveDoc,
  type ConversationId,
  type Harness,
  type TaskId,
} from "@earendil-works/pi-durable";
import { SubagentPill, Subagents } from "../../plugins/subagents/contract.js";
import { subagentsPage } from "../../plugins/subagents/view.js";
import { isLive, type Subagent } from "../../plugins/subagents/subagents.js";
import type { ViewSessionTarget } from "../../src/plugin-views.js";
import { DurableHarness, SessionHost } from "../../src/durable-harness.js";
import { durableStoreSqlitePath } from "../../src/durable-store.js";
import { SessionManager } from "../../src/sessions.js";
import { Storage } from "../../src/storage.js";
import type { ServerConfig, ServerMessage, Session } from "../../src/types.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "../harness/durable-boot.js";
import { featuresOn } from "../harness/durable-features.js";
import { makeTempDir } from "../harness/temp-dir.js";

const realSetTimeout = globalThis.setTimeout;

export const managers: SessionManager[] = [];
const gates: Array<() => void> = [];

/** Register per-file plugin boot, isolated PI_CODING_AGENT_DIR, and manager/gate teardown. */
export function installDurableSessionsHooks(): void {
  const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
  beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);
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
}

/** A scripted model call parks on `wait()` until the test opens it, or the call is aborted. */
export function gate() {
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

export function textOf(message: Message | undefined): string {
  if (!message) return "";
  if (typeof message.content === "string") return message.content;
  return message.content.flatMap((part) => (part.type === "text" ? [part.text] : [])).join("");
}

/** The scripted model answers each request by its newest non-system message. */
export function model(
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

export const toolCall = (name: string, args: Record<string, unknown>) =>
  fauxAssistantMessage([fauxToolCall(name, args)], { stopReason: "toolUse" });
/** A call of the subagent tool of `action` (`subagent__spawn`, ...), as a model makes it. */
export const subagentCall = (action: string, args: Record<string, unknown> = {}) =>
  toolCall(`subagent__${action}`, args);
export const spawnCall = (args: Record<string, unknown>) => subagentCall("spawn", args);

/** Run git in `cwd` for a test fixture's repo, as the worktree tests do. */
export function gitIn(cwd: string, args: string[]): string {
  return execFileSync("git", args, { cwd, encoding: "utf8" }).trim();
}

/** A repository of its own with one commit: the folder of a second workspace. */
export function otherRepo(): string {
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

export async function fixture(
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
export type Fixture = Awaited<ReturnType<typeof fixture>>;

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

export const conversationOf = (storage: Storage, session: Session | string) =>
  storage.getSession(typeof session === "string" ? session : session.id)!.serverDurable!
    .conversationId as ConversationId;

/**
 * The one test that waits on the pill's rows: it starts ten children, one of them again, and reads
 * the pill, a plugin document the widget writes on its own tick, a pass at a time rather than on an
 * event. That is about a second idle, and several times that while other suites load the host.
 */
export const MANY_SESSIONS_TIMEOUT_MS = 30_000;

export async function until(check: () => boolean | Promise<boolean>, what: string): Promise<void> {
  for (let tries = 0; tries < 500; tries += 1) {
    if (await check()) return;
    await new Promise((resolve) => realSetTimeout(resolve, 20));
  }
  throw new Error(`Timed out waiting for ${what}`);
}

export type ToolResult = {
  toolName: string;
  isError?: boolean;
  details?: Record<string, unknown>;
  text: string;
};

/** The tool results of a conversation, oldest first. */
export async function toolResults(harness: Harness, id: ConversationId): Promise<ToolResult[]> {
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

/** The subagent tool call of a conversation's current tool round, from its `pi.live`. */
export const subagentSlot = async (harness: Harness, id: ConversationId) =>
  (await harness.snapshot(LiveDoc, id, context))?.tools?.find((slot) =>
    slot.name.startsWith("subagent__"),
  );

export const userTexts = async (harness: Harness, id: ConversationId): Promise<string[]> =>
  (await (await harness.conversation(id, context))!.entries({}, 200, undefined, context)).items
    .toReversed()
    .flatMap((entry) => (entry.model?.[0]?.role === "user" ? [textOf(entry.model[0])] : []));

/** The children's reports a parent received, oldest first, as the model reads them. */
export const reports = async (harness: Harness, id: ConversationId): Promise<string[]> =>
  (await userTexts(harness, id)).filter((text) => text.includes("finished, no reply needed"));

/** Request ids of a conversation's submissions, oldest first, read from the Harness database. */
export function requestIds(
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

/** The parent chat as its subagents view's target: what the app's watch and taps reach. */
export function chatTarget(f: Fixture): ViewSessionTarget {
  const found = f.manager.viewSessions().find(f.parent.id);
  if (!found || !("target" in found) || !found.target) throw new Error("the chat is no target");
  return found.target;
}

/** Whether the chat shows the subagents pill: some child needs you or works. */
export const pillShown = (rows: readonly Subagent[]): boolean => rows.some(isLive);

/** The page the view draws for `rows`. */
export function drawnPage(rows: Subagent[], threadSessionId?: string) {
  return subagentsPage({ rows, ...(threadSessionId ? { threadSessionId } : {}) });
}

/** The page's child rows in order, section by section. */
export function drawnRows(rows: Subagent[]): string[] {
  return drawnPage(rows).sections.flatMap((section) => section.rows.map((row) => row.id));
}

/** The section headers a drawn page shows, in order. */
export function drawnHeadings(rows: Subagent[], threadSessionId?: string): string[] {
  return drawnPage(rows, threadSessionId).sections.map((section) => section.header ?? "");
}

/** The pill's rows as its watcher wrote them: what the version 2 surface draws from. */
export async function pillRowsOf(harness: Harness, parent: ConversationId): Promise<Subagent[]> {
  return (await harness.snapshot(SubagentPill, parent, context))?.rows ?? [];
}

let pillPasses = 0;

/**
 * A causal barrier for a "nothing happens" check: give child `name` a new icon in `parent`'s
 * subagents list, then wait for the pill watcher's pass that writes it to the pill. That pass
 * reads the state of every child, and in the same commit signals each follower that parked on
 * another state of it and drops it from `Subagents.followers`. Each `followers` entry must be
 * registered under its child before the pass and still hold that registration after it: the
 * watcher did not wake it. A woken follower that parks again registers a new round's key, so a
 * wake and re-park in between fails too.
 */
export async function pillPass(
  harness: Harness,
  parent: ConversationId,
  name: string,
  followers: readonly { task: TaskId; child: ConversationId }[] = [],
): Promise<void> {
  const registered = async (): Promise<string[]> => {
    const registry = (await harness.snapshot(Subagents, parent, context))?.followers ?? {};
    return followers.map(
      ({ task, child }) =>
        registry[String(child)]?.find((entry) => entry.task === task)?.key ?? "none",
    );
  };
  const before = await registered();
  if (before.includes("none")) throw new Error("a follower is not parked before the pass");
  const icon = `pass-${(pillPasses += 1)}`;
  await harness.commit(async (tx) => {
    (await tx.doc(Subagents, parent)).children[name]!.icon = icon;
  }, context);
  await until(
    async () =>
      (await pillRowsOf(harness, parent)).some(
        (row) => row.title === name && row.icon?.kind === "emoji" && row.icon.value === icon,
      ),
    "the pill watcher's pass",
  );
  const after = await registered();
  followers.forEach(({ task }, index) => {
    if (after[index] !== before[index])
      throw new Error(`the watcher woke follower ${task}: ${before[index]} -> ${after[index]}`);
  });
}
