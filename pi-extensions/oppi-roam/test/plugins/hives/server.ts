import { constant, defineFacet, invalid } from "@earendil-works/pi-roam/v1";
import { DEFAULT_PROMPT_CACHE, type ModelId, type ProviderTypeId } from "@earendil-works/pi-roam/v1/providers";
import { thingServer } from "@earendil-works/pi-roam/v1/server";
import { ModelDefinitions, ModelRows, modelRows } from "@earendil-works/pi-roam/v1/server/providers";
import { Hive, own } from "./kind.ts";
import { hives } from "./world.ts";

const Rows = own.local("rows", { version: 1, params: {}, members: { rows: ModelRows } });
const cost = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };
const MODEL = { id: "honey", name: "honey", api: "openai-completions", provider: "acme-hive", baseUrl: "https://hive.example/v1", reasoning: false, input: ["text"], cost, contextWindow: 128_000, maxTokens: 4_096 };
/** `thinkingLevels`: since Pi Roam 1.12; one before that takes a row with it too. */
const ROW = { model: MODEL.id as ModelId, name: MODEL.name, reasoning: false, thinkingLevels: ["off" as const], contextWindow: MODEL.contextWindow, cost };

export default defineFacet((host, self) => {
  host.serve(Rows, (_params, object) => ({ rows: modelRows(object, constant([ROW])) }));
  const none = async () => {
    throw invalid("args", "made up");
  };
  thingServer(host, Hive, {
    implement: ({ self: object }) => ({
      info: constant({ providerType: "acme-hive" as ProviderTypeId, providerName: "Hive", method: "api_key" as const, status: "signedIn" as const, catalog: { kind: "listed" as const } }),
      models: object.list("models", object.get(Rows, {}).rows).value,
      modelsRefreshedAt: constant({ kind: "none" as const }),
      promptCache: constant(DEFAULT_PROMPT_CACHE),
      authorize: () => {
        hives.asked += 1;
        return hives.authorize();
      },
      signInAgain: none,
      refreshModels: none,
      setPromptCache: none,
    }),
  });
  self.contribute(ModelDefinitions, [{ kind: Hive.name, definition: async () => MODEL }]);
});
