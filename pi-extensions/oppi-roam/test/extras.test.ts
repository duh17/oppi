import assert from "node:assert/strict";
import { chmodSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { it, mock, type TestContext } from "node:test";
import { BACKGROUND_CONTEXT as context, type PiRoamPrincipal, type SessionId, until as known, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionQuestions } from "../ask/contract.ts";
import { ProjectIcons } from "../icons/contract.ts";
import { PhoneExtras } from "../pairing/contract.ts";
import { Extras } from "../pairing/extras.ts";
import { DeviceStore } from "../pairing/store.ts";
import { PhoneCapabilities } from "../phone/phones.ts";
import { beforeTicks, GLOBAL } from "./roam.ts";
import { freePort } from "./port.ts";
import { oppiPair, otherAdmin, otherOwner, type Pi, pi, scripted, until, wait } from "./setup.ts";

// Agents' questions and project icons: off on a new install, on where the plugin ran before it had their ticks. Views of MCP
// servers, which are younger than the ticks: off on both.

const SEED = { kind: "emoji", value: "🌱" } as const;
const ON = { questions: true, icons: true };
const OFF = { questions: false, icons: false };

const made = async (test: TestContext, mobile: object = {}) => {
  const its = await pi({ mobile: { port: await freePort(), url: "https://pi.example:9443/", ...mobile } });
  test.after(() => its.roam.close());
  return its;
};
/** Whether each is on: for icons as the sidebar gets it and the app hears it. `ask.test.ts` has what agents get. */
const now = async ({ roam, ann }: Pi) => {
  const questions = await roam.server.host.root(async (ctx) => (await ctx.get(Extras, {})).questions.value.on, context);
  const icons = await roam.as(ann, async (ctx) => (await ctx.get(ProjectIcons, {})).on.value);
  const { placeIcons } = (await roam.server.host.registry(PhoneCapabilities, context)).value;
  assert.equal(placeIcons !== undefined, icons);
  return { questions, icons };
};
const becomes = (its: Pi, is: object) => until(JSON.stringify(is), async () => JSON.stringify(await now(its)) === JSON.stringify(is));
const decided = ({ roam }: Pi) => roam.server.host.root(async (ctx) => (await ctx.get(Extras, {})).decided.value, context);
const settled = (its: Pi) => until("the decision", () => decided(its));
const choose = (its: Pi, name: string, on: boolean) => its.page(({ extras, ctx }) => extras.choose({ name, on }, ctx));
const from = (its: Pi) => its.page(async ({ extras }) => ({ questions: extras.questions.value, icons: extras.icons.value }));
const paired = async (its: Pi) => assert.equal((await scripted(its, "Ann's iPhone").pair((await oppiPair(its)).url)).status, 200);
const project = async ({ roam, ann }: Pi) => {
  const { workspace } = await roam.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Orchard", input: { folder: roam.server.home } }, ctx));
  return workspace as WorkspaceId;
};
/** Its icon in the sidebar; undefined while there are none. */
const iconOf = ({ roam, ann }: Pi, of: WorkspaceId) =>
  roam.as(ann, async (ctx) => {
    const { on, projects } = await ctx.get(ProjectIcons, {});
    return on.value ? (await known(projects, (now) => now !== null, ctx))?.find((row) => row.project === of)?.icon : undefined;
  });
const setIcon = ({ roam, ann }: Pi, of: WorkspaceId) => roam.as(ann, async (ctx) => (await ctx.get(ProjectIcons, {})).choose({ project: of, icon: SEED }, ctx));
/** Opens the data as that of a version from before the ticks. */
const updated = async (its: Pi, between: (dataDir: string) => void = () => {}) => {
  await its.roam.restart((dataDir) => {
    beforeTicks(dataDir);
    between(dataDir);
  });
};

it("has both off on a new install, also once its first phone is paired", async (test) => {
  const its = await made(test);
  assert.deepEqual([await now(its), await from(its)], [OFF, { questions: { on: false, from: "none", file: null }, icons: { on: false, from: "none", file: null } }]);
  const orchard = await project(its);
  await assert.rejects(setIcon(its, orchard), /turned off on this Pi/);
  await paired(its);
  assert.deepEqual(await now(its), OFF);
  await its.roam.restart();
  await settled(its);
  assert.deepEqual([await now(its), await iconOf(its, orchard)], [OFF, undefined]);
  assert.deepEqual(its.roam.errors(), []);
});

it("keeps both on where a phone was paired before, and a tick taken away stays so", async (test) => {
  const its = await made(test);
  await paired(its);
  await updated(its);
  await settled(its);
  assert.deepEqual(await now(its), ON);
  const views = () => its.page(async ({ extras }) => extras.mcpViews.value);
  assert.deepEqual(await views(), { on: false, from: "none", file: null });
  await choose(its, "mcpViews", true);
  assert.deepEqual(await views(), { on: true, from: "page", file: null });
  await choose(its, "mcpViews", false);
  await its.roam.restart();
  assert.deepEqual(await now(its), ON);
  await choose(its, "questions", false);
  await becomes(its, { questions: false, icons: true });
  await its.roam.restart();
  assert.deepEqual([await now(its), (await from(its)).questions], [{ questions: false, icons: true }, { on: false, from: "page", file: null }]);
  assert.deepEqual(its.roam.errors(), []);
});

it("keeps both on where a phone was, though it is unpaired or its list is gone", async (test) => {
  const its = await made(test);
  await paired(its);
  const [{ signIn }] = (await its.roam.server.host.root(async (ctx) => (await (await ctx.get(SignIns, {})).rows.ofProvider.page({ provider: "oppi.mobile" }, 1, ctx)).items, context)) as unknown as [{ signIn: never }];
  await its.roam.server.host.root(async (ctx) => (await ctx.get(SignIns, {})).revoke({ person: its.ann.person, signIn }, ctx), context);
  await until("nobody paired", () => its.page(async ({ pairing }) => pairing.devices.value?.length === 0));
  await updated(its);
  await settled(its);
  assert.deepEqual(await now(its), ON);
  await its.roam.server.host.root(async (ctx) => (await ctx.get(DeviceStore, {})).rename({ device: "dev_old", name: "Old phone" }, ctx), context);
  await updated(its, (dataDir) => writeFileSync(join(dataDir, "oppi.mobile/devices.json"), '{"auth":{},"phones":{}}'));
  await settled(its);
  assert.deepEqual(await now(its), ON);
  assert.deepEqual(its.roam.errors(), []);
});

it("keeps both on where only an icon was chosen, and both off where nothing was", async (test) => {
  const its = await made(test);
  await updated(its);
  await settled(its);
  assert.deepEqual(await now(its), OFF);
  const orchard = await project(its);
  await choose(its, "icons", true);
  await becomes(its, { questions: false, icons: true });
  await setIcon(its, orchard);
  await updated(its);
  await settled(its);
  assert.deepEqual(await now(its), ON);
  assert.deepEqual(await iconOf(its, orchard), SEED);
  // Off shows none and keeps it.
  await choose(its, "icons", false);
  await becomes(its, { questions: true, icons: false });
  assert.equal(await iconOf(its, orchard), undefined);
  await its.roam.restart();
  await choose(its, "icons", true);
  await becomes(its, ON);
  assert.deepEqual(await iconOf(its, orchard), SEED);
  assert.deepEqual(its.roam.errors(), []);
});

it("takes devices it can't read for no sign that there are none", async (test) => {
  const its = await made(test);
  await paired(its);
  const file = (dataDir: string) => join(dataDir, "oppi.mobile/devices.json");
  await updated(its, (dataDir) => chmodSync(file(dataDir), 0o000));
  // Nothing that was there goes missing meanwhile, and nobody is let in who would count as from before.
  assert.deepEqual([await decided(its), await now(its)], [false, ON]);
  await assert.rejects(oppiPair(its), /the Mac may be locked/);
  chmodSync(file(its.data()), 0o600);
  await settled(its);
  assert.deepEqual(await now(its), ON);

  // One that is broken: decided at a later start.
  let whole = "";
  const said = mock.method(console, "error", () => {});
  await updated(its, (dataDir) => {
    whole = readFileSync(file(dataDir), "utf8");
    writeFileSync(file(dataDir), whole.slice(0, 40));
  });
  await until("a line in the log", () => said.mock.calls.some(({ arguments: [words] }) => /stay on until it is/.test(String(words))));
  said.mock.restore();
  assert.deepEqual([await decided(its), await now(its)], [false, ON]);
  await its.roam.restart((dataDir) => writeFileSync(file(dataDir), whole));
  await settled(its);
  assert.deepEqual(await now(its), ON);
});

it("lets no phone in before that is decided, so that a new one doesn't pass for an old one", async (test) => {
  const its = await made(test);
  const part = join(its.roam.dir, "oppi/pairing/extras.ts");
  const words = readFileSync(part, "utf8");
  const slow = words.replace("if (!store.decided.value) await store.decide(", "if (!store.decided.value) await new Promise((resolve) => setTimeout(resolve, 1_500)), await store.decide(");
  assert.notEqual(slow, words);
  await updated(its, () => writeFileSync(part, slow));
  await until("the address", async () => (await its.settings())?.address);
  assert.equal(await decided(its), false);
  await paired(its);
  await settled(its);
  assert.deepEqual(await now(its), OFF);
  assert.deepEqual(its.roam.errors(), []);
});

it("goes by the files until something is chosen on the page, and says so", async (test) => {
  const its = await made(test, { questions: true });
  const mobile = (questions?: boolean) => its.write("oppi.mobile.json", questions === undefined ? {} : { questions });
  const icons = (off?: boolean) => its.write("oppi.mobile.icons.json", off === undefined ? {} : { off });
  // On in a file beats the new install.
  await becomes(its, { questions: true, icons: false });
  await icons(false);
  await becomes(its, ON);
  assert.deepEqual(await from(its), { questions: { on: true, from: "file", file: true }, icons: { on: true, from: "file", file: true } });
  await icons(true);
  await becomes(its, { questions: true, icons: false });
  await mobile(false);
  await becomes(its, OFF);
  await choose(its, "questions", true);
  await choose(its, "icons", true);
  await becomes(its, ON);
  assert.deepEqual(await from(its), { questions: { on: true, from: "page", file: false }, icons: { on: true, from: "page", file: false } });
  await its.roam.restart();
  assert.deepEqual(await now(its), ON);
  // What it says next takes the choice's place, and the choice doesn't come back.
  await mobile(true);
  await mobile(false);
  await becomes(its, { questions: false, icons: true });
  // Gone from the file, a choice stays.
  await icons();
  await becomes(its, { questions: false, icons: true });
  await until("the page's", async () => (await from(its)).icons.file === null);
  await mobile();
  await until("neither", async () => (await from(its)).questions.from === "none");
  assert.deepEqual(await now(its), { questions: false, icons: true });
  assert.deepEqual(its.roam.errors(), []);

  // Off in a file beats that it ran before.
  const old = await made(test, { questions: false });
  await paired(old);
  await updated(old);
  await settled(old);
  assert.deepEqual(await now(old), { questions: false, icons: true });
  assert.deepEqual(old.roam.errors(), []);
});

it("gives agents the tools at once while questions are on, however the look at a chat's earlier ones goes", async (test) => {
  const its = await made(test);
  await choose(its, "questions", true);
  const part = join(its.roam.dir, "oppi/ask/asked.ts");
  const words = readFileSync(part, "utf8");
  const session = "s" as SessionId;
  const tools = () => Promise.race([its.roam.as({ kind: "worker", session } as PiRoamPrincipal, async (ctx) => (await ctx.get(SessionQuestions, { session })).tools.value), wait(5_000).then(() => "late")]);
  for (const look of ["await new Promise(() => {});", 'throw new Error("no answer");']) {
    const broken = words.replace("  for (const closed", `  ${look}\n  for (const closed`);
    assert.notEqual(broken, words);
    await its.roam.restart(() => writeFileSync(part, broken));
    assert.equal(await tools(), "both", look);
    await choose(its, "questions", false);
    await until("none", async () => (await tools()) === "none");
    await choose(its, "questions", true);
    await until("both", async () => (await tools()) === "both");
  }
});

it("is the machine owner's to choose, in a browser of their own", async (test) => {
  const its = await made(test);
  const bob = await its.signedIn(await otherOwner(its));
  const inApp = await its.signedIn(its.ann, "oppi.mobile");
  const plain = its.ann as unknown as PiRoamPrincipal;
  for (const [who, why] of [[bob, "another owner"], [await its.signedIn(await otherAdmin(its)), "an Admin"], [inApp, "a page a phone opened"], [plain, "server code that acts for the owner"], [{ kind: "worker", session: "s" } as never, "an agent"]] as const)
    await assert.rejects(its.roam.as(who, async (ctx) => (await ctx.get(PhoneExtras, {})).choose({ name: "icons", on: true }, ctx)), /machine's owner only|the owner in a browser|forbidden/, why);
  assert.deepEqual(await now(its), OFF);
  await choose(its, "icons", true);
  await becomes(its, { questions: false, icons: true });
  assert.deepEqual(its.roam.errors(), []);
});
