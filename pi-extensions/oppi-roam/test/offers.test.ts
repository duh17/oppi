// What the app's "+" offers in a chat, and a thing sent to one, on a real Pi Roam with a paired phone.

import assert from "node:assert/strict";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, type PiRoamPrincipal, ThingsList, until as untilIs, withTicks, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { BoardKind } from "@earendil-works/pi-roam/v1/canvas";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { WidgetKind } from "@earendil-works/pi-roam/v1/html-widgets";
import { SessionControl } from "@earendil-works/pi-roam/v1/sessions";
import { person, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { isGone } from "../phone/follow.ts";
import { type ChatOffer, ChatOffers, offerRoutes } from "../phone/offers.ts";
import { askedThings } from "../phone/things.ts";
import { BASE } from "../plugin.ts";
import { freePort } from "./port.ts";
import { ALLOWED, GLOBAL } from "./roam.ts";
import { calls, chat as chatIn, oppiPair, type Pi, pi, scripted, until } from "./setup.ts";

const NOT_THERE = '{"error":"This isn\'t there, or you can\'t see it."}';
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
  assert.deepEqual(info.capabilities.chatOffers, { version: 1 });
  orchard = (await chatIn(its, "First", [])).project;
});
after(() => its.roam.close());

const ask = async (method: string, path: string, body?: object) => {
  const answer = await fetch(`http://127.0.0.1:${its.roam.server.port}${BASE}${path}`, { method, headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, ...(body ? { body: JSON.stringify(body) } : {}) });
  const bytes = Buffer.from(await answer.arrayBuffer());
  return { status: answer.status, text: bytes.toString(), bytes, get json(): any { return JSON.parse(bytes.toString()); } };
};
const make = async (kind: string, name: string, place = orchard, input: object = {}) => (await its.roam.at(its.ann, place, (held, ctx) => held.makeThing({ kind, name, input }, ctx))).thing;
const remove = (thing: string, place = orchard) => its.roam.at(its.ann, place, (held, ctx) => held.removeThing({ thing }, ctx));
const boards = (place: string) =>
  its.roam.as(its.ann, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: place as WorkspaceId, kind: BoardKind.name, from: "here" });
    return (await untilIs(list, () => true, ctx)).rows.map(({ thing, name }) => ({ thing, name }));
  });
const chat = (name: string, ...script: string[]) => chatIn(its, name, script, { inside: orchard });
const cantRead = (name: string) => `This chat's agents can't read “${name}”: Pi Roam gives them nothing of its kind, or they have no right to it.`;
/** A Private project, whose things only its own agents read. */
const closed = async () => {
  const { workspace } = await its.roam.at(its.ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Attic", input: { folder: its.roam.server.home } }, ctx));
  await its.roam.at(its.ann, workspace, (held, ctx) => (held as any).setPrivate({ private: true }, ctx));
  return workspace;
};
const link = (thing: string) => `oppi://thing/${thing}?server=${server}`;

/** A file attached in chat `session`, as a message then refers to it. */
async function upload(session: string) {
  const at = `/workspaces/${orchard}/sessions/${session}/attachments`;
  const { json } = await ask("POST", at, { name: "seeds.txt", mimeType: "text/plain" });
  const { uploadId } = json;
  const answer = await fetch(`http://127.0.0.1:${its.roam.server.port}${BASE}${at}/${uploadId}/content`, { method: "PUT", headers: { authorization: `Bearer ${token}`, "content-type": "text/plain" }, body: "Beans" });
  assert.equal(answer.status, 200, await answer.clone().text());
  return ((await answer.json()) as { attachment: JsonRecord }).attachment;
}

/** A chat's stream as the app has it open. */
async function open(session: string) {
  const frames: JsonRecord[] = [];
  const socket = new WebSocket(`ws://127.0.0.1:${its.roam.server.port}${BASE}/workspaces/${orchard}/sessions/${session}/stream`, { headers: { authorization: `Bearer ${token}` } } as never);
  socket.addEventListener("message", ({ data }) => frames.push(JSON.parse(String(data))));
  await until("the stream", () => frames.some(({ type }) => type === "connected"));
  let asked = 0;
  const command = async (frame: object) => {
    const requestId = `r${(asked += 1)}`;
    socket.send(JSON.stringify({ sharing: ALLOWED, ...frame, requestId }));
    return until("its answer", () => frames.find((frame) => frame.type === "command_result" && frame.requestId === requestId));
  };
  assert.equal((await command({ type: "attach" })).success, true);
  /** The entries the app holds. */
  const entries = () => [...new Map(frames.flatMap(({ entries }) => (entries as JsonRecord[] | undefined) ?? []).map((entry) => [entry.id, entry])).values()] as { id: number; kind: string; card?: JsonRecord; model?: { role: string; content: JsonRecord[] }[] }[];
  return { frames, command, entries, close: () => socket.close() };
}
const contentOf = (entry: { model?: { role: string; content: JsonRecord[] }[] } | undefined) => entry?.model?.[0]?.content ?? [];
const isSaid = (words: string) => (entry: { model?: { role: string; content: JsonRecord[] }[] }) => entry.model?.[0]?.role === "user" && contentOf(entry).some(({ text }) => String(text).includes(words));

it("offers what plugins contribute, and opens it once however often and from however many phones it is asked", async () => {
  const { session } = await chat("Garden");
  const offered = await ask("GET", `/sessions/${session}/offers`);
  // A second of one id, a kind nobody has here and what is no offer aren't among them. Our own canvas comes first.
  assert.deepEqual(offered.json, { offers: [{ id: "oppi.mobile.canvas", title: "Canvas", symbol: "pencil.and.scribble" }, ...[["plan", "Trellis"], ["nothing", "Nothing"], ["fails", "Fails"]].map(([id, title]) => ({ id: `acme.trellis.${id}`, title, symbol: "rectangle.3.group" }))] });
  const answers = await Promise.all([1, 2, 3].map(() => ask("POST", `/sessions/${session}/offers/acme.trellis.plan`)));
  const [board, ...more] = await boards(session);
  assert.deepEqual([board?.name, more], [`By ${its.ann.name}`, []]);
  assert.deepEqual(answers.map(({ status, json }) => [status, json]), Array(3).fill([200, { link: link(board!.thing) }]));
  // A subagent's chat has its session's.
  assert.deepEqual((await ask("POST", `/sessions/${session}.7/offers/acme.trellis.plan`)).json, { link: link(board!.thing) });
});

it("says why nothing opened, in the plugin's words or its own, and 404 for what isn't offered", async () => {
  const { session } = await chat("Shed");
  const post = async (offer: string, chat = session) => (({ status, json }) => [status, json.error])(await ask("POST", `/sessions/${chat}/offers/${offer}`));
  assert.deepEqual(await post("acme.trellis.fails"), [400, "The trellis is full."]);
  assert.deepEqual(await post("acme.trellis.nothing"), [400, "Nothing didn't open. Try again."]);
  for (const [offer, chat] of [["acme.trellis.elsewhere"], ["acme.trellis.none"], ["acme.trellis.plan", orchard], ["acme.trellis.plan", "01a2a000-0000-7000-8000-000000000000"]]) assert.equal((await post(offer!, chat))[0], 404, `${offer} ${chat}`);
  for (const chat of [orchard, "01a2a000-0000-7000-8000-000000000000"]) assert.equal((await ask("GET", `/sessions/${chat}/offers`)).status, 404);
  assert.deepEqual(await boards(session), []);
});

it("offers with Roam's own pages on, by default, and nothing when the file says false", async () => {
  const { session } = await chat("Cellar");
  await its.write("oppi.mobile.json", { url: "https://pi.example:8443", port: gate });
  await until("offers with no line", async () => (await ask("GET", `/sessions/${session}/offers`)).json.offers.length > 0);
  await its.write("oppi.mobile.json", settings(true));
  await until("offers when true", async () => (await ask("GET", `/sessions/${session}/offers`)).json.offers.length > 0);
  await its.write("oppi.mobile.json", settings(false));
  await until("no offers", async () => (await ask("GET", `/sessions/${session}/offers`)).json.offers.length === 0);
  assert.equal((await ask("POST", `/sessions/${session}/offers/acme.trellis.plan`)).status, 404);
  assert.deepEqual(await boards(session), []);
  await its.write("oppi.mobile.json", settings(true));
  await until("them again", async () => (await ask("GET", `/sessions/${session}/offers`)).json.offers.length > 0);
});

it("offers a person only what they may make there or see", async () => {
  // Every phone acts as the owner, so these are asked as Bob's would.
  const bob = await person(its.roam.server, { name: "Bob", in: [orchard as never], role: "viewer" }, context);
  const eve = await person(its.roam.server, { name: "Eve" }, context);
  const { session } = await chat("Pruning");
  const offers = (await its.roam.server.host.registry(ChatOffers, context)).value as ReadonlyMap<string, ChatOffer>;
  const routes = offerRoutes({ offers: () => offers, pages: () => true, server: () => server, host: its.roam.server.host });
  const request = (offer?: string) => ({ params: { session, ...(offer ? { offer } : {}) } }) as never;
  const get = (who: PiRoamPrincipal) => its.roam.as(who, (ctx) => routes["GET /sessions/:session/offers"](request(), ctx as Ctx));
  const post = (who: PiRoamPrincipal) => its.roam.as(who, (ctx) => routes["POST /sessions/:session/offers/:offer"](request("acme.trellis.plan"), ctx as Ctx));
  assert.deepEqual([await get(bob), await post(bob)], [{ offers: [] }, undefined]);
  await assert.rejects(get(eve), isGone);
  await assert.rejects(post(eve), isGone);
  assert.deepEqual(await boards(session), []);
  const thing = await make(BoardKind.name, "Rows", session);
  assert.deepEqual([((await get(bob)) as { offers: unknown[] }).offers.length, await post(bob)], [4, { link: link(thing) }]);
});

it("gives a thing as a chip, one answer for what isn't there, and words for what the chat's agents can't read", async () => {
  const { session } = await chat("Paths");
  const plan = await make(BoardKind.name, "Garden plan", session);
  const mention = async (thing: string, query = "") => (({ status, text }) => [status, text])(await ask("GET", `/things/${thing}/mention${query}`));
  const chip = { title: "Garden plan", symbol: "pencil.and.scribble", type: "Board", link: link(plan) };
  assert.deepEqual(await mention(plan), [200, JSON.stringify({ chip })]);
  const gone = await make(BoardKind.name, "Old", session);
  await remove(gone, session);
  for (const [thing, query] of [[gone], ["01a2a000-0000-7000-8000-000000000000"], [session], ["a.b"], [`${plan},${plan}`], ["x".repeat(65)], [`x/${plan}`], [plan, `?session=${gone}`]]) assert.deepEqual(await mention(thing!, query), [404, NOT_THERE], thing);
  const crate = await make("acme.crates.crate", "Pears");
  assert.deepEqual(await mention(crate, `?session=${session}`), [400, JSON.stringify({ error: cantRead("Pears") })]);
  assert.deepEqual(await mention(await make("acme.crates.crate", "Plums", session)), [400, JSON.stringify({ error: cantRead("Plums") })]);
  // A kind they can read, in a place that is closed to this chat's agents.
  assert.deepEqual(await mention(await make(BoardKind.name, "Diary", await closed()), `?session=${session}`), [400, JSON.stringify({ error: cantRead("Diary") })]);
  // In no chat yet: it is known once it is sent to one.
  assert.equal((await mention(crate))[0], 200);
});

it("sends a thing as Roam's own mention: the agent gets the board's picture and items, the app a card with a still", async () => {
  const garden = await chat("Beds", "Tomatoes go left.", "Yes.");
  const board = await make(BoardKind.name, "Garden plan", garden.session);
  await its.roam.as(its.ann, async (ctx) => {
    const held = withTicks(await ctx.get(BoardKind.contract, { workspace: garden.session, thing: board } as never), "draw")!;
    await held.add({ items: [{ id: "i1", x: 10, y: 10, w: 80, h: 40, rotation: 0, style: { color: "green", stroke: "thick", fill: "solid" }, body: { kind: "rect" } }] } as never, ctx);
  });
  const { chip } = (await ask("GET", `/things/${board}/mention`)).json;
  const app = await open(garden.session);
  assert.equal((await app.command({ type: "prompt", message: "Where do the tomatoes go?", mentions: [chip, { link: chip.link }] })).success, true);
  const shown = await until("the message", () => app.entries().find(isSaid("Where do the tomatoes")));
  const [text, card, ...rest] = contentOf(shown);
  // Its words are what an app from before has always shown.
  assert.deepEqual([text, rest], [{ type: "text", text: "Where do the tomatoes go? @Garden plan" }, []]);
  const { still, ...thing } = (card as { thing: { still: string } }).thing;
  assert.deepEqual([card!.type, thing], ["thing", chip]);
  const picture = await ask("GET", `/sessions/${garden.session}/attachments/${still}`);
  assert.deepEqual([picture.status, picture.bytes.subarray(1, 4).toString()], [200, "PNG"]);
  // What the agent read: the board by its id, its items as text and the picture.
  const [entry] = (await garden.entries()).filter(isSaid("Where do the tomatoes") as never);
  const blocks = (entry!.model![0]!.content as { emptied?: { type: string; chars?: number } }[]).flatMap(({ emptied }) => (emptied ? [emptied.type] : []));
  assert.deepEqual([blocks.includes("image"), blocks.filter((type) => type === "text").length >= 2], [true, true]);
  assert.match(JSON.stringify(entry!.data), new RegExp(`"type":"pi.canvas.board".*"thing":"${board}".*"outcome":"expanded"`));
  // A thing alone is a message, and one from another place names it there.
  const list = await make("pi.markdown-documents.document", "Seeds", orchard, { markdown: "Beans" });
  assert.equal((await app.command({ type: "prompt", message: "", mentions: [{ link: link(list), title: "Seeds" }] })).success, true);
  const alone = await until("the second", () => app.entries().find(isSaid("@Seeds")));
  assert.deepEqual(contentOf(alone), [{ type: "text", text: "@Seeds" }, { type: "thing", thing: { title: "Seeds", symbol: "doc.text", type: "Document", link: link(list) } }]);
  app.close();
  // The same once the chat is archived, the picture too.
  await until("the answers", async () => (await garden.entries()).filter(({ model }) => model?.[0]?.role === "assistant").length === 2);
  await its.roam.at(its.ann, orchard, (held, ctx) => held.archiveWorkspace({ workspace: garden.session, archived: true }, ctx));
  const archived = await open(garden.session);
  assert.deepEqual(contentOf(await until("the message", () => archived.entries().find(isSaid("Where do the tomatoes")))), contentOf(shown));
  assert.deepEqual((await ask("GET", `/sessions/${garden.session}/attachments/${still}`)).bytes, picture.bytes);
  archived.close();
});

it("gives a chip for a subagent's chat", async () => {
  const provider = await testModelProvider(its.roam.server, { workspace: await its.roam.at(its.ann, GLOBAL, async (held) => (held as any).info.value.workspace), by: its.ann as never, name: "Hand", script: ["Done."] }, context);
  const shed = await chat("Workshop", calls("pi__subagents__tools__spawn", JSON.stringify({ name: "joiner", task: "Measure.", model: { provider, model: "faux-1", thinking: "off" } })), "Fine.", "Fine.");
  await shed.say("Build a shelf.");
  const [came] = await shed.came();
  const conversation = /"conversation":\s*"?(\d+)/.exec(came!)?.[1];
  assert.ok(conversation, came);
  const board = await make(BoardKind.name, "Shelf", shed.session);
  const { status, json } = await ask("GET", `/things/${board}/mention?session=${shed.session}.${conversation}`);
  assert.deepEqual([status, json.chip?.title], [200, "Shelf"]);
  assert.equal((await ask("GET", `/things/${board}/mention?session=${shed.session}.999`)).text, NOT_THERE);
});

for (const type of ["prompt", "steer", "follow_up"]) {
  it(`takes a ${type} sent again once, also when its thing and its upload are gone since`, async () => {
    const shed = await chat("Again", "Fine.");
    const app = await open(shed.session);
    const inputs = async () => (await shed.entries()).filter(({ kind }) => kind === "pi.harness.input").length;
    for (const [at, message] of ["Look at this", ""].entries()) {
      const shelf = await make(BoardKind.name, "Shelf", shed.session);
      const again = { type, message, mentions: [{ link: link(shelf), title: "Shelf" }], attachments: [await upload(shed.session)], clientTurnId: `turn-${type}-${at}` };
      assert.equal((await app.command(again)).success, true);
      await remove(shelf, shed.session);
      const { success, error } = await app.command(again);
      assert.deepEqual([success, error], [true, undefined]);
      // As the first time, so the app is done with it.
      assert.deepEqual(app.frames.filter((frame) => frame.type === "turn_ack" && frame.clientTurnId === again.clientTurnId).map(({ stage }) => stage), ["accepted", "dispatched", "dispatched"]);
    }
    // One that was refused isn't in the chat, so the same turn still goes.
    const gone = { type, message: "And this", mentions: [{ link: link("01a2a000-0000-7000-8000-000000000000"), title: "Rack" }], clientTurnId: `turn-${type}-refused` };
    assert.equal((await app.command(gone)).success, false);
    assert.equal((await app.command({ ...gone, mentions: [] })).success, true);
    await until("the inputs", async () => (await inputs()) >= 3);
    await new Promise((resolve) => setTimeout(resolve, 200));
    assert.equal(await inputs(), 3);
    app.close();
  });
}

it("refuses a message whose thing is gone, nothing its agents can read or another Pi's, and sends none of it", async () => {
  const shed = await chat("Tools", "Fine.");
  const board = await make(BoardKind.name, "Shelf", shed.session);
  const crate = await make("acme.crates.crate", "Pears", shed.session);
  const app = await open(shed.session);
  await remove(board, shed.session);
  const send = async (mentions: unknown, message = "Look at this") => (({ success, error }) => [success, error])(await app.command({ type: "prompt", message, mentions }));
  assert.deepEqual(await send([{ link: link(board), title: "Shelf" }]), [false, "“Shelf” isn't there any more, or you can't see it. Take it out of the message to send it."]);
  assert.deepEqual(await send([{ link: link(crate), title: "Pears" }]), [false, cantRead("Pears")]);
  assert.deepEqual(await send([{ link: link(await make(BoardKind.name, "Diary", await closed())), title: "Diary" }]), [false, cantRead("Diary")]);
  assert.deepEqual(await send([{ link: `oppi://thing/${crate}?server=sha256:other`, title: "Pears" }]), [false, "“Pears” is on another Pi. Take it out of the message to send it."]);
  for (const wrong of [{}, [{}], [{ link: "oppi://session/x" }], ["x"], [{ link: `${link(crate)}&x=1` }]]) assert.equal((await send(wrong))[0], false, JSON.stringify(wrong));
  assert.equal((await send([], ""))[1], "The message is empty.");
  assert.deepEqual((await shed.entries()).filter(({ kind }) => kind === "pi.harness.input"), []);
  // The app still has it, and sends it without the thing.
  assert.deepEqual(await send(undefined), [true, undefined]);
  app.close();
  assert.throws(() => askedThings(Array.from({ length: 21 }, (_, at) => ({ link: `oppi://thing/t${at}` })), server), /20 things at most/);
});

it("shows what a person sent from a board or a widget in Roam as a card that leads there", async () => {
  const trip = await chat("Weekend trip", "Fine.", "Fine.");
  const board = await make(BoardKind.name, "Route", trip.session);
  const widget = await make(WidgetKind.name, "Packing", trip.session, { html: "<p>Tent" });
  await its.roam.as(its.ann, async (ctx) => {
    const held = async (kind: typeof BoardKind | typeof WidgetKind, thing: string) => (await ctx.get(kind.contract as never, { workspace: trip.session, thing } as never)) as any;
    await (await held(BoardKind, board)).send({ region: { x: 0, y: 0, w: 9, h: 9 }, note: "This way?", requestId: "s1" }, ctx);
    await (await held(WidgetKind, widget)).send({ version: 1, json: '{"ask":"What is missing?"}', requestId: "s2" }, ctx);
  });
  // A plugin's news isn't about the thing whose id it holds under another name.
  await its.roam.server.host.root(async (root) => {
    const control = await root.get(SessionControl, { session: trip.session as never });
    await control.send({ text: "News", author: { kind: "person", person: its.ann.person, name: its.ann.name }, entry: { kind: "acme.crates.news", data: { board, name: "News" } }, requestId: "s3", whenBusy: "followUp" } as never, root);
  }, context);
  const app = await open(trip.session);
  const cards = await until("the cards", () => ((all) => all.length === 3 && all)(app.entries().flatMap(({ card }) => (card ? [card] : []))));
  assert.deepEqual(cards.map(({ title, thing }) => [title, thing]), [
    ["Route", { title: "Route", symbol: "pencil.and.scribble", type: "Board", link: link(board) }],
    ["Packing", { title: "Packing", symbol: "sparkles.rectangle.stack", type: "Widget", link: link(widget) }],
    ["News", undefined],
  ]);
  app.close();
});
