import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { openNodeSqliteDatabase } from "@earendil-works/pi-durable/storage/sqlite/node";

import { openDurableSqlite } from "../src/durable-sqlite.js";
import { openDatabase } from "../src/sqlite-compat.js";
import { onSlowSqliteCall, sqliteOperation, type SlowSqliteCall } from "../src/sqlite-timing.js";
import { TelemetryEventWriter } from "../src/shared/telemetry/event-writer.js";
import { ServerTelemetry } from "../src/telemetry/server-telemetry.js";

let root: string;
let calls: SlowSqliteCall[];
let stop: () => void;
/** How far the clock moves between two reads: every timed call then lasts this long. */
let step: number;

beforeEach(async () => {
  root = await mkdtemp(join(tmpdir(), "oppi-sqlite-timing-"));
  calls = [];
  step = 0;
  let now = 0;
  vi.spyOn(performance, "now").mockImplementation(() => (now += step));
  stop = onSlowSqliteCall((call) => calls.push(call));
});

afterEach(async () => {
  stop();
  vi.restoreAllMocks();
  await rm(root, { recursive: true, force: true });
});

/** The operations reported while `run` works with every call taking 150 ms. */
async function slow(run: () => unknown): Promise<string[]> {
  calls = [];
  step = 150;
  try {
    await run();
  } finally {
    step = 0;
  }
  return calls.map((call) => call.operation);
}

describe("slow SQLite calls", () => {
  it("reports each kind of call on a shared database and nothing about its content", async () => {
    const db = openDatabase(join(root, "state.db"), { wal: true, timedAs: "session_state" });
    db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)");
    const insert = db.prepare("INSERT INTO items (name) VALUES (?)");
    const read = db.prepare("SELECT name FROM items");

    expect(await slow(() => insert.run("secret-value"))).toEqual(["commit"]);
    expect(await slow(() => read.all())).toEqual(["read"]);
    expect(await slow(() => db.exec("PRAGMA wal_checkpoint(PASSIVE)"))).toEqual(["checkpoint"]);
    // BEGIN, the insert, then the commit the driver runs after the body.
    expect(await slow(db.transaction(() => insert.run("b")))).toEqual(["write", "write", "commit"]);
    expect(calls).toEqual(
      calls.map(({ operation }) => ({ database: "session_state", operation, durationMs: 150 })),
    );
    expect(read.all()).toEqual([{ name: "secret-value" }, { name: "b" }]);
    expect(await slow(() => db.close())).toEqual(["close"]);
  });

  it("reports the settings and the close of a database opened while the server runs", async () => {
    const path = join(root, "state.db");
    const options = { wal: true, timedAs: "session_state" } as const;
    openDatabase(path, options).close();
    const operations = await slow(() => openDatabase(path, options).close());
    expect(operations.length).toBeGreaterThan(1);
    expect(new Set(operations.slice(0, -1))).toEqual(new Set(["write"]));
    expect(operations.at(-1)).toBe("close");
  });

  it("reports a rolled-back transaction as a write and rethrows its error", async () => {
    const db = openDatabase(join(root, "state.db"), { timedAs: "session_state" });
    try {
      const fail = db.transaction(() => {
        throw new Error("no");
      });
      let thrown: unknown;
      const operations = await slow(() => {
        try {
          fail();
        } catch (error) {
          thrown = error;
        }
      });
      expect(thrown).toEqual(new Error("no"));
      expect(operations).toEqual(["write", "write"]);
    } finally {
      db.close();
    }
  });

  it("reports the commit and the closing checkpoint of a durable store", async () => {
    const db = await openDurableSqlite(join(root, "session.sqlite"));
    await db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY)");
    expect(
      await slow(() => db.transaction((tx) => tx.exec("INSERT INTO items DEFAULT VALUES"))),
    ).toEqual(["write", "write", "commit"]);
    expect(calls.every((call) => call.database === "durable_store")).toBe(true);
    expect(await slow(() => db.close())).toEqual(["checkpoint", "close"]);
  });

  it("stays silent under 100 ms and after its listener is removed", async () => {
    const db = openDatabase(join(root, "state.db"), { timedAs: "session_state" });
    step = 99;
    db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY)");
    expect(calls).toEqual([]);
    stop();
    expect(await slow(() => db.exec("DROP TABLE items"))).toEqual([]);
    db.close();
  });

  it("stores a call as a catalog event with only its kind, database, and duration", async () => {
    const writer = new TelemetryEventWriter(root);
    const telemetry = new ServerTelemetry(writer);
    telemetry.record(
      "server.sqlite_slow_call",
      { duration_ms: 1234.5 },
      { sqlite_database: "durable_store", sqlite_operation: "commit" },
    );
    telemetry.stop();
    const day = new Date().toISOString().slice(0, 10);
    const line = await readFile(join(root, `server-events-${day}.jsonl`), "utf8");
    expect(JSON.parse(line)).toEqual({
      v: 2,
      ts: expect.any(Number),
      origin: "server",
      name: "server.sqlite_slow_call",
      fields: { duration_ms: 1234.5 },
      tags: { sqlite_database: "durable_store", sqlite_operation: "commit" },
    });
  });
});

describe("sqliteOperation", () => {
  it.each([
    ["COMMIT", false, "commit"],
    ["UPDATE t SET a = 1", false, "commit"],
    ["UPDATE t SET a = 1", true, "write"],
    ["BEGIN IMMEDIATE", false, "write"],
    ["PRAGMA wal_checkpoint(TRUNCATE)", false, "checkpoint"],
    ["PRAGMA journal_mode = WAL", false, "write"],
    ["\n  SELECT 1", true, "read"],
    ["WITH a AS (SELECT 1) SELECT * FROM a", false, "read"],
    ["WITH a AS (SELECT 1) INSERT INTO t SELECT * FROM a", false, "commit"],
  ] as const)("%s (in a transaction: %s) is a %s", (sql, inTransaction, operation) => {
    expect(sqliteOperation(sql, inTransaction)).toBe(operation);
  });
});

describe("openDurableSqlite", () => {
  it("opens a store with the settings pi-durable's own opener gives", async () => {
    const settings = async (db: Awaited<ReturnType<typeof openDurableSqlite>>) => {
      const values: Record<string, unknown> = {};
      for (const name of [
        "journal_mode",
        "synchronous",
        "wal_autocheckpoint",
        "busy_timeout",
        "foreign_keys",
        "locking_mode",
      ])
        values[name] = Object.values((await db.get(`PRAGMA ${name}`)) ?? {})[0];
      await db.close();
      return values;
    };
    const theirs = await settings(await openNodeSqliteDatabase(join(root, "theirs.sqlite")));
    expect(await settings(await openDurableSqlite(join(root, "ours.sqlite")))).toEqual(theirs);
    expect(theirs).toMatchObject({ journal_mode: "wal", busy_timeout: 5000 });

    const db = await openDurableSqlite(join(root, "ours.sqlite"));
    expect(await db.get("PRAGMA checkpoint_fullfsync")).toEqual({ checkpoint_fullfsync: 1 });
    await db.close();
  });
});
