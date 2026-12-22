/**
 * SQLite compatibility layer — abstracts over built-in drivers:
 *
 * - Bun:  bun:sqlite (on macOS, Homebrew's SQLite when installed: `selectSqliteLibrary`)
 * - Node: node:sqlite (built-in)
 *
 * No native addons required.
 */

import { chmodSync, existsSync } from "node:fs";
import { createRequire } from "node:module";

import { createLogger } from "./logger.js";
import { SqliteTimer, type SqliteDatabaseName } from "./sqlite-timing.js";

const cjsRequire = createRequire(import.meta.url);
const log = createLogger({ base: { component: "sqlite" } });

/** Minimal Database interface covering the API surface we actually use. */
export interface SqliteDatabase {
  exec(sql: string): void;
  prepare(sql: string): SqliteStatement;
  transaction<T>(fn: () => T): () => T;
  close(): void;
}

export interface SqliteStatement {
  run(...params: unknown[]): unknown;
  get(...params: unknown[]): unknown;
  all(...params: unknown[]): unknown[];
}

export interface OpenDatabaseOptions {
  /** Enable WAL journal mode and `PRAGMA synchronous = NORMAL`. */
  wal?: boolean;
  /** File mode for the database, set before WAL so its `-wal` and `-shm` files take it too. */
  mode?: number;
  /** Report this connection's slow calls under this name (`sqlite-timing.ts`). */
  timedAs?: SqliteDatabaseName;
}

const isBun = typeof (globalThis as Record<string, unknown>).Bun !== "undefined";
const BUSY_TIMEOUT_MS = 5000;

const HOMEBREW_SQLITE_PATHS = [
  "/opt/homebrew/opt/sqlite/lib/libsqlite3.dylib",
  "/usr/local/opt/sqlite/lib/libsqlite3.dylib",
] as const;

let sqliteLibrary: string | undefined;
let loggedDriverInfo = false;

/**
 * The SQLite library this process uses: a Homebrew path, `system` (Bun on macOS without
 * Homebrew's SQLite) or `bundled` (Bun elsewhere, and every `node:sqlite`).
 *
 * Under Bun on macOS, `bun:sqlite` and `node:sqlite` share one SQLite, the system's by default,
 * which trails Homebrew's. Bun refuses a new library once either has opened a database, so call
 * this before the first open; `openDatabase` calls it too, and later calls return the first answer.
 */
export function selectSqliteLibrary(): string {
  if (sqliteLibrary) return sqliteLibrary;
  if (!isBun || process.platform !== "darwin") return (sqliteLibrary = "bundled");
  sqliteLibrary = "system";
  const path = HOMEBREW_SQLITE_PATHS.find((candidate) => existsSync(candidate));
  if (!path) return sqliteLibrary;
  const { Database } = cjsRequire("bun:sqlite") as {
    Database: { setCustomSQLite(path: string): void };
  };
  try {
    Database.setCustomSQLite(path);
    sqliteLibrary = path;
  } catch (error) {
    // A database opened before this call loaded the system library.
    log.warn("sqlite.custom_library_failed", {
      path,
      error: error instanceof Error ? error.message : String(error),
    });
  }
  return sqliteLibrary;
}

/**
 * Open a SQLite database using the current runtime's built-in driver
 * (`bun:sqlite` under Bun, `node:sqlite` under Node).
 */
export function openDatabase(path: string, options?: OpenDatabaseOptions): SqliteDatabase {
  selectSqliteLibrary();
  if (isBun) return openBunDatabase(path, options);
  return openNodeSqliteDatabase(path, options);
}

/** `db` with its calls timed. The driver runs a transaction's BEGIN and COMMIT, around `fn`. */
function timed(
  db: SqliteDatabase,
  name: SqliteDatabaseName | undefined,
  inTransaction: () => boolean,
): SqliteDatabase {
  if (!name) return db;
  const timer = new SqliteTimer(name, inTransaction);
  timer.attach(db);
  const { transaction } = db;
  db.transaction = <T>(fn: () => T) => {
    // When the driver last took over: at the call, then again once `fn` ended.
    let driverSince = 0;
    let completed = false;
    const run = transaction(() => {
      timer.end(driverSince, "write");
      try {
        const result = fn();
        completed = true;
        return result;
      } finally {
        driverSince = performance.now();
      }
    });
    return () => {
      driverSince = performance.now();
      completed = false;
      try {
        return run();
      } finally {
        // A failed BEGIN, a rollback, and a nested transaction's savepoint commit nothing.
        timer.end(driverSince, completed && !inTransaction() ? "commit" : "write");
      }
    };
  };
  return db;
}

// ---------------------------------------------------------------------------
// Bun runtime
// ---------------------------------------------------------------------------

function openBunDatabase(path: string, options?: OpenDatabaseOptions): SqliteDatabase {
  // bun:sqlite is a Bun built-in — always available under Bun.
  // Use cjsRequire because this file is ESM and dynamic import() is async.
  const { Database } = cjsRequire("bun:sqlite") as {
    Database: new (path: string) => BunSqliteDb;
  };
  const db = new Database(path);
  const database = timed(
    {
      exec: (sql: string) => db.exec(sql),
      prepare: (sql: string) => normalizeBunStatement(db.prepare(sql) as SqliteStatement),
      transaction: <T>(fn: () => T) => db.transaction(fn) as () => T,
      close: () => db.close(),
    },
    options?.timedAs,
    () => db.inTransaction,
  );
  initializeDatabase(database, path, "bun:sqlite", options);
  return database;
}

function normalizeBunStatement(statement: SqliteStatement): SqliteStatement {
  return {
    run: (...params: unknown[]) => statement.run(...params),
    get: (...params: unknown[]) => {
      const row = statement.get(...params);
      return row === null ? undefined : row;
    },
    all: (...params: unknown[]) => statement.all(...params),
  };
}

/** Minimal bun:sqlite Database shape. */
interface BunSqliteDb {
  exec(sql: string): void;
  prepare(sql: string): SqliteStatement;
  transaction<T>(fn: () => T): () => T;
  close(): void;
  readonly inTransaction: boolean;
}

// ---------------------------------------------------------------------------
// Node.js runtime (built-in node:sqlite)
// ---------------------------------------------------------------------------

function openNodeSqliteDatabase(path: string, options?: OpenDatabaseOptions): SqliteDatabase {
  const { DatabaseSync } = cjsRequire("node:sqlite") as {
    DatabaseSync: new (path: string) => NodeSqliteDb;
  };
  const db = new DatabaseSync(path);
  const database = timed(
    {
      exec: (sql: string) => db.exec(sql),
      prepare: (sql: string) => db.prepare(sql) as SqliteStatement,
      transaction: <T>(fn: () => T) => {
        // node:sqlite DatabaseSync lacks .transaction() — emulate with BEGIN/COMMIT/ROLLBACK
        return () => {
          db.exec("BEGIN");
          try {
            const result = fn();
            db.exec("COMMIT");
            return result;
          } catch (err) {
            db.exec("ROLLBACK");
            throw err;
          }
        };
      },
      close: () => db.close(),
    },
    options?.timedAs,
    () => db.isTransaction,
  );
  initializeDatabase(database, path, "node:sqlite", options);
  return database;
}

/** Minimal node:sqlite DatabaseSync shape. */
interface NodeSqliteDb {
  exec(sql: string): void;
  prepare(sql: string): SqliteStatement;
  close(): void;
  readonly isTransaction: boolean;
}

function initializeDatabase(
  db: Pick<SqliteDatabase, "exec" | "prepare" | "close">,
  path: string,
  driver: "bun:sqlite" | "node:sqlite",
  options?: OpenDatabaseOptions,
): void {
  try {
    if (options?.mode !== undefined) chmodSync(path, options.mode);
    db.exec(`PRAGMA busy_timeout = ${BUSY_TIMEOUT_MS}`);
    if (options?.wal) {
      db.exec("PRAGMA journal_mode = WAL");
      db.exec("PRAGMA synchronous = NORMAL");
      // Apple's SQLite defaults; Homebrew's, which Bun loads on macOS, has neither. The fsync
      // flushes the drive cache at checkpoints (macOS only); the limit trims the WAL after a burst.
      db.exec("PRAGMA checkpoint_fullfsync = ON");
      db.exec("PRAGMA journal_size_limit = 32768");
    }
  } catch (error) {
    db.close();
    throw error;
  }

  if (loggedDriverInfo) return;
  loggedDriverInfo = true;
  const { version } = db.prepare("SELECT sqlite_version() AS version").get() as {
    version: string;
  };
  log.info("sqlite.ready", { driver, version, library: sqliteLibrary });
}
