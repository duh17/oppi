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
import { defineDataSource, defineExtension, definePlugin, DataSourceError } from "oppi/v1";
import { int, obj, oneOf, opt } from "oppi/v1/schema";

const cpu = defineDataSource({
  name: "metrics/cpu",
  description: "Host CPU, one row per bucket.",
  params: obj({
    range: opt(oneOf(["1h", "24h", "7d"], { default: "24h", description: "How far back." })),
    top: opt(int({ minimum: 1, maximum: 100 })),
  }),
  columns: { t: "Bucket start, UTC ISO time", host_cpu: "Mean, %" },
  async read({ range, top }, { signal }) {
    if (!samplingOn()) throw new DataSourceError("Sampling is off. Turn it on in Server Settings.");
    return { rows: await readBuckets(range, top, signal), maxAge: 30 };
  },
});

export default definePlugin({
  extension: defineExtension({ name: "my-metrics" }),
  dataSources: [cpu],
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
| `read(params, { signal })` | Answers `{ rows, maxAge? }` or `{ geojson, maxAge? }`, or throws `DataSourceError` |

- **The extension is the switch.** A plugin's sources follow its extension's switch: `oppi extensions disable my-metrics` makes them answer "no source" at once. A plugin written with `defineFacet` that adds sources without an extension fails to load.
- **One list.** A plugin gives its sources as one list, `dataSources: [a, b]`. A name another plugin already has is refused; the first in load order keeps it.
- **Rows:** a cell is a string, number, boolean, or `null`; `null` or a missing key is an empty cell, a gap in a line. Return display units. Blocks link through shared column names, so name columns for the whole page.
- **`maxAge`** is how long, in seconds, an answer stays fresh. The server reuses it for identical reads until then, and in a document the app asks again while the block is on screen (never sooner than 5 seconds). Without it the app asks on open, on pull, and when a control changes.
- **`DataSourceError`** words reach the device: the block shows them in place of its chart. Anything else `read` throws shows as "did not answer"; the detail goes to the server log only.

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
| Too many reads at once | `metrics/series is busy; ask again in a moment` |

A value longer than 256 characters, a path over 2 KB, a number left empty (`?top=`), and a value starting with `$` (kept for naming controls later) are refused too. An answer is at most 10,000 rows and 2 MB.

The server runs at most 4 reads of one source and 16 in all at a time, whoever asks. A read past its time limit keeps its place until `read` itself returns, so honour `signal`: a read that ignores it holds the source's other reads back. A read that finds no place within its time limit is refused as busy, and the app asks again.

## In a document

A note, a file, or a plugin page's `markdown` row can be a live document. Its YAML front matter declares up to 6 controls, which the app draws as one bar over the page:

````markdown
---
controls:
  range:  {type: range, default: 24h, options: [1h, 24h, 7d, 30d]}
  period: {type: period, default: auto, options: [1m, 5m, 1h]}
  model:  {type: pick, from: "source:usage/models.csv", value: id, title: name, all: All models}
---

::: {.stats}
![](source:metrics/now.csv)
:::

```vega-lite
{"title": "CPU", "usermeta": {"headline": {"url": "source:metrics/now.csv", "key": "CPU"}},
 "data": {"url": "source:metrics/series.csv"}, "mark": "line",
 "encoding": {"x": {"field": "t", "type": "temporal"}, "y": {"field": "host_cpu", "type": "quantitative"}}}
```
````

| Control | Keys | Offers |
|---|---|---|
| `range` | `default`, `options` | Durations (`1h`, `7d`, `3mo`), or `all` |
| `period` | `default`, `options` | Durations; `auto` is always offered |
| `pick` | `default`, `options` or `from`, `value`, `title`, `all` | The listed options, or the rows of the `from` source (at most 200): `value` names the column sent, `title` the column shown. `all: <label>` adds a choice that sends nothing |

- **Controls are written in a part of YAML.** The rest of the front matter may be any YAML. `controls:` stands alone on its line (`controls: {…}` is not read), and under it:
  - each control is one entry, written `name: {key: value, …}` on one line, or `name:` with its `key: value` lines indented under it;
  - a value is text on one line, or a list of text: `[a, b]`, or `- a` lines under the key;
  - text is plain or quoted (`"…"` with YAML's escapes, `'…'`). Plain text holds none of ``: # , [ ] { } & * ! | > ' " % @ ` ``, so quote a source path;
  - keys are plain (a quoted key, as in `{"type": "pick"}`, is not read), a key or a name is written once, and there are no anchors, aliases, tags, block text (`|`, `>`), tabs, or nesting.

  A value is its text as written: `1.0` stays `1.0`, and `true` is the word. Controls written in more of YAML than this show one line in the bar's place and no control. Front matter that is not YAML, over 4 KB, or without a `controls` mapping is left as the document's text. `check-view` reads the same part and refuses the same documents.
- **A control is a default parameter.** Its name (`[a-z][a-z0-9_]*`) is the parameter it feeds, in every source of the page that declares one. A block that writes `?range=7d` keeps its own value whatever the bar says.
- **No templating.** A control's value reaches sources only. It is never put into the document's prose, a title, or a spec, so a control cannot hide a block or change a field.
- **Controls open at their defaults.** Nothing remembers a value per document or device.
- **A picker's options follow the other controls:** the `from` source is read with their values, and a choice it no longer offers goes back to the default.
- **Stats.** `::: {.stats}` around a table (an embedded file or source, or a ` ```csv ` block) draws each row as a stat from its `key`, `value`, `detail` and `tone` columns (`neutral`, `accent`, `success`, `warning`, `danger`); a table without `key` and `value` columns uses its first two.
- **A headline.** `"usermeta": {"headline": {"url": …, "key": …}}` in a chart's spec titles the chart with a value: the `value` of the row with that `key` in the stats table at `url` (a file or a source), drawn large, over the chart's own title and the row's `detail`. A table without that row shows a dash. The table is read like the chart's data, with the page's controls, so its source can fit `detail` to the range (`metrics/now` names each reading's peak over it), and a read that fails shows its reason in the chart's place. A chart the Vega engine draws keeps its own title. `usermeta` is standard Vega-Lite, so any other renderer draws the same spec without the headline.
- **"Load live data" comes first.** A document can name any source the server has enabled, so the app reads none until the person taps **Load live data** on the bar or on a block. A page a built-in plugin ships itself reads as it opens. The choice lasts while the app runs.
- **A chart in a chat reply is a snapshot.** It reads once, on that tap, and keeps those rows; it has no front matter and no controls. To make a block ask again as its answer ages, as a document's blocks do, mark it live: a chart with `"usermeta": {"live": true}` in its spec, an embedded table or map with a `::: {.live}` div around it (`::: {.stats .live}` for live stats). A path takes no `#` part.
- The device's time zone travels as the default for a `tz` parameter, when a source declares one.

## Time windows

Core does no time arithmetic: `range`, `period` and `shift` reach the source as written (`24h`, `auto`, `7d`). `timeWindow` from `oppi/v1` turns them into a window:

```ts
const window = timeWindow(params, { periods: ["1m", "5m", "30m", "2h"], points: 360, maxRange: "30d" });
// { from, to, periodMs, shiftMs } in epoch milliseconds; `from` starts a period
```

- Durations are a number and a unit: `m` (minutes), `h`, `d`, `w`, `mo` (30 days), `y` (365 days). `all` is `maxRange`.
- `auto`, or no period, is the shortest of `periods` that keeps the range within `points` rows, so every chart and device gets the same buckets.
- `shift` reads that much earlier; add `shiftMs` to a row's time to lay it over now (this week against last).
- It throws `DataSourceError` for a range past `maxRange`, a period outside `periods`, or one that makes more than 10,000 rows.

## Check a document

`scripts/vega-lite/check-view.ts` in an Oppi checkout asks the running server about every `source:` path a document reads, with the owner's credentials as the `oppi` CLI uses them:

```sh
bun scripts/vega-lite/check-view.ts --sources        # every enabled source, its params and columns
bun scripts/vega-lite/check-view.ts notes/cpu.view.md
```

A bad name or parameter fails with the server's own words and the source's description, and a chart field that is not one of the source's columns fails too. A document's controls are checked by the app's rules, the server is asked with their defaults, and a control no source of the page takes is a warning. The example plugin `example-source` (off by default: `oppi extensions enable example-source`) offers `example/waves` (rows) and `example/places` (a map). Oppi's own `server-telemetry` extension offers `metrics/series` (the resource sampler's history, bucketed by `range`, `period` and `shift`) and `metrics/now` (the latest sample as stats rows, with each reading's peak over `range`, which a chart's headline reads by key) while Server Metrics sampling is on. Server Metrics itself is a live document over the two. Oppi's `server-usage` extension offers `usage/totals`, `usage/headlines`, `usage/daily`, `usage/models`, `usage/workspaces`, `usage/days`, `usage/hours` and `usage/sessions`: the server's token and cost usage by `range`, `metric`, `model`, `workspace`, `day` and `tz`, which the Usage page is a live document over.

## Security

- **Sources are read-only by contract.** A source runs in the server process with your permissions, like any plugin. Enabling one is trusting its code.
- **Bind, never splice.** If a parameter reaches SQL, a URL, a shell, or a file name, pass it as a bound value or check it against a fixed list. Prefer `oneOf()` to `str()`, and never take a file path.
- **Who can read.** The routes are the owner's: the owner token and paired devices. Any document the owner opens can name any enabled source, and reads it once the owner taps **Load live data**, so turn off what you do not want documents to see.
- **Sandbox sessions** cannot read sources: the VM has no Oppi credentials or socket, and its network refuses the host's private addresses.

## The wire

- `GET /sources` → `{ sources: [{ name, kind, description, params, columns, extension }] }`, `params` as JSON Schema.
- `GET /sources/{source}/{dataset}.{csv|geojson}?<param>=<value>&default.<control>=<value>` → `200` with `text/csv` or `application/geo+json`, an `ETag`, and `Cache-Control: private, max-age=<maxAge>` (or `no-cache`); `304` for a matching `If-None-Match`; or `{ error: { code, message, param? } }` with `unknown_source` 404, `invalid_param` 400, `wrong_format` 406, `refused` 422, `too_large` 413, `timeout` 504, `failed` 500, `busy` 503.

`protocol/live-documents.json` holds the grammar, limits, error codes, reason templates, what a document may say (controls, stats, the live and headline marks), and sample answers.
