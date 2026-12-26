import { type Ctx, defineFacet, plugin, ThingsList, until, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";

/** Oppi's registry by its name: nothing of Oppi's is imported. */
const ChatOffers = plugin("oppi.mobile").registry<readonly unknown[], unknown>("chat-offers", { version: 1 });
const trellis = plugin("acme.trellis");
const BOARD = "pi.canvas.board";

/** As slow as a Pi that is busy, so that two taps meet. */
async function open(session: string, ctx: Ctx) {
  const workspace = session as WorkspaceId;
  const { list } = await ctx.get(ThingsList, { workspace, kind: BOARD as never, from: "here" });
  const [there] = (await until(list, () => true, ctx)).rows;
  if (there) return { thing: there.thing };
  await new Promise((resolve) => setTimeout(resolve, 300));
  const place = (await ctx.get(Workspace, { workspace })) as any;
  const { thing } = await place.makeThing({ kind: BOARD, name: `By ${(ctx.principal as unknown as { name: string }).name}`, input: {} }, ctx);
  await until(list, ({ rows }) => rows.length > 0, ctx);
  return { thing };
}
const offer = (id: string, more: object = {}) => ({ id: trellis.id(id), title: "Trellis", symbol: "rectangle.3.group", kind: BOARD, open, ...more });

export default defineFacet((_host, self) => {
  self.contribute(ChatOffers, [
    offer("plan"),
    offer("plan", { title: "Twice" }),
    offer("nothing", { title: "Nothing", open: async () => ({ thing: "01a2a000-0000-7000-8000-000000000000" }) }),
    offer("fails", { title: "Fails", open: async () => { throw new Error("The trellis is full."); } }),
    offer("elsewhere", { title: "Elsewhere", kind: "acme.none.such" }),
    offer("closed", { open: "no function" }),
    offer("nameless", { title: "" }),
    { id: "Up/Down", title: "Up", symbol: "book", kind: BOARD, open },
    null,
    { get id() { throw new Error("no"); } },
  ]);
});
