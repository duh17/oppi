import assert from "node:assert/strict";
import { generateKeyPairSync, type KeyObject, sign } from "node:crypto";
import { chmodSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, PI_WORKSPACE, Request, RequestInbox, type RequestView, until as untilWatch, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { OneThing, ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { ConversationChoice, SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { openSession, placeForNewSession } from "../phone/session.ts";
import { isGone } from "../phone/follow.ts";
import { owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider, testServer } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { AlertStore } from "../inbox/store.ts";
import { Devices } from "../phone/devices.ts";
import { PairDevice } from "../phone/pair-request.ts";
import { PairedPhones } from "../phone/phones.ts";
import { placesNow } from "../phone/places.ts";
import { BASE } from "../plugin.ts";
import { freePort } from "./port.ts";
import { ALLOWED, GLOBAL, phonePort, type Roam, roam } from "./roam.ts";

// Scripted devices on a real Pi Roam's port, by the app's own calls.

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const until = async <T>(what: string, is: () => T | Promise<T>): Promise<NonNullable<T>> => {
  for (const end = Date.now() + 20_000; ; await wait(20)) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};

before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);
  const global = await pi.at(ann, GLOBAL, async (held) => (held as unknown as { info: { value: { workspace: string } } }).info.value.workspace);
  eve = await person(pi.server, { name: "Eve", in: [global as never], role: "admin" }, context);
  await phonePort(pi.server);
});
/** Where a new session of Global is made. */
const inGlobal = async () => `/workspaces/${[...(await pi.as(ann, placesNow)).keys()][0]}/sessions`;
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const invite = async (): Promise<string> => {
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await until("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const envelope = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  return JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString()).pairingToken;
};
let addresses = 0;
function scripted(deviceName: string, address = `100.64.0.${(addresses += 1)}`) {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
  let token = "";
  let waiting: JsonRecord = {};
  const call = async (method: string, path: string, body?: object) => {
    const answer = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}`, {
      method,
      headers: { "content-type": "application/json", "x-oppi-from": address, ...(token ? { authorization: `Bearer ${token}` } : {}) },
      ...(body ? { body: JSON.stringify(body) } : {}),
    });
    return { status: answer.status, json: (await answer.json().catch(() => undefined)) as any };
  };
  const taken = ({ status, json }: Awaited<ReturnType<typeof call>>) => {
    if (status === 200) token = json.accessToken;
    return status;
  };
  return {
    address,
    call,
    pair: async (pairingToken: string, more: object = {}) => {
      const answer = await call("POST", "/pair", { pairingToken, deviceName, devicePublicKey: { kty, crv, x, y }, ...more });
      if (answer.status === 202) waiting = answer.json;
      return taken(answer);
    },
    poll: async () => taken(await call("POST", "/pair/approval-status", { approvalId: waiting.approvalId, pendingToken: waiting.pendingToken })),
    get waiting() {
      return waiting;
    },
    cancel: (pendingToken: unknown = waiting.pendingToken, approvalId: unknown = waiting.approvalId) => call("POST", "/pair/approval-cancel", { approvalId, pendingToken }),
    approvals: async (): Promise<JsonRecord[]> => (await call("GET", "/auth/pairing-approvals")).json.approvals,
    yes: ({ id, keyThumbprint }: JsonRecord, key = privateKey) =>
      call("POST", `/auth/pairing-approvals/${id}/approve`, { signature: sign("sha256", Buffer.from(`oppi:pair-approve:v1.${id}.${keyThumbprint}`), { key, dsaEncoding: "ieee-p1363" }).toString("base64url") }),
    no: ({ id }: JsonRecord) => call("POST", `/auth/pairing-approvals/${id}/deny`, {}),
    /** The entries of its sidebar. */
    sidebar: async () => ((await call("GET", "/server/info")).json.sidebar as { title: string }[]).map(({ title }) => title),
    open: async (path: string) => {
      const frames: any[] = [];
      const socket = new WebSocket(`ws://127.0.0.1:${pi.server.port}${BASE}${path}`, { headers: { authorization: `Bearer ${token}` } } as never);
      socket.onmessage = ({ data }) => void frames.push(JSON.parse(String(data)));
      await new Promise((resolve, reject) => {
        socket.onopen = resolve;
        socket.onerror = reject;
      });
      return { frames, send: (frame: object) => socket.send(JSON.stringify(frame)), close: () => socket.close() };
    },
  };
}
/** Asks for `device` as it does itself, until it is told `status`. */
const told = async (device: ReturnType<typeof scripted>, status: number) => {
  for (let tries = 0; tries < 60; tries += 1, await wait(300)) if ((await device.poll()) === status) return true;
  return false;
};
const requests = (by = ann): Promise<readonly RequestView[]> =>
  pi.as(by, async (ctx) => (await (await ctx.get(RequestInbox, {})).actionablePage({ limit: 100 }, ctx)).rows.filter(({ type }) => type === PairDevice.name));
const asked = (device: string) => until(`the desktop's question about ${device}`, async () => (await requests()).find(({ input }) => (input as JsonRecord).device === device));
/** What Roam's History says became of the desktop's question about `device`, once it is there. */
const ended = async (device: string) => {
  const { outcome } = await until(`the end of the question about ${device}`, () =>
    pi.as(ann, async (ctx) => (await (await ctx.get(RequestInbox, {})).page({ closed: true, limit: 100 }, ctx)).rows.find(({ type, input }) => type === PairDevice.name && (input as JsonRecord).device === device)));
  return [outcome?.kind, (outcome as { why?: string } | null)?.why];
};
const respond = (request: RequestView["request"], work: "answer" | "decline", by = ann) =>
  pi.as(by, async (ctx) => {
    const held = withTicks(await ctx.get(Request, { request }), "respond");
    if (held === undefined) throw new Error("not given");
    await (work === "answer" ? held.answer({ answer: {} }, ctx as Ctx) : held.decline({}, ctx as Ctx));
  });

const phone = scripted("Ann's iPhone");

it("pairs the first alone, and the next once the first says yes in the app's own sheet", async () => {
  assert.equal(await phone.pair(await invite()), 200);
  assert.equal((await phone.call("GET", "/server/info")).json.capabilities.surfaces.pairingApprovals, true);
  const events = await phone.open("/app/events/stream");
  const tablet = scripted("Ann's iPad");
  const pairingToken = await invite();
  assert.equal(await tablet.pair(pairingToken), 202);
  assert.deepEqual([tablet.waiting.status, await tablet.poll(), await scripted("Second", tablet.address).pair(pairingToken)], ["approval_required", 202, 401]);
  const { approval } = await until("the sheet's event", () => events.frames.find(({ type }) => type === "pairing_approval_requested"));
  assert.deepEqual(await phone.approvals(), [approval]);
  assert.deepEqual([approval.deviceName, approval.method, approval.id], ["Ann's iPad", "invite", tablet.waiting.approvalId]);
  assert.match(approval.source, new RegExp(`^${tablet.address} · Code \\d{6}$`));
  // Nobody without a paired phone's token, not even who waits; and no other key.
  assert.deepEqual([(await tablet.yes(approval)).status, (await phone.yes(approval, generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey)).status, await tablet.poll()], [401, 401, 202]);
  assert.equal((await phone.yes(approval)).status, 200);
  await until("the sheet's end", () => events.frames.some(({ type, outcome }) => type === "pairing_approval_settled" && outcome === "approved"));
  assert.equal(await tablet.poll(), 200);

  // Paired: the first hears of it in its sidebar, without a relay, and the new one not of itself.
  await until("the sidebar's event", () => events.frames.some(({ type }) => type === "features_changed"));
  assert.deepEqual([(await phone.sidebar()).includes("New Device Paired"), (await tablet.sidebar()).includes("New Device Paired")], [true, false]);
  const screens = await phone.open("/screens/stream");
  screens.send({ type: "watch", watch: "w", entry: "oppi.new-devices", scope: "server", page: "list", v: 1 });
  const { value } = await until("its page", () => screens.frames.find(({ type }) => type === "value"));
  assert.deepEqual(value.sections[0].rows.map(({ title }: JsonRecord) => title), ["Ann's iPad"]);
  screens.send({ type: "act", watch: "w", call: "c", action: "seen", row: value.sections[1].rows[0].id });
  assert.equal((await until("its OK", () => screens.frames.find(({ type }) => type === "result"))).ok, true);
  assert.equal((await phone.sidebar()).includes("New Device Paired"), false);
  screens.close();
  events.close();
});

it("tells a paired device whether the one that waits shows its code", async () => {
  const events = await phone.open("/app/events/stream");
  for (const shows of [true, false]) {
    const device = scripted(shows ? "Shows it" : "Shows none");
    assert.equal(await device.pair(await invite(), shows ? { showsApprovalCode: true } : {}), 202);
    const { approval } = await until("the sheet's event", () => events.frames.find((frame) => frame.type === "pairing_approval_requested" && frame.approval.id === device.waiting.approvalId));
    assert.equal(approval.showsCode, shows);
    assert.deepEqual(await phone.approvals(), [approval]);
    assert.equal((await phone.no(approval)).status, 200);
  }
  events.close();
});

it("keeps out a device a paired one denies", async () => {
  const stranger = scripted("Stranger");
  assert.equal(await stranger.pair(await invite()), 202);
  const [approval, ...more] = await phone.approvals();
  assert.deepEqual([approval?.deviceName, more], ["Stranger", []]);
  assert.equal((await phone.no(approval!)).status, 200);
  assert.deepEqual([await stranger.poll(), (await phone.yes(approval!)).status, await phone.approvals()], [403, 404, []]);
});

it("lets the owner say it at the desktop, by a request of theirs alone", async () => {
  const [lost, refused] = [scripted("Bought anew"), scripted("Refused")];
  assert.equal(await lost.pair(await invite()), 202);
  const request = await asked("Bought anew");
  const [approval] = await phone.approvals();
  assert.equal((request.input as JsonRecord).from, approval?.source);
  assert.match(request.description, /^[\d.]+ · Code \d{6}: pair “Bought anew” with this Pi\?$/);
  // Another admin of this Pi doesn't get it, nor do a session's agents.
  assert.deepEqual(await requests(eve), []);
  await assert.rejects(respond(request.request, "answer", eve));
  await assert.rejects(pi.as({ kind: "worker", session: "s" } as never, (ctx) => ctx.get(Request, { request: request.request })));
  assert.equal(await lost.poll(), 202);
  await respond(request.request, "answer");
  assert.ok(await told(lost, 200));

  assert.equal(await refused.pair(await invite()), 202);
  await respond((await asked("Refused")).request, "decline");
  assert.ok(await told(refused, 403));
});

it("takes the question from the desktop as soon as a paired phone answers it", async () => {
  const allowed = scripted("Allowed there");
  assert.equal(await allowed.pair(await invite()), 202);
  await asked("Allowed there");
  assert.equal((await phone.yes((await phone.approvals())[0]!)).status, 200);
  assert.deepEqual(await ended("Allowed there"), ["resolved", undefined]);
  assert.equal(await allowed.poll(), 200);

  const denied = scripted("Denied there");
  assert.equal(await denied.pair(await invite()), 202);
  await asked("Denied there");
  await phone.no((await phone.approvals())[0]!);
  assert.deepEqual(await ended("Denied there"), ["declined", "Declined on a paired device."]);
  assert.equal(await denied.poll(), 403);
});

it("asks nobody any more about a device that takes its request back", async () => {
  const events = await phone.open("/app/events/stream");
  const gone = scripted("Gave up");
  assert.equal(await gone.pair(await invite()), 202);
  await asked("Gave up");
  const [approval] = await phone.approvals();
  assert.deepEqual(await gone.cancel(), { status: 200, json: { ok: true } });
  await until("the sheet's end", () => events.frames.some(({ type, approvalId, outcome }) => type === "pairing_approval_settled" && approvalId === approval!.id && outcome === "expired"));
  assert.deepEqual(await ended("Gave up"), ["declined", "The device stopped asking."]);
  assert.deepEqual([await phone.approvals(), (await phone.yes(approval!)).status, await gone.poll()], [[], 404, 410]);

  // Before the question stands at the desktop.
  const quick = scripted("Gave up at once");
  assert.equal(await quick.pair(await invite()), 202);
  await quick.cancel();
  assert.deepEqual(await ended("Gave up at once"), ["declined", "The device stopped asking."]);
  events.close();
});

it("keeps no device of a request taken back as its yes arrives", async () => {
  const signInsOf = (device: string) => pi.server.host.root(async (ctx) => (await (await ctx.get(SignIns, {})).rows.ofIdentity.page({ provider: "oppi.mobile", subject: device }, 1, ctx)).items.length, context);
  const paired = async () => (await pi.server.host.registry(PairedPhones, context)).value!.map(({ called }) => called);
  const before = await paired();

  const early = scripted("Yes, uncollected");
  assert.equal(await early.pair(await invite()), 202);
  assert.equal((await phone.yes((await phone.approvals())[0]!)).status, 200);
  await early.cancel();
  assert.equal(await early.poll(), 410);

  // Its answer was on the way, or had come: either way no phone stays, nor its sign-in in Roam.
  for (const arrived of [true, false]) {
    const late = scripted(`Yes, ${arrived ? "collected" : "on the way"}`);
    assert.equal(await late.pair(await invite()), 202);
    assert.equal((await phone.yes((await phone.approvals())[0]!)).status, 200);
    const { approvalId, pendingToken } = late.waiting;
    const answer = late.call("POST", "/pair/approval-status", { approvalId, pendingToken });
    if (arrived) await answer;
    await late.cancel("pw_wrong");
    assert.deepEqual(await late.cancel(), { status: 200, json: { ok: true } });
    const { status, json } = await answer;
    if (status === 200) {
      assert.equal(await signInsOf(json.deviceId), 0);
      const { status: refused } = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}/me`, { headers: { authorization: `Bearer ${json.accessToken}` } });
      assert.equal(refused, 401);
    } else assert.equal(status, 410);
  }
  assert.deepEqual(await paired(), before);
});

it("tells a stranger nothing by taking requests back, and allows ten a minute", async () => {
  const [device, stranger] = [scripted("Still waiting"), scripted("Stranger")];
  assert.equal(await device.pair(await invite()), 202);
  const { approvalId, pendingToken } = device.waiting;
  const settled = scripted("Settled");
  assert.equal(await settled.pair(await invite()), 202);
  await phone.no((await phone.approvals()).find(({ id }) => id === settled.waiting.approvalId)!);
  const same = { status: 200, json: { ok: true } };
  for (const [token, id] of [["pw_none", "pa_none"], ["pw_none", approvalId], [settled.waiting.pendingToken, approvalId], [settled.waiting.pendingToken, settled.waiting.approvalId], ["", ""]])
    assert.deepEqual(await stranger.cancel(token, id), same);
  assert.equal((await stranger.call("POST", "/pair/approval-cancel", { approvalId })).status, 400);
  for (let tries = 6; tries < 10; tries += 1) assert.deepEqual(await stranger.cancel("pw_none", approvalId), same);
  // The right token fares no better.
  assert.equal((await stranger.cancel(pendingToken, approvalId)).status, 429);
  assert.deepEqual([await device.poll(), await settled.poll()], [202, 403]);
  await device.cancel();
  assert.equal(await device.poll(), 410);
});

it("puts no dot on Global for a device that waits: the app's sheet asks about it", async () => {
  const waiting = scripted("Waiting");
  assert.equal(await waiting.pair(await invite()), 202);
  await asked("Waiting");
  const tree = (await pi.phone(ann)).watch("oppi.places", "tree");
  const { places } = await tree.until((value) => value.places);
  assert.deepEqual(places.filter(({ waiting }: JsonRecord) => waiting !== undefined), []);
});

it("makes a project from the app's New Workspace, in a folder it helps to find", async () => {
  mkdirSync(join(pi.server.home, "code", "orchard"), { recursive: true });
  const get = async (path: string) => (await phone.call("GET", path)).json;
  assert.deepEqual((await get("/host/directories")).directories.map(({ path }: JsonRecord) => path), ["~/code/orchard"]);
  assert.deepEqual((await get("/host/path/completions?prefix=~/code/or&limit=8")).completions, [{ name: "orchard", path: "~/code/orchard" }]);
  const { status } = await get("/host/path/status?path=~/code/orchard");
  assert.deepEqual([status.path, status.exists, status.isDirectory, status.issue], ["~/code/orchard", true, true, undefined]);
  assert.equal((await get("/host/path/status?path=~/code/none")).status.issue, "missing");
  const made = (await phone.call("POST", "/host/path/create", { path: "~/code/barn", confirmed: true })).json;
  assert.deepEqual([made.created, made.status.isDirectory], [true, true]);

  const project = await phone.call("POST", "/workspaces", { name: "Orchard", hostMount: "~/code/orchard" });
  assert.deepEqual([project.status, project.json.workspace.name], [201, "Orchard"]);
  assert.ok((await get("/workspaces")).workspaces.some(({ id, name }: JsonRecord) => id === project.json.workspace.id && name === "Orchard"));
  // What it can't make it says in words the sheet shows.
  for (const [body, words] of [[{ name: "Barn" }, /Choose a folder/], [{ name: " ", hostMount: "~/code" }, /needs a name/], [{ name: "Barn", hostMount: "~/code/none" }, /./]] as const) {
    const refused = await phone.call("POST", "/workspaces", body);
    assert.equal(refused.status, 400);
    assert.match(refused.json.error, words);
  }
});

it("says what the app is to hide, and why to a build that asks all the same", async () => {
  const { surfaces } = (await phone.call("GET", "/server/info")).json.capabilities;
  assert.deepEqual([surfaces.files, surfaces.hostFiles, surfaces.git, surfaces.sessionOutline], [true, false, false, true]);
  for (const path of ["/host/contents/"]) {
    const { status, json } = await phone.call("GET", path);
    assert.deepEqual([path, status, json.error === "Not found"], [path, 404, false]);
  }
});

it("answers /auth/devices with a complete user-facing explanation", async () => {
  const devicesRes = await phone.call("GET", "/auth/devices");
  assert.equal(devicesRes.status, 404);
  assert.notEqual(devicesRes.json.error, "Not found");
  assert.match(devicesRes.json.error, /Sign-ins and security/i);
});

it("says which models can't think, marks the default, and uses it when a session starts without one", async () => {
  // With no model provider at all, creating a prompted session without a model refuses with the expected words.
  const noModelPrompt = await phone.call("POST", await inGlobal(), { prompt: "Hi", sharing: ALLOWED });
  assert.equal(noModelPrompt.status, 400);
  assert.equal(noModelPrompt.json.error, "Choose a model first.");

  const [global] = (await pi.as(ann, placesNow)).keys();
  await testModelProvider(pi.server, { workspace: global as never, by: ann as never, name: "Faux" }, context);
  const { models } = (await phone.call("GET", "/models")).json;
  assert.deepEqual(
    models.map(({ id, thinkingLevels, isDefault }: JsonRecord) => [id, thinkingLevels, isDefault]),
    [
      ["faux/faux-1", ["off"], true],
      ["faux/faux-thinking", undefined, undefined],
    ],
  );
  // Creating a session without an explicit model uses the same default model.
  const created = await phone.call("POST", await inGlobal(), {});
  assert.equal(created.status, 201);
  assert.equal(created.json.session.model, "faux/faux-1");
});

it("refuses POST /workspaces/:workspace/sessions with 404 for an unavailable place before touching server models", async () => {
  // Unknown workspace: must fail place check as the person (404) before reading server models (not 400 "Pi Roam has no model ...").
  const bogus = await phone.call("POST", "/workspaces/ws_not_a_real_place/sessions", { model: "nonexistent/model" });
  assert.deepEqual([bogus.status, bogus.json.error], [404, "Not found"]);
  const plain = await phone.call("POST", "/workspaces/ws_not_a_real_place/sessions", {});
  assert.deepEqual([plain.status, plain.json.error], [404, "Not found"]);

  // A person without access to a real project (or only viewer role) is also refused before server-privileged reads.
  const secret = (
    await pi.at(eve, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Eve Secret", input: { folder: pi.server.home } }, ctx))
  ).workspace;
  const outsider = await person(pi.server, { name: "Outsider", in: [] }, context);
  await assert.rejects(
    () => pi.as(outsider, (ctx) => placeForNewSession(ctx, secret)),
    (error) => isGone(error),
  );
  const viewer = await person(pi.server, { name: "Viewer", in: [secret as never], role: "viewer" }, context);
  await assert.rejects(
    () => pi.as(viewer, (ctx) => placeForNewSession(ctx, secret)),
    /start a session here/,
  );
});

it("lists the model providers in use by their own names, under the ids their models have", async () => {
  const { status, json } = await phone.call("GET", "/provider-auth/status?endpoints=1");
  assert.equal(status, 200);
  assert.deepEqual(json.providers, [{ id: "faux", name: "Faux", supportsApiKey: false, authenticated: true }]);
  assert.equal((await scripted("Stranger").call("GET", "/provider-auth/status")).status, 401);
});

it("applies the requested thinking level over a configured Session defaults model", async () => {
  const [global] = (await pi.as(ann, placesNow)).keys();
  const provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, name: "Thinker" }, context);
  const thing = await pi.server.host.root(
    async (root) => untilWatch((await root.get(OneThing, { kind: SessionDefaultsKind.name })).thing, (id) => id !== "", root),
    context,
  );
  await pi.as(ann, async (ctx) => {
    const defaults = await ctx.get(SessionDefaultsKind.contract, { workspace: PI_WORKSPACE, thing: thing as never });
    await defaults.setFields?.({ model: { provider, model: "faux-thinking", thinking: "low" } as never }, ctx);
  });

  // Request naming thinking: "high" overrides the configured default's "low".
  const overridden = await phone.call("POST", await inGlobal(), { thinking: "high" });
  assert.equal(overridden.status, 201);
  const overriddenChoice = await pi.as(ann, async (ctx) => {
    const open = await openSession(ctx, overridden.json.session.id);
    return (await ctx.get(ConversationChoice, { session: open.session, conversation: open.conversation })).model.value;
  });
  assert.equal(overriddenChoice?.model, "faux-thinking");
  assert.equal(overriddenChoice?.thinking, "high");

  // Request omitting thinking preserves the configured default's "low".
  const kept = await phone.call("POST", await inGlobal(), {});
  assert.equal(kept.status, 201);
  const keptChoice = await pi.as(ann, async (ctx) => {
    const open = await openSession(ctx, kept.json.session.id);
    return (await ctx.get(ConversationChoice, { session: open.session, conversation: open.conversation })).model.value;
  });
  assert.equal(keptChoice?.model, "faux-thinking");
  assert.equal(keptChoice?.thinking, "low");

  // Restore defaults so later tests stay clean.
  await pi.as(ann, async (ctx) => {
    const defaults = await ctx.get(SessionDefaultsKind.contract, { workspace: PI_WORKSPACE, thing: thing as never });
    await defaults.setFields?.({ model: null }, ctx);
  });
});

it("renames a session over HTTP command without an open chat socket", async () => {
  const created = await phone.call("POST", await inGlobal(), { name: "Before Rename" });
  assert.equal(created.status, 201);
  const id = created.json.session.id as string;

  const renamed = await phone.call("POST", `/workspaces/global/sessions/${id}/command`, {
    type: "set_session_name",
    name: "After Rename",
    requestId: "req-rename-1",
  });
  assert.equal(renamed.status, 200);
  assert.deepEqual(renamed.json.messages, [{ type: "command_result", command: "set_session_name", success: true, requestId: "req-rename-1" }]);

  const loaded = await phone.call("GET", `/sessions/${id}`);
  assert.equal(loaded.status, 200);
  assert.equal(loaded.json.session.name, "After Rename");
});

it("makes one session of two tries under one key, and another for other words, another key or none", async () => {
  await phone.call("GET", "/models");
  const make = async (body: JsonRecord) => (await phone.call("POST", await inGlobal(), body)).json.session.id as string;
  const share = { sharing: ALLOWED, prompt: "Only once, please", launchIdempotencyKey: "share-1" };
  // Beside each other, and later.
  const [first, second] = await Promise.all([make(share), make(share)]);
  assert.deepEqual([second, await make(share)], [first, first]);
  const others = [await make({ ...share, prompt: "Something else" }), await make({ ...share, launchIdempotencyKey: "share-2" }), await make({ ...share, launchIdempotencyKey: undefined }), await make({ ...share, launchIdempotencyKey: undefined })];
  assert.equal(new Set([first, ...others]).size, 5);
  // One that failed is tried anew, not refused for good.
  const bad = { ...share, launchIdempotencyKey: "share-3", model: "faux/none" };
  for (let tries = 0; tries < 2; tries += 1) assert.notEqual((await phone.call("POST", await inGlobal(), bad)).status, 201);
});

it("takes ten tries a minute from one address, and others go on", async () => {
  const guesser = scripted("Guesser");
  const tries = await Promise.all(Array.from({ length: 10 }, () => guesser.pair("pt_wrong")));
  assert.deepEqual([...new Set(tries)], [401]);
  const right = await invite();
  assert.equal(await guesser.pair(right), 429);
  assert.equal(await scripted("Other").pair(right), 202);
});

it("limits /auth/challenge per address without blocking other addresses", async () => {
  const caller = scripted("Prober", "100.64.9.1");
  const other = scripted("OtherProber", "100.64.9.2");
  const firstEight = await Promise.all(Array.from({ length: 8 }, () => caller.call("POST", "/auth/challenge", { deviceId: "dev_missing" })));
  assert.deepEqual([...new Set(firstEight.map(({ status }) => status))], [404]);
  assert.equal((await caller.call("POST", "/auth/challenge", { deviceId: "dev_missing" })).status, 429);
  assert.equal((await other.call("POST", "/auth/challenge", { deviceId: "dev_missing" })).status, 404);
});

it("caps pairing bursts globally even when requests spoof distinct source addresses", async () => {
  const statuses: number[] = [];
  for (let i = 1; i <= 45; i += 1) {
    statuses.push(await scripted(`Spoof-${i}`, `10.200.0.${i}`).pair("pt_wrong"));
  }
  assert.ok(statuses.includes(429), `expected global 429 burst cap across distinct IPs, got ${JSON.stringify(statuses)}`);
});

it("tells the owner when state is locked on startup and recovers by itself once readable", async () => {
  const root = mkdtempSync(join(tmpdir(), "oppi-roam-locked-srv-"));
  const dataDir = join(root, "data");
  const stateDir = join(dataDir, "oppi.mobile");
  const pluginDir = join(root, "oppi");
  cpSync(join(import.meta.dirname, ".."), pluginDir, { recursive: true, filter: (p) => !/\/(node_modules|test|scripts)$/.test(p) });
  mkdirSync(dataDir, { recursive: true });
  const initial = new Devices(stateDir);
  const originalFingerprint = initial.identity.fingerprint;
  new AlertStore(join(stateDir, "alerts.json")).want("p1", "requests", { since: 1 });
  const port = await freePort();
  writeFileSync(join(dataDir, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port }), { mode: 0o600 });
  writeFileSync(join(dataDir, "oppi.mobile.alerts.json"), JSON.stringify({ relay: "http://127.0.0.1:9999" }), { mode: 0o600 });
  chmodSync(stateDir, 0o000);
  let server: Awaited<ReturnType<typeof testServer>> | undefined;
  try {
    server = await testServer({ dataDir, plugins: [resolve(pluginDir)] }, context);
    const runtime = (await server.host.registry(ServerRuntime, context)).value;
    const report = await runtime.config.check(context);
    const phoneReport = report.files.find((f) => f.name === "oppi.mobile.json");
    const alertsReport = report.files.find((f) => f.name === "oppi.mobile.alerts.json");
    assert.ok(phoneReport?.entries.some((e) => e.status === "not-applied" && /locked|readable/i.test(e.text)));
    assert.ok(alertsReport?.entries.some((e) => e.status === "not-applied" && /locked|readable/i.test(e.text)));
    const pairCmd = (await server.host.registry(ServerCommands, context)).value.get("oppi-pair");
    await assert.rejects(() => pairCmd!.run(context), /locked|readable/i);

    // Unlock the Mac / folder: recovers automatically without restart, keeping original identity!
    chmodSync(stateDir, 0o700);
    const result = (await pairCmd!.run(context)) as { url: string };
    const envelope = JSON.parse(Buffer.from(new URL(result.url).searchParams.get("invite") ?? "", "base64url").toString());
    const payload = JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString());
    assert.equal(payload.fingerprint, originalFingerprint);

    await until("config reports clear after unlock", async () => {
      const checked = await runtime.config.check(context);
      const p = checked.files.find((f) => f.name === "oppi.mobile.json");
      const a = checked.files.find((f) => f.name === "oppi.mobile.alerts.json");
      return p?.entries.length === 0 && a?.entries.length === 0;
    });
  } finally {
    try { chmodSync(stateDir, 0o700); } catch {}
    await server?.close(context);
    rmSync(root, { recursive: true, force: true });
  }
});

it("keeps PairedPhones undefined while devices.json is unreadable and runs endMissing after late load", async () => {
  const root = mkdtempSync(join(tmpdir(), "oppi-roam-unlock-race-"));
  const dataDir = join(root, "data");
  const stateDir = join(dataDir, "oppi.mobile");
  const pluginDir = join(root, "oppi");
  cpSync(join(import.meta.dirname, ".."), pluginDir, { recursive: true, filter: (p) => !/\/(node_modules|test|scripts)$/.test(p) });
  mkdirSync(dataDir, { recursive: true });

  // Pre-seed two paired phones (one whose sign-in will be absent -> revoked while locked) and a push registration.
  const devicesFile = join(stateDir, "devices.json");
  const alertsFile = join(stateDir, "alerts.json");
  const seeded = new Devices(stateDir);
  const { publicKey: k1 } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk1 = k1.export({ format: "jwk" });
  const addr = { url: "https://pi.example", port: 0 };
  const tokOf = (url: string) => JSON.parse(Buffer.from(JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString()).signedPayload, "base64url").toString()).pairingToken;
  const p1 = await seeded.pair({ pairingToken: tokOf(seeded.invite(addr, "Pi").url), devicePublicKey: jwk1, deviceName: "Phone 1", from: "127.0.0.1" }, async () => ({
    person: "p-owner" as never,
    name: "Owner",
    signIn: "si-revoked" as never,
  }));
  assert.equal(p1.kind, "enrolled");
  const dev1 = p1.result.deviceId;
  const alertsStore = new AlertStore(alertsFile);
  alertsStore.register(
    {
      deviceId: dev1,
      sendToken: "tok-1",
      keyId: "k-1",
      publicKey: Buffer.from("k".repeat(32)).toString("base64url"),
      registeredAt: Date.now(),
      events: ["blocked"],
      suites: ["p256-hkdf-sha256-aes256gcm"],
    },
    "http://127.0.0.1:9999",
  );
  alertsStore.want("p-owner", "requests", { since: 1 });
  assert.deepEqual(alertsStore.devices, [dev1]);

  const port = await freePort();
  writeFileSync(join(dataDir, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port }), { mode: 0o600 });
  writeFileSync(join(dataDir, "oppi.mobile.alerts.json"), JSON.stringify({ relay: "http://127.0.0.1:9999" }), { mode: 0o600 });

  // Lock ONLY devices.json so alerts.json opens immediately while devices.json is unreadable (unlock race).
  chmodSync(devicesFile, 0o000);
  let server: Awaited<ReturnType<typeof testServer>> | undefined;
  try {
    server = await testServer({ dataDir, plugins: [resolve(pluginDir)] }, context);
    const phonesReg = await server.host.registry(PairedPhones, context);
    // While devices.json is unreadable, PairedPhones must be undefined ("not known"), NEVER [].
    assert.equal(phonesReg.value, undefined);
    // Give Alerts time to react; it must NOT forget dev1 while PairedPhones is undefined.
    await wait(250);
    assert.deepEqual(new AlertStore(alertsFile).devices, [dev1]);

    // Unlock devices.json: PairedPhones loads and endMissing runs late, revoking dev1 whose sign-in does not exist.
    chmodSync(devicesFile, 0o600);
    await until("late load and endMissing revokes missing sign-in", () => Array.isArray(phonesReg.value) && phonesReg.value.length === 0);
    assert.equal(new Devices(stateDir).paired().length, 0);
  } finally {
    try { chmodSync(devicesFile, 0o600); } catch {}
    await server?.close(context);
    rmSync(root, { recursive: true, force: true });
  }
});

it("drops revoked phones in memory and PairedPhones when devices.json is read-only, retries, and revokes on restart", async () => {
  const root = mkdtempSync(join(tmpdir(), "oppi-roam-ro-revoke-"));
  const dataDir = join(root, "data");
  const stateDir = join(dataDir, "oppi.mobile");
  const pluginDir = join(root, "oppi");
  cpSync(join(import.meta.dirname, ".."), pluginDir, { recursive: true, filter: (p) => !/\/(node_modules|test|scripts)$/.test(p) });
  mkdirSync(dataDir, { recursive: true });
  const port = await freePort();
  writeFileSync(join(dataDir, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port }), { mode: 0o600 });

  const pairOn = async (srv: Awaited<ReturnType<typeof testServer>>, name: string, approver?: { token: string; key: KeyObject }) => {
    const cmd = (await srv.host.registry(ServerCommands, context)).value.get("oppi-pair");
    const { url } = await until("invite", async () => (await cmd?.run(context).catch(() => undefined)) as { url: string } | undefined);
    const envelope = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
    const pairingToken = JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString()).pairingToken as string;
    const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
    const call = async (method: string, path: string, body?: object, token = "") => {
      const res = await fetch(`http://127.0.0.1:${srv.port}${BASE}${path}`, {
        method,
        headers: { "content-type": "application/json", "x-oppi-from": "100.64.0.99", ...(token ? { authorization: `Bearer ${token}` } : {}) },
        ...(body ? { body: JSON.stringify(body) } : {}),
      });
      return { status: res.status, json: (await res.json().catch(() => undefined)) as any };
    };
    let res = await call("POST", "/pair", { pairingToken, deviceName: name, devicePublicKey: { kty, crv, x, y } });
    if (res.status === 202 && approver) {
      const { approvalId, pendingToken } = res.json;
      const approvals = (await call("GET", "/auth/pairing-approvals", undefined, approver.token)).json.approvals as JsonRecord[];
      const approval = approvals.find((each) => each.id === approvalId)!;
      const sig = sign("sha256", Buffer.from(`oppi:pair-approve:v1.${approval.id}.${approval.keyThumbprint}`), { key: approver.key, dsaEncoding: "ieee-p1363" }).toString("base64url");
      assert.equal((await call("POST", `/auth/pairing-approvals/${approvalId}/approve`, { signature: sig }, approver.token)).status, 200);
      res = await call("POST", "/pair/approval-status", { approvalId, pendingToken });
    }
    assert.equal(res.status, 200);
    return { deviceId: res.json.deviceId as string, token: res.json.accessToken as string, key: privateKey, call };
  };

  let server: Awaited<ReturnType<typeof testServer>> | undefined;
  try {
    server = await testServer({ dataDir, plugins: [resolve(pluginDir)] }, context);
    const me = await owner(server, context);
    const first = await pairOn(server, "Phone A");
    const second = await pairOn(server, "Phone B", first);
    const phonesReg = await server.host.registry(PairedPhones, context);
    await until("both phones paired", () => (phonesReg.value?.length ?? 0) === 2);
    const signInsBefore = [...phonesReg.value!].map(({ signIn }) => signIn);

    // Make stateDir read-only and revoke both Roam sign-ins.
    chmodSync(stateDir, 0o500);
    await server.host.root(async (ctx) => {
      const svc = await ctx.get(SignIns, {});
      for (const signIn of signInsBefore) await svc.revoke({ person: me.person as never, signIn }, ctx);
    }, context);

    // Both phones must leave PairedPhones immediately even though devices.json cannot be written.
    await until("both phones dropped from PairedPhones while read-only", () => Array.isArray(phonesReg.value) && phonesReg.value.length === 0);
    assert.equal((await first.call("GET", "/me", undefined, first.token)).status, 401);
    assert.equal((await second.call("GET", "/me", undefined, second.token)).status, 401);
    // On disk, devices.json still has both phones because the folder stayed read-only.
    assert.equal(Object.keys(JSON.parse(readFileSync(join(stateDir, "devices.json"), "utf8")).phones).length, 2);

    // Restart before the write succeeded: endMissing on startup must still revoke both on disk.
    await server.stop(context);
    chmodSync(stateDir, 0o700);
    server = await server.restart(context);
    const phonesReg2 = await server.host.registry(PairedPhones, context);
    await until("restarted server revokes both missing sign-ins", () => Array.isArray(phonesReg2.value) && phonesReg2.value.length === 0);
    await until("devices.json persisted on restart", () => Object.keys(JSON.parse(readFileSync(join(stateDir, "devices.json"), "utf8")).phones).length === 0);

    // Without restart: revoking while read-only retries and persists once writable again.
    const third = await pairOn(server, "Phone C");
    await until("Phone C paired", () => phonesReg2.value?.some((p) => p.device === third.deviceId));
    const thirdSignIn = phonesReg2.value!.find((p) => p.device === third.deviceId)!.signIn;
    chmodSync(stateDir, 0o500);
    await server.host.root(async (ctx) => {
      await (await ctx.get(SignIns, {})).revoke({ person: me.person as never, signIn: thirdSignIn }, ctx);
    }, context);
    await until("Phone C dropped while read-only", () => phonesReg2.value?.length === 0);
    chmodSync(stateDir, 0o700);
    await until("Phone C revocation written on retry", () => Object.keys(JSON.parse(readFileSync(join(stateDir, "devices.json"), "utf8")).phones).length === 0);
  } finally {
    try { chmodSync(stateDir, 0o700); } catch {}
    await server?.close(context);
    rmSync(root, { recursive: true, force: true });
  }
});
