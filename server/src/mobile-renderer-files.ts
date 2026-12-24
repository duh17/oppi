/** Where user mobile renderers live on disk (`MobileRendererRegistry.loadAllRenderers` loads them). */
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

import { readdirSyncSorted } from "./shared/dir-order.js";

/** Default directory for user-provided mobile renderers. */
export const MOBILE_RENDERERS_DIR = join(homedir(), ".pi", "agent", "mobile-renderers");

/**
 * Discover renderer files in the mobile-renderers directory.
 *
 * Every .ts/.js file in the directory is treated as a renderer module.
 * Returns absolute paths to discovered files, in filename byte order: renderers load in this
 * order and a later file replaces an earlier one's renderer for the same tool.
 */
export function discoverMobileRenderers(renderersDir: string = MOBILE_RENDERERS_DIR): string[] {
  if (!existsSync(renderersDir)) return [];

  const files: string[] = [];
  for (const entry of readdirSyncSorted(renderersDir)) {
    if (entry.startsWith(".")) continue;
    if (entry.endsWith(".ts") || entry.endsWith(".js")) {
      files.push(join(renderersDir, entry));
    }
  }
  return files;
}
