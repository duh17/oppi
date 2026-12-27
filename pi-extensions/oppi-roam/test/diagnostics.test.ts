// What a paired phone sends with Send Diagnostics on, as files on this computer: who may send it, what of it is kept, how
// much and for how long.

import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, truncateSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { AllPeople, BACKGROUND_CONTEXT as context } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ServerCommands } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { owner, type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import { placesNow } from "../phone/places.ts";
import { BASE } from "../plugin.ts";
import { GLOBAL, phonePort, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let token: string;

const until = async <T>(what: string, is: () => T | Promise<T>): Promise<NonNullable<T>> => {
  for (const end = Date.now() + 30_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
const call = async (method: string, path: string, body?: unknown, by: string | undefined = token) => {
  const headers = { "content-type": "application/json", ...(by ? { authorization: `Bearer ${by}` } : {}) };
  const answer = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}`, { method, headers, ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
  return { status: answer.status, json: (await answer.json().catch(() => undefined)) as any };
};
const pair = async (): Promise<string> => {
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await until("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
  const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  return (await call("POST", "/pair", { pairingToken, deviceName: "Ann's iPhone", devicePublicKey: { kty, crv, x, y } }, "")).json.accessToken;
};

const folder = () => join(pi.server.dataDir, "oppi.mobile/diagnostics/telemetry");
const today = () => new Date().toISOString().slice(0, 10);
const lines = (kind: string, day = today()) => readFileSync(join(folder(), `${kind}-${day}.jsonl`), "utf8").trimEnd().split("\n").map((line) => JSON.parse(line));
const CLIENT = { kind: "ios", appVersion: "1.3.0", buildNumber: "70", deviceModel: "iPhone17,1", appInstanceId: "a1", bootId: "b1" };
const events = (...given: object[]) => ({ generatedAt: Date.now(), client: CLIENT, events: given });
const warmed = (ts = Date.now()) => ({ ts, name: "app.cache_load", fields: { duration_ms: 4, hit: 1, events: 9 }, sessionId: "s1" });
const log = (message: string, generatedAt = Date.now(), metadata = {}) => ({ generatedAt, client: CLIENT, entries: [{ ts: Date.now(), seq: 1, level: "error", category: "Network", message, metadata }] });
const report = (generatedAt = Date.now()) => ({ generatedAt, client: CLIENT, payloads: [{ kind: "diagnostic", windowStartMs: 1, windowEndMs: 2, summary: { crashDiagnosticCount: "1" }, raw: { payload: "{}" } }] });

before(async () => {
  pi = await roam();
  ann = await owner(pi.server, context);
  await phonePort(pi.server);
  token = await pair();
});
after(async () => {
  assert.deepEqual(pi?.errors(), []);
  await pi?.close();
});

it("keeps a paired phone's three uploads, private to the owner of this computer", async () => {
  assert.equal((await call("GET", "/server/info")).json.capabilities.surfaces.diagnostics, true);
  const { status, json } = await call("POST", "/telemetry/events", events(warmed(), { ...warmed(), name: "app.made_up" }));
  assert.deepEqual([status, json], [200, { ok: true, accepted: 1, dropped: { unknown_event: 1 } }]);
  assert.equal((await call("POST", "/telemetry/metrickit", report())).status, 200);
  assert.equal((await call("POST", "/telemetry/client-logs", log("Route lost"))).status, 200);

  assert.deepEqual(lines("app-events").map(({ name, fields, client }) => [name, fields.duration_ms, client.buildNumber]), [["app.cache_load", 4, "70"]]);
  assert.equal(lines("metrickit")[0].payloads[0].summary.crashDiagnosticCount, "1");
  assert.equal(lines("client-logs")[0].entries[0].message, "Route lost");
  assert.deepEqual(lines("server-events").map(({ name, tags }) => [name, tags.dropped_event]), [["server.telemetry_dropped", "app.made_up"]]);
  assert.equal(statSync(folder()).mode & 0o777, 0o700);
  for (const file of readdirSync(folder())) assert.equal(statSync(join(folder(), file)).mode & 0o777, 0o600, file);
});

it("takes none from anybody else, and gives none back", async () => {
  const before = readdirSync(folder()).map((file) => statSync(join(folder(), file)).size);
  // The same owner, signed in to Pi Roam in a browser and not on a paired phone.
  const { token: browser } = await pi.server.host.root(
    async (ctx) => (await ctx.get(SignIns, {})).issue({ person: ann.person as never, name: "Ann", provider: "test", subject: "ann", label: "Browser", kind: "device" }, ctx),
    context,
  );
  for (const path of ["events", "metrickit", "client-logs"]) {
    for (const by of ["", "at_made-up", "nonsense", browser]) assert.equal((await call("POST", `/telemetry/${path}`, events(warmed()), by)).status, 401, path);
    assert.equal((await call("GET", `/telemetry/${path}`)).status, 404);
  }
  assert.deepEqual(readdirSync(folder()).map((file) => statSync(join(folder(), file)).size), before);
});

it("keeps no secrets of a log, and refuses what isn't an upload", async () => {
  await call("POST", "/telemetry/client-logs", log("Bearer abcdefghijklmnop refused", Date.now(), { apiKey: "made-up-key", route: "lan" }));
  const [entry] = lines("client-logs").at(-1).entries;
  assert.equal(entry.message, "Bearer [REDACTED] refused");
  assert.deepEqual(entry.metadata, { apiKey: "[REDACTED]", route: "lan" });
  for (const body of [{}, [], { client: CLIENT }, { client: { kind: "toaster" }, events: [], entries: [{}], payloads: [{}] }])
    for (const path of ["events", "metrickit", "client-logs"]) assert.equal((await call("POST", `/telemetry/${path}`, body)).status, 400, path);
  // One past 8 MB is cut off while it comes: the phone reads a refusal, or a closed connection.
  const kept = lines("app-events").length;
  const large = await call("POST", "/telemetry/events", { ...events(warmed()), much: "x".repeat(9 * 1024 * 1024) }).catch(() => undefined);
  assert.notEqual(large?.status, 200);
  assert.equal(lines("app-events").length, kept);
});

it("goes by the day an upload came, whatever day it says, and ends each file at its size", async () => {
  await call("POST", "/telemetry/client-logs", log("From far ahead", Date.parse("2199-01-01")));
  await call("POST", "/telemetry/metrickit", report(Date.parse("1999-01-01")));
  assert.equal(lines("client-logs").at(-1).entries[0].message, "From far ahead");
  assert.deepEqual(readdirSync(folder()).filter((file) => !file.includes(today())), []);

  await pi.restart((dataDir) => truncateSync(join(dataDir, `oppi.mobile/diagnostics/telemetry/client-logs-${today()}.jsonl`), 50 * 1024 * 1024));
  await phonePort(pi.server);
  assert.equal((await call("POST", "/telemetry/client-logs", log("One too many"))).status, 200);
  assert.equal(statSync(join(folder(), `client-logs-${today()}.jsonl`)).size, 50 * 1024 * 1024);
  assert.equal((await call("POST", "/telemetry/events", events(warmed()))).json.accepted, 1, "the other files go on");
});

it("removes them after 14 days, also when nothing comes any more", async () => {
  const day = (ago: number) => new Date(Date.now() - ago * 86_400_000).toISOString().slice(0, 10);
  const kinds = ["app-events", "metrickit", "client-logs", "server-events"];
  await pi.restart((dataDir) => {
    for (const kind of kinds) for (const ago of [13, 16]) writeFileSync(join(dataDir, "oppi.mobile/diagnostics/telemetry", `${kind}-${day(ago)}.jsonl`), "{}\n");
  });
  await until("the old ones' end", () => !readdirSync(folder()).some((file) => file.includes(day(16))));
  assert.equal(readdirSync(folder()).filter((file) => file.includes(day(13))).length, kinds.length);
});

it("says so when it can't keep them, for the app to try again, and goes on once it can", async () => {
  rmSync(folder(), { recursive: true });
  writeFileSync(folder(), "in the way");
  const { status, json } = await call("POST", "/telemetry/events", events(warmed()));
  assert.deepEqual([status, json], [503, { error: "Can't keep diagnostics right now." }]);
  rmSync(folder());
  assert.equal((await call("POST", "/telemetry/events", events(warmed()))).status, 200);
  assert.equal(lines("app-events").length, 1);
});

it("takes them only from the person whose computer this is, whoever else is an owner of the Pi", async () => {
  const place = join(pi.server.home, "shed");
  mkdirSync(place, { recursive: true });
  const { workspace: shed } = await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Shed", input: { folder: place } }, ctx));
  const [global = ""] = (await pi.as(ann, placesNow)).keys();
  const bob = await person(pi.server, { name: "Bob", in: [global as never, shed as never], role: "editor" }, context);
  const devices = (dataDir: string) => join(dataDir, "oppi.mobile/devices.json");
  const { phones } = JSON.parse(readFileSync(devices(pi.server.dataDir), "utf8"));
  const [[device, own]] = Object.entries(phones) as [[string, { person: string; signIn: string }]];
  /** The paired phone from now on signed in as `who`: every phone that pairs is the owner's, so none can be made this way. */
  const signedInAs = async (who: { person: string; signIn: string }) => {
    await pi.restart((dataDir) => {
      const stored = JSON.parse(readFileSync(devices(dataDir), "utf8"));
      stored.phones[device] = { ...stored.phones[device], person: who.person, signIn: who.signIn };
      writeFileSync(devices(dataDir), JSON.stringify(stored), { mode: 0o600 });
    });
    await phonePort(pi.server);
  };
  const { signIn } = await pi.server.host.root(
    async (ctx) => (await ctx.get(SignIns, {})).issue({ person: bob.person as never, name: "Bob", provider: "oppi.mobile", subject: device, label: "Bob's iPhone", kind: "device" }, ctx),
    context,
  );
  const kept = () => readdirSync(folder()).map((file) => statSync(join(folder(), file)).size);
  const before = kept();
  const taken = async () => {
    const { json } = await call("GET", "/server/info");
    const answers = [];
    for (const [path, body] of [["events", events(warmed())], ["metrickit", report()], ["client-logs", log("Route lost")]] as const) answers.push((await call("POST", `/telemetry/${path}`, body)).status);
    return [json.capabilities?.surfaces.diagnostics, ...answers];
  };
  const owns = (owner: boolean) => pi.as(ann, async (ctx) => (await ctx.get(AllPeople, {})).setOwner({ person: bob.person, owner }, ctx));

  await signedInAs({ person: bob.person, signIn });
  assert.deepEqual(await taken(), [false, 404, 404, 404], "a guest");
  await owns(true);
  assert.deepEqual(await taken(), [false, 404, 404, 404], "one who became an owner");
  await owns(false);
  // Their role at the Pi went with it, and this plugin tells somebody without one nothing of the Pi.
  assert.deepEqual(await taken(), [undefined, 404, 404, 404], "and is none any more");
  assert.deepEqual(kept(), before);
  await signedInAs(own);
  assert.deepEqual(await taken(), [true, 200, 200, 200], "the person whose computer it is");
  await pi.server.host.root(async (ctx) => (await ctx.get(SignIns, {})).revoke({ person: bob.person as never, signIn }, ctx), context);
});

it("forgets them with the last phone, and how full the day's files were", async () => {
  const full = join(folder(), `client-logs-${today()}.jsonl`);
  await pi.restart(() => {
    writeFileSync(full, "");
    truncateSync(full, 50 * 1024 * 1024);
  });
  await phonePort(pi.server);
  await call("POST", "/telemetry/client-logs", log("One too many"));
  assert.equal(statSync(full).size, 50 * 1024 * 1024);
  await pi.server.host.root(async (ctx) => {
    const held = await ctx.get(SignIns, {});
    const { items } = await held.rows.ofIdentity.page({ provider: "oppi.mobile" as never, subject: Object.keys(JSON.parse(readFileSync(join(pi.server.dataDir, "oppi.mobile/devices.json"), "utf8")).phones)[0]! }, 1, ctx);
    for (const { signIn } of items) await held.revoke({ person: ann.person as never, signIn }, ctx);
  }, context);
  await until("their end", () => !existsSync(folder()));
  assert.equal((await call("POST", "/telemetry/events", events(warmed()))).status, 401);
  assert.equal(existsSync(folder()), false);

  token = await pair();
  await call("POST", "/telemetry/client-logs", log("The first of a new phone"));
  assert.deepEqual(lines("client-logs").map(({ entries }) => entries[0].message), ["The first of a new phone"]);
});
