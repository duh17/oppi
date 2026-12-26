// MCP Apps: the app as host of the views MCP servers have for their tools (SEP-1865, `io.modelcontextprotocol/ui`,
// 2026-01-26). The wire is thin: a tool result says which of its calls have a view, and the view's own requests go through
// as the protocol's. Everything between the app and the page (`ui/*`) is the app's. Only Pi Roam's Oppi plugin serves it yet.

/**
 * `capabilities["io.modelcontextprotocol/ui"]`, by the protocol's own name. Absent: no views from this server.
 *
 * @public
 */
export interface McpAppsCapability {
  /** Of the protocol. */
  version: string;
  mimeTypes: string[];
  /** The host keeps a view's state (`ui/set-view-state`, of the protocol's draft). Absent: it doesn't. */
  viewState?: { maxBytes: number };
}

/** One call whose tool has a view (`ConversationToolResultView.apps`). */
export interface McpAppRef {
  /** Names the call in this chat, and nothing else; safe in a path. */
  id: string;
  /**
   * `id` stays the same while the person's settings name the same server at the same address: what a person allowed is kept
   * by it. `name` is only what the settings call it, and anybody who writes there can choose it; `host` is of its address,
   * with a port where it has one, for the person to know it by.
   */
  server: { id: string; name: string; host: string };
  /** The tool's name at its server. */
  tool: string;
  /** `ui://…`, the page of the view. */
  resourceUri: string;
}

/**
 * `GET /sessions/{id}/mcp-apps/{app}`: what a view starts from. 404: no such view for this person, whatever the reason.
 *
 * @public
 */
export interface McpAppOpened {
  server: McpAppRef["server"];
  /** The tool as its server lists it, `_meta` included, for `hostContext.toolInfo`. */
  tool: Record<string, unknown>;
  /** For `ui/notifications/tool-input`. */
  arguments: Record<string, unknown>;
  /** The `CallToolResult`, for `ui/notifications/tool-result`. Pi Roam's has no `_meta`. */
  result: Record<string, unknown>;
  /** What the view had kept last for this person, or null. */
  viewState: Record<string, unknown> | null;
  /**
   * Whether the view may ask for anything but its page: only for who may write in the chat, and in none that is archived.
   * False: the app offers the view no server tools or resources, and its state only to read.
   */
  mayAsk: boolean;
}

/**
 * The body of `POST /sessions/{id}/mcp-apps/{app}/mcp`: `resources/read`, `tools/call`, or `ui/set-view-state` where the
 * capability has `viewState`. The host passes the first two on to the view's own MCP server, a tool only when it is for
 * views and reads only, and only where `mayAsk`. Of the view's own page it answers `contents` with exactly one entry, the
 * one it checked. -32000 has words for the person. Any other method is -32601.
 *
 * @public
 */
export interface McpAppRequest {
  jsonrpc: "2.0";
  id: number | string;
  method: string;
  params?: Record<string, unknown>;
}

/**
 * Its answer: HTTP 200, also with an error, or 429 with one when a view asks for too much (30 a minute and 2 at once,
 * beside its page, which has 10 a minute).
 *
 * @public
 */
export type McpAppAnswer =
  | { jsonrpc: "2.0"; id: number | string | null; result: Record<string, unknown> }
  | { jsonrpc: "2.0"; id: number | string | null; error: { code: number; message: string } };
