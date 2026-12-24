// A run started from the phone sends only to a provider, at an address, that its person allowed in the app.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, idOf, ThingsList, until } from "@earendil-works/pi-roam/v1";
import { SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { person } from "@earendil-works/pi-roam/v1/testing";
import type { RequireAllowed } from "../consent.ts";
import { OPPI, paired, setting, skip } from "./paired.ts";
import { Routes } from "./plugins/phone/server.ts";
import { eventually, roam, type Roam, type Schedule } from "./roam.ts";

let r: Roam;
const choice = async (model: string) => (await r.models(model))[0]!;
/** What new sessions in `project` start with. */
const setDefault = async (project: string, model: string) => {
  const chosen = await choice(model);
  await r.as(r.ann, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: project as never, kind: SessionDefaultsKind.name, from: "here" });
    const thing = idOf(SessionDefaultsKind, (await until(list, ({ rows }) => rows.length > 0, ctx)).rows[0]!)!;
    await (await ctx.get(SessionDefaultsKind.contract, { workspace: project as never, thing })).setFields!({ model: chosen as never }, ctx);
  });
};
const pause = (schedule: Schedule) => schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
/** What came of `schedule`: its runs, its sessions, and what a model got of it. */
const madeOf = async (key: string, schedule: Schedule) => [(await schedule.runs()).length, (await schedule.sessions()).length, r.model.of(key).length];

describe("Run now by a paired phone", { skip }, () => {
  // One server under two names of this computer, which are two hosts to whoever allows one.
  const [HOME, AWAY] = ["localhost", "0.0.0.0"];
  const NOTHING = { providers: [] };
  type Listed = { readonly id: string; readonly provider: string; readonly endpointHost?: string };
  /** Model `name` as the app's list has it. */
  const listed = async (name: string): Promise<Listed | undefined> => (await ask("GET", "/models")).json.models.find(({ id }: Listed) => id.endsWith(`/${name}`));
  const allows = async (...pairs: (readonly [model: string, host: string])[]) => ({ providers: await Promise.all(pairs.map(async ([model, host]) => ({ id: (await listed(model))!.provider, hosts: [host] }))) });
  let ask: Awaited<ReturnType<typeof paired>>["ask"];
  /** Orchard with its Apple at `host`, and Meadow with its Clover, always at home. */
  const models = async (host: string) => {
    const { orchard } = r.model.providers.providers;
    const at = (name: string) => orchard.baseUrl.replace("127.0.0.1", name);
    await setting(r, "models.json", { providers: { orchard: { ...orchard, baseUrl: at(host) }, meadow: { ...orchard, baseUrl: at(HOME), models: [{ ...orchard.models[0], id: "clover", name: "clover" }] } } });
    await eventually(`Orchard at ${host}`, async () => (await listed("apple"))?.endpointHost === host && (await listed("clover")) !== undefined);
  };
  const run = ({ thing }: Schedule, sharing: unknown, requestId = "tap") => ask("POST", `/schedules/${thing}/run`, { requestId, ...(sharing === undefined ? {} : { sharing }) });
  /** Refused as the app understands it, naming whom it has to ask about. */
  const refused = async ({ status, json }: Awaited<ReturnType<typeof run>>, model: string, host: string) => {
    const { provider } = (await listed(model))!;
    assert.deepEqual([status, json.code, json.sharingRequired?.provider, json.sharingRequired?.host], [409, "ai_sharing_required", provider, host]);
    assert.deepEqual([typeof json.sharingRequired.name, typeof json.sharingRequired.destination.kind], ["string", "string"]);
    assert.match(json.error, /Nothing was sent/);
  };
  const sent = (key: string) => eventually(`what ${key} sends`, () => r.model.of(key).length > 0 && r.model.of(key).map(({ host, model }) => `${model} at ${host}`));

  before(async () => {
    r = await roam({ plugins: [OPPI] });
    ({ ask } = await paired(r));
    await models(HOME);
  });
  after(() => r?.close());

  it("makes nothing until the schedule's own model is allowed, and then one run of the same request", async () => {
    const schedule = await r.schedule("own", { model: await choice("apple") });
    await pause(schedule);
    for (const sharing of [NOTHING, await allows(["apple", AWAY]), await allows(["clover", HOME])]) await refused(await run(schedule, sharing), "apple", HOME);
    assert.equal((await run(schedule, { providers: "all" })).status, 400);
    assert.deepEqual(await madeOf("own", schedule), [0, 0, 0]);
    const [one, other] = await Promise.all([run(schedule, await allows(["apple", HOME])), run(schedule, await allows(["apple", HOME]))]);
    assert.deepEqual([one.status, typeof one.json.run.sessionId, other.json.run.id], [200, "string", one.json.run.id]);
    await schedule.run("done");
    // Sent again as its answer was lost, though the yes was taken back meanwhile: it has started.
    assert.equal((await run(schedule, NOTHING)).json.run.id, one.json.run.id);
    assert.deepEqual(await madeOf("own", schedule), [1, 1, 1]);
  });

  it("asks again once the provider's address changed", async () => {
    const schedule = await r.schedule("moved", { model: await choice("apple") });
    await pause(schedule);
    try {
      await models(AWAY);
      await refused(await run(schedule, await allows(["apple", HOME])), "apple", AWAY);
      assert.deepEqual(await madeOf("moved", schedule), [0, 0, 0]);
      assert.equal((await run(schedule, await allows(["apple", AWAY]))).status, 200);
      assert.deepEqual(await sent("moved"), [`apple at ${AWAY}`]);
    } finally {
      await models(HOME);
    }
  });

  it("goes by the project's model of that moment, also one chosen between the question and the yes", async () => {
    const schedule = await r.schedule("default");
    await pause(schedule);
    await setDefault(schedule.workspace, "apple");
    await refused(await run(schedule, NOTHING), "apple", HOME);
    await setDefault(schedule.workspace, "clover");
    await refused(await run(schedule, await allows(["apple", HOME])), "clover", HOME);
    assert.deepEqual(await madeOf("default", schedule), [0, 0, 0]);
    assert.equal((await run(schedule, await allows(["apple", HOME], ["clover", HOME]))).status, 200);
    assert.deepEqual(await sent("default"), [`clover at ${HOME}`]);
  });

  it("asks nothing of an app that says nothing of it", async () => {
    const schedule = await r.schedule("older");
    await pause(schedule);
    assert.equal((await run(schedule, undefined)).status, 200);
    assert.equal((await sent("older")).length, 1);
  });
});

describe("a run the phone's person allowed", () => {
  before(async () => void (r = await roam({ plugins: ["phone"] })));
  after(() => r?.close());
  const run = ({ thing }: Schedule, requireAllowed: RequireAllowed | undefined, requestId = "tap"): Promise<any> =>
    r.as(r.ann, (ctx) => r.server.host.usableRegistry(Routes)!.value.routes["POST /schedules/:id/run"]({ params: { id: thing }, query: new URLSearchParams(), json: async () => ({ requestId, sharing: {} }), requireAllowed }, ctx));

  it("uses the model that was checked, though the schedule and its project have another by its start", async () => {
    for (const own of [true, false]) {
      const key = own ? "keeps" : "keeps-default";
      const schedule = await r.schedule(key, own ? { model: await choice("apple") } : {});
      await pause(schedule);
      if (!own) await setDefault(schedule.workspace, "apple");
      await run(schedule, async (_sharing, { place, model }) => {
        assert.deepEqual([place, model], [schedule.workspace, await choice("apple")]);
        if (own) await schedule.held((held, ctx) => held.change({ version: 0, draft: { trigger: { type: "every", intervalMs: 60_000, timeZone: "UTC" }, prompt: `[${key}] Go.`, model: null } }, ctx));
        await setDefault(schedule.workspace, "unpriced");
      });
      await schedule.run("done");
      assert.deepEqual(r.model.of(key).map(({ model }) => model), ["apple"]);
      // The next one is decided anew.
      await run(schedule, async () => {}, "next");
      await eventually("the next", () => r.model.of(key).length === 2);
      assert.equal(r.model.of(key)[1]!.model, "unpriced");
    }
  });

  it("isn't started where nobody can check it, or whoever decided it is gone, and says why", async () => {
    const ben = await person(r.server, { name: "Ben", in: [] }, context);
    const project = await r.project();
    await r.place(project, (place, ctx) => place.setRole({ party: { kind: "person", person: ben.person }, role: "editor" }, ctx));
    const schedule = await r.schedule("orphan", {}, { by: ben, project });
    await pause(schedule);
    await assert.rejects(run(schedule, undefined), /^Error: Update the Oppi plugin/);
    await schedule.held((held, ctx) => held.setStatus({ status: "archived" }, ctx), ben);
    await r.removePerson(ben);
    await assert.rejects(run(schedule, async () => assert.fail("it was checked")), /may no longer start sessions here/);
    assert.deepEqual(await madeOf("orphan", schedule), [0, 0, 0]);
  });
});
