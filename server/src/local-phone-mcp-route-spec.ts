/**
 * The route registry's row for `POST /phone-tools/mcp` (`routes/registry.ts` lists it; the handler
 * is `routes/phone-tools.ts`): a local MCP client's JSON-RPC message to the phone tools server.
 */
export const LOCAL_PHONE_MCP_PATH = "/phone-tools/mcp";

export const localPhoneMcpRouteSpec = {
  method: "POST",
  path: LOCAL_PHONE_MCP_PATH,
  operationId: "callLocalPhoneMcp",
  surface: "admin",
  auth: "owner",
  description:
    "Owner's local socket only, with experimental.localPhoneMcp: one JSON-RPC message of a local MCP client (oppi mcp phone) to the phone tools server.",
} as const;
