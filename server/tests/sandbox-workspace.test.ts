/**
 * Integration tests for sandbox workspace CRUD and Gondolin VM lifecycle.
 *
 * Tests the REST API behavior for sandbox workspaces and the SDK backend
 * sandbox tool wiring path using a mocked Gondolin VM.
 */
import { describe, it, expect, beforeEach, afterEach, vi } from "vitest";
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { MobileRendererRegistry } from "../src/shared/mobile-renderer.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createSessionRoutes } from "../src/routes/sessions.js";
import type { RouteContext } from "../src/routes/types.js";
import { createWorkspaceRoutes } from "../src/routes/workspaces.js";
import { Storage } from "../src/storage.js";
import { ConfigStore } from "../src/storage/config-store.js";
import type { AtomicWriteStep } from "../src/storage/atomic-file.js";
import { WorkspaceStore } from "../src/storage/workspace-store.js";
import type { Workspace, CreateWorkspaceRequest, Session } from "../src/types.js";
import { normalizeSessionWorktreeId } from "../src/worktrees.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";
import {
  GondolinManager,
  type VmFactory,
  type VmFactoryOptions,
  isQemuAvailable,
} from "../src/gondolin-manager.js";
import type { GondolinVm, GondolinProcess, GondolinExecResult } from "../src/gondolin-ops.js";
import {
  createGondolinBashOps,
  createGondolinReadOps,
  createGondolinWriteOps,
  createGondolinEditOps,
} from "../src/gondolin-ops.js";

// ─── Helpers ───

let dataDir: string;
let isolatedHome: string;
let previousHome: string | undefined;

function createTempStorage(): Storage {
  dataDir = mkdtempSync(join(tmpdir(), "sandbox-test-"));
  isolatedHome = mkdtempSync(join(tmpdir(), "sandbox-home-"));
  previousHome = process.env.HOME;
  process.env.HOME = isolatedHome;
  return new Storage(dataDir);
}

function cleanupTempStorage(): void {
  if (previousHome === undefined) delete process.env.HOME;
  else process.env.HOME = previousHome;
  rmSync(dataDir, { recursive: true, force: true });
  rmSync(isolatedHome, { recursive: true, force: true });
}

function createMockProcess(
  overrides: {
    exitCode?: number;
    stdout?: string;
  } = {},
): GondolinProcess {
  const { exitCode = 0, stdout = "" } = overrides;
  const result: GondolinExecResult = {
    exitCode,
    stdout,
    stdoutBuffer: Buffer.from(stdout),
    ok: exitCode === 0,
  };
  return {
    then(onfulfilled, onrejected) {
      return Promise.resolve(result).then(onfulfilled, onrejected);
    },
    output() {
      return {
        async *[Symbol.asyncIterator]() {
          yield { stream: "stdout" as const, data: Buffer.from(stdout) };
        },
      };
    },
  };
}

function createMockVm(): GondolinVm & { close: ReturnType<typeof vi.fn> } {
  return {
    fs: {
      access: vi.fn(async () => undefined),
      mkdir: vi.fn(async () => undefined),
      readFile: vi.fn(async () => Buffer.from("")),
      writeFile: vi.fn(async () => undefined),
    },
    exec: vi.fn(() => createMockProcess()),
    close: vi.fn(async () => {}),
  };
}

function createMockFactory(
  vms: Array<GondolinVm & { close: ReturnType<typeof vi.fn> }>,
): VmFactory {
  let idx = 0;
  return async (_options: VmFactoryOptions) => {
    const vm = vms[idx++] ?? createMockVm();
    return vm;
  };
}

// ─── Workspace CRUD with runtime field ───

describe("Sandbox workspace CRUD", () => {
  let storage: Storage;

  beforeEach(() => {
    storage = createTempStorage();
  });

  afterEach(() => {
    cleanupTempStorage();
  });

  it("creates workspace with runtime=sandbox", () => {
    const ws = storage.createWorkspace({
      name: "sandbox-test",
      runtime: "sandbox",
      sandboxConfig: { allowedHosts: ["api.anthropic.com", "api.openai.com"] },
    } as CreateWorkspaceRequest);

    expect(ws.runtime).toBe("sandbox");
    expect(ws.sandboxConfig).toEqual({ allowedHosts: ["api.anthropic.com", "api.openai.com"] });
  });

  it("creates workspace with runtime=host (default behavior)", () => {
    const ws = storage.createWorkspace({
      name: "host-test",
      runtime: "host",
    } as CreateWorkspaceRequest);

    expect(ws.runtime).toBe("host");
    expect(ws.sandboxConfig).toBeUndefined();
  });

  it("creates a host workspace when the request names no runtime", () => {
    const ws = storage.createWorkspace({
      name: "legacy-test",
    } as CreateWorkspaceRequest);

    expect(ws.runtime).toBe("host");
    expect(ws.sandboxConfig).toBeUndefined();
  });

  it("persists and reloads sandbox tools and config", () => {
    const ws = storage.createWorkspace({
      name: "persist-test",
      tools: ["read", "bash", "edit", "write", "web_search"],
      runtime: "sandbox",
      sandboxConfig: {
        allowedHosts: ["*.example.com"],
        env: { SEARXNG_URL: "http://192.168.127.1:8888" },
      },
    } as CreateWorkspaceRequest);

    const loaded = storage.getWorkspace(ws.id);
    expect(loaded).toBeDefined();
    expect(loaded!.runtime).toBe("sandbox");
    expect(loaded!.tools).toEqual(["read", "bash", "edit", "write", "web_search"]);
    expect(loaded!.sandboxConfig).toEqual({
      allowedHosts: ["*.example.com"],
      env: { SEARXNG_URL: "http://192.168.127.1:8888" },
    });
  });

  it("refuses an invalid MCP server pick instead of dropping it, and stores a valid list once", () => {
    const ws = storage.createWorkspace({
      name: "mcp-picks",
      runtime: "sandbox",
    } as CreateWorkspaceRequest);
    expect(() =>
      storage.updateWorkspace(ws.id, {
        sandboxConfig: { mcpServers: ["echo", "bad name"] },
      }),
    ).toThrow(/mcpServers must be an array/);
    expect(() =>
      storage.updateWorkspace(ws.id, { sandboxConfig: { mcpServers: ["echo", 5] } as never }),
    ).toThrow(/mcpServers must be an array/);
    expect(storage.getWorkspace(ws.id)!.sandboxConfig).toBeUndefined();

    storage.updateWorkspace(ws.id, { sandboxConfig: { mcpServers: ["echo", "echo", "kiwi-2"] } });
    expect(storage.getWorkspace(ws.id)!.sandboxConfig).toEqual({ mcpServers: ["echo", "kiwi-2"] });
  });

  it("stores host extension IDs, refuses anything else, and keeps them through a write that omits them", () => {
    const id = `extension_${"a".repeat(64)}`;
    const ws = storage.createWorkspace({
      name: "host-extensions",
      runtime: "sandbox",
    } as CreateWorkspaceRequest);
    for (const bad of [["web_search"], [`extension_${"A".repeat(64)}`], "extension", [5]])
      expect(() =>
        storage.updateWorkspace(ws.id, { sandboxConfig: { hostExtensions: bad } as never }),
      ).toThrow(/hostExtensions must be an array of extension IDs/);
    expect(storage.getWorkspace(ws.id)!.sandboxConfig).toBeUndefined();

    storage.updateWorkspace(ws.id, {
      sandboxConfig: { allowedHosts: ["*"], hostExtensions: [id] },
    });
    // A client that predates the field replaces the config without it (an Allowed Hosts edit).
    storage.updateWorkspace(ws.id, { sandboxConfig: { allowedHosts: [], mcpServers: [] } });
    expect(storage.getWorkspace(ws.id)!.sandboxConfig).toEqual({
      allowedHosts: [],
      hostExtensions: [id],
    });
    storage.updateWorkspace(ws.id, { sandboxConfig: { allowedHosts: [], hostExtensions: [] } });
    expect(storage.getWorkspace(ws.id)!.sandboxConfig).toEqual({ allowedHosts: [] });
    storage.updateWorkspace(ws.id, { sandboxConfig: { hostExtensions: [id] } });
    storage.updateWorkspace(ws.id, { sandboxConfig: null });
    expect(storage.getWorkspace(ws.id)!.sandboxConfig).toBeUndefined();
  });

  it("updates runtime from host to sandbox", () => {
    const ws = storage.createWorkspace({
      name: "upgrade-test",
      runtime: "host",
    } as CreateWorkspaceRequest);

    storage.updateWorkspace(ws.id, {
      runtime: "sandbox",
      sandboxConfig: { allowedHosts: ["*"] },
    });

    const updated = storage.getWorkspace(ws.id);
    expect(updated!.runtime).toBe("sandbox");
    expect(updated!.sandboxConfig).toEqual({ allowedHosts: ["*"] });
  });

  it("lists workspaces preserving runtime field", () => {
    storage.createWorkspace({
      name: "sandbox-ws",
      runtime: "sandbox",
    } as CreateWorkspaceRequest);

    storage.createWorkspace({
      name: "host-ws",
      runtime: "host",
    } as CreateWorkspaceRequest);

    const list = storage.listWorkspaces();
    const sandboxWs = list.find((w) => w.name === "sandbox-ws");
    const hostWs = list.find((w) => w.name === "host-ws");

    expect(sandboxWs?.runtime).toBe("sandbox");
    expect(hostWs?.runtime).toBe("host");
  });
});

function workspaceFilePath(id: string): string {
  return join(dataDir, "workspaces", `${id}.json`);
}

describe("Sandbox empty-folder hostMount persistence", () => {
  let storage: Storage;

  beforeEach(() => {
    storage = createTempStorage();
  });

  afterEach(() => {
    cleanupTempStorage();
  });

  it("persists and creates ~/sandbox/<slug> when creating a sandbox workspace with an empty folder", () => {
    const ws = storage.createWorkspace({
      name: "Empty Sandbox",
      runtime: "sandbox",
    } as CreateWorkspaceRequest);

    expect(ws.hostMount).toBe("~/sandbox/empty-sandbox");
    expect(statSync(join(isolatedHome, "sandbox", "empty-sandbox")).isDirectory()).toBe(true);
    const raw = JSON.parse(readFileSync(workspaceFilePath(ws.id), "utf-8")) as {
      hostMount?: string;
    };
    expect(raw.hostMount).toBe("~/sandbox/empty-sandbox");
    expect(storage.getWorkspace(ws.id)?.hostMount).toBe("~/sandbox/empty-sandbox");
  });

  it("creates ~/sandbox/<slug> through POST /workspaces so the first session resolves main without Unknown worktree", async () => {
    const helpers = createRouteHelpers();
    const workspaceDispatch = createWorkspaceRoutes(
      { storage } as unknown as RouteContext,
      helpers,
    );

    const createWsRes = makeResponse();
    await workspaceDispatch({
      method: "POST",
      path: "/workspaces",
      url: new URL("http://localhost/workspaces"),
      req: makeRequest({ name: "Fresh Sandbox", runtime: "sandbox" }) as never,
      res: createWsRes as never,
    });

    expect(createWsRes.statusCode).toBe(201);
    const { workspace } = JSON.parse(createWsRes.body) as { workspace: Workspace };
    expect(workspace.hostMount).toBe("~/sandbox/fresh-sandbox");

    const worktreeSelection = await normalizeSessionWorktreeId(workspace, undefined, { dataDir });
    expect(worktreeSelection).toEqual({ worktreeId: "main" });

    const createdSession: Session = {
      id: "sess-sandbox-1",
      workspaceId: workspace.id,
      status: "ready",
      createdAt: 1,
      lastActivity: 1,
      messageCount: 0,
      tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      cost: 0,
    };
    const startSession = vi.fn(async () => createdSession);
    const sendPrompt = vi.fn(async () => undefined);
    const sessionDispatch = createSessionRoutes(
      {
        storage: {
          getWorkspace: (id: string) => storage.getWorkspace(id),
          getDataDir: () => storage.getDataDir(),
          createSession: vi.fn(() => createdSession),
          saveSession: vi.fn((updated: Session) => Object.assign(createdSession, updated)),
          listSessions: vi.fn(() => []),
          findSessionByLaunchIdempotencyKey: vi.fn(() => undefined),
          claimSessionLaunchRecovery: vi.fn(() => undefined),
        },
        sessions: {
          mobileRenderer: new MobileRendererRegistry(),
          durableSessionsAvailable: () => false,
          startSession,
          sendPrompt,
        },
        sessionRuntimes: {
          getActiveSessionIds: vi.fn(() => new Set()),
          getActiveSession: vi.fn(() => undefined),
          getPendingUIRequestMessages: vi.fn(() => []),
        },
        gate: { getPendingForUser: vi.fn(() => []) },
        ensureSessionContextWindow: vi.fn((s: unknown) => s),
      } as unknown as RouteContext,
      helpers,
    );

    const createSessionRes = makeResponse();
    await sessionDispatch({
      method: "POST",
      path: `/workspaces/${workspace.id}/sessions`,
      url: new URL(`http://localhost/workspaces/${workspace.id}/sessions`),
      req: makeRequest({ prompt: "hello sandbox" }) as never,
      res: createSessionRes as never,
    });

    expect(createSessionRes.statusCode).toBe(201);
    const body = JSON.parse(createSessionRes.body) as { session: Session };
    expect(body.session.worktreeId).toBe("main");
    expect(startSession).toHaveBeenCalledTimes(1);
    expect(statSync(join(isolatedHome, "sandbox", "fresh-sandbox")).isDirectory()).toBe(true);
  });

  it("adds the workspace id when another sandbox workspace or leftover folder already occupies ~/sandbox/<slug>", () => {
    const first = storage.createWorkspace({ name: "Same Box", runtime: "sandbox" });
    const second = storage.createWorkspace({ name: "Same Box", runtime: "sandbox" });
    expect(first.hostMount).toBe("~/sandbox/same-box");
    expect(second.hostMount).toBe(`~/sandbox/same-box-${second.id}`);
    expect(statSync(join(isolatedHome, "sandbox", "same-box")).isDirectory()).toBe(true);
    expect(statSync(join(isolatedHome, "sandbox", `same-box-${second.id}`)).isDirectory()).toBe(
      true,
    );

    writeFileSync(join(isolatedHome, "sandbox", "same-box", "keep.txt"), "precious");
    storage.deleteWorkspace(first.id);
    const third = storage.createWorkspace({ name: "Same Box", runtime: "sandbox" });
    expect(third.hostMount).toBe(`~/sandbox/same-box-${third.id}`);
    expect(readdirSync(join(isolatedHome, "sandbox", `same-box-${third.id}`))).toEqual([]);
    expect(readFileSync(join(isolatedHome, "sandbox", "same-box", "keep.txt"), "utf-8")).toBe(
      "precious",
    );
  });

  it("never adopts a symlink planted at ~/sandbox/<slug>", () => {
    const elsewhere = mkdtempSync(join(tmpdir(), "sandbox-elsewhere-"));
    try {
      mkdirSync(join(isolatedHome, "sandbox"), { recursive: true });
      symlinkSync(elsewhere, join(isolatedHome, "sandbox", "planted-box"));

      const ws = storage.createWorkspace({ name: "Planted Box", runtime: "sandbox" });

      expect(ws.hostMount).toBe(`~/sandbox/planted-box-${ws.id}`);
      expect(lstatSync(join(isolatedHome, "sandbox", `planted-box-${ws.id}`)).isDirectory()).toBe(
        true,
      );
      expect(readdirSync(elsewhere)).toEqual([]);
    } finally {
      rmSync(elsewhere, { recursive: true, force: true });
    }
  });

  it("keeps its own ~/sandbox/<slug> folder when an update clears hostMount", () => {
    const ws = storage.createWorkspace({ name: "Keep Box", runtime: "sandbox" });
    const folder = join(isolatedHome, "sandbox", "keep-box");
    writeFileSync(join(folder, "work.txt"), "work");

    const cleared = storage.updateWorkspace(ws.id, { hostMount: null });

    expect(cleared?.hostMount).toBe("~/sandbox/keep-box");
    expect(readFileSync(join(folder, "work.txt"), "utf-8")).toBe("work");
  });

  it("keeps the persisted folder when the sandbox workspace is renamed", () => {
    const ws = storage.createWorkspace({
      name: "Original Name",
      runtime: "sandbox",
    } as CreateWorkspaceRequest);
    expect(ws.hostMount).toBe("~/sandbox/original-name");

    const renamed = storage.updateWorkspace(ws.id, { name: "Renamed Title" });
    expect(renamed?.name).toBe("Renamed Title");
    expect(renamed?.hostMount).toBe("~/sandbox/original-name");
    expect(storage.getWorkspace(ws.id)?.hostMount).toBe("~/sandbox/original-name");
  });

  it("re-persists ~/sandbox/<current-slug> when an update clears the sandbox folder", () => {
    const ws = storage.createWorkspace({
      name: "Custom Folder",
      runtime: "sandbox",
      hostMount: dataDir,
    } as CreateWorkspaceRequest);
    expect(ws.hostMount).toBe(dataDir);

    const cleared = storage.updateWorkspace(ws.id, { hostMount: null });
    expect(cleared?.hostMount).toBe("~/sandbox/custom-folder");
  });

  it("migrates a stored sandbox workspace missing hostMount once from its current name", () => {
    const ws = storage.createWorkspace({
      name: "Current Name",
      runtime: "host",
    } as CreateWorkspaceRequest);
    const path = workspaceFilePath(ws.id);
    const raw = JSON.parse(readFileSync(path, "utf-8")) as Record<string, unknown>;
    raw.runtime = "sandbox";
    delete raw.hostMount;
    writeFileSync(path, JSON.stringify(raw, null, 2));

    const loaded = new Storage(dataDir, { migrateWorkspaceFolders: true }).getWorkspace(ws.id);
    expect(loaded?.hostMount).toBe("~/sandbox/current-name");
    expect(loaded?.updatedAt).toBe(ws.updatedAt);

    const diskAfterFirst = readFileSync(path, "utf-8");
    expect(JSON.parse(diskAfterFirst)).toMatchObject({ hostMount: "~/sandbox/current-name" });

    const again = new Storage(dataDir, { migrateWorkspaceFolders: true }).getWorkspace(ws.id);
    expect(again?.hostMount).toBe("~/sandbox/current-name");
    expect(readFileSync(path, "utf-8")).toBe(diskAfterFirst);
  });

  it("startup migration fills a missing sandbox hostMount from the current name", () => {
    const ws = storage.createWorkspace({
      name: "Listed Sandbox",
      runtime: "host",
    } as CreateWorkspaceRequest);
    const path = workspaceFilePath(ws.id);
    const raw = JSON.parse(readFileSync(path, "utf-8")) as Record<string, unknown>;
    raw.runtime = "sandbox";
    delete raw.hostMount;
    writeFileSync(path, JSON.stringify(raw, null, 2));

    const listed = new Storage(dataDir, { migrateWorkspaceFolders: true })
      .listWorkspaces()
      .find((candidate) => candidate.id === ws.id);
    expect(listed?.hostMount).toBe("~/sandbox/listed-sandbox");
    expect((JSON.parse(readFileSync(path, "utf-8")) as { hostMount?: string }).hostMount).toBe(
      "~/sandbox/listed-sandbox",
    );
  });

  it("keeps unknown raw fields when filling sandbox hostMount at startup", () => {
    const ws = storage.createWorkspace({
      name: "Raw Fields",
      runtime: "host",
    } as CreateWorkspaceRequest);
    const path = workspaceFilePath(ws.id);
    const raw = JSON.parse(readFileSync(path, "utf-8")) as Record<string, unknown>;
    raw.runtime = "sandbox";
    raw.futureField = { nested: true, label: "keep-me" };
    raw.systemPromptMode = "replace";
    delete raw.hostMount;
    writeFileSync(path, JSON.stringify(raw, null, 2));

    const loaded = new Storage(dataDir, { migrateWorkspaceFolders: true }).getWorkspace(ws.id);
    expect(loaded?.hostMount).toBe("~/sandbox/raw-fields");
    expect(loaded?.systemPromptMode).toBe("append");
    expect(JSON.parse(readFileSync(path, "utf-8"))).toEqual({
      ...raw,
      hostMount: "~/sandbox/raw-fields",
    });
  });

  function writeLegacySandboxRecord(name: string): { id: string; path: string } {
    const ws = storage.createWorkspace({ name, runtime: "host" } as CreateWorkspaceRequest);
    const path = workspaceFilePath(ws.id);
    const raw = JSON.parse(readFileSync(path, "utf-8")) as Record<string, unknown>;
    raw.runtime = "sandbox";
    delete raw.hostMount;
    writeFileSync(path, JSON.stringify(raw, null, 2));
    return { id: ws.id, path };
  }

  it.each([
    { name: "Legacy Box", slug: "legacy-box" },
    { name: `Legacy ${"a".repeat(70)}`, slug: `legacy-${"a".repeat(70)}` },
  ])(
    "adopts the legacy ~/sandbox/<untruncated slug> folder holding work: $slug",
    ({ name, slug }) => {
      const { id, path: recordPath } = writeLegacySandboxRecord(name);
      const folder = join(isolatedHome, "sandbox", slug);
      mkdirSync(folder, { recursive: true });
      writeFileSync(join(folder, "keep.txt"), "legacy work");

      const migrated = new Storage(dataDir, { migrateWorkspaceFolders: true });

      expect(migrated.getWorkspace(id)?.hostMount).toBe(`~/sandbox/${slug}`);
      expect(JSON.parse(readFileSync(recordPath, "utf-8"))).toMatchObject({
        hostMount: `~/sandbox/${slug}`,
      });
      expect(readFileSync(join(folder, "keep.txt"), "utf-8")).toBe("legacy work");
    },
  );

  it("does not adopt a legacy folder another workspace records", () => {
    const { id } = writeLegacySandboxRecord("Shared Box");
    const owner = storage.createWorkspace({
      name: "Owner",
      runtime: "sandbox",
      hostMount: "~/sandbox/shared-box",
    } as CreateWorkspaceRequest);
    const folder = join(isolatedHome, "sandbox", "shared-box");
    mkdirSync(folder, { recursive: true });
    writeFileSync(join(folder, "keep.txt"), "owned");

    const migrated = new Storage(dataDir, { migrateWorkspaceFolders: true });

    expect(owner.hostMount).toBe("~/sandbox/shared-box");
    expect(migrated.getWorkspace(id)?.hostMount).toBe(`~/sandbox/shared-box-${id}`);
    expect(readFileSync(join(folder, "keep.txt"), "utf-8")).toBe("owned");
  });

  it("never adopts a symlink planted at the legacy sandbox path", () => {
    const { id } = writeLegacySandboxRecord("Symlink Box");
    const elsewhere = mkdtempSync(join(tmpdir(), "sandbox-legacy-link-"));
    try {
      mkdirSync(join(isolatedHome, "sandbox"), { recursive: true });
      const link = join(isolatedHome, "sandbox", "symlink-box");
      symlinkSync(elsewhere, link);

      const migrated = new Storage(dataDir, { migrateWorkspaceFolders: true });

      expect(migrated.getWorkspace(id)?.hostMount).toBe(`~/sandbox/symlink-box-${id}`);
      expect(lstatSync(link).isSymbolicLink()).toBe(true);
      expect(readdirSync(elsewhere)).toEqual([]);
      expect(statSync(join(isolatedHome, "sandbox", `symlink-box-${id}`)).isDirectory()).toBe(true);
    } finally {
      rmSync(elsewhere, { recursive: true, force: true });
    }
  });

  it("recreates a missing default ~/sandbox folder stored by a 63-65 sandbox record, owner-only", () => {
    const ws = storage.createWorkspace({ name: "Missing Default", runtime: "sandbox" });
    const folder = join(isolatedHome, "sandbox", "missing-default");
    rmSync(join(isolatedHome, "sandbox"), { recursive: true, force: true });

    const migrated = new Storage(dataDir, { migrateWorkspaceFolders: true });

    expect(migrated.getWorkspace(ws.id)?.hostMount).toBe("~/sandbox/missing-default");
    expect(lstatSync(folder).isDirectory()).toBe(true);
    expect(statSync(folder).mode & 0o777).toBe(0o700);
    expect(statSync(join(isolatedHome, "sandbox")).mode & 0o777).toBe(0o700);
  });

  it("recreates a missing legacy untruncated default folder stored by a 63-65 record", () => {
    const slug = `old-${"b".repeat(70)}`;
    const ws = storage.createWorkspace({ name: `Old ${"b".repeat(70)}`, runtime: "host" });
    const recordPath = workspaceFilePath(ws.id);
    const raw = JSON.parse(readFileSync(recordPath, "utf-8")) as Record<string, unknown>;
    raw.runtime = "sandbox";
    raw.hostMount = `~/sandbox/${slug}`;
    writeFileSync(recordPath, JSON.stringify(raw, null, 2));

    const migrated = new Storage(dataDir, { migrateWorkspaceFolders: true });

    expect(migrated.getWorkspace(ws.id)?.hostMount).toBe(`~/sandbox/${slug}`);
    expect(lstatSync(join(isolatedHome, "sandbox", slug)).isDirectory()).toBe(true);
    expect(statSync(join(isolatedHome, "sandbox", slug)).mode & 0o777).toBe(0o700);
  });

  it("starts with ~/sandbox symlinked to a folder, creating the missing workspace folder inside it", () => {
    const ws = storage.createWorkspace({ name: "Linked Default", runtime: "sandbox" });
    const target = mkdtempSync(join(tmpdir(), "sandbox-link-target-"));
    try {
      chmodSync(target, 0o755);
      rmSync(join(isolatedHome, "sandbox"), { recursive: true, force: true });
      const link = join(isolatedHome, "sandbox");
      symlinkSync(target, link);
      const linkMode = lstatSync(link).mode & 0o777;

      const migrated = new Storage(dataDir, { migrateWorkspaceFolders: true });

      expect(migrated.getWorkspace(ws.id)?.hostMount).toBe("~/sandbox/linked-default");
      const folder = join(target, "linked-default");
      expect(lstatSync(folder).isSymbolicLink()).toBe(false);
      expect(statSync(folder).isDirectory()).toBe(true);
      expect(statSync(folder).mode & 0o777).toBe(0o700);
      expect(lstatSync(link).isSymbolicLink()).toBe(true);
      expect(lstatSync(link).mode & 0o777).toBe(linkMode);
      expect(statSync(target).mode & 0o777).toBe(0o755);
    } finally {
      rmSync(target, { recursive: true, force: true });
    }
  });

  it("logs and skips a default folder that cannot be created, still repairing others and starting", () => {
    const blocked = storage.createWorkspace({ name: "Blocked Default", runtime: "sandbox" });
    const healthy = storage.createWorkspace({ name: "Healthy Default", runtime: "sandbox" });
    const blockedFolder = join(isolatedHome, "sandbox", "blocked-default");
    rmSync(blockedFolder, { recursive: true, force: true });
    writeFileSync(blockedFolder, "not a folder");
    rmSync(join(isolatedHome, "sandbox", "healthy-default"), { recursive: true, force: true });

    const writes: string[] = [];
    const stderrSpy = vi.spyOn(process.stderr, "write").mockImplementation(((
      chunk: string | Uint8Array,
    ) => {
      writes.push(typeof chunk === "string" ? chunk : Buffer.from(chunk).toString("utf8"));
      return true;
    }) as typeof process.stderr.write);
    try {
      const migrated = new Storage(dataDir, { migrateWorkspaceFolders: true });

      expect(migrated.getWorkspace(blocked.id)?.hostMount).toBe("~/sandbox/blocked-default");
      expect(readFileSync(blockedFolder, "utf-8")).toBe("not a folder");
      expect(statSync(join(isolatedHome, "sandbox", "healthy-default")).isDirectory()).toBe(true);
      expect(statSync(join(isolatedHome, "sandbox", "healthy-default")).mode & 0o777).toBe(0o700);

      const failedLogs = writes
        .join("")
        .trim()
        .split("\n")
        .filter(Boolean)
        .map((line) => JSON.parse(line) as Record<string, unknown>)
        .filter((entry) => entry.event === "workspace_store.sandbox_folder_migration.failed");
      expect(failedLogs).toHaveLength(1);
      expect(failedLogs[0]).toMatchObject({
        level: "error",
        workspaceFilePath: workspaceFilePath(blocked.id),
      });
    } finally {
      stderrSpy.mockRestore();
    }
  });

  it("does not recreate a missing custom folder under ~/sandbox", () => {
    const ws = storage.createWorkspace({
      name: "Custom Sandbox",
      runtime: "sandbox",
      hostMount: "~/sandbox/elsewhere",
    } as CreateWorkspaceRequest);
    rmSync(join(isolatedHome, "sandbox"), { recursive: true, force: true });

    const migrated = new Storage(dataDir, { migrateWorkspaceFolders: true });

    expect(migrated.getWorkspace(ws.id)?.hostMount).toBe("~/sandbox/elsewhere");
    expect(existsSync(join(isolatedHome, "sandbox", "elsewhere"))).toBe(false);
  });

  it.each(["after_temp_write", "after_temp_fsync", "before_rename", "after_rename"] as const)(
    "preserves the original sandbox workspace file after a %s hostMount fill failure",
    (faultPhase) => {
      const ws = storage.createWorkspace({
        name: "Atomic Fill",
        runtime: "host",
      } as CreateWorkspaceRequest);
      const path = workspaceFilePath(ws.id);
      const raw = JSON.parse(readFileSync(path, "utf-8")) as Record<string, unknown>;
      raw.runtime = "sandbox";
      raw.futureField = "keep-me";
      delete raw.hostMount;
      const original = JSON.stringify(raw, null, 2);
      writeFileSync(path, original, { mode: 0o600 });

      const configStore = new ConfigStore(dataDir);

      const faulty = new WorkspaceStore(configStore, undefined, {
        faultInjector(phase: AtomicWriteStep) {
          if (phase === faultPhase) throw new Error(`injected ${phase}`);
        },
      });

      expect(() => faulty.migrateMissingHostMounts()).toThrow(`injected ${faultPhase}`);
      expect(readFileSync(path, "utf-8")).toBe(original);
      expect(existsSync(join(isolatedHome, "sandbox", "atomic-fill"))).toBe(false);
      expect(
        readdirSync(configStore.getWorkspacesDir()).filter((name) => name.endsWith(".tmp")),
      ).toEqual([]);

      const recovered = new WorkspaceStore(configStore);
      recovered.migrateMissingHostMounts();
      expect(recovered.getWorkspace(ws.id)?.hostMount).toBe("~/sandbox/atomic-fill");
      expect(JSON.parse(readFileSync(path, "utf-8"))).toEqual({
        ...raw,
        hostMount: "~/sandbox/atomic-fill",
      });
    },
  );
});

// ─── GondolinManager lifecycle with secrets ───

describe("GondolinManager secret forwarding", () => {
  it("passes secrets through to factory", async () => {
    const factoryArgs: VmFactoryOptions[] = [];
    const factory: VmFactory = async (options) => {
      factoryArgs.push(options);
      return createMockVm();
    };

    const manager = new GondolinManager(factory);
    const workspace: Workspace = {
      id: "ws-sec",
      name: "Secret Test",
      runtime: "sandbox",
      sandboxConfig: { allowedHosts: ["api.anthropic.com"] },
      createdAt: Date.now(),
      updatedAt: Date.now(),
    };

    const secrets = {
      ANTHROPIC_API_KEY: { value: "sk-ant-xxx", hosts: ["api.anthropic.com"] },
    };

    await manager.ensureWorkspaceVm(workspace, "/tmp/ws", () => [], secrets);

    expect(factoryArgs).toHaveLength(1);
    expect(factoryArgs[0].secrets).toEqual(secrets);
    expect(factoryArgs[0].allowedHosts).toEqual(["api.anthropic.com"]);

    await manager.stopAll();
  });

  it("passes a named guest workspace mount when provided", async () => {
    const factoryArgs: VmFactoryOptions[] = [];
    const factory: VmFactory = async (options) => {
      factoryArgs.push(options);
      return createMockVm();
    };

    const manager = new GondolinManager(factory);
    const workspace: Workspace = {
      id: "ws-guest-path",
      name: "Guest Path",
      runtime: "sandbox",
      createdAt: Date.now(),
      updatedAt: Date.now(),
    };

    await manager.ensureWorkspaceVm(
      workspace,
      "/tmp/ws",
      () => [],
      undefined,
      undefined,
      "/workspace/guest-path",
    );

    expect(factoryArgs[0].guestWorkspacePath).toBe("/workspace/guest-path");

    await manager.stopAll();
  });

  it("works without secrets", async () => {
    const factoryArgs: VmFactoryOptions[] = [];
    const factory: VmFactory = async (options) => {
      factoryArgs.push(options);
      return createMockVm();
    };

    const manager = new GondolinManager(factory);
    const workspace: Workspace = {
      id: "ws-nosec",
      name: "No Secrets",
      runtime: "sandbox",
      createdAt: Date.now(),
      updatedAt: Date.now(),
    };

    await manager.ensureWorkspaceVm(workspace, "/tmp/ws", () => []);

    expect(factoryArgs[0].secrets).toBeUndefined();
    expect(factoryArgs[0].allowedHosts).toBeUndefined(); // Gondolin default allow-all

    await manager.stopAll();
  });
});

// ─── Sandbox tool operations integration ───

describe("Sandbox tool operations with mock VM", () => {
  const localCwd = "/Users/test/workspace/project";

  it("bash ops: exec routes to VM with correct guest path", async () => {
    const vm = createMockVm();
    const ops = createGondolinBashOps(vm, localCwd);

    const chunks: Buffer[] = [];
    await ops.exec("echo hello", localCwd, {
      onData: (data) => chunks.push(data),
    });

    expect(vm.exec).toHaveBeenCalledOnce();
    const call = (vm.exec as ReturnType<typeof vi.fn>).mock.calls[0];
    expect(call[0]).toEqual(["/bin/bash", "-lc", "echo hello"]);
    expect(call[1].cwd).toBe("/workspace");
  });

  it("read ops: readFile maps host path to guest", async () => {
    const readFile = vi.fn(async () => Buffer.from("file content"));
    const vm: GondolinVm = {
      fs: {
        access: vi.fn(async () => undefined),
        mkdir: vi.fn(async () => undefined),
        readFile,
        writeFile: vi.fn(async () => undefined),
      },
      exec: vi.fn(() => createMockProcess({ stdout: "file content" })),
    };
    const ops = createGondolinReadOps(vm, localCwd);

    const result = await ops.readFile(`${localCwd}/src/main.ts`);
    expect(result.toString()).toBe("file content");
    expect(readFile).toHaveBeenCalledWith("/workspace/src/main.ts");
  });

  it("read ops: access throws on non-existent file", async () => {
    const vm: GondolinVm = {
      fs: {
        access: vi.fn(async () => {
          throw new Error(
            "failed to access guest file '/workspace/missing.txt': ENOENT: no such file or directory",
          );
        }),
        mkdir: vi.fn(async () => undefined),
        readFile: vi.fn(async () => Buffer.from("")),
        writeFile: vi.fn(async () => undefined),
      },
      exec: vi.fn(() => createMockProcess({ exitCode: 1 })),
    };
    const ops = createGondolinReadOps(vm, localCwd);

    await expect(ops.access(`${localCwd}/missing.txt`)).rejects.toThrow(/ENOENT/);
  });

  it("write ops: writeFile uses Gondolin fs", async () => {
    const vm = createMockVm();
    const ops = createGondolinWriteOps(vm, localCwd);

    await ops.writeFile(`${localCwd}/output.txt`, "hello world");

    expect(vm.fs.mkdir).toHaveBeenCalledWith("/workspace", { recursive: true });
    expect(vm.fs.writeFile).toHaveBeenCalledWith("/workspace/output.txt", "hello world", {
      encoding: "utf8",
    });
  });

  it("write ops: mkdir maps to guest path", async () => {
    const vm = createMockVm();
    const ops = createGondolinWriteOps(vm, localCwd);

    await ops.mkdir(`${localCwd}/new/dir`);

    expect(vm.fs.mkdir).toHaveBeenCalledWith("/workspace/new/dir", { recursive: true });
  });

  it("edit ops: readFile and writeFile delegate correctly", async () => {
    const readFile = vi.fn(async () => Buffer.from("original content"));
    const writeFile = vi.fn(async () => undefined);
    const vm: GondolinVm = {
      fs: {
        access: vi.fn(async () => undefined),
        mkdir: vi.fn(async () => undefined),
        readFile,
        writeFile,
      },
      exec: vi.fn((args: string[]) => {
        if (args[0] === "/bin/cat") {
          return createMockProcess({ stdout: "original content" });
        }
        return createMockProcess();
      }),
    };
    const ops = createGondolinEditOps(vm, localCwd);

    const content = await ops.readFile(`${localCwd}/file.ts`);
    expect(readFile).toHaveBeenCalledWith("/workspace/file.ts");
    expect(content.toString()).toBe("original content");

    // writeFile should work
    await ops.writeFile(`${localCwd}/file.ts`, "modified content");
    expect(writeFile).toHaveBeenCalledWith("/workspace/file.ts", "modified content", {
      encoding: "utf8",
    });
  });
});

// ─── QEMU availability check ───

describe("isQemuAvailable", () => {
  it("returns a boolean", async () => {
    const result = await isQemuAvailable();
    expect(typeof result).toBe("boolean");
  });
});
