import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, MyMarks, PI_WORKSPACE, SelectionList, until as untilWatch } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, person, type PagePerson } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { PinPlace, pinRoutes } from "../phone/pins.ts";
import { placesNow, Sessions } from "../phone/places.ts";
import { archive, openSession } from "../phone/session.ts";
import { appEvents } from "../phone/socket.ts";
import { NO_AGENTS, GLOBAL, type Roam, roam } from "./roam.ts";

// Pinned chats on a real Pi Roam with a second, switched-off computer. The computer's side is Roam's own mark and list,
// as its Coding app sets and reads them.

let pi: Roam;
let ann: PagePerson;
let shop: string;
let global: string;
before(async () => {
  pi = await roam();
  ann = await owner(pi.server, context);
  const input = { address: { host: "127.0.0.1", port: 1, user: "alex" }, hostKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMadeUpMadeUpMadeUpMadeUpMadeUpMadeUpMade"], signIn: { kind: "system" } };
  await pi.at(ann, GLOBAL, (held, ctx) => held.makeThing({ kind: "pi.ssh.host", name: "Attic", input }, ctx));
  [global = ""] = (await pi.as(ann, placesNow)).keys();
  shop = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Shop", input: { folder: pi.server.home } }, ctx))).workspace;
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const chat = async (name: string, inside = shop) => {
  const { workspace } = await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name, input: {} }, ctx));
  await pi.as(ann, (ctx) => openSession(ctx, workspace));
  return workspace;
};
type Pins = { revision: number; pins: { id: string; target: object; status: string }[]; pinId?: string };
const ask = (who: PagePerson, method: string, body?: object): Promise<any> =>
  pi.as(who, (ctx) => pinRoutes[`${method} /pins`]!({ json: async () => body } as never, ctx as Ctx));
const pins = (who = ann): Promise<Pins> => ask(who, "GET");
const ids = async (who = ann) => (await pins(who)).pins.map(({ id }) => id);
const pin = (id: string, who = ann): Promise<Pins> => ask(who, "POST", { target: { kind: "session", id } });
const put = (now: Pins, order: string[]) => ask(ann, "PUT", { baseRevision: now.revision, pins: order.map((id) => ({ id })) });
const unpinAll = async () => void (await put(await pins(), []));

/** Pinned as the computer shows it. */
const desktop = (who = ann) =>
  pi.as(who, async (ctx) => {
    const { list } = await ctx.get(SelectionList, { screen: "pi.coding.app", selection: "pi.coding.pinned-sessions", workspace: PI_WORKSPACE });
    return (await untilWatch(list, () => true, ctx)).rows.map(({ row }) => row as string);
  });
const pinAtDesktop = (id: string, value: boolean, who = ann) =>
  pi.as(who, async (ctx) => (await ctx.get(MyMarks, {})).set({ workspace: id as never, row: id as never, mark: "pi.coding.pinned", value }, ctx));

/** The place Roam keeps for the person's chat, if any. */
const placeOf = (id: string) =>
  pi.as(ann, async (ctx) => {
    const { list } = await ctx.get(SelectionList, { screen: "test", selection: Sessions.name, workspace: PI_WORKSPACE });
    return (await untilWatch(list, () => true, ctx)).rows.find(({ row }) => row === id)?.marks[PinPlace.name];
  });

it("pins a chat on the phone and on the computer alike", async () => {
  const [hay, straw] = [await chat("Hay"), await chat("Straw", GLOBAL)];
  const first = await pin(hay);
  assert.deepEqual([first.pinId, first.pins.map(({ id, target, status }) => ({ id, target, status }))], [hay, [{ id: hay, target: { kind: "session", id: hay }, status: "ok" }]]);
  assert.deepEqual(await desktop(), [hay]);
  // Twice is once, and no change.
  assert.deepEqual(await pin(hay), { ...first });
  await pinAtDesktop(straw, true);
  const both = await pins();
  assert.deepEqual(both.pins.map(({ id }) => id), await desktop());
  assert.equal(both.pins.length, 2);
  assert.ok(both.revision > first.revision);
  assert.deepEqual((await put(both, [straw])).pins.map(({ id }: { id: string }) => id), [straw]);
  assert.deepEqual(await desktop(), [straw]);
  await pinAtDesktop(straw, false);
  assert.deepEqual(await ids(), []);
});

it("keeps Roam's order until the person drags one, then theirs, with a new pin last", async () => {
  const [one, two, three] = [await chat("One"), await chat("Two"), await chat("Three")];
  for (const id of [one, two, three]) await pin(id);
  const now = await pins();
  const roams = now.pins.map(({ id }) => id);
  assert.deepEqual(roams, await desktop());
  // Taking one out moves nothing.
  const fewer = await put(now, roams.slice(1));
  await pinAtDesktop(roams[0]!, true);
  assert.deepEqual(await ids(), roams);
  assert.ok(fewer.revision > now.revision);
  const dragged = [roams[2]!, roams[0]!, roams[1]!];
  assert.deepEqual((await put(await pins(), dragged)).pins.map(({ id }: { id: string }) => id), dragged);
  const four = await chat("Four");
  await pinAtDesktop(four, true);
  assert.deepEqual(await ids(), [...dragged, four]);
  assert.equal((await desktop())[0], four);
  await unpinAll();
});

it("puts a chat pinned again last, wherever it was unpinned, and keeps no place of it", async () => {
  const chats = [await chat("North"), await chat("East"), await chat("South")];
  for (const id of chats) await pin(id);
  const names = await ids();
  const [first, second, third] = [names[2]!, names[0]!, names[1]!];
  await put(await pins(), [first, second, third]);
  await put(await pins(), [second, third]);
  assert.equal(await placeOf(first), undefined);
  assert.deepEqual((await pin(first)).pins.map(({ id }) => id), [second, third, first]);
  await pinAtDesktop(second, false);
  await pin(second);
  assert.deepEqual([(await ids())[0], await placeOf(second)], [third, undefined]);
  // Pinned already: it stays where it is.
  assert.equal((await pin(third)).pins[0]?.id, third);
  await unpinAll();
  assert.deepEqual(await Promise.all(chats.map(placeOf)), [undefined, undefined, undefined]);
});

it("changes nothing for a phone that saw an older list, and answers the newer", async () => {
  const [red, blue] = [await chat("Red"), await chat("Blue")];
  const old = await pin(red);
  await pinAtDesktop(blue, true);
  const { status, value } = await put(old, []);
  assert.deepEqual([status, value.code, value.current], [409, "revision_conflict", await pins()]);
  assert.equal((await ids()).length, 2);
  await unpinAll();
});

it("leaves an archived chat out, and has it back once it is restored", async () => {
  const [oak, elm] = [await chat("Oak"), await chat("Elm")];
  await pin(oak);
  await pin(elm);
  await pi.as(ann, (ctx) => archive(ctx, oak));
  assert.deepEqual(await ids(), [elm]);
  await assert.rejects(pin(oak), /not available/);
  await pi.at(ann, shop, (held, ctx) => held.archiveWorkspace({ workspace: oak, archived: false }, ctx));
  assert.deepEqual((await ids()).toSorted(), [oak, elm].toSorted());
  await unpinAll();
});

it("pins only chats", async () => {
  for (const target of [{ kind: "files", origin: "host", path: "~/notes" }, { kind: "session", id: `${shop}.2` }, { kind: "session" }, undefined])
    await assert.rejects(ask(ann, "POST", { target }), /Only chats/);
  await assert.rejects(pin(shop), /no session/);
  await assert.rejects(ask(ann, "PUT", { pins: [] }), /Expected/);
  assert.deepEqual(await ids(), []);
});

it("gives each person their own pins, of chats they are let in to", async () => {
  const secret = await chat("Salaries");
  await pin(secret);
  // Bob sees everything here; Eve only one other chat.
  const bob = await person(pi.server, { name: "Bob", in: [global as never], role: "viewer" }, context);
  const hall = await chat("Hall");
  const eve = await person(pi.server, { name: "Eve", in: [hall as never], role: "viewer" }, context);
  assert.deepEqual(await ids(bob), []);
  await pin(secret, bob);
  const his = await pins(bob);
  await ask(bob, "PUT", { baseRevision: his.revision, pins: [] });
  assert.deepEqual([await ids(bob), await ids()], [[], [secret]]);
  await assert.rejects(pin(secret, eve), /not available/);
  await assert.rejects(pinAtDesktop(secret, true, eve));
  await assert.rejects(pins(eve));
  assert.deepEqual(await ids(), [secret]);
  await unpinAll();
});

it("tells an open app of a change from the computer, and another person's nothing", async () => {
  const day = await chat("Day");
  const kim = await person(pi.server, { name: "Kim", in: [global as never], role: "viewer" }, context);
  const listen = async (ctx: Ctx) => {
    const events: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (words: string) => void events.push(JSON.parse(words) as JsonRecord), close: () => events.push({ type: "closed" }) });
    await appEvents(socket as never, undefined as never, ctx, NO_AGENTS);
    return events;
  };
  const changes = (events: JsonRecord[]) => events.filter(({ type }) => type === "pins_changed" || type === "closed");
  await pi.as(kim, async (hers) => {
    const herEvents = await listen(hers as Ctx);
    await pi.as(ann, async (ctx) => {
      const events = await listen(ctx as Ctx);
      assert.deepEqual(changes(events), []);
      for (const value of [true, false]) {
        const before = changes(events).length;
        await pinAtDesktop(day, value);
        for (const end = Date.now() + 10_000; changes(events).length === before; await new Promise((resolve) => setTimeout(resolve, 20)))
          if (Date.now() > end) throw new Error("The app never heard of it");
        assert.equal(changes(events).at(-1)?.revision, (await pins()).revision);
      }
    });
    assert.deepEqual(changes(herEvents), []);
  });
});
