import { AsyncLocalStorage } from "node:async_hooks";
import { request as httpRequest, type IncomingMessage } from "node:http";

import { localApiSocketPath } from "../local-api-socket.js";
import type { ServerConfig } from "../types.js";
import { isRecord } from "../json-shape.js";

export type LocalApiRequestOptions = {
  method?: string;
  body?: Record<string, unknown>;
  /**
   * Raw bytes read from `file`, sent as `application/octet-stream` in place of `body`. An
   * interceptor sees `{ file, sizeBytes }` as the body: the bytes are not something to show.
   */
  upload?: { file: string; bytes: Buffer };
  signal?: AbortSignal;
};

/** One request, as the interceptor sees it. A copy: the interceptor cannot rewrite the request. */
export type LocalApiInterceptedRequest = Readonly<{
  /** Upper-case; GET when the command did not set one. */
  method: string;
  /** Path and query, as sent. */
  path: string;
  body?: Readonly<Record<string, unknown>>;
  signal?: AbortSignal;
}>;

/**
 * Called before each request in its scope is sent. Resolving lets the request proceed; throwing
 * denies it, and the error becomes the command's own failure. May await (for an approval).
 */
export type LocalApiInterceptor = (request: LocalApiInterceptedRequest) => void | Promise<void>;

const localApiInterceptor = new AsyncLocalStorage<LocalApiInterceptor>();

/**
 * Run `fn` with `interceptor` seeing every `localApiRequest` it starts, however deep in the CLI
 * command. Scoped by async context, so concurrent scopes do not see each other's requests.
 */
export function withLocalApiInterceptor<T>(interceptor: LocalApiInterceptor, fn: () => T): T {
  return localApiInterceptor.run(interceptor, fn);
}

export interface LocalApiError extends Error {
  status?: number;
  code?: string;
  expectedVersion?: number;
  currentVersion?: number;
}

export interface LocalApiConnection {
  getConfig(): ServerConfig;
  getToken(): string | undefined;
  getDataDir(): string;
}

export async function localApiRequest<T>(
  storage: LocalApiConnection,
  path: string,
  options: LocalApiRequestOptions = {},
): Promise<T> {
  const response = await sendLocalApiRequest(storage, path, options);
  const body = await readText(response);
  throwIfAborted(options.signal);
  const statusCode = response.statusCode ?? 0;

  let payload: unknown;
  try {
    payload = parseJsonPayload(body);
  } catch (error) {
    if (statusCode >= 200 && statusCode < 300) {
      throw error;
    }
    payload = {};
  }
  if (statusCode < 200 || statusCode >= 300) throw localApiError(statusCode, payload);
  return payload as T;
}

/**
 * A request whose answer is a byte stream, not JSON (`oppi stream read`): resolves with the
 * response once a 2xx status arrives, for the caller to read as it comes. Any other status is
 * thrown as `localApiRequest` throws it. The interceptor sees it as it sees any request.
 */
export async function localApiStream(
  storage: LocalApiConnection,
  path: string,
  options: LocalApiRequestOptions = {},
): Promise<IncomingMessage> {
  const response = await sendLocalApiRequest(storage, path, options);
  const statusCode = response.statusCode ?? 0;
  if (statusCode >= 200 && statusCode < 300) return response;
  const body = await readText(response);
  let payload: unknown = {};
  try {
    payload = parseJsonPayload(body);
  } catch {
    // Not JSON: the status says enough.
  }
  throw localApiError(statusCode, payload);
}

function readText(response: IncomingMessage): Promise<string> {
  return new Promise((resolve, reject) => {
    let text = "";
    response.setEncoding("utf-8");
    response.on("data", (chunk) => {
      text += String(chunk);
    });
    response.on("end", () => resolve(text));
    response.on("error", reject);
  });
}

function localApiError(statusCode: number, payload: unknown): LocalApiError {
  const message =
    isRecord(payload) && typeof payload.error === "string" ? payload.error : `HTTP ${statusCode}`;
  const error = new Error(message) as LocalApiError;
  error.status = statusCode;
  Object.assign(error, validatedApiErrorFields(payload));
  return error;
}

/** Runs the interceptor, then sends the request; resolves with the response once it starts. */
async function sendLocalApiRequest(
  storage: LocalApiConnection,
  path: string,
  options: LocalApiRequestOptions,
): Promise<IncomingMessage> {
  throwIfAborted(options.signal);
  const interceptor = localApiInterceptor.getStore();
  if (interceptor) {
    const shown = options.upload
      ? { file: options.upload.file, sizeBytes: options.upload.bytes.length }
      : options.body;
    await interceptor(
      Object.freeze({
        method: (options.method ?? "GET").toUpperCase(),
        path,
        ...(shown ? { body: Object.freeze(structuredClone(shown)) } : {}),
        ...(options.signal ? { signal: options.signal } : {}),
      }),
    );
    throwIfAborted(options.signal);
  }
  const token = storage.getToken();
  if (!token) {
    throw new Error("No owner bearer token configured. Run 'oppi init' or 'oppi pair' first.");
  }

  const socketPath = localApiSocketPath(storage.getDataDir());
  const body = options.upload
    ? options.upload.bytes
    : options.body
      ? JSON.stringify(options.body)
      : undefined;
  const headers: Record<string, string> = {
    Authorization: `Bearer ${token}`,
    ...(body !== undefined
      ? {
          "Content-Type": options.upload ? "application/octet-stream" : "application/json",
          "Content-Length": String(Buffer.byteLength(body)),
        }
      : {}),
  };

  return new Promise<IncomingMessage>((resolve, reject) => {
    const req = httpRequest(
      {
        method: options.method ?? "GET",
        headers,
        agent: false as const,
        ...(options.signal ? { signal: options.signal } : {}),
        socketPath,
        path,
      },
      resolve,
    );
    req.on("error", reject);
    if (body !== undefined) req.write(body);
    req.end();
  });
}

export function throwIfAborted(signal: AbortSignal | undefined): void {
  if (signal?.aborted) throw createAbortError(signal);
}

export function createAbortError(signal?: AbortSignal): Error {
  const reason = signal?.reason;
  if (reason instanceof Error && reason.name === "AbortError") return reason;
  const error = new Error("Operation aborted");
  error.name = "AbortError";
  return error;
}

function parseJsonPayload(raw: string): unknown {
  if (!raw.trim()) return {};
  try {
    return JSON.parse(raw) as unknown;
  } catch {
    throw new Error("Invalid JSON response from local API");
  }
}

function validatedApiErrorFields(value: unknown): {
  code?: string;
  expectedVersion?: number;
  currentVersion?: number;
} {
  if (!isRecord(value)) return {};
  const code =
    typeof value.code === "string" && /^[A-Za-z0-9_.:-]{1,128}$/.test(value.code)
      ? value.code
      : undefined;
  const expectedVersion = positiveVersion(value.expectedVersion);
  const currentVersion = positiveVersion(value.currentVersion);
  return {
    ...(code ? { code } : {}),
    ...(expectedVersion !== undefined ? { expectedVersion } : {}),
    ...(currentVersion !== undefined ? { currentVersion } : {}),
  };
}

function positiveVersion(value: unknown): number | undefined {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0 ? value : undefined;
}
