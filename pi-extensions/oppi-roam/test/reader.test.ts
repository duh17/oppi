import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { after, before, it } from "node:test";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/pi-roam/v1";
import { ask, openReader } from "../archived/reader.ts";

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
