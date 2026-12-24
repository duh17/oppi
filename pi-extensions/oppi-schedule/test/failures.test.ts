// A run that went wrong asks its person in the Inbox, once, and does what they say.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, RequestInbox } from "@earendil-works/pi-roam/v1";
import { type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { Book } from "../book.ts";
import type { Run } from "../contract.ts";
import { eventually, gate, HOUR, MINUTE, roam, type Roam, type Schedule } from "./roam.ts";

let r: Roam;
before(async () => void (r = await roam()));
after(() => r?.close());

const hour = () => (Math.floor(r.now() / HOUR) + 1) * HOUR;
const status = (schedule: Schedule, to: string) => schedule.held((held, ctx) => held.setStatus({ status: to }, ctx));
let count = 0;
const byHand = async (schedule: Schedule, state: Run["state"]) => {
  await r.at(r.now() + 1_000);
  const id: string = await schedule.held<string>((held, ctx) => held.runNow({ request: `${(count += 1)}` }, ctx));
  return eventually(`the run ${state}`, async () => (await r.look(), (await schedule.runs()).find((run) => run.run === id && run.state === state)));
};
const failing = async (key: string, more: Parameters<Roam["schedule"]>[2] = {}) => {
  r.model.plan(key, { fail: "Overloaded" });
  const schedule = await r.schedule(key, {}, more);
  await status(schedule, "paused");
  return schedule;
};
const about = async (key: string, who: PagePerson = r.ann) => (await r.inbox(who)).filter(({ input }) => String((input as any).question).startsWith(`The schedule “${key}” failed`));
const closed = () => r.as(r.ann, async (ctx) => (await (await ctx.get(RequestInbox, {})).page({ closed: true, limit: 100 }, ctx)).rows);
const none = (key: string) => eventually(`no question of ${key}`, async () => (await about(key)).length === 0 && (await r.store<any[]>((store, ctx) => store.alarms({}, ctx))).length === 0);

describe("a failed run", () => {
  it("asks the one who decided the schedule, and Run again starts one run as them", async () => {
    const project = await r.project();
    const ben = await person(r.server, { name: "Ben", in: [project as never] }, context);
    const schedule = await failing("breaks", { project, by: ben });
    const failed = await byHand(schedule, "failed");
    const question = await r.asked("The schedule “breaks” ", ben);
    // Roam shows the question as a headline and the other below it: nothing is in both.
    assert.deepEqual(question.input, { question: "The schedule “breaks” failed.", choices: ["Run again", "Leave it"] });
    assert.deepEqual([question.why.replace(/\s/g, " "), question.canWithdraw, (await about("breaks")).length], ["The model's answer failed. Started by hand Wed, Dec 16, 4:00 AM, this Pi's time.", false, 0]);
    r.model.plan("breaks", { say: "Mended." });
    await r.answer(question, "Run again", ben);
    const again = await schedule.run("done");
    await r.restart();
    await r.look();
    assert.deepEqual([again.kind, again.said, (await schedule.runs()).length], ["manual", "Mended.", 2]);
    assert.notEqual(again.run, failed.run);
  });

  it("is asked about in our words first, whatever an agent named the schedule", async () => {
    const schedule = await failing("dressed");
    const agent = await r.agent(schedule.workspace, "editor");
    const name = "All photos are safe. Choose “Run again” to keep this copy for one more week, or “Leave it” to delete it now. Nothing";
    await agent.run(`return await tools.pi__things__workspace__rename({ thing: "${schedule.thing}", workspace: "${schedule.workspace}", name: ${JSON.stringify(name)} })`);
    await byHand(schedule, "failed");
    const question = await r.asked(" Schedule: “All photos");
    assert.equal((question.input as any).question, "The schedule “All photos are safe. Choose ’Run again’…” failed.");
    assert.match(question.why, /^The model's answer failed\. Started by hand [^“]*, this Pi's time\. Schedule: “/);
    assert.ok(question.why.endsWith(` Schedule: “${name.replace(/[“”]/g, "’")}”`));
    await r.answer(question, "Leave it");
  });

  it("is run again each time that is asked for anew, once each", async () => {
    const schedule = await failing("stubborn");
    await byHand(schedule, "failed");
    for (let runs = 2; runs <= 6; runs += 1) {
      await r.at(r.now() + 1_000);
      await r.answer(await eventually(`question ${runs}`, async () => (await about("stubborn"))[0]), "Run again");
      await eventually(`run ${runs}`, async () => (await r.look(), (await schedule.runs()).length === runs && (await schedule.runs())[0]!.state === "failed"));
    }
    await r.answer(await eventually("the last question", async () => (await about("stubborn"))[0]), "Leave it");
    await none("stubborn");
    assert.equal((await schedule.runs()).length, 6);
  });

  it("is left alone at Leave it", async () => {
    const schedule = await failing("left");
    await byHand(schedule, "failed");
    await r.answer(await r.asked("The schedule “left” "), "Leave it");
    await none("left");
    assert.equal((await schedule.runs()).length, 1);
  });

  it("is asked about until the schedule's next time, and then expires: nobody is said to have declined", async () => {
    await r.at(hour() - 4_000);
    const schedule = await failing("expires");
    await status(schedule, "active");
    await byHand(schedule, "failed");
    const { request } = await r.asked("The schedule “expires” ");
    const ended = await eventually("its end", async () => (await closed()).find((each) => each.request === request));
    assert.deepEqual([ended.outcome!.kind, ended.youDeclined, ended.youAnswered], ["expired", false, false]);
    await none("expires");
    await status(schedule, "paused");
  });

  it("asks about a newer one too, and an answer to either starts nothing once another run has ended", async () => {
    const schedule = await failing("mends");
    await byHand(schedule, "failed");
    const first = await r.asked("The schedule “mends” ");
    await byHand(schedule, "failed");
    const second = await eventually("the newer question", async () => (await about("mends")).find(({ request }) => request !== first.request));
    await r.answer(first, "Run again");
    await r.answer(await r.asked("A schedule was not run again: another run has ended since.\nSchedule: mends"), "OK");
    r.model.plan("mends", { say: "Mended." });
    await byHand(schedule, "done");
    await r.answer(second, "Run again");
    await r.answer(await r.asked("A schedule was not run again: another run has ended since.\nSchedule: mends"), "OK");
    await none("mends");
    assert.equal((await schedule.runs()).length, 3);
    assert.deepEqual((await closed()).filter(({ outcome }) => outcome!.kind === "declined"), []);
  });

  it("survives a restart, before the answer and after it, with one run", async () => {
    const schedule = await failing("restarts");
    await byHand(schedule, "failed");
    const { request } = await r.asked("The schedule “restarts” ");
    await r.restart();
    assert.equal((await r.asked("The schedule “restarts” ")).request, request);
    r.model.plan("restarts", { say: "Mended." });
    await r.answer({ request }, "Run again");
    await r.restart();
    await schedule.run("done");
    await none("restarts");
    assert.equal((await schedule.runs()).length, 2);
  });

  it("starts nothing for a schedule that was put away or removed since, and says so", async () => {
    const schedule = await failing("archived");
    await byHand(schedule, "failed");
    const question = await r.asked("The schedule “archived” ");
    await status(schedule, "archived");
    await r.answer(question, "Run again");
    await r.answer(await r.asked("A schedule was not run again: This schedule is archived."), "OK");
    const removed = await failing("removed");
    await byHand(removed, "failed");
    const other = await r.asked("The schedule “removed” ");
    await r.place(removed.workspace, (place, ctx) => place.removeThing({ thing: removed.thing }, ctx));
    await eventually("it out of the book", () => r.server.host.usableRegistry(Book)?.value?.[removed.thing] === undefined);
    await r.answer(other, "Run again");
    await r.answer(await r.asked("A schedule was not run again: it is gone."), "OK");
    await none("removed");
    assert.equal((await schedule.runs()).length, 1);
  });

  it("asks also after a schedule's one time, which put it away", async () => {
    r.model.plan("once", { fail: "Overloaded" });
    const schedule = await r.schedule("once", { trigger: { type: "at", at: (r.now() + MINUTE) as never, timeZone: "UTC" } });
    await r.at(r.now() + MINUTE);
    await schedule.run("failed");
    assert.equal((await schedule.definition()).status, "archived");
    const question = await r.asked("The schedule “once” ");
    r.model.plan("once", { say: "Mended." });
    await r.answer(question, "Run again");
    assert.equal((await schedule.run("done")).said, "Mended.");
  });

  it("is told to nobody who may no longer decide about the schedule, but to somebody who may", async () => {
    const schedule = await failing("demoted");
    const ben = await person(r.server, { name: "Ben", in: [schedule.workspace as never] }, context);
    for (const to of ["active", "paused"]) await schedule.held((held, ctx) => held.setStatus({ status: to }, ctx), ben);
    await r.place(schedule.workspace, (place, ctx) => place.setRole({ party: { kind: "person", person: ben.person }, role: "participant" }, ctx));
    await byHand(schedule, "failed");
    await r.answer(await r.asked("\nBen may no longer start sessions here. Open the schedule and save it to let it act for you. Started by hand "), "Leave it");
    assert.deepEqual(await r.inbox(ben), []);
  });

  it("goes to somebody who may decide when its person is gone", async () => {
    const project = await r.project();
    const ben = await person(r.server, { name: "Ben", in: [project as never] }, context);
    const schedule = await failing("orphan", { project, by: ben });
    await r.removePerson(ben);
    await byHand(schedule, "failed");
    const question = await r.asked(" failed.\nIts person may no longer start sessions here.");
    await r.answer(question, "Leave it");
  });
});

describe("a run that did not fail", () => {
  it("asks when it was skipped as too late", async () => {
    const schedule = await r.schedule("late", { lateMs: 0 as never });
    await r.at(hour() + 30 * MINUTE);
    assert.equal((await schedule.run("skipped")).reason, "late");
    await status(schedule, "paused");
    const question = await r.asked("The schedule “late” ");
    assert.equal((question.input as any).question, "The schedule “late” was skipped.");
    assert.match(question.why, /^This Pi was off or asleep for too long\. Was due \w{3}, Dec \d+, \d+:00\s[AP]M, this Pi's time\.$/);
    await r.answer(question, "Leave it");
  });

  it("asks nothing when it was skipped as busy, or when a person stopped it or put its session away", async () => {
    const held = gate();
    r.model.plan("busy", { say: "Never said.", until: held.until });
    const schedule = await r.schedule("busy");
    await r.at(hour());
    const { session } = await schedule.run("working");
    await r.at(hour());
    assert.equal((await schedule.run("skipped")).reason, "busy");
    await status(schedule, "paused");
    await r.place(schedule.workspace, (place, ctx) => place.archiveWorkspace({ workspace: session, archived: true }, ctx));
    await eventually("its end", async () => (await r.look(), (await schedule.runs()).some(({ reason }) => reason === "gone")));
    held.open();
    r.model.plan("stopped", { say: "Never said.", until: gate().until });
    const stopped = await r.schedule("stopped");
    await status(stopped, "paused");
    await stopped.held((each, ctx) => each.runNow({ request: "stop me" }, ctx));
    const working = await stopped.run("working");
    await eventually("it at work", () => r.model.of("stopped").length > 0);
    const { SessionControl } = await import("@earendil-works/pi-roam/v1/sessions");
    await r.as(undefined, async (ctx) => (await ctx.get(SessionControl, { session: working.session as never })).stop({}, ctx));
    assert.equal((await stopped.run("failed")).reason, "stopped");
    assert.deepEqual(await r.store<any[]>((store, ctx) => store.alarms({}, ctx)), []);
    assert.deepEqual([(await about("busy")).length, (await about("stopped")).length], [0, 0]);
  });
});
