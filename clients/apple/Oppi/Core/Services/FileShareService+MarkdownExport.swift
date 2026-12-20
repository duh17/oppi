import CoreGraphics
import UIKit

/// The image and PDF export of a Markdown (or Org) document: its page view,
/// its snapshot, and the blocks the export loads before either one.
///
/// The export builds its own `AssistantMarkdownContentView` and captures it in
/// the same turn (`.export` mode draws each block where it is applied). Charts
/// and `src=` tables load asynchronously and maps have no tiles off screen, so
/// every one of them is prepared first (`MarkdownExportPreparation`): the
/// capture then draws charts, tables and map stills that are already there
/// instead of "Loading chart…" and an empty map box.
///
/// The page it draws on is a `MarkdownExportPage`. Share → Image and PDF use
/// `.share`, built from `FileShareService`'s Export Configuration
/// (`textLayoutWidth`, `exportPadding`, `imageScale`, `maxImageHeight`), so
/// image and PDF exports stay one page size and one background
/// (`currentBackgroundColor`). A render preview draws the same view on a
/// device-sized page, cut into several (`markdownExportPages`).
///
/// Never visible: the view is laid out in a bare host view that is in no
/// window, and nothing changes the app's theme or text size.
extension FileShareService {
    /// The page a Markdown export draws on.
    ///
    /// The document is one strip: `horizontalPadding` either side of the
    /// laid-out view and `verticalPadding` above and below it. The strip is cut
    /// into pages `pageHeight` tall from its top, the last one as tall as what
    /// is left, and drawing stops after `maxPages`.
    struct MarkdownExportPage: Equatable, Sendable {
        /// The width the document is laid out at.
        var contentWidth: CGFloat
        /// Pixels per point.
        var scale: CGFloat
        /// Left and right of the document.
        var horizontalPadding: CGFloat
        /// Above the document's top and below its end.
        var verticalPadding: CGFloat
        /// The tallest a page is, in points.
        var pageHeight: CGFloat
        /// The most pages drawn.
        var maxPages: Int

        /// A page's width in points.
        var width: CGFloat { contentWidth + horizontalPadding * 2 }

        /// Share → Image and PDF: one 800 pt image at 3×, its content capped
        /// at `maxImageHeight`.
        @MainActor static var share: Self {
            Self(
                contentWidth: markdownExportContentWidth,
                scale: imageScale,
                horizontalPadding: exportPadding,
                verticalPadding: exportPadding,
                pageHeight: maxImageHeight + exportPadding * 2,
                maxPages: 1
            )
        }
    }

    /// A document drawn as pages, with what each of its blocks drew.
    struct MarkdownExportPages {
        /// Each page drawn, as PNG, in order: at most the page's `maxPages`.
        let pngs: [Data]
        /// The pages the whole document takes at this page height: more than
        /// `pngs.count` when the drawing stopped at the page limit.
        let neededPages: Int
        let report: RenderPreviewDeviceReport
        /// The main thread's share of the drawing after preparation: the
        /// layout, each page drawn, and the report. Each page's PNG encodes off
        /// it; preparation before awaits reads and draws charts off it.
        let mainThreadMs: Int
    }

    /// The width of the Share page: the layout width less its padding.
    static var markdownExportContentWidth: CGFloat {
        textLayoutWidth - exportPadding * 2
    }

    /// The view an image or PDF export captures. It reads its charts' and
    /// tables' files through the export's reads of `resourceAccess` — the access
    /// the document's reader has (`exportReads`) — and keeps no media providers:
    /// a video, audio strip or 3D scene is the deterministic static card in an
    /// export, whatever its reader shows. On the `page` surface its code wraps and
    /// its tables are flush, as a plugin page's `markdown` row draws them.
    static func makeMarkdownExportView(
        _ source: String,
        sourceFilePath: String? = nil,
        resourceAccess: MarkdownResourceAccess = .empty,
        width: CGFloat = markdownExportContentWidth,
        surface: RenderPreviewDeviceReport.Surface = .chat
    ) -> AssistantMarkdownContentView {
        let view = AssistantMarkdownContentView()
        view.backgroundColor = currentBackgroundColor
        // Commit video geometry at the snapshot content width so the static
        // card keeps 16:9 instead of a 320pt fallback stretched page-wide.
        view.bounds = CGRect(x: 0, y: 0, width: width, height: 1)
        view.apply(configuration: .make(
            content: source,
            isStreaming: false,
            themeID: ThemeRuntimeState.currentThemeID(),
            textSelectionEnabled: false,
            resourceAccess: exportReads(resourceAccess),
            sourceFilePath: sourceFilePath,
            renderingMode: .export,
            wrapsCodeBlocks: surface == .page,
            flushTables: surface == .page
        ))
        return view
    }

    /// The image an image export shares for `document`: the first page of
    /// `page`, which for `.share` is the whole document up to `maxImageHeight`.
    static func markdownExportImage(
        document: String,
        sourceFilePath: String?,
        resourceAccess: MarkdownResourceAccess,
        page: MarkdownExportPage = .share
    ) async -> UIImage {
        let laidOut = await layOutMarkdownExport(
            document: document, sourceFilePath: sourceFilePath, resourceAccess: resourceAccess, page: page
        )
        guard let first = laidOut.cuts.first else { return placeholderImage() }
        return pageRenderer(first, page: page).image { context in
            draw(laidOut.view, cut: first, page: page, in: context)
        }
    }

    /// `document` drawn as PNG pages of `page`, one page in memory at a time,
    /// and the report of what each block drew and where. The report's
    /// `renderer` takes `idiom`, `surface` and `window` from the caller (the
    /// request), and the theme, text size and build from the app.
    static func markdownExportPages(
        document: String,
        sourceFilePath: String?,
        resourceAccess: MarkdownResourceAccess,
        page: MarkdownExportPage,
        idiom: RenderPreviewDeviceReport.Idiom,
        surface: RenderPreviewDeviceReport.Surface,
        window: CGFloat
    ) async -> MarkdownExportPages {
        let laidOut = await layOutMarkdownExport(
            document: document, sourceFilePath: sourceFilePath, resourceAccess: resourceAccess, page: page,
            surface: surface
        )
        // Layout ran in preparation's last turn; each page's drawing is on the
        // main thread too, its PNG encoding is not.
        var held = ContinuousClock.now - laidOut.preparedAt
        var pngs: [Data] = []
        for cut in laidOut.cuts {
            // Each page's bitmap is encoded and let go before the next is drawn.
            let drawn = ContinuousClock.now
            let image = pageRenderer(cut, page: page).image { context in
                draw(laidOut.view, cut: cut, page: page, in: context)
            }
            held += ContinuousClock.now - drawn
            pngs.append(await Task.detached(priority: .userInitiated) { image.pngData() ?? Data() }.value)
        }
        let reportStarted = ContinuousClock.now
        let report = RenderPreviewDeviceReport(
            renderer: RenderPreviewDeviceReport.Renderer(
                idiom: idiom,
                surface: surface,
                window: Double(window),
                contentWidth: Double(page.contentWidth),
                scale: Double(page.scale),
                theme: ThemeRuntimeState.currentThemeID().rawValue,
                textSize: currentTextSize,
                build: currentBuild
            ),
            pages: laidOut.cuts.enumerated().map { index, cut in
                // In whole pixels, as the PNG has them.
                RenderPreviewDeviceReport.Page(
                    n: index + 1,
                    width: Double(page.width),
                    height: Double((cut.height * page.scale).rounded(.up) / page.scale)
                )
            },
            blocks: reportBlocks(in: laidOut.view, prepared: laidOut.prepared, page: page)
        )
        held += ContinuousClock.now - reportStarted
        return MarkdownExportPages(
            pngs: pngs, neededPages: laidOut.neededPages, report: report,
            mainThreadMs: Int(held.components.seconds * 1_000 + held.components.attoseconds / 1_000_000_000_000_000)
        )
    }

    /// The PDF an export shares for an Org document: the same page, drawn as an
    /// image (`DocumentRenderPipeline.orgToMarkdown` first, as its reader does).
    static func orgExportImage(
        org: String,
        documentPath: String?,
        resourceAccess: MarkdownResourceAccess
    ) async -> UIImage {
        await markdownExportImage(
            document: DocumentRenderPipeline.orgToMarkdown(org, documentPath: documentPath),
            sourceFilePath: documentPath,
            resourceAccess: resourceAccess
        )
    }

    /// The PDF an export shares for `document`: its page image, in one PDF page
    /// of the same size.
    static func markdownExportPDF(
        document: String,
        sourceFilePath: String?,
        resourceAccess: MarkdownResourceAccess
    ) async -> Data {
        let image = await markdownExportImage(
            document: document,
            sourceFilePath: sourceFilePath,
            resourceAccess: resourceAccess
        )
        // If the page has no size, the export has nothing to embed.
        guard image.size.width > 10, image.size.height > 10 else { return Data() }
        return embedImageInPDF(image)
    }

    /// The export's reads: the document's own files, asked for with credential
    /// files left out (`APIClient.excludesCredentialFiles`), and every media
    /// provider left out. A chart's `data.url` and a `src=` table read where the
    /// document's links read, but a key, token, or env file comes back as the
    /// server's refusal, which the block's card shows in its place; what these
    /// reads load is cached under their own identity, so nothing the reader drew
    /// from such a file reaches the export. A video, audio strip or 3D scene
    /// stays the still card an export draws instead of stopping to load media
    /// it cannot show.
    static func exportReads(_ access: MarkdownResourceAccess) -> MarkdownResourceAccess {
        func leavingCredentialsOut<Read>(_ read: () async throws -> Read) async throws -> Read {
            try await APIClient.$excludesCredentialFiles.withValue(true) { try await read() }
        }
        return MarkdownResourceAccess(
            identity: access.identity.excludingCredentialFiles(),
            fetchWorkspaceFile: access.fetchWorkspaceFile.map { fetch in
                { workspaceID, path, held in try await leavingCredentialsOut { try await fetch(workspaceID, path, held) } }
            },
            fetchSessionFile: access.fetchSessionFile.map { fetch in
                { workspaceID, sessionID, path, held in
                    try await leavingCredentialsOut { try await fetch(workspaceID, sessionID, path, held) }
                }
            },
            fetchHostFile: access.fetchHostFile.map { fetch in
                { path, held in try await leavingCredentialsOut { try await fetch(path, held) } }
            },
            // A source's rows are not a file: the export draws what the document reads.
            fetchSource: access.fetchSource
        )
    }

    // MARK: - Layout and pages

    /// One page of the document's strip: where it starts, in strip points, and
    /// how tall it is.
    private struct PageCut {
        let top: CGFloat
        let height: CGFloat
    }

    /// The export view of `document`, prepared and laid out at the page's
    /// content width, and the pages it cuts into.
    private struct LaidOutExport {
        /// Held so the view stays laid out: it is the view's only superview,
        /// and in no window.
        let host: UIView
        let view: UIView
        let prepared: [MarkdownExportPreparation.Prepared]
        /// The pages drawn: at most `maxPages`.
        let cuts: [PageCut]
        let neededPages: Int
        /// When preparation's last await returned: the layout and the capture
        /// that follow run in one main-thread turn.
        let preparedAt: ContinuousClock.Instant
    }

    private static func layOutMarkdownExport(
        document: String,
        sourceFilePath: String?,
        resourceAccess: MarkdownResourceAccess,
        page: MarkdownExportPage,
        surface: RenderPreviewDeviceReport.Surface = .chat
    ) async -> LaidOutExport {
        let prepared = await MarkdownExportPreparation.prepare(
            document: document,
            resourceAccess: resourceAccess,
            sourceFilePath: sourceFilePath,
            width: page.contentWidth,
            scale: page.scale,
            background: currentBackgroundColor
        )
        let preparedAt = ContinuousClock.now
        let view = makeMarkdownExportView(
            document, sourceFilePath: sourceFilePath, resourceAccess: resourceAccess, width: page.contentWidth,
            surface: surface
        )
        view.translatesAutoresizingMaskIntoConstraints = false
        let host = UIView(frame: CGRect(x: 0, y: 0, width: page.contentWidth, height: 10000))
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            view.topAnchor.constraint(equalTo: host.topAnchor),
        ])
        host.layoutIfNeeded()

        let contentHeight = view.bounds.height
        guard contentHeight > 0, page.pageHeight > 0, page.maxPages > 0 else {
            return LaidOutExport(
                host: host, view: view, prepared: prepared, cuts: [], neededPages: 0, preparedAt: preparedAt
            )
        }
        let stripHeight = contentHeight + page.verticalPadding * 2
        let neededPages = Int((stripHeight / page.pageHeight).rounded(.up))
        let cuts = (0 ..< min(neededPages, page.maxPages)).map { index in
            let top = CGFloat(index) * page.pageHeight
            return PageCut(top: top, height: min(page.pageHeight, stripHeight - top))
        }
        return LaidOutExport(
            host: host, view: view, prepared: prepared, cuts: cuts, neededPages: neededPages, preparedAt: preparedAt
        )
    }

    private static func pageRenderer(_ cut: PageCut, page: MarkdownExportPage) -> UIGraphicsImageRenderer {
        let format = UIGraphicsImageRendererFormat()
        format.scale = page.scale
        return UIGraphicsImageRenderer(size: CGSize(width: page.width, height: cut.height), format: format)
    }

    /// Draws the strip's `cut` into a page-sized context: the whole laid-out
    /// view, moved up by the page's top, so the context's bounds keep only the
    /// page and no bitmap of the whole document is ever made.
    private static func draw(
        _ view: UIView, cut: PageCut, page: MarkdownExportPage, in context: UIGraphicsImageRendererContext
    ) {
        currentBackgroundColor.setFill()
        context.fill(CGRect(origin: .zero, size: context.format.bounds.size))
        context.cgContext.translateBy(x: page.horizontalPadding, y: page.verticalPadding - cut.top)
        view.layer.render(in: context.cgContext)
    }

    // MARK: - Report

    /// Each block the report names, from its view in the laid-out `document`
    /// view: what it shows, where, and what preparation loaded for it.
    ///
    /// Preparation reads the export view's own segments, and the applier makes
    /// one view per segment, so the block views, found in document order, are
    /// `prepared` one for one.
    private static func reportBlocks(
        in document: UIView,
        prepared: [MarkdownExportPreparation.Prepared],
        page: MarkdownExportPage
    ) -> [RenderPreviewDeviceReport.Block] {
        let views = blockViews(in: document)
        assert(
            views.count == prepared.count && zip(views, prepared).allSatisfy { isView($0, of: $1) },
            "Block views \(views.map { type(of: $0) }) are not the prepared blocks \(prepared.map(\.kind))"
        )
        var blocks: [RenderPreviewDeviceReport.Block] = []
        for (view, block) in zip(views, prepared) {
            let (outcome, reason, rows) = reportOutcome(of: view, block)
            let frame = view.convert(view.bounds, to: document)
            let top = frame.minY + page.verticalPadding
            let pageIndex = Int((top / page.pageHeight).rounded(.down))
            blocks.append(RenderPreviewDeviceReport.Block(
                kind: block.kind,
                outcome: outcome,
                reason: reason,
                rows: rows,
                page: pageIndex + 1,
                frame: [
                    frame.minX + page.horizontalPadding,
                    top - CGFloat(pageIndex) * page.pageHeight,
                    frame.width,
                    frame.height,
                ].map { Double($0.rounded()) }
            ))
        }
        return blocks
    }

    /// The block views under `view`, depth first, in the order they draw.
    private static func blockViews(in view: UIView) -> [UIView] {
        view.subviews.flatMap { subview -> [UIView] in
            switch subview {
            case is NativeVegaLiteBlockView, is NativeDataTableBlockView, is NativeGeoJSONBlockView,
                 is NativeMermaidBlockView, is NativeLatexBlockView, is NativeMarkdownImageView:
                [subview]
            default:
                blockViews(in: subview)
            }
        }
    }

    private static func isView(_ view: UIView, of block: MarkdownExportPreparation.Prepared) -> Bool {
        switch block.kind {
        case .chart: view is NativeVegaLiteBlockView
        case .table, .stats: view is NativeDataTableBlockView
        case .map: view is NativeGeoJSONBlockView
        // A Mermaid chart kind draws through the chart path.
        case .diagram: drawsAsChart(block) ? view is NativeVegaLiteBlockView : view is NativeMermaidBlockView
        case .math: view is NativeLatexBlockView
        case .image: view is NativeMarkdownImageView
        }
    }

    /// What a block view shows: its card (a chart's, table's or map's, or a
    /// live data gate) with the card's own reason; else the block drawn, a chart
    /// native or by the engine as preparation loaded it; else whatever it shows
    /// in place of its drawing, as a card with that text.
    private static func reportOutcome(
        of view: UIView, _ block: MarkdownExportPreparation.Prepared
    ) -> (RenderPreviewDeviceReport.Outcome, reason: String?, rows: Int?) {
        if let card = first(VegaLiteFallbackCardView.self, in: view) {
            return (.card, card.reason, nil)
        }
        let drawn = switch block.kind {
        // A chart block names itself so once its raster shows.
        case .chart: view.accessibilityIdentifier?.hasPrefix("vegaLite.chart.open") == true
        case .diagram where drawsAsChart(block): view.accessibilityIdentifier?.hasPrefix("vegaLite.chart.open") == true
        case .map: first(UIImageView.self, in: view) { $0.accessibilityIdentifier == "geojson.still" && $0.image != nil } != nil
        case .image: first(UIImageView.self, in: view) { $0.image != nil } != nil
        case .table, .stats:
            first(DelimitedTableRenderView.self, in: view) != nil || first(LiveDocumentStatsView.self, in: view) != nil
        case .diagram: (view as? NativeMermaidBlockView)?.isDisplayingRenderedDiagram == true
        case .math: (view as? NativeLatexBlockView)?.isDisplayingRenderedFormula == true
        }
        // The report's words are for the agent that reads it, not localized.
        guard drawn else {
            let shown: String? = switch block.kind {
            case .diagram: "Shown as its Mermaid source: the diagram did not draw."
            case .math: "Shown as its LaTeX source: the formula did not draw."
            default: first(UILabel.self, in: view) { !($0.text ?? "").isEmpty }?.text
            }
            return (.card, shown ?? "Not drawn.", nil)
        }
        switch block.loaded {
        // A Mermaid chart is a diagram: drawn, whichever path drew it.
        case .chart(.chart, _) where block.kind == .diagram:
            return (.drawn, nil, nil)
        case .chart(.chart(let chart), let outside):
            switch chart.drawing {
            // Its largest layer's rows, as `ChartDrawTelemetry` counts them: a
            // chart's layers draw the same rows.
            case .native(let native): return (.native, nil, native.layers.map(\.table.count).max())
            case .scene: return (.engine, outside, chart.engineRows)
            }
        case .chart(.fallback(let fallback), _):
            // Drawn with no card while preparation fell back: the loader's word.
            return (.card, fallback.failure.reason, nil)
        case .table(.success(let table)):
            return (.drawn, nil, table.count)
        case .table(.failure), nil:
            return (.drawn, nil, nil)
        }
    }

    /// A Mermaid block whose kind draws through the chart path: preparation
    /// loaded it as a chart.
    private static func drawsAsChart(_ block: MarkdownExportPreparation.Prepared) -> Bool {
        if case .chart = block.loaded { true } else { false }
    }

    /// The first visible `T` under `view` (itself included), depth first,
    /// that `matches`; nothing inside a hidden view, a button or a code block.
    private static func first<T: UIView>(
        _ type: T.Type, in view: UIView, where matches: (T) -> Bool = { _ in true }
    ) -> T? {
        guard !view.isHidden, view.alpha > 0 else { return nil }
        if let match = view as? T, matches(match) { return match }
        guard !(view is UIButton), !(view is NativeCodeBlockView) else { return nil }
        for subview in view.subviews {
            if let match = first(type, in: subview, where: matches) { return match }
        }
        return nil
    }

    /// The app's text size: its Dynamic Type size, with its message text scale
    /// when that is not 100%.
    private static var currentTextSize: String {
        let category = UIApplication.shared.preferredContentSizeCategory
        let size = switch category {
        case .extraSmall: "XS"
        case .small: "S"
        case .medium: "M"
        case .large: "L"
        case .extraLarge: "XL"
        case .extraExtraLarge: "XXL"
        case .extraExtraExtraLarge: "XXXL"
        case .accessibilityMedium: "AX1"
        case .accessibilityLarge: "AX2"
        case .accessibilityExtraLarge: "AX3"
        case .accessibilityExtraExtraLarge: "AX4"
        case .accessibilityExtraExtraExtraLarge: "AX5"
        default: category.rawValue
        }
        let percent = Int((FontPreferences.messageTextScale * 100).rounded())
        return percent == 100 ? size : "\(size) \(percent)%"
    }

    /// `<version> (<build>)` of this app: the report's, and the render provider frame's.
    static var currentBuild: String {
        let client = TelemetryClientIdentity.current
        let version = client.appVersion ?? "unknown"
        return client.buildNumber.map { "\(version) (\($0))" } ?? version
    }
}
