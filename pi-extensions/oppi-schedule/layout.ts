// Where everything stands on the calendar, in the reader's own days: pure, so a test needs no page.

import { cronSpecs } from "./cron.ts";
import type { Trigger } from "./contract.ts";

/** A day in this browser's time zone, "2026-12-23"; it lasts 23 to 25 hours. */
export type Day = { readonly key: string; readonly start: number; readonly end: number };
export type CalendarView = "week" | "day" | "month";

const MINUTE = 60_000;
export const DAY_MINUTES = 24 * 60;
const pad = (value: number) => String(value).padStart(2, "0");
const partsOf = (key: string) => key.split("-").map(Number) as [number, number, number];
const midnight = (key: string, days = 0) => {
  const [year, month, day] = partsOf(key);
  return new Date(year, month - 1, day + days).getTime();
};

export const keyOf = (at: number): string => {
  const day = new Date(at);
  return `${day.getFullYear()}-${pad(day.getMonth() + 1)}-${pad(day.getDate())}`;
};
export const isDay = (key: string): boolean => /^20\d\d-\d\d-\d\d$/.test(key) && keyOf(midnight(key)) === key;
export const addDays = (key: string, days: number): string => keyOf(midnight(key, days));
export const dayOf = (key: string): Day => ({ key, start: midnight(key), end: midnight(key, 1) });

/** The first day of the week where the reader's language is spoken, 0 for Sunday; Monday where that isn't known. */
export function weekStart(locale: string | undefined): number {
  try {
    const known = new Intl.Locale(locale ?? navigator.language) as Intl.Locale & { getWeekInfo?: () => { firstDay: number }; weekInfo?: { firstDay: number } };
    return (known.getWeekInfo?.() ?? known.weekInfo)!.firstDay % 7;
  } catch {
    return 1;
  }
}

/** The days `view` shows around `on`: a month with the whole weeks it touches. */
export function daysOf(view: CalendarView, on: string, first: number): Day[] {
  const weekOf = (key: string) => addDays(key, -((new Date(midnight(key)).getDay() - first + 7) % 7));
  const count = (from: string, days: number) => Array.from({ length: days }, (_, index) => dayOf(addDays(from, index)));
  if (view === "day") return [dayOf(on)];
  if (view === "week") return count(weekOf(on), 7);
  const [year, month] = partsOf(on);
  const from = weekOf(`${on.slice(0, 8)}01`);
  const last = keyOf(new Date(year, month, 0).getTime());
  return count(from, [28, 35, 42].find((days) => addDays(from, days) > last)!);
}

/** `on` moved by `by` ranges of `view`; a month's last days stay in the month they come to. */
export function moved(view: CalendarView, on: string, by: number): string {
  if (view !== "month") return addDays(on, by * (view === "week" ? 7 : 1));
  const [year, month, day] = partsOf(on);
  return keyOf(new Date(year, month - 1 + by, Math.min(day, new Date(year, month + by, 0).getDate())).getTime());
}

/** The minute of the day `at` stands at, as a clock on the wall shows it: 03:30 is 210 also where 02:00 never was. */
export const minuteOf = (at: number): number => {
  const time = new Date(at);
  return time.getHours() * 60 + time.getMinutes();
};

/**
 * What a press at `minute` of `day` means for a new schedule: the quarter hour it falls in, the next one still to come
 * where that is past but its hour isn't, and nothing in the past or in an hour the clocks skip that day.
 */
export function timeAt(day: string, minute: number, now: number): number | undefined {
  const [year, month, date] = partsOf(day);
  const hour = Math.floor(minute / 60);
  for (let quarter = Math.floor((minute % 60) / 15); quarter < 4; quarter += 1) {
    const at = new Date(year, month - 1, date, hour, quarter * 15);
    if (at.getHours() !== hour) return undefined;
    if (at.getTime() > now) return at.getTime();
  }
  return undefined;
}

/**
 * Something at a time. `end` is `at` for what takes no time yet; the heaviest is the last to be left out. `until`: how
 * far it is drawn, where that is less than it is there; on the days after it is as small as a short one.
 */
export type Item = { readonly id: string; readonly at: number; readonly end: number; readonly weight: number; readonly until?: number };
/** Where items stand in a day's column, in pixels: one, or the rest there was no room for. */
export type Block<T> = { readonly items: readonly T[]; readonly rest: boolean; readonly top: number; readonly height: number; readonly left: number; readonly width: number };
export type Metrics = {
  readonly width: number;
  readonly hour: number;
  /** The least height of a block, the least width one can be read at, and the width of a "+3". */
  readonly block: number;
  readonly lane: number;
  readonly rest: number;
};
/** A run from the day before shows on this one from so long on. */
const GOES_ON = 30 * MINUTE;
/**
 * So many blocks, some 45 minutes, a short run may stand off its time to have the whole width, and so many a run takes up
 * that really lasts: that one stays at its time, with others beside it.
 */
const OFF = 2;

/** Whether `item`, which began before `day`, went on into it; one that is there longer than it is drawn, from the first minute. */
export const goesOn = ({ at, end, until = end }: Pick<Item, "at" | "end" | "until">, day: Day): boolean => at < day.start && end >= day.start + (until < end ? MINUTE : GOES_ON);

/** `more`: what is left out beside it. */
type Box<T> = { readonly item: T; readonly top: number; readonly bottom: number; readonly more: readonly T[] };
const meets = (one: { top: number; bottom: number }, other: { top: number; bottom: number }) => one.top < other.bottom && other.top < one.bottom;
const byTime = <T extends Item>(a: Box<T>, b: Box<T>) => a.top - b.top || b.item.weight - a.item.weight || b.bottom - a.bottom;

/** Lays out the items of `day`: short ones under each other, and those that last side by side with what they share a time with, as many as can be read. */
export function layDay<T extends Item>(items: readonly T[], day: Day, { width, hour, block, lane, rest }: Metrics): Block<T>[] {
  const y = (minute: number) => (minute * hour) / 60;
  const timed = items
    .filter((item) => (item.at >= day.start && item.at < day.end) || goesOn(item, day))
    .map((item): Box<T> => {
      const top = item.at < day.start ? 0 : y(minuteOf(item.at));
      const until = item.until ?? item.end;
      return { item, top, bottom: until < day.start ? top : until >= day.end ? y(DAY_MINUTES) : y(minuteOf(until)), more: [] };
    })
    .sort(byTime);
  const lasts = ({ top, bottom }: Box<T>) => bottom - top >= OFF * block;
  const boxes = [...timed.filter(lasts), ...stack(timed.filter((box) => !lasts(box)), block, y(DAY_MINUTES))].sort(byTime);
  const blocks: Block<T>[] = [];
  const leave = (more: readonly T[], top: number, left: number) => void blocks.push({ items: more, rest: true, top, height: block, left, width: rest });
  for (let from = 0; from < boxes.length; ) {
    // All that touch each other, directly or through others.
    let to = from + 1;
    for (let bottom = boxes[from]!.bottom; to < boxes.length && boxes[to]!.top < bottom; to += 1) bottom = Math.max(bottom, boxes[to]!.bottom);
    const group = boxes.slice(from, to);
    from = to;
    const most = Math.max(1, Math.floor(width / lane));
    let { lanes, left } = share(group, Number.POSITIVE_INFINITY);
    let room = width;
    if (lanes.length > most) {
      room = width - rest;
      ({ lanes, left } = share(group, Math.max(1, Math.floor(room / lane))));
    }
    const each = room / lanes.length;
    lanes.forEach((boxesIn, index) => {
      for (const { item, top, bottom, more } of boxesIn) {
        // As wide as nothing beside it stops it.
        let until = index + 1;
        while (until < lanes.length && !lanes[until]!.some((other) => meets(other, { top, bottom }))) until += 1;
        const wide = (until - index) * each - (more.length > 0 ? rest : 0);
        blocks.push({ items: [item], rest: false, top, height: bottom - top, left: index * each, width: wide });
        if (more.length > 0) leave(more, top, index * each + wide);
      }
    });
    for (let at = 0; at < left.length; ) {
      const { top } = left[at]!;
      const more = left.slice(at).filter((box) => box.top < top + block);
      leave(more.flatMap(({ item, more }) => [item, ...more]), top, room);
      at += more.length;
    }
  }
  // As they are read, and as the keys go through them.
  return blocks.sort((a, b) => a.top - b.top || a.left - b.left);
}

/**
 * Short runs under each other in the order of their times, each `block` high, or as high as it took where there is room.
 * Where one would stand too far off its time, the lightest of those that push it is left out, beside the one before it.
 */
function stack<T extends Item>(timed: readonly Box<T>[], block: number, end: number): Box<T>[] {
  const kept = [...timed];
  const out: Box<T>[] = [];
  for (;;) {
    const tops = kept.map(({ top }) => top);
    for (let at = 1; at < tops.length; at += 1) tops[at] = Math.max(tops[at]!, tops[at - 1]! + block);
    // The last ones of a day stand above its end.
    for (let at = tops.length - 1; at >= 0; at -= 1) tops[at] = Math.min(tops[at]!, (tops[at + 1] ?? end) - block);
    const far = kept.findIndex(({ top }, at) => Math.abs(tops[at]! - top) > OFF * block);
    if (far < 0)
      return kept.map((box, at) => {
        const until = kept[at + 1]?.top ?? Number.POSITIVE_INFINITY;
        const more = out.filter(({ top }) => (at === 0 || top >= box.top) && top < until).sort(byTime);
        return { item: box.item, top: tops[at]!, bottom: Math.max(tops[at]! + block, Math.min(box.bottom, tops[at + 1] ?? end)), more: more.map(({ item }) => item) };
      });
    let [first, last] = [far, far];
    if (tops[far]! > kept[far]!.top) while (first > 0 && tops[first - 1]! + block >= tops[first]!) first -= 1;
    else while (last < tops.length - 1 && tops[last]! + block >= tops[last + 1]!) last += 1;
    let lightest = first;
    for (let at = first; at <= last; at += 1) if (kept[at]!.item.weight <= kept[lightest]!.item.weight) lightest = at;
    out.push(...kept.splice(lightest, 1));
  }
}

/** `boxes` in at most `most` lanes, the heaviest first where not all fit, and those left over, in order. */
function share<T extends Item>(boxes: readonly Box<T>[], most: number): { lanes: Box<T>[][]; left: Box<T>[] } {
  const lanes: Box<T>[][] = [];
  const left: Box<T>[] = [];
  for (const box of Number.isFinite(most) ? [...boxes].sort((a, b) => b.item.weight - a.item.weight || a.top - b.top) : boxes) {
    const free = lanes.find((lane) => !lane.some((other) => meets(other, box)));
    if (free) free.push(box);
    else if (lanes.length < most) lanes.push([box]);
    else left.push(box);
  }
  return { lanes, left: left.sort((a, b) => a.top - b.top) };
}

/** Which of `values` is nearest to `to`, the first of two that are as near; -1 where there is none. */
export const nearest = (values: readonly number[], to: number): number => values.reduce((found, value, index) => (found < 0 || Math.abs(value - to) < Math.abs(values[found]! - to) ? index : found), -1);

/** Whether `trigger` runs on half of all days at most: on a month of daily ones, these are what makes a day differ. */
export function isRare(trigger: Trigger): boolean {
  switch (trigger.type) {
    case "at": return true;
    case "every": return trigger.intervalMs >= 2 * DAY_MINUTES * MINUTE;
    case "cron": return cronSpecs(trigger.expression).every(({ days, months, weekdays, eitherDay }) => months.size < 7 || (eitherDay ? days.size < 16 && weekdays.size < 4 : days.size < 16 || weekdays.size < 4));
  }
}

/**
 * The `room` lines a day of the month has for `items`: by name, in their order, those from `special` weight on, the
 * heaviest where not all fit; the last line is for all the others.
 */
export function pick<T extends { readonly weight: number }>(items: readonly T[], room: number, special: number): { shown: readonly T[]; left: readonly T[] } {
  const named = items.filter(({ weight }) => weight >= special);
  const fit = named.length + (named.length < items.length ? 1 : 0) <= room;
  const kept = new Set(fit ? named : [...named].sort((a, b) => b.weight - a.weight).slice(0, Math.max(0, room - 1)));
  return { shown: items.filter((item) => kept.has(item)), left: items.filter((item) => !kept.has(item)) };
}
