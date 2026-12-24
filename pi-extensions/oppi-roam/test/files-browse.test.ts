import assert from "node:assert/strict";
import { generateKeyPairSync } from "node:crypto";
import { closeSync, mkdirSync, mkdtempSync, openSync, realpathSync, rmSync, symlinkSync, unlinkSync, writeFileSync, writeSync } from "node:fs";
import http from "node:http";
import { createServer } from "node:net";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { after, before, describe, it } from "node:test";
import {
  BACKGROUND_CONTEXT as context,
  type Ctx,
  idOf,
  PI_WORKSPACE,
  ThingsList,
  until as untilWatch,
  withAbortSignal,
  type WorkspaceId,
  withTicks,
} from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { Files, FolderListing } from "@earendil-works/pi-roam/v1/files";
import { ServerCommands, ServerRuntime, type HttpRequest, type HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { AgentKind, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { callAnswer, owner, person, type PagePerson, TEST_MODEL_PROVIDER, testModelProvider } from "@earendil-works/pi-roam/v1/testing";
import type { JsonRecord } from "../core/oppi.js";
import {
  BROWSE_PAGE_SIZE,
  currentFile,
  currentFileMediaInfo,
  currentFileSidecars,
  FileReadLimiter,
  listContents,
  MAX_PARALLEL_FILE_READS,
  parseSafeRelativePath,
  streamDownload,
} from "../phone/browse.ts";
import { placesNow } from "../phone/places.ts";
import { openSession } from "../phone/session.ts";
import { BASE } from "../plugin.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

let pi: Roam;
let ann: PagePerson;
let annSignedIn: PagePerson;
let reader: PagePerson;
let readerSignedIn: PagePerson;
let outsider: PagePerson;
let globalWorkspaceId: string;
let scratchDir: string;
let projectDir: string;
let movedSessionDir: string;
let subagentDir: string;
let outsideDir: string;
let deletedProjectDir: string;
let projectId: string;
let deletedProjectId: string;
let homeProjectId: string;
let rootProjectId: string;
let sessionId: string;
let noFolderSessionId: string;
let phoneToken = "";
let expectedResponseFailures = 0;

const localMachine = () => ({ home: pi.server.home, dataDir: pi.server.dataDir, stateDir: pi.server.dataDir });

const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const untilReady = async <T>(what: string, is: () => T | Promise<T>): Promise<NonNullable<T>> => {
  for (const end = Date.now() + 20_000; ; await wait(20)) {
    const found = await is();
    if (found) return found as NonNullable<T>;
    if (Date.now() > end) throw new Error(`Never came: ${what}`);
  }
};

function makeRequest(
  method: string,
  path: string,
  params: Record<string, string> = {},
  queryString = "",
  headers: Record<string, string> = {},
): HttpRequest {
  const query = new URLSearchParams(queryString);
  const headerMap = new Headers(headers);
  return {
    method,
    path,
    params,
    query,
    headers: headerMap,
    nonce: "",
    provenance: { kind: "direct" },
    json: async () => undefined,
    body: () => (async function* () {})(),
  } as unknown as HttpRequest;
}

async function readBytesResponse(res: HttpResponse, ctx: Ctx, offset = 0, length?: number): Promise<Uint8Array> {
  assert.equal(res.kind, "bytes");
  const total = length ?? res.size ?? 0;
  const out = new Uint8Array(total);
  let pos = 0;
  while (pos < total) {
    const want = Math.min(256 * 1024, total - pos);
    const chunk = await res.read(offset + pos, want, ctx);
    assert.ok(chunk.byteLength > 0, "expected non-empty chunk");
    out.set(chunk, pos);
    pos += chunk.byteLength;
  }
  return out;
}

async function pairPhone(): Promise<{ token: string; deviceId: string }> {
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  const { url } = await untilReady("invite url", async () => (await command?.run(context).catch(() => undefined)) as { url: string } | undefined);
  const envelope = JSON.parse(Buffer.from(new URL(url).searchParams.get("invite") ?? "", "base64url").toString());
  const pairingToken = JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString()).pairingToken as string;
  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const { kty, crv, x, y } = publicKey.export({ format: "jwk" });
  const res = await fetch(`http://127.0.0.1:${pi.server.port}${BASE}/pair`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-oppi-from": "100.64.0.99" },
    body: JSON.stringify({ pairingToken, deviceName: "Test iPhone", devicePublicKey: { kty, crv, x, y } }),
  });
  assert.equal(res.status, 200);
  const body = (await res.json()) as { accessToken: string; deviceId: string };
  return { token: body.accessToken, deviceId: body.deviceId };
}

function phoneFetch(path: string, init: RequestInit = {}, token = phoneToken) {
  return fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}`, {
    ...init,
    headers: {
      ...(token ? { authorization: `Bearer ${token}` } : {}),
      ...(init.headers as Record<string, string> | undefined),
    },
  });
}

async function openAgent(principal: PagePerson, sess: string) {
  return pi.as(principal, async (ctx) => {
    const things = await ctx.get(ThingsList, { workspace: sess as WorkspaceId, kind: AgentKind.name, from: "" });
    const [row] = (await untilWatch(things.list, (list) => list.rows.length > 0, ctx)).rows;
    const thing = row && idOf(AgentKind, row);
    assert.ok(thing);
    return thing;
  });
}

before(async () => {
  pi = await roam(TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);

  // Configure gate address so `oppi-pair` works on this test server.
  const free = createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => free.once("listening", resolve));
  const { port } = free.address() as AddressInfo;
  await new Promise((resolve) => free.close(resolve));
  writeFileSync(join(pi.server.dataDir, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port }), { mode: 0o600 });
  await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);

  scratchDir = mkdtempSync(join(tmpdir(), "oppi-browse-test-"));
  projectDir = join(scratchDir, "project");
  movedSessionDir = join(scratchDir, "moved-session");
  subagentDir = join(scratchDir, "subagent-dir");
  outsideDir = join(scratchDir, "outside-secret");
  deletedProjectDir = join(scratchDir, "will-delete");

  mkdirSync(projectDir, { recursive: true });
  mkdirSync(join(projectDir, "sub"), { recursive: true });
  mkdirSync(join(projectDir, "many"), { recursive: true });
  mkdirSync(join(projectDir, ".ssh"), { recursive: true });
  mkdirSync(join(projectDir, ".docker"), { recursive: true });
  mkdirSync(movedSessionDir, { recursive: true });
  mkdirSync(subagentDir, { recursive: true });
  mkdirSync(outsideDir, { recursive: true });
  mkdirSync(deletedProjectDir, { recursive: true });

  // Outside secret files (must never be reachable through project or session).
  writeFileSync(join(outsideDir, "secret.txt"), "TOP-SECRET-OUTSIDE");
  writeFileSync(join(outsideDir, "deep.txt"), "OUTSIDE-DIR-SECRET");

  // Regular project files, text, binary, media + sidecars, credentials, symlinks.
  writeFileSync(join(projectDir, "hello.txt"), "Hello Pi Roam!\nSecond line.\n");
  writeFileSync(join(projectDir, "Makefile"), "all:\n\techo hi\n");
  writeFileSync(join(projectDir, "tokens.json"), '{"color":"blue"}');
  writeFileSync(join(projectDir, ".env.example"), "API_KEY=example\n");
  writeFileSync(join(projectDir, "sub", "nested.md"), "# Nested\n");
  writeFileSync(join(projectDir, "clip.mp4"), Buffer.from([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]));
  writeFileSync(join(projectDir, "clip.vtt"), "WEBVTT\n\n00:00.000 --> 00:01.000\nHi\n");
  writeFileSync(join(projectDir, "clip.en.srt"), "1\n00:00:00,000 --> 00:00:01,000\nHi\n");
  writeFileSync(join(projectDir, "clip.txt"), "not a sidecar");
  writeFileSync(join(projectDir, "empty.txt"), "");
  writeFileSync(join(projectDir, "binary.bin"), Buffer.from(Array.from({ length: 4096 }, (_, i) => i & 0xff)));
  writeFileSync(join(projectDir, "page.html"), "<!doctype html><script>alert(1)</script>");
  writeFileSync(join(projectDir, "icon.svg"), '<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>');
  writeFileSync(join(projectDir, "~$b.txt"), "OFFICE-LOCK-FILE");
  writeFileSync(join(projectDir, "50%2etxt"), "PERCENT-2E-FILE");
  writeFileSync(join(projectDir, "100% done.md"), "# 100% done\n");
  writeFileSync(join(projectDir, "%e9.txt"), "LATIN1-PERCENT-FILE");

  // Populate the isolated temp HOME with made-up secrets (Oppi, Pi, Pi Roam macOS/Linux, vault keys, .ssh) and safe files.
  const home = pi.server.home;
  for (const dir of [
    ".config/oppi",
    ".config/oppi/worktrees/wt1",
    ".pi/agent",
    ".config/pi",
    ".config/pi/server/default",
    "Library/Application Support/Pi/pis/default/oppi.mobile",
    "Library/Logs/Pi/pis/default/logs",
    ".local/share/pi/pis/default",
    ".local/state/pi/pis/default/logs",
    ".ssh",
    ".roam-data.secrets-key-deadbeef",
  ]) {
    mkdirSync(join(home, dir), { recursive: true });
  }
  writeFileSync(join(home, "notes.txt"), "HOME-SAFE-NOTE");
  writeFileSync(join(home, ".config/oppi/config.json"), '{"token":"oppi-secret-token"}');
  writeFileSync(join(home, ".config/oppi/identity_ed25519"), "OPPI-IDENTITY-KEY");
  writeFileSync(join(home, ".config/oppi/tokens.json"), '{"token":"oppi-token-file"}');
  writeFileSync(join(home, ".config/oppi/worktrees/wt1/readme.txt"), "WORKTREE-OK");
  writeFileSync(join(home, ".pi/agent/models.json"), '{"apiKey":"pi-agent-secret"}');
  writeFileSync(join(home, ".pi/agent/mcp.json"), '{"token":"pi-agent-mcp"}');
  writeFileSync(join(home, ".pi/agent/auth.json"), '{"token":"pi-agent-auth"}');
  writeFileSync(join(home, ".config/pi/models.json"), '{"apiKey":"pi-config-secret"}');
  writeFileSync(join(home, ".config/pi/mcp.json"), '{"token":"pi-config-mcp"}');
  writeFileSync(join(home, ".config/pi/AGENTS.md"), "# Safe global instructions\n");
  writeFileSync(join(home, ".config/pi/server/default/models.json"), '{"apiKey":"roam-server-models"}');
  writeFileSync(join(home, ".config/pi/server/default/mcp.json"), '{"token":"roam-server-mcp"}');
  writeFileSync(join(home, ".config/pi/server/default/tls.key"), "ROAM-SERVER-KEY");
  writeFileSync(join(home, "Library/Application Support/Pi/pis/default/oppi.mobile/devices.json"), '{"devices":[]}');
  writeFileSync(join(home, "Library/Logs/Pi/pis/default/logs/server.log"), "MAC-ROAM-STATE-LOG");
  writeFileSync(join(home, ".local/share/pi/pis/default/server.db"), "LINUX-ROAM-DATA");
  writeFileSync(join(home, ".local/state/pi/pis/default/logs/server.log"), "LINUX-ROAM-STATE-LOG");
  writeFileSync(join(home, ".ssh/id_ed25519"), "SSH-HOME-KEY");
  writeFileSync(join(home, ".roam-data.secrets-key-deadbeef/key"), "VAULT-KEY-IN-HOME");

  // Made-up vault key beside the test server's actual dataDir (outside temp HOME).
  const dataVaultDir = join(dirname(pi.server.dataDir), `.${basename(pi.server.dataDir)}.secrets-key-test`);
  mkdirSync(dataVaultDir, { recursive: true });
  writeFileSync(join(dataVaultDir, "key"), "VAULT-KEY-BESIDE-DATADIR");

  // Credential files and protected folders inside the workspace (must be hidden and 403).
  writeFileSync(join(projectDir, ".env"), "SECRET_KEY=real-secret\n");
  writeFileSync(join(projectDir, ".env.local"), "LOCAL_SECRET=1\n");
  writeFileSync(join(projectDir, "id_ed25519"), "made-up key\n");
  writeFileSync(join(projectDir, "id_ed25519.pub"), "ssh-ed25519 made-up alex\n");
  writeFileSync(join(projectDir, "deploy-notes.txt"), "-----BEGIN OPENSSH PRIVATE KEY-----\nmade-up\n");
  writeFileSync(join(projectDir, ".npmrc"), "//registry/:_authToken=secret\n");
  writeFileSync(join(projectDir, "cert.pem"), "-----BEGIN PRIVATE KEY-----\n");
  writeFileSync(join(projectDir, "server.key"), "private-key-material\n");
  writeFileSync(join(projectDir, "auth.json"), '{"token":"secret"}');
  writeFileSync(join(projectDir, ".ssh", "id_rsa"), "SSH-PRIVATE-KEY");
  writeFileSync(join(projectDir, ".docker", "config.json"), '{"auths":{}}');

  // Symlinks: inside file, inside dir, escaping file, escaping dir, dangling, and symlink to inside .env.
  symlinkSync(join(projectDir, "sub", "nested.md"), join(projectDir, "link-in-file.md"));
  symlinkSync(join(projectDir, "sub"), join(projectDir, "link-in-dir"));
  symlinkSync(join(outsideDir, "secret.txt"), join(projectDir, "link-out-file.txt"));
  symlinkSync(join(outsideDir), join(projectDir, "link-out-dir"));
  symlinkSync(join(projectDir, "no-such-target.txt"), join(projectDir, "link-dangling.txt"));
  symlinkSync(join(projectDir, ".env"), join(projectDir, "link-to-env.txt"));

  // >200 entries in `many/` to exercise Roam's 200-entry FolderListing window AND Oppi's `?after=` paging.
  for (let i = 0; i < 235; i += 1) {
    writeFileSync(join(projectDir, "many", `file-${String(i).padStart(3, "0")}.txt`), `n=${i}`);
  }

  // Large deterministic binary file (6 MiB) for streaming / Range / hangup tests.
  const largePath = join(projectDir, "large.bin");
  const fd = openSync(largePath, "w");
  const block = Buffer.alloc(64 * 1024);
  for (let i = 0; i < block.length; i += 1) block[i] = i % 251;
  for (let b = 0; b < 96; b += 1) writeSync(fd, block); // 96 * 64 KiB = 6 MiB
  closeSync(fd);

  // Moved session folder and subagent folder.
  writeFileSync(join(movedSessionDir, "moved.txt"), "FROM-MOVED-SESSION-FOLDER");
  writeFileSync(join(movedSessionDir, ".env"), "MOVED-ENV-SECRET");
  symlinkSync(join(outsideDir, "secret.txt"), join(movedSessionDir, "escape.txt"));
  symlinkSync(join(movedSessionDir, "moved.txt"), join(movedSessionDir, "alias.txt"));
  writeFileSync(join(subagentDir, "subagent-only.txt"), "FROM-SUBAGENT-FOLDER");

  // Create projects and sessions in Pi Roam.
  projectId = (
    await pi.at(ann, GLOBAL, (held, ctx) =>
      held.makeWorkspace({ kind: Project.name, name: "Alpha", input: { folder: projectDir } }, ctx),
    )
  ).workspace;

  deletedProjectId = (
    await pi.at(ann, GLOBAL, (held, ctx) =>
      held.makeWorkspace({ kind: Project.name, name: "Vanished", input: { folder: deletedProjectDir } }, ctx),
    )
  ).workspace;
  rmSync(deletedProjectDir, { recursive: true, force: true });

  homeProjectId = (
    await pi.at(ann, GLOBAL, (held, ctx) =>
      held.makeWorkspace({ kind: Project.name, name: "HomeProject", input: { folder: pi.server.home } }, ctx),
    )
  ).workspace;

  rootProjectId = (
    await pi.at(ann, GLOBAL, (held, ctx) =>
      held.makeWorkspace({ kind: Project.name, name: "RootProject", input: { folder: "/" } }, ctx),
    )
  ).workspace;

  sessionId = (
    await pi.at(ann, projectId, (held, ctx) =>
      held.makeWorkspace({ kind: SessionWorkspace.name, name: "Main Chat", input: {} }, ctx),
    )
  ).workspace;

  noFolderSessionId = (
    await pi.at(ann, projectId, (held, ctx) =>
      held.makeWorkspace({ kind: SessionWorkspace.name, name: "No Folder Chat", input: {} }, ctx),
    )
  ).workspace;

  // Move `sessionId` to `movedSessionDir` and clear `noFolderSessionId`'s folder.
  const agentThing = await openAgent(ann, sessionId);
  await pi.as(ann, async (ctx) => {
    const agent = await ctx.get(AgentKind.contract, { workspace: sessionId as WorkspaceId, thing: agentThing });
    const loc = await untilWatch(agent.location, (v) => v !== null, ctx);
    assert.ok(loc);
    const configurable = withTicks(agent, "configure");
    assert.ok(configurable);
    await configurable.moveLocation({ location: { machine: loc.machine, folder: movedSessionDir } }, ctx);
    agent.release();
  });

  const noFolderAgentThing = await openAgent(ann, noFolderSessionId);
  await pi.as(ann, async (ctx) => {
    const agent = await ctx.get(AgentKind.contract, { workspace: noFolderSessionId as WorkspaceId, thing: noFolderAgentThing });
    const configurable = withTicks(agent, "configure");
    assert.ok(configurable);
    await configurable.moveLocation({ location: null }, ctx);
    agent.release();
  });

  // Create a `viewer` (read-only on machine!) in `sessionId` AND an `outsider` who is NOT in `projectId` or `sessionId`.
  const otherProject = (
    await pi.at(ann, GLOBAL, (held, ctx) =>
      held.makeWorkspace({ kind: Project.name, name: "Other", input: { folder: subagentDir } }, ctx),
    )
  ).workspace;
  reader = await person(pi.server, { name: "Bob", in: [sessionId as WorkspaceId], role: "viewer" }, context);
  const readerSignIn = await pi.as(ann, async (ctx) => {
    const signIns = await ctx.get(SignIns, {});
    try {
      const issued = await signIns.issue(
        { person: reader.person, name: reader.name, provider: "oppi.mobile", subject: "bob-test-phone", label: "Bob Phone", kind: "device" },
        ctx,
      );
      return issued.signIn;
    } finally {
      signIns.release();
    }
  });
  readerSignedIn = { ...reader, signIn: readerSignIn } as PagePerson;
  const annDirectSignIn = await pi.as(ann, async (ctx) => {
    const signIns = await ctx.get(SignIns, {});
    try {
      const issued = await signIns.issue(
        { person: ann.person, name: ann.name, provider: "oppi.mobile", subject: "ann-direct-test", label: "Ann Direct", kind: "device" },
        ctx,
      );
      return issued.signIn;
    } finally {
      signIns.release();
    }
  });
  annSignedIn = { ...ann, signIn: annDirectSignIn } as PagePerson;
  outsider = await person(pi.server, { name: "Mallory", in: [otherProject as WorkspaceId], role: "editor" }, context);
  [globalWorkspaceId] = (await pi.as(ann, placesNow)).keys();

  ({ token: phoneToken } = await pairPhone());
});

after(async () => {
  await pi.close();
  rmSync(scratchDir, { recursive: true, force: true });
  const dataVaultDir = join(dirname(pi.server.dataDir), `.${basename(pi.server.dataDir)}.secrets-key-test`);
  rmSync(dataVaultDir, { recursive: true, force: true });
  const unexpected = pi.errors().filter((e) => !(e.kind === "http" && e.error.kind === "response_failed"));
  assert.deepEqual(unexpected, []);
  const responseFailures = pi.errors().filter((e) => e.kind === "http" && e.error.kind === "response_failed");
  assert.ok(responseFailures.length <= expectedResponseFailures, `unexpected response_failed errors: ${responseFailures.length} > ${expectedResponseFailures}`);
});

describe("Pi Roam read-only files browsing", () => {
  it("advertises surfaces.files=true, surfaces.hostFiles=false, surfaces.git=false, and no edit capabilities", async () => {
    const res = await phoneFetch("/server/info");
    assert.equal(res.status, 200);
    const info = (await res.json()) as { capabilities: JsonRecord };
    const surfaces = info.capabilities.surfaces as JsonRecord;
    assert.equal(surfaces.files, true);
    assert.equal(surfaces.hostFiles, false);
    assert.equal(surfaces.git, false);
    assert.equal(info.capabilities.workspaceFileEditing, undefined);
    assert.equal(info.capabilities.fileEditOrigins, undefined);
  });

  it("refuses host files (/host/contents and origin=host) and editing (PUT /files/current)", async () => {
    for (const path of ["/host/contents", "/host/contents/", "/host/contents/sub"]) {
      const res = await phoneFetch(path);
      assert.equal(res.status, 404, `expected 404 for ${path}`);
    }
    const hostFile = await phoneFetch(`/files/current?origin=host&path=${encodeURIComponent(join(projectDir, "hello.txt"))}`);
    assert.equal(hostFile.status, 403);
    const put = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=hello.txt`, {
      method: "PUT",
      body: "overwrite",
    });
    assert.equal(put.status, 404);
  });

  it("lists directories with >200 entries across pages in byte order using ?after=", async () => {
    const seen: string[] = [];
    let after: string | null = null;
    let pages = 0;
    do {
      const q = after ? `?after=${encodeURIComponent(after)}` : "";
      const res = await phoneFetch(`/workspaces/${projectId}/contents/many/${q}`);
      assert.equal(res.status, 200);
      const body = (await res.json()) as {
        path: string;
        entries: { name: string; type: string; size: number; modifiedAt: number }[];
        truncated: boolean;
        next: string | null;
      };
      assert.equal(body.path, "many/");
      pages += 1;
      if (pages === 1) {
        assert.equal(body.entries.length, BROWSE_PAGE_SIZE);
        assert.equal(body.truncated, true);
        assert.equal(body.next, body.entries.at(-1)?.name);
      } else {
        assert.equal(body.truncated, false);
        assert.equal(body.next, null);
      }
      seen.push(...body.entries.map((e) => e.name));
      after = body.next;
    } while (after !== null);

    assert.equal(pages, 2);
    assert.equal(seen.length, 235);
    assert.equal(new Set(seen).size, 235);
    assert.equal(seen[0], "file-000.txt");
    assert.equal(seen[234], "file-234.txt");
  });

  it("serves text and binary files with GET, HEAD, Range (206/416), sidecars, media-info, and no editing ETag", async () => {
    // Full text GET
    const textRes = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=hello.txt`);
    assert.equal(textRes.status, 200);
    assert.match(textRes.headers.get("content-type") ?? "", /^text\/plain/);
    assert.equal(textRes.headers.get("etag"), null);
    assert.equal(textRes.headers.get("x-oppi-edit-origin"), null);
    assert.equal(textRes.headers.get("cache-control"), "private, no-store");
    assert.equal(textRes.headers.get("accept-ranges"), "bytes");
    assert.equal(await textRes.text(), "Hello Pi Roam!\nSecond line.\n");

    // Extensionless known text file (Makefile)
    const makeRes = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=Makefile`);
    assert.equal(makeRes.status, 200);
    assert.match(makeRes.headers.get("content-type") ?? "", /^text\/plain/);

    // HEAD returns headers + size with empty body
    const headRes = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=binary.bin`, {
      method: "HEAD",
    });
    assert.equal(headRes.status, 200);
    assert.equal(headRes.headers.get("content-length"), "4096");
    assert.equal(headRes.headers.get("etag"), null);
    assert.equal((await headRes.arrayBuffer()).byteLength, 0);

    // Binary partial Range read (206)
    const rangeRes = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=binary.bin`, {
      headers: { Range: "bytes=100-199" },
    });
    assert.equal(rangeRes.status, 206);
    assert.equal(rangeRes.headers.get("content-range"), "bytes 100-199/4096");
    assert.equal(rangeRes.headers.get("content-length"), "100");
    const part = new Uint8Array(await rangeRes.arrayBuffer());
    assert.equal(part.length, 100);
    assert.deepEqual([...part], Array.from({ length: 100 }, (_, i) => (100 + i) & 0xff));

    // Unsatisfiable Range (416)
    const badRange = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=binary.bin`, {
      headers: { Range: "bytes=99999-100000" },
    });
    assert.equal(badRange.status, 416);

    // Empty file (0 bytes)
    const emptyRes = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=empty.txt`);
    assert.equal(emptyRes.status, 200);
    assert.equal(emptyRes.headers.get("content-length"), "0");
    assert.equal((await emptyRes.arrayBuffer()).byteLength, 0);

    // Sidecars
    const sidecarsRes = await phoneFetch(`/files/current/sidecars?origin=workspace&workspaceId=${projectId}&path=clip.mp4`);
    assert.equal(sidecarsRes.status, 200);
    const sidecars = (await sidecarsRes.json()) as { names: string[] };
    assert.deepEqual(sidecars.names, ["clip.en.srt", "clip.vtt"]);

    // Media info
    const mediaRes = await phoneFetch(`/files/current/media-info?origin=workspace&workspaceId=${projectId}&path=clip.mp4`);
    assert.equal(mediaRes.status, 200);
    assert.deepEqual(await mediaRes.json(), {});
  });

  it("handles symlinks in and out, and hides/refuses Oppi credential files and protected folders", async () => {
    const listRes = await phoneFetch(`/workspaces/${projectId}/contents/`);
    assert.equal(listRes.status, 200);
    const { entries } = (await listRes.json()) as { entries: { name: string; type: string }[] };
    const byName = new Map(entries.map((e) => [e.name, e.type]));

    // Inside symlinks appear as their resolved target kind and work normally.
    assert.equal(byName.get("link-in-file.md"), "file");
    assert.equal(byName.get("link-in-dir"), "directory");
    const inFile = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=link-in-file.md`);
    assert.equal(inFile.status, 200);
    assert.equal(await inFile.text(), "# Nested\n");
    const inDir = await phoneFetch(`/workspaces/${projectId}/contents/link-in-dir/`);
    assert.equal(inDir.status, 200);
    const inDirBody = (await inDir.json()) as { entries: { name: string }[] };
    assert.deepEqual(inDirBody.entries.map((e) => e.name), ["nested.md"]);

    // Escaping symlinks, dangling symlinks, and symlinks to credentials are NOT listed.
    for (const forbiddenName of [
      "link-out-file.txt",
      "link-out-dir",
      "link-dangling.txt",
      "link-to-env.txt",
      ".env",
      ".env.local",
      ".npmrc",
      "cert.pem",
      "server.key",
      "id_ed25519",
      "auth.json",
      ".ssh",
    ]) {
      assert.equal(byName.has(forbiddenName), false, `${forbiddenName} must not be listed`);
    }

    // Ordinary files and .env.example ARE listed and readable.
    assert.equal(byName.get(".env.example"), "file");
    assert.equal(byName.get("tokens.json"), "file");
    assert.equal((await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=id_ed25519.pub`)).status, 200);
    assert.equal((await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=.env.example`)).status, 200);
    assert.equal((await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=tokens.json`)).status, 200);

    // Direct reads of escaping symlinks and credentials are refused (403).
    for (const blocked of [
      "link-out-file.txt",
      "link-out-dir/deep.txt",
      "link-to-env.txt",
      ".env",
      ".env.local",
      ".npmrc",
      "cert.pem",
      "server.key",
      "id_ed25519",
      // Known by its first line only.
      "deploy-notes.txt",
      "auth.json",
      ".ssh/id_rsa",
      ".docker/config.json",
    ]) {
      const res = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=${encodeURIComponent(blocked)}`);
      assert.equal(res.status, 403, `expected 403 for ${blocked}, got ${res.status}`);
    }
    assert.equal((await phoneFetch(`/workspaces/${projectId}/contents/link-out-dir/`)).status, 403);
    assert.equal((await phoneFetch(`/workspaces/${projectId}/contents/.ssh/`)).status, 403);
  });

  it("refuses every kind of path escape for both use and read principals", async () => {
    const escapes = [
      "/etc/passwd",
      "//etc/passwd",
      join(outsideDir, "secret.txt"),
      "..",
      "../outside-secret/secret.txt",
      "sub/../../outside-secret/secret.txt",
      "file:///etc/passwd",
      "C:\\Windows\\win.ini",
      "C:/Windows/win.ini",
      "..\\outside-secret\\secret.txt",
      "sub\\..\\..\\secret.txt",
      "\\etc\\passwd",
      "hello.txt\0.png",
    ];
    // Single-encoded escapes sent raw in the query string decode once on HTTP arrival and must still be 403.
    const rawEncodedEscapes = [
      "%2e%2e/outside-secret/secret.txt",
      ".%2e/outside-secret/secret.txt",
      "%2e%2e%2foutside-secret%2fsecret.txt",
      "..%5coutside-secret%5csecret.txt",
      "hello%00.txt",
    ];
    // Plain-name lookalikes (literal `~` or double-encoded `%`) are joined literally by Roam and never escape.
    const literalLookalikes = [
      "~",
      "~/.ssh/id_rsa",
      "~root/.bashrc",
      "%252e%252e%252foutside-secret%252fsecret.txt",
      "%c0%afetc%c0%afpasswd",
    ];

    // Unit check on parseSafeRelativePath itself
    for (const attack of escapes) {
      const parsed = parseSafeRelativePath(attack, { allowEmpty: false });
      assert.equal(parsed.ok, false, `parseSafeRelativePath must reject ${JSON.stringify(attack)}`);
    }

    // Live check as owner (`use` right) over HTTP on project AND moved session
    for (const attack of escapes) {
      const wsRes = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=${encodeURIComponent(attack)}`);
      assert.equal(wsRes.status, 403, `use workspace escape ${JSON.stringify(attack)} -> ${wsRes.status}`);
      const sessRes = await phoneFetch(`/files/current?origin=session&sessionId=${sessionId}&path=${encodeURIComponent(attack)}`);
      assert.equal(sessRes.status, 403, `use session escape ${JSON.stringify(attack)} -> ${sessRes.status}`);
    }
    for (const rawAttack of rawEncodedEscapes) {
      const wsRes = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=${rawAttack}`);
      assert.equal(wsRes.status, 403, `use workspace encoded escape ${rawAttack} -> ${wsRes.status}`);
      const sessRes = await phoneFetch(`/files/current?origin=session&sessionId=${sessionId}&path=${rawAttack}`);
      assert.equal(sessRes.status, 403, `use session encoded escape ${rawAttack} -> ${sessRes.status}`);
    }
    for (const literal of literalLookalikes) {
      const wsRes = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=${encodeURIComponent(literal)}`);
      assert.ok(wsRes.status === 403 || wsRes.status === 404, `literal ${literal} must not escape, got ${wsRes.status}`);
      const sessRes = await phoneFetch(`/files/current?origin=session&sessionId=${sessionId}&path=${encodeURIComponent(literal)}`);
      assert.ok(sessRes.status === 403 || sessRes.status === 404, `session literal ${literal} must not escape, got ${sessRes.status}`);
    }

    // Live check as `readerSignedIn` (`read` right on session, with a real Roam sign-in) through Roam directly
    await pi.as(readerSignedIn, async (ctx) => {
      // First confirm reader really has `read` (not `use`) and CAN read legitimate files inside the session folder!
      const files = await ctx.get(Files, { workspace: sessionId as WorkspaceId, machine: (await untilWatch((await ctx.get(AgentKind.contract, { workspace: sessionId as WorkspaceId, thing: await openAgent(readerSignedIn, sessionId) })).location, (v) => v !== null, ctx))!.machine });
      const access = await untilWatch(files.access, () => true, ctx);
      assert.equal(access.kind, "read");
      files.release();

      const okList = await listContents(
        makeRequest("GET", `/workspaces/${projectId}/contents/`, { "*": "" }, `sessionId=${sessionId}`),
        ctx,
        projectId as WorkspaceId,
        localMachine(),
      );
      assert.equal(okList.kind, "json");
      assert.equal(okList.status, 200);
      const names = ((okList.value as JsonRecord).entries as { name: string }[]).map((e) => e.name);
      assert.deepEqual(names, ["alias.txt", "moved.txt"]); // escape.txt and .env omitted!

      const okFile = await currentFile(
        makeRequest("GET", "/files/current", {}, `origin=session&sessionId=${sessionId}&path=moved.txt`),
        pi.server.port,
        ctx,
        localMachine(),
      );
      const bytes = await readBytesResponse(okFile, ctx);
      assert.equal(Buffer.from(bytes).toString("utf8"), "FROM-MOVED-SESSION-FOLDER");

      // Every path escape and escaping symlink and credential is refused for `read` too!
      for (const attack of [...escapes, "escape.txt", ".env"]) {
        const res = await currentFile(
          makeRequest("GET", "/files/current", {}, `origin=session&sessionId=${sessionId}&path=${encodeURIComponent(attack)}`),
          pi.server.port,
          ctx,
          localMachine(),
        );
        assert.equal(res.kind, "json", `read escape ${JSON.stringify(attack)} must return json error`);
        assert.equal(res.status, 403, `read escape ${JSON.stringify(attack)} -> ${res.status}`);
      }
    });
  });

  it("browses a moved session's own folder (and a subagent's own folder), and uses plain words for missing/deleted folders", async () => {
    // Session was moved to movedSessionDir, different from projectDir!
    const sessList = await phoneFetch(`/workspaces/${projectId}/contents/?sessionId=${sessionId}`);
    assert.equal(sessList.status, 200);
    const sessEntries = ((await sessList.json()) as { entries: { name: string }[] }).entries.map((e) => e.name);
    assert.deepEqual(sessEntries, ["alias.txt", "moved.txt"]);

    const sessFile = await phoneFetch(`/files/current?origin=session&sessionId=${sessionId}&path=moved.txt`);
    assert.equal(sessFile.status, 200);
    assert.equal(await sessFile.text(), "FROM-MOVED-SESSION-FOLDER");

    // Project file is NOT in the moved session folder.
    const notInSess = await phoneFetch(`/files/current?origin=session&sessionId=${sessionId}&path=hello.txt`);
    assert.equal(notInSess.status, 404);

    // Spawn a real subagent and move its conversation to `subagentDir`, proving `<session>.<conversation>` uses its own folder.
    const workerProvider = await testModelProvider(
      pi.server,
      { workspace: globalWorkspaceId as WorkspaceId, by: ann as never, script: ["Subagent ready."], name: "BrowseSubWorker" },
      context,
    );
    const mainProvider = await testModelProvider(
      pi.server,
      {
        workspace: globalWorkspaceId as WorkspaceId,
        by: ann as never,
        script: [
          callAnswer("codemode", {
            code: `return await tools.pi__subagents__tools__spawn(${JSON.stringify({
              name: "helper",
              task: "Say hi.",
              model: { provider: workerProvider, model: "faux-1", thinking: "off" },
            })})`,
          }),
          "Done.",
        ],
        name: "BrowseSubMain",
      },
      context,
    );
    const subSession = (
      await pi.at(ann, projectId, (held, ctx) =>
        held.makeWorkspace(
          { kind: SessionWorkspace.name, name: "With Subagent", input: { model: { provider: mainProvider, model: "faux-1", thinking: "off" } } },
          ctx,
        ),
      )
    ).workspace;
    await pi.as(ann, async (ctx) => {
      const open = await openSession(ctx as Ctx, subSession);
      await withTicks(open.feed, "send")?.submit(
        { parts: ["Spawn helper"], whenBusy: "followUp", requestId: `sub-${Date.now()}` as never },
        ctx,
      );
      const subRow = await untilReady("subagent row", async () => {
        const list = await untilWatch(open.agent.subagents, () => true, ctx);
        return list.rows.find((r) => r.name === "helper");
      });
      const loc = await untilWatch(open.agent.location, (v) => v !== null, ctx);
      assert.ok(loc);
      await withTicks(open.agent, "configure")?.moveLocation(
        { conversation: subRow.conversation, location: { machine: loc.machine, folder: subagentDir } },
        ctx,
      );
      const subChatId = `${subSession}.${subRow.conversation}`;
      const subList = await phoneFetch(`/workspaces/${projectId}/contents/?sessionId=${encodeURIComponent(subChatId)}`);
      assert.equal(subList.status, 200);
      assert.deepEqual(
        ((await subList.json()) as { entries: { name: string }[] }).entries.map((e) => e.name),
        ["subagent-only.txt"],
      );
      const subFile = await phoneFetch(
        `/files/current?origin=session&sessionId=${encodeURIComponent(subChatId)}&path=subagent-only.txt`,
      );
      assert.equal(subFile.status, 200);
      assert.equal(await subFile.text(), "FROM-SUBAGENT-FOLDER");
    });

    // Invalid subagent chat id is 404.
    const badSub = await phoneFetch(`/files/current?origin=session&sessionId=${sessionId}.999&path=moved.txt`);
    assert.equal(badSub.status, 404);

    // No folder yet: Global has no project folder (by both "global" and its UUID), and noFolderSessionId has location=null.
    for (const globalId of ["global", globalWorkspaceId]) {
      const globalRes = await phoneFetch(`/workspaces/${globalId}/contents/`);
      assert.equal(globalRes.status, 404);
      assert.match(((await globalRes.json()) as { error: string }).error, /doesn't have a folder yet/i);
    }

    const noFolderRes = await phoneFetch(`/workspaces/${projectId}/contents/?sessionId=${noFolderSessionId}`);
    assert.equal(noFolderRes.status, 404);
    assert.match(((await noFolderRes.json()) as { error: string }).error, /doesn't have a folder yet/i);

    // Folder gone on disk: plain words.
    const goneRes = await phoneFetch(`/workspaces/${deletedProjectId}/contents/`);
    assert.equal(goneRes.status, 404);
    assert.match(((await goneRes.json()) as { error: string }).error, /no longer on the computer/i);
  });

  it("returns 404 for a person who isn't in the project or session", async () => {
    await pi.as(outsider, async (ctx) => {
      const wsList = await listContents(
        makeRequest("GET", `/workspaces/${projectId}/contents/`, { "*": "" }),
        ctx,
        projectId as WorkspaceId,
        localMachine(),
      );
      assert.equal(wsList.kind, "json");
      assert.equal(wsList.status, 404);

      const wsFile = await currentFile(
        makeRequest("GET", "/files/current", {}, `origin=workspace&workspaceId=${projectId}&path=hello.txt`),
        pi.server.port,
        ctx,
        localMachine(),
      );
      assert.equal(wsFile.kind, "json");
      assert.equal(wsFile.status, 404);

      const sessFile = await currentFile(
        makeRequest("GET", "/files/current", {}, `origin=session&sessionId=${sessionId}&path=moved.txt`),
        pi.server.port,
        ctx,
        localMachine(),
      );
      assert.equal(sessFile.kind, "json");
      assert.equal(sessFile.status, 404);

      const sidecars = await currentFileSidecars(
        makeRequest("GET", "/files/current/sidecars", {}, `origin=workspace&workspaceId=${projectId}&path=clip.mp4`),
        ctx,
        localMachine(),
      );
      assert.equal(sidecars.kind, "json");
      assert.equal(sidecars.status, 404);

      const mediaInfo = await currentFileMediaInfo(
        makeRequest("GET", "/files/current/media-info", {}, `origin=workspace&workspaceId=${projectId}&path=clip.mp4`),
        ctx,
        localMachine(),
      );
      assert.equal(mediaInfo.kind, "json");
      assert.equal(mediaInfo.status, 404);
    });
  });

  it("streams a large file in bounded Range chunks without buffering whole, and stops reading when the phone hangs up", async () => {
    const totalSize = 6 * 1024 * 1024;

    // 1. Read tail Range of 6 MiB file via HTTP — only the asked slice is sent and verified.
    const tailStart = totalSize - 4096;
    const tailRes = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=large.bin`, {
      headers: { Range: `bytes=${tailStart}-${totalSize - 1}` },
    });
    assert.equal(tailRes.status, 206);
    assert.equal(tailRes.headers.get("content-range"), `bytes ${tailStart}-${totalSize - 1}/${totalSize}`);
    const tail = new Uint8Array(await tailRes.arrayBuffer());
    assert.equal(tail.length, 4096);
    for (let i = 0; i < tail.length; i += 1) {
      assert.equal(tail[i], ((tailStart + i) % (64 * 1024)) % 251);
    }

    // 2. Verify streamDownload fetches ONLY the requested chunk size (bounded chunks, never reads whole file).
    let rangeRequests = 0;
    let maxRequestedBytes = 0;
    const upstream = http.createServer((req, res) => {
      rangeRequests += 1;
      const range = /^bytes=(\d+)-(\d+)$/.exec(req.headers.range ?? "");
      assert.ok(range, "streamDownload must send a Range header");
      const start = Number(range[1]);
      const end = Number(range[2]);
      const len = end - start + 1;
      maxRequestedBytes = Math.max(maxRequestedBytes, len);
      res.writeHead(206, {
        "Content-Range": `bytes ${start}-${end}/${totalSize}`,
        "Content-Length": String(len),
      });
      res.end(Buffer.alloc(len, 0x42));
    });
    await new Promise<void>((resolve) => upstream.listen(0, "127.0.0.1", resolve));
    const upstreamPort = (upstream.address() as AddressInfo).port;
    try {
      const streamed = streamDownload({ url: "/file", size: totalSize, mime: "application/octet-stream", port: upstreamPort });
      assert.equal(streamed.kind, "bytes");
      const firstChunk = await streamed.read(0, 64 * 1024, context as Ctx);
      const midChunk = await streamed.read(3 * 1024 * 1024, 64 * 1024, context as Ctx);
      assert.equal(firstChunk.byteLength, 64 * 1024);
      assert.equal(midChunk.byteLength, 64 * 1024);
      assert.equal(rangeRequests, 2);
      assert.equal(maxRequestedBytes, 64 * 1024);
    } finally {
      await new Promise<void>((resolve) => upstream.close(() => resolve()));
    }

    // 3. Phone hangs up mid-stream on the real 6 MiB file: socket destroyed after first chunk, server stops cleanly.
    const receivedBeforeHangup = await new Promise<number>((resolve, reject) => {
      const req = http.request(
        {
          host: "127.0.0.1",
          port: pi.server.port,
          path: `${BASE}/files/current?origin=workspace&workspaceId=${projectId}&path=large.bin`,
          method: "GET",
          headers: { authorization: `Bearer ${phoneToken}` },
        },
        (res) => {
          assert.equal(res.statusCode, 200);
          let bytes = 0;
          res.on("data", (chunk: Buffer) => {
            bytes += chunk.byteLength;
            req.destroy();
            resolve(bytes);
          });
          res.on("error", () => resolve(bytes));
        },
      );
      req.on("error", (err) => {
        if ((err as NodeJS.ErrnoException).code === "ECONNRESET") return;
        reject(err);
      });
      req.end();
    });
    assert.ok(receivedBeforeHangup > 0 && receivedBeforeHangup < totalSize, `expected partial read before hangup, got ${receivedBeforeHangup}`);
    await wait(100);

    // 4. Verify aborting mid-chunk in streamDownload cancels upstream immediately.
    let upstreamClosed = false;
    const slowUpstream = http.createServer((req, res) => {
      res.writeHead(206, { "Content-Range": `bytes 0-65535/${totalSize}`, "Content-Length": "65536" });
      res.write(Buffer.alloc(1024, 1));
      req.on("close", () => {
        upstreamClosed = true;
      });
    });
    await new Promise<void>((resolve) => slowUpstream.listen(0, "127.0.0.1", resolve));
    const slowPort = (slowUpstream.address() as AddressInfo).port;
    try {
      const streamed = streamDownload({ url: "/slow", size: totalSize, mime: "application/octet-stream", port: slowPort });
      assert.equal(streamed.kind, "bytes");
      const abort = new AbortController();
      setTimeout(() => abort.abort(new Error("phone hung up")), 30);
      await assert.rejects(
        () => streamed.read(0, 65536, { abortSignal: abort.signal } as unknown as Ctx),
        /phone hung up|AbortError/,
      );
      await untilReady("upstream cancelled on phone hangup", () => upstreamClosed);
    } finally {
      slowUpstream.closeAllConnections();
      await new Promise<void>((resolve) => slowUpstream.close(() => resolve()));
    }

    // 5. Verify attachmentContent also uses Range streaming (206 Partial Content on uploaded file mention).
    const uploadBytes = Buffer.from(Array.from({ length: 1024 }, (_, i) => (i * 7) & 0xff));
    const annSignIn = await pi.as(ann, async (ctx) => {
      const signIns = await ctx.get(SignIns, {});
      try {
        return (await signIns.issue({ person: ann.person, name: ann.name, provider: "oppi.mobile", subject: "att-test", label: "Att", kind: "device" }, ctx)).signIn;
      } finally {
        signIns.release();
      }
    });
    const attEntryId = await pi.as({ ...ann, signIn: annSignIn } as PagePerson, async (ctx) => {
      const open = await openSession(ctx as Ctx, sessionId);
      const loc = await untilWatch(open.agent.location, (v) => v !== null, ctx);
      assert.ok(loc);
      const files = await ctx.get(Files, { workspace: sessionId as WorkspaceId, machine: loc.machine });
      const slot = await files.attach({ name: "clip.bin" }, ctx);
      files.release();
      const landed = await fetch(new URL(slot.url, `http://127.0.0.1:${pi.server.port}`), { method: "PUT", body: uploadBytes });
      assert.equal(landed.ok, true);
      await withTicks(open.feed, "send")?.submit(
        {
          parts: ["See file ", { kind: "mention", type: "pi.files.file" as never, subject: { machine: loc.machine, path: slot.path }, label: "clip.bin" }],
          whenBusy: "followUp",
          requestId: `att-${Date.now()}` as never,
        },
        ctx,
      );
      const page = await withTicks(open.feed, "read")!.entries({ order: "descending", limit: 5 }, ctx);
      const found = page.items.find((e) => (e as { kind?: string }).kind === "pi.harness.input") as { id: number } | undefined;
      assert.ok(found);
      return found.id;
    });
    const attRange = await phoneFetch(`/sessions/${sessionId}/attachments/m${attEntryId}-0`, {
      headers: { Range: "bytes=10-29" },
    });
    assert.equal(attRange.status, 206);
    assert.equal(attRange.headers.get("content-range"), "bytes 10-29/1024");
    const attSlice = new Uint8Array(await attRange.arrayBuffer());
    assert.deepEqual([...attSlice], [...uploadBytes.subarray(10, 30)]);
  });

  it("allows scratch and uploads in Pi Roam's data folder (default and custom) while refusing pis, state, vault keys, and .env", async () => {
    // 1. Real session without a project starts in Pi Roam's scratch/<session id> folder.
    const scratchSession = (
      await pi.at(ann, GLOBAL, (held, ctx) =>
        held.makeWorkspace({ kind: SessionWorkspace.name, name: "Scratch Chat", input: {} }, ctx),
      )
    ).workspace;
    const scratchAgent = await openAgent(ann, scratchSession);
    const scratchFolder = await pi.as(ann, async (ctx) => {
      const agent = await ctx.get(AgentKind.contract, { workspace: scratchSession as WorkspaceId, thing: scratchAgent });
      try {
        const loc = await untilWatch(agent.location, (v) => v !== null, ctx);
        assert.ok(loc);
        return loc.folder;
      } finally {
        agent.release();
      }
    });
    writeFileSync(join(scratchFolder, "scratch-note.txt"), "SCRATCH-OK");
    writeFileSync(join(scratchFolder, ".env"), "SCRATCH-ENV-SECRET");

    const scratchList = await phoneFetch(`/workspaces/global/contents/?sessionId=${scratchSession}`);
    assert.equal(scratchList.status, 200, `scratch session listing must succeed, got ${scratchList.status}`);
    assert.deepEqual(
      ((await scratchList.json()) as { entries: { name: string }[] }).entries.map((e) => e.name),
      ["scratch-note.txt"],
    );
    const scratchFile = await phoneFetch(`/files/current?origin=session&sessionId=${scratchSession}&path=scratch-note.txt`);
    assert.equal(scratchFile.status, 200);
    assert.equal(await scratchFile.text(), "SCRATCH-OK");
    const scratchEnv = await phoneFetch(`/files/current?origin=session&sessionId=${scratchSession}&path=.env`);
    assert.equal(scratchEnv.status, 403);

    // 2. Project rooted at Pi Roam's default data folder (and ancestor ~) shows only scratch and uploads.
    const defaultDataDir = dirname(dirname(scratchFolder));
    mkdirSync(join(defaultDataDir, "uploads", "u1"), { recursive: true });
    mkdirSync(join(defaultDataDir, "env"), { recursive: true });
    mkdirSync(join(defaultDataDir, "tools"), { recursive: true });
    mkdirSync(join(defaultDataDir, "runtime"), { recursive: true });
    mkdirSync(join(defaultDataDir, "backups"), { recursive: true });
    mkdirSync(join(defaultDataDir, "install"), { recursive: true });
    writeFileSync(join(defaultDataDir, "uploads", "u1", "pic.txt"), "UPLOAD-OK");
    writeFileSync(join(defaultDataDir, "uploads", "u1", "secret.key"), "UPLOAD-KEY");
    writeFileSync(join(defaultDataDir, "env", "creds.json"), "ENV-SECRET");
    writeFileSync(join(defaultDataDir, "tools", "pi-env"), "TOOL-BIN");
    writeFileSync(join(defaultDataDir, "runtime", "db"), "RUNTIME-SECRET");
    writeFileSync(join(defaultDataDir, "backups", "snap"), "BACKUP-SECRET");
    writeFileSync(join(defaultDataDir, "install", "node"), "INSTALL-BIN");

    const dataDirProject = (
      await pi.at(ann, GLOBAL, (held, ctx) =>
        held.makeWorkspace({ kind: Project.name, name: "RoamDataDir", input: { folder: defaultDataDir } }, ctx),
      )
    ).workspace;
    const dataRootList = await phoneFetch(`/workspaces/${dataDirProject}/contents/`);
    assert.equal(dataRootList.status, 200, `data folder root listing must succeed, got ${dataRootList.status}`);
    assert.deepEqual(
      ((await dataRootList.json()) as { entries: { name: string }[] }).entries.map((e) => e.name),
      ["scratch", "uploads"],
    );
    const uploadOk = await phoneFetch(`/files/current?origin=workspace&workspaceId=${dataDirProject}&path=uploads/u1/pic.txt`);
    assert.equal(uploadOk.status, 200);
    assert.equal(await uploadOk.text(), "UPLOAD-OK");
    for (const blocked of [
      "pis/default/oppi.mobile/devices.json",
      "env/creds.json",
      "tools/pi-env",
      "runtime/db",
      "backups/snap",
      "install/node",
      "uploads/u1/secret.key",
    ]) {
      const res = await phoneFetch(`/files/current?origin=workspace&workspaceId=${dataDirProject}&path=${encodeURIComponent(blocked)}`);
      assert.equal(res.status, 403, `data folder must refuse ${blocked}, got ${res.status}`);
    }

    // Ancestor (homeProjectId) also shows only scratch and uploads inside Pi Roam's data folder.
    const relFromHome = defaultDataDir.slice(realpathSync(pi.server.home).length + 1);
    const ancestorList = await phoneFetch(
      `/workspaces/${homeProjectId}/contents/${relFromHome.split("/").map(encodeURIComponent).join("/")}/`,
    );
    assert.equal(ancestorList.status, 200);
    assert.deepEqual(
      ((await ancestorList.json()) as { entries: { name: string }[] }).entries.map((e) => e.name),
      ["scratch", "uploads"],
    );

    // 3. Custom data folder (ServerRuntime.dataDir) exempts scratch and uploads while refusing its secrets & sibling vault key.
    const customScratch = join(pi.server.dataDir, "scratch", "c1");
    const customUploads = join(pi.server.dataDir, "uploads", "c1");
    mkdirSync(customScratch, { recursive: true });
    mkdirSync(customUploads, { recursive: true });
    writeFileSync(join(customScratch, "ok.txt"), "CUSTOM-SCRATCH-OK");
    writeFileSync(join(customScratch, ".env"), "CUSTOM-SCRATCH-ENV");
    writeFileSync(join(customUploads, "pic.txt"), "CUSTOM-UPLOAD-OK");
    try {
      const customProject = (
        await pi.at(ann, GLOBAL, (held, ctx) =>
          held.makeWorkspace({ kind: Project.name, name: "CustomRoamData", input: { folder: pi.server.dataDir } }, ctx),
        )
      ).workspace;
      const customList = await phoneFetch(`/workspaces/${customProject}/contents/`);
      assert.equal(customList.status, 200, `custom data dir listing must succeed, got ${customList.status}`);
      assert.deepEqual(
        ((await customList.json()) as { entries: { name: string }[] }).entries.map((e) => e.name),
        ["scratch", "uploads"],
      );
      const customScratchOk = await phoneFetch(
        `/files/current?origin=workspace&workspaceId=${customProject}&path=scratch/c1/ok.txt`,
      );
      assert.equal(customScratchOk.status, 200);
      assert.equal(await customScratchOk.text(), "CUSTOM-SCRATCH-OK");
      const customUploadOk = await phoneFetch(
        `/files/current?origin=workspace&workspaceId=${customProject}&path=uploads/c1/pic.txt`,
      );
      assert.equal(customUploadOk.status, 200);
      assert.equal(await customUploadOk.text(), "CUSTOM-UPLOAD-OK");
      for (const blocked of ["scratch/c1/.env", "oppi.mobile/devices.json", "oppi.mobile.json"]) {
        const res = await phoneFetch(
          `/files/current?origin=workspace&workspaceId=${customProject}&path=${encodeURIComponent(blocked)}`,
        );
        assert.equal(res.status, 403, `custom data dir must refuse ${blocked}, got ${res.status}`);
      }
      // Sibling vault key beside custom dataDir stays refused via ancestor (rootProjectId).
      const dataVaultRel = join(
        dirname(realpathSync(pi.server.dataDir)),
        `.${basename(pi.server.dataDir)}.secrets-key-test`,
        "key",
      ).replace(/^\/+/, "");
      const vaultRes = await phoneFetch(
        `/files/current?origin=workspace&workspaceId=${rootProjectId}&path=${encodeURIComponent(dataVaultRel)}`,
      );
      assert.equal(vaultRes.status, 403);
    } finally {
      rmSync(join(pi.server.dataDir, "scratch"), { recursive: true, force: true });
      rmSync(join(pi.server.dataDir, "uploads"), { recursive: true, force: true });
    }
  });

  it("protects a moved Pi data folder reported through Files.home.scratch (such as Windows %LOCALAPPDATA%\\Pi)", async () => {
    const movedDataDir = join(scratchDir, "moved-localappdata-pi");
    mkdirSync(join(movedDataDir, "pis", "work", "oppi.mobile"), { recursive: true });
    mkdirSync(join(movedDataDir, "env"), { recursive: true });
    mkdirSync(join(movedDataDir, "logs", "pis", "work"), { recursive: true });
    mkdirSync(join(movedDataDir, "scratch", "s1"), { recursive: true });
    mkdirSync(join(movedDataDir, "uploads", "s1"), { recursive: true });
    writeFileSync(join(movedDataDir, "pis", "work", "oppi.mobile", "devices.json"), '{"devices":[]}');
    writeFileSync(join(movedDataDir, "env", "credentials.json"), "ENV-SECRET");
    writeFileSync(join(movedDataDir, "logs", "pis", "work", "server.log"), "LOG-SECRET");
    writeFileSync(join(movedDataDir, "scratch", "s1", "ok.txt"), "MOVED-SCRATCH-OK");
    writeFileSync(join(movedDataDir, "scratch", "s1", ".env"), "MOVED-SCRATCH-ENV");
    writeFileSync(join(movedDataDir, "uploads", "s1", "pic.txt"), "MOVED-UPLOAD-OK");

    const movedProject = (
      await pi.at(ann, GLOBAL, (held, ctx) =>
        held.makeWorkspace({ kind: Project.name, name: "MovedLocalAppDataPi", input: { folder: movedDataDir } }, ctx),
      )
    ).workspace;

    // Simulate a remote machine whose Files.home.scratch sits under movedDataDir (outside local.home and local.dataDir).
    const otherMachine = { home: "/Users/other-machine", dataDir: "/Users/other-machine/roam-data", stateDir: "/Users/other-machine/roam-state" };
    const movedRealScratch = join(realpathSync(movedDataDir), "scratch");
    await pi.as(annSignedIn, async (ctx) => {
      const origGet = ctx.get.bind(ctx);
      ctx.get = (async (contract: unknown, params: unknown) => {
        const ref = await (origGet as (c: unknown, p: unknown) => Promise<Record<string, unknown>>)(contract, params);
        if (contract !== Files) return ref;
        const origHome = ref.home as {
          value: { kind: string; home?: string; scratch?: string };
          watch: (c: Ctx) => Promise<{
            value: { kind: string; home?: string; scratch?: string };
            start: (fn: (call: { kind: string; value?: { kind: string; home?: string; scratch?: string } }) => Promise<void>) => void;
            stop: () => Promise<void>;
          }>;
        };
        const patchHome = (v: { kind: string; home?: string; scratch?: string }) =>
          v.kind === "found" ? { ...v, scratch: movedRealScratch } : v;
        const fakeHome = {
          get value() {
            return patchHome(origHome.value);
          },
          watch: async (c: Ctx) => {
            const w = await origHome.watch(c);
            return {
              get value() {
                return patchHome(w.value);
              },
              start: (fn: (call: { kind: string; value?: { kind: string; home?: string; scratch?: string } }) => Promise<void>) =>
                w.start((call) => fn(call.kind === "value" && call.value ? { ...call, value: patchHome(call.value) } : call)),
              stop: () => w.stop(),
            };
          },
        };
        return new Proxy(ref, {
          get(target, prop, receiver) {
            if (prop === "home") return fakeHome;
            const value = Reflect.get(target, prop, receiver);
            return typeof value === "function" ? value.bind(target) : value;
          },
        });
      }) as Ctx["get"];
      try {
        const listRes = await listContents(
          makeRequest("GET", `/workspaces/${movedProject}/contents/`, { "*": "" }),
          ctx,
          movedProject as WorkspaceId,
          otherMachine,
        );
        assert.equal(listRes.kind, "json");
        assert.equal(listRes.status, 200);
        assert.deepEqual(
          ((listRes.value as { entries: { name: string }[] }).entries).map((e) => e.name),
          ["scratch", "uploads"],
        );

        for (const blocked of [
          "pis/work/oppi.mobile/devices.json",
          "env/credentials.json",
          "logs/pis/work/server.log",
          "scratch/s1/.env",
        ]) {
          const res = await currentFile(
            makeRequest("GET", "/files/current", {}, `origin=workspace&workspaceId=${movedProject}&path=${encodeURIComponent(blocked)}`),
            pi.server.port,
            ctx,
            otherMachine,
          );
          assert.equal(res.kind, "json", `moved Pi data dir must refuse ${blocked}`);
          assert.equal(res.status, 403, `moved Pi data dir must return 403 for ${blocked}, got ${res.status}`);
        }

        for (const [safe, expected] of [
          ["scratch/s1/ok.txt", "MOVED-SCRATCH-OK"],
          ["uploads/s1/pic.txt", "MOVED-UPLOAD-OK"],
        ] as const) {
          const res = await currentFile(
            makeRequest("GET", "/files/current", {}, `origin=workspace&workspaceId=${movedProject}&path=${encodeURIComponent(safe)}`),
            pi.server.port,
            ctx,
            otherMachine,
          );
          assert.equal(res.kind, "bytes", `moved Pi data dir must allow ${safe}`);
          assert.equal(Buffer.from(await readBytesResponse(res, ctx)).toString("utf8"), expected);
        }
      } finally {
        ctx.get = origGet as Ctx["get"];
      }
    });
  });

  it("refuses credentials across home, ancestor (/), and another machine while keeping worktrees readable", async () => {
    const homeSecrets = [
      ".config/oppi/config.json",
      ".config/oppi/identity_ed25519",
      ".config/oppi/tokens.json",
      ".pi/agent/models.json",
      ".pi/agent/mcp.json",
      ".pi/agent/auth.json",
      ".config/pi/models.json",
      ".config/pi/mcp.json",
      ".config/pi/server/default/models.json",
      ".config/pi/server/default/mcp.json",
      ".config/pi/server/default/tls.key",
      "Library/Application Support/Pi/pis/default/oppi.mobile/devices.json",
      "Library/Logs/Pi/pis/default/logs/server.log",
      ".local/share/pi/pis/default/server.db",
      ".local/state/pi/pis/default/logs/server.log",
      ".ssh/id_ed25519",
      ".roam-data.secrets-key-deadbeef/key",
    ];
    const homeSafe = [
      ["notes.txt", "HOME-SAFE-NOTE"],
      [".config/oppi/worktrees/wt1/readme.txt", "WORKTREE-OK"],
      [".config/pi/AGENTS.md", "# Safe global instructions\n"],
    ] as const;

    // 1. Project on the home folder: all secrets 403 with plain message, safe files 200.
    for (const secret of homeSecrets) {
      const res = await phoneFetch(`/files/current?origin=workspace&workspaceId=${homeProjectId}&path=${encodeURIComponent(secret)}`);
      assert.equal(res.status, 403, `home project must refuse ${secret}, got ${res.status}`);
      const body = (await res.json()) as { error: string; code?: string };
      assert.equal(body.code, "credential_file");
      assert.equal(body.error, "This file holds credentials, so it isn't shown here.");
    }
    for (const [safe, expected] of homeSafe) {
      const res = await phoneFetch(`/files/current?origin=workspace&workspaceId=${homeProjectId}&path=${encodeURIComponent(safe)}`);
      assert.equal(res.status, 200, `home project must allow ${safe}, got ${res.status}`);
      assert.equal(await res.text(), expected);
    }

    // 2. Project on an ancestor of home (/): secrets under home AND Roam's own dataDir/vault key are 403.
    const homeRel = realpathSync(pi.server.home).replace(/^\/+/, "");
    const dataRel = realpathSync(pi.server.dataDir).replace(/^\/+/, "");
    const dataVaultRel = join(dirname(realpathSync(pi.server.dataDir)), `.${basename(pi.server.dataDir)}.secrets-key-test`, "key").replace(/^\/+/, "");
    for (const secret of [...homeSecrets.map((s) => `${homeRel}/${s}`), `${dataRel}/oppi.mobile/devices.json`, dataVaultRel]) {
      const res = await phoneFetch(`/files/current?origin=workspace&workspaceId=${rootProjectId}&path=${encodeURIComponent(secret)}`);
      assert.equal(res.status, 403, `root project must refuse ${secret}, got ${res.status}`);
    }
    for (const [safe, expected] of homeSafe) {
      const res = await phoneFetch(`/files/current?origin=workspace&workspaceId=${rootProjectId}&path=${encodeURIComponent(`${homeRel}/${safe}`)}`);
      assert.equal(res.status, 200, `root project must allow ${safe}, got ${res.status}`);
      assert.equal(await res.text(), expected);
    }

    // 3. As if on another machine with another home (isLocal === false): default macOS & Linux locations still refused.
    const otherMachine = { home: "/Users/other-machine", dataDir: "/Users/other-machine/roam-data", stateDir: "/Users/other-machine/roam-state" };
    await pi.as(annSignedIn, async (ctx) => {
      for (const secret of homeSecrets) {
        const res = await currentFile(
          makeRequest("GET", "/files/current", {}, `origin=workspace&workspaceId=${homeProjectId}&path=${encodeURIComponent(secret)}`),
          pi.server.port,
          ctx,
          otherMachine,
        );
        assert.equal(res.kind, "json", `remote machine must refuse ${secret}`);
        assert.equal(res.status, 403, `remote machine must return 403 for ${secret}, got ${res.status}`);
      }
      for (const [safe] of homeSafe) {
        const res = await currentFile(
          makeRequest("GET", "/files/current", {}, `origin=workspace&workspaceId=${homeProjectId}&path=${encodeURIComponent(safe)}`),
          pi.server.port,
          ctx,
          otherMachine,
        );
        assert.equal(res.kind, "bytes", `remote machine must allow ${safe}`);
      }
    });
  });

  it("refuses a file swapped for a symlink after check or between pieces", async () => {
    // 1. File swapped right after currentFile returns, before the first piece is read.
    const swapOnce = join(projectDir, "swap-once.txt");
    writeFileSync(swapOnce, "INSIDE-ORIGINAL-18");
    await pi.as(annSignedIn, async (ctx) => {
      const res = await currentFile(
        makeRequest("GET", "/files/current", {}, `origin=workspace&workspaceId=${projectId}&path=swap-once.txt`),
        pi.server.port,
        ctx,
        localMachine(),
      );
      assert.equal(res.kind, "bytes");
      unlinkSync(swapOnce);
      symlinkSync(join(outsideDir, "secret.txt"), swapOnce);
      await assert.rejects(
        () => res.read(0, res.size!, ctx),
        /changed|outside|not found|403|404/i,
        "must reject after file is swapped to an outside symlink",
      );
    });
    rmSync(swapOnce, { force: true });

    // 2. File swapped between piece 1 and piece 2 of a 512 KiB file.
    const swapMulti = join(projectDir, "swap-multi.bin");
    const outsideMulti = join(outsideDir, "outside-multi.bin");
    writeFileSync(swapMulti, Buffer.alloc(512 * 1024, 0x41));
    writeFileSync(outsideMulti, Buffer.alloc(512 * 1024, 0x58));
    await pi.as(annSignedIn, async (ctx) => {
      const res = await currentFile(
        makeRequest("GET", "/files/current", {}, `origin=workspace&workspaceId=${projectId}&path=swap-multi.bin`),
        pi.server.port,
        ctx,
        localMachine(),
      );
      assert.equal(res.kind, "bytes");
      const piece1 = await res.read(0, 256 * 1024, ctx);
      assert.equal(piece1[0], 0x41);
      unlinkSync(swapMulti);
      symlinkSync(outsideMulti, swapMulti);
      await assert.rejects(
        () => res.read(256 * 1024, 256 * 1024, ctx),
        /changed|outside|not found|403|404/i,
        "must reject piece 2 after file is swapped between pieces",
      );
    });
    rmSync(swapMulti, { force: true });
    rmSync(outsideMulti, { force: true });
  });

  it("refuses a folder swapped for an outside symlink mid-listing", async () => {
    const swapDir = join(projectDir, "swap-dir");
    mkdirSync(swapDir, { recursive: true });
    writeFileSync(join(swapDir, "inside.txt"), "INSIDE");
    await pi.as(annSignedIn, async (ctx) => {
      let swapped = false;
      const origGet = ctx.get.bind(ctx);
      ctx.get = ((contract: unknown, params: unknown) => {
        if (!swapped && contract === FolderListing) {
          swapped = true;
          rmSync(swapDir, { recursive: true, force: true });
          symlinkSync(outsideDir, swapDir);
        }
        return (origGet as (c: unknown, p: unknown) => unknown)(contract, params);
      }) as Ctx["get"];
      try {
        const res = await listContents(
          makeRequest("GET", `/workspaces/${projectId}/contents/swap-dir/`, { "*": "swap-dir/" }),
          ctx,
          projectId as WorkspaceId,
          localMachine(),
        );
        assert.equal(swapped, true);
        assert.equal(res.kind, "json");
        assert.equal(res.status, 403, `swapped folder listing must be 403, got ${res.status}: ${JSON.stringify(res.value)}`);
      } finally {
        ctx.get = origGet as Ctx["get"];
      }
    });
    rmSync(swapDir, { recursive: true, force: true });
  });

  it("omits names refused by parseSafeRelativePath (backslash, root A:, root file:) from listings so nothing listed is refused", async () => {
    const created = [
      join(projectDir, "a\\b.txt"),
      join(projectDir, "A:notes.txt"),
      join(projectDir, "file:notes.txt"),
      join(projectDir, "sub", "a\\b.txt"),
      join(projectDir, "sub", "A:notes.txt"),
    ];
    writeFileSync(created[0]!, "BACKSLASH-ROOT");
    writeFileSync(created[1]!, "DRIVE-ROOT");
    writeFileSync(created[2]!, "FILE-SCHEME-ROOT");
    writeFileSync(created[3]!, "BACKSLASH-SUB");
    writeFileSync(created[4]!, "DRIVE-SUB-OK");
    try {
      const rootList = await phoneFetch(`/workspaces/${projectId}/contents/`);
      assert.equal(rootList.status, 200);
      const rootNames = new Set(((await rootList.json()) as { entries: { name: string }[] }).entries.map((e) => e.name));
      for (const refusedName of ["a\\b.txt", "A:notes.txt", "file:notes.txt"]) {
        assert.equal(rootNames.has(refusedName), false, `${refusedName} must not be listed at root`);
        const readRes = await phoneFetch(
          `/files/current?origin=workspace&workspaceId=${projectId}&path=${encodeURIComponent(refusedName)}`,
        );
        assert.equal(readRes.status, 403, `${refusedName} must be refused with 403`);
      }

      const subList = await phoneFetch(`/workspaces/${projectId}/contents/sub/`);
      assert.equal(subList.status, 200);
      const subNames = new Set(((await subList.json()) as { entries: { name: string }[] }).entries.map((e) => e.name));
      assert.equal(subNames.has("a\\b.txt"), false, "sub/a\\b.txt must not be listed");
      assert.equal(subNames.has("A:notes.txt"), true, "sub/A:notes.txt is safe and must be listed");
      const subOk = await phoneFetch(
        `/files/current?origin=workspace&workspaceId=${projectId}&path=${encodeURIComponent("sub/A:notes.txt")}`,
      );
      assert.equal(subOk.status, 200);
      assert.equal(await subOk.text(), "DRIVE-SUB-OK");
    } finally {
      for (const path of created) rmSync(path, { force: true });
    }
  });

  it("opens real listed filenames (~$b.txt, 50%2etxt, 100% done.md, %e9.txt)", async () => {
    const listRes = await phoneFetch(`/workspaces/${projectId}/contents/`);
    assert.equal(listRes.status, 200);
    const listedNames = new Set(((await listRes.json()) as { entries: { name: string }[] }).entries.map((e) => e.name));
    const tricky: readonly [string, string][] = [
      ["~$b.txt", "OFFICE-LOCK-FILE"],
      ["50%2etxt", "PERCENT-2E-FILE"],
      ["100% done.md", "# 100% done\n"],
      ["%e9.txt", "LATIN1-PERCENT-FILE"],
    ];
    for (const [name, expected] of tricky) {
      assert.equal(listedNames.has(name), true, `${name} must be listed`);
      const res = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=${encodeURIComponent(name)}`);
      assert.equal(res.status, 200, `${name} must open with 200, got ${res.status}`);
      assert.equal(await res.text(), expected);
    }
  });

  it("marks truncated=true when a folder hits the listing cap", async () => {
    await pi.as(annSignedIn, async (ctx) => {
      const res = await (listContents as (...args: unknown[]) => Promise<HttpResponse>)(
        makeRequest("GET", `/workspaces/${projectId}/contents/many/`, { "*": "many/" }),
        ctx,
        projectId as WorkspaceId,
        localMachine(),
        200,
      );
      assert.equal(res.kind, "json");
      assert.equal(res.status, 200);
      const body = res.value as { entries: unknown[]; truncated: boolean; next: string | null };
      assert.equal(body.entries.length, 200);
      assert.equal(body.next, null);
      assert.equal(body.truncated, true);
    });
  });

  it("sends code=no_folder on missing-folder 404s and no code on missing files", async () => {
    for (const path of [
      `/workspaces/global/contents/`,
      `/workspaces/${globalWorkspaceId}/contents/`,
      `/workspaces/${projectId}/contents/?sessionId=${noFolderSessionId}`,
      `/workspaces/${deletedProjectId}/contents/`,
      `/files/current?origin=workspace&workspaceId=global&path=a.txt`,
      `/files/current?origin=session&sessionId=${noFolderSessionId}&path=a.txt`,
    ]) {
      const res = await phoneFetch(path);
      assert.equal(res.status, 404, `expected 404 for ${path}`);
      const body = (await res.json()) as { error: string; code?: string };
      assert.equal(body.code, "no_folder", `expected code=no_folder for ${path}, got ${JSON.stringify(body)}`);
    }
    const missingFile = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=does-not-exist.txt`);
    assert.equal(missingFile.status, 404);
    assert.equal(((await missingFile.json()) as { code?: string }).code, undefined);
  });

  it("uses plain error words on credential refusals and unknown Roam errors", async () => {
    const envRes = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=.env`);
    assert.equal(envRes.status, 403);
    assert.deepEqual(await envRes.json(), {
      error: "This file holds credentials, so it isn't shown here.",
      code: "credential_file",
    });

    await pi.as(annSignedIn, async (ctx) => {
      const origGet = ctx.get.bind(ctx);
      ctx.get = (() => Promise.reject(new Error("INTERNAL_DB_FAILURE: /private/stack/trace"))) as Ctx["get"];
      try {
        const res = await listContents(
          makeRequest("GET", `/workspaces/${projectId}/contents/`, { "*": "" }),
          ctx,
          projectId as WorkspaceId,
          localMachine(),
        );
        assert.equal(res.kind, "json");
        assert.equal(res.status, 503);
        const body = res.value as { error: string };
        assert.doesNotMatch(body.error, /INTERNAL_DB_FAILURE|\/private\/stack/);
      } finally {
        ctx.get = origGet as Ctx["get"];
      }
    });
  });

  it("sends sandbox CSP, nosniff, and inline disposition without filename for HTML and SVG over real HTTP", async () => {
    for (const [name, expectedType] of [
      ["page.html", /^text\/html/],
      ["icon.svg", /^image\/svg\+xml/],
    ] as const) {
      const res = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=${encodeURIComponent(name)}`);
      assert.equal(res.status, 200, `${name} must return 200`);
      assert.match(res.headers.get("content-type") ?? "", expectedType);
      assert.match(res.headers.get("content-security-policy") ?? "", /\bsandbox\b/);
      assert.equal(res.headers.get("x-content-type-options"), "nosniff");
      assert.equal(res.headers.get("content-disposition"), "inline");

      const unauth = await phoneFetch(
        `/files/current?origin=workspace&workspaceId=${projectId}&path=${encodeURIComponent(name)}`,
        { headers: { cookie: "pi_roam_session=fake" } },
        "",
      );
      assert.equal(unauth.status, 401);
    }
  });

  it("queues parallel file-read pieces (30 at once succeed with <=8 in flight, 8 stalled downloads don't block a 9th, aborted waiters block nobody)", async () => {
    // 1. 30 small files at once over real HTTP all succeed with 200 (no 429).
    const thirty = await Promise.all(
      Array.from({ length: 30 }, async (_, i) => {
        const name = `many/file-${String(i).padStart(3, "0")}.txt`;
        const res = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=${encodeURIComponent(name)}`);
        return { i, status: res.status, text: await res.text() };
      }),
    );
    for (const { i, status, text } of thirty) {
      assert.equal(status, 200, `concurrent file #${i} must succeed, got ${status}`);
      assert.equal(text, `n=${i}`);
    }

    // 2. 30 concurrent piece reads through streamDownload + FileReadLimiter(8) all succeed with at most 8 pieces in flight.
    let inFlight = 0;
    let maxInFlight = 0;
    const meteredUpstream = http.createServer((req, res) => {
      inFlight += 1;
      maxInFlight = Math.max(maxInFlight, inFlight);
      const id = Number(new URL(req.url ?? "/", "http://127.0.0.1").searchParams.get("i") ?? "0");
      setTimeout(() => {
        const payload = Buffer.from(`piece-${id}`);
        res.writeHead(206, {
          "Content-Range": `bytes 0-${payload.length - 1}/${payload.length}`,
          "Content-Length": String(payload.length),
        });
        res.end(payload, () => {
          inFlight -= 1;
        });
      }, 15);
    });
    await new Promise<void>((resolve) => meteredUpstream.listen(0, "127.0.0.1", resolve));
    const meteredPort = (meteredUpstream.address() as AddressInfo).port;
    try {
      const limiter = new FileReadLimiter(MAX_PARALLEL_FILE_READS);
      const results = await Promise.all(
        Array.from({ length: 30 }, async (_, i) => {
          const payloadLen = Buffer.byteLength(`piece-${i}`);
          const streamed = streamDownload({
            url: `/item?i=${i}`,
            size: payloadLen,
            mime: "text/plain",
            port: meteredPort,
            acquireSlot: (signal) => limiter.acquire("phone-1", signal),
          });
          assert.equal(streamed.kind, "bytes");
          const bytes = await streamed.read(0, payloadLen, context as Ctx);
          return Buffer.from(bytes).toString("utf8");
        }),
      );
      assert.deepEqual(
        results,
        Array.from({ length: 30 }, (_, i) => `piece-${i}`),
      );
      assert.ok(maxInFlight > 1 && maxInFlight <= MAX_PARALLEL_FILE_READS, `expected 1 < maxInFlight <= ${MAX_PARALLEL_FILE_READS}, got ${maxInFlight}`);
    } finally {
      await new Promise<void>((resolve) => meteredUpstream.close(() => resolve()));
    }

    // 3. 8 stalled downloads do not block a 9th file.
    const cap = MAX_PARALLEL_FILE_READS;
    const held: { req: http.ClientRequest; res: http.IncomingMessage }[] = [];
    try {
      for (let i = 0; i < cap; i += 1) {
        const opened = await new Promise<{ req: http.ClientRequest; res: http.IncomingMessage }>((resolve, reject) => {
          const req = http.request(
            {
              host: "127.0.0.1",
              port: pi.server.port,
              path: `${BASE}/files/current?origin=workspace&workspaceId=${projectId}&path=large.bin`,
              method: "GET",
              headers: { authorization: `Bearer ${phoneToken}` },
            },
            (res) => {
              res.pause();
              resolve({ req, res });
            },
          );
          req.on("error", reject);
          req.end();
        });
        assert.equal(opened.res.statusCode, 200, `stalled read #${i + 1} must open`);
        held.push(opened);
      }

      const ninth = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=hello.txt`);
      assert.equal(ninth.status, 200, `9th file must succeed while 8 downloads are stalled, got ${ninth.status}`);
      assert.equal(await ninth.text(), "Hello Pi Roam!\nSecond line.\n");
    } finally {
      for (const { req, res } of held) {
        res.destroy();
        req.destroy();
      }
    }

    // 4. Waiters queue in FIFO order; an aborted waiter leaves the queue, frees nothing twice, and blocks nobody.
    const qLimiter = new FileReadLimiter(2);
    const release1 = await qLimiter.acquire("p");
    const release2 = await qLimiter.acquire("p");
    const granted: string[] = [];

    const w1 = qLimiter.acquire("p").then((rel) => {
      granted.push("w1");
      return rel;
    });
    const ac2 = new AbortController();
    const w2 = qLimiter.acquire("p", ac2.signal).then((rel) => {
      granted.push("w2");
      return rel;
    });
    const w3 = qLimiter.acquire("p").then((rel) => {
      granted.push("w3");
      return rel;
    });

    ac2.abort(new Error("waiter cancelled"));
    await assert.rejects(() => w2, /waiter cancelled/);

    // Calling release1 twice must still free only one slot (w1 granted, w3 still waiting).
    release1();
    release1();
    const relW1 = await w1;
    await wait(10);
    assert.deepEqual(granted, ["w1"]);

    // Releasing slot 2 immediately grants w3 (w2 neither freed an extra slot nor blocked w3).
    release2();
    const relW3 = await w3;
    assert.deepEqual(granted, ["w1", "w3"]);

    // Release w1 and w3 (including duplicate call) and confirm both slots are cleanly reusable.
    relW1();
    relW1();
    relW3();
    const again1 = await qLimiter.acquire("p");
    const again2 = await qLimiter.acquire("p");
    let thirdGranted = false;
    const ac3 = new AbortController();
    const third = qLimiter.acquire("p", ac3.signal).then((rel) => {
      thirdGranted = true;
      return rel;
    });
    await wait(10);
    assert.equal(thirdGranted, false, "limiter must still enforce limit=2 after abort and duplicate releases");
    ac3.abort(new Error("stop third"));
    await assert.rejects(() => third, /stop third/);
    again1();
    again2();
  });

  it("stops reading a real Roam file on hang-up and cuts off an in-flight download on sign-in revocation", async () => {
    const totalSize = 6 * 1024 * 1024;

    // 1. Real Roam download via currentFile: aborting after piece 1 stops reading (1 piece, never all 24).
    const abort = new AbortController();
    await pi.server.host
      .root(
        async (ctx) => {
          const res = await currentFile(
            makeRequest("GET", "/files/current", {}, `origin=workspace&workspaceId=${projectId}&path=large.bin`),
            pi.server.port,
            ctx,
            localMachine(),
          );
          assert.equal(res.kind, "bytes");
          const first = await res.read(0, 256 * 1024, ctx);
          assert.equal(first.byteLength, 256 * 1024);
          abort.abort(new Error("phone hung up"));
          await assert.rejects(() => res.read(256 * 1024, 256 * 1024, ctx), /phone hung up|abort|released/i);
        },
        withAbortSignal(abort.signal, context),
        { principal: annSignedIn },
      )
      .catch((error) => {
        if (!abort.signal.aborted) throw error;
      });

    // 2. Revocation mid-download over real HTTP cuts off an already-running 6 MiB transfer AND refuses new requests.
    const okBefore = await phoneFetch(`/workspaces/${projectId}/contents/`);
    assert.equal(okBefore.status, 200);

    expectedResponseFailures += 1;
    const midStream = await new Promise<{ req: http.ClientRequest; res: http.IncomingMessage; firstBytes: number }>((resolve, reject) => {
      const req = http.request(
        {
          host: "127.0.0.1",
          port: pi.server.port,
          path: `${BASE}/files/current?origin=workspace&workspaceId=${projectId}&path=large.bin`,
          method: "GET",
          headers: { authorization: `Bearer ${phoneToken}` },
        },
        (res) => {
          assert.equal(res.statusCode, 200);
          res.once("data", (chunk: Buffer) => {
            res.pause();
            resolve({ req, res, firstBytes: chunk.byteLength });
          });
        },
      );
      req.on("error", reject);
      req.end();
    });
    assert.ok(midStream.firstBytes > 0 && midStream.firstBytes < totalSize);

    // Revoke the phone's Roam sign-in while the download is paused mid-stream.
    await pi.as(ann, async (ctx) => {
      const signIns = await ctx.get(SignIns, {});
      const { items } = await signIns.rows.ofProvider.page({ provider: "oppi.mobile" }, 50, ctx);
      assert.ok(items.length > 0);
      for (const item of items) {
        await signIns.revoke({ person: ann.person, signIn: item.signIn }, ctx);
      }
      signIns.release();
    });

    // Resume the in-flight download: subsequent pieces must fail so the full 6 MiB is never delivered.
    const totalReceived = await new Promise<number>((resolve) => {
      let received = midStream.firstBytes;
      let settled = false;
      const done = () => {
        if (settled) return;
        settled = true;
        resolve(received);
      };
      midStream.res.on("data", (chunk: Buffer) => {
        received += chunk.byteLength;
      });
      midStream.res.on("error", done);
      midStream.res.on("aborted", done);
      midStream.res.on("close", done);
      midStream.res.on("end", done);
      midStream.req.on("error", done);
      midStream.res.resume();
    });
    assert.ok(
      totalReceived < totalSize,
      `revoked download must terminate short of ${totalSize}, received ${totalReceived}`,
    );

    const listAfter = await phoneFetch(`/workspaces/${projectId}/contents/`);
    assert.equal(listAfter.status, 401);
    const fileAfter = await phoneFetch(`/files/current?origin=workspace&workspaceId=${projectId}&path=hello.txt`);
    assert.equal(fileAfter.status, 401);
  });
});
