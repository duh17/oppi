import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { after, before, it, mock } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, MyMarks, Question, RequestInbox, until, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { Marked, raiseAsServer, Things } from "@earendil-works/pi-roam/v1/server";
import { ReadAt, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { type Entry, type JsonRecord, MobileRendererRegistry } from "../core/oppi.js";
import { askers, composeAskers } from "../inbox/askers.ts";
import { answerCard, cardsIn, cardsNow, followCards, Settled } from "../inbox/asks.ts";
import { SessionFailed } from "../inbox/failed-request.ts";
import { answer, inboxOpen, openInbox, readRequest, sourceOf } from "../inbox/requests.ts";
import { entryView } from "../phone/entries.ts";
import { placesNow, sessionNow, sessionsNow } from "../phone/places.ts";
import { openSession } from "../phone/session.ts";
import { appEvents, Chat } from "../phone/socket.ts";
import { asServerAt, GLOBAL, heldRun, LOCAL, NO_AGENTS, noAgentsAt, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
let shop: string;
before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER, "plants");
  ann = await owner(pi.server, context);
  shop = await place("Shop");
  eve = await person(pi.server, { name: "Eve", in: [shop as never], role: "participant" }, context);
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const place = async (name: string, inside = GLOBAL, kind: string = Project.name, input: object = { folder: pi.server.home }) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace;
const ask = async (question: string, choices?: string[], why = "", type: string = Question.name) =>
  ((await pi.at(eve, shop, (held, ctx) => held.raise({ type, input: { question, ...(choices ? { choices } : {}) }, why }, ctx))) as { request: string }).request;
/** An agent's answer that asks a question. */
const asks = (args: object) => callAnswer("codemode", { code: `return await tools.pi__things__workspace__ask(${JSON.stringify(args)})` });
/** A session of Ann's whose agent answers `script`, after her first message. */
let models = 0;
const working = (name: string, ...script: string[]) => workingIn(shop, name, ...script);
const workingIn = async (inside: string, name: string, ...script: string[]) => {
  const [global] = (await pi.as(ann, placesNow)).keys();
  const provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script, name: `Faux ${(models += 1)}` }, context);
  const session = await place(name, inside, SessionWorkspace.name, { model: { provider, model: "faux-1", thinking: "off" } });
  await pi.as(ann, (ctx) => say(session, "Hi", ctx));
  return session;
};
const say = async (session: string, words: string, ctx: Ctx) =>
  void (await withTicks((await openSession(ctx, session)).feed, "send")?.submit({ parts: [words], whenBusy: "followUp", requestId: words as never }, ctx));

type Row = { kind: string; id: string; title: string; subtitle?: string; push?: string; text?: string; action?: unknown; link?: string; home?: { session?: string; workspace?: string }; status?: { text: string } };
type Section = { id: string; header?: string; rows: Row[]; collapsed?: true };
const rowsOf = (page: { sections?: Section[] }) => page.sections?.flatMap(({ rows }) => rows) ?? [];
const sectionOf = (page: { sections?: Section[] }, title: string) => page.sections?.find(({ rows }) => rows[0]?.title === title);
const past = (page: { sections?: Section[] }, title: string) => page.sections?.find(({ id }) => id === "history")?.rows.find((row) => row.title === title);

it("says all is caught up before anyone asked", async () => {
  const page = await (await pi.phone(ann)).watch("oppi.inbox", "list").until(({ state }) => state);
  assert.deepEqual([page.title, page.state.kind, page.state.title], ["Inbox", "empty", "All caught up"]);
});

it("counts what waits beside Inbox in the sidebar, live, and nothing once all is answered", async () => {
  const phone = await pi.phone(ann);
  const sidebar = phone.watch("oppi.sidebar", "list");
  const mark = (page: { sections?: Section[] }) => (rowsOf(page).find(({ id }) => id === "oppi.inbox") as JsonRecord | undefined)?.tallies;
  await sidebar.until((page) => page.sections && mark(page) === undefined);
  const [one, two] = [await ask("One?"), await ask("Two?")];
  assert.deepEqual(mark(await sidebar.until((page) => (mark(page) as any)?.[0].value === 2)), [{ title: "waiting for you", value: 2, tone: "warning" }]);
  await pi.as(ann, (ctx) => answer(one, undefined, "decline", ctx));
  await sidebar.until((page) => (mark(page) as any)?.[0].value === 1);
  await pi.as(ann, (ctx) => answer(two, undefined, "decline", ctx));
  await sidebar.until((page) => mark(page) === undefined);
});

it("offers a switch for each kind of alert", async () => {
  const alerts = (await pi.phone(ann)).watch("oppi.inbox", "alerts");
  const switches = (page: any) => rowsOf(page).filter(({ kind }) => kind === "toggle").map((row) => [row.id, (row as JsonRecord).value]);
  const page = await alerts.until(({ sections }) => sections);
  // Notices come once a project's own switch lets agents send any.
  assert.deepEqual(switches(page), [["requests", false], ["failures", false], ["answers", false], ["notices", true]]);
  assert.match(page.sections[0].footer, /One from a private project says only/);
  for (const on of [false, true]) {
    await alerts.act("switch", "notices", { notices: on });
    await alerts.until((now) => now.sections && switches(now)[3]?.[1] === on);
  }
});

it("answers a two-choice question from its own buttons, once, and moves it to History", async () => {
  const list = (await pi.phone(ann)).watch("oppi.inbox", "list");
  await ask("Paint the door green?", ["Yes", "No"], "The old one is grey.");
  const page = await list.until((value) => sectionOf(value, "Paint the door green?"));
  const section = sectionOf(page, "Paint the door green?");
  assert.deepEqual([section?.header, section?.rows[0]?.subtitle, section?.rows.slice(1).map(({ kind, title }) => [kind, title])], ["Eve · Shop", "The old one is grey.", [["button", "Yes"], ["button", "No"]]]);
  // The question's own row names no choice.
  assert.equal((await list.act("answer", section?.rows[0]?.id)).ok, false);
  const taps = await Promise.all([list.act("answer", section?.rows[1]?.id), list.act("answer", section?.rows[2]?.id)]);
  assert.equal(taps.filter(({ ok }) => ok).length, 1, JSON.stringify(taps));
  assert.match(String(taps.find(({ ok }) => !ok)?.message), /already/);
  const done = await list.until((value) => past(value, "Paint the door green?"));
  assert.equal(sectionOf({ sections: done.sections.filter(({ id }: Section) => id !== "history") }, "Paint the door green?"), undefined);
  assert.equal(past(done, "Paint the door green?")?.status?.text, "You answered");
  // No chat to open, so only this says whose lock on a phone holds it, in History too.
  assert.deepEqual([section?.rows[0]?.home, past(done, "Paint the door green?")?.home], [{ workspace: shop }, { workspace: shop }]);
  assert.equal(done.sections.at(-1).collapsed, true);
});

it("answers more choices and free text on a page of their own", async () => {
  const phone = await pi.phone(ann);
  const list = phone.watch("oppi.inbox", "list");
  await ask("Which colour?", ["Red", "Green", "Blue"]);
  await ask("What is the door code?");
  const page = await list.until((value) => sectionOf(value, "Which colour?") && sectionOf(value, "What is the door code?"));
  const colour = phone.watch("oppi.inbox", sectionOf(page, "Which colour?")?.rows[1]?.push ?? "");
  const buttons = (await colour.until(({ sections }) => sections?.length === 2)).sections[1].rows as Row[];
  assert.deepEqual(buttons.map(({ title }) => title), ["Red", "Green", "Blue"]);
  const code = phone.watch("oppi.inbox", sectionOf(page, "What is the door code?")?.rows[1]?.push ?? "");
  const form = await code.until(({ submit }) => submit);
  assert.deepEqual([rowsOf(form)[0]?.text, form.submit.requires], ["What is the door code?", ["answer"]]);
  assert.equal((await code.act("submit", undefined, { answer: "  " })).ok, false);
  assert.deepEqual((await colour.act("answer", buttons[1]?.id)).nav, { kind: "pop" });
  assert.equal((await code.act("submit", undefined, { answer: "4711" })).ok, true);
  const done = await list.until((value) => past(value, "Which colour?") && past(value, "What is the door code?"));
  assert.match(String(past(done, "Which colour?")?.subtitle), /^Your answer: Green\n/);
  assert.match(String(past(done, "What is the door code?")?.subtitle), /^Your answer: 4711\n/);
  await code.until(({ state }) => state?.title === "You answered");
});

it("shows a plugin's question as it is written, not as Markdown", async () => {
  const raise = (question: string, choices: string[]) =>
    pi.server.host.root(async (root) => {
      const input = { question, choices };
      await raiseAsServer(await root.get(Things, {}), Question, { workspace: shop as never, input, why: "", by: { kind: "plugin", plugin: "oppi.mobile" as never, name: "Oppi" }, to: [ann.person] }, root);
    }, context);
  const phone = await pi.phone(ann);
  const list = phone.watch("oppi.inbox", "list");
  const short = "Delete build/*.tmp and dist/*.map nightly?";
  const long = "Set up *Night watch*?\nDelete build/*.tmp and dist/*.map, ~~x~~ too.\n- every day at 3:00";
  await raise(short, ["Set it up", "Not now"]);
  await raise(long, ["Set it up", "Later", "Not now"]);
  const page = await list.until((value) => sectionOf(value, short) && sectionOf(value, long));
  assert.deepEqual(sectionOf(page, short)?.rows.map(({ kind, title }) => [kind, title]), [["item", short], ["button", "Set it up"], ["button", "Not now"]]);
  const [, open] = sectionOf(page, long)?.rows ?? [];
  const own = phone.watch("oppi.inbox", open?.push ?? "");
  const drawn = await own.until(({ sections }) => sections?.length === 2);
  assert.deepEqual(drawn.sections[0].rows, [{ kind: "text", id: "question", text: long, selectable: true }]);
  assert.equal((await own.act("answer", drawn.sections[1].rows[2].id)).ok, true);
  await list.until((value) => past(value, long));
});

it("takes no answer to what the phone no longer shows", async () => {
  const request = await ask("Close early?", ["Yes", "No"]);
  await pi.as(ann, async (ctx) => {
    await assert.rejects(answer(request, "other-words", { choice: 0 }, ctx), /changed/);
    await assert.rejects(answer(request, undefined, { choice: 5 }, ctx), /empty/);
    await assert.rejects(answer("no-such-request", undefined, "decline", ctx), /gone/);
  });
  const tom = await person(pi.server, { name: "Tom", in: [await place("Barn")] as never, role: "participant" }, context);
  await assert.rejects(pi.as(tom, (ctx) => answer(request, undefined, { choice: 0 }, ctx)), /gone/);
  await pi.as(ann, (ctx) => answer(request, undefined, "decline", ctx));
  await (await pi.phone(ann)).watch("oppi.inbox", "list").until((value) => past(value, "Close early?")?.status?.text === "You declined");
});

it("sends another plugin's request to the computer, or declines it", async () => {
  await ask("Water the fern", undefined, "It is dry.", "acme.plants.water");
  const list = (await pi.phone(ann)).watch("oppi.inbox", "list");
  const section = sectionOf(await list.until((value) => sectionOf(value, "Water: Water the fern")), "Water: Water the fern");
  assert.equal(section?.rows[1]?.text, "Answer it in Pi Roam on your computer.");
  assert.equal((await list.act("decline", section?.rows[0]?.id)).ok, true);
  await list.until((value) => past(value, "Water: Water the fern")?.status?.text === "You declined");
});

/** The Inbox and its pages for an app that draws cards. */
const cards = async (page = "list") => (await pi.phone(ann)).watch("oppi.inbox", page, ["cards"]);

it("sends an app that draws cards one card for each request, and any other what it always got", async () => {
  await ask("Which way?", ["Left", "Right"], "The map ends here.");
  const drawn = await (await cards()).until((value) => sectionOf(value, "Which way?"));
  const section = sectionOf(drawn, "Which way?") as JsonRecord & { rows: JsonRecord[] };
  const [head, ...buttons] = section.rows;
  assert.deepEqual([section.card, head?.state, head?.from, head?.subtitle], [true, "waiting", { title: "Eve", symbol: "person", place: "Shop" }, "The map ends here."]);
  assert.deepEqual((head?.actions as JsonRecord[]).map(({ id, as, undo, confirm }) => [id, as, undo, Boolean(confirm)]), [["decline", "careful", true, true]]);
  assert.deepEqual(buttons.map(({ title, as, undo }) => [title, as, undo]), [["Left", "normal", true], ["Right", "normal", true]]);
  assert.equal(drawn.noteCount, drawn.sections.filter(({ card }: JsonRecord) => card).length);
  const before = sectionOf(await (await pi.phone(ann)).watch("oppi.inbox", "list").until((value) => sectionOf(value, "Which way?")), "Which way?");
  assert.equal(/"(?:card|as|undo|state|from|foot|noteCount)":/.test(JSON.stringify(before)), false);
  const list = await cards();
  await list.until((value) => sectionOf(value, "Which way?"));
  assert.equal((await list.act("answer", String(buttons[1]?.id))).ok, true);
  await list.until((value) => past(value, "Which way?")?.status?.text === "You answered");
});

it("says what became of a request that was settled elsewhere while the phone held its answer", async () => {
  const request = await ask("Lock the shed?", ["Yes", "No"]);
  const list = await cards();
  const rows = sectionOf(await list.until((value) => sectionOf(value, "Lock the shed?")), "Lock the shed?")!.rows;
  await pi.as(ann, (ctx) => answer(request, undefined, { choice: 1 }, ctx));
  await list.until((value) => past(value, "Lock the shed?"));
  assert.match(String((await list.act("answer", rows[1]?.id)).message), /already answered/);
  assert.match(String((await list.act("decline", rows[0]?.id)).message), /already answered/);
});

const byPlugin = (question: string, choices: string[], workspace = shop) =>
  pi.server.host.root(async (root) => (await raiseAsServer(await root.get(Things, {}), Question, { workspace: workspace as never, input: { question, choices }, why: "", by: { kind: "plugin", plugin: "acme.plants" as never }, to: [ann.person] }, root)).request as string, context);

it("lets a yes to a plugin's request stand only where all of it is read", async () => {
  const long = await byPlugin(`Change the schedule “Night watch”?\n${"It then also empties the shared folder. ".repeat(8)}`, ["Yes, change it", "No"]);
  const short = await byPlugin("The schedule “Broken links” failed.", ["Run again", "Leave it"]);
  const untitled = await byPlugin("Set it up so that it runs every night and empties what it finds. ".repeat(5), ["Yes", "No"]);
  const page = await (await cards()).until((value) => [long, short, untitled].every((id) => value.sections?.some((section: Section) => section.id === id)));
  const kinds = (id: string) => (page.sections as Section[]).find((section) => section.id === id)!.rows.map(({ kind, title }) => [kind, kind === "button" ? title : ""]);
  assert.deepEqual(kinds(short), [["item", ""], ["button", "Run again"], ["button", "Leave it"]]);
  for (const id of [long, untitled]) {
    assert.deepEqual(kinds(id), [["item", ""], ["item", ""]]);
    const open = (page.sections as Section[]).find((section) => section.id === id)!.rows[1]?.push;
    const rows = (await (await cards(String(open))).until(({ sections }) => sections?.length)).sections[0].rows as Row[];
    assert.deepEqual(rows.map(({ kind }) => kind), ["item", "text", "button", "button"]);
  }
  for (const id of [long, short, untitled]) await pi.as(ann, (ctx) => answer(id, undefined, "decline", ctx));
});

it("takes a plugin's word only for what a plugin asked, and only said at once", async () => {
  const { now } = askers;
  askers.now = () => ({ title: "Bank", symbol: "heart", main: "Yes" });
  const ctx = { get: async () => { throw new Error("no session"); } };
  const who = async (asker: string) => (await sourceOf({ request: "r", asker, place: "Root › Shop", workspace: shop } as never, ctx as never).catch(() => ({ who: "refused" }))).who;
  assert.deepEqual(await Promise.all(["Plugin", "Agent", "Eve", "Fix login's agent"].map(who)), ["Bank", "Agent", "Eve", "Fix login"]);
  const said = (asked: unknown) => composeAskers([{ plugin: "acme.plants", value: { title: "Plants", symbol: "heart", asked } }] as never, { report: () => {} } as never)("r");
  // Roam names no session here for "Agent": the phone hears that nobody can tell, not that the session is a project.
  const home = async (asker: string) => (await sourceOf({ request: "r", asker, place: "Root › Shop", workspace: shop } as never, ctx as never)).home;
  assert.deepEqual([await home("Plugin"), await home("Agent")], [{ workspace: shop }, {}]);
  assert.deepEqual([said(() => true)?.title, said(() => ({ state: "done" }))?.state], ["Plants", "done"]);
  for (const wrong of [async () => true, () => "yes", () => 1, () => [], () => undefined, () => { throw new Error("no"); }]) assert.equal(said(wrong), undefined);
  askers.now = now;
});

it("takes a pull to refresh on any page as what it is", async () => {
  const phone = await pi.phone(ann);
  for (const page of ["list", "alerts"]) {
    const watch = phone.watch("oppi.inbox", page);
    await watch.until(({ title }) => title);
    assert.equal((await watch.act("refresh")).ok, true);
  }
});

it("names the plugin that asks by its own word, and shows the whole of what may be a yes above its buttons", async () => {
  const text = "Set up “Night watch”?\nEvery day at 3:00, *in Shop*.\nIt may delete build/*.tmp.";
  const { request } = await pi.server.host.root(async (root) => {
    const input = { question: text, choices: ["Yes, run it", "No", "Never"] };
    return raiseAsServer(await root.get(Things, {}), Question, { workspace: shop as never, input, why: "From Schedules", by: { kind: "plugin", plugin: "acme.plants" as never }, to: [ann.person] }, root);
  }, context);
  const told = ((globalThis as { asksOfPlants?: Map<string, unknown> }).asksOfPlants ??= new Map());
  told.set(request, { state: "failed", main: "Yes, run it", mainSymbol: "arrow.clockwise" });
  const section = (page: { sections?: Section[] }) => page.sections?.find(({ id }) => id === request);
  const page = await (await cards()).until(section);
  const [head, open, ...more] = section(page)!.rows as unknown as JsonRecord[];
  assert.deepEqual([head?.title, head?.from, head?.state, more], ["Set up “Night watch”?", { title: "Plants", symbol: "heart", place: "Shop" }, "failed", []]);
  const own = await (await cards(String(open?.push))).until(({ sections }) => sections?.length);
  assert.equal(own.foot, undefined);
  const rows = own.sections[0].rows as JsonRecord[];
  assert.deepEqual(rows.map(({ kind, title, text }) => [kind, title ?? text]), [
    ["item", "Set up “Night watch”?"], ["text", "Every day at 3:00, *in Shop*.\nIt may delete build/*.tmp."], ["button", "Yes, run it"], ["button", "No"], ["button", "Never"],
  ]);
  assert.deepEqual(rows.slice(2).map(({ as, symbol }) => [as, symbol]), [["main", "arrow.clockwise"], ["normal", undefined], ["normal", undefined]]);
  // An app from before cards reads the name too.
  assert.equal(section(await (await pi.phone(ann)).watch("oppi.inbox", "list").until(section))?.header, "Plants · Shop");
  await pi.as(ann, (ctx) => answer(request, undefined, "decline", ctx));
});

it("shows a plugin's question in the parts it gives: facts as rows, and an agent's words plain in a card of their own, folded", async () => {
  const lines = ["**Look** at each bed.", "  ", "Stays the same", ...Array.from({ length: 21 }, (_, at) => `${at + 1}. Bed ${at + 1}`)];
  const parts = {
    headline: "Change “Night watch”?", notes: ["Nothing changes without your yes."],
    facts: [{ label: "When", value: "Every day", was: "Every hour" }, { label: "Project", value: "Shop", same: true }], verbatim: [{ label: "What it is told", lines }],
  };
  const text = ["Change “Night watch”?", ...parts.notes, "When: Every hour, then Every day", "Project: Shop", "What it is told", ...lines.map((line) => line.trim())].join("\n");
  const told = ((globalThis as { asksOfPlants?: Map<string, unknown> }).asksOfPlants ??= new Map());
  const pageOf = async (given: unknown) => {
    const request = await byPlugin(text, ["Yes", "No", "Never"]);
    told.set(request, { parts: given });
    const section = (page: { sections?: Section[] }) => page.sections?.find(({ id }) => id === request);
    const open = section(await (await cards()).until(section))!.rows[1]!.push!;
    const page = await (await cards(open)).until(({ sections }) => sections?.length);
    const old = await (await pi.phone(ann)).watch("oppi.inbox", open).until(({ sections }) => sections?.length);
    await pi.as(ann, (ctx) => answer(request, undefined, "decline", ctx));
    return { page, old: old.sections[0].rows[0].text };
  };
  const { page, old } = await pageOf(parts);
  assert.equal(old, text);
  const [head, facts, same, words, answers, ...more] = page.sections as any[];
  assert.deepEqual([head.rows[0].title, head.rows[0].subtitle, more], [parts.headline, parts.notes[0], []]);
  assert.deepEqual(facts.rows.map(({ label, value }: any) => [label, value]), [["When", "Every day"], ["Until now", "Every hour"]]);
  assert.deepEqual([same.header, same.rows[0].text], ["Stays the same", "Project: Shop"]);
  assert.deepEqual([words.header, words.card, words.more], ["What it is told", true, { after: 1, title: "Show all 24 lines" }]);
  // Never Markdown, and all of it.
  assert.deepEqual(words.rows.map(({ kind }: any) => kind), ["text", "text"]);
  assert.equal(words.rows.map(({ text }: any) => text).join("\n"), lines.join("\n"));
  // Consent never floats.
  assert.deepEqual([answers.rows.map(({ kind, title }: any) => [kind, title]), page.foot], [[["button", "Yes"], ["button", "No"], ["button", "Never"]], []]);
  // A change behind the fold is in sight, and unfolding shows all of it in its order.
  const [from, all] = (await pageOf({ ...parts, verbatim: [{ label: "What it is told", lines, from: 20 }] })).page.sections.slice(3) as any[];
  assert.deepEqual([from.header, from.rows[0].text, from.more], ["What it is told, from line 20", lines.slice(19).join("\n"), undefined]);
  assert.deepEqual([all.rows.map(({ text }: any) => text), all.more], [[lines.join("\n")], { after: 0, title: "Show all 24 lines" }]);
  // Parts that aren't this question's, or are none: its text, as ever.
  for (const wrong of [{ ...parts, facts: [{ label: "When", value: "Never" }] }, { headline: 1 }]) assert.equal((await pageOf(wrong)).page.sections[0].rows[1].text, text.slice(text.indexOf("\n") + 1));
});

it("shows an app that draws cards a failed session with its error, its chat and Seen, which takes it away", async () => {
  const session = await working("Fix login", "Done.");
  const input = { session: "“Fix login”", error: "Its model isn't available" };
  const { request } = await pi.server.host.root(async (root) =>
    raiseAsServer(await root.get(Things, {}), SessionFailed, { workspace: session as never, input, why: "", by: { kind: "plugin", plugin: "oppi.mobile" as never, name: "Oppi" }, to: [ann.person] }, root), context);
  const section = (page: { sections?: Section[] }) => page.sections?.find(({ id }) => id === request);
  const list = await cards();
  const [head, seen, ...more] = section(await list.until(section))!.rows as unknown as JsonRecord[];
  assert.deepEqual([head?.title, head?.subtitle, head?.state, head?.link, more], ["Failed: “Fix login”", "Its model isn't available", "failed", `oppi://session/${session}?server=${pi.fingerprint()}`, []]);
  // No plugin asks for anything here, and the headline names the session.
  assert.deepEqual(head?.from, { title: "Pi Roam", symbol: "bubble.left", place: "Shop" });
  assert.deepEqual(head?.home, { session, workspace: shop });
  assert.equal(section(await (await pi.phone(ann)).watch("oppi.inbox", "list").until(section))?.header, "Pi Roam · Shop");
  assert.deepEqual([seen?.kind, seen?.title, seen?.undo], ["button", "Seen", undefined]);
  assert.equal((await list.act("seen", String(seen?.id))).ok, true);
  await list.until((page) => !section(page) && past(page, "Failed: “Fix login”"));
});

/** What the app's card sends when its one question is answered. */
const said = (answer: string) => JSON.stringify({ q0: answer });

it("shows a session's question in its chat until it is answered, there or elsewhere", async () => {
  const session = await working("Fix login", asks({ question: "Delete the old table?", choices: ["Keep", "Delete"], why: "It is empty." }), "I asked.");
  await pi.as(ann, async (ctx) => {
    const frames: JsonRecord[] = [];
    const cards = await followCards(session, (frame) => frames.push(frame), ctx, asServerAt(pi));
    const until = async (is: () => unknown) => {
      for (const end = Date.now() + 20_000; !is(); await new Promise((resolve) => setTimeout(resolve, 20))) if (Date.now() > end) throw new Error(`Never came: ${JSON.stringify(frames)}`);
    };
    await until(() => frames.length === 1);
    const [{ id, ...card } = {}] = frames;
    const options = ["Keep", "Delete"].map((label) => ({ value: label, label }));
    const at = (await readRequest(String(id), ctx as Ctx))?.raisedAt;
    assert.deepEqual(card, { type: "extension_ui_request", method: "ask", allowCustom: false, questions: [{ id: "q0", question: "Delete the old table?", context: "It is empty.", options, at }] });
    assert.equal((await sessionNow(ctx, session)).mark, "needs_you");
    const list = (await pi.phone(ann)).watch("oppi.inbox", "list");
    const section = sectionOf(await list.until((value) => sectionOf(value, "Delete the old table?")), "Delete the old table?");
    assert.deepEqual([section?.header, section?.rows[0]?.link, section?.rows[0]?.home], ["Fix login · Shop", `oppi://session/${session}?server=${pi.fingerprint()}`, { session, workspace: shop }]);
    cards.again();
    await until(() => frames.length === 2);
    const other = await working("Other", "Hello.");
    assert.deepEqual(await cardsNow(other, ctx), []);
    await assert.rejects(answerCard(other, { id, value: said("Keep") }, ctx), /no longer/);
    await assert.rejects(answerCard(session, { id, value: said("Burn it") }, ctx), /offered/);
    await answerCard(session, { id, value: said("Keep") }, ctx);
    await until(() => frames.at(-1)?.type === "extension_ui_settled");
    assert.equal(frames.at(-1)?.id, id);
    await assert.rejects(answerCard(session, { id, value: said("Keep") }, ctx), /no longer/);
    cards.stop();
  });
});

it("says which subagent asks, and in which session", async () => {
  const view = { asker: "Fix login's agent", place: "Root › Shop › Fix login", conversation: { session: "s1", key: "7" } };
  const ctx = { get: async () => ({ name: { value: "Scout" } }) };
  assert.deepEqual(await sourceOf(view as never, ctx as never, "sha256:x"), { who: "Scout, a subagent of Fix login", place: "Shop", home: { session: "s1" }, session: "s1", link: "oppi://session/s1?server=sha256:x" });
});

it("marks a session as Roam does, live in its place, in the app's events and in its list", async () => {
  const phone = await pi.phone(ann);
  const page = phone.watch("oppi.place", shop);
  const rows = phone.watch("oppi.place.page", shop);
  await pi.as(ann, async (ctx) => {
    const events: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, send: (words: string) => void events.push(JSON.parse(words) as JsonRecord) });
    await appEvents(socket as never, undefined as never, ctx as Ctx, NO_AGENTS);
    const held = heldRun();
    const session = await working("Tidy up", asks({ question: "Now?" }), "I asked.", "Not now, then.", held.call, "And again.");
    /** Waits until the page, the events and the list all say `mark`. */
    const is = async (mark: string | null) => {
      const own = ({ sessions = [] }: { sessions?: JsonRecord[] }) => sessions.find(({ id }) => id === session);
      const told = () => events.findLast((event) => event.sessionId === session && event.summary)?.summary as JsonRecord | undefined;
      await page.until((value) => own(value)?.mark === mark);
      await rows.until(({ sections }) => {
        const listed = sections?.find(({ id }: JsonRecord) => id === "sessions")?.rows as JsonRecord[] | undefined;
        const at = listed?.findIndex(({ id }) => id === session) ?? -1;
        // One with a mark stands first.
        return at >= 0 && (listed?.[at]?.mark ?? null) === mark && (mark === null || at === 0);
      });
      for (const end = Date.now() + 10_000; told()?.mark !== mark; await new Promise((resolve) => setTimeout(resolve, 20)))
        if (Date.now() > end) throw new Error(`The events never said ${mark}: ${JSON.stringify(told())}`);
      assert.equal(own({ sessions: await sessionsNow(ctx as Ctx, shop) })?.mark, mark);
    };
    /** Waits for an answer after the one at `before`. */
    const answered = async (before = 0) => {
      for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
        const at = Number((await sessionNow(ctx as Ctx, session)).lastAgentReplyAt ?? 0);
        if (at > before) return at;
        if (Date.now() > end) throw new Error("No answer came");
      }
    };
    const read = async () => (await ctx.get(MyMarks, {})).set({ workspace: session as never, row: session as never, mark: ReadAt.name, value: Date.now() }, ctx);
    await is("needs_you");
    const asked = await answered();
    await answerCard(session, { id: (await cardsNow(session, ctx as Ctx))[0]?.id, cancelled: true }, ctx as Ctx);
    await answered(asked);
    // Never read before, so not unread either, as Roam has it.
    await is(null);
    await read();
    await say(session, "Once more", ctx as Ctx);
    await is("working");
    held.release();
    await is("unread");
    // Read on the desktop.
    await read();
    await is(null);
    socket.readyState = 3;
    socket.emit("close");
  });
});

it("says on a project's page which project inside it waits, however deep", async () => {
  const mall = await place("Mall");
  const floor = await place("Ground floor", mall);
  const kiosk = await place("Kiosk", floor);
  const page = (await pi.phone(ann)).watch("oppi.place.page", mall);
  const inside = (status: unknown) =>
    page.until(({ sections = [] }) => {
      const row = sections.find(({ id }: JsonRecord) => id === "projects")?.rows[0];
      return row?.id === floor && JSON.stringify(row.status) === JSON.stringify(status);
    });
  await inside(undefined);
  await workingIn(kiosk, "Till roll", asks({ question: "Which width?" }));
  await inside({ text: "Needs you", tone: "warning" });
});

it("says on a project's page how many sessions work in a project inside it", async () => {
  const farm = await place("Farm");
  const shed = await place("Shed", farm);
  await place("Shelf", shed);
  const page = (await pi.phone(ann)).watch("oppi.place.page", farm);
  const says = (words: string) => page.until(({ sections = [] }) => sections.find(({ id }: JsonRecord) => id === "projects")?.rows[0].subtitle === words);
  await says("1 project inside");
  const held = heldRun();
  await workingIn(shed, "Sharpen the saw", held.call, "Done.");
  await says("1 working · 1 project inside");
  held.release();
  await says("1 project inside");
});

it("tells the app of a question in a chat it never opened, until it is settled anywhere, and after being away", async () => {
  const connect = async (ctx: Ctx) => {
    const events: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, send: (words: string) => void events.push(JSON.parse(words) as JsonRecord) });
    await appEvents(socket as never, undefined as never, ctx, NO_AGENTS);
    const of = (type: string, session: string) => events.find((event) => event.type === type && event.sessionId === session);
    return {
      until: async (type: string, session: string) => {
        for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
          const event = of(type, session);
          if (event) return event;
          if (Date.now() > end) throw new Error(`No ${type} came`);
        }
      },
      of,
      close: () => {
        socket.readyState = 3;
        socket.emit("close");
      },
    };
  };
  await pi.as(ann, async (own) => {
    const ctx = own as Ctx;
    const first = await connect(ctx);
    const session = await working("Never opened", asks({ question: "Which door?", choices: ["Left", "Right"] }), "Asked.", "Left, then.");
    const request = await first.until("extension_ui_request", session);
    const [question] = request.questions as JsonRecord[];
    assert.deepEqual([request.method, question?.question, (question?.options as JsonRecord[]).map(({ value }) => value), request.workspaceId], ["ask", "Which door?", ["Left", "Right"], shop]);
    // Builds from before `mark` count what waits on a row.
    assert.equal((await sessionsNow(ctx, shop)).find(({ id }) => id === session)?.pendingAskCount, 1);
    const [late, away] = [await connect(ctx), await connect(ctx)];
    assert.equal((await late.until("extension_ui_request", session)).id, request.id);
    away.close();
    await answer(String(request.id), undefined, { choice: 0 }, ctx);
    for (const each of [first, late]) assert.equal((await each.until("extension_ui_settled", session)).id, request.id);
    // It may still show the question it was told of before it went away.
    const back = await connect(ctx);
    assert.equal((await back.until("extension_ui_settled", session)).id, request.id);
    assert.equal(back.of("extension_ui_request", session), undefined);
    assert.equal((await sessionsNow(ctx, shop)).find(({ id }) => id === session)?.pendingAskCount, 0);
    for (const each of [first, late, back]) each.close();
  });
});

it("says in front of an open app what no chat asks it, as it comes and once it is settled, but not over the Inbox", async () => {
  const events: JsonRecord[] = [];
  const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, send: (words: string) => void events.push(JSON.parse(words) as JsonRecord), ping: () => void socket.emit("pong") });
  const came = async (type: string, id?: string) => {
    for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
      const event = events.find((each) => each.type === type && (id === undefined || each.id === id));
      if (event) return event;
      if (Date.now() > end) throw new Error(`No ${type} came: ${JSON.stringify(events)}`);
    }
  };
  const elevation = () => working("Tools", callAnswer("codemode", { code: `return await tools.pi__things__workspace__ask_elevation(${JSON.stringify({ workspace: shop, why: "To install." })})` }), "Asked.");
  const before = await byPlugin("Waited before?", ["Yes", "No"]);
  await pi.as(ann, async (own) => {
    const ctx = own as Ctx;
    await appEvents(socket as never, undefined as never, ctx, noAgentsAt(pi));
    const chat = await elevation();
    const { emittedAt: _at, ...waiting } = await came("request_waiting");
    assert.deepEqual(waiting, { type: "request_waiting", id: waiting.id, kind: "permission", sessionId: chat, workspaceId: shop, title: "Make an agent Admin" });
    await answer(String(waiting.id), undefined, "decline", ctx);
    await came("request_settled", String(waiting.id));
    // A plugin that names no chat: a tap opens the Inbox.
    const plain = await byPlugin("Set up “Old watch”?\nEvery day", ["Yes", "No"]);
    const { kind, title, link } = await came("request_waiting", plain);
    assert.deepEqual([kind, title, link], ["question", "Set up “Old watch”?", "oppi://panel?id=oppi.inbox"]);
    // More from the same place within a minute only count.
    const more = [await byPlugin("Set up another?", ["Yes", "No"]), await byPlugin("And one more?", ["Yes", "No"])];
    for (const id of more) await answer(id, undefined, "decline", ctx);
    for (const id of more) await came("request_settled", id);
    assert.deepEqual(events.filter(({ type, sessionId }) => type === "request_waiting" && sessionId === shop).map(({ id }) => id), [plain]);
    const list = (await pi.phone(ann)).watch("oppi.inbox", "list");
    await list.until(({ sections }) => sections);
    const { now } = inboxOpen;
    inboxOpen.now = () => true;
    const seen = await byPlugin("Read in the Inbox?", ["Yes", "No"]);
    await answer(plain, undefined, "decline", ctx);
    await came("request_settled", plain);
    assert.equal(events.some(({ type, id }) => type === "request_waiting" && (id === seen || id === before)), false);
    inboxOpen.now = now;
    for (const id of [seen, before]) await answer(id, undefined, "decline", ctx);
    socket.readyState = 3;
    socket.emit("close");
    // Settled while the app was away: its banner may still stand.
    const missed = await byPlugin("Settled while away?", ["Yes", "No"]);
    await answer(missed, undefined, "decline", ctx);
    socket.readyState = 1;
    await appEvents(socket as never, undefined as never, ctx, noAgentsAt(pi));
    await came("request_settled", missed);
    socket.readyState = 3;
    socket.emit("close");
  });
});

it("tells an open app of requests and failed runs without a reference more, which would stay as long as it is connected", async () => {
  const [global] = (await pi.as(ann, placesNow)).keys();
  const provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script: ["Never said."], name: `Faux ${(models += 1)}` }, context);
  const session = await place("Broken", shop, SessionWorkspace.name, { model: { provider, model: "faux-1", thinking: "off" } });
  await pi.at(ann, GLOBAL, (held, ctx) => held.removeThing({ thing: provider }, ctx));
  await pi.as(ann, async (own) => {
    const ctx = own as Ctx;
    const events: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, send: (words: string) => void events.push(JSON.parse(words) as JsonRecord), ping: () => void socket.emit("pong") });
    await appEvents(socket as never, undefined as never, ctx, noAgentsAt(pi));
    const get = mock.method(ctx, "get");
    const until = async (is: () => unknown) => {
      for (const end = Date.now() + 20_000; !is(); await new Promise((resolve) => setTimeout(resolve, 20))) if (Date.now() > end) throw new Error(`Never came: ${JSON.stringify(events)}`);
    };
    const request = await byPlugin("Look once?", ["Yes", "No"]);
    await until(() => events.some(({ type, id }) => type === "request_waiting" && id === request));
    await pi.as(ann, (its) => answer(request, undefined, "decline", its as Ctx));
    await until(() => events.some(({ type, id }) => type === "request_settled" && id === request));
    await pi.as(ann, (its) => say(session, "Hello", its as Ctx));
    await until(() => events.some(({ sessionId, summary }) => sessionId === session && (summary as JsonRecord | undefined)?.reason === "Its model isn't available"));
    assert.equal(get.mock.callCount(), 0);
    get.mock.restore();
    for (const view of (await (await openInbox(ctx)).actionablePage({ limit: 100 }, ctx)).rows) if (view.workspace === session) await answer(view.request, undefined, { done: "Seen" } as never, ctx).catch(() => {});
    socket.readyState = 3;
    socket.emit("close");
  });
});

it("says again and again how an open chat stands without a reference more", async () => {
  const session = await working("Stands", "Hello.");
  await pi.as(ann, async (own) => {
    const ctx = own as Ctx;
    for (const end = Date.now() + 20_000; !(await sessionNow(ctx, session)).lastAgentReplyAt; await new Promise((resolve) => setTimeout(resolve, 20))) if (Date.now() > end) throw new Error("No answer came");
    const plugins = { of: () => ({}), host: pi.server.host } as never;
    const chat = await Chat.open(await openSession(ctx, session), () => {}, () => {}, ctx, asServerAt(pi), LOCAL, undefined, undefined, plugins);
    const get = mock.method(ctx, "get");
    for (let at = 0; at < 3; at += 1) assert.equal((await chat.session()).name, "Stands");
    // Every such row is read from the Inbox too; the chat may still open other things of its own.
    assert.equal(get.mock.calls.filter(({ arguments: [what] }) => (what as unknown) === RequestInbox).length, 0);
    get.mock.restore();
    await chat.close();
  });
});

it("marks the questions of a Private project, whose words the app's own banner then leaves out, wherever it gets them", async () => {
  const vault = await place("Vault", GLOBAL, Project.name, { folder: pi.server.home, private: true });
  const [hidden, open] = [await workingIn(vault, "Vault chat", asks({ question: "Open the vault?" }), "Asked."), await working("Shop chat", asks({ question: "Open the shop?" }), "Asked.")];
  await pi.as(ann, async (own) => {
    const ctx = own as Ctx;
    const events: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, send: (words: string) => void events.push(JSON.parse(words) as JsonRecord), ping: () => void socket.emit("pong") });
    await appEvents(socket as never, undefined as never, ctx, noAgentsAt(pi));
    const frames = new Map<string, JsonRecord[]>([[hidden, []], [open, []]]);
    const cards = await Promise.all([...frames].map(([session, its]) => followCards(session, (frame) => its.push(frame), ctx, asServerAt(pi))));
    const markOf = async (all: () => JsonRecord[]) => {
      for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
        const card = all().find(({ type }) => type === "extension_ui_request");
        if (card) return card.isPrivate;
        if (Date.now() > end) throw new Error("No question came");
      }
    };
    for (const [session, marked] of [[hidden, true], [open, undefined]] as const) {
      assert.deepEqual([await markOf(() => events.filter(({ sessionId }) => sessionId === session)), await markOf(() => frames.get(session)!)], [marked, marked]);
      const listed = await cardsIn(session === hidden ? vault : shop, ctx, asServerAt(pi));
      assert.deepEqual(listed.filter(({ sessionId }) => sessionId === session).map(({ isPrivate }) => isPrivate), [marked]);
      for (const { id } of await cardsNow(session, ctx)) await answerCard(session, { id, cancelled: true }, ctx);
    }
    for (const each of cards) each.stop();
    socket.readyState = 3;
    socket.emit("close");
  });
});

it("takes the card of a request away that can't be read any more, not of one that can't be read this time", async () => {
  let read: () => unknown = () => ({ request: "r1", outcome: null, canAnswer: true, youAnswered: false });
  const ctx = { get: async () => ({ read: async () => read() }) } as never;
  const settled = new Settled();
  await settled.learn([{ id: 1, kind: "pi.things.request", data: { request: "r1" } } as never], ctx);
  read = () => {
    throw new Error("Not now");
  };
  assert.deepEqual([[...(await settled.renew())], settled.about("r1")?.request], [[], "r1"]);
  read = () => undefined;
  assert.deepEqual([[...(await settled.renew())], settled.about("r1")], [["r1"], undefined]);
});

it("stands a plugin's question in the chat it is asked for, word for word, where the person may open that", async () => {
  const chat = await working("Plan", "Proposed.");
  const elsewhere = await workingIn(await place("Mill"), "Plan the mill", "Proposed.");
  const text = "Set up *Night watch*?\n0 3 * * *\n\n    rm build/*.tmp\n1. first";
  const told = new Map<string, string>();
  const { now } = askers;
  // This file's own copy of the plugin's parts, which no plugin contributes to.
  askers.now = (request) => composeAskers([{ plugin: "acme.plants", value: { title: "Plants", symbol: "heart", asked: () => ({ chat: told.get(request) }) } }] as never, { report: () => {} } as never)(request);
  const [here, other, inside] = [await byPlugin(text, ["Yes", "No", "Never"]), await byPlugin("Of another project?", ["Yes", "No", "Never"]), await byPlugin("In the session itself?", ["Yes", "No"], elsewhere)];
  told.set(here, chat);
  told.set(inside, elsewhere);
  // One in another project would show what that project's lock on the phone holds.
  told.set(other, elsewhere);
  await pi.as(ann, async (own) => {
    const ctx = own as Ctx;
    const [card, ...more] = await cardsNow(chat, ctx);
    const [question] = card?.questions as JsonRecord[];
    assert.deepEqual([card?.id, more, (await cardsNow(elsewhere, ctx)).map(({ id }) => id)], [here, [], [inside]]);
    const drawn = new Marked().parse(`${question?.question}\n\n${question?.context}`) as string;
    assert.equal(/<(em|code|ol|li|pre)>/.test(drawn), false, drawn);
    assert.equal(drawn.match(/<br>/g)?.length, 1);
    const view = (await readRequest(here, ctx))!;
    assert.deepEqual([(await sourceOf(view, ctx)).home, (await sessionNow(ctx, chat)).mark], [{ session: chat, workspace: shop }, "needs_you"]);
    await answerCard(chat, { id: here, value: said("No") }, ctx);
    assert.equal((await readRequest(here, ctx))?.outcome?.kind, "resolved");
    for (const id of [other, inside]) await answer(id, undefined, "decline", ctx);
  });
  askers.now = now;
});

it("shows an approval in the chat that asks, with its button while it waits, and then what became of it", async () => {
  const chat = await working("Set up", callAnswer("codemode", { code: `return await tools.pi__things__workspace__ask_elevation(${JSON.stringify({ workspace: shop, why: "To install." })})` }), "Asked.", "Fine.");
  await pi.as(ann, async (own) => {
    const ctx = own as Ctx;
    const { view } = withTicks((await openSession(ctx, chat)).feed, "read")!;
    const asked = ({ entries }: { entries: readonly Entry[] }) => entries.find(({ kind }) => kind === "pi.things.request");
    const { entries } = (await until(view, (value) => value !== null && asked(value as never) !== undefined, ctx)) as unknown as { entries: Entry[] };
    const settled = new Settled();
    await settled.learn(entries, ctx);
    const card = () => (entryView(asked({ entries })!, chat, new MobileRendererRegistry(), settled.about) as { card?: JsonRecord }).card;
    const request = String((asked({ entries })!.data as JsonRecord).request);
    const { at: _at, ...waiting } = card()!;
    assert.deepEqual(waiting, { kind: "custom", title: "Make an agent Admin for 1 hour", status: "Waiting for you", body: "To install.", actions: [{ id: request, title: "Review Request", kind: "reviewRequest" }] });
    assert.equal((await settled.renew()).size, 0);
    // Declined from the chat, as Decline on the request's page does it.
    await assert.rejects(answerCard(await working("Other", "Hello."), { id: request, cancelled: true }, ctx), /no longer/);
    await answerCard(chat, { id: request, cancelled: true }, ctx);
    assert.deepEqual([...(await settled.renew())], [request]);
    assert.deepEqual([card()?.status, card()?.actions], ["Declined", undefined]);
    // Roam's own line of the same is left out, but where the card can't be drawn.
    const line = { id: 9, kind: "pi.things.request-status", data: { request, status: "declined" }, model: [{ role: "user", timestamp: 1, content: [{ type: "text", text: "Request status update (JSON): {}" }] }] } as never;
    assert.deepEqual(entryView(line, chat, new MobileRendererRegistry(), settled.about), { id: 9, kind: "pi.things.request-status", hidden: true });
    assert.equal((entryView(line, chat, new MobileRendererRegistry()) as { card?: JsonRecord }).card?.title, "Declined");
  });
});

it("shows an answered question in its chat as a card with both, never as the agent's data", async () => {
  await pi.as(ann, async (own) => {
    const ctx = own as Ctx;
    const session = await working("Doors", asks({ question: "Which door?" }), "Asked.", "Fine.");
    const cards = async () => {
      for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
        const found = await cardsNow(session, ctx);
        if (found.length) return found;
        if (Date.now() > end) throw new Error("No question came");
      }
    };
    await answerCard(session, { id: (await cards())[0]?.id, value: said("The left one") }, ctx);
    const { feed } = await openSession(ctx, session);
    const { view } = withTicks(feed, "read")!;
    const settled = new Settled();
    const reply = ({ entries }: { entries: readonly Entry[] }) => entries.find(({ kind }) => kind === "pi.things.reply");
    const { entries } = (await until(view, (value) => value !== null && reply(value as never) !== undefined, ctx)) as unknown as { entries: Entry[] };
    await settled.learn(entries, ctx);
    const shown = entryView(reply({ entries })!, session, new MobileRendererRegistry(), settled.about) as { card?: JsonRecord; model?: unknown };
    assert.deepEqual([shown.card?.title, shown.card?.status, shown.card?.body, shown.model], ["Which door?", "You answered", "The left one", undefined]);
  });
});

it("marks a session past Roam's first page of them, and says none for one whose read mark isn't known", async () => {
  const loft = await place("Loft");
  const oldest = await workingIn(loft, "Oldest", "Hello.");
  await pi.as(ann, async (ctx) => {
    const read = async (value: number) => (await ctx.get(MyMarks, {})).set({ workspace: oldest as never, row: oldest as never, mark: ReadAt.name, value }, ctx);
    const page = (await pi.phone(ann)).watch("oppi.place", loft);
    const own = ({ sessions = [] }: { sessions?: JsonRecord[] }) => sessions.find(({ id }) => id === oldest);
    await page.until((value) => own(value)?.lastAgentReplyAt && own(value)?.mark === null);
    await read(1);
    await Promise.all(Array.from({ length: 53 }, (_, at) => place(`Chat ${at}`, loft, SessionWorkspace.name, {})));
    const { sessions } = await page.until((value) => value.sessions?.length === 54 && own(value)?.mark === "unread");
    assert.equal(sessions.at(-1).id, oldest);
    const alone = await sessionNow(ctx as Ctx, oldest);
    assert.deepEqual([alone.name, "mark" in alone], ["Oldest", false]);
    await read(Date.now());
    await page.until((value) => own(value)?.mark === null);
  });
});
