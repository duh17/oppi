import { safeErrorMessage } from "./log-utils.js";
import type { EventRing, SequencedMessage } from "./event-ring.js";
import type { Session, ServerMessage } from "./types.js";
import { createLogger } from "./logger.js";
import {
  dismissProgramError,
  syncProgramStatus,
  type ProgramStatusChangeListener,
  type ProgramStatusHost,
} from "./program-status.js";

/** A Dismiss's answer: the session as it is now, and whether an error was cleared. */
export interface DismissedSession {
  session: Session;
  changed: boolean;
}

/** One client's frame handler. */
export type SessionMessageSubscriber = (message: ServerMessage) => void;

export interface SessionCatchUpResponse {
  events: ServerMessage[];
  currentSeq: number;
  runtimeEpoch?: string;
  session: Session;
  catchUpComplete: boolean;
}

const log = createLogger({ base: { component: "session_broadcast" } });

export interface SessionBroadcastEvent {
  sessionId: string;
  event: ServerMessage;
}

export interface BroadcastSessionState extends ProgramStatusHost {
  subscribers: Set<SessionMessageSubscriber>;
  seq: number;
  runtimeEpoch: string;
  eventRing: EventRing;
}

export interface SessionBroadcasterDeps {
  getActiveSession: (key: string) => BroadcastSessionState | undefined;
  emitSessionEvent: (payload: SessionBroadcastEvent) => void;
  saveSession: (session: Session) => void;
  /** A stored session, for a Dismiss of one that is not live. */
  getStoredSession: (sessionId: string) => Session | undefined;
  /** Called when a sync here changes the session's program status. */
  onProgramStatusChange?: ProgramStatusChangeListener;
}

export class SessionBroadcaster {
  private static readonly DURABLE_MESSAGE_TYPES = new Set<ServerMessage["type"]>([
    "agent_start",
    "agent_end",
    "agent_settled",
    "message_end",
    "cache_miss",
    "tool_start",
    "tool_end",
    "stop_requested",
    "stop_confirmed",
    "stop_failed",
    "session_ended",
    "session_deleted",
    "error",
    "compaction_start",
    "compaction_end",
    "retry_start",
    "retry_end",
  ]);

  /**
   * Messages sent for causes the Pi event processor does not see: lifecycle changes and
   * extension dialogs. Pi events sync program status in the processor itself.
   */
  private static readonly PROGRAM_STATUS_SYNC_TYPES = new Set<ServerMessage["type"]>([
    "state",
    "session_ended",
    "stop_requested",
    "stop_confirmed",
    "stop_failed",
    "error",
    "extension_ui_request",
    "extension_ui_settled",
  ]);

  private dirtySessions: Set<string> = new Set();
  private saveTimer: NodeJS.Timeout | null = null;

  constructor(
    private readonly deps: SessionBroadcasterDeps,
    private readonly saveDebounceMs = 1000,
  ) {}

  subscribe(key: string, callback: SessionMessageSubscriber): () => void {
    const active = this.deps.getActiveSession(key);
    if (!active) {
      return () => {};
    }

    active.subscribers.add(callback);
    return () => active.subscribers.delete(callback);
  }

  getCurrentSeq(key: string): number {
    const active = this.deps.getActiveSession(key);
    return active?.seq ?? 0;
  }

  getCatchUp(key: string, sinceSeq: number): SessionCatchUpResponse | null {
    const active = this.deps.getActiveSession(key);
    if (!active) {
      return null;
    }

    const canServe = active.eventRing.canServe(sinceSeq);
    const events = canServe ? active.eventRing.since(sinceSeq) : [];

    return {
      events,
      currentSeq: active.seq,
      runtimeEpoch: active.runtimeEpoch,
      session: active.session,
      catchUpComplete: canServe,
    };
  }

  /** Fan one frame out to the session's clients. */
  broadcast(key: string, message: ServerMessage): number {
    if (SessionBroadcaster.PROGRAM_STATUS_SYNC_TYPES.has(message.type)) {
      this.syncProgramStatus(key);
    }
    if (SessionBroadcaster.DURABLE_MESSAGE_TYPES.has(message.type)) {
      return this.broadcastDurable(key, message);
    }

    return this.broadcastEphemeral(key, message);
  }

  markSessionDirty(key: string): void {
    this.dirtySessions.add(key);

    if (this.saveTimer) {
      return;
    }

    this.saveTimer = setTimeout(() => {
      this.flushDirtySessions();
    }, this.saveDebounceMs);
  }

  flushDirtySessions(): void {
    const keys = Array.from(this.dirtySessions);
    this.dirtySessions.clear();
    this.saveTimer = null;

    for (const key of keys) {
      const active = this.deps.getActiveSession(key);
      if (!active) {
        continue;
      }

      // This runs from a timer: a throw would reach the process handler and stop the server,
      // and would skip every later row. A failed row stays dirty for the next flush.
      try {
        this.syncProgramStatus(key);
        this.deps.saveSession(active.session);
      } catch (err) {
        log.error("session_broadcast.save_failed", {
          sessionId: active.session.id,
          error: safeErrorMessage(err),
        });
        this.markSessionDirty(key);
      }
    }
  }

  /**
   * Dismiss: the session's resting error clears and it reads idle (`dismissProgramError`), live
   * or stored. Clients hear it as any status change. Undefined for an unknown session; `changed`
   * is false when it rested on no error.
   */
  dismissError(key: string): DismissedSession | undefined {
    const active = this.deps.getActiveSession(key);
    if (active) {
      if (!dismissProgramError(active)) return { session: active.session, changed: false };
      // `state` syncs program status and reaches focused clients and the app stream.
      this.broadcast(key, { type: "state", session: active.session });
      this.persistSessionNow(key, active.session);
      return { session: active.session, changed: true };
    }
    const session = this.deps.getStoredSession(key);
    if (!session) return undefined;
    const host = { session };
    if (!dismissProgramError(host)) return { session, changed: false };
    const change = syncProgramStatus(host);
    this.deps.saveSession(session);
    this.deps.emitSessionEvent({ sessionId: key, event: { type: "state", session } });
    if (change.changed) this.deps.onProgramStatusChange?.(session, change);
    return { session, changed: true };
  }

  persistSessionNow(key: string, session: Session): void {
    this.dirtySessions.delete(key);
    // The persisted value is what a stopped session shows after a restart.
    this.syncProgramStatus(key);
    this.deps.saveSession(session);
  }

  private syncProgramStatus(key: string): void {
    const active = this.deps.getActiveSession(key);
    if (!active) return;
    const change = syncProgramStatus(active);
    if (change.changed) this.deps.onProgramStatusChange?.(active.session, change);
  }

  private broadcastDurable(key: string, message: ServerMessage): number {
    const active = this.deps.getActiveSession(key);
    if (!active) {
      return 0;
    }

    active.seq += 1;
    const sequenced: SequencedMessage = { ...message, seq: active.seq };

    active.eventRing.push(sequenced);

    this.deps.emitSessionEvent({
      sessionId: active.session.id,
      event: sequenced,
    });

    for (const cb of active.subscribers) {
      try {
        cb(sequenced);
      } catch (err) {
        log.error("session_broadcast.subscriber_callback.failed", {
          sessionId: active.session.id,
          messageType: sequenced.type,
          error: safeErrorMessage(err),
        });
      }
    }
    return active.subscribers.size;
  }

  private broadcastEphemeral(key: string, message: ServerMessage): number {
    const active = this.deps.getActiveSession(key);
    if (!active) {
      return 0;
    }

    // Only emit low-frequency ephemeral events to global observers.
    // High-frequency updates (text/thinking/tool_output/tool_update) should
    // not fan out through EventEmitter to avoid hot-path overhead.
    if (
      message.type === "state" ||
      message.type === "session_summary" ||
      message.type === "extension_ui_request" ||
      message.type === "extension_ui_settled" ||
      message.type === "extension_ui_notification" ||
      message.type === "git_status"
    ) {
      this.deps.emitSessionEvent({
        sessionId: active.session.id,
        event: message,
      });
    }

    for (const cb of active.subscribers) {
      try {
        cb(message);
      } catch (err) {
        log.error("session_broadcast.subscriber_callback.failed", {
          sessionId: active.session.id,
          messageType: message.type,
          error: safeErrorMessage(err),
        });
      }
    }
    return active.subscribers.size;
  }
}
