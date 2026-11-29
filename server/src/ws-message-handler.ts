import { randomUUID } from "node:crypto";

import {
  runtimeCommandFailure,
  runtimeCommandSuccess,
  type AgentRuntimeCommandTransport,
  type AgentRuntimeEventTransport,
  type HeldTurnInput,
} from "./agent-runtime-transport.js";
import { consumeSyntheticE2EUIRequest, recordE2EUIResponse } from "./e2e-ui-harness-state.js";
import {
  buildExtensionUIPatchMessage,
  buildExtensionUISettledMessage,
} from "./extension-ui-contract.js";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import {
  modelCandidatesFromModelInfo,
  ModelProviderRequiredError,
  modelUnavailableMessage,
  resolveModelRequest,
} from "./model-resolution.js";
import { runtimeLogTag } from "./session-runtime-capabilities.js";
import { composeModelId } from "./session-state.js";
import type { VoiceCallController, VoiceCallFrontendConnection } from "./continuous-voice-call.js";
import type { VoiceCallMediaCoordinator } from "./continuous-voice-media.js";
import type {
  ChatAttachmentRef,
  ClientMessage,
  ExtensionUISurfaceActionMessage,
  ModelInfo,
  PromptContextItem,
  ServerMessage,
  Session,
} from "./types.js";
import { asRecord } from "./json-shape.js";
import { readPromptContext } from "./prompt-context.js";

const log = createLogger({ base: { component: "ws_message_handler" } });

interface TurnCommandMessage {
  message: string;
  attachments?: ChatAttachmentRef[];
  context?: PromptContextItem[];
  clientTurnId?: string;
  requestId?: string;
}

export type WsSessionCommands = AgentRuntimeCommandTransport &
  Pick<AgentRuntimeEventTransport, "subscribe"> & {
    /** Retarget a session with no live runtime; undefined when it is live or terminal-owned. */
    setInactiveSessionModel(sessionId: string, model: string): Promise<Session | undefined>;
    supportsLiveVoice(sessionId: string): boolean;
  };

/**
 * The live Session's composable surfaces, as a socket reaches them: the tap it sends, and the
 * shape it says it draws.
 */
export interface WsSurfaceCommands {
  /**
   * Whether a tap could reach a surface now. Answered synchronously, before any handler runs, so
   * this socket does not wait on the panel's own work to take its next message.
   */
  canAct(sessionId: string): boolean;
  /**
   * Start one tap; false when the Session has no surface loop, so the tap reached nothing. The
   * work outlives this answer: the runtime sends the reply and ends the round trip itself.
   */
  act(
    sessionId: string,
    message: ExtensionUISurfaceActionMessage,
    clientId: string,
  ): Promise<boolean>;
  /**
   * What this socket says it draws, on subscribe. The frames it answers with reconcile the
   * socket: the live surfaces in that shape, and the projections it held cleared.
   */
  declare(sessionId: string, clientId: string, capabilities: readonly string[]): ServerMessage[];
}

export interface WsMessageHandlerDeps {
  sessions: WsSessionCommands;
  /** Absent for a caller that has no sockets: surfaces arrive through the durable host. */
  surfaces?: WsSurfaceCommands;
  ensureSessionContextWindow: (session: Session) => Session;
  /** Picker catalog (GET /models): enabled models whose provider has auth. */
  getModelCatalog: () => ModelInfo[];
  emitSessionSummary?: (session: Session) => void;
  /**
   * Stop session (`stop_session`, the app's Stop) withdraws the messages held for the session
   * while the server drains for a restart, as the HTTP stop does. Other stops (idle timeout,
   * auto-stop) keep them: they start the session again after the restart.
   */
  withdrawHeldInputs?: (sessionId: string) => void;
  voiceCalls?: VoiceCallController;
  voiceMedia?: VoiceCallMediaCoordinator;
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

      // ── Composable surface actions (extension-native-ui:v2:composites) ──
      // The loop lives with the session that published the surface (`SessionSurfaces`), which
      // runs the panel's handler, sends the answer, and settles the tap's request id itself. A
      // tap on a Session that is not live is answered here, on the same round trip. Reachability is
      // decided before the handler runs and the work is not awaited: an action can take as long as
      // the plugin's own work, and the socket's next message (a steer, or Stop) must not wait on it.
      case "extension_ui_action": {
        const clientId = meta.connId;
        if (clientId && this.deps.surfaces?.canAct(session.id)) {
          void this.deps.surfaces.act(session.id, msg, clientId).catch((error: unknown) => {
            log.error("ws.extension_surface_action.failed", {
              sessionId: session.id,
              surfaceId: msg.surfaceId,
              error: safeErrorMessage(error),
            });
          });
          return;
        }
        // No live loop holds it, so the card this client taps is stale: clear it and end the tap.
        log.info("ws.extension_surface_action.refused", {
          sessionId: session.id,
          surfaceId: msg.surfaceId,
          actionId: msg.actionId,
          reason: "session_not_live",
        });
        const revision = Number.isSafeInteger(msg.revision) ? msg.revision + 1 : 1;
        send(buildExtensionUIPatchMessage(session.id, msg.surfaceId, revision, { removed: true }));
        if (msg.requestId) send(buildExtensionUISettledMessage(session.id, msg.requestId));
        return;
      }

      // ── What this client draws ──
      // One declaration per socket, on subscribe: the Session answers with its live surfaces in
      // that shape, and a socket that starts drawing composites is sent the v1 projections it
      // held cleared, so neither shape ever sits beside the other. A client that asks for an
      // answer gets one; the frames are the answer's payload, not its success.
      case "client_capabilities": {
        const clientId = meta.connId;
        if (clientId && this.deps.surfaces) {
          for (const frame of this.deps.surfaces.declare(session.id, clientId, msg.capabilities)) {
            send(frame);
          }
        }
        // A caller that asked for an answer gets one even with no socket to shape: the frames are
        // the answer's payload, and their absence is still a successful declaration.
        if (msg.requestId !== undefined) {
          send({
            type: "command_result",
            command: "client_capabilities",
            requestId: msg.requestId,
            success: true,
          });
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
      case "set_thinking_level":
      case "reload":
      case "set_session_name":
      case "compact": {
        if (msg.type === "set_model" && (await this.setInactiveSessionModel(session, msg, send))) {
          return;
        }
        const commandStart = Date.now();
        // HTTP callers read results only from the response, so a requestless command gets
        // a server-side correlation id; otherwise its broadcast result could not be matched.
        const requestId =
          msg.requestId ?? (meta.captureRuntimeResult ? `http-${randomUUID()}` : undefined);
        const command = requestId === msg.requestId ? msg : { ...msg, requestId };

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
          { controlSessionId: session.id, clientCallId: msg.clientCallId },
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
    const resolved = resolveModelRequest(requested, candidates)?.candidate;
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
      // A refusal the client answers in its own words; the text stays for the CLI and logs.
      const code = err instanceof ModelProviderRequiredError ? err.code : undefined;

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
        send(runtimeCommandFailure(command, requestId, message, code));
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
      this.deps.withdrawHeldInputs?.(session.id);
      await this.deps.sessions.stopSession(session.id);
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
