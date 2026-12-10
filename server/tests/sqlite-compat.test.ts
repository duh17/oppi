import { statSync } from "node:fs";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

import { openDatabase } from "../src/sqlite-compat.js";

let root: string;

beforeEach(async () => {
  root = await mkdtemp(join(tmpdir(), "oppi-sqlite-compat-"));
});

afterEach(async () => {
  await rm(root, { recursive: true, force: true });
});

describe("openDatabase", () => {
  it("returns undefined for missing rows", () => {
    const db = openDatabase(join(root, "state.db"));
    try {
      db.exec("CREATE TABLE items (id TEXT PRIMARY KEY)");

      expect(db.prepare("SELECT id FROM items WHERE id = ?").get("missing")).toBeUndefined();
    } finally {
      db.close();
    }
  });

  it("sets a busy timeout on every connection", () => {
    const db = openDatabase(join(root, "state.db"));
    try {
      const row = db.prepare("PRAGMA busy_timeout").get() as { timeout?: unknown } | undefined;

      expect(row?.timeout).toBe(5000);
    } finally {
      db.close();
    }
  });

  it("enables WAL mode, synchronous = NORMAL, and file mode when requested", () => {
    const dbPath = join(root, "wal-state.db");
    const db = openDatabase(dbPath, { wal: true, mode: 0o600 });
    try {
      const journal = db.prepare("PRAGMA journal_mode").get() as
        { journal_mode?: unknown } | undefined;
      const sync = db.prepare("PRAGMA synchronous").get() as { synchronous?: unknown } | undefined;

      expect(String(journal?.journal_mode).toLowerCase()).toBe("wal");
      // SQLite PRAGMA synchronous: 0=OFF, 1=NORMAL, 2=FULL, 3=EXTRA
      expect(sync?.synchronous).toBe(1);
      expect(statSync(dbPath).mode & 0o777).toBe(0o600);
    } finally {
      db.close();
    }
  });

  it("supports FTS5 tables and MATCH queries", () => {
    const db = openDatabase(join(root, "fts.db"), { wal: true });
    try {
      db.exec(
        "CREATE VIRTUAL TABLE docs USING fts5(content); INSERT INTO docs (content) VALUES ('sqlite upgrade works');",
      );
      const rows = db
        .prepare("SELECT content FROM docs WHERE docs MATCH ?")
        .all("upgrade") as Array<{ content: string }>;

      expect(rows).toEqual([{ content: "sqlite upgrade works" }]);
    } finally {
      db.close();
    }
  });
});
