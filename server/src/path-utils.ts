/**
 * Shared path utilities: the single home-expansion, containment, and path-segment rules,
 * plus path normalization for git-status, workspace-review, and session routes.
 */

import { realpathSync } from "node:fs";
import { lstat, realpath } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, relative, sep } from "node:path";

/**
 * Expand a leading `~` or `~/` to `home`. `~user` forms, the empty string, and
 * everything else come back unchanged: `~bob/x` is not `<home>bob/x`.
 */
export function expandHome(path: string): string {
  return path === "~" || path.startsWith("~/") ? homedir() + path.slice(1) : path;
}

/**
 * Whether `candidate` is `root` or lies under it. The one containment rule.
 *
 * Both paths must be absolute (an empty or relative path is never contained, so it can't
 * silently mean the cwd). `..` segments and trailing separators are normalized first, the
 * comparison is case-sensitive, and a sibling that shares a name prefix (`/a/bc` vs `/a/b`)
 * is outside. The check is lexical: it does not follow symlinks, so a caller guarding a
 * filesystem boundary passes realpaths.
 */
export function isPathWithinRoot(candidate: string, root: string): boolean {
  if (!isAbsolute(candidate) || !isAbsolute(root)) return false;
  const rel = relative(root, candidate);
  return rel === "" || (rel !== ".." && !rel.startsWith(`..${sep}`) && !isAbsolute(rel));
}

const SAFE_PATH_SEGMENT = /^[A-Za-z0-9._-]{1,128}$/;

/**
 * `value` when it can name one file or directory under a parent without leaving it: a
 * string of at most 128 ASCII letters, digits, `.`, `_` or `-` that is not `.` or `..`.
 * Anything else, including a non-string, is null.
 */
export function safePathSegment(value: unknown): string | null {
  if (typeof value !== "string" || value === "." || value === "..") return null;
  return SAFE_PATH_SEGMENT.test(value) ? value : null;
}

/**
 * A percent-encoded URL path segment decoded to one name, or undefined when it does not
 * decode (a malformed `%` escape) or decodes to something containing `/`, `\` or NUL.
 */
export function decodePathSegment(segment: string): string | undefined {
  try {
    const decoded = decodeURIComponent(segment);
    return decoded.includes("/") || decoded.includes("\\") || decoded.includes("\0")
      ? undefined
      : decoded;
  } catch {
    return undefined;
  }
}

/**
 * The canonical path of an existing file or directory, or null: symlinks
 * resolved and, on a case-insensitive volume, the case stored on disk. This is
 * the kernel's realpath (what `fs/promises` `realpath` returns), not Node's JS
 * walk (`realpathSync`), which keeps the case it was given: a root canonicalized
 * one way and a file the other would not compare under `isPathWithinRoot`.
 */
export function canonicalRealPath(path: string): string | null {
  try {
    return realpathSync.native(path);
  } catch {
    return null;
  }
}

/**
 * The canonical path of an existing file, keeping the name the caller used.
 *
 * A file with a second hard link has several names to one inode, and `realpath`
 * answers with one of them, not necessarily the requested one: Bun's `realpath`
 * returns the other name of the same file. A read or an edit is about the name
 * it asked for, so for a regular file resolve the parent and keep the base name.
 * Anything else (a symlink, a directory, a path with a trailing slash that
 * names one) goes through `realpath` whole. The kernel's answer for the parent still
 * supplies the canonical case, and a failure to resolve either is the caller's
 * to report, as `realpath`'s own failure was.
 */
export async function canonicalFilePath(path: string): Promise<string> {
  const entry = await lstat(path);
  if (!entry.isFile() || entry.nlink < 2) return realpath(path);
  return join(await realpath(dirname(path)), basename(path));
}

/**
 * Normalize a file path for comparison.
 *
 * Trims whitespace, strips leading `./`, normalizes backslashes to forward slashes.
 * When `workspaceRoot` is provided and the path is absolute, attempts to relativize
 * it against the root.
 */
export function normalizePath(path: string, workspaceRoot?: string): string {
  let normalized = path.trim();
  if (!normalized) return "";

  while (normalized.startsWith("./")) {
    normalized = normalized.slice(2);
  }

  if (workspaceRoot && isAbsolute(normalized)) {
    const root = expandHome(workspaceRoot);
    if (isPathWithinRoot(normalized, root)) normalized = relative(root, normalized) || normalized;
  }

  return normalized.replace(/\\/g, "/");
}
