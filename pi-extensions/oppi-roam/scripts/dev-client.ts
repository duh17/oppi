#!/usr/bin/env bun
// Development only: a scripted phone against `dev-roam.ts`, with its environment. Pairs with the invite, then checks what
// the app relies on, against changes made on the owner's desktop (`dev-desktop.ts`), and the way to Roam's own pages.
import { generateKeyPairSync, sign } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { connect } from "node:tls";
import { crc32, deflateSync } from "node:zlib";
import { desktop, invite as newInvite, pairPhone, plugin, signIn } from "./dev-desktop.ts";

process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0";
const dir = process.env.OPPI_ROAM_DEV_DIR ?? "/tmp/oppi-roam-dev";
let failures = 0;
const check = (what: string, ok: unknown, detail?: unknown) => {
  if (!ok) failures += 1;
  console.log(`${ok ? "ok  " : "FAIL"} ${what}${ok || detail === undefined ? "" : `: ${JSON.stringify(detail).slice(0, 400)}`}`);
};

await newInvite();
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
  return { status: answer.status, type, headers: answer.headers, bytes, json: type.includes("json") ? JSON.parse(new TextDecoder().decode(bytes)) : undefined };
};

check("no sign-in is refused", (await call("GET", "/workspaces")).status === 401);
check("a wrong invite is refused", (await call("POST", "/pair", { pairingToken: "pt_no", devicePublicKey: { kty, crv, x, y } })).status === 401);
const pair = { pairingToken: invite.pairingToken, deviceName: "Test phone", devicePublicKey: { kty, crv, x, y } };
const paired = await pairPhone((path, body) => call("POST", path, body), pair);
check("the invite pairs", paired.status === 200 && paired.json?.accessToken, paired.json);
check("the invite works once", (await call("POST", "/pair", pair)).status === 401);
const { deviceId, refreshChallenge } = paired.json;
const signature = sign("sha256", Buffer.from(`${refreshChallenge.audience}.${refreshChallenge.nonce}`), { key: privateKey, dsaEncoding: "ieee-p1363" });
const fresh = await call("POST", "/auth/refresh", { deviceId, nonce: refreshChallenge.nonce, signature: signature.toString("base64url") });
check("the device key renews the token", fresh.status === 200 && fresh.json?.accessToken !== paired.json.accessToken, fresh.json);
token = fresh.json.accessToken;

const info = await call("GET", "/server/info");
check("server info", info.json?.capabilities?.places?.version === 2 && !("webPages" in info.json), info.json);
const models = await call("GET", "/models");
check("models", models.json?.models?.length > 0, models.json);
/** Every provider there is, allowed by the person of this phone. */
const sharing = { providers: models.json.models.map(({ provider }: { provider: string }) => ({ id: provider })) };
const workspaces = await call("GET", "/workspaces");
const [{ id: global }] = workspaces.json.workspaces;
check("Global is a workspace, first", workspaces.json.workspaces[0].name === "Global", workspaces.json);
const made = await call("POST", `/workspaces/${global}/sessions`, { model: models.json?.models?.[0]?.id });
const id = made.json?.session?.id;
check("a new session", made.status === 201 && id, made.json);
const byDefault = models.json?.models?.filter((each: Frame) => each.isDefault);
const unset = await call("POST", `/workspaces/${global}/sessions`, { prompt: "hello", sharing });
check(
  "a first message without a model starts with the one marked as default",
  unset.status === 201 && unset.json?.prompted === true && byDefault?.length === 1 && unset.json.session.model === byDefault[0].id,
  { answer: unset.json, byDefault },
);
check("the session is listed, in its place", (await call("GET", "/sessions/recent")).json?.sessions?.some((each: Frame) => each.id === id && each.workspaceId === global));

type Frame = Record<string, any>;
const open = async (path: string) => {
  const frames: Frame[] = [];
  const socket = new WebSocket(base.replace("https", "wss") + path, { headers: { authorization: `Bearer ${token}` }, tls: { rejectUnauthorized: false } } as never);
  const state = { closed: undefined as number | undefined };
  socket.onmessage = ({ data }) => void frames.push(JSON.parse(String(data)));
  socket.onclose = ({ code }) => void (state.closed = code);
  await new Promise((resolve) => (socket.onopen = resolve));
  const wait = async (what: (frame: Frame) => unknown, ms = 20_000) => {
    for (const end = Date.now() + ms; Date.now() < end; await Bun.sleep(25)) {
      const found = frames.find(what);
      if (found) return found;
    }
    return undefined;
  };
  return { socket, frames, wait, state, send: (frame: Frame) => socket.send(JSON.stringify({ sharing, ...frame })) };
};
const events = await open("/app/events/stream");
check("app events connect", await events.wait((frame) => frame.type === "app_events_connected"), events.frames);
const chat = await open(`/workspaces/${global}/sessions/${id}/stream`);
check("the chat connects", await chat.wait((frame) => frame.type === "connected"), chat.frames);
chat.send({ type: "attach", requestId: "a", previewBytes: 4096 });
check("attach sends a snapshot", await chat.wait((frame) => frame.type === "snapshot"), chat.frames);


const until = async (what: () => unknown) => {
  for (const end = Date.now() + 5000; Date.now() < end && !(await what()); ) await Bun.sleep(25);
  return what();
};

/** Opens a thing's own page as the app does: a challenge, and the device key's signature over what it stands for. */
const openPage = async (path: unknown) => {
  const asked = await call("POST", "/web-pages/challenge", { path });
  if (asked.status !== 200) return asked;
  const { person, nonce } = asked.json;
  const words = ["oppi-web-page-v1", person, deviceId, info.json.identity.fingerprint, path, nonce].join("\n");
  return call("POST", "/web-pages/open", { path, nonce, signature: sign("sha256", Buffer.from(words), { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url") });
};

// Places and items, while the owner's desktop changes them. Titles of this run's own, so it can run again.
const browser = await signIn();
const desk = await desktop(browser);
const run = Date.now().toString(36);
const named = (title: string) => `${title} ${run}`;
const screens = await open("/screens/stream");
let watches = 0;
/** Watches a page; `until` answers its newest value once `is` holds for it. */
const follow = (entry: string, id: string, draws = ["file", "page", "dressed"]) => {
  const watch = `w${(watches += 1)}`;
  const send = (type: string) => screens.send({ type, watch, entry, scope: "server", page: id, v: 1, draws });
  const frames = () => screens.frames.filter((frame) => frame.watch === watch);
  const newest = async (is: (value: Frame, frame: Frame) => unknown, ms = 15_000): Promise<Frame | undefined> => {
    for (const end = Date.now() + ms; Date.now() < end; await Bun.sleep(10)) {
      const frame = frames().at(-1);
      if (frame && is(frame.value ?? {}, frame)) return frame.value ?? frame;
    }
    return undefined;
  };
  send("watch");
  return { until: newest, frames, end: () => send("unwatch") };
};
type Node = { id: string; parent?: string; title: string; archived?: true };
const tree = follow("oppi.places", "tree");
check("the tree starts with Global", (await tree.until(({ places }) => places))?.places[0].title === "Global", tree.frames());
/** Waits until the tree has `title` right in `inside` (none: at the top), and says how long that took. */
const inTree = async (what: string, title: string, inside?: string, archived = false) => {
  const from = Date.now();
  const found = await tree.until(({ places = [] }) => {
    const node = places.find((each: Node) => each.title === named(title));
    const parent = places.find((each: Node) => each.id === node?.parent)?.title;
    return node && parent === (inside && named(inside)) && (node.archived === true) === archived;
  });
  check(`${what} (${Date.now() - from} ms after the desktop's answer)`, found, tree.frames().at(-1));
  return found?.places.find((each: Node) => each.title === named(title))?.id as string;
};

await desk.place(named("Orchard"));
await desk.place(named("Website"));
const greenhouse = await desk.place(named("Greenhouse"), named("Orchard"));
check("1. a nested place shows", (await inTree("1. a project in a project", "Greenhouse", "Orchard")) === greenhouse);
const inside = await desk.place(named("Drip lines"), named("Greenhouse"));
const kept = await call("POST", `/workspaces/${inside}/sessions`, { model: models.json?.models?.[0]?.id, sharing, prompt: "a long answer please" });
check("a session starts in a nested place", kept.json?.session?.workspaceId === inside, kept.json);
for (const [method, path] of [["DELETE", ""], ["POST", "/stop"], ["POST", "/attachments"]])
  check(`a project's id is no session: ${method}${path}`, (await call(method!, `/workspaces/${global}/sessions/${greenhouse}${path}`, {})).status === 404);
check("nor found as one", (await call("GET", `/sessions/${greenhouse}`)).status === 404);
const place = follow("oppi.place", greenhouse);
await place.until(({ title }) => title);
const plan = await desk.thing(named("Plan"), named("Greenhouse"), { markdown: "# Plan\n" });
const listed = await place.until(({ items }) => items?.length === 1);
check("its page lists the document, and where it is", listed?.items[0].type === "Document" && listed.path.join() === named("Orchard"), listed);
await desk.rename(named("Greenhouse"), named("Glasshouse"));
await inTree("1. renamed", "Glasshouse", "Orchard");
await desk.move(named("Glasshouse"), named("Website"));
await inTree("1. moved", "Glasshouse", "Website");
await desk.archive(named("Glasshouse"));
await inTree("1. archived", "Glasshouse", "Website", true);
check("with what is inside, a running session too", await until(async () => {
  const listed = (await call("GET", "/sessions/recent")).json.sessions.some((each: Frame) => each.id === kept.json.session.id);
  return !listed && !tree.frames().at(-1)?.value.places.some((each: Node) => each.id === inside);
}));
check("and its page ends", await place.until((_value, frame) => frame.type === "ended" && frame.reason === "gone"), place.frames().at(-1));
await desk.restore(named("Glasshouse"));
await inTree("1. restored", "Glasshouse", "Website");
await inTree("with what is inside", "Drip lines", "Glasshouse");
check("its session too", (await call("GET", `/workspaces/${inside}/sessions`)).json.sessions[0]?.id === kept.json.session.id);

const item = follow("oppi.item", plan);
const first = await item.until(({ show }) => show === "file");
check("2. a document opens as a file", first?.name === `${named("Plan")}.md` && first.bytes === 7, first);
const content = (id: string, rev = "") => call("GET", `/items/${id}/content?rev=${rev}`);
const text = async (id: string) => new TextDecoder().decode((await content(id)).bytes);
const served = await content(plan, first?.rev);
check("with its content", (await text(plan)) === "# Plan\n" && served.type.startsWith("text/plain"), [served.status, served.type]);
check("unsniffed and uncached", served.headers.get("x-content-type-options") === "nosniff" && served.headers.get("cache-control") === "no-store", [...served.headers]);
for (const id of ["..%2F..%2Fetc%2Fpasswd", "%2Fetc%2Fpasswd", "nothing", greenhouse, `${plan},${plan}`, "a".repeat(200)])
  check(`no content for ${id.slice(0, 30)}`, [400, 404].includes((await content(id)).status));
const typedAt = Date.now();
const before = item.frames().length;
for (let word = 1; word <= 60; word += 1) {
  await desk.write(named("Plan"), `# Plan\n\n${"word ".repeat(word)}\n`);
  await Bun.sleep(30);
}
const typed = await item.until(({ bytes }) => bytes === 9 + 60 * 5);
const spent = Date.now() - typedAt;
const updates = item.frames().length - before;
check(`2. typing on the desktop arrives (${updates} updates in ${spent} ms)`, typed && updates <= Math.ceil(spent / 1000) + 1 && updates >= 2, item.frames().at(-1));
check("without its content", !JSON.stringify(item.frames()).includes("word word"));
check("which is there to read", (await text(plan)).length === typed?.bytes);

console.log((await plugin("recipes")) && "plugins: recipes");
console.log((await plugin("plants")) && "plugins: plants");
const bread = await desk.thing(named("Bread"), named("Glasshouse"), { text: "# Bread\n" }, "acme.recipes.recipe");
const fern = await desk.thing(named("Fern"), named("Glasshouse"), {}, "acme.plants.house-plant");
const garden = follow("oppi.place", greenhouse);
check("3. plugins never seen show up", (await garden.until(({ items }) => items?.length === 3))?.items.some((each: Frame) => each.type === "House plant"), garden.frames().at(-1));
const recipe = follow("oppi.item", bread);
const loaf = await recipe.until(({ show }) => show === "file");
check("3. one with a display opens as a file", loaf?.name === `${named("Bread")}.md` && (await text(bread)) === "# Bread\n", recipe.frames().at(-1));
const fernPage = follow("oppi.item", fern);
const plant = await fernPage.until(({ show }) => show);
check("3. one without, as its own page", plant?.show === "dressed", plant);
check("which opens", (await openPage(plant?.path)).status === 200);
check("but not by the token alone", (await call("POST", "/web-pages/open", { path: plant?.path })).status === 401);
check("or on the computer, for an app that draws no such page", (await follow("oppi.item", fern, ["file"]).until(({ show }) => show))?.show === "elsewhere");

const chatBefore = chat.frames.length;
await plugin("recipes-v2");
const changed = await recipe.until(({ rev }) => rev && rev !== loaf?.rev);
check("4. it changes its contract: the open item follows", changed?.show === "file" && (await text(bread)) === "# Bread\n\nServes 4.\n", recipe.frames());
check("4. and never left the screen", recipe.frames().every(({ type, value }) => type === "value" && value.show === "file"), recipe.frames());
await desk.rename(named("Bread"), named("Rye"));
check("4. its place still tells", await garden.until(({ items }) => items?.some((each: Frame) => each.title === named("Rye"))), garden.frames().at(-1));
await desk.rename(named("Website"), named("Site"));
await inTree("4. and the tree", "Glasshouse", "Site");
chat.send({ type: "get_state", requestId: "g1" });
check("4. and the chat", (await chat.wait((frame) => frame.requestId === "g1"))?.success && chat.state.closed === undefined, chat.frames.slice(chatBefore));
check("no page ended or failed but the archived one", screens.frames.filter(({ type }) => type !== "value").length === 1, screens.frames.filter(({ type }) => type !== "value"));
screens.send({ type: "act", watch: "w1", call: "c1", action: "x" });
check("nothing here acts", (await screens.wait((frame) => frame.call === "c1"))?.ok === false);

const bare = (await call("POST", `/workspaces/${global}/sessions`, {})).json.session.id;
const bareChat = await open(`/workspaces/${global}/sessions/${bare}/stream`);
await bareChat.wait((frame) => frame.type === "connected");
bareChat.send({ type: "prompt", message: "hello", clientTurnId: "b1", requestId: "b1" });
check("a chat started without a model uses the default model", (await bareChat.wait((frame) => frame.requestId === "b1" && frame.type === "command_result"))?.success, bareChat.frames.at(-1));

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
const upload = await call("POST", `/workspaces/${global}/sessions/${id}/attachments`, { name: "photo.png", mimeType: "image/png", sizeBytes: png.length, purpose: "chat_attachment" });
const landed = await call("PUT", `/workspaces/${global}/sessions/${id}/attachments/${upload.json?.uploadId}/content`, png, true);
check("a picture uploads", landed.json?.attachment?.id, landed.json);
chat.send({ type: "prompt", message: "What is in this picture?", attachments: [landed.json?.attachment], clientTurnId: "t1", requestId: "p1" });
check("the prompt is accepted", (await chat.wait((frame) => frame.requestId === "p1" && frame.type === "command_result"))?.success, chat.frames.at(-1));
const user = (await chat.wait((frame) => frame.entries?.some((entry: Frame) => entry.kind === "pi.user")))?.entries.find((entry: Frame) => entry.kind === "pi.user");
const [said, picture] = user?.model?.[0]?.content ?? [];
check("my words show without the file's name", said?.text === "What is in this picture?", user);
check("my picture shows", picture?.attachment?.id, user);
const loaded = await call("GET", `/workspaces/${global}/sessions/${id}/attachments/${picture?.attachment?.id}/content`);
check("my picture loads back whole", Buffer.compare(Buffer.from(loaded.bytes), png) === 0, [loaded.status, loaded.type, loaded.json]);
const shown = await call("GET", `/sessions/${id}/attachments/${picture?.attachment?.id}`);
check("the app's own picture address works", Buffer.compare(Buffer.from(shown.bytes), png) === 0, [shown.status, shown.type]);
const git = await call("GET", `/workspaces/${global}/git/status`);
check("a folder without Git says so", git.status === 200 && git.json?.isGitRepo === false, [git.status, git.json]);
const missing = await call("GET", `/workspaces/${global}/no-such-page`);
check("what isn't served is not found", missing.status === 404 && missing.json?.error, [missing.status, missing.type]);
const answer = (await chat.wait((frame) => frame.entries?.some((entry: Frame) => entry.kind === "pi.assistant")))?.entries.find((entry: Frame) => entry.kind === "pi.assistant");
check("the model saw the picture", /see your picture/.test(JSON.stringify(answer)), answer);
const appends = chat.frames.filter((frame) => JSON.stringify(frame.docs?.["pi.live"] ?? "").includes('"a"')).length;
check(`the answer arrived live (${appends} appends)`, appends > 5);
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
const again = await open(`/workspaces/${global}/sessions/${id}/stream`);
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
// The desktop's own sign-in: its token works on Roam's port, never by the phone's way in.
const desktopToken = { authorization: `Bearer ${browser.token}` };
check("a browser's sign-in works in Roam", (await fetch(`${browser.origin}/_pi-roam/signed-in`, { headers: desktopToken })).ok);
check("and is refused here", (await fetch(`${base}/workspaces`, { headers: desktopToken })).status === 401);

// Roam's own pages.
/** The status of a request sent as written: `fetch` would clean its path. */
const ask = (path: string, headers: Record<string, string> = {}, method = "GET") =>
  new Promise<number>((resolve, reject) => {
    const socket = connect({ host: invite.host, port: invite.port, rejectUnauthorized: false }, () =>
      socket.write([`${method} ${path} HTTP/1.1`, `Host: ${invite.host}`, "Connection: close", ...Object.entries(headers).map((each) => each.join(": ")), "\r\n"].join("\r\n")),
    );
    socket.on("data", (data) => (resolve(Number(String(data).split(" ")[1])), socket.destroy())).on("error", reject);
  });
const every = async (what: string, paths: string[], statuses: number[], headers?: Record<string, string>) => {
  const got = await Promise.all(paths.map((path) => ask(path, headers)));
  check(what, got.every((status) => statuses.includes(status)), paths.map((path, at) => `${got[at]} ${path}`));
};
const itsPage = plant?.path;
const setPages = async (pages: boolean) => {
  const file = join(dir, "pi", "oppi.mobile.json");
  writeFileSync(file, JSON.stringify({ ...JSON.parse(readFileSync(file, "utf8")), pages }));
  return until(async () => ((await openPage(itsPage)).status === 200) === pages);
};
const own = ["/", "/w/any", "/_chord/web/base", "/_pi-roam/signed-in", "/tokens.css", "/sw.js", "/icons/favicon.svg", "/x/pi.files/download/a/b/c"];
const closed = ["/_pi-roam/sign-in/owner/", "/_pi-roam/sign-in/link/", "/_pi-roam/invite/", "/_pi-roam/sign-out", "/_p4/signed-in", "/x/oppi.mobile/me", "/_chord/tui/x"];
const signInPage = "/web-pages/sign-in";
check("pages off", await setPages(false));
check("pages off: an open item moves to the computer", await fernPage.until(({ show }) => show === "elsewhere"), fernPage.frames().at(-1));
await every("pages off: every page path is refused", [...own, ...closed, signInPage], [401]);
check("pages on", await setPages(true));
check("and it comes back", await fernPage.until(({ show }) => show === "dressed"), fernPage.frames().at(-1));
await every("an unpaired caller is refused as before", [...own, ...closed], [401]);
for (const path of ["/", "/-/settings", "//other.example/", "https://other.example/", "/w/../x", "/_pi-roam/sign-in/owner/", "/x/pi.files/download/a", 7])
  check(`no link to ${path}`, (await openPage(path)).status === 400);
const opened = await openPage(itsPage);
const [page = "", code] = String(opened.json?.url).split("#");
check("a link", page === signInPage && code, opened.json);
const redeem = (sent = code, origin = base) =>
  fetch(base + page, { method: "POST", headers: { "content-type": "application/json", origin, "sec-fetch-site": "same-origin" }, body: JSON.stringify({ code: sent }) });
check("its page loads", (await ask(page)) === 200);
check("another site can't use it", (await redeem(code, "https://other.example")).status === 403);
const redeemedPage = await redeem();
const { token: pageToken, path: pagePath } = (await redeemedPage.json()) as { token: string; path: string };
const setCookie = redeemedPage.headers.get("set-cookie") ?? "";
check("its code signs the page in", pageToken && pagePath === itsPage && /; Path=\/; Secure; HttpOnly; SameSite=Strict$/.test(setCookie), [setCookie.replace(/=[^;]*/, "")]);
check("once", (await redeem()).status === 401);
const cookie = { cookie: setCookie.split(";", 1)[0] ?? "" };
const bearer = { authorization: `Bearer ${pageToken}` };
await every("the token alone opens nothing", [...own, ...closed], [401], bearer);
await every("the cookie alone signs no one in", ["/_pi-roam/signed-in", "/x/pi.files/download/a/b/c"], [401], cookie);
await every("together they open the page", own.slice(0, -1), [200], { ...cookie, ...bearer });
await every("and never sign-in, invites, sign-out or this plugin by Roam's paths", closed, [401, 404], { ...cookie, ...bearer });
await every("a path that climbs is refused", ["/w/../_pi-roam/sign-out", "/w/%2e%2e/x", "/x/pi.files/%2fa", "//x/pi.files/a", "/w/a\\b", "/w/.\t./x"], [400], { ...cookie, ...bearer });
await every("nor by a disguised name", ["/x/oppi%2Emobile/me", "/%5fpi-roam/sign-out", "/_pi-roam/signed-in/"], [401, 404], { ...cookie, authorization: `Bearer ${token}` });
const pageLink = async (headers: Record<string, string>, tokens: string[]) => {
  const socket = new WebSocket(`${base.replace("https", "wss")}/chord`, { headers: { origin: base, ...headers }, protocols: ["pi-roam", ...tokens.map((each) => `pi.token.${each}`)], tls: { rejectUnauthorized: false } } as never);
  const state = { open: false, closed: false };
  socket.onopen = () => void (state.open = true);
  socket.onclose = () => void (state.closed = true);
  await until(() => state.open || state.closed);
  return state;
};
check("the page's link needs the cookie", !(await pageLink({}, [pageToken])).open);
check("and the token", !(await pageLink(cookie, [])).open);
const live = await pageLink(cookie, [pageToken]);
await Bun.sleep(1500);
check("with both it opens and stays open", live.open && !live.closed, live);
const inRoam = () => fetch(`${browser.origin}/_pi-roam/signed-in`, { headers: bearer }).then(({ status }) => status);
check("the token counts only by the gate", (await inRoam()) === 401);

check("another phone's sign-in is out of reach", (await call("DELETE", "/auth/devices/dev_other")).status === 404);
await call("DELETE", `/auth/devices/${deviceId}`);
check("and its link", await until(() => live.closed));
await every("and its cookie", own, [401], { ...cookie, ...bearer });
check("ending the sign-in closes every socket", await until(() => [again, events, screens].every(({ state }) => state.closed === 4001)), [again.state, events.state, screens.state]);
check("its token is refused at once", (await call("GET", "/workspaces")).status === 401);
const { json: challenge } = await call("POST", "/auth/challenge", { deviceId });
check("its key gets no new token", challenge?.error === "unknown_device", challenge);

console.log(failures === 0 ? "all passed" : `${failures} failed`);
process.exit(failures === 0 ? 0 : 1);
