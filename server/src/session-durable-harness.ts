/**
 * The durable Harness of one SessionManager, loaded on first use. The manager passes what the
 * Harness calls back into; anything the server injects after construction (`sessionNaming`,
 * `notifyPort`, `liveVoiceSpeech`, `liveStreams`) is read at each use through a getter.
 */
import { isAbsolute, normalize, relative as relativePath } from "node:path";

import { sessionWorkRoot } from "./session-work-root.js";
import { plainRelativePath } from "./storage/pins-store.js";
import { hasUrlScheme } from "./tool-mutations.js";
import type { DurableHarness, SessionHost } from "./durable-harness.js";
import type { LiveStreams } from "./live-streams/live-streams.js";
import type { DurableSessionNaming } from "./durable-oppi-host.js";
import type { DurableThreadsDeps } from "./durable-threads.js";
import type { LiveVoiceSpeech } from "./live-voice-speech.js";
import type { SessionNotifyPort } from "./session-push-notifier.js";
import type { Storage } from "./storage.js";
import type { Session } from "./types.js";
import type { SessionSurfaces } from "./session-surfaces.js";

export interface DurableHarnessOwner {
  storage: Storage;
  fenceStopped: (hosts: readonly SessionHost[]) => Promise<void>;
  recoverSessions: (host: SessionHost, failure: unknown) => Promise<void>;
  threads: Pick<
    DurableThreadsDeps,
    "withIncomingWork" | "onCreated" | "trace" | "getBuiltinPluginFacts"
  >;
  /** A running Session's surfaces, whose `publisher` is what `oppiHost().surfaces(env)` returns. */
  surfacesFor: (sessionId: string) => SessionSurfaces | undefined;
  /** A running Session's record, newer than the stored one until it is saved. */
  activeSession: (sessionId: string) => Session | undefined;
  sessionNaming: () => DurableSessionNaming | null;
  /** The owner's Stop of a Session, as the app's Stop runs it; null until the server injects it. */
  ownerStop: () => ((sessionId: string) => Promise<void>) | null;
  notifyPort: () => SessionNotifyPort | null;
  liveVoiceSpeech: () => LiveVoiceSpeech | null;
  /** The server's live streams, what `oppiHost().liveStreams(env)` publishes into. */
  liveStreams: () => ServerLiveStreams | null;
}

/** What plugins reach of the server's live streams: a publish says who made it. */
export type ServerLiveStreams = Pick<LiveStreams, "publish" | "viewers">;

/**
 * A Session's changed files as paths inside its working folder `root`: a relative path as the
 * tool named it, an absolute one under `root` made relative, each once, in the plain form a pin's
 * path takes (`plainRelativePath`). Everything else is left out, so a plugin can link each one
 * without its surface being refused: a path that leaves the folder (`../x`; `..hidden/x` stays),
 * a home (`~/…`) or URL path, one with control characters or over 1 KiB, and an absolute path
 * when the folder is unknown.
 */
export function relativeChangedFiles(
  recorded: readonly string[],
  root: string | undefined,
): string[] {
  const kept = new Set<string>();
  for (const raw of recorded) {
    const path = raw.trim();
    if (!path || path.startsWith("~") || hasUrlScheme(path)) continue;
    const relative = isAbsolute(path)
      ? root === undefined
        ? undefined
        : relativePath(root, path)
      : normalize(path);
    if (relative === undefined || isAbsolute(relative)) continue;
    const plain = plainRelativePath(relative);
    if (plain) kept.add(plain);
  }
  return [...kept];
}

export async function loadDurableHarness(owner: DurableHarnessOwner): Promise<DurableHarness> {
  const { storage } = owner;
  const [{ DurableHarness }, { DurableThreads }, { bindInternalUrlHints }] = await Promise.all([
    import("./durable-harness.js"),
    import("./durable-threads.js"),
    import("./durable-internal-urls.js"),
  ]);
  bindInternalUrlHints(() => storage.getConfig().oppiDocsPrompt?.enabled === true);
  const runtime = new DurableHarness(storage.getDataDir());
  runtime.onHostOpened = (host) => owner.fenceStopped([host]);
  runtime.onHostRecovered = (host, failure) => owner.recoverSessions(host, failure);
  // A running Session's record is newer than the stored one until it is saved.
  const sessionOf = (sessionId: string): Session | undefined =>
    owner.activeSession(sessionId) ?? storage.getSession(sessionId);
  runtime.bind({
    extensionSwitches: () => storage.getConfig().experimental?.durableExtensions ?? {},
    threads: new DurableThreads({ runtime, storage, ...owner.threads }),
    sessions: {
      sessionIdOf: (storeId, conversationId) =>
        storage.findSessionByDurableConversation(storeId, conversationId)?.id,
      // What `oppiHost().surfaces(env)` hands a durable plugin: the surface loop of the Session
      // bound to the conversation its tool call runs.
      surfacesFor: (storeId, conversationId) => {
        const sessionId = storage.findSessionByDurableConversation(storeId, conversationId)?.id;
        return sessionId ? owner.surfacesFor(sessionId)?.publisher : undefined;
      },
    },
    sessionNaming: {
      name: (sessionId) => owner.sessionNaming()?.name(sessionId),
      setName: async (sessionId, name) => {
        const naming = owner.sessionNaming();
        if (naming) await naming.setName(sessionId, name);
      },
    },
    sessionRecords: {
      storeIdOf: (sessionId) => sessionOf(sessionId)?.serverDurable?.storeId,
      activity: async (sessionId) => {
        const session = sessionOf(sessionId);
        if (!session?.serverDurable?.storeId) return undefined;
        const root = await sessionWorkRoot(session, storage, { create: false });
        return {
          sessionId,
          changedFiles: relativeChangedFiles(
            session.changeStats?.changedFiles ?? [],
            root.kind === "ok" ? root.root : undefined,
          ),
          children: storage
            .listChildSessions(sessionId)
            .sort((a, b) => a.createdAt - b.createdAt)
            .map((child) => (child.name ? { id: child.id, name: child.name } : { id: child.id })),
        };
      },
      // Only a Session the parent launched: a chat's subagents view never stops another chat's
      // child, however its row was made.
      stopChild: async (parentSessionId, childSessionId) => {
        if (sessionOf(childSessionId)?.launch?.parentSessionId !== parentSessionId) return false;
        const stop = owner.ownerStop();
        if (!stop) throw new Error("The server cannot stop sessions yet");
        await stop(childSessionId);
        return true;
      },
    },
    notify: {
      offersNotify: (sessionId) => owner.notifyPort()?.offersNotify(sessionId) ?? false,
      notify: async (sessionId, input) => {
        const port = owner.notifyPort();
        return port ? port.notify(sessionId, input) : { status: "off" };
      },
    },
    liveVoice: {
      attachRuntime: (sessionId, activate) =>
        owner.liveVoiceSpeech()?.attachRuntime(sessionId, activate) ?? (() => {}),
      spoke: (sessionId, text) => {
        const speech = owner.liveVoiceSpeech();
        if (!speech) throw new Error("Live Voice is not available");
        speech.spoke(sessionId, text);
      },
    },
    // Frozen: every plugin gets this one object, so none can replace a method under the others.
    liveStreams: Object.freeze({
      publish: async (name: string, sessionId: string | undefined) => {
        const streams = owner.liveStreams();
        if (!streams) throw new Error("This Oppi server has no live streams");
        return streams.publish(name, { kind: "plugin", ...(sessionId ? { sessionId } : {}) });
      },
      viewers: (name: string) => owner.liveStreams()?.viewers(name) ?? 0,
    }),
  });
  return runtime;
}
