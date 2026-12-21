import { describe, expect, test } from "bun:test";
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  analyzeWeightFreshness,
  generateTestHealthReport,
  parseLogMetrics,
  percentile,
  rankFlakyAndRedTests,
} from "./test-health-audit";

describe("test-health-audit", () => {
  test("computes nearest-rank percentiles", () => {
    expect(percentile([], 50)).toBeUndefined();
    expect(percentile([10, 20, 30, 40, 50], 50)).toBe(30);
    expect(percentile([10, 20, 30, 40, 50, 60, 70, 80, 90, 100], 90)).toBe(90);
  });

  test("parses lane timings, shard skew, OppiRAM cache evictions, and slow tests from logs", () => {
    const now = Date.parse("2026-12-10T00:00:00Z");
    const logText = [
      "[pre-push] [build-root] low on space: 6.0 GiB free on /Volumes/OppiRAM, under 15.0 GiB",
      "[pre-push] [build-root] removed /Volumes/OppiRAM/xcode-cache/Xcode-27.1.app/cas (shared compile cache; the next build starts cold)",
      "[pre-push] [build-root] removed /Volumes/OppiRAM/xcode-cache/Xcode-27.1.app/modulecache (shared compile cache; the next build starts cold)",
      "[pre-push] Build (no simulator slot): 95s after checkout lock wait 0s + xcode-build slot wait 0s",
      "[pre-push] [unit-shards] shard 1/4: PASS exit=0 tests=2500 200s output=/tmp/s1",
      "[pre-push] [unit-shards] shard 2/4: PASS exit=0 tests=2600 320s output=/tmp/s2",
      "[pre-push] [unit-shards] shard 3/4: PASS exit=0 tests=2500 220s output=/tmp/s3",
      "[pre-push] [unit-shards] shard 4/4: PASS exit=0 tests=2500 260s output=/tmp/s4",
      "[pre-push] [unit-shards] budget unit-full: wall 321s of 295s",
      "[pre-push] [server-bun] budget server-bun: wall 110s of 240s",
      "[server-bun]   \x1b[32m✓\x1b[39m tests/slow-suite.test.ts \x1b[2m(12 tests)\x1b[22m \x1b[33m18500ms\x1b[39m",
      "[server-bun]       \x1b[33m✓\x1b[39m waits too long 6400ms",
    ].join("\n");

    const metrics = parseLogMetrics(
      [{ name: "b20261209120000-1-gate1.log", atMs: now - 12 * 3_600_000, text: logText }],
      now,
      30,
    );

    expect(metrics.scannedLogs).toBe(1);
    expect(metrics.cacheEvictionLogs7d).toBe(1);
    expect(metrics.cachePartsEvicted7d).toBe(2);
    expect(metrics.lowSpaceEvents7d).toBe(1);
    expect(metrics.laneWallSeconds7d.get("unit-full")).toEqual([321]);
    expect(metrics.laneWallSeconds7d.get("server-bun")).toEqual([110]);
    expect(metrics.laneWallSeconds7d.get("apple-build")).toEqual([95]);
    expect(metrics.shardRuns7d).toHaveLength(1);
    expect(metrics.shardRuns7d[0]?.spreadSeconds).toBe(120);
    expect(metrics.shardRuns7d[0]?.skewRatio).toBeCloseTo(320 / 250, 4);
    expect(metrics.serverFileMs.get("tests/slow-suite.test.ts")).toEqual([18500]);
    expect(metrics.slowCases.get("waits too long")?.maxSeconds).toBeCloseTo(6.4, 2);
  });

  test("identifies missing and stale sharding weight types", () => {
    const freshness = analyzeWeightFreshness(
      [
        { name: "KnownTests", display: "KnownTests", tests: 5 },
        { name: "NewMissingTests", display: "NewMissingTests", tests: 12 },
      ],
      { KnownTests: 3.5, DeletedOldTests: 4.2 },
    );
    expect(freshness.discoveredTypes).toBe(2);
    expect(freshness.coveragePct).toBe(50);
    expect(freshness.missing.map((t) => t.name)).toEqual(["NewMissingTests"]);
    expect(freshness.stale).toEqual([{ name: "DeletedOldTests", seconds: 4.2 }]);
  });

  test("ranks flaky and red-lane tests within the requested time window", () => {
    const now = Date.parse("2026-12-10T00:00:00Z");
    const flakes = [
      { id: "A", lane: "unit-full", profile: "iphone", head: "h1", at: "2026-12-09T00:00:00Z", outcome: "flaky" as const },
      { id: "A", lane: "unit-full", profile: "iphone", head: "h2", at: "2026-12-08T00:00:00Z", outcome: "flaky" as const },
      { id: "Old", lane: "unit-full", profile: "iphone", head: "h0", at: "2026-11-01T00:00:00Z", outcome: "flaky" as const },
    ];
    const redLanes = [
      {
        at: "2026-12-09T01:00:00Z",
        batch: "b1",
        branches: [],
        head: "h1",
        lane: "unit-full",
        profile: "iphone",
        exit: 1,
        seconds: 100,
        tests: ["A", "B"],
        cause_guess: "test-failure" as const,
        cause_evidence: "A",
        cause_confirmed: null,
      },
    ];
    const ranked7d = rankFlakyAndRedTests(flakes, redLanes, now - 7 * 86_400_000, 10);
    expect(ranked7d.map((r) => [r.id, r.total, r.flakes, r.redLanes, r.distinctHeads])).toEqual([
      ["A", 3, 2, 1, 2],
      ["B", 1, 0, 1, 1],
    ]);
  });

  test("renders all 4 sections cleanly when optional .git/oppi artifacts are absent", () => {
    const tempRoot = mkdtempSync(join(tmpdir(), "oppi-health-audit-"));
    try {
      mkdirSync(join(tempRoot, "clients", "apple", "OppiTests"), { recursive: true });
      mkdirSync(join(tempRoot, "clients", "apple", "scripts"), { recursive: true });
      writeFileSync(
        join(tempRoot, "clients", "apple", "OppiTests", "SampleTests.swift"),
        "struct SampleTests {\n  @Test func works() {}\n}\n",
      );
      writeFileSync(
        join(tempRoot, "clients", "apple", "scripts", "unit-shard-seconds.json"),
        JSON.stringify({ SampleTests: 12.5 }),
      );
      const report = generateTestHealthReport({
        repoRoot: tempRoot,
        oppiPath: join(tempRoot, "absent-oppi-dir"),
        now: new Date("2026-12-10T00:00:00Z"),
      });
      expect(report).toContain("## 1. Land-Queue & Lane Latency");
      expect(report).toContain("## 2. Sharding Weight Freshness");
      expect(report).toContain("## 3. Top 10 Flaky / Red-Lane Tests");
      expect(report).toContain("## 4. Slowest-Test Alerts");
      expect(report).toContain("Missing optional artifacts:");
      expect(report).toContain("`SampleTests` | 12.50s");
    } finally {
      rmSync(tempRoot, { recursive: true, force: true });
    }
  });

  test("judges the weights a gate recorded under the git common dir over the checked-in seed", () => {
    const tempRoot = mkdtempSync(join(tmpdir(), "oppi-health-audit-"));
    try {
      mkdirSync(join(tempRoot, "clients", "apple", "OppiTests"), { recursive: true });
      mkdirSync(join(tempRoot, "clients", "apple", "scripts"), { recursive: true });
      mkdirSync(join(tempRoot, "oppi"));
      writeFileSync(
        join(tempRoot, "clients", "apple", "OppiTests", "SampleTests.swift"),
        "struct SampleTests {\n  @Test func works() {}\n}\nstruct NewTests {\n  @Test func works() {}\n}\n",
      );
      writeFileSync(join(tempRoot, "clients", "apple", "scripts", "unit-shard-seconds.json"), JSON.stringify({ SampleTests: 12.5 }));
      writeFileSync(join(tempRoot, "oppi", "unit-shard-seconds.json"), JSON.stringify({ SampleTests: 3, NewTests: 1 }));
      const report = generateTestHealthReport({ repoRoot: tempRoot, oppiPath: join(tempRoot, "oppi"), now: new Date("2026-12-10T00:00:00Z") });
      expect(report).toContain(`**Weights read**: \`${join(tempRoot, "oppi", "unit-shard-seconds.json")}\``);
      expect(report).toContain("**Missing types** (in `OppiTests`, absent from weights — default 0.05s/test): **0**");
    } finally {
      rmSync(tempRoot, { recursive: true, force: true });
    }
  });
});
