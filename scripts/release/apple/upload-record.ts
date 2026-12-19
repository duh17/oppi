// upload-record.ts — The telemetry mode of every build testflight.ts uploads, and the rule that keeps an
// internal-mode build away from external testers and the App Store.
//
// The record lives in the main checkout's `.internal/` (ignored by git), so no commit, tag or push carries it,
// and every worktree of the repository reads and writes the same file. A `testflight/<N>` tag could not hold it:
// only a clean source gets one, and an annotated tag travels with `git push --follow-tags`.

import * as fs from "fs";
import * as path from "path";
import { spawnSync } from "node:child_process";

export const TELEMETRY_MODES = ["internal", "public"] as const;
export type TelemetryMode = (typeof TELEMETRY_MODES)[number];

/** The first build uploaded with a record; every earlier build was archived with Release's `public` default. */
export const FIRST_RECORDED_BUILD = 66;

export type UploadRecord = { build: number; version: string; telemetry: TelemetryMode; commit: string | null; at: string };

/** `<main checkout>/.internal/release-notes/testflight-uploads.jsonl`, from any worktree of the repository. */
export function uploadRecordFile(repoRoot: string): string {
  const common = spawnSync("git", ["-C", repoRoot, "rev-parse", "--path-format=absolute", "--git-common-dir"], {
    encoding: "utf8",
  });
  if (common.status !== 0) throw new Error(`cannot find the git common dir of ${repoRoot}: ${common.stderr.trim()}`);
  return path.join(path.dirname(common.stdout.trim()), ".internal", "release-notes", "testflight-uploads.jsonl");
}

export function appendUploadRecord(file: string, record: UploadRecord): void {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.appendFileSync(file, `${JSON.stringify(record)}\n`);
}

/** The telemetry mode recorded for every build in `file` (the latest record of a build wins). */
export function recordedTelemetries(file: string): Map<number, TelemetryMode> {
  const modes = new Map<number, TelemetryMode>();
  if (!fs.existsSync(file)) return modes;
  for (const line of fs.readFileSync(file, "utf8").split("\n")) {
    if (!line.trim()) continue;
    const record = JSON.parse(line) as UploadRecord;
    modes.set(record.build, record.telemetry);
  }
  return modes;
}

/** The telemetry mode recorded for `build` (the latest record wins), or null when it has none. */
export function recordedTelemetry(file: string, build: number): TelemetryMode | null {
  return recordedTelemetries(file).get(build) ?? null;
}

/**
 * Why `build` must not go to external testers or the App Store, or null when it may: it was archived in
 * internal telemetry mode, or it is newer than the record and has none (archived elsewhere, or the upload
 * died before recording), so its mode is unknown.
 */
export function publicUseRefusal(build: number, telemetry: TelemetryMode | null): string | null {
  const fix = "re-archive its commit with --telemetry-mode public as a new build and use that build";
  if (telemetry === "internal") return `build ${build} was archived with telemetry mode internal; ${fix}`;
  if (telemetry === null && build >= FIRST_RECORDED_BUILD) {
    return `build ${build} has no telemetry record in this repository's upload record, so its mode is unknown; ${fix}`;
  }
  return null;
}

/** `publicUseRefusal` for a build number as given on a command line, read from the repository's record. */
export function publicUseRefusalFor(repoRoot: string, buildNumber: string): string | null {
  const build = Number(buildNumber);
  if (!Number.isInteger(build) || build < 1) return `invalid build number: ${buildNumber}`;
  return publicUseRefusal(build, recordedTelemetry(uploadRecordFile(repoRoot), build));
}
