import { readFileSync } from "node:fs";

import { describe, expect, test } from "vitest";

import {
  checkView,
  checkViewWithLinks,
  describeBytes,
  layoutDivs,
  loadSubset,
  reason,
  sourcePaths,
  type FileProbe,
} from "../src/view-check/check-view.js";
import { checkControlsAgainst, controlDefaults, readControls } from "../src/view-check/controls.js";
import {
  loadLiveDocuments,
  readSourcePath,
  sourceRequest,
  type SourceProbe,
} from "../src/view-check/sources.js";
import type { SourceDescription } from "../src/types.js";

const subset = loadSubset();

function probe(files: Record<string, string | number>): FileProbe {
  return {
    size: (path) => {
      const file = files[path];
      return file === undefined
        ? undefined
        : typeof file === "number"
          ? file
          : Buffer.byteLength(file);
    },
    read: (path) => String(files[path] ?? ""),
  };
}

function check(blocks: object[], files: Record<string, string | number> = {}) {
  const text = blocks
    .map((block) => "```vega-lite\n" + JSON.stringify(block, null, 1) + "\n```")
    .join("\n\nProse.\n\n");
  return checkView(text, subset, probe(files), (path) => path);
}

/** Checks a document written as Markdown: its paths are the probe's names as written. */
function checkDocument(text: string, files: Record<string, string | number> = {}) {
  return checkView(text, subset, probe(files), (path) => path);
}

const laps = "lap,pace,hr\n1,4.9,122\n2,4.7,131\n";
const bars = {
  data: { url: "laps.csv" },
  mark: "bar",
  encoding: {
    x: { field: "lap", type: "ordinal" },
    y: { field: "pace", type: "quantitative", scale: { domain: [5.2, 3.7] } },
    y2: { datum: 5.2 },
    color: {
      field: "hr",
      type: "quantitative",
      scale: {
        type: "threshold",
        domain: [140, 150],
        range: ["#555", "#77f", "#9e6"],
      },
    },
  },
};

describe("check-view", () => {
  test("a block inside the subset whose file exists is ok", () => {
    const [result] = check([bars], { "laps.csv": laps });
    expect(result?.verdict).toBe("ok");
  });

  test("a missing file and an oversized one print the app's own reasons", () => {
    expect(check([bars])[0]?.errors).toEqual(["spec.data: laps.csv could not be read"]);
    expect(check([bars])[0]?.errors).toEqual([
      `spec.data: ${reason(subset, "fileUnreadable", { file: "laps.csv" })}`,
    ]);

    const [big] = check([bars], { "laps.csv": 51 * 1024 * 1024 });
    expect(big?.verdict).toBe("card");
    expect(big?.card).toEqual(["spec.data: laps.csv is 51.0 MB (cap 5.0 MB for CSV)"]);
    expect(big?.card).toEqual([
      `spec.data: ${reason(subset, "fileTooLarge", {
        file: "laps.csv",
        size: describeBytes(51 * 1024 * 1024),
        cap: describeBytes(subset.limits.csvBytes),
        type: "CSV",
      })}`,
    ]);
  });

  test("marks, channels, and transforms outside the table draw via Vega, with why", () => {
    const results = check(
      [
        { ...bars, mark: "trail" },
        { ...bars, encoding: { ...bars.encoding, radius: { field: "hr" } } },
        { ...bars, transform: [{ density: "hr" }] },
        { ...bars, transform: [{ calculate: "random() * 2", as: "r" }] },
      ],
      { "laps.csv": laps },
    );
    expect(results.map((result) => result.verdict)).toEqual(["vega", "vega", "vega", "vega"]);
    // Why the native renderer does not draw it, after the location the app does not need.
    expect(results[0]?.outside).toEqual(["spec.mark: uses the `trail` mark"]);
    expect(results[1]?.outside).toEqual(["spec.encoding.radius: uses the `radius` channel"]);
    expect(results[2]?.outside).toEqual(["spec.transform[0]: uses the `density` transform"]);
    expect(results[3]?.outside).toEqual([
      "spec.transform[0]: expression function random() is outside the subset",
    ]);
  });

  test("a spec Vega-Lite itself rejects is invalid, with its compiler's reason", () => {
    const [pie] = check([{ ...bars, mark: "pie" }], { "laps.csv": laps });
    expect(pie?.verdict).toBe("invalid");
    expect(pie?.outside).toEqual(["spec.mark: uses the `pie` mark"]);
    expect(pie?.errors[0]).toMatch(/^Vega-Lite can't compile it: /);
  });

  test("facets and concats are native one level deep and read their own files", () => {
    const facet = {
      data: { url: "laps.csv" },
      facet: { field: "hr", type: "ordinal" },
      spec: { mark: "bar", encoding: bars.encoding },
    };
    const concat = {
      hconcat: [bars, { ...bars, data: { url: "splits.csv" } }],
    };
    const [faceted, missing, present, nested] = [
      ...check([facet], { "laps.csv": laps }),
      ...check([concat], { "laps.csv": laps }),
      ...check([concat], { "laps.csv": laps, "splits.csv": laps }),
      ...check([{ vconcat: [facet, bars] }], { "laps.csv": laps }),
    ];
    expect(faceted?.verdict).toBe("ok");
    expect(missing?.verdict).toBe("invalid");
    expect(missing?.errors).toEqual([
      `spec.hconcat[1].data: ${reason(subset, "fileUnreadable", { file: "splits.csv" })}`,
    ]);
    expect(present?.verdict).toBe("ok");
    // A param a facet's view defines is the block's own.
    const [scrubbed] = check(
      [
        {
          ...facet,
          spec: {
            layer: [
              { mark: "bar", encoding: bars.encoding },
              {
                params: [
                  { name: "lap", select: { type: "point", encodings: ["x"], on: "pointermove" } },
                ],
                mark: "rule",
                encoding: {
                  x: bars.encoding.x,
                  opacity: { condition: { param: "lap", value: 1 }, value: 0 },
                },
              },
            ],
          },
        },
      ],
      { "laps.csv": laps },
    );
    expect([scrubbed?.verdict, ...(scrubbed?.errors ?? [])]).toEqual(["ok"]);
    expect(nested?.verdict).toBe("vega");
    expect(nested?.outside).toEqual([
      "spec.vconcat[0].facet: nests `facet` in a composed view",
      "spec.vconcat[0].spec: nests `spec` in a composed view",
    ]);
  });

  test("histograms, small multiples, trends, bands and shares are native", () => {
    const rides = "date,sport,watts,km\n2026-01-01,Ride,180,40\n2026-01-02,Run,0,10\n";
    const x = { field: "date", type: "temporal" };
    const results = check(
      [
        {
          data: { url: "rides.csv" },
          mark: "bar",
          encoding: { x: { field: "watts", bin: { maxbins: 20 } }, y: { aggregate: "count" } },
        },
        {
          data: { url: "rides.csv" },
          mark: "point",
          encoding: {
            x,
            y: { field: "km", type: "quantitative" },
            facet: { field: "sport", columns: 2 },
          },
        },
        {
          data: { url: "rides.csv" },
          repeat: ["km", "watts"],
          columns: 2,
          spec: {
            mark: "line",
            encoding: { x, y: { field: { repeat: "repeat" }, type: "quantitative" } },
          },
        },
        {
          data: { url: "rides.csv" },
          transform: [
            { loess: "km", on: "watts", bandwidth: 0.5 },
            { regression: "km", on: "watts", method: "poly", order: 2, as: ["w", "k"] },
          ],
          mark: "line",
          encoding: {
            x: { field: "w", type: "quantitative" },
            y: { field: "k", type: "quantitative" },
          },
        },
        {
          data: { url: "rides.csv" },
          mark: { type: "errorband", extent: "stdev" },
          encoding: { x, y: { field: "km", type: "quantitative" } },
        },
        {
          data: { url: "rides.csv" },
          mark: { type: "errorbar", ticks: true },
          encoding: {
            x: { field: "sport", type: "nominal" },
            y: { field: "km", type: "quantitative" },
          },
        },
        {
          data: { url: "rides.csv" },
          transform: [
            { joinaggregate: [{ op: "sum", field: "km", as: "total" }] },
            { window: [{ op: "sum", field: "km", as: "running" }], sort: [{ field: "date" }] },
          ],
          mark: "area",
          encoding: {
            x,
            y: { field: "km", type: "quantitative", stack: "normalize" },
            color: { field: "sport", type: "nominal" },
          },
        },
        {
          data: { url: "rides.csv" },
          mark: "tick",
          encoding: {
            x: { field: "km", type: "quantitative" },
            y: { field: "sport", type: "nominal" },
          },
        },
      ],
      { "rides.csv": rides },
    );
    expect(results.map((result) => [result.verdict, ...result.outside, ...result.errors])).toEqual(
      results.map(() => ["ok"]),
    );
    // What stays with the engine says so.
    const [boxplot, binnedColor] = check(
      [
        {
          data: { url: "rides.csv" },
          mark: "boxplot",
          encoding: {
            x: { field: "sport", type: "nominal" },
            y: { field: "km", type: "quantitative" },
          },
        },
        {
          data: { url: "rides.csv" },
          mark: "point",
          encoding: {
            x,
            y: { field: "km", type: "quantitative" },
            color: { field: "watts", type: "quantitative", bin: true },
          },
        },
      ],
      { "rides.csv": rides },
    );
    expect(boxplot?.outside).toEqual(["spec.mark: uses the `boxplot` mark"]);
    expect(binnedColor?.outside).toEqual(["spec.encoding.color.bin: bins the `color` channel"]);
  });

  test("rows past the native inline cap draw via Vega up to the engine's cap", () => {
    const inline = {
      data: {
        values: Array.from({ length: subset.limits.inlineRows + 1 }, (_, index) => ({
          lap: index,
        })),
      },
      mark: "bar",
      encoding: { x: { field: "lap", type: "ordinal" } },
    };
    const binned = {
      data: { url: "laps.csv" },
      transform: [{ density: "lap" }],
      mark: "area",
      encoding: {
        x: { field: "value", type: "quantitative" },
        y: { field: "density", type: "quantitative" },
      },
    };
    const long =
      "lap\n" + Array.from({ length: subset.limits.engineRows + 1 }, (_, i) => i).join("\n");
    const [some] = check([inline]);
    const [tooMany] = check([binned], { "laps.csv": long });
    expect(some?.verdict).toBe("vega");
    expect(tooMany?.verdict).toBe("card");
    expect(tooMany?.card).toEqual([
      reason(subset, "engineTooManyRows", {
        rows: "5,001",
        cap: "5,000",
      }),
    ]);
  });

  test("data off the device is a card", () => {
    const [remote] = check([{ ...bars, data: { url: "https://example.com/laps.csv" } }]);
    expect(remote?.verdict).toBe("card");
    expect(remote?.card[0]).toContain("data must be a local file");
  });

  test("grouped bars are inside the subset", () => {
    const grouped = {
      data: { url: "laps.csv" },
      mark: "bar",
      encoding: {
        x: { field: "lap", type: "ordinal" },
        xOffset: { field: "hr" },
        y: { field: "pace", type: "quantitative" },
        color: { field: "hr" },
      },
    };
    const [barsByHour, horizontal] = check(
      [
        grouped,
        {
          ...grouped,
          encoding: {
            y: grouped.encoding.x,
            yOffset: grouped.encoding.xOffset,
            x: grouped.encoding.y,
            color: grouped.encoding.color,
          },
        },
      ],
      { "laps.csv": laps },
    );
    expect(barsByHour?.verdict).toBe("ok");
    expect(barsByHour?.outside).toEqual([]);
    expect(horizontal?.verdict).toBe("ok");
  });

  test("a param on a layer parent, and one only another block defines, are invalid", () => {
    const tap = { name: "lap", select: { type: "point", fields: ["lap"] } };
    const parent = {
      data: { url: "laps.csv" },
      params: [tap],
      layer: [{ mark: "bar", encoding: bars.encoding }],
    };
    const reader = {
      ...bars,
      encoding: {
        ...bars.encoding,
        opacity: { condition: { param: "lap", value: 1 }, value: 0.3 },
      },
    };
    const definer = { ...bars, params: [tap] };
    const [onParent, , readsForeign] = check([parent, definer, reader], {
      "laps.csv": laps,
    });
    expect(onParent?.errors[0]).toContain("[layer parent]");
    // Params are block-local: another block's `lap` is not this one's.
    expect(readsForeign?.errors).toEqual(["spec.encoding.opacity.condition: unknown param 'lap'"]);
  });

  test("the selections the app draws pass; other events, encodings, and types do not", () => {
    let count = 0;
    const withParam = (select: unknown, bind?: unknown) => ({
      ...bars,
      params: [
        {
          name: `pick${++count}`,
          select,
          ...(bind === undefined ? {} : { bind }),
        },
      ],
      encoding: {
        ...bars.encoding,
        opacity: {
          condition: { param: `pick${count}`, empty: false, value: 1 },
          value: 0.3,
        },
      },
    });
    const results = check(
      [
        withParam({ type: "point", fields: ["lap"] }),
        withParam({
          type: "point",
          encodings: ["x"],
          on: "pointermove",
          nearest: true,
        }),
        withParam({ type: "interval", encodings: ["x"] }),
        withParam({ type: "interval", encodings: ["y"] }),
        withParam({ type: "point", on: "dblclick" }),
        withParam({ type: "point", encodings: ["theta"] }),
        withParam({ type: "multi" }),
        withParam({ type: "point", fields: ["lap"], clear: "dblclick" }),
        withParam({ type: "point", fields: ["lap"] }, "legend"),
        withParam({ type: "point", fields: ["lap"] }, { input: "select" }),
      ],
      { "laps.csv": laps },
    );
    expect(results.map((result) => result.verdict)).toEqual([
      "ok",
      "ok",
      "ok",
      "vega",
      "vega",
      "vega",
      "invalid",
      "ok",
      "ok",
      "vega",
    ]);
    expect(results[9]?.outside[0]).toContain("binds a param to a control");
    expect(results[3]?.outside[0]).toContain("brushes an interval off x");
    expect(results[4]?.outside[0]).toContain("dblclick");
    expect(results[5]?.outside[0]).toContain("selects on the `theta` encoding");
    expect(results[6]?.errors[0]).toContain("selection type `multi`");
    expect(results[7]?.warnings).toEqual(["spec.params 'pick8': select.clear ignored"]);
  });

  test("labelExpr may use the subset's functions", () => {
    const paced = {
      ...bars,
      encoding: {
        ...bars.encoding,
        y: {
          ...bars.encoding.y,
          axis: {
            labelExpr: "floor(datum.value) + ':' + round((datum.value % 1) * 60)",
          },
        },
      },
    };
    expect(check([paced], { "laps.csv": laps })[0]?.verdict).toBe("ok");
  });
});

describe("check-view data sources and fence words", () => {
  const named = {
    data: { name: "laps" },
    mark: "bar",
    encoding: {
      x: { field: "lap", type: "ordinal" },
      y: { field: "pace", type: "quantitative" },
    },
  };

  test("a spec that names its data has none to read: invalid, with the app's reason", () => {
    const [result] = check([named]);
    expect(result?.verdict).toBe("invalid");
    expect(result?.errors).toEqual([`spec.data: ${reason(subset, "dataNeedsSource")}`]);
  });

  test("a name the spec's own datasets hold is data, drawn by the engine", () => {
    const [result] = check([{ ...named, datasets: { laps: [{ lap: 1, pace: 4.9 }] } }]);
    expect(result?.verdict).toBe("vega");
    expect(result?.errors).toEqual([]);
  });

  test("words after a fence's language are unknown and ignored: a warning, not a failure", () => {
    const doc = [
      "```vega-lite id=pace\n" + JSON.stringify(bars) + "\n```",
      "```csv src=laps.csv\n```",
      "```csv select=lap\nlap,note\n1,easy\n```",
    ].join("\n\n");
    const results = checkDocument(doc, { "laps.csv": laps });
    expect(results.map((result) => [result.fence, result.verdict])).toEqual([
      [undefined, "ok"],
      ["csv", "ok"],
      ["csv", "ok"],
    ]);
    expect(results.map((result) => result.warnings)).toEqual([
      ["unknown fence word `id=pace`: the app reads only the language and ignores it"],
      ["unknown fence word `src=laps.csv`: the app reads only the language and ignores it"],
      ["unknown fence word `select=lap`: the app reads only the language and ignores it"],
    ]);
  });
});

describe("check-view embedded files and linked blocks", () => {
  const lapBars = {
    data: { url: "laps.csv" },
    mark: "bar",
    encoding: {
      x: { field: "lap", type: "ordinal" },
      y: { field: "hr", type: "quantitative" },
    },
  };
  const withChart = (rest: string): string =>
    `\`\`\`vega-lite\n${JSON.stringify(lapBars)}\n\`\`\`\n\n${rest}\n`;
  const route = JSON.stringify({ type: "FeatureCollection", features: [] });

  test("an embedded table and map, a table sharing a chart's column, and a map fence take part; a plain csv does not", () => {
    const results = checkDocument(
      withChart(
        "![[laps.csv]]\n\n![Route](route.geojson)\n\n```csv\nlap,note\n1,easy\n```\n\n```csv\nday,mood\n1,ok\n```\n\n```geojson\n{}\n```",
      ),
      { "laps.csv": laps, "route.geojson": route },
    );
    expect(results.map((result) => [result.fence, result.embed, result.verdict])).toEqual([
      [undefined, undefined, "ok"],
      ["csv", "laps.csv", "ok"],
      ["geojson", "route.geojson", "ok"],
      ["csv", undefined, "ok"],
      ["geojson", undefined, "ok"],
    ]);
  });

  test("an embed reads its file the way data.url does: missing, too large, off the device, a map that is not JSON", () => {
    const doc = withChart(
      "![[gone.csv]]\n\n![[big.tsv]]\n\n![](https://x.dev/a.csv)\n\n![[route.geojson|The route]]",
    );
    const [, gone, big, remote, map] = checkDocument(doc, {
      "laps.csv": laps,
      "big.tsv": subset.limits.csvBytes + 1,
      "route.geojson": "{not json",
    });
    expect(gone?.verdict).toBe("invalid");
    expect(gone?.errors).toEqual([reason(subset, "fileUnreadable", { file: "gone.csv" })]);
    expect(big?.verdict).toBe("card");
    expect(big?.card[0]).toMatch(/^big\.tsv is /);
    expect(remote?.verdict).toBe("invalid");
    expect(remote?.errors).toEqual([
      reason(subset, "notLocalFile", { url: "https://x.dev/a.csv" }),
    ]);
    expect(map?.embed).toBe("route.geojson");
    expect(map?.errors).toEqual(["route.geojson is not valid JSON: the map shows that instead"]);
  });

  test("XML and binary geo embeds (gpx, kml, tcx, fit) classify as maps without requiring JSON syntax", () => {
    const results = checkDocument("![[run.gpx]]\n\n![[harbor.kml]]\n\n![[tempo.tcx]]\n\n![[loop.fit]]\n", {
      "run.gpx": "<gpx/>",
      "harbor.kml": "<kml/>",
      "tempo.tcx": "<TrainingCenterDatabase/>",
      "loop.fit": 1_405,
    });
    expect(results.map((result) => [result.fence, result.draws, result.verdict])).toEqual([
      ["gpx", "map", "ok"],
      ["kml", "map", "ok"],
      ["tcx", "map", "ok"],
      ["fit", "map", "ok"],
    ]);
  });

  test("a wiki embed reads from the workspace root unless it starts ./; a Markdown embed from the document's folder", () => {
    const files = { "notes/laps.csv": laps, "laps.csv": laps };
    const results = checkView(
      "![[laps.csv]]\n\n![[./laps.csv]]\n\n![](laps.csv)\n\n![[notes/laps.csv]]\n",
      subset,
      probe(files),
      (path) => `notes/${path.replace(/^\.\//, "")}`,
      (path) => path,
    );
    expect(results.map((result) => result.verdict)).toEqual(["ok", "ok", "ok", "ok"]);
  });

  test("a bare wiki embed the workspace root has no file for is read once beside the note, as the app reads it", () => {
    const beside = (path: string): string => `notes/sub/${path}`;
    const found = checkView(
      "![[data/x.csv]]\n",
      subset,
      probe({ "notes/sub/data/x.csv": laps }),
      beside,
      (path) => path,
    );
    expect(found[0]?.verdict).toBe("ok");
    // The note's copy is the one read, so a note-folder file over the cap is the app's card.
    const card = checkView(
      "![[data/x.csv]]\n",
      subset,
      probe({ "notes/sub/data/x.csv": subset.limits.csvBytes + 1 }),
      beside,
      (path) => path,
    );
    expect(card[0]?.verdict).toBe("card");
    // A root file wins when both exist, as it does in the app.
    const rootWins = checkView(
      "![[data/x.csv]]\n",
      subset,
      probe({ "data/x.csv": laps, "notes/sub/data/x.csv": subset.limits.csvBytes + 1 }),
      beside,
      (path) => path,
    );
    expect(rootWins[0]?.verdict).toBe("ok");
  });

  test("an embed missing under both readings says so", () => {
    const missing = checkView(
      "![[laps.csv]]\n",
      subset,
      probe({}),
      (path) => `notes/${path}`,
      (path) => path,
    );
    expect(missing[0]?.errors).toEqual([
      `${reason(subset, "fileUnreadable", { file: "laps.csv" })}: not beside this note, nor at the workspace root`,
    ]);
  });

  test("embeds in code are code, and other files embed without being checked here", () => {
    const results = checkDocument(
      "```md\n![[laps.csv]]\n```\n\nSee `![[laps.csv]]` and ![[photo.png]] and ![](clip.mp4).\n",
    );
    expect(results).toEqual([]);
  });
});

describe("check-view bare wiki paths in a note", () => {
  const note = (path: string): string => `notes/sub/${path.replace(/^\.\//, "")}`;
  const paths = (text: string, inNote = true) =>
    checkViewWithLinks(
      text,
      subset,
      probe({ "notes/sub/data/x.csv": laps, "data/x.csv": laps }),
      inNote ? note : (path) => path,
      (path) => path,
    ).pathWarnings;

  test("a bare wiki embed or link in a note warns and suggests the ./ form; a rooted note has nothing to say", () => {
    expect(
      paths("![[data/x.csv]]\n\n[[data/x.csv|laps]]\n").map((warning) => warning.message),
    ).toEqual([
      "![[data/x.csv]] reads from the workspace root, not this note's folder: write `./data/x.csv`",
      "[[data/x.csv]] reads from the workspace root, not this note's folder: write `./data/x.csv`",
    ]);
    // The note is the workspace root: the two readings agree, so the bare form is unambiguous.
    expect(paths("![[data/x.csv]]\n", false)).toEqual([]);
  });

  test("a path that names where it reads from never warns: ./, ../, /, ~/, a scheme, a heading, code", () => {
    expect(
      paths(
        "![[./data/x.csv]]\n\n![[../x.csv]]\n\n![[/tmp/x.csv]]\n\n![[~/notes/x.csv]]\n\n[[#Setup]]\n\n[[https://x.dev/x.csv]]\n\n`![[data/x.csv]]`\n\n```md\n![[data/x.csv]]\n```\n",
      ),
    ).toEqual([]);
  });
});

describe("check-view layouts", () => {
  test("a top-level layout-ncol div lists its columns and cells, Quarto's way", () => {
    const doc = [
      "Intro.",
      "",
      "::: {layout-ncol=2}",
      "## Laps",
      "![[laps.csv]]",
      "",
      "```vega-lite",
      "{}",
      "```",
      "",
      "::: {.note}",
      "One cell of two paragraphs.",
      "",
      "The second.",
      ":::",
      "",
      "A last paragraph.",
      ":::",
    ].join("\n");
    // The heading joins the table; the chart, the nested div and the paragraph are a cell each.
    expect(layoutDivs(doc)).toEqual([{ line: 3, columns: 2, cells: 4, warnings: [] }]);
  });

  test("a nested layout, a layout-ncol that is not a count, and a div that never closes warn", () => {
    const nested = layoutDivs("::: note\n::: {layout-ncol=2}\nA\n:::\n:::\n");
    expect(nested).toEqual([
      {
        line: 2,
        columns: 0,
        cells: 0,
        warnings: [
          "it sits inside the div at L1: only a top-level div lays out, so its blocks draw plainly",
        ],
      },
    ]);
    expect(layoutDivs("::: {layout-ncol=two}\nA\n:::\n")[0]?.warnings).toEqual([
      "layout-ncol=two is not a column count: the div's blocks draw plainly",
    ]);
    const open = layoutDivs('::: {layout-ncol="3"}\nA\n\nB\n');
    expect(open).toEqual([
      {
        line: 1,
        columns: 3,
        cells: 2,
        warnings: [
          "it never closes, so its cells run to the end of the document: end it with a `:::` line",
        ],
      },
    ]);
    // A fence line inside code is code.
    expect(layoutDivs("```md\n::: {layout-ncol=2}\n```\n")).toEqual([]);
  });

  test("the layouts come with the blocks", () => {
    const { layouts } = checkViewWithLinks(
      "::: {layout-ncol=2}\nA\n\nB\n:::\n",
      subset,
      probe({}),
      (path) => path,
    );
    expect(layouts).toEqual([{ line: 1, columns: 2, cells: 2, warnings: [] }]);
  });
});

describe("check-view link check", () => {
  const run = "km,pace,hr,lap\n0.1,5.2,120,1\n0.2,5.1,124,1\n";
  const lineChart = (title: string, field: string, url = "run.csv") => ({
    title,
    data: { url },
    mark: "line",
    encoding: {
      x: { field, type: "quantitative" },
      y: { field: "pace", type: "quantitative" },
    },
  });
  const fence = (spec: object) => "```vega-lite\n" + JSON.stringify(spec) + "\n```";
  const route = (properties: object) =>
    "```geojson\n" +
    JSON.stringify({
      type: "FeatureCollection",
      features: [
        {
          type: "Feature",
          properties,
          geometry: {
            type: "LineString",
            coordinates: [
              [0, 0],
              [1, 1],
            ],
          },
        },
      ],
    }) +
    "\n```";
  const files = {
    "run.csv": run,
    "laps.csv": laps,
    "other.csv": "t,pace\n1,5\n",
  };

  test("a chart's x, its categories and id-like columns link every block that has them", () => {
    const doc = [
      fence(lineChart("Pace", "km")),
      fence(lineChart("HR", "km")),
      route({ coordinateProperties: { km: [0, 1], hr: [120, 130] } }),
      "![[run.csv]]",
      fence({ ...bars, title: "Laps" }),
    ].join("\n\n");
    const { blocks, links } = checkViewWithLinks(doc, subset, probe(files), (path) => path);
    expect(blocks.map((block) => block.verdict)).toEqual(["ok", "ok", "ok", "ok", "ok"]);
    expect(blocks.flatMap((block) => block.warnings)).toEqual([]);
    // `pace` and `hr` are measures: no tap or scrub shares them, so they link nothing.
    expect(links).toEqual([
      { column: "km", members: ['"Pace"', '"HR"', "geojson L9", "run.csv"] },
      { column: "lap", members: ['"Pace"', '"HR"', "run.csv", '"Laps"'] },
    ]);
  });

  test("a link column holding numbers in one block and text in another warns", () => {
    const results = checkDocument(
      [fence(bars), "```csv\nlap,note\nL1,easy\nL2,hard\n```"].join("\n\n"),
      files,
    );
    expect(results.map((result) => result.warnings)).toEqual([
      [],
      ["[link] 'lap' is text here but number in vega-lite L1 (L1): its values never match"],
    ]);
  });

  test("columns follow the transforms", () => {
    // `calculate` makes km from metres; an aggregate keeps only its groups, so lap but no km.
    const fromMetres = {
      ...lineChart("Metres", "km", "other.csv"),
      transform: [{ calculate: "datum.t / 1000", as: "km" }],
    };
    const byLap = {
      title: "By lap",
      data: { url: "run.csv" },
      transform: [{ aggregate: [{ op: "mean", field: "hr", as: "hr" }], groupby: ["lap"] }],
      mark: "bar",
      encoding: { x: { field: "lap", type: "ordinal" }, y: { field: "hr", type: "quantitative" } },
    };
    const { links } = checkViewWithLinks(
      [fence(lineChart("Pace", "km")), fence(fromMetres), fence(byLap)].join("\n\n"),
      subset,
      probe(files),
      (path) => path,
    );
    expect(links).toEqual([
      { column: "km", members: ['"Pace"', '"Metres"'] },
      { column: "lap", members: ['"Pace"', '"By lap"'] },
    ]);
  });
});

describe("check-view on the guidance doc's example", () => {
  const doc = readFileSync(new URL("../../dev/vega-lite-views.md", import.meta.url), "utf8");

  test("the example in dev/vega-lite-views.md lays its table file beside the chart that reads it", () => {
    // The example writes one file beside the note, `./runs/miles.csv`, for the table and the chart.
    const fromNote = (path: string): string => path.replace(/^\.\//, "");
    const { blocks, links, layouts, pathWarnings } = checkViewWithLinks(
      doc,
      subset,
      probe({ "runs/miles.csv": "mile,pace\n1,4.9\n2,4.7\n" }),
      fromNote,
    );
    expect(blocks.map((result) => [result.fence, result.verdict])).toEqual([
      ["csv", "ok"],
      [undefined, "ok"],
    ]);
    expect(links).toEqual([{ column: "mile", members: ["miles.csv", '"Mile splits"'] }]);
    expect(layouts).toEqual([{ line: expect.any(Number), columns: 2, cells: 2, warnings: [] }]);
    expect(pathWarnings).toEqual([]);
  });
});

describe("check-view live sources", () => {
  const series: SourceDescription = {
    name: "metrics/series",
    kind: "rows",
    description: "Samples.",
    params: {
      properties: {
        range: { type: "string", default: "24h", description: "How far back." },
        period: { enum: ["auto", "1m", "5m"], default: "auto" },
      },
    },
    columns: { t: "Time", host_cpu: "Host CPU, %" },
    extension: "metrics",
  };
  const csv = "t,host_cpu\n2026-11-28T00:00:00Z,12\n2026-11-28T00:05:00Z,14\n";
  const server = (answers: Record<string, { status: number; body: string }>): SourceProbe => ({
    catalog: [series],
    answers: new Map(Object.entries(answers)),
  });
  const chart = (url: string, encoding: object, rest: object = {}) =>
    "```vega-lite\n" +
    JSON.stringify({ data: { url }, mark: "line", encoding, ...rest }) +
    "\n```\n";
  const cpu = {
    x: { field: "t", type: "temporal" },
    y: { field: "host_cpu", type: "quantitative" },
  };

  test("finds every source path a document reads, in specs at any depth and in embeds", () => {
    const doc =
      chart("datasource:metrics/series.csv?range=7d", cpu, {
        layer: [{ data: { url: "datasource:metrics/series.csv?shift=7d" }, mark: "line" }],
      }) + "\n![](datasource:example/places.geojson)\n\n![[laps.csv]]\n";
    expect(sourcePaths(doc)).toEqual([
      "datasource:metrics/series.csv?range=7d",
      "datasource:metrics/series.csv?shift=7d",
      "datasource:example/places.geojson",
    ]);
  });

  test("a source the server answers is data: its rows count and its columns are the chart's fields", () => {
    const url = "datasource:metrics/series.csv?range=7d";
    const [ok] = checkView(
      chart(url, cpu),
      subset,
      probe({}),
      (path) => path,
      undefined,
      server({ [url]: { status: 200, body: csv } }),
    );
    expect(ok).toMatchObject({ verdict: "ok", errors: [], warnings: [] });

    // A field the source does not have draws nothing: invalid, with the source described.
    const wrong = { ...cpu, y: { field: "cpu_pct", type: "quantitative" } };
    const [bad] = checkView(
      chart(url, wrong),
      subset,
      probe({}),
      (path) => path,
      undefined,
      server({ [url]: { status: 200, body: csv } }),
    );
    expect(bad?.verdict).toBe("invalid");
    expect(bad?.errors).toEqual([
      'spec.encoding.y.field: "cpu_pct" is not a column of metrics/series (t, host_cpu)',
    ]);
    expect(bad?.describe?.[0]).toBe("datasource:metrics/series.csv");

    // A field a transform makes is the chart's own.
    const derived = chart(
      url,
      { ...cpu, y: { field: "cpu_pct", type: "quantitative" } },
      {
        transform: [{ calculate: "datum.host_cpu / 100", as: "cpu_pct" }],
      },
    );
    expect(
      checkView(
        derived,
        subset,
        probe({}),
        (path) => path,
        undefined,
        server({ [url]: { status: 200, body: csv } }),
      )[0]?.errors,
    ).toEqual([]);
  });

  test("the server's refusal is the block's error, with the source's parameters and columns", () => {
    const url = "datasource:metrics/series.csv?period=10m";
    const body = JSON.stringify({
      error: {
        code: "invalid_param",
        message: 'metrics/series: period is "10m"; choose auto, 1m or 5m',
        param: "period",
      },
    });
    const [result] = checkView(
      chart(url, cpu),
      subset,
      probe({}),
      (path) => path,
      undefined,
      server({ [url]: { status: 400, body } }),
    );
    expect(result?.verdict).toBe("invalid");
    expect(result?.errors).toEqual([
      'spec.data: metrics/series: period is "10m"; choose auto, 1m or 5m',
    ]);
    expect(result?.describe).toEqual([
      "datasource:metrics/series.csv",
      "  Samples.",
      "  table (CSV) · extension metrics",
      "  params:",
      "    range   text; default 24h — How far back.",
      "    period  one of auto | 1m | 5m; default auto",
      "  columns:",
      "    t         Time",
      "    host_cpu  Host CPU, %",
    ]);
  });

  test("usermeta marks a chart live and names its headline, whose table is checked like its data", () => {
    const url = "datasource:metrics/series.csv";
    const now = "datasource:metrics/now.csv";
    const answers = {
      [url]: { status: 200, body: csv },
      [now]: { status: 200, body: "key,value\nCPU,12%\n" },
    };
    const marked = (usermeta: object): string => chart(url, cpu, { usermeta });
    const doc = marked({ live: true, headline: { url: now, key: "CPU" } });
    expect(sourcePaths(doc)).toEqual([url, now]);
    const [ok] = checkView(doc, subset, probe({}), (path) => path, undefined, server(answers));
    expect(ok).toMatchObject({ verdict: "ok", errors: [], warnings: [] });

    // A headline the server refuses is the chart's card, as a refused data path is.
    const refused = JSON.stringify({
      error: {
        code: "unknown_data_source",
        message: 'no data source "metrics/now" on this server',
      },
    });
    const [bad] = checkView(
      doc,
      subset,
      probe({}),
      (path) => path,
      undefined,
      server({ ...answers, [now]: { status: 404, body: refused } }),
    );
    expect(bad?.verdict).toBe("invalid");
    expect(bad?.errors).toEqual([
      'spec.usermeta.headline: no data source "metrics/now" on this server',
    ]);

    // A mark of the wrong shape is not read; the chart draws without it.
    const [loose] = checkView(
      marked({ live: "yes", headline: { url: now }, note: "mine" }),
      subset,
      probe({}),
      (path) => path,
      undefined,
      server(answers),
    );
    expect(loose?.verdict).toBe("ok");
    expect(loose?.warnings).toEqual([
      "spec.usermeta.live: not true or false, so the app does not read it",
      "spec.usermeta.headline: needs `url` and `key` as text, so the app does not read it",
    ]);
  });

  test("a path whose name is outside the grammar is never sent to the server", () => {
    expect(sourceRequest("datasource:metrics/series.csv?range=7d")).toEqual({
      name: "metrics/series",
      route: "/data-sources/metrics/series.csv?range=7d",
    });
    // Sent as written, the dot segments would reach another owner route with the owner token.
    for (const path of [
      "datasource:../../host/contents/etc/hosts",
      "datasource:../../files/current?path=/etc/hosts",
      "datasource:metrics/../../server/info.csv",
      "datasource:metrics/series.x/../../y",
    ])
      expect(sourceRequest(path).route).toBeUndefined();
    // An extension holding a slash stays one segment: the server answers wrong_format.
    expect(sourceRequest("datasource:metrics/series.x/y").route).toBe(
      "/data-sources/metrics/series.x%2Fy",
    );
  });

  test("an unknown source lists what the server offers; an unreachable server leaves the path unchecked", () => {
    const url = "datasource:metric/series.csv";
    const body = JSON.stringify({
      error: {
        code: "unknown_data_source",
        message: 'no data source "metric/series" on this server; did you mean "metrics/series"?',
      },
    });
    const [unknown] = checkDocument(`![](${url})\n`, {});
    expect(unknown?.warnings[0]).toMatch(/is not checked/);
    const [embed] = checkView(
      `![](${url})\n`,
      subset,
      probe({}),
      (path) => path,
      undefined,
      server({ [url]: { status: 404, body } }),
    );
    expect(embed?.errors).toEqual([
      'no data source "metric/series" on this server; did you mean "metrics/series"?',
    ]);
    expect(embed?.describe).toEqual(["the server offers: metrics/series"]);
    const away: SourceProbe = {
      unavailable: "the Oppi server was not reached (no socket)",
      catalog: [],
      answers: new Map(),
    };
    const [unchecked] = checkView(
      chart(url, cpu),
      subset,
      probe({}),
      (path) => path,
      undefined,
      away,
    );
    expect(unchecked).toMatchObject({ verdict: "ok", errors: [] });
    expect(unchecked?.warnings).toEqual([
      "spec.data: datasource:metric/series.csv is not checked: the Oppi server was not reached (no socket)",
    ]);
  });
});

describe("check-view live document controls", () => {
  const usage: SourceDescription = {
    name: "usage/daily",
    kind: "rows",
    description: "Cost per day.",
    params: { properties: { range: { type: "string" }, model: { type: "string" } } },
    columns: { day: "Day", cost: "Cost" },
    extension: "usage",
  };
  const models: SourceDescription = {
    name: "usage/models",
    kind: "rows",
    description: "Models.",
    params: { properties: { range: { type: "string" } } },
    columns: { id: "Model id", name: "Name" },
    extension: "usage",
  };
  const document = (controls: string): string =>
    `---\ntitle: Usage\ncontrols:\n${controls}\n---\n\n# Usage\n`;

  test("reads the controls a document opens with, as the app does", () => {
    const report = readControls(
      document(
        [
          "  range:  {type: range, default: 7d, options: [24h, 7d, all]}",
          "  period: {type: period, options: [1h, 1d]}",
          '  model:  {type: pick, from: "datasource:usage/models.csv", value: id, title: name, all: All models}',
          "  top:    {type: pick, options: [5, 10]}",
        ].join("\n"),
      ),
    );
    expect(report?.errors).toEqual([]);
    expect(report?.controls).toEqual([
      { name: "range", type: "range", options: ["24h", "7d", "all"], default: "7d" },
      // A period always offers auto, and opens at its first choice when none is written.
      { name: "period", type: "period", options: ["auto", "1h", "1d"], default: "auto" },
      // `all` sends nothing, so a picker with one opens at nothing.
      {
        name: "model",
        type: "pick",
        options: [],
        all: "All models",
        from: "datasource:usage/models.csv",
        value: "id",
        title: "name",
        default: undefined,
      },
      { name: "top", type: "pick", options: ["5", "10"], default: "5" },
    ]);
    expect(controlDefaults(report)).toEqual({ range: "7d", period: "auto", top: "5" });
    // Front matter without controls, and a document without front matter, are not live documents.
    expect(readControls("---\ntitle: Note\n---\n# Note\n")).toBeUndefined();
    expect(readControls("# Note\n\ncontrols:\n  range: {type: range}\n")).toBeUndefined();
  });

  test("names each control the app would leave out", () => {
    const report = readControls(
      document(
        [
          "  Range: {type: range, options: [1h]}",
          "  kind: {type: slider}",
          "  range: {type: range, options: [1h, soon]}",
          "  period: {type: period, default: 10m, options: [1m, 5m]}",
          "  pick: {type: pick}",
          "  ok: {type: pick, options: [a, b], label: Pick}",
        ].join("\n"),
      ),
    );
    expect(report?.errors).toEqual([
      'control "Range": a control\'s name is a lowercase parameter name',
      'control "kind": its type is range, period or pick',
      'control "range": option "soon" is not a duration (1h, 24h, 7d, 3mo)',
      'control "period": its default "10m" is not one of its options',
      'control "pick": a pick needs options or from',
    ]);
    expect(report?.controls.map((control) => control.name)).toEqual(["ok"]);
    expect(report?.warnings).toEqual([
      'control "ok": "label" is not read (a pick takes type, default, options, from, value, title, all)',
    ]);
    const many = readControls(
      document(
        Array.from({ length: 7 }, (_, i) => `  c${i}: {type: pick, options: [a]}`).join("\n"),
      ),
    );
    expect(many?.errors).toEqual(['control "c6": a document has at most 6 controls']);
  });

  test("sends each control's default with a read, unless the path sets that parameter itself", () => {
    const defaults = { range: "7d", model: "opus 5" };
    expect(sourceRequest("datasource:usage/daily.csv", defaults).route).toBe(
      "/data-sources/usage/daily.csv?default.model=opus%205&default.range=7d",
    );
    expect(sourceRequest("datasource:usage/daily.csv?range=24h", defaults).route).toBe(
      "/data-sources/usage/daily.csv?range=24h&default.model=opus%205",
    );
  });

  test("a path takes no # part: it is refused, never sent", () => {
    expect(sourceRequest("datasource:usage/daily.csv?range=24h#live")).toEqual({
      name: "usage/daily.csv?range=24h",
      problem:
        "datasource:usage/daily.csv?range=24h#live has a # part; a data source path takes none",
    });
  });

  test("a path's own keys are parameter names: a control's default is never written into one", () => {
    // The server would read `default.range` as a control's value; the app refuses the path.
    for (const path of [
      "datasource:usage/daily.csv?default.range=7d",
      "datasource:usage/daily.csv?range=7d&Model=x",
    ]) {
      const request = sourceRequest(path);
      expect(request.route).toBeUndefined();
      expect(request.problem).toMatch(
        /has a parameter (default\.range|Model); a parameter is a lowercase name$/,
      );
    }
    expect(sourceRequest("datasource:usage/daily.csv?range=7d&model=x").problem).toBeUndefined();
    // The words the app says of a path, for a control's `from`.
    expect(readSourcePath("usage/models.csv")).toEqual({
      problem: "usage/models.csv is not a data source path",
    });
    expect(readSourcePath("datasource:usage/models.json")).toEqual({
      problem:
        "datasource:usage/models.json must end in .csv for a table, .geojson for a map or .audio for a track",
    });
    expect(readSourcePath("datasource:radio/now.audio?station=jazz")).toEqual({
      problem:
        "datasource:radio/now.audio?station=jazz is audio; a chart, table or map reads .csv or .geojson",
    });
    expect(readSourcePath(" datasource:usage/models.csv?top=5 ")).toEqual({
      name: "usage/models",
      extension: "csv",
    });
  });

  // The app reads front matter from its tree-sitter YAML tree and this checker from the text.
  // Both are run over the same documents (`LiveDocumentContractTests` in the app), so a
  // document the checker passes is one the app reads the same way.
  test("reads every front-matter case as the contract says, as the app does", () => {
    const cases = loadLiveDocuments().document.frontMatter.cases;
    expect(cases.length).toBeGreaterThanOrEqual(40);
    for (const item of cases) {
      const report = readControls(`---\n${item.yaml}---\nbody\n`);
      const read = report && {
        controls: report.controls.map((control) => ({
          name: control.name,
          type: control.type,
          default: control.default ?? null,
          options: control.from === undefined ? control.options : [],
          ...(control.from === undefined ? {} : { from: control.from }),
          ...(control.all === undefined ? {} : { all: control.all }),
        })),
        problems: report.errors,
      };
      expect({ name: item.name, read: read ?? null }).toEqual({
        name: item.name,
        read: item.reads,
      });
    }
  });

  test("says where the controls leave the YAML that is read", () => {
    const report = readControls(document("  range: &r {type: range, options: [1h]}\n  other: *r"));
    expect(report?.controls).toEqual([]);
    expect(report?.errors).toEqual(["controls: written in YAML a live document does not read"]);
    expect(report?.warnings).toEqual(["line 4: plain or quoted text is expected"]);
  });

  test("checks the controls against the sources the page reads", () => {
    const report = readControls(
      document(
        [
          "  range: {type: range, options: [24h, 7d]}",
          "  host:  {type: pick, options: [a, b]}",
          '  model: {type: pick, from: "datasource:usage/models.csv", value: slug, title: name}',
        ].join("\n"),
      ),
    )!;
    checkControlsAgainst(
      report,
      ["usage/daily", "usage/models"],
      [usage, models],
      (path) => sourceRequest(path).name,
    );
    // A control no source of the page takes feeds nothing; a picker's columns must exist.
    expect(report.warnings).toEqual(['control "host": no data source on this page takes "host"']);
    expect(report.errors).toEqual([
      'control "model": value "slug" is not a column of usage/models (id, name)',
    ]);
  });
});
