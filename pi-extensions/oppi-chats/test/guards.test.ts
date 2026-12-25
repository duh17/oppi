// Each rule that keeps other chats from whoever may not have them, tried by itself: each of these fails when that rule is
// taken out. Ann isn't alone in this Pi.

import assert from "node:assert/strict";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, idOf, type SessionId, withTicks, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { INPUT_ENTRY } from "@earendil-works/pi-roam/v1/harness";
import type { PagePerson } from "@earendil-works/pi-roam/v1/testing";
import { Fence } from "../fence.ts";
import { ChatsKind, type Senders } from "../kind.ts";
import { sendersOf } from "../senders.ts";
import { answersOf } from "../server.ts";
import { type Roam, roam } from "./roam.ts";

let r: Roam;
let eve: PagePerson;
/** Where the tools are on; Eve is Editor in the office. */
let [mine, office] = ["", ""];
/** The chat whose agent asks, Private itself; and one it may read. */
let [reader, target] = ["", ""];
let hers: Senders;
before(async () => {
  r = await roam();
  [mine, office] = [await r.project("Mine"), await r.project("Office")];
  eve = await r.person("Eve", office);
  await r.allow(mine);
  reader = await r.session(mine, "Reader", [], { shared: false });
  target = await r.chat(mine, "Ladder", "Where is it?", "The ladder is by the gate.");
  hers = { people: [r.ann.person], sessions: [], plugins: false };
});
after(() => r.close());

const answers = (session = reader, host: () => unknown = () => r.server.host) => answersOf(session as SessionId, host as never);
const wordsOf = (asked: Promise<unknown>) => asked.then(() => "", (error: Error) => error.message);
/** A Pi Roam in which `change` happens between the look at the chats and the answer. */
const meanwhile = (change: () => Promise<unknown>) => {
  let roots = 0;
  const host = {
    root: async (...args: Parameters<Roam["server"]["host"]["root"]>) => {
      roots += 1;
      if (roots === 3) await change();
      return r.server.host.root(...args);
    },
  };
  return () => host;
};
const NOT_THEIRS = /one person has for themselves/;

it("answers when all is in order", async () => {
  assert.deepEqual((await answers().list({}, hers, context)).chats.map(({ id }) => id), [target]);
  assert.deepEqual((await answers().find({ words: "ladder gate" }, hers, context)).chats.map(({ id }) => id), [target]);
  assert.equal((await answers().read({ chat: target }, hers, context)).messages.length, 2);
});

it("looks again whose chat it is, before the answer", async () => {
  const lets = meanwhile(() => r.letIn(reader, eve.person));
  try {
    assert.match(await wordsOf(answers(reader, lets).list({}, hers, context)), NOT_THEIRS);
  } finally {
    await r.at(reader, (place, ctx) => place.unsetRole({ party: { kind: "person", person: eve.person } }, ctx));
  }
});

it("looks again where the chat stands that was read, before the answer", async () => {
  const other = await r.chat(mine, "Rope", "Which?", "The hemp rope is frayed.");
  assert.match(await wordsOf(answers(reader, meanwhile(() => r.setPrivate(other))).read({ chat: other }, hers, context)), /no such chat/);
});

it("looks again where each chat stands that was found or listed, before the answer", async () => {
  for (const [name, ask] of [
    ["Copper", (host: () => unknown) => answers(reader, host).find({ words: "copper nails" }, hers, context)],
    ["Brass", (host: () => unknown) => answers(reader, host).list({ limit: 50 }, hers, context)],
  ] as const) {
    const id = await r.chat(mine, name, "Which?", `The ${name.toLowerCase()} nails are sold out.`);
    assert.ok((await ask(() => r.server.host)).chats.some((chat) => chat.id === id));
    assert.ok(!(await ask(meanwhile(() => r.setPrivate(id)))).chats.some((chat) => chat.id === id), name);
  }
});

it("counts neither a plugin's words nor another person's as Ann's", async () => {
  assert.match(await wordsOf(answers().list({}, { ...hers, plugins: true }, context)), NOT_THEIRS);
  assert.match(await wordsOf(answers().list({}, { ...hers, people: [r.ann.person, eve.person] }, context)), NOT_THEIRS);
  assert.match(await wordsOf(answers().list({}, { ...hers, people: [] }, context)), NOT_THEIRS);
  assert.match(await wordsOf(answers().list({}, { ...hers, sessions: [target as SessionId] }, context)), NOT_THEIRS);
});

it("answers no chat in which another session's agent has a role", async () => {
  // Not the chat that is read: Pi Roam makes a session Private whose agent has a role outside of it.
  const party = { kind: "agent", session: await r.session(mine, "Helper", []) };
  await r.at(reader, (place, ctx) => place.setRole({ party, role: "viewer" }, ctx));
  try {
    assert.match(await wordsOf(answers().list({}, hers, context)), NOT_THEIRS);
  } finally {
    await r.at(reader, (place, ctx) => place.unsetRole({ party }, ctx));
  }
});

it("asks on the server too whether the switch is on", async () => {
  const off = await r.session(office, "Off", [], { shared: false });
  assert.match(await wordsOf(answers(off).list({}, hers, context)), /switched off here/);
});

it("lets only an Admin of a place make the switch there or turn it", async () => {
  const make = (by: PagePerson) => r.at(office, (place, ctx) => place.makeThing({ kind: ChatsKind.name, name: "Other chats", input: { disabled: [] } }, ctx), by);
  await assert.rejects(make(eve), /makeNeedsRung/);
  const { thing } = (await make(r.ann)) as { thing: string };
  const edits = (by: PagePerson) => r.as(by, async (ctx) => withTicks(await ctx.get(ChatsKind.contract, { workspace: office as WorkspaceId, thing: idOf(ChatsKind, { kind: ChatsKind.name, thing } as never)! }), "edit") !== undefined);
  assert.deepEqual([await edits(r.ann), await edits(eve)], [true, false]);
});

it("counts for a subagent who began the turn in which it was asked", async () => {
  const input = (author: object) => ({ kind: INPUT_ENTRY, data: { author }, model: [{ role: "user", content: [] }] });
  const calls = { kind: "pi.assistant", model: [{ role: "assistant", stopReason: "toolUse", content: [{ type: "toolCall" }] }] };
  const all: Record<number, object[]> = {
    1: [{ id: 1, ...input({ kind: "person", person: "eve", name: "Eve" }) }, { id: 2, ...calls }],
    2: [{ id: 3, ...input({ kind: "conversation", conversation: "1", name: "Main", main: true }) }, { id: 4, ...calls }],
  };
  const durable = { conversation: async (id: number) => ({ entries: async ({ maxEntryId = 99 }: { maxEntryId?: number }) => ({ items: all[id]!.filter((entry) => (entry as { id: number }).id <= maxEntryId).toReversed() }) }) };
  assert.deepEqual(await sendersOf(durable as never, 2 as never, context), { people: ["eve"], sessions: [], plugins: false });
});

it("holds back a chat that was archived when it was read and is back since", async () => {
  await r.as(undefined, async (ctx) => {
    const fence = new Fence(reader as SessionId, ctx as Ctx);
    assert.equal(await fence.shows({ id: target, place: mine, archived: false, private: "no" }), true);
    assert.equal(await fence.shows({ id: target, place: mine, archived: true, private: "no" }), false);
  });
});

it("holds back an archived chat that was deleted since", async () => {
  const gone = await r.chat(mine, "Gone", "Which?", "The gone one.");
  await r.archive(gone);
  const shows = () => r.as(undefined, (ctx) => new Fence(reader as SessionId, ctx as Ctx).shows({ id: gone, place: mine, archived: true, private: "no" }));
  assert.equal(await shows(), true);
  await r.at(mine, async (place, ctx) => {
    await place.archiveWorkspace({ workspace: gone, archived: false }, ctx);
    await place.removeWorkspace({ workspace: gone }, ctx);
  });
  assert.equal(await shows(), false);
});

it("answers one question of a chat's at a time, and other chats' meanwhile", async () => {
  const other = await r.session(mine, "Other reader", [], { shared: false });
  const [first, second, third] = await Promise.all([wordsOf(answers().list({}, hers, context)), wordsOf(answers().find({ words: "ladder" }, hers, context)), wordsOf(answers(other).list({}, hers, context))]);
  assert.deepEqual([first, third], ["", ""]);
  assert.match(second, /One question about other chats at a time/);
  assert.equal(await wordsOf(answers().list({}, hers, context)), "");
});
