import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { stableBuildPath } from "./build-paths.js";
import { PI_PACKAGE_ENTRY } from "./pi-private.js";

/**
 * Pi's own system prompt names Pi's package directory (README, `docs/`, `examples/`), and its
 * codemode section names `docs/codemode.md` there. Pi resolves that directory from its installed
 * location, which in a versioned server build is `dist/.builds/<stamp>/node_modules/…`: every
 * restart would send a different prompt, and the cached prefix is paid again. Pi reads
 * `PI_PACKAGE_DIR` ahead of its own location, so the prompt names the same package through the
 * build's `current` link instead (`build-paths.ts`).
 *
 * Only where that link holds the same Pi version as the running copy: naming another version's
 * docs is worse than naming a path that changes. An owner's own `PI_PACKAGE_DIR` (Nix, Guix)
 * always wins.
 */
export function stabilizePiPackageDir(env: NodeJS.ProcessEnv = process.env): void {
  if (env.PI_PACKAGE_DIR) return;
  const stable = stablePiPackageDir(dirname(dirname(PI_PACKAGE_ENTRY)));
  if (stable) env.PI_PACKAGE_DIR = stable;
}

/** `packageDir` through its build's `current` link, when that holds the same Pi version. */
export function stablePiPackageDir(packageDir: string): string | undefined {
  const stable = stableBuildPath(packageDir);
  if (stable === packageDir) return undefined;
  const version = readVersion(packageDir);
  return version !== undefined && readVersion(stable) === version ? stable : undefined;
}

function readVersion(packageDir: string): string | undefined {
  const path = join(packageDir, "package.json");
  if (!existsSync(path)) return undefined;
  try {
    const version = (JSON.parse(readFileSync(path, "utf8")) as { version?: unknown }).version;
    return typeof version === "string" ? version : undefined;
  } catch {
    return undefined;
  }
}
