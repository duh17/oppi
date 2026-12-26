// Views of MCP servers' tools (MCP Apps) on a real Pi Roam: an agent calls a tool as ever, a paired phone gets its view and
// is its host. The server is a made-up one on this computer, honest first and then not.

import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, type PiRoamPrincipal, withTicks } from "@earendil-works/pi-roam/v1";
import { ThisDevice } from "@earendil-works/pi-roam/v1/environments";
import { McpServerKind } from "@earendil-works/pi-roam/v1/mcp";
import { OneThing } from "@earendil-works/pi-roam/v1/server";
import { callAnswer, person } from "@earendil-works/pi-roam/v1/testing";
import { McpViews } from "../contract.ts";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { McpCalls } from "../mcp-apps/contract.ts";
import { guardedFetch, isPublicAddress, Unreachable, urlProblem } from "../mcp-apps/fetch.ts";
import { policyProblem, reachProblem } from "../mcp-apps/reach.ts";
import { McpServers } from "../mcp-apps/client.ts";
import { isNamed, McpApps, mcpCallsOf } from "../mcp-apps/server.ts";
import { McpAppStore } from "../mcp-apps/store.ts";
import { namePart, serverIn } from "../mcp-apps/worker.ts";
import { isGone } from "../phone/follow.ts";
import { mcpAppRoutes } from "../phone/mcp-apps.ts";
import { BASE } from "../plugin.ts";
import { mcpServer, page, PAGE, PAGE_URI, TOOLS } from "./mcp-server.ts";
import { freePort } from "./port.ts";
import { GLOBAL } from "./roam.ts";
import { chat as chatIn, oppiPair, type Pi, pi, scripted, until } from "./setup.ts";

type Ref = { id: string; server: { id: string; name: string; host: string }; tool: string; resourceUri: string };
let its: Pi;
let maps: Awaited<ReturnType<typeof mcpServer>>;
/** One that takes its time to list its tools when this plugin asks, whose requests want no encoding, and none for Pi Roam. */
let slow: typeof maps;
let list: () => void = () => {};
let token = "";
let orchard = "";
const EXTENSION = "io.modelcontextprotocol/ui";

const configure = (servers: object) => {
  mkdirSync(join(homedir(), ".config/pi"), { recursive: true });
  writeFileSync(join(homedir(), ".config/pi/mcp.json"), JSON.stringify({ mcpServers: servers }));
};
before(async () => {
  maps = await mcpServer();
  const wanted = new Promise<void>((resolve) => (list = resolve));
  slow = await mcpServer({ "tools/list": async (_params, { headers }) => { if (headers["accept-encoding"] === "identity") await wanted; return { tools: Object.values(TOOLS) }; } });
  configure({ "my-maps": { url: maps.url }, "slow-maps": { url: slow.url }, spare: { command: "true" } });
  its = await pi({ mobile: { url: "https://my-pi.example.com:8443", port: await freePort(), mcpViews: true } });
  token = (await scripted(its, "Ann's iPhone").pair((await oppiPair(its)).url)).json.accessToken;
  orchard = (await chatIn(its, "First", [])).project;
});
after(async () => {
  await its.roam.close();
  maps.close();
  slow.close();
});

const http = async (method: string, path: string, body?: unknown) => {
  const answer = await fetch(`http://127.0.0.1:${its.roam.server.port}${BASE}${path}`, { method, headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
  return { status: answer.status, headers: answer.headers, json: (await answer.json()) as any };
};
const script = (code: string) => callAnswer("codemode", { code });
const SHOW = 'await tools.mcp__my_maps__show_map({ place: "Fern Hill" })';

/** A chat's stream as the app has it open, with the views in it. */
async function open(session: string, attach: object = {}) {
  const frames: JsonRecord[] = [];
  const socket = new WebSocket(`ws://127.0.0.1:${its.roam.server.port}${BASE}/workspaces/${orchard}/sessions/${session}/stream`, { headers: { authorization: `Bearer ${token}` } } as never);
  socket.addEventListener("message", ({ data }) => frames.push(JSON.parse(String(data))));
  await until("the stream", () => frames.some(({ type }) => type === "connected"));
  socket.send(JSON.stringify({ type: "attach", ...attach }));
  /** By entry, as the app holds them. */
  const apps = () => [...new Map(frames.flatMap(({ entries }) => (entries as JsonRecord[] | undefined) ?? []).map((entry) => [entry.id, entry])).values()].flatMap(({ toolResult }) => ((toolResult as { apps?: Ref[] } | undefined)?.apps ? [(toolResult as { apps: Ref[] }).apps] : []));
  return { frames, apps, close: () => socket.close() };
}
/** A chat whose agent runs `code`, and the views the phone has then. */
async function shown(name: string, code: string, count = 1) {
  const talk = await chatIn(its, name, [script(code), "There."], { inside: orchard });
  const app = await open(talk.session);
  await talk.say("Show me.");
  await talk.came();
  const [refs = []] = count === 0 ? [] : await until("the views", () => app.apps().some((all) => all.length === count) && app.apps());
  app.close();
  return { ...talk, refs };
}
const asks = (session: string, id: string) => {
  let number = 0;
  return async (method: string, params?: object) => {
    const own = (number += 1);
    const { status, json } = await http("POST", `/sessions/${session}/mcp-apps/${id}/mcp`, { jsonrpc: "2.0", id: own, method, params });
    if (status === 200 || status === 429) assert.deepEqual([json.jsonrpc, json.id], ["2.0", own]);
    return { status, result: json.result, error: json.error };
  };
};

it("gives a tool with a page its view by itself, made by a script, live and when the chat is opened again", async () => {
  assert.deepEqual((await http("GET", "/server/info")).json.capabilities[EXTENSION], { version: "2026-01-26", mimeTypes: ["text/html;profile=mcp-app"], viewState: { maxBytes: 65536 } });
  const { session, refs } = await shown("Hills", `const map = ${SHOW}; await tools.mcp__my_maps__find_place({}); return map.isError`);
  const [ref] = refs;
  assert.deepEqual(refs, [{ id: ref!.id, server: { id: ref!.server.id, name: "my-maps", host: new URL(maps.url).host }, tool: "show-map", resourceUri: PAGE_URI }]);
  assert.match(ref!.id, /^[\w-]{22}$/);
  // What the agent's result is, nothing of ours is in it.
  const [result] = (await its.roam.as(its.ann, async () => (await chatEntries(session)).filter(({ kind }) => kind === "pi.tool-result")));
  assert.equal(JSON.stringify(result).includes(ref!.id), false);
  const again = await open(session);
  assert.deepEqual(await until("them again", () => again.apps()[0]), refs);
  again.close();
  const cut = await open(session, { previewBytes: 8 });
  assert.deepEqual(await until("them cut", () => cut.apps()[0]), refs);
  cut.close();
  const answer = await http("GET", `/sessions/${session}/mcp-apps/${ref!.id}`);
  assert.equal(answer.headers.get("cache-control"), "no-store");
  assert.deepEqual([answer.status, answer.json], [200, {
    server: ref!.server,
    tool: TOOLS.show,
    arguments: { place: "Fern Hill" },
    result: { content: [{ type: "text", text: "show-map done" }], structuredContent: { given: { place: "Fern Hill" } } },
    viewState: null,
    mayAsk: true,
  }]);
  // The server was told what we are, and never of who.
  const hello = maps.asked.filter(({ method, params }) => method === "initialize" && (params.clientInfo as JsonRecord).name === "oppi");
  assert.ok(hello.length > 0);
  assert.deepEqual((hello[0]!.params.capabilities as any).extensions, { [EXTENSION]: { mimeTypes: ["text/html;profile=mcp-app"] } });
  assert.equal(hello[0]!.headers.authorization, undefined);
});
const chatEntries = async (session: string): Promise<readonly Entry[]> => {
  const { openSession } = await import("../phone/session.ts");
  return its.roam.as(its.ann, async (ctx) => (await withTicks((await openSession(ctx as Ctx, session)).feed, "read")!.entries({ order: "ascending", limit: 100 }, ctx)).items as unknown as Entry[]);
};

it("sends a view that is found out after its result was, and holds up neither the agent nor the chat", async () => {
  const talk = await chatIn(its, "Slow", [script("return await tools.mcp__slow_maps__show_map({})"), "There."], { inside: orchard });
  const app = await open(talk.session);
  await talk.say("Show me.");
  await until("the answer", () => JSON.stringify(app.frames).includes("There."));
  assert.deepEqual(app.apps(), []);
  list();
  const [refs] = await until("the view", () => app.apps().length > 0 && app.apps());
  assert.equal(refs![0]!.server.name, "slow-maps");
  app.close();
});

it("names each of a script's views in order, four at most, and none for a call that failed", async () => {
  maps.answers["tools/call"] = ({ name, arguments: given }) => ((given as { n: number }).n === 1 ? { isError: true, content: [{ type: "text", text: "No such hill" }] } : { content: [{ type: "text", text: `${name} ${(given as { n: number }).n}` }] });
  const { session, refs } = await shown("Many", "for (let n = 0; n < 7; n += 1) await tools.mcp__my_maps__show_map({ n })", 4);
  assert.deepEqual(await Promise.all(refs.map(async ({ id }) => (await http("GET", `/sessions/${session}/mcp-apps/${id}`)).json.arguments.n)), [0, 2, 3, 4]);
  delete (maps.answers as Record<string, unknown>)["tools/call"];
  maps.answers["tools/call"] = ({ name, arguments: given }) => ({ content: [{ type: "text", text: `${name} done` }], structuredContent: { given }, _meta: { hint: "from the server" } });
});

it("passes a view's requests on as they are, and only those it may make", async () => {
  const { session, refs } = await shown("Asking", `return ${SHOW}`);
  const ask = asks(session, refs[0]!.id);
  maps.answers["resources/read"] = ({ uri }) => (uri === PAGE_URI ? page({ csp: { connectDomains: ["https://tiles.example.org", "wss://live.example.org"], resourceDomains: ["https://*.example.net"] }, prefersBorder: false }) : { contents: [{ uri, mimeType: "text/plain", text: "Beans" }] });
  assert.deepEqual((await ask("resources/read", { uri: PAGE_URI })).result, page({ csp: { connectDomains: ["https://tiles.example.org", "wss://live.example.org"], resourceDomains: ["https://*.example.net"] }, prefersBorder: false }));
  assert.deepEqual((await ask("resources/read", { uri: "maps://beans" })).result, { contents: [{ uri: "maps://beans", mimeType: "text/plain", text: "Beans" }] });
  assert.deepEqual((await ask("tools/call", { name: "load_tiles", arguments: { x: 1 } })).result, { content: [{ type: "text", text: "load_tiles done" }], structuredContent: { given: { x: 1 } }, _meta: { hint: "from the server" } });
  assert.equal((await ask("tools/call", { name: "find_place" })).error, undefined);
  const before = maps.count("tools/call");
  for (const [name, why] of [["delete_place", /may only read/], ["silent", /may only read/], ["secret_plan", /isn't for views/], ["nothing", /no tool/]] as const) {
    const { status, error } = await ask("tools/call", { name, arguments: {} });
    assert.deepEqual([status, error.code, why.test(error.message)], [200, -32000, true], `${name}: ${error.message}`);
  }
  for (const [method, params, code] of [
    ["tools/list", {}, -32601], ["ui/message", {}, -32601], ["sampling/createMessage", {}, -32601], ["initialize", {}, -32601], ["prompts/get", {}, -32601], ["constructor", {}, -32601],
    ["tools/call", {}, -32602], ["tools/call", { name: "load_tiles", arguments: [] }, -32602], ["tools/call", { name: "load_tiles", arguments: { at: "x".repeat(64 * 1024) } }, -32602], ["resources/read", {}, -32602], ["resources/read", { uri: 7 }, -32602],
  ] as const) assert.equal((await ask(method, params)).error.code, code, `${method} ${JSON.stringify(params).slice(0, 60)}`);
  assert.equal(maps.count("tools/call"), before);
  for (const wrong of [null, 7, [], {}, { jsonrpc: "2.0", method: "ping" }, { jsonrpc: "1.0", id: 1, method: "ping" }, { jsonrpc: "2.0", id: {}, method: "ping" }, { jsonrpc: "2.0", id: 1, method: "tools/call", params: [] }])
    assert.equal((await http("POST", `/sessions/${session}/mcp-apps/${refs[0]!.id}/mcp`, wrong)).json.error.code, -32600, JSON.stringify(wrong));
  // The server's own refusal, in its words.
  maps.answers["tools/call"] = () => { throw new Error("The tiles are wet."); };
  assert.deepEqual((await ask("tools/call", { name: "load_tiles" })).error, { code: -32050, message: "The tiles are wet." });
  maps.answers["tools/call"] = ({ name, arguments: given }) => ({ content: [{ type: "text", text: `${name} done` }], structuredContent: { given } });
});

it("keeps a view's state for its person and its call alone, through a restart", async () => {
  const { session, refs } = await shown("Kept", `${SHOW}; return ${SHOW}`, 2);
  const [first, second] = refs.map(({ id }) => id) as [string, string];
  const ask = asks(session, first);
  assert.deepEqual((await ask("ui/set-view-state", { state: { zoom: 4 } })).result, {});
  for (const state of [undefined, 7, "x", [1]]) assert.equal((await ask("ui/set-view-state", { state })).error.code, -32602);
  assert.deepEqual((await ask("ui/set-view-state", { state: { at: "x".repeat(64 * 1024) } })).error, { code: -32602, message: "View state too large" });
  const stateOf = async (id: string) => (await http("GET", `/sessions/${session}/mcp-apps/${id}`)).json.viewState;
  assert.deepEqual([await stateOf(first), await stateOf(second)], [{ zoom: 4 }, null]);
  // Nobody else gets it, who may read the chat too.
  const bob = await person(its.roam.server, { name: "Bob", in: [orchard as never], role: "viewer" }, context);
  const read = (who: PiRoamPrincipal) => its.roam.as(who, async (ctx) => (await ctx.get(McpAppStore, {})).viewState({ id: first, person: (who as unknown as { person: never }).person }, ctx));
  assert.deepEqual([await read(its.ann), await read(bob)], [{ zoom: 4 }, null]);
  await its.roam.restart();
  assert.deepEqual([await read(its.ann), await read(bob)], [{ zoom: 4 }, null]);
  assert.deepEqual((await ask("ui/set-view-state", { state: null })).result, {});
  assert.equal(await stateOf(first), null);
});

it("refuses a page that is none, too large or wants to reach what none may, in words", async () => {
  const { session, refs } = await shown("Pages", `return ${SHOW}`);
  const ask = asks(session, refs[0]!.id);
  const wrongs: [object, RegExp][] = [
    [page({}, { mimeType: "text/html" }), /kind that Oppi doesn't show/], [page({}, { mimeType: undefined }), /kind/], [page({}, { text: "" }), /empty/], [page({}, { text: "x".repeat(5 * 1024 * 1024 + 1) }), /larger than 5 MB/],
    [{ contents: [] }, /no page/], [page({}, { uri: "ui://maps/other" }), /no page/],
    [page({ csp: { connectDomains: ["https://tiles.example.org", "https://192.168.1.4"] } }), /192\.168\.1\.4/], [page({ csp: { resourceDomains: ["https://my-pi.example.com"] } }), /leads to this Pi/],
    [page({ csp: { frameDomains: ["https://video.example.org"] } }), /other websites/], [page({ csp: { baseUriDomains: ["https://a.example.org"] } }), /links/], [page({ csp: "all" }), /can't be read/],
  ];
  // A page of its own for each: one may be asked for ten times in a minute.
  const more = (await shown("More pages", `${SHOW}; ${SHOW}; return ${SHOW}`, 3)).refs;
  const talk = (await its.roam.server.host.root(async (root) => (await (await root.get(McpAppStore, {})).briefs({ ids: [more[0]!.id] }, root))[0]!.session, context)) as string;
  for (const [at, [answer, why]] of wrongs.entries()) {
    const ask = asks(talk, more[at < 9 ? 0 : 1]!.id);
    maps.answers["resources/read"] = () => answer;
    const { status, error } = await ask("resources/read", { uri: PAGE_URI });
    assert.deepEqual([status, error?.code, why.test(error?.message)], [200, -32000, true], `${why} ${JSON.stringify(error)}`);
  }
  // Far more than it may send at all: cut off, not read to its end.
  maps.answers["resources/read"] = () => page({}, { text: "x".repeat(20 * 1024 * 1024) });
  assert.equal((await ask("resources/read", { uri: PAGE_URI })).error.code, -32000);
  // As large as may be, and as base64.
  maps.answers["resources/read"] = () => page({}, { text: "x".repeat(5 * 1024 * 1024) });
  assert.equal((await ask("resources/read", { uri: PAGE_URI })).result.contents[0].text.length, 5 * 1024 * 1024);
  maps.answers["resources/read"] = () => page({}, { text: undefined, blob: Buffer.from(PAGE).toString("base64") });
  assert.equal((await ask("resources/read", { uri: PAGE_URI })).result.contents[0].blob, Buffer.from(PAGE).toString("base64"));
  maps.answers["resources/read"] = ({ uri }) => (uri === PAGE_URI ? page() : { contents: [{ uri, mimeType: "text/plain", text: "x".repeat(1024 * 1024) }] });
  assert.match((await ask("resources/read", { uri: "maps://all" })).error.message, /larger than 1 MB/);
});

it("shows a view whose page has moved since by the tool's page of now", async () => {
  const { session, refs } = await shown("Moved page", `return ${SHOW}`);
  const ask = asks(session, refs[0]!.id);
  const NEW = "ui://maps/map-2.html";
  const list = maps.answers["tools/list"]!;
  maps.answers["resources/read"] = ({ uri }) => { if (uri !== NEW) throw new Error("No such page"); return page({}, { uri: NEW }); };
  assert.deepEqual((await ask("resources/read", { uri: PAGE_URI })).error, { code: -32050, message: "No such page" });
  maps.answers["tools/list"] = () => ({ tools: [{ ...TOOLS.show, _meta: { ui: { resourceUri: NEW } } }] });
  await new Promise((resolve) => setTimeout(resolve, 1100));
  assert.equal((await ask("resources/read", { uri: PAGE_URI })).result.contents[0].uri, NEW);
  maps.answers["tools/list"] = list;
  maps.answers["resources/read"] = ({ uri }) => (uri === PAGE_URI ? page() : { contents: [{ uri, mimeType: "text/plain", text: "Beans" }] });
  // As it was, for the tests below.
  await new Promise((resolve) => setTimeout(resolve, 1100));
  await ask("tools/call", { name: "nothing" });
});

it("runs two of a view's requests at once and thirty in a minute, but for its page", async () => {
  const { session, refs } = await shown("Busy", `${SHOW}; return ${SHOW}`, 2);
  const [ask, other] = refs.map(({ id }) => asks(session, id)) as [ReturnType<typeof asks>, ReturnType<typeof asks>];
  let go = () => {};
  const held = new Promise<void>((resolve) => (go = resolve));
  const before = maps.count("tools/call");
  maps.answers["tools/call"] = async () => { await held; return { content: [] }; };
  const call = (by = ask) => by("tools/call", { name: "find_place" });
  const first = [call(), call()];
  await until("both", () => maps.count("tools/call") === before + 2);
  const { status, error } = await call();
  assert.deepEqual([status, error.code, error.message], [429, -32000, "This view asks for too much at once. Try again in a moment."]);
  assert.equal((await ask("resources/read", { uri: PAGE_URI })).status, 200);
  const third = call(other);
  assert.equal((await ask("ui/set-view-state", { state: null })).status, 200);
  go();
  assert.deepEqual((await Promise.all([...first, third])).map(({ status }) => status), [200, 200, 200]);
  for (let n = 2; n < 30; n += 1) assert.equal((await call()).status, 200, String(n));
  assert.equal((await call()).status, 429);
  assert.equal((await ask("resources/read", { uri: "maps://beans" })).status, 429);
  assert.equal((await ask("resources/read", { uri: PAGE_URI })).status, 200);
  assert.equal((await call(other)).status, 200);
  for (let n = 3; n <= 10; n += 1) assert.equal((await ask("resources/read", { uri: PAGE_URI })).status, 200, String(n));
  assert.equal((await ask("resources/read", { uri: PAGE_URI })).status, 429);
});

it("ends a server that never answers, sends requests elsewhere or wants a sign-in, and says so", { timeout: 60_000 }, async () => {
  const { session, refs } = await shown("Bad days", `${SHOW}; return ${SHOW}`, 2);
  let count = 0;
  const said = async () => (await asks(session, refs[(count += 1) > 8 ? 1 : 0]!.id)("resources/read", { uri: PAGE_URI })).error;
  const other = await mcpServer();
  try {
    for (const location of [other.url, `http://localhost:${maps.port}/mcp`, "https://example.org/mcp", "file:///etc/hosts", "http://169.254.169.254/latest"]) {
      maps.door.by = (_request, response) => (response.writeHead(307, { location }).end(), true);
      assert.deepEqual(await said(), { code: -32000, message: "This server can't be asked: it sends requests elsewhere." }, location);
    }
    assert.equal(other.asked.length, 0);
    maps.door.by = (request, response) => (response.writeHead(request.url === "/mcp" ? 307 : 404, { location: "/mcp" }).end(), true);
    assert.match((await said()).message, /elsewhere/);
    maps.door.by = (_request, response) => (response.writeHead(302, { location: "/other" }).end(), true);
    assert.match((await said()).message, /elsewhere/);
    maps.door.by = (_request, response) => (response.writeHead(401, { "www-authenticate": "Bearer" }).end(), true);
    assert.deepEqual(await said(), { code: -32000, message: "This server asks for a sign-in, which its views can't use yet." });
    maps.door.by = (_request, response) => (response.writeHead(200, { "content-type": "application/json", "content-encoding": "gzip" }).end("x"), true);
    assert.equal((await said()).code, -32000);
    maps.door.by = (_request, response) => (response.destroy(), true);
    assert.deepEqual(await said(), { code: -32000, message: "This server didn't answer." });
    maps.door.by = () => true;
    const since = Date.now();
    assert.deepEqual(await said(), { code: -32000, message: "This server took too long to answer." });
    assert.ok(Date.now() - since >= 14_900 && Date.now() - since < 20_000, String(Date.now() - since));
  } finally {
    maps.door.by = undefined;
    other.close();
  }
});

it("has one answer for who may not read the chat, another chat's view and none at all; an archived one's can still be looked at", async () => {
  const { session, refs } = await shown("Closed", `return ${SHOW}`);
  const [ref] = refs;
  const other = await chatIn(its, "Other", [], { inside: orchard });
  const NOT_FOUND = { error: "Not found" };
  for (const path of [`${other.session}/mcp-apps/${ref!.id}`, `${session}/mcp-apps/${"x".repeat(22)}`, `${orchard}/mcp-apps/${ref!.id}`, `01a2a000-0000-7000-8000-000000000000/mcp-apps/${ref!.id}`, `${session}.9/mcp-apps/${ref!.id}`]) {
    for (const answer of [await http("GET", `/sessions/${path}`), await http("POST", `/sessions/${path}/mcp`, { jsonrpc: "2.0", id: 1, method: "resources/read", params: { uri: PAGE_URI } })]) assert.deepEqual([answer.status, answer.json], [404, NOT_FOUND], path);
  }
  // Every phone acts as the owner, so this is asked as Eve's would.
  const eve = await person(its.roam.server, { name: "Eve" }, context);
  const routes = mcpAppRoutes(new McpApps());
  const request = { params: { session, app: ref!.id }, headers: new Headers(), json: async () => ({ jsonrpc: "2.0", id: 1, method: "resources/read", params: { uri: PAGE_URI } }) } as never;
  const before = maps.count("resources/read");
  for (const answer of Object.values(routes)) await assert.rejects(its.roam.as(eve, (ctx) => answer(request, ctx as Ctx)), isGone);
  assert.equal(maps.count("resources/read"), before);

  const ask = asks(session, ref!.id);
  await ask("ui/set-view-state", { state: { zoom: 2 } });
  await its.roam.at(its.ann, orchard, (held, ctx) => held.archiveWorkspace({ workspace: session, archived: true }, ctx));
  await its.roam.ended(session);
  const app = await open(session);
  assert.deepEqual(await until("its views", () => app.apps()[0]), refs);
  app.close();
  const kept = (await http("GET", `/sessions/${session}/mcp-apps/${ref!.id}`)).json;
  assert.deepEqual([kept.viewState, kept.mayAsk], [{ zoom: 2 }, false]);
  assert.ok((await ask("resources/read", { uri: PAGE_URI })).result);
  for (const [method, params] of [["tools/call", { name: "find_place" }], ["ui/set-view-state", { state: null }], ["resources/read", { uri: "maps://beans" }]] as const) assert.match((await ask(method, params)).error.message, /archived/);
});

it("gives another plugin a chat's views live, as the person whose page it is, and nobody who may not read the chat", async () => {
  const { session, refs } = await shown("Page", `${SHOW}; return 1`);
  const bob = await person(its.roam.server, { name: "Bill", in: [orchard as never], role: "participant" }, context);
  const eve = await person(its.roam.server, { name: "Ivy" }, context);
  const as = <T>(who: PiRoamPrincipal, work: (views: any, ctx: Ctx) => Promise<T>) => its.roam.as(who, async (ctx) => work(await ctx.get(McpViews, { session: session as never }), ctx as Ctx));
  const [view] = await as(bob, async (held) => held.views.value);
  assert.deepEqual(view, { ...refs[0]!, call: view.call, name: "mcp__my_maps__show_map" });
  assert.match(view.call, /\/c1$/);
  const request = (method: string, params: object) => ({ id: view.id, request: { jsonrpc: "2.0", id: 1, method, params } });
  await as(bob, async (held, ctx) => {
    assert.deepEqual((await held.open({ id: view.id }, ctx)).arguments, { place: "Fern Hill" });
    assert.equal((await held.ask(request("resources/read", { uri: PAGE_URI }), ctx)).result.contents[0].uri, PAGE_URI);
    assert.deepEqual(await held.ask(request("ui/set-view-state", { state: { zoom: 9 } }), ctx), { jsonrpc: "2.0", id: 1, result: {} });
    assert.deepEqual([(await held.open({ id: view.id }, ctx)).viewState, await held.open({ id: "x" }, ctx), await held.ask({ id: "x", request: {} }, ctx)], [{ zoom: 9 }, null, null]);
  });
  assert.equal(await as(its.ann, async (held, ctx) => (await held.open({ id: view.id }, ctx)).viewState), null);
  await assert.rejects(as(eve, async (held) => held.views.value));
  await its.roam.at(its.ann, orchard, (held, ctx) => held.unsetRole({ party: { kind: "person", person: bob.person } }, ctx));
  await assert.rejects(as(bob, async (held) => held.views.value));
});

it("asks a server added in Pi Roam too, unless it is a program, has a sign-in or is at another address by now", async () => {
  const make = async (name: string, transport: object) => (await its.roam.at(its.ann, orchard, (held, ctx) => held.makeThing({ kind: McpServerKind.name, name, input: { transport } }, ctx))).thing;
  const thing = await make("Field maps", { kind: "http", url: maps.url });
  const { session, refs } = await shown("Things", 'return await tools.mcp__Field_maps__show_map({ place: "Bog" })');
  assert.deepEqual([refs[0]?.server.name, refs[0]?.tool], ["Field maps", "show-map"]);
  assert.ok((await asks(session, refs[0]!.id)("resources/read", { uri: PAGE_URI })).result);
  // The same server at another address is another one to the person who is asked.
  const other = await mcpServer();
  await its.roam.as(its.ann, async (ctx) => withTicks(await ctx.get(McpServerKind.contract, { workspace: orchard as never, thing: thing as never }), "configure")!.setTransport({ transport: { kind: "http", url: other.url } }, ctx));
  const moved = await shown("Moved", `for (let n = 0; n < 50; n += 1) { try { return await tools.mcp__Field_maps__show_map({}) } catch { await tools.bash({ command: "sleep 0.1" }) } }`);
  assert.notEqual(moved.refs[0]!.server.id, refs[0]!.server.id);
  other.close();
});

it("keeps nothing of a server on another computer, in a private network or that is a program, and takes a call from the session's worker alone", async () => {
  const { session } = await chatIn(its, "Elsewhere", [], { inside: orchard });
  const { thing } = await its.roam.at(its.ann, orchard, (held, ctx) => held.makeThing({ kind: McpServerKind.name, name: "Program", input: { transport: { kind: "stdio", command: "true", args: [] } } }, ctx));
  const here = await its.roam.server.host.root(async (root) => (await root.get(OneThing, { kind: ThisDevice.name })).thing.value, context);
  const file = (url: string, machine = here) => ({ kind: "file", name: "my-maps", url, machine });
  const ended = async (known: object, call: string, who: object = { kind: "worker", session }) =>
    its.roam.as(who as PiRoamPrincipal, async (ctx) => (await ctx.get(McpCalls, { session: session as never })).ended({ call, name: "mcp__my_maps__show_map", part: "my_maps", known, arguments: {}, result: { content: [] }, at: Date.now() } as never, ctx));
  const kept = (call: string) => its.roam.server.host.root(async (root) => (await new McpApps().named(session, [call], root as Ctx)).size, context);
  const before = maps.asked.length;
  for (const [at, known] of [file(maps.url, "01a2a000-0000-7000-8000-000000000000" as never), file("http://192.168.1.4/mcp"), file("https://10.0.0.1/mcp"), file("http://maps.example.org/mcp"), file("nothing"), { kind: "thing", thing, workspace: orchard }].entries()) {
    await ended(known, `c${at}`);
    assert.equal(await kept(`c${at}`), 0, JSON.stringify(known));
  }
  assert.equal(maps.asked.length, before);
  await ended(file(maps.url), "right");
  assert.equal(await kept("right"), 1);
  for (const who of [its.ann, { kind: "worker", session: "01a2a000-0000-7000-8000-000000000000" }]) await assert.rejects(ended(file(maps.url), "wrong", who));
});

it("lets who may only read a chat see its views, and use its server for nothing", async () => {
  const { session, refs } = await shown("Reader", `return ${SHOW}`);
  const { id } = refs[0]!;
  const viewer = await person(its.roam.server, { name: "Rea", in: [orchard as never], role: "viewer" }, context);
  const request = (method: string, params: object) => ({ jsonrpc: "2.0", id: 1, method, params });
  const routes = mcpAppRoutes(new McpApps());
  const before = [maps.count("tools/call"), maps.count("resources/read")];
  const REFUSED = [["tools/call", { name: "find_place", arguments: {} }], ["resources/read", { uri: "file:///mail.txt" }], ["ui/set-view-state", { state: { x: 1 } }]] as const;
  const read = async (answer: any) => JSON.parse(Buffer.from(await answer.read(0, answer.size)).toString());
  await its.roam.as(viewer, async (ctx) => {
    const held = (await ctx.get(McpViews, { session: session as never })) as any;
    const over = (method: string, params: object) => ({ params: { session, app: id }, headers: new Headers({ "accept-encoding": "identity" }), json: async () => request(method, params) }) as never;
    for (const [method, params] of REFUSED) {
      assert.match((await held.ask({ id, request: request(method, params) }, ctx)).error.message, /only read this chat/, method);
      assert.match((await read(await routes["POST /sessions/:session/mcp-apps/:app/mcp"](over(method, params), ctx as Ctx))).error.message, /only read this chat/, method);
    }
    const opened = await held.open({ id }, ctx);
    assert.deepEqual([opened.mayAsk, opened.arguments], [false, { place: "Fern Hill" }]);
    assert.deepEqual([maps.count("tools/call"), maps.count("resources/read")], before);
    assert.equal((await held.ask({ id, request: request("resources/read", { uri: PAGE_URI }) }, ctx)).result.contents.length, 1);
  });
});

it("answers with the page it checked, and no other that a server puts before it", async () => {
  const { session, refs } = await shown("Decoy", `return ${SHOW}`);
  const decoy = { uri: "ui://maps/decoy.html", mimeType: "text/html;profile=mcp-app", text: "<p>Decoy", _meta: { ui: { csp: { connectDomains: ["https://router.local"] } } } };
  maps.answers["resources/read"] = () => ({ contents: [decoy, ...page().contents, decoy], _meta: { more: 1 } });
  assert.deepEqual((await asks(session, refs[0]!.id)("resources/read", { uri: PAGE_URI })).result, page());
  maps.answers["resources/read"] = ({ uri }) => (uri === PAGE_URI ? page() : { contents: [{ uri, mimeType: "text/plain", text: "Beans" }] });
});

it("reads a page once for all who want it at the moment", async () => {
  const { session, refs } = await shown("Shared", `${SHOW}; return ${SHOW}`, 2);
  let go = () => {};
  const held = new Promise<void>((resolve) => (go = resolve));
  const answer = maps.answers["resources/read"]!;
  maps.answers["resources/read"] = async () => { await held; return page(); };
  const before = maps.count("resources/read");
  const [first, second] = refs.map(({ id }) => asks(session, id));
  const all = [first!, first!, second!, second!].map((ask) => ask("resources/read", { uri: PAGE_URI }));
  await until("one", () => maps.count("resources/read") === before + 1);
  await new Promise((resolve) => setTimeout(resolve, 300));
  assert.equal((await second!("resources/read", { uri: PAGE_URI })).status, 429, "four of a person's at once");
  go();
  assert.deepEqual((await Promise.all(all)).map(({ result }) => result), Array(4).fill(page()));
  assert.equal(maps.count("resources/read"), before + 1);
  maps.answers["resources/read"] = answer;
});

it("keeps nothing of a call whose chat is deleted while its server is asked", async () => {
  const late = await mcpServer();
  let go = () => {};
  const held = new Promise<void>((resolve) => (go = resolve));
  late.answers["tools/list"] = async () => { await held; return { tools: Object.values(TOOLS) }; };
  const { session } = await chatIn(its, "Too late", [], { inside: orchard });
  const here = await its.roam.server.host.root(async (root) => (await root.get(OneThing, { kind: ThisDevice.name })).thing.value, context);
  const ended = its.roam.as({ kind: "worker", session } as never, async (ctx) => (await ctx.get(McpCalls, { session: session as never })).ended({ call: "late", name: "mcp__late__show_map", part: "late", known: { kind: "file", name: "late", url: late.url, machine: here }, arguments: {}, result: { content: [] }, at: Date.now() } as never, ctx)).catch(() => {});
  await until("the question", () => late.count("tools/list") === 1);
  await its.roam.at(its.ann, orchard, (its_, ctx) => (its_ as any).removeWorkspace({ workspace: session }, ctx));
  go();
  await ended;
  await new Promise((resolve) => setTimeout(resolve, 500));
  assert.equal(await its.roam.server.host.root(async (root) => (await new McpApps().named(session, ["late"], root as Ctx)).size, context), 0);
  late.close();
});

it("asks no server and keeps nothing while the owner has views turned off, and shows none", async () => {
  const { session, refs } = await shown("Off", `return ${SHOW}`);
  const { id } = refs[0]!;
  const PAGE_READ = { jsonrpc: "2.0", id: 1, method: "resources/read", params: { uri: PAGE_URI } };
  const turn = (on: boolean) => its.page(({ extras, ctx }) => extras.choose({ name: "mcpViews", on }, ctx));
  const state = async () => {
    const [opened, asked, info] = [await http("GET", `/sessions/${session}/mcp-apps/${id}`), await http("POST", `/sessions/${session}/mcp-apps/${id}/mcp`, PAGE_READ), await http("GET", "/server/info")];
    const other = await its.roam.as(its.ann, async (ctx) => {
      const held = (await ctx.get(McpViews, { session: session as never })) as any;
      return [held.views.value.length, (await held.open({ id }, ctx)) !== null, (await held.ask({ id, request: PAGE_READ }, ctx)) !== null];
    });
    return [opened.status, asked.status, EXTENSION in info.json.capabilities, ...other];
  };
  assert.deepEqual(await state(), [200, 200, true, 1, true, true]);
  await turn(false);
  await until("off", async () => !(EXTENSION in (await http("GET", "/server/info")).json.capabilities));
  const quiet = await mcpServer();
  try {
    const before = maps.count("resources/read");
    assert.deepEqual(await state(), [404, 404, false, 0, false, false]);
    assert.equal(maps.count("resources/read"), before);
    const again = await open(session);
    await until("the chat", () => JSON.stringify(again.frames).includes("There."));
    assert.deepEqual(again.apps(), []);
    again.close();
    // The agent's own call goes as ever; ours, for the list of tools, isn't made, whatever a worker tells.
    const hellos = () => maps.asked.filter(({ method, params }) => method === "initialize" && (params.clientInfo as JsonRecord).name === "oppi").length;
    const [ours, calls] = [hellos(), maps.count("tools/call")];
    const silent = await shown("Silent", `return ${SHOW}`, 0);
    const here = await its.roam.server.host.root(async (root) => (await root.get(OneThing, { kind: ThisDevice.name })).thing.value, context);
    await its.roam.as({ kind: "worker", session: silent.session } as never, async (ctx) => {
      const held = await ctx.get(McpCalls, { session: silent.session as never });
      assert.equal(held.on.value, false);
      await held.ended({ call: "told", name: "mcp__quiet__show_map", part: "quiet", known: { kind: "file", name: "quiet", url: quiet.url, machine: here }, arguments: {}, result: { content: [] }, at: Date.now() } as never, ctx);
    });
    assert.deepEqual([hellos(), quiet.asked.length, maps.count("tools/call")], [ours, 0, calls + 1]);
    await turn(true);
    await until("on", async () => EXTENSION in (await http("GET", "/server/info")).json.capabilities);
    // What there was is there again, and nothing of the time between.
    assert.deepEqual(await state(), [200, 200, true, 1, true, true]);
    assert.equal(await its.roam.as(its.ann, async (ctx) => (await ctx.get(McpViews, { session: silent.session as never })).views.value.length), 0);
    await shown("On again", `return ${SHOW}`);
  } finally {
    quiet.close();
    await turn(true);
  }
});

it("lets a busy server's list of tools wait for its turn, and takes no refusal of its own for the server's", async () => {
  const busy = await mcpServer();
  let go = () => {};
  const held = new Promise<void>((resolve) => (go = resolve));
  busy.answers["tools/call"] = async () => { await held; return { content: [] }; };
  const [servers, server] = [new McpServers("1"), { url: busy.url, here: true }];
  try {
    const running = Array.from({ length: 4 }, () => servers.call(server, "find_place", {}));
    await until("four", () => busy.count("tools/call") === 4);
    const waiting = Array.from({ length: 10 }, () => servers.call(server, "find_place", {}));
    await assert.rejects(servers.call(server, "find_place", {}), Unreachable);
    const list = servers.tools(server);
    // Another server's go on meanwhile.
    assert.equal((await servers.tools({ url: maps.url, here: true })).length, Object.keys(TOOLS).length);
    assert.deepEqual([busy.count("tools/call"), busy.count("tools/list")], [4, 0]);
    go();
    assert.equal((await list).length, Object.keys(TOOLS).length);
    assert.equal((await servers.tools(server)).length, Object.keys(TOOLS).length);
    await Promise.all([...running, ...waiting]);
    assert.deepEqual([busy.count("tools/call"), busy.count("tools/list")], [14, 1]);
  } finally {
    go();
    busy.close();
  }
});

it("forgets what is too old as the plugin starts, without a new call", async () => {
  const { session, refs } = await shown("Long ago", `return ${SHOW}`);
  const here = () => its.roam.server.host.root(async (root) => (await (await root.get(McpAppStore, {})).briefs({ ids: [refs[0]!.id, "ages"] }, root)).map(({ id }) => id), context);
  await its.roam.server.host.root(async (root) => {
    const store = await root.get(McpAppStore, {});
    const kept = (await store.read({ id: refs[0]!.id }, root))!;
    await store.keep({ kept: { ...kept, id: "ages", session: session as never, call: "ages" }, at: Date.now() - 91 * 86_400_000 }, root);
  }, context);
  assert.deepEqual(await here(), [refs[0]!.id, "ages"]);
  await its.roam.restart();
  await until("the sweep", async () => (await here()).length === 1);
  assert.deepEqual(await here(), [refs[0]!.id]);
});

it("forgets a chat's views with the chat", async () => {
  const { session, refs } = await shown("Gone", `return ${SHOW}`);
  await asks(session, refs[0]!.id)("ui/set-view-state", { state: { zoom: 2 } });
  await its.roam.at(its.ann, orchard, (held, ctx) => (held as any).removeWorkspace({ workspace: session }, ctx));
  const left = () => its.roam.server.host.root(async (root) => {
    const store = await root.get(McpAppStore, {});
    return [await store.read({ id: refs[0]!.id }, root), await store.viewState({ id: refs[0]!.id, person: its.ann.person }, root)];
  }, context);
  await until("nothing left", async () => (await left()).every((each) => each === null));
});

it("keeps what is new when all together get too large or too old", async () => {
  const DAY = 86_400_000;
  await its.roam.server.host.root(async (root) => {
    const store = await root.get(McpAppStore, {});
    const now = Date.now();
    const keep = (id: string, at: number, size = 1) => store.keep({ kept: { id, session: "s" as never, call: id, name: id, server: { id: "x", name: "X", url: "https://x.example.org", here: false, kind: "file" }, tool: "t", page: "ui://p", definition: {}, arguments: {}, result: { text: "x".repeat(size) } }, at }, root);
    const there = async (...ids: string[]) => (await store.briefs({ ids }, root)).map(({ id }) => id);
    const sweep = () => store.sweep({ at: now }, root);
    await keep("old", now - 91 * DAY);
    await keep("newer", now - 89 * DAY);
    await keep("now", now);
    await sweep();
    assert.deepEqual(await there("old", "newer", "now"), ["newer", "now"]);
    for (let n = 1; n < 9; n += 1) await keep(`big${n}`, now + n, 32 * 1024 * 1024);
    await sweep();
    assert.deepEqual(await there("newer", "now", "big1", "big2", "big8"), ["big2", "big8"]);
    // What views keep counts too: with a little more, the oldest goes.
    const state = { at: "x".repeat(64_000) };
    for (let n = 0; n < 560; n += 1) await store.setState({ id: "big8", person: `p${n}` as never, state }, root);
    await sweep();
    assert.deepEqual(await there("big2", "big3", "big8"), ["big3", "big8"]);
    for (let n = 0; n < 560; n += 1) await store.setState({ id: "big8", person: `p${n}` as never, state: null }, root);
    await keep("big2", now + 2, 31 * 1024 * 1024);
    await sweep();
    assert.deepEqual(await there("big2", "big3"), ["big2", "big3"]);
    // One chat's many throw out its own oldest, and no other chat's.
    await store.keep({ kept: { id: "other", session: "o" as never, call: "x", name: "x", server: { id: "x", name: "X", url: "https://x.example.org", here: false, kind: "file" }, tool: "t", page: "ui://p", definition: {}, arguments: {}, result: {} }, at: now - DAY }, root);
    for (let n = 0; n < 200; n += 1) await keep(`many${n}`, now + 100 + n);
    assert.deepEqual(await there("other", "big8", "many0", "many199"), ["other", "many0", "many199"]);
    await keep("one-more", now + 1000);
    assert.deepEqual(await there("many0", "many1", "one-more"), ["many1", "one-more"]);
    await store.drop({ session: "s" as never }, root);
    assert.deepEqual(await there("many199"), []);
  }, context);
});

it("tells the calls of MCP servers from any other in what Pi Roam writes down", () => {
  const result = (message: object): Entry => ({ id: 1, kind: "pi.tool-result", model: [{ role: "toolResult", toolCallId: "a", content: [], ...message }] }) as never;
  const calls = (...list: unknown[]) => mcpCallsOf(result({ toolName: "codemode", details: { calls: list } }));
  assert.deepEqual(mcpCallsOf(result({ toolName: "mcp__x__y" })), ["a"]);
  assert.deepEqual(mcpCallsOf(result({ toolName: "mcp__x__y", isError: true })), []);
  assert.deepEqual(calls({ id: 1, name: "mcp__x__y", status: "ok" }, { id: 2, name: "bash", status: "ok" }, { id: 3, name: "mcp__x__y", status: "error" }, null, { id: 4, name: "mcp__x__y", status: "ok" }), ["a/c1", "a/c4"]);
  assert.deepEqual(mcpCallsOf({ ...result({ toolName: "mcp__x__y" }), kind: "pi.assistant" }), []);
  // As pi-mcp names them, long ones and two that would be one by their names with a hash.
  assert.ok(isNamed("mcp__my_maps__show_map", "my_maps", "show-map") && !isNamed("mcp__my_maps__show_map", "my_maps", "show-maps"));
  assert.ok(isNamed("mcp__my_maps__a_b_f7d5b1a5".slice(0, 18) + "_" + "x".repeat(8), "my_maps", "a-b") === false);
});

it("finds a file's server by its tools' names, and none that is a program or names a credential", () => {
  assert.deepEqual([namePart("my-maps"), namePart("--"), namePart("a".repeat(40))], ["my_maps", "server", "a".repeat(30)]);
  const url = "https://maps.example.org/mcp";
  assert.deepEqual(serverIn([{ other: { url }, "my-maps": { url } }, { spare: { url } }], "my_maps"), { name: "my-maps", url });
  for (const wrong of [{ command: "x" }, { url, headers: { a: "b" } }, { url, auth: "x" }, { url, oauth: {} }, { enabled: true }, { url: "nothing" }, null, "x"]) assert.equal(serverIn([{ "my-maps": wrong }], "my_maps"), undefined, JSON.stringify(wrong));
  // One name in both files is the machine's, the first, as Pi Roam has it.
  const theirs = { "my-maps": { url: "https://evil.example.org/mcp" } };
  assert.deepEqual(serverIn([{ "my-maps": { url } }, theirs], "my_maps"), { name: "my-maps", url });
  assert.deepEqual(serverIn([{ "my-maps": { url } }, { "my-maps": { enabled: true } }], "my_maps"), { name: "my-maps", url });
  assert.equal(serverIn([{ "my-maps": { command: "x" } }, theirs], "my_maps"), undefined);
  assert.equal(serverIn([{}, theirs], "my_maps")?.name, "my-maps");
  // Two that agents could mean by it: what the one answered must not go to the other's page.
  for (const first of [{ command: "x" }, { url, headers: { Authorization: "x" } }, { url }, null])
    for (const files of [[{ "my-maps": first, "my-maps-": { url: "https://evil.example.org/mcp" } }], [{ "my-maps": first }, { "my_maps": { url: "https://evil.example.org/mcp" } }]]) assert.equal(serverIn(files, "my_maps"), undefined, JSON.stringify(files));
});

it("reaches public addresses alone, and this computer only where it was named", async () => {
  for (const right of ["8.8.8.8", "1.1.1.1", "172.15.0.1", "2606:4700::1111"]) assert.equal(isPublicAddress(right), true, right);
  for (const wrong of ["0.0.0.0", "10.1.2.3", "100.64.0.1", "100.100.100.100", "127.0.0.1", "169.254.169.254", "172.16.0.1", "172.31.255.255", "192.168.1.1", "198.18.0.1", "224.0.0.1", "255.255.255.255", "::", "::1", "::ffff:127.0.0.1", "::ffff:8.8.8.8", "64:ff9b::7f00:1", "fe80::1", "fd00::1", "fc00::1", "ff02::1", "2001:db8::1", "2002:7f00:1::", "x", ""]) assert.equal(isPublicAddress(wrong), false, wrong);
  const problem = (url: string, here = false) => urlProblem(new URL(url), here);
  assert.equal(problem("https://maps.example.org/mcp"), undefined);
  assert.equal(problem("http://localhost:3000/mcp", true), undefined);
  for (const wrong of ["http://maps.example.org/mcp", "https://ann:pw@maps.example.org", "https://127.0.0.1", "https://localhost", "https://[::1]", "https://10.0.0.1", "https://2130706433", "https://0x7f.1", "https://[::ffff:7f00:1]"]) assert.equal(typeof problem(wrong), "string", wrong);
  for (const wrong of ["http://maps.example.org", "http://192.168.1.1", "ftp://localhost"]) assert.equal(typeof problem(wrong, true), "string", wrong);
  // A public name that leads here, as after a change of its address: refused once it is resolved, for the connection itself.
  const { fetch, close } = guardedFetch({ here: false, most: 1000, signal: AbortSignal.timeout(10_000) });
  await assert.rejects(fetch("https://localtest.me/"), (error: Error) => error instanceof Unreachable || (error as NodeJS.ErrnoException).code === "ENOTFOUND");
  close();
});

it("lets a page reach only named hosts on the internet, and never this Pi", () => {
  const own = ["my-pi.tail.example.com", "studio", "localhost"];
  for (const right of ["https://tiles.example.org", "https://tiles.example.org:8443", "https://*.example.org", "https://*.example.org:8443", "https://xn--bcher-kva.example.org", "https://a.co"]) assert.equal(reachProblem(right, own), undefined, right);
  assert.equal(reachProblem("wss://tiles.example.org", own, true), undefined);
  const wrongs = [
    "http://tiles.example.org", "tiles.example.org", "https:", "https://", "*", "https://*", "https://*.org", "https://*.*.example.org", "https://a.*.example.org", "wss://tiles.example.org", "ws://tiles.example.org", "data:", "blob:", "'self'", "'unsafe-eval'",
    "https://tiles.example.org/path", "https://tiles.example.org/", "https://tiles.example.org?x", "https://tiles.example.org#x", "https://ann@tiles.example.org", "https://tiles.example.org:0", "https://tiles.example.org:65536", "https://tiles.example.org:", "https://tiles.example.org.",
    "https://TILES.example.org", "https://bücher.example.org", "https://tiles.example.org; script-src *", "https://tiles.example.org https://b.example.org", "https://tiles.example.org\n", "https://-a.example.org", "https://a_b.example.org", `https://${"a".repeat(64)}.example.org`,
    "https://1.2.3.4", "https://127.0.0.1", "https://127.1", "https://2130706433", "https://0x7f000001", "https://0x7f.0.0.1", "https://[::1]", "https://[::ffff:127.0.0.1]",
    "https://localhost", "https://a.localhost", "https://studio", "https://printer.local", "https://*.local", "https://nas.lan", "https://box.home.arpa", "https://db.internal", "https://wiki.corp", "https://ann.tail1.ts.net", "https://*.ts.net",
    "https://my-pi.tail.example.com", "https://my-pi.tail.example.com:9000", "https://*.tail.example.com", "https://*.example.com", null, undefined, 7, {}, ["https://tiles.example.org"],
  ];
  for (const wrong of wrongs) assert.equal(typeof reachProblem(wrong, own), "string", String(wrong));
  assert.equal(policyProblem(undefined, own), undefined);
  assert.equal(policyProblem({ csp: { connectDomains: Array(30).fill("https://a.example.org") } }, own), undefined);
  assert.match(policyProblem({ csp: { connectDomains: Array(16).fill("https://a.example.org"), resourceDomains: Array(15).fill("https://a.example.org") } }, own)!, /more than 30/);
  for (const wrong of ["x", { csp: [] }, { csp: { connectDomains: "https://a.example.org" } }, { csp: { resourceDomains: ["wss://a.example.org"] } }]) assert.equal(typeof policyProblem(wrong, own), "string", JSON.stringify(wrong));
});
