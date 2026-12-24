import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { after, before, beforeEach, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { type InputAuthor, inputDraft } from "@earendil-works/pi-roam/v1/harness";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { openReader } from "../archived/reader.ts";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { ChatStream, type Frame, Projector } from "../phone/chat.ts";
import { outlineOf } from "../phone/outline.ts";
import { type PhoneSender, PhoneSenders, type Plugins, pluginsOf, SenderNames } from "../phone/plugin-senders.ts";
import { archive, openSession } from "../phone/session.ts";
import { sessionSocket } from "../phone/socket.ts";
import { Scribe } from "./plugins/scribe/contract.ts";
import { GLOBAL, LOCAL, type Roam, roam } from "./roam.ts";

// Who a plugin's message is shown as from, on a real Pi Roam with a made-up plugin that names its own.

type Asked = { session: string; messages: { id: number; text: string }[] };
type Names = (asked: Asked, ctx: Ctx) => unknown;
const answer = (names: Names | undefined) => void ((globalThis as { acmeNotices?: Names | undefined }).acmeNotices = names);

let pi: Roam;
let ann: PagePerson;
let shop: string;
let close = () => {};
before(async () => {
  pi = await roam("scribe", "notices");
  close = openReader(pi.server.dataDir);
  ann = await owner(pi.server, context);
  shop = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Shop", input: { folder: pi.server.home } }, ctx))).workspace;
});
beforeEach(() => answer(undefined));
after(async () => {
  answer(undefined);
  close();
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const until = async <T>(what: string, is: () => T | undefined | false): Promise<T> => {
  for (const end = Date.now() + 20_000; ; await wait(10)) {
    const found = is();
    if (found) return found;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
const plugins = (): Plugins => pluginsOf(pi.server.host.usableRegistry(ServerRuntime)!, pi.server.host.usableRegistry(PhoneSenders)!);
const by = (name: string, plugin = "acme.notices") => ({ kind: "plugin", plugin, name }) as InputAuthor;
const input = (author: InputAuthor, text: string) => {
  const { content, entry } = inputDraft(author, text, []);
  return { ...(entry as object), model: [{ role: "user", timestamp: 5, content }] };
};
const chatWith = async (name: string, ...entries: object[]): Promise<string> => {
  const { workspace } = await pi.at(ann, shop, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name, input: {} }, ctx));
  await pi.as(ann, async (ctx) => {
    const { session, conversation } = await openSession(ctx as Ctx, workspace);
    await withTicks(await ctx.get(Scribe, { session }), "configure")!.write({ conversation, entries }, ctx);
  });
  return workspace;
};

type Shown = { id: number; origin?: JsonRecord; model?: { content: { text: string }[] }[] };
/** What the app has of a chat after `frames`: entries by id, the newest version of each. */
const held = (frames: readonly JsonRecord[]) => {
  const entries = new Map<number, Shown>();
  for (const { type, entries: sent = [] } of frames) {
    if (type === "snapshot") entries.clear();
    for (const entry of sent as Shown[]) entries.set(entry.id, entry);
  }
  return [...entries.values()];
};
const senders = (frames: readonly JsonRecord[]) => held(frames).flatMap(({ origin }) => (origin ? [[origin.name, origin.source, (origin.icon as { name: string } | undefined)?.name]] : []));
/** Runs `use` with chat `id` open on `who`'s phone. */
const reading = (id: string, use: (frames: JsonRecord[]) => Promise<void>, who = ann) =>
  pi.as(who, async (ctx) => {
    const frames: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord), close: () => {}, terminate: () => {} });
    await sessionSocket(socket as never, { params: { session: id } } as never, ctx as Ctx, "epoch", (<T>(work: (root: Ctx) => Promise<T>) => pi.server.host.root(work, context)) as never, LOCAL, undefined, undefined, plugins());
    socket.emit("message", JSON.stringify({ type: "attach" }));
    await until("a snapshot", () => frames.some(({ type }) => type === "snapshot"));
    await use(frames);
    socket.readyState = 3;
    socket.emit("close");
  });

it("draws a chat at once with the stored names, asks its plugin once for all, and corrects what changed", async () => {
  const chat = await chatWith("Orchard", input(by("Notices"), "One"), input({ kind: "person", person: ann.person, name: "Ann" } as never, "Mine"), input(by("Notices"), "Two"), input(by("Notices"), "Three"));
  const asked: [Asked, unknown][] = [];
  const { promise, resolve } = Promise.withResolvers<void>();
  answer(async (question, ctx) => {
    asked.push([question, (ctx.principal as { person?: string }).person]);
    await promise;
    const [one, two] = question.messages;
    return { [one!.id]: { name: "Morning report", symbol: "calendar" }, [two!.id]: { name: "Evening report", symbol: "not a symbol!" } };
  });
  await reading(chat, async (frames) => {
    assert.deepEqual(senders(frames), [["Notices", "Notices", undefined], ["Notices", "Notices", undefined], ["Notices", "Notices", undefined]]);
    resolve();
    await until("the names", () => senders(frames).some(([name]) => name === "Morning report"));
    assert.deepEqual(senders(frames), [["Morning report", "Notices", "calendar"], ["Evening report", "Notices", undefined], ["Notices", "Notices", undefined]]);
    // The words stay, and only what changed came again.
    assert.deepEqual(held(frames).map(({ model }) => model?.[0]?.content[0]?.text), ["One", "Mine", "Two", "Three"]);
    assert.deepEqual(frames.filter(({ type, entries }) => type === "update" && entries).map(({ entries }) => (entries as Shown[]).length), [2]);
  });
  assert.equal(asked.length, 1);
  assert.deepEqual([asked[0]![0].session, asked[0]![0].messages.map(({ text }) => text), asked[0]![1]], [chat, ["One", "Two", "Three"], ann.person]);
});

it("takes nothing but a name and a symbol, on one line and short, and keeps saying whose plugin it is", async () => {
  const chat = await chatWith("Names", ...["a", "b", "c", "d", "e"].map((text) => input(by("Notices"), text)));
  answer(({ messages }) => {
    const given: object[] = [
      { name: "Ann", kind: "person", sessionId: "other", source: "You", view: "pi.chat", text: "Changed", intent: "report" },
      { name: "  Two\n\u202elines\u200b " },
      { name: "x".repeat(500), symbol: "bell" },
      { name: "\u200b \u2066", symbol: "bell" },
      { name: 7 },
    ];
    return Object.fromEntries(messages.map(({ id }, index) => [id, given[index]]));
  });
  await reading(chat, async (frames) => {
    await until("the names", () => senders(frames).some(([name]) => name === "Ann"));
    const [first] = held(frames);
    assert.deepEqual(first?.origin, { kind: "view", sessionId: chat, name: "Ann", intent: "message", view: "acme.notices", source: "Notices" });
    assert.equal(first?.model?.[0]?.content[0]?.text, "a");
    assert.deepEqual(senders(frames).slice(1), [["Two lines", "Notices", undefined], ["x".repeat(79), "Notices", "bell"], ["Notices", "Notices", undefined], ["Notices", "Notices", undefined]]);
  });
});

it("asks only the plugin Roam stored, and shows any other by its stored name and whose it is", async () => {
  const chat = await chatWith("Others", input(by("Sam", "acme.scribe"), "From one that names nobody"), input(by("You", "acme.gone"), "From one that is gone"));
  let asked = 0;
  answer(() => void (asked += 1));
  await reading(chat, async (frames) => {
    await wait(200);
    assert.deepEqual(senders(frames), [["Sam", "Scribe", undefined], ["You", "acme.gone", undefined]]);
  });
  assert.equal(asked, 0);
});

it("shows the stored name when the plugin fails, and when it never answers", async () => {
  const chat = await chatWith("Late", input(by("Notices"), "Hello"));
  answer(() => new Promise(() => {}));
  await reading(chat, async (frames) => {
    await wait(200);
    assert.deepEqual(senders(frames), [["Notices", "Notices", undefined]]);
  });
  const outline = await pi.as(ann, (ctx) => outlineOf(chat, ctx as Ctx, 10_000, plugins()));
  assert.deepEqual((outline.entries as { summary: string }[]).map(({ summary }) => summary), ["Notices: Hello"]);
  let asked = 0;
  answer(() => {
    asked += 1;
    throw new Error("broken");
  });
  await reading(chat, async (frames) => {
    await until("the question", () => asked > 0);
    await wait(100);
    assert.deepEqual(senders(frames), [["Notices", "Notices", undefined]]);
  });
});

it("names the sender in the outline and in an archived chat too, for each reader as the plugin says", async () => {
  const eve = await person(pi.server, { name: "Eve", in: [shop as never], role: "viewer" }, context);
  const chat = await chatWith("Beds", input(by("Notices"), "Water them"));
  answer(({ messages }, ctx) => ((ctx.principal as { person?: string }).person === ann.person ? { [messages[0]!.id]: { name: "Morning report" } } : {}));
  const rows = async (who: PagePerson) => ((await pi.as(who, (ctx) => outlineOf(chat, ctx as Ctx, 10_000, plugins()))).entries as { kind: string; summary: string }[]).map(({ kind, summary }) => [kind, summary]);
  assert.deepEqual(await rows(ann), [["user", "Morning report, Notices: Water them"]]);
  for (const end = Date.now() + 10_000; ; await wait(20)) {
    const seen = await rows(eve).catch(() => undefined);
    if (seen === undefined && Date.now() < end) continue;
    assert.deepEqual(seen, [["user", "Notices: Water them"]]);
    break;
  }
  await pi.as(ann, (ctx) => archive(ctx as Ctx, chat));
  await wait(500);
  assert.deepEqual(await rows(ann), [["user", "Morning report, Notices: Water them"]]);
  await reading(chat, async (frames) => {
    await until("the name", () => senders(frames).some(([name]) => name === "Morning report"));
  });
});

const entry = (id: number, name = "Notices"): Entry => ({ id, kind: "pi.harness.input", ...input(by(name), `Words ${id}`) });
/** A chat's projector, whose plugin answers `sender` for each message once `gate` lets it. */
function standIn(sender: (id: number) => PhoneSender, gate: () => Promise<void> = async () => {}): Projector {
  const ctx = context as Ctx;
  const names = async ({ messages }: { readonly messages: readonly { readonly id: number }[] }) => {
    await gate();
    return Object.fromEntries(messages.map(({ id }) => [id, sender(id)]));
  };
  const plugins: Plugins = { of: () => ({ title: "Notices", senders: { names } }), host: { root: ((work: (own: Ctx) => Promise<unknown>) => work(ctx)) as never } };
  return new Projector("s1", String, undefined, undefined, undefined, undefined, new SenderNames("s1", plugins, ctx));
}
const namesIn = ({ entries }: Frame) => (entries as Shown[]).map(({ id, origin }) => [id, origin?.name]);

it("corrects a chat once at most, and shows the stored name instead of one that can't be seen whole", async () => {
  const joined = Array(60).fill("👨").join("\u200d");
  for (const [given, shown] of [[joined, "Notices"], [`a${"\u0301".repeat(200)}`, "Notices"], ["\u3164", "Notices"], ["👩‍👩‍👧 Family", "👩‍👩‍👧 Family"]] as const) {
    const frames: Frame[] = [];
    // A round without end would never let the test's own clock tick: the socket ends it.
    const stream = new ChatStream(1, { entries: [entry(1)], docs: {} }, standIn(() => ({ name: given })), (frame) => {
      if (frames.push(frame) > 20) throw new Error("It sends without end.");
    });
    stream.attach({});
    await wait(50);
    stream.detach();
    assert.equal(frames.length, shown === "Notices" ? 1 : 2, given.slice(0, 5));
    assert.deepEqual(namesIn(frames.at(-1)!), [[1, shown]]);
  }
  // A stored one the same.
  assert.equal((standIn(() => ({ name: "" })).entry(entry(1, joined)) as Shown).origin?.name, "Notices");
});

it("tells an app that comes back the names of what it has already", async () => {
  const entries = Array.from({ length: 60 }, (_, index) => entry(index + 1));
  const view = { entries, docs: {} };
  const known = standIn((id) => ({ name: `Name ${id}` }));
  const frames: Frame[] = [];
  const stream = new ChatStream(1, view, known, (frame) => void frames.push(frame));
  // On a new connection, and on the same one, where this end knows the names already.
  for (let round = 1; round <= 2; round += 1) {
    frames.length = 0;
    stream.attach({ afterEntryId: 58 });
    await until("the names", () => frames.length === 2);
    const names = new Map(frames.flatMap(namesIn) as [number, string][]);
    // The app may never have loaded those further back: they would come up in the wrong place.
    assert.deepEqual([...names.keys()].sort((a, b) => a - b), Array.from({ length: 52 }, (_, index) => index + 9), String(round));
    assert.ok([...names].every(([id, name]) => name === `Name ${id}`));
  }
  stream.detach();
});

it("corrects a page of history after it came, and nothing the app has let go of", async () => {
  const gates: (() => void)[] = [];
  const projector = standIn((id) => ({ name: `Name ${id}` }), () => new Promise((resolve) => gates.push(resolve)));
  const frames: Frame[] = [];
  const stream = new ChatStream(1, { entries: [entry(9)], docs: {} }, projector, (frame) => frames.push(frame));
  stream.attach({});
  const page = [entry(3), entry(4)].map((each) => projector.entry(each));
  frames.push({ type: "older", entries: page });
  void stream.named(page);
  await until("both questions", () => gates.length === 2);
  gates[1]!();
  await until("the page's names", () => frames.length === 3);
  assert.deepEqual((frames[2]!.entries as Shown[]).map(({ id, origin }) => [id, origin?.name]), [[3, "Name 3"], [4, "Name 4"]]);
  // The app started over from a new head meanwhile: entry 9 is gone there.
  stream.advance({ entries: [entry(9), { id: 10, kind: "pi.compaction", head: 10, model: [{ role: "user", content: "summary" }] }], docs: {} });
  await until("the new start", () => frames.length === 4);
  gates[0]!();
  await wait(50);
  assert.equal(frames.length, 4);
  stream.detach();
});
