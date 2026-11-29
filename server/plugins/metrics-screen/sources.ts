// Server Metrics as live-document sources: the sampler's history bucketed for whatever range,
// period and shift a document asks (`metrics/series`), and its latest sample as headline values
// with each reading's peak over the range (`metrics/now`): the rows of a stats block, or a
// chart's headline. A document charts them with `source:metrics/series.csv` (`document.ts`);
// nothing here knows the page that draws them.
import { arch, platform } from "node:os";
import {
  defineDataSource,
  oppiHost,
  DataSourceError,
  timeWindow,
  type DataSourceDefinition,
  type OppiServerMetricsHost,
} from "oppi/v1";
import { obj, oneOf, opt, str } from "oppi/v1/schema";

/** Bucket widths; `auto` over 360 rows gives 1h → 1m, 24h → 5m, 7d → 30m, 30d → 2h. */
const PERIODS = ["1m", "5m", "30m", "2h"] as const;

/** How a source reads a range: the series' own buckets, so a peak is of the rows a chart draws. */
const WINDOW = { periods: PERIODS, points: 360, maxRange: "30d" } as const;

function sampler(): OppiServerMetricsHost {
  const host = oppiHost().serverMetrics();
  // The words a block shows in place of its chart.
  if (!host?.isEnabled())
    throw new DataSourceError("Sampling is off. Turn it on in Server Settings.");
  return host;
}

const round = (value: number | null | undefined, scale = 1): number | null =>
  value === null || value === undefined ? null : Math.round((value / scale) * 100) / 100;

const share = (value: number | null | undefined, total: number | undefined): number | null =>
  value === null || value === undefined || !total ? null : round((value / total) * 100);

export const metricsSeries = defineDataSource({
  name: "metrics/series",
  description:
    "This server's resource samples, one row per period. A period without samples has empty cells.",
  params: obj({
    range: opt(str({ default: "24h", maxLength: 8, description: "How far back: 1h to 30d." })),
    period: opt(oneOf(["auto", ...PERIODS], { default: "auto", description: "Bucket width." })),
    shift: opt(str({ maxLength: 8, description: "Read this much earlier, laid over now: 7d." })),
  }),
  columns: {
    t: "Period start, UTC ISO time",
    host_cpu: "Host CPU, % (mean)",
    gpu: "GPU busy, % (mean); empty on a host without a readable GPU",
    memory_gb: "Host memory in use, GB (mean)",
    memory_pct: "Host memory in use, % of total",
    disk_gb: "Data volume in use, GB",
    disk_pct: "Data volume in use, % of total",
    cpu: "Oppi server CPU, % of one core (mean)",
    rss_mb: "Oppi server RSS, MB (mean)",
    heap_mb: "Oppi server heap in use, MB (mean)",
    sessions: "Sessions, peak in the period",
    connections: "WebSocket connections, peak in the period",
  },
  // A month of daily files, read one at a time.
  timeoutMs: 15_000,
  async read(params) {
    const host = sampler();
    const window = timeWindow(params, WINDOW);
    const history = await host.window({
      from: window.from,
      to: window.to,
      bucketMs: window.periodMs,
    });
    const s = history.series;
    // The totals are the machine's now: memory and disk as a share of them keep a fixed axis.
    const total = host.latestSample()?.host;
    const rows = history.ts.map((ts, i) => ({
      t: new Date(ts + window.shiftMs).toISOString(),
      host_cpu: round(s.hostCpu.avg[i]),
      gpu: round(s.gpuBusy.avg[i]),
      memory_gb: round(s.memUsed.avg[i], 1024),
      memory_pct: share(s.memUsed.avg[i], total?.memTotal),
      disk_gb: round(s.diskUsed.avg[i], 1024),
      disk_pct: share(s.diskUsed.avg[i], total?.diskTotal),
      cpu: round(s.cpu.avg[i]),
      rss_mb: round(s.rss.avg[i]),
      heap_mb: round(s.heapUsed.avg[i]),
      sessions: s.sessions.max[i] ?? null,
      connections: s.wsConnections.max[i] ?? null,
    }));
    // Worth asking again once the sampler has written, or a bucket has passed. Before the
    // first sample of this run the totals are unknown, so the shares are: ask again soon.
    return { rows, maxAge: total ? Math.max(host.intervalMs, window.periodMs) / 1000 : 5 };
  },
});

// ---------------------------------------------------------------------------------------------
// Words
// ---------------------------------------------------------------------------------------------

const percent = (value: number): string => `${Math.round(value)}%`;

function cores(value: number): string {
  const number = Number.isInteger(value) ? String(value) : value.toFixed(1);
  return value === 1 ? "1 core" : `${number} cores`;
}

/** Server values are MB (1024²); shown as MB, GB, or TB. */
function megabytes(value: number): string {
  if (value >= 1024 * 1024) return `${(value / 1024 / 1024).toFixed(1)} TB`;
  if (value >= 1024) {
    const gb = value / 1024;
    return gb >= 100 ? `${Math.round(gb)} GB` : `${gb.toFixed(1)} GB`;
  }
  return `${Math.round(value)} MB`;
}

function duration(seconds: number): string {
  const minutes = Math.floor(Math.max(0, seconds) / 60);
  if (minutes < 60) return `${minutes}m`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours}h ${minutes % 60}m`;
  return `${Math.floor(hours / 24)}d ${hours % 24}h`;
}

export function platformName(platform: string, arch: string): string {
  const name =
    { darwin: "macOS", linux: "Linux", win32: "Windows" }[platform as "darwin"] ?? platform;
  return `${name} ${arch}`;
}

// ---------------------------------------------------------------------------------------------
// metrics/now
// ---------------------------------------------------------------------------------------------

/** The readings whose headline names their peak over the range. */
interface Peaks {
  readonly hostCpu?: number;
  readonly gpu?: number;
  readonly cpu?: number;
}

/** The highest of a series' bucket peaks; a bucket without samples is skipped. */
const highest = (values: readonly (number | null)[]): number | undefined => {
  let top: number | undefined;
  for (const value of values) if (value !== null && (top === undefined || value > top)) top = value;
  return top;
};

/**
 * Each range's peaks, read once per period of its `metrics/series` rows, so a month of daily
 * files is read once every 2 h rather than at every sample. A peak is then as old as the rows a
 * chart draws; the latest sample is in the range too, so `now` raises it at once.
 */
function rangePeaks(): (host: OppiServerMetricsHost, params: { range?: string }) => Promise<Peaks> {
  const kept = new Map<string, { until: number; peaks: Promise<Peaks> }>();
  return (host, params) => {
    const window = timeWindow(params, WINDOW);
    const key = String(params.range);
    const now = Date.now();
    // A document may ask any range: keep only the ones still fresh.
    for (const [range, entry] of kept) if (entry.until <= now) kept.delete(range);
    const hit = kept.get(key);
    if (hit) return hit.peaks;
    const peaks = host
      .window({ from: window.from, to: window.to, bucketMs: window.periodMs })
      .then(({ series }) => ({
        hostCpu: highest(series.hostCpu.max),
        gpu: highest(series.gpuBusy.max),
        cpu: highest(series.cpu.max),
      }));
    const entry = { until: now + Math.max(host.intervalMs, window.periodMs), peaks };
    kept.set(key, entry);
    // A read that failed is asked again on the next one.
    peaks.catch(() => {
      if (kept.get(key) === entry) kept.delete(key);
    });
    return peaks;
  };
}

/** A value at or past this share of its total reads as a warning. */
const HIGH = 90;
const tone = (value: number | undefined): string =>
  value !== undefined && value >= HIGH ? "warning" : "neutral";

/**
 * `metrics/now`, with its own kept peaks: the plugin makes one per load. Its `range` is a
 * document's range control, so each headline's peak follows the range its chart draws.
 */
export function metricsNow(): DataSourceDefinition<{ range?: string }> {
  const peaksOf = rangePeaks();
  return defineDataSource({
    name: "metrics/now",
    description:
      "This server's latest sample as headline values, with a reading's peak over the range: a stats block's rows, or a chart's headline by key.",
    params: obj({
      range: opt(
        str({
          default: "24h",
          maxLength: 8,
          description: "The range a reading's peak is of: 1h to 30d.",
        }),
      ),
    }),
    columns: {
      key: "What is measured",
      value: "Now",
      detail: "What else to know, with the range's peak",
      tone: "neutral or warning",
    },
    // A month of daily files, read one at a time, once per period (`rangePeaks`).
    timeoutMs: 15_000,
    async read(params) {
      const host = sampler();
      const latest = host.latestSample();
      if (!latest) return { rows: [], maxAge: 5 };
      const peaks = await peaksOf(host, params);
      const h = latest.host;
      const words = (...parts: (string | false | undefined)[]): string =>
        parts.filter(Boolean).join(" · ");
      /** The range's peak, which the sample now can only raise. */
      const peak = (kept: number | undefined, now: number | undefined): string | false => {
        const top = kept === undefined ? now : now === undefined ? kept : Math.max(kept, now);
        return top !== undefined && `peak ${percent(top)}`;
      };
      const rows: { key: string; value: string; detail: string; tone: string }[] = [];
      if (h?.cpu !== undefined)
        rows.push({
          key: "CPU",
          value: percent(h.cpu),
          detail: words(
            h.cpuCores !== undefined && `${cores(h.cpuCores)}${h.cpuLimited ? " limit" : ""}`,
            h.load1 !== undefined && `load ${h.load1.toFixed(2)}`,
            peak(peaks.hostCpu, h.cpu),
          ),
          tone: tone(h.cpu),
        });
      // A host with no readable GPU (Linux, a container) has no GPU row.
      if (h?.gpuBusy !== undefined)
        rows.push({
          key: "GPU",
          value: percent(h.gpuBusy),
          detail: words(
            h.gpuCores !== undefined && cores(h.gpuCores),
            h.gpuMemUsed !== undefined && `${megabytes(h.gpuMemUsed)} in use`,
            peak(peaks.gpu, h.gpuBusy),
          ),
          tone: "neutral",
        });
      if (h?.memUsed !== undefined && h.memTotal)
        rows.push({
          key: "Memory",
          value: `${megabytes(h.memUsed)} of ${megabytes(h.memTotal)}`,
          detail: words(
            `${percent((h.memUsed / h.memTotal) * 100)} used${h.memLimited ? " of the container limit" : ""}`,
            h.scope === "container" && "excluding file cache",
          ),
          tone: tone((h.memUsed / h.memTotal) * 100),
        });
      if (h?.diskUsed !== undefined && h.diskTotal)
        rows.push({
          key: "Disk",
          value: `${megabytes(h.diskUsed)} of ${megabytes(h.diskTotal)}`,
          detail: `${megabytes(h.diskTotal - h.diskUsed)} free · data directory volume`,
          tone: tone((h.diskUsed / h.diskTotal) * 100),
        });
      const connections = `${latest.wsConnections} ${latest.wsConnections === 1 ? "connection" : "connections"}`;
      rows.push(
        {
          key: "Oppi CPU",
          value: percent(latest.cpu.total),
          detail: words("share of one core", peak(peaks.cpu, latest.cpu.total)),
          tone: "neutral",
        },
        {
          key: "Oppi Memory",
          value: `${megabytes(latest.memory.rss)} RSS`,
          detail: `heap ${megabytes(latest.memory.heapUsed)} of ${megabytes(latest.memory.heapTotal)}`,
          tone: "neutral",
        },
        {
          key: "Sessions",
          value: `${latest.sessions.total} active · ${latest.sessions.busy} busy`,
          detail: words(
            connections,
            `up ${duration((Date.now() - host.serverStartedAt) / 1000)}`,
            platformName(platform(), arch()),
          ),
          tone: "neutral",
        },
      );
      return { rows, maxAge: host.intervalMs / 1000 };
    },
  });
}
