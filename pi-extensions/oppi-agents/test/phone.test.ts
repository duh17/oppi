// The phone's part, as the Oppi plugin asks it: its registries stand in for that plugin, whose own tests cover the rest.

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, type PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { webp } from "./orchard.ts";
import { eventually, roam, rolesIn, type Roam } from "./roam.ts";

type Json = Record<string, any>;
let r: Roam;
let ben: PagePerson;
let [desk, orchard] = ["", ""];
const picture = webp(64, 3);
const asset = `ia_${createHash("sha256").update(picture).digest("base64url")}`;

/** What the plugin gave the Oppi plugin. */
const given = (name: string) => r.phone(name) as any;
const ask = (route: string, { params = {}, body, may = async () => {}, by = r.ann }: { params?: Record<string, string>; body?: object; may?: (...args: any[]) => Promise<void>; by?: PagePerson } = {}): Promise<Json> =>
  r.as(by, (ctx: Ctx<PiRoamPrincipal>) => given("routes").routes[route.split("?")[0]!]({ params, query: new URLSearchParams(route.split("?")[1]), json: async () => body, bytes: async () => body, requireAllowed: may }, ctx));
/** The model of `id` as the app's own list names it: by its provider's kind, which for one from `models.json` isn't its name. */
const shownAs = (id: string) => new RegExp(`^compatible-endpoint(-\\d+)?/${id}$`);
let count = 0;
const start = (agent: string, more: Json = {}, options: Json = {}) =>
  ask("POST /agents/:id/sessions", { params: { id: agent }, body: { target: { workspaceId: orchard, worktreeId: "main" }, idempotencyKey: `phone-${(count += 1)}`, sharing: { allowed: [] }, ...more }, ...options });
const lists = <T>(work: (agents: any, ctx: Ctx) => Promise<T>, by: PagePerson = r.ann) => r.as(by, (ctx) => work(given("agents"), ctx as Ctx));

before(async () => {
  r = await roam({ oppi: true });
  [desk, orchard] = [await r.project("Desk"), await r.project("Orchard")];
  await r.write({ grower: { picture }, taster: { projects: [desk] } });
  await eventually("the routes", () => given("routes").feature === "agents");
  await eventually("the picture", async () => (await ask("GET /agents")).agents.some(({ icon }: Json) => icon?.assetId === asset));
  ben = await person(r.server, { name: "Ben", in: [orchard as never], role: "editor" } as never, context);
});
after(() => r?.close());

it("lists the agents as the app reads them, each with where it may start, and only those the person may see", async () => {
  const { agents } = await ask("GET /agents");
  assert.deepEqual(agents.map(({ id }: Json) => id), ["foreman", "grower", "picker", "taster"]);
  const { launchConstraints, sessionDefaults, version, updatedAt, ...grower } = agents[1];
  assert.deepEqual([typeof version, updatedAt], ["number", 1]);
  assert.match(sessionDefaults.model, shownAs("pear"));
  assert.equal(sessionDefaults.thinkingLevel, "low");
  assert.deepEqual(grower, { id: "grower", name: "Grower", icon: { kind: "image", assetId: asset }, status: "active", description: "Grower of the orchard.", mayEdit: true, mayPutAway: true, createdAt: 0 });
  assert.deepEqual(new Set(launchConstraints.allowedWorkspaceIds), new Set([desk, orchard]));
  assert.deepEqual(agents[3].launchConstraints.allowedWorkspaceIds, [desk]);
  const his = (await ask("GET /agents", { by: ben })).agents;
  assert.deepEqual(his.map(({ id }: Json) => id), ["foreman", "grower", "picker"]);
  assert.deepEqual(his[1].launchConstraints.allowedWorkspaceIds, [orchard]);
});

it("says on an agent's page what Pi Roam's own page says, and nothing of one the person may not see", async () => {
  const { agent } = await ask("GET /agents/:id", { params: { id: "grower" } });
  assert.deepEqual(agent.facts.map(({ title }: Json) => title), ["Works in", "Can do", "Can start", "Model", "Chat style", "Changed by"]);
  assert.deepEqual(agent.facts[2].agents, [{ id: "picker", name: "Picker" }, { id: "taster", name: "Taster" }]);
  assert.equal(agent.facts[3].text, "Pear · Low thinking");
  assert.match(agent.definition.instructions.text, /ROLE-GROWER/);
  const { facts } = (await ask("GET /agents/:id", { params: { id: "picker" } })).agent;
  assert.match(facts[1].note, /rules, not walls/);
  const his = (await ask("GET /agents/:id", { params: { id: "grower" }, by: ben })).agent;
  assert.deepEqual([his.definition.instructions, his.facts[2].agents], [undefined, [{ id: "picker", name: "Picker" }]]);
  for (const id of ["taster", "hermit", "nobody"]) assert.equal(await ask("GET /agents/:id", { params: { id }, by: ben }), undefined);
});

it("makes, changes and puts away one by the same rules as the page, and tells of a newer version", async () => {
  const page = (id: string) => ask("GET /agents/:id", { params: { id } });
  const model = (await page("grower")).agent.definition.sessionDefaults.model;
  const make = () => ask("POST /agents", { body: { name: "Pruner", instructions: { mode: "append", text: "Cut." }, sessionDefaults: { model }, idempotencyKey: "one" } });
  const { agent } = await make();
  assert.deepEqual([(await make()).agent.id, agent.name, agent.mayEdit, agent.definition.capabilities, agent.definition.startedAs, agent.definition.launchConstraints], [agent.id, "Pruner", true, {}, "session", undefined]);
  const patch = (body: object, version?: number, by = r.ann) => ask(`PATCH /agents/:id${version === undefined ? "" : `?expectedVersion=${version}`}`, { params: { id: agent.id }, body, by });
  const changed = (await patch({ description: null, capabilities: { tools: ["read"] }, launchConstraints: { allowedWorkspaceIds: [orchard] }, chatStyle: "chat", startedAs: "subagent", sessionDefaults: { thinkingLevel: "high" } }, agent.version)).agent;
  const { capabilities, launchConstraints, chatStyle, startedAs, sessionDefaults, instructions } = changed.definition;
  assert.deepEqual([capabilities, launchConstraints, chatStyle, startedAs, sessionDefaults, instructions.text], [{ tools: ["read"] }, { allowedWorkspaceIds: [orchard] }, "chat", "subagent", { model, thinkingLevel: "high" }, "Cut."]);
  await assert.rejects(patch({ name: "Cutter" }, agent.version), (error: any) => error.code === "AGENT_VERSION_CONFLICT" && error.message.includes(`${r.ann.name} changed this agent`));
  assert.equal((await patch({ name: "Cutter", chatStyle: null })).agent.definition.chatStyle, undefined);
  for (const [body, words] of [[{ name: 1 }, /Update both/], [{ sessionDefaults: { model: "meadow/thistle" } }, /isn't offered here/], [{ capabilities: { tools: ["pi__control__tools"] } }, /switch tools/], [{ instructions: null }, /needs instructions/]] as const) await assert.rejects(patch(body), words);
  await assert.rejects(patch({ name: "His" }, undefined, ben), /may not change it/);
  assert.equal((await ask("GET /agents", { by: ben })).mayMake, undefined);
  assert.deepEqual((await ask("PUT /agents/:id/icon", { params: { id: agent.id }, body: picture })).icon, { kind: "image", assetId: asset });
  assert.deepEqual((await ask("DELETE /agents/:id/icon", { params: { id: agent.id } })).icon, { kind: "default" });
  assert.equal((await ask("DELETE /agents/:id", { params: { id: agent.id } })).agent.status, "archived");
  assert.equal(await page(agent.id), undefined);
  await assert.rejects(ask("GET /agents/options", { by: ben }), /Only an Admin/);
  assert.ok((await ask("GET /agents/options")).tools.some(({ id }: Json) => id === "pi__docs__tools"));
});

it("says why one can't start, and starts none", async () => {
  await r.write({ grower: { picture }, picker: { projects: ["01a2a000-0000-7000-8000-000000000000"] } });
  const { agents } = await ask("GET /agents");
  const NONE = "Can't start. None of the projects it works in is here. Choose others for it.";
  assert.deepEqual(agents.map(({ cant }: Json) => cant), [undefined, undefined, NONE, undefined]);
  const { agent } = await ask("GET /agents/:id", { params: { id: "picker" } });
  assert.deepEqual([agent.cant, agent.facts[0]], [NONE, { title: "Works in", text: "None of your projects" }]);
  await assert.rejects(start("picker"), { message: NONE });
  await r.write({ picker: { projects: [desk] } });
  await assert.rejects(start("picker"), { message: "Picker can't start in that project. Nothing was started." });
  await assert.rejects(start("hermit"), /isn't offered any more/);
  await r.write({ grower: { picture } });
});

it("starts one with its own model, or the one its person chose, after the app's question for that very model", async () => {
  const asked: Json[] = [];
  const may = async (sharing: unknown, to: Json) => void asked.push({ sharing, ...to });
  const { receipt, session } = await start("grower", { about: "Prune the\npears" }, { may });
  assert.deepEqual([receipt.accepted, session.id, session.name, session.agentId, session.agentIcon.assetId], [true, receipt.sessionId, "Grower: Prune the", "grower", asset]);
  assert.match(session.model, shownAs("pear"));
  assert.deepEqual([asked[0]!.sharing, asked[0]!.place, asked[0]!.model.model], [{ allowed: [] }, orchard, "pear"]);
  await r.say(session.id, "phone-own");
  const own = await r.first("phone-own");
  assert.deepEqual([own.model, own.thinking, rolesIn(own)], ["pear", "low", ["ROLE-GROWER"]]);

  const clover = (await ask("GET /agents")).agents.find(({ id }: Json) => id === "taster").sessionDefaults.model;
  assert.match(clover, shownAs("clover"));
  const other = (await start("grower", { overrides: { model: clover, thinkingLevel: "high" } }, { may })).session;
  assert.deepEqual([other.model, other.thinkingLevel, asked[1]!.model.model], [clover, "high", "clover"]);
  await r.say(other.id, "phone-other");
  const chosen = await r.first("phone-other");
  assert.deepEqual([chosen.model, chosen.thinking], ["clover", "high"]);
  assert.match(chosen.system, /You run on meadow\/clover, thinking high\./);
  await assert.rejects(start("grower", { overrides: { model: "meadow/thistle" } }), /meadow\/thistle isn't offered there/);
});

it("makes nothing when the app's question is still open, and goes on under the same key once it is answered", async () => {
  const before = (await r.sessions(orchard)).length;
  const refused = Object.assign(new Error("ask first"), { code: "sharing_required" });
  const body = { idempotencyKey: "asked-twice" };
  await assert.rejects(start("grower", body, { may: async () => Promise.reject(refused) }), (error) => error === refused);
  assert.equal((await r.sessions(orchard)).length, before);
  const [one, two] = await Promise.all([start("grower", body), start("grower", body)]);
  assert.equal(one.session.id, two.session.id);
  // It is made: nobody is asked again.
  assert.equal((await start("grower", body, { may: async () => Promise.reject(refused) })).session.id, one.session.id);
  assert.equal((await r.sessions(orchard)).length, before + 1);
  await assert.rejects(ask("POST /agents/:id/sessions", { params: { id: "grower" }, body: { target: { workspaceId: orchard }, idempotencyKey: "x", prompt: { text: "Hi" } } }), /first message in its chat/);
});

it("tells the lists which agent works in a session, and gives its picture, only to who may see it", async () => {
  const [mine, plain] = [(await start("grower")).session.id, "01a2a000-0000-7000-8000-000000000000"];
  await r.write({ grower: { picture }, foreman: { projects: [desk] } });
  const hidden = (await start("foreman", { target: { workspaceId: desk } })).session.id;
  await eventually("the change", async () => !(await ask("GET /agents", { by: ben })).agents.some(({ id }: Json) => id === "foreman"));
  const icon = { kind: "image", assetId: asset };
  assert.deepEqual(await lists((agents, ctx) => agents.sessions([mine, plain, hidden], ctx)), { [mine]: { agent: "grower", icon }, [hidden]: { agent: "foreman" } });
  await eventually("without what he may not see", async () => JSON.stringify(await lists((agents, ctx) => agents.sessions([mine, hidden], ctx), ben)) === JSON.stringify({ [mine]: { agent: "grower", icon } }));
  assert.deepEqual(Buffer.from((await lists((agents, ctx) => agents.picture(asset, ctx), ben)) as Uint8Array), picture);
  const eve = await person(r.server, { name: "Eve", in: [orchard as never], role: "viewer" } as never, context);
  assert.equal(await lists((agents, ctx) => agents.picture(asset, ctx), eve), undefined);
  assert.equal(await lists((agents, ctx) => agents.picture(`ia_${"a".repeat(43)}`, ctx)), undefined);
  await r.write();
});

it("gives an Oppi plugin from before it took agents nothing", async () => {
  const older = await roam({ oppi: "older" });
  try {
    await new Promise((resolve) => setTimeout(resolve, 6_000));
    assert.deepEqual(older.phone("routes"), { routes: {} });
  } finally {
    await older.close();
  }
});

it("reports nothing in the background", () => assert.deepEqual(r.errors(), []));
