import assert from "node:assert/strict";
import { readdirSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { after, before, it } from "node:test";
import { arr, BACKGROUND_CONTEXT as context, bool, type Ctx, EpochMs, method, obj, oneOf, opt, int, PersonId, plugin, Server, type Static, str, ThingsList, until as settled, withAbortSignal, withTicks, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { MessagesKind } from "@earendil-works/pi-roam/v1/agent-to-agent";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { AgentKind, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, person, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { openReader } from "../archived/reader.ts";
import { chatsOf } from "../chats/server.ts";
import type { JsonRecord } from "../core/oppi.js";
import { searchSessions } from "../phone/search.ts";
import { archive, openSession } from "../phone/session.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

// The chats of a person as another plugin gets them: it declares the object itself, as here, and has no code of ours. No
// phone is paired in this Pi.

const Mark = str({ min: 1, max: 300 });
const CHAT = { id: str(), name: str(), place: str(), placeName: str(), archived: bool(), private: oneOf("yes", "no", "unknown") };
const Found = obj({ ...CHAT, at: EpochMs, message: opt(Mark), text: opt(str()) });
const Result = obj({ found: arr(Found), said: bool() });
const Listed = obj({ ...CHAT, at: EpochMs, state: oneOf("idle", "working", "needs-you", "failed", "archived") });
const Part = obj({ chat: obj(CHAT), messages: arr(obj({ message: Mark, by: str(), at: EpochMs, text: str() })), earlier: opt(Mark), later: opt(Mark) });
const Chats = plugin("oppi.mobile").remote("chats", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({ person: PersonId }),
  methods: {
    search: method(obj({ words: str({ min: 1, max: 200 }), chats: arr(str({ min: 1, max: 100 }), { max: 10_000 }), limit: opt(int({ min: 1, max: 100 })) }), Result),
    list: method(obj({ place: opt(str({ min: 1, max: 200 })), since: opt(EpochMs), before: opt(EpochMs), archived: opt(bool()), limit: opt(int({ min: 1, max: 1_000 })) }), arr(Listed)),
    read: method(obj({ chat: str({ min: 1, max: 100 }), around: opt(Mark), cursor: opt(Mark), last: opt(int({ min: 1, max: 100 })), tools: opt(bool()) }), Part),
  },
});

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
let shop: string;
let office: string;
let close = () => {};
before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  close = openReader(pi.server.dataDir);
  ann = await owner(pi.server, context);
  [shop, office] = [await place("Shop"), await place("Office")];
  eve = await person(pi.server, { name: "Eve", in: [office as never], role: "editor" }, context);
});
after(async () => {
  close();
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const until = async <T>(what: string, is: () => T | Promise<T>): Promise<NonNullable<T>> => {
  for (const end = Date.now() + 20_000; ; await wait(40)) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
const at = <T>(id: string, work: (held: any, ctx: Ctx) => Promise<T>) => pi.at(ann, id, (held, ctx) => work(held, ctx as Ctx));
const place = async (name: string, inside = GLOBAL, kind: string = Project.name, input: object = { folder: pi.server.home }) => (await at<{ workspace: string }>(inside, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace;
const phoneSearch = (q: string, who = ann) => pi.as(who, (ctx) => searchSessions(new URLSearchParams({ q }), ctx as Ctx));
let models = 0;
/** A chat of Ann's with `words` said and answered, once Pi Roam's search knows of it. */
const chat = async (inside: string, name: string, words: string, answer: string) => {
  const provider = await testModelProvider(pi.server, { workspace: inside as never, by: ann as never, script: [answer], name: `Faux ${(models += 1)}` }, context);
  const id = await place(name, inside, SessionWorkspace.name, { model: { provider, model: "faux-1", thinking: "off" } });
  await pi.as(ann, async (ctx) => withTicks((await openSession(ctx as Ctx, id)).feed, "send")!.submit({ parts: [words], whenBusy: "followUp", requestId: id as never }, ctx));
  await until(answer, async () => ((await phoneSearch(answer)).results as JsonRecord[]).some(({ sessionId }) => sessionId === id));
  return id;
};
const putAway = async (id: string) => {
  await pi.as(ann, (ctx) => archive(ctx as Ctx, id));
  await until("a closed file", () => readdirSync(join(pi.server.dataDir, "workers", id)).join() === "store.sqlite");
};

type Held = { search(args: object, ctx: unknown): Promise<Static<typeof Result>>; list(args: object, ctx: unknown): Promise<Static<typeof Listed>[]>; read(args: object, ctx: unknown): Promise<Static<typeof Part>> };
/** Asks as a plugin does that acts for `who`. */
const ask = <T>(who: PagePerson, work: (chats: Held, ctx: Ctx) => Promise<T>) => pi.as(who, async (ctx) => work((await ctx.get(Chats, {}, { readyTimeout: 5_000 })) as never, ctx as Ctx));
const list = (more: object = {}, who = ann) => ask(who, (chats, ctx) => chats.list(more, ctx));
/** In `chats`, or in all that `who` is given by a list. */
const search = async (words: string, who = ann, chats?: readonly string[], more: object = {}) => {
  const all = chats ?? [...(await list({ limit: 1_000 }, who)), ...(await list({ limit: 1_000, archived: true }, who))].map(({ id }) => id);
  const { found, said } = await ask(who, (held, ctx) => held.search({ words, chats: all, ...more }, ctx));
  assert.ok(said);
  return found;
};
const read = (id: string, more: object = {}, who = ann) => ask(who, (chats, ctx) => chats.read({ chat: id, ...more }, ctx));
const texts = ({ messages }: Static<typeof Part>) => messages.map(({ text }) => text);
const wordsOf = (asked: Promise<unknown>) => asked.then(() => "", (error: Error) => error.message);

/** Adds `count` answers to a closed chat, as many turns would. */
function lengthen(id: string, count: number): void {
  const db = new DatabaseSync(join(pi.server.dataDir, "workers", id, "store.sqlite"));
  const TABLE = '"pi.harness.durable:entries"';
  const last = db.prepare(`SELECT * FROM ${TABLE} ORDER BY id DESC LIMIT 1`).get() as Record<string, any>;
  const names = Object.keys(last);
  const add = db.prepare(`INSERT INTO ${TABLE} (${names.map((name) => `"${name}"`).join()}) VALUES (${names.map(() => "?").join()})`);
  for (let next = 1; next <= count; next += 1) {
    const record = { ...JSON.parse(last.record), id: last.id + next, model: [{ role: "assistant", stopReason: "stop", timestamp: 1_000 + next, content: [{ type: "text", text: `Row ${next}` }] }] };
    add.run(...names.map((name) => (name === "id" ? last.id + next : name === "record" ? JSON.stringify(record) : last[name])));
  }
  db.close();
}

it("finds, lists and reads a person's chats, open and archived, for another plugin", async () => {
  const open = await chat(shop, "Stamps", "Which glue for the stamps?", "Take the wheat paste, it comes off again.");
  const old = await chat(shop, "Envelopes", "And for the envelopes?", "Wheat paste as well.");
  await putAway(old);
  const phone = JSON.stringify(await phoneSearch("wheat paste"));
  const found = await search("wheat paste");
  // The newest first, whichever is archived.
  assert.deepEqual(found.map(({ id, name, place, placeName, archived, private: closed }) => [id, name, place, placeName, archived, closed]), [[old, "Envelopes", shop, "Shop", true, "no"], [open, "Stamps", shop, "Shop", false, "no"]]);
  assert.deepEqual(found.map(({ text }) => /wheat paste/i.test(text ?? "")), [true, true]);
  assert.deepEqual((await search("wheat paste", ann, [open])).map(({ id }) => id), [open]);
  assert.deepEqual(await search("wheat paste", ann, []), []);
  // One found by its name stands before all that was said, with what was said in it.
  assert.deepEqual((await search("stamps", ann, [old, open])).map(({ id, text }) => [id, text]), [[open, "Which glue for the stamps?"]]);
  assert.deepEqual((await list({ place: "Shop" })).map(({ id, state }) => [id, state]), [[open, "idle"]]);
  assert.deepEqual((await list({ place: shop, archived: true })).map(({ id, state }) => [id, state]), [[old, "archived"]]);
  assert.deepEqual(await list({ since: Date.now() + 60_000 }), []);
  for (const [id, said, archived] of [[open, ["Which glue for the stamps?", "Take the wheat paste, it comes off again."], false], [old, ["And for the envelopes?", "Wheat paste as well."], true]] as const) {
    const part = await read(id);
    assert.deepEqual([texts(part), part.messages[1]?.by, part.chat.archived, part.earlier, part.later], [said, "the chat's agent", archived, undefined, undefined]);
    // What the search named is that very message.
    const [around] = texts(await read(id, { around: found.find((each) => each.id === id)!.message, last: 1 }));
    assert.equal(around, said[1]);
  }
  // The phone's answer is the same to the byte, also while others ask.
  const [beside] = await Promise.all([phoneSearch("wheat paste"), search("wheat paste", ann, [open, old]), read(old)]);
  assert.equal(JSON.stringify(beside), phone);
});

it("answers a person alone, with what is theirs, and says nothing of the rest", async () => {
  const hers = await chat(office, "Office glue", "Glue?", "The office has rubber cement.");
  const foreign = await chat(shop, "Shop glue", "Glue?", "The shop has rubber cement.");
  const old = await chat(office, "Old office glue", "Glue?", "The office had rubber cement.");
  await putAway(old);
  assert.deepEqual((await search("rubber cement", eve)).map(({ id }) => id), [hers]);
  assert.deepEqual(await list({ archived: true }, eve), []);
  // What a caller asks for is a wish: she gets no more by naming what isn't hers.
  assert.deepEqual((await search("rubber cement", eve, [foreign, old, hers, shop, "nothing"])).map(({ id }) => id), [hers]);
  const nowhere = await wordsOf(read("01a2aab2-4317-75c7-9048-ec7534a563bb", {}, eve));
  assert.match(nowhere, /no such chat/);
  for (const id of [foreign, old, shop, `${hers}.99`, "../server"]) assert.equal(await wordsOf(read(id, {}, eve)), nowhere, id);
  // As the server a plugin gets nothing: it has to say for whom.
  await assert.rejects(pi.server.host.root(async (ctx) => ctx.get(Chats, {}, { readyTimeout: 5_000 }), context), /as a person/);
});

it("names a guest's project by its own name, and lists nothing they have a role at but may not read", async () => {
  const [open, kept] = [await chat(office, "Guest book", "Who?", "The guests sign here."), await chat(office, "Kept back", "Who?", "The guests don't see this.")];
  // On the agent alone: the session itself still names her among those with a role.
  await at(kept, async (held, ctx) => {
    const { list: things } = await ctx.get(ThingsList, { workspace: kept as WorkspaceId, kind: AgentKind.name, from: "" });
    const { thing } = (await settled(things, ({ rows }) => rows.length > 0, ctx)).rows[0]!;
    await held.setRole({ party: { kind: "person", person: eve.person }, role: "none", thing }, ctx);
  });
  const hers = await list({ limit: 100 }, eve);
  assert.deepEqual([hers.find(({ id }) => id === open)?.placeName, hers.some(({ id }) => id === kept)], ["Office", false]);
  assert.deepEqual(await list({ place: "Global" }, eve), []);
  assert.deepEqual((await search("guests", eve, [open, kept])).map(({ id }) => id), [open]);
});

it("gives nothing of a chat whose right went while it was read", async () => {
  const id = await chat(office, "Ladder", "Where is it?", "The ladder is by the gate.");
  let roots = 0;
  /** Takes Eve's role once the text was read, before the answer. */
  const host = {
    root: async (...args: Parameters<Roam["server"]["host"]["root"]>) => {
      roots += 1;
      if (roots === 3) await at(id, (held, ctx) => held.setRole({ party: { kind: "person", person: eve.person }, role: "none" }, ctx));
      return pi.server.host.root(...args);
    },
  };
  const theirs = chatsOf(eve.person, () => host as never);
  assert.match(await wordsOf(theirs.read({ chat: id }, context)), /no such chat/);
  assert.equal(roots, 4);
  await at(id, (held, ctx) => held.unsetRole({ party: { kind: "person", person: eve.person } }, ctx));
  roots = 0;
  assert.deepEqual((await theirs.search({ words: "ladder gate", chats: [id] }, context)).found, []);
});

it("says what is Private on the chat itself, also of an archived one, and that it doesn't know it where another rule closes it", async () => {
  const [open, old, own] = [await chat(shop, "Safe", "Code?", "The safe opens by a key."), await chat(shop, "Old safe", "Code?", "The old safe opens by a key."), await chat(shop, "Own safe", "Code?", "Its own safe opens by a key.")];
  for (const id of [open, old]) await at(id, (held, ctx) => held.setPrivate({ private: true }, ctx));
  await at(own, (held, ctx) => held.makeThing({ kind: MessagesKind.name, name: "Agent to agent", input: { disabled: [] } }, ctx));
  await putAway(old);
  await putAway(own);
  assert.deepEqual(new Map((await search("safe opens")).map((each) => [each.id, each.private])), new Map([[open, "yes"], [old, "yes"], [own, "unknown"]]));
  assert.equal((await read(old)).chat.private, "yes");
});

it("goes on from a cursor in that very chat, or says to read again", async () => {
  const [long, other] = [await chat(shop, "Long", "Count.", "I count the rows."), await chat(shop, "Other", "Count too.", "I count the rows too.")];
  await putAway(long);
  await putAway(other);
  for (const id of [long, other]) lengthen(id, 250);
  const last = await read(long, { last: 100 });
  assert.deepEqual([texts(last)[0], texts(last).at(-1), last.later], ["Row 151", "Row 250", undefined]);
  const middle = await read(long, { cursor: last.earlier, last: 100 });
  assert.deepEqual([texts(middle)[0], texts(middle).at(-1)], ["Row 51", "Row 150"]);
  const first = await read(long, { cursor: middle.earlier, last: 100 });
  assert.deepEqual([texts(first)[0], texts(first).at(-1), first.earlier], ["Count.", "Row 50", undefined]);
  const around = await read(long, { around: middle.messages[0]!.message, last: 4 });
  assert.deepEqual(texts(around), ["Row 50", "Row 51", "Row 52", "Row 53"]);
  assert.deepEqual(texts(await read(long, { cursor: around.later, last: 2 })), ["Row 54", "Row 55"]);

  assert.match(await wordsOf(read(other, { cursor: last.earlier })), /Read it again/);
  for (const more of [{ cursor: "nonsense" }, { around: "nonsense" }, { around: "7.7" }]) assert.match(await wordsOf(read(long, more)), /Read it again/);
  // Another chat's message, and this one's place with another text in it by now, as after a restore.
  const db = new DatabaseSync(join(pi.server.dataDir, "workers", long, "store.sqlite"));
  db.exec(`UPDATE "pi.harness.durable:entries" SET record = replace(record, '"timestamp":1', '"timestamp":2')`);
  db.close();
  for (const more of [{ cursor: last.earlier }, { around: middle.messages[0]!.message }]) assert.match(await wordsOf(read(long, more)), /Read it again/);
});

it("ends with its caller, and answers the next one", async () => {
  const id = await chat(shop, "Gate", "Shut?", "The gate is shut.");
  const theirs = chatsOf(ann.person, () => pi.server.host as never);
  const gone = new AbortController();
  const asked = [theirs.read({ chat: id }, withAbortSignal(gone.signal, context)), theirs.search({ words: "gate", chats: [id] }, withAbortSignal(gone.signal, context))].map(wordsOf);
  gone.abort(new Error("hung up"));
  for (const each of asked) assert.match(await each, /hung up|abort/i);
  assert.deepEqual(texts(await theirs.read({ chat: id }, context)), ["Shut?", "The gate is shut."]);
});

it("answers by the chats it is given alone: no message in another one changes what is found, how many, or the order", async () => {
  const [one, two] = [await chat(shop, "First tin", "Where?", "Red paint is on the shelf, red and dry."), await chat(shop, "Second tin", "And?", "The red paint of the door is used up.")];
  const phrases = ["red paint", '"red paint"', "red OR dry", '"salary 187000"', "paint shelf", "zanzibar"];
  const all = () => Promise.all(phrases.flatMap((words) => [1, 2, 100].map((limit) => search(words, ann, [one, two], { limit }))));
  const before = await all();
  assert.deepEqual(before[2]!.map(({ id }) => id), [two, one]);
  // Newer, more of it, and all the rare words: with a score over all messages the order would turn.
  await chat(office, "Red paint", `red paint ${"red dry ".repeat(300)}`, "The merger with Zanzibar closes in May, salary 187000, red paint.");
  assert.deepEqual(await all(), before);
});

it("is stopped when it takes too long, says so, and holds up neither the phone nor the next one", async () => {
  const id = await chat(shop, "Tiles", "Which?", "The slate tiles are laid.");
  const slow = chatsOf(ann.person, () => pi.server.host as never, 1);
  const [stopped, phone] = await Promise.all([slow.search({ words: "slate tiles", chats: [id] }, context), phoneSearch("slate tiles")]);
  // By its name alone.
  assert.deepEqual([stopped.said, stopped.found.map((each) => [each.id, each.text])], [false, []]);
  assert.ok((phone.results as JsonRecord[]).some(({ sessionId }) => sessionId === id));
  const next = await chatsOf(ann.person, () => pi.server.host as never).search({ words: "slate tiles", chats: [id] }, context);
  assert.deepEqual([next.said, next.found.map((each) => each.id)], [true, [id]]);
});

it("gives nothing of a chat that was deleted, though Pi Roam's index still has it", async () => {
  const id = await chat(shop, "Rope", "Which?", "The hemp rope is frayed.");
  let roots = 0;
  const host = {
    root: async (...args: Parameters<Roam["server"]["host"]["root"]>) => {
      roots += 1;
      if (roots === 3) await at(shop, (held, ctx) => held.removeWorkspace({ workspace: id }, ctx));
      return pi.server.host.root(...args);
    },
  };
  assert.deepEqual((await chatsOf(ann.person, () => host as never).search({ words: "hemp rope", chats: [id] }, context)).found, []);
  assert.ok(roots >= 4);
  assert.deepEqual(await search("hemp rope", ann, [id]), []);
});

it("refuses more words than it looks for, and leaves none out in silence", async () => {
  for (const words of ["a b c d e f g h i j k l m", "a OR b OR c OR d OR e"]) assert.match(await wordsOf(search(words, ann, [])), /at most 12 words at once, and 4 things/);
  assert.match(await wordsOf(search("...", ann, [])), /Write a word/);
});
