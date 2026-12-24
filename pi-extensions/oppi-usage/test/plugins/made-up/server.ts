import { constant, defineFacet, invalid } from "@earendil-works/pi-roam/v1";
import { type ConfigRevision, DEFAULT_PROMPT_CACHE, type ModelInfo } from "@earendil-works/pi-roam/v1/providers";
import { thingServer } from "@earendil-works/pi-roam/v1/server";
import { ModelDefinitions, ModelRows, modelRows } from "@earendil-works/pi-roam/v1/server/providers";
import { BareProvider, MadeUpProvider } from "./contract.ts";
import { madeUp } from "./plugin.ts";
import { world } from "../world.ts";

const Rows = madeUp.local("rows", { version: 1, params: {}, members: { rows: ModelRows } });
const NONE: ModelInfo[] = [];

export default defineFacet((host, self) => {
  host.serve(Rows, (_params, own) => ({ rows: modelRows(own, constant(NONE)) }));
  const making = async ({ thing, input }: { thing: string; input: { is: string } }) => void (world.names[thing] = input.is);
  /** What the provider with id `thing` is now, and what both kinds have. */
  const provider = (thing: string, own: any) => {
    const name = world.names[thing]!;
    const now = () => ({ ...world.providers[name]! });
    const is = own.writable(now());
    own.open(
      async () => {
        const changed = () => is.set(now());
        world.changed.add(changed);
        return changed;
      },
      (changed: () => void) => void world.changed.delete(changed),
    );
    const members = {
      info: own.derive([is], ([{ providerType, method = "api_key", status = "signedIn" }]: any) => ({ providerType, providerName: name, method, status, catalog: { kind: "listed" as const } })),
      models: own.list("models", own.get(Rows, {}).rows).value,
      modelsRefreshedAt: constant({ kind: "none" as const }),
      promptCache: constant(DEFAULT_PROMPT_CACHE),
      authorize: async () => {
        world.authorized[name] = (world.authorized[name] ?? 0) + 1;
        return ((await now().authorize?.()) ?? { auth: { apiKey: `key-of-${name}` } }) as any;
      },
      signInAgain: async () => { throw invalid("args", "made up"); },
      refreshModels: async () => { throw invalid("args", "made up"); },
      setPromptCache: async () => { throw invalid("args", "made up"); },
    };
    return { is, members };
  };
  thingServer(host, MadeUpProvider, {
    making,
    implement: ({ thing, self: own }) => {
      const { is, members } = provider(thing, own);
      return { ...members, config: () => own.derive([is], ([{ address, models = [] }]: any) => ({ connection: { ...(address === undefined ? {} : { baseUrl: address }) } as Record<string, string>, headers: [], models, modelOverrides: {}, problems: [], revision: "" as ConfigRevision })) };
    },
  });
  thingServer(host, BareProvider, { making, implement: ({ thing, self: own }) => provider(thing, own).members });
  self.contribute(ModelDefinitions, [MadeUpProvider, BareProvider].map(({ name }) => ({ kind: name, definition: async () => undefined })));
});
