# Sources

A source is a named, read-only read that a [plugin](plugins.md) offers to documents. A chart, table or map names it with a data path, and the server runs the read when the block asks:

````markdown
```vega-lite
{"data": {"url": "source:metrics/series.csv?range=7d"}, "mark": "line",
 "encoding": {"x": {"field": "t", "type": "temporal"}, "y": {"field": "host_cpu", "type": "quantitative"}}}
```

![](source:example/places.geojson)
````

The server checks the path's parameters against what the source declares before the source runs, bounds the read, and answers CSV (rows) or GeoJSON (a map). A document never holds a query, and the server never puts a value into Markdown.

## Write one

```ts
import { defineExtension, defineFacet, defineSource, Extensions, SourceError, Sources } from "oppi/v1";
import { int, obj, oneOf, opt } from "oppi/v1/schema";

const cpu = defineSource({
  name: "metrics/cpu",
  description: "Host CPU, one row per bucket.",
  params: obj({
    range: opt(oneOf(["1h", "24h", "7d"], { default: "24h", description: "How far back." })),
    top: opt(int({ minimum: 1, maximum: 100 })),
  }),
  columns: { t: "Bucket start, UTC ISO time", host_cpu: "Mean, %" },
  async read({ range, top }, { signal }) {
    if (!samplingOn()) throw new SourceError("Sampling is off. Turn it on in Server Settings.");
    return { rows: await readBuckets(range, top, signal), maxAge: 30 };
  },
});

export default defineFacet((_host, self) => {
  self.contribute(Extensions, defineExtension({ name: "my-metrics" }));
  self.contribute(Sources, [cpu]);
});
```

| Field | Rule |
|---|---|
| `name` | `<source>/<dataset>`, lowercase, a letter first: `metrics/cpu`. The path adds `.csv`, or `.geojson` for a map |
| `description` | One line for the person or agent choosing it |
| `kind` | `"rows"` (default) or `"geojson"` |
| `params` | An `obj()` of strings, numbers, integers, booleans, `oneOf()` choices, or `arr()` lists of those (written comma-separated: `?hosts=a,b`). It must not be `{ open: true }`. A `default` is filled in before `read` runs |
| `columns` | Rows only: column name → what it holds, in CSV header order. A key a row has that is not a column is left out |
| `timeoutMs` | Optional, at most 30000; 5000 when absent |
| `read(params, { signal })` | Answers `{ rows, maxAge? }` or `{ geojson, maxAge? }`, or throws `SourceError` |

- **Contribute the extension too.** A plugin's sources follow its extension's switch: `oppi extensions disable my-metrics` makes them answer "no source" at once. A plugin that adds sources without an extension fails to load.
- **One list.** A plugin contributes its sources as one list, `self.contribute(Sources, [a, b])`. A name another plugin already has is refused; the first in load order keeps it.
- **Rows:** a cell is a string, number, boolean, or `null`; `null` or a missing key is an empty cell, a gap in a line. Return display units. Blocks link through shared column names, so name columns for the whole page.
- **`maxAge`** is how long, in seconds, an answer stays fresh. The server reuses it for identical reads until then, and the app asks again while the block is on screen. Without it the app asks on open, on pull, and when a control changes.
- **`SourceError`** words reach the device: the block shows them in place of its chart. Anything else `read` throws shows as "did not answer"; the detail goes to the server log only.

## Parameters and controls

A path's own parameter wins; else a document's control of the same name feeds it (the app sends those as `default.<name>`); else its `default`. A control no parameter takes feeds nothing. Every value arrives as a string, and the server coerces it to the declared type.

The server refuses, in words that name the parameter, before `read` runs:

| Mistake | The block shows |
|---|---|
| Unknown source | `no source "metric/series" on this server; did you mean "metrics/series"?` |
| Unknown parameter | `metrics/series takes range, period, shift; "stat" is not one of them` |
| Value not offered | `metrics/series: period is "10m"; choose auto, 1m or 5m` |
| Value out of bounds | `metrics/series: top is "500"; at most 100` |
| Wrong format | `kypu/route is a map; write kypu/route.geojson` |
| Too many rows | `metrics/series: 43,200 rows (limit 10,000); narrow its parameters` |
| Too slow | `metrics/series did not answer (5 s)` |

A value longer than 256 characters, a path over 2 KB, and a value starting with `$` (kept for naming controls later) are refused too. An answer is at most 10,000 rows and 2 MB.

## Time windows

Core does no time arithmetic: `range`, `period` and `shift` reach the source as written (`24h`, `auto`, `7d`). `timeWindow` from `oppi/v1` turns them into a window:

```ts
const window = timeWindow(params, { periods: ["1m", "5m", "30m", "2h"], points: 360, maxRange: "30d" });
// { from, to, periodMs, shiftMs } in epoch milliseconds; `from` starts a period
```

- Durations are a number and a unit: `m` (minutes), `h`, `d`, `w`, `mo` (30 days), `y` (365 days). `all` is `maxRange`.
- `auto`, or no period, is the shortest of `periods` that keeps the range within `points` rows, so every chart and device gets the same buckets.
- `shift` reads that much earlier; add `shiftMs` to a row's time to lay it over now (this week against last).
- It throws `SourceError` for a range past `maxRange`, a period outside `periods`, or one that makes more than 10,000 rows.

## Check a document

`scripts/vega-lite/check-view.ts` in an Oppi checkout asks the running server about every `source:` path a document reads, with the owner's credentials as the `oppi` CLI uses them:

```sh
bun scripts/vega-lite/check-view.ts --sources        # every enabled source, its params and columns
bun scripts/vega-lite/check-view.ts notes/cpu.view.md
```

A bad name or parameter fails with the server's own words and the source's description, and a chart field that is not one of the source's columns fails too. The example plugin `example-source` (off by default: `oppi extensions enable example-source`) offers `example/waves` (rows) and `example/places` (a map).

## Security

- **Sources are read-only by contract.** A source runs in the server process with your permissions, like any plugin. Enabling one is trusting its code.
- **Bind, never splice.** If a parameter reaches SQL, a URL, a shell, or a file name, pass it as a bound value or check it against a fixed list. Prefer `oneOf()` to `str()`, and never take a file path.
- **Who can read.** The routes are the owner's: the owner token and paired devices. Any document the owner opens can read any enabled source, so turn off what you do not want documents to see.
- **Sandbox sessions** cannot read sources: the VM has no Oppi credentials or socket, and its network refuses the host's private addresses.

## The wire

- `GET /sources` → `{ sources: [{ name, kind, description, params, columns, extension }] }`, `params` as JSON Schema.
- `GET /sources/{source}/{dataset}.{csv|geojson}?<param>=<value>&default.<control>=<value>` → `200` with `text/csv` or `application/geo+json`, an `ETag`, and `Cache-Control: private, max-age=<maxAge>` (or `no-cache`); `304` for a matching `If-None-Match`; or `{ error: { code, message, param? } }` with `unknown_source` 404, `invalid_param` 400, `wrong_format` 406, `refused` 422, `too_large` 413, `timeout` 504, `failed` 500.

`protocol/live-documents.json` holds the grammar, limits, error codes, reason templates, and sample answers.
