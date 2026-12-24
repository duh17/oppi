import type { ShareSessionAction, ShareSessionRedactionPolicyInput } from "./session-share.js";
import { isThinkingLevel, type ThinkingLevel } from "./shared/thinking-levels.js";
import { readOptionalRequestId } from "./shared/conversation-stream-parse.js";
import type { ClientMessage } from "./types.js";
import { readAiSharing } from "./shared/ai-sharing.js";
import { asRecord } from "./shared/json-shape.js";
import { readPromptContext } from "./shared/prompt-context.js";

export function readOptionalString(value: unknown): string | undefined {
  if (typeof value !== "string") {
    return undefined;
  }
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

export function readRequiredString(value: unknown, fieldName: string): string {
  const parsed = readOptionalString(value);
  if (!parsed) {
    throw new Error(`Invalid payload: expected ${fieldName}`);
  }
  return parsed;
}

export function readOptionalBoolean(value: unknown): boolean | undefined {
  return typeof value === "boolean" ? value : undefined;
}

export function readThinkingLevel(value: unknown): ThinkingLevel {
  const level = readRequiredString(value, "level");
  if (!isThinkingLevel(level)) {
    throw new Error("Invalid payload: expected level");
  }
  return level;
}

export function readShareSessionAction(command: Record<string, unknown>): ShareSessionAction {
  return command.action === "prepare" ? "prepare" : "publish";
}

export function readShareSessionRedactionPolicy(
  command: Record<string, unknown>,
): ShareSessionRedactionPolicyInput | undefined {
  const raw = asRecord(command.redactionPolicy) ?? {};
  if (Object.keys(raw).length === 0) {
    return undefined;
  }

  return {
    secrets: readOptionalBoolean(raw.secrets),
    emails: readOptionalBoolean(raw.emails),
    phones: readOptionalBoolean(raw.phones),
    userPaths: readOptionalBoolean(raw.userPaths),
    ipAddresses: readOptionalBoolean(raw.ipAddresses),
    jwtAndBearer: readOptionalBoolean(raw.jwtAndBearer),
    namesHeuristic: readOptionalBoolean(raw.namesHeuristic),
    skills: readOptionalBoolean(raw.skills),
  };
}

export type ClientCommandParseErrorCode =
  "not_object" | "missing_type" | "unknown_type" | "invalid_field";

export type ClientCommandParseResult =
  | { ok: true; message: ClientMessage }
  | {
      ok: false;
      code: ClientCommandParseErrorCode;
      error: string;
      requestId?: string;
      command?: string;
    };

function validateRequiredMessage(command: Record<string, unknown>): void {
  // Empty prompt text is still a valid turn; only the field presence/type is required.
  if (typeof command.message !== "string") {
    throw new Error("Invalid payload: expected message");
  }
}

function readRequiredNumber(value: unknown, fieldName: string): number {
  if (typeof value !== "number" || !Number.isFinite(value)) {
    throw new Error(`Invalid payload: expected ${fieldName}`);
  }
  return value;
}

function validateKnownCommand(type: string, command: Record<string, unknown>): void {
  switch (type) {
    case "prompt":
    case "steer":
    case "follow_up":
      validateRequiredMessage(command);
      readPromptContext(command.context);
      return;
    case "remove_queued_message":
      readRequiredString(command.itemId, "itemId");
      return;
    case "set_model":
      readRequiredString(command.provider, "provider");
      readRequiredString(command.modelId, "modelId");
      return;
    case "run_card_action":
      if (!Number.isSafeInteger(command.entry) || (command.entry as number) < 1)
        throw new Error("Invalid payload: expected entry");
      readRequiredString(command.action, "action");
      if (command.model !== undefined) readRequiredString(command.model, "model");
      return;
    case "set_thinking_level":
      readThinkingLevel(command.level);
      return;
    case "set_session_name":
      readRequiredString(command.name, "name");
      return;
    case "navigate_tree":
      readRequiredString(command.targetId, "targetId");
      return;
    case "extension_ui_response":
      readRequiredString(command.id, "id");
      return;
    case "voice_call_start":
      readRequiredString(command.clientCallId, "clientCallId");
      return;
    case "get_prompt_section":
      readRequiredString(command.key, "key");
      return;
    case "voice_call_attach":
      readRequiredString(command.callId, "callId");
      return;
    case "voice_call_keepalive":
    case "voice_call_end":
      readRequiredString(command.callId, "callId");
      readRequiredNumber(command.controllerLeaseEpoch, "controllerLeaseEpoch");
      return;
    case "voice_call_barge_in":
      readRequiredString(command.callId, "callId");
      readRequiredNumber(command.controllerLeaseEpoch, "controllerLeaseEpoch");
      // The phone gates call audio on this request's result.
      readRequiredString(command.requestId, "requestId");
      return;
    case "abort":
    case "stop":
    case "stop_session":
    case "get_state":
    case "get_messages":
    case "get_session_stats":
    case "get_queue":
    case "take_queue":
    case "reload":
    case "compact":
    case "get_fork_messages":
    case "get_session_tree":
    case "get_commands":
    case "share_session":
    case "dictation_start":
    case "dictation_stop":
    case "dictation_cancel":
      return;
    default:
      throw new UnknownCommandTypeError(type);
  }
}

class UnknownCommandTypeError extends Error {
  readonly commandType: string;

  constructor(commandType: string) {
    super(`Unsupported command type: ${commandType}`);
    this.name = "UnknownCommandTypeError";
    this.commandType = commandType;
  }
}

export function parseClientCommand(body: unknown): ClientCommandParseResult {
  const record = asRecord(body);
  if (!record) {
    return {
      ok: false,
      code: "not_object",
      error: "Message payload must be a JSON object",
    };
  }

  const requestId = readOptionalRequestId(record.requestId);
  const type = record.type;
  if (typeof type !== "string" || type.trim().length === 0) {
    return {
      ok: false,
      code: "missing_type",
      error: "Message type is required",
      ...(requestId !== undefined ? { requestId } : {}),
    };
  }

  let sharing: ClientMessage["sharing"];
  try {
    validateKnownCommand(type, record);
    sharing = readAiSharing(record.sharing);
  } catch (error) {
    if (error instanceof UnknownCommandTypeError) {
      return {
        ok: false,
        code: "unknown_type",
        error: error.message,
        command: error.commandType,
        ...(requestId !== undefined ? { requestId } : {}),
      };
    }
    return {
      ok: false,
      code: "invalid_field",
      error: error instanceof Error ? error.message : String(error),
      command: type,
      ...(requestId !== undefined ? { requestId } : {}),
    };
  }

  return { ok: true, message: (sharing ? { ...record, sharing } : record) as ClientMessage };
}
