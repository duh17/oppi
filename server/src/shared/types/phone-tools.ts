// ─── Phone tools (v1, `protocol/phone-tools.json`) ───
//
// Tools that live in the Oppi iPhone app and durable sessions call as the built-in MCP server
// `phone` (`mcp__phone__<tool>`). The phone is the MCP server and the Oppi server its client: the
// JSON-RPC messages ride the phone's app-event socket (`phone-tools.ts`). The server advertises
// `capabilities.phoneTools: { version: 1 }`; an app talks to no other server.

export type PhoneToolsPhase = "active" | "inactive" | "background";

/**
 * `phone_tools_provider`, a client frame on `/app/events/stream`: whether this app serves phone
 * tools now. Sent when the socket opens and on every change (the experiment switch, the app's
 * phase); the last frame wins and a closed socket withdraws it. Read only from a socket a paired
 * device opened.
 */
export interface PhoneToolsProviderFrame {
  type: "phone_tools_provider";
  enabled: boolean;
  phase: PhoneToolsPhase;
  /**
   * The app tells a local MCP client's call (`PhoneToolsLocalClientCaller`) apart from a session's:
   * it names it so and keeps its Always Allow apart. The server sends such a call to no phone that
   * leaves this out, since that app would take it for a session's.
   */
  localClients?: boolean;
}

/**
 * One JSON-RPC 2.0 message object (request, response or notification), opaque to the wire.
 * Server → phone as the app event `phone_mcp` (to that one socket, never broadcast); phone →
 * server as this client frame.
 */
export interface PhoneMcpClientFrame {
  type: "phone_mcp";
  message: Record<string, unknown>;
}

/**
 * `params._meta["oppi/caller"]` of every `tools/call` the server forwards: who is calling, read
 * when the call starts. The server only passes these along: the phone shows them and its owner
 * decides.
 */
export type PhoneToolsCaller = PhoneToolsSessionCaller | PhoneToolsLocalClientCaller;

/** One of the server's sessions. Names are the server's own records. */
export interface PhoneToolsSessionCaller {
  sessionId: string;
  sessionName?: string;
  workspaceId?: string;
  workspaceName?: string;
  /** The saved Agent's name. */
  agent?: string;
  /** The model that made the call. */
  model?: { provider: string; id: string };
}

/**
 * A program of the owner's on the server's machine that reached the tools as an MCP client over
 * the owner's local socket (`oppi mcp phone`), not an Oppi session.
 */
export interface PhoneToolsLocalClientCaller {
  kind: "local_client";
  /** The label the client gave itself (`oppi mcp phone --client`), unverified: one line, at most 80 characters. */
  client?: string;
}

/**
 * `structuredContent` of a failed phone tool call (`isError: true`), with `message` as its text.
 * `phone_offline` and `timeout` are the server's; the phone sends `not_approved`,
 * `permission_denied` and `invalid_args`. A code this list lacks is passed through as sent.
 */
export type PhoneToolsErrorCode =
  "phone_offline" | "timeout" | "not_approved" | "permission_denied" | "invalid_args";

export interface PhoneToolsError {
  error: { code: PhoneToolsErrorCode | (string & {}); message: string };
}
