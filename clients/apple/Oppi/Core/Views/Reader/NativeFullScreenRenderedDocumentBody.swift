import UIKit

/// Fullscreen body for single-canvas rendered document types. Org documents use
/// ``NativeFullScreenMarkdownBody`` so their multi-block content is virtualized.
final class NativeFullScreenRenderedDocumentBody: UIView, UIScrollViewDelegate {

    enum DocumentContent {
        case latex(String)
        /// `layoutWidth`: the width chat laid the diagram out for, or nil to
        /// lay it out for this body's first width.
        case mermaid(String, layoutWidth: CGFloat? = nil)
        case vegaLite(VegaLiteChartDocument)
    }

    /// A single-canvas diagram. A Mermaid diagram keeps one layout, chat's
    /// when it came from chat, and rests fitted to the width; a chart lays
    /// out for this body's width.
    private enum Diagram {
        case mermaid(String, layoutWidth: CGFloat?)
        case vegaLite(VegaLiteChartDocument)
    }

    private struct LatexView {
        let view: UIView
        let isGraphical: Bool
    }

    private let scrollView = UIScrollView()
    private var readerPreferences: FullScreenReaderPreferences
    private let themeID: ThemeID
    private var latexText: String?
    private var latexContentView: UIView?
    private var latexZoomContentView: UIView?
    private var installedLatexDoubleTap = false
    private(set) var mermaidPicker: ZoomableGraphicalView?
    private var diagramSource: (diagram: Diagram, theme: RenderTheme)?
    private var chartLayoutTask: Task<Void, Never>?
    /// A chart's cursor, selections and gestures, over its still canvas.
    private var chartInteraction: VegaLiteChartInteractionView?
    /// Full screen shows one chart, starting with nothing selected.
    private let chartSelections = VegaLiteSelectionStore()
    private var chartFilterTask: Task<Void, Never>?
    /// Series the chart's legend hides here.
    private var chartHiddenSeries: Set<VegaLiteValue> = []
    /// What a tap on the chart highlights, the rest drawn dimmed.
    private var chartHighlight: VegaLiteLinkFields?
    private let palette: ThemePalette
    /// Layout width the current diagram was built for; nil before the first.
    private var mermaidLayoutWidth: CGFloat?
    /// Lays the diagram out again once a width change settles.
    private let mermaidResizeSettle = MermaidWidthSettle()
    /// The current layout outlived the turn that built it, so it has been on
    /// screen; width changes in that turn are still the first layout.
    private var mermaidLayoutHasBeenOnScreen = false
    /// The chart this body opened with counts its first layout for `app.chart_draw`;
    /// a new width, a hidden series, a highlight or a selection lays out the same draw.
    private var countsChartDraw = false
    #if DEBUG
    private(set) var debugMermaidLayoutCountForTesting = 0
    #endif
    private let reviewCommentSelectionRouter: ReviewCommentSelectionRouter?
    private let reviewCommentSourceContext: ReviewCommentSourceContext?

    init(
        content: DocumentContent,
        themeID: ThemeID? = nil,
        palette: ThemePalette,
        readerPreferences: FullScreenReaderPreferences = FullScreenReaderContentFamily.renderedDocument.defaultPreferences,
        reviewCommentSelectionRouter: ReviewCommentSelectionRouter?,
        reviewCommentSourceContext: ReviewCommentSourceContext?
    ) {
        self.readerPreferences = readerPreferences
        self.themeID = themeID ?? ThemeRuntimeState.currentThemeID()
        self.reviewCommentSelectionRouter = reviewCommentSelectionRouter
        self.reviewCommentSourceContext = reviewCommentSourceContext
        self.palette = palette
        super.init(frame: .zero)
        backgroundColor = palette.ui.bgDark

        var content = content
        // A Mermaid chart kind is a chart: it opens with a chart's touch
        // interaction. One with nothing to draw keeps Mermaid's placeholder.
        if case .mermaid(let text, _) = content, MermaidParser.isChart(text),
           case .chart(let document) = VegaLiteChartLoader.mermaidChart(text) {
            content = .vegaLite(document)
        }
        switch content {
        case .mermaid, .vegaLite:
            // ZoomableGraphicalView has its own scroll + zoom — embed directly.
            // The diagram is laid out once this body has a width
            // (`layoutMermaidForCurrentWidth`). It rests fitted to the width,
            // as chat shows it, with no card around it.
            if case .mermaid(let text, let layoutWidth) = content {
                diagramSource = (.mermaid(text, layoutWidth: layoutWidth), palette.renderTheme)
            } else if case .vegaLite(let document) = content {
                diagramSource = (.vegaLite(document), palette.renderTheme)
                countsChartDraw = true
            }
            let zoomable = ZoomableGraphicalView(size: CGSize(width: 1, height: 1), draw: { _, _ in })
            mermaidPicker = zoomable
            zoomable.translatesAutoresizingMaskIntoConstraints = false
            addSubview(zoomable)
            NSLayoutConstraint.activate([
                zoomable.leadingAnchor.constraint(equalTo: leadingAnchor),
                zoomable.trailingAnchor.constraint(equalTo: trailingAnchor),
                zoomable.topAnchor.constraint(equalTo: topAnchor),
                zoomable.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            if case .vegaLite(let document) = content {
                installChartInteraction(document, in: zoomable)
            }

        case .latex(let text):
            // LaTeX uses the outer scroll view.
            scrollView.translatesAutoresizingMaskIntoConstraints = false
            scrollView.alwaysBounceVertical = true
            scrollView.showsVerticalScrollIndicator = true
            scrollView.showsHorizontalScrollIndicator = true
            scrollView.backgroundColor = palette.ui.bgDark
            scrollView.accessibilityIdentifier = "fullscreen-latex.scroll"
            scrollView.accessibilityLabel = "Full-screen formula"
            scrollView.alwaysBounceHorizontal = true
            addSubview(scrollView)
            NSLayoutConstraint.activate([
                scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
                scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
                scrollView.topAnchor.constraint(equalTo: topAnchor),
                scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            latexText = text
            installLatexContent(text: text)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Lays the formulas out at the current text size, replacing any earlier
    /// layout. A replacement starts at the top at fit zoom, as a new body would.
    private func installLatexContent(text: String) {
        if let previous = latexContentView {
            scrollView.zoomScale = scrollView.minimumZoomScale
            previous.removeFromSuperview()
            latexZoomContentView = nil
        }
        let latex = makeLatexView(text: text)
        let contentView = latex.view
        latexContentView = contentView
        contentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentView)

        NSLayoutConstraint.activate([
            contentView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 14),
            contentView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -14),
            contentView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 12),
            contentView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -12),
        ])

        // LaTeX keeps its natural width. The content guide grows beyond
        // the viewport when needed, creating real two-axis overflow.
        contentView.widthAnchor.constraint(
            greaterThanOrEqualTo: scrollView.frameLayoutGuide.widthAnchor,
            constant: -28
        ).isActive = true

        if latex.isGraphical {
            latexZoomContentView = contentView
            scrollView.minimumZoomScale = 1
            scrollView.maximumZoomScale = 4
            scrollView.bouncesZoom = true
            scrollView.delegate = self
            if !installedLatexDoubleTap {
                installedLatexDoubleTap = true
                DoubleTapZoom.install(
                    on: scrollView,
                    target: self,
                    action: #selector(handleLatexDoubleTap(_:))
                )
            }
            updateLatexAccessibilityValue()
        }
        scrollView.contentOffset = CGPoint(
            x: -scrollView.adjustedContentInset.left,
            y: -scrollView.adjustedContentInset.top
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutMermaidForCurrentWidth()
    }

    /// A Mermaid diagram is laid out once: for the width chat laid it out
    /// for, so full screen shows chat's exact layout (the same render cache
    /// entry), else for this body's first width. A width change only refits
    /// the rest. No height cap: full screen scrolls down and zooms instead.
    ///
    /// A chart lays out for this body's own width and again when it changes.
    /// Until a layout has been on screen, every width lays out at once. After
    /// that, width changes (rotation, split view, Stage Manager) keep the
    /// current chart until the width settles, then lay out once; a width
    /// that maps to the same layout width changes nothing, so the reader's
    /// zoom stays.
    private func layoutMermaidForCurrentWidth(settled: Bool = false) {
        guard let source = diagramSource, let zoomable = mermaidPicker, bounds.width > 0 else { return }
        if case .mermaid(let text, let layoutWidth) = source.diagram {
            guard mermaidLayoutWidth == nil else { return }
            let config = DocumentRenderPipeline.mermaidConfiguration(
                theme: source.theme,
                availableWidth: layoutWidth ?? bounds.width
            )
            mermaidLayoutWidth = config.maxWidth
            #if DEBUG
            debugMermaidLayoutCountForTesting += 1
            #endif
            let layout = DocumentRenderPipeline.layoutGraphical(
                parser: MermaidParser(), renderer: MermaidRenderer(), text: text, config: config
            )
            zoomable.update(size: layout.size, draw: layout.draw)
            zoomable.configureSemanticPick(map: layout.semanticMap) { [weak self] target in
                self?.presentSemanticComment(for: target)
            }
            // Pick availability is known only now; let the host refresh its controls.
            zoomable.onPickStateChange?(zoomable.isPickingObjects, zoomable.hasSelection)
            return
        }
        guard case .vegaLite(let loaded) = source.diagram else { return }
        let config = DocumentRenderPipeline.mermaidConfiguration(theme: source.theme, availableWidth: bounds.width)
        guard config.maxWidth != mermaidLayoutWidth else {
            mermaidResizeSettle.cancel()
            return
        }
        if mermaidLayoutHasBeenOnScreen, !settled {
            mermaidResizeSettle.schedule { [weak self] in self?.layoutMermaidForCurrentWidth(settled: true) }
            return
        }
        mermaidResizeSettle.cancel()
        mermaidLayoutWidth = config.maxWidth
        mermaidLayoutHasBeenOnScreen = false
        DispatchQueue.main.async { [weak self, width = config.maxWidth] in
            guard let self, self.mermaidLayoutWidth == width else { return }
            self.mermaidLayoutHasBeenOnScreen = true
        }
        let document = loaded.hiding(chartHiddenSeries).highlighting(chartHighlight)
        // A chart lays out off the main thread; charts take no Visual Markup.
        // The canvas draws the still layers; the interaction draws the rest.
        chartLayoutTask?.cancel()
        let started = ContinuousClock.now
        chartLayoutTask = Task { [weak self, weak zoomable] in
            let layout = await Task.detached(priority: .userInitiated) { () -> ChartLayoutBox? in
                let layout = DocumentRenderPipeline.layoutGraphical(
                    renderer: VegaLiteRenderer(part: .still), document: document.drawing,
                    identity: VegaLiteRenderer.stillIdentity(document.identity), config: config
                )
                guard let chart = layout.result as? VegaLiteLayout else { return nil }
                return ChartLayoutBox(size: layout.size, draw: layout.draw, chart: chart)
            }.value
            guard !Task.isCancelled, let self, let layout, self.mermaidLayoutWidth == config.maxWidth else { return }
            self.noteChartDrawn(loaded, drawMs: started.elapsedMs())
            zoomable?.update(size: layout.size, draw: layout.draw)
            self.chartInteraction?.configure(
                layout: layout.chart, contentRect: CGRect(origin: .zero, size: layout.size), palette: self.palette
            )
        }
    }

    /// Counts the chart this body opened with (`app.chart_draw`) at its first layout. Full
    /// screen has only the document, so a spec counts once there whatever it read from.
    private func noteChartDrawn(_ document: VegaLiteChartDocument, drawMs: Int) {
        guard countsChartDraw else { return }
        countsChartDraw = false
        ChartDrawTelemetry.record(chart: document, spec: document.source, scope: nil, surface: .fullscreen, drawMs: drawMs)
    }

    private func installChartInteraction(_ document: VegaLiteChartDocument, in zoomable: ZoomableGraphicalView) {
        let interaction = VegaLiteChartInteractionView(mode: .fullScreen)
        interaction.isAccessibilityElement = true
        interaction.accessibilityIdentifier = "vegaLite.fullScreen.chart"
        interaction.accessibilityLabel = document.title.map { String(localized: "Chart: \($0)") } ?? String(localized: "Chart")
        interaction.accessibilityTraits = [.image, .adjustable]
        interaction.onSummaryChange = { [weak interaction] in
            interaction?.accessibilityValue = interaction?.summary
        }
        interaction.onFilterSelectionsChange = { [weak self] selections in
            self?.refilterChart(document, selections)
        }
        interaction.onHiddenSeriesChange = { [weak self] hidden in
            guard let self else { return }
            self.chartHiddenSeries = hidden
            self.mermaidLayoutWidth = nil
            self.layoutMermaidForCurrentWidth(settled: true)
        }
        interaction.onHighlightChange = { [weak self] highlight in
            guard let self, highlight != self.chartHighlight else { return }
            self.chartHighlight = highlight
            self.mermaidLayoutWidth = nil
            self.layoutMermaidForCurrentWidth(settled: true)
        }
        interaction.attach(to: chartSelections)
        zoomable.installCanvasOverlay(interaction, drag: interaction.scrubGesture, tap: interaction.tapGesture)
        chartInteraction = interaction
    }

    /// Prepares the chart again for a `filter {param}` selection and lays it
    /// out at the current width; the latest selection wins.
    private func refilterChart(_ loaded: VegaLiteChartDocument, _ selections: VegaLiteSelections) {
        chartFilterTask?.cancel()
        chartFilterTask = Task { [weak self] in
            let filtered = await Task.detached(priority: .userInitiated) { loaded.refiltered(selections) }.value
            guard !Task.isCancelled, let self, let filtered, let theme = self.diagramSource?.theme else { return }
            self.diagramSource = (.vegaLite(filtered), theme)
            self.mermaidLayoutWidth = nil
            self.layoutMermaidForCurrentWidth(settled: true)
        }
    }

    private func presentSemanticComment(for target: SemanticTarget) {
        guard let reviewCommentSelectionRouter, let reviewCommentSourceContext else { return }
        let request = ReviewCommentSelectionRequest(
            selectedText: target.label,
            source: reviewCommentSourceContext,
            semanticAnchor: target.semanticAnchor()
        )
        ReviewCommentInlineDraftPresenter.present(
            sourceView: self,
            request: request,
            router: reviewCommentSelectionRouter
        )
    }

    @objc private func handleLatexDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard let latexZoomContentView else { return }
        DoubleTapZoom.toggle(
            in: scrollView,
            tapInContent: gesture.location(in: latexZoomContentView),
            fitScale: scrollView.minimumZoomScale
        )
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        latexZoomContentView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateLatexAccessibilityValue()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateLatexAccessibilityValue()
    }

    private func updateLatexAccessibilityValue() {
        guard latexZoomContentView != nil else { return }
        let zoomPercent = Int((scrollView.zoomScale * 100).rounded())
        let horizontalOffset = max(
            0,
            scrollView.contentOffset.x + scrollView.adjustedContentInset.left
        )
        scrollView.accessibilityValue = "Zoom \(zoomPercent) percent, horizontal offset \(Int(horizontalOffset.rounded())) points"
    }

    private func makeLatexView(text: String) -> LatexView {
        let config = RenderConfiguration(
            fontSize: UIFont.preferredFont(forTextStyle: .title1).pointSize * readerPreferences.textScale,
            maxWidth: 800,
            theme: themeID.palette.renderTheme,
            displayMode: .document
        )
        let multiLayout = DocumentRenderPipeline.layoutLatexExpressions(text: text, config: config)
        if let source = multiLayout.exactSourceFallback {
            return LatexView(
                view: DocumentRenderPipeline.makeLatexSourceFallbackView(
                    source: source,
                    palette: themeID.palette
                ),
                isGraphical: false
            )
        }

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = multiLayout.spacing
        stack.alignment = .leading
        stack.widthAnchor.constraint(
            greaterThanOrEqualToConstant: max(multiLayout.totalSize.width, 1)
        ).isActive = true

        for (expr, source) in zip(multiLayout.expressions, multiLayout.sources) {
            let drawView = GraphicalRendererUIView()
            drawView.configure(
                size: expr.size,
                draw: expr.draw,
                accessibilityLabel: FlatSegment.formulaAccessibilityLabel(for: source)
            )
            drawView.translatesAutoresizingMaskIntoConstraints = false
            drawView.widthAnchor.constraint(equalToConstant: max(expr.size.width, 1)).isActive = true
            drawView.heightAnchor.constraint(equalToConstant: max(expr.size.height, 1)).isActive = true
            stack.addArrangedSubview(drawView)
        }

        return LatexView(view: stack, isGraphical: true)
    }

}

/// A chart layout handed from its background layout to the main thread.
private struct ChartLayoutBox: @unchecked Sendable {
    let size: CGSize
    let draw: (CGContext, CGPoint) -> Void
    let chart: VegaLiteLayout
}

extension NativeFullScreenRenderedDocumentBody: ReaderBody {
    /// LaTeX lays out again at the new text size; a diagram ignores reader
    /// preferences (its content has no Viewing Options).
    func applyReaderPreferences(_ preferences: FullScreenReaderPreferences) {
        guard preferences != readerPreferences else { return }
        readerPreferences = preferences
        guard let latexText else { return }
        installLatexContent(text: latexText)
    }

    /// Charts take no Visual Markup: no picking and no Annotate.
    private var isChart: Bool {
        if case .vegaLite? = diagramSource?.diagram { return true }
        return false
    }

    var picker: (any ReaderPicking)? { isChart ? nil : mermaidPicker }

    var annotateAvailability: ReaderAnnotateAvailability { isChart ? .unavailable : .ready }

    func renderedSnapshot() async throws -> UIImage {
        layoutIfNeeded()
        let bounds = bounds
        guard bounds.width > 1, bounds.height > 1 else {
            throw PaperMarkupCanvasSession.SnapshotError.notReady
        }
        let renderer = UIGraphicsImageRenderer(bounds: bounds)
        return renderer.image { _ in
            drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
    }
}

#if DEBUG
extension NativeFullScreenRenderedDocumentBody {
    func debugToggleLatexZoomForTesting(at pointInContent: CGPoint) {
        guard latexZoomContentView != nil else { return }
        DoubleTapZoom.toggle(
            in: scrollView,
            tapInContent: pointInContent,
            fitScale: scrollView.minimumZoomScale,
            animated: false
        )
    }
}
#endif
