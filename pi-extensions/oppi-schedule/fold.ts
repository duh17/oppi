// What of a calendar stands alone, and what is folded: a schedule that runs many times a day would fill it, so a day of
// it is one line with how many runs it has and how it stands.

import { NO_TIME } from "@earendil-works/pi-roam/v1";
import type { CalendarRun, CalendarTime, Fold, Run, RunState, Trigger } from "./contract.ts";
import { cronSpecs } from "./cron.ts";

/** From this many runs a day on, which is every six hours, a schedule is folded. */
const OFTEN = 4;

/** Whether `trigger` runs so often that every day of it is folded. */
export function isOften(trigger: Trigger): boolean {
  switch (trigger.type) {
    case "at": return false;
    case "every": return trigger.intervalMs * OFTEN <= 86_400_000;
    case "cron": return cronSpecs(trigger.expression).reduce((sum, { hours, minutes }) => sum + hours.size * minutes.size, 0) >= OFTEN;
  }
}

export const needsSomebody = (state: RunState): boolean => state === "waiting" || state === "failed";
const hasFinished = ({ state }: Run): boolean => state === "done" || state === "failed";

/** Until when `run`, which stands at the time it was due, is on the calendar by `now`: for as long as it worked, but one that hasn't ended is there until now. */
export const endOf = ({ at, startedAt, endedAt, workFrom }: Run, now: number): number =>
  startedAt === NO_TIME ? at : at + Math.max(0, endedAt === NO_TIME ? now - startedAt : endedAt - workFrom);
/** Until when it is drawn: never for the time it waited for somebody, which would push the others aside. */
export const drawnTo = (run: Run, now: number): number => (run.state === "waiting" || run.startedAt === NO_TIME ? run.at : run.at + Math.max(0, (run.endedAt === NO_TIME ? now : run.endedAt) - run.workFrom));

const newestOf = (runs: readonly Run[]) => runs.reduce<Run | undefined>((newest, run) => (newest === undefined || run.at > newest.at ? run : newest), undefined);
/** How a day with `runs` stands: whether the newest that has finished failed, then what is at work. */
function standing(runs: readonly Run[]): RunState | null {
  const finished = newestOf(runs.filter(hasFinished));
  if (finished?.state === "failed") return "failed";
  return (runs.find(({ endedAt }) => endedAt === NO_TIME) ?? finished ?? runs[0])?.state ?? null;
}

type Planned = { readonly schedule: Fold["schedule"]; readonly at: readonly CalendarTime["at"][] };
type Its = { readonly schedule: Fold["schedule"]; readonly day: number; readonly runs: CalendarRun[]; readonly coming: CalendarTime[]; count: number };

/**
 * Folds `ran` and `planned` by the days that begin at `days`, whose last is the end of the last day. Folded is each day
 * of the schedules in `often`, by how many times come on it, and one that another ran on as often, by hand or at times
 * it no longer has. One that waits for somebody is never folded: it would be hidden among those that need nobody.
 */
export function foldDays(days: readonly number[], ran: readonly CalendarRun[], planned: readonly Planned[], often: ReadonlyMap<Fold["schedule"], readonly number[]>) {
  const dayOf = (at: number) => days.findLastIndex((start) => start <= at);
  const found = new Map<string, Its>();
  const on = (schedule: Fold["schedule"], day: number) => {
    const key = `${schedule} ${day}`;
    let its = found.get(key);
    if (its === undefined) found.set(key, (its = { schedule, day, runs: [], coming: [], count: 0 }));
    return its;
  };
  const [runs, coming, folds]: [CalendarRun[], CalendarTime[], Fold[]] = [[], [], []];
  for (const each of ran) (each.run.state === "waiting" ? runs : on(each.schedule, dayOf(each.run.at)).runs).push(each);
  for (const { schedule, at } of planned) for (const time of at) on(schedule, dayOf(time)).coming.push({ schedule, at: time });
  for (const [schedule, counts] of often) for (const [day, count] of counts.entries()) if (count > 0) on(schedule, day).count = count;
  for (const its of found.values()) {
    const comes = its.coming.length + its.count;
    if (often.has(its.schedule) || its.runs.length + comes >= OFTEN) {
      const all = its.runs.map(({ run }) => run);
      folds.push({ schedule: its.schedule, day: its.day, ran: all.length, failed: all.filter(({ state }) => state === "failed").length, coming: comes, state: standing(all), cut: false });
    } else {
      runs.push(...its.runs);
      coming.push(...its.coming);
    }
  }
  return { runs, coming, folds };
}

/** `fold` of the days that begin at `days`, beside its schedule's `kept` runs, the newest first: `all` it ever had, or as many as are kept. */
export function beside(fold: Fold, days: readonly number[], kept: readonly Run[], all: boolean): Fold {
  const [start, end] = [days[fold.day]!, days[fold.day + 1]!];
  const oldest = kept.at(-1)?.at ?? start;
  // Red until a later run went well.
  const mended = fold.state === "failed" && kept.some(({ at, state }) => state === "done" && at >= end);
  return { ...fold, state: mended ? "done" : fold.state, cut: !all && oldest >= start && oldest < end };
}
