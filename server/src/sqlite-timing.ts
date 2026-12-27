/**
 * Times every synchronous SQLite call and reports the slow ones, which hold the event loop and so
 * every session. A fast call costs two clock reads; a report carries the database's name, the kind
 * of call, and its duration, never SQL or a path.
 */

import type { VocabularyValue } from "./shared/telemetry/tags.js";

export type SqliteDatabaseName = VocabularyValue<"sqlite_database">;
type SqliteOperation = VocabularyValue<"sqlite_operation">;

export interface SlowSqliteCall {
  database: SqliteDatabaseName;
  operation: SqliteOperation;
  durationMs: number;
}

const SLOW_SQLITE_CALL_MS = 100;

let listener: ((call: SlowSqliteCall) => void) | undefined;

/** Report slow calls to `next`, in place of any earlier listener, until the returned function runs. */
export function onSlowSqliteCall(next: (call: SlowSqliteCall) => void): () => void {
  listener = next;
  return () => {
    if (listener === next) listener = undefined;
  };
}

/** What a call did; `inTransaction` is the connection's state after it. */
export function sqliteOperation(sql: string, inTransaction: boolean): SqliteOperation {
  const text = sql.trimStart();
  if (/^PRAGMA\s+wal_checkpoint\b/i.test(text)) return "checkpoint";
  if (/^(COMMIT|END)\b/i.test(text)) return "commit";
  if (/^(BEGIN|ROLLBACK)\b/i.test(text)) return "write";
  if (/^PRAGMA\b/i.test(text)) return text.includes("=") ? "write" : "read";
  if (/^(SELECT|VALUES|EXPLAIN)\b/i.test(text)) return "read";
  if (/^WITH\b/i.test(text) && !/\b(INSERT|UPDATE|DELETE|REPLACE)\b/i.test(text)) return "read";
  // A write outside a transaction commits itself.
  return inTransaction ? "write" : "commit";
}

/** The calls timed on a statement: the only ones Oppi and pi-durable make. */
interface Statement {
  run(...params: never[]): unknown;
  get(...params: never[]): unknown;
  all(...params: never[]): unknown;
}

interface Connection {
  exec(sql: string): void;
  prepare(sql: string): Statement;
  close(): void;
}

/** One connection's timer: `end` reports the call begun at `startedAt` if it was slow. */
export class SqliteTimer {
  constructor(
    private readonly database: SqliteDatabaseName,
    private readonly inTransaction: () => boolean,
  ) {}

  end(startedAt: number, operation: SqliteOperation): void {
    const durationMs = performance.now() - startedAt;
    if (durationMs >= SLOW_SQLITE_CALL_MS) this.report(durationMs, operation);
  }

  private endSql(startedAt: number, sql: string): void {
    const durationMs = performance.now() - startedAt;
    if (durationMs >= SLOW_SQLITE_CALL_MS)
      this.report(durationMs, sqliteOperation(sql, this.inTransaction()));
  }

  private report(durationMs: number, operation: SqliteOperation): void {
    listener?.({ database: this.database, operation, durationMs });
  }

  /** Times `connection`'s own calls, and those of the statements it prepares, in place. */
  attach(connection: Connection): void {
    const exec = connection.exec.bind(connection);
    const prepare = connection.prepare.bind(connection);
    const close = connection.close.bind(connection);
    connection.exec = (sql) => {
      const startedAt = performance.now();
      try {
        exec(sql);
      } finally {
        this.endSql(startedAt, sql);
      }
    };
    connection.prepare = (sql) => {
      const startedAt = performance.now();
      try {
        return this.timeStatement(prepare(sql), sql);
      } finally {
        // Preparing reads the schema; it never runs the statement.
        this.end(startedAt, "read");
      }
    };
    connection.close = () => {
      const startedAt = performance.now();
      try {
        close();
      } finally {
        this.end(startedAt, "close");
      }
    };
  }

  private timeStatement(statement: Statement, sql: string): Statement {
    for (const name of ["run", "get", "all"] as const) {
      const call = statement[name].bind(statement);
      statement[name] = (...params) => {
        const startedAt = performance.now();
        try {
          return call(...params);
        } finally {
          this.endSql(startedAt, sql);
        }
      };
    }
    return statement;
  }
}
