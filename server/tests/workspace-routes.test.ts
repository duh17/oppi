import { execFileSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";

import { describe, expect, it, vi } from "vitest";

import { createRouteHelpers } from "../src/routes/http.js";
import type { RouteContext } from "../src/routes/types.js";
import { createWorkspaceRoutes } from "../src/routes/workspaces.js";
import type {
  GitGraphResponse,
  Session,
  Workspace,
  WorkspaceReviewDiffResponse,
  WorkspaceWorktree,
} from "../src/types.js";
import {
  createWorkspaceWorktree,
  hasManagedWorkspaceWorktreeDirectory,
  workspaceHasPendingWorktreeClaim,
} from "../src/worktrees.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";

function git(cwd: string, args: string[]): string {
  return execFileSync("git", args, { cwd, encoding: "utf8" }).trim();
}

function installStaleWorktreeList(bin: string, cwd: string, stateDir: string): void {
  const realGit = execFileSync("/bin/sh", ["-c", "command -v git"], { encoding: "utf8" }).trim();
  const state = JSON.stringify(stateDir);
  writeFileSync(
    join(bin, "git"),
    `#!/bin/sh
expected=${JSON.stringify(cwd)}
expected_p=$(cd "$expected" && pwd -P)
pwd_p=$(pwd -P)
if [ "$pwd_p" = "$expected_p" ] && [ "$1" = "worktree" ] && [ "$2" = "list" ]; then
  nfile=${state}/list-count
  n=$(cat "$nfile" 2>/dev/null || echo 0)
  n=$((n + 1))
  printf '%s\n' "$n" > "$nfile"
  if [ "$n" = "1" ]; then
    touch ${state}/list-started
    while [ ! -f ${state}/release-list ]; do
      sleep 0.02
    done
    cat ${state}/porcelain-snapshot > ${state}/list-stdout
    cat ${state}/porcelain-snapshot
    exit 0
  fi
fi
exec ${JSON.stringify(realGit)} "$@"
`,
  );
  chmodSync(join(bin, "git"), 0o755);
}

function installHeldWorktreeAdd(bin: string, cwd: string, stateDir: string): void {
  const realGit = execFileSync("/bin/sh", ["-c", "command -v git"], { encoding: "utf8" }).trim();
  const state = JSON.stringify(stateDir);
  writeFileSync(
    join(bin, "git"),
    `#!/bin/sh
expected=${JSON.stringify(cwd)}
expected_p=$(cd "$expected" && pwd -P)
pwd_p=$(pwd -P)
if [ "$pwd_p" = "$expected_p" ] && [ "$1" = "worktree" ] && [ "$2" = "add" ]; then
  touch ${state}/add-started
  while [ ! -f ${state}/release-add ]; do
    sleep 0.02
  done
fi
exec ${JSON.stringify(realGit)} "$@"
`,
  );
  chmodSync(join(bin, "git"), 0o755);
}

function installHeldCheckRefFormat(bin: string, cwd: string, stateDir: string): void {
  const realGit = execFileSync("/bin/sh", ["-c", "command -v git"], { encoding: "utf8" }).trim();
  const state = JSON.stringify(stateDir);
  writeFileSync(
    join(bin, "git"),
    `#!/bin/sh
expected=${JSON.stringify(cwd)}
expected_p=$(cd "$expected" && pwd -P)
pwd_p=$(pwd -P)
if [ "$pwd_p" = "$expected_p" ] && [ "$1" = "check-ref-format" ]; then
  touch ${state}/check-ref-started
  while [ ! -f ${state}/release-check-ref ]; do
    sleep 0.02
  done
fi
exec ${JSON.stringify(realGit)} "$@"
`,
  );
  chmodSync(join(bin, "git"), 0o755);
}

/**
 * A repository whose README is committed, then changed: one changed file.
 *
 * The changed text is longer than "initial\n" on purpose. Git's index caches a file's size and
 * ctime/mtime, and this git compares the times in whole seconds: a rewrite of the same size in
 * the same second as `git add` reads as unchanged once the index is written again a second
 * later, because the entry is no longer racily clean and git trusts the cached stat.
 */
function repoWithChangedReadme(prefix: string): string {
  const root = mkdtempSync(join(tmpdir(), prefix));
  git(root, ["init", "--initial-branch=main"]);
  git(root, ["config", "user.email", "oppi-test@example.invalid"]);
  git(root, ["config", "user.name", "Oppi Test"]);
  writeFileSync(join(root, "README.md"), "initial\n");
  git(root, ["add", "README.md"]);
  git(root, ["commit", "-m", "initial"]);
  writeFileSync(join(root, "README.md"), "changed by the test\n");
  return root;
}

/** The catalog routes of one workspace in `root`, and what they announce. */
function catalogRoutes(root: string) {
  const workspace: Workspace = {
    id: "ws-1",
    name: "Default",
    hostMount: root,
    systemPromptMode: "append",
    createdAt: Date.now(),
    updatedAt: Date.now(),
  };
  const emitWorkspaceGitChanged = vi.fn();
  const ctx = {
    storage: {
      listWorkspaces: vi.fn(() => [workspace]),
      listWorkspaceSessionSummarySnapshots: vi.fn(() => []),
      getWorkspace: vi.fn(() => workspace),
    },
    sessionRuntimes: {
      getActiveSessionIds: vi.fn(() => new Set<string>()),
      getActiveSession: vi.fn(() => undefined),
    },
    appEvents: { emitWorkspaceGitChanged },
  } as unknown as RouteContext;
  const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
  const read = async (path: string, query = ""): Promise<unknown> => {
    const res = makeResponse();
    await dispatch({
      method: "GET",
      path,
      url: new URL(`http://localhost${path}${query}`),
      req: {} as never,
      res: res as never,
    });
    return JSON.parse(res.body);
  };
  const catalogGitSummary = async (): Promise<unknown> => {
    const body = (await read("/workspaces", "?includeGitSummary=true")) as {
      summaries: Array<{ gitSummary?: unknown }>;
    };
    return body.summaries[0].gitSummary;
  };
  return { read, catalogGitSummary, emitWorkspaceGitChanged };
}

function gitSummary(changedCount: number) {
  return { isGitRepo: true, changedCount, ahead: null, behind: null };
}

function makeRouteSession(id: string, overrides: Partial<Session> = {}): Session {
  return {
    id,
    workspaceId: "ws-1",
    status: "ready",
    createdAt: 0,
    lastActivity: 0,
    messageCount: 0,
    tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    cost: 0,
    ...overrides,
  };
}

describe("workspaces module", () => {
  it("handles GET /workspaces in isolation", async () => {
    const ctx = {
      storage: {
        listWorkspaces: vi.fn(() => [{ id: "ws-1", name: "Default" }]),
        listWorkspaceSessionSummarySnapshots: vi.fn(() => [
          {
            workspaceId: "ws-1",
            activeCount: 1,
            stoppedCount: 2,
            hasErrorRoot: false,
            latestActivity: 1_700_000_000_000,
          },
        ]),
      },
      gate: { getPendingForUser: vi.fn(() => []) },
      sessions: { getActiveSessionIds: vi.fn(() => []) },
      sessionRuntimes: {
        getActiveSessionIds: vi.fn(() => new Set<string>()),
        getActiveSession: vi.fn(() => undefined),
        getPendingUIRequestMessages: vi.fn(() => []),
      },
    } as unknown as RouteContext;

    const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
    const res = makeResponse();

    const handled = await dispatch({
      method: "GET",
      path: "/workspaces",
      url: new URL("http://localhost/workspaces"),
      req: {} as never,
      res: res as never,
    });

    expect(handled).toBe(true);
    expect(res.statusCode).toBe(200);

    const body = JSON.parse(res.body) as {
      workspaces: unknown[];
      summaries: Array<{ workspaceId: string; activeCount: number; stoppedCount: number }>;
    };
    expect(body.workspaces).toHaveLength(1);
    expect(body.summaries).toEqual([
      expect.objectContaining({ workspaceId: "ws-1", activeCount: 1, stoppedCount: 2 }),
    ]);
  });

  it("includes compact git summaries only when requested", async () => {
    const root = repoWithChangedReadme("oppi-workspace-catalog-git-");
    try {
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      const ctx = {
        storage: {
          listWorkspaces: vi.fn(() => [workspace]),
          listWorkspaceSessionSummarySnapshots: vi.fn(() => []),
          getWorkspace: vi.fn(() => workspace),
        },
        sessionRuntimes: {
          getActiveSessionIds: vi.fn(() => new Set<string>()),
          getActiveSession: vi.fn(() => undefined),
        },
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());

      const defaultRes = makeResponse();
      await dispatch({
        method: "GET",
        path: "/workspaces",
        url: new URL("http://localhost/workspaces"),
        req: {} as never,
        res: defaultRes as never,
      });
      expect(JSON.parse(defaultRes.body).summaries[0].gitSummary).toBeUndefined();

      const gitRes = makeResponse();
      await dispatch({
        method: "GET",
        path: "/workspaces",
        url: new URL("http://localhost/workspaces?includeGitSummary=true"),
        req: {} as never,
        res: gitRes as never,
      });
      expect(JSON.parse(gitRes.body).summaries[0].gitSummary).toEqual({
        isGitRepo: true,
        changedCount: 1,
        ahead: null,
        behind: null,
      });

      const compactRes = makeResponse();
      await dispatch({
        method: "GET",
        path: "/workspaces/ws-1/git/summary",
        url: new URL("http://localhost/workspaces/ws-1/git/summary"),
        req: {} as never,
        res: compactRes as never,
      });
      expect(JSON.parse(compactRes.body)).toEqual({
        isGitRepo: true,
        changedCount: 1,
        ahead: null,
        behind: null,
      });
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it("answers the catalog with the newest held Git summary, then announces what git status finds", async () => {
    const root = repoWithChangedReadme("oppi-workspace-catalog-held-");
    try {
      const { read, catalogGitSummary, emitWorkspaceGitChanged } = catalogRoutes(root);

      // The first catalog has no summary to hold yet, so it waits for git status.
      expect(await catalogGitSummary()).toEqual(gitSummary(1));
      // A client reads one workspace's summary after a session's edit.
      writeFileSync(join(root, "NOTES.md"), "session edit\n");
      expect(await read("/workspaces/ws-1/git/summary")).toEqual(gitSummary(2));

      writeFileSync(join(root, "OTHER.md"), "edit outside Oppi\n");
      // The held summary, which is the client's read, answers: git status now would count 3.
      expect(await catalogGitSummary()).toEqual(gitSummary(2));
      expect(emitWorkspaceGitChanged).not.toHaveBeenCalled();

      // The catalog's own look at the folder finds the edit and tells clients.
      await vi.waitFor(() => expect(emitWorkspaceGitChanged).toHaveBeenCalledWith("ws-1"), {
        timeout: 10_000,
      });
      expect(emitWorkspaceGitChanged).toHaveBeenCalledTimes(1);
      expect(await catalogGitSummary()).toEqual(gitSummary(3));
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it("waits for a workspace's Git summary only on its first probe, then looks in the background", async () => {
    const root = repoWithChangedReadme("oppi-workspace-catalog-failed-");
    try {
      const { catalogGitSummary, emitWorkspaceGitChanged } = catalogRoutes(root);
      // git status fails on this folder, as it times out on a busy machine.
      const index = join(root, ".git", "index");
      const intact = readFileSync(index);
      writeFileSync(index, "not an index");
      expect(await catalogGitSummary()).toBeUndefined();

      // The folder could be read now, but the catalog no longer waits for it: it
      // answers without the counts and looks again in the background.
      writeFileSync(index, intact);
      // Put the restored index's mtime past the change's stat second, as waiting a second
      // would: git then trusts its cached stat instead of treating the entry as racily clean.
      // The test exercises that path without depending on the second in which it runs.
      const later = new Date(Date.now() + 2_000);
      utimesSync(index, later, later);
      expect(await catalogGitSummary()).toBeUndefined();
      // The look that finds the first summary tells clients.
      await vi.waitFor(() => expect(emitWorkspaceGitChanged).toHaveBeenCalledWith("ws-1"), {
        timeout: 10_000,
      });
      expect(await catalogGitSummary()).toEqual(gitSummary(1));
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it.each([
    ["select", { options: ["Allow once", "Deny"] }],
    ["editor", { prefill: "draft" }],
  ])("marks workspace summaries with a pending mirror %s dialog", async (method, extra) => {
    const workspace = { id: "ws-1", name: "Default" };
    const session = {
      id: "mirror-1",
      workspaceId: "ws-1",
      status: "busy",
      createdAt: 1,
      lastActivity: 2,
      messageCount: 0,
      tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      cost: 0,
    };
    const ctx = {
      storage: {
        listWorkspaces: vi.fn(() => [workspace]),
        listWorkspaceSessionSummarySnapshots: vi.fn(() => [
          {
            workspaceId: "ws-1",
            activeCount: 1,
            stoppedCount: 0,
            hasErrorRoot: false,
            latestActivity: 2,
          },
        ]),
      },
      sessions: {
        getActiveSessionIds: vi.fn(() => new Set<string>()),
      },
      sessionRuntimes: {
        getActiveSessionIds: vi.fn(() => new Set(["mirror-1"])),
        getActiveSession: vi.fn((sessionId: string) =>
          sessionId === "mirror-1" ? session : undefined,
        ),
        getPendingUIRequestMessages: vi.fn((sessionId: string) =>
          sessionId === "mirror-1"
            ? [
                {
                  type: "extension_ui_request",
                  id: "ui-1",
                  sessionId,
                  method,
                  title: "Remote access",
                  ...extra,
                },
              ]
            : [],
        ),
      },
    } as unknown as RouteContext;

    const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
    const res = makeResponse();

    const handled = await dispatch({
      method: "GET",
      path: "/workspaces",
      url: new URL("http://localhost/workspaces"),
      req: {} as never,
      res: res as never,
    });

    expect(handled).toBe(true);
    expect(res.statusCode).toBe(200);

    const body = JSON.parse(res.body) as {
      summaries: Array<{ workspaceId: string; hasAttention: boolean }>;
    };
    expect(body.summaries).toEqual([
      expect.objectContaining({ workspaceId: "ws-1", hasAttention: true }),
    ]);
  });

  it("includes session counts in GET /workspaces/:id/worktrees", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-worktree-route-counts-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-worktree-route-data-"));
    try {
      git(root, ["init", "--initial-branch=main"]);
      git(root, ["config", "user.email", "oppi-test@example.invalid"]);
      git(root, ["config", "user.name", "Oppi Test"]);
      writeFileSync(join(root, "README.md"), "main checkout\n");
      git(root, ["add", "README.md"]);
      git(root, ["commit", "-m", "initial"]);

      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      const stored = makeRouteSession("stored-main");
      const activeDuplicate = makeRouteSession("stored-main");
      const activeOnly = makeRouteSession("active-main");
      const taskRecord = makeRouteSession("task-main", {
        runtime: "pi-tui",
        name: "Agent#12345678",
      });
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
          listAllWorkspaceSessionSnapshots: vi.fn(() => [stored, taskRecord]),
        },
        sessionRuntimes: {
          getActiveSessionIds: vi.fn(() => new Set(["stored-main", "active-main"])),
          getActiveSession: vi.fn((sessionId: string) => {
            if (sessionId === "stored-main") return activeDuplicate;
            if (sessionId === "active-main") return activeOnly;
            return undefined;
          }),
        },
      } as unknown as RouteContext;

      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();

      const handled = await dispatch({
        method: "GET",
        path: "/workspaces/ws-1/worktrees",
        url: new URL("http://localhost/workspaces/ws-1/worktrees"),
        req: {} as never,
        res: res as never,
      });

      expect(handled).toBe(true);
      expect(res.statusCode).toBe(200);
      const body = JSON.parse(res.body) as {
        worktrees: Array<{ id: string; sessionCount?: number }>;
      };
      expect(body.worktrees.find((worktree) => worktree.id === "main")?.sessionCount).toBe(2);
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("creates data-dir worktrees through POST /workspaces/:id/worktrees", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-worktree-route-create-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-worktree-route-create-data-"));
    try {
      git(root, ["init", "--initial-branch=main"]);
      git(root, ["config", "user.email", "oppi-test@example.invalid"]);
      git(root, ["config", "user.name", "Oppi Test"]);
      writeFileSync(join(root, "README.md"), "main checkout\n");
      git(root, ["add", "README.md"]);
      git(root, ["commit", "-m", "initial"]);

      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
          listAllWorkspaceSessionSnapshots: vi.fn(() => []),
        },
        sessionRuntimes: {
          getActiveSessionIds: vi.fn(() => new Set<string>()),
          getActiveSession: vi.fn(() => undefined),
        },
      } as unknown as RouteContext;

      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();

      const handled = await dispatch({
        method: "POST",
        path: "/workspaces/ws-1/worktrees",
        url: new URL("http://localhost/workspaces/ws-1/worktrees"),
        req: makeRequest({ branch: "feature/route-create" }) as never,
        res: res as never,
      });

      expect(handled).toBe(true);
      expect(res.statusCode).toBe(201);
      const body = JSON.parse(res.body) as { worktree: { path: string; managedByOppi?: boolean } };
      expect(body.worktree.path.startsWith(realpathSync(join(dataDir, "worktrees", "ws-1")))).toBe(
        true,
      );
      expect(body.worktree.managedByOppi).toBe(true);
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("stops the workspace VM when deleting a workspace", async () => {
    const deleteWorkspace = vi.fn(() => true);
    const stopWorkspaceVm = vi.fn(async () => undefined);
    const ctx = {
      storage: {
        getWorkspace: vi.fn(() => undefined),
        deleteWorkspace,
      },
      stopWorkspaceVm,
    } as unknown as RouteContext;
    const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
    const res = makeResponse();

    const handled = await dispatch({
      method: "DELETE",
      path: "/workspaces/ws-1",
      url: new URL("http://localhost/workspaces/ws-1"),
      req: {} as never,
      res: res as never,
    });

    expect(handled).toBe(true);
    expect(res.statusCode).toBe(200);
    expect(JSON.parse(res.body)).toEqual({ ok: true });
    expect(deleteWorkspace).toHaveBeenCalledWith("ws-1");
    expect(stopWorkspaceVm).toHaveBeenCalledWith("ws-1");
  });

  it("tells apps when a workspace is created, changed or deleted, and not when nothing changed", async () => {
    const hostMount = mkdtempSync(join(tmpdir(), "oppi-workspace-events-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-workspace-events-data-"));
    try {
      const workspace = { id: "ws-new", name: "garden", hostMount, runtime: "host" } as Workspace;
      let exists = false;
      const emitWorkspacesChanged = vi.fn();
      const ctx = {
        storage: {
          getDataDir: () => dataDir,
          getWorkspace: vi.fn((id: string) =>
            exists && id === workspace.id ? workspace : undefined,
          ),
          createWorkspace: vi.fn(() => {
            exists = true;
            return workspace;
          }),
          updateWorkspace: vi.fn(() => workspace),
          deleteWorkspace: vi.fn(() => {
            const deleted = exists;
            exists = false;
            return deleted;
          }),
        },
        appEvents: { emitWorkspacesChanged },
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const send = async (method: string, path: string, body?: unknown) => {
        const res = makeResponse();
        await dispatch({
          method,
          path,
          url: new URL(`http://localhost${path}`),
          req: (body === undefined ? {} : makeRequest(body)) as never,
          res: res as never,
        });
        return res.statusCode;
      };

      expect(await send("POST", "/workspaces", { name: "garden", hostMount })).toBe(201);
      expect(emitWorkspacesChanged).toHaveBeenCalledTimes(1);
      expect(await send("PUT", "/workspaces/ws-new", { name: "garden-site" })).toBe(200);
      expect(emitWorkspacesChanged).toHaveBeenCalledTimes(2);
      expect(await send("DELETE", "/workspaces/ws-new")).toBe(200);
      expect(emitWorkspacesChanged).toHaveBeenCalledTimes(3);

      // Gone already, or never there: nothing changed, so nobody hears of it.
      expect(await send("DELETE", "/workspaces/ws-new")).toBe(200);
      expect(await send("PUT", "/workspaces/ws-new", { name: "x" })).toBe(404);
      expect(await send("POST", "/workspaces", {})).toBe(400);
      expect(emitWorkspacesChanged).toHaveBeenCalledTimes(3);
    } finally {
      rmSync(hostMount, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("blocks workspace deletion while Oppi-managed worktrees exist", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-worktree-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-worktree-data-"));
    try {
      git(root, ["init", "--initial-branch=main"]);
      git(root, ["config", "user.email", "oppi-test@example.invalid"]);
      git(root, ["config", "user.name", "Oppi Test"]);
      writeFileSync(join(root, "README.md"), "main checkout\n");
      git(root, ["add", "README.md"]);
      git(root, ["commit", "-m", "initial"]);
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      const worktree = await createWorkspaceWorktree(
        workspace,
        { branch: "feature/delete-block" },
        { dataDir },
      );
      const deleteWorkspace = vi.fn();
      const stopWorkspaceVm = vi.fn(async () => undefined);
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
          deleteWorkspace,
        },
        stopWorkspaceVm,
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();

      const handled = await dispatch({
        method: "DELETE",
        path: "/workspaces/ws-1",
        url: new URL("http://localhost/workspaces/ws-1"),
        req: {} as never,
        res: res as never,
      });

      expect(handled).toBe(true);
      expect(res.statusCode).toBe(409);
      expect(JSON.parse(res.body)).toEqual({
        error: "Workspace has Oppi-managed worktrees; remove them before deleting the workspace",
      });
      expect(deleteWorkspace).not.toHaveBeenCalled();
      expect(stopWorkspaceVm).not.toHaveBeenCalled();
      expect(existsSync(worktree.path)).toBe(true);
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("blocks workspace deletion when a managed worktree directory is stale or undiscoverable", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-stale-worktree-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-stale-worktree-data-"));
    try {
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      mkdirSync(join(dataDir, "worktrees", "ws-1", "wt_stale"), { recursive: true });
      const deleteWorkspace = vi.fn();
      const stopWorkspaceVm = vi.fn(async () => undefined);
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
          deleteWorkspace,
        },
        stopWorkspaceVm,
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();

      const handled = await dispatch({
        method: "DELETE",
        path: "/workspaces/ws-1",
        url: new URL("http://localhost/workspaces/ws-1"),
        req: {} as never,
        res: res as never,
      });

      expect(handled).toBe(true);
      expect(res.statusCode).toBe(409);
      expect(JSON.parse(res.body)).toEqual({
        error: "Workspace has Oppi-managed worktrees; remove them before deleting the workspace",
      });
      expect(deleteWorkspace).not.toHaveBeenCalled();
      expect(stopWorkspaceVm).not.toHaveBeenCalled();
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("refuses workspace deletion when create finishes during the catalog await", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-create-landed-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-create-landed-data-"));
    const stateDir = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-create-landed-state-"));
    const bin = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-create-landed-bin-"));
    const previousPath = process.env.PATH;
    try {
      git(root, ["init", "--initial-branch=main"]);
      git(root, ["config", "user.email", "oppi-test@example.invalid"]);
      git(root, ["config", "user.name", "Oppi Test"]);
      writeFileSync(join(root, "README.md"), "main checkout\n");
      git(root, ["add", "README.md"]);
      git(root, ["commit", "-m", "initial"]);
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      writeFileSync(
        join(stateDir, "porcelain-snapshot"),
        execFileSync("git", ["worktree", "list", "--porcelain"], {
          cwd: root,
          encoding: "utf8",
        }),
      );
      installStaleWorktreeList(bin, root, stateDir);
      process.env.PATH = `${bin}${delimiter}${previousPath ?? ""}`;
      const deleteWorkspace = vi.fn(() => true);
      const stopWorkspaceVm = vi.fn(async () => undefined);
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
          deleteWorkspace,
        },
        stopWorkspaceVm,
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();
      const deleting = dispatch({
        method: "DELETE",
        path: "/workspaces/ws-1",
        url: new URL("http://localhost/workspaces/ws-1"),
        req: {} as never,
        res: res as never,
      });
      await vi.waitFor(
        () => {
          expect(existsSync(join(stateDir, "list-started"))).toBe(true);
        },
        { timeout: 10_000 },
      );
      // The create claims its worktree while the delete's catalog read is held, then waits for
      // that read before its add (a listing and an add exclude each other). The delete's re-check
      // after the await must see the claim, which the stale catalog does not.
      const creating = createWorkspaceWorktree(
        workspace,
        { branch: "feature/during-delete" },
        { dataDir },
      );
      await vi.waitFor(() => expect(workspaceHasPendingWorktreeClaim(workspace.id)).toBe(true), {
        timeout: 10_000,
      });
      writeFileSync(join(stateDir, "release-list"), "1");
      expect(await deleting).toBe(true);
      const created = await creating;

      const catalogInput = readFileSync(join(stateDir, "list-stdout"), "utf8");
      expect(catalogInput).not.toContain(created.path);
      expect(existsSync(created.path)).toBe(true);
      expect(res.statusCode).toBe(409);
      expect(JSON.parse(res.body)).toEqual({
        error: "Workspace has Oppi-managed worktrees; remove them before deleting the workspace",
      });
      expect(deleteWorkspace).not.toHaveBeenCalled();
      expect(stopWorkspaceVm).not.toHaveBeenCalled();
    } finally {
      writeFileSync(join(stateDir, "release-list"), "1");
      process.env.PATH = previousPath;
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
      rmSync(stateDir, { recursive: true, force: true });
      rmSync(bin, { recursive: true, force: true });
    }
  });

  it("refuses workspace deletion while a create claim is held and the checkout does not exist yet", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-create-claim-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-create-claim-data-"));
    const stateDir = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-create-claim-state-"));
    const bin = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-create-claim-bin-"));
    const previousPath = process.env.PATH;
    let creating: Promise<WorkspaceWorktree> | undefined;
    try {
      git(root, ["init", "--initial-branch=main"]);
      git(root, ["config", "user.email", "oppi-test@example.invalid"]);
      git(root, ["config", "user.name", "Oppi Test"]);
      writeFileSync(join(root, "README.md"), "main checkout\n");
      git(root, ["add", "README.md"]);
      git(root, ["commit", "-m", "initial"]);
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      installHeldWorktreeAdd(bin, root, stateDir);
      process.env.PATH = `${bin}${delimiter}${previousPath ?? ""}`;
      creating = createWorkspaceWorktree(workspace, { branch: "feature/claim-held" }, { dataDir });
      await vi.waitFor(
        () => {
          expect(existsSync(join(stateDir, "add-started"))).toBe(true);
        },
        { timeout: 10_000 },
      );
      expect(hasManagedWorkspaceWorktreeDirectory(dataDir, workspace.id)).toBe(false);
      const deleteWorkspace = vi.fn(() => true);
      const stopWorkspaceVm = vi.fn(async () => undefined);
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
          deleteWorkspace,
        },
        stopWorkspaceVm,
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();

      const handled = await dispatch({
        method: "DELETE",
        path: "/workspaces/ws-1",
        url: new URL("http://localhost/workspaces/ws-1"),
        req: {} as never,
        res: res as never,
      });

      expect(handled).toBe(true);
      expect(hasManagedWorkspaceWorktreeDirectory(dataDir, workspace.id)).toBe(false);
      expect(res.statusCode).toBe(409);
      expect(JSON.parse(res.body)).toEqual({
        error: "Workspace has Oppi-managed worktrees; remove them before deleting the workspace",
      });
      expect(deleteWorkspace).not.toHaveBeenCalled();
      expect(stopWorkspaceVm).not.toHaveBeenCalled();
      writeFileSync(join(stateDir, "release-add"), "1");
      if (!creating) throw new Error("create did not start");
      const created = await creating;
      expect(existsSync(created.path)).toBe(true);
      expect(deleteWorkspace).not.toHaveBeenCalled();
    } finally {
      writeFileSync(join(stateDir, "release-add"), "1");
      await creating?.catch(() => undefined);
      process.env.PATH = previousPath;
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
      rmSync(stateDir, { recursive: true, force: true });
      rmSync(bin, { recursive: true, force: true });
    }
  });

  it("refuses workspace deletion while create is in flight before its worktree id is claimed", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-unclaimed-create-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-unclaimed-create-data-"));
    const stateDir = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-unclaimed-create-state-"));
    const bin = mkdtempSync(join(tmpdir(), "oppi-workspace-delete-unclaimed-create-bin-"));
    const previousPath = process.env.PATH;
    let creating: Promise<boolean> | undefined;
    try {
      git(root, ["init", "--initial-branch=main"]);
      git(root, ["config", "user.email", "oppi-test@example.invalid"]);
      git(root, ["config", "user.name", "Oppi Test"]);
      writeFileSync(join(root, "README.md"), "main checkout\n");
      git(root, ["add", "README.md"]);
      git(root, ["commit", "-m", "initial"]);
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      installHeldCheckRefFormat(bin, root, stateDir);
      process.env.PATH = `${bin}${delimiter}${previousPath ?? ""}`;
      const deleteWorkspace = vi.fn(() => true);
      const stopWorkspaceVm = vi.fn(async () => undefined);
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
          listAllWorkspaceSessionSnapshots: vi.fn(() => []),
          deleteWorkspace,
        },
        sessionRuntimes: {
          getActiveSessionIds: vi.fn(() => new Set<string>()),
          getActiveSession: vi.fn(() => undefined),
        },
        stopWorkspaceVm,
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const createRes = makeResponse();
      creating = dispatch({
        method: "POST",
        path: "/workspaces/ws-1/worktrees",
        url: new URL("http://localhost/workspaces/ws-1/worktrees"),
        req: makeRequest({ branch: "feature/unclaimed-create" }) as never,
        res: createRes as never,
      });
      await vi.waitFor(
        () => {
          expect(existsSync(join(stateDir, "check-ref-started"))).toBe(true);
        },
        { timeout: 10_000 },
      );
      expect(hasManagedWorkspaceWorktreeDirectory(dataDir, workspace.id)).toBe(false);

      const deleteRes = makeResponse();
      const handled = await dispatch({
        method: "DELETE",
        path: "/workspaces/ws-1",
        url: new URL("http://localhost/workspaces/ws-1"),
        req: {} as never,
        res: deleteRes as never,
      });

      expect(handled).toBe(true);
      expect(hasManagedWorkspaceWorktreeDirectory(dataDir, workspace.id)).toBe(false);
      expect(deleteRes.statusCode).toBe(409);
      expect(JSON.parse(deleteRes.body)).toEqual({
        error: "Workspace has Oppi-managed worktrees; remove them before deleting the workspace",
      });
      expect(deleteWorkspace).not.toHaveBeenCalled();
      expect(stopWorkspaceVm).not.toHaveBeenCalled();

      writeFileSync(join(stateDir, "release-check-ref"), "1");
      expect(await creating).toBe(true);
      expect(createRes.statusCode).toBe(201);
      expect(deleteWorkspace).not.toHaveBeenCalled();
    } finally {
      writeFileSync(join(stateDir, "release-check-ref"), "1");
      await creating?.catch(() => undefined);
      process.env.PATH = previousPath;
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
      rmSync(stateDir, { recursive: true, force: true });
      rmSync(bin, { recursive: true, force: true });
    }
  });

  it("returns 404 for unknown worktree-scoped git status", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-worktree-route-bad-status-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-worktree-route-bad-status-data-"));
    try {
      git(root, ["init", "--initial-branch=main"]);
      git(root, ["config", "user.email", "oppi-test@example.invalid"]);
      git(root, ["config", "user.name", "Oppi Test"]);
      writeFileSync(join(root, "README.md"), "main checkout\n");
      git(root, ["add", "README.md"]);
      git(root, ["commit", "-m", "initial"]);
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
        },
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();

      const handled = await dispatch({
        method: "GET",
        path: "/workspaces/ws-1/git/status",
        url: new URL("http://localhost/workspaces/ws-1/git/status?worktreeId=missing"),
        req: {} as never,
        res: res as never,
      });

      expect(handled).toBe(true);
      expect(res.statusCode).toBe(404);
      expect(JSON.parse(res.body)).toEqual({ error: "Worktree not found" });
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("routes review diffs through the selected session worktree", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-worktree-route-review-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-worktree-route-review-data-"));
    try {
      git(root, ["init", "--initial-branch=main"]);
      git(root, ["config", "user.email", "oppi-test@example.invalid"]);
      git(root, ["config", "user.name", "Oppi Test"]);
      writeFileSync(join(root, "review.swift"), "let value = original\n", "utf8");
      git(root, ["add", "review.swift"]);
      git(root, ["commit", "-m", "initial"]);
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      const worktree = await createWorkspaceWorktree(
        workspace,
        { branch: "feature/review" },
        { dataDir },
      );
      writeFileSync(join(root, "review.swift"), "let value = main\n", "utf8");
      writeFileSync(join(worktree.path, "review.swift"), "let value = worktree\n", "utf8");
      const selectedSession = makeRouteSession("session-worktree", {
        worktreeId: worktree.id,
        changeStats: {
          mutatingToolCalls: 1,
          filesChanged: 1,
          changedFiles: ["review.swift"],
        },
      });
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
          getSession: vi.fn((sessionId: string) =>
            sessionId === selectedSession.id ? selectedSession : undefined,
          ),
        },
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const diffRes = makeResponse();
      await dispatch({
        method: "GET",
        path: "/workspaces/ws-1/git/diff",
        url: new URL(
          "http://localhost/workspaces/ws-1/git/diff?selectedSessionId=session-worktree&path=review.swift",
        ),
        req: {} as never,
        res: diffRes as never,
      });

      expect(diffRes.statusCode).toBe(200);
      const diff = JSON.parse(diffRes.body) as WorkspaceReviewDiffResponse;
      expect(diff.currentText).toBe("let value = worktree\n");
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("graphs the queried worktree's HEAD and lists the worktrees on the first page only", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-worktree-route-graph-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-worktree-route-graph-data-"));
    try {
      git(root, ["init", "--initial-branch=main"]);
      git(root, ["config", "user.email", "oppi-test@example.invalid"]);
      git(root, ["config", "user.name", "Oppi Test"]);
      writeFileSync(join(root, "README.md"), "main checkout\n");
      git(root, ["add", "README.md"]);
      git(root, ["commit", "-m", "initial"]);
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      const worktree = await createWorkspaceWorktree(
        workspace,
        { branch: "feature/graph" },
        { dataDir },
      );
      writeFileSync(join(worktree.path, "feature.txt"), "feature\n");
      git(worktree.path, ["add", "feature.txt"]);
      git(worktree.path, ["commit", "-m", "feature work"]);
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
        },
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const graph = async (query: string): Promise<GitGraphResponse> => {
        const res = makeResponse();
        await dispatch({
          method: "GET",
          path: "/workspaces/ws-1/git/graph",
          url: new URL(`http://localhost/workspaces/ws-1/git/graph?${query}`),
          req: {} as never,
          res: res as never,
        });
        expect(res.statusCode).toBe(200);
        return JSON.parse(res.body) as GitGraphResponse;
      };

      const first = await graph(`worktreeId=${worktree.id}&limit=1`);
      expect(first.commits.map((commit) => commit.message)).toEqual(["feature work"]);
      expect(first.commits[0].refs).toEqual([
        { kind: "branch", name: "feature/graph", isHead: true },
      ]);
      expect(first.hasMore).toBe(true);
      expect(first.worktrees?.map((entry) => entry.branch).sort()).toEqual([
        "feature/graph",
        "main",
      ]);

      const second = await graph(`worktreeId=${worktree.id}&offset=1&limit=1`);
      expect(second.commits.map((commit) => commit.message)).toEqual(["initial"]);
      expect(second.commits[0].refs).toEqual([{ kind: "branch", name: "main" }]);
      expect(second.hasMore).toBe(false);
      expect(second.worktrees).toBeUndefined();
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("removes clean worktrees without deleting stopped session history", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-worktree-route-stopped-history-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-worktree-route-stopped-history-data-"));
    try {
      git(root, ["init", "--initial-branch=main"]);
      git(root, ["config", "user.email", "oppi-test@example.invalid"]);
      git(root, ["config", "user.name", "Oppi Test"]);
      writeFileSync(join(root, "README.md"), "main checkout\n");
      git(root, ["add", "README.md"]);
      git(root, ["commit", "-m", "initial"]);
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      const worktree = await createWorkspaceWorktree(
        workspace,
        { branch: "feature/stopped-history" },
        { dataDir },
      );
      const stoppedSession = makeRouteSession("stopped-worktree", {
        status: "stopped",
        worktreeId: worktree.id,
      });
      const listSnapshots = vi.fn(() => [stoppedSession]);
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
          listAllWorkspaceSessionSnapshots: listSnapshots,
        },
        sessionRuntimes: {
          getActiveSessionIds: vi.fn(() => new Set<string>()),
          getActiveSession: vi.fn(() => undefined),
        },
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();

      const handled = await dispatch({
        method: "DELETE",
        path: `/workspaces/ws-1/worktrees/${worktree.id}`,
        url: new URL(`http://localhost/workspaces/ws-1/worktrees/${worktree.id}`),
        req: {} as never,
        res: res as never,
      });

      expect(handled).toBe(true);
      expect(res.statusCode).toBe(200);
      expect(JSON.parse(res.body)).toMatchObject({ ok: true, workspaceId: "ws-1" });
      expect(existsSync(worktree.path)).toBe(false);
      expect(listSnapshots()).toEqual([stoppedSession]);

      const recreateRes = makeResponse();
      await dispatch({
        method: "POST",
        path: "/workspaces/ws-1/worktrees",
        url: new URL("http://localhost/workspaces/ws-1/worktrees"),
        req: makeRequest({ branch: "feature/stopped-history" }) as never,
        res: recreateRes as never,
      });
      expect(recreateRes.statusCode).toBe(409);
      expect(JSON.parse(recreateRes.body)).toEqual({
        error: "Worktree id is still referenced by session history",
      });
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("does not reserve or block a worktree after sessions detach onto main", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-worktree-route-detached-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-worktree-route-detached-data-"));
    try {
      git(root, ["init", "--initial-branch=main"]);
      git(root, ["config", "user.email", "oppi-test@example.invalid"]);
      git(root, ["config", "user.name", "Oppi Test"]);
      writeFileSync(join(root, "README.md"), "main checkout\n");
      git(root, ["add", "README.md"]);
      git(root, ["commit", "-m", "initial"]);
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      const worktree = await createWorkspaceWorktree(
        workspace,
        { branch: "feature/detached-history" },
        { dataDir },
      );
      const detachedSession = makeRouteSession("detached-worktree", {
        status: "ready",
        worktreeId: "main",
      });
      const listSnapshots = vi.fn(() => [detachedSession]);
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
          listAllWorkspaceSessionSnapshots: listSnapshots,
        },
        sessionRuntimes: {
          getActiveSessionIds: vi.fn(() => new Set<string>()),
          getActiveSession: vi.fn(() => undefined),
        },
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();

      const handled = await dispatch({
        method: "DELETE",
        path: `/workspaces/ws-1/worktrees/${worktree.id}`,
        url: new URL(`http://localhost/workspaces/ws-1/worktrees/${worktree.id}`),
        req: {} as never,
        res: res as never,
      });

      expect(handled).toBe(true);
      expect(res.statusCode).toBe(200);
      expect(existsSync(worktree.path)).toBe(false);

      const recreateRes = makeResponse();
      await dispatch({
        method: "POST",
        path: "/workspaces/ws-1/worktrees",
        url: new URL("http://localhost/workspaces/ws-1/worktrees"),
        req: makeRequest({ branch: "feature/detached-history" }) as never,
        res: recreateRes as never,
      });
      expect(recreateRes.statusCode).toBe(201);
      expect(JSON.parse(recreateRes.body).worktree.branch).toBe("feature/detached-history");
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("uses persisted nonterminal sessions and canonical ids for remove guards", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-worktree-route-remove-guard-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-worktree-route-remove-guard-data-"));
    try {
      git(root, ["init", "--initial-branch=main"]);
      git(root, ["config", "user.email", "oppi-test@example.invalid"]);
      git(root, ["config", "user.name", "Oppi Test"]);
      writeFileSync(join(root, "README.md"), "main checkout\n");
      git(root, ["add", "README.md"]);
      git(root, ["commit", "-m", "initial"]);
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      const worktree = await createWorkspaceWorktree(
        workspace,
        { branch: "feature/remove-guard" },
        { dataDir },
      );
      const startingSession = makeRouteSession("starting-worktree", {
        status: "starting",
        worktreeId: worktree.id,
      });
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
          listAllWorkspaceSessionSnapshots: vi.fn(() => [startingSession]),
        },
        sessionRuntimes: {
          getActiveSessionIds: vi.fn(() => new Set<string>()),
          getActiveSession: vi.fn(() => undefined),
        },
      } as unknown as RouteContext;
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();
      const encodedId = encodeURIComponent(` ${worktree.id} `);

      const handled = await dispatch({
        method: "DELETE",
        path: `/workspaces/ws-1/worktrees/${encodedId}`,
        url: new URL(`http://localhost/workspaces/ws-1/worktrees/${encodedId}?force=true`),
        req: {} as never,
        res: res as never,
      });

      expect(handled).toBe(true);
      expect(res.statusCode).toBe(409);
      expect(JSON.parse(res.body)).toEqual({
        error: "Cannot remove a worktree with active sessions",
      });
      expect(existsSync(worktree.path)).toBe(true);
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("rejects malformed worktree lifecycle bodies with 400", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-worktree-route-bad-body-"));
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-worktree-route-bad-body-data-"));
    try {
      const workspace: Workspace = {
        id: "ws-1",
        name: "Default",
        hostMount: root,
        systemPromptMode: "append",
        createdAt: Date.now(),
        updatedAt: Date.now(),
      };
      const ctx = {
        storage: {
          getWorkspace: vi.fn(() => workspace),
          getDataDir: vi.fn(() => dataDir),
        },
      } as unknown as RouteContext;

      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();

      const handled = await dispatch({
        method: "POST",
        path: "/workspaces/ws-1/worktrees",
        url: new URL("http://localhost/workspaces/ws-1/worktrees"),
        req: makeRequest(null) as never,
        res: res as never,
      });

      expect(handled).toBe(true);
      expect(res.statusCode).toBe(400);
      expect(JSON.parse(res.body)).toEqual({ error: "Request body must be an object" });
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("returns 404 for nonexistent workspace", async () => {
    const ctx = {
      storage: {
        getWorkspace: vi.fn(() => undefined),
      },
    } as unknown as RouteContext;

    const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
    const res = makeResponse();

    const handled = await dispatch({
      method: "GET",
      path: "/workspaces/missing",
      url: new URL("http://localhost/workspaces/missing"),
      req: {} as never,
      res: res as never,
    });

    expect(handled).toBe(true);
    expect(res.statusCode).toBe(404);
    expect(JSON.parse(res.body)).toEqual({ error: "Workspace not found" });
  });

  it.each([
    { method: "POST", path: "/workspaces", body: { name: "Test", defaultModel: "openai/gpt-5.4" } },
    { method: "PUT", path: "/workspaces/ws-1", body: { defaultModel: "openai/gpt-5.4" } },
  ] as const)("rejects removed defaultModel on $method $path", async ({ method, path, body }) => {
    const createWorkspace = vi.fn();
    const updateWorkspace = vi.fn();
    const ctx = {
      storage: {
        getWorkspace: vi.fn(() => ({ id: "ws-1", name: "Test" })),
        createWorkspace,
        updateWorkspace,
      },
    } as unknown as RouteContext;
    const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
    const res = makeResponse();

    const handled = await dispatch({
      method,
      path,
      url: new URL(`http://localhost${path}`),
      req: makeRequest(body) as never,
      res: res as never,
    });

    expect(handled).toBe(true);
    expect(res.statusCode).toBe(400);
    expect(JSON.parse(res.body)).toEqual({
      error:
        "Workspace defaultModel is no longer supported; Pi settings own the default model. Configure defaultProvider and defaultModel in ~/.pi/agent/settings.json.",
    });
    expect(createWorkspace).not.toHaveBeenCalled();
    expect(updateWorkspace).not.toHaveBeenCalled();
  });

  it("validates name on POST /workspaces", async () => {
    const ctx = {} as unknown as RouteContext;

    const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
    const res = makeResponse();

    const handled = await dispatch({
      method: "POST",
      path: "/workspaces",
      url: new URL("http://localhost/workspaces"),
      req: makeRequest({}) as never,
      res: res as never,
    });

    expect(handled).toBe(true);
    expect(res.statusCode).toBe(400);
    expect(JSON.parse(res.body)).toEqual({ error: "name required" });
  });

  it("rejects replace systemPromptMode on POST /workspaces", async () => {
    const ctx = {
      skillRegistry: { get: vi.fn() },
      storage: { createWorkspace: vi.fn() },
    } as unknown as RouteContext;

    const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
    const res = makeResponse();

    const handled = await dispatch({
      method: "POST",
      path: "/workspaces",
      url: new URL("http://localhost/workspaces"),
      req: makeRequest({ name: "Test", systemPromptMode: "replace" }) as never,
      res: res as never,
    });

    expect(handled).toBe(true);
    expect(res.statusCode).toBe(400);
    expect(JSON.parse(res.body)).toEqual({ error: "systemPromptMode must be append" });
    expect(ctx.storage.createWorkspace).not.toHaveBeenCalled();
  });

  it("rejects replace systemPromptMode on PUT /workspaces/:id", async () => {
    const ctx = {
      storage: {
        getWorkspace: vi.fn(() => ({ id: "ws-1", name: "Test" })),
        updateWorkspace: vi.fn(),
      },
    } as unknown as RouteContext;

    const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
    const res = makeResponse();

    const handled = await dispatch({
      method: "PUT",
      path: "/workspaces/ws-1",
      url: new URL("http://localhost/workspaces/ws-1"),
      req: makeRequest({ systemPromptMode: "replace" }) as never,
      res: res as never,
    });

    expect(handled).toBe(true);
    expect(res.statusCode).toBe(400);
    expect(JSON.parse(res.body)).toEqual({ error: "systemPromptMode must be append" });
    expect(ctx.storage.updateWorkspace).not.toHaveBeenCalled();
  });

  it("rejects missing hostMount on POST /workspaces", async () => {
    const missing = join(tmpdir(), `oppi-route-missing-workspace-${Date.now()}`);
    rmSync(missing, { recursive: true, force: true });
    const ctx = {
      skillRegistry: { get: vi.fn() },
      storage: { createWorkspace: vi.fn() },
    } as unknown as RouteContext;

    const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
    const res = makeResponse();

    const handled = await dispatch({
      method: "POST",
      path: "/workspaces",
      url: new URL("http://localhost/workspaces"),
      req: makeRequest({ name: "Test", hostMount: missing }) as never,
      res: res as never,
    });

    expect(handled).toBe(true);
    expect(res.statusCode).toBe(400);
    expect(JSON.parse(res.body).error).toContain("Host working directory does not exist");
    expect(ctx.storage.createWorkspace).not.toHaveBeenCalled();
  });

  it("does not handle review comment routes", async () => {
    const dispatch = createWorkspaceRoutes({} as RouteContext, createRouteHelpers());

    const handled = await dispatch({
      method: "POST",
      path: "/workspaces/ws-1/review/comments/attach-to-turn",
      url: new URL("http://localhost/workspaces/ws-1/review/comments/attach-to-turn"),
      req: makeRequest({ ids: ["rc-1"] }) as never,
      res: makeResponse() as never,
    });

    expect(handled).toBe(false);
  });

  it("does not handle retired GET /tui-sessions route", async () => {
    const dispatch = createWorkspaceRoutes({} as RouteContext, createRouteHelpers());

    const handled = await dispatch({
      method: "GET",
      path: "/tui-sessions",
      url: new URL("http://localhost/tui-sessions"),
      req: {} as never,
      res: makeResponse() as never,
    });

    expect(handled).toBe(false);
  });

  it("does not handle unused workspace git/changes or system-prompt/base routes", async () => {
    const dispatch = createWorkspaceRoutes({} as RouteContext, createRouteHelpers());

    const changesHandled = await dispatch({
      method: "GET",
      path: "/workspaces/ws-1/git/changes",
      url: new URL("http://localhost/workspaces/ws-1/git/changes"),
      req: {} as never,
      res: makeResponse() as never,
    });
    expect(changesHandled).toBe(false);

    const promptHandled = await dispatch({
      method: "GET",
      path: "/workspaces/ws-1/system-prompt/base",
      url: new URL("http://localhost/workspaces/ws-1/system-prompt/base"),
      req: {} as never,
      res: makeResponse() as never,
    });
    expect(promptHandled).toBe(false);
  });

  it("returns false for unrelated routes", async () => {
    const dispatch = createWorkspaceRoutes({} as RouteContext, createRouteHelpers());

    const handled = await dispatch({
      method: "GET",
      path: "/not/a/workspace",
      url: new URL("http://localhost/not/a/workspace"),
      req: {} as never,
      res: makeResponse() as never,
    });

    expect(handled).toBe(false);
  });
});

describe("sandbox workspace worktree routes", () => {
  function sandboxCtx(root: string, dataDir: string) {
    const workspace: Workspace = {
      id: "ws-1",
      name: "Sandbox",
      runtime: "sandbox",
      hostMount: root,
      systemPromptMode: "append",
      createdAt: Date.now(),
      updatedAt: Date.now(),
    };
    const deleteWorkspace = vi.fn(() => true);
    const ctx = {
      storage: {
        getWorkspace: vi.fn(() => workspace),
        getDataDir: vi.fn(() => dataDir),
        deleteWorkspace,
        listAllWorkspaceSessionSnapshots: vi.fn(() => []),
      },
      sessionRuntimes: {
        getActiveSessionIds: vi.fn(() => new Set<string>()),
        getActiveSession: vi.fn(() => undefined),
      },
      stopWorkspaceVm: vi.fn(async () => undefined),
    } as unknown as RouteContext;
    return { ctx, deleteWorkspace };
  }

  function sandboxRepo(): string {
    const root = mkdtempSync(join(tmpdir(), "oppi-sandbox-worktree-routes-"));
    git(root, ["init", "--initial-branch=main"]);
    git(root, ["config", "user.email", "oppi-test@example.invalid"]);
    git(root, ["config", "user.name", "Oppi Test"]);
    writeFileSync(join(root, "README.md"), "sandbox\n");
    git(root, ["add", "README.md"]);
    git(root, ["commit", "-m", "initial"]);
    git(root, ["branch", "feature"]);
    return root;
  }

  it("answers 409 to every worktree route and leaves the repository untouched", async () => {
    const root = sandboxRepo();
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-sandbox-worktree-routes-data-"));
    try {
      const { ctx } = sandboxCtx(root, dataDir);
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const calls: Array<[string, string, unknown]> = [
        ["GET", "/workspaces/ws-1/worktrees", undefined],
        ["POST", "/workspaces/ws-1/worktrees", { branch: "feature" }],
        ["POST", "/workspaces/ws-1/worktrees/open", { branch: "feature" }],
        ["POST", "/workspaces/ws-1/worktrees/wt_x/preview", { into: "main" }],
        ["DELETE", "/workspaces/ws-1/worktrees/wt_x", undefined],
      ];

      for (const [method, path, body] of calls) {
        const res = makeResponse();
        await dispatch({
          method,
          path,
          url: new URL(`http://localhost${path}`),
          req: (body === undefined ? {} : makeRequest(body)) as never,
          res: res as never,
        });
        expect(res.statusCode, `${method} ${path}`).toBe(409);
        expect(JSON.parse(res.body)).toEqual({
          error: "Worktrees are not available for sandbox workspaces",
        });
      }

      expect(existsSync(join(root, ".git", "worktrees"))).toBe(false);
      expect(git(root, ["branch", "--list"]).split("\n").length).toBe(2);
      expect(existsSync(join(dataDir, "worktrees"))).toBe(false);
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("answers why there is no git status for a Git folder outside the workspace", async () => {
    const outside = sandboxRepo();
    const root = mkdtempSync(join(tmpdir(), "oppi-sandbox-worktree-routes-"));
    writeFileSync(join(root, ".git"), `gitdir: ${join(outside, ".git")}\n`);
    try {
      const { ctx } = sandboxCtx(root, root);
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      for (const path of [
        "/workspaces/ws-1/git/status",
        "/workspaces/ws-1/worktrees/main/status",
      ]) {
        const res = makeResponse();
        await dispatch({
          method: "GET",
          path,
          url: new URL(`http://localhost${path}`),
          req: {} as never,
          res: res as never,
        });
        expect(res.statusCode, path).toBe(409);
        expect(JSON.parse(res.body)).toEqual({
          error: expect.stringContaining("Git isn't available in this sandbox workspace"),
        });
      }
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(outside, { recursive: true, force: true });
    }
  });

  it("still serves the main checkout's git status", async () => {
    const root = sandboxRepo();
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-sandbox-worktree-routes-data-"));
    try {
      const { ctx } = sandboxCtx(root, dataDir);
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();

      await dispatch({
        method: "GET",
        path: "/workspaces/ws-1/worktrees/main/status",
        url: new URL("http://localhost/workspaces/ws-1/worktrees/main/status"),
        req: {} as never,
        res: res as never,
      });

      expect(res.statusCode).toBe(200);
      expect(JSON.parse(res.body)).toMatchObject({
        worktree: { id: "main", isMain: true, branch: "main" },
        status: { isGitRepo: true, branch: "main" },
      });
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });

  it("deletes a sandbox workspace even when a managed worktree directory is left over", async () => {
    const root = sandboxRepo();
    const dataDir = mkdtempSync(join(tmpdir(), "oppi-sandbox-worktree-routes-data-"));
    try {
      mkdirSync(join(dataDir, "worktrees", "ws-1", "wt_left_over"), { recursive: true });
      const { ctx, deleteWorkspace } = sandboxCtx(root, dataDir);
      const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
      const res = makeResponse();

      await dispatch({
        method: "DELETE",
        path: "/workspaces/ws-1",
        url: new URL("http://localhost/workspaces/ws-1"),
        req: {} as never,
        res: res as never,
      });

      expect(res.statusCode).toBe(200);
      expect(deleteWorkspace).toHaveBeenCalledWith("ws-1");
    } finally {
      rmSync(root, { recursive: true, force: true });
      rmSync(dataDir, { recursive: true, force: true });
    }
  });
});
