import { spawnSync } from "node:child_process";
import { join } from "node:path";
import { describe, expect, test } from "vitest";

import { fileKindOfContentType, getContentType } from "../src/file-serving-policy.js";
import { FORMAT_TABLE, linkedDraw, linkedExtension, linkedFence } from "../src/formats.js";

/**
 * `protocol/formats.json` is one table for the server and the app: every extension in one row,
 * the server serving each row as its content type and class, and the app's generated rows
 * (`FormatTable.generated.swift`) current. Apple `FileKindTableTests` holds the app to the
 * rows the phone opens as something other than text.
 */
const repo = join(import.meta.dirname, "..", "..");
const rows = FORMAT_TABLE.formats;

describe("protocol/formats.json", () => {
  test("every extension and id is in one row, in the table's families", () => {
    const extensions = rows.flatMap((row) => row.extensions);
    expect(new Set(extensions).size).toBe(extensions.length);
    for (const extension of extensions) expect(extension).toMatch(/^[a-z0-9]+$/);
    expect(new Set(rows.map((row) => row.id)).size).toBe(rows.length);
    for (const row of rows) {
      expect(Object.keys(FORMAT_TABLE.families), row.id).toContain(row.family);
      expect(row.mime === undefined, row.id).toBe(row.sizeClass === undefined);
    }
  });

  test.each(rows.flatMap((row) => row.extensions.map((extension) => [extension, row] as const)))(
    "serves .%s as its row says",
    (extension, row) => {
      const contentType = getContentType(`.${extension}`, `file.${extension}`);
      expect(contentType).toBe(row.mime ?? "application/octet-stream");
      if (row.sizeClass) expect(fileKindOfContentType(contentType)).toBe(row.sizeClass);
    },
  );

  test("oppi render checks every linked row's fences and extensions by its family", () => {
    // The app draws a row in place by its fences, so the two flags agree.
    for (const row of rows) expect((row.fences?.length ?? 0) > 0, row.id).toBe(!!row.linked);
    for (const row of rows.filter((candidate) => candidate.linked)) {
      const draws = linkedDraw(row);
      for (const fence of row.fences ?? []) expect(linkedFence(fence), fence).toBe(draws);
      for (const extension of row.extensions)
        expect(linkedExtension(extension), extension).toBe(draws);
    }
    expect(() => linkedDraw({ id: "svg", family: "image" })).toThrow(
      "linked format svg is in family image, which oppi render does not check",
    );
  });

  test("the app's generated rows match the table", () => {
    const result = spawnSync(
      "bun",
      [join(repo, "clients", "apple", "scripts", "generate-format-table.ts"), "--check"],
      { encoding: "utf8" },
    );
    expect(result.stderr).toBe("");
    expect(result.status).toBe(0);
  });
});
