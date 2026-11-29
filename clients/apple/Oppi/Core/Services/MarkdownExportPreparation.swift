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

    /// Loads and draws every chart, embedded table and map of `document`, so
    /// the export that captures it at `width` shows what the document says.
    /// `resourceAccess` is the document's own: the same files the reader reads,
    /// read again with credential files left out.
    static func prepare(
        document: String,
        resourceAccess documentAccess: MarkdownResourceAccess,
        sourceFilePath: String?,
        width: CGFloat,
        scale: CGFloat,
        background: UIColor
    ) async {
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
        let segments = AssistantMarkdownSegmentSource().buildSegments(config)
        let blocks = blocks(in: segments, resourceAccess: resourceAccess, width: width)
        guard !blocks.isEmpty else { return }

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
        for block in blocks {
            switch block {
            case .chart(let code, let source, let width):
                await drawChart(
                    code: code, source: source, colors: colors, width: width, scale: scale, palette: palette
                )
            case .table(let embed):
                await keepTable(embed, access: resourceAccess)
            case .map(.file(let embed), _):
                await keepMap(embed, access: resourceAccess)
            case .map:
                continue
            }
        }

        await MapStills(
            plans: blocks.compactMap { $0.still(access: resourceAccess) },
            scale: scale,
            background: background
        ).run()
    }

    /// The charts, embedded tables and maps of `segments`, in the order they
    /// read, each with the width it draws at: a layout cell's column at
    /// `width`, else `width`.
    private static func blocks(in segments: [FlatSegment], resourceAccess: MarkdownResourceAccess, width: CGFloat) -> [Block] {
        segments.flatMap { segment -> [Block] in
            switch segment {
            case .vegaLiteChart(let code, let sourceDirectory, let syntax):
                let source = VegaLiteChartLoader.Source(
                    resourceAccess: resourceAccess,
                    sourceDirectory: sourceDirectory,
                    syntax: syntax
                )
                return [.chart(code: code, source: source, width: width)]
            case .dataTable(.file(let embed)):
                return [.table(embed)]
            case .geoJSONMap(let data):
                return [.map(data, size: CGSize(width: width, height: NativeGeoJSONBlockView.inlineHeight))]
            case .layout(let layout):
                let cellWidth = MarkdownLayoutRowView.columnWidth(layout.columns, width: width)
                return blocks(in: layout.cells.flatMap(\.segments), resourceAccess: resourceAccess, width: cellWidth)
            default:
                return []
            }
        }
    }

    // MARK: Charts

    /// A chart's outcome for the capture, and its still drawn here.
    ///
    /// A block lays a cached chart out at once but rasters it off the main
    /// thread (`NativeVegaLiteBlockView.drawSynchronously`), so a capture in
    /// that same turn would take the reserved frame: the still has to be in the
    /// pipeline before the capture asks for it
    /// (`DocumentRenderPipeline.cachedInlineGraphicalImage`).
    private static func drawChart(
        code: String,
        source: VegaLiteChartLoader.Source,
        colors: VegaLiteCategoryColors,
        width: CGFloat,
        scale: CGFloat,
        palette: ThemePalette
    ) async {
        let outcome = if let cached = VegaLiteChartLoader.cached(code: code, source: source) {
            cached
        } else {
            // Read, drawn by the cache or not, and kept for this draw either
            // way: the block cannot load it in the capture's turn.
            await VegaLiteChartLoader.prepareForExport(code: code, source: source)
        }
        guard case .chart(let document) = outcome else { return }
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
                scale: scale
            )
        }.value
    }

    /// An embedded table's rows, kept for the capture when the cache does not
    /// hold them (a read that named no version, a file that could not be read):
    /// the block then shows its rows or its card, never "Loading table…".
    private static func keepTable(_ embed: MarkdownDataEmbed, access: MarkdownResourceAccess) async {
        guard VegaLiteChartLoader.cachedTable(embed, access: access) == nil else { return }
        _ = await VegaLiteChartLoader.prepareTableForExport(embed, access: access)
    }

    /// An embedded map's text, kept the same way, for its still and its card.
    private static func keepMap(_ embed: MarkdownDataEmbed, access: MarkdownResourceAccess) async {
        guard VegaLiteChartLoader.cachedMap(embed, access: access) == nil else { return }
        _ = await VegaLiteChartLoader.prepareMapForExport(embed, access: access)
    }
}

/// One block that has to be ready before the export draws.
private enum Block {
    case chart(code: String, source: VegaLiteChartLoader.Source, width: CGFloat)
    case table(MarkdownDataEmbed)
    case map(MarkdownDataBlock, size: CGSize)

    /// The still a map draws: its fence's text, or its file's as read.
    @MainActor
    func still(access: MarkdownResourceAccess) -> (plan: GeoJSONViewerPlan, size: CGSize)? {
        guard case .map(let data, let size) = self else { return nil }
        let text: String
        switch data {
        case .fence(_, let code), .statsFence(_, let code): text = code
        case .file(let embed):
            guard let read = VegaLiteChartLoader.cachedMap(embed, access: access) else { return nil }
            text = read
        }
        let path = data.kind == .topojson ? "inline.topojson" : "inline.geojson"
        return (GeoJSONViewerPlan.resolved(path: path, text: text), size)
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
