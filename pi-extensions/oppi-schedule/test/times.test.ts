import assert from "node:assert/strict";
import { describe, it } from "node:test";
import type { Trigger } from "../contract.ts";
import { between, countOn, latest, next, wrongWith } from "../times.ts";

const LA = "America/Los_Angeles";
const cron = (expression: string, timeZone = "UTC"): Trigger => ({ type: "cron", expression, timeZone });
const ms = (time: string) => Date.parse(time);
const iso = (time: number | undefined) => time && new Date(time).toISOString().slice(0, 16);
/** The first `count` times after `after`. */
const times = (trigger: Trigger, after: string, count: number) => {
  const found: (string | 0 | undefined)[] = [];
  for (let at = next(trigger, ms(after), 0); at !== undefined && found.length < count; at = next(trigger, at, 0)) found.push(iso(at));
  return found;
};

describe("when a schedule is due", () => {
  it("runs a time the spring change skips as much later as the clocks jump, once, and is back the next day", () => {
    // 2026-03-08, 02:00 PST becomes 03:00 PDT: 02:30 is 03:30 PDT, 10:30 UTC.
    assert.deepEqual(times(cron("30 2 * * *", LA), "2026-03-07T12:00Z", 2), ["2026-03-08T10:30", "2026-03-09T09:30"]);
    // Due at 02:30 and 03:30: the same moment that day.
    assert.deepEqual(times(cron("30 2,3 * * *", LA), "2026-03-08T00:00Z", 2), ["2026-03-08T10:30", "2026-03-09T09:30"]);
  });

  it("runs a time the autumn change repeats the first time only", () => {
    // 2026-11-01, 02:00 PDT becomes 01:00 PST: 01:30 comes at 08:30 and at 09:30 UTC.
    const trigger = cron("30 1 * * *", LA);
    assert.deepEqual(times(trigger, "2026-10-31T12:00Z", 2), ["2026-11-01T08:30", "2026-11-02T09:30"]);
    assert.equal(iso(latest(trigger, ms("2026-10-31T12:00Z"), ms("2026-11-01T10:00Z"), 0)), "2026-11-01T08:30");
    assert.equal(latest(trigger, ms("2026-11-01T08:30Z"), ms("2026-11-01T10:00Z"), 0), undefined);
  });

  it("is due when any of several expressions is, once where two agree", () => {
    assert.deepEqual(times(cron("45 9 * * *; 30 17 * * *; 45 9 * * 1-5"), "2026-12-16T00:00Z", 3), ["2026-12-16T09:45", "2026-12-16T17:30", "2026-12-17T09:45"]);
    assert.match(wrongWith(cron("45 9 * * *; 30 25 * * *")) ?? "", /outside 0 to 23/);
  });

  it("finds 29 February, also over the eight years without one", () => {
    assert.deepEqual(times(cron("0 9 29 2 *"), "2026-01-01T00:00Z", 2), ["2028-02-29T09:00", "2032-02-29T09:00"]);
    assert.deepEqual(times(cron("0 9 29 2 *"), "2096-03-01T00:00Z", 1), ["2104-02-29T09:00"]);
    assert.equal(wrongWith(cron("0 9 29 2 *")), undefined);
  });

  it("refuses a day that never comes, and a time zone there isn't", () => {
    for (const never of ["0 9 30 2 *", "0 9 31 4,6,9,11 *"]) assert.equal(wrongWith(cron(never)), "That day never comes.");
    assert.match(wrongWith(cron("0 9 * * *", "Mars/Olympus")) ?? "", /no time zone/);
  });

  it("takes either day where the month's and the week's are both named", () => {
    // Friday the 18th, and the 20th, a Sunday.
    assert.deepEqual(times(cron("0 9 20 * 5"), "2026-12-16T00:00Z", 3), ["2026-12-18T09:00", "2026-12-20T09:00", "2026-12-25T09:00"]);
    assert.deepEqual(times(cron("0 9 * * 7"), "2026-12-16T00:00Z", 1), ["2026-12-20T09:00"]);
  });

  it("goes by the day of its own zone, ahead of UTC and behind it", () => {
    // Monday 00:15 in Kiritimati (UTC+14) is Sunday morning in UTC; Monday 23:45 in Honolulu (UTC-10) is Tuesday there.
    assert.deepEqual(times(cron("15 0 * * 1", "Pacific/Kiritimati"), "2026-12-16T00:00Z", 1), ["2026-12-20T10:15"]);
    assert.deepEqual(times(cron("45 23 * * 1", "Pacific/Honolulu"), "2026-12-16T00:00Z", 1), ["2026-12-22T09:45"]);
    assert.equal(iso(latest(cron("15 0 * * 1", "Pacific/Kiritimati"), 0, ms("2026-12-20T10:16Z"), 0)), "2026-12-20T10:15");
    assert.equal(iso(latest(cron("45 23 * * 1", "Pacific/Honolulu"), 0, ms("2026-12-22T09:44Z"), 0)), "2026-12-15T09:45");
  });

  it("comes once for a single time, and never when it is past", () => {
    const at: Trigger = { type: "at", at: 5_000 as never, timeZone: "UTC" };
    assert.deepEqual([next(at, 4_999, 0), next(at, 5_000, 0)], [5_000, undefined]);
    assert.deepEqual([latest(at, 0, 4_999, 0), latest(at, 0, 5_000, 0), latest(at, 5_000, 9_000, 0)], [undefined, 5_000, undefined]);
  });

  it("counts an interval from its anchor, the first time a whole one later", () => {
    const every: Trigger = { type: "every", intervalMs: 60_000, timeZone: "UTC" };
    assert.deepEqual([next(every, 1_000, 1_000), next(every, 61_000, 1_000), next(every, 200_000, 1_000)], [61_000, 121_000, 241_000]);
    assert.deepEqual([latest(every, 1_000, 60_999, 1_000), latest(every, 1_000, 200_000, 1_000), latest(every, 181_000, 200_000, 1_000)], [undefined, 181_000, undefined]);
  });

  it("answers only the newest of many missed times, and nothing dealt with before", () => {
    const daily = cron("0 9 * * *");
    assert.equal(iso(latest(daily, ms("2026-01-01T00:00Z"), ms("2026-12-16T08:59Z"), 0)), "2026-12-15T09:00");
    assert.equal(latest(daily, ms("2026-12-15T09:00Z"), ms("2026-12-16T08:59Z"), 0), undefined);
  });

  it("works out each day of a range once: every minute of 62 days within 50 ms, also where the clocks change", () => {
    const from = ms("2026-10-01T00:00Z");
    const list = () => between(cron("* * * * *", LA), 0, from, from + 62 * 86_400_000, 0, Number.POSITIVE_INFINITY).at;
    const took = Array.from({ length: 10 }, () => {
      const start = performance.now();
      list();
      return performance.now() - start;
    });
    assert.ok(Math.min(...took) < 50, `${took}`);
    // The hour that comes twice is due the first time only.
    assert.equal(list().length, 62 * 1_440 - 60);
  });

  it("counts on each of the reader's days what it would list, also by another zone and where the clocks change", () => {
    // In Greenland they jump over midnight.
    const zones = [LA, "UTC", "Asia/Kolkata", "America/Santiago", "Australia/Lord_Howe", "America/Godthab"];
    const triggers = zones.flatMap((zone) => [cron("* * * * *", zone), cron("*/7 0-3 * * *; */5 * * * 1-5", zone), cron("0 */6 13 * 5", zone)]);
    for (const start of ["2026-02-20T08:00Z", "2026-03-18T08:00Z", "2026-10-20T07:00Z"]) {
      // One of 23 hours, one of 25.
      const days = Array.from({ length: 21 }, (_, day) => ms(start) + day * 86_400_000 - (day > 5 ? 3_600_000 : 0) + (day > 12 ? 3_600_000 : 0));
      for (const trigger of [...triggers, { type: "every", intervalMs: 37 * 60_000, timeZone: "UTC" }, { type: "at", at: days[3]! + 5, timeZone: "UTC" }] as Trigger[])
        for (const after of [0, days[2]! + 7_777_777, days.at(-1)!]) {
          const { at } = between(trigger, after, days[0]!, days.at(-1)!, days[1]! + 77_777, 1e9);
          assert.deepEqual(countOn(trigger, after, days, days[1]! + 77_777), days.slice(1).map((end, day) => at.filter((time) => time >= days[day]! && time < end).length), JSON.stringify([start, trigger, after]));
        }
    }
  });

  it("lists the times of a range, and says when there are more", () => {
    const found = between(cron("0 * * * *"), 0, ms("2026-12-16T10:00Z"), ms("2026-12-16T13:00Z"), 0, 2);
    assert.deepEqual([found.at.map(iso), found.more], [["2026-12-16T10:00", "2026-12-16T11:00"], true]);
  });
});
