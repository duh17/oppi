import { posix, resolve } from "node:path";

import type { Workspace } from "./types.js";

type WorkspaceNameId = Pick<Workspace, "id" | "name">;

/** Folder name Oppi derives from a workspace name: sandbox guest mount segment and default folders. */
export function workspaceSlug(workspace: WorkspaceNameId): string {
  return (
    (workspace.name || workspace.id)
      .toLowerCase()
      .replace(/[^a-z0-9-_]/g, "-")
      .replace(/-+/g, "-")
      .replace(/^-|-$/g, "") || workspace.id
  );
}

/** A sandbox workspace's cwd inside the VM: `/workspace/<slug>`. */
export function resolveSandboxGuestCwd(workspace: WorkspaceNameId): string {
  return posix.join("/workspace", workspaceSlug(workspace));
}

const MAX_HOST_FOLDER_SLUG = 64;

/** Display-form folder older builds stored for an empty sandbox workspace: untruncated slug. */
export function legacySandboxHostMount(workspace: WorkspaceNameId): string {
  return `~/sandbox/${workspaceSlug(workspace)}`;
}

/** Folder name a default folder uses: the slug truncated to fit, with no trailing dash. */
export function defaultHostFolderSlug(workspace: WorkspaceNameId): string {
  // A name is user text of any length; keep the folder name well under the 255-byte limit.
  return workspaceSlug(workspace).slice(0, MAX_HOST_FOLDER_SLUG).replace(/-+$/, "") || workspace.id;
}

/**
 * Absolute folder path Oppi claims under `parentDir` for a workspace with an empty folder:
 * `<parentDir>/<slug>`, else `<slug>-<id>` when that is taken. `claim` is the caller's
 * atomic "take this path": it creates the folder and returns true, or returns false when the path
 * is taken (another workspace stores it, or anything already exists there). The slug
 * alphabet has no `.`, so a folder can never collide with the `<id>.json` records beside it.
 * Throws when both are taken: two workspaces never share a folder.
 */
export function defaultHostWorkspaceFolder(
  parentDir: string,
  workspace: WorkspaceNameId,
  claim: (resolvedPath: string) => boolean,
): string {
  const slug = defaultHostFolderSlug(workspace);
  const plain = resolve(parentDir, slug);
  if (claim(plain)) return plain;
  const suffixed = resolve(parentDir, `${slug}-${workspace.id}`);
  if (claim(suffixed)) return suffixed;
  throw new Error(`No free default folder for workspace ${workspace.id}: ${suffixed} is taken`);
}
