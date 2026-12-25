// What another plugin gets from the registry `oppi.agents.launch`: a person's agents, and starts as that person.

import assert from "node:assert/strict";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { AllPeople, BACKGROUND_CONTEXT as context, type Ctx, type PersonId, withCancel } from "@earendil-works/pi-roam/v1";
import { type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { Launch, type LaunchAsked, type Provider } from "../launch.ts";
import { eventually, roam, rolesIn, type Roam } from "./roam.ts";

let r: Roam;
let [desk, orchard] = ["", ""];
let orchards: Provider;
before(async () => {
  r = await roam();
  [desk, orchard] = [await r.project("Desk"), await r.project("Orchard")];
  orchards = (await find("picker")).provider;
});
after(() => r?.close());

const launch = () => r.server.host.usableRegistry(Launch)!.value!;
const agents = (projects?: string[], by: PagePerson = r.ann) => launch().agents({ person: by.person, ...(projects ? { projects: projects as never } : {}) }, context as Ctx);
const find = async (id: string, project = orchard) => (await agents([project])).find((each) => each.id === id)!;
let count = 0;
/** For Orchard's provider unless another is given. */
const start = async (agent: string, more: Partial<LaunchAsked> = {}) =>
  launch().start({ agent, project: orchard as never, person: r.ann.person, request: `acme:${(count += 1)}`, about: "stamps", provider: orchards, ...more }, context as Ctx);
const refused = async (asked: ReturnType<typeof start>) => {
  const answer = await asked;
  assert.ok("refused" in answer, JSON.stringify(answer));
  return answer;
};
const sessions = async (project = orchard) => (await r.sessions(project)).length;

describe("a person's agents", () => {
  it("are those they may start in a project, with the model and provider each gets there", async () => {
    const [apple, clover] = [await find("picker"), await find("taster")];
    assert.deepEqual([apple.name, apple.model, apple.provider.type, apple.provider.name, apple.runsOn.model, apple.runsOn.thinking], ["Picker", "orchard/apple", "orchard", "orchard", "apple", "high"]);
    assert.equal(apple.runsOn.provider, apple.provider.id);
    assert.notEqual(clover.provider.id, apple.provider.id);
    assert.deepEqual((await agents([orchard])).map(({ id }) => id), ["foreman", "grower", "picker", "taster"]);
    assert.deepEqual(new Set((await agents()).map(({ project }) => project)), new Set([desk, orchard]));
  });

  it("leave out one that can't start there, and all for somebody who starts no sessions there or is gone", async () => {
    r.write({ grower: { file: { capabilities: {} } }, picker: { entry: { worksIn: [join(r.dir, "Desk")] } }, taster: { file: { sessionDefaults: { model: "meadow/thistle", thinkingLevel: "low" } } } });
    assert.deepEqual((await agents([orchard])).map(({ id }) => id), ["foreman"]);
    r.write();
    const ben = await person(r.server, { name: "Ben", in: [orchard as never], role: "participant" } as never, context);
    assert.deepEqual([await agents([orchard], ben), await agents(undefined, ben)], [[], []]);
    assert.deepEqual(await launch().agents({ person: "nobody" as PersonId }, context as Ctx), []);
  });
});

describe("a start for another plugin", () => {
  it("is the agent as saved, named by what it is about, waits for its first message, and is one for one request", async () => {
    r.write({ picker: { entry: { lasting: true } } });
    const [one, two] = await Promise.all([1, 2].map(() => start("picker", { request: "acme:same" }))) as { session: string }[];
    r.write();
    assert.equal(one!.session, two!.session);
    assert.deepEqual((await r.sessions(orchard)).filter(({ workspace }) => workspace === one!.session).map(({ name }) => name), ["Picker: stamps"]);
    assert.equal(r.model.asked.length, 0);
    await r.say(one!.session, "launch-begins");
    const { model, thinking, tools } = await r.first("launch-begins");
    assert.deepEqual([model, thinking, tools.toSorted(), rolesIn(r.model.of("launch-begins")[0]!)], ["apple", "high", ["bash", "codemode", "edit", "read"], ["ROLE-PICKER"]]);
    const row = (await r.row(one!.session))!;
    assert.deepEqual([row.starter, row.state], ["", "started"]);
    // The page's own requests are others, by the same words.
    assert.notEqual(await r.start("picker", orchard, "", { request: "acme:same" }), one!.session);
  });

  it("gives a request its session also after a change of the agent's file, and another one once it is asked for otherwise", async () => {
    const [begun, meadow] = [await sessions(), (await find("taster")).provider];
    const asked = (more: Partial<LaunchAsked> = {}) => start("picker", { request: "acme:decided", ...more });
    const { session: first } = (await asked()) as { session: string };
    r.write({ picker: { file: { sessionDefaults: { model: "meadow/clover", thinkingLevel: "low" } } } });
    assert.deepEqual([await asked(), await asked({ about: "other stamps" })], [{ session: first }, { session: first }]);
    // For the provider it runs on now: another session, on that one, and the first is away.
    const { session: second } = (await asked({ provider: meadow })) as { session: string };
    assert.notEqual(second, first);
    assert.deepEqual([(await r.mainModel(second)).model, await r.row(first), await sessions()], ["clover", null, begun + 1]);
    // For somebody else: it is theirs alone.
    const cat = await person(r.server, { name: "Cat", in: [orchard as never], role: "editor" } as never, context);
    const { session: theirs } = (await asked({ provider: meadow, person: cat.person })) as { session: string };
    assert.deepEqual([theirs === second, await sessions()], [false, begun + 1]);
    // Refused, it leaves none.
    assert.match((await refused(asked({ provider: orchards }))).refused, /now runs on meadow/);
    assert.equal(await sessions(), begun);
    r.write();
    // Somebody has written in it: it stays, and is the request's.
    const { session: third } = (await asked()) as { session: string };
    await r.say(third, "decided-begins");
    await r.first("decided-begins");
    assert.match((await refused(asked({ provider: meadow }))).refused, /has started something else already/);
    assert.deepEqual([await asked(), await sessions()], [{ session: third }, begun + 1]);
  });

  it("can be given up while nobody has written in its session, and the request then starts another", async () => {
    const begun = await sessions();
    const giveUp = (request: string) => launch().giveUp({ request }, context as Ctx);
    const { session: first } = (await start("picker", { request: "acme:given-up" })) as { session: string };
    await giveUp("acme:given-up");
    assert.deepEqual([await sessions(), await r.row(first)], [begun, null]);
    const { session: second } = (await start("picker", { request: "acme:given-up" })) as { session: string };
    assert.notEqual(second, first);
    await r.say(second, "given-up-begins");
    await r.first("given-up-begins");
    await giveUp("acme:given-up");
    assert.deepEqual([await sessions(), await start("picker", { request: "acme:given-up" })], [begun + 1, { session: second }]);
    await giveUp("acme:never-asked");
    // Its caller has stopped waiting, while its session is being made.
    const { context: own, cancel } = withCancel(context);
    const starting = launch().start({ agent: "picker", project: orchard as never, person: r.ann.person, request: "acme:cut-off", about: "", provider: orchards }, own as Ctx).then(() => "answered", () => "cut off");
    await eventually("its session", async () => (await r.sessions(orchard)).some(({ name }) => name.startsWith("Starting (")));
    cancel();
    await giveUp("acme:cut-off");
    assert.deepEqual([await starting, await sessions()], ["cut off", begun + 1]);
  });

  it("needs the provider it was asked for, and the model if one is named; another model of that provider is its own", async () => {
    const before = await sessions();
    const other = (await find("taster")).provider;
    r.write({ picker: { file: { sessionDefaults: { model: "meadow/clover", thinkingLevel: "low" } } } });
    assert.deepEqual(await refused(start("picker")), { refused: "Picker now runs on meadow, which isn't the provider it was to run on. Nothing was started.", provider: other });
    assert.match((await refused(start("picker", { provider: { ...other, type: "clover" } }))).refused, /now runs on meadow/);
    r.write({ picker: { file: { sessionDefaults: { model: "orchard/pear", thinkingLevel: "low" } } } });
    const answer = await refused(start("picker", { model: "apple" as never }));
    assert.deepEqual([answer.refused, answer.provider], ["Picker now runs on orchard/pear, which isn't the model it was to run on. Nothing was started.", undefined]);
    assert.equal(await sessions(), before);
    assert.ok("session" in (await start("picker")));
    r.write();
  });

  it("is refused in words where the page refuses it, and leaves nothing", async () => {
    const before = [await sessions(), await sessions(desk)];
    const NONE = "That agent isn't offered any more. Nothing was started.";
    const ben = await person(r.server, { name: "Ben", in: [orchard as never], role: "participant" } as never, context);
    for (const [agent, more] of [["nobody", {}], ["hermit", {}], ["picker", { person: ben.person }]] as const) assert.equal((await refused(start(agent, more))).refused, NONE);
    r.write({ picker: { entry: { worksIn: [join(r.dir, "Orchard")] } } });
    assert.match((await refused(start("picker", { project: desk as never }))).refused, /Picker doesn't work in this project/);
    r.write({ picker: { file: { sessionDefaults: { model: "orchard/plum", thinkingLevel: "low" } } } });
    assert.match((await refused(start("picker"))).refused, /Picker runs on orchard\/plum, which isn't offered there/);
    r.write();
    const vault = await r.closed("Vault");
    assert.match((await refused(start("picker", { project: vault as never }))).refused, /this one is closed/);
    await r.as(r.ann, async (ctx) => (await ctx.get(AllPeople, {})).removePerson({ person: ben.person }, ctx));
    assert.match((await refused(start("picker", { person: ben.person }))).refused, /no longer on this Pi/);
    assert.deepEqual([await sessions(), await sessions(desk), await sessions(vault)], [...before, 0]);
  });

  it("is gone with the plugin, and back with it", async () => {
    await r.switched(false);
    assert.equal(r.server.host.usableRegistry(Launch)?.value, undefined);
    await r.switched(true);
    await eventually("the registry", () => r.server.host.usableRegistry(Launch)?.value);
    assert.ok(await eventually("Picker", () => find("picker")));
  });
});

it("reports nothing in the background", () => assert.deepEqual(r.errors(), []));
