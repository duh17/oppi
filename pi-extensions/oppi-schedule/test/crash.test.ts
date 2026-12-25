// A crash at each point of a start, on a real Pi Roam of its own: a process killed with SIGKILL and started again. Each
// ends with one run, one session and one message. The copy of the plugin it runs halts at a point the test names, so the
// kill lands there and not a moment before or after.

import assert from "node:assert/strict";
import { type ChildProcess, execFileSync, spawn } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, createHost, type Ctx, PI_WORKSPACE, Request, RequestInbox, ThingsList, until, webSocketLink, withTicks, Workspace } from "@earendil-works/pi-roam/v1";
import { WebSocket } from "@earendil-works/pi-roam/v1/server";
import { type OfferedAgent, type Run, ScheduleKind, SchedulesKind } from "../contract.ts";
import { scriptedModel } from "./model.ts";
import { AGENTS, skip as noAgents } from "./with-agents.ts";
import { copyPlugins, eventually, HOUR, HOURLY, MINUTE, ROOT, START } from "./roam.ts";

/** Where the copy halts, and the line of `start.ts` it halts before. */
const POINTS = {
  "after the claim": "      const model = keepsTo",
  "after the session is made": "      if (run.session === null) await store.made(",
  "after it is recorded": "      await sessions.root(async (own) => {\n        const control",
  "after the message is sent": '      await store.follow({ run: run.run, state: "working" }, ctx);',
};
/** The same for a schedule's agent, in `start.ts` of the plugin Agents beside this one. */
const AGENT_POINTS = {
  "once the agent's session is made": "        row = { ...row, session };",
  "once it has its role": '        row = { ...row, state: task === ""',
  "once Agents has written it down": "      return { session: sessionIn(row) };\n    };",
};
/** From a yes to the agent's knowing it: the file and the line the copy halts after. */
const YES_POINTS = {
  "once the yes is read": ["asker.ts", "    const accept = async ("],
  "in the make, before Roam's commit": ["server.ts", "      if ((await store.take({ proposal: input.proposal"],
  "once it is made": ["asker.ts", "    const finish = async ("],
  "once it is settled": ["asker.ts", "    const tell = async ("],
  "once the agent is told": ["asker.ts", "          await tell(asked, ctx);"],
} as const;
const dir = realpathSync(mkdtempSync(join(tmpdir(), "oppi-schedule-crash-")));
const data = join(dir, "pi");
const halt = join(dir, "halt");
const clock = (now: number) => writeFileSync(join(data, "clock.json"), JSON.stringify({ now }));

let model: Awaited<ReturnType<typeof scriptedModel>>;
let port: number;
let roam: ChildProcess | undefined;
let page: Awaited<ReturnType<typeof signIn>> | undefined;

/** Starts the Pi in the foreground, and signs in by the owner's link it prints. */
async function start() {
  const main = realpathSync(join(ROOT, "node_modules/@earendil-works/pi-roam/dist/pi-roam.js"));
  roam = spawn(process.execPath, [main, "server", "--dir", data, "--port", String(port)], { stdio: ["ignore", "pipe", "pipe"], env: { PATH: process.env.PATH, HOME: join(dir, "home") } });
  let said = "";
  for (const stream of [roam.stdout!, roam.stderr!]) stream.on("data", (chunk) => (said += chunk));
  page = await signIn(await eventually("the owner's link", () => (roam!.exitCode === null ? /http:\S+#\S+/.exec(said)?.[0] : assert.fail(said))));
}
/** Every process of this Pi, the server last. */
function processes(of: number): number[] {
  const all = execFileSync("ps", ["-axo", "pid=,ppid="], { encoding: "utf8" }).trim().split("\n").map((line) => line.trim().split(/\s+/).map(Number) as [number, number]);
  const below = (pid: number): number[] => [...all.filter(([, parent]) => parent === pid).flatMap(([child]) => below(child)), pid];
  return below(of);
}
/**
 * As a crash of the computer: all at once. A session's worker that outlives its server by a moment, and asks it for the
 * model's key in it, has its answer fail for good ("the link closed"): Roam's own, and still one run and one message.
 */
function crash() {
  if (roam?.pid === undefined || roam.exitCode !== null || roam.signalCode !== null) return;
  for (const pid of processes(roam.pid))
    try {
      process.kill(pid, "SIGKILL");
    } catch {
      // Gone by itself meanwhile.
    }
}
async function kill() {
  await page?.close();
  page = undefined;
  if (roam === undefined || roam.exitCode !== null || roam.signalCode !== null) return;
  const gone = new Promise((resolve) => roam!.once("exit", resolve));
  crash();
  await gone;
}
async function signIn(printed: string) {
  const link = new URL(printed);
  const answer = await fetch(`${link.origin}${link.pathname}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ token: link.hash.slice(1) }) });
  const { token } = (await answer.json()) as { token: string };
  const host = createHost({ onError: () => {} });
  host.connect(webSocketLink(new WebSocket(`${link.origin.replace("http", "ws")}/chord`, { headers: { authorization: `Bearer ${token}` } }) as never), { principal: { kind: "server" } as never }, context);
  await host.load([], context);
  const place = <T>(workspace: string, work: (place: any, ctx: Ctx) => Promise<T>) => host.root(async (ctx) => work(await ctx.get(Workspace, { workspace: workspace as never }), ctx as Ctx), context);
  return {
    make: (what: "makeWorkspace" | "makeThing", workspace: string, args: object) => place<any>(workspace, (held, ctx) => held[what](args, ctx)),
    sessions: (workspace: string) => place(workspace, async (held, ctx) => ((await until(held.children, () => true, ctx)) as any).rows as { workspace: string; name: string }[]),
    schedule: <T>(workspace: string, thing: string, work: (held: any, ctx: Ctx) => Promise<T>) =>
      host.root(async (ctx) => work(await ctx.get(ScheduleKind.contract, { workspace: workspace as never, thing: thing as never }), ctx as Ctx), context),
    /** Answers the question with `words` in it, once it is there. */
    answer: (words: string, text: string) =>
      eventually(`a question with ${words}`, () =>
        host.root(async (ctx) => {
          const { rows } = await (await ctx.get(RequestInbox, {})).actionablePage({ limit: 100 }, ctx);
          const found = rows.find(({ input }) => String((input as { question?: string }).question).includes(words));
          if (found === undefined) return false;
          await withTicks(await ctx.get(Request, { request: found.request }), "respond")!.answer({ answer: { text } }, ctx);
          return true;
        }, context)),
    things: (workspace: string) => host.root(async (ctx) => (await until((await ctx.get(ThingsList, { workspace: workspace as never, kind: ScheduleKind.name, from: "here" })).list, () => true, ctx)).rows, context),
    /** The agents that may be started in `workspace`. */
    agents: (workspace: string) => host.root(async (ctx) => {
      const { rows } = await until((await ctx.get(ThingsList, { workspace: PI_WORKSPACE, kind: SchedulesKind.name, from: "" })).list, (now) => now.rows.length > 0, ctx);
      return (await ctx.get(SchedulesKind.contract, { workspace: PI_WORKSPACE, thing: rows[0]!.thing as never }) as any).agents({ workspace }, ctx) as Promise<OfferedAgent[]>;
    }, context),
    waiting: () => host.root(async (ctx) => (await (await ctx.get(RequestInbox, {})).actionablePage({ limit: 100 }, ctx)).rows.length, context),
    close: () => host.close(context),
  };
}

before(async () => {
  model = await scriptedModel();
  for (const made of [data, join(dir, "home"), join(data, "plugins")]) mkdirSync(made, { recursive: true, mode: 0o700 });
  writeFileSync(join(data, "models.json"), JSON.stringify(model.providers));
  clock(START);
  copyPlugins(join(data, "plugins"), "clock");
  const plugin = (name: string) => join(data, "plugins/schedule", name);
  let code = readFileSync(plugin("start.ts"), "utf8");
  for (const [point, line] of Object.entries(POINTS)) {
    assert.equal(code.split(line).length, 2, `start.ts has one line to halt at ${point}`);
    code = code.replace(line, () => `      await haltAt(${JSON.stringify(point)});\n${line}`);
  }
  writeFileSync(plugin("start.ts"), `import { haltAt } from "./halt.ts";\n${code}`);
  for (const [point, [name, line]] of Object.entries(YES_POINTS)) {
    const lines = readFileSync(plugin(name), "utf8").split("\n");
    const at = lines.findIndex((each) => each.startsWith(line));
    assert.ok(at >= 0, `${name} has a line to halt at ${point}`);
    lines.splice(at + 1, 0, `await haltAt(${JSON.stringify(point)});`);
    writeFileSync(plugin(name), lines.join("\n"));
  }
  for (const name of new Set(Object.values(YES_POINTS).map(([each]) => each))) writeFileSync(plugin(name), `import { haltAt } from "./halt.ts";\n${readFileSync(plugin(name), "utf8")}`);
  const halts = `import { readFileSync, writeFileSync } from "node:fs";
export const haltAt = async (point: string) => {
  let asked = "";
  try { asked = readFileSync(${JSON.stringify(halt)}, "utf8"); } catch {}
  if (asked !== point) return;
  writeFileSync(${JSON.stringify(`${halt}ed`)}, "");
  await new Promise(() => {});
};
`;
  writeFileSync(plugin("halt.ts"), halts);
  if (!noAgents) {
    const { writeWorld } = await import("../../oppi-agents/test/orchard.ts");
    const [agents, folder] = [join(data, "plugins/agents"), join(dir, "agents")];
    cpSync(AGENTS, agents, { recursive: true, filter: (path) => !/\/(node_modules|test)$/.test(path) });
    let starts = readFileSync(join(agents, "start.ts"), "utf8");
    for (const [point, line] of Object.entries(AGENT_POINTS)) {
      assert.equal(starts.split(line).length, 2, `Agents' start.ts has one line to halt at ${point}`);
      starts = starts.replace(line, () => `await haltAt(${JSON.stringify(point)});\n${line}`);
    }
    writeFileSync(join(agents, "start.ts"), `import { haltAt } from "./halt.ts";\n${starts}`);
    writeFileSync(join(agents, "halt.ts"), halts);
    mkdirSync(folder);
    writeWorld(folder);
    writeFileSync(join(data, "oppi.agents.json"), JSON.stringify({ folder }));
  }
  port = await new Promise((resolve) => {
    const free = createServer().listen(0, "127.0.0.1", () => {
      const { port: found } = free.address() as { port: number };
      free.close(() => resolve(found));
    });
  });
  await start();
});
// Also when the test itself is stopped.
process.once("SIGTERM", () => process.exit(1));
process.once("exit", crash);
after(async () => {
  await kill();
  model?.close();
  rmSync(dir, { recursive: true, force: true });
});

let now = START;
const picker = async (workspace: string) => {
  const { id, provider } = await eventually("Picker", async () => (await page!.agents(workspace)).find(({ name }) => name === "Picker"));
  return { id, provider };
};
/** Each kind of start, with where it is cut off. */
const STARTS = [
  ...Object.keys(POINTS).map((point) => ({ point, agent: false })),
  ...[...Object.keys(AGENT_POINTS), ...Object.keys(POINTS).slice(1)].map((point) => ({ point, agent: true })),
];
describe("a crash in the middle of a start", () => {
  for (const [index, { point, agent }] of STARTS.entries())
    it(`${point}${agent ? ", as a saved agent" : ""}: one run, one session, one message`, { skip: agent && noAgents }, async () => {
      const key = `crash-${index}`;
      const folder = join(dir, key);
      mkdirSync(folder);
      const { workspace } = await page!.make("makeWorkspace", PI_WORKSPACE, { kind: "pi.coding.project", name: key, input: { folder } });
      const { thing } = await page!.make("makeThing", workspace, { kind: ScheduleKind.name, name: key, input: { trigger: HOURLY, prompt: `[${key}] Go.`, ...(agent ? { agent: await picker(workspace) } : {}) } });
      writeFileSync(halt, point);
      now += HOUR;
      const due = now;
      clock(now);
      await eventually("the halt", () => existsSync(`${halt}ed`));
      await kill();
      for (const file of [halt, `${halt}ed`]) rmSync(file);
      // Later than its time limit: the start is tried again all the same, and its words are others ("It starts late").
      now += 3 * HOUR - MINUTE;
      clock(now);
      // Its other times passed while it was down; the run cut off is what counts here.
      await start();
      const runs = await eventually("its end", () =>
        page!.schedule(workspace, thing, async (held, ctx) => {
          const all = (await until<any>(held.runs, () => true, ctx)) as Run[];
          return all.some(({ state }) => state === "done" || state === "failed") && all;
        }),
      );
      await page!.schedule(workspace, thing, (held, ctx) => held.setStatus({ status: "paused" }, ctx));
      const sessions = await page!.sessions(workspace);
      const ran = runs.filter(({ state }) => state !== "skipped");
      assert.deepEqual(ran.map(({ at, state, said, session }) => [at, state, said, session]), [[due, "done", "Done.", sessions[0]!.workspace]]);
      assert.equal(sessions.length, 1);
      const messages = model.of(key).at(-1)!.messages.filter((message) => message.startsWith("user:"));
      assert.equal(messages.length, 1);
      if (agent) assert.deepEqual([sessions[0]!.name, model.of(key).at(-1)!.system.includes("ROLE-PICKER")], [`Picker: ${key}`, true]);
      now += MINUTE;
    });
});

describe("a crash between a person's yes and the agent's knowing it", () => {
  for (const [index, point] of Object.keys(YES_POINTS).entries())
    it(`${point}: one schedule, made as shown, and one message`, async () => {
      const key = `yes-${index}`;
      const folder = join(dir, key);
      mkdirSync(folder);
      const { workspace } = await page!.make("makeWorkspace", PI_WORKSPACE, { kind: "pi.coding.project", name: key, input: { folder } });
      const proposal = { name: `Made ${index}`, trigger: { type: "cron", expression: "0 0 1 1 *", timeZone: "UTC" }, prompt: "Look for frost." };
      model.plan(key, { code: `return await tools.oppi__schedule__schedule__propose(${JSON.stringify(proposal)})` }, { say: "Proposed." });
      const { thing } = await page!.make("makeThing", workspace, { kind: ScheduleKind.name, name: key, input: { trigger: { type: "at", at: now + 100 * HOUR, timeZone: "UTC" }, prompt: `[${key}] Go.` } });
      await page!.schedule(workspace, thing, (held, ctx) => held.runNow({ request: "go" }, ctx));
      writeFileSync(halt, point);
      await page!.answer(`New schedule: “${proposal.name}”?\n`, "Yes, run it");
      await eventually("the halt", () => existsSync(`${halt}ed`));
      await kill();
      for (const file of [halt, `${halt}ed`]) rmSync(file);
      await start();
      const told = () => model.of(key).at(-1)!.messages.filter((message) => message.startsWith("user:") && message.includes("Your proposal"));
      await eventually("the agent told", () => told().length > 0);
      const made = (await page!.things(workspace)).filter((each) => each.thing !== thing);
      assert.deepEqual(made.map(({ name }) => name), [proposal.name]);
      assert.match(told()[0]!, new RegExp(`yes\\. .*${made[0]!.thing}`, "s"));
      const definition = await page!.schedule(workspace, made[0]!.thing, async (held, ctx) => until<any>(held.definition, () => true, ctx));
      assert.deepEqual([definition.prompt, definition.trigger, definition.status], [proposal.prompt, proposal.trigger, "active"]);
      assert.deepEqual([told().length, await page!.waiting()], [1, 0]);
    });
});
