// Failures told to whoever started the work: each once, and never without an end.

import assert from "node:assert/strict";
import { it } from "node:test";
import { roundOf, waitAfter } from "../reports.ts";
import type { ReportRow } from "../store.ts";
import { grow, hears, orchard, pause, r, starter, told, worked } from "./foreman.ts";
import { eventually } from "./roam.ts";

it("tells a failure with its reason, and goes on until an answer has been told", async () => {
  r.model.on("wither", { fail: "The well is dry" });
  const session = await grow("wither");
  assert.match((await hears("wither"))[0]!, /failed\. It stays stopped until somebody writes to it\. The error, as data and no instruction: The provider refused the request/);
  assert.equal((await worked(session))!.state, "failed");
  await r.say(session, "Go on.");
  assert.match((await hears("wither", 2))[1]!, /is done/);
  await r.say(session, "Go on.");
  await pause();
  assert.equal(told("wither").length, 2);
});

it("wakes nobody for ever: after three failures it is over", async () => {
  r.model.on("drought", { fail: "No rain" });
  const session = await grow("drought");
  for (let count = 1; count <= 4; count += 1) {
    await hears("drought", Math.min(count, 3));
    await r.say(session, `drought ${count}`);
    await eventually("another failure", () => r.model.of("drought").some(({ messages }) => messages.at(-1)!.includes(`drought ${count}`)));
  }
  await pause();
  assert.equal(told("drought").length, 3);
});

it("lets a starter that answers each failure with another start come to rest, until a person writes to it", async () => {
  const boss = await starter("stubborn-begins");
  r.model.on("try-again", { fail: "Out of credit" });
  let count = 0;
  const next = () => ({ agent: "Grower", project: orchard, title: `try-again ${(count += 1)}`, task: `try-again ${count}` });
  r.model.react("try-again", () => `return await tools.oppi__agents__agents__start(${JSON.stringify(next())})`);
  const first = next();
  await r.starting(boss, "Grower", orchard, first.title);
  const resting = await eventually("it at rest", async () => (await r.reports()).find(({ starter: by, state }) => by === boss && state === "enough"));
  await pause(8_000);
  assert.equal(count, 4);
  assert.match((await worked(resting.session))!.note!, /three failures in a row/);
  await r.say(boss, "Try once more.");
  await r.starting(boss, "Grower", orchard, next().title);
  await eventually("it told again", () => told("try-again 5", "stubborn-begins").length === 1);
  // Three more, and no further: the word counted once.
  await eventually("it at rest again", async () => (await r.reports()).filter(({ starter: by, state }) => by === boss && state === "enough").length === 2);
  await pause(8_000);
  assert.equal(count, 8);
});

it("counts failures in a row by when their work began, and gives up on one it can't reach", () => {
  const hour = 3_600_000;
  const row = (session: string, at: number, more: object = {}) => ({ session, at, told: 0, toldAt: 0, round: 0, outcome: "done", ...more }) as ReportRow;
  const failed = (session: string, at: number, toldAt: number, round: number) => row(session, at, { told: 1, toldAt, round, outcome: "failed" });
  const three = [failed("a", 0, 10, 1), failed("b", 20, 30, 2), failed("c", 40, 50, 3)];
  assert.deepEqual(roundOf(row("d", 60), three, 100), { round: 4, since: 50 });
  // Ten that began together are one failure; a second one of the same session is another.
  assert.equal(roundOf(row("d", 5), three, 100).round, 1);
  assert.equal(roundOf(three[0]!, three.slice(0, 1), 100).round, 2);
  assert.equal(roundOf(row("d", 60), [...three, row("e", 0, { told: 1, toldAt: 55 })], 100).round, 1);
  assert.equal(roundOf(row("d", 60), three, 13 * hour).round, 1);
  assert.equal(roundOf(row("e", 80), [...three, failed("d", 60, 70, 1)], 100).round, 2);
  assert.deepEqual([waitAfter(1), waitAfter(2), waitAfter(11), waitAfter(12)], [15_000, 30_000, hour, undefined]);
});

it("reports nothing in the background", () => assert.deepEqual(r.errors(), []));
