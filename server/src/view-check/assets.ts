/**
 * Where the checker reads what the app draws by: the native subset (`protocol/vega-lite-subset.json`),
 * the live document grammar (`protocol/live-documents.json`) and the Vega engine the app ships
 * (`clients/apple/Oppi/Resources/VegaEngine`). A build carries copies in `<build>/view-check/`
 * (`scripts/copy-view-check.mjs`), so the installed package checks without a checkout; source
 * runs (tsx, vitest) read the checkout's own files.
 */
import { existsSync } from "node:fs";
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

export const ENGINE_DIR = fromBundle
  ? join(bundled, "VegaEngine")
  : join(checkout, "clients", "apple", "Oppi", "Resources", "VegaEngine");
