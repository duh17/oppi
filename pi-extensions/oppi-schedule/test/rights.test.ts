// Whoever decided a schedule last lost the right to start sessions there: nothing is started for them.

import assert from "node:assert/strict";
import { rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, PI_WORKSPACE, ThingsList, until } from "@earendil-works/pi-roam/v1";
import { People, Things } from "@earendil-works/pi-roam/v1/server";
import { type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { SchedulesKind } from "../contract.ts";
import { Routes } from "./plugins/phone/server.ts";
import { sessionsOf } from "../session.ts";
import { starter } from "../start.ts";
import { Store } from "../store.ts";
import { eventually, HOUR, roam, type Roam, type Schedule } from "./roam.ts";

const stuck = join(tmpdir(), `oppi-schedule-stuck-${process.pid}`);
let r: Roam;
before(async () => {
  process.env.OPPI_SCHEDULE_TEST_STUCK = stuck;
  r = await roam({ plugins: ["stuck", "phone"] });
});
after(async () => {
  rmSync(stuck, { force: true });
  await r?.close();
});

const hour = () => (Math.floor(r.now() / HOUR) + 1) * HOUR;
/** A schedule of Ben's, an Editor of its project. */
const bens = async (key: string): Promise<{ ben: PagePerson; schedule: Schedule }> => {
  const project = await r.project();
  const ben = await person(r.server, { name: "Ben", in: [project as never] }, context);
  return { ben, schedule: await r.schedule(key, {}, { by: ben, project }) };
};
/** Its run that was not skipped, once it has failed. */
const started = (schedule: Schedule) => eventually("its end", async () => (await schedule.runs()).find(({ state }) => state === "failed"));
const role = (schedule: Schedule, ben: PagePerson, to: string) => r.place(schedule.workspace, (place, ctx) => place.setRole({ party: { kind: "person", person: ben.person }, role: to }, ctx));
const nothing = async (key: string, schedule: Schedule, said: string) => {
  const run = await schedule.run("failed", "done");
  assert.deepEqual([run.state, run.reason, run.said, run.session], ["failed", "rights", said, null]);
  assert.deepEqual([r.model.of(key).length, await schedule.sessions()], [0, []]);
  await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
};

describe("a run by hand", () => {
  it("is not a Participant's to start, as its session isn't, and the phone says so", async () => {
    const { ben, schedule } = await bens("by-hand");
    await role(schedule, ben, "participant");
    const anns = await r.schedule("anns", {}, { project: schedule.workspace });
    assert.equal(await anns.held(async (held) => held.runNow === undefined && held.setStatus === undefined && held.definition.value.status, ben), "active");
    const phone = (who: PagePerson) =>
      r.as(who, (ctx) => r.server.host.usableRegistry(Routes)!.value.routes["POST /schedules/:id/run"]({ params: { id: anns.thing }, query: new URLSearchParams(), json: async () => ({ requestId: "p" }) }, ctx));
    await assert.rejects(phone(ben), /You may not change this schedule/);
    // Whoever makes a schedule stays Admin of it: this one is Ben's, and acts for Ann since.
    for (const status of ["paused", "active"]) await schedule.held((held, ctx) => held.setStatus({ status }, ctx));
    await assert.rejects(schedule.held((held, ctx) => held.runNow({ request: "p" }, ctx), ben), /You may not start sessions in this project/);
    assert.deepEqual([await anns.runs(), await schedule.runs()], [[], []]);
    for (const each of [schedule, anns]) await each.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
  });
});

describe("whoever sets a schedule active again", () => {
  for (const from of ["paused", "archived"])
    it(`from ${from} is who it acts for`, async () => {
      const { schedule } = await bens(`resumed-${from}`);
      const personNow = async () => (await r.schedules()).find((each) => each.schedule === schedule.thing).person;
      const before = await personNow();
      await schedule.held((held, ctx) => held.setStatus({ status: from }, ctx));
      assert.equal(await personNow(), before);
      assert.notEqual(before, r.ann.person);
      await schedule.held((held, ctx) => held.setStatus({ status: "active" }, ctx));
      assert.equal(await personNow(), r.ann.person);
      await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    });
});

describe("a person's runs", () => {
  it("start while they may start sessions, in their name", async () => {
    const { schedule } = await bens("may");
    await r.at(hour());
    assert.equal((await schedule.run("done")).state, "done");
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
  });

  for (const to of ["participant", "none"])
    it(`fail once their role is ${to}, and start nothing`, async () => {
      const { ben, schedule } = await bens(`lost-${to}`);
      await role(schedule, ben, to);
      await r.at(hour());
      await nothing(`lost-${to}`, schedule, "Ben");
    });

  it("fail once they are removed from this Pi", async () => {
    const { ben, schedule } = await bens("removed");
    await r.removePerson(ben);
    await r.at(hour());
    await nothing("removed", schedule, "Its person");
  });

  it("fail when the right goes between the session's make and its message", async () => {
    const { ben, schedule } = await bens("between");
    writeFileSync(stuck, "");
    await r.at(hour());
    await eventually("its session", async () => ((await schedule.runs())[0]?.session ?? null) !== null);
    await role(schedule, ben, "viewer");
    const restarted = r.restart();
    rmSync(stuck);
    await restarted;
    await nothing("between", schedule, "Ben");
  });
});

describe("a start cut off by a stop", () => {
  it("that hangs when it is taken up holds up no other", async (t) => {
    const { ben, schedule } = await bens("hung");
    const other = await r.schedule("not-hung");
    const host = Object.getPrototypeOf(r.server.host);
    const { root } = host;
    // Whatever is done as Ben never ends.
    t.mock.method(host, "root", function (this: unknown, work: unknown, ctx: unknown, options?: { principal?: { person?: string } }) {
      return options?.principal?.person === ben.person ? new Promise(() => {}) : root.call(this, work, ctx, options);
    });
    await r.at(hour());
    await other.run("done");
    assert.deepEqual((await schedule.runs()).map(({ state, session }) => [state, session]), [["starting", null]]);
    await r.restart();
    await r.at(hour());
    const { at } = await other.run("done");
    assert.equal(at, r.now());
    assert.equal((await started(schedule)).reason, "failed");
    t.mock.restoreAll();
    for (const each of [schedule, other]) await each.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
  });
});

describe("the session a stop left behind", () => {
  it("is only one its person made for this run, with nothing in it", async () => {
    const { ben, schedule } = await bens("left");
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const [model] = await r.models("apple");
    const session = (who: PagePerson) => r.place(schedule.workspace, async (place, ctx) => (await place.makeWorkspace({ kind: "pi.sessions.session", name: "left", input: { model } }, ctx)).workspace as string, who);
    const pass = () => new Promise((resolve) => setTimeout(resolve, 5));
    await session(ben);
    await pass();
    const since = Date.now();
    await session(r.ann);
    const find = () =>
      r.as(undefined, async (ctx) => {
        const [store, things, people] = [await ctx.get(Store, {}), await ctx.get(Things, {}), await ctx.get(People, {})];
        const host = () => r.server.host;
        const { findLeft } = starter({ host, store, sessions: sessionsOf({ host, things, people }), places: () => undefined, now: Date.now });
        return findLeft({ workspace: schedule.workspace as never, name: "left" }, ben.person, since, ctx);
      });
    assert.equal(await find(), undefined);
    const left = await session(ben);
    assert.equal(await find(), left);
  });
});

describe("whoever may see no schedule", () => {
  it("learns nothing of them from the book: only that something changed", async () => {
    const project = await r.project();
    const ben = await person(r.server, { name: "Ben", in: [project as never] }, context);
    const secret = await r.schedule("sell-the-orchard");
    await secret.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const thing = await r.as(r.ann, async (ctx) => (await until((await ctx.get(ThingsList, { workspace: PI_WORKSPACE, kind: SchedulesKind.name, from: "" })).list, ({ rows }) => rows.length > 0, ctx)).rows[0]!.thing);
    const book = () =>
      r.as(ben, async (ctx) => {
        const held: any = await ctx.get(SchedulesKind.contract, { workspace: project as never, thing: thing as never });
        return { revision: held.revision.value as string, entries: await held.entries({}, ctx) };
      });
    const before = await book();
    assert.deepEqual(before.entries, []);
    assert.match(before.revision, /^[\w-]{43}$/);
    await r.place(secret.workspace, (place, ctx) => place.renameThing({ thing: secret.thing, name: "keep-the-orchard" }, ctx));
    const after = await eventually("another revision", async () => {
      const now = await book();
      return now.revision !== before.revision && now;
    });
    assert.match(after.revision, /^[\w-]{43}$/);
  });
});
