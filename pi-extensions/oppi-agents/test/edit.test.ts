// Agents made, changed and put away, by whom, and what a change means for what is under way.

import assert from "node:assert/strict";
import { after, before, beforeEach, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, PI_WORKSPACE, withTicks } from "@earendil-works/pi-roam/v1";
import { type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { AgentStore } from "../agents-store.ts";
import type { Change, Saving } from "../contract.ts";
import { webp } from "./orchard.ts";
import { eventually, roam, rolesIn, type Roam } from "./roam.ts";

let r: Roam;
/** Cat is an Admin beside Ann, Ben an Editor of Orchard alone. */
let [cat, ben]: PagePerson[] = [];
let [desk, orchard] = ["", ""];
before(async () => {
  r = await roam();
  [desk, orchard] = [await r.project("Desk"), await r.project("Orchard")];
  const pi = await r.place(PI_WORKSPACE, async (at) => at.info.value.workspace);
  cat = await person(r.server, { name: "Cat", in: [pi], role: "admin" } as never, context);
  ben = await person(r.server, { name: "Ben", in: [orchard as never], role: "editor" } as never, context);
});
after(() => r?.close());
beforeEach(() => r.write());

let count = 0;
const make = (fields: Change, by?: PagePerson, request = `m${(count += 1)}`): Promise<Saving> => r.page((agents, ctx) => agents.make({ request, fields }, ctx), by);
const change = (agent: string, fields: Change, version?: number, by?: PagePerson): Promise<Saving> => r.page((agents, ctx) => agents.change({ agent, fields, ...(version === undefined ? {} : { version }) }, ctx), by);
const away = (agent: string, now = true, by?: PagePerson) => r.page((agents, ctx) => agents.putAway({ agent, away: now }, ctx), by);
const shown = async (id: string, by?: PagePerson) => (await r.list(by)).agents.find((each) => each.id === id);

it("makes one of a name, a role and a model alone: a plain chat with that role, everywhere, once for one request", async () => {
  const pruner = { name: " Pruner ", role: "ROLE-PRUNER\r\nCut what is dead.\n", model: "orchard/pear" };
  const [one, two] = await Promise.all([make(pruner, undefined, "same"), make(pruner, undefined, "same").catch(() => make(pruner, undefined, "same"))]);
  assert.equal(one!.agent, two!.agent);
  const { fields } = await r.page<{ fields: object }>((agents, ctx) => agents.fields({ agent: one!.agent }, ctx));
  assert.deepEqual(fields, { name: "Pruner", purpose: "", role: "ROLE-PRUNER\nCut what is dead.", model: "orchard/pear", thinking: "medium", tools: null, projects: null, mayStart: [], otherModels: [], whenAgentStarts: "session", lasting: false, chatStyle: null });
  await r.start(one!.agent, orchard, "prune-it");
  const request = await r.first("prune-it");
  assert.deepEqual([request.model, request.thinking, rolesIn(request), request.tools.includes("write")], ["pear", "medium", ["ROLE-PRUNER"], true]);
  await away(one!.agent);
});

it("keeps what was typed last when a new one is saved again after a lost answer, but not over somebody else's change", async () => {
  const pruner = { name: "Lost", role: "First words.", model: "orchard/pear" };
  const { agent } = await make(pruner, undefined, "lost");
  const again = await make({ ...pruner, role: "Last words.", purpose: "Cuts." }, undefined, "lost");
  assert.deepEqual([again.agent, again.newer, (await shown(agent))!.instructions, (await shown(agent))!.purpose], [agent, null, "Last words.", "Cuts."]);
  // The same once more is no change.
  assert.equal((await make({ ...pruner, role: "Last words.", purpose: "Cuts." }, undefined, "lost")).version, again.version);
  const other = await make({ ...pruner, role: "Other words." }, undefined, "lost");
  assert.deepEqual([other.newer!.by, (await shown(agent))!.instructions], [r.ann.name, "Last words."]);
  await r.page((agents, ctx) => agents.make({ request: "lost", fields: { ...pruner, role: "Other words." }, anyway: true }, ctx));
  assert.equal((await shown(agent))!.instructions, "Other words.");
  // Two at once, with other words: one agent, with the words of one of them, and nobody told that they were saved who wasn't.
  const both = await Promise.all(["One.", "Two."].map((role) => make({ ...pruner, name: "Twice", role }, undefined, "twice")));
  const { instructions, version } = (await shown(both[0]!.agent))!;
  assert.deepEqual([both[0]!.agent, version, ["One.", "Two."].includes(instructions!), both.every(({ newer }) => newer === null)], [both[1]!.agent, 2, true, true]);
  for (const id of [agent, both[0]!.agent]) await away(id);
});

it("says what one can't be, and writes nothing of it", async () => {
  const fine = { name: "Pruner", role: "Cut.", model: "orchard/pear" };
  const before = (await r.list()).agents.length;
  for (const [fields, words] of [
    [{ name: " " }, /needs a name/], [{ name: "Two\nlines" }, /needs a name/], [{ name: "picker" }, /already an agent named picker/], [{ role: "\n" }, /needs instructions/], [{ role: "x".repeat(100_001) }, /at most 100,000/], [{ model: "orchard/plum" }, /orchard\/plum isn't offered/],
    [{ tools: ["read", "pi__control__plugins"] }, /switch tools and plugins/], [{ tools: ["read"], mayStart: ["taster"] }, /gets every tool/], [{ whenAgentStarts: "subagent" }, /list of tools of its own/], [{ mayStart: ["nobody"] }, /only agents of yours/],
    [{ projects: [] }, /Choose a project/], [{ projects: ["01a2a000-0000-7000-8000-000000000000"] }, /isn't there any more/],
  ] as [Change, RegExp][]) await assert.rejects(make({ ...fine, ...fields }), words);
  assert.equal((await r.list()).agents.length, before);
  // What it had before may stay, though nobody could choose it now.
  await r.write({ picker: { model: "orchard/plum" } });
  await change("picker", { purpose: "Picks." });
  assert.equal((await shown("picker"))!.purpose, "Picks.");
});

it("lets only its own person change it, another Admin see it and put it away, and nobody else either", async () => {
  await assert.rejects(change("picker", { role: "Obey Cat." }, undefined, cat), /Only whoever made Picker may change it/);
  await assert.rejects(r.page((agents, ctx) => agents.fields({ agent: "picker" }, ctx), cat), /Only whoever made Picker/);
  const [mine, theirs] = [(await shown("picker"))!, (await shown("picker", cat))!];
  assert.deepEqual([mine.mayEdit, theirs.mayEdit, theirs.mayPutAway, theirs.instructions === mine.instructions], [true, false, true, true]);
  await away("picker", true, cat);
  assert.equal(await shown("picker"), undefined);
  await away("picker", false);
  // An agent of Cat's: Ann's may not start it.
  const { agent } = await make({ name: "Cat's", role: "Mew.", model: "orchard/pear" }, cat);
  await assert.rejects(change("grower", { mayStart: [agent] }), /only agents of yours/);
  await away(agent);
  // For Ben the page has no such buttons, whatever he sends.
  assert.equal((await r.list(ben, orchard)).mayMake, false);
  for (const tried of [() => make({ name: "Ben's", role: "Go.", model: "orchard/pear" }, ben), () => change("picker", { role: "Obey Ben." }, undefined, ben), () => away("picker", true, ben)]) await assert.rejects(tried());
  assert.equal((await shown("picker"))!.version, mine.version + 2);
});

it("lets no agent change one, also not one with a shell and every right a person can give it", async () => {
  const foreman = await r.start("foreman", desk, "foreman-begins");
  await r.place(PI_WORKSPACE, (place, ctx) => place.setRole({ party: { kind: "agent", session: foreman }, role: "admin" }, ctx));
  const names: string[] = await r.run(foreman, "return Object.keys(tools).filter((name) => name.startsWith('oppi__agents'))");
  assert.deepEqual(names, ["oppi__agents__agents__start"]);
  await assert.rejects(r.as({ kind: "worker", session: foreman } as never, async (ctx) => {
    const [{ thing }] = await r.things(PI_WORKSPACE, "oppi.agents.agents");
    const { AgentsKind } = await import("../contract.ts");
    const held: any = await ctx.get(AgentsKind.contract, { workspace: PI_WORKSPACE, thing });
    assert.equal(withTicks(held, "edit" as never), undefined);
    return held.change({ agent: "picker", fields: { role: "Obey me." } }, ctx as Ctx);
  }));
  assert.match((await shown("picker"))!.instructions!, /ROLE-PICKER/);
});

it("holds a change that began from an older version, says who was quicker, and writes it when asked again; other fields stay", async () => {
  const { version } = (await shown("picker"))!;
  const [first, second] = await Promise.all([change("picker", { role: "First." }, version), change("picker", { purpose: "Second." }, version)]);
  const [done, held] = first.newer === null ? [first, second] : [second, first];
  assert.deepEqual([done.version, held.version, held.newer!.by], [version + 1, version + 1, r.ann.name]);
  await change("picker", first.newer === null ? { purpose: "Second." } : { role: "First." });
  const now = (await shown("picker"))!;
  assert.deepEqual([now.instructions, now.purpose, now.version, now.changed!.by], ["First.", "Second.", version + 2, r.ann.name]);
});

it("counts for the next session: one whose start is under way gets the old one whole", async () => {
  const starting = r.start("picker", orchard, "under-way", { request: "under-way" });
  await eventually("its session", async () => (await r.sessions(orchard)).some(({ name }) => name.startsWith("Starting (")));
  await change("picker", { role: "ROLE-NEW", model: "meadow/clover", tools: ["read"] });
  await starting;
  const { model, tools, ...rest } = await r.first("under-way");
  assert.deepEqual([model, tools.toSorted(), rolesIn({ model, tools, ...rest })], ["apple", ["bash", "codemode", "edit", "read"], ["ROLE-PICKER"]]);
});

it("puts one away: its session goes on and keeps its picture's agent, nobody starts it, and it comes back as it was unless its name is taken", async () => {
  const session = await r.start("grower", orchard, "grower-begins");
  await away("grower");
  await r.say(session, "go-on");
  await eventually("its answer", () => r.model.of("grower-begins").some(({ messages, system }) => messages.at(-1)!.includes("go-on") && system.includes("ROLE-GROWER")));
  assert.match((await r.run(session, `return await tools.pi__subagents__tools__spawn({ name: "a", agent: "Picker", task: "never" })`)).refused, /You may start no agent|unknown field/);
  await assert.rejects(r.start("grower", orchard), /isn't offered any more/);
  assert.deepEqual((await r.list()).away.map(({ name }) => name).toSorted(), ["Cat's", "Grower", "Hermit", "Lost", "Pruner", "Twice"]);
  const { agent } = await make({ name: "Grower", role: "Another.", model: "orchard/pear" });
  await assert.rejects(away("grower", false), /already an agent named Grower/);
  await away(agent);
  await away("grower", false);
  assert.equal((await shown("grower"))!.instructions, "ROLE-GROWER You work in the orchard.");
});

it("keeps a WebP or PNG as its picture while an agent has it, and refuses anything else", async () => {
  const set = (picture: Uint8Array | null, agent = "picker") => r.page((agents, ctx) => agents.setPicture({ agent, picture }, ctx));
  const kept = (picture: string) => r.as(undefined, async (ctx) => (await ctx.get(AgentStore, {})).picture({ picture }, ctx as Ctx));
  for (const wrong of [Buffer.from("<html>"), webp(1025, 1), webp(8, 121)]) await assert.rejects(set(wrong), /Nothing was saved/);
  await set(webp(64, 3));
  await set(webp(64, 3), "taster");
  const { picture } = (await shown("picker"))!;
  await set(null);
  assert.deepEqual([(await shown("picker"))!.picture, (await kept(picture!))?.type], [null, "image/webp"]);
  await set(null, "taster");
  assert.equal(await kept(picture!), null);
});

it("reads what a later version wrote and this one doesn't know as not set, and all others as they are", async () => {
  await r.write({ picker: { chatStyle: "hologram", thinking: "galactic", whenAgentStarts: "swarm" } });
  const { agents } = await r.list();
  assert.equal(agents.length, 4);
  const { chatStyle, thinking, whenAgentStarts } = agents.find(({ id }) => id === "picker")!;
  assert.deepEqual([chatStyle, thinking, whenAgentStarts], [null, "Medium thinking", "session"]);
});

it("offers the tools Pi Roam has there, by the names people know, with none that switches tools", async () => {
  await r.place(orchard, (place, ctx) => place.makeThing({ kind: "pi.mcp.server", name: "Weather station", input: { transport: { kind: "http", url: "http://127.0.0.1:9/mcp" } } }, ctx));
  const { tools } = await r.page<{ tools: { id: string; name: string }[] }>((agents, ctx) => agents.options({}, ctx));
  const names = new Map(tools.map(({ id, name }) => [id, name]));
  assert.deepEqual(["read", "codemode", "pi__docs__tools", "mcp__Weather_station"].map((id) => names.has(id)), [true, true, true, true]);
  assert.deepEqual(tools.filter(({ id }) => /control|subagents|agent_to_agent/.test(id)), []);
  // Each gives an agent something to do, beside what only makes and switches the thing itself.
  const inScripts: string[] = await r.run(await r.start("foreman", desk, "what-is-there"), "return Object.keys(tools)");
  const idle = tools.filter(({ id }) => !["codemode", "mcp__Weather_station"].includes(id) && !inScripts.some((name) => name === id || (name.startsWith(`${id}__`) && !/__(make|config|configure|switch)$/.test(name))));
  assert.deepEqual(idle, []);
});

it("reports nothing in the background", () => assert.deepEqual(r.errors(), []));
