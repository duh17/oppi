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
import { mkdtempSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, afterEach, beforeEach } from "vitest";

/** Made outside any test: removed when the file ends. */
const fileDirs: string[] = [];
/** Made during the running test: removed when it ends. */
const testDirs: string[] = [];
let inTest = false;

const remove = (dirs: string[]): Promise<unknown> =>
  Promise.all(
    dirs
      .splice(0)
      .map((dir) => rm(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 })),
  );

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
