import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { chmodSync, copyFileSync, mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context, withAbortSignal } from "@earendil-works/pi-roam/v1";
import { ask, CantRead, openReader } from "../archived/reader.ts";

const HANGS = "00000000-0000-4000-8000-000000000001";
let dir: string;
before(() => {
  dir = mkdtempSync(join(tmpdir(), "oppi-reader-test-"));
  mkdirSync(join(dir, "server"));
  mkdirSync(join(dir, "workers", HANGS), { recursive: true });
  const db = new DatabaseSync(join(dir, "server", "store.sqlite"));
  db.exec(`CREATE TABLE "pi.sessions.store:pi.sessions.agents" (agentThing, session, main, lastMessageAt);
    CREATE TABLE "pi.sessions.store:pi.sessions.settings" (agentThing, conversation, name);
    CREATE TABLE "pi.sessions.store:pi.sessions.conversations" (agentThing, conversation, lastActivityAt);
    INSERT INTO "pi.sessions.store:pi.sessions.agents" VALUES ('a', 'one', '1', 11), ('b', 'two', '1', 22), ('c', 'three', '1', 33)`);
  db.close();
  // Opening a pipe nobody writes to waits for ever, as deep in the system as a slow read of SQLite's.
  execFileSync("mkfifo", [join(dir, "workers", HANGS, "store.sqlite")]);
});
after(() => rmSync(dir, { recursive: true, force: true }));

const crew = async (session: string) => (await ask("crew", { session }, context))?.at;
const hangs = () => ask("output", { session: HANGS, conversation: "1", call: "x" }, context);
const children = () => spawnSync("pgrep", ["-P", String(process.pid)], { encoding: "utf8" }).stdout.split("\n").filter(Boolean);
const ended = async () => {
  for (const end = Date.now() + 10_000; children().length > 0; await new Promise((resolve) => setTimeout(resolve, 40))) assert.ok(Date.now() < end, "a process is left");
};

it("kills a read that takes too long, fails that one alone, and gives each other question its own answer", async () => {
  const close = openReader(dir, 3_000);
  try {
    const answers = await Promise.allSettled([crew("one"), hangs(), crew("two"), hangs(), crew("three"), crew("none")]);
    assert.deepEqual(answers.map((each) => (each.status === "fulfilled" ? each.value : "failed")), [11, "failed", 22, "failed", 33, undefined]);
    // The one it starts again after is ended by somebody else, between two questions and with an error before.
    await assert.rejects(ask("page", { session: "../x", conversation: "1", before: 1, limit: 1, bytes: 1 }, context));
    for (const pid of children()) process.kill(Number(pid), "SIGKILL");
    // Until Node has noticed, too.
    await new Promise((resolve) => setTimeout(resolve, 1_000));
    assert.deepEqual(await Promise.all([crew("three"), crew("one"), crew("two")]), [33, 11, 22]);
  } finally {
    close();
  }
  await ended();
});

it("ends in the middle of a read when the plugin does", async () => {
  const close = openReader(dir, 60_000);
  const [hung, waits] = [hangs(), crew("one")];
  const both = Promise.allSettled([hung, waits]);
  while (children().length === 0) await new Promise((resolve) => setTimeout(resolve, 20));
  close();
  assert.deepEqual((await both).map(({ status }) => status), ["rejected", "rejected"]);
  await ended();
});

const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
let chats = 0;
/** A chat's file as Pi Roam has it open, its one entry in its log, and where a second one goes that a test brings into a state. */
const chat = () => {
  const [open, closing] = [0, 1].map(() => `00000000-0000-4000-9000-${String((chats += 1)).padStart(12, "0")}`) as [string, string];
  const file = (session: string) => join(dir, "workers", session, "store.sqlite");
  for (const session of [open, closing]) mkdirSync(join(dir, "workers", session));
  const db = new DatabaseSync(file(open));
  db.exec(`PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0;
    CREATE TABLE "pi.harness.durable:entries" (id, conversation_id, record); CREATE TABLE "pi.harness.durable:conversations" (id, record);
    INSERT INTO "pi.harness.durable:conversations" VALUES (1, '{}'); INSERT INTO "pi.harness.durable:entries" VALUES (1, 1, '{"id":1,"kind":"said"}')`);
  const page = (session: string, own = context) => ask("page", { session, conversation: "1", before: 9, limit: 9, bytes: 999 }, own).then(({ entries }) => entries.map(({ id }) => id));
  return { db, from: file(open), to: file(closing), page: (own = context) => page(closing, own), pageOfOpen: () => page(open) };
};
/**
 * The states a file goes through as SQLite closes it, each as `enter` makes it, and how each ends: the `-shm` goes first,
 * and the rest once every read that still saw it is over.
 */
const MOMENTS: { what: string; enter(at: ReturnType<typeof chat>): () => void | Promise<void> }[] = [
  {
    what: "its -shm is gone, its -wal not yet",
    enter: ({ db, from, to }) => {
      db.exec("PRAGMA wal_checkpoint(FULL)");
      for (const end of ["", "-wal"]) copyFileSync(`${from}${end}`, `${to}${end}`);
      return () => rmSync(`${to}-wal`);
    },
  },
  {
    // A look finds this -shm and no open does, as when it goes between the two.
    what: "its -shm goes after the look",
    enter: ({ db, from, to }) => {
      db.exec("PRAGMA wal_checkpoint(FULL)");
      for (const end of ["", "-wal"]) copyFileSync(`${from}${end}`, `${to}${end}`);
      writeFileSync(`${to}-shm`, "");
      chmodSync(`${to}-shm`, 0);
      return async () => {
        rmSync(`${to}-shm`);
        await wait(300);
        rmSync(`${to}-wal`);
      };
    },
  },
  {
    what: "its log still goes into it, under a lock",
    enter: ({ db, from, to }) => {
      db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
      copyFileSync(from, to);
      const closes = new DatabaseSync(to);
      closes.exec("PRAGMA locking_mode = EXCLUSIVE; BEGIN EXCLUSIVE");
      writeFileSync(`${to}-shm`, "");
      return async () => {
        // As SQLite does it: the lock goes last.
        rmSync(`${to}-shm`);
        await wait(300);
        closes.exec("COMMIT");
        closes.close();
      };
    },
  },
];
for (const { what, enter } of MOMENTS)
  it(`reads a file that is just being closed: ${what}`, async () => {
    const close = openReader(dir);
    const at = chat();
    try {
      const leave = enter(at);
      const read = at.page().catch((error: Error) => error);
      await wait(400);
      await leave();
      assert.deepEqual(await read, [1]);
      assert.deepEqual(readdirSync(join(at.to, "..")), ["store.sqlite"]);
      // Beside it, one that is open is read with its log.
      assert.deepEqual(await at.pageOfOpen(), [1]);
    } finally {
      at.db.close();
      close();
    }
  });

it("reads the file of a worker that was ended with it open, log and all, and leaves it so", async () => {
  const close = openReader(dir);
  const at = chat();
  try {
    for (const end of ["", "-wal", "-shm"]) copyFileSync(`${at.from}${end}`, `${at.to}${end}`);
    assert.deepEqual(await at.page(), [1]);
    assert.deepEqual(readdirSync(join(at.to, "..")), ["store.sqlite", "store.sqlite-shm", "store.sqlite-wal"]);
  } finally {
    at.db.close();
    close();
  }
});

it("answers at once for a file that is missing or of another shape, and in bounds for one that is never closed", async () => {
  const close = openReader(dir);
  const at = chat();
  const took = async (work: () => Promise<unknown>) => {
    const began = performance.now();
    await assert.rejects(work(), CantRead);
    return performance.now() - began;
  };
  try {
    await at.pageOfOpen();
    assert.ok((await took(() => at.page())) < 2_500);
    new DatabaseSync(at.to).close();
    assert.ok((await took(() => at.page())) < 2_500);
    for (const end of ["", "-wal"]) copyFileSync(`${at.from}${end}`, `${at.to}${end}`);
    const long = await took(() => at.page());
    assert.ok(long >= 3_000 && long < 8_000, `${long}`);
    // Nobody waits any more: the next question has its answer without that wait.
    const gone = new AbortController();
    const read = at.page(withAbortSignal(gone.signal, context));
    const next = at.pageOfOpen();
    await wait(200);
    const began = performance.now();
    gone.abort();
    await assert.rejects(read);
    assert.deepEqual(await next, [1]);
    assert.ok(performance.now() - began < 2_500);
    assert.deepEqual(readdirSync(join(at.to, "..")), ["store.sqlite", "store.sqlite-wal"]);
  } finally {
    at.db.close();
    close();
  }
});
