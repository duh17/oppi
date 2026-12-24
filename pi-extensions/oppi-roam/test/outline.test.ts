import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { EventEmitter } from "node:events";
import { writeFileSync } from "node:fs";
import { type AddressInfo, createServer } from "node:net";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, until as untilWatch, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, type PagePerson, person, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { isGone } from "../phone/follow.ts";
import { commentParts } from "../phone/carried.ts";
import { outlineOf } from "../phone/outline.ts";
import { placesNow } from "../phone/places.ts";
import { openSession } from "../phone/session.ts";
import { sessionSocket } from "../phone/socket.ts";
import { BASE } from "../plugin.ts";
import { Scribe } from "./plugins/scribe/contract.ts";
import { GLOBAL, LOCAL, type Roam, roam } from "./roam.ts";

// The outline of long made-up chats, and pages of their history from anywhere, on a real Pi Roam with a second computer that is off.

type Row = { id: string; kind: string; summary: string; timestamp: string; tool?: string; isError?: boolean };

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
let shop: string;
const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

const place = async (name: string, inside: string, kind: string = Project.name, input: object = { folder: pi.server.home }) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace;
const chatNamed = (name: string, input: object = {}) => place(name, shop, SessionWorkspace.name, input);
const outline = async (id: string, who = ann, readMs?: number): Promise<Row[]> =>
  [...((await pi.as(who, (ctx) => outlineOf(id, ctx as Ctx, readMs))).entries as Row[])];
/** What people said, of `rows`. */
const said = (rows: readonly Row[]) => rows.filter(({ kind }) => kind === "user").map(({ summary }) => summary);

before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER, "scribe");
  ann = await owner(pi.server, context);
  await pi.at(ann, GLOBAL, (held, ctx) =>
    held.makeThing(
      { kind: "pi.ssh.host", name: "Attic", input: { address: { host: "127.0.0.1", port: 1, user: "alex" }, hostKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMadeUpMadeUpMadeUpMadeUpMadeUpMadeUpMade"], signIn: { kind: "system" } } },
      ctx,
    ),
  );
  shop = await place("Workshop", GLOBAL);
  eve = await person(pi.server, { name: "Eve", in: [shop as never], role: "viewer" }, context);
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const at = (n: number) => 1_700_000_000_000 + n * 1000;
const input = (n: number, text: string, author: object = { kind: "person", person: ann.person, name: ann.name }, more: object = {}) => ({
  kind: "pi.harness.input",
  data: { author, ...more },
  model: [{ role: "user", timestamp: at(n), content: [{ type: "text", text: "<sender/>" }, { type: "text", text }] }],
});
const usage = { input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
const answer = (n: number, ...content: object[]) => ({ kind: "pi.assistant", model: [{ role: "assistant", timestamp: at(n), stopReason: "stop", usage, content }] });
/** One turn: what Ann says, a command with `output`, the answer. Four entries. */
const turn = (n: number, output = "rows") => [
  input(n, `Prune row ${n}`),
  answer(n, { type: "toolCall", id: `call_${n}`, name: "bash", arguments: { command: "prune" } }),
  { kind: "pi.tool-result", model: [{ role: "toolResult", timestamp: at(n), toolCallId: `call_${n}`, toolName: "bash", isError: false, content: [{ type: "text", text: output }] }] },
  answer(n, { type: "text", text: `Row ${n} is pruned.` }),
];
/** Writes `entries` into chat `id`, as if they had been said there. */
const write = (id: string, entries: readonly object[]) =>
  pi.as(ann, async (ctx) => {
    const { session, conversation } = await openSession(ctx as Ctx, id);
    await withTicks(await ctx.get(Scribe, { session }), "configure")!.write({ conversation, entries: [...entries] }, ctx);
  });

/** Waits until Eve may read chat `id`: a new session gets its place's roles a moment after it is made. */
const letIn = async (id: string) => {
  for (const end = Date.now() + 10_000; ; await wait(20)) {
    try {
      return void (await pi.as(eve, (ctx) => openSession(ctx as Ctx, id)));
    } catch (error) {
      if (Date.now() > end) throw error;
    }
  }
};

/** Runs `use` with chat `id` open on Ann's phone; `ask` sends a command and gives its result. */
const chatting = (id: string, use: (chat: { frames: JsonRecord[]; ask(frame: JsonRecord): Promise<JsonRecord> }) => Promise<void>) =>
  pi.as(ann, async (ctx) => {
    const frames: JsonRecord[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (words: string) => void frames.push(JSON.parse(words) as JsonRecord) });
    const asServer = (<T>(work: (root: Ctx) => Promise<T>) => pi.server.host.root(work, context)) as never;
    await sessionSocket(socket as never, { params: { session: id } } as never, ctx as Ctx, "epoch", asServer, LOCAL);
    let asked = 0;
    await use({
      frames,
      ask: async (frame) => {
        const requestId = `r${(asked += 1)}`;
        socket.emit("message", JSON.stringify({ ...frame, requestId }));
        for (const end = Date.now() + 20_000; Date.now() < end; await wait(10)) {
          const result = frames.find((each) => each.type === "command_result" && each.requestId === requestId);
          if (result) return result;
        }
        throw new Error(`No result of ${String(frame.type)}`);
      },
    });
    socket.readyState = 3;
    socket.emit("close");
  });

it("lists all that a chat shows, each by its row there, and later what is new", async () => {
  const chat = await chatNamed("Orchard");
  const comments = { harness: "drawn", author: { kind: "person", person: ann.person, name: ann.name }, drawn: { name: "Plan", comments: [{ quote: "row 2", text: "Prune it" }] } };
  const picture = { type: "pi.files.file", subject: { machine: "m", path: "/u/x-cat.png" }, label: "cat.png", at: 0, end: 8, blocks: 0, outcome: "expanded" };
  await write(chat, [
    ...turn(1),
    input(2, "Tests pass", { kind: "subagent", conversation: "9", name: "tester", outcome: "answered" }),
    input(3, "@cat.png", undefined, { mentions: [picture] }),
    input(4, `Look\n\n  at 🌳${"🌳".repeat(200)}`),
    { ...input(5, "<comments/>"), kind: "pi.markdown-documents.comments", data: comments },
    { kind: "pi.sessions.chat", data: { author: { kind: "person", person: eve.person, name: "Eve" }, said: "Lunch?", mentions: [], sentAt: at(6) } },
    ...turn(7),
  ]);
  const rows = await outline(chat);
  assert.deepEqual(
    rows.map(({ kind, summary }) => [kind, summary.slice(0, 20)]),
    [
      ["user", "Prune row 1"],
      ["tool", rows[1]!.summary.slice(0, 20)],
      ["assistant", "Row 1 is pruned."],
      ["user", "Tests pass"],
      ["user", "Attachment"],
      ["user", `Look at ${"🌳".repeat(6)}`],
      ["custom", "Plan: “row 2” Prune "],
      ["custom", "Eve: Lunch?"],
      ["user", "Prune row 7"],
      ["tool", rows[9]!.summary.slice(0, 20)],
      ["assistant", "Row 7 is pruned."],
    ],
  );
  assert.deepEqual([rows[1]!.id, rows[1]!.tool, rows[1]!.isError], ["call_1", "bash", false]);
  assert.match(rows[1]!.summary, /prune/);
  // Whole characters only: half of one can't be read by the app.
  assert.ok(rows[5]!.summary.isWellFormed());
  assert.deepEqual([rows[0]!.timestamp, rows[7]!.timestamp], [new Date(at(1)).toISOString(), new Date(at(6)).toISOString()]);
  // The app jumps to a row's id: it is the id of the same words in the chat.
  await chatting(chat, async ({ frames, ask }) => {
    await ask({ type: "attach" });
    const entries = frames.find(({ type }) => type === "snapshot")!.entries as { id: number; model?: { content: { text?: string }[] }[]; card?: { title: string } }[];
    const shown = (id: string) => entries.find((entry) => String(entry.id) === id);
    assert.equal(shown(rows[8]!.id)?.model?.[0]?.content[0]?.text, "Prune row 7");
    assert.equal(shown(rows[6]!.id)?.card?.title, "Plan");
  });
  // A command shows as failed though its result came after the outline was read.
  const [asked, called, result, last] = turn(8);
  await write(chat, [asked!, called!]);
  assert.equal((await outline(chat)).at(-1)?.isError, undefined);
  const compacted = { kind: "pi.compaction", head: Number(rows[0]!.id), model: [{ role: "user", timestamp: at(9), content: "What was said so far" }] };
  await write(chat, [{ ...result!, model: [{ ...result!.model[0], isError: true }] }, last!, compacted]);
  const now = await outline(chat);
  assert.deepEqual(now.slice(0, rows.length), rows);
  assert.deepEqual(now.slice(rows.length).map(({ kind, isError }) => [kind, isError]), [["user", undefined], ["tool", true], ["assistant", undefined], ["compaction", undefined]]);
});

it("starts a subagent's outline with its task, whoever gave it, and keeps it apart from the session's", async () => {
  const [global] = (await pi.as(ann, placesNow)).keys();
  const provider = (...script: string[]) => testModelProvider(pi.server, { workspace: global as never, by: ann as never, script, name: `Faux ${script.length}` }, context);
  const model = { provider: await provider("Shelf built."), model: "faux-1", thinking: "off" };
  const spawn = callAnswer("codemode", { code: `return await tools.pi__subagents__tools__spawn(${JSON.stringify({ name: "carpenter", task: "Build the shelf.", model })})` });
  const chat = await chatNamed("Woodshop", { model: { provider: await provider(spawn, "Done."), model: "faux-1", thinking: "off" } });
  const subagent = await pi.as(ann, async (ctx) => {
    const { feed, agent } = await openSession(ctx as Ctx, chat);
    await withTicks(feed, "send")!.submit({ parts: ["Start."], whenBusy: "followUp", requestId: "start" as never }, ctx);
    const { rows } = await untilWatch(agent.settings, ({ rows }) => rows.some(({ name }) => name === "carpenter"), ctx as Ctx);
    return `${chat}.${rows.find(({ name }) => name === "carpenter")!.conversation}`;
  });
  await write(subagent, [input(1, "Use oak.")]);
  const rows = await outline(subagent);
  assert.deepEqual(said(rows), ["Build the shelf.", "Use oak."]);
  // The subagent's report may have come by now.
  assert.deepEqual(said(await outline(chat)).filter((words) => words !== "Shelf built."), ["Start."]);
});

it("goes on where a request stopped, and says so meanwhile", async () => {
  const chat = await chatNamed("Long");
  await write(chat, Array.from({ length: 50 }, (_, n) => turn(n)).flat());
  await letIn(chat);
  await assert.rejects(outline(chat, ann, -1), /still being read\. Open the outline again/);
  // Two phones at once read the same chat: no message twice, none left out.
  const both = await Promise.all([outline(chat), outline(chat, eve)]);
  for (const rows of both) assert.deepEqual([rows.length, said(rows)], [150, Array.from({ length: 50 }, (_, n) => `Prune row ${n}`)]);
});

it("lists the rest of a chat when one entry can't be read", async () => {
  const chat = await chatNamed("Odd");
  const [odd] = turn(1);
  await write(chat, [{ ...odd!, model: [{ ...odd!.model[0], timestamp: 1e20 }] }, ...turn(2)]);
  assert.deepEqual((await outline(chat)).map(({ kind, summary }) => [kind, summary]).slice(0, 2), [["custom", "This entry can't be listed."], ["user", "Prune row 2"]]);
});

it("lists a message with comments by what the person wrote, never by what the agent is told of them", async () => {
  const chat = await chatNamed("Comments");
  const [{ type, subject, label }, text] = commentParts([{ source: "file", path: "rows.txt", quote: "Row 1", note: "Prune it later" }], false);
  const commented = (n: number, words: string) => {
    const before = words && `${words}\n\n`;
    const mention = { type, subject, label, at: before.length, end: before.length + label.length + 1, blocks: 0, outcome: "expanded" };
    return input(n, `${before}@${label}${text}`, undefined, { mentions: [mention] });
  };
  await write(chat, [commented(1, "Look at this"), commented(2, "")]);
  assert.deepEqual(said(await outline(chat)), ["Look at this", "Prune it later"]);
});

it("ends a page before it is too heavy for the app's socket, and goes on from there", async () => {
  const chat = await chatNamed("Heavy");
  const file = "x".repeat(64 * 1024);
  const wrote = (n: number) => [input(n, `Write ${n}`), answer(n, { type: "toolCall", id: `write_${n}`, name: "write", arguments: { path: "rows.txt", content: file } })];
  for (let n = 0; n < 125; n += 25) await write(chat, Array.from({ length: 25 }, (_, k) => wrote(n + k)).flat());
  await write(chat, [input(200, "y".repeat(5 * 1024 * 1024)), input(201, "Done")]);
  const ids = (await outline(chat)).map(({ id }) => id);
  const first = Number(ids[0]);
  const all = Array.from({ length: 252 }, (_, n) => first + n);
  await chatting(chat, async ({ frames, ask }) => {
    await ask({ type: "attach", previewBytes: 100 });
    for (const type of ["older", "newer"] as const) {
      const found: number[] = [];
      const weights: number[] = [];
      for (let more = true; more; ) {
        const from = type === "older" ? (found[0] ?? first + 252) : (found.at(-1) ?? first);
        assert.equal((await ask({ type, [type === "older" ? "beforeEntryId" : "afterEntryId"]: from, limit: 500 })).success, true);
        const page = frames.findLast((frame) => frame.type === type) as { entries: Entry[]; hasOlder?: boolean; hasNewer?: boolean };
        const got = page.entries.map(({ id }) => id).filter((id) => id >= first && id < first + 252);
        assert.ok(page.entries.length > 0);
        weights.push(page.entries.length === 1 ? 0 : JSON.stringify(page).length);
        if (type === "older") found.unshift(...got);
        else found.push(...got);
        more = (type === "older" ? page.hasOlder : page.hasNewer) === true;
      }
      assert.deepEqual(found, type === "older" ? all : all.slice(1));
      assert.ok(weights.length > 2 && Math.max(...weights) < 4.1 * 1024 * 1024, String(weights));
    }
  });
});

it("shows it to nobody who may not read the chat, also once it was read", async () => {
  const [chat, secret] = [await chatNamed("Bench"), await place("Safe", await place("Office", GLOBAL), SessionWorkspace.name, {})];
  await write(chat, turn(1));
  await write(secret, turn(2));
  assert.equal((await outline(secret)).length, 3);
  await assert.rejects(outline(secret, eve), isGone);
  await assert.rejects(outline(shop), isGone);
  await letIn(chat);
  assert.equal((await outline(chat, eve)).length, 3);
  await pi.at(ann, shop, (held, ctx) => held.unsetRole({ party: { kind: "person", person: eve.person } }, ctx));
  await assert.rejects(outline(chat, eve), isGone);
});

it("gives pages of a chat from anywhere in it, both ways, as long as the app asks", async () => {
  const chat = await chatNamed("History");
  const long = "x".repeat(10_000);
  await write(chat, Array.from({ length: 160 }, (_, n) => turn(n, long)).flat());
  const first = Number((await outline(chat))[0]!.id);
  await chatting(chat, async ({ frames, ask }) => {
    const page = async (frame: JsonRecord) => {
      const result = await ask(frame);
      assert.equal(result.success, true, String(result.error));
      return frames.findLast(({ type }) => type === frame.type) as { entries: (Entry & { toolResult?: { outputTruncated?: boolean } })[]; hasOlder?: boolean; hasNewer?: boolean };
    };
    const ids = ({ entries }: { entries: readonly Entry[] }) => entries.map(({ id }) => id);
    // A page somebody scrolls to, and any page for an app that takes no previews, has whole outputs, and so fewer entries.
    for (const [attach, limit] of [[{}, { limit: 500 }], [{ previewBytes: 100 }, {}]]) {
      await ask({ type: "attach", ...attach });
      const whole = await page({ type: "older", beforeEntryId: first + 640, ...limit });
      assert.deepEqual([whole.entries.length, whole.hasOlder, whole.entries.some(({ toolResult }) => toolResult?.outputTruncated)], [100, true, false]);
      assert.ok(JSON.stringify(whole).includes(long));
    }

    const cut = await page({ type: "older", beforeEntryId: first + 640, limit: 500 });
    assert.deepEqual([cut.entries.length, cut.entries[0]!.id, cut.hasOlder], [500, first + 140, true]);
    assert.ok(cut.entries.filter(({ toolResult }) => toolResult).every(({ toolResult }) => toolResult!.outputTruncated));
    assert.ok(!JSON.stringify(cut).includes(long));

    // The chat's start, then on towards its newest without a gap.
    const start = await page({ type: "older", beforeEntryId: first + 10, limit: 500 });
    assert.deepEqual([ids(start).slice(-10), start.hasOlder], [Array.from({ length: 10 }, (_, n) => first + n), false]);
    const next = await page({ type: "newer", afterEntryId: first + 9, limit: 500 });
    assert.deepEqual([ids(next), next.hasNewer], [Array.from({ length: 500 }, (_, n) => first + 10 + n), true]);
    const last = await page({ type: "newer", afterEntryId: first + 509, limit: 500 });
    assert.deepEqual([ids(last).slice(0, 130), last.hasNewer], [Array.from({ length: 130 }, (_, n) => first + 510 + n), false]);
    for (const wrong of [{}, { afterEntryId: "1" }, { afterEntryId: 5, limit: 0 }]) assert.equal((await ask({ type: "newer", ...wrong })).success, false);
  });
});

it("serves it to a paired phone, until its sign-in ends", async () => {
  const chat = await chatNamed("On the phone");
  await write(chat, Array.from({ length: 20 }, (_, n) => turn(n + 1)).flat());
  const free = createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => free.once("listening", resolve));
  const { port } = free.address() as AddressInfo;
  await new Promise((resolve) => free.close(resolve));
  writeFileSync(join(pi.server.dataDir, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port }), { mode: 0o600 });
  await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  let invite: string | undefined;
  for (const end = Date.now() + 10_000; !invite && Date.now() < end; await wait(20)) invite = ((await command?.run(context).catch(() => undefined)) as { url: string } | undefined)?.url;
  const { signedPayload } = JSON.parse(Buffer.from(new URL(invite!).searchParams.get("invite") ?? "", "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
  const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  const call = async (method: string, path: string, { token, body }: { token?: string; body?: object } = {}) => {
    const answered = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}`, {
      method,
      headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
      ...(body ? { body: JSON.stringify(body) } : {}),
    });
    return { status: answered.status, coding: answered.headers.get("content-encoding"), json: (await answered.json().catch(() => undefined)) as any };
  };
  const { accessToken: token, deviceId } = (await call("POST", "/pair", { body: { pairingToken, deviceName: "Ann's iPhone", devicePublicKey: { kty, crv, x, y } } })).json;

  const { capabilities } = (await call("GET", "/server/info", { token })).json;
  assert.deepEqual([capabilities.surfaces.sessionOutline, capabilities.sessionCommands.commands.includes("newer")], [true, true]);
  const path = `/workspaces/${shop}/sessions/${chat}/trace-outline`;
  const { status, coding, json } = await call("GET", path, { token });
  // Every field the app's decoder needs.
  assert.deepEqual([status, json.session.id, json.outline.itemCount, json.outline.sourceCount, json.outline.jsonlBytes, typeof json.outline.traceVersion], [200, chat, 60, 1, 0, "string"]);
  assert.notEqual(coding, null);
  const { id, ...row } = json.outline.entries[0];
  assert.deepEqual([typeof id, row], ["string", { kind: "user", summary: "Prune row 1", timestamp: new Date(at(1)).toISOString(), isMessage: true, isTool: false, passesAllFilter: true, isForkable: true }]);
  assert.equal((await call("GET", `/workspaces/${shop}/sessions/none/trace-outline`, { token })).status, 404);
  assert.equal((await call("GET", path)).status, 401);

  await pi.server.host.root(async (ctx) => {
    const signIns = await ctx.get(SignIns, {});
    const { items } = await signIns.rows.ofIdentity.page({ provider: "oppi.mobile", subject: deviceId }, 1, ctx);
    await signIns.revoke({ person: ann.person, signIn: items[0]!.signIn }, ctx);
  }, context);
  assert.equal((await call("GET", path, { token })).status, 401);
});
