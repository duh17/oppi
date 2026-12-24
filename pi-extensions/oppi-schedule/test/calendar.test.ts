// The calendar the page reads: only what its reader may see, only the range asked for, and nothing to come of a
// schedule that is off.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, PI_WORKSPACE, ThingsList, until } from "@earendil-works/pi-roam/v1";
import { type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { type Calendar, SchedulesKind } from "../contract.ts";
import { ask } from "./model.ts";
import { eventually, gate, HOUR, MINUTE, roam, type Roam, type Schedule } from "./roam.ts";

const DAY = 24 * HOUR;
let r: Roam;
let thing: string;
before(async () => {
  r = await roam();
  thing = await r.as(r.ann, async (ctx) => (await until((await ctx.get(ThingsList, { workspace: PI_WORKSPACE, kind: SchedulesKind.name, from: "" })).list, ({ rows }) => rows.length > 0, ctx)).rows[0]!.thing);
});
after(() => r?.close());

const midnight = () => Math.floor(r.now() / DAY) * DAY;
/** The calendar as `who` gets it, opened in `place`. */
const calendar = (days: readonly number[], { who = r.ann as PagePerson, place = PI_WORKSPACE as string, of = undefined as string | undefined } = {}): Promise<Calendar> =>
  r.as(who, async (ctx) => {
    const book: any = await ctx.get(SchedulesKind.contract, { workspace: place as never, thing: thing as never });
    return book.calendar({ days, ...(of ? { of } : {}) }, ctx);
  });
const today = () => [midnight(), midnight() + DAY];
const daily = { trigger: { type: "cron", expression: "0 20 * * *", timeZone: "UTC" } } as const;
/** What `found` has of `schedule`: how many runs, times and folds. */
const of = ({ runs, coming, folds, schedules }: Calendar, { thing }: Schedule) => [runs, coming, folds, schedules].map((rows) => rows.filter(({ schedule }) => schedule === (thing as string)).length);

describe("the calendar", () => {
  it("has what ran and what comes, each day to its end and not beyond", async () => {
    const schedule = await r.schedule("evening", daily as never);
    await schedule.held((held, ctx) => held.runNow({ request: "now" }, ctx));
    await schedule.run("done");
    const found = await calendar(today());
    assert.deepEqual([of(found, schedule), found.now], [[1, 1, 0, 1], r.now()]);
    const [time] = found.coming.filter((each) => each.schedule === (schedule.thing as string));
    assert.equal(time!.at, midnight() + 20 * HOUR);
    const next = midnight() + 20 * HOUR;
    assert.deepEqual([of(await calendar([next - MINUTE, next]), schedule), of(await calendar([next, next + MINUTE]), schedule)], [[0, 0, 0, 0], [0, 1, 0, 1]]);
  });

  it("folds one that runs often, and lists it when it is asked for alone", async () => {
    const schedule = await r.schedule("hourly");
    await schedule.held((held, ctx) => held.runNow({ request: "now" }, ctx));
    await schedule.run("done");
    const days = [midnight(), midnight() + DAY, midnight() + 2 * DAY];
    const found = await calendar(days);
    assert.deepEqual(of(found, schedule), [0, 0, 2, 1]);
    // It is noon.
    assert.deepEqual(found.folds.filter((fold) => fold.schedule === (schedule.thing as string)).map(({ day, ran, failed, coming, state, cut }) => [day, ran, failed, coming, state, cut]), [[0, 1, 0, 11, "done", false], [1, 0, 0, 24, null, false]]);
    const alone = await calendar(today(), { of: schedule.thing });
    assert.deepEqual([of(alone, schedule), alone.schedules.length], [[1, 11, 0, 1], 1]);
  });

  it("keeps what a paused or archived one ran, and has nothing to come of it", async () => {
    for (const status of ["paused", "archived"]) {
      const schedule = await r.schedule(status, daily as never);
      await schedule.held((held, ctx) => held.runNow({ request: "now" }, ctx));
      await schedule.run("done");
      await schedule.held((held, ctx) => held.setStatus({ status }, ctx));
      assert.deepEqual(of(await calendar(today()), schedule), [1, 0, 0, 1]);
    }
  });

  it("shows nobody a schedule they may not see, not even that it is there", async () => {
    const [theirs, hidden] = [await r.schedule("theirs", daily as never), await r.schedule("hidden", daily as never)];
    const ben = await person(r.server, { name: "Ben", in: [theirs.workspace as never] }, context);
    await eventually("what he sees", async () => of(await calendar(today(), { who: ben, place: theirs.workspace }), theirs)[3] === 1);
    const found = await calendar(today(), { who: ben, place: theirs.workspace });
    assert.deepEqual(found.schedules.map(({ name }) => name), ["theirs"]);
    assert.ok(!JSON.stringify(found).includes(hidden.thing));
    assert.deepEqual(of(await calendar(today(), { who: ben, place: theirs.workspace, of: hidden.thing }), hidden), [0, 0, 0, 0]);
  });

  it("doesn't hold up Roam, however many months are asked for at once", async () => {
    const project = await r.project();
    const often = await Promise.all(Array.from({ length: 5 }, (_, count) => r.schedule(`minute-${count}`, { trigger: { type: "cron", expression: "* * * * *", timeZone: "UTC" } } as never, { project })));
    const month = (count: number) => Array.from({ length: 43 }, (_, day) => midnight() + (count * 30 + day + 1) * DAY);
    await calendar(month(0));
    let [last, longest] = [performance.now(), 0];
    const beat = setInterval(() => {
      const now = performance.now();
      longest = Math.max(longest, now - last);
      last = now;
    }, 1);
    const found = await Promise.all(Array.from({ length: 30 }, (_, count) => calendar(month(count))));
    clearInterval(beat);
    assert.deepEqual(found.map(({ folds }) => folds.filter(({ schedule, coming }) => schedule === (often[0]!.thing as string) && coming === 1_440).length), found.map(() => 42));
    // Much more than it takes, as a busy computer takes longer; listing the times took seconds.
    assert.ok(longest < 1_000, `${longest} ms in one go`);
    for (const schedule of often) await schedule.held((held, ctx) => held.setStatus({ status: "archived" }, ctx));
  });

  it("has a run that went on past midnight also when only its second day is asked for, and none that ended before", async () => {
    // Due on New Year's Day only, so that they run by hand.
    const yearly = { trigger: { type: "cron", expression: "0 12 1 1 *", timeZone: "UTC" } } as never;
    const [over, ended] = [await r.schedule("over", yearly), await r.schedule("ended", yearly)];
    const held = gate();
    r.model.plan("over", { say: "Done.", until: held.until });
    await r.at(midnight() + 23 * HOUR);
    for (const schedule of [over, ended]) await schedule.held((each, ctx) => each.runNow({ request: "late" }, ctx));
    await Promise.all([over.run("working"), ended.run("done")]);
    const at = r.now();
    await r.at(at + 100 * MINUTE);
    const second = async () => (await calendar(today())).runs.filter(({ schedule }) => [over.thing, ended.thing].includes(schedule as never)).map(({ run }) => [run.at, run.state]);
    assert.deepEqual(await second(), [[at, "working"]]);
    held.open();
    await over.run("done");
    assert.deepEqual(await second(), [[at, "done"]]);
    await r.at(at + 26 * HOUR);
    assert.deepEqual((await second()).filter(([time]) => time === at), []);
  });

  it("has a run that waits for somebody on the days after, too", async () => {
    r.model.plan("asks", { code: ask("Pick the pears a day early?") }, { say: "Done." });
    const schedule = await r.schedule("asks", { trigger: { type: "cron", expression: "0 12 1 1 *", timeZone: "UTC" } } as never);
    await r.at(midnight() + DAY + 23 * HOUR);
    await schedule.held((held, ctx) => held.runNow({ request: "late" }, ctx));
    await schedule.run("waiting");
    await r.at(r.now() + 100 * MINUTE);
    assert.deepEqual((await calendar(today())).runs.filter(({ schedule: of }) => of === (schedule.thing as string)).map(({ run }) => run.state), ["waiting"]);
  });

  it("has a waiting run of a schedule that runs often on its own, on the day it began and on each after", async () => {
    r.model.plan("hourly-asks", { code: ask("Is this order for us?") }, { say: "Done." });
    const schedule = await r.schedule("hourly-asks");
    await r.at(midnight() + DAY + 9 * HOUR + MINUTE);
    const waiting = await schedule.run("waiting");
    const day = midnight();
    const on = async (days: number) => {
      const { runs, folds } = await calendar([day + days * DAY, day + (days + 1) * DAY]);
      const mine = ({ schedule: of }: { schedule: string }) => of === (schedule.thing as string);
      return [runs.filter(mine).map(({ run }) => [run.run, run.state]), folds.filter(mine).map(({ state }) => state)];
    };
    assert.deepEqual(await on(0), [[[waiting.run, "waiting"]], [null]]);
    await r.at(day + 3 * DAY + 9 * HOUR);
    for (const days of [0, 1, 3]) assert.deepEqual((await on(days))[0], [[waiting.run, "waiting"]]);
    // The line of the others says how they went: skipped, for it.
    assert.deepEqual((await on(3))[1], ["skipped"]);
    await schedule.held((held, ctx) => held.setStatus({ status: "archived" }, ctx));
  });

  it("has a run that was answered days later only on the day it began, as long as it worked", async () => {
    r.model.plan("answered", { code: ask("Pick the plums a day early?") }, { say: "Done." });
    const schedule = await r.schedule("answered", { trigger: { type: "cron", expression: "0 12 1 1 *", timeZone: "UTC" } } as never);
    await r.at(midnight() + DAY + 9 * HOUR);
    const began = midnight();
    await schedule.held((held, ctx) => held.runNow({ request: "asks" }, ctx));
    await schedule.run("waiting");
    const its = async (day: number) => (await calendar([day, day + DAY])).runs.filter(({ schedule: of }) => of === (schedule.thing as string)).map(({ run }) => run);
    await r.at(r.now() + 2 * DAY);
    assert.deepEqual([(await its(midnight())).length, (await its(began)).length], [1, 1]);
    await r.answer(await r.asked("Pick the plums"), "Yes");
    const run = await schedule.run("done");
    assert.deepEqual([await its(midnight()), await its(began)], [[], [run]]);
    assert.deepEqual([run.endedAt - run.startedAt, run.endedAt - run.workFrom], [2 * DAY, 0]);
  });

  it("takes no restart for waiting: a run past midnight that never asked is on both days, as long as it took", async () => {
    const held = gate();
    r.model.plan("cut-off", { say: "Done.", until: held.until });
    const schedule = await r.schedule("cut-off", { trigger: { type: "cron", expression: "0 12 1 1 *", timeZone: "UTC" } } as never);
    await r.at(midnight() + DAY + 23 * HOUR);
    const began = r.now();
    await schedule.held((held, ctx) => held.runNow({ request: "late" }, ctx));
    await schedule.run("working");
    await r.at(began + 70 * MINUTE);
    await r.restart(began + 90 * MINUTE);
    await r.look();
    await r.at(began + 100 * MINUTE);
    held.open();
    const run = await schedule.run("done");
    assert.deepEqual([run.startedAt, run.workFrom, run.endedAt].map((time) => (time - began) / MINUTE), [0, 0, 100]);
    assert.deepEqual((await calendar(today())).runs.filter(({ schedule: of }) => of === (schedule.thing as string)).map(({ run: { run } }) => run), [run.run]);
  });

  it("counts what a run waited, also over a restart, and not what it worked after it", async () => {
    const held = gate();
    r.model.plan("asked-once", { code: ask("Pick the quinces a day early?") }, { say: "Done.", until: held.until });
    const schedule = await r.schedule("asked-once", { trigger: { type: "cron", expression: "0 12 1 1 *", timeZone: "UTC" } } as never);
    await r.at(midnight() + DAY + 9 * HOUR);
    const began = r.now();
    await schedule.held((held, ctx) => held.runNow({ request: "asks" }, ctx));
    await schedule.run("waiting");
    await r.restart(began + 2 * HOUR);
    await r.at(began + 5 * HOUR);
    await r.answer(await r.asked("Pick the quinces"), "Yes");
    await schedule.run("working");
    await r.restart(began + 5 * HOUR + 10 * MINUTE);
    await r.at(began + 5 * HOUR + 20 * MINUTE);
    held.open();
    const run = await schedule.run("done");
    assert.deepEqual([run.workFrom, run.endedAt].map((time) => (time - began) / MINUTE), [300, 320]);
  });

  it("is of 62 days at most, in order", async () => {
    const from = midnight();
    await calendar(Array.from({ length: 63 }, (_, day) => from + day * DAY));
    await assert.rejects(calendar([from, from + 62 * DAY + 1]), /at most 62/);
    await assert.rejects(calendar([from + DAY, from]), /in order/);
    await assert.rejects(calendar([from]));
  });
});
