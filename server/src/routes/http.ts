import type { IncomingMessage, ServerResponse } from "node:http";

import { encodeJson } from "../shared/http-encoding.js";
import { HttpStatusError } from "../shared/http-status-error.js";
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

/** `headers` with `Accept-Encoding` added to whatever `Vary` the caller set, in any case. */
function withVary(headers: Record<string, string>): Record<string, string> {
  const key = Object.keys(headers).find((name) => name.toLowerCase() === "vary");
  if (key === undefined) return { ...headers, Vary: "Accept-Encoding" };
  const vary = headers[key].trim();
  if (vary === "") return { ...headers, [key]: "Accept-Encoding" };
  const listed = vary.split(",").some((name) => {
    const field = name.trim().toLowerCase();
    return field === "accept-encoding" || field === "*";
  });
  return listed ? { ...headers } : { ...headers, [key]: `${vary}, Accept-Encoding` };
}

/**
 * Send JSON, compressed when the request accepts Brotli or gzip (`negotiatedEncoding`).
 *
 * The request is the response's own (`res.req`), so every route gets the same coding without
 * passing it. Bodies under 1 KiB, and requests with no `Accept-Encoding` (the CLI on the Unix
 * socket, curl), get the plain JSON. Every response has an exact `Content-Length` and
 * `Vary: Accept-Encoding`, added to any `Vary` the caller sets. A HEAD request gets the plain
 * body's headers and no body.
 */
function json(
  res: ServerResponse,
  data: unknown,
  status = 200,
  headers: Record<string, string> = {},
): void {
  const req = res.req;
  const head = req.method === "HEAD";
  const { body, coding } = encodeJson(data, head ? undefined : req.headers["accept-encoding"]);
  res.writeHead(status, {
    ...withVary(headers),
    "Content-Type": "application/json",
    ...(coding ? { "Content-Encoding": coding } : {}),
    "Content-Length": String(body.length),
  });
  if (head) res.end();
  else res.end(body);
}

function error(res: ServerResponse, status: number, message: string): void {
  json(res, { error: message } satisfies ApiError, status);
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
    error,
  };
}
