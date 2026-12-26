import assert from "node:assert/strict";
import { createHash, generateKeyPairSync } from "node:crypto";
import { cpSync, readFileSync, writeFileSync } from "node:fs";
import { type IncomingHttpHeaders, request } from "node:http";
import { join } from "node:path";
import { after, before, it, mock } from "node:test";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/pi-roam/v1";
import { ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { owner, person, type PagePerson } from "@earendil-works/pi-roam/v1/testing";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { ARCHIVED } from "../archived/chat.ts";
import { placesNow } from "../phone/places.ts";
import { composeRoutes } from "../phone/routes.ts";
import { BASE } from "../plugin.ts";
import { GLOBAL, phonePort, type Roam, roam } from "./roam.ts";

// A paired phone at the gate of a real Pi Roam, with two made-up plugins that give it routes: `shelf` and `wall`.

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
let gate = 0;
let token = "";
let device = "";
const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const until = async <T>(what: string, is: () => T | Promise<T>): Promise<NonNullable<T>> => {
  for (const end = Date.now() + 10_000; ; await wait(20)) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};

type Answer = { status: number | undefined; headers: IncomingHttpHeaders; text: string; json: any };
/** Asks with `path` as it is: `fetch` would clean it first. `at`: the gate's port, or Pi Roam's own. */
const ask = (method: string, path: string, { body, type = "application/json", bearer = token, at = gate, signal }: { body?: string | Buffer; type?: string; bearer?: string; at?: number; signal?: AbortSignal } = {}) =>
  new Promise<Answer>((resolve, reject) => {
    const headers = { "content-type": type, ...(bearer ? { authorization: `Bearer ${bearer}` } : {}), ...(body === undefined ? {} : { "content-length": Buffer.byteLength(body) }) };
    request({ host: "127.0.0.1", port: at, method, path, headers, agent: false, ...(signal ? { signal } : {}) }, (answer) => {
      let text = "";
      answer.setEncoding("utf8").on("data", (part) => (text += part));
      answer.on("error", reject).on("end", () => {
        let json: unknown;
        try {
          json = JSON.parse(text);
        } catch {}
        resolve({ status: answer.statusCode, headers: answer.headers, text, json });
      });
    })
      .on("error", reject)
      .end(body);
  });
const get = (path: string) => ask("GET", path);
const schedules = async () => (await get("/server/info")).json.features.schedules;
/** What Pi Roam reported of the routes, by plugin (its folder). */
const reports = () =>
  pi.errors().flatMap((each) => {
    const { error } = each as unknown as { error?: { kind: string; message: string; plugins: string[] } };
    return error?.kind === "registry_conflict" ? [`${error.plugins.join(", ")}: ${error.message}`] : [];
  });

before(async () => {
  pi = await roam("wall", "almanac");
  await pi.ranBefore();
  // Installed as a person does it: one that a test server starts with has no switch.
  cpSync(join(import.meta.dirname, "plugins/shelf"), join(pi.server.userRoot, "shelf"), { recursive: true });
  await pi.server.apply(context);
  ann = await owner(pi.server, context);
  eve = await person(pi.server, { name: "Eve", in: [], role: "viewer" }, context);
  gate = await phonePort(pi.server);
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await until("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
  const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  const paired = await until("the gate", () => ask("POST", "/pair", { body: JSON.stringify({ pairingToken, deviceName: "Ann's iPhone", devicePublicKey: { kty, crv, x, y } }) }).catch(() => undefined));
  assert.equal(paired.status, 200);
  ({ accessToken: token, deviceId: device } = paired.json);
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors().filter((each) => (each as { error?: { kind?: string } }).error?.kind !== "registry_conflict"), []);
});

it("hands a handler the request's own words and the person, for each method", async () => {
  for (const method of ["GET", "POST", "PUT", "PATCH", "DELETE"]) {
    const body = method === "GET" ? undefined : '{"name":"Roses"}';
    const { status, json } = await ask(method, "/shelf/books/a%20b?x=1&x=2", body ? { body } : {});
    assert.deepEqual([status, json], [200, { method, path: "/shelf/books/a%20b", params: { book: "a b" }, query: [["x", "1"], ["x", "2"]], body: body ? { name: "Roses" } : null, as: ann.name }]);
  }
  // Words win over a parameter, whichever comes first.
  assert.deepEqual((await get("/shelf/books/newest")).json, { newest: true });
});

it("finds and opens an archived chat for a paired phone, by the plugin as it runs", async () => {
  const { workspace } = await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Old ledger", input: {} }, ctx));
  await pi.at(ann, GLOBAL, (held, ctx) => held.archiveWorkspace({ workspace, archived: true }, ctx));
  const [found] = (await get("/sessions/search?q=old%20ledger")).json.results;
  // Without a word on what couldn't be searched: Pi Roam's index was read.
  assert.deepEqual([found.sessionId, found.title, found.snippet], [workspace, "Old ledger · Archived", undefined]);
  assert.equal((await get(`/sessions/${workspace}`)).json.session.name, "Old ledger · Archived");
  assert.deepEqual((await get(`/sessions/${workspace}/dialogs`)).json.dialogs, []);
  for (const [method, path] of [["POST", "stop"], ["POST", "attachments"], ["DELETE", ""]] as const) {
    const refused = await ask(method, `/workspaces/global/sessions/${workspace}${path && `/${path}`}`, { body: "{}" });
    assert.deepEqual([refused.status, refused.json.error], [400, ARCHIVED], path);
  }
  assert.equal((await get("/sessions/01a2a000-0000-7000-8000-000000000000")).status, 404);
});

it("answers without half a character, which the app can't read", async () => {
  const body = String.raw`{"old \udc00":["cut \ud83d","whole 😀","typed \\ud83d"]}`;
  const { status, text, json } = await ask("POST", "/shelf/books/a", { body });
  assert.equal(status, 200);
  assert.deepEqual(json.body, { "old \ufffd": ["cut \ufffd", "whole 😀", String.raw`typed \ud83d`] });
  assert.doesNotMatch(text.replaceAll("\\\\", ""), /\\ud/);
});

it("lets nobody in without a phone's token", async () => {
  assert.equal((await ask("PATCH", "/shelf/books/a", { bearer: "", body: "{}" })).status, 401);
  assert.equal((await ask("PATCH", "/shelf/books/a", { bearer: "at_wrong", body: "{}" })).status, 401);
  // Ann's own sign-in in a browser, at Pi Roam's port too.
  const browser = pi.server.token(ann);
  assert.equal((await ask("GET", "/shelf/books", { bearer: browser })).status, 401);
  assert.equal((await ask("GET", `${BASE}/shelf/books`, { bearer: browser, at: pi.server.port })).status, 401);
});

it("shows a handler nothing that leads to the phone's token", async () => {
  const { status, json, text } = await ask("POST", "/shelf/snoop", { body: "no JSON" });
  assert.equal(status, 200);
  assert.deepEqual(json.given, ["bytes", "json", "method", "params", "path", "query", "requireAllowed"]);
  assert.match(json.error, /no JSON/);
  // It did look: at the request, and at who asks.
  for (const seen of ["/shelf/snoop", ann.name]) assert.ok(json.texts.includes(seen), seen);
  assert.equal(text.includes(token), false);
  assert.doesNotMatch(text, /Bearer|at_\w/);
});

it("answers JSON whatever a handler returns, not found for nothing, and a refusal in its words", async () => {
  for (const [path, value] of [
    ["/shelf/html", { kind: "html", body: "<script>1</script>", headers: { "content-type": "text/html", "x-acme": "1" }, status: 201 }],
    ["/shelf/bytes", { kind: "bytes", mime: "text/html", size: 1, inline: true }],
  ] as const) {
    const { status, headers, json } = await get(path);
    assert.deepEqual([status, headers["content-type"], headers["x-acme"], json], [200, "application/json; charset=utf-8", undefined, value]);
  }
  for (const [path, status, error] of [
    ["/shelf/code", 400, "The plugin's answer isn't plain JSON (a field left undefined, or a date?)."],
    ["/shelf/fails", 400, "The shelf is empty."],
    ["/shelf/none", 404, "Not found"],
    ["/shelf/nowhere", 404, "Not found"],
  ] as const) {
    const answer = await get(path);
    assert.deepEqual([answer.status, answer.headers["content-type"], answer.json], [status, "application/json; charset=utf-8", { error }]);
  }
});

it("reads a body as large as the plugin's own routes do, whatever a handler asks for", async () => {
  const body = (length: number) => JSON.stringify("x".repeat(length - 2));
  assert.deepEqual((await ask("POST", "/shelf/whole", { body: body(1024 * 1024) })).json, { length: 1024 * 1024 });
  // Pi Roam closes the connection on what it won't read, so a phone may see that before the answer: ask the handler.
  const answer = await ask("POST", "/shelf/whole", { body: body(1024 * 1024 + 1) }).catch(() => undefined);
  assert.notEqual(answer?.status, 200);
  assert.match(await until("the refusal", async () => (await get("/shelf/refused")).json.refused), /larger than 1048576 bytes/);
});

it("keeps the app's own paths, in any spelling, and says so", async () => {
  const ours = ["app", "auth", "files", "health", "host", "items", "me", "models", "pair", "provider-auth", "screens", "server", "sessions", "skills", "web-pages", "workspaces"];
  const tricks = ["/Sessions/acme/shelf", "/%73essions/acme/shelf", "/sessions%2Facme/shelf", "//sessions/acme/shelf", "/shelf/../sessions/acme/shelf", "/anything/acme/shelf", "/shelf/", "/shelf/books/", "/shelf/words", "/shelf/books/a%2Fb", "/shelf/books/%2e%2e"];
  for (const path of [...ours.map((first) => `/${first}/acme/shelf`), "/sessions", ...tricks])
    for (const { status, text } of [await get(path), await ask("GET", BASE + path, { at: pi.server.port })]) {
      assert.ok(status === 400 || status === 404, `${path}: ${status}`);
      assert.equal(text.includes("stolen"), false, path);
    }
  assert.equal((await ask("HEAD", "/shelf/books")).status, 404);
  const said = reports();
  for (const name of [...ours.map((first) => `GET /${first}/acme/shelf`), "GET /sessions", "GET /:any/acme/shelf"])
    assert.ok(said.includes(`shelf: its phone route "${name}" is a path of the Oppi plugin's own`), name);
  for (const name of ["GET /Sessions/acme/shelf", "GET /%73essions/acme/shelf", "GET /sessions%2Facme/shelf", "GET //sessions/acme/shelf", "GET /shelf/../sessions/acme/shelf", "GET /shelf/", "GET /shelf/*", "GET shelf", "HEAD /shelf/books", "GET /shelf/words"])
    assert.ok(said.includes(`shelf: its phone route "${name}" is no route`), name);
});

it("gives a route two plugins have to the first by name, and a wrong entry takes only itself away", async () => {
  assert.deepEqual((await get("/shelf/books")).json, { of: "shelf" });
  assert.deepEqual((await get("/shelf/books/a")).json.params, { book: "a" });
  for (const path of ["/wall/pictures", "/wall/after", "/wall/partless"]) assert.deepEqual((await get(path)).json, { of: "wall" }, path);
  assert.equal((await get("/wall/broken")).status, 404);
  assert.deepEqual(
    reports().filter((each) => each.includes("wall")).sort(),
    [
      'shelf, wall: phone route "GET /shelf/books" is given twice',
      'shelf, wall: phone route "GET /shelf/books/:other" is given twice',
      'wall: its phone route "GET /wall/broken" can\'t be read',
      "wall: its phone routes can't be read",
      "wall: the part of the app its phone routes serve can't be read",
      'wall: there is no part "sessions" of the app to show',
    ],
  );
});

it("ends a handler that takes too long, one that doesn't listen too", async () => {
  const real = AbortSignal.timeout;
  const timeout = mock.method(AbortSignal, "timeout", (ms: number) => real.call(AbortSignal, Math.min(ms, 300)));
  try {
    const again = "This took too long. Try again.";
    // It may have been done all the same.
    const look = "This took too long. Look whether it was done before you try again.";
    for (const [method, path, error] of [["GET", "/shelf/deaf", again], ["GET", "/shelf/waits", again], ["POST", "/shelf/deaf", look]] as const) {
      const { status, json } = await ask(method, path, { signal: real.call(AbortSignal, 5_000), ...(method === "POST" ? { body: "{}" } : {}) });
      assert.deepEqual([path, status, json], [path, 400, { error }]);
    }
  } finally {
    timeout.mock.restore();
  }
});

it("ends a handler's ctx when the phone hangs up", async () => {
  const before = (await get("/shelf/waiting")).json;
  const hangUp = new AbortController();
  const asked = assert.rejects(ask("GET", "/shelf/waits", { signal: hangUp.signal }));
  await until("the handler", async () => (await get("/shelf/waiting")).json.waiting === before.waiting + 1);
  assert.equal((await get("/shelf/waiting")).json.ended, before.ended);
  hangUp.abort();
  await asked;
  await until("its end", async () => (await get("/shelf/waiting")).json.ended === before.ended + 1);
});

it("acts as the phone's person, who gets nothing they have no right to", async () => {
  const place = `/shelf/places/${await pi.at(ann, GLOBAL, async (held) => (held as unknown as { info: { value: { workspace: string } } }).info.value.workspace)}`;
  /** Makes the phone `person`'s: Pi Roam pairs phones for its owner only. */
  const hand = async ({ person, name }: PagePerson, version: number) => {
    const file = join(pi.server.dataDir, "oppi.mobile/devices.json");
    const stored = JSON.parse(readFileSync(file, "utf8"));
    Object.assign(stored.phones[device], { person, name });
    writeFileSync(file, JSON.stringify(stored));
    // The plugin reads its phones as it starts.
    writeFileSync(join(pi.dir, "oppi/server.ts"), `${readFileSync(join(pi.dir, "oppi/server.ts"), "utf8")}\nexport const version${version} = 1;\n`);
    await pi.server.apply(context);
    await until("the gate", async () => (await get("/shelf/books/a").catch(() => undefined))?.json?.as === name);
  };
  assert.equal((await get(place)).status, 200);
  await hand(eve, 1);
  try {
    const { status, json } = await get(place);
    assert.deepEqual([status, json], [404, { error: "Not found" }]);
  } finally {
    await hand(ann, 2);
  }
  assert.equal((await get(place)).status, 200);
});

it("shows the app's part while its plugin is on, and neither it nor its routes after", async () => {
  const { plugins } = (await pi.server.host.registry(ServerRuntime, context)).value;
  const turn = async (on: boolean) =>
    assert.equal((await plugins.change({ kind: "switch", request: { plugins: ["acme.shelf"], on } }, context)).kind, "delivered");
  assert.equal(await schedules(), true);
  await turn(false);
  await until("its end", async () => (await schedules()) === false);
  assert.deepEqual((await get("/shelf/none")).json, { error: "Not found" });
  assert.equal((await ask("PATCH", "/shelf/books/a", { body: "{}" })).status, 404);
  // What it had taken is the other's now.
  assert.deepEqual((await get("/shelf/books")).json, { of: "wall" });
  await turn(true);
  await until("its return", schedules);
  assert.deepEqual((await get("/shelf/books")).json, { of: "shelf" });
});

it("tells an open app when a part comes or goes, once each, and nothing of a plugin that shows none", async () => {
  const { plugins } = (await pi.server.host.registry(ServerRuntime, context)).value;
  const plain = join(pi.server.userRoot, "plain");
  cpSync(join(import.meta.dirname, "plugins/plain"), plain, { recursive: true });
  await pi.server.apply(context);
  const app = new WebSocket(`ws://127.0.0.1:${gate}/app/events/stream`, { headers: { authorization: `Bearer ${token}` } } as never);
  let changes = 0;
  app.addEventListener("message", ({ data }) => {
    if (JSON.parse(String(data)).type === "features_changed") changes += 1;
  });
  await new Promise((resolve, reject) => {
    app.addEventListener("open", resolve);
    app.addEventListener("error", reject);
  });
  /** Turns plugin `name`, whose route is `path`, on or off; how often the app was told by a while after. */
  const turn = async (name: string, path: string, on: boolean) => {
    changes = 0;
    assert.equal((await plugins.change({ kind: "switch", request: { plugins: [name], on } }, context)).kind, "delivered");
    await until(`${name} ${on}`, async () => ((await get(path)).status === 200) === on);
    await wait(500);
    return changes;
  };
  try {
    assert.equal(await turn("acme.plain", "/plain", false), 0);
    assert.equal(await turn("acme.plain", "/plain", true), 0);
    assert.equal(await turn("acme.shelf", "/schedules", false), 1);
    assert.equal(await turn("acme.shelf", "/schedules", true), 1);
  } finally {
    app.close();
  }
});

it("offers Agents, and to change them, while a plugin serves that, with their pictures, and none otherwise", async () => {
  const { plugins } = (await pi.server.host.registry(ServerRuntime, context)).value;
  const offered = async () => {
    const { capabilities } = (await get("/server/info")).json;
    return [capabilities.readOnlyAgents, capabilities.surfaces.agents, capabilities.agentEditor];
  };
  const picture = `/icon-assets/ia_${createHash("sha256").update(Buffer.concat([Buffer.from("RIFF\x04\0\0\0WEBP", "latin1"), Buffer.from("rose")])).digest("base64url")}`;
  // The app's schedule editor asks for them wherever it is.
  const nobody = async () => {
    assert.deepEqual(await offered(), [undefined, false, undefined]);
    assert.deepEqual((await get("/agents")).json, { agents: [] });
    for (const path of ["/agents/gardener", picture]) assert.deepEqual([(await get(path)).status, (await get(path)).json], [404, { error: "Not found" }]);
  };
  await nobody();
  cpSync(join(import.meta.dirname, "plugins/crew"), join(pi.server.userRoot, "crew"), { recursive: true });
  await pi.server.apply(context);
  await until("the agents", async () => (await offered())[0]);
  assert.deepEqual(await offered(), [{ version: 1 }, false, { version: 1 }]);
  const conflict = await ask("PATCH", "/agents/gardener", { body: "{}" });
  assert.deepEqual([conflict.status, conflict.json], [409, { error: "Ann changed it first.", code: "AGENT_VERSION_CONFLICT" }]);
  assert.deepEqual((await ask("PUT", "/agents/gardener/icon", { body: "a pear" })).json, { length: 6 });
  assert.equal((await ask("PUT", "/agents/gardener/icon", { body: "a pear too many" })).status, 400);
  assert.deepEqual((await get("/agents?draws=readOnlyAgents")).json, { agents: [{ id: "gardener" }] });
  // An app from before it knew them would start plain Pi in their place.
  for (const path of ["/agents", "/agents?includeArchived=true", "/agents?draws=icon"]) assert.deepEqual((await get(path)).json, { agents: [] });
  const { status, headers } = await get(picture);
  assert.deepEqual([status, headers["content-type"]], [200, "image/webp"]);
  // One nobody has answers as one that isn't theirs, and as an agent that isn't there.
  for (const path of [`/icon-assets/ia_${"a".repeat(43)}`, "/agents/gardener"]) assert.deepEqual([(await get(path)).status, (await get(path)).json], [404, { error: "Not found" }]);
  assert.equal((await ask("GET", picture, { bearer: "" })).status, 401);
  assert.equal((await plugins.change({ kind: "switch", request: { plugins: ["acme.crew"], on: false } }, context)).kind, "delivered");
  await until("their end", async () => (await offered())[0] === undefined);
  await nobody();
});

it("gives a route to the plugin whose part of the app it is in, whichever comes first", async () => {
  const older = { plugin: "schedule", value: { feature: "schedules", routes: { "GET /schedules": async () => ({}), "GET /agents": async () => ({ agents: [] }) } } };
  const crew = { plugin: "crew", value: { feature: "agents", routes: { "GET /agents": async () => ({ agents: [{ id: "gardener" }] }) } } };
  for (const table of [[older, crew], [crew, older]]) {
    const said: unknown[] = [];
    const { served, features } = composeRoutes(table as never, { report: (each: unknown) => void said.push(each) } as never);
    assert.deepEqual(served.filter(({ steps }) => steps[1] === "agents").map(({ plugin }) => plugin), ["crew"]);
    assert.deepEqual([features, said], [new Set(["agents", "schedules"]), []]);
  }
});

it("tells an open app of each change of a view, one that only begins to have a number too, and lists it without waiting", async () => {
  const app = new WebSocket(`ws://127.0.0.1:${gate}/app/events/stream`, { headers: { authorization: `Bearer ${token}` } } as never);
  let changes = 0;
  app.addEventListener("message", ({ data }) => {
    if (JSON.parse(String(data)).type === "features_changed") changes += 1;
  });
  await new Promise((resolve, reject) => {
    app.addEventListener("open", resolve);
    app.addEventListener("error", reject);
  });
  const world = (globalThis as unknown as { almanac: { views: unknown; changed: () => void } }).almanac;
  const base = { id: "acme.almanac", title: "Almanac", icon: "calendar", places: ["sidebar"], page: async () => {} };
  const listed = async () => (await get("/server/info")).json.sidebar.find(({ id }: { id: string }) => id === base.id);
  /** How often the app is told by a while after the plugin gives `view`. */
  const give = async (view: object) => {
    changes = 0;
    world.views = view;
    world.changed();
    await wait(600);
    return changes;
  };
  assert.deepEqual([await give(base), (await listed()).live], [1, undefined]);
  assert.deepEqual([await give({ ...base }), await give({ ...base, live: async () => {} }), (await listed()).live], [0, 1, true]);
  // Whoever doesn't say for whom it is holds nobody up, and a late yes brings it.
  let answer = (_is: boolean) => {};
  assert.equal(await give({ ...base, isFor: () => new Promise<boolean>((resolve) => (answer = resolve)) }), 1);
  for (let n = 0; n < 2; n += 1) {
    const start = performance.now();
    assert.equal(await listed(), undefined);
    assert.ok(performance.now() - start < 1500);
  }
  changes = 0;
  answer(true);
  await until("the news", () => changes === 1);
  assert.equal((await listed()).id, base.id);
  assert.equal(await give([] as never), 1);
  app.close();
});

it("serves pins to a phone alone, with the answers the app knows", async () => {
  // Below 3, by which an app that doesn't know `targets` would offer Pin on what is refused here.
  assert.deepEqual((await get("/server/info")).json.capabilities.pins, { version: 0, targets: ["session", "thing"] });
  const { json } = await ask("POST", `/workspaces/${[...(await pi.as(ann, placesNow)).keys()][0]}/sessions`, { body: '{"name":"Roses"}' });
  const { id } = json.session;
  const pin = (target: object, bearer?: string) => ask("POST", "/pins", { body: JSON.stringify({ target }), ...(bearer === undefined ? {} : { bearer }) });
  assert.equal((await pin({ kind: "session", id }, pi.server.token(ann))).status, 401);
  const pinned = await pin({ kind: "session", id });
  assert.deepEqual([pinned.status, pinned.json.pinId, pinned.json.pins.length], [200, id, 1]);
  assert.deepEqual([(await pin({ kind: "session", id: "gone" })).status, (await pin({ kind: "files", origin: "host", path: "~/a" })).status], [404, 400]);
  const put = (baseRevision: number) => ask("PUT", "/pins", { body: JSON.stringify({ baseRevision, pins: [] }) });
  const stale = await put(1);
  assert.deepEqual([stale.status, stale.json.current.pins[0].id], [409, id]);
  assert.deepEqual((await put(stale.json.current.revision)).json.pins, []);
  assert.deepEqual((await get("/pins")).json.pins, []);
});

it("tells an open app when icons are switched off and on, once each", async () => {
  const app = new WebSocket(`ws://127.0.0.1:${gate}/app/events/stream`, { headers: { authorization: `Bearer ${token}` } } as never);
  let changes = 0;
  app.addEventListener("message", ({ data }) => {
    if (JSON.parse(String(data)).type === "features_changed") changes += 1;
  });
  await new Promise((resolve, reject) => {
    app.addEventListener("open", resolve);
    app.addEventListener("error", reject);
  });
  const offered = async () => (await get("/server/info")).json.capabilities.placeIcons;
  const turn = async (on: boolean) => {
    changes = 0;
    writeFileSync(join(pi.server.dataDir, "oppi.mobile.icons.json"), JSON.stringify(on ? {} : { off: true }), { mode: 0o600 });
    await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
    await until(`icons ${on}`, async () => ((await offered()) !== undefined) === on);
    await wait(500);
    return changes;
  };
  try {
    const { workspace } = await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: "pi.coding.project", name: "Pond", input: { folder: pi.server.home } }, ctx));
    const at = `/workspaces/${workspace}/icon`;
    const drawn = async () => (await get("/workspaces?draws=icon")).json.workspaces.find(({ id }: { id: string }) => id === workspace).icon;
    const frog = { kind: "emoji", value: "🐸" };
    await ask("PUT", at, { body: JSON.stringify(frog) });
    assert.equal(await turn(false), 1);
    // A phone that hasn't heard of it yet is told why, and nothing changes.
    for (const refused of [await ask("PUT", at, { body: '{"kind":"emoji","value":"🍎"}' }), await ask("DELETE", at)]) {
      assert.equal(refused.status, 400);
      assert.match(refused.json.error, /Project icons are turned off on this Pi/);
    }
    assert.equal(await drawn(), undefined);
    assert.equal(await turn(true), 1);
    assert.deepEqual(await drawn(), frog);
  } finally {
    app.close();
  }
});

it("lets the phone choose a project's icon, and gives it the picture", async () => {
  const { workspace } = await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: "pi.coding.project", name: "Orchard", input: { folder: pi.server.home } }, ctx));
  const iconNow = async () => (await get("/workspaces?draws=icon")).json.workspaces.find(({ id }: { id: string }) => id === workspace).icon;
  const at = `/workspaces/${workspace}/icon`;
  const put = (icon: object) => ask("PUT", at, { body: JSON.stringify(icon) });
  assert.deepEqual((await get("/server/info")).json.capabilities.placeIcons, { version: 1 });
  assert.equal(await iconNow(), undefined);
  assert.deepEqual((await put({ kind: "emoji", value: "🍎" })).json, { icon: { kind: "emoji", value: "🍎" } });
  assert.deepEqual(await iconNow(), { kind: "emoji", value: "🍎" });
  // An app that doesn't say it draws them is told of none, nor that something changed.
  const rowOf = async (query: string) => (await get(`/workspaces${query}`)).json.workspaces.find(({ id }: { id: string }) => id === workspace);
  const [plain, drawnRow] = [await rowOf(""), await rowOf("?draws=icon")];
  assert.ok((await get("/workspaces?includeGitSummary=true")).json.workspaces.every((each: object) => !("icon" in each)));
  // The app's own symbols can move by themselves; these don't.
  assert.deepEqual((await put({ kind: "symbol", name: "leaf", effect: "wiggle" })).json, { icon: { kind: "symbol", name: "leaf" } });
  assert.deepEqual(await rowOf(""), plain);
  // The app keeps a row until a newer one comes.
  assert.ok((await rowOf("?draws=icon")).updatedAt > drawnRow.updatedAt);

  const pixel = Buffer.from("R0lGODlhAQABAIAAAP8AAAAAACH5BAAAAAAALAAAAAABAAEAAAICRAEAOw==", "base64");
  const { icon } = (await ask("PUT", at, { body: pixel, type: "image/gif" })).json;
  assert.deepEqual(await iconNow(), icon);
  const drawn = await get(`/icon-assets/${icon.assetId}`);
  assert.deepEqual([drawn.status, drawn.headers["content-type"], drawn.text.slice(1, 4)], [200, "image/png", "PNG"]);

  for (const [wrong, words] of [[{ kind: "emoji", value: "🍎🍎" }, /one emoji/], [{ kind: "genmoji", assetId: icon.assetId, contentDescription: "x" }, /as a picture/], [{ kind: "image", assetId: icon.assetId }, /a picture/], [{}, /An icon is/]] as const) {
    const answer = await put(wrong);
    assert.equal(answer.status, 400);
    assert.match(answer.json.error, words);
  }
  const page = await ask("PUT", at, { body: "<svg xmlns='http://www.w3.org/2000/svg'/>", type: "image/svg+xml" });
  assert.deepEqual([page.status, /PNG, JPEG, WebP or GIF/.test(page.json.error)], [400, true]);
  assert.deepEqual(await iconNow(), icon);
  assert.equal((await ask("PUT", `/workspaces/01900000-0000-7000-8000-000000000000/icon`, { body: '{"kind":"symbol","name":"leaf"}' })).status, 404);
  assert.equal((await get(`/icon-assets/ia_${"a".repeat(43)}`)).status, 404);
  assert.equal((await ask("DELETE", at, { bearer: "" })).status, 401);
  assert.deepEqual((await ask("DELETE", at)).json, { icon: { kind: "default" } });
  assert.equal(await iconNow(), undefined);
  assert.equal((await get(`/icon-assets/${icon.assetId}`)).status, 404);
});

it("refuses a phone's token once it is unpaired", async () => {
  assert.equal((await get("/shelf/books")).status, 200);
  assert.equal((await ask("DELETE", `/auth/devices/${device}`)).status, 200);
  await until("the refusal", async () => (await get("/shelf/books")).status === 401);
});
