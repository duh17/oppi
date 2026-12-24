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

function onDay(spec: CronSpec, day: Temporal.PlainDate): boolean {
  if (!spec.months.has(day.month)) return false;
  const date = spec.days.has(day.day);
  const weekday = spec.weekdays.has(day.dayOfWeek % 7);
  return spec.eitherDay ? date || weekday : date && weekday;
}

/** The times of `specs` on `day`, in order; one twice where two agree. */
function timesOn(specs: readonly CronSpec[], day: Temporal.PlainDate, timeZone: string): number[] {
  const due: number[] = [];
  const on = specs.filter((spec) => onDay(spec, day));
  if (on.length === 0) return [];
  const start = day.toZonedDateTime(timeZone).epochMilliseconds;
  // On a day of 24 hours no clock moves: its times are sums. Temporal finds the others, a hundred times slower.
  const whole = day.add({ days: 1 }).toZonedDateTime(timeZone).epochMilliseconds - start === DAY_MS;
  for (const { hours, minutes } of on)
    for (const hour of hours)
      for (const minute of minutes)
        due.push(whole ? start + (hour * 60 + minute) * 60_000 : day.toZonedDateTime({ timeZone, plainTime: new Temporal.PlainTime(hour, minute) }).epochMilliseconds);
  return due.sort((a, b) => a - b);
}

const dayAt = (ms: number, timeZone: string) => Temporal.Instant.fromEpochMilliseconds(ms).toZonedDateTimeISO(timeZone).toPlainDate();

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
      let day = dayAt(after, trigger.timeZone).subtract({ days: 1 });
      for (let looked = 0; looked < HORIZON_DAYS; looked += 1, day = day.add({ days: 1 }))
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
      for (let day = dayAt(now, trigger.timeZone).add({ days: 1 }), end = after - 2 * DAY_MS; ; day = day.subtract({ days: 1 })) {
        const found = timesOn(specs, day, trigger.timeZone).findLast((at) => at <= now);
        if (found !== undefined) return found > after ? found : undefined;
        if (day.toZonedDateTime(trigger.timeZone).epochMilliseconds < end) return undefined;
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
