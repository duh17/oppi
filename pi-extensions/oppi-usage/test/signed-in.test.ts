// A plan sign-in with Pi Roam's own Anthropic kind. The sign-in is made up, and so is every server.

import assert from "node:assert/strict";
import { afterEach, beforeEach, it } from "node:test";
import { BACKGROUND_CONTEXT as context, PI_WORKSPACE, until } from "@earendil-works/pi-roam/v1";
import { FileVaultKind } from "@earendil-works/pi-roam/v1/secrets";
import { OneThing, ThingKinds } from "@earendil-works/pi-roam/v1/server";
import { CredentialSignIns } from "@earendil-works/pi-roam/v1/server/auth";
import { within } from "@earendil-works/pi-roam/v1/testing";
import { asked, servers } from "./net.ts";
import { world } from "./plugins/world.ts";
import { eventually, roam, type Roam } from "./roam.ts";

const KIND = "pi.providers.anthropic";
const SIGN_IN = "platform.claude.com";
const HOUR = 3_600_000;
const MINUTE = 60_000;
const NOTE = { note: "Read" };

let r: Roam;
let provider: string;
const { now } = Date;
let ahead = 0;
/** Moves this process's clock on, Pi Roam's with it. */
const pass = (ms: number) => {
  ahead += ms;
  Date.now = () => now() + ahead;
};
/** The provider as server code holds it. */
const held = <T>(work: (held: any, ctx: any) => Promise<T>): Promise<T> =>
  r.server.host.root(async (ctx) => {
    const contract = (r.server.host.usableRegistry(ThingKinds) as any).value.get(KIND).value.contract;
    return work(await ctx.get(contract, { workspace: PI_WORKSPACE, thing: provider } as never), ctx);
  }, context);
const status = () => held(async ({ info }, ctx) => ((await until(info, () => true, ctx)) as any).status);
/** What a chat's request asks. */
const chat = () => held(({ authorize }, ctx) => authorize({}, ctx)).then(({ auth }: any) => auth.apiKey as string);
const state = async () => (await r.usage("Plan"))?.state;
/** The network is there, and the sign-in server renews. */
const online = () => {
  let count = 0;
  servers[SIGN_IN] = ({ method }) => (method === "HEAD" ? new Response(null, { status: 404 }) : Response.json({ access_token: `sk-ant-oat01-MADE-UP-${(count += 1)}`, refresh_token: "sk-ant-ort01-MADE-UP", expires_in: 3_600 }));
};
const offline = () => {
  servers[SIGN_IN] = () => {
    throw new TypeError("fetch failed");
  };
};
const renewals = () => asked.filter(({ method }) => method === "POST").length;

beforeEach(async () => {
  r = await roam();
  world.reads.anthropic = () => NOTE;
  online();
  const attempt = await r.server.host.root(async (ctx) => {
    const vault = (await ctx.get(OneThing, { kind: FileVaultKind.name })).thing;
    await until(vault, (id) => id !== "", within("the file vault", ctx));
    const signIns = await ctx.get(CredentialSignIns, { person: r.ann.person });
    return signIns.hold({ flow: KIND as never, credential: { type: "oauth", access: "sk-ant-oat01-MADE-UP", refresh: "sk-ant-ort01-MADE-UP", expires: Date.now() + HOUR } }, ctx);
  }, context);
  ({ thing: provider } = await r.place<{ thing: string }>(PI_WORKSPACE, (at, ctx) => at.makeThing({ kind: KIND, name: "Plan", input: { attempt } }, ctx)));
  await eventually("its usage", async () => (await state()) === "ok");
  // Its token is due.
  pass(2 * HOUR);
  asked.length = 0;
});
afterEach(async () => {
  Date.now = now;
  ahead = 0;
  await r?.close();
});

it("looking at the usage while the network is away leaves the sign-in as it is", async () => {
  offline();
  assert.equal(await state(), "failed");
  assert.deepEqual([await status(), renewals()], ["signedIn", 0]);
  // A server that is there but broken renews nothing either.
  servers[SIGN_IN] = () => new Response(null, { status: 503 });
  pass(MINUTE + 1);
  assert.equal(await state(), "failed");
  assert.equal(await status(), "signedIn");
  online();
  assert.equal(await chat(), "sk-ant-oat01-MADE-UP-1");
  pass(MINUTE + 1);
  assert.equal(await state(), "ok");
  // Whether the server is there was asked without a word of the sign-in.
  for (const { method, headers } of asked) if (method === "HEAD") assert.deepEqual([...headers], []);
});

it("a good sign-in that Pi Roam holds for ended is tried again now and then, and works again", async () => {
  offline();
  await assert.rejects(chat());
  assert.equal(await status(), "signInAgain");
  online();
  asked.length = 0;
  // Pi Roam refuses this one itself, as it is too soon.
  assert.equal(await state(), "signInAgain");
  for (let count = 0; count < 4; count += 1) {
    pass(MINUTE);
    assert.equal(await state(), "signInAgain");
  }
  assert.equal(renewals(), 0);
  pass(MINUTE + 1);
  assert.equal(await state(), "ok");
  assert.deepEqual([await status(), renewals()], ["signedIn", 1]);
});

it("one that did end is tried no oftener than every five minutes", async () => {
  servers[SIGN_IN] = ({ method }) => new Response("{}", { status: method === "HEAD" ? 404 : 400 });
  assert.equal(await state(), "signInAgain");
  for (let count = 0; count < 11; count += 1) {
    pass(MINUTE);
    assert.equal(await state(), "signInAgain");
  }
  assert.equal(renewals(), 3);
});
