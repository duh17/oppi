/**
 * History for the Server Metrics page, read from the `server.resources` events
 * in the daily server event files (`server-events-YYYY-MM-DD.jsonl`, one sample
 * every ~30s while sampling is on). Every range buckets those samples on
 * request; no derived files. Other server events in the same files are skipped.
 *
 * The page refreshes only the 1h and 24h ranges on a timer and reads one day
 * file at a time so the event loop gets turns between days.
 */

import { readFile } from "node:fs/promises";
import { join } from "node:path";

import { round2 } from "./metric-utils.js";
import { telemetryEventFileName } from "./telemetry/event-writer.js";

const RESOURCE_EVENT = "server.resources";
const RESOURCE_EVENT_MARKER = `"name":"${RESOURCE_EVENT}"`;

const MINUTE_MS = 60_000;
const HOUR_MS = 60 * MINUTE_MS;
const DAY_MS = 24 * HOUR_MS;

/** Series every point carries. Host series are absent before host sampling existed. */
export const SERVER_METRIC_SERIES = [
  "cpu",
  "rss",
  "heapUsed",
  "eventLoopP99",
  "sessions",
  "wsConnections",
  "hostCpu",
  "memUsed",
  "diskUsed",
  "gpuBusy",
] as const;
export type ServerMetricSeriesKey = (typeof SERVER_METRIC_SERIES)[number];

/** One sampler reading; the latest is served as `latest` by `GET /server/metrics`. */
export interface ServerResourceRecord {
  ts: number;
  cpu: { user: number; system: number; total: number };
  memory: { heapUsed: number; heapTotal: number; rss: number; external: number };
  sessions: { busy: number; ready: number; starting: number; total: number; peak: number };
  wsConnections: number;
  eventLoop: { p50: number; p95: number; p99: number; max: number };
  host?: HostRecord;
}

/**
 * Host readings, from the machine or from the container Oppi runs in.
 * `scope: "container"` means CPU and memory are the container's cgroup usage
 * against its limits, not the machine's. MB and percent.
 */
export interface HostRecord {
  scope: "host" | "container";
  /** Busy share of `cpuCores`, 0–100. */
  cpu?: number;
  /** CPUs available: the machine's, the container's CPU quota, or every CPU it may run on. */
  cpuCores?: number;
  /** True when `cpuCores` is a container's CPU quota. */
  cpuLimited?: boolean;
  /** Machine load average; omitted in a container, where it is the machine's. */
  load1?: number;
  memUsed?: number;
  /** Physical memory, or the container's memory limit. */
  memTotal?: number;
  /** True when `memTotal` is a container's memory limit, not the machine's memory. */
  memLimited?: boolean;
  diskUsed?: number;
  diskTotal?: number;
  /** GPU busy share of `gpuCores`, 0–100. Absent when the host has no readable GPU. */
  gpuBusy?: number;
  /** GPU cores, as the driver reports them; macOS exposes no per-core readings. */
  gpuCores?: number;
  /** System memory the GPU holds in use, MB. */
  gpuMemUsed?: number;
}

export const SERVER_METRICS_RANGES = {
  "1h": { durationMs: HOUR_MS, bucketMs: MINUTE_MS },
  "24h": { durationMs: DAY_MS, bucketMs: 5 * MINUTE_MS },
  "7d": { durationMs: 7 * DAY_MS, bucketMs: 30 * MINUTE_MS },
  "30d": { durationMs: 30 * DAY_MS, bucketMs: 2 * HOUR_MS },
} as const;
export type ServerMetricsRange = keyof typeof SERVER_METRICS_RANGES;

export function parseServerMetricsRange(raw: string | null): ServerMetricsRange | undefined {
  if (raw === null) return "24h";
  return Object.hasOwn(SERVER_METRICS_RANGES, raw) ? (raw as ServerMetricsRange) : undefined;
}

/** Columnar series: `avg[i]` and `max[i]` belong to `ts[i]`; null is a gap. */
export interface ServerMetricsSeries {
  avg: Array<number | null>;
  max: Array<number | null>;
}

/** Samples bucketed over one window. */
export interface ServerMetricsBuckets {
  bucketMs: number;
  /** Bucket start times, ms since epoch, oldest first. */
  ts: number[];
  series: Record<ServerMetricSeriesKey, ServerMetricsSeries>;
}

export interface ServerMetricsHistory extends ServerMetricsBuckets {
  range: ServerMetricsRange;
}

/** A window to bucket: `from` starts a bucket, `to` is its end (now, or earlier). */
export interface ServerMetricsWindow {
  from: number;
  to: number;
  bucketMs: number;
}

interface Stat {
  sum: number;
  max: number;
  n: number;
}
type Bucket = Partial<Record<ServerMetricSeriesKey, Stat>>;

/** `server.resources` field behind each series. */
const SERIES_FIELDS: Record<ServerMetricSeriesKey, string> = {
  cpu: "cpu_total_pct",
  rss: "rss_mb",
  heapUsed: "heap_used_mb",
  eventLoopP99: "event_loop_p99_ms",
  sessions: "sessions_total",
  wsConnections: "ws_connections",
  hostCpu: "host_cpu_pct",
  memUsed: "host_mem_used_mb",
  diskUsed: "host_disk_used_mb",
  gpuBusy: "host_gpu_pct",
};

interface ResourceSample {
  ts: number;
  fields: Record<string, unknown>;
}

function addSample(bucket: Bucket, sample: ResourceSample): void {
  for (const key of SERVER_METRIC_SERIES) {
    const value = sample.fields[SERIES_FIELDS[key]];
    if (typeof value !== "number" || !Number.isFinite(value)) continue;
    const stat = bucket[key];
    if (stat) {
      stat.sum += value;
      stat.max = Math.max(stat.max, value);
      stat.n++;
    } else {
      bucket[key] = { sum: value, max: value, n: 1 };
    }
  }
}

function bucketStart(ts: number, bucketMs: number): number {
  return Math.floor(ts / bucketMs) * bucketMs;
}

async function readResourceSamples(dir: string, day: number): Promise<ResourceSample[]> {
  let text: string;
  try {
    text = await readFile(join(dir, telemetryEventFileName("server", day)), "utf8");
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code === "ENOENT") return [];
    throw err;
  }
  const samples: ResourceSample[] = [];
  for (const line of text.split("\n")) {
    // Most lines are other server events; skip them before parsing.
    if (!line.includes(RESOURCE_EVENT_MARKER)) continue;
    try {
      const value = JSON.parse(line) as {
        v?: unknown;
        name?: unknown;
        ts?: unknown;
        fields?: unknown;
      };
      if (
        value.v === 2 &&
        value.name === RESOURCE_EVENT &&
        typeof value.ts === "number" &&
        typeof value.fields === "object" &&
        value.fields !== null
      ) {
        samples.push({ ts: value.ts, fields: value.fields as Record<string, unknown> });
      }
    } catch {
      // A torn final line from a crash mid-append; the rest of the file is fine.
    }
  }
  return samples;
}

export async function readServerMetricsHistory(
  dir: string,
  range: ServerMetricsRange,
  now: number = Date.now(),
): Promise<ServerMetricsHistory> {
  const spec = SERVER_METRICS_RANGES[range];
  const from = bucketStart(now - spec.durationMs, spec.bucketMs) + spec.bucketMs;
  return {
    range,
    ...(await readServerMetricsWindow(dir, { from, to: now, bucketMs: spec.bucketMs })),
  };
}

/**
 * The samples of one window, one bucket per `bucketMs` from the bucket holding `from` to the one
 * holding `to`: what a named range reads, and what the `metrics/series` source reads for any
 * range, period and shift a document asks for.
 */
export async function readServerMetricsWindow(
  dir: string,
  window: ServerMetricsWindow,
): Promise<ServerMetricsBuckets> {
  const spec = window;
  const firstBucket = bucketStart(window.from, spec.bucketMs);
  const lastBucket = bucketStart(window.to, spec.bucketMs);
  const buckets = new Map<number, Bucket>();

  // Files are UTC days; read every day the window touches, oldest first.
  for (let day = bucketStart(firstBucket, DAY_MS); day <= window.to; day += DAY_MS) {
    for (const sample of await readResourceSamples(dir, day)) {
      const start = bucketStart(sample.ts, spec.bucketMs);
      if (start < firstBucket || start > lastBucket) continue;
      let bucket = buckets.get(start);
      if (!bucket) {
        bucket = {};
        buckets.set(start, bucket);
      }
      addSample(bucket, sample);
    }
  }

  const ts: number[] = [];
  const series = Object.fromEntries(
    SERVER_METRIC_SERIES.map((key) => [key, { avg: [], max: [] } as ServerMetricsSeries]),
  ) as Record<ServerMetricSeriesKey, ServerMetricsSeries>;
  for (let start = firstBucket; start <= lastBucket; start += spec.bucketMs) {
    ts.push(start);
    const bucket = buckets.get(start);
    for (const key of SERVER_METRIC_SERIES) {
      const stat = bucket?.[key];
      series[key].avg.push(stat ? round2(stat.sum / stat.n) : null);
      series[key].max.push(stat ? stat.max : null);
    }
  }
  return { bucketMs: spec.bucketMs, ts, series };
}

/**
 * The sampler as built-in plugins reach it (`oppiHost().serverMetrics()`): the Server Metrics
 * screen reads the same switch, sample and history `GET /server/metrics` does, and writes its
 * data files into `folder`, under the server's data directory.
 */
export interface OppiServerMetricsHost {
  /** How often the sampler reads, in ms. */
  readonly intervalMs: number;
  /** When this server process started, ms since epoch. */
  readonly serverStartedAt: number;
  /** The folder a built-in screen keeps its data files in; it may not exist yet. */
  readonly folder: string;
  isEnabled(): boolean;
  latestSample(): ServerResourceRecord | null;
  history(range: ServerMetricsRange): Promise<ServerMetricsHistory>;
  /** The samples of any window, bucketed: what the `metrics/series` source reads. */
  window(window: ServerMetricsWindow): Promise<ServerMetricsBuckets>;
  /** Saves `serverMetrics.enabled` as Server Settings does, and starts or stops the sampler. */
  setEnabled(enabled: boolean): void;
}

/** The running server's sampler for plugins; one process-wide slot like the Skills one. */
let servedToPlugins: OppiServerMetricsHost | undefined;

export function serverMetricsForPlugins(): OppiServerMetricsHost | undefined {
  return servedToPlugins;
}

/**
 * Serves `sampler` (what `GET /server/metrics` reads) to plugins, with its screen folder under
 * the data directory. A save without a base revision cannot conflict: the last writer wins.
 */
export function serveServerMetricsToPlugins(
  sampler: Pick<OppiServerMetricsHost, "intervalMs" | "isEnabled" | "latestSample"> & {
    readonly telemetryDir: string;
    apply(patch: { enabled: boolean }, baseRevision: undefined): unknown;
  },
  serverStartedAt: number,
  folder: string,
): void {
  servedToPlugins = {
    intervalMs: sampler.intervalMs,
    serverStartedAt,
    folder,
    isEnabled: () => sampler.isEnabled(),
    latestSample: () => sampler.latestSample(),
    history: (range) => readServerMetricsHistory(sampler.telemetryDir, range),
    window: (window) => readServerMetricsWindow(sampler.telemetryDir, window),
    setEnabled: (enabled) => void sampler.apply({ enabled }, undefined),
  };
}
