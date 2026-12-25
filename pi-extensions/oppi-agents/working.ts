// Who works now, as one person may see it: the sessions started with an agent, who started whom, and their subagents.

import { type Ctx, callerKeyOf, type EpochMs, type PiRoamPrincipal, RequestInbox, SessionRequests, type SessionId, until, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { Things } from "@earendil-works/pi-roam/v1/server";
import type { SessionSummary } from "@earendil-works/pi-roam/v1/sessions";
import type { Work, WorkState } from "./contract.ts";
import type { Read } from "./folder.ts";
import { agentOf, inRoam, isForbidden } from "./places.ts";
import { isBusy } from "./reports.ts";
import type { ReportRow, StartRow } from "./store.ts";

/** One that is done or was stopped leaves the list after this. */
const DONE_MS = 3_600_000;
const SHOWN_MAX = 50;

type Host = Parameters<typeof inRoam>[0];
type Kept = { readonly starts: readonly StartRow[]; readonly reports: readonly ReportRow[]; readonly saved: Pick<Read, "agents"> };
const NOTES: Partial<Record<ReportRow["state"], string>> = {
  withheld: "Report withheld: it was moved to another side of a closed project, or put away where that isn't certain",
  noRole: "Not told: whoever started it has no role here any more",
  enough: "Not told: three failures in a row, and nobody stepped in",
  lost: "Not told: Pi Roam couldn't reach it for hours",
  unheard: "Whoever started it was put away, so no agent was told",
};

/**
 * Whether a session stands in the list `ms` after something last happened there. A failed one stays until somebody writes to
 * it or puts it away, and one that asks its reader something until that is answered.
 */
export function isShown(summary: Pick<SessionSummary, "run" | "busy" | "answeredAt">, asks: boolean, ms: number): boolean {
  if (asks || isBusy(summary) || summary.run === "failed") return true;
  // One nobody has written in yet is no work.
  return ms < DONE_MS && (summary.run === "stopped" || summary.answeredAt > 0);
}

export async function workFor(host: Host, { starts, reports, saved }: Kept, person: Extract<PiRoamPrincipal, { kind: "person" }>, ctx: Ctx): Promise<Work[]> {
  /** The sessions that wait for an answer this person may give: one question for all. */
  const asking = new Set(await inRoam(host, async (own) => (await (await own.get(RequestInbox, {})).actionablePage({ limit: 100 }, own)).rows.map(({ workspace, conversation }) => (conversation?.session ?? workspace) as string), ctx, person));
  return inRoam(host, async (root) => {
    const things = await root.get(Things, {});
    const callerKey = callerKeyOf({ kind: "person", person: person.person });
    const facts = new Map((starts.length === 0 ? [] : await things.factsOf({ rows: starts.map(({ session }) => session as WorkspaceId) }, root)).map((each) => [each.row as string, each]));
    const byId = new Map(starts.map((each) => [each.session, each]));
    const lately = starts
      .flatMap((row) => {
        const fact = facts.get(row.session);
        const summary = fact?.summary as SessionSummary | null | undefined;
        if (fact === undefined || !summary || !isShown(summary, asking.has(row.session), Date.now() - fact.touchedAt)) return [];
        return [{ row, at: fact.touchedAt, rank: asking.has(row.session) ? 0 : isBusy(summary) ? 1 : summary.run === "failed" ? 2 : 3 }];
      })
      .sort((a, b) => a.rank - b.rank || b.at - a.at)
      .slice(0, SHOWN_MAX);
    /** With whoever started them, however long that one rests: it says whose work it is. */
    const wanted = new Set<string>();
    for (const { row } of lately) for (let each: StartRow | undefined = row; each !== undefined && !wanted.has(each.session); each = byId.get(each.starter)) wanted.add(each.session);

    const one = async (row: StartRow): Promise<Work[]> => {
      const session = row.session as SessionId & WorkspaceId;
      const fact = facts.get(session);
      const summary = fact?.summary as SessionSummary | null | undefined;
      if (fact === undefined || !summary || !(await things.answerOf({ workspace: session, thing: session, callerKey }, root))?.ticks.includes("present")) return [];
      const { name, parent } = (await root.get(Workspace, { workspace: session })).info.value;
      const [project, waits, agent] = await Promise.all([
        parent === null ? "" : root.get(Workspace, { workspace: parent }).then((place) => place.info.value.name),
        inRoam(host, async (own) => (await (await own.get(SessionRequests, { session })).page({ closed: false, limit: 1 }, own)).rows.length > 0, root, { kind: "worker", session } as PiRoamPrincipal),
        agentOf(session, root),
      ]);
      const subagents = (await until(agent.subagents, () => true, root)).rows;
      const mates = saved.agents.filter(({ id }) => saved.agents.find((each) => each.id === row.agent)?.mayStart.includes(id));
      const state: WorkState = waits ? "needsYou" : isBusy(summary) ? "working" : summary.run === "failed" ? "failed" : summary.run === "stopped" ? "stopped" : "done";
      return [{
        session, name, agent: row.agent, project, state, at: fact.touchedAt, starter: row.starter === "" ? null : (row.starter as SessionId),
        note: NOTES[reports.find((each) => each.session === session)?.state ?? "follows"] ?? null,
        subagents: subagents
          .filter(({ run, lastActivityAt }) => run.kind === "busy" || Date.now() - lastActivityAt < DONE_MS)
          .map(({ conversation, name: called, run }) => ({
            conversation, name: called,
            // The name our spawn gives it.
            agent: mates.find((mate) => called === mate.name || called.startsWith(`${mate.name}: `))?.id ?? null,
            state: run.kind === "busy" ? "working" as const : run.kind === "idle" ? "done" as const : run.kind,
          })),
      }];
    };
    const found = (await Promise.all([...wanted].map((session) => one(byId.get(session)!).catch((error: unknown) => {
      // Put away or removed meanwhile.
      if (isForbidden(error)) return [];
      throw error;
    })))).flat();
    const seen = new Set<string>(found.map(({ session }) => session));
    // Of a starter that its reader may not see not even that there is one.
    return found.map((each) => (each.starter === null || seen.has(each.starter) ? each : { ...each, starter: null })) as (Work & { at: EpochMs })[];
  }, ctx);
}
