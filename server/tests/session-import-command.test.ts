/**
 * `oppi session import` through the local API: a Pi JSONL fixture becomes an Oppi
 * session with its messages, and importing it again returns that session.
 */
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Server } from "../src/server.js";
import { Storage } from "../src/storage.js";
import { discoverLocalSessions, getPiSessionsRoot } from "../src/local-sessions.js";
import { runCli } from "../src/cli/runner.js";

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
});
