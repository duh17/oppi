// What a phone sends goes only to a provider, at an address, that its person allowed: by the calls of an app that says what
// was allowed (`sharing`), over real model providers of Pi Roam's own kinds, whose server is made up and counts what it gets.

import assert from "node:assert/strict";
import { generateKeyPairSync, type KeyObject, sign } from "node:crypto";
import { mkdirSync, writeFileSync } from "node:fs";
import { EventEmitter } from "node:events";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { join } from "node:path";
import { after, before, beforeEach, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, idOf, Question, ThingsList, until as untilWatch } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { BUILT_IN_PROVIDERS } from "@earendil-works/pi-roam/v1/providers";
import { FileVaultKind } from "@earendil-works/pi-roam/v1/secrets";
import { OneThing, raiseAsServer, ServerCommands, ServerRuntime, ThingKinds, Things } from "@earendil-works/pi-roam/v1/server";
import { CredentialSignIns } from "@earendil-works/pi-roam/v1/server/auth";
import { SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, person, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { loadProvider } from "@earendil-works/pi-roam/v1/worker";
import { AiSharingRequiredError, sharingRefusal } from "../core/oppi.js";
import { readRequest } from "../inbox/requests.ts";
import { markSent, sentBefore } from "../phone/consent.ts";
import { defaultsRoutes } from "../phone/defaults.ts";
import { placesNow, sessionsNow } from "../phone/places.ts";
import { answerRoute } from "../phone/routes.ts";
import { answeringModels, modelsIn, openSession } from "../phone/session.ts";
import { REPLACED_HOST, requireAllowed, requireReplyAllowed, SIGN_IN_NAMES_ADDRESS } from "../phone/sharing.ts";
import { sessionSocket } from "../phone/socket.ts";
import { BASE } from "../plugin.ts";
import { hives } from "./plugins/hives/world.ts";
import { changing, GLOBAL, LOCAL, phonePort, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let farm: string;
let global: string;

const until = async <T>(what: string, is: () => T | Promise<T>): Promise<NonNullable<T>> => {
  for (const end = Date.now() + 30_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};

// The made-up provider: one server under two names of this computer, which are two hosts to whoever allows one.
const HOME = "localhost";
const AWAY = "0.0.0.0";
let port = 0;
const at = (host: string) => `http://${host}:${port}/v1`;
/** What it was asked, with the host it was asked at. */
const got: { readonly host: string; readonly model: string; readonly text: string }[] = [];
/** What a model answers in turn, the last again and again; an object is a call of the code tool. */
let scripts: Record<string, readonly (string | { readonly code: string })[]> = {};
/** While there is one, no answer comes before it is over. */
let gate: Promise<void> | undefined;
const provider = createServer((request: IncomingMessage, response: ServerResponse) => {
  let body = "";
  request.on("data", (part) => (body += part));
  request.on("end", async () => {
    const { model, messages } = JSON.parse(body) as { model: string; messages: { role: string }[] };
    got.push({ host: String(request.headers.host).split(":")[0]!, model, text: body });
    await gate;
    const script = scripts[model] ?? ["Noted."];
    const answer = script[Math.min(messages.filter(({ role }) => role === "assistant").length, script.length - 1)]!;
    const delta = typeof answer === "string" ? { content: answer } : { tool_calls: [{ index: 0, id: `call_${got.length}`, type: "function", function: { name: "codemode", arguments: JSON.stringify(answer) } }] };
    const chunk = (choice: object) => `data: ${JSON.stringify({ id: "a", object: "chat.completion.chunk", created: 1, model, choices: [{ index: 0, ...choice }] })}\n\n`;
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end(`${chunk({ delta: { role: "assistant", ...delta }, finish_reason: null })}${chunk({ delta: {}, finish_reason: typeof answer === "string" ? "stop" : "tool_calls" })}data: [DONE]\n\n`);
  });
});
/** Requests with `words` in them. */
const sentOn = (words: string) => got.filter(({ text }) => text.includes(words));

/** How a check ends its words when its time ran out, as it can on a busy Mac: its own, the chat's worker's or a sign-in's. */
const LATE = /Nothing was sent\. Try again\.$/;
/** Sends, and again as long as the answer says that the check was late, 5 times at most. None of those may bring `words` to the provider. */
const patiently = async <T>(words: string, send: () => Promise<T>, error: (answer: T) => unknown): Promise<T> => {
  const before = sentOn(words).length;
  for (let tries = 1; ; tries += 1) {
    const answer = await send();
    if (!LATE.test(String(error(answer)))) return answer;
    assert.equal(sentOn(words).length, before, `"${words}" was sent, though the answer says it wasn't`);
    if (tries === 5) return answer;
  }
};
/** The words `frame` would bring to a provider; none, which every request has, where it brings no new ones. */
const wordsOf = ({ message, prompt, value }: { message?: string; prompt?: string; value?: string }): string => message ?? prompt ?? (value ? String(Object.values(JSON.parse(value) as object)[0]) : "");

const file = async (name: string, value: object) => {
  writeFileSync(join(pi.server.dataDir, name), JSON.stringify(value), { mode: 0o600 });
  await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
};
/** Pi's `models.json`: Orchard at `orchard`, its Plum at `plum`; Meadow, always at home. */
const models = (orchard: string, plum = orchard, more: object = {}) => {
  const entry = (name: string, baseUrl: string, ids: object[]) => ({ [name]: { baseUrl, api: "openai-completions", apiKey: "made-up", models: ids } });
  return file("models.json", { providers: { ...entry("orchard", at(orchard), [{ id: "pear" }, { id: "plum", ...(plum === orchard ? {} : { baseUrl: at(plum) }) }]), ...entry("meadow", at(HOME), [{ id: "clover" }]), ...more } });
};

type Phone = { readonly token: string; readonly key: KeyObject };
const call = (phone: Phone | undefined, method: string, path: string, body?: object) =>
  patiently(
    wordsOf(body ?? {}),
    async () => {
      const headers = { "content-type": "application/json", ...(phone ? { authorization: `Bearer ${phone.token}` } : {}) };
      const answer = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}`, { method, headers, ...(body ? { body: JSON.stringify(body) } : {}) });
      return { status: answer.status, json: (await answer.json().catch(() => undefined)) as any };
    },
    ({ json }) => json?.error ?? json?.messages?.[0]?.error,
  );
/** Pairs a phone; a second one with the first one's yes. */
const pair = async (name: string, first?: Phone): Promise<Phone> => {
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await until("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
  const keys = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const { kty, crv, x, y } = keys.publicKey.export({ format: "jwk" });
  let { json } = await call(undefined, "POST", "/pair", { pairingToken, deviceName: name, devicePublicKey: { kty, crv, x, y } });
  if (first) {
    const { approvalId, pendingToken } = json;
    const [{ keyThumbprint }] = (await call(first, "GET", "/auth/pairing-approvals")).json.approvals;
    const signature = sign("sha256", Buffer.from(`oppi:pair-approve:v1.${approvalId}.${keyThumbprint}`), { key: first.key, dsaEncoding: "ieee-p1363" }).toString("base64url");
    assert.equal((await call(first, "POST", `/auth/pairing-approvals/${approvalId}/approve`, { signature })).status, 200);
    ({ json } = await call(undefined, "POST", "/pair/approval-status", { approvalId, pendingToken }));
  }
  return { token: json.accessToken, key: keys.privateKey };
};
let phone: Phone;

const setDefault = (place: string, model: { provider: string; model: string } | null) =>
  pi.as(ann, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: place as never, kind: SessionDefaultsKind.name, from: "here" });
    const thing = idOf(SessionDefaultsKind, (await untilWatch(list, ({ rows }) => rows.length > 0, ctx)).rows[0]!);
    const defaults = await ctx.get(SessionDefaultsKind.contract, { workspace: place as never, thing: thing! });
    await defaults.setFields?.({ model: model && ({ ...model, thinking: "off" } as never) }, ctx);
  });
const project = async (name: string) => {
  const folder = join(pi.server.home, name);
  mkdirSync(folder, { recursive: true });
  return (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name, input: { folder } }, ctx))).workspace;
};
/** A provider of Pi Roam's own kind `type`, signed in with `credential` in place `place`. */
const signIn = async (type: string, credential: object, { place = GLOBAL, name = type, ...input }: { place?: string; name?: string; connection?: object } = {}) => {
  const kind = `pi.providers.${type}`;
  const attempt = await pi.server.host.root(async (ctx) => {
    await untilWatch((await ctx.get(OneThing, { kind: FileVaultKind.name })).thing, (id) => id !== "", ctx);
    return (await ctx.get(CredentialSignIns, { person: ann.person })).hold({ flow: kind as never, credential: credential as never }, ctx);
  }, context);
  return (await pi.at(ann, place, (held, ctx) => held.makeThing({ kind, name, input: { attempt, ...input } }, ctx))).thing;
};
/** Provider `thing`, held as its owner configures it. */
const configuring = <T>(thing: string, kind: string, work: (held: any, ctx: Ctx) => Promise<T>) =>
  pi.as(ann, async (ctx) => {
    const { contract } = (await pi.server.host.registry(ThingKinds, context)).value.get(kind as never)!.value;
    return work(await ctx.get(contract as never, { workspace: GLOBAL, thing } as never), ctx as Ctx);
  });

type Listed = { id: string; provider: string; providerName: string; name: string; endpointHost?: string; isDefault?: boolean };
const listed = async (place?: string): Promise<Listed[]> => (await call(phone, "GET", `/models${place ? `?place=${place}` : ""}`)).json.models;
const model = async (name: string, place?: string) => until(name, async () => (await listed(place)).find((each) => each.id.endsWith(`/${name}`)));
/** What an app says its person allowed: each of `models` at the hosts given. */
const allows = (...models: (readonly [Listed, ...string[]])[]) => ({ providers: models.map(([{ provider }, ...hosts]) => ({ id: provider, ...(hosts.length ? { hosts } : {}) })) });
const NOTHING = { providers: [] };

const chat = async (session: string, place = farm, by = phone) => {
  const frames: any[] = [];
  const socket = new WebSocket(`ws://127.0.0.1:${pi.server.port}${BASE}/workspaces/${place}/sessions/${session}/stream`, { headers: { authorization: `Bearer ${by.token}` } } as never);
  socket.onmessage = ({ data }) => void frames.push(JSON.parse(String(data)));
  const heard = (is: (frame: any) => unknown) => until("a frame", () => frames.find(is));
  await heard(({ type }) => type === "connected");
  let calls = 0;
  const sayOnce = async (frame: object) => {
    const requestId = `r${(calls += 1)}`;
    socket.send(JSON.stringify({ requestId, ...frame }));
    return heard((each) => each.type === "command_result" && each.requestId === requestId);
  };
  const say = (frame: object) => patiently(wordsOf(frame), () => sayOnce(frame), ({ error }) => error);
  await say({ type: "attach" });
  return {
    frames,
    say,
    sayOnce,
    send: (message: string, sharing: object | undefined, more: object = {}) => say({ type: "prompt", message, clientTurnId: message, ...(sharing ? { sharing } : {}), ...more }),
    heard,
    idle: () => until("its end", async () => (await say({ type: "get_state" })) && frames.findLast(({ type }) => type === "state")?.session.status === "ready"),
    close: () => socket.close(),
  };
};
/** What a refusal says, which the app asks by; its provider is the one `/models` names. */
const refused = (result: any, { provider }: Listed, host: string) => {
  assert.deepEqual([result.code, result.sharingRequired?.provider, result.sharingRequired?.host], ["ai_sharing_required", provider, host]);
  assert.deepEqual([typeof result.sharingRequired.name, typeof result.sharingRequired.destination.kind, typeof result.sharingRequired.destination.name], ["string", "string", "string"]);
  assert.match(result.error, /Nothing was sent/);
};
/** What an app from before 1.3.0 is told, which says nothing of what its person allowed. */
const outdated = ({ error, message }: { error?: string; message?: string }) => assert.equal(error ?? message, "Please update Oppi to use it with Pi Roam.");
const sessions = async () => (await pi.as(ann, (ctx) => sessionsNow(ctx as Ctx))).length;

before(async () => {
  provider.listen(0, "127.0.0.1");
  await new Promise((resolve) => provider.once("listening", resolve));
  ({ port } = provider.address() as AddressInfo);
  pi = await roam(TEST_MODEL_PROVIDER, "hives", "plants");
  await pi.ranBefore();
  ann = await owner(pi.server, context);
  [global = ""] = (await pi.as(ann, placesNow)).keys();
  farm = await project("Farm");
  await phonePort(pi.server);
  phone = await pair("Ann's iPhone");
});
beforeEach(async () => {
  scripts = {};
  gate = undefined;
  got.length = 0;
  await models(HOME);
  await until("Orchard at home", async () => (await model("pear")).endpointHost === HOME);
});
after(async () => {
  await pi.close();
  provider.close();
  assert.deepEqual(pi.errors(), []);
});

it("names the host of each model, by models.json, a model's own address and a changed one", async () => {
  await models(HOME, AWAY);
  await until("Plum away", async () => (await model("plum")).endpointHost === AWAY);
  assert.deepEqual([(await model("pear")).endpointHost, (await model("clover")).endpointHost], [HOME, HOME]);
  await models(AWAY);
  await until("Pear away", async () => (await model("pear")).endpointHost === AWAY);
});

it("names the host of a provider with an address of its own, also a project's own", async () => {
  const key = { type: "api_key", key: "made-up" };
  const connection = { api: "openai-completions", baseUrl: at(HOME) };
  const shed = await signIn("compatible", key, { name: "Shed", connection });
  const add = (thing: string, id: string, place = GLOBAL) =>
    pi.as(ann, async (ctx) => {
      const { contract } = (await pi.server.host.registry(ThingKinds, context)).value.get("pi.providers.compatible" as never)!.value;
      await ((await ctx.get(contract as never, { workspace: place, thing } as never)) as any).setModel({ model: id, definition: { id } }, ctx);
    });
  await add(shed, "spade");
  assert.equal((await model("spade")).endpointHost, HOME);
  await configuring(shed, "pi.providers.compatible", (held, ctx) => held.setConnection({ baseUrl: at(AWAY) }, ctx));
  await until("the Shed away", async () => (await model("spade")).endpointHost === AWAY);

  // In a project of its own: the nearest provider of a name takes it, and Farm's others would be called something else.
  const yard = await project("Yard");
  await add(await signIn("compatible", key, { place: yard, name: "Barn", connection: { ...connection, baseUrl: at(AWAY) } }), "hay", yard);
  const hay = await model("hay", yard);
  assert.equal(hay.endpointHost, AWAY);
  assert.equal((await listed()).some(({ id }) => id.endsWith("/hay")), false);
  // A message to the project's own provider goes by it.
  const body = { prompt: "Turn the hay", model: hay.id };
  const refusal = await call(phone, "POST", `/workspaces/${yard}/sessions`, { ...body, sharing: allows([hay, HOME]) });
  refused(refusal.json, hay, AWAY);
  // One name in the model list and in the question: its person's own, with the host beside it.
  const { name, providerName } = refusal.json.sharingRequired;
  assert.deepEqual([hay.providerName, name, providerName], ["Barn", "Barn", "Barn"]);
  assert.match(refusal.json.error, /sending to Barn \(0\.0\.0\.0\)/);
  // Another name allows nothing: the provider goes by its own name's slug now, `barn`.
  refused((await call(phone, "POST", `/workspaces/${yard}/sessions`, { ...body, sharing: { providers: [{ id: "other-barn", hosts: [AWAY] }] } })).json, hay, AWAY);
  assert.equal((await call(phone, "POST", `/workspaces/${yard}/sessions`, { ...body, sharing: allows([hay, AWAY]) })).status, 201);
  assert.equal((await until("the hay", () => sentOn("Turn the hay")[0])).host, AWAY);
});

it("names the host a sign-in leads to, and none where Pi Roam doesn't say it", async () => {
  const credential = { type: "oauth", access: "tid=made-up;proxy-ep=proxy.business.githubcopilot.com;", refresh: "made-up", expires: Date.now() + 3_600_000 };
  const copilot = await signIn(SIGN_IN_NAMES_ADDRESS, credential);
  const mine = async () => (await listed()).filter(({ provider }) => provider === "github-copilot");
  const hosts = async () => [...new Set((await mine()).map(({ endpointHost }) => endpointHost))];
  await until("Copilot's models", async () => (await mine()).length > 0);
  assert.deepEqual(await hosts(), ["api.business.githubcopilot.com"]);
  // With settings of its own its sign-in is given to nobody but the session's worker, so where it leads isn't known.
  const [{ id }] = (await mine()) as [Listed];
  await configuring(copilot, `pi.providers.${SIGN_IN_NAMES_ADDRESS}`, (held, ctx) => held.setOverride({ model: id.split("/")[1], patch: { name: "Mine" } }, ctx));
  await until("its settings", async () => (await mine()).some(({ name }) => name === "Mine"));
  assert.deepEqual(await hosts(), [undefined]);
  // Another plugin's provider answers for itself.
  await testModelProvider(pi.server, { workspace: global as never, by: ann as never }, context);
  assert.equal((await model("faux-1")).endpointHost, "localhost");
});

it("knows every one of pi-ai's sign-ins that names an address", async () => {
  const names: string[] = [];
  const access = "tid=made-up;proxy-ep=proxy.business.githubcopilot.com;";
  for (const { providerType } of BUILT_IN_PROVIDERS) {
    const { auth } = (await loadProvider(providerType))!;
    const none = { env: async () => undefined, fileExists: async () => false };
    const given = [
      await auth.oauth?.toAuth({ type: "oauth", access, refresh: "made-up", expires: Date.now() + 3_600_000 }).catch(() => undefined),
      (await auth.apiKey?.resolve?.({ ctx: none, credential: { type: "api_key", key: "made-up", env: { CLOUDFLARE_ACCOUNT_ID: "a", CLOUDFLARE_GATEWAY_ID: "g" } }, signal: AbortSignal.timeout(1_000) }).catch(() => undefined))?.auth,
    ];
    if (given.some((each) => each?.baseUrl !== undefined)) names.push(providerType);
  }
  assert.deepEqual(names, [SIGN_IN_NAMES_ADDRESS]);
});

it("makes no session for a message that isn't allowed, and takes the same one after a yes", async () => {
  const pear = await model("pear");
  const before = await sessions();
  const body = { prompt: "Prune the pear", model: pear.id, launchIdempotencyKey: "prune" };
  const make = (sharing: object) => call(phone, "POST", `/workspaces/${farm}/sessions`, { ...body, sharing });
  for (const sharing of [NOTHING, allows([pear, AWAY]), allows([await model("clover"), HOME])]) {
    const { status, json } = await make(sharing);
    assert.equal(status, 409);
    refused(json, pear, HOME);
    // The app takes a 409 with a session for one that was made.
    assert.equal(json.sessionId, undefined);
  }
  assert.equal((await make({ providers: "all" })).status, 400);
  assert.deepEqual([await sessions(), got.length], [before, 0]);
  const made = await make(allows([pear, HOME]));
  assert.deepEqual([made.status, made.json.prompted], [201, true]);
  await until("the message", () => sentOn("Prune the pear").length > 0);
  // Its answer was lost on the way.
  assert.equal((await make(allows([pear, HOME]))).json.session.id, made.json.session.id);
  assert.deepEqual([await sessions(), sentOn("Prune the pear").length], [before + 1, 1]);
});

/** The share sheet with a file, call by call as the app makes them; it stops where one fails. `size`: what it says the file has. */
const share = async (key: string, message: string, sharing: object | undefined, size = 5) => {
  const at = `/workspaces/${farm}/sessions`;
  const { id } = (await call(phone, "POST", at, { launchIdempotencyKey: key })).json.session;
  assert.deepEqual([(await call(phone, "POST", `${at}/${id}/resume`)).json.session.id], [id]);
  const upload = async () => {
    const { status, json } = await call(phone, "POST", `${at}/${id}/attachments`, { name: "beds.txt", mimeType: "text/plain", sizeBytes: size });
    if (status !== 201) return { error: json.error as string };
    const put = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}${at}/${id}/attachments/${json.uploadId}/content`, { method: "PUT", headers: { authorization: `Bearer ${phone.token}`, "content-type": "text/plain" }, body: "beans" });
    const landed = (await put.json()) as any;
    return put.ok ? { ref: landed.attachment } : { error: landed.error as string };
  };
  const { ref, error } = await upload();
  if (!ref) return { id, error };
  const prompt = { type: "prompt", message, attachments: [ref], requestId: key, clientTurnId: key, ...(sharing ? { sharing } : {}) };
  const send = async (more: object = {}) => (await call(phone, "POST", `${at}/${id}/command`, { ...prompt, ...more })).json.messages?.find(({ type }: any) => type === "command_result");
  return { id, send, result: await send() };
};
const isThere = async (id: string) => (await pi.as(ann, (ctx) => sessionsNow(ctx as Ctx))).some((each) => each.id === id);

it("takes a share with a file once, by the checks of a chat, and leaves no session of one that failed", async () => {
  const pear = await model("pear");
  await setDefault(farm, await pi.as(ann, async (ctx) => (await openSession(ctx as Ctx, (await call(phone, "POST", `/workspaces/${farm}/sessions`, { model: pear.id })).json.session.id)).agent.model.value!));
  const before = await sessions();
  try {
    // Not allowed, at that address or at all; a file of another size than was said; and an app that says nothing of it.
    const first = await share("beds", "Weed the beds", allows([pear, AWAY]));
    refused(first.result, pear, HOME);
    const second = await share("beds", "Weed the beds", NOTHING);
    refused(second.result, pear, HOME);
    const cut = await share("beds", "Weed the beds", allows([pear, HOME]), 6);
    assert.match(cut.error!, /cut short/);
    const large = await share("beds", "Weed the beds", allows([pear, HOME]), 1e9);
    assert.match(large.error!, /larger than/);
    const failed = [first.id, second.id, cut.id, large.id];
    assert.equal(new Set(failed).size, 4);
    for (const id of failed) assert.equal(await isThere(id), false);
    assert.deepEqual([await sessions(), got.length], [before, 0]);

    // The same share again, as the sheet stays open: allowed now, and sent once however often it comes.
    const sent = await share("beds", "Weed the beds", allows([pear, HOME]));
    assert.equal(sent.result.success, true);
    await until("the message", () => sentOn("Weed the beds").length > 0);
    assert.match(sentOn("Weed the beds")[0]!.text, /beds\.txt/);
    assert.deepEqual([(await sent.send!()).success, (await share("beds", "Weed the beds", allows([pear, HOME]))).id], [true, sent.id]);
    // A later one that fails takes nothing away from a chat with words in it.
    refused(await sent.send!({ message: "Water the beds", clientTurnId: "later", attachments: [], sharing: NOTHING }), pear, HOME);
    assert.equal(await isThere(sent.id), true);
    assert.deepEqual([await sessions(), sentOn("Water the beds").length], [before + 1, 0]);
    const chatNow = await chat(sent.id);
    await chatNow.idle();
    chatNow.close();
    assert.equal(sentOn("Weed the beds").length, 1);
  } finally {
    await setDefault(farm, null);
  }
});

it("archives no session that a failed share didn't make, that somebody opened or wrote in meanwhile, and deletes none", async () => {
  const pear = await model("pear");
  const at = `/workspaces/${farm}/sessions`;
  const tooLarge = { name: "a.mov", mimeType: "video/quicktime", sizeBytes: 1e9 };
  const own = (await call(phone, "POST", at, { model: pear.id })).json.session.id;
  await call(phone, "POST", `${at}/${own}/resume`);
  assert.notEqual((await call(phone, "POST", `${at}/${own}/attachments`, tooLarge)).status, 201);
  assert.equal(await isThere(own), true);

  const begun = async (key: string) => {
    const { id } = (await call(phone, "POST", at, { launchIdempotencyKey: key, model: pear.id })).json.session;
    await call(phone, "POST", `${at}/${id}/resume`);
    return id as string;
  };
  const fail = async (id: string) => assert.notEqual((await call(phone, "POST", `${at}/${id}/attachments`, tooLarge)).status, 201);
  // Something was put into it on the computer: it comes back whole.
  const held = await begun("held");
  const { thing } = await pi.at(ann, held, (place, ctx) => place.makeThing({ kind: "pi.markdown-documents.document" as never, name: "Seeds", input: { markdown: "Beans" } }, ctx));
  await fail(held);
  assert.equal(await isThere(held), false);
  await pi.at(ann, farm, (place, ctx) => place.archiveWorkspace({ workspace: held, archived: false }, ctx));
  await until("it back", () => isThere(held));
  const names = await pi.as(ann, async (ctx) => (await untilWatch((await ctx.get(ThingsList, { workspace: held as never, kind: "" as never, from: "here" })).list, ({ rows }) => rows.length > 0, ctx)).rows.map(({ thing }) => thing));
  assert.ok(names.includes(thing as never));
  // Opened in the app before anything was said.
  const seen = await begun("seen");
  (await chat(seen)).close();
  await fail(seen);
  assert.equal(await isThere(seen), true);

  const made = await begun("meanwhile");
  const open = await chat(made);
  assert.equal((await open.send("Rake the leaves", allows([pear, HOME]))).success, true);
  await until("the message", () => sentOn("Rake the leaves").length);
  await open.idle();
  open.close();
  await fail(made);
  assert.equal(await isThere(made), true);
});

it("asks once about a project's own default, by Quick Session's chat, and keeps nothing of it before", async () => {
  const [pear, clover] = [await model("pear"), await model("clover")];
  const thingOf = async ({ id }: Listed) => {
    // The provider as Pi Roam names it, from a session made with it.
    const { json } = await call(phone, "POST", `/workspaces/${farm}/sessions`, { model: id });
    return pi.as(ann, async (ctx) => (await openSession(ctx as Ctx, json.session.id)).agent.model.value!);
  };
  await setDefault(global, await thingOf(pear));
  await setDefault(farm, await thingOf(clover));
  try {
    assert.equal((await listed()).find(({ isDefault }) => isDefault)?.id, pear.id);
    const { session } = (await call(phone, "POST", `/workspaces/${farm}/sessions`, { thinking: "medium" })).json;
    assert.equal(session.model, clover.id);
    const path = `/workspaces/${farm}/sessions/${session.id}/attachments`;
    const { uploadId } = (await call(phone, "POST", path, { name: "seeds.txt", mimeType: "text/plain", sizeBytes: 5 })).json;
    await fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}/${uploadId}/content`, { method: "PUT", headers: { authorization: `Bearer ${phone.token}`, "content-type": "text/plain" }, body: "beans" });
    const attachments = [{ type: "attachment", id: uploadId, source: "upload", name: "seeds.txt", mimeType: "text/plain", sizeBytes: 5, kind: "unknown" }];
    const open = await chat(session.id);
    refused(await open.send("Sow it", allows([pear, HOME]), { attachments }), clover, HOME);
    assert.ok(open.frames.every(({ type }) => type !== "turn_ack"));
    assert.deepEqual([(await call(phone, "GET", `/sessions/${session.id}`)).json.session.messageCount, got.length], [0, 0]);
    assert.equal((await open.send("Sow it", allows([pear, HOME], [clover, HOME]), { attachments })).success, true);
    await until("the message", () => sentOn("Sow it").length > 0);
    assert.ok(sentOn("Sow it")[0]?.text.includes("seeds.txt"));
    await open.idle();
    // Sent again as its answer was lost, though the yes was taken back meanwhile: it is there already.
    assert.equal((await open.send("Sow it", NOTHING)).success, true);
    await open.idle();
    assert.equal(got.length, 1);
    open.close();
    // With the message in the request, as Siri does.
    const asked = await call(phone, "POST", `/workspaces/${farm}/sessions`, { prompt: "Mow it", sharing: allows([pear, HOME]) });
    refused(asked.json, clover, HOME);
    assert.equal((await call(phone, "POST", `/workspaces/${farm}/sessions`, { prompt: "Mow it", sharing: allows([clover, HOME]) })).json.prompted, true);
    await until("the other message", () => sentOn("Mow it").length > 0);
  } finally {
    await setDefault(global, null);
    await setDefault(farm, null);
  }
});

it("names, shows, checks and asks one and the same model in a project, whether it or a place above chose it", async () => {
  const [pear, clover] = [await model("pear"), await model("clover")];
  await setDefault(farm, null);
  const page = (await pi.phone(ann)).watch("oppi.place.page", farm);
  try {
    let count = 0;
    for (const [at, chosen, other] of [[global, pear, clover], [global, clover, pear], [farm, pear, clover]] as const) {
      assert.equal((await call(phone, "PUT", `/workspaces/${at}/session-defaults`, { model: chosen.id, thinking: "medium" })).status, 200);
      const { models: offered, defaults } = (await call(phone, "GET", `/models?place=${farm}`)).json;
      assert.deepEqual([defaults.model, defaults.thinking, (offered as Listed[]).find(({ isDefault }) => isDefault)?.id], [chosen.id, "medium", chosen.id]);
      const from = at === farm ? "Set here" : "From Global";
      await page.until(({ sections }) => (sections as { rows: { id: string; title?: string; subtitle?: string }[] }[] | undefined)?.some(({ rows }) => rows.some(({ id, title, subtitle }) => id === "defaults" && title?.split(" · ")[0] === chosen.name && subtitle === from)));
      // As the app makes it, by the model it shows, and as one that names none.
      for (const named of [{ model: defaults.model }, {}]) {
        const words = `Rake row ${(count += 1)}.`;
        const { session } = (await call(phone, "POST", `/workspaces/${farm}/sessions`, { thinking: defaults.thinking, ...named })).json;
        assert.equal(session.model, chosen.id);
        const open = await chat(session.id);
        refused(await open.send(words, allows([other, HOME])), chosen, HOME);
        assert.equal((await open.send(words, allows([chosen, HOME]))).success, true);
        const { model: answers } = await until(words, () => sentOn(words)[0]);
        assert.equal(`${chosen.provider}/${answers}`, chosen.id);
        await open.idle();
        open.close();
      }
    }
  } finally {
    await setDefault(global, null);
    await setDefault(farm, null);
  }
});

/** A chat with `model` that said hello, open on `by`. */
const talking = async ({ id }: Listed, by = phone) => {
  const { session } = (await call(by, "POST", `/workspaces/${farm}/sessions`, { model: id })).json;
  const open = await chat(session.id, farm, by);
  return { ...open, session: session.id as string };
};

it("checks each message at the address of that moment, however it is sent", async () => {
  const pear = await model("pear");
  const open = await talking(pear);
  assert.equal((await open.send("One", allows([pear, HOME]))).success, true);
  await until("One", () => sentOn("One")[0]?.host === HOME);
  await open.idle();
  await models(AWAY);
  await until("Orchard away", async () => (await model("pear")).endpointHost === AWAY);
  for (const type of ["prompt", "steer", "follow_up"]) refused(await open.send("Two", allows([pear, HOME]), { type }), pear, AWAY);
  // The whole chat goes with a compaction.
  refused(await open.say({ type: "compact", sharing: allows([pear, HOME]) }), pear, AWAY);
  assert.equal(got.length, 1);
  assert.equal((await open.send("Two", allows([pear, HOME, AWAY]))).success, true);
  assert.equal((await until("Two", () => sentOn("Two")[0])).host, AWAY);
  await open.idle();
  // A provider allowed at no host in particular, as one the app was told none of, is allowed at any.
  assert.equal((await open.send("Three", allows([pear]))).success, true);
  assert.equal((await open.send("Four", { providers: [{}] })).success, false);
  // Its requests name earlier words too: one that came late would count for the next test.
  await until("Three", () => sentOn("Three").length);
  await open.idle();
  open.close();
});

it("checks the model that answers next, also one chosen on the computer, and refuses in words when there is none", async () => {
  const [pear, clover] = [await model("pear"), await model("clover")];
  const open = await talking(pear);
  assert.equal((await open.send("One", allows([pear, HOME]))).success, true);
  await until("One", () => sentOn("One").length);
  await open.idle();
  const other = await talking(clover);
  const choices = await pi.as(ann, async (ctx) => Promise.all([open, other].map(async ({ session }) => (await openSession(ctx as Ctx, session)).agent.model.value)));
  const choose = (choice: (typeof choices)[number]) =>
    pi.as(ann, async (ctx) => {
      const { agent, conversation } = await openSession(ctx as Ctx, open.session);
      await agent.setModel!({ conversation, model: choice }, ctx);
    });
  await choose(choices[1]!);
  refused(await open.send("Two", allows([pear, HOME])), clover, HOME);
  assert.equal((await open.send("Two", allows([clover, HOME]))).success, true);
  assert.equal((await until("Two", () => sentOn("Two")[0])).model, "clover");
  await open.idle();
  // A running chat hears of the choice a moment later than the check: what was allowed is what answers, each time.
  for (const at of Array(12).keys()) {
    const [choice, next, host] = at % 2 ? [choices[1]!, clover, HOME] : [choices[0]!, pear, HOME];
    await choose(choice);
    assert.equal((await open.send(`Turn ${at}.`, allows([next, host]))).success, true);
    assert.equal(`${next.provider}/${(await until("its answer", () => sentOn(`Turn ${at}.`)[0])).model}`, next.id);
    await open.idle();
  }
  await file("models.json", { providers: {} });
  await until("no models", async () => !(await listed()).some(({ id }) => id === clover.id));
  const none = await open.send("Three", allows([pear, HOME], [clover, HOME]));
  assert.deepEqual([none.success, none.code, /isn't offered here any more.*Nothing was sent/.test(none.error)], [false, undefined, true]);
  assert.equal(sentOn("Three").length, 0);
  open.close();
  other.close();
});

it("goes by what each phone allowed", async () => {
  const pear = await model("pear");
  const second = await pair("Ann's iPad", phone);
  const one = await talking(pear);
  const two = await chat(one.session, farm, second);
  refused(await two.send("From the iPad", NOTHING), pear, HOME);
  assert.equal((await one.send("From the iPhone", allows([pear, HOME]))).success, true);
  await until("the iPhone's", () => sentOn("From the iPhone").length);
  await one.idle();
  // What the first sent says nothing for the second, by the same turn neither.
  refused(await two.send("From the iPhone", NOTHING), pear, HOME);
  assert.equal(sentOn("From the iPad").length, 0);
  one.close();
  two.close();
});

it("checks an answer to a question, over the chat and without it, but not a question ignored", async () => {
  const pear = await model("pear");
  const asks = (question: string) => ({ code: `return await tools.pi__things__workspace__ask(${JSON.stringify({ question })})` });
  scripts = { pear: [asks("Which bed?"), "Asked.", asks("Which day?"), "Asked.", asks("Ignored?"), "Asked."] };
  const open = await talking(pear);
  assert.equal((await open.send("One", allows([pear, HOME]))).success, true);
  const ask = async (question: string) => {
    const card = await open.heard((frame) => frame.type === "extension_ui_request" && JSON.stringify(frame).includes(question));
    return { type: "extension_ui_response", id: card.id as string };
  };
  const value = (words: string) => JSON.stringify({ q0: words });
  const bed = await ask("Which bed?");
  refused(await open.say({ ...bed, value: value("The left one"), sharing: NOTHING }), pear, HOME);
  assert.equal((await open.say({ ...bed, value: value("The left one"), sharing: allows([pear, HOME]) })).success, true);
  await until("the answer", () => sentOn("The left one").length);

  const day = await ask("Which day?");
  const command = (frame: object) => call(phone, "POST", `/sessions/${open.session}/command`, { ...day, requestId: "q1", ...frame });
  const [answer] = (await command({ value: value("On Monday"), sharing: NOTHING })).json.messages;
  refused(answer, pear, HOME);
  assert.deepEqual([answer.type, answer.command, answer.requestId, answer.success], ["command_result", "extension_ui_response", "q1", false]);
  assert.equal((await command({ value: value("On Monday"), sharing: allows([pear, HOME]) })).json.messages[0].success, true);
  await until("the day", () => sentOn("On Monday").length);
  assert.equal((await open.say({ ...(await ask("Ignored?")), cancelled: true, sharing: NOTHING })).success, true);
  open.close();
});

it("tells an app that says nothing of what is allowed to update, wherever an AI would get words, and lets it do the rest", async () => {
  const [pear, clover] = [await model("pear"), await model("clover")];
  scripts = { pear: [roams("Which bed?"), "Asked."] };
  const before = await sessions();
  const make = { model: pear.id, prompt: "Old words", launchIdempotencyKey: "old" };
  outdated((await call(phone, "POST", `/workspaces/${farm}/sessions`, make)).json);
  assert.equal(await sessions(), before);
  // The old share sheet's session goes with the refusal.
  const shared = await share("old share", "Old words", undefined);
  outdated(shared.result);
  assert.equal(await isThere(shared.id), false);

  const open = await talking(pear);
  for (const type of ["prompt", "steer", "follow_up"]) outdated(await open.send("Old words", undefined, { type }));
  for (const frame of [{ type: "compact" }, ...["set_model", "set_thinking_level"].map((type) => ({ type, level: "low", model: clover.id }))]) outdated(await open.say(frame));
  outdated((await call(phone, "POST", `/sessions/${open.session}/command`, { type: "prompt", message: "Old words", clientTurnId: "o" })).json.messages[0]);
  assert.equal((await open.say({ type: "set_thinking_level", level: "low" })).success, true);
  assert.equal((await open.send("One", allows([pear, HOME]))).success, true);
  const { id } = await open.heard((frame) => frame.type === "extension_ui_request");
  const answer = { type: "extension_ui_response", id, value: JSON.stringify({ q0: "Old words" }) };
  outdated(await open.say(answer));
  outdated((await call(phone, "POST", `/sessions/${open.session}/command`, answer)).json);
  assert.equal((await open.say({ ...answer, value: undefined, cancelled: true })).success, true);
  await open.idle();
  assert.equal(sentOn("Old words").length, 0);
  open.close();
});

/** An agent's call that asks, with Roam's own question or one of our kind. */
const roams = (question: string, choices?: string[]) => ({ code: `return await tools.pi__things__workspace__ask(${JSON.stringify({ question, ...(choices ? { choices } : {}) })})` });
const ours = (headline: string, labels: string[] = [], several = false) => ({ code: `return await tools.oppi__question__ask(${JSON.stringify({ questions: [{ headline, options: labels.map((label) => ({ label })), ...(several ? { several } : {}) }] })})` });
const waits = (request: string, who = ann) => pi.as(who, async (ctx) => (await readRequest(request, ctx as Ctx))?.canAnswer === true);
type Row = { id: string; title?: string; push?: string };
/** The phone's own screens socket, by which the refusal comes as the plugin says it. */
const screens = async () => {
  const frames: any[] = [];
  const socket = new WebSocket(`ws://127.0.0.1:${pi.server.port}${BASE}/screens/stream`, { headers: { authorization: `Bearer ${phone.token}` } } as never);
  socket.onmessage = ({ data }) => void frames.push(JSON.parse(String(data)));
  await until("the screens", () => socket.readyState === socket.OPEN);
  let count = 0;
  return {
    close: () => socket.close(),
    watch: (page: string) => {
      const watch = `w${(count += 1)}`;
      socket.send(JSON.stringify({ type: "watch", watch, entry: "oppi.inbox", scope: "server", page, v: 1 }));
      const value = () => frames.findLast((frame) => frame.type === "value" && frame.watch === watch)?.value;
      return {
        until: (is: (value: any) => unknown) => until(page, () => value() && is(value()) && value()),
        /** Only while no agent is at work: a late one may bring the provider no request at all. */
        act: (action: string, row?: string, values: object = {}, sharing?: object) =>
          patiently(
            "",
            () => {
              const call = `c${(count += 1)}`;
              socket.send(JSON.stringify({ type: "act", watch, call, action, ...(row ? { row } : {}), values: Object.entries(values).map(([field, value]) => ({ field, value })), ...(sharing ? { sharing } : {}) }));
              return until(`the result of ${action}`, () => frames.find((frame) => frame.type === "result" && frame.call === call));
            },
            ({ message }) => message,
          ),
      };
    },
  };
};
/** Request `request` in Ann's Inbox on the phone: the list, and its rows there. */
const inInbox = async (request: string) => {
  const held = await screens();
  const list = held.watch("list");
  const rowsOf = ({ sections = [] }: { sections?: { id: string; rows: Row[] }[] }) => sections.find(({ id }) => id === request)?.rows;
  return { held, list, rows: rowsOf(await list.until(rowsOf))! };
};
/** The answers in the Inbox that give an agent words or picks: by a tap in the list and on a page, for both kinds of question. */
const INBOX_ANSWERS = [
  { what: "a tap on a choice", asks: roams("Which bed?", ["The left", "The right"]), row: "The right" },
  { what: "written words", asks: roams("Which gate code?"), values: { answer: "Forty-seven eleven" } },
  { what: "a tap on an option", asks: ours("Which spade?", ["The old", "The new"]), row: "The new" },
  { what: "picks and a remark", asks: ours("Which seeds?", ["Leeks", "Beans"], true), values: { q0o1: true, q0words: "Half each" } },
];
for (const { what, asks, row, values } of INBOX_ANSWERS)
  it(`checks an answer in the Inbox: ${what}`, async () => {
    const [pear, clover] = [await model("pear"), await model("clover")];
    scripts = { pear: [asks, "Asked."] };
    const open = await talking(pear);
    await open.send("One", allows([pear, HOME]));
    const { id } = await open.heard(({ type }) => type === "extension_ui_request");
    await open.idle();
    const { held, list, rows } = await inInbox(id);
    const page = row === undefined ? held.watch(rows.at(-1)!.push!) : list;
    if (page !== list) await page.until(({ submit }) => submit);
    const send = (sharing?: object) => (row === undefined ? page.act("submit", undefined, values, sharing) : page.act("answer", rows.find(({ title }) => title === row)?.id, {}, sharing));
    const before = got.length;
    for (const sharing of [NOTHING, allows([pear, AWAY]), allows([clover, HOME])]) {
      const result = await send(sharing);
      assert.equal(result.ok, false);
      refused({ ...result, error: result.message }, pear, HOME);
    }
    assert.match(String((await send({ providers: "all" })).message), /Invalid payload/);
    // Nothing is kept of it: the question waits, here and in the chat.
    assert.deepEqual([await waits(id), got.length], [true, before]);
    assert.equal((await send(allows([pear, HOME]))).ok, true);
    assert.equal(await waits(id), false);
    await until("its agent told", () => got.length > before);
    const again = await send(NOTHING);
    assert.deepEqual([again.ok, again.code, again.sharingRequired, /already answered|no longer waits/.test(String(again.message))], [false, undefined, undefined, true]);
    open.close();
    held.close();
  });

it("asks nothing in the Inbox for a decline and for what a person asked, and tells an app without the field to update", async () => {
  const pear = await model("pear");
  scripts = { pear: [roams("Which row?", ["North", "South"]), "Asked."] };
  const asked = async () => {
    const open = await talking(pear);
    await open.send("One", allows([pear, HOME]));
    const { id } = await open.heard(({ type }) => type === "extension_ui_request");
    open.close();
    return { id: id as string, ...(await inInbox(id)) };
  };
  const old = await asked();
  outdated(await old.list.act("answer", old.rows.at(-1)?.id));
  assert.equal(await waits(old.id), true);
  assert.equal((await old.list.act("decline", old.rows[0]?.id)).ok, true);
  const declined = await asked();
  assert.equal((await declined.list.act("decline", declined.rows[0]?.id, {}, NOTHING)).ok, true);
  assert.deepEqual([await waits(old.id), await waits(declined.id)], [false, false]);
  const ben = await person(pi.server, { name: "Ben", in: [farm as never], role: "participant" }, context);
  const { request } = (await pi.at(ben, farm, (held, ctx) => held.raise({ type: "pi.things.question", input: { question: "Tea?", choices: ["Yes", "No"] }, why: "" }, ctx))) as { request: string };
  const his = await inInbox(request);
  assert.equal((await his.list.act("answer", his.rows.at(-1)?.id)).ok, true);
  for (const { held } of [old, declined, his]) held.close();
});

it("names no provider in the Inbox to one who may not answer, for an unknown question, or where Pi Roam hides who asks", async () => {
  const pear = await model("pear");
  scripts = { pear: [roams("Which shed?"), "Asked."] };
  const open = await talking(pear);
  await open.send("One", allows([pear, HOME]));
  const { id } = await open.heard(({ type }) => type === "extension_ui_request");
  const { held, rows } = await inInbox(id);
  const page = rows.at(-1)!.push!;
  const vic = await person(pi.server, { name: "Vic 3", in: [farm as never], role: "viewer" }, context);
  const tries = [(await pi.phone(vic)).watch("oppi.inbox", page), held.watch(page.replace(id, "nothing"))];
  for (const its of tries) {
    const result = await its.act("submit", undefined, { answer: "The red one" }, NOTHING);
    assert.deepEqual([result.ok, result.code, result.sharingRequired, result.message], [false, undefined, undefined, "This request is gone."]);
  }
  assert.equal(await waits(id), true);
  held.close();
  open.close();
  // The same words whatever was allowed, and the server isn't asked.
  const never = () => assert.fail("The server was asked.");
  for (const sharing of [NOTHING, allows([pear, HOME])])
    await assert.rejects(requireReplyAllowed(never as never, { asker: "Agent" } as never, "The red one", sharing, context as never), (error: Error) => !(error instanceof AiSharingRequiredError) && /can't tell you.*Nothing was sent/.test(error.message));
});

it("checks what a plugin says an answer in the Inbox starts, and gives it no answer before", async () => {
  const pear = await model("pear");
  const { thing: provider, model: name } = (await pi.server.host.root((root) => modelsIn(root as Ctx, farm as never, "new"), context)).find(({ id }) => id === pear.id)!;
  const plants = globalThis as { startsOfPlants?: (request: string, answer: string) => unknown };
  const asks = async () => {
    const { request } = await pi.server.host.root(async (root) =>
      raiseAsServer(await root.get(Things, {}), Question, { workspace: farm as never, input: { question: "The schedule failed.", choices: ["Run again", "Leave it"] }, why: "", by: { kind: "plugin", plugin: "acme.plants" as never }, to: [ann.person] }, root), context);
    const { held, list, rows } = await inInbox(request);
    return { request, held, give: (title: string, sharing?: object) => list.act("answer", rows.find((row) => row.title === title)?.id, {}, sharing) };
  };
  const asked: string[] = [];
  plants.startsOfPlants = (request, answer) => {
    asked.push(`${request} ${answer}`);
    return answer === "Run again" ? { place: farm, model: { provider, model: name } } : undefined;
  };
  try {
    const run = await asks();
    for (const sharing of [NOTHING, allows([pear, AWAY])]) {
      const result = await run.give("Run again", sharing);
      refused({ ...result, error: result.message }, pear, HOME);
      assert.deepEqual([result.ok, await waits(run.request)], [false, true]);
    }
    assert.equal((await run.give("Run again", allows([pear, HOME]))).ok, true);
    // Once for each of the three, and once more for one whose check was late.
    assert.deepEqual([await waits(run.request), asked.length >= 3, [...new Set(asked)]], [false, true, [`${run.request} Run again`]]);
    // An answer that starts nothing; and an app from before the field.
    const [leave, old] = [await asks(), await asks()];
    assert.equal((await leave.give("Leave it", NOTHING)).ok, true);
    outdated(await old.give("Run again"));
    assert.equal((await old.give("Leave it")).ok, true);
    // No word of what it starts, or a wrong one: no answer.
    const lost = await asks();
    for (const [says, words] of [[() => { throw new Error("The schedule is gone."); }, /^The schedule is gone\.$/], [async () => ({ place: farm }), /doesn't say which model.*Nothing was sent/]] as const) {
      plants.startsOfPlants = says;
      const { ok, code, message } = await lost.give("Run again", allows([pear, HOME]));
      assert.deepEqual([ok, code, words.test(String(message)), await waits(lost.request)], [false, undefined, true, true]);
    }
    delete plants.startsOfPlants;
    assert.equal((await lost.give("Run again", NOTHING)).ok, true);
    for (const { held } of [run, leave, old, lost]) held.close();
  } finally {
    delete plants.startsOfPlants;
  }
});

it("checks a subagent's question in the Inbox by the subagent's model", async () => {
  const [pear, clover] = [await model("pear"), await model("clover")];
  const helper = await talking(clover);
  const thing = await pi.as(ann, async (ctx) => (await openSession(ctx as Ctx, helper.session)).agent.model.value!);
  helper.close();
  scripts = {
    pear: [{ code: `return await tools.pi__subagents__tools__spawn(${JSON.stringify({ name: "digger", task: "Dig the pond", model: thing })})` }, "Noted."],
    clover: [roams("How deep?", ["A foot", "A yard"]), "Asked."],
  };
  const open = await talking(pear);
  await open.send("One", allows([pear, HOME]));
  const { id } = await open.heard(({ type }) => type === "extension_ui_request");
  const { held, list, rows } = await inInbox(id);
  // Two requests of each, and Pear's of what its subagent said.
  await until("both at rest", () => got.length === 5);
  const send = (sharing: object) => list.act("answer", rows.at(-1)?.id, {}, sharing);
  const result = await send(allows([pear, HOME]));
  refused({ ...result, error: result.message }, clover, HOME);
  assert.equal((await send(allows([clover, HOME]))).ok, true);
  held.close();
  open.close();
});

it("checks a subagent's chat by the subagent's model, not what the agent itself does", async () => {
  const [pear, clover] = [await model("pear"), await model("clover")];
  const helper = await talking(clover);
  const thing = await pi.as(ann, async (ctx) => (await openSession(ctx as Ctx, helper.session)).agent.model.value!);
  helper.close();
  scripts = { pear: [{ code: `return await tools.pi__subagents__tools__spawn(${JSON.stringify({ name: "scout", task: "Look at the fence", model: thing })})` }, "Noted."] };
  const open = await talking(pear);
  // Clover isn't allowed on this phone: that the agent gives it work is not the phone's doing.
  assert.equal((await open.send("One", allows([pear, HOME]))).success, true);
  await until("the subagent's work", () => sentOn("Look at the fence").some(({ model }) => model === "clover"));
  await open.idle();
  const conversation = await pi.as(ann, async (ctx) => {
    const { agent } = await openSession(ctx as Ctx, open.session);
    return (await untilWatch(agent.subagents, ({ rows }) => rows.length > 0, ctx)).rows[0]!.conversation;
  });
  const scout = await chat(`${open.session}.${conversation}`);
  refused(await scout.send("And the gate", allows([pear, HOME])), clover, HOME);
  assert.equal((await scout.send("And the gate", allows([clover, HOME]))).success, true);
  await until("the gate", () => sentOn("And the gate").some(({ model }) => model === "clover"));
  scout.close();
  open.close();
});

/** A value whose watch ends with its reader, as Pi Roam's do. */
const followed = <T>(value: T) => {
  const source = changing(value);
  const { watch } = source;
  const ending = async (ctx: Ctx) => ({ ...(await watch()), closed: new Promise((resolve) => ctx.abortSignal?.addEventListener("abort", () => resolve({ kind: "aborted" }), { once: true })) });
  return Object.assign(source, { watch: ending as never });
};

it("counts a model chosen a moment ago once the worker has it, and until then the one it has as well", async () => {
  const [old, chosen] = ["old", "chosen"].map((model) => ({ provider: "p", model }));
  const rows = (model: object | undefined) => ({ rows: model ? [{ conversation: "1", model }] : [] });
  const settings = followed(rows(chosen));
  let has: object | null = old;
  let worker = async () => ({ read: async () => has });
  const root = Object.assign(Object.create(context), { get: () => worker() }) as Ctx;
  const answering = (next?: object) => answeringModels(root, { session: "s", agent: { settings } } as never, "1" as never, next as never);
  assert.deepEqual(await answering(), [chosen, old]);
  const soon = answering();
  setTimeout(() => (has = chosen), 100);
  assert.deepEqual(await soon, [chosen]);
  // One nobody chose anything for goes by the one it has, and one about to get the default by that too.
  settings.set(rows(undefined));
  has = old;
  assert.deepEqual([await answering(), await answering(chosen)], [[old], [chosen, old]]);
  has = null;
  assert.deepEqual(await answering(chosen), [chosen]);
  // Never by the choice alone: the worker has none, or can't be asked.
  settings.set(rows(chosen));
  await assert.rejects(answering(), /still starting this chat. Nothing was sent/);
  worker = async () => Promise.reject(new Error("not served"));
  await assert.rejects(answering(), /still starting this chat. Nothing was sent/);
});

/** Entries of `models.json` for pi-ai's providers whose sign-in could say an address, each with a model at `host`. */
const moved = (host: string) => Object.fromEntries([["azure", "pond"], ["github-copilot", "moss"]].map(([name, id]) => [name, { baseUrl: at(host), apiKey: "made-up", models: [{ id, api: "openai-completions" }] }]));

it("names where a provider with settings and a key sends, and asks before it gets a message there", async () => {
  await models(HOME, HOME, moved(HOME));
  await until("both at home", async () => (await model("pond")).endpointHost === HOME && (await model("moss")).endpointHost === HOME);
  await models(HOME, HOME, moved(AWAY));
  await until("both away", async () => (await model("pond")).endpointHost === AWAY && (await model("moss")).endpointHost === AWAY);
  for (const name of ["pond", "moss"]) {
    const which = await model(name);
    const words = `By the ${name}`;
    const make = (sharing: object) => call(phone, "POST", `/workspaces/${farm}/sessions`, { model: which.id, prompt: words, sharing });
    refused((await make(allows([which, HOME]))).json, which, AWAY);
    const open = await talking(which);
    refused(await open.send(words, allows([which, HOME])), which, AWAY);
    assert.equal(sentOn(words).length, 0);
    // It would have come there: the worker gets the sign-in that is refused to others.
    assert.equal((await open.send(words, allows([which, AWAY]))).success, true);
    assert.equal((await until(words, () => sentOn(words)[0])).host, AWAY);
    await open.idle();
    open.close();
  }
});

it("asks in a chat by the address a sign-in leads to, also when its provider has settings", async () => {
  // Made and given settings above, so no list has its host.
  const [copilot] = (await listed()).filter(({ provider }) => provider === "github-copilot");
  assert.equal(copilot?.endpointHost, undefined);
  const open = await talking(copilot!);
  refused(await open.send("One", allows([copilot!, REPLACED_HOST])), copilot!, "api.business.githubcopilot.com");
  open.close();
  // The one address that says nothing is the one all of its models are defined with.
  const defined = (await loadProvider(SIGN_IN_NAMES_ADDRESS))!.getModels();
  assert.deepEqual([...new Set(defined.map(({ baseUrl }) => new URL(baseUrl).hostname))], [REPLACED_HOST]);
});

it("goes by the defined address when another plugin's provider doesn't give its sign-in", async () => {
  await pi.at(ann, GLOBAL, (held, ctx) => held.makeThing({ kind: "acme.hives.hive", name: "Hive", input: {} }, ctx));
  const { authorize } = hives;
  try {
    hives.authorize = async () => ({ auth: { apiKey: "made-up", baseUrl: "https://swarm.example/v1" } });
    assert.equal((await model("honey")).endpointHost, "swarm.example");
    hives.authorize = async () => Promise.reject(new Error("locked"));
    const honey = await model("honey");
    assert.equal(honey.endpointHost, "hive.example");
    refused((await call(phone, "POST", `/workspaces/${farm}/sessions`, { model: honey.id, prompt: "One", sharing: allows([honey, HOME]) })).json, honey, "hive.example");
  } finally {
    hives.authorize = authorize;
  }
});

it("answers within the app's wait when a sign-in hangs, and stops at once", async () => {
  const { authorize } = hives;
  const honey = await model("honey");
  const open = await talking(honey);
  const hangs = Promise.withResolvers<{ auth: object }>();
  try {
    hives.authorize = () => hangs.promise;
    const began = performance.now();
    const late = await open.sayOnce({ type: "prompt", message: "One", clientTurnId: "One", sharing: allows([honey]) });
    assert.deepEqual([late.success, late.code, /took too long.*Nothing was sent|too long to sign in. Nothing was sent/.test(late.error)], [false, undefined, true]);
    assert.ok(performance.now() - began < 3_700, `${performance.now() - began}`);
    // Two wait as the person stops: neither goes, and the stop waits for none.
    hives.asked = 0;
    const waiting = [open.send("Two", allows([honey])), open.send("Three", allows([honey]))];
    await until("the check", () => hives.asked > 0);
    const pressed = performance.now();
    assert.equal((await open.say({ type: "stop" })).success, true);
    assert.ok(performance.now() - pressed < 1_000, `${performance.now() - pressed}`);
    assert.deepEqual((await Promise.all(waiting)).map(({ error }) => error), Array(2).fill("Stopped. Nothing was sent."));
  } finally {
    hives.authorize = authorize;
    hangs.resolve({ auth: {} });
    open.close();
  }
});

it("waits for no other provider once the chosen model is listed, and no longer than its limit else", async () => {
  const complete = followed(false);
  const offers = { granted: new Set(["worker"]), complete, list: async () => [{ provider: "p", providerName: "Peas", models: [{ model: "green" }] }], definition: async () => ({}) };
  const recipients = { of: async () => ({ name: "Peas", host: "peas.example", destination: {} }) };
  const root = { get: async ({ name }: { name: string }) => (name === "pi.providers.session-models" ? offers : recipients) };
  const check = (model: string, sharing: any) => requireAllowed(((work: (root: never) => unknown) => work(Object.assign(Object.create(context), root) as never)) as never, sharing, { workspace: "w" as never, agents: "own" }, () => [{ provider: "p", model }], context as never);
  const began = performance.now();
  await check("green", { providers: [{ id: "peas", hosts: ["peas.example"] }] });
  await assert.rejects(check("green", NOTHING), AiSharingRequiredError);
  assert.ok(performance.now() - began < 1_000);
  // Nor does it pass over one that isn't listed for another that is.
  complete.set(true);
  const both = requireAllowed(((work: (root: never) => unknown) => work(Object.assign(Object.create(context), root) as never)) as never, { providers: [{ id: "peas" }] }, { workspace: "w" as never, agents: "own" }, () => [{ provider: "p", model: "green" }, { provider: "p", model: "gone" }], context as never);
  await assert.rejects(both, /isn't offered here any more.*Nothing was sent/);
  complete.set(false);
  await assert.rejects(check("yellow", NOTHING), /took too long.*Nothing was sent/);
  assert.ok(performance.now() - began < 3_700);
});

/** What the app's list says to `who`: how many of its models have a host. */
const hostsFor = (who: PagePerson, place?: string) =>
  pi.as(who, async (ctx) => {
    const asServer = (own: Ctx) => (work: (root: Ctx) => Promise<unknown>) => pi.server.host.root((root) => work(root as Ctx), own);
    const { models } = await defaultsRoutes(asServer as never)["GET /models"]!({ query: new URLSearchParams(place ? { place } : {}) } as never, ctx as Ctx);
    return (models as Listed[]).filter(({ endpointHost }) => endpointHost !== undefined).length;
  });
/** Runs `use` with the chat of `session` open as `who`. */
const as = (who: PagePerson, session: string, use: (say: (frame: object) => Promise<any>) => Promise<void>) =>
  pi.as(who, async (ctx) => {
    const frames: any[] = [];
    const socket = Object.assign(new EventEmitter(), { OPEN: 1, readyState: 1, bufferedAmount: 0, send: (words: string) => void frames.push(JSON.parse(words)) });
    await sessionSocket(socket as never, { params: { session } } as never, ctx as Ctx, "epoch", ((work: (root: Ctx) => Promise<unknown>) => pi.server.host.root((root) => work(root as Ctx), context)) as never, LOCAL);
    let calls = 0;
    await use((frame) =>
      patiently(
        wordsOf(frame),
        () => {
          const requestId = `v${(calls += 1)}`;
          socket.emit("message", JSON.stringify({ ...frame, requestId }));
          return until("an answer", () => frames.find((each) => each.type === "command_result" && each.requestId === requestId));
        },
        ({ error }) => error,
      ),
    );
    socket.readyState = 3;
    socket.emit("close");
  });

it("switches to no model that isn't allowed, while a message waits, and then by the same command", async () => {
  const [pear, clover] = [await model("pear"), await model("clover")];
  const open = await talking(pear);
  const now = async () => (await open.say({ type: "get_state" })) && open.frames.findLast(({ type }) => type === "state")?.session.model;
  const answers = Promise.withResolvers<void>();
  gate = answers.promise;
  try {
    assert.equal((await open.send("One", allows([pear, HOME]))).success, true);
    await until("One", () => sentOn("One").length);
    assert.equal((await open.send("Two", allows([pear, HOME]), { type: "follow_up" })).success, true);
    const change = { type: "set_model", model: clover.id };
    refused(await open.say({ ...change, sharing: allows([pear, HOME], [clover, AWAY]) }), clover, HOME);
    assert.equal(await now(), pear.id);
    assert.match(JSON.stringify((await open.say({ type: "get_queue" })).data), /"Two"/);
    answers.resolve();
    assert.equal((await until("Two", () => sentOn("Two")[0])).model, "pear");
    await open.idle();
    assert.ok(got.every(({ model }) => model === "pear"));

    // A level alone goes to nobody new, and neither does the model it has.
    assert.equal((await open.say({ type: "set_thinking_level", level: "low", sharing: NOTHING })).success, true);
    assert.equal((await open.say({ type: "set_model", model: pear.id, sharing: NOTHING })).success, true);
    assert.equal((await open.say({ ...change, sharing: allows([clover, HOME]) })).success, true);
    assert.equal((await open.send("Three", allows([clover, HOME]))).success, true);
    assert.equal((await until("Three", () => sentOn("Three")[0])).model, "clover");
    await open.idle();
  } finally {
    answers.resolve();
    open.close();
  }
});

it("lists hosts only for those who may start a session there", async () => {
  const vic = await person(pi.server, { name: "Vic", in: [farm as never], role: "viewer" }, context);
  const eve = await person(pi.server, { name: "Eve", in: [farm as never], role: "editor" }, context);
  assert.deepEqual([await hostsFor(vic), await hostsFor(vic, farm), await hostsFor(eve)], [0, 0, 0]);
  assert.ok((await hostsFor(eve, farm)) > 0);
  assert.ok((await hostsFor(ann)) > 0);
});

it("tells no address to one who may not act in a chat, and asks one who may", async () => {
  const vic = await person(pi.server, { name: "Vic 2", in: [farm as never], role: "viewer" }, context);
  const eve = await person(pi.server, { name: "Eve 2", in: [farm as never], role: "editor" }, context);
  const open = await talking(await model("pear"));
  await as(vic, open.session, async (say) => {
    for (const frame of [{ type: "compact" }, { type: "set_model", model: (await model("clover")).id }, { type: "prompt", message: "Hi", clientTurnId: "t" }, { type: "extension_ui_response", id: "nothing", value: "{}" }]) {
      const { success, code, sharingRequired } = await say({ ...frame, sharing: NOTHING });
      assert.deepEqual([frame.type, success, code, sharingRequired], [frame.type, false, undefined, undefined]);
    }
  });
  // One who may send and isn't told in the list is asked all the same, by name and host.
  await as(eve, open.session, async (say) => refused(await say({ type: "prompt", message: "Hi", clientTurnId: "t", sharing: NOTHING }), await model("pear"), HOME));
  open.close();
});

it("gives another plugin's route the same check, which tells no address to one who may not start a session there", async () => {
  const pear = await model("pear");
  const { thing: provider, model: name } = (await pi.server.host.root((root) => modelsIn(root as Ctx, farm as never, "new"), context)).find(({ id }) => id === pear.id)!;
  const answer: Parameters<typeof answerRoute>[0]["served"][number]["answer"] = async ({ json, requireAllowed: check }) => {
    await check(((await json()) as { sharing?: object }).sharing, { place: farm, model: { provider, model: name } });
    return { sent: true };
  };
  const routes = { features: new Set<string>(), served: [{ plugin: "acme.shelf", method: "POST", steps: ["", "shelf"], answer, own: false }] };
  const ask = (who: PagePerson, sharing?: object) =>
    patiently("", () => pi.as(who, (ctx) => answerRoute(routes, { method: "POST", query: "", json: async () => ({ sharing }) } as never, "/shelf", pi.server.host, ctx as Ctx)).catch((error: unknown) => error), String);
  const no = await ask(ann, NOTHING);
  assert.ok(no instanceof AiSharingRequiredError);
  refused(sharingRefusal(no), pear, HOME);
  assert.deepEqual(await ask(ann, allows([pear, HOME])), { sent: true });
  outdated({ error: (await ask(ann) as Error).message });
  const vic = await person(pi.server, { name: "Vic 3", in: [farm as never], role: "viewer" }, context);
  assert.match(String(await ask(vic, NOTHING)), /Your role here doesn't let you start a session here/);
});

it("says nothing of an answer to a question this chat doesn't have", async () => {
  scripts = { pear: [{ code: `return await tools.pi__things__workspace__ask({ question: "Which row?" })` }, "Asked."] };
  const pear = await model("pear");
  const [asking, other] = [await talking(pear), await talking(pear)];
  await asking.send("One", allows([pear, HOME]));
  const { id } = await asking.heard(({ type }) => type === "extension_ui_request");
  const answer = { type: "extension_ui_response", value: JSON.stringify({ q0: "This one" }), sharing: NOTHING };
  const results = [await other.say({ ...answer, id }), await asking.say({ ...answer, id: "nothing" })];
  for (const [chat, question] of [[other.session, id], [asking.session, "nothing"]]) results.push((await call(phone, "POST", `/sessions/${chat}/command`, { ...answer, id: question })).json);
  for (const { code, sharingRequired, error, messages } of results) assert.deepEqual([code, sharingRequired, messages, error], [undefined, undefined, undefined, "This question no longer waits for you."]);
  refused(await asking.say({ ...answer, id }), pear, HOME);
  asking.close();
  other.close();
});

it("knows a turn sent before by its conversation too", () => {
  const ctx = { principal: { signIn: "a" } } as never;
  markSent(ctx, "s", "1", "t");
  assert.deepEqual([sentBefore(ctx, "s", "1", "t"), sentBefore(ctx, "s", "2", "t"), sentBefore(ctx, "s", "1", "u")], [true, false, false]);
});

it("checks a new chat tried again by the model its session has by then", async () => {
  const [pear, clover] = [await model("pear"), await model("clover")];
  const make = (sharing: object, more: object = {}) => call(phone, "POST", `/workspaces/${farm}/sessions`, { prompt: "Rake it", model: pear.id, launchIdempotencyKey: "rake", sharing, ...more });
  const known = new Set((await pi.as(ann, (ctx) => sessionsNow(ctx as Ctx))).map(({ id }) => id));
  // Its session is made, and then the message fails.
  assert.equal((await make(allows([pear, HOME]), { attachments: [{ id: "gone", name: "gone.txt" }] })).status, 400);
  const left = (await pi.as(ann, (ctx) => sessionsNow(ctx as Ctx))).find(({ id }) => !known.has(id))!.id as string;
  const other = await talking(clover);
  await pi.as(ann, async (ctx) => {
    const { agent, conversation } = await openSession(ctx as Ctx, left);
    await agent.setModel!({ conversation, model: (await openSession(ctx as Ctx, other.session)).agent.model.value }, ctx);
  });
  other.close();
  refused((await make(allows([pear, HOME]))).json, clover, HOME);
  assert.equal(sentOn("Rake it").length, 0);
  assert.equal((await make(allows([pear, HOME], [clover, HOME]))).json.session.id, left);
  assert.equal((await until("the message", () => sentOn("Rake it")[0])).model, "clover");
});
