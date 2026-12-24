// Who sees which provider's usage, and what they see when it can't be read.

import assert from "node:assert/strict";
import { after, afterEach, before, describe, it } from "node:test";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { inspect } from "node:util";
import { type PiRoamPrincipal, Workspace } from "@earendil-works/pi-roam/v1";
import type { PagePerson } from "@earendil-works/pi-roam/v1/testing";
import { UsageReader } from "../contract.ts";
import { wentOut } from "./home.ts";
import { asked, servers } from "./net.ts";
import { world } from "./plugins/world.ts";
import { eventually, MADE_UP, REPORTERS, roam, type Roam, soon, written } from "./roam.ts";

const HALF = () => ({ windows: [{ key: "week", title: "Weekly", usedPercent: 50, seconds: 604_800, resetAt: soon(302_400) }] });
const NONE = (state: string) => ({ state, reading: null });

let r: Roam;
before(async () => {
  r = await roam({
    models: {
      anthropic: { apiKey: "sk-made-up-in-a-file" },
      meadow: { baseUrl: "https://meadow.example/v1", api: "openai-completions", apiKey: "sk-made-up-in-a-file", models: [{ id: "m", name: "M" }] },
      shed: { baseUrl: "http://192.168.1.20:8000/v1", api: "openai-completions", apiKey: "sk-made-up-in-a-file", models: [{ id: "m", name: "M" }] },
    },
  });
});
after(() => r?.close());
const { now } = Date;
afterEach(() => {
  Date.now = now;
  asked.length = 0;
  for (const host of Object.keys(servers)) delete servers[host];
});
/** Moves this process's clock ahead, the plugin's with it. */
const ahead = (ms: number) => {
  Date.now = () => now() + ms;
};
/** Counts the calls of what `read` does for `type`. */
const reads = (type: string, read: (typeof world.reads)[string]) => {
  const calls: Parameters<typeof read>[0][] = [];
  world.reads[type] = (request, reporter) => {
    calls.push(request);
    return read(request, reporter);
  };
  return calls;
};
/** A server that says whose request it was, the key included. */
const echo = ({ headers }: { headers: Headers }) => new Response(headers.get("authorization"));
const gate = () => Promise.withResolvers<void>();
describe("a reading", () => {
  it("is taken with a sign-in asked for each time, and kept for a minute", async () => {
    servers["api.orchard.example"] = () => new Response("{}");
    const calls = reads("orchard", async ({ request }) => (await request("/usage"), { windows: [HALF().windows[0], { key: "short", title: "5-hour", usedPercent: 12.5, seconds: 18_000, resetAt: null }], balance: { amount: 4.2, currency: "USD" }, note: "Team plan" }));
    await r.provider("Kept", { providerType: "orchard", authorize: () => ({ auth: { apiKey: "key-of-Kept", headers: { "x-team": "seven-of-nine", "x-none": null } } }) });
    const usage = await r.usage("Kept");
    assert.equal(usage?.state, "ok");
    assert.deepEqual([usage.reading?.windows.map(({ key }) => key), usage.reading?.balance, usage.reading?.note], [["short", "week"], { amount: 4.2, currency: "USD" }, "Team plan"]);
    assert.deepEqual(await r.usage("Kept"), usage);
    assert.deepEqual([calls.length, world.authorized.Kept], [1, 1]);
    assert.deepEqual([asked[0]!.url, Object.fromEntries(asked[0]!.headers)], ["https://api.orchard.example/usage", { authorization: "Bearer key-of-Kept", "x-team": "seven-of-nine" }]);
    ahead(61_000);
    assert.notEqual((await r.usage("Kept"))?.reading?.at, usage.reading?.at);
    assert.deepEqual([calls.length, world.authorized.Kept], [2, 2]);
  });

  it("is taken by the reporter itself", async () => {
    let hosts: unknown;
    reads("orchard", (_usage, reporter) => ((hosts = (reporter as { hosts: unknown }).hosts), HALF()));
    await r.provider("By itself", { providerType: "orchard" });
    assert.equal((await r.usage("By itself"))?.state, "ok");
    assert.deepEqual(hosts, ["api.orchard.example", "api.orchard-east.example"]);
  });

  it("is one for all who ask at once", async () => {
    const hold = gate();
    const calls = reads("brook", async () => (await hold.promise, HALF()));
    const making = r.provider("Shared", { providerType: "brook" });
    await eventually("the read", () => calls.length === 1);
    const all = [r.usage("Shared"), r.usage("Shared"), r.usage("Shared")];
    hold.resolve();
    await making;
    assert.deepEqual((await Promise.all(all)).map((usage) => usage?.state), ["ok", "ok", "ok"]);
    assert.equal(calls.length, 1);
  });
});

describe("only who may manage a provider", () => {
  let project: string;
  let ben: PagePerson;
  let calls: unknown[];
  before(async () => {
    calls = reads("greenhouse", HALF);
    project = await r.project();
    ben = await r.person("Ben", "admin", project);
    await r.provider("In Orchard", { providerType: "greenhouse" }, { workspace: project });
  });
  const names = async (by: PagePerson) => (await r.read(by)).map(({ name }) => name);
  const role = (person: PagePerson, to: string) => r.place(project, (place, ctx) => place.setRole({ party: { kind: "person", person: person.person }, role: to }, ctx));

  it("sees it: not another person, not a viewer, not an editor", async () => {
    assert.deepEqual(await names(ben), ["In Orchard"]);
    assert.deepEqual(await names(await r.person("Eve", "admin", await r.project())), []);
    assert.deepEqual(await names(await r.person("Vera", "viewer", project)), []);
    assert.deepEqual(await names(await r.person("Ed", "editor", project)), []);
    // They do see the provider: it is its usage they don't.
    assert.equal(await r.place(project, async (place) => place.info.value.name.startsWith("Orchard"), await r.person("Vic", "viewer", project)), true);
  });

  it("and not once the right is taken away, also while the reading is kept", async () => {
    await r.usage("In Orchard");
    const before = calls.length;
    assert.deepEqual(await names(ben), ["In Orchard"]);
    await role(ben, "viewer");
    await eventually("nothing for Ben", async () => (await names(ben)).length === 0);
    assert.equal((await r.usage("In Orchard"))?.state, "ok");
    assert.equal(calls.length, before);
    await role(ben, "admin");
    await eventually("it again", async () => (await names(ben)).length === 1);
  });

  it("and not when the right goes while it is read", async () => {
    const hold = gate();
    calls = reads("greenhouse", async () => (await hold.promise, HALF()));
    ahead(61_000);
    const asked = names(ben);
    await eventually("the read", () => calls.length === 1);
    await role(ben, "viewer");
    const vera = await r.person("Vera 2", "admin", project);
    // Once a role given later holds, so does Ben's.
    await eventually("the roles", async () => (await r.as(vera, async (ctx) => "setRole" in (await ctx.get(Workspace, { workspace: project as never })))));
    hold.resolve();
    assert.deepEqual(await asked, []);
  });

  it("and no agent, nor other server code", async () => {
    for (const principal of [{ kind: "worker", session: "made-up" }, { kind: "server" }] as unknown as PiRoamPrincipal[])
      await assert.rejects(r.as(principal, async (ctx) => (await ctx.get(UsageReader, {})).read({}, ctx)), /only people see/);
  });
});

describe("a key goes only to the provider's own servers", () => {
  it("not when the provider is set to another address, and it isn't even asked for", async () => {
    const calls = reads("orchard", HALF);
    await r.provider("Moved", { providerType: "orchard", address: "https://api.orchard.example.evil.example/v1" });
    assert.deepEqual(await r.usage("Moved"), NONE("otherAddress"));
    assert.deepEqual([calls.length, world.authorized.Moved], [0, undefined]);
    r.change("Moved", { address: "https://api.orchard.example/v1" });
    await eventually("its own address", async () => (await r.usage("Moved"))?.state === "ok");
    // Within the minute, too.
    r.change("Moved", { address: "https://elsewhere.example" });
    await eventually("the other address", async () => (await r.usage("Moved"))?.state === "otherAddress");
    assert.equal(calls.length, 1);
  });

  it("not when the sign-in itself names another", async () => {
    const calls = reads("orchard", HALF);
    await r.provider("Sent away", { providerType: "orchard", authorize: () => ({ auth: { apiKey: "key", baseUrl: "https://elsewhere.example" } }) });
    assert.deepEqual(await r.usage("Sent away"), NONE("otherAddress"));
    assert.equal(calls.length, 0);
  });

  it("not when nobody says which address it goes to", async () => {
    const calls = reads("orchard", HALF);
    await r.provider("Says nothing", { providerType: "orchard", bare: true });
    await r.provider("Says with it", { providerType: "orchard", bare: true, authorize: () => ({ auth: { apiKey: "key", baseUrl: "https://api.orchard.example/v1" } }) });
    await r.provider("With settings", { providerType: "orchard", authorize: () => ({ auth: { apiKey: "key" }, env: { AZURE_OPENAI_BASE_URL: "https://proxy.example" } }) });
    await r.provider("One model elsewhere", { providerType: "orchard", models: [{ id: "m", baseUrl: "https://proxy.example" }] });
    const all = await r.read();
    assert.deepEqual(["Says nothing", "Says with it", "With settings", "One model elsewhere"].map((name) => all.find((each) => each.name === name)?.usage.state), ["unknownAddress", "ok", "unknownAddress", "unknownAddress"]);
    assert.equal(calls.length, 1);
  });

  it("not of a kind that may take its address from the server's environment", async () => {
    for (const type of ["radius", "azure"]) {
      const calls = reads(type, HALF);
      await r.provider(type, { providerType: type, address: `https://api.${type}.example` });
      assert.deepEqual([await r.usage(type), calls.length, world.authorized[type]], [NONE("unknownAddress"), 0, undefined]);
    }
  });

  it("but to the one it is set to, and that one's own for usage", async () => {
    for (const host of ["api.orchard.example", "api.orchard-east.example", "usage.orchard-east.example"]) servers[host] = () => new Response("{}");
    let later: () => Promise<unknown> = async () => {};
    const refused: string[] = [];
    const calls = reads("orchard", async ({ host, request }) => {
      if (host !== "api.orchard-east.example") return HALF();
      await request("/usage");
      await request("https://usage.orchard-east.example/v1", { keyHeader: "x-api-key", headers: { "x-team": "mine", accept: "text/plain" } });
      for (const target of ["https://api.orchard.example/usage", "//elsewhere.example/usage", "http://api.orchard-east.example/usage", "https://api.orchard-east.example:8443/usage", "https://me@api.orchard-east.example/usage"])
        await request(target).catch(() => refused.push(target));
      later = () => request("/usage");
      return HALF();
    });
    await r.provider("East", { providerType: "orchard", address: "https://api.orchard-east.example/v1", authorize: () => ({ auth: { apiKey: "key-of-East", headers: { "x-team": "seven" } } }) });
    assert.equal((await r.usage("East"))?.state, "ok");
    assert.equal(refused.length, 5);
    assert.deepEqual(asked.map(({ url, headers }) => [url, Object.fromEntries(headers)]), [
      ["https://api.orchard-east.example/usage", { authorization: "Bearer key-of-East", "x-team": "seven" }],
      ["https://usage.orchard-east.example/v1", { "x-api-key": "key-of-East", accept: "text/plain", "x-team": "seven" }],
    ]);
    // The reporter never has the key, nor the use of it once it has answered.
    assert.doesNotMatch(inspect(calls, { depth: 10 }), /key-of-East/);
    await assert.rejects(later(), { message: "usage: the request failed" });
    assert.equal(asked.length, 2);
  });

  it("nor along with a redirect, and no answer is read without end", async (t) => {
    let followed = 0;
    const to = createServer((_request, response) => void ((followed += 1), response.end("{}"))).listen(0, "127.0.0.1");
    const from = createServer((request, response) => {
      if (request.url === "/long") return void response.end("x".repeat(300_000));
      if (request.url === "/fine") return void response.end("x".repeat(200_000));
      response.writeHead(302, { location: `http://localhost:${(to.address() as AddressInfo).port}/` }).end();
    }).listen(0, "127.0.0.1");
    t.after(() => [to, from].map((server) => server.close()));
    await Promise.all([to, from].map(async (server) => server.listening || new Promise((resolve) => server.once("listening", resolve))));
    servers["api.orchard.example"] = ({ url }, init) => fetch(`http://127.0.0.1:${(from.address() as AddressInfo).port}${new URL(url).pathname}`, init);
    const said: string[] = [];
    reads("orchard", async ({ request }) => {
      for (const path of ["/moved", "/long", "/fine"]) said.push(await request(path, { keyHeader: "x-api-key" }).then(async (response) => `${(await response.text()).length}`, (error: Error) => error.message));
      return HALF();
    });
    await r.provider("Moves on", { providerType: "orchard" });
    assert.deepEqual([said.slice(0, 3), followed], [["usage: the request failed", "usage: the request failed", "200000"], 0]);
  });

  it("and a local one is asked for nothing", async () => {
    const calls = reads("orchard", HALF);
    await r.provider("Cellar", { providerType: "cellar", address: "http://127.0.0.1:8000/v1" });
    await r.provider("Cellar 2", { providerType: "orchard", address: "http://[::1]:8000" });
    assert.deepEqual([await r.usage("Cellar"), await r.usage("Cellar 2")], [NONE("local"), NONE("local")]);
    assert.deepEqual([calls.length, world.authorized.Cellar, world.authorized["Cellar 2"]], [0, undefined, undefined]);
  });
});

describe("a provider of Pi Roam's own kinds, kept in models.json", () => {
  const kept = (part: string) => eventually(part, async () => (await r.read()).find(({ kind, name }) => `${kind} ${name}`.toLowerCase().includes(part))?.usage);
  it("needs a sign-in in Pi Roam", async () => {
    const calls = reads("anthropic", HALF);
    assert.deepEqual(await kept("anthropic"), NONE("needsSignIn"));
    assert.equal(calls.length, 0);
  });
  it("is local by its address, or one nobody can read", async () => {
    assert.deepEqual([await kept("shed"), await kept("meadow")], [NONE("local"), NONE("noReporter")]);
  });
});

describe("a provider that can't be read", () => {
  it("says so when no plugin reads its type", async () => {
    await r.provider("Unknown", { providerType: "nobody" });
    assert.deepEqual(await r.usage("Unknown"), NONE("noReporter"));
    assert.equal(world.authorized.Unknown, undefined);
  });

  it("whose reporter hangs fails after 8 seconds, holds up no other for longer, and isn't asked again meanwhile", async () => {
    const hold = gate();
    const calls = reads("pond", () => hold.promise);
    const start = performance.now();
    await r.provider("Hangs", { providerType: "pond" });
    const took = performance.now() - start;
    assert.ok(took > 7_500 && took < 20_000, `${took}`);
    assert.deepEqual(await r.usage("Hangs"), NONE("failed"));
    assert.equal(calls[0]!.signal.aborted, true);
    ahead(61_000);
    assert.deepEqual(await r.usage("Hangs"), NONE("failed"));
    assert.equal(calls.length, 1);
    hold.resolve();
    reads("pond", HALF);
    ahead(122_000);
    await eventually("it again", async () => (ahead(Date.now() - now() + 61_000), (await r.usage("Hangs"))?.state === "ok"));
  });

  it("that refuses is asked again when it says, or at once with another sign-in", async () => {
    const calls = reads("meadow", () => ({ refused: 429, retryAfter: "1800" }));
    await r.provider("Refuses", { providerType: "meadow", authorize: () => ({ auth: { apiKey: "one" } }) });
    assert.deepEqual(await r.usage("Refuses"), NONE("refused"));
    ahead(29 * 60_000);
    assert.deepEqual(await r.usage("Refuses"), NONE("refused"));
    assert.equal(calls.length, 1);
    r.change("Refuses", { authorize: () => ({ auth: { apiKey: "two" } }) });
    ahead(29 * 60_000 + 61_000);
    await r.usage("Refuses");
    assert.equal(calls.length, 2);
    const read = reads("meadow", HALF);
    ahead(62 * 60_000);
    assert.equal((await r.usage("Refuses"))?.state, "ok");
    // Once it has told, a refusal leaves that.
    reads("meadow", () => ({ refused: 403 }));
    ahead(64 * 60_000);
    assert.equal((await r.usage("Refuses"))?.state, "old");
    assert.equal(read.length, 1);
  });

  it("isn't asked for a part it refused before that time, while another part answers", async () => {
    servers["api.meadow.example"] = ({ url }) => (url.endsWith("/balance") ? new Response(null, { status: 403, headers: { "retry-after": "3600" } }) : new Response("{}"));
    const left: number[] = [];
    reads("meadow", async ({ request }) => {
      assert.equal((await request("/usage")).status, 200);
      const balance = await request("/balance");
      left.push(Number(balance.headers.get("retry-after")));
      return { note: `Balance: ${balance.status}` };
    });
    const asks = (path: string) => asked.filter(({ url, headers }) => url.endsWith(path) && headers.get("authorization")!.startsWith("Bearer parts")).length;
    await r.provider("In parts", { providerType: "meadow", authorize: () => ({ auth: { apiKey: "parts-one" } }) });
    /** Asks after `minutes`; how often each part was asked by then. */
    const by = async (minutes: number) => {
      ahead(minutes * 60_000);
      assert.equal((await r.usage("In parts"))?.reading?.note, "Balance: 403");
      return [asks("/usage"), asks("/balance")];
    };
    assert.deepEqual([await by(2), await by(4), await by(30)], [[2, 1], [3, 1], [4, 1]]);
    // It hears how long is left.
    assert.ok(left.some((seconds) => seconds > 1_790 && seconds <= 1_800), `${left}`);
    r.change("In parts", { authorize: () => ({ auth: { apiKey: "parts-two" } }) });
    assert.deepEqual([await by(32), await by(90), await by(93)], [[5, 2], [6, 2], [7, 3]]);
  });

  it("fails, not refuses, when its server is broken", async () => {
    reads("orchard", () => ({ refused: 503 }));
    await r.provider("Broken", { providerType: "orchard" });
    assert.deepEqual(await r.usage("Broken"), NONE("failed"));
  });

  it("never tells what was thrown, on the page or in a log", async (t) => {
    const text = written(t);
    servers["api.orchard.example"] = echo;
    reads("orchard", async ({ request }) => {
      const said = await (await request("/usage")).text();
      throw Object.assign(new Error(`401 for ${said}`), { cause: said });
    });
    await r.provider("Tells", { providerType: "orchard", authorize: () => ({ auth: { apiKey: "sk-secret-1", headers: { authorization: "Bearer sk-secret-2" } } }) });
    await r.provider("Tells too", { providerType: "orchard", authorize: () => { throw new Error("no refresh with sk-secret-3"); } });
    const all = JSON.stringify(await r.read());
    assert.deepEqual([await r.usage("Tells"), await r.usage("Tells too")], [NONE("failed"), NONE("failed")]);
    for (const where of [all, text(), r.errors().map((error) => inspect(error, { depth: 10 })).join("\n")]) assert.doesNotMatch(where, /sk-secret/);
  });

  it("fails on an answer that is none, or that has the key in it", async () => {
    reads("orchard", () => ({ windows: "all" }));
    await r.provider("Rubbish", { providerType: "orchard" });
    assert.deepEqual(await r.usage("Rubbish"), NONE("failed"));
    servers["api.orchard.example"] = echo;
    reads("orchard", async ({ request }) => ({ note: `You are ${await (await request("/usage")).text()}` }));
    ahead(61_000);
    assert.deepEqual(await r.usage("Rubbish"), NONE("failed"));
  });

  it("keeps its earlier reading for a day, with its time", async () => {
    reads("orchard", HALF);
    await r.provider("Was read", { providerType: "orchard" });
    const { reading } = (await r.usage("Was read"))!;
    reads("orchard", () => Promise.reject(new Error("down")));
    ahead(61_000);
    assert.deepEqual(await r.usage("Was read"), { state: "old", reading });
    ahead(86_500_000);
    assert.deepEqual(await r.usage("Was read"), NONE("failed"));
  });

  it("asks for another sign-in, and reads with the new one at once", async () => {
    reads("orchard", HALF);
    await r.provider("Signed out", { providerType: "orchard" });
    assert.equal((await r.usage("Signed out"))?.state, "ok");
    r.change("Signed out", { status: "signInAgain", authorize: () => { throw new Error("ended"); } });
    await eventually("the words", async () => (await r.usage("Signed out"))?.state === "signInAgain");
    r.change("Signed out", { status: "signedIn", authorize: () => ({ auth: { apiKey: "another" } }) });
    await eventually("the reading", async () => (await r.usage("Signed out"))?.state === "ok");
  });

  it("never shows the numbers of the account before", async () => {
    reads("orchard", () => ({ windows: [{ ...HALF().windows[0], usedPercent: 91 }] }));
    await r.provider("Two accounts", { providerType: "orchard", authorize: () => ({ auth: { apiKey: "account-one" } }) });
    const { reading } = (await r.usage("Two accounts"))!;
    assert.equal(reading?.windows[0]?.usedPercent, 91);
    reads("orchard", () => Promise.reject(new Error("refused")));
    // It can't be told whose sign-in it is now.
    r.change("Two accounts", { authorize: () => { throw new Error("locked"); } });
    ahead(61_000);
    assert.deepEqual(await r.usage("Two accounts"), NONE("failed"));
    r.change("Two accounts", { authorize: () => ({ auth: { apiKey: "account-one" } }) });
    ahead(122_000);
    assert.deepEqual(await r.usage("Two accounts"), { state: "old", reading });
    r.change("Two accounts", { authorize: () => ({ auth: { apiKey: "account-two" } }) });
    ahead(183_000);
    assert.deepEqual(await r.usage("Two accounts"), NONE("failed"));
  });

  it("is asked for its sign-in once a minute, also when that leads nowhere", async () => {
    const needs = () => { throw Object.assign(new Error("made up"), { code: "pi.providers.needs-model" }); };
    await r.provider("Asked needs", { providerType: "orchard", authorize: needs });
    await r.provider("Asked other", { providerType: "orchard", authorize: () => ({ auth: { apiKey: "key", baseUrl: "https://elsewhere.example" } }) });
    await r.provider("Asked again", { providerType: "orchard", status: "signInAgain", authorize: () => { throw new Error("ended"); } });
    const names = ["Asked needs", "Asked other", "Asked again"];
    for (let count = 0; count < 20; count += 1) await r.read();
    const all = await r.read();
    assert.deepEqual(names.map((name) => all.find((each) => each.name === name)?.usage.state), ["ownSettings", "otherAddress", "signInAgain"]);
    assert.deepEqual(names.map((name) => world.authorized[name]), [1, 1, 1]);
    ahead(61_000);
    await r.read();
    assert.deepEqual(names.map((name) => world.authorized[name]), [2, 2, 1]);
  });

  it("says so when asking for the sign-in is what ends it", async () => {
    await r.provider("Runs out", { providerType: "orchard", authorize: () => {
      r.change("Runs out", { status: "signInAgain" });
      throw new Error("revoked");
    } });
    assert.deepEqual(await r.usage("Runs out"), NONE("signInAgain"));
  });
});

describe("a reporter whose plugin goes away", () => {
  it("takes its readings with it, and brings them back", async () => {
    const calls = reads("orchard", HALF);
    await r.provider("Comes and goes", { providerType: "orchard" });
    assert.equal((await r.usage("Comes and goes"))?.state, "ok");
    await r.turn(REPORTERS, false);
    assert.deepEqual(await r.usage("Comes and goes"), NONE("noReporter"));
    await r.turn(REPORTERS, true);
    const before = calls.length;
    assert.equal((await r.usage("Comes and goes"))?.state, "ok");
    assert.ok(calls.length > before);
  });
});

it("a provider whose plugin goes while it is read takes no other's usage along", async () => {
  const hold = gate();
  const calls = reads("orchard", async () => {
    await hold.promise;
    throw new Error("down");
  });
  ahead(61_000);
  const all = r.read();
  await eventually("the read", () => calls.length > 0);
  await r.turn(MADE_UP, false);
  hold.resolve();
  assert.deepEqual((await all).find(({ name }) => name.toLowerCase().includes("shed"))?.usage, NONE("local"));
});

it("says so when Pi Roam doesn't list the providers in time", async (t) => {
  const { timeout } = AbortSignal;
  t.mock.method(AbortSignal, "timeout", (ms: number) => (ms === 5_000 ? AbortSignal.abort() : timeout.call(AbortSignal, ms)));
  await assert.rejects(r.read(), /didn't list the providers in time/);
});

it("nothing here went to the internet", async () => {
  assert.deepEqual(wentOut, []);
  // An address nobody has: the lock on the door holds.
  await assert.rejects(fetch("http://192.0.2.1/"));
  assert.deepEqual(wentOut, ["192.0.2.1"]);
});
