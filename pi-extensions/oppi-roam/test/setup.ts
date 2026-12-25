// A real Pi Roam with this plugin, a made-up Tailscale and an https front: what the tests of the page "Oppi" and the script
// that shows its states (`scripts/dev-setup.ts`) start from.

import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { writeFileSync } from "node:fs";
import { type AddressInfo, createServer } from "node:net";
import { join } from "node:path";
import { AllPeople, BACKGROUND_CONTEXT as context, type Ctx, type PiRoamPrincipal, RequestInbox, type RequestView, SIGN_IN_STORAGE } from "@earendil-works/pi-roam/v1";
import { ServerCommands, ServerRuntime } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { Browser, DESKTOP, owner, type PagePerson, person, type Viewport } from "@earendil-works/pi-roam/v1/testing";
import { PhoneAddress, PhoneAlerts, PhoneExtras, PhonePairing } from "../pairing/contract.ts";
import { Settings } from "../pairing/settings.ts";
import { BASE } from "../plugin.ts";
import { madeUpTailscale } from "./front.ts";
import { GLOBAL, prepared } from "./roam.ts";

export const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
export const until = async <T>(what: string, is: () => T | Promise<T>): Promise<Exclude<NonNullable<T>, false>> => {
  for (const end = Date.now() + 20_000; ; await wait(25)) {
    const found = await is();
    if (found) return found as Exclude<NonNullable<T>, false>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};
export const freePort = async () => {
  const server = createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => server.once("listening", resolve));
  const { port } = server.address() as AddressInfo;
  await new Promise((resolve) => server.close(resolve));
  return port;
};

/** A Pi Roam with this plugin, a made-up Tailscale, and its owner's browser. */
export async function pi(files: { mobile?: object; alerts?: object } = {}) {
  const tailscale = madeUpTailscale();
  tailscale.there(false);
  const roam = await prepared((folder) => tailscale.use(folder));
  const ann = await owner(roam.server, context);
  /** A sign-in of `who`'s, as `provider` gives it. */
  const signedIn = async (who: PagePerson, provider = "owner"): Promise<PiRoamPrincipal> => {
    const { signIn } = await roam.server.host.root(async (ctx) => (await ctx.get(SignIns, {})).issue({ person: who.person, name: who.name, provider, subject: provider === "owner" ? who.person : "dev_other", label: "Test", kind: "browser" }, ctx), context);
    return { kind: "person", person: who.person, name: who.name, signIn };
  };
  const browser = await signedIn(ann);
  const data = () => roam.server.dataDir;
  const write = async (name: string, value: object | string) => {
    writeFileSync(join(data(), name), typeof value === "string" ? value : JSON.stringify(value), { mode: 0o600 });
    await (await roam.server.host.registry(ServerRuntime, context)).value.config.check(context);
  };
  if (files.mobile) await write("oppi.mobile.json", files.mobile);
  if (files.alerts) await write("oppi.mobile.alerts.json", files.alerts);
  const settings = async () => (await roam.server.host.registry(Settings, context)).value;
  /** Runs `work` with the page's four objects, as `who`. */
  const page = <T = any>(work: (held: { address: any; pairing: any; alerts: any; extras: any; ctx: Ctx }) => Promise<T>, who: PiRoamPrincipal = browser): Promise<T> =>
    roam.as(who, async (ctx) => work({ address: await ctx.get(PhoneAddress, {}), pairing: await ctx.get(PhonePairing, {}), alerts: await ctx.get(PhoneAlerts, {}), extras: await ctx.get(PhoneExtras, {}), ctx: ctx as Ctx }));
  return { roam, tailscale, ann, browser, signedIn, write, data, settings, page };
}
export type Pi = Awaited<ReturnType<typeof pi>>;

export const inviteIn = (link: string) => JSON.parse(Buffer.from(JSON.parse(Buffer.from(new URL(link).searchParams.get("invite") ?? "", "base64url").toString()).signedPayload, "base64url").toString()) as { host: string; port: number; pairingToken: string };
let addresses = 0;
/** A phone at Roam's own port, as the gate hands it on. */
export function scripted(pi: Pi, deviceName: string, more: object = {}) {
  const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  const from = `100.64.1.${(addresses += 1)}`;
  let waiting: Record<string, unknown> = {};
  const call = async (path: string, body: object) => {
    const answer = await fetch(`http://127.0.0.1:${pi.roam.server.port}${BASE}${path}`, { method: "POST", headers: { "content-type": "application/json", "x-oppi-from": from }, body: JSON.stringify(body) });
    return { status: answer.status, json: (await answer.json().catch(() => undefined)) as any };
  };
  return {
    pair: async (link: string) => {
      const answer = await call("/pair", { pairingToken: inviteIn(link).pairingToken, deviceName, devicePublicKey: { kty, crv, x, y }, ...more });
      if (answer.status === 202) waiting = answer.json;
      return answer;
    },
    poll: async () => (await call("/pair/approval-status", { approvalId: waiting.approvalId, pendingToken: waiting.pendingToken })).status,
  };
}
export const inbox = (pi: Pi, type: string): Promise<readonly RequestView[]> =>
  pi.roam.as(pi.ann, async (ctx) => (await (await ctx.get(RequestInbox, {})).actionablePage({ limit: 100 }, ctx)).rows.filter((row) => row.type === type));
export const oppiPair = async (pi: Pi) => (await pi.roam.server.host.registry(ServerCommands, context)).value.get("oppi-pair")!.run(context) as Promise<{ url: string; expiresAt: number }>;
/** Reads a state member until `is` holds for it. */
export const state = <T = any>(pi: Pi, object: "address" | "pairing" | "alerts" | "extras", member: string, is: (value: any) => T) => until(`${object}.${member}`, () => pi.page(async (held) => is(held[object][member].value)));

/** Another person, Admin of all of the Pi, but not its owner. */
export async function otherAdmin(pi: Pi): Promise<PagePerson> {
  const global = await pi.roam.at(pi.ann, GLOBAL, async (held) => (held as unknown as { info: { value: { workspace: string } } }).info.value.workspace);
  return person(pi.roam.server, { name: "Eve", in: [global as never], role: "admin" }, context);
}

/** Another person whom the machine's owner made an owner too. */
export async function otherOwner(pi: Pi): Promise<PagePerson> {
  const bob = await person(pi.roam.server, { name: "Bob" }, context);
  await pi.roam.as(pi.ann, async (ctx) => (await ctx.get(AllPeople, {})).setOwner({ person: bob.person, owner: true }, ctx));
  return bob;
}

/** The page "Oppi" in a browser, or another at `path`, signed in as `who`; `provider` "oppi.mobile": as a page a phone opened is. */
export async function openPage(pi: Pi, { path = "/?app=oppi.mobile.setup", size = DESKTOP as Viewport, scheme = "light" as "light" | "dark", provider = "owner", who = pi.ann } = {}): Promise<Browser> {
  const { token } = await pi.roam.server.host.root(
    async (ctx) => (await ctx.get(SignIns, {})).issue({ person: who.person, name: who.name, provider, subject: provider === "owner" ? who.person : "dev_page", label: "Browser", kind: "browser" }, ctx),
    context,
  );
  const page = await Browser.start();
  await page.size(size);
  await page.colorScheme(scheme);
  const origin = `http://127.0.0.1:${pi.roam.server.port}`;
  await page.open(`${origin}/_pi-roam/signed-in`);
  await page.evaluate(`localStorage.setItem(${JSON.stringify(SIGN_IN_STORAGE)}, ${JSON.stringify(token)})`);
  await page.open(`${origin}${path}`);
  return page;
}
