#!/usr/bin/env bun
/**
 * Writes the native renderer's parity goldens: each case's spec run through the Vega and
 * Vega-Lite bundles the app ships (`clients/apple/Oppi/Resources/VegaEngine`), and the rows and
 * normalized geometry of every data mark the engine drew. Apple `VegaLiteParityTests` lays the
 * same specs out natively and compares, so a bin boundary, regression point, loess estimate,
 * error extent, stacked share or facet panel that drifts from Vega-Lite fails a test.
 *
 *   bun scripts/vega-lite/parity-goldens.ts            # rewrite the goldens
 *   bun scripts/vega-lite/parity-goldens.ts --check    # exit 1 when they are stale
 *
 * The data is synthetic and seeded, so the goldens only change when a case or the engine does.
 */
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import { loadEngine } from "../../server/src/view-check/check-view.ts";

const GOLDEN_PATH = join(
  import.meta.dir,
  "..",
  "..",
  "clients",
  "apple",
  "OppiTests",
  "Fixtures",
  "vega-lite-parity.json",
);

/** Vega's own seeded LCG, so the data is the same on every run. */
function lcg(seed: number): () => number {
  return () => {
    seed = (1103515245 * seed + 12345) % 2147483647;
    return seed / 2147483647;
  };
}

/** 160 workouts: a training log's shape, with skewed power, a few slow days, and HRV drift. */
function workouts(): string {
  const random = lcg(7);
  const sports = ["Ride", "Run", "Swim"];
  const rows = ["day,date,week,sport,kind,zone,km,watts,hrv"];
  for (let day = 0; day < 160; day++) {
    const sport = sports[day % 3] ?? "Ride";
    const kind = random() < 0.35 ? "race" : "easy";
    const base = sport === "Ride" ? 45 : sport === "Run" ? 11 : 2.5;
    const km = Math.round(base * (0.55 + random()) * 10) / 10;
    const watts = Math.round(
      120 + 160 * random() ** 1.6 + (sport === "Ride" ? 40 : 0),
    );
    const hrv =
      Math.round(
        (62 + 9 * Math.sin(day / 11) - day * 0.04 + 6 * (random() - 0.5)) * 10,
      ) / 10;
    const date = new Date(Date.UTC(2026, 0, 1 + day))
      .toISOString()
      .slice(0, 10);
    rows.push(
      [
        day,
        date,
        Math.floor(day / 7),
        sport,
        kind,
        1 + Math.floor(random() * 5),
        km,
        watts,
        hrv,
      ].join(","),
    );
  }
  return rows.join("\n");
}

interface Case {
  name: string;
  spec: Record<string, unknown>;
  /** Datum fields each mark is compared on. */
  fields: string[];
  /** Compare each rect's and symbol's box, normalized to its plot, as well. */
  geometry?: boolean;
}

/** Each case reads the one workouts file: the engine gets its rows inline, the native test its table. */
const data = { url: "workouts.csv" };
const km = { field: "km", type: "quantitative" };
const watts = { field: "watts", type: "quantitative" };

const cases: Case[] = [
  {
    name: "histogram",
    spec: {
      data,
      mark: "bar",
      encoding: {
        x: { field: "watts", bin: { maxbins: 20 } },
        y: { aggregate: "count" },
      },
    },
    fields: ["bin_maxbins_20_watts", "bin_maxbins_20_watts_end", "__count"],
    geometry: true,
  },
  {
    name: "histogram with a step and extent",
    spec: {
      data,
      mark: "bar",
      encoding: {
        x: { field: "km", bin: { step: 5, extent: [0, 40] } },
        y: { aggregate: "count" },
      },
    },
    fields: [
      "bin_step_5_extent_0_40_km",
      "bin_step_5_extent_0_40_km_end",
      "__count",
    ],
    geometry: true,
  },
  {
    name: "bin transform",
    spec: {
      data,
      transform: [
        { bin: true, field: "hrv", as: "hrv_bin" },
        {
          aggregate: [{ op: "count", as: "days" }],
          groupby: ["hrv_bin", "hrv_bin_end"],
        },
      ],
      mark: "bar",
      encoding: {
        x: { field: "hrv_bin", type: "quantitative" },
        x2: { field: "hrv_bin_end" },
        y: { field: "days", type: "quantitative" },
      },
    },
    fields: ["hrv_bin", "hrv_bin_end", "days"],
  },
  {
    name: "facet wrap with shared scales",
    spec: {
      data,
      mark: "point",
      encoding: { x: km, y: watts, facet: { field: "sport", columns: 2 } },
    },
    fields: ["km", "watts"],
    geometry: true,
  },
  {
    name: "facet rows and columns",
    spec: {
      data,
      facet: { row: { field: "sport" }, column: { field: "kind" } },
      spec: {
        mark: "bar",
        encoding: {
          x: { field: "zone", type: "ordinal" },
          y: { aggregate: "count" },
        },
      },
    },
    fields: ["zone", "__count"],
    geometry: true,
  },
  {
    name: "facet with an independent y",
    spec: {
      data,
      facet: { field: "sport" },
      resolve: { scale: { y: "independent" } },
      spec: {
        mark: "point",
        encoding: { x: { field: "hrv", type: "quantitative" }, y: km },
      },
    },
    fields: ["hrv", "km"],
    geometry: true,
  },
  ...["linear", "quad", "poly", "exp", "log", "pow"].map((method): Case => ({
    name: `${method} regression`,
    spec: {
      data,
      transform: [
        { filter: "datum.sport == 'Ride'" },
        {
          regression: "watts",
          on: "km",
          method,
          ...(method === "poly" ? { order: 3 } : {}),
        },
      ],
      mark: "line",
      encoding: { x: km, y: watts },
    },
    fields: ["km", "watts"],
  })),
  {
    name: "regression by group over an extent",
    spec: {
      data,
      transform: [
        {
          regression: "km",
          on: "day",
          groupby: ["sport"],
          extent: [0, 200],
          as: ["d", "fit"],
        },
      ],
      mark: "line",
      encoding: {
        x: { field: "d", type: "quantitative" },
        y: { field: "fit", type: "quantitative" },
        color: { field: "sport", type: "nominal" },
      },
    },
    fields: ["sport", "d", "fit"],
  },
  ...[0.3, 0.6].map((bandwidth): Case => ({
    name: `loess at ${bandwidth}`,
    spec: {
      data,
      transform: [{ loess: "hrv", on: "day", bandwidth }],
      mark: "line",
      encoding: {
        x: { field: "day", type: "quantitative" },
        y: { field: "hrv", type: "quantitative" },
      },
    },
    fields: ["day", "hrv"],
  })),
  {
    name: "loess by group with repeated x",
    spec: {
      data,
      transform: [{ loess: "watts", on: "zone", groupby: ["sport"] }],
      mark: "line",
      encoding: {
        x: { field: "zone", type: "quantitative" },
        y: watts,
        color: { field: "sport" },
      },
    },
    fields: ["sport", "zone", "watts"],
  },
  {
    name: "errorband of the stderr",
    spec: {
      data,
      mark: "errorband",
      encoding: { x: { field: "week", type: "ordinal" }, y: km },
    },
    fields: ["week", "lower_km", "upper_km", "center_km"],
  },
  {
    name: "errorband inheriting its layer's encoding",
    spec: {
      data,
      encoding: {
        x: { field: "week", type: "quantitative" },
        color: { field: "sport", type: "nominal" },
      },
      layer: [
        {
          mark: { type: "errorband", extent: "stdev" },
          encoding: { y: watts },
        },
        {
          mark: "line",
          encoding: {
            y: { aggregate: "mean", field: "watts", type: "quantitative" },
          },
        },
      ],
    },
    // Not `mean_watts`: Vega-Lite merges the line's aggregate into the band's dataflow.
    fields: ["week", "sport", "lower_watts", "upper_watts"],
  },
  {
    name: "errorbar of the stdev with ticks",
    spec: {
      data,
      mark: { type: "errorbar", extent: "stdev", ticks: true },
      encoding: { x: { field: "sport", type: "nominal" }, y: watts },
    },
    fields: ["sport", "lower_watts", "upper_watts", "center_watts"],
  },
  {
    name: "errorbar of the interquartile range",
    spec: {
      data,
      mark: { type: "errorbar", extent: "iqr" },
      encoding: { y: { field: "sport", type: "nominal" }, x: km },
    },
    fields: ["sport", "lower_km", "upper_km", "center_km"],
  },
  {
    name: "errorbar of a given lower and upper",
    spec: {
      data,
      transform: [
        {
          aggregate: [
            { op: "min", field: "hrv", as: "low" },
            { op: "max", field: "hrv", as: "high" },
          ],
          groupby: ["week"],
        },
      ],
      mark: "errorbar",
      encoding: {
        x: { field: "week", type: "ordinal" },
        y: { field: "low", type: "quantitative" },
        y2: { field: "high" },
      },
    },
    fields: ["week", "lower_low", "upper_low"],
  },
  {
    name: "normalized stack",
    spec: {
      data,
      mark: "bar",
      encoding: {
        x: { field: "sport", type: "nominal" },
        y: {
          aggregate: "sum",
          field: "km",
          type: "quantitative",
          stack: "normalize",
        },
        color: { field: "kind", type: "nominal" },
      },
    },
    fields: ["sport", "kind", "sum_km"],
    geometry: true,
  },
  {
    name: "centred stack",
    spec: {
      data,
      transform: [{ filter: "datum.week < 6" }],
      mark: "bar",
      encoding: {
        x: { field: "week", type: "ordinal" },
        y: {
          aggregate: "sum",
          field: "km",
          type: "quantitative",
          stack: "center",
        },
        color: { field: "sport", type: "nominal" },
      },
    },
    fields: ["week", "sport", "sum_km"],
    geometry: true,
  },
  {
    name: "joinaggregate and a running total",
    spec: {
      data,
      transform: [
        {
          joinaggregate: [{ op: "sum", field: "km", as: "total" }],
          groupby: ["sport"],
        },
        {
          window: [{ op: "sum", field: "km", as: "running" }],
          sort: [{ field: "day" }],
          groupby: ["sport"],
        },
        { calculate: "datum.running / datum.total", as: "share" },
      ],
      mark: "line",
      encoding: {
        x: { field: "day", type: "quantitative" },
        y: { field: "share", type: "quantitative" },
        color: { field: "sport", type: "nominal" },
      },
    },
    fields: ["sport", "day", "total", "running", "share"],
  },
  {
    name: "hconcat",
    spec: {
      data,
      hconcat: [
        {
          mark: "bar",
          encoding: {
            x: { field: "sport", type: "nominal" },
            y: { aggregate: "mean", field: "km" },
          },
        },
        {
          mark: "point",
          encoding: { x: { field: "hrv", type: "quantitative" }, y: watts },
        },
      ],
    },
    fields: ["sport", "mean_km", "hrv", "watts"],
    geometry: true,
  },
  {
    name: "repeat",
    spec: {
      data,
      repeat: ["km", "watts"],
      columns: 2,
      spec: {
        mark: "point",
        encoding: {
          x: { field: "hrv", type: "quantitative" },
          y: { field: { repeat: "repeat" }, type: "quantitative" },
        },
      },
    },
    fields: ["hrv", "km", "watts"],
    geometry: true,
  },
  {
    name: "ticks",
    spec: {
      data,
      mark: "tick",
      encoding: { x: watts, y: { field: "sport", type: "nominal" } },
    },
    fields: ["sport", "watts"],
    geometry: true,
  },
  {
    name: "squares",
    spec: {
      data,
      mark: "square",
      encoding: { x: km, y: { field: "hrv", type: "quantitative" } },
    },
    fields: ["km", "hrv"],
    geometry: true,
  },
  // A log domain nices to whole decades: its top must cover the data, so marks
  // never draw above the plot.
  {
    name: "log y with a max between decades",
    spec: {
      data,
      mark: "point",
      encoding: { x: km, y: { field: "watts", type: "quantitative", scale: { type: "log" } } },
    },
    fields: ["watts"],
    geometry: true,
  },
  {
    name: "log y below one",
    spec: {
      data,
      transform: [{ calculate: "datum.watts / 100000", as: "share" }],
      mark: "point",
      encoding: { x: km, y: { field: "share", type: "quantitative", scale: { type: "log" } } },
    },
    fields: ["share"],
    geometry: true,
  },
  {
    name: "log y with nice off",
    spec: {
      data,
      mark: "point",
      encoding: { x: km, y: { field: "watts", type: "quantitative", scale: { type: "log", nice: false } } },
    },
    fields: ["watts"],
    geometry: true,
  },
  {
    // Narrower than the data: the points above it draw past the plot, as Vega-Lite draws them.
    name: "log y over an explicit domain",
    spec: {
      data,
      mark: "point",
      encoding: { x: km, y: { field: "watts", type: "quantitative", scale: { type: "log", domain: [150, 250] } } },
    },
    fields: ["watts"],
    geometry: true,
  },
  {
    // The dashboard's shape: a fold to one measure, a filter that keeps it positive, a log y.
    name: "log y over a folded measure",
    spec: {
      data,
      transform: [
        { fold: ["km", "watts", "hrv"], as: ["stat", "measure"] },
        { filter: "datum.measure > 0" },
      ],
      mark: "point",
      encoding: {
        x: { field: "day", type: "quantitative" },
        y: { field: "measure", type: "quantitative", scale: { type: "log" } },
        color: { field: "stat", type: "nominal" },
      },
    },
    fields: ["stat", "measure"],
    geometry: true,
  },
];

/** One data mark item: its panel (facet value or concat view), datum fields, and box in its plot. */
interface GoldenMark {
  type: string;
  panel: string;
  datum: Record<string, unknown>;
  box?: number[];
}

/**
 * The table both renderers read: every number-like cell a number, the rest text. Apple
 * `VegaLiteParityTests` builds the same rows (`VegaLiteParityTests.table`), so typing never
 * differs between them.
 */
function rows(csv: string): Record<string, unknown>[] {
  const [header, ...lines] = csv.split("\n");
  const names = (header ?? "").split(",");
  return lines.map((line) => {
    const cells = line.split(",");
    return Object.fromEntries(
      names.map((name, i) => {
        const cell = cells[i] ?? "";
        const n = Number(cell);
        return [name, cell !== "" && Number.isFinite(n) ? n : cell];
      }),
    );
  });
}

async function run(
  spec: Record<string, unknown>,
  csv: string,
  fields: string[],
): Promise<GoldenMark[]> {
  const { vega, vegaLite } = loadEngine();
  const inlined = JSON.parse(
    JSON.stringify(spec).replace(
      '{"url":"workouts.csv"}',
      JSON.stringify({ values: rows(csv) }),
    ),
  );
  const compiled = vegaLite.compile(inlined).spec;
  const view = new vega.View(vega.parse(compiled), { renderer: "none" });
  await view.runAsync();
  const marks: GoldenMark[] = [];
  let concatIndex = -1;
  // Group items hold their marks; a facet cell's datum names its panel, a concat view its index.
  const visitGroup = (group: any, panel: string): void => {
    for (const mark of group.items ?? []) visitMark(mark, group, panel);
  };
  const visitMark = (mark: any, parent: any, panel: string): void => {
    if (mark.marktype === "group") {
      for (const item of mark.items ?? []) {
        let own = panel;
        // A concat's (or repeat's) views are `..._group` scopes; a facet's panels are its `cell` items.
        if (mark.role === "scope" && /_group$/.test(String(mark.name)))
          own = `#${++concatIndex}`;
        else if (
          mark.name === "cell" &&
          item.datum &&
          typeof item.datum === "object"
        ) {
          const values = Object.entries(item.datum)
            .filter(([key]) => !key.startsWith("_") && key !== "count")
            .map(([, value]) => String(value));
          if (values.length > 0) own = values.join(" · ");
        }
        visitGroup(item, own);
      }
      return;
    }
    if (mark.role !== "mark") return;
    const width = parent.width || 1,
      height = parent.height || 1;
    for (const item of mark.items ?? []) {
      const datum: Record<string, unknown> = {};
      for (const field of fields)
        if (item.datum && field in item.datum) datum[field] = item.datum[field];
      if (Object.keys(datum).length === 0) continue;
      const entry: GoldenMark = { type: mark.marktype, panel, datum };
      if (mark.marktype === "rect")
        entry.box = [
          item.x / width,
          item.y / height,
          (item.x + item.width) / width,
          (item.y + item.height) / height,
        ];
      if (mark.marktype === "symbol")
        entry.box = [item.x / width, item.y / height];
      marks.push(entry);
    }
  };
  visitMark(view.scenegraph().root, {}, "");
  view.finalize();
  return marks;
}

async function goldens(): Promise<string> {
  const csv = workouts();
  const output = {
    generator: "scripts/vega-lite/parity-goldens.ts",
    data: { workouts: csv },
    cases: [] as unknown[],
  };
  for (const item of cases) {
    const marks = await run(item.spec, csv, item.fields);
    if (marks.length === 0)
      throw new Error(
        `${item.name}: the engine drew no marks with ${item.fields.join(", ")}`,
      );
    // `source` is the spec as written: Vega-Lite names derived fields in its key order.
    output.cases.push({
      ...item,
      source: JSON.stringify(item.spec),
      geometry: item.geometry ?? false,
      marks,
    });
  }
  // One mark per line keeps the file small and its diffs readable.
  const casesText = output.cases.map((item) => {
    const { marks, ...rest } = item as { marks: GoldenMark[] };
    const head = JSON.stringify(rest).slice(0, -1);
    return `  ${head},"marks":[\n${marks.map((mark) => `   ${JSON.stringify(mark)}`).join(",\n")}\n  ]}`;
  });
  const text = `{\n "generator": ${JSON.stringify(output.generator)},\n "data": ${JSON.stringify(output.data)},\n "cases": [\n${casesText.join(",\n")}\n ]\n}\n`;
  JSON.parse(text);
  return text;
}

const text = await goldens();
if (process.argv.includes("--check")) {
  const current = readFileSync(GOLDEN_PATH, "utf8");
  if (current !== text) {
    console.error(
      `${GOLDEN_PATH} is stale: run bun scripts/vega-lite/parity-goldens.ts`,
    );
    process.exit(1);
  }
  console.log("parity goldens are current");
} else {
  writeFileSync(GOLDEN_PATH, text);
  console.log(`wrote ${GOLDEN_PATH}`);
}
