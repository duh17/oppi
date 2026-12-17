/**
 * `protocol/libraries.json` describes the bundled libraries exactly: every file is in the
 * checkout with the listed SHA-256 and size, every licence file ships as one of the notices
 * Settings › Acknowledgements lists (the app target's named resources in `project.yml`; the
 * app's `SettingsAcknowledgementsTests` holds the page to them), and the libraries a web view
 * loads stay inside their size budget.
 */
import { createHash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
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

  test("every third-party licence file is a notice the app bundles for Acknowledgements", () => {
    const appRoot = join(repo, "clients", "apple");
    const project = parse(readFileSync(join(appRoot, "project.yml"), "utf8")) as {
      targets: {
        Oppi: {
          sources: Array<
            string | { path: string; type?: string; buildPhase?: string; excludes?: string[] }
          >;
        };
      };
    };
    const resources = project.targets.Oppi.sources.flatMap((source) =>
      typeof source === "object" && source.buildPhase === "resources" ? [source.path] : [],
    );
    for (const library of manifest.libraries) {
      const hasSource = library.files.some((file) => file.source !== undefined);
      if (hasSource) {
        expect(
          library.integrity,
          `${library.name} has source files and must pin integrity`,
        ).toBeDefined();
        expect(
          library.licence,
          `${library.name} has source files and must declare a licence`,
        ).toBeDefined();
      }
      if (library.integrity) {
        expect(library.licence, `${library.name} must declare a licence`).toBeDefined();
      }
      if (!library.licence) continue;
      const notice = relative(appRoot, join(repo, manifest.resources, library.licence.file));
      expect(resources, library.name).toContain(notice);
    }

    const oppiGroup = project.targets.Oppi.sources.find(
      (source) => typeof source === "object" && source.path === "Oppi" && source.type === "group",
    );
    expect(oppiGroup, "Oppi group source must exist").toBeDefined();
    expect(
      typeof oppiGroup === "object" ? oppiGroup.excludes : undefined,
      "Oppi group must exclude Resources/Libraries from flat copy",
    ).toContain("Resources/Libraries");

    const librariesFolder = project.targets.Oppi.sources.find(
      (source) =>
        typeof source === "object" &&
        source.path === "Oppi/Resources/Libraries" &&
        source.type === "folder" &&
        source.buildPhase === "resources",
    );
    expect(librariesFolder, "Oppi/Resources/Libraries must be a folder resource").toBeDefined();
  });

  test("web libraries fit the size budget", () => {
    const webBytes = manifest.libraries
      .filter((library) => library.runtime === "web")
      .flatMap((library) => library.files)
      .reduce((total, file) => total + file.bytes, 0);
    expect(webBytes).toBeGreaterThan(0);
    expect(webBytes).toBeLessThanOrEqual(WEB_BUDGET_BYTES);
  });

  test("every web importMap entry resolves to bundled files", () => {
    const specifiers = new Set<string>();
    for (const library of manifest.libraries.filter((entry) => entry.runtime === "web")) {
      const filePaths = new Set(library.files.map((file) => file.path));
      for (const [specifier, rawTarget] of Object.entries(library.importMap)) {
        specifiers.add(specifier);
        expect(specifier.endsWith("/"), `${specifier} -> ${rawTarget}: trailing-slash parity`).toBe(
          rawTarget.endsWith("/"),
        );
        const target = rawTarget.replace(/^\/+/, "");
        const resolved = `Libraries/${library.name}/${library.version}/${target}`;
        if (target.endsWith("/")) {
          const matches = library.files.filter((file) => file.path.startsWith(resolved));
          expect(matches.length, `${specifier} -> ${resolved}`).toBeGreaterThan(0);
          for (const match of matches) {
            expect(existsSync(join(repo, manifest.resources, match.path)), match.path).toBe(true);
          }
        } else {
          expect(filePaths.has(resolved), `${specifier} -> ${resolved}`).toBe(true);
          expect(existsSync(join(repo, manifest.resources, resolved)), resolved).toBe(true);
        }
      }
    }
    expect(specifiers).toContain("three");
    expect(specifiers).toContain("three/addons/");
    expect(specifiers).toContain("oppi/stage");
  });
});
