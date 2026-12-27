import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, idOf, type PiRoamPrincipal, ThingsList, until, withAbortSignal, Workspace, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { makeWorkspace, OneThing, ThingKinds, Things } from "@earendil-works/pi-roam/v1/server";
import { AgentKind, ConversationChoice, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, person, TEST_MODEL_PROVIDER, testModelProvider, type TestServer, testServer, thingsStore } from "@earendil-works/pi-roam/v1/testing";
import { SessionHarness } from "@earendil-works/pi-roam/v1/worker/harness";
import { contextTokens } from "../phone/chat.ts";
import { type ContextParts, SessionContext, spent } from "../phone/context.ts";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { type Model, type OpenSession, openSession } from "../phone/session.ts";
import { appEvents, sessionSocket } from "../phone/socket.ts";
import { partsOf, phoneWorker } from "../phone/worker.ts";
import { ALLOWED, changing, LOCAL, NO_AGENTS } from "./roam.ts";

const ROOT = join(import.meta.dirname, "..");
const usage = (input: number, cost = 0) => ({ input, output: 10, cacheRead: 5, cacheWrite: 0, totalTokens: input + 15, cost: { total: cost } });
const answer = (id: number, input: number, stopReason = "stop"): Entry => ({ id, kind: "pi.assistant", model: [{ role: "assistant", stopReason, usage: usage(input), content: [{ type: "text", text: "Hello." }] }] });

describe("a context's size", () => {
  const compaction: Entry = { id: 3, kind: "pi.compaction", head: 2, model: [{ role: "user", content: "s".repeat(35) }] };
  const said = (id: number, content: unknown): Entry => ({ id, kind: "pi.input", model: [{ role: "user", content }] });
  it("is what the newest whole answer measured, and an estimate of what came after", () => {
    assert.equal(contextTokens({ entries: [answer(1, 100), answer(2, 200), answer(3, 900, "aborted")] }), 215);
    assert.equal(contextTokens({ entries: [answer(1, 100), said(2, "w".repeat(70))] }), 135);
  });
  it("is estimated whole from a compaction to the next answer: without a size the app keeps the old one", () => {
    // The kept answer's own words count, not what it measured before the compaction.
    assert.equal(contextTokens({ entries: [said(1, "x".repeat(700)), answer(2, 200), compaction] }), 12);
    assert.equal(contextTokens({ entries: [answer(2, 200), compaction, answer(4, 30)] }), 45);
  });
  it("counts a mention's text that Roam's feed left out", () => {
    const mention = [{ type: "text", text: "w".repeat(7) }, { type: "text", text: "", emptied: { type: "text", chars: 350 } }];
    assert.equal(contextTokens({ entries: [said(1, mention)] }), 102);
  });
  it("is unknown before anything was said, and when nothing loaded measures it", () => {
    assert.equal(contextTokens({ entries: [] }), undefined);
    assert.equal(contextTokens({ entries: [said(9, "Hi")], before: 9 }), undefined);
  });
});

describe("the parts of a prompt", () => {
  const model = { provider: "p1", modelId: "big" };
  const parts = (agent: object, general?: object) =>
    partsOf({ model, extensions: [], tools: [], callable: [], ...agent } as never, { messages: [] }, general as never);

  it("puts an MCP server's tools under the server their namespace names", () => {
    const tool = (name: string, namespace?: string) => ({ name, description: "", parameters: {}, ...(namespace ? { namespace: { name: namespace, description: "" } } : {}) });
    const callable = [tool("mcp__github__search", "mcp__github"), tool("mcp__my_notes__find", "mcp__my_notes"), tool("make")];
    const { tools } = parts({ callable, extensions: [{ name: "pi.mcp.server", tools: callable }] });
    assert.deepEqual(tools.map(({ source }) => source), [
      { kind: "mcp", name: "github" },
      { kind: "mcp", name: "my_notes" },
      { kind: "extension", name: "pi.mcp.server" },
    ]);
  });

  it("names what was sent by what it is, when the agent has nothing any more that says so", () => {
    const sent = { workspace_instructions: "Be brief.", project_context: "Guidelines:", "/orchard/AGENTS.md": '<project_instructions path="/orchard/AGENTS.md">\nPrune.\n</project_instructions>', skills: "<available_skills>", where: "Here." };
    const { sections, agentsFiles } = partsOf({ model, extensions: [], tools: [], callable: [] } as never, { messages: [{ role: "system", content: "", sections: sent, timestamp: 1 }] } as never, undefined);
    assert.deepEqual(sections.map(({ key, source }) => [key, source.kind]), [["workspace_instructions", "workspace"], ["project_context", "agents"], ["skills", "skills"], ["where", "pi"]]);
    assert.deepEqual(agentsFiles.map(({ path }) => path), ["/orchard/AGENTS.md"]);
  });

  it("answers once the agent has its parts again, when Pi Roam has just taken them all from it", async () => {
    const tool = { name: "bash", description: "", parameters: {} };
    const held = { extensions: [{ name: "pi.tools.coding", tools: [tool] }], tools: [tool] };
    let has = false;
    const objects = {};
    const conversation = { agent: async () => ({ model, extensions: [], tools: [], callable: [], ...(has ? held : {}) }), context: async () => ({ messages: [] }) };
    // Its `ready` doesn't wait for them.
    const harness = { ready: async () => {}, durable: { conversation: async () => conversation }, get objects() { return has ? objects : undefined; } };
    let read: ((args: object, ctx: Ctx) => Promise<ContextParts>) | undefined;
    const self = { registry: (which: unknown) => changing(which === SessionHarness ? harness : {}) };
    phoneWorker({ serve: (contract: unknown, make: (...given: unknown[]) => { read: typeof read }) => void (contract === SessionContext && ({ read } = make({}, {}, {}, self))) } as never);
    const answer = read!({ conversation: "1" }, context as Ctx);
    setTimeout(() => (has = true), 200);
    const { tools, extensions } = await answer;
    assert.deepEqual([tools.map(({ name }) => name), extensions], [["bash"], ["pi.tools.coding"]]);
    // Nobody waits for it longer than they ask.
    has = false;
    await assert.rejects(read!({ conversation: "1" }, withAbortSignal(AbortSignal.timeout(200), context) as Ctx));
  });

  it("finds what compaction keeps free in Durable's order", () => {
    const forModel = (settings: object) => ({ modelOverrides: { "p1/big": settings } });
    const reserve = (own: object | undefined, general: object) => parts({ compaction: own }, general).reserveTokens;
    assert.equal(reserve({ reserveTokens: 1000 }, forModel({ reserveTokens: 9000 })), 9000);
    assert.equal(reserve({ reserveTokens: 1000, ...forModel({ reserveTokens: 5 }) }, forModel({ reserveTokens: 9000 })), 5);
    assert.equal(reserve({ reserveTokens: 1000 }, { reserveTokens: 2000 }), 1000);
    assert.equal(reserve({ enabled: false }, forModel({ enabled: true })), undefined);
    assert.equal(reserve({ enabled: false, ...forModel({ enabled: true }) }, { reserveTokens: 7 }), 7);
  });
});

it("what a session used counts its models, by the app's names, and its tools", () => {
  const ledger = { models: { "t1/small": usage(10, 0.5), "t2/org/big": usage(100, 1) }, tools: { read: usage(1, 0.25) } };
  const { tokens, cost, modelBreakdown } = spent({ docs: { "pi.usage": ledger } }, (thing) => `name-of-${thing}`);
  assert.deepEqual([tokens.input, tokens.total, cost], [111, 156, 1.75]);
  assert.deepEqual(modelBreakdown.map(({ provider, model }) => [provider, model]), [["name-of-t2", "org/big"], ["name-of-t1", "small"]]);

  // Roam files an answer under its provider's kind, "orchard", and a failed one under the account, "t3".
  const failed = { models: { "orchard/big": usage(10, 0.5), "t3/big": usage(100, 1), "t4/big": usage(50, 2) } };
  const names: Record<string, string> = { t3: "orchard", t4: "orchard-2" };
  const { modelBreakdown: once } = spent({ docs: { "pi.usage": failed } }, (thing) => names[thing] ?? thing);
  const total = (each: string) => (failed.models as Record<string, ReturnType<typeof usage>>)[each]!.totalTokens;
  assert.deepEqual(once, [
    { provider: "orchard", model: "big", tokens: total("orchard/big") + total("t3/big"), cost: 1.5 },
    { provider: "orchard-2", model: "big", tokens: total("t4/big"), cost: 2 },
  ]);
});

/** A socket of the app: what it was sent, and what it says. */
function phone() {
  const frames: JsonRecord[] = [];
  const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord) });
  const say = (frame: JsonRecord) => socket.emit("message", JSON.stringify({ sharing: ALLOWED, ...frame }));
  const heard = async (is: (frame: any) => unknown): Promise<any> => {
    for (const end = Date.now() + 20_000; Date.now() < end; await new Promise((resolve) => setTimeout(resolve, 20))) {
      const found = frames.find(is);
      if (found) return found;
    }
    throw new Error(`Never came; the newest: ${JSON.stringify(frames.at(-1))}`);
  };
  let asked = 0;
  const ask = async (type: string, more: JsonRecord = {}) => {
    const requestId = `${type}-${(asked += 1)}`;
    say({ type, requestId, ...more });
    return heard((frame) => frame.type === "command_result" && frame.requestId === requestId);
  };
  const close = () => {
    socket.readyState = 3;
    socket.emit("close");
  };
  return { socket, frames, say, heard, ask, close };
}

/** A real Pi Roam with a session, its chat and the app's list open on a phone; `without`: a line its plugin's worker lacks. */
async function opened(without?: string) {
  const dir = mkdtempSync(join(tmpdir(), "oppi-roam-context-"));
  // A copy: Pi Roam refuses a plugin folder it lies in itself.
  cpSync(ROOT, join(dir, "oppi"), { recursive: true, filter: (path) => !/\/(node_modules|test|scripts)$/.test(path) });
  if (without) {
    const worker = join(dir, "oppi", "worker.ts");
    const text = readFileSync(worker, "utf8");
    assert.ok(text.includes(without));
    writeFileSync(worker, text.replace(without, ""));
  }
  const server = await testServer({ plugins: [join(dir, "oppi"), TEST_MODEL_PROVIDER] }, context);
  // Nobody else has it yet to close: left open, it and its session's worker keep this process from ever ending.
  return openedOn(server, dir).catch(async (error: unknown) => {
    await server.close(context);
    rmSync(dir, { recursive: true, force: true });
    throw error;
  });
}

async function openedOn(server: TestServer, dir: string) {
  // Seeded things (AGENTS.md files, Skills, Coding tools, Code mode, This device) are created asynchronously on startup.
  await server.host.root(async (ctx) => {
    const kinds = (await server.host.registry(ThingKinds, ctx)).value;
    const seeded = [...kinds].filter(([, entry]) => entry.value.seed !== undefined).map(([kind]) => kind);
    await Promise.all(seeded.map(async (kind) => until((await ctx.get(OneThing, { kind })).thing, (id) => id !== "", ctx)));
  }, context);
  const me: PiRoamPrincipal = await owner(server, context);
  const folder = join(server.home, "orchard");
  mkdirSync(join(folder, ".pi/skills/prune"), { recursive: true });
  writeFileSync(join(folder, "AGENTS.md"), "Prune in winter.");
  writeFileSync(join(folder, ".pi/skills/prune/SKILL.md"), "---\nname: prune\ndescription: Trees & shrubs.\n---\nCut.");
  const { pi } = await thingsStore(server.host, context);
  const provider = await testModelProvider(server, { workspace: pi, by: me, script: ["Hello."] } as never, context);
  const by = { kind: "person", person: (me as { person: string }).person };
  const make = (kind: object, workspace: string, name: string, input: object) =>
    server.host.root(async (ctx) => makeWorkspace(await ctx.get(Things, {}), kind as never, { workspace, name, input, by } as never, ctx), context);
  const project = await make(Project, pi, "Orchard", { folder, model: { provider, model: "faux-1", thinking: "off" } });
  const session = (await make(SessionWorkspace, project.workspace, "Pruning", {})).workspace;
  // The test provider's models have one window; here the second's is smaller.
  const asServer = async <T>(work: (root: Ctx) => Promise<T>) => {
    const models = (await server.host.root(work as never, context)) as Model[] | undefined;
    return models?.map((each) => (each.model === "faux-thinking" ? { ...each, contextWindow: 50_000 } : each)) as T;
  };
  const [chat, list] = [phone(), phone()];
  let hangUp = () => {};
  const over = new Promise<void>((resolve) => void (hangUp = resolve));
  const talk = server.host.root(
    async (ctx) => {
      await appEvents(list.socket as never, {} as never, ctx as never, NO_AGENTS);
      await sessionSocket(chat.socket as never, { params: { session } } as never, ctx as never, "test", asServer, LOCAL);
      await over;
    },
    context,
    { principal: me },
  );
  const away = () => {
    chat.close();
    list.close();
    hangUp();
  };
  // `talk` ends before that only when it fails, and says why.
  await Promise.race([chat.heard((frame) => frame.type === "connected"), talk]).catch((error: unknown) => {
    away();
    throw error;
  });
  return {
    chat,
    list,
    folder,
    /** The session's agent, as Roam's own page has it. */
    onPage: <T>(work: (open: OpenSession, ctx: Ctx) => Promise<T>) =>
      server.host.root(async (ctx) => work(await openSession(ctx as never, session), ctx as never), context, { principal: me }),
    provider,
    server,
    me,
    pi,
    session,
    project: project.workspace,
    close: async () => {
      away();
      await talk;
      await server.close(context);
      rmSync(dir, { recursive: true, force: true });
    },
  };
}

describe("the Context panel of a session in a real Pi Roam", () => {
  let open: Awaited<ReturnType<typeof opened>>;
  let { say, heard, ask } = phone();
  before(async () => {
    open = await opened();
    ({ say, heard, ask } = open.chat);
  });
  after(() => open.close());

  it("knows the window before the first answer, and the size after it", async () => {
    const { session: fresh } = await heard((frame) => frame.type === "connected");
    assert.ok(fresh.contextWindow > 0);
    assert.equal(fresh.contextTokens, undefined);
    say({ type: "prompt", message: "Hi", clientTurnId: "0199aaaa-0000-7000-8000-000000000001", requestId: "p" });
    const { session: answered } = await heard((frame) => frame.type === "state" && frame.session.status === "ready" && frame.session.messageCount >= 2 && frame.session.contextTokens);
    assert.equal(answered.contextTokens, answered.tokens.total);
  });

  it("lists the prompt by what adds it, the files, the skills and the tools", async () => {
    const { success, data, error } = await ask("get_session_stats");
    assert.ok(success, error);
    const { promptSections, agentsFiles, tools, piSystemPromptChars, compactionReserveTokens } = data.contextComposition;
    const kinds = Object.groupBy(promptSections as { key: string; source: { kind: string } }[], ({ source }) => source.kind);
    assert.equal(kinds.agents?.length, 1);
    assert.equal(kinds.skills?.length, 1);
    assert.ok((kinds.pi?.length ?? 0) > 2);
    assert.ok(agentsFiles.some(({ path }: { path: string }) => path.endsWith("orchard/AGENTS.md")));
    assert.ok(piSystemPromptChars > 0 && compactionReserveTokens > 0);
    const tool = (name: string) => tools.find((each: { name: string }) => each.name === name);
    assert.deepEqual([tool("bash").inContext, tool("bash").source.kind], [true, "builtin"]);
    assert.deepEqual([tool("pi__canvas__board__draw").inContext, tool("pi__canvas__board__draw").source.name], [false, "pi.canvas.board"]);
    assert.ok(data.loadedResources.skills.some((skill: JsonRecord) => skill.name === "prune" && skill.description === "Trees & shrubs."));
    assert.ok(data.modelBreakdown.length === 1 && data.tokens.total > 0);
  });

  it("reads a part's text, and says when there is none", async () => {
    const { data } = await ask("get_prompt_section", { key: "project_context" });
    assert.match(data.text, /Prune in winter\./);
    assert.equal((await ask("get_prompt_section", { key: "nothing" })).success, false);
  });

  it("lists an AGENTS.md the model was sent also once the file is gone", async () => {
    const parts = async () => {
      const { promptSections, agentsFiles, agentsChars } = (await ask("get_session_stats")).data.contextComposition;
      return { promptSections, agentsFiles, agentsChars };
    };
    const before = await parts();
    rmSync(join(open.folder, "AGENTS.md"));
    // Pi Roam hears of it a moment later, and tells nobody.
    for (const end = Date.now() + 2_000; Date.now() < end; await new Promise((resolve) => setTimeout(resolve, 50))) assert.deepEqual(await parts(), before);
  });

  it("keeps the tokens in the app's list when the session's row changes", async () => {
    assert.ok((await ask("set_session_name", { name: "Hedges" })).success);
    const { summary } = await open.list.heard((frame) => frame.type === "session_summary" && frame.summary.name === "Hedges");
    assert.deepEqual(summary.tokens, (await ask("get_session_stats")).data.tokens);
    assert.ok(summary.tokens.total > 0);
  });

  it("tells a new model with its own window, chosen on the phone or on Roam's page", async () => {
    const chosen = () => open.chat.frames.filter((frame: any) => frame.type === "state" && frame.session.model === "faux/faux-thinking");
    const { success, error } = await ask("set_model", { model: "faux/faux-thinking" });
    assert.ok(success, error);
    // One answers the phone, the other tells that the conversation has it.
    await heard(() => chosen().length >= 2);
    assert.ok(chosen().every((frame: any) => frame.session.contextWindow === 50_000));
    const told = open.chat.frames.length;
    await open.onPage(({ agent, conversation }, ctx) =>
      withTicks(agent, "configure")!.setModel({ conversation, model: { provider: open.provider, model: "faux-1", thinking: "off" } as never }, ctx),
    );
    const { session } = await heard((frame) => open.chat.frames.indexOf(frame) >= told && frame.type === "state" && frame.session.model === "faux/faux-1");
    assert.equal(session.contextWindow, 128_000);
  });

  const choice = () =>
    open.onPage(async ({ session, conversation }, ctx) => {
      const model = (await ctx.get(ConversationChoice, { session, conversation })).model.value;
      return [model?.model, model?.thinking];
    });

  it("takes a model and a level sent back to back", async () => {
    const both = await Promise.all([ask("set_model", { model: "faux/faux-thinking" }), ask("set_thinking_level", { level: "high" })]);
    assert.deepEqual(both.map(({ success }) => success), [true, true]);
    assert.deepEqual(await choice(), ["faux-thinking", "high"]);
  });

  it("keeps the level through a model that doesn't think", async () => {
    await ask("set_model", { model: "faux/faux-1" });
    await ask("set_model", { model: "faux/faux-thinking" });
    assert.deepEqual(await choice(), ["faux-thinking", "high"]);
  });

  it("tells what a session used only to a person whose own chat read it, until it leaves their list", async () => {
    const { server, session, project, pi, me } = open;
    const kim = await person(server, { name: "Kim", in: [pi] }, context);
    const agent = await open.onPage(async (_open, ctx) => {
      const { list } = await ctx.get(ThingsList, { workspace: session, kind: AgentKind.name, from: "" });
      return idOf(AgentKind, (await until(list, ({ rows }) => rows.length > 0, ctx)).rows[0]!);
    });
    const by = { kind: "plugin", plugin: "pi.testing" };
    const things = await thingsStore(server.host, context);
    await things.setRole({ workspace: session, thing: agent, party: { kind: "person", person: kim.person }, role: "none", source: { kind: "manual" }, by } as never, context);
    const hers = phone();
    let leave = () => {};
    const gone = new Promise<void>((resolve) => void (leave = resolve));
    const listening = server.host.root(async (ctx) => (await appEvents(hers.socket as never, {} as never, ctx as never, NO_AGENTS), gone), context, { principal: kim });
    await hers.heard((frame) => frame.type === "app_events_connected");
    await ask("set_session_name", { name: "Roses" });
    const renamed = (frame: any) => frame.type === "session_summary" && frame.summary.name === "Roses";
    const [mine, seen] = [await open.list.heard(renamed), await hers.heard(renamed)];
    assert.ok(mine.summary.tokens.total > 0);
    assert.deepEqual([seen.summary.tokens.total, seen.summary.cost], [0, 0]);
    hers.close();
    leave();
    await listening;

    open.chat.close();
    const put = (archived: boolean) =>
      server.host.root(async (ctx) => withTicks(await ctx.get(Workspace, { workspace: project }), "move")!.archiveWorkspace({ workspace: session, archived }, ctx), context, { principal: me });
    await put(true);
    await open.list.heard((frame) => frame.type === "session_deleted");
    await put(false);
    const { summary } = await open.list.heard((frame) => frame.type === "session_created");
    assert.equal(summary.tokens.total, 0);
  });
});

it("answers the totals, and Stop at once, while the session's worker doesn't serve the parts", async () => {
  const { chat, close } = await opened("  phoneWorker(host);\n");
  try {
    const asked = Date.now();
    const parts = Promise.all([chat.ask("get_session_stats"), chat.ask("get_prompt_section", { key: "project_context" })]).then((answers) => ({ answers, ms: Date.now() - asked }));
    const prompted = await chat.ask("prompt", { message: "Hi", clientTurnId: "0199aaaa-0000-7000-8000-000000000002" });
    const stopped = await chat.ask("stop");
    // Nothing goes to a model nobody names.
    assert.match(prompted.error, /still starting this chat. Nothing was sent/);
    assert.ok(stopped.success);
    assert.ok(!chat.frames.some(({ command }) => command === "get_session_stats"), "the prompt and Stop waited for the panel");
    const { answers: [stats, section], ms } = await parts;
    // The app gives up after 8 seconds.
    assert.ok(ms < 6000, `${ms} ms`);
    assert.ok(stats.success && stats.data.tokens && stats.data.contextComposition === undefined);
    assert.deepEqual([section.success, section.error], [false, "This part of the prompt can't be read."]);
  } finally {
    await close();
  }
});
