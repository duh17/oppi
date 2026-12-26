// "Canvas" behind the app's "+", on a real Pi Roam with the Oppi plugin beside it.

import assert from "node:assert/strict";
import { after, before, it } from "node:test";
import { ThingsList, until, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { BoardKind } from "@earendil-works/pi-roam/v1/canvas";
import { type Roam, roam } from "./roam.ts";

let pi: Roam;
before(async () => {
  pi = await roam();
});
after(() => pi.close());

const open = async (session: string, who = pi.ann) => {
  const offer = (await pi.offers()).get("oppi.canvas.board")!;
  assert.deepEqual([offer.title, offer.symbol, offer.kind], ["Canvas", "pencil.and.scribble", BoardKind.name]);
  return (await pi.as(who, (ctx) => offer.open(session, ctx))).thing;
};
const names = (chat: string) =>
  pi.as(pi.ann, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: chat as WorkspaceId, kind: BoardKind.name, from: "" });
    return (await until(list, () => true, ctx)).rows.map(({ thing, name, from }) => ({ thing, name, from }));
  });

it("makes a board named after the chat, once, and opens that from then on", async () => {
  const chat = await pi.chat("Garden");
  const first = await open(chat);
  assert.equal(await open(chat), first);
  assert.deepEqual(await names(chat), [{ thing: first, name: "Garden", from: null }]);
  // By Roam's own way it is the person's, who may clear it.
  assert.equal(await pi.as(pi.ann, async (ctx) => (await ctx.get(BoardKind.contract, { workspace: chat, thing: first } as never)).granted.has("wipe" as never)), true);
});

it("opens the newest of several, never one that only comes down to the chat", async () => {
  const chat = await pi.chat("Weekend trip");
  const above = await pi.board(pi.orchard, "Rows");
  const own = await open(chat);
  assert.notEqual(own, above);
  const newer = await pi.board(chat, "Route");
  assert.equal(await open(chat), newer);
  await pi.at(chat, (place, ctx) => place.removeThing({ thing: newer }, ctx));
  assert.equal(await open(chat), own);
});

it("makes nothing for who may only look, and opens what is there", async () => {
  const bob = await pi.person("Bob", "viewer", pi.orchard);
  const chat = await pi.chat("Pruning");
  await pi.as(bob, async (ctx) => assert.equal((await ctx.get(Workspace, { workspace: chat as WorkspaceId })).info.value.name, "Pruning"));
  await assert.rejects(open(chat, bob));
  assert.deepEqual(await names(chat).then((all) => all.filter(({ from }) => from === null)), []);
  const made = await open(chat);
  assert.equal(await open(chat, bob), made);
});
