/**
 * Durable startup restore and store fencing. Startup names the durable stores that hold a session
 * queued to resume (`planDurableRestore`) and restores them while the server already serves
 * (`resumeDurableSessions`); input to one of their sessions waits for, or starts, its store's
 * restore. Every store open fences leftover work of conversations that are neither active nor
 * queued to resume (`fenceStopped`).
 */

import type { ConversationId } from "@earendil-works/pi-durable";

import type { DurableHarness, SessionHost } from "./durable-harness.js";
import { safeErrorMessage } from "./log-utils.js";
import { createLogger } from "./logger.js";
import {
  abandonQueuedResume,
  openQueuedStore,
  RESTORE_CONCURRENCY,
} from "./session-restart-resume.js";
import {
  durableSessionConversations,
  durableStoreId,
  hasServerDurableBinding,
} from "./session-runtime-capabilities.js";
import type { Storage } from "./storage.js";
import type { Session, Workspace } from "./types.js";

const log = createLogger({ base: { component: "sessions" } });
/** A store-open fence at least this slow logs at info; faster ones log at debug. */
const FENCE_SLOW_MS = 50;

/** What the restore needs of the SessionManager. */
export interface DurableStartupRestoreDeps {
  storage: Storage;
  harness(): Promise<DurableHarness>;
  /** Set by the manager's close(): no session starts afterward. */
  closed(): boolean;
  isActive(sessionId: string): boolean;
  /** The row's on-disk status when a start still in flight began, if one is. */
  startingPriorStatus(sessionId: string): Session["status"] | undefined;
  /** Start the session without waiting for its store's restore. */
  start(sessionId: string, workspace: Workspace): Promise<Session>;
  stop(sessionId: string): Promise<void>;
}

export class DurableStartupRestore {
  /**
   * Durable stores a restart left sessions queued in, each with its bound sessions, until its
   * restore ends (`planDurableRestore`). One restore runs per store: the background pass and a
   * client asking for one of its sessions share it, and the client's starts it at once.
   */
  private readonly restores = new Map<string, { sessions: Session[]; run?: Promise<void> }>();
  private plan?: Promise<void>;
  /** The sessions of `restores`' stores, until their store's restore ends. */
  private readonly restoringSessions = new Set<string>();

  constructor(private readonly deps: DurableStartupRestoreDeps) {}

  /** Abort leftover work of conversations that are neither active nor queued to resume. */
  async fenceStopped(hosts: readonly SessionHost[]): Promise<void> {
    if (!hosts.length) return;
    const { storage } = this.deps;
    const queued = new Set(storage.listRestartResume().map((entry) => entry.sessionId));
    for (const host of hosts) {
      // Each store open fences, and a startup opens hundreds of stores: read only this store's
      // sessions, not a sorted copy of every session on the server.
      const ids = new Set<ConversationId>();
      for (const session of storage.listDurableStoreSessions(host.storeId)) {
        const conversationId = session.serverDurable?.conversationId as ConversationId | undefined;
        if (conversationId === undefined) continue;
        // Only a queued session needs its workspace read (a file read per session per open). One
        // with none (a former Oppi Control row) never resumes, so its work is fenced too.
        const noWorkspace = (): boolean =>
          !session.workspaceId || !storage.getWorkspace(session.workspaceId);
        if (this.deps.isActive(session.id) || (queued.has(session.id) && !noWorkspace())) continue;
        // `startSession` opens the store after writing "starting": keep a live session's work, but
        // still fence a stopped one being reopened so leftover jobs stay aborted.
        const prior = this.deps.startingPriorStatus(session.id);
        if (prior !== undefined && prior !== "stopped" && prior !== "stopping") continue;
        for (const id of durableSessionConversations(session)) ids.add(id as ConversationId);
      }
      if (!ids.size) continue;
      const started = Date.now();
      await host.abortConversations(ids, { background: true });
      const elapsedMs = Date.now() - started;
      // A first start after an upgrade opens every store; only a slow fence is worth an info line.
      (elapsedMs >= FENCE_SLOW_MS ? log.info : log.debug)("sessions.fence_stopped", {
        storeId: host.storeId,
        count: ids.size,
        elapsedMs,
      });
    }
  }

  /**
   * Name the durable stores startup restores: those holding a session queued to resume. Runs
   * before the server accepts connections, so only these stores hold their scheduler until
   * restored, and a client's start of one of their sessions waits for its store's restore.
   */
  planDurableRestore(): Promise<void> {
    this.plan ??= this.planDurableRestoreNow();
    return this.plan;
  }

  private async planDurableRestoreNow(): Promise<void> {
    const runtime = await this.deps.harness();
    runtime.startupHeld = true;
    const { storage } = this.deps;
    const queued = new Set(storage.listRestartResume().map((entry) => entry.sessionId));
    const byStore = new Map<string, Session[]>();
    for (const session of storage.listSessions()) {
      const storeId = durableStoreId(session);
      if (storeId === undefined || !hasServerDurableBinding(session)) continue;
      const sessions = byStore.get(storeId);
      if (sessions) sessions.push(session);
      else byStore.set(storeId, [session]);
    }
    for (const [storeId, sessions] of byStore) {
      if (!sessions.some((session) => queued.has(session.id))) continue;
      this.restores.set(storeId, { sessions });
      for (const session of sessions) this.restoringSessions.add(session.id);
    }
    runtime.restoring = (storeId) => this.restores.has(storeId);
  }

  /** Whether startup still restores this session (its store's restore resumes it). */
  restoresDurably(sessionId: string): boolean {
    return this.restoringSessions.has(sessionId);
  }

  /**
   * How clients see `session`: one startup has yet to restore reads `starting`, so a supervisor's
   * wait does not take its stored `stopped` for a settled session. Its stored row is unchanged.
   */
  presentRestoring(session: Session): Session {
    if (!this.restoresDurably(session.id)) return session;
    const queued = this.deps.storage
      .listRestartResume()
      .some((entry) => entry.sessionId === session.id);
    return queued ? { ...session, status: "starting" } : session;
  }

  /** Wait for the restore of the session's durable store, starting it now when it is pending. */
  async awaitDurableRestore(sessionId: string): Promise<void> {
    if (!this.restores.size) return;
    const storeId = durableStoreId(this.deps.storage.getSession(sessionId) ?? {});
    if (storeId !== undefined) await this.restoreDurableStore(storeId);
  }

  /**
   * Restore every planned durable store, `RESTORE_CONCURRENCY` at a time, then open every
   * store's scheduler. Once `cancelled` (server shutdown) it starts no further store; those not
   * reached stay queued for the next start.
   */
  async resumeDurableSessions(cancelled: () => boolean = () => false): Promise<void> {
    await this.planDurableRestore();
    const runtime = await this.deps.harness();
    const startedAt = Date.now();
    const stores = this.restores.size;
    const stopped = (): boolean => this.deps.closed() || cancelled();
    const order = [...this.restores.keys()];
    const worker = async (): Promise<void> => {
      for (let storeId = order.shift(); storeId !== undefined; storeId = order.shift()) {
        if (stopped()) return;
        await this.restoreDurableStore(storeId);
      }
    };
    try {
      await Promise.all(Array.from({ length: RESTORE_CONCURRENCY }, worker));
      // A restore a client started on demand may still run.
      await Promise.all([...this.restores.values()].map((restore) => restore.run));
    } finally {
      // A later call plans again from the queue as it is then.
      this.plan = undefined;
      if (!stopped()) await this.finishDurableStartup(runtime);
    }
    if (stores > 0)
      log.info("sessions.durable_restore_complete", { stores, elapsedMs: Date.now() - startedAt });
  }

  /**
   * Open every store's scheduler. A store still held (opened before startup named its stores, or
   * one whose restore failed) is fenced first; one that cannot be fenced is closed, never left to
   * run work no session is attached to.
   */
  private async finishDurableStartup(runtime: DurableHarness): Promise<void> {
    for (const host of runtime.openHosts().filter((open) => open.isResumeHeld)) {
      try {
        await this.fenceStopped([host]);
      } catch (error) {
        log.error("sessions.durable_startup_fence_failed", {
          storeId: host.storeId,
          error: safeErrorMessage(error),
        });
        await host.close().catch(() => undefined);
      }
    }
    await runtime.finishStartup();
  }

  /** Restore store `storeId` once; later callers share that run. Resolves at once when not pending. */
  private restoreDurableStore(storeId: string): Promise<void> {
    const restore = this.restores.get(storeId);
    if (!restore) return Promise.resolve();
    const { storage } = this.deps;
    restore.run ??= this.restoreDurableStoreNow(storeId, restore.sessions)
      .catch((error: unknown) => {
        log.error("sessions.durable_restore_failed", { storeId, error: safeErrorMessage(error) });
        // Shutdown keeps the queue for the next start.
        if (this.deps.closed()) return;
        // Sessions already attached are back. The rest stay stopped with the reason; the store
        // stays held until startup fences it (`finishDurableStartup`).
        const queued = new Set(storage.listRestartResume().map((entry) => entry.sessionId));
        for (const session of restore.sessions) {
          if (!queued.has(session.id)) continue;
          if (this.deps.isActive(session.id)) storage.clearRestartResume(session.id);
          else abandonQueuedResume(storage, session.id, error);
        }
      })
      .finally(() => {
        this.restores.delete(storeId);
        for (const session of restore.sessions) this.restoringSessions.delete(session.id);
      });
    return restore.run;
  }

  /** Attach the store's crash-resumed projections before enabling its scheduler. */
  private async restoreDurableStoreNow(storeId: string, bound: readonly Session[]): Promise<void> {
    const { storage, closed, isActive } = this.deps;
    const runtime = await this.deps.harness();
    const opened = await openQueuedStore(runtime, storeId, (hosts) => this.fenceStopped(hosts));
    for (const session of bound) {
      // Shutdown keeps every entry still queued for the next start.
      if (closed()) return;
      // Only a workspace session resumes: a former Oppi Control row, which has none, stays stopped.
      const workspace = session.workspaceId ? storage.getWorkspace(session.workspaceId) : undefined;
      if (!workspace) continue;
      if (!storage.listRestartResume().some((entry) => entry.sessionId === session.id)) continue;
      if (opened) {
        abandonQueuedResume(storage, session.id, opened.failure);
        continue;
      }
      try {
        await this.deps.start(session.id, workspace);
      } catch (error) {
        if (closed()) return;
        abandonQueuedResume(storage, session.id, error);
      }
    }
    if (closed()) return;
    for (;;) {
      const pending = new Set(storage.listRestartResume().map((entry) => entry.sessionId));
      const attachedStops = bound.filter((session) => {
        const workspaceGone = Boolean(
          session.workspaceId && !storage.getWorkspace(session.workspaceId),
        );
        return isActive(session.id) && (!pending.has(session.id) || workspaceGone);
      });
      const host = runtime.host(storeId);
      if (host) await this.fenceStopped([host]);
      if (!attachedStops.length) break;
      for (const session of attachedStops) await this.deps.stop(session.id);
    }
    if (closed()) return;
    for (const session of bound) storage.clearRestartResume(session.id);
    await runtime.host(storeId)?.releaseResume();
  }
}
