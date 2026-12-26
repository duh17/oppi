import assert from "node:assert/strict";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, forbidden, withAbortSignal, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SessionSearch } from "@earendil-works/pi-roam/v1/search";
import { ConversationChoice, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { openReader } from "../archived/reader.ts";
import type { JsonRecord } from "../core/oppi.js";
import { placesNow, sessionNow } from "../phone/places.ts";
import { searchSessions } from "../phone/search.ts";
import { archive, openSession } from "../phone/session.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

let pi: Roam;
let close = () => {};
let ann: PagePerson;
let eve: PagePerson;
let shop: string;
let shed: string;
before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  close = openReader(pi.server.dataDir);
  ann = await owner(pi.server, context);
  shop = await place("Shop");
  shed = await place("Shed", shop);
  eve = await person(pi.server, { name: "Eve", in: [shed as never], role: "participant" }, context);
});
after(async () => {
  close();
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const place = async (name: string, inside = GLOBAL, kind: string = Project.name, input: object = { folder: pi.server.home }) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace;
let models = 0;
const model = async (...script: string[]) => ({
  provider: await testModelProvider(pi.server, { workspace: shop as never, by: ann as never, script, name: `Faux ${(models += 1)}` }, context),
  model: "faux-1",
  thinking: "off",
});
/** A session of Ann's in `inside`: her words, and what its agent answers to each. */
const chat = async (name: string, inside: string, ...said: [words: string, ...answers: string[]][]) => {
  const session = await place(name, inside, SessionWorkspace.name, { model: await model(...said.flatMap(([, ...answers]) => answers)) });
  for (const [at, [words]] of said.entries())
    await pi.as(ann, async (ctx) => withTicks((await openSession(ctx as Ctx, session)).feed, "send")?.submit({ parts: [words], whenBusy: "followUp", requestId: `${session}-${at}` as never }, ctx));
  return session;
};
type Result = { sessionId: string; workspaceId: string; title: string; snippet?: string; session: JsonRecord };
const search = (q: string, more: Record<string, string> = {}, who = ann) =>
  pi.as(who, async (ctx) => (await searchSessions(new URLSearchParams({ q, ...more }), ctx as Ctx)).results as Result[]);
/** What a search finds once `is` holds for it: Pi Roam takes in what is said a moment later. */
const finds = async (q: string, is: (results: Result[]) => unknown, more?: Record<string, string>) => {
  for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 50))) {
    const results = await search(q, more);
    if (is(results)) return results;
    if (Date.now() > end) throw new Error(`Never found: ${JSON.stringify(results)}`);
  }
};
const ids = (results: Result[]) => results.map(({ sessionId }) => sessionId);

it("finds chats by name, the closest first, then by what was said, each once and ready to open", async () => {
  const filler = "We measured the old frame twice and wrote it all down before lunch, then went on to something else entirely. ".repeat(3);
  const [said, twice, named, exact] = [
    await chat("Tuesday", shop, [`${filler}The walnut\n\nhinge squeaks <b>again</b>. ${filler}`, "Oil it."], ["Is the walnut hinge oiled?", "Yes, the walnut hinge is."]),
    await chat("Hinge walnut table", shed, ["A walnut hinge, please.", "Fine."]),
    await chat("Order a walnut hinge", shop),
    await chat("Walnut “hinge”", shop),
  ];
  const results = await finds("Walnut hinge", (found) => found.length === 4 && found.find(({ sessionId }) => sessionId === twice)?.snippet && found.at(-1)?.snippet);
  assert.deepEqual(ids(results), [exact, named, twice, said]);
  assert.deepEqual(results.map(({ snippet }) => snippet !== undefined), [false, false, true, true]);
  const found = results[3]!;
  // Marked as an Oppi server marks it; what the message itself has of marks is none.
  assert.equal(found.snippet, "Yes, the <b>walnut</b> <b>hinge</b> is.");
  const [long] = await search("walnut squeaks");
  assert.match(long!.snippet!, /^….{0,30}The <b>walnut<\/b> hinge <b>squeaks<\/b> <\u200bb>again<\u200b\/b>\. We measured/);
  assert.ok(long!.snippet!.replaceAll(/<\/?b>/g, "").length <= 144, long!.snippet);
  assert.match((await search('"hinge squeaks"'))[0]!.snippet!, /The walnut <b>hinge squeaks<\/b> /);
  assert.deepEqual([found.title, found.workspaceId, found.session.workspaceName], ["Tuesday", shop, "Shop"]);
  assert.deepEqual(found.session, await pi.as(ann, (ctx) => sessionNow(ctx as Ctx, said)));
  // A name as it is, whatever quotes the phone types.
  assert.equal(ids(await search('walnut "hinge"'))[0], exact);
  assert.deepEqual(ids(await search("walnut hinge", { limit: "2" })), [exact, named]);
  // Right in a place, as its list of sessions.
  assert.deepEqual(ids(await search("walnut hinge", { workspaceId: shed })), [twice]);
  assert.deepEqual(ids(await search("walnut hinge", { workspaceId: [...(await pi.as(ann, placesNow)).keys()][0]! })), []);
  // Eve is let in to the shed alone.
  assert.deepEqual(ids(await search("walnut hinge", {}, eve)), [twice]);

  // One whose access ends while it is read takes no other with it.
  await pi.as(ann, async (own) => {
    const ctx = own as Ctx;
    const get = ctx.get.bind(ctx);
    Object.defineProperty(ctx, "get", {
      value: async (contract: never, params: never) => {
        if (contract === (ConversationChoice as unknown) && (params as { session: string }).session === said) throw forbidden("no more");
        return get(contract, params);
      },
    });
    const { results: left } = (await searchSessions(new URLSearchParams({ q: "walnut hinge" }), ctx)) as { results: Result[] };
    assert.deepEqual([ids(left), left[2]?.snippet !== undefined], [[exact, named, twice], true]);
  });

  await pi.as(ann, (ctx) => archive(ctx as Ctx, said));
  await pi.as(ann, (ctx) => archive(ctx as Ctx, named));
  // Then after the open ones.
  assert.deepEqual(ids(await search("walnut hinge")), [exact, twice, named, said]);
});

it("finds what a subagent said, opens it, and says when it is archived", async () => {
  const scout = await model("The cistern leaks at the zinc seam.");
  const spawn = callAnswer("codemode", { code: `return await tools.pi__subagents__tools__spawn(${JSON.stringify({ name: "scout", task: "Look at the roof.", model: scout })})` });
  const session = await chat("Roof", shed, ["Send somebody up.", spawn, "Sent."]);
  // Its report is in the session's own chat too.
  const results = await finds("zinc seam", (found) => found.length === 2);
  const found = results.find(({ sessionId }) => sessionId !== session);
  assert.deepEqual([found?.title, found?.workspaceId, found?.session.parentSessionId, found?.snippet], ["scout", shed, session, "The cistern leaks at the <b>zinc</b> <b>seam</b>."]);
  assert.equal((await pi.as(ann, (ctx) => openSession(ctx as Ctx, found!.sessionId))).subagentName, "scout");
  await pi.as(ann, (ctx) => archive(ctx as Ctx, found!.sessionId));
  await finds("zinc seam", (now) => now.some(({ sessionId, snippet }) => sessionId === found!.sessionId && snippet === "Archived · The cistern leaks at the <b>zinc</b> <b>seam</b>."));
});

it("takes any query", async () => {
  const session = await chat("Ω — 50% off!", shop, ['He said "sold out" - c++ (AND) x*', "Noted."]);
  const all = "He said sold out c++ AND x*";
  await finds(all, (results) => ids(results).includes(session));
  for (const q of ['"sold out"', "“sold - out”", "sold out ".repeat(400), "ω 50%", "!"]) assert.ok(ids(await search(q)).includes(session), q);
  for (const q of ["", "  ", "\0", '"', "sold NOT out", "x".repeat(5_000), "(", "\ud800"]) assert.ok(!ids(await search(q)).includes(session), JSON.stringify(q));
  // As an Oppi server takes them: a phrase, and one or the other.
  for (const q of ['"he said sold"', "zzz OR sold out", 'zzz OR "sold out', "sold OR"]) assert.ok(ids(await search(q)).includes(session), q);
  for (const q of ['"out sold"', "sold zzz OR yyy", "sold or yyy"]) assert.ok(!ids(await search(q)).includes(session), q);
  const [ways, asked] = [await chat("다리 고치기", shop, ["Schöne Brücke, 다리가 が", "Yes."]), ["다리가", "が", "schone BRÜCKE", "다리 고치기"]];
  await finds("Brücke", (results) => ids(results).includes(ways));
  for (const q of asked) assert.ok(ids(await search(q)).includes(ways), q);
  // Whole words, whatever their accents and case.
  assert.equal((await search("schone が")).find(({ sessionId }) => sessionId === ways)?.snippet, "<b>Schöne</b> Brücke, 다리가 <b>が</b>");
  assert.ok((await search("o")).length > 0);
  for (const limit of ["0", "-1", "x", "9999", "1.5"]) assert.ok((await search("o", { limit })).length > 0, limit);
});

it("cuts and marks a snippet at whole characters", async () => {
  const family = "👩‍👩‍👧";
  const session = await chat("Pets", shop, [`zebrafish a${"😀".repeat(100)}`, "One."], [`okapi\u200d${family} ab ${family.repeat(30)}`, "Two."]);
  const snippet = async (q: string) => (await finds(q, (results) => ids(results).includes(session))).find(({ sessionId }) => sessionId === session)!.snippet!;
  const [half, joined] = [await snippet("zebrafish"), await snippet("okapi")];
  assert.equal(half, `<b>zebrafish</b> a${"😀".repeat(64)}…`);
  // Nothing joins on to a mark, and no family is cut apart.
  assert.ok(joined.startsWith(`<b>okapi\u200d</b>${family} ab ${family}`), joined);
  assert.ok(joined.endsWith(`${family}…`), joined);
});

it("asks Pi Roam for each word once, however often it was typed", async () => {
  await pi.as(ann, async (own) => {
    const ctx = own as Ctx;
    const get = ctx.get.bind(ctx);
    const asked: string[] = [];
    const search = async ({ query }: { query: string }) => (asked.push(query), []);
    Object.defineProperty(ctx, "get", { value: async (contract: never, params: never) => (contract === (SessionSearch as unknown) ? { search } : get(contract, params)) });
    for (const q of ["the ".repeat(60), "The THE, “the”", "a OR b OR c OR d OR e", `${"word".repeat(60)} no`, "ab ".repeat(3) + "cd ".repeat(90)]) await searchSessions(new URLSearchParams({ q }), ctx);
    assert.deepEqual(asked.map((query) => query.toLowerCase()), ["the", "the", "a", "b", "c", "d", "ab cd"]);
  });
});

it("searches one at a time, and never for a phone that hung up while it waited", async () => {
  const asked: string[] = [];
  let finish = () => {};
  const search = ({ query }: { query: string }) => (asked.push(query), new Promise((resolve) => (finish = () => resolve([]))));
  const typing = (q: string, phone = new AbortController()) => ({
    hangUp: () => phone.abort(new Error("hung up")),
    answer: pi.server.host.root(async (own) => {
      const ctx = own as Ctx;
      const get = ctx.get.bind(ctx);
      Object.defineProperty(ctx, "get", { value: async (contract: never, params: never) => (contract === (SessionSearch as unknown) ? { search } : get(contract, params)) });
      return searchSessions(new URLSearchParams({ q }), ctx);
    }, withAbortSignal(phone.signal, context), { principal: ann }).then(() => "answered", () => "ended"),
  });
  const wait = async (count: number) => {
    for (const end = Date.now() + 10_000; asked.length < count && Date.now() < end; ) await new Promise((resolve) => setTimeout(resolve, 10));
  };
  const first = typing("zin");
  await wait(1);
  const [second, third] = [typing("zinc"), typing("zinc seam")];
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.deepEqual(asked, ["zin"]);
  // Heard of only once the first is done, as when SQLite keeps everything waiting.
  finish();
  first.hangUp();
  second.hangUp();
  await wait(2);
  finish();
  assert.deepEqual([asked, await second.answer, await third.answer], [["zin", "zinc seam"], "ended", "answered"]);
});

it("says that only names were searched, and stops when the phone hangs up", async () => {
  const session = await chat("Copper pipe", shop);
  const phone = new AbortController();
  await pi.server.host.root(async (own) => {
    const ctx = own as Ctx;
    const get = ctx.get.bind(ctx);
    /** Has `search` stand in for Pi Roam's. */
    const stand = (search: () => unknown) =>
      Object.defineProperty(ctx, "get", { configurable: true, value: async (contract: never, params: never) => (contract === (SessionSearch as unknown) ? search() : get(contract, params)) });
    const failing = () => ({ search: () => Promise.reject(new Error("no index")) });
    // As a Pi without the plugin that searches.
    const never = () => new Promise(() => {});
    for (const search of [failing, never]) {
      stand(search);
      const { results } = (await searchSessions(new URLSearchParams({ q: "copper" }), ctx, 50)) as { results: Result[] };
      assert.deepEqual(results.map(({ sessionId, snippet }) => [sessionId, /only names/.test(snippet!)]), [[session, true]]);
      await assert.rejects(searchSessions(new URLSearchParams({ q: "never named" }), ctx, 50), /only names/);
    }
    const asked = searchSessions(new URLSearchParams({ q: "copper" }), ctx);
    setTimeout(() => phone.abort(new Error("hung up")), 50);
    await assert.rejects(asked, /hung up/);
  }, withAbortSignal(phone.signal, context), { principal: ann }).catch((error: unknown) => assert.match(String(error), /hung up/));
});
