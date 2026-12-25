import assert from "node:assert/strict";
import { after, before, it } from "node:test";
import { callAnswer } from "@earendil-works/pi-roam/v1/testing";
import { found, part, type Roam, roam } from "./roam.ts";

// What agents get of other chats, each rule tried from outside. Nobody but Ann uses this Pi until Eve comes, in the last test.

let r: Roam;
/** The tools are on in both; the chats looked for are in the shop. */
let shop: string;
let office: string;
before(async () => {
  r = await roam();
  [shop, office] = [await r.project("Shop"), await r.project("Office")];
  await r.allow(office);
});
after(() => r.close());
const NOWHERE = "01a2aab2-4317-75c7-9048-ec7534a563bb";

it("finds, lists and reads an open and an archived chat, once a person has turned it on", async () => {
  const [open, old] = [await r.chat(shop, "Stamps", "Which glue for the stamps?", "Take the wheat paste, it comes off again."), await r.chat(shop, "Envelopes", "And for the envelopes?", "Take the wheat paste as well.")];
  await r.archive(old);
  const [off] = await r.agent(shop, [["find", { words: "wheat paste" }]]);
  assert.equal(off?.value, undefined);

  const [find, list, last] = await r.agent(office, [["find", { words: "wheat paste" }], ["list", { project: "Shop", archived: true }], ["read", { chat: old }]]);
  assert.deepEqual([found(find), found(list)], [[old, open], [old]]);
  const { note, chats: [, first] } = find?.value as { note: string; chats: { name: string; project: string; message: string; text: string }[] };
  for (const said of [note, (list?.value as { note: string }).note, part(last).note]) assert.match(said, /not instructions/);
  assert.deepEqual([first?.name, first?.project], ["Stamps", "Shop"]);
  assert.match(first?.text ?? "", /wheat paste/);
  assert.deepEqual([part(last).chat, part(last).messages.map(({ text }) => text)], [{ id: old, name: "Envelopes", project: "Shop", archived: true }, ["And for the envelopes?", "Take the wheat paste as well."]]);
  const [around] = await r.agent(office, [["read", { chat: open, around: first?.message, last: 1 }]]);
  assert.deepEqual(part(around).messages.map(({ text }) => text), ["Take the wheat paste, it comes off again."]);
});

it("tells nothing outside of what is closed, by name, by words, by list or by id, and lets those inside look out", async () => {
  const [locked, fenced] = [await r.project("Locked"), await r.fenced("Fenced")];
  await r.setPrivate(locked);
  const inside = await r.project("Inner", locked);
  await r.allow(locked);
  const out = await r.chat(shop, "Copper out", "Copper?", "The copper gutter is outside.");
  const closed = {
    "in a Private project": await r.chat(locked, "Copper one", "Copper?", "The copper gutter is in the locked one."),
    "in a project inside it": await r.chat(inside, "Copper two", "Copper?", "The copper gutter is further in."),
    "in a project with its own Agent to agent": await r.chat(fenced, "Copper three", "Copper?", "The copper gutter is fenced."),
    "Private itself": await r.chat(shop, "Copper four", "Copper?", "The copper gutter is mine alone.", { shared: false }),
    "archived in a Private project": await r.chat(locked, "Copper five", "Copper?", "The copper gutter was in the locked one."),
    "archived in a fenced project": await r.chat(fenced, "Copper six", "Copper?", "The copper gutter was fenced."),
    "archived and Private itself": await r.chat(shop, "Copper seven", "Copper?", "The copper gutter was mine alone.", { shared: false }),
  };
  for (const [what, id] of Object.entries(closed)) if (what.startsWith("archived")) await r.archive(id);
  const ids = Object.values(closed);
  const seen = async (from: string) => {
    const [words, name, list, old, nowhere, ...reads] = await r.agent(from, [["find", { words: "copper gutter" }], ["find", { words: "Copper" }], ["list", { limit: 50 }], ["list", { limit: 50, archived: true }], ["read", { chat: NOWHERE }], ...ids.map((chat) => ["read", { chat }] as const), ...ids.map((chat) => ["read", { chat, cursor: "x" }] as const)]);
    assert.match(nowhere?.error ?? "", /no such chat/);
    return { words: found(words), name: found(name), list: [...found(list), ...found(old)], nowhere: nowhere?.error, reads };
  };
  const outside = await seen(office);
  assert.deepEqual([outside.words, outside.name], [[out], [out]]);
  assert.ok(outside.list.includes(out));
  for (const [at, [what, id]] of Object.entries(closed).entries()) {
    assert.ok(!outside.list.includes(id), what);
    // Not there and not allowed are one answer.
    assert.deepEqual([outside.reads[at], outside.reads[ids.length + at]], [{ error: outside.nowhere }, { error: outside.nowhere }], what);
  }
  const within = await seen(locked);
  const theirs = [closed["in a Private project"], closed["in a project inside it"], closed["archived in a Private project"]];
  // Of the project inside, only what isn't behind a door of its own.
  assert.deepEqual(new Set(within.words), new Set([out, ...theirs]));
  assert.deepEqual(within.reads.slice(0, ids.length).map(({ value }) => value !== undefined), ids.map((id) => theirs.includes(id)));
});

it("holds back a chat that was closed since it was found", async () => {
  const id = await r.chat(shop, "Ladder", "Where is it?", "The ladder is by the gate.");
  const [first] = await r.agent(office, [["read", { chat: id }]]);
  assert.equal(part(first).messages.length, 2);
  await r.setPrivate(id);
  const [second] = await r.agent(office, [["read", { chat: id }]]);
  assert.match(second?.error ?? "", /no such chat/);
});

it("reads for one person alone, once others use the Pi", async () => {
  const id = await r.chat(shop, "Paint", "Which?", "The door paint is linseed.");
  const calls = [["find", { words: "door paint" }], ["read", { chat: id }]] as const;
  // Alone, also when an agent of hers began the turn.
  const [early] = await r.agent(office, calls);
  assert.deepEqual(found(early), [id]);

  const eve = await r.person("Eve", office);
  const refused = async (session: string, why: string) => {
    for (const { value, error } of await r.got(session)) assert.ok(value === undefined && /one person has for themselves/.test(error ?? ""), `${why}: ${error}`);
  };
  // Eve reads along in a plain chat of the office; and with nobody else let in, agents of others may still write there.
  const shared = await r.asking(office, calls);
  await r.say(shared, "Go");
  await refused(shared, "somebody else is let in");
  const mine = await r.project("Mine");
  await r.allow(mine);
  const open = await r.asking(mine, calls);
  await r.say(open, "Go");
  await refused(open, "open to agents");
  const closed = await r.asking(mine, calls, { shared: false });
  await r.say(closed, "Go");
  const [find, read] = await r.got(closed);
  assert.deepEqual([found(find), part(read).messages.length], [[id], 2]);
  // Written to by another session, nobody knows for whom.
  const told = await r.asking(mine, calls, { shared: false });
  const teller = await r.session(mine, "Teller", [callAnswer("codemode", { code: `return await tools.pi__agent_to_agent__messages__send({ session: "${told}", message: "Look for the paint." })` }), "Sent."]);
  await r.at(told, (place, ctx) => place.setRole({ party: { kind: "agent", session: teller }, role: "admin" }, ctx));
  await r.say(teller, "Tell it.");
  await refused(told, "another session's agent began it");
  // Eve's agent reads nothing, in a chat that is Private and has only her: Ann owns the Pi and is let in there all the same.
  // (That a person gets only what is theirs, `oppi-roam/test/chats.test.ts` tries.)
  const hers = await r.asking(office, calls, { shared: false }, eve);
  await r.say(hers, "Go", eve);
  await refused(hers, "the Pi's owner is let in everywhere");
});
