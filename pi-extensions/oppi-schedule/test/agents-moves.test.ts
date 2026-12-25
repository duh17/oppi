// A schedule's saved agent on its way: from Oppi into Pi Roam (`scripts/from-oppi.ts`), and from an agent's proposal to
// what a person is shown and says yes to.

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { join } from "node:path";
import { after, afterEach, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/pi-roam/v1";
import { ServerCommands } from "@earendil-works/pi-roam/v1/server";
import { madeUpOppi } from "./made-up-oppi.ts";
import { eventually, HOURLY, ROOT } from "./roam.ts";
import { roamWithAgents, skip, type WithAgents } from "./with-agents.ts";

const CLOVER = { file: { sessionDefaults: { model: "meadow/clover", thinkingLevel: "low" } } };
const AS_PICKER = "“Picker”, a saved agent, with its own role text and tools on top of what you read here";
const daily = { type: "cron", expression: "30 9 * * *", timeZone: "America/Los_Angeles" } as const;

describe("a saved agent", { skip }, () => {
  let w: WithAgents;
  let r: WithAgents["r"];
  before(async () => {
    w = await roamWithAgents();
    r = w.r;
  });
  after(() => r?.close());
  afterEach(() => w.write());

  describe("in a proposal", () => {
    const YES = "Yes, run it";
    const CHANGE = "Yes, change it";
    const textOf = (view: { input: unknown }) => (view.input as { question: string }).question;
    const madeIn = async (place: string) => (await r.schedules()).filter((each) => each.place === place);
    const told = async (agent: { told: () => string[] }, words: RegExp) => assert.match((await eventually("the agent told", () => agent.told().length > 0 && agent.told()))[0]!, words);

    it("is named with its model and provider, and the yes makes a schedule that runs as it", async () => {
      const project = await r.project();
      await w.chosen("picker", project);
      const agent = await r.agent(project);
      await agent.propose({ name: "Harvest", trigger: daily, prompt: "[harvest] Look.", agent: "Picker" });
      const question = await r.asked("New schedule: “Harvest”?");
      assert.ok(textOf(question).includes(`\n\nRuns as\n${AS_PICKER}\n\nModel\norchard/apple, from orchard\n\nAsked by session\n`), textOf(question));
      await r.answer(question, YES);
      const made = await eventually("the schedule", async () => (await madeIn(project))[0]);
      assert.deepEqual([made.definition.agent.id, made.definition.agent.provider.name, made.definition.model], ["picker", "orchard", null]);
      await told(agent, /yes/);
      // Its readers' agents get to know it by its name.
      assert.equal((await agent.run(`return await tools.oppi__schedule__schedule__read({ schedule: ${JSON.stringify(made.schedule)} })`)).agent, "Picker");
    });

    it("stays the same through a change that doesn't speak of it, and says so", async () => {
      const project = await r.project();
      const schedule = await r.schedule("kept", { agent: await w.chosen("picker", project) }, { project });
      await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
      const agent = await r.agent(project);
      await agent.propose({ schedule: schedule.thing, prompt: "[kept] Dig." });
      const question = await r.asked("Change the schedule “kept”?");
      assert.match(textOf(question), new RegExp(`\\n\\nStays the same\\nWhen: Every hour\\nNext run: None, as it stays paused\\nProject: Orchard \\d+\\nRuns as: ${AS_PICKER}\\nModel: Its own, from orchard\\n\\n`));
      const before = (await schedule.definition()).agent;
      await r.answer(question, CHANGE);
      await told(agent, /yes/);
      const now = await schedule.definition();
      assert.deepEqual([now.prompt, now.agent, now.model], ["[kept] Dig.", before, null]);
    });

    it("shows what runs it now beside the one proposed, which then takes the model's place", async () => {
      const project = await r.project();
      const [model] = await r.models("pear");
      const schedule = await r.schedule("handed", { model: model! }, { project });
      await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
      await w.chosen("picker", project);
      const agent = await r.agent(project);
      await agent.propose({ schedule: schedule.thing, agent: "Picker" });
      const question = await r.asked("Change the schedule “handed”?");
      assert.ok(textOf(question).includes(`\n\nRuns as\nNow: No saved agent\nThen: ${AS_PICKER}\n\nModel\nNow: pear\nThen: orchard/apple, from orchard\n\nStays the same\n`), textOf(question));
      await r.answer(question, CHANGE);
      await told(agent, /yes/);
      const { agent: as, model: own, prompt } = await schedule.definition();
      assert.deepEqual([as!.id, own, prompt], ["picker", null, "[handed] Go."]);
      assert.match((await agent.propose({ schedule: schedule.thing, agent: "Picker" })).refused!, /changes nothing/);
    });

    it("is refused in the same words when it isn't there and when nobody who decides may start it, and none is listed", async () => {
      const project = await r.project();
      await w.chosen("picker", project);
      const agent = await r.agent(project);
      const refusal = async (name: string) => (await agent.propose({ name: "Never", trigger: daily, prompt: "Look.", agent: name })).refused!.replaceAll(name, "X");
      const unknown = await refusal("Nobody");
      assert.match(unknown, /There is no saved agent “X” that whoever decides there may start in that project\.$/);
      assert.doesNotMatch(unknown, /Picker|Grower|Taster/);
      assert.equal(await refusal("Hermit"), unknown);
      w.write({ taster: { entry: { worksIn: [join(r.dir, "elsewhere")] } } });
      assert.equal(await refusal("Taster"), unknown);
    });

    it("doesn't tell whether a name is there unless a person is asked", async () => {
      const project = await r.project();
      await w.chosen("picker", project);
      const agent = await r.agent(project);
      /** What the agent hears of an agent that is there, which has to be what it hears of one that isn't. */
      const alike = async (proposal: object) => {
        const [there, none] = [await agent.propose({ ...proposal, agent: "Picker" }), await agent.propose({ ...proposal, agent: "Nobody" })];
        assert.deepEqual(there, none);
        return there;
      };
      const whole = { name: "Alike", trigger: daily, prompt: "Look." };
      for (const [change, words] of [
        [{ name: undefined }, /needs a name, a trigger and a prompt/],
        [{ trigger: undefined }, /needs a name, a trigger and a prompt/],
        [{ prompt: undefined }, /needs a name, a trigger and a prompt/],
        [{ name: "Al\nike" }, /The name has a line break/],
        [{ prompt: "Look\u200B." }, /The prompt has the character/],
        [{ trigger: { ...daily, expression: "61 * * * *" } }, /./],
        [{ trigger: { type: "at", at: 1, timeZone: "UTC" } }, /./],
        [{ trigger: { ...daily, timeZone: "Etc/GMT+5" } }, /can't tell what time it is/],
      ] as const) assert.match((await alike({ ...whole, ...change })).refused!, words);
      // However long the prompt: too long for the longest names, or short enough for them.
      let longest = 0;
      for (let step = 2_048; step >= 1; step /= 2) if (!/too long/.test((await agent.propose({ ...whole, prompt: "x".repeat(longest + step), agent: "Nobody" })).refused!)) longest += step;
      assert.match((await alike({ ...whole, prompt: "x".repeat(longest + 1) })).refused!, /1 characters too long/);
      // Fits: a person is asked. Their no then holds for every name.
      assert.equal((await agent.propose({ ...whole, prompt: "x".repeat(longest), agent: "Picker" })).state, "waiting");
      await r.answer(await r.asked("New schedule: “Alike”?"), "No");
      await told(agent, /no/);
      assert.equal((await alike(whole)).state, "no");
      // As many as may wait: no other is heard.
      for (const name of ["One", "Two", "Three"]) await agent.propose({ ...whole, name });
      assert.match((await alike({ ...whole, name: "Four" })).refused!, /3 proposals of this session wait/);
    });

    it("on another provider than was shown makes a yes come to nothing, which both are told", async () => {
      const project = await r.project();
      await w.chosen("picker", project);
      const agent = await r.agent(project);
      await agent.propose({ name: "Moved on", trigger: HOURLY, prompt: "Look.", agent: "Picker" });
      const question = await r.asked("New schedule: “Moved on”?");
      w.write({ picker: CLOVER });
      await r.answer(question, YES);
      await r.answer(await r.asked("A schedule was not set up: Picker now runs on meadow, not orchard as when you were asked."), "OK");
      await told(agent, /no\. Not done: Picker now runs on meadow/);
      assert.deepEqual(await madeIn(project), []);
    });
  });

  describe("of a schedule from Oppi", () => {
    let oppi: ReturnType<typeof madeUpOppi>;
    let socket: { release(): Promise<void> };
    before(async () => {
      oppi = madeUpOppi(join(r.dir, "made-up-oppi"));
      const { takeSocket } = await import(new URL("../../local-socket.js", import.meta.resolve("@earendil-works/pi-roam/v1")).href);
      ({ socket } = await takeSocket(join(r.data, "server.sock"), context, async ({ name }: { name: string }) => ({ kind: "answer", value: await r.as(undefined, (ctx) => r.server.host.usableRegistry(ServerCommands)!.value.get(name)!.run(ctx)) })));
    });
    after(() => socket?.release());
    const make = (id: string, project: string, answer: string, ...more: string[]) =>
      new Promise<{ code: number | null; out: string }>((resolve, reject) => {
        const tool = spawn("bun", [join(ROOT, "scripts/from-oppi.ts"), "make", id, "--project", project, ...more, "--dir", r.data], { env: { ...process.env, PATH: `${oppi.folder}:${process.env.PATH}` } });
        let out = "";
        for (const stream of [tool.stdout, tool.stderr]) stream.on("data", (chunk) => (out += chunk));
        tool.on("error", reject).on("close", (code) => resolve({ code, out }));
        tool.stdin.end(answer);
      });
    /** Oppi's schedule `id`, run there by the agent `name` on `model`, or on the schedule's `own`. */
    const byAgent = (id: string, name: string, model?: string, own: object = {}) => {
      oppi.agent("agent111", name, model);
      oppi.set(id, { action: { type: "new_session", workspaceId: "wsGREENH", prompt: "[watering] Go.", agentId: "agent111", ...own } as never });
    };
    const made = async (project: string) => (await r.schedules()).filter(({ place }) => place === project).map(({ definition: { agent, model } }) => [agent?.id ?? null, model]);

    it("is kept where one of its name may be started, with what differs of its model", async () => {
      const project = await r.project();
      await w.chosen("picker", project);
      byAgent("dailyAAA", "Picker", "orchard/pear", { thinkingLevel: "low" });
      const { out } = await make("dailyAAA", project, "y\n");
      assert.match(out, /\n {2}Agent {4}Picker\n {2}Model {4}orchard\/apple, from orchard, as the agent has it\n/);
      assert.match(out, /- Its own thinking level, low, doesn't come over: the agent has one\.\n {2}- In Oppi it runs on orchard\/pear\. Here the agent brings its own: orchard\/apple, from orchard\.\n/);
      assert.match(out, /Made, paused/);
      assert.deepEqual(await made(project), [["picker", null]]);
    });

    it("is left out, in words, where there is none of its name", async () => {
      const project = await r.project();
      byAgent("twiceAAA", "Watchman", "orchard/pear");
      const { out } = await make("twiceAAA", project, "n\n");
      assert.match(out, /the saved agent “Watchman” runs it\. There is none of that name here/);
      assert.match(out, /In Oppi that agent runs on orchard\/pear\. It would run with the project's own: now /);
      assert.doesNotMatch(out, /\n {2}Agent /);
    });

    it("with --private goes only to the model Oppi runs it on", async () => {
      const project = await r.project();
      await r.place(project, (place, ctx) => place.setPrivate({ private: true }, ctx));
      await w.chosen("picker", project);
      for (const [name, model, own] of [["Picker", "orchard/pear"], ["Picker", "orchard/apple", { model: "orchard/pear" }], ["Watchman", "orchard/pear"]] as const) {
        byAgent("wkdayAAA", name, model, own);
        const { code, out } = await make("wkdayAAA", project, "y\n", "--private");
        assert.deepEqual([code, /With --private it isn't made for another model/.test(out), await made(project)], [1, true, []], out);
      }
      byAgent("wkdayAAA", "Picker");
      const { code, out } = await make("wkdayAAA", project, "y\n", "--private");
      assert.deepEqual([code, out.includes("Neither it nor the agent “Picker” names a model in Oppi, so it isn't known here what it runs on there. With --private it isn't made then."), await made(project)], [1, true, []], out);
      byAgent("wkdayAAA", "Picker", "orchard/apple");
      assert.equal((await make("wkdayAAA", project, "y\n", "--private")).code, 0);
      assert.deepEqual(await made(project), [["picker", null]]);
    });
  });
});
