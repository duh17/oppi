/**
 * What Oppi's built-in plugins get from `oppiHost()` (`durable-extension-api.ts`): one host object
 * for every durable runtime of the process, bound once before the first plugin loads. A new
 * built-in screen or service adds its member to `durableHost` here.
 *
 * A tool call reaches its conversation through the execution env it runs in (`envConversation`);
 * a hook or task has no env, so it reaches its Oppi Session through `DurableSessionDoc` and the
 * process-wide naming and records ports below.
 */
import { BACKGROUND_CONTEXT, type Context } from "@earendil-works/chord/context";
import type { ConversationId, DocumentReader } from "@earendil-works/pi-durable";
import type { ExecutionEnv } from "@earendil-works/pi-durable/env";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import {
  bindOppiHost,
  type OppiChildSessions,
  type OppiComposerSuggestions,
  type OppiDurableHost,
  type OppiLiveStreams,
  type OppiSessionActivity,
  type OppiSessionStatus,
  type OppiToolLiveStream,
} from "./durable-extension-api.js";
import { fileToolsHost } from "./durable-file-tools-host.js";
import { sharedModels } from "./shared/ai-sharing.js";
import { entrySharing } from "./shared/prompt-context.js";
import { deviceHostForPlugins } from "./invite.js";
import type { DurableHarness, DurableLiveStreams, SessionHost } from "./durable-harness.js";
import { DurableSessionDoc } from "./durable-session-doc.js";
import { setComposerSuggestions, validComposerSuggestions } from "./durable-ui.js";
import { mcpForPlugins } from "./mcp-service.js";
import { serverMetricsForPlugins } from "./server-metrics-history.js";
import { dictionaryForPlugins, skillsForPlugins } from "./server-resource-service.js";
import { usageForPlugins } from "./server-stats.js";
import { sessionStreamsForPlugins } from "./live-streams/session-streams.js";
import { pinsForPlugins } from "./pins-service.js";

/**
 * The Session bound to a store's conversation: which Session a conversation's host bash reports,
 * and which Session `notify` sends for.
 */
export interface DurableSessionBinding {
  sessionIdOf(storeId: string, conversationId: ConversationId): string | undefined;
}

/**
 * What `oppiHost().sessionActivity` reads of an Oppi Session: the files it
 * changed (relative to its working folder) and its subagent Sessions, and its store.
 */
export interface DurableSessionRecords {
  activity(sessionId: string): Promise<OppiSessionActivity | undefined>;
  storeIdOf(sessionId: string): string | undefined;
  /**
   * The owner's Stop of `childSessionId`, only when `parentSessionId` launched it: what
   * `oppiHost().stopSubagent` runs. False, stopping nothing, for any other Session.
   */
  stopChild(parentSessionId: string, childSessionId: string): Promise<boolean>;
  /** The program status of each Session `parentSessionId` launched, by id: what `oppiHost().childSessions` reads. */
  childStatuses(parentSessionId: string): ReadonlyMap<string, OppiSessionStatus>;
  /**
   * Dismiss of `childSessionId` (`SessionManager.dismissError`), only when `parentSessionId`
   * launched it. True when it cleared an error.
   */
  dismissChild(parentSessionId: string, childSessionId: string): boolean;
  /** Calls `changed` when the program status of a Session `parentSessionId` launched changes. */
  watchChildren(parentSessionId: string, changed: () => void): () => void;
  /** The Session that launched `sessionId`, or undefined for a top-level Session. */
  parentOf(sessionId: string): string | undefined;
}

/** What `oppiHost().sessionName` reads and writes: the name of an Oppi Session. */
export interface DurableSessionNaming {
  name(sessionId: string): string | undefined;
  setName(sessionId: string, name: string): Promise<void>;
}

/** The store and conversation each execution env the server made runs; one env, one conversation. */
const conversationsByEnv = new WeakMap<
  ExecutionEnv,
  { host: SessionHost; conversationId: ConversationId }
>();

/** Record that `env` runs `conversationId` of `host`, so `oppiHost()` finds it from a tool call. */
export function bindEnvConversation(
  env: ExecutionEnv,
  host: SessionHost,
  conversationId: ConversationId,
): void {
  conversationsByEnv.set(env, { host, conversationId });
}

/** The session host and conversation `env` runs, when the server made it. */
function conversationOfEnv(
  env: ExecutionEnv | undefined,
): { host: SessionHost; conversationId: ConversationId } | undefined {
  return env ? conversationsByEnv.get(env) : undefined;
}

/**
 * The pids of the commands a host env runs now. pi-durable's `NodeExecutionEnv` spawns each `exec`
 * detached and keeps the running children's pids in a set it does not export (`activeChildPids`,
 * what its `cleanup` kills); this is the one place Oppi reads it. A pi-durable bump that renames or
 * reshapes it reads as no processes here, and `durable-background-jobs-view.test.ts` fails.
 */
function runningChildren(env: ExecutionEnv | undefined): readonly number[] {
  if (!(env instanceof NodeExecutionEnv) || !conversationOfEnv(env)) return [];
  const pids = (env as unknown as { activeChildPids?: unknown }).activeChildPids;
  return pids instanceof Set
    ? [...pids].filter((pid): pid is number => Number.isInteger(pid) && pid > 0)
    : [];
}

/** The one naming port of the process, like the host that exposes it. */
let boundSessionNaming: DurableSessionNaming | undefined;
/** The one activity port of the process and the runtime whose loops it hands out. */
let boundSessionActivity: { records: DurableSessionRecords; runtime: DurableHarness } | undefined;
let durableHostBound = false;

/**
 * Session names for `oppiHost().sessionName`. A hook or task has no execution env to find its
 * runtime by, so the host reads one process-wide binding: the latest server's.
 */
export function bindHostSessionNaming(naming: DurableSessionNaming): void {
  boundSessionNaming = naming;
}

/** Session records for `oppiHost().sessionActivity`, process-wide like naming. */
export function bindHostSessionRecords(
  records: DurableSessionRecords,
  runtime: DurableHarness,
): void {
  boundSessionActivity = { records, runtime };
}

/**
 * The live streams a plugin gets for one Session's conversation: its publishes are that
 * Session's, so the owner learns which session started a stream. Frozen, as each caller's own.
 */
function liveStreamsFor(
  streams: DurableLiveStreams,
  sessionId: string | undefined,
): OppiLiveStreams {
  return Object.freeze({
    publish: (name: string) => streams.publish(name, sessionId),
    viewers: (name: string) => streams.viewers(name),
    onWatchers: (name: string, listener: (watchers: number) => void) =>
      streams.onWatchers(name, listener),
  });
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
 * What Oppi's built-ins get from `oppiHost()`: the subagent host scoped to the
 * conversation that runs a tool call's env, and the file tools over the host or a sandbox VM. One object for
 * every runtime of the process, bound once before the first package loads.
 */
const durableHost: OppiDurableHost = {
  mcp: mcpForPlugins,
  skills: skillsForPlugins,
  dictionary: dictionaryForPlugins,
  serverMetrics: serverMetricsForPlugins,
  usage: usageForPlugins,
  sessionStreams: sessionStreamsForPlugins,
  pins: pinsForPlugins,
  sessions: (env) => {
    const caller = conversationOfEnv(env);
    return caller?.host.runtime.boundThreads?.forCaller(caller.host, caller.conversationId);
  },
  notify: (env) => {
    const caller = conversationOfEnv(env);
    if (!caller) return undefined;
    const { runtime } = caller.host;
    const port = runtime.boundNotify;
    const sessionId = runtime.sessionIdOf(caller.host.storeId, caller.conversationId);
    return port && sessionId ? (input) => port.notify(sessionId, input) : undefined;
  },
  liveVoice: (env) => {
    const caller = conversationOfEnv(env);
    if (!caller) return undefined;
    const { runtime } = caller.host;
    const port = runtime.boundLiveVoice;
    const sessionId = runtime.sessionIdOf(caller.host.storeId, caller.conversationId);
    return port && sessionId ? (text) => port.spoke(sessionId, text) : undefined;
  },
  liveStreams: (env) => {
    const caller = conversationOfEnv(env);
    const streams = caller?.host.runtime.boundLiveStreams;
    if (!caller || !streams) return undefined;
    const { host, conversationId } = caller;
    return liveStreamsFor(streams, host.runtime.sessionIdOf(host.storeId, conversationId));
  },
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
  allowedModels: (entry) => {
    const sharing = entrySharing(entry?.data);
    if (!sharing) return undefined;
    const models = boundSessionActivity?.runtime.models;
    // No runtime to say where a model is: no other model gets the message.
    return models ? sharedModels(models, sharing) : async () => false;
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
  composerSuggestions: async (api, context) => {
    const host = await sessionHostOf(api, context);
    if (!host) return undefined;
    // Chips are for the person at the composer: a child's composer is its parent's.
    const sessionId = (await api.snapshot(DurableSessionDoc, api.conversationId, context))
      ?.sessionId;
    if (sessionId && boundSessionActivity?.records.parentOf(sessionId)) return undefined;
    const id = api.conversationId;
    return Object.freeze<OppiComposerSuggestions>({
      set: async (items, options) => {
        const suggestions = validComposerSuggestions(items);
        // A store that closed meanwhile has no chat to show them in: never reopen it for them.
        if (!host.isOpen) return false;
        // Called after the hook that read the host settled, so not under its context.
        const { harness } = await host.open();
        const conversation = await harness.conversation(id, BACKGROUND_CONTEXT);
        return conversation
          ? setComposerSuggestions(conversation, suggestions, options, BACKGROUND_CONTEXT)
          : false;
      },
    });
  },
  sessionLiveStreams: async (api, context) => {
    const host = await sessionHostOf(api, context);
    const streams = host?.runtime.boundLiveStreams;
    const rows = host?.toolRows.get(api.conversationId);
    if (!host || !streams || !rows) return undefined;
    const sessionId = host.runtime.sessionIdOf(host.storeId, api.conversationId);
    const { publish, viewers, onWatchers } = liveStreamsFor(streams, sessionId);
    return Object.freeze({
      publish,
      viewers,
      onWatchers,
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
  stopSubagent: async (api, childSessionId, context) => {
    const bound = boundSessionActivity;
    if (!bound) throw new Error("Stopping a subagent needs an Oppi server");
    const sessionId = (await api.snapshot(DurableSessionDoc, api.conversationId, context))
      ?.sessionId;
    return sessionId ? bound.records.stopChild(sessionId, childSessionId) : false;
  },
  childSessions: async (api, context) => {
    const bound = boundSessionActivity;
    if (!bound) throw new Error("Child sessions need an Oppi server");
    const sessionId = (await api.snapshot(DurableSessionDoc, api.conversationId, context))
      ?.sessionId;
    if (!sessionId) return undefined;
    const { records } = bound;
    return Object.freeze<OppiChildSessions>({
      statuses: records.childStatuses(sessionId),
      dismiss: async (childSessionId) => records.dismissChild(sessionId, childSessionId),
      watch: (listener) => records.watchChildren(sessionId, listener),
    });
  },
  storeClosedCleanly: async (api, context) =>
    (await sessionHostOf(api, context))?.closedCleanly ?? false,
  execPids: runningChildren,
  deviceHost: deviceHostForPlugins,
  files: fileToolsHost,
};

/** Bind `durableHost` as `oppiHost()`. Once, before any plugin loads (built-ins read it when evaluated); it cannot be rebound. */
export function bindDurableHost(): void {
  if (durableHostBound) return;
  bindOppiHost(durableHost);
  durableHostBound = true;
}
