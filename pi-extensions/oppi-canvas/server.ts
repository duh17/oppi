// "Shared Canvas" behind the "+" of the Oppi app: the board that lives in the chat, the newest of several, else a new one.

import { type Ctx, defineFacet, ThingsList, until, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { BoardKind } from "@earendil-works/pi-roam/v1/canvas";
import { ChatOffers } from "./oppi.ts";
import { canvas } from "./plugin.ts";

const TITLE = "Shared Canvas";

/** Everything as the person (`ctx`), by Roam's own ways. The Oppi plugin asks once at a time for a chat. */
export async function openCanvas(session: string, ctx: Ctx): Promise<{ readonly thing: string }> {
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

export default defineFacet((_host, self) => {
  self.contribute(ChatOffers, [{ id: canvas.id("board"), title: TITLE, symbol: "rectangle.3.group", kind: BoardKind.name, open: openCanvas }]);
});
