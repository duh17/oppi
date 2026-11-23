/**
 * Temp directories that a test file removes when it finishes.
 *
 * Each file's TMPDIR is private and checked for leftovers (vitest.temp-guard.ts), so a
 * directory made with a bare `mkdtempSync(join(tmpdir(), ...))` fails its file unless the
 * test removes it. `makeTempDir` removes every directory it made in an `afterAll`. That hook
 * registers at import, before the importing file's own hooks, so it runs after them: servers
 * and children the file stops in its own `afterEach`/`afterAll` are gone before removal.
 * Removal is asynchronous and concurrent: a synchronous `rmSync` with retries blocked the
 * event loop and ran past vitest's 10 s hook limit under commit-hook load.
 */
import { mkdtempSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll } from "vitest";

const created: string[] = [];

afterAll(async () => {
  await Promise.all(
    created
      .splice(0)
      .map((dir) => rm(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 })),
  );
});

/** `mkdtempSync(join(tmpdir(), prefix))`, removed when the test file finishes. */
export function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  created.push(dir);
  return dir;
}
