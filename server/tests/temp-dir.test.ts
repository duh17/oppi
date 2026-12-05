import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { removeTempDir } from "./harness/temp-dir.js";

describe("removeTempDir", () => {
  it("removes a directory whose entries vanish while it is being removed", async () => {
    // What a task's teardown does: a store's lock and temporary files go as it writes, and its
    // SQLite connection re-creates database files, while the directory is removed. Bun's `rm`
    // stops at an entry that is gone before it reaches it and, with `force`, reports success:
    // the whole tree survived until the file's temp guard named it.
    const dir = mkdtempSync(join(tmpdir(), "oppi-temp-dir-race-"));
    const files = Array.from({ length: 200 }, (_, index) => join(dir, `blob-${index}`));
    for (const file of files) writeFileSync(file, Buffer.alloc(1024));
    let next = 0;
    // Fast, as a store's cleanup is, and only while the first removal walks the directory.
    const stopBy = Date.now() + 25;
    const deleter = setInterval(() => {
      if (Date.now() > stopBy) {
        clearInterval(deleter);
        return;
      }
      const file = files[next];
      next += 1;
      if (file) rmSync(file, { force: true });
    }, 0);
    try {
      await new Promise((resolve) => setTimeout(resolve, 2));
      await removeTempDir(dir);
      expect(existsSync(dir)).toBe(false);
    } finally {
      clearInterval(deleter);
      await removeTempDir(dir);
    }
  });
});
