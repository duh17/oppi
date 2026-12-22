#!/usr/bin/env bun
// Development only: a scripted phone against `dev-roam.ts`. Pairs with the invite, then checks what the app relies on.
import { generateKeyPairSync, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { $ } from "bun";
import { crc32, deflateSync } from "node:zlib";

process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0";
const dir = process.env.OPPI_ROAM_DEV_DIR ?? "/tmp/oppi-roam-dev";
let failures = 0;
const check = (what: string, ok: unknown, detail?: unknown) => {
  if (!ok) failures += 1;
  console.log(`${ok ? "ok  " : "FAIL"} ${what}${ok || detail === undefined ? "" : `: ${JSON.stringify(detail).slice(0, 400)}`}`);
};

const envelope = JSON.parse(Buffer.from(new URL(readFileSync(join(dir, "invite.txt"), "utf8")).searchParams.get("invite")!, "base64url").toString());
const invite = JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString());
const base = `https://${invite.host}:${invite.port}`;
const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
let token = "";
const call = async (method: string, path: string, body?: unknown, raw = false) => {
  const answer = await fetch(base + path, {
    method,
    headers: { ...(token ? { authorization: `Bearer ${token}` } : {}), ...(raw ? {} : { "content-type": "application/json" }) },
    ...(body === undefined ? {} : { body: raw ? (body as Uint8Array) : JSON.stringify(body) }),
  });
  const bytes = new Uint8Array(await answer.arrayBuffer());
  const type = answer.headers.get("content-type") ?? "";
  return { status: answer.status, type, bytes, json: type.includes("json") ? JSON.parse(new TextDecoder().decode(bytes)) : undefined };
};

check("no sign-in is refused", (await call("GET", "/workspaces")).status === 401);
check("a wrong invite is refused", (await call("POST", "/pair", { pairingToken: "pt_no", devicePublicKey: { kty, crv, x, y } })).status === 401);
const pair = { pairingToken: invite.pairingToken, deviceName: "Test phone", devicePublicKey: { kty, crv, x, y } };
const paired = await call("POST", "/pair", pair);
check("the invite pairs", paired.status === 200 && paired.json?.accessToken, paired.json);
check("the invite works once", (await call("POST", "/pair", pair)).status === 401);
const { deviceId, refreshChallenge } = paired.json;
const signature = sign("sha256", Buffer.from(`${refreshChallenge.audience}.${refreshChallenge.nonce}`), { key: privateKey, dsaEncoding: "ieee-p1363" });
const fresh = await call("POST", "/auth/refresh", { deviceId, nonce: refreshChallenge.nonce, signature: signature.toString("base64url") });
check("the device key renews the token", fresh.status === 200 && fresh.json?.accessToken !== paired.json.accessToken, fresh.json);
token = fresh.json.accessToken;

const info = await call("GET", "/server/info");
check("server info", info.json?.capabilities?.conversationStream?.version === 3, info.json);
const models = await call("GET", "/models");
check("models", models.json?.models?.length > 0, models.json);
const made = await call("POST", "/workspaces/global/sessions", { model: models.json?.models?.[0]?.id });
const id = made.json?.session?.id;
check("a new session", made.status === 201 && id, made.json);
const workspaces = await call("GET", "/workspaces");
check("workspaces", workspaces.json?.workspaces?.some((each: { id: string }) => each.id === "global"), workspaces.json);
check("the session is listed", (await call("GET", "/sessions/recent")).json?.sessions?.some((each: { id: string }) => each.id === id));

type Frame = Record<string, any>;
const open = async (path: string) => {
  const frames: Frame[] = [];
  const socket = new WebSocket(base.replace("https", "wss") + path, { headers: { authorization: `Bearer ${token}` }, tls: { rejectUnauthorized: false } } as never);
  const state = { closed: undefined as number | undefined };
  socket.onmessage = ({ data }) => void frames.push(JSON.parse(String(data)));
  socket.onclose = ({ code }) => void (state.closed = code);
  const wait = async (what: (frame: Frame) => unknown, ms = 20_000) => {
    for (const end = Date.now() + ms; Date.now() < end; await Bun.sleep(25)) {
      const found = frames.find(what);
      if (found) return found;
    }
    return undefined;
  };
  return { socket, frames, wait, state, send: (frame: Frame) => socket.send(JSON.stringify(frame)) };
};
const events = await open("/app/events/stream");
check("app events connect", await events.wait((frame) => frame.type === "app_events_connected"), events.frames);
const chat = await open(`/workspaces/global/sessions/${id}/stream`);
check("the chat connects", await chat.wait((frame) => frame.type === "connected"), chat.frames);
chat.send({ type: "attach", requestId: "a", previewBytes: 4096 });
check("attach sends a snapshot", await chat.wait((frame) => frame.type === "snapshot"), chat.frames);

const part = (type: string, data: Buffer) => {
  const body = Buffer.concat([Buffer.from(type), data]);
  const [size, sum] = [Buffer.alloc(4), Buffer.alloc(4)];
  size.writeUInt32BE(data.length);
  sum.writeUInt32BE(crc32(body));
  return Buffer.concat([size, body, sum]);
};
// 32 by 32, all red.
const header = Buffer.from([0, 0, 0, 32, 0, 0, 0, 32, 8, 2, 0, 0, 0]);
const rows = Buffer.concat(Array.from({ length: 32 }, () => Buffer.concat([Buffer.from([0]), Buffer.alloc(96, Buffer.from([220, 40, 40]))])));
const png = Buffer.concat([Buffer.from("89504e470d0a1a0a", "hex"), part("IHDR", header), part("IDAT", deflateSync(rows)), part("IEND", Buffer.alloc(0))]);
const upload = await call("POST", `/workspaces/global/sessions/${id}/attachments`, { name: "photo.png", mimeType: "image/png", sizeBytes: png.length, purpose: "chat_attachment" });
const landed = await call("PUT", `/workspaces/global/sessions/${id}/attachments/${upload.json?.uploadId}/content`, png, true);
check("a picture uploads", landed.json?.attachment?.id, landed.json);
chat.send({ type: "prompt", message: "What is in this picture?", attachments: [landed.json?.attachment], clientTurnId: "t1", requestId: "p1" });
check("the prompt is accepted", (await chat.wait((frame) => frame.requestId === "p1" && frame.type === "command_result"))?.success, chat.frames.at(-1));
const user = (await chat.wait((frame) => frame.entries?.some((entry: Frame) => entry.kind === "pi.user")))?.entries.find((entry: Frame) => entry.kind === "pi.user");
const [said, picture] = user?.model?.[0]?.content ?? [];
check("my words show without the file's name", said?.text === "What is in this picture?", user);
check("my picture shows", picture?.attachment?.id, user);
const loaded = await call("GET", `/workspaces/global/sessions/${id}/attachments/${picture?.attachment?.id}/content`);
check("my picture loads back whole", Buffer.compare(Buffer.from(loaded.bytes), png) === 0, [loaded.status, loaded.type, loaded.json]);
const shown = await call("GET", `/sessions/${id}/attachments/${picture?.attachment?.id}`);
check("the app's own picture address works", Buffer.compare(Buffer.from(shown.bytes), png) === 0, [shown.status, shown.type]);
const missing = await call("GET", `/workspaces/global/git/status`);
check("what isn't served is not found", missing.status === 404 && missing.json?.error, [missing.status, missing.type]);
const answer = (await chat.wait((frame) => frame.entries?.some((entry: Frame) => entry.kind === "pi.assistant")))?.entries.find((entry: Frame) => entry.kind === "pi.assistant");
check("the model saw the picture", /see your picture/.test(JSON.stringify(answer)), answer);
const live = chat.frames.filter((frame) => JSON.stringify(frame.docs?.["pi.live"] ?? "").includes('"a"')).length;
check(`the answer arrived live (${live} appends)`, live > 5);
check("the list heard it", events.frames.some((frame) => frame.type === "session_summary" && frame.sessionId === id && frame.summary.status === "busy"), events.frames);

chat.send({ type: "prompt", message: "run something", clientTurnId: "t2", requestId: "p2" });
const tool = (await chat.wait((frame) => frame.entries?.some((entry: Frame) => entry.toolResult)))?.entries.find((entry: Frame) => entry.toolResult);
check("a tool result shows", /hello from Pi Roam/.test(JSON.stringify(tool)), tool ?? chat.frames.slice(-3));
await Bun.sleep(500);
await chat.wait((frame) => frame.type === "state" && frame.session.status === "ready");
await Bun.sleep(4000);

chat.send({ type: "prompt", message: "a long answer please", clientTurnId: "t3", requestId: "p3" });
await Bun.sleep(1500);
const stopAt = Date.now();
chat.send({ type: "stop", requestId: "s1" });
check(`Stop works (${Date.now() - stopAt} ms to ask)`, await chat.wait((frame) => frame.type === "stop_confirmed"), chat.frames.slice(-3));
const stopped = await chat.wait((frame) => frame.entries?.some((entry: Frame) => entry.model?.[0]?.stopReason === "aborted"));
check("the partial answer stays", stopped);

const newest = Math.max(...chat.frames.flatMap((frame) => frame.entries ?? []).map((entry: Frame) => entry.id));
const again = await open(`/workspaces/global/sessions/${id}/stream`);
await again.wait((frame) => frame.type === "connected");
again.send({ type: "attach", afterEntryId: newest });
const resumed = await again.wait((frame) => frame.type === "update" || frame.type === "snapshot");
check("a reconnect resumes where it was", resumed?.type === "update" && resumed.entries.length === 0, resumed);
again.send({ type: "older", beforeEntryId: newest, requestId: "o1" });
check("older messages page in", (await again.wait((frame) => frame.type === "older"))?.entries.length > 0);
again.send({ type: "set_session_name", name: "Renamed on the phone", requestId: "n1" });
check("rename", (await again.wait((frame) => frame.requestId === "n1"))?.success, again.frames.at(-1));
again.send({ type: "set_model", model: models.json?.models?.[0]?.id, requestId: "m1" });
check("model choice", (await again.wait((frame) => frame.requestId === "m1"))?.success, again.frames.at(-1));

again.send({ type: "auth_renew", token });
check("an open chat renews its access", (await again.wait((frame) => frame.type === "auth_renew_result"))?.ok, again.frames.at(-1));
again.send({ type: "auth_renew", token: "at_other" });
check("only with the phone's own token", (await again.wait((frame) => frame.type === "auth_renew_result" && !frame.ok))?.reason === "unknown_token");
// A browser signed in to this Roam: its token works on Roam's own port, never by the phone's way in.
const link = new URL((await $`node ${join(dir, "node_modules/@earendil-works/pi-roam/dist/pi-roam.js")} start --dir ${join(dir, "pi")}`.text()).match(/http:\S+/)![0]);
const redeemed = await fetch(`${link.origin}${link.pathname}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ token: link.hash.slice(1) }) });
const browser = { authorization: `Bearer ${((await redeemed.json()) as { token: string }).token}` };
check("a browser's sign-in works in Roam", (await fetch(`${link.origin}/_pi-roam/signed-in`, { headers: browser })).ok);
check("and is refused here", (await fetch(`${base}/workspaces`, { headers: browser })).status === 401);

check("another phone's sign-in is out of reach", (await call("DELETE", "/auth/devices/dev_other")).status === 404);
await call("DELETE", `/auth/devices/${deviceId}`);
const until = async (what: () => unknown) => {
  for (const end = Date.now() + 5000; Date.now() < end && !what(); ) await Bun.sleep(25);
  return what();
};
check("ending the sign-in closes every socket", await until(() => again.state.closed === 4001 && events.state.closed === 4001), [again.state, events.state]);
check("its token is refused at once", (await call("GET", "/workspaces")).status === 401);
const { json: challenge } = await call("POST", "/auth/challenge", { deviceId });
check("its key gets no new token", challenge?.error === "unknown_device", challenge);

console.log(failures === 0 ? "all passed" : `${failures} failed`);
process.exit(failures === 0 ? 0 : 1);
