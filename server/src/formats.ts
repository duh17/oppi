/**
 * `protocol/formats.json`: every file format the server and the app know, one row per format.
 * File serving builds its table from it (`file-serving-policy.ts`), and `oppi render` checks its
 * linked rows by family (`view-check/check-view.ts`).
 */
import { readFileSync } from "node:fs";

import type { FileKindClass } from "./file-serving-policy.js";
import { FORMATS_PATH } from "./protocol-files.js";

interface FormatRow {
  id: string;
  /** Lowercased, without the dot; each extension is in one row only. */
  extensions: string[];
  family: string;
  /** The content type the server serves the extensions as; absent: application/octet-stream. */
  mime?: string;
  /** Present exactly when `mime` is. */
  sizeClass?: FileKindClass;
  /** The app's `FileKind`; the server does not read it, nor `appLabel`. */
  appKind?: string;
  appLabel?: string;
  /** Read by the server only to tell a linked JSON format from XML or binary (`isLinkedJsonExtension`). */
  appSyntax?: string;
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

/** What `oppi render` checks a linked block as. */
export type LinkedDraw = "table" | "map";

/**
 * What a linked row draws as, by its family. A linked row in a family `oppi render` has no check
 * for throws rather than being checked as some other family.
 */
export function linkedDraw(row: { id: string; family: string }): LinkedDraw {
  switch (row.family) {
    case "table":
      return "table";
    case "geo":
      return "map";
    default:
      throw new Error(
        `protocol/formats.json: linked format ${row.id} is in family ${row.family}, which oppi render does not check`,
      );
  }
}

const linkedRows = FORMAT_TABLE.formats.filter((row) => row.linked);

/** What a fence language (```csv) draws as, or undefined for a fence that does not link. */
export function linkedFence(lang: string): LinkedDraw | undefined {
  const row = linkedRows.find((candidate) => candidate.fences?.includes(lang));
  return row && linkedDraw(row);
}

/** What an embedded file draws as by its extension (lowercased), or undefined when it does not link. */
export function linkedExtension(extension: string): LinkedDraw | undefined {
  const row = linkedRows.find((candidate) => candidate.extensions.includes(extension));
  return row && linkedDraw(row);
}

/** Whether a linked extension's format is JSON (geojson, topojson), not XML or binary. */
export function isLinkedJsonExtension(extension: string): boolean {
  const row = linkedRows.find((candidate) => candidate.extensions.includes(extension));
  return row?.appSyntax === "json";
}
