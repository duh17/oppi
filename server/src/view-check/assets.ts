/**
 * Where the checker reads what the app draws by: the native subset (`protocol/vega-lite-subset.json`),
 * the live document grammar (`protocol/live-documents.json`) and the Vega engine the app ships,
 * found through the bundled-library manifest (`protocol/libraries.json`), and the format table
 * (`protocol/formats.json`) file serving reads too (`src/formats.ts`). A build carries copies
 * in `<build>/view-check/` (`scripts/copy-view-check.mjs`), so the installed package checks
 * without a checkout; source runs (tsx, vitest) read the checkout's own files.
 */
import { existsSync, readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const file = fileURLToPath(import.meta.url);
const here = dirname(file);
// Built: <build>/src/view-check/assets.js -> <build>/view-check.
const bundled = resolve(here, "..", "..", "view-check");
// Source: server/src/view-check/assets.ts -> the repository root.
const checkout = resolve(here, "..", "..", "..");
const fromBundle = existsSync(join(bundled, "vega-lite-subset.json"));
// A built tree has no checkout around it to fall back on: its copy step did not run.
if (!fromBundle && file.endsWith(".js"))
  throw new Error(`${bundled} is missing; rebuild the server package`);

export const SUBSET_PATH = fromBundle
  ? join(bundled, "vega-lite-subset.json")
  : join(checkout, "protocol", "vega-lite-subset.json");

export const LIVE_DOCUMENTS_PATH = fromBundle
  ? join(bundled, "live-documents.json")
  : join(checkout, "protocol", "live-documents.json");

export const FORMATS_PATH = fromBundle
  ? join(bundled, "formats.json")
  : join(checkout, "protocol", "formats.json");

/** `protocol/libraries.json`: the libraries the app bundles, with each file's hash and size. */
export interface LibraryManifest {
  /** Repository folder the file and licence paths are relative to. */
  resources: string;
  libraries: Array<{
    name: string;
    version: string;
    runtime: "jsc" | "web";
    integrity: string;
    files: Array<{ path: string; source: string; sha256: string; bytes: number }>;
    licence: { spdx: string; file: string };
    importMap: Record<string, string>;
  }>;
}

const LIBRARIES_PATH = fromBundle
  ? join(bundled, "libraries.json")
  : join(checkout, "protocol", "libraries.json");

const manifest = JSON.parse(readFileSync(LIBRARIES_PATH, "utf8")) as LibraryManifest;
// The build copies each file to the same path under view-check/ (copy-view-check.mjs).
const libraryRoot = fromBundle ? bundled : join(checkout, manifest.resources);

/** The engine scripts in the order the checker runs them: Vega, then Vega-Lite on top of it. */
export const ENGINE_SCRIPTS = ["vega", "vega-lite"].flatMap((name) => {
  const library = manifest.libraries.find((entry) => entry.name === name);
  if (!library) throw new Error(`${LIBRARIES_PATH} lists no ${name}`);
  return library.files.map((file) => join(libraryRoot, file.path));
});
