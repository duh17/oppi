// Where runs stand on the calendar: under and beside each other, folded, over midnight, and on the days the clocks change.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import type { CalendarRun, CalendarTime, Trigger } from "../contract.ts";
import { beside, drawnTo, endOf, foldDays, isOften } from "../fold.ts";
import { addDays, type Block, dayOf, daysOf, isDay, isRare, type Item, keyOf, layDay, minuteOf, moved, nearest, pick, timeAt, weekStart } from "../layout.ts";

// The clocks go forward on 8 March 2026 and back on 1 November.
process.env.TZ = "America/Los_Angeles";
const HOUR = 3_600_000;
const at = (text: string) => new Date(text).getTime();
const item = (id: string, from: string, to = from, weight = 1): Item => ({ id, at: at(from), end: at(to), weight });
/** An hour is 60 high and a block at least 20, so a short run may be 40 minutes off; 200 wide has room for three, and a "+3" is 20. */
const lay = (items: readonly Item[], day = "2026-12-23", width = 200) => layDay(items, dayOf(day), { width, hour: 60, block: 20, lane: 60, rest: 20 });
const box = ({ items, rest, top, height, left, width }: Block<Item>) => [items.map(({ id }) => id).join("+"), rest ? "rest" : "", top, height, Math.round(left), Math.round(width)];
const overlap = (a: Block<Item>, b: Block<Item>) => a.top < b.top + b.height && b.top < a.top + a.height && a.left < b.left + b.width - 0.01 && b.left < a.left + a.width - 0.01;

describe("short runs at one time", () => {
  it("stand under each other in the order of their times, each as wide as the day", () => {
    const blocks = lay([item("c", "2026-12-23T08:20"), item("b", "2026-12-23T08:10"), item("a", "2026-12-23T08:00"), item("d", "2026-12-23T12:00")]);
    assert.deepEqual(blocks.map(box), [["a", "", 480, 20, 0, 200], ["b", "", 500, 20, 0, 200], ["c", "", 520, 20, 0, 200], ["d", "", 720, 20, 0, 200]]);
  });

  it("are never too far off their time: the lightest is left out, beside the one before it, and what needs somebody never", () => {
    const blocks = lay([item("a", "2026-12-23T08:00"), item("b", "2026-12-23T08:05"), item("rare", "2026-12-23T08:05", undefined, 10), item("c", "2026-12-23T08:10"), item("bad", "2026-12-23T08:15", undefined, 35)]);
    assert.deepEqual(blocks.map(box), [["a", "", 480, 20, 0, 200], ["rare", "", 500, 20, 0, 180], ["b+c", "rest", 500, 20, 180, 20], ["bad", "", 520, 20, 0, 200]]);
    const crowd = lay([..."abcdefghij"].map((id) => item(id, "2026-12-23T08:00")));
    assert.deepEqual(crowd.map(({ items, rest, top }) => [items.length, rest, top]), [[1, false, 480], [1, false, 500], [1, false, 520], [7, true, 520]]);
  });

  it("are as high as they took, but give way to the next", () => {
    assert.deepEqual(lay([item("a", "2026-12-23T08:00", "2026-12-23T08:35")]).map(box), [["a", "", 480, 35, 0, 200]]);
    assert.deepEqual(lay([item("a", "2026-12-23T08:00", "2026-12-23T08:35"), item("b", "2026-12-23T08:25")]).map(box), [["a", "", 480, 25, 0, 200], ["b", "", 505, 20, 0, 200]]);
  });

  it("stay on their day at its end, and in order", () => {
    assert.deepEqual(lay([item("a", "2026-12-23T23:40"), item("b", "2026-12-23T23:50"), item("c", "2026-12-23T23:55")]).map(box), [["a", "", 1380, 20, 0, 200], ["b", "", 1400, 20, 0, 200], ["c", "", 1420, 20, 0, 200]]);
  });
});

describe("a run that lasts", () => {
  it("stays at its time, with the others beside it, and nothing covers anything", () => {
    const blocks = lay([item("long", "2026-12-23T13:00", "2026-12-23T14:38"), item("a", "2026-12-23T13:30"), item("b", "2026-12-23T14:00"), item("c", "2026-12-23T14:10"), item("d", "2026-12-23T14:15"), item("e", "2026-12-23T14:20")]);
    const long = blocks.find(({ items }) => items[0]!.id === "long")!;
    assert.deepEqual([long.top, long.height, long.width], [780, 98, 100]);
    for (const one of blocks) for (const other of blocks) if (one !== other) assert.ok(!overlap(one, other), `${box(one)} and ${box(other)}`);
    assert.deepEqual(blocks.flatMap(({ items }) => items.map(({ id }) => id)).sort(), ["a", "b", "c", "d", "e", "long"]);
  });

  it("is one of as many as can be read: the rest is a number, never one that needs somebody", () => {
    const many = ["a", "b", "c", "d"].map((id) => item(id, "2026-12-23T08:00", "2026-12-23T10:00"));
    assert.deepEqual(lay([...many, item("bad", "2026-12-23T08:05", "2026-12-23T09:06", 35)]).map(box), [["a", "", 480, 120, 60, 60], ["b", "", 480, 120, 120, 60], ["c+d", "rest", 480, 20, 180, 20], ["bad", "", 485, 61, 0, 60]]);
    assert.deepEqual(lay(many.slice(2), undefined, 90).map(box), [["c", "", 480, 120, 0, 70], ["d", "rest", 480, 20, 70, 20]]);
  });
});

describe("midnight", () => {
  it("cuts a run in two, and leaves a short one on its own day, whole", () => {
    const over = item("over", "2026-12-23T23:00", "2026-12-24T01:30");
    assert.deepEqual([lay([over]).map(box), lay([over], "2026-12-24").map(box)], [[["over", "", 1380, 60, 0, 200]], [["over", "", 0, 90, 0, 200]]]);
    const late = item("late", "2026-12-23T23:55", "2026-12-24T00:04");
    assert.deepEqual([lay([late]).map(box), lay([late], "2026-12-24")], [[["late", "", 1420, 20, 0, 200]], []]);
  });

  it("belongs to the day it begins", () => assert.deepEqual([lay([item("a", "2026-12-24T00:00")]).length, lay([item("a", "2026-12-24T00:00")], "2026-12-24")[0]!.top], [0, 0]));
});

describe("the days the clocks change", () => {
  it("last 23 and 25 hours, and are days like others in their week and month", () => {
    const [spring, autumn] = [dayOf("2026-03-08"), dayOf("2026-11-01")];
    assert.deepEqual([(spring.end - spring.start) / HOUR, (autumn.end - autumn.start) / HOUR], [23, 25]);
    assert.deepEqual(daysOf("week", "2026-03-10", 0).map(({ key }) => key.slice(8)), ["08", "09", "10", "11", "12", "13", "14"]);
    const november = daysOf("month", "2026-11-15", 0);
    assert.deepEqual([november.length, november[0]!.key, november.at(-1)!.key], [35, "2026-11-01", "2026-12-05"]);
    for (const [index, day] of november.entries()) if (index > 0) assert.equal(november[index - 1]!.end, day.start);
  });

  it("have a run at 03:30 stand at 03:30, and the 01:30 that comes twice under itself", () => {
    for (const day of ["2026-03-08", "2026-11-01"]) assert.equal(lay([item("a", `${day}T03:30`)], day)[0]!.top, 210);
    const first = at("2026-11-01T01:30");
    const twice = [{ id: "first", at: first, end: first, weight: 1 }, { id: "second", at: first + HOUR, end: first + HOUR, weight: 1 }];
    assert.deepEqual(lay(twice, "2026-11-01").map(box), [["first", "", 90, 20, 0, 200], ["second", "", 110, 20, 0, 200]]);
  });

  it("offer nothing in the hour that never comes", () => {
    assert.equal(timeAt("2026-03-08", 2 * 60 + 15, 0), undefined);
    assert.equal(timeAt("2026-03-08", 3 * 60 + 15, 0), at("2026-03-08T03:15"));
  });
});

describe("a press on an empty time", () => {
  const now = at("2026-12-23T15:40");
  it("means its quarter hour, or the next one to come while its hour lasts, and nothing in the past", () => {
    const press = (time: string) => timeAt("2026-12-23", minuteOf(at(`2026-12-23T${time}`)), now);
    assert.deepEqual([press("16:44"), press("15:05"), press("14:50")].map((time) => time && new Date(time).toTimeString().slice(0, 5)), ["16:30", "15:45", undefined]);
    assert.equal(timeAt("2026-12-22", 23 * 60, now), undefined);
    assert.equal(timeAt("2026-12-23", 15 * 60 + 30, at("2026-12-23T15:45")), undefined);
  });
});

describe("a range", () => {
  it("begins on the first day of the week of the reader's language", () => {
    assert.deepEqual(["en-US", "de", "en-GB", "ar-EG", "nonsense language"].map(weekStart), [0, 1, 1, 6, 1]);
    assert.deepEqual([0, 1].map((first) => daysOf("week", "2026-12-20", first)[0]!.key), ["2026-12-20", "2026-12-14"]);
  });

  it("of a month has four to six whole weeks", () => {
    assert.deepEqual([daysOf("month", "2026-02-10", 0).length, daysOf("month", "2026-12-23", 0).length, daysOf("month", "2026-08-01", 0).length], [28, 35, 42]);
  });

  it("goes on by weeks, days and months, and stays in a shorter month", () => {
    assert.deepEqual([moved("week", "2026-12-28", 1), moved("day", "2026-03-08", 1), moved("month", "2026-01-31", 1), moved("month", "2026-01-15", -1), addDays("2026-11-01", 1)], ["2027-01-04", "2026-03-09", "2026-02-28", "2025-12-15", "2026-11-02"]);
  });

  it("is named by a day there is", () => assert.deepEqual(["2026-12-23", "2026-02-30", "2026-2-3", "today", "9999-99-99"].map(isDay), [true, false, false, false, false]));
});

describe("a schedule that runs often", () => {
  const every = (hours: number): Trigger => ({ type: "every", intervalMs: hours * HOUR, timeZone: "UTC" });
  const cron = (expression: string): Trigger => ({ type: "cron", expression, timeZone: "UTC" });
  const run = (schedule: string, time: string, state = "done"): CalendarRun => ({ schedule, run: { run: `${schedule}${time}`, at: at(time), state, startedAt: at(time), endedAt: state === "working" || state === "waiting" ? 0 : at(time) + 1 } }) as never;
  const time = (text: string) => at(text) as CalendarTime["at"];
  const days = ["2026-12-22", "2026-12-23", "2026-12-24"].map((key) => dayOf(key).start);

  it("is one of every six hours, or of four times a day", () => {
    assert.deepEqual([every(6), every(8), cron("*/15 * * * *"), cron("45 7,19 * * *"), cron("0 8,12,16,20 * * *"), cron("0 8,9 * * *; 30 10,11 * * *")].map(isOften), [true, false, true, false, true, true]);
    assert.deepEqual([every(24), every(168), cron("0 8 * * 1-5"), cron("0 8 * * 1"), cron("0 8 1 * *")].map(isRare), [false, true, false, true, true]);
  });

  const often = (...counts: number[]) => new Map([["often" as never, counts]]);
  const folded = (runs: readonly CalendarRun[]) => foldDays(days, runs, [], often()).folds;

  it("is a line a day, with how many ran, failed and come, and leaves the others alone", () => {
    const found = foldDays(days, [run("often", "2026-12-22T10:00"), run("often", "2026-12-23T00:00", "failed"), run("often", "2026-12-23T06:00", "skipped"), run("daily", "2026-12-23T07:00")], [{ schedule: "daily" as never, at: [time("2026-12-23T12:00")] }], often(0, 2));
    assert.deepEqual(found.folds.map(({ day, ran, failed, coming, state }) => [day, ran, failed, coming, state]), [[0, 1, 0, 0, "done"], [1, 2, 1, 2, "failed"]]);
    assert.deepEqual([found.runs, found.coming].map((all) => all.map(({ schedule }) => schedule)), [["daily"], ["daily"]]);
  });

  it("stands as the last that finished went: failed, until one goes well; what waits isn't in it", () => {
    const [bad, good] = [run("often", "2026-12-23T01:00", "failed"), run("often", "2026-12-23T02:00")];
    const after = (state: string) => run("often", "2026-12-23T03:00", state);
    assert.deepEqual([[good, bad], [bad], [bad, after("skipped")], [bad, after("working")], [good, after("working")], [good, after("waiting")], [after("skipped")]].map((runs) => folded(runs)[0]!.state), ["done", "failed", "failed", "failed", "working", "done", "skipped"]);
    const { runs, folds } = foldDays(days, [after("waiting")], [], often());
    assert.deepEqual([runs.length, folds], [1, []]);
  });

  it("is no longer red for a day once a later day went well, and has no count where the history begins in the middle of it", () => {
    const [yesterday, today] = [run("often", "2026-12-22T23:00", "failed"), run("often", "2026-12-23T01:00")];
    const [fold] = folded([yesterday]);
    const besides = (kept: readonly CalendarRun[], all = true) => { const { state, failed, cut } = beside(fold!, days, kept.map(({ run }) => run), all); return [state, failed, cut]; };
    assert.deepEqual([besides([yesterday]), besides([run("often", "2026-12-23T01:00", "working"), yesterday]), besides([today, yesterday])], [["failed", 1, false], ["failed", 1, false], ["done", 1, false]]);
    assert.deepEqual([besides([yesterday], false), besides([yesterday, run("often", "2026-12-21T23:00")], false)], [["failed", 1, true], ["failed", 1, false]]);
  });

  it("stays red for every day of a schedule that keeps failing", () => {
    const [yesterday, today] = [run("often", "2026-12-22T23:00", "failed"), run("often", "2026-12-23T01:00", "failed")];
    const [fold] = folded([yesterday]);
    assert.equal(beside(fold!, days, [today, yesterday].map((each) => each.run), true).state, "failed");
  });

  it("is also any other, on a day it ran as often", () => {
    const hours = ["08", "09", "10", "11"].map((hour) => run("daily", `2026-12-23T${hour}:00`));
    assert.deepEqual(foldDays(days, hours, [], new Map()).folds.map(({ day, ran }) => [day, ran]), [[1, 4]]);
    assert.equal(foldDays(days, hours.slice(1), [], new Map()).runs.length, 3);
  });
});

describe("a run that is there longer than it is drawn", () => {
  const since = (until: string) => ({ ...item("asks", "2026-12-23T08:00", "2026-12-24T15:00", 34), until: at(until) });
  const on = (run: Item, day: string) => lay([run], day).map(box);
  it("is on every day until now, and takes no more room on them than what it worked", () => {
    assert.deepEqual([on(since("2026-12-23T08:00"), "2026-12-23"), on(since("2026-12-23T08:00"), "2026-12-24")], [[["asks", "", 480, 20, 0, 200]], [["asks", "", 0, 20, 0, 200]]]);
    // Also when it has gone on for less than the half hour that others need to be on another day.
    assert.equal(on({ ...since("2026-12-23T23:50"), at: at("2026-12-23T23:50"), end: at("2026-12-24T00:10") }, "2026-12-24").length, 1);
    assert.deepEqual([on(since("2026-12-23T09:00"), "2026-12-23"), on(since("2026-12-23T09:00"), "2026-12-24"), on(since("2026-12-23T09:00"), "2026-12-25")], [[["asks", "", 480, 60, 0, 200]], [["asks", "", 0, 20, 0, 200]], []]);
  });
});

describe("a run's end", () => {
  const [due, started, answered, now] = [at("2026-12-23T08:00"), at("2026-12-23T14:00"), at("2026-12-23T19:00"), at("2026-12-23T19:20")];
  /** How long after its time a run is there, and is drawn, in minutes: one that began at 14:00, or as `more` says. */
  const lasts = (more: object) => {
    const run = { at: due, startedAt: started, workFrom: started, endedAt: 0, ...more } as never;
    return [endOf(run, now), drawnTo(run, now)].map((end) => (end - due) / 60_000);
  };
  it("is as long after its time as it took, also while it works late", () => {
    assert.deepEqual([lasts({ state: "working" }), lasts({ state: "done", endedAt: at("2026-12-23T14:30") }), lasts({ state: "starting", startedAt: 0, workFrom: 0 }), lasts({ state: "skipped", startedAt: 0, workFrom: 0, endedAt: now })], [[320, 320], [30, 30], [0, 0], [0, 0]]);
  });
  it("goes by what it worked, not by how long it waited for an answer; it is there while it hasn't ended", () => {
    // After ten minutes it asked, and was answered five hours later.
    const workFrom = answered - 10 * 60_000;
    assert.deepEqual([lasts({ state: "waiting" }), lasts({ state: "working", workFrom }), lasts({ state: "done", workFrom, endedAt: answered + 5 * 60_000 })], [[320, 0], [320, 30], [15, 15]]);
  });
});

it("a day of the month names what makes it unlike the others, the heaviest where not all fit, and keeps the rest in one", () => {
  const items = [1, 1, 30, 1, 10, 35].map((weight, id) => ({ id, weight }));
  const ids = (room: number, from = items) => { const { shown, left } = pick(from, room, 10); return [shown, left].map((each) => each.map(({ id }) => id)); };
  assert.deepEqual([ids(4), ids(3), ids(1)], [[[2, 4, 5], [0, 1, 3]], [[2, 5], [0, 1, 3, 4]], [[], [0, 1, 2, 3, 4, 5]]]);
  assert.deepEqual([ids(3, items.slice(0, 2)), ids(1, items.slice(5))], [[[], [0, 1]], [[5], []]]);
});

it("the keys go to the nearest in the next day, the first of two as near", () => assert.deepEqual([nearest([480, 485, 500], 490), nearest([10, 20], 15), nearest([], 5)], [1, 0, -1]));

it("a time is on the reader's own day", () => assert.equal(keyOf(Date.UTC(2026, 11, 24, 7, 59)), "2026-12-23"));
