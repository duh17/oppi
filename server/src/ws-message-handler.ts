import { randomUUID } from "node:crypto";

import {
  runtimeCommandFailure,
  runtimeCommandSuccess,
  type AgentRuntimeCommandTransport,
  type AgentRuntimeEventTransport,
  type HeldTurnInput,
} from "./agent-runtime-transport.js";
import { consumeSyntheticE2EUIRequest, recordE2EUIResponse } from "./e2e-ui-harness-state.js";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import {
  modelCandidatesFromModelInfo,
  ModelProviderRequiredError,
  modelUnavailableMessage,
  resolveModelSwitch,
} from "./model-resolution.js";
import { AiSharingRequiredError, requireSharing, voiceRecipient } from "./shared/ai-sharing.js";
import type { AiSharing, AiSharingRecipient } from "./shared/types/protocol.js";
import { checksOwnModelSwitch, runtimeLogTag } from "./session-runtime-capabilities.js";
import { composeModelId } from "./session-state.js";
import type { VoiceCallController, VoiceCallFrontendConnection } from "./continuous-voice-call.js";
import type { VoiceCallMediaCoordinator } from "./continuous-voice-media.js";
import type {
  ChatAttachmentRef,
  ClientMessage,
  ModelInfo,
  PromptContextItem,
  ServerMessage,
  Session,
} from "./types.js";
import { asRecord } from "./shared/json-shape.js";
import { readPromptContext } from "./shared/prompt-context.js";

const log = createLogger({ base: { component: "ws_message_handler" } });

interface TurnCommandMessage {
  message: string;
  attachments?: ChatAttachmentRef[];
  context?: PromptContextItem[];
  clientTurnId?: string;
  requestId?: string;
  sharing?: AiSharing;
}

/** `code`, and who has to be allowed, of a refusal the client answers in its own words. */
function refusal(error: unknown): { code?: string; sharingRequired?: AiSharingRecipient } {
  if (error instanceof AiSharingRequiredError)
    return { code: error.code, sharingRequired: error.required };
  return error instanceof ModelProviderRequiredError ? { code: error.code } : {};
}

export type WsSessionCommands = AgentRuntimeCommandTransport &
  Pick<AgentRuntimeEventTransport, "subscribe"> & {
    /** Retarget a session with no live runtime; undefined when it is live or terminal-owned. */
    setInactiveSessionModel(sessionId: string, model: string): Promise<Session | undefined>;
    supportsLiveVoice(sessionId: string): boolean;
  };

export interface WsMessageHandlerDeps {
  sessions: WsSessionCommands;
  ensureSessionContextWindow: (session: Session) => Session;
  /** Picker catalog (GET /models): enabled models whose provider has auth. */
  getModelCatalog: () => ModelInfo[];
  emitSessionSummary?: (session: Session) => void;
  /**
   * The owner's Stop (`SessionLifecycleService.stopSession`), which `stop_session` runs as the
   * HTTP stop does: it withdraws the messages held for the session while the server drains for a
   * restart, and dismisses the error the session rests on. Other stops (idle timeout, auto-stop)
   * keep both.
   */
  ownerStop: (session: Session) => Promise<void>;
  voiceCalls?: VoiceCallController;
  voiceMedia?: VoiceCallMediaCoordinator;
  /** Who a switch to exactly this model gives a stopped or terminal session to. */
  switchRecipient: (provider: string, id: string) => Promise<AiSharingRecipient>;
  /** Where a Live Voice call's audio goes now (`voiceBackends[].target`). */
  liveVoiceTarget?: () => Promise<string | undefined>;
}

export interface WsCommandMeta {
  connId?: string;
  /**
   * HTTP callers have no session stream, so forwarded commands would otherwise report
   * nothing: the runtime broadcasts their command_result. When set, the result matching
   * the request's requestId is also delivered through `send`.
   */
  captureRuntimeResult?: boolean;
  authenticatedDeviceId?: string;
  sendAudio?: (pcm: Buffer) => void;
}

function legacyImageCount(value: unknown): number {
  const images = asRecord(value)?.images;
  return Array.isArray(images) ? images.length : 0;
}

export class WsMessageHandler {
  constructor(private readonly deps: WsMessageHandlerDeps) {}

  async handleClientMessage(
    session: Session,
    msg: ClientMessage,
    send: (msg: ServerMessage) => void,
    meta: WsCommandMeta = {},
  ): Promise<void> {
    try {
      await this.requireCommandSharing(session, msg);
      if (msg.type === "set_model" && (await this.setInactiveSessionModel(session, msg, send)))
        return;
    } catch (error) {
      const { code, sharingRequired } = refusal(error);
      const requestId = "requestId" in msg ? msg.requestId : undefined;
      if (!requestId && !sharingRequired) throw error;
      send(
        runtimeCommandFailure(msg.type, requestId, safeErrorMessage(error), code, sharingRequired),
      );
      return;
    }
    switch (msg.type) {
      case "prompt":
        await this.handleTurnCommand(
          session,
          "prompt",
          msg,
          send,
          (id, text, opts) =>
            this.deps.sessions.sendPrompt(id, text, {
              ...opts,
              streamingBehavior: msg.streamingBehavior,
              timestamp: Date.now(),
            }),
          meta,
        );
        return;

      case "steer":
        await this.handleTurnCommand(
          session,
          "steer",
          msg,
          send,
          (id, text, opts) => this.deps.sessions.sendSteer(id, text, opts),
          meta,
        );
        return;

      case "follow_up":
        await this.handleTurnCommand(
          session,
          "follow_up",
          msg,
          send,
          (id, text, opts) => this.deps.sessions.sendFollowUp(id, text, opts),
          meta,
        );
        return;

      case "abort":
      case "stop":
        await this.handleStopCommand(session, msg, send, meta);
        return;

      case "stop_session":
        await this.handleStopSessionCommand(session, msg, send, meta);
        return;

      case "get_state": {
        const active = this.deps.sessions.getActiveSession(session.id);
        if (active) {
          send({ type: "state", session: this.deps.ensureSessionContextWindow(active) });
        }
        return;
      }

      case "get_queue": {
        await this.handleGetQueueCommand(session, msg, send, meta);
        return;
      }

      case "remove_queued_message":
      case "take_queue": {
        await this.handleQueueWithdrawalCommand(session, msg, send);
        return;
      }

      case "extension_ui_response": {
        recordE2EUIResponse(session.id, msg);
        const ok = await this.deps.sessions.respondToUIRequest(session.id, {
          type: "extension_ui_response",
          id: msg.id,
          value: msg.value,
          confirmed: msg.confirmed,
          cancelled: msg.cancelled,
        });
        if (!ok) {
          if (consumeSyntheticE2EUIRequest(session.id, msg.id)) {
            return;
          }
          send({ type: "error", error: `UI request not found: ${msg.id}` });
        }
        return;
      }

      case "voice_call_start":
      case "voice_call_attach":
      case "voice_call_keepalive":
      case "voice_call_end":
      case "voice_call_barge_in":
        await this.handleVoiceCommand(session, msg, send, meta);
        return;

      // ── RPC passthrough — forward to pi and return result ──
      case "get_messages":
      case "get_fork_messages":
      case "get_session_tree":
      case "navigate_tree":
      case "get_session_stats":
      case "get_prompt_section":
      case "get_commands":
      case "share_session":
      case "set_model":
      case "run_card_action":
      case "set_thinking_level":
      case "reload":
      case "set_session_name":
      case "compact": {
        const commandStart = Date.now();
        // HTTP callers read results only from the response, so a requestless command gets
        // a server-side correlation id; otherwise its broadcast result could not be matched.
        const requestId =
          msg.requestId ?? (meta.captureRuntimeResult ? `http-${randomUUID()}` : undefined);
        // Checked above, but for a live session's model switch, which its own runtime checks. A
        // terminal session's Pi and its log have no use for the permissions.
        const { sharing, ...rest } = { ...msg, requestId };
        const command =
          sharing && msg.type === "set_model" && checksOwnModelSwitch(session)
            ? { ...rest, sharing }
            : rest;

        // Heartbeat pair: received/completed are debug. Failures stay warn.
        log.debug("ws.command.received", {
          connId: meta.connId,
          sessionId: session.id,
          runtime: runtimeLogTag(session),
          command: msg.type,
          requestId,
        });

        const capture =
          meta.captureRuntimeResult && requestId
            ? this.captureRuntimeResult(session.id, requestId, send)
            : undefined;
        try {
          await this.deps.sessions.forwardClientCommand(session.id, command, requestId);
          if (capture && !capture.delivered()) {
            send(
              runtimeCommandFailure(
                msg.type,
                requestId,
                "The session runtime has not reported a result for this command yet",
              ),
            );
          }

          log.debug("ws.command.completed", {
            connId: meta.connId,
            sessionId: session.id,
            runtime: runtimeLogTag(session),
            command: msg.type,
            requestId,
            durationMs: Date.now() - commandStart,
          });

          return;
        } catch (err: unknown) {
          const message = safeErrorMessage(err);

          log.warn("ws.command.failed", {
            connId: meta.connId,
            sessionId: session.id,
            runtime: runtimeLogTag(session),
            command: msg.type,
            requestId,
            durationMs: Date.now() - commandStart,
            error: message,
          });

          if (requestId) {
            send(runtimeCommandFailure(msg.type, requestId, message));
            return;
          }

          throw err;
        } finally {
          capture?.stop();
        }
      }

      // Dictation messages are handled on the dedicated dictation stream.
      case "dictation_start":
      case "dictation_stop":
      case "dictation_cancel":
        return;

      default: {
        // Compile-time: ensures all ClientMessage cases are handled above.
        // Runtime: unknown types (e.g. future protocol additions) get an error reply.
        const unhandled: never = msg;
        const raw = unhandled as unknown as { type?: string; requestId?: string };
        send(
          runtimeCommandFailure(
            raw.type ?? "unknown",
            raw.requestId ?? "",
            `Unsupported command type: ${raw.type ?? "unknown"}`,
          ),
        );
        return;
      }
    }
  }

  /**
   * The check of everything but a turn that gives a person's words or the conversation to a model:
   * a turn is checked where its runtime admits it (`SessionInputCoordinator`). A model switch is
   * one, since a running answer and waiting messages go on with the new model: it is checked where
   * its model is resolved, here for a terminal's Pi, which takes the named one or none.
   */
  private async requireCommandSharing(session: Session, msg: ClientMessage): Promise<void> {
    const { sharing } = msg;
    if (!sharing) return;
    switch (msg.type) {
      case "navigate_tree":
        if (!msg.summarize) return;
        break;
      case "extension_ui_response":
        // A yes, a no or a dismissal has none of the person's words.
        if (msg.value === undefined) return;
        break;
      case "voice_call_start":
        requireSharing(sharing, voiceRecipient("liveVoice", await this.deps.liveVoiceTarget?.()));
        break;
      case "set_model":
        if (!checksOwnModelSwitch(session))
          requireSharing(sharing, await this.deps.switchRecipient(msg.provider, msg.modelId));
        return;
      case "compact":
      case "run_card_action":
        break;
      default:
        return;
    }
    const model = msg.type === "run_card_action" ? msg.model : undefined;
    requireSharing(sharing, await this.deps.sessions.modelRecipient(session.id, model));
  }

  private async handleVoiceCommand(
    session: Session,
    msg: Extract<
      ClientMessage,
      {
        type:
          | "voice_call_start"
          | "voice_call_attach"
          | "voice_call_keepalive"
          | "voice_call_end"
          | "voice_call_barge_in";
      }
    >,
    send: (msg: ServerMessage) => void,
    meta: WsCommandMeta,
  ): Promise<void> {
    const requestId = msg.requestId;
    try {
      const voiceCalls = this.deps.voiceCalls;
      if (!voiceCalls) throw new Error("Continuous voice control is unavailable");
      if (!meta.connId || !meta.authenticatedDeviceId) {
        throw new Error("Continuous voice requires an authenticated paired device");
      }
      const frontend: VoiceCallFrontendConnection = {
        connectionId: meta.connId,
        authenticatedDeviceId: meta.authenticatedDeviceId,
        send,
        sendAudio: meta.sendAudio,
      };

      if (msg.type === "voice_call_start") {
        if (!this.deps.sessions.supportsLiveVoice(session.id)) {
          throw new Error("Live Voice works in sessions Oppi runs, not terminal mirrors");
        }
        const result = voiceCalls.startCall(
          { controlSessionId: session.id, clientCallId: msg.clientCallId, sharing: msg.sharing },
          frontend,
        );
        await this.attachVoiceMedia(
          result.state.callId,
          result.state.controllerLeaseEpoch,
          frontend,
          session.id,
        );
        this.sendVoiceAttachResult(result, send);
        if (requestId) {
          send(
            runtimeCommandSuccess(msg.type, requestId, {
              callId: result.state.callId,
              controllerLeaseEpoch: result.state.controllerLeaseEpoch,
              eventSeq: result.state.eventSeq,
            }),
          );
        }
        return;
      }

      const existing = voiceCalls.snapshotIfKnown(msg.callId);
      if (existing && existing.controlSessionId !== session.id) {
        throw new Error("Voice call belongs to a different session");
      }

      if (msg.type === "voice_call_attach") {
        const result = voiceCalls.attachCall(
          { callId: msg.callId, lastEventSeq: msg.lastEventSeq },
          frontend,
        );
        await this.attachVoiceMedia(
          result.state.callId,
          result.state.controllerLeaseEpoch,
          frontend,
          session.id,
        );
        this.sendVoiceAttachResult(result, send);
        if (requestId) {
          send(
            runtimeCommandSuccess(msg.type, requestId, {
              callId: result.state.callId,
              controllerLeaseEpoch: result.state.controllerLeaseEpoch,
              eventSeq: result.state.eventSeq,
            }),
          );
        }
        return;
      }

      if (msg.type === "voice_call_barge_in") {
        voiceCalls.requireController(msg, frontend);
        // Cancelling is synchronous, so every call audio frame sent after this result is new
        // speech; the phone drops call audio until it arrives.
        const cancelled =
          this.deps.voiceMedia?.bargeIn(frontend.connectionId, msg.requestId) ?? false;
        send(runtimeCommandSuccess(msg.type, requestId, { callId: msg.callId, cancelled }));
        return;
      }

      if (msg.type === "voice_call_keepalive") {
        const state = voiceCalls.keepAlive(msg, frontend);
        send({ type: "voice_call_state", ...state });
        if (requestId) {
          send(
            runtimeCommandSuccess(msg.type, requestId, {
              callId: state.callId,
              controllerLeaseEpoch: state.controllerLeaseEpoch,
              eventSeq: state.eventSeq,
            }),
          );
        }
        return;
      }

      // The phone's hang-up. A call this server already ended (its start failed) or no
      // longer keeps is over either way, so the hang-up succeeds and the phone's call
      // surface always clears.
      const ended = voiceCalls.endCall(msg, frontend);
      await this.deps.voiceMedia?.detach(frontend.connectionId);
      if (ended) send({ type: "voice_call_state", ...ended });
      if (requestId) {
        send(
          runtimeCommandSuccess(msg.type, requestId, {
            callId: msg.callId,
            controllerLeaseEpoch: msg.controllerLeaseEpoch,
            ...(ended ? { eventSeq: ended.eventSeq } : {}),
          }),
        );
      }
    } catch (error) {
      const message = safeErrorMessage(error);
      if (requestId) {
        send(runtimeCommandFailure(msg.type, requestId, message));
        return;
      }
      throw error;
    }
  }

  private async attachVoiceMedia(
    callId: string,
    controllerLeaseEpoch: number,
    frontend: VoiceCallFrontendConnection,
    controlSessionId?: string,
  ): Promise<void> {
    const voiceMedia = this.deps.voiceMedia;
    const voiceCalls = this.deps.voiceCalls;
    if (!voiceMedia || !voiceCalls) return;
    try {
      await voiceMedia.attach({ callId, controllerLeaseEpoch, frontend });
    } catch (error) {
      const message = safeErrorMessage(error);
      log.error("ws.voice_media.attach_failed", {
        callId,
        sessionId: controlSessionId,
        error: message,
      });
      voiceCalls.endCall({ callId, controllerLeaseEpoch }, frontend);
      throw error;
    }
  }

  private sendVoiceAttachResult(
    result: ReturnType<VoiceCallController["attachCall"]>,
    send: (msg: ServerMessage) => void,
  ): void {
    for (const event of result.replay) send(event);
    send({ type: "voice_call_state", ...result.state });
  }

  /**
   * Deliver the runtime's broadcast command_result for `requestId` through `send`.
   * Both runtimes broadcast it before forwardClientCommand resolves (the Pi TUI mirror
   * awaits its bridge reply). No delivery means the runtime returned without a result
   * yet (a compact queued behind the current turn); the caller reports that instead of
   * an empty success.
   */
  private captureRuntimeResult(
    sessionId: string,
    requestId: string,
    send: (msg: ServerMessage) => void,
  ): { delivered(): boolean; stop(): void } {
    let delivered = false;
    const stop = this.deps.sessions.subscribe(sessionId, (event) => {
      if (delivered || event.type !== "command_result" || event.requestId !== requestId) return;
      delivered = true;
      send(event);
    });
    return { delivered: () => delivered, stop };
  }

  /**
   * A session whose runtime cannot start (for example, its pinned model lost provider
   * auth) has no live Pi to switch. Retarget the stored model so the next open starts
   * on it. Saving a default (persist) still needs the live runtime. Returns false when
   * a runtime owns the switch; the caller forwards instead.
   */
  private async setInactiveSessionModel(
    session: Session,
    msg: Extract<ClientMessage, { type: "set_model" }>,
    send: (msg: ServerMessage) => void,
  ): Promise<boolean> {
    if (msg.persist === true || this.deps.sessions.isSessionConnected(session.id)) return false;

    const requested = composeModelId(msg.provider, msg.modelId);
    const candidates = modelCandidatesFromModelInfo(this.deps.getModelCatalog());
    const resolved = resolveModelSwitch(requested, candidates, msg.sharing !== undefined);
    if (!resolved) {
      send(
        runtimeCommandFailure(
          "set_model",
          msg.requestId,
          modelUnavailableMessage(requested, candidates),
        ),
      );
      return true;
    }

    if (msg.sharing)
      requireSharing(
        msg.sharing,
        await this.deps.switchRecipient(resolved.provider, resolved.modelId),
      );
    const updated = await this.deps.sessions.setInactiveSessionModel(
      session.id,
      resolved.canonicalId,
    );
    if (!updated) return false;
    log.info("ws.set_model.inactive_session", {
      sessionId: session.id,
      model: resolved.canonicalId,
    });
    this.deps.emitSessionSummary?.(updated);
    send(
      runtimeCommandSuccess("set_model", msg.requestId, {
        provider: resolved.provider,
        id: resolved.modelId,
        name: resolved.name,
      }),
    );
    return true;
  }

  /**
   * Shared handler for prompt/steer/follow_up turn commands.
   *
   * Logs, maps images, calls the session method, and sends command_result.
   */
  private async handleTurnCommand(
    session: Session,
    command: string,
    msg: TurnCommandMessage,
    send: (msg: ServerMessage) => void,
    handler: (
      sessionId: string,
      message: string,
      opts: {
        attachments?: ChatAttachmentRef[];
        context?: PromptContextItem[];
        clientTurnId?: string;
        requestId?: string;
        sharing?: AiSharing;
      },
    ) => Promise<void | HeldTurnInput>,
    meta: WsCommandMeta,
  ): Promise<void> {
    const startedAt = Date.now();
    const requestId = msg.requestId;
    const chars = msg.message.length;
    const rawImageCount = legacyImageCount(msg);
    const attachments = msg.attachments ? [...msg.attachments] : undefined;
    const attachmentCount = attachments?.length ?? 0;
    // Parsing checked it; reading again keeps only the known fields, in a fixed order.
    const context = readPromptContext(msg.context);

    if (rawImageCount > 0) {
      const message =
        "Raw base64 image transport is not supported; upload images as chat attachments first";
      log.warn("ws.turn_command.legacy_images_rejected", {
        connId: meta.connId,
        sessionId: session.id,
        runtime: runtimeLogTag(session),
        command,
        requestId,
        clientTurnId: msg.clientTurnId,
        imageCount: rawImageCount,
      });

      if (requestId) {
        send(runtimeCommandFailure(command, requestId, message));
        return;
      }

      throw new Error(message);
    }

    log.info("ws.turn_command.received", {
      connId: meta.connId,
      sessionId: session.id,
      runtime: runtimeLogTag(session),
      command,
      requestId,
      clientTurnId: msg.clientTurnId,
      chars,
      attachmentCount,
      contextCount: context?.length ?? 0,
    });

    try {
      const held = await handler(session.id, msg.message, {
        attachments,
        ...(context ? { context } : {}),
        clientTurnId: msg.clientTurnId,
        requestId,
        ...(msg.sharing ? { sharing: msg.sharing } : {}),
      });

      if (requestId) {
        send(runtimeCommandSuccess(command, requestId, held ?? undefined));
      }

      log.info("ws.turn_command.completed", {
        connId: meta.connId,
        sessionId: session.id,
        runtime: runtimeLogTag(session),
        command,
        requestId,
        clientTurnId: msg.clientTurnId,
        durationMs: Date.now() - startedAt,
      });
    } catch (err: unknown) {
      const message = safeErrorMessage(err);
      // The text stays for the CLI and logs.
      const { code, sharingRequired } = refusal(err);

      log.warn("ws.turn_command.failed", {
        connId: meta.connId,
        sessionId: session.id,
        runtime: runtimeLogTag(session),
        command,
        requestId,
        clientTurnId: msg.clientTurnId,
        durationMs: Date.now() - startedAt,
        error: message,
        ...(code ? { code } : {}),
      });

      if (requestId) {
        send(runtimeCommandFailure(command, requestId, message, code, sharingRequired));
        return;
      }
      throw err;
    }
  }

  private async handleGetQueueCommand(
    session: Session,
    msg: Extract<ClientMessage, { type: "get_queue" }>,
    send: (msg: ServerMessage) => void,
    meta: WsCommandMeta,
  ): Promise<void> {
    const startedAt = Date.now();
    const requestId = msg.requestId;

    // Heartbeat pair: received/completed are debug. Failures stay warn.
    log.debug("ws.queue_command.received", {
      connId: meta.connId,
      sessionId: session.id,
      runtime: runtimeLogTag(session),
      command: "get_queue",
      requestId,
    });

    try {
      const queue = await this.deps.sessions.getMessageQueue(session.id);
      send({ type: "queue_state", queue });
      if (requestId) {
        send(runtimeCommandSuccess("get_queue", requestId, queue));
      }
      log.debug("ws.queue_command.completed", {
        connId: meta.connId,
        sessionId: session.id,
        runtime: runtimeLogTag(session),
        command: "get_queue",
        requestId,
        durationMs: Date.now() - startedAt,
        queueVersion: queue.version,
        steeringCount: queue.steering.length,
        followUpCount: queue.followUp.length,
      });
    } catch (err: unknown) {
      const message = safeErrorMessage(err);
      log.warn("ws.queue_command.failed", {
        connId: meta.connId,
        sessionId: session.id,
        runtime: runtimeLogTag(session),
        command: "get_queue",
        requestId,
        durationMs: Date.now() - startedAt,
        error: message,
      });
      if (requestId) {
        send(runtimeCommandFailure("get_queue", requestId, message));
        return;
      }
      throw err;
    }
  }

  private async handleQueueWithdrawalCommand(
    session: Session,
    msg: Extract<ClientMessage, { type: "remove_queued_message" | "take_queue" }>,
    send: (msg: ServerMessage) => void,
  ): Promise<void> {
    try {
      const result =
        msg.type === "take_queue"
          ? await this.deps.sessions.takeMessageQueue(session.id)
          : await this.deps.sessions.removeQueuedMessage(session.id, msg.itemId);
      if (msg.requestId) send(runtimeCommandSuccess(msg.type, msg.requestId, result));
      // Take returns withdrawn items, never an authoritative queue snapshot.
      const queue = await this.deps.sessions.getMessageQueue(session.id);
      send({ type: "queue_state", queue });
    } catch (error) {
      log.warn("ws.queue_withdrawal.failed", {
        sessionId: session.id,
        command: msg.type,
        error: safeErrorMessage(error),
      });
      if (msg.requestId)
        send(runtimeCommandFailure(msg.type, msg.requestId, safeErrorMessage(error)));
      else throw error;
    }
  }

  private async handleStopCommand(
    session: Session,
    msg: Extract<ClientMessage, { type: "abort" | "stop" }>,
    send: (msg: ServerMessage) => void,
    meta: WsCommandMeta,
  ): Promise<void> {
    const startedAt = Date.now();
    const requestId = msg.requestId;
    const command = msg.type;

    log.info("ws.stop.received", {
      connId: meta.connId,
      sessionId: session.id,
      runtime: runtimeLogTag(session),
      command,
      requestId,
    });

    try {
      await this.deps.sessions.sendAbort(session.id);
      if (requestId) {
        send(runtimeCommandSuccess(command, requestId));
      }

      log.info("ws.stop.completed", {
        connId: meta.connId,
        sessionId: session.id,
        runtime: runtimeLogTag(session),
        command,
        requestId,
        durationMs: Date.now() - startedAt,
      });
    } catch (err: unknown) {
      const message = safeErrorMessage(err);

      log.warn("ws.stop.failed", {
        connId: meta.connId,
        sessionId: session.id,
        runtime: runtimeLogTag(session),
        command,
        requestId,
        durationMs: Date.now() - startedAt,
        error: message,
      });

      if (requestId) {
        send(runtimeCommandFailure(command, requestId, message));
        return;
      }
      throw err;
    }
  }

  private async handleStopSessionCommand(
    session: Session,
    msg: Extract<ClientMessage, { type: "stop_session" }>,
    send: (msg: ServerMessage) => void,
    meta: WsCommandMeta,
  ): Promise<void> {
    const startedAt = Date.now();
    const requestId = msg.requestId;

    log.info("ws.stop_session.received", {
      connId: meta.connId,
      sessionId: session.id,
      runtime: runtimeLogTag(session),
      requestId,
    });

    try {
      await this.deps.ownerStop(session);
      if (requestId) {
        send(runtimeCommandSuccess("stop_session", requestId));
      }

      log.info("ws.stop_session.completed", {
        connId: meta.connId,
        sessionId: session.id,
        runtime: runtimeLogTag(session),
        requestId,
        durationMs: Date.now() - startedAt,
      });
    } catch (err: unknown) {
      const message = safeErrorMessage(err);

      log.warn("ws.stop_session.failed", {
        connId: meta.connId,
        sessionId: session.id,
        runtime: runtimeLogTag(session),
        requestId,
        durationMs: Date.now() - startedAt,
        error: message,
      });

      if (requestId) {
        send(runtimeCommandFailure("stop_session", requestId, message));
        return;
      }
      throw err;
    }
  }
}
