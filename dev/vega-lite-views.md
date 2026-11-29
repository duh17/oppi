# Vega-Lite chart blocks

A ` ```vega-lite ` Markdown block draws as a native chart (`VegaLiteRenderer` over `OppiCore/Charts/VegaLite`) in chat, the reader, and full screen; `VegaLiteChartInteractionView` draws its selections over the still raster. A spec outside the native subset draws through the official Vega engine instead (below). Contributor and agent guidance for writing one:

## The contract

`protocol/vega-lite-subset.json` is the contract: marks, channels, keys, scale types, transforms, time units, expression functions, data caps, the languages that draw as linked tables and maps (`MarkdownDataKind`), and the reason templates a fallback card and the checker both print. `VegaLiteSubset` and `VegaLiteReason` hold it on the app side (contract-tested against the file); `scripts/vega-lite/check-view.ts` applies it too. Change all three together.

Mermaid `pie`, `xychart` and `quadrantChart` are charts: `MermaidParser.isChart` routes them to the chart block, and `VegaLiteMermaidChart` translates them to a spec inside the subset.

`VegaLiteSpec.parse` *is* the subset check, per block: `.outside` (or `.outside` from `VegaLiteChart.prepare`) routes it to the engine (`VegaLiteChartLoader.prepareWithEngine`), `.invalid` is a card. `VegaLiteNormalizer` first rewrites JSON as Vega-Lite's normalizers do: `repeat` into a concat, `row`/`column`/`facet` channels into a facet, `errorbar`/`errorband` into their aggregate and part layers.

## Native statistics and panels

- `VegaLiteStatistics` ports `vega-statistics` (bins, quantiles, regressions, loess, curve sampling) line for line. `scripts/vega-lite/parity-goldens.ts` writes `OppiTests/Fixtures/vega-lite-parity.json` from the vendored engine; `VegaLiteParityTests` compares rows and boxes. Rerun it (`--check` in review) when a case or the engine changes.
- A facet splits its layers per panel after the child's transforms, bins and aggregates ran over every row (aggregates group by the facet fields), so panels share bins. Layers keep layer-major order, so still layers stay ahead of selection layers.
- `VegaLiteChart.panelScales` keys x and y per panel (`VegaLiteScales.Key.panel`); `PanelGrid` places panels and labels a shared axis on outer panels only. `VegaLiteInteraction` reads, scrubs and taps the panel under the finger; a repeated param is one selection. A card remains only for a spec no renderer draws (Vega-Lite's own compile error included), data off the device, a budget, or an engine failure; its **Send to agent** stages the spec and reason as a review comment for the next message.

## The Vega engine

- `VegaEngine` owns one `JSContext` on its own serial queue, never the main thread, and the queue of waiting charts: it loads on the first engine chart (`warmUp()`), runs each under `chartBudget` (past it the card shows and the context is abandoned; JavaScriptCore cannot stop a script), moves waiting charts to a fresh context, and gives the uncached busy card while an abandoned run lives. It drops an idle context on a memory warning.
- Rows stop at `maxRows` (`engineRows`), generated ones too: `VegaEngineInput` counts `sequence` data and clamps `density` and `quantile`; the bridge caps `sequence()`. A timeout or busy card is never cached; a cancelled block's finished scene is.
- No network, no `eval`/`Function`: `VegaEngineInput` inlines every `data` (through the loader's shared, version-cached reads; a remote URL is a card), and expressions run through `vega-interpreter` (`ast: true`). `VegaEngineBridge.js` is the only app script.
- The bundles are vendored by `clients/apple/scripts/vendor-vega-engine.ts` (pinned npm integrity; `--check` fails on drift) into `Oppi/Resources/VegaEngine`, with `VegaEngine-LICENSES.md`; never edit them by hand.
- `ChartDrawTelemetry` (`app.chart_draw`) counts a chart once per apply and surface per app run, never a redraw; the engine's run is `app.chart_load`'s `engine_ms` and `cold`. `server/scripts/chart-draw-review.ts` reads both: temporary evidence for whether the engine's bundles can go.
- `VegaScene` is the bridge's scenegraph; `VegaSceneLayout` turns it into `VegaLiteLayout` items and touch targets. Colours arrive as `VegaSceneTheme` tokens mapped at layout, so a theme change never reruns the engine. Legend chips come only from fill or stroke colour legends and hide by each mark's colour-field value (`Item.key`), never by colour.

## Data

- Data is `data.url` (CSV, TSV, or JSON: the document's folder, else the workspace root; `VegaLiteChartLoader.fetch`) or `values`. A `name` reads only the spec's own `datasets`. A wiki path in a workspace note reads from the root unless it starts `./` or `../`, a note outside every workspace reads from its own folder, and `data.url` reads from the document's folder, so a file beside a note is written `./data/x.csv` in both; `~/…` and `/…` name a host file. `check-view.ts` warns on the bare wiki form in a note.
- A read that a file being rewritten got in the way of (no bytes, a dropped connection, no answer) is asked again at `VegaLiteChartLoader.retryDelays`, and a block's card once more after `settleDelay`, so a block draws the settled file instead of a card; a 404, a refusal, and bytes over a budget are answered at once. A bare wiki embed the workspace root has no file for is then read once from the note's folder (`MarkdownDataEmbed.noteFolderPath`), so a table draws the file the chart beside it reads. The host sends exactly the bytes it names a version for, or drops the connection (`sendFileBytes`).
- Charts sharing a file share one read and one parse per version (`VegaLiteChartLoader.readFile`): concurrent reads join, rows cache by `FileVersion` (32 MB), and an answer stands for `answerLifetime` for the other charts of an open.
- Inline `values` stop at 200 rows; a CSV over 5 MB, JSON over 2 MB, or over 100,000 rows shows "Too large to draw here" unparsed.
- A fence is read by its language alone (`MarkdownFence.language`).
- A `datasource:` path (in `data.url` or an embed) is a plugin's read: `server/src/source-reads.ts` serves `GET /data-sources/{source}/{file}`; grammar in `protocol/live-documents.json` (`LiveDocumentGrammar`, contract-tested), guide `docs/extensions/data-sources.md`. `oppi datasource list` names them, with params and columns. `LiveDocumentSourcePath` is the grammar check, and the only way a request is built (`APIClient.sourceRead`, through `MarkdownResourceAccess.fetchSource`); the loader reads it like a file version, keyed by server, path and defaults, with its `max-age` as expiry.
- `LiveDocumentModel` owns one shown document's "Load live data" and control values, carried as `MarkdownResourceAccess.Identity.liveData`, so blocks, prefetch and export read alike. Its hosts (`LiveDocumentHost`): the reader body, `PluginScreenMarkdownCell`, and `AssistantMarkdownContentView` (chat). `LiveDocumentYAML` reads `controls` from tree-sitter's YAML tree, in step with `scripts/vega-lite/controls.ts` (cases: `document.frontMatter`); `LiveDocumentControlBar` draws them; `LiveSourceRefresh` asks a block again as its answer ages; `LiveDocumentStatsView` draws a `.stats` div's table. Marks: `usermeta` (`VegaLiteSpec`), `.live` (`FlatSegment.applying`).
- An embedded table or map file takes every embed's path: `MarkdownWikiLinkRewriter` makes a `MarkdownDataEmbed` after the origin check (Org's bare `[[file:x]]` arrives as `![](x)`), `FlatSegment` a `.dataTable(.file)` or `.geoJSONMap(.file)`, read by `VegaLiteChartLoader.loadTable` or `loadMap` (versioned like `data.url`; a map capped at the JSON budget).

## Layout rows

- `MarkdownDivExtension` makes each `:::` fence line a `MarkdownBlock.divFence` leaf, so the blocks between stay top-level for every other reader (find, outline, export, streaming).
- `FlatSegment.build` makes a top-level `layout-ncol` div one `.layout` of Quarto's cells; other divs draw plainly. `CommonMarkStreamingParser.firstOpenBlock` keeps an open layout div in the streaming tail.
- `MarkdownLayoutRowView` gives each cell its own `AssistantMarkdownSegmentApplier`; cells stack below `minimumColumnWidth` (280 pt). The reader rebuilds a row instead of parking it (`FullScreenMarkdownSegmentCell.yieldArrangedSegmentViews`).
- Org never lays out: `MarkdownBlockSerializer` escapes `:::`.

## Links and selections

- Blocks of one message or note link by column name, with no syntax (`VegaLiteLinking`, which owns the sharing rules; scope `VegaLiteSelectionStore`). Its id-like column list (`isIDLike`) is mirrored in `links.ts`.
- Followers: charts (`VegaLiteInteraction.follow`, `VegaLiteChart.highlight`), tables (`NativeDataTableBlockView`), maps (`NativeGeoJSONBlockView`). An embedded table or map always takes part, a map fence too, and a csv fence when a chart encodes one of its columns (`VegaLiteLinking.headerShares`). Engine-drawn charts neither share nor follow.
- `VegaLiteLinkedRows` matches by column kind (numbers and dates as numbers, text exactly) on indexes built on first use, never a scan per frame; it is also each chart layer's `rowIndex`.
- A spec's own params (tap, scrub, full-screen brush, `bind: "legend"`, read by `condition` or `filter`) stay inside that chart.
- check-view lists link groups per column and warns when a column holds numbers in one block and text in another (`scripts/vega-lite/links.ts`).
- Default nominal colours are per document: `VegaLiteCategoryColors` over `RenderTheme.categoricalAccents`.
- `DocumentBlockPrefetch` reads a finished document's charts and embedded files ahead (`VegaLiteChartLoader.prefetchBlocks`), with one progress line.
- Inline height: `VegaLiteInlinePresentation` clips at the surface's cap, never scales.
- Touch needs no params (`VegaLiteChartInteractionView`, shared by chat, reader and full screen): the readout lists every shown series (`VegaLiteInteraction.readout`), and legend chips hide or solo series (`VegaLiteChart.hiddenSeries`) without rescaling the axes. `"bind": "legend"` hands the chips to the spec's param.

## Rules a chart must keep

- **Prefer the subset.** A native chart lays out at the bubble's width, is 5–10× faster, and keeps selections live; an engine chart is static at its spec's size, with a tap readout and legend chips.
- **Blocks in one message or note link automatically through shared column names**; name a column the same in every block when it means the same thing, and differently when it doesn't.
- **A selection param sits on one layer**, never on a layer parent: Vega-Lite copies it into every layer (`Duplicate signal name`).
- **A reversed axis needs a baseline.** Lower-is-better bars take a reversed `domain` *and* `y2: {"datum": <slow end>}`, or they hang from the far edge.
- **Thresholds are the person's data**: `"scale": {"type": "threshold", "domain": [140, 150, 160, 171], "range": [five colours]}`.
- **Oppi themes the chart.** Colours stay out unless they carry meaning (`mark.color`, a threshold `range`).
- **Frame it in the spec.** A block holds its spec laid out with no rows while its data loads (`VegaLiteChartLoader.frameSize`); a set `height`, a colour `scale.domain`, and a facet `sort` list of its values make that the drawn height, so nothing moves when it draws.

## The checker

A repo tool for tests and review (the built-in pages' tests run it), not a writing step:

```sh
bun scripts/vega-lite/check-view.ts <file.view.md>                  # paths from the file's folder
bun scripts/vega-lite/check-view.ts - --root <workspace> < reply.md  # paths from the workspace root
```

It exits 1 when a block is `card` or `invalid`: `✗` is broken for every renderer (it runs the app's own Vega-Lite compiler on engine blocks), `⊘` is a card, `→` says why a `draws via Vega` block is not native. Its reasons come from the shared table. It checks embedded files like `data.url` (a bare wiki embed from `--root`, else the git checkout, then again from the note's folder as the app reads it), lists layouts, warns on fence words, and lists the bare wiki paths a note should write as `./…`. It reads a `datasource:` path from the running server with the CLI's owner credentials (`sources.ts`), sending the document's control defaults (`controls.ts`); a bad name, parameter, column or control fails with the data source's description.

::: {layout-ncol=2}
![[./runs/miles.csv]]

```vega-lite
{"title": "Mile splits", "data": {"url": "./runs/miles.csv"}, "mark": "bar",
 "encoding": {"x": {"field": "mile", "type": "ordinal"}, "y": {"field": "pace", "type": "quantitative"}}}
```
:::

Tests: `bun test scripts/vega-lite/check-view.test.ts`, `bun scripts/vega-lite/parity-goldens.ts --check`, and Apple `MarkdownDocumentGrammarTests`, `VegaLiteParityTests`, `VegaLiteSmallMultiplesTests`, `VegaSceneTests`, `VegaEngineChartTests`, `VegaLiteSpecTests`, `VegaLiteDataReasonTests`, `VegaLiteEngineTests`, `VegaLiteBudgetTests`, `VegaLiteInteractionTests`, `VegaLiteLegendTests`, `VegaLiteMermaidChartTests`, `ChartDrawTelemetryTests`, `VegaLiteReaderChartHeightTests`, `VegaLiteLinkingTests`, `VegaLiteDashboardReadabilityTests`, `LiveDocumentContractTests`, `LiveDocumentTests`, `LiveDocumentControlsTests`, `LiveDocumentStatsTests`, `LiveDocumentLoaderTests`, `LiveDocumentReaderTests`, `SourceReadAPIClientTests`; perf `LinkedSelectionPerfBench`; UI `VegaLiteInteractionUITests`, `ReaderChartInteractionUITests`; E2E `LiveDocumentE2ETests`, `ServerMetricsDocumentE2ETests` (`e2e.sh --native`).
