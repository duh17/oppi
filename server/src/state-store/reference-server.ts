/**
 * The reference state store: the protocol in `remote-sqlite.ts`, served over HTTP from one SQLite
 * file per database in a directory. It is the store the tests, the latency bench and a local
 * end-to-end run use, and a small one anyone can run on a machine with a disk the server lacks
 * (`npm run state-store:reference`). Requests run one at a time (node:sqlite is synchronous), each
 * as one `BEGIN IMMEDIATE` transaction, so a killed process leaves every database as its last
 * committed request did. Every request needs the bearer token; client SQL cannot reach another
 * database, end the transaction, or touch the store's own revision and lease table. The `state`
 * database's recorded epoch is the store's epoch: each claim of it raises it by one.
 */
import { timingSafeEqual } from "node:crypto";
import { rmSync } from "node:fs";
import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import { join } from "node:path";
import { DatabaseSync, constants, type StatementSync } from "node:sqlite";
import {
  STATE_DATABASE,
  STATE_STORE_PROTOCOL_VERSION,
  decodeValue,
  encodeValue,
  isStateStoreDatabaseName,
  isStateStoreOwner,
  type WireRequest,
  type WireResult,
  type WireValue,
} from "./remote-sqlite.js";

/** The store's own row: the revision, the lease owner and its epoch. Client SQL cannot name it. */
const META_TABLE = "_state_store";
const MAX_CACHED_STATEMENTS = 512;
const MAX_BODY_BYTES = 256 * 1024 * 1024;
/** Authorizer actions that leave this database's transaction or reach another database. */
const DENIED_ACTIONS = new Set([
  constants.SQLITE_ATTACH,
  constants.SQLITE_DETACH,
  constants.SQLITE_TRANSACTION,
]);

interface OpenDatabase {
  db: DatabaseSync;
  statements: Map<string, StatementSync>;
  /** Rows written and the schema version: a commit that moves neither leaves the revision. */
  changes: StatementSync;
  schemaVersion: StatementSync;
  /** Client statements run (and prepare) only while this is set; the store's own SQL does not. */
  guarded: boolean;
}

class RequestError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    message: string,
  ) {
    super(message);
  }
}

export interface ReferenceStateStoreOptions {
  /** One `<encoded name>.sqlite` file per database. */
  directory: string;
  /** The bearer token every request must carry. */
  token: string;
}

export class ReferenceStateStore {
  readonly server: Server;
  private readonly databases = new Map<string, OpenDatabase>();

  constructor(private readonly options: ReferenceStateStoreOptions) {
    if (!options.token) throw new Error("The reference state store needs a bearer token");
    this.server = createServer((request, response) => {
      void this.handle(request, response);
    });
  }

  /** Listens on `host` (loopback by default); resolves with the URL to set as `OPPI_STATE_STORE_URL`. */
  listen(port = 0, host = "127.0.0.1"): Promise<string> {
    return new Promise((resolve, reject) => {
      this.server.once("error", reject);
      this.server.listen(port, host, () => {
        const address = this.server.address();
        if (address === null || typeof address === "string") {
          reject(new Error("State store has no TCP address"));
          return;
        }
        const shown = address.family === "IPv6" ? `[${address.address}]` : address.address;
        resolve(`http://${shown}:${address.port}/`);
      });
    });
  }

  async close(): Promise<void> {
    this.server.closeAllConnections();
    await new Promise<void>((resolve) => this.server.close(() => resolve()));
    for (const { db } of this.databases.values()) db.close();
    this.databases.clear();
  }

  private async handle(request: IncomingMessage, response: ServerResponse): Promise<void> {
    try {
      if (request.method !== "POST") throw new RequestError(405, "method_not_allowed", "POST only");
      this.authorize(request);
      const [type = ""] = (request.headers["content-type"] ?? "").split(";");
      if (type.trim().toLowerCase() !== "application/json") {
        throw new RequestError(
          415,
          "unsupported_media_type",
          "Content-Type must be application/json",
        );
      }
      const body = JSON.parse(await readBody(request)) as WireRequest;
      reply(response, 200, this.apply(body));
    } catch (error) {
      if (error instanceof RequestError) {
        reply(response, error.status, { error: { code: error.code, message: error.message } });
      } else {
        const message = error instanceof Error ? error.message : String(error);
        reply(response, 400, { error: { code: "bad_request", message } });
      }
    }
  }

  private authorize(request: IncomingMessage): void {
    const given = Buffer.from(request.headers.authorization ?? "");
    const expected = Buffer.from(`Bearer ${this.options.token}`);
    if (given.length !== expected.length || !timingSafeEqual(given, expected)) {
      throw new RequestError(401, "unauthorized", "Missing or wrong bearer token");
    }
  }

  private apply(request: WireRequest): {
    revision: number;
    results: WireResult[];
    epoch?: number;
  } {
    if (request.v !== STATE_STORE_PROTOCOL_VERSION) {
      throw new RequestError(400, "unsupported_version", `Protocol version ${request.v}`);
    }
    if (typeof request.database !== "string" || !isStateStoreDatabaseName(request.database)) {
      throw new RequestError(400, "bad_request", "Invalid database name");
    }
    if (!isStateStoreOwner(request.owner)) {
      throw new RequestError(400, "bad_request", "Invalid owner");
    }
    // Only claims and drops of a database other than `state` carry an epoch, a positive integer.
    const fenced =
      (request.claim === true || request.drop === true) && request.database !== STATE_DATABASE;
    const epoch = request.epoch;
    if (fenced !== (epoch !== undefined)) {
      throw new RequestError(400, "bad_request", fenced ? "Missing epoch" : "Unexpected epoch");
    }
    if (epoch !== undefined && !(Number.isSafeInteger(epoch) && epoch >= 1)) {
      throw new RequestError(400, "bad_request", "Invalid epoch");
    }
    const statementsToRun = request.statements ?? [];
    if (request.claim === true && statementsToRun.length > 0) {
      throw new RequestError(400, "bad_request", "A claim runs no statements");
    }
    const open = this.open(request.database);
    const { db, statements } = open;
    db.exec("BEGIN IMMEDIATE");
    let ended = false;
    try {
      const meta = db.prepare(`SELECT revision, owner, epoch FROM ${META_TABLE}`).get() as {
        revision: number;
        owner: string | null;
        epoch: number;
      };
      const revision = Number(meta.revision);
      if (epoch !== undefined && epoch < Number(meta.epoch)) {
        throw new RequestError(409, "lease_lost", "A newer server claimed this database");
      }
      if (request.drop === true) {
        db.exec("ROLLBACK");
        ended = true;
        this.drop(request.database);
        return { revision: 0, results: [] };
      }
      if (request.claim === true) {
        const claimed = epoch ?? Number(meta.epoch) + 1;
        db.prepare(`UPDATE ${META_TABLE} SET owner = ?, epoch = ?`).run(request.owner, claimed);
        db.exec("COMMIT");
        ended = true;
        return { revision, results: [], epoch: claimed };
      }
      // A probe: no lease needed, nothing runs.
      if (statementsToRun.length === 0) return { revision, results: [] };
      if (meta.owner !== request.owner) {
        throw new RequestError(
          409,
          "lease_lost",
          meta.owner === null
            ? "Nobody claimed this database"
            : "Another owner claimed this database",
        );
      }
      const results: WireResult[] = [];
      const before = request.commit === true ? changeMark(open) : undefined;
      open.guarded = true;
      try {
        for (const statement of statementsToRun) {
          try {
            results.push(run(db, statements, statement.op, statement.sql, statement.params ?? []));
          } catch (error) {
            throw new RequestError(
              400,
              "sql_error",
              error instanceof Error ? error.message : String(error),
            );
          }
          if (!db.isTransaction) {
            throw new RequestError(400, "sql_error", "A statement ended the request's transaction");
          }
        }
      } finally {
        open.guarded = false;
      }
      if (request.commit !== true) return { revision, results };
      const next = changeMark(open) === before ? revision : revision + 1;
      if (next !== revision) db.prepare(`UPDATE ${META_TABLE} SET revision = ?`).run(next);
      db.exec("COMMIT");
      ended = true;
      return { revision: next, results };
    } finally {
      if (!ended && db.isTransaction) db.exec("ROLLBACK");
    }
  }

  private open(name: string): OpenDatabase {
    let open = this.databases.get(name);
    if (open) return open;
    const db = new DatabaseSync(this.path(name));
    db.exec("PRAGMA journal_mode = WAL");
    db.exec("PRAGMA synchronous = FULL");
    db.exec(
      `CREATE TABLE IF NOT EXISTS ${META_TABLE} (
         revision INTEGER NOT NULL, owner TEXT, epoch INTEGER NOT NULL DEFAULT 0
       );
       INSERT INTO ${META_TABLE} (revision) SELECT 0 WHERE NOT EXISTS (SELECT 1 FROM ${META_TABLE});`,
    );
    const opened: OpenDatabase = {
      db,
      statements: new Map(),
      changes: db.prepare("SELECT total_changes() AS n"),
      schemaVersion: db.prepare("PRAGMA schema_version"),
      guarded: false,
    };
    db.setAuthorizer((action, first, second) => {
      if (!opened.guarded) return constants.SQLITE_OK;
      if (DENIED_ACTIONS.has(action)) return constants.SQLITE_DENY;
      // Table actions name the table in the first or second argument (a column read: second).
      if (first === META_TABLE || second === META_TABLE) return constants.SQLITE_DENY;
      return constants.SQLITE_OK;
    });
    open = opened;
    this.databases.set(name, open);
    return open;
  }

  private drop(name: string): void {
    this.databases.get(name)?.db.close();
    this.databases.delete(name);
    const path = this.path(name);
    for (const suffix of ["", "-wal", "-shm"]) rmSync(`${path}${suffix}`, { force: true });
  }

  private path(name: string): string {
    return join(this.options.directory, `${encodeURIComponent(name)}.sqlite`);
  }
}

/** What a committed request must move to count as a change: rows written, or the schema. */
function changeMark({ changes, schemaVersion }: OpenDatabase): string {
  const rows = (changes.get() as { n: number }).n;
  const schema = (schemaVersion.get() as { schema_version: number }).schema_version;
  return `${rows}:${schema}`;
}

function run(
  db: DatabaseSync,
  cache: Map<string, StatementSync>,
  op: string,
  sql: string,
  params: WireValue[],
): WireResult {
  if (op === "exec") {
    if (params.length > 0) throw new Error("exec takes no params");
    db.exec(sql);
    return null;
  }
  let prepared = cache.get(sql);
  if (!prepared) {
    if (cache.size >= MAX_CACHED_STATEMENTS) cache.clear();
    prepared = db.prepare(sql);
    cache.set(sql, prepared);
  }
  const values = params.map(decodeValue);
  switch (op) {
    case "run":
      prepared.run(...values);
      return null;
    case "changes":
      return { changes: Number(prepared.run(...values).changes) };
    case "rows":
      return {
        rows: prepared.all(...values).map((row) => {
          const encoded: Record<string, WireValue> = {};
          for (const [key, value] of Object.entries(row)) encoded[key] = encodeValue(value);
          return encoded;
        }),
      };
    default:
      throw new Error(`Unknown op ${op}`);
  }
}

function readBody(request: IncomingMessage): Promise<string> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let size = 0;
    request.on("data", (chunk: Buffer) => {
      size += chunk.length;
      if (size > MAX_BODY_BYTES) {
        reject(new RequestError(413, "too_large", "Request body too large"));
        request.destroy();
        return;
      }
      chunks.push(chunk);
    });
    request.on("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
    request.on("error", reject);
  });
}

function reply(response: ServerResponse, status: number, body: unknown): void {
  const text = JSON.stringify(body);
  response.writeHead(status, {
    "content-type": "application/json",
    "content-length": Buffer.byteLength(text),
  });
  response.end(text);
}
