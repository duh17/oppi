// The app's requests for the views of MCP servers' tools (`../mcp-apps/server.ts`): what one starts from, and what it asks,
// as JSON-RPC. Each names the chat the call stands in, and is for who may read that chat.

import { type Ctx, withTicks } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { inChat } from "../archived/chat.ts";
import { encodeJson } from "../core/oppi.js";
import { IS_OVER, type McpApps, MAY_ASK, ONLY_READS, type Rights } from "../mcp-apps/server.ts";
import { isGone } from "./follow.ts";
import { openSession } from "./session.ts";
import { mended } from "./text.ts";

/** `read` for the session of chat `id`, if the person may read it, and still may afterwards; also an archived one's. */
async function forChat<T>(id: string, ctx: Ctx, read: (session: string, rights: Rights) => Promise<T | undefined>): Promise<T | undefined> {
  const open = await openSession(ctx, id).catch((error: unknown) => {
    if (!isGone(error)) throw error;
    return undefined;
  });
  if (open === undefined) return inChat(ctx, id, ({ session }) => read(session, IS_OVER));
  const value = await read(open.session, withTicks(open.feed, "send") ? MAY_ASK : ONLY_READS);
  await openSession(ctx, id);
  return value;
}

/** Compressed where the app takes it: a page has some megabytes. */
function answered(request: HttpRequest, value: unknown): HttpResponse {
  const { body, coding } = encodeJson(mended(value), request.headers.get("accept-encoding") ?? undefined);
  return {
    kind: "bytes",
    mime: "application/json",
    size: body.length,
    read: async (offset, length) => body.subarray(offset, offset + length),
    headers: { "Cache-Control": "no-store", ...(coding ? { "Content-Encoding": coding } : {}) },
  };
}

export const mcpAppRoutes = (apps: McpApps) => ({
  "GET /sessions/:session/mcp-apps/:app": async (request: HttpRequest, ctx: Ctx): Promise<HttpResponse | undefined> => {
    const { session = "", app = "" } = request.params;
    const opened = await forChat(session, ctx, (of, rights) => apps.open(of, app, rights, ctx));
    return opened && answered(request, opened);
  },
  "POST /sessions/:session/mcp-apps/:app/mcp": async (request: HttpRequest, ctx: Ctx): Promise<HttpResponse | undefined> => {
    const { session = "", app = "" } = request.params;
    const asked = await request.json();
    const given = await forChat(session, ctx, (of, rights) => apps.ask(of, app, asked, rights, ctx));
    if (given === undefined) return undefined;
    return given.status === 200 ? answered(request, given.value) : { kind: "json", status: given.status, value: mended(given.value) as never };
  },
});
