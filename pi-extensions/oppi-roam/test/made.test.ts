// What a chat has made, as the phone lists it: its own things of every kind, only for who may read the chat.

import assert from "node:assert/strict";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, type PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { BoardKind } from "@earendil-works/pi-roam/v1/canvas";
import { ThingKinds } from "@earendil-works/pi-roam/v1/server";
import { person } from "@earendil-works/pi-roam/v1/testing";
import { isGone } from "../phone/follow.ts";
import { Displays } from "../phone/items.ts";
import { thingLink } from "../phone/link-to.ts";
import { madeRoutes } from "../phone/made.ts";
import { offerRoutes } from "../phone/offers.ts";
import { BASE } from "../plugin.ts";
import { freePort } from "./port.ts";
import { chat as chatIn, oppiPair, type Pi, pi, scripted, until } from "./setup.ts";

const DOCUMENT = "pi.markdown-documents.document";
let its: Pi;
let gate = 0;
let token = "";
let server = "";
let orchard = "";
const settings = (pages: boolean) => ({ url: "https://pi.example:8443", port: gate, pages });
before(async () => {
  gate = await freePort();
  its = await pi({ mobile: settings(true) }, "crates", "trellis");
  token = (await scripted(its, "Ann's iPhone").pair((await oppiPair(its)).url)).json.accessToken;
  const info = (await ask("GET", "/server/info")).json;
  server = info.identity.fingerprint;
  orchard = (await chatIn(its, "First", [])).project;
});
after(() => its.roam.close());

const ask = async (method: string, path: string, body?: object) => {
  const answer = await fetch(`http://127.0.0.1:${its.roam.server.port}${BASE}${path}`, { method, headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, ...(body ? { body: JSON.stringify(body) } : {}) });
  const bytes = Buffer.from(await answer.arrayBuffer());
  return { status: answer.status, text: bytes.toString(), get json(): any { return JSON.parse(bytes.toString()); } };
};
const make = async (kind: string, name: string, place = orchard, input: object = {}) => (await its.roam.at(its.ann, place, (held, ctx) => held.makeThing({ kind, name, input }, ctx))).thing;
const chat = (name: string, ...script: string[]) => chatIn(its, name, script, { inside: orchard });
const request = (session: string) => ({ params: { session } }) as never;
const routes = async () =>
  madeRoutes({
    things: {
      kinds: await its.roam.server.host.registry(ThingKinds, context),
      displays: await its.roam.server.host.registry(Displays, context),
      server: () => server,
    },
    pages: () => true,
    offers: () => new Map(),
  });
const as = async (who: PiRoamPrincipal, session: string) => {
  const made = await routes();
  return its.roam.as(who, (ctx) => made["GET /sessions/:session/things"](request(session), ctx as Ctx));
};

it("lists a chat's document and board newest first, and nothing for a new chat", async () => {
  const empty = await chat("Empty");
  assert.deepEqual((await ask("GET", `/sessions/${empty.session}/things`)).json, { things: [] });
  const { session } = await chat("Shelf");
  const board = await make(BoardKind.name, "Plan", session);
  const doc = await make(DOCUMENT, "Seeds", session, { markdown: "Beans" });
  const { status, json } = await ask("GET", `/sessions/${session}/things`);
  assert.equal(status, 200);
  assert.deepEqual(json.things, [
    { title: "Seeds", symbol: "doc.text", type: "Document", link: thingLink(doc, server) },
    { title: "Plan", symbol: "pencil.and.scribble", type: "Board", link: thingLink(board, server) },
  ]);
});

it("calls a thing named like its chat what the app's + calls it, and no other", async () => {
  const { session } = await chat("Watering plan");
  const { link } = (await ask("POST", `/sessions/${session}/offers/oppi.mobile.canvas`)).json;
  await make(BoardKind.name, "Rows", session);
  await make(DOCUMENT, "Watering plan", session, { markdown: "Beans" });
  const { things } = (await ask("GET", `/sessions/${session}/things`)).json;
  assert.deepEqual(things.map(({ title }: { title: string }) => title), ["Watering plan", "Rows", "Canvas"]);
  assert.equal(things[2].link, link);
});

it("lists only the chat's own things: not its project's", async () => {
  const { session } = await chat("Beds");
  const visible = await make(BoardKind.name, "Visible", session);
  await make(BoardKind.name, "Elsewhere", orchard);
  assert.deepEqual(await as(its.ann, session), {
    things: [{ title: "Visible", symbol: "pencil.and.scribble", type: "Board", link: thingLink(visible, server) }],
  });
});

it("answers somebody who may not read the chat as the offers route does, with no title", async () => {
  const { session } = await chat("Paths");
  await make(BoardKind.name, "Secret plum", session);
  const eve = await person(its.roam.server, { name: "Eve" }, context);
  const offers = offerRoutes({ offers: () => new Map(), pages: () => true, server: () => server, host: its.roam.server.host })["GET /sessions/:session/offers"];
  const [offerErr, madeErr] = await Promise.all([
    its.roam.as(eve, (ctx) => offers(request(session), ctx as Ctx)).then(() => undefined, (error: unknown) => error),
    as(eve, session).then(() => undefined, (error: unknown) => error),
  ]);
  assert.ok(isGone(offerErr));
  assert.ok(isGone(madeErr));
  assert.equal((madeErr as Error).message, (offerErr as Error).message);
  assert.doesNotMatch((madeErr as Error).message, /Secret plum|Paths/);
});

it("lists at most 50 things, newest first", async () => {
  const { session } = await chat("Many");
  for (let at = 0; at < 51; at += 1) await make(BoardKind.name, `Board ${at}`, session);
  const { json } = await ask("GET", `/sessions/${session}/things`);
  assert.equal(json.things.length, 50);
  const titles = json.things.map(({ title }: { title: string }) => title);
  assert.equal(new Set(titles).size, 50);
  assert.ok(titles.includes("Board 50"));
  assert.equal(titles.includes("Board 0"), false);
});

it("lists with Roam's own pages on, by default, and nothing when the file says false", async () => {
  const { session } = await chat("Cellar");
  await make(BoardKind.name, "Unseen", session);
  await its.write("oppi.mobile.json", { url: "https://pi.example:8443", port: gate });
  try {
    await until("things with no line", async () => (await ask("GET", `/sessions/${session}/things`)).json.things.length > 0);
    await its.write("oppi.mobile.json", settings(true));
    await until("things when true", async () => (await ask("GET", `/sessions/${session}/things`)).json.things.length > 0);
    await its.write("oppi.mobile.json", settings(false));
    await until("no things", async () => (await ask("GET", `/sessions/${session}/things`)).json.things.length === 0);
    assert.deepEqual((await ask("GET", `/sessions/${session}/things`)).json, { things: [] });
  } finally {
    await its.write("oppi.mobile.json", settings(true));
  }
});
