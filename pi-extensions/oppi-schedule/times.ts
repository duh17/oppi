// When a schedule is due. A time of day is due once on each of its days, in the schedule's own time zone, whatever the
// clocks do: one the spring change skips is due as much later as the clocks jump (02:30 becomes 03:30), and one the
// autumn change repeats is due the first time only. Server code: it uses Temporal.

import { type CronSpec, cronSpecs } from "./cron.ts";
import type { Trigger } from "./contract.ts";

const DAY_MS = 86_400_000;
/** How far ahead a next time is looked for: 29 February comes at least once in it. */
const HORIZON_DAYS = 366 * 8;

/** Whether `timeZone` is one this computer knows. */
export function isTimeZone(timeZone: string): boolean {
  try {
    new Intl.DateTimeFormat("en", { timeZone });
    return true;
  } catch {
    return false;
  }
}

/** What is wrong with `trigger`, in words; undefined when nothing is. */
export function wrongWith(trigger: Trigger): string | undefined {
  if (!isTimeZone(trigger.timeZone)) return `There is no time zone "${trigger.timeZone}".`;
  if (trigger.type !== "cron") return undefined;
  try {
    cronSpecs(trigger.expression);
  } catch (error) {
    return (error as Error).message;
  }
  return next(trigger, 0, 0) === undefined ? "That day never comes." : undefined;
}

/** A day of the calendar, whatever the zone: how many since 1 January 1970. */
type DayNumber = number;
const dateOf = (day: DayNumber) => Temporal.PlainDate.from({ year: 1970, month: 1, day: 1 }).add({ days: day });
const dayAt = (ms: number, timeZone: string): DayNumber => {
  const { year, month, day } = Temporal.Instant.fromEpochMilliseconds(ms).toZonedDateTimeISO(timeZone);
  return Date.UTC(year, month - 1, day) / DAY_MS;
};

function onDay(spec: CronSpec, day: DayNumber): boolean {
  const at = new Date(day * DAY_MS);
  if (!spec.months.has(at.getUTCMonth() + 1)) return false;
  const date = spec.days.has(at.getUTCDate());
  const weekday = spec.weekdays.has(at.getUTCDay());
  return spec.eitherDay ? date || weekday : date && weekday;
}

/** When the days begin in each zone. Asking Temporal takes longer than all else here, and a calendar asks for the same days again and again. */
const starts = new Map<string, Map<DayNumber, number>>();
/** Some 27 years. */
const STARTS_KEPT = 10_000;
function startOf(day: DayNumber, timeZone: string): number {
  let its = starts.get(timeZone);
  if (its === undefined || its.size > STARTS_KEPT) starts.set(timeZone, (its = new Map()));
  let start = its.get(day);
  if (start === undefined) its.set(day, (start = dateOf(day).toZonedDateTime(timeZone).epochMilliseconds));
  return start;
}

/** The times of `specs` on `day`, in order; one twice where two agree. */
function timesOn(specs: readonly CronSpec[], day: DayNumber, timeZone: string): number[] {
  const due: number[] = [];
  const on = specs.filter((spec) => onDay(spec, day));
  if (on.length === 0) return [];
  const start = startOf(day, timeZone);
  // On a day of 24 hours no clock moves: its times are sums. Temporal finds the others, a hundred times slower.
  const whole = startOf(day + 1, timeZone) - start === DAY_MS;
  for (const { hours, minutes } of on)
    for (const hour of hours)
      for (const minute of minutes)
        due.push(whole ? start + (hour * 60 + minute) * 60_000 : dateOf(day).toZonedDateTime({ timeZone, plainTime: new Temporal.PlainTime(hour, minute) }).epochMilliseconds);
  return due.sort((a, b) => a - b);
}

/** The times after `after`, in order, each day worked out once; `anchor` is where an interval counts from. */
function* timesAfter(trigger: Trigger, after: number, anchor: number): Generator<number, undefined> {
  switch (trigger.type) {
    case "at":
      if (trigger.at > after) yield trigger.at;
      return;
    case "every":
      for (let count = Math.max(1, Math.floor((after - anchor) / trigger.intervalMs) + 1); ; count += 1) yield anchor + count * trigger.intervalMs;
    case "cron": {
      const specs = cronSpecs(trigger.expression);
      let last = after;
      // From the day before: a time the clocks moved may lie on the other side of midnight.
      let day = dayAt(after, trigger.timeZone) - 1;
      for (let looked = 0; looked < HORIZON_DAYS; looked += 1, day += 1)
        for (const at of timesOn(specs, day, trigger.timeZone))
          if (at > last) {
            yield (last = at);
            looked = 0;
          }
    }
  }
}

/** The first time after `after`. Undefined: none comes. */
export const next = (trigger: Trigger, after: number, anchor: number): number | undefined => timesAfter(trigger, after, anchor).next().value;

/** The newest time after `after` and not after `now`: of several missed ones, the one that is run. */
export function latest(trigger: Trigger, after: number, now: number, anchor: number): number | undefined {
  switch (trigger.type) {
    case "at":
      return trigger.at > after && trigger.at <= now ? trigger.at : undefined;
    case "every": {
      const at = anchor + Math.floor((now - anchor) / trigger.intervalMs) * trigger.intervalMs;
      return at > after && at > anchor ? at : undefined;
    }
    case "cron": {
      const specs = cronSpecs(trigger.expression);
      for (let day = dayAt(now, trigger.timeZone) + 1, end = after - 2 * DAY_MS; ; day -= 1) {
        const found = timesOn(specs, day, trigger.timeZone).findLast((at) => at <= now);
        if (found !== undefined) return found > after ? found : undefined;
        if (startOf(day, trigger.timeZone) < end) return undefined;
      }
    }
  }
}

/** The times in `[from, to)` after `after`, at most `limit`, and whether there are more. */
export function between(trigger: Trigger, after: number, from: number, to: number, anchor: number, limit: number): { at: number[]; more: boolean } {
  const at: number[] = [];
  for (const time of timesAfter(trigger, Math.max(after, from - 1), anchor)) {
    if (time >= to) break;
    if (at.length === limit) return { at, more: true };
    at.push(time);
  }
  return { at, more: false };
}

/** Where the first of the sorted `values` that is not below `least` stands. */
function firstFrom(values: readonly number[], least: number): number {
  let [low, high] = [0, values.length];
  while (low < high) {
    const middle = (low + high) >> 1;
    if (values[middle]! < least) low = middle + 1;
    else high = middle;
  }
  return low;
}

/**
 * How many times after `after` there are on each of the days that begin at `days`, whose last is their end: what
 * `between` would list, without listing it, as a schedule of every minute has 1,440 a day.
 */
export function countOn(trigger: Trigger, after: number, days: readonly number[], anchor: number): number[] {
  const from = Math.max(after + 1, days[0]!);
  const counts = days.slice(1).map(() => 0);
  if (trigger.type !== "cron") {
    /** The times before `end`. */
    const before = (end: number) => (trigger.type === "at" ? Number(trigger.at < end) : Math.max(0, Math.ceil((end - anchor) / trigger.intervalMs) - 1));
    return counts.map((_, index) => Math.max(0, before(days[index + 1]!) - before(Math.max(from, days[index]!))));
  }
  let last = after;
  /** Adds the sorted `times`, each `start` later, but for those up to `last`: clocks that jump over midnight put some of a day's times into the next. */
  let at = 0;
  const add = (times: readonly number[], start: number) => {
    let next = firstFrom(times, Math.max(from, last + 1) - start);
    while (next < times.length && at < counts.length) {
      const until = firstFrom(times, days[at + 1]! - start);
      if (until > next) counts[at]! += until - next;
      next = Math.max(next, until);
      if (next < times.length) at += 1;
    }
  };
  const specs = cronSpecs(trigger.expression);
  // The times of a day without a change of the clocks, by which of `specs` are on: the same every such day.
  const usual = new Map<string, readonly number[]>();
  for (let day = dayAt(from, trigger.timeZone) - 1; ; day += 1) {
    const start = startOf(day, trigger.timeZone);
    if (start >= days.at(-1)!) return counts;
    const on = specs.filter((spec) => onDay(spec, day));
    if (on.length === 0) continue;
    if (startOf(day + 1, trigger.timeZone) - start !== DAY_MS) {
      const times = [...new Set(timesOn(on, day, trigger.timeZone))];
      add(times, 0);
      last = Math.max(last, times.at(-1)!);
      continue;
    }
    const key = on.map((spec) => specs.indexOf(spec)).join();
    let times = usual.get(key);
    if (times === undefined) usual.set(key, (times = [...new Set(on.flatMap(({ hours, minutes }) => [...hours].flatMap((hour) => [...minutes].map((minute) => (hour * 60 + minute) * 60_000))))].sort((a, b) => a - b)));
    add(times, start);
  }
}
