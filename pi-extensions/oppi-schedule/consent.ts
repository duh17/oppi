// Whether a run started from the phone may send where it would: the app says with it which AI providers and hosts its
// person allowed. The Oppi plugin, which knows where a model's requests go, checks that; this plugin says which model.

import { type Ctx, isChordError, type Reference, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import type { People, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { messages } from "./messages.ts";
import { Refusal } from "./refusals.ts";
import { NoRight, type Sessions } from "./session.ts";
import { modelsFor } from "./start.ts";
import { type Kept, manualRun, type ScheduleId, type Store } from "./store.ts";

/** The Oppi plugin's check, with each request; one from before it has none. */
export type RequireAllowed = (sharing: unknown, to: { readonly place: string; readonly model: ModelChoice }) => Promise<void>;
/** What that check refused with, as its `cause`: it goes back as it came, for the app to ask its person by. */
export class CheckRefused extends Error {}

type Roam = { readonly host: () => ServerRuntime["host"]; readonly store: Reference<typeof Store>; readonly sessions: Sessions; readonly people: Reference<typeof People> };
type Asked = { readonly schedule: ScheduleId; readonly workspace: WorkspaceId; readonly request: string; readonly sharing: unknown };

/** The model a run would use that starts now, for the phone to have it checked; where there is none, why, in words for a person. */
export function modelsToCheck({ host, sessions, people }: Omit<Roam, "store">) {
  const modelFor = modelsFor({ host, sessions });
  return (kept: Kept, workspace: WorkspaceId, ctx: Ctx): Promise<ModelChoice> =>
    modelFor(kept, workspace, ctx).catch(async (error: unknown) => {
      if (!(error instanceof NoRight || isChordError(error, "forbidden"))) throw error;
      throw new Refusal(messages.in(undefined)("noRight", (await people.named({ person: kept.person }, ctx))?.name ?? "Its person"));
    });
}

export function consentOf(roam: Roam) {
  const { store } = roam;
  const modelToCheck = modelsToCheck(roam);
  /** Refuses the run `request` asks for, before anything of it is written, when `sharing` doesn't allow where it would send; else it keeps to the model that was checked. */
  return async (requireAllowed: RequireAllowed | undefined, { schedule, workspace, request, sharing }: Asked, ctx: Ctx): Promise<void> => {
    const run = manualRun(schedule, request);
    // Sent again as its answer was lost: it has started, and nothing more is sent.
    if ((await store.run({ run }, ctx)) !== null) return;
    if (requireAllowed === undefined) throw new Refusal("Update the Oppi plugin in Pi Roam: this one can't check where a run would send. Nothing was started.");
    const kept = await store.one({ schedule }, ctx);
    if (kept === null) throw new Refusal(messages.in(undefined)("gone"));
    const model = await modelToCheck(kept, workspace, ctx);
    await requireAllowed(sharing, { place: workspace, model }).catch((cause: unknown) => {
      throw new CheckRefused("", { cause });
    });
    await store.keepTo({ run, model }, ctx);
  };
}
