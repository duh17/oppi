// The way to Roam's own pages from a paired phone, on a real Pi Roam and through the gate: who gets in, and what ends it. The
// page itself, a hostile widget in it and opening it again are in a browser that stands for the app's web view:
// `PI_ROAM_BROWSER_TESTS=1 CHROMIUM_BIN=… npm test`; else that part is skipped.

import assert from "node:assert/strict";
import { generateKeyPairSync, type KeyObject, randomBytes, sign } from "node:crypto";
import { writeFile } from "node:fs/promises";
import { request } from "node:http";
import { createServer } from "node:net";
import { join } from "node:path";
import type { Duplex } from "node:stream";
import { after, before, describe, it, mock } from "node:test";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { WidgetKind } from "@earendil-works/pi-roam/v1/html-widgets";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { Browser, BROWSER_SKIP, PHONE } from "@earendil-works/pi-roam/v1/testing";
import { type DevicePublicKey, deviceKeyThumbprint, pairingApprovalMessage } from "../core/oppi.js";
import { PairedPhones, PhoneSide } from "../phone/phones.ts";
import { Crate } from "./plugins/crates/contract.ts";
import { certificate, httpsFront } from "./front.ts";
import { freePort } from "./port.ts";
import { GLOBAL } from "./roam.ts";
import { inviteIn, oppiPair, type Pi, pi, state, until } from "./setup.ts";

const PATH = "/at/w/orchard/t/plan?app=oppi.mobile.thing";
const WRONG = { status: 401, json: { error: "The signature isn't right." } };

let its: Pi;
let gate = 0;
let front: Awaited<ReturnType<typeof httpsFront>>;
const file = (pages?: boolean) => ({ url: front.url, port: gate, ...(pages === undefined ? {} : { pages }) });
before(async () => {
  gate = await freePort();
  front = await httpsFront(certificate(), () => gate);
  its = await pi({ mobile: file(true) }, "crates", "shelf");
  await until("the gate", async () => (await fetch(`http://127.0.0.1:${gate}/health`).catch(() => undefined))?.ok);
});
after(async () => {
  await its.roam.close();
  await front.close();
  // The shelf asks for paths of ours on purpose.
  assert.deepEqual(its.roam.errors().filter((each) => !(each.kind === "host" && "registry" in each.error && each.error.registry === "oppi.mobile.routes")), []);
});

const signature = (key: KeyObject, words: Buffer | readonly unknown[]) =>
  sign("sha256", Buffer.isBuffer(words) ? words : Buffer.from(words.join("\n")), { key, dsaEncoding: "ieee-p1363" }).toString("base64url");
const keys = () => {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
  return { key: privateKey, jwk: { kty, crv, x, y } as DevicePublicKey };
};

let addresses = 0;
/** A phone that asks to pair, through the gate. */
async function asks(deviceName: string) {
  const own = keys();
  const from = `100.64.2.${(addresses += 1)}`;
  const call = async (method: string, path: string, body?: object, bearer = "") => {
    const answer = await fetch(`http://127.0.0.1:${gate}${path}`, {
      method,
      headers: { "content-type": "application/json", "x-forwarded-for": from, ...(bearer ? { authorization: `Bearer ${bearer}` } : {}) },
      ...(body ? { body: JSON.stringify(body) } : {}),
    });
    return { status: answer.status, json: (await answer.json().catch(() => undefined)) as any };
  };
  const pairing = await call("POST", "/pair", { pairingToken: inviteIn((await oppiPair(its)).url).pairingToken, deviceName, devicePublicKey: own.jwk });
  /** The owner's answer at the desktop. */
  const answer = async (yes: boolean) => {
    const approval = await state(its, "pairing", "waiting", (all) => all.find(({ name }: { name: string }) => name === deviceName)?.approval);
    await its.page(({ pairing, ctx }) => pairing.answer({ approval, yes }, ctx));
  };
  return { own, call, pairing, answer };
}
/** A paired phone. */
async function phone(deviceName: string) {
  const asked = await asks(deviceName);
  const { own } = asked;
  let { pairing } = asked;
  const call = (method: string, path: string, body?: object, bearer = token) => asked.call(method, path, body, bearer);
  let token = "";
  if (pairing.status === 202) {
    const { approvalId, pendingToken } = pairing.json;
    await asked.answer(true);
    pairing = await until("its yes", async () => {
      const now = await call("POST", "/pair/approval-status", { approvalId, pendingToken });
      return now.status === 200 && now;
    });
  }
  assert.equal(pairing.status, 200);
  token = pairing.json.accessToken;
  const device: string = pairing.json.deviceId;
  const server: string = (await call("GET", "/server/info")).json.identity.fingerprint;
  const challenge = async (path = PATH): Promise<{ nonce: string; person: string; expiresAt: number }> => (await call("POST", "/web-pages/challenge", { path })).json;
  /** What it signs for `nonce`. `change`: something else. */
  const lines = (nonce: string, path = PATH) => ["oppi-web-page-v1", its.ann.person as string, device, server, path, nonce];
  const send = (nonce: unknown, signed: unknown, path: unknown = PATH) => call("POST", "/web-pages/open", { path, nonce, signature: signed });
  return {
    device,
    own,
    server,
    call,
    challenge,
    lines,
    send,
    get token() {
      return token;
    },
    /** New access, for its key's word. */
    renew: async () => {
      const { nonce } = (await call("POST", "/auth/challenge", { deviceId: device }, "")).json;
      token = (await call("POST", "/auth/refresh", { deviceId: device, nonce, signature: signature(own.key, Buffer.from(`oppi:refresh:v1.${nonce}`)) }, "")).json.accessToken;
    },
    /** As the app does it. */
    open: async (path = PATH): Promise<string> => {
      const { nonce } = await challenge(path);
      const { status, json } = await send(nonce, signature(own.key, lines(nonce, path)), path);
      assert.equal(status, 200);
      return json.url;
    },
  };
}
type Phone = Awaited<ReturnType<typeof phone>>;

type Page = { readonly token: string; readonly cookie: string };
/** Trades the link's code for the page's secrets, as its page does. */
async function redeem(url: string): Promise<Page | undefined> {
  const [path, code] = url.split("#");
  const answer = await fetch(`http://127.0.0.1:${gate}${path}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ code }) });
  if (!answer.ok) return undefined;
  return { token: ((await answer.json()) as { token: string }).token, cookie: answer.headers.get("set-cookie")!.split(";", 1)[0]! };
}
const headersOf = ({ token, cookie }: Partial<Page>) => ({ ...(cookie ? { cookie } : {}), ...(token ? { authorization: `Bearer ${token}` } : {}) });
const statuses = (paths: readonly string[], page: Partial<Page>, port = gate, more: Record<string, string> = {}) =>
  Promise.all(paths.map(async (path) => (await fetch(`http://127.0.0.1:${port}${path}`, { redirect: "manual", headers: { ...headersOf(page), ...more } })).status));
/** The page's live link to Roam, or a socket of ours at `path`; undefined when it is refused. */
const live = ({ token, cookie }: Partial<Page>, port = gate, path = "/chord") =>
  new Promise<Duplex | undefined>((resolve) => {
    const headers = {
      connection: "Upgrade", upgrade: "websocket", "sec-websocket-version": "13", "sec-websocket-key": randomBytes(16).toString("base64"), origin: port === gate ? front.url : `http://127.0.0.1:${port}`,
      "sec-websocket-protocol": ["pi-roam", ...(token ? [`pi.token.${token}`] : [])].join(", "), ...(cookie ? { cookie } : {}),
    };
    request({ host: "127.0.0.1", port, path, headers })
      .on("upgrade", (_answer, socket) => resolve(socket.on("error", () => {}).resume()))
      .on("response", (answer) => (answer.resume(), resolve(undefined)))
      .on("error", () => resolve(undefined))
      .end();
  });
/** What needs both of a page's secrets. */
const SIGNED = "/_pi-roam/signed-in";
/** Its socket, and what both its secrets open, once the page is open. */
async function openPage(by: Phone) {
  const page = await redeem(await by.open());
  assert.ok(page);
  const socket = await live(page);
  assert.ok(socket, "its live link");
  assert.deepEqual(await statuses([SIGNED], page), [200]);
  return { page, closed: new Promise<void>((resolve) => socket.once("close", () => resolve())), socket };
}

let first: Phone;
let second: Phone;
it("opens a page for a phone that signs for it, once", async () => {
  first = await phone("Ann's iPhone");
  second = await phone("Ann's iPad");
  const asked = await first.challenge();
  assert.deepEqual(Object.keys(asked).sort(), ["expiresAt", "nonce", "person"]);
  assert.ok(Buffer.from(asked.nonce, "base64url").length === 32 && asked.expiresAt - Date.now() <= 60_000 && asked.person === its.ann.person);
  const right = signature(first.own.key, first.lines(asked.nonce));
  const { status, json } = await first.send(asked.nonce, right);
  assert.equal(status, 200);
  assert.deepEqual(await first.send(asked.nonce, right), WRONG);
  // One signature, one page: the link too goes once.
  const page = await redeem(json.url);
  assert.ok(page);
  assert.equal(await redeem(json.url), undefined);
  assert.deepEqual(await statuses(["/", SIGNED], page), [200, 200]);
});

it("opens with no pages line in the file, closes when it says false, and opens when it says true", async () => {
  await its.write("oppi.mobile.json", file());
  (await openPage(first)).socket.destroy();
  await its.write("oppi.mobile.json", file(false));
  await until("pages off", async () => (await first.call("POST", "/web-pages/challenge", { path: PATH })).status === 404);
  await its.write("oppi.mobile.json", file(true));
  await until("pages on", async () => (await first.call("POST", "/web-pages/challenge", { path: PATH })).status === 200);
});

it("opens pages at a port that another program had first, and keeps those that were open", async () => {
  const { page, socket } = await openPage(first);
  const other = createServer();
  const port = await freePort();
  await new Promise<void>((resolve) => other.listen(port, "127.0.0.1", resolve));
  const before = gate;
  gate = port;
  await its.write("oppi.mobile.json", file(true));
  const side = await its.roam.server.host.registry(PhoneSide, context);
  await until("the word that it is taken", () => side.value?.gate.value?.port === port && side.value.gate.value.open === false);
  assert.equal(await fetch(`http://127.0.0.1:${before}/health`).catch(() => undefined), undefined);
  await new Promise((resolve) => other.close(resolve));
  await until("the gate", () => side.value?.gate.value?.open);
  assert.deepEqual(await statuses([SIGNED, "/w/orchard", "/x/oppi.mobile/me"], page), [200, 200, 401]);
  (await openPage(first)).socket.destroy();
  socket.destroy();
});

describe("opens nothing", () => {
  it("by an access token alone, however it is asked", async () => {
    const stolen = async (body: object) => first.call("POST", "/web-pages/open", body);
    assert.deepEqual(await stolen({ path: PATH }), WRONG);
    const { nonce } = await first.challenge();
    assert.deepEqual(await stolen({ path: PATH, nonce }), WRONG);
    for (const signed of ["", "x", 7, null, Buffer.alloc(64).toString("base64url")]) assert.deepEqual(await first.send((await first.challenge()).nonce, signed), WRONG);
    const thief = keys();
    const { nonce: next } = await first.challenge();
    assert.deepEqual(await first.send(next, signature(thief.key, first.lines(next))), WRONG);
    // Nor without one: the challenge itself is for paired phones.
    for (const path of ["/web-pages/challenge", "/web-pages/open"]) assert.equal((await first.call("POST", path, { path: PATH }, "at_other")).status, 401);
  });

  it("by a signature for anything else than this phone, person, Pi, page and challenge", async () => {
    const other = "/at/w/orchard/t/other?app=oppi.mobile.thing";
    for (const [at, value] of [[0, "oppi-approval-key-v1"], [0, "oppi-web-page-v2"], [1, "eve"], [2, second.device], [3, "sha256:other"], [4, other], [5, "n"]] as const) {
      const { nonce } = await first.challenge();
      assert.deepEqual(await first.send(nonce, signature(first.own.key, first.lines(nonce).with(at, value))), WRONG, `${at} ${value}`);
    }
    // Signed for the page it asks for now, by a challenge for another.
    const { nonce } = await first.challenge(other);
    assert.deepEqual(await first.send(nonce, signature(first.own.key, first.lines(nonce))), WRONG);
  });

  it("by a challenge that was used, came to nothing, is too old or made up, all in the same words", async () => {
    const right = (nonce: string) => first.send(nonce, signature(first.own.key, first.lines(nonce)));
    const { nonce: failed } = await first.challenge();
    assert.deepEqual(await first.send(failed, "x"), WRONG);
    assert.deepEqual(await right(failed), WRONG);
    assert.deepEqual(await right(randomBytes(32).toString("base64url")), WRONG);
    const { nonce: late, expiresAt } = await first.challenge();
    mock.timers.enable({ apis: ["Date"], now: expiresAt });
    try {
      assert.deepEqual(await right(late), WRONG);
    } finally {
      mock.timers.reset();
    }
    // Four wait at a time: a fifth takes the oldest one's place.
    const five = [];
    for (let at = 0; at < 5; at += 1) five.push((await first.challenge()).nonce);
    assert.deepEqual([(await right(five[0]!)).status, (await right(five[1]!)).status, (await right(five[4]!)).status], [401, 200, 200]);
  });

  it("for another paired phone, by its key or its challenge", async () => {
    const { nonce } = await first.challenge();
    // The second phone's access with the first one's challenge, signed by either as either.
    for (const [key, words] of [[second.own.key, second.lines(nonce)], [first.own.key, first.lines(nonce)], [second.own.key, first.lines(nonce)]] as const) assert.deepEqual(await second.send(nonce, signature(key, words)), WRONG);
    assert.deepEqual(await first.send(nonce, signature(second.own.key, first.lines(nonce))), WRONG);
    // It used up none of the first one's by trying.
    const { nonce: next } = await first.challenge();
    assert.deepEqual(await second.send(next, "x"), WRONG);
    assert.equal((await first.send(next, signature(first.own.key, first.lines(next)))).status, 200);
  });

  it("by what the phone signs for a refresh, another device, an approval or alerts; nor does a page's open theirs", async () => {
    const waiting = await asks("Ben's iPhone");
    const { approvalId } = waiting.pairing.json;
    const { keyThumbprint } = (await first.call("GET", "/auth/pairing-approvals")).json.approvals.find(({ id }: { id: string }) => id === approvalId);
    const face = keys();
    const print = deviceKeyThumbprint(face.jwk);
    const enrolment = (nonce: string) => ["oppi-approval-key-v1", first.device, its.ann.person, first.server, print, "none", nonce];
    const enrol = (nonce: string, signed: string) => first.call("PUT", "/auth/approval-key", { publicKey: face.jwk, nonce, signature: signed, proof: signature(face.key, enrolment(nonce)) });
    const refresh = (nonce: string, signed: string) => first.call("POST", "/auth/refresh", { deviceId: first.device, nonce, signature: signed }, "");
    const approve = (signed: string) => first.call("POST", `/auth/pairing-approvals/${approvalId}/approve`, { signature: signed });
    const nonceOf = async (path: string) => (await first.call("POST", path, { deviceId: first.device })).json.nonce as string;

    // Theirs, each right in its own place, with a page's challenge.
    const theirs: ((nonce: string) => Buffer | readonly unknown[])[] = [
      (nonce) => Buffer.from(`oppi:refresh:v1.${nonce}`),
      () => pairingApprovalMessage(approvalId, keyThumbprint),
      enrolment,
      (nonce) => ["oppi-request-approval-v1", "yes", "r", 1, "p", its.ann.person, first.device, first.server, nonce],
      (nonce) => ["oppi-push-registration-v1", first.device, first.server, "k", "h", nonce],
    ];
    for (const words of theirs) {
      const { nonce } = await first.challenge();
      assert.deepEqual(await first.send(nonce, signature(first.own.key, words(nonce))), WRONG, String(words(nonce)));
    }
    // A page's signature with their challenges, there and here.
    const pageBy = (nonce: string) => signature(first.own.key, first.lines(nonce));
    for (const path of ["/auth/challenge", "/auth/approval-key/challenge"]) {
      const nonce = await nonceOf(path);
      assert.deepEqual(await first.send(nonce, pageBy(nonce)), WRONG, path);
    }
    let nonce = await nonceOf("/auth/challenge");
    assert.deepEqual(await refresh(nonce, pageBy(nonce)), { status: 401, json: { error: "bad_signature" } });
    nonce = await nonceOf("/auth/approval-key/challenge");
    assert.equal((await enrol(nonce, pageBy(nonce))).status, 401);
    assert.equal((await approve(pageBy((await first.challenge()).nonce))).status, 401);
    // And with a page's challenge at theirs.
    nonce = (await first.challenge()).nonce;
    assert.equal((await refresh(nonce, signature(first.own.key, Buffer.from(`oppi:refresh:v1.${nonce}`)))).status, 401);
    assert.equal((await enrol(nonce, signature(first.own.key, enrolment(nonce)))).status, 410);

    // The key for approvals, once there is one, is none for pages.
    nonce = await nonceOf("/auth/approval-key/challenge");
    assert.equal((await enrol(nonce, signature(first.own.key, enrolment(nonce)))).status, 200);
    nonce = (await first.challenge()).nonce;
    assert.deepEqual(await first.send(nonce, signature(face.key, first.lines(nonce))), WRONG);
    await waiting.answer(false);
  });

  it("but a thing's own page in the one form", async () => {
    for (const path of ["/", "/w/orchard/t/plan?app=oppi.mobile.thing", "/at/w/orchard/t/plan?view=pi.canvas.board", "/at/w/orchard/t/plan", "/-/~settings", `${PATH}\n`, `${PATH}#x`, 7, undefined, [PATH]])
      assert.equal((await first.call("POST", "/web-pages/challenge", { path })).status, 400, String(path));
  });
});

/** What of Roam no page a phone opened gets to, by any name. */
const KEPT = ["/_pi-roam/sign-in/owner/", "/_pi-roam/sign-in/link/", "/_pi-roam/invite/", "/_pi-roam/sign-out", "/_p4/signed-in", "/x/oppi.mobile/me", "/x/oppi%2Emobile/me", "/%5Fpi-roam/sign-out"];

describe("a page's secrets", () => {
  let page: Page;
  before(async () => {
    page = (await redeem(await first.open()))!;
  });
  it("are worth nothing one without the other", async () => {
    const { token, cookie } = page;
    assert.deepEqual(await statuses(["/", "/w/orchard", "/tokens.css", SIGNED], { token }), [401, 401, 401, 401]);
    assert.deepEqual(await statuses([SIGNED], { cookie }), [401]);
    assert.deepEqual([await live({ token }), await live({ cookie })], [undefined, undefined]);
    // The phone's own access is no page's token either.
    assert.deepEqual(await statuses([SIGNED], { cookie, token: first.token }), [401]);
    const both = await live(page);
    assert.ok(both);
    both.destroy();
  });
  it("don't reach Roam's sign-in, invites and sign-out, nor what the app itself asks for", async () => {
    for (const status of await statuses(KEPT, page)) assert.ok([401, 404].includes(status), String(status));
    // So a page can't open another one, or keep itself open.
    for (const path of ["/web-pages/challenge", "/web-pages/open"]) assert.equal((await first.call("POST", path, { path: PATH }, page.token)).status, 401);
  });
  it("count for nothing the app asks for: not for alerts, nor for another plugin's routes for the phone", async () => {
    const asks: [string, string, object?][] = [["PUT", "/me/push-registration", {}], ["DELETE", "/me/push-registration"], ["GET", "/schedules"], ["GET", "/me"]];
    const ask = async (method: string, path: string, headers: Record<string, string>, body?: object) =>
      (await fetch(`http://127.0.0.1:${gate}${path}`, { method, headers: { "content-type": "application/json", ...headers }, ...(body ? { body: JSON.stringify(body) } : {}) })).status;
    for (const [method, path, body] of asks) {
      for (const its of [{ token: page.token }, page]) assert.equal(await ask(method, path, headersOf(its), body), 401, `${method} ${path}`);
      // The route is there, for the phone's own access.
      assert.notEqual(await ask(method, path, headersOf({ token: first.token }), body), 401, `${method} ${path}`);
    }
    // Nor are the app's sockets opened for it, and closed only then.
    for (const path of ["/app/events/stream", "/screens/stream"]) {
      const opened = await Promise.all([{ token: page.token }, page].map((its) => live(its, gate, path)));
      for (const socket of opened) socket?.destroy();
      assert.deepEqual(opened.map(Boolean), [false, false], path);
    }
    // At Roam's own address nobody's sign-in but the phone's own access is any good there.
    const { signIn: _own, ...person } = its.ann as { signIn?: unknown; person: string; name: string };
    const { token } = await its.roam.server.host.root(async (ctx) => (await ctx.get(SignIns, {})).issue({ person: person.person as never, name: person.name, provider: "test", subject: "ann", label: "Browser", kind: "browser" }, ctx), context);
    for (const [method, path] of asks) assert.equal((await fetch(`http://127.0.0.1:${its.roam.server.port}/x/oppi.mobile${path}`, { method, headers: headersOf({ token }) })).status, 401, `${method} ${path}`);
  });
  it("open none of a project's settings, who has access, what agents are told, pins, nor a file by a path named in a chat", async () => {
    const make = async (kind: string, name: string, input: object) => (await its.roam.at(its.ann, orchard, (held, ctx) => held.makeThing({ kind, name, input }, ctx))).thing;
    const orchard = (await its.roam.at(its.ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Orchard", input: { folder: its.roam.server.home } }, ctx))).workspace;
    const talk = (await its.roam.at(its.ann, orchard, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Pruning", input: {} }, ctx))).workspace;
    const rules = await make("pi.prompt.instructions", "House rules", { text: "Be brief." });
    await writeFile(join(its.roam.server.home, "beds.md"), "# Beds");
    const named = `/workspaces/${orchard}/named-path?path=beds.md&sessionId=${talk}`;
    const asks: [string, string, object?][] = [["GET", `/items/text.${orchard}.${rules}/content`], ["POST", "/pins?draws=thing", { target: { kind: "thing", id: rules } }], ["GET", "/pins?draws=thing"], ["POST", `/workspaces/${orchard}/sessions`, {}], ["GET", named]];
    const ask = (method: string, path: string, headers: Record<string, string>, body?: object) => fetch(`http://127.0.0.1:${gate}${path}`, { method, headers: { "content-type": "application/json", ...headers }, ...(body ? { body: JSON.stringify(body) } : {}) });
    const answers: string[] = [];
    for (const [method, path, body] of asks) {
      for (const with_ of [{ token: page.token }, page]) assert.equal((await ask(method, path, headersOf(with_), body)).status, 401, `${method} ${path}`);
      const answer = await ask(method, path, headersOf({ token: first.token }), body);
      assert.ok(answer.ok, `${method} ${path} ${answer.status}`);
      answers.push(await answer.text());
    }
    assert.equal(answers[0], "Be brief.");
    assert.match(answers[2]!, new RegExp(`"id":"${rules}".*"status":"ok","rev":"`));
    assert.deepEqual(JSON.parse(answers[4]!), { matches: [{ origin: "session", path: "beds.md", kind: "file" }] });
    // A file outside the folders, by its full path: no message names this one, which only the phone's own access is told.
    const outside = `/files/current?origin=session&sessionId=${talk}&path=${encodeURIComponent("/etc/hosts")}`;
    for (const method of ["GET", "HEAD"]) assert.deepEqual(await Promise.all([{ token: page.token }, page, { token: first.token }].map(async (with_) => (await ask(method, outside, headersOf(with_))).status)), [401, 401, 403], method);
    // The pages of settings, of access and of "Write for the phone" come by one socket, and a chat by its own.
    for (const path of ["/screens/stream", `/workspaces/${orchard}/sessions/${talk}/stream`]) {
      const opened = await Promise.all([{ token: page.token }, page].map((with_) => live(with_, gate, path)));
      for (const socket of opened) socket?.destroy();
      assert.deepEqual(opened.map(Boolean), [false, false], path);
    }
    const socket = new WebSocket(`ws://127.0.0.1:${gate}/screens/stream`, { headers: headersOf({ token: first.token }) } as never);
    const told = new Map<string, { title?: string; sections?: unknown[] }>();
    socket.addEventListener("message", ({ data }) => ((frame) => frame.value && told.set(frame.watch, frame.value))(JSON.parse(String(data))));
    await new Promise((resolve) => socket.addEventListener("open", resolve, { once: true }));
    const pagesOf = { settings: ["oppi.place.page", `${orchard}/settings`], access: ["oppi.place.page", `${orchard}/access`], writing: ["oppi.writing", "list"] };
    for (const [watch, [entry, name]] of Object.entries(pagesOf)) socket.send(JSON.stringify({ type: "watch", watch, entry, scope: "server", page: name, v: 1, draws: [] }));
    await until("each page, for the phone's own access", () => Object.keys(pagesOf).every((watch) => told.get(watch)?.sections));
    socket.close();
  });
  it("reach nothing closed by a name encoded twice, which Roam reads once", async () => {
    const twice = ["/%255Fpi-roam/sign-out", "/%25255Fpi-roam/sign-out", "/_pi-roam%252Fsign-out", "/x/oppi%252Emobile/me", "/x/%6Fppi.mobile/me"];
    for (const [at, status] of (await statuses(twice, page)).entries()) assert.ok([401, 404].includes(status), `${twice[at]} ${status}`);
    // Below an address of Roam's page it is only a name: the answer is the page, as for any other.
    const text = async (path: string) => (await (await fetch(`http://127.0.0.1:${gate}${path}`, { headers: headersOf(page) })).text()).replaceAll(/nonce="[^"]*"/g, "");
    const plain = await text("/w/orchard");
    assert.match(plain, /<script/);
    for (const path of ["/w/%252e%252e/_pi-roam/sign-out", "/w/%252e%252e%252f_pi-roam/sign-out", "/at/w/a/%252e%252e/%252e%252e/%252e%252e/x/oppi.mobile/me", "/-/%252e%252e/_pi-roam/signed-in"]) assert.equal(await text(path), plain, path);
  });
  it("count at the phones' address alone, not at Roam's own", async () => {
    const { port } = its.roam.server;
    assert.deepEqual(await statuses([SIGNED], page, port), [401]);
    assert.deepEqual(await statuses([SIGNED], page, port, { "x-forwarded-oppi-gate": "0".repeat(64) }), [403]);
    assert.equal(await live(page, port), undefined);
    assert.deepEqual(await statuses([SIGNED], page), [200]);
  });
});

describe("a page ends at once, with what it has open and a link not used yet,", () => {
  const ended = async (by: Phone, end: () => Promise<unknown>) => {
    const { page, closed } = await openPage(by);
    const unused = await by.open();
    await end();
    await closed;
    assert.deepEqual(await statuses(["/", SIGNED], page), [401, 401]);
    assert.equal(await redeem(unused), undefined);
    assert.equal(await live(page), undefined);
  };

  it("when the phone is unpaired on the page Oppi, and no other phone's", async () => {
    const other = await openPage(second);
    await ended(await phone("Ann's old iPhone"), async () => {
      const device = await state(its, "pairing", "devices", (all) => all.find(({ name }: { name: string }) => name === "Ann's old iPhone")?.device);
      await its.page(({ pairing, ctx }) => pairing.unpair({ device }, ctx));
    });
    assert.deepEqual([other.socket.destroyed, ...(await statuses([SIGNED], other.page))], [false, 200]);
    other.socket.destroy();
  });
  it("when the app forgets this Pi", async () => {
    const leaving = await phone("Ann's work iPhone");
    await ended(leaving, () => leaving.call("DELETE", `/auth/devices/${leaving.device}`));
  });
  it("when its sign-in is ended in Pi Roam", async () => {
    const leaving = await phone("Ann's iPod");
    const { signIn } = (await its.roam.server.host.registry(PairedPhones, context)).value!.find(({ device }) => device === leaving.device)!;
    await ended(leaving, () => its.roam.server.host.root(async (ctx) => (await ctx.get(SignIns, {})).revoke({ person: its.ann.person as never, signIn }, ctx), context));
  });
  it("when pages are switched off, and stays so when they come back", async () => {
    await ended(first, () => its.write("oppi.mobile.json", file(false)));
    for (const path of ["/web-pages/challenge", "/web-pages/open"]) assert.equal((await first.call("POST", path, { path: PATH })).status, 404);
    const { page, closed } = await its.write("oppi.mobile.json", file(true)).then(() => openPage(first));
    const { nonce } = await first.challenge();
    await its.write("oppi.mobile.json", file(false));
    await closed;
    await its.write("oppi.mobile.json", file(true));
    assert.deepEqual(await statuses(["/", SIGNED], page), [401, 401]);
    assert.deepEqual(await first.send(nonce, signature(first.own.key, first.lines(nonce))), WRONG);
  });
  it("when the phone's access has run out, also on a computer that slept, and showing the old access again adds nothing", async () => {
    const { page, closed } = await openPage(first);
    assert.equal((await first.call("GET", "/me")).status, 200);
    // Only the clock on the wall goes on, as in sleep.
    mock.timers.enable({ apis: ["Date"], now: Date.now() + 10 * 60_000 + 30_001 });
    try {
      assert.deepEqual(await statuses(["/", SIGNED], page), [401, 401]);
      await closed;
      assert.equal((await first.call("GET", "/me")).status, 401);
    } finally {
      mock.timers.reset();
    }
    // Its key brings the phone back, and a page of its own, not the one that ended.
    await first.renew();
    assert.deepEqual(await statuses([SIGNED], page), [401]);
    const next = await openPage(first);
    next.socket.destroy();
  });
});

/** A widget that tries what a page's secrets, or the app around it, would give it. */
const HOSTILE = `<!doctype html><p>Hello</p><script>
globalThis.tried = {};
const attempt = async (name, work) => { try { tried[name] = "got " + await work(); } catch { tried[name] = "refused"; } };
const { origin } = location;
const asks = [["GET", "/"], ["GET", "/_pi-roam/signed-in"], ["GET", "/me"], ["POST", "/web-pages/challenge"], ["POST", "/web-pages/open"], ["POST", "/web-pages/sign-in"]];
const link = () => new Promise((resolve, reject) => { const socket = new WebSocket(origin.replace("https", "wss") + "/chord", ["pi-roam"]); socket.onopen = () => resolve("a link"); socket.onerror = reject; });
(async () => {
  await attempt("its cookies", () => document.cookie);
  await attempt("its storage", () => localStorage.length);
  await attempt("the page's storage", () => parent.localStorage.length);
  await attempt("the page's address", () => parent.location.href);
  await attempt("the page's words", () => parent.document.body.textContent);
  await attempt("the app", () => parent.webkit.messageHandlers.piHost);
  for (const [method, path] of asks) await attempt(method + " " + path, async () => (await fetch(origin + path, { method, credentials: "include", ...(method === "POST" ? { body: "{}" } : {}) })).status);
  await attempt("a live link", link);
  await attempt("another page", () => { top.location.href = origin + "/_pi-roam/sign-out"; return "there"; });
  document.title = "done";
})();
</script>`;

describe("a page in the app's web view", { skip: BROWSER_SKIP }, () => {
  let project = "";
  const browsers: Browser[] = [];
  const made = async (kind: string, name: string, input: object = {}) => (await its.roam.at(its.ann, project, (held, ctx) => held.makeThing({ kind, name, input }, ctx))).thing;
  const address = (thing: string) => `/at/w/${project}/t/${thing}?app=oppi.mobile.thing`;
  before(async () => {
    project = (await its.roam.at(its.ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Orchard", input: { folder: its.roam.server.home } }, ctx))).workspace;
  });
  after(async () => {
    for (const browser of browsers) await browser.close();
  });
  /** The page the link `url` leads to, with the app's message handler. */
  const show = async (url: string): Promise<Browser> => {
    const browser = await Browser.start();
    browsers.push(browser);
    await browser.size(PHONE);
    await browser.call("Security.setIgnoreCertificateErrors", { ignore: true });
    await browser.call("Page.addScriptToEvaluateOnNewDocument", { source: `if (self === top) { globalThis.heard = []; globalThis.webkit = { messageHandlers: { piHost: { postMessage: (message) => heard.push(message) } } }; }` });
    await browser.open(front.url + url);
    return browser;
  };
  const LAST = `heard.findLast(({ kind }) => kind === "oppi.page")`;
  const inFrame = (browser: Browser, code: string) => browser.evaluate<any>(`new Promise((resolve) => {
    addEventListener("message", ({ data }) => data?.id === "test" && resolve(data.ok ? JSON.parse(data.json ?? "null") : data.error));
    document.querySelector("iframe").contentWindow.postMessage({ channel: "pi.html-widgets", kind: "run", id: "test", code: ${JSON.stringify(code)} }, "*");
  })`);

  it("gives a hostile widget in it neither of its secrets, nor a way to ask with them", async () => {
    const url = await first.open(address(await made(WidgetKind.name, "Hello", { html: HOSTILE })));
    const browser = await show(url);
    await browser.wait(`(globalThis.heard && ${LAST})?.title === "Hello"`);
    // The app's look, whose coming to the frame says that it listens.
    await browser.evaluate(`void dispatchEvent(new CustomEvent("pi-host", { detail: { kind: "oppi.dress", version: 1, values: { scheme: "light" } } }))`);
    await browser.wait(`document.querySelector("iframe[data-oppi-dressed]") !== null`);
    const tried = await until("what it tried", async () => (await inFrame(browser, "return document.title")) === "done" && inFrame(browser, "return globalThis.tried"));
    assert.equal(Object.keys(tried).length, 14);
    assert.deepEqual(Object.entries(tried).filter(([, came]) => came !== "refused"), []);
    // The page is still there, signed in, and shows its own scripts no cookie.
    assert.deepEqual(await browser.evaluate(`[document.cookie, location.pathname.includes("/t/"), location.hash]`), ["", true, ""]);
    assert.equal(await browser.evaluate(`fetch("/_pi-roam/signed-in", { headers: { authorization: "Bearer " + Object.values(localStorage).find((each) => /^[\\w-]+\\.[\\w-]{43}$/.test(each)) } }).then(({ status }) => status)`), 200);
    // Its link leads nowhere a second time.
    const again = await show(url);
    await again.wait(`location.pathname === "/web-pages/refused"`);
  });

  it("opens again, after a crash, at the thing it last named, by that thing's address in the place it was opened in", async () => {
    const [crate, beds] = [await made("acme.crates.crate", "Crates"), await made("pi.canvas.board", "Beds")];
    await its.roam.as(its.ann, async (ctx) => ((await ctx.get(Crate.contract, { workspace: project, thing: crate } as never)) as any).setLinks({ links: `/at/w/${project}/t/${beds}` }, ctx));
    const opened = address(crate);
    const browser = await show(await first.open(opened));
    await browser.wait(`document.querySelector("[data-crate] a") !== null`);
    await browser.evaluate(`document.querySelector("[data-crate] a").click()`);
    await browser.wait(`${LAST}?.title === "Beds"`);
    // What Roam's bridge calls the address: no form the door knows.
    const now = await browser.evaluate<string>("location.pathname + location.search");
    assert.equal((await first.call("POST", "/web-pages/challenge", { path: now })).status, 400, now);
    const thing = await browser.evaluate<string>(`${LAST}.thing`);
    const again = await show(await first.open(opened.replace(/\/t\/[\w-]+/, `/t/${thing}`)));
    await again.wait(`(globalThis.heard && ${LAST})?.title === "Beds"`);
  });
});
