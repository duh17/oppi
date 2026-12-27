import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { buildClientLogReview } from "../scripts/client-log-review.js";
import { buildMetricKitReview } from "../scripts/metrickit-review.js";
import { reviewDataDirs, telemetryFolders } from "../scripts/telemetry-folders.js";
import { loadSamples } from "../scripts/telemetry-review.js";

describe("the diagnostics of an Oppi server and of Pi Roam", () => {
  let home: string;
  const now = Date.now();
  const day = new Date(now).toISOString().slice(0, 10);

  function keep(dataDir: string, kind: string, record: object): void {
    const dir = join(dataDir, "diagnostics", "telemetry");
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, `${kind}-${day}.jsonl`), `${JSON.stringify(record)}\n`);
  }

  beforeEach(() => {
    home = mkdtempSync(join(tmpdir(), "oppi-review-"));
    vi.stubEnv("OPPI_DATA_DIR", "");
    vi.stubEnv("XDG_DATA_HOME", "");
  });
  afterEach(() => {
    vi.unstubAllEnvs();
    rmSync(home, { recursive: true, force: true });
  });

  it("are read together, whichever is there", () => {
    const pis =
      process.platform === "darwin"
        ? join(home, "Library", "Application Support", "Pi", "pis")
        : join(home, ".local", "share", "pi", "pis");
    const oppi = join(home, ".config", "oppi");
    const roam = join(pis, "default", "oppi.mobile");
    const client = { kind: "ios", deviceModel: "iPhone17,1", buildNumber: "70" };
    for (const [dataDir, ms] of [
      [oppi, 10],
      [roam, 30],
    ] as const) {
      keep(dataDir, "app-events", {
        v: 2,
        ts: now,
        origin: "app",
        name: "app.cache_load",
        fields: { duration_ms: ms, hit: 1, events: 1 },
        tags: {},
        client,
      });
      keep(dataDir, "client-logs", {
        receivedAt: now,
        generatedAt: now,
        clientKind: "ios",
        entries: [{ ts: now, seq: 1, level: "error", category: "Network", message: `took ${ms}` }],
      });
      keep(dataDir, "metrickit", {
        receivedAt: now,
        generatedAt: now,
        clientKind: "ios",
        payloads: [{ kind: "metric", windowStartMs: now, windowEndMs: now, summary: {}, raw: {} }],
      });
    }

    const dirs = reviewDataDirs(undefined, home);
    expect(dirs).toEqual([oppi, roam]);
    expect(loadSamples(telemetryFolders(dirs), 1).samples.map(({ value }) => value)).toEqual(
      expect.arrayContaining([10, 30]),
    );
    expect(buildClientLogReview({ dataDir: dirs, days: 1 }).entries).toBe(2);
    expect(buildMetricKitReview({ dataDir: dirs, days: 1 }).payloads).toBe(2);

    rmSync(oppi, { recursive: true });
    expect(telemetryFolders(dirs)).toEqual([join(roam, "diagnostics", "telemetry")]);
    expect(buildClientLogReview({ dataDir: dirs, days: 1 }).entries).toBe(1);

    expect(reviewDataDirs("/elsewhere", home)).toEqual(["/elsewhere"]);
    vi.stubEnv("OPPI_DATA_DIR", "/named");
    expect(reviewDataDirs(undefined, home)).toEqual(["/named"]);
  });
});
