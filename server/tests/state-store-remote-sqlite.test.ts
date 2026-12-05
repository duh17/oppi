import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { SqliteStorage } from "@earendil-works/pi-durable/storage/sqlite";
import { registerStorageConformance } from "@earendil-works/pi-durable/testing";
import {
  RemoteSqliteClient,
  STATE_DATABASE,
  STATE_STORE_PROTOCOL_VERSION,
  StateStoreError,
  stateStoreClient,
  stateStoreUrlProblem,
  type RemoteSqliteDatabase,
} from "../src/state-store/remote-sqlite.js";
import { ReferenceStateStore } from "../src/state-store/reference-server.js";
import { makeTempDir } from "./harness/temp-dir.js";

const TOKEN = "test-state-store-token";
let store: ReferenceStateStore;
let url: string;
let databases = 0;

beforeAll(async () => {
  store = new ReferenceStateStore({ directory: makeTempDir("oppi-state-store-"), token: TOKEN });
  url = await store.listen();
  // Each server's start: its claim of `state` gives it the epoch its other claims carry.
  for (const owner of [undefined, "server-a", "server-b"]) {
    await client({ owner }).database(STATE_DATABASE).claim();
  }
});
afterAll(async () => {
  await store.close();
});

const client = (options: { fetch?: typeof fetch; token?: string; owner?: string } = {}) =>
  new RemoteSqliteClient({
    url,
    token: options.token ?? TOKEN,
    fetch: options.fetch,
    ...(options.owner ? { owner: options.owner } : {}),
  });
const fresh = () => `test/db-${++databases}`;

async function claimed(database: RemoteSqliteDatabase): Promise<RemoteSqliteDatabase> {
  await database.claim();
  return database;
}

registerStorageConformance({ describe, expect, it }, "remote SQLite state store", async (use) => {
  const name = fresh();
  const remote = client();
  const storage = await SqliteStorage.open(await claimed(remote.database(name)));
  try {
    await use(storage);
  } finally {
    await storage.close(context);
    await remote.drop(name);
  }
});

describe("remote SQLite transactions", () => {
  /** A claimed database with an `items` table; every client of this process shares the owner. */
  async function table(name: string, owner?: string): Promise<void> {
    const db = await claimed(client({ owner }).database(name));
    await db.exec("CREATE TABLE items (value TEXT NOT NULL UNIQUE)");
  }
  const count = async (name: string, owner?: string): Promise<number> =>
    Number(
      (await client({ owner }).database(name).get<{ n: number }>("SELECT count(*) AS n FROM items"))
        ?.n,
    );

  it("lets a transaction read its own writes and stores nothing before the commit", async () => {
    const name = fresh();
    await table(name);
    const db = client().database(name);
    const seen = await db.transaction(async (transaction) => {
      await transaction.run("INSERT INTO items (value) VALUES (?)", "a");
      const inside = await transaction.get<{ n: number }>("SELECT count(*) AS n FROM items");
      expect(await count(name)).toBe(0);
      return inside?.n;
    });
    expect(seen).toBe(1);
    expect(await count(name)).toBe(1);
  });

  it("stores nothing for a callback that throws", async () => {
    const name = fresh();
    await table(name);
    const db = client().database(name);
    const failure = new Error("callback failed");
    await expect(
      db.transaction(async (transaction) => {
        await transaction.run("INSERT INTO items (value) VALUES (?)", "a");
        throw failure;
      }),
    ).rejects.toBe(failure);
    expect(await count(name)).toBe(0);
  });

  it("rolls back every statement of a commit when one fails", async () => {
    const name = fresh();
    await table(name);
    const db = client().database(name);
    await expect(
      db.transaction(async (transaction) => {
        await transaction.run("INSERT INTO items (value) VALUES (?)", "a");
        await transaction.run("INSERT INTO items (value) VALUES (?)", "a");
      }),
    ).rejects.toMatchObject({ code: "sql_error" });
    expect(await count(name)).toBe(0);
  });

  it("hands the lease to the newest claim: the earlier owner's next request fails before it runs", async () => {
    const name = fresh();
    await table(name, "server-a");
    const first = client({ owner: "server-a" }).database(name);
    await first.run("INSERT INTO items (value) VALUES (?)", "first");
    const second = await claimed(client({ owner: "server-b" }).database(name));
    await expect(first.run("INSERT INTO items (value) VALUES (?)", "late")).rejects.toMatchObject({
      code: "lease_lost",
      status: 409,
    });
    await expect(first.get("SELECT 1 AS one")).rejects.toMatchObject({ code: "lease_lost" });
    await second.run("INSERT INTO items (value) VALUES (?)", "second");
    expect(await count(name, "server-b")).toBe(2);
    // A probe needs no lease: it tells anyone the revision.
    expect(await first.probe()).toBe(second.currentRevision);
  });

  it("moves the revision only for a commit that changed the database", async () => {
    const db = await claimed(client().database(fresh()));
    await db.exec("CREATE TABLE items (value TEXT NOT NULL UNIQUE)");
    await db.run("INSERT INTO items (value) VALUES ('a')");
    const revision = db.currentRevision;
    // A migration check that finds the schema current, and a write that writes nothing.
    await db.transaction(async (transaction) => {
      await transaction.exec("CREATE TABLE IF NOT EXISTS items (value TEXT NOT NULL UNIQUE)");
      await transaction.run("INSERT OR IGNORE INTO items (value) VALUES ('a')");
      await transaction.get("SELECT count(*) AS n FROM items");
    });
    expect(db.currentRevision).toBe(revision);
    await db.exec("CREATE INDEX items_value ON items (value)");
    expect(db.currentRevision).toBe(revision! + 1);
    await db.run("UPDATE items SET value = 'b'");
    expect(db.currentRevision).toBe(revision! + 2);
  });

  it("fences a claim or drop that carries an older epoch than the database recorded", async () => {
    const name = fresh();
    const newer = await claimed(client({ owner: "server-b" }).database(name));
    const wire = (fields: object) =>
      client({ owner: "server-a" }).send({
        v: STATE_STORE_PROTOCOL_VERSION,
        database: name,
        owner: "server-a",
        ...fields,
      });
    const older = client({ owner: "server-a" }).leases.epoch!;
    await expect(wire({ claim: true, epoch: older })).rejects.toMatchObject({ code: "lease_lost" });
    await expect(wire({ drop: true, epoch: older })).rejects.toMatchObject({ code: "lease_lost" });
    await expect(wire({ claim: true })).rejects.toMatchObject({ code: "bad_request" });
    // The newer server still holds it, and the older process claims it no more.
    await newer.exec("CREATE TABLE items (value TEXT)");
    await expect(client({ owner: "server-a" }).database(name).claim()).rejects.toMatchObject({
      code: "lease_lost",
    });
  });

  it("refuses statements on a database nobody claimed", async () => {
    await expect(client().database(fresh()).get("SELECT 1 AS one")).rejects.toMatchObject({
      code: "lease_lost",
    });
  });

  it("lets the same owner go on after a commit whose answer was lost, with the commit stored once", async () => {
    const name = fresh();
    await table(name);
    let loseAnswer = false;
    const losing: typeof fetch = async (input, init) => {
      const response = await fetch(input, init);
      if (!loseAnswer) return response;
      loseAnswer = false;
      await response.body?.cancel();
      throw new TypeError("connection reset");
    };
    const db = client({ fetch: losing }).database(name);
    loseAnswer = true;
    await expect(db.run("INSERT INTO items (value) VALUES (?)", "a")).rejects.toMatchObject({
      code: "unreachable",
    });
    expect(await count(name)).toBe(1);
    await db.run("INSERT INTO items (value) VALUES (?)", "b");
    expect(await count(name)).toBe(2);
  });

  it("carries blobs, big integers and nulls both ways", async () => {
    const db = await claimed(client().database(fresh()));
    await db.exec("CREATE TABLE v (b BLOB, i INTEGER, n TEXT)");
    const bytes = new Uint8Array([0, 1, 254, 255]);
    await db.run("INSERT INTO v (b, i, n) VALUES (?, ?, ?)", bytes, 2n ** 40n, null);
    expect(await db.get("SELECT b, i, n FROM v")).toEqual({ b: bytes, i: 2 ** 40, n: null });
  });
});

describe("reference state store", () => {
  it("refuses a request without the store's token", async () => {
    const error = await client({ token: "wrong" })
      .database(fresh())
      .get("SELECT 1 AS one")
      .catch((caught: unknown) => caught);
    expect(error).toBeInstanceOf(StateStoreError);
    expect(error).toMatchObject({ code: "unauthorized", status: 401 });
  });

  it("does not start without a token", () => {
    expect(
      () => new ReferenceStateStore({ directory: makeTempDir("oppi-state-store-"), token: "" }),
    ).toThrow(/token/);
  });

  it("answers 415 to a body that is not JSON", async () => {
    const response = await fetch(url, {
      method: "POST",
      headers: { authorization: `Bearer ${TOKEN}`, "content-type": "text/plain" },
      body: "{}",
    });
    expect(response.status).toBe(415);
  });

  it("refuses SQL that reaches another database, ends the transaction, or reads the lease", async () => {
    const name = fresh();
    const db = await claimed(client().database(name));
    await db.exec("CREATE TABLE items (value TEXT)");
    for (const sql of [
      "ATTACH DATABASE ':memory:' AS other",
      "INSERT INTO items VALUES ('a'); COMMIT; INSERT INTO items VALUES ('b')",
      "INSERT INTO items VALUES ('a'); ROLLBACK",
      "UPDATE _state_store SET owner = 'someone-else'",
    ]) {
      await expect(db.exec(sql), sql).rejects.toMatchObject({ code: "sql_error" });
    }
    await expect(db.get("SELECT owner FROM _state_store")).rejects.toMatchObject({
      code: "sql_error",
    });
    // Nothing of those stored, and the lease and the database still work.
    expect(await db.get("SELECT count(*) AS n FROM items")).toEqual({ n: 0 });
    await db.run("INSERT INTO items VALUES ('c')");
    expect(await db.get("SELECT count(*) AS n FROM items")).toEqual({ n: 1 });
  });
});

describe("state store URL", () => {
  it.each([
    "https://state.example.com/oppi",
    "http://127.0.0.1:7760/",
    "http://localhost:7760",
    "http://[::1]:7760/",
  ])("takes %s", (value) => {
    expect(stateStoreUrlProblem(value)).toBeUndefined();
  });

  it.each([
    "http://state.oppi.internal",
    "http://state.example.com",
    "http://10.0.0.5:7760",
    "ftp://state.example.com",
    "state.example.com",
  ])("refuses %s, and the server does not start on its own disk", (value) => {
    expect(stateStoreUrlProblem(value)).toBeDefined();
    expect(() => stateStoreClient({ OPPI_STATE_STORE_URL: value })).toThrow(/OPPI_STATE_STORE_URL/);
  });

  it("takes plain http to another host only with OPPI_STATE_STORE_ALLOW_HTTP=1", () => {
    const value = "http://state.oppi.internal";
    expect(() => stateStoreClient({ OPPI_STATE_STORE_URL: value })).toThrow(/ALLOW_HTTP/);
    expect(
      stateStoreClient({ OPPI_STATE_STORE_URL: value, OPPI_STATE_STORE_ALLOW_HTTP: "1" })?.url,
    ).toBe(value);
    expect(stateStoreUrlProblem("ftp://state.example.com", true)).toBeDefined();
  });

  it("keeps state on local disk without a URL", () => {
    expect(stateStoreClient({ OPPI_STATE_STORE_TOKEN: TOKEN })).toBeUndefined();
  });
});
