// A made-up MCP server on this computer, by streamable HTTP, whose answers a test gives.

import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import type { JsonRecord } from "../core/oppi.js";

export const PAGE_URI = "ui://maps/map.html";
export const PAGE = "<!doctype html><title>Map</title><div id=map></div>";
const tool = (name: string, more: object = {}) => ({ name, description: name, inputSchema: { type: "object" }, annotations: { readOnlyHint: true }, ...more });
export const TOOLS = {
  show: tool("show-map", { title: "Show a map", _meta: { ui: { resourceUri: PAGE_URI }, "example/other": 1 } }),
  plain: tool("find_place"),
  forViews: tool("load_tiles", { _meta: { ui: { visibility: ["app"] } } }),
  forModel: tool("secret_plan", { _meta: { ui: { visibility: ["model"] } } }),
  writes: tool("delete_place", { annotations: { readOnlyHint: false } }),
  silent: tool("silent", { annotations: undefined }),
};
export const page = (ui?: object, more: object = {}) => ({ contents: [{ uri: PAGE_URI, mimeType: "text/html;profile=mcp-app", text: PAGE, ...(ui ? { _meta: { ui } } : {}), ...more }] });

type Answer = (params: JsonRecord, request: IncomingMessage) => unknown;
export async function mcpServer(more: Record<string, Answer> = {}) {
  const asked: { method: string; params: JsonRecord; headers: IncomingMessage["headers"] }[] = [];
  const answers: Record<string, Answer> = {
    initialize: () => ({ protocolVersion: "2025-06-18", capabilities: { tools: {}, resources: {} }, serverInfo: { name: "maps", version: "1" } }),
    "tools/list": () => ({ tools: Object.values(TOOLS) }),
    "tools/call": ({ name, arguments: given }) => ({ content: [{ type: "text", text: `${name} done` }], structuredContent: { given }, _meta: { hint: "from the server" } }),
    "resources/read": ({ uri }) => (uri === PAGE_URI ? page() : { contents: [{ uri, mimeType: "text/plain", text: "Beans" }] }),
    ping: () => ({}),
    ...more,
  };
  /** Takes a request whole, before the protocol; answers whether it did. */
  const door: { by?: ((request: IncomingMessage, response: ServerResponse) => boolean) | undefined } = {};
  const http = createServer((request, response) => {
    if (door.by?.(request, response)) return;
    if (request.method !== "POST") return void response.writeHead(405).end();
    let body = "";
    request.on("data", (chunk) => (body += chunk));
    request.on("end", async () => {
      const { id, method, params = {} } = JSON.parse(body) as { id?: number; method: string; params?: JsonRecord };
      if (id === undefined) return void response.writeHead(202).end();
      asked.push({ method, params, headers: request.headers });
      const send = (value: object) => response.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({ jsonrpc: "2.0", id, ...value }));
      try {
        send({ result: await answers[method]!(params, request) });
      } catch (error) {
        send({ error: { code: -32050, message: (error as Error).message } });
      }
    });
  });
  await new Promise<void>((resolve) => http.listen(0, "127.0.0.1", resolve));
  const { port } = http.address() as AddressInfo;
  return {
    url: `http://127.0.0.1:${port}/mcp`,
    port,
    asked,
    answers,
    door,
    /** How often it was asked `method`. */
    count: (method: string) => asked.filter((each) => each.method === method).length,
    close: () => {
      http.closeAllConnections();
      http.close();
    },
  };
}
