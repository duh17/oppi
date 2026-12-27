// What a chat has made: its own things, of every kind this Pi knows, that a person sees in the app. A thing that lives
// in an agent's session as its fixed furniture, or is a setting with no display, is not what the chat made.

import { type Ctx, ThingsList, until, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { HttpRequest } from "@earendil-works/pi-roam/v1/server";
import type { JsonRecord } from "../core/oppi.js";
import { isSetting } from "./items.ts";
import { parseChatId, sessionAt } from "./session.ts";
import { type ChatThings, chipOf } from "./things.ts";

/** The most a chat lists. */
const MOST = 50;

/** `pages`: whether the app shows Roam's own pages. */
export function madeRoutes({ things, pages }: { things: ChatThings; pages: () => boolean }) {
  return {
    "GET /sessions/:session/things": async (request: HttpRequest, ctx: Ctx): Promise<JsonRecord> => {
      const session = parseChatId(request.params.session ?? "").session;
      await sessionAt(ctx, session);
      if (!pages()) return { things: [] };
      const { list } = await ctx.get(ThingsList, { workspace: session as WorkspaceId, kind: "" as never, from: "here" });
      const rows = (await until(list, () => true, ctx)).rows;
      const listed = rows.flatMap((row) => {
        if (row.fixed) return [];
        const kind = things.kinds.value.get(row.kind)?.value;
        const display = things.displays.value.get(row.kind)?.value;
        if (kind === undefined || (display === undefined && isSetting(kind))) return [];
        return [{ thing: row.thing, chip: chipOf(row.kind, row.thing, row.name, things) }];
      });
      listed.sort((a, b) => (a.thing === b.thing ? 0 : a.thing < b.thing ? 1 : -1));
      return { things: listed.slice(0, MOST).map(({ chip }) => chip) };
    },
  };
}
