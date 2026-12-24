// What a time that came leads to: a run, one skipped in sight, or nothing. By hand too.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { refused } from "@earendil-works/pi-roam/v1/testing";
import { eventually, gate, HOUR, HOURLY, MINUTE, roam, type Roam, type Schedule } from "./roam.ts";

let r: Roam;
before(async () => void (r = await roam()));
after(() => r?.close());
/** The next whole hour. */
const hour = () => (Math.floor(r.now() / HOUR) + 1) * HOUR;
const said = (runs: readonly { at: number; state: string; reason: string }[]) => runs.map(({ at, state, reason }) => [at, state, reason]);
const status = (schedule: Schedule, to: string) => schedule.held((held, ctx) => held.setStatus({ status: to }, ctx));
const byHand = (schedule: Schedule, request: string): Promise<string> => schedule.held((held, ctx) => held.runNow({ request }, ctx));
const archived = (workspace: string, on: boolean) => r.place("", (place, ctx) => place.archiveWorkspace({ workspace, archived: on }, ctx));

describe("missed times", () => {
  it("runs the newest one once", async () => {
    const schedule = await r.schedule("newest");
    const due = hour() + 4 * HOUR;
    await r.at(due + 30 * MINUTE);
    await schedule.run("done");
    await r.at(due + 31 * MINUTE);
    await r.look();
    assert.deepEqual([said(await schedule.runs()), (await schedule.definition()).next], [[[due, "done", "none"]], due + HOUR]);
    assert.match(r.model.of("newest")[0]!.messages[0]!, /It starts late/);
    await status(schedule, "paused");
  });

  it("shows one skipped as late when even the newest is older than the schedule allows", async () => {
    const schedule = await r.schedule("late", { lateMs: 10 * MINUTE as never });
    const due = hour() + 4 * HOUR;
    await r.at(due + 11 * MINUTE);
    await schedule.run("skipped");
    await r.at(due + 12 * MINUTE);
    assert.deepEqual(said(await schedule.runs()), [[due, "skipped", "late"]]);
    assert.equal(r.model.of("late").length, 0);
    await status(schedule, "paused");
  });

  it("counts none that came while it was paused", async () => {
    const schedule = await r.schedule("paused");
    await status(schedule, "paused");
    const due = hour() + 2 * HOUR;
    await r.at(due + MINUTE);
    await status(schedule, "active");
    await r.at(due + 2 * MINUTE);
    assert.deepEqual([await schedule.runs(), (await schedule.definition()).next], [[], due + HOUR]);
    await status(schedule, "paused");
  });

  it("counts none from before its times were changed", async () => {
    const start = hour();
    await r.at(start);
    const schedule = await r.schedule("changed", { trigger: { ...HOURLY, expression: "50 * * * *" } });
    await r.at(start + 30 * MINUTE);
    // Five past was before the change.
    await schedule.held((held, ctx) => held.change({ version: 0, draft: { trigger: { ...HOURLY, expression: "5 * * * *" }, prompt: "[changed] Go." } }, ctx));
    await r.at(start + 31 * MINUTE);
    assert.deepEqual([await schedule.runs(), (await schedule.definition()).next], [[], start + HOUR + 5 * MINUTE]);
    await status(schedule, "paused");
  });

  it("puts a schedule of one time away with its run, and refuses one whose time is past", async () => {
    await assert.rejects(r.schedule("past", { trigger: { type: "at", at: r.now() as never, timeZone: "UTC" } }));
    const at = r.now() + MINUTE;
    const schedule = await r.schedule("once", { trigger: { type: "at", at: at as never, timeZone: "UTC" } });
    await r.at(at + 1);
    await schedule.run("done");
    assert.deepEqual([said(await schedule.runs()), (await schedule.definition()).status], [[[at, "done", "none"]], "archived"]);
  });
});

describe("a project that is archived", () => {
  it("runs nothing, and nothing counts as missed after it is restored", async () => {
    const schedule = await r.schedule("shut");
    await archived(schedule.workspace, true);
    const due = hour() + 2 * HOUR;
    await r.at(due + MINUTE);
    await r.look();
    await archived(schedule.workspace, false);
    await r.at(due + 2 * MINUTE);
    await r.look();
    assert.deepEqual([await schedule.runs(), (await schedule.definition()).next], [[], due + HOUR]);
    await status(schedule, "paused");
  });

  it("ends a run under way as gone", async () => {
    const held = gate();
    r.model.plan("taken", { say: "Too late.", until: held.until });
    const schedule = await r.schedule("taken");
    await byHand(schedule, "1");
    await schedule.run("working");
    await archived(schedule.workspace, true);
    const run = await schedule.run("done", "failed");
    assert.deepEqual([run.state, run.reason, run.cost], ["failed", "gone", null]);
    held.open();
  });
});

describe("by hand", () => {
  it("is one run when asked twice at once, or while one works", async () => {
    const held = gate();
    r.model.plan("twice", { say: "Done.", until: held.until });
    const schedule = await r.schedule("twice");
    const [one, other] = await Promise.all([byHand(schedule, "a"), byHand(schedule, "b")]);
    assert.equal(one, other);
    await schedule.run("working");
    assert.equal(await byHand(schedule, "c"), one);
    held.open();
    await schedule.run("done");
    // The first request once more, after its run: the same one still.
    assert.equal(await byHand(schedule, one.split(":").at(-1)!), one);
    assert.equal((await schedule.runs()).length, 1);
    await status(schedule, "paused");
  });

  it("runs a paused schedule, and refuses an archived one in words", async () => {
    const schedule = await r.schedule("rest");
    await status(schedule, "paused");
    await byHand(schedule, "1");
    assert.equal((await schedule.run("done")).kind, "manual");
    await status(schedule, "archived");
    await refused(byHand(schedule, "2"), "invalid", "runArchived");
    assert.equal((await schedule.runs()).length, 1);
  });
});

describe("a clock that was years ahead and is set back", () => {
  it("leaves no schedule waiting for those years, runs no time twice, and lets no run work on for them", async () => {
    const every = await r.schedule("ahead-every", { trigger: { type: "every", intervalMs: HOUR as never, timeZone: "UTC" } });
    const schedule = await r.schedule("ahead", { limitMs: (10 * MINUTE) as never });
    const start = hour();
    await r.at(start);
    await schedule.run("done");
    const years = start + 10 * 366 * 24 * HOUR;
    await r.at(years);
    await eventually("their run", async () => (await schedule.runs()).some(({ at, state }) => at === years && state === "done"));
    await eventually("the other's", async () => (await every.runs()).some(({ at, state }) => at > start + HOUR && state === "done"));
    // Changed at that time, it counts from then.
    await every.held((held, ctx) => held.change({ version: 0, draft: { trigger: { type: "every", intervalMs: 2 * HOUR, timeZone: "UTC" }, prompt: "[ahead-every] Go." } }, ctx));
    r.model.plan("ahead", { say: "Never said.", until: gate().until });
    await r.at(years + 1_000);
    const open = await byHand(schedule, "then");
    await schedule.run("working");
    await r.at(start - MINUTE);
    await eventually("both set back", async () => (await schedule.definition()).next === start && (await every.definition()).next === start - MINUTE + 2 * HOUR);
    await r.at(start + 11 * MINUTE);
    const ended = await eventually("its limit", async () => (await schedule.runs()).find(({ run, state }) => run === open && state === "failed"));
    assert.equal(ended.reason, "limit");
    r.model.plan("ahead", { say: "Done." });
    await r.at(start + HOUR);
    await eventually("the next run", async () => (await r.look(), (await schedule.runs()).some(({ at, state }) => at === start + HOUR && state === "done")));
    assert.equal((await schedule.runs()).filter(({ at }) => at === start).length, 1);
    for (const each of [schedule, every]) await status(each, "paused");
  });
});

describe("a schedule that can't be worked out", () => {
  it("holds up no other", async (t) => {
    const broken = await r.schedule("broken", { trigger: { ...HOURLY, timeZone: "Pacific/Apia" } });
    const other = await r.schedule("other");
    const { toZonedDateTimeISO } = Temporal.Instant.prototype;
    // As when this computer no longer knows its time zone.
    t.mock.method(Temporal.Instant.prototype, "toZonedDateTimeISO", function (this: Temporal.Instant, zone: string) {
      if (zone === "Pacific/Apia") throw new RangeError("no such zone");
      return toZonedDateTimeISO.call(this, zone);
    });
    await r.at(hour());
    assert.equal((await other.run("done")).at, r.now());
    assert.deepEqual(await broken.runs(), []);
    t.mock.restoreAll();
    assert.equal((await broken.run("done")).at, r.now());
    for (const each of [broken, other]) await status(each, "paused");
  });
});

describe("a schedule deleted while its run works", () => {
  it("has the run followed to its limit, and then nothing of it is left", async () => {
    const schedule = await r.schedule("dropped", { limitMs: (10 * MINUTE) as never });
    r.model.plan("dropped", { say: "Never said.", until: gate().until });
    await byHand(schedule, "1");
    const { run, session } = await schedule.run("working");
    await r.place(schedule.workspace, (place, ctx) => place.removeThing({ thing: schedule.thing }, ctx));
    const busy = async () => ((await r.facts(session))?.summary as { busy: number }).busy;
    await eventually("its work", async () => (await busy()) === 1);
    await r.at(r.now() + 11 * MINUTE);
    await eventually("its stop", async () => (await busy()) === 0);
    await eventually("nothing left", () => r.store(async (store, ctx) => (await store.run({ run }, ctx)) === null && (await store.one({ schedule: schedule.thing }, ctx)) === null));
  });

  it("goes with its project, and so does the session", async () => {
    const schedule = await r.schedule("cleared");
    r.model.plan("cleared", { say: "Never said.", until: gate().until });
    await byHand(schedule, "1");
    const { run, session } = await schedule.run("working");
    await r.place("", (place, ctx) => place.removeWorkspace({ workspace: schedule.workspace }, ctx));
    await eventually("nothing left", () => r.store(async (store, ctx) => (await store.run({ run }, ctx)) === null && (await store.one({ schedule: schedule.thing }, ctx)) === null));
    assert.equal(await r.facts(session), undefined);
  });
});

describe("the history", () => {
  it("has one row for all that one run stood in the way of", async () => {
    const held = gate();
    r.model.plan("blocks", { say: "Done." }, { say: "Done." });
    const schedule = await r.schedule("blocks");
    await byHand(schedule, "first");
    await schedule.run("done");
    r.model.plan("blocks", { say: "Done.", until: held.until });
    await r.at(r.now() + 1);
    await byHand(schedule, "second");
    await schedule.run("working");
    const from = hour();
    await r.store(async (store, ctx) => {
      for (let index = 0; index < 300; index += 1) await store.claim({ schedule: schedule.thing, run: `${schedule.thing}:${from + index}`, at: from + index, late: false }, ctx);
    });
    const runs = await schedule.runs();
    assert.deepEqual(runs.map(({ state, count }) => [state, count]), [["skipped", 300], ["working", 1], ["done", 1]]);
    await status(schedule, "paused");
    held.open();
  });

  it("keeps 200 runs, and beyond them one that is open and one whose session is still to be put away", async () => {
    const held = gate();
    r.model.plan("long", { say: "Nothing to report" });
    const schedule = await r.schedule("long");
    await byHand(schedule, "quiet");
    const quiet = await schedule.run("done");
    r.model.plan("long", { say: "Nothing to report", until: held.until });
    await r.at(r.now() + 1);
    await byHand(schedule, "open");
    const open = await schedule.run("working");
    const from = r.now() + MINUTE;
    const id = (index: number) => `${schedule.thing}:${from + index}`;
    await r.store(async (store, ctx) => {
      for (let index = 0; index < 205; index += 1) await store.claim({ schedule: schedule.thing, run: id(index), at: from + index, late: true }, ctx);
      const there = async (run: string) => (await store.run({ run }, ctx)) !== null;
      assert.deepEqual([await there(quiet.run), await there(open.run)], [true, true]);
      assert.deepEqual([await there(id(4)), await there(id(5)), await there(id(204))], [false, true, true]);
    });
    await status(schedule, "paused");
    held.open();
    await eventually("its end", () => r.store(async (store, ctx) => (await store.run({ run: open.run }, ctx)).run.state === "done"));
  });
});
