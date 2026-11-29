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
 * The chosen metric stacked by model: what the day and hour charts draw. Its axis reads token
 * counts short (`4.0B`, `12M`, `40K`), as the app's own Usage did; cost and sessions stay below
 * 10,000 a day and keep the default labels.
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
  color: { field: "model", type: "nominal", title: null },
};

const DAILY = fence({
  name: "daily",
  title: "By day and model",
  usermeta: headline("range"),
  data: { url: "datasource:usage/daily.csv" },
  height: 220,
  mark: "bar",
  encoding: {
    x: { field: "day", type: "temporal", timeUnit: "yearmonthdate", title: null },
    ...stacked,
  },
});

const MODELS = fence({
  name: "models",
  title: "Share by model",
  data: { url: "datasource:usage/models.csv" },
  height: 160,
  mark: "bar",
  encoding: {
    y: { field: "model", type: "nominal", sort: "-x", title: null },
    x: {
      field: "share",
      type: "quantitative",
      title: null,
      axis: { tickCount: 4, labelExpr: "datum.label + '%'" },
    },
    color: { field: "model", type: "nominal", legend: null },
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
    "### Models",
    MODELS,
    "![](datasource:usage/models.csv)",
    "### Workspaces",
    "![](datasource:usage/workspaces.csv)",
    "### The Chosen Day",
    "The day the **Day** control picks: the newest day with a session until you choose another.",
    HOURLY,
    "![](datasource:usage/sessions.csv)",
  ].join("\n\n") + "\n";
