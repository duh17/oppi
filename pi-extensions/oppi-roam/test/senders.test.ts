import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { inputAuthor, inputDraft } from "@earendil-works/pi-roam/v1/harness";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, type PagePerson, person, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { openReader } from "../archived/reader.ts";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { isGone } from "../phone/follow.ts";
import { outlineOf } from "../phone/outline.ts";
import { sessionNow } from "../phone/places.ts";
import { archive, openSession } from "../phone/session.ts";
import { sessionSocket } from "../phone/socket.ts";
import { Scribe } from "./plugins/scribe/contract.ts";
import { GLOBAL, heldRun, LOCAL, type Roam, roam } from "./roam.ts";

// What agents send each other on a real Pi Roam, as a phone gets it: by Roam's own tools, and stored as Roam writes it.

let pi: Roam;
let ann: PagePerson;
let shop: string;
let close = () => {};
before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER, "scribe");
  close = openReader(pi.server.dataDir);
  ann = await owner(pi.server, context);
  shop = await place("Shop");
});
after(async () => {
  close();
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const until = async <T>(what: string, is: () => T | Promise<T>): Promise<Exclude<T, false | null | undefined>> => {
  for (const end = Date.now() + 20_000; ; await wait(40)) {
    const found = await is();
    if (found) return found as Exclude<T, false | null | undefined>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
const place = async (name: string, inside = GLOBAL, kind: string = Project.name, input: object = { folder: pi.server.home }) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace;
let models = 0;
const model = async (...script: string[]) => ({
  provider: await testModelProvider(pi.server, { workspace: shop as never, by: ann as never, script, name: `Faux ${(models += 1)}` }, context),
  model: "faux-1",
  thinking: "off",
});
const chatNamed = async (name: string, ...script: string[]) => place(name, shop, SessionWorkspace.name, { model: await model(...script) });
const call = (tool: string, args: object) => callAnswer("codemode", { code: `return await tools.${tool}(${JSON.stringify(args)})` });
const say = (session: string, words: string) =>
  pi.as(ann, async (ctx) => withTicks((await openSession(ctx as Ctx, session)).feed, "send")?.submit({ parts: [words], whenBusy: "followUp", requestId: `${session}${words}` as never }, ctx));
/** Chat `id`'s entries as Pi Roam has them, which its model reads. */
const stored = (id: string) =>
  pi.as(ann, async (ctx) => (await withTicks((await openSession(ctx as Ctx, id)).feed, "read")!.entries({ order: "ascending", limit: 100 }, ctx)).items as Entry[]);
/** Writes into chat `id` as Roam itself does. */
const write = (id: string, drafts: readonly Pick<ReturnType<typeof inputDraft>, "content" | "entry">[]) =>
  pi.as(ann, async (ctx) => {
    const { session, conversation } = await openSession(ctx as Ctx, id);
    const entries = drafts.map(({ content, entry }) => ({ ...(entry as object), model: [{ role: "user", timestamp: 5, content }] }));
    await withTicks(await ctx.get(Scribe, { session }), "configure")!.write({ conversation, entries }, ctx);
  });

type Shown = { id: number; kind: string; origin?: JsonRecord; card?: JsonRecord; model?: { content: JsonRecord[] }[]; toolResult?: { nestedCalls?: { calls: JsonRecord[] } } };
/** What chat `id` shows on `who`'s phone. */
const shown = (id: string, who = ann) =>
  pi.as(who, async (ctx) => {
    const frames: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord), close: () => {} });
    await sessionSocket(socket as never, { params: { session: id } } as never, ctx as Ctx, "epoch", (<T>(work: (root: Ctx) => Promise<T>) => pi.server.host.root(work, context)) as never, LOCAL);
    socket.emit("message", JSON.stringify({ type: "attach" }));
    const snapshot = await until("a snapshot", () => frames.find(({ type }) => type === "snapshot"));
    socket.readyState = 3;
    socket.emit("close");
    return snapshot.entries as Shown[];
  });
/** The app's cards for other agents: who, what it is, how it ended, where a tap leads, the words. */
const cards = (entries: readonly Shown[]) =>
  entries.flatMap(({ origin, model }) => (origin ? [[origin.name, origin.intent, origin.outcome, origin.sessionId, model?.[0]?.content.map(({ text }) => text).join("|")]] : []));
const answered = (id: string, words: string) => until(words, async () => JSON.stringify(await stored(id)).includes(words));

it("shows what agents send each other by Roam's own tools, live and archived, and changes nothing the model reads", async () => {
  const bench = await chatNamed("Bench", "The bench is free.");
  // Each answer of the scout's waits until the lead's own turn is over: a report that comes sooner joins that turn.
  const [first, second] = [heldRun(), heldRun()];
  const lead = await chatNamed(
    "Lead",
    call("pi__subagents__tools__spawn", { name: "scout", task: "Look at the **roof**.", model: await model(first.call, "The roof is dry.", second.call, "The gutter too.") }),
    "Sent.",
    "Good.",
    call("pi__subagents__tools__send", { to: "scout", message: "And the gutter?" }),
    "Asked.",
    "Fine.",
    call("pi__agent_to_agent__messages__send", { session: bench, message: "Is the bench free?" }),
    "Told.",
  );
  await say(lead, "Send somebody up.");
  await answered(lead, "Sent.");
  first.release();
  await answered(lead, "The roof is dry.");
  await answered(lead, "Good.");
  await say(lead, "Ask on.");
  await answered(lead, "Asked.");
  second.release();
  await answered(lead, "The gutter too.");
  await answered(lead, "Fine.");
  await say(lead, "Tell the bench.");
  await answered(lead, "Told.");
  await answered(bench, "The bench is free.");

  const scout = await until("scout", async () => {
    const author = inputAuthor((await stored(lead)).find((entry) => inputAuthor(entry)?.kind === "subagent"));
    return author?.kind === "subagent" && `${lead}.${author.conversation}`;
  });
  const expected = {
    [lead]: [["scout", "report", "done", scout, "The roof is dry."], ["scout", "report", "done", scout, "The gutter too."]],
    [scout]: [["Lead", "task", undefined, lead, "Look at the **roof**."], ["Lead", "message", undefined, lead, "And the gutter?"]],
    [bench]: [["Lead", "message", undefined, lead, "Is the bench free?"]],
  };
  const was = new Map<string, string>();
  for (const [id, sent] of Object.entries(expected)) {
    const before = await stored(id);
    was.set(id, JSON.stringify(before));
    const entries = await shown(id);
    assert.deepEqual(cards(entries), sent);
    assert.deepEqual(entries.filter(({ card }) => card !== undefined), []);
    // Byte for byte what Roam itself writes, the sender block the phone never sees included, and the same after a phone read it.
    for (const entry of before) {
      const author = inputAuthor(entry);
      if (author && author.kind !== "person") {
        const words = entries.find((each) => each.id === entry.id)?.model?.[0]?.content[0]?.text as string;
        assert.equal(JSON.stringify(entry.model?.[0]?.content), JSON.stringify(inputDraft(author, words, []).content));
      }
    }
    assert.equal(JSON.stringify(await stored(id)), was.get(id));
  }
  // The rows of the calls, named and drawn as Oppi's own.
  assert.deepEqual(
    (await shown(lead)).flatMap(({ toolResult }) => toolResult?.nestedCalls?.calls.map(({ display }) => display) ?? []),
    [["spawn", "subagent"], ["send", "subagent"], ["send", "agent to agent"]].map(([title, group]) => ({ title, group, icon: "person.2" })),
  );
  assert.ok(((await pi.as(ann, (ctx) => outlineOf(lead, ctx as Ctx))).entries as JsonRecord[]).some(({ kind, summary }) => kind === "user" && summary === "The roof is dry."));

  for (const id of [lead, bench]) await pi.as(ann, (ctx) => archive(ctx as Ctx, id));
  for (const [id, sent] of Object.entries(expected)) assert.deepEqual(await until("the archived chat", () => shown(id).then(cards, () => undefined)), sent);
});

it("shows messages stored before, and how each ended", async () => {
  const chat = await chatNamed("Orchard");
  const mate = { kind: "subagent", conversation: "9", name: "pruner" } as const;
  await write(chat, [
    inputDraft({ ...mate, outcome: "answered" } as never, "Pruned.", []),
    inputDraft({ ...mate, outcome: "failed" } as never, "Failed: model_error. 402", []),
    inputDraft({ ...mate, outcome: "stopped" } as never, "The user stopped this subagent.", []),
    inputDraft({ kind: "conversation", conversation: "9", name: "pruner" } as never, "Halfway.", []),
    inputDraft({ kind: "plugin", plugin: "acme.hooks", name: "Hooks" } as never, "Deployed", []),
  ]);
  const check = async () => {
    const entries = await shown(chat);
    const from = `${chat}.9`;
    assert.deepEqual(cards(entries), [
      ["pruner", "report", "done", from, "Pruned."],
      ["pruner", "report", "failed", from, "Failed: model_error. 402"],
      ["pruner", "report", undefined, from, "The user stopped this subagent."],
      ["pruner", "message", undefined, from, "Halfway."],
      ["Hooks", "message", undefined, chat, "Deployed"],
    ]);
    assert.deepEqual(entries.at(-1)?.origin, { kind: "view", sessionId: chat, name: "Hooks", intent: "message", view: "acme.hooks", source: "acme.hooks" });
  };
  await check();
  await pi.as(ann, (ctx) => archive(ctx as Ctx, chat));
  await until("the archived chat", () => check().then(() => true, () => false));
  await check();
});

it("gives of a sender the reader may not see only what the message stores, answers its tap as one nobody knows, and opens an archived one to who may read it", async () => {
  const secret = await chatNamed("Vault plans, renamed since");
  const yard = await place("Yard");
  const eve = await person(pi.server, { name: "Eve", in: [yard as never], role: "viewer" }, context);
  const chat = await place("Fence", yard, SessionWorkspace.name, {});
  await write(chat, [inputDraft({ kind: "agent", session: secret, name: "Vault" } as never, "Lock the gate.", [])]);
  const [entry] = await until("Eve's way in", () => shown(chat, eve).catch(() => undefined));
  assert.deepEqual(entry, {
    id: entry?.id,
    kind: "oppi.agent-message",
    origin: { kind: "session", sessionId: secret, name: "Vault", intent: "message" },
    model: [{ role: "user", timestamp: 5, content: [{ type: "text", text: "Lock the gate." }] }],
  });
  /** What a tap on the sender's name asks for (`GET /sessions/:session`, which answers any such refusal with one 404). */
  const tapped = (id: string, who = eve) =>
    pi.as(who, (ctx) => sessionNow(ctx as Ctx, id)).then(
      ({ name, status, workspaceId }) => [name, status, workspaceId],
      (error: Error) => [isGone(error), error.name, error.message],
    );
  const unknown = await tapped("01890000-0000-7000-8000-000000000000");
  assert.equal(unknown[0], true);
  assert.deepEqual(await tapped(secret), unknown);
  await pi.as(ann, (ctx) => archive(ctx as Ctx, secret));
  assert.deepEqual(await tapped(secret), unknown);
  // An owner of the Pi may read it: "ready", as the app opens no socket to a stopped one.
  assert.deepEqual(await tapped(secret, ann), ["Vault plans, renamed since · Archived", "ready", shop]);
  assert.deepEqual(await tapped("01890000-0000-7000-8000-000000000000", ann), unknown);
});

it("opens a subagent that was put away, and one of an archived session, to who may read them alone", async () => {
  const eve = await person(pi.server, { name: "Eve", in: [await place("Elsewhere") as never], role: "viewer" }, context);
  const counting = heldRun();
  const lead = await chatNamed("Roofers", call("pi__subagents__tools__spawn", { name: "slater", task: "Count the slates.", model: await model(counting.call, "Forty slates.") }), "Sent.", "Good.");
  await say(lead, "Count them.");
  await answered(lead, "Sent.");
  counting.release();
  await answered(lead, "Good.");
  const [from] = cards(await shown(lead));
  const slater = from?.[3] as string;
  const row = (id: string, who = ann) => pi.as(who, (ctx) => sessionNow(ctx as Ctx, id));
  const refused = (id: string) => row(id, eve).then(() => "opened", (error: Error) => [isGone(error), error.name, error.message]);
  const unknown = await refused("01890000-0000-7000-8000-000000000000.2");
  const opens = async (name: string) => {
    const { name: called, status, workspaceId, parentSessionId } = await row(slater);
    assert.deepEqual([called, status, workspaceId, parentSessionId], [name, "ready", shop, lead]);
    assert.match(JSON.stringify(await shown(slater)), /Forty slates\./);
    assert.deepEqual(await refused(slater), unknown);
  };
  await pi.as(ann, (ctx) => archive(ctx as Ctx, slater));
  await opens("slater");
  await pi.as(ann, (ctx) => archive(ctx as Ctx, lead));
  await until("a closed file", () => shown(slater).catch(() => undefined));
  await opens("slater · Archived");
});
