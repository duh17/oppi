// Each person's short list of the models they want to see, in Roam's own database beside pins (`pin-store.ts`).
// iPhone and iPad share it because it is kept on the computer. A provider has an entry only where some
// of its models are left out: one kept whole, or added later, shows every model it gets.

import { arr, eq, type Ctx, type FacetHost, method, nul, obj, PersonId, type PiRoamPrincipal, query, str, ThingId, union, until } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";
import type { Model } from "./session.ts";

const columns = { person: PersonId, provider: ThingId, models: str() };
const Lists = oppiMobile.table("shown-models", { version: 1, columns, key: ["person", "provider"] });
/** More providers than one person has. */
const ALL = 10_000;

export const ModelListStore = oppiMobile.local("model-list", {
  version: 1,
  params: {},
  members: {
    rows: arr(obj({ person: PersonId, provider: ThingId, models: arr(str()) })),
    /** `models` null: all of them, also later ones. */
    save: method(obj({ person: PersonId, rows: arr(obj({ provider: ThingId, models: union([arr(str()), nul()]) })) }), nul()),
    clear: method(obj({ person: PersonId }), nul()),
  },
});

function modelsOf(text: string): string[] {
  try {
    const parsed: unknown = JSON.parse(text);
    return Array.isArray(parsed) ? parsed.filter((each): each is string => typeof each === "string") : [];
  } catch {
    return [];
  }
}

export function serveModelList(host: FacetHost<PiRoamPrincipal>): void {
  host.serve(ModelListStore, (_params, self) => {
    const lists = self.table(Lists);
    return {
      rows: self.derive([self.query(lists, query(Lists), ALL)], ([rows]) => rows.map(({ person, provider, models }) => ({ person, provider, models: modelsOf(models) }))),
      save: ({ person, rows }, ctx) =>
        self.tx(async (tx) => {
          for (const { provider, models } of rows) {
            if (models === null) tx.delete(lists, { person, provider });
            else tx.put(lists, { person, provider, models: JSON.stringify(models) });
          }
          return null;
        }, ctx),
      clear: ({ person }, ctx) =>
        self.tx(async (tx) => {
          tx.deleteWhere(lists, (row) => eq(row.person, person));
          return null;
        }, ctx),
    };
  });
}

/** The provider things the person saved, each with the models chosen there; undefined when nothing was chosen yet. */
export type ChosenModels = ReadonlyMap<string, ReadonlySet<string>>;
const personOf = (ctx: Ctx) => (ctx.principal as { readonly kind?: string; readonly person?: PersonId }).person;

export async function chosenModels(ctx: Ctx): Promise<ChosenModels | undefined> {
  const person = personOf(ctx);
  if (person === undefined) return undefined;
  const store = await ctx.get(ModelListStore, {});
  await until(store.rows, () => true, ctx);
  const mine = store.rows.value.filter((each) => each.person === person);
  return mine.length === 0 ? undefined : new Map(mine.map(({ provider, models }) => [provider, new Set(models)]));
}

/** Whether `model` is shown by `choice`: a provider with no entry shows all its models. */
export function isModelShown(choice: ChosenModels | undefined, model: Pick<Model, "thing" | "model">): boolean {
  if (choice === undefined) return true;
  const chosen = choice.get(model.thing);
  return chosen === undefined || chosen.has(model.model);
}

/**
 * Saves what `asked` says of each provider the app listed, by its id: "all", or the ids of the models to show. One it
 * doesn't name stays as it was: it may have come since. `null`: show all.
 */
export async function saveShown(ctx: Ctx, asked: unknown, models: readonly Model[]): Promise<{ readonly ok: true }> {
  const person = personOf(ctx);
  if (person === undefined) throw new Error("Choose models as a person.");
  const store = await ctx.get(ModelListStore, {});
  if (asked === null) {
    await store.clear({ person }, ctx);
    return { ok: true };
  }
  const given = typeof asked === "object" && !Array.isArray(asked) ? Object.entries(asked) : undefined;
  if (given === undefined || given.some(([, chosen]) => chosen !== "all" && !(Array.isArray(chosen) && chosen.every((id) => typeof id === "string")))) {
    throw new Error('Expected providers: "all" or a list of model ids for each, or null.');
  }
  // A provider or model that went since the app listed it is passed over.
  const rows = given.flatMap(([provider, chosen]) => {
    const offered = models.filter((each) => each.provider === provider);
    return offered.slice(0, 1).map(({ thing }) => ({
      provider: thing as ThingId,
      models: chosen === "all" ? null : offered.filter(({ id }) => chosen.includes(id)).map(({ model }) => model),
    }));
  });
  await store.save({ person, rows }, ctx);
  return { ok: true };
}
