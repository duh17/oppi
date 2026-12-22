/**
 * Opens a durable store's local SQLite file as pi-durable's `openNodeSqliteDatabase` does, on a
 * connection whose slow calls are reported (`sqlite-timing.ts`): that opener takes no connection.
 * `sqlite-timing.test.ts` holds the two to the same settings.
 */
import type { NodeSqliteDatabase } from "@earendil-works/pi-durable/storage/sqlite/node";

import { SqliteTimer } from "./sqlite-timing.js";

export async function openDurableSqlite(path: string): Promise<NodeSqliteDatabase> {
  const [{ DatabaseSync }, { NodeSqliteDatabase }] = await Promise.all([
    import("node:sqlite"),
    import("@earendil-works/pi-durable/storage/sqlite/node"),
  ]);
  const connection = new DatabaseSync(path, { timeout: 5_000 });
  new SqliteTimer("durable_store", () => connection.isTransaction).attach(connection);
  const database = new NodeSqliteDatabase(connection);
  try {
    await database.exec("PRAGMA journal_mode = WAL");
    await database.exec("PRAGMA synchronous = NORMAL");
    await database.exec("PRAGMA wal_autocheckpoint = 1000");
    // Apple's SQLite defaults it on; Homebrew's, which Bun loads on macOS, does not.
    await database.exec("PRAGMA checkpoint_fullfsync = ON");
    return database;
  } catch (error) {
    await database.close().catch(() => undefined);
    throw error;
  }
}
