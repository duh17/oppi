// Sessions started by name, by a person and by an agent, seen in the requests a model really got.

import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/pi-roam/v1";
import { person } from "@earendil-works/pi-roam/v1/testing";
import { whereOf } from "../list.ts";
import { webp } from "./orchard.ts";
import { eventually, roam, rolesIn, type Roam } from "./roam.ts";

let r: Roam;
let [desk, orchard] = ["", ""];
before(async () => {
  r = await roam();
  [desk, orchard] = [await r.project("Desk"), await r.project("Orchard")];
});
after(() => r?.close());

const START = "tools.oppi__agents__agents__start";
const starting = (agent: string, project: string, more: object = {}) => `return await ${START}(${JSON.stringify({ agent, project, title: "stamps", task: "Go.", ...more })})`;

describe("a person's start", () => {
  it("gives the agent its role, model, thinking level and tools, and waits for the person's own message", async () => {
    const session = await r.start("picker", orchard, "", { about: "Pick the\nripe ones" });
    assert.equal(r.model.asked.length, 0);
    await r.say(session, "person-picker");
    const { model, thinking, tools, system } = await r.first("person-picker");
    assert.deepEqual([model, thinking, tools.toSorted()], ["apple", "high", ["bash", "codemode", "edit", "read"]]);
    assert.deepEqual(rolesIn(r.model.of("person-picker")[0]!), ["ROLE-PICKER"]);
    assert.match(system, /ROLE-PICKER You work in the orchard\.\n\nYou run on orchard\/apple, thinking high\./);
    assert.match(system, /pi__docs__tools/);
    assert.deepEqual((await r.sessions(orchard)).map(({ name }) => name), ["Picker: Pick the"]);
  });

  it("names a lasting one after its agent alone, however it begins", async () => {
    r.write({ foreman: { entry: { lasting: true } } });
    const session = await r.start("foreman", desk, "", { about: "What is new?" });
    assert.equal((await r.sessions(desk)).find(({ workspace }) => workspace === session)!.name, "Foreman");
    r.write();
  });

  it("is one session for one request, also twice at once, and never another one's", async () => {
    const before = (await r.sessions(orchard)).length;
    const [one, two] = await Promise.all([1, 2].map(() => r.start("taster", orchard, "", { request: "same" })));
    assert.equal(one, two);
    assert.equal(await r.start("taster", orchard, "", { request: "same" }), one);
    assert.equal((await r.sessions(orchard)).length, before + 1);
    await assert.rejects(r.start("picker", orchard, "", { request: "same" }), /started something else already/);
  });

  it("runs on the model and thinking level a person chose instead, and tells the agent which", async () => {
    const { provider } = await r.mainModel(await r.start("picker", orchard, ""));
    const session = await r.start("picker", orchard, "chosen-pear", { request: "chosen", model: { provider, model: "pear" } as never, thinking: "low" });
    const request = await r.first("chosen-pear");
    assert.deepEqual([request.model, request.thinking], ["pear", "low"]);
    assert.match(request.system, /You run on orchard\/pear, thinking low\./);
    // The limits stay the agent's.
    assert.deepEqual(request.tools.toSorted(), ["bash", "codemode", "edit", "read"]);
    assert.equal(await r.start("picker", orchard, "", { request: "chosen", model: { provider, model: "pear" } as never, thinking: "low" }), session);
    await assert.rejects(r.start("picker", orchard, "", { request: "chosen" }), /started something else already/);
    const before = (await r.sessions(orchard)).length;
    await assert.rejects(r.start("picker", orchard, "", { model: { provider, model: "plum" } as never }), /The model plum isn't offered there/);
    assert.equal((await r.sessions(orchard)).length, before);
  });

  it("makes nothing for somebody who may not start sessions there, and shows them no agent", async () => {
    const ben = await person(r.server, { name: "Ben", in: [orchard as never], role: "participant" } as never, context);
    const before = (await r.sessions(orchard)).length;
    assert.deepEqual((await r.list(ben, orchard)).agents, []);
    await assert.rejects(r.page((agents, ctx) => agents.start({ agent: "taster", project: orchard, request: "b" }, ctx), ben, orchard), /isn't offered any more/);
    await r.place(orchard, (place, ctx) => place.setRole({ party: { kind: "person", person: ben.person }, role: "editor" }, ctx));
    const { agents } = await r.list(ben, orchard);
    assert.deepEqual(agents.map(({ name, projects, instructions, file }) => [name, projects.map((each) => each.name), instructions, file]), ["Foreman", "Grower", "Picker", "Taster"].map((name) => [name, ["Orchard"], null, null]));
    assert.equal((await r.sessions(orchard)).length, before);
  });

  it("tells somebody who may not see an agent nothing but that there is none", async () => {
    const eve = await person(r.server, { name: "Eve", in: [orchard as never], role: "editor" } as never, context);
    r.write({ taster: { entry: { worksIn: [join(r.dir, "Desk")], picture: "taster.webp" } }, picker: { file: { capabilities: {} } } });
    assert.deepEqual((await r.list(eve, orchard)).agents.map(({ id }) => id), ["foreman", "grower"]);
    const words = (agent: string) => r.page((agents, ctx) => agents.start({ agent, project: orchard, request: "e" }, ctx), eve, orchard).then(() => "started", (error: Error) => error.message);
    const unknown = await words("nobody");
    assert.match(unknown, /isn't offered any more/);
    for (const unseen of ["taster", "picker", "hermit"]) assert.equal(await words(unseen), unknown);
    r.write();
  });

  it("goes only where the agent's entry lets it work, by the project's folder", async () => {
    r.write({ taster: { entry: { worksIn: [join(r.dir, "Orchard")] } } });
    await assert.rejects(r.start("taster", desk), /Taster doesn't work in this project/);
    await r.start("taster", orchard, "");
    const [taster] = (await r.list()).agents.filter(({ id }) => id === "taster");
    assert.deepEqual([taster!.worksIn, taster!.projects.map(({ name }) => name)], ["Orchard", ["Orchard"]]);
    r.write();
  });

  it("never takes another model than the agent's, and says which one is missing", async () => {
    r.write({ taster: { file: { sessionDefaults: { model: "orchard/plum", thinkingLevel: "low" } } } });
    const before = (await r.sessions(orchard)).length;
    await assert.rejects(r.start("taster", orchard), /Taster runs on orchard\/plum, which isn't offered there/);
    assert.equal((await r.sessions(orchard)).length, before);
    r.write();
  });
});

describe("the list", () => {
  it("says of each agent what a person has to know, and gives its picture", async () => {
    mkdirSync(join(r.folder, "pictures"), { recursive: true });
    writeFileSync(join(r.folder, "pictures/grower.webp"), webp(64, 3));
    r.write({ grower: { entry: { picture: "grower.webp" } } });
    const { agents, problem } = await r.list();
    const grower = agents.find(({ id }) => id === "grower")!;
    assert.equal(problem, null);
    assert.deepEqual([grower.model, grower.thinking, grower.mayStart.map(({ name }) => name), grower.worksIn, grower.cant], ["Pear", "Low thinking", ["Picker", "Taster"], "Every project outside a closed one", null]);
    assert.match(grower.instructions!, /ROLE-GROWER/);
    assert.deepEqual(agents.map(({ limits }) => limits !== null), [false, false, true, false]);
    assert.ok(grower.picture);
    const picture = await r.page<any>((held, ctx) => held.picture({ agent: "grower" }, ctx));
    assert.deepEqual([picture.type, Buffer.from(picture.bytes)], ["image/webp", webp(64, 3)]);
    await assert.rejects(r.page((held, ctx) => held.picture({ agent: "picker" }, ctx)), /no such picture/);
  });

  it("says of one without a project that it works only in its folder, by the name in its file, and what helps", async () => {
    const said = async (worksIn: string[]) => {
      r.write({ picker: { entry: { worksIn } } });
      const { worksIn: where, projects, cant } = (await r.list()).agents.find(({ id }) => id === "picker")!;
      assert.deepEqual(projects, []);
      return [where, cant];
    };
    const one = ["~/beds/north (none of your projects)", "It works only in ~/beds/north. None of your projects has this folder: make a project with it."];
    assert.deepEqual(await said(["~/beds/north"]), one);
    assert.deepEqual(await said([join(homedir(), "beds/north")]), one);
    assert.deepEqual(await said([homedir()]), ["~ (none of your projects)", "It works only in ~. None of your projects has this folder: make a project with it."]);
    // Beside the home folder, not in it.
    assert.deepEqual(await said([`${homedir()}-old/beds`]), [`${homedir()}-old/beds (none of your projects)`, `It works only in ${homedir()}-old/beds. None of your projects has this folder: make a project with it.`]);
    assert.deepEqual(await said(["~/beds/north", "/srv/beds"]), ["~/beds/north and 1 more folder (none of your projects)", "It works only in ~/beds/north and 1 more folder. None of your projects has one of them: make a project with one."]);
    assert.deepEqual(await said(["/srv/beds", "~/beds/north", "~/beds/south"]), ["/srv/beds and 2 more folders (none of your projects)", "It works only in /srv/beds and 2 more folders. None of your projects has one of them: make a project with one."]);
    r.write();
  });

  // Pi Roam lets an Admin of Global into every project, so no real person gets here: only the words are asked.
  it("names a project its reader sees but may not start in, and no folder to one who may not read the agent's file", () => {
    const picker = { name: "Picker", worksIn: ["~/beds/north", "/srv/beds"] };
    assert.deepEqual(whereOf(picker, ["Shed"], true), { worksIn: "Shed", noProject: "It works only in Shed, and you may not start sessions there: that takes the role Editor in the project." });
    const today = "There is no project you may start Picker in.";
    assert.deepEqual(whereOf(picker, [], false), { worksIn: "None of your projects", noProject: today });
    assert.deepEqual(whereOf(picker, ["Shed"], false), { worksIn: "Shed", noProject: today });
    assert.deepEqual(whereOf({ ...picker, worksIn: "everywhere" }, [], true), { worksIn: "Every project outside a closed one", noProject: today });
  });

  it("tells an open page of a changed file; a session at work keeps what it began with, and the next one has the new", async () => {
    const session = await r.start("picker", orchard, "before-change");
    await r.first("before-change");
    const revision = () => r.page(async (agents) => agents.revision.value as string);
    const before = await revision();
    r.write({ picker: { role: "ROLE-CHANGED", file: { sessionDefaults: { model: "orchard/pear", thinkingLevel: "low" } } } });
    await eventually("another revision", async () => (await revision()) !== before);
    await r.say(session, "go on");
    const old = await eventually("its next request", () => r.model.of("before-change").find(({ messages }) => messages.at(-1)!.includes("go on")));
    assert.deepEqual([old.model, rolesIn(old)], ["apple", ["ROLE-PICKER"]]);
    await r.start("picker", orchard, "after-change");
    const fresh = await r.first("after-change");
    assert.deepEqual([fresh.model, fresh.thinking, rolesIn(fresh)], ["pear", "low", ["ROLE-CHANGED"]]);
    writeFileSync(join(r.folder, "agents/picker.json"), "{");
    await assert.rejects(r.start("picker", orchard), /can't start\. Its file is no valid JSON/);
    r.write();
  });
});

describe("an agent's start", () => {
  let foreman = "";
  before(async () => void (foreman = await r.start("foreman", desk, "foreman-begins")));

  it("is offered to whoever may start somebody, by name and purpose, and to nobody else", async () => {
    const shown: string = await r.run(foreman, `return await api("oppi__agents__agents")`);
    assert.match(shown, /Grower \(Grower of the orchard\)/);
    assert.doesNotMatch(shown, /Hermit|Picker|Taster|Foreman/);
    const plain = await r.place(desk, async (place, ctx) => (await place.makeWorkspace({ kind: "pi.sessions.session", name: "Plain", input: { model: { ...(await r.mainModel(foreman)), thinking: "off" } } }, ctx)).workspace as string);
    assert.deepEqual(await r.run(plain, `return Object.keys(tools).filter((name) => name.startsWith("oppi__agents"))`), []);
    const [request] = r.model.of("person-picker");
    assert.doesNotMatch(request!.system, /oppi__agents/);
  });

  it("needs its own Editor in the project, and gives the other its role, model and tools, once", async () => {
    const before = (await r.sessions(orchard)).length;
    assert.match((await r.run(foreman, starting("Grower", orchard))).refused, /role Editor/);
    assert.equal((await r.sessions(orchard)).length, before);
    await r.editor(orchard, foreman);
    const go = starting("Grower", orchard, { task: "grower-begins", request: "g" });
    const both = await r.run(foreman, `const go = async () => { ${go} }; return await Promise.all([go(), go()])`);
    assert.equal(both[0].session, both[1].session);
    assert.deepEqual(await r.run(foreman, go), both[0]);
    const request = await r.first("grower-begins");
    assert.deepEqual([request.model, request.thinking, rolesIn(request)], ["pear", "low", ["ROLE-GROWER"]]);
    assert.ok(request.tools.includes("write"));
    assert.match(request.system, /You run on orchard\/pear, thinking low\./);
    assert.match(request.messages[0]!, new RegExp(`<sender kind="agent"[^>]*${foreman}`));
    const row = (await r.row(both[0].session))!;
    assert.deepEqual([row.starter, row.agent, row.state, row.task], [foreman, "grower", "started", ""]);
    assert.deepEqual([(await r.sessions(orchard)).length, (await r.sessions(orchard)).filter(({ name }) => name === "Grower: stamps").length], [before + 1, 1]);
  });

  it("is refused in the same words for a name that isn't there and one that isn't its to start", async () => {
    const words = async (name: string) => (await r.run(foreman, starting(name, orchard))).refused.replaceAll(name, "X");
    assert.match(await words("Nobody"), /You may start no agent named “X”\. You may start: Grower, Taster\./);
    for (const name of ["Hermit", "Picker"]) assert.equal(await words(name), await words("Nobody"));
    assert.match(await words("Taster"), /X is a subagent/);
  });

  it("neither goes into a closed project nor out of one, though it may start sessions there", async () => {
    const vault = await r.closed("Vault");
    await r.editor(vault, foreman);
    assert.match((await r.run(foreman, starting("Grower", vault, { task: "never-in" }))).refused, /One of the two projects is closed/);
    r.write({ foreman: { entry: { worksIn: [join(r.dir, "Vault")] } }, grower: { entry: { worksIn: [join(r.dir, "Vault"), join(r.dir, "Orchard")] } } });
    const inside = await r.start("foreman", vault, "inside-begins");
    for (const project of [orchard, vault]) await r.editor(project, inside);
    assert.match((await r.run(inside, starting("Grower", orchard, { task: "never-out" }))).refused, /One of the two projects is closed/);
    // Within it, it may.
    assert.equal(typeof (await r.run(inside, starting("Grower", vault, { task: "stays-in" }))).session, "string");
    assert.deepEqual(rolesIn(await r.first("stays-in")), ["ROLE-GROWER"]);
    r.write();
    // “everywhere” isn't there.
    await assert.rejects(r.start("grower", vault), /outside a closed one/);
    assert.equal(r.model.asked.filter(({ raw }) => /never-(in|out)/.test(raw) && /ROLE-GROWER/.test(raw)).length, 0);
    assert.deepEqual((await r.sessions(vault)).map(({ name }) => name).toSorted(), ["Foreman", "Grower: stamps"]);
  });
});

it("reports nothing in the background", () => assert.deepEqual(r.errors(), []));
