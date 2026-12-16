# Vega-Lite chart blocks

A ` ```vega-lite ` Markdown block draws natively (`VegaLiteRenderer` over `OppiCore/Charts/VegaLite`) in chat, the reader, and full screen; `VegaLiteChartInteractionView` handles selections over the still raster. Specs outside the native subset draw through the offline Vega engine (`VegaEngine`).

## Contract and routing

- `protocol/vega-lite-subset.json` is the contract: marks, channels, keys, scales, transforms, time units, expression functions, data caps and reason templates. The linked table/map fence kinds (`MarkdownDataKind`) are the `fences` of `protocol/formats.json`'s `linked` rows. `VegaLiteSubset`/`VegaLiteReason` (app) and `server/src/view-check/check-view.ts` (`oppi render`) both follow it—change all three together.
- `VegaLiteNormalizer` expands `repeat`, `row`/`column`/`facet` channels, and `errorbar`/`errorband`. `VegaLiteSpec.parse` is the subset check: `.outside` routes to `VegaEngine`, `.invalid` renders a fallback card.
- Mermaid `pie`, `xychart`, and `quadrantChart` route through `MermaidParser.isChart` → `VegaLiteMermaidChart` into the native subset.
- `VegaLiteStatistics` ports `vega-statistics` line for line; regenerate `OppiTests/Fixtures/vega-lite-parity.json` with `scripts/vega-lite/parity-goldens.ts` (`--check` in review). Facets run child transforms/bins over all rows before splitting panels so bins align; layers stay layer-major so still layers precede selection layers.

## The Vega engine

- `VegaEngine` owns one `JSContext` on a serial queue (never main thread), lazy-loaded on first use and dropped on memory warnings. Runs exceeding `chartBudget` show a fallback card and abandon the context onto a fresh one; timeout/busy cards are never cached.
- **No network, no `eval`/`Function`:** `VegaEngineInput` inlines local data (`engineRows` cap, generated `sequence` included) and evaluates expressions through `vega-interpreter` (`ast: true`). `VegaEngineBridge.js` is the only app script.
- Vendored bundles live in `Oppi/Resources/VegaEngine`, pinned with their hashes in `protocol/libraries.json` (`clients/apple/scripts/vendor-libraries.ts`, `--check` fails on drift; `server/tests/bundled-libraries.test.ts` checks the hashes, the Acknowledgements notice and the web size budget); never edit by hand.
- `VegaSceneLayout` maps `VegaSceneTheme` tokens at layout time so theme changes never rerun the engine. `ChartDrawTelemetry` (`app.chart_draw`, `app.chart_load`) and `server/scripts/chart-draw-review.ts` track native vs engine usage.

## Data and live documents

- Data comes from `data.url` (CSV, TSV, JSON relative to the document, else workspace root; `VegaLiteChartLoader.fetch`) or inline `values` (max 200 rows). Named `datasets` only read spec-local `datasets`.
- **Path rule:** In workspace notes, bare wiki embeds resolve from workspace root (`./` or `../` from the note's folder); host notes resolve from their own folder; `data.url` resolves from the document's folder. Write sibling data files as `./data/x.csv` in both; `~/…` and `/…` name host files.
- **Budgets & caching:** CSV > 5 MB, JSON > 2 MB, or > 100,000 rows fail unparsed. `VegaLiteChartLoader.readFile` deduplicates concurrent reads and caches parsed rows by `FileVersion` (32 MB); transient rewrite errors retry via `retryDelays`/`settleDelay`.
- **Data sources (`datasource:`):** Served by `server/src/source-reads.ts` (`GET /data-sources/{source}/{file}`); contract in `protocol/live-documents.json` (`LiveDocumentGrammar`), guide in `docs/extensions/data-sources.md`. `LiveDocumentSourcePath` validates and builds requests (`APIClient.sourceRead` via `MarkdownResourceAccess.fetchSource`), cached by server, path, defaults, and `max-age`.
- **Live documents:** `LiveDocumentModel` owns per-document load consent and control state (`MarkdownResourceAccess.Identity.liveData`) across its three `LiveDocumentHost`s (reader, `PluginScreenMarkdownCell`, `AssistantMarkdownContentView`). `LiveDocumentYAML` and `server/src/view-check/controls.ts` share the `document.frontMatter` contract cases.
- **Embeds & columns:** `MarkdownWikiLinkRewriter` turns table/map embeds into `MarkdownDataEmbed` (Org bare `[[file:x]]` arrives as `![](x)`). `MarkdownDivExtension` emits `:::` fence leaves so inner blocks stay top-level for find/outline/export; `FlatSegment.build` turns top-level `layout-ncol` into `.layout` (`MarkdownLayoutRowView`, stacks below 280 pt); `MarkdownBlockSerializer` escapes `:::` for Org.

## Links and selections

- `VegaLiteLinking` links native charts, embedded tables/maps, map fences, and column-sharing CSV fences within one message/note via shared column names (`VegaLiteSelectionStore`; `isIDLike` mirrored in `server/src/view-check/links.ts`). Engine charts do not link.
- `VegaLiteLinkedRows` indexes columns on first use (never per-frame scans). `VegaLiteCategoryColors` assigns per-document colors; `DocumentBlockPrefetch` prefetches data ahead; `VegaLiteInlinePresentation` clips inline height rather than scaling.

## Rules a chart must keep

- **Prefer the native subset:** fits bubble width, 5–10× faster, and links across blocks; engine charts are static with tap readout and legend chips only.
- **Match column names across blocks** that should link, and rename unrelated columns.
- **Put selection `params` on one layer**, never a layer parent (avoids `Duplicate signal name`).
- **Reversed-axis bars need a baseline:** set reversed `domain` and `y2: {"datum": <end>}`.
- **Thresholds are data:** `"scale": {"type": "threshold", "domain": [...], "range": [...]}`.
- **Let Oppi theme colors** unless color carries meaning (`mark.color`, threshold `range`).
- **Frame in the spec:** set `height`, color `scale.domain`, and facet `sort` so loading does not shift layout.

## Checker and tests

`server/src/view-check/` runs in the CLI (`oppi render <file.view.md>`, or `oppi render - --root <workspace> < reply.md`; `--json` matches `protocol/render-preview.json`). Exits 1 on any `card` or `invalid` block, validates `datasource:` paths and control defaults against the running server, and warns on bare wiki paths or column type mismatches.

A table file beside the chart that reads it (`server/tests/check-view.test.ts` checks this example):

::: {layout-ncol=2}
![[./runs/miles.csv]]

```vega-lite
{"title": "Mile splits", "data": {"url": "./runs/miles.csv"}, "mark": "bar",
 "encoding": {"x": {"field": "mile", "type": "ordinal"}, "y": {"field": "pace", "type": "quantitative"}}}
```
:::

Tests: server `check-view`, `bun scripts/vega-lite/parity-goldens.ts --check`, Apple `VegaLite*Tests`, `LiveDocument*Tests`, `MarkdownDocumentGrammarTests`, `SourceReadAPIClientTests`, `ChartDrawTelemetryTests`, `LinkedSelectionPerfBench`, and E2E `LiveDocumentE2ETests` / `ServerMetricsDocumentE2ETests` (`e2e.sh --native`).
