// Starts a run: its session, made as the person who decided the schedule last, and the message in it. A stop at any point
// leaves a run that is started again, and its message is sent once: it carries the run's id, which Roam takes once.

import { type Ctx, isChordError, type PersonId, type Reference, sessionOf, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import type { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { nearestDefaults } from "@earendil-works/pi-roam/v1/server/sessions";
import { SessionControl, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import type { Places } from "./book.ts";
import type { Reason, Run } from "./contract.ts";
import { modelsAt } from "./models.ts";
import { schedulePlugin } from "./plugin.ts";
import { Refusal, wordsOf } from "./refusals.ts";
import { NoRight, type Sessions } from "./session.ts";
import type { Kept, OpenRun, Store } from "./store.ts";

type Place = NonNullable<Places>[string];

/** What a run's agent is told, after the schedule's own words. Never its name, which Roam lets an agent change. */
export const runText = (prompt: string, run: Pick<Run, "kind" | "at">, now: number, timeZone: string): string => {
  const at = new Intl.DateTimeFormat("en", { dateStyle: "full", timeStyle: "short", timeZone }).format(run.at);
  const late = run.kind === "due" && now - run.at > 5 * 60_000;
  return `${prompt}

---
This is ${run.kind === "manual" ? "a run, started by hand," : "a run"} of a schedule${run.kind === "manual" ? "" : `, due ${at} (${timeZone})`}.${late ? " It starts late: this computer was off or asleep." : ""} Nobody is watching. Ask only if you can't go on without an answer. If there is nothing the person needs to read, end your answer with the line: Nothing to report`;
};

export function starter(roam: { readonly host: () => ServerRuntime["host"]; readonly store: Reference<typeof Store>; readonly sessions: Sessions; readonly places: () => Places; readonly now: () => number }) {
  const { store, sessions } = roam;
  /** What Roam's own start page would begin a session with. */
  const defaultAt = async (workspace: WorkspaceId, person: PersonId, ctx: Ctx): Promise<ModelChoice> => {
    const { model } = await sessions.as(person, (own) => nearestDefaults(workspace, own as never), ctx);
    const [first] = model === null ? await modelsAt(roam.host(), workspace, ctx) : [];
    const found = model ?? (first && { provider: first.provider, model: first.model, thinking: "medium" as const });
    if (found === undefined) throw new Refusal("This project has no model to use. Add a model provider in Pi Roam.");
    return found;
  };

  return {
    /**
     * Finds the session a stop left behind just after it was made, before the run knew of it: Roam gives a new session no
     * key to ask for it by. It is one of the schedule's name, in its place, made by its person since the run was written,
     * with nothing said in it, that no run has.
     */
    findLeft: async ({ workspace, name }: Place, person: PersonId, since: number, ctx: Ctx): Promise<WorkspaceId | undefined> => {
      const rows = await sessions.madeBy(person, workspace, since, ctx);
      for (const row of rows) {
        if (row.name !== name || (await store.hasSession({ session: row.workspace }, ctx))) continue;
        const facts = await sessions.facts(row.workspace, ctx);
        if (facts && (!facts.summary || (facts.summary.run === "idle" && facts.summary.busy === 0 && facts.summary.answeredAt === 0))) return row.workspace;
      }
      return undefined;
    },
    start: async ({ definition, person }: Kept, { workspace, name }: Place, { run }: OpenRun, ctx: Ctx): Promise<void> => {
      const model = definition.model ?? (await defaultAt(workspace, person, ctx));
      const session = await sessions.as(person, async (own) => {
        const place = await own.get(Workspace, { workspace });
        // Also when its session is there already: the right may have gone since.
        if (!place.makes?.value.includes(SessionWorkspace.name)) throw new NoRight();
        return run.session ?? (await place.makeWorkspace!({ kind: SessionWorkspace.name, name, input: { model } }, own)).workspace;
      }, ctx);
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
