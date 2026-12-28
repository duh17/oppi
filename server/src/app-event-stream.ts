import { randomBytes } from "node:crypto";
import { WebSocket, type RawData } from "ws";

import type { SessionBroadcastEvent } from "./session-broadcast.js";
import {
  pendingBlockingUIRequestCount,
  type PendingUIRequestProvider,
} from "./session-attention.js";
import { buildSessionSummary, sessionSummaryFingerprint } from "./session-summary.js";
import { isExtensionUISessionStreamOnlyMethod } from "./extension-ui-contract.js";
import { incomingAuthRenewToken, parseIncomingJsonRecord, startServerPing } from "./stream.js";
import {
  answerAuthRenew,
  MAX_AUTH_RENEW_FRAME_BYTES,
  type RenewStreamAccess,
} from "./stream-auth-renewal.js";
import type { RenderProviderPort } from "./render-preview.js";
import type { PhoneToolsPort } from "./shared/phone-relay.js";
import type { ServerTelemetry } from "./telemetry/server-telemetry.js";
import type { Storage } from "./storage.js";
import type { PairingApprovalEvents } from "./shared/device-pairing.js";
import type {
  AppEventMessage,
  AppEventSessionLifecycleType,
  PairingApprovalOutcome,
  PendingPairingApproval,
  ServerMessage,
  Session,
  SessionSummary,
  StreamAuthRenewResultMessage,
} from "./types.js";
import { createLogger } from "./logger.js";
import { deviceLogRef, safeErrorMessage } from "./log-utils.js";

const APP_EVENT_STREAM_PATH = "/app/events/stream";
const PING_INTERVAL_MS = 30_000;
const MAX_SESSION_ERROR_MESSAGE_LENGTH = 1_000;

/**
 * The recent broadcast events a reconnect can replay: at most this many, at most this many
 * bytes of them, and at most this old. A drop that missed more, or whose resume point is older,
 * reads the lists again so stale rows do not persist across long quiet stretches.
 */
export const APP_EVENT_REPLAY_MAX_EVENTS = 512;
export const APP_EVENT_REPLAY_MAX_BYTES = 256 * 1024;
export const APP_EVENT_REPLAY_MAX_AGE_MS = 5 * 60 * 1000;

/**
 * What a socket's upgrade asked for (capability `appEventStream` v2): `resume=1` asks for
 * numbered frames, and `streamEpoch` with `afterCursor` names the last event the client applied.
 */
export interface AppEventResumeRequest {
  streamEpoch?: string;
  afterCursor?: number;
}

/** Undefined when the socket did not ask for numbered frames (an app that predates them). */
export function parseAppEventResumeRequest(
  params: URLSearchParams,
): AppEventResumeRequest | undefined {
  if (params.get("resume") !== "1") return undefined;
  const streamEpoch = params.get("streamEpoch");
  const afterCursor = params.get("afterCursor");
  if (!streamEpoch || afterCursor === null || !/^\d{1,15}$/.test(afterCursor)) return {};
  return { streamEpoch, afterCursor: Number(afterCursor) };
}

/** One broadcast event as a numbered socket receives it. */
interface NumberedFrame {
  type: AppEventMessage["type"];
  text: string;
  bytes: number;
  emittedAt: number;
}

export const APP_EVENT_ALLOWED_TYPES = [
  "session_created",
  "session_imported",
  "session_discovered",
  "session_summary",
  "session_deleted",
  "session_ended",
  "stop_requested",
  "stop_confirmed",
  "stop_failed",
  "session_error",
  "extension_ui_request",
  "extension_ui_settled",
  "extension_ui_notification",
  "workspace_git_changed",
  "workspaces_changed",
  "pins_changed",
  "features_changed",
  "live_streams_changed",
  "pairing_approval_requested",
  "pairing_approval_settled",
] as const satisfies readonly AppEventMessage["type"][];

export const APP_EVENT_CONNECTION_TYPES = [
  "app_events_connected",
] as const satisfies readonly AppEventMessage["type"][];

/**
 * Sent to one socket (the render preview's chosen device), never broadcast. The `request_` ones only
 * another host sends, to the app of the person they wait for.
 */
export const APP_EVENT_TARGETED_TYPES = [
  "request_waiting",
  "request_settled",
  "render_requested",
  "render_settled",
  "phone_mcp",
] as const satisfies readonly AppEventMessage["type"][];

export const APP_EVENT_FORBIDDEN_SERVER_MESSAGE_TYPES = [
  "state",
  "connected",
  "stream_connected",
  "agent_start",
  "agent_end",
  "agent_settled",
  "text_delta",
  "thinking_delta",
  "message_end",
  "custom_card",
  "tool_start",
  "tool_update",
  "tool_output",
  "tool_end",
  "command_result",
  "turn_ack",
  "queue_state",
  "queue_item_started",
  "audio_stream",
  "dictation_ready",
  "dictation_result",
  "dictation_final",
  "dictation_error",
  "error",
  "git_status",
] as const satisfies readonly ServerMessage["type"][];

const appEventBroadcastTypeSet = new Set<string>([
  ...APP_EVENT_CONNECTION_TYPES,
  ...APP_EVENT_ALLOWED_TYPES,
]);
const appEventTargetedTypeSet = new Set<string>(APP_EVENT_TARGETED_TYPES);

/** Whether the stream may send this type at all, to every socket or to one. */
export function isAppEventAllowedType(type: string): type is AppEventMessage["type"] {
  return appEventBroadcastTypeSet.has(type) || appEventTargetedTypeSet.has(type);
}

export interface AppEventSessionRuntimeProvider extends PendingUIRequestProvider {
  getSessionSnapshot?: (sessionId: string) => Session | undefined;
}

export interface AppEventStreamContext {
  storage: Pick<Storage, "getSession">;
  sessionRuntimes: AppEventSessionRuntimeProvider;
  ensureSessionContextWindow: (session: Session) => Session;
  trackConnection: (ws: WebSocket) => void;
  untrackConnection: (ws: WebSocket) => void;
  metrics?: ServerTelemetry;
  now?: () => number;
  /** Answers `auth_renew`, one of the two client frames this stream reads. */
  renewAccess?: RenewStreamAccess;
  /**
   * Render preview's broker: given every paired device's socket, it reads that socket's
   * `render_provider` frames (the other client frame) and sends it targeted events.
   */
  renderProviders?: RenderProviderPort;
  /**
   * Phone tools: given every paired device's socket, it reads `phone_tools_provider` and
   * `phone_mcp` frames and sends that socket its `phone_mcp` events.
   */
  phoneTools?: PhoneToolsPort | null;
}

export interface AppEventEmitter {
  emitSessionCreated(session: Session): void;
  emitSessionImported(session: Session): void;
  emitSessionDiscovered(session: Session): void;
  emitSessionDeleted(session: Session): void;
  emitSessionSummary(session: Session): void;
  emitSessionSummaryById(sessionId: string): void;
  emitStopConfirmed(session: Session, source?: string, reason?: string): void;
  /** A workspace was created, changed or deleted; clients read `GET /workspaces` again. */
  emitWorkspacesChanged(): void;
  /**
   * The catalog's background look found another Git summary for the workspace's own folder;
   * clients read `GET /workspaces/{id}/git/summary` again.
   */
  emitWorkspaceGitChanged(workspaceId: string): void;
  /** The server's pins changed (`routes/pins.ts`); clients read `GET /pins` again. */
  emitPinsChanged(revision: number): void;
  /** A feature switch changed (`routes/server-features.ts`); clients read `/server/info` again. */
  emitFeaturesChanged(): void;
  /**
   * A live stream was defined or removed, went live or stopped, or was paused or resumed
   * (`live-streams/live-streams.ts`); clients read `GET /media/v1/streams` again.
   */
  emitLiveStreamsChanged(): void;
  handleSessionBroadcastEvent(payload: SessionBroadcastEvent): void;
}

const log = createLogger({ base: { component: "app_event_stream" } });

function toBuffer(data: RawData): Buffer {
  if (Buffer.isBuffer(data)) return data;
  if (Array.isArray(data)) return Buffer.concat(data);
  return Buffer.from(data);
}

function embeddedSessionId(event: ServerMessage, fallback: string): string {
  return typeof event.sessionId === "string" && event.sessionId.length > 0
    ? event.sessionId
    : fallback;
}

function sanitizeSessionErrorMessage(message: string): string {
  const normalized = Array.from(message)
    .filter((char) => {
      const code = char.charCodeAt(0);
      return code > 0x1f && code !== 0x7f;
    })
    .join("")
    .trim();
  if (normalized.length <= MAX_SESSION_ERROR_MESSAGE_LENGTH) {
    return normalized || "Session error";
  }
  return `${normalized.slice(0, MAX_SESSION_ERROR_MESSAGE_LENGTH)}…`;
}

export class AppEventStreamMux implements AppEventEmitter, PairingApprovalEvents {
  private connectionSeq = 0;
  private subscribers = new Set<(plain: string, numbered: NumberedFrame) => void>();
  private lastSummaryFingerprintBySession = new Map<string, string>();
  /** Names this boot's cursors: a client's cursor from another boot means nothing here. */
  private readonly streamEpoch = randomBytes(9).toString("base64url");
  /** The newest broadcast event's cursor; 0 before the first. */
  private lastCursor = 0;
  /** The newest broadcast events, oldest first, ending at `lastCursor` with no gap. */
  private replayRing: NumberedFrame[] = [];
  private replayRingBytes = 0;
  /** Emit time of the cursor just before `replayRing[0]` (cursor 0 at boot, or the last dropped frame). */
  private baseCursorEmittedAt: number;

  constructor(private readonly ctx: AppEventStreamContext) {
    this.baseCursorEmittedAt = this.now();
  }

  private nextConnId(): string {
    this.connectionSeq += 1;
    return `app_event_stream_${this.connectionSeq}`;
  }

  /** True while any client holds an open app-event stream. */
  hasSubscribers(): boolean {
    return this.subscribers.size > 0;
  }

  /**
   * `deviceId`: the paired device the socket was admitted for; absent for the owner's.
   * `resume`: what the upgrade asked of `parseAppEventResumeRequest`.
   */
  handleWebSocket(
    ws: WebSocket,
    upgradeReceivedAt?: number,
    deviceId?: string,
    resume?: AppEventResumeRequest,
  ): void {
    const connectedAt = this.now();
    const metrics = this.ctx.metrics;
    const connId = this.nextConnId();
    const numbered = resume !== undefined;
    const replay = resume ? this.replayAfter(resume, connectedAt) : undefined;

    if (upgradeReceivedAt && metrics) {
      metrics.record(
        "server.ws_handshake",
        { duration_ms: connectedAt - upgradeReceivedAt },
        { stream: "app_events" },
      );
    }

    const deviceRef = deviceId !== undefined ? deviceLogRef(deviceId) : undefined;
    log.info("ws.app_event_stream_connected", {
      connId,
      path: APP_EVENT_STREAM_PATH,
      ...(deviceRef ? { deviceRef } : {}),
      ...(resume?.afterCursor !== undefined
        ? { resumed: replay !== undefined, replayed: replay?.length ?? 0 }
        : {}),
    });

    this.ctx.trackConnection(ws);
    const stopPing = startServerPing(ws, APP_EVENT_STREAM_PATH, PING_INTERVAL_MS, metrics, connId);

    let msgSent = 0;
    let msgRecv = 0;
    let connectionClosed = false;

    const sendText = (type: string, text: string): boolean => {
      if (ws.readyState !== WebSocket.OPEN) {
        return false;
      }
      msgSent += 1;
      ws.send(text);
      metrics?.record(
        "server.ws_message_sent",
        { messages: 1 },
        { stream: "app_events", message_type: type },
      );
      return true;
    };
    const send = (message: AppEventMessage | StreamAuthRenewResultMessage): boolean =>
      sendText(message.type, JSON.stringify(message));

    const subscriber = (plain: string, frame: NumberedFrame): void => {
      sendText(frame.type, numbered ? frame.text : plain);
    };
    this.subscribers.add(subscriber);
    // Only a paired device's socket can draw: the owner token, which agents on this Mac can
    // reach, never registers a provider.
    const provider =
      deviceId !== undefined ? this.ctx.renderProviders?.attach(deviceId, send) : undefined;
    const phone = deviceId !== undefined ? this.ctx.phoneTools?.attach(deviceId, send) : undefined;

    const cleanup = (code: number, reason?: Buffer): void => {
      if (connectionClosed) return;
      connectionClosed = true;
      this.subscribers.delete(subscriber);
      provider?.closed();
      phone?.closed();
      stopPing();
      this.ctx.untrackConnection(ws);
      metrics?.record(
        "server.ws_session",
        {
          duration_ms: this.now() - connectedAt,
          messages_sent: msgSent,
          messages_received: msgRecv,
        },
        { stream: "app_events", close_code: String(code) },
      );
      log.info("ws.app_event_stream_disconnected", {
        connId,
        ...(deviceRef ? { deviceRef } : {}),
        code,
        reason: reason?.toString() || undefined,
        sent: msgSent,
        recv: msgRecv,
        durationMs: this.now() - connectedAt,
      });
    };

    ws.on("message", (data, isBinary) => {
      msgRecv += 1;
      if (isBinary) {
        metrics?.record(
          "server.ws_message_received",
          { messages: 1, binary_bytes: toBuffer(data).byteLength },
          { stream: "app_events", message_type: "binary" },
        );
        return;
      }
      // `auth_renew`, `render_provider` and `phone_tools_provider` are small: a larger frame is
      // parsed only on a socket serving phone tools, and is then read only as `phone_mcp`.
      const bytes = toBuffer(data).byteLength;
      const large = bytes > MAX_AUTH_RENEW_FRAME_BYTES;
      const decoded =
        !large || phone?.readsLargeFrames() ? parseIncomingJsonRecord(data) : undefined;
      if (phone && decoded?.ok && decoded.record.type === "phone_mcp") {
        phone.frame(decoded.record, bytes);
        metrics?.record(
          "server.ws_message_received",
          { messages: 1, binary_bytes: 0 },
          { stream: "app_events", message_type: "phone_mcp" },
        );
        return;
      }
      if (large) {
        metrics?.record(
          "server.ws_message_received",
          { messages: 1, binary_bytes: 0 },
          { stream: "app_events", message_type: "client_frame_ignored" },
        );
        return;
      }
      const renewToken = incomingAuthRenewToken(decoded);
      if (renewToken !== undefined) {
        answerAuthRenew(this.ctx.renewAccess, ws, renewToken, "app_events", send);
        return;
      }
      if (provider && decoded?.ok && decoded.record.type === "render_provider") {
        provider.frame(decoded.record);
        metrics?.record(
          "server.ws_message_received",
          { messages: 1, binary_bytes: 0 },
          { stream: "app_events", message_type: "render_provider" },
        );
        return;
      }
      if (phone && decoded?.ok && decoded.record.type === "phone_tools_provider") {
        phone.frame(decoded.record);
        metrics?.record(
          "server.ws_message_received",
          { messages: 1, binary_bytes: 0 },
          { stream: "app_events", message_type: "phone_tools_provider" },
        );
        return;
      }
      metrics?.record(
        "server.ws_message_received",
        { messages: 1, binary_bytes: 0 },
        { stream: "app_events", message_type: "client_frame_ignored" },
      );
    });

    ws.on("close", cleanup);
    ws.on("error", (err) => {
      log.warn("ws.app_event_stream_error", {
        connId,
        error: safeErrorMessage(err),
      });
    });

    send({
      type: "app_events_connected",
      serverTime: this.now(),
      snapshotRequired: replay === undefined,
      ...(numbered ? { streamEpoch: this.streamEpoch, cursor: this.lastCursor } : {}),
    });
    for (const frame of replay ?? []) {
      sendText(frame.type, frame.text);
    }
  }

  /**
   * Every broadcast event after `afterCursor`, oldest first, when this boot still holds them all
   * and the resume point is at most `APP_EVENT_REPLAY_MAX_AGE_MS` old; undefined when the client
   * must read its lists again.
   */
  private replayAfter(request: AppEventResumeRequest, now: number): NumberedFrame[] | undefined {
    const after = request.afterCursor;
    if (
      request.streamEpoch !== this.streamEpoch ||
      after === undefined ||
      after > this.lastCursor
    ) {
      return undefined;
    }
    const missed = this.lastCursor - after;
    if (missed > this.replayRing.length) return undefined;
    const firstMissedIndex = this.replayRing.length - missed;
    const resumePoint = firstMissedIndex > 0 ? this.replayRing[firstMissedIndex - 1] : undefined;
    if (now - (resumePoint?.emittedAt ?? this.baseCursorEmittedAt) > APP_EVENT_REPLAY_MAX_AGE_MS) {
      return undefined;
    }
    return this.replayRing.slice(firstMissedIndex);
  }

  private remember(frame: NumberedFrame): void {
    this.replayRing.push(frame);
    this.replayRingBytes += frame.bytes;
    while (
      this.replayRing.length > APP_EVENT_REPLAY_MAX_EVENTS ||
      this.replayRingBytes > APP_EVENT_REPLAY_MAX_BYTES
    ) {
      const dropped = this.replayRing.shift();
      if (!dropped) break;
      this.replayRingBytes -= dropped.bytes;
      this.baseCursorEmittedAt = dropped.emittedAt;
    }
  }

  emitSessionCreated(session: Session): void {
    this.emitSessionLifecycle("session_created", session);
  }

  emitSessionImported(session: Session): void {
    this.emitSessionLifecycle("session_imported", session);
  }

  emitSessionDiscovered(session: Session): void {
    this.emitSessionLifecycle("session_discovered", session);
  }

  emitSessionDeleted(session: Session): void {
    this.emit({
      type: "session_deleted",
      sessionId: session.id,
      ...(session.workspaceId ? { workspaceId: session.workspaceId } : {}),
      emittedAt: this.now(),
    });
  }

  emitSessionSummary(session: Session): void {
    const summary = this.summaryFromSession(session);
    this.emitSummary(summary);
  }

  emitSessionSummaryById(sessionId: string): void {
    const session = this.sessionSnapshot(sessionId);
    if (!session) {
      return;
    }
    this.emitSessionSummary(session);
  }

  emitWorkspacesChanged(): void {
    this.emit({ type: "workspaces_changed", emittedAt: this.now() });
  }

  emitWorkspaceGitChanged(workspaceId: string): void {
    this.emit({
      type: "workspace_git_changed",
      workspaceId,
      emittedAt: this.now(),
      reason: "catalog_probe",
    });
  }

  emitPinsChanged(revision: number): void {
    this.emit({ type: "pins_changed", emittedAt: this.now(), revision });
  }

  emitFeaturesChanged(): void {
    this.emit({ type: "features_changed", emittedAt: this.now() });
  }

  emitLiveStreamsChanged(): void {
    this.emit({ type: "live_streams_changed", emittedAt: this.now() });
  }

  emitPairingApprovalRequested(approval: PendingPairingApproval): void {
    this.emit({ type: "pairing_approval_requested", emittedAt: this.now(), approval });
  }

  emitPairingApprovalSettled(approvalId: string, outcome: PairingApprovalOutcome): void {
    this.emit({ type: "pairing_approval_settled", emittedAt: this.now(), approvalId, outcome });
  }

  emitStopConfirmed(session: Session, source = "user", reason?: string): void {
    this.emit({
      type: "stop_confirmed",
      sessionId: session.id,
      ...(session.workspaceId ? { workspaceId: session.workspaceId } : {}),
      emittedAt: this.now(),
      source,
      ...(reason ? { reason } : {}),
    });
    this.emitSessionSummary(session);
  }

  handleSessionBroadcastEvent(payload: SessionBroadcastEvent): void {
    for (const message of this.mapSessionBroadcastEvent(payload)) {
      this.emit(message);
    }
  }

  private mapSessionBroadcastEvent(payload: SessionBroadcastEvent): AppEventMessage[] {
    const event = payload.event;
    const sessionId = embeddedSessionId(event, payload.sessionId);
    const emittedAt = this.now();

    switch (event.type) {
      case "state": {
        return [this.summaryMessageFromSession(event.session, emittedAt)];
      }
      case "session_summary":
        return [this.summaryMessageFromSummary(event.summary, sessionId, emittedAt)];
      case "session_deleted": {
        const targetSessionId = event.sessionId || sessionId;
        const workspaceId = this.workspaceIdForSession(targetSessionId);
        return [
          {
            type: "session_deleted",
            sessionId: targetSessionId,
            ...(workspaceId ? { workspaceId } : {}),
            emittedAt,
          },
        ];
      }
      case "session_ended": {
        const workspaceId = this.workspaceIdForSession(sessionId);
        return [
          {
            type: "session_ended",
            sessionId,
            ...(workspaceId ? { workspaceId } : {}),
            emittedAt,
            reason: event.reason,
          },
        ];
      }
      case "stop_requested":
      case "stop_confirmed":
      case "stop_failed": {
        const workspaceId = this.workspaceIdForSession(sessionId);
        return [
          {
            type: event.type,
            sessionId,
            ...(workspaceId ? { workspaceId } : {}),
            emittedAt,
            source: event.source,
            ...(event.reason ? { reason: event.reason } : {}),
          },
        ];
      }
      case "error": {
        const workspaceId = this.workspaceIdForSession(sessionId);
        return [
          {
            type: "session_error",
            sessionId,
            ...(workspaceId ? { workspaceId } : {}),
            emittedAt,
            message: sanitizeSessionErrorMessage(event.error),
            ...(event.code ? { code: event.code } : {}),
            ...(event.fatal !== undefined ? { fatal: event.fatal } : {}),
          },
        ];
      }
      case "extension_ui_request": {
        const workspaceId = this.workspaceIdForSession(sessionId);
        const request: Extract<AppEventMessage, { type: "extension_ui_request" }> = {
          type: "extension_ui_request",
          sessionId,
          ...(workspaceId ? { workspaceId } : {}),
          emittedAt,
          id: event.id,
          method: event.method,
          ...(event.title !== undefined ? { title: event.title } : {}),
          ...(event.options !== undefined ? { options: event.options } : {}),
          ...(event.message !== undefined ? { message: event.message } : {}),
          ...(event.placeholder !== undefined ? { placeholder: event.placeholder } : {}),
          ...(event.prefill !== undefined ? { prefill: event.prefill } : {}),
          ...(event.timeout !== undefined ? { timeout: event.timeout } : {}),
          ...(event.timeoutAt !== undefined ? { timeoutAt: event.timeoutAt } : {}),
          ...(event.questions !== undefined ? { questions: event.questions } : {}),
          ...(event.allowCustom !== undefined ? { allowCustom: event.allowCustom } : {}),
          ...(event.url !== undefined ? { url: event.url } : {}),
          ...(event.extensionScopeId !== undefined
            ? { extensionScopeId: event.extensionScopeId }
            : {}),
          ...(event.extensionDisplayName !== undefined
            ? { extensionDisplayName: event.extensionDisplayName }
            : {}),
        };
        return [request, ...this.summaryMessagesForSessionId(sessionId, emittedAt)];
      }
      case "extension_ui_settled": {
        const workspaceId = this.workspaceIdForSession(sessionId);
        return [
          {
            type: "extension_ui_settled",
            sessionId,
            ...(workspaceId ? { workspaceId } : {}),
            emittedAt,
            id: event.id,
          },
          ...this.summaryMessagesForSessionId(sessionId, emittedAt),
        ];
      }
      case "extension_ui_notification": {
        if (isExtensionUISessionStreamOnlyMethod(event.method)) return [];
        const workspaceId = this.workspaceIdForSession(sessionId);
        return [
          {
            type: "extension_ui_notification",
            sessionId,
            ...(workspaceId ? { workspaceId } : {}),
            emittedAt,
            method: event.method,
            ...(event.message !== undefined ? { message: event.message } : {}),
            ...(event.notifyType !== undefined ? { notifyType: event.notifyType } : {}),
            ...(event.statusKey !== undefined ? { statusKey: event.statusKey } : {}),
            ...(event.statusText !== undefined ? { statusText: event.statusText } : {}),
            ...(event.title !== undefined ? { title: event.title } : {}),
            ...(event.text !== undefined ? { text: event.text } : {}),
            ...(event.widgetKey !== undefined ? { widgetKey: event.widgetKey } : {}),
            ...(event.widgetLines !== undefined ? { widgetLines: event.widgetLines } : {}),
            ...(event.widgetPlacement !== undefined
              ? { widgetPlacement: event.widgetPlacement }
              : {}),
            ...(event.extensionScopeId !== undefined
              ? { extensionScopeId: event.extensionScopeId }
              : {}),
            ...(event.extensionDisplayName !== undefined
              ? { extensionDisplayName: event.extensionDisplayName }
              : {}),
            ...(event.nativeSurface !== undefined ? { nativeSurface: event.nativeSurface } : {}),
            ...(event.workingIndicator !== undefined
              ? { workingIndicator: event.workingIndicator }
              : {}),
            ...(event.workingVisible !== undefined ? { workingVisible: event.workingVisible } : {}),
            ...(event.hiddenThinkingLabel !== undefined
              ? { hiddenThinkingLabel: event.hiddenThinkingLabel }
              : {}),
            ...(event.toolsExpanded !== undefined ? { toolsExpanded: event.toolsExpanded } : {}),
          },
        ];
      }
      case "git_status":
        return [
          {
            type: "workspace_git_changed",
            workspaceId: event.workspaceId,
            ...(event.worktreeId ? { worktreeId: event.worktreeId } : {}),
            sessionId,
            emittedAt,
            reason: "mutation_tool",
          },
        ];
      default:
        return [];
    }
  }

  private emitSessionLifecycle(type: AppEventSessionLifecycleType, session: Session): void {
    const summary = this.summaryFromSession(session);
    this.recordSummaryFingerprint(summary);
    this.emit({
      type,
      sessionId: summary.id,
      ...(summary.workspaceId ? { workspaceId: summary.workspaceId } : {}),
      emittedAt: this.now(),
      summary,
    });
  }

  private emitSummary(summary: SessionSummary): void {
    const message: Extract<AppEventMessage, { type: "session_summary" }> = {
      type: "session_summary",
      sessionId: summary.id,
      ...(summary.workspaceId ? { workspaceId: summary.workspaceId } : {}),
      emittedAt: this.now(),
      summary,
    };
    this.emit(message);
  }

  private emit(message: AppEventMessage): void {
    // A targeted type (a render request) is never broadcast.
    if (!appEventBroadcastTypeSet.has(message.type)) {
      return;
    }

    if (message.type === "session_summary") {
      const fingerprint = sessionSummaryFingerprint(message.summary);
      if (this.lastSummaryFingerprintBySession.get(message.sessionId) === fingerprint) {
        return;
      }
      this.lastSummaryFingerprintBySession.set(message.sessionId, fingerprint);
    }

    // Numbered even with no socket open: a client that reconnects replays what it missed.
    this.lastCursor += 1;
    const plain = JSON.stringify(message);
    const text = `${plain.slice(0, -1)},"cursor":${this.lastCursor}}`;
    const frame: NumberedFrame = {
      type: message.type,
      text,
      bytes: Buffer.byteLength(text),
      emittedAt: this.now(),
    };
    this.remember(frame);

    for (const callback of this.subscribers) {
      try {
        callback(plain, frame);
      } catch (err) {
        log.error("app_event_stream.subscriber_callback.failed", {
          messageType: message.type,
          error: safeErrorMessage(err),
        });
      }
    }
  }

  private summaryMessageFromSession(
    session: Session,
    emittedAt: number,
  ): Extract<AppEventMessage, { type: "session_summary" }> {
    const summary = this.summaryFromSession(session);
    return {
      type: "session_summary",
      sessionId: summary.id,
      ...(summary.workspaceId ? { workspaceId: summary.workspaceId } : {}),
      emittedAt,
      summary,
    };
  }

  private summaryMessageFromSummary(
    summary: SessionSummary,
    sessionId: string,
    emittedAt: number,
  ): Extract<AppEventMessage, { type: "session_summary" }> {
    const session = this.sessionSnapshot(summary.id) ?? this.sessionSnapshot(sessionId);
    const enriched = this.enrichSummary({
      ...summary,
      ...(summary.workspaceId === undefined && session?.workspaceId
        ? { workspaceId: session.workspaceId }
        : {}),
      ...(summary.workspaceName === undefined && session?.workspaceName
        ? { workspaceName: session.workspaceName }
        : {}),
      ...(summary.contextWindow === undefined && session?.contextWindow !== undefined
        ? { contextWindow: session.contextWindow }
        : {}),
    });
    return {
      type: "session_summary",
      sessionId: enriched.id,
      ...(enriched.workspaceId ? { workspaceId: enriched.workspaceId } : {}),
      emittedAt,
      summary: enriched,
    };
  }

  private summaryMessagesForSessionId(
    sessionId: string,
    emittedAt: number,
  ): Array<Extract<AppEventMessage, { type: "session_summary" }>> {
    const session = this.sessionSnapshot(sessionId);
    if (!session) {
      return [];
    }
    return [this.summaryMessageFromSession(session, emittedAt)];
  }

  private summaryFromSession(session: Session): SessionSummary {
    return this.enrichSummary(buildSessionSummary(this.ctx.ensureSessionContextWindow(session)));
  }

  private enrichSummary(summary: SessionSummary): SessionSummary {
    const pendingAskCount = this.pendingAskCount(summary.id);
    return pendingAskCount === undefined ? { ...summary } : { ...summary, pendingAskCount };
  }

  private pendingAskCount(sessionId: string): number | undefined {
    try {
      return pendingBlockingUIRequestCount(this.ctx.sessionRuntimes, sessionId);
    } catch {
      return undefined;
    }
  }

  private recordSummaryFingerprint(summary: SessionSummary): void {
    this.lastSummaryFingerprintBySession.set(summary.id, sessionSummaryFingerprint(summary));
  }

  private sessionSnapshot(sessionId: string): Session | undefined {
    return (
      this.ctx.sessionRuntimes.getSessionSnapshot?.(sessionId) ??
      this.ctx.storage.getSession(sessionId) ??
      undefined
    );
  }

  private workspaceIdForSession(sessionId: string): string | undefined {
    return this.sessionSnapshot(sessionId)?.workspaceId;
  }

  private now(): number {
    return this.ctx.now?.() ?? Date.now();
  }
}
