import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, realpathSync } from "node:fs";
import { basename, join, relative, resolve, sep } from "node:path";

import {
  execGit,
  gitTrustForWorkspace,
  HOST_GIT_TRUST,
  isGitRepository,
  type GitTrust,
} from "./git-safe.js";
import { HttpStatusError } from "./http-status-error.js";
import { resolveHostPath } from "./host.js";
import { KeyedMutex, KeyedReadWriteLock } from "./keyed-mutex.js";
import { isPathWithinRoot } from "./shared/path-utils.js";
import { DEFAULT_DATA_DIR } from "./storage/config-store.js";
import type {
  CreateWorkspaceWorktreeRequest,
  OpenWorkspaceWorktreeRequest,
  PreviewWorkspaceWorktreeRequest,
  Workspace,
  WorkspaceWorktree,
  WorkspaceWorktreePreview,
  WorkspaceWorktreePreviewFile,
} from "./types.js";

/** The main checkout's worktree id: the default an HTTP-created session stores. */
export const MAIN_WORKTREE_ID = "main";
const PROJECT_WORKTREES_DIR = ".pi/worktrees";
const DATA_DIR_WORKTREES_DIR = "worktrees";

type WorktreePorcelainRecord = {
  path: string;
  headSha: string | null;
  branch: string | null;
};

type ListWorkspaceWorktreesOptions = {
  dataDir?: string;
  sessionCountsByWorktreeId?: ReadonlyMap<string, number>;
  /** When `throw`, git worktree list failure is 409 instead of a main-only fallback. */
  listingFailure?: "fallback-main" | "throw";
  /** Removal resolves the tree it just marked pending. Other callers must not. */
  includePendingRemovals?: boolean;
};

type GitResult = {
  status: number;
  stdout: string;
  stderr: string;
};

export interface WorkspaceWorktreeLifecycleOptions {
  dataDir: string;
  reservedWorktreeIds?: ReadonlySet<string>;
}

export interface RemoveWorkspaceWorktreeOptions extends WorkspaceWorktreeLifecycleOptions {
  worktreeId: string;
  force?: boolean;
  activeSessionCount?: number;
}

export class WorkspaceWorktreeError extends HttpStatusError {}

/** Sandbox mounts are writable from the VM, so the host never runs `git worktree` there. */
const SANDBOX_WORKTREES_UNAVAILABLE = "Worktrees are not available for sandbox workspaces";

/**
 * Refuse a worktree operation (create, open, preview, remove, list) for a sandbox
 * workspace. `git worktree add/remove` write refs, logs, and `.git/worktrees` in
 * the repository the VM controls, and `merge-tree` writes loose objects there.
 */
export function assertWorkspaceSupportsWorktrees(workspace: Pick<Workspace, "runtime">): void {
  if (workspace.runtime === "sandbox") {
    throw new WorkspaceWorktreeError(409, SANDBOX_WORKTREES_UNAVAILABLE);
  }
}

function safeRealpath(path: string): string {
  try {
    return realpathSync(resolve(path));
  } catch {
    return resolve(path);
  }
}

function runGit(cwd: string, args: string[]): Promise<string | null> {
  return runGitResult(cwd, args, 5000).then((result) =>
    result.status === 0 ? result.stdout : null,
  );
}

/**
 * Git waits on the index lock and on `worktree add`/`merge-tree` for as long as
 * the child runs. A synchronous child would freeze every other request for that
 * wait — measured as multi-second event-loop lag while CPU stays near idle.
 */
function runGitResult(cwd: string, args: string[], timeout = 15_000): Promise<GitResult> {
  return runGitAsync(cwd, args, timeout);
}

async function runGitOrThrow(cwd: string, args: string[], statusCode = 409): Promise<string> {
  const result = await runGitAsync(cwd, args, 60_000);
  if (result.status === 0) return result.stdout;
  const detail = result.stderr.trim() || result.stdout.trim() || `git ${args.join(" ")} failed`;
  throw new WorkspaceWorktreeError(statusCode, detail);
}

/**
 * `git worktree add` and `remove` write `.git/worktrees/<id>` without a lock, and each of them
 * reads every other entry there (add to refuse a branch that is already checked out). An add that
 * reads another add's `commondir` before git has written it dies with "failed to read
 * .git/worktrees/<id>/commondir". So the server runs one add or remove per repository at a time.
 * The key is the common dir, which every workspace and linked worktree of a repository shares;
 * other repositories run in parallel.
 */
const worktreeWrites = new KeyedMutex();

/**
 * Listings of a repository beside its adds. An add's new `.git/worktrees/<id>` is half-written
 * until git finishes it, and a `git worktree list` running then fails with "failed to read
 * .git/worktrees/<id>/commondir" (then falls back to the main checkout, which a session start
 * reads as its worktree gone). A listing does not conflict with another listing, and must not
 * wait for a removal, whose delete can take minutes and whose pending id the catalog hides.
 */
const worktreeAdds = new KeyedReadWriteLock();

/**
 * One add of a repository at a time, and no listing while it runs: git's add writes the new
 * worktree's record and then checks its files out, all under this lock.
 */
async function withWorktreeAddLock<T>(workspaceRoot: string, fn: () => Promise<T>): Promise<T> {
  const key = await worktreeCommonDir(workspaceRoot);
  return worktreeWrites.withLock(key, () => worktreeAdds.withWrite(key, fn));
}

/** One add or remove of a repository at a time. A removal never holds a listing. */
async function withWorktreeRemovalLock<T>(workspaceRoot: string, fn: () => Promise<T>): Promise<T> {
  return worktreeWrites.withLock(await worktreeCommonDir(workspaceRoot), fn);
}

/** The read side of the add lock, for a caller that already read the repository's common dir. */
function withWorktreeRecordsRead<T>(commonDir: string, fn: () => Promise<T>): Promise<T> {
  return worktreeAdds.withRead(safeRealpath(commonDir), fn);
}

/**
 * A read of the repository's worktree records: it may run beside other reads and beside a
 * removal, but never beside an add writing its entry.
 */
async function withWorktreeMetadataReadLock<T>(
  workspaceRoot: string,
  fn: () => Promise<T>,
): Promise<T> {
  return withWorktreeRecordsRead(await worktreeCommonDir(workspaceRoot), fn);
}

/** The key for one repository: every workspace and linked worktree of it shares this common dir. */
async function worktreeCommonDir(workspaceRoot: string): Promise<string> {
  const commonDir = await runGitOrThrow(workspaceRoot, [
    "rev-parse",
    "--path-format=absolute",
    "--git-common-dir",
  ]);
  return safeRealpath(commonDir.trim());
}

async function runGitAsync(cwd: string, args: string[], timeout: number): Promise<GitResult> {
  return runGitWithTrust(HOST_GIT_TRUST, cwd, args, timeout);
}

async function runGitWithTrust(
  trust: GitTrust,
  cwd: string,
  args: string[],
  timeout: number,
): Promise<GitResult> {
  const { error, stdout, stderr } = await execGit(trust, cwd, args, {
    encoding: "utf8",
    timeout,
    maxBuffer: 16 * 1024 * 1024,
  });
  const status = (error as { status?: unknown } | null)?.status;
  const code = (error as { code?: unknown } | null)?.code;
  return {
    status: error ? (typeof status === "number" ? status : typeof code === "number" ? code : 1) : 0,
    stdout: String(stdout),
    stderr: String(stderr),
  };
}

function branchName(raw: string | null): string | null {
  if (!raw) return null;
  if (raw.startsWith("refs/heads/")) return raw.slice("refs/heads/".length);
  return raw;
}

function parseWorktreePorcelain(raw: string): WorktreePorcelainRecord[] {
  const records: WorktreePorcelainRecord[] = [];
  let current: Partial<WorktreePorcelainRecord> | undefined;

  const flush = (): void => {
    if (current?.path) {
      records.push({
        path: current.path,
        headSha: current.headSha ?? null,
        branch: current.branch ?? null,
      });
    }
    current = undefined;
  };

  for (const line of raw.split("\n")) {
    if (line.trim() === "") {
      flush();
      continue;
    }

    const space = line.indexOf(" ");
    const key = space === -1 ? line : line.slice(0, space);
    const value = space === -1 ? "" : line.slice(space + 1);

    switch (key) {
      case "worktree":
        flush();
        current = { path: value, headSha: null, branch: null };
        break;
      case "HEAD":
        if (current) current.headSha = value || null;
        break;
      case "branch":
        if (current) current.branch = branchName(value);
        break;
      case "detached":
        if (current) current.branch = null;
        break;
    }
  }

  flush();
  return records;
}

function worktreeIdForPath(path: string): string {
  const bytes = Buffer.from(safeRealpath(path), "utf8");
  return `wt_${bytes.toString("base64url")}`;
}

function shortHash(value: string): string {
  return createHash("sha256").update(value).digest("base64url").slice(0, 8);
}

function pathSegment(value: string, fallback: string, maxLength = 48): string {
  const slug = value
    .trim()
    .replace(/[^A-Za-z0-9._-]+/g, "-")
    .replace(/-+/g, "-")
    .replace(/^-|-$/g, "")
    .slice(0, maxLength);
  return slug || fallback;
}

function workspacePathSegment(workspaceId: string): string {
  if (/^[A-Za-z0-9._-]+$/.test(workspaceId)) return workspaceId;
  return `${pathSegment(workspaceId, "workspace", 40)}-${shortHash(workspaceId)}`;
}

function worktreeIdForBranch(branch: string): string {
  return `wt_${pathSegment(branch, "worktree", 48)}-${shortHash(branch)}`;
}

function defaultDataDir(): string {
  return process.env.OPPI_DATA_DIR?.trim() || DEFAULT_DATA_DIR;
}

export function managedWorktreesRoot(dataDir: string, workspaceId: string): string {
  return resolve(dataDir, DATA_DIR_WORKTREES_DIR, workspacePathSegment(workspaceId));
}

/**
 * The corresponding path in the main checkout's git repository when `cwd` is inside an
 * Oppi-managed worktree of `workspace`, so project trust inherits from the repo root (or
 * matching subfolder inside it) rather than the workspace's host mount.
 */
export async function managedWorktreeMainCheckout(
  workspace: Workspace | undefined,
  cwd: string,
  dataDir?: string,
): Promise<string | undefined> {
  if (!workspace || workspace.runtime === "sandbox" || !workspace.hostMount?.trim()) {
    return undefined;
  }
  const effectiveDataDir = dataDir ?? defaultDataDir();
  const root = safeRealpath(managedWorktreesRoot(effectiveDataDir, workspace.id));
  const resolved = safeRealpath(cwd);
  if (resolved === root || !isPathWithinRoot(resolved, root)) return undefined;

  const worktrees = await listWorkspaceWorktrees(workspace, { dataDir: effectiveDataDir });
  const main = worktrees.find((worktree) => worktree.isMain && worktree.isGitRepo);
  if (!main) return undefined;

  let matchedWorktree: WorkspaceWorktree | undefined;
  for (const worktree of worktrees) {
    if (!worktree.managedByOppi) continue;
    const worktreeRoot = safeRealpath(worktree.path);
    if (!isPathWithinRoot(resolved, worktreeRoot)) continue;
    if (!matchedWorktree || worktreeRoot.length > safeRealpath(matchedWorktree.path).length) {
      matchedWorktree = worktree;
    }
  }
  if (!matchedWorktree) return undefined;

  const gitRoot = safeRealpath(main.path);
  const rel = relative(safeRealpath(matchedWorktree.path), resolved);
  return rel ? join(gitRoot, rel) : gitRoot;
}

export function hasManagedWorkspaceWorktreeDirectory(
  dataDir: string,
  workspaceId: string,
): boolean {
  const root = managedWorktreesRoot(dataDir, workspaceId);
  try {
    return readdirSync(root, { withFileTypes: true }).some(
      (entry) => entry.isDirectory() && /^[A-Za-z0-9._-]+$/.test(entry.name),
    );
  } catch (error) {
    if (error instanceof Error && "code" in error && error.code === "ENOENT") {
      return false;
    }
    return true;
  }
}

function projectManagedWorktreesRoot(workspaceRoot: string): string {
  return resolve(workspaceRoot, PROJECT_WORKTREES_DIR);
}

function isPathWithin(parent: string, child: string): boolean {
  return isPathWithinRoot(safeRealpath(child), safeRealpath(parent));
}

function directChildName(parent: string, child: string): string | undefined {
  const rel = relative(safeRealpath(parent), safeRealpath(child));
  if (!rel || rel === "." || rel === ".." || rel.split(sep).length !== 1) {
    return undefined;
  }
  return rel;
}

function dataDirManagedWorktreeId(
  dataDir: string | undefined,
  workspaceId: string,
  path: string,
): string | undefined {
  const root = managedWorktreesRoot(dataDir ?? defaultDataDir(), workspaceId);
  const child = directChildName(root, path);
  return child && /^[A-Za-z0-9._-]+$/.test(child) ? child : undefined;
}

function displayNameForWorktree(record: WorktreePorcelainRecord, isMain: boolean): string {
  if (isMain) return "Main checkout";
  if (record.branch) return record.branch;
  return basename(record.path) || "Detached checkout";
}

async function fallbackMainWorktree(
  path: string,
  isGitRepo: boolean,
  trust: GitTrust = HOST_GIT_TRUST,
): Promise<WorkspaceWorktree> {
  const resolvedPath = safeRealpath(path);
  const read = async (args: string[]): Promise<string | null> => {
    const result = await runGitWithTrust(trust, resolvedPath, args, 5000);
    return result.status === 0 ? result.stdout : null;
  };
  const branch = isGitRepo
    ? branchName((await read(["branch", "--show-current"]))?.trim() ?? null)
    : null;
  const headSha = isGitRepo ? (await read(["rev-parse", "--short", "HEAD"]))?.trim() || null : null;
  return {
    id: MAIN_WORKTREE_ID,
    name: "Main checkout",
    path: resolvedPath,
    branch,
    headSha,
    isMain: true,
    isGitRepo,
    managedByOppi: false,
  };
}

async function requireWorkspaceGitRoot(workspace: Workspace): Promise<string> {
  assertWorkspaceSupportsWorktrees(workspace);
  const hostPath = resolveHostPath(workspace.hostMount);
  if (!existsSync(hostPath)) {
    throw new WorkspaceWorktreeError(400, "Workspace host mount does not exist");
  }

  const rootOut = await runGit(safeRealpath(hostPath), ["rev-parse", "--show-toplevel"]);
  if (!rootOut) {
    throw new WorkspaceWorktreeError(400, "Workspace host mount is not a git repository");
  }

  return safeRealpath(rootOut.trim());
}

export async function listWorkspaceWorktrees(
  workspace: Workspace,
  options: ListWorkspaceWorktreesOptions = {},
): Promise<WorkspaceWorktree[]> {
  const hostPath = resolveHostPath(workspace.hostMount);
  if (!existsSync(hostPath)) return [];

  const workspacePath = safeRealpath(hostPath);
  if (workspace.runtime === "sandbox") {
    // The main checkout only: no `git worktree list` against a repository the VM controls.
    const trust = gitTrustForWorkspace(workspace);
    const isGitRepo = isGitRepository(trust, workspacePath);
    return withSessionCounts(
      [await fallbackMainWorktree(workspacePath, isGitRepo, trust)],
      options,
    );
  }

  // One git read for both: the root to list at, and the common dir every worktree of the
  // repository shares, which is the add lock's key.
  const identityOut = await runGit(workspacePath, [
    "rev-parse",
    "--show-toplevel",
    "--path-format=absolute",
    "--git-common-dir",
  ]);
  const [rootOut, commonDirOut] = identityOut?.trim().split("\n") ?? [];
  if (!rootOut || !commonDirOut) {
    return withSessionCounts([await fallbackMainWorktree(workspacePath, false)], options);
  }

  const workspaceRoot = safeRealpath(rootOut);
  // `git worktree list` reads every entry in `.git/worktrees`, which an add writes without a lock
  // (see `withWorktreeAddLock`). A listing that ran during another spawn's add failed with
  // "failed to read .git/worktrees/<id>/commondir" and fell back to the main checkout, so a
  // session start that read it found its worktree gone. Take the read side of the add lock.
  return withWorktreeRecordsRead(commonDirOut, () =>
    listWorktreesAt(workspace, workspaceRoot, options),
  );
}

/**
 * The worktrees of `workspaceRoot` as git lists them, without the add lock: only a caller that
 * already holds its write side (a create, which lists the worktree it just added) may call this,
 * as the lock is not reentrant. Everyone else uses `listWorkspaceWorktrees`.
 */
async function listWorktreesAt(
  workspace: Workspace,
  workspaceRoot: string,
  options: ListWorkspaceWorktreesOptions,
): Promise<WorkspaceWorktree[]> {
  const listed = await runGitResult(workspaceRoot, ["worktree", "list", "--porcelain"]);
  if (listed.status !== 0) {
    if (options.listingFailure === "throw") {
      throw new WorkspaceWorktreeError(409, "Worktree inspection failed");
    }
    return withSessionCounts([await fallbackMainWorktree(workspaceRoot, true)], options);
  }
  const raw = listed.stdout;

  const projectManagedRoot = projectManagedWorktreesRoot(workspaceRoot);
  const records = parseWorktreePorcelain(raw);
  const withIds: WorkspaceWorktree[] = records.flatMap((record) => {
    const path = safeRealpath(record.path);
    const isMain = path === workspaceRoot;
    const dataDirWorktreeId = dataDirManagedWorktreeId(options.dataDir, workspace.id, path);
    const isProjectManaged = isPathWithin(projectManagedRoot, path);
    if (!isMain && !dataDirWorktreeId && !isProjectManaged) return [];
    // A worktree whose removal is underway is already gone to callers, so no
    // session or file read can bind to a tree that is being deleted.
    const id = isMain ? MAIN_WORKTREE_ID : (dataDirWorktreeId ?? worktreeIdForPath(path));
    if (
      !options.includePendingRemovals &&
      (pendingWorktreeRemovals.has(path) ||
        pendingWorktreeRemovalKeys.has(pendingRemovalKey(workspace.id, id)))
    )
      return [];

    return [
      {
        id: isMain ? MAIN_WORKTREE_ID : (dataDirWorktreeId ?? worktreeIdForPath(path)),
        name: displayNameForWorktree({ ...record, path }, isMain),
        path,
        branch: record.branch,
        headSha: record.headSha?.slice(0, 12) || null,
        isMain,
        isGitRepo: true,
        managedByOppi: Boolean(dataDirWorktreeId),
      } satisfies WorkspaceWorktree,
    ];
  });

  if (!withIds.some((worktree) => worktree.isMain)) {
    withIds.unshift(await fallbackMainWorktree(workspaceRoot, true));
  }

  const sorted = withIds.sort((lhs, rhs) => {
    if (lhs.isMain !== rhs.isMain) return lhs.isMain ? -1 : 1;
    if ((lhs.managedByOppi ?? false) !== (rhs.managedByOppi ?? false)) {
      return lhs.managedByOppi ? -1 : 1;
    }
    return lhs.name.localeCompare(rhs.name);
  });
  return withSessionCounts(sorted, options);
}

function withSessionCounts(
  worktrees: WorkspaceWorktree[],
  options: ListWorkspaceWorktreesOptions,
): WorkspaceWorktree[] {
  const counts = options.sessionCountsByWorktreeId;
  if (!counts) return worktrees;
  return worktrees.map((worktree) => ({
    ...worktree,
    sessionCount: counts.get(worktree.id) ?? 0,
  }));
}

async function requireBranch(workspaceRoot: string, value: unknown): Promise<string> {
  if (typeof value !== "string" || !value.trim()) {
    throw new WorkspaceWorktreeError(400, "branch required");
  }
  const branch = value.trim();
  const check = await runGitResult(workspaceRoot, ["check-ref-format", "--branch", branch]);
  if (check.status !== 0 || check.stdout.trim() !== branch) {
    throw new WorkspaceWorktreeError(400, "Invalid branch name");
  }
  return branch;
}

function normalizedBase(value: unknown): string {
  if (value === undefined || value === null) return "HEAD";
  if (typeof value !== "string") {
    throw new WorkspaceWorktreeError(400, "base must be a string");
  }
  return value.trim() || "HEAD";
}

function managedCreatePath(
  workspace: Workspace,
  dataDir: string,
  branch: string,
  requestedPath: unknown,
): { id: string; path: string } {
  const root = managedWorktreesRoot(dataDir, workspace.id);
  mkdirSync(root, { recursive: true, mode: 0o700 });

  if (requestedPath !== undefined && requestedPath !== null && typeof requestedPath !== "string") {
    throw new WorkspaceWorktreeError(400, "path must be a string");
  }

  if (typeof requestedPath === "string" && requestedPath.trim()) {
    const path = resolveHostPath(requestedPath);
    if (!isPathWithin(root, path)) {
      throw new WorkspaceWorktreeError(
        400,
        "Worktree path must be under the Oppi-managed data-dir worktrees root",
      );
    }
    const id = directChildName(root, path);
    if (!id || !/^[A-Za-z0-9._-]+$/.test(id)) {
      throw new WorkspaceWorktreeError(
        400,
        "Worktree path must be a direct child with a safe directory name",
      );
    }
    return { id, path };
  }

  const id = worktreeIdForBranch(branch);
  return { id, path: join(root, id) };
}

async function branchExists(workspaceRoot: string, branch: string): Promise<boolean> {
  return (await runGit(workspaceRoot, ["show-ref", "--verify", `refs/heads/${branch}`])) !== null;
}

async function requireAvailableCreateTarget(
  workspace: Workspace,
  targetId: string,
  options: WorkspaceWorktreeLifecycleOptions,
): Promise<void> {
  if (targetId === MAIN_WORKTREE_ID) {
    throw new WorkspaceWorktreeError(400, "Worktree path uses a reserved worktree id");
  }
  if (options.reservedWorktreeIds?.has(targetId)) {
    throw new WorkspaceWorktreeError(409, "Worktree id is still referenced by session history");
  }
  if (pendingWorktreeRemovalKeys.has(pendingRemovalKey(workspace.id, targetId))) {
    throw new WorkspaceWorktreeError(409, "Worktree id already exists");
  }
  if (
    (await listWorkspaceWorktrees(workspace, { dataDir: options.dataDir })).some(
      (worktree) => worktree.id === targetId,
    )
  ) {
    throw new WorkspaceWorktreeError(409, "Worktree id already exists");
  }
}

function requireTargetRef(value: unknown): string {
  if (typeof value !== "string" || !value.trim()) {
    throw new WorkspaceWorktreeError(400, "into target branch required");
  }
  return value.trim();
}

async function requireCommit(workspaceRoot: string, ref: string, label: string): Promise<string> {
  const resolved = (
    await runGit(workspaceRoot, ["rev-parse", "--verify", `${ref}^{commit}`])
  )?.trim();
  if (!resolved) {
    throw new WorkspaceWorktreeError(404, `${label} not found`);
  }
  return resolved;
}

async function isAncestor(
  workspaceRoot: string,
  ancestor: string,
  descendant: string,
): Promise<boolean> {
  return (
    (await runGitResult(workspaceRoot, ["merge-base", "--is-ancestor", ancestor, descendant]))
      .status === 0
  );
}

async function countCommits(workspaceRoot: string, range: string): Promise<number> {
  const count = Number.parseInt(
    (await runGit(workspaceRoot, ["rev-list", "--count", range]))?.trim() ?? "0",
    10,
  );
  return Number.isFinite(count) ? count : 0;
}

async function listPreviewCommits(
  workspaceRoot: string,
  range: string,
): Promise<Array<{ sha: string; subject: string }>> {
  const raw = await runGit(workspaceRoot, [
    "log",
    "--oneline",
    "--no-decorate",
    "--max-count=50",
    range,
  ]);
  if (!raw) return [];
  return raw
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean)
    .map((line) => {
      const [sha = "", ...rest] = line.split(" ");
      return { sha, subject: rest.join(" ").trim() };
    });
}

function parseNameStatus(raw: string): WorkspaceWorktreePreviewFile[] {
  if (!raw) return [];
  return raw
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean)
    .flatMap((line) => {
      const parts = line.split("\t");
      const status = parts[0];
      if (!status) return [];
      if ((status.startsWith("R") || status.startsWith("C")) && parts[1] && parts[2]) {
        return [{ status, oldPath: parts[1], path: parts[2] }];
      }
      const path = parts[1];
      return path ? [{ status, path }] : [];
    });
}

async function previewChangedFiles(
  workspaceRoot: string,
  targetSha: string,
  sourceSha: string,
): Promise<WorkspaceWorktreePreviewFile[]> {
  const result = await runGitResult(
    workspaceRoot,
    ["diff", "--name-status", `${targetSha}...${sourceSha}`, "--"],
    30_000,
  );
  if (result.status === 0) return parseNameStatus(result.stdout);

  const output = `${result.stderr}\n${result.stdout}`.trim();
  throw new WorkspaceWorktreeError(
    409,
    output ? `Unable to compute changed files: ${output}` : "Unable to compute changed files",
  );
}

async function mergeTreeConflictCheck(
  workspaceRoot: string,
  targetSha: string,
  sourceSha: string,
): Promise<Pick<WorkspaceWorktreePreview, "conflictCheck" | "conflictCheckError">> {
  const result = await runGitResult(
    workspaceRoot,
    ["merge-tree", "--write-tree", targetSha, sourceSha],
    30_000,
  );
  if (result.status === 0) return { conflictCheck: "clean" };

  const output = `${result.stderr}\n${result.stdout}`.trim();
  if (output) return { conflictCheck: "conflicts", conflictCheckError: output };
  return { conflictCheck: "unknown", conflictCheckError: "git merge-tree failed" };
}

export async function createWorkspaceWorktree(
  workspace: Workspace,
  request: CreateWorkspaceWorktreeRequest,
  options: WorkspaceWorktreeLifecycleOptions,
): Promise<WorkspaceWorktree> {
  const workspaceRoot = await requireWorkspaceGitRoot(workspace);
  const branch = await requireBranch(workspaceRoot, request.branch);
  const base = normalizedBase(request.base);
  const target = managedCreatePath(workspace, options.dataDir, branch, request.path);
  await requireAvailableCreateTarget(workspace, target.id, options);

  const branchAlreadyExists = await branchExists(workspaceRoot, branch);
  const removalKey = pendingRemovalKey(workspace.id, target.id);
  // The catalog await can hide a worktree whose removal claimed this key.
  // Check and claim synchronously so git worktree add cannot run on that path.
  if (pendingWorktreeRemovalKeys.has(removalKey)) {
    throw new WorkspaceWorktreeError(409, "Worktree id already exists");
  }
  pendingWorktreeRemovalKeys.add(removalKey);
  pendingWorktreeRemovals.add(target.path);
  try {
    const args = branchAlreadyExists
      ? ["worktree", "add", target.path, branch]
      : ["worktree", "add", "-b", branch, target.path, base];
    // Git's whole add runs under the write side, its checkout included: the add writes the new
    // worktree's record and then the checkout runs, so a listing started meanwhile waits for the
    // add instead of reading a half-written record. A listing reads every entry in
    // `.git/worktrees` too, so it stays inside the lock, after the add.
    const created = await withWorktreeAddLock(workspaceRoot, async () => {
      await runGitOrThrow(workspaceRoot, args);
      return (
        await listWorktreesAt(workspace, workspaceRoot, {
          dataDir: options.dataDir,
          includePendingRemovals: true,
        })
      ).find((worktree) => worktree.id === target.id);
    });
    if (!created) {
      throw new WorkspaceWorktreeError(500, "Created worktree was not discoverable");
    }
    return created;
  } finally {
    pendingWorktreeRemovalKeys.delete(removalKey);
    pendingWorktreeRemovals.delete(target.path);
  }
}

export interface EnsureWorkspaceWorktreeOptions extends WorkspaceWorktreeLifecycleOptions {
  /**
   * Return the worktree of the branch an earlier create made instead of refusing the id as
   * taken. A `subagent spawn` that reruns after a crash adopts the worktree its first run made.
   */
  adoptExistingBranch?: boolean;
}

/**
 * Create a managed worktree for a branch, or adopt the one that branch already has. The HTTP
 * route and `subagent spawn` share this so both hold the workspace's in-flight-create claim
 * across the awaits before the id is known (a workspace delete cannot pass it), and both refuse
 * an id that session history still references.
 */
export async function ensureWorkspaceWorktree(
  workspace: Workspace,
  request: CreateWorkspaceWorktreeRequest,
  options: EnsureWorkspaceWorktreeOptions,
): Promise<WorkspaceWorktree> {
  // Not the real id: `requireAvailableCreateTarget` would read that as an existing worktree.
  const claim = claimInFlightWorkspaceCreate(workspace.id);
  try {
    if (options.adoptExistingBranch) {
      const workspaceRoot = await requireWorkspaceGitRoot(workspace);
      const branch = await requireBranch(workspaceRoot, request.branch);
      const adopted = (await listWorkspaceWorktrees(workspace, { dataDir: options.dataDir })).find(
        (worktree) => !worktree.isMain && worktree.branch === branch,
      );
      if (adopted) return adopted;
      return await createWorkspaceWorktree(workspace, { ...request, branch }, options);
    }
    return await createWorkspaceWorktree(workspace, request, options);
  } finally {
    releaseInFlightWorkspaceCreate(claim);
  }
}

export interface RestoreWorkspaceWorktreeRequest {
  worktreeId: string;
  /** The branch a record of the worktree names. Git's own record of the worktree wins. */
  branch?: string;
  /** The commit a record holds for that branch, for when the branch is gone. */
  commit?: string;
}

export interface RestoredWorkspaceWorktree {
  worktree: WorkspaceWorktree;
  branch: string;
  /**
   * What the checkout was made from: its branch, which still existed; the commit the branch
   * landed as; or the main checkout's HEAD.
   */
  from: "branch" | "landed-commit" | "main-head";
  /** The commit a recreated branch starts at; absent when the branch still existed. */
  startSha?: string;
}

/**
 * Whether `id` is `worktreeIdForPath`'s: a checkout under the project's `.pi/worktrees`, named
 * by its path. Its directory is not under the managed root, so a restore cannot put it back.
 */
function isProjectWorktreeId(workspaceRoot: string, id: string): boolean {
  if (!id.startsWith("wt_")) return false;
  const decoded = Buffer.from(id.slice(3), "base64url").toString("utf8");
  return decoded.startsWith(`${projectManagedWorktreesRoot(workspaceRoot)}${sep}`);
}

/**
 * The branch a managed worktree id was made from (`worktreeIdForBranch`), when a record no longer
 * says: an existing branch that makes this id, else, for a deleted branch, the name the id spells.
 * The id is the branch with each `/` written as `-`, then a hash of the branch, so every way of
 * putting the slashes back is tried and the hash says which one is the branch. Undefined for an
 * id made any other way (a custom path, a name with other characters, or one cut at 48).
 */
async function branchOfManagedWorktreeId(
  workspaceRoot: string,
  id: string,
): Promise<string | undefined> {
  const refs = await runGit(workspaceRoot, ["for-each-ref", "--format=%(refname)", "refs/heads"]);
  const existing = (refs ?? "")
    .split("\n")
    .map((ref) => branchName(ref.trim()))
    .find((branch) => branch && worktreeIdForBranch(branch) === id);
  if (existing) return existing;
  if (!id.startsWith("wt_") || id.at(-9) !== "-") return undefined;
  const parts = id.slice(3, -9).split("-");
  const [first = "", ...rest] = parts;
  if (rest.length > 12) return undefined;
  for (let slashes = 0; slashes < 1 << rest.length; slashes += 1) {
    const candidate = rest.reduce(
      (name, part, index) => `${name}${(slashes >> index) & 1 ? "/" : "-"}${part}`,
      first,
    );
    if (worktreeIdForBranch(candidate) === id) return candidate;
  }
  return undefined;
}

/** Whether `path` exists as anything but an empty directory. */
function pathHoldsFiles(path: string): boolean {
  try {
    return readdirSync(path).length > 0;
  } catch (error) {
    return !(error instanceof Error && "code" in error && error.code === "ENOENT");
  }
}

/**
 * Put a removed Oppi-managed worktree back at the path its id names, so a session bound to it
 * runs where it ran before. Its branch is checked out when it still exists. Otherwise a branch of
 * the same name is created from the commit the old branch landed as (the commit the caller's
 * record holds for it, when the main checkout's HEAD contains it), else from that HEAD.
 * Uncommitted files of the removed checkout are not recoverable.
 */
export async function restoreWorkspaceWorktree(
  workspace: Workspace,
  request: RestoreWorkspaceWorktreeRequest,
  options: Pick<WorkspaceWorktreeLifecycleOptions, "dataDir">,
): Promise<RestoredWorkspaceWorktree> {
  const workspaceRoot = await requireWorkspaceGitRoot(workspace);
  const id = request.worktreeId.trim();
  if (id === MAIN_WORKTREE_ID || isProjectWorktreeId(workspaceRoot, id)) {
    throw new WorkspaceWorktreeError(409, "Only an Oppi-managed worktree can be restored");
  }

  // A checkout deleted without `git worktree remove` is still registered: git knows its branch,
  // and refuses the path until the registration goes.
  // The add below writes the metadata records; this read takes the reader side of the add lock,
  // or a restore that ran during another spawn's add could fail to read them.
  const registered = await withWorktreeMetadataReadLock(workspaceRoot, async () => {
    const listed = await runGitResult(workspaceRoot, ["worktree", "list", "--porcelain"]);
    if (listed.status !== 0) throw new WorkspaceWorktreeError(409, "Worktree inspection failed");
    return parseWorktreePorcelain(listed.stdout).find(
      (record) => dataDirManagedWorktreeId(options.dataDir, workspace.id, record.path) === id,
    );
  });
  // Refused before git runs: `git worktree add -b` creates the branch first and only then fails
  // on a path that holds files, which would leave a branch nobody asked for. An empty directory
  // is fine, git checks out into it.
  const root = managedWorktreesRoot(options.dataDir, workspace.id);
  const path = join(root, id);
  if (pathHoldsFiles(path)) {
    throw new WorkspaceWorktreeError(409, `The worktree's path is in use: ${path}`);
  }

  const branch =
    registered?.branch ||
    request.branch?.trim() ||
    (await branchOfManagedWorktreeId(workspaceRoot, id));
  if (!branch) {
    throw new WorkspaceWorktreeError(409, `The branch of worktree ${id} is not known`);
  }

  let from: RestoredWorkspaceWorktree["from"] = "branch";
  let startSha: string | undefined;
  if (!(await branchExists(workspaceRoot, branch))) {
    const mainHead = await headCommit(workspaceRoot);
    if (!mainHead) {
      throw new WorkspaceWorktreeError(409, "The main checkout has no commit to restore from");
    }
    // The recorded commit only when it landed: one that main does not contain would bring
    // back commits that were dropped, or that landed as another commit (a squash).
    const recorded = request.commit
      ? (
          await runGit(workspaceRoot, [
            "rev-parse",
            "--verify",
            "--quiet",
            `${request.commit}^{commit}`,
          ])
        )?.trim()
      : undefined;
    const landed = recorded ? await isAncestor(workspaceRoot, recorded, mainHead) : false;
    from = landed ? "landed-commit" : "main-head";
    startSha = landed ? recorded : mainHead;
  }

  if (registered) {
    const unregistered = await withWorktreeRemovalLock(workspaceRoot, () =>
      runGitResult(workspaceRoot, ["worktree", "remove", "--force", registered.path]),
    );
    if (unregistered.status !== 0) {
      throw new WorkspaceWorktreeError(
        409,
        unregistered.stderr.trim() || "git could not drop the removed worktree's record",
      );
    }
  }

  // The id is the directory name under the managed root, so naming the path keeps the id. The
  // root is resolved once it exists: the create compares real paths.
  mkdirSync(root, { recursive: true, mode: 0o700 });
  const worktree = await ensureWorkspaceWorktree(
    workspace,
    { branch, ...(startSha ? { base: startSha } : {}), path: join(safeRealpath(root), id) },
    { dataDir: options.dataDir },
  );
  return { worktree, branch, from, ...(startSha ? { startSha } : {}) };
}

/** The host path of the workspace's git repository; refuses a sandbox or non-git workspace. */
export function workspaceGitRoot(workspace: Workspace): Promise<string> {
  return requireWorkspaceGitRoot(workspace);
}

/** A session branch for a subagent worktree, made from the child's name (`subagent/scout`). */
export function subagentWorktreeBranch(name: string): string {
  return `subagent/${pathSegment(name.toLowerCase(), "child", 40)}`;
}

/**
 * The first branch of `base`, `base-2`, … that no ref, worktree, pending removal, or retained
 * worktree id of this workspace holds. A child named like an earlier one gets its own branch
 * instead of adopting a stranger's, and never one whose id a create would refuse.
 */
export async function availableWorktreeBranch(
  workspace: Workspace,
  base: string,
  options: { dataDir: string; reservedWorktreeIds?: ReadonlySet<string> },
): Promise<string> {
  const workspaceRoot = await workspaceGitRoot(workspace);
  const worktrees = await listWorkspaceWorktrees(workspace, { dataDir: options.dataDir });
  for (let attempt = 1; attempt <= 99; attempt += 1) {
    const candidate = attempt === 1 ? base : `${base}-${attempt}`;
    if (worktrees.some((worktree) => worktree.branch === candidate)) continue;
    if (await branchExists(workspaceRoot, candidate)) continue;
    // The managed id follows from the branch: an id that session history still references, or
    // one whose removal is under way, would make the create fail instead of making this child.
    const id = worktreeIdForBranch(candidate);
    if (options.reservedWorktreeIds?.has(id)) continue;
    if (pendingWorktreeRemovalKeys.has(pendingRemovalKey(workspace.id, id))) continue;
    return candidate;
  }
  throw new WorkspaceWorktreeError(409, `No free branch name for ${base}`);
}

/** The commit `path` has checked out, or undefined when it is not a git checkout. */
export async function headCommit(path: string): Promise<string | undefined> {
  const out = (
    await runGit(safeRealpath(path), ["rev-parse", "--verify", "HEAD^{commit}"])
  )?.trim();
  return out ? out : undefined;
}

/** The commit a new worktree branches from: `base` resolved in the workspace, else `fallbackPath`'s HEAD. */
export async function resolveCreateBase(
  workspace: Workspace,
  fallbackPath: string,
  base: string | undefined,
): Promise<string> {
  const workspaceRoot = await workspaceGitRoot(workspace);
  if (!base) {
    const head = await headCommit(fallbackPath);
    if (!head)
      throw new WorkspaceWorktreeError(
        400,
        `The checkout of workspace ${workspace.name} has no commit to branch from`,
      );
    return head;
  }
  return requireCommit(workspaceRoot, base, "Base commit");
}

/** What a worktree holds beyond its base: commits on top of it, and whether files changed. */
export async function worktreeProgress(
  path: string,
  base: string | undefined,
): Promise<{ ahead: number; dirty: boolean }> {
  // A read: --no-optional-locks keeps status from refreshing and rewriting the index.
  const status = await runGitAsync(
    path,
    ["--no-optional-locks", "status", "--porcelain=v1"],
    60_000,
  );
  const ahead = base ? await countCommits(path, `${base}..HEAD`) : 0;
  return { ahead, dirty: status.status !== 0 || status.stdout.trim().length > 0 };
}

export async function openWorkspaceWorktree(
  workspace: Workspace,
  request: OpenWorkspaceWorktreeRequest,
  options: WorkspaceWorktreeLifecycleOptions,
): Promise<WorkspaceWorktree> {
  assertWorkspaceSupportsWorktrees(workspace);
  const branch = typeof request.branch === "string" ? request.branch.trim() : "";
  const path = typeof request.path === "string" ? resolveHostPath(request.path) : "";
  if (!branch && !path) {
    throw new WorkspaceWorktreeError(400, "branch or path required");
  }

  const worktrees = await listWorkspaceWorktrees(workspace, { dataDir: options.dataDir });
  const worktree = path
    ? worktrees.find((candidate) => safeRealpath(candidate.path) === safeRealpath(path))
    : worktrees.find(
        (candidate) =>
          candidate.id === branch || candidate.name === branch || candidate.branch === branch,
      );

  if (!worktree) {
    throw new WorkspaceWorktreeError(404, "Worktree not found");
  }
  return worktree;
}

export async function previewWorkspaceWorktree(
  workspace: Workspace,
  worktreeId: string,
  request: PreviewWorkspaceWorktreeRequest,
  options: WorkspaceWorktreeLifecycleOptions,
): Promise<WorkspaceWorktreePreview> {
  const workspaceRoot = await requireWorkspaceGitRoot(workspace);
  const worktree = await resolveWorkspaceWorktree(workspace, worktreeId, {
    dataDir: options.dataDir,
  });
  if (!worktree) {
    throw new WorkspaceWorktreeError(404, "Worktree not found");
  }
  if (worktree.isMain) {
    throw new WorkspaceWorktreeError(400, "Cannot preview the main checkout as a source worktree");
  }

  const targetRef = requireTargetRef(request.into);
  const sourceSha = await requireCommit(worktree.path, "HEAD", "Source worktree HEAD");
  const targetSha = await requireCommit(workspaceRoot, targetRef, "Target branch");
  const range = `${targetSha}..${sourceSha}`;
  const alreadyMerged = await isAncestor(workspaceRoot, sourceSha, targetSha);
  const fastForwardPossible = await isAncestor(workspaceRoot, targetSha, sourceSha);
  const changedFiles = await previewChangedFiles(workspaceRoot, targetSha, sourceSha);

  return {
    worktree,
    source: {
      branch: worktree.branch,
      headSha: sourceSha,
    },
    target: {
      ref: targetRef,
      headSha: targetSha,
    },
    alreadyMerged,
    fastForwardPossible,
    commitCount: await countCommits(workspaceRoot, range),
    commits: await listPreviewCommits(workspaceRoot, range),
    changedFiles,
    ...(await mergeTreeConflictCheck(workspaceRoot, targetSha, sourceSha)),
  };
}

// Paths and workspace-scoped ids claimed by an in-flight create or removal.
// The key includes workspaceId: managed ids are derived from the branch name
// and would otherwise collide across workspaces. Removal inserts it only after
// main/unmanaged/active-session rejection. Create inserts the id immediately
// before git worktree add, with no await between the check and the claim.
// A separate per-request sentinel covers the awaits before that id is known.
// Only the no-id claim check sees it, so it cannot look like an existing id.
const pendingWorktreeRemovals = new Set<string>();
const pendingWorktreeRemovalKeys = new Set<string>();
const pendingWorkspaceCreateKeys = new Set<string>();
let nextWorkspaceCreateKey = 0;

function pendingRemovalKey(workspaceId: string, worktreeId: string): string {
  return `${workspaceId}\0${worktreeId}`;
}

/** A removal of this worktree (by path or id) is under way; callers treat it as gone. */
export function isWorktreeRemovalPending(
  workspaceId: string,
  worktreeId: string,
  path: string,
): boolean {
  return (
    pendingWorktreeRemovals.has(path) ||
    pendingWorktreeRemovalKeys.has(pendingRemovalKey(workspaceId, worktreeId))
  );
}

/** Hold a workspace create until the handler releases this key. Not a worktree id. */
export function claimInFlightWorkspaceCreate(workspaceId: string): string {
  const key = `${workspaceId}\0in-flight-create\0${nextWorkspaceCreateKey++}`;
  pendingWorkspaceCreateKeys.add(key);
  return key;
}

export function releaseInFlightWorkspaceCreate(key: string): void {
  pendingWorkspaceCreateKeys.delete(key);
}

function setHasWorkspacePrefix(keys: ReadonlySet<string>, workspaceId: string): boolean {
  const prefix = `${workspaceId}\0`;
  for (const key of keys) {
    if (key.startsWith(prefix)) return true;
  }
  return false;
}

/** True when create or removal holds this workspace, or one of its worktree ids. */
export function workspaceHasPendingWorktreeClaim(
  workspaceId: string,
  worktreeId?: string,
): boolean {
  if (worktreeId !== undefined) {
    // Create sentinels are not ids. Session rebind must not treat an in-flight
    // create as removal of the requested worktree.
    return pendingWorktreeRemovalKeys.has(pendingRemovalKey(workspaceId, worktreeId));
  }
  return (
    setHasWorkspacePrefix(pendingWorktreeRemovalKeys, workspaceId) ||
    setHasWorkspacePrefix(pendingWorkspaceCreateKeys, workspaceId)
  );
}

// Deleting a multi-GB tree takes minutes; killing git midway leaves a half-deleted
// checkout. The bound only guards against a wedged git.
const WORKTREE_REMOVE_TIMEOUT_MS = 30 * 60_000;

// Removal runs git asynchronously: `git worktree remove` deletes every file, and
// a synchronous child would block the server's event loop for the whole delete.
export async function removeWorkspaceWorktree(
  workspace: Workspace,
  options: RemoveWorkspaceWorktreeOptions,
): Promise<WorkspaceWorktree> {
  assertWorkspaceSupportsWorktrees(workspace);
  const worktreeId = options.worktreeId.trim();
  if (!worktreeId) {
    throw new WorkspaceWorktreeError(400, "worktree id required");
  }
  const removalKey = pendingRemovalKey(workspace.id, worktreeId);
  if (pendingWorktreeRemovalKeys.has(removalKey)) {
    throw new WorkspaceWorktreeError(409, "Worktree removal is already in progress");
  }

  const workspaceRoot = await requireWorkspaceGitRoot(workspace);
  const worktree = await resolveWorkspaceWorktree(workspace, worktreeId, {
    dataDir: options.dataDir,
  });
  if (!worktree) {
    throw new WorkspaceWorktreeError(404, "Worktree not found");
  }
  if (worktree.isMain) {
    throw new WorkspaceWorktreeError(400, "Cannot remove the main checkout");
  }
  if (!worktree.managedByOppi) {
    throw new WorkspaceWorktreeError(400, "Only Oppi-managed data-dir worktrees can be removed");
  }
  if ((options.activeSessionCount ?? 0) > 0) {
    throw new WorkspaceWorktreeError(409, "Cannot remove a worktree with active sessions");
  }
  // Check again after the awaits: another remove can have claimed this key.
  if (pendingWorktreeRemovalKeys.has(removalKey)) {
    throw new WorkspaceWorktreeError(409, "Worktree removal is already in progress");
  }
  pendingWorktreeRemovalKeys.add(removalKey);
  pendingWorktreeRemovals.add(worktree.path);
  try {
    if (options.force !== true) {
      const status = await runGitAsync(
        worktree.path,
        ["--no-optional-locks", "status", "--porcelain=v1"],
        60_000,
      );
      if (status.status !== 0 || status.stdout.trim().length > 0) {
        throw new WorkspaceWorktreeError(409, "Worktree has uncommitted or untracked changes");
      }
    }

    // Held for the whole delete: git reads the other entries before it and drops this one after.
    const removed = await withWorktreeRemovalLock(workspaceRoot, () =>
      runGitAsync(
        workspaceRoot,
        ["worktree", "remove", ...(options.force ? ["--force"] : []), worktree.path],
        WORKTREE_REMOVE_TIMEOUT_MS,
      ),
    );
    if (removed.status !== 0) {
      throw new WorkspaceWorktreeError(
        409,
        removed.stderr.trim() || removed.stdout.trim() || "git worktree remove failed",
      );
    }
    return worktree;
  } finally {
    pendingWorktreeRemovalKeys.delete(removalKey);
    pendingWorktreeRemovals.delete(worktree.path);
  }
}

export async function resolveWorkspaceWorktree(
  workspace: Workspace,
  worktreeId: string | undefined,
  options: Pick<ListWorkspaceWorktreesOptions, "dataDir" | "includePendingRemovals"> = {},
): Promise<WorkspaceWorktree | undefined> {
  const requestedId = worktreeId?.trim() || MAIN_WORKTREE_ID;
  return (await listWorkspaceWorktrees(workspace, options)).find(
    (worktree) => worktree.id === requestedId,
  );
}

export async function resolveWorkspaceWorktreeForPath(
  workspace: Workspace,
  path: string | undefined,
  options: Pick<ListWorkspaceWorktreesOptions, "dataDir"> = {},
): Promise<WorkspaceWorktree | undefined> {
  const requestedPath = path?.trim();
  if (!requestedPath) return undefined;

  let best: WorkspaceWorktree | undefined;
  for (const worktree of await listWorkspaceWorktrees(workspace, options)) {
    if (!isPathWithin(worktree.path, requestedPath)) continue;
    if (!best || safeRealpath(worktree.path).length > safeRealpath(best.path).length) {
      best = worktree;
    }
  }
  return best;
}

export async function normalizeSessionWorktreeId(
  workspace: Workspace,
  requestedWorktreeId: string | undefined,
  options: Pick<ListWorkspaceWorktreesOptions, "dataDir"> = {},
): Promise<{ worktreeId: string; error?: string }> {
  const requestedId = requestedWorktreeId?.trim() || MAIN_WORKTREE_ID;
  const worktree = await resolveWorkspaceWorktree(workspace, requestedId, options);
  if (!worktree) {
    return { worktreeId: requestedId, error: "Unknown worktree" };
  }
  return { worktreeId: worktree.id };
}

export async function resolveWorkspaceSessionCwd(
  workspace: Workspace,
  worktreeId: string | undefined,
  options: Pick<ListWorkspaceWorktreesOptions, "dataDir"> = {},
): Promise<string | undefined> {
  const worktree = await resolveWorkspaceWorktree(workspace, worktreeId, options);
  return worktree?.path;
}
