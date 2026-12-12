import { describe, expect, test } from "bun:test";
import {
  compareVersions,
  selectAppStoreCandidate,
  type CandidateBuild,
  type CandidateOptions,
} from "./app-store-candidate";

const NOW = new Date("2026-12-12T12:00:00Z");

function build(overrides: Partial<CandidateBuild> = {}): CandidateBuild {
  return {
    id: "build-64",
    buildNumber: "64",
    marketingVersion: "1.3",
    uploadedDate: "2026-12-01T12:00:00Z",
    processingState: "VALID",
    expired: false,
    externalBuildState: "IN_BETA_TESTING",
    crashCount: 0,
    ...overrides,
  };
}

const options: CandidateOptions = { minDays: 3, allowCrashes: false, now: NOW };

function select(builds: CandidateBuild[], liveVersion = "1.2", overrides: Partial<CandidateOptions> = {}) {
  return selectAppStoreCandidate(builds, liveVersion, { ...options, ...overrides });
}

describe("App Store candidate selection", () => {
  test("rejects a build uploaded less than the minimum days ago", () => {
    const selection = select([build({ uploadedDate: "2026-12-11T12:00:00Z" })]);

    expect(selection.winner).toBeNull();
    expect(selection.considered[0].eligible).toBeFalse();
    expect(selection.considered[0].reasons.join("; ")).toContain("needs at least 3");
  });

  test("rejects TestFlight crashes unless --allow-crashes is set", () => {
    const selection = select([build({ crashCount: 2 })]);
    expect(selection.winner).toBeNull();
    expect(selection.considered[0].reasons.join("; ")).toContain("2 TestFlight crash");

    const allowed = select([build({ crashCount: 2 })], "1.2", { allowCrashes: true });
    expect(allowed.winner?.buildNumber).toBe("64");
  });

  test("rejects a build that is not externally approved", () => {
    const selection = select([build({ externalBuildState: "READY_FOR_BETA_SUBMISSION" })]);

    expect(selection.winner).toBeNull();
    expect(selection.considered[0].reasons.join("; ")).toContain("IN_BETA_TESTING");
  });

  test("rejects a marketing version that is not newer than the live version", () => {
    const same = select([build({ marketingVersion: "1.2" })], "1.2");
    const older = select([build({ marketingVersion: "1.1.9" })], "1.2");

    expect(same.winner).toBeNull();
    expect(same.considered[0].reasons.join("; ")).toContain("not newer than live 1.2");
    expect(older.winner).toBeNull();
    expect(older.considered[0].reasons.join("; ")).toContain("not newer than live 1.2");
  });

  test("newest eligible build wins, comparing versions numerically and then build number", () => {
    const selection = select([
      build({ id: "old-version-high-build", buildNumber: "80", marketingVersion: "1.2.2" }),
      build({ id: "new-version-low-build", buildNumber: "70", marketingVersion: "1.10" }),
      build({ id: "newest-build", buildNumber: "71", marketingVersion: "1.10" }),
      build({ id: "too-new", buildNumber: "90", marketingVersion: "1.11", uploadedDate: "2026-12-11T12:00:00Z" }),
    ]);

    expect(selection.winner?.id).toBe("newest-build");
    expect(selection.considered.filter((choice) => choice.eligible).map((choice) => choice.build.id)).toEqual([
      "old-version-high-build",
      "new-version-low-build",
      "newest-build",
    ]);
    expect(compareVersions("1.10", "1.9")).toBeGreaterThan(0);
    expect(compareVersions("1.2", "1.2.0")).toBe(0);
  });
});
