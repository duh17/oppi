import type { IncomingMessage, ServerResponse } from "node:http";
import { gzipSync } from "node:zlib";

import { HttpStatusError } from "../http-status-error.js";
import type { ApiError } from "../types.js";
import type { RouteHelpers } from "./types.js";

async function parseBody<T>(req: IncomingMessage, options?: { maxBytes?: number }): Promise<T> {
  return new Promise((resolve, reject) => {
    const maxBytes = options?.maxBytes ?? 8 * 1024 * 1024;
    const chunks: Buffer[] = [];
    let totalBytes = 0;
    req.on("data", (chunk: Buffer | string) => {
      const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      totalBytes += buffer.length;
      if (totalBytes > maxBytes) {
        reject(new Error("Request body too large"));
        req.destroy();
        return;
      }
      chunks.push(buffer);
    });
    req.on("end", () => {
      try {
        const body = Buffer.concat(chunks).toString("utf8");
        resolve(body ? JSON.parse(body) : {});
      } catch {
        reject(new Error("Invalid JSON"));
      }
    });
    req.on("error", reject);
  });
}

function json(res: ServerResponse, data: unknown, status = 200): void {
  res.writeHead(status, { "Content-Type": "application/json" });
  res.end(JSON.stringify(data));
}

/**
 * Send JSON with gzip compression when the client supports it.
 *
 * Falls back to uncompressed JSON for clients that don't send
 * `Accept-Encoding: gzip`. Only compresses bodies of at least 1 KiB of
 * encoded bytes to avoid overhead on small payloads. Every response
 * carries `Vary: Accept-Encoding` so caches key on the encoding.
 */
function compressedJson(
  req: IncomingMessage,
  res: ServerResponse,
  data: unknown,
  status = 200,
  headers: Record<string, string> = {},
): void {
  const body = JSON.stringify(data);
  const acceptEncoding = req.headers?.["accept-encoding"];
  const supportsGzip = typeof acceptEncoding === "string" && acceptEncoding.includes("gzip");

  const baseHeaders = { ...headers, "Content-Type": "application/json", Vary: "Accept-Encoding" };

  if (supportsGzip && Buffer.byteLength(body) >= 1024) {
    const compressed = gzipSync(body, { level: 1 });
    res.writeHead(status, {
      ...baseHeaders,
      "Content-Encoding": "gzip",
      "Content-Length": compressed.length.toString(),
    });
    res.end(compressed);
  } else {
    res.writeHead(status, baseHeaders);
    res.end(body);
  }
}

function error(res: ServerResponse, status: number, message: string): void {
  res.writeHead(status, { "Content-Type": "application/json" });
  res.end(JSON.stringify({ error: message } as ApiError));
}

/**
 * Answers an `HttpStatusError` with its status and message through the route's own `helpers`.
 * Returns false for any other error so the caller keeps its own fallback.
 */
export function answerStatusError(
  helpers: Pick<RouteHelpers, "error">,
  res: ServerResponse,
  err: unknown,
): boolean {
  if (!(err instanceof HttpStatusError)) return false;
  helpers.error(res, err.status, err.message);
  return true;
}

export function createRouteHelpers(): RouteHelpers {
  return {
    parseBody,
    json,
    compressedJson,
    error,
  };
}
