import { describe, expect, test } from "bun:test";

import { checkView, loadSubset, type FileProbe } from "./check-view.ts";

const subset = loadSubset();

function probe(files: Record<string, string | number>): FileProbe {
  return {
    size: (path) => {
      const file = files[path];
      return file === undefined ? undefined : typeof file === "number" ? file : Buffer.byteLength(file);
    },
    read: (path) => String(files[path] ?? ""),
  };
}

function check(blocks: object[], files: Record<string, string | number> = {}) {
  const text = blocks.map((block) => "```vega-lite\n" + JSON.stringify(block, null, 1) + "\n```").join("\n\nProse.\n\n");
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
    color: { field: "hr", type: "quantitative", scale: { type: "threshold", domain: [140, 150], range: ["#555", "#77f", "#9e6"] } },
  },
};

describe("check-view", () => {
  test("a block inside the subset whose file exists is ok", () => {
    const [result] = check([bars], { "laps.csv": laps });
    expect(result?.verdict).toBe("ok");
  });

  test("a missing data file is invalid; an oversized one is outside with the app's card named", () => {
    expect(check([bars])[0]?.errors).toEqual(["spec.data: data file not found: laps.csv"]);
    const [big] = check([bars], { "laps.csv": 51 * 1024 * 1024 });
    expect(big?.verdict).toBe("outside");
    expect(big?.outside[0]).toContain("Too large to draw here");
  });

  test("marks, channels, and transforms outside the table fall back", () => {
    const results = check([
      { ...bars, mark: "arc" },
      { ...bars, encoding: { ...bars.encoding, theta: { field: "hr" } } },
      { ...bars, transform: [{ joinaggregate: [{ op: "sum", field: "hr", as: "t" }] }] },
      { ...bars, transform: [{ calculate: "random() * 2", as: "r" }] },
    ], { "laps.csv": laps });
    expect(results.map((result) => result.verdict)).toEqual(["outside", "outside", "outside", "outside"]);
    expect(results[2]?.outside[0]).toContain("joinaggregate");
    expect(results[3]?.outside[0]).toContain("random()");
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
    const [barsByHour, horizontal] = check([
      grouped,
      { ...grouped, encoding: { y: grouped.encoding.x, yOffset: grouped.encoding.xOffset, x: grouped.encoding.y, color: grouped.encoding.color } },
    ], { "laps.csv": laps });
    expect(barsByHour?.verdict).toBe("ok");
    expect(barsByHour?.outside).toEqual([]);
    expect(horizontal?.verdict).toBe("ok");
  });

  test("a param on a layer parent and a param read from another block are invalid", () => {
    const tap = { name: "lap", select: { type: "point", fields: ["lap"] } };
    const parent = { data: { url: "laps.csv" }, params: [tap], layer: [{ mark: "bar", encoding: bars.encoding }] };
    const reader = { ...bars, encoding: { ...bars.encoding, opacity: { condition: { param: "lap", value: 1 }, value: 0.3 } } };
    const definer = { ...bars, params: [tap] };
    const [onParent, , readsForeign] = check([parent, definer, reader], { "laps.csv": laps });
    expect(onParent?.errors[0]).toContain("[layer parent]");
    expect(readsForeign?.errors[0]).toContain("[standalone]");
  });

  test("labelExpr may use the subset's functions", () => {
    const paced = { ...bars, encoding: { ...bars.encoding, y: { ...bars.encoding.y, axis: { labelExpr: "floor(datum.value) + ':' + round((datum.value % 1) * 60)" } } } };
    expect(check([paced], { "laps.csv": laps })[0]?.verdict).toBe("ok");
  });
});
