#!/usr/bin/env bun
// Development only: a scripted phone and a stand-in push relay against `dev-roam.ts`, with its environment. Questions
// answered on the phone, and alerts for a phone that is away, through a plugin update and a restart of Pi Roam. Sends
// nothing off this computer. OPPI_ROAM_DEV_PLUGIN is the installed plugin's folder, a copy: its update is made there.
import { generateKeyPairSync, sign } from "node:crypto";
import { readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { openPush, registration, standInRelay, VECTORS } from "../test/relay.ts";
import { desktop, invite as newInvite, pairPhone, roam, signIn, touch } from "./dev-desktop.ts";

process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0";
const dir = process.env.OPPI_ROAM_DEV_DIR ?? "/tmp/oppi-roam-dev";
const [port] = (process.env.OPPI_ROAM_DEV_PORTS ?? "18799").split(",");
type Frame = Record<string, any>;
let failures = 0;
const check = (what: string, ok: unknown, detail?: unknown) => {
  if (!ok) failures += 1;
  console.log(`${ok ? "ok  " : "FAIL"} ${what}${ok || detail === undefined ? "" : `: ${JSON.stringify(detail).slice(0, 600)}`}`);
};
const until = async <T>(is: () => T | Promise<T>, ms = 30_000): Promise<T> => {
  for (const end = Date.now() + ms; ; await Bun.sleep(50)) {
    const found = await is();
    if (found || Date.now() > end) return found;
  }
};

for (const { valid } of [VECTORS, VECTORS.xwing]) for (const each of valid) check(`the stand-in phone reads the app's test envelope ${each.name}`, (await openPush(each.envelope, VECTORS.server.publicKey, VECTORS.now)).v === 1);

await newInvite();
const envelope = JSON.parse(Buffer.from(new URL(readFileSync(join(dir, "invite.txt"), "utf8")).searchParams.get("invite")!, "base64url").toString());
const invite = JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString());
const base = `https://${invite.host}:${invite.port}`;
const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
let token = "";
const call = async (method: string, path: string, body?: unknown) => {
  const answer = await fetch(base + path, {
    method,
    headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
  return { status: answer.status, json: (await answer.json().catch(() => undefined)) as Frame };
};
const paired = (await pairPhone((path, body) => call("POST", path, body), { pairingToken: invite.pairingToken, deviceName: "Test phone", devicePublicKey: { kty, crv, x, y } } as { deviceName: string })).json;
const { deviceId } = paired;
token = paired.accessToken;
check("the phone pairs", token, paired);
/** Every provider there is, allowed by the person of this phone. */
const sharing = { providers: (await call("GET", "/models")).json.models.map(({ provider }: { provider: string }) => ({ id: provider })) };
/** A new access token, as the app gets one: also what it does after Pi Roam restarted. */
const renew = async () => {
  const { json } = await call("POST", "/auth/challenge", { deviceId });
  const signature = sign("sha256", Buffer.from(`${json.audience}.${json.nonce}`), { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  token = (await call("POST", "/auth/refresh", { deviceId, nonce: json.nonce, signature })).json.accessToken;
};

const open = async (path: string) => {
  const frames: Frame[] = [];
  const socket = new WebSocket(base.replace("https", "wss") + path, { headers: { authorization: `Bearer ${token}` }, tls: { rejectUnauthorized: false } } as never);
  socket.onmessage = ({ data }) => void frames.push(JSON.parse(String(data)));
  await new Promise((resolve) => (socket.onopen = resolve));
  let count = 0;
  const send = (frame: Frame) => socket.send(JSON.stringify({ sharing, ...frame }));
  return {
    frames,
    send,
    close: () => socket.close(1001),
    watch: (page: string, entry = "oppi.inbox") => {
      const watch = `w${(count += 1)}`;
      send({ type: "watch", watch, entry, scope: "server", page, v: 1 });
      const newest = () => frames.findLast((frame) => frame.watch === watch && frame.type === "value")?.value as Frame | undefined;
      return {
        until: (is: (value: Frame) => unknown) => until(() => { const value = newest(); return value && is(value) ? value : undefined; }),
        act: async (action: string, row?: string, values: Frame = {}) => {
          const id = `c${(count += 1)}`;
          send({ type: "act", watch, call: id, action, ...(row ? { row } : {}), values: Object.entries(values).map(([field, value]) => ({ field, value })) });
          return until(() => frames.find((frame) => frame.type === "result" && frame.call === id));
        },
      };
    },
  };
};
type Row = Frame;
const sectionOf = (page: Frame | undefined, title: string) => page?.sections?.find((section: Frame) => section.id !== "history" && section.rows[0]?.title === title);
const past = (page: Frame | undefined, title: string): Row | undefined => page?.sections?.find((section: Frame) => section.id === "history")?.rows.find((row: Row) => row.title === title);

const settings = join(dir, "pi", "oppi.mobile.alerts.json");
rmSync(settings, { force: true });
const relay = await standInRelay();
const fingerprint = () => call("GET", "/server/info").then(({ json }) => json);
check("without a relay the app is told of none", !(await until(async () => { const info = await fingerprint(); return "pushNotifications" in info.capabilities ? undefined : info; }))?.capabilities.pushNotifications);
const info = await fingerprint();
check("Inbox leads the sidebar", info.sidebar[0]?.title === "Inbox", info.sidebar);
const body = (sendToken = "osp1.r.p.one") => registration({ device: deviceId, key: privateKey, fingerprint: info.identity.fingerprint, relay: relay.origin, sendToken });
check("and registering is refused", (await call("PUT", "/me/push-registration", body())).json.error === "push_disabled");
writeFileSync(settings, JSON.stringify({ relay: relay.origin }));
check("with one it is", (await until(async () => (await fingerprint()).capabilities.pushNotifications))?.relay === relay.origin);
const registered = await call("PUT", "/me/push-registration", body());
check("the phone registers, and gets the key it pinned", registered.status === 200 && registered.json.serverPublicKey === envelope.publicKey, registered);
const read = async () => Promise.all(relay.pushed.map((each) => openPush(each.envelope, envelope.publicKey)));

let app = await open("/screens/stream");
let list = app.watch("list");
const first = await list.until(({ title }) => title);
console.log(JSON.stringify(first));
check("the empty Inbox", first?.state?.title === "All caught up" || first?.sections.length, first);
const alerts = app.watch("alerts");
const switches = await alerts.until(({ sections }) => sections);
console.log(JSON.stringify(switches));
check("every alert is off at first, but for notices, which a project's switch holds back", switches?.sections[0].rows.every(({ id, value }: Row) => value === (id === "notices")), switches);
check("and this phone can get them", /Gets alerts/.test(switches?.sections[1].rows[0].text), switches?.sections[1]);
for (const row of ["requests", "sessions"]) await alerts.act("switch", row, { [row]: true });
check("turned on, one by one", await alerts.until(({ sections }) => sections[0].rows.every(({ value }: Row) => value === true)));

const desk = await desktop(await signIn());
const run = Date.now().toString(36);
const project = `Garden ${run}`;
const place = await desk.place(project);
await desk.close();
const model = (await call("GET", "/models")).json.models[0].id;
const session = async (prompt: string, name: string) => (await call("POST", `/workspaces/${place}/sessions`, { model, sharing, prompt, name })).json.session.id as string;
const asked = await session(`ask {"question":"Plant the beans now?","choices":["Now","Later"],"why":"It may still freeze."}`, "Plan the beds");
const page = await list.until((value) => sectionOf(value, "Plant the beans now?"));
console.log(JSON.stringify(page));
const beans = sectionOf(page, "Plant the beans now?");
check("a session's question waits, with its answers", beans?.header === `Plan the beds · ${project}` && beans.rows.length === 3, page);
const chat = await open(`/workspaces/${place}/sessions/${asked}/stream`);
const card = await until(() => chat.frames.find(({ type }) => type === "extension_ui_request"));
console.log(JSON.stringify(card));
check("and in its chat, as the app's own card", card?.method === "ask" && card.questions[0].options.map(({ label }: Frame) => label).join() === "Now,Later" && card.sessionId === asked, card);
check("and to an app that asks for it", (await call("GET", `/sessions/${asked}/dialogs`)).json.dialogs[0]?.id === card?.id);
await Bun.sleep(7000);
check("no alert while the app is open", relay.pushed.length === 0, relay.pushed);
const [one, two] = await Promise.all([list.act("answer", beans.rows[1].id), list.act("answer", beans.rows[2].id)]);
check("two taps answer it once", [one, two].filter((each) => each?.ok).length === 1, [one, two]);
check("it goes from the chat", await until(() => chat.frames.some(({ type, id }) => type === "extension_ui_settled" && id === card?.id)));
check("and to History", (await list.until((value) => past(value, "Plant the beans now?")))?.sections.length);
chat.close();
app.close();

/** Alerts since the last look, once `count` more came and a while passed for one too many. */
let known = 0;
const news = async (what: string, count: number, prove: (all: Frame[]) => unknown) => {
  await until(() => relay.pushed.length >= known + count, 60_000);
  await Bun.sleep(8000);
  const all = (await read()).slice(known);
  known = relay.pushed.length;
  check(what, all.length === count && prove(all), all);
  for (const each of all) console.log(JSON.stringify(each));
};
// The session whose question was answered goes on, and he wrote to it.
await news("put away, what he answered is answered: one alert", 1, ([each]) => each?.event === "notify" && each.sessionId === asked && each.title === "Plan the beds" && each.subtitle === "Answered");
const away = await session(`ask {"question":"Water the ferns?"}`, "Ferns");
await news("away, its question is one alert", 1, ([each]) => each?.event === "blocked" && each.sessionId === away && each.body === "Water the ferns?");
await session("hello", "Say hello");
await news("a session he wrote to answers: one alert", 1, ([each]) => each?.event === "notify" && each.title === "Say hello");

// The plugin is updated while a push is on its way, and something new comes up meanwhile.
const plugin = process.env.OPPI_ROAM_DEV_PLUGIN;
if (plugin) {
  relay.how.slow = 4000;
  const pushes = relay.pushed.length;
  await session(`ask {"question":"In the middle of an update?"}`, "Update");
  await until(() => relay.pushed.length > pushes);
  touch(join(plugin, "inbox/alerts.ts"));
  // Refused while the plugin starts anew, the app would ask again too.
  const after = until(() => session(`ask {"question":"Just after it?"}`, "After").catch((error) => void console.log(`not taken yet: ${error}`)));
  const [applied, asked] = await Promise.all([roam("apply"), after]);
  check("a session starts around the update", asked);
  relay.how.slow = 0;
  console.log(applied.trim().split("\n").at(-1));
  await renew().catch(() => {});
  await news("across a plugin update: both questions, once each", 2, (all) => new Set(all.map((each) => each.body)).size === 2);
}

// Pi Roam is down while a relay that failed still owes one.
relay.how.status = 500;
await session(`ask {"question":"Before the restart?"}`, "Restart");
await Bun.sleep(8000);
await roam("stop");
relay.how.status = 200;
await roam("start", "--port", port!);
await news("across a restart: the one still owed, and none again", 1, ([each]) => each?.body === "Before the restart?");

await renew();
app = await open("/screens/stream");
list = app.watch("list");
const waiting = await list.until((value) => sectionOf(value, "Water the ferns?"));
const ferns = sectionOf(waiting, "Water the ferns?");
const form = app.watch(ferns.rows[1].push);
console.log(JSON.stringify(await form.until(({ submit }) => submit)));
check("after it, the Inbox still answers", (await form.act("submit", undefined, { answer: "Yes, a little" }))?.ok);
check("and says so", /Yes, a little/.test(String(past(await list.until((value) => past(value, "Water the ferns?")), "Water the ferns?")?.subtitle)));
console.log(JSON.stringify(past(await list.until((value) => past(value, "Water the ferns?")), "Water the ferns?")));

// A session's mark, on its project's page, in the app's events and in its list.
const garden = app.watch(place, "oppi.place");
const events = await open("/app/events/stream");
const marked = await session("hello", "Marked");
const marks = async (what: string, mark: string | null) => {
  const own = (rows: Frame[] = []) => rows.find(({ id }) => id === marked)?.mark;
  const onPage = await garden.until(({ sessions }) => own(sessions) === mark);
  const inEvents = await until(() => events.frames.findLast(({ sessionId }) => sessionId === marked)?.summary?.mark === mark);
  const listed = own((await call("GET", "/sessions/recent")).json.sessions);
  check(`${what}: ${mark}`, onPage && inEvents && listed === mark, [own((await garden.until(({ sessions }) => sessions))?.sessions), listed]);
};
await marks("a run under way", "working");
await marks("ended, never read before", null);
const reads = await desktop(await signIn());
await reads.read(marked);
const again = await open(`/workspaces/${place}/sessions/${marked}/stream`);
await until(() => again.frames.some(({ type }) => type === "connected"));
again.send({ type: "prompt", message: "hello again", clientTurnId: "m1", requestId: "m1" });
await marks("a run started from the chat", "working");
again.close();
await marks("answered after the phone left the chat", "unread");
await reads.read(marked);
await marks("read on the desktop", null);
const asks = await open(`/workspaces/${place}/sessions/${marked}/stream`);
await until(() => asks.frames.some(({ type }) => type === "connected"));
asks.send({ type: "prompt", message: `ask {"question":"Shall I go on?"}`, clientTurnId: "m2", requestId: "m2" });
await marks("it asks a question", "needs_you");
asks.close();
events.close();
await reads.close();

// Off with the phone connected: Roam goes on.
const chatting = await open(`/workspaces/${place}/sessions/${away}/stream`);
await until(() => chatting.frames.some(({ type }) => type === "connected"));
await roam("plugin", "off", "oppi.mobile");
const answers = async () => (await fetch(`http://127.0.0.1:${port}/`, { signal: AbortSignal.timeout(5000) })).status;
for (let at = 0; at < 5; at += 1, await Bun.sleep(1000)) check("the plugin off with a phone connected, Roam answers", (await answers().catch(() => 0)) === 200);
await roam("plugin", "on", "oppi.mobile");
await until(async () => (await call("GET", "/health").catch(() => undefined))?.status === 200);
await renew();
check("and on again, the phone is still registered", await until(async () => (await fingerprint()).capabilities?.pushNotifications));
check("the app turns its alerts off", (await call("DELETE", "/me/push-registration")).json?.ok && (await until(() => relay.released.length > 0)), relay.released);

await relay.close();
console.log(failures === 0 ? "all passed" : `${failures} failed`);
process.exit(failures === 0 ? 0 : 1);
