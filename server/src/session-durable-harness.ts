/**
 * The durable Harness of one SessionManager, loaded on first use. The manager passes what the
 * Harness calls back into; anything the server injects after construction (`sessionNaming`,
 * `notifyPort`, `liveVoiceSpeech`, `liveStreams`) is read at each use through a getter.
 */
import { isAbsolute, normalize, relative as relativePath } from "node:path";

import { sessionWorkRoot } from "./session-work-root.js";
import { stateStoreClient } from "./state-store/remote-sqlite.js";
import { plainRelativePath } from "./storage/pins-store.js";
import { hasUrlScheme } from "./shared/tool-mutations.js";
import type { DurableHarness, SessionHost } from "./durable-harness.js";
import type { LiveStreams } from "./live-streams/live-streams.js";
import type { DurableSessionNaming } from "./durable-oppi-host.js";
import type { DurableThreadsDeps } from "./durable-threads.js";
import type { LiveVoiceSpeech } from "./live-voice-speech.js";
import type { SessionNotifyPort } from "./session-push-notifier.js";
import type { Storage } from "./storage.js";
import type { Session } from "./types.js";

export interface DurableHarnessOwner {
  storage: Storage;
  fenceStopped: (hosts: readonly SessionHost[]) => Promise<void>;
  recoverSessions: (host: SessionHost, failure: unknown) => Promise<void>;
  threads: Pick<
    DurableThreadsDeps,
    "withIncomingWork" | "onCreated" | "trace" | "getBuiltinPluginFacts"
  >;
  /** A running Session's record, newer than the stored one until it is saved. */
  activeSession: (sessionId: string) => Session | undefined;
  sessionNaming: () => DurableSessionNaming | null;
  /** The owner's Stop of a Session, as the app's Stop runs it; null until the server injects it. */
  ownerStop: () => ((sessionId: string) => Promise<void>) | null;
  /**
   * The SessionManager: its Dismiss of a Session (`dismissError`), and its program status changes
   * (`program_status_change`), which `oppiHost().childSessions` watchers follow.
   */
  sessions: {
    dismissError(sessionId: string): { changed: boolean } | undefined;
    on(event: "program_status_change", listener: (session: Session) => void): unknown;
  };
  notifyPort: () => SessionNotifyPort | null;
  liveVoiceSpeech: () => LiveVoiceSpeech | null;
  /** The server's live streams, what `oppiHost().liveStreams(env)` publishes into. */
  liveStreams: () => ServerLiveStreams | null;
  /** Optional startup gate awaited before plugins load for the first time. */
  beforePluginLoad?: () => Promise<void>;
}

/** What plugins reach of the server's live streams: a publish says who made it. */
export type ServerLiveStreams = Pick<LiveStreams, "publish" | "viewers" | "onWatchers">;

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
  const runtime = new DurableHarness(storage.getDataDir(), undefined, stateStoreClient());
  runtime.onHostOpened = (host) => owner.fenceStopped([host]);
  runtime.onHostRecovered = (host, failure) => owner.recoverSessions(host, failure);
  // A running Session's record is newer than the stored one until it is saved.
  const sessionOf = (sessionId: string): Session | undefined =>
    owner.activeSession(sessionId) ?? storage.getSession(sessionId);
  // `oppiHost().childSessions(...).watch` listeners, by the parent Session they follow: one
  // manager listener for all of them.
  const childWatchers = new Map<string, Set<() => void>>();
  owner.sessions.on("program_status_change", (session) => {
    const parent = session.launch?.parentSessionId;
    for (const changed of (parent && childWatchers.get(parent)) || []) changed();
  });
  runtime.bind({
    extensionSwitches: () => storage.getConfig().experimental?.durableExtensions ?? {},
    beforePluginLoad: () => owner.beforePluginLoad?.() ?? Promise.resolve(),
    migrateOwnerOff: (name, extension) => {
      storage.mutateConfig((latest) => {
        const experimental = latest.experimental ?? {};
        const switches = experimental.durableExtensions ?? {};
        const ownerOff = switches.ownerOff ?? [];
        const hasOff = ownerOff.includes(name);
        const needsExt =
          extension !== undefined &&
          extension !== name &&
          switches.pluginExtensions?.[name] !== extension;
        if (hasOff && !needsExt) return {};
        return {
          experimental: {
            ...experimental,
            durableExtensions: {
              ...switches,
              ...(hasOff ? {} : { ownerOff: [...ownerOff, name] }),
              ...(needsExt
                ? {
                    pluginExtensions: {
                      ...(switches.pluginExtensions ?? {}),
                      [name]: extension,
                    },
                  }
                : {}),
            },
          },
        };
      });
    },
    rememberPluginExtension: (name, extension) => {
      if (extension === name) return;
      const existing =
        storage.getConfig().experimental?.durableExtensions?.pluginExtensions?.[name];
      if (existing === extension) return;
      storage.mutateConfig((latest) => {
        const experimental = latest.experimental ?? {};
        const switches = experimental.durableExtensions ?? {};
        if (switches.pluginExtensions?.[name] === extension) return {};
        return {
          experimental: {
            ...experimental,
            durableExtensions: {
              ...switches,
              pluginExtensions: { ...(switches.pluginExtensions ?? {}), [name]: extension },
            },
          },
        };
      });
    },
    pluginImages: (images) => storage.holdPluginIconAssets(images.map((image) => image.bytes)),
    threads: new DurableThreads({ runtime, storage, ...owner.threads }),
    sessions: {
      sessionIdOf: (storeId, conversationId) =>
        storage.findSessionByDurableConversation(storeId, conversationId)?.id,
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
      childStatuses: (parentSessionId) =>
        new Map(
          storage.listChildSessions(parentSessionId).flatMap((child) => {
            const status = sessionOf(child.id)?.programStatus;
            if (!status) return [];
            const { state, message, since } = status;
            return [
              [child.id, message === undefined ? { state, since } : { state, message, since }],
            ];
          }),
        ),
      // Only a Session the parent launched, as for Stop.
      dismissChild: (parentSessionId, childSessionId) =>
        sessionOf(childSessionId)?.launch?.parentSessionId === parentSessionId &&
        (owner.sessions.dismissError(childSessionId)?.changed ?? false),
      watchChildren: (parentSessionId, changed) => {
        const watchers = childWatchers.get(parentSessionId) ?? new Set();
        // Its own function, so one listener added twice stops each time on its own.
        const listener = (): void => changed();
        watchers.add(listener);
        childWatchers.set(parentSessionId, watchers);
        return () => {
          watchers.delete(listener);
          if (watchers.size === 0 && childWatchers.get(parentSessionId) === watchers)
            childWatchers.delete(parentSessionId);
        };
      },
      parentOf: (sessionId) => sessionOf(sessionId)?.launch?.parentSessionId,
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
      onWatchers: (name: string, listener: (watchers: number) => void) => {
        const streams = owner.liveStreams();
        if (!streams) throw new Error("This Oppi server has no live streams");
        return streams.onWatchers(name, listener);
      },
    }),
  });
  return runtime;
}
