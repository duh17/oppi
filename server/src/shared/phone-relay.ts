/**
 * The relay to the phones' tools: what is the same for every server a phone's tools are asked by. The Oppi server uses
 * it through `PhoneTools` (`phone-tools.ts`), the Pi Roam plugin through `pi-extensions/oppi-roam/core/entry.ts`, with
 * one relay for each person.
 *
 * - **Relay.** The phone is the MCP server and this process its client. A paired device's app-event
 *   socket says `phone_tools_provider { enabled, phase }` on open and on every change. On `enabled: true` the
 *   socket gets one MCP session: Pi's `McpClient` over a transport whose messages are `phone_mcp`
 *   app events to that socket alone and `phone_mcp` client frames back. It initializes, lists the
 *   tools, and lists again on `notifications/tools/list_changed`. `enabled: false` or the socket
 *   closing ends it.
 * - **Active phone.** A call goes to the socket that is enabled, `active`, whose MCP session
 *   initialized, and that became active last. With none it fails at once with `phone_offline`. A
 *   phone that goes to the `background` or turns the switch off mid-call fails the call at once and
 *   is sent `notifications/cancelled`; a socket that closes fails it at once too. `inactive` (an
 *   iOS alert over Oppi, such as the calendar permission prompt the call itself raised) keeps the
 *   calls already running. 150 s without an answer is `timeout` (the phone's approval
 *   sheet expires at 120 s). Calls may overlap: the phone queues its sheets.
 * - **Results.** The phone's `CallToolResult` passes through unchanged. A failure the relay
 *   makes is `isError` with `structuredContent: { error: { code, message } }` and the message as
 *   text, the shape the phone's own failures have.
 * - **Caller.** The relay never decides by who calls: it only passes the caller along
 *   (`params._meta["oppi/caller"]`), and the phone's owner decides. A `local_client` caller goes only
 *   to a phone whose `phone_tools_provider` says `localClients: true`: an older app would take the
 *   call for a session's and let a session's Always Allow cover it.
 */
import {
  McpClient,
  McpConnectionClosedError,
  McpError,
  McpTimeoutError,
  type CallToolResult,
  type JsonRpcMessage,
  type McpTransport,
  type McpTransportCloseListener,
  type McpTransportErrorListener,
  type McpTransportMessageListener,
} from "@earendil-works/pi-mcp";

import { isRecord } from "./json-shape.js";
import type {
  PhoneMcpClientFrame,
  PhoneToolsCaller,
  PhoneToolsError,
  PhoneToolsErrorCode,
  PhoneToolsPhase,
  PhoneToolsProviderFrame,
} from "./types/phone-tools.js";

/** The relay's bound on one forwarded call; the phone's approval sheet expires at 120 s. */
export const PHONE_CALL_TIMEOUT_MS = 150_000;
/** A `phone_mcp` client frame, and so a phone's answer, is at most this big. */
const MAX_PHONE_MCP_FRAME_BYTES = 256 * 1024;
/** `initialize` and `tools/list` from a phone that just turned the switch on. */
const PHONE_CONNECT_TIMEOUT_MS = 30_000;
const PHONE_CALLER_META_KEY = "oppi/caller";
const MAX_CLIENT_LABEL_CHARACTERS = 80;

const OFFLINE_TEXT = "No iPhone with phone tools is open. Open Oppi on the iPhone and try again.";
const LEFT_TEXT = "The iPhone left Oppi before it answered. Open Oppi on the iPhone and try again.";
const CLOSED_TEXT =
  "The iPhone disconnected before it answered. Open Oppi on the iPhone and try again.";
const TIMEOUT_TEXT = `The iPhone did not answer within ${PHONE_CALL_TIMEOUT_MS / 1000} seconds.`;
const TOO_LARGE_TEXT = `The iPhone's answer is larger than ${MAX_PHONE_MCP_FRAME_BYTES / 1024} KiB.`;
const NO_LOCAL_CLIENTS_TEXT =
  "This version of Oppi on the iPhone does not take calls from local MCP clients. Update Oppi on the iPhone and try again.";

/** The app event that carries one JSON-RPC message to one phone (`AppEventMessage`'s `phone_mcp`). */
export interface PhoneMcpEvent {
  type: "phone_mcp";
  emittedAt: number;
  message: Record<string, unknown>;
}

/** The tools as the phone listed them. */
type ListedTools = Awaited<ReturnType<McpClient["listTools"]>>;

/** A failed call as the session and the phone's own failures shape it. */
export function phoneToolsError(
  code: PhoneToolsErrorCode | "phone_error",
  message: string,
): CallToolResult {
  const structuredContent: PhoneToolsError = { error: { code, message } };
  return { content: [{ type: "text", text: message }], structuredContent, isError: true };
}

/**
 * A `local_client` caller's label, as the phone's sheet may show it: one line without
 * control or format characters, at most 80 characters; none when nothing is left.
 */
export function localClientLabel(raw: string | null): string | undefined {
  if (!raw) return undefined;
  const line = raw
    .replace(/[\p{Cc}\p{Cf}]/gu, " ")
    .replace(/\s+/g, " ")
    .trim();
  if (!line) return undefined;
  const characters = [...line];
  return characters.length > MAX_CLIENT_LABEL_CHARACTERS
    ? `${characters.slice(0, MAX_CLIENT_LABEL_CHARACTERS - 1).join("")}…`
    : line;
}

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

/** A forwarded call; `ended` says why the relay gave up on it before the phone answered. */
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

/** One device socket on the app-event stream, as whoever holds the stream sees it. */
export interface PhoneToolsLink {
  /**
   * A `phone_tools_provider` or `phone_mcp` frame read from the socket, `bytes` long. A `phone_mcp`
   * frame over `MAX_PHONE_MCP_FRAME_BYTES` is not read: its request fails as too large.
   */
  frame(record: Record<string, unknown>, bytes?: number): void;
  /** Whether a frame over the stream's usual cap may be a `phone_mcp` frame for this socket. */
  readsLargeFrames(): boolean;
  /** The socket closed. */
  closed(): void;
}

/** What the app-event stream sees of phone tools. */
export interface PhoneToolsPort {
  attach(deviceId: string, send: (event: PhoneMcpEvent) => boolean): PhoneToolsLink;
}

export interface PhoneRelayOptions {
  /** This side's version, as its MCP client says it to the phone. */
  version: string;
  /** Device ids and errors come whole: the log's owner shortens the one and redacts the other. */
  log: (
    level: "info" | "warn",
    event: string,
    deviceId: string,
    context: Record<string, unknown>,
  ) => void;
  /** The phone listed its tools, for the first time or again. */
  onListed?: (deviceId: string, tools: ListedTools, instructions: string | undefined) => void;
  /** The phone's switch is off. */
  onDisabled?: (deviceId: string) => void;
  /** One of the phone's sockets closed. */
  onClosed?: () => void;
}

const PHASES = new Set<PhoneToolsPhase>(["active", "inactive", "background"]);

export class PhoneRelay implements PhoneToolsPort {
  private readonly sockets = new Set<PhoneSocket>();
  private activeSeq = 0;

  constructor(private readonly options: PhoneRelayOptions) {}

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
      frame: (record, bytes = 0) =>
        bytes > MAX_PHONE_MCP_FRAME_BYTES
          ? this.oversized(socket, record)
          : this.frame(socket, record),
      readsLargeFrames: () => socket.relay !== undefined,
      closed: () => this.socketClosed(socket),
    };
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
      this.options.log("info", "phone_tools.call", socket.deviceId, {
        tool: name,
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

  /** Close every phone's MCP session. */
  dispose(): void {
    for (const socket of this.sockets) this.endRelay(socket, "closed");
    this.sockets.clear();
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
      this.options.onDisabled?.(socket.deviceId);
    }
  }

  private oversized(socket: PhoneSocket, record: Record<string, unknown>): void {
    const message = record.message;
    if (record.type !== "phone_mcp" || !isRecord(message)) return;
    const id = message.id;
    this.options.log("warn", "phone_tools.frame_too_large", socket.deviceId, {});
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
    this.options.onClosed?.();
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
      version: this.options.version,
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
        this.options.log("warn", "phone_tools.connect_failed", socket.deviceId, { error });
        // Never the active phone; its next `phone_tools_provider` frame starts a new session.
        if (socket.relay === relay) socket.relay = undefined;
        void client.close().catch(() => undefined);
        return false;
      },
    );
  }

  private async listTools(socket: PhoneSocket, relay: Relay): Promise<void> {
    try {
      const tools = await relay.client.listTools({ timeoutMs: PHONE_CONNECT_TIMEOUT_MS });
      // A switch-off or close while listing leaves no record behind.
      if (socket.relay !== relay || !socket.enabled) return;
      this.options.onListed?.(socket.deviceId, tools, relay.client.instructions);
      this.options.log("info", "phone_tools.listed", socket.deviceId, { tools: tools.length });
    } catch (error) {
      this.options.log("warn", "phone_tools.list_failed", socket.deviceId, { error });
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
}
