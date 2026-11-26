import { createHash } from "node:crypto";
import type { IncomingMessage, ServerResponse } from "node:http";
import type { Dirent, Stats } from "node:fs";
import { lstat, opendir } from "node:fs/promises";
import { join, relative } from "node:path";
import { resolveWorkspaceFileRoot } from "../current-file.js";
import {
  directoryListingResponse,
  listDirectoryEntries,
  listingCursor,
  resolveContainedPathResult,
} from "../directory-listing.js";
import { CREDENTIAL_READ_REFUSAL, isCredentialPath, protectedRoots } from "../file-edit-owner.js";
import {
  decodeWorkspaceRoutePath,
  SEARCH_IGNORE_DIRS,
  SEARCH_ROOT_IGNORE_DIRS,
} from "../file-serving-policy.js";
import { execGit, gitTrustForWorkspace, HOST_GIT_TRUST, type GitTrust } from "../git-safe.js";
import { isNotModified, sendNotModified } from "../http-conditional.js";
import type { FileIndexResponse, Workspace } from "../types.js";
import { resolveWorkspaceUserPath } from "../workspace-user-path.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

export {
  getContentType,
  isBrowseMediaContentType,
  isStreamingMediaContentType,
  SEARCH_IGNORE_DIRS,
  SEARCH_ROOT_IGNORE_DIRS,
} from "../file-serving-policy.js";
export {
  listDirectoryEntries,
  resolveContainedPath as resolveWorkspaceFilePath,
} from "../directory-listing.js";

const WALK_MAX_DEPTH = 12;
const MAX_INDEX_PATHS = 50_000;
const MAX_WALK_DIRECTORIES = 10_000;
const MAX_WALK_ENTRIES = 100_000;
const MAX_WALK_ENTRIES_PER_DIRECTORY = MAX_WALK_ENTRIES;
const GIT_LIST_TIMEOUT_MS = 10_000;
// Room for MAX_INDEX_PATHS long paths; a larger listing fails and falls back to the walk.
const GIT_LIST_MAX_BUFFER = 32 * 1024 * 1024;
const LSTAT_BATCH = 256;
// Far deeper than real trees. Also bounds the parent-directory check below.
const MAX_INDEX_PATH_SEGMENTS = 64;

interface SearchWalkResult {
  paths: string[];
  truncated: boolean;
}

interface SearchDirectoryReadResult {
  entries: Dirent[];
  truncated: boolean;
  stopTraversal: boolean;
}

function compareSearchNames(lhs: string, rhs: string): number {
  if (lhs === rhs) return 0;
  return lhs < rhs ? -1 : 1;
}

/**
 * Walk the workspace filesystem without consulting Git's ignore rules. Used
 * for sandbox workspaces and for host workspaces outside a Git repository.
 *
 * Directory streams are bounded before sorting, and both directory and entry
 * budgets include filtered/empty work. Entries read within the bound are
 * sorted before traversal. `Dirent.isDirectory()` is intentionally used
 * without stat or realpath; symbolic links are leaves and are not indexed or
 * followed.
 */
async function walkDirectoryForSearch(root: string): Promise<SearchWalkResult> {
  const paths: string[] = [];
  let truncated = false;
  let pathLimitExceeded = false;
  let globalBudgetExceeded = false;
  let visitedDirectories = 0;
  let scannedEntries = 0;

  async function readDirectoryEntries(dir: string): Promise<SearchDirectoryReadResult> {
    let directory: Awaited<ReturnType<typeof opendir>>;
    try {
      directory = await opendir(dir);
    } catch {
      return { entries: [], truncated: true, stopTraversal: false };
    }

    const entries: Dirent[] = [];
    let directoryTruncated = false;
    let stopTraversal = false;
    let readFailed = false;
    let reachedEnd = false;
    try {
      while (entries.length < MAX_WALK_ENTRIES_PER_DIRECTORY && scannedEntries < MAX_WALK_ENTRIES) {
        const entry = await directory.read();
        if (entry === null) {
          reachedEnd = true;
          break;
        }
        scannedEntries += 1;
        entries.push(entry);
      }

      // Probe once beyond either budget. An extra entry proves that the
      // directory/global budget was exceeded; discard the partial subset so
      // traversal never exposes an arbitrary filesystem-order prefix.
      if (!reachedEnd) {
        const extraEntry = await directory.read();
        if (extraEntry !== null) {
          scannedEntries += 1;
          directoryTruncated = true;
          stopTraversal = scannedEntries > MAX_WALK_ENTRIES;
        } else {
          reachedEnd = true;
        }
      }
    } catch {
      readFailed = true;
    } finally {
      try {
        await directory.close();
      } catch {
        readFailed = true;
      }
    }

    if (readFailed || directoryTruncated) {
      return { entries: [], truncated: true, stopTraversal };
    }

    entries.sort((lhs, rhs) => compareSearchNames(lhs.name, rhs.name));
    return { entries, truncated: false, stopTraversal: false };
  }

  async function walk(dir: string, depth: number): Promise<void> {
    if (pathLimitExceeded || globalBudgetExceeded) return;
    if (depth > WALK_MAX_DEPTH || scannedEntries >= MAX_WALK_ENTRIES) {
      truncated = true;
      return;
    }
    if (visitedDirectories >= MAX_WALK_DIRECTORIES) {
      truncated = true;
      return;
    }
    visitedDirectories += 1;

    const directoryResult = await readDirectoryEntries(dir);
    if (directoryResult.stopTraversal) {
      globalBudgetExceeded = true;
      truncated = true;
      return;
    }
    if (directoryResult.truncated) truncated = true;

    for (const dirent of directoryResult.entries) {
      if (pathLimitExceeded || globalBudgetExceeded) return;
      if (depth === 0 && SEARCH_ROOT_IGNORE_DIRS.has(dirent.name)) continue;
      if (dirent.isSymbolicLink()) continue;

      if (dirent.isDirectory()) {
        if (SEARCH_IGNORE_DIRS.has(dirent.name)) continue;
        if (depth >= WALK_MAX_DEPTH) {
          truncated = true;
          continue;
        }
        await walk(join(dir, dirent.name), depth + 1);
        continue;
      }

      if (dirent.name === ".DS_Store") continue;
      const path = relative(root, join(dir, dirent.name)).replaceAll("\\", "/");

      if (paths.length >= MAX_INDEX_PATHS) {
        pathLimitExceeded = true;
        truncated = true;
        return;
      }
      paths.push(path);
    }
  }

  await walk(root, 0);
  return { paths, truncated };
}

/**
 * The walk's name rules, applied to a path from the Git index. The index is
 * repository data, not a listing: a crafted one can hold `../x` or `/x`, which
 * `git ls-files` prints as is, or a name thousands of segments deep. Only
 * plain relative segments pass, at most MAX_INDEX_PATH_SEGMENTS of them.
 */
function isIndexablePath(path: string): boolean {
  const segments = path.split("/");
  if (segments.length > MAX_INDEX_PATH_SEGMENTS) return false;
  if (segments.some((segment) => segment === "" || segment === "." || segment === "..")) {
    return false;
  }
  if (SEARCH_ROOT_IGNORE_DIRS.has(segments[0] ?? "")) return false;
  for (let i = 0; i < segments.length - 1; i++) {
    if (SEARCH_IGNORE_DIRS.has(segments[i] ?? "")) return false;
  }
  return segments[segments.length - 1] !== ".DS_Store";
}

/**
 * Files Git sees under `root`: tracked plus untracked files that no ignore
 * rule matches, the same set terminal Pi offers for `@`. Null when `root` is
 * not inside a repository or git fails, so the caller walks instead.
 *
 * Host trust only: sandbox git may run a fixed set of read commands against a
 * shadow git dir, and `ls-files` is not one of them.
 */
async function listGitVisibleFiles(root: string): Promise<SearchWalkResult | null> {
  const { error, stdout } = await execGit(
    HOST_GIT_TRUST,
    root,
    ["ls-files", "-z", "--cached", "--others", "--exclude-standard"],
    { timeout: GIT_LIST_TIMEOUT_MS, maxBuffer: GIT_LIST_MAX_BUFFER, encoding: "utf8" },
  );
  if (error) return null;

  // A conflicted path is listed once per stage.
  const candidates = [...new Set(String(stdout).split("\0"))]
    .filter(isIndexablePath)
    .sort(compareSearchNames);

  // What the walk would reach: a regular file under real directories, with
  // no symlink anywhere on the way. This also drops submodule checkouts and
  // tracked files deleted from the working tree. Each directory is checked once.
  const lstatOrNull = (path: string): Promise<Stats | null> =>
    lstat(join(root, path)).catch(() => null);
  const parentOf = (path: string): string => path.slice(0, Math.max(0, path.lastIndexOf("/")));
  const directories = new Map<string, Promise<boolean>>([["", Promise.resolve(true)]]);
  const isRealDirectory = (dir: string): Promise<boolean> => {
    let known = directories.get(dir);
    if (!known) {
      known = (async () =>
        (await isRealDirectory(parentOf(dir))) &&
        (await lstatOrNull(dir))?.isDirectory() === true)();
      directories.set(dir, known);
    }
    return known;
  };
  const isReachableFile = async (path: string): Promise<boolean> =>
    (await isRealDirectory(parentOf(path))) && (await lstatOrNull(path))?.isFile() === true;

  const paths: string[] = [];
  for (let start = 0; start < candidates.length; start += LSTAT_BATCH) {
    const batch = candidates.slice(start, start + LSTAT_BATCH);
    const reachable = await Promise.all(batch.map(isReachableFile));
    for (const [offset, ok] of reachable.entries()) {
      if (!ok) continue;
      if (paths.length >= MAX_INDEX_PATHS) return { paths, truncated: true };
      paths.push(batch[offset] as string);
    }
  }
  return { paths, truncated: false };
}

// ─── File Index Cache ───

/**
 * How stale an index may be. No cheap version covers a whole tree (a folder's
 * mtime misses a change one level down), so the bound is time: a listing is
 * at most this old, and the client revalidates it on each appear.
 */
const FILE_INDEX_TTL_MS = 30_000; // 30 seconds

interface CachedFileIndex extends VersionedFileIndex {
  timestamp: number;
}

/** An index and its `ETag`: the hash of its paths, so an unchanged listing answers `304`. */
export interface VersionedFileIndex extends FileIndexResponse {
  etag: string;
}

const fileIndexCache = new Map<string, CachedFileIndex>();

/**
 * Get file index for a workspace, using cache when fresh. A host workspace in
 * a Git repository lists what Git sees; anything else walks the filesystem.
 */
export async function getFileIndex(
  workspaceRoot: string,
  trust: GitTrust,
): Promise<VersionedFileIndex> {
  // Host and sandbox list a shared directory differently.
  const cacheKey = `${trust.kind}\0${workspaceRoot}`;
  const cached = fileIndexCache.get(cacheKey);
  if (cached && Date.now() - cached.timestamp < FILE_INDEX_TTL_MS) {
    return { paths: cached.paths, truncated: cached.truncated, etag: cached.etag };
  }

  const result =
    (trust.kind === "host" ? await listGitVisibleFiles(workspaceRoot) : null) ??
    (await walkDirectoryForSearch(workspaceRoot));
  const hash = createHash("sha256");
  for (const path of result.paths) hash.update(path).update("\0");
  hash.update(result.truncated ? "truncated" : "complete");
  const versioned = { ...result, etag: `"paths-${hash.digest("base64url")}"` };
  fileIndexCache.set(cacheKey, { ...versioned, timestamp: Date.now() });
  return versioned;
}

export function createWorkspaceFileRoutes(
  ctx: RouteContext,
  helpers: RouteHelpers,
): RouteDispatcher {
  async function resolveWorkspaceRootForFileRequest(
    workspace: Workspace,
    url: URL,
    res: ServerResponse,
  ): Promise<string | null> {
    const root = await resolveWorkspaceFileRoot(
      workspace,
      url.searchParams.get("worktreeId") ?? undefined,
      ctx.storage.getDataDir(),
    );
    if (!root) helpers.error(res, 404, "Worktree not found");
    return root;
  }

  async function handleListDirectory(
    wsId: string,
    requestedPath: string,
    url: URL,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const workspaceRoot = await resolveWorkspaceRootForFileRequest(workspace, url, res);
    if (!workspaceRoot) return;
    // Strip trailing slash for path resolution
    const dirPath = requestedPath.endsWith("/") ? requestedPath.slice(0, -1) : requestedPath;
    const mappedPath = resolveWorkspaceUserPath({
      workspace,
      requestedPath: dirPath || ".",
      root: workspaceRoot,
    });
    if (!mappedPath) {
      helpers.error(res, 403, "Path is outside the workspace");
      return;
    }
    const confineSymlinks = workspace.runtime === "sandbox";
    // A credential folder (a checkout's `.ssh`) is listed in its parent but
    // does not open, like the files in it (`/files/current`).
    const dir = await resolveContainedPathResult(workspaceRoot, mappedPath, { confineSymlinks });
    if (dir.kind === "ok") {
      const roots = protectedRoots({ dataDir: ctx.storage.getDataDir(), agentDir: () => null });
      if (!roots || isCredentialPath(dir.path, roots)) {
        helpers.json(res, CREDENTIAL_READ_REFUSAL, 403);
        return;
      }
    }
    const result = await listDirectoryEntries(workspaceRoot, mappedPath, {
      confineSymlinks,
      after: listingCursor(url),
    });

    if (result.kind === "outside-root") {
      helpers.error(res, 403, "Path is outside the workspace");
      return;
    }
    if (result.kind === "not-found") {
      helpers.error(res, 404, "Directory not found");
      return;
    }

    helpers.json(res, directoryListingResponse(requestedPath || "/", result));
  }

  async function handleFileIndex(
    wsId: string,
    url: URL,
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const workspaceRoot = await resolveWorkspaceRootForFileRequest(workspace, url, res);
    if (!workspaceRoot) return;
    const mappedRoot = resolveWorkspaceUserPath({
      workspace,
      requestedPath: ".",
      root: workspaceRoot,
    });
    if (!mappedRoot) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const { etag, ...index } = await getFileIndex(mappedRoot, gitTrustForWorkspace(workspace));
    const headers = { ETag: etag, "Cache-Control": "private, no-cache" };
    if (isNotModified(req.headers, etag)) {
      sendNotModified(res, headers);
      return;
    }
    helpers.compressedJson(req, res, index, 200, headers);
  }

  return async ({ method, path, url, req, res }) => {
    const normalizedMethod = method.toUpperCase();

    // GET /workspaces/:id/paths — flat path list for client-side fuzzy search.
    const pathsMatch = path.match(/^\/workspaces\/([^/]+)\/paths$/);
    if (pathsMatch && normalizedMethod === "GET") {
      await handleFileIndex(pathsMatch[1], url, req, res);
      return true;
    }

    // GET /workspaces/:id/contents[/path] — directory contents for file browser.
    const contentsRootMatch = path.match(/^\/workspaces\/([^/]+)\/contents$/);
    if (contentsRootMatch && normalizedMethod === "GET") {
      await handleListDirectory(contentsRootMatch[1], "", url, res);
      return true;
    }

    const contentsMatch = path.match(/^\/workspaces\/([^/]+)\/contents\/(.*)$/);
    if (contentsMatch && normalizedMethod === "GET") {
      const requestedPath = decodeWorkspaceRoutePath(contentsMatch[2]);
      if (requestedPath === null) {
        helpers.error(res, 400, "Invalid file path encoding");
        return true;
      }

      await handleListDirectory(contentsMatch[1], requestedPath, url, res);
      return true;
    }

    return false;
  };
}
