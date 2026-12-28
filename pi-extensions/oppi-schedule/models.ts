// The models a new session in a place may use.

import { type Ctx, type Host, type PiRoamPrincipal, until, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { SessionModels } from "@earendil-works/pi-roam/v1/providers";
import { namedProviders } from "./provider-ids.ts";

export type Offered = Pick<ModelChoice, "provider" | "model"> & {
  /** `<provider>/<model>`, as the Oppi plugin names them to the app. */
  readonly id: string;
  /** What the app may still have it saved as. */
  readonly former?: string;
};

/** The nearest provider's first: the first of all is what Roam starts a session with where no default is set. */
export const modelsAt = (host: Pick<Host<PiRoamPrincipal>, "root">, workspace: WorkspaceId, ctx: Ctx): Promise<Offered[]> =>
  host.root(async (root) => {
    const worker = withTicks(await root.get(SessionModels, { workspace, agents: "new" }), "worker");
    if (worker === undefined) return [];
    await until(worker.complete, (complete) => complete, root);
    return namedProviders(await worker.list({}, root)).flatMap(({ id, formerId, provider, models }) =>
      models.map(({ model }) => ({ id: `${id}/${model}`, ...(formerId ? { former: `${formerId}/${model}` } : {}), provider, model })),
    );
  }, ctx);
