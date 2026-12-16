/**
 * `protocol/libraries.json` describes the bundled libraries exactly: every file is in the
 * checkout with the listed SHA-256 and size, every licence file ships as one of the notices
 * Settings › Acknowledgements lists (the app target's named resources in `project.yml`; the
 * app's `SettingsAcknowledgementsTests` holds the page to them), and the libraries a web view
 * loads stay inside their size budget.
 */
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { join, relative } from "node:path";
import { describe, expect, test } from "vitest";
import { parse } from "yaml";

import type { LibraryManifest } from "../src/view-check/assets.js";

const repo = join(import.meta.dirname, "..", "..");
const manifest = JSON.parse(
  readFileSync(join(repo, "protocol", "libraries.json"), "utf8"),
) as LibraryManifest;
const WEB_BUDGET_BYTES = 3 * 1024 * 1024;

describe("protocol/libraries.json", () => {
  test.each(manifest.libraries.flatMap((library) => library.files))(
    "$path matches its hash and size",
    ({ path, sha256, bytes }) => {
      const data = readFileSync(join(repo, manifest.resources, path));
      expect(data.byteLength).toBe(bytes);
      expect(createHash("sha256").update(data).digest("hex")).toBe(sha256);
    },
  );

  test("every licence file is a notice the app bundles for Acknowledgements", () => {
    const appRoot = join(repo, "clients", "apple");
    const project = parse(readFileSync(join(appRoot, "project.yml"), "utf8")) as {
      targets: { Oppi: { sources: Array<string | { path: string; buildPhase?: string }> } };
    };
    const resources = project.targets.Oppi.sources.flatMap((source) =>
      typeof source === "object" && source.buildPhase === "resources" ? [source.path] : [],
    );
    for (const library of manifest.libraries) {
      const notice = relative(appRoot, join(repo, manifest.resources, library.licence.file));
      expect(resources, library.name).toContain(notice);
    }
  });

  test("web libraries fit the size budget", () => {
    const webBytes = manifest.libraries
      .filter((library) => library.runtime === "web")
      .flatMap((library) => library.files)
      .reduce((total, file) => total + file.bytes, 0);
    expect(webBytes).toBeLessThanOrEqual(WEB_BUDGET_BYTES);
  });
});
