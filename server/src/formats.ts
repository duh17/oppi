/**
 * `protocol/formats.json`: every file format the server and the app know, one row per format.
 * File serving builds its table from it (`file-serving-policy.ts`), and `oppi render` takes its
 * linked languages from it (`view-check/check-view.ts`).
 */
import { readFileSync } from "node:fs";

import type { FileKindClass } from "./file-serving-policy.js";
import { FORMATS_PATH } from "./view-check/assets.js";

interface FormatRow {
  id: string;
  /** Lowercased, without the dot; each extension is in one row only. */
  extensions: string[];
  family: string;
  /** The content type the server serves the extensions as; absent: application/octet-stream. */
  mime?: string;
  /** Present exactly when `mime` is. */
  sizeClass?: FileKindClass;
  /** The app's `FileKind`; the server does not read it. */
  appKind?: string;
  appMime?: string;
  webString?: boolean;
  /** Drawn in place and linked with a document's charts by column name. */
  linked?: boolean;
  /** Fence languages that draw as this format. */
  fences?: string[];
}

interface FormatTable {
  families: Record<string, string>;
  formats: FormatRow[];
}

export const FORMAT_TABLE = JSON.parse(readFileSync(FORMATS_PATH, "utf8")) as FormatTable;

/** Fence languages and embedded file extensions that draw as linked tables and maps. */
export const LINKED_LANGUAGES: readonly string[] = FORMAT_TABLE.formats.flatMap((row) =>
  row.linked ? (row.fences ?? []) : [],
);
