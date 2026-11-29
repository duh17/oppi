// Usage as a live document: static Markdown whose blocks read the `usage/*` sources
// (`sources.ts`). The front matter's controls are the page's range, metric, model, workspace and
// day: the app draws them as a bar and sends their values with every source read, so nothing here
// is templated and the server never rewrites the page. A control changes data, never a spec, so a
// chart plots `value` whichever metric is picked, and its headline (`usage/headlines`) says which:
// the metric's total, and what it is the total of.
//
// Checked like any document: `bun scripts/vega-lite/check-view.ts` on this text
// (`server/tests/usage-sources.test.ts`).

const fence = (json: object): string => "```vega-lite\n" + JSON.stringify(json) + "\n```";

/** A chart's headline: a row of `usage/headlines`, the range's total or the chosen day's. */
const headline = (key: "range" | "day"): object => ({
  headline: { url: "datasource:usage/headlines.csv", key },
});

/**
 * The chosen metric stacked by model, one bar to a day or hour: what the day and hour charts
 * draw. Its axis reads token counts short (`4.0B`, `12M`, `40K`), as the app's own Usage did;
 * cost and sessions stay below 10,000 a day and keep the default labels. The axis cannot say `$`:
 * the metric reaches the data, never the spec, so a finger's readout gives the value in words
 * (`label`). Each model is painted the colour the app gives it (`color`, read as is), stacked
 * by name, so there is no legend: the share chart under it names the colours.
 */
const stacked = {
  y: {
    field: "value",
    type: "quantitative",
    aggregate: "sum",
    stack: "zero",
    title: null,
    axis: {
      labelExpr:
        "datum.value >= 1e9 ? format(datum.value / 1e9, '.1f') + 'B' : datum.value >= 1e6 ? format(datum.value / 1e6, '.0f') + 'M' : datum.value >= 1e4 ? format(datum.value / 1e3, '.0f') + 'K' : datum.label",
    },
  },
  color: { field: "color", type: "nominal", scale: null },
  detail: { field: "model", type: "nominal" },
  order: { field: "model", type: "ordinal" },
};

const modelWords = [
  { field: "model", type: "nominal", title: null },
  { field: "label", type: "nominal", title: null },
];

const DAILY = fence({
  name: "daily",
  title: "By day and model",
  usermeta: headline("range"),
  data: { url: "datasource:usage/daily.csv" },
  height: 220,
  mark: "bar",
  encoding: {
    // A day is a category, so its bar is as wide as the days allow whatever its models; a day
    // without a session has no bar.
    x: {
      field: "day",
      type: "ordinal",
      timeUnit: "yearmonthdate",
      title: null,
      scale: { paddingInner: 0.3 },
      axis: { format: "%b %d", labelAngle: 0 },
    },
    ...stacked,
    tooltip: [{ field: "day", type: "temporal", format: "%a, %b %d", title: null }, ...modelWords],
  },
});

const MODELS = fence({
  name: "models",
  title: "Share by model",
  data: { url: "datasource:usage/models.csv" },
  height: 160,
  mark: "bar",
  encoding: {
    // Largest share first, as the app lists models. By field: the app's charts read `"-x"` as
    // A→Z.
    y: {
      field: "model",
      type: "nominal",
      sort: { field: "share", op: "sum", order: "descending" },
      title: null,
    },
    x: {
      field: "share",
      type: "quantitative",
      title: null,
      axis: { tickCount: 4, labelExpr: "datum.label + '%'" },
    },
    color: { field: "color", type: "nominal", scale: null },
    tooltip: [
      { field: "model", type: "nominal", title: null },
      { field: "cost", type: "quantitative", format: "$,.2f", title: null },
      { field: "share", type: "quantitative", format: ".1f", title: "Share, %" },
    ],
  },
});

/** A model's or workspace's cost, its share of the cost, and its name: a pie slice's readout. */
const spendWords = (name: "model" | "workspace"): object[] => [
  { field: name, type: "nominal", title: null },
  { field: "cost", type: "quantitative", format: "$,.2f", title: null },
  { field: "cost_share", type: "quantitative", format: ".1f", title: "Share, %" },
];

/**
 * Slices largest first, clockwise from twelve: the app's ring orders by an `order` field
 * ascending and reads no `sort` on it, so the order is the cost negated.
 */
const largestFirst = { calculate: "-datum.cost", as: "order" };

/**
 * Each model's spend, in its colour, whatever the metric. It reads the share chart's rows, so a
 * finger along those bars (which shares `share`, the chosen metric's) finds the same model here;
 * a model listed for its tokens or sessions alone keeps its zero-size slice for that reason.
 */
const MODEL_SPEND = fence({
  name: "modelSpend",
  title: "Spend by model",
  data: { url: "datasource:usage/models.csv" },
  height: 200,
  transform: [largestFirst],
  mark: "arc",
  encoding: {
    theta: { field: "cost", type: "quantitative" },
    color: { field: "color", type: "nominal", scale: null },
    order: { field: "order", type: "quantitative" },
    tooltip: spendWords("model"),
  },
});

/** Each workspace's spend; one that cost nothing (a local model's) draws no slice. */
const WORKSPACE_SPEND = fence({
  name: "workspaceSpend",
  title: "Spend by workspace",
  data: { url: "datasource:usage/workspaces.csv" },
  height: 200,
  transform: [largestFirst],
  mark: "arc",
  encoding: {
    theta: { field: "cost", type: "quantitative" },
    color: { field: "workspace", type: "nominal", title: null },
    order: { field: "order", type: "quantitative" },
    tooltip: spendWords("workspace"),
  },
});

/**
 * Each day's cost over its sessions, on the daily chart's days. Always cost, so its axis says
 * `$`; a free session counts, and lowers the day's average.
 */
const AVERAGE = fence({
  name: "average",
  title: "Average cost per session",
  data: { url: "datasource:usage/days.csv" },
  height: 140,
  mark: { type: "line", point: true },
  encoding: {
    x: {
      field: "day",
      type: "ordinal",
      timeUnit: "yearmonthdate",
      title: null,
      axis: { format: "%b %d", labelAngle: 0 },
    },
    y: {
      field: "average",
      type: "quantitative",
      title: null,
      axis: { format: "$.2f", tickCount: 4 },
    },
    tooltip: [
      { field: "day", type: "temporal", format: "%a, %b %d", title: null },
      { field: "label", type: "nominal", title: null },
    ],
  },
});

/** Every hour of the day, so a day of three busy hours still reads as a day. */
const HOURS = Array.from({ length: 24 }, (_, hour) => hour);

const HOURLY = fence({
  name: "hours",
  title: "By hour and model",
  usermeta: headline("day"),
  data: { url: "datasource:usage/hours.csv" },
  height: 160,
  mark: "bar",
  encoding: {
    x: {
      field: "hour",
      type: "ordinal",
      title: null,
      scale: { domain: HOURS },
      axis: {
        values: [0, 6, 12, 18],
        labelAngle: 0,
        labelExpr:
          "datum.value == 0 ? '12a' : datum.value < 12 ? datum.value + 'a' : datum.value == 12 ? '12p' : (datum.value - 12) + 'p'",
      },
    },
    ...stacked,
    tooltip: modelWords,
  },
});

export const USAGE_DOCUMENT =
  [
    [
      "---",
      "controls:",
      "  range:     {type: range, default: 7d, options: [7d, 30d, 90d, 1y, all]}",
      "  metric:    {type: pick, default: cost, options: [cost, tokens, sessions]}",
      '  model:     {type: pick, from: "datasource:usage/models.csv", value: model, all: All models}',
      '  workspace: {type: pick, from: "datasource:usage/workspaces.csv", value: workspace, all: All workspaces}',
      '  day:       {type: pick, from: "datasource:usage/days.csv", value: day, title: title}',
      "---",
    ].join("\n"),
    ["::: {.stats}", "![](datasource:usage/totals.csv)", ":::"].join("\n"),
    DAILY,
    AVERAGE,
    "### Models",
    MODELS,
    MODEL_SPEND,
    "![](datasource:usage/models.csv)",
    "### Workspaces",
    WORKSPACE_SPEND,
    "![](datasource:usage/workspaces.csv)",
    "### Costliest Sessions",
    "![](datasource:usage/costliest.csv)",
    "### The Chosen Day",
    "The day the **Day** control picks: the newest day with a session until you choose another.",
    HOURLY,
    "![](datasource:usage/sessions.csv)",
  ].join("\n\n") + "\n";
