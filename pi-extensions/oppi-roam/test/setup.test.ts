import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { request } from "node:http";
import { createServer as createHttpsServer } from "node:https";
import { createServer, type AddressInfo, connect, Server } from "node:net";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, type PersonId, type PiRoamPrincipal, Request, RequestInbox, type RequestView, withAbortSignal, withTicks } from "@earendil-works/pi-roam/v1";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { waitingNow } from "../inbox/requests.ts";
import { PhoneAddress, PhoneAlerts, PhonePairing } from "../pairing/contract.ts";
import { PairingCore } from "../pairing/core.ts";
import { DevicePaired } from "../pairing/paired-request.ts";
import { PairDevice } from "../phone/pair-request.ts";
import { watchNotices } from "../pairing/notices.ts";
import type { PairedPhone } from "../phone/phones.ts";
import { certificate, httpsFront, namedFront } from "./front.ts";
import { changing } from "./roam.ts";
import { freePort } from "./port.ts";
import { inbox, inviteIn, oppiPair, otherAdmin, otherOwner, type Pi, pi, scripted, state, until, wait } from "./setup.ts";

// The page "Oppi" as its server half sees it, on a real Pi Roam's port, with a made-up Tailscale and an https front.

const cert = certificate();
cert.trust();
const REFUSED = /machine's owner only|ownBrowserOnly|the owner in a browser|forbidden/;

/** Every server that listens in this process, Roam's and the gate's among them. */
const servers: Server[] = [];
const { listen } = Server.prototype;
/** Every port that was tried, and the ports where that fails, with what. */
const tried: number[] = [];
const failing = new Map<number, string>();
Server.prototype.listen = function (this: Server, ...args: unknown[]) {
  servers.push(this);
  tried.push(args[0] as number);
  const code = failing.get(args[0] as number);
  if (code !== undefined) {
    process.nextTick(() => this.emit("error", Object.assign(new Error(`listen ${code}`), { code })));
    return this;
  }
  return (listen as (...args: unknown[]) => Server).apply(this, args);
};
// A test that fails before it closes its own leaves them open, and this process would never end.
after(() => servers.forEach((server) => server.close()));

describe("a fresh Pi", () => {
  let its: Pi;
  let gate = 0;
  before(async () => {
    gate = await freePort();
    // Only the port, for a test must not take the one everybody has.
    its = await pi({ mobile: { port: gate } });
  });
  after(async () => {
    await its.roam.close();
    assert.deepEqual(its.roam.errors(), []);
  });
  const raw = (path: string, upgrade = false) =>
    new Promise<string>((resolve) => {
      let got = "";
      const socket = connect(gate, "127.0.0.1", () => socket.write(`GET ${path} HTTP/1.1\r\nHost: x\r\n${upgrade ? "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: " + randomBytes(16).toString("base64") + "\r\n" : "Connection: close\r\n"}\r\n`));
      socket.on("data", (data) => (got += data)).on("error", () => resolve("closed")).on("close", () => resolve(got || "cut"));
    });

  it("keeps the gate closed, makes no code, and says that there is no address", async () => {
    assert.equal(await raw("/health"), "closed");
    await assert.rejects(its.page(({ pairing, ctx }) => pairing.newCode(ctx)), /addressFirst/);
    await assert.rejects(oppiPair(its), /Settings, Oppi/);
    assert.deepEqual(await state(its, "address", "now", (now) => now), { url: null, from: "none", file: null, port: gate, roam: its.roam.server.port, portTaken: false, pages: true });
  });

  it("lets nothing but the question through while an address is tried, and closes when the page goes", async () => {
    // An address that never answers, so that the try lasts.
    const mute = createServer((socket) => void socket.on("error", () => {})).listen(0, "127.0.0.1");
    await new Promise((resolve) => mute.once("listening", resolve));
    let shut = () => {};
    const closed = new Promise<void>((resolve) => (shut = resolve));
    const open = its.page(async ({ address, ctx }) => {
      void address.check({ url: `https://localhost:${(mute.address() as AddressInfo).port}` }, ctx).catch(() => {});
      await closed;
    });
    await until("the gate", async () => (await raw("/health")) !== "closed");
    // One of each group: pairing, tokens, the app's, files, another plugin's, Roam's own pages, an unknown one, no question of ours.
    const groups = ["/health", "/pair", "/auth/challenge", "/server/info", "/workspaces", "/files/current?path=/etc/hosts", "/schedules", "/web-pages/sign-in", "/", "/chord", "/nothing", `/reach/short`, `/reach/${"a".repeat(43)}/more`];
    for (const path of groups) assert.match(await raw(path), /^HTTP\/1\.1 404 Not Found\r\n(?!.*Unauthorized)/s, path);
    for (const path of ["/app/events/stream", "/screens/stream", "/chord", `/reach/${"a".repeat(43)}`]) assert.equal(await raw(path, true), "cut", path);
    // The question itself, asked by a stranger: as for any address nobody knows.
    assert.match(await raw(`/reach/${"a".repeat(43)}`), /^HTTP\/1\.1 404 .*\{"error":"Not found"\}$/s);
    shut();
    await open;
    const left = Date.now();
    await until("the gate closed", async () => (await raw("/health")) === "closed");
    // Not only once the try gives up.
    assert.ok(Date.now() - left < 5_000);
    mute.close();
  });

  // An error nobody hears fails the test here, and ends Pi Roam there.
  it("outlives a page that goes before its address is asked, while another page keeps the gate open", async () => {
    const core = (await its.roam.server.host.registry(PairingCore, context)).value!;
    const [gone, stays] = [{}, {}];
    const tries = [core.check(gone, { url: "https://localhost:1" }, context), core.check(stays, { url: "https://localhost:2" }, context)];
    core.leave(gone);
    assert.deepEqual((await Promise.all(tries)).map(({ result }) => result), ["slow", "unreachable"]);
    await until("the gate closed", async () => !(await fetch(`http://127.0.0.1:${gate}/`).then(() => true, () => false)));
  });

  it("says in one word what is wrong with an address, and saves none of them", async () => {
    const answer = (head: string) => `HTTP/1.1 ${head}\r\nConnection: close\r\n\r\n`;
    const secret = "<title>secret of somebody else</title>";
    const elsewhere = await httpsFront(cert, () => `${answer("200 OK")}${secret}`);
    const moved = await httpsFront(cert, () => answer(`302 Found\r\nLocation: ${elsewhere.url}`));
    const nothing = await httpsFront(cert, () => answer("502 Bad Gateway"));
    const large = await httpsFront(cert, () => `${answer("200 OK")}${"x".repeat(100_000)}`);
    // Roam's own port, by a front that hands on the address's name, and by one that names the computer itself.
    const roamPort = await httpsFront(cert, () => its.roam.server.port);
    const renaming = createHttpsServer(cert, (incoming, outgoing) => {
      request({ host: "127.0.0.1", port: its.roam.server.port, path: incoming.url, agent: false }, (answer) => void answer.pipe(outgoing.writeHead(answer.statusCode ?? 0, answer.headers))).end();
    }).listen(0, "127.0.0.1");
    await new Promise((resolve) => renaming.once("listening", resolve));
    const stranger = await httpsFront(certificate(), () => gate);
    const plain = createServer((socket) => void socket.on("error", () => {}).end("SSH-2.0-x\r\n")).listen(0, "127.0.0.1");
    await new Promise((resolve) => plain.once("listening", resolve));
    // Pi Roam makes its page at the first request, which can take longer on a busy computer than a try waits.
    await (await fetch(`http://127.0.0.1:${its.roam.server.port}/`)).text();
    const tried = (url: string) => its.page(async ({ address, ctx }) => address.check({ url, take: true }, ctx));
    // One after the other: each has its own time limit, which many at once on a busy computer could reach.
    const results: Record<string, { result: string }> = {};
    for (const [name, { url }] of Object.entries({ elsewhere, moved, nothing, large, roamPort, renamed: { url: `https://localhost:${(renaming.address() as AddressInfo).port}` }, stranger, plain: { url: `https://localhost:${(plain.address() as AddressInfo).port}` }, name: { url: "https://nobody.invalid" } })) results[name] = await tried(url);
    assert.deepEqual(Object.fromEntries(Object.entries(results).map(([name, { result }]) => [name, result])), { elsewhere: "elsewhere", moved: "elsewhere", nothing: "nothing", large: "elsewhere", roamPort: "roam", renamed: "roam", stranger: "certificate", plain: "noHttps", name: "name" });
    assert.doesNotMatch(JSON.stringify(results), /secret/);
    for (const [url, why] of [["http://localhost:1", /addressHttps/], ["https://ann:pw@localhost", /addressPlain/], ["https://localhost/x", /addressPlain/], ["https://localhost?x=1", /addressPlain/], ["", /addressNone/]] as const) await assert.rejects(tried(url), why, url);
    await assert.rejects(its.page(({ address, ctx }) => address.save({ url: elsewhere.url }, ctx)), /addressTryFirst/);
    assert.equal((await its.settings())?.address, undefined);
    for (const front of [elsewhere, moved, nothing, large, roamPort, stranger]) await front.close();
    plain.close();
    renaming.close();
  });

  it("is refused to everybody but the owner in their own browser, at every button", async () => {
    const eve = await otherAdmin(its);
    const bob = await its.signedIn(await otherOwner(its));
    const buttons: [string, (held: any) => Promise<unknown>][] = [
      ["newCode", ({ pairing, ctx }) => pairing.newCode(ctx)],
      ["answer", ({ pairing, ctx }) => pairing.answer({ approval: "x", yes: true }, ctx)],
      ["unpair", ({ pairing, ctx }) => pairing.unpair({ device: "x" }, ctx)],
      ["rename", ({ pairing, ctx }) => pairing.rename({ device: "x", name: "y" }, ctx)],
      ["look", ({ address, ctx }) => address.look(ctx)],
      ["check", ({ address, ctx }) => address.check({ url: "https://nobody.invalid" }, ctx)],
      ["save", ({ address, ctx }) => address.save({ url: "https://nobody.invalid" }, ctx)],
      ["useFile", ({ address, ctx }) => address.useFile(ctx)],
      ["otherPort", ({ address, ctx }) => address.otherPort(ctx)],
      ["choose", ({ alerts, ctx }) => alerts.choose({ relay: null }, ctx)],
      ["useFile of the relay", ({ alerts, ctx }) => alerts.useFile(ctx)],
    ];
    const others: [string, PiRoamPrincipal][] = [
      ["another owner", bob],
      ["another Admin", await its.signedIn(eve)],
      ["a page a phone opened", await its.signedIn(its.ann, "oppi.mobile")],
      ["server code that acts for the owner, as a tool does", { kind: "person", person: its.ann.person as PersonId, name: "Ann" }],
      ["a session's agents", { kind: "worker", session: "s1" as never }],
      ["the server", { kind: "server" }],
    ];
    its.tailscale.there(true);
    const before = its.tailscale.asked().length;
    // The owner's page is open meanwhile: Roam gives a phone's page the very same object.
    await its.page(async () => {
      for (const [who, principal] of others) for (const [button, press] of buttons) await assert.rejects(its.page(press, principal), REFUSED, `${button} by ${who}`);
    });
    assert.equal(its.tailscale.asked().length, before);
    // Roam's own owners' objects admit him: here none does, one by one.
    for (const contract of [PhoneAddress, PhonePairing, PhoneAlerts]) await assert.rejects(its.roam.as(bob, (ctx) => ctx.get(contract as typeof PhoneAlerts, {})), /machine's owner only/, contract.name);
    its.tailscale.there(false);
  });

  it("goes from Tailscale's first word to a paired phone, whose code is only in the answer to the press", async () => {
    const { tailscale } = its;
    const look = () => its.page(({ address, ctx }) => address.look(ctx));
    assert.deepEqual(await look(), { kind: "absent" });
    tailscale.there(true);
    const offered = await look();
    assert.deepEqual([offered.kind, offered.name, offered.offer.url], ["ready", "orchard-mac.example.ts.net", "https://orchard-mac.example.ts.net:8443"]);
    assert.match(offered.offer.command, new RegExp(`serve --bg --https=8443 http://127\\.0\\.0\\.1:${gate}$`));
    // Only the two questions, ever.
    assert.deepEqual([...new Set(tailscale.asked())], ["status --json --peers=false", "serve status --json"]);

    // One that names this computer itself leads here, and to no phone: it isn't taken.
    const own = await httpsFront(cert, () => gate);
    assert.equal((await its.page(({ address, ctx }) => address.check({ url: own.url, take: true }, ctx))).result, "here");
    assert.equal((await its.settings())?.address, undefined);
    await own.close();
    const front = await namedFront(() => gate);
    // Only who asks for it has a first address saved.
    assert.equal((await its.page(({ address, ctx }) => address.check({ url: front.url }, ctx))).result, "here");
    assert.equal((await its.settings())?.address, undefined);
    const checked = await its.page(({ address, ctx }) => address.check({ url: front.url, take: true }, ctx));
    assert.deepEqual([checked.result, checked.url], ["here", front.url]);
    assert.deepEqual((await its.settings())?.address, { url: front.url });
    assert.equal(existsSync(join(its.data(), "oppi.mobile.alerts.json")), false);
    assert.equal(readFileSync(join(its.data(), "oppi.mobile.json"), "utf8"), JSON.stringify({ port: gate }));
    // Saved, the gate is open for phones, and stays so without the page.
    assert.match(await until("the gate", async () => { const got = await raw("/health"); return got.includes("200") && got; }), /"ok":true/);

    const first = await its.page(({ pairing, ctx }) => pairing.newCode(ctx));
    assert.deepEqual([inviteIn(first.link).host, inviteIn(first.link).port], ["pi.orchard.example", front.port]);
    assert.ok(first.until - Date.now() <= 10 * 60_000 && first.until - Date.now() > 9 * 60_000);
    const held = await its.page(async ({ address, pairing, alerts }) => JSON.stringify([address.now, address.checked, pairing.devices, pairing.waiting, pairing.code, alerts.relay].map(({ value }: any) => value)));
    assert.match(held, new RegExp(first.code));
    assert.doesNotMatch(held, new RegExp(`${inviteIn(first.link).pairingToken}|oppi://`));

    // One at a time, whoever asks: the page's and the command's are the same.
    const byCommand = await oppiPair(its);
    assert.deepEqual(await state(its, "pairing", "code", (code) => code), { ...(await state(its, "pairing", "code", (code) => code)), state: "open" });
    assert.equal((await scripted(its, "Late").pair(first.link)).status, 401);
    const second = await its.page(({ pairing, ctx }) => pairing.newCode(ctx));
    assert.equal((await scripted(its, "Late").pair(byCommand.url)).status, 401);
    assert.equal((await scripted(its, "Ann’s “iPhone”\n").pair(second.link)).status, 200);
    assert.deepEqual(await state(its, "pairing", "code", (code) => code.state === "paired" && code), { code: second.code, state: "paired", name: "Ann’s iPhone" });
    assert.equal((await scripted(its, "Thief").pair(second.link)).status, 401);
    const [device] = await state(its, "pairing", "devices", (devices) => devices.length === 1 && devices);
    assert.deepEqual([device.name, typeof device.at, typeof device.used], ["Ann’s iPhone", "number", "number"]);
    await front.close();
  });

  it("has the next one wait, shown and answered here as in Roam's Inbox, and gone from both", async () => {
    const code = await its.page(({ pairing, ctx }) => pairing.newCode(ctx));
    const tablet = scripted(its, "Ann's iPad", { showsApprovalCode: true });
    const answer = await tablet.pair(code.link);
    assert.equal(answer.status, 202);
    const [waiting] = await state(its, "pairing", "waiting", (all) => all.length === 1 && all);
    // The number the waiting device shows is the one the owner reads.
    assert.deepEqual([waiting.name, waiting.showsCode, waiting.code], ["Ann's iPad", true, answer.json.approvalCode]);
    assert.match(waiting.code, /^\d{6}$/);
    assert.equal((await state(its, "pairing", "code", (now) => now)).state, "waiting");
    const [asked] = await until("Roam's request", async () => { const all = await inbox(its, PairDevice.name); return all.length === 1 && all; });
    assert.match(asked!.why, new RegExp(`only if your new device shows ${waiting.code.slice(0, 3)} ${waiting.code.slice(3)}\\.`));
    await its.page(({ pairing, ctx }) => pairing.answer({ approval: waiting.approval, yes: true }, ctx));
    await until("the yes", async () => (await tablet.poll()) === 200);
    assert.deepEqual(await inbox(its, PairDevice.name), []);
    assert.deepEqual((await state(its, "pairing", "code", (now) => now.state === "paired" && now)).name, "Ann's iPad");

    // One that shows no code gets none, and the owner is told so. Answered in the Inbox, it goes from the page.
    const old = scripted(its, "Old iPad");
    const plain = await old.pair((await its.page(({ pairing, ctx }) => pairing.newCode(ctx))).link);
    assert.deepEqual(Object.keys(plain.json).sort(), ["approvalId", "expiresAt", "pendingToken", "status"]);
    const [request] = await until("Roam's request", async () => { const all = await inbox(its, PairDevice.name); return all.length === 1 && all; });
    assert.match(request!.why, /only if your new device says it is waiting for approval\. This device shows no code\./);
    await its.roam.as(its.ann, async (ctx) => withTicks(await ctx.get(Request, { request: request!.request }), "respond")!.decline({}, ctx));
    await state(its, "pairing", "waiting", (all) => all.length === 0);
    assert.equal((await state(its, "pairing", "code", (now) => now.state !== "waiting" && now)).state, "declined");
  });

  it("calls a device what the owner calls it, and unpairs it as the end of its sign-in does", async () => {
    const [device] = await state(its, "pairing", "devices", (all) => all.filter(({ name }: any) => name === "Ann's iPad"));
    const name = (name: string) => its.page(({ pairing, ctx }) => pairing.rename({ device: device.device, name }, ctx));
    await name("  Kitchen\u202e iPad ");
    await state(its, "pairing", "devices", (all) => all.some(({ name }: any) => name === "Kitchen iPad"));
    await name("");
    await state(its, "pairing", "devices", (all) => all.some(({ name }: any) => name === "Ann's iPad"));
    await its.page(({ pairing, ctx }) => pairing.unpair({ device: device.device }, ctx));
    await state(its, "pairing", "devices", (all) => all.every(({ name }: any) => name !== "Ann's iPad"));
    const signIns = await its.roam.server.host.root(async (ctx) => (await (await ctx.get(SignIns, {})).rows.ofIdentity.page({ provider: "oppi.mobile", subject: device.device }, 1, ctx)).items, context);
    assert.deepEqual(signIns, []);
  });

  it("changes nothing for phones on the old address while a new one is tried and saved", async () => {
    const now = await its.settings();
    const front = await namedFront(() => gate, "new.orchard.example");
    const checked = await its.page(({ address, ctx }) => address.check({ url: front.url }, ctx));
    assert.equal(checked.result, "here");
    // Found is not saved: this one would take another's place. And it is no news of the one in use.
    assert.notEqual(await state(its, "address", "checked", ({ url }) => url), front.url);
    assert.deepEqual((await its.settings())?.address, now?.address);
    await its.page(({ address, ctx }) => address.save({ url: front.url }, ctx));
    await state(its, "address", "now", ({ url }) => url === front.url);
    assert.match(await raw("/health"), /"ok":true/);
    await front.close();
  });

  it("goes on through a passing error of its port, says so, and gives the port back to the next run", async () => {
    const server = servers.find((each) => each.listening && (each.address() as AddressInfo).port === gate)!;
    server.emit("error", Object.assign(new Error("accept EMFILE"), { code: "EMFILE" }));
    assert.match(await raw("/health"), /"ok":true/);
    await its.page(({ address, ctx }) => address.look(ctx));
    assert.equal((await state(its, "address", "now", (now) => now)).portTaken, false);
    await its.roam.restart();
    assert.equal(server.listening, false);
    await until("the gate", async () => (await raw("/health")).includes('"ok":true'));
  });
});

describe("a port that phones can't come in by when Pi Roam starts", () => {
  let its: Pi;
  let port = 0;
  let token = "";
  const url = "https://pi.example";
  /** Longer than one try takes to come, and than two. */
  const [ONE_TRY, TWO_TRIES] = [4_500, 7_000];
  const takes = async (port: number) => {
    const other = createServer((socket) => socket.destroy()).listen(port, "127.0.0.1");
    await new Promise((resolve) => other.once("listening", resolve));
    return { free: () => new Promise((resolve) => other.close(resolve)) };
  };
  const ours = (port: number) => servers.filter((each) => each.listening && (each.address() as AddressInfo | null)?.port === port).length;
  /** What a paired phone gets there. */
  const phone = (port: number) => fetch(`http://127.0.0.1:${port}/server/info`, { headers: { authorization: `Bearer ${token}` } }).then(({ status }) => status, () => undefined);
  const said = async (port: number) => {
    await its.page(({ address, ctx }) => address.look(ctx));
    return its.page(async ({ address }) => address.now.value.port === port && address.now.value.portTaken);
  };
  before(async () => {
    port = await freePort();
    its = await pi({ mobile: { url, port } });
    token = (await scripted(its, "Ann's iPhone").pair((await oppiPair(its)).url)).json.accessToken;
    await until("the phone", async () => (await phone(port)) === 200);
  });
  after(async () => {
    failing.clear();
    await its.roam.close();
  });

  it("lets phones in by itself once another program gives it back, and says each once", async (test) => {
    const lines: string[] = [];
    test.mock.method(console, "error", (line: string) => void lines.push(line));
    const logged = () => lines.filter((line) => line.includes(`port ${port}`));
    let other: Awaited<ReturnType<typeof takes>> | undefined;
    await its.roam.restart(() => void takes(port).then((it) => (other = it)));
    await until("the word that it is taken", () => said(port));
    const before = tried.length;
    await wait(TWO_TRIES);
    assert.ok(tried.slice(before).filter((each) => each === port).length >= 2);
    assert.deepEqual([await said(port), logged().length, ours(port)], [true, 1, 1]);
    await other!.free();
    await until("the phone", async () => (await phone(port)) === 200);
    assert.deepEqual([await said(port), ours(port)], [false, 1]);
    // It is open, so nothing is tried any more.
    const then = tried.length;
    await wait(ONE_TRY);
    assert.equal(tried.slice(then).includes(port), false);
    assert.deepEqual([logged().length, /EADDRINUSE/.test(logged()[0]!), /free again/.test(logged()[1]!)], [2, true, true]);
  });

  it("stops at once when phones get another port, are switched off, or Pi Roam ends", async () => {
    const other = await freePort();
    const never = async (port: number) => {
      const from = tried.length;
      await wait(ONE_TRY);
      assert.deepEqual([tried.slice(from).includes(port), ours(port)], [false, 0]);
    };
    const takenAnew = async () => {
      await its.write("oppi.mobile.json", { port });
      await until("closed", () => ours(port) === 0);
      const by = await takes(port);
      await its.write("oppi.mobile.json", { url, port });
      await until("the word that it is taken", () => said(port));
      return by;
    };
    let by = await takenAnew();
    await its.write("oppi.mobile.json", { url, port: other });
    await until("the phone", async () => (await phone(other)) === 200);
    await by.free();
    await never(port);
    by = await takenAnew();
    await its.write("oppi.mobile.json", { port });
    await by.free();
    await never(port);
    by = await takenAnew();
    await its.roam.restart(() => {
      // The next run asks for none.
      writeFileSync(join(its.data(), "oppi.mobile.json"), JSON.stringify({ port }));
      void by.free();
    });
    await never(port);
  });

  it("leaves any other trouble until the page asks, as before", async () => {
    await its.write("oppi.mobile.json", { port });
    await until("closed", () => ours(port) === 0);
    failing.set(port, "EACCES");
    const from = tried.length;
    await its.write("oppi.mobile.json", { url, port });
    await until("the try", () => tried.slice(from).includes(port));
    await wait(ONE_TRY);
    assert.equal(tried.slice(from).filter((each) => each === port).length, 1);
    failing.clear();
    await its.page(({ address, ctx }) => address.check({}, ctx));
    assert.equal(await phone(port), 200);
  });
});

describe("the notice of a new device", () => {
  let its: Pi;
  const notices = () => inbox(its, DevicePaired.name);
  const answer = (request: RequestView["request"], done: string) => its.roam.as(its.ann, async (ctx) => withTicks(await ctx.get(Request, { request }), "respond")!.answer({ answer: { done } }, ctx));
  const decline = (request: RequestView["request"]) => its.roam.as(its.ann, async (ctx) => withTicks(await ctx.get(Request, { request }), "respond")!.decline({}, ctx));
  before(async () => {
    its = await pi({ mobile: { url: "https://pi.example", port: await freePort() } });
  });
  after(async () => {
    await its.roam.close();
    assert.deepEqual(its.roam.errors(), []);
  });
  const only = (name: string) => until(`the notice of ${name}`, async () => { const all = await notices(); return all.length === 1 && (all[0]!.input as any).device === name && all[0]; });

  it("has an unused code end with the run that made it, the page's and the command's", async () => {
    const made = [async () => (await oppiPair(its)).url, async () => (await its.page(({ pairing, ctx }) => pairing.newCode(ctx))).link as string];
    for (const make of made) {
      const link = await make();
      await its.roam.restart();
      assert.equal(await its.page(async ({ pairing }) => pairing.code.value), null);
      assert.equal((await scripted(its, "Late").pair(link)).status, 401);
    }
  });

  it("stands for the first one too, paired by oppi-pair with no page open, through a restart right after", async () => {
    const { url } = await oppiPair(its);
    assert.equal((await scripted(its, "First iPhone").pair(url)).status, 200);
    await its.roam.restart();
    const notice = await only("First iPhone");
    assert.match(notice.description, /^Paired .+: “First iPhone”\. Not you\? Open this and press Unpair\.$/);
    // Never on a phone, which could be the very one it is about.
    assert.deepEqual(await its.roam.as(its.ann, async (ctx) => waitingNow(await ctx.get(RequestInbox, {}) as never, ctx as Ctx)), []);
    await answer(notice.request, "It's mine");
    await until("its end", async () => (await notices()).length === 0);
    await its.roam.restart();
    await wait(1500);
    assert.deepEqual(await notices(), []);
    await state(its, "pairing", "devices", (all) => all.length === 1);
  });

  it("unpairs at Unpair alone, not at Decline, and goes when the device is unpaired another way", async () => {
    const pairOne = async (name: string) => {
      const phone = scripted(its, name);
      assert.equal((await phone.pair((await oppiPair(its)).url)).status, 202);
      const [asked] = await until("Roam's request", async () => { const all = (await inbox(its, PairDevice.name)).filter(({ input }) => (input as any).device === name); return all.length === 1 && all; });
      await its.roam.as(its.ann, async (ctx) => withTicks(await ctx.get(Request, { request: asked!.request }), "respond")!.answer({ answer: {} }, ctx));
      await until("the yes", async () => (await phone.poll()) === 200);
      return only(name);
    };
    await answer((await pairOne("Stranger")).request, "Unpair");
    await state(its, "pairing", "devices", (all) => all.length === 1 && all[0].name === "First iPhone");
    await until("its end", async () => (await notices()).length === 0);
    // Decline closes the entry, for good, and the device stays.
    await decline((await pairOne("Declined")).request);
    await until("its end", async () => (await notices()).length === 0);
    await its.roam.restart();
    await wait(1500);
    assert.deepEqual(await notices(), []);
    await state(its, "pairing", "devices", (all) => all.length === 2 && all.some(({ name }: { name: string }) => name === "Declined"));
    await pairOne("Another");
    const all = await state(its, "pairing", "devices", (now) => now.length === 3 && now);
    await its.page(({ pairing, ctx }) => pairing.unpair({ device: all.find(({ name }: { name: string }) => name === "Another").device }, ctx));
    await until("its end", async () => (await notices()).length === 0);
  });
});

it("does an Unpair whose device isn't known at that moment, once it is", async () => {
  const stranger = { device: "d", fresh: true, called: "Stranger" } as unknown as PairedPhone;
  const phones = changing<readonly PairedPhone[] | undefined>([stranger]);
  const notices = changing([{ device: "d", request: "r", over: false }]);
  const outcome = changing<unknown>({ kind: "open" });
  const unpaired: string[] = [];
  const closed: boolean[] = [];
  const stop = new AbortController();
  const ctx = withAbortSignal(stop.signal, context) as Ctx;
  const root = Object.defineProperty(withAbortSignal(stop.signal, context), "get", { value: async () => ({ outcome }) }) as Ctx;
  const watching = watchNotices(
    {
      host: { root: async (work: (its: Ctx) => unknown) => work(root) } as never,
      phones,
      notices,
      store: { note: async ({ over }) => void closed.push(over) },
      unpair: async (device) => void unpaired.push(device),
    },
    ctx,
  ).catch(() => {});
  try {
    await wait(100);
    phones.set(undefined);
    outcome.set({ kind: "resolved", result: { done: "Unpair" } });
    await wait(400);
    assert.deepEqual([unpaired, closed], [[], []]);
    phones.set([stranger]);
    await until("the unpairing", () => unpaired.length === 1 && closed.length === 1);
  } finally {
    stop.abort();
    // Nothing else ends a made-up list.
    phones.fail(new Error("over"));
    await watching;
  }
});

it("tells of no device that was paired before Roam's Inbox could tell of it", async () => {
  const phone = (device: string, fresh: boolean) => ({ device, fresh, called: device, at: 0, used: 0, person: "p", name: "Ann", signIn: "s", key: {}, open: [] }) as unknown as PairedPhone;
  const phones = changing<readonly PairedPhone[] | undefined>(undefined);
  const noted: string[] = [];
  const stop = new AbortController();
  const watching = watchNotices(
    {
      host: { root: async () => "request" as never },
      phones,
      notices: changing([]),
      store: { note: async ({ device }) => void noted.push(device) },
      unpair: async () => {},
    },
    withAbortSignal(stop.signal, context) as Ctx,
  ).catch(() => {});
  await wait(100);
  phones.set([phone("before the update", false)]);
  await wait(400);
  assert.equal(noted.length, 0);
  phones.set([phone("before the update", false), phone("since", true)]);
  await until("the new one's", () => noted.includes("since"));
  assert.ok(!noted.includes("before the update"));
  stop.abort();
  phones.fail(new Error("over"));
  await watching;
});

describe("a Pi set up by files", () => {
  const relay = "https://push.example.com";
  let its: Pi;
  let mobile = "";
  let port = 0;
  const alerts = `// my relay\n{ "relay": "${relay}" }\n`;
  before(async () => {
    port = await freePort();
    mobile = `{\n  // our proxy\n  "url": "https://pi.example:9443/",\n  "tlsCertFingerprint": "sha256:abc",\n  "port": ${port},\n  "pages": true,\n  "questions": false,\n}\n`;
    its = await pi();
    await its.write("oppi.mobile.json", mobile);
    await its.write("oppi.mobile.alerts.json", alerts);
  });
  after(async () => {
    await its.roam.close();
    assert.deepEqual(its.roam.errors(), []);
  });
  const files = () => [readFileSync(join(its.data(), "oppi.mobile.json"), "utf8"), readFileSync(join(its.data(), "oppi.mobile.alerts.json"), "utf8")];
  const byFiles = () => ({ address: { url: "https://pi.example:9443/", tlsCertFingerprint: "sha256:abc" }, relay, port, pages: true, chosen: [], file: { address: { url: "https://pi.example:9443/", tlsCertFingerprint: "sha256:abc" }, relay, port } });

  it("is as it was, and is shown as it is, for as long as nothing is chosen on the page", async () => {
    await until("the files", async () => (await its.settings())?.relay);
    assert.deepEqual(await its.settings(), byFiles());
    const { url } = await oppiPair(its);
    assert.deepEqual([inviteIn(url).host, inviteIn(url).port], ["pi.example", 9443]);
    assert.deepEqual(await state(its, "address", "now", (now) => now), { url: "https://pi.example:9443", from: "file", file: "https://pi.example:9443", port, roam: its.roam.server.port, portTaken: false, pages: true });
    assert.deepEqual(await its.page(async ({ alerts }) => [alerts.relay.value, alerts.from.value, alerts.file.value]), [relay, "file", relay]);
    // Looking and trying change nothing.
    await its.page(async ({ address, ctx }) => {
      await address.look(ctx);
      assert.notEqual((await address.check({}, ctx)).result, "here");
    });
    assert.deepEqual([await its.settings(), files()], [byFiles(), [mobile, alerts]]);
    assert.deepEqual(readdirSync(its.data()).filter((name) => /^oppi\.mobile.*json/.test(name)).sort(), ["oppi.mobile.alerts.json", "oppi.mobile.json"]);
  });

  it("has a choice of the page stand until that very value changes in the file, a restart in between or not", async () => {
    const alertsNow = () => its.page(async ({ alerts }) => [alerts.relay.value, alerts.from.value, alerts.file.value]);
    const choose = (relay: string | null) => its.page(({ alerts, ctx }) => alerts.choose({ relay }, ctx));
    await choose(null);
    await until("off", async () => (await its.settings())?.relay === undefined);
    assert.deepEqual(await alertsNow(), [null, "page", relay]);
    await its.roam.restart();
    await until("still off", async () => (await its.settings())?.chosen.includes("relay"));
    assert.equal((await its.settings())?.relay, undefined);
    // Another value of another file is none of its business.
    await its.write("oppi.mobile.json", mobile.replace('"pages": true', '"pages": false'));
    assert.deepEqual([(await its.settings())?.pages, (await its.settings())?.relay], [false, undefined]);
    await its.write("oppi.mobile.alerts.json", { relay: "https://other.example.com" });
    await until("the file's", async () => (await its.settings())?.relay === "https://other.example.com");
    // And back to what it was: the choice is gone for good.
    await its.write("oppi.mobile.alerts.json", alerts);
    await until("the file's", async () => (await its.settings())?.relay === relay);
    await choose("https://mine.example.com");
    await until("the page's", async () => (await its.settings())?.relay === "https://mine.example.com");
    // Turned off, a relay of one's own is kept in mind, to be turned on again.
    await choose(null);
    await until("off", async () => (await its.settings())?.relay === undefined);
    assert.equal(await its.page(async ({ alerts }) => alerts.last.value), "https://mine.example.com");
    await choose("https://mine.example.com");
    await until("on again", async () => (await its.settings())?.relay === "https://mine.example.com");
    await its.page(({ alerts, ctx }) => alerts.useFile(ctx));
    await until("the file's", async () => (await its.settings())?.relay === relay);
    await assert.rejects(choose("https://x.example.com/path"), /relayNone/);
    assert.deepEqual(files()[1], alerts);
  });

  it("goes over to an address found here, with the certificate's pin left behind, and back", async () => {
    const front = await namedFront(() => port);
    await its.page(async ({ address, ctx }) => {
      assert.equal((await address.check({ url: front.url }, ctx)).result, "here");
      await address.save({ url: front.url }, ctx);
    });
    await until("the page's", async () => (await its.settings())?.address?.url === front.url);
    assert.deepEqual([(await its.settings())?.address, (await its.settings())?.chosen], [{ url: front.url }, ["address"]]);
    assert.deepEqual(await state(its, "address", "now", ({ from, file }) => [from, file]), ["page", "https://pi.example:9443"]);
    await its.page(({ address, ctx }) => address.useFile(ctx));
    await until("the file's", async () => (await its.settings())?.address?.tlsCertFingerprint === "sha256:abc");
    await front.close();
  });

  it("says that another program has the port, and takes one that is free", async () => {
    const taken = createServer().listen(0, "127.0.0.1");
    await new Promise((resolve) => taken.once("listening", resolve));
    const { port: theirs } = taken.address() as AddressInfo;
    await its.write("oppi.mobile.json", { url: "https://pi.example:9443/", port: theirs });
    await its.page(({ address, ctx }) => address.look(ctx));
    await state(its, "address", "now", ({ portTaken }) => portTaken);
    await its.page(({ address, ctx }) => address.otherPort(ctx));
    const now = await state(its, "address", "now", (now) => !now.portTaken && now.port !== theirs && now);
    await until("the gate", async () => (await fetch(`http://127.0.0.1:${now.port}/health`).catch(() => undefined))?.ok);
    taken.close();
  });

  it("has pages on with no line, off when the line says false, and off when the file can't be read cleanly", async () => {
    const runtime = (await its.roam.server.host.registry(ServerRuntime, context)).value;
    const at = { url: "https://pi.example:9443/", port };
    const front = await namedFront(() => port);
    try {
      await its.write("oppi.mobile.json", at);
      await until("on by default", async () => (await its.settings())?.pages === true);
      await its.write("oppi.mobile.json", { ...at, pages: true });
      await until("on when true", async () => (await its.settings())?.pages === true);
      await its.write("oppi.mobile.json", { ...at, pages: false });
      await until("off when false", async () => (await its.settings())?.pages === false);
      await its.write("oppi.mobile.json", { ...at, pages: true });
      await until("on again", async () => (await its.settings())?.pages === true);
      await its.write("oppi.mobile.json", { ...at, pages: "false" });
      await until("off for a wrong type", async () => (await its.settings())?.pages === false);
      const report = await runtime.config.check(context);
      assert.ok(report.files.find((f) => f.name === "oppi.mobile.json")?.problems.length, "refused as not a boolean");
      await its.write("oppi.mobile.json", { ...at, pages: true });
      await until("on before a syntax error", async () => (await its.settings())?.pages === true);
      await its.write("oppi.mobile.json", `{ "url": "https://pi.example:9443/", "port": ${port}, `);
      await until("off for a syntax error", async () => (await its.settings())?.pages === false);
      const broken = await runtime.config.check(context);
      assert.ok(broken.files.find((f) => f.name === "oppi.mobile.json")?.problems.length, "refused as a syntax error");
      // With an address saved on the page, a broken file still leaves pages off after a restart.
      await its.write("oppi.mobile.json", { ...at, pages: true });
      await until("on before saving the address", async () => (await its.settings())?.pages === true);
      await its.page(async ({ address, ctx }) => {
        assert.equal((await address.check({ url: front.url }, ctx)).result, "here");
        await address.save({ url: front.url }, ctx);
      });
      await until("the page's address", async () => (await its.settings())?.chosen.includes("address") && (await its.settings())?.address?.url === front.url);
      // Keep a port of the page's own, so the restarted Pi does not try the default one.
      const taken = createServer().listen(0, "127.0.0.1");
      await new Promise((resolve) => taken.once("listening", resolve));
      const { port: theirs } = taken.address() as AddressInfo;
      await its.write("oppi.mobile.json", { ...at, port: theirs, pages: true });
      await its.page(({ address, ctx }) => address.look(ctx));
      await state(its, "address", "now", ({ portTaken }) => portTaken);
      await its.page(({ address, ctx }) => address.otherPort(ctx));
      const own = await until("another port", async () => {
        const now = (await its.settings())?.port;
        return now !== undefined && now !== theirs ? now : false;
      });
      taken.close();
      await until("the page's port", async () => (await its.settings())?.port === own && (await its.settings())?.chosen.includes("port"));
      await its.write("oppi.mobile.json", `{ "url": "https://pi.example:9443/", "port": ${port}, `);
      await its.roam.restart();
      await until("off after a restart with a broken file", async () => (await its.settings())?.pages === false);
      const restarted = await its.settings();
      assert.equal(restarted?.address?.url, front.url, "the address saved on the page stays");
      assert.equal(restarted?.port, own, "the port saved on the page stays");
      assert.equal(await state(its, "address", "now", (now) => (now.pages === false ? "off" : undefined)), "off");
    } finally {
      await its.write("oppi.mobile.json", mobile);
      await front.close();
    }
    await until("back to the file", async () => (await its.settings())?.pages === true);
  });
});
