#!/usr/bin/env bun
/**
 * Repeatable, read-only test-health scoreboard built from existing local artifacts.
 *
 *   bun scripts/test-health-audit.ts [--days N] [--root <dir>] [--oppi-dir <dir>]
 *
 * Reads (when present; missing optional artifacts never fail the run):
 *   - `<git-common-dir>/oppi/land-queue/history.jsonl`
 *   - `<git-common-dir>/oppi/land-queue/red-lanes.jsonl`
 *   - `<git-common-dir>/oppi/test-flakes.jsonl`
 *   - `<git-common-dir>/oppi/land-queue/logs/*.log` (recent window, capped for <2s speed)
 *   - the unit-shard weights the next gate splits by (`<git-common-dir>/oppi/unit-shard-seconds.json`,
 *     else `clients/apple/scripts/unit-shard-seconds.json`) & `clients/apple/OppiTests/**`
 *   - `dev/testing/lane-budgets.json` & `dev/testing/quarantine.json`
 *
 * Prints a 4-section Markdown scoreboard (land-queue and lane latency with unit-shard skew, shard-weight
 * freshness, top flaky and red-lane tests, slowest tests against lane budgets; a missing log empties
 * its section) and exits 0.
 */
import { spawnSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  loadBudgets,
  oppiDir,
  parseFlakes,
  type Budget,
  type FlakeRow,
  type RedLane,
} from "./gate-report";
import { DEFAULT_SHARDS, LOCAL_WEIGHTS, partition, scanTestTypes, type TestType } from "../clients/apple/scripts/unit-shards";

const ANSI = /\x1b\[[0-9;]*m/g;
const DAY_MS = 86_400_000;
const MAX_LOGS_TO_SCAN = 300;
const IOS_SUITE_ALERT_SECONDS = 10;
const SERVER_FILE_ALERT_MS = 5_000;
const SLOW_CASE_ALERT_SECONDS = 10;
const SLOW_VITEST_CASE_MS = 2_000;

export type HistoryRow = {
  at?: string;
  kind?: string;
  batch?: string;
  gateSeconds?: number;
  gate?: { seconds?: number; status?: string; log?: string };
};

export type ShardRun = {
  log: string;
  atMs: number;
  seconds: number[];
  maxSeconds: number;
  minSeconds: number;
  spreadSeconds: number;
  skewRatio: number;
};

export type LogMetrics = {
  scannedLogs: number;
  laneWallSeconds7d: Map<string, number[]>;
  laneWallSeconds30d: Map<string, number[]>;
  shardRuns7d: ShardRun[];
  shardRuns30d: ShardRun[];
  cacheEvictionLogs7d: number;
  cacheEvictionLogs30d: number;
  cachePartsEvicted7d: number;
  cachePartsEvicted30d: number;
  lowSpaceEvents7d: number;
  lowSpaceEvents30d: number;
  serverFileMs: Map<string, number[]>;
  slowCases: Map<string, { maxSeconds: number; source: string }>;
};

export type WeightFreshness = {
  available: boolean;
  /** The weights file read, relative to the repository when it lives there. */
  source?: string;
  weightsMtimeIso?: string;
  weightsAgeDays?: number;
  discoveredTypes: number;
  discoveredTests: number;
  recordedTypes: number;
  recordedTotalSeconds: number;
  coveragePct: number;
  missing: TestType[];
  stale: Array<{ name: string; seconds: number }>;
  predictedShardTotals: number[];
};

export type FlakyEntry = {
  id: string;
  flakes: number;
  failedReruns: number;
  redLanes: number;
  total: number;
  distinctHeads: number;
  lanes: string[];
  lastSeen: string;
};

export type AuditOptions = {
  repoRoot: string;
  oppiPath?: string;
  now?: Date;
  windowDays?: number;
  maxLogs?: number;
};

// ── Pure helpers ────────────────────────────────────────────────────────────

export function percentile(values: readonly number[], p: number): number | undefined {
  if (values.length === 0) return undefined;
  const sorted = [...values].sort((a, b) => a - b);
  const rank = Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1));
  return sorted[rank];
}

export function fmtSeconds(value: number | undefined): string {
  if (value === undefined || !Number.isFinite(value)) return "—";
  if (value >= 100) return `${Math.round(value)}s`;
  return `${value.toFixed(1)}s`;
}

export function parseJsonl<T>(text: string): T[] {
  const rows: T[] = [];
  for (const line of text.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    try {
      rows.push(JSON.parse(trimmed) as T);
    } catch {
      // Ignore partial or malformed lines.
    }
  }
  return rows;
}

/** Parse timestamp from `bYYYYMMDDHHMMSS-...log` filenames, or fall back to file mtime. */
export function logTimestampMs(fileName: string, fullPath: string): number {
  const match = /^b(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})-/.exec(fileName);
  if (match) {
    const [, y, mo, d, h, mi, s] = match;
    const ms = Date.parse(`${y}-${mo}-${d}T${h}:${mi}:${s}Z`);
    if (Number.isFinite(ms)) return ms;
  }
  try {
    return statSync(fullPath).mtimeMs;
  } catch {
    return 0;
  }
}

export function parseLogMetrics(
  logs: Array<{ name: string; atMs: number; text: string }>,
  nowMs: number,
  windowDays: number,
): LogMetrics {
  const cutoff7d = nowMs - 7 * DAY_MS;
  const cutoffWindow = nowMs - windowDays * DAY_MS;
  const laneWallSeconds7d = new Map<string, number[]>();
  const laneWallSeconds30d = new Map<string, number[]>();
  const shardRuns7d: ShardRun[] = [];
  const shardRuns30d: ShardRun[] = [];
  const serverFileMs = new Map<string, number[]>();
  const slowCases = new Map<string, { maxSeconds: number; source: string }>();

  let scannedLogs = 0;
  let cacheEvictionLogs7d = 0;
  let cacheEvictionLogs30d = 0;
  let cachePartsEvicted7d = 0;
  let cachePartsEvicted30d = 0;
  let lowSpaceEvents7d = 0;
  let lowSpaceEvents30d = 0;

  const pushMap = (map: Map<string, number[]>, key: string, value: number) => {
    const arr = map.get(key);
    if (arr) arr.push(value);
    else map.set(key, [value]);
  };

  for (const log of logs) {
    if (log.atMs < cutoffWindow) continue;
    scannedLogs += 1;
    const in7d = log.atMs >= cutoff7d;
    const clean = log.text.replace(ANSI, "");
    const shardSeconds: number[] = [];
    let logHadEviction = false;

    for (const line of clean.split("\n")) {
      if (line.includes("shared compile cache; the next build starts cold")) {
        logHadEviction = true;
        cachePartsEvicted30d += 1;
        if (in7d) cachePartsEvicted7d += 1;
      }
      if (line.includes("[build-root] low on space:") && line.includes("/Volumes/OppiRAM")) {
        lowSpaceEvents30d += 1;
        if (in7d) lowSpaceEvents7d += 1;
      }

      // Lane budgets: `budget <lane>: wall 123s of 240s` or `budget ui-iphone: median test 20s of 45s..., wall 140s`
      const budgetMatch =
        /budget ([a-z0-9-]+): (wall|longest shard|median test) (\d+(?:\.\d+)?)s of (\d+(?:\.\d+)?)s/.exec(
          line,
        );
      if (budgetMatch) {
        const lane = budgetMatch[1];
        const value = Number(budgetMatch[3]);
        if (Number.isFinite(value)) {
          pushMap(laneWallSeconds30d, lane, value);
          if (in7d) pushMap(laneWallSeconds7d, lane, value);
        }
      }

      // Slotless Apple build timing
      const buildMatch = /Build \(no simulator slot\): (\d+)s/.exec(line);
      if (buildMatch) {
        const value = Number(buildMatch[1]);
        if (Number.isFinite(value)) {
          pushMap(laneWallSeconds30d, "apple-build", value);
          if (in7d) pushMap(laneWallSeconds7d, "apple-build", value);
        }
      }

      // Unit shards
      const shardMatch = /\[unit-shards\] shard \d+\/\d+: PASS exit=0 tests=\d+ (\d+)s/.exec(line);
      if (shardMatch) {
        const value = Number(shardMatch[1]);
        if (Number.isFinite(value)) shardSeconds.push(value);
      }

      // Vitest file durations
      const vitestFileMatch = /[✓×]\s+(tests\/[^\s]+\.test\.ts)\s+\(\d+ tests?.*?\)\s+(\d+)ms/.exec(
        line,
      );
      if (vitestFileMatch) {
        const ms = Number(vitestFileMatch[2]);
        if (Number.isFinite(ms)) pushMap(serverFileMs, vitestFileMatch[1], ms);
      }

      // Vitest individual slow test lines
      const vitestCaseMatch =
        /^(?:\[[^\]]+\]\s+)*\s{4,}[✓×]\s+(.+?)\s+(\d+(?:\.\d+)?)(ms|s)\s*$/.exec(line);
      if (vitestCaseMatch) {
        const name = vitestCaseMatch[1].trim();
        const raw = Number(vitestCaseMatch[2]);
        const ms = vitestCaseMatch[3] === "s" ? raw * 1000 : raw;
        if (
          Number.isFinite(ms) &&
          ms >= SLOW_VITEST_CASE_MS &&
          !name.startsWith("tests/") &&
          !/\(\d+\)$/.test(name)
        ) {
          const secs = ms / 1000;
          const prev = slowCases.get(name);
          if (!prev || secs > prev.maxSeconds) {
            slowCases.set(name, { maxSeconds: secs, source: "server" });
          }
        }
      }

      // XCTest case durations
      const xctestMatch =
        /Test Case '-\[(\w+)\.(\w+) (\w+)\]' (?:passed|failed) \(([0-9.]+) seconds\)/.exec(line);
      if (xctestMatch) {
        const secs = Number(xctestMatch[4]);
        if (Number.isFinite(secs) && secs >= SLOW_CASE_ALERT_SECONDS) {
          const id = `${xctestMatch[1]}/${xctestMatch[2]}/${xctestMatch[3]}`;
          const prev = slowCases.get(id);
          if (!prev || secs > prev.maxSeconds) {
            slowCases.set(id, { maxSeconds: secs, source: xctestMatch[1] });
          }
        }
      }
    }

    if (logHadEviction) {
      cacheEvictionLogs30d += 1;
      if (in7d) cacheEvictionLogs7d += 1;
    }

    if (shardSeconds.length >= 2) {
      const maxSeconds = Math.max(...shardSeconds);
      const minSeconds = Math.min(...shardSeconds);
      const mean = shardSeconds.reduce((acc, v) => acc + v, 0) / shardSeconds.length;
      const run: ShardRun = {
        log: log.name,
        atMs: log.atMs,
        seconds: shardSeconds,
        maxSeconds,
        minSeconds,
        spreadSeconds: maxSeconds - minSeconds,
        skewRatio: mean > 0 ? maxSeconds / mean : 1,
      };
      shardRuns30d.push(run);
      if (in7d) shardRuns7d.push(run);
    }
  }

  return {
    scannedLogs,
    laneWallSeconds7d,
    laneWallSeconds30d,
    shardRuns7d,
    shardRuns30d,
    cacheEvictionLogs7d,
    cacheEvictionLogs30d,
    cachePartsEvicted7d,
    cachePartsEvicted30d,
    lowSpaceEvents7d,
    lowSpaceEvents30d,
    serverFileMs,
    slowCases,
  };
}

function gitLastCommitMs(repoRoot: string, relPath: string): number | undefined {
  const run = spawnSync("git", ["log", "-1", "--format=%ct", "--", relPath], {
    cwd: repoRoot,
    encoding: "utf8",
  });
  if (run.status !== 0) return undefined;
  const secs = Number(run.stdout.trim());
  return Number.isFinite(secs) && secs > 0 ? secs * 1000 : undefined;
}

function collectSwiftFiles(dir: string): string[] {
  if (!existsSync(dir)) return [];
  const results: string[] = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) results.push(...collectSwiftFiles(full));
    else if (entry.name.endsWith(".swift")) results.push(full);
  }
  return results;
}

export function analyzeWeightFreshness(
  types: TestType[],
  weights: Record<string, number>,
  weightsMtimeMs?: number,
  nowMs = Date.now(),
): WeightFreshness {
  const knownNames = new Set(types.map((t) => t.name));
  const missing = types
    .filter((t) => !(t.name in weights))
    .sort((a, b) => b.tests - a.tests || a.name.localeCompare(b.name));
  const stale = Object.entries(weights)
    .filter(([name]) => !knownNames.has(name))
    .map(([name, seconds]) => ({ name, seconds }))
    .sort((a, b) => b.seconds - a.seconds || a.name.localeCompare(b.name));
  const covered = types.length - missing.length;
  const recordedTotalSeconds = Object.values(weights).reduce(
    (sum, v) => sum + (Number.isFinite(v) ? v : 0),
    0,
  );
  const parts = types.length > 0 ? partition(types, weights, DEFAULT_SHARDS) : [];
  const predictedShardTotals = parts.map((shard) =>
    Number(shard.reduce((sum, t) => sum + (weights[t.name] ?? t.tests * 0.05), 0).toFixed(1)),
  );
  return {
    available: true,
    ...(weightsMtimeMs !== undefined
      ? {
          weightsMtimeIso: new Date(weightsMtimeMs).toISOString().slice(0, 10),
          weightsAgeDays: Number(((nowMs - weightsMtimeMs) / DAY_MS).toFixed(1)),
        }
      : {}),
    discoveredTypes: types.length,
    discoveredTests: types.reduce((sum, t) => sum + t.tests, 0),
    recordedTypes: Object.keys(weights).length,
    recordedTotalSeconds: Number(recordedTotalSeconds.toFixed(1)),
    coveragePct: types.length > 0 ? Number(((covered / types.length) * 100).toFixed(1)) : 100,
    missing,
    stale,
    predictedShardTotals,
  };
}

export function rankFlakyAndRedTests(
  flakes: readonly FlakeRow[],
  redLanes: readonly RedLane[],
  cutoffMs: number,
  limit = 10,
): FlakyEntry[] {
  const byId = new Map<
    string,
    {
      flakes: number;
      failedReruns: number;
      redLanes: number;
      heads: Set<string>;
      lanes: Set<string>;
      lastSeen: string;
    }
  >();

  const touch = (id: string, head: string | undefined, lane: string, at: string) => {
    let entry = byId.get(id);
    if (!entry) {
      entry = {
        flakes: 0,
        failedReruns: 0,
        redLanes: 0,
        heads: new Set(),
        lanes: new Set(),
        lastSeen: at,
      };
      byId.set(id, entry);
    }
    if (head) entry.heads.add(head);
    if (lane) entry.lanes.add(lane);
    if (at > entry.lastSeen) entry.lastSeen = at;
    return entry;
  };

  for (const row of flakes) {
    const ms = Date.parse(row.at ?? "");
    if (!Number.isFinite(ms) || ms < cutoffMs) continue;
    const entry = touch(row.id, row.head, row.lane, row.at);
    if (row.outcome === "flaky") entry.flakes += 1;
    else entry.failedReruns += 1;
  }

  for (const row of redLanes) {
    const ms = Date.parse(row.at ?? "");
    if (!Number.isFinite(ms) || ms < cutoffMs) continue;
    for (const id of row.tests ?? []) {
      const entry = touch(id, row.head, row.lane, row.at);
      entry.redLanes += 1;
    }
  }

  return [...byId.entries()]
    .map(([id, data]) => ({
      id,
      flakes: data.flakes,
      failedReruns: data.failedReruns,
      redLanes: data.redLanes,
      total: data.flakes + data.failedReruns + data.redLanes,
      distinctHeads: data.heads.size,
      lanes: [...data.lanes].sort(),
      lastSeen: data.lastSeen.slice(0, 10),
    }))
    .sort(
      (a, b) =>
        b.total - a.total ||
        b.distinctHeads - a.distinctHeads ||
        b.flakes - a.flakes ||
        a.id.localeCompare(b.id),
    )
    .slice(0, limit);
}

// ── Main report builder ─────────────────────────────────────────────────────

export function generateTestHealthReport(options: AuditOptions): string {
  const startedAt = performance.now();
  const now = options.now ?? new Date();
  const nowMs = now.getTime();
  const windowDays = options.windowDays ?? 30;
  const maxLogs = options.maxLogs ?? MAX_LOGS_TO_SCAN;
  const cutoff7d = nowMs - 7 * DAY_MS;
  const cutoffWindow = nowMs - windowDays * DAY_MS;

  let resolvedOppiDir: string | undefined = options.oppiPath;
  if (!resolvedOppiDir) {
    try {
      resolvedOppiDir = oppiDir(options.repoRoot);
    } catch {
      resolvedOppiDir = undefined;
    }
  }

  const missingArtifacts: string[] = [];
  const readOptional = (path: string | undefined, label: string): string | undefined => {
    if (!path || !existsSync(path)) {
      missingArtifacts.push(label);
      return undefined;
    }
    return readFileSync(path, "utf8");
  };

  // 1. Load JSONL ledgers
  const historyText = readOptional(
    resolvedOppiDir ? join(resolvedOppiDir, "land-queue", "history.jsonl") : undefined,
    ".git/oppi/land-queue/history.jsonl",
  );
  const redLanesText = readOptional(
    resolvedOppiDir ? join(resolvedOppiDir, "land-queue", "red-lanes.jsonl") : undefined,
    ".git/oppi/land-queue/red-lanes.jsonl",
  );
  const flakesText = readOptional(
    resolvedOppiDir ? join(resolvedOppiDir, "test-flakes.jsonl") : undefined,
    ".git/oppi/test-flakes.jsonl",
  );

  const history = historyText ? parseJsonl<HistoryRow>(historyText) : [];
  const redLanes = redLanesText ? parseJsonl<RedLane>(redLanesText) : [];
  const flakes = flakesText ? parseFlakes(flakesText) : [];

  // 2. Load lane budgets & quarantine
  const budgetsPath = join(options.repoRoot, "dev", "testing", "lane-budgets.json");
  const { budgets } = loadBudgets(budgetsPath);
  const quarantinePath = join(options.repoRoot, "dev", "testing", "quarantine.json");
  let quarantineCount = 0;
  if (existsSync(quarantinePath)) {
    try {
      const parsed = JSON.parse(readFileSync(quarantinePath, "utf8"));
      if (Array.isArray(parsed)) quarantineCount = parsed.length;
    } catch {
      // Ignore unreadable quarantine JSON.
    }
  }

  // 3. Scan recent land-queue logs
  const logsDir = resolvedOppiDir ? join(resolvedOppiDir, "land-queue", "logs") : undefined;
  const logEntries: Array<{ name: string; atMs: number; text: string }> = [];
  if (logsDir && existsSync(logsDir)) {
    const candidates = readdirSync(logsDir)
      .filter((name) => name.endsWith(".log"))
      .map((name) => {
        const full = join(logsDir, name);
        return { name, full, atMs: logTimestampMs(name, full) };
      })
      .filter((entry) => entry.atMs >= cutoffWindow)
      .sort((a, b) => a.atMs - b.atMs)
      .slice(-maxLogs);
    for (const candidate of candidates) {
      try {
        logEntries.push({
          name: candidate.name,
          atMs: candidate.atMs,
          text: readFileSync(candidate.full, "utf8"),
        });
      } catch {
        // Ignore unreadable log.
      }
    }
  } else {
    missingArtifacts.push(".git/oppi/land-queue/logs/");
  }

  const logMetrics = parseLogMetrics(logEntries, nowMs, windowDays);

  // 4. Sharding weight freshness
  // The file unit-shards.ts splits by (weightsFile): the machine-local one a gate recorded, else the seed.
  const seedRel = "clients/apple/scripts/unit-shard-seconds.json";
  const localWeights = resolvedOppiDir ? join(resolvedOppiDir, LOCAL_WEIGHTS) : undefined;
  const local = localWeights !== undefined && existsSync(localWeights);
  const weightsPath = local ? localWeights : join(options.repoRoot, seedRel);
  const oppiTestsDir = join(options.repoRoot, "clients", "apple", "OppiTests");
  let weights: Record<string, number> = {};
  let freshness: WeightFreshness = {
    available: false,
    discoveredTypes: 0,
    discoveredTests: 0,
    recordedTypes: 0,
    recordedTotalSeconds: 0,
    coveragePct: 0,
    missing: [],
    stale: [],
    predictedShardTotals: [],
  };

  if (existsSync(weightsPath) && existsSync(oppiTestsDir)) {
    try {
      weights = JSON.parse(readFileSync(weightsPath, "utf8")) as Record<string, number>;
      const swiftPaths = collectSwiftFiles(oppiTestsDir);
      const types = scanTestTypes(
        swiftPaths.map((path) => ({ path, text: readFileSync(path, "utf8") })),
      );
      const weightsUpdatedMs = local
        ? statSync(weightsPath).mtimeMs
        : (gitLastCommitMs(options.repoRoot, seedRel) ?? statSync(weightsPath).mtimeMs);
      freshness = { ...analyzeWeightFreshness(types, weights, weightsUpdatedMs, nowMs), source: local ? weightsPath : seedRel };
    } catch {
      missingArtifacts.push(`${local ? weightsPath : seedRel} (unreadable)`);
    }
  } else {
    if (!existsSync(weightsPath)) {
      missingArtifacts.push(seedRel);
    }
    if (!existsSync(oppiTestsDir)) {
      missingArtifacts.push("clients/apple/OppiTests/");
    }
  }

  // ── Compute Section 1 stats ───────────────────────────────────────────────
  const landSeconds7d: number[] = [];
  const landSeconds30d: number[] = [];
  const counts7d = { land: 0, failed: 0, conflict: 0, flake_regate: 0, infra_regate: 0 };
  const counts30d = { land: 0, failed: 0, conflict: 0, flake_regate: 0, infra_regate: 0 };

  for (const row of history) {
    const ms = Date.parse(row.at ?? "");
    if (!Number.isFinite(ms) || ms < cutoffWindow) continue;
    const in7d = ms >= cutoff7d;
    const kind = row.kind ?? "";
    if (kind === "land") {
      counts30d.land += 1;
      if (in7d) counts7d.land += 1;
      const secs = row.gateSeconds ?? row.gate?.seconds;
      if (typeof secs === "number" && Number.isFinite(secs)) {
        landSeconds30d.push(secs);
        if (in7d) landSeconds7d.push(secs);
      }
    } else if (kind in counts30d) {
      counts30d[kind as keyof typeof counts30d] += 1;
      if (in7d) counts7d[kind as keyof typeof counts7d] += 1;
    }
  }

  const buildVolumeRed30d = redLanes.filter((row) => {
    const ms = Date.parse(row.at ?? "");
    return Number.isFinite(ms) && ms >= cutoffWindow && row.lane === "build-volume";
  }).length;
  const buildVolumeRed7d = redLanes.filter((row) => {
    const ms = Date.parse(row.at ?? "");
    return Number.isFinite(ms) && ms >= cutoff7d && row.lane === "build-volume";
  }).length;

  // ── Compute Section 3 stats ───────────────────────────────────────────────
  const top7d = rankFlakyAndRedTests(flakes, redLanes, cutoff7d, 10);
  const top30d = rankFlakyAndRedTests(flakes, redLanes, cutoffWindow, 10);

  const causeBreakdown = (cutoff: number): Array<[string, number]> => {
    const map = new Map<string, number>();
    for (const row of redLanes) {
      const ms = Date.parse(row.at ?? "");
      if (!Number.isFinite(ms) || ms < cutoff) continue;
      const key = `${row.lane}:${row.cause_guess}`;
      map.set(key, (map.get(key) ?? 0) + 1);
    }
    return [...map.entries()].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]));
  };

  // ── Compute Section 4 alerts ──────────────────────────────────────────────
  const slowIosSuites = Object.entries(weights)
    .filter(([, secs]) => secs >= IOS_SUITE_ALERT_SECONDS)
    .sort((a, b) => b[1] - a[1]);

  const slowServerFiles = [...logMetrics.serverFileMs.entries()]
    .map(([file, samples]) => ({
      file,
      samples: samples.length,
      p50Ms: percentile(samples, 50) ?? 0,
      maxMs: Math.max(...samples),
    }))
    .filter((item) => item.maxMs >= SERVER_FILE_ALERT_MS)
    .sort((a, b) => b.maxMs - a.maxMs);

  const slowIndividualCases = [...logMetrics.slowCases.entries()]
    .map(([id, info]) => ({ id, ...info }))
    .sort((a, b) => b.maxSeconds - a.maxSeconds)
    .slice(0, 10);

  const budgetAlerts: Array<{
    lane: string;
    budget: Budget;
    p50: number;
    p90: number;
    overPct: number;
  }> = [];
  for (const [lane, budget] of Object.entries(budgets)) {
    const samples = logMetrics.laneWallSeconds7d.get(lane) ?? logMetrics.laneWallSeconds30d.get(lane);
    if (!samples || samples.length === 0) continue;
    const p50 = percentile(samples, 50)!;
    const p90 = percentile(samples, 90)!;
    if (p90 > budget.seconds) {
      const over = samples.filter((v) => v > budget.seconds).length;
      budgetAlerts.push({
        lane,
        budget,
        p50,
        p90,
        overPct: Math.round((over / samples.length) * 100),
      });
    }
  }

  // ── Render Markdown ───────────────────────────────────────────────────────
  const out: string[] = [];
  const elapsedMs = Math.round(performance.now() - startedAt);
  out.push("# Test Health Audit");
  out.push("");
  out.push(
    `Generated: \`${now.toISOString()}\` · Window: 7d / ${windowDays}d · Logs scanned: ${logMetrics.scannedLogs} · Quarantine: ${quarantineCount} · Runtime: ${elapsedMs}ms`,
  );
  if (missingArtifacts.length > 0) {
    out.push(`Missing optional artifacts: ${missingArtifacts.map((m) => `\`${m}\``).join(", ")}`);
  }

  // Section 1
  out.push("");
  out.push("## 1. Land-Queue & Lane Latency, Unit-Shard Skew, and `/Volumes/OppiRAM` Evictions");
  out.push("");
  out.push("| Metric | Last 7d (n) | Last 7d p50 / p90 | Last 30d (n) | Last 30d p50 / p90 | Budget |");
  out.push("| --- | ---: | --- | ---: | --- | --- |");
  out.push(
    `| Land-queue gate (landed) | ${landSeconds7d.length} | ${fmtSeconds(percentile(landSeconds7d, 50))} / ${fmtSeconds(percentile(landSeconds7d, 90))} | ${landSeconds30d.length} | ${fmtSeconds(percentile(landSeconds30d, 50))} / ${fmtSeconds(percentile(landSeconds30d, 90))} | — |`,
  );

  const allLanes = new Set([
    ...logMetrics.laneWallSeconds30d.keys(),
    ...logMetrics.laneWallSeconds7d.keys(),
  ]);
  for (const lane of [...allLanes].sort()) {
    const s7 = logMetrics.laneWallSeconds7d.get(lane) ?? [];
    const s30 = logMetrics.laneWallSeconds30d.get(lane) ?? [];
    const b = budgets[lane];
    const budgetLabel = b ? `${b.seconds}s (${b.measure})` : "—";
    out.push(
      `| Lane \`${lane}\` | ${s7.length} | ${fmtSeconds(percentile(s7, 50))} / ${fmtSeconds(percentile(s7, 90))} | ${s30.length} | ${fmtSeconds(percentile(s30, 50))} / ${fmtSeconds(percentile(s30, 90))} | ${budgetLabel} |`,
    );
  }
  out.push("");
  out.push(
    `- **Land-queue outcomes**: 7d: ${counts7d.land} landed, ${counts7d.failed} failed, ${counts7d.conflict} conflict, ${counts7d.flake_regate} flake-regate, ${counts7d.infra_regate} infra-regate · ${windowDays}d: ${counts30d.land} landed, ${counts30d.failed} failed, ${counts30d.conflict} conflict, ${counts30d.flake_regate} flake-regate, ${counts30d.infra_regate} infra-regate`,
  );

  if (logMetrics.shardRuns30d.length > 0) {
    const spreads7 = logMetrics.shardRuns7d.map((r) => r.spreadSeconds);
    const ratios7 = logMetrics.shardRuns7d.map((r) => r.skewRatio);
    const spreads30 = logMetrics.shardRuns30d.map((r) => r.spreadSeconds);
    const ratios30 = logMetrics.shardRuns30d.map((r) => r.skewRatio);
    const latest = logMetrics.shardRuns30d.at(-1)!;
    out.push(
      `- **Unit-shard skew** (max−min spread & max/mean ratio): 7d (n=${logMetrics.shardRuns7d.length}) p50 ${fmtSeconds(percentile(spreads7, 50))} (${(percentile(ratios7, 50) ?? 0).toFixed(2)}x) / p90 ${fmtSeconds(percentile(spreads7, 90))} (${(percentile(ratios7, 90) ?? 0).toFixed(2)}x) · ${windowDays}d (n=${logMetrics.shardRuns30d.length}) p50 ${fmtSeconds(percentile(spreads30, 50))} (${(percentile(ratios30, 50) ?? 0).toFixed(2)}x) / p90 ${fmtSeconds(percentile(spreads30, 90))} (${(percentile(ratios30, 90) ?? 0).toFixed(2)}x)`,
    );
    out.push(
      `- **Latest shard split** (\`${latest.log}\`): [${latest.seconds.map((s) => `${s}s`).join(", ")}] (spread ${latest.spreadSeconds}s, skew ${latest.skewRatio.toFixed(2)}x)`,
    );
  } else {
    out.push("- **Unit-shard skew**: no complete shard runs found in scanned logs.");
  }

  out.push(
    `- **\`/Volumes/OppiRAM\` cache evictions**: 7d: ${logMetrics.cacheEvictionLogs7d} gate runs (${logMetrics.cachePartsEvicted7d} cache dirs evicted, ${logMetrics.lowSpaceEvents7d} low-space warnings, ${buildVolumeRed7d} \`build-volume\` red lanes) · ${windowDays}d: ${logMetrics.cacheEvictionLogs30d} gate runs (${logMetrics.cachePartsEvicted30d} cache dirs evicted, ${logMetrics.lowSpaceEvents30d} low-space warnings, ${buildVolumeRed30d} \`build-volume\` red lanes)`,
  );

  // Section 2
  out.push("");
  out.push("## 2. Sharding Weight Freshness (`unit-shard-seconds.json` vs `OppiTests`)");
  out.push("");
  if (freshness.available) {
    out.push(`- **Weights read**: \`${freshness.source ?? "unknown"}\` (a green land-queue gate rewrites the machine-local file)`);
    out.push(
      `- **Coverage**: ${freshness.discoveredTypes - freshness.missing.length}/${freshness.discoveredTypes} types (${freshness.coveragePct}%) across ${freshness.discoveredTests} \`@Test\` functions · Recorded weight sum: ${freshness.recordedTotalSeconds}s (${freshness.recordedTypes} entries) · File updated: ${freshness.weightsMtimeIso ?? "unknown"} (${freshness.weightsAgeDays ?? "?"}d ago)`,
    );
    out.push(
      `- **Predicted ${DEFAULT_SHARDS}-shard balance**: [${freshness.predictedShardTotals.map((s) => `${s}s`).join(", ")}]`,
    );
    out.push(
      `- **Missing types** (in \`OppiTests\`, absent from weights — default 0.05s/test): **${freshness.missing.length}**${freshness.missing.length > 0 ? ` — largest: ${freshness.missing.slice(0, 10).map((t) => `\`${t.name}\` (${t.tests})`).join(", ")}${freshness.missing.length > 10 ? `, +${freshness.missing.length - 10} more` : ""}` : ""}`,
    );
    out.push(
      `- **Stale types** (in weights, absent from \`OppiTests\`): **${freshness.stale.length}**${freshness.stale.length > 0 ? ` — heaviest: ${freshness.stale.slice(0, 10).map((s) => `\`${s.name}\` (${s.seconds}s)`).join(", ")}${freshness.stale.length > 10 ? `, +${freshness.stale.length - 10} more` : ""}` : ""}`,
    );
    if (freshness.missing.length > 0 || freshness.stale.length > 0) {
      out.push(
        "- The next green land-queue gate records fresh weights; refresh the checked-in seed after a full run with `bun clients/apple/scripts/unit-shards.ts --record`",
      );
    }
  } else {
    out.push("_Unavailable: `unit-shard-seconds.json` or `clients/apple/OppiTests/` not found._");
  }

  // Section 3
  out.push("");
  out.push("## 3. Top 10 Flaky / Red-Lane Tests (7d & 30d)");
  out.push("");
  const renderFlakeTable = (label: string, rows: FlakyEntry[]) => {
    out.push(`### ${label}`);
    out.push("");
    if (rows.length === 0) {
      out.push("_None recorded._");
      out.push("");
      return;
    }
    out.push("| # | Test | Total | Flaky Reruns | Failed Reruns | Red Lanes | Heads | Lanes | Last Seen |");
    out.push("| ---: | --- | ---: | ---: | ---: | ---: | ---: | --- | --- |");
    for (const [idx, row] of rows.entries()) {
      out.push(
        `| ${idx + 1} | \`${row.id}\` | ${row.total} | ${row.flakes} | ${row.failedReruns} | ${row.redLanes} | ${row.distinctHeads} | ${row.lanes.join(", ")} | ${row.lastSeen} |`,
      );
    }
    out.push("");
  };

  renderFlakeTable("Last 7 Days", top7d);
  renderFlakeTable(`Last ${windowDays} Days`, top30d);

  const causes7 = causeBreakdown(cutoff7d).slice(0, 6);
  const causes30 = causeBreakdown(cutoffWindow).slice(0, 6);
  out.push(
    `- **Red-lane causes (7d)**: ${causes7.length > 0 ? causes7.map(([k, n]) => `\`${k}\` (${n})`).join(", ") : "none"}`,
  );
  out.push(
    `- **Red-lane causes (${windowDays}d)**: ${causes30.length > 0 ? causes30.map(([k, n]) => `\`${k}\` (${n})`).join(", ") : "none"}`,
  );

  // Section 4
  out.push("");
  out.push("## 4. Slowest-Test Alerts");
  out.push("");

  if (budgetAlerts.length > 0) {
    out.push("### Lane Budget Overruns");
    out.push("");
    for (const alert of budgetAlerts) {
      out.push(
        `- **\`${alert.lane}\`**: p50 ${fmtSeconds(alert.p50)}, p90 ${fmtSeconds(alert.p90)} vs budget ${alert.budget.seconds}s (${alert.overPct}% of recent runs over budget)`,
      );
    }
    out.push("");
  }

  out.push(`### iOS Unit Suites ≥ ${IOS_SUITE_ALERT_SECONDS}s (\`unit-shard-seconds.json\`)`);
  out.push("");
  if (slowIosSuites.length > 0) {
    out.push("| Suite | Recorded Seconds |");
    out.push("| --- | ---: |");
    for (const [name, secs] of slowIosSuites.slice(0, 15)) {
      out.push(`| \`${name}\` | ${secs.toFixed(2)}s |`);
    }
  } else {
    out.push("_None._");
  }
  out.push("");

  out.push(`### Server Test Files ≥ ${SERVER_FILE_ALERT_MS / 1000}s (Recent Land-Queue Logs)`);
  out.push("");
  if (slowServerFiles.length > 0) {
    out.push("| File | p50 | Max | Samples |");
    out.push("| --- | ---: | ---: | ---: |");
    for (const item of slowServerFiles.slice(0, 15)) {
      out.push(
        `| \`server/${item.file}\` | ${(item.p50Ms / 1000).toFixed(2)}s | ${(item.maxMs / 1000).toFixed(2)}s | ${item.samples} |`,
      );
    }
  } else {
    out.push("_None observed in scanned logs._");
  }

  if (slowIndividualCases.length > 0) {
    out.push("");
    out.push(`### Slowest Individual Test Cases (Recent Land-Queue Logs)`);
    out.push("");
    out.push("| Test | Source | Max Seconds |");
    out.push("| --- | --- | ---: |");
    for (const item of slowIndividualCases) {
      out.push(`| \`${item.id}\` | ${item.source} | ${item.maxSeconds.toFixed(2)}s |`);
    }
  }

  out.push("");
  return out.join("\n");
}

function optionValue(argv: string[], flag: string): string | undefined {
  const index = argv.indexOf(flag);
  return index >= 0 ? argv[index + 1] : undefined;
}

function main(argv: string[]): number {
  const repoRoot = resolve(
    optionValue(argv, "--root") ?? join(dirname(fileURLToPath(import.meta.url)), ".."),
  );
  const oppiPath = optionValue(argv, "--oppi-dir");
  const daysRaw = optionValue(argv, "--days");
  const nowRaw = optionValue(argv, "--now");
  const windowDays = daysRaw ? Number(daysRaw) : 30;
  if (!Number.isFinite(windowDays) || windowDays <= 0) {
    console.error(`--days must be a positive number, got ${JSON.stringify(daysRaw)}`);
    return 2;
  }
  const now = nowRaw ? new Date(nowRaw) : new Date();
  if (Number.isNaN(now.getTime())) {
    console.error(`--now must be an ISO timestamp, got ${JSON.stringify(nowRaw)}`);
    return 2;
  }
  process.stdout.write(
    generateTestHealthReport({
      repoRoot,
      ...(oppiPath ? { oppiPath: resolve(oppiPath) } : {}),
      now,
      windowDays,
    }),
  );
  return 0;
}

if (import.meta.main) {
  process.exit(main(process.argv.slice(2)));
}
