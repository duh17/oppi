import resolvePath from "node:path";

import type {
  McpAppAnswer,
  McpAppOpened,
  McpAppRef,
  McpAppRequest,
  McpAppsCapability,
} from "../src/types.js";
import { PROTOCOL_DIR } from "./protocol-fixtures.js";

/**
 * `protocol/mcp-apps.json`: what goes between the app and a host for the views of MCP servers' tools, from a made-up
 * server. `mcp-apps-fixtures.test.ts` compares the committed bytes, and Apple `McpAppContractTests` decodes them. A chat with
 * a view is `server.older_mcp_apps` in `conversation-stream.json`.
 */
export const MCP_APPS_SNAPSHOT_FILE = resolvePath.join(PROTOCOL_DIR, "mcp-apps.json");

export const mapRef: McpAppRef = {
  id: "c0nXq2mJ8y_Lr4-Tz9wVbA",
  server: { id: "h7Kd0s_Pq3vN1xYw-Rt5Mg", name: "maps", host: "maps.example.org" },
  tool: "show_map",
  resourceUri: "ui://maps/map.html",
};

const examples = {
  capability: {
    version: "2026-01-26",
    mimeTypes: ["text/html;profile=mcp-app"],
    viewState: { maxBytes: 65_536 },
  } satisfies McpAppsCapability,
  opened: {
    server: mapRef.server,
    tool: {
      name: "show_map",
      title: "Show a map",
      inputSchema: { type: "object", properties: { place: { type: "string" } } },
      _meta: { ui: { resourceUri: mapRef.resourceUri } },
    },
    arguments: { place: "Fern Hill" },
    result: {
      content: [{ type: "text", text: "Fern Hill" }],
      structuredContent: { lat: 47.6, lon: -122.3 },
    },
    viewState: { zoom: 3 },
    mayAsk: true,
  } satisfies McpAppOpened,
  read: {
    jsonrpc: "2.0",
    id: 1,
    method: "resources/read",
    params: { uri: mapRef.resourceUri },
  } satisfies McpAppRequest,
  read_answer: {
    jsonrpc: "2.0",
    id: 1,
    result: {
      contents: [
        {
          uri: mapRef.resourceUri,
          mimeType: "text/html;profile=mcp-app",
          text: "<!doctype html><title>Map</title><div id=map></div>",
          _meta: {
            ui: {
              csp: {
                connectDomains: ["https://tiles.example.org"],
                resourceDomains: ["https://*.example.net"],
              },
              prefersBorder: false,
            },
          },
        },
      ],
    },
  } satisfies McpAppAnswer,
  call: {
    jsonrpc: "2.0",
    id: 2,
    method: "tools/call",
    params: { name: "read_place", arguments: { place: "Fern Hill" } },
  } satisfies McpAppRequest,
  call_answer: {
    jsonrpc: "2.0",
    id: 2,
    result: { content: [{ type: "text", text: "A hill" }] },
  } satisfies McpAppAnswer,
  save: {
    jsonrpc: "2.0",
    id: 3,
    method: "ui/set-view-state",
    params: { state: { zoom: 4 } },
  } satisfies McpAppRequest,
  save_answer: { jsonrpc: "2.0", id: 3, result: {} } satisfies McpAppAnswer,
  refusal: {
    jsonrpc: "2.0",
    id: 4,
    error: {
      code: -32_000,
      message: "“delete_place” may change something, and a view may only read.",
    },
  } satisfies McpAppAnswer,
};

export function serializeMcpAppsFixture(): string {
  const description =
    "Views of MCP servers' tools (MCP Apps): the capability, what a view starts from (GET /sessions/{id}/mcp-apps/{app}), and its requests with their answers (POST …/mcp) — updated by npm run protocol:fixtures:update";
  return `${JSON.stringify({ _meta: { description }, examples }, null, 2)}\n`;
}
