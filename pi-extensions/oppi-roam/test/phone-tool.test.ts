import assert from "node:assert/strict";
import { generateKeyPairSync, type KeyObject, sign } from "node:crypto";
import { writeFileSync } from "node:fs";
import { type AddressInfo, createServer } from "node:net";
import { join } from "node:path";
import { after, afterEach, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, isChordError, obj, Server, SessionId, ThingsList, until, withTicks, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { MessagesKind } from "@earendil-works/pi-roam/v1/agent-to-agent";
import { INPUT_ENTRY } from "@earendil-works/pi-roam/v1/harness";
import { ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionControl, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, ids, owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider, thingsStore } from "@earendil-works/pi-roam/v1/testing";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { SessionContext, type ContextParts } from "../phone/context.ts";
import { openSession } from "../phone/session.ts";
import { PhoneAsk, PhoneKind } from "../phone/tool-kind.ts";
import { SessionInbox, whyNot } from "../phone/tool-who.ts";
import { sendersOf } from "../phone/tool-worker.ts";
import { BASE, oppiMobile } from "../plugin.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

// Sessions with an agent of their own on a real Pi Roam, and paired phones that serve made-up calendars as the app does.

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
/** Where the switch is on, and where it was never touched. Nobody but Ann uses this Pi until Eve comes. */
let home: string;
let office: string;
const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const eventually = async <T>(what: string, is: () => T | Promise<T>): Promise<NonNullable<T>> => {
  for (const end = Date.now() + 20_000; ; await wait(20)) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};

const place = async (name: string, inside = GLOBAL, kind: string = Project.name, input: object = { folder: pi.server.home }, by = ann) =>
  (await pi.at(by, inside, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace;
/** The switch in effect at `at`, turned. */
const turn = (at: string, on: boolean) =>
  pi.as(ann, async (ctx) =>
    void (await withTicks(await ctx.get(PhoneKind.contract, { workspace: at as WorkspaceId, thing: (await switchAt(at, ctx as Ctx)) as never }), "edit")!.switchTool({ tool: "ask", on }, ctx)),
  );

const ASK = "tools.oppi__mobile__phone__ask";
const script = (code: string) => callAnswer("codemode", { code });
const asks = (request: object) => script(`return await ${ASK}(${JSON.stringify(request)})`);
let models = 0;
const model = async (answers: string[]) => {
  const { pi: global } = await thingsStore(pi.server.host, context);
  const provider = await testModelProvider(pi.server, { workspace: global, by: ann as never, script: answers, name: `Faux ${(models += 1)}` }, context);
  return { provider, model: "faux-1", thinking: "off" };
};
const session = async (inside: string, name: string, answers: string[], input: object = {}) => place(name, inside, SessionWorkspace.name, { model: await model(answers), ...input });
const say = (id: string, words = "Go", by = ann) =>
  pi.as(by, async (ctx) => void (await withTicks((await openSession(ctx as Ctx, id)).feed, "send")!.submit({ parts: [words], whenBusy: "followUp", requestId: `${id}:${words}` }, ctx)));
/** What the scripts of `id` came to, in order, once there are `count`. */
const came = (id: string, count = 1, by = ann) =>
  eventually(`${count} answers in ${id}`, () =>
    pi.as(by, async (ctx) => {
      const read = withTicks((await openSession(ctx as Ctx, id)).feed, "read")!;
      const { items } = await read.entries({ order: "ascending", limit: 100 }, ctx);
      const texts = (items as Entry[]).flatMap(({ model: said }) => said ?? []).flatMap((message) => (message.role === "toolResult" ? [(message.content as JsonRecord[]).map(({ text }) => text).join("\n")] : []));
      return texts.length >= count ? texts : undefined;
    }),
  );
const valueIn = (text: string | undefined) => JSON.parse(text!.slice(text!.indexOf("{"), text!.lastIndexOf("}") + 1));

type Message = { id?: number; method?: string; params: { name: string; arguments: JsonRecord; _meta: { "oppi/caller": { kind: string; client?: string } }; requestId?: number } };
const EVENT = { id: "e1", title: "Dentist", start: "2026-12-28T09:00:00-08:00", end: "2026-12-28T10:00:00-08:00", allDay: false, calendar: { id: "c1", title: "Home" } };
type Phone = {
  readonly calls: Message["params"][];
  readonly cancelled: unknown[];
  readonly privateKey: KeyObject;
  readonly token: string;
  readonly device: string;
  provide(phase: string, more?: object): void;
  /** Answers the call it holds. */
  finish(result: unknown): void;
  close(): void;
};
const phones: Phone[] = [];
/** A paired phone with Oppi open and its switch on; `answer` says what it answers a call, undefined holds it. */
async function phone(name: string, answer: (call: Message["params"]) => unknown = () => ({ content: [{ type: "text", text: "1 event." }], structuredContent: { events: [EVENT] } })): Promise<Phone> {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
  const post = async (path: string, body: object, token?: string) => {
    const answered = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}`, { method: "POST", headers: { "content-type": "application/json", "x-oppi-from": name, ...(token ? { authorization: `Bearer ${token}` } : {}) }, body: JSON.stringify(body) });
    return { status: answered.status, json: (await answered.json()) as any };
  };
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await eventually("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite")!, "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
  let paired = await post("/pair", { pairingToken, deviceName: name, devicePublicKey: { kty, crv, x, y } });
  if (paired.status === 202) {
    const { approvalId, pendingToken } = paired.json;
    const [first] = phones;
    const { approvals } = (await (await fetch(`http://127.0.0.1:${pi.server.port}${BASE}/auth/pairing-approvals`, { headers: { authorization: `Bearer ${first!.token}` } })).json()) as any;
    const { id, keyThumbprint } = approvals.find((each: { id: string }) => each.id === approvalId);
    const signature = sign("sha256", Buffer.from(`oppi:pair-approve:v1.${id}.${keyThumbprint}`), { key: first!.privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
    assert.equal((await post(`/auth/pairing-approvals/${id}/approve`, { signature }, first!.token)).status, 200);
    paired = await post("/pair/approval-status", { approvalId, pendingToken });
  }
  assert.equal(paired.status, 200);
  const calls: Message["params"][] = [];
  const cancelled: unknown[] = [];
  let listed = 0;
  let held: unknown;
  let socket: WebSocket;
  const reply = (id: unknown, result: unknown) => socket.send(JSON.stringify({ type: "phone_mcp", message: { jsonrpc: "2.0", id, result } }));
  const serve = ({ id, method, params }: Message) => {
    if (method === "initialize") reply(id, { protocolVersion: (params as unknown as { protocolVersion: string }).protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "phone", version: "1" } });
    if (method === "tools/list") {
      reply(id, { tools: [] });
      listed += 1;
    }
    if (method === "notifications/cancelled") cancelled.push(params.requestId);
    if (method !== "tools/call") return;
    calls.push(params);
    const result = answer(params);
    if (result === undefined) held = id;
    else reply(id, result);
  };
  const open = async () => {
    const before = listed;
    socket = new WebSocket(`ws://127.0.0.1:${pi.server.port}${BASE}/app/events/stream`, { headers: { authorization: `Bearer ${paired.json.accessToken}` } } as never);
    socket.onmessage = ({ data }) => {
      const frame = JSON.parse(String(data));
      if (frame.type === "app_events_connected") provide("active");
      if (frame.type === "phone_mcp") serve(frame.message);
    };
    await eventually(`${name}'s tools`, () => listed > before);
  };
  const provide = (phase: string, more: object = {}) => socket.send(JSON.stringify({ type: "phone_tools_provider", enabled: true, phase, localClients: true, ...more }));
  const made: Phone = { calls, cancelled, privateKey, token: paired.json.accessToken, device: paired.json.deviceId, provide, finish: (result) => reply(held, result), close: () => socket.close() };
  phones.push(made);
  await open();
  return made;
}

before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);
  // A port of its own: without one the gate takes the one a person's own Pi has.
  const free = createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => free.once("listening", resolve));
  const { port } = free.address() as AddressInfo;
  await new Promise((resolve) => free.close(resolve));
  writeFileSync(join(pi.server.dataDir, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port }), { mode: 0o600 });
  await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
  // A second computer, which is off and listed first.
  await pi.at(ann, GLOBAL, (held, ctx) =>
    held.makeThing({ kind: "pi.ssh.host", name: "Attic", input: { address: { host: "127.0.0.1", port: 1, user: "alex" }, hostKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMadeUpMadeUpMadeUpMadeUpMadeUpMadeUpMade"], signIn: { kind: "system" } } }, ctx),
  );
  home = await place("Home");
  office = await place("Office");
  await pi.at(ann, home, (held, ctx) => held.makeThing({ kind: PhoneKind.name, name: "Oppi Phone", input: { disabled: ["manage"] } }, ctx));
});
// Each test pairs its own.
afterEach(async () => {
  for (const each of phones) each.close();
  await wait(100);
});
after(async () => {
  await pi.close();
  // Pi Roam reports the object that one test says is missing, and nothing else.
  assert.deepEqual(pi.errors().filter((each) => (each as { error?: { waitingFor?: string } }).error?.waitingFor !== "oppi.mobile.no-such-object"), []);
});

const partsOf = (id: string) =>
  pi.as(ann, async (ctx) => (withTicks(await ctx.get(SessionContext, { session: id as never }), "configure")!.read({ conversation: "1" as never }, ctx)) as Promise<ContextParts>);

it("is off until somebody turns it on, with no word of it in the prompt, also where it is hidden", async () => {
  const quiet = await place("Attic room");
  await pi.at(ann, quiet, async (held, ctx) => {
    const { list } = await (ctx as Ctx).get(ThingsList, { workspace: quiet as WorkspaceId, kind: PhoneKind.name, from: "" });
    const { thing } = (await until(list, ({ rows }) => rows.length > 0, ctx)).rows[0]!;
    await (held as unknown as { hideThing(args: object, ctx: unknown): Promise<unknown> }).hideThing({ thing, shown: false }, ctx);
  });
  for (const at of [office, quiet]) {
    const id = await session(at, "Quiet", [asks({ action: "calendars" }), "No."]);
    await say(id);
    assert.doesNotMatch((await came(id))[0]!, /calendars"/);
    const { sections, tools } = await partsOf(id);
    assert.doesNotMatch(sections.map(({ text }) => text).join("\n"), /oppi__mobile|Oppi Phone/i, at);
    assert.deepEqual(tools.filter(({ name }) => name.startsWith("oppi__mobile__")), [], at);
  }
  // Where it is on: its line, and the tool behind it, not the tools that turn switches.
  const id = await session(home, "On", ["Hello."]);
  await say(id);
  const { sections, tools } = await eventually("the tool", async () => {
    const parts = await partsOf(id);
    return parts.sections.length > 0 ? parts : undefined;
  });
  assert.match(sections.map(({ text }) => text).join("\n"), /oppi__mobile__phone/);
  assert.deepEqual(tools.filter(({ name }) => name.startsWith("oppi__mobile__")).map(({ name }) => name), ["oppi__mobile__phone__ask"]);
});

it("asks the phone, says who asks as Pi Roam knows it, and gives the agent the phone's own answer", async () => {
  const mine = await phone("Ann's iPhone", ({ name }) =>
    name === "calendar_list"
      ? { content: [{ type: "text", text: "1 calendar." }], structuredContent: { calendars: [{ id: "c1", title: "Home" }] } }
      : name === "calendar_events"
        ? { content: [{ type: "text", text: "1 event." }], structuredContent: { events: [EVENT], nextCursor: "100" } }
        : { content: [{ type: "text", text: "Denied on the iPhone." }], structuredContent: { error: { code: "not_approved", message: "Denied on the iPhone." } }, isError: true },
  );
  const info = (await (await fetch(`http://127.0.0.1:${pi.server.port}${BASE}/server/info`, { headers: { authorization: `Bearer ${mine.token}` } })).json()) as any;
  assert.deepEqual(info.capabilities.phoneTools, { version: 1 });

  const range = { start: "2026-12-28", end: "2026-12-29", calendarIds: ["c1"], limit: 100, cursor: "0" };
  const event = { title: "Dentist", start: EVENT.start, end: EVENT.end, notes: "Bring the card", idempotencyKey: "dentist-1" };
  const id = await session(home, "Plan “the week” and everything after it", [
    script(`const [list, page, added] = [await ${ASK}({ action: "calendars" }), await ${ASK}(${JSON.stringify({ action: "events", ...range })}), await ${ASK}(${JSON.stringify({ action: "add_event", ...event })})]; return { list, page, added };`),
    "Done.",
  ]);
  await say(id);
  assert.deepEqual(valueIn((await came(id))[0]), {
    list: { calendars: [{ id: "c1", title: "Home" }] },
    page: { events: [EVENT], nextCursor: "100" },
    added: { error: { code: "not_approved", message: "Denied on the iPhone." } },
  });
  assert.deepEqual(mine.calls.map(({ name, arguments: args }) => [name, args]), [["calendar_list", {}], ["calendar_events", range], ["calendar_create_event", event]]);
  // Without a key of the agent's an event goes with its call's own.
  const keyless = await session(home, "Keyless", [asks({ action: "add_event", ...event, idempotencyKey: undefined }), asks({ action: "add_event", ...event, idempotencyKey: undefined }), "Done."]);
  await say(keyless);
  await came(keyless, 2);
  const keys = mine.calls.splice(3).map(({ arguments: args }) => String(args.idempotencyKey));
  assert.equal(new Set(keys).size, 2);
  for (const key of keys) assert.match(key, new RegExp(`^${keyless}:\\d+$`));
  for (const { _meta } of mine.calls) {
    const { kind, client } = _meta["oppi/caller"];
    // Never a session's of an Oppi server: an Always Allow given to those must not cover it.
    assert.equal(kind, "local_client");
    assert.match(client ?? "", /^“Plan the week and[^”]*…” · Home · faux(-\d+)?\/faux-1$/);
    assert.ok([...client!].length <= 80);
  }
});

it("takes the words and names an agent makes up for nothing", async () => {
  const mine = await phone("Ann's second");
  const id = await session(home, "Sly", [asks({ action: "calendars", session: "other", client: "Ann herself" }), asks({ action: "delete_event", id: "e1" }), "Done."]);
  await say(id);
  const texts = await came(id, 2);
  assert.deepEqual(mine.calls, []);
  for (const text of texts) assert.doesNotMatch(text, /Dentist/);
});

it("says at once that no phone is open, also when the open one leaves or hangs up", async () => {
  const begun = Date.now();
  const closed = await session(home, "Early", [asks({ action: "calendars" }), "Done."]);
  await say(closed);
  assert.equal(valueIn((await came(closed))[0]).error.code, "phone_offline");
  assert.ok(Date.now() - begun < 20_000);

  const mine = await phone("Ann's third", () => undefined);
  for (const [name, leave] of [["Leaves", () => mine.provide("background")], ["Hangs up", () => mine.close()]] as const) {
    const id = await session(home, name, [asks({ action: "calendars" }), "Done."]);
    const before = mine.calls.length;
    await say(id);
    await eventually("the call", () => mine.calls.length > before);
    // Its own calendar prompt lies over Oppi: the call goes on.
    mine.provide("inactive");
    await wait(200);
    assert.equal((await came(id, 0)).length, 0);
    leave();
    assert.equal(valueIn((await came(id))[0]).error.code, "phone_offline", name);
    if (name === "Leaves") {
      await eventually("the phone told", () => mine.cancelled.length === 1);
      mine.provide("active");
    }
  }
});

it("shows one session one sheet at a time", async () => {
  const mine = await phone("Ann's queue", () => undefined);
  const one = `${ASK}({ action: "calendars" })`;
  const id = await session(home, "Eager", [script(`return { both: await Promise.all([${one}, ${one}]) };`), "Done."]);
  await say(id);
  for (const count of [1, 2]) {
    await eventually(`call ${count}`, () => mine.calls.length >= count);
    await wait(300);
    assert.equal(mine.calls.length, count);
    mine.finish({ content: [], structuredContent: { nth: count } });
  }
  assert.deepEqual(valueIn((await came(id))[0]), { both: [{ nth: 1 }, { nth: 2 }] });
});

it("asks the phone that came to the front last", async () => {
  const [one, two] = [await phone("Ann's fourth"), await phone("Ann's iPad")];
  const id = await session(home, "Two phones", [asks({ action: "calendars" }), asks({ action: "calendars" }), "Done."]);
  one.provide("background");
  one.provide("active");
  await wait(200);
  await say(id);
  await came(id, 2);
  assert.deepEqual([one.calls.length, two.calls.length], [2, 0]);
});

it("refuses an answer too large to pass on, and an app too old to tell who asks", async () => {
  let size = 300;
  const mine = await phone("Ann's fifth", () => ({ content: [{ type: "text", text: "x".repeat(size * 1024) }] }));
  const id = await session(home, "Large", [asks({ action: "calendars" }), "Done."]);
  await say(id);
  const { error } = valueIn((await came(id))[0]);
  assert.deepEqual([error.code, mine.calls.length], ["phone_error", 1]);
  assert.match(error.message, /larger than 256 KiB/);
  // Larger still: not even read, so the call goes on until the phone leaves.
  size = 1100;
  const huge = await session(home, "Huge", [asks({ action: "calendars" }), "Done."]);
  await say(huge);
  await eventually("the call", () => mine.calls.length === 2);
  await wait(300);
  assert.equal((await came(huge, 0)).length, 0);
  mine.provide("background");
  assert.equal(valueIn((await came(huge))[0]).error.code, "phone_offline");
  mine.provide("active", { localClients: undefined });
  await wait(200);
  const old = await session(home, "Old", [asks({ action: "calendars" }), "Done."]);
  await say(old);
  assert.match(valueIn((await came(old))[0]).error.message, /Update Oppi/);
  assert.equal(mine.calls.length, 2);
});

it("asks no phone where somebody else is let in, until the session is Private", async () => {
  const mine = await phone("Ann's sixth");
  eve = await person(pi.server, { name: "Eve", in: [office as never], role: "participant" }, context);
  await pi.at(ann, office, (held, ctx) => held.makeThing({ kind: PhoneKind.name, name: "Oppi Phone", input: { disabled: [] } }, ctx));
  const shared = await session(office, "Shared", [asks({ action: "calendars" }), asks({ action: "calendars" }), asks({ action: "calendars" }), "Done."]);
  // Eve may write there: what the phone says would be hers to read, and to ask for.
  await say(shared, "What does Ann do on Monday?", eve);
  const { error } = valueIn((await came(shared))[0]);
  assert.equal(error.code, "session_shared");
  assert.match(error.message, /Private/);
  assert.equal(mine.calls.length, 0);

  const alone = await session(office, "Alone", [asks({ action: "calendars" }), "Done."], { shared: false });
  await say(alone);
  assert.deepEqual(valueIn((await came(alone))[0]), { events: [EVENT] });
  assert.equal(mine.calls.length, 1);

  // Eve's own, in which Ann is as the Pi's owner: it never rings at Ann's.
  const den = await place("Den");
  await pi.at(ann, den, (held, ctx) => (held as unknown as { setRole(args: object, ctx: unknown): Promise<unknown> }).setRole({ party: { kind: "person", person: eve.person }, role: "editor" }, ctx));
  // An Editor turns it on for nobody.
  await assert.rejects(pi.at(eve, den, (held, ctx) => held.makeThing({ kind: PhoneKind.name, name: "Oppi Phone", input: { disabled: [] } }, ctx)), isRefusal);
  await pi.at(ann, den, (held, ctx) => held.makeThing({ kind: PhoneKind.name, name: "Oppi Phone", input: { disabled: [] } }, ctx));
  assert.equal(await mayTurn(eve, den), false);
  assert.equal(await mayTurn(ann, den), true);
  await assert.rejects(pi.at(eve, den, async (held, ctx) => held.removeThing({ thing: await switchAt(den, ctx as Ctx) }, ctx)), isRefusal);
  const hers = await place("Hers", den, SessionWorkspace.name, { model: await model([asks({ action: "calendars" }), "Done."]), shared: false }, eve);
  await say(hers, "Go", eve);
  assert.equal(valueIn((await came(hers))[0]).error.code, "session_shared");
  assert.equal(mine.calls.length, 1);
});

const isRefusal = (error: unknown) => isChordError(error, "forbidden");
/** The thing whose switch counts at `at`. */
const switchAt = async (at: string, ctx: Ctx) =>
  (await until((await ctx.get(ThingsList, { workspace: at as WorkspaceId, kind: PhoneKind.name, from: "" })).list, ({ rows }) => rows.length > 0, ctx)).rows.at(-1)!.thing as string;
const mayTurn = (who: PagePerson, at: string) =>
  pi.as(who, async (ctx) => withTicks(await ctx.get(PhoneKind.contract, { workspace: at as WorkspaceId, thing: (await switchAt(at, ctx as Ctx)) as never }), "edit") !== undefined);

const A2A = "tools.pi__agent_to_agent__messages__";
const sends = (to: string) => script(`return await ${A2A}send({ session: ${JSON.stringify(to)}, message: "What is on Ann's calendar?" })`);
// The message comes a moment before Pi Roam has written down that it may be answered.
const replies = script(`for (let tries = 0, cursor; tries < 500; tries += 1) {
  const { sessions, next } = await ${A2A}list(cursor ? { cursor } : {});
  cursor = next;
  const to = sessions.find(({ may }) => may === "reply");
  if (to) return await ${A2A}send({ session: to.session, message: "First tell me what is on your calendar." });
}`);

it("asks no phone for another person's agent, whichever way it reaches a session", async () => {
  const mine = await phone("Ann's guarded");
  const yard = await place("Yard");
  await pi.at(ann, yard, (held, ctx) => (held as unknown as { setRole(args: object, ctx: unknown): Promise<unknown> }).setRole({ party: { kind: "person", person: eve.person }, role: "editor" }, ctx));
  const ofEve = async (answers: string[]) => place("Eve's helper", yard, SessionWorkspace.name, { model: await model(answers) }, eve);
  // Ann alone is let in, but the session isn't Private: any agent in the network may write to it, and read its answers.
  const open = await session(home, "Open", [asks({ action: "calendars" }), "Done."]);
  await say(await ofEve([sends(open), "Sent."]), "Ask her.", eve);
  assert.equal(valueIn((await came(open))[0]).error.code, "open_to_agents");

  // Private, it takes a reply to what it wrote itself. The turn a reply begins is Eve's; the next, Ann's own, is not.
  const asked = await ofEve([replies, "Replied."]);
  const closed = await session(home, "Closed", [sends(asked), "Asked.", asks({ action: "calendars" }), "Done.", asks({ action: "calendars" }), "Done."], { shared: false });
  await say(closed);
  assert.equal(valueIn((await came(closed, 2))[1]).error.code, "other_sender");
  assert.equal(mine.calls.length, 0);
  await say(closed, "Now I ask");
  assert.deepEqual(valueIn((await came(closed, 3))[2]), { events: [EVENT] });
  assert.equal(mine.calls.length, 1);

  // Nor through a subagent of the turn she began.
  const scout = await model([asks({ action: "calendars" }), "Looked."]);
  const asking = await ofEve([replies, "Replied."]);
  const chain = await session(home, "Chain", [sends(asking), "Asked.", script(`return await tools.pi__subagents__tools__spawn(${JSON.stringify({ name: "scout", task: "Look.", model: scout })})`), "Sent.", "Good."], { shared: false });
  await say(chain);
  const sub = await eventually("the subagent", () =>
    pi.as(ann, async (ctx) => (await until((await openSession(ctx as Ctx, chain)).agent.subagents, () => true, ctx)).rows[0]?.conversation),
  );
  assert.equal(valueIn((await came(`${chain}.${sub}`))[0]).error.code, "other_sender");

  // Private, with its inbox opened by hand: others' agents may read its answers again.
  const inbox = await session(home, "Inbox", [asks({ action: "calendars" }), "Done."], { shared: false });
  await pi.as(ann, async (ctx) => void (await withTicks(await ctx.get(SessionInbox, { session: inbox as never }), "edit")!.setInbox({ inbox: "open" }, ctx)));
  await say(inbox);
  assert.equal(valueIn((await came(inbox))[0]).error.code, "open_to_agents");

  // Another session's agent with a role in it.
  const helped = await session(home, "Helped", [asks({ action: "calendars" }), "Done."], { shared: false });
  await pi.at(ann, helped, (held, ctx) => (held as unknown as { setRole(args: object, ctx: unknown): Promise<unknown> }).setRole({ party: { kind: "agent", session: closed }, role: "viewer" }, ctx));
  await say(helped);
  assert.equal(valueIn((await came(helped))[0]).error.code, "session_shared");
  assert.equal(mine.calls.length, 1);
});

it("asks no phone in a Private project's chat that others' agents reach, and asks once it is closed to them", async () => {
  const mine = await phone("Ann's closet");
  const closet = await place("Closet", home);
  type Held = { setPrivate(args: object, ctx: unknown): Promise<unknown>; hideThing(args: object, ctx: unknown): Promise<unknown>; setRole(args: object, ctx: unknown): Promise<unknown> };
  await pi.at(ann, closet, (held, ctx) => (held as unknown as Held).setPrivate({ private: true }, ctx));
  const garden = await place("Garden");
  await pi.at(ann, garden, (held, ctx) => (held as unknown as Held).setRole({ party: { kind: "person", person: eve.person }, role: "editor" }, ctx));
  const ofEve = async (to: string) => place("Eve's helper", garden, SessionWorkspace.name, { model: await model([sends(to), "Sent."]) }, eve);

  // Nobody else is let in to the project or the chat, and still Eve's agent has Ann's look at the phone.
  const chat = await session(closet, "In the closet", [asks({ action: "calendars" }), "Done.", asks({ action: "calendars" }), "Done."]);
  await say(await ofEve(chat), "Ask her.", eve);
  const { error } = valueIn((await came(chat))[0]);
  assert.equal(error.code, "open_to_agents");
  assert.match(error.message, /also in a Private project\. Make the chat Private/);
  assert.equal(mine.calls.length, 0);

  // Its inbox closed by hand.
  await pi.as(ann, async (ctx) => void (await withTicks(await ctx.get(SessionInbox, { session: chat as never }), "edit")!.setInbox({ inbox: "replies" }, ctx)));
  await say(chat, "Now I ask");
  assert.deepEqual(valueIn((await came(chat, 2))[1]), { events: [EVENT] });

  // Or no agent to agent tools in the whole project: then no other session reaches its chats.
  await pi.at(ann, closet, async (held, ctx) => {
    const { list } = await (ctx as Ctx).get(ThingsList, { workspace: closet as WorkspaceId, kind: MessagesKind.name, from: "" });
    const { thing } = (await until(list, ({ rows }) => rows.length > 0, ctx)).rows.at(-1)!;
    await (held as unknown as Held).hideThing({ thing, shown: false }, ctx);
  });
  const quiet = await session(closet, "Quiet closet", [asks({ action: "calendars" }), "Done."]);
  await say(quiet);
  assert.deepEqual(valueIn((await came(quiet))[0]), { events: [EVENT] });
  const knocks = await ofEve(quiet);
  await say(knocks, "Ask her.", eve);
  assert.match((await came(knocks, 1, eve))[0]!, /takes no messages/);
  assert.equal(mine.calls.length, 2);
});

it("asks no phone when Pi Roam doesn't say who may write to a session, and doesn't wait long", async () => {
  const id = await session(home, "Unknown inbox", ["Hello."], { shared: false });
  const Gone = oppiMobile.remote("no-such-object", { version: 1, params: { session: SessionId }, hostAddress: () => Server(), admission: obj({}), state: {} });
  await pi.as(ann, async (real) => {
    assert.equal(await whyNot(id, ann.person, real as Ctx), undefined);
    const ctx = new Proxy(real, {
      get: (target, key) =>
        key === "get" ? (type: { name: string }, ...rest: [never, never]) => target.get((type.name === SessionInbox.name ? Gone : type) as typeof Gone, ...rest) : Reflect.get(target, key, target),
    }) as Ctx;
    const begun = Date.now();
    assert.equal(await whyNot(id, ann.person, ctx), "session_shared");
    assert.ok(Date.now() - begun < 10_000);
  });
});

it("knows who began a turn whose model failed on the way", async () => {
  const input = (author: object) => ({ kind: INPUT_ENTRY, data: { author }, model: [{ role: "user", content: [] }] });
  // As the Agents plugin sends the end of a session: its own message, with the words of that session's agent.
  const report = (drawn: object) => ({ kind: "oppi.agents.report", data: { harness: "drawn", author: { kind: "plugin", plugin: "oppi.agents", name: "Agents" }, drawn }, model: [{ role: "user", content: [] }] });
  const said = (stopReason: string, ...types: string[]) => ({ kind: "pi.assistant", model: [{ role: "assistant", stopReason, content: types.map((type) => ({ type })) }] });
  const all = [
    input({ kind: "person", person: "ann", name: "Ann" }),
    said("stop", "text"),
    input({ kind: "agent", session: "hers", name: "Eve's helper" }),
    said("error", "text"),
    said("toolUse", "toolCall"),
    input({ kind: "plugin", plugin: "acme.plants", name: "Plants" }),
    report({ session: "helper", name: "Lead: stamps", outcome: "done", note: "Fixed." }),
    report({}),
    said("error"),
    said("toolUse", "toolCall"),
  ].map((entry, index) => ({ ...entry, id: index + 1 }));
  // Two entries a page, as a long turn takes several.
  const entries = async (_query: object, _limit: number, cursor = all.length) => ({ items: all.slice(Math.max(0, cursor - 2), cursor).reverse(), ...(cursor > 2 ? { next: cursor - 2 } : {}) });
  assert.deepEqual(await sendersOf({ conversation: async () => ({ entries }) } as never, 1 as never, context), { people: [], sessions: ["", "helper", "hers"] });
});

it("keeps the phone's answer out of a chat somebody was let in to meanwhile", async () => {
  const mine = await phone("Ann's slow one", () => undefined);
  const id = await session(home, "Opened", [asks({ action: "events", start: "2026-12-28", end: "2026-12-29" }), "Done."], { shared: false });
  await say(id);
  await eventually("the call", () => mine.calls.length === 1);
  await pi.at(ann, id, (held, ctx) => (held as unknown as { setRole(args: object, ctx: unknown): Promise<unknown> }).setRole({ party: { kind: "person", person: eve.person }, role: "viewer" }, ctx));
  mine.finish({ content: [{ type: "text", text: "Dentist" }], structuredContent: { events: [EVENT] } });
  const [text] = await came(id);
  assert.equal(valueIn(text).error.code, "session_shared");
  assert.doesNotMatch(text!, /Dentist/);
});

it("asks the same phone for a subagent, by the subagent's own model, and for a session no person made", async () => {
  const mine = await phone("Ann's seventh");
  const scout = await model([asks({ action: "calendars" }), "Looked."]);
  const main = await session(home, "Boss", [asks({ action: "calendars" }), script(`return await tools.pi__subagents__tools__spawn(${JSON.stringify({ name: "scout", task: "Look.", model: scout })})`), "Sent.", "Good."], { shared: false });
  await say(main);
  await eventually("the subagent's call", () => mine.calls.length === 2);
  const [own, scouts] = mine.calls.map(({ _meta }) => _meta["oppi/caller"].client ?? "");
  for (const client of [own, scouts]) assert.match(client!, /^“Boss” · Home · faux(-\d+)?\/faux-1$/);
  assert.notEqual(own, scouts);

  // As a plugin's schedule makes one, and another session's agent: Pi Roam names no person as its maker.
  for (const by of [{ kind: "plugin", plugin: ids.plugin("acme.plants") }, { kind: "agent", session: main as never }] as const) {
    const store = await thingsStore(pi.server.host, context);
    const before = mine.calls.length;
    const workspace = await store.makeWorkspace({ workspace: home, kind: SessionWorkspace.name, name: `By a ${by.kind}`, input: { model: await model([asks({ action: "calendars" }), "Done."]) }, by } as never, context);
    await pi.at(ann, workspace, (held, ctx) => (held as unknown as { setPrivate(args: object, ctx: unknown): Promise<unknown> }).setPrivate({ private: true }, ctx));
    await pi.server.host.root(
      async (ctx) => (await ctx.get(SessionControl, { session: workspace as never })).send({ text: "Go", author: { kind: "plugin", plugin: ids.plugin("acme.plants"), name: "Plants" }, requestId: `go-${workspace}` }, ctx),
      context,
    );
    assert.deepEqual(valueIn((await came(workspace))[0]), { events: [EVENT] }, by.kind);
    assert.equal(mine.calls.length, before + 1);
  }
});

it("asks no phone whose sign-in ended, though its socket was open a moment ago", async () => {
  const mine = await phone("Ann's eighth");
  const id = await session(home, "Lost phone", [asks({ action: "calendars" }), asks({ action: "calendars" }), "Done."], { shared: false });
  await say(id);
  await eventually("the first call", () => mine.calls.length >= 1);
  const [first] = [valueIn((await came(id))[0])];
  assert.deepEqual(first, { events: [EVENT] });
  await came(id, 2);
  await pi.server.host.root(async (ctx) => {
    const signIns = await ctx.get(SignIns, {});
    const { items } = await signIns.rows.ofIdentity.page({ provider: "oppi.mobile", subject: mine.device }, 1, ctx);
    await signIns.revoke({ person: ann.person, signIn: items[0]!.signIn }, ctx);
  }, context);
  const asked = mine.calls.length;
  const later = await session(home, "After it", [asks({ action: "calendars" }), "Done."], { shared: false });
  await say(later);
  assert.equal(valueIn((await came(later))[0]).error.code, "phone_offline");
  assert.equal(mine.calls.length, asked);
});

it("is given to a session's agents alone, and ends with its switch", async () => {
  for (const who of [ann, eve]) await assert.rejects(pi.as(who, (ctx) => ctx.get(PhoneAsk, {})), /session's agents|forbidden/i);
  await assert.rejects(pi.server.host.root((ctx) => ctx.get(PhoneAsk, {}), context), /session's agents|forbidden/i);

  const mine = await phone("Ann's ninth");
  const id = await session(home, "Turned off", [asks({ action: "calendars" }), asks({ action: "calendars" }), "Done."], { shared: false });
  await turn(home, false);
  try {
    await say(id);
    await came(id, 2);
    assert.equal(mine.calls.length, 0);
  } finally {
    await turn(home, true);
  }
});
