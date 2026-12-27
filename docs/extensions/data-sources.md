# Data sources

> **For an Oppi server.** Nothing on this page loads in Pi Roam, which has plugins of its own: [Your plugin in the Oppi app](../../pi-extensions/oppi-roam/docs/plugins.md).

A data source is a named, read-only query that a [plugin](plugins.md) exposes to Markdown documents. Charts, tables, maps, and audio cards address it with a `datasource:` path:

````markdown
```vega-lite
{"data": {"url": "datasource:metrics/series.csv?range=7d"}, "mark": "line",
 "encoding": {"x": {"field": "t", "type": "temporal"}, "y": {"field": "host_cpu", "type": "quantitative"}}}
```

![](datasource:example/places.geojson)

![Tune](datasource:example/tune.audio?key=c)
````

The server validates parameters against the source's schema before running `read()`, bounds the result, and returns CSV (table rows), GeoJSON (map), or an audio track.

## Discover what a server offers

Run `oppi datasource list` (add `--json` for JSON Schema) to see every enabled data source, its path, parameters, defaults, and column names:

```text
$ oppi datasource list
  datasource:example/waves.csv
    A made-up daily wave and its slow trend, one row per period.
    table (CSV) · extension example-datasource
    params:
      range   text up to 8 characters; default 24h — How far back: 1h to 90d.
      period  one of auto | 5m | 1h | 1d; default auto — Row width.
      shift   text up to 8 characters — Read this much earlier, laid over now: 7d.
    columns:
      t      Period start, UTC ISO time
      wave   The daily wave, 0–100
      trend  Its slow trend, 0–100
```

## Write a data source

```ts
import { DataSourceError, defineDataSource, defineExtension, definePlugin } from "oppi/v1";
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
| `name` | `<source>/<dataset>` (lowercase, starts with a letter). Path adds `.csv`, `.geojson`, or `.audio`. |
| `description` | One-line summary for humans and agents |
| `kind` | `"rows"` (default), `"geojson"`, or `"audio"` |
| `params` | Closed `obj()` (never `{ open: true }`) of strings, numbers, integers, booleans, `oneOf()`, or comma-separated `arr()`. Defaults apply before `read()` runs. |
| `columns` | Rows only: column name → description, in CSV header order (extra row keys are dropped) |
| `timeoutMs` | Optional; default `5000`, max `30000` |
| `read(params, { signal })` | Returns `{ rows, maxAge? }`, `{ geojson, maxAge? }`, or `{ audio: { file, title?, artist?, album? }, maxAge? }`, or throws `DataSourceError` |

- **Extension switch:** Every data source requires a plugin `extension` and turns off immediately when that extension is disabled. Names must be unique across plugins.
- **Rows:** Cells are string, number, boolean, or `null` (empty cell / line gap). Return display units and share column names across blocks that should link.
- **Caching (`maxAge`):** Seconds an identical response is reused. In documents, visible blocks refresh on that schedule (minimum 5 s). Omit `maxAge` to fetch only on open, pull, or control change.
- **Errors:** `DataSourceError` messages appear directly on the chart/block; any other thrown error shows `"did not answer"` and logs details on the server only.

## Limits and concurrency

- **Precedence:** Explicit query params (`?range=7d`) override document controls (`default.<name>`), which override schema defaults. Unused controls are ignored.
- **Hard caps:** 256 characters per param value, 2 KB total path, values starting with `$` are reserved/refused, 10,000 rows max, and 2 MB max response (audio streams by byte range and is exempt from the 2 MB cap).
- **Concurrency:** At most 4 concurrent reads per source and 16 server-wide. **Honour `signal`**: a read that ignores abort holds its concurrency slot until it returns.

## In a document

A Markdown note, file, or view `markdown` row can declare up to **6 controls** in YAML front matter (max **4 KB**), rendered as one bar above the page:

````markdown
---
controls:
  range:  {type: range, default: 24h, options: [1h, 24h, 7d, 30d]}
  period: {type: period, default: auto, options: [1m, 5m, 1h]}
  model:  {type: pick, from: "datasource:usage/models.csv", value: id, title: name, all: All models}
---

::: {.stats}
![](datasource:metrics/now.csv)
:::

```vega-lite
{"title": "CPU", "usermeta": {"headline": {"url": "datasource:metrics/now.csv", "key": "CPU"}},
 "data": {"url": "datasource:metrics/series.csv"}, "mark": "line",
 "encoding": {"x": {"field": "t", "type": "temporal"}, "y": {"field": "host_cpu", "type": "quantitative"}}}
```
````

| Control | Keys | Values |
|---|---|---|
| `range` | `default`, `options` | Durations (`1h`, `7d`, `3mo`) or `all` |
| `period` | `default`, `options` | Durations (`auto` is always included) |
| `pick` | `default`, `options` or `from`, `value`, `title`, `all` | Static options, or up to **200 rows** from a `from` data source (`value` = sent param, `title` = label, `all` = send-nothing option) |

### YAML rules for `controls:`

Controls use a strict YAML subset—follow these four rules or the bar will not parse:

- Put `controls:` alone on its line (`controls: {…}` on one line is not read).
- **Quote any `datasource:` path** (plain values cannot contain `:`, `#`, `,`, `[`, `]`, `{`, `}`, etc.).
- **Keep keys unquoted** (`{"type": "pick"}` is ignored); write each control and key once.
- **No tabs, anchors, aliases, tags, block scalars (`|`, `>`), or nesting** (only flat `name: {k: v}` or indented `k: v` entries, with `[a, b]` or `- a` lists).

### Document behavior

- **No templating:** Controls feed data source parameters only—never prose, titles, or chart specs. Controls reset to defaults on open; a picker's `from` source re-reads when other controls change. The device's time zone is sent automatically as default `tz` if declared.
- **Stats and headlines:** Wrap a table in `::: {.stats}` to render `key`, `value`, `detail`, and `tone` rows as stat cards. Add `"usermeta": {"headline": {"url": "…", "key": "…"}}` to a Vega-Lite spec to pull a stat row's value and detail into the chart's header.
- **Opt-in loading:** User documents wait for **Load live data** before fetching anything (built-in plugin pages load immediately).
- **Chat replies are snapshots:** A `datasource:` chart or embed in a chat reply reads **once** on tap (no front matter/controls). To auto-refresh in chat, add `"usermeta": {"live": true}` to a chart spec or wrap an embed in `::: {.live}` (or `::: {.stats .live}`).
- Check a document before sending with `oppi render <file>` (see [Viewers and the editor](../viewers.md#diagrams-maps-and-charts)).

## Audio

An `audio` data source returns the current audio file for a track card (`![Jazz](datasource:radio/now.audio?station=jazz)`):

```ts
const now = defineDataSource({
  name: "radio/now",
  kind: "audio",
  description: "What the station plays now.",
  params: obj({ station: opt(oneOf(["jazz", "news"], { default: "jazz" })) }),
  async read({ station }) {
    const track = await latest(station);
    if (!track) throw new DataSourceError("Nothing is playing.");
    return { audio: { file: track.path, title: track.title, artist: "Radio" }, maxAge: 30 };
  },
});
```

- `audio.file` must be an absolute path to a supported local audio file (`.mp3`, `.m4a`, `.aac`, `.flac`, `.wav`, `.ogg`, `.opus`, etc.); the file path never leaves the server. Download remote audio on the server first.
- Always set **`maxAge`** unless `read()` is instant—otherwise every byte-range request from the player calls `read()` again. Range reads use `ETag`/`If-Range` so track changes never splice two files.
- Optional `title`, `artist`, and `album` override file tags for the card and Now Playing. Tracks share the app's single audio player (no queue or live audio stream) and wait for **Load live data** or Play in replies and notes.

## Time windows

Core does no time arithmetic. Use `timeWindow` from `oppi/v1` to turn `range`, `period`, and `shift` strings (`m`, `h`, `d`, `w`, `mo` = 30 d, `y` = 365 d, `all` = `maxRange`) into epoch-ms bounds:

```ts
const window = timeWindow(params, { periods: ["1m", "5m", "30m", "2h"], points: 360, maxRange: "30d" });
// { from, to, periodMs, shiftMs }
```

`auto` picks the shortest period in `periods` keeping rows under `points`; invalid ranges/periods or windows over 10,000 rows throw `DataSourceError`.

## Built-in data sources

- **`example-datasource`** (off by default): `example/waves` (rows), `example/places` (map), `example/tune` (audio).
- **`server-telemetry`** (when Server Metrics is on): `metrics/series` and `metrics/now` (backs **Server Metrics**).
- **`server-usage`**: `usage/totals`, `usage/headlines`, `usage/daily`, `usage/models`, `usage/workspaces`, `usage/days`, `usage/hours`, `usage/sessions`, `usage/costliest` (backs **Usage**).

## Security

- Data sources run in the server process with your permissions—only enable plugins you trust.
- Always bind parameters (never splice into SQL, URLs, or shell commands), prefer `oneOf()` over `str()`, and never accept file paths as parameters.
- Routes require owner or paired-device auth. [Sandbox](../sandbox.md) VMs cannot reach data sources.

Wire format, error codes, and grammar contract: [`protocol/live-documents.json`](../../protocol/live-documents.json) and [`protocol/media-info.json`](../../protocol/media-info.json).
