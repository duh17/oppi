/**
 * State mirror: with `OPPI_STATE_STORE_URL`, the server's own state files outside the durable
 * stores (`MIRRORED_PATHS`: config and identity keys, the session database, settings and pins,
 * workspaces, plugin server documents, icons, chat attachments, durable store metadata) are copied
 * to the state store's `state` database, so a server whose disk is replaced (a container's sleep
 * or redeploy) gets them back. The durable stores themselves need no mirror: their commits go to
 * the store.
 *
 * - `restore()` runs before anything opens these files. It claims the `state` database's lease
 *   (`remote-sqlite.ts`), which gives this server process the epoch its durable store claims
 *   carry, then makes the mirrored paths on disk equal to the store's copy, unless
 *   this disk wrote that copy: `state-mirror.json` holds this disk's random id and the store
 *   records the id of the disk that last restored or created it. The same id means no other disk
 *   wrote since, so this disk is as new or newer (a lost answer to its last commit included), and
 *   the next sync uploads it. A store that has never been written leaves the disk as it is. Lazy
 *   files (chat media) are not downloaded: `restoreMirroredFile` fetches one on its first read,
 *   into its folder only while that still exists. Restored files are written in
 *   `.state-mirror-restoring/`, outside every mirrored path, and renamed in.
 * - `sync()` runs every `intervalMs` and once more at shutdown. It finds changed files by stat,
 *   streams each in 256 KiB chunks named by SHA-256, uploads the chunks the store lacks in
 *   requests of up to 4 MiB as it reads, then commits the new file list and drops unreferenced
 *   chunks in one request. Every commit is idempotent (`INSERT OR IGNORE` chunks, `INSERT OR
 *   REPLACE` files), so a failed sync reloads the store's file list and the next one retries.
 *   SQLite files are read through SQLite's online backup, so a copy is never torn and keeps its
 *   page layout (a small change uploads few chunks).
 * - Another server that claims the store stops this mirror for good (`lease_lost`).
 *
 * What a hard kill loses: changes since the last sync (`intervalMs`). The durable stores lose
 * nothing, so a chat created in that window has its store but no Session row: it is not listed.
 *
 * Store layout (`state` database): `mirror_files(path, mode, size, chunks)` with `chunks` a JSON
 * array of hashes, `mirror_chunks(hash, data)`, and `mirror_meta(key, value)` with the `writer`
 * disk id.
 */
import { createHash, randomUUID } from "node:crypto";
import {
  closeSync,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  rmSync,
  statSync,
} from "node:fs";
import { chmod, mkdir, open, readdir, rename, rm, stat } from "node:fs/promises";
import { dirname, join, posix, resolve, sep } from "node:path";
import { createLogger } from "../logger.js";
import { safeErrorMessage } from "../log-utils.js";
import { syncDirectory, writeFileAtomic } from "../storage/atomic-file.js";
import { selectSqliteLibrary } from "../sqlite-compat.js";
import { DEFAULT_DATA_DIR } from "../storage/config-store.js";
import {
  STATE_DATABASE,
  isLeaseLost,
  stateStoreClient,
  type RemoteSqliteClient,
  type RemoteSqliteDatabase,
} from "./remote-sqlite.js";

const log = createLogger({ base: { component: "state_mirror" } });

const MARKER_FILE = "state-mirror.json";
/** Where a SQLite file's backup copy is read from; one sync runs at a time. */
const BACKUP_COPY = ".state-mirror-copy.sqlite";
/** Where restored files are written before they are renamed in: outside every mirrored path. */
const RESTORING_DIR = ".state-mirror-restoring";
const BACKUP_ALL_PAGES = 2 ** 31 - 1;
const CHUNK_BYTES = 256 * 1024;
/** Raw chunk bytes per upload request, and chunks per download request. */
const UPLOAD_BATCH_BYTES = 4 * 1024 * 1024;
const DOWNLOAD_BATCH_CHUNKS = 16;
const DEFAULT_INTERVAL_MS = 2_000;

export interface MirroredPath {
  /** Relative to the data directory, with `/`. */
  readonly path: string;
  /** `sqlite` files are copied through SQLite's backup and restored without stale WAL files. */
  readonly kind: "file" | "dir" | "sqlite";
  /** For a `dir`: which files under it are mirrored (relative to the data directory). */
  readonly only?: (relativePath: string) => boolean;
  /**
   * For a `dir`: files restored on first read (`restoreMirroredFile`) instead of at start. Their
   * names must name their content: a file is never rewritten under the same name.
   */
  readonly lazy?: (relativePath: string) => boolean;
}

/** What must survive a lost disk, besides the durable stores. */
export const MIRRORED_PATHS: readonly MirroredPath[] = [
  { path: "config.json", kind: "file" },
  { path: "identity_ed25519", kind: "file" },
  { path: "identity_ed25519.pub", kind: "file" },
  { path: "session-state.db", kind: "sqlite" },
  { path: "settings", kind: "dir" },
  { path: "workspaces", kind: "dir" },
  { path: "plugins", kind: "dir" },
  { path: "icon-assets", kind: "dir" },
  {
    path: "session-attachments",
    kind: "dir",
    lazy: (path) => posix.basename(path) !== "manifest.json",
  },
  { path: "durable/sessions", kind: "dir", only: (path) => posix.basename(path) === "meta.json" },
  { path: "live-streams.json", kind: "file" },
  { path: "live-activity-state.json", kind: "file" },
];

const SCHEMA = `CREATE TABLE IF NOT EXISTS mirror_files (
  path TEXT PRIMARY KEY, mode INTEGER NOT NULL, size INTEGER NOT NULL, chunks TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS mirror_chunks (hash TEXT PRIMARY KEY, data BLOB NOT NULL);
CREATE TABLE IF NOT EXISTS mirror_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);`;
const SET_WRITER = "INSERT OR REPLACE INTO mirror_meta (key, value) VALUES ('writer', ?)";

interface LocalFile {
  readonly path: string;
  readonly kind: "file" | "sqlite";
  /** Stat signature: a file whose signature did not change is not read again. */
  readonly signature: string;
  readonly mode: number;
}

interface StoredFile {
  signature: string;
  readonly mode: number;
  readonly size: number;
  readonly chunks: readonly string[];
}

export interface StateMirrorOptions {
  intervalMs?: number;
  paths?: readonly MirroredPath[];
}

let activeMirror: StateMirror | undefined;

export class StateMirror {
  readonly dataDir: string;
  private readonly database: RemoteSqliteDatabase;
  private readonly intervalMs: number;
  private readonly paths: readonly MirroredPath[];
  /** The store's file list as this process last wrote or read it. */
  private synced = new Map<string, StoredFile>();
  /** Chunks the store holds. */
  private known = new Set<string>();
  /** Lazy files in the store that this disk has not fetched: absent here, but not deleted. */
  private remoteOnly = new Set<string>();
  /** A sync failed with an unknown outcome: reload `synced` and `known` before the next one. */
  private stale = false;
  /** Another server claimed the store: this mirror never writes again. */
  private lost = false;
  private timer: ReturnType<typeof setInterval> | undefined;
  private running: Promise<void> | undefined;
  private failing = false;
  private readonly fetching = new Map<string, Promise<boolean>>();

  constructor(dataDir: string, client: RemoteSqliteClient, options: StateMirrorOptions = {}) {
    this.dataDir = resolve(dataDir);
    this.database = client.database(STATE_DATABASE);
    this.intervalMs = options.intervalMs ?? DEFAULT_INTERVAL_MS;
    this.paths = options.paths ?? MIRRORED_PATHS;
  }

  /**
   * Claim the store and bring the mirrored paths back when another disk wrote its copy:
   * `restored`, `current` (this disk wrote it), or `empty` (nothing stored yet).
   */
  async restore(): Promise<"restored" | "current" | "empty"> {
    // Only this mirror writes the database and its first commit creates the tables, so
    // revision 0 means nothing is stored.
    await this.database.claim();
    const revision = this.database.currentRevision;
    const disk = this.diskId();
    // Left by a restore cut off before its rename.
    await rm(join(this.dataDir, RESTORING_DIR), { recursive: true, force: true });
    if (revision === 0) {
      await this.database.transaction(async (transaction) => {
        await transaction.exec(SCHEMA);
        await transaction.run(SET_WRITER, disk);
      });
      return "empty";
    }
    const writer = await this.database.get<{ value: string }>(
      "SELECT value FROM mirror_meta WHERE key = 'writer'",
    );
    await this.loadStore();
    if (writer?.value === disk) {
      for (const path of this.synced.keys()) {
        if (this.safeRoot(path)?.lazy?.(path) && !existsSync(this.absolute(path)))
          this.remoteOnly.add(path);
      }
      return "current";
    }
    await this.writeStoreToDisk();
    // Only now: a restore cut off half way still names another disk, so it runs again.
    await this.database.run(SET_WRITER, disk);
    return "restored";
  }

  start(): void {
    if (this.timer || this.lost) return;
    this.timer = setInterval(() => {
      if (!this.running) void this.sync().catch(() => undefined);
    }, this.intervalMs);
    this.timer.unref();
  }

  /** Stop the timer and run one last sync. */
  async stop(): Promise<void> {
    if (this.timer) clearInterval(this.timer);
    this.timer = undefined;
    await this.running?.catch(() => undefined);
    await this.sync();
  }

  /** Upload what changed since the last sync. One runs at a time. */
  sync(): Promise<void> {
    if (this.lost) {
      return Promise.reject(new Error("State mirror stopped: another server claimed the store"));
    }
    const run = (this.running ??= this.syncOnce()
      .then(
        () => {
          if (this.failing) log.info("state_mirror.sync_recovered", {});
          this.failing = false;
        },
        (error: unknown) => {
          // The commit may have been stored or not: read the store's state before the next one.
          this.stale = true;
          if (isLeaseLost(error)) {
            this.lost = true;
            if (this.timer) clearInterval(this.timer);
            this.timer = undefined;
            log.error("state_mirror.lease_lost", { error: safeErrorMessage(error) });
          } else if (!this.failing) {
            log.warn("state_mirror.sync_failed", { error: safeErrorMessage(error) });
          }
          this.failing = true;
          throw error;
        },
      )
      .finally(() => {
        this.running = undefined;
      }));
    return run;
  }

  /**
   * Fetch lazy file `path` from the store when it is not on disk. False when the store does not
   * hold it as a lazy file.
   */
  restoreLazy(path: string): Promise<boolean> {
    const root = this.safeRoot(path);
    const file = this.synced.get(path);
    if (!root?.lazy?.(path) || !file || this.lost) return Promise.resolve(false);
    let fetching = this.fetching.get(path);
    if (!fetching) {
      fetching = (
        existsSync(this.absolute(path)) ? Promise.resolve(true) : this.writeFile(path, "file", file)
      ).finally(() => this.fetching.delete(path));
      this.fetching.set(path, fetching);
    }
    return fetching;
  }

  private async syncOnce(): Promise<void> {
    if (this.stale) {
      await this.loadStore();
      this.stale = false;
    }
    const local = await this.scan();
    for (const path of local.keys()) this.remoteOnly.delete(path);
    const upserts: Array<{ path: string; file: StoredFile }> = [];
    const uploader = new ChunkUploader(this.database, this.known);
    for (const file of local.values()) {
      const previous = this.synced.get(file.path);
      if (previous?.signature === file.signature) continue;
      const content = await this.upload(file, uploader).catch((error: unknown) => {
        if ((error as NodeJS.ErrnoException).code === "ENOENT") return undefined;
        throw error;
      });
      if (content === undefined) {
        local.delete(file.path);
        continue;
      }
      if (previous && previous.mode === file.mode && sameHashes(previous.chunks, content.chunks)) {
        previous.signature = file.signature;
        continue;
      }
      upserts.push({
        path: file.path,
        file: { signature: file.signature, mode: file.mode, ...content },
      });
    }
    await uploader.flush();
    const removed = [...this.synced.keys()].filter(
      (path) =>
        !local.has(path) &&
        !(this.remoteOnly.has(path) && existsSync(dirname(this.absolute(path)))),
    );
    if (upserts.length === 0 && removed.length === 0) return;

    await this.database.transaction(async (transaction) => {
      for (const { path, file } of upserts) {
        await transaction.run(
          "INSERT OR REPLACE INTO mirror_files (path, mode, size, chunks) VALUES (?, ?, ?, ?)",
          path,
          file.mode,
          file.size,
          JSON.stringify(file.chunks),
        );
      }
      for (const path of removed) {
        await transaction.run("DELETE FROM mirror_files WHERE path = ?", path);
      }
      await transaction.run(
        "DELETE FROM mirror_chunks WHERE hash NOT IN (SELECT value FROM mirror_files, json_each(mirror_files.chunks))",
      );
    });
    for (const { path, file } of upserts) this.synced.set(path, file);
    for (const path of removed) {
      this.synced.delete(path);
      this.remoteOnly.delete(path);
    }
    this.known = new Set([...this.synced.values()].flatMap((file) => file.chunks));
  }

  /** Stream `file` into the store's chunks; rejects with ENOENT when it is gone. */
  private async upload(
    file: LocalFile,
    uploader: ChunkUploader,
  ): Promise<{ size: number; chunks: string[] }> {
    const absolute = this.absolute(file.path);
    if (file.kind === "file")
      return readChunks(absolute, (hash, chunk) => uploader.add(hash, chunk));
    // Through SQLite: a plain read could see a half-checkpointed file and miss the WAL.
    selectSqliteLibrary(); // the library openDatabase uses, if this is the process's first open
    const { DatabaseSync, backup } = await import("node:sqlite");
    if (!existsSync(absolute)) throw Object.assign(new Error("gone"), { code: "ENOENT" });
    const copy = join(this.dataDir, BACKUP_COPY);
    removeLocal(copy, "sqlite");
    // Created first so the copy is the owner's alone; SQLite writes into it.
    closeSync(openSync(copy, "wx", 0o600));
    try {
      const source = new DatabaseSync(absolute, { readOnly: true });
      try {
        // Every page in one step (node:sqlite takes no -1): a write between steps restarts it.
        await backup(source, copy, { rate: BACKUP_ALL_PAGES });
      } finally {
        source.close();
      }
      return await readChunks(copy, (hash, chunk) => uploader.add(hash, chunk));
    } finally {
      removeLocal(copy, "sqlite");
    }
  }

  /** Read the store's file list and chunk set, keeping signatures of files it did not change. */
  private async loadStore(): Promise<void> {
    const rows = await this.database.all<{
      path: string;
      mode: number;
      size: number;
      chunks: string;
    }>("SELECT path, mode, size, chunks FROM mirror_files");
    const hashes = await this.database.all<{ hash: string }>("SELECT hash FROM mirror_chunks");
    const previous = this.synced;
    this.synced = new Map(
      rows.map((row) => {
        const chunks = JSON.parse(row.chunks) as string[];
        const mode = Number(row.mode);
        const old = previous.get(row.path);
        const same = old !== undefined && old.mode === mode && sameHashes(old.chunks, chunks);
        // Unknown until the disk is compared: the next sync reads the file once.
        return [
          row.path,
          { signature: same ? old.signature : "", mode, size: Number(row.size), chunks },
        ];
      }),
    );
    this.known = new Set(hashes.map((row) => row.hash));
    for (const path of this.remoteOnly) if (!this.synced.has(path)) this.remoteOnly.delete(path);
  }

  /** Make the mirrored paths on disk equal to the store's file list; lazy files stay remote. */
  private async writeStoreToDisk(): Promise<void> {
    const local = await this.scan();
    for (const file of local.values()) {
      if (!this.synced.has(file.path)) removeLocal(this.absolute(file.path), file.kind);
    }
    let lazy = 0;
    for (const [path, file] of this.synced) {
      const root = this.safeRoot(path);
      if (!root) {
        // The next sync removes it from the store: it is not on this disk.
        log.warn("state_mirror.path_refused", { path });
        continue;
      }
      const absolute = this.absolute(path);
      const kind = root.kind === "sqlite" ? "sqlite" : "file";
      // A SQLite file is always written: its WAL beside it could hold more than the main file.
      if (kind === "file" && (await sameChunksOnDisk(absolute, file.chunks))) {
        await chmod(absolute, file.mode & 0o777);
      } else if (root.lazy?.(path)) {
        removeLocal(absolute, "file");
        this.remoteOnly.add(path);
        lazy++;
        continue;
      } else {
        await this.writeFile(path, kind, file);
      }
      file.signature = signatureOf(absolute, kind === "sqlite");
    }
    log.info("state_mirror.restored", { files: this.synced.size, lazy });
  }

  /**
   * Write one stored file to disk from its chunks, atomically and durably, through a temporary file
   * no sync scans. A lazy file goes only into a folder that still exists (a chat deleted during
   * the fetch stays deleted): false when it is gone.
   */
  private async writeFile(
    path: string,
    kind: "file" | "sqlite",
    file: StoredFile,
  ): Promise<boolean> {
    const absolute = this.absolute(path);
    const directory = dirname(absolute);
    const lazy = this.safeRoot(path)?.lazy?.(path) === true;
    if (!lazy) await mkdir(directory, { recursive: true, mode: 0o700 });
    const restoring = join(this.dataDir, RESTORING_DIR);
    await mkdir(restoring, { recursive: true, mode: 0o700 });
    const temporary = join(restoring, randomUUID());
    try {
      const handle = await open(temporary, "wx", 0o600);
      try {
        let size = 0;
        for (let index = 0; index < file.chunks.length; index += DOWNLOAD_BATCH_CHUNKS) {
          const batch = file.chunks.slice(index, index + DOWNLOAD_BATCH_CHUNKS);
          const unique = [...new Set(batch)];
          const rows = await this.database.all<{ hash: string; data: Uint8Array }>(
            `SELECT hash, data FROM mirror_chunks WHERE hash IN (${unique.map(() => "?").join(", ")})`,
            ...unique,
          );
          const data = new Map(rows.map((row) => [row.hash, row.data]));
          for (const hash of batch) {
            const chunk = data.get(hash);
            if (!chunk || hashOf(chunk) !== hash)
              throw new Error(`State mirror: chunk ${hash} of ${path} is missing from the store`);
            await handle.write(chunk);
            size += chunk.length;
          }
        }
        if (size !== file.size) throw new Error(`State mirror: ${path} has the wrong size`);
        await handle.sync();
      } finally {
        await handle.close();
      }
      if (kind === "sqlite") removeLocal(absolute, "sqlite");
      // A rename creates no folder: a lazy file's folder deleted meanwhile fails it.
      await rename(temporary, absolute);
    } catch (error) {
      await rm(temporary, { force: true });
      if (lazy && (error as NodeJS.ErrnoException).code === "ENOENT" && !existsSync(directory)) {
        return false;
      }
      throw error;
    }
    await chmod(absolute, file.mode & 0o777);
    syncDirectory(directory);
    return true;
  }

  /** Every mirrored file on disk now. */
  private async scan(): Promise<Map<string, LocalFile>> {
    const files = new Map<string, LocalFile>();
    for (const root of this.paths) {
      const absolute = this.absolute(root.path);
      if (root.kind !== "dir") {
        const info = await stat(absolute).catch(() => undefined);
        if (!info?.isFile()) continue;
        files.set(root.path, {
          path: root.path,
          kind: root.kind,
          signature: signatureOf(absolute, root.kind === "sqlite"),
          mode: info.mode & 0o777,
        });
        continue;
      }
      for (const path of await walk(absolute)) {
        const relative = posix.join(root.path, path);
        if (root.only && !root.only(relative)) continue;
        const info = await stat(join(absolute, path)).catch(() => undefined);
        if (!info?.isFile()) continue;
        files.set(relative, {
          path: relative,
          kind: "file",
          signature: `${info.mtimeMs}:${info.size}`,
          mode: info.mode & 0o777,
        });
      }
    }
    return files;
  }

  /** The mirrored root of a stored path, or undefined for a path this disk must not write. */
  private safeRoot(path: string): MirroredPath | undefined {
    const segments = path.split("/");
    if (segments.some((segment) => segment === "" || segment === "." || segment === "..")) {
      return undefined;
    }
    if (!resolve(this.dataDir, ...segments).startsWith(`${this.dataDir}${sep}`)) return undefined;
    return this.paths.find((root) =>
      root.kind === "dir"
        ? path.startsWith(`${root.path}/`) && (!root.only || root.only(path))
        : path === root.path,
    );
  }

  private absolute(path: string): string {
    return join(this.dataDir, ...path.split("/"));
  }

  /** This disk's id: `state-mirror.json` keeps it, made on the first start that needs it. */
  private diskId(): string {
    const path = join(this.dataDir, MARKER_FILE);
    try {
      const value = JSON.parse(readFileSync(path, "utf8")) as { disk?: unknown };
      if (typeof value.disk === "string" && value.disk) return value.disk;
    } catch {
      // A new disk, or a marker this version does not read: a new id.
    }
    const disk = randomUUID();
    // A new disk may not have the data directory yet.
    mkdirSync(this.dataDir, { recursive: true, mode: 0o700 });
    writeFileAtomic(path, `${JSON.stringify({ disk })}\n`, { durable: true });
    return disk;
  }
}

/** Uploads chunks the store lacks in requests of up to `UPLOAD_BATCH_BYTES`. */
class ChunkUploader {
  private batch = new Map<string, Uint8Array>();
  private bytes = 0;

  constructor(
    private readonly database: RemoteSqliteDatabase,
    private readonly known: Set<string>,
  ) {}

  async add(hash: string, chunk: Uint8Array): Promise<void> {
    if (this.known.has(hash) || this.batch.has(hash)) return;
    if (this.bytes + chunk.length > UPLOAD_BATCH_BYTES) await this.flush();
    this.batch.set(hash, chunk);
    this.bytes += chunk.length;
  }

  async flush(): Promise<void> {
    if (this.batch.size === 0) return;
    const sending = this.batch;
    this.batch = new Map();
    this.bytes = 0;
    await this.database.transaction(async (transaction) => {
      for (const [hash, data] of sending) {
        await transaction.run(
          "INSERT OR IGNORE INTO mirror_chunks (hash, data) VALUES (?, ?)",
          hash,
          data,
        );
      }
    });
    for (const hash of sending.keys()) this.known.add(hash);
  }
}

/**
 * The mirror for `OPPI_STATE_STORE_URL`, restored, or undefined when the server keeps its state on
 * local disk. Runs before anything opens the files it restores. A store it cannot read rejects:
 * starting on this disk's state would later overwrite the stored one.
 */
export async function openStateMirror(
  dataDir = DEFAULT_DATA_DIR,
): Promise<StateMirror | undefined> {
  const client = stateStoreClient();
  if (!client) return undefined;
  const mirror = new StateMirror(dataDir, client);
  log.info("state_mirror.opened", { outcome: await mirror.restore() });
  activeMirror = mirror;
  return mirror;
}

/**
 * Fetch lazy mirrored file `path` (relative to `dataDir`, with `/`) from the state store when it
 * is missing on disk. False without a mirror for `dataDir`, or when the store does not hold it.
 */
export async function restoreMirroredFile(dataDir: string, path: string): Promise<boolean> {
  const mirror = activeMirror;
  if (!mirror || mirror.dataDir !== resolve(dataDir)) return false;
  return mirror.restoreLazy(path).catch((error: unknown) => {
    log.warn("state_mirror.lazy_restore_failed", { path, error: safeErrorMessage(error) });
    return false;
  });
}

/** Relative paths of the regular files under `directory`; symbolic links are not followed. */
async function walk(directory: string, prefix = ""): Promise<string[]> {
  const entries = await readdir(join(directory, prefix), { withFileTypes: true }).catch(
    (error: unknown) => {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") return [];
      throw error;
    },
  );
  const files: string[] = [];
  for (const entry of entries) {
    const path = prefix ? `${prefix}/${entry.name}` : entry.name;
    if (entry.isDirectory()) files.push(...(await walk(directory, path)));
    else if (entry.isFile()) files.push(path);
  }
  return files;
}

function signatureOf(absolute: string, sqlite: boolean): string {
  const part = (path: string): string => {
    try {
      const info = statSync(path);
      return `${info.mtimeMs}:${info.size}`;
    } catch {
      return "-";
    }
  };
  return sqlite ? `${part(absolute)}|${part(`${absolute}-wal`)}` : part(absolute);
}

function hashOf(chunk: Uint8Array): string {
  return createHash("sha256").update(chunk).digest("hex");
}

/**
 * Reads `path` in `CHUNK_BYTES` pieces, handing each to `onChunk` before reading the next; an
 * empty file is one empty chunk.
 */
async function readChunks(
  path: string,
  onChunk: (hash: string, chunk: Buffer) => Promise<void>,
): Promise<{ size: number; chunks: string[] }> {
  const handle = await open(path, "r");
  try {
    const chunks: string[] = [];
    let size = 0;
    for (;;) {
      const buffer = Buffer.allocUnsafe(CHUNK_BYTES);
      let filled = 0;
      while (filled < CHUNK_BYTES) {
        const { bytesRead } = await handle.read(
          buffer,
          filled,
          CHUNK_BYTES - filled,
          size + filled,
        );
        if (bytesRead === 0) break;
        filled += bytesRead;
      }
      if (filled === 0 && chunks.length > 0) break;
      const chunk = buffer.subarray(0, filled);
      const hash = hashOf(chunk);
      chunks.push(hash);
      size += filled;
      await onChunk(hash, chunk);
      if (filled < CHUNK_BYTES) break;
    }
    return { size, chunks };
  } finally {
    await handle.close();
  }
}

async function sameChunksOnDisk(absolute: string, chunks: readonly string[]): Promise<boolean> {
  try {
    return sameHashes((await readChunks(absolute, async () => {})).chunks, chunks);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return false;
    throw error;
  }
}

function sameHashes(a: readonly string[], b: readonly string[]): boolean {
  return a.length === b.length && a.every((hash, index) => hash === b[index]);
}

function removeLocal(absolute: string, kind: "file" | "sqlite"): void {
  rmSync(absolute, { force: true });
  if (kind === "sqlite") {
    for (const suffix of ["-wal", "-shm", "-journal"])
      rmSync(`${absolute}${suffix}`, { force: true });
  }
}
