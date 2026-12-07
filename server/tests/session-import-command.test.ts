/**
 * `oppi session import` through the local API: a Pi JSONL fixture becomes an Oppi
 * session with its messages, and importing it again returns that session.
 */
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Server } from "../src/server.js";
import { Storage } from "../src/storage.js";
import { discoverLocalSessions, getPiSessionsRoot } from "../src/local-sessions.js";
import { runCli } from "../src/cli/runner.js";
import { managedWorktreesRoot } from "../src/worktrees.js";

const piSessionId = "cli-import-fixture-0001";
const sessionName = "Terminal import";
const userText = "hello from a terminal";
const assistantText = "imported into oppi";

let dataDir: string;
let workspaceRoot: string;
let workspaceId: string;
let fixtureDir: string;
let fixturePath: string;
let storage: Storage;
let server: Server;
const cleanupPaths: string[] = [];

/** A minimal Pi JSONL: header and one user message. */
function writePiSession(path: string, id: string, cwd: string): void {
  const timestamp = "2026-08-01T09:00:00.000Z";
  writeFileSync(
    path,
    `${[
      { type: "session", id, cwd, timestamp, version: 3 },
      {
        type: "message",
        id: "user-1",
        parentId: null,
        timestamp,
        message: { role: "user", content: userText },
      },
    ]
      .map((line) => JSON.stringify(line))
      .join("\n")}\n`,
  );
}

beforeAll(async () => {
  dataDir = mkdtempSync(join(tmpdir(), "oppi-cli-import-data-"));
  workspaceRoot = realpathSync(mkdtempSync(join(tmpdir(), "oppi-cli-import-ws-")));
  storage = new Storage(dataDir);
  storage.mutateConfig(() => ({ port: 0, host: "127.0.0.1" }));
  storage.ensurePaired();
  server = new Server(storage);
  await server.start();
  const workspace = storage.createWorkspace({ name: "Import WS", hostMount: workspaceRoot });
  workspaceId = workspace.id;

  const timestamp = "2026-08-01T09:00:00.000Z";
  fixtureDir = join(getPiSessionsRoot(), "oppi-cli-import-fixture");
  fixturePath = join(fixtureDir, `${piSessionId}.jsonl`);
  mkdirSync(fixtureDir, { recursive: true });
  writeFileSync(
    fixturePath,
    `${[
      { type: "session", id: piSessionId, cwd: workspaceRoot, timestamp, version: 3 },
      { type: "session_info", id: "info-1", parentId: null, timestamp, name: sessionName },
      {
        type: "model_change",
        id: "model-1",
        parentId: "info-1",
        timestamp,
        provider: "anthropic",
        modelId: "claude-sonnet-4-5",
      },
      {
        type: "message",
        id: "user-1",
        parentId: "model-1",
        timestamp,
        message: { role: "user", content: userText },
      },
      {
        type: "message",
        id: "assistant-1",
        parentId: "user-1",
        timestamp,
        message: { role: "assistant", content: assistantText },
      },
    ]
      .map((line) => JSON.stringify(line))
      .join("\n")}\n`,
  );
  // Populate the server's importable-local-session catalog, as its own scan would.
  await discoverLocalSessions(undefined, { dataDir });
}, 30_000);

afterAll(async () => {
  await server?.stop().catch(() => {});
  rmSync(dataDir, { recursive: true, force: true });
  rmSync(workspaceRoot, { recursive: true, force: true });
  if (fixtureDir) rmSync(fixtureDir, { recursive: true, force: true });
  for (const path of cleanupPaths) rmSync(path, { recursive: true, force: true });
});

describe("session import command", () => {
  it("imports a Pi JSONL by local id and returns the existing session on a repeat", async () => {
    const first = await runCli(
      ["session", "import", piSessionId, "--workspace", "Import WS", "--json"],
      { dataDir, captureHuman: true, cwd: workspaceRoot },
    );

    expect(first.ok).toBe(true);
    expect(first.json).toMatchObject({
      ok: true,
      data: { session_id: piSessionId, workspace_id: workspaceId, source_path: fixturePath },
    });
    expect(storage.getSession(piSessionId)).toMatchObject({
      id: piSessionId,
      workspaceId,
      name: sessionName,
      firstMessage: userText,
      runtime: "pi-tui",
      piSessionFile: fixturePath,
    });

    const read = await runCli(["session", "read", piSessionId, "--json"], {
      dataDir,
      captureHuman: true,
    });
    expect(read.ok).toBe(true);
    const trace =
      (read.json?.data as { trace?: Array<{ type?: string; text?: string }> } | undefined)?.trace ??
      [];
    expect(trace).toEqual(
      expect.arrayContaining([
        expect.objectContaining({ type: "user", text: userText }),
        expect.objectContaining({ type: "assistant", text: assistantText }),
      ]),
    );

    const duplicate = await runCli(
      ["session", "import", fixturePath, "--workspace", workspaceId, "--json"],
      { dataDir, captureHuman: true, cwd: workspaceRoot },
    );
    expect(duplicate.ok).toBe(true);
    expect(duplicate.json).toMatchObject({ ok: true, data: { session_id: piSessionId } });

    // The id resolves to the imported session after the importable row is gone.
    const duplicateById = await runCli(
      ["session", "import", piSessionId, "--workspace", workspaceId, "--json"],
      { dataDir, captureHuman: true, cwd: workspaceRoot },
    );
    expect(duplicateById.ok).toBe(true);
    expect(duplicateById.json).toMatchObject({ ok: true, data: { session_id: piSessionId } });

    expect(
      storage.listSessions().filter((session) => session.piSessionFile === fixturePath),
    ).toHaveLength(1);
  }, 30_000);

  it("rejects more than one session argument", async () => {
    const result = await runCli(
      ["session", "import", fixturePath, "another.jsonl", "--workspace", workspaceId, "--json"],
      { dataDir, captureHuman: true, cwd: workspaceRoot },
    );

    expect(result.ok).toBe(false);
  }, 30_000);

  it("imports a worktree's Pi session by its id with --worktree", async () => {
    const repo = realpathSync(mkdtempSync(join(tmpdir(), "oppi-cli-import-repo-")));
    cleanupPaths.push(repo);
    const git = (...args: string[]) => execFileSync("git", args, { cwd: repo, stdio: "ignore" });
    git("init", "--initial-branch=main");
    git("config", "user.email", "oppi-test@example.invalid");
    git("config", "user.name", "Oppi Test");
    writeFileSync(join(repo, "README.md"), "main\n");
    git("add", "README.md");
    git("commit", "-m", "initial");
    const workspace = storage.createWorkspace({ name: "Worktree WS", hostMount: repo });
    const worktreesRoot = managedWorktreesRoot(dataDir, workspace.id);
    mkdirSync(worktreesRoot, { recursive: true });
    const worktreePath = join(worktreesRoot, "feature");
    git("worktree", "add", "-b", "feature", worktreePath);

    const id = "cli-import-worktree-0001";
    const path = join(fixtureDir, `${id}.jsonl`);
    writePiSession(path, id, realpathSync(worktreePath));
    await discoverLocalSessions(undefined, { dataDir });

    const result = await runCli(
      ["session", "import", id, "--workspace", workspace.id, "--worktree", "feature", "--json"],
      { dataDir, captureHuman: true, cwd: repo },
    );

    expect(result.json).toMatchObject({ ok: true, data: { session_id: id, source_path: path } });
    expect(storage.getSession(id)).toMatchObject({
      workspaceId: workspace.id,
      worktreeId: "feature",
    });
  }, 30_000);

  it("does not answer with a session another workspace holds", async () => {
    const id = "cli-import-durable-0001";
    const durable = storage.createSession("Durable", undefined, { id });
    durable.workspaceId = workspaceId;
    durable.serverDurable = { storeId: id };
    storage.saveSession(durable);
    const otherRoot = realpathSync(mkdtempSync(join(tmpdir(), "oppi-cli-import-other-")));
    cleanupPaths.push(otherRoot);
    const other = storage.createWorkspace({ name: "Other WS", hostMount: otherRoot });

    const result = await runCli(["session", "import", id, "--workspace", other.id, "--json"], {
      dataDir,
      captureHuman: true,
      cwd: otherRoot,
    });

    expect(result.ok).toBe(false);
    expect(storage.getSession(id)?.workspaceId).toBe(workspaceId);
  }, 30_000);

  it("imports by id a Pi session file whose time is ahead of the clock", async () => {
    const id = "cli-import-future-0001";
    const path = join(fixtureDir, `${id}.jsonl`);
    writePiSession(path, id, workspaceRoot);
    const ahead = new Date(Date.now() + 60 * 60 * 1000);
    utimesSync(path, ahead, ahead);
    await discoverLocalSessions(undefined, { dataDir });

    const result = await runCli(["session", "import", id, "--workspace", workspaceId, "--json"], {
      dataDir,
      captureHuman: true,
      cwd: workspaceRoot,
    });

    expect(result.json).toMatchObject({ ok: true, data: { session_id: id, source_path: path } });
  }, 30_000);
});
