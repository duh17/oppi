import { existsSync } from "node:fs";
import { join } from "node:path";

/**
 * The versioned build layout a dev server runs from: `dist/.builds/<stamp>/` holds one complete
 * build and `dist/current` names one of them (each restart builds the next and swaps the link).
 * A path inside a build therefore changes at every restart, and anything that reaches a session's
 * system prompt has to name the build some other way: a prompt is paid for once per cached
 * prefix, so a restart that changes one byte of it re-bills the whole prefix.
 *
 * The link reaches the same directory the build's own path did. A layout without `.builds`, such
 * as a plain `npm run build`, leaves the path alone.
 */
const VERSIONED_BUILD_PATH = /^(.*)[\\/]\.builds[\\/][^\\/]+[\\/](.+)$/;

/** `path` reached through its build's `current` link, or `path` when it names no build stamp. */
export function stableBuildPath(path: string): string {
  const [, buildsParent, inside] = VERSIONED_BUILD_PATH.exec(path) ?? [];
  if (!buildsParent || !inside) return path;
  const stable = join(buildsParent, "current", inside);
  return existsSync(stable) ? stable : path;
}
