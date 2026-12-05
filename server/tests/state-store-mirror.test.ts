import { randomBytes } from "node:crypto";
import {
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { afterAll, afterEach, expect, it } from "vitest";
import { getSessionAttachment } from "../src/session-attachments.js";
import { RemoteSqliteClient, type WireRequest } from "../src/state-store/remote-sqlite.js";
import { ReferenceStateStore } from "../src/state-store/reference-server.js";
import { StateMirror, openStateMirror } from "../src/state-store/state-mirror.js";
import { makeTempDir } from "./harness/temp-dir.js";

const TOKEN = "test-state-mirror-token";
const stores: ReferenceStateStore[] = [];

/** A store of its own: each holds one `state` database. */
async function newStore(): Promise<string> {
  const store = new ReferenceStateStore({
    directory: makeTempDir("oppi-state-mirror-store-"),
    token: TOKEN,
  });
  stores.push(store);
  return store.listen();
}
afterAll(async () => {
  await Promise.all(stores.map((store) => store.close()));
});
afterEach(() => {
  delete process.env.OPPI_STATE_STORE_URL;
  delete process.env.OPPI_STATE_STORE_TOKEN;
});

interface MirrorOptions {
  sent?: Array<{ request: WireRequest; bytes: number }>;
  /** Drop the answer to the next manifest commit after the store stored it. */
  loseCommit?: { next: boolean };
  owner?: string;
  /** Runs as each request leaves, before the store answers it. */
  beforeFetch?: (request: WireRequest) => void;
}

function mirrorFor(url: string, dataDir: string, options: MirrorOptions = {}): StateMirror {
  const recording: typeof fetch = async (input, init) => {
    const body = String(init?.body);
    const request = JSON.parse(body) as WireRequest;
    options.sent?.push({ request, bytes: body.length });
    options.beforeFetch?.(request);
    const response = await fetch(input, init);
    const manifest = request.statements?.some((statement) =>
      statement.sql.startsWith("INSERT OR REPLACE INTO mirror_files"),
    );
    if (options.loseCommit?.next && manifest) {
      options.loseCommit.next = false;
      await response.body?.cancel();
      throw new TypeError("connection reset");
    }
    return response;
  };
  return new StateMirror(
    dataDir,
    new RemoteSqliteClient({
      url,
      token: TOKEN,
      fetch: recording,
      ...(options.owner ? { owner: options.owner } : {}),
    }),
  );
}

function write(dataDir: string, path: string, content: string | Buffer): void {
  const absolute = join(dataDir, path);
  mkdirSync(join(absolute, ".."), { recursive: true });
  writeFileSync(absolute, content);
}

const read = (dataDir: string, path: string) => readFileSync(join(dataDir, path), "utf8");

/** Empties a data directory, as a container's fresh disk is. */
function wipe(dataDir: string): void {
  for (const name of readdirSync(dataDir)) rmSync(join(dataDir, name), { recursive: true });
}

const chunkUploads = (sent: NonNullable<MirrorOptions["sent"]>) =>
  sent.filter(({ request }) =>
    request.statements?.some((statement) =>
      statement.sql.startsWith("INSERT OR IGNORE INTO mirror_chunks"),
    ),
  );

// One test: each step builds on the store the one before left.
it("brings the mirrored state back to a new disk, keeps a newer disk, and uploads only changed chunks", async () => {
  const url = await newStore();
  const disk = makeTempDir("oppi-state-mirror-disk-");
  // The session database, with rows still in its WAL (the server keeps its connection open).
  const db = new DatabaseSync(join(disk, "session-state.db"));
  db.exec("PRAGMA journal_mode = WAL; CREATE TABLE sessions (id TEXT); ");
  db.prepare("INSERT INTO sessions (id) VALUES (?)").run("s1");
  write(disk, "config.json", '{"authDevices":["phone"]}');
  write(disk, "identity_ed25519", "private key");
  write(disk, "settings/pins.json", '{"pins":["one"]}');
  write(disk, "plugins/training/training.plan.json", '{"plan":1}');
  write(disk, "durable/sessions/s1/meta.json", '{"cwd":"/w"}');
  write(disk, "durable/sessions/s1/session.sqlite", "local store");
  write(disk, "uploads/pending.bin", "not mirrored");
  write(disk, "session-attachments/s1/manifest.json", '{"attachments":[]}');
  const big = randomBytes(3 * 256 * 1024 + 10);
  write(disk, "session-attachments/s1/photo.jpg", big);
  // Larger than one upload request: it goes up in several, never all at once.
  write(disk, "icon-assets/large.bin", randomBytes(9 * 1024 * 1024));

  const firstSent: NonNullable<MirrorOptions["sent"]> = [];
  const first = mirrorFor(url, disk, { sent: firstSent });
  expect(await first.restore()).toBe("empty");
  await first.sync();
  const firstUploads = chunkUploads(firstSent);
  expect(firstUploads.length).toBeGreaterThanOrEqual(3);
  // 4 MiB of chunks per request, as base64 in JSON.
  expect(Math.max(...firstUploads.map(({ bytes }) => bytes))).toBeLessThan(6 * 1024 * 1024);

  // This disk changes: one byte of the attachment, a deleted pin file, a new row. Its restart
  // finds that it wrote the store's copy and keeps itself; the sync sends the changed chunks.
  big[5] ^= 0xff;
  write(disk, "session-attachments/s1/photo.jpg", big);
  rmSync(join(disk, "settings/pins.json"));
  db.prepare("INSERT INTO sessions (id) VALUES (?)").run("s2");
  const sent: NonNullable<MirrorOptions["sent"]> = [];
  const syncing = mirrorFor(url, disk, { sent });
  expect(await syncing.restore()).toBe("current");
  await syncing.sync();
  const uploadedChunks = chunkUploads(sent)
    .flatMap(({ request }) => request.statements ?? [])
    .filter((statement) => statement.sql.startsWith("INSERT OR IGNORE INTO mirror_chunks"));
  // The changed attachment chunk and the session database's changed pages; never the whole file.
  expect(uploadedChunks.length).toBeGreaterThan(0);
  expect(uploadedChunks.length).toBeLessThan(4);
  db.close();

  // A fresh disk gets every mirrored file back, and nothing else; media waits for its first read.
  const fresh = makeTempDir("oppi-state-mirror-fresh-");
  const restoring = mirrorFor(url, fresh);
  expect(await restoring.restore()).toBe("restored");
  expect(read(fresh, "config.json")).toBe('{"authDevices":["phone"]}');
  expect(read(fresh, "identity_ed25519")).toBe("private key");
  expect(existsSync(join(fresh, "settings/pins.json"))).toBe(false);
  expect(read(fresh, "plugins/training/training.plan.json")).toBe('{"plan":1}');
  expect(read(fresh, "durable/sessions/s1/meta.json")).toBe('{"cwd":"/w"}');
  expect(read(fresh, "session-attachments/s1/manifest.json")).toBe('{"attachments":[]}');
  expect(existsSync(join(fresh, "session-attachments/s1/photo.jpg"))).toBe(false);
  expect(existsSync(join(fresh, "durable/sessions/s1/session.sqlite"))).toBe(false);
  expect(existsSync(join(fresh, "uploads"))).toBe(false);
  const restoredDb = new DatabaseSync(join(fresh, "session-state.db"));
  expect(restoredDb.prepare("SELECT id FROM sessions ORDER BY id").all()).toEqual([
    { id: "s1" },
    { id: "s2" },
  ]);
  restoredDb.close();

  // Its syncs keep the media it has not fetched in the store, and a first read fetches it.
  await restoring.sync();
  expect(await restoring.restoreLazy("session-attachments/s1/photo.jpg")).toBe(true);
  expect(readFileSync(join(fresh, "session-attachments/s1/photo.jpg")).equals(big)).toBe(true);
  expect(await restoring.restoreLazy("session-attachments/s1/missing.jpg")).toBe(false);
  // A deleted chat's media leaves the store with its folder.
  rmSync(join(fresh, "session-attachments/s1"), { recursive: true });
  await restoring.sync();
  const third = makeTempDir("oppi-state-mirror-third-");
  const thirdMirror = mirrorFor(url, third);
  expect(await thirdMirror.restore()).toBe("restored");
  expect(await thirdMirror.restoreLazy("session-attachments/s1/photo.jpg")).toBe(false);

  // The first disk is behind now (another disk restored after it): its next start restores.
  write(disk, "workspaces/stale.json", "stale");
  expect(await mirrorFor(url, disk).restore()).toBe("restored");
  expect(existsSync(join(disk, "workspaces/stale.json"))).toBe(false);
  expect(existsSync(join(disk, "session-attachments/s1/photo.jpg"))).toBe(false);
  expect(existsSync(join(disk, "session-attachments/s1/manifest.json"))).toBe(false);
  expect(statSync(join(disk, "durable/sessions/s1/meta.json")).isFile()).toBe(true);

  // A disk the store lost track of (no marker) takes the store's state on a restore.
  wipe(fresh);
  write(fresh, "workspaces/baked.json", "from the image");
  expect(await mirrorFor(url, fresh).restore()).toBe("restored");
  expect(existsSync(join(fresh, "workspaces/baked.json"))).toBe(false);
  expect(read(fresh, "plugins/training/training.plan.json")).toBe('{"plan":1}');
});

it("recovers from a lost commit answer: the next sync stores the newest files and a restart keeps them", async () => {
  const url = await newStore();
  const disk = makeTempDir("oppi-state-mirror-lost-");
  write(disk, "settings/pins.json", "v1");
  const loseCommit = { next: false };
  const mirror = mirrorFor(url, disk, { loseCommit });
  expect(await mirror.restore()).toBe("empty");
  await mirror.sync();

  // The store stores v2, but the answer never arrives.
  write(disk, "settings/pins.json", "v2");
  write(disk, "workspaces/gone-soon.json", "w");
  loseCommit.next = true;
  await expect(mirror.sync()).rejects.toMatchObject({ code: "unreachable" });
  write(disk, "settings/pins.json", "v3");
  rmSync(join(disk, "workspaces/gone-soon.json"));
  await mirror.sync();

  // The same disk restarts: it wrote the store's copy, so it keeps itself.
  expect(await mirrorFor(url, disk).restore()).toBe("current");
  expect(read(disk, "settings/pins.json")).toBe("v3");
  // And a new disk, without even its data directory, gets the newest content, without the file
  // deleted after the lost answer.
  const fresh = join(makeTempDir("oppi-state-mirror-lost-fresh-"), "data");
  expect(await mirrorFor(url, fresh).restore()).toBe("restored");
  expect(read(fresh, "settings/pins.json")).toBe("v3");
  expect(existsSync(join(fresh, "workspaces/gone-soon.json"))).toBe(false);

  // A lost answer just before a hard kill: the restart keeps this disk's newer file.
  const killed = mirrorFor(url, fresh, { loseCommit });
  expect(await killed.restore()).toBe("current");
  write(fresh, "settings/pins.json", "v4");
  loseCommit.next = true;
  await expect(killed.sync()).rejects.toMatchObject({ code: "unreachable" });
  write(fresh, "settings/pins.json", "v5");
  expect(await mirrorFor(url, fresh).restore()).toBe("current");
  expect(read(fresh, "settings/pins.json")).toBe("v5");
});

it("stops for good once another server claims the store", async () => {
  const url = await newStore();
  const a = makeTempDir("oppi-state-mirror-a-");
  write(a, "settings/pins.json", "from a");
  const first = mirrorFor(url, a, { owner: "server-a" });
  await first.restore();
  await first.sync();

  const b = makeTempDir("oppi-state-mirror-b-");
  const second = mirrorFor(url, b, { owner: "server-b" });
  expect(await second.restore()).toBe("restored");
  write(a, "settings/pins.json", "late from a");
  await expect(first.sync()).rejects.toMatchObject({ code: "lease_lost" });
  await expect(first.sync()).rejects.toThrow(/another server/);

  const c = makeTempDir("oppi-state-mirror-c-");
  expect(await mirrorFor(url, c).restore()).toBe("restored");
  expect(read(c, "settings/pins.json")).toBe("from a");
});

it("refuses stored paths outside the data directory and restores no special mode bits", async () => {
  const url = await newStore();
  const disk = makeTempDir("oppi-state-mirror-paths-");
  write(disk, "settings/pins.json", "pins");
  const mirror = mirrorFor(url, disk);
  await mirror.restore();
  await mirror.sync();
  // A store that lists what this server never wrote.
  const state = new RemoteSqliteClient({ url, token: TOKEN }).database("state");
  const row = await state.get<{ chunks: string; size: number }>(
    "SELECT chunks, size FROM mirror_files WHERE path = 'settings/pins.json'",
  );
  await state.run(
    "INSERT INTO mirror_files (path, mode, size, chunks) VALUES (?, ?, ?, ?)",
    "settings/../../escaped.txt",
    0o600,
    row!.size,
    row!.chunks,
  );
  await state.run("UPDATE mirror_files SET mode = ? WHERE path = 'settings/pins.json'", 2559);

  const fresh = makeTempDir("oppi-state-mirror-paths-fresh-");
  expect(await mirrorFor(url, fresh).restore()).toBe("restored");
  expect(existsSync(join(fresh, "..", "escaped.txt"))).toBe(false);
  expect(read(fresh, "settings/pins.json")).toBe("pins");
  expect(statSync(join(fresh, "settings/pins.json")).mode & 0o7777).toBe(0o777);
});

it("downloads chat media outside the mirrored folders and never brings back a deleted chat's folder", async () => {
  const url = await newStore();
  const disk = makeTempDir("oppi-state-mirror-lazy-");
  write(disk, "session-attachments/s1/manifest.json", "{}");
  write(disk, "session-attachments/s1/a.png", randomBytes(300 * 1024));
  write(disk, "session-attachments/s2/manifest.json", "{}");
  write(disk, "session-attachments/s2/b.png", randomBytes(1024));
  const mirror = mirrorFor(url, disk);
  await mirror.restore();
  await mirror.sync();

  const fresh = makeTempDir("oppi-state-mirror-lazy-fresh-");
  let onChunkRead: (() => void) | undefined;
  const restoring = mirrorFor(url, fresh, {
    beforeFetch: (request) => {
      const chunkRead = request.statements?.some((statement) =>
        statement.sql.startsWith("SELECT hash, data FROM mirror_chunks"),
      );
      if (chunkRead) onChunkRead?.();
    },
  });
  expect(await restoring.restore()).toBe("restored");

  // Mid-download, the chat's folder holds only what it held before: a sync finds no partial file.
  let seen: string[] = [];
  onChunkRead = () => {
    seen = readdirSync(join(fresh, "session-attachments/s1"));
  };
  expect(await restoring.restoreLazy("session-attachments/s1/a.png")).toBe(true);
  expect(seen).toEqual(["manifest.json"]);

  // The chat is deleted while its media downloads: its folder stays gone.
  onChunkRead = () => rmSync(join(fresh, "session-attachments/s2"), { recursive: true });
  expect(await restoring.restoreLazy("session-attachments/s2/b.png")).toBe(false);
  expect(existsSync(join(fresh, "session-attachments/s2"))).toBe(false);
  onChunkRead = undefined;

  await restoring.sync();
  const stored = await new RemoteSqliteClient({ url, token: TOKEN })
    .database("state")
    .all<{ path: string }>("SELECT path FROM mirror_files ORDER BY path");
  expect(stored.map((row) => row.path)).toEqual([
    "session-attachments/s1/a.png",
    "session-attachments/s1/manifest.json",
  ]);
});

it("serves chat media on a new disk from the store on its first read", async () => {
  const url = await newStore();
  process.env.OPPI_STATE_STORE_URL = url;
  process.env.OPPI_STATE_STORE_TOKEN = TOKEN;
  const disk = makeTempDir("oppi-state-mirror-media-");
  const image = randomBytes(300 * 1024);
  write(
    disk,
    "session-attachments/s1/manifest.json",
    JSON.stringify({
      version: 1,
      attachments: [
        { id: "att1", kind: "image", mimeType: "image/png", storageKey: "s1/att1.png" },
      ],
    }),
  );
  write(disk, "session-attachments/s1/att1.png", image);
  const mirror = (await openStateMirror(disk))!;
  await mirror.sync();

  const fresh = makeTempDir("oppi-state-mirror-media-fresh-");
  await openStateMirror(fresh);
  expect(existsSync(join(fresh, "session-attachments/s1/att1.png"))).toBe(false);
  const attachment = await getSessionAttachment(fresh, "s1", "att1");
  expect(attachment?.size).toBe(image.length);
  expect(readFileSync(attachment!.path).equals(image)).toBe(true);
});
