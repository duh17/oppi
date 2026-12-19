import { afterAll, describe, expect, test } from "bun:test";
import * as fs from "fs";
import * as os from "os";
import * as path from "path";
import {
  appTelemetryFromReview,
  compareVersions,
  holdReasons,
  internalSincePublic,
  internalSincePublicLines,
  isQuietWeek,
  scanUploads,
  type CandidateBuild,
} from "./app-store-candidate";

const NOW = new Date("2026-12-14T17:00:00Z"); // Monday 09:00 Pacific

function build(overrides: Partial<CandidateBuild> = {}): CandidateBuild {
  return {
    id: "build-70",
    buildNumber: "70",
    marketingVersion: "1.2.1",
    uploadedDate: "2026-12-11T16:00:00Z", // Friday 08:00 Pacific
    processingState: "VALID",
    expired: false,
    externalBuildState: "IN_BETA_TESTING",
    crashCount: 0,
    feedback: { crashes: 0, screenshots: 0, total: 0 },
    appTelemetry: { commit: "d3d74d73327d", clientEvents: 1000, over: [] },
    uploadTelemetry: "public",
    ...overrides,
  };
}

const holds = (overrides: Partial<CandidateBuild> = {}) => holdReasons(build(overrides), { minDays: 2, now: NOW });

describe("the week's App Store build", () => {
  test("Friday's clean build is ready on Monday", () => {
    expect(holds()).toEqual([]);
  });

  test("a week with nothing newer than the live version is quiet", () => {
    expect(isQuietWeek("1.2", "1.2")).toBe(true);
    expect(isQuietWeek(null, "1.2")).toBe(true);
    expect(isQuietWeek("1.2.1", "1.2")).toBe(false);
    expect(compareVersions("1.10", "1.9")).toBeGreaterThan(0);
  });

  test("crashes, feedback, review state and a short soak each hold it", () => {
    expect(holds({ crashCount: 2 }).join("; ")).toContain("2 TestFlight crash(es)");
    expect(holds({ feedback: { crashes: 0, screenshots: 1, total: 1 } }).join("; ")).toContain("1 TestFlight feedback");
    expect(holds({ feedback: { unavailable: "403" } }).join("; ")).toContain("feedback unreadable");
    expect(holds({ externalBuildState: "WAITING_FOR_BETA_REVIEW" }).join("; ")).toContain("not IN_BETA_TESTING");
    expect(holds({ uploadedDate: "2026-12-14T08:00:00Z" }).join("; ")).toContain("needs at least 2");
  });

  test("an internal-mode build, or a recent one with no upload record, never goes to the App Store", () => {
    expect(holds({ uploadTelemetry: "internal" })[0]).toContain("build 70 was archived with telemetry mode internal");
    expect(holds({ uploadTelemetry: null })[0]).toContain("build 70 has no telemetry record");
    // Builds before the record all used Release's public default.
    expect(holds({ buildNumber: "65", uploadTelemetry: null })).toEqual([]);
  });

  test("the week's build is the newest public-mode upload, past newer internal and unrecorded ones", () => {
    const uploads = ["73", "72", "71", "70", "65"].map((version) => ({ id: `build-${version}`, attributes: { version } }));
    const record = new Map([
      [73, "internal"],
      [71, "internal"],
      [70, "public"],
    ] as const);
    expect(scanUploads(uploads, new Map(record)).week?.id).toBe("build-70");
    expect(scanUploads(uploads, new Map([[70, "internal"]] as const)).week?.id).toBe("build-65");
    expect(scanUploads(uploads.slice(0, 2), new Map([[73, "internal"]] as const)).week).toBeNull();
  });

  test("the internal uploads since the week's build are the internal-mode ones passed over, not unrecorded or older ones", () => {
    const uploads = ["75", "74", "73", "72", "71", "70", "69"].map((version) => ({ attributes: { version } }));
    const record = new Map([
      [75, "internal"],
      [73, "internal"],
      [71, "internal"],
      [70, "public"],
      [69, "internal"],
    ] as const);
    expect(scanUploads(uploads, new Map(record)).internal).toEqual([75, 73, 71]);
    expect(scanUploads(uploads.slice(5), new Map(record)).internal).toEqual([]);
    // No public build at all: every internal upload counts.
    expect(scanUploads(uploads.slice(0, 2), new Map([[75, "internal"], [74, "internal"]] as const))).toEqual({
      week: null,
      internal: [75, 74],
    });
  });
  test("no app telemetry from the build is never a pass", () => {
    expect(holds({ appTelemetry: { commit: "abc", clientEvents: 0, over: [] } }).join("; ")).toContain(
      "no data is not a pass",
    );
    expect(holds({ appTelemetry: { unavailable: "no testflight/70 tag names its source commit" } }).join("; ")).toContain(
      "no testflight/70 tag",
    );
  });

  test("an app SLO over on the build holds it; a server SLO over does not", () => {
    const review = {
      summary: { devices: { iPhone: 900 } },
      metrics: {
        "app.timeline_apply.duration_ms": { devices: [{ device: "iPhone", status: "over" }] },
        "app.cache_load.duration_ms": { devices: [{ device: "iPhone", status: "pass" }] },
        "server.dictation_finalize.stt_ms": { devices: [{ device: "server", status: "over" }] },
      },
    };
    const telemetry = appTelemetryFromReview("d3d74d73327d", review);
    expect(telemetry).toEqual({ commit: "d3d74d73327d", clientEvents: 900, over: ["app.timeline_apply.duration_ms"] });
    expect(holds({ appTelemetry: telemetry })).toEqual(["app SLO over on this build: app.timeline_apply.duration_ms"]);
  });
});

describe("internal builds waiting since the last public build", () => {
  const notesDir = fs.mkdtempSync(path.join(os.tmpdir(), "app-store-candidate-"));
  afterAll(() => fs.rmSync(notesDir, { recursive: true, force: true }));
  fs.writeFileSync(path.join(notesDir, "testflight-build-71-what-to-test.md"), "Dictation keeps up.\n- Faster mic.\n");
  fs.writeFileSync(path.join(notesDir, "testflight-build-75-what-to-test.md"), "Chats scroll to the end.\n");

  test("none since the last public build: no line, an empty JSON entry", () => {
    const pending = internalSincePublic([], notesDir);
    expect(pending).toEqual({ count: 0, summaries: [] });
    expect(internalSincePublicLines(pending)).toEqual([]);
  });

  test("one: says it waits for its own OK and shows its What to Test", () => {
    const pending = internalSincePublic([71], notesDir);
    expect(pending).toEqual({ count: 1, summaries: [{ build: 71, whatToTest: "Dictation keeps up.\n- Faster mic." }] });
    expect(internalSincePublicLines(pending)).toEqual([
      "1 internal build landed since the last public build; it waits for an explicit per-build OK before it goes public.",
      "What to Test, oldest first:",
      "- Dictation keeps up.",
      "  - Faster mic.",
    ]);
  });

  test("three, oldest first, with a missing summary said plainly and no build numbers in the text", () => {
    const pending = internalSincePublic([75, 73, 71], notesDir);
    expect(JSON.parse(JSON.stringify(pending))).toEqual({
      count: 3,
      summaries: [
        { build: 71, whatToTest: "Dictation keeps up.\n- Faster mic." },
        { build: 73, whatToTest: null },
        { build: 75, whatToTest: "Chats scroll to the end." },
      ],
    });
    const lines = internalSincePublicLines(pending);
    expect(lines).toEqual([
      "3 internal builds landed since the last public build; each waits for an explicit per-build OK before it goes public.",
      "What to Test, oldest first:",
      "- Dictation keeps up.",
      "  - Faster mic.",
      "- (no What to Test summary on file)",
      "- Chats scroll to the end.",
    ]);
    expect(lines.join("\n")).not.toMatch(/7[135]/);
  });
});
