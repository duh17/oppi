import { join } from "node:path";

import { PHONE_TOOL_ICONS } from "../src/shared/mobile-renderer-display.js";
import { phoneToolsError } from "../src/shared/phone-relay.js";
import type { PhoneMcpClientFrame, PhoneToolsProviderFrame } from "../src/types.js";
import { PHONE_TOOLS_APP_EVENTS, PROTOCOL_DIR } from "./protocol-fixtures.js";

/**
 * `protocol/phone-tools.json`, v1: phone tools' wire shapes.
 *
 * - `capability`: `capabilities.phoneTools` of `/server/info`.
 * - `provider`: the `phone_tools_provider` frame an app sends on its app-event stream.
 * - `events`: `phone_mcp`, as in `app-event-messages.json`: forwarded `tools/call`s with their
 *   `oppi/caller`, a session's and a local MCP client's.
 * - `clientFrames`: the phone's `phone_mcp` frames: a `tools/list` answer (each tool with its
 *   `inputSchema`, `outputSchema` and annotations) and `tools/call` answers, a structured result
 *   and a refusal.
 * - `errors`: the `CallToolResult` of every typed failure; `phone_offline` and `timeout` are the
 *   server's own (`phoneToolsError`), the rest the phone's.
 * - `icons`: the SF Symbol the server names in each phone tool's `ToolDisplay.icon`, which the
 *   app's `PhoneTool.symbol` must match.
 *
 * Only this serializer defines the bytes. `phone-tools-fixtures.test.ts` rebuilds it in memory
 * and compares against the committed file; `npm run protocol:fixtures:update` writes it.
 */
export const PHONE_TOOLS_SNAPSHOT_FILE = join(PROTOCOL_DIR, "phone-tools.json");

export const PHONE_PROVIDER_FRAME = {
  type: "phone_tools_provider",
  enabled: true,
  phase: "active",
  localClients: true,
} as const satisfies PhoneToolsProviderFrame;

const EVENT_SCHEMA = {
  type: "object",
  properties: {
    id: { type: "string" },
    calendar: { type: "string" },
    title: { type: "string" },
    start: { type: "string", format: "date-time" },
    end: { type: "string", format: "date-time" },
    allDay: { type: "boolean" },
    location: { type: "string" },
  },
  required: ["id", "calendar", "title", "start", "end", "allDay"],
};

/** The tools a phone lists: what the server caches and sessions see, unchanged. */
export const PHONE_TOOLS = [
  {
    name: "calendar_events",
    description: "Events in the iPhone's calendars between two times.",
    inputSchema: {
      type: "object",
      properties: {
        from: { type: "string", format: "date-time" },
        to: { type: "string", format: "date-time" },
        calendars: { type: "array", items: { type: "string" } },
      },
      required: ["from", "to"],
    },
    outputSchema: {
      type: "object",
      properties: { events: { type: "array", items: EVENT_SCHEMA } },
      required: ["events"],
    },
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true },
  },
  {
    name: "calendar_create_event",
    description: "Add an event to one of the iPhone's calendars, after the owner approves it.",
    inputSchema: {
      type: "object",
      properties: {
        calendar: { type: "string" },
        title: { type: "string" },
        start: { type: "string", format: "date-time" },
        end: { type: "string", format: "date-time" },
        idempotencyKey: {
          type: "string",
          description: "The same key never adds a second event.",
        },
      },
      required: ["title", "start", "end"],
    },
    outputSchema: {
      type: "object",
      properties: { event: EVENT_SCHEMA },
      required: ["event"],
    },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true },
  },
];

/** A `calendar_events` answer: typed JSON for scripts, a short summary for the model. */
export const PHONE_EVENTS_RESULT = {
  content: [{ type: "text", text: "2 events between Dec 18 and Dec 25." }],
  structuredContent: {
    events: [
      {
        id: "E1",
        calendar: "Home",
        title: "Long run",
        start: "2026-12-20T08:00:00Z",
        end: "2026-12-20T10:00:00Z",
        allDay: false,
      },
      {
        id: "E2",
        calendar: "Work",
        title: "Planning",
        start: "2026-12-22T15:00:00Z",
        end: "2026-12-22T16:00:00Z",
        allDay: false,
        location: "Room 4",
      },
    ],
  },
};

const PHONE_ERRORS = {
  phone_offline: phoneToolsError(
    "phone_offline",
    "No iPhone with phone tools is open. Open Oppi on the iPhone and try again.",
  ),
  timeout: phoneToolsError("timeout", "The iPhone did not answer within 150 seconds."),
  not_approved: phoneToolsError("not_approved", "The owner did not approve this request."),
  permission_denied: phoneToolsError(
    "permission_denied",
    "Oppi has no access to Calendars on this iPhone.",
  ),
  invalid_args: phoneToolsError("invalid_args", "`to` is before `from`."),
};

const CLIENT_FRAMES = {
  tools_list: {
    type: "phone_mcp",
    message: { jsonrpc: "2.0", id: 2, result: { tools: PHONE_TOOLS } },
  },
  tools_call_result: {
    type: "phone_mcp",
    message: { jsonrpc: "2.0", id: 3, result: PHONE_EVENTS_RESULT },
  },
  tools_call_not_approved: {
    type: "phone_mcp",
    message: { jsonrpc: "2.0", id: 3, result: PHONE_ERRORS.not_approved },
  },
} satisfies Record<string, PhoneMcpClientFrame>;

export function buildPhoneToolsFixture(): Record<string, unknown> {
  return {
    _meta: {
      description:
        "Phone tools (v1). capability: capabilities.phoneTools of /server/info. provider: the `phone_tools_provider` frame on /app/events/stream (localClients: the app tells local MCP clients' calls apart). events: phone_mcp, one JSON-RPC message from the server's MCP client, sent to one phone's socket only (a forwarded tools/call with params._meta[\"oppi/caller\"], a session's or a local MCP client's, kind local_client). clientFrames: the phone's phone_mcp frames (a tools/list answer with inputSchema, outputSchema and annotations; tools/call answers). errors: the CallToolResult of each typed failure (isError, structuredContent.error.code and .message, the message as text). icons: the SF Symbol the server names in each phone tool's display.icon, equal to the app's PhoneTool.symbol. Built by server/tests/phone-tools-fixtures.ts; server/tests/phone-tools-fixtures.test.ts fails when the committed bytes differ.",
      source:
        "server/src/phone-tools.ts, server/src/shared/types/phone-tools.ts, server/src/shared/mobile-renderer-display.ts",
    },
    capability: { version: 1 },
    provider: PHONE_PROVIDER_FRAME,
    events: PHONE_TOOLS_APP_EVENTS,
    clientFrames: CLIENT_FRAMES,
    errors: PHONE_ERRORS,
    icons: PHONE_TOOL_ICONS,
  };
}

export function serializePhoneToolsFixture(): string {
  return JSON.stringify(buildPhoneToolsFixture(), null, 2) + "\n";
}
