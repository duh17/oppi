import assert from "node:assert/strict";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, ThingsList, until as untilIs, withTicks, Workspace } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { person, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { PhoneLinks } from "../pairing/contract.ts";
import { originsOf, targetIn, thingHome } from "../phone/links.ts";
import { BASE } from "../plugin.ts";
import { GLOBAL } from "./roam.ts";
import { freePort } from "./port.ts";
import { calls, chat, oppiPair, type Pi, pi, scripted, until } from "./setup.ts";

// A paired phone asks a real Pi Roam where things live and what Roam's own addresses name.

const DOCUMENT = "pi.markdown-documents.document";
const NOT_THERE = '{"error":"This isn\'t there, or you can\'t see it."}';
let its: Pi;
let gate = 0;
let token = "";
let server = "";
/** Global's own id. */
let root = "";
let orchard = "";
before(async () => {
  gate = await freePort();
  its = await pi({ mobile: { url: "https://pi.example:8443", port: gate } });
  await until("no link before a phone is paired", async () => (await links(its.browser)) === null);
  const paired = await scripted(its, "Ann's iPhone").pair((await oppiPair(its)).url);
  token = paired.json.accessToken;
  const info = JSON.parse((await ask("GET", "/server/info")).text);
  server = info.identity.fingerprint;
  const { port } = its.roam.server;
  assert.deepEqual(info.capabilities.things, { version: 1, origins: ["https://pi.example:8443", `http://localhost:${port}`, `http://127.0.0.1:${port}`] });
  root = await its.roam.at(its.ann, GLOBAL, async (held) => (held as unknown as { info: { value: { workspace: string } } }).info.value.workspace);
  orchard = await place("Orchard");
});
after(async () => {
  await its.roam.close();
  assert.deepEqual(its.roam.errors(), []);
});

const ask = async (method: string, path: string, body?: object) => {
  const answer = await fetch(`http://127.0.0.1:${its.roam.server.port}${BASE}${path}`, { method, headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, ...(body ? { body: JSON.stringify(body) } : {}) });
  return { status: answer.status, text: await answer.text(), headers: [...answer.headers].filter(([name]) => name !== "date").map(([name, value]) => [name, value.replace(/'nonce-[^']*'/, "")]) };
};
const links = (who: Parameters<Pi["roam"]["as"]>[0]) => its.roam.as(who, async (ctx) => (await ctx.get(PhoneLinks, {})).server.value);
const place = async (name: string, inside = GLOBAL, kind: string = Project.name) =>
  (await its.roam.at(its.ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input: kind === Project.name ? { folder: its.roam.server.home } : {} }, ctx))).workspace;
const thing = async (name: string, inside: string) => (await its.roam.at(its.ann, inside, (held, ctx) => held.makeThing({ kind: DOCUMENT, name, input: { markdown: "" } }, ctx))).thing;
const home = async (id: string) => {
  const { status, text } = await ask("GET", `/things/${id}`);
  assert.equal(status, 200, text);
  const { home, ...rest } = JSON.parse(text);
  // Its name isn't told.
  assert.deepEqual(rest, { id, type: "Document" });
  return home;
};
const resolved = async (url: unknown) => {
  const { status, text } = await ask("POST", "/links/resolve", { url });
  return status === 200 ? JSON.parse(text).link : [status, text];
};

it("says where a thing lives: in a chat, in a project, in Global, and where it was moved to", async () => {
  const beds = await place("Beds", orchard);
  const talk = await place("Pruning", beds, SessionWorkspace.name);
  const loose = await place("Small talk", GLOBAL, SessionWorkspace.name);
  assert.deepEqual(await home(await thing("Plan", talk)), { session: talk, workspace: beds });
  assert.deepEqual(await home(await thing("Notes", loose)), { session: loose, workspace: root });
  assert.deepEqual(await home(await thing("List", GLOBAL)), { session: null, workspace: root });
  const moving = await thing("Rows", orchard);
  assert.deepEqual(await home(moving), { session: null, workspace: orchard });
  await its.roam.as(its.ann, async (ctx) => withTicks(await ctx.get(Workspace, { workspace: talk as never }), "move")!.moveThing({ thing: moving as never, from: orchard as never }, ctx));
  assert.deepEqual(await home(moving), { session: talk, workspace: beds });
});

it("puts what a subagent made in the chat it works for", async () => {
  const provider = await testModelProvider(its.roam.server, { workspace: root as never, by: its.ann as never, name: "Hand", script: [calls("pi__markdown_documents__document__make", '{ name: "Shelf", markdown: "Oak" }'), "Made."] }, context);
  const talk = await chat(its, "Workshop", [calls("pi__subagents__tools__spawn", JSON.stringify({ name: "joiner", task: "Write it down.", model: { provider, model: "faux-1", thinking: "off" }, once: true })), "Done."], { inside: orchard });
  await talk.say("Build a shelf.");
  const [came] = await talk.came();
  assert.doesNotMatch(came!, /refused/);
  const shelf = await until("the subagent's document", () =>
    its.roam.as(its.ann, async (ctx) => {
      const { list } = await ctx.get(ThingsList, { workspace: talk.session as never, kind: DOCUMENT as never, from: "here" });
      return (await untilIs(list, () => true, ctx)).rows[0]?.thing;
    }));
  assert.deepEqual(await home(shelf), { session: talk.session, workspace: orchard });
});

it("gives one answer for what is gone, not theirs or no id", async () => {
  // Every phone acts as the owner, whom only what is archived is kept from.
  const cellar = await place("Cellar");
  const wine = await thing("Wine", cellar);
  await its.roam.at(its.ann, GLOBAL, (held, ctx) => held.archiveWorkspace({ workspace: cellar, archived: true }, ctx));
  const gone = await thing("Old", orchard);
  await its.roam.at(its.ann, orchard, (held, ctx) => held.removeThing({ thing: gone }, ctx));
  const first = await ask("GET", "/things/01a2a000-0000-7000-8000-000000000000");
  assert.deepEqual([first.status, first.text], [404, NOT_THERE]);
  const there = await thing("There", orchard);
  for (const id of [wine, gone, orchard, "", "a.b", `${there},${there}`, "x".repeat(65), `${there}/x`, "%25", " "]) assert.deepEqual(await ask("GET", `/things/${id}`), first, id);
  const { port } = its.roam.server;
  // As somebody who isn't let in to its place would be answered.
  const bob = await person(its.roam.server, { name: "Bob" }, context);
  assert.equal(await its.roam.as(bob, (ctx) => thingHome(there, its.roam.kinds, ctx as Ctx)), undefined);
  for (const url of [`http://localhost:${port}/at/w/${orchard}/t/${gone}`, `http://localhost:${port}/at/w/${cellar}`, `https://pi.example/at/w/${orchard}`, "x", 7, undefined]) assert.deepEqual(await ask("POST", "/links/resolve", { url }), first, String(url));
});

it("turns Roam's addresses into links of the app that name this Pi", async () => {
  const here = `http://127.0.0.1:${its.roam.server.port}`;
  const talk = await place("Grafting", orchard, SessionWorkspace.name);
  const plan = await thing("Plan", talk);
  assert.equal(await resolved(`${here}/at/w/${talk}/t/${plan}?view=${DOCUMENT}#x`), `oppi://thing/${plan}?server=${server}`);
  assert.equal(await resolved(`https://pi.example:8443/w/${root}/${orchard}/${talk}/-/~side/pi.files/a%2Fb?app=pi.coding.app&modal=pi.chrome.me`), `oppi://session/${talk}?server=${server}`);
  assert.equal(await resolved(`${here}/at/w/${orchard}?from=pi.coding.app`), `oppi://sessions?workspace=${orchard}&server=${server}`);
  assert.equal(await resolved(`${here}/w/${root}`), `oppi://sessions?workspace=${root}&server=${server}`);
});

it("reads only Roam's own addresses at exactly this Pi's origins", () => {
  const origins = originsOf("https://pi.example:8443/", 8799);
  assert.deepEqual(origins, ["https://pi.example:8443", "http://localhost:8799", "http://127.0.0.1:8799"]);
  const read = (url: string) => targetIn(url, origins);
  assert.deepEqual(read("HTTPS://PI.example:8443/at/w/a"), { place: "a" });
  assert.deepEqual(read("http://localhost:8799/w/pi/a/b/t/c/-/x/t/y"), { thing: "c" });
  for (const url of [
    "http://pi.example:8443/at/w/a", "https://pi.example/at/w/a", "https://pi.example:8444/at/w/a", "https://localhost:8799/at/w/a", "http://127.0.0.2:8799/at/w/a",
    "https://pi.example.evil.example:8443/at/w/a", "https://pi.exampIe:8443/at/w/a", "https://pі.example:8443/at/w/a", "https://pi.example.:8443/at/w/a", "https://evil.example/?https://pi.example:8443/at/w/a",
    "https://ann@pi.example:8443/at/w/a", "https://@pi.example:8443/at/w/a", "https://pi.example:8443@evil.example/at/w/a", "https://pi.example:8443\\@evil.example/at/w/a", "https:/pi.example:8443/at/w/a", "oppi://pi.example:8443/at/w/a",
  ]) assert.equal(read(url), undefined, url);
  // An address without a port of its own is the start of others.
  assert.equal(targetIn("https://pi.example.evil.example/at/w/a", originsOf("https://pi.example", undefined)), undefined);
  for (const path of [
    "", "?app=a.b", "-/~settings", "w", "at/w", "at/w/a/b", "at/w/a/", "at/w/a/t", "at/w/a/t/", "at/w/t/b", "at/w/a/t/b/c", "at/w/a/settings", "at/w/a/t/b/settings", "w/pi/a/settings/-/x", "at/w/a/p/b", "at/w/a/g/b", "w/pi/a/p/b",
    "at/w/a%2Ft%2Fb", "at/w/a/t/b%2Fc", "at/w/a%5Ct%5Cb", "at%2Fw/a", "at/w/a//t/b", "at/w/a/%74/b", "at/w/a\\t\\b", "at/w/a b", "at/w/a\n", "at/w/a/t/b/-/../../settings", "x/pi.files/a", "_pi-roam/invite/a", "at/w/" + "a".repeat(65),
  ]) assert.equal(read(`https://pi.example:8443/${path}`), undefined, path);
});

it("tells an open app when the address changes, by which it knows this Pi's own", async () => {
  const app = new WebSocket(`ws://127.0.0.1:${its.roam.server.port}${BASE}/app/events/stream`, { headers: { authorization: `Bearer ${token}` } } as never);
  let changes = 0;
  app.addEventListener("message", ({ data }) => {
    if (JSON.parse(String(data)).type === "features_changed") changes += 1;
  });
  await new Promise((resolve) => app.addEventListener("open", resolve, { once: true }));
  await its.write("oppi.mobile.json", { url: "https://garden.example", port: gate });
  await until("the news", () => changes === 1);
  assert.equal(JSON.parse((await ask("GET", "/server/info")).text).capabilities.things.origins[0], "https://garden.example");
  app.close();
});

it("gives the desktop a link only for whom it works", async () => {
  await until("the fingerprint", async () => (await links(its.browser)) === server);
  const eve = await person(its.roam.server, { name: "Eve", in: [orchard as never], role: "admin" }, context);
  assert.equal(await links(eve), null);
});
