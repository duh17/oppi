/**
 * Phone tools: tools that live in the Oppi iPhone app, which durable sessions call as the built-in
 * MCP server `phone` (`mcp__phone__<tool>`). Design: `.internal/designs/2026-12-18-phone-tools.md`.
 *
 * - **Relay.** The phone is the MCP server and this server its client. A paired device's app-event
 *   socket says `phone_tools_provider { enabled, phase }` on open and on every change (the mux
 *   hands every device socket to `attach`; an owner socket never gets one). On `enabled: true` the
 *   socket gets one MCP session: Pi's `McpClient` over a transport whose messages are `phone_mcp`
 *   app events to that socket alone and `phone_mcp` client frames back. It initializes, lists the
 *   tools, and lists again on `notifications/tools/list_changed`. `enabled: false` or the socket
 *   closing ends it.
 * - **Cache.** The last tool list per paired device is kept in `<data>/phone-tools.json`.
 *   `enabled: false` deletes the device's record, and unpairing too: the unpaired device's socket
 *   closes, and every read drops records of devices no longer paired. Sessions see the `phone` server
 *   only while a record exists, with the tools of the newest one, also while no phone is open.
 * - **Active phone.** A call goes to the socket that is enabled, `active`, whose MCP session
 *   initialized, and that became active last. With none it fails at once with `phone_offline`. A
 *   phone that goes to the `background` or turns the switch off mid-call fails the call at once and
 *   is sent `notifications/cancelled`; a socket that closes fails it at once too. `inactive` (an
 *   iOS alert over Oppi, such as the calendar permission prompt the call itself raised) keeps the
 *   calls already running. 150 s without an answer is `timeout` (the phone's approval
 *   sheet expires at 120 s). Calls may overlap: the phone queues its sheets.
 * - **Results.** The phone's `CallToolResult` passes through unchanged. A failure the server
 *   makes is `isError` with `structuredContent: { error: { code, message } }` and the message as
 *   text, the shape the phone's own failures have.
 * - **Sessions.** `DurableMcp` opens the server per session over `sessionTransport`, an
 *   in-process MCP server that answers `initialize` and `tools/list` from the cache and forwards
 *   `tools/call` here with the caller (`params._meta["oppi/caller"]`) the session's tool call put
 *   in scope (`runAsPhoneCaller`). The server never decides by provider or model: it only passes
 *   who is calling along, and the phone's owner decides.
 * - **Local MCP clients.** With `experimental.localPhoneMcp`, a program of the owner's on this
 *   machine reaches the same tools through `oppi mcp phone`, which posts each JSON-RPC request to
 *   `POST /phone-tools/mcp` on the owner's local socket (`localRequest`; never the network
 *   listener). Its calls name a `local_client` caller with the label the client gave, and go only
 *   to a phone whose `phone_tools_provider` says `localClients: true`: an older app would take the
 *   call for a session's and let a session's Always Allow cover it.
 */
import { AsyncLocalStorage } from "node:async_hooks";
import { mkdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";

import {
  LATEST_PROTOCOL_VERSION,
  McpClient,
  McpConnectionClosedError,
  McpError,
  McpTimeoutError,
  SUPPORTED_PROTOCOL_VERSIONS,
  type CallToolResult,
  type JsonRpcId,
  type JsonRpcMessage,
  type McpTransport,
  type McpTransportCloseListener,
  type McpTransportErrorListener,
  type McpTransportMessageListener,
} from "@earendil-works/pi-mcp";

import { isRecord } from "./shared/json-shape.js";
import { deviceLogRef, safeErrorMessage } from "./log-utils.js";
import { createLogger } from "./logger.js";
import type { McpTool } from "./pi-mcp-internals.js";
import { writeFileAtomic } from "./storage/atomic-file.js";
import type {
  AppEventMessage,
  DeviceRecord,
  PhoneMcpClientFrame,
  PhoneToolsCaller,
  PhoneToolsError,
  PhoneToolsErrorCode,
  PhoneToolsLocalClientCaller,
  PhoneToolsPhase,
  PhoneToolsProviderFrame,
} from "./types.js";

const log = createLogger({ base: { component: "phone_tools" } });

/** The built-in server's name: its tools are `mcp__phone__<tool>`. */
export const PHONE_TOOLS_SERVER = "phone";
/** The server's bound on one forwarded call; the phone's approval sheet expires at 120 s. */
export const PHONE_CALL_TIMEOUT_MS = 150_000;
/** A `phone_mcp` client frame, and so a phone's answer, is at most this big. */
export const MAX_PHONE_MCP_FRAME_BYTES = 256 * 1024;
/** `initialize` and `tools/list` from a phone that just turned the switch on. */
const PHONE_CONNECT_TIMEOUT_MS = 30_000;
const PHONE_CALLER_META_KEY = "oppi/caller";
const STORE_FILE = "phone-tools.json";
const STORE_VERSION = 1;

const OFFLINE_TEXT = "No iPhone with phone tools is open. Open Oppi on the iPhone and try again.";
const LEFT_TEXT = "The iPhone left Oppi before it answered. Open Oppi on the iPhone and try again.";
const CLOSED_TEXT =
  "The iPhone disconnected before it answered. Open Oppi on the iPhone and try again.";
const TIMEOUT_TEXT = `The iPhone did not answer within ${PHONE_CALL_TIMEOUT_MS / 1000} seconds.`;
const TOO_LARGE_TEXT = `The iPhone's answer is larger than ${MAX_PHONE_MCP_FRAME_BYTES / 1024} KiB.`;
const NO_LOCAL_CLIENTS_TEXT =
  "This version of Oppi on the iPhone does not take calls from local MCP clients. Update Oppi on the iPhone and try again.";

export type PhoneMcpEvent = Extract<AppEventMessage, { type: "phone_mcp" }>;

/** A failed call as the session and the phone's own failures shape it. */
export function phoneToolsError(
  code: PhoneToolsErrorCode | "phone_error",
  message: string,
): CallToolResult {
  const structuredContent: PhoneToolsError = { error: { code, message } };
  return { content: [{ type: "text", text: message }], structuredContent, isError: true };
}

// ─── The cache ───

interface DeviceRecordEntry {
  updatedAt: number;
  tools: McpTool[];
  instructions?: string;
}

export function phoneToolsStorePath(dataDir: string): string {
  return join(dataDir, STORE_FILE);
}

function isTool(value: unknown): value is McpTool {
  return isRecord(value) && typeof value.name === "string" && isRecord(value.inputSchema);
}

function readStore(path: string): Map<string, DeviceRecordEntry> {
  const records = new Map<string, DeviceRecordEntry>();
  try {
    const parsed: unknown = JSON.parse(readFileSync(path, "utf8"));
    if (isRecord(parsed) && parsed.version === STORE_VERSION && isRecord(parsed.devices))
      for (const [deviceId, value] of Object.entries(parsed.devices))
        if (
          isRecord(value) &&
          typeof value.updatedAt === "number" &&
          Array.isArray(value.tools) &&
          value.tools.every(isTool) &&
          (value.instructions === undefined || typeof value.instructions === "string")
        )
          records.set(deviceId, value as unknown as DeviceRecordEntry);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT")
      log.warn("phone_tools.store_unreadable", { error: safeErrorMessage(error) });
  }
  return records;
}

function newest(records: ReadonlyMap<string, DeviceRecordEntry>): DeviceRecordEntry | undefined {
  let found: DeviceRecordEntry | undefined;
  for (const record of records.values())
    if (!found || record.updatedAt > found.updatedAt) found = record;
  return found;
}

/**
 * The tool names sessions would see now, read from the file, for a capability compile that runs
 * without the server's hub; undefined while no device has a record.
 */
export function cachedPhoneToolNames(dataDir: string): string[] | undefined {
  return newest(readStore(phoneToolsStorePath(dataDir)))?.tools.map((tool) => tool.name);
}

// ─── The caller ───

const callerScope = new AsyncLocalStorage<PhoneToolsCaller>();

/** Run a session's tool call with `caller` as the `oppi/caller` its forwarded `tools/call` carries. */
export function runAsPhoneCaller<T>(caller: PhoneToolsCaller, run: () => Promise<T>): Promise<T> {
  return callerScope.run(caller, run);
}

// ─── The relay to one phone ───

/** A transport whose messages are `phone_mcp` app events to one socket, and frames back. */
class PhoneSocketTransport implements McpTransport {
  private readonly messages = new Set<McpTransportMessageListener>();
  private readonly errors = new Set<McpTransportErrorListener>();
  private readonly closes = new Set<McpTransportCloseListener>();
  private closed = false;

  constructor(private readonly write: (message: JsonRpcMessage) => boolean) {}

  async start(): Promise<void> {
    if (this.closed) throw new McpConnectionClosedError();
  }

  async send(message: JsonRpcMessage): Promise<void> {
    if (this.closed || !this.write(message)) throw new McpConnectionClosedError();
  }

  deliver(message: JsonRpcMessage): void {
    if (this.closed) return;
    for (const listener of this.messages) listener(message);
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;
    for (const listener of this.closes) listener();
  }

  onMessage(listener: McpTransportMessageListener): () => void {
    this.messages.add(listener);
    return () => this.messages.delete(listener);
  }

  onError(listener: McpTransportErrorListener): () => void {
    this.errors.add(listener);
    return () => this.errors.delete(listener);
  }

  onClose(listener: McpTransportCloseListener): () => void {
    this.closes.add(listener);
    return () => this.closes.delete(listener);
  }
}

interface Relay {
  transport: PhoneSocketTransport;
  client: McpClient;
  /** Settles true once `initialize` answered, false when it failed. */
  ready: Promise<boolean>;
}

/** A forwarded call; `ended` says why the server gave up on it before the phone answered. */
interface PendingCall {
  ended?: "left" | "closed";
  controller: AbortController;
}

interface PhoneSocket {
  deviceId: string;
  send: (event: PhoneMcpEvent) => boolean;
  enabled: boolean;
  phase: PhoneToolsPhase;
  /** The app tells local MCP clients' calls apart (`PhoneToolsProviderFrame.localClients`). */
  localClients: boolean;
  /** Order in which sockets last became active; the highest is the active phone. */
  activeSeq: number;
  relay?: Relay;
  calls: Set<PendingCall>;
}

/** One device socket on the app-event stream, as the mux holds it. */
export interface PhoneToolsLink {
  /** A `phone_tools_provider` or `phone_mcp` frame read from the socket. */
  frame(record: Record<string, unknown>): void;
  /** Whether a frame over the stream's usual cap may be a `phone_mcp` frame for this socket. */
  readsLargeFrames(): boolean;
  /** A `phone_mcp` frame over `MAX_PHONE_MCP_FRAME_BYTES`: its request fails as too large. */
  oversized(record: Record<string, unknown>): void;
  /** The socket closed. */
  closed(): void;
}

/** What the app-event stream sees of phone tools. */
export interface PhoneToolsPort {
  attach(deviceId: string, send: (event: PhoneMcpEvent) => boolean): PhoneToolsLink;
}

export interface PhoneToolsStorage {
  getDataDir(): string;
  /** The server's paired-device records: a revoked or unknown device keeps no record. */
  listDevices(): ReadonlyArray<Pick<DeviceRecord, "id" | "revokedAt">>;
}

const PHASES = new Set<PhoneToolsPhase>(["active", "inactive", "background"]);

export class PhoneTools implements PhoneToolsPort {
  private readonly path: string;
  private readonly sockets = new Set<PhoneSocket>();
  private readonly records: Map<string, DeviceRecordEntry>;
  private readonly listeners = new Set<() => void>();
  private activeSeq = 0;

  constructor(
    private readonly storage: PhoneToolsStorage,
    private readonly version: string,
  ) {
    this.path = phoneToolsStorePath(storage.getDataDir());
    this.records = readStore(this.path);
  }

  attach(deviceId: string, send: (event: PhoneMcpEvent) => boolean): PhoneToolsLink {
    const socket: PhoneSocket = {
      deviceId,
      send,
      enabled: false,
      phase: "background",
      localClients: false,
      activeSeq: 0,
      calls: new Set(),
    };
    this.sockets.add(socket);
    return {
      frame: (record) => this.frame(socket, record),
      readsLargeFrames: () => socket.relay !== undefined,
      oversized: (record) => this.oversized(socket, record),
      closed: () => this.socketClosed(socket),
    };
  }

  // ─── Sessions ───

  /** Whether sessions get the `phone` server: some paired device has a record. */
  available(): boolean {
    return this.paired().size > 0;
  }

  /** The newest record's tools, as the phone listed them; none without a record. */
  tools(): McpTool[] {
    return newest(this.paired())?.tools ?? [];
  }

  instructions(): string | undefined {
    return newest(this.paired())?.instructions;
  }

  /** Called whenever `tools()` may have changed. */
  onToolsChanged(listener: () => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  /** One session's MCP connection to the `phone` server. */
  sessionTransport(sessionId: string): McpTransport {
    return new PhoneToolsSessionTransport(this, sessionId);
  }

  /**
   * Forward one `tools/call` to the active phone. Resolves with the phone's result as it sent it,
   * or with a `phoneToolsError`; rejects only when `signal` aborted it.
   */
  async call(
    name: string,
    args: Record<string, unknown>,
    caller: PhoneToolsCaller,
    signal?: AbortSignal,
  ): Promise<CallToolResult> {
    const socket = this.activePhone();
    if (!socket?.relay) return phoneToolsError("phone_offline", OFFLINE_TEXT);
    if ("kind" in caller && !socket.localClients)
      return phoneToolsError("phone_error", NO_LOCAL_CLIENTS_TEXT);
    const relay = socket.relay;
    const pending: PendingCall = { controller: new AbortController() };
    const onAbort = (): void => pending.controller.abort(signal?.reason);
    signal?.addEventListener("abort", onAbort, { once: true });
    socket.calls.add(pending);
    const startedAt = Date.now();
    try {
      if (!(await relay.ready))
        return this.ended(pending) ?? phoneToolsError("phone_offline", OFFLINE_TEXT);
      const result = await relay.client.request(
        "tools/call",
        { name, arguments: args, _meta: { [PHONE_CALLER_META_KEY]: caller } },
        { signal: pending.controller.signal, timeoutMs: PHONE_CALL_TIMEOUT_MS },
      );
      log.info("phone_tools.call", {
        tool: name,
        deviceRef: deviceLogRef(socket.deviceId),
        ...("kind" in caller ? { caller: caller.kind } : { sessionId: caller.sessionId }),
        durationMs: Date.now() - startedAt,
        isError: isRecord(result) && result.isError === true,
      });
      if (!isRecord(result) || !Array.isArray(result.content))
        return phoneToolsError("phone_error", "The iPhone sent an invalid tool result.");
      return result as unknown as CallToolResult;
    } catch (error) {
      const ended = this.ended(pending);
      if (ended) return ended;
      if (signal?.aborted) throw error;
      if (error instanceof McpTimeoutError) return phoneToolsError("timeout", TIMEOUT_TEXT);
      if (error instanceof McpConnectionClosedError)
        return phoneToolsError("phone_offline", CLOSED_TEXT);
      if (error instanceof McpError)
        return phoneToolsError(
          error.code === -32602 ? "invalid_args" : "phone_error",
          `The iPhone could not run ${name}: ${error.message}`,
        );
      throw error;
    } finally {
      signal?.removeEventListener("abort", onAbort);
      socket.calls.delete(pending);
    }
  }

  /**
   * One JSON-RPC message from a local MCP client (`POST /phone-tools/mcp`): the answer to a
   * request, or undefined for a notification. `initialize` and `tools/list` come from the cache as
   * a session's do; `tools/call` goes to the active phone as `caller`. The exchange is one request
   * at a time, so the server sends the client no notifications (`listChanged: false`).
   */
  async localRequest(
    message: unknown,
    caller: PhoneToolsLocalClientCaller,
    signal: AbortSignal,
  ): Promise<JsonRpcMessage | undefined> {
    if (!isRecord(message) || message.jsonrpc !== "2.0" || typeof message.method !== "string")
      return jsonRpcReply(null, { error: { code: -32600, message: "Invalid Request" } });
    const id = message.id;
    if (typeof id !== "string" && typeof id !== "number") return undefined;
    const params = isRecord(message.params) ? message.params : {};
    switch (message.method) {
      case "initialize":
        return jsonRpcReply(id, { result: initializeResult(this, params, false) });
      case "ping":
        return jsonRpcReply(id, { result: {} });
      case "tools/list":
        return jsonRpcReply(id, { result: { tools: this.tools() } });
      case "tools/call": {
        if (typeof params.name !== "string")
          return jsonRpcReply(id, { error: { code: -32602, message: "tools/call needs a name" } });
        const args = isRecord(params.arguments) ? params.arguments : {};
        return jsonRpcReply(id, { result: await this.call(params.name, args, caller, signal) });
      }
      default:
        return jsonRpcReply(id, { error: { code: -32601, message: "Method not found" } });
    }
  }

  private ended(pending: PendingCall): CallToolResult | undefined {
    if (pending.ended === "left") return phoneToolsError("phone_offline", LEFT_TEXT);
    if (pending.ended === "closed") return phoneToolsError("phone_offline", CLOSED_TEXT);
    return undefined;
  }

  /** Enabled, `active`, with a relay that did not fail to initialize, and the last to become so. */
  private activePhone(): PhoneSocket | undefined {
    let found: PhoneSocket | undefined;
    for (const socket of this.sockets)
      if (
        socket.enabled &&
        socket.phase === "active" &&
        socket.relay &&
        (!found || socket.activeSeq > found.activeSeq)
      )
        found = socket;
    return found;
  }

  // ─── Devices ───

  /** The records, after dropping those of devices no longer paired (unpaired, a token rotation). */
  private paired(): ReadonlyMap<string, DeviceRecordEntry> {
    if (!this.records.size) return this.records;
    const paired = new Set(
      this.storage
        .listDevices()
        .filter((device) => device.revokedAt === undefined)
        .map((device) => device.id),
    );
    let changed = false;
    for (const deviceId of [...this.records.keys()])
      if (!paired.has(deviceId)) changed = this.records.delete(deviceId) || changed;
    if (changed) this.saved();
    return this.records;
  }

  /** Close every relay; records stay. */
  dispose(): void {
    for (const socket of this.sockets) this.endRelay(socket, "closed");
    this.sockets.clear();
  }

  // ─── Sockets ───

  private frame(socket: PhoneSocket, record: Record<string, unknown>): void {
    if (record.type === "phone_mcp") {
      const { message } = record as Partial<PhoneMcpClientFrame>;
      if (isRecord(message)) socket.relay?.transport.deliver(message as unknown as JsonRpcMessage);
      return;
    }
    const { type, enabled, phase, localClients } = record as Partial<PhoneToolsProviderFrame>;
    if (
      type !== "phone_tools_provider" ||
      typeof enabled !== "boolean" ||
      phase === undefined ||
      !PHASES.has(phase)
    )
      return;
    const wasActive = socket.enabled && socket.phase === "active";
    socket.enabled = enabled;
    socket.phase = phase;
    socket.localClients = localClients === true;
    const active = socket.enabled && socket.phase === "active";
    if (active && !wasActive) socket.activeSeq = ++this.activeSeq;
    // `inactive` is often the phone's own alert (calendar access) over a call it is running.
    if (!socket.enabled || socket.phase === "background")
      for (const pending of socket.calls) {
        pending.ended ??= "left";
        // Aborting sends the phone `notifications/cancelled`: the socket is still open.
        pending.controller.abort();
      }
    if (socket.enabled && !socket.relay) this.startRelay(socket);
    else if (!socket.enabled) {
      this.endRelay(socket, "left");
      if (this.records.delete(socket.deviceId)) this.saved();
    }
  }

  private oversized(socket: PhoneSocket, record: Record<string, unknown>): void {
    const message = record.message;
    if (record.type !== "phone_mcp" || !isRecord(message)) return;
    const id = message.id;
    log.warn("phone_tools.frame_too_large", { deviceRef: deviceLogRef(socket.deviceId) });
    if ((typeof id !== "string" && typeof id !== "number") || "method" in message) return;
    // The request it answers resolves with a failure instead of waiting out its clock.
    socket.relay?.transport.deliver({
      jsonrpc: "2.0",
      id,
      result: phoneToolsError("phone_error", TOO_LARGE_TEXT),
    } as unknown as JsonRpcMessage);
  }

  private socketClosed(socket: PhoneSocket): void {
    this.sockets.delete(socket);
    this.endRelay(socket, "closed");
    // An unpaired device's socket closes: its record goes now.
    this.paired();
  }

  private startRelay(socket: PhoneSocket): void {
    const transport = new PhoneSocketTransport((message) =>
      socket.send({
        type: "phone_mcp",
        emittedAt: Date.now(),
        message: message as unknown as Record<string, unknown>,
      }),
    );
    const client = new McpClient({
      name: "oppi",
      version: this.version,
      requestTimeoutMs: PHONE_CALL_TIMEOUT_MS,
      connectTimeoutMs: PHONE_CONNECT_TIMEOUT_MS,
    });
    const relay: Relay = { transport, client, ready: Promise.resolve(false) };
    socket.relay = relay;
    client.onNotification("notifications/tools/list_changed", () => {
      void this.listTools(socket, relay);
    });
    relay.ready = client.connect(transport).then(
      async () => {
        await this.listTools(socket, relay);
        return true;
      },
      (error: unknown) => {
        log.warn("phone_tools.connect_failed", {
          deviceRef: deviceLogRef(socket.deviceId),
          error: safeErrorMessage(error),
        });
        // Never the active phone; its next `phone_tools_provider` frame starts a new session.
        if (socket.relay === relay) socket.relay = undefined;
        void client.close().catch(() => undefined);
        return false;
      },
    );
  }

  private async listTools(socket: PhoneSocket, relay: Relay): Promise<void> {
    try {
      const tools = (await relay.client.listTools({
        timeoutMs: PHONE_CONNECT_TIMEOUT_MS,
      })) as unknown as McpTool[];
      // A switch-off or close while listing leaves no record behind.
      if (socket.relay !== relay || !socket.enabled) return;
      const instructions = relay.client.instructions;
      this.records.set(socket.deviceId, {
        updatedAt: Date.now(),
        tools,
        ...(instructions ? { instructions } : {}),
      });
      this.saved();
      log.info("phone_tools.listed", {
        deviceRef: deviceLogRef(socket.deviceId),
        tools: tools.length,
      });
    } catch (error) {
      log.warn("phone_tools.list_failed", {
        deviceRef: deviceLogRef(socket.deviceId),
        error: safeErrorMessage(error),
      });
    }
  }

  private endRelay(socket: PhoneSocket, why: "left" | "closed"): void {
    const relay = socket.relay;
    if (!relay) return;
    socket.relay = undefined;
    // Closing rejects every request in flight at once; each call reads why.
    for (const pending of socket.calls) pending.ended ??= why;
    void relay.client.close().catch(() => undefined);
  }

  private saved(): void {
    try {
      mkdirSync(dirname(this.path), { recursive: true, mode: 0o700 });
      writeFileAtomic(
        this.path,
        `${JSON.stringify({ version: STORE_VERSION, devices: Object.fromEntries(this.records) })}\n`,
        { durable: false },
      );
    } catch (error) {
      log.warn("phone_tools.store_write_failed", { error: safeErrorMessage(error) });
    }
    for (const listener of this.listeners) listener();
  }
}

// ─── One session's view of the `phone` server ───

type Reply = { result: unknown } | { error: { code: number; message: string } };

function jsonRpcReply(id: JsonRpcId | null, reply: Reply): JsonRpcMessage {
  return { jsonrpc: "2.0", id, ...reply } as JsonRpcMessage;
}

/** The `initialize` answer of the `phone` server, as a session or a local client sees it. */
function initializeResult(
  hub: PhoneTools,
  params: Record<string, unknown>,
  listChanged: boolean,
): Record<string, unknown> {
  const asked = params.protocolVersion;
  const instructions = hub.instructions();
  return {
    protocolVersion: SUPPORTED_PROTOCOL_VERSIONS.includes(asked as never)
      ? asked
      : LATEST_PROTOCOL_VERSION,
    capabilities: { tools: { listChanged } },
    serverInfo: { name: "oppi-phone", version: "1" },
    ...(instructions ? { instructions } : {}),
  };
}

/**
 * An in-process MCP server for one session: `initialize` and `tools/list` from the cache,
 * `tools/call` forwarded to the active phone with the caller in scope, and
 * `notifications/tools/list_changed` when the cache changes.
 */
class PhoneToolsSessionTransport implements McpTransport {
  private readonly messages = new Set<McpTransportMessageListener>();
  private readonly closes = new Set<McpTransportCloseListener>();
  private readonly calls = new Map<JsonRpcId, AbortController>();
  private unsubscribe?: () => void;
  private closed = false;

  constructor(
    private readonly hub: PhoneTools,
    private readonly sessionId: string,
  ) {}

  async start(): Promise<void> {
    if (this.closed) throw new McpConnectionClosedError();
    this.unsubscribe = this.hub.onToolsChanged(() =>
      this.emit({ jsonrpc: "2.0", method: "notifications/tools/list_changed" }),
    );
  }

  async send(message: JsonRpcMessage): Promise<void> {
    if (this.closed) throw new McpConnectionClosedError();
    if (!("method" in message)) return;
    const id = "id" in message ? message.id : undefined;
    const params = isRecord(message.params) ? message.params : {};
    switch (message.method) {
      case "initialize":
        this.answer(id, { result: initializeResult(this.hub, params, true) });
        return;
      case "ping":
        this.answer(id, { result: {} });
        return;
      case "tools/list":
        this.answer(id, { result: { tools: this.hub.tools() } });
        return;
      case "tools/call":
        this.forward(id, params);
        return;
      case "notifications/cancelled": {
        const requestId = params.requestId;
        if (typeof requestId === "string" || typeof requestId === "number")
          this.calls.get(requestId)?.abort();
        return;
      }
      default:
        if (!message.method.startsWith("notifications/"))
          this.answer(id, { error: { code: -32601, message: "Method not found" } });
    }
  }

  private forward(id: JsonRpcId | undefined, params: Record<string, unknown>): void {
    if (id === undefined || typeof params.name !== "string") {
      this.answer(id, { error: { code: -32602, message: "tools/call needs a name" } });
      return;
    }
    const controller = new AbortController();
    this.calls.set(id, controller);
    // The session's tool call set this scope around Pi's client, whose `send` runs inside it.
    const caller = callerScope.getStore() ?? { sessionId: this.sessionId };
    const args = isRecord(params.arguments) ? params.arguments : {};
    this.hub
      .call(params.name, args, caller, controller.signal)
      .then(
        (result) => this.answer(id, { result }),
        // Cancelled by the session: the client stopped waiting for an answer.
        () => undefined,
      )
      .finally(() => this.calls.delete(id));
  }

  private answer(id: JsonRpcId | undefined, reply: Reply): void {
    if (id === undefined) return;
    this.emit(jsonRpcReply(id, reply));
  }

  private emit(message: JsonRpcMessage): void {
    queueMicrotask(() => {
      if (this.closed) return;
      for (const listener of this.messages) listener(message);
    });
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;
    this.unsubscribe?.();
    for (const controller of this.calls.values()) controller.abort();
    this.calls.clear();
    for (const listener of this.closes) listener();
  }

  onMessage(listener: McpTransportMessageListener): () => void {
    this.messages.add(listener);
    return () => this.messages.delete(listener);
  }

  onError(): () => void {
    return () => undefined;
  }

  onClose(listener: McpTransportCloseListener): () => void {
    this.closes.add(listener);
    return () => this.closes.delete(listener);
  }
}
