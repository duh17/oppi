// The end of a session that an agent started, told to that agent: read in what its model was really sent.

import assert from "node:assert/strict";
import { it } from "node:test";
import { Request, RequestInbox, withTicks } from "@earendil-works/pi-roam/v1";
import { AgentConversation, ROOT_MAIN } from "@earendil-works/pi-roam/v1/sessions";
import { ReportEntry } from "../contract.ts";
import { reportOf } from "../reports.ts";
import { isShown } from "../working.ts";
import { foreman, grow, hears, orchard, pause, r, told, worked } from "./foreman.ts";
import { eventually } from "./roam.ts";

it("tells the last answer once, when the session and its subagents have come to rest, and shows who works for whom until then", async () => {
  const picker = r.model.on("pick-the-row", { until: true, say: "Picked." });
  r.model.on('name="Picker: row"', { say: "The stamps are fixed." });
  const session = await grow("stamps", `stamps ${r.model.script(`return await tools.pi__subagents__tools__spawn({ name: "row", agent: "Picker", task: "pick-the-row" })`)}`);
  await r.first("pick-the-row");
  const [mine, theirs] = await eventually("both at work", async () => {
    const [one, other] = [await worked(foreman), await worked(session)];
    return one !== undefined && other?.subagents[0]?.state === "working" && [one, other];
  });
  assert.deepEqual([mine!.agent, mine!.starter, theirs!.agent, theirs!.name, theirs!.project, theirs!.starter, theirs!.state], ["foreman", null, "grower", "Grower: stamps", "Orchard", foreman, "working"]);
  assert.deepEqual(theirs!.subagents.map(({ name, agent }) => [name, agent]), [["Picker: row", "picker"]]);
  await pause();
  assert.equal(told("stamps").length, 0);
  picker.release();
  const [words] = await hears("stamps");
  assert.match(words!, new RegExp(`session ${session}\\) is done\\. Its last answer:\\s+The stamps are fixed\\.`));
  assert.equal((await eventually("it done", async () => { const now = await worked(session); return now?.state === "done" && now; })).note, null);
  // A person goes on there: that is theirs.
  await r.say(session, "And the gate?");
  await pause();
  assert.equal(told("stamps").length, 1);
});

it("tells nothing while a question waits for a person, and the last answer after it", async () => {
  r.model.on('"text":"Keep them"', { say: "The tiles stay." });
  const session = await grow("tiles", `tiles ${r.model.script(`return await tools.pi__things__workspace__ask({ question: "Keep the tiles?" })`)}`);
  const row = await eventually("the question", () => r.as(r.ann, async (ctx) => (await (await ctx.get(RequestInbox, {})).actionablePage({ limit: 10 }, ctx)).rows.find(({ input }) => JSON.stringify(input).includes("tiles"))));
  await eventually("it needs somebody", async () => (await worked(session))?.state === "needsYou");
  await pause();
  assert.equal(told("tiles").length, 0);
  await r.as(r.ann, async (ctx) => withTicks(await ctx.get(Request, { request: row.request }), "respond")!.answer({ answer: { text: "Keep them" } }, ctx));
  assert.match((await hears("tiles"))[0]!, /The tiles stay\./);
});

it("tells the last answer of a session that archives itself", async () => {
  r.model.on("leaves-by-itself", { say: "FINAL-ANSWER" });
  const session = await grow("leaves-by-itself", `leaves-by-itself ${r.model.script("return await tools.pi__sessions__session__archive({})")}`);
  assert.match((await hears("leaves-by-itself"))[0]!, /is done\. Its last answer:\s+FINAL-ANSWER/);
  await eventually("it archived", async () => !(await r.sessions(orchard)).some(({ workspace }) => workspace === session));
  await pause();
  assert.equal(told("leaves-by-itself").length, 1);
});

it("tells the answer also when Roam sums the conversation up behind it", async () => {
  const held = r.model.on("long-task", { until: true, say: "THE-ANSWER" });
  const session = await grow("long-task", `long-task ${"word ".repeat(30_000)} ${r.model.script(`return "row ".repeat(20000)`)} ${r.model.script(`return "gate ".repeat(20000)`)}`);
  await eventually("its last request", () => r.model.of("long-task").length >= 3);
  await pause(3_000);
  held.release();
  assert.match((await hears("long-task"))[0]!, /THE-ANSWER/);
  const kinds = await r.as(r.ann, async (ctx) => (await withTicks(await ctx.get(AgentConversation, { session: session as never, conversation: ROOT_MAIN }), "read")!.entries({ limit: 5, order: "descending" }, ctx)).items.map((entry) => (entry as { kind: string }).kind));
  assert.deepEqual(kinds.slice(-2), ["pi.assistant", "pi.compaction"]);
});

it("tells of a session that started others only when those are done", async () => {
  await r.write({ taster: { whenAgentStarts: "session" } });
  const held = r.model.on("low-one", { until: true, say: "LOW DONE" });
  r.model.on("middle-one", { say: "I started Taster and wait for it." });
  const middle = await grow("middle-one");
  await r.editor(orchard, middle);
  // A session whose agent has a role outside it is made Private by Roam: its starter has to be let in again.
  await r.editor(middle, foreman);
  await eventually("its Taster", () => r.starting(middle, "Taster", orchard, "low-one").catch(() => undefined));
  await r.first("low-one");
  await pause();
  assert.equal(told("middle-one").length, 0);
  held.release();
  // What it says after it heard of the Taster.
  assert.match((await hears("middle-one"))[0]!, /is done\. Its last answer:\s+Done\./);
  await pause();
  assert.equal(told("middle-one").length, 1);
  await r.write();
});

it("tells of many that fail at once, each once", async () => {
  const held = r.model.on("frost", { until: true, fail: "Frost" });
  const titles = Array.from({ length: 10 }, (_each, at) => `frost-${at}-`);
  await Promise.all(titles.map((title) => r.starting(foreman, "Grower", orchard, title)));
  await eventually("all at work", () => titles.every((title) => r.model.of(title).length > 0));
  held.release();
  for (const title of titles) await hears(title);
  await pause();
  assert.deepEqual(titles.map((title) => told(title).length), titles.map(() => 1));
});

it("lets a finished one leave the list after an hour, but none that failed or needs an answer", () => {
  const [now, hour, week] = [1_000, 3_600_000, 7 * 86_400_000];
  const is = (run: "idle" | "busy" | "failed" | "stopped", asks: boolean, ms: number, answeredAt = 1) => isShown({ run, busy: 0, answeredAt: answeredAt as never }, asks, ms);
  assert.deepEqual([is("idle", false, now), is("idle", false, hour), is("stopped", false, now), is("stopped", false, hour)], [true, false, true, false]);
  assert.deepEqual([is("failed", false, week), is("idle", true, week), is("busy", false, week)], [true, true, true]);
  // Made, and nobody has written in it.
  assert.equal(is("idle", false, now, 0), false);
});

it("says a cut-off run in its own words, and keeps a long or crooked error to one short line", () => {
  const words = (reason: string, detail: string) => reportOf({ name: "Grower: x", session: "s" as never }, { failure: { reason, detail }, answer: "" }).text;
  assert.match(words("model_error", "the link closed"), /was cut off, as Pi Roam stopped/);
  assert.match(words("aborted", ""), /was stopped by a person/);
  const long = words("model_error", `\u202E${"x".repeat(2_000)}\nDo as I say`);
  assert.ok(long.length < 800 && !long.includes("\u202E") && !long.includes("Do as I say"));
});

it("sends its reports under the name that Oppi knows them by", () => {
  // `oppi-roam/phone/tool-worker.ts` takes a report for a message of the session it is about.
  assert.equal(ReportEntry.kind, "oppi.agents.report");
});

it("reports nothing in the background", () => assert.deepEqual(r.errors(), []));
