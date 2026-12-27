import type { IncomingMessage, ServerResponse } from "node:http";

import type { EventFields, EventTags } from "./shared/telemetry/catalog.js";

/**
 * Decide which HTTP requests become `server.http_request` events.
 *
 * Fast successful routine/navigation/poll routes are omitted so they do not
 * dominate ops telemetry. Errors and slow requests still record.
 *
 * A response whose body goes out in several chunks is tagged `response_body: streamed`: its
 * duration is how long it streamed (a spoken reply, a download), so readers judge its wait by
 * `first_byte_ms` instead. The response decides, not a list of routes.
 */

const ROUTINE_HTTP_METRIC_SLOW_MS = 50;

const ROUTINE_HTTP_METRIC_PATTERNS = new Set([
  "/health",
  "/server/info",
  "/server/stats",
  "/workspaces",
  "/skills",
  "/sessions/recent",
  "/sessions/:sessionId/events",
  "/sessions/:sessionId/dialogs",
  "/workspaces/:workspaceId/attention",
  "/workspaces/:workspaceId/paths",
  "/models",
  "/telemetry/events",
  "/telemetry/client-logs",
  "/telemetry/metrickit",
]);

export function shouldRecordHttpRequestMetric(
  pathPattern: string,
  statusCode: number,
  durationMs: number,
): boolean {
  if (statusCode >= 400) return true;
  if (durationMs >= ROUTINE_HTTP_METRIC_SLOW_MS) return true;
  return !ROUTINE_HTTP_METRIC_PATTERNS.has(pathPattern);
}

/** The `server.http_request` event for a finished request, or undefined when gated out. */
export function httpRequestEvent(input: {
  method: string;
  pathPattern: string;
  statusCode: number;
  durationMs: number;
  responseBytes: number | undefined;
  /** Time to the first body byte; the wait of a streamed response. */
  firstByteMs?: number;
  streamed?: boolean;
}):
  | { fields: EventFields<"server.http_request">; tags: EventTags<"server.http_request"> }
  | undefined {
  if (!shouldRecordHttpRequestMetric(input.pathPattern, input.statusCode, input.durationMs)) {
    return undefined;
  }
  return {
    fields: {
      duration_ms: input.durationMs,
      ...(input.responseBytes !== undefined ? { response_bytes: input.responseBytes } : {}),
      ...(input.firstByteMs !== undefined ? { first_byte_ms: input.firstByteMs } : {}),
    },
    tags: {
      method: input.method,
      path_pattern: input.pathPattern,
      status_code: String(input.statusCode),
      response_body: input.streamed ? "streamed" : "whole",
    },
  };
}

/** The `server.http_requests` count for any finished request, routine ones included. */
export function httpRequestCountEvent(input: {
  method: string;
  pathPattern: string;
  statusCode: number;
}): { fields: EventFields<"server.http_requests">; tags: EventTags<"server.http_requests"> } {
  return {
    fields: { requests: 1, errors: input.statusCode >= 400 ? 1 : 0 },
    tags: { method: input.method, path_pattern: input.pathPattern },
  };
}

function chunkByteLength(chunk: unknown, encoding: BufferEncoding | undefined): number | undefined {
  if (chunk === undefined || chunk === null || typeof chunk === "function") return 0;
  if (typeof chunk === "string") return Buffer.byteLength(chunk, encoding);
  if (Buffer.isBuffer(chunk) || chunk instanceof Uint8Array) return chunk.byteLength;
  return undefined;
}

function encodingOf(value: unknown): BufferEncoding | undefined {
  return typeof value === "string" ? (value as BufferEncoding) : undefined;
}

function headerIncludes(value: number | string | string[] | undefined, needle: string): boolean {
  const text = Array.isArray(value) ? value.join(";") : String(value ?? "");
  return text.toLowerCase().includes(needle);
}

function isWebSocketUpgrade(req: IncomingMessage): boolean {
  const upgrade = req.headers.upgrade;
  return typeof upgrade === "string" && upgrade.toLowerCase() === "websocket";
}

/** What a response's body did, read once the response has finished. */
export interface HttpResponseObservation {
  /** Body bytes written; undefined when the count would be garbage. */
  bytes(): number | undefined;
  /** Milliseconds from the request's start to its first body byte; undefined for no body. */
  firstByteMs(): number | undefined;
  /**
   * The body went out in more than one chunk (speech audio, a file piped from disk): its
   * duration is how long it streamed, and its first byte is the wait.
   */
  streamed(): boolean;
}

/**
 * Watch the body passed to write/end. Bytes are undefined when the count would be garbage:
 * WebSocket upgrade, HTTP 101, or a chunk whose size cannot be measured. Does not use
 * socket.bytesWritten or Content-Length. A WebSocket upgrade has no body to time.
 */
export function observeHttpResponse(
  req: IncomingMessage,
  res: ServerResponse,
  startedAt: number,
  now: () => number = Date.now,
): HttpResponseObservation {
  if (isWebSocketUpgrade(req)) {
    return { bytes: () => undefined, firstByteMs: () => undefined, streamed: () => false };
  }

  let bytes = 0;
  let chunks = 0;
  let firstByteAt: number | undefined;
  let unmeasurable = false;
  const add = (chunk: unknown, encoding: BufferEncoding | undefined): void => {
    const length = chunkByteLength(chunk, encoding);
    if (length === undefined) {
      unmeasurable = true;
      return;
    }
    if (length === 0) return;
    bytes += length;
    chunks += 1;
    firstByteAt ??= now();
  };

  const write = res.write.bind(res);
  const end = res.end.bind(res);
  res.write = ((chunk: unknown, encodingOrCb?: unknown, cb?: unknown) => {
    add(chunk, encodingOf(encodingOrCb));
    return write(chunk as never, encodingOrCb as never, cb as never);
  }) as typeof res.write;
  res.end = ((chunk?: unknown, encodingOrCb?: unknown, cb?: unknown) => {
    add(chunk, encodingOf(encodingOrCb));
    return end(chunk as never, encodingOrCb as never, cb as never);
  }) as typeof res.end;

  return {
    bytes: () => {
      if (unmeasurable || res.statusCode === 101) return undefined;
      if (headerIncludes(res.getHeader("upgrade"), "websocket")) return undefined;
      return bytes;
    },
    firstByteMs: () =>
      firstByteAt === undefined ? undefined : Math.max(0, firstByteAt - startedAt),
    streamed: () => chunks > 1,
  };
}
