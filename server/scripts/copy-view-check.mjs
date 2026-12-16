// Copies what `oppi render`'s checker reads (src/view-check/assets.ts) into <build>/view-check:
// the native subset, live document grammar and format table (which file serving reads too) from
// protocol/, and the Vega engine the app ships
// with its licences: the JavaScriptCore libraries of protocol/libraries.json, under the same
// paths. copy-oppi-docs.mjs runs it, so every build that bundles the docs (npm build, prepare,
// the dev restart's versioned builds, the test build) bundles these too.
import { cpSync, existsSync, mkdirSync, readFileSync, rmSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const serverRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const repoRoot = resolve(serverRoot, "..");

const libraries = JSON.parse(readFileSync(join(repoRoot, "protocol/libraries.json"), "utf8"));
const engine = libraries.libraries.filter((library) => library.runtime === "jsc");
const enginePaths = new Set([
  ...engine.flatMap((library) => library.files.map((file) => file.path)),
  ...engine.map((library) => library.licence.file),
]);

/** Target path under <build>/view-check → its source in the repository. */
export const VIEW_CHECK_FILES = {
  "vega-lite-subset.json": "protocol/vega-lite-subset.json",
  "live-documents.json": "protocol/live-documents.json",
  "libraries.json": "protocol/libraries.json",
  "formats.json": "protocol/formats.json",
  ...Object.fromEntries([...enginePaths].map((path) => [path, `${libraries.resources}/${path}`])),
};

export function copyViewCheck(buildRoot) {
  const missing = Object.values(VIEW_CHECK_FILES).filter(
    (source) => !existsSync(join(repoRoot, source)),
  );
  // A build without them would ship an `oppi render` that cannot check anything. The container
  // build copies them in beside docs/ (server/Dockerfile, .dockerignore).
  if (missing.length > 0)
    throw new Error(`oppi render's checker files are missing: ${missing.join(", ")}`);
  const target = join(buildRoot, "view-check");
  rmSync(target, { recursive: true, force: true });
  for (const [name, source] of Object.entries(VIEW_CHECK_FILES)) {
    mkdirSync(dirname(join(target, name)), { recursive: true });
    cpSync(join(repoRoot, source), join(target, name));
  }
}
