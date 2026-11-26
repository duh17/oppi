import { describe, expect, test } from "bun:test";

import { readFileSync } from "node:fs";
import { join } from "node:path";

import {
  checkView,
  checkViewWithLinks,
  describeBytes,
  fenceAttributes,
  loadSubset,
  reason,
  type FileProbe,
} from "./check-view.ts";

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

/** Checks a document written as Markdown, named data fences included. */
function checkDocument(
  text: string,
  files: Record<string, string | number> = {},
) {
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

const namedBars = {
  data: { name: "laps" },
  mark: "bar",
  encoding: {
    x: { field: "lap", type: "ordinal" },
    y: { field: "pace", type: "quantitative" },
  },
};

const lapsFence = "```csv id=laps\n" + laps + "```";

function documentWith(block: object, fence = lapsFence) {
  return `${fence}\n\n\`\`\`vega-lite\n${JSON.stringify(block, null, 1)}\n\`\`\`\n`;
}

describe("check-view", () => {
  test("a block inside the subset whose file exists is ok", () => {
    const [result] = check([bars], { "laps.csv": laps });
    expect(result?.verdict).toBe("ok");
  });

  test("a missing file and an oversized one print the app's own reasons", () => {
    expect(check([bars])[0]?.errors).toEqual([
      "spec.data: laps.csv could not be read",
    ]);
    expect(check([bars])[0]?.errors).toEqual([
      `spec.data: ${reason(subset, "fileUnreadable", { file: "laps.csv" })}`,
    ]);

    const [big] = check([bars], { "laps.csv": 51 * 1024 * 1024 });
    expect(big?.verdict).toBe("card");
    expect(big?.card).toEqual([
      "spec.data: laps.csv is 51.0 MB (cap 5.0 MB for CSV)",
    ]);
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
    expect(results.map((result) => result.verdict)).toEqual([
      "vega",
      "vega",
      "vega",
      "vega",
    ]);
    // Why the native renderer does not draw it, after the location the app does not need.
    expect(results[0]?.outside).toEqual(["spec.mark: uses the `trail` mark"]);
    expect(results[1]?.outside).toEqual([
      "spec.encoding.radius: uses the `radius` channel",
    ]);
    expect(results[2]?.outside).toEqual([
      "spec.transform[0]: uses the `density` transform",
    ]);
    expect(results[3]?.outside).toEqual([
      "spec.transform[0]: expression function random() is outside the subset",
    ]);
  });

  test("a spec Vega-Lite itself rejects is invalid, with its compiler's reason", () => {
    const [pie] = check([{ ...bars, mark: "pie" }], { "laps.csv": laps });
    expect(pie?.verdict).toBe("invalid");
    expect(pie?.outside).toEqual(["spec.mark: uses the `pie` mark"]);
    expect(pie?.errors[0]).toStartWith("Vega-Lite can't compile it: ");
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
                params: [{ name: "lap", select: { type: "point", encodings: ["x"], on: "pointermove" } }],
                mark: "rule",
                encoding: { x: bars.encoding.x, opacity: { condition: { param: "lap", value: 1 }, value: 0 } },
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
        { data: { url: "rides.csv" }, mark: "bar", encoding: { x: { field: "watts", bin: { maxbins: 20 } }, y: { aggregate: "count" } } },
        { data: { url: "rides.csv" }, mark: "point", encoding: { x, y: { field: "km", type: "quantitative" }, facet: { field: "sport", columns: 2 } } },
        { data: { url: "rides.csv" }, repeat: ["km", "watts"], columns: 2, spec: { mark: "line", encoding: { x, y: { field: { repeat: "repeat" }, type: "quantitative" } } } },
        { data: { url: "rides.csv" }, transform: [{ loess: "km", on: "watts", bandwidth: 0.5 }, { regression: "km", on: "watts", method: "poly", order: 2, as: ["w", "k"] }], mark: "line", encoding: { x: { field: "w", type: "quantitative" }, y: { field: "k", type: "quantitative" } } },
        { data: { url: "rides.csv" }, mark: { type: "errorband", extent: "stdev" }, encoding: { x, y: { field: "km", type: "quantitative" } } },
        { data: { url: "rides.csv" }, mark: { type: "errorbar", ticks: true }, encoding: { x: { field: "sport", type: "nominal" }, y: { field: "km", type: "quantitative" } } },
        { data: { url: "rides.csv" }, transform: [{ joinaggregate: [{ op: "sum", field: "km", as: "total" }] }, { window: [{ op: "sum", field: "km", as: "running" }], sort: [{ field: "date" }] }], mark: "area", encoding: { x, y: { field: "km", type: "quantitative", stack: "normalize" }, color: { field: "sport", type: "nominal" } } },
        { data: { url: "rides.csv" }, mark: "tick", encoding: { x: { field: "km", type: "quantitative" }, y: { field: "sport", type: "nominal" } } },
      ],
      { "rides.csv": rides },
    );
    expect(results.map((result) => [result.verdict, ...result.outside, ...result.errors])).toEqual(
      results.map(() => ["ok"]),
    );
    // What stays with the engine says so.
    const [boxplot, binnedColor] = check(
      [
        { data: { url: "rides.csv" }, mark: "boxplot", encoding: { x: { field: "sport", type: "nominal" }, y: { field: "km", type: "quantitative" } } },
        { data: { url: "rides.csv" }, mark: "point", encoding: { x, y: { field: "km", type: "quantitative" }, color: { field: "watts", type: "quantitative", bin: true } } },
      ],
      { "rides.csv": rides },
    );
    expect(boxplot?.outside).toEqual(["spec.mark: uses the `boxplot` mark"]);
    expect(binnedColor?.outside).toEqual(["spec.encoding.color.bin: bins the `color` channel"]);
  });

  test("rows past the native inline cap draw via Vega up to the engine's cap", () => {
    const inline = {
      data: {
        values: Array.from(
          { length: subset.limits.inlineRows + 1 },
          (_, index) => ({ lap: index }),
        ),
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
      "lap\n" +
      Array.from({ length: subset.limits.engineRows + 1 }, (_, i) => i).join(
        "\n",
      );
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
    const [remote] = check([
      { ...bars, data: { url: "https://example.com/laps.csv" } },
    ]);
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

  test("a param on a layer parent and a param read from another block are invalid", () => {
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
    expect(readsForeign?.errors[0]).toContain("[standalone]");
  });

  test("the selections the app draws pass; other events, encodings, and types do not", () => {
    // One name per block: one name in two blocks of different shapes is a link error.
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
    expect(results[7]?.warnings).toEqual([
      "spec.params 'pick8': select.clear ignored",
    ]);
  });

  test("labelExpr may use the subset's functions", () => {
    const paced = {
      ...bars,
      encoding: {
        ...bars.encoding,
        y: {
          ...bars.encoding.y,
          axis: {
            labelExpr:
              "floor(datum.value) + ':' + round((datum.value % 1) * 60)",
          },
        },
      },
    };
    expect(check([paced], { "laps.csv": laps })[0]?.verdict).toBe("ok");
  });
});

describe("check-view named data", () => {
  test("a csv fence anywhere in the document is the data a block names", () => {
    const [after] = checkDocument(documentWith(namedBars));
    expect(after?.verdict).toBe("ok");
    // Order does not matter: the block can come first.
    const [before] = checkDocument(
      `\`\`\`vega-lite\n${JSON.stringify(namedBars)}\n\`\`\`\n\n${lapsFence}\n`,
    );
    expect(before?.verdict).toBe("ok");
  });

  test("a tsv fence parses as tab-separated data", () => {
    const tsv = "```tsv id=laps\nlap\tpace\n1\t4.9\n2\t4.7\n```";
    const [result] = checkDocument(documentWith(namedBars, tsv));
    expect(result?.verdict).toBe("ok");
  });

  test("a missing name is invalid with the app's reason", () => {
    const [result] = checkDocument(documentWith(namedBars, ""));
    expect(result?.verdict).toBe("invalid");
    expect(result?.errors).toEqual([
      "spec.data: no data named laps in this message",
    ]);
    expect(result?.errors).toEqual([
      `spec.data: ${reason(subset, "namedDataMissing", { name: "laps" })}`,
    ]);
  });

  test("a name two fences share is ambiguous, so neither is read", () => {
    const [result] = checkDocument(
      documentWith(namedBars, `${lapsFence}\n\n${lapsFence}`),
    );
    expect(result?.verdict).toBe("invalid");
    expect(result?.errors).toEqual([
      "spec.data: two `laps` data blocks in this message",
    ]);
  });

  test("a fence still open, an indented fence, and a plain csv fence are not data", () => {
    const stillOpen = `\`\`\`vega-lite\n${JSON.stringify(namedBars)}\n\`\`\`\n\n\`\`\`csv id=laps\n${laps}`;
    expect(checkDocument(stillOpen)[0]?.errors).toEqual([
      "spec.data: no data named laps in this message",
    ]);

    // A fence indented into a list item is that item's code block, not the document's data.
    const indented = `\`\`\`vega-lite\n${JSON.stringify(namedBars)}\n\`\`\`\n\n- a step\n\n    \`\`\`csv id=laps\n    lap,pace\n    1,4.9\n    \`\`\`\n`;
    expect(checkDocument(indented)[0]?.errors).toEqual([
      "spec.data: no data named laps in this message",
    ]);

    const noId = `\`\`\`csv\n${laps}\`\`\`\n\n\`\`\`vega-lite\n${JSON.stringify(namedBars)}\n\`\`\`\n`;
    expect(checkDocument(noId)[0]?.errors).toEqual([
      "spec.data: no data named laps in this message",
    ]);
  });

  test("an inline data fence is not a file read", () => {
    const [result] = checkDocument(documentWith(namedBars));
    expect(result?.warnings).toEqual([]);
  });
});

describe("check-view linked blocks", () => {
  const lapBars = {
    data: { url: "laps.csv" },
    params: [{ name: "lap", select: { type: "point", fields: ["lap"] } }],
    mark: "bar",
    encoding: {
      x: { field: "lap", type: "ordinal" },
      y: { field: "hr", type: "quantitative" },
    },
  };
  const withChart = (fence: string): string =>
    `\`\`\`vega-lite\n${JSON.stringify(lapBars)}\n\`\`\`\n\n${fence}\n`;

  test("a table or map joining a param a chart defines, from a file that exists, is ok", () => {
    const results = checkDocument(
      withChart(
        "```csv src=laps.csv select=lap\n```\n\n```geojson select=lap\n{}\n```",
      ),
      { "laps.csv": laps },
    );
    expect(results.map((result) => [result.fence, result.verdict])).toEqual([
      [undefined, "ok"],
      ["csv", "ok"],
      ["geojson", "ok"],
    ]);
  });

  test("select= naming a param no vega-lite block defines is invalid with the app's note", () => {
    const [, table] = checkDocument(
      withChart("```csv select=scrub\nlap,hr\n1,140\n```"),
      { "laps.csv": laps },
    );
    expect(table?.verdict).toBe("invalid");
    expect(table?.errors).toEqual([
      `select=scrub: ${reason(subset, "selectionUndefined", { name: "scrub" })}`,
    ]);
    // A list names each param it lacks.
    const [, map] = checkDocument(withChart("```geojson select=lap,scrub\n{}\n```"), {
      "laps.csv": laps,
    });
    expect(map?.errors).toEqual([
      `select=lap,scrub: ${reason(subset, "selectionUndefined", { name: "scrub" })}`,
    ]);
  });

  test("src= reads a file the way data.url does: missing, too large, off the device", () => {
    const doc = withChart(
      "```csv src=gone.csv\n```\n\n```tsv src=big.tsv\n```\n\n```csv src=https://x.dev/a.csv\n```",
    );
    const [, gone, big, remote] = checkDocument(doc, {
      "laps.csv": laps,
      "big.tsv": subset.limits.csvBytes + 1,
    });
    expect(gone?.verdict).toBe("invalid");
    expect(gone?.errors).toEqual([
      `src=gone.csv: ${reason(subset, "fileUnreadable", { file: "gone.csv" })}`,
    ]);
    expect(big?.verdict).toBe("card");
    expect(big?.card[0]).toStartWith("src=big.tsv: big.tsv is ");
    expect(remote?.verdict).toBe("card");
    expect(remote?.card).toEqual([
      `src=https://x.dev/a.csv: ${reason(subset, "notLocalFile", { url: "https://x.dev/a.csv" })}`,
    ]);
  });

  test("plain data fences, and attributes on fences that do not take them, are not checked", () => {
    const results = checkDocument(
      withChart(
        "```csv id=laps\nlap\n1\n```\n\n```json src=x.json select=nope\n{}\n```",
      ),
      { "laps.csv": laps },
    );
    expect(results.map((result) => result.fence)).toEqual([undefined]);
  });

  test("fence attributes are key=value tokens after the language, first key winning", () => {
    expect([
      ...fenceAttributes("csv src=a.csv  select=lap bare =x y= src=b.csv"),
    ]).toEqual([
      ["src", "a.csv"],
      ["select", "lap"],
    ]);
  });
});

describe("check-view link check", () => {
  const run = "km,pace,hr,lap\n0.1,5.2,120,1\n0.2,5.1,124,1\n";
  const scrubChart = (
    title: string,
    field: string,
    url = "run.csv",
    select: object = {
      type: "point",
      encodings: ["x"],
      on: "pointermove",
      nearest: true,
    },
  ) => ({
    title,
    data: { url },
    encoding: { x: { field, type: "quantitative" } },
    layer: [
      {
        mark: "line",
        encoding: { y: { field: "pace", type: "quantitative" } },
      },
      {
        params: [{ name: "scrub", select }],
        mark: "rule",
        encoding: {
          opacity: {
            condition: { param: "scrub", empty: false, value: 1 },
            value: 0,
          },
        },
      },
    ],
  });
  const fence = (spec: object) =>
    "```vega-lite\n" + JSON.stringify(spec) + "\n```";
  const route = (properties: object) =>
    "```geojson select=scrub\n" +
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

  test("the same name over the same field links, and the groups name every block", () => {
    const doc = [
      fence(scrubChart("Pace", "km")),
      fence(scrubChart("HR", "km")),
      route({ coordinateProperties: { km: [0, 1], hr: [120, 130] } }),
      "```csv src=run.csv select=scrub\n```",
    ].join("\n\n");
    const { blocks, links } = checkViewWithLinks(
      doc,
      subset,
      probe(files),
      (path) => path,
    );
    expect(blocks.map((block) => block.verdict)).toEqual([
      "ok",
      "ok",
      "ok",
      "ok",
    ]);
    expect(blocks.flatMap((block) => block.warnings)).toEqual([]);
    expect(links).toEqual([
      {
        param: "scrub",
        fields: ["km"],
        members: ['"Pace"', '"HR"', "geojson L9", "run.csv"],
      },
    ]);
  });

  test("one name with another field or type is an error naming both blocks", () => {
    const [, onTime] = checkDocument(
      [
        fence(scrubChart("Pace", "km")),
        fence(scrubChart("Time", "t", "other.csv")),
      ].join("\n\n"),
      files,
    );
    expect(onTime?.verdict).toBe("invalid");
    expect(onTime?.errors).toEqual([
      `[link] param 'scrub' is a point on t in "Time" (L5) but a point on km in "Pace" (L1): same name, different shape, so they won't link`,
    ]);
    const [, brush] = checkDocument(
      [
        fence(scrubChart("Pace", "km")),
        fence(
          scrubChart("Brush", "km", "run.csv", {
            type: "interval",
            encodings: ["x"],
          }),
        ),
      ].join("\n\n"),
      files,
    );
    expect(brush?.errors[0]).toContain(
      'is an interval on km in "Brush" (L5) but a point on km in "Pace" (L1)',
    );
  });

  test("a block whose rows lack the field won't follow: a warning per block", () => {
    // A reader of `scrub` over laps.csv (no km), a route with no km, a table with no km.
    const lapBars = {
      ...bars,
      params: [{ name: "scrub", select: { type: "point", fields: ["km"] } }],
    };
    const results = checkDocument(
      [
        fence(scrubChart("Pace", "km")),
        fence(lapBars),
        route({ coordinateProperties: { hr: [120, 130] } }),
        "```csv select=scrub\nlap,hr\n1,140\n```",
      ].join("\n\n"),
      files,
    );
    expect(results.map((result) => [result.verdict, result.warnings])).toEqual([
      ["ok", []],
      ["ok", ["[link] won't follow 'scrub': no column 'km'"]],
      ["ok", ["[link] won't follow 'scrub': no column 'km'"]],
      ["ok", ["[link] won't follow 'scrub': no column 'km'"]],
    ]);
  });

  test("columns follow the transforms, else the source", () => {
    // `calculate` makes km from metres; an unknown transform leaves the source columns.
    const fromMetres = {
      ...scrubChart("Metres", "km", "other.csv"),
      transform: [{ calculate: "datum.t / 1000", as: "km" }],
    };
    const [, calculated] = checkDocument(
      [fence(scrubChart("Pace", "km")), fence(fromMetres)].join("\n\n"),
      files,
    );
    expect(calculated?.warnings).toEqual([]);
    const unknown = {
      ...fromMetres,
      transform: [
        { lookup: "t", from: {} },
        { calculate: "1", as: "km" },
      ],
    };
    const [, unresolved] = checkDocument(
      [fence(scrubChart("Pace", "km")), fence(unknown)].join("\n\n"),
      files,
    );
    expect(unresolved?.warnings).toContain(
      "[link] won't follow 'scrub': no column 'km'",
    );
  });
});

describe("check-view on the guidance doc's example", () => {
  const doc = readFileSync(
    join(import.meta.dir, "..", "..", "dev", "vega-lite-views.md"),
    "utf8",
  );

  test("the chart example in dev/vega-lite-views.md draws from its own csv fence", () => {
    const results = checkDocument(doc);
    expect(results.map((result) => result.verdict)).toEqual(["ok"]);
  });
});
