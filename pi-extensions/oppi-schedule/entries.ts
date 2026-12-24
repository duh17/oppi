// The schedules one caller may see, with where each lives and how its last run went.

import { type Caller, callerKeyOf, type Ctx, PI_WORKSPACE, type Reference, RolePlaces, type ThingId, until, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { Things } from "@earendil-works/pi-roam/v1/server";
import type { Places } from "./book.ts";
import type { Entry } from "./contract.ts";
import type { ScheduleId, Store } from "./store.ts";

/** How far back the newest run that wasn't skipped is looked for. */
const BACK = 20;

type Sources = { readonly store: Reference<typeof Store>; readonly things: Reference<typeof Things>; readonly places: Places };

/** A schedule without how its runs went. */
export type Seen = Omit<Entry, "last" | "ran">;

/** Whether `caller` may read `schedule`, which lives in `workspace`. */
export const mayRead = async (caller: Caller, workspace: WorkspaceId, schedule: ThingId, things: Reference<typeof Things>, ctx: Ctx): Promise<boolean> =>
  (await things.answerOf({ workspace, thing: schedule, callerKey: callerKeyOf(caller) }, ctx))?.ticks.includes("read") === true;

export async function seenBy(caller: Caller, { store, things, places }: Sources, ctx: Ctx): Promise<Seen[]> {
  const { rows } = await until((await ctx.get(RolePlaces, { under: PI_WORKSPACE, kind: "", containers: false, makes: "", activity: false })).list, () => true, ctx);
  const names = new Map(rows.map(({ workspace, path, name }) => [workspace, path.length > 1 ? [...path.slice(1, -1).map((step) => step.name), name].join(" › ") : "Global"]));
  const seen: Seen[] = [];
  for (const { schedule, definition } of await store.all({}, ctx)) {
    const at = places?.[schedule];
    if (at === undefined) continue;
    if (await mayRead(caller, at.workspace, schedule, things, ctx)) seen.push({ schedule, workspace: at.workspace, name: at.name, place: names.get(at.workspace) ?? "", definition });
  }
  return seen;
}

export async function entriesFor(caller: Caller, sources: Sources, ctx: Ctx): Promise<Entry[]> {
  const entries: Entry[] = [];
  for (const seen of await seenBy(caller, sources, ctx)) {
    const newest = await sources.store.newest({ schedule: seen.schedule as ScheduleId, limit: BACK }, ctx);
    entries.push({ ...seen, last: newest[0] ?? null, ran: newest.find(({ state }) => state !== "skipped") ?? null });
  }
  return entries;
}
