// Times in the reader's words, for the page: how often a schedule runs, and when.

import { type CronSpec, cronSpecs, daysAndTimes, tidied } from "./cron.ts";
import type { Trigger } from "./contract.ts";
import type { Texts } from "./messages.ts";

const list = (items: readonly string[], locale: string | undefined) => new Intl.ListFormat(locale, { type: "conjunction" }).format(items);
/** 2023-01-01 was a Sunday. */
export const weekday = (day: number, locale: string | undefined, width: "long" | "short" = "long") =>
  new Intl.DateTimeFormat(locale, { weekday: width, timeZone: "UTC" }).format(Date.UTC(2023, 0, 1 + day));
export const timeOfDay = (time: string, locale: string | undefined) => {
  const [hour, minute] = time.split(":").map(Number) as [number, number];
  return new Intl.DateTimeFormat(locale, { timeStyle: "short", timeZone: "UTC" }).format(Date.UTC(2023, 0, 1, hour, minute));
};
export const ownZone = () => Intl.DateTimeFormat().resolvedOptions().timeZone;

/** `at` as a day and a time: "Today, 08:30", "Mon, 28 Dec, 08:30". */
export function moment(at: number, now: number, locale: string | undefined): string {
  const day = (ms: number) => new Date(ms).toDateString();
  const time = new Intl.DateTimeFormat(locale, { timeStyle: "short" }).format(at);
  const near = [-1, 0, 1].find((days) => day(now + days * 86_400_000) === day(at));
  if (near !== undefined) {
    const word = new Intl.RelativeTimeFormat(locale, { numeric: "auto" }).format(near, "day");
    return `${word.charAt(0).toLocaleUpperCase(locale)}${word.slice(1)}, ${time}`;
  }
  const far = Math.abs(at - now) > 300 * 86_400_000;
  return `${new Intl.DateTimeFormat(locale, { weekday: "short", day: "numeric", month: "short", ...(far ? { year: "numeric" } : {}) }).format(at)}, ${time}`;
}

/** "15 minutes", "2 hours", "7 days". */
export const span = (ms: number, locale: string | undefined) => {
  const [value, unit] = ms % 86_400_000 === 0 ? [ms / 86_400_000, "day"] : ms % 3_600_000 === 0 ? [ms / 3_600_000, "hour"] : [ms / 60_000, "minute"];
  return new Intl.NumberFormat(locale, { style: "unit", unit, unitDisplay: "long" }).format(value);
};

/** "3 min", "1 hr 38 min"; of less than a minute, a minute. */
export const lasted = (ms: number, locale: string | undefined) => {
  const minutes = Math.max(1, Math.round(ms / 60_000));
  const of = (value: number, unit: string) => (value === 0 ? [] : [new Intl.NumberFormat(locale, { style: "unit", unit, unitDisplay: "short" }).format(value)]);
  return [...of(Math.floor(minutes / 60), "hour"), ...of(minutes % 60, "minute")].join(" ");
};

const everyNth = ({ hours, minutes, days, months, weekdays }: CronSpec) => {
  if (hours.size !== 24 || days.size !== 31 || months.size !== 12 || weekdays.size !== 7) return undefined;
  const at = [...minutes];
  const step = at.length === 1 ? 60 : at[1]! - at[0]!;
  return at[0] === 0 && at.length * step === 60 && at.every((minute, index) => minute === index * step) ? step : undefined;
};

/** `at` whole, for a reader of whom neither the day nor the time zone is known: "Thu, 17 Dec 2026, 09:00 CET". */
export const stamp = (at: number, timeZone: string) =>
  new Intl.DateTimeFormat("en-GB", { weekday: "short", day: "numeric", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit", timeZoneName: "short", timeZone }).format(at);

/** `at` for a text that stays as it is while it waits, so never "Tomorrow": "Thu, Dec 24, 8:00 AM"; the year where it is far off. */
export const dated = (at: number, now: number) =>
  new Intl.DateTimeFormat("en", { weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit", ...(Math.abs(at - now) > 300 * 86_400_000 ? { year: "numeric" } : {}) }).format(at);

const PLACE = /^(?:Africa|America|Antarctica|Arctic|Asia|Atlantic|Australia|Europe|Indian|Pacific)\/(?:.+\/)?(.+)$/;
const UTC = /^(?:Etc\/)?(?:UTC|UCT|Universal|Zulu)$/;
/** Whether `timeZone` is named by a place, or is UTC. Of the others one can't tell what time it is there: Etc/GMT+5 is behind, not ahead. */
export const namesPlace = (timeZone: string) => PLACE.test(timeZone) || UTC.test(timeZone);
/** `text` with the time zone in words, when it isn't the reader's: "…, Berlin time". */
export function inZone(text: string, timeZone: string, t: Texts, reader: string | null = ownZone()): string {
  if (timeZone === reader) return text;
  const place = PLACE.exec(timeZone)?.[1];
  return t("inZone", text, place !== undefined ? t("zoneOf", place.replaceAll("_", " ")) : UTC.test(timeZone) ? "UTC" : t("otherZone"));
}

/** "Weekdays at 08:30", "Every 2 hours", "Once, tomorrow, 09:00"; the time zone when it isn't the reader's (null: not known). */
export function often(trigger: Trigger, now: number, t: Texts, locale: string | undefined, reader: string | null = ownZone()): string {
  const zoned = (text: string) => inZone(text, trigger.timeZone, t, reader);
  switch (trigger.type) {
    case "at":
      return t("onceAt", reader === null ? stamp(trigger.at, trigger.timeZone) : moment(trigger.at, now, locale));
    case "every":
      return t("everySpan", span(trigger.intervalMs, locale));
    case "cron": {
      const simple = daysAndTimes(trigger.expression);
      if (simple !== undefined) {
        const on = simple.weekdays.join();
        const days = on === "0,1,2,3,4,5,6" ? t("everyDay") : on === "1,2,3,4,5" ? t("weekdays") : on === "0,6" ? t("weekends") : t("everyDayOn", list(simple.weekdays.map((day) => weekday(day, locale)), locale));
        return zoned(t("atTimes", days, list(simple.times.map((time) => timeOfDay(time, locale)), locale)));
      }
      const specs = cronSpecs(trigger.expression);
      const minutes = specs.length === 1 ? everyNth(specs[0]!) : undefined;
      return minutes === undefined ? zoned(tidied(trigger.expression)) : t("everySpan", span(minutes * 60_000, locale));
    }
  }
}
