/**
 * Nested tool calls as the protocol shows them, with no Node or server imports: the server
 * (`tool-nested-calls.ts`, `durable-conversation-view.ts`) and the on-device runtime
 * (`clients/apple/PiDeviceKit/js/session-stream.ts`, through `durable-conversation-stream.ts`
 * into `durable-conversation-view.ts`) both project through these functions, so a codemode
 * script's calls look the same on either host. Callers pass how a tool name is displayed.
 */
import type { NestedToolSlot } from "@earendil-works/pi-durable";
import type { NestedToolCallRecord, NestedToolCalls, ToolDisplay } from "./types.js";
import { utf8ByteLength } from "./utf8.js";
import { sanitizeToolResultDetails } from "./visual-schema.js";

/** One call's details as JSON, at most; larger ones are left out. */
const MAX_CALL_DETAILS_BYTES = 8 * 1024;
/** All calls' details together, at most. */
const MAX_DETAILS_BYTES = 32 * 1024;

/** How a call is displayed, from its tool name and its own result details (a failure's `errorCode`). */
export type NestedCallDisplay = (name: string, details?: unknown) => ToolDisplay | undefined;

// Mirror Pi's recorder limits. The boundary also handles imported, untrusted JSONL.
export function validatedNestedCallsWith(
  value: unknown,
  displayFor: NestedCallDisplay,
): NestedToolCalls | undefined {
  if (!value || typeof value !== "object") return undefined;
  const record = value as Record<string, unknown>;
  if (!Array.isArray(record.calls) || typeof record.complete !== "boolean") return undefined;
  let complete = record.complete && record.calls.length <= 256;
  let totalBytes = 0;
  let detailsBytes = 0;
  const calls: NestedToolCallRecord[] = [];
  for (const raw of record.calls.slice(0, 256)) {
    if (!raw || typeof raw !== "object") {
      complete = false;
      continue;
    }
    const c = raw as Record<string, unknown>;
    if (typeof c.id !== "string" || typeof c.name !== "string" || typeof c.status !== "string") {
      complete = false;
      continue;
    }
    const call: NestedToolCallRecord = {
      id: c.id,
      name: c.name,
      status: c.status,
    };
    const display = displayFor(call.name, c.details);
    if (display) call.display = display;
    if (c.arguments && typeof c.arguments === "object" && !Array.isArray(c.arguments)) {
      try {
        const json = JSON.stringify(c.arguments);
        const bytes = utf8ByteLength(json);
        if (bytes <= 8 * 1024 && totalBytes + bytes <= 32 * 1024) {
          call.arguments = JSON.parse(json) as NonNullable<NestedToolCallRecord["arguments"]>;
          totalBytes += bytes;
        } else {
          call.argumentsBytes = bytes;
        }
      } catch {
        // Argument elision keeps the call; only dropping calls changes completeness.
      }
    } else if (
      typeof c.argumentsBytes === "number" &&
      Number.isSafeInteger(c.argumentsBytes) &&
      c.argumentsBytes >= 0
    ) {
      call.argumentsBytes = c.argumentsBytes;
    }
    if (typeof c.durationMs === "number" && Number.isFinite(c.durationMs) && c.durationMs >= 0)
      call.durationMs = c.durationMs;
    if (typeof c.error === "string") call.error = c.error.slice(0, 500);
    if (c.details !== undefined && c.details !== null) {
      try {
        const json = JSON.stringify(sanitizeToolResultDetails(c.details).details);
        const bytes = utf8ByteLength(json);
        if (bytes <= MAX_CALL_DETAILS_BYTES && detailsBytes + bytes <= MAX_DETAILS_BYTES) {
          call.details = JSON.parse(json) as unknown;
          detailsBytes += bytes;
        }
      } catch {
        // Details that are not JSON are left out, as over-limit ones are.
      }
    }
    if (typeof c.startedAt === "number" && Number.isFinite(c.startedAt) && c.startedAt >= 0)
      call.startedAt = c.startedAt;
    calls.push(call);
  }
  return { calls, complete };
}

/**
 * The nested calls a durable tool result lists in its details, as the protocol shows them.
 * pi-durable's code mode writes `details.calls` once with its result (`CodemodeToolDetails`):
 * `{ id: number; name; args: string; status; durationMs?; error? }` per call, where `id` is the
 * script's call number, the nested call's ID is `<callId>/c<id>` (the same ID its live slot in
 * `pi.live.nestedTools` had), and `args` is compact JSON cut for display. A call's `details`,
 * which Oppi adds from the call's result (`withNestedCallDetails`), pass through. Recognized by
 * that shape, never by tool name: details whose `calls` do not all match it list no nested calls.
 */
export function durableNestedCallsWith(
  callId: string,
  details: unknown,
  displayFor: NestedCallDisplay,
): NestedToolCalls | undefined {
  const listed = (details as { calls?: unknown } | null | undefined)?.calls;
  if (!Array.isArray(listed) || listed.length === 0) return undefined;
  const calls: Array<Record<string, unknown>> = [];
  for (const raw of listed) {
    const c = raw as Record<string, unknown> | null;
    if (
      !c ||
      typeof c !== "object" ||
      !Number.isSafeInteger(c.id) ||
      typeof c.name !== "string" ||
      typeof c.args !== "string" ||
      typeof c.status !== "string"
    )
      return undefined;
    calls.push({
      id: `${callId}/c${c.id as number}`,
      name: c.name,
      // A call still running when its script ended; Pi's word for it.
      status: c.status === "running" ? "unfinished" : c.status,
      ...durableArguments(c.args),
      durationMs: c.durationMs,
      error: c.error,
      details: c.details,
    });
  }
  return validatedNestedCallsWith({ calls, complete: true }, displayFor);
}

/**
 * `pi.live.nestedTools` as the calls each model-issued call made, keyed by its call ID,
 * in the shape and limits of a result's `nestedCalls`. Calls a nested call made count
 * toward its model-issued ancestor, as classic Pi records them. Slot IDs are the IDs the
 * committed result lists, so a landing restates each call in place.
 */
export function liveNestedCallsWith(
  slots: readonly NestedToolSlot[],
  displayFor: NestedCallDisplay,
): Record<string, NestedToolCalls> {
  // Parents precede their children.
  const roots = new Map<string, string>();
  const byRoot = new Map<string, Array<Record<string, unknown>>>();
  for (const slot of slots) {
    const root = roots.get(slot.parentCallId) ?? slot.parentCallId;
    roots.set(slot.callId, root);
    const status =
      slot.status !== "done"
        ? "running"
        : slot.summary && !slot.summary.isError
          ? "ok"
          : // Ended without a summary: its task faulted or was orphaned.
            "error";
    const calls = byRoot.get(root) ?? [];
    calls.push({
      id: slot.callId,
      name: slot.name,
      status,
      arguments: slot.arguments,
      durationMs: slot.summary?.durationMs,
      error: slot.summary?.error,
      details: slot.details,
    });
    byRoot.set(root, calls);
  }
  const view: Record<string, NestedToolCalls> = {};
  for (const [root, calls] of byRoot) {
    const validated = validatedNestedCallsWith({ calls, complete: true }, displayFor);
    if (validated) view[root] = validated;
  }
  return view;
}

/** A JSON object stays arguments; text cut for display (no longer JSON) or another value is its size. */
function durableArguments(args: string): { arguments?: unknown; argumentsBytes?: number } {
  if (!args) return {};
  try {
    const parsed: unknown = JSON.parse(args);
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed))
      return { arguments: parsed };
  } catch {
    // Cut for display.
  }
  return { argumentsBytes: utf8ByteLength(args) };
}
