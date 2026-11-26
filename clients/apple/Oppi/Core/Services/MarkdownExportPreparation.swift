import CoreGraphics
import UIKit

/// What an image or PDF export of a Markdown document loads and draws before it
/// captures.
///
/// The export builds its own `AssistantMarkdownContentView` and captures it in
/// the same turn (`.export` mode applies each block where it is, and the
/// capture follows immediately). Blocks that are not ready show a loading frame:
/// a chart reads its `data.url` files and prepares, a `src=` table reads its
/// file, a chart and a map raster off the main thread, and a live map has no
/// tiles to draw off screen at all. So this prepares every one of them first,
/// through the document's own reads, and the capture then draws what is there.
///
/// The document is read with the export view's own configuration, so each block
/// resolves exactly what the applier will ask it for: a chart or table prepared
/// here is the one the block finds (`VegaLiteChartLoader.cached`,
/// `GeoJSONMapSnapshot.cached`).
@MainActor
enum MarkdownExportPreparation {
    /// How many map stills are drawn at once. The charts and tables are the
    /// loader's to schedule (`VegaLiteChartLoader.prefetch`).
    static let concurrency = 3

    /// Loads and draws every chart, `src=` table and map of `document`, so the
    /// export that captures it at `width` shows what the document says.
    /// `resourceAccess` is the document's own: the same files the reader reads,
    /// and the same chart results it already cached.
    static func prepare(
        document: String,
        resourceAccess: MarkdownResourceAccess,
        sourceFilePath: String?,
        width: CGFloat,
        scale: CGFloat,
        background: UIColor
    ) async {
        let blocks = blocks(
            in: document,
            resourceAccess: resourceAccess,
            sourceFilePath: sourceFilePath,
            width: width
        )
        guard !blocks.isEmpty else { return }

        // Charts and `src=` tables: the loader's own prefetch reads them a few
        // at a time in document order and joins a preparation already running,
        // so a block the reader loaded is not read again.
        if blocks.contains(where: { $0.readsFile }) {
            await VegaLiteChartLoader.prefetch(
                document: document,
                source: VegaLiteChartLoader.Source(
                    resourceAccess: resourceAccess,
                    sourceDirectory: Self.directory(of: sourceFilePath)
                )
            )
        }

        // Then, in document order, what the prefetch leaves the capture to do:
        // draw each chart's still, and keep a block's outcome the cache drops.
        let palette = ThemeRuntimeState.currentPalette()
        let colors = VegaLiteChartLoader.categoryColors(in: document)
        for block in blocks {
            switch block {
            case .chart(let code, let source):
                await drawChart(
                    code: code, source: source, colors: colors, width: width, scale: scale, palette: palette
                )
            case .table(let url, let language, let source):
                await keepTable(url: url, language: language, source: source)
            case .map:
                continue
            }
        }

        await MapStills(
            plans: blocks.compactMap(\.still),
            scale: scale,
            background: background
        ).run()
    }

    /// The document's charts, `src=` tables and maps, in the order they read.
    private static func blocks(
        in document: String,
        resourceAccess: MarkdownResourceAccess,
        sourceFilePath: String?,
        width: CGFloat
    ) -> [Block] {
        let config = AssistantMarkdownContentView.Configuration.make(
            content: document,
            isStreaming: false,
            themeID: ThemeRuntimeState.currentThemeID(),
            textSelectionEnabled: false,
            resourceAccess: resourceAccess,
            sourceFilePath: sourceFilePath,
            renderingMode: .export
        )
        // The message's named data (` ```csv id=NAME `), as the applier reads it
        // for a chart: it is part of what a chart's result is cached under.
        let namedData = VegaLiteChartLoader.namedData(in: document)
        var blocks: [Block] = []
        for segment in AssistantMarkdownSegmentSource().buildSegments(config) {
            switch segment {
            case .vegaLiteChart(let code, let sourceDirectory, let syntax):
                blocks.append(.chart(code: code, source: VegaLiteChartLoader.Source(
                    resourceAccess: resourceAccess,
                    sourceDirectory: sourceDirectory,
                    namedData: syntax == .vegaLite ? namedData : VegaLiteNamedData(),
                    syntax: syntax
                )))
            case .dataTable(_, let fence, let sourceDirectory):
                guard let url = fence["src"] else { continue }
                blocks.append(.table(url: url, language: fence.language, source: VegaLiteChartLoader.Source(
                    resourceAccess: resourceAccess,
                    sourceDirectory: sourceDirectory
                )))
            case .geoJSONMap(let code, let kind):
                blocks.append(.map(
                    plan: GeoJSONViewerPlan.resolved(
                        path: kind == .topojson ? "inline.topojson" : "inline.geojson",
                        text: code
                    ),
                    size: CGSize(width: width, height: NativeGeoJSONBlockView.inlineHeight)
                ))
            default:
                continue
            }
        }
        return blocks
    }

    private static func directory(of sourceFilePath: String?) -> String? {
        guard let sourceFilePath else { return nil }
        let directory = (sourceFilePath as NSString).deletingLastPathComponent
        return directory.isEmpty || directory == "." ? nil : directory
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

    /// A `src=` table's rows, kept for the capture when the cache does not hold
    /// them (a read that named no version, a file that could not be read): the
    /// block then shows its rows or its card, never "Loading table…".
    private static func keepTable(url: String, language: String, source: VegaLiteChartLoader.Source) async {
        guard VegaLiteChartLoader.cachedTable(url, language: language, source: source) == nil else { return }
        _ = await VegaLiteChartLoader.prepareTableForExport(url: url, language: language, source: source)
    }
}

/// One block that has to be ready before the export draws.
private enum Block {
    case chart(code: String, source: VegaLiteChartLoader.Source)
    case table(url: String, language: String, source: VegaLiteChartLoader.Source)
    case map(plan: GeoJSONViewerPlan, size: CGSize)

    /// Whether the loader's prefetch reads this block (it reads charts and
    /// `src=` tables; a map still is drawn here).
    var readsFile: Bool {
        switch self {
        case .chart, .table: true
        case .map: false
        }
    }

    var still: (plan: GeoJSONViewerPlan, size: CGSize)? {
        guard case .map(let plan, let size) = self else { return nil }
        return (plan, size)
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
