import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { arch, platform } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { beforeEach, describe, expect, it, vi } from "vitest";

import { bindOppiHost, type OppiDurableHost } from "../src/durable-extension-api.js";
import {
  readServerMetricsWindow,
  type OppiServerMetricsHost,
  type ServerResourceRecord,
} from "../src/server-metrics-history.js";
import { SourceReader, type SourceReply } from "../src/source-reads.js";
import type { HostedSource } from "../src/sources.js";
import { telemetryEventFileName } from "../src/telemetry/event-writer.js";
import { SERVER_METRICS_DOCUMENT } from "../plugins/metrics-screen/document.js";
import { metricsNow, metricsSeries, platformName } from "../plugins/metrics-screen/sources.js";
import { makeTempDir } from "./harness/temp-dir.js";

const MINUTE = 60_000;
const NOW = Date.UTC(2026, 10, 28, 12, 7, 30);

/** The sampler over real event files in a temp folder, as the server serves it to plugins. */
const sampler = { enabled: true, dir: "", latest: null as ServerResourceRecord | null };
const metricsHost: OppiServerMetricsHost = {
  intervalMs: 30_000,
  serverStartedAt: NOW - 60 * MINUTE,
  isEnabled: () => sampler.enabled,
  latestSample: () => sampler.latest,
  window: (window) => readServerMetricsWindow(sampler.dir, window),
  setEnabled: () => undefined,
};
bindOppiHost({
  files: { internalUrls: {} },
  mcp: () => undefined,
  skills: () => undefined,
  serverMetrics: () => metricsHost,
} as unknown as OppiDurableHost);

/** Each test's sources, as one load of the plugin makes them: `metrics/now` keeps its peaks. */
let SOURCES: HostedSource[] = [];

/** One `server.resources` event, as the sampler writes it. */
function event(ts: number, fields: Record<string, number>): string {
  return JSON.stringify({ v: 2, name: "server.resources", ts, fields });
}

function writeSamples(samples: [ts: number, fields: Record<string, number>][]): void {
  const byFile = new Map<string, string[]>();
  for (const [ts, fields] of samples) {
    const file = telemetryEventFileName("server", ts);
    byFile.set(file, [...(byFile.get(file) ?? []), event(ts, fields)]);
  }
  for (const [file, lines] of byFile)
    writeFileSync(join(sampler.dir, file), lines.join("\n") + "\n");
}

function read(path: string, reader = new SourceReader()): Promise<SourceReply> {
  const url = new URL(`http://localhost${path}`);
  const [, , source = "", file = ""] = url.pathname.split("/");
  return reader.read(SOURCES, {
    source,
    file,
    query: url.searchParams,
    pathBytes: Buffer.byteLength(path),
  });
}

const rows = (reply: SourceReply): string[][] =>
  (reply.body ?? "")
    .trim()
    .split("\n")
    .map((line) => line.split(","));

beforeEach(() => {
  vi.useFakeTimers({ toFake: ["Date"], now: NOW });
  SOURCES = [metricsSeries, metricsNow()].map((definition) => ({
    definition: definition as HostedSource["definition"],
    extension: "server-telemetry",
  }));
  sampler.enabled = true;
  sampler.dir = makeTempDir("oppi-metrics-sources-");
  mkdirSync(sampler.dir, { recursive: true });
  sampler.latest = {
    ts: NOW,
    cpu: { user: 2, system: 1, total: 3 },
    memory: { heapUsed: 120, heapTotal: 180, rss: 312, external: 4 },
    sessions: { busy: 1, ready: 3, starting: 0, total: 4, peak: 6 },
    wsConnections: 12,
    eventLoop: { p50: 1, p95: 2, p99: 3, max: 9 },
    host: {
      scope: "host",
      cpu: 8,
      cpuCores: 32,
      load1: 16.31,
      memUsed: 256 * 1024,
      memTotal: 512 * 1024,
      diskUsed: 950 * 1024,
      diskTotal: 1000 * 1024,
      gpuBusy: 61,
      gpuCores: 40,
      gpuMemUsed: 19,
    },
  };
  return () => vi.useRealTimers();
});

describe("metrics/series", () => {
  it("buckets the sampler's events for the range and period asked, in display units", async () => {
    writeSamples([
      [NOW - 9 * MINUTE, { host_cpu_pct: 10, host_mem_used_mb: 128 * 1024, sessions_total: 2 }],
      [NOW - 8.5 * MINUTE, { host_cpu_pct: 30, host_mem_used_mb: 128 * 1024, sessions_total: 5 }],
      [NOW - 2 * MINUTE, { host_cpu_pct: 50, rss_mb: 300.126, ws_connections: 7 }],
    ]);
    const reply = await read("/data-sources/metrics/series.csv?range=1h&period=5m");
    expect(reply.status).toBe(200);
    const table = rows(reply);
    expect(table[0]).toEqual([
      "t",
      "host_cpu",
      "gpu",
      "memory_gb",
      "memory_pct",
      "disk_gb",
      "disk_pct",
      "cpu",
      "rss_mb",
      "heap_mb",
      "sessions",
      "connections",
    ]);
    // An hour of 5-minute buckets from a boundary, the last one holding now.
    expect(table).toHaveLength(1 + 13);
    expect(table[1]?.[0]).toBe("2026-11-28T11:05:00.000Z");
    expect(table.at(-1)?.[0]).toBe("2026-11-28T12:05:00.000Z");
    // 11:55: the mean of two samples, memory as GB and as a share of the machine's 512 GB, and
    // the sessions' peak.
    expect(table.find((row) => row[0] === "2026-11-28T11:55:00.000Z")).toEqual([
      "2026-11-28T11:55:00.000Z",
      "20",
      "",
      "128",
      "25",
      "",
      "",
      "",
      "",
      "",
      "5",
      "",
    ]);
    expect(table.at(-1)).toEqual([
      "2026-11-28T12:05:00.000Z",
      "50",
      "",
      "",
      "",
      "",
      "",
      "",
      "300.13",
      "",
      "",
      "7",
    ]);
    // A bucket without samples is a row of empty cells: a gap in the line.
    expect(table[1]?.slice(1).every((cell) => cell === "")).toBe(true);
    // Fresh until the period passes.
    expect(reply.headers["Cache-Control"]).toBe("private, max-age=300");
  });

  it("picks the page's buckets for auto, and stays fresh for one sampler interval at least", async () => {
    const hour = await read("/data-sources/metrics/series.csv?range=1h");
    expect(rows(hour)).toHaveLength(1 + 61);
    expect(hour.headers["Cache-Control"]).toBe("private, max-age=60");
    const day = await read(
      "/data-sources/metrics/series.csv?default.range=24h&default.period=auto",
    );
    expect(rows(day)).toHaveLength(1 + 289);
    expect(day.headers["Cache-Control"]).toBe("private, max-age=300");
    // Before this run's first sample the machine's totals are unknown, so the shares are
    // empty: such an answer is asked again soon, not kept for a period.
    sampler.latest = null;
    const early = await read("/data-sources/metrics/series.csv?range=24h");
    expect(early.headers["Cache-Control"]).toBe("private, max-age=5");
  });

  it("reads an earlier window for shift and lays it over now", async () => {
    writeSamples([[NOW - 7 * 24 * 60 * MINUTE - 2 * MINUTE, { host_cpu_pct: 77 }]]);
    const table = rows(await read("/data-sources/metrics/series.csv?range=1h&period=5m&shift=7d"));
    expect(table.at(-1)?.slice(0, 2)).toEqual(["2026-11-28T12:05:00.000Z", "77"]);
  });

  it("refuses in words: sampling off, a range past a month, a period it does not offer", async () => {
    const error = async (path: string) =>
      (JSON.parse((await read(path)).body ?? "{}") as { error: { code: string; message: string } })
        .error;
    expect(await error("/data-sources/metrics/series.csv?range=1y")).toEqual({
      code: "refused",
      message: "range 1y: at most 30d",
    });
    expect((await error("/data-sources/metrics/series.csv?period=10m")).message).toBe(
      'metrics/series: period is "10m"; choose auto, 1m, 5m, 30m or 2h',
    );
    sampler.enabled = false;
    for (const path of ["/data-sources/metrics/series.csv", "/data-sources/metrics/now.csv"])
      expect(await error(path)).toEqual({
        code: "refused",
        message: "Sampling is off. Turn it on in Server Settings.",
      });
  });
});

describe("metrics/now", () => {
  it("answers the latest sample in words, warning near a limit, without a GPU row where there is none", async () => {
    const reply = await read("/data-sources/metrics/now.csv");
    expect(reply.headers["Cache-Control"]).toBe("private, max-age=30");
    // No history yet: the sample now is the range's peak.
    expect(rows(reply)).toEqual([
      ["key", "value", "detail", "tone"],
      ["CPU", "8%", "32 cores · load 16.31 · peak 8%", "neutral"],
      ["GPU", "61%", "40 cores · 19 MB in use · peak 61%", "neutral"],
      ["Memory", "256 GB of 512 GB", "50% used", "neutral"],
      ["Disk", "950 GB of 1000 GB", "50.0 GB free · data directory volume", "warning"],
      ["Oppi CPU", "3%", "share of one core · peak 3%", "neutral"],
      ["Oppi Memory", "312 MB RSS", "heap 120 MB of 180 MB", "neutral"],
      [
        "Sessions",
        "4 active · 1 busy",
        `12 connections · up 1h 0m · ${platformName(platform(), arch())}`,
        "neutral",
      ],
    ]);

    sampler.latest = {
      ...sampler.latest!,
      host: {
        scope: "container",
        cpu: 95,
        cpuCores: 2,
        cpuLimited: true,
        memUsed: 3 * 1024,
        memTotal: 4 * 1024,
        memLimited: true,
      },
    };
    expect(rows(await read("/data-sources/metrics/now.csv"))[2]).toEqual([
      "Memory",
      "3.0 GB of 4.0 GB",
      "75% used of the container limit · excluding file cache",
      "neutral",
    ]);
    sampler.latest = { ...sampler.latest!, host: { scope: "container", cpu: 95, cpuCores: 2 } };
    expect(rows(await read("/data-sources/metrics/now.csv")).map((row) => row[0])).toEqual([
      "key",
      "CPU",
      "Oppi CPU",
      "Oppi Memory",
      "Sessions",
    ]);
    expect(rows(await read("/data-sources/metrics/now.csv"))[1]).toEqual([
      "CPU",
      "95%",
      "2 cores · peak 95%",
      "warning",
    ]);
  });

  it("names each reading's peak over the document's range, read again once its period passes", async () => {
    writeSamples([
      [NOW - 3 * 60 * MINUTE, { host_cpu_pct: 47 }],
      [NOW - 30 * MINUTE, { host_gpu_pct: 90 }],
      [NOW - 3 * 24 * 60 * MINUTE, { cpu_total_pct: 150 }],
    ]);
    const details = async (path: string) =>
      Object.fromEntries(rows(await read(path)).map(([key, , detail]) => [key, detail]));

    // The range control's value feeds `range`, as it does every source of the page.
    const week = await details(
      "/data-sources/metrics/now.csv?default.range=7d&default.period=auto",
    );
    expect(week.CPU).toBe("32 cores · load 16.31 · peak 47%");
    expect(week.GPU).toBe("40 cores · 19 MB in use · peak 90%");
    expect(week["Oppi CPU"]).toBe("share of one core · peak 150%");
    const day = await details("/data-sources/metrics/now.csv");
    expect(day.CPU).toBe("32 cores · load 16.31 · peak 47%");
    expect(day["Oppi CPU"]).toBe("share of one core · peak 3%");
    // An hour holds no sample above now's CPU: the sample now is the peak.
    const hour = await details("/data-sources/metrics/now.csv?range=1h");
    expect(hour.CPU).toBe("32 cores · load 16.31 · peak 8%");
    expect(hour.GPU).toBe("40 cores · 19 MB in use · peak 90%");

    // A day's peaks are its 5-minute rows': a later sample shows once that period has passed.
    writeSamples([
      [NOW - 3 * 60 * MINUTE, { host_cpu_pct: 47 }],
      [NOW - 30 * MINUTE, { host_gpu_pct: 90 }],
      [NOW - 3 * 24 * 60 * MINUTE, { cpu_total_pct: 150 }],
      [NOW - MINUTE, { host_cpu_pct: 99 }],
    ]);
    expect((await details("/data-sources/metrics/now.csv")).CPU).toBe(
      "32 cores · load 16.31 · peak 47%",
    );
    vi.setSystemTime(NOW + 5 * MINUTE);
    expect((await details("/data-sources/metrics/now.csv")).CPU).toBe(
      "32 cores · load 16.31 · peak 99%",
    );

    expect(
      JSON.parse((await read("/data-sources/metrics/now.csv?range=1y")).body ?? "{}").error,
    ).toEqual({ code: "refused", message: "range 1y: at most 30d" });
  });

  it("answers no rows, to ask again soon, before the first sample", async () => {
    sampler.latest = null;
    const reply = await read("/data-sources/metrics/now.csv");
    expect(reply.body).toBe("key,value,detail,tone\n");
    expect(reply.headers["Cache-Control"]).toBe("private, max-age=5");
  });
});

describe("Server Metrics as a document", () => {
  it("passes check-view: every chart is native, and every field is a column of its source", () => {
    const folder = makeTempDir("oppi-metrics-document-");
    const file = join(folder, "server-metrics.view.md");
    writeFileSync(file, SERVER_METRICS_DOCUMENT);
    const script = fileURLToPath(new URL("../../scripts/vega-lite/check-view.ts", import.meta.url));
    // No server answers here: the checker leaves the source paths unchecked, with a warning.
    const output = execFileSync("bun", [script, file, "--json"], {
      encoding: "utf8",
      env: { ...process.env, OPPI_DATA_DIR: join(folder, "no-server") },
    });
    const report = JSON.parse(output) as {
      blocks: { kind?: string; verdict: string; outside: string[] }[];
    };
    const charts = report.blocks.filter((block) => block.verdict !== undefined);
    expect(charts.filter((block) => block.verdict !== "ok")).toEqual([]);
    // Fields against the sources' own declarations, which the checker needs a server for.
    const columns = new Set(Object.keys(metricsSeries.columns));
    const fields = [...SERVER_METRICS_DOCUMENT.matchAll(/"field":"([a-z_]+)"/g)].map((m) => m[1]!);
    const folded = new Set(["memory", "mb", "activity", "count"]);
    expect(fields.filter((field) => !columns.has(field) && !folded.has(field))).toEqual([]);
    for (const [, list] of SERVER_METRICS_DOCUMENT.matchAll(/"fold":\[([^\]]+)\]/g))
      for (const column of JSON.parse(`[${list}]`) as string[])
        expect(columns.has(column), column).toBe(true);
  });

  it("leads each chart with its row of the latest sample", async () => {
    const headlines = [
      ...SERVER_METRICS_DOCUMENT.matchAll(
        /"usermeta":\{"headline":\{"url":"([^"]+)","key":"([^"]+)"\}\}/g,
      ),
    ];
    expect(new Set(headlines.map((match) => match[1]))).toEqual(
      new Set(["datasource:metrics/now.csv"]),
    );
    // Every key is a row the source answers; a chart whose row is missing shows a dash.
    const keys = rows(await read("/data-sources/metrics/now.csv")).map((row) => row[0]);
    expect(headlines.map((match) => match[2])).toEqual(keys.slice(1));
  });
});
