// A run at its limit whose session doesn't answer: its worker hangs, or is dead and can't start again.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { eventually, gate, HOUR, MINUTE, roam, type Roam, type Schedule } from "./roam.ts";

const stuck = join(tmpdir(), `oppi-schedule-stuck-${process.pid}`);
/** How long a session gets to answer here, for the plugin's ten seconds: these tests wait for that time again and again. */
const ANSWER_MS = 2_000;
let r: Roam;
before(async () => {
  process.env.OPPI_SCHEDULE_TEST_STUCK = stuck;
  r = await roam({
    plugins: ["stuck"],
    edit: (plugin) => {
      const file = join(plugin, "runner.ts");
      const [start, end, ...more] = readFileSync(file, "utf8").split("const ANSWER_MS = 10_000;");
      assert.deepEqual([typeof end, more], ["string", []]);
      writeFileSync(file, `${start}const ANSWER_MS = ${ANSWER_MS};${end}`);
    },
  });
});
after(async () => {
  rmSync(stuck, { force: true });
  await r?.close();
});

const hour = () => (Math.floor(r.now() / HOUR) + 1) * HOUR;
const pause = (schedule: Schedule) => schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
/** The session workers of this test's Roam, by PID. */
const workers = () => (spawnSync("pgrep", ["-P", `${process.pid}`, "-f", "/dist/worker\\.js"], { encoding: "utf8" }).stdout.match(/\d+/g) ?? []).map(Number);

it("tries the stop again when it hangs, and the run hasn't ended before its agent rests", async () => {
  r.model.plan("frozen", { say: "Never said.", until: gate().until });
  const schedule = await r.schedule("frozen", { limitMs: (10 * MINUTE) as never });
  const before = new Set(workers());
  await r.at(hour());
  const { session } = await schedule.run("working");
  await pause(schedule);
  await eventually("the agent at work", () => r.model.of("frozen").length > 0);
  const own = workers().filter((pid) => !before.has(pid));
  assert.ok(own.length > 0);
  for (const pid of own) process.kill(pid, "SIGSTOP");
  try {
    await r.at(r.now() + 11 * MINUTE);
    // Longer than a stop, and the look before it, may take.
    await sleep(3 * ANSWER_MS + 2_000);
    assert.equal((await schedule.runs())[0]!.state, "working");
  } finally {
    for (const pid of own) process.kill(pid, "SIGCONT");
  }
  assert.equal((await schedule.run("failed")).reason, "limit");
  assert.equal(((await r.facts(session))?.summary as { busy: number }).busy, 0);
});

it("ends the run ten minutes later when its session never answers again: that is asked about, and the schedule goes on", async (t) => {
  const reported = t.mock.method(console, "error", () => {});
  r.model.plan("dead", { say: "Never said.", until: gate().until });
  const schedule = await r.schedule("dead", { limitMs: (10 * MINUTE) as never });
  const before = new Set(workers());
  const due = hour();
  await r.at(due);
  await schedule.run("working");
  await eventually("the agent at work", () => r.model.of("dead").length > 0);
  // Its worker dies, and none can start again.
  writeFileSync(stuck, "");
  for (const pid of workers().filter((each) => !before.has(each))) process.kill(pid, "SIGKILL");
  await r.at(due + 19 * MINUTE);
  // Longer than two tries take.
  await sleep(2 * (2 * ANSWER_MS + 2_000) + 2_000);
  assert.equal((await schedule.runs())[0]!.state, "working");
  assert.equal(reported.mock.calls.filter(({ arguments: words }) => words.join(" ").includes("stopping a run")).length, 1);
  await r.at(due + 21 * MINUTE);
  assert.equal((await schedule.run("failed")).reason, "limit");
  rmSync(stuck);
  await r.answer(await r.asked("The schedule “dead” "), "Leave it");
  r.model.plan("dead", { say: "Alive." });
  await r.at(due + HOUR);
  assert.equal((await schedule.run("done")).said, "Alive.");
  await pause(schedule);
});
