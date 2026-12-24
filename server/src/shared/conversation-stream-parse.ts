import type {
  ConversationStreamAttach,
  ConversationStreamDetach,
  ConversationStreamOlder,
} from "./types.js";

export function readOptionalRequestId(value: unknown): string | undefined {
  return typeof value === "string" ? value : undefined;
}

function readOptionalEntryId(value: unknown, fieldName: string): number | undefined {
  if (value === undefined) return undefined;
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 0) {
    throw new Error(`Invalid attach payload: ${fieldName} must be a non-negative integer`);
  }
  return value;
}

/** Conversation stream `attach`; socket-only, so it is not a `ClientMessage` command. */
export function parseConversationStreamAttach(
  record: Record<string, unknown>,
):
  | { ok: true; message: ConversationStreamAttach }
  | { ok: false; error: string; requestId?: string } {
  const requestId = readOptionalRequestId(record.requestId);
  try {
    const conversationId = readOptionalEntryId(record.conversationId, "conversationId");
    const afterEntryId = readOptionalEntryId(record.afterEntryId, "afterEntryId");
    const previewBytes = readOptionalEntryId(record.previewBytes, "previewBytes");
    if (record.sessionId !== undefined && typeof record.sessionId !== "string") {
      throw new Error("Invalid attach payload: sessionId must be a string");
    }
    const mode = record.mode;
    if (mode !== undefined && mode !== "full" && mode !== "live") {
      throw new Error('Invalid attach payload: mode must be "full" or "live"');
    }
    if (mode === "live" && afterEntryId !== undefined) {
      throw new Error("Invalid attach payload: the live mode has no cursor");
    }
    return {
      ok: true,
      message: {
        type: "attach",
        ...(conversationId !== undefined ? { conversationId } : {}),
        ...(typeof record.sessionId === "string" ? { sessionId: record.sessionId } : {}),
        ...(mode !== undefined ? { mode } : {}),
        ...(afterEntryId !== undefined ? { afterEntryId } : {}),
        ...(previewBytes !== undefined ? { previewBytes } : {}),
        ...(requestId !== undefined ? { requestId } : {}),
      },
    };
  } catch (error) {
    return {
      ok: false,
      error: error instanceof Error ? error.message : String(error),
      ...(requestId !== undefined ? { requestId } : {}),
    };
  }
}

/** Conversation stream `detach`; socket-only, like `attach`. */
export function parseConversationStreamDetach(
  record: Record<string, unknown>,
):
  | { ok: true; message: ConversationStreamDetach }
  | { ok: false; error: string; requestId?: string } {
  const requestId = readOptionalRequestId(record.requestId);
  const id = record.conversationId;
  if (typeof id !== "number" || !Number.isSafeInteger(id) || id < 0)
    return {
      ok: false,
      error: "Invalid detach payload: conversationId must be a non-negative integer",
      ...(requestId !== undefined ? { requestId } : {}),
    };
  return {
    ok: true,
    message: {
      type: "detach",
      conversationId: id,
      ...(requestId !== undefined ? { requestId } : {}),
    },
  };
}

/** Conversation stream `older`; socket-only, like `attach`. */
export function parseConversationStreamOlder(
  record: Record<string, unknown>,
):
  | { ok: true; message: ConversationStreamOlder }
  | { ok: false; error: string; requestId?: string } {
  const requestId = readOptionalRequestId(record.requestId);
  const before = record.beforeEntryId;
  const limit = record.limit;
  const error =
    typeof before !== "number" || !Number.isSafeInteger(before) || before < 1
      ? "Invalid older payload: beforeEntryId must be a positive integer"
      : limit !== undefined &&
          (typeof limit !== "number" || !Number.isSafeInteger(limit) || limit < 1)
        ? "Invalid older payload: limit must be a positive integer"
        : undefined;
  if (error) return { ok: false, error, ...(requestId !== undefined ? { requestId } : {}) };
  return {
    ok: true,
    message: {
      type: "older",
      beforeEntryId: before as number,
      ...(limit !== undefined ? { limit: limit as number } : {}),
      ...(requestId !== undefined ? { requestId } : {}),
    },
  };
}
