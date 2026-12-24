#!/usr/bin/env bun
// Development only: two scripted phones and a stand-in push relay against `dev-roam.ts`, with its environment and a Pi of
// its own: the first pairs alone, the second needs a yes, the first hears of it. Then the desktop's yes, an update of the
// plugin, and what is left once every phone is lost. OPPI_ROAM_DEV_PLUGIN is the installed plugin's folder, a copy.
import { generateKeyPairSync, sign } from "node:crypto";
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { openPush, registration, standInRelay } from "../test/relay.ts";
import { answerDevice, invite as newInvite, roam, touch } from "./dev-desktop.ts";

process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0";
const dir = process.env.OPPI_ROAM_DEV_DIR ?? "/tmp/oppi-roam-dev";
type Frame = Record<string, any>;
let failures = 0;
const check = (what: string, ok: unknown, detail?: unknown) => {
  if (!ok) failures += 1;
  console.log(`${ok ? "ok  " : "FAIL"} ${what}${ok || detail === undefined ? "" : `: ${JSON.stringify(detail).slice(0, 600)}`}`);
};
const until = async <T>(is: () => T | Promise<T>, ms = 20_000): Promise<T> => {
  for (const end = Date.now() + ms; ; await Bun.sleep(50)) {
    const found = await is();
    if (found || Date.now() > end) return found;
  }
};

/** Whether `device`, asking as the app does, is told `status`. */
const told = async (device: { poll(): Promise<number> }, status: number) => {
  for (let tries = 0; tries < 20; tries += 1, await Bun.sleep(1000)) if ((await device.poll().catch(() => 0)) === status) return true;
  return false;
};

let serverKey = "";
let fingerprint = "";
async function scripted(deviceName: string) {
  await newInvite();
  const envelope = JSON.parse(Buffer.from(new URL(readFileSync(join(dir, "invite.txt"), "utf8")).searchParams.get("invite")!, "base64url").toString());
  const { host, port, pairingToken, fingerprint: its } = JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString());
  [serverKey, fingerprint] = [envelope.publicKey, its];
  const base = `https://${host}:${port}`;
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
  const signed = (words: string) => sign("sha256", Buffer.from(words), { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  let token = "";
  let device = "";
  let waiting: Frame = {};
  const call = async (method: string, path: string, body?: unknown) => {
    const answer = await fetch(base + path, {
      method,
      headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    return { status: answer.status, json: (await answer.json().catch(() => undefined)) as Frame };
  };
  const taken = ({ status, json }: Awaited<ReturnType<typeof call>>) => {
    if (status === 200) [token, device] = [json.accessToken, json.deviceId];
    return status;
  };
  return {
    call,
    pair: async () => {
      const answer = await call("POST", "/pair", { pairingToken, deviceName, devicePublicKey: { kty, crv, x, y } });
      if (answer.status === 202) waiting = answer.json;
      return taken(answer);
    },
    poll: async () => taken(await call("POST", "/pair/approval-status", waiting)),
    yes: ({ id, keyThumbprint }: Frame) => call("POST", `/auth/pairing-approvals/${id}/approve`, { signature: signed(`oppi:pair-approve:v1.${id}.${keyThumbprint}`) }),
    renew: async () => {
      const { json } = await call("POST", "/auth/challenge", { deviceId: device });
      token = (await call("POST", "/auth/refresh", { deviceId: device, nonce: json.nonce, signature: signed(`${json.audience}.${json.nonce}`) })).json.accessToken;
      return Boolean(token);
    },
    register: (relay: string) => call("PUT", "/me/push-registration", registration({ device, key: privateKey, fingerprint, relay, sendToken: `osp1.r.p.${device}` })),
    unpair: () => call("DELETE", `/auth/devices/${device}`),
    sidebar: async () => ((await call("GET", "/server/info")).json.sidebar as Frame[]).map(({ title }) => title),
    events: async () => {
      const frames: Frame[] = [];
      const socket = new WebSocket(`${base.replace("https", "wss")}/app/events/stream`, { headers: { authorization: `Bearer ${token}` }, tls: { rejectUnauthorized: false } } as never);
      socket.onmessage = ({ data }) => void frames.push(JSON.parse(String(data)));
      await new Promise((resolve) => (socket.onopen = resolve));
      return { frames, close: () => socket.close() };
    },
  };
}

rmSync(join(dir, "pi", "oppi.mobile.alerts.json"), { force: true });
const phone = await scripted("Ann's iPhone");
check("the first device pairs with its invite alone", (await phone.pair()) === 200);
const app = await phone.events();
const tablet = await scripted("Ann's iPad");
check("the second waits", (await tablet.pair()) === 202 && (await tablet.poll()) === 202);
const sheet = await until(() => app.frames.find(({ type }) => type === "pairing_approval_requested"));
console.log(JSON.stringify(sheet));
check("the first is asked, in the app's own sheet", sheet?.approval.deviceName === "Ann's iPad" && /Code \d{6}$/.test(sheet.approval.source), sheet);
check("a wrong key's yes is refused", (await tablet.yes(sheet!.approval)).status === 401 && (await tablet.poll()) === 202);
check("its yes lets the second in", (await phone.yes(sheet!.approval)).status === 200 && (await tablet.poll()) === 200);
check("the first's sidebar says so, without a relay", await until(async () => (await phone.sidebar()).includes("New Device Paired")), await phone.sidebar());
check("the second's doesn't", !(await tablet.sidebar()).includes("New Device Paired"));
app.close();

const relay = await standInRelay();
writeFileSync(join(dir, "pi", "oppi.mobile.alerts.json"), JSON.stringify({ relay: relay.origin }), { mode: 0o600 });
check("both register for alerts", await until(async () => (await Promise.all([phone, tablet].map((each) => each.register(relay.origin)))).every(({ status }) => status === 200)));
const read = async (from = 0) => Promise.all(relay.pushed.slice(from).map(async ({ token, envelope }) => ({ token, ...(await openPush(envelope, serverKey)) }) as Frame));
/** Whether both phones were told `body` as `event`, once each. */
const both = async (event: string, body: RegExp, from: number) => {
  await until(() => relay.pushed.length >= from + 2);
  await Bun.sleep(1500);
  const all = await read(from);
  for (const each of all) console.log(JSON.stringify(each));
  return all.length === 2 && new Set(all.map(({ token }) => token)).size === 2 && all.every((each) => each.event === event && body.test(each.body));
};
const spare = await scripted("Spare iPhone");
check("a third waits", (await spare.pair()) === 202);
check("both put away are asked, sealed, though no alert is turned on", await both("pairing_approval", /^Spare iPhone wants to pair\.$/, 0));
check("the owner says yes at the desktop", await answerDevice("Spare iPhone"));
check("which lets it in", await told(spare, 200));
check("and both hear that it was paired", await both("device_enrolled", /^Spare iPhone was paired \d+ \w+, \d\d:\d\d\.$/, 2));

const refused = await scripted("Refused");
check("a device declined at the desktop", (await refused.pair()) === 202 && (await answerDevice("Refused", false)) && (await told(refused, 403)));

const plugin = process.env.OPPI_ROAM_DEV_PLUGIN;
if (plugin) {
  const late = await scripted("Late");
  check("one waits while the plugin is updated", (await late.pair()) === 202);
  touch(join(plugin, "phone/devices.ts"));
  console.log((await roam("apply")).trim().split("\n").at(-1));
  check("it is forgotten, and asks again with a new invite", await told(late, 404));
  check("the paired phones go on without pairing again", (await Promise.all([phone, tablet, spare].map((each) => each.renew()))).every(Boolean));
  check("and nobody hears twice of a device", (await Bun.sleep(3000), (await read()).filter(({ event }) => event === "device_enrolled").length === 2), await read());
}

for (const each of [phone, tablet, spare]) {
  await each.unpair();
  await until(async () => !(await each.renew()));
}
const anew = await scripted("Bought anew");
check("once none is paired, the next is the first again", (await anew.pair()) === 200);
const devices = join(dir, "pi", "oppi.mobile", "devices.json");
check("no file holds a device that waited, or a key for the desktop's yes", existsSync(devices) && !/Refused|Late|PRIVATE/.test(readFileSync(devices, "utf8")));
await anew.unpair();
await relay.close();
console.log(failures === 0 ? "all passed" : `${failures} failed`);
process.exit(failures === 0 ? 0 : 1);
