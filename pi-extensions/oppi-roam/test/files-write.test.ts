// Changing a text and adding a file from a paired phone, on a real Pi Roam, over HTTP.

import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { chmodSync, chownSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import http from "node:http";
import { type AddressInfo, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, until, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { type HttpRequest, type HttpResponse, ServerCommands, ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { MachineConnections, type MachineKeep } from "@earendil-works/pi-roam/v1/server/environments";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { SessionDefaultsKind, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, person } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import { currentFile } from "../phone/browse.ts";
import { openSession } from "../phone/session.ts";
import { addFile, prepareAdd, saveText } from "../phone/write.ts";
import { BASE } from "../plugin.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let folder: string;
let outside: string;
let project: string;
let phone: string;

const KEY = "-----BEGIN OPENSSH PRIVATE KEY-----\nmade-up\n";
const pause = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const eventually = async (what: string, is: () => unknown) => {
  for (const end = Date.now() + 20_000; !(await is()); await pause(20)) if (Date.now() > end) throw new Error(`Never came: ${what}`);
};
const make = (kind: string, name: string, input: object, as = ann) => pi.at(as, GLOBAL, (held, ctx) => held.makeWorkspace({ kind, name, input }, ctx));
/** `who` with a sign-in of their own, as a paired phone has. */
const signedIn = async (who: PagePerson, subject: string) => {
  const { signIn } = await pi.server.host.root(
    async (ctx) => (await ctx.get(SignIns, {})).issue({ person: who.person, name: who.name, provider: "test", subject, label: "Test", kind: "device" }, ctx),
    context,
  );
  return { ...who, signIn } as PagePerson;
};

async function pair(): Promise<string> {
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair")!;
  const { url } = (await command.run(context)) as { url: string };
  const envelope = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString());
  const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  const body = JSON.stringify({ pairingToken, deviceName: "Test iPhone", devicePublicKey: { kty, crv, x, y } });
  const paired = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}/pair`, { method: "POST", headers: { "content-type": "application/json" }, body });
  assert.equal(paired.status, 200);
  return ((await paired.json()) as { accessToken: string }).accessToken;
}

const ask = (method: string, path: string, body?: string | Uint8Array, headers: Record<string, string> = {}) =>
  fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}`, {
    method,
    headers: { authorization: `Bearer ${phone}`, ...headers },
    ...(body === undefined ? {} : { body: body as BodyInit }),
  });
const at = (path: string, place = project) => `/files/current?${new URLSearchParams({ origin: "workspace", workspaceId: place, path })}`;
const read = (path: string) => ask("GET", at(path));
const save = (path: string, etag: string | null, body: string | Uint8Array) => ask("PUT", at(path), body, etag === null ? {} : { "If-Match": etag });
const said = async (answer: Response) => ({ status: answer.status, ...((await answer.json()) as { error?: string; code?: string }) });
const prepare = (body: JsonRecord) => ask("POST", `/workspaces/${project}/attachments`, JSON.stringify(body), { "content-type": "application/json" });
type Prepared = { contentUrl: string; name: string; question?: string };
const prepared = async (path: string, name: string, sizeBytes: number) => {
  const answer = await prepare({ path, name, sizeBytes });
  assert.equal(answer.status, 201);
  return (await answer.json()) as Prepared;
};
const onDisk = (path: string) => readFileSync(join(folder, path), "utf8");
/** Nothing half-sent stays behind. */
const tidy = (path = "") => eventually("a folder without temp files", () => !readdirSync(join(folder, path)).some((name) => /^\.(?:pi-roam-upload|oppi-edit)-/.test(name)));

before(async () => {
  pi = await roam();
  ann = await owner(pi.server, context);
  const free = createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => free.once("listening", resolve));
  const { port } = free.address() as AddressInfo;
  await new Promise((resolve) => free.close(resolve));
  writeFileSync(join(pi.server.dataDir, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port }), { mode: 0o600 });
  await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);

  const scratch = realpathSync(mkdtempSync(join(tmpdir(), "oppi-write-test-")));
  folder = join(scratch, "project");
  outside = join(scratch, "outside");
  mkdirSync(join(folder, "sub"), { recursive: true });
  mkdirSync(outside);
  project = (await make(Project.name, "Alpha", { folder })).workspace;
  phone = await pair();
});

after(async () => {
  await pi.close();
  rmSync(join(folder, ".."), { recursive: true, force: true });
});

it("changes a text byte for byte, and only the version it was read as", async () => {
  const before = "\uFEFF# Plan\r\nbeans\r\n";
  writeFileSync(join(folder, "sub", "plan é.md"), before);
  const { capabilities } = (await (await ask("GET", "/server/info")).json()) as { capabilities: JsonRecord };
  assert.deepEqual(capabilities.workspaceFileEditing, { version: 1, maxBytes: 1_048_576 });

  const opened = await read("sub/plan é.md");
  const etag = opened.headers.get("etag");
  assert.match(etag ?? "", /^"sha256-[0-9a-f]{64}"$/);
  assert.equal(Buffer.from(await opened.arrayBuffer()).toString(), before);

  const saved = await save("sub/plan é.md", etag, `${before}rice\r\n`);
  assert.equal(saved.status, 200);
  const answer = (await saved.json()) as { etag: string; size: number };
  assert.equal(onDisk("sub/plan é.md"), `${before}rice\r\n`);
  assert.deepEqual([answer.etag, answer.size], [(await read("sub/plan é.md")).headers.get("etag"), Buffer.byteLength(onDisk("sub/plan é.md"))]);

  // The version before: somebody else's change in between stays.
  assert.deepEqual(await said(await save("sub/plan é.md", etag, "mine")), { status: 412, error: "This file changed on the computer since you opened it. Nothing was saved." });
  assert.equal((await save("sub/plan é.md", null, "mine")).status, 428);
  assert.equal((await save("sub/plan é.md", "*", "mine")).status, 412);
  assert.equal(onDisk("sub/plan é.md"), `${before}rice\r\n`);

  // To nothing and back.
  const emptied = (await (await save("sub/plan é.md", answer.etag, "")).json()) as { etag: string };
  assert.equal((await read("sub/plan é.md")).headers.get("etag"), emptied.etag);
  assert.equal((await save("sub/plan é.md", emptied.etag, "again")).status, 200);
  assert.equal(onDisk("sub/plan é.md"), "again");

  rmSync(join(folder, "sub", "plan é.md"));
  assert.equal((await save("sub/plan é.md", emptied.etag, "back")).status, 404);
  assert.deepEqual(readdirSync(join(folder, "sub")), []);
});

it("keeps who may read, change and run a file", async () => {
  const name = "it's $(mine) & \"yours\".sh";
  for (const mode of [0o600, 0o755, 0o444, 0o640, 0o664]) {
    writeFileSync(join(folder, name), "#!/bin/sh\necho one\n");
    chmodSync(join(folder, name), mode);
    const etag = (await read(name)).headers.get("etag");
    assert.equal((await save(name, etag, "#!/bin/sh\necho two\n")).status, 200);
    assert.deepEqual([onDisk(name), (statSync(join(folder, name)).mode & 0o777).toString(8)], ["#!/bin/sh\necho two\n", mode.toString(8)]);
    rmSync(join(folder, name));
  }
  // A group of the account that a new file there wouldn't get.
  writeFileSync(join(folder, name), "one");
  const { uid, gid } = statSync(join(folder, name));
  const other = process.getgroups!().find((group) => group !== gid && group !== process.getgid!());
  if (other !== undefined) {
    chownSync(join(folder, name), uid, other);
    assert.equal((await save(name, (await read(name)).headers.get("etag"), "two")).status, 200);
    assert.deepEqual([onDisk(name), statSync(join(folder, name)).gid], ["two", other]);
  }
  rmSync(join(folder, name));
  await tidy();
});

it("lets one of several saves of the same version through", async () => {
  writeFileSync(join(folder, "race.txt"), "start");
  const etag = (await read("race.txt")).headers.get("etag");
  const bodies = Array.from({ length: 6 }, (_, count) => `save ${count}`);
  const statuses = await Promise.all(bodies.map(async (body) => (await save("race.txt", etag, body)).status));
  assert.deepEqual([...statuses].sort(), [200, 412, 412, 412, 412, 412]);
  assert.equal(onDisk("race.txt"), bodies[statuses.indexOf(200)]);
  await tidy();
});

it("holds eight texts of one phone at most, and lets the next in when one is read", async () => {
  writeFileSync(join(folder, "held.txt"), "beans");
  const me = await signedIn(ann, "reading");
  await pi.as(me, async (own) => {
    const ctx = own as Ctx;
    const request = { method: "GET", query: new URLSearchParams(at("held.txt").split("?")[1]), headers: new Headers() } as unknown as HttpRequest;
    const open = () => currentFile(request, pi.server.port, ctx, { home: pi.server.home, dataDir: pi.server.dataDir });
    const held = await Promise.all(Array.from({ length: 8 }, open));
    let came = false;
    const ninth = open().then((answer) => ((came = true), answer));
    await pause(300);
    assert.equal(came, false);
    for (const answer of [...held.slice(0, 1), ninth, ...held.slice(1)]) {
      const text = await answer;
      assert.ok(text.kind === "bytes");
      assert.equal(Buffer.from(await text.read(0, 5, ctx)).toString(), "beans");
    }
  });
});

it("names a session's file as its project's to change, when it lies in the project's folder", async () => {
  writeFileSync(join(folder, "sub", "shared.md"), "shared");
  writeFileSync(join(outside, "shared.md"), "elsewhere");
  const working = async (where: string) => {
    const { workspace: session } = await pi.at(ann, project, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Chat", input: {} }, ctx));
    await pi.as(ann, async (ctx) => {
      const { agent } = await openSession(ctx as Ctx, session);
      const { machine } = (await until(agent.location, (now) => now !== null, ctx))!;
      await withTicks(agent, "configure")!.moveLocation({ location: { machine, folder: where } }, ctx);
      await until(agent.location, (now) => now?.folder === where, ctx);
    });
    return (headers: Record<string, string>) =>
      ask("GET", `/files/current?${new URLSearchParams({ origin: "session", sessionId: session, path: "shared.md" })}`, undefined, headers);
  };
  const inside = await working(join(folder, "sub"));
  const named = await inside({ "X-Oppi-Edit-Resolve": "1" });
  assert.equal(await named.text(), "shared");
  const origin = named.headers.get("x-oppi-edit-origin") ?? "";
  assert.deepEqual(Object.fromEntries(new URLSearchParams(origin)), { origin: "workspace", workspaceId: project, path: "sub/shared.md" });
  assert.equal((await ask("PUT", `/files/current?${origin}`, "changed", { "If-Match": named.headers.get("etag")! })).status, 200);
  assert.equal(onDisk("sub/shared.md"), "changed");
  assert.equal((await inside({})).headers.get("etag"), null);

  const away = await (await working(outside))({ "X-Oppi-Edit-Resolve": "1" });
  assert.deepEqual([await away.text(), away.headers.get("etag"), away.headers.get("x-oppi-edit-origin")], ["elsewhere", null, null]);
  rmSync(join(folder, "sub", "shared.md"));
  rmSync(join(outside, "shared.md"));
});

it("offers no change of what isn't a plain text of the project, and refuses one all the same", async () => {
  const kept: Record<string, string | Buffer> = {
    "nul.txt": "a\0b",
    "latin.txt": Buffer.from([0x63, 0x61, 0x66, 0xe9]),
    "large.txt": "x".repeat(1_048_577),
    "photo.png": "text by accident",
  };
  for (const [name, bytes] of Object.entries(kept)) writeFileSync(join(folder, name), bytes);
  writeFileSync(join(folder, "real.md"), "real");
  writeFileSync(join(outside, "secret.md"), "outside");
  symlinkSync(join(folder, "real.md"), join(folder, "link.md"));
  symlinkSync(join(outside, "secret.md"), join(folder, "out.md"));
  symlinkSync(outside, join(folder, "out"));
  writeFileSync(join(folder, ".env"), "TOKEN=made-up");
  writeFileSync(join(folder, "notes.txt"), KEY);

  const etag = (await read("real.md")).headers.get("etag");
  for (const name of [...Object.keys(kept), "link.md"]) {
    const answer = await read(name);
    assert.deepEqual([name, answer.status, answer.headers.get("etag")], [name, 200, null]);
    await answer.arrayBuffer();
    assert.deepEqual([name, await said(await save(name, etag, "new"))], [name, { status: 409, error: "This file can't be changed from here now. Nothing was saved." }]);
  }
  for (const name of ["out.md", "out/secret.md", ".env", "../outside/secret.md"]) assert.deepEqual([name, (await save(name, etag, "new")).status], [name, 403]);
  assert.equal((await save("notes.txt", etag, "new")).status, 409);
  const session = await ask("PUT", `/files/current?${new URLSearchParams({ origin: "session", sessionId: project, path: "real.md" })}`, "new", { "If-Match": etag! });
  assert.equal(session.status, 403);

  // What is sent.
  assert.equal((await save("real.md", etag, "a\0b")).status, 415);
  assert.equal((await save("real.md", etag, Buffer.from([0xff]))).status, 415);
  assert.equal((await said(await save("real.md", etag, KEY))).code, "credential_file");
  assert.deepEqual(await said(await save("real.md", etag, "x".repeat(1_048_577))), { status: 413, error: "This text is larger than 1 MB, the most that can be changed here." });

  for (const [name, bytes] of Object.entries(kept)) assert.deepEqual(readFileSync(join(folder, name)), Buffer.from(bytes));
  assert.deepEqual([onDisk("real.md"), onDisk("link.md"), onDisk(".env"), onDisk("notes.txt"), readFileSync(join(outside, "secret.md"), "utf8")], ["real", "real", "TOKEN=made-up", KEY, "outside"]);
  await tidy();
});

it("adds a file whole, under a free name that it asks about when its own is taken", async () => {
  const bytes = Buffer.alloc(3 * 1024 * 1024, "beans ");
  const first = await prepared("sub", "Q&A 100% + plan.pdf", bytes.length);
  assert.deepEqual([first.name, first.question], ["Q&A 100% + plan.pdf", undefined]);
  const landed = await ask("PUT", first.contentUrl, bytes);
  assert.equal(landed.status, 200);
  const { attachment } = (await landed.json()) as { attachment: JsonRecord };
  assert.deepEqual(attachment, {
    type: "attachment",
    id: "sub/Q&A 100% + plan.pdf",
    source: "upload",
    name: "Q&A 100% + plan.pdf",
    mimeType: "application/pdf",
    sizeBytes: bytes.length,
    kind: "unknown",
    workspacePath: "sub/Q&A 100% + plan.pdf",
  });
  assert.ok(readFileSync(join(folder, "sub", "Q&A 100% + plan.pdf")).equals(bytes));

  writeFileSync(join(folder, "a.tar.gz"), "mine");
  symlinkSync(join(folder, "nowhere"), join(folder, "a.tar 2.gz"));
  const asked = await prepared("", "a.tar.gz", 0);
  assert.deepEqual([asked.name, asked.question], ["a.tar 3.gz", "“a.tar.gz” is already in this folder. Add yours as “a.tar 3.gz”?"]);
  assert.equal((await ask("PUT", asked.contentUrl, "")).status, 200);
  assert.deepEqual([onDisk("a.tar.gz"), onDisk("a.tar 3.gz")], ["mine", ""]);
  // Sent twice: the first stays.
  assert.equal((await ask("PUT", asked.contentUrl, "")).status, 409);
});

/** Sends `parts` one by one to `path`, `between` them; answers the status and the words, or that the line was cut. */
const sendSlowly = (path: string, size: number, parts: readonly string[], between: () => Promise<void> | void) =>
  new Promise<{ status?: number; error?: string }>((resolve) => {
    const headers = { authorization: `Bearer ${phone}`, "content-length": size };
    const request = http.request({ host: "127.0.0.1", port: pi.server.port, path: BASE + path, method: "PUT", headers }, (answer) => {
      let words = "";
      answer.on("data", (chunk: Buffer) => void (words += chunk.toString()));
      answer.on("end", () => resolve({ status: answer.statusCode ?? 0, ...(JSON.parse(words || "{}") as object) }));
    });
    request.on("error", () => resolve({}));
    void (async () => {
      for (const [count, part] of parts.entries()) {
        if (count > 0) await between();
        request.write(part);
      }
      request.end();
    })();
  });
const underWay = (path: string) => eventually("an upload under way", () => readdirSync(join(folder, path)).some((name) => name.startsWith(".pi-roam-upload-")));

it("never lands over a file that came while it was sent", async () => {
  const { contentUrl } = await prepared("", "late.txt", 10);
  const answer = await sendSlowly(contentUrl, 10, ["beans", "beans"], async () => {
    await underWay("");
    writeFileSync(join(folder, "late.txt"), "the agent's");
  });
  assert.deepEqual(answer, { status: 409, error: "A file named “late.txt” came into this folder meanwhile. Nothing was added.", code: "name_taken" });
  assert.equal(onDisk("late.txt"), "the agent's");

  const both = await prepared("", "both.txt", 5);
  const statuses = await Promise.all(["one 1", "two 2"].map(async (body) => (await ask("PUT", both.contentUrl, body)).status));
  assert.deepEqual([...statuses].sort(), [200, 409]);
  assert.equal(onDisk("both.txt"), ["one 1", "two 2"][statuses.indexOf(200)]);

  // Two spellings: one file or two, as the disk has it, and each 200 has its own.
  for (const [one, two] of [["Plan.pdf", "plan.pdf"], ["caf\u00e9.txt", "cafe\u0301.txt"]] as const) {
    const ways = await Promise.all([prepared("", one, 5), prepared("", two, 5)]);
    const landed = (await Promise.all(ways.map(async ({ contentUrl }, count) => (await ask("PUT", contentUrl, `way ${count}`)).status))).filter((status) => status === 200);
    const there = readdirSync(folder).filter((name) => [one, two].some((each) => each.normalize("NFC").toLowerCase() === name.normalize("NFC").toLowerCase()));
    assert.equal(landed.length, there.length);
    assert.equal((await prepared("", there[0]!, 5)).name, there[0]!.replace(".", " 2."));
  }

  // Cleared away in the middle: Roam begins the file again with what comes later.
  const cut = await prepared("", "cut.txt", 10);
  const damaged = await sendSlowly(cut.contentUrl, 10, ["beans", "beans"], async () => {
    const temp = () => readdirSync(folder).find((name) => name.startsWith(".pi-roam-upload-") && statSync(join(folder, name)).size === 5);
    await eventually("the first part", temp);
    rmSync(join(folder, temp()!));
  });
  assert.equal(damaged.status, 409);
  assert.match(damaged.error ?? "", /^“cut\.txt” didn't arrive whole/);

  // A folder that became a way out meanwhile.
  mkdirSync(join(folder, "swap"));
  const swap = await prepared("swap", "in.txt", 10);
  const swapped = await sendSlowly(swap.contentUrl, 10, ["beans", "beans"], async () => {
    await underWay("swap");
    rmSync(join(folder, "swap"), { recursive: true });
    symlinkSync(outside, join(folder, "swap"));
  });
  assert.equal(swapped.status, 403);
  assert.deepEqual(readdirSync(outside).filter((name) => name === "in.txt"), []);
  await tidy();
});

it("says why it takes no file", async () => {
  const refused = async (body: JsonRecord) => said(await prepare({ path: "", name: "x.txt", sizeBytes: 1, ...body }));
  assert.deepEqual(await refused({ sizeBytes: 100 * 1024 * 1024 + 1 }), { status: 413, error: "This file is larger than 100 MB." });
  assert.equal((await prepare({ path: "", name: "movie.mov", sizeBytes: 100 * 1024 * 1024 })).status, 201);
  for (const name of [".env", "id_ed25519", "server.key"])
    assert.deepEqual(await refused({ name }), { status: 403, error: "This file holds credentials, so it can't be saved from here.", code: "credential_file" });
  for (const name of ["", ".", "..", "a/b", "a\\b", "x".repeat(256)]) assert.deepEqual(await refused({ name }), { status: 400, error: "A file can't have this name here." });
  for (const path of ["..", "/etc", "out"]) assert.deepEqual([path, (await refused({ path })).status], [path, 403]);
  assert.equal((await refused({ path: ".ssh" })).code, "credential_file");
  assert.deepEqual(await refused({ path: "gone" }), { status: 404, error: "Folder not found." });
  assert.equal((await refused({ sizeBytes: "1" })).status, 400);

  // The address doesn't get around it, and a key under a plain name is a key.
  const address = (name: string, size: number) => `/workspaces/${project}/attachments/content?${new URLSearchParams({ path: "", name, size: String(size) })}`;
  assert.equal((await ask("PUT", address("server.key", 1), "x")).status, 403);
  assert.equal((await said(await ask("PUT", address("innocent.txt", KEY.length), KEY))).code, "credential_file");
  assert.deepEqual(await said(await ask("PUT", address("short.txt", 9), "beans")), { status: 400, error: "The file didn't arrive whole. Nothing was added." });
  assert.equal((await ask("PUT", address("long.txt", 3), "beans")).status, 400);
  await tidy();
  for (const name of ["server.key", "innocent.txt", "short.txt", "long.txt"]) assert.ok(!readdirSync(folder).includes(name), name);
});

/** What `principal`'s phone is answered, asked at the handlers themselves. */
const asked = async (principal: PagePerson, wrap: (ctx: Ctx) => Ctx = (ctx) => ctx, signedIn = async () => true, through = (keep: MachineKeep) => keep) => {
  const machines = await pi.server.host.registry(MachineConnections, context);
  const local = { home: pi.server.home, dataDir: pi.server.dataDir };
  const request = (method: string, query: string, body: string, headers: Record<string, string> = {}) =>
    ({
      method,
      params: { workspace: project },
      query: new URLSearchParams(query),
      headers: new Headers(headers),
      json: async () => JSON.parse(body),
      async *body() {
        yield Buffer.from(body);
      },
    }) as unknown as HttpRequest;
  const query = at("mine.txt").split("?")[1]!;
  const place = project as WorkspaceId;
  const status = (answer: HttpResponse) => [answer.kind === "json" ? (answer.status ?? 200) : answer.kind, answer.kind === "json" ? (answer.value as { error?: string }).error : undefined];
  return pi.server.host.root(async (root) => pi.as(principal, async (own) => {
    const ctx = wrap(own as Ctx);
    const host = { things: await root.get(Things, {}), machines: () => through(machines.value), local: () => local, port: () => pi.server.port, signedIn };
    return [
      status(await currentFile(request("GET", query, ""), pi.server.port, ctx, local)),
      status(await saveText(request("PUT", query, "theirs", { "if-match": etagOfMine }), ctx, host)),
      status(await prepareAdd(request("POST", "", JSON.stringify({ path: "", name: "theirs.txt", sizeBytes: 6 })), ctx, place, local)),
      status(await addFile(request("PUT", "path=&name=theirs.txt&size=6", "theirs"), ctx, place, host)),
    ];
  }), context);
};
let etagOfMine = "";

it("acts as the person: a member without Use and a stranger change nothing", async () => {
  writeFileSync(join(folder, "mine.txt"), "mine");
  etagOfMine = (await read("mine.txt")).headers.get("etag") ?? "";
  const other = (await make(Project.name, "Other", { folder: outside })).workspace;
  const bob = await signedIn(await person(pi.server, { name: "Bob", in: [project as WorkspaceId], role: "viewer" }, context), "bob");
  const mallory = await signedIn(await person(pi.server, { name: "Mallory", in: [other as WorkspaceId], role: "editor" }, context), "mallory");
  assert.deepEqual(await asked(bob), Array(4).fill([403, "You don't have permission to view files here."]));
  assert.deepEqual(await asked(mallory), Array(4).fill([404, "Not found"]));
  assert.equal(onDisk("mine.txt"), "mine");
  assert.ok(!readdirSync(folder).includes("theirs.txt"));
});

/** `keep`, telling `run` each command before a computer gets it; what `run` answers is what the command prints instead. */
const commands = (keep: MachineKeep, run: (command: readonly string[]) => string | void) =>
  ({
    reach: async (...args: Parameters<MachineKeep["reach"]>) => {
      const at = (await keep.reach(...args))!;
      const env = new Proxy(at.env, {
        get: (from, name) => {
          const own = Reflect.get(from, name, from) as unknown;
          if (name !== "exec") return typeof own === "function" ? own.bind(from) : own;
          return async (command: string[], options: { onOutput(text: string, context: unknown, info: object): void }, ctx: never) => {
            const said = run(command);
            if (said === undefined) return from.exec(command, options, ctx);
            options.onOutput(said, ctx, { stream: "stdout" });
            return { ok: true, value: { exitCode: 0 } };
          };
        },
      });
      return { ...at, env };
    },
  }) as MachineKeep;

it("writes a text where nobody else can look, and refuses a file whose owner it can't keep", async () => {
  const me = await signedIn(ann, "apart");
  const mine = join(folder, "mine.txt");
  chmodSync(mine, 0o600);
  const seen: string[] = [];
  const [, saved] = await asked(me, undefined, undefined, (keep) =>
    commands(keep, (command) => {
      const file = command.at(-1)!;
      if (command[0] === "chmod") seen.push((statSync(join(file, "..")).mode & 0o777).toString(8), String(statSync(file).size));
    }),
  );
  assert.equal(saved?.[0], 200);
  assert.deepEqual(seen, ["700", "0"]);
  assert.deepEqual([onDisk("mine.txt"), (statSync(mine).mode & 0o777).toString(8)], ["theirs", "600"]);
  rmSync(join(folder, "theirs.txt"));

  writeFileSync(mine, "mine");
  const [, refused] = await asked(me, undefined, undefined, (keep) => commands(keep, (command) => (command[0] === "stat" && command.at(-1) === mine ? "600 0 0" : undefined)));
  assert.deepEqual(refused, [409, "This file belongs to another account or group on the computer, so it can only be changed there. Nothing was saved."]);
  assert.equal(onDisk("mine.txt"), "mine");
  await tidy();
  rmSync(join(folder, "theirs.txt"));
});

it("saves nothing over a change that comes while it saves", async () => {
  const me = await signedIn(ann, "changing");
  const [, saved] = await asked(me, undefined, async () => {
    writeFileSync(join(folder, "mine.txt"), "the agent's");
    return true;
  });
  assert.deepEqual(saved, [412, "This file changed on the computer since you opened it. Nothing was saved."]);
  assert.equal(onDisk("mine.txt"), "the agent's");
  // Its temp file cleared away at the last moment: the old text stays.
  writeFileSync(join(folder, "mine.txt"), "mine");
  const [, cleared] = await asked(me, undefined, async () => {
    for (const name of readdirSync(folder)) if (name.startsWith(".oppi-edit-")) rmSync(join(folder, name), { recursive: true });
    return true;
  });
  assert.equal(cleared?.[0], 409);
  assert.equal(onDisk("mine.txt"), "mine");
  // Somebody takes a right away meanwhile.
  chmodSync(join(folder, "mine.txt"), 0o644);
  const [, narrowed] = await asked(me, undefined, undefined, (keep) => commands(keep, (command) => void (command[0] === "chmod" && chmodSync(join(folder, "mine.txt"), 0o600))));
  assert.equal(narrowed?.[0], 412);
  assert.equal((statSync(join(folder, "mine.txt")).mode & 0o777).toString(8), "600");
  const [, ended] = await asked(me, undefined, async () => false);
  assert.deepEqual(ended, [403, "You can no longer change files here. Nothing was saved."]);
  await tidy();
  rmSync(join(folder, "theirs.txt"));
  writeFileSync(join(folder, "mine.txt"), "mine");
});

/** `ctx` with the project's folder on computer `machine`. */
const projectOn = (ctx: Ctx, machine: string): Ctx => {
  const value = { location: { kind: "folder", location: { machine, folder } } };
  const defaults = { value, watch: async () => ({ value, start() {}, stop: async () => ({ kind: "stopped" }), closed: new Promise(() => {}) }) };
  const over = <T extends object>(target: T, own: (name: PropertyKey) => unknown): T =>
    new Proxy(target, {
      get(from, name) {
        const found = own(name) ?? Reflect.get(from, name, from);
        return typeof found === "function" ? found.bind(from) : found;
      },
    });
  const get = async (type: { name?: string }, ...rest: never[]) => {
    const held = await (ctx.get as (...args: unknown[]) => Promise<object>)(type, ...rest);
    return type.name === SessionDefaultsKind.name ? over(held, (name) => (name === "defaults" ? defaults : undefined)) : held;
  };
  return over(ctx, (name) => (name === "get" ? get : undefined));
};

it("goes to the computer the folder is on, and says so when that one is off", async () => {
  const input = { address: { host: "127.0.0.1", port: 1, user: "alex" }, hostKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMadeUpMadeUpMadeUpMadeUpMadeUpMadeUpMade"], signIn: { kind: "system" } };
  const { thing: attic } = await pi.at(ann, GLOBAL, (held, ctx) => held.makeThing({ kind: "pi.ssh.host", name: "Attic", input }, ctx));
  const me = await signedIn(ann, "me");
  assert.deepEqual(await asked(me, (ctx) => projectOn(ctx, attic)), Array(4).fill([503, "This computer isn't reachable right now."]));
  // The same folder and file are on this one.
  assert.equal(onDisk("mine.txt"), "mine");
  assert.ok(!readdirSync(folder).includes("theirs.txt"));
  await pi.at(ann, GLOBAL, (held, ctx) => held.removeThing({ thing: attic }, ctx));
});

it("lands nothing once the phone's sign-in has ended", async () => {
  const { contentUrl } = await prepared("", "after.txt", 10);
  // A chat's attachment too.
  const { workspace: session } = await pi.at(ann, project, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Chat", input: {} }, ctx));
  const chat = `/workspaces/${project}/sessions/${session}/attachments`;
  const attached = (await (await ask("POST", chat, JSON.stringify({ name: "after.txt", mimeType: "text/plain", sizeBytes: 10 }), { "content-type": "application/json" })).json()) as { uploadId: string };
  let end = () => {};
  const ended = new Promise<void>((resolve) => (end = resolve));
  const elsewhere = () => [process.env.HOME!, pi.server.home, pi.server.dataDir].flatMap((root) => readdirSync(root, { recursive: true, encoding: "utf8" }));
  const attaching = sendSlowly(`${chat}/${attached.uploadId}/content`, 10, ["beans", "beans"], () => ended);
  await eventually("the attachment under way", () => elsewhere().some((name) => name.includes(".pi-roam-upload-")));
  const answer = await sendSlowly(contentUrl, 10, ["beans", "beans"], async () => {
    await underWay("");
    await pi.as(ann, async (ctx) => {
      const signIns = await ctx.get(SignIns, {});
      const { items } = await signIns.rows.ofProvider.page({ provider: "oppi.mobile" }, 50, ctx);
      for (const { signIn } of items) await signIns.revoke({ person: ann.person, signIn }, ctx);
    });
    end();
  });
  assert.deepEqual(await attaching, { status: 400, error: "This phone is no longer paired. The file wasn't sent." });
  await eventually("no temp file there", () => !elsewhere().some((name) => name.includes(".pi-roam-upload-")));
  assert.ok(!elsewhere().some((name) => name.endsWith("-after.txt")));
  assert.deepEqual(answer, { status: 403, error: "You can no longer change files here. Nothing was saved." });
  await tidy();
  assert.ok(!readdirSync(folder).includes("after.txt"));
  assert.equal((await save("mine.txt", etagOfMine, "late")).status, 401);
  assert.equal((await prepare({ path: "", name: "after.txt", sizeBytes: 1 })).status, 401);
  assert.equal(onDisk("mine.txt"), "mine");
});
