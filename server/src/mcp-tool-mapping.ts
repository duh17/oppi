/**
 * How an MCP tool becomes a pi-durable tool, the parts that need no connection: what a program
 * (a codemode script) gets from a call, and whether a call a crash cut off runs again. Node-free:
 * host sessions (`durable-mcp.ts`) and the device's Pi (PiDeviceKit `js/mcp.ts`) both use it.
 */
import type { JsonValue } from "@earendil-works/chord/json";

/** The MCP tool annotations the replay rule reads. */
interface ReplayHints {
  readOnlyHint?: boolean;
  idempotentHint?: boolean;
}

/**
 * `safe` when the server marks the tool read-only or idempotent; `readOnly`: only a read-only tool
 * reruns (the `phone` server's rule), so a write never repeats, whatever else it is marked.
 */
export function mcpReplay(hints: ReplayHints | undefined, readOnly = false): "safe" | "unsafe" {
  return hints?.readOnlyHint === true || (!readOnly && hints?.idempotentHint === true)
    ? "safe"
    : "unsafe";
}

/** A failure's `structuredContent`, which every MCP tool with an `outputSchema` may return. */
const MCP_ERROR_SCHEMA = {
  type: "object",
  properties: {
    error: {
      type: "object",
      properties: { code: { type: "string" }, message: { type: "string" } },
      required: ["code", "message"],
    },
  },
  required: ["error"],
} as const;

function isMcpError(value: unknown): boolean {
  if (typeof value !== "object" || value === null || !("error" in value)) return false;
  const error = (value as { error: unknown }).error;
  return (
    typeof error === "object" &&
    error !== null &&
    typeof (error as { code?: unknown }).code === "string" &&
    typeof (error as { message?: unknown }).message === "string"
  );
}

/**
 * What a script's call resolves to: the tool's `structuredContent`, or a failure's
 * `{ error: { code, message } }`. The output schema's definitions stay at the root, so its local
 * `#/$defs/…` references still resolve.
 */
export function mcpScriptSchema(outputSchema: Record<string, unknown>): object {
  const { $defs, definitions, $schema: _schema, $id: _id, ...value } = outputSchema;
  return {
    ...($defs !== undefined ? { $defs } : {}),
    ...(definitions !== undefined ? { definitions } : {}),
    anyOf: [value, MCP_ERROR_SCHEMA],
  };
}

/**
 * The `structuredOutput` of a call to a tool with an `outputSchema`, from its `structuredContent`:
 * a failure gives scripts only the error shape, since anything else would break the schema.
 * Undefined when there is none to give; the script then gets the failure's text.
 */
export function mcpScriptValue(structured: unknown, isError: boolean): JsonValue | undefined {
  return structured !== undefined && (!isError || isMcpError(structured))
    ? (structured as JsonValue)
    : undefined;
}

/** A failure's code (`phone_offline`) from its `structuredContent`, which clients show the call by. */
export function mcpErrorCode(structured: unknown, isError: boolean): string | undefined {
  return isError && isMcpError(structured)
    ? (structured as { error: { code: string } }).error.code
    : undefined;
}
