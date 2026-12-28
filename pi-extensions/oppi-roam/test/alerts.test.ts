import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { chmodSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, it, mock } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, MyMarks, Question, until as untilValue, withAbortSignal, withTicks, Workspace } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { raiseAsServer, ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { ReadAt, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { ensureIdentityMaterial, identityConfigForDataDir, type JsonRecord, type SessionPush } from "../core/oppi.js";
import { Alerts } from "../inbox/alerts.ts";
import { askers } from "../inbox/askers.ts";
import { dueNow, failuresDue, noticeOf, noticesNow, wordless } from "../inbox/due.ts";
import { lasting } from "../inbox/lasting.ts";
import { markReading } from "../inbox/reading.ts";
import { answer, openInbox, waitingNow } from "../inbox/requests.ts";
import { AlertStore, NOTICES, type Switch } from "../inbox/store.ts";
import { lookBack } from "../inbox/whose.ts";
import type { OpenSocket, PairedPhone, Pairings } from "../phone/phones.ts";
import { openSessions, placesNow, sessionNow, whyFailed } from "../phone/places.ts";
import { openSession } from "../phone/session.ts";
import { openPush, registration, standInRelay, VECTORS } from "./relay.ts";
import { changing, GLOBAL, heldRun, type Roam, roam } from "./roam.ts";

const PACE = { quiet: 300, looking: 1200, again: 400, apart: 0 };
const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const until = async (what: string, is: () => unknown | Promise<unknown>) => {
  for (const end = Date.now() + 20_000; !(await is()); await wait(20)) if (Date.now() > end) throw new Error(`Never came: ${what}`);
};

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
let shop: string;
let global: string;
before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  // This file's own copy of the plugin's parts, which no plugin contributes to.
  askers.now = (request) => ({ title: "Schedules", symbol: "calendar", ...(chats.has(request) ? { chat: chats.get(request)! } : {}) });
  ann = await owner(pi.server, context);
  global = [...(await pi.as(ann, placesNow)).keys()][0] ?? "";
  shop = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Shop", input: { folder: pi.server.home } }, ctx))).workspace;
  eve = await person(pi.server, { name: "Eve", in: [shop as never], role: "participant" }, context);
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const ask = async (question: string) => ((await pi.at(eve, shop, (held, ctx) => held.raise({ type: Question.name, input: { question }, why: "" }, ctx))) as { request: string }).request;
/** A call of one of Roam's tools for places, as a made-up agent's answer. */
const calls = (tool: string, args: object) => callAnswer("codemode", { code: `return await tools.pi__things__workspace__${tool}(${JSON.stringify(args)})` });
/** Whether a process runs for session `id` now. */
const runs = (id: string) => pi.server.host.usableRegistry(ServerRuntime)?.value.currentWorker(id as never) !== undefined;
let models = 0;
const providers = new Map<string, string>();
const session = async (name: string, ...script: string[]) => {
  const provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script, name: `Faux ${(models += 1)}` }, context);
  const { workspace } = await pi.at(ann, shop, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name, input: { model: { provider, model: "faux-1", thinking: "off" } } }, ctx));
  providers.set(workspace, provider);
  return workspace;
};
const say = (to: string, words: string, by = ann) =>
  pi.as(by, async (ctx) => void (await withTicks((await openSession(ctx as Ctx, to)).feed, "send")?.submit({ parts: [words], whenBusy: "followUp", requestId: `${to}${words}` as never }, ctx)));
const markOf = async (id: string) => (await pi.as(ann, (ctx) => sessionNow(ctx, id))).mark;

/** Ann's phone away from a relay that keeps what it gets; each `start` is the alerts part started anew over what it stored. */
async function away(...args: (Switch | { readonly noticesPerHour: () => Readonly<Record<string, number>> })[]) {
  const wanted = args.filter((each): each is Switch => typeof each === "string");
  const perHour = args.find((each): each is { readonly noticesPerHour: () => Readonly<Record<string, number>> } => typeof each === "object")?.noticesPerHour;
  const folder = mkdtempSync(join(tmpdir(), "oppi-roam-alerts-"));
  const identity = ensureIdentityMaterial(identityConfigForDataDir(folder));
  const relay = await standInRelay();
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const paired: PairedPhone = { device: "dev_1", person: ann.person, name: "Ann", signIn: "s1" as never, called: "Phone", at: 0, used: 0, fresh: false, key: publicKey.export({ format: "jwk" }), open: [] };
  const phones = changing<readonly PairedPhone[] | undefined>([paired]);
  const pairings = changing<Pairings | undefined>({ waiting: [], paired: [], approving: [] });
  const shown = { inbox: false };
  // Somebody who has chosen to hear of nothing, and then of `wanted`.
  writeFileSync(join(folder, "alerts.json"), JSON.stringify({ phones: {}, wants: { [ann.person]: {} }, failures: {} }), { mode: 0o600 });
  const start = () => {
    const alerts = new Alerts({ store: new AlertStore(join(folder, "alerts.json")), identity, host: pi.server.host as never, phones, pairings, changed: changing<object>({}), inboxOpen: () => shown.inbox, ...(perHour ? { noticesPerHour: perHour } : {}), log: () => {}, pace: PACE });
    alerts.setRelay(relay.origin);
    const stop = new AbortController();
    const done = pi.server.host.root((ctx) => alerts.run(ctx as Ctx), withAbortSignal(stop.signal, context));
    return {
      alerts,
      stop: async () => {
        stop.abort();
        await done.catch(() => {});
        await alerts.settled();
      },
    };
  };
  const signed = (sendToken: string, to = relay.origin) => registration({ device: "dev_1", key: privateKey, fingerprint: identity.fingerprint, relay: to, sendToken });
  const body = (change: JsonRecord = {}) => ({ ...signed("osp1.r.p.one"), ...change });
  let running = start();
  assert.equal((await running.alerts.register("s1" as never, body(), context as Ctx)).status, 200);
  for (const each of wanted) await pi.as(ann, (ctx) => running.alerts.want(each, true, ctx));
  return {
    folder,
    relay,
    pairings,
    shown,
    body,
    registers: (sendToken: string, to?: string) => pi.as(ann, async (ctx) => (await running.alerts.register("s1" as never, signed(sendToken, to), ctx as Ctx)).status),
    get alerts() {
      return running.alerts;
    },
    /** The app's sockets now. */
    opens: (...open: OpenSocket[]) => phones.set([{ ...paired, open }]),
    phones,
    /** `between`: while it is stopped. */
    restart: async (between = () => {}) => {
      await running.stop();
      between();
      running = start();
    },
    read: () => Promise.all(relay.pushed.map(({ envelope }) => openPush(envelope, identity.publicKeyRaw))),
    close: async () => {
      await running.stop();
      await relay.close();
      rmSync(folder, { recursive: true });
    },
  };
}
const socket = (chat?: string, alive = true): OpenSocket => ({ ...(chat ? { session: chat } : {}), answers: async () => alive });

it("reads and refuses the app's own test envelopes as the app does", async () => {
  for (const { valid, invalid } of [VECTORS, VECTORS.xwing]) {
    for (const each of valid) assert.deepEqual(await openPush(each.envelope, VECTORS.server.publicKey, VECTORS.now), each.plaintext, each.name);
    for (const each of invalid) await assert.rejects(openPush(each.envelope, VECTORS.server.publicKey, VECTORS.now), new RegExp(`^Error: ${each.reason}$`), each.name);
  }
});

it("registers only a paired phone, by its own key and for this relay", async () => {
  const phone = await away();
  try {
    const status = (signIn: string, body: JsonRecord) => phone.alerts.register(signIn as never, body, context as Ctx).then(({ status }) => status);
    assert.deepEqual(
      [await status("s2", phone.body()), await status("s1", phone.body({ sendToken: "osp1.r.p.other" })), await status("s1", phone.body({ events: "blocked" })), phone.alerts.reach("s1" as never), phone.alerts.reach("s2" as never)],
      [403, 401, 400, "on", "phoneOff"],
    );
    assert.equal(statSync(join(phone.folder, "alerts.json")).mode & 0o777, 0o600);
    phone.alerts.setRelay("https://other.example");
    assert.deepEqual([phone.alerts.reach("s1" as never), await status("s1", phone.body())], ["phoneOff", 409]);
    phone.alerts.setRelay(undefined);
    assert.deepEqual([phone.alerts.reach("s1" as never), await status("s1", phone.body())], ["noRelay", 409]);
    phone.alerts.setRelay(phone.relay.origin);
    // The phone part not being there says nothing; a phone it no longer lists is unpaired.
    phone.phones.set(undefined);
    await wait(500);
    phone.phones.set([]);
    await until("the relay forgets it", () => phone.relay.released.length === 1);
    assert.ok(!readFileSync(join(phone.folder, "alerts.json"), "utf8").includes("osp1."));
  } finally {
    await phone.close();
  }
});

it("tells a waiting request once, sealed, and nothing before it is wanted or once it is answered", async () => {
  const phone = await away();
  try {
    await ask("Before you wanted any?");
    await pi.as(ann, (ctx) => phone.alerts.want("requests", true, ctx));
    const quick = await ask("Answered at once?");
    await pi.as(ann, (ctx) => answer(quick, undefined, { text: "Yes" }, ctx));
    await ask("Shall we open on Sunday?");
    await until("an alert", () => phone.relay.pushed.length > 0);
    await phone.restart();
    await wait(1500);
    const { ts: _ts, ...words } = (await phone.read())[0] ?? {};
    assert.equal(phone.relay.pushed.length, 1);
    assert.deepEqual(words, { v: 1, event: "blocked", kind: "question", sessionId: shop, workspaceId: shop, link: "oppi://panel?id=oppi.inbox", title: "Question", subtitle: "Eve · Shop", body: "Shall we open on Sunday?" });
    assert.ok(!JSON.stringify(phone.relay.pushed).includes("Sunday"));
    await pi.as(ann, (ctx) => phone.alerts.want("requests", false, ctx));
    await ask("After you wanted none?");
    await wait(1000);
    assert.equal(phone.relay.pushed.length, 1);
  } finally {
    await phone.close();
  }
});

it("holds a request while the app is open, and drops it once its page showed it", async () => {
  const phone = await away("requests");
  try {
    phone.opens(socket());
    await ask("In front of you?");
    await wait(1000);
    assert.equal(phone.relay.pushed.length, 0);
    phone.opens();
    await until("the held alert", () => phone.relay.pushed.length === 1);
    // A socket that no longer answers is no open app.
    phone.opens(socket(undefined, false));
    await ask("Lost your network?");
    await until("the second", () => phone.relay.pushed.length === 2);
    phone.opens(socket());
    phone.shown.inbox = true;
    await ask("Read in the Inbox?");
    await wait(2000);
    phone.shown.inbox = false;
    phone.opens();
    await wait(1000);
    assert.equal(phone.relay.pushed.length, 2);
  } finally {
    await phone.close();
  }
});

it("tries again what the relay didn't take, also after a restart, and never twice what it took", async () => {
  const phone = await away("requests");
  try {
    phone.relay.how.status = 500;
    await ask("Is the relay down?");
    await wait(1000);
    await phone.restart();
    phone.relay.how.status = 200;
    await until("the alert", () => phone.relay.pushed.length === 1);
    // Stopped while a push is on its way: it is waited for and noted.
    phone.relay.how.slow = 800;
    await ask("In the middle of an update?");
    await until("the push", () => phone.relay.pushed.length === 2);
    await phone.restart();
    await wait(1500);
    assert.equal(phone.relay.pushed.length, 2);
    // The relay forgot the phone: so does this Pi, until it registers again with another token.
    Object.assign(phone.relay.how, { slow: 0, status: 410 });
    await ask("Is the phone gone?");
    await until("the phone forgotten", () => phone.alerts.reach("s1" as never) === "phoneOff");
    assert.deepEqual(((await phone.alerts.register("s1" as never, phone.body(), context as Ctx)) as { value: unknown }).value, { error: "send_token_gone" });
    phone.relay.how.status = 200;
    assert.equal(await phone.registers("osp1.r.p.two"), 200);
    await until("the request still open", () => phone.relay.pushed.length === 3);
    await wait(1000);
    assert.deepEqual((await phone.read()).map(({ body }) => body), ["Is the relay down?", "In the middle of an update?", "Is the phone gone?"]);
  } finally {
    await phone.close();
  }
});

it("tells of sessions the person wrote to, once each, when they have not read them", async () => {
  const [mine, read, theirs] = [await session("Fix login", "All fixed.", "Fixed again."), await session("Read here", "You saw this."), await session("Eve's", "Not for Ann.")];
  const phone = await away("answers");
  try {
    await say(theirs, "Hello", eve);
    await say(read, "Hello");
    await until("the answer", async () => Number((await pi.as(ann, (ctx) => sessionNow(ctx, read))).lastAgentReplyAt) > 0);
    await pi.as(ann, async (ctx) => (await ctx.get(MyMarks, {})).set({ workspace: read as never, row: read as never, mark: ReadAt.name, value: Date.now() }, ctx));
    await say(mine, "Fix it");
    await until("an alert", () => phone.relay.pushed.length > 0);
    await wait(1500);
    const { ts: _ts, ...words } = (await phone.read())[0] ?? {};
    assert.deepEqual([phone.relay.pushed.length, words], [1, { v: 1, event: "notify", sessionId: mine, workspaceId: shop, title: "Fix login", subtitle: "Answered", body: "All fixed." }]);
    await say(mine, "And again");
    await until("the next answer's", () => phone.relay.pushed.length === 2);
    // One session's alerts take each other's place.
    assert.equal(phone.relay.pushed[0]?.collapseId, phone.relay.pushed[1]?.collapseId);
  } finally {
    await phone.close();
  }
});

it("takes a failed run once, one under way when alerts were turned on too, an answer beside work still going on for itself, and no session at work or stopped", async () => {
  const since = 1000;
  const row = (id: string, touchedAt: number, summary: object, read?: number) => ({ row: id, touchedAt, summary: { busy: 0, answeredAt: 0, ...summary }, marks: read ? { [ReadAt.name]: read } : {} });
  const sessions = [
    row("failed", 2000, { run: "failed" }),
    row("failed-before", 500, { run: "failed" }),
    row("was-working", 500, { run: "failed" }),
    row("working", 2000, { run: "busy", busy: 1 }),
    row("subagent-working", 2000, { run: "idle", busy: 1, answeredAt: 2000 }),
    row("stopped", 2000, { run: "stopped", answeredAt: 500 }),
    row("answered", 2000, { run: "idle", answeredAt: 3000 }, 2999),
    row("read", 2000, { run: "idle", answeredAt: 3000 }, 3000),
  ];
  const sources = { person: "p", wants: { failures: { since, working: ["was-working", "stopped"] }, answers: { since } }, sessions: sessions as never, host: pi.server.host as never };
  const due = [...failuresDue({ ...sources, failedAt: () => 1500 }), ...(await dueNow({ ...sources, inbox: {} as never }, context as Ctx))];
  assert.deepEqual(due.filter(({ at }) => at === 1500).length, 2);
  assert.deepEqual(due.map(({ key }) => key).sort(), ["session:answered:3000", "session:failed:failed:2000", "session:subagent-working:2000:early", "session:was-working:failed:500"]);
});

it("says why a run failed in words, and nothing for a code it doesn't know", () => {
  const known = ["model_error", "no_model", "interrupted", "restart_limit", "turn_limit", "nothing_to_answer", "faulted", "orphaned"];
  for (const reason of known) assert.match(whyFailed({ reason }) ?? "", /^[A-Z][A-Za-z' ]{10,40}$/, reason);
  assert.deepEqual([whyFailed({ reason: "new_code" }), whyFailed({ reason: "toString" }), whyFailed({}), whyFailed(null)], [undefined, undefined, undefined, undefined]);
});

it("tells a session's question, and not also that it answered", async () => {
  const asking = await session("Clean up", calls("ask", { question: "Delete the old table?", choices: ["Keep", "Delete"] }), "I asked.");
  const phone = await away("requests", "failures", "answers");
  try {
    await say(asking, "Clean up");
    await until("an alert", () => phone.relay.pushed.length > 0);
    await wait(1500);
    const all = await phone.read();
    assert.deepEqual(all.map(({ event, sessionId, workspaceId, subtitle, body }) => [event, sessionId, workspaceId, subtitle, body]), [["blocked", asking, shop, "Clean up", "Delete the old table?"]]);
  } finally {
    await phone.close();
  }
});

it("leaves no session's process running for its alert", async () => {
  const chats = [await session("One", "First."), await session("Two", "Second.")];
  const phone = await away("answers");
  try {
    for (const chat of chats) await say(chat, "Hello");
    await until("both alerts", () => phone.relay.pushed.length === 2);
    await until("their processes to end", () => !chats.some(runs));
  } finally {
    await phone.close();
  }
});

it("tells a failure once, and not to a phone that registers after it", async () => {
  const chat = await session("Broken", "Never said.");
  const phone = await away("failures");
  try {
    await pi.at(ann, GLOBAL, (held, ctx) => held.removeThing({ thing: providers.get(chat) ?? "" }, ctx));
    await say(chat, "Hello");
    await until("the failure", () => phone.relay.pushed.length === 1);
    const [{ event, title, subtitle, body } = {}] = await phone.read();
    assert.deepEqual([event, title, subtitle, body], ["error", "Session Failed", "Broken", "Stopped with an error."]);
    const { mark, reason } = await pi.as(ann, (ctx) => sessionNow(ctx, chat));
    assert.deepEqual([mark, reason], ["failed", "Its model isn't available"]);
    // Push turned off and on again in the app: nothing it was told is kept, and what is old stays untold.
    phone.alerts.unregister("s1" as never);
    await wait(500);
    assert.equal(await phone.registers("osp1.r.p.two"), 200);
    await phone.restart();
    await wait(1500);
    assert.equal(phone.relay.pushed.length, 1);
  } finally {
    await phone.close();
  }
});

it("sends nothing for what was dealt with, or is wanted no more, while the alert before it went out", async () => {
  const phone = await away("requests");
  try {
    phone.relay.how.slow = 1500;
    for (const after of [(second: string, ctx: Ctx) => answer(second, undefined, "decline", ctx), (_: string, ctx: Ctx) => phone.alerts.want("requests", false, ctx)]) {
      const before = phone.relay.pushed.length;
      const [first, second] = [await ask("The first?"), await ask("The second?")];
      await until("the first", () => phone.relay.pushed.length === before + 1);
      await pi.as(ann, (ctx) => after(second, ctx as Ctx));
      await wait(3000);
      assert.equal(phone.relay.pushed.length, before + 1);
      await pi.as(ann, (ctx) => answer(first, undefined, "decline", ctx));
    }
  } finally {
    await phone.close();
  }
});

it("says why a question is asked once it is answered, short and without secrets, and not in its alert", async () => {
  const phone = await away("requests");
  try {
    const why = `The old key Bearer s3cr3t is out ${"again and ".repeat(25)}\nA second line`;
    const { request } = (await pi.at(eve, shop, (held, ctx) => held.raise({ type: Question.name, input: { question: "Change the key?", choices: ["Yes", "No"] }, why }, ctx))) as { request: string };
    await until("the alert", () => phone.relay.pushed.length === 1);
    assert.equal((await phone.read())[0]?.body, "Change the key?");
    await pi.as(ann, (ctx) => answer(request, undefined, { choice: 0 }, ctx));
    const page = await (await pi.phone(ann)).watch("oppi.inbox", "list").until(({ sections }) => sections?.some(({ id, rows }: { id: string; rows: JsonRecord[] }) => id === "history" && rows.some(({ title }) => title === "Change the key?")));
    const { subtitle } = page.sections.at(-1).rows.find(({ title }: JsonRecord) => title === "Change the key?");
    assert.match(subtitle, /^The old key Bearer \[REDACTED\] is out (again and )+again and\nYour answer: Yes\nEve · Shop$/);
  } finally {
    await phone.close();
  }
});

/** What a plugin asks Ann about the shop; `chat`: the session it says it asks it for. */
const asksAsPlugin = async (question: string, chat?: string, workspace = shop) => {
  const { request } = await pi.server.host.root(
    async (root) => raiseAsServer(await root.get(Things, {}), Question, { workspace: workspace as never, input: { question, choices: ["Yes", "No", "Never"] }, why: "", by: { kind: "plugin", plugin: "acme.plants" as never }, to: [ann.person] }, root),
    context,
  );
  if (chat) chats.set(request, chat);
  return request as string;
};
const chats = new Map<string, string>();

it("tells of each kind of request with the app closed, and once the app is left where another chat was open", async () => {
  const asks: Record<string, (at: string) => Promise<{ readonly chat?: string }>> = {
    "Needs Approval: Make an agent Admin": async (at) => ({ chat: await asked(`Set up ${at}`, "ask_elevation", { workspace: shop, why: "To install a tool." }) }),
    "Needs Approval: Make: document “Menu”": async (at) => ({ chat: await asked(`Write ${at}`, "request", { kind: "pi.markdown-documents.document", workspace: shop, why: "For Sunday.", prefill: { name: "Menu", input: { markdown: "Soup" } } }) }),
    "Question: Delete the old table?": async (at) => ({ chat: await asked(`Clean ${at}`, "ask", { question: "Delete the old table?" }) }),
    "Question: New schedule: “Night watch”?": async (at) => {
      const chat = await session(`Plan ${at}`);
      await asksAsPlugin("New schedule: “Night watch”?\nEvery day at 3:00", chat);
      return { chat };
    },
    // A plugin from before it named the chat.
    "Question: New schedule: “Old watch”?": async () => (await asksAsPlugin("New schedule: “Old watch”?\nEvery day at 3:00"), {}),
  };
  const asked = async (name: string, tool: string, args: object) => {
    const chat = await session(name, calls(tool, args), "I asked.");
    // An agent asks for a thing outside its session only where it has a role.
    if (tool === "request") await pi.at(ann, shop, (held, ctx) => (held as any).setRole({ party: { kind: "agent", session: chat }, role: "participant" }, ctx));
    await say(chat, "Go");
    return chat;
  };
  for (const [words, raise] of Object.entries(asks)) {
    const phone = await away("requests");
    try {
      const news = async (at: number) => {
        await until(`an alert: ${words}`, () => phone.relay.pushed.length > at);
        const { title, body, sessionId, link } = (await phone.read())[at]!;
        return [`${title}: ${body}`, sessionId, link];
      };
      // What no chat shows opens the Inbox, never a chat that isn't there.
      const wanted = ({ chat }: { readonly chat?: string }) => [words, chat ?? shop, chat ? undefined : "oppi://panel?id=oppi.inbox"];
      const closed = await raise("closed");
      assert.deepEqual(await news(0), wanted(closed));
      phone.opens(socket("another"));
      const open = await raise("open");
      await wait(2000);
      assert.equal(phone.relay.pushed.length, 1, words);
      phone.opens();
      assert.deepEqual(await news(1), wanted(open));
    } finally {
      await phone.close();
    }
  }
});

it("looks again and again at what waits without another reference, which would stay as long as a phone is paired", async () => {
  const chat = await session("Look again", calls("ask_elevation", { workspace: shop, why: "To install a tool." }), "I asked.");
  await say(chat, "Go");
  await until("the request", async () => (await markOf(chat)) === "needs_you");
  const named = await asksAsPlugin("New schedule: “Look again”?", chat);
  await pi.as(ann, async (own) => {
    const ctx = own as Ctx;
    const inbox = await openInbox(ctx);
    const sources = { person: ann.person, wants: { requests: { since: 1 } }, inbox, sessions: [], host: pi.server.host as never };
    const about = async () => (await dueNow(sources, ctx)).flatMap(({ chat, session }) => (session === undefined ? [] : [[session, chat]]));
    const first = await about();
    assert.deepEqual(first.filter(([session]) => session === chat), [[chat, chat], [chat, chat]]);
    await noticesNow(inbox, ctx);
    const get = mock.method(ctx, "get");
    for (let at = 0; at < 5; at += 1) assert.deepEqual([await about(), (await noticesNow(inbox, ctx)).some(({ view }) => view.request === named)], [first, false]);
    assert.equal(get.mock.callCount(), 0);
    get.mock.restore();
    // One settled is forgotten, and one that comes is found out.
    await answer(named, undefined, "decline", ctx);
    const next = await asksAsPlugin("New schedule: “Another”?", chat);
    await until("the other one", async () => (await dueNow(sources, ctx)).some(({ key, chat: shown }) => key === `request:${next}` && shown === chat));
    for (const view of await waitingNow(inbox, ctx)) await answer(view.request, undefined, "decline", ctx);
  });
});

it("tells of a request whose session doesn't come, once the time for a read is over", async () => {
  const view = { request: "r1", type: "pi.things.elevation", conversation: { session: "s1", key: "7" }, workspace: "s1", raisedAt: 2, canWithdraw: false, input: {}, description: "", why: "" };
  const inbox = { actionablePage: async () => ({ rows: [view] }) };
  const host = { root: (_work: unknown, limited: Ctx) => new Promise((_, reject) => limited.abortSignal?.addEventListener("abort", () => reject(new Error("late")), { once: true })) };
  const timeout = mock.method(AbortSignal, "timeout", () => {
    const stop = new AbortController();
    setTimeout(() => stop.abort(), 50);
    return stop.signal;
  });
  try {
    const due = dueNow({ person: ann.person, wants: { requests: { since: 1 } }, inbox: inbox as never, sessions: [], host: host as never }, context as Ctx);
    const said = await Promise.race([due, wait(3000).then(() => undefined)]);
    assert.deepEqual(said?.map(({ key, chat }) => [key, chat]), [["request:r1", undefined]]);
  } finally {
    timeout.mock.restore();
  }
});

it("takes an approval for seen where its own chat stayed open, which shows it", async () => {
  const chat = await session("Set up", calls("ask_elevation", { workspace: shop, why: "To install a tool." }), "I asked.");
  const phone = await away("requests");
  try {
    phone.opens(socket(chat));
    await say(chat, "Set up");
    await until("the request", async () => (await markOf(chat)) === "needs_you");
    await wait(2500);
    phone.opens();
    await wait(1000);
    assert.equal(phone.relay.pushed.length, 0);
  } finally {
    await phone.close();
  }
});

it("finds the person's own message far back, and says when it is too long to tell", async () => {
  const entries = (count: number, author?: string) => async ({ maxEntry = count, limit }: { maxEntry?: number; limit: number }) => {
    const items = Array.from({ length: Math.min(limit, maxEntry) }, (_, at) => maxEntry - at).map((id) =>
      id === 1 && author
        ? { id, kind: "pi.harness.input", data: { author: { kind: "person", person: author, name: "" } } }
        : { id, kind: "pi.assistant", model: [{ role: "assistant", content: [{ type: "text", text: `Step ${id}` }] }] },
    );
    return { items, more: maxEntry > limit };
  };
  const answered = async (count: number, author?: string) => {
    const { wrote, answer } = await lookBack("ann", entries(count, author) as never, context as Ctx);
    return [wrote, answer];
  };
  assert.deepEqual([await answered(900, "ann"), await answered(900, "eve"), await answered(900), await answered(5000, "ann")], [[true, "Step 900"], [false, "Step 900"], [false, "Step 900"], [undefined, "Step 5000"]]);
});

it("redacts push alerts for projects marked Private in Pi Roam, not normal unshared sessions", async () => {
  const vault = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Vault", input: { folder: pi.server.home, private: true } }, ctx))).workspace;
  const prov1 = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script: ["Secret vault answer."], name: `Faux ${(models += 1)}` }, context);
  const inVault = (await pi.at(ann, vault, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Vault chat", input: { model: { provider: prov1, model: "faux-1", thinking: "off" } } }, ctx))).workspace;
  const prov2 = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script: ["Normal personal answer."], name: `Faux ${(models += 1)}` }, context);
  const unshared = (await pi.at(ann, shop, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Personal chat", input: { model: { provider: prov2, model: "faux-1", thinking: "off" }, shared: false } }, ctx))).workspace;
  const phone = await away("answers");
  try {
    await say(inVault, "Hello");
    await until("vault alert", () => phone.relay.pushed.length === 1);
    await say(unshared, "Hello");
    await until("unshared alert", () => phone.relay.pushed.length === 2);
    const said = await phone.read();
    assert.deepEqual(
      said.map(({ sessionId, title, body }) => [sessionId, title, body]),
      [
        [inVault, "Answered", "A session has answered."],
        [unshared, "Personal chat", "Normal personal answer."],
      ],
    );
  } finally {
    await phone.close();
  }
  // Nor does an open app's own banner say it.
  await asksAsPlugin("Open the vault?", undefined, vault);
  await asksAsPlugin("Open the shop?");
  const notices = await pi.as(ann, async (ctx) => Promise.all((await noticesNow(await openInbox(ctx as Ctx), ctx as Ctx)).map((notice) => noticeOf(notice, pi.server.host as never, ctx as Ctx))));
  assert.deepEqual(notices.filter(({ title }) => title === "Open the shop?").length, 1);
  assert.deepEqual(notices.filter(({ workspaceId }) => workspaceId === vault).map(({ kind, title }) => [kind, title]), [["question", undefined]]);
});

it("redacts every alert under Global once it is Private, which it isn't on a fresh Pi", async () => {
  const held = (ctx: Ctx) => ctx.get(Workspace, { workspace: GLOBAL as never });
  const close = (closed: boolean) => pi.as(ann, async (ctx) => void (await withTicks(await held(ctx as Ctx), "share")?.setPrivate({ private: closed }, ctx)));
  const isPrivate = () =>
    pi.as(ann, async (ctx) => {
      const info = (await held(ctx as Ctx)).info.value;
      return info.present ? info.private : undefined;
    });
  assert.equal(await isPrivate(), false);
  const chat = await session("Hedges", "Open answer.", "Closed answer.");
  const phone = await away("answers");
  try {
    await say(chat, "One");
    await until("an alert", () => phone.relay.pushed.length === 1);
    await close(true);
    assert.equal(await isPrivate(), true);
    await say(chat, "Two");
    await until("a second alert", () => phone.relay.pushed.length === 2);
    assert.deepEqual(
      (await phone.read()).map(({ title, body }) => [title, body]),
      [
        ["Hedges", "Open answer."],
        ["Answered", "A session has answered."],
      ],
    );
  } finally {
    await close(false);
    await phone.close();
  }
});

it("marks a session read in Roam when the phone opens it, and an answer when it stayed or left in front", async () => {
  const chat = await session("Reading", "One.", "Two.", "Three.", "Four.");
  const phones = changing<readonly PairedPhone[] | undefined>([]);
  const opens = (...open: OpenSocket[]) => phones.set([{ device: "dev_1", person: ann.person, name: "Ann", signIn: "s1" as never, called: "Phone", at: 0, used: 0, fresh: false, key: {}, open }]);
  const stop = new AbortController();
  const done = pi.server.host.root(
    (ctx) => markReading({ host: pi.server.host as never, phones, lookingMs: 1000, clock: changing<object>({}) }, ctx as Ctx),
    withAbortSignal(stop.signal, context),
  );
  const answered = async (words: string) => {
    const before = Number((await pi.as(ann, (ctx) => sessionNow(ctx, chat))).lastAgentReplyAt ?? 0);
    await say(chat, words);
    await until("the answer", async () => Number((await pi.as(ann, (ctx) => sessionNow(ctx, chat))).lastAgentReplyAt) > before);
  };
  /** Up to when it is read in Roam. */
  const readAt = () =>
    pi.as(ann, async (ctx) => Number((await untilValue(await openSessions(ctx as Ctx), () => true, ctx)).rows.find(({ row }) => (row as string) === chat)?.marks[ReadAt.name] ?? 0));
  const unread = () => until("unread", async () => (await markOf(chat)) === "unread");
  const read = (how: string) => until(`read by ${how}`, async () => (await markOf(chat)) === null);
  try {
    await answered("1");
    // A chat whose app doesn't answer is read by opening it, and by nothing after: however long the next answer takes.
    opens(socket(chat, false));
    await until("read by opening", async () => (await readAt()) > 0);
    // Put away with the chat open, as iOS does it: every socket closes at once.
    await answered("2");
    opens();
    await unread();
    await wait(300);
    assert.equal(await markOf(chat), "unread");
    // Opened again; then it left the chat with the app in front.
    const app = socket();
    opens(app, socket(chat, false));
    await read("opening");
    await answered("3");
    await unread();
    opens(app);
    await read("leaving");
    opens(app, socket(chat));
    await wait(300);
    await answered("4");
    await read("staying");
  } finally {
    stop.abort();
    await done.catch(() => {});
  }
});

it("sends what is due in the order it happened", async () => {
  const chats = [await session("One", "1."), await session("Two", "2."), await session("Three", "3.")];
  const phone = await away("answers");
  try {
    for (const chat of chats) {
      await say(chat, "Hello");
      await until("its answer", async () => Number((await pi.as(ann, (ctx) => sessionNow(ctx, chat))).lastAgentReplyAt ?? 0) > 0);
    }
    await until("all three", () => phone.relay.pushed.length === 3);
    assert.deepEqual((await phone.read()).map(({ title }) => title), ["One", "Two", "Three"]);
  } finally {
    await phone.close();
  }
});

it("reads alerts of one batch side by side, and sends them in their order", async () => {
  const since = Date.now() - 1;
  const chats = [await session("Batch One", "1."), await session("Batch Two", "2."), await session("Batch Three", "3.")];
  for (const chat of chats) {
    await say(chat, "Hello");
    await until("its answer", async () => Number((await pi.as(ann, (ctx) => sessionNow(ctx, chat))).lastAgentReplyAt ?? 0) > 0);
  }
  // Wait until all three sessions are idle and visible in `openSessions` so all three enter the very first batch together.
  await until("all three idle in sessions list", () =>
    pi.as(ann, async (ctx) => {
      const rows = (await untilValue(await openSessions(ctx as Ctx), () => true, ctx)).rows;
      return chats.every((chat) => {
        const s = rows.find((r) => (r.row as string) === chat)?.summary as { run?: string; busy?: number; answeredAt?: number } | undefined;
        return s?.run === "idle" && !s.busy && (s.answeredAt ?? 0) > since;
      });
    }),
  );
  // Register first so `from` is before the three answers, then start Alerts once all three have answered.
  const folder = mkdtempSync(join(tmpdir(), "oppi-roam-batch-"));
  const identity = ensureIdentityMaterial(identityConfigForDataDir(folder));
  const relay = await standInRelay();
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const paired: PairedPhone = { device: "dev_1", person: ann.person, name: "Ann", signIn: "s1" as never, called: "Phone", at: 0, used: 0, fresh: false, key: publicKey.export({ format: "jwk" }), open: [] };
  const store = new AlertStore(join(folder, "alerts.json"));
  store.want(ann.person, "answers", { since });

  const stop = new AbortController();
  const readCtx = withAbortSignal(stop.signal, context);
  let readsStarted = 0;
  let othersFinished = 0;
  let releaseFirst = () => {};
  const othersDone = new Promise<void>((resolve) => {
    releaseFirst = resolve;
  });
  stop.signal.addEventListener("abort", releaseFirst, { once: true });
  /** The loops of one person, begun before any read: alerts, alerts of failures, failed sessions. */
  let loops = 3;
  const logs: string[] = [];
  const host = {
    root: async <T>(work: (ctx: unknown) => Promise<T>, ctx: unknown, options?: { principal?: unknown }) => {
      if (options?.principal !== undefined) {
        if (loops > 0) {
          loops -= 1;
          return pi.server.host.root(work as never, ctx as never, options as never);
        }
        const nth = (readsStarted += 1);
        // Strip `#read`'s wall-clock `READ_MS` timeout in this test (keeping `stop.signal` for teardown) so a loaded
        // machine cannot turn a slow read into `"unread"` and reorder via retry; production `READ_MS` is unchanged.
        if (nth === 1) {
          const result = await pi.server.host.root(work as never, readCtx as never, options as never);
          // Hold the first alert until the other two have both started AND finished reading: proves side-by-side
          // reading and in-order sending even when the first finishes reading last, without depending on the clock.
          await othersDone;
          return result;
        }
        try {
          return await pi.server.host.root(work as never, readCtx as never, options as never);
        } finally {
          if ((othersFinished += 1) === 2) releaseFirst();
        }
      }
      return pi.server.host.root(work as never, readCtx as never, options as never);
    },
  };
  const setupAlerts = new Alerts({
    store,
    identity,
    host: pi.server.host as never,
    phones: changing<readonly PairedPhone[] | undefined>([paired]),
    pairings: changing<Pairings | undefined>({ waiting: [], paired: [], approving: [] }),
    changed: changing<object>({}),
    inboxOpen: () => false,
    log: () => {},
    pace: { quiet: 0, looking: 1200, again: 400 },
  });
  setupAlerts.setRelay(relay.origin);
  assert.equal(
    (await setupAlerts.register("s1" as never, registration({ device: "dev_1", key: privateKey, fingerprint: identity.fingerprint, relay: relay.origin, sendToken: "osp1.r.p.batch" }), context as Ctx)).status,
    200,
  );
  // Make registration `from` older than the three answers so all three are due immediately in one batch.
  const saved = JSON.parse(readFileSync(join(folder, "alerts.json"), "utf8"));
  saved.phones.dev_1.from = since;
  store.stop();
  writeFileSync(join(folder, "alerts.json"), JSON.stringify(saved), { mode: 0o600 });
  const batchAlerts = new Alerts({
    store: new AlertStore(join(folder, "alerts.json")),
    identity,
    host: host as never,
    phones: changing<readonly PairedPhone[] | undefined>([paired]),
    pairings: changing<Pairings | undefined>({ waiting: [], paired: [], approving: [] }),
    changed: changing<object>({}),
    inboxOpen: () => false,
    log: (words) => void logs.push(words),
    pace: { quiet: 0, looking: 1200, again: 400 },
  });
  batchAlerts.setRelay(relay.origin);

  const done = pi.server.host.root((ctx) => batchAlerts.run(ctx as Ctx), readCtx);
  try {
    await until("all three batch alerts pushed", () => relay.pushed.length === 3);
    assert.deepEqual(logs, []);
    assert.equal(readsStarted, 3);
    assert.equal(othersFinished, 2);
    const read = await Promise.all(relay.pushed.map(({ envelope }) => openPush(envelope, identity.publicKeyRaw)));
    assert.deepEqual(read.map(({ title }) => title), ["Batch One", "Batch Two", "Batch Three"]);
  } finally {
    stop.abort();
    await done.catch(() => {});
    await batchAlerts.settled();
    await relay.close();
    rmSync(folder, { recursive: true, force: true });
  }
});

it("says what waits by its kind, as an Oppi server does, and never what stands under its first line", async () => {
  const view = { request: "r1", type: "acme.plants.water", asker: "Eve", place: "Root › Shop", workspace: shop, description: "Water the plants?\npump --all", why: "", input: {}, raisedAt: 2, canWithdraw: false };
  const says = async (more: object) => {
    const [due] = await dueNow({ person: "p", wants: { requests: { since: 1 } }, inbox: { actionablePage: async () => ({ rows: [{ ...view, ...more }] }) } as never, sessions: [], host: pi.server.host as never }, context as Ctx);
    const push = (await pi.as(ann, (ctx) => due!.words(ctx as Ctx)))!.push as SessionPush;
    const { title, body } = wordless(push);
    return [push.event, push.kind, push.title, push.body, title, body];
  };
  const asks = (question: string) => says({ type: Question.name, input: { question }, description: question });
  assert.deepEqual(
    [await says({}), await asks("Run this?\n\n```sh\nrm old.db\n```"), await asks("```sh\nrm old.db\n```"), await says({ type: "pi.mcp.sign-in", description: "Sign in to MCP server 0190" })],
    [
      ["blocked", "permission", "Needs Approval", "Water the plants?", "Needs Approval", "Waiting for your approval."],
      ["blocked", "question", "Question", "Run this?", "Question", "Waiting for your answer."],
      ["blocked", "question", "Question", "Waiting for your answer.", "Question", "Waiting for your answer."],
      ["blocked", "auth", "Sign-in Needed", "Waiting for you to sign in.", "Sign-in Needed", "Waiting for you to sign in."],
    ],
  );
});

it("tells of no answer to who had the one switch for both, and leaves their choice to the version before", () => {
  const folder = mkdtempSync(join(tmpdir(), "oppi-roam-wants-"));
  const file = join(folder, "alerts.json");
  const had = { requests: { since: 1 }, sessions: { since: 2, working: ["s1"] } };
  const write = (wants: object) => writeFileSync(file, JSON.stringify({ phones: {}, wants, failures: {} }));
  /** What a version with the one switch reads. */
  const before = () => JSON.parse(readFileSync(file, "utf8")).wants.ann.sessions?.since;
  const now = () => Object.entries(new AlertStore(file).wants("ann")).flatMap(([which, wanted]) => (wanted ? [[which, wanted.since]] : []));
  try {
    write({ ann: had, eve: { requests: { since: 1 } } });
    assert.deepEqual([now(), new AlertStore(file).wants("ann").failures?.working, before()], [[["requests", 1], ["failures", 2]], ["s1"], 2]);
    // Each switch leaves the others alone, and the old one is on while either is.
    for (const [which, wanted, all, old] of [
      ["answers", { since: 3 }, [["requests", 1], ["failures", 2], ["answers", 3]], 2],
      ["failures", undefined, [["requests", 1], ["answers", 3]], 3],
      ["requests", undefined, [["answers", 3]], 3],
      ["answers", undefined, [], undefined],
      ["failures", { since: 4 }, [["failures", 4]], 4],
    ] as const) {
      new AlertStore(file).want("ann", which, wanted);
      assert.deepEqual([now(), before()], [all, old]);
    }
  } finally {
    rmSync(folder, { recursive: true });
  }
});

it("turns requests and failures on with a person's first phone, and never against what they chose", async () => {
  const phone = await away();
  const file = join(phone.folder, "alerts.json");
  const held = heldRun();
  const chat = await session("Sow", held.call);
  const on = () => (["requests", "failures", "answers"] as const).filter((which) => phone.alerts.wants(ann.person, which));
  /** Push turned off, and on again on a Pi that has stored `more`. */
  const anew = async (more: object) => {
    phone.alerts.unregister("s1" as never);
    await phone.restart(() => writeFileSync(file, JSON.stringify({ phones: {}, wants: {}, failures: {}, ...more }), { mode: 0o600 }));
    assert.equal(await phone.registers("osp1.r.p.one"), 200);
    return on();
  };
  try {
    assert.deepEqual(on(), []);
    await say(chat, "Go");
    await until("it to work", async () => (await markOf(chat)) === "working");
    assert.deepEqual(await anew({}), ["requests", "failures"]);
    // One under way then may still fail.
    assert.ok(new AlertStore(file).wants(ann.person).failures?.working?.includes(chat));
    for (const which of ["requests", "failures"] as const) await pi.as(ann, (ctx) => phone.alerts.want(which, false, ctx));
    phone.alerts.unregister("s1" as never);
    await phone.restart();
    assert.equal(await phone.registers("osp1.r.p.two"), 200);
    assert.deepEqual(on(), [], "off stays off");
    assert.deepEqual(await anew({ wants: { [ann.person]: { sessions: { since: 1 } } } }), ["failures"]);
    assert.deepEqual(await anew({ noNotices: [ann.person] }), [], "who turned notices off saw the others");
    // Their first phone has push on since a version that turned on nothing: a second one changes nothing.
    const first = JSON.parse(readFileSync(file, "utf8")).phones.dev_1;
    phone.phones.set([...phone.phones.value!, { ...phone.phones.value![0]!, device: "dev_0", signIn: "s0" as never }]);
    assert.deepEqual(await anew({ phones: { dev_0: first } }), []);
  } finally {
    held.release();
    await phone.close();
  }
});

it("tells of what one session asks at most once a minute, the rest after it unless it was dealt with", async () => {
  const asks = ["The first?", "The second?", "The third?"].map((question) => `await tools.pi__things__workspace__ask(${JSON.stringify({ question })});`);
  const chat = await session("Paint", callAnswer("codemode", { code: asks.join("\n") }), "Asked.");
  const phone = await away("requests");
  PACE.apart = 3000;
  try {
    await say(chat, "Go");
    await until("the first", () => phone.relay.pushed.length === 1);
    const first = performance.now();
    // What no session asked has no turn to wait for.
    await ask("From somebody else?");
    await until("the other", () => phone.relay.pushed.length === 2);
    await until("the second", () => phone.relay.pushed.length === 3);
    assert.ok(performance.now() - first > 2500, "it came too soon");
    const third = await pi.as(ann, async (ctx) => (await waitingNow(await openInbox(ctx as Ctx), ctx as Ctx)).find(({ description }) => description === "The third?"));
    await pi.as(ann, (ctx) => answer(String(third?.request), undefined, "decline", ctx));
    await wait(4000);
    assert.deepEqual((await phone.read()).map(({ body }) => body), ["The first?", "From somebody else?", "The second?"]);
  } finally {
    PACE.apart = 0;
    await phone.close();
  }
});

it("takes a request of a session Roam hides for a private one", async () => {
  const view = { request: "r1", type: "acme.plants.water", asker: "Agent", place: "Root › Shop", workspace: shop, description: "Secret words", why: "", input: {}, raisedAt: 2, canWithdraw: false };
  const from = async (more: object) => (await dueNow({ person: "p", wants: { requests: { since: 1 } }, inbox: { actionablePage: async () => ({ rows: [{ ...view, ...more }] }) } as never, sessions: [], host: pi.server.host as never }, context as Ctx))[0]?.from;
  assert.deepEqual([await from({}), await from({ asker: "Fix login's agent" }), await from({ asker: "Eve" }), await from({ asker: "Fix login's agent", conversation: { session: "s1", key: "1" } })], [undefined, undefined, shop, "s1"]);
});

it("releases a send token only at the relay it was made for", async () => {
  const phone = await away();
  const second = await standInRelay();
  try {
    phone.alerts.setRelay(second.origin);
    assert.equal(await phone.registers("osp1.r.p.two", second.origin), 200);
    await until("the first relay's release", () => phone.relay.released.length > 0);
    phone.alerts.unregister("s1" as never);
    await until("the second's", () => second.released.length > 0);
    await wait(300);
    assert.deepEqual([phone.relay.released, second.released], [["osp1.r.p.one"], ["osp1.r.p.two"]]);
  } finally {
    await phone.close();
    await second.close();
  }
});

it("tells every paired phone of a device that waits and one that paired, at once, with every switch off", async () => {
  const phone = await away();
  const { quiet } = PACE;
  try {
    // What other alerts wait first: longer than this test does.
    PACE.quiet = 60_000;
    phone.opens(socket());
    const at = Date.now() + 1;
    const waiting = { id: "pa_1", deviceName: "Ann's iPad", method: "invite", source: "100.64.0.7 · Code 123456", requestedAt: at, expiresAt: at + 120_000, keyThumbprint: "t" };
    phone.pairings.set({ waiting: [waiting], paired: [{ device: "dev_0", name: "Older", at: at - 60_000 }], approving: [] });
    await until("the first", () => phone.relay.pushed.length === 1);
    // Paired; so was the phone itself, which is no news to it.
    phone.pairings.set({ waiting: [], paired: [{ device: "dev_1", name: "Ann's iPhone", at }, { device: "dev_2", name: "Ann's iPad", at: at + 1 }], approving: [] });
    await until("the second", () => phone.relay.pushed.length === 2);
    await phone.restart();
    await wait(600);
    const [first, second, ...more] = (await phone.read()).map(({ v: _v, ts: _ts, ...words }) => words);
    assert.deepEqual(first, { event: "pairing_approval", approvalId: "pa_1", title: "Approve New Device?", body: "Ann's iPad wants to pair." });
    assert.deepEqual([second?.event, second?.deviceId, second?.title, more], ["device_enrolled", "dev_2", "New Device Paired", []]);
    assert.match(String(second?.body), /^Ann's iPad was paired \d+ \w+, \d\d:\d\d\.$/);
  } finally {
    PACE.quiet = quiet;
    await phone.close();
  }
});

it("asks for no yes any more once the device stopped waiting", async () => {
  const phone = await away();
  try {
    phone.relay.how.status = 500;
    const at = Date.now() + 1;
    phone.pairings.set({ waiting: [{ id: "pa_1", deviceName: "iPad", method: "invite", requestedAt: at, expiresAt: at + 120_000, keyThumbprint: "t" }], paired: [], approving: [] });
    await wait(300);
    phone.pairings.set({ waiting: [], paired: [], approving: [] });
    phone.relay.how.status = 200;
    await wait(1200);
    assert.equal(phone.relay.pushed.length, 0);
  } finally {
    await phone.close();
  }
});

it("ends its loops with their object, however they fail", async () => {
  for (const work of [async () => {}, async () => Promise.reject(new Error("down"))]) {
    const stop = new AbortController();
    let runs = 0;
    const ctx = withAbortSignal(stop.signal, context) as Ctx;
    const done = lasting("a test", ctx, () => {
      // A loop that never lets go would hang this test instead of failing it.
      if ((runs += 1) > 100) return new Promise(() => {});
      return work();
    });
    await wait(50);
    stop.abort();
    await Promise.race([done, wait(2000).then(() => assert.fail("still running"))]);
    const was = runs;
    await wait(100);
    assert.ok(runs === was && runs <= 2, `${runs} runs`);
  }
});

it("sends an agent's notice to its own person's phones, not to one that shows the chat, and only so many", async () => {
  const [chat, hers] = [await session("Check the pumps", "Checked."), await session("Eve's own", "Hello.")];
  const phone = await away();
  const logs: string[] = [];
  const say = ({ people = [ann.person] as string[], session = chat, on = true } = {}) =>
    pi.server.host.root((ctx) => phone.alerts.notice({ session, people, title: "Pump 2 is down", body: "Look at the valve.\nThen start it.", on: async () => on }, ctx as Ctx), context);
  const { chat: ofChat, person: ofPerson } = NOTICES;
  const { error } = console;
  console.error = (...words: unknown[]) => void logs.push(words.join(" "));
  try {
    // With every alert of theirs off, as this is a choice of its own; and another person's never.
    assert.deepEqual(await say({ people: [eve.person] }), { status: "no_phone" });
    assert.deepEqual(await say({ on: false }), { status: "off" });
    assert.equal(phone.relay.pushed.length, 0);

    // The chat is open: not sent. The app was just put away: sent once its socket is closed.
    phone.opens(socket(chat));
    assert.deepEqual(await say(), { status: "chat_open" });
    const waits = say();
    await wait(200);
    assert.equal(phone.relay.pushed.length, 0);
    phone.opens();
    assert.deepEqual(await waits, { status: "sent", devices: 1, wordless: false, shortened: false });
    const [{ ts: _ts, ...words } = {}] = await phone.read();
    assert.deepEqual(words, { v: 1, event: "notify", sessionId: chat, workspaceId: shop, title: "Pump 2 is down", subtitle: "Check the pumps", body: "Look at the valve. Then start it." });

    // One a minute, also for calls at once, and after a restart; another session has its own.
    phone.opens(socket("another chat"));
    assert.equal((await say()).status, "too_many");
    await phone.restart();
    assert.equal((await say()).status, "too_many");
    assert.deepEqual((await Promise.all([say({ session: hers }), say({ session: hers })])).map(({ status }) => status).sort(), ["sent", "too_many"]);
    // Five an hour, whatever becomes of them.
    Object.assign(NOTICES, { chat: ofChat.slice(1), person: [] });
    phone.relay.how.status = 500;
    for (let nth = 2; nth <= 5; nth += 1) assert.deepEqual(await say(), { status: "failed" });
    phone.relay.how.status = 200;
    const last = await say();
    assert.ok(last.status === "too_many" && last.retryAfterSeconds! > 3_500);
    assert.equal(phone.relay.pushed.length, 2);

    // Turned off by the person, on the phone; then no phone of theirs with Push Notifications on.
    const third = await session("A third", "Hello.");
    await pi.as(ann, (ctx) => phone.alerts.want("notices", false, ctx));
    await phone.restart();
    assert.deepEqual(await say({ session: third }), { status: "off" });
    await pi.as(ann, (ctx) => phone.alerts.want("notices", true, ctx));
    phone.alerts.unregister("s1" as never);
    assert.deepEqual(await say({ session: third }), { status: "off" });
    assert.equal(phone.relay.pushed.length, 2);
    for (const said of [...logs, readFileSync(join(phone.folder, "alerts.json"), "utf8")]) assert.doesNotMatch(said, /Pump|valve/);
  } finally {
    console.error = error;
    Object.assign(NOTICES, { chat: ofChat, person: ofPerson });
    await phone.close();
  }
});

it("keeps main's notice limits without a named project, and a person's own limits across chats with one", async () => {
  const plain = await away();
  try {
    const [chat, other] = [await session("Plain", "Checked."), await session("Other", "Checked.")];
    const say = (to: string) => pi.server.host.root((ctx) => plain.alerts.notice({ session: to, people: [ann.person], title: "Pump down", body: "Look.", on: async () => true }, ctx as Ctx), context);
    // One a minute, and five an hour, as without the setting.
    assert.equal((await say(chat)).status, "sent");
    assert.equal((await say(chat)).status, "too_many");
    const file = join(plain.folder, "alerts.json");
    await plain.restart(() => {
      const saved = JSON.parse(readFileSync(file, "utf8"));
      saved.notices = { [`chat:${other}`]: Array.from({ length: 5 }, (_, nth) => Date.now() - (nth + 2) * 2 * 60_000).reverse() };
      writeFileSync(file, JSON.stringify(saved), { mode: 0o600 });
    });
    const capped = await say(other);
    assert.ok(capped.status === "too_many" && capped.retryAfterSeconds! > 0 && capped.retryAfterSeconds! <= 3_600);
  } finally {
    await plain.close();
  }

  const raisedPhone = await away({ noticesPerHour: () => ({ [shop]: 60 }) });
  try {
    const [first, second] = [await session("Busy one", "Checked."), await session("Busy two", "Checked.")];
    const say = (to: string) => pi.server.host.root((ctx) => raisedPhone.alerts.notice({ session: to, people: [ann.person], title: "Door", body: "Someone is there.", on: async () => true }, ctx as Ctx), context);
    // Several within a minute from one chat, then the person's four a minute across both.
    assert.deepEqual([(await say(first)).status, (await say(first)).status, (await say(second)).status, (await say(second)).status], ["sent", "sent", "sent", "sent"]);
    const fifth = await say(second);
    assert.ok(fifth.status === "too_many" && fifth.retryAfterSeconds! > 0 && fifth.retryAfterSeconds! <= 60);
    // Thirty in a day, across all chats together.
    const file = join(raisedPhone.folder, "alerts.json");
    await raisedPhone.restart(() => {
      const saved = JSON.parse(readFileSync(file, "utf8"));
      saved.notices = { [`person:${ann.person}`]: Array.from({ length: 29 }, (_, nth) => Date.now() - (nth + 2) * 40 * 60_000).reverse() };
      writeFileSync(file, JSON.stringify(saved), { mode: 0o600 });
    });
    assert.equal((await say(first)).status, "sent");
    const last = await say(second);
    assert.ok(last.status === "too_many" && last.retryAfterSeconds! > 3_600);
  } finally {
    await raisedPhone.close();
  }
});

it("cuts a long notice to what a push holds, with the chat's name in it, and sends none to who may not open the chat", async () => {
  const chat = await session("灌溉系统每日检查".repeat(6), "Checked.");
  const phone = await away();
  const notice = (people: string[]) => pi.server.host.root((ctx) => phone.alerts.notice({ session: chat, people, title: "泵".repeat(80), body: "阀".repeat(200), on: async () => true }, ctx as Ctx), context);
  try {
    assert.deepEqual(await notice([ann.person]), { status: "sent", devices: 1, wordless: false, shortened: true });
    const [{ title, subtitle, body } = {}] = await phone.read();
    assert.match(String(title), /^泵{50,}$/);
    assert.match(String(subtitle), /^灌溉系统每日检查灌/);
    assert.match(String(body), /^阀{20,}…$/);
    // Eve's phone, once the chat is closed to her.
    await pi.at(ann, chat, (held, ctx) => (held as unknown as { setPrivate(args: object, ctx: unknown): Promise<unknown> }).setPrivate({ private: true }, ctx));
    phone.phones.set([{ ...phone.phones.value![0]!, person: eve.person, name: "Eve" }]);
    await phone.registers("osp1.r.p.one");
      const { chat: ofChat } = NOTICES;
    NOTICES.chat = [];
    try {
      assert.deepEqual(await notice([eve.person]), { status: "failed" });
    } finally {
      NOTICES.chat = ofChat;
    }
    assert.equal(phone.relay.pushed.length, 1);
  } finally {
    await phone.close();
  }
});

it("leaves a phone room for other alerts, however many chats send notices", async () => {
  const chats = await Promise.all(Array.from({ length: 5 }, (_, nth) => session(`Check ${nth}`, "Checked.")));
  const phone = await away("requests");
  const notice = (chat: string) => pi.server.host.root((ctx) => phone.alerts.notice({ session: chat, people: [ann.person], title: "Pump down", body: "Look.", on: async () => true }, ctx as Ctx), context);
  const { chat, person: ofPerson } = NOTICES;
  try {
    const all = await Promise.all(chats.map(notice));
    assert.deepEqual(all.map(({ status }) => status).sort(), ["sent", "sent", "sent", "sent", "too_many"]);
    const { status, retryAfterSeconds } = all.find((each) => each.status === "too_many") as { status: string; retryAfterSeconds: number };
    assert.ok(status && retryAfterSeconds > 0 && retryAfterSeconds <= 60);
    // The phone still has room this minute.
    await ask("Shall I drain it?");
    await until("the question", () => phone.relay.pushed.length === 5);

    // Thirty in a day, by the count in the file.
    NOTICES.chat = [];
    const file = join(phone.folder, "alerts.json");
    await phone.restart(() => {
      const saved = JSON.parse(readFileSync(file, "utf8"));
      saved.notices[`person:${ann.person}`] = Array.from({ length: 29 }, (_, nth) => Date.now() - (nth + 2) * 40 * 60_000).reverse();
      writeFileSync(file, JSON.stringify(saved), { mode: 0o600 });
    });
    assert.equal((await notice(chats[0]!)).status, "sent");
    NOTICES.person = ofPerson.slice(1);
    const last = await notice(chats[1]!);
    assert.ok(last.status === "too_many" && last.retryAfterSeconds! > 3_600);

    // Held back by the device's own limit, eight a minute of all: too many as well, not a failure.
    NOTICES.person = [];
    const more = [];
    for (let nth = 0; nth < 9; nth += 1) more.push(await notice(chats[2]!));
    assert.deepEqual([more[0]!.status, more.at(-1)], ["sent", { status: "too_many" }]);
  } finally {
    Object.assign(NOTICES, { chat, person: ofPerson });
    await phone.close();
  }
});

it("does not duplicate or block alerts when alerts.json cannot be written, and retries writing later", async () => {
  const broken = await session("Readonly fail", "Never said.");
  await pi.at(ann, GLOBAL, (held, ctx) => held.removeThing({ thing: providers.get(broken) ?? "" }, ctx));
  const phone = await away("requests", "failures", "answers");
  try {
    chmodSync(phone.folder, 0o500);
    await say(broken, "Hello");
    await ask("First while read-only?");
    await ask("Second while read-only?");
    await until("failure and both questions pushed", () => phone.relay.pushed.length >= 3);
    await ask("Third while read-only?");
    await until("third question pushed", () => phone.relay.pushed.length >= 4);
    const bodies = (await phone.read()).map(({ body }) => body);
    assert.equal(bodies.length, 4);
    assert.equal(new Set(bodies).size, 4, `expected 4 distinct alerts, got ${JSON.stringify(bodies)}`);
    assert.ok(bodies.includes("First while read-only?"));
    assert.ok(bodies.includes("Second while read-only?"));
    assert.ok(bodies.includes("Third while read-only?"));
    chmodSync(phone.folder, 0o700);
    await until("alerts.json written on retry", () => {
      const saved = JSON.parse(readFileSync(join(phone.folder, "alerts.json"), "utf8")) as {
        phones: Record<string, { told: string[] }>;
        failures: Record<string, number>;
      };
      return (saved.phones.dev_1?.told.length ?? 0) >= 4 && Object.keys(saved.failures).length >= 1;
    });
  } finally {
    try { chmodSync(phone.folder, 0o700); } catch {}
    await phone.close();
  }
});
