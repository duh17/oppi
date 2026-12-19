import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  appendUploadRecord,
  publicUseRefusal,
  publicUseRefusalFor,
  recordedTelemetry,
  uploadRecordFile,
} from "./upload-record";

const at = "2026-12-20T03:00:00Z";

function repoWithWorktree(): { root: string; main: string; worktree: string } {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "upload-record-")));
  const main = join(root, "main");
  const worktree = join(root, "wt");
  const git = (...args: string[]) => {
    const r = spawnSync("git", args, { encoding: "utf8" });
    if (r.status !== 0) throw new Error(r.stderr);
  };
  git("init", "-q", main);
  git("-C", main, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init");
  git("-C", main, "worktree", "add", "-q", "--detach", worktree);
  return { root, main, worktree };
}

describe("upload telemetry record", () => {
  test("a worktree's upload lands in the main checkout's .internal/, where every checkout reads it", () => {
    const { root, main, worktree } = repoWithWorktree();
    try {
      const file = uploadRecordFile(worktree);
      expect(file).toBe(join(main, ".internal/release-notes/testflight-uploads.jsonl"));
      appendUploadRecord(file, { build: 66, version: "1.2.2", telemetry: "internal", commit: "abc", at });
      expect(publicUseRefusalFor(main, "66")).toContain("build 66 was archived with telemetry mode internal");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("the latest record of a build wins, and other builds keep theirs", () => {
    const { root, main } = repoWithWorktree();
    try {
      const file = uploadRecordFile(main);
      appendUploadRecord(file, { build: 66, version: "1.2.2", telemetry: "internal", commit: null, at });
      appendUploadRecord(file, { build: 67, version: "1.2.2", telemetry: "public", commit: "abc", at });
      expect(recordedTelemetry(file, 66)).toBe("internal");
      expect(recordedTelemetry(file, 67)).toBe("public");
      expect(recordedTelemetry(file, 68)).toBeNull();
      expect(publicUseRefusalFor(main, "67")).toBeNull();
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("refuses internal builds and unrecorded recent ones; older builds were all public", () => {
    expect(publicUseRefusal(70, "internal")).toContain("re-archive its commit with --telemetry-mode public");
    expect(publicUseRefusal(66, null)).toContain("no telemetry record");
    expect(publicUseRefusal(70, "public")).toBeNull();
    expect(publicUseRefusal(65, null)).toBeNull();
  });
});
