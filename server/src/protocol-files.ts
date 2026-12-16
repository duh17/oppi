/**
 * Where the server reads the protocol files it ships: the native subset
 * (`protocol/vega-lite-subset.json`), the live document grammar (`protocol/live-documents.json`),
 * the bundled-library manifest (`protocol/libraries.json`) and the format table
 * (`protocol/formats.json`). A build carries copies in `<build>/view-check/`
 * (`scripts/copy-view-check.mjs`), so the installed package runs without a checkout; source runs
 * (tsx, vitest) read the checkout's own files. Only paths: nothing here reads a file.
 */
import { existsSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const file = fileURLToPath(import.meta.url);
const here = dirname(file);
// Built: <build>/src/protocol-files.js -> <build>/view-check.
const bundled = resolve(here, "..", "view-check");
// Source: server/src/protocol-files.ts -> the repository root.
const checkout = resolve(here, "..", "..");
/** The build's copies, or undefined in a source run, which reads the checkout's files. */
export const BUNDLE_DIR = existsSync(join(bundled, "vega-lite-subset.json")) ? bundled : undefined;
// A built tree has no checkout around it to fall back on: its copy step did not run.
if (!BUNDLE_DIR && file.endsWith(".js"))
  throw new Error(`${bundled} is missing; rebuild the server package`);
/** The repository root a source run reads from. */
export const CHECKOUT_DIR = checkout;

const protocolFile = (name: string): string =>
  BUNDLE_DIR ? join(BUNDLE_DIR, name) : join(checkout, "protocol", name);

export const SUBSET_PATH = protocolFile("vega-lite-subset.json");
export const LIVE_DOCUMENTS_PATH = protocolFile("live-documents.json");
export const LIBRARIES_PATH = protocolFile("libraries.json");
export const FORMATS_PATH = protocolFile("formats.json");
