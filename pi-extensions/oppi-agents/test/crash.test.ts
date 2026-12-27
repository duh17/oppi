// A crash at each point of an agent's start, on a real Pi Roam of its own: a process killed with SIGKILL and started
// again. The copy of the plugin it runs halts at a point the test names, so the kill lands there and not a moment before
// or after. Each ends with one session, with its role and tools, and one message.

import assert from "node:assert/strict";
import { type ChildProcess, execFileSync, spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, createHost, type Ctx, idOf, PI_WORKSPACE, ThingsList, until, webSocketLink, withTicks, Workspace } from "@earendil-works/pi-roam/v1";
import { WebSocket } from "@earendil-works/pi-roam/v1/server";
import { AgentConversation, ROOT_MAIN } from "@earendil-works/pi-roam/v1/sessions";
import { AgentsKind } from "../contract.ts";
import { scriptedModel } from "./model.ts";
import { roleOf } from "./orchard.ts";
import { copyPlugin, eventually, ROOT, rolesIn } from "./roam.ts";

/** Where the copy halts, the line of `start.ts` it halts before, and whether the message was decided by then. */
const POINTS = [
  ["once the request is written", "        const { workspace: session } = (await asAsker(", false],
  ["once the session is made", "        row = { ...row, session };", false],
  ["once that is stored", "        await asServer(async (root) => {\n          // Roam takes", false],
  ["once it has its tools", "          await (await root.get(Role,", false],
  ["once it has its role", '        row = { ...row, state: task === ""', false],
  ["once its message is decided", '      if (row.state === "sending")\n', true],
  ["once that is sent", '      await store.started(row, ctx);', true],
] as const;
/** The same for its end being told, in `reports.ts`. */
const END_POINTS = [
  ["before its end is told", "        await control.send({ text, entry"],
  ["once its end is told", "        await store.told({ session, outcome"],
] as const;
const dir = realpathSync(mkdtempSync(join(tmpdir(), "oppi-agents-crash-")));
const data = join(dir, "pi");
const halt = join(dir, "halt");

let model: Awaited<ReturnType<typeof scriptedModel>>;
let roam: ChildProcess | undefined;
let page: Awaited<ReturnType<typeof signIn>> | undefined;

/** Starts the Pi in the foreground, at any port, and signs in by the owner's link it prints. */
async function start() {
  const main = realpathSync(join(ROOT, "node_modules/@earendil-works/pi-roam/dist/pi-roam.js"));
  roam = spawn(process.execPath, [main, "server", "--dir", data, "--port", "0"], { stdio: ["ignore", "pipe", "pipe"], env: { PATH: process.env.PATH, HOME: join(dir, "home"), NODE_OPTIONS: process.env.NODE_OPTIONS } });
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
/** As a crash of the computer: all at once. */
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
  const root = <T>(work: (ctx: Ctx) => Promise<T>) => host.root((ctx) => work(ctx as Ctx), context);
  const place = <T>(workspace: string, work: (place: any, ctx: Ctx) => Promise<T>) => root(async (ctx) => work(await ctx.get(Workspace, { workspace: workspace as never }), ctx));
  const talk = (session: string, tick: string) => async (ctx: Ctx) => (withTicks as any)(await ctx.get(AgentConversation, { session: session as never, conversation: ROOT_MAIN }), tick);
  const agents = async (ctx: Ctx): Promise<any> => {
    const { rows } = await until((await ctx.get(ThingsList, { workspace: PI_WORKSPACE, kind: AgentsKind.name, from: "" })).list, (now) => now.rows.length > 0, ctx);
    return ctx.get(AgentsKind.contract, { workspace: PI_WORKSPACE, thing: idOf(AgentsKind, rows[0]!)! });
  };
  return {
    place,
    project: async (name: string): Promise<string> => {
      mkdirSync(join(dir, name));
      return place(PI_WORKSPACE, async (pi, ctx) => (await pi.makeWorkspace({ kind: "pi.coding.project", name, input: { folder: join(dir, name) } }, ctx)).workspace);
    },
    sessions: (project: string) => place(project, async (held, ctx) => ((await until<any>(held.children, () => true, ctx)).rows as { workspace: string; name: string }[])),
    /** As a person does on the page, once the models are there. */
    make: (name: string, more: object): Promise<string> => eventually(`${name} made`, () => root(async (ctx) => (await (await agents(ctx)).make({ request: name, fields: { name, role: roleOf(name), ...more } }, ctx)).agent as string).catch(() => false)),
    start: (name: string, project: string, request = "r") => root(async (ctx) => {
      const held = await agents(ctx);
      const agent = (await held.list({}, ctx)).agents.find((each: { name: string }) => each.name === name).id;
      return (await held.start({ agent, project, request }, ctx)).session as string;
    }),
    say: (session: string, text: string) => root(async (ctx) => (await talk(session, "send")(ctx)).submit({ parts: [text], whenBusy: "followUp", requestId: `w${Math.random()}` }, ctx)),
    /** Puts another Agent to agent in `project`, which closes it to agents from elsewhere. */
    fence: (project: string) => place(project, (held, ctx) => held.makeThing({ kind: "pi.agent-to-agent.messages", name: "Agent to agent", input: { disabled: [] } }, ctx)),
    /** The messages in a session that only another agent sent, or a plugin. */
    given: (session: string, kind = "agent"): Promise<string[]> => root(async (ctx) => {
      const { items } = await (await talk(session, "read")(ctx)).entries({ limit: 100 }, ctx);
      return (items as any[]).filter((entry) => entry.data?.author?.kind === kind).map((entry) => JSON.stringify(entry.model));
    }),
    close: () => host.close(context),
  };
}

before(async () => {
  model = await scriptedModel();
  for (const made of [data, join(dir, "home"), join(data, "plugins")]) mkdirSync(made, { recursive: true, mode: 0o700 });
  writeFileSync(join(data, "models.json"), JSON.stringify(model.providers));
  const plugin = join(data, "plugins/agents");
  copyPlugin(plugin);
  let code = readFileSync(join(plugin, "start.ts"), "utf8");
  for (const [point, line] of POINTS) {
    assert.equal(code.split(line).length, 2, `start.ts has one line to halt at ${point}`);
    code = code.replace(line, () => `await haltAt(${JSON.stringify(point)});\n${line}`);
  }
  writeFileSync(join(plugin, "start.ts"), `import { haltAt } from "./halt.ts";\n${code}`);
  let reports = readFileSync(join(plugin, "reports.ts"), "utf8");
  for (const [point, line] of END_POINTS) {
    assert.equal(reports.split(line).length, 2, `reports.ts has one line to halt at ${point}`);
    reports = reports.replace(line, () => `await haltAt(${JSON.stringify(point)});\n${line}`);
  }
  writeFileSync(join(plugin, "reports.ts"), `import { haltAt } from "./halt.ts";\n${reports}`);
  writeFileSync(join(plugin, "halt.ts"), `import { readFileSync, writeFileSync } from "node:fs";
export const haltAt = async (point: string) => {
  let asked = "";
  try { asked = readFileSync(${JSON.stringify(halt)}, "utf8"); } catch {}
  if (asked !== point) return;
  writeFileSync(${JSON.stringify(`${halt}ed`)}, "");
  await new Promise(() => {});
};
`);
  await start();
  // One with a tool list, in a session of its own.
  const taster = await page!.make("Taster", { model: "meadow/clover", tools: ["read"] });
  await page!.make("Foreman", { model: "orchard/apple", mayStart: [taster] });
});
// Also when the test itself is stopped.
process.once("SIGTERM", () => process.exit(1));
process.once("exit", crash);
after(async () => {
  await kill();
  model?.close();
  rmSync(dir, { recursive: true, force: true });
});

describe("a crash in the middle of an agent's start", () => {
  let [desk, foreman, orchard] = ["", "", ""];
  before(async () => {
    desk = await page!.project("Desk");
    foreman = await page!.start("Foreman", desk);
    orchard = await page!.project("Orchard");
    await page!.place(orchard, (place, ctx) => place.setRole({ party: { kind: "agent", session: foreman }, role: "editor" }, ctx));
  });
  for (const [index, [point, , decided]] of POINTS.entries())
    it(`${point}: one session, with its role and tools, and one message`, async () => {
      const task = `task-${index}-`;
      const go = () => page!.say(foreman, model.script(`return await tools.oppi__agents__agents__start(${JSON.stringify({ agent: "Taster", project: orchard, title: task, task, request: task })})`));
      const before = (await page!.sessions(orchard)).map(({ workspace }) => workspace);
      const made = async () => (await page!.sessions(orchard)).filter(({ workspace }) => !before.includes(workspace));
      writeFileSync(halt, point);
      await go();
      await eventually("the halt", () => existsSync(`${halt}ed`));
      await kill();
      for (const file of [halt, `${halt}ed`]) rmSync(file);
      // Once it is decided its run may have begun.
      if (!decided) assert.equal(model.of(task).filter(({ system }) => system.includes("ROLE-TASTER")).length, 0);
      await start();
      if (!decided) {
        await eventually("nothing left of it", async () => (await made()).length === 0);
        await go();
      }
      const session = await eventually("its session with its message", async () => {
        const [first] = await made();
        return first !== undefined && first.name === `Taster: ${task}` && (await page!.given(first.workspace)).length > 0 && first.workspace;
      });
      // Asked once more after it: the same one.
      const asked = model.asked.length;
      await go();
      await eventually("the answer", () => model.asked.slice(asked).some(({ messages }) => messages.at(-1)!.includes(session)));
      assert.deepEqual((await made()).map(({ workspace }) => workspace), [session]);
      const given = await page!.given(session);
      assert.equal(given.length, 1);
      assert.ok(given[0]!.includes(task));
      // A run that a crash cut off before the model was asked is Roam's to end: a word from its person goes on.
      await page!.say(session, "Go on.");
      const request = await eventually("its request", () => model.of(task).find(({ system }) => system.includes("ROLE-TASTER")));
      assert.deepEqual([request.model, request.tools.toSorted(), rolesIn(request)], ["clover", ["codemode", "read"], ["ROLE-TASTER"]]);
    });

  /** Has a Foreman of its own start a Taster, halts at `point`, does `meanwhile` with that one's session, and starts Roam again after a kill. */
  const cut = async (task: string, point: string, meanwhile: (starter: string, session: string) => Promise<unknown>) => {
    const starter = await page!.start("Foreman", desk, task);
    await page!.place(orchard, (place, ctx) => place.setRole({ party: { kind: "agent", session: starter }, role: "editor" }, ctx));
    writeFileSync(halt, point);
    await page!.say(starter, model.script(`return await tools.oppi__agents__agents__start(${JSON.stringify({ agent: "Taster", project: orchard, title: task, task, request: task })})`));
    await eventually("the halt", () => existsSync(`${halt}ed`));
    const session = (await page!.sessions(orchard)).find(({ name }) => name === `Taster: ${task}`)!.workspace;
    await meanwhile(starter, session);
    await kill();
    for (const file of [halt, `${halt}ed`]) rmSync(file);
    await start();
    return session;
  };

  it("sends a message that was decided also when its starter was put away since", async () => {
    const session = await cut("starter-away", "once its message is decided", (starter) => page!.place(desk, (place, ctx) => place.archiveWorkspace({ workspace: starter, archived: true }, ctx)));
    const given = await eventually("its message", async () => {
      const all = await page!.given(session);
      return all.length > 0 && all;
    });
    assert.equal(given.length, 1);
    assert.match(given[0]!, /name=.{0,2}Foreman/);
    assert.deepEqual((await page!.sessions(orchard)).filter(({ name }) => name === "Taster: starter-away").map(({ workspace }) => workspace), [session]);
  });

  it("puts a session that was moved behind a fence away without the message, but never one that has it", async () => {
    const vault = await page!.project("Vault");
    await page!.fence(vault);
    const moved = (_starter: string, session: string) => page!.place(orchard, (place, ctx) => place.moveWorkspace({ workspace: session, to: vault }, ctx));
    const there = async () => (await page!.sessions(vault)).map(({ workspace }) => workspace);
    await cut("moved-before", "once its message is decided", moved);
    await eventually("it put away", async () => (await there()).length === 0);
    assert.equal(model.of("moved-before").filter(({ system }) => system.includes("ROLE-TASTER")).length, 0);
    const session = await cut("moved-after", "once that is sent", moved);
    // The sweep has looked at it once it answers the same request.
    await new Promise((resolve) => setTimeout(resolve, 5_000));
    assert.deepEqual(await there(), [session]);
    assert.equal((await page!.given(session)).length, 1);
  });
});

describe("a crash around the end of a session that an agent started", () => {
  let [foreman, orchard] = ["", ""];
  before(async () => {
    foreman = await page!.start("Foreman", await page!.project("Shed"), "ends");
    orchard = await page!.project("Meadow");
    await page!.place(orchard, (place, ctx) => place.setRole({ party: { kind: "agent", session: foreman }, role: "editor" }, ctx));
  });
  const begin = (task: string) => page!.say(foreman, model.script(`return await tools.oppi__agents__agents__start(${JSON.stringify({ agent: "Taster", project: orchard, title: task, task, request: task })})`));
  const told = async (task: string) => (await page!.given(foreman, "plugin")).filter((text) => text.includes(`“Taster: ${task}”`));
  /** Told, and not again a while later. */
  const once = async (task: string) => {
    await eventually(`the end of ${task}`, async () => (await told(task)).length > 0);
    await new Promise((resolve) => setTimeout(resolve, 5_000));
    const [first, ...others] = await told(task);
    assert.deepEqual(others, []);
    return first!;
  };

  for (const [index, [point]] of END_POINTS.entries())
    it(`${point}: it is told once`, async () => {
      const task = `end-${index}-`;
      writeFileSync(halt, point);
      await begin(task);
      await eventually("the halt", () => existsSync(`${halt}ed`));
      await kill();
      for (const file of [halt, `${halt}ed`]) rmSync(file);
      await start();
      assert.match(await once(task), /is done\. Its last answer:.*Done\./);
    });

  it("while it works: its end is told once it has come", async () => {
    const held = model.on("end-later-", { until: true, say: "Through a crash." });
    await begin("end-later-");
    await eventually("it works", () => model.of("end-later-").some(({ system }) => system.includes("ROLE-TASTER")));
    await kill();
    await start();
    held.release();
    assert.match(await once("end-later-"), /Through a crash\./);
  });
});
