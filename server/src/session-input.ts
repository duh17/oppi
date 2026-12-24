import { turnRunning } from "./session-lifecycle-state.js";
import { appendSessionMessage } from "./session-protocol.js";
import type { SessionTurnCoordinator, TurnSessionState } from "./session-turns.js";
import type { ChatAttachmentRef, PromptContextItem, ServerConfig, Session } from "./types.js";
import { createLogger } from "./logger.js";
import { materializeChatAttachments } from "./chat-attachments.js";
import { withPromptContext } from "./shared/prompt-context.js";
import {
  resolveUploadStoreConfig,
  type UploadStoreConfigResolved,
} from "./uploads/local-upload-store.js";
import type { SessionRuntimeTransactionPermit } from "./session-runtime-transaction.js";
import {
  attachmentWorkspaceErrorMessage,
  promptBusyErrorMessage,
  runtimeLogTag,
  shouldRecordPromptLocally,
  streamingInputBusyErrorMessage,
  type StreamingInputKind,
} from "./session-runtime-capabilities.js";

import type { AgentBackend } from "./agent-backend.js";
import { requireSharing } from "./shared/ai-sharing.js";
import type { AiSharing, AiSharingRecipient } from "./shared/types/protocol.js";
import type { AgentMessageData } from "./shared/agent-message.js";

export interface SessionInputSessionState extends TurnSessionState {
  session: Session;
  sdkBackend?: Partial<
    Pick<
      AgentBackend,
      | "isStreaming"
      | "isCompacting"
      | "isDisposed"
      | "withModelTurnAdmission"
      | "abortClearsQueuedModelTurns"
      | "nativeMessageQueue"
      | "placesPromptContext"
      | "recordPromptContext"
    >
  >;
}

const log = createLogger({ base: { component: "session_input" } });

export type SdkImageInput = { type: "image"; data: string; mimeType: string };
export type { StreamingInputKind };

export interface SessionInputDispatchResult {
  duplicate: boolean;
}

type EnqueueQueuedMessage = (
  key: string,
  kind: "steer" | "follow_up",
  message: string,
  attachments?: ChatAttachmentRef[],
  idHint?: string,
  sdkMessage?: string,
  sdkImages?: SdkImageInput[],
  context?: PromptContextItem[],
) => void;

/**
 * A message and its context items as the runtime takes them: the items for a backend that
 * places them itself (Durable), else the rendered block in the message text (classic Pi,
 * the pi-tui mirror), so the model sees the same block either way. A runtime that keeps the
 * block in the text but can record the items does, so the transcript hides the block.
 */
function withContext(
  active: SessionInputSessionState,
  message: string,
  context: PromptContextItem[] | undefined,
): { message: string; context?: PromptContextItem[] } {
  if (!context?.length) return { message };
  if (active.sdkBackend?.placesPromptContext) return { message, context };
  const placed = withPromptContext(message, context);
  active.sdkBackend?.recordPromptContext?.(placed, context);
  return { message: placed.text };
}

function requireAcceptedTurn(turn: { clientTurnId?: string; duplicate: boolean } | undefined): {
  clientTurnId?: string;
  duplicate: boolean;
} {
  if (!turn) throw new Error("Runtime command completed without accepting prompt preflight");
  return turn;
}

export interface SessionInputCoordinatorDeps {
  /** Who gets what is sent to the session's model now. */
  modelRecipient: (key: string) => Promise<AiSharingRecipient | undefined>;
  config: ServerConfig;
  getActiveSession: (key: string) => SessionInputSessionState | undefined;
  turnCoordinator: Pick<
    SessionTurnCoordinator,
    "beginTurnIntent" | "isDuplicateTurnIntent" | "markTurnDispatched"
  >;
  sendCommand: (
    key: string,
    command: Record<string, unknown>,
    permit?: SessionRuntimeTransactionPermit,
    onPreflightAccepted?: () => void,
  ) => void | Promise<unknown>;
  uploadStoreConfig?: UploadStoreConfigResolved;
  onCommandResult?: (
    key: string,
    command: Record<string, unknown>,
    data: unknown,
  ) => void | Promise<void>;
  enqueueQueuedMessage?: EnqueueQueuedMessage;
  resolveWorkspaceRoot?: (session: Session) => string | null | Promise<string | null>;
  assertModelTurnAdmissionAllowed?: (key: string) => void;
}

export class SessionInputCoordinator {
  private readonly uploadStoreConfig: UploadStoreConfigResolved;
  private readonly inputAdmissionTails = new WeakMap<SessionInputSessionState, Promise<void>>();

  constructor(private readonly deps: SessionInputCoordinatorDeps) {
    this.uploadStoreConfig = deps.uploadStoreConfig ?? resolveUploadStoreConfig(deps.config);
  }

  private async prepareMessageWithAttachments(
    active: SessionInputSessionState,
    message: string,
    opts?: {
      attachments?: ChatAttachmentRef[];
      clientTurnId?: string;
      requestId?: string;
    },
  ): Promise<{
    message: string;
    images: SdkImageInput[];
  }> {
    if (!opts?.attachments?.length) {
      return { message, images: [] };
    }

    const workspaceRoot = await this.deps.resolveWorkspaceRoot?.(active.session);
    if (!workspaceRoot) {
      throw new Error(attachmentWorkspaceErrorMessage(active.session));
    }

    const materialized = await materializeChatAttachments({
      workspaceRoot,
      workspaceId: active.session.workspaceId,
      sessionId: active.session.id,
      turnId: opts.clientTurnId ?? opts.requestId,
      message,
      attachments: opts.attachments,
      maxTurnBytes: this.uploadStoreConfig.maxTurnBytes,
      uploadStore: this.uploadStoreConfig,
    });

    return {
      message: materialized.message,
      images: materialized.imageInputs,
    };
  }

  async sendPrompt(
    key: string,
    message: string,
    opts?: {
      attachments?: ChatAttachmentRef[];
      context?: PromptContextItem[];
      /** Another session sent this message (`AgentBackend.prompt`). */
      agentMessage?: AgentMessageData;
      streamingBehavior?: "steer" | "followUp";
      clientTurnId?: string;
      requestId?: string;
      timestamp?: number;
      sharing?: AiSharing;
      /** Held for a restart: checked when it was sent. */
      sharingChecked?: boolean;
    },
  ): Promise<SessionInputDispatchResult> {
    const active = this.deps.getActiveSession(key);
    if (!active) throw new Error(`Session not active: ${key}`);
    return this.withSerializedModelTurnAdmission(key, active, "prompt", (permit) =>
      this.sendPromptAdmitted(key, active, message, opts, permit),
    );
  }

  private async sendPromptAdmitted(
    key: string,
    active: SessionInputSessionState,
    message: string,
    opts:
      | {
          attachments?: ChatAttachmentRef[];
          context?: PromptContextItem[];
          agentMessage?: AgentMessageData;
          streamingBehavior?: "steer" | "followUp";
          clientTurnId?: string;
          requestId?: string;
          timestamp?: number;
          sharing?: AiSharing;
          sharingChecked?: boolean;
        }
      | undefined,
    permit: SessionRuntimeTransactionPermit | undefined,
  ): Promise<SessionInputDispatchResult> {
    if (this.deps.getActiveSession(key) !== active) {
      throw new Error(`Session not active: ${key}`);
    }

    const turnPayload = {
      message,
      attachments: opts?.attachments ?? [],
      context: opts?.context ?? [],
      streamingBehavior: opts?.streamingBehavior,
    };

    const runtimeBusy = turnRunning(active);

    if (
      runtimeBusy &&
      !opts?.streamingBehavior &&
      !this.deps.turnCoordinator.isDuplicateTurnIntent(
        active,
        "prompt",
        opts?.clientTurnId,
        turnPayload,
      )
    ) {
      throw new Error(promptBusyErrorMessage(active.session));
    }

    if (
      this.deps.turnCoordinator.isDuplicateTurnIntent(
        active,
        "prompt",
        opts?.clientTurnId,
        turnPayload,
      )
    ) {
      this.deps.turnCoordinator.beginTurnIntent(
        key,
        active,
        "prompt",
        turnPayload,
        opts?.clientTurnId,
        opts?.requestId,
      );
      return { duplicate: true };
    }

    // Before the message or its files are stored, and with the model held by the admission.
    if (opts?.sharing && !opts.sharingChecked)
      requireSharing(opts.sharing, await this.deps.modelRecipient(key));

    const prepared = await this.prepareMessageWithAttachments(active, message, {
      attachments: opts?.attachments,
      clientTurnId: opts?.clientTurnId,
      requestId: opts?.requestId,
    });
    const dispatchImages = prepared.images;
    const { message: dispatchMessage, context: dispatchContext } = withContext(
      active,
      prepared.message,
      opts?.context,
    );
    // A busy prompt with a streaming behavior is queued like a bare steer or
    // follow_up, and like them it is recorded when it starts, not here. The
    // turn may have ended during the await above, so read busy again: a prompt
    // that runs now is a plain prompt and is recorded at admission.
    const queueKind =
      opts?.streamingBehavior && turnRunning(active)
        ? opts.streamingBehavior === "steer"
          ? "steer"
          : "follow_up"
        : undefined;
    let acceptedTurn: { clientTurnId?: string; duplicate: boolean } | undefined;
    let turnDispatched = false;
    const acceptPreflight = (): void => {
      if (acceptedTurn) return;
      this.assertPreflightOwnerActive(key, active);
      acceptedTurn = this.deps.turnCoordinator.beginTurnIntent(
        key,
        active,
        "prompt",
        turnPayload,
        opts?.clientTurnId,
        opts?.requestId,
      );
      if (acceptedTurn.duplicate) {
        throw new Error("Prompt turn became duplicate during serialized preflight admission");
      }

      if (!queueKind && shouldRecordPromptLocally(active.session)) {
        // The session's first and last message show what was sent, not a model-only block.
        appendSessionMessage(active.session, {
          role: "user",
          content: prepared.message,
          timestamp: opts?.timestamp ?? Date.now(),
        });
      }
    };
    const dispatchAcceptedTurn = (): { clientTurnId?: string; duplicate: boolean } => {
      const turn = requireAcceptedTurn(acceptedTurn);
      if (!turnDispatched) {
        turnDispatched = true;
        this.deps.turnCoordinator.markTurnDispatched(key, active, "prompt", turn, opts?.requestId);
      }
      return turn;
    };

    const cmd: Record<string, unknown> = {
      type: "prompt",
      message: dispatchMessage,
      ...(dispatchContext ? { context: dispatchContext } : {}),
      ...(opts?.agentMessage ? { agentMessage: opts.agentMessage } : {}),
      ...(opts?.attachments?.length || active.sdkBackend?.nativeMessageQueue
        ? {
            queueDisplay: {
              message,
              ...(opts?.attachments?.length ? { attachments: opts.attachments } : {}),
            },
          }
        : {}),
      ...(opts?.requestId ? { requestId: opts.requestId } : {}),
      ...(opts?.clientTurnId ? { clientTurnId: opts.clientTurnId } : {}),
      ...(opts?.sharing && active.sdkBackend ? { sharing: opts.sharing } : {}),
    };

    // SDK image format: {type:"image", data:"base64...", mimeType:"image/png"}
    if (dispatchImages.length) {
      cmd.images = dispatchImages;
    }

    // If the agent is still busy, add the streaming behavior.
    if (queueKind && opts?.streamingBehavior) {
      cmd.streamingBehavior = opts.streamingBehavior;
    }

    log.info("session_input.prompt_sent", {
      sessionId: active.session.id,
      runtime: runtimeLogTag(active.session),
      status: active.session.status,
      requestId: opts?.requestId,
      clientTurnId: opts?.clientTurnId,
      chars: dispatchMessage.length,
      imageCount: dispatchImages.length,
      attachmentCount: opts?.attachments?.length ?? 0,
      contextCount: opts?.context?.length ?? 0,
      streamingBehavior: cmd.streamingBehavior as string | undefined,
      recordPromptLocally: !queueKind && shouldRecordPromptLocally(active.session),
    });

    const data = await this.dispatchModelTurn(key, active, cmd, permit, () => {
      acceptPreflight();
      // Pi can synchronously emit agent_start immediately after preflight.
      dispatchAcceptedTurn();
    });
    if (data && typeof data === "object" && "duplicate" in data && data.duplicate === true)
      return { duplicate: true };
    acceptPreflight();
    if (this.deps.onCommandResult) {
      await this.deps.onCommandResult(key, cmd, data);
    }
    const dispatchedTurn = dispatchAcceptedTurn();

    if (queueKind && !active.sdkBackend?.abortClearsQueuedModelTurns) {
      this.deps.enqueueQueuedMessage?.(
        key,
        queueKind,
        message,
        opts?.attachments,
        dispatchedTurn.clientTurnId,
        dispatchMessage,
        dispatchImages,
        opts?.context,
      );
    }

    return { duplicate: false };
  }

  async sendSteer(
    key: string,
    message: string,
    opts?: {
      attachments?: ChatAttachmentRef[];
      context?: PromptContextItem[];
      clientTurnId?: string;
      requestId?: string;
      sharing?: AiSharing;
    },
  ): Promise<void> {
    await this.sendStreamingInput(key, "steer", message, opts);
  }

  async sendFollowUp(
    key: string,
    message: string,
    opts?: {
      attachments?: ChatAttachmentRef[];
      context?: PromptContextItem[];
      clientTurnId?: string;
      requestId?: string;
      sharing?: AiSharing;
    },
  ): Promise<void> {
    await this.sendStreamingInput(key, "follow_up", message, opts);
  }

  private async sendStreamingInput(
    key: string,
    kind: StreamingInputKind,
    message: string,
    opts?: {
      attachments?: ChatAttachmentRef[];
      context?: PromptContextItem[];
      clientTurnId?: string;
      requestId?: string;
      sharing?: AiSharing;
    },
  ): Promise<SessionInputDispatchResult> {
    const active = this.deps.getActiveSession(key);
    if (!active) throw new Error(`Session not active: ${key}`);
    return this.withSerializedModelTurnAdmission(key, active, kind, (permit) =>
      this.sendStreamingInputAdmitted(key, active, kind, message, opts, permit),
    );
  }

  private async sendStreamingInputAdmitted(
    key: string,
    active: SessionInputSessionState,
    kind: StreamingInputKind,
    message: string,
    opts:
      | {
          attachments?: ChatAttachmentRef[];
          context?: PromptContextItem[];
          clientTurnId?: string;
          requestId?: string;
          sharing?: AiSharing;
        }
      | undefined,
    permit: SessionRuntimeTransactionPermit | undefined,
  ): Promise<SessionInputDispatchResult> {
    if (this.deps.getActiveSession(key) !== active) {
      throw new Error(`Session not active: ${key}`);
    }

    if (!turnRunning(active)) {
      throw new Error(streamingInputBusyErrorMessage(active.session, kind));
    }

    const turnPayload = {
      message,
      attachments: opts?.attachments ?? [],
      context: opts?.context ?? [],
    };
    if (
      this.deps.turnCoordinator.isDuplicateTurnIntent(active, kind, opts?.clientTurnId, turnPayload)
    ) {
      this.deps.turnCoordinator.beginTurnIntent(
        key,
        active,
        kind,
        turnPayload,
        opts?.clientTurnId,
        opts?.requestId,
      );
      return { duplicate: true };
    }

    // Before the message or its files are stored, and with the model held by the admission.
    if (opts?.sharing) requireSharing(opts.sharing, await this.deps.modelRecipient(key));

    const prepared = await this.prepareMessageWithAttachments(active, message, {
      attachments: opts?.attachments,
      clientTurnId: opts?.clientTurnId,
      requestId: opts?.requestId,
    });
    const dispatchImages = prepared.images;
    const { message: dispatchMessage, context: dispatchContext } = withContext(
      active,
      prepared.message,
      opts?.context,
    );
    let acceptedTurn: { clientTurnId?: string; duplicate: boolean } | undefined;
    let turnDispatched = false;
    const acceptPreflight = (): void => {
      if (acceptedTurn) return;
      this.assertPreflightOwnerActive(key, active);
      acceptedTurn = this.deps.turnCoordinator.beginTurnIntent(
        key,
        active,
        kind,
        turnPayload,
        opts?.clientTurnId,
        opts?.requestId,
      );
      if (acceptedTurn.duplicate) {
        throw new Error("Streaming turn became duplicate during serialized preflight admission");
      }
    };
    const dispatchAcceptedTurn = (): { clientTurnId?: string; duplicate: boolean } => {
      const turn = requireAcceptedTurn(acceptedTurn);
      if (!turnDispatched) {
        turnDispatched = true;
        this.deps.turnCoordinator.markTurnDispatched(key, active, kind, turn, opts?.requestId);
      }
      return turn;
    };

    const cmd: Record<string, unknown> = {
      type: kind,
      message: dispatchMessage,
      ...(dispatchContext ? { context: dispatchContext } : {}),
      ...(opts?.attachments?.length || active.sdkBackend?.nativeMessageQueue
        ? {
            queueDisplay: {
              message,
              ...(opts?.attachments?.length ? { attachments: opts.attachments } : {}),
            },
          }
        : {}),
      ...(opts?.requestId ? { requestId: opts.requestId } : {}),
      ...(opts?.clientTurnId ? { clientTurnId: opts.clientTurnId } : {}),
      ...(opts?.sharing && active.sdkBackend ? { sharing: opts.sharing } : {}),
    };
    if (dispatchImages.length) {
      cmd.images = dispatchImages;
    }

    log.info("session_input.streaming_sent", {
      sessionId: active.session.id,
      runtime: runtimeLogTag(active.session),
      status: active.session.status,
      command: kind,
      requestId: opts?.requestId,
      clientTurnId: opts?.clientTurnId,
      chars: dispatchMessage.length,
      imageCount: dispatchImages.length,
      attachmentCount: opts?.attachments?.length ?? 0,
      contextCount: opts?.context?.length ?? 0,
    });

    const data = await this.dispatchModelTurn(key, active, cmd, permit, () => {
      acceptPreflight();
      dispatchAcceptedTurn();
    });
    if (data && typeof data === "object" && "duplicate" in data && data.duplicate === true)
      return { duplicate: true };
    acceptPreflight();
    if (this.deps.onCommandResult) {
      await this.deps.onCommandResult(key, cmd, data);
    }
    const dispatchedTurn = dispatchAcceptedTurn();
    if (!active.sdkBackend?.abortClearsQueuedModelTurns)
      this.deps.enqueueQueuedMessage?.(
        key,
        kind,
        message,
        opts?.attachments,
        dispatchedTurn.clientTurnId,
        dispatchMessage,
        dispatchImages,
        opts?.context,
      );

    return { duplicate: false };
  }

  private async dispatchModelTurn(
    key: string,
    active: SessionInputSessionState,
    command: Record<string, unknown>,
    permit: SessionRuntimeTransactionPermit | undefined,
    onPreflightAccepted: () => void,
  ): Promise<unknown> {
    const result = this.deps.sendCommand(key, command, permit, onPreflightAccepted);
    return result;
  }

  private assertPreflightOwnerActive(key: string, active: SessionInputSessionState): void {
    if (active.sdkBackend?.isDisposed) throw new Error("Session backend is disposed");
    if (this.deps.getActiveSession(key) !== active) throw new Error(`Session not active: ${key}`);
  }

  private async withSerializedModelTurnAdmission<T>(
    key: string,
    active: SessionInputSessionState,
    commandType: string,
    operation: (permit: SessionRuntimeTransactionPermit | undefined) => Promise<T>,
  ): Promise<T> {
    const previous = this.inputAdmissionTails.get(active) ?? Promise.resolve();
    let release!: () => void;
    const current = new Promise<void>((resolve) => {
      release = resolve;
    });
    const tail = previous.then(() => current);
    this.inputAdmissionTails.set(active, tail);

    await previous;
    try {
      this.deps.assertModelTurnAdmissionAllowed?.(key);
      if (active.sdkBackend?.withModelTurnAdmission) {
        return await active.sdkBackend.withModelTurnAdmission(commandType, (permit) => {
          this.deps.assertModelTurnAdmissionAllowed?.(key);
          return operation(permit);
        });
      }
      return await operation(undefined);
    } finally {
      release();
      if (this.inputAdmissionTails.get(active) === tail) {
        this.inputAdmissionTails.delete(active);
      }
    }
  }
}
