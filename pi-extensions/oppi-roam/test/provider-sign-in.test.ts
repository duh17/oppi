import assert from "node:assert/strict";
import { generateKeyPairSync, type KeyObject, sign } from "node:crypto";
import { readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import type { AddressInfo } from "node:net";
import { join } from "node:path";
import { after, afterEach, before, describe, it, mock } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, type ThingListRow, ThingsList, until as untilWatch } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ModelProvider } from "@earendil-works/pi-roam/v1/providers";
import { FileVaultKind } from "@earendil-works/pi-roam/v1/secrets";
import { OneThing, ServerCommands, ServerRuntime, ThingKinds } from "@earendil-works/pi-roam/v1/server";
import { CredentialSignIns } from "@earendil-works/pi-roam/v1/server/auth";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { owner, type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import type { DevicePublicKey, JsonRecord } from "../core/oppi.js";
import { PairedPhones } from "../phone/phones.ts";
import { ProviderSignIns } from "../phone/provider-sign-in.ts";
import { BASE } from "../plugin.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

// Scripted phones sign in to model providers by the app's own calls, on a real Pi Roam, through its own sign-ins and make.
// The providers' services are made up: they answer in place of the network, which no test reaches.

let pi: Roam;
let ann: PagePerson;
let shop: string;
let gate = 0;
const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const until = async <T>(what: string, is: () => T | Promise<T>): Promise<Exclude<NonNullable<T>, false>> => {
  for (const end = Date.now() + 20_000; ; await wait(20)) {
    const found = await is();
    if (found) return found as Exclude<NonNullable<T>, false>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};

// The made-up services, by host and path. Each says what it was sent.
type Service = (sent: Record<string, string>) => { status?: number; body: object };
const services = new Map<string, Service>();
const sent: { readonly to: string; readonly body: string }[] = [];
const network = globalThis.fetch;
/** Everything that came back to a phone, and everything this process wrote: no key and no code may be in either. */
const heard: string[] = [];
const written: string[] = [];

before(async () => {
  globalThis.fetch = (async (input: Parameters<typeof fetch>[0], init?: RequestInit) => {
    const url = new URL(typeof input === "string" || input instanceof URL ? input : input.url);
    if (["127.0.0.1", "localhost"].includes(url.hostname)) return network(input, init);
    const body = String(init?.body ?? "");
    sent.push({ to: url.host + url.pathname, body });
    const service = services.get(url.host + url.pathname) ?? services.get(url.pathname);
    if (service === undefined) throw new Error(`No test reaches ${url.host}`);
    const given = body.startsWith("{") ? (JSON.parse(body) as Record<string, string>) : Object.fromEntries(new URLSearchParams(body));
    const { status = 200, body: answer } = service(given);
    return Response.json(answer, { status });
  }) as typeof fetch;
  for (const name of ["log", "info", "warn", "error", "debug"] as const) {
    const own = console[name].bind(console);
    mock.method(console, name, (...words: unknown[]) => {
      written.push(words.map((each) => (each instanceof Error ? `${each.stack}` : typeof each === "string" ? each : JSON.stringify(each))).join(" "));
      own(...words);
    });
  }
  pi = await roam();
  ann = await owner(pi.server, context);
  shop = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Shop", input: { folder: pi.server.home } }, ctx))).workspace;
  await pi.server.host.root(async (ctx) => void (await untilWatch((await ctx.get(OneThing, { kind: FileVaultKind.name })).thing, (id) => id !== "", ctx)), context);
  const free = createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => free.once("listening", resolve));
  gate = (free.address() as AddressInfo).port;
  await new Promise((resolve) => free.close(resolve));
  writeFileSync(join(pi.server.dataDir, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port: gate, pages: true }), { mode: 0o600 });
  await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
  phone = await paired("Ann's iPhone");
});
after(async () => {
  await pi.close();
  globalThis.fetch = network;
  // A provider's refusal is the log's, by its code alone.
  assert.deepEqual(pi.errors(), []);
});

const signature = (key: KeyObject, lines: readonly unknown[]) => sign("sha256", Buffer.from(lines.join("\n")), { key, dsaEncoding: "ieee-p1363" }).toString("base64url");
const keys = () => {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
  return { key: privateKey, jwk: { kty, crv, x, y } as DevicePublicKey };
};
const invite = async (): Promise<string> => {
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await until("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const envelope = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  return JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString()).pairingToken;
};

type Row = { id: string; name: string; authenticated: boolean; supportsApiKey: boolean; oauth?: JsonRecord; credentialType?: string; needsSignIn?: boolean; signInNote?: string; suggested?: boolean; signIn?: Named };
type Named = { place: { id: string; title: string }; kind: string; thing?: string; address?: string };
type Status = { providers: Row[]; adding?: { place: { id: string; title: string }; providers: Row[] } };
type Flow = { flowId: string; status: string; error?: string; lastProgress?: string; auth?: { url: string; instructions?: string }; prompt?: { id: string; message: string; secret?: boolean; allowEmpty?: boolean; options?: { id: string; label: string }[] } };
/** What the app signs, line by line. */
const linesOf = (who: string, device: string, server: string, { place, kind, thing, address }: Named, method: string, nonce: string): unknown[] => [
  "oppi-provider-sign-in-v1", thing ? "again" : "add", who, device, server, place.id, kind, thing ?? "none", method, address ?? "none", nonce,
];

/** A phone's calls; `by`: a paired one that lets it in. */
let addresses = 0;
type Asks = (method: string, path: string, body?: object | string) => Promise<{ status: number; json: any }>;
async function paired(deviceName: string, by?: { readonly own: ReturnType<typeof keys>; readonly call: Asks }) {
  const own = keys();
  const from = `100.64.1.${(addresses += 1)}`;
  let token = "";
  const call = async (method: string, path: string, body?: object | string, { bearer = token, at = `http://127.0.0.1:${pi.server.port}${BASE}`, more = {} }: { bearer?: string; at?: string; more?: Record<string, string> } = {}) => {
    const answer = await network(`${at}${path}`, {
      method,
      headers: { "content-type": "application/json", "x-oppi-from": from, ...(bearer ? { authorization: `Bearer ${bearer}` } : {}), ...more },
      ...(body === undefined ? {} : { body: typeof body === "string" ? body : JSON.stringify(body) }),
    });
    const text = await answer.text();
    heard.push(text);
    let json: any;
    try {
      json = JSON.parse(text);
    } catch {}
    return { status: answer.status, json, answer };
  };
  let pairing = await call("POST", "/pair", { pairingToken: await invite(), deviceName, devicePublicKey: own.jwk });
  if (pairing.status === 202 && by) {
    const { approvalId, pendingToken } = pairing.json;
    const waiting = (await by.call("GET", "/auth/pairing-approvals")).json.approvals.find(({ id }: JsonRecord) => id === approvalId);
    const yes = sign("sha256", Buffer.from(`oppi:pair-approve:v1.${approvalId}.${waiting.keyThumbprint}`), { key: by.own.key, dsaEncoding: "ieee-p1363" }).toString("base64url");
    assert.equal((await by.call("POST", `/auth/pairing-approvals/${approvalId}/approve`, { signature: yes })).status, 200);
    pairing = await call("POST", "/pair/approval-status", { approvalId, pendingToken });
  }
  assert.equal(pairing.status, 200);
  token = pairing.json.accessToken;
  const device: string = pairing.json.deviceId;
  const server: string = (await call("GET", "/server/info")).json.identity.fingerprint;
  const challenge = (signIn: Named, method: string) => call("POST", "/provider-auth/challenge", { signIn, method });
  const status = async (place?: string): Promise<Status> => (await call("GET", `/provider-auth/status?endpoints=1&signIn=1${place ? `&place=${place}` : ""}`)).json;
  return {
    device,
    own,
    server,
    call,
    challenge,
    status,
    get token() {
      return token;
    },
    /** What the app has of a provider that can be added in `place`. */
    adding: async (id: string, place?: string): Promise<Named> => (await status(place)).adding!.providers.find((row) => row.id === id)!.signIn!,
    /** Starts a sign-in as the app does. */
    start: async (signIn: Named, method: string) => {
      const asked = await challenge(signIn, method);
      if (asked.status !== 200) return asked;
      const { nonce, person: who } = asked.json;
      return call("POST", "/provider-auth/flows", { signIn, method, nonce, signature: signature(own.key, linesOf(who, device, server, signIn, method, nonce)) });
    },
    flow: async (id: string): Promise<Flow> => (await call("GET", `/provider-auth/flows/${id}`)).json.flow,
    answer: async ({ flowId, prompt, status: at }: Flow, value: string): Promise<Flow> => {
      const [path, field] = at === "awaiting_manual_code" ? ["manual-code", "input"] : ["prompt-response", "value"];
      const { json, status } = await call("POST", `/provider-auth/flows/${flowId}/${path}`, { [field]: value, prompt: prompt?.id });
      assert.equal(status, 200, JSON.stringify(json));
      return json.flow;
    },
  };
}
type Phone = Awaited<ReturnType<typeof paired>>;
let phone: Phone;

const started = async (id: string, method: string, { place, by = phone }: { place?: string; by?: Phone } = {}): Promise<Flow> => {
  const { status, json } = await by.start(await by.adding(id, place), method);
  assert.equal(status, 201, JSON.stringify(json));
  return json.flow;
};
/** The flow once it is over. */
const over = (flow: Flow, by = phone) =>
  until(`the end of ${flow.flowId.slice(0, 6)}`, async () => {
    const now = await by.flow(flow.flowId);
    return ["completed", "failed", "cancelled", "expired"].includes(now.status) && now;
  });
const providers = (at = GLOBAL, who = ann): Promise<readonly ThingListRow[]> =>
  pi.as(who, async (ctx) => (await untilWatch((await ctx.get(ThingsList, { workspace: at as never, kind: ModelProvider.name, from: "" })).list, () => true, ctx)).rows);
const names = async (at?: string) => (await providers(at)).filter(({ from }) => from === null).map(({ kind, name }) => `${kind.slice("pi.providers.".length)} ${name}`);
const remove = (thing: string, at = GLOBAL) => pi.at(ann, at, (held, ctx) => held.removeThing({ thing }, ctx));
/** Each test leaves no provider and no attempt behind. */
afterEach(async () => {
  for (const at of [shop, GLOBAL]) for (const { thing, from } of await providers(at)) if (from === null) await remove(thing, at);
});
const attempt = (who = ann) => pi.server.host.root(async (ctx) => (await ctx.get(CredentialSignIns, { person: who.person })).attempt.value, context);
/** Every file of the Pi, and what came back or was written. */
const holds = (words: string): string[] => {
  const files = (dir: string): string[] =>
    readdirSync(dir).flatMap((name) => {
      const at = join(dir, name);
      const is = statSync(at, { throwIfNoEntry: false });
      return is?.isDirectory() ? files(at) : is?.isFile() ? [at] : [];
    });
  return [
    ...files(pi.server.dataDir).filter((file) => readFileSync(file).includes(words)),
    ...(heard.some((each) => each.includes(words)) ? ["an answer to a phone"] : []),
    ...(written.some((each) => each.includes(words)) ? ["the log"] : []),
    ...(JSON.stringify(pi.server.errors, (_key, value: unknown) => (value instanceof Error ? { message: value.message, stack: value.stack } : value))?.includes(words) ? ["an error"] : []),
  ];
};

it("says what the app may offer, and tells an app from before what it always did", async () => {
  const { capabilities, features } = (await phone.call("GET", "/server/info")).json;
  // An app that can't sign goes by the switch, and offers nothing that would be refused.
  assert.deepEqual([capabilities.providerSignIn, features.providerAuth], [{ version: 1 }, false]);
  const { providers: none, adding } = await phone.status();
  assert.deepEqual([none, adding?.place.title], [[], "Global"]);
  const row = (id: string) => adding!.providers.find((each) => each.id === id)!;
  assert.deepEqual(row("anthropic"), {
    id: "anthropic", name: "Anthropic", authenticated: false, supportsApiKey: true, suggested: true,
    oauth: { flowType: "oauth", supportsServerBrowserLaunch: false, supportsPhoneBrowserLaunch: true, supportsManualCodeInput: true, mayPromptForInput: true },
    signIn: { place: adding!.place, kind: "pi.providers.anthropic" },
  });
  assert.equal((row("openai").oauth?.presentation as JsonRecord).actionTitle, "Continue with ChatGPT");
  assert.deepEqual([row("groq").oauth, row("groq").supportsApiKey, row("openai-codex").supportsApiKey], [undefined, true, false]);
  assert.equal(adding!.providers.some(({ signIn }) => signIn?.kind === "pi.providers.compatible"), false);
  for (const query of ["", "?endpoints=1"]) assert.deepEqual((await phone.call("GET", `/provider-auth/status${query}`)).json, { providers: [] });
});

it("adds a provider by its key, in Global, with its models there at once, and keeps the key nowhere", async () => {
  const key = "made-up-orchard-key";
  const flow = await started("anthropic", "api_key");
  assert.deepEqual([flow.status, flow.prompt?.message, flow.prompt?.secret], ["awaiting_prompt", "Enter Anthropic API key", true]);
  assert.equal((await phone.call("GET", "/models")).json.models.length, 0);
  const done = await phone.answer(flow, `  ${key}\n`);
  assert.equal((await over(done)).status, "completed");
  assert.deepEqual([await names(), await names(shop)], [["anthropic Anthropic"], []]);
  const { models } = (await phone.call("GET", "/models")).json;
  assert.ok(models.length > 3 && models.every(({ provider }: JsonRecord) => provider === "anthropic"));
  const [row] = (await phone.status()).providers;
  assert.deepEqual([row?.id, row?.credentialType, row?.supportsApiKey, row?.signIn?.place.title, typeof row?.signIn?.thing], ["anthropic", "api_key", true, "Global", "string"]);
  // Pi Roam sends the very key, and nobody else has it.
  const [{ thing }] = (await providers()) as [ThingListRow];
  const given = await pi.server.host.root(async (ctx) => {
    const { contract } = (await pi.server.host.registry(ThingKinds, context)).value.get("pi.providers.anthropic" as never)!.value;
    return ((await ctx.get(contract as never, { workspace: GLOBAL, thing } as never)) as any).authorize({}, ctx);
  }, context);
  assert.equal(given.auth.apiKey, key);
  assert.deepEqual(holds(key), []);
  assert.ok(holds("Enter Anthropic API key").length > 0 && holds("pi.providers.anthropic").some((file) => file.includes("/")), "it looks in the right places");
  assert.equal(await attempt(), null, "nothing is left to take up");
  // For an app from before, it is a provider like one signed in to on the computer.
  assert.deepEqual((await phone.call("GET", "/provider-auth/status?endpoints=1")).json, { providers: [{ id: "anthropic", name: "Anthropic", supportsApiKey: false, authenticated: true }] });
});

it("asks all a provider wants to know, one after the other, each answer for its own question", async () => {
  const [key, account] = ["made-up-cloud-key", "account-4711"];
  const first = await started("cloudflare-ai-gateway", "api_key", { place: shop });
  assert.equal((await phone.call("POST", `/provider-auth/flows/${first.flowId}/prompt-response`, { value: "  ", prompt: first.prompt?.id })).status, 400);
  const second = await phone.answer(first, key);
  assert.deepEqual([second.prompt?.message, second.prompt?.secret, second.prompt?.allowEmpty], ["Enter Cloudflare account ID", undefined, true]);
  // The key sent twice, as by a second tap, never becomes the answer to what is asked by now.
  for (const prompt of [first.prompt?.id, undefined]) assert.equal((await phone.call("POST", `/provider-auth/flows/${first.flowId}/prompt-response`, { value: key, prompt })).status, 409);
  const third = await phone.answer(second, account);
  assert.equal(third.prompt?.message, "Enter Cloudflare AI Gateway ID");
  assert.equal((await over(await phone.answer(third, "gate"))).status, "completed");
  // Started from a project, it is that project's.
  assert.deepEqual([await names(), await names(shop)], [[], ["cloudflare-ai-gateway Cloudflare AI Gateway"]]);
  assert.deepEqual([(await phone.status()).providers.length, (await phone.status(shop)).providers[0]?.signIn?.place.title], [0, "Shop"]);
  assert.deepEqual(holds(key), []);
});

describe("in the phone's browser", () => {
  const TOKENS = "platform.claude.com/v1/oauth/token";
  const access = "at-orchard-access-5566";
  /** Up to the paste: the way, then the page and the question for the address it ends on. */
  const opened = async () => {
    const ways = await started("anthropic", "oauth");
    assert.deepEqual([ways.prompt?.message, ways.prompt?.options?.map(({ label }) => label)], ["How do you want to sign in?", ["Sign in with your browser", "Paste a code instead"]]);
    const flow = await phone.answer(ways, "browser");
    const page = new URL(flow.auth!.url);
    return { flow, state: page.searchParams.get("state")!, back: page.searchParams.get("redirect_uri")! };
  };

  it("takes the address of the page that can't load, as Pi Roam's own form asks for it", async () => {
    services.set(TOKENS, () => ({ body: { access_token: access, refresh_token: "rt-orchard-7788", expires_in: 3600 } }));
    for (const paste of [(back: string, state: string) => `${back}?code=code-orchard-1&state=${state}`, (_back: string, state: string) => `code=code-orchard-2&state=${state}`]) {
      const { flow, state, back } = await opened();
      assert.equal(flow.status, "awaiting_manual_code");
      assert.match(flow.prompt?.message ?? "", /^After signing in, your browser shows a page that can't load \(localhost:\d+\)\. Copy that page's address and paste it here\.$/);
      assert.equal((await over(await phone.answer(flow, paste(back, state)))).status, "completed");
    }
    assert.deepEqual(sent.filter(({ to }) => to === TOKENS).map(({ body }) => JSON.parse(body).code), ["code-orchard-1", "code-orchard-2"]);
    assert.deepEqual(await names(), ["anthropic Anthropic", "anthropic Anthropic"]);
    assert.equal((await phone.status()).providers[0]?.credentialType, "oauth");
    for (const words of ["code-orchard", access, "rt-orchard"]) assert.deepEqual(holds(words), [], words);
  });

  it("says in plain words what went wrong, adds nothing then, and passes on no word of the provider's", async () => {
    const wrong = await opened();
    const old = await over(await phone.answer(wrong.flow, `${wrong.back}?code=x&state=another`));
    assert.deepEqual([old.status, old.error], ["failed", "That address is from an earlier attempt to sign in. Try again, then paste the address your browser ends on. Nothing was added."]);
    services.set(TOKENS, () => ({ status: 400, body: { error: "token-orchard-in-an-error" } }));
    const refused = await opened();
    const no = await over(await phone.answer(refused.flow, `${refused.back}?code=code-orchard-3&state=${refused.state}`));
    assert.match(no.error ?? "", /^Signing in to Anthropic didn't finish\. Try signing in again\. Nothing was added\./);
    assert.deepEqual([await names(), holds("token-orchard"), holds("code-orchard-3")], [[], [], []]);
  });

  it("makes an address of a code pasted alone, for a provider that wants the address", async () => {
    let code: string | undefined;
    services.set("/v1/oauth", () => ({ body: { authorizationEndpoint: "https://sign-in.example/authorize" } }));
    services.set("/v1/oauth/token", (given) => ((code = given.code), { status: 400, body: {} }));
    const flow = await phone.answer(await started("radius", "oauth"), "browser");
    assert.equal(flow.status, "awaiting_manual_code");
    const state = new URL(flow.auth!.url).searchParams.get("state");
    await over(await phone.answer(flow, `code-plum-1#${state}`));
    assert.equal(code, "code-plum-1");
  });

  it("opens no page that isn't safe, whoever names it", async () => {
    services.set("github.com/login/device/code", () => ({ body: { device_code: "dc", user_code: "PLUM-1", verification_uri: "http://sign-in.example/device", expires_in: 600, interval: 30 } }));
    const flow = await started("github-copilot", "oauth");
    // A question of its own kind: an address the person may leave out.
    assert.deepEqual([flow.prompt?.message, flow.prompt?.allowEmpty], ["Your GitHub Enterprise address. Leave it empty for github.com.", true]);
    const end = await phone.answer(flow, "");
    assert.deepEqual([end.status, end.error, end.auth, await attempt()], ["failed", "GitHub Copilot named a sign-in page that isn't safe to open. Nothing was added.", undefined, null]);
  });

  it("signs in by a code of the provider's", async () => {
    let asked = 0;
    services.set("auth.x.ai/oauth2/device/code", () => ({ body: { device_code: "dc-orchard", user_code: "PEAR-1234", verification_uri: "https://sign-in.example/device", expires_in: 600, interval: 1 } }));
    services.set("auth.x.ai/oauth2/token", () => ((asked += 1) < 2 ? { status: 400, body: { error: "authorization_pending" } } : { body: { access_token: "at-pear", refresh_token: "rt-pear", expires_in: 3600 } }));
    const flow = await started("xai", "oauth");
    assert.deepEqual([flow.status, flow.auth], ["awaiting_external", { url: "https://sign-in.example/device", instructions: "Enter code PEAR-1234" }]);
    assert.equal((await over(flow)).status, "completed");
    assert.deepEqual(await names(), ["xai xAI"]);
    services.set("auth.x.ai/oauth2/token", () => ({ status: 400, body: { error: "expired_token" } }));
    const late = await over(await started("xai", "oauth"));
    assert.deepEqual([late.status, late.error], ["failed", "The code ran out before you signed in. Try again for a new code. Nothing was added."]);
  });
});

/** Changes Groq provider `thing` as its owner does in its Settings. */
const change = (thing: string, work: (held: any, ctx: Ctx) => Promise<unknown>) =>
  pi.as(ann, async (ctx) => {
    const { contract } = (await pi.server.host.registry(ThingKinds, context)).value.get("pi.providers.groq" as never)!.value;
    await work(await ctx.get(contract as never, { workspace: GLOBAL, thing } as never), ctx as Ctx);
  });
const configure = (thing: string, baseUrl: string) => change(thing, (held, ctx) => held.setConnection({ baseUrl }, ctx));

describe("signing in again", () => {
  const add = async (id: string, key: string) => assert.equal((await over(await phone.answer(await started(id, "api_key"), key))).status, "completed");

  it("replaces the key of the very provider, and makes none", async () => {
    await add("groq", "gsk-first-1111");
    const [row] = (await phone.status()).providers;
    const { status, json } = await phone.start(row!.signIn!, "api_key");
    assert.equal(status, 201);
    assert.equal((await over(await phone.answer(json.flow, "gsk-second-2222"))).status, "completed");
    assert.equal((await phone.status()).providers[0]?.signIn?.thing, row!.signIn!.thing);
    assert.deepEqual([await names(), holds("gsk-second")], [["groq Groq"], []]);
  });

  it("names the address its key goes to, and never sends it to one that came since", async () => {
    await add("groq", "gsk-first-1111");
    const [{ thing }] = (await providers()) as [ThingListRow];
    await configure(thing, "https://proxy.example/v1");
    const row = await until("the address", async () => (await phone.status()).providers.find((each) => each.signIn?.address));
    // A new address took the key away: Pi Roam's own rule.
    assert.deepEqual([row.signIn?.address, row.needsSignIn], ["https://proxy.example/v1", true]);
    const plain = { ...row.signIn!, address: undefined } as unknown as Named;
    assert.equal((await phone.start(plain, "api_key")).status, 409, "without a word of the address");
    const early = await phone.challenge(row.signIn!, "api_key");
    const running = (await phone.start(row.signIn!, "api_key")).json.flow as Flow;
    await configure(thing, "https://elsewhere.example/v1");
    const { nonce, person: who } = early.json;
    const signedBefore = { signIn: row.signIn!, method: "api_key", nonce, signature: signature(phone.own.key, linesOf(who, phone.device, phone.server, row.signIn!, "api_key", nonce)) };
    assert.equal((await phone.call("POST", "/provider-auth/flows", signedBefore)).status, 409);
    const end = await over(await phone.answer(running, "gsk-third-3333"));
    assert.equal(end.status, "failed");
    assert.equal((await phone.status()).providers[0]?.needsSignIn, true, "the key went nowhere");
  });
});

describe("a model with an address of its own", () => {
  const model = (thing: string, baseUrl?: string) =>
    change(thing, (held, ctx) => held.setModel({ model: "plum", definition: { id: "plum", api: "openai-completions", ...(baseUrl ? { baseUrl } : {}) } }, ctx));
  const NOTE = "Sign in to it in Pi Roam on your computer: one of its models has another address.";

  it("takes the sign-in away from the phone, for its key would go there unseen, and says where it is", async () => {
    assert.equal((await over(await phone.answer(await started("groq", "api_key"), "gsk-first-1111"))).status, "completed");
    const [{ thing }] = (await providers()) as [ThingListRow];
    const row = async () => (await phone.status()).providers[0]!;
    const before = (await row()).signIn!;
    assert.equal((await row()).signInNote, undefined);
    const early = (await phone.challenge(before, "api_key")).json;
    // One that takes the provider's own address changes nothing.
    await model(thing);
    assert.ok((await row()).signIn);
    const running = (await phone.start(before, "api_key")).json.flow as Flow;
    await model(thing, "https://elsewhere.example/v1");
    const now = await until("the note", async () => ((await row()).signInNote ? row() : undefined));
    assert.deepEqual([now.signInNote, now.signIn, now.supportsApiKey, now.needsSignIn], [NOTE, undefined, false, true]);
    assert.equal((await phone.challenge(before, "api_key")).status, 409);
    const signedBefore = { signIn: before, method: "api_key", nonce: early.nonce, signature: signature(phone.own.key, linesOf(early.person, phone.device, phone.server, before, "api_key", early.nonce)) };
    assert.equal((await phone.call("POST", "/provider-auth/flows", signedBefore)).status, 409);
    const end = await over(await phone.answer(running, "gsk-second-2222"));
    assert.equal(end.status, "failed", "one that was started before it");
    assert.match(end.error ?? "", /^Pi Roam didn't take this sign-in: something about it changed meanwhile/);
    assert.equal((await row()).needsSignIn, true, "the key went nowhere");
    assert.equal(await attempt(), null);
    // The provider's own address set to the same: there is one again, and it is shown.
    await configure(thing, "https://elsewhere.example/v1");
    assert.equal((await until("one address", async () => (await row()).signIn)).address, "https://elsewhere.example/v1");
  });
});

describe("starts nothing", () => {
  let signIn: Named;
  let second: Phone;
  before(async () => {
    signIn = await phone.adding("groq");
    second = await paired("Ann's iPad", phone);
  });
  afterEach(async () => {
    assert.deepEqual([await names(), await names(shop), await attempt()], [[], [], null]);
  });
  const post = (body: object, by = phone) => by.call("POST", "/provider-auth/flows", { signIn, method: "api_key", ...body });
  const given = async (by = phone, what = signIn) => (await by.challenge(what, "api_key")).json as { nonce: string; person: string };

  it("by an access token alone, or a signature of another key", async () => {
    const { nonce, person: who } = await given();
    assert.equal((await post({})).status, 403);
    assert.equal((await post({ nonce })).status, 403);
    for (const own of [keys(), second.own]) {
      const other = await given();
      assert.equal((await post({ nonce: other.nonce, signature: signature(own.key, linesOf(who, phone.device, phone.server, signIn, "api_key", other.nonce)) })).status, 403);
    }
    for (const path of ["/provider-auth/challenge", "/provider-auth/flows"]) assert.equal((await phone.call("POST", path, { signIn, method: "api_key" }, { bearer: "" })).status, 401);
    // The way an Oppi server takes them, without a signature, isn't there.
    for (const [method, path] of [["PUT", "/provider-auth/api-key"], ["DELETE", "/provider-auth/anthropic"]] as const) assert.equal((await phone.call(method, path, { providerId: "anthropic", key: "x" })).status, 404);
    assert.equal((await phone.call("POST", "/provider-auth/flows", { providerId: "anthropic", launchMode: "phone_browser" })).status, 403);
  });

  it("by a signature for anything else", async () => {
    const swaps: [string, number, unknown][] = [
      ["another purpose", 0, "oppi-web-page-v1"], ["signing in again", 1, "again"], ["another person", 2, "p"], ["another phone", 3, second.device], ["another Pi", 4, "sha256:other"],
      ["another place", 5, shop], ["another kind", 6, "pi.providers.xai"], ["another provider", 7, "t"], ["another way", 8, "oauth"], ["another address", 9, "https://elsewhere.example"], ["another challenge", 10, "n"],
    ];
    for (const [what, at, value] of swaps) {
      const { nonce, person: who } = await given();
      assert.equal((await post({ nonce, signature: signature(phone.own.key, linesOf(who, phone.device, phone.server, signIn, "api_key", nonce).with(at, value)) })).status, 403, what);
    }
    assert.equal(linesOf("p", "d", "s", signIn, "api_key", "n").length, swaps.length, "each line is covered");
  });

  it("by a challenge that was used, is too old, or was for something or somebody else", async () => {
    const right = ({ nonce, person: who }: { nonce: string; person: string }, what = signIn) => ({ nonce, signature: signature(phone.own.key, linesOf(who, phone.device, phone.server, what, "api_key", nonce)) });
    const used = right(await given());
    const { json, status } = await post(used);
    assert.equal(status, 201);
    await phone.call("POST", `/provider-auth/flows/${json.flow.flowId}/cancel`, {});
    assert.equal((await post(used)).status, 403);
    // One wrong try uses it up.
    const once = right(await given());
    assert.equal((await post({ ...once, signature: "x" })).status, 403);
    assert.equal((await post(once)).status, 403);
    const old = right(await given());
    mock.timers.enable({ apis: ["Date"], now: Date.now() + 61_000 });
    try {
      assert.equal((await post(old)).status, 403);
    } finally {
      mock.timers.reset();
    }
    const theirs = await given(second);
    assert.equal((await post(right(theirs))).status, 403);
    assert.equal((await second.call("POST", "/provider-auth/flows", { signIn, method: "api_key", ...right(await given()) })).status, 403);
    // Signed for one thing, sent for another.
    const there = await phone.adding("groq", shop);
    assert.equal((await post({ ...right(await given()), signIn: there })).status, 409);
    assert.equal((await post({ ...right(await given()), signIn: await phone.adding("mistral") })).status, 409);
    assert.equal((await post({ ...right(await given()), method: "oauth" })).status, 409);
    // The challenges of the phone's other signatures are none of these.
    const page = (await phone.call("POST", "/auth/approval-key/challenge", {})).json;
    assert.equal((await post(right(page))).status, 403);
  });

  it("for what isn't offered, or no sound request, and quotes nothing of it", async () => {
    const { place } = signIn;
    for (const [what, wanted] of [
      [{ place, kind: "pi.providers.compatible" }, 409], [{ place, kind: "pi.markdown-documents.document" }, 409], [{ place, kind: "none" }, 409], [{ place: { id: "p_none", title: "None" }, kind: signIn.kind }, 409],
      [{ ...signIn, thing: "t_none" }, 409], [{ ...signIn, address: "https://elsewhere.example" }, 409], [{ ...signIn, more: true }, 400], [{ kind: signIn.kind }, 400], ["groq", 400],
    ] as const)
      assert.equal((await phone.challenge(what as never, "api_key")).status, wanted, JSON.stringify(what));
    for (const method of ["password", "oauth"]) assert.equal((await phone.challenge(signIn, method)).status, 409);
    const flow = await started("groq", "api_key");
    const key = "gsk-broken-9090";
    for (const body of [`${key}`, `{"value":"${key}`, `["${key}"]`]) {
      const { status, json } = await phone.call("POST", `/provider-auth/flows/${flow.flowId}/prompt-response`, body);
      assert.ok(status >= 400 && status < 500, `${status} ${JSON.stringify(json)}`);
    }
    assert.equal((await phone.call("POST", `/provider-auth/flows/${flow.flowId}/prompt-response`, { value: key.repeat(10_000), prompt: flow.prompt?.id })).status, 400);
    assert.deepEqual(holds("gsk-broken"), []);
    await phone.call("POST", `/provider-auth/flows/${flow.flowId}/cancel`, {});
  });

  it("from a page of Pi Roam's in the app's web view", async () => {
    const at = `http://127.0.0.1:${gate}`;
    const path = `/at/w/${shop}/t/t-1?app=oppi.mobile.thing`;
    const asked = (await until("the gate", async () => {
      const answer = await phone.call("POST", "/web-pages/challenge", { path }, { at }).catch(() => undefined);
      return answer?.status === 200 && answer.json;
    })) as { nonce: string; person: string };
    // Pi Roam's own page can sign in to providers too, and access alone doesn't open one either.
    assert.equal((await phone.call("POST", "/web-pages/open", { path }, { at })).status, 401);
    const { nonce, person: who } = (await phone.call("POST", "/web-pages/challenge", { path }, { at })).json;
    assert.notEqual(nonce, asked.nonce);
    const opened = await phone.call("POST", "/web-pages/open", { path, nonce, signature: signature(phone.own.key, ["oppi-web-page-v1", who, phone.device, phone.server, path, nonce]) }, { at });
    const link = opened.json.url as string;
    const page = await phone.call("POST", "/web-pages/sign-in", { code: link.split("#")[1] }, { at, bearer: "" });
    assert.equal(page.status, 200);
    const secrets = { at, bearer: page.json.token as string, more: { cookie: page.answer.headers.get("set-cookie")!.split(";")[0]! } };
    const flow = await started("groq", "api_key");
    for (const prefix of ["", BASE])
      for (const [method, route] of [["GET", "/provider-auth/status?signIn=1"], ["POST", "/provider-auth/challenge"], ["POST", "/provider-auth/flows"], ["GET", `/provider-auth/flows/${flow.flowId}`], ["POST", `/provider-auth/flows/${flow.flowId}/prompt-response`], ["POST", `/provider-auth/flows/${flow.flowId}/cancel`]] as const) {
        const { status } = await phone.call(method, `${prefix}${route}`, method === "POST" ? { signIn, method: "api_key", value: "x", prompt: flow.prompt?.id } : undefined, secrets);
        assert.ok([401, 404].includes(status), `${method} ${prefix}${route}: ${status}`);
      }
    assert.equal((await phone.flow(flow.flowId)).status, "awaiting_prompt");
    await phone.call("POST", `/provider-auth/flows/${flow.flowId}/cancel`, {});
  });

  it("with a sign-in another phone started, whoever knows its id", async () => {
    const flow = await started("groq", "api_key");
    const at = `/provider-auth/flows/${flow.flowId}`;
    assert.deepEqual([(await second.call("GET", at)).status, (await second.call("POST", `${at}/prompt-response`, { value: "gsk-theirs", prompt: flow.prompt?.id })).status, (await second.call("POST", `${at}/cancel`, {})).status], [404, 404, 404]);
    assert.ok(flow.flowId.length > 40, "nobody guesses it");
    assert.equal(JSON.stringify([await phone.status(), (await phone.call("GET", "/server/info")).json]).includes(flow.flowId), false);
    await phone.call("POST", `${at}/cancel`, {});
  });
});

describe("Pi Roam's own rights decide", () => {
  /** The same routes for a phone of `who`'s, whom this Pi's own pairing wouldn't give one. */
  const phoneOf = (who: PagePerson, alive = true) => {
    const own = keys();
    const device = { person: who.person, name: who.name, device: "dev_test", key: own.jwk };
    const routes = new ProviderSignIns({
      host: pi.server.host,
      kinds: pi.kinds.kinds,
      devices: () => ({ identity: { fingerprint: "sha256:test" }, phone: () => device, paired: () => [device] }) as never,
      device: () => "dev_test",
      alive: async () => alive,
      asServer: (ctx) => (work) => pi.server.host.root((root) => work(root as Ctx), ctx) as never,
    }).routes();
    const call = async (name: string, body: object = {}, params = {}, query = ""): Promise<any> =>
      pi.as(who, async (ctx) => {
        const answer = (await routes[name]!({ params, query: new URLSearchParams(query), json: async () => body } as never, ctx as Ctx)) as any;
        return answer.kind === "json" ? { status: answer.status, ...answer.value } : { status: 200, ...answer };
      });
    return {
      call,
      status: (place: string) => call("GET /provider-auth/status", {}, {}, `endpoints=1&signIn=1&place=${place}`),
      start: async (signIn: Named) => {
        const { status, nonce } = await call("POST /provider-auth/challenge", { signIn, method: "api_key" });
        if (status !== 200) return { status };
        return call("POST /provider-auth/flows", { signIn, method: "api_key", nonce, signature: signature(own.key, linesOf(who.person, "dev_test", "sha256:test", signIn, "api_key", nonce)) });
      },
    };
  };
  const signInAt = (id: string): Named => ({ place: { id, title: "Shop" }, kind: "pi.providers.groq" });

  it("lets an Editor add one where they are that, and nobody with less", async () => {
    const bob = await person(pi.server, { name: "Bob", in: [shop as never], role: "editor" }, context);
    const eve = await person(pi.server, { name: "Eve", in: [shop as never], role: "participant" }, context);
    const [his, hers] = [phoneOf(bob), phoneOf(eve)];
    assert.ok((await his.status(shop)).adding.providers.length > 20);
    assert.equal((await hers.status(shop)).adding, undefined);
    assert.equal((await hers.start(signInAt(shop))).status, 409);
    const global = (await phone.status()).adding!.place;
    assert.equal((await his.start({ ...signInAt(global.id), place: global })).status, 409, "not above it");
    const { flow } = await his.start(signInAt(shop));
    const { flow: done } = await his.call("POST /provider-auth/flows/:flow/prompt-response", { value: "gsk-bob-1", prompt: flow.prompt.id }, { flow: flow.flowId });
    assert.equal(done.status, "completed");
    const [row] = await providers(shop);
    assert.equal(row?.name, "Groq");
    // Its maker signs in again; another Editor doesn't.
    const again = (await his.status(shop)).providers[0].signIn as Named;
    assert.equal(again.thing, row?.thing);
    assert.equal((await hers.status(shop)).providers[0].signIn, undefined);
    assert.equal((await hers.start(again)).status, 409);
  });

  it("asks once more as the provider is added", async () => {
    const cal = await person(pi.server, { name: "Cal", in: [shop as never], role: "editor" }, context);
    const his = phoneOf(cal);
    const { flow } = await his.start(signInAt(shop));
    await pi.at(ann, shop, (held, ctx) => (held as any).setRole({ party: { kind: "person", person: cal.person }, role: "participant" }, ctx));
    const { flow: end } = await his.call("POST /provider-auth/flows/:flow/prompt-response", { value: "gsk-cal-1", prompt: flow.prompt.id }, { flow: flow.flowId });
    assert.equal(end.status, "failed");
    assert.match(end.error, /role in Shop/);
    // The key they typed waits for nobody either.
    assert.deepEqual([await names(shop), await attempt(cal)], [[], null]);
  });

  it("adds nothing for a phone that isn't signed in to Pi Roam any more", async () => {
    const lost = phoneOf(ann, false);
    const { flow } = await lost.start(signInAt(shop));
    const { flow: end } = await lost.call("POST /provider-auth/flows/:flow/prompt-response", { value: "gsk-lost-1", prompt: flow.prompt.id }, { flow: flow.flowId });
    assert.deepEqual([end.status, end.error, await names(shop), await attempt()], ["cancelled", "This device isn't paired any more. Nothing was added.", [], null]);
  });

  it("never lets an agent sign in, nor a browser's sign-in", async () => {
    const { token } = await pi.server.host.root(
      async (ctx) => (await ctx.get(SignIns, {})).issue({ person: ann.person as never, name: "Ann", provider: "test", subject: "ann", label: "Browser", kind: "device" }, ctx),
      context,
    );
    for (const [method, path] of [["GET", "/provider-auth/status?signIn=1"], ["POST", "/provider-auth/challenge"], ["POST", "/provider-auth/flows"]] as const)
      assert.equal((await phone.call(method, path, method === "POST" ? {} : undefined, { bearer: token })).status, 401);
    // Pi Roam's rule for the make itself, which this goes through.
    const { value } = await pi.server.host.registry(ThingKinds, context);
    assert.equal(value.get("pi.providers.groq" as never)?.value.make?.for, "people");
  });
});

describe("ends without a trace", () => {
  afterEach(async () => {
    assert.deepEqual(await names(), []);
    assert.deepEqual(holds("gsk-late"), []);
  });

  it("when it is canceled, twice too, and an answer after that goes nowhere", async () => {
    const flow = await started("groq", "api_key");
    for (let tries = 0; tries < 2; tries += 1) {
      const { flow: end } = (await phone.call("POST", `/provider-auth/flows/${flow.flowId}/cancel`, { reason: "x" })).json;
      assert.deepEqual([end.status, end.error], ["cancelled", "You canceled this sign-in. Nothing was added or changed."]);
    }
    assert.equal((await phone.call("POST", `/provider-auth/flows/${flow.flowId}/prompt-response`, { value: "gsk-late-1", prompt: flow.prompt?.id })).status, 409);
    assert.equal(await attempt(), null);
  });

  it("when another one starts, on the computer or on the phone, and says so", async () => {
    const first = await started("groq", "api_key");
    const signIns = <T>(work: (held: any, ctx: Ctx) => Promise<T>) => pi.as(ann, async (ctx) => work(await ctx.get(CredentialSignIns, { person: ann.person }), ctx as Ctx));
    const id = await signIns((held, ctx) => held.start({ flow: "pi.providers.mistral", method: "api_key" }, ctx));
    const ended = await over(first);
    assert.deepEqual([ended.status, ended.error], ["cancelled", "Another sign-in was started in Pi Roam, so this one ended. Nothing was added."]);
    assert.equal(((await attempt()) as any).attempt, id, "the other one goes on");
    // Ours says whose it is, so that no form on Pi Roam's page takes it up.
    const next = await started("groq", "api_key");
    assert.equal(((await attempt()) as any).target, "oppi.mobile");
    const last = await started("mistral", "api_key");
    assert.equal((await over(next)).status, "cancelled");
    await phone.call("POST", `/provider-auth/flows/${last.flowId}/cancel`, {});
  });

  it("when its time runs out", async () => {
    const real = globalThis.setTimeout;
    // Pi Roam's own ten minutes, made short.
    globalThis.setTimeout = ((work: () => void, ms?: number, ...more: never[]) => real(work, ms === 10 * 60_000 ? 300 : ms, ...more)) as typeof setTimeout;
    let flow: Flow;
    try {
      flow = await started("groq", "api_key");
    } finally {
      globalThis.setTimeout = real;
    }
    const end = await over(flow);
    assert.deepEqual([end.status, end.error], ["expired", "Signing in took too long. Nothing was added."]);
    assert.equal((await phone.call("POST", `/provider-auth/flows/${flow.flowId}/prompt-response`, { value: "gsk-late-2", prompt: flow.prompt?.id })).status, 409);
  });

  it("when the phone is unpaired meanwhile", async () => {
    const lost = await paired("Lost iPhone", phone);
    const flow = await started("groq", "api_key", { by: lost });
    const { signIn } = (await pi.server.host.registry(PairedPhones, context)).value!.find(({ device }) => device === lost.device)!;
    await pi.server.host.root(async (ctx) => (await ctx.get(SignIns, {})).revoke({ person: ann.person as never, signIn }, ctx), context);
    assert.equal((await lost.call("GET", `/provider-auth/flows/${flow.flowId}`)).status, 401);
    await until("its end in Pi Roam", async () => (await attempt()) === null);
  });
});
