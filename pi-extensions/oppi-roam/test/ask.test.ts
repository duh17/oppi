import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { EventEmitter } from "node:events";
import { mkdirSync, readFileSync, realpathSync, rmSync, symlinkSync, truncateSync, writeFileSync } from "node:fs";
import { type AddressInfo, createServer } from "node:net";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, Question, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { raiseAsServer, ServerCommands, ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, type PagePerson, person, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { Ask, AskedFiles, kindOf, SessionQuestions } from "../ask/contract.ts";
import { askedAt, askedFile, askedFolder, AskedReads, filesTrouble } from "../ask/files.ts";
import { listRows } from "../ask/pages.ts";
import { askCard, contextMarkdown, questionCard, titleOf } from "../ask/phone.ts";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { answerCard, cardsIn, cardsNow } from "../inbox/asks.ts";
import { dueNow } from "../inbox/due.ts";
import { Known } from "../inbox/known.ts";
import { answer, openInbox, readRequest } from "../inbox/requests.ts";
import { FileReadLimiter, phoneKeyOf } from "../phone/browse.ts";
import { cardOf } from "../phone/cards.ts";
import { placesNow } from "../phone/places.ts";
import { openSession } from "../phone/session.ts";
import { appEvents, sessionSocket } from "../phone/socket.ts";
import { Extras } from "../pairing/extras.ts";
import { BASE } from "../plugin.ts";
import { beforeTicks, LOCAL, GLOBAL, NO_AGENTS, type Roam, roam, switchable } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let shop: string;
let folder: string;
async function setUp(made: Roam) {
  pi = made;
  await pi.ranBefore();
  const { person: self, ...signedOut } = await owner(pi.server, context);
  // Files are read by a sign-in, as a phone's or a page's.
  const { signIn } = await pi.server.host.root(async (ctx) => (await ctx.get(SignIns, {})).issue({ person: self as never, name: "Ann", provider: "test", subject: "ann", label: "Test", kind: "device" } as never, ctx), context);
  ann = { ...signedOut, person: self, signIn } as PagePerson;
  folder = join(realpathSync(pi.server.home), "greenhouse");
  mkdirSync(join(folder, "art"), { recursive: true });
  for (const name of ["leaf", "house"]) writeFileSync(join(folder, "art", `${name}.png`), `picture of a ${name}`);
  shop = await place("Greenhouse", GLOBAL, Project.name, { folder });
}
const tearDown = async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
};
before(async () => setUp(await roam(TEST_MODEL_PROVIDER)));
after(tearDown);

const place = async (name: string, inside: string, kind: string, input: object) => (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace;
const wait = async <T>(what: string, read: () => Promise<T | undefined> | T | undefined): Promise<T> => {
  for (const end = Date.now() + 30_000; ; await new Promise((resolve) => setTimeout(resolve, 30))) {
    const found = await read();
    if (found !== undefined) return found;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
const asAnn = <T>(work: (ctx: Ctx) => Promise<T>) => pi.as(ann, (ctx) => work(ctx as Ctx));

const tool = (name: string, args: string) => callAnswer("codemode", { code: `try { return await tools.oppi__question__${name}(${args}) } catch (error) { return "refused: " + error.message }` });
const asks = (...questions: object[]) => tool("ask", JSON.stringify({ questions }));
const reads = (request: string) => tool("read", JSON.stringify({ request }));

let models = 0;
/** A session whose agent does `script`, a step for each answer it gives. */
async function working(...script: string[]) {
  const [global] = (await asAnn(placesNow)).keys();
  const provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, script, name: `Faux ${(models += 1)}` }, context);
  const session = await place(`Autumn work ${models}`, shop, SessionWorkspace.name, { model: { provider, model: "faux-1", thinking: "off" } });
  await say(session, "Hi");
  return session;
}
const say = (session: string, words: string) =>
  asAnn(async (ctx) => void (await withTicks((await openSession(ctx, session)).feed, "send")?.submit({ parts: [words], whenBusy: "followUp", requestId: words as never }, ctx)));
/** What the agent was told, by its tools and by Roam, the oldest first. */
const heard = (session: string) =>
  asAnn(async (ctx) => {
    const { feed } = await openSession(ctx, session);
    const { items } = (await feed.entries!({ order: "ascending", limit: 100 } as never, ctx)) as unknown as { items: Entry[] };
    return items.flatMap(({ model, kind }) =>
      (model ?? []).flatMap((message) => {
        const text = Array.isArray(message.content) ? (message.content as JsonRecord[]).map(({ text }) => String(text ?? "")).join("") : String(message.content);
        return message.role === "toolResult" || kind.startsWith("pi.things.") ? [text] : [];
      }),
    );
  });
const hears = (session: string, what: RegExp) => wait(`${what} in ${session}`, async () => (await heard(session)).find((text) => what.test(text)));
const card = (session: string) => wait(`a card in ${session}`, async () => (await asAnn((ctx) => cardsNow(session, ctx)))[0]);
const cardAnswer = (session: string, id: unknown, answers: object) => asAnn((ctx) => answerCard(session, { id, value: JSON.stringify(answers) }, ctx));
const water = {
  headline: "Water the seedlings tonight?",
  context: "The soil sensor reads **18 %**.",
  options: [
    { label: "Yes, 10 minutes", why: "Enough until Friday", recommended: true },
    { label: "No, wait for tomorrow", why: "I look again at 8:00" },
  ],
};
const seeds = {
  headline: "Which seeds should I sow?",
  several: true,
  options: [{ label: "Leeks" }, { label: "Broad beans" }, { label: "Winter lettuce" }],
};
const day = { headline: "Which day?", options: [{ label: "Jan 2" }, { label: "Jan 9" }] };
const icons = {
  headline: "Which icon?",
  options: [
    { label: "Leaf", file: "art/leaf.png" },
    { label: "Glass house", file: "art/house.png" },
  ],
};
/** Only the reading of the server's object, as a session's worker does it: its id is known once it asked. */
const readAs = (session: string, request: string) =>
  pi.as({ kind: "worker", session } as never, async (ctx) => (await ctx.get(SessionQuestions, { session: session as never })).read({ request: request as never }, ctx));

it("gives the asking agent the exact pick, the remark and several answers, after Roam's own notice", async () => {
  const session = await working(asks(water), "Asked.", "Noted.");
  const receipt = await hears(session, /"next"/);
  assert.match(receipt, /"status":"open"/);
  assert.match(receipt, /resolved` is not a yes/);
  const asked = await card(session);
  assert.deepEqual(asked, {
    id: asked.id,
    method: "ask",
    allowCustom: true,
    questions: [
      {
        id: "q0",
        question: "Water the seedlings tonight?",
        context: "The soil sensor reads <strong>18 %</strong>.",
        options: [
          { value: "Yes, 10 minutes", label: "Yes, 10 minutes", description: "Recommended · Enough until Friday", why: "Enough until Friday", recommended: true },
          { value: "No, wait for tomorrow", label: "No, wait for tomorrow", description: "I look again at 8:00" },
        ],
        at: (await asAnn((ctx) => readRequest(String(asked.id), ctx)))?.raisedAt,
      },
    ],
  });
  assert.deepEqual(await readAs(session, String(asked.id)), { status: "open" });
  await cardAnswer(session, asked.id, { q0: "Yes, 10 minutes" });
  assert.match(await hears(session, /Request status update/), /"status":"resolved"/);
  assert.deepEqual(await readAs(session, String(asked.id)), { status: "answered", answers: [{ picked: ["Yes, 10 minutes"] }] });

  const more = await working(asks(seeds, day), "Asked.", "Noted.");
  const several = await card(more);
  await asAnn((ctx) => answer(String(several.id), undefined, { answers: [{ picked: ["Leeks", "Winter lettuce"], remark: "Half a tray each" }, { picked: [] }] }, ctx));
  assert.deepEqual(await readAs(more, String(several.id)), { status: "answered", answers: [{ picked: ["Leeks", "Winter lettuce"], remark: "Half a tray each" }, { picked: [] }] });
});

it("lets the agent read it by the tool, and tells it of a decline", async () => {
  const session = await working(asks(water), "Asked.");
  const { id } = await card(session);
  await asAnn((ctx) => answerCard(session, { id, cancelled: true }, ctx));
  await hears(session, /"status":"declined"/);
  assert.deepEqual(await readAs(session, String(id)), { status: "declined" });
  const other = await working(reads(String(id)), "Read.");
  assert.match(await hears(other, /refused/), /refused/);
});

it("keeps the answer from people, other sessions and what is no question of ours", async () => {
  const session = await working(asks(water), "Asked.");
  const other = await working("Hello.");
  const { id } = await card(session);
  await assert.rejects(readAs(other, String(id)));
  await assert.rejects(asAnn(async (ctx) => (await ctx.get(SessionQuestions, { session: session as never })).read({ request: id as never }, ctx)));
  // A subagent is of its session, whatever it says: only the session's own worker holds the object.
  await assert.rejects(pi.as({ kind: "worker", session: other } as never, async (ctx) => (await ctx.get(SessionQuestions, { session: session as never })).read({ request: id as never }, ctx)));
  const plain = await working(callAnswer("codemode", { code: 'return await tools.pi__things__workspace__ask({ question: "Now?" })' }), "Asked.");
  const theirs = await card(plain);
  await assert.rejects(readAs(plain, String(theirs.id)), /no question/);
  // Raised by a person through Roam's own API: never.
  await assert.rejects(pi.at(ann, shop, (held, ctx) => held.raise({ type: "oppi.mobile.ask", input: { questions: [water] }, why: "" }, ctx)));
});

it("refuses an answer the question doesn't offer, and a second one", async () => {
  const session = await working(asks(seeds, day), "Asked.", "Noted.");
  const { id } = await card(session);
  const none = { picked: [] };
  for (const answers of [[none, none], [{ picked: ["Leeks"] }], [{ picked: ["Tulips"] }, none], [{ picked: ["Leeks", "Leeks"] }, none], [none, { picked: ["Jan 2", "Jan 9"] }], [none, { picked: ["jan 2"] }]])
    await assert.rejects(asAnn((ctx) => answer(String(id), undefined, { answers }, ctx)), /./, JSON.stringify(answers));
  await cardAnswer(session, id, { q0: ["Winter lettuce", "Leeks"], q1: "The day after" });
  await assert.rejects(asAnn((ctx) => answer(String(id), undefined, { answers: [{ picked: ["Leeks"] }, none] }, ctx)), /already/);
  assert.deepEqual(await readAs(session, String(id)), { status: "answered", answers: [{ picked: ["Leeks", "Winter lettuce"] }, { picked: [], remark: "The day after" }] });
});

it("refuses a question whose words can't all be seen or told apart", async () => {
  const [first, second] = water.options;
  const refusals: [object, RegExp][] = [
    [{ ...water, options: [first, { ...second, label: "yes,  10 MINUTES" }] }, /own label/],
    [{ ...water, options: [first, { ...second, recommended: true }] }, /Recommend one/],
    [{ ...water, headline: "Water\u200B them?" }, /visible/],
    [{ ...water, headline: "Water\nthem?" }, /one line/],
    [{ ...water, context: "Reads \u202E18 %" }, /can't be seen/],
    [{ ...water, options: [first, { ...second, why: "No\u2062" }] }, /visible/],
    [{ ...water, headline: "Water **all** of them?" }, /plain text/],
    [{ ...water, context: "| 1 | 2 |\n|---|---|\n| 1 | 2 \\\\| gone |" }, /more cells than the table's head.*gone/],
    [{ ...water, context: "- Beds:\n\n  | Bed | Dry |\n  |---|---|\n  | North | yes | and the backups go |" }, /more cells than the table's head.*backups go/],
  ];
  const session = await working(...refusals.map(([question]) => asks(question)), asks({ ...water, context: "```\na\n\n\n\n\nb\n```" }), "Done.");
  await hears(session, /"next"/);
  const told = (await heard(session)).filter((text) => text.includes("refused:"));
  assert.equal(told.length, refusals.length, told.join("\n"));
  for (const [at, [, words]] of refusals.entries()) assert.match(told[at]!, words);
  // Limits hold for whoever raises, not by the tool alone.
  assert.throws(() => Ask.ruleFor({ questions: [{ headline: "x".repeat(121), options: [] }] } as never), /121 characters, at most 120/);
});

it("lets at most five questions of a session wait", async () => {
  const code = `const all = await Promise.allSettled(Array.from({ length: 7 }, () => tools.oppi__question__ask(${JSON.stringify({ questions: [water] })}))); return all.map(({ status, reason }) => status + " " + (reason?.message ?? ""))`;
  const session = await working(callAnswer("codemode", { code }), "Asked.");
  const told = await hears(session, /fulfilled/);
  assert.equal(told.match(/fulfilled/g)?.length, 5, told);
  assert.match(told, /5 questions of this session still wait/);
  assert.equal((await asAnn((ctx) => cardsNow(session, ctx))).length, 5);
});

it("counts a session's open questions past the first page of its requests, and none that are settled", async () => {
  const ours = `tools.oppi__question__ask(${JSON.stringify({ questions: [water] })})`;
  // Newest first, Roam tells a hundred at a time: three of ours stand behind the others, one before them.
  const code = `
    const rows = [];
    let [pages, after] = [0];
    await ${ours};
    do {
      const page = await tools.pi__things__workspace__requests({ limit: 100, ...(after ? { after } : {}) });
      rows.push(...page.rows); pages += 1; after = page.next;
    } while (after);
    await tools.pi__things__workspace__withdraw({ request: rows.findLast(({ type }) => type === "oppi.mobile.ask").request });
    const closed = (await tools.pi__things__workspace__requests({ closed: true, limit: 100 })).rows.length;
    const more = await Promise.allSettled([${ours}, ${ours}, ${ours}, ${ours}]);
    return "counted " + JSON.stringify([pages, rows.length, closed, more.map(({ status }) => status)]);`;
  const session = await working(callAnswer("codemode", { code: `for (let at = 0; at < 3; at += 1) await ${ours}; return "asked three"` }), "Asked.", callAnswer("codemode", { code }), "Done.");
  await hears(session, /asked three/);
  const others = await pi.server.host.root(async (root) => {
    const things = await root.get(Things, {});
    const raised: string[] = [];
    for (let at = 0; at < 126; at += 1)
      raised.push((await raiseAsServer(things, Question, { workspace: session as never, input: { question: `Bed ${at}?` }, why: "", by: { kind: "agent", session: session as never }, to: [ann.person] }, root)).request);
    return raised;
  }, context);
  await asAnn(async (ctx) => {
    for (const [at, id] of others.entries()) if (at % 6 === 0) await answer(id, undefined, "decline", ctx);
  });
  await say(session, "Go on");
  // Four of ours and 105 others are open on two pages, 21 others and one of ours settled: two more of ours fit.
  const told = await hears(session, /counted|rror/);
  assert.ok(told.includes('counted [2,109,22,["fulfilled","fulfilled","rejected","rejected"]]'), told);
});

it("shows only files of the session's folder that hold no credentials", async () => {
  writeFileSync(join(folder, "..", "outside.png"), "out");
  symlinkSync(join(folder, "..", "outside.png"), join(folder, "art", "link.png"));
  writeFileSync(join(folder, ".env"), "TOKEN=1");
  writeFileSync(join(folder, "art", "key.txt"), "-----BEGIN OPENSSH PRIVATE KEY-----\nabc");
  writeFileSync(join(folder, "art", "big.png"), Buffer.alloc(21 * 1024 * 1024));
  const wrong: [string, RegExp][] = [["../outside.png", /not in your folder/], ["art/link.png", /not in your folder/], [".env", /credentials/], ["art/key.txt", /credentials/], ["art/big.png", /at most/], ["art/none.png", /none\.png/], ["art", /art/]];
  const session = await working(...wrong.map(([file]) => asks({ headline: "Which?", options: [{ label: "A", file }] })), "Done.");
  const told = await wait("all refusals", async () => {
    const refused = (await heard(session)).filter((text) => text.includes("refused:"));
    return refused.length === wrong.length ? refused : undefined;
  });
  for (const [at, [, words]] of wrong.entries()) assert.match(told[at]!, words);
  rmSync(join(folder, "art", "big.png"));
});

type Reply = { kind: string; status?: number; value?: JsonRecord; size: number; read(at: number, length: number): Promise<Uint8Array> };
const fileOf = (path: string, { who = ann, method = "GET", reads = new AskedReads(new FileReadLimiter()) } = {}) =>
  pi.as(who, async (ctx) => {
    const { home, dataDir, stateDir, listening } = (await pi.server.host.registry(ServerRuntime, context)).value;
    const query = new URLSearchParams({ origin: "workspace", workspaceId: shop, path });
    const reply = (await askedFile({ query, method } as never, { local: { home, dataDir, stateDir }, port: listening()!.port }, reads, ctx as Ctx)) as unknown as Reply;
    if (reply.kind !== "bytes") return `${reply.status} ${String(reply.value?.error)}`;
    return method === "HEAD" ? `${reply.size} bytes` : Buffer.from(await reply.read(0, reply.size)).toString();
  });

it("gives a file only while it is the one asked about, and takes no pick from files that changed", async () => {
  const session = await working(asks(icons), "Asked.", "Noted.");
  const { id, questions } = await card(session);
  const [{ options }] = questions as [{ options: JsonRecord[] }];
  const paths = options.map(({ detail }) => decodeURIComponent(/\]\((.*)\)/.exec(String(detail))![1]!));
  assert.deepEqual([paths[0], await fileOf(paths[0]!)], [`.oppi-asked/${String(id)}/0/0/leaf.png`, "picture of a leaf"]);
  assert.match(await fileOf(paths[0]!.replace("leaf.png", "style.css")), /^404/);
  const tom = await person(pi.server, { name: "Tom", in: [], role: "participant" }, context);
  assert.match(await fileOf(paths[0]!, { who: tom }), /^404/);
  const at = (question: number, option: number) => asAnn(async (ctx) => (await ctx.get(AskedFiles, { request: id as never })).address({ question, option }, ctx));
  assert.ok("url" in (await at(0, 1)));
  const pick = { answers: [{ picked: ["Leaf"] }] };
  // As long as before: only its bytes tell.
  writeFileSync(join(folder, "art", "leaf.png"), "picture of a loaf");
  assert.match(await fileOf(paths[0]!), /changed after the agent asked/);
  // Its size alone was asked for: nothing was read.
  assert.equal(await fileOf(paths[0]!, { method: "HEAD" }), "17 bytes");
  await assert.rejects(asAnn((ctx) => answer(String(id), undefined, pick, ctx)), /“leaf.png” was changed after the agent asked/);
  rmSync(join(folder, "art", "leaf.png"));
  assert.match(await fileOf(paths[0]!), /no longer there/);
  assert.match(JSON.stringify(await at(0, 0)), /no longer there/);
  await assert.rejects(asAnn((ctx) => answer(String(id), undefined, pick, ctx)), /no longer there/);
  // Another option's file is as it was.
  const other = { answers: [{ picked: ["Glass house"] }] };
  await asAnn((ctx) => answer(String(id), undefined, other, ctx));
  assert.deepEqual(await readAs(session, String(id)), { status: "answered", answers: other.answers });
  writeFileSync(join(folder, "art", "leaf.png"), "picture of a leaf");
});

it("reads a picked file in the phone's turn", async () => {
  const session = await working(asks(icons), "Asked.");
  const { id } = await card(session);
  await asAnn(async (ctx) => {
    const { home, dataDir, stateDir, listening } = (await pi.server.host.registry(ServerRuntime, context)).value;
    const { view, ask } = await askedAt(String(id), ctx);
    const limiter = new FileReadLimiter(1);
    const trouble = (picked: string[]) => filesTrouble(view, ask, { answers: [{ picked }] }, { local: { home, dataDir, stateDir }, port: listening()!.port }, limiter, ctx);
    const release = await limiter.acquire(phoneKeyOf(ctx));
    assert.equal(await trouble([]), undefined);
    let done = false;
    const waiting = trouble(["Leaf"]).finally(() => (done = true));
    await new Promise((resolve) => setTimeout(resolve, 500));
    assert.equal(done, false);
    release();
    assert.equal(await waiting, undefined);
    // It gave its turn back.
    (await limiter.acquire(phoneKeyOf(ctx), AbortSignal.timeout(1000)))();
  });
});

it("stops the chat while a picked file is still being read, and then takes the pick", async (t) => {
  const session = await working(asks(icons), "Asked.", "Noted.");
  const { id } = await card(session);
  const frames: JsonRecord[] = [];
  const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord) });
  const say = (requestId: string, frame: JsonRecord) => socket.emit("message", JSON.stringify({ ...frame, requestId }));
  const result = (requestId: string) => frames.find((frame) => frame.type === "command_result" && frame.requestId === requestId);
  let go = () => {};
  const slow = new Promise<void>((resolve) => (go = resolve));
  const real = globalThis.fetch;
  let reading = false;
  t.mock.method(globalThis, "fetch", async (...args: Parameters<typeof fetch>) => {
    reading = true;
    await slow;
    return real(...args);
  });
  await asAnn(async (ctx) => {
    await sessionSocket(socket as never, { params: { session } } as never, ctx, "epoch", ((work: (root: Ctx) => Promise<unknown>) => pi.server.host.root((root) => work(root as Ctx), context)) as never, LOCAL);
    say("pick", { type: "extension_ui_response", id, value: JSON.stringify({ q0: "Leaf" }) });
    await wait("the file read", () => reading || undefined);
    say("stop", { type: "stop" });
    assert.equal((await wait("the stop", () => result("stop"))).success, true);
    assert.equal(result("pick"), undefined);
    go();
    assert.equal((await wait("the pick", () => result("pick"))).success, true);
    socket.readyState = 3;
    socket.emit("close");
  });
  assert.deepEqual(await readAs(session, String(id)), { status: "answered", answers: [{ picked: ["Leaf"] }] });
});

/** Runs `use` with a paired phone's reads of the plugin's routes. */
async function paired(use: (read: (path: string) => Promise<any>, token: string) => Promise<void>) {
  const free = createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => free.once("listening", resolve));
  const { port } = free.address() as AddressInfo;
  await new Promise((resolve) => free.close(resolve));
  const file = join(pi.server.dataDir, "oppi.mobile.json");
  writeFileSync(file, JSON.stringify({ url: "https://pi.example", port }), { mode: 0o600 });
  try {
    const invite = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
    const { url } = await wait("an invite", async () => (await invite?.run(context).catch(() => undefined)) as { url: string } | undefined);
    const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
    const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
    const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
    const call = async (path: string, init: RequestInit) => {
      const answer = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}`, init);
      assert.equal(answer.status, 200, path);
      return (await answer.json()) as any;
    };
    const { accessToken } = await call("/pair", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ pairingToken, deviceName: "Phone", devicePublicKey: { kty, crv, x, y } }) });
    await use((path) => call(path, { headers: { authorization: `Bearer ${accessToken}` } }), accessToken);
  } finally {
    rmSync(file);
  }
}

it("names a project's open questions to the app once its events stream has brought them", async () => {
  const plain = await working(callAnswer("codemode", { code: 'return await tools.pi__things__workspace__ask({ question: "Now?" })' }), "Asked.");
  const ours = await working(asks(water), "Asked.");
  const cards = [await card(plain), await card(ours)];
  await paired(async (read, token) => {
    const told = async (id: unknown) => {
      const { workspaceId, attention } = await read(`/workspaces/${shop}/attention`);
      assert.equal(workspaceId, shop);
      return attention.asks.find((ask: JsonRecord) => ask.id === id);
    };
    // Named now, the app would take them in without a word, and stay silent when the stream brings them.
    for (const { id } of cards) assert.equal(await told(id), undefined);
    const brought = new Set<unknown>();
    const events = new WebSocket(`ws://127.0.0.1:${pi.server.port}${BASE}/app/events/stream`, { headers: { authorization: `Bearer ${token}` } } as never);
    events.addEventListener("message", ({ data }) => void brought.add((JSON.parse(String(data)) as JsonRecord).id));
    await wait("both by the stream", () => cards.every(({ id }) => brought.has(id)) || undefined);
    for (const [at, sessionId] of [plain, ours].entries()) assert.deepEqual(await told(cards[at]?.id), { ...cards[at], sessionId, workspaceId: shop });
    await asAnn((ctx) => answerCard(ours, { id: cards[1]?.id, cancelled: true }, ctx));
    assert.equal(await told(cards[1]?.id), undefined);
    events.close();
  });
  // Only of the sessions right in it.
  assert.deepEqual(await asAnn((ctx) => cardsIn(GLOBAL, ctx)), []);
});

it("brings the app no question while it takes in an answer that lacks it, and knows older ones after an update", async () => {
  const known = new Known(1000);
  // Of the plugin's last run, until a stream has told all there is.
  assert.deepEqual([known.has("old", 999), known.has("new", 1001)], [true, false]);
  known.add(["new"]);
  assert.deepEqual([known.has("old", 999), known.has("new", 1001)], [true, true]);
  known.learn(["new"]);
  assert.deepEqual([known.has("old", 999), known.has("new", 1001)], [false, true]);
  const order: string[] = [];
  const say = (word: string) => async () => void order.push(word);
  const answered = known.answer(say("answer"));
  const brought = known.next(say("stream"));
  await answered;
  await new Promise((resolve) => setTimeout(resolve, 500));
  assert.deepEqual(order, ["answer"]);
  await brought;
  assert.deepEqual(order, ["answer", "stream"]);
  // One that fails holds up nobody.
  await assert.rejects(known.next(async () => Promise.reject(new Error("no"))));
  await known.next(say("next"));
});

it("counts a question as known once the phone answers on the stream that brought it", async () => {
  const session = await working(asks(water), "Asked.");
  const { id } = await card(session);
  const signIn = await pi.server.host.root(async (ctx) => (await ctx.get(SignIns, {})).issue({ person: ann.person as never, name: "Ann", provider: "test", subject: "ann-2", label: "Test", kind: "device" } as never, ctx), context);
  await pi.as({ ...ann, signIn: signIn.signIn } as PagePerson, async (own) => {
    const ctx = own as Ctx;
    const named = async () => (await cardsIn(shop, ctx)).some((each) => each.id === id);
    const stream = async (ping: (pong: () => void) => void) => {
      const frames: JsonRecord[] = [];
      const socket: EventEmitter & { readyState: number } = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord), ping: () => ping(() => socket.emit("pong")) });
      const opened = appEvents(socket as never, undefined as never, ctx, NO_AGENTS);
      await wait("the question by the stream", () => frames.find((frame) => frame.id === id));
      return { opened, end: () => { socket.readyState = 3; socket.emit("close"); } };
    };
    // Asleep: its stream takes what is sent, and nobody hears it.
    const asleep = await stream(() => {
      throw new Error("gone");
    });
    await asleep.opened;
    assert.equal(await named(), false);
    asleep.end();
    let answers = () => {};
    const awake = await stream((pong) => (answers = pong));
    let told: boolean | undefined;
    const answer = named().then((is) => (told = is));
    await new Promise((resolve) => setTimeout(resolve, 300));
    assert.equal(told, undefined);
    answers();
    await answer;
    assert.equal(told, true);
    await awake.opened;
    awake.end();
  });
});

it("lists the file of an option where the app looks for it, and nothing beside it", async () => {
  const session = await working(asks({ headline: "Which?", options: [{ label: "Plan", file: "art/leaf.png" }] }), "Asked.");
  const { id } = await card(session);
  const list = (path: string) =>
    asAnn(async (ctx) => {
      const { home, dataDir, stateDir, listening } = (await pi.server.host.registry(ServerRuntime, context)).value;
      return (await askedFolder({ params: { "*": path } } as never, { local: { home, dataDir, stateDir }, port: listening()!.port }, ctx)) as unknown as { status: number; value: { entries?: JsonRecord[] } } | undefined;
    });
  assert.deepEqual((await list(`.oppi-asked/${String(id)}/0/0/`))?.value.entries?.map(({ name, type, size }) => [name, type, size]), [["leaf.png", "file", 17]]);
  assert.equal((await list(`.oppi-asked/${String(id)}/0/1/`))?.status, 404);
  assert.equal(await list("art/"), undefined);
});

it("reads a file for a phone in its turn, once for the pieces of a clip, and anew once it changed", async () => {
  const session = await working(asks(icons), "Asked.");
  const { questions } = await card(session);
  const path = decodeURIComponent(/\]\((.*)\)/.exec(String((questions as [{ options: JsonRecord[] }])[0].options[0]!.detail))![1]!);
  const reads = new AskedReads(new FileReadLimiter(1));
  const phone = await asAnn(async (ctx) => phoneKeyOf(ctx));
  const release = await reads.limiter.acquire(phone);
  let done = false;
  const waiting = fileOf(path, { reads }).then((text) => {
    done = true;
    return text;
  });
  await new Promise((resolve) => setTimeout(resolve, 500));
  assert.equal(done, false);
  release();
  assert.equal(await waiting, "picture of a leaf");
  const kept = reads.last(phone)?.bytes;
  assert.equal(await fileOf(path, { reads }), "picture of a leaf");
  assert.ok(kept && reads.last(phone)?.bytes === kept, "read a second time");
  writeFileSync(join(folder, "art", "leaf.png"), "picture of a loaf");
  assert.match(await fileOf(path, { reads }), /changed/);
  writeFileSync(join(folder, "art", "leaf.png"), "picture of a leaf");
});

it("says on the card that comes again why a pick wasn't taken", async () => {
  const session = await working(asks(icons), "Asked.", "Noted.");
  const { id } = await card(session);
  writeFileSync(join(folder, "art", "leaf.png"), "picture of a loaf");
  await assert.rejects(cardAnswer(session, id, { q0: "Leaf" }), /changed/);
  const [{ context: words }] = (await card(session)).questions as [JsonRecord];
  assert.match(String(words), /^<strong>“leaf.png” was changed after the agent asked. Your answer wasn't sent/);
  writeFileSync(join(folder, "art", "leaf.png"), "picture of a leaf");
  await cardAnswer(session, id, { q0: "Glass house" });
  assert.deepEqual(await readAs(session, String(id)), { status: "answered", answers: [{ picked: ["Glass house"] }] });
});

it("takes a remark beside the picks, and draws the answered card with its picture", async () => {
  const session = await working(asks({ ...icons, options: [icons.options[0], { ...icons.options[1], recommended: true }] }, seeds, day), "Asked.", "Noted.");
  const { id, questions } = await card(session);
  const [{ options }] = questions as [{ options: JsonRecord[] }];
  const house = { kind: "picture", name: "house.png", size: 18, path: `.oppi-asked/${String(id)}/0/1/house.png` };
  // What an app from before these fields reads stays beside them.
  assert.deepEqual(options[1], { value: "Glass house", label: "Glass house", description: "Recommended", detail: `![Glass house](${house.path})`, why: "", recommended: true, file: house });
  assert.equal(await fileOf(house.path), "picture of a house");
  await assert.rejects(cardAnswer(session, id, { q0: { picked: ["Shed"], remark: "Darker" } }), /offers/);
  await cardAnswer(session, id, { q0: { picked: ["Glass house"], remark: " Darker " }, q1: { picked: ["Winter lettuce", "Leeks"], remark: "A row of each" } });
  assert.deepEqual(await readAs(session, String(id)), { status: "answered", answers: [{ picked: ["Glass house"], remark: "Darker" }, { picked: ["Leeks", "Winter lettuce"], remark: "A row of each" }, { picked: [] }] });
  const view = await asAnn((ctx) => readRequest(String(id), ctx));
  const settled = cardOf({ id: 1, kind: "pi.things.request-status", data: { request: id, status: "resolved" }, model: [{ role: "user", content: "", timestamp: 5 }] } as never, () => view);
  assert.deepEqual(settled?.answers, [
    { question: "Which icon?", picked: ["Glass house"], remark: "Darker", file: house },
    { question: "Which seeds should I sow?", picked: ["Leeks", "Winter lettuce"], remark: "A row of each" },
    { question: "Which day?", picked: [] },
  ]);
  assert.match(String(settled?.body), /^“Which icon\?” Glass house \(“Darker”\)/);
});

it("leaves it to an app that waits for the result to say why a pick wasn't taken", async () => {
  const session = await working(asks(icons), "Asked.");
  const { id } = await card(session);
  writeFileSync(join(folder, "art", "leaf.png"), "picture of a loaf");
  await assert.rejects(asAnn((ctx) => answerCard(session, { id, value: JSON.stringify({ q0: "Leaf" }), requestId: "r" }, ctx)), /changed/);
  assert.equal(((await card(session)).questions as [JsonRecord])[0].context, undefined);
  writeFileSync(join(folder, "art", "leaf.png"), "picture of a leaf");
});

it("refuses files that are too much together", async () => {
  const files = ["one", "two", "three"].map((name) => join("art", `${name}.png`));
  for (const file of files) {
    writeFileSync(join(folder, file), "");
    truncateSync(join(folder, file), 18 * 1024 * 1024);
  }
  const session = await working(asks({ headline: "Which?", options: files.map((file) => ({ label: file, file })) }), "Done.");
  assert.match(await hears(session, /refused/), /54 MB together, at most 50/);
  for (const file of files) rmSync(join(folder, file));
});

it("takes own words also when a file is gone", async () => {
  const session = await working(asks(icons), "Asked.", "Noted.");
  const { id } = await card(session);
  rmSync(join(folder, "art", "house.png"));
  await cardAnswer(session, id, { q0: "Neither" });
  writeFileSync(join(folder, "art", "house.png"), "picture of a house");
  assert.deepEqual(await readAs(session, String(id)), { status: "answered", answers: [{ picked: [], remark: "Neither" }] });
});

type Row = { kind: string; id: string; title?: string; label?: string; text?: string; markdown?: string; push?: string; subtitle?: string; at?: number; options?: { value: string; title: string; footer?: string }[] };
type Page = { sections?: { id: string; header?: string; footer?: string; rows: Row[] }[] };
const rowsOf = (page: Page, id: unknown) => page.sections?.find((section) => section.id === id)?.rows ?? [];
/** What each row says, after its kind. */
const saidBy = (rows: Row[]) => rows.map(({ kind, title, label, text, markdown }) => [kind, title ?? label ?? text ?? markdown]);

it("answers on the phone's Inbox: a short one by a tap, another on its page, and tells History", async () => {
  const phone = await pi.phone(ann);
  const list = phone.watch("oppi.inbox", "list");
  const short = await working(asks(water), "Asked.", "Noted.");
  const first = await card(short);
  const rows = rowsOf(await list.until((page) => rowsOf(page, first.id).length > 0), first.id);
  assert.deepEqual(saidBy(rows), [
    ["item", "Water the seedlings tonight?"], ["markdown", "The soil sensor reads <strong>18 %</strong>."], ["button", "Yes, 10 minutes"], ["text", "Recommended · Enough until Friday"],
    ["button", "No, wait for tomorrow"], ["text", "I look again at 8:00"], ["item", "Answer in your own words…"],
  ]);
  // How long ago, not a count that runs.
  assert.deepEqual([rows[0]?.at, "since" in rows[0]!], [(await asAnn((ctx) => readRequest(String(first.id), ctx)))?.raisedAt, false]);
  assert.equal((await list.act("answer", rows[4]?.id)).ok, true);
  assert.deepEqual(await readAs(short, String(first.id)), { status: "answered", answers: [{ picked: ["No, wait for tomorrow"] }] });

  const long = await working(asks(seeds, day), "Asked.", "Noted.");
  const second = await card(long);
  const [, open] = rowsOf(await list.until((page) => rowsOf(page, second.id).length > 0), second.id);
  assert.equal(open?.title, "Answer 2 questions…");
  const page = phone.watch("oppi.inbox", open?.push ?? "");
  // Off in the app until one of these holds an answer; an app from before that is told.
  assert.deepEqual((await page.until(({ submit }) => submit)).submit.requiresAny, ["q0o0", "q0o1", "q0o2", "q0words", "q1pick", "q1words"]);
  assert.match(String((await page.act("submit", undefined, {})).message), /Pick an answer/);
  assert.match(String((await page.act("submit", undefined, { q0words: " ", q1pick: "" })).message), /Pick an answer/);
  assert.equal((await page.act("submit", undefined, { q0o0: true, q0o2: true, q0words: " Half each ", q1words: "" })).ok, true);
  assert.deepEqual(await readAs(long, String(second.id)), { status: "answered", answers: [{ picked: ["Leeks", "Winter lettuce"], remark: "Half each" }, { picked: [] }] });
  const told = (value: Page) => rowsOf(value, "history").find(({ subtitle }) => subtitle?.includes("Half each"));
  const past = told(await list.until(told));
  assert.match(String(past?.subtitle), /^“Which seeds should I sow\?” Leeks, Winter lettuce \(“Half each”\)\n“Which day\?” Skipped\n/);
  assert.equal(past?.at, (await asAnn((ctx) => readRequest(String(second.id), ctx)))?.outcome?.at);
});

it("shows a pick of one on its Inbox page as one choice that starts empty, with every answer in full", async () => {
  const phone = await pi.phone(ann);
  const session = await working(asks({ ...icons, context: "At 29 px." }, day), "Asked.", "Noted.");
  const { id } = await card(session);
  const open = rowsOf(await phone.watch("oppi.inbox", "list").until((page) => rowsOf(page, id).length > 0), id)[1];
  const page = phone.watch("oppi.inbox", open?.push ?? "");
  const drawn: Page = await page.until(({ submit }) => submit);
  assert.deepEqual(drawn.sections?.map(({ header }) => header), [`1 of 2 · Autumn work ${models} · Greenhouse`, "Your answer", "2 of 2", "Your answer", undefined]);
  assert.deepEqual(saidBy(rowsOf(drawn, "q0")), [["markdown", "<strong>Which icon?</strong>\n\nAt 29 px."]]);
  assert.deepEqual(saidBy(rowsOf(drawn, "q0answer")), [["text", "Leaf"], ["item", "leaf.png"], ["text", "Glass house"], ["item", "house.png"], ["choice", "Your pick"], ["field", undefined]]);
  const choice = rowsOf(drawn, "q0answer").find(({ kind }) => kind === "choice") as Row & { value: string };
  assert.deepEqual([choice.value, choice.options?.[0]], ["", { value: "", title: "Skip" }]);
  assert.equal((await page.act("submit", undefined, { q0pick: "1", q0words: "Darker", q1pick: "" })).ok, true);
  assert.deepEqual(await readAs(session, String(id)), { status: "answered", answers: [{ picked: ["Glass house"], remark: "Darker" }, { picked: [] }] });
});

it("answers a long question by a tap on its Inbox page, and in own words on a form of its own", async () => {
  const phone = await pi.phone(ann);
  const list = phone.watch("oppi.inbox", "list");
  const long = { ...water, headline: "Should I water the seedlings in the north bed tonight?" };
  const opened = async (session: string) => {
    const { id } = await card(session);
    const rows = rowsOf(await list.until((page) => rowsOf(page, id).length > 0), id);
    // The app cuts so long a title: no answer stands under it.
    assert.deepEqual(saidBy(rows), [["item", long.headline], ["item", "Choose one of 2…"]]);
    const page = phone.watch("oppi.inbox", rows[1]?.push ?? "");
    const drawn = await page.until(({ sections }) => sections?.length);
    assert.equal(drawn.submit, undefined);
    assert.deepEqual(saidBy(rowsOf(drawn, "decline")), [["button", "Decline"]]);
    return { id: String(id), page, answers: rowsOf(drawn, "answers") };
  };
  const first = await working(asks(long), "Asked.", "Noted.");
  const tap = await opened(first);
  assert.deepEqual(saidBy(tap.answers), [["button", "Yes, 10 minutes"], ["text", "Recommended · Enough until Friday"], ["button", "No, wait for tomorrow"], ["text", "I look again at 8:00"], ["item", "Answer in your own words…"]]);
  assert.equal((await tap.page.act("answer", tap.answers[0]?.id)).ok, true);
  assert.deepEqual(await readAs(first, tap.id), { status: "answered", answers: [{ picked: ["Yes, 10 minutes"] }] });
  const second = await working(asks(long), "Asked.", "Noted.");
  const own = await opened(second);
  const form = phone.watch("oppi.inbox", own.answers.at(-1)?.push ?? "");
  await form.until(({ submit }) => submit);
  assert.equal((await form.act("submit", undefined, { q0pick: "", q0words: "Only the leeks" })).ok, true);
  assert.deepEqual(await readAs(second, own.id), { status: "answered", answers: [{ picked: [], remark: "Only the leeks" }] });
});

it("shows an app that draws cards every option with its picture, and Send and Decline in reach", async () => {
  const phone = await pi.phone(ann);
  const session = await working(asks({ ...icons, context: "At 29 px." }), "Asked.", "Noted.");
  const { id } = await card(session);
  const open = rowsOf(await phone.watch("oppi.inbox", "list", ["cards"]).until((page) => rowsOf(page, id).length > 0), id)[1];
  const page = phone.watch("oppi.inbox", open?.push ?? "", ["cards"]);
  const drawn = await page.until(({ submit }) => submit);
  assert.deepEqual(drawn.sections.map(({ id }: JsonRecord) => id), ["q0", "q0context", "q0answer", "q0own", "decline"]);
  assert.deepEqual([drawn.foot, drawn.submit.title, drawn.submit.requiresAny], [[drawn.sections.at(-1).rows[0].id], "Send answer", ["q0pick", "q0words"]]);
  const [pick] = rowsOf(drawn, "q0answer") as unknown as (JsonRecord & { options: JsonRecord[] })[];
  assert.deepEqual([pick?.open, pick?.options.map(({ value, title }) => [value, title])], [true, [["", "None"], ["0", "Leaf"], ["1", "Glass house"]]]);
  const file = pick?.options[1]?.file as JsonRecord;
  assert.deepEqual([file.session, file.name, file.kind, String(file.file).startsWith(".oppi-asked/")], [session, "leaf.png", "picture", true]);
  assert.equal((await page.act("submit", undefined, { q0pick: "1", q0words: "Darker" })).ok, true);
  assert.deepEqual(await readAs(session, String(id)), { status: "answered", answers: [{ picked: ["Glass house"], remark: "Darker" }] });
});

it("keeps the formatting of Roam's own question where no line of it can lead", async () => {
  const phone = await pi.phone(ann);
  const long = `Should I delete the **old** table and every backup of it that is older than ${"a very long ".repeat(8)}while?\n\n- *orders*\n- *beds*`;
  const session = await working(callAnswer("codemode", { code: `return await tools.pi__things__workspace__ask(${JSON.stringify({ question: long, choices: ["Keep", "Delete"] })})` }), "Asked.", "Fine.");
  const { id } = await card(session);
  const rows = rowsOf(await phone.watch("oppi.inbox", "list", ["cards"]).until((page) => rowsOf(page, id).length > 0), id);
  assert.deepEqual([rows[0]?.title?.startsWith("Should I delete the old table"), rows[0]?.title?.length, rows[1]?.title], [true, 120, "Read all of it…"]);
  const drawn = (await phone.watch("oppi.inbox", rows[1]?.push ?? "", ["cards"]).until(({ sections }) => sections?.length)).sections[0].rows as Row[];
  assert.deepEqual(drawn.map(({ kind }) => kind), ["item", "markdown", "button", "button"]);
  assert.match(String(drawn[1]?.markdown), /<strong>old<\/strong>[^]*- <em>orders<\/em>/);
});

it("keeps Decline on the card of the answers it goes against", async () => {
  const phone = await pi.phone(ann);
  const session = await working(asks({ ...water, context: "x ".repeat(150) }), "Asked.", "Noted.");
  const { id } = await card(session);
  const open = rowsOf(await phone.watch("oppi.inbox", "list", ["cards"]).until((page) => rowsOf(page, id).length > 0), id)[1];
  const { sections } = await phone.watch("oppi.inbox", open?.push ?? "", ["cards"]).until(({ sections }) => sections?.length);
  assert.deepEqual(sections.map(({ card, rows }: { card: boolean; rows: Row[] }) => [card, rows.filter(({ kind }) => kind === "button").map(({ title }) => title)]), [[true, ["Yes, 10 minutes", "No, wait for tomorrow", "Decline"]]]);
});

it("shows an app that draws cards several picks with a box each, and takes them as it takes switches", async () => {
  const phone = await pi.phone(ann);
  const session = await working(asks(seeds, day), "Asked.", "Noted.");
  const { id } = await card(session);
  const open = rowsOf(await phone.watch("oppi.inbox", "list", ["cards"]).until((page) => rowsOf(page, id).length > 0), id)[1];
  const page = phone.watch("oppi.inbox", open?.push ?? "", ["cards"]);
  const drawn = await page.until(({ submit }) => submit);
  const [picks] = rowsOf(drawn, "q0answer") as unknown as (JsonRecord & { options: JsonRecord[] })[];
  assert.deepEqual([picks?.several, picks?.value, picks?.options.map(({ value }) => value)], [true, [], ["q0o0", "q0o1", "q0o2"]]);
  assert.equal(rowsOf(drawn, "q0")[0]?.subtitle, "1 of 2 · Pick any number");
  assert.equal((await page.act("submit", undefined, { q0o0: true, q0o1: false, q0o2: true, q0words: "Half each", q1words: "" })).ok, true);
  assert.deepEqual(await readAs(session, String(id)), { status: "answered", answers: [{ picked: ["Leeks", "Winter lettuce"], remark: "Half each" }, { picked: [] }] });
});

it("answers a long question from its card, which never cuts its headline", async () => {
  const phone = await pi.phone(ann);
  const list = phone.watch("oppi.inbox", "list", ["cards"]);
  const headline = "Should I water the seedlings in the north bed tonight?";
  const session = await working(asks({ ...water, headline }), "Asked.", "Noted.");
  const { id } = await card(session);
  const rows = rowsOf(await list.until((page) => rowsOf(page, id).length > 0), id);
  assert.deepEqual(saidBy(rows).map(([kind]) => kind), ["item", "markdown", "button", "text", "button", "text", "item"]);
  assert.equal((await list.act("answer", rows[2]?.id)).ok, true);
  assert.deepEqual(await readAs(session, String(id)), { status: "answered", answers: [{ picked: ["Yes, 10 minutes"] }] });
});

it("says in the list what opens a question's page", () => {
  const withFiles = { ...icons, options: icons.options.map((option) => ({ ...option, file: { path: option.file, size: 1, sha256: "0".repeat(64) } })) };
  const titles = [withFiles, seeds, { headline: "Why?", options: [] }].map((question) => listRows({ questions: [question] }, String, "p").map(({ title }) => title));
  assert.deepEqual(titles, [["Choose one of 2…"], ["Choose from 3…"], ["Write an answer…"]]);
});

it("sends a written answer only once there is one", async () => {
  const session = await working(asks({ headline: "What is the door code?" }), "Asked.");
  const { id } = await card(session);
  const phone = await pi.phone(ann);
  const [, open] = rowsOf(await phone.watch("oppi.inbox", "list").until((page) => rowsOf(page, id).length > 0), id);
  assert.equal(open?.title, "Write an answer…");
  assert.deepEqual((await phone.watch("oppi.inbox", open?.push ?? "").until(({ submit }) => submit)).submit.requires, ["q0words"]);
});

it("shows Roam's own question in the Inbox by its first line, formatted, with its taps", async () => {
  const phone = await pi.phone(ann);
  const list = phone.watch("oppi.inbox", "list");
  const roams = (question: string) => working(callAnswer("codemode", { code: `return await tools.pi__things__workspace__ask(${JSON.stringify({ question, choices: ["Keep", "Delete"] })})` }), "Asked.", "Fine.");
  const { id } = await card(await roams("Delete the **old** table?\nIt has *3* rows."));
  const rows = rowsOf(await list.until((page) => rowsOf(page, id).length > 0), id);
  assert.deepEqual(saidBy(rows), [["item", "Delete the old table?"], ["markdown", "It has <em>3</em> rows."], ["button", "Keep"], ["button", "Delete"]]);
  // More than the list has room for: its taps stay, and the way to all of it stands before them.
  const more = `${"It has many rows. ".repeat(20)}\n\n| a |\n|---|\n| 1 | gone |`;
  const long = await card(await roams(`Delete the old table?\n${more}`));
  const first = rowsOf(await list.until((page) => rowsOf(page, long.id).length > 0), long.id);
  assert.deepEqual(saidBy(first), [["item", "Delete the old table?"], ["item", "Read all of it…"], ["button", "Keep"], ["button", "Delete"]]);
  const drawn: Page = await phone.watch("oppi.inbox", first[1]?.push ?? "").until(({ sections }) => sections?.length);
  assert.deepEqual(saidBy(rowsOf(drawn, "question")), [["markdown", "<strong>Delete the old table?</strong>"], ["text", more]]);
  assert.deepEqual(saidBy(rowsOf(drawn, "answers")), [["button", "Keep"], ["button", "Delete"]]);
  assert.equal((await list.act("answer", first[3]?.id)).ok, true);
  await list.until((page) => rowsOf(page, "history").some(({ title, subtitle }) => title === "Delete the old table?" && subtitle?.startsWith("Your answer: Delete")));
  // A title has no links: an address in it stays to be read.
  assert.equal(titleOf("Use [this](https://a.example/x)?\nOr not").title, "Use [this](https://a.example/x)?");
});

it("alerts of it as of a question, by its headline", async () => {
  const session = await working(asks(seeds, day), "Asked.");
  await card(session);
  await asAnn(async (ctx) => {
    const due = await dueNow({ person: "p", wants: { requests: { since: 0 } }, inbox: await openInbox(ctx), sessions: [], host: pi.server.host as never }, ctx);
    const mine = due.find(({ chat }) => chat === session);
    const words = (await mine?.words(ctx))?.push as JsonRecord | undefined;
    assert.deepEqual([mine?.from, words?.kind, words?.title, words?.body, words?.sessionId], [session, "question", "Question", "Which seeds should I sow? (and 1 more)", session]);
  });
});

it("takes the tools away by the setting, and gives them back", async () => {
  const file = join(pi.server.dataDir, "oppi.mobile.json");
  const looks = callAnswer("codemode", { code: 'return await api("oppi__question")' });
  const has = async () => !(await hears(await working(looks, "Looked."), /oppi__question/)).includes("no namespace or tool");
  assert.equal(await has(), true);
  writeFileSync(file, JSON.stringify({ questions: false }), { mode: 0o600 });
  try {
    await wait("no tools", async () => ((await has()) ? undefined : true));
  } finally {
    rmSync(file);
  }
  await wait("the tools", async () => (await has()) || undefined);
});

it("gives a running chat's agent the tools by the tick, from its next turn, and the answer to a question still open without them", async () => {
  const extras = (name: "choose" | "decide", args: object) => pi.server.host.root(async (ctx) => ((await ctx.get(Extras, {})) as any)[name](args, ctx), context);
  // Without them Roam may answer with what else is named so.
  const looks = callAnswer("codemode", { code: 'try { return "looked: " + JSON.stringify(await api("oppi__question")) } catch (error) { return "looked: " + error.message }' });
  const note = join(folder, "request.txt");
  const reading = callAnswer("codemode", { code: `return await tools.oppi__question__read({ request: (await tools.bash({ command: "cat '${note}'" })).output.trim() })` });
  const lookups = async (session: string) => (await heard(session)).filter((text) => /looked: /.test(text));
  // A new install.
  await extras("decide", { before: false });
  const session = await working(looks, "Looked.", looks, "Looked.", asks(water), "Asked.", looks, "Looked.", reading, "Noted.");
  const has = async (count: number) => {
    const text = await wait(`lookup ${count}`, async () => (await lookups(session))[count - 1]);
    return [/oppi__question__ask/.test(text), /oppi__question__read/.test(text)];
  };
  assert.deepEqual(await has(1), [false, false]);
  await extras("choose", { name: "questions", on: true });
  await say(session, "Now?");
  assert.deepEqual(await has(2), [true, true]);
  await say(session, "Ask me.");
  const { id } = await card(session);
  await extras("choose", { name: "questions", on: false });
  await say(session, "And now?");
  assert.deepEqual(await has(3), [false, true]);
  // The same after a restart, and another chat has none.
  await pi.restart();
  assert.doesNotMatch(await hears(await working(looks, "Looked."), /looked: /), /oppi__question__(ask|read)/);
  writeFileSync(note, String(id));
  await cardAnswer(session, id, { q0: "Yes, 10 minutes" });
  await hears(session, /"picked":\["Yes, 10 minutes"\]/);
  await extras("choose", { name: "questions", on: true });
});

it("leaves Roam's own question as it is, led by its first line", async () => {
  const rest = "It has **3 rows**:\n  a_b_c\nSee [notes](http://nas.local/table), ![a](shot.png), [[notes/table.md]] or oppi://settings";
  const why = "It is *empty*.";
  const session = await working(callAnswer("codemode", { code: `return await tools.pi__things__workspace__ask(${JSON.stringify({ question: `Delete the **old** table?\n${rest}`, choices: ["Keep", "Delete"], why })})` }), "Asked.", "Fine.");
  const asked = await card(session);
  const options = ["Keep", "Delete"].map((label) => ({ value: label, label }));
  const raised = (await asAnn((ctx) => readRequest(String(asked.id), ctx)))?.raisedAt;
  assert.deepEqual(asked.questions, [{ id: "q0", question: "Delete the **old** table?", context: `${rest}\n\n${why}`, options, at: raised }]);
  await assert.rejects(cardAnswer(session, asked.id, { q0: "Burn it" }), /offered/);
  await cardAnswer(session, asked.id, { q0: "Keep" });
  assert.match(await hears(session, /Question status update/), /"answer":\{"text":"Keep"\}/);
  assert.equal((await asAnn((ctx) => readRequest(String(asked.id), ctx)))?.type, Question.name);
  // Not torn apart where no line leads.
  for (const whole of ["Should we use e.g. Redis?", "```\nrm -r old\n```\nRun it?", "| a | b |\n|---|---|\n| 1 | 2 |", "# Plan\nGo?", `${"x".repeat(121)}\nGo?`])
    assert.deepEqual((questionCard({ question: whole }, "").questions as JsonRecord[])[0], { id: "q0", question: whole, options: [] });
});

it("says a headline as it was written, and names a file whatever it is called", () => {
  const cardFor = (headline: string, path = "a(1) b.png") => (askCard("r1", { questions: [{ headline, options: [{ label: "A", file: { path, size: 1, sha256: "0".repeat(64) } }] }] }).questions as JsonRecord[])[0]!;
  for (const headline of ["Rename user_id?", "2 * 3 * 4 & more: ok?", "Is List<String> right?", "-5 °C or 5?"]) assert.equal(cardFor(headline).question, headline);
  // The app would draw these as more than a title, without their marks.
  const marks = { "1. or 2.?": "1&#46; or 2.?", "# Plan?": "&#35; Plan?", "  # See [[notes.md]]?": "  &#35; See &#91; &#91;notes.md&#93;&#93;?", "- a or b?": "&#45; a or b?", "~~~ Deletes the backups?": "&#126;&#126;&#126; Deletes the backups?", "---": "&#45;--", "--- now?": "&#45;-- now?", "***": "&#42;&#42;&#42;" };
  for (const [headline, question] of Object.entries(marks)) assert.equal(cardFor(headline).question, question);
  assert.equal(((cardFor("Which?").options as JsonRecord[])[0]!).detail, "![A](.oppi-asked/r1/0/0/a%281%29%20b.png)");
  // A drawing can hold scripts: a row to open, never drawn on a page.
  assert.equal(kindOf({ path: "x/leaf.svg", size: 1, sha256: "" }), "Drawing");
  assert.match(String(((cardFor("Which?", "leaf.svg").options as JsonRecord[])[0]!).detail), /^\[Open leaf.svg\]\(/);
});

it("draws an agent's context without anything that loads or leads into the app", () => {
  const safe = (text: string) => contextMarkdown(text, true);
  const [open, close] = ["&#91;", "&#93;"];
  assert.equal(safe("![x](https://evil.example/p.png)"), "[x](https://evil.example/p.png) (evil.example)");
  assert.equal(safe("![[clip.mp4]] \\[[secret]] &#91;[a]]"), `!${open} ${open}clip.mp4${close}${close} ${open} ${open}secret${close}${close} ${open} ${open}a${close}${close}`);
  assert.equal(safe("[go](oppi://invite?x=1) <oppi://terminal>"), "go (oppi&#58;//invite?x=1) oppi&#58;//terminal");
  assert.equal(safe("[up](../secret) [abs](/etc/passwd) [ok](notes/a%20b.md)"), "up (../secret) abs (/etc/passwd) [ok](notes/a%20b.md)");
  assert.equal(safe('<img src="https://evil.example/p.png"> H<sub>2</sub>O'), '&#60;img src="https&#58;//evil.example/p.png"&#62; H<sub>2</sub>O');
  assert.equal(safe('```vega-lite\n{"data":{"url":"a.csv"}}\n```'), '```json\n{"data":{"url":"a.csv"}}\n```');
  assert.equal(safe("- a **b**\n  - c\n- [x] d\n\n> q\n\n1. x"), "- a <strong>b</strong>\n  - c\n- [x] d\n\n> q\n\n1. x");
  assert.equal(safe("| a | `b\\|c` |\n|--:|---|\n| 1 | 2 |"), "| a | `b\\|c` |\n| --: | --- |\n| 1 | 2 |");
  // A pipe that is no border stays one of the words, however many backslashes stand before it.
  assert.equal(safe("| a | `b\\\\\\|c` |\n|---|---|\n| 1 | 2 |"), "| a | `b\\\\\\|c` |\n| --- | --- |\n| 1 | 2 |");
  // The real host is said unless the words are it.
  assert.equal(safe("[https://microsoft.com/login](https://t.co/x1)"), "[https&#58;//microsoft.com/login](https://t.co/x1) (t.co)");
  assert.equal(safe("[t.co](https://t.co/x1) https://t.co/x1"), "[t.co](https://t.co/x1) [https&#58;//t.co/x1](https://t.co/x1)");
  // The first letter is Cyrillic: the words are the address, and still don't say where it leads.
  assert.equal(safe("[https://аpple.com](https://аpple.com)"), "[https&#58;//аpple.com](https://xn--pple-43d.com/) (xn--pple-43d.com)");
  assert.equal(safe("[https://xn--pple-43d.com/a](https://xn--pple-43d.com/a) [https://a.example/Köln](https://a.example/Köln)"), "[https&#58;//xn--pple-43d.com/a](https://xn--pple-43d.com/a) [https&#58;//a.example/Köln](https://a.example/K%C3%B6ln)");
  // No word of the agent's goes unseen.
  assert.equal(safe('[//]: # (This also deletes the backups)\n\n[a](https://a.example "and more")'), `${open}//${close}: # (This also deletes the backups)\n\n[a](https://a.example/) (a.example) “and more”`);
  assert.equal(safe("```sh and the backups\nrm x\n```"), "and the backups\n\n```sh\nrm x\n```");
  assert.equal(safe("a&#8203;b \\- c\n\\# d"), "a&#38;#8203;b - c\n&#35; d");
});

it("keeps an open question through a restart", async () => {
  const session = await working(asks(water), "Asked.", "Noted.");
  const { id } = await card(session);
  await pi.restart();
  await cardAnswer(session, id, { q0: "Yes, 10 minutes" });
  await hears(session, /"status":"resolved"/);
  assert.deepEqual(await readAs(session, String(id)), { status: "answered", answers: [{ picked: ["Yes, 10 minutes"] }] });
});

const switched = async (on: boolean) => {
  const { plugins } = (await pi.server.host.registry(ServerRuntime, context)).value;
  const { kind } = (await plugins.change({ kind: "switch", request: { plugins: ["oppi.mobile" as never], on } } as never, context)) as { kind: string };
  assert.notEqual(kind, "refused");
};

it("tells the agent that its question ended also with the plugin off, and lets it be answered once it is on again", async () => {
  await tearDown();
  await setUp(await switchable(TEST_MODEL_PROVIDER));
  // A life of days, cut to seconds in this Pi's copy of the plugin.
  const contract = join(pi.dir, "shared", "oppi", "ask", "contract.ts");
  const words = readFileSync(contract, "utf8");
  assert.match(words, /lasts: 7 \* 24 \* 60 \* 60_000/);
  const lasting = await working(asks(water), "Asked.", "Noted.");
  const kept = await card(lasting);
  await switched(false);
  await assert.rejects(asAnn((ctx) => answerCard(lasting, { id: kept.id, cancelled: true }, ctx)));
  assert.equal((await asAnn((ctx) => readRequest(String(kept.id), ctx)))?.canAnswer, false);
  await switched(true);
  await wait("the question back", async () => ((await asAnn((ctx) => readRequest(String(kept.id), ctx)))?.canAnswer ? true : undefined));
  await cardAnswer(lasting, kept.id, { q0: "Yes, 10 minutes" });

  await switched(false);
  writeFileSync(contract, words.replace("lasts: 7 * 24 * 60 * 60_000", "lasts: 8_000"));
  await switched(true);
  const session = await working(asks(water), "Asked.", "Noted.");
  const { id } = await card(session);
  await switched(false);
  assert.match(await hears(session, /Request status update/), /"status":"expired"/);
  await switched(true);
  writeFileSync(contract, words);
  assert.deepEqual(await readAs(session, String(id)), { status: "expired" });
});

it("counts as used before where nothing but such a question ever was", async () => {
  // This Pi never had a phone or an icon.
  await pi.restart(beforeTicks);
  const now = await wait("the decision", () => pi.server.host.root(async (ctx) => {
    const { decided, questions, icons } = await ctx.get(Extras, {});
    return decided.value ? [questions.value.on, icons.value.on] : undefined;
  }, context));
  assert.deepEqual(now, [true, true]);
});
