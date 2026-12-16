import CoreGraphics
import UIKit

/// What an image or PDF export of a Markdown document loads and draws before it
/// captures.
///
/// The export builds its own `AssistantMarkdownContentView` and captures it in
/// the same turn (`.export` mode applies each block where it is, and the
/// capture follows immediately). Blocks that are not ready show a loading frame:
/// a chart reads its `data.url` files and prepares, an embedded table or map
/// reads its file, a chart and a map raster off the main thread, and a live map
/// has no tiles to draw off screen at all. So this prepares every one of them
/// first, through the document's own reads, and the capture then draws what is
/// there.
///
/// The document is read with the export view's own configuration, so each block
/// resolves exactly what the applier will ask it for: a chart, table or map
/// prepared here is the one the block finds (`VegaLiteChartLoader.cached`,
/// `GeoJSONMapSnapshot.cached`), at the width it draws at (a layout cell's
/// column, else the document's). Its files are read through the export's reads
/// (`FileShareService.exportReads`), as the export view reads them: a block
/// whose file is a credential prepares the card that says it was left out.
@MainActor
enum MarkdownExportPreparation {
    /// How many map stills are drawn at once. The charts and tables are the
    /// loader's to schedule (`VegaLiteChartLoader.prefetch`).
    static let concurrency = 3

    /// One block an export's report names, as preparation found it: in
    /// document order, layout cells included, one per block view the export
    /// lays out for a chart, table, map, stats, diagram, formula or image.
    struct Prepared {
        let kind: RenderPreviewDeviceReport.Kind
        /// What preparation loaded for the block; nil for one it does not load
        /// (a Mermaid diagram drawn as a diagram, a formula, image, inline
        /// table or map). A Mermaid chart kind is a `diagram` loaded as a chart.
        let loaded: Loaded?
    }

    /// What preparation loaded for a block, which the block finds in the
    /// loader's caches when the export lays it out.
    enum Loaded {
        /// A chart's outcome. `outside` is why its spec is not in the native
        /// subset when the engine drew it and the spec itself says so; a spec
        /// that only its data takes outside the subset has none.
        case chart(VegaLiteBlockOutcome, outside: String?)
        /// An embedded table's rows, or why it has none.
        case table(Result<VegaLiteTable, VegaLiteFailure>)
    }

    /// Loads and draws every chart, embedded table and map of `document`, so
    /// the export that captures it at `width` shows what the document says.
    /// `resourceAccess` is the document's own: the same files the reader reads,
    /// read again with credential files left out.
    ///
    /// Returns every block the export's report names, with what was loaded
    /// for it.
    @discardableResult
    static func prepare(
        document: String,
        resourceAccess documentAccess: MarkdownResourceAccess,
        sourceFilePath: String?,
        width: CGFloat,
        scale: CGFloat,
        background: UIColor
    ) async -> [Prepared] {
        let resourceAccess = FileShareService.exportReads(documentAccess)
        let config = AssistantMarkdownContentView.Configuration.make(
            content: document,
            isStreaming: false,
            themeID: ThemeRuntimeState.currentThemeID(),
            textSelectionEnabled: false,
            resourceAccess: resourceAccess,
            sourceFilePath: sourceFilePath,
            renderingMode: .export
        )
        // The export view's own build: one segment list for both, so every
        // block the view draws is one prepared here (a parse that keeps source
        // lines leaves HTML tables unrewritten, and can read other blocks).
        let segments = AssistantMarkdownSegmentSource().buildSegments(config)
        let blocks = located(segments, width: width)
        guard !blocks.isEmpty else { return [] }

        // Charts and embedded files: the loader's own prefetch reads them a few
        // at a time in document order, each file once. A block the reader
        // loaded is read again under the export's reads, which leave a
        // credential out where the reader shows it.
        let reads = VegaLiteChartLoader.prefetchBlocks(in: segments)
        if !reads.isEmpty {
            await VegaLiteChartLoader.prefetch(blocks: reads, access: resourceAccess)
        }

        // Then, in document order, what the prefetch leaves the capture to do:
        // draw each chart's still, and keep a block's outcome the cache drops.
        let palette = ThemeRuntimeState.currentPalette()
        let colors = VegaLiteChartLoader.categoryColors(in: document)
        var prepared: [Prepared] = []
        var stills: [(data: MarkdownDataBlock, size: CGSize)] = []
        for block in blocks {
            switch block.segment {
            case .vegaLiteChart(let code, let sourceDirectory, let syntax):
                let source = VegaLiteChartLoader.Source(
                    resourceAccess: resourceAccess,
                    sourceDirectory: sourceDirectory,
                    syntax: syntax
                )
                let outcome = await drawChart(
                    code: code, source: source, colors: colors, width: block.width, palette: palette
                )
                prepared.append(Prepared(
                    kind: kind(of: syntax), loaded: .chart(outcome, outside: outsideReason(outcome, code: code))
                ))
            case .dataTable(let data):
                var loaded: Loaded?
                if case .file(let embed) = data {
                    loaded = .table(await keepTable(embed, access: resourceAccess))
                }
                prepared.append(Prepared(kind: data.drawsStats ? .stats : .table, loaded: loaded))
            case .geoJSONMap(let data):
                if case .file(let embed) = data {
                    await keepMap(embed, access: resourceAccess)
                }
                stills.append((data, CGSize(width: block.width, height: NativeGeoJSONBlockView.inlineHeight)))
                prepared.append(Prepared(kind: .map, loaded: nil))
            case .mermaidDiagram:
                prepared.append(Prepared(kind: .diagram, loaded: nil))
            case .latexBlock:
                prepared.append(Prepared(kind: .math, loaded: nil))
            case .image:
                prepared.append(Prepared(kind: .image, loaded: nil))
            default:
                continue
            }
        }

        await MapStills(
            plans: stills.compactMap { Self.still($0.data, size: $0.size, access: resourceAccess) },
            scale: scale,
            background: background
        ).run()
        return prepared
    }

    /// A chart fence's block: every Mermaid block is a `diagram`, its chart
    /// kinds included, so the report pairs its charts with the checker's
    /// Vega-Lite ones in document order.
    private static func kind(of syntax: VegaLiteChartSyntax) -> RenderPreviewDeviceReport.Kind {
        switch syntax {
        case .vegaLite: .chart
        case .mermaid: .diagram
        }
    }

    /// The blocks of `segments` a report names, in the order they read, each
    /// with the width it draws at: a layout cell's column at `width`, else
    /// `width`.
    private static func located(
        _ segments: [FlatSegment],
        width: CGFloat
    ) -> [(segment: FlatSegment, width: CGFloat)] {
        segments.flatMap { segment -> [(segment: FlatSegment, width: CGFloat)] in
            switch segment {
            case .vegaLiteChart, .dataTable, .geoJSONMap, .mermaidDiagram, .latexBlock, .image:
                return [(segment, width)]
            case .layout(let layout):
                let cellWidth = MarkdownLayoutRowView.columnWidth(layout.columns, width: width)
                return located(layout.cells.flatMap(\.segments), width: cellWidth)
            default:
                return []
            }
        }
    }

    /// Why the spec of a chart the engine drew is outside the native subset,
    /// as the parse that sent it there says. Nil for any other outcome, and
    /// for a spec whose data took it outside (that parse succeeds).
    private static func outsideReason(_ outcome: VegaLiteBlockOutcome, code: String) -> String? {
        guard case .chart(let document) = outcome, case .scene = document.drawing else { return nil }
        do throws(VegaLiteSpec.Issue) {
            _ = try VegaLiteSpec.parse(code)
            return nil
        } catch {
            guard case .outside(let reason) = error else { return nil }
            return reason
        }
    }

    // MARK: Charts

    /// A chart's outcome for the capture, and its still drawn here.
    ///
    /// A block lays a cached chart out at once but rasters it off the main
    /// thread (`NativeVegaLiteBlockView.drawSynchronously`), so a capture in
    /// that same turn would take the reserved frame: the still has to be in the
    /// pipeline before the capture asks for it
    /// (`DocumentRenderPipeline.cachedInlineGraphicalImage`), at the scale the
    /// block rasters at whatever the page's scale.
    private static func drawChart(
        code: String,
        source: VegaLiteChartLoader.Source,
        colors: VegaLiteCategoryColors,
        width: CGFloat,
        palette: ThemePalette
    ) async -> VegaLiteBlockOutcome {
        let outcome = if let cached = VegaLiteChartLoader.cached(code: code, source: source) {
            cached
        } else {
            // Read, drawn by the cache or not, and kept for this draw either
            // way: the block cannot load it in the capture's turn.
            await VegaLiteChartLoader.prepareForExport(code: code, source: source)
        }
        guard case .chart(let document) = outcome else { return outcome }
        // The colours the block gives this chart, assigned in the document's
        // order (`NativeVegaLiteBlockView.adoptColors`): they are part of the
        // identity the still is kept under.
        let categories = document.drawing.chart?.paletteCategories() ?? []
        let drawn = categories.isEmpty ? document : document.coloring(colors.assign(categories))
        let config = DocumentRenderPipeline.mermaidConfiguration(theme: palette.renderTheme, availableWidth: width)
        let renderer = VegaLiteRenderer(part: .still)
        let identity = VegaLiteRenderer.stillIdentity(drawn.identity)
        let drawing = drawn.drawing
        _ = await Task.detached(priority: .userInitiated) {
            DocumentRenderPipeline.renderInlineGraphicalImage(
                renderer: renderer,
                document: drawing,
                identity: identity,
                config: config,
                scale: NativeVegaLiteBlockView.rasterScale
            )
        }.value
        return outcome
    }

    /// An embedded table's rows, kept for the capture when the cache does not
    /// hold them (a read that named no version, a file that could not be read):
    /// the block then shows its rows or its card, never "Loading table…".
    private static func keepTable(
        _ embed: MarkdownDataEmbed, access: MarkdownResourceAccess
    ) async -> Result<VegaLiteTable, VegaLiteFailure> {
        if let cached = VegaLiteChartLoader.cachedTable(embed, access: access) { return .success(cached) }
        return await VegaLiteChartLoader.prepareTableForExport(embed, access: access)
    }

    /// An embedded map's bytes, kept the same way, for its still and its card.
    private static func keepMap(_ embed: MarkdownDataEmbed, access: MarkdownResourceAccess) async {
        guard VegaLiteChartLoader.cachedMap(embed, access: access) == nil else { return }
        _ = await VegaLiteChartLoader.prepareMapForExport(embed, access: access)
    }
}

extension MarkdownExportPreparation {
    /// The still a map draws: its fence's text, or its file's bytes as read.
    fileprivate static func still(
        _ data: MarkdownDataBlock, size: CGSize, access: MarkdownResourceAccess
    ) -> (plan: GeoJSONViewerPlan, size: CGSize)? {
        guard case .map(let format) = data.kind.presentation else {
            preconditionFailure("a \(data.kind) table never draws as a map")
        }
        switch data {
        case .fence(_, let code), .statsFence(_, let code):
            return (GeoJSONViewerPlan.parsing(code, as: format), size)
        case .file(let embed):
            guard let read = VegaLiteChartLoader.cachedMap(embed, access: access) else { return nil }
            return (GeoJSONViewerPlan.parsing(data: read, as: format), size)
        }
    }
}

/// One export's map stills, `concurrency` of them at a time.
///
/// A class, and isolated to the main actor, so a window of stills can be drawn
/// at once: each task captures this job, which stays on the main actor, instead
/// of a plan (main-actor data that cannot be sent).
@MainActor
private final class MapStills {
    private let plans: [(plan: GeoJSONViewerPlan, size: CGSize)]
    private let scale: CGFloat
    private let background: UIColor

    init(plans: [(plan: GeoJSONViewerPlan, size: CGSize)], scale: CGFloat, background: UIColor) {
        self.plans = plans
        self.scale = scale
        self.background = background
    }

    func run() async {
        guard !plans.isEmpty else { return }
        var start = 0
        while start < plans.count {
            let end = min(start + MarkdownExportPreparation.concurrency, plans.count)
            var running: [Task<Void, Never>] = []
            for index in start ..< end {
                running.append(Task { @MainActor in await self.draw(index) })
            }
            for task in running { await task.value }
            start = end
        }
    }

    private func draw(_ index: Int) async {
        let (plan, size) = plans[index]
        _ = await GeoJSONMapSnapshot.prepare(plan: plan, size: size, scale: scale, background: background)
    }
}
