/**
 * The on-disk layout of a durable store: one directory per store id under the data dir's
 * `durable/sessions`, holding the SQLite file, meta.json, the proper-lockfile directory, and the
 * clean-close marker. `SessionHost` opens and locks a store; this module only names and writes
 * its files.
 */
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { rm } from "node:fs/promises";
import { join } from "node:path";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import { writeFileAtomic } from "./storage/atomic-file.js";
import type { Session } from "./types.js";

// The component the store's log events have always carried, from before this module split off.
const log = createLogger({ base: { component: "durable_harness" } });

const STORE_ID = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const METADATA_FILE = "meta.json";
export const STORAGE_FILE = "session.sqlite";
/**
 * The store's proper-lockfile directory, inside the store directory. As a `<storeId>.lock`
 * sibling it was the newest entry under the sessions root (each refresh touches its mtime), so
 * a reader that opened `session.sqlite` in "the latest store" created that file inside the live
 * lock: the next refresh saw a changed mtime and the store lost its lock.
 */
export const LOCK_DIR = ".lock";
/**
 * Present in a closed store's directory only when `SessionHost.close` finished killing every
 * running invocation and cleaning up every sandbox env without error. Removed when the store next
 * opens, so a crash or failed guest kill leaves it absent.
 */
const CLEAN_CLOSE_FILE = ".clean-close";

/** Whether the store in `directory` carries the clean-close marker. */
export function hasCleanCloseMarker(directory: string): boolean {
  return existsSync(join(directory, CLEAN_CLOSE_FILE));
}

export function setCleanClose(directory: string, storeId: string, present: boolean): void {
  const path = join(directory, CLEAN_CLOSE_FILE);
  try {
    if (present) writeFileSync(path, "", { mode: 0o600 });
    else rmSync(path, { force: true });
  } catch (error) {
    log.warn(
      present ? "durable_store.clean_close_write_failed" : "durable_store.clean_close_clear_failed",
      {
        storeId,
        error: safeErrorMessage(error),
      },
    );
  }
}

export function durableSessionsRoot(dataDir: string): string {
  return join(dataDir, "durable", "sessions");
}

export function durableStoreDir(dataDir: string, storeId: string): string {
  return join(durableSessionsRoot(dataDir), storeId);
}

export function durableStoreSqlitePath(dataDir: string, storeId: string): string {
  return join(durableStoreDir(dataDir, storeId), STORAGE_FILE);
}

export function durableStoreLockPath(dataDir: string, storeId: string): string {
  return join(durableStoreDir(dataDir, storeId), LOCK_DIR);
}

export function isDurableStoreId(storeId: string): boolean {
  return STORE_ID.test(storeId);
}

export function assertDurableStoreId(storeId: string): void {
  if (!isDurableStoreId(storeId)) throw new Error(`Invalid durable store id: ${storeId}`);
}

/** Remove closed store `storeId`: its SQLite file, with every conversation in it, and meta.json. */
export async function removeDurableStore(dataDir: string, storeId: string): Promise<void> {
  assertDurableStoreId(storeId);
  await rm(durableStoreDir(dataDir, storeId), { recursive: true, force: true });
}

export interface DurableStoreMeta {
  createdAt: number;
  cwd: string;
  name?: string;
  workspaceId?: string;
  agent?: { id: string; version: number };
}

export function durableStoreMetaFromSession(session: Session, cwd: string): DurableStoreMeta {
  const agent =
    session.launch?.agentId !== undefined
      ? {
          id: session.launch.agentId,
          version: session.launch.agentVersion ?? 0,
        }
      : undefined;
  return {
    createdAt: session.createdAt,
    cwd,
    ...(session.name ? { name: session.name } : {}),
    ...(session.workspaceId ? { workspaceId: session.workspaceId } : {}),
    ...(agent ? { agent } : {}),
  };
}

export function readStoreMeta(directory: string): DurableStoreMeta | undefined {
  const path = join(directory, METADATA_FILE);
  if (!existsSync(path)) return undefined;
  let value: unknown;
  try {
    value = JSON.parse(readFileSync(path, "utf8"));
  } catch (error) {
    throw new Error("Durable store meta.json is invalid", { cause: error });
  }
  if (typeof value !== "object" || value === null) {
    throw new Error("Durable store meta.json is invalid");
  }
  const record = value as { createdAt?: unknown; cwd?: unknown };
  if (typeof record.createdAt !== "number" || typeof record.cwd !== "string") {
    throw new Error("Durable store meta.json is invalid");
  }
  const meta: DurableStoreMeta = { createdAt: record.createdAt, cwd: record.cwd };
  const name = (value as { name?: unknown }).name;
  if (typeof name === "string") meta.name = name;
  const workspaceId = (value as { workspaceId?: unknown }).workspaceId;
  if (typeof workspaceId === "string") meta.workspaceId = workspaceId;
  const agent = (value as { agent?: unknown }).agent;
  if (
    typeof agent === "object" &&
    agent !== null &&
    typeof (agent as { id?: unknown }).id === "string" &&
    typeof (agent as { version?: unknown }).version === "number"
  ) {
    meta.agent = {
      id: (agent as { id: string }).id,
      version: (agent as { version: number }).version,
    };
  }
  return meta;
}

export function writeStoreMeta(directory: string, meta: DurableStoreMeta): void {
  const body: Record<string, unknown> = { createdAt: meta.createdAt, cwd: meta.cwd };
  if (meta.name !== undefined) body.name = meta.name;
  if (meta.workspaceId !== undefined) body.workspaceId = meta.workspaceId;
  if (meta.agent !== undefined) body.agent = meta.agent;
  // Durable: without meta.json a store the server just created cannot be opened again.
  writeFileAtomic(join(directory, METADATA_FILE), `${JSON.stringify(body, null, "\t")}\n`, {
    durable: true,
  });
}
