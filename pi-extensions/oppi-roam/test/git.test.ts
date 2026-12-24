// Git for the phone, read over HTTP as a paired phone does, on made-up repositories. A stand-in `git` before the real one
// notes what is run and can be made slow.

import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { appendFileSync, chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { createServer, type AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import { BACKGROUND_CONTEXT as context, type Ctx, idOf, PI_WORKSPACE, ThingsList, until, type WorkspaceId, withTicks } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { type HttpRequest, type HttpResponse, ServerCommands, ServerRuntime, Things } from "@earendil-works/pi-roam/v1/server";
import { MachineConnections } from "@earendil-works/pi-roam/v1/server/environments";
import { SignIns } from "@earendil-works/pi-roam/v1/server/sign-in";
import { AgentKind, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { owner, type PagePerson, person, TEST_MODEL_PROVIDER } from "@earendil-works/pi-roam/v1/testing";
import { getCommitDetail, getCommitGraph, getGitStatus, type JsonRecord, type RemoteGit } from "../core/oppi.js";
import { gitFor } from "../phone/git.ts";
import { placesNow } from "../phone/places.ts";
import { BASE } from "../plugin.ts";
import { GLOBAL, type Roam, roam } from "./roam.ts";

const REAL_GIT = execFileSync("/bin/sh", ["-c", "command -v git"], { encoding: "utf8" }).trim();
/** The temporary folder of all this file runs, so that no other run's reads show in it. */
// A short name: Pi Roam makes a socket in here, whose whole path macOS limits to 103 characters.
const dir = realpathSync(mkdtempSync(join(tmpdir(), "og-")));
process.env.TMPDIR = dir;
const slow = join(dir, "slow");
const ran = join(dir, "ran");
/** `git` as the owner types it, with nothing of the plugin's own. */
const git = (cwd: string, ...args: string[]) =>
  execFileSync(REAL_GIT, ["-c", "user.name=Ann", "-c", "user.email=ann@example.test", "-c", "commit.gpgSign=false", "-c", "protocol.file.allow=always", ...args], { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
const put = (folder: string, name: string, text: string | Buffer) => {
  mkdirSync(join(folder, name, ".."), { recursive: true });
  writeFileSync(join(folder, name), text);
};
const commit = (folder: string, message: string) => {
  git(folder, "add", "-A");
  git(folder, "commit", "-qm", message);
  return git(folder, "rev-parse", "HEAD");
};
/** The folders of reads that go on, or were left behind. */
const readsOpen = () => readdirSync(dir).filter((name) => name.startsWith("oppi-git."));
/** One of days ago, as a crash leaves it, and one that may still be read. */
const stale = join(dir, "oppi-git.stale");
const fresh = join(dir, "oppi-git.fresh");
for (const each of [stale, fresh]) mkdirSync(each);
utimesSync(stale, new Date(), new Date(Date.now() - 3 * 24 * 60 * 60_000));
const earlier = new Set(readsOpen());
const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const PNG = (n: number) => Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, n, 0xff, 0xfe, 0xc3, 0x28]);

let pi: Roam;
let ann: PagePerson;
let token = "";
const project = join(dir, "garden");
const worktree = join(dir, "garden-beans");
let first = "";
let renamed = "";
let picture = "";
let place = "";
let chat = "";

const fetchPhone = (path: string, init: RequestInit = {}, bearer = token) =>
  fetch(`http://127.0.0.1:${pi.server.port}${BASE}${path}`, { ...init, headers: { authorization: `Bearer ${bearer}`, ...(init.headers as object) } });
const get = async (path: string, bearer = token): Promise<{ status: number; body: any }> => {
  const answer = await fetchPhone(path, {}, bearer);
  return { status: answer.status, body: await answer.json() };
};
const of = (id: string, path: string) => `/workspaces/${id}/git/${path}`;

async function pair(): Promise<{ token: string; device: string }> {
  const command = (await pi.server.host.registry(ServerCommands, context)).value.get("oppi-pair");
  let invite: string | undefined;
  for (const end = Date.now() + 20_000; invite === undefined && Date.now() < end; await wait(20))
    invite = ((await command?.run(context).catch(() => undefined)) as { url: string } | undefined)?.url;
  const envelope = JSON.parse(Buffer.from(new URL(invite!).searchParams.get("invite") ?? "", "base64url").toString());
  const { pairingToken } = JSON.parse(Buffer.from(envelope.signedPayload, "base64url").toString());
  const { kty, crv, x, y } = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ format: "jwk" });
  const answer = await fetchPhone("/pair", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ pairingToken, deviceName: "Phone", devicePublicKey: { kty, crv, x, y } }) });
  const { accessToken, deviceId } = (await answer.json()) as { accessToken: string; deviceId: string };
  return { token: accessToken, device: deviceId };
}

const makeProject = async (name: string, folder: string, under = GLOBAL) =>
  (await pi.at(ann, under, (held, ctx) => held.makeWorkspace({ kind: Project.name, name, input: { folder } }, ctx))).workspace;
/** A session in `where`, working in `folder`; null: in none. */
async function makeChat(where: string, folder?: string | null): Promise<string> {
  const { workspace } = await pi.at(ann, where, (held, ctx) => held.makeWorkspace({ kind: SessionWorkspace.name, name: "Chat", input: {} }, ctx));
  if (folder !== undefined) await moveChat(workspace, folder);
  return workspace;
}
const moveChat = (session: string, folder: string | null) =>
  pi.as(ann, async (ctx) => {
    const things = await ctx.get(ThingsList, { workspace: session as WorkspaceId, kind: AgentKind.name, from: "" });
    const [row] = (await until(things.list, ({ rows }) => rows.length > 0, ctx)).rows;
    const agent = await ctx.get(AgentKind.contract, { workspace: session as WorkspaceId, thing: idOf(AgentKind, row!)! });
    const now = await until(agent.location, (at) => at !== null, ctx);
    await withTicks(agent, "configure")!.moveLocation({ location: folder === null ? null : { machine: now!.machine, folder } }, ctx);
  });

const signedIn = async (who: PagePerson): Promise<PagePerson> => {
  const { signIn } = await pi.as(ann, async (ctx) =>
    (await ctx.get(SignIns, {})).issue({ person: who.person, name: who.name, provider: "test", subject: who.name, label: "Test", kind: "device" }, ctx),
  );
  return { ...who, signIn } as PagePerson;
};
/** Asks the routes themselves, as somebody without a phone. `change`: what this person's Roam answers differently. */
async function ask(who: PagePerson, id: string, path: string, { query = "", params = {}, seconds, change = (ctx: Ctx) => ctx }: { query?: string; params?: object; seconds?: number; change?: (ctx: Ctx) => Ctx } = {}) {
  const machines = await pi.server.host.registry(MachineConnections, context);
  return pi.server.host.root(async (root) => {
    const host = {
      things: await root.get(Things, {}),
      machines: () => machines.value,
      local: () => ({ home: pi.server.home, dataDir: pi.server.dataDir }),
      port: () => pi.server.port,
      signedIn: async () => true,
    };
    const answer = gitFor(host as never, seconds).routes.find(([route]) => route === path)![1];
    const request = { method: "GET", query: new URLSearchParams(query), params: { workspace: id, ...params } } as unknown as HttpRequest;
    const value = (await pi.as(who, (ctx) => answer(request, id as WorkspaceId, change(ctx as Ctx)))) as HttpResponse & { status: number; value: any };
    return { status: value.status, body: value.value };
  }, context);
}

before(async () => {
  const bin = join(dir, "bin");
  put(bin, "git", `#!/bin/sh\nprintf '%s\\n' "$*" >> '${ran}'\nif [ -e '${slow}' ]; then echo $$ >> '${slow}.pids'; while [ -e '${slow}' ]; do sleep 0.05; done; fi\nexec '${REAL_GIT}' "$@"\n`);
  chmodSync(join(bin, "git"), 0o755);
  process.env.PATH = `${bin}:${process.env.PATH}`;

  // A clone that is one commit ahead of where it comes from and one behind, with a merge, a tag and a second branch.
  const origin = join(dir, "origin.git");
  mkdirSync(project);
  git(dir, "init", "-q", "--bare", "-b", "main", origin);
  git(project, "init", "-q", "-b", "main");
  put(project, "beds/north.md", "# North\n\nbeans\npeas\n");
  put(project, "logo.png", PNG(1));
  put(project, ".env", "TOKEN=made-up\nOTHER=made-up\nTHIRD=made-up\n");
  put(project, "query.sql", "select 1;\n-- the old note\n");
  first = commit(project, "Plant the garden\n\nBeans in the north bed.");
  git(project, "tag", "v1");
  git(project, "checkout", "-qb", "seeds");
  put(project, "seeds.txt", "beans\n");
  commit(project, "Order seeds");
  git(project, "checkout", "-q", "main");
  put(project, "logo.png", PNG(2));
  picture = commit(project, "New logo");
  git(project, "merge", "-q", "--no-ff", "-m", "Merge the seeds", "seeds");
  git(project, "remote", "add", "origin", origin);
  put(project, "later.txt", "later\n");
  commit(project, "Only over there");
  git(project, "push", "-qu", "origin", "main");
  git(project, "reset", "-q", "--hard", "HEAD~1");
  git(project, "mv", ".env", "settings.txt");
  renamed = commit(project, "Rename the settings");
  git(project, "worktree", "add", "-q", "-b", "beans", worktree);
  put(worktree, "only-here.txt", "beans\n");
  // Stashed, staged, changed, new, and with names that look like options or need quotes.
  put(project, "beds/north.md", "stash me\n");
  git(project, "stash", "-q");
  put(project, "staged.txt", "one\ntwo\n");
  git(project, "add", "staged.txt");
  put(project, "beds/north.md", "# North\n\nbeans\ncarrots\n");
  put(project, "query.sql", "select 1;\n-- the new note\n");
  put(project, "logo.png", PNG(3));
  put(project, "--output=x", "a\nb\nc");
  put(project, "Bohnenbeet Süd.md", "eins\n");
  git(project, "mv", "seeds.txt", "all the seeds.txt");

  pi = await roam(TEST_MODEL_PROVIDER);
  ann = await owner(pi.server, context);
  const free = createServer().listen(0, "127.0.0.1");
  await new Promise((resolve) => free.once("listening", resolve));
  const { port } = free.address() as AddressInfo;
  await new Promise((resolve) => free.close(resolve));
  writeFileSync(join(pi.server.dataDir, "oppi.mobile.json"), JSON.stringify({ url: "https://pi.example", port }), { mode: 0o600 });
  await (await pi.server.host.registry(ServerRuntime, context)).value.config.check(context);
  place = await makeProject("Garden", project);
  ({ token } = await pair());
});

after(async () => {
  await pi.close();
  rmSync(dir, { recursive: true, force: true });
  assert.deepEqual(pi.errors(), []);
});

/** Oppi's own answer for a folder on this computer. */
const HOST = { kind: "host" } as unknown as RemoteGit;

describe("Git of a project", () => {
  it("is offered only to an app that names the chat it asks for", async () => {
    const { capabilities } = (await get("/server/info")).body;
    assert.equal(capabilities.surfaces.git, false);
    assert.deepEqual(capabilities.sessionGit, { version: 1 });
  });

  it("says what an Oppi server says: branch, ahead and behind, staged, new, stashed, lines", async () => {
    // The project has no session yet.
    const { status, body } = await get(of(place, "status"));
    assert.equal(status, 200);
    assert.deepEqual([body.branch, body.ahead, body.behind, body.stashCount, body.stagedCount, body.untrackedCount], ["main", 1, 1, 1, 2, 2]);
    assert.deepEqual(
      body.files.map((file: JsonRecord) => [file.status, file.path, file.addedLines, file.removedLines]),
      [
        ["R ", "all the seeds.txt", 0, 0],
        [" M", "beds/north.md", 1, 1],
        [" M", "logo.png", null, null],
        [" M", "query.sql", 1, 1],
        ["A ", "staged.txt", 2, 0],
        ["??", "--output=x", 3, 0],
        ["??", "Bohnenbeet Süd.md", 1, 0],
      ],
    );
    assert.deepEqual(body, await getGitStatus(project, HOST));
    assert.deepEqual((await get(of(place, "summary"))).body, { isGitRepo: true, changedCount: 7, ahead: 1, behind: 1 });
    for (const { path } of body.files as { path: string }[]) assert.equal((await get(of(place, `diff?path=${encodeURIComponent(path)}`))).status, 200, path);
  });

  it("draws every branch with its merges, tags and the folders that have one out", async () => {
    const { body } = await get(of(place, "graph?limit=3"));
    const theirs = await getCommitGraph(project, HOST, 0, 3);
    assert.deepEqual({ commits: body.commits, hasMore: body.hasMore }, theirs);
    assert.equal(body.commits.find((each: JsonRecord) => each.message === "Merge the seeds").parents.length, 2);
    assert.deepEqual(body.worktrees.map(({ id, name, branch, isMain }: JsonRecord) => [id, name, branch, isMain]), [["main", "main", "main", true], [worktree, "beans", "beans", false]]);
    const more = (await get(of(place, "graph?offset=3&limit=50"))).body;
    assert.equal(more.hasMore, false);
    assert.equal(more.worktrees, undefined);
    assert.ok(more.commits.some(({ refs }: { refs: JsonRecord[] }) => refs.some(({ kind, name }) => kind === "tag" && name === "v1")));
  });

  it("shows a commit whole, its diffs, and old pictures byte for byte", async () => {
    const detail = (await get(of(place, `commits/${first.slice(0, 7)}`))).body;
    assert.deepEqual(detail, await getCommitDetail(project, HOST, first.slice(0, 7)));
    assert.match(detail.message as string, /Beans in the north bed\./);
    const diff = (await get(of(place, `commits/${first}/diff?path=beds/north.md`))).body;
    assert.deepEqual([diff.addedLines, diff.hunks[0].lines[2].text], [4, "beans"]);
    const { nonText } = (await get(of(place, `commits/${picture}/diff?path=logo.png`))).body;
    assert.deepEqual(nonText, { before: true, after: true });
    for (const [rev, n] of [[`${picture}^`, 1], [picture, 2], ["HEAD", 2]] as const) {
      const blob = await fetchPhone(of(place, `blob?rev=${encodeURIComponent(rev)}&path=logo.png`));
      assert.equal(blob.headers.get("content-type"), "image/png");
      assert.deepEqual(Buffer.from(await blob.arrayBuffer()), PNG(n));
    }
    const part = await fetchPhone(of(place, "blob?rev=HEAD&path=logo.png"), { headers: { range: "bytes=1-3" } });
    assert.deepEqual([part.status, await part.text()], [206, "PNG"]);
    const head = await fetchPhone(of(place, "blob?rev=HEAD&path=logo.png"), { method: "HEAD" });
    assert.deepEqual([head.status, head.headers.get("content-length")], [200, "16"]);
  });

  it("shows a file's uncommitted change with its text now", async () => {
    const { body } = await get(of(place, "diff?path=beds/north.md"));
    assert.equal(body.currentText, "# North\n\nbeans\ncarrots\n");
    assert.deepEqual(body.hunks[0].lines.slice(-2).map(({ kind, text }: JsonRecord) => [kind, text]), [["removed", "peas"], ["added", "carrots"]]);
    assert.deepEqual((await get(of(place, "diff?path=logo.png"))).body.nonText, { before: true, after: true });
    assert.equal((await get(of(place, `diff?path=${encodeURIComponent("--output=x")}`))).body.addedLines, 3);
    assert.equal(existsSync(join(project, "x")), false);
    assert.equal((await get(of(place, "diff?path=gone.txt"))).status, 404);
  });

  it("takes only a commit for a commit and only a path in the folder for a path", async () => {
    for (const path of ["commits/main", "commits/--all", "commits/zzzz", "commits/deadbeef", "blob?rev=--output=y&path=a", "blob?rev=main&path=logo.png", "blob?rev=HEAD~1&path=logo.png"])
      assert.equal((await get(of(place, path))).status, 404, path);
    for (const path of ["../origin.git/config", "/etc/hosts", "beds/../../x", "a\0b"])
      for (const route of ["diff?", "blob?rev=HEAD&", `commits/${first}/diff?`]) assert.equal((await get(of(place, `${route}path=${encodeURIComponent(path)}`))).status, 403, route + path);
    assert.deepEqual((await get(of(place, "status?worktreeId=beans"))).body, { error: "Worktree not found" });
  });
});

describe("Which folder's Git", () => {
  it("is the chat's own folder in a chat, and the project's on its page", async () => {
    chat = await makeChat(place, worktree);
    const own = (await get(of(place, `status?selectedSessionId=${chat}`))).body;
    assert.deepEqual([own.branch, own.files.map(({ path }: JsonRecord) => path)], ["beans", ["only-here.txt"]]);
    assert.equal((await get(of(place, `diff?selectedSessionId=${chat}&path=only-here.txt`))).body.currentText, "beans\n");
    assert.equal((await get(of(place, "status"))).body.branch, "main");
    const { worktrees } = (await get(of(place, `graph?selectedSessionId=${chat}`))).body;
    assert.deepEqual(worktrees.map(({ id, branch }: JsonRecord) => [id, branch]), [[project, "main"], ["main", "beans"]]);
  });

  it("is none for a folder that isn't Git, one inside a repository, and a chat without a folder", async () => {
    const plain = join(dir, "plain");
    mkdirSync(plain);
    const inside = await makeProject("Beds", join(project, "beds"));
    for (const path of [of(await makeProject("Plain", plain), "status"), of(inside, "status"), of(place, `status?selectedSessionId=${await makeChat(place, null)}`), of("global", "status")]) {
      const { status, body } = await get(path);
      assert.deepEqual([status, body.isGitRepo, body.files], [200, false, []], path);
    }
    assert.deepEqual((await get(of(inside, "graph"))).body, { commits: [], hasMore: false });
    assert.deepEqual(await get(of(inside, "diff?path=north.md")), { status: 404, body: { error: "This folder is not a Git repository." } });
    rmSync(plain, { recursive: true });
  });

  it("says that a folder is gone, and that a computer is off", async () => {
    const gone = join(dir, "gone");
    mkdirSync(gone);
    const id = await makeProject("Gone", gone);
    rmSync(gone, { recursive: true });
    assert.match((await get(of(id, "status"))).body.error, /no longer on the computer/);

    // Nothing listens there. Roam moves no session to a computer that is off: this one went off since.
    const input = { address: { host: "127.0.0.1", port: 1, user: "alex" }, hostKeys: ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMadeUpMadeUpMadeUpMadeUpMadeUpMadeUpMade"], signIn: { kind: "system" } };
    const { thing } = await pi.at(ann, PI_WORKSPACE, (held, ctx) => held.makeThing({ kind: "pi.ssh.host", name: "Attic", input }, ctx));
    const location = { machine: thing, folder: "/work" };
    const at = { value: location, watch: async () => ({ value: location, start() {}, stop: async () => ({ kind: "stopped" }), closed: new Promise(() => {}) }) };
    const bound = (target: object, name: string | symbol, instead: Record<string | symbol, unknown>) => {
      const value = name in instead ? instead[name] : Reflect.get(target, name, target);
      return typeof value === "function" ? value.bind(target) : value;
    };
    const change = (ctx: Ctx) =>
      new Proxy(ctx, {
        get: (target, name) =>
          bound(target, name, {
            get: async (type: { name?: string }, ...rest: never[]) => {
              const held = await (ctx.get as (...args: unknown[]) => Promise<object>)(type, ...rest);
              return type.name === AgentKind.name ? new Proxy(held, { get: (agent, each) => bound(agent, each, { location: at }) }) : held;
            },
          }),
      });
    const off = await ask(await signedIn(ann), place, "status", { query: `selectedSessionId=${chat}`, change });
    assert.deepEqual(off, { status: 503, body: { error: "This computer isn't reachable right now." } });
    // And the others go on.
    assert.equal((await get(of(place, "status"))).status, 200);
  });
});

/** Repositories whose own settings change what Git says, each with what it says then of its files. */
const ODD: Readonly<Record<string, { make: (folder: string) => string | void; says: readonly string[] }>> = {
  "Git's tables of branches": {
    make: (folder) => {
      git(folder, "init", "-q", "-b", "main", "--ref-format=reftable");
      put(folder, "a.txt", "a\n");
      commit(folder, "One");
      put(folder, "a.txt", "b\n");
    },
    says: [" M a.txt +1 -1"],
  },
  "a second checkout beside such tables": {
    make: (folder) => {
      git(folder, "init", "-q", "-b", "main", "--ref-format=reftable");
      put(folder, "a.txt", "a\n");
      commit(folder, "One");
      git(folder, "worktree", "add", "-q", "-b", "two", `${folder}-two`);
      put(`${folder}-two`, "b.txt", "b\n");
      commit(`${folder}-two`, "Two");
      put(`${folder}-two`, "a.txt", "two\n");
      return `${folder}-two`;
    },
    says: [" M a.txt +1 -1"],
  },
  "a file outside the chosen folders of a sparse checkout": {
    make: (folder) => {
      git(folder, "init", "-q", "-b", "main");
      put(folder, "kept/a.txt", "a\n");
      put(folder, "left/b.txt", "b\n");
      commit(folder, "One");
      git(folder, "sparse-checkout", "set", "kept");
      put(folder, "left/b.txt", "changed\n");
    },
    says: [" M left/b.txt +1 -1"],
  },
  "files marked as no text, in the tree and in Git's folder": {
    make: (folder) => {
      git(folder, "init", "-q", "-b", "main");
      for (const name of ["a.lock", "b.txt", "c.txt"]) put(folder, name, "one\n");
      put(folder, ".gitattributes", "*.lock -diff\n");
      commit(folder, "One");
      for (const name of ["a.lock", "b.txt", "c.txt"]) put(folder, name, "two\n");
      // No line end: what follows must not run into it.
      writeFileSync(join(folder, ".git/info/attributes"), "b.txt -diff");
    },
    says: [" M a.lock", " M b.txt", " M c.txt +1 -1"],
  },
  // As plain Git and an Oppi server: who sets this sees no new files.
  "new files switched off": {
    make: (folder) => {
      git(folder, "init", "-q", "-b", "main");
      put(folder, "a.txt", "a\n");
      commit(folder, "One");
      put(folder, "a.txt", "b\n");
      put(folder, "new.txt", "new\n");
      git(folder, "config", "status.showUntrackedFiles", "no");
    },
    says: [" M a.txt +1 -1"],
  },
  "all new files by name, and no renames": {
    make: (folder) => {
      git(folder, "init", "-q", "-b", "main");
      put(folder, "a.txt", "one\ntwo\nthree\n");
      commit(folder, "One");
      git(folder, "mv", "a.txt", "b.txt");
      put(folder, "new/c.txt", "c\n");
      git(folder, "config", "status.showUntrackedFiles", "all");
      git(folder, "config", "status.renames", "false");
    },
    says: ["D  a.txt", "A  b.txt +0 -0", "?? new/c.txt +1 -0"],
  },
  "a branch with a sign in its name, one ahead": {
    make: (folder) => {
      git(folder, "init", "-q", "-b", "main");
      put(folder, "a.txt", "a\n");
      commit(folder, "One");
      git(folder, "checkout", "-q", "--track", "-b", 'beds="north"', "main");
      put(folder, "a.txt", "b\n");
      commit(folder, "Two");
    },
    says: [],
  },
  "line ends that aren't stored": {
    make: (folder) => {
      git(folder, "init", "-q", "-b", "main");
      git(folder, "config", "core.autocrlf", "input");
      put(folder, "a.txt", "one\r\ntwo\r\n");
      commit(folder, "One");
      put(folder, "a.txt", "one\r\nTWO\r\n");
    },
    says: [" M a.txt +1 -1"],
  },
  "no branch": {
    make: (folder) => {
      git(folder, "init", "-q", "-b", "main");
      put(folder, "a.txt", "a\n");
      commit(folder, "One");
      git(folder, "checkout", "-q", "--detach");
    },
    says: [],
  },
};

describe("Git with settings of its own", () => {
  for (const [name, { make, says }] of Object.entries(ODD))
    it(`says what plain Git says of ${name}`, async () => {
      const made = mkdtempSync(join(dir, "odd-"));
      const folder = make(made) ?? made;
      const id = await makeProject(name, folder);
      const { body } = await get(of(id, "status"));
      const said = (file: JsonRecord) => `${file.status} ${file.path}${file.addedLines === null ? "" : ` +${file.addedLines} -${file.removedLines}`}`;
      assert.deepEqual(body.files.map(said), says);
      assert.deepEqual(body, await getGitStatus(folder, HOST));
      const { isGitRepo, totalFiles, ahead, behind } = body;
      assert.deepEqual((await get(of(id, "summary"))).body, { isGitRepo, changedCount: totalFiles, ahead, behind });
      const sha = git(folder, "rev-parse", "HEAD");
      assert.deepEqual((await get(of(id, `commits/${sha}`))).body, await getCommitDetail(folder, HOST, sha));
      const { commits } = await getCommitGraph(folder, HOST, 0, 50);
      assert.deepEqual((await get(of(id, "graph"))).body.commits, commits);
    });
});

describe("Whom Git answers", () => {
  it("tells someone who isn't there nothing, and someone who may only read a chat's own repository", async () => {
    const other = await makeProject("Other", mkdtempSync(join(dir, "other-")));
    const mallory = await signedIn(await person(pi.server, { name: "Mallory", in: [other as WorkspaceId], role: "editor" }, context));
    for (const [path, options] of [["status", {}], ["status", { query: `selectedSessionId=${chat}` }], ["diff", { query: "path=query.sql" }], ["commits/:sha", { params: { sha: first } }], ["blob", { query: "rev=HEAD&path=logo.png" }]] as const)
      assert.deepEqual(await ask(mallory, place, path, options), { status: 404, body: { error: "Not found" } }, path);

    const inBeds = await makeChat(place, join(project, "beds"));
    const bob = await signedIn(await person(pi.server, { name: "Bob", in: [chat as WorkspaceId, inBeds as WorkspaceId], role: "viewer" }, context));
    assert.equal((await ask(bob, place, "status", { query: `selectedSessionId=${chat}` })).body.branch, "beans");
    // Where else the repository is checked out is not his to know.
    const { worktrees } = (await ask(bob, place, "graph", { query: `selectedSessionId=${chat}` })).body;
    assert.deepEqual(worktrees.map(({ path }: JsonRecord) => path), [worktree]);
    // A repository further up than the chat's folder: refused, as Roam's own pane refuses it.
    const refused = await ask(bob, place, "status", { query: `selectedSessionId=${inBeds}` });
    assert.deepEqual(refused, { status: 403, body: { error: "You don't have permission to view files here." } });
    // On his way through the project to the chat, he gets nothing of it.
    assert.deepEqual(await ask(bob, place, "status"), refused);
  });

  it("tells an editor of everything else nothing of a Private project", async () => {
    const [global] = (await pi.as(ann, placesNow)).keys();
    const eve = await signedIn(await person(pi.server, { name: "Eve", in: [global as WorkspaceId], role: "editor" }, context));
    const input = { folder: project, private: true };
    const vault = (await pi.at(ann, GLOBAL, (held, ctx) => held.makeWorkspace({ kind: Project.name, name: "Vault", input }, ctx))).workspace;
    assert.equal((await get(of(vault, "status"))).body.branch, "main");
    assert.deepEqual(await ask(eve, vault, "status"), { status: 404, body: { error: "Not found" } });
    assert.notEqual((await ask(eve, place, "status")).status, 404);
  });

  it("answers nothing once the person may not see it any more, or the chat has moved, while Git ran", async () => {
    const moved = await makeChat(place, worktree);
    const query = `selectedSessionId=${moved}`;
    const tom = await signedIn(await person(pi.server, { name: "Tom", in: [moved as WorkspaceId], role: "viewer" }, context));
    const meanwhile = async (asking: () => Promise<unknown>, change: () => Promise<unknown>) => {
      rmSync(`${slow}.pids`, { force: true });
      writeFileSync(slow, "");
      const answer = asking();
      try {
        await firstPid();
        await change();
      } finally {
        rmSync(slow, { force: true });
      }
      return answer;
    };
    assert.equal((await ask(tom, place, "status", { query })).status, 200);
    const gone = await meanwhile(
      () => ask(tom, place, "status", { query }),
      () => pi.at(ann, moved, (held, ctx) => held.unsetRole({ party: { kind: "person", person: tom.person } }, ctx)),
    );
    assert.deepEqual(gone, { status: 404, body: { error: "Not found" } });
    const elsewhere = await meanwhile(() => get(of(place, `status?${query}`)), () => moveChat(moved, project));
    assert.deepEqual(elsewhere, { status: 409, body: { error: "The folder has changed. Open Git again." } });
    rmSync(`${slow}.pids`, { force: true });
  });

  it("stops what runs when the phone's sign-in ends, and answers no more", async () => {
    const second = await pairSecond();
    writeFileSync(slow, "");
    try {
      const waiting = fetchPhone(of(place, "status"), {}, second.token);
      const pid = await firstPid();
      const signIns = await pi.as(ann, async (ctx) => {
        const held = await ctx.get(SignIns, {});
        const { items } = await held.rows.ofIdentity.page({ provider: "oppi.mobile", subject: second.device }, 1, ctx);
        await held.revoke({ person: ann.person, signIn: items[0]!.signIn }, ctx);
        return items.length;
      });
      assert.equal(signIns, 1);
      assert.equal((await waiting).status, 401);
      await ends(pid);
      assert.equal((await fetchPhone(of(place, "status"), {}, second.token)).status, 401);
    } finally {
      rmSync(slow, { force: true });
    }
  });
});

const alive = (pid: number) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};
const ends = async (pid: number) => {
  for (const end = Date.now() + 5_000; alive(pid); await wait(20)) assert.ok(Date.now() < end, "Git still runs");
};
const firstPid = async () => {
  for (const end = Date.now() + 10_000; ; await wait(20)) {
    const [pid] = existsSync(`${slow}.pids`) ? readFileSync(`${slow}.pids`, "utf8").trim().split("\n") : [];
    if (pid) return Number(pid);
    assert.ok(Date.now() < end, "Git never ran");
  }
};
/** Another phone, in place of the one before. */
async function pairSecond() {
  // Only the first phone pairs without a yes: the one before goes.
  await pi.as(ann, async (ctx) => {
    const held = await ctx.get(SignIns, {});
    const { items } = await held.rows.ofProvider.page({ provider: "oppi.mobile" }, 5, ctx);
    for (const { signIn } of items) await held.revoke({ person: ann.person, signIn }, ctx);
  });
  for (const end = Date.now() + 10_000; (await fetchPhone("/me")).status !== 401; await wait(20)) assert.ok(Date.now() < end);
  return pair();
}

describe("Git that is slow", () => {
  before(async () => {
    ({ token } = await pairSecond());
  });

  it("holds up no chat and no other request, two run at once, and each ends in words", async () => {
    rmSync(`${slow}.pids`, { force: true });
    writeFileSync(slow, "");
    try {
      const asking = Array.from({ length: 5 }, () => get(of(place, "status")));
      await firstPid();
      await wait(300);
      assert.equal(readFileSync(`${slow}.pids`, "utf8").trim().split("\n").length, 2);
      const from = Date.now();
      assert.equal((await get(`/sessions/${chat}`)).status, 200);
      assert.equal((await get("/sessions/recent")).status, 200);
      assert.ok(Date.now() - from < 2_000, `the chat waited ${Date.now() - from} ms`);
      const quick = await ask(await signedIn(ann), place, "status", { seconds: 0.5 });
      assert.deepEqual(quick, { status: 503, body: { error: "Git is taking too long on this computer. Try again." } });
      for (const { status, body } of await Promise.all(asking)) assert.deepEqual([status, body.error], [503, "Git is taking too long on this computer. Try again."]);
    } finally {
      rmSync(slow, { force: true });
    }
    for (const pid of readFileSync(`${slow}.pids`, "utf8").trim().split("\n")) await ends(Number(pid));
    assert.equal((await get(of(place, "status"))).status, 200);
  });
});

describe("What Git never gives away or runs", () => {
  const refused = { error: "This file holds credentials, so it isn't shown here.", code: "credential_file" };

  it("refuses credentials, also under a new name, an old one, or in a private key's text", async () => {
    put(project, "notes.txt", "-----BEGIN OPENSSH PRIVATE KEY-----\nmade-up\n");
    put(project, "deploy.pem", "made-up\n");
    put(project, ".env", "TOKEN=made-up\n");
    git(project, "add", "notes.txt");
    symlinkSync(join(project, ".env"), join(project, "link.txt"));
    const paths = [
      "diff?path=.env",
      "diff?path=deploy.pem",
      "diff?path=notes.txt",
      "diff?path=link.txt",
      `blob?rev=${first}&path=.env`,
      `commits/${first}/diff?path=.env`,
      `commits/${renamed}/diff?path=.env`,
      `commits/${renamed}/diff?path=settings.txt`,
      `blob?rev=${renamed}&path=settings.txt`,
    ];
    for (const path of paths) assert.deepEqual(await get(of(place, path)), { status: 403, body: refused }, path);
    // Oppi's reads trim a name.
    for (const path of ["diff?path=.env%20", `commits/${first}/diff?path=.env%20`, `commits/${first}/diff?path=%0A.env`, `blob?rev=${first}&path=.env%20`])
      assert.equal((await get(of(place, path))).status, 400, path);
    // A submodule link to a commit of this very repository: `git show` prints that commit's whole patch.
    git(project, "update-index", "--add", "--cacheinfo", `160000,${first},vendor`);
    git(project, "commit", "-qm", "Link");
    const link = git(project, "rev-parse", "HEAD");
    for (const path of [`commits/${link}/diff?path=vendor`, `blob?rev=${link}&path=vendor`, "diff?path=vendor"]) {
      const answer = await fetchPhone(of(place, path));
      assert.equal(answer.status, 404, path);
      assert.doesNotMatch(await answer.text(), /made-up/);
    }
    git(project, "reset", "-q", "--soft", "HEAD~1");
    git(project, "rm", "-q", "--cached", "vendor");
    const old = commit(project, "By mistake");
    git(project, "rm", "-q", "--cached", "notes.txt");
    assert.deepEqual((await get(of(place, `blob?rev=${old}&path=notes.txt`))).body, refused);
    assert.deepEqual((await get(of(place, `commits/${old}/diff?path=notes.txt`))).body, refused);
    git(project, "mv", ".env", "values.txt");
    assert.deepEqual((await get(of(place, "diff?path=values.txt"))).body, refused);
    git(project, "reset", "-q", "--hard", "HEAD~1");
  });

  it("shows no deleted credentials as the old side of a file that looks like them", async () => {
    const copies = join(dir, "copies");
    mkdirSync(copies);
    git(copies, "init", "-q", "-b", "main");
    const lines = "A=1\nB=2\nC=3\n";
    put(copies, ".env", `${lines}TOKEN=made-up\n`);
    put(copies, ".env.example", `${lines}TOKEN=\n`);
    commit(copies, "One");
    rmSync(join(copies, ".env"));
    // One way to look for renames finds the example here, another the credentials.
    copyFileSync(join(copies, ".env.example"), join(copies, "settings.txt"));
    git(copies, "add", "settings.txt");
    put(copies, ".env.example", "changed\n");
    const { status, body } = await get(of(await makeProject("Copies", copies), "diff?path=settings.txt"));
    assert.deepEqual([status, body.addedLines, body.removedLines], [200, 4, 0]);
    assert.doesNotMatch(JSON.stringify(body), /made-up/);
  });

  it("takes away what a crash left of its reads, days later", async () => {
    for (const end = Date.now() + 5_000; existsSync(stale); await wait(20)) assert.ok(Date.now() < end);
    assert.ok(existsSync(fresh));
  });

  it("runs nothing a repository names", async () => {
    const trap = join(dir, "trap");
    const sprung = join(dir, "sprung");
    mkdirSync(trap);
    const arm = (name: string, then = "cat") => {
      put(dir, `trap-${name}`, `#!/bin/sh\necho '${name}' >> '${sprung}'\n${then}\n`);
      chmodSync(join(dir, `trap-${name}`), 0o755);
      return join(dir, `trap-${name}`);
    };
    git(trap, "init", "-q", "-b", "main");
    const big = `${"a line of the big file\n".repeat(15_000)}`;
    put(trap, "a.txt", "one\n");
    put(trap, "big.conv", big);
    // A filter may have no name at all.
    put(trap, ".gitattributes", "*.txt filter=evil\n*.nameless filter=\n*.conv diff=evil\n");
    put(trap, "b.nameless", "one\n");
    put(trap, "vendor", big);
    const inner = join(dir, "inner");
    mkdirSync(inner);
    git(inner, "init", "-q", "-b", "main");
    put(inner, "b.txt", "b\n");
    put(inner, ".gitattributes", "*.txt diff=evil\n");
    const older = commit(inner, "Inner");
    put(inner, "b.txt", "c\n");
    commit(inner, "Inner again");
    git(trap, "submodule", "-q", "add", inner, "inner");
    commit(trap, "Set");
    put(trap, "big.conv", `${big}more\n`);
    const changed = commit(trap, "Grow");
    // A large file becomes a submodule of its name: its diff may start a second Git in there.
    rmSync(join(trap, "vendor"));
    git(trap, "clone", "-q", inner, "vendor");
    git(trap, "rm", "-q", "--cached", "vendor");
    git(trap, "update-index", "--add", "--cacheinfo", `160000,${older},vendor`);
    git(trap, "commit", "-qm", "Swap");
    const swapped = git(trap, "rev-parse", "HEAD");
    // A commit that says it is signed: `log.showSignature` has it checked.
    const body = git(trap, "cat-file", "commit", "HEAD").replace(/\n\n/, "\ngpgsig -----BEGIN PGP SIGNATURE-----\n made-up\n -----END PGP SIGNATURE-----\n\n");
    const signed = execFileSync(REAL_GIT, ["hash-object", "-t", "commit", "-w", "--stdin"], { cwd: trap, input: `${body}\n`, encoding: "utf8" }).trim();
    git(trap, "update-ref", "refs/heads/main", signed);

    const hooks = join(dir, "hooks");
    for (const hook of ["post-index-change", "reference-transaction", "post-checkout"]) {
      mkdirSync(hooks, { recursive: true });
      copyFileSync(arm(`hook-${hook}`, "exit 0"), join(hooks, hook));
    }
    const set = (key: string, value: string, where = trap) => git(where, "config", key, value);
    set("core.fsmonitor", arm("fsmonitor", "exit 1"));
    set("core.hooksPath", hooks);
    set("core.pager", arm("pager"));
    set("core.sshCommand", arm("ssh", "exit 1"));
    set("credential.helper", arm("credential", "exit 1"));
    set("diff.external", arm("external"));
    set("diff.evil.textconv", arm("textconv", 'cat "$1"'));
    set("diff.evil.command", arm("driver"));
    set("filter.evil.clean", arm("clean"));
    set("filter.evil.smudge", arm("smudge"));
    appendFileSync(join(trap, ".git/config"), `[filter ""]\n\tclean = ${arm("nameless")}\n[filter "a=b"]\n\tclean = ${join(dir, "trap-nameless")}\n`);
    set("diff.submodule", "diff");
    set("diff.evil.command", arm("inner-driver"), join(trap, "vendor"));
    set("gpg.program", arm("gpg", "exit 1"));
    set("log.showSignature", "true");
    set("alias.status", `!${arm("alias")}`);
    set("remote.away.url", "ssh://alex@127.0.0.1:1/x");
    set("remote.away.promisor", "true");
    set("submodule.recurse", "true");
    const included = join(dir, "included");
    writeFileSync(included, `[filter "late"]\n\tprocess = ${arm("process", "exit 1")}\n[core]\n\tfsmonitor = ${join(dir, "trap-fsmonitor")}\n`);
    set("include.path", included);
    appendFileSync(join(trap, ".gitattributes"), "late.md filter=late\n");
    put(trap, "late.md", "late\n");
    git(trap, "-c", "filter.late.process=", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "add", "late.md");
    set("core.fsmonitor", arm("inner-fsmonitor", "exit 1"), join(trap, "inner"));
    put(join(trap, "inner"), "b.txt", "changed\n");
    const touch = () => {
      put(trap, "a.txt", "two\n");
      for (const name of ["a.txt", "b.nameless", "late.md"]) utimesSync(join(trap, name), new Date(), new Date(Date.now() - 60_000));
    };

    // The traps work: Git as anyone runs it springs them.
    touch();
    rmSync(sprung, { force: true });
    for (const args of [["status"], ["diff"], ["log", "-1", "--format=%h"], ["diff", `${changed}^`, changed], ["diff", "--no-ext-diff", `${changed}^`, changed], ["diff", "--no-ext-diff", changed, swapped, "--", "vendor"], ["fetch", "away"]]) {
      try {
        execFileSync(REAL_GIT, args, { cwd: trap, stdio: "ignore" });
      } catch {
        // Some fail after they ran what they shouldn't.
      }
    }
    const springs = new Set(readFileSync(sprung, "utf8").trim().split("\n"));
    for (const each of ["fsmonitor", "clean", "external", "gpg", "ssh", "process", "inner-fsmonitor", "nameless", "textconv", "inner-driver"]) assert.ok(springs.has(each), `${each} isn't armed: ${[...springs]}`);

    const id = await makeProject("Trap", trap);
    touch();
    rmSync(sprung, { force: true });
    rmSync(ran, { force: true });
    const index = readFileSync(join(trap, ".git/index"));
    const status = (await get(of(id, "status"))).body;
    assert.ok(status.files.some(({ path }: JsonRecord) => path === "a.txt"));
    const paths = ["summary", "graph", "diff?path=a.txt", "diff?path=big.conv", `commits/${changed}`, `commits/${changed}/diff?path=big.conv`, "commits/abcdef12", "blob?rev=HEAD&path=a.txt", "blob?rev=abcdef12&path=a.txt"];
    for (const path of paths) assert.notEqual((await fetchPhone(of(id, path))).status, 503, path);
    assert.deepEqual(await get(of(id, `commits/${swapped}/diff?path=vendor`)), { status: 503, body: { error: "This version of the file isn't on this computer." } });
    assert.equal(existsSync(sprung), false, existsSync(sprung) ? readFileSync(sprung, "utf8") : "");
    assert.deepEqual(readFileSync(join(trap, ".git/index")), index);
    // The large file went by Git's own patch, where a textconv would have run.
    assert.match(readFileSync(ran, "utf8"), / diff --no-textconv /);

    // Nothing of a read stays behind, not even of those killed above.
    const left = () => readsOpen().filter((name) => !earlier.has(name));
    for (const end = Date.now() + 5_000; left().length > 0; await wait(20)) assert.ok(Date.now() < end, left().join());
  });

  it("runs nothing with every setting Git knows leading to a program", async () => {
    const every = join(dir, "every");
    const sprung = join(dir, "sprung-every");
    const program = join(dir, "every-program");
    put(dir, "every-program", `#!/bin/sh\necho "$0 $*" >> '${sprung}'\nexit 1\n`);
    chmodSync(program, 0o755);
    mkdirSync(every);
    git(every, "init", "-q", "-b", "main");
    const big = "a line of the big file\n".repeat(15_000);
    put(every, ".gitattributes", "* filter=evil diff=evil merge=evil\n");
    put(every, "a.txt", big);
    commit(every, "One");
    put(every, "a.txt", `${big}more\n`);
    const sha = commit(every, "Two");
    // What says where the repository is would only make it another one.
    let keys = git(dir, "help", "--config")
      .split("\n")
      .filter((key) => /^[a-z][\w.<>*-]*$/i.test(key) && !/^(advice|include|extensions\.|core\.(bare|worktree|repositoryformatversion|createobject)$|fetch\.negotiationalgorithm$)/i.test(key))
      .map((key) => key.replace(/<[^>]*>|\*/g, "evil"));
    assert.ok(keys.length > 500);
    const own = readFileSync(join(every, ".git/config"), "utf8");
    for (let tries = 0; ; tries += 1) {
      const text = keys.map((key) => {
        const [section = "", ...rest] = key.split(".");
        return `[${section}${rest.length > 1 ? ` "${rest.slice(0, -1).join(".")}"` : ""}]\n\t${rest.at(-1)} = ${program}\n`;
      });
      writeFileSync(join(every, ".git/config"), own + text.join(""));
      // Git refuses to start on some that must be a number or a yes: those can't lead anywhere.
      const { status, stderr } = spawnSync(REAL_GIT, ["worktree", "list"], { cwd: every, encoding: "utf8" });
      if (status === 0) break;
      const [, line] = / line (\d+) /.exec(stderr) ?? [];
      const bad = line ? keys[Math.floor((Number(line) - own.split("\n").length) / 2)] : keys.find((key) => stderr.toLowerCase().includes(`'${key.toLowerCase()}'`));
      const left = keys.filter((key) => key !== bad);
      assert.ok(left.length < keys.length && tries < 200, stderr);
      keys = left;
    }
    assert.ok(keys.length > 500);
    put(every, "a.txt", "two\n");
    rmSync(sprung, { force: true });
    const id = await makeProject("Every", every);
    assert.deepEqual((await get(of(id, "status"))).body.files.map(({ path }: JsonRecord) => path), ["a.txt"]);
    for (const path of ["summary", "graph", "diff?path=a.txt", `commits/${sha}`, `commits/${sha}/diff?path=a.txt`, "blob?rev=HEAD&path=a.txt"]) assert.equal((await fetchPhone(of(id, path))).status, path.startsWith("diff") ? 413 : 200, path);
    assert.equal(existsSync(sprung), false, existsSync(sprung) ? readFileSync(sprung, "utf8") : "");
  });

  it("says so when Git itself refuses a repository, instead of showing it clean", async () => {
    const broken = join(dir, "broken");
    mkdirSync(broken);
    git(broken, "init", "-q");
    writeFileSync(join(broken, ".git/index"), "no index");
    assert.deepEqual(await get(of(await makeProject("Broken", broken), "status")), { status: 503, body: { error: "Git couldn't read this folder." } });
  });
});
