import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { readdirSync, statSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { type HttpRequest, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { ARCHIVED, refusal } from "../archived/chat.ts";
import { ask, askLate, CANT_READ, openReader } from "../archived/reader.ts";
import { archivedAt } from "../archived/rights.ts";
import type { JsonRecord } from "../core/oppi.js";
import { attachmentContent } from "../phone/files.ts";
import { isGone } from "../phone/follow.ts";
import { outlineOf } from "../phone/outline.ts";
import { sessionNow } from "../phone/places.ts";
import { searchSessions } from "../phone/search.ts";
import { toolOutput } from "../phone/server.ts";
import { archive, openSession } from "../phone/session.ts";
import { sessionSocket } from "../phone/socket.ts";
import { SUBAGENTS } from "../phone/subagents.ts";
import { joined, split } from "../archived/split.ts";
import { splitCjk, upgradeIndex } from "./roam-1.12-index.ts";
import { GLOBAL, LOCAL, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
let shop: string;
let close = () => {};
before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  close = openReader(pi.server.dataDir);
  ann = await owner(pi.server, context);
  shop = await place("Shop");
  // Pi Roam's archive shows her what is archived in the shop, with Restore: she is its Admin, but no owner of the Pi.
  eve = await person(pi.server, { name: "Eve", in: [shop as never], role: "admin" }, context);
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
const say = (session: string, words: string) =>
  pi.as(ann, async (ctx) => withTicks((await openSession(ctx as Ctx, session)).feed, "send")?.submit({ parts: [words], whenBusy: "followUp", requestId: `${session}${words.length}` as never }, ctx));
type Result = { sessionId: string; workspaceId: string; title: string; snippet?: string; session: JsonRecord };
const search = (q: string, who = ann, more: Record<string, string> = {}) =>
  pi.as(who, async (ctx) => (await searchSessions(new URLSearchParams({ q, ...more }), ctx as Ctx)).results as Result[]);
const ids = (results: Result[]) => results.map(({ sessionId }) => sessionId);
const row = (who: PagePerson, id: string) => pi.as(who, (ctx) => sessionNow(ctx as Ctx, id));
/** A session of Ann's in the shop, archived once Pi Roam has taken in the last word of `answers`, and its file closed. */
const archived = async (name: string, words: string, ...answers: string[]) => {
  const session = await place(name, shop, SessionWorkspace.name, { model: await model(...answers) });
  await say(session, words);
  const last = answers.at(-1)!;
  await until(last, async () => (await search(last)).some(({ sessionId }) => sessionId === session));
  await pi.as(ann, (ctx) => archive(ctx as Ctx, session));
  await until("a closed file", () => readdirSync(folderOf(session)).join() === "store.sqlite");
  return session;
};
const folderOf = (session: string) => join(pi.server.dataDir, "workers", session);
/** Changes made-up file `file` as Pi Roam itself never does. */
const change = (file: string, work: (db: DatabaseSync) => void) => {
  const db = new DatabaseSync(file);
  work(db);
  db.close();
};

type Chat = { frames: JsonRecord[]; closed: () => number | undefined; ask(frame: JsonRecord): Promise<JsonRecord>; next(is: (frame: JsonRecord) => unknown): Promise<JsonRecord> };
/** Chat `id` on `who`'s phone. */
const chatting = (who: PagePerson, id: string, use: (chat: Chat) => Promise<void>) =>
  pi.as(who, async (ctx) => {
    const frames: JsonRecord[] = [];
    let closed: number | undefined;
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord), close: (code: number) => {
      closed = code;
      socket.readyState = 3;
      socket.emit("close");
    } });
    const next = (is: (frame: JsonRecord) => unknown) => until("a frame", () => frames.find(is));
    let asked = 0;
    await sessionSocket(socket as never, { params: { session: id } } as never, ctx as Ctx, "epoch", (<T>(work: (root: Ctx) => Promise<T>) => pi.server.host.root(work, context)) as never, LOCAL);
    await use({
      frames,
      closed: () => closed,
      next,
      ask: (frame) => {
        const requestId = `r${(asked += 1)}`;
        socket.emit("message", JSON.stringify({ ...frame, requestId }));
        return next((each) => each.type === "command_result" && each.requestId === requestId);
      },
    });
    if (socket.readyState === 1) socket.close(1000);
  });

it("finds archived chats after the open ones, by name and by words, says so, and tells nobody but an owner", async () => {
  const old = await archived("Copper gutter", "Is the gutter tight?", "The copper gutter leaks.");
  const said = await archived("Tuesday", "What of the rain?", "A copper gutter would help.");
  const open = await place("Copper gutter again", shop, SessionWorkspace.name, {});
  const results = await search("copper gutter");
  assert.deepEqual(ids(results), [open, old, said]);
  assert.deepEqual(results.map(({ title }) => title), ["Copper gutter again", "Copper gutter · Archived", "Tuesday · Archived"]);
  assert.equal(results[2]?.snippet, "A <b>copper</b> <b>gutter</b> would help.");
  assert.deepEqual([results[1]?.workspaceId, results[1]?.session.workspaceName, results[1]?.session.status], [shop, "Shop", "ready"]);
  assert.deepEqual(results[1]?.session, await row(ann, old));
  // Its real place, and as many as asked for of each kind.
  assert.deepEqual(ids(await search("copper gutter", ann, { workspaceId: "global" })), []);
  assert.deepEqual(ids(await search("copper gutter", ann, { limit: "1" })), [open, old]);
  // Eve may restore it. That she could read it before, Pi Roam doesn't say.
  assert.deepEqual(ids(await search("copper gutter", eve)), [open]);
  await assert.rejects(row(eve, old), isGone);
  await assert.rejects(chatting(eve, old, async () => {}), isGone);
  assert.equal(await pi.as(eve, (ctx) => refusal(ctx as Ctx, old)), undefined);
  // Neither is one restored, nor what was never there, nor a place.
  await pi.at(ann, shop, (held, ctx) => held.archiveWorkspace({ workspace: old, archived: false }, ctx));
  assert.equal((await search("copper gutter")).find(({ sessionId }) => sessionId === old)?.title, "Copper gutter");
  for (const id of ["nothing", "../server", shop, `${said}.1`, `${said}.99`]) await assert.rejects(row(ann, id), isGone, id);
});

it("looks through the archive for a while only, the newest first, and says that there may be more", async () => {
  const [older, newer] = [await archived("One", "Slates?", "A slate slipped."), await archived("Two", "Slates too?", "Another slate slipped, and a slate broke.")];
  // Each with its own words, never another chat's, which may be a locked one's. (SQLite before 3.55 mixed them up.)
  const own = new Map([[older, "A <b>slate</b> <b>slipped</b>."], [newer, "Another <b>slate</b> <b>slipped</b>, and a <b>slate</b> broke."]]);
  assert.deepEqual(new Map((await search("slate slipped")).map(({ sessionId, snippet }) => [sessionId, snippet])), own);
  const { results } = await pi.as(ann, (ctx) => searchSessions(new URLSearchParams({ q: "slate slipped" }), ctx as Ctx, 10_000, 0));
  assert.deepEqual((results as Result[]).map(({ sessionId, snippet }) => [sessionId, snippet]), [[newer, "More may be there: add a word. Another <b>slate</b> <b>slipped</b>, and a <b>slate</b> broke."]]);
});

it("leaves an archived chat out whose row can't be read just then, and gives the others", async () => {
  const old = await archived("★ Loft", "Is it dry?", "The loft is dry.");
  const open = await place("★ Attic", shop, SessionWorkspace.name, {});
  assert.deepEqual(ids(await search("★")), [open, old]);
  close();
  // Each read's process is killed before it can answer.
  close = openReader(pi.server.dataDir, 1);
  try {
    assert.deepEqual(ids(await search("★")), [open]);
  } finally {
    close();
    close = openReader(pi.server.dataDir);
  }
  assert.deepEqual(ids(await search("★")), [open, old]);
});

it("finds a word that a very long message says thousands of times, with the words around the first", async () => {
  const session = await archived("Ledger", "The ledger?", "The café ledger is long.");
  change(join(pi.server.dataDir, "server", "search.sqlite"), (db) => {
    const text = `${"nothing here ".repeat(1_000)}the café marble ${"marble slab ".repeat(57_000)}`;
    db.prepare("INSERT INTO messages (session, conversation, entry, role, messageAt, text) SELECT session, conversation, 900, role, messageAt, ? FROM messages WHERE session = ? LIMIT 1").run(text, session);
  });
  const [found] = await search("cafe marble");
  assert.equal(found?.sessionId, session);
  assert.match(found?.snippet ?? "", /nothing here the <b>café<\/b> <b>marble<\/b>/);
});

it("leaves Pi Roam's index its own while it reads: turned off and on meanwhile, that still takes in what is said", async () => {
  await archived("Kiln", "Is it hot?", "The kiln cools.");
  const { plugins } = (await pi.server.host.registry(ServerRuntime, context)).value;
  let reading = true;
  const reads = (async () => {
    let times = 0;
    for (; reading; times += 1) await ask("search", { ways: [["the"]], sessions: [], limit: 1, ms: 1_000 }, context).catch(() => {});
    return times;
  })();
  try {
    for (const on of [false, true]) assert.equal((await plugins.change({ kind: "switch", request: { plugins: ["pi.search", "pi.context"], on } }, context)).kind, "delivered");
    const open = await place("Glaze", shop, SessionWorkspace.name, { model: await model("The glaze sets.") });
    await say(open, "And the glaze?");
    await until("the new words", async () => (await search("glaze sets").catch(() => [])).some(({ sessionId }) => sessionId === open));
  } finally {
    reading = false;
  }
  assert.ok((await reads) > 0);
});

it("tells of a restore that came before it could watch for one", async () => {
  const session = await archived("Gate", "Is it shut?", "The gate creaks.");
  await pi.as(ann, async (ctx) => {
    const { follow } = await archivedAt(ctx as Ctx, session);
    await pi.at(ann, shop, (held, other) => held.archiveWorkspace({ workspace: session, archived: false }, other));
    let lost = 0;
    const stop = await follow(() => void (lost += 1));
    await until("the news", () => lost > 0);
    stop();
    assert.equal(lost, 1);
  });
});

it("opens an archived chat to read, page by page, changes nothing, and refuses what would write in words", async () => {
  const session = await archived("Long talk", "Tell me all.", "First of many.");
  const file = join(folderOf(session), "store.sqlite");
  // As a long chat: the same answer 250 times more.
  change(file, (db) => {
    const { record } = db.prepare('SELECT record FROM "pi.harness.durable:entries" WHERE conversation_id = 1 ORDER BY id DESC LIMIT 1').get() as { record: string };
    const add = db.prepare('INSERT INTO "pi.harness.durable:entries" ("id", "conversation_id", "commit_seq", "record", "record$v", "$v") VALUES (?, 1, 900, ?, 1, 1)');
    for (let id = 1_001; id <= 1_250; id += 1) add.run(id, JSON.stringify({ ...(JSON.parse(record) as object), id }));
    db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
  });
  const was = statSync(file).mtimeMs;
  await chatting(ann, session, async (chat) => {
    const connected = await chat.next(({ type }) => type === "connected");
    assert.equal((connected.session as JsonRecord).name, "Long talk · Archived");
    await chat.ask({ type: "attach" });
    const first = await chat.next(({ type }) => type === "snapshot");
    const entries = [...(first.entries as { id: number }[])];
    assert.deepEqual([entries.length, entries.at(-1)?.id, first.hasOlder], [100, 1_250, true]);
    for (let more = true, pages = 0; more; pages += 1) {
      assert.ok(pages < 5);
      const had = chat.frames.length;
      await chat.ask({ type: "older", beforeEntryId: entries[0]!.id });
      const page = chat.frames.slice(had).find(({ type }) => type === "older")!;
      entries.unshift(...(page.entries as { id: number }[]));
      more = page.hasOlder as boolean;
    }
    assert.match(JSON.stringify(entries.slice(0, 4)), /Tell me all\..*First of many\./);
    assert.deepEqual(entries.map(({ id }) => id), [...new Set(entries.map(({ id }) => id))].sort((a, b) => a - b));
    for (const type of ["prompt", "steer", "follow_up", "stop", "compact", "set_session_name", "set_model", "extension_ui_response"]) assert.equal((await chat.ask({ type, message: "Hi", name: "New" })).error, ARCHIVED, type);
    assert.equal((await chat.ask({ type: "get_state" })).success, true);
  });
  assert.equal(await pi.as(ann, (ctx) => refusal(ctx as Ctx, session)), ARCHIVED);
  // Its outline too, read in many parts from the start.
  const outline = (who = ann) => pi.as(who, (ctx) => outlineOf(session, ctx as Ctx)) as Promise<{ entries: { id: string; kind: string; summary: string }[]; traceVersion: string }>;
  const rows = await outline();
  assert.deepEqual([rows.entries[0]?.summary, rows.entries.at(-1)?.summary, rows.traceVersion], ["Tell me all.", "First of many.", "1250"]);
  assert.equal(rows.entries.filter(({ summary }) => summary === "First of many.").length, 251);
  await assert.rejects(outline(eve), isGone);
  assert.deepEqual([readdirSync(folderOf(session)), statSync(file).mtimeMs], [["store.sqlite"], was]);
});

it("gives an archived chat's pictures and whole outputs, to its reader alone", async () => {
  const session = await archived("Pictures", "Look.", "I see tiles.");
  const picture = Buffer.from("89504e470d0a1a0a-made-up");
  const output = "line of output\n".repeat(2_000);
  change(join(folderOf(session), "store.sqlite"), (db) => {
    const add = db.prepare('INSERT INTO "pi.harness.durable:entries" ("id", "conversation_id", "commit_seq", "record", "record$v", "$v") VALUES (?, 1, 900, ?, 1, 1)');
    const said = [{ type: "text", text: "<sender/>" }, { type: "text", text: "This one" }, { type: "image", mimeType: "image/png", data: picture.toString("base64") }];
    add.run(2_000, JSON.stringify({ id: 2_000, kind: "pi.harness.input", data: { author: { kind: "person", person: "p", name: "Ann" } }, model: [{ role: "user", timestamp: 1, content: said }] }));
    add.run(2_001, JSON.stringify({ id: 2_001, kind: "pi.tool-result", data: {}, model: [{ role: "toolResult", toolCallId: "call:9", toolName: "bash", timestamp: 1, content: [{ type: "text", text: output }], isError: false }] }));
    db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
  });
  await chatting(ann, session, async (chat) => {
    await chat.ask({ type: "attach", previewBytes: 100 });
    const entries = (await chat.next(({ type }) => type === "snapshot")).entries as { id: number; model: { content: JsonRecord[] }[]; toolResult?: JsonRecord }[];
    const [said, result] = entries.slice(-2);
    assert.deepEqual([said?.model[0]?.content[0]?.text, (said?.model[0]?.content[1]?.attachment as JsonRecord).id], ["This one", "e2000-0-2"]);
    assert.equal(result?.toolResult?.outputTruncated, true);
    assert.equal(JSON.stringify(entries).includes(picture.toString("base64")), false);
  });
  const get = (who: PagePerson, attachment: string) => pi.as(who, (ctx) => attachmentContent({ method: "GET", params: { session, attachment } } as unknown as HttpRequest, 0, ctx as Ctx)) as Promise<{ mime: string; size: number; read(offset: number, length: number): Promise<Uint8Array> } | undefined>;
  const found = await get(ann, "e2000-0-2");
  assert.deepEqual([found?.mime, Buffer.from((await found?.read(0, found.size))!)], ["image/png", picture]);
  for (const none of ["e2000-0-1", "e2000-0-9", "e9-0-0", "e2001-0-0"]) assert.equal(await get(ann, none), undefined, none);
  await assert.rejects(get(eve, "e2000-0-2"), isGone);
  const whole = (who: PagePerson, call: string) => pi.as(who, (ctx) => toolOutput({ params: { session, call } } as unknown as HttpRequest, ctx as Ctx));
  assert.deepEqual(await whole(ann, "call:9"), { toolCallId: "call:9", output, isError: false });
  assert.equal(await whole(ann, "call:8"), undefined);
  await assert.rejects(whole(eve, "call:9"), isGone);
});

it("reads an archived session's subagents, each by its name", async () => {
  const scout = await model("The zinc is worn.");
  const spawn = callAnswer("codemode", { code: `return await tools.pi__subagents__tools__spawn(${JSON.stringify({ name: "scout", task: "Look at the roof.", model: scout })})` });
  const session = await place("Roof", shop, SessionWorkspace.name, { model: await model(spawn, "Sent.", "All seen.") });
  await say(session, "Send somebody up.");
  await until("both", async () => (await search("zinc worn")).length === 2);
  await pi.as(ann, (ctx) => archive(ctx as Ctx, session));
  const results = await until("the subagent", async () => {
    const found = await search("zinc worn");
    return found.length === 2 && found;
  });
  const found = results.find(({ sessionId }) => sessionId !== session)!;
  assert.deepEqual([found.title, found.session.parentSessionId, found.workspaceId, found.snippet], ["scout · Archived", session, shop, "The <b>zinc</b> is <b>worn</b>."]);
  assert.equal(found.session.unlisted, true);
  await chatting(ann, found.sessionId, async (chat) => {
    await chat.ask({ type: "attach" });
    const entries = JSON.stringify((await chat.next(({ type }) => type === "snapshot")).entries);
    assert.match(entries, /The zinc is worn/);
    assert.doesNotMatch(entries, /Sent\./);
  });
  const page = await (await pi.phone(ann)).watch(SUBAGENTS, "done", [], `session:${session}`).until(({ sections }) => sections?.[0]?.rows.length === 1);
  assert.deepEqual([page.sections[0].rows[0].title, page.sections[0].rows[0].link, page.sections[0].rows[0].actions], ["scout", `oppi://session/${found.sessionId}?server=${pi.fingerprint()}`, undefined]);
  await (await pi.phone(eve)).watch(SUBAGENTS, "done", [], `session:${session}`).until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
});

it("lets an open archived chat go on when it is restored, and ends one that is deleted for good", async () => {
  const session = await archived("Pump", "Does it run?", "The pump hums.");
  await chatting(ann, session, async (chat) => {
    await chat.ask({ type: "attach" });
    await pi.at(ann, shop, (held, ctx) => held.archiveWorkspace({ workspace: session, archived: false }, ctx));
    // The app connects again by itself.
    assert.equal(await until("the close", chat.closed), 1011);
  });
  await chatting(ann, session, async (chat) => {
    assert.equal(((await chat.next(({ type }) => type === "connected")).session as JsonRecord).name, "Pump");
  });
  await pi.as(ann, (ctx) => archive(ctx as Ctx, session));
  await chatting(ann, session, async (chat) => {
    await pi.at(ann, shop, (held, ctx) => (held as unknown as { removeWorkspace(args: object, ctx: Ctx): Promise<null> }).removeWorkspace({ workspace: session }, ctx as Ctx));
    assert.equal(await until("the close", chat.closed), 1011);
  });
  await assert.rejects(row(ann, session), isGone);
  assert.deepEqual(await search("pump hums"), []);
});

it("says so when Pi Roam's files are not as it knows them: names are found, the chat opens with why", async () => {
  const session = await archived("Lantern", "Is it lit?", "The lantern glows.");
  const file = join(folderOf(session), "store.sqlite");
  change(file, (db) => db.exec('ALTER TABLE "pi.harness.durable:entries" RENAME COLUMN "record" TO "words"'));
  await chatting(ann, session, async (chat) => {
    await chat.ask({ type: "attach" });
    const [only] = (await chat.next(({ type }) => type === "snapshot")).entries as { card: { title: string; body: string } }[];
    assert.deepEqual([only?.card.title, only?.card.body], ["Archived", CANT_READ]);
  });
  const index = join(pi.server.dataDir, "server", "search.sqlite");
  let version: unknown;
  change(index, (db) => {
    version = db.prepare("PRAGMA user_version").get()?.user_version;
    db.exec("PRAGMA user_version = 99");
  });
  try {
    const [found] = await search("lantern");
    assert.deepEqual([found?.sessionId, /only names/.test(found?.snippet ?? "")], [session, true]);
  } finally {
    change(index, (db) => db.exec(`PRAGMA user_version = ${version}`));
  }
});

it("splits Chinese, Japanese and Korean words as Pi Roam 1.12 does, and puts them together again", () => {
  for (const text of ["", "A copper gutter.", "解压缩", "解压，缩小", "用app压缩v2文件", "ガラス・ケース", "か\u3099らす、はこ", "한국어 단어 하나", "压缩\n\n**文件**", "葛\u{e0100}城", "𠮷野家へ go", "ｶﾞﾗｽｰ箱"]) {
    assert.equal(split(text), splitCjk(text));
    assert.equal(joined(split(text)), text);
  }
});

// Last: from here on the index of an older Pi Roam is no more its own.
it("searches an index of Pi Roam 1.12: a word inside a Chinese sentence is found and marked, and no phrase goes over a comma", async () => {
  const inside = await archived("Shears", "钝了?", "修枝剪需要重新打磨，然后上油。打，磨。");
  const apart = await archived("Whetstone", "旧了?", "重新买一块打，磨刀石太旧。");
  const korean = await archived("Hose", "물이 새?", "정원호스가 새고 있다.");
  const plain = await archived("Rake", "The rake?", "The café rake is bent.");
  const long = await archived("Almanac", "年历?", "年历很长。");
  const index = join(pi.server.dataDir, "server", "search.sqlite");
  change(index, (db) => {
    const text = `打。磨。${"nothing here, ".repeat(700)}重新打磨刀具，${"nothing here, ".repeat(100)}\u4eca\u5929给月季施肥，gap ${"再浇水。".repeat(700)}`;
    const stored = db.prepare("PRAGMA user_version").get()?.user_version === 1 ? text : splitCjk(text);
    db.prepare("INSERT INTO messages (session, conversation, entry, role, messageAt, text) SELECT session, conversation, 900, role, messageAt, ? FROM messages WHERE session = ? LIMIT 1").run(stored, long);
  });
  upgradeIndex(index);
  const found = async (q: string) => (await search(q)).map(({ sessionId, snippet }) => [sessionId, snippet]);
  // Each marked where it was found, and not where something stands between the two.
  const sharp = new Map(await found("打磨") as [string, string][]);
  assert.deepEqual([...sharp.keys()].sort(), [inside, long].sort());
  assert.equal(sharp.get(inside), "修枝剪需要重新<b>打磨</b>，然后上油。打，磨。");
  assert.match(sharp.get(long)!, /重新<b>打磨<\/b>刀具/);
  assert.deepEqual(await found('"打 磨刀石"'), [[apart, "重新买一块<b>打，磨刀石</b>太旧。"]]);
  assert.deepEqual(await found("호스"), [[korean, "정원<b>호스</b>가 새고 있다."]]);
  assert.deepEqual(await found("cafe rake"), [[plain, "The <b>café</b> <b>rake</b> is bent."]]);
  const [[id, snippet] = []] = await found("月季");
  assert.equal(id, long);
  assert.match(snippet ?? "", /nothing here, 今天给<b>月季<\/b>施肥，gap 再浇水/);
  // In a long text too no phrase goes over a stop: the first place with both letters isn't the one.
  assert.match((await found("打磨刀")).find(([each]) => each === long)?.[1] ?? "", /重新<b>打磨刀<\/b>具/);
  assert.match((await found('"打 磨"')).find(([each]) => each === long)?.[1] ?? "", /^<b>打。磨<\/b>。nothing/);
  // Its own marks are no words, and nobody sees them.
  assert.match((await found("gap"))[0]?.[1] ?? "", /施肥，<b>gap<\/b> 再浇水/);
  // Of open chats too, for other plugins.
  const said = await askLate("said", { ways: [["打磨"]], sessions: [inside, apart], limit: 5 }, context);
  assert.deepEqual(said.map(({ session, snippet }) => [session, snippet]), [[inside, "修枝剪需要重新打磨，然后上油。打，磨。"]]);
});
