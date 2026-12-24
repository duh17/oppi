import { statSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, relative, resolve, sep } from "node:path";

import { canonicalRealPath, isPathWithinRoot } from "./shared/path-utils.js";

/**
 * Reads an HTML page makes of its own folder. The app sends the page's folder
 * as `pageRoot` beside the file's `path` (`/files/current`, and the git blob
 * route for a page at a revision). Such a read serves only a file inside that
 * folder, by the name asked for and again after symlinks, never a dot file or
 * anything below a dot folder, never a credential, and nothing at all when the
 * folder is `/`, the home folder or one of its ancestors, or exactly one of
 * the home's broad user folders.
 */

/** Query key naming the page's folder, in the origin's own path form. */
export const PAGE_ROOT_QUERY = "pageRoot";

/** The 403 body answering a page read outside what its folder may serve. */
export const PAGE_FOLDER_REFUSED = {
  error: "Outside the page's folder",
  code: "page_folder",
} as const;

/** Home folders too broad to be a page's folder; their subfolders are fine. */
const BROAD_HOME_FOLDERS = ["Desktop", "Documents", "Downloads", "Library"];

/** macOS's data volume, where `/Users` and the rest of the writable disk also live. */
const DATA_VOLUME = "/System/Volumes/Data";

/** A folder's device and inode, or null when it cannot be read. */
function folderIdentity(path: string): string | null {
  try {
    const stat = statSync(path);
    return `${stat.dev}:${stat.ino}`;
  } catch {
    return null;
  }
}

/**
 * Whether a page in `folder` (a real path) reads nothing beside itself: `/`,
 * the home folder or any of its ancestors, or exactly ~/Desktop, ~/Documents,
 * ~/Downloads or ~/Library. Folders compare by device and inode, so another
 * spelling of one (macOS's `/System/Volumes/Data/...` firmlinks, another
 * letter case) is the same folder; one that cannot be read counts as broad.
 */
export function isBroadPageFolder(folder: string, home: string = homedir()): boolean {
  const identity = folderIdentity(folder);
  if (identity === null) return true;
  const realHome = canonicalRealPath(home) ?? resolve(home);
  const broad = new Set<string>();
  const add = (path: string): void => {
    const id = folderIdentity(path);
    if (id !== null) broad.add(id);
  };
  // The home and every ancestor, in its own spelling and on the data volume.
  for (const start of [realHome, DATA_VOLUME + realHome]) {
    for (let dir = start; ; dir = dirname(dir)) {
      add(dir);
      if (dirname(dir) === dir) break;
    }
  }
  for (const name of BROAD_HOME_FOLDERS) add(join(realHome, name));
  return broad.has(identity);
}

/**
 * Whether `file` lies inside `folder` with no segment of the path between them
 * starting with `.`: no dot file, nothing in a dot folder, and no `..`.
 */
export function isInsidePageFolder(folder: string, file: string): boolean {
  if (!isPathWithinRoot(file, folder)) return false;
  const rel = relative(folder, file);
  return rel !== "" && !rel.split(sep).some((segment) => segment.startsWith("."));
}

/**
 * Whether a page whose folder resolved to `folder` may read `file`: the folder
 * is not broad, and the file is inside it both by the name asked for and by
 * its real path. Every path is absolute; lexical ones may hold `..`.
 */
export function allowsPageFolderRead(
  folder: { lexicalPath: string; realPath: string },
  file: { lexicalPath: string; realPath: string },
  home?: string,
): boolean {
  return (
    !isBroadPageFolder(folder.realPath, home) &&
    isInsidePageFolder(resolve(folder.lexicalPath), resolve(file.lexicalPath)) &&
    isInsidePageFolder(folder.realPath, file.realPath)
  );
}

/** Whether a requested path names a `..` segment, which no page read sends. */
export function hasParentSegment(path: string): boolean {
  return path.split(/[\\/]/).includes("..");
}
