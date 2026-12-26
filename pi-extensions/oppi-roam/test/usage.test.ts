import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { cpSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, until as untilWatch } from "@earendil-works/pi-roam/v1";
import { FileVaultKind } from "@earendil-works/pi-roam/v1/secrets";
import { OneThing, ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { CredentialSignIns } from "@earendil-works/pi-roam/v1/server/auth";
import { owner, person, type PagePerson } from "@earendil-works/pi-roam/v1/testing";
import { GLOBAL, phonePort, type Roam, roam } from "./roam.ts";

// A paired phone at the gate of a real Pi Roam, and a made-up plugin that says what is left (`plugins/limits`), put in,
// switched and taken out as its owner would. The sign-in is made up, and nothing goes out.

const LIMITS = join(import.meta.dirname, "plugins/limits");
const NOTHING = "No plugin in this Pi Roam says what is left of your limits.";

let pi: Roam;
let ann: PagePerson;
let global = "";
let gate = 0;
let token = "";
let device = "";
let provider = "";
const limits = (providerId: string, displayName: string) => ({
  providerId,
  displayName,
  authenticated: true,
  windows: [{ key: "weekly", shortLabel: "7d", title: "Weekly", usedPercent: 40, remainingPercent: 60, limitWindowSeconds: 604_800, resetAt: null, includeWeekdayInReset: true }],
  fetchedAt: Date.now(),
});
/** What the plugin says when it is asked, and for whom it was. */
const mine = async (person: string) => (person === ann.person ? [limits(provider, "My plan"), limits("gone", "Another")] : []);
let answer = mine;
const asked: string[] = [];
(globalThis as Record<symbol, unknown>)[Symbol.for("acme-limits")] = (person: string) => {
  asked.push(person);
  return answer(person);
};
const { fetch: real } = globalThis;
globalThis.fetch = async (input, init) => {
  if (new URL(input instanceof Request ? input.url : input).hostname !== "127.0.0.1") throw new TypeError("fetch failed");
  return real(input, init);
};

const until = async <T>(what: string, is: () => T | Promise<T>): Promise<Exclude<T, false | null | undefined>> => {
  for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
    const found = await is();
    if (found) return found as Exclude<T, false | null | undefined>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
const call = async (path: string, { method = "GET", body, bearer = token, headers = {} }: { method?: string; body?: object; bearer?: string; headers?: Record<string, string> } = {}) => {
  const response = await fetch(`http://127.0.0.1:${gate}${path}`, { method, headers: { "content-type": "application/json", ...(bearer ? { authorization: `Bearer ${bearer}` } : {}), ...headers }, ...(body ? { body: JSON.stringify(body) } : {}) });
  return { status: response.status, json: (await response.json().catch(() => undefined)) as any };
};
const quotas = async (path = "/server/provider-quotas", options = {}) => {
  const { status, json } = await call(path, options);
  assert.equal(status, 200);
  return json as { providers: any[]; fetchedAt: number; note?: string };
};
/** An empty list and one sentence, as the app reads both. */
const isNothing = ({ providers, fetchedAt, note }: Awaited<ReturnType<typeof quotas>>) => {
  assert.deepEqual([providers, note], [[], NOTHING]);
  assert.ok(Number.isInteger(fetchedAt));
};
const plugins = async () => (await pi.server.host.registry(ServerRuntime, context)).value.plugins;
const turn = async (on: boolean) => assert.equal((await (await plugins()).change({ kind: "switch", request: { plugins: ["acme.limits" as never], on } }, context)).kind, "delivered");
const putIn = async () => {
  cpSync(LIMITS, join(pi.server.userRoot, "limits"), { recursive: true });
  await pi.server.apply(context);
};
/** Makes the phone `person`'s: Pi Roam pairs phones for its owner only. */
let versions = 0;
const hand = async ({ person, name }: PagePerson) => {
  const file = join(pi.server.dataDir, "oppi.mobile/devices.json");
  const stored = JSON.parse(readFileSync(file, "utf8"));
  Object.assign(stored.phones[device], { person, name });
  writeFileSync(file, JSON.stringify(stored));
  // The plugin reads its phones as it starts.
  writeFileSync(join(pi.dir, "oppi/server.ts"), `${readFileSync(join(pi.dir, "oppi/server.ts"), "utf8")}\nexport const version${(versions += 1)} = 1;\n`);
  await pi.server.apply(context);
  await until("the gate", async () => (await call("/me").catch(() => undefined))?.json?.name === name);
};

before(async () => {
  pi = await roam();
  ann = await owner(pi.server, context);
  global = await pi.at(ann, GLOBAL, async (held) => (held as unknown as { info: { value: { workspace: string } } }).info.value.workspace);
  gate = await phonePort(pi.server);
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await until("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
  const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  const paired = await until("the gate", () => call("/pair", { method: "POST", body: { pairingToken, deviceName: "Ann's iPhone", devicePublicKey: { kty, crv, x, y } } }).catch(() => undefined));
  assert.equal(paired.status, 200);
  ({ accessToken: token, deviceId: device } = paired.json);
  // Signed in to OpenCode Go, as Pi Roam's own form does it.
  const kind = "pi.providers.opencode-go";
  const attempt = await pi.server.host.root(async (ctx) => {
    await untilWatch((await ctx.get(OneThing, { kind: FileVaultKind.name })).thing, (id) => id !== "", ctx);
    return (await ctx.get(CredentialSignIns, { person: ann.person })).hold({ flow: kind as never, credential: { type: "api_key", key: "made-up-SECRET" } }, ctx);
  }, context);
  ({ thing: provider } = await pi.at(ann, GLOBAL, (held, ctx) => held.makeThing({ kind, name: "My plan", input: { attempt } }, ctx)));
});
after(async () => {
  globalThis.fetch = real;
  await pi.close();
});

it("answers an empty list and one sentence without such a plugin, at once", async () => {
  const start = performance.now();
  isNothing(await quotas());
  assert.ok(performance.now() - start < 2_000);
  assert.deepEqual(asked, []);
});

it("answers what is left, by the id the provider has in the app, and leaves out one the app doesn't know", async () => {
  await putIn();
  const { providers, note } = await until("the usage", async () => {
    const found = await quotas();
    return found.providers.length > 0 && found;
  });
  const [{ id }] = (await call("/provider-auth/status")).json.providers;
  assert.deepEqual([providers.length, providers[0].providerId, providers[0].displayName, note], [1, id, "My plan", undefined]);
  assert.deepEqual(providers[0].windows.map(({ key, remainingPercent }: any) => [key, remainingPercent]), [["weekly", 60]]);
  assert.doesNotMatch(JSON.stringify(providers), /SECRET/);
  assert.equal((await call("/server/provider-quotas", { bearer: "" })).status, 401);
});

it("answers another person's phone, and a viewer's, nothing of hers, whatever the request says", async () => {
  const eve = await person(pi.server, { name: "Eve", in: [], role: "viewer" }, context);
  const vera = await person(pi.server, { name: "Vera", in: [global as never], role: "viewer" }, context);
  try {
    for (const other of [eve, vera]) {
      await hand(other);
      for (const [path, headers] of [["", {}], [`?person=${ann.person}`, { "x-person": ann.person, "x-pi-roam-person": ann.person }]] as const) {
        assert.deepEqual((await quotas(`/server/provider-quotas${path}`, { headers })).providers, [], other.name);
        assert.equal(asked.at(-1), other.person);
      }
    }
  } finally {
    await hand(ann);
  }
  assert.equal((await quotas()).providers.length, 1);
});

it("answers when the plugin is switched off while it reads, and again once it is back", async () => {
  const before = asked.length;
  const held = Promise.withResolvers<never[]>();
  answer = () => held.promise;
  const start = performance.now();
  const reading = quotas();
  await until("the read", () => asked.length > before);
  await turn(false);
  isNothing(await reading);
  assert.ok(performance.now() - start < 10_000);
  held.resolve([]);
  answer = mine;
  isNothing(await quotas());
  await turn(true);
  await until("its return", async () => (await quotas()).providers.length === 1);
});

it("answers through a reload, and once the folder is gone", async () => {
  const file = join(pi.server.userRoot, "limits/server.ts");
  writeFileSync(file, `${readFileSync(file, "utf8")}\nexport const changed = 1;\n`);
  const reload = pi.server.apply(context);
  for (let done = false; !done; ) {
    done = await Promise.race([reload.then(() => true), quotas().then(() => false)]);
  }
  await until("its usage", async () => (await quotas()).providers.length === 1);
  rmSync(join(pi.server.userRoot, "limits"), { recursive: true });
  await pi.server.apply(context);
  isNothing(await until("its end", async () => {
    const found = await quotas();
    return found.providers.length === 0 && found;
  }));
  assert.equal((await call("/server/info")).status, 200);
});
