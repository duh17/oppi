import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, until as untilWatch } from "@earendil-works/pi-roam/v1";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { owner, type PagePerson, person, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { defaultsRoutes } from "../phone/defaults.ts";
import { placesNow } from "../phone/places.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

// A compatible endpoint named `omlx` and a short list of models a person keeps, per person, in Roam's own store.

let pi: Roam;
let ann: PagePerson;
let ben: PagePerson;
let global: string;
type Listed = { id: string; name: string; provider: string; providerName?: string; shown?: boolean; formerIds?: string[] };

before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);
  [global = ""] = (await pi.as(ann, placesNow)).keys();
  ben = await person(pi.server, { name: "Ben", in: [global as never], role: "editor" }, context);
  await testModelProvider(pi.server, { workspace: global as never, by: ann as never }, context);
  await models({ omlx: entry([MUSE, QWEN]) });
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const until = async <T>(what: string, is: () => Promise<T | undefined | false>): Promise<T> => {
  for (const end = Date.now() + 30_000; Date.now() < end; await new Promise((resolve) => setTimeout(resolve, 25))) {
    const found = await is();
    if (found !== undefined && found !== false) return found;
  }
  throw new Error(`Never came: ${what}`);
};
const entry = (models: object[]) => ({ baseUrl: "http://127.0.0.1:9/v1", api: "openai-completions", apiKey: "made-up", models });
const models = async (providers: object) => {
  writeFileSync(join(pi.server.dataDir, "models.json"), JSON.stringify({ providers }), { mode: 0o600 });
  await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
};
const ask = (name: string, { query = {}, body, place, by = ann }: { query?: Record<string, string>; body?: unknown; place?: string; by?: PagePerson } = {}): Promise<any> =>
  pi.as(by, (ctx) => {
    const asServer = (own: typeof ctx) => (work: (root: typeof ctx) => Promise<unknown>) => pi.server.host.root((root) => work(root as typeof ctx), own);
    const request = { query: new URLSearchParams(query), params: { workspace: place ?? global }, json: async () => body };
    return { ...defaultsRoutes(asServer as never) }[name]!(request as never, ctx as never);
  });
const listed = async (place?: string, by?: PagePerson): Promise<Listed[]> => (await ask("GET /models", { ...(place ? { query: { place } } : {}), ...(by ? { by } : {}) })).models;
const model = (id: string, list: Listed[]) => list.find((each) => each.id === id);
type Asked = Record<string, "all" | string[]> | null;
const save = (providers: Asked) => ask("PUT /models/shown", { body: { providers } });
/** The ids of the models a person's list leaves out. */
const hidden = async (by?: PagePerson) => (await listed(undefined, by)).filter(({ shown }) => shown === false).map(({ id }) => id).sort();
/** What `models.json` holds next, awaited by one of its models. */
const now = async (providers: object, id: string) => {
  await models(providers);
  await until(id, async () => model(id, await listed()));
};
const MUSE = { id: "muse-1", name: "Muse 1" };
const QWEN = { id: "qwen3-32b", name: "Qwen3 32B" };

it("names a compatible endpoint by its own name, and tells the app what it was called before", async () => {
  const muse = await until("omlx models", async () => model("omlx/muse-1", await listed()));
  assert.deepEqual([muse.provider, muse.providerName, muse.formerIds], ["omlx", "omlx", ["compatible-endpoint/muse-1"]]);
  assert.equal(model("faux/faux-1", await listed())?.formerIds, undefined);
  // An old id in a draft or default still finds the model: the default saved under it names the new id.
  await ask("PUT /workspaces/:workspace/session-defaults", { body: { model: "compatible-endpoint/muse-1", thinking: "medium" } });
  assert.equal((await ask("GET /models", { query: { place: global } })).defaults.model, "omlx/muse-1");
});

it("keeps a short list per person, over a restart, until null clears it", async () => {
  assert.deepEqual(await hidden(), []);
  await save({ omlx: ["omlx/muse-1"], faux: [] });
  const left = ["faux/faux-1", "faux/faux-thinking", "omlx/qwen3-32b"];
  assert.deepEqual(await hidden(), left);
  // Another person on the same computer keeps their own list, so sees every model.
  assert.deepEqual(await hidden(ben), []);
  await pi.restart();
  assert.deepEqual(await hidden(), left);
  await save(null);
  assert.deepEqual(await hidden(), []);
});

it("changes nothing for a provider the app didn't list", async () => {
  await save({ omlx: ["omlx/muse-1"] });
  assert.deepEqual(await hidden(), ["omlx/qwen3-32b"]);
  await save({ faux: ["faux/faux-1"] });
  assert.deepEqual(await hidden(), ["faux/faux-thinking", "omlx/qwen3-32b"]);
  await save(null);
});

it("shows a new model of a provider kept whole, and leaves out one of a provider kept in part", async () => {
  await now({ omlx: entry([MUSE, QWEN]), meadow: entry([{ id: "clover", name: "Clover" }]) }, "meadow/clover");
  await save({ omlx: ["omlx/muse-1"], meadow: [] });
  await save({ omlx: ["omlx/muse-1"], meadow: "all" });
  await now({ omlx: entry([MUSE, QWEN, { id: "glm-5", name: "GLM 5" }]), meadow: entry([{ id: "clover", name: "Clover" }, { id: "daisy", name: "Daisy" }]) }, "meadow/daisy");
  assert.deepEqual(await hidden(), ["omlx/glm-5", "omlx/qwen3-32b"]);
  await save(null);
});

it("passes over a model or provider that went since the app listed it", async () => {
  await save({ omlx: ["omlx/gone", "omlx/muse-1"], barn: ["barn/hay"] });
  assert.equal((await hidden()).includes("omlx/qwen3-32b"), true);
  assert.equal((await hidden()).includes("omlx/muse-1"), false);
});

it("refuses anything but providers or null, and keeps the list", async () => {
  const before = await hidden();
  assert.notDeepEqual(before, []);
  for (const body of [{}, null, [], { providers: ["omlx/muse-1"] }, { providers: "all" }, { providers: { omlx: "none" } }, { providers: { omlx: [1] } }, { providers: { omlx: null } }]) {
    await assert.rejects(ask("PUT /models/shown", { body }), /Expected providers/, JSON.stringify(body));
  }
  assert.deepEqual(await hidden(), before);
});
