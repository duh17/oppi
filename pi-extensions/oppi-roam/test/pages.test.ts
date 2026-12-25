import assert from "node:assert/strict";
import { createServer, type IncomingHttpHeaders, type IncomingMessage, request } from "node:http";
import { type AddressInfo, connect } from "node:net";
import { afterEach, beforeEach, it, mock } from "node:test";
import { gatePath, isItemAddress, makeGate } from "../phone/gate.ts";
import { CODE_MS, cookieOf, GRACE_MS, Pages, type PageSession } from "../phone/pages.ts";

const BASE = "/x/oppi.mobile";
const MINUTES = 60_000;
const signIn = "s1" as never;

/** A page of `device` opened by a link used at once. */
const opened = (pages: Pages, device = "phone") => pages.redeem(pages.link(device, signIn, "/w/a"))?.session as PageSession;
/** Whether each of its secrets still counts: the cookie at the gate, the token in Roam. */
const counts = (pages: Pages, session: PageSession) => [
  pages.byCookie(`other=1; ${cookieOf(session).split("; ", 1)[0]}`) === session,
  pages.byToken(session.token) === session,
];

it("lets a page session reach what Roam's page asks for, and nothing else of Roam", () => {
  const page = ["/", "/w/a/b?modal=x", "/-/settings", "/at/w/a", "/chord", "/_chord/web/plugin/a.js", "/_pi-roam/signed-in", "/tokens.css", "/sw.js", "/fonts/a.woff2", "/icons/a.svg", "/x/pi.files/download/w/m/a%20b"];
  for (const path of page) assert.deepEqual([gatePath(path, BASE, true), gatePath(path, BASE)], [path, BASE + path]);
  const kept = ["/_pi-roam/sign-in/owner/", "/_pi-roam/invite/", "/_pi-roam/sign-out", "/_p4/signed-in", "/_chord/tui/a", "/x/oppi.mobile/me", "/x/oppi%2Emobile/me", "/%5Fpi-roam/sign-out", "/workspaces", "/web-pages/sign-in", "/chord/a"];
  for (const path of kept) assert.equal(gatePath(path, BASE, true), BASE + path);
  for (const path of ["/w/../_pi-roam/sign-out", "/w/%2e%2E/x", "/x/pi.files/a%2fb", "//x/pi.files/a", "/w/a\\b", "/w//a"]) assert.equal(gatePath(path, BASE, true), undefined, path);
});

it("opens links only to an item's own page", () => {
  assert.equal(isItemAddress("/at/w/a-1/t/b-2?app=oppi.mobile.thing"), true);
  for (const path of ["", "/", "/at/w/a/t/b?view=pi.canvas.board", "/w/a/t/b?app=oppi.mobile.thing", "/at/w/a/t/b?app=oppi.mobile.thing\n", "/w/a/t/b", "/at/w/a", "/at/w/a/t/b", "/at/w/a/t/b/settings", "/at/w/a/t/b?app=x", "/at/w/a/t/b?app=oppi.mobile.setup", "/at/w/a/t/b?app=oppi.mobile.thing&modal=y", "/at/w/a/t/b?app=oppi.mobile.thing&view=x", "/at/w/a?app=oppi.mobile.thing", "/at/w/a/t/b?view=x&modal=y", "/at/w/../t/b?view=x", "//other.example", "https://other.example/", "/w/../x", "/chord", "/x/pi.files/a", "/_pi-roam/sign-out", "/me"]) assert.equal(isItemAddress(path), false, path);
});

beforeEach(() => mock.timers.enable({ apis: ["setTimeout", "Date"], now: 1_000_000 }));
afterEach(() => mock.timers.reset());

it("a link's code works once, for a minute, and starts a page with two separate secrets", () => {
  const pages = new Pages();
  pages.seen("phone", Date.now() + 10 * MINUTES);
  const code = pages.link("phone", signIn, "/w/a");
  const page = pages.redeem(code);
  assert.equal(page?.path, "/w/a");
  assert.equal(pages.redeem(code), undefined);
  const session = page.session;
  assert.deepEqual(counts(pages, session), [true, true]);
  assert.deepEqual([pages.byToken(session.cookie), pages.byCookie(`__Host-oppi-page=${session.token}`)], [undefined, undefined]);
  // Roam's check of an open link reads the phone's own sign-in here.
  assert.match(session.token, /^s1\.[\w-]{43}$/);
  const late = pages.link("phone", signIn, "/");
  mock.timers.tick(CODE_MS);
  assert.equal(pages.redeem(late), undefined);
  pages.end();
});

it("a page lasts while its phone shows valid access tokens, then closes what it has open", () => {
  const pages = new Pages();
  const first = Date.now() + 10 * MINUTES;
  pages.seen("phone", first);
  const session = opened(pages);
  const socket = { destroy: mock.fn() };
  session.open.add(socket);
  mock.timers.tick(9 * MINUTES);
  pages.seen("phone", Date.now() + 10 * MINUTES);
  // A request that was under way with the older token.
  pages.seen("phone", first);
  mock.timers.tick(10 * MINUTES + GRACE_MS - 1);
  assert.deepEqual([...counts(pages, session), socket.destroy.mock.callCount()], [true, true, 0]);
  mock.timers.tick(1);
  assert.deepEqual([...counts(pages, session), socket.destroy.mock.callCount()], [false, false, 1]);
});

it("a page whose time ran out stays ended when the phone's new access is seen before its time was looked at", () => {
  const pages = new Pages();
  pages.seen("phone", Date.now() + 10 * MINUTES);
  const session = opened(pages);
  const socket = { destroy: mock.fn() };
  session.open.add(socket);
  const unused = pages.link("phone", signIn, "/");
  // The computer slept: the clock went on, no timer ran.
  mock.timers.reset();
  mock.timers.enable({ apis: ["Date"], now: 1_000_000 + 10 * MINUTES + GRACE_MS });
  pages.seen("phone", Date.now() + 10 * MINUTES);
  assert.deepEqual([...counts(pages, session), socket.destroy.mock.callCount(), pages.redeem(unused)], [false, false, 1, undefined]);
  // What the phone opens from now on lasts as ever.
  assert.deepEqual(counts(pages, opened(pages)), [true, true]);
  pages.end();
});

it("a phone's end ends its pages and unused links at once, and no other phone's", () => {
  const pages = new Pages();
  for (const device of ["phone", "other"]) pages.seen(device, Date.now() + 10 * MINUTES);
  const [session, other] = [opened(pages), opened(pages, "other")];
  const socket = { destroy: mock.fn() };
  session.open.add(socket);
  const unused = pages.link("phone", signIn, "/");
  pages.end("phone");
  assert.deepEqual([...counts(pages, session), socket.destroy.mock.callCount(), pages.redeem(unused)], [false, false, 1, undefined]);
  assert.deepEqual(counts(pages, other), [true, true]);
  pages.end();
  assert.deepEqual(counts(pages, other), [false, false]);
});

it("the gate keeps the page's cookie, marks what it passes, and ends a page's answers and sockets with its session", async () => {
  mock.timers.reset();
  let seen: { url: string | undefined; headers: IncomingHttpHeaders } | undefined;
  const roam = createServer((incoming, response) => {
    seen = { url: incoming.url, headers: incoming.headers };
    response.write("a part");
  }).on("upgrade", (_request, socket) => socket.on("error", () => {}).write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"));
  roam.listen(0, "127.0.0.1");
  await new Promise((resolve) => roam.once("listening", resolve));
  const pages = new Pages();
  pages.seen("phone", Date.now() + 10 * MINUTES);
  const session = opened(pages);
  const gate = makeGate(BASE, () => (roam.address() as AddressInfo).port, () => ({ session: (cookie) => pages.byCookie(cookie), mark: ["X-Forwarded-Gate", "secret"] }));
  gate.server.listen(0, "127.0.0.1");
  await new Promise((resolve) => gate.server.once("listening", resolve));
  const { port } = gate.server.address() as AddressInfo;
  const cookie = cookieOf(session).split("; ", 1)[0] ?? "";
  try {
    const answer = await new Promise<IncomingMessage>((resolve) => {
      request({ host: "127.0.0.1", port, path: "/w/a", headers: { cookie, "x-forwarded-gate": "forged" } }, resolve).end();
    });
    const cut = new Promise((resolve) => answer.once("error", resolve).resume());
    assert.deepEqual([seen?.url, seen?.headers.cookie, seen?.headers["x-forwarded-gate"]], ["/w/a", undefined, "secret"]);
    // A non-WebSocket page route cannot be upgraded even with a valid page cookie.
    const rejected = await new Promise<string>((resolve) => {
      let got = "";
      const bad = connect(port, "127.0.0.1", () => bad.write(`GET /w/a HTTP/1.1\r\nHost: x\r\nCookie: ${cookie}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n`));
      bad.on("data", (chunk) => {
        got += chunk.toString("utf8");
      });
      bad.on("error", () => {});
      bad.on("close", () => resolve(got));
    });
    assert.equal(rejected, "");
    const socket = connect(port, "127.0.0.1", () => socket.write(`GET /chord HTTP/1.1\r\nHost: x\r\nCookie: ${cookie}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n`));
    await new Promise((resolve) => socket.once("data", resolve));
    const closed = new Promise((resolve) => socket.once("close", resolve));
    pages.end("phone");
    await Promise.all([cut, closed]);
  } finally {
    gate.close();
    roam.closeAllConnections();
    roam.close();
  }
});
