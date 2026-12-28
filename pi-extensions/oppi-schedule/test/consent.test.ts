// A run started from the phone, by Run now or by Run again in the Inbox, sends only to a provider, at an address, that its
// person allowed in the app. And who asks there, by name.

import assert from "node:assert/strict";
import { cpSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, idOf, Question, ThingsList, until } from "@earendil-works/pi-roam/v1";
import { raiseAsServer, Things } from "@earendil-works/pi-roam/v1/server";
import { SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { person } from "@earendil-works/pi-roam/v1/testing";
import type { RequireAllowed } from "../consent.ts";
import { plainText } from "../proposal-text.ts";
import { OPPI, paired, setting, skip } from "./paired.ts";
import { Askers, given, Routes } from "./plugins/phone/server.ts";
import { eventually, HOUR, MINUTE, roam, ROOT, type Roam, type Schedule } from "./roam.ts";

let r: Roam;
const choice = async (model: string) => (await r.models(model))[0]!;
/** What new sessions in `project` start with. */
const setDefault = async (project: string, model: string) => {
  const chosen = await choice(model);
  await r.as(r.ann, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: project as never, kind: SessionDefaultsKind.name, from: "here" });
    const thing = idOf(SessionDefaultsKind, (await until(list, ({ rows }) => rows.length > 0, ctx)).rows[0]!)!;
    await (await ctx.get(SessionDefaultsKind.contract, { workspace: project as never, thing })).setFields!({ model: chosen as never }, ctx);
  });
};
const pause = (schedule: Schedule) => schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
/** What came of `schedule`: its runs, its sessions, and what a model got of it. */
const madeOf = async (key: string, schedule: Schedule) => [(await schedule.runs()).length, (await schedule.sessions()).length, r.model.of(key).length];

/** A paused schedule of the model named `model`, or its project's, whose last run failed; the next one goes well. */
const failed = async (key: string, model?: string): Promise<Schedule> => {
  r.model.plan(key, { fail: "Overloaded" });
  const schedule = await r.schedule(key, model ? { model: await choice(model) } : {});
  await pause(schedule);
  await schedule.held((held, ctx) => held.runNow({ request: "first" }, ctx));
  await schedule.run("failed");
  r.model.plan(key, { say: "Mended." });
  // The newest run is the one with the latest time.
  await r.at(r.now() + 1_000);
  return schedule;
};
const FAILED = (key: string) => `The schedule “${key}” failed.`;
/** A question another plugin asks Ann, which looks like one of ours. */
const othersAsk = async (question: string) => {
  const workspace = await r.project();
  return r.as(undefined, async (ctx) => (await raiseAsServer(await ctx.get(Things, {}), Question, { workspace: workspace as never, input: { question, choices: ["Run again", "Leave it"] }, why: "From Schedules", by: { kind: "plugin", plugin: "acme.plants" as never }, to: [r.ann.person] }, ctx as Ctx)).request);
};

describe("a paired phone", { skip }, () => {
  // One server under two names of this computer, which are two hosts to whoever allows one.
  const [HOME, AWAY] = ["localhost", "0.0.0.0"];
  const NOTHING = { providers: [] };
  type Listed = { readonly id: string; readonly provider: string; readonly endpointHost?: string };
  /** Model `name` as the app's list has it. */
  const listed = async (name: string): Promise<Listed | undefined> => (await ask("GET", "/models")).json.models.find(({ id }: Listed) => id.endsWith(`/${name}`));
  const allows = async (...pairs: (readonly [model: string, host: string])[]) => ({ providers: await Promise.all(pairs.map(async ([model, host]) => ({ id: (await listed(model))!.provider, hosts: [host] }))) });
  let ask: Awaited<ReturnType<typeof paired>>["ask"];
  let inbox: Awaited<ReturnType<typeof paired>>["inbox"];
  /** Orchard with its Apple at `host`, and Meadow with its Clover, always at home. */
  const models = async (host: string) => {
    const { orchard } = r.model.providers.providers;
    const at = (name: string) => orchard.baseUrl.replace("127.0.0.1", name);
    await setting(r, "models.json", { providers: { orchard: { ...orchard, baseUrl: at(host) }, meadow: { ...orchard, baseUrl: at(HOME), models: [{ ...orchard.models[0], id: "clover", name: "clover" }] } } });
    await eventually(`Orchard at ${host}`, async () => (await listed("apple"))?.endpointHost === host && (await listed("clover")) !== undefined);
  };
  const run = ({ thing }: Schedule, sharing: unknown, requestId = "tap") => ask("POST", `/schedules/${thing}/run`, { requestId, ...(sharing === undefined ? {} : { sharing }) });
  /** Refused as the app understands it, naming whom it has to ask about. */
  const refused = async ({ status, json }: Awaited<ReturnType<typeof run>>, model: string, host: string) => {
    const { provider } = (await listed(model))!;
    assert.deepEqual([status, json.code, json.sharingRequired?.provider, json.sharingRequired?.host], [409, "ai_sharing_required", provider, host]);
    assert.deepEqual([typeof json.sharingRequired.name, typeof json.sharingRequired.destination.kind], ["string", "string"]);
    assert.match(json.error, /Nothing was sent/);
  };
  const sent = (key: string) => eventually(`what ${key} sends`, () => r.model.of(key).length > 0 && r.model.of(key).map(({ host, model }) => `${model} at ${host}`));

  before(async () => {
    r = await roam({ plugins: [OPPI] });
    ({ ask, inbox } = await paired(r));
    await models(HOME);
  });
  after(() => r?.close());

  it("shows by name who asks and how it stands, from the first moment and right after a restart", async () => {
    let phone = await inbox();
    await failed("breaks");
    const late = await r.schedule("late", { lateMs: 0 as never });
    await r.at((Math.floor(r.now() / HOUR) + 1) * HOUR + 30 * MINUTE);
    await late.run("skipped");
    await pause(late);
    const agent = await r.agent(late.workspace, "editor");
    await agent.propose({ name: "Pears", trigger: { type: "cron", expression: "0 8 * * *", timeZone: "UTC" } as never, prompt: "Count the pears." });
    await othersAsk("The schedule “theirs” failed.");
    const overtaken = await failed("mends");
    const question = await phone.card(FAILED("mends"));
    await overtaken.held((held, ctx) => held.runNow({ request: "second" }, ctx));
    await overtaken.run("done");
    assert.equal((await phone.tap(question, "Run again", NOTHING)).ok, true);

    const [SCHEDULES, main] = [{ title: "Schedules", symbol: "calendar" }, { as: "main", symbol: "arrow.clockwise" }];
    const wanted = [
      [FAILED("breaks"), SCHEDULES, "failed", main],
      ["The schedule “late” was skipped.", SCHEDULES, "waiting", main],
      ["New schedule: “Pears”?", SCHEDULES, "waiting", undefined],
      ["A schedule was not run again: another run has ended since.", SCHEDULES, "waiting", undefined],
      ["The schedule “theirs” failed.", { title: "Plugin", symbol: "person" }, "waiting", undefined],
    ] as const;
    const shown = (card: any) => {
      const [{ from, state }, ...rows] = card.rows;
      const [lead] = rows.filter(({ as }: any) => as === "main");
      return [{ title: from.title, symbol: from.symbol }, state, lead && { as: lead.as, symbol: lead.symbol }];
    };
    for (const [words, ...how] of wanted) {
      assert.deepEqual(shown(await phone.card(words)), how, words);
      // Also as it first came: an open Inbox asks once who it is from.
      for (const page of phone.pages()) if (phone.cardIn(page, words)) assert.deepEqual(shown(phone.cardIn(page, words)), how, words);
    }
    phone.close();
    await r.restart();
    phone = await eventually("the gate", () => inbox().catch(() => undefined));
    const [first] = await eventually("its first page", () => phone.pages().length > 0 && phone.pages());
    for (const [words, ...how] of wanted) assert.deepEqual(shown(phone.cardIn(first, words)), how, words);
    assert.match((await phone.past(FAILED("mends"))).subtitle, /^Your answer: Run again$[^]*^Schedules · /m);
    phone.close();
  });

  it("stands a proposal in the chat of the agent that makes it, also after a restart, and takes the answer there", async () => {
    const agent = await r.agent(await r.project(), "editor");
    await agent.propose({ name: "Plums", trigger: { type: "cron", expression: "0 9 * * *", timeZone: "UTC" } as never, prompt: "Count the plums." });
    const asked = () => eventually("its question", async () => (await ask("GET", `/sessions/${agent.session}/dialogs`)).json.dialogs?.[0]);
    const before = await asked();
    assert.match(before.questions[0].question, /^New schedule: “Plums”/);
    await r.restart();
    const { id, questions: [{ id: question }] } = await eventually("the gate", () => asked().catch(() => undefined));
    assert.equal(id, before.id);
    const schedules = (await r.schedules()).length;
    const phone = await inbox();
    assert.equal((await phone.card("“Plums”")).rows[0].link?.includes(agent.session), true);
    phone.close();
    const { json } = await ask("POST", `/sessions/${agent.session}/command`, { type: "extension_ui_response", id, value: JSON.stringify({ [question]: "Yes, run it" }), sharing: NOTHING });
    assert.equal(json.messages?.[0].success, true, JSON.stringify(json));
    await eventually("the schedule", async () => (await r.look(), (await r.schedules()).length === schedules + 1));
  });

  it("starts nothing by Run again until the model is allowed, and then one run", async () => {
    const phone = await inbox();
    const schedule = await failed("again", "apple");
    const card = await phone.card(FAILED("again"));
    const nothing = async () => assert.deepEqual([(await schedule.runs()).length, (await phone.card(FAILED("again"))).id], [1, card.id]);
    for (const sharing of [NOTHING, await allows(["apple", AWAY]), await allows(["clover", HOME])]) {
      const { ok, message, ...more } = await phone.tap(card, "Run again", sharing);
      await refused({ status: ok ? 200 : 409, json: { error: message, ...more } }, "apple", HOME);
      // Not now.
      await nothing();
    }
    const yes = await allows(["apple", HOME]);
    const taps = await Promise.all([phone.tap(card, "Run again", yes), phone.tap(card, "Run again", yes)]);
    assert.equal(taps.filter(({ ok }) => ok).length, 1);
    assert.equal((await schedule.run("done")).said, "Mended.");
    await phone.gone(FAILED("again"));
    assert.deepEqual([(await schedule.runs()).length, r.model.of("again").map(({ model, host }) => `${model} at ${host}`)], [2, Array(2).fill(`apple at ${HOME}`)]);

    // What starts nothing is asked nothing, nor is what another plugin asked.
    const left = await failed("left-there");
    assert.equal((await phone.tap(await phone.card(FAILED("left-there")), "Leave it", NOTHING)).ok, true);
    await othersAsk(FAILED("not-ours"));
    assert.equal((await phone.tap(await phone.card(FAILED("not-ours")), "Run again", NOTHING)).ok, true);
    assert.equal((await left.runs()).length, 1);
    phone.close();
  });

  it("is asked anew by Run again once the project's model or a provider's address changed, also across a restart", async () => {
    let phone = await inbox();
    const schedule = await failed("shifts");
    const refuses = async (sharing: unknown, model: string, host: string) => {
      const { ok, message, ...more } = await phone.tap(await phone.card(FAILED("shifts")), "Run again", sharing);
      await refused({ status: ok ? 200 : 409, json: { error: message, ...more } }, model, host);
    };
    try {
      await setDefault(schedule.workspace, "clover");
      await refuses(await allows(["apple", HOME]), "clover", HOME);
      await setDefault(schedule.workspace, "apple");
      await models(AWAY);
      await refuses(await allows(["apple", HOME], ["clover", HOME]), "apple", AWAY);
      phone.close();
      await r.restart();
      phone = await eventually("the gate", () => inbox().catch(() => undefined));
      await refuses(await allows(["apple", HOME]), "apple", AWAY);
      assert.equal((await schedule.runs()).length, 1);
      assert.equal((await phone.tap(await phone.card(FAILED("shifts")), "Run again", await allows(["apple", AWAY]))).ok, true);
      await schedule.run("done");
      const [last] = r.model.of("shifts").slice(-1);
      assert.deepEqual([(await schedule.runs()).length, last!.model, last!.host], [2, "apple", AWAY]);
    } finally {
      phone.close();
      await models(HOME);
    }
  });

  it("makes nothing until the schedule's own model is allowed, and then one run of the same request", async () => {
    const schedule = await r.schedule("own", { model: await choice("apple") });
    await pause(schedule);
    for (const sharing of [NOTHING, await allows(["apple", AWAY]), await allows(["clover", HOME])]) await refused(await run(schedule, sharing), "apple", HOME);
    assert.equal((await run(schedule, { providers: "all" })).status, 400);
    assert.deepEqual(await madeOf("own", schedule), [0, 0, 0]);
    const [one, other] = await Promise.all([run(schedule, await allows(["apple", HOME])), run(schedule, await allows(["apple", HOME]))]);
    assert.deepEqual([one.status, typeof one.json.run.sessionId, other.json.run.id], [200, "string", one.json.run.id]);
    await schedule.run("done");
    // Sent again as its answer was lost, though the yes was taken back meanwhile: it has started.
    assert.equal((await run(schedule, NOTHING)).json.run.id, one.json.run.id);
    assert.deepEqual(await madeOf("own", schedule), [1, 1, 1]);
  });

  it("asks again once the provider's address changed", async () => {
    const schedule = await r.schedule("moved", { model: await choice("apple") });
    await pause(schedule);
    try {
      await models(AWAY);
      await refused(await run(schedule, await allows(["apple", HOME])), "apple", AWAY);
      assert.deepEqual(await madeOf("moved", schedule), [0, 0, 0]);
      assert.equal((await run(schedule, await allows(["apple", AWAY]))).status, 200);
      assert.deepEqual(await sent("moved"), [`apple at ${AWAY}`]);
    } finally {
      await models(HOME);
    }
  });

  it("goes by the project's model of that moment, also one chosen between the question and the yes", async () => {
    const schedule = await r.schedule("default");
    await pause(schedule);
    await setDefault(schedule.workspace, "apple");
    await refused(await run(schedule, NOTHING), "apple", HOME);
    await setDefault(schedule.workspace, "clover");
    await refused(await run(schedule, await allows(["apple", HOME])), "clover", HOME);
    assert.deepEqual(await madeOf("default", schedule), [0, 0, 0]);
    assert.equal((await run(schedule, await allows(["apple", HOME], ["clover", HOME]))).status, 200);
    assert.deepEqual(await sent("default"), [`clover at ${HOME}`]);
  });

  it("starts nothing for an app that says nothing of it, and tells it to update", async () => {
    const schedule = await r.schedule("older");
    await pause(schedule);
    const { status, json } = await run(schedule, undefined);
    assert.deepEqual([status, json.error], [400, "Please update Oppi to use it with Pi Roam."]);
    assert.deepEqual(await madeOf("older", schedule), [0, 0, 0]);
  });
});

describe("a run the phone's person allowed", () => {
  before(async () => void (r = await roam({ plugins: ["phone"] })));
  after(() => r?.close());
  const run = ({ thing }: Schedule, requireAllowed: RequireAllowed | undefined, requestId = "tap"): Promise<any> =>
    r.as(r.ann, (ctx) => r.server.host.usableRegistry(Routes)!.value.routes["POST /schedules/:id/run"]({ params: { id: thing }, query: new URLSearchParams(), json: async () => ({ requestId, sharing: {} }), requireAllowed }, ctx));

  it("uses the model that was checked, though the schedule and its project have another by its start", async () => {
    for (const own of [true, false]) {
      const key = own ? "keeps" : "keeps-default";
      const schedule = await r.schedule(key, own ? { model: await choice("apple") } : {});
      await pause(schedule);
      if (!own) await setDefault(schedule.workspace, "apple");
      await run(schedule, async (_sharing, { place, model }) => {
        assert.deepEqual([place, model], [schedule.workspace, await choice("apple")]);
        if (own) await schedule.held((held, ctx) => held.change({ version: 0, draft: { trigger: { type: "every", intervalMs: 60_000, timeZone: "UTC" }, prompt: `[${key}] Go.`, model: null } }, ctx));
        await setDefault(schedule.workspace, "unpriced");
      });
      await schedule.run("done");
      assert.deepEqual(r.model.of(key).map(({ model }) => model), ["apple"]);
      // The next one is decided anew.
      await run(schedule, async () => {}, "next");
      await eventually("the next", () => r.model.of(key).length === 2);
      assert.equal(r.model.of(key)[1]!.model, "unpriced");
    }
  });

  it("isn't started where nobody can check it, or whoever decided it is gone, and says why", async () => {
    const ben = await person(r.server, { name: "Ben", in: [] }, context);
    const project = await r.project();
    await r.place(project, (place, ctx) => place.setRole({ party: { kind: "person", person: ben.person }, role: "editor" }, ctx));
    const schedule = await r.schedule("orphan", {}, { by: ben, project });
    await pause(schedule);
    await assert.rejects(run(schedule, undefined), /^Error: Update the Oppi plugin/);
    await schedule.held((held, ctx) => held.setStatus({ status: "archived" }, ctx), ben);
    await r.removePerson(ben);
    await assert.rejects(run(schedule, async () => assert.fail("it was checked")), /may no longer start sessions here/);
    assert.deepEqual(await madeOf("orphan", schedule), [0, 0, 0]);
  });

  /** What `answer` to `request` would start, as the Oppi plugin asks it before it gives the answer. */
  const starts = (request: string, answer: string) => r.as(r.ann, (ctx) => r.server.host.usableRegistry(Askers)!.value.starts(request, answer, ctx));
  const modelsOf = (key: string) => r.model.of(key).map(({ model }) => model);

  it("is of Run again's checked model too, whatever changes and whether or not Roam restarts before the answer or after it", async () => {
    for (const [key, own, restart] of [["own", true, ""], ["default", false, ""], ["before", true, "before"], ["after", false, "after"]] as const) {
      const schedule = await failed(`again-${key}`, own ? "apple" : undefined);
      if (!own) await setDefault(schedule.workspace, "apple");
      const { request } = await r.asked(FAILED(`again-${key}`));
      const { provider, model } = await choice("apple");
      assert.deepEqual(await starts(request, "Run again"), { place: schedule.workspace, model: { provider, model } });
      if (own) await schedule.held((held, ctx) => held.change({ version: 0, draft: { trigger: { type: "every", intervalMs: 60_000, timeZone: "UTC" }, prompt: `[again-${key}] Go.`, model: null } }, ctx));
      await setDefault(schedule.workspace, "unpriced");
      if (restart === "before") await r.restart();
      await r.answer({ request }, "Run again");
      if (restart === "after") await r.restart();
      await schedule.run("done");
      assert.deepEqual([(await schedule.runs()).length, modelsOf(`again-${key}`).at(-1)], [2, "apple"], key);
      // The next one is decided anew.
      await schedule.held((held, ctx) => held.runNow({ request: "next" }, ctx));
      await eventually("the next", () => modelsOf(`again-${key}`).at(-1) === "unpriced");
    }
  });

  it("isn't meant by an answer given on the computer after a Not Now on the phone", async () => {
    const schedule = await failed("elsewhere", "apple");
    const { request } = await r.asked(FAILED("elsewhere"));
    const now = Date.now;
    Date.now = () => now() - MINUTE;
    try {
      assert.ok(await starts(request, "Run again"));
    } finally {
      Date.now = now;
    }
    await setDefault(schedule.workspace, "unpriced");
    await schedule.held((held, ctx) => held.change({ version: 0, draft: { trigger: { type: "every", intervalMs: 60_000, timeZone: "UTC" }, prompt: "[elsewhere] Go.", model: null } }, ctx));
    await r.answer({ request }, "Run again");
    await schedule.run("done");
    assert.equal(modelsOf("elsewhere").at(-1), "unpriced");
  });

  it("isn't named for what starts nothing or isn't ours, and a refusal is in words for a person", async () => {
    const schedule = await failed("words");
    const { request } = await r.asked(FAILED("words"));
    const agent = await r.agent(schedule.workspace, "editor");
    await agent.propose({ name: "Plums", trigger: { type: "cron", expression: "0 8 * * *", timeZone: "UTC" } as never, prompt: "Count the plums." });
    const proposal = await r.asked("New schedule: “Plums”?");
    const theirs = await othersAsk(FAILED("theirs"));
    const { asked } = r.server.host.usableRegistry(Askers)!.value;
    assert.deepEqual([theirs, "", "nothing"].map(asked), [false, false, false]);
    for (const [id, answer] of [[request, "Leave it"], [request, "run it again"], [proposal.request, "Yes, run it"], [proposal.request, "Run again"], [theirs, "Run again"], ["nothing", "Run again"]] as const) assert.equal(await starts(id, answer), undefined, answer);
    // Another run has ended since: the answer is taken, starts nothing, and says so.
    await schedule.held((held, ctx) => held.runNow({ request: "second" }, ctx));
    await schedule.run("done");
    assert.equal(await starts(request, "Run again"), undefined);

    const ben = await person(r.server, { name: "Ben", in: [] }, context);
    const project = await r.project();
    await r.place(project, (place, ctx) => place.setRole({ party: { kind: "person", person: ben.person }, role: "editor" }, ctx));
    r.model.plan("bens", { fail: "Overloaded" });
    const his = await r.schedule("bens", {}, { by: ben, project });
    await his.held((held, ctx) => held.setStatus({ status: "archived" }, ctx), ben);
    await his.held((held, ctx) => held.setStatus({ status: "active" }, ctx), ben);
    await pause(his);
    await his.held((held, ctx) => held.runNow({ request: "first" }, ctx));
    await his.run("failed");
    const question = await r.asked(FAILED("bens"), ben);
    await r.removePerson(ben);
    await assert.rejects(starts(question.request, "Run again"), /^Error: .*may no longer start sessions here/);
  });
});

it("knows a question the version before asked as ours from the first moment after the update", async () => {
  r = await roam({
    plugins: ["phone"],
    // That version noted none.
    edit: (plugin) => {
      const file = join(plugin, "asker.ts");
      const [before, after, ...more] = readFileSync(file, "utf8").split("await store.raised(one, ctx);");
      assert.deepEqual([typeof after, more], ["string", []]);
      writeFileSync(file, `${before}${after}`);
    },
  });
  try {
    await failed("updated");
    const { request } = await r.asked(FAILED("updated"));
    assert.deepEqual(await r.store<unknown[]>((store, ctx) => store.ours({}, ctx)), []);
    cpSync(join(ROOT, "asker.ts"), join(r.dir, "schedule/asker.ts"));
    const first: unknown[] = [];
    given.askersGiven = ({ asked }) => void first.push(asked(request));
    await r.restart();
    assert.deepEqual(first.map((said: any) => said.state), ["failed"]);
    assert.equal((await r.asked(FAILED("updated"))).request, request);
  } finally {
    delete given.askersGiven;
    await r.close();
  }
});

it("gives the parts of a proposal's question, which say what its text says, also after a restart", async () => {
  const askers: any[] = [];
  given.askersGiven = (asker) => void askers.push(asker);
  r = await roam({ plugins: ["phone"] });
  try {
    const agent = await r.agent(await r.project());
    await agent.propose({ name: "Frost", trigger: { type: "every", intervalMs: 3_600_000, timeZone: "UTC" }, prompt: "[frost] Look.\n\nThen tell." });
    const question = await r.asked("New schedule: “Frost”?");
    const said = () => eventually("its parts", async () => askers.at(-1)?.asked(question.request)?.parts);
    for (const again of [false, true]) {
      if (again) {
        askers.length = 0;
        await r.restart();
      }
      const parts = await said();
      assert.equal(plainText(parts), (question.input as { question: string }).question);
      assert.deepEqual(parts.verbatim, [{ label: "What each run is told, written by the agent", lines: ["[frost] Look.", "", "Then tell."] }]);
    }
  } finally {
    delete given.askersGiven;
    await r.close();
  }
});
