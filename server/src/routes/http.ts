import type { IncomingMessage, ServerResponse } from "node:http";
import { brotliCompressSync, constants as zlibConstants, gzipSync } from "node:zlib";

import { negotiatedEncoding, type ContentCoding } from "../http-encoding.js";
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

/**
 * Bodies are coded on the event loop, so the level drops for big ones. Medians on Node 26 and
 * Bun 1.4: a 643 KB trace page takes 7.0–7.5 ms at Brotli 5 (22.8% of the bytes) and 4.2–8.3 ms
 * at gzip 5 (24%); a 2.6 MB slice of a full trace takes 31–32 ms at Brotli 5 (23.3%) but 6.4–6.7 ms
 * at Brotli 1 (26.8%), and a 16.9 MB trace 44–46 ms at Brotli 1 (27%), 208–211 ms at Brotli 5.
 * Gzip goes only to clients without Brotli.
 */
const LEVELS: Record<ContentCoding, { small: number; large: number }> = {
  br: { small: 5, large: 1 },
  gzip: { small: 5, large: 1 },
};
/** Bodies from this many bytes are coded at the fast `large` level. */
const LARGE_BODY_BYTES = 1024 * 1024;
/** Bodies under this many encoded bytes go plain: coding them saves too little to pay for. */
const MIN_COMPRESSED_BYTES = 1024;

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

function compress(coding: ContentCoding, body: Buffer): Buffer {
  const { small, large } = LEVELS[coding];
  const level = body.length < LARGE_BODY_BYTES ? small : large;
  return coding === "br"
    ? brotliCompressSync(body, {
        params: {
          [zlibConstants.BROTLI_PARAM_MODE]: zlibConstants.BROTLI_MODE_TEXT,
          [zlibConstants.BROTLI_PARAM_QUALITY]: level,
          [zlibConstants.BROTLI_PARAM_SIZE_HINT]: body.length,
        },
      })
    : gzipSync(body, { level });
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
  // `JSON.stringify(undefined)` is undefined: send an empty body, as `res.end(undefined)` did.
  const body = Buffer.from(JSON.stringify(data) ?? "");
  // Route tests hand in a bare response with no request behind it.
  const req = res.req as IncomingMessage | undefined;
  const head = req?.method === "HEAD";
  const coding =
    !head && body.length >= MIN_COMPRESSED_BYTES
      ? negotiatedEncoding(req?.headers["accept-encoding"])
      : null;
  const payload = coding ? compress(coding, body) : body;
  res.writeHead(status, {
    ...withVary(headers),
    "Content-Type": "application/json",
    ...(coding ? { "Content-Encoding": coding } : {}),
    "Content-Length": String(payload.length),
  });
  if (head) res.end();
  else res.end(payload);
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
