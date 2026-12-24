import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { writeFileSync } from "node:fs";
import { type AddressInfo, createServer } from "node:net";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, idOf, ThingsList, until as untilWatch } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { placesNow } from "../phone/places.ts";
import { createSession } from "../phone/session.ts";
import { BASE } from "../plugin.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

// A new session's first message and the model provider its person was asked about, by the calls of the app on people's
// phones: it asks about the default `GET /models` marks, and sends what Quick Session took by itself, without asking again.

let pi: Roam;
let ann: PagePerson;
let global: string;
let farm: string;
/** Two logins at Global: by its default the app asks about `asked`; the farm's own default is `other`. */
let asked: string;
let other: string;
let token = "";

const until = async <T>(what: string, is: () => T | Promise<T>): Promise<NonNullable<T>> => {
  for (const end = Date.now() + 30_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
const call = async (method: string, path: string, body?: object) => {
  const headers = { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) };
  const answer = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}`, { method, headers, ...(body ? { body: JSON.stringify(body) } : {}) });
  return { status: answer.status, json: (await answer.json().catch(() => undefined)) as any };
};
const setDefault = (place: string, provider: string) =>
  pi.as(ann, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: place as never, kind: SessionDefaultsKind.name, from: "here" });
    const thing = idOf(SessionDefaultsKind, (await untilWatch(list, ({ rows }) => rows.length > 0, ctx)).rows[0]!);
    const defaults = await ctx.get(SessionDefaultsKind.contract, { workspace: place as never, thing: thing! });
    await defaults.setFields?.({ model: { provider, model: "faux-1", thinking: "off" } as never }, ctx);
  });
const project = async (name: string, inside = GLOBAL, model?: null) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind: Project.name, name, input: { folder: pi.server.home, ...(model === null ? { model } : {}) } }, ctx))).workspace;

before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);
  [global = ""] = (await pi.as(ann, placesNow)).keys();
  const login = (name: string, answer: string) => testModelProvider(pi.server, { workspace: global as never, by: ann as never, name, script: [answer] }, context);
  asked = await login("Asked", "From the one asked about.");
  other = await login("Other", "From the other.");
  farm = await project("Farm");
  await setDefault(global, asked);
  await setDefault(farm, other);

  const free = createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => free.once("listening", resolve));
  const { port } = free.address() as AddressInfo;
  await new Promise((resolve) => free.close(resolve));
  writeFileSync(join(pi.server.dataDir, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port }), { mode: 0o600 });
  await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await until("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
  const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  token = (await call("POST", "/pair", { pairingToken, deviceName: "Ann's iPhone", devicePublicKey: { kty, crv, x, y } })).json.accessToken;
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

/** The provider the app asks about before it starts a session without a chosen model. */
const appAsks = async () => ((await call("GET", "/models")).json.models as JsonRecord[]).find(({ isDefault }) => isDefault)?.provider;
/** A session as the app makes it; `body` as Quick Session, Siri or the share sheet fill it. */
const made = async (place: string, body: object) => {
  const { status, json } = await call("POST", `/workspaces/${place}/sessions`, body);
  assert.equal(status, 201);
  return json as { session: { id: string; model: string; status: string }; prompted: boolean };
};
/** The chat of `session`, open as the app opens it. */
const chat = async (place: string, session: string) => {
  const frames: any[] = [];
  const socket = new WebSocket(`ws://127.0.0.1:${pi.server.port}${BASE}/workspaces/${place}/sessions/${session}/stream`, { headers: { authorization: `Bearer ${token}` } } as never);
  socket.onmessage = ({ data }) => void frames.push(JSON.parse(String(data)));
  const heard = (is: (frame: any) => unknown) => until("a frame", () => frames.find(is));
  const connected = await heard(({ type }) => type === "connected");
  let calls = 0;
  const say = async (frame: object) => {
    const requestId = `r${(calls += 1)}`;
    socket.send(JSON.stringify({ requestId, ...frame }));
    return heard((each) => each.type === "command_result" && each.requestId === requestId);
  };
  await say({ type: "attach" });
  return {
    model: connected.session.model as string,
    say,
    send: (clientTurnId: string, more: object = {}) => say({ type: "prompt", message: "Our seeds", clientTurnId, ...more }),
    state: () => frames.findLast(({ type }) => type === "state")?.session,
    answered: (words: string) => until(words, () => JSON.stringify(frames).includes(words)),
    /** Whether the message is in the conversation, which every provider's request is made of. */
    said: async () => (await call("GET", `/sessions/${session}`)).json.session.messageCount > 0 || JSON.stringify(frames).includes('"Our seeds"'),
    close: () => socket.close(),
  };
};

it("holds what Quick Session sends by itself until the app asked about the model's provider", async () => {
  const provider = await appAsks();
  const { session, prompted } = await made(farm, { thinking: "medium", worktreeId: "main" });
  assert.equal(prompted, false);
  assert.notEqual(session.model.split("/")[0], provider);
  const first = await chat(farm, session.id);
  assert.equal(first.model, session.model);
  const refusal = await first.send("t1");
  assert.deepEqual([refusal.success, /^Nothing was sent yet/.test(refusal.error), refusal.error?.includes(session.model)], [false, true, true]);
  // What the app asks about next.
  assert.equal(first.state().model, session.model);
  // Its socket lost the answer: the app sends the same once more by itself.
  first.close();
  const again = await chat(farm, session.id);
  assert.equal((await again.send("t1")).success, false);
  assert.equal(await again.said(), false);
  // Send tapped: the app asked before.
  assert.equal((await again.send("t2")).success, true);
  await again.answered("From the other.");
  assert.equal((await again.send("t3")).success, true);
  again.close();
});

it("never holds a message for good, though the app names it alike each time", async () => {
  await appAsks();
  const { session } = await made(farm, { thinking: "medium" });
  const open = await chat(farm, session.id);
  assert.deepEqual([(await open.send("t1")).success, (await open.send("t1")).success, (await open.send("t1")).success], [false, false, true]);
  open.close();
});

it("holds it with its attachment, which goes along afterwards", async () => {
  await appAsks();
  const { session } = await made(farm, { thinking: "medium" });
  const path = `/workspaces/${farm}/sessions/${session.id}/attachments`;
  const { uploadId } = (await call("POST", path, { name: "seeds.txt", mimeType: "text/plain", sizeBytes: 5 })).json;
  const put = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}/${uploadId}/content`, { method: "PUT", headers: { authorization: `Bearer ${token}`, "content-type": "text/plain" }, body: "beans" });
  assert.equal(put.status, 200);
  const attachments = [{ type: "attachment", id: uploadId, source: "upload", name: "seeds.txt", mimeType: "text/plain", sizeBytes: 5, kind: "unknown" }];
  const open = await chat(farm, session.id);
  assert.equal((await open.send("t1", { attachments })).success, false);
  assert.equal(await open.said(), false);
  assert.equal((await open.send("t2", { attachments })).success, true);
  await open.answered("From the other.");
  open.close();
});

it("keeps back what Siri and the share sheet send along, for the chat, which asks", async () => {
  await appAsks();
  for (const body of [{ prompt: "Our seeds" }, { prompt: "Our seeds", launchIdempotencyKey: "k1" }]) {
    const { session, prompted } = await made(farm, body);
    assert.deepEqual([prompted, session.status], [false, "ready"]);
    const open = await chat(farm, session.id);
    assert.equal(await open.said(), false);
    // It waits as a draft there: a tap on Send asks first, so this one goes at once.
    assert.equal((await open.send("t1")).success, true);
    open.close();
  }
  // With files the share sheet makes a session first, and sends by a call Pi Roam doesn't serve.
  const { session } = await made(farm, { launchIdempotencyKey: "k2" });
  assert.equal((await call("POST", `/workspaces/${farm}/sessions/${session.id}/command`, { type: "prompt", message: "Our seeds" })).status, 404);
});

it("holds it in a project inside the project too", async () => {
  const shed = await project("Shed", farm);
  await appAsks();
  const { session, prompted } = await made(shed, { prompt: "Our seeds" });
  assert.equal(prompted, false);
  const quick = await made(shed, { thinking: "medium" });
  assert.equal(quick.session.model, session.model);
  const open = await chat(shed, quick.session.id);
  assert.equal((await open.send("t1")).success, false);
  open.close();
});

it("starts with Global's model in a project that chose none, at the first Send, and with its own once it has one", async () => {
  // As one made before Global had a default, or brought over from elsewhere: a new one takes the model above it.
  const yard = await project("Yard", GLOBAL, null);
  const pit = await project("Pit", yard, null);
  await appAsks();
  // Pi Roam itself would take the first model offered, the other login's here or not.
  for (const place of [yard, pit]) {
    const { session, prompted } = await made(place, { prompt: "Our seeds" });
    assert.deepEqual([prompted, session.status], [true, "busy"]);
    const quick = await made(place, { thinking: "medium" });
    const open = await chat(place, quick.session.id);
    assert.equal(open.model, (await call("GET", "/models")).json.models.find(({ isDefault }: JsonRecord) => isDefault).id);
    assert.equal((await open.send("t1")).success, true);
    await open.answered("From the one asked about.");
    open.close();
  }
  await setDefault(yard, other);
  assert.equal((await made(yard, { prompt: "Our seeds" })).prompted, false);
  assert.equal((await made(pit, { prompt: "Our seeds" })).prompted, false);
});

it("goes by the default the phone was told, also when it changed since", async () => {
  await appAsks();
  await setDefault(global, other);
  try {
    assert.equal((await made(global, { prompt: "Our seeds" })).prompted, false);
    const { session } = await made(global, { thinking: "medium" });
    const open = await chat(global, session.id);
    assert.equal((await open.send("t1")).success, false);
    open.close();
    // Told of the new one, it asked about that.
    await appAsks();
    assert.equal((await made(global, { prompt: "Our seeds" })).prompted, true);
  } finally {
    await setDefault(global, asked);
  }
});

it("sends at once what goes to the provider asked about, and what other chats say first", async () => {
  await appAsks();
  assert.equal((await made(global, { prompt: "Our seeds" })).prompted, true);
  const { models } = (await call("GET", "/models")).json;
  const chosen = models.find(({ isDefault }: JsonRecord) => !isDefault).id;
  const atDesk = await pi.as(ann, (ctx) => createSession(ctx, farm, {}));
  const quick = [await made(global, { thinking: "medium" }), await made(farm, { thinking: "medium", model: chosen })].map(({ session }) => session.id);
  for (const [place, session] of [[global, quick[0]!], [farm, quick[1]!], [farm, atDesk]] as const) {
    const open = await chat(place, session);
    assert.equal((await open.send("t1")).success, true);
    open.close();
  }
  // A model chosen in the chat is one the person was shown by name.
  const { session } = await made(farm, { thinking: "medium" });
  const open = await chat(farm, session.id);
  assert.equal((await open.say({ type: "set_model", provider: chosen.split("/")[0], modelId: chosen.split("/")[1] })).success, true);
  assert.equal((await open.send("t1")).success, true);
  open.close();
});
