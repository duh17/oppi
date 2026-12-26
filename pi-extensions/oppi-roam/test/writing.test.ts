import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, until as known, withTicks } from "@earendil-works/pi-roam/v1";
import { callAnswer, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { PhoneWriting } from "../pairing/contract.ts";
import { openSession } from "../phone/session.ts";
import { sessionSocket } from "../phone/socket.ts";
import { Writing } from "../phone/writing.ts";
import { WRITING_GUIDE } from "../phone/writing-guide.ts";
import { BASE } from "../plugin.ts";
import { ALLOWED, GLOBAL, LOCAL } from "./roam.ts";
import { freePort } from "./port.ts";
import { chat, oppiPair, otherOwner, type Pi, pi, scripted, until } from "./setup.ts";

// "Write for the phone": what a chat's prompt has, read from the prompts its model was sent.

const SECTION = `<oppi-phone>\n${WRITING_GUIDE}\n</oppi-phone>`;
let its: Pi;
before(async () => {
  its = await pi({ mobile: { port: await freePort(), url: "https://pi.example:9443/" } });
});
after(async () => {
  assert.deepEqual(its.roam.errors(), []);
  await its.roam.close();
});

const choose = (on: boolean) => its.roam.as(its.browser, async (ctx) => (await ctx.get(PhoneWriting, {})).choose({ on }, ctx));
const isOn = () => its.roam.as(its.browser, async (ctx) => (await ctx.get(PhoneWriting, {})).on.value);
const kept = (session: string) => its.roam.server.host.root(async (ctx) => (await (await ctx.get(Writing, {})).chats.of.page({ session: session as never }, 1, ctx)).items.length, context);
const many = (count: number) => Array.from({ length: count }, (_, at) => `Answer ${at + 1}.`);
type Entries = readonly { readonly id: number; readonly kind: string; readonly model?: readonly any[] }[];
/** All of chat `id`'s conversation as Roam keeps it, what the model was told among it. */
const all = (id: string): Promise<Entries> =>
  its.roam.as(its.ann, async (ctx) => ((await withTicks((await openSession(ctx as Ctx, id)).feed, "read")!.entries({ order: "ascending", limit: 100 }, ctx)) as unknown as { items: Entries }).items);
/** Each time the prompt changed, by what it says since of the guide: its text, null once taken away, undefined for nothing. */
const told = async (id: string) => (await all(id)).flatMap(({ model = [] }) => model.filter(({ role }) => role === "system").map(({ sections }) => sections?.["oppi-phone"]));
const answers = async (id: string) => (await all(id)).filter(({ model = [] }) => model.some(({ role, content }) => role === "assistant" && content.some(({ type }: JsonRecord) => type === "text"))).length;
const answered = (id: string, count: number) => until(`answer ${count}`, async () => (await answers(id)) >= count);
/** Sends `words` to chat `id` as the app does on its socket. */
const onPhone = (id: string, words: string) =>
  its.roam.as(its.ann, async (ctx) => {
    const frames: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (frame: string) => void frames.push(JSON.parse(frame)) });
    await sessionSocket(socket as never, { params: { session: id } } as never, ctx as Ctx, "epoch", (<T>(work: (root: Ctx) => Promise<T>) => its.roam.server.host.root(work as never, context)) as never, LOCAL);
    socket.emit("message", JSON.stringify({ type: "prompt", sharing: ALLOWED, message: words, clientTurnId: `${id}:${words}`, requestId: "r1" }));
    const result = await until("the send", () => frames.find(({ type }) => type === "command_result"));
    socket.readyState = 3;
    socket.emit("close");
    assert.equal(result.success, true, JSON.stringify(result));
  });

it("is off at first: a message from the phone leaves the prompt as it is without all this", async () => {
  assert.equal(await isOn(), false);
  const { session, say } = await chat(its, "Off", many(3));
  await say("One");
  await answered(session, 1);
  await onPhone(session, "Two");
  await answered(session, 2);
  assert.deepEqual([await told(session), await kept(session)], [[undefined], 0]);
  // The same chat with a plugin that has none of it: Roam tells the model each change of the prompt, and there is none.
  const worker = join(its.roam.dir, "oppi/worker.ts");
  const whole = readFileSync(worker, "utf8");
  const without = whole.replace("  writingWorker(host, self);\n", "");
  assert.notEqual(without, whole);
  await its.roam.restart(() => writeFileSync(worker, without));
  await say("Three");
  await answered(session, 3);
  assert.deepEqual(await told(session), [undefined]);
  await its.roam.restart(() => writeFileSync(worker, whole));
});

it("comes with the first message from the phone, once, and stays the same through later ones and a restart", async () => {
  await choose(true);
  const { session, say } = await chat(its, "Harvest", many(6));
  await say("One");
  await answered(session, 1);
  assert.deepEqual(await told(session), [undefined]);
  await onPhone(session, "Two");
  await answered(session, 2);
  assert.deepEqual(await told(session), [undefined, SECTION]);
  // Before the answer to that very message.
  const entries = await all(session);
  const [guide, second] = [entries.findIndex(({ model }) => model?.some(({ sections }) => sections?.["oppi-phone"])), entries.findLastIndex(({ model }) => model?.some(({ role }) => role === "assistant"))];
  assert.ok(guide < second);
  assert.ok(JSON.stringify(entries.slice(0, second)).includes("Two"));
  await say("Three");
  await answered(session, 3);
  await onPhone(session, "Four");
  await answered(session, 4);
  assert.equal((await told(session)).length, 2);
  // A new worker, and an update that says it otherwise: this chat keeps its text.
  const file = join(its.roam.dir, "oppi/phone/writing-guide.ts");
  const text = readFileSync(file, "utf8");
  await its.roam.restart(() => writeFileSync(file, text.replace("The person reads", "Somebody reads")));
  await say("Five");
  await answered(session, 5);
  await onPhone(session, "Six");
  await answered(session, 6);
  await its.roam.restart(() => writeFileSync(file, text));
  assert.deepEqual((await told(session)).slice(2), []);
});

it("is there for the very first message, also when the session's worker hears of it late", async () => {
  await choose(true);
  const { session } = await chat(its, "Late", many(1));
  const worker = join(its.roam.dir, "oppi/phone/writing-worker.ts");
  const whole = readFileSync(worker, "utf8");
  const late = whole.replace(/guided = value;[^}]*/, (said) => `setTimeout(() => {${said}}, 500);`);
  assert.notEqual(late, whole);
  await its.roam.restart(() => writeFileSync(worker, late));
  await onPhone(session, "One");
  await answered(session, 1);
  assert.deepEqual(await told(session), [SECTION]);
  await its.roam.restart(() => writeFileSync(worker, whole));
});

/** Runs `use` on this Pi with file `name` of the plugin changed. */
async function changed(name: string, from: string, to: string, use: () => Promise<void>) {
  const file = join(its.roam.dir, "oppi/phone", name);
  const whole = readFileSync(file, "utf8");
  assert.equal(whole.split(from).length, 2, name);
  await its.roam.restart(() => writeFileSync(file, whole.replace(from, () => to)));
  try {
    await use();
  } finally {
    await its.roam.restart(() => writeFileSync(file, whole));
  }
}
const took = async (work: Promise<unknown>) => {
  const start = Date.now();
  await work;
  return Date.now() - start;
};

it("costs one wait of five seconds in a chat whose worker never says that it heard", async () => {
  await choose(true);
  const { session } = await chat(its, "Deaf", many(2));
  await changed("writing-worker.ts", "while (guided !== conversation)", "while (true)", async () => {
    assert.ok((await took(onPhone(session, "One"))) >= 4_500);
    await answered(session, 1);
    assert.ok((await took(onPhone(session, "Two"))) < 3_000);
    await answered(session, 2);
  });
});

it("holds no message longer than that when its own store hangs", async () => {
  await choose(true);
  const { session } = await chat(its, "Hanging", many(1));
  const guide = "guide: ({ session, conversation }, ctx) =>";
  await changed("writing.ts", guide, `${guide} ctx ? new Promise<boolean>((done) => setTimeout(done, 12_000, false)) :`, async () => {
    const ms = await took(onPhone(session, "One"));
    assert.ok(ms >= 4_500 && ms < 9_000, `${ms} ms`);
    await answered(session, 1);
  });
});

it("is in the first prompt of a chat the phone starts", async () => {
  await choose(true);
  const { project, session: other } = await chat(its, "Others", many(1));
  const { accessToken } = (await scripted(its, "Ann's iPhone").pair((await oppiPair(its)).url)).json;
  const call = async (method: string, path: string, body?: object) =>
    (await (await fetch(`http://127.0.0.1:${its.roam.server.port}${BASE}${path}`, { method, headers: { authorization: `Bearer ${accessToken}`, "content-type": "application/json" }, ...(body ? { body: JSON.stringify(body) } : {}) })).json()) as any;
  const { session, prompted } = await call("POST", `/workspaces/${project}/sessions`, { sharing: ALLOWED, prompt: "Hello", model: (await call("GET", `/models?place=${project}`)).models[0].id });
  assert.equal(prompted, true);
  await answered(session.id, 1);
  assert.deepEqual([await told(session.id), await kept(other)], [[SECTION], 0]);
  // The app lists it among this server's settings.
  const { sidebar } = await call("GET", "/server/info");
  assert.deepEqual(sidebar.find(({ id }: { id: string }) => id === "oppi.writing"), { id: "oppi.writing", title: "Write for the Phone", icon: "doc.text", order: 50, scopes: ["server"], at: "settings", settings: {} });
});

it("isn't told to subagents, though a person writes to one from the phone", async () => {
  await choose(true);
  const helper = await testModelProvider(its.roam.server, { workspace: (await global()) as never, by: its.ann as never, name: "Helper", script: many(2) }, context);
  const spawn = `return await tools.pi__subagents__tools__spawn(${JSON.stringify({ name: "scout", task: "Look at the roof.", model: { provider: helper, model: "faux-1", thinking: "off" } })})`;
  const { session } = await chat(its, "Lead", [callAnswer("codemode", { code: spawn }), ...many(3)] as never);
  await onPhone(session, "Send a scout");
  await answered(session, 2);
  const scout = await its.roam.as(its.ann, async (ctx) => {
    const { agent, conversation } = await openSession(ctx as Ctx, session);
    const { rows } = await known(agent.conversations, ({ rows }) => rows.length > 1, ctx);
    return `${session}.${rows.find((row) => row.conversation !== conversation)!.conversation}`;
  });
  await answered(scout, 1);
  await onPhone(scout, "And the gutter?");
  await answered(scout, 2);
  assert.deepEqual([await told(session), (await told(scout)).filter(Boolean)], [[SECTION], []]);
});
const global = () => its.roam.at(its.ann, GLOBAL, async (held) => (held as unknown as { info: { value: { workspace: string } } }).info.value.workspace);

it("is gone from the next request once it is switched off, and back with the switch", async () => {
  await choose(true);
  const { session, say } = await chat(its, "Switched", many(4));
  await onPhone(session, "One");
  await answered(session, 1);
  await choose(false);
  await onPhone(session, "Two");
  await answered(session, 2);
  assert.deepEqual(await told(session), [SECTION, null]);
  await choose(true);
  await say("Three");
  await answered(session, 3);
  assert.deepEqual(await told(session), [SECTION, null, SECTION]);
});

it("is the machine owner's to switch, on the page and in the app, and forgets a chat that is removed", async () => {
  await choose(false);
  const bob = await otherOwner(its);
  await assert.rejects(its.roam.as(bob, async (ctx) => (await ctx.get(PhoneWriting, {})).choose({ on: true }, ctx)));
  // The page inside the app changes nothing here either.
  const inApp = await its.signedIn(its.ann, "oppi.mobile");
  await assert.rejects(its.roam.as(inApp, async (ctx) => (await ctx.get(PhoneWriting, {})).choose({ on: true }, ctx)));
  const phone = await its.roam.phone(its.ann);
  const row = phone.watch("oppi.writing", "list");
  const page = await row.until(({ sections }) => sections?.[0].rows[0].value === false);
  assert.equal(page.sections[1].rows[0].text, WRITING_GUIDE);
  assert.equal((await row.act("switch", "on", { on: true })).ok, true);
  await row.until(({ sections }) => sections[0].rows[0].value === true);
  assert.equal(await isOn(), true);

  const { session, project } = await chat(its, "Gone", many(1));
  await onPhone(session, "One");
  assert.equal(await kept(session), 1);
  await its.roam.at(its.ann, project, (held, ctx) => (held as any).removeWorkspace({ workspace: session }, ctx));
  await until("its row to go", async () => (await kept(session)) === 0);
});
