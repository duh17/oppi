/** The folder Pi's resource operations read, and which sandboxes can write in it. */

import { resolveHostPath } from "./host.js";
import { sandboxMountRoots } from "./sandbox-host-extensions.js";
import { isPathWithinRoot } from "./shared/path-utils.js";
import type { Workspace } from "./types.js";

export interface PiResourceFolder {
  /** Absolute: the child process works in another directory. */
  cwd: string;
  /** A sandbox can write the folder: it is a sandbox workspace's own or inside one. */
  inSandbox: boolean;
  /** A sandbox workspace's folder is inside it, where its Pi files can lead by a link or a setting. */
  holdsSandbox: boolean;
  /** For an Oppi-managed worktree, the main checkout whose trust decision it takes. */
  inheritedTrustCwd?: string;
}

/** The folders of the sandbox workspaces, as named and as resolved, case-folded. */
export function sandboxMounts(workspaces: readonly Workspace[]): string[] {
  return workspaces
    .filter((workspace) => workspace.runtime === "sandbox")
    .flatMap((workspace) => sandboxMountRoots(resolveHostPath(workspace.hostMount)));
}

/**
 * Decided by who can write the folder, not by whose workspace asks: a computer workspace can share
 * a sandbox's folder. `workspaces` are all of the server's.
 */
export function piResourceFolder(
  cwd: string,
  workspaces: readonly Workspace[],
  inheritedTrustCwd?: string,
): PiResourceFolder {
  const mounts = sandboxMounts(workspaces);
  const places = sandboxMountRoots(cwd);
  const some = (matches: (place: string, mount: string) => boolean): boolean =>
    places.some((place) => mounts.some((mount) => matches(place, mount)));
  return {
    cwd,
    inSandbox: some((place, mount) => isPathWithinRoot(place, mount)),
    holdsSandbox: some((place, mount) => isPathWithinRoot(mount, place)),
    inheritedTrustCwd,
  };
}
