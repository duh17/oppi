import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterEach, beforeEach, describe, expect, it } from "vitest";

import {
  buildChartDrawReview,
  CHART_DRAW_EVENT,
  CHART_LOAD_EVENT,
  formatChartDrawReview,
  readChartEvents,
  stats,
} from "../scripts/chart-draw-review.ts";

const DAY_MS = 24 * 60 * 60 * 1_000;
const NOW = Date.UTC(2026, 10, 28, 12, 0, 0);

/** The `client` envelope the server stores on every app event. */
function client(debug: boolean): Record<string, unknown> {
  return { kind: "ios", buildNumber: "1", ...(debug ? { debugBuild: true } : {}) };
}

/** One stored `app.chart_draw` line, as the server writes it. */
function draw(
  fields: { drawMs: number },
  tags: Record<string, string>,
  options: { ts?: number; debug?: boolean } = {},
): string {
  return JSON.stringify({
    v: 2,
    ts: options.ts ?? NOW,
    origin: "app",
    name: CHART_DRAW_EVENT,
    fields: { draw_ms: fields.drawMs },
    tags,
    client: client(options.debug ?? false),
  });
}

/** One stored `app.chart_load` line: a preparation, and its engine run when it has one. */
function load(
  result: string,
  engine?: { engineMs: number; cold: boolean },
  options: { debug?: boolean } = {},
): string {
  return JSON.stringify({
    v: 2,
    ts: NOW,
    origin: "app",
    name: CHART_LOAD_EVENT,
    fields: {
      duration_ms: 400,
      ...(engine ? { engine_ms: engine.engineMs, cold: engine.cold ? 1 : 0 } : {}),
    },
    tags: { result },
    client: client(options.debug ?? false),
  });
}

const NATIVE = {
  draw_path: "native",
  chart_source: "vega_lite",
  surface: "chat",
  chart_rows: "under_100",
  chart_marks: "bar",
};
const ENGINE = {
  draw_path: "engine",
  chart_source: "vega_lite",
  surface: "reader",
  chart_rows: "under_1k",
  chart_marks: "rect",
};
const CARD = {
  draw_path: "card",
  chart_source: "mermaid",
  surface: "plugin",
  fallback_reason: "mark:geoshape",
};

describe("chart-draw review", () => {
  let dataDir: string;
  let telemetryDir: string;

  beforeEach(() => {
    dataDir = mkdtempSync(join(tmpdir(), "oppi-chart-draw-"));
    telemetryDir = join(dataDir, "diagnostics", "telemetry");
    mkdirSync(telemetryDir, { recursive: true });
  });

  afterEach(() => {
    rmSync(dataDir, { recursive: true, force: true });
  });

  function write(file: string, lines: string[]): void {
    writeFileSync(join(telemetryDir, file), lines.join("\n") + "\n");
  }

  it("reports the share by path, the card reasons, and draw-time percentiles", () => {
    write("app-events-2026-11-28.jsonl", [
      draw({ drawMs: 10 }, NATIVE),
      draw({ drawMs: 20 }, NATIVE),
      draw({ drawMs: 30 }, NATIVE),
      draw({ drawMs: 40 }, NATIVE),
      draw({ drawMs: 300 }, ENGINE),
      draw({ drawMs: 1 }, CARD),
      // Not a chart draw, and a draw with an unknown path: both ignored.
      JSON.stringify({
        v: 2,
        ts: NOW,
        origin: "app",
        name: "app.feature_open",
        fields: {},
        tags: { feature: "outline" },
      }),
      draw({ drawMs: 5 }, { ...NATIVE, draw_path: "sketch" }),
    ]);

    const review = buildChartDrawReview({ dataDir, days: 7, now: NOW });

    expect(review.draws).toHaveLength(6);
    expect(review.byPath).toEqual({ native: 4, engine: 1, card: 1 });
    expect(review.reasons).toEqual([["mark:geoshape", 1]]);
    expect(review.drawMs.native!.count).toBe(4);
    expect(review.drawMs.native!.p50).toBe(20);
    expect(review.drawMs.native!.max).toBe(40);
    expect(review.drawMs.all!.max).toBe(300);
    expect(review.surfaces).toEqual(
      expect.arrayContaining([
        ["chat", 4],
        ["reader", 1],
        ["plugin", 1],
      ]),
    );
    expect(review.sources).toEqual(
      expect.arrayContaining([
        ["vega_lite", 5],
        ["mermaid", 1],
      ]),
    );

    const text = formatChartDrawReview(review).join("\n");
    expect(text).toContain("6 chart draws in the last 7 days");
    expect(text).toContain("native  4");
    expect(text).toContain("66.7%");
    expect(text).toContain("mark:geoshape");
    expect(text).toContain("marks  bar");
  });

  it("takes the engine's time and cold share from each engine run, not from its draws", () => {
    write("app-events-2026-11-28.jsonl", [
      // One engine chart drawn on three surfaces is one run.
      draw({ drawMs: 300 }, ENGINE),
      draw({ drawMs: 30 }, { ...ENGINE, surface: "chat" }),
      draw({ drawMs: 30 }, { ...ENGINE, surface: "fullscreen" }),
      load("engine", { engineMs: 250, cold: true }),
      load("engine", { engineMs: 90, cold: false }),
      // Not runs: a native preparation, and an engine load from a build before engine_ms.
      load("native"),
      load("engine"),
    ]);

    const review = buildChartDrawReview({ dataDir, days: 7, now: NOW });

    expect(review.byPath.engine).toBe(3);
    expect(review.engine).toMatchObject({ runs: 2, cold: 1 });
    expect(review.engine.engineMs.max).toBe(250);
    const text = formatChartDrawReview(review).join("\n");
    expect(text).toContain("engine time: 2 runs");
    expect(text).toContain("cold context: 1 of 2 (50.0%)");
  });

  it("counts Debug-build draws apart, and --release-only leaves them and their engine runs out", () => {
    write("app-events-2026-11-28.jsonl", [
      draw({ drawMs: 10 }, NATIVE),
      draw({ drawMs: 300 }, ENGINE, { debug: true }),
      draw({ drawMs: 1 }, CARD, { debug: true }),
      load("engine", { engineMs: 250, cold: true }, { debug: true }),
    ]);

    const all = buildChartDrawReview({ dataDir, days: 7, now: NOW });
    expect(all.draws).toHaveLength(3);
    expect(all.debugDraws).toBe(2);
    expect(formatChartDrawReview(all).join("\n")).toContain(
      "2 of them from Debug builds (simulators, tests; 66.7%)",
    );

    const release = buildChartDrawReview({ dataDir, days: 7, now: NOW, releaseOnly: true });
    expect(release.byPath).toEqual({ native: 1, engine: 0, card: 0 });
    expect(release.engine.runs).toBe(0);
    expect(formatChartDrawReview(release).join("\n")).toContain(
      "Release builds only: 2 draws from Debug builds left out",
    );
  });

  it("counts only the window and keeps a missing telemetry folder empty rather than failing", () => {
    write("app-events-2026-11-20.jsonl", [draw({ drawMs: 10 }, NATIVE, { ts: NOW - 8 * DAY_MS })]);
    write("app-events-2026-11-28.jsonl", [draw({ drawMs: 10 }, NATIVE, { ts: NOW - 1 * DAY_MS })]);

    expect(buildChartDrawReview({ dataDir, days: 7, now: NOW }).draws).toHaveLength(1);

    rmSync(join(dataDir, "diagnostics"), { recursive: true, force: true });
    const empty = buildChartDrawReview({ dataDir, days: 7, now: NOW });
    expect(empty.draws).toHaveLength(0);
    expect(empty.files).toBe(0);
    expect(formatChartDrawReview(empty)).toContain("No chart draws in this window.");
  });

  it("reads a malformed line as nothing rather than guessing", () => {
    write("app-events-2026-11-28.jsonl", ["{not json", draw({ drawMs: 10 }, NATIVE)]);
    expect(readChartEvents(telemetryDir, NOW - DAY_MS).draws).toHaveLength(1);
  });

  it("percentiles take the nearest rank, and an empty series has none", () => {
    expect(stats([])).toEqual({ count: 0, p50: 0, p90: 0, p99: 0, max: 0 });
    const many = stats([...Array(100).keys()].map((value) => value + 1));
    expect(many.p50).toBe(50);
    expect(many.p90).toBe(90);
    expect(many.p99).toBe(99);
    expect(many.max).toBe(100);
  });
});
