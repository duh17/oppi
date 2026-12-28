// "Canvas" behind the "+" of the Oppi app: the board that lives in the chat, the newest of several, else a new one.

import { type Ctx, type FacetSelf, ThingsList, until, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { BoardKind } from "@earendil-works/pi-roam/v1/canvas";
import { ChatOffers } from "../phone/offers.ts";
import { oppiMobile } from "../plugin.ts";

const TITLE = "Canvas";

/** Everything as the person (`ctx`), by Roam's own ways. It is asked once at a time for a chat (`phone/offers.ts`). */
async function openCanvas(session: string, ctx: Ctx): Promise<{ readonly thing: string }> {
  const workspace = session as WorkspaceId;
  const { list } = await ctx.get(ThingsList, { workspace, kind: BoardKind.name, from: "here" });
  const boards = (await until(list, () => true, ctx)).rows.filter(({ letIn, hidden }) => letIn && !hidden);
  // Roam's ids begin with the time they were made at.
  const newest = boards.map(({ thing }) => thing).sort().at(-1);
  if (newest !== undefined) return { thing: newest };
  const chat = await ctx.get(Workspace, { workspace });
  if (chat.makeThing === undefined) throw new Error("Your role here doesn't let you make a canvas.");
  const { thing } = await chat.makeThing({ kind: BoardKind.name, name: chat.info.value.name.trim() || TITLE, input: {} }, ctx);
  // Whoever taps next finds it.
  await until(list, ({ rows }) => rows.some((row) => row.thing === thing), ctx);
  return { thing };
}

/** As any plugin offers something. There only while the app shows Roam's own pages. */
export function canvasOffer(self: FacetSelf): void {
  self.contribute(ChatOffers, [{ id: oppiMobile.id("canvas"), title: TITLE, symbol: "pencil.and.scribble", kind: BoardKind.name, open: openCanvas }]);
}
