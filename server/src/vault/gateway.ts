import { readFileSync } from "node:fs";
import { Agent as HttpsAgent, type RequestOptions as HttpsRequestOptions } from "node:https";
import { createRequire } from "node:module";
import { createConnection, type Socket } from "node:net";
import { dirname, join, resolve as resolvePath } from "node:path";
import type { Duplex } from "node:stream";
import { connect as tlsConnect, type TLSSocket } from "node:tls";
import type {
  Agent as UndiciAgentType,
  FormData as UndiciFormDataType,
  WebSocket as UndiciWebSocketType,
  fetch as undiciFetchType,
} from "undici";

/**
 * Load the real npm `undici` package rather than Bun's built-in `"undici"` shim.
 * Bun intercepts bare `"undici"` imports with a built-in stub whose `fetch` ignores custom
 * `Agent({ connect })` dispatchers; resolving `"undici/package.json"` always lands on the
 * installed npm package under both Bun and Node.
 */
interface NpmUndiciModule {
  Agent: typeof UndiciAgentType;
  FormData: typeof UndiciFormDataType;
  WebSocket: typeof UndiciWebSocketType;
  fetch: typeof undiciFetchType;
}

const requireFromHere = createRequire(import.meta.url);
const npmUndici = requireFromHere(
  join(dirname(requireFromHere.resolve("undici/package.json")), "index.js"),
) as NpmUndiciModule;
const UndiciAgent = npmUndici.Agent;
const UndiciFormData = npmUndici.FormData;
const UndiciWebSocket = npmUndici.WebSocket;
const undiciFetch = npmUndici.fetch;
import { peerUidOfSocket, verifyVaultSocketPath } from "./peer-credentials.js";
import {
  hasRegisteredVaultPlaceholders,
  lookupVaultPlaceholderRoute,
  registerVaultPlaceholder,
  unregisterVaultPlaceholdersForOwner,
  unregisterVaultPlaceholdersForPaths,
  type VaultProxyTarget,
} from "./placeholder-registry.js";
import type { VaultPaths } from "./paths.js";
import type { VaultRuntimeHandle } from "./runtime.js";

const CONNECT_TIMEOUT_MS = 15_000;
const MAX_CONNECT_ERROR_BODY_BYTES = 16 * 1024;

interface ConnectOptions {
  hostname: string;
  protocol: string;
  port: string;
  servername?: string;
}

export function headerValues(headers: unknown): string[] {
  if (!headers || typeof headers !== "object") return [];
  const values: string[] = [];
  const add = (value: unknown): void => {
    if (typeof value === "string") values.push(value);
    else if (typeof value === "number") values.push(String(value));
    else if (Array.isArray(value)) for (const entry of value) add(entry);
  };
  if (Array.isArray(headers)) {
    if (headers.every((entry) => typeof entry === "string")) {
      for (let index = 1; index < headers.length; index += 2) add(headers[index]);
    } else {
      for (const entry of headers) {
        if (Array.isArray(entry)) add(entry[1]);
        else if (entry && typeof entry === "object" && "value" in entry) {
          add((entry as { value: unknown }).value);
        }
      }
    }
    return values;
  }
  if (typeof (headers as Iterable<unknown>)[Symbol.iterator] === "function") {
    for (const entry of headers as Iterable<unknown>) {
      if (Array.isArray(entry)) add(entry[1]);
    }
    return values;
  }
  for (const value of Object.values(headers as Record<string, unknown>)) add(value);
  return values;
}

function headersToEntries(headers: unknown): Array<[string, string]> | undefined {
  if (headers === undefined || headers === null) return undefined;
  const entries: Array<[string, string]> = [];
  if (Array.isArray(headers)) {
    for (const pair of headers) {
      if (Array.isArray(pair) && pair.length >= 2) {
        entries.push([String(pair[0]), String(pair[1])]);
      }
    }
    return entries;
  }
  if (typeof (headers as Iterable<unknown>)[Symbol.iterator] === "function") {
    for (const pair of headers as Iterable<[string, string]>) {
      if (Array.isArray(pair) && pair.length >= 2) {
        entries.push([String(pair[0]), String(pair[1])]);
      }
    }
    return entries;
  }
  for (const [key, value] of Object.entries(headers as Record<string, unknown>)) {
    if (Array.isArray(value)) {
      for (const item of value) {
        if (item !== undefined) entries.push([key, String(item)]);
      }
    } else if (value !== undefined) {
      entries.push([key, String(value)]);
    }
  }
  return entries;
}

interface VaultConnectHints {
  path?: string;
  method?: string;
  credentialHeader?: string;
}

const HINT_PATH = /^[\x21-\x7e]+$/;
const HINT_METHOD = /^[A-Z]{2,16}$/;
const HINT_HEADER_NAME = /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/;

function pathnameHint(url: string | URL): string | undefined {
  try {
    const parsed = typeof url === "string" ? new URL(url) : url;
    return parsed.pathname || "/";
  } catch {
    return undefined;
  }
}

function requestPathHint(pathOrUrl: string): string | undefined {
  if (pathOrUrl.startsWith("/")) {
    return pathOrUrl.split(/[?#]/, 1)[0] || "/";
  }
  return pathnameHint(pathOrUrl);
}

function placeholderCredentialHeaderHint(
  entries: Array<[string, string]> | undefined,
): string | undefined {
  if (!entries) return undefined;
  const names = new Set<string>();
  for (const [name, value] of entries) {
    if (lookupVaultPlaceholderRoute([value])) names.add(name.trim().toLowerCase());
  }
  if (names.size !== 1) return undefined;
  return [...names][0];
}

function connectHintHeaders(hints: VaultConnectHints | undefined): string[] {
  if (!hints) return [];
  const lines: string[] = [];
  if (
    hints.path !== undefined &&
    hints.path.length > 0 &&
    hints.path.length <= 2_048 &&
    HINT_PATH.test(hints.path)
  ) {
    lines.push(`X-Oppi-Vault-Path: ${hints.path}`);
  }
  if (hints.method !== undefined && HINT_METHOD.test(hints.method)) {
    lines.push(`X-Oppi-Vault-Method: ${hints.method}`);
  }
  if (hints.credentialHeader !== undefined && HINT_HEADER_NAME.test(hints.credentialHeader)) {
    lines.push(`X-Oppi-Vault-Credential-Header: ${hints.credentialHeader.toLowerCase()}`);
  }
  return lines;
}

function parseContentLengthHeader(head: string): number | undefined {
  for (const line of head.split("\r\n").slice(1)) {
    const colon = line.indexOf(":");
    if (colon <= 0) continue;
    if (line.slice(0, colon).trim().toLowerCase() === "content-length") {
      const value = Number(line.slice(colon + 1).trim());
      if (Number.isInteger(value) && value >= 0) return value;
    }
  }
  return undefined;
}

/**
 * Open a TLS tunnel to `options.hostname:options.port` through the vault broker's Unix-domain
 * proxy socket, checking the broker peer UID before sending CONNECT and validating the server
 * certificate against the broker's name-constrained CA.
 */
export function connectViaVaultProxy(
  target: VaultProxyTarget,
  providerId: string | undefined,
  options: ConnectOptions,
  callback: (error: Error | null, socket?: Socket | TLSSocket) => void,
  hints?: VaultConnectHints,
): void {
  if (options.protocol !== "https:") {
    callback(new Error("Route not approved: the vault proxy only accepts https provider requests"));
    return;
  }
  if (target.paths.mode === "production" && target.expectedPeerUid === undefined) {
    callback(new Error("Credential vault unavailable: expected broker peer uid is unknown"));
    return;
  }
  const resolvedProxySocketPath = resolvePath(target.paths.proxySocketPath);
  const requirePeerCheck =
    target.paths.mode === "production" || target.expectedPeerUid !== undefined;
  if (requirePeerCheck && target.expectedPeerUid !== undefined) {
    const pathCheck = verifyVaultSocketPath(
      target.paths,
      resolvedProxySocketPath,
      target.expectedPeerUid,
    );
    if (!pathCheck.trusted) {
      callback(
        new Error(
          pathCheck.missing
            ? `Credential vault unavailable: ${pathCheck.reason}`
            : `Credential vault proxy socket ownership check failed: ${pathCheck.reason}`,
        ),
      );
      return;
    }
  }

  let finished = false;
  const finish = (error: Error | null, result?: Socket | TLSSocket): void => {
    if (finished) {
      result?.destroy();
      return;
    }
    finished = true;
    clearTimeout(timer);
    callback(error, result);
  };

  const host = options.hostname.replace(/^\[(.*)\]$/, "$1");
  const port = options.port || "443";
  const currentSocket = createConnection(resolvedProxySocketPath);
  const timer = setTimeout(() => {
    currentSocket.destroy();
    finish(new Error("Credential vault proxy did not answer CONNECT"));
  }, CONNECT_TIMEOUT_MS);
  timer.unref();

  currentSocket.once("error", (error) => finish(error));
  currentSocket.once("connect", () => {
    void (async () => {
      try {
        if (requirePeerCheck) {
          const peerUid = await peerUidOfSocket(currentSocket, target.paths, {
            testMode: target.testMode === true,
          });
          if (finished) return;
          // Path ownership was verified before connect (Node has no getpeereid); a wrong
          // peer uid still fails closed where the runtime can read it (Bun, tests).
          if (peerUid !== undefined && peerUid !== target.expectedPeerUid) {
            currentSocket.destroy();
            finish(new Error("Credential vault proxy peer identity check failed"));
            return;
          }
        }
        const lines = [
          `CONNECT ${host}:${port} HTTP/1.1`,
          `Host: ${host}:${port}`,
          ...(providerId ? [`X-Oppi-Vault-Provider: ${providerId}`] : []),
          ...connectHintHeaders(hints),
          "",
          "",
        ];
        currentSocket.write(lines.join("\r\n"));
      } catch (error) {
        currentSocket.destroy();
        finish(error instanceof Error ? error : new Error(String(error)));
      }
    })();
  });

  let response = Buffer.alloc(0);
  let errorHead: string | undefined;
  let errorExpectedLength: number | undefined;
  let errorBody = Buffer.alloc(0);

  const finishErrorResponse = (): void => {
    const detail = errorBody.toString("utf8").trim();
    const statusLine = errorHead?.split("\r\n")[0] ?? "";
    currentSocket.destroy();
    finish(new Error(detail || statusLine || "Vault proxy refused the connection"));
  };

  const onClose = (): void => {
    if (finished) return;
    if (errorHead !== undefined) {
      finishErrorResponse();
    } else {
      finish(new Error("Credential vault proxy closed before answering CONNECT"));
    }
  };

  const onChunk = (chunk: Buffer): void => {
    if (finished) return;
    if (errorHead !== undefined) {
      if (errorBody.length < MAX_CONNECT_ERROR_BODY_BYTES) {
        errorBody = Buffer.concat([errorBody, chunk]).subarray(0, MAX_CONNECT_ERROR_BODY_BYTES);
      }
      if (errorExpectedLength !== undefined && errorBody.length >= errorExpectedLength) {
        currentSocket.off("data", onChunk);
        currentSocket.off("end", onClose);
        currentSocket.off("close", onClose);
        finishErrorResponse();
      }
      return;
    }

    response = Buffer.concat([response, chunk]);
    const end = response.indexOf("\r\n\r\n");
    if (end < 0) {
      if (response.length > MAX_CONNECT_ERROR_BODY_BYTES) {
        currentSocket.destroy();
        finish(new Error("Credential vault proxy CONNECT response header too large"));
      }
      return;
    }

    const head = response.subarray(0, end).toString("latin1");
    const rest = response.subarray(end + 4);
    const status = Number(/^HTTP\/1\.[01] (\d{3})/.exec(head)?.[1] ?? 0);
    if (status !== 200) {
      errorHead = head;
      errorExpectedLength = parseContentLengthHeader(head);
      errorBody = rest.subarray(0, MAX_CONNECT_ERROR_BODY_BYTES);
      if (
        errorExpectedLength === 0 ||
        (errorExpectedLength !== undefined && errorBody.length >= errorExpectedLength) ||
        errorBody.length >= MAX_CONNECT_ERROR_BODY_BYTES
      ) {
        currentSocket.off("data", onChunk);
        currentSocket.off("end", onClose);
        currentSocket.off("close", onClose);
        finishErrorResponse();
      }
      return;
    }

    currentSocket.off("data", onChunk);
    currentSocket.off("end", onClose);
    currentSocket.off("close", onClose);

    let ca: string;
    try {
      ca = readFileSync(target.paths.caCertPath, "utf8");
    } catch {
      currentSocket.destroy();
      finish(new Error("Credential vault CA certificate is unavailable"));
      return;
    }
    if (rest.length > 0) currentSocket.unshift(rest);
    const tls = tlsConnect({
      socket: currentSocket,
      servername: options.servername || host,
      ca: [ca],
      ALPNProtocols: ["http/1.1"],
    });
    tls.once("secureConnect", () => finish(null, tls));
    tls.once("error", (error) => finish(error));
  };

  currentSocket.on("data", onChunk);
  currentSocket.on("end", onClose);
  currentSocket.on("close", onClose);
}

function targetKey(target: VaultProxyTarget): string {
  return `${target.paths.mode}:${target.paths.proxySocketPath}:${target.paths.caCertPath}:${target.expectedPeerUid ?? ""}:${target.testMode === true ? "1" : "0"}`;
}

const cachedUndiciAgents = new Map<string, UndiciAgentType>();
const MAX_CACHED_UNDICI_AGENTS = 128;

function undiciAgentFor(
  target: VaultProxyTarget,
  providerId: string,
  hints?: VaultConnectHints,
): UndiciAgentType {
  const hintKey = hints
    ? `|${hints.path ?? ""}|${hints.method ?? ""}|${hints.credentialHeader ?? ""}`
    : "";
  const key = `${targetKey(target)}|${providerId}${hintKey}`;
  let agent = cachedUndiciAgents.get(key);
  if (!agent) {
    type AgentConnect = NonNullable<
      NonNullable<ConstructorParameters<typeof UndiciAgent>[0]>["connect"]
    >;
    agent = new UndiciAgent({
      allowH2: false,
      connect: ((
        options: ConnectOptions,
        callback: (error: Error | null, socket?: Socket | TLSSocket) => void,
      ) => {
        connectViaVaultProxy(target, providerId, options, callback, hints);
      }) as unknown as AgentConnect,
    });
    cachedUndiciAgents.set(key, agent);
    if (cachedUndiciAgents.size > MAX_CACHED_UNDICI_AGENTS) {
      const oldestKey = cachedUndiciAgents.keys().next().value;
      if (oldestKey !== undefined) {
        const oldest = cachedUndiciAgents.get(oldestKey);
        cachedUndiciAgents.delete(oldestKey);
        if (oldest) void oldest.close();
      }
    }
  }
  return agent;
}

function destroyAgentsForPaths(paths: VaultRuntimeHandle["paths"]): void {
  const prefix = `${paths.mode}:${paths.proxySocketPath}:${paths.caCertPath}:`;
  for (const [key, agent] of [...cachedUndiciAgents.entries()]) {
    if (key.startsWith(prefix)) {
      cachedUndiciAgents.delete(key);
      void agent.destroy();
    }
  }
}

async function normalizeFetchBody(
  body: BodyInit | null | undefined,
): Promise<{ body: unknown; stripContentType: boolean }> {
  if (body === undefined || body === null) return { body, stripContentType: false };
  if (
    typeof globalThis.FormData === "function" &&
    body instanceof globalThis.FormData &&
    !(body instanceof UndiciFormData)
  ) {
    const converted = new UndiciFormData();
    for (const [key, value] of body.entries()) {
      if (typeof value === "string") {
        converted.append(key, value);
      } else {
        const buffer = await value.arrayBuffer();
        const blob = new Blob([buffer], { type: value.type });
        const fileName =
          "name" in value && typeof value.name === "string" && value.name.length > 0
            ? value.name
            : undefined;
        if (fileName !== undefined) {
          converted.append(key, blob, fileName);
        } else {
          converted.append(key, blob);
        }
      }
    }
    return { body: converted, stripContentType: true };
  }
  return { body, stripContentType: false };
}

const VAULT_AGENT_REQUEST_HINTS = Symbol("vaultAgentRequestHints");

interface CapturedHttpsRequest {
  path?: unknown;
  method?: unknown;
  headers?: unknown;
}

type HttpsAgentInternal = HttpsAgent & {
  createSocket(
    req: { path?: string; method?: string; getHeaders?: () => unknown },
    options: HttpsRequestOptions & { [VAULT_AGENT_REQUEST_HINTS]?: CapturedHttpsRequest },
    cb: (err: Error | null, socket?: Duplex) => void,
  ): void;
};

class VaultHttpsAgent extends HttpsAgent {
  constructor(
    private readonly target: VaultProxyTarget,
    private readonly providerId: string,
  ) {
    super({ keepAlive: false });
  }

  /**
   * Node's http.Agent overwrites `options.path` with `this.options.path` (null) before calling
   * `createConnection` so `net.createConnection` does not open a Unix socket. Capture the HTTP
   * request's path, method and headers here so `createConnection` can send exact CONNECT hints.
   */
  createSocket(
    req: { path?: string; method?: string; getHeaders?: () => unknown },
    options: HttpsRequestOptions,
    cb: (err: Error | null, socket?: Duplex) => void,
  ): void {
    const captured: CapturedHttpsRequest = {
      path: req.path ?? options.path,
      method: req.method ?? options.method,
      headers: typeof req.getHeaders === "function" ? req.getHeaders() : options.headers,
    };
    const nextOptions = {
      ...options,
      [VAULT_AGENT_REQUEST_HINTS]: captured,
    };
    const baseCreateSocket = (HttpsAgent.prototype as unknown as HttpsAgentInternal).createSocket;
    baseCreateSocket.call(this, req, nextOptions, cb);
  }

  override createConnection(
    options: HttpsRequestOptions,
    callback?: (err: Error | null, stream: Duplex) => void,
  ): Duplex | null | undefined {
    const raw = options as Record<string, unknown> & {
      [VAULT_AGENT_REQUEST_HINTS]?: CapturedHttpsRequest;
    };
    const captured = raw[VAULT_AGENT_REQUEST_HINTS];
    const hostname = String(options.hostname ?? options.host ?? "");
    const port = options.port !== undefined && options.port !== null ? String(options.port) : "443";
    const servername =
      typeof raw.servername === "string" && raw.servername.length > 0 ? raw.servername : hostname;
    const rawPath =
      typeof captured?.path === "string" && captured.path.length > 0
        ? captured.path
        : typeof options.path === "string" && options.path.length > 0
          ? options.path
          : undefined;
    const pathHint = rawPath !== undefined ? requestPathHint(rawPath) : undefined;
    const rawMethod =
      typeof captured?.method === "string" && captured.method.length > 0
        ? captured.method
        : typeof options.method === "string" && options.method.length > 0
          ? options.method
          : undefined;
    const methodHint = rawMethod?.toUpperCase();
    const rawHeaders = captured?.headers ?? options.headers;
    const headerHint = placeholderCredentialHeaderHint(headersToEntries(rawHeaders));
    const hints: VaultConnectHints | undefined =
      pathHint !== undefined || methodHint !== undefined || headerHint !== undefined
        ? {
            ...(pathHint !== undefined ? { path: pathHint } : {}),
            ...(methodHint !== undefined ? { method: methodHint } : {}),
            ...(headerHint !== undefined ? { credentialHeader: headerHint } : {}),
          }
        : undefined;
    connectViaVaultProxy(
      this.target,
      this.providerId,
      { hostname, port, protocol: "https:", servername },
      (error, socket) => {
        if (!callback) return;
        if (error || !socket) {
          callback(
            error ?? new Error("Vault proxy did not return a socket"),
            undefined as unknown as Duplex,
          );
        } else {
          callback(null, socket);
        }
      },
      hints,
    );
    return undefined;
  }
}

/**
 * Return a vault-routed node:https Agent when `headers` carry a registered vault placeholder,
 * or undefined so non-vault ws WebSocket connections stay untouched.
 */
export function vaultHttpsAgentForHeaders(headers: unknown): HttpsAgent | undefined {
  if (!hasRegisteredVaultPlaceholders()) return undefined;
  const route = lookupVaultPlaceholderRoute(headerValues(headers));
  if (!route) return undefined;
  return new VaultHttpsAgent(route.target, route.providerId);
}

interface InstalledGatewayState {
  originalFetch: typeof globalThis.fetch;
  wrappedFetch: typeof globalThis.fetch;
  originalWebSocket: typeof globalThis.WebSocket | undefined;
  wrappedWebSocket: typeof globalThis.WebSocket | undefined;
  handles: Set<VaultRuntimeHandle>;
}

let installed: InstalledGatewayState | undefined;

function installGlobalWrappers(): InstalledGatewayState {
  const originalFetch = globalThis.fetch;
  const originalWebSocket = globalThis.WebSocket;

  const wrappedFetch: typeof globalThis.fetch = async (input, init) => {
    if (!hasRegisteredVaultPlaceholders()) {
      return originalFetch(input, init);
    }
    const isRequest = input instanceof Request;
    const url = isRequest ? input.url : input instanceof URL ? input.toString() : String(input);
    const method = init?.method ?? (isRequest ? input.method : undefined);
    const rawHeaders = init?.headers ?? (isRequest ? input.headers : undefined);
    const requestEntries = headersToEntries(rawHeaders);
    const route = lookupVaultPlaceholderRoute(
      requestEntries
        ? requestEntries.map(([, value]) => value)
        : headerValues(init?.headers ?? (isRequest ? input.headers : undefined)),
    );
    if (!route) {
      return originalFetch(input, init);
    }

    const signal = init?.signal ?? (isRequest ? input.signal : undefined);
    const redirect = init?.redirect ?? (isRequest ? input.redirect : undefined);
    let rawBody: BodyInit | null | undefined = init?.body;
    if (rawBody === undefined && isRequest && input.body !== null) {
      rawBody = await input.arrayBuffer();
    }
    const { body, stripContentType } = await normalizeFetchBody(rawBody);
    let normalizedHeaders = requestEntries;
    if (stripContentType && normalizedHeaders) {
      normalizedHeaders = normalizedHeaders.filter(([key]) => key.toLowerCase() !== "content-type");
    }

    const pathHint = pathnameHint(url);
    const credentialHeaderHint = placeholderCredentialHeaderHint(requestEntries);
    const undiciInit: Record<string, unknown> = {
      dispatcher: undiciAgentFor(route.target, route.providerId, {
        ...(pathHint !== undefined ? { path: pathHint } : {}),
        method: (method ?? "GET").toUpperCase(),
        ...(credentialHeaderHint !== undefined ? { credentialHeader: credentialHeaderHint } : {}),
      }),
    };
    if (method !== undefined) undiciInit.method = method;
    if (normalizedHeaders !== undefined) undiciInit.headers = normalizedHeaders;
    if (body !== undefined && body !== null) undiciInit.body = body;
    if (signal !== undefined && signal !== null) undiciInit.signal = signal;
    if (redirect !== undefined) undiciInit.redirect = redirect;

    const response = await undiciFetch(url, undiciInit as Parameters<typeof undiciFetch>[1]);
    return response as unknown as Response;
  };

  let wrappedWebSocket: typeof globalThis.WebSocket | undefined;
  if (typeof originalWebSocket === "function") {
    class VaultWebSocket {
      static readonly CONNECTING = 0;
      static readonly OPEN = 1;
      static readonly CLOSING = 2;
      static readonly CLOSED = 3;

      constructor(url: string | URL, protocolsOrOptions?: unknown) {
        const opts =
          protocolsOrOptions &&
          typeof protocolsOrOptions === "object" &&
          !Array.isArray(protocolsOrOptions)
            ? (protocolsOrOptions as Record<string, unknown>)
            : undefined;
        const route =
          hasRegisteredVaultPlaceholders() && opts?.headers
            ? lookupVaultPlaceholderRoute(headerValues(opts.headers))
            : undefined;
        if (!route) {
          return new originalWebSocket(
            url as string,
            protocolsOrOptions as string | string[] | undefined,
          ) as unknown as VaultWebSocket;
        }
        const rest: Record<string, unknown> = { ...opts };
        delete rest.proxy;
        const wsEntries = headersToEntries(opts?.headers);
        const wsPath = pathnameHint(url);
        const wsHeader = placeholderCredentialHeaderHint(wsEntries);
        return new UndiciWebSocket(url, {
          ...rest,
          dispatcher: undiciAgentFor(route.target, route.providerId, {
            ...(wsPath !== undefined ? { path: wsPath } : {}),
            method: "GET",
            ...(wsHeader !== undefined ? { credentialHeader: wsHeader } : {}),
          }),
        } as ConstructorParameters<typeof UndiciWebSocket>[1]) as unknown as VaultWebSocket;
      }
    }
    wrappedWebSocket = VaultWebSocket as unknown as typeof globalThis.WebSocket;
    globalThis.WebSocket = wrappedWebSocket;
  }

  globalThis.fetch = wrappedFetch;

  return {
    originalFetch,
    wrappedFetch,
    originalWebSocket,
    wrappedWebSocket,
    handles: new Set(),
  };
}

export interface VaultChildGatewayConfig {
  paths: VaultPaths;
  expectedPeerUid?: number;
  testMode?: boolean;
  placeholders: Array<{ placeholder: string; providerId: string }>;
}

/**
 * Install the vault fetch/WebSocket gateway in a spawned child process (such as `pi mcp`)
 * from a pre-populated placeholder list. Only placeholder-bearing requests use the vault proxy;
 * all other requests stay on the runtime's original fetch/WebSocket untouched.
 */
export function installVaultChildGateway(config: VaultChildGatewayConfig): { uninstall(): void } {
  if (!installed) {
    installed = installGlobalWrappers();
  }
  const owner = {};
  const target: VaultProxyTarget = {
    paths: config.paths,
    ...(config.expectedPeerUid !== undefined ? { expectedPeerUid: config.expectedPeerUid } : {}),
    ...(config.testMode ? { testMode: true } : {}),
  };
  for (const entry of config.placeholders) {
    registerVaultPlaceholder(entry.placeholder, {
      target,
      providerId: entry.providerId,
      owner,
    });
  }
  const sentinel = { paths: config.paths } as unknown as VaultRuntimeHandle;
  installed.handles.add(sentinel);
  let removed = false;
  return {
    uninstall: () => {
      if (removed || !installed) return;
      removed = true;
      unregisterVaultPlaceholdersForOwner(owner);
      installed.handles.delete(sentinel);
      const stillActiveForPaths = [...installed.handles].some(
        (other) =>
          other.paths.mode === config.paths.mode &&
          other.paths.proxySocketPath === config.paths.proxySocketPath &&
          other.paths.caCertPath === config.paths.caCertPath,
      );
      if (!stillActiveForPaths) {
        destroyAgentsForPaths(config.paths);
      }
      if (installed.handles.size === 0) {
        const state = installed;
        installed = undefined;
        if (globalThis.fetch === state.wrappedFetch) {
          globalThis.fetch = state.originalFetch;
        }
        if (
          state.wrappedWebSocket &&
          state.originalWebSocket &&
          globalThis.WebSocket === state.wrappedWebSocket
        ) {
          globalThis.WebSocket = state.originalWebSocket;
        }
      }
    },
  };
}

/**
 * Route placeholder-bearing fetch and WebSocket requests through the broker proxy under both
 * Bun and Node. Non-placeholder traffic stays on the original globalThis.fetch / WebSocket.
 */
export function installVaultGateway(handle: VaultRuntimeHandle): { uninstall(): void } {
  if (!installed) {
    installed = installGlobalWrappers();
  }
  installed.handles.add(handle);
  handle.credentials.registerPlaceholdersWithTarget({
    paths: handle.paths,
    ...(handle.expectedPeerUid !== undefined ? { expectedPeerUid: handle.expectedPeerUid } : {}),
    ...(handle.testMode ? { testMode: true } : {}),
  });

  let removed = false;
  return {
    uninstall: () => {
      if (removed || !installed) return;
      removed = true;
      installed.handles.delete(handle);
      const stillActiveForPaths = [...installed.handles].some(
        (other) =>
          other.paths.mode === handle.paths.mode &&
          other.paths.proxySocketPath === handle.paths.proxySocketPath &&
          other.paths.caCertPath === handle.paths.caCertPath,
      );
      if (!stillActiveForPaths) {
        destroyAgentsForPaths(handle.paths);
        unregisterVaultPlaceholdersForPaths(handle.paths);
      }
      if (installed.handles.size === 0) {
        const state = installed;
        installed = undefined;
        if (globalThis.fetch === state.wrappedFetch) {
          globalThis.fetch = state.originalFetch;
        }
        if (
          state.wrappedWebSocket &&
          state.originalWebSocket &&
          globalThis.WebSocket === state.wrappedWebSocket
        ) {
          globalThis.WebSocket = state.originalWebSocket;
        }
      }
    },
  };
}
