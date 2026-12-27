// From an agent's proposal to what a person made of it.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, PI_WORKSPACE, Request, Workspace, withTicks } from "@earendil-works/pi-roam/v1";
import { type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { ScheduleKind } from "../contract.ts";
import { eventually, HOURLY, MINUTE, roam, type Roam } from "./roam.ts";

let r: Roam;
before(async () => void (r = await roam()));
after(() => r?.close());

const YES = "Yes, run it";
const CHANGE = "Yes, change it";
const daily = { type: "cron", expression: "30 9 * * *", timeZone: "Europe/Berlin" } as const;
const textOf = (view: { input: unknown }) => (view.input as { question: string }).question;
const madeIn = async (place: string) => (await r.schedules()).filter((each) => each.place === place);
const role = (place: string, who: PagePerson, to: string) => r.place(place, (held, ctx) => held.setRole({ party: { kind: "person", person: who.person }, role: to }, ctx));
const nameOf = (schedule: any) => schedule.held((held: any) => held.name.value) as Promise<string>;
type Agent = Awaited<ReturnType<Roam["agent"]>>;
/** What the agent was told in the end, once and no more. */
const told = async (agent: Agent, words: RegExp) => {
  await eventually("the agent told", () => agent.told().length > 0);
  await agent.run("return 1");
  assert.equal(agent.told().length, 1);
  assert.match(agent.told()[0]!, words);
};
/** A schedule put aside, so that it runs in no other test. */
const paused = async (key: string, project?: string, by?: PagePerson) => {
  const schedule = await r.schedule(key, {}, { ...(project ? { project } : {}), ...(by ? { by } : {}) });
  await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
  return schedule;
};

describe("a new schedule", () => {
  it("is shown whole, asked of those who may decide, and made as shown by whoever says yes", async () => {
    const project = await r.project();
    const [ben, cat] = [await person(r.server, { name: "Ben", in: [project as never] }, context), await person(r.server, { name: "Cat", in: [project as never], role: "participant" }, context)];
    const agent = await r.agent(project);
    assert.equal((await agent.propose({ name: "Frost", trigger: { ...daily, expression: "30  9\n\n*\t* *" }, prompt: "[frost] Look.\nThen tell." })).state, "waiting");
    const question = await r.asked("New schedule: “Frost”?\n", ben);
    assert.deepEqual((question.input as any).choices, [YES, "No", "No, and nothing more from this session"]);
    assert.equal(
      textOf(question).replace(/[\u00A0\u202F]/g, " "),
      `New schedule: “Frost”?
An agent proposes it. It runs with your rights. Nothing runs without your yes.

When
Every day at 9:30 AM, Berlin time

Next runs
Thu, Dec 17, 12:30 AM · Fri, Dec 18 · Sat, Dec 19 (this Pi's time)

Project
${await r.place(project, async (place) => place.info.value.name)}

Model
The project's own

Asked by session
“${(await r.place(agent.session, async (place) => place.info.value.name)) as string}”

What each run is told, written by the agent (2 lines, to the end):
│ [frost] Look.
│ Then tell.`,
    );
    // Ann, whose project it is, may decide too; Cat, a Participant, not.
    assert.deepEqual([(await r.asked("New schedule: “Frost”?\n")).request, (await r.inbox(cat)).length, (await madeIn(project)).length], [question.request, 0, 0]);
    await r.answer(question, YES, ben);
    const made = await eventually("the schedule", async () => (await madeIn(project))[0]);
    assert.deepEqual([made.person, made.definition.prompt, made.definition.trigger, made.definition.status], [ben.person, "[frost] Look.\nThen tell.", daily, "active"]);
    await told(agent, /Your proposal for the schedule “Frost”: yes\. Ben said yes/);
    assert.equal((await madeIn(project)).length, 1);
  });

  it("names Global as every screen does, also when it is asked anew", async () => {
    const place: string = await r.place(PI_WORKSPACE, async (held) => held.info.value.workspace);
    const schedule = await paused("at the top", place);
    const agent = await r.agent(place);
    await agent.propose({ schedule: schedule.thing, prompt: "Dig." });
    const first = await r.asked("Change the schedule “at the top”?");
    assert.match(textOf(first), /\nProject: Global\n/);
    await schedule.held((held, ctx) => held.change({ version: 0, draft: { trigger: HOURLY, prompt: "Rake." } }, ctx));
    await r.answer(first, CHANGE);
    const again = await r.asked("your yes was not used");
    assert.match(textOf(again), /\nProject: Global\n/);
    await r.answer(again, "No");
    await told(agent, /said no/);
  });

  it("comes to nothing at a no, and the agent hears why", async () => {
    const project = await r.project();
    const agent = await r.agent(project);
    await agent.propose({ name: "Unwanted", trigger: daily, prompt: "Look." });
    const { request } = await r.asked("New schedule: “Unwanted”?\n");
    await r.as(r.ann, async (ctx) => void (await withTicks(await ctx.get(Request, { request }), "respond")!.decline({ why: "Too often" }, ctx)));
    await told(agent, /no\. .* said no: Too often/);
    assert.deepEqual(await madeIn(project), []);
  });

  it("isn't made by somebody who may no longer decide: the question goes on, and says so", async () => {
    const project = await r.project();
    const ben = await person(r.server, { name: "Ben", in: [project as never] }, context);
    const agent = await r.agent(project);
    await agent.propose({ name: "Handed on", trigger: daily, prompt: "Look." });
    const question = await r.asked("New schedule: “Handed on”?\n", ben);
    await role(project, ben, "participant");
    await r.answer(question, YES, ben);
    const again = await r.asked("The yes was not used: whoever gave it may not decide about schedules here any more.");
    assert.deepEqual([await madeIn(project), agent.told()], [[], []]);
    assert.equal((await r.inbox(ben)).length, 0);
    await r.answer(again, YES);
    assert.equal((await eventually("the schedule", async () => (await madeIn(project))[0])).person, r.ann.person);
    await told(agent, /yes/);
  });

  it("isn't made once its one time has passed, and that is said to both", async () => {
    const project = await r.project();
    const agent = await r.agent(project);
    const at = r.now() + 10 * MINUTE;
    await agent.propose({ name: "Once", trigger: { type: "at", at: at as never, timeZone: "UTC" }, prompt: "Look." });
    const question = await r.asked("New schedule: “Once”?\n");
    assert.match(textOf(question), /\nWhen\nOnce: Wed, Dec 16, 4:10\sAM, this Pi's time\n\nProject\n/);
    // Roam itself takes the question away at that time.
    assert.ok(question.expiresAt - question.raisedAt <= 10 * MINUTE);
    await r.at(at);
    await r.answer(question, YES);
    await r.answer(await r.asked("had passed when the yes came.\nSchedule: Once"), "OK");
    await told(agent, /no\. Not done: its time/);
    assert.deepEqual(await madeIn(project), []);
  });

  it("is made once, through restarts before the answer and after it", async () => {
    const project = await r.project();
    const agent = await r.agent(project);
    await agent.propose({ name: "Lasting", trigger: daily, prompt: "Look." });
    const { request } = await r.asked("New schedule: “Lasting”?\n");
    await r.restart();
    assert.equal((await r.asked("New schedule: “Lasting”?\n")).request, request);
    await r.answer({ request }, YES);
    await r.restart();
    await eventually("the schedule", async () => (await madeIn(project)).length > 0);
    await told(agent, /yes/);
    await r.restart();
    await r.look();
    assert.equal((await madeIn(project)).length, 1);
    assert.deepEqual(await r.inbox(), []);
  });
});

describe("a change", () => {
  it("shows the old beside the new, and leaves the rest as it is", async () => {
    const [model] = await r.models("unpriced");
    const schedule = await r.schedule("shown", { model: model!, limitMs: (30 * MINUTE) as never });
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const agent = await r.agent(schedule.workspace);
    await agent.propose({ schedule: schedule.thing, name: "Shown better", trigger: daily, prompt: "[shown] Look." });
    const question = await r.asked("Then: Shown better");
    const text = textOf(question);
    assert.match(text, /\nNext run\nNone, as it stays paused\n\nText\n1 of 1 line changed\n\nStays the same\nProject: Orchard \d+\nModel: unpriced\n\nAsked by session\n/);
    assert.match(text, /^Change the schedule “shown”\?\nAn agent proposes it\. It runs with your rights\. Nothing changes without your yes\.\n\nName\nNow: shown\nThen: Shown better\n\nWhen\nNow: Every hour\nThen: Every day at 9:30\sAM, Berlin time\n\n/);
    assert.ok(text.endsWith("\nWhat each run is told now (1 line):\n┆ [shown] Go.\n\nWhat each run is told, written by the agent (1 line, to the end):\n│ [shown] Look."), text);
    await r.answer(question, CHANGE);
    await told(agent, /yes/);
    const { definition } = (await madeIn(schedule.workspace))[0];
    assert.deepEqual([definition.prompt, definition.trigger, definition.model, definition.limitMs, definition.status, definition.version], ["[shown] Look.", daily, model, 30 * MINUTE, "paused", 1]);
    assert.equal(await nameOf(schedule), "Shown better");
  });

  it("shows the whole prompt also when only the times would change", async () => {
    const schedule = await paused("times-only");
    const agent = await r.agent(schedule.workspace);
    await agent.propose({ schedule: schedule.thing, trigger: daily });
    const question = await r.asked("Change the schedule “times-only”?");
    assert.match(textOf(question), /\nWhen\nNow: Every hour\nThen: .*\n[^]*\nWhat each run is told, the same as now \(1 line, to the end\):\n│ \[times-only\] Go\.$/);
    await r.answer(question, "No");
  });

  it("doesn't overwrite what somebody changed, renamed or moved meanwhile: it is asked anew", async () => {
    const schedule = await paused("raced");
    const agent = await r.agent(schedule.workspace);
    await agent.propose({ schedule: schedule.thing, prompt: "[raced] Dig." });
    const first = await r.asked("│ [raced] Dig.");
    await schedule.held((held, ctx) => held.change({ version: 0, draft: { trigger: HOURLY, prompt: "[raced] Rake." } }, ctx));
    await r.answer(first, CHANGE);
    const second = await r.asked("your yes was not used");
    assert.ok(textOf(second).includes("┆ [raced] Rake.") && textOf(second).endsWith("│ [raced] Dig."));
    assert.equal((await schedule.definition()).prompt, "[raced] Rake.");
    await r.place(schedule.workspace, (place, ctx) => place.renameThing({ thing: schedule.thing, name: "Renamed" }, ctx));
    await r.answer(second, CHANGE);
    const third = await r.asked("Change the schedule “Renamed”?");
    assert.equal((await schedule.definition()).prompt, "[raced] Rake.");
    await r.answer(third, CHANGE);
    await told(agent, /yes/);
    assert.deepEqual([(await schedule.definition()).prompt, await nameOf(schedule)], ["[raced] Dig.", "Renamed"]);
  });

  it("is asked anew when somebody switched the schedule on meanwhile: it was said to stay paused", async () => {
    const schedule = await paused("switched");
    const agent = await r.agent(schedule.workspace);
    await agent.propose({ schedule: schedule.thing, prompt: "[switched] Dig." });
    const first = await r.asked("│ [switched] Dig.");
    await schedule.held((held, ctx) => held.setStatus({ status: "active" }, ctx));
    await r.answer(first, CHANGE);
    const second = await r.asked("your yes was not used");
    assert.match(textOf(second), /^Change the schedule “switched”\?\n/);
    assert.match(textOf(second), /│ \[switched\] Dig\.$/);
    assert.doesNotMatch(textOf(second), /stays paused/);
    assert.equal((await schedule.definition()).prompt, "[switched] Go.");
    // Put away meanwhile, there is nothing left to ask.
    await schedule.held((held, ctx) => held.setStatus({ status: "archived" }, ctx));
    await r.answer(second, CHANGE);
    await told(agent, /no\. Not done: the schedule was archived meanwhile/);
  });

  it("makes no schedule where the proposal was for a new one, and none of another's", async () => {
    const schedule = await paused("overwritten");
    const agent = await r.agent(schedule.workspace);
    const { proposal } = await agent.propose({ name: "Brand new", trigger: daily, prompt: "Something else." });
    const question = await r.asked("New schedule: “Brand new”?\n");
    await assert.rejects(schedule.held((held, ctx) => held.accept({ proposal }, ctx)));
    assert.deepEqual([(await schedule.definition()).prompt, (await madeIn(schedule.workspace)).length], ["[overwritten] Go.", 1]);
    await r.answer(question, "No");
  });

  it("comes to nothing once the schedule is gone", async () => {
    const schedule = await paused("going");
    const agent = await r.agent(schedule.workspace);
    await agent.propose({ schedule: schedule.thing, prompt: "Dig." });
    const question = await r.asked("│ Dig.");
    await r.place(schedule.workspace, (place, ctx) => place.removeThing({ thing: schedule.thing }, ctx));
    await eventually("its end", async () => (await madeIn(schedule.workspace)).length === 0);
    await r.answer(question, CHANGE);
    await told(agent, /no\. Not done: the schedule is gone/);
  });

  it("acts for whoever said yes", async () => {
    const schedule = await paused("whose");
    const ben = await person(r.server, { name: "Ben", in: [schedule.workspace as never] }, context);
    const agent = await r.agent(schedule.workspace);
    await agent.propose({ schedule: schedule.thing, prompt: "[whose] Dig." });
    // An Editor of the project decides about each schedule in it.
    await r.answer(await r.asked("[whose] Dig.", ben), CHANGE, ben);
    await told(agent, /Ben said yes/);
    assert.equal((await madeIn(schedule.workspace))[0].person, ben.person);
  });
});

describe("a yes cut off in the middle", () => {
  it("makes one schedule when the make failed after it was written down", async () => {
    const project = await r.project();
    const agent = await r.agent(project);
    const { proposal } = await agent.propose({ name: "Cut off", trigger: daily, prompt: "Look." });
    await r.asked("New schedule: “Cut off”?\n");
    // As the make's own step leaves it before Roam's commit, and as Roam then clears up.
    const thing = "01a2a574-0000-768f-acdd-000000000000";
    await r.store((store, ctx) => store.take({ proposal, schedule: thing, person: r.ann.person, now: null }, ctx));
    assert.equal((await madeIn(project)).length, 1);
    await r.store((store, ctx) => store.forget({ schedule: thing }, ctx));
    assert.deepEqual(await madeIn(project), []);
    await r.answer(await r.asked("New schedule: “Cut off”?\n"), YES);
    await told(agent, /yes/);
    assert.equal((await madeIn(project)).length, 1);
    // The same proposal's yes is used up.
    await assert.rejects(r.as(r.ann, async (ctx) => (await ctx.get(Workspace, { workspace: project as never })).makeThing!({ kind: ScheduleKind.name, name: "Twice", input: { proposal } }, ctx)));
    assert.equal((await madeIn(project)).length, 1);
  });
});

