import { BACKGROUND_CONTEXT, type Context } from "@earendil-works/chord/context";
import {
  ModelRegistry,
  ModelRuntime,
  SettingsManager,
  getAgentDir,
} from "@earendil-works/pi-coding-agent";
import {
  AgentDoc,
  Harness,
  InboxDoc,
  SessionFailed,
  defineDoc,
  type AnyTask,
  type Extension,
  type HarnessSettings,
  type Conversation,
  type ConversationId,
  type DocumentReader,
  type EntryId,
  type RegistryReader,
  type ReportInfo,
  type Storage,
  type SubmissionId,
  type TaskGraph,
  type TaskId,
  type Tx,
} from "@earendil-works/pi-durable";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { CodingTools, FitImages } from "./coding-tools.js";
import { createCodemodeExtension } from "@earendil-works/pi-durable/codemode";
import { CodemodeSandbox } from "@earendil-works/pi-codemode";
import { durableCodemode } from "./durable-prompt-sections.js";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { rm } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExecutionEnv } from "@earendil-works/pi-durable/env";
import { DurableJobs } from "../plugins/background-jobs/contract.js";
import { controlConversationExtensions } from "./durable-control-conversation.js";
import { GondolinExecutionEnv } from "./durable-gondolin-env.js";
import {
  SESSION_REPORTER_TASK,
  bindOppiHost,
  wakingTasks,
  type OppiDurableHost,
  type OppiLiveStreams,
  type OppiSessionActivity,
  type OppiToolLiveStream,
} from "./durable-extension-api.js";
import type { DurableToolRows } from "./durable-classic-events.js";
import type { DurableControlCli } from "./durable-control-cli.js";
import { fileToolsHost } from "./durable-file-tools-host.js";
import { cancelAllUI } from "./durable-ui.js";
import { writeFileAtomic } from "./storage/atomic-file.js";
import type { PluginRuntime } from "./oppi-v1.js";
import {
  PluginHost,
  type LoadedPlugin,
  type PluginCatalog,
  type PluginIssue,
} from "./plugin-host.js";
import type { DurableMcp } from "./durable-mcp.js";
import { DurableAgentController } from "./durable-agent-controller.js";
import { OppiAgentDoc, pluginAllowedIn } from "./durable-agent.js";
import {
  attachConversationStream,
  readOlderConversationEntries,
  type ConversationStreamSubscription,
} from "./durable-conversation-stream.js";
import type { NoticeSource } from "./notices.js";
import type { MessageMediaStoreScope } from "./durable-conversation-view.js";
import { DurableModels } from "./durable-models.js";
import { createLogger } from "./logger.js";
import type { MobileRendererRegistry } from "./mobile-renderer.js";
import { safeErrorMessage } from "./log-utils.js";
import type { DurableThreads } from "./durable-threads.js";
import type { SessionNotifyPort } from "./session-push-notifier.js";
import { surfaceConversation, type SurfacePublisher } from "./durable-surface.js";
import type { SurfaceLoop } from "./session-surfaces.js";
import type { LiveVoiceRuntimePort } from "./live-voice-speech.js";
import { LIVE_VOICE_EXTENSION } from "../plugins/live-voice/contract.js";
import { NOTIFY_EXTENSION } from "../plugins/notify/contract.js";
import { OPPI_CALLER_SESSION_ID_ENV } from "./session-caller-identity.js";
import { properLockfile } from "./pi-lockfile.js";
import { DURABLE_STORE_LOCK_STALE_MS } from "./durable-store-lock.js";
import { DurableSessionDoc } from "./durable-session-doc.js";
import { mcpForPlugins } from "./mcp-service.js";
import { dictionaryForPlugins, skillsForPlugins } from "./server-resource-service.js";
import { serverMetricsForPlugins } from "./server-metrics-history.js";
import { requireDurableStoreId } from "./session-runtime-capabilities.js";
import type {
  ConversationStreamServerMessage,
  DurableExtensionSwitches,
  Session,
} from "./types.js";

/** Persist the execution boundary so a resumed conversation cannot change runtime. */
export const DurableRuntime = defineDoc<{
  kind: "host" | "sandbox";
  workspaceId?: string;
  /**
   * The worktree this conversation's files live in, when it runs in one: a `subagent spawn`
   * with `worktree`. The child's Session row takes its `worktreeId` from here, so the crash
   * re-bind finds it without a new argument.
   */
  worktreeId?: string;
}>({
  kind: "oppi.execution-runtime",
  version: 1,
  scope: "conversation",
  history: "latest",
  fork: "initial",
  initial: () => ({ kind: "host" }),
  // Written once, when the conversation binds its runtime.
  checkpointWhen: () => false,
});

const log = createLogger({ base: { component: "durable_harness" } });

const STORE_ID = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
/**
 * Waits before each reopen of a store whose Harness failed. pi-durable fails the Harness on any
 * storage error and does not retry; commits are atomic, so a reopen recovers what was committed.
 * A store that cannot reopen after these is given up, so a broken disk does not loop forever.
 */
const RECOVERY_DELAYS_MS = [0, 1_000, 5_000];
/** VM memory of one codemode script; the VM runs in a worker of the server process. */
const CODEMODE_SCRIPT_MEMORY_LIMIT_BYTES = 256 * 1024 * 1024;
/** Codemode script VMs running at once on this server, across every durable session. */
const MAX_CODEMODE_SCRIPTS = 8;
const METADATA_FILE = "meta.json";
const STORAGE_FILE = "session.sqlite";
/**
 * The store's proper-lockfile directory, inside the store directory. As a `<storeId>.lock`
 * sibling it was the newest entry under the sessions root (each refresh touches its mtime), so
 * a reader that opened `session.sqlite` in "the latest store" created that file inside the live
 * lock: the next refresh saw a changed mtime and the store lost its lock.
 */
const LOCK_DIR = ".lock";
/**
 * Present in a closed store's directory only when `SessionHost.close` finished killing every
 * running invocation and cleaning up every sandbox env without error. Removed when the store next
 * opens, so a crash or failed guest kill leaves it absent.
 */
const CLEAN_CLOSE_FILE = ".clean-close";

function setCleanClose(directory: string, storeId: string, present: boolean): void {
  const path = join(directory, CLEAN_CLOSE_FILE);
  try {
    if (present) writeFileSync(path, "", { mode: 0o600 });
    else rmSync(path, { force: true });
  } catch (error) {
    log.warn(
      present ? "durable_store.clean_close_write_failed" : "durable_store.clean_close_clear_failed",
      {
        storeId,
        error: safeErrorMessage(error),
      },
    );
  }
}

/** The store and conversation each execution env the server made runs; one env, one conversation. */
const conversationsByEnv = new WeakMap<
  ExecutionEnv,
  { host: SessionHost; conversationId: ConversationId }
>();

/** The session host and conversation `env` runs, when the server made it. */
export function conversationOfEnv(
  env: ExecutionEnv | undefined,
): { host: SessionHost; conversationId: ConversationId } | undefined {
  return env ? conversationsByEnv.get(env) : undefined;
}

export function durableSessionsRoot(dataDir: string): string {
  return join(dataDir, "durable", "sessions");
}

export function durableStoreDir(dataDir: string, storeId: string): string {
  return join(durableSessionsRoot(dataDir), storeId);
}

export function durableStoreSqlitePath(dataDir: string, storeId: string): string {
  return join(durableStoreDir(dataDir, storeId), STORAGE_FILE);
}

export function durableStoreLockPath(dataDir: string, storeId: string): string {
  return join(durableStoreDir(dataDir, storeId), LOCK_DIR);
}

export function assertDurableStoreId(storeId: string): void {
  if (!STORE_ID.test(storeId)) throw new Error(`Invalid durable store id: ${storeId}`);
}

/** Remove closed store `storeId`: its SQLite file, with every conversation in it, and meta.json. */
export async function removeDurableStore(dataDir: string, storeId: string): Promise<void> {
  assertDurableStoreId(storeId);
  await rm(durableStoreDir(dataDir, storeId), { recursive: true, force: true });
}

export interface DurableStoreMeta {
  createdAt: number;
  cwd: string;
  name?: string;
  workspaceId?: string;
  agent?: { id: string; version: number };
}

export function durableStoreMetaFromSession(session: Session, cwd: string): DurableStoreMeta {
  const agent =
    session.launch?.agentId !== undefined
      ? {
          id: session.launch.agentId,
          version: session.launch.agentVersion ?? 0,
        }
      : undefined;
  return {
    createdAt: session.createdAt,
    cwd,
    ...(session.name ? { name: session.name } : {}),
    ...(session.workspaceId ? { workspaceId: session.workspaceId } : {}),
    ...(agent ? { agent } : {}),
  };
}

/** A plugin's durable extension, by its extension name. */
export interface DurableExtensionSummary {
  /** The plugin's name, as its row on the extension list has it. */
  name: string;
  /** The plugin's facet file. */
  entry: string;
  runtimes: readonly PluginRuntime[];
  tools: string[];
  /** One of Oppi's built-in plugins rather than one of the owner's. */
  builtIn: boolean;
  /** A built-in the server cannot run without: it cannot be disabled. */
  required: boolean;
}

/** A plugin, folder, or file that failed to load, or was left out on purpose. */
export interface DurableExtensionIssue {
  /** The file or folder that failed. */
  entry: string;
  message: string;
  /** The plugin's name, when the issue is one plugin's. */
  plugin?: string;
}

/** What one load of the plugins did to the registry. */
export interface DurableExtensionReport {
  /** Installed from this load; a name that was already installed was replaced in place. */
  loaded: DurableExtensionSummary[];
  /** Failed to load this time; the previously loaded code stays installed. */
  kept: DurableExtensionSummary[];
  /** Installed before, and no longer provided by any plugin: uninstalled. */
  removed: string[];
  skipped: DurableExtensionIssue[];
  errors: DurableExtensionIssue[];
}

function summarize(loaded: LoadedPlugin): DurableExtensionSummary {
  return {
    name: loaded.name,
    entry: loaded.facet,
    runtimes: loaded.runtimes,
    tools: (loaded.extension.tools ?? []).map((tool) => tool.name),
    builtIn: loaded.source === "built-in",
    required: loaded.required,
  };
}

function issueOf(issue: PluginIssue): DurableExtensionIssue {
  return {
    entry: issue.path,
    message: issue.message,
    ...(issue.plugin ? { plugin: issue.plugin } : {}),
  };
}

/** Oppi's built-in plugins (`server/plugins`), next to `src/` in the source tree and the build. */
export const BUILT_IN_PLUGINS_DIR = fileURLToPath(new URL("../plugins/", import.meta.url));

/**
 * The core: the built-in plugins a durable session needs to match plain Pi (`ls`, `find`, `grep`;
 * AGENTS.md, Skills and Oppi's appends). They load first or the runtime does not open, are always
 * on, and cannot be removed or replaced. Every other built-in is a feature: the code that names
 * one (Oppi Control's selection, `subagent`, `speak`) works without it, and the owner may turn it
 * off, remove it, or replace it with a plugin of their own.
 */
const REQUIRED_PLUGINS: ReadonlySet<string> = new Set(["oppi-file-tools", "oppi-project-context"]);

/**
 * Built-in plugins that ship off, by plugin name: a bare session is plain Pi, so every feature that
 * adds a tool or prompt text is opted into: `ask`, background jobs (without it `bash` is Pi's),
 * `subagent` and the SQL explorer; the examples plugin authors read and copy; and
 * `cached-compaction`, which changes how a session's compactions are summarized. A session
 * without a saved Agent selects one only while the server config lists its extension in
 * `experimental.durableExtensions.enabled`; the `disabled` list is for every other plugin. A saved
 * Agent selects the feature plugins it names (`agentBuiltIns`). `oppi-notify` is not one: it
 * follows push, on for a top-level session while a device takes agent messages. A config.json
 * from before these shipped off keeps the ones it had on (`storage/config-store.ts`).
 */
const OFF_BY_DEFAULT_PLUGINS: ReadonlySet<string> = new Set([
  "ask",
  "background-jobs",
  "subagents",
  "oppi-sql-explorer",
  "oppi-cached-compaction",
  "oppi-example-board",
  "oppi-example-bookmarks",
  "oppi-example-release-notes",
  "oppi-example-shelf",
]);

/** Selected only by Oppi Control sessions, never by default. */
const CONTROL_EXTENSION = "oppi.control";
/** Offers `subagent`; a session selects it only when it may spawn. */
const SESSIONS_EXTENSION = "oppi.sessions";
/** Offers `ask`. */
const ASK_EXTENSION = "ask";
/**
 * Built-ins no default selection carries: Oppi Control's, and `oppi.live-voice`,
 * which `DurableBackend` enrolls only while a Live Voice call is attached.
 */
const NEVER_DEFAULT = new Set([CONTROL_EXTENSION, LIVE_VOICE_EXTENSION]);

/**
 * The Session bound to a store's conversation: which Session a conversation's host bash reports,
 * which Session `notify` sends for, and what `oppiHost().surfaces` publishes into.
 */
export interface DurableSessionBinding {
  sessionIdOf(storeId: string, conversationId: ConversationId): string | undefined;
  surfacesFor(storeId: string, conversationId: ConversationId): SurfaceLoop | undefined;
}

/** The publisher handed out for each Session loop: one object per loop, so panels can key by it. */
const loopPublishers = new WeakMap<SurfaceLoop, SurfacePublisher>();

/**
 * What `oppiHost().sessionActivity` and `sessionSurfaces` read of an Oppi Session: the files it
 * changed (relative to its working folder) and its subagent Sessions, and its store.
 */
export interface DurableSessionRecords {
  activity(sessionId: string): Promise<OppiSessionActivity | undefined>;
  storeIdOf(sessionId: string): string | undefined;
}

/** What `oppiHost().sessionName` reads and writes: the name of an Oppi Session. */
export interface DurableSessionNaming {
  name(sessionId: string): string | undefined;
  setName(sessionId: string, name: string): Promise<void>;
}

/** Resolve the open store host for a conversation's Oppi Session, via `DurableSessionDoc`. */
async function sessionHostOf(
  api: DocumentReader & { readonly conversationId: ConversationId },
  context: Context,
): Promise<SessionHost | undefined> {
  const bound = boundSessionActivity;
  if (!bound) return undefined;
  const sessionId = (await api.snapshot(DurableSessionDoc, api.conversationId, context))?.sessionId;
  const storeId = sessionId ? bound.records.storeIdOf(sessionId) : undefined;
  return storeId ? bound.runtime.host(storeId) : undefined;
}

/**
 * What Oppi's built-ins get from `oppiHost()`: the subagent and control hosts scoped to the
 * conversation that runs a tool call's env, and the file tools over the host or a sandbox VM. One object for
 * every runtime of the process, bound once before the first package loads.
 */
const durableHost: OppiDurableHost = {
  mcp: mcpForPlugins,
  skills: skillsForPlugins,
  dictionary: dictionaryForPlugins,
  serverMetrics: serverMetricsForPlugins,
  sessions: (env) => {
    const caller = conversationOfEnv(env);
    return caller?.host.runtime.boundThreads?.forCaller(caller.host, caller.conversationId);
  },
  control: (env) => {
    const caller = conversationOfEnv(env);
    return caller?.host.runtime.boundControl?.forConversation(
      caller.host.storeId,
      caller.conversationId,
    );
  },
  notify: (env) => {
    const caller = conversationOfEnv(env);
    if (!caller) return undefined;
    const { runtime } = caller.host;
    const port = runtime.boundNotify;
    const sessionId = runtime.sessionIdOf(caller.host.storeId, caller.conversationId);
    return port && sessionId ? (input) => port.notify(sessionId, input) : undefined;
  },
  surfaces: (env) => {
    const caller = conversationOfEnv(env);
    return caller?.host.surfacesFor(caller.conversationId);
  },
  liveVoice: (env) => {
    const caller = conversationOfEnv(env);
    if (!caller) return undefined;
    const { runtime } = caller.host;
    const port = runtime.boundLiveVoice;
    const sessionId = runtime.sessionIdOf(caller.host.storeId, caller.conversationId);
    return port && sessionId ? (text) => port.spoke(sessionId, text) : undefined;
  },
  liveStreams: (env) => conversationOfEnv(env)?.host.runtime.boundLiveStreams,
  sessionName: async (api, context) => {
    const naming = boundSessionNaming;
    if (!naming) return undefined;
    const sessionId = (await api.snapshot(DurableSessionDoc, api.conversationId, context))
      ?.sessionId;
    return sessionId
      ? {
          sessionId,
          get: () => naming.name(sessionId),
          set: (name) => naming.setName(sessionId, name),
        }
      : undefined;
  },
  sessionActivity: async (api, context) => {
    const bound = boundSessionActivity;
    if (!bound) return undefined;
    const sessionId = (await api.snapshot(DurableSessionDoc, api.conversationId, context))
      ?.sessionId;
    const activity = sessionId ? await bound.records.activity(sessionId) : undefined;
    // Only the documented fields: nothing a binding adds reaches a plugin.
    return activity
      ? {
          sessionId: activity.sessionId,
          changedFiles: activity.changedFiles,
          children: activity.children,
        }
      : undefined;
  },
  sessionSurfaces: async (api, context) =>
    (await sessionHostOf(api, context))?.surfacesFor(api.conversationId),
  sessionLiveStreams: async (api, context) => {
    const host = await sessionHostOf(api, context);
    const streams = host?.runtime.boundLiveStreams;
    const rows = host?.toolRows.get(api.conversationId);
    if (!streams || !rows) return undefined;
    const { publish, viewers } = streams;
    return Object.freeze({
      publish,
      viewers,
      showOnRunningCall: ({ name, label }: OppiToolLiveStream) =>
        rows.showLiveStream({ name: String(name), ...(label ? { label: String(label) } : {}) }),
    });
  },
  wakeSession: async (api, submit, context) => {
    const threads = boundSessionActivity?.runtime.boundThreads;
    if (!threads) return undefined;
    const sessionId = (await api.snapshot(DurableSessionDoc, api.conversationId, context))
      ?.sessionId;
    return sessionId ? threads.activate(sessionId, submit) : undefined;
  },
  storeClosedCleanly: async (api, context) =>
    (await sessionHostOf(api, context))?.closedCleanly ?? false,
  files: fileToolsHost,
};
/** The one naming port of the process, like the host that exposes it. */
let boundSessionNaming: DurableSessionNaming | undefined;
/** The one activity port of the process and the runtime whose loops it hands out. */
let boundSessionActivity: { records: DurableSessionRecords; runtime: DurableHarness } | undefined;
let durableHostBound = false;

function readStoreMeta(directory: string): DurableStoreMeta | undefined {
  const path = join(directory, METADATA_FILE);
  if (!existsSync(path)) return undefined;
  let value: unknown;
  try {
    value = JSON.parse(readFileSync(path, "utf8"));
  } catch (error) {
    throw new Error("Durable store meta.json is invalid", { cause: error });
  }
  if (typeof value !== "object" || value === null) {
    throw new Error("Durable store meta.json is invalid");
  }
  const record = value as { createdAt?: unknown; cwd?: unknown };
  if (typeof record.createdAt !== "number" || typeof record.cwd !== "string") {
    throw new Error("Durable store meta.json is invalid");
  }
  const meta: DurableStoreMeta = { createdAt: record.createdAt, cwd: record.cwd };
  const name = (value as { name?: unknown }).name;
  if (typeof name === "string") meta.name = name;
  const workspaceId = (value as { workspaceId?: unknown }).workspaceId;
  if (typeof workspaceId === "string") meta.workspaceId = workspaceId;
  const agent = (value as { agent?: unknown }).agent;
  if (
    typeof agent === "object" &&
    agent !== null &&
    typeof (agent as { id?: unknown }).id === "string" &&
    typeof (agent as { version?: unknown }).version === "number"
  ) {
    meta.agent = {
      id: (agent as { id: string }).id,
      version: (agent as { version: number }).version,
    };
  }
  return meta;
}

function writeStoreMeta(directory: string, meta: DurableStoreMeta): void {
  const body: Record<string, unknown> = { createdAt: meta.createdAt, cwd: meta.cwd };
  if (meta.name !== undefined) body.name = meta.name;
  if (meta.workspaceId !== undefined) body.workspaceId = meta.workspaceId;
  if (meta.agent !== undefined) body.agent = meta.agent;
  // Durable: without meta.json a store the server just created cannot be opened again.
  writeFileAtomic(join(directory, METADATA_FILE), `${JSON.stringify(body, null, "\t")}\n`, {
    durable: true,
  });
}

/**
 * One socket's transcript stream; re-attached from its cursor when the store recovers or its
 * room fails.
 */
interface TranscriptStream {
  readonly id: ConversationId;
  readonly options: Omit<
    Parameters<typeof attachConversationStream>[0],
    "harness" | "conversationId" | "afterEntryId"
  >;
  subscription: ConversationStreamSubscription;
}

/** The session services `SessionHost` keeps for one opened Harness. */
interface HostServices {
  harness: Harness;
  /** Shared by every conversation's `DurableModels`. */
  registry: ModelRegistry;
  conversations: Map<
    ConversationId,
    { conversation: Conversation; controller?: DurableAgentController; models?: DurableModels }
  >;
}

/**
 * One open pi-durable store: the directory lock, sqlite, Harness, resume gate,
 * sandbox envs, MCP connections, and live-task watch of that tree, plus the session services of
 * its conversations: `controller` (input and run control), `models`, and `transcript`. They take
 * the Harness, the conversation, and this host only; `DurableBackend` delegates to them.
 */
export class SessionHost {
  private opening?: Promise<{ harness: Harness; models: ModelRuntime }>;
  private closed = false;
  /** Whether the store's previous close left `.clean-close`, captured and cleared in `openInner`. */
  private previousCloseClean = false;
  private harnessStorage?: Storage;
  private resumeHeld: boolean;
  /** Waiters for the scheduling gate to open (`whenResumed`). */
  private readonly resumeWaiters: Array<() => void> = [];
  private readonly pausedAborts = new Set<Promise<void>>();
  private readonly sandboxEnvs = new Map<ConversationId, ExecutionEnv>();
  private readonly mcps = new Map<string, DurableMcp>();
  private releaseLock?: () => Promise<void>;
  /** The current lock acquisition; a compromise report for any other one is stale. */
  private lockToken?: object;
  private readonly holds: string[] = [];
  /** The task graph as last observed. */
  private taskGraph?: TaskGraph;
  private stopTaskGraph?: () => void;
  private closing?: Promise<void>;
  private idleCloseTimer: ReturnType<typeof setImmediate> | undefined;
  /** Set when the Harness opens, dropped on close. */
  private services?: HostServices;
  /** Set while a failed Harness is torn down and the store reopened. */
  private recovering?: Promise<unknown>;
  /** The last reopen error once recovery gave up; this host never opens again. */
  private abandoned?: unknown;
  /**
   * A Harness that began closing while it was this host's, so a storage error failed it.
   * Known when the close begins, before `closed` settles: the call that hit the error gets the
   * raw error, not `SessionFailed`, and recovery starts only after tasks are joined.
   */
  private failingHarness?: Harness;
  private readonly transcripts = new Set<TranscriptStream>();
  /** Each attached conversation's tool rows (its `DurableBackend` events), for `sessionLiveStreams`. */
  readonly toolRows = new Map<ConversationId, DurableToolRows>();

  constructor(
    readonly runtime: DurableHarness,
    readonly storeId: string,
    readonly directory: string,
    readonly meta: DurableStoreMeta,
    holdResume: boolean,
  ) {
    this.resumeHeld = holdResume;
  }

  /**
   * What `oppiHost().surfaces(env)` hands a plugin for conversation `id`: the surface loop of the
   * Session bound to it, with that conversation's reads and commits for a panel's `load` and its
   * actions, which run outside any task. The same object for as long as the loop lives, so a panel
   * keeps its state per chat by it. Undefined while no live Session is bound to `id`.
   */
  surfacesFor(id: ConversationId): SurfacePublisher | undefined {
    const loop = this.runtime.surfacesFor(this.storeId, id);
    if (!loop) return undefined;
    let publisher = loopPublishers.get(loop);
    if (!publisher) {
      const conversation = surfaceConversation(id, async () => (await this.open()).harness);
      publisher = Object.freeze({
        publish: loop.publish,
        dismiss: loop.dismiss,
        conversation: Object.freeze(conversation),
      });
      loopPublishers.set(loop, publisher);
    }
    return publisher;
  }

  /** Close the session's previous MCP before opening its next one, which reuses the extension name. */
  async replaceMcp(
    sessionId: string,
    open: () => Promise<DurableMcp | undefined>,
  ): Promise<DurableMcp | undefined> {
    await this.closeMcp(sessionId);
    if (this.closed) return undefined;
    const mcp = await open();
    if (mcp) this.mcps.set(sessionId, mcp);
    return mcp;
  }

  async closeMcp(sessionId: string): Promise<void> {
    const mcp = this.mcps.get(sessionId);
    this.mcps.delete(sessionId);
    await mcp?.close();
  }

  /**
   * Read a prompt resource (a `/skill:` file) through the conversation's sandbox VM, with the
   * discovery cap (`GondolinExecutionEnv.readSkillFile`). Fails when no VM is bound.
   */
  async readSandboxTextFile(id: ConversationId, path: string): Promise<string> {
    const env = this.sandboxEnvs.get(id);
    if (!(env instanceof GondolinExecutionEnv)) throw new Error("The sandbox VM is not ready");
    return env.readSkillFile(path, BACKGROUND_CONTEXT);
  }

  bindSandboxEnv(id: ConversationId, env: ExecutionEnv): void {
    // A stopped projection can reattach while conversation-owned jobs still run.
    if (!this.sandboxEnvs.has(id)) this.sandboxEnvs.set(id, env);
    conversationsByEnv.set(env, { host: this, conversationId: id });
  }

  async unbindSandboxEnv(id: ConversationId, force = false): Promise<void> {
    if (!force && this.opening) {
      const { harness } = await this.opening;
      const jobs = await harness.snapshot(DurableJobs, id, BACKGROUND_CONTEXT);
      if (jobs?.jobs.some((job) => !job.delivered)) return;
    }
    const env = this.sandboxEnvs.get(id);
    await env?.cleanup(BACKGROUND_CONTEXT);
    this.sandboxEnvs.delete(id);
  }

  get isResumeHeld(): boolean {
    return this.resumeHeld;
  }

  assertSchedulingReady(): void {
    if (this.resumeHeld) {
      throw Object.assign(
        new Error(
          "Server durable startup is still resolving conversations; retry this command after startup completes",
        ),
        { code: "server_durable_startup_pending", retryable: true },
      );
    }
  }

  async abortConversation(id: ConversationId): Promise<void> {
    if (this.runtime.shuttingDown) {
      await this.abortConversations(new Set([id]));
      return;
    }
    if (this.resumeHeld) await this.abortConversations(new Set([id]));
    else {
      const { harness } = await this.open();
      await (await harness.conversation(id, BACKGROUND_CONTEXT))?.abort(BACKGROUND_CONTEXT);
    }
    const { harness } = await this.open();
    // Bash runs under a background-capable task before promotion, but Stop
    // still owns that foreground execution. Join its abort protocol so guest
    // kill confirmation cannot race the live-doc observer's cancellation.
    if (!this.resumeHeld) {
      const jobs = await harness.snapshot(DurableJobs, id, BACKGROUND_CONTEXT);
      const foreground =
        jobs?.jobs.filter((job) => job.decision === "waiting" && !job.delivered) ?? [];
      for (const job of foreground) await harness.abortTask(job.taskId, BACKGROUND_CONTEXT);
      await Promise.all(
        foreground.map((job) => harness.waitForTask(job.taskId, BACKGROUND_CONTEXT)),
      );
    }
    const conversation = await harness.conversation(id, BACKGROUND_CONTEXT);
    await conversation?.commit((tx) => cancelAllUI(tx, id), BACKGROUND_CONTEXT);
    // Confirm the guest kill boundary independently, without cleanup() killing
    // conversation-owned background executions that ordinary Stop excludes.
    const env = this.sandboxEnvs.get(id);
    if (env instanceof GondolinExecutionEnv) await env.confirmCancelledCalls();
  }

  /**
   * Whether conversation `id` still waits on work that reports back into it: a background
   * child's reporter, or a background job not yet delivered. Stopping the session aborts the
   * reporters, so the idle timeout waits for these.
   */
  async hasPendingWake(id: ConversationId): Promise<boolean> {
    return (await this.pendingWakers(id)).length > 0;
  }

  /**
   * The tasks behind `hasPendingWake`: conversation `id`'s live reporters and its background
   * jobs not yet delivered. Each one ends; tickers (pills, working words) are not among them.
   * A parent's reporter waits on these of its child to report the child's later answers.
   * A blocked task (no registered definition can run it) does not end by itself, so it is not
   * among them either: it would hold the idle timeout forever.
   */
  async pendingWakers(id: ConversationId): Promise<TaskId[]> {
    if (!this.opening || this.closed || this.closing) return [];
    const { harness } = await this.opening;
    const live = await harness.inspect(BACKGROUND_CONTEXT);
    const blocked = new Set<number>(
      live.tasks.flatMap(({ record, state }) => (state.kind === "blocked" ? [record.id] : [])),
    );
    const jobs = await harness.snapshot(DurableJobs, id, BACKGROUND_CONTEXT);
    return wakingTasks(
      id,
      live.tasks.map(({ record }) => record),
      jobs,
    ).filter((task) => !blocked.has(task));
  }

  /**
   * Stop (not composer abort) of a session: its background children's reporters would
   * submit a follow-up and start a new turn on the stopped conversation. Aborts only
   * those reporters; the children, and background jobs, keep running.
   */
  async abortSessionReporters(id: ConversationId): Promise<void> {
    const { harness } = await this.open();
    const live = await harness.inspect(BACKGROUND_CONTEXT);
    for (const { record } of live.tasks)
      if (record.conversationId === id && record.kind === SESSION_REPORTER_TASK)
        await harness.abortTask(record.id, BACKGROUND_CONTEXT);
  }

  async resume(): Promise<void> {
    if (!this.resumeHeld && this.opening) (await this.opening).harness.resume();
  }

  async releaseResume(): Promise<void> {
    // Stops of already attached projections may still be committing their
    // cancellation marks. Join them before opening the scheduling gate.
    while (this.pausedAborts.size) await Promise.all([...this.pausedAborts]);
    this.resumeHeld = false;
    await this.resume();
    for (const resumed of this.resumeWaiters.splice(0)) resumed();
  }

  /**
   * Resolves once startup opened the scheduling gate, at once when it is open. Work that asks
   * for progress (a submission) waits for it: it would otherwise resume the Harness early.
   */
  whenResumed(): Promise<void> {
    if (!this.resumeHeld) return Promise.resolve();
    return new Promise((resolve) => this.resumeWaiters.push(resolve));
  }

  /** Storage `open()` retained. Absent until the Harness storage exists. */
  get storage(): Storage {
    if (!this.harnessStorage) throw new Error("Server durable store is not open");
    return this.harnessStorage;
  }

  /**
   * Test seam: use this Harness instead of opening session.sqlite. Production
   * always goes through `open()` / the directory lock.
   */
  bindOpenedHarness(harness: Harness, storage: Storage, models: ModelRuntime): void {
    if (this.opening) throw new Error("Server durable store is already opening");
    this.harnessStorage = storage;
    this.opening = this.watchTaskGraph(harness).then(() => this.opened(harness, models));
  }

  retain(reason: string): () => void {
    this.holds.push(reason);
    this.cancelIdleClose();
    let released = false;
    return () => {
      if (released) return;
      released = true;
      const index = this.holds.indexOf(reason);
      if (index >= 0) this.holds.splice(index, 1);
      if (this.holds.length === 0) {
        void this.retireIdleTickers()
          .catch((error) => {
            log.error("durable_store.idle_ticker_abort_failed", {
              storeId: this.storeId,
              error: safeErrorMessage(error),
            });
          })
          .then(() => this.maybeClose());
        return;
      }
      this.maybeClose();
    };
  }

  /** The one input and run controller of conversation `id` while this host is open. */
  async controller(id: ConversationId): Promise<DurableAgentController> {
    const { harness, entry } = await this.serviceEntry(id);
    return (entry.controller ??= new DurableAgentController(harness, entry.conversation, this));
  }

  /** The one model and thinking service of conversation `id` while this host is open. */
  async models(id: ConversationId): Promise<DurableModels> {
    const { harness, registry, entry } = await this.serviceEntry(id);
    return (entry.models ??= new DurableModels(harness, entry.conversation, registry));
  }

  private async serviceEntry(id: ConversationId): Promise<{
    harness: Harness;
    registry: ModelRegistry;
    entry: NonNullable<ReturnType<HostServices["conversations"]["get"]>>;
  }> {
    const { harness } = await this.open();
    const services = this.services;
    if (services?.harness !== harness) throw new Error("Server durable store is closed");
    let entry = services.conversations.get(id);
    if (!entry) {
      const conversation = await harness.conversation(id, BACKGROUND_CONTEXT);
      if (!conversation) throw new Error(`Server durable conversation ${id} is missing`);
      // A close (or close and reopen) during the lookup dropped these services: cache nothing.
      if (this.services !== services) throw new Error("Server durable store is closed");
      entry = services.conversations.get(id) ?? { conversation };
      services.conversations.set(id, entry);
    }
    return { harness, registry: services.registry, entry };
  }

  private opened(
    harness: Harness,
    models: ModelRuntime,
  ): { harness: Harness; models: ModelRuntime } {
    this.services = { harness, registry: new ModelRegistry(models), conversations: new Map() };
    return { harness, models };
  }

  private dropServices(): void {
    for (const { controller } of this.services?.conversations.values() ?? []) controller?.close();
    this.services = undefined;
  }

  /**
   * Stream conversation `id` to one socket (see `durable-conversation-stream.ts`). Sends the
   * first frame before resolving and holds this host open until the returned function runs.
   */
  async transcript(
    id: ConversationId,
    options: Omit<TranscriptStream["options"], "onLost"> & { afterEntryId?: number },
  ): Promise<() => void> {
    const release = this.retain("stream");
    try {
      const { harness } = await this.open();
      const { afterEntryId, ...rest } = options;
      const streamOptions: TranscriptStream["options"] = {
        ...rest,
        onLost: () => void this.reattachLostTranscript(stream),
      };
      const stream: TranscriptStream = {
        id,
        options: streamOptions,
        subscription: await attachConversationStream({
          harness,
          conversationId: id,
          ...streamOptions,
          ...(afterEntryId !== undefined ? { afterEntryId } : {}),
        }),
      };
      this.transcripts.add(stream);
      let disposed = false;
      return () => {
        if (disposed) return;
        disposed = true;
        this.transcripts.delete(stream);
        stream.subscription.dispose();
        release();
      };
    } catch (error) {
      release();
      throw error;
    }
  }

  /** `Transcript` paging: the conversation stream's `older` frame for entries before `beforeEntryId`. */
  async olderEntries(
    id: ConversationId,
    options: {
      renderers: MobileRendererRegistry;
      /** Where the conversation's user-message and tool-result media is stored. */
      media?: MessageMediaStoreScope;
      /** Present while the session shows cache-miss notices, which entries then carry. */
      notices?: NoticeSource;
      beforeEntryId: number;
      limit?: number;
    },
  ): Promise<Extract<ConversationStreamServerMessage, { type: "older" }>> {
    return this.use((harness) =>
      readOlderConversationEntries({ harness, conversationId: id, ...options }),
    );
  }

  async use<T>(fn: (harness: Harness, host: SessionHost) => Promise<T>): Promise<T> {
    const release = this.retain("use");
    try {
      return await fn((await this.open()).harness, this);
    } finally {
      release();
    }
  }

  get isIdle(): boolean {
    return this.holds.length === 0 && Object.keys(this.taskGraph?.tasks ?? {}).length === 0;
  }

  /** Why this host stays open. Empty when it can idle-close. */
  get holdReasons(): string[] {
    const reasons = [...this.holds];
    const tasks = this.taskGraph?.tasks ?? {};
    const live = Object.keys(tasks).length;
    if (live > 0) {
      const kinds = Object.values(tasks).map(
        (task) => `${task.kind}${task.background ? ":bg" : ""}`,
      );
      reasons.push(`tasks:${live}${kinds.length ? `(${kinds.join(",")})` : ""}`);
    }
    return reasons;
  }

  /**
   * Whether `error` came from this store failing (again): the Harness rejected with
   * `SessionFailed`, or a recovery is under way. A session re-attach that failed this way waits
   * for that recovery's outcome instead of ending.
   */
  failedWithStore(error: unknown): boolean {
    return (
      error instanceof SessionFailed ||
      this.recovering !== undefined ||
      (this.failingHarness !== undefined && this.failingHarness === this.services?.harness)
    );
  }

  get isOpen(): boolean {
    return !this.closed && (this.opening !== undefined || this.recovering !== undefined);
  }

  get closedCleanly(): boolean {
    return this.previousCloseClean;
  }

  open(): Promise<{ harness: Harness; models: ModelRuntime }> {
    if (this.recovering) return this.recovering.then(() => this.open());
    if (this.abandoned !== undefined)
      return Promise.reject(
        new Error(
          `Durable store ${this.storeId} failed and could not reopen: ${safeErrorMessage(this.abandoned)}`,
        ),
      );
    if (this.closing) {
      return this.closing.then(() => {
        if (this.runtime.shuttingDown || this.runtime.isClosed) {
          return Promise.reject(new Error("Server durable store is closed"));
        }
        return this.open();
      });
    }
    if (this.closed) {
      if (this.runtime.shuttingDown || this.runtime.isClosed) {
        return Promise.reject(new Error("Server durable store is closed"));
      }
      this.closed = false;
      this.opening = undefined;
    }
    if (this.runtime.isClosed) return Promise.reject(new Error("Server durable runtime is closed"));
    return (this.opening ??= this.openInner());
  }

  private async openInner(): Promise<{ harness: Harness; models: ModelRuntime }> {
    // Every failure clears `opening`: a kept rejection would keep this host "open", so each
    // later `open()` and the shutdown `close()` would rethrow it instead of trying again.
    try {
      const lost = this.runtime.lostLock(this.storeId);
      if (lost) throw lost;
      const shared = await this.runtime.ensureShared();
      mkdirSync(this.directory, { recursive: true, mode: 0o700 });
      // One token per acquisition: proper-lockfile can report a compromise after the release
      // (a refresh stat in flight when the release removes the directory reports ENOENT).
      const token = {};
      this.lockToken = token;
      const lockPath = join(this.directory, LOCK_DIR);
      try {
        this.releaseLock = await properLockfile.lock(this.directory, {
          lockfilePath: lockPath,
          realpath: true,
          stale: DURABLE_STORE_LOCK_STALE_MS,
          update: 1_000,
          retries: 0,
          onCompromised: (error) => this.loseLock(token, error),
        });
      } catch (error) {
        // ELOCKED is the only refusal by a live holder, whose refreshes keep the lock fresh.
        // Anything else is not "open": an expired lock directory that rmdir cannot remove
        // (ENOTEMPTY, a stray file inside it) fails every open until someone empties it.
        if ((error as NodeJS.ErrnoException).code === "ELOCKED")
          throw Object.assign(
            new Error(`Durable store ${this.storeId} is already open`, { cause: error }),
            { code: "durable_store_locked", lockPath },
          );
        throw Object.assign(
          new Error(
            `Durable store ${this.storeId} could not take its lock ${lockPath}: ${safeErrorMessage(error)}`,
            { cause: error },
          ),
          { code: "durable_store_lock_failed" },
        );
      }
      const { openNodeSqliteStorage } =
        await import("@earendil-works/pi-durable/storage/sqlite/node");
      const storage = await openNodeSqliteStorage(join(this.directory, STORAGE_FILE));
      this.harnessStorage = storage;
      const harness = await Harness.open(
        storage,
        {
          models: shared.models,
          registry: shared.registry,
          settings: shared.settings,
          // Without a handler pi-durable drops every failure that does not fail the calling
          // operation: a throwing hook, extension, or commit observer, a faulted or interrupted
          // task, a task kept on an old definition. The storage error that fails the Harness is
          // reported here too (`storage_failed`), then `recover` handles it.
          onReport: (report) => {
            const { error } = report;
            const cause = error instanceof Error ? error.cause : undefined;
            log.warn("durable_store.report", {
              storeId: this.storeId,
              ...reportFields(report),
              error: safeErrorMessage(error),
              ...(cause === undefined ? {} : { cause: safeErrorMessage(cause) }),
            });
          },
          env: async ({ conversationId, cwd, read }, context) => {
            const runtime = await read.snapshot(DurableRuntime, conversationId, context);
            if (runtime?.kind !== "sandbox") {
              const callerSessionId = this.runtime.sessionIdOf(this.storeId, conversationId);
              const env = new NodeExecutionEnv({
                cwd: cwd ?? homedir(),
                // Classic bash exports `OPPI_CALLER_SESSION_ID` from its shell prefix; a durable
                // conversation's host bash and background jobs need it in the env so
                // `oppi session create` run here is attributed to this conversation's own
                // Session: parented, policy-checked, and unable to target itself. A conversation
                // with no Session row adds none of its own (the server's process env still applies).
                ...(callerSessionId
                  ? { shellEnv: { [OPPI_CALLER_SESSION_ID_ENV]: callerSessionId } }
                  : {}),
              });
              conversationsByEnv.set(env, { host: this, conversationId });
              return env;
            }
            const env = this.sandboxEnvs.get(conversationId);
            if (!env)
              throw new Error("Durable sandbox workspace is not attached; refusing host execution");
            conversationsByEnv.set(env, { host: this, conversationId });
            return env;
          },
        },
        BACKGROUND_CONTEXT,
      );
      // A lost lock can seal this host while it opens: a sealed host takes no Harness.
      if (this.closed) throw await this.discardSealedOpen(harness);
      await this.watchTaskGraph(harness);
      if (this.closed) throw await this.discardSealedOpen(harness);
      this.previousCloseClean = existsSync(join(this.directory, CLEAN_CLOSE_FILE));
      if (this.previousCloseClean) setCleanClose(this.directory, this.storeId, false);
      this.watchFailure(harness);
      return this.opened(harness, shared.models);
    } catch (error) {
      await this.unlock();
      this.opening = undefined;
      throw error;
    }
  }

  /** Close a Harness that finished opening after the host was sealed; the error to reject with. */
  private async discardSealedOpen(harness: Harness): Promise<Error> {
    this.stopTaskGraph?.();
    this.stopTaskGraph = undefined;
    this.taskGraph = undefined;
    this.harnessStorage = undefined;
    await harness.close(BACKGROUND_CONTEXT).catch((error: unknown) => {
      log.warn("durable_store.close_failed", {
        storeId: this.storeId,
        error: safeErrorMessage(error),
      });
    });
    return this.abandoned instanceof Error
      ? this.abandoned
      : new Error("Server durable store is closed");
  }

  /**
   * The lock's refresh found it gone or changed (the lock directory removed, or its mtime
   * changed: a stray file written into it, or another process that took it over): another
   * process may hold the store now. The default `onCompromised` throws from a timer, which is
   * an uncaught exception that takes the whole server and every other store down for one
   * store's lock. Instead stop writing to this store only: seal the host, end its sessions, and
   * refuse to reopen it in this process, so this server never becomes a second writer. A
   * restart takes the lock again once its directory is free, which may need a stray file removed.
   */
  private loseLock(token: object, cause: Error): void {
    // A report for an acquisition already released, or already reported.
    if (this.lockToken !== token) return;
    this.lockToken = undefined;
    // The lock is no longer ours to release: it may be another holder's now.
    this.releaseLock = undefined;
    const failure = new Error(
      `Durable store ${this.storeId} lost its lock (${safeErrorMessage(cause)}). Another process may hold it, or its lock directory ${join(this.directory, LOCK_DIR)} may need cleaning before a server restart can reopen it`,
      { cause },
    );
    this.runtime.loseLock(this.storeId, failure);
    log.warn("durable_store.lock_compromised", {
      storeId: this.storeId,
      error: safeErrorMessage(cause),
    });
    void this.sealLostLock(failure).catch((error: unknown) => {
      log.error("durable_store.lock_compromised_seal_failed", {
        storeId: this.storeId,
        error: safeErrorMessage(error),
      });
    });
  }

  private async sealLostLock(failure: Error): Promise<void> {
    // A recovery under way cannot reopen (`openInner` refuses a lost store): it abandons.
    while (this.recovering) await this.recovering;
    while (this.closing) await this.closing.catch(() => undefined);
    if (this.closed) return;
    await this.seal(failure);
    // Shutdown leaves the sessions for the restart, as recovery does.
    if (this.runtime.shuttingDown) return;
    await this.runtime.onHostRecovered?.(this, failure);
  }

  private async watchTaskGraph(harness: Harness): Promise<void> {
    this.stopTaskGraph?.();
    // An observer only records: `maybeClose` defers its close past this call.
    let advanced = false;
    const observation = await harness.observeTaskGraph(
      {
        advance: (call) => {
          if (call.kind !== "value") return;
          advanced = true;
          this.taskGraph = call.value;
          this.maybeClose();
        },
        end: () => {},
      },
      BACKGROUND_CONTEXT,
    );
    // A change can arrive before the attachment resolves; its value is the newer one.
    if (!advanced) this.taskGraph = observation.value;
    this.stopTaskGraph = () => observation.detach();
  }

  /**
   * pi-durable closes a Harness by itself after any storage error: every later call fails with
   * `SessionFailed`. Reopen the store instead of handing that dead Harness out until a restart,
   * then tell the runtime so it re-attaches the sessions of this tree.
   */
  private watchFailure(harness: Harness): void {
    // This host drops its services before it closes a Harness, so a close that begins while
    // the Harness is still current is a failure.
    harness.subscribeClose(() => {
      if (this.services?.harness === harness) this.failingHarness = harness;
    });
    void harness.closed.then(async (end) => {
      if (end.kind !== "failed") return;
      // A Harness a recovery attempt opened and then dropped is that recovery's business.
      while (this.recovering) await this.recovering;
      if (this.services?.harness !== harness) return;
      if (this.closed || this.closing || this.runtime.shuttingDown) return;
      const recovering = this.recover(end.error).catch(async (error: unknown) => {
        // Recovery itself must never leave `recovering` set: give up, and say so.
        await this.seal(error);
        return { kind: "abandoned" as const, error };
      });
      this.recovering = recovering;
      const outcome = await recovering;
      if (this.recovering === recovering) this.recovering = undefined;
      // Shutdown detaches the sessions for restart; there is nothing to re-attach or end.
      if (outcome.kind === "stopped") return;
      // After `recovering` clears: the listener re-attaches sessions, which open this host.
      await this.runtime
        .onHostRecovered?.(this, outcome.kind === "abandoned" ? outcome.error : undefined)
        .catch((error: unknown) => {
          log.error("durable_store.recovery_listener_failed", {
            storeId: this.storeId,
            error: safeErrorMessage(error),
          });
        });
    });
  }

  private async recover(
    error: unknown,
  ): Promise<{ kind: "recovered" } | { kind: "stopped" } | { kind: "abandoned"; error: unknown }> {
    log.error("durable_store.storage_failed", {
      storeId: this.storeId,
      error: safeErrorMessage(error),
    });
    // The Harness already closed itself and its storage. Drop what was bound to it.
    this.cancelIdleClose();
    await this.dropOpened();
    // Each session's backend opens its MCP servers again when it re-attaches.
    await Promise.allSettled([...this.mcps.keys()].map((id) => this.closeMcp(id)));
    let failure = error;
    for (const delay of RECOVERY_DELAYS_MS) {
      if (delay) await new Promise((resolve) => setTimeout(resolve, delay));
      if (this.runtime.shuttingDown) {
        await this.seal();
        return { kind: "stopped" };
      }
      try {
        const { harness } = await (this.opening ??= this.openInner());
        for (const stream of [...this.transcripts]) await this.reattachTranscript(harness, stream);
        // Shutdown began while this opened: `close()` closes it; nothing re-attaches.
        if (this.runtime.shuttingDown) return { kind: "stopped" };
        await this.resume();
        log.info("durable_store.recovered", { storeId: this.storeId });
        return { kind: "recovered" };
      } catch (reopenError) {
        failure = reopenError;
        // A failed open must not be reused by the next attempt.
        await this.dropOpened();
        log.warn("durable_store.reopen_failed", {
          storeId: this.storeId,
          error: safeErrorMessage(reopenError),
        });
      }
    }
    log.error("durable_store.recovery_abandoned", {
      storeId: this.storeId,
      error: safeErrorMessage(failure),
    });
    await this.seal(failure);
    return { kind: "abandoned", error: failure };
  }

  /**
   * Forget the opened Harness: services first, so its failure watcher sees it is no longer
   * this host's, then close it (a failed one closed itself) and release the lock.
   */
  private async dropOpened(): Promise<void> {
    const opening = this.opening;
    this.stopTaskGraph?.();
    this.stopTaskGraph = undefined;
    this.taskGraph = undefined;
    this.dropServices();
    this.previousCloseClean = false;
    this.opening = undefined;
    this.harnessStorage = undefined;
    await opening
      ?.then(
        ({ harness }) => harness.close(BACKGROUND_CONTEXT),
        // An open that failed closed what it opened; its caller has the error.
        () => undefined,
      )
      .catch((error: unknown) => {
        log.warn("durable_store.close_failed", {
          storeId: this.storeId,
          error: safeErrorMessage(error),
        });
      });
    await this.unlock();
  }

  /**
   * Dead for good: nothing reopens this host. Releases its sandbox work and streams; a waiter
   * on `open()` must not take the lock behind a host the runtime forgot. With `failure`, its
   * `open()` rejects with it; a later `openHost` builds a fresh host, which is the next attempt.
   */
  private async seal(failure?: unknown): Promise<void> {
    if (failure !== undefined) this.abandoned = failure;
    this.closed = true;
    await this.dropOpened();
    await Promise.allSettled(
      [...this.sandboxEnvs.keys()].map((id) => this.unbindSandboxEnv(id, true)),
    );
    for (const stream of this.transcripts) stream.subscription.dispose();
    this.transcripts.clear();
    this.runtime.forgetHost(this);
  }

  /** The stream's room failed while the store stayed open: resume the socket on a fresh room. */
  private async reattachLostTranscript(stream: TranscriptStream): Promise<void> {
    if (!this.transcripts.has(stream)) return;
    // The store itself is failing: its recovery re-attaches every transcript.
    if (this.failedWithStore(undefined)) return;
    try {
      await this.use((harness) => this.reattachTranscript(harness, stream));
    } catch (error) {
      log.error("durable_store.transcript_reattach_failed", {
        storeId: this.storeId,
        conversationId: stream.id,
        error: safeErrorMessage(error),
      });
    }
  }

  /** Resume the socket where it was: the subscription's cursor is the last entry it sent. */
  private async reattachTranscript(harness: Harness, stream: TranscriptStream): Promise<void> {
    const previous = stream.subscription;
    try {
      const subscription = await attachConversationStream({
        harness,
        conversationId: stream.id,
        ...stream.options,
        ...(previous.cursor ? { afterEntryId: previous.cursor } : {}),
      });
      // The socket left, or another re-attach (store recovery and a lost room can race)
      // already replaced the subscription: one socket keeps exactly one subscription.
      if (!this.transcripts.has(stream) || stream.subscription !== previous) subscription.dispose();
      else {
        stream.subscription = subscription;
        previous.dispose();
      }
    } catch (error) {
      log.error("durable_store.transcript_reattach_failed", {
        storeId: this.storeId,
        conversationId: stream.id,
        error: safeErrorMessage(error),
      });
    }
  }

  private async unlock(): Promise<void> {
    // Before the release: a compromise reported while it removes the directory is not a loss.
    this.lockToken = undefined;
    const release = this.releaseLock;
    this.releaseLock = undefined;
    try {
      await release?.();
    } catch (error) {
      log.error("durable_store.unlock_failed", {
        storeId: this.storeId,
        error: safeErrorMessage(error),
      });
    }
  }

  /**
   * Fork `sourceId` at `entryId` into a new ownerless conversation, as classic fork does with
   * `navigate_tree`: a user message is excluded (the branch point is the visible entry before
   * it), any other entry is included. The first user message has no earlier entry, so the fork
   * is a fresh conversation carrying the source's stored agent and `oppi.agent` document. Resolves `undefined` when the
   * entry is not visible from the source. The fork keeps the source's execution runtime:
   * `DurableRuntime` forks as its initial value, which would turn a sandbox conversation into
   * a host one.
   */
  async forkConversation(
    sourceId: ConversationId,
    entryId: EntryId,
  ): Promise<ConversationId | undefined> {
    const { harness } = await this.open();
    const source = await harness.conversation(sourceId, BACKGROUND_CONTEXT);
    if (!source) throw new Error(`Server durable conversation ${sourceId} is missing`);
    // Newest first: the chosen entry, then the visible entry before it.
    const { items } = await source.entries(
      { maxEntryId: entryId },
      2,
      undefined,
      BACKGROUND_CONTEXT,
    );
    const [chosen, previous] = items;
    if (chosen?.id !== entryId) return undefined;
    // A compaction entry carries a user-role summary but is not a user message: branch at it,
    // so the fork keeps the summary instead of the pre-compaction transcript.
    const isUserMessage = chosen.model?.[0]?.role === "user" && chosen.kind !== "pi.compaction";
    return this.forkAt(sourceId, isUserMessage ? previous?.id : chosen.id);
  }

  /**
   * A new ownerless conversation with `sourceId`'s history through `branchPoint`, an entry
   * visible from it, or a fresh one with its agent when there is none (see `forkConversation`).
   * `also` runs in the commit that creates the conversation, for a record that must never exist
   * without it (a session's branch list).
   */
  async forkAt(
    sourceId: ConversationId,
    branchPoint: EntryId | undefined,
    also?: (tx: Tx, id: ConversationId) => Promise<void>,
  ): Promise<ConversationId> {
    const { harness } = await this.open();
    const source = await harness.conversation(sourceId, BACKGROUND_CONTEXT);
    if (!source) throw new Error(`Server durable conversation ${sourceId} is missing`);
    // What a fork starts with beyond what the engine copies (`pi.agent` as of the branch point,
    // `oppi.agent` as it is now): the runtime, which forks as its initial value. A fork at the
    // first message has no entry to branch from, so the new conversation also takes those copies
    // here. One place, so both shapes launch as their source: its Extensions, MCP, Skills, AGENTS
    // files, instructions, and delegation.
    const carried = {
      runtime: await harness.snapshot(DurableRuntime, sourceId, BACKGROUND_CONTEXT),
      agent: await harness.snapshot(AgentDoc, sourceId, BACKGROUND_CONTEXT),
      launch: await harness.snapshot(OppiAgentDoc, sourceId, BACKGROUND_CONTEXT),
    };
    const carry =
      (copyEngineDocs: boolean) =>
      async (tx: Tx, id: ConversationId): Promise<void> => {
        const { runtime, agent, launch } = carried;
        await also?.(tx, id);
        if (runtime) {
          const doc = await tx.doc(DurableRuntime, id);
          doc.kind = runtime.kind;
          if (runtime.workspaceId !== undefined) doc.workspaceId = runtime.workspaceId;
          if (runtime.worktreeId !== undefined) doc.worktreeId = runtime.worktreeId;
        }
        if (!copyEngineDocs) return;
        // The stored selection, by name: resolved objects would drop tools whose extension
        // (such as MCP) is not attached yet.
        if (agent) Object.assign(await tx.doc(AgentDoc, id), structuredClone(agent));
        if (launch) Object.assign(await tx.doc(OppiAgentDoc, id), structuredClone(launch));
      };
    const ownership = { kind: "ownerless" } as const;
    if (branchPoint !== undefined) {
      const fork = await source.fork(
        branchPoint,
        { ownership, init: carry(false) },
        BACKGROUND_CONTEXT,
      );
      return fork.id;
    }
    const fresh = await harness.createConversation(
      { ownership, init: carry(true) },
      BACKGROUND_CONTEXT,
    );
    return fresh.id;
  }

  /** Mark cancellation without Conversation.abort(), which enables ALL scheduling. */
  abortConversations(
    ids: ReadonlySet<ConversationId>,
    options?: { background?: boolean },
  ): Promise<void> {
    const operation = this.markAbortedConversations(ids, options?.background === true);
    this.pausedAborts.add(operation);
    void operation.finally(() => this.pausedAborts.delete(operation)).catch(() => undefined);
    return operation;
  }

  private async markAbortedConversations(
    ids: ReadonlySet<ConversationId>,
    background: boolean,
  ): Promise<void> {
    const { harness } = await this.open();
    const live = await harness.inspect(BACKGROUND_CONTEXT);
    // Input submitted with `onAbort: "keep"` (a background job's result) stays queued, as
    // `Conversation.abort()` leaves it, for the next input to place; the store-open fence of a
    // stopped conversation too, since it starts no run. Only conversations with queued input
    // read their inbox.
    const kept = new Map<ConversationId, Set<SubmissionId>>();
    for (const submission of live.submissions) {
      const id = submission.conversationId;
      if (!ids.has(id) || submission.type !== "input" || submission.status !== "queued") continue;
      let keep = kept.get(id);
      if (!keep) {
        const items = (await harness.snapshot(InboxDoc, id, BACKGROUND_CONTEXT))?.items ?? [];
        keep = new Set(
          items.flatMap((item) =>
            item.mode !== "write" && item.onAbort === "keep" ? [item.id] : [],
          ),
        );
        kept.set(id, keep);
      }
      if (!keep.has(submission.id))
        await harness.abortSubmission(submission.id, BACKGROUND_CONTEXT);
    }
    // Only a foreground stop reads jobs: the store-open fence aborts every task, and its hundreds
    // of job reads ran in one macrotask.
    const foreground = new Set<number>();
    for (const id of background ? [] : ids)
      for (const job of (await harness.snapshot(DurableJobs, id, BACKGROUND_CONTEXT))?.jobs ?? [])
        if (job.decision === "waiting" && !job.delivered) foreground.add(job.taskId);
    for (const { record } of live.tasks) {
      if (
        ids.has(record.conversationId) &&
        (background || !record.background || foreground.has(record.id))
      )
        await harness.abortTask(record.id, BACKGROUND_CONTEXT);
    }
    for (const id of ids) {
      const conversation = await harness.conversation(id, BACKGROUND_CONTEXT);
      await conversation?.commit((tx) => cancelAllUI(tx, id), BACKGROUND_CONTEXT);
    }
  }

  /** Close this store and release the directory lock. */
  close(): Promise<void> {
    if (this.recovering) return this.recovering.then(() => this.close());
    if (this.closing) return this.closing;
    if (!this.opening) {
      this.closed = true;
      this.runtime.forgetHost(this);
      return Promise.resolve();
    }
    this.cancelIdleClose();
    this.closing = this.closeInner().finally(() => {
      this.closing = undefined;
    });
    return this.closing;
  }

  private async closeInner(): Promise<void> {
    let clean = false;
    try {
      if (this.opening) {
        const { harness } = await this.opening;
        this.stopTaskGraph?.();
        this.stopTaskGraph = undefined;
        this.taskGraph = undefined;
        this.closed = true;
        this.dropServices();
        // Closing interrupts invocations without settling their tasks. Recorded
        // restart work remains durable and is continued by the next Harness.open.
        await harness.close(BACKGROUND_CONTEXT);
        const unbinds = await Promise.allSettled(
          [...this.sandboxEnvs.keys()].map((id) => this.unbindSandboxEnv(id, true)),
        );
        const failed = unbinds.find(
          (result): result is PromiseRejectedResult => result.status === "rejected",
        );
        if (failed) throw failed.reason;
        clean = this.releaseLock !== undefined;
      } else {
        this.closed = true;
      }
    } finally {
      await Promise.all([...this.mcps.keys()].map((id) => this.closeMcp(id)));
      if (clean) setCleanClose(this.directory, this.storeId, true);
      await this.unlock();
      this.previousCloseClean = false;
      this.opening = undefined;
      this.harnessStorage = undefined;
      this.runtime.forgetHost(this);
    }
  }

  /** Abort leftover tickers so an empty store can close. Jobs and child-owning tasks stay. */
  private async retireIdleTickers(): Promise<void> {
    if (this.runtime.shuttingDown || this.closed || this.closing || !this.opening) return;
    const { harness } = await this.opening;
    if (this.runtime.shuttingDown || this.closed || this.closing) return;
    const keep = new Set<number>();
    for (const node of Object.values(this.taskGraph?.tasks ?? {})) {
      if (node.conversations.length > 0) keep.add(node.id);
    }
    const conversationIds = new Set(
      Object.values(this.taskGraph?.tasks ?? {}).map((node) => node.conversationId),
    );
    for (const conversationId of conversationIds) {
      if (this.closed || this.closing) return;
      const jobs = await harness.snapshot(DurableJobs, conversationId, BACKGROUND_CONTEXT);
      for (const job of jobs?.jobs ?? []) if (!job.delivered) keep.add(job.taskId);
    }
    for (const node of Object.values(this.taskGraph?.tasks ?? {})) {
      if (this.closed || this.closing) return;
      if (!node.background || keep.has(node.id)) continue;
      await harness.abortTask(node.id, BACKGROUND_CONTEXT);
    }
  }

  private async closeIfIdle(): Promise<void> {
    if (
      this.runtime.startupHeld ||
      this.runtime.shuttingDown ||
      !this.isIdle ||
      this.closed ||
      this.closing
    )
      return;
    await this.close().catch((error) => {
      log.error("durable_store.idle_close_failed", {
        storeId: this.storeId,
        error: safeErrorMessage(error),
      });
    });
  }

  private cancelIdleClose(): void {
    if (this.idleCloseTimer === undefined) return;
    clearImmediate(this.idleCloseTimer);
    this.idleCloseTimer = undefined;
  }

  private maybeClose(): void {
    if (
      this.runtime.startupHeld ||
      this.runtime.shuttingDown ||
      !this.isIdle ||
      this.closed ||
      this.closing
    )
      return;
    if (this.idleCloseTimer !== undefined) return;
    // Defer so a task-graph publish cannot close the host reentrantly, and so a
    // caller that opens then retains in the same turn is not racing this close.
    this.idleCloseTimer = setImmediate(() => {
      this.idleCloseTimer = undefined;
      void this.closeIfIdle();
    });
  }
}

/** Process-owned durable runtime. A disabled server never creates this owner. */
export class DurableHarness {
  private closed = false;
  /** Server catalog runtime. Carries global `registerProvider` overlays such as Anthropic OMP. */
  private boundModels?: ModelRuntime;
  private discoveredModelsRequired = false;
  startupHeld = true;
  shuttingDown = false;
  private runSettings?: HarnessSettings;
  /** The manager `runSettings` reads live. Writes reach every conversation and persist to user settings. */
  private runPolicy?: SettingsManager;
  /** The plugin host; set when the runtime opens. */
  private pluginHost?: PluginHost;
  private threads?: DurableThreads;
  private control?: DurableControlCli;
  private notifyBinding?: SessionNotifyPort;
  private liveVoiceBinding?: LiveVoiceRuntimePort;
  private liveStreamsBinding?: OppiLiveStreams;
  private sessionBinding?: DurableSessionBinding;
  private extensionSwitches: () => DurableExtensionSwitches = () => ({});
  private shared?: Promise<{
    models: ModelRuntime;
    registry: RegistryReader;
    settings: HarnessSettings;
  }>;
  private readonly hosts = new Map<string, SessionHost>();
  private readonly openingHosts = new Map<string, Promise<SessionHost>>();
  /** Stores whose lock this process lost; they stay closed until a restart. */
  private readonly lostLocks = new Map<string, Error>();
  /** Abort leftover work of stopped conversations when a store first opens. */
  onHostOpened?: (host: SessionHost) => Promise<void>;
  /**
   * A store's Harness failed and the host reopened it (`failure` undefined), or gave up
   * (`failure` is the last error). Re-attach or end the sessions of that tree.
   */
  onHostRecovered?: (host: SessionHost, failure: unknown) => Promise<void>;
  /** Script VMs running now, across every durable session (`acquireWorker`). */
  private runningScripts = 0;
  /**
   * Runs every durable session's codemode scripts. A sandbox only holds defaults; each script
   * gets its own VM worker, limited so a runaway script fails inside it, not the server, and at
   * most `MAX_CODEMODE_SCRIPTS` run at once, so scripts a sandbox session starts cannot take the
   * server's memory and CPU. Another one fails to start until one exits.
   */
  private readonly codemodeSandbox = new CodemodeSandbox({
    memoryLimitBytes: CODEMODE_SCRIPT_MEMORY_LIMIT_BYTES,
    acquireWorker: () => {
      if (this.runningScripts >= MAX_CODEMODE_SCRIPTS)
        throw new Error(
          `${MAX_CODEMODE_SCRIPTS} codemode scripts are already running on this server; try again when one finishes`,
        );
      this.runningScripts++;
      return () => {
        this.runningScripts--;
      };
    },
  });
  /**
   * pi-durable's own `codemode`, one extension for every durable session: scripts call the
   * conversation's tools as nested calls and resume after a restart without running finished
   * calls again. The script VM has no host access; every effect is a nested tool call, which runs
   * in the session's execution env (the Gondolin VM for a sandbox session). No `models.*`, as
   * classic Pi's codemode. MCP servers are namespaces (`describeNamespace()`): each server's
   * extension in `durable-mcp.ts` declares its own. Every workspace session
   * selects it; whether it offers the tool is the Pi Tools setting's and MCP's, and its prompt
   * section, which declares the tools scripts can call, renders only in a request that offers it.
   */
  readonly codemode: Extension = durableCodemode(
    createCodemodeExtension({ sandbox: this.codemodeSandbox, models: false }),
  );

  /**
   * @param builtInDir Oppi's built-in plugin root; a test points it at a copy to reload.
   */
  constructor(
    readonly dataDir: string,
    private readonly builtInDir = BUILT_IN_PLUGINS_DIR,
  ) {}

  /** Installed built-in plugins, in install order. */
  private get bundled(): readonly LoadedPlugin[] {
    return (this.pluginHost?.plugins ?? []).filter((plugin) => plugin.source === "built-in");
  }

  /** Installed owner plugins, in install order. */
  private get packageExtensions(): readonly LoadedPlugin[] {
    return (this.pluginHost?.plugins ?? []).filter((plugin) => plugin.source === "owner");
  }

  /**
   * The installed extension `name`: a built-in's, or the owner plugin's that replaces it. None
   * while the owner removed it or its plugin fails to load.
   */
  private installed(name: string): Extension | undefined {
    return this.pluginHost?.plugins.find((plugin) => plugin.extension.name === name)?.extension;
  }

  /** The installed `oppi.sessions`, which offers `subagent`; none while it is removed. */
  get sessionsExtension(): Extension | undefined {
    return this.installed(SESSIONS_EXTENSION);
  }

  /** The installed `oppi.notify`, which offers `notify`; none while its plugin fails to load. */
  get notifyExtension(): Extension | undefined {
    return this.installed(NOTIFY_EXTENSION);
  }

  /** The installed `ask`, which a saved Agent's `ask` switch selects; none while it is removed. */
  get askExtension(): Extension | undefined {
    return this.installed(ASK_EXTENSION);
  }

  /** The installed `oppi.live-voice`, which offers `speak`; none while it is removed. */
  get liveVoiceExtension(): Extension | undefined {
    return this.installed(LIVE_VOICE_EXTENSION);
  }

  /** Whether `sessionId` selects `oppi.notify` now: top-level, while push is on. */
  offersNotify(sessionId: string): boolean {
    return this.notifyBinding?.offersNotify(sessionId) ?? false;
  }

  /** Every Oppi Control session's exact selection. Never part of `defaultExtensions`. */
  get controlExtensions(): readonly Extension[] {
    return controlConversationExtensions(
      (name) => this.installed(name),
      this.codemode,
      CodingTools,
      FitImages,
    );
  }

  /**
   * The Harness default selection: CodingTools, `fit-images`, every built-in but control and live
   * voice, in install order, and codemode.
   * A conversation whose stored selection is an `{ add }` edit starts from it, so it never picks
   * up another session's MCP extension from the registry.
   */
  get defaultExtensions(): Extension[] {
    return [
      CodingTools,
      FitImages,
      ...this.bundled
        .filter(
          (builtIn) =>
            !NEVER_DEFAULT.has(builtIn.extension.name) &&
            this.isExtensionEnabled(builtIn.extension.name),
        )
        .map((builtIn) => builtIn.extension),
      this.codemode,
    ];
  }

  /**
   * What a new session of `runtime` starts from: CodingTools, `fit-images`, the enabled built-ins
   * it allows, and codemode. Which of their Pi tools it offers is the Pi Tools setting's (`toolAllowed`).
   */
  builtInsFor(runtime: PluginRuntime): Extension[] {
    return [
      CodingTools,
      FitImages,
      ...this.bundled
        .filter(
          (builtIn) =>
            builtIn.runtimes.includes(runtime) &&
            !NEVER_DEFAULT.has(builtIn.extension.name) &&
            this.isExtensionEnabled(builtIn.extension.name),
        )
        .map((builtIn) => builtIn.extension),
      this.codemode,
    ];
  }

  /**
   * Whether workspace sessions select the durable extension `name`, built-in or from a Pi package
   * (`experimental.durableExtensions.disabled`, read at each use). A disabled extension stays
   * installed, so its pending tasks still find their definition; new sessions leave it out and a
   * bound one drops it at its next attach. Oppi Control sessions keep their exact selection. A
   * required built-in is always on; one that ships off is on only while `enabled` lists it.
   */
  isExtensionEnabled(name: string): boolean {
    const builtIn = this.bundled.find((plugin) => plugin.extension.name === name);
    if (builtIn?.required) return true;
    const switches = this.extensionSwitches();
    if (builtIn && OFF_BY_DEFAULT_PLUGINS.has(builtIn.name))
      return switches.enabled?.includes(name) ?? false;
    return !(switches.disabled ?? []).includes(name);
  }

  /**
   * Whether a saved Agent that names the extension `name` gets it. A built-in that ships off has
   * one switch, `enabled`, for sessions without an Agent; an Agent gets it while it is installed
   * (only `removed` takes it away). Any other extension: unless `disabled` names it.
   */
  isExtensionAllowed(name: string): boolean {
    const builtIn = this.bundled.find((plugin) => plugin.extension.name === name);
    if (builtIn?.required || (builtIn && OFF_BY_DEFAULT_PLUGINS.has(builtIn.name))) return true;
    return !(this.extensionSwitches().disabled ?? []).includes(name);
  }

  /**
   * The built-in feature plugins: every installed built-in that offers a tool, but the core,
   * Oppi Control's, and Live Voice's (a call's, not an Agent's). A saved Agent selects exactly the
   * ones it names (`resolveDurableAgent`).
   */
  get featureBuiltIns(): readonly LoadedPlugin[] {
    return this.bundled.filter(
      (plugin) =>
        !plugin.required &&
        !NEVER_DEFAULT.has(plugin.extension.name) &&
        (plugin.extension.tools?.length ?? 0) > 0,
    );
  }

  /**
   * Whether `name` is the extension of a built-in that ships off (`OFF_BY_DEFAULT_PLUGINS`):
   * `experimental.durableExtensions.enabled` turns it on, where `disabled` turns others off.
   */
  offByDefault(name: string): boolean {
    return this.bundled.some(
      (plugin) => plugin.extension.name === name && OFF_BY_DEFAULT_PLUGINS.has(plugin.name),
    );
  }

  /**
   * Every plugin: the installed ones in install order (built-ins first), each with why its last
   * load failed if it did, then those that failed and have no code installed. With them, the
   * classic extensions whose package was skipped as one of the built-ins.
   */
  listPlugins(): PluginCatalog {
    return {
      plugins: this.pluginHost?.listings((name) => this.isExtensionEnabled(name)) ?? [],
      linkedBuiltIns: this.pluginHost?.classic.linkedBuiltIns ?? new Map(),
    };
  }

  /**
   * The built-ins a bound conversation's `{ add }` edit enrolls on every attach, in install order:
   * those every runtime allows, with `oppi.sessions` only when the session may spawn and
   * `oppi.notify` only when it is offered. A saved Agent's session gets of the feature built-ins
   * exactly those it chose (`chosen`, its `oppi.agent` document's `builtIns`). One launched before
   * Agents chose built-ins (`"allowed"`) keeps what it had then: every one the owner left on.
   */
  attachedBuiltIns(
    spawn: boolean,
    notifies: boolean,
    chosen?: readonly string[] | "allowed",
  ): Extension[] {
    const features = new Set(this.featureBuiltIns);
    const selected = (builtIn: LoadedPlugin): boolean => {
      const name = builtIn.extension.name;
      if (!chosen || !features.has(builtIn)) return this.isExtensionEnabled(name);
      return (chosen === "allowed" || chosen.includes(name)) && this.isExtensionAllowed(name);
    };
    return this.bundled
      .filter(
        (builtIn) =>
          builtIn.runtimes.includes("host") &&
          builtIn.runtimes.includes("sandbox") &&
          builtIn.extension.name !== LIVE_VOICE_EXTENSION &&
          selected(builtIn) &&
          (spawn || builtIn.extension.name !== SESSIONS_EXTENSION) &&
          (notifies || builtIn.extension.name !== NOTIFY_EXTENSION),
      )
      .map((builtIn) => builtIn.extension);
  }

  get isClosed(): boolean {
    return this.closed;
  }

  bindThreads(threads: DurableThreads): void {
    this.threads = threads;
  }
  /** The server config's durable extension switches, read at each use. */
  bindExtensionSwitches(read: () => DurableExtensionSwitches): void {
    this.extensionSwitches = read;
  }
  bindControl(control: DurableControlCli): void {
    this.control = control;
  }
  bindNotify(binding: SessionNotifyPort): void {
    this.notifyBinding = binding;
  }
  /**
   * Session names for `oppiHost().sessionName`. A hook or task has no execution env to find its
   * runtime by, so the host reads one process-wide binding: the latest server's.
   */
  bindSessionNaming(binding: DurableSessionNaming): void {
    boundSessionNaming = binding;
  }
  /** Session records for `oppiHost().sessionActivity` and `sessionSurfaces`, process-wide like naming. */
  bindSessionRecords(records: DurableSessionRecords): void {
    boundSessionActivity = { records, runtime: this };
  }
  /** Live Voice for `speak` and for each attachment's call-state toggle. */
  bindLiveVoice(binding: LiveVoiceRuntimePort): void {
    this.liveVoiceBinding = binding;
  }
  get boundLiveVoice(): LiveVoiceRuntimePort | undefined {
    return this.liveVoiceBinding;
  }
  /** The server's live streams, for `oppiHost().liveStreams(env)`. */
  bindLiveStreams(binding: OppiLiveStreams): void {
    this.liveStreamsBinding = binding;
  }
  get boundLiveStreams(): OppiLiveStreams | undefined {
    return this.liveStreamsBinding;
  }
  /** The Session each store's conversations belong to (caller identity and `notify`'s target). */
  bindSessions(binding: DurableSessionBinding): void {
    this.sessionBinding = binding;
  }
  /**
   * The Session bound to `conversationId` of `storeId`; undefined when no row is bound, and then
   * the env attributes nothing.
   */
  sessionIdOf(storeId: string, conversationId: ConversationId): string | undefined {
    return this.sessionBinding?.sessionIdOf(storeId, conversationId);
  }
  /** What `oppiHost().surfaces(env)` publishes into: the loop of the Session bound to a conversation. */
  surfacesFor(storeId: string, conversationId: ConversationId): SurfaceLoop | undefined {
    return this.sessionBinding?.surfacesFor(storeId, conversationId);
  }
  get boundNotify(): SessionNotifyPort | undefined {
    return this.notifyBinding;
  }
  get boundThreads(): DurableThreads | undefined {
    return this.threads;
  }
  get boundControl(): DurableControlCli | undefined {
    return this.control;
  }

  get retrySettings(): HarnessSettings["retry"] {
    return this.runSettings?.retry;
  }

  /**
   * The Harness's run policy: the global user settings it reads at every use, the same ones a
   * classic session reads. No per-session copy exists.
   */
  get runPolicySettings(): SettingsManager {
    if (!this.runPolicy) throw new Error("Server durable runtime is not open");
    return this.runPolicy;
  }

  /**
   * Extensions loaded from Pi packages that a session of this runtime selects next to the
   * built-ins: those allowed in it (`pluginAllowedIn`), with a sandbox workspace's opted-in
   * `hostExtensions`. Oppi Control sessions select none of them.
   */
  packageExtensionsFor(
    runtime: PluginRuntime,
    hostExtensionIds: readonly string[] = [],
  ): Extension[] {
    return this.packageExtensions
      .filter(
        (loaded) =>
          pluginAllowedIn(loaded, runtime, hostExtensionIds) &&
          this.isExtensionEnabled(loaded.extension.name),
      )
      .map((loaded) => loaded.extension);
  }

  /** Every loaded owner plugin, with the classic IDs saved Agents select it by. */
  get loadedPackages(): readonly LoadedPlugin[] {
    return this.packageExtensions;
  }

  /**
   * Discover and load every plugin again (`PluginHost.reload`): a plugin's new code replaces its
   * extension in place, so running tool calls finish on their old code and the next task phase,
   * request, or call uses the new code. A plugin that fails to load keeps its previous code; an
   * owner plugin that is gone is uninstalled, and conversations that selected it stop getting it.
   * One registry serves every session, so the reload reaches all of them.
   */
  async reloadExtensions(): Promise<DurableExtensionReport> {
    await this.ensureShared();
    if (!this.pluginHost) throw new Error("Server durable runtime is not open");
    const report = await this.pluginHost.reload();
    return {
      loaded: report.loaded.map(summarize),
      kept: report.kept.map(summarize),
      removed: [...report.removed],
      skipped: report.skipped.map(issueOf),
      errors: report.errors.map(issueOf),
    };
  }

  /**
   * `/reload` in a durable session: `reloadExtensions`, which reaches every session on the server,
   * then a failure naming each plugin that did not load (any previous code of it stays).
   */
  async reloadPluginsOrThrow(): Promise<void> {
    const { errors } = await this.reloadExtensions();
    if (errors.length > 0)
      throw new Error(
        `Plugins failed to load (any previous code stays): ${errors
          .map((issue) => `${issue.plugin ?? issue.entry}: ${issue.message}`)
          .join("; ")}`,
      );
  }

  /** The installed definition of task `name`; pi-durable resolves tasks by name, so the current code. */
  installedTask(name: string): AnyTask {
    const task = this.pluginHost?.registry().snapshot().task(name);
    if (!task) throw new Error(`Durable task ${name} is not installed`);
    return task;
  }

  /** Install a session's own extension (its MCP) next to the plugins, outside them. */
  installExtension(extension: Extension): void {
    if (!this.pluginHost) throw new Error("Server durable runtime is not open");
    this.pluginHost.install(extension);
  }
  uninstallExtension(extension: Extension): void {
    this.pluginHost?.uninstall(extension);
  }

  /** Production open must not invent a runtime that skipped extension provider discovery. */
  requireDiscoveredModels(): void {
    if (this.shared) {
      throw new Error("Server durable model runtime cannot be required after the runtime opens");
    }
    this.discoveredModelsRequired = true;
  }

  /** Adopt the server ModelRuntime. Call before open(); later catalog resyncs stay on this object. */
  bindModelRuntime(models: ModelRuntime): void {
    if (this.shared) {
      throw new Error("Server durable model runtime cannot change after the runtime opens");
    }
    this.boundModels = models;
  }

  async ensureShared(): Promise<{
    models: ModelRuntime;
    registry: RegistryReader;
    settings: HarnessSettings;
  }> {
    if (this.closed) throw new Error("Server durable runtime is closed");
    return (this.shared ??= this.ensureSharedInner());
  }

  private async ensureSharedInner(): Promise<{
    models: ModelRuntime;
    registry: RegistryReader;
    settings: HarnessSettings;
  }> {
    const agentDir = getAgentDir();
    if (this.discoveredModelsRequired && !this.boundModels) {
      throw new Error(
        "Server durable Harness opened before the discovered model runtime was bound",
      );
    }
    const models =
      this.boundModels ??
      (await ModelRuntime.create({
        authPath: join(agentDir, "auth.json"),
        modelsPath: join(agentDir, "models.json"),
      }));
    const settings = SettingsManager.create(homedir(), agentDir, { projectTrusted: false });
    this.runPolicy = settings;
    // Once, before any plugin loads (built-ins read it when evaluated); it cannot be rebound.
    if (!durableHostBound) {
      bindOppiHost(durableHost);
      durableHostBound = true;
    }
    const plugins = new PluginHost({
      builtInDir: this.builtInDir,
      agentDir,
      required: REQUIRED_PLUGINS,
      removed: () => new Set(this.extensionSwitches().removed ?? []),
      // Built-ins may offer a tool CodingTools has, as background-jobs does with `bash`.
      // `fit-images` goes first, so a later extension's `afterTool` hook would see fitted images.
      core: { first: [FitImages, CodingTools], afterBuiltIns: [this.codemode] },
    });
    await plugins.load();
    this.pluginHost = plugins;
    const registry = plugins.registry();
    this.runSettings = harnessSettings(settings, () => this.defaultExtensions);
    return { models, registry, settings: this.runSettings };
  }

  /** Why store `storeId` must not reopen in this process, when its lock was lost. */
  lostLock(storeId: string): Error | undefined {
    return this.lostLocks.get(storeId);
  }

  loseLock(storeId: string, failure: Error): void {
    if (!this.lostLocks.has(storeId)) this.lostLocks.set(storeId, failure);
  }

  host(storeId: string): SessionHost | undefined {
    return this.hosts.get(storeId);
  }

  openHosts(): readonly SessionHost[] {
    return [...this.hosts.values()];
  }

  forgetHost(host: SessionHost): void {
    if (this.hosts.get(host.storeId) === host) this.hosts.delete(host.storeId);
  }

  /**
   * Close store `storeId` if it is open, then remove it. The caller has made sure no Session
   * names it any more; a close that fails leaves the store in place.
   */
  async deleteStore(storeId: string): Promise<void> {
    assertDurableStoreId(storeId);
    await this.openingHosts.get(storeId)?.catch(() => undefined);
    await this.hosts.get(storeId)?.close();
    await removeDurableStore(this.dataDir, storeId);
  }

  async withSession<T>(
    session: Pick<Session, "serverDurable">,
    fn: (harness: Harness, host: SessionHost) => Promise<T>,
  ): Promise<T> {
    return (await this.openHost(requireDurableStoreId(session))).use(fn);
  }

  /**
   * Open (or reuse) the store for `storeId`. Creates the directory and meta.json
   * on first use. The directory is locked while the host is open.
   */
  async openHost(
    storeId: string,
    meta?: Partial<DurableStoreMeta> & { cwd?: string },
  ): Promise<SessionHost> {
    assertDurableStoreId(storeId);
    if (this.closed) throw new Error("Server durable runtime is closed");
    const existing = this.hosts.get(storeId);
    if (existing?.isOpen) {
      await existing.open();
      return existing;
    }
    const pending = this.openingHosts.get(storeId);
    if (pending) return pending;
    const opening = this.openHostInner(storeId, meta);
    this.openingHosts.set(storeId, opening);
    try {
      return await opening;
    } finally {
      if (this.openingHosts.get(storeId) === opening) this.openingHosts.delete(storeId);
    }
  }

  private async openHostInner(
    storeId: string,
    meta?: Partial<DurableStoreMeta> & { cwd?: string },
  ): Promise<SessionHost> {
    await this.ensureShared();
    const directory = durableStoreDir(this.dataDir, storeId);
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    let stored = readStoreMeta(directory);
    if (!stored) {
      const cwd = meta?.cwd;
      if (!cwd) throw new Error(`Durable store ${storeId} has no working directory`);
      stored = {
        createdAt: meta.createdAt ?? Date.now(),
        cwd,
        ...(meta.name ? { name: meta.name } : {}),
        ...(meta.workspaceId ? { workspaceId: meta.workspaceId } : {}),
        ...(meta.agent ? { agent: meta.agent } : {}),
      };
      writeStoreMeta(directory, stored);
    }
    const host = new SessionHost(this, storeId, directory, stored, this.startupHeld);
    this.hosts.set(storeId, host);
    await host.open().catch((error: unknown) => {
      // Never opened: not a store the runtime serves (a fence or close would retry it).
      this.forgetHost(host);
      throw error;
    });
    await this.onHostOpened?.(host);
    return host;
  }

  /**
   * Test seam: bind an already-open Harness as this store without the directory lock. Opens
   * the runtime first, so the built-ins the session's backend selects are loaded.
   */
  async attachOpened(
    storeId: string,
    opened: { harness: Harness; storage: Storage; models: ModelRuntime },
    meta: DurableStoreMeta,
  ): Promise<SessionHost> {
    assertDurableStoreId(storeId);
    if (!this.shared && !this.boundModels) this.boundModels = opened.models;
    await this.ensureShared();
    const directory = durableStoreDir(this.dataDir, storeId);
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    writeStoreMeta(directory, meta);
    const host = new SessionHost(this, storeId, directory, meta, this.startupHeld);
    host.bindOpenedHarness(opened.harness, opened.storage, opened.models);
    this.hosts.set(storeId, host);
    return host;
  }

  async finishStartup(): Promise<void> {
    this.startupHeld = false;
    await Promise.all([...this.hosts.values()].map((host) => host.releaseResume()));
  }

  /** Close every open store. */
  async closeAll(): Promise<void> {
    this.closed = true;
    const hosts = [...this.hosts.values()];
    const results = await Promise.allSettled(hosts.map((host) => host.close()));
    await this.codemodeSandbox.close();
    await this.pluginHost?.close();
    const failed = results.find(
      (result): result is PromiseRejectedResult => result.status === "rejected",
    );
    if (failed) throw failed.reason;
  }
}

/**
 * What a report is about, as flat log fields: its type, the task (with its conversation, which
 * `(storeId, conversationId)` binds to one Session), the extension whose code failed, the host
 * callback, and the typed reason.
 */
function reportFields(info: ReportInfo): Record<string, string | number> {
  // `type`, as pi-durable's own `pi.durable.report` telemetry names it.
  const fields: Record<string, string | number> = { type: info.kind };
  if ("task" in info && info.task !== undefined) {
    fields.taskId = info.task.id;
    fields.taskKind = info.task.kind;
    fields.conversationId = info.task.conversationId;
  }
  if ("conversationId" in info && info.conversationId !== undefined)
    fields.conversationId = info.conversationId;
  if ("extension" in info && info.extension !== undefined) fields.extension = info.extension;
  if ("callback" in info) fields.callback = info.callback;
  if ("reason" in info) fields.reason = info.reason;
  return fields;
}

// Pi v1 experimental/durable/harness-setup.ts: read policy at each use,
// without writing user settings or copying run policy onto conversations.
function harnessSettings(
  settings: SettingsManager,
  extensions: () => Extension[],
): HarnessSettings {
  return {
    // A getter like the rest: pi-durable resolves settings at each use, so enabling or disabling
    // an extension reaches every `{ add, remove }` selection without reopening the Harness.
    get extensions() {
      return extensions();
    },
    // pi-durable ends a task cut off by 5 crashes in a row without committing a new state: a
    // tool call gets an error result, an extension task faults. Oppi's remaining in-process
    // waits commit nothing while they wait (a subagent `wait` behind earlier `subagent` calls of
    // its round, a codemode script awaiting a parked confirm card). Asks, confirm cards, and
    // subagent waits on children park and never count. Never end them, as 1.3.0 never parked
    // them.
    restartLimit: Number.POSITIVE_INFINITY,
    get stream() {
      const provider = settings.getProviderRetrySettings();
      const idle = settings.getHttpIdleTimeoutMs();
      return {
        timeoutMs: provider.timeoutMs ?? (idle === 0 ? 2147483647 : idle),
        maxRetryDelayMs: provider.maxRetryDelayMs,
        ...(provider.maxRetries === undefined ? {} : { maxRetries: provider.maxRetries }),
      };
    },
    get compaction() {
      return settings.getCompactionSettings();
    },
    get retry() {
      return settings.getRetrySettings();
    },
    get steeringMode() {
      return settings.getSteeringMode();
    },
    get followUpMode() {
      return settings.getFollowUpMode();
    },
  };
}
