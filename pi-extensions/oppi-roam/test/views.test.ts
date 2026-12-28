// Views other plugins add to the app, by the public registry alone: a made-up plugin on a real Pi Roam, and phones that open
// its pages.

import assert from "node:assert/strict";
import { after, before, beforeEach, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, untilAborted, Workspace } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, person, type PagePerson } from "@earendil-works/pi-roam/v1/testing";
import { Views } from "../contract.ts";
import type { JsonRecord } from "../core/oppi.js";
import { archive } from "../phone/session.ts";
import { version1 } from "../phone/version-1.ts";
import { CHAT_INDEX_ID, type Checked, composeViews, DRAWS_PILLS, listed, SIDEBAR_INDEX_ID, viewsFor, viewsNow } from "../phone/views.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

type At = { session?: string; conversation?: string; page: string; draws: string[] };
type Run = { at: At; ctx: Ctx; tell: (page: unknown) => void };
type View = Record<string, unknown>;

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
let shop: string;
let chat: string;
/** The runs of the made-up view's page, the newest last. */
const runs: Run[] = [];
const ID = "acme.almanac";
const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const until = async <T>(what: string, is: () => T | Promise<T>): Promise<NonNullable<T>> => {
  for (const end = Date.now() + 10_000; ; await wait(20)) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
const page = (title: string, ...rows: object[]) => ({ title, sections: [{ id: "moon", rows }] });
const HOST_FILE = "oppi://file?host=1&path=~/notes/a.md";
const TILE = { kind: "item", id: "t", title: "Moon" };
const tiles = (link: string) => ({ title: "Moon", sections: [{ id: "moon", layout: "tiles", rows: [{ ...TILE, link }] }] });
/** A view whose page `work` tells. */
const view = (work: (run: Run) => unknown = ({ tell, at }) => tell(page(`Moon, ${at.page}`)), more: View = {}): View => ({
  id: ID,
  title: "Almanac",
  icon: "calendar",
  places: ["chat.menu"],
  page: async (at: At, tell: Run["tell"], ctx: Ctx) => {
    const run = { at, tell, ctx };
    runs.push(run);
    await work(run);
    await untilAborted(ctx);
  },
  ...more,
});
let now: ReturnType<typeof viewsNow>;
const views = () => now.value;
/** The other plugins' views Oppi takes. */
const theirs = () => [...views().values()].filter((each) => !each.own);
/** Has the plugin give `given`, and waits until Oppi has as many of them as it takes. */
const give = async (given: unknown, taken: number) => {
  const world = (globalThis as unknown as { almanac: { views: unknown; changed: () => void } }).almanac;
  world.views = given;
  const composed = pi.server.host.usableRegistry(Views)!;
  const before = composed.value;
  world.changed();
  await until("the views", () => composed.value !== before && theirs().length === taken);
};
const reports = () =>
  pi.errors().flatMap((each) => {
    const { error } = each as unknown as { error?: { kind: string; message: string; plugins: string[] } };
    return error?.kind === "registry_conflict" ? [error.message] : [];
  });
const open = async (who: PagePerson, name = "list", at = chat) => (await pi.phone(who)).watch(ID, name, ["cards"], `session:${at}`);
const isGone = (_value: unknown, frame: JsonRecord) => frame.type === "ended" && frame.reason === "gone";
const listing = () => pi.as(ann, async (ctx) => listed(await viewsFor(now, views().values(), ctx as Ctx)));

before(async () => {
  pi = await roam("almanac");
  now = viewsNow(pi.server.host.usableRegistry(Views)!, pi.server.host.usableRegistry(ServerRuntime)!);
  ann = await owner(pi.server, context);
  const make = async (kind: string, name: string, under: string, input: object = {}) => (await pi.at(ann, under, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace;
  shop = await make(Project.name, "Workshop", GLOBAL, { folder: pi.server.home });
  chat = await make(SessionWorkspace.name, "Moon garden", shop);
  eve = await person(pi.server, { name: "Eve", in: [], role: "viewer" }, context);
});
beforeEach(() => void runs.splice(0));
after(() => pi.close());

it("lists them for the chat's menu, in order, and never among a chat's pills", async () => {
  await give([view(undefined, { id: `${ID}.tides`, title: "Tides", icon: "gauge.with.dots.needle.50percent", order: 2, size: "wide" }), view()], 2);
  const { chat: rows, capability } = await listing();
  assert.deepEqual(rows.map(({ id }) => id), ["oppi.subagents", `${ID}.tides`, ID]);
  assert.deepEqual(rows.slice(1), [
    { id: `${ID}.tides`, title: "Tides", icon: "gauge.with.dots.needle.50percent", order: 2, scopes: ["session"], at: "chat", opens: "pane", size: "wide", inMenu: true, lockedWhole: true },
    { id: ID, title: "Almanac", icon: "calendar", order: 100, scopes: ["session"], at: "chat", opens: "pane", size: "regular", inMenu: true, lockedWhole: true },
  ]);
  assert.ok((capability as { screens: { entries: string[] } }).screens.entries.includes(ID));
  const index = await (await pi.phone(ann)).watch(CHAT_INDEX_ID, "list", [], `session:${chat}`).until(({ title }) => title === "Chat");
  assert.equal(JSON.stringify(index).includes(ID), false);
  assert.deepEqual(runs, []);
});

it("leaves out a wrong one alone, and says why", async () => {
  const before = reports().length;
  const broken = Object.defineProperty({ ...view() }, "title", { enumerable: true, get: () => { throw new Error("no"); } });
  await give([
    view(undefined, { id: "oppi.subagents" }), view(undefined, { id: "Almanac" }), view(undefined, { id: "oppi" }), view(undefined, { title: "" }), view(undefined, { title: "x".repeat(41) }), view(undefined, { title: "a\nb" }),
  ], 0);
  await give([view(undefined, { icon: "moon.zzz" }), view(undefined, { order: "1" }), view(undefined, { size: "huge" }), view(undefined, { page: undefined }), view(undefined, { places: undefined }), view(undefined, { places: ["chat.roof"] }), null], 0);
  // In a menu one would read backwards, the other as another view's.
  await give([view(undefined, { id: `${ID}.back`, title: "Al\u202Emanac" }), view(undefined, { id: `${ID}.gap`, title: "Alma\u200Bnac" }), 7, broken, view(undefined, { places: ["chat.menu", "chat.roof"] }), view()], 1);
  const said = reports().slice(before);
  for (const words of [`"${ID}.back" needs a title`, `"${ID}.gap" needs a title`, '"oppi.subagents" needs an id', '"Almanac" needs an id', '"oppi" needs an id', "at most 40 characters", '"moon.zzz", which the app doesn\'t know', "an order that is no number", "a size other than", "no page function", "names no places", "names no place there is", "is no object", "can't be read", "doesn't know: chat.roof", "is given twice"])
    assert.ok(said.some((each) => each.includes(words)), words);
  assert.deepEqual(theirs().map(({ id }) => id), [ID]);
});

it("takes a view only by its plugin's own name", async (test) => {
  const log = test.mock.method(console, "error", () => {});
  await give([view(undefined, { id: "pi.coding.git", title: "Git" }), view(undefined, { id: "acme.almanacs" }), { ...view(undefined, { id: `${ID}.sly` }), [Symbol.for("oppi.mobile.own-view")]: { act: async () => undefined } }, view()], 1);
  assert.deepEqual([...views().keys()].filter((id) => !id.startsWith("oppi.")), [ID]);
  assert.ok(log.mock.calls.some(({ arguments: words }) => words.map(String).join(" ").includes('"pi.coding.git" of acme.almanac needs an id')));
  // Told once, however often it is looked at.
  const told = log.mock.callCount();
  theirs();
  assert.equal(log.mock.callCount(), told);
  await (await pi.phone(ann)).watch("pi.coding.git", "list", [], `session:${chat}`).until(isGone);
});

it("takes a view by a name without a dot, for a plugin that has one", () => {
  const composed = composeViews([{ plugin: "moon", value: view(undefined, { id: "moon" }) }] as never, { report: ({ message }) => assert.fail(message) });
  const rows = { all: [{ plugin: "moon", switch: {}, manifest: { name: "moon" } }] };
  assert.deepEqual([...viewsNow({ value: composed } as never, { value: { plugins: { rows: () => rows } } } as never).value.keys()], ["moon"]);
});

it("takes eight views of one plugin, and only what it knows of each", async () => {
  const odd: View = view(undefined, { note: "x" });
  odd.self = odd;
  await give([odd, ...Array.from({ length: 3000 }, (_, n) => view(undefined, { id: `${ID}.n${n}` }))], 8);
  assert.ok(reports().some((each) => each.includes("more than 8 views")));
  // What tells open apps that the menu is another reads all of it.
  assert.doesNotThrow(() => JSON.stringify(theirs()));
  assert.ok(!("note" in views().get(ID)!));
});

it("runs a page only while it is open, as its person, live, and ends it with the phone's watch", async () => {
  await give(view(), 1);
  await wait(100);
  assert.equal(runs.length, 0);
  const watch = await open(ann);
  await watch.until(({ title }) => title === "Moon, list");
  const [run] = runs;
  assert.deepEqual([run!.at, (run!.ctx.principal as { person?: string }).person], [{ session: chat, page: "list", draws: ["cards"], anyFile: true }, ann.person]);
  const name = await run!.ctx.get(Workspace, { workspace: chat as never });
  assert.equal(name.info.value.name, "Moon garden");
  run!.tell(page("Waxing"));
  await watch.until(({ title }) => title === "Waxing");
  // Many at once reach the phone as few, the last of them for sure.
  for (let n = 0; n < 500; n += 1) run!.tell(page(`Night ${n}`));
  await watch.until(({ title }) => title === "Night 499");
  assert.ok(watch.frames().length <= 5, String(watch.frames().length));
  const second = await open(ann, "month/2");
  await second.until(({ title }) => title === "Moon, month/2");
  watch.end();
  await until("the end", () => run!.ctx.abortSignal?.aborted);
  assert.equal(runs[1]!.ctx.abortSignal?.aborted, false);
  second.end();
  await until("the end of the other", () => runs[1]!.ctx.abortSignal?.aborted);
  assert.equal(runs.length, 2);
});

it("gives nobody a page of a chat they may not read, also not any longer", async () => {
  await give(view(), 1);
  await (await open(eve)).until(isGone);
  await (await open(ann, "list", "01a2a000-0000-7000-8000-000000000000")).until(isGone);
  await (await open(ann, "list", shop)).until(isGone);
  await (await open(ann, "list", `${chat}.9`)).until(isGone);
  assert.equal(runs.length, 0);
  const role = (rung: string) => pi.at(ann, shop, (held, ctx) => (held as any).setRole({ party: { kind: "person", person: eve.person }, role: rung }, ctx));
  await role("viewer");
  const watch = await until("Eve's page", async () => {
    const now = await open(eve);
    return (await now.until((value, frame) => value.title === "Moon, list" || isGone(value, frame))) && now.frames().at(-1)?.type === "value" && now;
  });
  await role("none");
  await watch.until(isGone);
  assert.equal(runs.at(-1)!.ctx.abortSignal?.aborted, true);
});

it("says that there is no such page, and keeps one that doesn't change without asking again", async () => {
  const quiet = (work: (run: Run) => void) => ({ ...view(), page: async (at: At, tell: Run["tell"], ctx: Ctx) => { const run = { at, tell, ctx }; runs.push(run); work(run); } });
  await give(quiet(({ at, tell }) => { if (at.page === "list") tell(page("Still")); }), 1);
  await (await open(ann, "elsewhere")).until(isGone);
  for (const wrong of ["a/b/c/d", "", "a//b"]) await (await open(ann, wrong)).until(isGone);
  assert.equal(runs.length, 1);
  const watch = await open(ann);
  await watch.until(({ title }) => title === "Still");
  await wait(1000);
  assert.deepEqual([runs.length, watch.frames().length], [2, 1]);
});

it("sends only what the app can draw, says why not, and keeps the last good page", async (test) => {
  const log = test.mock.method(console, "error", () => {});
  const said = () => log.mock.calls.map(({ arguments: words }) => words.map(String).join(" ")).join("\n");
  const cyclic: JsonRecord = page("Round");
  cyclic.self = cyclic;
  const wrongs: [string, unknown][] = [
    ["no title", { sections: [] }], ["is used twice", page("x", TILE, TILE)], ["the budget is", page("x", { kind: "text", id: "a", text: "x".repeat(70_000) })], ["can't be read", cyclic],
  ];
  await give(view(), 1);
  const watch = await open(ann);
  await watch.until(({ title }) => title === "Moon, list");
  // Each a second time too, of which the log says nothing.
  for (const [, wrong] of wrongs) for (let n = 0; n < 2; n += 1) runs[0]!.tell(wrong);
  for (const [words] of wrongs) assert.ok(said().includes(words), `${words}: ${said()}`);
  assert.equal(log.mock.callCount(), wrongs.length);
  assert.equal(watch.frames().length, 1);
  // A thing, and a file by its full path, which the app reads only where a message names it.
  for (const link of ["oppi://thing/01a2a000", `oppi://file?session=${chat}&path=/tmp/a.png`, `oppi://session/${chat}?at=4`]) {
    runs[0]!.tell(tiles(link));
    await watch.until(({ sections }) => sections[0]?.rows[0]?.link === link);
  }
  await give(view(({ tell }) => tell({ title: 7 })), 1);
  await (await open(ann)).until((_value, frame) => frame.type === "failed");
});

it("goes on with a view that changed, and ends one that went", async () => {
  await give(view(), 1);
  const watch = await open(ann);
  await watch.until(({ title }) => title === "Moon, list");
  await give(view(({ tell }) => tell(page("New moon"))), 1);
  await watch.until(({ title }) => title === "New moon");
  assert.equal(runs[0]!.ctx.abortSignal?.aborted, true);
  await give([], 0);
  await watch.until(isGone);
});

it("lets an open page be when another view changes", async () => {
  const mine = view();
  const tides = (title: string) => view(undefined, { id: `${ID}.tides`, title });
  await give([mine, tides("High")], 2);
  const watch = await open(ann);
  await watch.until(({ title }) => title === "Moon, list");
  await give([mine, tides("Low")], 2);
  assert.equal(views().get(`${ID}.tides`)?.title, "Low");
  await wait(600);
  assert.deepEqual([runs.length, runs[0]!.ctx.abortSignal?.aborted], [1, false]);
  watch.end();
});

it("says of an archived chat that it shows open ones, to its owner alone, and goes on once it is restored", async () => {
  await give(view(), 1);
  const old = (await pi.at(ann, shop, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Old moon", input: {} }, ctx))).workspace;
  await pi.as(ann, (ctx) => archive(ctx as Ctx, old));
  const watch = await open(ann, "list", old);
  const said = await watch.until(({ state }) => state);
  assert.deepEqual([said.title, said.state.title, runs.length], ["Almanac", "This chat is archived", 0]);
  await (await open(eve, "list", old)).until(isGone);
  await pi.at(ann, shop, (held, ctx) => held.archiveWorkspace({ workspace: old, archived: false }, ctx));
  await watch.until(({ title }) => title === "Moon, list");
  watch.end();
});

it("sends of a page what version 1 has, and tells its author once of what it hasn't", async (test) => {
  const log = test.mock.method(console, "error", () => {});
  await give(view(), 1);
  const watch = await open(ann);
  await watch.until(({ title }) => title === "Moon, list");
  const act = { id: "go", title: "Go" };
  const TEXT = { kind: "text", id: "words", text: "Moon" };
  /** What is told, what the author gives, and what comes of it: a row, or nothing. */
  const rows: [string, object, object?][] = [
    ["a toggle row", { kind: "toggle", id: "a", label: "On", value: true }],
    ["a choice row", { kind: "choice", id: "a", label: "One", value: "1", options: [{ value: "1", title: "One" }] }],
    ["a field row", { kind: "field", id: "a", input: "secret", label: "Password" }],
    ["a session row", { kind: "session", id: chat, title: "Not its name", at: 1 }],
    ["a moon row", { kind: "moon", id: "a" }],
    ["a button with an action", { kind: "button", id: "a", title: "Go", action: "go" }],
    ["confirm of a button row", { kind: "button", id: "a", title: "Go", url: "https://example.com/", confirm: { title: "Sure?", button: "Yes" } }, { kind: "button", id: "a", title: "Go", url: "https://example.com/" }],
    ["approval of a text row", { ...TEXT, approval: "r1" }, TEXT],
    ["action of a item row", { ...TILE, action: act }, TILE],
    ["actions of a item row", { ...TILE, actions: [act] }, TILE],
    ["file of a item row", { ...TILE, file: "/etc/hosts" }, TILE],
    ["self of a item row", { ...TILE, self: 1, status: { text: "Up", glow: 1 }, from: { title: "Sky", glow: 1 }, home: { session: chat, glow: 1 } }, { ...TILE, status: { text: "Up" }, from: { title: "Sky" }, home: { session: chat } }],
    ["a menu entry with an action", { ...TILE, menu: [{ title: "More", children: [act] }, { title: "Next", push: "next" }] }, { ...TILE, menu: [{ title: "Next", push: "next" }] }],
    ["a menu entry with an action", { ...TILE, menu: [act] }, TILE],
    ["a link the app doesn't open", { ...TILE, link: "oppi://connect?invite=abc" }, TILE],
    ["a link the app doesn't open", { ...TILE, link: "oppi://whatever/x" }, TILE],
    ["a link the app doesn't open", { ...TILE, link: "oppi://read?session=a&url=proc://bash-3" }, TILE],
    ["a link to a file by its path", { ...TILE, link: HOST_FILE }, TILE],
    ["a preview of a file by its path", { ...TILE, artifacts: [{ file: "/etc/hosts", name: "hosts" }] }, TILE],
    ["folder of a markdown row", { kind: "markdown", id: "a", markdown: "# Moon", folder: "/etc", loadsLiveData: true }, { kind: "markdown", id: "a", markdown: "# Moon" }],
    ["a button with an action", { ...TILE, detail: [TEXT, { kind: "button", id: "a", title: "Go", action: "go" }] }, { ...TILE, detail: [TEXT] }],
    ["action of a item row", { kind: "counts", id: "a", counts: [{ id: "b", title: "New", value: 1, rows: [{ ...TILE, action: act }] }] }, { kind: "counts", id: "a", counts: [{ id: "b", title: "New", value: 1, rows: [TILE] }] }],
  ];
  const sentAs = async (given: object) => {
    const title = `Night ${runs.length}-${Math.random()}`;
    runs[0]!.tell({ ...given, title });
    const { title: _, ...sent } = await watch.until((value) => value.title === title).catch(() => assert.fail(`${JSON.stringify(given)}: ${said().slice(-300)}`));
    return sent;
  };
  const said = () => log.mock.calls.map(({ arguments: words }) => words.map(String).join(" ")).join("\n");
  for (const [words, given, kept] of rows) {
    const [section] = (await sentAs(page("x", given))).sections;
    const [row] = section.rows;
    if (row?.kind === "counts") delete row.fallback;
    assert.deepEqual([row, section.rows.length], [kept, kept ? 1 : 0], JSON.stringify(given));
    assert.ok(said().includes(words), `${words}: ${said()}`);
  }
  assert.deepEqual(
    await sentAs({ submit: { title: "Send", action: "send" }, edit: { action: "move" }, foot: ["a"], glow: 1, bar: [{ ...act, action: "go" }, { id: "b", title: "Next", push: "next" }], sections: [{ id: "moon", layout: "rows", header: "Moon", reorderable: true, when: { field: "a", is: "b" }, menu: [act], rows: [TILE] }] }),
    { bar: [{ id: "b", title: "Next", push: "next" }], sections: [{ id: "moon", layout: "rows", header: "Moon", rows: [TILE] }] },
  );
  for (const words of ["submit of a page", "edit of a page", "foot of a page", "glow of a page", "a bar item with an action", "when of a section", "reorderable of a section"]) assert.ok(said().includes(words), words);
  // A tile reads its link as it shows.
  for (const link of [`oppi://git?workspace=${shop}`, `oppi://file?session=${chat}&path=../up.png`, "oppi://thing/a?server=sha256:aa"]) assert.deepEqual((await sentAs(tiles(link))).sections[0].rows, [TILE], link);
  // Each only once.
  const count = log.mock.callCount();
  for (const [, given] of rows) runs[0]!.tell(page("x", given));
  assert.equal(log.mock.callCount(), count);
  // Read again, it would say something else.
  let reads = 0;
  const text = Object.defineProperty({ kind: "text", id: "a" }, "text", { enumerable: true, get: () => ((reads += 1) === 1 ? "Moon" : { not: "text" }) });
  assert.equal((await sentAs(page("x", text))).sections[0].rows[0].text, "Moon");
  // All of these only open something.
  const opens = page("Open", { kind: "button", id: "a", title: "Site", url: "https://example.com/" }, { ...TILE, menu: [{ title: "Next", push: "next" }], artifacts: [{ session: chat, file: "a.png", name: "a.png" }] }, { kind: "markdown", id: "m", markdown: `[A chat](oppi://session/${chat})` });
  assert.deepEqual((await sentAs(opens)).sections, opens.sections);
  assert.equal(log.mock.callCount(), count);
  watch.end();
});

it("runs a page that failed again, later each time", async (test) => {
  test.mock.method(console, "error", () => {});
  await give(view(({ tell }) => { tell(page("Moon")); throw new Error("clouds"); }), 1);
  const watch = await open(ann);
  await watch.until(({ title }) => title === "Moon");
  await wait(1500);
  assert.equal(runs.length, 1);
  await until("the second run", () => runs.length === 2);
  watch.end();
});

type Told = Parameters<NonNullable<Checked["live"]>>[1];
/** A view with a pill or a row, and the runs of its `live`, the newest last. */
const lively = (places: string[], first?: object | null, more: View = {}) => {
  const lives: { at: object; tell: Told; ctx: Ctx }[] = [];
  const made = view(undefined, {
    places,
    live: async (at: object, tell: Told, ctx: Ctx) => {
      lives.push({ at, tell, ctx });
      if (first !== undefined) tell(first as never);
      await untilAborted(ctx);
    },
    ...more,
  });
  return { made, lives };
};
const index = async (draws = [DRAWS_PILLS], who = ann, at = chat) => (await pi.phone(who)).watch(CHAT_INDEX_ID, "list", draws, `session:${at}`);
const row = (value: any, id = ID) => value.sections?.[0].rows.find((each: JsonRecord) => each.id === id);

it("has a pill in a chat while there is something to say, asked only while a phone draws it", async (test) => {
  const log = test.mock.method(console, "error", () => {});
  const { made, lives } = lively(["chat.pill", "chat.menu"], null);
  const still = view(undefined, { id: `${ID}.still`, title: "Still", places: ["chat.pill"] });
  await give([made, still], 2);
  assert.deepEqual((await listing()).chat.map(({ id, ...more }) => [id, "inMenu" in more]), [["oppi.subagents", false], [ID, true], [`${ID}.still`, false]]);
  // A list of chats watches the same for each of its rows, and has no use for these.
  const list = await index([]);
  await list.until(({ title }) => title === "Chat");
  await wait(300);
  assert.deepEqual([list.frames().length, row(list.frames()[0]!.value), lives.length], [1, undefined, 0]);
  const watch = await index();
  assert.deepEqual(row(await watch.until((value) => row(value, `${ID}.still`)), `${ID}.still`), { kind: "item", id: `${ID}.still`, title: "Still", symbol: "calendar", link: `oppi://panel?session=${chat}&id=${ID}.still` });
  assert.equal(row(watch.frames().at(-1)!.value), undefined);
  assert.deepEqual([lives.length, lives[0]!.at, (lives[0]!.ctx.principal as { person?: string }).person], [1, { session: chat }, ann.person]);
  const [{ tell, ctx }] = lives as [(typeof lives)[0]];
  tell({ count: 3, text: "new", tone: "accent" });
  assert.deepEqual(row(await watch.until((value) => row(value))).tallies, [{ title: "new", value: 3, tone: "accent" }]);
  tell({ count: 4 });
  assert.deepEqual(row(await watch.until((value) => row(value)?.status)).status, { text: "4" });
  tell({ count: 0, text: "Full moon" });
  assert.deepEqual(row(await watch.until((value) => row(value)?.status?.text === "Full moon")).status, { text: "Full moon" });
  // Many at once are few, the last of them for sure; a wrong one leaves what is there.
  const before = watch.frames().length;
  for (let n = 1; n <= 300; n += 1) tell({ count: n });
  for (const wrong of [{ count: -1 }, { count: 1.5 }, { text: "x".repeat(41) }, { text: "a\u202Eb" }, { tone: "loud" }, 7, undefined]) tell(wrong as never);
  await watch.until((value) => row(value)?.status?.text === "300");
  assert.ok(watch.frames().length - before <= 2, String(watch.frames().length - before));
  assert.equal(log.mock.callCount(), 4);
  tell(null);
  await watch.until((value) => value.sections && !row(value));
  watch.end();
  await until("the end", () => ctx.abortSignal?.aborted);
});

it("keeps a pill's trouble its own, and gives nobody one of a chat they may not read", async (test) => {
  test.mock.method(console, "error", () => {});
  let tries = 0;
  const failing = view(undefined, { id: `${ID}.fails`, places: ["chat.pill"], live: async () => { tries += 1; throw new Error("clouds"); } });
  const slow = lively(["chat.pill"], undefined, { id: `${ID}.slow` });
  const good = lively(["chat.pill"], { count: 1 });
  await give([failing, slow.made, good.made], 3);
  const watch = await index();
  await watch.until((value) => row(value));
  const [{ ctx }] = good.lives as [(typeof good.lives)[0]];
  // Another view changes: its pill goes on, and nobody asks it again.
  await give([failing, slow.made, good.made, view(undefined, { id: `${ID}.new`, places: ["chat.pill"] })], 4);
  await watch.until((value) => row(value, `${ID}.new`));
  assert.deepEqual([good.lives.length, ctx.abortSignal?.aborted, row(watch.frames().at(-1)!.value).status.text], [1, false, "1"]);
  await until("another try", () => tries === 2);
  await (await index([DRAWS_PILLS], eve)).until(isGone);
  assert.equal(good.lives.length, 1);
  await give([], 0);
  await watch.until((value) => value.sections && !row(value));
  await until("the end", () => ctx.abortSignal?.aborted);
  watch.end();
});

it("has a row in the sidebar, with a number asked for only while one shows", async () => {
  const { made, lives } = lively(["sidebar"], { count: 2, tone: "warning" });
  await give([made, view(undefined, { id: `${ID}.still`, places: ["sidebar"] })], 2);
  const { sidebar, chat: chats } = await listing();
  assert.deepEqual(sidebar.filter(({ id }) => id.startsWith(ID)), [
    { id: ID, title: "Almanac", icon: "calendar", order: 100, scopes: ["server"], at: "sidebar", live: true },
    { id: `${ID}.still`, title: "Almanac", icon: "calendar", order: 100, scopes: ["server"], at: "sidebar" },
  ]);
  assert.ok(!chats.some(({ id }) => id.startsWith(ID)));
  assert.equal(lives.length, 0);
  const phone = await pi.phone(ann);
  const watch = phone.watch(SIDEBAR_INDEX_ID, "list", []);
  assert.deepEqual(row(await watch.until((value) => row(value))), { kind: "item", id: ID, title: "Almanac", symbol: "calendar", status: { text: "2", tone: "warning" } });
  assert.deepEqual([lives[0]!.at, (lives[0]!.ctx.principal as { person?: string }).person], [{}, ann.person]);
  watch.end();
  await until("the end", () => lives[0]!.ctx.abortSignal?.aborted);
  const page = phone.watch(ID, "list", ["cards"]);
  await page.until(({ title }) => title === "Moon, list");
  assert.deepEqual(runs.at(-1)!.at, { page: "list", draws: ["cards"], anyFile: true });
  // Not where it doesn't stand.
  await phone.watch(ID, "list", [], `session:${chat}`).until((_value, { type, reason }) => type === "ended" && reason === "unsupported");
  page.end();
});

it("is there only for whom its plugin says, in every place, with and without anything live", async (test) => {
  const log = test.mock.method(console, "error", () => {});
  const all = ["sidebar", "chat.menu", "chat.pill", "project", "settings"];
  const notAnn = async (ctx: Ctx) => (ctx.principal as { person?: string }).person !== ann.person;
  const { made, lives } = lively(all, { count: 1 }, { isFor: notAnn });
  await give([made, view(undefined, { id: `${ID}.still`, places: all, isFor: notAnn }), view(undefined, { id: `${ID}.fails`, places: all, isFor: async () => { throw new Error("clouds"); } }), view(undefined, { id: `${ID}.all`, places: all })], 4);
  assert.deepEqual(new Set((JSON.stringify(await listing()).match(/acme\.almanac[.a-z]*/g))), new Set([`${ID}.all`]));
  const phone = await pi.phone(ann);
  for (const scope of ["server", `session:${chat}`, `workspace:${shop}`]) for (const id of [ID, `${ID}.still`]) await phone.watch(id, "list", [], scope).until(isGone);
  const bar = phone.watch(SIDEBAR_INDEX_ID, "list", []);
  const pills = await index();
  const project = phone.watch("oppi.place.page", shop, []);
  for (const watch of [bar, pills]) assert.deepEqual((await watch.until((value) => row(value, `${ID}.all`))).sections[0].rows.map(({ id }: JsonRecord) => id), [`${ID}.all`]);
  assert.equal(JSON.stringify(await project.until((value) => JSON.stringify(value).includes(`${ID}.all`))).includes(`${ID}.still`), false);
  await wait(500);
  for (const watch of [bar, pills, project]) assert.ok(watch.frames().every((frame) => !JSON.stringify(frame).includes(`${ID}.still`)));
  assert.deepEqual([lives.length, runs.length], [0, 0]);
  for (const watch of [bar, pills, project]) watch.end();
  assert.deepEqual((await pi.as(eve, (ctx) => viewsFor(now, theirs(), ctx as Ctx))).map(({ id }) => id), [ID, `${ID}.still`, `${ID}.all`]);
  assert.ok(log.mock.calls.some(({ arguments: words }) => words.map(String).join(" ").includes(`whether the view ${ID}.fails is for someone`)));
});

it("sends Markdown as it is, without reading it, up to 64 KB a row", () => {
  const sent = (markdown: string) => version1(page("x", { kind: "markdown", id: "a", markdown }));
  for (const text of ["# Oppi: three things", "[x](oppi://connect?invite=a)", `oppi ${"**a_".repeat(16_000)}`]) {
    const start = performance.now();
    assert.deepEqual(sent(text), { page: page("x", { kind: "markdown", id: "a", markdown: text }), left: [] });
    assert.ok(performance.now() - start < 100, text.slice(0, 20));
  }
  const { page: rest, left } = sent(`oppi ${"**a_".repeat(50_000)}`);
  assert.deepEqual([(rest as any).sections[0].rows, left], [[], ["a markdown row over 64 KB"]]);
});

it("waits for a slow yes before a page and a pill, and ends both once it is a no", async () => {
  let is: () => Promise<boolean> = async () => {
    await wait(2500);
    return true;
  };
  const { made, lives } = lively(["chat.menu", "chat.pill"], { count: 1 }, { isFor: () => is() });
  await give([made], 1);
  const phone = await pi.phone(ann, { kept: 300 });
  const watch = phone.watch(ID, "list", [], `session:${chat}`);
  const pills = phone.watch(CHAT_INDEX_ID, "list", [DRAWS_PILLS], `session:${chat}`);
  await watch.until(({ title }) => title === "Moon, list");
  await pills.until((value) => row(value));
  // Slow again, but a yes: both go on.
  await wait(1000);
  assert.deepEqual([runs.length, lives.length, runs[0]!.ctx.abortSignal?.aborted, lives[0]!.ctx.abortSignal?.aborted], [1, 1, false, false]);
  is = async () => false;
  await watch.until(isGone);
  await pills.until((value) => value.sections && !row(value));
  assert.deepEqual([runs[0]!.ctx.abortSignal?.aborted, lives[0]!.ctx.abortSignal?.aborted], [true, true]);
  // And a yes brings the pill back by itself.
  is = async () => true;
  await pills.until((value) => row(value));
  pills.end();
  // A page alone is asked for, too: nothing else on the phone does it.
  const alone = phone.watch(ID, "list", [], `session:${chat}`);
  await alone.until(({ title }) => title === "Moon, list");
  is = async () => false;
  await alone.until(isGone);
});

it("waits for nobody who doesn't say whom a view is for, and tells once they did", async (test) => {
  test.mock.method(console, "error", () => {});
  let answer = (_is: boolean) => {};
  let asked = 0;
  const slow = view(undefined, { places: ["sidebar", "project"], isFor: () => { asked += 1; return new Promise<boolean>((resolve) => (answer = resolve)); } });
  await give([slow, view(undefined, { id: `${ID}.all`, places: ["sidebar"] })], 2);
  let told = 0;
  const own = viewsNow(pi.server.host.usableRegistry(Views)!, pi.server.host.usableRegistry(ServerRuntime)!, () => (told += 1));
  const list = () => pi.as(ann, async (ctx) => (await viewsFor(own, own.value.values(), ctx as Ctx)).map(({ id }) => id).filter((id) => id.startsWith(ID)));
  const start = performance.now();
  assert.deepEqual(await list(), [`${ID}.all`]);
  assert.ok(performance.now() - start < 1000);
  assert.deepEqual([await list(), asked, told], [[`${ID}.all`], 1, 0]);
  answer(true);
  await until("the news", () => told === 1);
  assert.deepEqual([await list(), asked], [[ID, `${ID}.all`], 1]);
  // On a page that is open its row comes, too.
  const project = (await pi.phone(ann)).watch("oppi.place.page", shop, []);
  await project.until(({ title }) => title);
  await until("the question", () => asked === 2);
  answer(true);
  await project.until((value) => JSON.stringify(value).includes(`view:${ID}`));
  project.end();
});

it("puts one view in all five places, each asked with what it is about", async () => {
  const { made } = lively(["chat.menu", "chat.pill", "sidebar", "project", "settings"], { count: 5 }, { order: 3 });
  await give([made], 1);
  const { sidebar, chat: chats } = await listing();
  assert.deepEqual(sidebar.filter(({ id }) => id === ID).map(({ at }) => at), ["sidebar", "settings"]);
  assert.equal(chats.find(({ id }) => id === ID)?.inMenu, true);
  const phone = await pi.phone(ann);
  assert.ok(row(await (await index()).until((value) => row(value))));
  assert.ok(row(await phone.watch(SIDEBAR_INDEX_ID, "list", []).until((value) => row(value))));
  const project = await phone.watch("oppi.place.page", shop, []).until(({ sections }) => sections?.some((each: JsonRecord) => each.id === "views"));
  assert.deepEqual(project.sections.find((each: JsonRecord) => each.id === "views").rows, [{ kind: "item", id: `view:${ID}`, title: "Almanac", symbol: "calendar", link: `oppi://panel?workspace=${shop}&id=${ID}` }]);
  for (const [scope, about] of [["server", {}], [`session:${chat}`, { session: chat }], [`workspace:${shop}`, { project: shop }]] as const) {
    const page = phone.watch(ID, "list", [], scope);
    await page.until(({ title }) => title === "Moon, list");
    assert.deepEqual(runs.at(-1)!.at, { ...about, page: "list", draws: [], anyFile: true });
    page.end();
  }
});

it("has a project's page only for who is let in there, and only as long", async () => {
  const mine = view(undefined, { places: ["project"] });
  await give([mine], 1);
  const phone = await pi.phone(ann);
  const there = phone.watch("oppi.place.page", shop, []);
  await there.until((value) => row({ sections: value.sections?.filter((each: JsonRecord) => each.id === "views") }, `view:${ID}`));
  // Nowhere else, and for no place there is none of.
  await phone.watch(ID, "list", []).until((_value, { type, reason }) => type === "ended" && reason === "unsupported");
  await phone.watch(ID, "list", [], "workspace:01a2a000-0000-7000-8000-000000000000").until(isGone);
  await phone.watch(ID, "list", [], `workspace:${chat}`).until(isGone);
  const eves = await pi.phone(eve);
  await eves.watch(ID, "list", [], `workspace:${shop}`).until(isGone);
  assert.equal(runs.length, 0);
  const role = (rung: string) => pi.at(ann, shop, (held, ctx) => (held as any).setRole({ party: { kind: "person", person: eve.person }, role: rung }, ctx));
  await role("viewer");
  const watch = await until("Eve's page", async () => {
    const now = eves.watch(ID, "list", [], `workspace:${shop}`);
    return (await now.until((value, frame) => value.title === "Moon, list" || isGone(value, frame))) && now.frames().at(-1)?.type === "value" && now;
  });
  await role("none");
  await watch.until(isGone);
  assert.equal(runs.at(-1)!.ctx.abortSignal?.aborted, true);
  // Its row goes with the view.
  await give([], 0);
  await there.until(({ sections }) => sections && !sections.some((each: JsonRecord) => each.id === "views"));
});
