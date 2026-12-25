// Starts a run: its session, made as the person who decided the schedule last, and the message in it. A stop at any point
// leaves a run that is started again, and its message is sent once: it carries the run's id, which Roam takes once.

import { type Ctx, isChordError, type PersonId, type Reference, sessionOf, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import type { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { nearestDefaults } from "@earendil-works/pi-roam/v1/server/sessions";
import { SessionControl, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { agentsOf } from "./agents.ts";
import type { Places } from "./book.ts";
import type { Reason, Run } from "./contract.ts";
import { modelsAt } from "./models.ts";
import { schedulePlugin } from "./plugin.ts";
import { Refusal, wordsOf } from "./refusals.ts";
import { NoRight, type Sessions } from "./session.ts";
import type { Kept, OpenRun, Store } from "./store.ts";

type Place = NonNullable<Places>[string];

/** What stands between the schedule's own words and ours. */
const OURS = "\n\n---\nThis is a run";
/** Whether `text`, which this plugin sent, is a run's: it also sends the answers to proposals. */
export const isRunText = (text: string): boolean => text.includes(OURS);
/** What a run's agent is told, after the schedule's own words. Never its name, which Roam lets an agent change. */
export const runText = (prompt: string, run: Pick<Run, "kind" | "at">, now: number, timeZone: string): string => {
  const at = new Intl.DateTimeFormat("en", { dateStyle: "full", timeStyle: "short", timeZone }).format(run.at);
  const late = run.kind === "due" && now - run.at > 5 * 60_000;
  return `${prompt}${OURS}${run.kind === "manual" ? ", started by hand," : ""} of a schedule${run.kind === "manual" ? "" : `, due ${at} (${timeZone})`}.${late ? " It starts late: this computer was off or asleep." : ""} Nobody is watching. Ask only if you can't go on without an answer. If there is nothing the person needs to read, end your answer with the line: Nothing to report`;
};

/** The model a run uses that starts now: its agent's, or why that can't start; the schedule's own; else what Roam's own start page would begin a session with there. */
export const modelsFor = ({ host, sessions }: { readonly host: () => ServerRuntime["host"]; readonly sessions: Sessions }) => {
  const agents = agentsOf({ host, sessions });
  return async ({ definition, person }: Kept, workspace: WorkspaceId, ctx: Ctx): Promise<ModelChoice> => {
    if (definition.agent !== null) {
      const { now, cant } = await agents.stands(definition.agent, person, workspace, ctx);
      if (now === undefined || cant !== "") throw new Refusal(cant);
      return now.runsOn;
    }
    if (definition.model !== null) return definition.model;
    const { model } = await sessions.as(person, (own) => nearestDefaults(workspace, own as never), ctx);
    const [first] = model === null ? await modelsAt(host(), workspace, ctx) : [];
    const found = model ?? (first && { provider: first.provider, model: first.model, thinking: "medium" as const });
    if (found === undefined) throw new Refusal("This project has no model to use. Add a model provider in Pi Roam.");
    return found;
  };
};
export type ModelFor = ReturnType<typeof modelsFor>;

export function starter(roam: { readonly host: () => ServerRuntime["host"]; readonly store: Reference<typeof Store>; readonly sessions: Sessions; readonly places: () => Places; readonly now: () => number }) {
  const { store, sessions } = roam;
  const modelFor = modelsFor(roam);
  const agents = agentsOf(roam);

  return {
    /**
     * Finds the session a stop left behind just after it was made, before the run knew of it: Roam gives a new session no
     * key to ask for it by. It is one of the schedule's name, in its place, made by its person since the run was written,
     * with nothing said in it, that no run has.
     */
    findLeft: async ({ workspace, name }: Place, person: PersonId, since: number, ctx: Ctx): Promise<WorkspaceId | undefined> => {
      const rows = await sessions.madeBy(person, workspace, since, ctx);
      for (const row of rows) {
        if (row.name !== name || (await store.runIn({ session: row.workspace }, ctx)) !== null) continue;
        const facts = await sessions.facts(row.workspace, ctx);
        if (facts && (!facts.summary || (facts.summary.run === "idle" && facts.summary.busy === 0 && facts.summary.answeredAt === 0))) return row.workspace;
      }
      return undefined;
    },
    /** `keepsTo`: the model that was decided for this run before. */
    start: async (kept: Kept, { workspace, name }: Place, { run }: OpenRun, keepsTo: ModelChoice | undefined, ctx: Ctx): Promise<void> => {
      const { definition, person } = kept;
      const model = keepsTo ?? (definition.agent === null ? await modelFor(kept, workspace, ctx) : undefined);
      const plain = await sessions.as(person, async (own) => {
        const place = await own.get(Workspace, { workspace });
        // Also when its session is there already: the right may have gone since.
        if (!place.makes?.value.includes(SessionWorkspace.name)) throw new NoRight();
        return run.session ?? (definition.agent === null ? (await place.makeWorkspace!({ kind: SessionWorkspace.name, name, input: { model: model! } }, own)).workspace : undefined);
      }, ctx);
      // Never without its agent: it starts as that, or not at all.
      const session = plain ?? (await agents.start({ agent: definition.agent!, run: run.run, person, workspace, about: name, model }, ctx));
      if (run.session === null) await store.made({ run: run.run, session }, ctx);
      await sessions.root(async (own) => {
        const control = await own.get(SessionControl, { session: sessionOf(session) });
        const text = runText(definition.prompt, run, roam.now(), definition.trigger.timeZone);
        await control.send({ text, author: { kind: "plugin", plugin: schedulePlugin.name, name: "Schedules" }, requestId: run.run }, own);
      }, ctx);
      await store.follow({ run: run.run, state: "working" }, ctx);
    },
    /** Why a start failed, in the history's terms. */
    why: async (error: unknown, { schedule }: OpenRun, { person }: Kept, nameOf: (person: PersonId) => Promise<string>): Promise<{ reason: Reason; said: string }> => {
      if (roam.places()?.[schedule] === undefined) return { reason: "gone", said: "" };
      if (error instanceof NoRight || isChordError(error, "forbidden")) return { reason: "rights", said: await nameOf(person) };
      return { reason: "failed", said: wordsOf(error) ?? "" };
    },
  };
}
