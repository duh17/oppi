/**
 * Temp directories that a test file removes as it goes.
 *
 * Each file's TMPDIR is private and checked for leftovers (vitest.temp-guard.ts), so a
 * directory made with a bare `mkdtempSync(join(tmpdir(), ...))` fails its file unless the
 * test removes it. `makeTempDir` removes a directory made during a test (its `beforeEach`
 * included) when that test ends, and one made outside any test (`beforeAll`, module scope)
 * when the file ends. Its hooks register at import, before the importing file's own, so its
 * `afterEach` and `afterAll` run after the file's: servers and children the file stops there
 * are gone before removal. Removing each test's directories when it ends keeps one hook from
 * removing a whole file's: the durable files' thousands of store and git files took longer
 * than vitest's 10 s hook limit on a busy disk. Removal is asynchronous and concurrent: a
 * synchronous `rmSync` with retries blocked the event loop.
 */
import { existsSync, mkdtempSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, afterEach, beforeEach } from "vitest";

/** Made outside any test: removed when the file ends. */
const fileDirs: string[] = [];
/** Made during the running test: removed when it ends. */
const testDirs: string[] = [];
let inTest = false;

const REMOVAL_ATTEMPTS = 5;
const REMOVAL_RETRY_DELAY_MS = 50;

/**
 * Remove `dir` and everything under it, verifying that it is really gone.
 *
 * A test's stores outlive the test that made them: their open handles go on writing lock and
 * temporary files, and a SQLite connection re-creates its database files, while the directory
 * is removed. Bun's `rm` stops at the first entry that is gone before it reaches it and, with
 * `force`, resolves as if the tree were removed, so what survived stood until the file's temp
 * guard named it. The removal is the owner's to finish, so it retries; a tree that outlives
 * every attempt is left where it is for the guard to report, never quietly forgotten.
 */
export async function removeTempDir(dir: string): Promise<void> {
  for (let attempt = 1; attempt <= REMOVAL_ATTEMPTS; attempt += 1) {
    await rm(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
    if (!existsSync(dir)) return;
    if (attempt < REMOVAL_ATTEMPTS)
      await new Promise((resolve) => setTimeout(resolve, REMOVAL_RETRY_DELAY_MS));
  }
}

const remove = (dirs: string[]): Promise<unknown> =>
  Promise.all(dirs.splice(0).map((dir) => removeTempDir(dir)));

beforeEach(() => {
  inTest = true;
});

afterEach(async () => {
  inTest = false;
  await remove(testDirs);
});

afterAll(async () => {
  await remove(fileDirs);
});

/** `mkdtempSync(join(tmpdir(), prefix))`, removed when the test (or, outside one, the file) ends. */
export function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  (inTest ? testDirs : fileDirs).push(dir);
  return dir;
}
