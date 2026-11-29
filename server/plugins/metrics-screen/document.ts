// Server Metrics as a live document: static Markdown whose blocks read the `metrics/*` sources
// (`sources.ts`). The front matter's controls are the page's range and period: the app draws
// them as a bar and sends their values with every source read, so nothing here is templated and
// the server never rewrites the page. Each chart's headline is its row of `metrics/now`, read by
// the app (`usermeta.headline`) with the same range, so the value now and the range's peak lead
// its history; memory and disk plot as a share of the machine's total, so every axis is fixed.
//
// Checked like any document: `bun scripts/vega-lite/check-view.ts` on this text
// (`server/tests/metrics-sources.test.ts`).

/**
 * Each chart's own colour (the dark theme's accents): a meaning per chart, so set in the spec
 * rather than left to the document's palette, which runs out of distinct colours before nine
 * series. A second line is a quiet grey.
 */
const COLORS = {
  blue: "#7AA2F7",
  yellow: "#D4B06A",
  purple: "#A08FD4",
  orange: "#D8A86C",
  green: "#8FBE78",
  cyan: "#78C8F2",
  red: "#E07A8C",
  grey: "#98A4C4",
} as const;

/** The rows every time chart reads: one path, so the app reads it once for all of them. */
const SERIES = "datasource:metrics/series.csv";

/** A chart's headline: the row of the latest sample with this key. One path for every chart. */
const headline = (key: string): object => ({
  headline: { url: "datasource:metrics/now.csv", key },
});

const X = {
  field: "t",
  type: "temporal",
  title: null,
  axis: { tickCount: 4, grid: false },
};

/** One series as a filled line on a fixed 0–100% axis, or on its own scale without `percent`. */
function chart(spec: {
  name: string;
  title: string;
  /** The `metrics/now` row whose value leads the chart. */
  now: string;
  field: string;
  /** The series' name, and its colour: a meaning per chart. */
  series: string;
  color: string;
  percent?: boolean;
  unit?: string;
}): string {
  const json = {
    name: spec.name,
    title: spec.title,
    usermeta: headline(spec.now),
    data: { url: SERIES },
    height: 96,
    encoding: {
      x: X,
      y: {
        field: spec.field,
        type: "quantitative",
        title: null,
        ...(spec.percent ? { scale: { domain: [0, 100] } } : {}),
        axis: {
          tickCount: 2,
          ...(spec.unit ? { labelExpr: `datum.label + '${spec.unit}'` } : {}),
        },
      },
      color: {
        datum: spec.series,
        scale: { domain: [spec.series], range: [spec.color] },
        legend: null,
      },
    },
    layer: [
      { mark: { type: "area", opacity: 0.25 } },
      { mark: { type: "line", strokeWidth: 1.5 } },
    ],
  };
  return fence(json);
}

/** Two columns folded into two named lines sharing an axis. */
function pairChart(spec: {
  name: string;
  title: string;
  now: string;
  fields: [string, string];
  names: [string, string];
  colors: [string, string];
  /** The folded columns' names: the series and its value. Blocks link by column name, so two
   * charts whose series mean different things name them differently. */
  as: [string, string];
  step?: boolean;
}): string {
  const [first] = spec.fields;
  const [firstName, secondName] = spec.names;
  const [series, value] = spec.as;
  const json = {
    name: spec.name,
    title: spec.title,
    usermeta: headline(spec.now),
    data: { url: SERIES },
    height: 96,
    transform: [
      { fold: spec.fields, as: ["column", value] },
      {
        calculate: `datum.column == '${first}' ? '${firstName}' : '${secondName}'`,
        as: series,
      },
    ],
    mark: { type: "line", strokeWidth: 1.5, ...(spec.step ? { interpolate: "step-after" } : {}) },
    encoding: {
      x: X,
      y: { field: value, type: "quantitative", title: null, axis: { tickCount: 2 } },
      color: {
        field: series,
        type: "nominal",
        title: null,
        scale: { domain: spec.names, range: spec.colors },
      },
    },
  };
  return fence(json);
}

const fence = (json: object): string => "```vega-lite\n" + JSON.stringify(json) + "\n```";

const row = (...charts: string[]): string => ["::: {layout-ncol=2}", ...charts, ":::"].join("\n\n");

/** One week against the week before: its own range, period and shift win over the bar's. */
const WEEK_OVER_WEEK = fence({
  name: "cpu-week-over-week",
  title: "Host CPU: this week and the week before",
  height: 120,
  layer: [
    {
      data: { url: `${SERIES}?range=7d&period=2h&shift=7d` },
      mark: { type: "line", strokeWidth: 1, strokeDash: [3, 2], color: "#98A4C4" },
      encoding: {
        x: { field: "t", type: "temporal", title: null },
        y: { field: "host_cpu", type: "quantitative", title: null },
      },
    },
    {
      data: { url: `${SERIES}?range=7d&period=2h` },
      mark: { type: "line", strokeWidth: 1.5 },
      encoding: {
        x: { field: "t", type: "temporal", title: null },
        y: { field: "host_cpu", type: "quantitative", title: null },
      },
    },
  ],
});

export const SERVER_METRICS_DOCUMENT =
  [
    [
      "---",
      "controls:",
      "  range:  {type: range, default: 24h, options: [1h, 24h, 7d, 30d]}",
      "  period: {type: period, default: auto, options: [1m, 5m, 30m, 2h]}",
      "---",
    ].join("\n"),
    "### Host",
    row(
      chart({
        name: "host-cpu",
        title: "CPU",
        now: "CPU",
        field: "host_cpu",
        series: "Host CPU",
        color: COLORS.blue,
        percent: true,
        unit: "%",
      }),
      chart({
        name: "host-gpu",
        title: "GPU",
        now: "GPU",
        field: "gpu",
        series: "GPU",
        color: COLORS.yellow,
        percent: true,
        unit: "%",
      }),
    ),
    row(
      chart({
        name: "host-memory",
        title: "Memory",
        now: "Memory",
        field: "memory_pct",
        series: "Memory",
        color: COLORS.purple,
        percent: true,
        unit: "%",
      }),
      chart({
        name: "host-disk",
        title: "Disk",
        now: "Disk",
        field: "disk_pct",
        series: "Disk",
        color: COLORS.orange,
        percent: true,
        unit: "%",
      }),
    ),
    "### Oppi Server",
    row(
      chart({
        name: "server-cpu",
        title: "CPU",
        now: "Oppi CPU",
        field: "cpu",
        series: "Oppi CPU",
        color: COLORS.green,
        unit: "%",
      }),
      pairChart({
        name: "server-memory",
        title: "Memory",
        now: "Oppi Memory",
        fields: ["rss_mb", "heap_mb"],
        names: ["RSS", "Heap"],
        colors: [COLORS.cyan, COLORS.grey],
        as: ["memory", "mb"],
      }),
    ),
    pairChart({
      name: "server-sessions",
      title: "Sessions",
      now: "Sessions",
      fields: ["sessions", "connections"],
      names: ["Sessions", "Connections"],
      colors: [COLORS.red, COLORS.grey],
      as: ["activity", "count"],
      step: true,
    }),
    WEEK_OVER_WEEK,
  ].join("\n\n") + "\n";
