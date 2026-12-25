// A run with nothing to report, what a run cost, and what the phone is told of both.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/pi-roam/v1";
import { type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { Reason, type Run } from "../contract.ts";
import { messages, whyOf } from "../messages.ts";
import { costOf } from "../session.ts";
import { ANSWER_COST } from "./model.ts";
import { Routes } from "./plugins/phone/server.ts";
import { eventually, gate, HOUR, HOURLY, MINUTE, roam, type Roam, type Schedule, START } from "./roam.ts";

let r: Roam;
before(async () => void (r = await roam({ plugins: ["phone"] })));
after(() => r?.close());

const QUIET = "No frost.\n\nNothing to report";
let count = 0;
/** Runs `schedule` by hand, a minute later; answers the run once it ended. */
const run = async (schedule: Schedule): Promise<Run> => {
  await r.at(r.now() + 1_000);
  const id: string = await schedule.held<string>((held, ctx) => held.runNow({ request: `${(count += 1)}` }, ctx));
  return eventually("its end", async () => {
    await r.look();
    const found = await ofId(schedule, id);
    return ["done", "failed"].includes(found.state) && found;
  });
};
const ofId = async (schedule: Schedule, id: string) => (await schedule.runs()).find((each) => each.run === id)!;
const open = async ({ session }: Run) => (await r.facts(session)) !== undefined;
const becomes = (schedule: Schedule, { run: id }: Run, chat: Run["chat"]) => eventually(`it ${chat}`, async () => (await r.look(), (await ofId(schedule, id)).chat === chat));
const quietOne = async (key: string) => {
  r.model.plan(key, { say: QUIET });
  const schedule = await r.schedule(key);
  await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
  return schedule;
};
/** What the phone gets of a route, as Ann unless somebody else asks. */
const phone = (route: string, params: Record<string, string> = {}, query = "", who = r.ann) =>
  r.as(who, (ctx) => r.server.host.usableRegistry(Routes)!.value.routes[route]({ params, query: new URLSearchParams(query), json: async () => ({}) }, ctx)) as Promise<any>;
const onCalendar = async ({ run: id }: Run, who = r.ann) =>
  (await phone("GET /schedules/calendar", {}, `from=${START}&to=${START + 30 * 24 * HOUR}`, who)).entries.find((entry: any) => entry.run?.id === id).run;
const onList = async (schedule: Schedule, { run: id }: Run, who = r.ann) => (await phone("GET /schedules/:id/runs", { id: schedule.thing }, "", who)).runs.find((each: any) => each.id === id);
/** The session the phone may open of a run, and the one it may bring back, as the list and the calendar both say. */
const linked = async (schedule: Schedule, run: Run, who = r.ann) => {
  const [listed, shown] = [await onList(schedule, run, who), await onCalendar(run, who)];
  assert.deepEqual([shown.session?.id, shown.archivedSessionId], [listed.sessionId, listed.archivedSessionId]);
  return { open: listed.sessionId, away: listed.archivedSessionId };
};
const reopen = async (schedule: Schedule, { run: id }: Run, who = r.ann) => (await phone("POST /schedules/:id/runs/:run/open", { id: schedule.thing, run: id }, "", who))?.run;

describe("a run with nothing to report", () => {
  it("keeps its session until the next run has ended, then puts it away; the phone links to it until then", async () => {
    const schedule = await quietOne("frost");
    const first = await run(schedule);
    assert.deepEqual([first.chat, first.said, await open(first)], ["open", "No frost.", true]);
    assert.deepEqual([(await onList(schedule, first)).sessionId, (await onCalendar(first)).session.id], [first.session, first.session]);

    const held = gate();
    r.model.plan("frost", { say: QUIET, until: held.until });
    await r.at(r.now() + 1_000);
    await schedule.held((each, ctx) => each.runNow({ request: "next" }, ctx));
    await schedule.run("working");
    await r.look();
    // The next one works: not yet.
    assert.deepEqual([(await ofId(schedule, first.run)).chat, await open(first)], ["open", true]);
    held.open();
    const second = await schedule.run("done");
    await becomes(schedule, first, "away");
    assert.deepEqual([await open(first), await open(second), second.chat], [false, true, "open"]);
    assert.deepEqual([(await onList(schedule, first)).sessionId, (await onCalendar(first)).session], [undefined, undefined]);
  });

  it("is put away after a failed run too, but not after a skipped one", async () => {
    const schedule = await quietOne("after");
    const first = await run(schedule);
    await schedule.held((held, ctx) => held.setStatus({ status: "active" }, ctx));
    const at = r.now() + 1;
    await r.store((store, ctx) => store.claim({ schedule: schedule.thing, run: `${schedule.thing}:${at}`, at, late: true }, ctx));
    await r.look();
    await r.look();
    assert.deepEqual([(await ofId(schedule, first.run)).chat, await open(first)], ["open", true]);
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    r.model.plan("after", { fail: "Overloaded" });
    assert.equal((await run(schedule)).state, "failed");
    await becomes(schedule, first, "away");
    assert.equal(await open(first), false);
  });

  it("is never put away once somebody has written in it", async () => {
    const schedule = await quietOne("written");
    const first = await run(schedule);
    // To the people there: the agent doesn't act on it, and Roam's facts of the session stay as they were.
    await r.write(first.session, "Is the fleece out?", { to: "people" });
    await run(schedule);
    await becomes(schedule, first, "kept");
    await run(schedule);
    assert.deepEqual([(await ofId(schedule, first.run)).chat, await open(first)], ["kept", true]);
  });

  it("is never put away when somebody wrote in it before it ended", async () => {
    const schedule = await quietOne("noted");
    const held = gate();
    r.model.plan("noted", { say: QUIET, until: held.until });
    await schedule.held((each, ctx) => each.runNow({ request: "noted" }, ctx));
    const { session, run: id } = await schedule.run("working");
    await eventually("the agent at work", () => r.model.of("noted").length > 0);
    await r.write(session, "Keep this one, I need it.", { to: "people" });
    held.open();
    const first = await schedule.run("done");
    assert.deepEqual([first.run, first.chat], [id, "open"]);
    await run(schedule);
    await becomes(schedule, first, "kept");
    assert.equal(await open(first), true);
  });

  it("is put away after a restart in between", async () => {
    const schedule = await quietOne("restart");
    const first = await run(schedule);
    await r.restart();
    const second = await run(schedule);
    await becomes(schedule, first, "away");
    assert.deepEqual([await open(first), await open(second)], [false, true]);
  });
});

describe("the sessions of older runs", () => {
  const settled = async (schedule: Schedule) => {
    await eventually("none on its way", async () => (await r.look(), (await schedule.runs()).every(({ chat }) => chat !== "leaving")));
    return Object.fromEntries((await schedule.runs()).map(({ run: id, chat }) => [id, chat]));
  };

  it("are put away beyond the newest five, but not one a person wrote in, or whose failure is still asked about", async () => {
    r.model.plan("vents", { fail: "Overloaded" });
    const schedule = await r.schedule("vents");
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const failed = await run(schedule);
    const question = await r.asked("The schedule “vents” ");
    r.model.plan("vents", { say: "All closed." });
    const written = await run(schedule);
    await r.write(written.session, "Thanks.", { to: "people" });
    const plain = [await run(schedule), await run(schedule)];
    const newest: Run[] = [];
    for (let more = 0; more < 5; more += 1) {
      // The fifth newest is there until there are five newer ones.
      const now = await settled(schedule);
      assert.deepEqual(plain.map((each) => now[each.run]), [more > 3 ? "away" : "open", "open"], `${more}`);
      newest.push(await run(schedule));
    }
    const now = await settled(schedule);
    assert.deepEqual([failed, written, ...plain, ...newest].map((each) => now[each.run]), ["open", "kept", "away", "away", "open", "open", "open", "open", "open"]);
    for (const each of [failed, written, ...plain, ...newest]) assert.equal(await open(each), now[each.run] !== "away");
    const [away] = plain;
    assert.equal((await ofId(schedule, away!.run)).said, "All closed.");
    const listed = await onList(schedule, away!);
    assert.deepEqual([listed.status, listed.sessionId, (await onCalendar(away!)).session], ["completed", undefined, undefined]);
    // Once it is answered, the next run lets it go.
    await r.answer(question, "Leave it");
    await eventually("the answer taken", async () => !(await r.store<any[]>((store, ctx) => store.alarms({}, ctx))).some((alarm) => alarm.run === failed.run));
    await run(schedule);
    assert.equal((await settled(schedule))[failed.run], "away");
  });

  it("stay while a proposal made there waits, and leave once its agent knows the answer", async () => {
    const proposal = { name: "Mulch", trigger: HOURLY, prompt: "Mulch the beds." };
    r.model.plan("proposes", { code: `return await tools.oppi__schedule__schedule__propose(${JSON.stringify(proposal)})` }, { say: QUIET });
    const schedule = await r.schedule("proposes");
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const first = await run(schedule);
    const question = await r.asked("New schedule: “Mulch”?\n");
    r.model.plan("proposes", { say: QUIET });
    await run(schedule);
    assert.deepEqual([(await settled(schedule))[first.run], await open(first)], ["open", true]);
    await r.answer(question, "No");
    await eventually("the agent told", async () => r.model.of("proposes").some(({ messages: said }) => said.some((each) => each.includes("Your proposal"))) && (await r.store<any[]>((store, ctx) => store.untold({}, ctx))).length === 0);
    await eventually("its rest", async () => ((await r.facts(first.session))?.summary as { busy: number }).busy === 0);
    await run(schedule);
    assert.equal((await settled(schedule))[first.run], "away");
  });

  it("stay when a person's message still waited there as the limit stopped the run", async () => {
    const never = gate();
    r.model.plan("cut", { say: "Never said.", until: never.until });
    const schedule = await r.schedule("cut", { limitMs: (10 * MINUTE) as never });
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    await schedule.held((held, ctx) => held.runNow({ request: "cut" }, ctx));
    const { session } = await schedule.run("working");
    await eventually("the agent at work", () => r.model.of("cut").length > 0);
    await r.write(session, "Then prune the pears.");
    await r.at(r.now() + 11 * MINUTE);
    const first = await schedule.run("failed");
    assert.equal(first.reason, "limit");
    never.open();
    await r.answer(await r.asked("The schedule “cut” "), "Leave it");
    await eventually("the answer taken", async () => !(await r.store<any[]>((store, ctx) => store.alarms({}, ctx))).some((alarm) => alarm.run === first.run));
    r.model.plan("cut", { say: "All closed." });
    for (let more = 0; more < 6; more += 1) await run(schedule);
    assert.deepEqual([(await settled(schedule))[first.run], await open(first)], ["kept", true]);
  });

  it("are counted without the runs of a clock that was ahead", async () => {
    r.model.plan("ahead", { say: "All closed." });
    const schedule = await r.schedule("ahead");
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const now = r.now();
    await r.at(now + 40 * 24 * HOUR);
    for (let more = 0; more < 5; more += 1) await run(schedule);
    await r.at(now);
    const first = await run(schedule);
    for (let more = 0; more < 4; more += 1) await run(schedule);
    assert.equal((await settled(schedule))[first.run], "open");
    await run(schedule);
    assert.equal((await settled(schedule))[first.run], "away");
  });

  it("come back as whoever asks, with their right to restore, and then stay", async () => {
    r.model.plan("fetched", { say: "All closed." });
    const project = await r.project();
    const ben = await person(r.server, { name: "Ben", in: [project as never] }, context);
    const schedule = await r.schedule("fetched", {}, { project, by: ben });
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const old = await run(schedule);
    for (let more = 0; more < 5; more += 1) await run(schedule);
    assert.equal((await settled(schedule))[old.run], "away");
    // The schedule stays his to change, but not the project's sessions.
    await r.place(project, (place, ctx) => place.setRole({ party: { kind: "person", person: ben.person }, role: "participant" }, ctx));
    const restore = (who?: PagePerson) => schedule.held<string>((held, ctx) => held.restoreChat({ run: old.run }, ctx), who);
    await assert.rejects(restore(ben), /You may not restore sessions in this project/);
    assert.equal(await open(old), false);
    assert.equal(await restore(), old.session);
    assert.equal(await restore(), old.session);
    assert.equal(await open(old), true);
    for (let more = 0; more < 2; more += 1) await run(schedule);
    assert.deepEqual([(await settled(schedule))[old.run], await open(old)], ["kept", true]);
  });

  it("are opened again from the phone, once or twice or at the same moment, and then stay", async () => {
    const schedule = await quietOne("reopened");
    const [first, second] = [await run(schedule), await run(schedule)];
    await run(schedule);
    // Each is put away by itself, in no order.
    await becomes(schedule, first, "away");
    await becomes(schedule, second, "away");
    assert.deepEqual(await linked(schedule, first), { open: undefined, away: first.session });
    const answers = [await reopen(schedule, first), await reopen(schedule, first), ...(await Promise.all([reopen(schedule, second), reopen(schedule, second)]))];
    assert.deepEqual(answers.map(({ id, sessionId, archivedSessionId }) => [id, sessionId, archivedSessionId]), [first, first, second, second].map((each) => [each.run, each.session, undefined]));
    await run(schedule);
    await run(schedule);
    assert.equal((await settled(schedule))[first.run], "kept");
    assert.deepEqual([await open(first), await linked(schedule, first)], [true, { open: first.session, away: undefined }]);
  });

  it("stay once opened from the phone, also when the first try was cut off before it was written down", async () => {
    const schedule = await quietOne("cut-off");
    const old = await run(schedule);
    const archived = (to: boolean) => r.place(schedule.workspace, (place, ctx) => place.archiveWorkspace({ workspace: old.session, archived: to }, ctx));
    await archived(true);
    // All that the first try did.
    await archived(false);
    assert.equal((await reopen(schedule, old)).sessionId, old.session);
    for (let more = 0; more < 2; more += 1) await run(schedule);
    assert.deepEqual([(await settled(schedule))[old.run], await open(old)], ["kept", true]);
  });

  it("are opened from the phone as they are while they are there, by whoever sees the schedule", async () => {
    const schedule = await quietOne("there");
    const only = await run(schedule);
    const eve = await person(r.server, { name: "Eve", in: [schedule.workspace as never], role: "viewer" }, context);
    assert.equal((await reopen(schedule, only, eve)).sessionId, only.session);
    assert.equal((await ofId(schedule, only.run)).chat, "open");
  });

  it("are offered and given on the phone only to who may restore them", async () => {
    const project = await r.project();
    const ben = await person(r.server, { name: "Ben", in: [project as never] }, context);
    const eve = await person(r.server, { name: "Eve", in: [project as never], role: "viewer" }, context);
    r.model.plan("theirs", { say: QUIET });
    const schedule = await r.schedule("theirs", {}, { project, by: ben });
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const old = await run(schedule);
    await run(schedule);
    await becomes(schedule, old, "away");
    assert.equal((await linked(schedule, old, ben)).away, old.session);
    // Still his schedule to change, but not the project's sessions.
    await r.place(project, (place, ctx) => place.setRole({ party: { kind: "person", person: ben.person }, role: "participant" }, ctx));
    for (const who of [ben, eve]) {
      assert.deepEqual(await linked(schedule, old, who), { open: undefined, away: undefined });
      await assert.rejects(reopen(schedule, old, who), { message: "You may not restore sessions in this project." });
    }
    assert.equal(await open(old), false);
    const stranger = await person(r.server, { name: "Finn", in: [await r.project() as never] }, context);
    assert.equal(await reopen(schedule, old, stranger), undefined);
  });

  it("are on the page where they are now: put away by hand too, removed, and for nobody who may not restore them", async () => {
    const project = await r.project();
    const ben = await person(r.server, { name: "Ben", in: [project as never] }, context);
    r.model.plan("where", { say: "Dig." });
    const schedule = await r.schedule("where", {}, { project, by: ben });
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const [away, gone, there] = [await run(schedule), await run(schedule), await run(schedule)];
    const others = await run(await quietOne("others"));
    await r.place(project, async (place, ctx) => {
      await place.archiveWorkspace({ workspace: away.session, archived: true }, ctx);
      await place.removeWorkspace({ workspace: gone.session }, ctx);
    });
    const where = (who = ben) => schedule.held((held, ctx) => held.chats({ runs: [away, gone, there, others].map((each) => each.run) }, ctx), who);
    assert.deepEqual(await where(), { open: [there.run], away: [away.run] });
    // Still his schedule to change, but not the project's sessions.
    await r.place(project, (place, ctx) => place.setRole({ party: { kind: "person", person: ben.person }, role: "participant" }, ctx));
    assert.deepEqual(await where(), { open: [there.run], away: [] });
  });

  it("are offered no more once removed for good, and refused in words", async () => {
    const schedule = await quietOne("removed");
    const [old, there] = [await run(schedule), await run(schedule)];
    await becomes(schedule, old, "away");
    await r.place(schedule.workspace, async (place, ctx) => {
      for (const { session } of [old, there]) await place.removeWorkspace({ workspace: session }, ctx);
    });
    for (const each of [old, there]) {
      assert.deepEqual(await linked(schedule, each), { open: undefined, away: undefined });
      await assert.rejects(reopen(schedule, each), { message: "This session is gone." });
    }
    // Of another schedule, it is none of this one's.
    const other = await quietOne("other");
    const others = await run(other);
    await assert.rejects(reopen(schedule, others), { message: "This session is gone." });
  });

  it("come back from the phone also when a person put them away, or the schedule moved since", async () => {
    const schedule = await quietOne("by-hand");
    const old = await run(schedule);
    const away = () => r.place(schedule.workspace, (place, ctx) => place.archiveWorkspace({ workspace: old.session, archived: true }, ctx));
    await away();
    assert.deepEqual(await linked(schedule, old), { open: undefined, away: old.session });
    assert.equal((await reopen(schedule, old)).sessionId, old.session);
    await away();
    const to = await r.project();
    await r.place(to, (place, ctx) => place.moveThing({ thing: schedule.thing, from: schedule.workspace }, ctx));
    await eventually("its move", async () => (await phone("GET /schedules/:id", { id: schedule.thing })).schedule.action.workspaceId === to);
    assert.equal((await linked(schedule, old)).away, old.session);
    assert.equal((await reopen(schedule, old)).sessionId, old.session);
    assert.equal(await open(old), true);
  });
});

describe("a run that went wrong, on the phone", () => {
  it("is completed with its reason once it has a session, and failed only when it never started", async () => {
    r.model.plan("wrong", { fail: "Overloaded" });
    const schedule = await r.schedule("wrong");
    const failed = await run(schedule);
    const words = "The model's answer failed";
    const { status, error, session } = await onCalendar(failed);
    assert.deepEqual([status, error, session.programStatus.state, session.programStatus.message], ["completed", words, "error", words]);
    const listed = await onList(schedule, failed);
    assert.deepEqual([listed.status, listed.error, listed.sessionId], ["completed", words, failed.session]);

    const at = r.now() + 1;
    const skipped = { run: `${schedule.thing}:${at}` } as Run;
    await r.store((store, ctx) => store.claim({ schedule: schedule.thing, run: skipped.run, at, late: true }, ctx));
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    for (const told of [await onCalendar(skipped), await onList(schedule, skipped)])
      assert.deepEqual([told.status, told.error, told.session, told.sessionId], ["failed", "Skipped: this Pi was off or asleep for too long", undefined, undefined]);
  });
});

describe("a run whose session was put away by hand", () => {
  it("says so in plain words, and is opened from the phone once it is brought back", async () => {
    const held = gate();
    r.model.plan("gone", { say: "Never said.", until: held.until });
    const schedule = await quietOne("gone");
    r.model.plan("gone", { say: "Never said.", until: held.until });
    await schedule.held((each, ctx) => each.runNow({ request: "gone" }, ctx));
    const working = await schedule.run("working");
    await r.place(schedule.workspace, (place, ctx) => place.archiveWorkspace({ workspace: working.session, archived: true }, ctx));
    const gone = await schedule.run("failed");
    held.open();
    assert.equal(gone.reason, "gone");
    const words = "Its session was archived or removed before it ended";
    const listed = await onList(schedule, gone);
    assert.deepEqual([listed.sessionId, listed.archivedSessionId, listed.error, (await onCalendar(gone)).session], [undefined, gone.session, words, undefined]);
    assert.equal((await reopen(schedule, gone)).sessionId, gone.session);
    assert.deepEqual(await linked(schedule, gone), { open: gone.session, away: undefined });
  });
});

describe("why a run went wrong", () => {
  it("says how often one run stood in the way", () => {
    assert.equal(whyOf(messages.in(undefined), { reason: "asking", said: "", count: 3 }), "The run before waits for your answer (3 times)");
  });

  it("is said in words for every reason", () => {
    const words = Reason.anyOf.map(({ const: reason }) => whyOf(messages.in(undefined), { reason: reason as Run["reason"], said: reason === "rights" ? "Ben" : "", count: 1 }));
    assert.deepEqual([words.filter((text) => text === "").length, new Set(words).size], [1, words.length]);
    for (const text of words.filter(Boolean)) assert.match(text, /^[A-Z].* .*/);
  });
});

describe("what a run cost", () => {
  it("is what its transcripts say, and is told to the phone's calendar", async () => {
    r.model.plan("priced", { say: "Two broken links." });
    const schedule = await r.schedule("priced");
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const done = await run(schedule);
    assert.equal(done.cost, ANSWER_COST);
    assert.equal((await onCalendar(done)).session.cost, ANSWER_COST);
  });

  it("stays unknown for a model without a price, and the phone is told none", async () => {
    const [model] = await r.models("unpriced");
    const schedule = await r.schedule("unpriced", { model: model! });
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    const done = await run(schedule);
    assert.deepEqual([done.state, done.cost], ["done", null]);
    assert.equal("cost" in (await onCalendar(done)).session, false);
  });

  it("is unknown as soon as a part of it is", () => {
    const used = (totalTokens: number, total: number) => ({ totalTokens, cost: { total } });
    assert.equal(costOf([used(100, 0.5), used(10, 0.25), used(0, 0)]), 0.75);
    assert.deepEqual([costOf([used(100, 0.5), used(10, 0)]), costOf([used(0, 0)]), costOf([])], [null, null, null]);
  });
});
