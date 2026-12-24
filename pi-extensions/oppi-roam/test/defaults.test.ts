import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { type AddressInfo, createServer } from "node:net";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, idOf, ThingsList, until as untilWatch } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { type SessionDefaults, SessionDefaultsKind } from "@earendil-works/pi-roam/v1/sessions";
import { owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import { defaultsRoutes } from "../phone/defaults.ts";
import { isGone } from "../phone/follow.ts";
import { placesNow } from "../phone/places.ts";
import { BASE } from "../plugin.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

// Session defaults on a real Pi Roam with a second, switched-off computer that sorts first. Garden is a made-up kind of
// place, which inherits them; a project has its own from the start.

let pi: Roam;
let ann: PagePerson;
let global: string;
let provider: string;
let attic: string;
const PAGE = "oppi.place.page";

before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER, "plants");
  ann = await owner(pi.server, context);
  [global = ""] = (await pi.as(ann, placesNow)).keys();
  provider = await testModelProvider(pi.server, { workspace: global as never, by: ann as never, name: "Ann's login" }, context);
  const input = { address: { host: "127.0.0.1", port: 1, user: "alex" }, hostKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMadeUpMadeUpMadeUpMadeUpMadeUpMadeUpMade"], signIn: { kind: "system" } };
  attic = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeThing({ kind: "pi.ssh.host", name: "Attic", input }, ctx))).thing;
  await until("Pi's own Session defaults", () => stored(global));
});
after(async () => {
  await pi.close();
  assert.deepEqual(pi.errors(), []);
});

const until = async <T>(what: string, is: () => T | Promise<T>): Promise<NonNullable<T>> => {
  for (const end = Date.now() + 20_000; ; await new Promise((resolve) => setTimeout(resolve, 20))) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
const place = async (name: string, kind: string = "acme.plants.garden", inside = GLOBAL) =>
  (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind, name, input: kind === Project.name ? { folder: pi.server.home } : {} }, ctx))).workspace;
/** The defaults Roam holds at a place itself. */
const stored = (workspace: string): Promise<SessionDefaults | undefined> =>
  pi.as(ann, async (ctx) => {
    const { list } = await ctx.get(ThingsList, { workspace: workspace as never, kind: SessionDefaultsKind.name, from: "here" });
    const [row] = (await untilWatch(list, () => true, ctx)).rows;
    const thing = row && idOf(SessionDefaultsKind, row);
    if (!thing) return undefined;
    return (await ctx.get(SessionDefaultsKind.contract, { workspace: workspace as never, thing })).defaults?.value;
  });
const choice = (model: string, thinking: string) => ({ provider, model, thinking });

type Row = { kind: string; id: string; title?: string; subtitle?: string; label?: string; value?: string; push?: string; action?: unknown; status?: unknown; confirm?: { title: string } };
type Section = { id: string; header?: string; footer?: string; rows: Row[] };
const rowOf = ({ sections }: { sections?: Section[] }, id: string) => sections?.flatMap(({ rows }) => rows).find((row) => row.id === id);
const sectionOf = ({ sections }: { sections?: Section[] }, id: string) => sections?.find((section) => section.id === id);

/** What the app's own picker asks, as `who`. */
const ask = (who: PagePerson, name: string, { place: at, body }: { place?: string; body?: object } = {}): Promise<any> =>
  pi.as(who, (ctx) => {
    const asServer = (own: Ctx) => (work: (root: Ctx) => Promise<unknown>) => pi.server.host.root((root) => work(root as Ctx), own);
    const request = { query: new URLSearchParams(at ? { place: at } : {}), params: { workspace: at }, json: async () => body };
    return defaultsRoutes(asServer as never)[name]!(request as never, ctx as Ctx);
  });
const PUT = "PUT /workspaces/:workspace/session-defaults";

it("shows on a place's page what its sessions start with and where that is set, and follows it", async () => {
  const garden = await place("Garden");
  const phone = await pi.phone(ann);
  const page = phone.watch(PAGE, garden);
  const row = async (subtitle: string) => rowOf(await page.until((value) => rowOf(value, "defaults")?.subtitle === subtitle), "defaults");
  const first = await row("Nothing set · First model offered");
  assert.deepEqual([first?.title, first?.push], ["faux-1", `${garden}/defaults`]);
  // The first model offered is nobody's choice yet, so it too can be chosen.
  const models = await phone.watch(PAGE, `${garden}/defaults/model`).until((value) => rowOf(value, "faux/faux-1"));
  assert.deepEqual(models.sections[0].rows.map(({ action }: Row) => action), Array(2).fill({ id: "model", title: "Choose" }));
  // Nor does it get a level: that would choose it for good, here and in Global.
  const unchosen = phone.watch(PAGE, `${garden}/defaults`);
  assert.deepEqual((await unchosen.until(({ sections }) => sections)).sections[0].rows.map(({ id }: Row) => id), ["model", "folder"]);
  assert.equal((await unchosen.act("thinking", "thinking", { thinking: "low" })).message, "Choose a model first.");
  for (const at of [garden, global]) await assert.rejects(ask(ann, PUT, { place: at, body: { thinking: "low" } }), /Choose a model first/);
  assert.deepEqual([await stored(garden), (await stored(global))?.model], [undefined, null]);

  await ask(ann, PUT, { place: global, body: { model: "faux/faux-thinking", thinking: "high" } });
  assert.equal((await row("From Global"))?.title, "faux-thinking · High");
  assert.equal(rowOf(await phone.watch(PAGE, global).until((value) => rowOf(value, "defaults")), "defaults")?.subtitle, "Set here");
  // The page itself says it in full, and what a change would do.
  const full = await phone.watch(PAGE, `${garden}/defaults`).until(({ sections }) => sections);
  assert.deepEqual([full.sections[0].header, full.sections[0].footer, full.sections.length], ["From Global", "A change here is for Garden alone.", 1]);
  assert.deepEqual(full.sections[0].rows.map(({ label, title, value, subtitle }: Row) => [label ?? title, value ?? subtitle]), [
    ["Model", "faux-thinking"],
    ["Thinking", "high"],
    ["Folder", "Scratch folder · This device"],
  ]);
});

it("gives a place its own at the first change, from the values in effect, and goes back to what it inherits", async () => {
  await ask(ann, PUT, { place: global, body: { model: "faux/faux-thinking", thinking: "high" } });
  const orchard = await place("Orchard");
  const phone = await pi.phone(ann);
  const page = phone.watch(PAGE, `${orchard}/defaults`);
  await page.until((value) => sectionOf(value, "start")?.header === "From Global");
  assert.equal((await page.act("thinking", "thinking", { thinking: "low" })).ok, true);
  const own = await page.until((value) => sectionOf(value, "start")?.header === "Set in Orchard");
  assert.deepEqual([rowOf(own, "inherit")?.title, rowOf(own, "inherit")?.confirm?.title], ["Use inherited", "Use the defaults from Global?"]);
  assert.deepEqual((await stored(orchard))?.model, choice("faux-thinking", "low"));
  assert.deepEqual((await stored(global))?.model, choice("faux-thinking", "high"));

  const models = phone.watch(PAGE, `${orchard}/defaults/model`);
  const { sections, search } = await models.until((value) => rowOf(value, "faux/faux-1"));
  assert.deepEqual([sections.length, sections[0].header, search.prompt], [1, "Ann's login", "Search models"]);
  assert.deepEqual([rowOf({ sections }, "faux/faux-1")?.action, rowOf({ sections }, "faux/faux-thinking")?.action], [{ id: "model", title: "Choose" }, undefined]);
  assert.deepEqual((await models.act("model", "faux/faux-1")).nav, { kind: "pop" });
  // The thinking level stays, though this model has none to show.
  assert.deepEqual((await stored(orchard))?.model, choice("faux-1", "low"));
  await page.until((value) => rowOf(value, "model")?.subtitle === "faux-1" && !rowOf(value, "thinking"));

  assert.equal((await page.act("inherit", "inherit")).ok, true);
  await page.until((value) => sectionOf(value, "start")?.header === "From Global" && rowOf(value, "model")?.subtitle === "faux-thinking");
  assert.equal(await stored(orchard), undefined);
});

it("lets a project take over the model from above, since its own defaults stay with it", async () => {
  await ask(ann, PUT, { place: global, body: { model: "faux/faux-thinking", thinking: "high" } });
  const shop = await place("Shop", Project.name);
  const page = (await pi.phone(ann)).watch(PAGE, `${shop}/defaults`);
  const copied = await page.until((value) => sectionOf(value, "start")?.header === "Set in Shop");
  // Made from Global's: nothing to take over yet.
  assert.equal(rowOf(copied, "inherit"), undefined);
  await ask(ann, PUT, { place: global, body: { thinking: "low" } });
  const differs = await page.until((value) => rowOf(value, "inherit"));
  assert.equal(rowOf(differs, "inherit")?.title, "Use Global's model and thinking");
  assert.equal(sectionOf(differs, "back")?.footer, "A project keeps defaults of its own: a later change in Global doesn't reach it.");
  const { location } = (await stored(shop))!;
  assert.equal((await page.act("inherit", "inherit")).ok, true);
  await page.until((value) => rowOf(value, "thinking")?.value === "low" && !rowOf(value, "inherit"));
  assert.deepEqual([(await stored(shop))?.model, (await stored(shop))?.location], [choice("faux-thinking", "low"), location]);
  assert.match(String((await page.act("inherit", "inherit")).message), /nothing to go back/);
});

it("names what a new session gets in a project that chose no model, and where that is set, and follows it", async () => {
  await ask(ann, PUT, { place: global, body: { model: "faux/faux-thinking", thinking: "high" } });
  // As one made before Global had a default: a new one takes Global's as its own.
  const mill = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Mill", input: { folder: pi.server.home, model: null } }, ctx))).workspace;
  const phone = await pi.phone(ann);
  const line = phone.watch(PAGE, mill);
  const says = async (title: string, subtitle: string) =>
    void (await line.until((value) => rowOf(value, "defaults")?.title === title && rowOf(value, "defaults")?.subtitle === subtitle));
  await says("faux-thinking · High", "From Global");
  const page = phone.watch(PAGE, `${mill}/defaults`);
  const full = await page.until(({ sections }) => sections);
  // The folder is the project's own; no word that Global's changes don't reach it, for they do.
  assert.deepEqual([full.sections.map(({ id }: Section) => id), full.sections[0].header], [["start"], "Set in Mill"]);
  assert.deepEqual([rowOf(full, "model")?.subtitle, rowOf(full, "thinking")?.value], ["faux-thinking · From Global", "high"]);
  const models = await phone.watch(PAGE, `${mill}/defaults/model`).until((value) => rowOf(value, "faux/faux-1"));
  assert.deepEqual([rowOf(models, "faux/faux-thinking")?.status !== undefined, rowOf(models, "faux/faux-1")?.status], [true, undefined]);

  await ask(ann, PUT, { place: global, body: { thinking: "low" } });
  await says("faux-thinking · Low", "From Global");
  // A level changed here is the project's own from then on, with the model it had.
  assert.equal((await page.act("thinking", "thinking", { thinking: "max" })).ok, true);
  await says("faux-thinking · Max", "Set here");
  assert.deepEqual((await stored(mill))?.model, choice("faux-thinking", "max"));
});

it("moves where new sessions work, and refuses a folder or a computer that isn't there", async () => {
  const shed = await place("Shed");
  const folder = join(pi.server.home, "seeds");
  mkdirSync(folder);
  const form = (await pi.phone(ann)).watch(PAGE, `${shed}/defaults/folder`);
  const shown = await form.until((value) => rowOf(value, "machine"));
  const { value: device, options } = rowOf(shown, "machine") as unknown as { value: string; options: { value: string; title: string }[] };
  assert.deepEqual(options.map(({ title }) => title), ["Attic", "This device"]);
  assert.equal(device, options[1]?.value);
  const save = (values: object) => form.act("folder", undefined, { where: "folder", machine: device, path: "~/seeds", ...values });
  assert.equal((await save({ path: "~/nowhere" })).message, "There is no folder ~/nowhere on This device.");
  assert.equal((await save({ path: "seeds" })).message, "Write the whole path, such as ~/projects/shop.");
  assert.equal((await save({ machine: attic, path: "/seeds" })).message, "Attic can't be reached now.");
  assert.equal((await save({ machine: "elsewhere" })).message, "Your role here doesn't let new sessions work on that computer.");
  assert.equal(await stored(shed), undefined);
  assert.deepEqual((await save({})).nav, { kind: "pop" });
  assert.deepEqual((await stored(shed))?.location, { kind: "folder", location: { machine: device, folder: realpathSync(folder) } });
  // The model in effect came along.
  assert.deepEqual((await stored(shed))?.model, (await stored(global))?.model);
  assert.equal((await save({ where: "scratch", machine: attic })).ok, true);
  assert.deepEqual((await stored(shed))?.location, { kind: "scratch", machine: attic });
});

it("offers the one computer there is, though it isn't This device", async () => {
  const cabin = await place("Cabin");
  const form = (await pi.phone(ann)).watch(PAGE, `${cabin}/defaults/folder`);
  const device = rowOf(await form.until((value) => rowOf(value, "machine")), "machine")?.value ?? "";
  await pi.at(ann, cabin, (held, ctx) => held.hideThing({ thing: device, shown: false }, ctx));
  const { options, value } = rowOf(await form.until((page) => rowOf(page, "machine")?.value === attic), "machine") as unknown as { options: { title: string }[]; value: string };
  assert.deepEqual(options.map(({ title }) => title), ["Attic"]);
  assert.equal((await form.act("folder", undefined, { where: "scratch", machine: value })).ok, true);
  assert.deepEqual((await stored(cabin))?.location, { kind: "scratch", machine: attic });

  // Without another computer there is nothing to choose, and a save means This device.
  const bothy = await place("Bothy");
  await pi.at(ann, bothy, (held, ctx) => held.hideThing({ thing: attic, shown: false }, ctx));
  const alone = (await pi.phone(ann)).watch(PAGE, `${bothy}/defaults/folder`);
  await alone.until((page) => page.sections && !rowOf(page, "machine"));
  assert.equal((await alone.act("folder", undefined, { where: "scratch" })).ok, true);
  assert.deepEqual((await stored(bothy))?.location, { kind: "scratch", machine: device });
});

it("answers the app's picker for the place asked: its models, its providers and its default", async () => {
  await ask(ann, PUT, { place: global, body: { model: "faux/faux-1" } });
  const lab = await place("Lab");
  await testModelProvider(pi.server, { workspace: lab as never, by: ann as never, name: "Lab's login" }, context);
  const inLab = await until("the lab's own login", async () => {
    const answer = await ask(ann, "GET /models", { place: lab });
    return answer.models.length === 4 && answer;
  });
  // The nearest login keeps the plain name, so Global's is the second here.
  assert.deepEqual(inLab.models.filter(({ isDefault }: { isDefault?: true }) => isDefault).map(({ id }: { id: string }) => id), ["faux-2/faux-1"]);
  const { place: at, title, from, model, canSet } = inLab.defaults;
  assert.deepEqual([at, title, from, model, canSet], [lab, "Lab", "Global", "faux-2/faux-1", true]);
  assert.deepEqual((await ask(ann, "GET /provider-auth/status", { place: lab })).providers.map(({ id }: { id: string }) => id), ["faux", "faux-2"]);

  // What an app from before asks: Global's, as it always was.
  const plain = await ask(ann, "GET /models");
  assert.deepEqual([plain.models.map(({ id, isDefault }: { id: string; isDefault?: true }) => [id, isDefault]), plain.defaults], [[["faux/faux-1", true], ["faux/faux-thinking", undefined]], undefined]);

  await ask(ann, PUT, { place: lab, body: { model: "faux/faux-thinking", thinking: "max" } });
  const own = await until("the lab's own defaults", async () => {
    const { defaults } = await ask(ann, "GET /models", { place: lab });
    return defaults.model === "faux/faux-thinking" && defaults;
  });
  assert.deepEqual([own.from, own.thinking], [undefined, "max"]);
  assert.deepEqual((await stored(global))?.model?.model, "faux-1");
  await assert.rejects(ask(ann, PUT, { place: lab, body: { model: "faux/gone" } }), /isn't offered here any more/);
  await assert.rejects(ask(ann, PUT, { place: lab, body: { thinking: "toString" } }), /no such thinking level/);
  await assert.rejects(ask(ann, PUT, { place: lab, body: {} }), /Name a model or a thinking level/);
});

it("tells the app what a new session gets where a project chose no model: the nearest choice above, and no level where nobody set one", async () => {
  await ask(ann, PUT, { place: global, body: { model: "faux/faux-thinking", thinking: "high" } });
  // As one made before Global had a default: a new one takes Global's as its own.
  const bare = async (name: string, inside: string) =>
    (await pi.at(ann, inside, (held, ctx) => held.makeWorkspace({ kind: Project.name, name, input: { folder: pi.server.home, model: null } }, ctx))).workspace;
  const barn = await bare("Barn", GLOBAL);
  const loft = await bare("Loft", barn);
  const told = async (at: string) => {
    const { models, defaults } = await ask(ann, "GET /models", { place: at });
    return [models.find(({ isDefault }: { isDefault?: true }) => isDefault)?.id, defaults.model, defaults.thinking, defaults.from];
  };
  for (const at of [barn, loft]) assert.deepEqual(await told(at), ["faux/faux-thinking", "faux/faux-thinking", "high", "Global"]);
  await ask(ann, PUT, { place: barn, body: { model: "faux/faux-thinking", thinking: "low" } });
  assert.deepEqual([await told(barn), await told(loft)], [
    ["faux/faux-thinking", "faux/faux-thinking", "low", undefined],
    ["faux/faux-thinking", "faux/faux-thinking", "low", "Barn"],
  ]);

  const unset = (at: string) =>
    pi.as(ann, async (ctx) => {
      const { list } = await ctx.get(ThingsList, { workspace: at as never, kind: SessionDefaultsKind.name, from: "here" });
      const thing = idOf(SessionDefaultsKind, (await untilWatch(list, ({ rows }) => rows.length > 0, ctx)).rows[0]!);
      await (await ctx.get(SessionDefaultsKind.contract, { workspace: at as never, thing: thing! })).setFields?.({ model: null }, ctx);
    });
  await unset(barn);
  await unset(global);
  assert.deepEqual(await told(loft), ["faux/faux-1", "faux/faux-1", undefined, undefined]);
  await ask(ann, PUT, { place: global, body: { model: "faux/faux-1" } });
});

it("shows a person without the right the values alone, and one who isn't let in nothing", async () => {
  const club = await place("Club", Project.name);
  const before = await stored(club);
  const [vic, eve] = [await person(pi.server, { name: "Vic", in: [club as never], role: "viewer" }, context), await person(pi.server, { name: "Eve", in: [await place("Elsewhere")] as never, role: "editor" }, context)];

  const phone = await pi.phone(vic);
  const page = phone.watch(PAGE, `${club}/defaults`);
  const { sections } = await page.until(({ sections }) => sections);
  assert.deepEqual([sections.length, sections[0].footer], [1, "Your role here doesn't let you change them."]);
  assert.deepEqual([...new Set(sections[0].rows.map(({ kind }: Row) => kind))], ["value"]);
  const models = await phone.watch(PAGE, `${club}/defaults/model`).until((value) => rowOf(value, "faux/faux-1"));
  assert.ok(models.sections[0].rows.every(({ action }: Row) => action === undefined));
  // Taps made up, or from a page of when the role was another.
  for (const [action, row, values] of [["thinking", "thinking", { thinking: "low" }], ["model", "faux/faux-1", {}], ["folder", undefined, { where: "folder", path: pi.server.home }], ["inherit", "inherit", {}]] as const)
    assert.equal((await page.act(action, row, values)).ok, false, action);
  assert.equal((await ask(vic, "GET /models", { place: club })).defaults.canSet, false);
  await assert.rejects(ask(vic, PUT, { place: club, body: { thinking: "low" } }), /Your role here doesn't let you change Session defaults/);
  // Global's own defaults aren't theirs to see; what an app from before asks without a place is answered, without the hosts.
  for (const name of ["GET /models", "GET /provider-auth/status"]) await assert.rejects(ask(vic, name, { place: global }), isGone);
  const all = (await ask(ann, "GET /models")).models as { endpointHost?: string }[];
  assert.ok(all.every(({ endpointHost }) => endpointHost !== undefined));
  assert.deepEqual((await ask(vic, "GET /models")).models, all.map(({ endpointHost: _, ...model }) => model));
  assert.deepEqual(await ask(vic, "GET /provider-auth/status"), await ask(ann, "GET /provider-auth/status"));

  const outside = await pi.phone(eve);
  for (const name of ["defaults", "defaults/model", "defaults/folder"])
    await outside.watch(PAGE, `${club}/${name}`).until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
  for (const name of ["GET /models", "GET /provider-auth/status", PUT]) await assert.rejects(ask(eve, name, { place: club, body: { thinking: "low" } }), isGone);
  assert.deepEqual(await stored(club), before);
});

it("keeps a place's page when the person may not see what is on their way, and ends the pages with their role", async () => {
  const yard = await place("Yard");
  const nook = await place("Nook", "acme.plants.garden", yard);
  const tom = await person(pi.server, { name: "Tom", in: [nook as never], role: "viewer" }, context);
  const phone = await pi.phone(tom);
  // On the way only: the place without a word of its defaults.
  const way = await phone.watch(PAGE, yard).until(({ title }) => title === "Yard");
  assert.equal(sectionOf(way, "defaults"), undefined);
  const page = phone.watch(PAGE, `${nook}/defaults`);
  await page.until(({ sections }) => sections);
  await pi.at(ann, nook, (held, ctx) => held.unsetRole({ party: { kind: "person", person: tom.person } }, ctx));
  await page.until((_value, frame) => frame.type === "ended" && frame.reason === "gone");
  assert.ok(phone.frames.every(({ type }) => type !== "failed"));
});

it("serves a paired phone, and nobody once its sign-in ended", async () => {
  const free = createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => free.once("listening", resolve));
  const { port } = free.address() as AddressInfo;
  await new Promise((resolve) => free.close(resolve));
  writeFileSync(join(pi.server.dataDir, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port }), { mode: 0o600 });
  await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await until("an address", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const { signedPayload } = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(signedPayload, "base64url").toString());
  const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  let token = "";
  const call = async (method: string, path: string, body?: object) => {
    const headers = { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) };
    const answer = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}`, { method, headers, ...(body ? { body: JSON.stringify(body) } : {}) });
    return { status: answer.status, json: (await answer.json().catch(() => undefined)) as any };
  };
  const paired = await call("POST", "/pair", { pairingToken, deviceName: "Ann's iPhone", devicePublicKey: { kty, crv, x, y } });
  assert.equal(paired.status, 200);
  token = paired.json.accessToken;

  const { capabilities, piVersion } = (await call("GET", "/server/info")).json;
  assert.equal(piVersion, JSON.parse(readFileSync(join(import.meta.dirname, "../node_modules/@earendil-works/pi-roam/package.json"), "utf8")).version);
  assert.deepEqual([capabilities.sessionDefaults, capabilities.surfaces.serverSettings], [{ version: 2 }, false]);
  const field = await place("Field");
  assert.deepEqual(await call("PUT", `/workspaces/${field}/session-defaults`, { model: "faux/faux-thinking", thinking: "medium" }), { status: 200, json: { ok: true } });
  assert.deepEqual((await stored(field))?.model, choice("faux-thinking", "medium"));
  assert.equal((await call("GET", `/models?place=${field}`)).json.defaults.title, "Field");
  assert.deepEqual(await call("GET", "/models?place=nowhere"), { status: 404, json: { error: "Not found" } });
  // Oppi's own server-wide default is none of this.
  assert.equal((await call("PUT", "/pi/default-model", { model: "faux/faux-1" })).status, 404);

  assert.equal((await call("DELETE", `/auth/devices/${paired.json.deviceId}`)).status, 200);
  assert.equal((await call("PUT", `/workspaces/${field}/session-defaults`, { thinking: "low" })).status, 401);
  assert.equal((await call("GET", `/models?place=${field}`)).status, 401);
  assert.deepEqual((await stored(field))?.model, choice("faux-thinking", "medium"));
});
