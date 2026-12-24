/**
 * Phone tools: tools that live in the Oppi iPhone app, which durable sessions call as the built-in
 * MCP server `phone` (`mcp__phone__<tool>`). Design: `.internal/designs/2026-12-18-phone-tools.md`.
 * The relay to the phones is `phone-relay.ts`; here is what the Oppi server adds to it.
 *
 * - **Cache.** The last tool list per paired device is kept in `<data>/phone-tools.json`.
 *   `enabled: false` deletes the device's record, and unpairing too: the unpaired device's socket
 *   closes, and every read drops records of devices no longer paired. Sessions see the `phone` server
 *   only while a record exists, with the tools of the newest one, also while no phone is open.
 * - **Sessions.** `DurableMcp` opens the server per session over `sessionTransport`, an
 *   in-process MCP server that answers `initialize` and `tools/list` from the cache and forwards
 *   `tools/call` here with the caller (`params._meta["oppi/caller"]`) the session's tool call put
 *   in scope (`runAsPhoneCaller`). The server never decides by provider or model: it only passes
 *   who is calling along, and the phone's owner decides.
 * - **Local MCP clients.** With `experimental.localPhoneMcp`, a program of the owner's on this
 *   machine reaches the same tools through `oppi mcp phone`, which posts each JSON-RPC request to
 *   `POST /phone-tools/mcp` on the owner's local socket (`localRequest`; never the network
 *   listener). Its calls name a `local_client` caller with the label the client gave.
 */
import { AsyncLocalStorage } from "node:async_hooks";
import { mkdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";

import {
  LATEST_PROTOCOL_VERSION,
  McpConnectionClosedError,
  SUPPORTED_PROTOCOL_VERSIONS,
  type CallToolResult,
  type JsonRpcId,
  type JsonRpcMessage,
  type McpTransport,
  type McpTransportCloseListener,
  type McpTransportMessageListener,
} from "@earendil-works/pi-mcp";

import { isRecord } from "./shared/json-shape.js";
import { deviceLogRef, safeErrorMessage } from "./log-utils.js";
import { createLogger } from "./logger.js";
import {
  PhoneRelay,
  type PhoneMcpEvent,
  type PhoneToolsLink,
  type PhoneToolsPort,
} from "./shared/phone-relay.js";
import type { McpTool } from "./pi-mcp-internals.js";
import { writeFileAtomic } from "./storage/atomic-file.js";
import type { DeviceRecord, PhoneToolsCaller, PhoneToolsLocalClientCaller } from "./types.js";

const log = createLogger({ base: { component: "phone_tools" } });

/** The built-in server's name: its tools are `mcp__phone__<tool>`. */
export const PHONE_TOOLS_SERVER = "phone";
const STORE_FILE = "phone-tools.json";
const STORE_VERSION = 1;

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

export interface PhoneToolsStorage {
  getDataDir(): string;
  /** The server's paired-device records: a revoked or unknown device keeps no record. */
  listDevices(): ReadonlyArray<Pick<DeviceRecord, "id" | "revokedAt">>;
}

export class PhoneTools implements PhoneToolsPort {
  private readonly path: string;
  private readonly relay: PhoneRelay;
  private readonly records: Map<string, DeviceRecordEntry>;
  private readonly listeners = new Set<() => void>();

  constructor(
    private readonly storage: PhoneToolsStorage,
    version: string,
  ) {
    this.path = phoneToolsStorePath(storage.getDataDir());
    this.records = readStore(this.path);
    this.relay = new PhoneRelay({
      version,
      log: (level, event, deviceId, { error, ...context }) =>
        log[level](event, {
          deviceRef: deviceLogRef(deviceId),
          ...context,
          ...(error === undefined ? {} : { error: safeErrorMessage(error) }),
        }),
      onListed: (deviceId, tools, instructions) => {
        this.records.set(deviceId, {
          updatedAt: Date.now(),
          tools: tools as unknown as McpTool[],
          ...(instructions ? { instructions } : {}),
        });
        this.saved();
      },
      onDisabled: (deviceId) => {
        if (this.records.delete(deviceId)) this.saved();
      },
      // An unpaired device's socket closes: its record goes now.
      onClosed: () => void this.paired(),
    });
  }

  attach(deviceId: string, send: (event: PhoneMcpEvent) => boolean): PhoneToolsLink {
    return this.relay.attach(deviceId, send);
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

  /** Forward one `tools/call` to the active phone (`PhoneRelay.call`). */
  call(
    name: string,
    args: Record<string, unknown>,
    caller: PhoneToolsCaller,
    signal?: AbortSignal,
  ): Promise<CallToolResult> {
    return this.relay.call(name, args, caller, signal);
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
    this.relay.dispose();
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
