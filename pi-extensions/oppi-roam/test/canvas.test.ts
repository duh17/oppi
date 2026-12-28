// "Canvas" behind the app's "+" (`canvas/server.ts`), on a real Pi Roam.

import assert from "node:assert/strict";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, PI_WORKSPACE, ThingsList, until, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { BoardKind } from "@earendil-works/pi-roam/v1/canvas";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { ChatOffers } from "../phone/offers.ts";
import { type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let orchard = "";
before(async () => {
  pi = await roam();
  ann = await owner(pi.server, context);
  orchard = await make(PI_WORKSPACE, Project.name, "Orchard", { folder: pi.server.home });
});
after(() => pi.close());

const make = async (inside: string, kind: string, name: string, input: object = {}) => (await pi.at(ann, inside, (place, ctx) => place.makeWorkspace({ kind, name, input }, ctx))).workspace;
const newChat = (name: string) => make(orchard, SessionWorkspace.name, name);
const board = async (place: string, name: string) => (await pi.at(ann, place, (held, ctx) => held.makeThing({ kind: BoardKind.name, name, input: {} }, ctx))).thing;
const open = async (session: string, who = ann) => {
  const offer = (await pi.server.host.registry(ChatOffers, context)).value.get("oppi.mobile.canvas")!;
  assert.deepEqual([offer.title, offer.symbol, offer.kind], ["Canvas", "pencil.and.scribble", BoardKind.name]);
  return (await pi.as(who, (ctx) => offer.open(session, ctx as Ctx))).thing;
};
const names = (chat: string) =>
  pi.as(ann, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: chat as WorkspaceId, kind: BoardKind.name, from: "" });
    return (await until(list, () => true, ctx)).rows.map(({ thing, name, from }) => ({ thing, name, from }));
  });

it("makes a board named after the chat, once, and opens that from then on", async () => {
  const chat = await newChat("Garden");
  const first = await open(chat);
  assert.equal(await open(chat), first);
  assert.deepEqual(await names(chat), [{ thing: first, name: "Garden", from: null }]);
  // By Roam's own way it is the person's, who may clear it.
  assert.equal(await pi.as(ann, async (ctx) => (await ctx.get(BoardKind.contract, { workspace: chat, thing: first } as never)).granted.has("wipe" as never)), true);
});

it("opens the newest of several, never one that only comes down to the chat", async () => {
  const chat = await newChat("Weekend trip");
  const above = await board(orchard, "Rows");
  const own = await open(chat);
  assert.notEqual(own, above);
  const newer = await board(chat, "Route");
  assert.equal(await open(chat), newer);
  await pi.at(ann, chat, (place, ctx) => place.removeThing({ thing: newer }, ctx));
  assert.equal(await open(chat), own);
});

it("makes nothing for who may only look, and opens what is there", async () => {
  const bob = await person(pi.server, { name: "Bob", in: [orchard as WorkspaceId], role: "viewer" }, context);
  const chat = await newChat("Pruning");
  await pi.as(bob, async (ctx) => assert.equal((await ctx.get(Workspace, { workspace: chat as WorkspaceId })).info.value.name, "Pruning"));
  await assert.rejects(open(chat, bob));
  assert.deepEqual(await names(chat).then((all) => all.filter(({ from }) => from === null)), []);
  const made = await open(chat);
  assert.equal(await open(chat, bob), made);
});
