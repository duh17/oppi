#!/usr/bin/env bun
// Brings schedules from an Oppi server into Pi Roam, one at a time. It only reads from Oppi, through the `oppi` command,
// and does everything in Pi Roam as the owner signed in there, by Roam's own API.
import { execFile } from "node:child_process";
import { resolve } from "node:path";
import { createInterface } from "node:readline/promises";
import { parseArgs, promisify } from "node:util";
import { BACKGROUND_CONTEXT as context, createHost, type Ctx, idOf, isChordError, PI_WORKSPACE, RolePlaces, SIGN_OUT_PATH, ThingsList, until, webSocketLink, withTicks, Workspace, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { ModelChoice } from "@earendil-works/pi-roam/v1/harness";
import { SessionModels } from "@earendil-works/pi-roam/v1/providers";
import { SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { type Entry, type OfferedAgent, ScheduleKind, SchedulesKind, type Trigger } from "../contract.ts";
import { oneLine, unseenIn, whenOf } from "../proposal-text.ts";
import { wordsOf } from "../refusals.ts";
import type { ScheduleId } from "../store.ts";
import { next, wrongWith } from "../times.ts";
import { stamp } from "../words.ts";

const USAGE = `Brings schedules from Oppi into Pi Roam, one at a time. It changes nothing in Oppi.

  bun scripts/from-oppi.ts show --dir <data folder>
  bun scripts/from-oppi.ts make <schedule> --project <project> [--private] --dir <data folder>
  bun scripts/from-oppi.ts switch <schedule> --dir <data folder>

  --dir      the data folder of the Pi Roam to bring them to; "pi-roam paths" says where it is
  --project  its name there, or "Orchard › Greenhouse" when several have that name
  --private  only into a project that is Private in Pi Roam, itself or by a place above it, and only with the model Oppi runs it on`;

/** A module of Pi Roam that plugins aren't given; `/v1` stands in `dist/src/api/v1`. */
const inner = (path: string): Promise<any> => import(new URL(`../../../${path}`, import.meta.resolve("@earendil-works/pi-roam/v1")).href);

/** Something to tell whoever runs this, in words. */
class Stop extends Error {}

/** A schedule as `oppi schedule get --json` answers it (`AgentSchedule` in Oppi's server). */
type OppiSchedule = {
  readonly id: string;
  readonly name: string;
  readonly status: "active" | "paused" | "archived";
  readonly trigger: Trigger;
  readonly action: {
    readonly type: "new_session" | "existing_session";
    readonly workspaceId: string;
    readonly prompt: string;
    readonly agentId?: string;
    readonly model?: string;
    readonly thinkingLevel?: ModelChoice["thinking"];
    readonly worktreeId?: string;
    readonly name?: string;
    readonly engine?: string;
  };
  readonly createdAt: number;
};

async function oppi<T>(...args: string[]): Promise<T> {
  const answer = await promisify(execFile)("oppi", [...args, "--json"], { maxBuffer: 64 * 1024 * 1024 }).catch((error: { code?: unknown; stdout?: string }) => {
    if (error.code === "ENOENT") throw new Stop('There is no "oppi" command here. Run this on the computer of your Oppi server.');
    return { stdout: error.stdout ?? "" };
  });
  let said: { ok?: boolean; data?: T; error?: { message?: string } };
  try {
    said = JSON.parse(answer.stdout);
  } catch {
    throw new Stop(`"oppi ${args.join(" ")}" gave no answer this can read.`);
  }
  if (!said.ok || said.data === undefined) throw new Stop(`Oppi says: ${oneLine(said.error?.message ?? "it failed")}`);
  return said.data;
}
const oppiSchedule = async (schedule: string) => (await oppi<{ schedule: OppiSchedule }>("schedule", "get", schedule)).schedule;
const oppiProjects = async () => new Map((await oppi<{ workspaces: { id: string; name?: string }[] }>("workspace", "list")).workspaces.map(({ id, name }) => [id, name ?? id]));

/** What Oppi has of a saved agent; where it doesn't say, `told` is false and the name is the agent's id. */
type OppiAgent = { readonly name: string; readonly model?: string | undefined; readonly told: boolean };
const oppiAgent = async (id: string): Promise<OppiAgent> => {
  const found = await oppi<{ agent: { name: string; definition?: { sessionDefaults?: { model?: string } } } }>("agent", "get", id).catch((error: unknown) => {
    if (error instanceof Stop) return undefined;
    throw error;
  });
  return { name: oneLine(found?.agent.name ?? id), model: found?.agent.definition?.sessionDefaults?.model, told: found !== undefined };
};

type Place = { readonly workspace: WorkspaceId; readonly name: string; readonly path: string; readonly above: readonly WorkspaceId[] };

/** Runs `work` signed in to the Pi Roam with data folder `dir`, and signs out again. */
async function inRoam<T>(dir: string, work: (roam: ReturnType<typeof roamOf>) => Promise<T>): Promise<T> {
  // Roam's own way to its server, as its command uses it: it starts nothing, and no other user can take it.
  const { askServer } = await inner("src/local-socket.js");
  const { answer }: { answer?: { kind: string; value?: unknown } } = await askServer(resolve(dir), { kind: "command", name: "owner-link" }, 5_000);
  if (answer?.kind !== "answer") throw new Stop(`No Pi Roam runs on ${resolve(dir)}. Start it, or give its data folder with --dir.`);
  const link = new URL(String(answer.value));
  const signedIn = await fetch(`${link.origin}${link.pathname}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ token: link.hash.slice(1) }) });
  const { token } = (await signedIn.json()) as { token?: string };
  if (token === undefined) throw new Stop("Pi Roam did not let this sign in.");
  const headers = { authorization: `Bearer ${token}` };
  const host = createHost({ onError: () => {} });
  try {
    host.connect(webSocketLink(new WebSocket(`${link.origin.replace("http", "ws")}/chord`, { headers } as never) as never), { principal: { kind: "server" } }, context);
    await host.load([], context);
    return await host.root((ctx) => work(roamOf(ctx as Ctx)), context);
  } finally {
    await host.close(context);
    await fetch(`${link.origin}${SIGN_OUT_PATH}`, { method: "POST", headers });
  }
}

function roamOf(ctx: Ctx) {
  /** The projects the owner may make a schedule in. */
  const places = async (): Promise<Place[]> => {
    const { list } = await ctx.get(RolePlaces, { under: PI_WORKSPACE, kind: "", containers: true, makes: ScheduleKind.name, activity: false });
    return (await until(list, () => true, ctx)).rows
      .filter(({ path }) => path.length > 1)
      .map(({ workspace, name, path }) => ({ workspace, name, path: [...path.slice(1, -1).map((step) => step.name), name].join(" › "), above: path.slice(0, -1).map((step) => step.workspace) }));
  };
  const isPrivate = async (workspace: WorkspaceId) => {
    const info = (await ctx.get(Workspace, { workspace })).info.value;
    return info.present && info.private;
  };
  /** The providers whose models a new session in `workspace` may use, the nearest first, as Roam's own model picker holds them. */
  const offered = async (workspace: WorkspaceId) => {
    const { complete, listed } = await ctx.get(SessionModels, { workspace, agents: "new" });
    await until(complete, (all) => all, ctx);
    const { rows } = await until(listed, () => true, ctx);
    const { ModelProviderModels } = await inner("plugins/providers/own.js");
    return Promise.all(rows.toReversed().map(async ({ provider, name }) => {
      const held: any = await ctx.get(ModelProviderModels, { provider });
      const models: any = await until(held.models, () => true, ctx);
      return { provider, name, providerName: held.providerName.value as string, models: models.rows.map(({ model }: { model: string }) => model) as string[] };
    }));
  };
  const book = async () => {
    const { rows } = await until((await ctx.get(ThingsList, { workspace: PI_WORKSPACE, kind: SchedulesKind.name, from: "" })).list, () => true, ctx);
    if (rows[0] === undefined) throw new Stop("This Pi Roam has no Schedules. Install the plugin there first.");
    return withTicks(await ctx.get(SchedulesKind.contract, { workspace: PI_WORKSPACE, thing: rows[0].thing as never }), "read")!;
  };
  return {
    places,
    isPrivate: async ({ workspace, above }: Place) => (await Promise.all([workspace, ...above].map(isPrivate))).some(Boolean),
    /** The model Oppi calls `<provider>/<model>`, if a new session in `workspace` may use it: the nearest provider's. */
    model: async (workspace: WorkspaceId, wanted: string) => {
      const slash = wanted.indexOf("/");
      const [provider, model] = [wanted.slice(0, slash), wanted.slice(slash + 1)];
      // "Anthropic", or for a provider of one's own the name given to it.
      const found = (await offered(workspace)).find(({ name, providerName, models }) => [providerName, name].some((each) => each.toLowerCase().replaceAll(/[^a-z0-9]+/g, "-") === provider) && models.includes(model));
      return found && { provider: found.provider, model: model as ModelChoice["model"] };
    },
    /** The model a run in `workspace` gets when its schedule names none, and its provider, in words; by the rule of `start.ts`. */
    usual: async (workspace: WorkspaceId) => {
      const { rows } = await until((await ctx.get(ThingsList, { workspace, kind: SessionDefaultsKind.name, from: "" })).list, () => true, ctx);
      const nearest = rows.findLast(({ hidden }) => !hidden);
      const defaults = nearest && withTicks(await ctx.get(SessionDefaultsKind.contract, { workspace, thing: idOf(SessionDefaultsKind, nearest)! }), "read");
      const chosen = defaults?.defaults.value.model;
      const providers = await offered(workspace);
      const from = providers.find(({ provider, models }) => (chosen ? provider === chosen.provider : models.length > 0));
      const model = chosen?.model ?? from?.models[0];
      if (model === undefined) return "it has none";
      const provider = from === undefined ? "a provider it doesn't offer" : from.name === from.providerName ? from.name : `${from.name} (${from.providerName})`;
      return `now ${oneLine(model)} from ${oneLine(provider)}`;
    },
    entries: async (): Promise<Entry[]> => (await book()).entries({}, ctx),
    /** The saved agents the owner may start in `workspace`. */
    agents: async (workspace: WorkspaceId): Promise<OfferedAgent[]> => (await book()).agents({ workspace }, ctx),
    make: async (place: Place, name: string, input: object) => (await ctx.get(Workspace, { workspace: place.workspace })).makeThing!({ kind: ScheduleKind.name, name, input: input as never }, ctx),
    offInOppi: async ({ workspace, schedule }: Entry) => {
      const edit = withTicks(await ctx.get(ScheduleKind.contract, { workspace, thing: schedule as ScheduleId }), "edit");
      if (edit === undefined) throw new Stop("You may not change that schedule in Pi Roam.");
      await edit.offInOppi({}, ctx);
    },
  };
}
type Roam = ReturnType<typeof roamOf>;

const STATUS = { active: "on in Oppi", paused: "paused in Oppi", archived: "archived in Oppi" } as const;
const from = (entries: readonly Entry[], { id }: OppiSchedule) => entries.find(({ definition }) => definition.oppi === id);

/** What `schedule` becomes in `place`, or, while none is chosen, wherever it goes. */
async function plan(schedule: OppiSchedule, oppiProject: string, place: Place | undefined, roam: Roam, now: number) {
  const { trigger, action, createdAt } = schedule;
  const theirs = action.agentId === undefined ? undefined : await oppiAgent(action.agentId);
  const agent = theirs && place && (await roam.agents(place.workspace)).find(({ name }) => name === theirs.name);
  /** What Oppi runs it on; undefined: something nothing here knows, for the reason in `unknown`. */
  const wanted = action.model ?? theirs?.model;
  const unknown = wanted !== undefined ? undefined : `${theirs === undefined ? "It names no model in Oppi" : theirs.told ? `Neither it nor the agent “${theirs.name}” names a model in Oppi` : `Oppi doesn't say what the agent “${theirs.name}” has`}, so it isn't known here what it runs on there.`;
  const model = agent || action.model === undefined || place === undefined ? undefined : await roam.model(place.workspace, action.model);
  const otherModel = place !== undefined && wanted !== undefined && (agent ? agent.model !== wanted : model === undefined);
  const unseen = Object.entries({ name: schedule.name, prompt: action.prompt.replaceAll("\r\n", "\n") }).flatMap(([what, text]) => {
    const found = unseenIn(text);
    return found === undefined ? [] : [`Its ${what} has ${found}.`];
  });
  const wrong = wrongWith(trigger);
  const times: number[] = [];
  if (wrong === undefined) for (let at = next(trigger, now, now); at !== undefined && times.length < 3; at = next(trigger, at, now)) times.push(at);
  const inOppi = trigger.type === "every" ? next(trigger, now, createdAt) : undefined;
  const past = trigger.type === "at" && trigger.at <= now;
  const unfit = [
    wrong && `Its times can't be read here: ${wrong}`,
    past && "Its one time is past, so it can't be made.",
    inOppi !== undefined && `Its interval counts from when it is made here, so it runs at other times than in Oppi, where the next is ${stamp(inOppi, trigger.timeZone)}.`,
    action.type === "existing_session" && "In Oppi it writes in a session there is. Here each run starts a new session, which knows nothing of that one.",
    theirs && !agent && (place === undefined
      ? `In Oppi the saved agent “${theirs.name}” runs it. With a project chosen, this says whether it can here.`
      : `In Oppi the saved agent “${theirs.name}” runs it. There is none of that name here that you may start in this project: what it is told has to be in the project or the prompt.`),
    agent && action.thinkingLevel !== undefined && `Its own thinking level, ${action.thinkingLevel}, doesn't come over: the agent has one.`,
    action.worktreeId !== undefined && `In Oppi it runs in the worktree “${oneLine(action.worktreeId)}”. Here it runs in the project's own folder.`,
    otherModel && agent && `In Oppi it runs on ${oneLine(wanted!)}. Here the agent brings its own: ${agent.model}, from ${agent.provider.name}.`,
    otherModel && !agent && `${action.model === undefined ? `In Oppi that agent runs on ${oneLine(wanted!)}.` : `The project doesn't offer the model ${oneLine(wanted!)}.`} It would run with the project's own: ${await roam.usual(place!.workspace)}.`,
    unknown && `${unknown} The model may differ.`,
    action.engine !== undefined && `Oppi starts it on the engine “${oneLine(action.engine)}”. Pi Roam has only its own.`,
    action.name !== undefined && `Its sessions are named like the schedule, not “${oneLine(action.name)}”.`,
    ...unseen,
  ].filter((words): words is string => typeof words === "string");
  const thinking = action.thinkingLevel ?? "medium";
  const modelText = agent ? `${agent.model}, from ${agent.provider.name}, as the agent has it` : model ? `${action.model}, thinking ${thinking}` : action.model !== undefined && place === undefined ? `${oneLine(action.model)}, if the project offers it` : "the project's own";
  return {
    possible: wrong === undefined && !past,
    otherModel,
    unknown,
    unseen: unseen.length > 0,
    input: { trigger, prompt: action.prompt, model: model ? { ...model, thinking } : null, ...(agent ? { agent: { id: agent.id, provider: agent.provider } } : {}), oppi: schedule.id },
    text: [
      `${oneLine(schedule.name)}  (${schedule.id}, ${STATUS[schedule.status]})`,
      `  Project  ${place ? oneLine(place.path) : `${oneLine(oppiProject)} in Oppi; none, or several, of that name here: choose with --project`}`,
      `  When     ${whenOf(trigger, now)}`,
      `  Next     ${times.length === 0 ? "never" : `${times.map((at) => stamp(at, trigger.timeZone)).join("; then ")}${trigger.type === "every" ? ", if made now" : ""}`}`,
      ...(agent ? [`  Agent    ${agent.name}`] : []),
      `  Model    ${modelText}`,
      ...(unfit.length > 0 ? ["  Doesn't fit", ...unfit.map((words) => `  - ${words}`)] : []),
    ].join("\n"),
  };
}

const stands = ({ name, place, definition }: Entry) => `“${oneLine(name)}” in ${oneLine(place)}, ${definition.status}${definition.waitsForOppi ? ", until switch" : ""}`;

async function show(roam: Roam): Promise<void> {
  const { schedules } = await oppi<{ schedules: { id: string }[] }>("schedule", "list");
  const [projects, places, entries] = [await oppiProjects(), await roam.places(), await roam.entries()];
  const now = Date.now();
  for (const { id } of schedules) {
    const schedule = await oppiSchedule(id);
    const project = projects.get(schedule.action.workspaceId) ?? schedule.action.workspaceId;
    const same = places.filter(({ name }) => name === project);
    const { text } = await plan(schedule, project, same.length === 1 ? same[0] : undefined, roam, now);
    const made = from(entries, schedule);
    console.log(`${text}${made ? `\n  Is here  ${stands(made)}` : ""}\n`);
  }
  console.log(schedules.length === 0 ? "Oppi has no schedules." : "Nothing was made. Bring one over with: make <schedule> --project <project>");
}

/** Shown whole, and without anything that would write over it. */
const visible = (prompt: string) => prompt.replaceAll("\r\n", "\n").replace(/(?![\n\t])[\p{Cc}\p{Cf}]/gu, "�").split("\n").map((line) => `  │ ${line}`).join("\n");

async function make(roam: Roam, wanted: string, project: string, onlyPrivate: boolean, dir: string): Promise<void> {
  const schedule = await oppiSchedule(wanted);
  const made = from(await roam.entries(), schedule);
  if (made) return console.log(`It is here already: ${stands(made)}. Nothing was made.`);
  const found = (await roam.places()).filter(({ workspace, name, path }) => [workspace as string, name, path].includes(project));
  const [place] = found;
  if (place === undefined) throw new Stop(`There is no project “${project}” in Pi Roam that you may make schedules in.`);
  if (found.length > 1) throw new Stop(`Several projects have that name. Say which: ${found.map(({ path }) => `“${path}”`).join(", ")}.`);
  if (onlyPrivate && !(await roam.isPrivate(place))) throw new Stop(`“${place.path}” isn't Private in Pi Roam, and nothing above it is. Nothing was made.`);
  const { possible, otherModel, unknown, unseen, input, text } = await plan(schedule, project, place, roam, Date.now());
  console.log(`${text}\n  Prompt\n${visible(schedule.action.prompt)}\n`);
  if (!possible) throw new Stop("It can't be made here as it is. Nothing was made.");
  if (onlyPrivate && unknown) throw new Stop(`${unknown} With --private it isn't made then. Nothing was made.`);
  if (onlyPrivate && otherModel) throw new Stop("With --private it isn't made for another model than its own in Oppi. Nothing was made.");
  // A "y" from habit doesn't send on what its person can't have read.
  const confirm = onlyPrivate && unseen;
  const ask = createInterface({ input: process.stdin, output: process.stdout });
  const closed = new Promise<string>((done) => ask.once("close", () => done("")));
  const said = await Promise.race([ask.question(confirm ? 'It has what you may not see, as said above. To make it all the same, paused, type "anyway": ' : "Make this one in Pi Roam, paused? (y/n) "), closed]);
  ask.close();
  if (!(confirm ? /^anyway$/i : /^y(es)?$/i).test(said.trim())) return console.log("\nNothing was made.");
  await roam.make(place, schedule.name, input);
  const pause = schedule.status === "active" ? [`  oppi schedule pause ${schedule.id}`] : [];
  console.log(["Made, paused. To let it run here instead of in Oppi:", ...pause, `  bun scripts/from-oppi.ts switch ${schedule.id} --dir ${JSON.stringify(dir)}`, "Then press Resume on its page."].join("\n"));
}

async function switchOver(roam: Roam, wanted: string): Promise<void> {
  const schedule = await oppiSchedule(wanted);
  const made = from(await roam.entries(), schedule);
  if (made === undefined) throw new Stop(`“${oneLine(schedule.name)}” isn't in Pi Roam yet. Bring it over with make first.`);
  if (!made.definition.waitsForOppi) return console.log(`It may run here already: ${stands(made)}.`);
  // Anything but a clear "off" leaves it waiting.
  if (schedule.status !== "paused" && schedule.status !== "archived") throw new Stop(`It is still on in Oppi, so it stays paused here. Turn it off there first:\n  oppi schedule pause ${schedule.id}`);
  await roam.offInOppi(made);
  console.log(`It is ${schedule.status} in Oppi. “${oneLine(made.name)}” may run in Pi Roam now: press Resume on its page. Leave it off in Oppi, or it runs twice.`);
}

async function main(): Promise<void> {
  const { values, positionals } = parseArgs({ allowPositionals: true, options: { dir: { type: "string" }, project: { type: "string" }, private: { type: "boolean", default: false }, help: { type: "boolean", default: false } } });
  const [command, schedule, ...more] = positionals;
  const { dir, project, help } = values;
  if (help) return console.log(USAGE);
  let work: ((roam: Roam, dir: string) => Promise<void>) | undefined;
  if (more.length === 0) {
    if (command === "show" && schedule === undefined) work = show;
    if (command === "make" && schedule && project) work = (roam, dir) => make(roam, schedule, project, values.private, dir);
    if (command === "switch" && schedule) work = (roam) => switchOver(roam, schedule);
  }
  if (work === undefined) throw new Stop(USAGE);
  if (!dir) throw new Stop(`Say which Pi Roam, with --dir.\n\n${USAGE}`);
  await inRoam(dir, (roam) => work(roam, dir));
}

try {
  await main();
} catch (error) {
  const words = error instanceof Stop ? error.message : (wordsOf(error) ?? (isChordError(error) || error instanceof Error ? `It didn't work: ${error.message}` : String(error)));
  console.error(words);
  process.exitCode = 1;
}
