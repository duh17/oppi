#!/usr/bin/env bun

/**
 * How chart blocks were drawn: read-only numbers for whether the bundled Vega
 * engine can go (`app.chart_draw`, `dev/vega-lite-views.md`).
 *
 * Reads the stored v2 app events for a window and reports, per path, the share of
 * distinct charts drawn natively, by the engine, or as a fallback card, the top
 * reasons a block did not draw natively, and draw-time percentiles — the summary
 * the keep-or-cut decision needs. The engine's own time and cold share come from
 * `app.chart_load`, which counts each engine run once. Debug builds (simulators,
 * tests, `install --debug`) are counted apart, and `--release-only` drops them.
 * It never sees a chart's spec, title, or data.
 */

import { existsSync, readdirSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";

export const CHART_DRAW_EVENT = "app.chart_draw";
export const CHART_LOAD_EVENT = "app.chart_load";
export const DRAW_PATHS = ["native", "engine", "card"] as const;
export type DrawPath = (typeof DRAW_PATHS)[number];

export interface ChartDraw {
  ts: number;
  path: DrawPath;
  surface: string;
  source: string;
  /** Why a card showed: a category, never a reason's text. */
  reason?: string;
  drawMs: number;
  rows?: string;
  marks?: string;
  /** Sent by a Debug build (`client.debugBuild`). */
  debug: boolean;
}

/** One run of the engine: an `app.chart_load` with `result: engine` and its run's time. */
export interface EngineRun {
  ts: number;
  engineMs: number;
  cold: boolean;
  debug: boolean;
}

export interface Stats {
  count: number;
  p50: number;
  p90: number;
  p99: number;
  max: number;
}

export interface ChartDrawReview {
  days: number;
  files: number;
  /** Debug-build draws were left out (`--release-only`). */
  releaseOnly: boolean;
  /** Draws in the window from Debug builds, counted before any `--release-only`. */
  debugDraws: number;
  draws: ChartDraw[];
  byPath: Record<string, number>;
  reasons: [string, number][];
  drawMs: Record<string, Stats>;
  engine: { runs: number; cold: number; engineMs: Stats };
  surfaces: [string, number][];
  sources: [string, number][];
  rows: [string, number][];
  marks: [string, number][];
}

function tag(record: unknown, key: string): string | undefined {
  const tags = (record as { tags?: unknown } | null)?.tags;
  if (typeof tags !== "object" || tags === null) return undefined;
  const value = (tags as Record<string, unknown>)[key];
  return typeof value === "string" ? value : undefined;
}

function numberField(record: unknown, key: string): number | undefined {
  const fields = (record as { fields?: unknown } | null)?.fields;
  if (typeof fields !== "object" || fields === null) return undefined;
  const value = (fields as Record<string, unknown>)[key];
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

function isDebugBuild(record: unknown): boolean {
  const client = (record as { client?: unknown } | null)?.client;
  return (
    typeof client === "object" &&
    client !== null &&
    (client as { debugBuild?: unknown }).debugBuild === true
  );
}

/**
 * Every stored `app.chart_draw` inside the window, and every engine run: an
 * `app.chart_load` drawn by the engine that says what its run cost (builds before
 * `engine_ms` say nothing, so they are not runs here).
 */
export function readChartEvents(
  telemetryDir: string,
  cutoffMs: number,
): { draws: ChartDraw[]; engineRuns: EngineRun[]; files: number } {
  let files: string[] = [];
  try {
    files = readdirSync(telemetryDir).filter(
      (file) => file.startsWith("app-events-") && file.endsWith(".jsonl"),
    );
  } catch {
    return { draws: [], engineRuns: [], files: 0 };
  }
  const draws: ChartDraw[] = [];
  const engineRuns: EngineRun[] = [];
  let read = 0;
  for (const file of files.sort()) {
    read += 1;
    for (const line of readFileSync(join(telemetryDir, file), "utf8").split("\n")) {
      if (!line.trim()) continue;
      let record: unknown;
      try {
        record = JSON.parse(line);
      } catch {
        continue;
      }
      const { name, ts } = (record ?? {}) as { name?: unknown; ts?: unknown };
      if (typeof ts !== "number" || ts < cutoffMs) continue;
      if (name === CHART_LOAD_EVENT) {
        const engineMs = numberField(record, "engine_ms");
        if (tag(record, "result") !== "engine" || engineMs === undefined) continue;
        engineRuns.push({
          ts,
          engineMs,
          cold: numberField(record, "cold") === 1,
          debug: isDebugBuild(record),
        });
        continue;
      }
      if (name !== CHART_DRAW_EVENT) continue;
      const path = tag(record, "draw_path");
      if (!path || !(DRAW_PATHS as readonly string[]).includes(path)) continue;
      draws.push({
        ts,
        path: path as DrawPath,
        surface: tag(record, "surface") ?? "unknown",
        source: tag(record, "chart_source") ?? "unknown",
        reason: tag(record, "fallback_reason"),
        drawMs: numberField(record, "draw_ms") ?? 0,
        rows: tag(record, "chart_rows"),
        marks: tag(record, "chart_marks"),
        debug: isDebugBuild(record),
      });
    }
  }
  return { draws, engineRuns, files: read };
}

function percentile(sorted: number[], fraction: number): number {
  if (sorted.length === 0) return 0;
  const index = Math.min(sorted.length - 1, Math.max(0, Math.ceil(fraction * sorted.length) - 1));
  return sorted[index]!;
}

export function stats(values: number[]): Stats {
  const sorted = [...values].sort((a, b) => a - b);
  return {
    count: sorted.length,
    p50: percentile(sorted, 0.5),
    p90: percentile(sorted, 0.9),
    p99: percentile(sorted, 0.99),
    max: sorted.at(-1) ?? 0,
  };
}

function tally(
  draws: ChartDraw[],
  of: (draw: ChartDraw) => string | undefined,
): [string, number][] {
  const counts = new Map<string, number>();
  for (const draw of draws) {
    const key = of(draw) ?? "unknown";
    counts.set(key, (counts.get(key) ?? 0) + 1);
  }
  return [...counts].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]));
}

/** The window's chart draws and engine runs, summarised; `releaseOnly` leaves Debug builds out. */
export function buildChartDrawReview(options: {
  dataDir: string;
  days: number;
  now?: number;
  releaseOnly?: boolean;
}): ChartDrawReview {
  const cutoffMs = (options.now ?? Date.now()) - options.days * 24 * 60 * 60 * 1000;
  const read = readChartEvents(join(options.dataDir, "diagnostics", "telemetry"), cutoffMs);
  const releaseOnly = options.releaseOnly === true;
  const kept = <T extends { debug: boolean }>(records: T[]): T[] =>
    releaseOnly ? records.filter((record) => !record.debug) : records;
  const draws = kept(read.draws);
  const engine = kept(read.engineRuns);
  return {
    days: options.days,
    files: read.files,
    releaseOnly,
    debugDraws: read.draws.filter((draw) => draw.debug).length,
    draws,
    byPath: Object.fromEntries(
      DRAW_PATHS.map((path) => [path, draws.filter((draw) => draw.path === path).length]),
    ),
    reasons: tally(
      draws.filter((draw) => draw.path === "card"),
      (draw) => draw.reason,
    ),
    drawMs: Object.fromEntries([
      ["all", stats(draws.map((draw) => draw.drawMs))],
      ...DRAW_PATHS.map((path) => [
        path,
        stats(draws.filter((draw) => draw.path === path).map((draw) => draw.drawMs)),
      ]),
    ]),
    engine: {
      runs: engine.length,
      cold: engine.filter((run) => run.cold).length,
      engineMs: stats(engine.map((run) => run.engineMs)),
    },
    surfaces: tally(draws, (draw) => draw.surface),
    sources: tally(draws, (draw) => draw.source),
    rows: tally(draws, (draw) => draw.rows),
    marks: tally(draws, (draw) => draw.marks),
  };
}

function ms(value: number): string {
  return value >= 1000 ? `${(value / 1000).toFixed(1)} s` : `${Math.round(value)} ms`;
}

function share(count: number, total: number): string {
  return total === 0 ? "—" : `${((count / total) * 100).toFixed(1)}%`;
}

function table(rows: string[][], headers: string[]): string[] {
  const widths = headers.map((header, column) =>
    Math.max(header.length, ...rows.map((row) => row[column]!.length)),
  );
  const line = (cells: string[]) =>
    cells
      .map((cell, column) => cell.padEnd(widths[column]!))
      .join("  ")
      .trimEnd();
  return [line(headers), ...rows.map(line)];
}

/** The report a person reads. */
export function formatChartDrawReview(review: ChartDrawReview): string[] {
  const total = review.draws.length;
  const out = [
    `${CHART_DRAW_EVENT}: ${total} chart draws in the last ${review.days} days (${review.files} event files)`,
    review.releaseOnly
      ? `  Release builds only: ${review.debugDraws} draws from Debug builds left out`
      : `  ${review.debugDraws} of them from Debug builds (simulators, tests; ${share(review.debugDraws, total)}); --release-only leaves them out`,
  ];
  if (total === 0) {
    out.push("", "No chart draws in this window.");
    return out;
  }

  out.push("", "By path");
  out.push(
    ...table(
      DRAW_PATHS.map((path) => {
        const count = review.byPath[path] ?? 0;
        return [path, String(count), share(count, total)];
      }),
      ["path", "draws", "share"],
    ),
  );

  const cards = review.byPath.card ?? 0;
  if (cards > 0) {
    out.push("", `Fallback reasons (${cards} cards)`);
    out.push(
      ...table(
        review.reasons
          .slice(0, 12)
          .map(([reason, count]) => [reason, String(count), share(count, cards)]),
        ["reason", "cards", "share"],
      ),
    );
  }

  out.push("", "Draw time");
  out.push(
    ...table(
      Object.entries(review.drawMs).map(([path, value]) => [
        path,
        String(value.count),
        ms(value.p50),
        ms(value.p90),
        ms(value.p99),
        ms(value.max),
      ]),
      ["path", "draws", "p50", "p90", "p99", "max"],
    ),
  );

  if (review.engine.runs > 0) {
    const { engineMs } = review.engine;
    out.push("", `Engine (${CHART_LOAD_EVENT}, once per run)`);
    out.push(
      `  engine time: ${engineMs.count} runs, p50 ${ms(engineMs.p50)}, p90 ${ms(engineMs.p90)}, max ${ms(engineMs.max)}`,
    );
    out.push(
      `  cold context: ${review.engine.cold} of ${review.engine.runs} (${share(review.engine.cold, review.engine.runs)})`,
    );
  }

  out.push("", "Where and what");
  for (const [label, entries] of [
    ["surface", review.surfaces],
    ["fence", review.sources],
    ["rows", review.rows],
    ["marks", review.marks],
  ] as const) {
    out.push(
      ...table(
        entries
          .slice(0, 8)
          .map(([value, count]) => [label, value, String(count), share(count, total)]),
        ["by", "value", "draws", "share"],
      ),
    );
  }
  return out;
}

function usage(): string {
  return [
    "Usage: bun server/scripts/chart-draw-review.ts [--days N] [--data-dir PATH] [--release-only] [--json]",
    "",
    "Prints how chart blocks were drawn (native, engine, or card), the top",
    "fallback reasons, and draw-time percentiles over N days (default 7).",
    "--release-only leaves out Debug builds (simulators, tests, install --debug).",
  ].join("\n");
}

function parseArgs(
  argv: string[],
): { days: number; dataDir: string; json: boolean; releaseOnly: boolean } | null {
  const options = {
    days: 7,
    dataDir: resolve(process.env.OPPI_DATA_DIR ?? join(homedir(), ".config", "oppi")),
    json: false,
    releaseOnly: false,
  };
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === "--help" || arg === "-h") return null;
    if (arg === "--json") {
      options.json = true;
      continue;
    }
    if (arg === "--release-only") {
      options.releaseOnly = true;
      continue;
    }
    if (arg === "--days" || arg === "--data-dir") {
      const value = argv[++index];
      if (!value || value.startsWith("--")) throw new Error(`Missing value for ${arg}`);
      if (arg === "--days") {
        const days = Number(value);
        if (!Number.isFinite(days) || days <= 0)
          throw new Error(`--days must be a positive number: ${value}`);
        options.days = days;
      } else {
        options.dataDir = resolve(value);
      }
      continue;
    }
    throw new Error(`Unknown argument: ${arg}`);
  }
  return options;
}

function main(): void {
  let options: ReturnType<typeof parseArgs>;
  try {
    options = parseArgs(process.argv.slice(2));
  } catch (error) {
    console.error(error instanceof Error ? error.message : String(error));
    console.error(usage());
    process.exit(1);
  }
  if (!options) {
    console.log(usage());
    return;
  }
  if (!existsSync(join(options.dataDir, "diagnostics", "telemetry"))) {
    console.error(`No telemetry directory: ${join(options.dataDir, "diagnostics", "telemetry")}`);
    process.exit(1);
  }
  const review = buildChartDrawReview(options);
  if (options.json) {
    const { draws: _draws, ...rest } = review;
    console.log(JSON.stringify(rest, null, 2));
    return;
  }
  console.log(formatChartDrawReview(review).join("\n"));
}

if (import.meta.main) main();
