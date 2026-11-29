// The Server Metrics screen's page, drawn from the server's resource sampler: the range, then the
// host's and the Oppi server's history as one Markdown document of ` ```vega-lite ` charts over a
// CSV the facet writes beside it (`server.ts`). One document, so every chart shares the `t`
// column and a scrub on one moves the others. Pure: tests read it directly and check its
// Markdown with `scripts/vega-lite/check-view.ts`.
import type {
  HostRecord,
  ServerMetricsHistory,
  ServerMetricsRange,
  ServerResourceRecord,
} from "../../src/server-metrics-history.js";
import type {
  ScreenPage,
  ScreenRow,
  ScreenSection,
  ScreenSidebarEntry,
} from "../../src/types/screens.js";
import { COLORS } from "./colors.js";
import { SERVER_METRICS_DOCUMENT } from "./document.js";

export const SERVER_METRICS_SCREEN_ID = "oppi.server-metrics";

/**
 * The entry the server serves but does not list: the app opens Server Metrics from its server
 * menu, never from the sidebar (`SidebarContribution.listed`).
 */
export const SERVER_METRICS_ENTRY: ScreenSidebarEntry = {
  id: SERVER_METRICS_SCREEN_ID,
  title: "Server Metrics",
  icon: "chart.bar",
  order: 90,
  scopes: ["server"],
};

export const RANGES: readonly { value: ServerMetricsRange; title: string; since: string }[] = [
  { value: "1h", title: "1h", since: "the last hour" },
  { value: "24h", title: "24h", since: "the last 24 hours" },
  { value: "7d", title: "7d", since: "the last 7 days" },
  { value: "30d", title: "30d", since: "the last 30 days" },
];

/** The range a page opens at. */
export const DEFAULT_RANGE: ServerMetricsRange = "24h";

/** Ranges whose page reads its history again each sampler interval; the longer ones on pull. */
export const LIVE_RANGES: ReadonlySet<ServerMetricsRange> = new Set(["1h", "24h"]);

/** The data file of a range, in the screen's folder. */
export const csvFileName = (range: ServerMetricsRange): string => `metrics-${range}.csv`;

/** What the page is drawn from. */
export interface MetricsRead {
  readonly range: ServerMetricsRange;
  readonly enabled: boolean;
  readonly intervalMs: number;
  readonly serverStartedAt: number;
  readonly now: number;
  readonly platform: string;
  readonly arch: string;
  readonly latest: ServerResourceRecord | null;
  /** The range's history; with `folder` and `rev`, once its CSV is written. */
  readonly history?: ServerMetricsHistory;
  readonly folder?: string;
  readonly rev?: string;
  /** Why the history could not be read or written. */
  readonly error?: string;
}

// ---------------------------------------------------------------------------------------------
// The CSV
// ---------------------------------------------------------------------------------------------

/** The CSV's columns: `t`, then one per series, in display units (%, GB, MB, counts). */
const COLUMNS = [
  "t",
  "host_cpu",
  "gpu",
  "memory_gb",
  "disk_gb",
  "cpu",
  "rss_mb",
  "heap_mb",
  "sessions",
  "connections",
] as const;

const round = (value: number): number => Math.round(value * 100) / 100;
const cell = (value: number | null | undefined, scale = 1): string =>
  value === null || value === undefined ? "" : String(round(value / scale));

/**
 * The history as one row per bucket. An empty cell is a bucket without samples (the server was
 * down, or sampling off), which a line draws as a break. Sessions and connections are each
 * bucket's peak, every other series its mean.
 */
export function metricsCsv(history: ServerMetricsHistory): string {
  const { series } = history;
  const lines = [COLUMNS.join(",")];
  history.ts.forEach((ts, i) => {
    lines.push(
      [
        new Date(ts).toISOString(),
        cell(series.hostCpu.avg[i]),
        cell(series.gpuBusy.avg[i]),
        cell(series.memUsed.avg[i], 1024),
        cell(series.diskUsed.avg[i], 1024),
        cell(series.cpu.avg[i]),
        cell(series.rss.avg[i]),
        cell(series.heapUsed.avg[i]),
        cell(series.sessions.max[i]),
        cell(series.wsConnections.max[i]),
      ].join(","),
    );
  });
  return lines.join("\n") + "\n";
}

// ---------------------------------------------------------------------------------------------
// Words
// ---------------------------------------------------------------------------------------------

export const percent = (value: number): string => `${Math.round(value)}%`;

export function cores(value: number): string {
  const number = Number.isInteger(value) ? String(value) : value.toFixed(1);
  return value === 1 ? "1 core" : `${number} cores`;
}

/** Server values are MB (1024²); shown as MB, GB, or TB. */
export function megabytes(value: number): string {
  if (value >= 1024 * 1024) return `${(value / 1024 / 1024).toFixed(1)} TB`;
  if (value >= 1024) {
    const gb = value / 1024;
    return gb >= 100 ? `${Math.round(gb)} GB` : `${gb.toFixed(1)} GB`;
  }
  return `${Math.round(value)} MB`;
}

export function duration(seconds: number): string {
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
// Charts
// ---------------------------------------------------------------------------------------------

/** One line of a chart: the first is filled, later ones are quiet dashed lines over it. */
interface Series {
  /** The CSV column. */
  readonly field: string;
  /** What the readout and the legend call it. */
  readonly name: string;
  readonly color: string;
}

interface ChartSpec {
  /** The spec's `name`: the drawn chart's accessibility id is `vegaLite.chart.open.<name>`. */
  readonly name: string;
  /** What the chart measures: `CPU`, `Memory`. */
  readonly label: string;
  /** The current value, the chart's large headline: `14%`, `389 GB of 512 GB`. */
  readonly value: string;
  /** What else to know now: cores, load, peak. */
  readonly detail: string;
  readonly series: readonly Series[];
  readonly domain: readonly [number, number];
  /** What follows each y label: `%`, ` GB`. */
  readonly unit: string;
}

/** The headline value's size against Vega-Lite's 13 pt title: about the native card's number. */
const VALUE_FONT_SIZE = 24;

/** The chart's frame: a set height and y domain, so nothing moves when its data draws. */
const PLOT_HEIGHT = 96;

function chart(spec: ChartSpec, file: string): string {
  const y = (field: string): object => ({
    field,
    type: "quantitative",
    title: null,
    scale: { domain: spec.domain },
    axis: { tickCount: 2, ...(spec.unit ? { labelExpr: `datum.label + '${spec.unit}'` } : {}) },
  });
  const [first, ...rest] = spec.series;
  // The chart's own colours, by series. One series needs no legend; two get chips that hide or
  // solo either.
  const legend = rest.length === 0 ? null : {};
  const scale = {
    domain: spec.series.map((series) => series.name),
    range: spec.series.map((series) => series.color),
  };
  const color = (name: string): object => ({ datum: name, scale, ...(legend ? {} : { legend }) });
  const layers: object[] = [
    {
      mark: { type: "area", opacity: 0.25 },
      encoding: { y: y(first.field), color: color(first.name) },
    },
    {
      mark: { type: "line", strokeWidth: 1.5 },
      encoding: { y: y(first.field), color: color(first.name) },
    },
    ...rest.map((series) => ({
      mark: { type: "line", strokeWidth: 1, strokeDash: [3, 2] },
      encoding: { y: y(series.field), color: color(series.name) },
    })),
  ];
  const json = {
    name: spec.name,
    title: {
      text: spec.value,
      subtitle: [spec.label, spec.detail].filter(Boolean).join(" · "),
      fontSize: VALUE_FONT_SIZE,
    },
    data: { url: `./${file}` },
    height: PLOT_HEIGHT,
    encoding: {
      x: { field: "t", type: "temporal", title: null, axis: { tickCount: 4, grid: false } },
    },
    layer: layers,
  };
  return "```vega-lite\n" + JSON.stringify(json) + "\n```";
}

/** A row of two charts side by side where the page is wide enough, else one under the other. */
const pair = (charts: string[]): string =>
  charts.length === 1 ? charts[0] : ["::: {layout-ncol=2}", ...charts, ":::"].join("\n\n");

/** Charts two by two. */
const grid = (charts: string[]): string[] => {
  const rows: string[] = [];
  for (let i = 0; i < charts.length; i += 2) rows.push(pair(charts.slice(i, i + 2)));
  return rows;
};

/** The highest value of a series over the range; a bucket without samples is skipped. */
const peak = (values: readonly (number | null)[]): number | undefined => {
  const numbers = values.filter((value): value is number => value !== null);
  return numbers.length > 0 ? Math.max(...numbers) : undefined;
};

function hostCharts(
  host: HostRecord | undefined,
  history: ServerMetricsHistory,
  file: string,
): string[] {
  const { series } = history;
  const charts: string[] = [];
  const cpuDetail: string[] = [];
  if (host?.cpuCores !== undefined)
    cpuDetail.push(host.cpuLimited ? `${cores(host.cpuCores)} limit` : cores(host.cpuCores));
  if (host?.load1 !== undefined) cpuDetail.push(`load ${host.load1.toFixed(2)}`);
  const cpuPeak = peak(series.hostCpu.max);
  if (cpuPeak !== undefined) cpuDetail.push(`peak ${percent(cpuPeak)}`);
  charts.push(
    chart(
      {
        name: "host-cpu",
        label: "CPU",
        value: host?.cpu !== undefined ? percent(host.cpu) : "—",
        detail: cpuDetail.join(" · "),
        series: [{ field: "host_cpu", name: "Host CPU", color: COLORS.blue }],
        domain: [0, 100],
        unit: "%",
      },
      file,
    ),
  );
  // A host with no readable GPU (Linux, a container) has no GPU chart at all.
  if (host?.gpuBusy !== undefined) {
    const detail: string[] = [];
    if (host.gpuCores !== undefined) detail.push(cores(host.gpuCores));
    if (host.gpuMemUsed !== undefined) detail.push(`${megabytes(host.gpuMemUsed)} in use`);
    const gpuPeak = peak(series.gpuBusy.max);
    if (gpuPeak !== undefined) detail.push(`peak ${percent(gpuPeak)}`);
    charts.push(
      chart(
        {
          name: "host-gpu",
          label: "GPU",
          value: percent(host.gpuBusy),
          detail: detail.join(" · "),
          series: [{ field: "gpu", name: "GPU", color: COLORS.yellow }],
          domain: [0, 100],
          unit: "%",
        },
        file,
      ),
    );
  }
  const container = host?.scope === "container";
  const memTotal = host?.memTotal;
  const memUsed = host?.memUsed;
  const memKnown = memUsed !== undefined && memTotal !== undefined && memTotal > 0;
  charts.push(
    chart(
      {
        name: "host-memory",
        label: "Memory",
        value: memKnown ? `${megabytes(memUsed)} of ${megabytes(memTotal)}` : "—",
        detail: memKnown
          ? `${percent((memUsed / memTotal) * 100)} used` +
            (host?.memLimited ? " of the container limit" : "") +
            (container ? " · excluding file cache" : "")
          : "Collecting…",
        series: [{ field: "memory_gb", name: "Memory", color: COLORS.purple }],
        domain: [0, gigabytes(memTotal ?? peak(series.memUsed.avg) ?? 1024)],
        unit: " GB",
      },
      file,
    ),
  );
  const diskTotal = host?.diskTotal;
  const diskUsed = host?.diskUsed;
  const diskKnown = diskUsed !== undefined && diskTotal !== undefined && diskTotal > 0;
  charts.push(
    chart(
      {
        name: "host-disk",
        label: "Disk",
        value: diskKnown ? `${megabytes(diskUsed)} of ${megabytes(diskTotal)}` : "—",
        detail: diskKnown
          ? `${megabytes(diskTotal - diskUsed)} free · data directory volume`
          : "Volume holding the Oppi data directory",
        series: [{ field: "disk_gb", name: "Disk", color: COLORS.orange }],
        domain: [0, gigabytes(diskTotal ?? peak(series.diskUsed.avg) ?? 1024)],
        unit: " GB",
      },
      file,
    ),
  );
  return charts;
}

/** MB as whole GB, for a y domain in the CSV's GB. */
const gigabytes = (mb: number): number => Math.ceil(mb / 1024);

function serverCharts(read: MetricsRead, history: ServerMetricsHistory, file: string): string[] {
  const { series } = history;
  const latest = read.latest;
  const charts: string[] = [];
  // One busy core is 100%; a multi-threaded spike can pass it. Scaled to the highest mean, not
  // the highest sample, so one short spike cannot flatten the line.
  const cpuTop = Math.max(100, peak(series.cpu.avg) ?? 0);
  const cpuPeak = peak(series.cpu.max);
  charts.push(
    chart(
      {
        name: "server-cpu",
        label: "CPU",
        value: latest ? percent(latest.cpu.total) : "—",
        detail: "share of one core" + (cpuPeak !== undefined ? ` · peak ${percent(cpuPeak)}` : ""),
        series: [{ field: "cpu", name: "Oppi CPU", color: COLORS.green }],
        domain: [0, Math.ceil(cpuTop)],
        unit: "%",
      },
      file,
    ),
  );
  const rssTop = (peak(series.rss.avg) ?? latest?.memory.rss ?? 1) * 1.15;
  charts.push(
    chart(
      {
        name: "server-memory",
        label: "Memory",
        value: latest ? `${megabytes(latest.memory.rss)} RSS` : "—",
        detail: latest
          ? `heap ${megabytes(latest.memory.heapUsed)} of ${megabytes(latest.memory.heapTotal)}`
          : "Collecting…",
        series: [
          { field: "rss_mb", name: "RSS", color: COLORS.cyan },
          { field: "heap_mb", name: "Heap", color: COLORS.grey },
        ],
        domain: [0, Math.ceil(rssTop)],
        unit: " MB",
      },
      file,
    ),
  );
  // Both lines share the axis, so it fits whichever peaks higher.
  const activityTop = Math.max(
    4,
    (peak(series.sessions.max) ?? 0) + 1,
    (peak(series.wsConnections.max) ?? 0) + 1,
  );
  const uptime = duration((read.now - read.serverStartedAt) / 1000);
  const detail = [`up ${uptime}`, platformName(read.platform, read.arch)];
  if (latest) detail.unshift(`${latest.wsConnections} connections`);
  charts.push(
    chart(
      {
        name: "server-sessions",
        label: "Sessions",
        value: latest ? `${latest.sessions.total} active · ${latest.sessions.busy} busy` : "—",
        detail: detail.join(" · "),
        series: [
          { field: "sessions", name: "Sessions", color: COLORS.red },
          { field: "connections", name: "Connections", color: COLORS.grey },
        ],
        domain: [0, Math.ceil(activityTop)],
        unit: "",
      },
      file,
    ),
  );
  return charts;
}

/** Whether the range has host readings: a sample now, or any in its history. */
function hasHostData(read: MetricsRead, history: ServerMetricsHistory): boolean {
  return read.latest?.host !== undefined || history.series.hostCpu.avg.some((v) => v !== null);
}

/**
 * The page's Markdown: the host's charts, then the Oppi server's, two by two. Nothing from a
 * session or a person reaches it: the headings are fixed, and each chart's words (numbers, this
 * plugin's labels, the OS name) sit in JSON inside a fence, which Markdown never parses, so no
 * value can add an embed or a link.
 */
export function metricsMarkdown(read: MetricsRead, history: ServerMetricsHistory): string {
  const file = csvFileName(read.range);
  const host = read.latest?.host;
  const blocks: string[] = [];
  if (hasHostData(read, history)) {
    // A container's CPU and memory are its own cgroup's, against its limits.
    blocks.push(host?.scope === "container" ? "### Container" : "### Host");
    blocks.push(...grid(hostCharts(host, history, file)));
  }
  blocks.push("### Oppi Server");
  blocks.push(...grid(serverCharts(read, history, file)));
  return blocks.join("\n\n") + "\n";
}

// ---------------------------------------------------------------------------------------------
// The page
// ---------------------------------------------------------------------------------------------

const TITLE = "Server Metrics";

function rangeRow(range: ServerMetricsRange): ScreenRow {
  return {
    kind: "choice",
    id: "range",
    label: "Range",
    value: range,
    options: RANGES.map(({ value, title }) => ({ value, title })),
    action: "range",
  };
}

/** A document cannot act, so both pages lead with the switch while sampling is off. */
const SAMPLING_OFF: ScreenSection = {
  id: "off",
  header: "Sampling Is Off",
  rows: [
    {
      kind: "text",
      id: "explain",
      text: "Turn on to sample this server's CPU, memory, disk, and GPU every 30 seconds. Samples stay on the server.",
    },
    {
      kind: "toggle",
      id: "sampling",
      label: "Sample This Server",
      value: false,
      action: "sampling",
    },
  ],
};

const footer = (intervalMs: number): string =>
  `Sampled every ${Math.round(intervalMs / 1000)}s and kept 30 days on the server. Turn sampling off in Server Settings.`;

/** The page that draws Server Metrics as a live document, pushed from the charts page's bar. */
export const DOCUMENT_PAGE = "document";

/**
 * Server Metrics as a live document (`document.ts`): one static `markdown` row whose blocks
 * read the `metrics/*` sources, with its range and period as the document's own controls. The
 * page never changes while sampling is on: the app asks the sources again as their answers age.
 */
export function metricsDocumentPage(read: {
  readonly enabled: boolean;
  readonly intervalMs: number;
}): ScreenPage {
  if (!read.enabled) return { title: TITLE, sections: [SAMPLING_OFF] };
  return {
    title: TITLE,
    sections: [
      {
        id: "document",
        rows: [
          {
            kind: "markdown",
            id: "document",
            markdown: SERVER_METRICS_DOCUMENT,
            // The server's own page: its sources read as it opens.
            loadsLiveData: true,
          },
        ],
        footer: footer(read.intervalMs),
      },
    ],
  };
}

/** The page for `read`: sampling off with its switch, the charts, or why there are none. */
export function metricsPage(read: MetricsRead): ScreenPage {
  if (!read.enabled) return { title: TITLE, sections: [SAMPLING_OFF] };
  if (read.error)
    return {
      title: TITLE,
      state: { kind: "failed", title: "Couldn't Load Server Metrics", message: read.error },
      sections: [],
    };
  if (!read.history || !read.folder)
    return { title: TITLE, state: { kind: "loading", message: "Reading samples…" }, sections: [] };
  return {
    title: TITLE,
    // The same page as a live document, to compare side by side.
    bar: [{ id: "document", title: "Live Document", symbol: "doc.text", push: DOCUMENT_PAGE }],
    sections: [
      { id: "range", rows: [rangeRow(read.range)] },
      {
        id: "charts",
        rows: [
          {
            kind: "markdown",
            id: "charts",
            markdown: metricsMarkdown(read, read.history),
            folder: read.folder,
            ...(read.rev ? { rev: read.rev } : {}),
          },
        ],
        footer: footer(read.intervalMs),
      },
    ],
  };
}
