# Vega-Lite chart blocks

A ` ```vega-lite ` Markdown block draws as a native chart (`VegaLiteRenderer` over `OppiCore/Charts/VegaLite`) in chat, the reader, and full screen; `VegaLiteChartInteractionView` draws its selections over the still raster. Contributor and agent guidance for writing one:

## The contract

`protocol/vega-lite-subset.json` is the contract: marks, channels, keys, scale types, transforms, time units, expression functions, data caps, named-data fence languages, and the reason templates a fallback card and the checker both print. `VegaLiteSubset` and `VegaLiteReason` hold it on the app side (contract-tested against the file); `scripts/vega-lite/check-view.ts` applies it before a block is sent. Change all three together.

Mermaid `pie`, `xychart` and `quadrantChart` are charts: `MermaidParser.isChart` routes them to the chart block, and `VegaLiteMermaidChart` translates them to a spec inside the subset.

`VegaLiteSpec.parse` *is* the subset check: `.outside` carries the card's one-line reason for anything the renderer will not draw, `.invalid` for a spec no renderer could draw. A card's **Send to agent** stages the failing spec and that reason as a review comment for the next message.

## Data

- `data.url` reads a CSV, TSV, or JSON file: the document's folder, else the workspace root (`VegaLiteChartLoader.fetch`).
- Charts sharing a file share one read and one parse per version (`VegaLiteChartLoader.readFile`): concurrent reads join, rows cache by `FileVersion` (32 MB), and an answer stands for `answerLifetime` for the other charts of an open.
- A ` ```csv id=NAME ` or ` ```tsv id=NAME ` fence in the same message is the data a block reads with `"data": {"name": "NAME"}`. `VegaLiteChartLoader.namedData(in:)` scans for it: resolution is order-independent, the fence must sit at the top level (never in a list), a fence still streaming is not data, and a name two fences share is unreadable. Values type as a CSV file's do, from how the spec encodes them.
- Inline `values` stop at 200 rows; a CSV over 5 MB, JSON over 2 MB, or over 100,000 rows shows "Too large to draw here" unparsed.

## Selections

- A param is a tap (`{"type": "point", "fields": ["lap"]}`), a scrub (`{"type": "point", "encodings": ["x"], "on": "pointermove", "nearest": true}`), or a full-screen brush (`{"type": "interval", "encodings": ["x"]}`); read it with `condition {param, empty}` or `filter {param}`.
- A param name is one selection across a message or document (`VegaLiteSelectionStore`): charts that each define `scrub` on `km` move together, snapping to their nearest `km` under `nearest`.
- Touch needs no params (`VegaLiteChartInteractionView`, shared by chat, reader and full screen): the readout lists every shown series (`VegaLiteInteraction.readout`), and legend chips hide or solo series (`VegaLiteChart.hiddenSeries`) without rescaling the axes. `"bind": "legend"` hands the chips to the spec's param.

## Rules a chart must keep

- **One chart per block**: a single view or a `layer`; no `concat`, `facet`, or `repeat`.
- **A selection param sits on one layer**, never on a layer parent: Vega-Lite copies it into every layer (`Duplicate signal name`).
- **A reversed axis needs a baseline.** Lower-is-better bars take a reversed `domain` *and* `y2: {"datum": <slow end>}`, or they hang from the far edge.
- **Thresholds are the person's data**: `"scale": {"type": "threshold", "domain": [140, 150, 160, 171], "range": [five colours]}`.
- **Oppi themes the chart.** Colours stay out unless they carry meaning (`mark.color`, a threshold `range`).
- **Frame it in the spec.** A block holds its spec laid out with no rows while its data loads (`VegaLiteChartLoader.frameSize`); a set `height` and a colour `scale.domain` make that the drawn height, so nothing moves when it draws.

## Check a block

```sh
bun scripts/vega-lite/check-view.ts <file.view.md>                  # paths from the file's folder
bun scripts/vega-lite/check-view.ts - --root <workspace> < reply.md  # paths from the workspace root
```

It exits 1 unless every block is `ok`: `✗` is broken for every renderer, `⊘` is a block the app shows as its card. Its reasons come from the shared table.

```csv id=miles
mile,pace
1,4.9
2,4.7
```

```vega-lite
{"title": "Mile splits", "data": {"name": "miles"}, "mark": "bar",
 "encoding": {"x": {"field": "mile", "type": "ordinal"}, "y": {"field": "pace", "type": "quantitative"}}}
```

Tests: `bun test scripts/vega-lite/check-view.test.ts`, and Apple `VegaLiteSpecTests`, `VegaLiteNamedDataTests`, `VegaLiteEngineTests`, `VegaLiteBudgetTests`, `VegaLiteInteractionTests`, `VegaLiteLegendTests`, `VegaLiteMermaidChartTests`, `VegaLiteReaderChartHeightTests`; UI `VegaLiteInteractionUITests`, `ReaderChartInteractionUITests`.
