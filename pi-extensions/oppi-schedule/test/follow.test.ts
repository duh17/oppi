// A run on its way: working, waiting for a person, at its limit, and with subagents.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { idOf, type PiRoamPrincipal, Request, SessionRequests, ThingsList, until, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import { AgentKind } from "@earendil-works/pi-roam/v1/sessions";
import { type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/pi-roam/v1";
import { Clock } from "../clock.ts";
import type { Run } from "../contract.ts";
import { type Line, restOf, talkOf } from "../session.ts";
import { ANSWER_COST, ask } from "./model.ts";
import { eventually, gate, HOUR, MINUTE, roam, type Roam, type Schedule } from "./roam.ts";

const stuck = join(tmpdir(), `oppi-schedule-stuck-${process.pid}`);
let r: Roam;
before(async () => {
  process.env.OPPI_SCHEDULE_TEST_STUCK = stuck;
  r = await roam({ plugins: ["stuck"] });
});
after(async () => {
  rmSync(stuck, { force: true });
  await r?.close();
});

const hour = () => (Math.floor(r.now() / HOUR) + 1) * HOUR;
const pause = (schedule: Schedule) => schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
/** The newest run that was not skipped, once it is in `state`. */
const started = (schedule: Schedule, state: Run["state"]) =>
  eventually(`the run ${state}`, async () => {
    await r.look();
    const run = (await schedule.runs()).find((each) => each.state !== "skipped");
    return run?.state === state && run;
  });
/** That the run stays at work, for longer than it takes to end one that rests, or to stop one. */
const stays = async (schedule: Schedule, ms = 1_500) => {
  for (const end = Date.now() + ms; Date.now() < end; await new Promise((resolve) => setTimeout(resolve, 50))) {
    await r.look();
    assert.equal((await schedule.runs()).find((each) => each.state !== "skipped")?.state, "working");
  }
};
/** Answers the one question open in `session`, as `who`. */
const answer = async (session: string, text: string, who: PagePerson = r.ann) => {
  const [open] = await r.as({ kind: "worker", session } as PiRoamPrincipal, async (ctx) => (await (await ctx.get(SessionRequests, { session: session as never })).page({ closed: false, limit: 1 }, ctx)).rows);
  await r.as(who, async (ctx) => withTicks(await ctx.get(Request, { request: open!.request }), "respond")!.answer({ answer: { text } }, ctx));
};
/** The session workers of this test's Roam, by PID. */
const workers = () => execFileSync("pgrep", ["-P", `${process.pid}`, "-f", "/dist/worker\\.js"], { encoding: "utf8" }).trim().split("\n").map(Number);
/** Until the agent is about to say that it asked: an answer that comes before is a part of the turn it asked in. */
const toldToWait = (key: string) => eventually("its turn after asking", () => r.model.of(key).length === 2);
const spawn = (key: string) => `return await tools.pi__subagents__tools__spawn({ name: "helper", task: "[${key}] Read the rest." })`;

describe("the run before", () => {
  it("still works: the next is skipped as busy", async () => {
    const held = gate();
    r.model.plan("slow", { say: "Read it all.", until: held.until });
    const schedule = await r.schedule("slow");
    const due = hour();
    await r.at(due);
    await started(schedule, "working");
    await r.at(due + HOUR);
    const skipped = await schedule.run("skipped");
    assert.deepEqual([skipped.at, skipped.reason], [due + HOUR, "busy"]);
    await pause(schedule);
    held.open();
    assert.equal((await started(schedule, "done")).said, "Read it all.");
  });

  it("waits for an answer: the next is skipped as asking, and the answer ends it", async () => {
    r.model.plan("asks", { code: ask("Pick early?") }, { say: "I asked." }, { say: "Picked on Wednesday." });
    const schedule = await r.schedule("asks");
    const due = hour();
    await r.at(due);
    const waiting = await started(schedule, "waiting");
    await r.at(due + HOUR);
    assert.equal((await schedule.run("skipped")).reason, "asking");
    await pause(schedule);
    await toldToWait("asks");
    await answer(waiting.session!, "Yes");
    // Not "I asked.", which was its last word when the question closed.
    assert.equal((await started(schedule, "done")).said, "Picked on Wednesday.");
  });
});

describe("a question", () => {
  it("leaves its session time to wake once it is answered, as a subagent's report does", () => {
    assert.ok(restOf({ untold: true, open: false, subagents: false }) >= 30_000);
    assert.ok(restOf({ untold: false, open: true, subagents: false }) > 0);
    assert.ok(restOf({ untold: false, open: false, subagents: true }) > 0);
    assert.equal(restOf({ untold: false, open: false, subagents: false }), 0);
  });

  it("answered before the agent has said that it asked still counts", async () => {
    const held = gate();
    r.model.plan("early", { code: ask("Dig today?") }, { say: "I asked.", until: held.until }, { say: "Dug." });
    const schedule = await r.schedule("early");
    await r.at(hour());
    const { session } = await started(schedule, "waiting");
    await pause(schedule);
    await toldToWait("early");
    await answer(session!, "Yes");
    held.open();
    assert.equal((await started(schedule, "done")).said, "Dug.");
  });

  it("counts when only somebody else may answer it", async () => {
    const project = await r.project();
    const ben = await person(r.server, { name: "Ben", in: [project as never] }, context);
    r.model.plan("others", { code: ask("Water today?").replace("})", `, to: [${JSON.stringify(ben.person)}] })`) }, { say: "I asked Ben." }, { say: "Watered." });
    const schedule = await r.schedule("others", {}, { project });
    await r.at(hour());
    const { session } = await started(schedule, "waiting");
    await pause(schedule);
    await toldToWait("others");
    await answer(session!, "Yes", ben);
    assert.equal((await started(schedule, "done")).said, "Watered.");
  });

  it("counts when a subagent asks it", async () => {
    r.model.plan("asks-by-helper", { code: spawn("helper-asks") }, { say: "Started a helper." });
    r.model.plan("helper-asks", { code: ask("Prune too?") }, { say: "I asked." });
    const schedule = await r.schedule("asks-by-helper");
    await r.at(hour());
    const { session } = await started(schedule, "waiting");
    await pause(schedule);
    await answer(session!, "No");
    await started(schedule, "working");
  });
});

describe("subagents", () => {
  it("keep a run going after the main agent's answer, and count in its cost", async () => {
    const held = gate();
    r.model.plan("leads", { code: spawn("helps") }, { say: "Started a helper." }, { say: "The helper read it all." });
    r.model.plan("helps", { say: "Read.", until: held.until });
    const schedule = await r.schedule("leads");
    const due = hour();
    await r.at(due);
    const { session } = await started(schedule, "working");
    await eventually("the main agent's rest", async () => {
      const summary = (await r.facts(session))?.summary as { run: string; busy: number; answeredAt: number };
      return summary.run === "idle" && summary.busy === 1 && summary.answeredAt > 0;
    });
    await stays(schedule);
    await r.at(due + HOUR);
    assert.equal((await schedule.run("skipped")).reason, "busy");
    await pause(schedule);
    held.open();
    const run = await started(schedule, "done");
    assert.equal(run.said, "The helper read it all.");
    // Three answers of the main agent, one of the helper.
    assert.equal(run.cost?.toFixed(6), (4 * ANSWER_COST).toFixed(6));
  });
});

describe("a subagent that was put away", () => {
  it("counts in the cost all the same", async () => {
    r.model.plan("sends-one", { code: spawn("sent-once").replace("})", ", once: true })") }, { say: "It is read." });
    r.model.plan("sent-once", { say: "Read." });
    const schedule = await r.schedule("sends-one");
    await r.at(hour());
    const run = await started(schedule, "done");
    await pause(schedule);
    assert.equal(run.cost?.toFixed(6), (3 * ANSWER_COST).toFixed(6));
  });
});

describe("the time limit", () => {
  it("stops the main agent and its subagents", async () => {
    const held = gate();
    r.model.plan("endless", { code: spawn("endless-helper") }, { say: "Never said.", until: held.until });
    r.model.plan("endless-helper", { say: "Never said.", until: held.until });
    const schedule = await r.schedule("endless", { limitMs: (10 * MINUTE) as never });
    const due = hour();
    await r.at(due);
    const { session } = await started(schedule, "working");
    await eventually("both at work", async () => ((await r.facts(session))?.summary as { busy: number }).busy === 2);
    await r.at(due + 10 * MINUTE);
    await r.look();
    assert.equal((await schedule.runs())[0]!.state, "working");
    await r.at(due + 10 * MINUTE + 1);
    const run = await started(schedule, "failed");
    assert.equal(run.reason, "limit");
    await eventually("both at rest", async () => ((await r.facts(session))?.summary as { busy: number }).busy === 0);
    held.open();
    await pause(schedule);
  });

  it("does not count the time a person takes to answer", async () => {
    const held = gate();
    r.model.plan("patient", { code: ask("Which row?") }, { say: "I asked." }, { say: "Never said.", until: held.until });
    const schedule = await r.schedule("patient", { limitMs: (10 * MINUTE) as never });
    const due = hour();
    await r.at(due);
    const { session } = await started(schedule, "waiting");
    await pause(schedule);
    await r.at(due + 3 * HOUR);
    await r.look();
    await answer(session!, "Row 2");
    await started(schedule, "working");
    await r.at(due + 3 * HOUR + 9 * MINUTE);
    await stays(schedule);
    await r.at(due + 3 * HOUR + 11 * MINUTE);
    assert.equal((await started(schedule, "failed")).reason, "limit");
    held.open();
  });

  it("does not count the time this computer slept", async (t) => {
    const held = gate();
    r.model.plan("sleeper", { say: "Never said.", until: held.until });
    const schedule = await r.schedule("sleeper", { limitMs: (10 * MINUTE) as never });
    const due = hour();
    await r.at(due);
    await started(schedule, "working");
    await pause(schedule);
    // From here the test's clock goes with this computer's. A sleep is every clock three hours on at once.
    writeFileSync(join(r.data, "clock.json"), JSON.stringify({ ahead: due - Date.now() }));
    await eventually("the clock going", () => r.server.host.usableRegistry(Clock)!.value() > due);
    const { now } = Date;
    t.mock.method(Date, "now", () => now() + 3 * HOUR);
    await eventually("the sleep noticed", async () => (await r.store<any[]>((store, ctx) => store.open({}, ctx))).some(({ schedule: of, countsFrom }) => of === schedule.thing && countsFrom > due + 2 * HOUR));
    await r.at(due + 3 * HOUR + 9 * MINUTE);
    await stays(schedule);
    await r.at(due + 3 * HOUR + 14 * MINUTE);
    assert.equal((await started(schedule, "failed")).reason, "limit");
    held.open();
  });

  it("ends a start that hangs, and leaves no session behind", async () => {
    const schedule = await r.schedule("hangs", { limitMs: (10 * MINUTE) as never });
    writeFileSync(stuck, "");
    const due = hour();
    await r.at(due);
    await eventually("its session", async () => (await schedule.runs())[0]?.session !== null);
    assert.equal((await schedule.runs())[0]!.state, "starting");
    await r.at(due + 11 * MINUTE);
    const run = await started(schedule, "failed");
    assert.deepEqual([run.reason, run.session, await schedule.sessions()], ["limit", null, []]);
    assert.ok(existsSync(stuck));
    rmSync(stuck);
    await pause(schedule);
    assert.equal(r.model.of("hangs").length, 0);
  });
});

/** The conversation of the one subagent in `session`. */
const helperIn = (session: WorkspaceId) =>
  r.as(undefined, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: session, kind: AgentKind.name, from: "" });
    const { rows } = await until(list, (now) => now.rows.length > 0, ctx);
    const agent = await ctx.get(AgentKind.contract, { workspace: session, thing: idOf(AgentKind, rows[0]!)! });
    return (await until(agent.subagents, (now) => now.rows.length > 0, ctx)).rows[0]!.conversation;
  });
const summaryOf = async (session: string | null) => (await r.facts(session))?.summary as { busy: number; answeredAt: number };

describe("a person who writes in a run's session", () => {
  it("ends the run with its own last answer, and their work goes on past the limit", async () => {
    const [own, theirs] = [gate(), gate()];
    r.model.plan("shared", { say: "Read it all.", until: own.until }, { say: "Never said.", until: theirs.until });
    const schedule = await r.schedule("shared", { limitMs: (10 * MINUTE) as never });
    await r.at(hour());
    const { session } = await started(schedule, "working");
    await pause(schedule);
    await eventually("the agent at work", () => r.model.of("shared").length > 0);
    await r.write(session, "Now prune the pears.");
    own.open();
    await eventually("their turn", () => r.model.of("shared").length === 2);
    await r.at(r.now() + 11 * MINUTE);
    const run = await started(schedule, "done");
    assert.deepEqual([run.reason, run.said], ["none", "Read it all."]);
    assert.equal((await summaryOf(session)).busy, 1);
    theirs.open();
  });

  it("to a subagent, has that work left alone at the limit", async () => {
    const [own, theirs] = [gate(), gate()];
    r.model.plan("shared-lead", { code: spawn("shared-helper") }, { say: "Started a helper." }, { say: "The helper read it." });
    r.model.plan("shared-helper", { say: "Read.", until: own.until }, { say: "Never said.", until: theirs.until });
    const schedule = await r.schedule("shared-lead", { limitMs: (10 * MINUTE) as never });
    await r.at(hour());
    const { session } = await started(schedule, "working");
    await pause(schedule);
    await eventually("the helper at work", () => r.model.of("shared-helper").length > 0);
    const conversation = await helperIn(session!);
    await r.write(session, "And the hedge.", { conversation });
    own.open();
    await eventually("their turn", () => r.model.of("shared-helper").length === 2);
    await eventually("the report", () => r.model.of("shared-lead").length === 3);
    await r.at(r.now() + 11 * MINUTE);
    assert.equal((await started(schedule, "done")).said, "The helper read it.");
    assert.equal((await summaryOf(session)).busy, 1);
    theirs.open();
  });

  it("in the middle of the schedule's turn, leaves it stopped at its limit, and not done", async () => {
    const [asked, never] = [gate(), gate()];
    r.model.plan("joined", { code: "return 1", until: asked.until }, { say: "Never said.", until: never.until });
    const schedule = await r.schedule("joined", { limitMs: (10 * MINUTE) as never });
    await r.at(hour());
    const { session } = await started(schedule, "working");
    await pause(schedule);
    await eventually("the agent at work", () => r.model.of("joined").length > 0);
    await r.write(session, "How is it going?", { whenBusy: "steer" });
    asked.open();
    await eventually("her words heard", () => r.model.of("joined").at(-1)!.messages.some((message) => message.includes("How is it going?")));
    await r.at(r.now() + 11 * MINUTE);
    const run = await started(schedule, "failed");
    assert.equal(run.reason, "limit");
    await eventually("its rest", async () => (await summaryOf(session)).busy === 0);
  });

  it("to a subagent, leaves the main agent's own work stopped at the limit, and not done", async () => {
    const [own, theirs, never] = [gate(), gate(), gate()];
    r.model.plan("half-lead", { code: spawn("half-helper") }, { say: "Started a helper." }, { say: "Never said.", until: never.until });
    r.model.plan("half-helper", { say: "Read.", until: own.until }, { say: "Never said.", until: theirs.until });
    const schedule = await r.schedule("half-lead", { limitMs: (10 * MINUTE) as never });
    await r.at(hour());
    const { session } = await started(schedule, "working");
    await pause(schedule);
    await eventually("the helper at work", () => r.model.of("half-helper").length > 0);
    await r.write(session, "And the hedge.", { conversation: await helperIn(session!) });
    own.open();
    await eventually("both at work", () => r.model.of("half-helper").length === 2 && r.model.of("half-lead").length === 3);
    await r.at(r.now() + 11 * MINUTE);
    assert.equal((await started(schedule, "failed")).reason, "limit");
    // What Ann asked of the helper goes on.
    assert.equal((await summaryOf(session)).busy, 1);
    theirs.open();
  });

  it("in the middle of a turn leaves its answer the schedule's", () => {
    const input = (kind: string): Line => ({ id: 1, data: { author: { kind } }, model: [{ role: "user", content: "x" }] });
    const says = (text: string, stopReason = "stop"): Line => ({ id: 1, model: [{ role: "assistant", stopReason, content: [{ type: "text", text }] }] });
    const chat: Line = { id: 1, data: { author: { kind: "person" } } };
    assert.deepEqual(talkOf([input("plugin"), says("Looking.", "toolUse"), input("person"), says("Both done.")]), { said: "Both done.", theirs: false, open: false, answered: true, now: "own" });
    assert.deepEqual(talkOf([input("plugin"), says("Done."), chat, input("person"), says("Theirs.")]), { said: "Done.", theirs: true, open: false, answered: true, now: "theirs" });
    assert.deepEqual(talkOf([says("Looking.", "toolUse"), input("person")], true), { said: "", theirs: false, open: true, answered: false, now: "own" });
    // Before the schedule's own message came: its answer is still to come.
    assert.deepEqual(talkOf([input("person"), says("Hello."), input("plugin")]), { said: "Hello.", theirs: false, open: true, answered: false, now: "own" });
  });
});

describe("an answer without a word", () => {
  for (const [key, how, steps] of [
    ["silent", "at once", [{ say: "" }]],
    ["silent-work", "after its work", [{ code: "return 1;" }, { say: "" }]],
  ] as const)
    it(`ends the run, ${how}, and the next one starts`, async () => {
      r.model.plan(key, ...steps);
      const schedule = await r.schedule(key);
      const due = hour();
      await r.at(due);
      const run = await started(schedule, "done");
      assert.deepEqual([run.said, run.reason], ["", "none"]);
      await r.at(due + HOUR);
      const next = await eventually("the next run", async () => (await r.look(), (await schedule.runs()).find((each) => each.at === due + HOUR && each.state !== "due" && each.state !== "starting")));
      assert.notEqual(next.state, "skipped");
      await pause(schedule);
    });
});

describe("what happens at the limit", () => {
  it("is read first: a run that finished while nobody looked is done", async () => {
    const held = gate();
    r.model.plan("unseen", { say: "Just in time.", until: held.until });
    const schedule = await r.schedule("unseen", { limitMs: (10 * MINUTE) as never });
    await r.at(hour());
    const { session } = await started(schedule, "working");
    await pause(schedule);
    await eventually("the agent at work", () => r.model.of("unseen").length > 0);
    held.open();
    await eventually("its answer", async () => (await summaryOf(session)).busy === 0);
    await r.at(r.now() + 11 * MINUTE);
    const run = await eventually("its end", async () => (await schedule.runs()).find(({ state }) => state === "done" || state === "failed"));
    assert.deepEqual([run.state, run.said], ["done", "Just in time."]);
  });

  it("is tried again when the stop hangs, and the run hasn't ended before its agent rests", async () => {
    r.model.plan("frozen", { say: "Never said.", until: gate().until });
    const schedule = await r.schedule("frozen", { limitMs: (10 * MINUTE) as never });
    const before = new Set(workers());
    await r.at(hour());
    const { session } = await started(schedule, "working");
    await pause(schedule);
    await eventually("the agent at work", () => r.model.of("frozen").length > 0);
    const own = workers().filter((pid) => !before.has(pid));
    assert.ok(own.length > 0);
    for (const pid of own) process.kill(pid, "SIGSTOP");
    try {
      await r.at(r.now() + 11 * MINUTE);
      // Longer than a stop, and the look before it, may take.
      await new Promise((resolve) => setTimeout(resolve, 32_000));
      assert.equal((await schedule.runs())[0]!.state, "working");
    } finally {
      for (const pid of own) process.kill(pid, "SIGCONT");
    }
    assert.equal((await started(schedule, "failed")).reason, "limit");
    assert.equal((await summaryOf(session)).busy, 0);
  });

  it("ends the run ten minutes later when its session never answers again: that is asked about, and the schedule goes on", async (t) => {
    const reported = t.mock.method(console, "error", () => {});
    r.model.plan("dead", { say: "Never said.", until: gate().until });
    const schedule = await r.schedule("dead", { limitMs: (10 * MINUTE) as never });
    const before = new Set(workers());
    const due = hour();
    await r.at(due);
    await started(schedule, "working");
    await eventually("the agent at work", () => r.model.of("dead").length > 0);
    // Its worker dies, and none can start again.
    writeFileSync(stuck, "");
    for (const pid of workers().filter((each) => !before.has(each))) process.kill(pid, "SIGKILL");
    await r.at(due + 19 * MINUTE);
    // Longer than two tries take.
    await new Promise((resolve) => setTimeout(resolve, 45_000));
    assert.equal((await schedule.runs())[0]!.state, "working");
    assert.equal(reported.mock.calls.filter(({ arguments: words }) => words.join(" ").includes("stopping a run")).length, 1);
    await r.at(due + 21 * MINUTE);
    await new Promise((resolve) => setTimeout(resolve, 30_000));
    const run = await started(schedule, "failed");
    assert.equal(run.reason, "limit");
    rmSync(stuck);
    await r.answer(await r.asked("The schedule “dead” "), "Leave it");
    r.model.plan("dead", { say: "Alive." });
    await r.at(due + HOUR);
    assert.equal((await started(schedule, "done")).said, "Alive.");
    await pause(schedule);
  });

  it("does not count the time Roam was off", async () => {
    const held = gate();
    r.model.plan("off", { say: "Never said.", until: held.until });
    const schedule = await r.schedule("off", { limitMs: (10 * MINUTE) as never });
    await r.at(hour());
    await started(schedule, "working");
    await pause(schedule);
    await eventually("the agent at work", () => r.model.of("off").length > 0);
    await r.restart(r.now() + 3 * HOUR);
    await r.at(r.now() + 9 * MINUTE);
    // Its worker has to start before it could be stopped.
    await stays(schedule, 8_000);
    await r.at(r.now() + 2 * MINUTE);
    assert.equal((await started(schedule, "failed")).reason, "limit");
    held.open();
  });
});

describe("a run that fails", () => {
  it("says so in Roam's words, with what it cost unknown", async () => {
    r.model.plan("breaks", { fail: "Overloaded" });
    const schedule = await r.schedule("breaks");
    await r.at(hour());
    const run = await started(schedule, "failed");
    assert.deepEqual([run.reason, run.said, run.cost], ["failed", "The model's answer failed", null]);
    await pause(schedule);
  });
});
