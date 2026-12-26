// The review comments of a chat, from a paired phone and from Pi Roam's own Changes pane at once: one store, `Vcs`. The
// pane is its calls as the page makes them, the agent its session's worker.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, idOf, ThingsList, until as untilWatch, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { AgentKind, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, person, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { Vcs } from "@earendil-works/pi-roam/v1/vcs";
import { changeReview } from "../phone/review.ts";
import { openSession } from "../phone/session.ts";
import { ALLOWED, GLOBAL, phonePort, type Roam, roam } from "./roam.ts";

const dir = realpathSync(mkdtempSync(join(tmpdir(), "or-")));
const garden = join(dir, "garden");
const git = (...args: string[]) => execFileSync("git", ["-c", "user.name=Ann", "-c", "user.email=ann@example.test", "-c", "commit.gpgSign=false", ...args], { cwd: garden, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
const until = async <T>(what: string, is: () => T | Promise<T>): Promise<Exclude<T, false | null | undefined>> => {
  for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
    const found = await is();
    if (found) return found as Exclude<T, false | null | undefined>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};

const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
let pi: Roam;
let ann: PagePerson;
let gate = 0;
let token = "";
let place = "";
let chat = "";
let planted = "";
/** The comments the phone's open chat was told last. */
let told: any[] | undefined;
let socket: WebSocket;

const call = async (path: string, body?: object) => {
  const answer = await fetch(`http://127.0.0.1:${gate}${path}`, { method: body ? "POST" : "GET", headers: { "content-type": "application/json", authorization: `Bearer ${token}` }, ...(body ? { body: JSON.stringify(body) } : {}) });
  return { status: answer.status, json: (await answer.json()) as any };
};
const change = (action: string, more: object = {}) => call(`/sessions/${chat}/review`, { action, ...more });
const agent = () => ({ kind: "worker", session: chat }) as never;
/** `work` on the review as `who` has it on Pi Roam's page, or as the agent's tools have it. */
const pane = <T>(who: PagePerson, work: (review: any, ctx: Ctx) => Promise<T>) => pi.as(who, async (ctx) => work(await ctx.get(Vcs, { session: chat as never }), ctx as Ctx));
const inPane = () => pane(ann, (review, ctx) => review.list({}, ctx)) as Promise<any[]>;
const heard = async (what: string, is: (comments: any[]) => unknown): Promise<any[]> => ((await until(what, () => told && is(told) && [told])) as any[][])[0]!;

before(async () => {
  mkdirSync(garden);
  git("init", "-q", "-b", "main");
  writeFileSync(join(garden, "beds.md"), "# Beds\n\nbeans\npeas\n");
  git("add", "beds.md");
  git("commit", "-qm", "Plant the beds");
  planted = git("rev-parse", "HEAD");
  writeFileSync(join(garden, "beds.md"), "# Beds\n\nbeans\ncarrots\nleeks\n");

  pi = await roam(TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);
  gate = await phonePort(pi.server);
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await until("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
  const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  ({ accessToken: token } = (await call("/pair", { pairingToken, deviceName: "Phone", devicePublicKey: { kty, crv, x, y } })).json);

  place = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Garden", input: { folder: garden } }, ctx))).workspace;
  await testModelProvider(pi.server, { workspace: place as never, by: ann as never, script: Array(6).fill("Yes.") }, context);
  chat = (await pi.at(ann, place, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Beds", input: {} }, ctx))).workspace;
  socket = new WebSocket(`ws://127.0.0.1:${gate}/workspaces/${place}/sessions/${chat}/stream`, { headers: { authorization: `Bearer ${token}` } } as never);
  socket.onmessage = ({ data }) => {
    const frame = JSON.parse(String(data));
    if (frame.type === "review_comments") told = frame.comments;
  };
  await until("the comments of an open chat", () => told);
});
after(async () => {
  socket.close();
  await pi.close();
  rmSync(dir, { recursive: true, force: true });
  assert.deepEqual(pi.errors(), []);
});

it("keeps a comment made on the phone where the pane has it, on what the diff showed", async () => {
  assert.deepEqual((await call("/server/info")).json.capabilities.reviewComments, { version: 1 });
  assert.deepEqual(told, []);
  const { status, json } = await change("comment", { path: "beds.md", side: "new", line: 4, quote: ["carrots", "leeks"], body: "Too close together" });
  assert.equal(status, 200, JSON.stringify(json));
  await change("comment", { path: "beds.md", side: "old", line: 4, quote: ["peas"], body: "Why no peas?" });
  await change("comment", { path: "beds.md", side: "new", line: 3, quote: ["beans"], commit: planted.slice(0, 7), body: "Good" });
  assert.deepEqual(
    (await inPane()).map(({ anchor: { machine: _machine, ...anchor }, body, state }) => ({ ...anchor, body, state })),
    [
      { root: garden, path: "beds.md", side: "new", line: 4, endLine: 5, quote: ["carrots", "leeks"], range: { from: "working", to: "working" }, body: "Too close together", state: "draft" },
      { root: garden, path: "beds.md", side: "old", line: 4, endLine: 4, quote: ["peas"], range: { from: "working", to: "working" }, body: "Why no peas?", state: "draft" },
      { root: garden, path: "beds.md", side: "new", line: 3, endLine: 3, quote: ["beans"], range: { from: planted, to: planted }, body: "Good", state: "draft" },
    ],
  );
  const [first] = await heard("all three", (comments) => comments.length === 3);
  const { id: _id, at: _at, ...shown } = first;
  assert.deepEqual(shown, { path: "beds.md", side: "new", line: 4, endLine: 5, quote: ["carrots", "leeks"], body: "Too close together", author: "person", name: ann.name, mine: true, state: "draft" });
});

it("edits and removes, and tells the phone at once what the pane does", async () => {
  const [first, second, third] = told!;
  await change("edit", { comment: first.id, body: "Plant them further apart" });
  assert.equal((await change("remove", { comment: third.id })).json.comments.length, 2);
  assert.deepEqual((await inPane()).map(({ body }) => body), ["Plant them further apart", "Why no peas?"]);
  await pane(ann, (review, ctx) => review.edit({ comment: second.id, body: "Where are the peas?" }, ctx));
  await heard("the pane's edit", (comments) => comments[1]?.body === "Where are the peas?");
});

/** A chat's worker that still starts is asked again, as its person would. */
const sending = (requestId: string, sharing: object) =>
  until("the sending", async () => {
    const answer = await change("send", { requestId, sharing });
    return !/Try again/.test(answer.json.error ?? "") && answer;
  }) as ReturnType<typeof change>;

it("says in plain words that a comment or a line is too long", async () => {
  const at = { path: "beds.md", side: "new", line: 4, quote: ["carrots"] };
  assert.equal((await change("comment", { ...at, body: "a".repeat(8001) })).json.error, "This comment is too long. It can have 8,000 characters at most.");
  assert.equal((await change("comment", { ...at, quote: ["a".repeat(4001)], body: "Long" })).json.error, "A line of more than 4,000 characters can't have a comment.");
  assert.equal((await inPane()).length, 2);
});

it("sends only to a model the phone allowed, all drafts as one message, and brings the answer back", async () => {
  const refused = await sending("one", { providers: [] });
  assert.deepEqual([refused.status, refused.json.code], [409, "ai_sharing_required"], JSON.stringify(refused.json));
  assert.equal((await change("send", { requestId: "one" })).json.error, "Please update Oppi to use it with Pi Roam.");
  assert.deepEqual((await inPane()).map(({ state }) => state), ["draft", "draft"]);

  const sent = await sending("one", ALLOWED);
  assert.deepEqual([sent.status, sent.json.comments.map(({ state }: any) => state)], [200, ["open", "open"]], JSON.stringify(sent.json));
  assert.equal((await sending("two", ALLOWED)).json.error, "No drafts to send.");

  const [first] = told!;
  await pane(agent(), (review, ctx) => review.reply({ comment: first.id, body: "Moved them" }, ctx));
  await pane(agent(), (review, ctx) => review.resolve({ comment: first.id, resolved: true }, ctx));
  const all = await heard("the agent's answer", (comments) => comments[0]?.state === "resolved" && comments.length === 3);
  const { thread, author, mine, state, line } = all[2];
  assert.deepEqual([thread, author, mine, state, line], [first.id, "agent", false, "resolved", 4]);

  await change("resolve", { comment: first.id, resolved: false });
  await change("reply", { comment: first.id, body: "Thanks" });
  assert.deepEqual((await inPane()).map(({ state }) => state), ["open", "open", "open", "draft"]);
});

it("makes one message of a send that comes twice", async () => {
  const messages = () => pi.as(ann, async (ctx) => {
    const { feed } = await openSession(ctx as Ctx, chat);
    const { items } = await withTicks(feed, "read")!.entries({ limit: 100 }, ctx);
    return (items as any[]).filter(({ kind, model }) => kind !== "pi.agent" && JSON.stringify(model ?? "").includes("Once only")).length;
  });
  const [first] = told!;
  await change("reply", { comment: first.id, body: "Once only" });
  // The first gets no answer, as on a line that breaks.
  const twice = await Promise.all([change("send", { requestId: "again", sharing: ALLOWED }), change("send", { requestId: "again", sharing: ALLOWED })]);
  assert.ok(twice.some(({ status }) => status === 200), JSON.stringify(twice.map(({ json }) => json.error)));
  await until("the message", async () => (await messages()) > 0);
  await wait(300);
  assert.equal(await messages(), 1);
});

it("leaves the rights to Vcs, and marks comments of another repository", async () => {
  const [first] = told!;
  const bob = await person(pi.server, { name: "Bob", in: [chat as never], role: "participant" }, context);
  const eve = await person(pi.server, { name: "Eve", in: [], role: "viewer" }, context);
  const as = (who: PagePerson, body: object) =>
    pi.as(who, (ctx) => changeReview({ params: { session: chat }, json: async () => body } as never, ctx as Ctx, (work) => pi.server.host.root((root) => work(root as Ctx), context) as never, { home: pi.server.home, dataDir: pi.server.dataDir }));
  await assert.rejects(as(bob, { action: "edit", comment: first.id, body: "Mine now" }), { message: "Only a comment's author changes it." });
  const { comments } = (await as(bob, { action: "reply", comment: first.id, body: "I agree" })) as any;
  assert.deepEqual(comments.filter(({ mine }: any) => mine).map(({ name, body }: any) => [name, body]), [["Bob", "I agree"]]);
  await assert.rejects(as(eve, { action: "reply", comment: first.id, body: "Me too" }));

  const other = join(dir, "orchard");
  mkdirSync(other);
  await pi.as(ann, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: chat as never, kind: AgentKind.name, from: "" });
    const held = await ctx.get(AgentKind.contract, { workspace: chat as never, thing: idOf(AgentKind, (await untilWatch(list, ({ rows }) => rows.length > 0, ctx)).rows[0]!)! });
    const now = await untilWatch(held.location, (at) => at !== null, ctx);
    await withTicks(held, "configure")!.moveLocation({ location: { machine: now!.machine, folder: other } }, ctx);
  });
  assert.ok((await change("resolve", { comment: first.id })).json.comments.every(({ elsewhere }: any) => elsewhere));
});

it("is not offered while Pi Roam's version control is off", async () => {
  const { plugins } = (await pi.server.host.registry(ServerRuntime, context)).value;
  assert.equal((await plugins.change({ kind: "switch", request: { plugins: ["pi.vcs" as never], on: false } }, context)).kind, "delivered");
  await until("the switch", async () => (await call("/server/info")).json.capabilities.reviewComments === undefined);
  assert.equal((await change("reply", { comment: "a", body: "b" })).status, 404);
});
