import { LOCAL_PHONE_MCP_PATH } from "../local-phone-mcp-route-spec.js";
import { isLocalRequest } from "../request-trust.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

/** A request is one JSON-RPC message; a tool's arguments are small. */
const MAX_REQUEST_BYTES = 256 * 1024;
const MAX_CLIENT_LABEL_CHARACTERS = 80;

export const LOCAL_PHONE_MCP_OFF_MESSAGE =
  "Phone tools for local MCP clients are off on this Oppi server. Turn them on with 'oppi config set experimental.localPhoneMcp true', then restart the server.";

/**
 * The label a local client gave itself, as the phone's sheet may show it: one line without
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

/**
 * `POST /phone-tools/mcp?client=<label>`: one JSON-RPC message of a local MCP client
 * (`oppi mcp phone`) to the `phone` server (`PhoneTools.localRequest`), answered with the
 * JSON-RPC reply, or 204 for a notification. The owner's local socket only: over the network,
 * owner token or not, it is a 404 like a route that is not there. With
 * `experimental.localPhoneMcp` off it is a 404 that says so. A client that hangs up cancels its
 * call on the phone.
 */
export function createPhoneToolsRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  return async ({ method, path, url, req, res, principal }) => {
    if (path !== LOCAL_PHONE_MCP_PATH || method !== "POST") return false;
    if (principal?.kind !== "owner" || !isLocalRequest(req)) return false;
    const phoneTools = ctx.sessions.phoneTools;
    if (ctx.storage.getConfig().experimental?.localPhoneMcp !== true || !phoneTools) {
      helpers.error(res, 404, LOCAL_PHONE_MCP_OFF_MESSAGE);
      return true;
    }
    let message: unknown;
    try {
      message = await helpers.parseBody<unknown>(req, { maxBytes: MAX_REQUEST_BYTES });
    } catch (error) {
      helpers.error(res, 400, error instanceof Error ? error.message : "Invalid JSON");
      return true;
    }
    const controller = new AbortController();
    res.on("close", () => {
      if (!res.writableFinished) controller.abort();
    });
    const client = localClientLabel(url.searchParams.get("client"));
    try {
      const reply = await phoneTools.localRequest(
        message,
        { kind: "local_client", ...(client ? { client } : {}) },
        controller.signal,
      );
      if (reply) helpers.json(res, reply);
      else res.writeHead(204).end();
    } catch (error) {
      // The client hung up: nobody reads an answer.
      if (!controller.signal.aborted) throw error;
    }
    return true;
  };
}
