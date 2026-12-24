import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { nextReleaseSlot, releaseOption } from "./app-store-version";
import { appendUploadRecord, uploadRecordFile } from "./upload-record";

describe("App Store release slot", () => {
  test("a Monday submission releases no earlier than Tuesday 09:00 Pacific", () => {
    expect(nextReleaseSlot(new Date("2026-12-14T17:30:00Z"))).toBe("2026-12-15T17:00:00Z");
  });

  test("after Tuesday 09:00 the slot is the next Tuesday", () => {
    expect(nextReleaseSlot(new Date("2026-12-15T17:00:00Z"))).toBe("2026-12-22T17:00:00Z");
    expect(nextReleaseSlot(new Date("2026-12-16T02:00:00Z"))).toBe("2026-12-22T17:00:00Z");
  });

  test("follows daylight saving time", () => {
    expect(nextReleaseSlot(new Date("2027-03-15T16:00:00Z"))).toBe("2027-03-16T16:00:00Z");
  });
});

describe("when a submitted version goes out", () => {
  const now = new Date("2026-12-24T20:00:00Z");
  const attributes = (options: Record<string, string | true>) => releaseOption(options, now).attributes;

  test("only by hand, right after approval, at a time, or else at the next slot", () => {
    expect(attributes({ apply: true, "release-manually": true })).toEqual({ releaseType: "MANUAL", earliestReleaseDate: null });
    expect(attributes({ "release-after-approval": true })).toEqual({ releaseType: "AFTER_APPROVAL", earliestReleaseDate: null });
    expect(attributes({ "release-at": "2027-01-05T17:00:00Z" })).toEqual({ releaseType: "SCHEDULED", earliestReleaseDate: "2027-01-05T17:00:00Z" });
    expect(attributes({ version: "1.3.0" })).toEqual({ releaseType: "SCHEDULED", earliestReleaseDate: "2026-12-29T17:00:00Z" });
  });

  test("a flag that is unclear never falls back to a release by itself", () => {
    for (const options of [
      { "release-manually": true, "release-after-approval": true },
      { "release-manually": true, "release-at": "2027-01-05T17:00:00Z" },
      { "release-manually": "yes" },
      { "release-at": true },
      { "release-at": "2026-12-01T17:00:00Z" },
    ] as Record<string, string | true>[]) expect(() => releaseOption(options, now)).toThrow();
  });
});

describe("submit", () => {
  test("refuses an internal-mode build before any App Store Connect call", () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "app-store-version-")));
    try {
      const scripts = join(root, "scripts/release/apple");
      mkdirSync(scripts, { recursive: true });
      for (const name of ["app-store-version.ts", "upload-record.ts"]) copyFileSync(join(import.meta.dir, name), join(scripts, name));
      spawnSync("git", ["init", "-q", root]);
      appendUploadRecord(uploadRecordFile(root), {
        build: 70,
        version: "1.2.2",
        telemetry: "internal",
        commit: null,
        at: "2026-12-20T03:00:00Z",
      });
      // A HOME with no App Store Connect key: any build that passed the record would fail on auth instead.
      const env = { PATH: process.env.PATH ?? "", HOME: root };
      const submit = (build: string) =>
        spawnSync("bun", [join(scripts, "app-store-version.ts"), "submit", "--version", "1.2.2", "--build", build], {
          encoding: "utf8",
          env,
        });
      const internal = submit("70");
      expect(internal.status).toBe(1);
      expect(internal.stderr).toContain("Refusing: build 70 was archived with telemetry mode internal");
      const exempt = submit("65");
      expect(exempt.status).toBe(1);
      expect(exempt.stderr).toContain("Missing ASC key ID");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});
