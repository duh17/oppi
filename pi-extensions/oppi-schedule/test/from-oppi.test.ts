// Moving from Oppi: `scripts/from-oppi.ts` as a person runs it, against a made-up `oppi` command and a Pi Roam of the
// test's own; and that what came from there stays off here while it may be on there.

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, idOf, ThingsList, until, withTicks } from "@earendil-works/pi-roam/v1";
import { SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { ServerCommands } from "@earendil-works/pi-roam/v1/server";
import { madeUpOppi, schedulesAt } from "./made-up-oppi.ts";
import { Routes } from "./plugins/phone/server.ts";
import { eventually, HOURLY, ROOT, roam, type Roam } from "./roam.ts";

const FROM_OPPI = "It came from Oppi. Turn it off there, then run from-oppi.ts switch.";
let r: Roam;
let oppi: ReturnType<typeof madeUpOppi>;
let socket: { release(): Promise<void> };
before(async () => {
  r = await roam({ plugins: ["phone"] });
  oppi = madeUpOppi(join(r.dir, "made-up-oppi"));
  // A test server has no socket of its own for `pi-roam`'s questions.
  const { takeSocket } = await import(new URL("../../local-socket.js", import.meta.resolve("@earendil-works/pi-roam/v1")).href);
  ({ socket } = await takeSocket(join(r.data, "server.sock"), context, async ({ name }: { name: string }) => ({ kind: "answer", value: await r.as(undefined, (ctx) => r.server.host.usableRegistry(ServerCommands)!.value.get(name)!.run(ctx)) })));
});
after(async () => {
  await socket?.release();
  await r?.close();
});

type Said = { code: number | null; out: string; err: string };
const run = (args: string[], answer = ""): Promise<Said> =>
  new Promise((resolve, reject) => {
    const tool = spawn("bun", [join(ROOT, "scripts/from-oppi.ts"), ...args], { env: { ...process.env, PATH: `${oppi.folder}:${process.env.PATH}` } });
    const said = { out: "", err: "" };
    tool.stdout.on("data", (chunk) => (said.out += chunk));
    tool.stderr.on("data", (chunk) => (said.err += chunk));
    tool.on("error", reject).on("close", (code) => resolve({ code, ...said }));
    tool.stdin.end(answer);
  });
const tool = (command: string, args: string[] = [], answer = "") => run([command, ...args, "--dir", r.data], answer);
const named = async (name: string, inside?: string) => {
  const workspace = await r.project();
  await r.place(workspace, (place, ctx) => place.setName({ name }, ctx));
  if (inside) await r.place("", (place, ctx) => place.moveWorkspace({ workspace, to: inside }, ctx));
  return workspace;
};
const inProject = async (project: string) => (await r.schedules()).filter(({ place }) => place === project);
const phone = (route: string, id: string) =>
  r.as(r.ann, (ctx) => r.server.host.usableRegistry(Routes)!.value.routes[route]({ params: { id }, query: new URLSearchParams(), json: async () => ({}) }, ctx));
/** Schedule `id` of Oppi, brought to a project of its own; `resume` presses Resume. */
const brought = async (id: string) => {
  const name = `For ${id}`;
  const project = await named(name);
  const { code, out, err } = await tool("make", [id, "--project", name], "y\n");
  assert.equal(code, 0, out + err);
  const [kept] = await inProject(project);
  await eventually("it in the book", async () => (await tool("make", [id, "--project", name])).out.includes("here already"));
  const held = <T>(work: (schedule: any, ctx: any) => Promise<T>) => r.place(project, async (_place, ctx) => work(await ctx.get((await import("../contract.ts")).ScheduleKind.contract, { workspace: project as never, thing: kept.schedule }), ctx));
  return { project, kept, held, resume: () => held((each, ctx) => each.setStatus({ status: "active" }, ctx)), status: async () => (await inProject(project))[0].definition.status };
};

describe("show", () => {
  it("says of each what it would become and what doesn't fit, reads only, and makes nothing", async () => {
    await named("Greenhouse");
    await named("Orchard");
    const { code, out, err } = await tool("show");
    assert.equal(code, 0, err);
    const part = (id: string) => out.split("\n\n").find((each) => each.includes(`(${id},`))!;
    assert.match(part("dailyAAA"), /^Watering {2}\(dailyAAA, on in Oppi\)\n {2}Project {2}Greenhouse\n {2}When {5}Every day at 6:00 AM, Los Angeles time\n {2}Next {5}(\w{3}, [^;]+ 06:00 [^;]+; then ){2}\w{3}, .*06:00 .*\n {2}Model {4}the project's own\n {2}Doesn't fit\n {2}- It names no model in Oppi, so it isn't known here what it runs on there\. The model may differ\.$/);
    assert.match(part("twiceAAA"), /Every day at 7:45 AM and 7:45 PM[^]*Model {4}orchard\/apple, thinking high$/);
    assert.match(part("wkdayAAA"), /paused in Oppi[^]*Seed shop in Oppi; none[^]*Weekdays at 6:30 AM[^]*nursery\/oak-3, if the project offers it/);
    assert.match(part("weeklyAA"), /Monday at 8:00 AM[^]*the worktree “wt_harvest”[^]*not “Harvest”/);
    assert.match(part("onceAAAA"), /Once: [^]*Next {5}never[^]*Its one time is past/);
    assert.match(part("sixhrsAA"), /Every 6 hours[^]*if made now[^]*counts from when it is made here/);
    assert.match(part("agentAAA"), /the saved agent “pest-watcher”[^]*Oppi doesn't say what the agent “pest-watcher” has, so it isn't known here what it runs on there\. The model may differ\./);
    assert.match(part("talkAAAA"), /it writes in a session there is/);
    assert.deepEqual(await r.schedules(), []);
    assert.deepEqual(oppi.asked().filter((asked) => !/^(schedule list|schedule get \w+|workspace list|agent get pest-watcher) --json$/.test(asked)), []);
  });
});

describe("make", () => {
  it("makes one, paused and in the owner's name, only after a yes, and once", async () => {
    const project = await named("Herbs");
    for (const no of ["n\n", "", "\n"]) assert.match((await tool("make", ["twiceAAA", "--project", "Herbs"], no)).out, /│ \[vents\] Do the vents[^]*Nothing was made/);
    assert.match((await tool("make", ["wkdayAAA", "--project", "Herbs"], "n\n")).out, /Model {4}the project's own[^]*doesn't offer the model nursery\/oak-3/);
    assert.deepEqual(await inProject(project), []);
    const { out } = await tool("make", ["twiceAAA", "--project", "Herbs"], "y\n");
    assert.match(out, /Made, paused\.[^]*oppi schedule pause twiceAAA\n.*from-oppi\.ts switch twiceAAA/);
    const [{ definition, person }] = await inProject(project);
    assert.deepEqual([definition.status, definition.prompt, definition.trigger.expression, definition.model.model, definition.model.thinking, person], ["paused", "[vents] Do the vents need another time?", "45 7,19 * * *", "apple", "high", r.ann.person]);
    await eventually("the first found", async () => (await tool("make", ["twiceAAA", "--project", "Herbs"], "y\n")).out.includes("It is here already: “Vents” in Herbs, paused"));
    assert.equal((await inProject(project)).length, 1);
  });

  it("is refused by Pi Roam itself when the same comes twice at once", async () => {
    const project = await r.project();
    const twin = () => r.place(project, (place, ctx) => place.makeThing({ kind: "oppi.schedule.schedule", name: "Twin", input: { trigger: HOURLY, prompt: "Go.", oppi: "twinAAAA" } }, ctx));
    const made = await Promise.allSettled([twin(), twin()]);
    assert.deepEqual(made.map(({ status }) => status).sort(), ["fulfilled", "rejected"]);
    assert.equal((await inProject(project)).length, 1);
  });

  it("with --private goes only where it is Private, by itself or by a place above", async () => {
    // One that names its model, and wasn't brought over yet.
    oppi.set("herbsAAA", { ...schedulesAt(Date.now()).find(({ id }) => id === "twiceAAA")!, id: "herbsAAA" });
    const open = await named("Open beds");
    const refused = await tool("make", ["herbsAAA", "--project", "Open beds", "--private"], "y\n");
    assert.deepEqual([refused.code, refused.err.includes("isn't Private"), await inProject(open)], [1, true, []]);
    const walled = await named("Walled garden");
    await r.place(walled, (place, ctx) => place.setPrivate({ private: true }, ctx));
    const below = await named("Roses", walled);
    assert.equal((await tool("make", ["herbsAAA", "--project", "Walled garden › Roses", "--private"], "y\n")).code, 0);
    assert.equal((await inProject(below)).length, 1);
  });

  it("says what of the name and prompt can't be seen, and with --private wants more than a yes to it", async () => {
    const project = await named("Hidden beds");
    await r.place(project, (place, ctx) => place.setPrivate({ private: true }, ctx));
    const action = { type: "new_session", workspaceId: "wsORCHRD", prompt: "[frost] Never\u200B send it.", model: "orchard/apple" };
    oppi.set("sixhrsAA", { name: "Frost\u0336 warning", action });
    const make = (answer: string, ...more: string[]) => tool("make", ["sixhrsAA", "--project", "Hidden beds", ...more], answer);
    assert.match((await make("n\n")).out, /Its name has the character U\+0336[^]*Its prompt has the character U\+200B/);
    assert.match((await make("y\n", "--private")).out, /Nothing was made/);
    assert.deepEqual(await inProject(project), []);
    assert.equal((await make("anyway\n", "--private")).code, 0);
    assert.equal((await inProject(project)).length, 1);
  });

  it("names the model that would run instead of one the project doesn't offer, and with --private makes none", async () => {
    const project = await named("Oak beds");
    await r.place(project, (place, ctx) => place.setPrivate({ private: true }, ctx));
    const make = (...more: string[]) => tool("make", ["wkdayAAA", "--project", "Oak beds", ...more], more.length > 0 ? "y\n" : "n\n");
    assert.match((await make()).out, /doesn't offer the model nursery\/oak-3\. It would run with the project's own: now apple from orchard/i);
    const [unpriced] = await r.models("unpriced");
    // The project's own defaults, nearer than Global's.
    await r.as(r.ann, async (ctx) => {
      const { rows } = await until((await ctx.get(ThingsList, { workspace: project as never, kind: SessionDefaultsKind.name, from: "" })).list, () => true, ctx);
      await withTicks(await ctx.get(SessionDefaultsKind.contract, { workspace: project as never, thing: idOf(SessionDefaultsKind, rows.at(-1)!)! }), "edit")!.setFields({ model: unpriced! }, ctx);
    });
    const refused = await make("--private");
    assert.match(refused.out, /now unpriced from orchard/i);
    assert.deepEqual([refused.code, /another model than its own/.test(refused.err), await inProject(project)], [1, true, []]);
  });

  it("with --private makes none when it isn't known what Oppi runs it on, by an agent or not", async () => {
    const project = await named("Unnamed beds");
    await r.place(project, (place, ctx) => place.setPrivate({ private: true }, ctx));
    for (const [id, why] of [["dailyAAA", "It names no model in Oppi"], ["agentAAA", "Oppi doesn't say what the agent “pest-watcher” has"]] as const) {
      const { code, err } = await tool("make", [id, "--project", "Unnamed beds", "--private"], "y\n");
      assert.deepEqual([code, err.includes(`${why}, so it isn't known here what it runs on there. With --private it isn't made then.`), await inProject(project)], [1, true, []], err);
    }
    // Its own model says it, whatever Oppi says of the agent.
    oppi.set("ownAAAAA", { ...schedulesAt(Date.now()).find(({ id }) => id === "agentAAA")!, id: "ownAAAAA", action: { type: "new_session", workspaceId: "wsORCHRD", prompt: "[pests] Count them.", agentId: "pest-watcher", model: "orchard/apple" } as never });
    assert.equal((await tool("make", ["ownAAAAA", "--project", "Unnamed beds", "--private"], "y\n")).code, 0);
    assert.equal((await inProject(project))[0].definition.model.model, "apple");
  });

  it("makes none whose one time is past", async () => {
    const project = await named("Late");
    const { code, err } = await tool("make", ["onceAAAA", "--project", "Late"], "y\n");
    assert.deepEqual([code, /can't be made/.test(err), await inProject(project)], [1, true, []]);
  });
});

describe("what came from Oppi", () => {
  it("can't be resumed on the page or the phone until switch has read that it is off there", async () => {
    const { kept, resume, status } = await brought("agentAAA");
    const refused = (error: any) => (error.details?.message ? error.details.message.key === "fromOppi" : error.message === FROM_OPPI);
    await assert.rejects(resume(), refused);
    await assert.rejects(phone("POST /schedules/:id/resume", kept.schedule), { message: FROM_OPPI });
    const early = await tool("switch", ["agentAAA"]);
    assert.deepEqual([early.code, early.err.includes("still on in Oppi")], [1, true]);
    await assert.rejects(resume(), refused);
    oppi.set("agentAAA", { status: "paused" });
    assert.equal((await tool("switch", ["agentAAA"])).code, 0);
    assert.equal(await status(), "paused");
    await resume();
    assert.equal(await status(), "active");
  });

  it("stays off through a change, an archive and a restore, and goes on after an archive in Oppi", async () => {
    const { held, resume, status } = await brought("weeklyAA");
    await held((each, ctx) => each.change({ version: 0, draft: { trigger: HOURLY, prompt: "[weekly] Go." } }, ctx));
    for (const to of ["archived", "paused"]) await held((each, ctx) => each.setStatus({ status: to }, ctx));
    await assert.rejects(resume());
    await held((each, ctx) => each.setStatus({ status: "archived" }, ctx));
    await assert.rejects(resume());
    oppi.set("weeklyAA", { status: "archived" });
    assert.equal((await tool("switch", ["weeklyAA"])).code, 0);
    await resume();
    assert.equal(await status(), "active");
    await held((each, ctx) => each.setStatus({ status: "paused" }, ctx));
  });

  it("is not an agent's to propose for, until then", async () => {
    const { project, kept } = await brought("talkAAAA");
    const agent = await r.agent(project);
    const change = () => agent.propose({ schedule: kept.schedule, prompt: "[diary] Add more." });
    assert.match((await change()).refused!, /It came from Oppi\. Turn it off there, then run from-oppi\.ts switch\./);
    oppi.set("talkAAAA", { status: "paused" });
    await tool("switch", ["talkAAAA"]);
    assert.equal((await change()).state, "waiting");
  });
});

describe("which Pi Roam", () => {
  it("has to be said, and to run", async () => {
    const [unsaid, wrong] = [await run(["show"]), await run(["show", "--dir", r.dir])];
    assert.deepEqual([unsaid.code, unsaid.err.includes("Say which Pi Roam, with --dir"), wrong.code, wrong.err.includes("No Pi Roam runs on")], [1, true, 1, true]);
  });

  it("is signed out of again", async () => {
    const signIns = new DatabaseSync(join(r.data, "server/store.sqlite"), { readOnly: true });
    const count = () => signIns.prepare('select count(*) as n from "pi.sign-in.sign-ins:pi.sign-in.sign-ins"').get()!.n;
    const before = count();
    assert.equal((await tool("show")).code, 0);
    await tool("switch", ["nobodyAA"]);
    assert.equal(count(), before);
    signIns.close();
  });
});
