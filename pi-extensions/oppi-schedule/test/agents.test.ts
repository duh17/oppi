// Runs that start as a saved agent of the plugin Agents, the real one beside this: what such a run is, and each reason it
// doesn't start, never without its agent and never on a provider nobody decided on.

import assert from "node:assert/strict";
import { rmSync } from "node:fs";
import { join } from "node:path";
import { after, afterEach, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, plugin, ShareList, ThingsList, until, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { FileVaultKind } from "@earendil-works/pi-roam/v1/secrets";
import { OneThing, ThingKinds } from "@earendil-works/pi-roam/v1/server";
import { CredentialSignIns } from "@earendil-works/pi-roam/v1/server/auth";
import { type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import type { Run } from "../contract.ts";
import { manualRun } from "../store.ts";
import { Routes } from "./plugins/phone/server.ts";
import { eventually, gate, HOUR, HOURLY, roam, type Schedule } from "./roam.ts";
import { roamWithAgents, skip, type WithAgents } from "./with-agents.ts";

const AGAIN = "Open the schedule and save it again to allow that.";
const ELSEWHERE = `Picker now runs on meadow, not orchard as when you chose it. ${AGAIN}`;
const CLOVER = { file: { sessionDefaults: { model: "meadow/clover", thinkingLevel: "low" } } };

describe("with the plugin Agents", { skip }, () => {
  let w: WithAgents;
  let r: WithAgents["r"];
  before(async () => {
    w = await roamWithAgents({ plugins: ["phone"] });
    r = w.r;
  });
  after(() => r?.close());
  afterEach(() => w.write());

  const hour = () => (Math.floor(r.now() / HOUR) + 1) * HOUR;
  /** A paused schedule of `by` that runs as `id`. */
  const runsAs = async (key: string, id = "picker", { by = r.ann, project = undefined as string | undefined } = {}): Promise<Schedule> => {
    const at = project ?? (await r.project());
    const schedule = await r.schedule(key, { agent: await w.chosen(id, at, by) }, { project: at, by });
    await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx), by);
    return schedule;
  };
  const runNow = async (schedule: Schedule, request = "a", by = r.ann) => {
    await schedule.held((held, ctx) => held.runNow({ request }, ctx), by);
    return schedule.run("done", "failed");
  };
  /** It says why, leaves no session, and asks. */
  const refused = async (key: string, schedule: Schedule, run: Run, words: string) => {
    assert.deepEqual([run.state, run.reason, run.said, run.session], ["failed", "failed", words, null]);
    assert.deepEqual([await schedule.sessions(), r.model.of(key).length], [[], 0]);
    const { why } = await r.asked(`The schedule “${key}” failed.`);
    assert.ok(why!.includes(`Reason: “${words}”`), why!);
  };
  const editor = async (project: string) => person(r.server, { name: "Ben", in: [project as never] }, context);

  describe("a run", () => {
    it("is a session of the agent, with its role text, model, thinking level and tools, made as the schedule's person", async () => {
      const project = await r.project();
      const ben = await editor(project);
      const schedule = await runsAs("as-picker", "picker", { by: ben, project });
      await schedule.held((held, ctx) => held.setStatus({ status: "active" }, ctx), ben);
      await r.at(hour());
      const run = await schedule.run("done");
      await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx), ben);
      assert.deepEqual((await schedule.sessions()).map(({ workspace, name }) => [workspace, name]), [[run.session, "Picker: as-picker"]]);
      const [asked, ...more] = r.model.of("as-picker");
      assert.equal(more.length, 0);
      assert.deepEqual([asked!.model, asked!.thinking, asked!.tools.toSorted()], ["apple", "high", ["bash", "codemode", "edit", "read"]]);
      assert.ok(asked!.system.includes(`${w.roleOf("picker")}\n\nYou run on orchard/apple, thinking high.`));
      assert.match(asked!.messages[0]!, /^user: <sender kind="plugin" plugin="oppi\.schedule" name="Schedules"\/>\n\[as-picker\] Go\.\n\n---\nThis is a run of a schedule, due /);
      const { rows } = await r.as(ben, async (ctx) => until((await ctx.get(ShareList, { workspace: run.session as WorkspaceId, thing: "" as never })).list, () => true, ctx));
      assert.deepEqual(rows.flatMap(({ party, rowHere }) => (rowHere && party.kind === "person" ? [party.person] : [])), [ben.person]);
    });

    it("has the agent's changed role, and another model of the same provider, from the next one on", async () => {
      const schedule = await runsAs("reshaped");
      w.write({ picker: { role: "ROLE-CHANGED", file: { sessionDefaults: { model: "orchard/pear", thinkingLevel: "low" } } } });
      assert.equal((await runNow(schedule)).state, "done");
      const [asked] = r.model.of("reshaped");
      assert.deepEqual([asked!.model, asked!.thinking, asked!.system.includes("ROLE-CHANGED")], ["pear", "low", true]);
    });
  });

  describe("a run that doesn't start says why, leaves no session and asks", () => {
    const GONE = "Picker: That agent isn't offered any more. Nothing was started.";
    it("when the agent is gone", async () => {
      const schedule = await runsAs("gone");
      w.write({ picker: { entry: null } });
      await refused("gone", schedule, await runNow(schedule), GONE);
    });

    it("when its file is gone, though it is offered", async () => {
      const schedule = await runsAs("fileless");
      rmSync(join(w.folder, "agents/picker.json"));
      await refused("fileless", schedule, await runNow(schedule), "Picker: picker can't start. There is no file picker.json.");
    });

    it("when it isn't offered any more", async () => {
      const schedule = await runsAs("unoffered");
      w.write({ picker: { entry: { offered: false } } });
      await refused("unoffered", schedule, await runNow(schedule), GONE);
    });

    it("when its file has another provider, until its person saves that", async () => {
      const schedule = await runsAs("elsewhere");
      w.write({ picker: CLOVER });
      await refused("elsewhere", schedule, await runNow(schedule), ELSEWHERE);
      const { version, trigger, prompt } = await schedule.definition();
      const agent = await w.chosen("picker", schedule.workspace);
      await schedule.held((held, ctx) => held.change({ version, draft: { trigger, prompt, agent } }, ctx));
      assert.deepEqual([(await schedule.definition()).version, (await schedule.definition()).agent!.provider.name], [version + 1, "meadow"]);
      await r.at(r.now() + 1_000);
      assert.equal((await runNow(schedule, "b")).state, "done");
      assert.equal(r.model.of("elsewhere")[0]!.model, "clover");
    });

    it("when a nearer provider of that name takes its place in the project", async () => {
      const schedule = await runsAs("nearer");
      const thing = await nearer(schedule.workspace, "orchard", "apple");
      await eventually("the nearer one", async () => (await w.offered(schedule.workspace)).find(({ id }) => id === "picker")?.provider.id === thing);
      await refused("nearer", schedule, await runNow(schedule), `Picker now runs on another provider named orchard than when you chose it. ${AGAIN}`);
    });

    it("when its model isn't there", async () => {
      const schedule = await runsAs("modelless");
      w.write({ picker: { file: { sessionDefaults: { model: "orchard/plum", thinkingLevel: "low" } } } });
      await refused("modelless", schedule, await runNow(schedule), "Picker runs on orchard/plum, which isn't offered there. Nothing was started.");
    });

    it("when its project was closed", async () => {
      const schedule = await runsAs("walled");
      await close(schedule.workspace);
      await refused("walled", schedule, await runNow(schedule), "Picker works in every project outside a closed one, and this one is closed. Nothing was started.");
    });

    it("when its person may no longer start sessions there, as any other run", async () => {
      const project = await r.project();
      const ben = await editor(project);
      const schedule = await runsAs("rightless", "picker", { by: ben, project });
      await r.place(project, (place, ctx) => place.setRole({ party: { kind: "person", person: ben.person }, role: "participant" }, ctx));
      const run = await runNow(schedule);
      assert.deepEqual([run.state, run.reason, run.said, run.session, await schedule.sessions(), r.model.of("rightless").length], ["failed", "rights", "Ben", null, [], 0]);
      assert.equal((await schedule.held<any>((held, ctx) => held.agentNow({}, ctx))).cant, "Ben may no longer start sessions here. Open the schedule and save it to let it act for you.");
    });

    it("when the plugin Agents is off, after it has waited for it; the page says so at once", async () => {
      const schedule = await runsAs("off");
      await w.switched(false);
      try {
        const OFF = "Picker can't start: the plugin Agents isn't on, is too old, or is just starting.";
        assert.deepEqual([await schedule.held((held, ctx) => held.agentNow({}, ctx)), await w.offered(schedule.workspace)], [{ name: "Picker", model: "", provider: "orchard", cant: OFF }, []]);
        await refused("off", schedule, await runNow(schedule), OFF);
      } finally {
        await w.switched(true);
      }
    });
  });

  describe("a start that has to wait or is cut off", () => {
    it("waits for the plugin Agents, also through a restart of Pi Roam", async () => {
      const schedule = await runsAs("waits");
      await w.switched(false);
      await schedule.held((held, ctx) => held.runNow({ request: "a" }, ctx));
      await new Promise((resolve) => setTimeout(resolve, 1_500));
      assert.deepEqual((await schedule.runs()).map(({ state }) => state), ["starting"]);
      await r.restart();
      await new Promise((resolve) => setTimeout(resolve, 1_500));
      assert.deepEqual((await schedule.runs()).map(({ state }) => state), ["starting"]);
      await w.switched(true);
      assert.equal((await schedule.run("done", "failed")).state, "done");
      assert.deepEqual([(await schedule.sessions()).length, r.model.of("waits").length], [1, 1]);
    });

    it("begins when it is due right after Pi Roam's start", async () => {
      const schedule = await runsAs("early");
      await schedule.held((held, ctx) => held.setStatus({ status: "active" }, ctx));
      await r.restart(hour());
      assert.deepEqual([(await schedule.run("done", "failed")).said, (await schedule.sessions()).length], ["Done.", 1]);
      await schedule.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
    });

    it("goes by what the schedule says once it has waited: its words and its person, and that it was moved", async () => {
      const project = await r.project();
      const ben = await editor(project);
      const [saved, moved] = [await runsAs("reread", "picker", { project }), await runsAs("carried")];
      const to = await r.project();
      await w.switched(false);
      for (const schedule of [saved, moved]) await schedule.held((held, ctx) => held.runNow({ request: "a" }, ctx));
      await new Promise((resolve) => setTimeout(resolve, 1_500));
      const { version, trigger } = await saved.definition();
      await saved.held((held, ctx) => held.change({ version, draft: { trigger, prompt: "[reread] Changed." } }, ctx), ben);
      await r.place(to, (place, ctx) => place.moveThing({ thing: moved.thing, from: moved.workspace }, ctx));
      await eventually("it in the book there", async () => (await r.schedules()).find(({ schedule }) => schedule === moved.thing)?.definition.moved);
      await w.switched(true);
      const run = await saved.run("done", "failed");
      assert.deepEqual([run.state, r.model.of("reread")[0]!.messages[0]!.includes("[reread] Changed.")], ["done", true]);
      const { rows } = await r.as(ben, async (ctx) => until((await ctx.get(ShareList, { workspace: run.session as WorkspaceId, thing: "" as never })).list, () => true, ctx));
      assert.deepEqual(rows.flatMap(({ party, rowHere }) => (rowHere && party.kind === "person" ? [party.person] : [])), [ben.person]);
      const [other] = await eventually("its end", async () => (await moved.runs()).some(({ endedAt }) => endedAt > 0) && moved.runs());
      assert.deepEqual([other!.state, other!.reason, r.model.of("carried").length], ["failed", "moved", 0]);
    });

    it("puts away a session that comes once the run was given up", async (t) => {
      const schedule = await runsAs("too-late");
      const host = Object.getPrototypeOf(r.server.host);
      const { usableRegistry } = host;
      const held = gate();
      let made = "";
      t.mock.method(host, "usableRegistry", function (this: unknown, registry: { name: string }) {
        const real = usableRegistry.call(this, registry);
        if (registry.name !== "oppi.agents.launch" || !real?.value) return real;
        const { start } = real.value;
        return { value: { ...real.value, start: async (...asked: unknown[]) => {
          const answer = await start(...asked);
          made = answer.session;
          await held.until;
          return answer;
        } } };
      });
      await schedule.held((it, ctx) => it.runNow({ request: "a" }, ctx));
      await eventually("its session", () => made !== "");
      await r.at(r.now() + 3 * HOUR);
      const run = await schedule.run("failed");
      assert.deepEqual([run.reason, run.session, await schedule.sessions()], ["limit", null, []]);
      held.open();
      t.mock.restoreAll();
      assert.equal(r.model.of("too-late").length, 0);
    });
  });

  // As a stop leaves it: Agents has the session ready, and the run hasn't heard of it.
  describe("a session Agents had ready for a run, left behind by a stop,", () => {
    const readyFor = async (schedule: Schedule) => {
      const launch: any = r.server.host.usableRegistry(plugin("oppi.agents").registry<unknown, unknown>("launch", { version: 1 }))!.value;
      const { provider } = (await schedule.definition()).agent!;
      const { session } = await launch.start({ agent: "picker", project: schedule.workspace, person: r.ann.person, request: `oppi.schedule:${manualRun(schedule.thing, "a")}`, about: "left", provider }, context);
      assert.deepEqual((await schedule.sessions()).map(({ workspace, name }) => [workspace, name]), [[session, "Picker: left"]]);
      return session as string;
    };

    it("is the run's when it is started again", async () => {
      const schedule = await runsAs("left");
      const session = await readyFor(schedule);
      const run = await runNow(schedule);
      assert.deepEqual([run.state, run.session, (await schedule.sessions()).length], ["done", session, 1]);
    });

    it("goes with a run that is refused then, for the agent or for its person", async () => {
      const gone = await runsAs("left-gone");
      await readyFor(gone);
      w.write({ picker: { entry: null } });
      await refused("left-gone", gone, await runNow(gone), "Picker: That agent isn't offered any more. Nothing was started.");
      w.write();
      const project = await r.project();
      const ben = await editor(project);
      const schedule = await runsAs("left-rightless", "picker", { by: ben, project });
      await readyFor(schedule);
      await r.place(project, (place, ctx) => place.setRole({ party: { kind: "person", person: ben.person }, role: "participant" }, ctx));
      const run = await runNow(schedule);
      assert.deepEqual([run.reason, await schedule.sessions()], ["rights", []]);
    });

    it("isn't used for another provider that was chosen since, or for another agent: the run gets its own", async () => {
      const schedule = await runsAs("left-chosen");
      const left = await readyFor(schedule);
      w.write({ picker: CLOVER });
      const agent = await eventually("Clover", async () => {
        const now = await w.chosen("picker", schedule.workspace);
        return now.provider.id !== "" && (await w.offered(schedule.workspace)).find(({ id }) => id === "picker")?.provider.name === "meadow" && now;
      });
      const { version, trigger, prompt } = await schedule.definition();
      await schedule.held((held, ctx) => held.change({ version, draft: { trigger, prompt, agent } }, ctx));
      const run = await runNow(schedule);
      assert.deepEqual([run.state, run.session === left, (await schedule.sessions()).map(({ workspace }) => workspace), r.model.of("left-chosen")[0]!.model], ["done", false, [run.session], "clover"]);
      w.write();
      const other = await runsAs("left-other");
      await readyFor(other);
      const now = await other.definition();
      await other.held(async (held, ctx) => held.change({ version: now.version, draft: { trigger: now.trigger, prompt: now.prompt, agent: await w.chosen("grower", other.workspace) } }, ctx));
      assert.equal((await runNow(other)).state, "done");
      assert.deepEqual((await other.sessions()).map(({ name }) => name), ["Grower: left-other"]);
    });

    it("goes once Agents is there, also when the schedule has no agent by then, whose run doesn't wait for it", async () => {
      const schedule = await runsAs("left-plain");
      await readyFor(schedule);
      await w.switched(false);
      await schedule.held((held, ctx) => held.runNow({ request: "a" }, ctx));
      const { version, trigger, prompt } = await schedule.definition();
      await schedule.held((held, ctx) => held.change({ version, draft: { trigger, prompt, agent: null } }, ctx));
      await r.restart();
      const run = await schedule.run("done", "failed");
      assert.deepEqual([run.state, (await schedule.sessions()).length], ["done", 2]);
      await w.switched(true);
      await eventually("the other put away", async () => (await schedule.sessions()).length === 1);
      assert.deepEqual((await schedule.sessions()).map(({ workspace, name }) => [workspace, name]), [[run.session, "left-plain"]]);
    });

    it("stays when somebody has written in it", async () => {
      const schedule = await runsAs("left-read");
      const session = await readyFor(schedule);
      await r.write(session, "[left-read] Who are you?");
      await eventually("the answer", () => r.model.of("left-read").length > 0);
      w.write({ picker: { entry: null } });
      const run = await runNow(schedule);
      assert.deepEqual([run.state, run.session, (await schedule.sessions()).length], ["failed", null, 1]);
    });
  });

  describe("a person's choice", () => {
    const code = (work: Promise<unknown>) => work.then(() => "saved", (error: any) => error.details?.message?.key ?? error.message);

    it("is refused with a model beside it, for a provider that isn't its own now, and for an agent they may not start", async () => {
      const project = await r.project();
      const agent = await w.chosen("picker", project);
      const taster = await w.chosen("taster", project);
      const [model] = await r.models("apple");
      const ben = await person(r.server, { name: "Ben", in: [project as never], role: "viewer" } as never, context);
      const make = (draft: object) => code(r.schedule("never", draft, { project }));
      assert.equal(await make({ agent, model }), "agentModel");
      assert.equal(await make({ agent: { ...agent, provider: taster.provider } }), "agentShownOther");
      w.write({ picker: { entry: { offered: false } } });
      for (const each of [agent, { ...agent, id: "nobody" }]) assert.equal(await make({ agent: each }), "agentNotHere");
      assert.deepEqual([await w.offered(project, ben), (await r.schedules()).filter(({ place }) => place === project)], [[], []]);
    });

    it("stays through a change that doesn't speak of it, goes with a no, and is a change when only its provider is another", async () => {
      const schedule = await runsAs("choices");
      const change = async (draft: object) => {
        const { version, trigger, prompt } = await schedule.definition();
        const answer = await code(schedule.held((held, ctx) => held.change({ version, draft: { trigger, prompt, ...draft } }, ctx)));
        const now = await schedule.definition();
        return [answer, now.version - version, now.agent?.id ?? null, now.agent?.provider.name];
      };
      const [model] = await r.models("apple");
      assert.deepEqual(await change({ prompt: "[choices] Dig." }), ["saved", 1, "picker", "orchard"]);
      assert.deepEqual(await change({ model }), ["agentModel", 0, "picker", "orchard"]);
      assert.deepEqual(await change({ agent: await w.chosen("picker", schedule.workspace) }), ["saved", 0, "picker", "orchard"]);
      w.write({ picker: CLOVER });
      await eventually("Clover", async () => (await w.chosen("picker", schedule.workspace)).provider.name === "meadow");
      assert.deepEqual(await change({ agent: await w.chosen("picker", schedule.workspace) }), ["saved", 1, "picker", "meadow"]);
      assert.deepEqual(await change({ agent: null, model }), ["saved", 1, null, undefined]);
      assert.equal((await schedule.definition()).model!.model, "apple");
    });
  });

  describe("the phone", () => {
    const phone = (route: string, { params = {}, body = {}, who = r.ann }: { params?: Record<string, string>; body?: unknown; who?: PagePerson } = {}): Promise<any> =>
      r.as(who, (ctx) => r.server.host.usableRegistry(Routes)!.value.routes[route]({ params, query: new URLSearchParams(), json: async () => body }, ctx));
    const words = (asked: Promise<unknown>) => asked.then(() => "it was done", (error: Error) => error.message);
    const action = (project: string, more: object) => ({ type: "new_session", workspaceId: project, prompt: "[phone] Go.", ...more });
    const ELSEWHERE_CHOSEN = "Choose the agent in Pi Roam on your computer.";

    it("names a schedule's agent and never its model, and a save there leaves it as it was decided, whatever became of it", async () => {
      const schedule = await runsAs("by-phone");
      const patch = (more: object, name = "by-phone") => words(phone("PATCH /schedules/:id", { params: { id: schedule.thing }, body: { name, trigger: HOURLY, action: action(schedule.workspace, more) } }));
      const whole = (await phone("GET /schedules/:id", { params: { id: schedule.thing } })).schedule.action;
      assert.deepEqual([whole.agentId, "model" in whole], ["picker", false]);
      const { agent } = await schedule.definition();
      // As the app sends one it knows no agent of, one that it shows, and "No saved Agent".
      const sent: object[] = [{}, { agentId: "picker", model: null, thinkingLevel: null }, { agentId: null, model: null }, { agentId: "" }];
      const save = async (at: string) => {
        for (const [count, more] of sent.entries()) {
          assert.equal(await patch({ ...more, prompt: `[by-phone] ${at} ${count}` }), "it was done");
          const now = await schedule.definition();
          assert.deepEqual([now.prompt, now.agent, now.model], [`[by-phone] ${at} ${count}`, agent, null]);
        }
      };
      await save("as chosen");
      w.write({ picker: CLOVER });
      await save("on another provider");
      w.write({ picker: { entry: null } });
      await save("gone");
      await w.switched(false);
      try {
        await save("off");
      } finally {
        await w.switched(true);
      }
      // No save was a yes to the other provider.
      w.write({ picker: CLOVER });
      await eventually("Clover", async () => (await w.chosen("picker", schedule.workspace)).provider.name === "meadow");
      await refused("by-phone", schedule, await runNow(schedule), ELSEWHERE);
    });

    it("chooses none for a schedule, and no model beside one: that is refused, and nothing is saved", async () => {
      const schedule = await runsAs("fixed-by-phone");
      const plain = await r.schedule("plain-by-phone", {}, { project: schedule.workspace });
      await plain.held((held, ctx) => held.setStatus({ status: "paused" }, ctx));
      const before = [await schedule.definition(), await plain.definition()];
      const patch = ({ thing }: Schedule, more: object) => words(phone("PATCH /schedules/:id", { params: { id: thing }, body: { name: "Another", action: action(schedule.workspace, more) } }));
      for (const [each, id] of [[schedule, "taster"], [schedule, "nobody"], [plain, "picker"]] as const) assert.equal(await patch(each, { agentId: id }), ELSEWHERE_CHOSEN);
      const model = await eventually("a model", async () => (await phone("GET /schedules/:id", { params: { id: (await r.schedule("apples", { model: (await r.models("apple"))[0]! }, { project: schedule.workspace })).thing } })).schedule.action.model);
      assert.equal(await patch(schedule, { model }), "An agent brings its own model. Leave the model out, or choose no agent.");
      assert.deepEqual([await schedule.definition(), await plain.definition()], before);
      const count = (await r.schedules()).length;
      assert.equal(await words(phone("POST /schedules", { body: { name: "New", trigger: HOURLY, action: action(schedule.workspace, { agentId: "picker" }) } })), ELSEWHERE_CHOSEN);
      assert.equal((await r.schedules()).length, count);
    });
  });

  // The phone's stand-in is an Oppi plugin from before it took agents, whose registry for them is looked for in vain.
  it("reports nothing in the background but what stops leave", () =>
    assert.deepEqual(r.errors().filter((error: any) => error.kind !== "registry_undeclared" && !(error.kind === "unbound_long" && error.waitingFor === "registry oppi.mobile.agents")), []));

  /** Gives `project` a provider of its own named `name`, with one model. */
  const nearer = async (project: string, name: string, id: string): Promise<string> => {
    const kind = "pi.providers.compatible";
    const baseUrl = r.model.providers.providers.orchard.baseUrl;
    const attempt = await r.as(undefined, async (ctx) => {
      await until((await ctx.get(OneThing, { kind: FileVaultKind.name })).thing, (thing) => thing !== "", ctx);
      return (await ctx.get(CredentialSignIns, { person: r.ann.person })).hold({ flow: kind as never, credential: { type: "api_key", key: "made-up" } as never }, ctx);
    });
    const { thing } = await r.place<any>(project, (place, ctx) => place.makeThing({ kind, name, input: { attempt, connection: { api: "openai-completions", baseUrl } } }, ctx));
    const { contract } = (await r.server.host.registry(ThingKinds, context)).value.get(kind as never)!.value;
    await r.as(r.ann, async (ctx) => ((await ctx.get(contract as never, { workspace: project, thing } as never)) as any).setModel({ model: id, definition: { id } }, ctx));
    return thing;
  };
  /** Closes `project` to agents from elsewhere: it has an Agent to agent of its own, and inherits only what its sessions need. */
  const close = async (project: string) => {
    await r.place(project, (held, ctx) => held.setShowsThings({ shown: false }, ctx));
    const rows = await r.as(r.ann, async (ctx) => (await until((await ctx.get(ThingsList, { workspace: project as WorkspaceId, kind: "" as never, from: "" })).list, () => true, ctx)).rows as any[]);
    const NEEDED = ["pi.environments.this-device", "pi.harness.codemode", "pi.sessions.agent", "pi.subagents.tools"];
    for (const row of rows) if (NEEDED.includes(row.kind) || ["orchard", "meadow"].includes(row.name)) await r.place(project, (held, ctx) => held.hideThing({ thing: row.thing, shown: true }, ctx));
    await r.place(project, (held, ctx) => held.makeThing({ kind: "pi.agent-to-agent.messages", name: "Agent to agent", input: { disabled: [] } }, ctx));
  };
});

it("without the plugin Agents nobody is offered one, and a schedule is as ever", async () => {
  const r = await roam();
  try {
    const plain = await r.schedule("plain");
    assert.deepEqual([(await plain.definition()).agent, await plain.held((held, ctx) => held.agentNow({}, ctx)), await plain.held((held, ctx) => held.agents({}, ctx))], [null, null, []]);
    await plain.held((held, ctx) => held.runNow({ request: "a" }, ctx));
    assert.equal((await plain.run("done")).state, "done");
    assert.deepEqual((await plain.sessions()).map(({ name }) => name), ["plain"]);
  } finally {
    await r.close();
  }
});
