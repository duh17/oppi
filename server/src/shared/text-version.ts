/**
 * What a guarded text edit goes by, for every server that takes one (this server's editor in
 * `workspace-file-edit.ts`, and the Pi Roam plugin): which bytes are text, how many, and the
 * version a save names in `If-Match`. No file access, so the plugin can bundle it.
 */
import { createHash } from "node:crypto";

export const MAX_WORKSPACE_FILE_EDIT_BYTES = 1_048_576; // 1 MiB

/** The strong tag of a file's bytes. */
export function workspaceFileEtag(bytes: Uint8Array): string {
  return `"sha256-${createHash("sha256").update(bytes).digest("hex")}"`;
}

/** Whether `bytes` are UTF-8 text without NUL. */
export function isPlainText(bytes: Uint8Array): boolean {
  if (bytes.includes(0)) return false;
  try {
    new TextDecoder("utf-8", { fatal: true }).decode(bytes);
    return true;
  } catch {
    return false;
  }
}
