// What the calendar's views draw, made of what the server answers.

import { NO_TIME, type ThingId } from "@earendil-works/pi-roam/v1";
import type { Calendar, CalendarSchedule, Fold, Run, RunState } from "./contract.ts";
import { drawnTo, endOf, needsSomebody } from "./fold.ts";
import { type Day, goesOn, isRare, type Item } from "./layout.ts";

/** A run, or without one a time to come. */
export type Shown = Item & { readonly schedule: CalendarSchedule; readonly run: Run | undefined };
/** A day of a schedule that runs too often to show each. */
export type Folded = { readonly id: string; readonly schedule: CalendarSchedule; readonly day: Day; readonly weight: number } & Pick<Fold, "ran" | "failed" | "coming" | "state" | "cut">;

export type Known = {
  readonly from: number;
  readonly to: number;
  /** How far the server's clock is ahead of this browser's. */
  readonly ahead: number;
  readonly items: readonly Shown[];
  readonly folds: readonly Folded[];
};

const FROM_FINE_TO_WORST: readonly RunState[] = ["done", "skipped", "starting", "working", "waiting", "failed"];
const rank = (state: RunState): number => FROM_FINE_TO_WORST.indexOf(state);

/** What needs somebody weighs most, then what is at work, then what doesn't come every day. */
export const URGENT = 30;
export const RARE = 10;
const weigh = (run: Run | undefined, rare: boolean) => (run && needsSomebody(run.state) ? URGENT + rank(run.state) : run && run.endedAt === NO_TIME ? 20 : rare ? RARE : 1);

/** `items` at `now`, which one that hasn't ended lasts to. */
export const atNow = (items: readonly Shown[], now: number): readonly Shown[] => items.map((item) => (item.run?.endedAt === NO_TIME ? { ...item, end: endOf(item.run, now), until: drawnTo(item.run, now) } : item));

export function known({ now, schedules, runs, coming, folds }: Calendar, days: readonly Day[], here: number): Known {
  const by = new Map<ThingId, CalendarSchedule>(schedules.map((schedule) => [schedule.schedule, schedule]));
  const rare = new Set(schedules.filter(({ trigger }) => isRare(trigger)).map(({ schedule }) => schedule));
  return {
    from: days[0]!.start,
    to: days.at(-1)!.end,
    ahead: now - here,
    items: [
      ...runs.map(({ schedule, run }) => ({ id: run.run as string, at: run.at, end: endOf(run, now), until: drawnTo(run, now), weight: weigh(run, rare.has(schedule)), schedule: by.get(schedule)!, run })),
      // Its run will have the same id, so what is open on it goes on.
      ...coming.map(({ schedule, at }) => ({ id: `${schedule}:${at}`, at, end: at, weight: weigh(undefined, rare.has(schedule)), schedule: by.get(schedule)!, run: undefined })),
    ].sort((a, b) => a.at - b.at || a.schedule.name.localeCompare(b.schedule.name)),
    folds: folds
      .map(({ schedule, day, ...fold }) => ({ ...fold, id: `${schedule}/${days[day]!.key}`, schedule: by.get(schedule)!, day: days[day]!, weight: fold.state && needsSomebody(fold.state) ? URGENT + rank(fold.state) : 0 }))
      .sort((a, b) => a.day.start - b.day.start || a.schedule.name.localeCompare(b.schedule.name)),
  };
}

export const onDay = <T extends { readonly at: number }>(items: readonly T[], { start, end }: Day): T[] => items.filter(({ at }) => at >= start && at < end);
/** What a day has a line for, where each run has one: what began on it, and what has waited for somebody since a day before. */
export const linesOn = (items: readonly Shown[], day: Day): Shown[] => [...items.filter((item) => item.run?.state === "waiting" && goesOn(item, day)), ...onDay(items, day)];

const stateIn = (each: Shown | Folded): RunState | undefined => ("day" in each ? (each.state ?? undefined) : each.run?.state);
/** The worst that came of `all`; undefined: nothing ran yet. */
export const worstOf = (all: readonly (Shown | Folded)[]): RunState | undefined =>
  all.map(stateIn).reduce((worst, state) => (state !== undefined && (worst === undefined || rank(state) > rank(worst)) ? state : worst), undefined);
/** What on `day` needs somebody: the worst first, each kind once. */
export const needsOn = ({ items, folds }: Pick<Known, "items" | "folds">, day: Day): RunState[] =>
  (["failed", "waiting"] as const).filter((state) => [...linesOn(items, day), ...folds.filter((fold) => fold.day.key === day.key)].some((each) => stateIn(each) === state));
