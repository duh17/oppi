import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";

import { stabilizePiPackageDir, stablePiPackageDir } from "../src/pi-package-dir.js";

const RUNNING = "20260101-000000-000000000";
const NEXT = "20260102-000000-000000000";
const PACKAGE = join("node_modules", "@earendil-works", "pi-coding-agent");

describe("Pi's package directory in a session's prompt", () => {
  let root: string | undefined;

  afterEach(() => {
    if (root) {
      rmSync(root, { recursive: true, force: true });
      root = undefined;
    }
  });

  /** Two builds that each hold a Pi install, with `dist/current` naming `next`. */
  function layout(versions: { running: string; next: string }): { running: string; next: string } {
    root = mkdtempSync(join(tmpdir(), "oppi-pi-package-"));
    const paths = {
      running: join(root, "dist", ".builds", RUNNING, PACKAGE),
      next: join(root, "dist", ".builds", NEXT, PACKAGE),
    };
    for (const [id, path] of [
      [RUNNING, paths.running],
      [NEXT, paths.next],
    ] as const) {
      mkdirSync(join(root, "dist", ".builds", id, PACKAGE), { recursive: true });
      writeFileSync(
        join(path, "package.json"),
        JSON.stringify({
          name: "@earendil-works/pi-coding-agent",
          version: versions[id === RUNNING ? "running" : "next"],
        }),
      );
    }
    symlinkSync(join(".builds", NEXT), join(root, "dist", "current"));
    return paths;
  }

  it("names the package through the build link while the link holds the same Pi", () => {
    const { running, next } = layout({ running: "1.7.0", next: "1.7.0" });
    expect(stablePiPackageDir(running)).toBe(join(root!, "dist", "current", PACKAGE));
    // The link is a second name for the same install, so both builds send one string.
    expect(stablePiPackageDir(running)).toBe(stablePiPackageDir(next));
  });

  it("keeps the build's own path when the link holds another Pi version", () => {
    const { running } = layout({ running: "1.7.0", next: "1.8.0" });
    expect(stablePiPackageDir(running)).toBeUndefined();
  });

  it("keeps the build's own path outside the versioned layout", () => {
    expect(stablePiPackageDir(join(tmpdir(), "nowhere", PACKAGE))).toBeUndefined();
  });

  it("never overrides a package directory the owner set", () => {
    const pinned = { PI_PACKAGE_DIR: "/nix/store/pi" };
    stabilizePiPackageDir(pinned);
    expect(pinned.PI_PACKAGE_DIR).toBe("/nix/store/pi");
  });
});
