// What ran and what is to come in a range of time, of the schedules one caller may see: for the page and for the phone.

import { type Ctx, type EpochMs, invalid, type Reference } from "@earendil-works/pi-roam/v1";
import type { Calendar } from "./contract.ts";
import type { Seen } from "./entries.ts";
import { beside, endOf, foldDays, isOften } from "./fold.ts";
import { KEPT, type Kept, type RunOf, type Store } from "./store.ts";
import { between, countOn } from "./times.ts";

const DAY = 86_400_000;
export const MAX_RANGE_MS = 62 * DAY;

type Entries<E extends Seen = Seen> = ReadonlyMap<string, E>;
type Range = {
  readonly from: number;
  readonly to: number;
  readonly now: number;
  /** At most so many runs, the newest, and so many times to come of each schedule. */
  readonly runs: number;
  readonly times: number;
};
export type Planned<E extends Seen = Seen> = { readonly entry: E; readonly at: EpochMs[]; readonly more: boolean };

const ranIn = async (entries: Entries, { from, to, runs }: Range, store: Reference<typeof Store>, ctx: Ctx): Promise<RunOf[]> =>
  (await store.between({ from: from as EpochMs, to: to as EpochMs, limit: runs }, ctx)).filter(({ schedule }) => entries.has(schedule));

/** The times to come of those of `kept` that are on and in `entries`. */
function plannedIn<E extends Seen>(entries: Entries<E>, { from, to, now, times }: Range, kept: readonly Kept[]): Planned<E>[] {
  const planned: Planned<E>[] = [];
  for (const { schedule, definition, since, anchor } of kept) {
    const entry = entries.get(schedule);
    if (entry === undefined || definition.status !== "active") continue;
    const { at, more } = between(definition.trigger, since, Math.max(from, now), to, anchor, times);
    if (at.length > 0) planned.push({ entry, at: at as EpochMs[], more });
  }
  return planned;
}

/** The runs of `entries` in the range, newest first, and the times to come of those that are on. */
export async function calendarOf<E extends Seen>(entries: Entries<E>, range: Range, store: Reference<typeof Store>, ctx: Ctx): Promise<{ ran: RunOf[]; planned: Planned<E>[] }> {
  const ran = await ranIn(entries, range, store, ctx);
  return { ran, planned: plannedIn(entries, range, await store.all({}, ctx)) };
}

/** All that is kept of a range, and all its times: a schedule of every minute has 1,440 a day. */
const ALL = { runs: 20_000, times: 100_000 };

/** The calendar of the days that begin at `days`, whose last is their end; `of` one schedule, whose runs are then all listed. */
export async function pageCalendar(entries: readonly Seen[], { days, of }: { readonly days: readonly EpochMs[]; readonly of?: string | undefined }, now: number, store: Reference<typeof Store>, ctx: Ctx): Promise<Calendar> {
  const [from, to] = [days[0]!, days.at(-1)!];
  if (days.some((day, index) => index > 0 && day <= days[index - 1]!) || to - from > MAX_RANGE_MS) throw invalid("args", "schedule: the days must be in order, and at most 62");
  const shown = new Map(entries.filter(({ schedule }) => of === undefined || schedule === of).map((entry) => [entry.schedule as string, entry]));
  const range = { from, to, now, ...ALL };
  const found = of === undefined ? await folded(shown, days, range, store, ctx) : await listed(shown, range, store, ctx);
  const named = new Set<string>([...found.runs, ...found.coming, ...found.folds].map(({ schedule }) => schedule));
  return {
    now: now as EpochMs,
    schedules: [...shown.values()]
      .filter(({ schedule }) => named.has(schedule))
      .map(({ schedule, workspace, name, place, definition: { status, moved, trigger } }) => ({ schedule, workspace, name, place, status, moved, trigger })),
    ...found,
  };
}

async function listed(shown: Entries, range: Range, store: Reference<typeof Store>, ctx: Ctx) {
  const { ran, planned } = await calendarOf(shown, range, store, ctx);
  return { runs: ran, coming: planned.flatMap(({ entry: { schedule }, at }) => at.map((time) => ({ schedule, at: time }))), folds: [] };
}

async function folded(shown: Entries, days: readonly EpochMs[], range: Range, store: Reference<typeof Store>, ctx: Ctx) {
  const { from, to, now } = range;
  const kept = await store.all({}, ctx);
  const seldom = new Map([...shown].filter(([, { definition }]) => !isOften(definition.trigger)));
  const often = new Map(
    kept
      .filter(({ schedule }) => shown.has(schedule) && !seldom.has(schedule))
      .map(({ schedule, definition: { trigger, status }, since, anchor }) => [schedule, status === "active" ? countOn(trigger, Math.max(since, now - 1), days, anchor) : []]),
  );
  const planned = plannedIn(seldom, range, kept).map(({ entry: { schedule }, at }) => ({ schedule, at }));
  const ran = await ranIn(shown, range, store, ctx);
  const { runs, coming, folds } = foldDays(days, ran, planned, often);
  // What went on into the first day, unless that is still to come; of one that runs often no run is shown, but that waits for somebody.
  const over = (from > now ? [] : await store.openAt({ at: from as EpochMs }, ctx)).filter(({ schedule, run }) => (seldom.has(schedule) || (run.state === "waiting" && shown.has(schedule))) && endOf(run, now) > from);
  // The newest runs of what is folded: a range that reaches now has them, but for those before it, which nothing here asks for.
  const history = new Map<string, RunOf["run"][]>();
  for (const { schedule } of kept)
    if (folds.some((fold) => fold.schedule === schedule && fold.ran > 0))
      history.set(schedule, to > now ? ran.flatMap((each) => (each.schedule === schedule ? [each.run] : [])) : await store.newest({ schedule, limit: KEPT }, ctx));
  return {
    runs: [...runs, ...over],
    coming,
    folds: folds.map((fold) => {
      const its = history.get(fold.schedule);
      return its === undefined ? fold : beside(fold, days, its, its.length < KEPT);
    }),
  };
}
