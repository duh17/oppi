/**
 * The Vega engine the app ships, which the checker runs: found through the bundled-library
 * manifest (`protocol/libraries.json`), in the build's `<build>/view-check/` or the checkout
 * (`src/protocol-files.ts`).
 */
import { readFileSync } from "node:fs";
import { join } from "node:path";

import { BUNDLE_DIR, CHECKOUT_DIR, LIBRARIES_PATH } from "../protocol-files.js";

/** `protocol/libraries.json`: the libraries the app bundles, with each file's hash and size. */
export interface LibraryManifest {
  /** Repository folder the file and licence paths are relative to. */
  resources: string;
  libraries: Array<{
    name: string;
    version: string;
    runtime: "jsc" | "web";
    integrity?: string;
    files: Array<{
      path: string;
      source?: string;
      minify?: boolean;
      sha256: string;
      bytes: number;
    }>;
    licence?: { spdx: string; file: string };
    importMap: Record<string, string>;
  }>;
}

const manifest = JSON.parse(readFileSync(LIBRARIES_PATH, "utf8")) as LibraryManifest;
// The build copies each file to the same path under view-check/ (copy-view-check.mjs).
const libraryRoot = BUNDLE_DIR ?? join(CHECKOUT_DIR, manifest.resources);

/** The engine scripts in the order the checker runs them: Vega, then Vega-Lite on top of it. */
export const ENGINE_SCRIPTS = ["vega", "vega-lite"].flatMap((name) => {
  const library = manifest.libraries.find((entry) => entry.name === name);
  if (!library) throw new Error(`${LIBRARIES_PATH} lists no ${name}`);
  return library.files.map((file) => join(libraryRoot, file.path));
});
