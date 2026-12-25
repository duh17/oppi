// Run Now and Run again on a paired phone, for a schedule that runs as a saved agent: the provider that has to be allowed
// is the agent's, and the run keeps to the very model that was checked, or doesn't start.

import assert from "node:assert/strict";
import { after, afterEach, before, describe, it } from "node:test";
import { manualRun } from "../store.ts";
import { OPPI, paired, skip as unpaired } from "./paired.ts";
import { eventually, type Schedule } from "./roam.ts";
import { roamWithAgents, skip, type WithAgents } from "./with-agents.ts";

describe("a paired phone", { skip: skip || unpaired }, () => {
  const NOTHING = { providers: [] };
  let w: WithAgents;
  let r: WithAgents["r"];
  let phone: Awaited<ReturnType<typeof paired>>;
  type Listed = { readonly id: string; readonly provider: string; readonly endpointHost?: string };
  const listed = (model: string): Promise<Listed> => eventually(`${model} on the phone`, async () => (await phone.ask("GET", "/models")).json.models.find(({ id }: Listed) => id.endsWith(`/${model}`)));
  const allows = async (model: string) => {
    const { provider, endpointHost } = await listed(model);
    return { providers: [{ id: provider, hosts: [endpointHost] }] };
  };
  const run = ({ thing }: Schedule, sharing: unknown, requestId = "tap") => phone.ask("POST", `/schedules/${thing}/run`, { requestId, sharing });
  const asPicker = async (key: string) => {
    const project = await r.project();
    const schedule = await r.schedule(key, { agent: await w.chosen("picker", project) }, { project });
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    return schedule;
  };
  const madeOf = async (key: string, schedule: Schedule) => [(await schedule.runs()).length, (await schedule.sessions()).length, r.model.of(key).length];
  before(async () => {
    w = await roamWithAgents({ plugins: [OPPI] });
    r = w.r;
    phone = await paired(r);
  });
  after(() => r?.close());
  afterEach(() => w.write());

  it("starts nothing by Run Now until the agent's provider is allowed, and then one run on its model", async () => {
    const schedule = await asPicker("picks");
    for (const sharing of [NOTHING, await allows("clover")]) {
      const { status, json } = await run(schedule, sharing);
      assert.deepEqual([status, json.code, json.sharingRequired.provider, json.sharingRequired.host], [409, "ai_sharing_required", (await listed("apple")).provider, (await listed("apple")).endpointHost]);
    }
    assert.deepEqual(await madeOf("picks", schedule), [0, 0, 0]);
    assert.equal((await run(schedule, await allows("apple"))).status, 200);
    await schedule.run("done");
    assert.deepEqual([await madeOf("picks", schedule), r.model.of("picks")[0]!.model], [[1, 1, 1], "apple"]);
    // The app names the model by what it lists.
    assert.equal((await phone.ask("GET", "/agents/picker")).json.agent.definition.sessionDefaults.model, (await listed("apple")).id);
  });

  it("starts none on another provider than was decided, though that one is allowed", async () => {
    const schedule = await asPicker("moves");
    w.write({ picker: { file: { sessionDefaults: { model: "meadow/clover", thinkingLevel: "low" } } } });
    const { status, json } = await run(schedule, await allows("clover"));
    assert.deepEqual([status >= 400, json.error, json.sharingRequired], [true, "Picker now runs on meadow, not orchard as when you chose it. Open the schedule and save it again to allow that.", undefined]);
    assert.deepEqual(await madeOf("moves", schedule), [0, 0, 0]);
  });

  it("asks before Run again in the Inbox too, and keeps to the model that was checked", async () => {
    r.model.plan("again", { fail: "Overloaded" });
    const schedule = await asPicker("again");
    await schedule.held((held, ctx) => held.runNow({ request: "first" }, ctx));
    await schedule.run("failed");
    r.model.plan("again", { say: "Mended." });
    await r.at(r.now() + 1_000);
    const inbox = await phone.inbox();
    const card = await inbox.card("The schedule “again” failed.");
    const { code, sharingRequired } = await inbox.tap(card, "Run again", await allows("clover"));
    assert.deepEqual([code, sharingRequired.host], ["ai_sharing_required", (await listed("apple")).endpointHost]);
    assert.equal((await schedule.runs()).length, 1);
    assert.equal((await inbox.tap(card, "Run again", await allows("apple"))).ok, true);
    await eventually("its next run", async () => (await r.look(), (await schedule.runs())[0]!.state === "done"));
    inbox.close();

    // Another model of the same provider since it was checked: not that one either.
    const { provider } = (await schedule.definition()).agent!;
    await r.store((store, ctx) => store.keepTo({ run: manualRun(schedule.thing, "checked"), model: { provider: provider.id, model: "apple", thinking: "high" } }, ctx));
    w.write({ picker: { file: { sessionDefaults: { model: "orchard/pear", thinkingLevel: "low" } } } });
    await r.at(r.now() + 1_000);
    await schedule.held((held, ctx) => held.runNow({ request: "checked" }, ctx));
    assert.equal((await schedule.run("failed", "done")).said, "Picker now runs on orchard/pear, which isn't the model it was to run on. Nothing was started.");

    // Its person chose it on another provider since, one that nobody allowed on the phone.
    await r.store((store, ctx) => store.keepTo({ run: manualRun(schedule.thing, "before"), model: { provider: provider.id, model: "clover", thinking: "high" } }, ctx));
    w.write({ picker: { file: { sessionDefaults: { model: "meadow/clover", thinkingLevel: "low" } } } });
    const { version, trigger, prompt } = await schedule.definition();
    const agent = await w.chosen("picker", schedule.workspace);
    await schedule.held((held, ctx) => held.change({ version, draft: { trigger, prompt, agent } }, ctx));
    await r.at(r.now() + 1_000);
    await schedule.held((held, ctx) => held.runNow({ request: "before" }, ctx));
    assert.equal((await schedule.run("failed", "done")).said, "Picker has another provider by now than the one that was allowed for this run. Run it again.");
    assert.equal(r.model.of("again").some(({ model }) => model === "clover"), false);
  });
});
