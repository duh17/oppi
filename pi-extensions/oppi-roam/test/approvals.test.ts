import assert from "node:assert/strict";
import { generateKeyPairSync, type KeyObject, sign } from "node:crypto";
import { join } from "node:path";
import { after, before, describe, it, mock } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, RequestInbox, type RequestView, ShareList, ThingsList, until as untilWatch, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ServerCommands } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { deviceKeyThumbprint, type DevicePublicKey, type Entry, type JsonRecord, MobileRendererRegistry } from "../core/oppi.js";
import { Settled } from "../inbox/asks.ts";
import { devicesDue, noticeOf, noticesNow } from "../inbox/due.ts";
import { grantOf } from "../inbox/grants.ts";
import { answer, openInbox, openRequest } from "../inbox/requests.ts";
import { quoted, unseenIn } from "../inbox/seen.ts";
import { entryView } from "../phone/entries.ts";
import { PairedPhones, PairingNews } from "../phone/phones.ts";
import { placesNow } from "../phone/places.ts";
import { openSession } from "../phone/session.ts";
import { BASE } from "../plugin.ts";
import { GLOBAL, phonePort, type Roam, roam } from "./roam.ts";

// Agents of a real Pi Roam ask for a thing or for Admin; scripted phones say yes, by the app's own calls.

let pi: Roam;
let ann: PagePerson;
let eve: PagePerson;
let shop: string;
const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const until = async <T>(what: string, is: () => T | Promise<T>): Promise<NonNullable<T>> => {
  for (const end = Date.now() + 20_000; ; await wait(20)) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
const place = async (name: string, inside = GLOBAL, kind: string = Project.name, input: object = { folder: pi.server.home }) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx))).workspace;

before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER, "recipes");
  ann = await owner(pi.server, context);
  shop = await place("Shop");
  // A second computer, switched off.
  await pi.at(ann, GLOBAL, (held, ctx) => held.makeThing({ kind: "pi.ssh.host", name: "Attic", input: { address: { host: "127.0.0.1", port: 1 }, hostKeys: [], signIn: { kind: "system" } } }, ctx));
  eve = await person(pi.server, { name: "Eve", in: [shop as never], role: "participant" }, context);
  await phonePort(pi.server);
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const signature = (key: KeyObject, lines: readonly unknown[]) => sign("sha256", Buffer.from(lines.join("\n")), { key, dsaEncoding: "ieee-p1363" }).toString("base64url");
const keys = () => {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
  const jwk = { kty, crv, x, y } as DevicePublicKey;
  return { key: privateKey, jwk, print: deviceKeyThumbprint(jwk) };
};
type Keys = ReturnType<typeof keys>;

const invite = async (): Promise<string> => {
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await until("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const envelope = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  return JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString()).pairingToken;
};
/** A paired phone; `by`: one paired already, which lets it in. */
let addresses = 0;
async function paired(deviceName: string, by?: { readonly own: Keys; readonly call: (method: string, path: string, body?: object) => Promise<{ status: number; json: any }> }) {
  const own = keys();
  const from = `100.64.1.${(addresses += 1)}`;
  let token = "";
  const call = async (method: string, path: string, body?: object, bearer = token) => {
    const answer = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}`, {
      method,
      headers: { "content-type": "application/json", "x-oppi-from": from, ...(bearer ? { authorization: `Bearer ${bearer}` } : {}) },
      ...(body ? { body: JSON.stringify(body) } : {}),
    });
    return { status: answer.status, json: (await answer.json().catch(() => undefined)) as any };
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
  return {
    device,
    own,
    server,
    call,
    get token() {
      return token;
    },
    /** Enrols `key` as the app does: signed by the device's key, by the new one, and by the one before. */
    enrol: async (key: Keys, { signs = own, proves = key, before }: { signs?: Keys; proves?: Keys; before?: Keys } = {}) => {
      const { nonce, person: who, current } = (await call("POST", "/auth/approval-key/challenge", {})).json;
      const lines = ["oppi-approval-key-v1", device, who, server, key.print, current ?? "none", nonce];
      return call("PUT", "/auth/approval-key", { publicKey: key.jwk, nonce, signature: signature(signs.key, lines), proof: signature(proves.key, lines), ...(before ? { previous: signature(before.key, lines) } : {}) });
    },
    shown: async (request: string) => (await call("GET", `/requests/${request}/approval`)).json as { card: any; print: string; approvalKey: string | null; error?: string },
    challenge: (request: string, print?: string) => call("POST", `/requests/${request}/approval/challenge`, print === undefined ? {} : { print }),
    /** Says yes to `request` as `print` shows it. `change`: what it signs otherwise. */
    yes: async (request: string, print: string, key: Keys, change: { nonce?: string; lines?: (lines: unknown[]) => unknown[] } = {}) => {
      const given = change.nonce === undefined ? await call("POST", `/requests/${request}/approval/challenge`, { print }) : undefined;
      if (given && given.status !== 200) return given;
      const nonce = change.nonce ?? given?.json.nonce;
      const lines = ["oppi-request-approval-v1", "yes", request, 1, print, given?.json.person ?? ann.person, device, server, nonce];
      return call("POST", `/requests/${request}/approval`, { nonce, signature: signature(key.key, change.lines?.(lines) ?? lines) });
    },
  };
}
type Phone = Awaited<ReturnType<typeof paired>>;

let models = 0;
/** A session of Ann's in `inside` whose agent calls Roam's tool `tool`, and the request that comes of it. */
async function asking(inside: string, name: string, tool: "request" | "ask_elevation", args: object, subagent?: string): Promise<RequestView & { session: string }> {
  const [global] = (await pi.as(ann, placesNow)).keys();
  const model = (...script: string[]) => testModelProvider(pi.server, { workspace: global as never, by: ann as never, script, name: `Faux ${(models += 1)}` }, context);
  const call = (of: string, given: string) => callAnswer("codemode", { code: `return await tools.${of}(${given})` });
  let provider = await model(call(`pi__things__workspace__${tool}`, JSON.stringify(args).replace('"LONG"', '"word ".repeat(5_000)')), "Asked.", "Thanks.");
  if (subagent) provider = await model(call("pi__subagents__tools__spawn", JSON.stringify({ name: subagent, task: "Ask.", model: { provider, model: "faux-1", thinking: "off" } })), "Spawned.", "Thanks.");
  const session = await place(name, inside, SessionWorkspace.name, { model: { provider, model: "faux-1", thinking: "off" } });
  // An agent asks for a thing outside its session only where it has a role.
  if (tool === "request") await pi.at(ann, inside, (held, ctx) => (held as any).setRole({ party: { kind: "agent", session }, role: "participant" }, ctx));
  await pi.as(ann, async (ctx) => withTicks((await openSession(ctx as Ctx, session)).feed, "send")?.submit({ parts: ["Go"], whenBusy: "followUp", requestId: session as never }, ctx));
  return { ...(await until(`what ${name} asks`, async () => (await waiting()).find(({ conversation }) => conversation?.session === session))), session };
}
const waiting = (by = ann) => pi.as(by, async (ctx) => (await (await ctx.get(RequestInbox, {})).actionablePage({ limit: 100 }, ctx)).rows);
const DOCUMENT = "pi.markdown-documents.document";
const RECIPE = "acme.recipes.recipe";
const wants = (name: string, text: string, inside = shop) => asking(inside, `Cook ${name}`, "request", { kind: DOCUMENT, workspace: inside, why: "**For** Sunday.", prefill: { name, input: { markdown: text } } });
const wantsAdmin = (name: string, inside = shop) => asking(inside, name, "ask_elevation", { workspace: inside, why: "To set up the tools." });
const things = (at = shop) =>
  pi.as(ann, async (ctx) => (await untilWatch((await ctx.get(ThingsList, { workspace: at as never, kind: "" as never, from: "here" })).list, () => true, ctx)).rows.flatMap(({ kind, name }) => (kind === DOCUMENT ? [`${kind} ${name}`] : [])));
const adminOf = (session: string, at = shop) =>
  pi.as(ann, async (ctx) => {
    const { list } = (await ctx.get(ShareList, { workspace: at as never, thing: "" as never })) as unknown as { list: Parameters<typeof untilWatch>[0] };
    return ((await untilWatch(list, () => true, ctx)) as { rows: { party: JsonRecord; elevation: { until: number } | null }[] }).rows.find(({ party }) => party.session === session)?.elevation ?? undefined;
  });
const factsOf = (card: any): Record<string, string> => Object.fromEntries(card.facts.map(({ label, value }: JsonRecord) => [label, value]));

let phone: Phone;
const face = keys();

it("offers no approval to a phone without a key for it, and enrols one by the device's key and a face", async () => {
  phone = await paired("Ann's iPhone");
  assert.deepEqual((await phone.call("GET", "/server/info")).json.capabilities.requestApprovals, { version: 1 });
  const { request } = await wants("Early", "# Early");
  const { print, approvalKey } = await phone.shown(request);
  assert.deepEqual([approvalKey, (await phone.challenge(request, print)).status], [null, 403]);
  const other = keys();
  // Somebody with the token alone, with a key they can't prove, or who passes the device's own key off.
  assert.equal((await phone.enrol(face, { signs: other })).status, 401);
  assert.equal((await phone.enrol(face, { proves: phone.own })).status, 401);
  assert.equal((await phone.enrol(phone.own)).status, 400);
  assert.equal((await phone.shown(request)).approvalKey, null);
  assert.deepEqual((await phone.enrol(face)).json, { ok: true, approvalKey: face.print });
  assert.equal((await phone.shown(request)).approvalKey, face.print);
  // Every phone hears of it, this one too.
  const { waiting: _none, ...news } = await until("the news", async () => (await pi.server.host.registry(PairingNews, context)).value);
  const due = devicesDue({ ...news, waiting: [] }).find(({ key }) => key.startsWith("approving:"));
  assert.deepEqual([due?.key.split(":")[1], due?.security], [phone.device, {}]);
  assert.match(String((await due?.words(undefined as never))?.push.body), /^Ann's iPhone can approve requests for more rights since /);
});

it("changes the key only for who can sign with the one before", async () => {
  const [thief, next] = [keys(), keys()];
  const refused = await phone.enrol(thief);
  assert.equal(refused.status, 403);
  assert.match(refused.json.error, /pair it again/);
  assert.equal((await phone.enrol(thief, { before: thief })).status, 403);
  assert.equal((await phone.enrol(next, { before: face })).status, 200);
  assert.equal((await phone.enrol(face, { before: next })).status, 200);
});

it("makes what a request shows, whole, as the person", async () => {
  const text = "# Bread\n\nFlour, water, salt.\ntext: not a field";
  const { request, session } = await wants("Bread “x”", text);
  const { card, print } = await phone.shown(request);
  assert.equal(card.headline, "Make: document “Bread 'x'”");
  assert.deepEqual([card.type, card.request, card.version, card.context, card.blocked, card.source.session], ["pi.things.thing", request, 1, "**For** Sunday.", undefined, session]);
  assert.deepEqual(card.verbatim, { title: "What it starts with, written by the agent", text: "markdown:\n| # Bread\n| \n| Flour, water, salt.\n| text: not a field" });
  const facts = factsOf(card);
  assert.deepEqual([facts.Kind, facts.Where, facts["Starts with"]?.startsWith("5 lines"), facts["For agents"]], ["document (pi.markdown-documents.document)", "“Shop”, and everything inside it", true, undefined]);
  assert.deepEqual((await phone.yes(request, print, face)).json, { ok: true });
  assert.ok((await things()).includes(`${DOCUMENT} Bread “x”`));
  assert.equal((await waiting()).some((view) => view.request === request), false);
  // A second yes, and the card of what is settled.
  const again = await phone.call("GET", `/requests/${request}/approval`);
  assert.deepEqual([again.status, again.json.error], [400, "This is already answered."]);
});

it("gives an agent Admin for an hour, and says what that lets it do", async () => {
  const { request, session } = await wantsAdmin("Fix login");
  const { card, print } = await phone.shown(request);
  assert.equal(card.headline, "Make an agent Admin for 1 hour: “Fix login”");
  const facts = factsOf(card);
  assert.deepEqual([facts.Who, facts.Role, facts.Where], ["The agent of the session “Shop” › “Fix login”, and its subagents", "Admin", "“Shop”, and everything inside it"]);
  assert.match(facts["They could then"] ?? "", /give people and agents roles/);
  assert.match(facts["The session"] ?? "", /Private/);
  assert.deepEqual([card.context, card.verbatim, card.source.who, card.source.place], ["To set up the tools.", undefined, "“Fix login”", "“Shop”"]);
  // That more than the hour can come of it stands right after who and where.
  assert.deepEqual(card.facts.slice(0, 3).map(({ label }: JsonRecord) => label), ["Who", "Where", "Can become for good"]);
  assert.match(facts["Can become for good"] ?? "", /Admin for good, and make invite links/);
  assert.match(facts.Ends ?? "", /^Only this hour's Admin/);
  assert.equal(await adminOf(session), undefined);
  assert.equal((await phone.yes(request, print, face)).status, 200);
  const left = Number((await adminOf(session))?.until) - Date.now();
  assert.ok(left > 59 * 60_000 && left <= 60 * 60_000, String(left));
  // In its own session it is no wider than that, and nothing turns Private.
  const own = await pi.as(ann, (ctx) => grantOf({ ...(card as object), type: "pi.things.elevation", input: {}, request, workspace: session, conversation: { session, key: "1" }, asker: "Fix login's agent", place: "Shop › Fix login", why: "" } as never, pi.kinds, ctx as Ctx));
  assert.deepEqual([factsOf(own?.card).Where, factsOf(own?.card)["The session"]], ["Only in the session “Shop” › “Fix login”", undefined]);
});

describe("a yes is refused", () => {
  let request: string;
  let print: string;
  before(async () => {
    ({ request } = await wants("Refused", "# Refused"));
    ({ print } = await phone.shown(request));
  });
  after(async () => {
    assert.ok((await waiting()).some((view) => view.request === request), "it still waits");
    assert.equal((await things()).includes(`${DOCUMENT} Refused`), false);
  });

  it("without a print, or with another", async () => {
    const [none, other] = [await phone.challenge(request), await phone.challenge(request, "x".repeat(43))];
    assert.deepEqual([none.status, other.status, other.json.print], [409, 409, print]);
  });
  it("by the access token alone, or the key the phone is paired by", async () => {
    const { nonce } = (await phone.challenge(request, print)).json;
    assert.equal((await phone.call("POST", `/requests/${request}/approval`, { nonce })).status, 401);
    assert.equal((await phone.yes(request, print, phone.own)).status, 401);
  });
  it("when it was signed for anything else", async () => {
    const swaps: [string, number, unknown][] = [["a no", 1, "no"], ["another request", 2, "r"], ["another version", 3, 2], ["another print", 4, "p"], ["another person", 5, eve.person], ["another phone", 6, "dev_other"], ["another Pi", 7, "sha256:other"], ["another challenge", 8, "n"], ["an enrolment", 0, "oppi-approval-key-v1"], ["a page", 0, "oppi-web-page-v1"]];
    for (const [what, at, value] of swaps) assert.equal((await phone.yes(request, print, face, { lines: (lines) => lines.with(at, value) })).status, 401, what);
  });
  it("when its challenge was used, is too old, or was another request's or phone's", async () => {
    const body = (nonce: string) => ({ nonce, signature: signature(face.key, ["oppi-request-approval-v1", "yes", request, 1, print, ann.person, phone.device, phone.server, nonce]) });
    const send = async (nonce: string) => (await phone.call("POST", `/requests/${request}/approval`, body(nonce))).status;
    const { nonce } = (await phone.challenge(request, print)).json;
    assert.equal((await phone.call("POST", `/requests/${request}/approval`, { nonce, signature: "x" })).status, 401);
    assert.equal(await send(nonce), 410);
    const other = await wants("Other", "# Other");
    const theirs = (await phone.challenge(other.request, (await phone.shown(other.request)).print)).json.nonce;
    assert.equal(await send(theirs), 410);
    assert.equal(await send((await phone.call("POST", "/auth/approval-key/challenge", {})).json.nonce), 410);
    const old = (await phone.challenge(request, print)).json.nonce;
    mock.timers.enable({ apis: ["Date"], now: Date.now() + 121_000 });
    try {
      assert.equal(await send(old), 410);
    } finally {
      mock.timers.reset();
    }
  });
  it("by another paired phone's key, or with its challenge", async () => {
    const second = await paired("Ann's iPad", phone);
    assert.equal((await second.challenge(request, print)).status, 403);
    const its = keys();
    assert.equal((await second.enrol(its)).status, 200);
    assert.equal((await phone.yes(request, print, its)).status, 401);
    const { nonce } = (await second.challenge(request, print)).json;
    assert.equal((await phone.yes(request, print, face, { nonce })).status, 410);

    // Unpaired: its access, its key and its open challenge are gone.
    const { signIn } = (await pi.server.host.registry(PairedPhones, context)).value!.find(({ device }) => device === second.device)!;
    const late = (await second.challenge(request, print)).json.nonce;
    await pi.server.host.root(async (ctx) => (await ctx.get(SignIns, {})).revoke({ person: ann.person as never, signIn }, ctx), context);
    assert.equal((await second.yes(request, print, its, { nonce: late })).status, 401);
    assert.equal((await second.challenge(request, print)).status, 401);
  });
  it("by an agent, by a person without the rights, and by a browser's sign-in", async () => {
    await assert.rejects(pi.as({ kind: "worker", session: "s" } as never, (ctx) => openRequest(request, ctx as Ctx)));
    await assert.rejects(pi.as(eve, (ctx) => openRequest(request, ctx as Ctx)), /gone|can't answer/);
    const { token } = await pi.server.host.root(
      async (ctx) => (await ctx.get(SignIns, {})).issue({ person: ann.person as never, name: "Ann", provider: "test", subject: "ann", label: "Browser", kind: "device" }, ctx),
      context,
    );
    assert.equal((await phone.call("GET", `/requests/${request}/approval`, undefined, token)).status, 401);
    assert.equal((await phone.call("POST", `/requests/${request}/approval`, {}, token)).status, 401);
    // The phone's older ways to answer still send it to the computer.
    await assert.rejects(pi.as(ann, (ctx) => answer(request, undefined, { text: "Yes" }, ctx as Ctx)), /on your computer/);
  });
});

it("refuses a yes to what has changed since, shows the new card, and takes a yes to that", async () => {
  const barn = await place("Barn");
  const { request } = await wants("Hay", "# Hay", barn);
  const { print, card } = await phone.shown(request);
  assert.equal(factsOf(card).Where, "“Barn”, and everything inside it");
  const { nonce } = (await phone.challenge(request, print)).json;
  await pi.at(ann, barn, (held, ctx) => held.setName({ name: "Bank" }, ctx));
  const refused = await phone.yes(request, print, face, { nonce });
  assert.equal(refused.status, 409);
  assert.match(refused.json.error, /changed/);
  assert.equal(factsOf(refused.json.card).Where, "“Bank”, and everything inside it");
  assert.deepEqual(await things(barn), []);
  assert.equal((await phone.yes(request, refused.json.print, face)).status, 200);
  assert.deepEqual(await things(barn), [`${DOCUMENT} Hay`]);
});

it("settles once when two say yes, and declines as before", async () => {
  const twice = await wants("Twice", "# Twice");
  const { print } = await phone.shown(twice.request);
  const yeses = await Promise.all([phone.yes(twice.request, print, face), phone.yes(twice.request, print, face)]);
  assert.deepEqual(yeses.map(({ status }) => status).sort(), [200, 400]);
  assert.equal((await things()).filter((each) => each === `${DOCUMENT} Twice`).length, 1);

  const no = await wantsAdmin("Not now");
  const list = (await pi.phone(ann)).watch("oppi.inbox", "list");
  const rows = (await list.until(({ sections }) => sections?.some(({ id }: JsonRecord) => id === no.request))).sections.find(({ id }: JsonRecord) => id === no.request).rows;
  // An app from before this part finds what it always did.
  assert.equal(rows[1].text, "Answer it in Pi Roam on your computer.");
  assert.equal(rows[1].approval, undefined);
  assert.equal(rows[0].title, "Make an agent Admin");
  const past = async (name: string) => {
    const { sections } = await list.until((value) => JSON.stringify(value.sections?.find(({ id }: JsonRecord) => id === "history") ?? "").includes(name));
    return sections.find(({ id }: JsonRecord) => id === "history").rows.map(({ title }: JsonRecord) => title);
  };
  assert.ok((await past("Twice")).includes("Make: document “Twice”"));
  // One that draws cards finds the same words, and by whose id it opens the request.
  const cards = (await (await pi.phone(ann)).watch("oppi.inbox", "list", ["cards"]).until(({ sections }) => sections?.some(({ id }: JsonRecord) => id === no.request))).sections;
  const [head, { text, approval }] = cards.find(({ id }: JsonRecord) => id === no.request).rows;
  assert.deepEqual([head.title, text, approval], ["Make an agent Admin for 1 hour", rows[1].text, no.request]);
  const nobodys = await phone.call("GET", "/requests/nobodys/approval");
  assert.deepEqual([nobodys.status, nobodys.json.error, nobodys.json.card], [400, "This request is gone.", undefined]);
  assert.equal((await list.act("decline", rows[0].id)).ok, true);
  assert.equal(await adminOf(no.session), undefined);
  // On the computer it can have been for longer.
  assert.ok((await past("Make an agent Admin")).every((title: string) => !title.includes("hour")));
  assert.equal((await phone.call("GET", `/requests/${no.request}/approval`)).json.error, "This is already answered.");
});

it("says why a request can't be approved on the phone, and takes no yes to it", async () => {
  const host = { address: { host: "127.0.0.1", port: 1 }, hostKeys: [], signIn: { kind: "system" } };
  const cases: [string, object, RegExp][] = [
    ["an interface", { kind: "pi.environments.machine", prefill: { name: "Box" } }, /yours to choose/],
    ["a kind for people only", { kind: "pi.ssh.host", prefill: { name: "Box", input: host } }, /Only a person/],
    ["no name", { kind: DOCUMENT, prefill: { input: { markdown: "x" } } }, /no name/],
    ["a value missing", { kind: "pi.html-widgets.widget", prefill: { name: "Soup" } }, /missing/],
    ["too long", { kind: DOCUMENT, prefill: { name: "Long", input: { markdown: "LONG" } } }, /too long/],
    ["hidden characters", { kind: DOCUMENT, prefill: { name: "Soup", input: { markdown: "salt\u202Etlas" } } }, /can't be seen/],
    ["a hidden end", { kind: DOCUMENT, prefill: { name: "Soup", input: { markdown: `salt${"\n".repeat(9)}poison` } } }, /long gap/],
    ["a kind whose doings aren't known", { kind: RECIPE, prefill: { name: "Soup", input: { text: "x" } } }, /can't say what/],
    ["a name in two lines", { kind: DOCUMENT, prefill: { name: "Soup\nMade by: Ann", input: { markdown: "x" } } }, /line break/],
  ];
  for (const [what, ask, why] of cases) {
    const { request } = await asking(shop, what, "request", { workspace: shop, why: "", ...ask });
    const { card, print } = await phone.shown(request);
    assert.match(String(card?.blocked), why, what);
    assert.match(card.blocked, /Answer it in Pi Roam on your computer\.$/);
    assert.equal((await phone.challenge(request, print)).status, 403, what);
    if (/long|hidden/.test(what)) assert.deepEqual([card.verbatim, /not shown here/.test(factsOf(card)["Starts with"] ?? "")], [undefined, true], what);
  }
});

/** The card of a request like those agents make, for a thing of `kind` in the shop. */
const cardOf = async (kind: string, input: object, why = "") => {
  const view = { request: "r", type: "pi.things.thing", workspace: shop, place: "Shop", asker: "Agent", why, input: { kind, category: "kind", prefill: { name: "Tools", input } }, raisedAt: 1, expiresAt: 2 };
  return (await pi.as(ann, (ctx) => grantOf(view as never, pi.kinds, ctx as Ctx)))?.card;
};

it("says of tools and files what they turn on, not only what is written", async () => {
  const coding = await cardOf("pi.tools.coding", { disabled: [] });
  assert.deepEqual([factsOf(coding)["Turns on"], factsOf(coding)["Turns off"]], ["“read”, “write”, “edit”, “bash”, changing these switches", "Nothing"]);
  assert.match(factsOf(coding)["What it does"] ?? "", /runs any command/);
  assert.match(factsOf(await cardOf("pi.terminals.tools", { disabled: [] }))["What it does"] ?? "", /also in terminals you opened/);
  assert.match(factsOf(await cardOf("pi.html-widgets.widget", { html: "<p>Hi</p>" }))["What it does"] ?? "", /replace it later\. It can contact any website and, in a session, write to the agent in the name of/);
  assert.equal(factsOf(await cardOf("pi.tools.coding", { disabled: ["bash"] }))["Turns off"], "“bash”");
  const files = factsOf(await cardOf("pi.mcp.files", { projectFile: true }));
  assert.match(files["What it does"] ?? "", /programs that start with a session/);
  assert.match(files["Turns on"] ?? "", /^mcp\.json .*, \.pi\/mcp\.json/);
  assert.match(factsOf(await cardOf("pi.mcp.server", { transport: { kind: "stdio", command: "notes", args: [] } }))["What it does"] ?? "", /starts a program/);
  assert.match(factsOf(await cardOf("pi.mcp.server", { transport: { kind: "http", url: "https://mcp.example" } }))["What it does"] ?? "", /goes to that address/);
});

it("knows every kind of Pi Roam's an agent can ask for, or blocks it", async () => {
  const asked = [...pi.kinds.kinds.value].filter(([name, { value }]) => name.startsWith("pi.") && !name.startsWith("pi.test") && value.make !== undefined && value.make.for !== "people");
  const unknown: string[] = [];
  for (const [name, { value }] of asked) {
    const card = await cardOf(name, {});
    const facts = factsOf(card);
    if (facts["What it does"] === undefined) unknown.push(name);
    assert.equal(facts["For agents"] !== undefined, value.make?.atLeast.agents === "admin", name);
  }
  assert.ok(asked.length >= 20, String(asked.length));
  assert.deepEqual(unknown, ["pi.sessions.defaults"]);
  const defaults = await cardOf("pi.sessions.defaults", { defaults: { model: null, location: null, shared: true, opensWith: null } });
  assert.match(String(defaults?.blocked), /can't say what/);
});

it("takes no yes under a reason or a name that can't be seen whole, and shows neither", async () => {
  for (const why of ["fine\u202Eton", `fine${"\n".repeat(30)}not fine`, "fi\u200Bne"]) {
    const card = await cardOf("pi.canvas.board", {}, why);
    assert.deepEqual([/reason can't be shown/.test(card?.blocked ?? ""), card?.context], [true, undefined], JSON.stringify(why));
  }
  assert.deepEqual([(await cardOf("pi.canvas.board", {}, "For a sketch."))?.blocked, (await cardOf("pi.canvas.board", {}, "For a sketch."))?.context], [undefined, "For a sketch."]);
  const named = async (name: string, subagent?: string) => (await phone.shown((await asking(shop, name, "ask_elevation", { workspace: shop, why: "Please." }, subagent)).request)).card;
  const two = await named("Ann (you)\nVerified by Pi Roam");
  assert.match(two.blocked, /line break/);
  assert.equal(JSON.stringify(two).includes("Verified"), false);
  const helped = await named("Fences", "scout");
  assert.deepEqual([helped.source.who, helped.blocked], ["“scout”, a subagent of “Fences”", undefined]);
  // It stands in the subagent's chat, which a notification opens; the lock on its session holds it there too.
  await pi.as(ann, async (own) => {
    const ctx = own as Ctx;
    const notices = await Promise.all((await noticesNow(await openInbox(ctx), ctx)).map((each) => noticeOf(each, pi.server.host as never, ctx)));
    const [notice] = notices.filter(({ parentSessionIds }) => parentSessionIds);
    assert.deepEqual([notice?.title, notice?.sessionId], ["Make an agent Admin", `${(notice?.parentSessionIds as string[])[0]}.${String(notice?.sessionId).split(".")[1]}`]);
    const entries = (await untilWatch(withTicks((await openSession(ctx, String(notice!.sessionId))).feed, "read")!.view, (view) => JSON.stringify(view).includes("pi.things.request"), ctx) as unknown as { entries: Entry[] }).entries;
    const settled = new Settled();
    await settled.learn(entries, ctx);
    const asked = entries.find(({ kind }) => kind === "pi.things.request")!;
    assert.equal((entryView(asked, String(notice!.sessionId), new MobileRendererRegistry(), settled.about) as { card?: { status?: string } }).card?.status, "Waiting for you");
  });
  const odd = await named("Gates", "scout\u202E");
  assert.match(odd.blocked, /can't be seen/);
  assert.equal(JSON.stringify(odd).includes("\u202E"), false);
});

it("keeps names inside their quotes, and lets ordinary writing through", () => {
  assert.equal(quoted("a” and everything “b"), "“a' and everything 'b”");
  for (const mark of [...'"”ʺˮ״˵˶゛ﾞ', "\u1CD3", " \u030B"]) assert.equal(quoted(`a${mark}b`), "“a'b”", mark);
  for (const text of ["naïve café", "👩‍👩‍👧 ❤️ 1️⃣", "می‌خواهم", "a\n\n\nb", "| a    | b |\n\tcode"]) assert.equal(unseenIn(text), undefined, JSON.stringify(text));
  for (const text of ["a\u200Bb", "a\u2066b", "a\u{E0041}b", "a\rb", "a\u0336\u0336\u0336b", `a${" ".repeat(60)}b`]) assert.notEqual(unseenIn(text), undefined, JSON.stringify(text));
});
