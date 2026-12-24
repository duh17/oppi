import type { SessionCatchUpResponse } from "./session-broadcast.js";
import type { SessionMessageSubscriber } from "./session-broadcast.js";
import { composeModelId } from "./session-state.js";
import type { ExtensionUIResponse } from "./extension-ui-state.js";
import type {
  ChatAttachmentRef,
  ClientMessage,
  MessageQueueState,
  PromptContextItem,
  ServerMessage,
  Session,
} from "./types.js";
import type { AiSharing, AiSharingRecipient } from "./shared/types/protocol.js";
import { asRecord } from "./shared/json-shape.js";

/**
 * RPC passthrough commands forwarded through AgentRuntimeTransport.
 * Prompt/queue/stop/UI messages stay on dedicated transport methods.
 */
export type RuntimeClientCommand = Extract<
  ClientMessage,
  {
    type:
      | "get_messages"
      | "get_fork_messages"
      | "get_session_tree"
      | "navigate_tree"
      | "get_session_stats"
      | "get_prompt_section"
      | "get_commands"
      | "share_session"
      | "set_model"
      | "run_card_action"
      | "set_thinking_level"
      | "reload"
      | "set_session_name"
      | "compact";
  }
>;

/**
 * What a runtime executes: a client's command, or the `get_state` refresh the server sends
 * itself after a `navigate_tree`.
 */
export type RuntimeCommand = RuntimeClientCommand | Extract<ClientMessage, { type: "get_state" }>;

export interface RuntimePromptOptions {
  attachments?: ChatAttachmentRef[];
  /** Places from panes, rendered before the message for the model only. */
  context?: PromptContextItem[];
  clientTurnId?: string;
  requestId?: string;
  streamingBehavior?: "steer" | "followUp";
  timestamp: number;
  /** What the sender's device allowed (`requireSharing`). */
  sharing?: AiSharing;
}

export interface RuntimeQueuedInputOptions {
  attachments?: ChatAttachmentRef[];
  context?: PromptContextItem[];
  clientTurnId?: string;
  requestId?: string;
  sharing?: AiSharing;
}

export type RuntimeCommandResultMessage = Extract<ServerMessage, { type: "command_result" }>;

/**
 * A turn input stored instead of run because the server is draining for a restart. It runs
 * after the restart; its `command_result` carries this as `data`.
 */
export interface HeldTurnInput {
  held: "server_restart";
}

export function runtimeCommandSuccess(
  command: string,
  requestId: string | undefined,
  data?: unknown,
): RuntimeCommandResultMessage {
  return {
    type: "command_result",
    command,
    requestId,
    success: true,
    ...(data === undefined ? {} : { data }),
  };
}

/** `code` names a refusal a client acts on instead of showing `error` (`command_result.code`). */
export function runtimeCommandFailure(
  command: string,
  requestId: string | undefined,
  error: string,
  code?: string,
  sharingRequired?: AiSharingRecipient,
): RuntimeCommandResultMessage {
  return {
    type: "command_result",
    command,
    requestId,
    success: false,
    error,
    ...(code ? { code } : {}),
    ...(sharingRequired ? { sharingRequired } : {}),
  };
}

export function unsupportedRuntimeCommandMessage(
  runtime: string,
  command: string,
  reason?: string,
): string {
  const base = `${runtime} does not support command: ${command}`;
  return reason ? `${base} (${reason})` : base;
}

export function unsupportedRuntimeCommandError(
  runtime: string,
  command: string,
  reason?: string,
): Error {
  return new Error(unsupportedRuntimeCommandMessage(runtime, command, reason));
}

export class RuntimeDisconnectedError extends Error {
  constructor(
    readonly runtime: string,
    message = `${runtime} is not connected`,
  ) {
    super(message);
    this.name = "RuntimeDisconnectedError";
  }
}

export interface ForwardedCommandResultApplication {
  changed: boolean;
  shouldBroadcastState: boolean;
}

const STATE_BROADCAST_COMMANDS = new Set([
  "set_model",
  "run_card_action",
  "set_thinking_level",
  "set_session_name",
]);

export function applyForwardedCommandResultToSession(options: {
  session: Session;
  commandType: string;
  request: RuntimeClientCommand;
  data: unknown;
  contextWindowResolver?: ((modelId: string) => number | undefined) | null;
}): ForwardedCommandResultApplication {
  const { session, commandType, request, data, contextWindowResolver } = options;
  const response = asRecord(data) ?? {};
  let changed = false;

  const setSessionField = <K extends keyof Session>(key: K, value: Session[K]): void => {
    if (session[key] === value) return;
    session[key] = value;
    changed = true;
  };

  if (commandType === "set_session_name") {
    const requestedName =
      request.type === "set_session_name" ? asNonEmptyString(request.name) : undefined;
    const responseName = asNonEmptyString(response.name);
    const nextName = responseName ?? requestedName;
    if (nextName) setSessionField("name", nextName);
  }

  if (commandType === "set_thinking_level") {
    const responseLevel = asNonEmptyString(response.level);
    const requestedLevel =
      request.type === "set_thinking_level" ? asNonEmptyString(request.level) : undefined;
    const nextLevel = responseLevel ?? requestedLevel;
    if (nextLevel) setSessionField("thinkingLevel", nextLevel);
  }

  // A card's Switch model switches the model as `set_model` does.
  if (commandType === "set_model" || commandType === "run_card_action") {
    const provider = asNonEmptyString(response.provider);
    const modelId = asNonEmptyString(response.id) ?? asNonEmptyString(response.modelId);
    if (provider && modelId) {
      const fullId = composeModelId(provider, modelId);
      setSessionField("model", fullId);
      const contextWindow = contextWindowResolver?.(fullId);
      if (typeof contextWindow === "number") {
        setSessionField("contextWindow", contextWindow);
      }
    }

    const thinkingLevel = asNonEmptyString(response.thinkingLevel);
    if (thinkingLevel) setSessionField("thinkingLevel", thinkingLevel);
  }

  return {
    changed,
    shouldBroadcastState: STATE_BROADCAST_COMMANDS.has(commandType),
  };
}

function asNonEmptyString(value: unknown): string | undefined {
  return typeof value === "string" && value.trim().length > 0 ? value.trim() : undefined;
}

/**
 * Canonical command surface for a session runtime.
 *
 * Managed SDK sessions and terminal mirror sessions must both satisfy this
 * contract. The caller should not need to know which process owns the real
 * AgentSession object.
 */
export interface AgentRuntimeCommandTransport {
  sendPrompt(
    sessionId: string,
    message: string,
    opts: RuntimePromptOptions,
  ): Promise<void | HeldTurnInput>;
  sendSteer(sessionId: string, message: string, opts: RuntimeQueuedInputOptions): Promise<void>;
  sendFollowUp(
    sessionId: string,
    message: string,
    opts: RuntimeQueuedInputOptions,
  ): Promise<void | HeldTurnInput>;
  getMessageQueue(sessionId: string): MessageQueueState | Promise<MessageQueueState>;
  removeQueuedMessage(sessionId: string, itemId: string): Promise<MessageQueueState>;
  takeMessageQueue(sessionId: string): Promise<MessageQueueState>;
  sendAbort(sessionId: string): Promise<void>;
  stopSession(sessionId: string): Promise<void>;
  /** True when this runtime currently owns a live process/bridge for the session. */
  isSessionConnected(sessionId: string): boolean;
  getActiveSession(sessionId: string): Session | undefined;
  respondToUIRequest(sessionId: string, response: ExtensionUIResponse): boolean | Promise<boolean>;
  /**
   * Who gets what is sent to `model`, or without one to the session's own model now, as its
   * runtime would send it. Undefined for a session that is not live or has no model yet.
   */
  modelRecipient(sessionId: string, model?: string): Promise<AiSharingRecipient | undefined>;
  forwardClientCommand(
    sessionId: string,
    message: RuntimeClientCommand,
    requestId: string | undefined,
  ): Promise<void>;
  getToolFullOutputPath(sessionId: string, toolCallId: string): string | null;
  /** Current uncut transport snapshot, including the tool_end → trace handoff. */
  getToolPartialOutput(sessionId: string, toolCallId: string): string | null;
  getEventRing(sessionId: string): { length: number; capacity: number } | null;
}

/** Live event stream surface for a runtime-owned session. */
export interface AgentRuntimeEventTransport {
  subscribe(sessionId: string, callback: SessionMessageSubscriber): () => void;
  getCurrentSeq(sessionId: string): number;
  getCatchUp(sessionId: string, sinceSeq: number): SessionCatchUpResponse | null;
  /** Replayable extension UI messages: persistent notifications plus pending dialogs and asks. */
  getPendingUIRequestMessages(sessionId: string): ServerMessage[];
}

/** Full runtime adapter contract. */
export interface AgentRuntimeTransport
  extends AgentRuntimeCommandTransport, AgentRuntimeEventTransport {}
