// The phone's part, as the Oppi plugin asks it: its registries stand in for that plugin, whose own tests cover the rest.

import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { join } from "node:path";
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
  r.as(by, (ctx: Ctx<PiRoamPrincipal>) => given("routes").routes[route]({ params, json: async () => body, requireAllowed: may }, ctx));
/** The model of `id` as the app's own list names it: by its provider's kind, which for one from `models.json` isn't its name. */
const shownAs = (id: string) => new RegExp(`^compatible-endpoint(-\\d+)?/${id}$`);
let count = 0;
const start = (agent: string, more: Json = {}, options: Json = {}) =>
  ask("POST /agents/:id/sessions", { params: { id: agent }, body: { target: { workspaceId: orchard, worktreeId: "main" }, idempotencyKey: `phone-${(count += 1)}`, sharing: { allowed: [] }, ...more }, ...options });
const lists = <T>(work: (agents: any, ctx: Ctx) => Promise<T>, by: PagePerson = r.ann) => r.as(by, (ctx) => work(given("agents"), ctx as Ctx));

before(async () => {
  r = await roam({ oppi: true });
  [desk, orchard] = [await r.project("Desk"), await r.project("Orchard")];
  mkdirSync(join(r.folder, "pictures"), { recursive: true });
  writeFileSync(join(r.folder, "pictures/grower.webp"), picture);
  r.write({ grower: { entry: { picture: "grower.webp" } }, taster: { entry: { worksIn: [join(r.dir, "Desk")] } } });
  await eventually("the routes", () => given("routes").feature === "agents");
  await eventually("the picture", async () => (await ask("GET /agents")).agents.some(({ icon }: Json) => icon?.assetId === asset));
  ben = await person(r.server, { name: "Ben", in: [orchard as never], role: "editor" } as never, context);
});
after(() => r?.close());

it("lists the agents as the app reads them, each with where it may start, and only those the person may see", async () => {
  const { agents } = await ask("GET /agents");
  assert.deepEqual(agents.map(({ id }: Json) => id), ["foreman", "grower", "picker", "taster"]);
  const { launchConstraints, sessionDefaults, ...grower } = agents[1];
  assert.match(sessionDefaults.model, shownAs("pear"));
  assert.equal(sessionDefaults.thinkingLevel, "low");
  assert.deepEqual(grower, { id: "grower", name: "Grower", icon: { kind: "image", assetId: asset }, status: "active", description: "Grower of the orchard.", version: 1, createdAt: 0, updatedAt: 0 });
  assert.deepEqual(new Set(launchConstraints.allowedWorkspaceIds), new Set([desk, orchard]));
  assert.deepEqual(agents[3].launchConstraints.allowedWorkspaceIds, [desk]);
  const his = (await ask("GET /agents", { by: ben })).agents;
  assert.deepEqual(his.map(({ id }: Json) => id), ["foreman", "grower", "picker"]);
  assert.deepEqual(his[1].launchConstraints.allowedWorkspaceIds, [orchard]);
});

it("says on an agent's page what Pi Roam's own page says, and nothing of one the person may not see", async () => {
  const { agent } = await ask("GET /agents/:id", { params: { id: "grower" } });
  assert.deepEqual(agent.facts.map(({ title }: Json) => title), ["Works in", "Can do", "Can start", "Model"]);
  assert.deepEqual(agent.facts[2].agents, [{ id: "picker", name: "Picker" }, { id: "taster", name: "Taster" }]);
  assert.equal(agent.facts[3].text, "Pear · Low thinking");
  assert.match(agent.definition.instructions.text, /ROLE-GROWER/);
  assert.match(agent.file.path, /agents\/grower\.json$/);
  const { facts } = (await ask("GET /agents/:id", { params: { id: "picker" } })).agent;
  assert.match(facts[1].note, /rules, not walls/);
  const his = (await ask("GET /agents/:id", { params: { id: "grower" }, by: ben })).agent;
  assert.deepEqual([his.definition.instructions, his.file, his.facts[2].agents], [undefined, undefined, [{ id: "picker", name: "Picker" }]]);
  for (const id of ["taster", "hermit", "nobody"]) assert.equal(await ask("GET /agents/:id", { params: { id }, by: ben }), undefined);
});

it("says why one can't start, and starts none", async () => {
  r.write({ grower: { entry: { picture: "grower.webp" } }, picker: { entry: { worksIn: ["~/beds"] } }, taster: { role: " " } });
  const { agents } = await ask("GET /agents");
  const NONE = "Can't start. It works only in ~/beds. None of your projects has this folder: make a project with it.";
  assert.deepEqual(agents.map(({ cant }: Json) => cant), [undefined, undefined, NONE, "Can't start. Its role text is empty or longer than 100,000 characters."]);
  await assert.rejects(start("taster"), { message: "Can't start. Its role text is empty or longer than 100,000 characters." });
  const { agent } = await ask("GET /agents/:id", { params: { id: "picker" } });
  assert.deepEqual([agent.cant, agent.facts[0]], [NONE, { title: "Works in", text: "~/beds (none of your projects)" }]);
  await assert.rejects(start("picker"), { message: NONE });
  r.write({ picker: { entry: { worksIn: [join(r.dir, "Desk")] } } });
  await assert.rejects(start("picker"), { message: "Picker can't start in that project. Nothing was started." });
  await assert.rejects(start("hermit"), /isn't offered any more/);
  r.write({ grower: { entry: { picture: "grower.webp" } } });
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
  r.write({ grower: { entry: { picture: "grower.webp" } }, foreman: { entry: { worksIn: [join(r.dir, "Desk")] } } });
  const hidden = (await start("foreman", { target: { workspaceId: desk } })).session.id;
  await eventually("the change", async () => !(await ask("GET /agents", { by: ben })).agents.some(({ id }: Json) => id === "foreman"));
  const icon = { kind: "image", assetId: asset };
  assert.deepEqual(await lists((agents, ctx) => agents.sessions([mine, plain, hidden], ctx)), { [mine]: { agent: "grower", icon }, [hidden]: { agent: "foreman" } });
  await eventually("without what he may not see", async () => JSON.stringify(await lists((agents, ctx) => agents.sessions([mine, hidden], ctx), ben)) === JSON.stringify({ [mine]: { agent: "grower", icon } }));
  assert.deepEqual(Buffer.from((await lists((agents, ctx) => agents.picture(asset, ctx), ben)) as Uint8Array), picture);
  const eve = await person(r.server, { name: "Eve", in: [orchard as never], role: "viewer" } as never, context);
  assert.equal(await lists((agents, ctx) => agents.picture(asset, ctx), eve), undefined);
  assert.equal(await lists((agents, ctx) => agents.picture(`ia_${"a".repeat(43)}`, ctx)), undefined);
  r.write();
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

it("says what is wrong with the files, to who may read them", async () => {
  writeFileSync(join(r.folder, "roam.json"), "{");
  const { agents, problem } = await ask("GET /agents");
  assert.deepEqual([agents, /roam\.json.*No agent is offered/.test(problem)], [[], true]);
  assert.deepEqual(await ask("GET /agents", { by: ben }), { agents: [] });
  r.write();
});

it("reports nothing in the background", () => assert.deepEqual(r.errors(), []));
