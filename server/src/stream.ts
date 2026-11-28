/**
 * WebSocket stream transports.
 *
 * Split-stream server transports for focused session commands/timeline
 * and server-level ASR dictation.
 */

import { WebSocket, type RawData } from "ws";
import { AgentConfigurationError } from "./agent-launch-errors.js";
import type { SessionManager } from "./sessions.js";
import type { Storage } from "./storage.js";
import { extensionUISurfaceWidgetKey } from "./extension-surface.js";
import { PANE_LAYOUTS_CLIENT_CAPABILITY } from "./extension-ui-contract.js";
import type { ExtensionUISurfaceAudience } from "./extension-surface-runtime.js";
import type {
  ClientMessage,
  ConversationStreamAttach,
  ConversationStreamDetach,
  ConversationStreamOlder,
  ConversationStreamServerMessage,
  ServerMessage,
  Session,
  StreamAuthRenewResultMessage,
  Workspace,
} from "./types.js";
import type { ServerTelemetry } from "./telemetry/server-telemetry.js";
import type { DictationManager } from "./dictation-manager.js";
import {
  SessionLifecycleError,
  SessionLifecycleService,
  takePendingWorktreeRebindNotice,
  WORKTREE_REBIND_NOTICE,
} from "./session-lifecycle-service.js";
import type { SessionRuntimes } from "./runtime-router.js";
import { usesDurableEngine } from "./session-runtime-capabilities.js";
import {
  parseDictationClientMessage,
  type DictationClientMessage,
  type DictationServerMessage,
} from "./dictation-types.js";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import { admitSessionRoute } from "./session-route-scope.js";
import {
  parseClientCommand,
  parseConversationStreamAttach,
  parseConversationStreamDetach,
  parseConversationStreamOlder,
  type ClientCommandParseErrorCode,
} from "./session-command-parse.js";
import {
  CLOCK_SKEW_MS,
  WS_CLOSE_AUTH_EXPIRED,
  WS_CLOSE_REASON_AUTH_EXPIRED,
} from "./storage/device-auth.js";
import { asRecord } from "./json-shape.js";
import {
  answerAuthRenew as answerAuthRenewFrame,
  authRenewToken,
  type RenewStreamAccess,
} from "./stream-auth-renewal.js";

/** Services needed by the stream mux — injected by Server. */
export interface StreamContext {
  storage: Storage;
  sessions: SessionManager;
  sessionRuntimes: SessionRuntimes;
  metrics?: ServerTelemetry;
  ensureSessionContextWindow: (session: Session) => Session;
  resolveWorkspaceForSession: (session: Session) => Workspace | undefined;
  handleClientMessage: (
    session: Session,
    msg: ClientMessage,
    send: (msg: ServerMessage) => void,
    meta?: {
      connId?: string;
      authenticatedDeviceId?: string;
      sendAudio?: (pcm: Buffer) => void;
    },
  ) => Promise<void>;
  handleConnectionClosed?: (connectionId: string) => void;
  trackConnection: (ws: WebSocket) => void;
  untrackConnection: (ws: WebSocket) => void;
  /** Whether `/dictation/stream` has an STT backend; reported in `stream_connected`. */
  serverDictationAvailable?: boolean;
  createDictationManager?: () => DictationManager | undefined;
  handleVoiceAudio?: (connectionId: string, pcm: Buffer) => boolean;
  /**
   * The connection outlived its access token to keep a Live Voice call going. It carries
   * that call and nothing else: no other commands in, no session traffic out.
   */
  isConnectionAuthExpired?: (connectionId: string) => boolean;
  /** The connection is the live frontend of a Live Voice call. */
  isLiveVoiceCallConnection?: (connectionId: string) => boolean;
  /** Answers `auth_renew` on a focused session or dictation socket. */
  renewAccess?: RenewStreamAccess;
}

function isLiveVoiceFrame(msg: { type: string; command?: string }): boolean {
  return (
    msg.type.startsWith("voice_") ||
    msg.type === "error" ||
    (msg.type === "command_result" && (msg.command?.startsWith("voice_") ?? false))
  );
}

/**
 * Classic session events a durable session's socket never gets, because its conversation
 * stream's entries and documents restate them: streamed text and thinking, tool calls and
 * output, committed messages, cards, compaction and retry status (`pi.live`), the queue
 * (`pi.inbox`), a notice restating a committed card (`entry:<id>`), and a cache miss (the
 * answer's entry carries it as `cacheMiss`, same id). Every client that shows durable sessions
 * attaches that stream, so these go neither live nor in the bootstrap replay; the event ring
 * keeps them for `/events` readers. Run boundaries, session state, stop feedback, errors, other
 * notices, extension UI, command results, and audio still go: no entry or document carries
 * those effects to clients yet. Here rather than in `durable-conversation-stream.ts`, which
 * loads lazily.
 */
function restatedByConversationStream(message: ServerMessage): boolean {
  switch (message.type) {
    case "text_delta":
    case "thinking_delta":
    case "message_end":
    case "tool_start":
    case "tool_update":
    case "tool_output":
    case "tool_end":
    case "custom_card":
    case "compaction_start":
    case "compaction_end":
    case "retry_start":
    case "retry_end":
    case "queue_state":
    case "queue_item_started":
    case "cache_miss":
      return true;
    case "notice":
      return message.id.startsWith("entry:");
    default:
      return false;
  }
}

// ─── Keepalive ───

/** The v1 widget slot one surface id occupies, shared with `extensionUISurfaceProjectionRequest`. */
const SURFACE_WIDGET_PREFIX = extensionUISurfaceWidgetKey("");

/**
 * The surface a frame establishes, whichever shape it was built for: a composable surface names
 * its id, and a v1 projection names the widget it draws. A clear establishes nothing.
 */
function establishedSurfaceId(message: ServerMessage): string | undefined {
  if (message.type === "extension_ui_surface") return message.surface.id;
  if (message.type !== "extension_ui_notification" || message.nativeSurface === undefined) {
    return undefined;
  }
  const key = message.widgetKey;
  if (key === undefined || !key.startsWith(SURFACE_WIDGET_PREFIX)) return undefined;
  return key.slice(SURFACE_WIDGET_PREFIX.length);
}

/** Default server-side ping interval (seconds). */
const PING_INTERVAL_MS = 30_000;

const log = createLogger({ base: { component: "stream" } });

function streamConnectedMessage(ctx: StreamContext, userName: string): ServerMessage {
  return {
    type: "stream_connected",
    userName,
    serverDictationAvailable: Boolean(ctx.serverDictationAvailable),
  };
}

function rawDataToText(data: RawData | string): string {
  if (typeof data === "string") {
    return data;
  }

  if (Buffer.isBuffer(data)) {
    return data.toString("utf8");
  }

  if (Array.isArray(data)) {
    return Buffer.concat(data).toString("utf8");
  }

  return Buffer.from(data).toString("utf8");
}

function toBuffer(data: RawData): Buffer {
  if (Buffer.isBuffer(data)) return data;
  if (Array.isArray(data)) return Buffer.concat(data);
  return Buffer.from(data);
}

export function parseIncomingJsonRecord(
  data: RawData,
): { ok: true; record: Record<string, unknown> } | { ok: false; error: string } {
  let parsed: unknown;
  try {
    parsed = JSON.parse(rawDataToText(data));
  } catch {
    return { ok: false, error: "Invalid JSON payload" };
  }

  const record = asRecord(parsed);
  if (!record) {
    return { ok: false, error: "Message payload must be a JSON object" };
  }

  return { ok: true, record };
}

type IncomingSessionCommand =
  | { ok: true; message: ClientMessage }
  | { ok: true; message: ConversationStreamAttach }
  | { ok: true; message: ConversationStreamDetach }
  | { ok: true; message: ConversationStreamOlder }
  | {
      ok: false;
      error: string;
      requestId?: string;
      command?: string;
      code?: ClientCommandParseErrorCode;
    };

type IncomingJsonRecord = ReturnType<typeof parseIncomingJsonRecord>;

/** The `auth_renew` token a decoded frame carries, or `undefined` for any other frame. */
export function incomingAuthRenewToken(
  decoded: IncomingJsonRecord | undefined,
): string | undefined {
  return decoded?.ok ? authRenewToken(decoded.record) : undefined;
}

function parseIncomingSessionCommand(decoded: IncomingJsonRecord): IncomingSessionCommand {
  if (!decoded.ok) {
    return decoded;
  }
  // The conversation stream's attach is socket-only; it is not an HTTP command.
  if (decoded.record.type === "attach") {
    const attach = parseConversationStreamAttach(decoded.record);
    return attach.ok ? attach : { ...attach, command: "attach", code: "invalid_field" };
  }
  if (decoded.record.type === "detach") {
    const detach = parseConversationStreamDetach(decoded.record);
    return detach.ok ? detach : { ...detach, command: "detach", code: "invalid_field" };
  }
  if (decoded.record.type === "older") {
    const older = parseConversationStreamOlder(decoded.record);
    return older.ok ? older : { ...older, command: "older", code: "invalid_field" };
  }
  return parseClientCommand(decoded.record);
}

function parseIncomingDictationMessage(
  decoded: IncomingJsonRecord,
): { ok: true; message: ClientMessage } | { ok: false; error: string } {
  if (!decoded.ok) {
    return decoded;
  }

  const parsed = parseDictationClientMessage(decoded.record);
  if (!parsed.ok) {
    return parsed;
  }
  return { ok: true, message: parsed.message };
}

/**
 * Start a server-initiated ping/pong keepalive for a WebSocket.
 *
 * Sends a WS ping every `intervalMs`. Tolerates one missed pong (brief
 * iOS background suspension) before terminating the connection on the
 * second consecutive miss. This matches the iOS client's 2-failure
 * threshold and avoids killing connections during quick lock/unlock cycles.
 *
 * Returns a cleanup function that stops the timer.
 */
export function startServerPing(
  ws: WebSocket,
  label: string,
  intervalMs = PING_INTERVAL_MS,
  metrics?: ServerTelemetry,
  connId?: string,
): () => void {
  let missedPongs = 0;
  let lastPingSentAt = 0;

  ws.on("pong", () => {
    missedPongs = 0;
    if (lastPingSentAt > 0 && metrics) {
      metrics.record("server.ws_ping", { rtt_ms: Date.now() - lastPingSentAt }, {});
    }
  });

  const timer = setInterval(() => {
    missedPongs++;
    if (missedPongs > 2) {
      metrics?.record("server.ws_ping_timeout", {}, {});
      log.warn("ws.ping_timeout", {
        connId,
        label,
        consecutiveMisses: missedPongs,
      });
      clearInterval(timer);
      ws.terminate();
      return;
    }
    lastPingSentAt = Date.now();
    ws.ping();
  }, intervalMs);

  return () => clearInterval(timer);
}

// ─── Bound Session Stream Mux ───

export class BoundSessionStreamMux {
  private connectionSeq = 0;
  private liveSessionConnections = new Map<string, Set<(msg: ServerMessage) => void>>();
  private liveSessionSockets = new Map<string, Set<WebSocket>>();
  private readonly connectionIds = new WeakMap<WebSocket, string>();
  private readonly lifecycle: SessionLifecycleService;

  constructor(private ctx: StreamContext) {
    this.lifecycle = new SessionLifecycleService({
      storage: ctx.storage,
      sessions: ctx.sessions,
      sessionRuntimes: ctx.sessionRuntimes,
      ensureSessionContextWindow: ctx.ensureSessionContextWindow,
    });
  }

  private nextConnId(): string {
    this.connectionSeq += 1;
    return `bound_session_stream_${this.connectionSeq}`;
  }

  /** The id voice calls and handlers use for this socket's connection. */
  connectionIdFor(ws: WebSocket): string | undefined {
    return this.connectionIds.get(ws);
  }

  /** True while any client holds an open focused session stream. */
  hasLiveConnections(): boolean {
    return this.liveSessionConnections.size > 0;
  }

  /**
   * E2E UI harness: close every focused socket of `sessionId` the way a dropped connection
   * ends (1011, which clients reconnect after). Resolves with how many it closed once they
   * have closed and released their session subscriptions, so a later subscriber is a new socket.
   */
  async dropSessionStreams(sessionId: string): Promise<number> {
    const sockets = [...(this.liveSessionSockets.get(sessionId) ?? [])];
    await Promise.all(
      sockets.map(
        (ws) =>
          new Promise<void>((resolve) => {
            if (ws.readyState === WebSocket.CLOSED) return resolve();
            // Registered after the connection's own close handler, so cleanup has run.
            ws.once("close", () => resolve());
            ws.close(1011, "Session stream dropped");
            // A peer that never answers the close frame is cut off.
            setTimeout(() => ws.terminate(), 5_000).unref();
          }),
      ),
    );
    return sockets.length;
  }

  sendToSession(sessionId: string, msg: ServerMessage): number {
    const connections = this.liveSessionConnections.get(sessionId);
    if (!connections) return 0;
    let delivered = 0;
    for (const send of connections) {
      send(msg);
      delivered += 1;
    }
    return delivered;
  }

  async handleWebSocket(
    workspaceId: string,
    sessionId: string,
    ws: WebSocket,
    upgradeReceivedAt?: number,
    authenticatedDeviceId?: string,
  ): Promise<void> {
    await this.handleScopedWebSocket(
      workspaceId,
      sessionId,
      ws,
      upgradeReceivedAt,
      authenticatedDeviceId,
    );
  }

  async handleControlWebSocket(
    sessionId: string,
    ws: WebSocket,
    upgradeReceivedAt?: number,
    authenticatedDeviceId?: string,
  ): Promise<void> {
    await this.handleScopedWebSocket(
      undefined,
      sessionId,
      ws,
      upgradeReceivedAt,
      authenticatedDeviceId,
    );
  }

  private async handleScopedWebSocket(
    workspaceId: string | undefined,
    sessionId: string,
    ws: WebSocket,
    upgradeReceivedAt?: number,
    authenticatedDeviceId?: string,
  ): Promise<void> {
    const connectedAt = Date.now();
    const metrics = this.ctx.metrics;
    const owner = this.ctx.storage.getOwnerName();
    const connId = this.nextConnId();
    this.connectionIds.set(ws, connId);
    const path = workspaceId
      ? `/workspaces/${workspaceId}/sessions/${sessionId}/stream`
      : `/control-sessions/${sessionId}/stream`;

    const admitted = admitSessionRoute(
      this.ctx.storage,
      workspaceId
        ? { scope: "workspace", workspaceId, sessionId }
        : { scope: "control", sessionId },
      { workspaceMustExist: false },
    );
    if (admitted.kind !== "ok") {
      ws.close(1008, "Session not found");
      return;
    }
    const session = admitted.session;

    if (upgradeReceivedAt && metrics) {
      metrics.record(
        "server.ws_handshake",
        { duration_ms: connectedAt - upgradeReceivedAt },
        { stream: "session" },
      );
    }

    log.info("ws.bound_session_stream_connected", {
      connId,
      owner,
      workspaceId,
      sessionId,
      path,
    });

    this.ctx.trackConnection(ws);
    const stopPing = startServerPing(ws, path, PING_INTERVAL_MS, metrics, connId);

    let msgSent = 0;
    let msgRecv = 0;
    let firstMessageRecorded = false;
    let unsubscribed = false;
    let unsubscribeBoundSession: (() => void) | undefined;
    const startupRelay: {
      unsubscribe?: () => void;
      messageHandler?: (data: RawData, isBinary: boolean) => void;
    } = {};
    const liveConnectionCleanup: { run?: () => void } = {};
    let connectionClosed = false;
    let pendingToolUpdate: ServerMessage | undefined;
    let toolUpdateTimer: ReturnType<typeof setTimeout> | undefined;
    let heldToolCallId: string | undefined;
    let lastToolUpdateSentAt = 0;
    let queue: Promise<void> = Promise.resolve();
    /** This socket's conversation streams by conversation id; `full` is the bound one's. */
    const conversationStreams = new Map<number, { stop: () => void; full: boolean }>();
    const stopConversationStream = (conversationId: number): void => {
      conversationStreams.get(conversationId)?.stop();
      conversationStreams.delete(conversationId);
    };

    const cleanupBoundConnection = (code: number, reason?: Buffer): void => {
      if (connectionClosed) return;
      connectionClosed = true;
      if (toolUpdateTimer) clearTimeout(toolUpdateTimer);
      toolUpdateTimer = undefined;
      pendingToolUpdate = undefined;
      if (!unsubscribed) {
        unsubscribed = true;
        unsubscribeBoundSession?.();
      }
      startupRelay.unsubscribe?.();
      if (startupRelay.messageHandler) ws.off("message", startupRelay.messageHandler);
      liveConnectionCleanup.run?.();
      for (const id of [...conversationStreams.keys()]) stopConversationStream(id);
      this.ctx.handleConnectionClosed?.(connId);
      stopPing();
      this.ctx.untrackConnection(ws);
      const reasonStr = reason?.toString() || "";
      metrics?.record(
        "server.ws_session",
        {
          duration_ms: Date.now() - connectedAt,
          messages_sent: msgSent,
          messages_received: msgRecv,
        },
        { stream: "session", close_code: String(code) },
      );
      log.info("ws.bound_session_stream_disconnected", {
        connId,
        workspaceId,
        sessionId,
        code,
        reason: reasonStr || undefined,
        sent: msgSent,
        recv: msgRecv,
        durationMs: Date.now() - connectedAt,
      });
    };

    ws.on("close", cleanupBoundConnection);

    ws.on("error", (err) => {
      log.warn("ws.bound_session_stream_error", {
        connId,
        workspaceId,
        sessionId,
        error: safeErrorMessage(err),
      });
    });

    const sendWire = (
      msg: ServerMessage | ConversationStreamServerMessage,
      fromSession: boolean,
    ): boolean => {
      if (connectionClosed || ws.readyState !== WebSocket.OPEN) {
        const context = {
          connId,
          messageType: msg.type,
          readyState: ws.readyState,
          sessionId,
        };
        if (ws.readyState === WebSocket.CLOSING || ws.readyState === WebSocket.CLOSED) {
          log.info("ws.bound_session_stream_drop_after_close", context);
        } else {
          log.warn("ws.bound_session_stream_drop_message", context);
        }
        return false;
      }
      msgSent += 1;
      ws.send(JSON.stringify(msg));
      if (fromSession) {
        metrics?.record(
          "server.ws_message_sent",
          { messages: 1 },
          { stream: "session", message_type: msg.type },
        );
      }
      return true;
    };

    const flushToolUpdate = (): void => {
      if (toolUpdateTimer) clearTimeout(toolUpdateTimer);
      toolUpdateTimer = undefined;
      const pending = pendingToolUpdate;
      pendingToolUpdate = undefined;
      if (pending) {
        lastToolUpdateSentAt = Date.now();
        sendWire(pending, true);
      }
    };

    const send = (
      msg: ServerMessage | ConversationStreamServerMessage,
      fromSession = false,
    ): boolean => {
      if (connectionClosed || ws.readyState !== WebSocket.OPEN) return false;
      if (this.ctx.isConnectionAuthExpired?.(connId) && !isLiveVoiceFrame(msg)) return false;
      if (msg.type !== "tool_update" || !msg.toolCallId || msg.toolCallId !== heldToolCallId) {
        flushToolUpdate();
        heldToolCallId = undefined;
      }
      if (msg.type !== "tool_update" || !msg.toolCallId) return sendWire(msg, fromSession);

      if (heldToolCallId === undefined) {
        heldToolCallId = msg.toolCallId;
        lastToolUpdateSentAt = Date.now();
        return sendWire(msg, fromSession);
      }

      const remaining = 50 - (Date.now() - lastToolUpdateSentAt);
      if (remaining <= 0) {
        // A due timer may not have run yet. Replace its snapshot rather than
        // sending both held frames at the same deadline.
        if (pendingToolUpdate) {
          pendingToolUpdate = msg;
          flushToolUpdate();
          return true;
        }
        lastToolUpdateSentAt = Date.now();
        return sendWire(msg, fromSession);
      }
      // Latest complete snapshot wins; the deadline is anchored to the last send,
      // not reset by every Pi snapshot in a growing write.
      pendingToolUpdate = msg;
      if (!toolUpdateTimer) {
        toolUpdateTimer = setTimeout(flushToolUpdate, remaining);
      }
      return true;
    };

    const sendForSession = (msg: ServerMessage): void => {
      send({ ...msg, sessionId }, true);
    };

    // A socket carrying a Live Voice call gets the call, not the session's traffic: that stays on
    // the chat socket, and its errors and command results are not the call's to act on.
    const durable = usesDurableEngine(session);
    /** Whether this socket replicates its own conversation in full, not only children's live tails. */
    const replicatesOwnConversation = (): boolean => {
      for (const stream of conversationStreams.values()) if (stream.full) return true;
      return false;
    };
    /** Stream `conversationId` to this socket, replacing its stream of that conversation. */
    const startConversationStream = async (
      targetSession: Session,
      conversationId: number,
      request: ConversationStreamAttach,
    ): Promise<void> => {
      const full = request.mode !== "live";
      stopConversationStream(conversationId);
      // Full mode streams only the bound conversation: one left behind is a branch the session
      // left, whose frames the client's replica would refuse.
      if (full)
        for (const [id, stream] of [...conversationStreams])
          if (stream.full) stopConversationStream(id);
      const stop = await this.ctx.sessions.durableAccess.attachConversationStream(
        targetSession,
        conversationId,
        request,
        (frame) => send(frame, true),
      );
      if (connectionClosed) {
        stop();
        return;
      }
      // Another attach of this conversation may have finished while this one waited.
      stopConversationStream(conversationId);
      conversationStreams.set(conversationId, { stop, full });
    };
    /**
     * A durable session that navigated its tree is bound to another branch: a socket replicating
     * the branch it left gets the new one's snapshot instead, as a fresh attach would.
     */
    const followBoundConversation = (bound: Session): void => {
      const conversationId = bound.serverDurable?.conversationId;
      if (conversationId === undefined) return;
      const left = [...conversationStreams].some(
        ([id, stream]) => stream.full && id !== conversationId,
      );
      if (!left) return;
      void startConversationStream(bound, conversationId, { type: "attach" }).catch(
        (error: unknown) => send({ type: "error", error: safeErrorMessage(error), sessionId }),
      );
    };
    /** Whether this socket draws the shape a frame was built for; frames with no shape go to all. */
    const drawsAudience = (audience?: ExtensionUISurfaceAudience): boolean =>
      !audience || audience === this.ctx.sessions.surfaceAudience(sessionId, connId);
    /**
     * Whether this socket said it draws layout cards (`pane-layouts:v1`). Like a surface shape,
     * a later declaration without it never takes it back.
     */
    let drawsLayoutCards = false;
    const declare = (capabilities: readonly string[]): void => {
      if (capabilities.includes(PANE_LAYOUTS_CLIENT_CAPABILITY)) drawsLayoutCards = true;
    };
    const broadcastForSession = (
      msg: ServerMessage,
      audience?: ExtensionUISurfaceAudience,
    ): void => {
      if (this.ctx.isLiveVoiceCallConnection?.(connId)) return;
      // A composable surface frame is built twice, once per shape: this socket gets only the
      // shape it draws (`client_capabilities`), and the session stream never mixes them.
      if (!drawsAudience(audience)) return;
      if (msg.type === "layout_proposal" && !drawsLayoutCards) return;
      if (durable && restatedByConversationStream(msg)) return;
      sendForSession(msg);
      if (msg.type === "state") followBoundConversation(msg.session);
    };

    // Playback PCM skips permessage-deflate: speech, pauses included, deflates only to ~89% for a
    // zlib pass per frame on both ends. JSON frames on this socket still compress.
    const sendAudio = (pcm: Buffer): void => {
      if (ws.readyState !== WebSocket.OPEN || pcm.length === 0) return;
      ws.send(pcm, { binary: true, compress: false });
    };

    let liveConnections = this.liveSessionConnections.get(sessionId);
    if (!liveConnections) {
      liveConnections = new Set();
      this.liveSessionConnections.set(sessionId, liveConnections);
    }
    liveConnections.add(broadcastForSession);
    let liveSockets = this.liveSessionSockets.get(sessionId);
    if (!liveSockets) {
      liveSockets = new Set();
      this.liveSessionSockets.set(sessionId, liveSockets);
    }
    liveSockets.add(ws);
    liveConnectionCleanup.run = () => {
      this.ctx.sessions.forgetSurfaceAudience(sessionId, connId);
      const connections = this.liveSessionConnections.get(sessionId);
      connections?.delete(broadcastForSession);
      if (connections?.size === 0) {
        this.liveSessionConnections.delete(sessionId);
      }
      const sockets = this.liveSessionSockets.get(sessionId);
      sockets?.delete(ws);
      if (sockets?.size === 0) this.liveSessionSockets.delete(sessionId);
    };

    send(streamConnectedMessage(this.ctx, owner));

    // Dialog responses must bypass startup's await (and queued prompts). Do not
    // admit any model turn until the runtime's trust decision and load finish.
    const startupMessages: Array<{ data: RawData; isBinary: boolean }> = [];
    /** What this socket declared it draws while it was still opening, if it said anything. */
    let startupCapabilities: string[] | undefined;
    /**
     * Renewal is answered as it arrives, during startup too and ahead of queued commands: a
     * command waiting on a slow handler must not hold the socket past its access deadline.
     */
    const answerAuthRenew = (token: string): void => {
      msgRecv += 1;
      answerAuthRenewFrame(this.ctx.renewAccess, ws, token, "session", send);
    };
    startupRelay.messageHandler = (data, isBinary) => {
      const decoded = !isBinary ? parseIncomingJsonRecord(data) : undefined;
      const renewToken = incomingAuthRenewToken(decoded);
      if (renewToken !== undefined) {
        answerAuthRenew(renewToken);
        return;
      }
      const parsed = decoded ? parseIncomingSessionCommand(decoded) : undefined;
      if (
        parsed?.ok &&
        parsed.message.type === "extension_ui_response" &&
        (parsed.message.sessionId ?? sessionId) === sessionId
      ) {
        msgRecv += 1;
        void this.ctx
          .handleClientMessage(session, { ...parsed.message, sessionId }, sendForSession, {
            connId,
          })
          .catch((error: unknown) => {
            sendForSession({ type: "error", error: safeErrorMessage(error) });
          });
        return;
      }
      // What this socket draws decides the shape the bootstrap below sends, so it is held for that
      // rather than queued behind it: no frame has been built for this socket yet, so the replay
      // is the only reconcile it needs. A declaration that asked for an answer gets one now,
      // because the command queue is not reached until the replay has run.
      if (
        parsed?.ok &&
        parsed.message.type === "client_capabilities" &&
        (parsed.message.sessionId ?? sessionId) === sessionId
      ) {
        msgRecv += 1;
        startupCapabilities = parsed.message.capabilities;
        declare(parsed.message.capabilities);
        const { requestId } = parsed.message;
        if (requestId !== undefined) {
          sendForSession({
            type: "command_result",
            command: "client_capabilities",
            requestId,
            success: true,
          });
        }
        return;
      }
      if (startupMessages.length >= 100) {
        cleanupBoundConnection(1008);
        ws.close(1008, "Too many commands during session startup");
        return;
      }
      startupMessages.push({ data, isBinary });
    };
    ws.on("message", startupRelay.messageHandler);
    startupRelay.unsubscribe = this.ctx.sessionRuntimes.subscribeStartupUI(
      sessionId,
      sendForSession,
    );

    try {
      // Capture the durable cursor before session opening. Opening an already-running
      // session can await long enough for tool completions to land before the live
      // subscription exists. Replaying from this cursor closes that bootstrap gap.
      const beforeOpenSeq = this.ctx.sessionRuntimes.getCurrentSeq(sessionId);
      const openResult = await this.lifecycle.openFocusedSession({
        session,
        workspace: this.ctx.resolveWorkspaceForSession(session),
      });
      if (connectionClosed || ws.readyState !== WebSocket.OPEN) return;
      const hydratedSession = openResult.session;
      // A stop that won this open's start leaves no runtime, and a retry would only start the
      // session again. Show the stopped row, then close with 1008, which every client since
      // Build 57 treats as terminal (`WebSocketRecoveryPolicy.isTerminalReceiveFailure`).
      if (
        openResult.owner === "oppi" &&
        hydratedSession.status === "stopped" &&
        !this.ctx.sessionRuntimes.isSessionConnected(sessionId)
      ) {
        log.info("ws.bound_session_stream_stopped_before_live", { connId, sessionId });
        sendForSession({ type: "state", session: hydratedSession });
        cleanupBoundConnection(1008);
        ws.close(1008, "Session stopped");
        return;
      }

      let bootstrapping = true;
      // Frames that arrive while the bootstrap runs, with the audience they were built for:
      // a surface frame reaches only the sockets that draw that shape.
      const bootstrapLiveQueue: Array<{
        message: ServerMessage;
        audience?: ExtensionUISurfaceAudience;
      }> = [];
      const callback = (msg: ServerMessage, audience?: ExtensionUISurfaceAudience): void => {
        const outbound =
          msg.type === "state"
            ? {
                ...msg,
                session: this.ctx.ensureSessionContextWindow(msg.session),
              }
            : msg;
        if (bootstrapping) {
          bootstrapLiveQueue.push({ message: outbound, audience });
          return;
        }
        broadcastForSession(outbound, audience);
      };
      unsubscribeBoundSession = this.ctx.sessionRuntimes.subscribe(sessionId, callback);
      unsubscribed = false;

      // A newly started runtime has no meaningful pre-open cursor. For an existing
      // runtime, replay only events emitted while openFocusedSession was in flight.
      const catchUpSinceSeq = openResult.startedSession
        ? this.ctx.sessionRuntimes.getCurrentSeq(sessionId)
        : beforeOpenSeq;
      const catchUp = this.ctx.sessionRuntimes.getCatchUp(sessionId, catchUpSinceSeq);

      // A temporarily disconnected terminal mirror intentionally remains terminal-owned,
      // but has no active broadcaster or ring to query. Keep its focused stream open so
      // the live bridge can resume instead of forcing an unproductive reconnect loop.
      const unavailableDisconnectedMirror =
        !catchUp &&
        openResult.owner === "pi-tui" &&
        !this.ctx.sessionRuntimes.isSessionConnected(sessionId);
      if ((!catchUp || !catchUp.catchUpComplete) && !unavailableDisconnectedMirror) {
        log.warn("ws.bound_session_stream_bootstrap_catchup_unavailable", {
          connId,
          sessionId,
          fromSeq: catchUpSinceSeq,
          currentSeq: catchUp?.currentSeq,
          runtimeAvailable: Boolean(catchUp),
        });
        metrics?.record(
          "server.session_subscribe",
          {
            duration_ms: Date.now() - connectedAt,
            catchup_requested: 1,
            catchup_complete: 0,
            started_session: openResult.startedSession ? 1 : 0,
            pending_ui_requests: 0,
          },
          { status: "error" },
          { sessionId, workspaceId },
        );
        cleanupBoundConnection(1011);
        ws.close(1011, "Session stream bootstrap retry required");
        return;
      }

      const bootstrapCurrentSeq =
        catchUp?.currentSeq ?? this.ctx.sessionRuntimes.getCurrentSeq(sessionId);
      sendForSession({
        type: "connected",
        session: hydratedSession,
        currentSeq: bootstrapCurrentSeq,
        ...(catchUp?.runtimeEpoch ? { runtimeEpoch: catchUp.runtimeEpoch } : {}),
      });

      const catchUpEvents = catchUp?.events ?? [];
      for (const event of catchUpEvents) {
        if (durable && restatedByConversationStream(event)) continue;
        sendForSession(event);
      }

      // The session is live now and this socket's declaration is known: record the shape before a
      // frame is built for it, so the drain below and the replay are already in the shape it draws.
      if (startupCapabilities) {
        this.ctx.sessions.declareSurfaceCapabilities(sessionId, connId, startupCapabilities);
        startupCapabilities = undefined;
      }

      // Events emitted after subscribe may also be present in the ring snapshot. Drain
      // them only after replay and discard sequenced overlap to preserve exactly-once,
      // monotonically ordered delivery at the catch-up/live boundary. Keep buffering
      // until the queue is empty so reentrant callbacks cannot overtake queued events.
      // A surface delivered here is not sent again by the subscribe replay below.
      const surfacedDuringBootstrap = new Set<string>();
      for (let index = 0; index < bootstrapLiveQueue.length; index += 1) {
        const queued = bootstrapLiveQueue[index];
        if (!queued) continue;
        const event = queued.message;
        if (typeof event.seq === "number" && event.seq <= bootstrapCurrentSeq) continue;
        broadcastForSession(event, queued.audience);
        const surfaceId = drawsAudience(queued.audience) ? establishedSurfaceId(event) : undefined;
        if (surfaceId !== undefined) surfacedDuringBootstrap.add(surfaceId);
      }
      bootstrapping = false;

      if (catchUpEvents.length > 0) {
        log.info("ws.bound_session_stream_bootstrap_replayed", {
          connId,
          sessionId,
          fromSeq: catchUpSinceSeq,
          currentSeq: bootstrapCurrentSeq,
          eventCount: catchUpEvents.length,
        });
      }

      const activeSession = this.ctx.sessionRuntimes.getActiveSession(sessionId) ?? hydratedSession;
      sendForSession({
        type: "state",
        session: this.ctx.ensureSessionContextWindow(activeSession),
      });

      const pendingUIMsgs = this.ctx.sessionRuntimes.getPendingUIRequestMessages(sessionId);
      for (const pendingUIMsg of pendingUIMsgs) {
        sendForSession(pendingUIMsg);
      }
      // A client that arrives after a plugin published a surface gets it now, in the shape it
      // draws: v1 until it declares composites, which then clears the projections it was sent.
      // One already sent above carries the same state, so it is not sent twice.
      for (const surfaceMessage of this.ctx.sessions.getSurfaceMessages(sessionId, connId)) {
        const surfaceId = establishedSurfaceId(surfaceMessage);
        if (surfaceId !== undefined && surfacedDuringBootstrap.has(surfaceId)) continue;
        broadcastForSession(surfaceMessage);
      }
      const pendingRebindNotice = takePendingWorktreeRebindNotice(sessionId);
      if (openResult.rebound || pendingRebindNotice) {
        sendForSession({
          type: "notice",
          id: `worktree-rebind:${sessionId}`,
          message: WORKTREE_REBIND_NOTICE,
        });
      }
      const pendingUIDialogCount = pendingUIMsgs.filter(
        (message) => message.type === "extension_ui_request",
      ).length;

      metrics?.record(
        "server.session_subscribe",
        {
          duration_ms: Date.now() - connectedAt,
          catchup_requested: catchUpEvents.length > 0 ? 1 : 0,
          catchup_complete: catchUp ? 1 : 0,
          started_session: openResult.startedSession ? 1 : 0,
          pending_ui_requests: pendingUIDialogCount,
        },
        { status: "ok" },
        { sessionId, workspaceId },
      );

      ws.on("message", (data, isBinary) => {
        const decoded = !isBinary ? parseIncomingJsonRecord(data) : undefined;
        const renewToken = incomingAuthRenewToken(decoded);
        if (renewToken !== undefined) {
          answerAuthRenew(renewToken);
          return;
        }
        queue = queue
          .then(async () => {
            if (connectionClosed) return;
            msgRecv += 1;

            if (!decoded) {
              const pcm = toBuffer(data);
              // Mic audio for a Live Voice call running on this connection.
              const handled = this.ctx.handleVoiceAudio?.(connId, pcm) === true;
              metrics?.record(
                "server.ws_message_received",
                { messages: 1, binary_bytes: handled ? pcm.byteLength : 0 },
                { stream: "session", message_type: "binary" },
              );
              if (handled) return;
              send({ type: "error", error: "Binary messages are not supported on session stream" });
              return;
            }

            if (!firstMessageRecorded && metrics) {
              firstMessageRecorded = true;
              metrics.record(
                "server.ws_first_message",
                { duration_ms: Date.now() - connectedAt },
                { stream: "session" },
              );
            }

            const parsed = parseIncomingSessionCommand(decoded);
            if (!parsed.ok) {
              // Malformed required fields without requestId stay on the
              // uncorrelated error frame. command_result is only for a known
              // type with a requestId, or an unknown type.
              if (
                parsed.command &&
                !(parsed.code === "invalid_field" && parsed.requestId === undefined)
              ) {
                send({
                  type: "command_result",
                  command: parsed.command,
                  requestId: parsed.requestId,
                  success: false,
                  error: parsed.error,
                  sessionId,
                });
              } else {
                send({ type: "error", error: parsed.error, sessionId });
              }
              return;
            }

            const msg = parsed.message;
            if (this.ctx.isConnectionAuthExpired?.(connId) && !msg.type.startsWith("voice_")) {
              send({ type: "error", error: "Access expired on this connection", sessionId });
              return;
            }
            metrics?.record(
              "server.ws_message_received",
              { messages: 1, binary_bytes: 0 },
              { stream: "session", message_type: msg.type },
            );
            const trace = msg as { requestId?: string; sessionId?: string };
            log.debug("ws.bound_session_stream_message_received", {
              connId,
              owner,
              messageType: msg.type,
              requestId: trace.requestId,
              sessionId: trace.sessionId ?? sessionId,
            });

            if (msg.type === "attach" || msg.type === "detach") {
              const reply = (success: boolean, error?: string): void => {
                if (msg.requestId !== undefined) {
                  send({
                    type: "command_result",
                    command: msg.type,
                    requestId: msg.requestId,
                    success,
                    ...(error ? { error } : {}),
                    sessionId,
                  });
                } else if (error) {
                  send({ type: "error", error, sessionId });
                }
              };
              if (msg.type === "detach") {
                stopConversationStream(msg.conversationId);
                reply(true);
                return;
              }
              const targetSession = this.ctx.storage.getSession(sessionId) ?? session;
              try {
                const conversationId =
                  await this.ctx.sessions.durableAccess.conversationStreamTarget(
                    targetSession,
                    msg,
                  );
                // One stream per conversation; a new attach replaces it.
                await startConversationStream(targetSession, conversationId, msg);
              } catch (error) {
                reply(false, safeErrorMessage(error));
                return;
              }
              if (connectionClosed) return;
              reply(true);
              return;
            }

            if (msg.type === "older") {
              const reply = (success: boolean, error?: string): void => {
                if (msg.requestId !== undefined) {
                  send({
                    type: "command_result",
                    command: "older",
                    requestId: msg.requestId,
                    success,
                    ...(error ? { error } : {}),
                    sessionId,
                  });
                } else if (error) {
                  send({ type: "error", error, sessionId });
                }
              };
              // Pages extend the replica this socket attached in full; without one there is none.
              if (!replicatesOwnConversation()) {
                reply(false, "Send attach before older");
                return;
              }
              let frame: ConversationStreamServerMessage;
              try {
                frame = await this.ctx.sessions.durableAccess.olderConversationEntries(
                  this.ctx.storage.getSession(sessionId) ?? session,
                  msg,
                );
              } catch (error) {
                reply(false, safeErrorMessage(error));
                return;
              }
              send(frame, true);
              reply(true);
              return;
            }

            switch (msg.type) {
              case "dictation_start":
              case "dictation_stop":
              case "dictation_cancel":
                send({
                  type: "dictation_error",
                  error: "Dictation uses the dedicated dictation stream",
                  fatal: false,
                } as ServerMessage);
                return;

              default: {
                const targetSessionId = msg.sessionId ?? sessionId;
                if (targetSessionId !== sessionId) {
                  const error = `Bound session stream cannot target session ${targetSessionId}`;
                  send({ type: "error", error, sessionId: targetSessionId });
                  if (typeof msg.requestId === "string" && msg.requestId.length > 0) {
                    send({
                      type: "command_result",
                      command: msg.type,
                      requestId: msg.requestId,
                      success: false,
                      error,
                      sessionId: targetSessionId,
                    });
                  }
                  return;
                }

                if (msg.type === "client_capabilities") declare(msg.capabilities);
                const targetSession = this.ctx.storage.getSession(sessionId);
                if (!targetSession) {
                  // Deleted under the stream: terminal for chat and for a call riding it.
                  send({
                    type: "error",
                    error: `Session not found: ${sessionId}`,
                    sessionId,
                    fatal: true,
                  });
                  return;
                }

                await this.ctx.handleClientMessage(
                  targetSession,
                  { ...msg, sessionId },
                  sendForSession,
                  { connId, authenticatedDeviceId, sendAudio },
                );
              }
            }
          })
          .catch((err: unknown) => {
            const message = safeErrorMessage(err);
            log.error("ws.bound_session_stream_message.error", {
              connId,
              sessionId,
              error: message,
            });
            send({ type: "error", error: message, sessionId });
          });
      });
      ws.off("message", startupRelay.messageHandler);
      startupRelay.unsubscribe?.();
      startupRelay.unsubscribe = undefined;
      for (const frame of startupMessages) ws.emit("message", frame.data, frame.isBinary);
    } catch (err: unknown) {
      const message = safeErrorMessage(err);
      metrics?.record(
        "server.session_subscribe",
        {
          duration_ms: Date.now() - connectedAt,
          catchup_requested: 0,
          catchup_complete: 0,
          started_session: 0,
          pending_ui_requests: 0,
        },
        { status: "error" },
        { sessionId, workspaceId },
      );
      // Session lifecycle wraps configuration failures for HTTP callers with a
      // typed 422 error. Keep the focused stream's policy close semantics for
      // that same terminal configuration boundary.
      const terminalAgentConfigurationFailure =
        err instanceof AgentConfigurationError ||
        (err instanceof SessionLifecycleError && err.status === 422);
      if (!terminalAgentConfigurationFailure) {
        send({ type: "error", error: message, sessionId });
      }
      const closeCode = terminalAgentConfigurationFailure ? 1008 : 1011;
      cleanupBoundConnection(closeCode);
      ws.close(
        closeCode,
        terminalAgentConfigurationFailure
          ? "Agent configuration unavailable"
          : "Session stream setup failed",
      );
      log.warn("ws.bound_session_stream_setup_failed", {
        connId,
        workspaceId,
        sessionId,
        error: message,
        ...(err instanceof AgentConfigurationError ? { failureCode: err.code } : {}),
      });
    }
  }
}

// ─── Dictation Stream Mux ───

type DictationStreamAccess = { expiresAt: number };

type DictationConnectionState = {
  manager: DictationManager;
  authExpired: boolean;
  expiresAt?: number;
};

export class DictationStreamMux {
  private connectionSeq = 0;
  private readonly connections = new Map<WebSocket, DictationConnectionState>();

  constructor(
    private ctx: Pick<
      StreamContext,
      "metrics" | "trackConnection" | "untrackConnection" | "createDictationManager" | "renewAccess"
    >,
  ) {}

  private nextConnId(pathTag: string): string {
    this.connectionSeq += 1;
    return `${pathTag}_${this.connectionSeq}`;
  }

  isRecording(ws: WebSocket): boolean {
    return Boolean(this.connections.get(ws)?.manager.isActive());
  }

  /** A renewed socket may start takes until its new token expires. */
  extendAccess(ws: WebSocket, expiresAt: number): void {
    const state = this.connections.get(ws);
    if (state) state.expiresAt = expiresAt;
  }

  markAuthExpired(ws: WebSocket): void {
    const state = this.connections.get(ws);
    if (!state) {
      if (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING) {
        ws.close(WS_CLOSE_AUTH_EXPIRED, WS_CLOSE_REASON_AUTH_EXPIRED);
      }
      return;
    }
    state.authExpired = true;
    if (!state.manager.isActive()) {
      ws.close(WS_CLOSE_AUTH_EXPIRED, WS_CLOSE_REASON_AUTH_EXPIRED);
    }
  }

  handleServerWebSocket(
    ws: WebSocket,
    upgradeReceivedAt?: number,
    access?: DictationStreamAccess,
  ): void {
    this.handleDictationWebSocket({
      ws,
      path: "/dictation/stream",
      pathTag: "dictation_stream",
      upgradeReceivedAt,
      access,
      logMetadata: {},
    });
  }

  private accessExpired(state: DictationConnectionState): boolean {
    if (state.authExpired) return true;
    return state.expiresAt !== undefined && Date.now() - CLOCK_SKEW_MS > state.expiresAt;
  }

  private handleDictationWebSocket({
    ws,
    path,
    pathTag,
    upgradeReceivedAt,
    access,
    logMetadata,
  }: {
    ws: WebSocket;
    path: string;
    pathTag: string;
    upgradeReceivedAt?: number;
    access?: DictationStreamAccess;
    logMetadata: Record<string, unknown>;
  }): void {
    const dictationManager = this.ctx.createDictationManager?.();
    const connectedAt = Date.now();
    const metrics = this.ctx.metrics;
    const connId = this.nextConnId(pathTag);
    if (upgradeReceivedAt && metrics) {
      metrics.record(
        "server.ws_handshake",
        { duration_ms: connectedAt - upgradeReceivedAt },
        { stream: "dictation" },
      );
    }

    log.info(`ws.${pathTag}_connected`, {
      connId,
      ...logMetadata,
      path,
      serverDictationAvailable: Boolean(dictationManager),
    });

    this.ctx.trackConnection(ws);
    const stopPing = startServerPing(ws, path, PING_INTERVAL_MS, metrics, connId);

    let msgSent = 0;
    let msgRecv = 0;
    const send = (msg: DictationServerMessage | StreamAuthRenewResultMessage): void => {
      if (ws.readyState !== WebSocket.OPEN) return;
      msgSent += 1;
      ws.send(JSON.stringify(msg));
      metrics?.record(
        "server.ws_message_sent",
        { messages: 1 },
        { stream: "dictation", message_type: msg.type },
      );
      const connection = this.connections.get(ws);
      // Accepted audio must deliver dictation_final (or a fatal error) before 4001.
      if (
        connection?.authExpired &&
        (msg.type === "dictation_final" || (msg.type === "dictation_error" && msg.fatal)) &&
        ws.readyState === WebSocket.OPEN
      ) {
        ws.close(WS_CLOSE_AUTH_EXPIRED, WS_CLOSE_REASON_AUTH_EXPIRED);
      }
    };

    if (!dictationManager) {
      metrics?.record("server.dictation_stream_error", {}, { reason: "dictation_unavailable" });
      send({
        type: "dictation_error",
        error: "Server dictation is unavailable",
        fatal: true,
      });
      stopPing();
      this.ctx.untrackConnection(ws);
      ws.close(1013, "Dictation unavailable");
      return;
    }

    const state: DictationConnectionState = {
      manager: dictationManager,
      authExpired: false,
      expiresAt: access?.expiresAt,
    };
    this.connections.set(ws, state);

    ws.on("message", (data, isBinary) => {
      msgRecv += 1;
      if (isBinary) {
        const buffer = toBuffer(data);
        metrics?.record(
          "server.ws_message_received",
          { messages: 1, binary_bytes: buffer.byteLength },
          { stream: "dictation", message_type: "binary_audio" },
        );
        dictationManager.handleAudioData(buffer);
        return;
      }

      const decoded = parseIncomingJsonRecord(data);
      const renewToken = incomingAuthRenewToken(decoded);
      if (renewToken !== undefined) {
        answerAuthRenewFrame(this.ctx.renewAccess, ws, renewToken, "dictation", send);
        return;
      }
      const parsed = parseIncomingDictationMessage(decoded);
      if (!parsed.ok) {
        send({ type: "dictation_error", error: parsed.error, fatal: false });
        return;
      }

      const msg = parsed.message;
      metrics?.record(
        "server.ws_message_received",
        { messages: 1, binary_bytes: 0 },
        { stream: "dictation", message_type: msg.type },
      );
      switch (msg.type) {
        case "dictation_start":
          if (this.accessExpired(state)) {
            send({
              type: "dictation_error",
              error: "Access token expired",
              fatal: false,
            });
            return;
          }
          dictationManager.handleControlMessage(msg as DictationClientMessage, send);
          return;
        case "dictation_stop":
        case "dictation_cancel":
          dictationManager.handleControlMessage(msg as DictationClientMessage, send);
          if (state.authExpired && !dictationManager.isActive()) {
            ws.close(WS_CLOSE_AUTH_EXPIRED, WS_CLOSE_REASON_AUTH_EXPIRED);
          }
          return;
        default:
          metrics?.record("server.dictation_stream_error", {}, { reason: "unsupported_message" });
          send({
            type: "dictation_error",
            error: `Unsupported dictation stream message: ${msg.type}`,
            fatal: false,
          });
      }
    });

    ws.on("close", (code) => {
      this.connections.delete(ws);
      dictationManager.handleDisconnect();
      stopPing();
      this.ctx.untrackConnection(ws);
      metrics?.record(
        "server.ws_session",
        {
          duration_ms: Date.now() - connectedAt,
          messages_sent: msgSent,
          messages_received: msgRecv,
        },
        { stream: "dictation", close_code: String(code) },
      );
      log.info(`ws.${pathTag}_closed`, {
        connId,
        ...logMetadata,
        code,
        msgSent,
        msgRecv,
      });
    });

    ws.on("error", (err) => {
      log.warn(`ws.${pathTag}_error`, {
        connId,
        ...logMetadata,
        error: safeErrorMessage(err),
      });
    });
  }
}
