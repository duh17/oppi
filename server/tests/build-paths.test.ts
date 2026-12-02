import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";

import { stableBuildPath } from "../src/build-paths.js";

describe("stableBuildPath", () => {
  let root: string | undefined;

  afterEach(() => {
    if (root) {
      rmSync(root, { recursive: true, force: true });
      root = undefined;
    }
  });

  /** The versioned layout: two builds, with `dist/current` naming `current`. */
  function layout(current = "20260101-000000-000000000"): string {
    root = mkdtempSync(join(tmpdir(), "oppi-build-paths-"));
    for (const id of ["20260101-000000-000000000", "20260102-000000-000000000"]) {
      mkdirSync(join(root, "dist", ".builds", id, "docs", "oppi"), { recursive: true });
      writeFileSync(join(root, "dist", ".builds", id, "docs", "oppi", "index.md"), `# ${id}\n`);
    }
    symlinkSync(join(".builds", current), join(root, "dist", "current"));
    return root;
  }

  it("names the same build through its link, so two builds reach one path", () => {
    const root = layout();
    const [first, second] = ["20260101-000000-000000000", "20260102-000000-000000000"];
    const stable = join(root, "dist", "current", "docs", "oppi");

    expect(stableBuildPath(join(root, "dist", ".builds", first!, "docs", "oppi"))).toBe(stable);
    expect(stableBuildPath(join(root, "dist", ".builds", second!, "docs", "oppi"))).toBe(stable);
  });

  it("keeps a path that names no build, and one whose build link is missing", () => {
    const path = "/usr/local/lib/node_modules/oppi-server/dist/docs/oppi";
    expect(stableBuildPath(path)).toBe(path);
    expect(stableBuildPath(join(tmpdir(), "nowhere", "dist", ".builds", "a", "docs"))).toBe(
      join(tmpdir(), "nowhere", "dist", ".builds", "a", "docs"),
    );
  });
});
