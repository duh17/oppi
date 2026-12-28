import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, isChordError, ThingsList, until, withTicks, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SessionControl, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, ids, owner, type PagePerson, person, TEST_MODEL_PROVIDER, testModelProvider, thingsStore } from "@earendil-works/pi-roam/v1/testing";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { NoticesKind, NoticeSend } from "../inbox/notice-kind.ts";
import { SessionContext, type ContextParts } from "../phone/context.ts";
import { openSession } from "../phone/session.ts";
import { BASE } from "../plugin.ts";
import { openPush, registration, standInRelay } from "./relay.ts";
import { GLOBAL, phonePort, prepared, type Roam } from "./roam.ts";

// "Oppi Notices" from the agent's script to the relay, on a real Pi Roam with a paired phone. What is sent to which phone
// once it is known whose the chat is, and the limits, stand in `alerts.test.ts`.

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
let relay: Awaited<ReturnType<typeof standInRelay>>;
/** Where notices are on, and where nobody touched the switch. Eve is let in to both. */
let home: string;
let office: string;
let fingerprint: { publicKeyRaw: string };
/** Opens a chat on the phone, as the app in front does; answers what closes it. */
let opens: (project: string, session: string) => Promise<() => void>;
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
type Held = { setRole(args: object, ctx: unknown): Promise<unknown>; setPrivate(args: object, ctx: unknown): Promise<unknown> };
const turnOn = (at: string, by = ann) => pi.at(by, at, (held, ctx) => held.makeThing({ kind: NoticesKind.name, name: "Oppi Notices", input: { disabled: ["manage"] } }, ctx));

const SEND = "tools.oppi__mobile__notice__send";
const script = (code: string) => callAnswer("codemode", { code });
const sends = (title: string) => script(`return await ${SEND}(${JSON.stringify({ title, body: "Look at the valve." })})`);
let models = 0;
const model = async (answers: string[]) => {
  const { pi: global } = await thingsStore(pi.server.host, context);
  const provider = await testModelProvider(pi.server, { workspace: global, by: ann as never, script: answers, name: `Faux ${(models += 1)}` }, context);
  return { provider, model: "faux-1", thinking: "off" };
};
const session = async (inside: string, name: string, answers: string[], by = ann) => place(name, inside, SessionWorkspace.name, { model: await model(answers) }, by);
const say = (id: string, words = "Go", by = ann) =>
  pi.as(by, async (ctx) => void (await withTicks((await openSession(ctx as Ctx, id)).feed, "send")!.submit({ parts: [words], whenBusy: "followUp", requestId: `${id}:${words}` }, ctx)));
/** As a schedule's message comes: from a plugin, no person's. */
const tell = (id: string) =>
  pi.server.host.root(
    async (ctx) => (await ctx.get(SessionControl, { session: id as never })).send({ text: "Go", author: { kind: "plugin", plugin: ids.plugin("acme.plants"), name: "Plants" }, requestId: `go-${id}` }, ctx),
    context,
  );
const came = (id: string, count = 1) =>
  eventually(`${count} answers in ${id}`, () =>
    pi.as(ann, async (ctx) => {
      const { items } = await withTicks((await openSession(ctx as Ctx, id)).feed, "read")!.entries({ order: "ascending", limit: 100 }, ctx);
      const texts = (items as Entry[]).flatMap(({ model: said }) => said ?? []).flatMap((message) => (message.role === "toolResult" ? [(message.content as JsonRecord[]).map(({ text }) => text).join("\n")] : []));
      return texts.length >= count ? texts : undefined;
    }),
  );
const answersIn = (id: string) =>
  pi.as(ann, async (ctx) => {
    const { items } = await withTicks((await openSession(ctx as Ctx, id)).feed, "read")!.entries({ order: "ascending", limit: 100 }, ctx);
    return (items as Entry[]).filter(({ kind, model: said }) => kind === "pi.assistant" && said?.[0]?.stopReason === "stop").length;
  });
const valueIn = (text: string | undefined) => JSON.parse(text!.slice(text!.indexOf("{"), text!.lastIndexOf("}") + 1));
/** The status of each notice `id` sent or not. */
const statuses = async (id: string, count = 1) => (await came(id, count)).map((text) => valueIn(text).status);
const newest = async () => openPush(relay.pushed.at(-1)!.envelope, fingerprint.publicKeyRaw);

before(async () => {
  relay = await standInRelay();
  pi = await prepared((folder) => {
    const file = join(folder, "inbox/alerts.ts");
    writeFileSync(file, readFileSync(file, "utf8").replace("looking: 40_000", "looking: 1_000"));
    // Many chats send some here within a minute; both of the limits that hold for all of them stand in `alerts.test.ts`.
    const [store, sender] = [join(folder, "inbox/store.ts"), join(folder, "core/oppi.js")];
    for (const [path, from, to] of [[store, "person: [{ most: 4,", "person: [{ most: 40,"], [sender, "routinePerMinute: 8", "routinePerMinute: 80"], [sender, "perMinute: 10", "perMinute: 100"]] as const) {
      const text = readFileSync(path, "utf8");
      assert.ok(text.includes(from), from);
      writeFileSync(path, text.replace(from, to));
    }
  }, TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);
  const port = await phonePort(pi.server);
  writeFileSync(join(pi.server.dataDir, "oppi.mobile.alerts.json"), JSON.stringify({ relay: relay.origin }), { mode: 0o600 });
  await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);

  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await eventually("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite")!, "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
  const ask = async (method: string, path: string, body?: object, token?: string) => {
    const answered = await fetch(`http://127.0.0.1:${port}${path}`, { method, headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) }, ...(body ? { body: JSON.stringify(body) } : {}) });
    return { status: answered.status, json: (await answered.json()) as any };
  };
  const paired = await ask("POST", "/pair", { pairingToken, deviceName: "Ann's iPhone", devicePublicKey: { kty, crv, x, y } });
  assert.equal(paired.status, 200);
  const { deviceId, accessToken } = paired.json;
  await eventually("the registration", async () => {
    const { status, json } = await ask("PUT", "/me/push-registration", registration({ device: deviceId, key: privateKey, fingerprint: pi.fingerprint(), relay: relay.origin, sendToken: "osp1.r.p.one" }), accessToken);
    if (status === 200) fingerprint = { publicKeyRaw: json.serverPublicKey };
    return status === 200;
  });

  opens = async (project, session) => {
    const socket = new WebSocket(`ws://127.0.0.1:${port}/workspaces/${project}/sessions/${session}/stream`, { headers: { authorization: `Bearer ${accessToken}` } } as never);
    await new Promise((resolve, reject) => {
      socket.addEventListener("open", resolve, { once: true });
      socket.addEventListener("error", reject, { once: true });
    });
    return () => socket.close();
  };

  [home, office] = [await place("Home"), await place("Office")];
  eve = await person(pi.server, { name: "Eve", in: [home as never, office as never], role: "editor" }, context);
  await turnOn(home);
});
after(async () => {
  await pi.close();
  await relay.close();
  assert.deepEqual(pi.errors(), []);
});

it("is off until an Admin of the place turns it on, with no word of it in the prompt", async () => {
  const chats = { off: await session(office, "Quiet", [sends("Pump down"), "No."]), on: await session(home, "On", [sends("Pump down"), "Done."]) };
  for (const id of Object.values(chats)) await say(id);
  assert.doesNotMatch((await came(chats.off))[0]!, /"status"/);
  assert.deepEqual(await statuses(chats.on), ["sent"]);
  const partsOf = (id: string) => pi.as(ann, async (ctx) => (withTicks(await ctx.get(SessionContext, { session: id as never }), "configure")!.read({ conversation: "1" as never }, ctx)) as Promise<ContextParts>);
  const said = async (id: string) => {
    const { sections, tools } = await partsOf(id);
    return [/oppi__mobile|Oppi Notices/i.test(sections.map(({ text }) => text).join("\n")), tools.map(({ name }) => name).filter((name) => name.startsWith("oppi__mobile__"))];
  };
  assert.deepEqual([await said(chats.off), await said(chats.on)], [[false, []], [true, ["oppi__mobile__notice__send"]]]);
  await assert.rejects(turnOn(office, eve), (error) => isChordError(error, "forbidden"));
  for (const who of [ann, eve]) await assert.rejects(pi.as(who, (ctx) => ctx.get(NoticeSend, {})), /session's agents|forbidden/i);

  const { ts: _ts, ...words } = await newest();
  assert.deepEqual(words, { v: 1, event: "notify", sessionId: chats.on, workspaceId: home, title: "Pump down", subtitle: "On", body: "Look at the valve." });
});

it("rings only for whom the chat works", async () => {
  const before = relay.pushed.length;
  // Ann, as the owner, may read all of these; her phone is the only one there is.
  const hers = await session(home, "Eve's own", [sends("For Eve"), "Done.", sends("For Ann"), "Done."], eve);
  await say(hers, "Go", eve);
  const run = await session(home, "Eve's schedule", [sends("For Eve"), "Done."], eve);
  await tell(run);
  const asked = await session(home, "Ann's, Eve asks", [sends("For Eve"), "Done."]);
  await say(asked, "Go", eve);
  assert.deepEqual([...(await statuses(hers)), ...(await statuses(run)), ...(await statuses(asked))], ["no_phone", "no_phone", "no_phone"]);
  assert.equal(relay.pushed.length, before);

  await say(hers, "Tell me too");
  assert.deepEqual(await statuses(hers, 2), ["no_phone", "sent"]);
  assert.equal((await newest()).title, "For Ann");
  const mine = await session(home, "Ann's schedule", [sends("Check failed"), "Done."]);
  await tell(mine);
  assert.deepEqual(await statuses(mine), ["sent"]);
  assert.deepEqual([(await newest()).title, (await newest()).sessionId], ["Check failed", mine]);
});

it("knows whose a chat is that an agent made, and sends nothing when nobody can tell", async () => {
  const store = await thingsStore(pi.server.host, context);
  const madeBy = async (by: object, name: string, first: string[] = []) =>
    (await store.makeWorkspace({ workspace: home, kind: SessionWorkspace.name, name, input: { model: await model([...first, sends(name), "Done."]) }, by } as never, context)) as string;
  const before = relay.pushed.length;
  /** As another session's agent writes to `to`. */
  const writes = (from: string, to: string) =>
    pi.server.host.root(
      async (ctx) => (await ctx.get(SessionControl, { session: to as never })).send({ text: "Go", author: { kind: "agent", session: from as never, name: "Lead" }, requestId: `go-${from}-${to}` }, ctx),
      context,
    );
  for (const [who, status] of [[eve, "unclear"], [ann, "sent"]] as const) {
    const lead = await session(home, "Lead", ["Hello."], who);
    // Ann's own, closed to Eve and her agents, as for "Oppi Phone".
    if (who === ann) await pi.at(ann, lead, (held, ctx) => (held as unknown as Held).setPrivate({ private: true }, ctx));
    const helper = await madeBy({ kind: "agent", session: lead }, `Helper of ${who === ann ? "Ann" : "Eve"}`);
    await writes(lead, helper);
    assert.deepEqual(await statuses(helper), [status], helper);
    // In a chat Ann made, and in one she once wrote in.
    const hers = await session(home, `Written to by ${who === ann ? "Ann's" : "Eve's"}`, [sends("Led there"), "Done."]);
    const known = await madeBy({ kind: "agent", session: lead }, `Known to ${who === ann ? "Ann" : "both"}`, ["Hello."]);
    await say(known, "Hello");
    await eventually("the hello answered", async () => (await answersIn(known)) === 1);
    for (const chat of [hers, known]) {
      await writes(lead, chat);
      assert.deepEqual(await statuses(chat), [status], chat);
    }
  }
  // A plugin's, in a place Eve is let in to as well.
  const nobodys = await madeBy({ kind: "plugin", plugin: ids.plugin("acme.plants") }, "Nobody's");
  await tell(nobodys);
  assert.deepEqual(await statuses(nobodys), ["unclear"]);
  assert.equal(relay.pushed.length, before + 3);
});

it("sends from a subagent, for the chat, whose limit it shares", async () => {
  const before = relay.pushed.length;
  const scout = await model([sends("Scout found it"), "Looked."]);
  const boss = await session(home, "Boss", [script(`return await tools.pi__subagents__tools__spawn(${JSON.stringify({ name: "scout", task: "Look.", model: scout })})`), "Sent.", sends("Boss too"), "Good."]);
  await say(boss);
  await eventually("the subagent's notice", () => relay.pushed.length > before);
  assert.deepEqual([(await newest()).title, (await newest()).sessionId], ["Scout found it", boss]);
  assert.match((await came(boss, 2))[1]!, /"too_many"/);
  assert.equal(relay.pushed.length, before + 1);
});

it("lets the chats of a project named in the settings file send more, also in places in it, and no others", async () => {
  const [door, plain] = [await place("Door", home), await place("Plain", home)];
  const [porch, hall] = [await place("Porch", door), await place("Hall", await place("Lobby", door))];
  const file = (value: object) => writeFileSync(join(pi.server.dataDir, "oppi.mobile.alerts.json"), JSON.stringify({ relay: relay.origin, ...value }), { mode: 0o600 });
  const check = async () => (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
  // A place inside the named project has its own number, nearer than the project's, whatever the file's order.
  file({ noticesPerHour: { [hall]: 7, [door]: 6 } });
  await check();
  try {
    const rings = Array.from({ length: 8 }, (_, at) => sends(`Ring ${at + 1}`));
    const [busy, usual, nested] = [await session(porch, "Busy", [...rings, "Done."]), await session(plain, "Usual", [...rings.slice(0, 2), "Done."]), await session(hall, "Nested", [...rings, "Done."])];
    for (const chat of [busy, usual, nested]) await tell(chat);
    assert.deepEqual(await statuses(busy, 8), [...Array(6).fill("sent"), "too_many", "too_many"]);
    assert.deepEqual(await statuses(usual, 2), ["sent", "too_many"]);
    assert.deepEqual(await statuses(nested, 8), [...Array(7).fill("sent"), "too_many"]);

    // Also while the phone shows the chat, which holds back another project's.
    const [watched, read] = [await session(porch, "Watched", [sends("Ring"), "Done."]), await session(plain, "Read", [sends("Ring"), "Done."])];
    for (const [chat, project, status] of [[watched, porch, "sent"], [read, plain, "chat_open"]] as const) {
      const close = await opens(project, chat);
      await tell(chat);
      assert.deepEqual(await statuses(chat), [status]);
      close();
    }
  } finally {
    file({});
    await check();
  }
});

it("keeps main's limits when no project is named in the settings file", async () => {
  const chat = await session(home, "Unnamed", [sends("One"), sends("Two"), "Done."]);
  await tell(chat);
  assert.deepEqual(await statuses(chat, 2), ["sent", "too_many"]);
});

it("says nothing of a Private project, and nothing once it is switched off", async () => {
  const closet = await place("Closet", home);
  await pi.at(ann, closet, (held, ctx) => (held as unknown as Held).setPrivate({ private: true }, ctx));
  const chat = await session(closet, "Secret name", [sends("Secret title"), "Done."]);
  await tell(chat);
  const answer = valueIn((await came(chat))[0]);
  assert.deepEqual([answer.status, answer.devices], ["sent", 1]);
  assert.match(answer.text, /Private/);
  const { ts: _ts, ...words } = await newest();
  assert.deepEqual(words, { v: 1, event: "notify", sessionId: chat, workspaceId: closet, title: "Notice", body: "An agent has something for you to read." });

  const before = relay.pushed.length;
  const later = await session(home, "Later", [sends("Too late"), "Done."]);
  await pi.as(ann, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: home as WorkspaceId, kind: NoticesKind.name, from: "" });
    const thing = (await until(list, ({ rows }) => rows.length > 0, ctx)).rows.at(-1)!.thing;
    await withTicks(await ctx.get(NoticesKind.contract, { workspace: home as WorkspaceId, thing: thing as never }), "edit")!.switchTool({ tool: "send", on: false }, ctx);
  });
  await say(later);
  assert.doesNotMatch((await came(later))[0]!, /"sent"/);
  assert.equal(relay.pushed.length, before);
});
