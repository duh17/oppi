// The models a new session in a place may use.

import { type Ctx, type Host, type PiRoamPrincipal, until, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { SessionModels } from "@earendil-works/pi-roam/v1/providers";

export type Offered = Pick<ModelChoice, "provider" | "model"> & {
  /** `<provider>/<model>`, as the Oppi plugin names them to the app. */
  readonly id: string;
};

/** The nearest provider's first: the first of all is what Roam starts a session with where no default is set. */
export const modelsAt = (host: Pick<Host<PiRoamPrincipal>, "root">, workspace: WorkspaceId, ctx: Ctx): Promise<Offered[]> =>
  host.root(async (root) => {
    const worker = withTicks(await root.get(SessionModels, { workspace, agents: "new" }), "worker");
    if (worker === undefined) return [];
    await until(worker.complete, (complete) => complete, root);
    const names = new Map<string, number>();
    return (await worker.list({}, root)).toReversed().flatMap(({ provider, providerName, models }) => {
      const plain = providerName.toLowerCase().replaceAll(/[^a-z0-9]+/g, "-");
      const count = (names.get(plain) ?? 0) + 1;
      names.set(plain, count);
      return models.map(({ model }) => ({ id: `${count === 1 ? plain : `${plain}-${count}`}/${model}`, provider, model }));
    });
  }, ctx);
