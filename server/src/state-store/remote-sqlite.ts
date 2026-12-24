/**
 * Remote SQLite over HTTP (`OPPI_STATE_STORE_URL`): the client side of the state store protocol,
 * a `SqliteDatabase` (pi-durable's portable SQLite facade) whose statements run in a database the
 * store keeps. Durable session stores (`SqliteStorage`) and the state mirror (`state-mirror.ts`)
 * both run on it, so a store needs nothing but this protocol.
 *
 * Protocol v1, one request shape: `POST <url>`, `Content-Type: application/json`, with the body
 *
 *   { "v": 1, "database": "<name>", "owner": "<id>", "commit": bool,
 *     "statements": [{ "op": "exec" | "run" | "changes" | "rows", "sql": "...", "params"?: [...] }] }
 *
 * The store runs every statement in order inside one transaction of `database`, then commits it
 * (`commit: true`) or rolls it back (`commit: false`). A statement that fails rolls back the whole
 * request. `exec` may hold several statements and takes no params; the others are one statement.
 * Statements must not end the transaction (`COMMIT`, `ROLLBACK`, `BEGIN`) or reach another
 * database (`ATTACH`, `DETACH`): the store refuses them as `sql_error`.
 * The answer is `200 { "revision": n, "results": [...] }`, one result per statement: `null` for
 * `exec` and `run`, `{ "changes": n }` (SQLite's `changes()`), or `{ "rows": [{column: value}] }`.
 * `revision` is the database's change counter, never visible to SQL: 0 for a new database, one
 * more after each committed request that changed it (a row written or the schema changed). A
 * committed request that changed nothing, such as a migration check that finds the schema
 * current, leaves it, so a reader can tell an unchanged database by its revision alone.
 *
 * Lease, one writer per database: a database has at most one owner, an opaque id of 1-100
 * characters of `[A-Za-z0-9._:-]`, and records the highest epoch any claim of it carried.
 * Epochs fence servers: each server start gets a higher one, and an older server can no longer
 * take a database a newer one claimed.
 * - Claim of `state` (the server's own state, `STATE_DATABASE`): `{ "v": 1, "database": "state",
 *   "owner", "claim": true }`, carrying no epoch, makes `owner` the owner, whoever held it
 *   before (a takeover: the previous owner may be a dead process), and raises the store's epoch
 *   by one. It answers `{ "revision": n, "results": [], "epoch": e }`: the new epoch, which that
 *   server carries in every other claim. A server claims `state` once per start.
 * - Claim of any other database: `{ "v": 1, "database", "owner", "claim": true, "epoch": e }`.
 *   An epoch lower than the highest the database recorded answers `409 lease_lost` (a newer
 *   server claimed it); otherwise `owner` becomes the owner, the database records `e`, and the
 *   answer is `{ "revision": n, "results": [], "epoch": e }`. A server claims a database once per
 *   process, when it first opens it, and never one it lost.
 * - A request with statements from anyone but the owner (also on a database nobody claimed)
 *   answers `409 { "error": { "code": "lease_lost" } }` before it runs anything. The owner that
 *   gets it stops using the database and never claims it back in that process; once it lost
 *   `state`, it claims no database at all.
 * - A request without statements (and without `claim`) is a probe: it needs no lease, runs
 *   nothing, and answers the revision.
 * - `{ "v": 1, "database", "owner", "drop": true, "epoch": e }` deletes the database, its revision,
 *   owner and epoch, whoever holds it, unless `e` is lower than its recorded epoch (`409
 *   lease_lost`). A drop of `state` carries no epoch.
 *
 * Other failures answer 4xx/5xx `{ "error": { "code", "message" } }`; `sql_error` means a
 * statement failed and nothing was stored. Values in params and rows are JSON `null`, numbers,
 * and strings, plus `{ "$blob": "<base64>" }` and `{ "$bigint": "<decimal>" }`. A database name
 * is 1-200 characters of `[A-Za-z0-9._/-]`, starting with a letter or digit, without `..`. Every
 * request carries `Authorization: Bearer <OPPI_STATE_STORE_TOKEN>` when that is set.
 *
 * How the facade maps onto it: reads outside a transaction are one rolled-back request, writes
 * one committed request. A transaction buffers its writes and sends them in one committed request
 * when the callback resolves; a read inside it sends the buffered writes ahead of it in a
 * rolled-back request, so it sees them (statements must therefore be deterministic: no `random()`
 * or clock functions). A callback that throws sends nothing, so nothing was stored.
 *
 * Nothing is retried here. A lost answer to a commit (`unreachable`, a timeout) is an unknown
 * outcome that the caller settles: the mirror's commits are idempotent and run again, and a
 * durable store's Harness fails and reopens, reading what the store kept. The owner is the same
 * after a reopen, so the lease does not mistake this process's own lost answer for another writer.
 */
import { randomUUID } from "node:crypto";
import type {
  SqliteDatabase,
  SqliteExecutor,
  SqliteValue,
} from "@earendil-works/pi-durable/storage/sqlite";
import { isLoopbackHostname } from "../shared/loopback-host.js";

export const STATE_STORE_PROTOCOL_VERSION = 1;
export const STATE_STORE_URL_ENV = "OPPI_STATE_STORE_URL";
export const STATE_STORE_TOKEN_ENV = "OPPI_STATE_STORE_TOKEN";
export const STATE_STORE_ALLOW_HTTP_ENV = "OPPI_STATE_STORE_ALLOW_HTTP";
/** The server's own state (`state-mirror.ts`); its claim hands out the store's epochs. */
export const STATE_DATABASE = "state";
const DEFAULT_TIMEOUT_MS = 30_000;
const DATABASE_NAME = /^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$/;
const OWNER = /^[A-Za-z0-9._:-]{1,100}$/;
/** This process's lease owner: every client in it shares one, so a reopen is never a takeover. */
const PROCESS_OWNER = `oppi-${process.pid}-${randomUUID()}`;

/** What one server process holds on one store, whichever `DurableHarness` or client asks. */
interface ProcessLeases {
  /** From this process's claim of `state`; every other claim carries it. */
  epoch?: number;
  /** Databases claimed in this process: their next opens use the claim. */
  readonly claimed: Set<string>;
  /** Databases another server took: never claimed again in this process. */
  readonly lost: Set<string>;
}

/** By store URL and owner: a rebuilt client of the same process shares its claims and losses. */
const processLeases = new Map<string, ProcessLeases>();

function leasesFor(url: string, owner: string): ProcessLeases {
  const key = `${url}\n${owner}`;
  let leases = processLeases.get(key);
  if (!leases) {
    leases = { claimed: new Set(), lost: new Set() };
    processLeases.set(key, leases);
  }
  return leases;
}

export type StatementOp = "exec" | "run" | "changes" | "rows";
export type WireValue = null | number | string | { $blob: string } | { $bigint: string };
export interface WireStatement {
  op: StatementOp;
  sql: string;
  params?: WireValue[];
}
export interface WireRequest {
  v: number;
  database: string;
  owner: string;
  claim?: boolean;
  epoch?: number;
  commit?: boolean;
  drop?: boolean;
  statements?: WireStatement[];
}
export type WireResult = null | { changes: number } | { rows: Record<string, WireValue>[] };
export interface WireResponse {
  revision: number;
  results: WireResult[];
  /** On a claim's answer: the epoch it took. */
  epoch?: number;
}

export function isStateStoreDatabaseName(name: string): boolean {
  return DATABASE_NAME.test(name) && !name.split("/").includes("..");
}

export function isStateStoreOwner(owner: unknown): owner is string {
  return typeof owner === "string" && OWNER.test(owner);
}

export function encodeValue(value: unknown): WireValue {
  if (value === null || value === undefined) return null;
  if (typeof value === "number" || typeof value === "string") return value;
  if (typeof value === "bigint") return { $bigint: value.toString() };
  if (value instanceof Uint8Array) return { $blob: Buffer.from(value).toString("base64") };
  throw new TypeError(`State store cannot carry a ${typeof value} value`);
}

export function decodeValue(value: WireValue): SqliteValue {
  if (value === null || typeof value === "number" || typeof value === "string") return value;
  if ("$blob" in value) return new Uint8Array(Buffer.from(value.$blob, "base64"));
  return BigInt(value.$bigint);
}

function decodeRow(row: Record<string, WireValue>): Record<string, SqliteValue> {
  const decoded: Record<string, SqliteValue> = {};
  for (const [key, value] of Object.entries(row)) decoded[key] = decodeValue(value);
  return decoded;
}

/** The store answered with an error: its `code` is the protocol's. */
export class StateStoreError extends Error {
  constructor(
    readonly code: string,
    message: string,
    readonly status?: number,
  ) {
    super(message);
    this.name = "StateStoreError";
  }
}

/** Whether `error`, or an error in its `cause` chain, says another owner holds the database. */
export function isLeaseLost(error: unknown): boolean {
  for (let current = error, depth = 0; current && depth < 8; depth++) {
    if (current instanceof StateStoreError && current.code === "lease_lost") return true;
    current = (current as { cause?: unknown }).cause;
  }
  return false;
}

export interface RemoteSqliteClientOptions {
  url: string;
  token?: string;
  /** The lease owner; every client of a server process shares one by default. */
  owner?: string;
  /** Per request; a commit that times out is an unknown outcome. */
  timeoutMs?: number;
  fetch?: typeof fetch;
}

/** One state store: hands out a database per name and drops them. */
export class RemoteSqliteClient {
  readonly url: string;
  readonly owner: string;
  /** @internal Shared by every client of this process on this store. */
  readonly leases: ProcessLeases;
  private readonly token?: string;
  private readonly timeoutMs: number;
  private readonly fetchImpl: typeof fetch;

  constructor(options: RemoteSqliteClientOptions) {
    this.url = options.url;
    this.owner = options.owner ?? PROCESS_OWNER;
    if (!isStateStoreOwner(this.owner)) throw new Error(`Invalid state store owner: ${this.owner}`);
    this.leases = leasesFor(this.url, this.owner);
    this.token = options.token;
    this.timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
    this.fetchImpl = options.fetch ?? fetch;
  }

  database(name: string): RemoteSqliteDatabase {
    if (!isStateStoreDatabaseName(name)) throw new Error(`Invalid state store database: ${name}`);
    return new RemoteSqliteDatabase(this, name);
  }

  async drop(name: string): Promise<void> {
    if (!isStateStoreDatabaseName(name)) throw new Error(`Invalid state store database: ${name}`);
    await this.send({
      v: STATE_STORE_PROTOCOL_VERSION,
      database: name,
      owner: this.owner,
      drop: true,
      ...(name === STATE_DATABASE ? {} : { epoch: this.leases.epoch }),
    });
    this.leases.claimed.delete(name);
  }

  /** @internal One request; rejects with `StateStoreError` for an error answer. */
  async send(request: WireRequest): Promise<WireResponse> {
    const headers: Record<string, string> = { "content-type": "application/json" };
    if (this.token) headers.authorization = `Bearer ${this.token}`;
    let response: Response;
    try {
      response = await this.fetchImpl(this.url, {
        method: "POST",
        headers,
        body: JSON.stringify(request),
        signal: AbortSignal.timeout(this.timeoutMs),
      });
    } catch (error) {
      throw new StateStoreError(
        "unreachable",
        `State store ${request.database}: ${error instanceof Error ? error.message : String(error)}`,
      );
    }
    const text = await response.text();
    if (!response.ok) {
      let code = "http_error";
      let message = text.slice(0, 500);
      try {
        const body = JSON.parse(text) as { error?: { code?: unknown; message?: unknown } };
        if (typeof body.error?.code === "string") code = body.error.code;
        if (typeof body.error?.message === "string") message = body.error.message;
      } catch {
        // Not the protocol's error body; keep the text.
      }
      if (code === "lease_lost") this.leases.lost.add(request.database);
      throw new StateStoreError(
        code,
        `State store ${request.database}: ${response.status} ${code}: ${message}`,
        response.status,
      );
    }
    const body = JSON.parse(text) as WireResponse;
    if (typeof body.revision !== "number" || !Array.isArray(body.results)) {
      throw new StateStoreError("bad_response", `State store ${request.database}: bad response`);
    }
    return body;
  }
}

function statement(op: StatementOp, sql: string, params: readonly SqliteValue[]): WireStatement {
  return params.length === 0 ? { op, sql } : { op, sql, params: params.map(encodeValue) };
}

function rowsOf(result: WireResult | undefined): Record<string, SqliteValue>[] {
  if (result === null || result === undefined || !("rows" in result)) {
    throw new StateStoreError("bad_response", "State store answered a read without rows");
  }
  return result.rows.map(decodeRow);
}

function changesOf(result: WireResult | undefined): number {
  if (result === null || result === undefined || !("changes" in result)) {
    throw new StateStoreError("bad_response", "State store answered a count without changes");
  }
  return result.changes;
}

/** Runs one operation at a time, in call order. */
class SerialQueue {
  private tail: Promise<unknown> = Promise.resolve();

  run<T>(operation: () => Promise<T>): Promise<T> {
    const result = this.tail.then(operation);
    this.tail = result.catch(() => undefined);
    return result;
  }
}

/** One database of the store, as pi-durable's `SqliteDatabase`. */
export class RemoteSqliteDatabase implements SqliteDatabase {
  private readonly queue = new SerialQueue();
  private revision: number | undefined;
  private closed = false;

  constructor(
    private readonly client: RemoteSqliteClient,
    readonly name: string,
  ) {}

  /** The revision the last answer carried; undefined before the first. */
  get currentRevision(): number | undefined {
    return this.revision;
  }

  /**
   * Take the lease for this process. Claiming `state` (once per server start) takes it from
   * whoever held it and gives the process its epoch. Any other database is claimed once per
   * process with that epoch, so a later open, even from a rebuilt client, uses the claim instead
   * of taking the database back; one this process lost, or any once it lost `state`, refuses with
   * `lease_lost` without asking the store.
   */
  claim(): Promise<void> {
    return this.queue.run(async () => {
      const leases = this.client.leases;
      if (this.name === STATE_DATABASE) {
        const { epoch } = await this.send({ claim: true });
        if (typeof epoch !== "number") {
          throw new StateStoreError(
            "bad_response",
            `State store ${this.name}: claim without epoch`,
          );
        }
        leases.epoch = epoch;
        return;
      }
      if (leases.lost.has(this.name) || leases.lost.has(STATE_DATABASE)) {
        throw new StateStoreError(
          "lease_lost",
          `State store ${this.name}: another server took it from this process`,
          409,
        );
      }
      if (leases.claimed.has(this.name)) return;
      if (leases.epoch === undefined) {
        throw new Error(`State store ${this.name}: claim ${STATE_DATABASE} first`);
      }
      await this.send({ claim: true, epoch: leases.epoch });
      leases.claimed.add(this.name);
    });
  }

  /** The database's revision; needs no lease. */
  probe(): Promise<number> {
    return this.queue.run(async () => (await this.send({})).revision);
  }

  exec(sql: string): Promise<void> {
    return this.queue.run(async () => {
      await this.request([statement("exec", sql, [])], true);
    });
  }

  run(sql: string, ...params: SqliteValue[]): Promise<void> {
    return this.queue.run(async () => {
      await this.request([statement("run", sql, params)], true);
    });
  }

  runCounted(sql: string, ...params: SqliteValue[]): Promise<number> {
    return this.queue.run(async () =>
      changesOf((await this.request([statement("changes", sql, params)], true))[0]),
    );
  }

  get<T extends object>(sql: string, ...params: SqliteValue[]): Promise<T | undefined> {
    return this.queue.run(
      async () =>
        rowsOf((await this.request([statement("rows", sql, params)], false))[0])[0] as
          T | undefined,
    );
  }

  all<T extends object>(sql: string, ...params: SqliteValue[]): Promise<T[]> {
    return this.queue.run(
      async () => rowsOf((await this.request([statement("rows", sql, params)], false))[0]) as T[],
    );
  }

  transaction<T>(callback: (transaction: SqliteExecutor) => Promise<T>): Promise<T> {
    return this.queue.run(async () => {
      const transaction = new RemoteTransaction(this);
      let result: T;
      try {
        result = await callback(transaction);
      } finally {
        transaction.active = false;
      }
      // Nothing reached the store before this: a callback that threw left it as it was.
      if (transaction.writes.length > 0) await this.request(transaction.writes, true);
      return result;
    });
  }

  close(): Promise<void> {
    return this.queue.run(async () => {
      this.closed = true;
    });
  }

  /** @internal Runs statements under this client's lease. */
  async request(statements: WireStatement[], commit: boolean): Promise<WireResult[]> {
    const results: WireResult[] = [];
    await this.send({ commit, statements }, results);
    if (results.length !== statements.length) {
      throw new StateStoreError("bad_response", `State store ${this.name}: wrong result count`);
    }
    return results;
  }

  private async send(
    fields: Pick<WireRequest, "claim" | "epoch" | "commit" | "statements">,
    results?: WireResult[],
  ): Promise<WireResponse> {
    if (this.closed) throw new Error(`State store database ${this.name} is closed`);
    const response = await this.client.send({
      v: STATE_STORE_PROTOCOL_VERSION,
      database: this.name,
      owner: this.client.owner,
      ...fields,
    });
    this.revision = response.revision;
    results?.push(...response.results);
    return response;
  }
}

/** A transaction handle: writes wait for the commit, reads replay them first. */
class RemoteTransaction implements SqliteExecutor {
  active = true;
  readonly writes: WireStatement[] = [];

  constructor(private readonly database: RemoteSqliteDatabase) {}

  async exec(sql: string): Promise<void> {
    this.check();
    this.writes.push(statement("exec", sql, []));
  }

  async run(sql: string, ...params: SqliteValue[]): Promise<void> {
    this.check();
    this.writes.push(statement("run", sql, params));
  }

  async runCounted(sql: string, ...params: SqliteValue[]): Promise<number> {
    const write = statement("changes", sql, params);
    const changes = changesOf((await this.read(write)).at(-1));
    this.writes.push(write);
    return changes;
  }

  async get<T extends object>(sql: string, ...params: SqliteValue[]): Promise<T | undefined> {
    return rowsOf((await this.read(statement("rows", sql, params))).at(-1))[0] as T | undefined;
  }

  async all<T extends object>(sql: string, ...params: SqliteValue[]): Promise<T[]> {
    return rowsOf((await this.read(statement("rows", sql, params))).at(-1)) as T[];
  }

  private read(last: WireStatement): Promise<WireResult[]> {
    this.check();
    return this.database.request([...this.writes, last], false);
  }

  private check(): void {
    if (!this.active) throw new Error("SQLite transaction handle is no longer active");
  }
}

/**
 * Why `url` cannot be a state store URL, or undefined when it can. The store sees every chat and
 * the server's keys, so it takes https, or http to a loopback host. `allowHttp`
 * (`OPPI_STATE_STORE_ALLOW_HTTP=1`) admits plain http to any host, for a deploy whose hop never
 * leaves its provider and has no TLS endpoint: in a Cloudflare container the store is the Worker's
 * outbound handler, on `http://state.oppi.internal`.
 */
export function stateStoreUrlProblem(url: string, allowHttp = false): string | undefined {
  if (!URL.canParse(url)) return "not a URL";
  const { protocol, hostname } = new URL(url);
  if (protocol === "https:") return undefined;
  if (protocol !== "http:") return "expected an https URL";
  if (allowHttp || isLoopbackHostname(hostname)) return undefined;
  return `http is only for a loopback host; use https, or set ${STATE_STORE_ALLOW_HTTP_ENV}=1 for a hop that never leaves your provider`;
}

/**
 * The client for `OPPI_STATE_STORE_URL`, or undefined when the server keeps its state on local
 * disk. A URL it cannot use throws: the server must not start on its own disk instead.
 */
export function stateStoreClient(
  env: NodeJS.ProcessEnv = process.env,
): RemoteSqliteClient | undefined {
  const url = env[STATE_STORE_URL_ENV]?.trim();
  if (!url) return undefined;
  const problem = stateStoreUrlProblem(url, env[STATE_STORE_ALLOW_HTTP_ENV] === "1");
  if (problem) throw new Error(`${STATE_STORE_URL_ENV}: ${problem}`);
  const token = env[STATE_STORE_TOKEN_ENV];
  return new RemoteSqliteClient({ url, ...(token ? { token } : {}) });
}

/** The state store database that holds durable store `storeId`. */
export function durableStoreDatabase(storeId: string): string {
  return `durable/${storeId}`;
}
