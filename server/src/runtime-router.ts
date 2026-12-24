import type { AgentRuntimeTransport } from "./agent-runtime-transport.js";
import { stopInternalUrl, viewInternalUrl } from "./durable-internal-urls.js";
import type { PiTuiMirrorRuntime } from "./pi-tui-mirror-runtime.js";
import type { DismissedSession } from "./session-broadcast.js";
import type { SessionManager } from "./sessions.js";
import type { Storage } from "./storage.js";
import type { LiveEntryRendererSet, TraceEvent } from "./trace.js";
import type { NoticeSource } from "./notices.js";
import type { TracePageOptions, TracePageResult } from "./trace-paging.js";
import type { TraceOutlineResult } from "./trace-outline.js";
import type { InternalUrlView, ServerMessage, Session } from "./types.js";

/**
 * Concrete facade for the two runtime owners Oppi supports.
 *
 * Oppi runtime sessions continue through the in-process Pi SDK SessionManager.
 * Terminal pi-tui sessions stay terminal-owned until an explicit future
 * "resume as Oppi" flow is requested. This avoids split-brain behavior where
 * the server silently starts an SDK runtime while a terminal bridge is only
 * reloading or temporarily disconnected.
 */
export class SessionRuntimes implements AgentRuntimeTransport {
  constructor(
    private readonly storage: Storage,
    private readonly oppi: SessionManager,
    private readonly piTui: PiTuiMirrorRuntime,
  ) {}

  private runtimeFor(sessionId: string): AgentRuntimeTransport {
    const session = this.storage.getSession(sessionId);
    return this.isPiTui(session) ? this.piTui : this.oppi;
  }

  private isPiTui(session: Session | undefined | null): session is Session {
    return session?.runtime === "pi-tui";
  }

  isSessionConnected(sessionId: string): boolean {
    return this.runtimeFor(sessionId).isSessionConnected(sessionId);
  }

  /** Runtime-owned session IDs that currently have a live process or bridge. */
  getActiveSessionIds(): Set<string> {
    const ids = new Set<string>();
    for (const sessionId of this.oppi.getActiveSessionIds()) {
      if (!this.isPiTui(this.storage.getSession(sessionId))) {
        ids.add(sessionId);
      }
    }
    for (const sessionId of this.piTui.getActiveSessionIds()) {
      ids.add(sessionId);
    }
    return ids;
  }

  /** Oppi-owned sessions only; a terminal mirror has no background job or child to wake it. */
  awaitsNextTurn(sessionId: string): Promise<boolean> {
    if (this.isPiTui(this.storage.getSession(sessionId))) return Promise.resolve(false);
    return this.oppi.awaitsNextTurn(sessionId);
  }

  getSessionSnapshot(sessionId: string): Session | undefined {
    const stored = this.storage.getSession(sessionId);
    if (this.isPiTui(stored)) {
      return this.piTui.getActiveSession(sessionId) ?? stored;
    }
    return this.oppi.getActiveSession(sessionId) ?? stored ?? undefined;
  }

  async stopSessionIfActive(sessionId: string): Promise<void> {
    const session = this.storage.getSession(sessionId);
    if (this.isPiTui(session)) {
      if (this.piTui.isSessionConnected(sessionId)) {
        await this.piTui.stopSession(sessionId);
      }
      return;
    }

    if (this.oppi.isActive(sessionId)) {
      await this.oppi.stopSession(sessionId);
    }
  }

  async refreshSessionState(
    sessionId: string,
  ): Promise<{ sessionFile?: string; sessionId?: string; leafId?: string | null } | null> {
    const session = this.storage.getSession(sessionId);
    if (!this.isPiTui(session)) {
      return this.oppi.refreshSessionState(sessionId);
    }

    const traceState = this.piTui.getSessionTraceState(sessionId);
    if (traceState) return traceState;

    const snapshot = this.piTui.getActiveSession(sessionId) ?? session;
    return {
      sessionFile: snapshot.piSessionFile,
      sessionId: snapshot.id,
    };
  }

  getServerDurableInputCardOutput(
    sessionId: string,
    entryId: string,
  ): Promise<{ output: string } | null> {
    return this.oppi.durableAccess.getServerDurableInputCardOutput(sessionId, entryId);
  }

  /** The app's view of internal URL `url` (`viewInternalUrl`); null with no durable conversation. */
  viewInternalUrl(sessionId: string, url: string, from?: number): Promise<InternalUrlView | null> {
    return this.oppi.durableAccess.withDurableConversation(sessionId, (harness, id) =>
      viewInternalUrl(url, harness, id, from),
    );
  }

  /** Stops what `url` names (`stopInternalUrl`); null with no durable conversation. */
  stopInternalUrl(sessionId: string, url: string): Promise<string | undefined | null> {
    return this.oppi.durableAccess.withDurableConversation(sessionId, (harness, id) =>
      stopInternalUrl(url, harness, id),
    );
  }

  getServerDurableTracePage(
    sessionId: string,
    options: TracePageOptions,
  ): Promise<TracePageResult | null> {
    return this.oppi.durableAccess.getServerDurableTracePage(sessionId, options);
  }

  getServerDurableToolOutput(
    sessionId: string,
    toolCallId: string,
  ): Promise<{ text: string; isError: boolean } | null> {
    return this.oppi.durableAccess.getServerDurableToolOutput(sessionId, toolCallId);
  }

  getServerDurableTraceOutline(sessionId: string): Promise<TraceOutlineResult | null> {
    return this.oppi.durableAccess.getServerDurableTraceOutline(sessionId);
  }

  getServerDurableTrace(sessionId: string, view: "context" | "full"): Promise<TraceEvent[] | null> {
    return this.oppi.durableAccess.getServerDurableTrace(sessionId, view);
  }

  /** Startup belongs to Oppi, including a disconnected mirror promoted during open. */
  subscribeStartupUI(sessionId: string, send: (message: ServerMessage) => void): () => void {
    return this.oppi.subscribeStartupUI(sessionId, send);
  }

  getEntryRenderers(sessionId: string): LiveEntryRendererSet | undefined {
    if (this.isPiTui(this.storage.getSession(sessionId))) return undefined;
    return this.oppi.getEntryRenderers(sessionId);
  }

  getNotices(sessionId: string): NoticeSource | undefined {
    if (this.isPiTui(this.storage.getSession(sessionId))) return undefined;
    return this.oppi.getNotices(sessionId);
  }

  /**
   * Whether a Live Voice call can run on the session: the agent needs Oppi's `speak` tool or its
   * run events to answer out loud, and a terminal mirror has neither.
   */
  supportsLiveVoice(sessionId: string): boolean {
    return !this.isPiTui(this.storage.getSession(sessionId));
  }

  getToolFullOutputPath(sessionId: string, toolCallId: string): string | null {
    return this.runtimeFor(sessionId).getToolFullOutputPath(sessionId, toolCallId);
  }

  getToolPartialOutput(sessionId: string, toolCallId: string): string | null {
    return this.runtimeFor(sessionId).getToolPartialOutput(sessionId, toolCallId);
  }

  getEventRing(sessionId: string): { length: number; capacity: number } | null {
    return this.runtimeFor(sessionId).getEventRing(sessionId);
  }

  sendPrompt: AgentRuntimeTransport["sendPrompt"] = (sessionId, message, opts) =>
    this.runtimeFor(sessionId).sendPrompt(sessionId, message, opts);

  sendSteer: AgentRuntimeTransport["sendSteer"] = (sessionId, message, opts) =>
    this.runtimeFor(sessionId).sendSteer(sessionId, message, opts);

  sendFollowUp: AgentRuntimeTransport["sendFollowUp"] = (sessionId, message, opts) =>
    this.runtimeFor(sessionId).sendFollowUp(sessionId, message, opts);

  getMessageQueue: AgentRuntimeTransport["getMessageQueue"] = (sessionId) =>
    this.runtimeFor(sessionId).getMessageQueue(sessionId);

  removeQueuedMessage: AgentRuntimeTransport["removeQueuedMessage"] = (sessionId, itemId) =>
    this.runtimeFor(sessionId).removeQueuedMessage(sessionId, itemId);

  takeMessageQueue: AgentRuntimeTransport["takeMessageQueue"] = (sessionId) =>
    this.runtimeFor(sessionId).takeMessageQueue(sessionId);

  sendAbort: AgentRuntimeTransport["sendAbort"] = (sessionId) =>
    this.runtimeFor(sessionId).sendAbort(sessionId);

  stopSession: AgentRuntimeTransport["stopSession"] = (sessionId) =>
    this.runtimeFor(sessionId).stopSession(sessionId);

  /** Dismiss (`SessionBroadcaster.dismissError`) in the runtime whose status the session reads. */
  dismissError(sessionId: string): DismissedSession | undefined {
    return this.isPiTui(this.storage.getSession(sessionId))
      ? this.piTui.dismissError(sessionId)
      : this.oppi.dismissError(sessionId);
  }

  getActiveSession: AgentRuntimeTransport["getActiveSession"] = (sessionId) => {
    const session = this.storage.getSession(sessionId);
    if (this.isPiTui(session)) {
      return this.piTui.isSessionConnected(sessionId)
        ? this.piTui.getActiveSession(sessionId)
        : undefined;
    }
    return this.oppi.getActiveSession(sessionId);
  };

  respondToUIRequest: AgentRuntimeTransport["respondToUIRequest"] = (sessionId, response) =>
    this.runtimeFor(sessionId).respondToUIRequest(sessionId, response);

  modelRecipient: AgentRuntimeTransport["modelRecipient"] = (sessionId, model) =>
    this.runtimeFor(sessionId).modelRecipient(sessionId, model);

  /** Oppi-owned sessions only; a Pi TUI mirror's model belongs to its terminal. */
  async setInactiveSessionModel(sessionId: string, model: string): Promise<Session | undefined> {
    if (this.isPiTui(this.storage.getSession(sessionId))) return undefined;
    return this.oppi.setInactiveSessionModel(sessionId, model);
  }

  forwardClientCommand: AgentRuntimeTransport["forwardClientCommand"] = (
    sessionId,
    message,
    requestId,
  ) => this.runtimeFor(sessionId).forwardClientCommand(sessionId, message, requestId);

  subscribe: AgentRuntimeTransport["subscribe"] = (sessionId, callback) =>
    this.runtimeFor(sessionId).subscribe(sessionId, callback);

  getCurrentSeq: AgentRuntimeTransport["getCurrentSeq"] = (sessionId) =>
    this.runtimeFor(sessionId).getCurrentSeq(sessionId);

  getCatchUp: AgentRuntimeTransport["getCatchUp"] = (sessionId, sinceSeq) =>
    this.runtimeFor(sessionId).getCatchUp(sessionId, sinceSeq);

  getPendingUIRequestMessages: AgentRuntimeTransport["getPendingUIRequestMessages"] = (sessionId) =>
    this.runtimeFor(sessionId).getPendingUIRequestMessages(sessionId);
}
