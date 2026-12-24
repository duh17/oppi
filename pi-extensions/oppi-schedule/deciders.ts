// Who may decide about a schedule in a project, as Roam has it at that moment.

import { type Ctx, callerKeyOf, PI_WORKSPACE, type PersonId, type Reference, ShareList, type ThingId, until, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { RolePersons, type Things } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { ScheduleKind } from "./contract.ts";
import type { Sessions } from "./session.ts";

type Roam = { readonly sessions: Sessions; readonly things: Reference<typeof Things> };

/** Whether `person` may be asked about something in `place`: Roam lets nobody below a Participant answer. */
const mayBeAsked = async ({ things }: Roam, person: PersonId, place: WorkspaceId, ctx: Ctx) =>
  (await things.answerOf({ workspace: place, thing: place, callerKey: callerKeyOf({ kind: "person", person }) }, ctx))?.ticks.includes("request") === true;

/** Whether `person` may decide about `schedule`: somebody who may not is not even told its name. */
export const mayDecide = async (roam: Roam, person: PersonId, place: WorkspaceId, schedule: ThingId, ctx: Ctx) =>
  (await mayBeAsked(roam, person, place, ctx)) &&
  (await roam.things.answerOf({ workspace: place, thing: schedule, callerKey: callerKeyOf({ kind: "person", person }) }, ctx))?.ticks.includes("edit") === true;

/** Those who may change `schedule`, or make one when it is undefined, and start its runs' sessions, which act for them. */
export async function decidersOf(roam: Roam, place: WorkspaceId, schedule: ThingId | undefined, ctx: Ctx): Promise<PersonId[]> {
  const { sessions } = roam;
  const persons = await sessions.root(async (own) => until((await own.get(RolePersons, { workspace: PI_WORKSPACE })).persons, () => true, own), ctx);
  const may = async (person: PersonId) =>
    (schedule === undefined ? (await mayBeAsked(roam, person, place, ctx)) && (await sessions.mayMake(person, place, ScheduleKind.name, ctx)) : await mayDecide(roam, person, place, schedule, ctx)) &&
    sessions.mayMake(person, place, SessionWorkspace.name, ctx);
  const able: PersonId[] = [];
  for (const person of persons) if (await may(person)) able.push(person);
  const [first] = able;
  if (first === undefined) return [];
  // An owner with no role of their own there is asked only when nobody else can be: Roam refuses to ask both.
  const { rows } = await sessions.as(first, async (own) => until((await own.get(ShareList, { workspace: place, thing: "" as never })).list, () => true, own), ctx);
  const automatic = new Set(rows.flatMap(({ party, owner, rowHere }) => (party.kind === "person" && owner && !rowHere ? [party.person] : [])));
  const named = able.filter((person) => !automatic.has(person));
  return named.length > 0 ? named : able;
}
