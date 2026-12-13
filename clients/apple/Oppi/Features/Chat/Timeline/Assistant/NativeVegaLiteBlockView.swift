import UIKit

/// A ` ```vega-lite ` block in Markdown, or a ` ```mermaid ` chart kind drawn
/// through its translation: a still chart in chat and the reader that scrubs
/// on touch and hold, selects on tap, and opens full screen on a tap with
/// nothing to select.
///
/// While the fence streams it is a code block. Once closed, the block holds
/// the height of its spec laid out with no rows (`VegaLiteChartLoader.frameSize`),
/// reads its data (`VegaLiteChartLoader`), prepares the chart off the main
/// thread, and rasterizes its still layers through `DocumentRenderPipeline` at
/// the bubble's width, at the chart's own height (`VegaLiteInlinePresentation`:
/// a chat bubble clips a tall chart at its cap, a note shows it whole). A
/// static reader lays out a chart whose data is already read on the spot (its
/// note's data is read ahead, `VegaLiteChartLoader.prefetch`), so it measures
/// the block at its final height, and rasters it off the main thread. The
/// selection layers, cursor and readout draw above that raster
/// (`VegaLiteChartInteractionView`), linked with the other blocks of the
/// message or document by column name (`VegaLiteSelectionStore`); another
/// block's highlight draws the raster again, dimmed outside it. A spec
/// outside the native subset arrives drawn by the Vega engine and shows the
/// same way. A block that cannot draw shows its card instead: "Can't draw
/// this chart" with the reason and spec for a spec no renderer draws (or
/// the engine failed on), "Can't draw here" for data off the device, "Too
/// large to draw here" for one over a budget, "Not drawn yet" while the engine
/// is still finishing another chart that ran too long. Charts take no Visual
/// Markup comments.
@MainActor
final class NativeVegaLiteBlockView: UIView {
    private let codeBlockView = NativeCodeBlockView()
    private let chartView: UIView = {
        let view = UIView()
        view.clipsToBounds = true
        view.layer.cornerRadius = 8
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()
    private let imageView: UIImageView = {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.isAccessibilityElement = false
        return view
    }()
    private let statusLabel: UILabel = {
        let label = UILabel()
        label.font = AppFont.systemSmall
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()
    private let interactionView = VegaLiteChartInteractionView(mode: .inline)
    /// Over the foot of a chart taller than its cap: a fade and a way to see it all.
    private let clipFade = CAGradientLayer()
    /// Made the first time the chart is clipped (`showClip`); most charts never are.
    private var openFullScreenButton: UIButton?
    /// How tall the block may stand (`VegaLiteInlinePresentation`).
    private var maxHeight = VegaLiteInlinePresentation.noteMaxHeight
    /// Selections when no enclosing document shares its own.
    private let ownSelections = VegaLiteSelectionStore()
    private var cardView: VegaLiteFallbackCardView?
    private var heightConstraint: NSLayoutConstraint?

    private var code: String?
    private var source: VegaLiteChartLoader.Source?
    /// Where this block draws, for `app.chart_draw`; nil counts nothing (an export).
    private var surface: ChartDrawTelemetry.Surface?
    /// A fresh `applyAsChart` counts the first chart or card the block then shows
    /// (`app.chart_draw`). Redrawing what it applied (new data, a spec rewritten in
    /// place, a selection, a hidden series, a new width) never sets it again.
    private var countsNextDraw = false
    private var palette: ThemePalette?
    private var document: VegaLiteChartDocument?
    private var loadTask: Task<Void, Never>?
    /// A revalidation asked for while a read ran (`revalidateFiles`).
    private var revalidatesAfterLoad = false
    /// Asks the chart's sources again as their answers age (`datasource:` data).
    private let sourceRefresh = LiveSourceRefresh()
    private var rasterTask: Task<Void, Never>?
    private var filterTask: Task<Void, Never>?
    /// The chart as loaded, before any `filter {param}` selection.
    private var loadedDocument: VegaLiteChartDocument?
    /// Series the legend hides. They stay hidden at a new width and across a
    /// `filter {param}` refilter; new content starts with every series.
    private var hiddenSeries: Set<VegaLiteValue> = []
    /// What another block of the document highlights (`VegaLiteLinking`).
    private var highlight: VegaLiteLinkFields?
    /// The colours the document's charts share, and this chart's categories' share of them.
    private var categoryColors: VegaLiteCategoryColors?
    private var assignedColors: [VegaLiteValue: Int] = [:]
    private var rasterWidth: CGFloat?
    private var naturalSize: CGSize?
    /// The width its owner lays the block out at, before the block has bounds
    /// of its own (a reader measures a segment before it is in a cell).
    private var preparationWidth: CGFloat?
    /// What the block holds while it loads and draws: its frame's height.
    private var reservedHeight = NativeVegaLiteBlockView.loadingHeight
    private let resizeSettle = MermaidWidthSettle()
    private var reviewCommentSelectionRouter: ReviewCommentSelectionRouter?
    private var reviewCommentSourceContext: ReviewCommentSourceContext?

    /// Height held while the data loads when the spec gives no frame, so the
    /// row does not start at zero.
    private static let loadingHeight: CGFloat = 120

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        codeBlockView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(codeBlockView)
        chartView.addSubview(imageView)
        chartView.addSubview(statusLabel)
        interactionView.frame = chartView.bounds
        interactionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        interactionView.isHidden = true
        chartView.addSubview(interactionView)
        clipFade.isHidden = true
        chartView.layer.addSublayer(clipFade)
        chartView.isHidden = true
        addSubview(chartView)
        let height = heightAnchor.constraint(equalToConstant: Self.loadingHeight)
        // Below required: a reader parks the block off its list at a fixed frame,
        // and a chart that draws there must not break this constraint for good.
        height.priority = .required - 1
        heightConstraint = height
        NSLayoutConstraint.activate([
            codeBlockView.topAnchor.constraint(equalTo: topAnchor),
            codeBlockView.leadingAnchor.constraint(equalTo: leadingAnchor),
            codeBlockView.trailingAnchor.constraint(equalTo: trailingAnchor),
            codeBlockView.bottomAnchor.constraint(equalTo: bottomAnchor),
            chartView.topAnchor.constraint(equalTo: topAnchor),
            chartView.leadingAnchor.constraint(equalTo: leadingAnchor),
            chartView.trailingAnchor.constraint(equalTo: trailingAnchor),
            chartView.bottomAnchor.constraint(equalTo: bottomAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: chartView.leadingAnchor, constant: 14),
            statusLabel.trailingAnchor.constraint(equalTo: chartView.trailingAnchor, constant: -14),
            statusLabel.centerYAnchor.constraint(equalTo: chartView.centerYAnchor),
        ])
        sourceRefresh.onFire = { [weak self] in self?.revalidateFiles(fresh: false) }
        interactionView.onOpenFullScreen = { [weak self] in _ = self?.openFullScreen() }
        interactionView.onFilterSelectionsChange = { [weak self] selections in self?.refilter(selections) }
        interactionView.onSummaryChange = { [weak self] in self?.updateAccessibilityValue() }
        interactionView.onHiddenSeriesChange = { [weak self] hidden in
            self?.hiddenSeries = hidden
            self?.renderForCurrentWidth()
        }
        interactionView.onHighlightChange = { [weak self] highlight in
            guard let self else { return }
            let before = self.document.map(self.drawn)?.identity
            self.highlight = highlight
            // Also while a raster is out: it is of the chart before this highlight,
            // and its result is dropped, so without a new one the block would wait
            // on "Drawing chart…" for good (a tap elsewhere, or joining a document
            // that has a highlight, while this chart draws).
            if let document = self.document, self.drawn(document).identity != before {
                self.renderForCurrentWidth()
            }
        }
    }

    /// The chart as drawn: in the document's colours, without the series its
    /// legend hides, dimmed outside the highlight.
    private func drawn(_ document: VegaLiteChartDocument) -> VegaLiteChartDocument {
        document.coloring(assignedColors).hiding(hiddenSeries).highlighting(highlight)
    }

    /// Takes the document's colour for each category `document` draws.
    private func adoptColors(of document: VegaLiteChartDocument) {
        guard let categories = document.drawing.chart?.paletteCategories(), !categories.isEmpty else { return }
        assignedColors = categoryColors?.assign(categories) ?? [:]
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        sourceRefresh.resume()
        interactionView.attach(to: enclosingVegaLiteSelections ?? ownSelections)
        if let loadedDocument, !loadedDocument.filterSelections(interactionView.selections).isEmpty {
            refilter(interactionView.selections)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configureReviewCommentSelection(router: ReviewCommentSelectionRouter?, sourceContext: ReviewCommentSourceContext?) {
        reviewCommentSelectionRouter = router
        reviewCommentSourceContext = sourceContext
        codeBlockView.configureReviewCommentSelection(router: router, sourceContext: sourceContext)
    }

    /// The fence is still open: show the spec as it streams.
    func applyAsCode(code: String, language: String, palette: ThemePalette, isOpen: Bool) {
        reset()
        self.code = code
        codeBlockView.isHidden = false
        codeBlockView.apply(language: language, code: code, palette: palette, isOpen: isOpen)
    }

    /// The fence is closed: draw the chart, or its card. `availableWidth` is the
    /// width the owner will lay the block out at; `drawsSynchronously` lays out
    /// a chart whose data is cached before returning (a static reader).
    /// `categoryColors` are the document's (`VegaLiteChartLoader.categoryColors`);
    /// `maxHeight` is the surface's cap (`VegaLiteInlinePresentation`).
    /// `holdsDrawnChart` keeps a chart this block drew from the same source on
    /// screen while a new spec loads and draws, instead of a loading frame: a
    /// document that rewrites a chart in place (a plugin page's live title).
    func applyAsChart(
        code: String,
        source: VegaLiteChartLoader.Source,
        palette: ThemePalette,
        categoryColors: VegaLiteCategoryColors? = nil,
        maxHeight: CGFloat = VegaLiteInlinePresentation.noteMaxHeight,
        availableWidth: CGFloat? = nil,
        drawsSynchronously: Bool = false,
        holdsDrawnChart: Bool = false,
        surface: ChartDrawTelemetry.Surface? = nil
    ) {
        if shows(code: code, source: source), self.palette?.uiCache === palette.uiCache, self.maxHeight == maxHeight,
           document != nil || cardView != nil || loadTask != nil {
            return
        }
        // The same spec whose document's live data changed (a control's value) draws
        // again in place too: only its rows are new.
        if holdsDrawnChart || self.code == code, holdsDrawing(from: source), self.palette?.uiCache === palette.uiCache,
           self.maxHeight == maxHeight {
            redrawInPlace(code: code, source: source, categoryColors: categoryColors)
            return
        }
        reset()
        self.code = code
        self.source = source
        self.palette = palette
        self.categoryColors = categoryColors
        self.maxHeight = maxHeight
        self.surface = surface
        countsNextDraw = surface != nil
        preparationWidth = availableWidth.flatMap { $0 > 0 ? $0 : nil }
        codeBlockView.isHidden = true
        if source.resourceAccess.identity.liveData == .notLoaded,
           let path = LiveDocumentSourcePath.written(inSpec: code).first {
            // Nothing reads a source before the person asks for the document's live data.
            chartView.isHidden = true
            heightConstraint?.isActive = false
            install(VegaLiteFallbackCardView(
                liveDataGate: path, title: VegaLiteSpec.previewTitle(code), palette: palette
            ))
            return
        }
        if let outcome = VegaLiteChartLoader.cached(code: code, source: source) {
            var drewInPlace = false
            if drawsSynchronously, case .chart(let document) = outcome, document.filterParams.isEmpty {
                drewInPlace = drawSynchronously(document, palette: palette)
            }
            if !drewInPlace { show(outcome) }
            revalidate(code: code, source: source)
            return
        }
        let width = layoutWidth
        if width > 0,
           let frame = VegaLiteChartLoader.frameSize(code: code, source: source, config: Self.configuration(palette, width: width)) {
            reservedHeight = presentation(naturalSize: frame, width: width).height
        }
        showStatus(String(localized: "Loading chart…"))
        loadTask = Task { [weak self] in
            let outcome = await VegaLiteChartLoader.load(code: code, source: source)
            guard !Task.isCancelled, let self, self.shows(code: code, source: source) else { return }
            // Held through the settle wait too, so a block reused for other
            // content (`reset`) cancels the whole load.
            defer { if !Task.isCancelled { self.finishLoad() } }
            self.show(outcome)
            // A card for a file a write got in the way of gives way to the
            // settled chart; one that stays unreadable keeps it, and one the
            // server answered for (not there, refused) is not asked again.
            guard case .fallback(let fallback) = outcome, case .unavailable(_, isFinal: false) = fallback.failure else { return }
            try? await source.resourceAccess.liveSourceClock.sleep(for: VegaLiteChartLoader.settleDelay)
            guard !Task.isCancelled, self.shows(code: code, source: source) else { return }
            let settled = await VegaLiteChartLoader.load(code: code, source: source)
            guard case .chart = settled, !Task.isCancelled, self.shows(code: code, source: source) else { return }
            self.cardView?.removeFromSuperview()
            self.cardView = nil
            self.show(settled)
        }
    }

    /// Whether the block holds this spec read from this source: a reused block
    /// can hold the same spec from another workspace or folder.
    private func shows(code: String, source: VegaLiteChartLoader.Source) -> Bool {
        self.code == code && self.source?.resourceAccess.identity == source.resourceAccess.identity
            && self.source?.sourceDirectory == source.sourceDirectory
    }

    /// Whether the block shows a drawn chart read from `source`'s origin and folder,
    /// whatever each one's live data.
    private func holdsDrawing(from source: VegaLiteChartLoader.Source) -> Bool {
        document != nil && imageView.image != nil && cardView == nil
            && self.source?.resourceAccess.identity.hasSameOrigin(as: source.resourceAccess.identity) == true
            && self.source?.sourceDirectory == source.sourceDirectory
    }

    /// Loads a new spec while the drawn chart stays on screen; its raster replaces
    /// the old one when ready. A spec that cannot draw shows its card.
    private func redrawInPlace(code: String, source: VegaLiteChartLoader.Source, categoryColors: VegaLiteCategoryColors?) {
        loadTask?.cancel()
        filterTask?.cancel()
        filterTask = nil
        self.code = code
        self.source = source
        self.categoryColors = categoryColors
        if let outcome = VegaLiteChartLoader.cached(code: code, source: source) {
            loadTask = nil
            replaceDrawing(with: outcome)
            revalidate(code: code, source: source)
            return
        }
        loadTask = Task { [weak self] in
            let outcome = await VegaLiteChartLoader.load(code: code, source: source)
            guard !Task.isCancelled, let self, self.shows(code: code, source: source) else { return }
            self.replaceDrawing(with: outcome)
            self.finishLoad()
        }
    }

    /// The block's read is done; a revalidation asked for meanwhile runs now, since that read
    /// may have answered before the files changed.
    private func finishLoad() {
        loadTask = nil
        if let code, let source {
            sourceRefresh.schedule(
                at: VegaLiteChartLoader.sourceRefreshDeadline(code: code, source: source),
                for: self,
                clock: source.resourceAccess.liveSourceClock
            )
        }
        guard revalidatesAfterLoad else { return }
        revalidatesAfterLoad = false
        revalidateFiles()
    }

    /// The new outcome of the block's spec: a chart replaces the drawn one when its
    /// raster is ready, keeping the series the legend hides; a card replaces it now.
    private func replaceDrawing(with outcome: VegaLiteBlockOutcome) {
        guard case .chart(let document) = outcome, imageView.image != nil else {
            let width = preparationWidth
            let height = heightConstraint?.constant ?? Self.loadingHeight
            // The apply's draw is still to count when its first chart had not drawn yet.
            let counts = countsNextDraw
            reset()
            preparationWidth = width
            reservedHeight = height
            countsNextDraw = counts
            show(outcome)
            return
        }
        self.document = document
        loadedDocument = document
        adoptColors(of: document)
        if !document.filterSelections(interactionView.selections).isEmpty {
            refilter(interactionView.selections)
        } else {
            renderForCurrentWidth()
        }
    }

    /// Asks again for the chart's data files (a document that knows they changed),
    /// past any answer the loader shares for a moment: a changed file draws again in
    /// place, and a card for a file that was not there gives way to the chart once it
    /// is. A block still reading asks again when that read ends. Without `fresh`
    /// (a source's answer aged), an answer another block just got stands.
    func revalidateFiles(fresh: Bool = true) {
        guard let code, let source else { return }
        guard loadTask == nil else {
            revalidatesAfterLoad = true
            return
        }
        if document != nil {
            revalidate(code: code, source: source, fresh: fresh)
        } else if cardView != nil {
            reloadAfterCard(code: code, source: source)
        }
    }

    /// A card's spec read again, as the settle wait reads it: a chart replaces the card;
    /// a card again leaves the one shown.
    private func reloadAfterCard(code: String, source: VegaLiteChartLoader.Source) {
        loadTask = Task { [weak self] in
            let outcome = await VegaLiteChartLoader.load(code: code, source: source)
            guard !Task.isCancelled, let self, self.shows(code: code, source: source) else { return }
            if case .chart = outcome {
                self.cardView?.removeFromSuperview()
                self.cardView = nil
                self.show(outcome)
            }
            self.finishLoad()
        }
    }

    /// A cached chart's data files may have changed since it was drawn: ask
    /// for each holding the version drawn, and draw again only when one did,
    /// keeping the drawn chart on screen until the new raster replaces it.
    /// `fresh` asks the host even when another chart's answer is a moment old.
    private func revalidate(code: String, source: VegaLiteChartLoader.Source, fresh: Bool = false) {
        loadTask = Task { [weak self] in
            let changed = await VegaLiteChartLoader.revalidated(code: code, source: source, fresh: fresh)
            guard !Task.isCancelled, let self, self.code == code else { return }
            if let changed { self.replaceDrawing(with: changed) }
            self.finishLoad()
        }
    }

    private func reset() {
        loadTask?.cancel()
        loadTask = nil
        revalidatesAfterLoad = false
        sourceRefresh.cancel()
        countsNextDraw = false
        rasterTask?.cancel()
        rasterTask = nil
        filterTask?.cancel()
        filterTask = nil
        resizeSettle.cancel()
        document = nil
        loadedDocument = nil
        assignedColors = [:]
        hiddenSeries = []
        interactionView.isHidden = true
        rasterWidth = nil
        naturalSize = nil
        preparationWidth = nil
        reservedHeight = Self.loadingHeight
        imageView.image = nil
        openFullScreenButton?.isHidden = true
        clipFade.isHidden = true
        cardView?.removeFromSuperview()
        cardView = nil
        chartView.isHidden = true
        heightConstraint?.isActive = false
        clearAccessibility()
    }

    private func showStatus(_ text: String) {
        guard let palette else { return }
        chartView.isHidden = false
        chartView.backgroundColor = palette.ui.bgHighlight
        statusLabel.isHidden = false
        statusLabel.textColor = palette.ui.comment
        statusLabel.text = text
        imageView.isHidden = true
        interactionView.isHidden = true
        setHeight(reservedHeight)
    }

    /// The width the block lays out at: its own once it has one.
    private var layoutWidth: CGFloat {
        if bounds.width > 0 { return bounds.width }
        return preparationWidth ?? superview?.bounds.width ?? 0
    }

    /// A chart lays out at the block's width and its own height; the block
    /// clips it at `maxHeight` (`VegaLiteInlinePresentation`), never scales it.
    private static func configuration(_ palette: ThemePalette, width: CGFloat) -> RenderConfiguration {
        DocumentRenderPipeline.mermaidConfiguration(theme: palette.renderTheme, availableWidth: width)
    }

    private func presentation(naturalSize: CGSize, width: CGFloat) -> VegaLiteInlinePresentation {
        VegaLiteInlinePresentation(naturalSize: naturalSize, availableWidth: width, maxHeight: maxHeight)
    }

    /// The fade and Open full screen over a clipped chart's foot.
    private func showClip(_ presentation: VegaLiteInlinePresentation) {
        clipFade.isHidden = !presentation.isClipped
        guard presentation.isClipped else {
            openFullScreenButton?.isHidden = true
            return
        }
        let button = openFullScreenButton ?? makeOpenFullScreenButton()
        button.isHidden = false
        guard let palette else { return }
        let fade: CGFloat = 72
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipFade.frame = CGRect(x: 0, y: presentation.height - fade, width: bounds.width, height: fade)
        clipFade.colors = [palette.ui.bgHighlight.withAlphaComponent(0).cgColor, palette.ui.bgHighlight.cgColor]
        CATransaction.commit()
        chartView.bringSubviewToFront(button)
    }

    /// Open full screen, centred on the chart's foot; a tap and an accessibility
    /// activation both run `openFullScreen`.
    private func makeOpenFullScreenButton() -> UIButton {
        var configuration = UIButton.Configuration.gray()
        configuration.title = String(localized: "Open full screen")
        configuration.image = UIImage(systemName: "arrow.up.left.and.arrow.down.right")
        configuration.imagePadding = 6
        configuration.buttonSize = .small
        configuration.cornerStyle = .capsule
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            _ = self?.openFullScreen()
        })
        button.accessibilityIdentifier = "vegaLite.chart.openFullScreen"
        button.translatesAutoresizingMaskIntoConstraints = false
        chartView.addSubview(button)
        NSLayoutConstraint.activate([
            button.centerXAnchor.constraint(equalTo: chartView.centerXAnchor),
            button.bottomAnchor.constraint(equalTo: chartView.bottomAnchor, constant: -10),
        ])
        openFullScreenButton = button
        return button
    }

    private func show(_ outcome: VegaLiteBlockOutcome) {
        switch outcome {
        case .chart(let document):
            self.document = document
            loadedDocument = document
            adoptColors(of: document)
            if !document.filterSelections(interactionView.selections).isEmpty {
                refilter(interactionView.selections)
            } else {
                renderForCurrentWidth()
            }
        case .fallback(let fallback):
            guard let palette else { return }
            let started = ContinuousClock.now
            chartView.isHidden = true
            heightConstraint?.isActive = false
            let canSendToAgent = reviewCommentSelectionRouter != nil && reviewCommentSourceContext != nil
            install(VegaLiteFallbackCardView(
                fallback: fallback,
                language: source?.syntax == .mermaid ? "mermaid" : "json",
                palette: palette,
                sendToAgent: canSendToAgent ? { [weak self] in self?.sendToAgent(fallback) } : nil
            ))
            noteCard(fallback, drawMs: started.elapsedMs())
        }
    }

    private func install(_ card: VegaLiteFallbackCardView) {
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor),
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        cardView = card
        invalidateHost()
    }

    /// Counts the chart a fresh apply drew (`app.chart_draw`): the renderer, where,
    /// what it drew as loaded (before any selection), and how long.
    private func noteDrawn(drawMs: Int) {
        guard countsNextDraw, let surface, let code, let source, let loaded = loadedDocument ?? document else { return }
        countsNextDraw = false
        ChartDrawTelemetry.record(chart: loaded, spec: code, scope: source.cacheKey, surface: surface, drawMs: drawMs)
    }

    /// Counts the card a fresh apply showed instead (`app.chart_draw`): why, and how
    /// long it took to build.
    private func noteCard(_ fallback: VegaLiteFallback, drawMs: Int) {
        guard countsNextDraw, let surface, let code, let source else { return }
        countsNextDraw = false
        ChartDrawTelemetry.record(
            card: fallback, spec: code, scope: source.cacheKey, syntax: source.syntax, surface: surface, drawMs: drawMs
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let naturalSize, bounds.width > 0 {
            let presentation = presentation(naturalSize: naturalSize, width: bounds.width)
            imageView.frame = presentation.imageFrame
            interactionView.setContentRect(presentation.imageFrame)
            showClip(presentation)
            setHeight(presentation.height)
        }
        guard document != nil, bounds.width > 0 else { return }
        guard let rasterWidth else {
            renderForCurrentWidth()
            return
        }
        guard abs(rasterWidth - bounds.width) > 8 else { return }
        resizeSettle.schedule { [weak self] in self?.renderForCurrentWidth() }
    }

    private func renderForCurrentWidth() {
        guard let loaded = document, let palette else { return }
        let document = drawn(loaded)
        let width = layoutWidth
        guard width > 0 else {
            showStatus(String(localized: "Loading chart…"))
            setNeedsLayout()
            return
        }
        rasterWidth = width
        if imageView.image == nil { showStatus(String(localized: "Drawing chart…")) }
        let config = Self.configuration(palette, width: width)
        let started = ContinuousClock.now
        rasterTask?.cancel()
        rasterTask = Task { [weak self] in
            let raster = await Task.detached(priority: .userInitiated) { Self.raster(document, config: config) }.value
            guard !Task.isCancelled, let self, self.document.map(self.drawn)?.identity == document.identity else { return }
            self.rasterTask = nil
            self.show(raster, of: document, palette: palette)
            // A chart too large to draw at this width showed its card instead.
            if raster != nil { self.noteDrawn(drawMs: started.elapsedMs()) }
        }
    }

    /// Lays out a chart whose data is read before returning, so a static reader
    /// measures the block at its drawn height, and rasters it off the main
    /// thread: a note's reader reaches many charts, and drawing each on the
    /// main thread cost up to 20 ms of scrolling. A raster drawn before is
    /// shown at once. False when the block has no width yet.
    private func drawSynchronously(_ document: VegaLiteChartDocument, palette: ThemePalette) -> Bool {
        let started = ContinuousClock.now
        let width = layoutWidth
        guard width > 0 else { return false }
        self.document = document
        loadedDocument = document
        adoptColors(of: document)
        let shown = drawn(document)
        let config = Self.configuration(palette, width: width)
        if let raster = Self.cachedRaster(shown, config: config) {
            rasterWidth = width
            show(raster, of: shown, palette: palette)
            noteDrawn(drawMs: started.elapsedMs())
            return true
        }
        let size = DocumentRenderPipeline.layoutGraphical(
            renderer: VegaLiteRenderer(part: .still), document: shown.drawing,
            identity: VegaLiteRenderer.stillIdentity(shown.identity), config: config
        ).size
        reservedHeight = presentation(naturalSize: size, width: width).height
        renderForCurrentWidth()
        return true
    }

    /// The still layers' raster when the pipeline holds it, without drawing.
    private static func cachedRaster(_ document: VegaLiteChartDocument, config: RenderConfiguration) -> RasterBox? {
        let renderer = VegaLiteRenderer(part: .still)
        let identity = VegaLiteRenderer.stillIdentity(document.identity)
        guard let image = DocumentRenderPipeline.cachedInlineGraphicalImage(
            renderer: renderer, identity: identity, config: config, scale: rasterScale
        ), let layout = DocumentRenderPipeline.layoutGraphical(
            renderer: renderer, document: document.drawing, identity: identity, config: config
        ).result as? VegaLiteLayout else { return nil }
        return RasterBox(image: image.image, size: image.size, layout: layout)
    }

    /// Every inline chart rasters at this scale, whatever the screen's or an
    /// export page's: an export draws its stills at it (`MarkdownExportPreparation`).
    nonisolated static let rasterScale: CGFloat = 3

    /// The still layers, rastered and cached; the selection layers draw live above.
    nonisolated private static func raster(_ document: VegaLiteChartDocument, config: RenderConfiguration) -> RasterBox? {
        let renderer = VegaLiteRenderer(part: .still)
        let identity = VegaLiteRenderer.stillIdentity(document.identity)
        guard let layout = DocumentRenderPipeline.layoutGraphical(
            renderer: renderer, document: document.drawing, identity: identity, config: config
        ).result as? VegaLiteLayout,
            let image = DocumentRenderPipeline.renderInlineGraphicalImage(
                renderer: renderer, document: document.drawing, identity: identity, config: config, scale: rasterScale
            ) else { return nil }
        return RasterBox(image: image.image, size: image.size, layout: layout)
    }

    private func show(_ raster: RasterBox?, of document: VegaLiteChartDocument, palette: ThemePalette) {
        guard let raster else {
            show(.fallback(VegaLiteFallback(
                title: document.title, failure: .tooLarge("the chart is too large to draw at this size"),
                source: document.source
            )))
            return
        }
        showRaster(raster, palette: palette)
    }

    private struct RasterBox: @unchecked Sendable {
        let image: UIImage
        let size: CGSize
        let layout: VegaLiteLayout
    }

    /// Prepares the chart again for a `filter {param}` selection, then draws
    /// it; the latest selection wins.
    private func refilter(_ selections: VegaLiteSelections) {
        guard let loaded = loadedDocument else { return }
        filterTask?.cancel()
        filterTask = Task { [weak self] in
            let filtered = await Task.detached(priority: .userInitiated) { loaded.refiltered(selections) }.value
            guard !Task.isCancelled, let self, let filtered, self.loadedDocument?.identity == loaded.identity else { return }
            self.filterTask = nil
            self.document = filtered
            self.adoptColors(of: filtered)
            self.renderForCurrentWidth()
        }
    }

    /// Hands a failure back to the agent: the block's own spec, quoted in a review
    /// comment staged for the next message, with the reason the card shows. The chat
    /// stages it in one tap; a surface without an inline composer opens the comment
    /// itself.
    private func sendToAgent(_ fallback: VegaLiteFallback) {
        guard let router = reviewCommentSelectionRouter, let sourceContext = reviewCommentSourceContext else { return }
        let request = ReviewCommentSelectionRequest(selectedText: fallback.source, source: sourceContext)
        guard router.supportsInlineCommentComposer else {
            router.dispatch(request)
            return
        }
        let body = String(localized: "This chart didn't draw: \(fallback.failure.reason). Please fix the spec before sending it again.")
        Task { _ = await router.saveInlineComment(body: body, request: request) }
    }

    private func showRaster(_ raster: RasterBox, palette: ThemePalette) {
        chartView.isHidden = false
        chartView.backgroundColor = palette.ui.bgHighlight
        statusLabel.isHidden = true
        imageView.isHidden = false
        imageView.image = raster.image
        naturalSize = raster.size
        let presentation = presentation(naturalSize: raster.size, width: layoutWidth)
        imageView.frame = presentation.imageFrame
        interactionView.isHidden = false
        interactionView.configure(layout: raster.layout, contentRect: presentation.imageFrame, palette: palette)
        showClip(presentation)
        setHeight(presentation.height)
        isAccessibilityElement = true
        // Scoped by the spec's `name`, so a page of several charts tells them apart.
        accessibilityIdentifier = code.flatMap(VegaLiteSpec.name).map { "vegaLite.chart.open.\($0)" } ?? "vegaLite.chart.open"
        accessibilityLabel = document?.title.map { String(localized: "Chart: \($0)") } ?? String(localized: "Chart")
        accessibilityHint = String(localized: "Opens chart full screen")
        // One element: as an accessibility element the view hides its image and label.
        accessibilityTraits = interactionView.isAdjustable ? [.image, .button, .adjustable] : [.image, .button]
        updateAccessibilityValue()
    }

    /// The readout, or what is selected, as the element's value.
    private func updateAccessibilityValue() {
        accessibilityValue = interactionView.summary
    }

    override func accessibilityIncrement() {
        interactionView.step(by: 1)
    }

    override func accessibilityDecrement() {
        interactionView.step(by: -1)
    }

    private func setHeight(_ height: CGFloat) {
        guard let constraint = heightConstraint else { return }
        let changed = !constraint.isActive || abs(constraint.constant - height) > 0.5
        constraint.constant = height
        constraint.isActive = true
        if changed { invalidateHost() }
    }

    private func invalidateHost() {
        invalidateIntrinsicContentSize()
        superview?.setNeedsLayout()
        ToolTimelineRowPresentationHelpers.forceInvalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    private func clearAccessibility() {
        isAccessibilityElement = false
        accessibilityIdentifier = nil
        accessibilityLabel = nil
        accessibilityHint = nil
        accessibilityValue = nil
        accessibilityTraits = []
    }

    override func accessibilityActivate() -> Bool {
        openFullScreen()
    }

    /// Full screen starts with nothing selected, so it opens the chart as loaded.
    @discardableResult
    private func openFullScreen() -> Bool {
        guard let document = loadedDocument ?? document, imageView.image != nil else { return false }
        ToolTimelineRowPresentationHelpers.presentFullScreenContent(
            .vegaLite(document.coloring(assignedColors)),
            from: self,
            reviewCommentSelectionRouter: reviewCommentSelectionRouter,
            reviewCommentSessionId: reviewCommentSourceContext?.sessionId,
            reviewCommentSourceLabel: reviewCommentSourceContext?.sourceLabel
        )
        return true
    }
}

/// How tall an inline chart stands. A chart lays out at the block's width
/// and its own height, and its text is never scaled to fit a cap: in a note
/// (the reader, an Org file) it stands at that height up to `noteMaxHeight`,
/// about twice a phone's screen; in a chat bubble up to `chatMaxHeight`. A
/// taller chart is clipped at the cap, its
/// foot faded under an Open full screen button: laying it out at the cap
/// instead would squeeze its bands and panels until their labels thin out,
/// which changes what the chart says, while the top of a clipped chart reads
/// as drawn and the whole is one tap away.
struct VegaLiteInlinePresentation: Equatable {
    static let chatMaxHeight: CGFloat = 400
    static let noteMaxHeight: CGFloat = 1_600

    /// The block's height.
    let height: CGFloat
    /// The chart's raster in the block: its natural size (narrowed only to
    /// fit the width), top-aligned, taller than `height` when clipped.
    let imageFrame: CGRect
    let isClipped: Bool

    init(naturalSize: CGSize, availableWidth: CGFloat, maxHeight: CGFloat) {
        let width = max(availableWidth, 1)
        let natural = CGSize(width: max(naturalSize.width, 1), height: max(naturalSize.height, 1))
        let scale = min(1, width / natural.width)
        let size = CGSize(width: natural.width * scale, height: natural.height * scale)
        height = max(1, min(size.height, maxHeight))
        isClipped = size.height > maxHeight + 0.5
        imageFrame = CGRect(origin: CGPoint(x: (width - size.width) / 2, y: 0), size: size)
    }
}

/// The card a block shows instead of a chart: its title, one line on why,
/// its spec, and — when the chat can stage a comment — a way to hand the
/// failure back to the agent that wrote the block. An embedded table or map
/// whose file cannot be shown says the same of its table or map.
@MainActor
final class VegaLiteFallbackCardView: UIView {
    /// What the block would have shown.
    enum Subject { case chart, table, map }

    /// The card's one line on why, as it shows it (an export's report quotes it).
    let reason: String

    init(
        fallback: VegaLiteFallback,
        subject: Subject = .chart,
        language: String = "json",
        palette: ThemePalette,
        sendToAgent: (() -> Void)? = nil
    ) {
        reason = Self.reasonLine(fallback.failure, subject)
        super.init(frame: .zero)
        backgroundColor = palette.ui.bgHighlight
        layer.cornerRadius = 8
        clipsToBounds = true
        accessibilityIdentifier = "vegaLite.card"

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])

        let (heading, symbol) = Self.heading(fallback.failure, subject)
        let headingRow = UIStackView()
        headingRow.spacing = 6
        headingRow.alignment = .firstBaseline
        let icon = UIImageView(image: UIImage.scaledSymbol(symbol, style: .footnote))
        icon.tintColor = palette.ui.comment
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let headingLabel = UILabel()
        headingLabel.font = AppFont.systemFeedback
        headingLabel.textColor = palette.ui.fg
        headingLabel.numberOfLines = 0
        headingLabel.text = [fallback.title, heading].compactMap { $0 }.joined(separator: " · ")
        headingRow.addArrangedSubview(icon)
        headingRow.addArrangedSubview(headingLabel)
        stack.addArrangedSubview(headingRow)

        let reasonLabel = UILabel()
        reasonLabel.font = AppFont.systemSmall
        reasonLabel.textColor = palette.ui.comment
        reasonLabel.numberOfLines = 0
        reasonLabel.text = reason
        reasonLabel.accessibilityIdentifier = "vegaLite.card.reason"
        stack.addArrangedSubview(reasonLabel)

        if let sendToAgent {
            var configuration = UIButton.Configuration.plain()
            configuration.title = String(localized: "Send to agent")
            configuration.image = UIImage(systemName: "arrow.up.message")
            configuration.imagePadding = 6
            configuration.contentInsets = .zero
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = UIFontMetrics(forTextStyle: .footnote)
                    .scaledFont(for: .systemFont(ofSize: 13, weight: .semibold))
                return attributes
            }
            let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in sendToAgent() })
            button.tintColor = palette.ui.syntaxKeyword
            button.contentHorizontalAlignment = .leading
            button.accessibilityIdentifier = "vegaLite.card.sendToAgent"
            button.accessibilityHint = String(localized: "Stages this reason and the chart's spec as a comment for the agent")
            stack.addArrangedSubview(button)
        }

        switch fallback.failure {
        case .tooLarge, .busy: return
        case .invalid, .outside, .unavailable: break
        }
        guard !fallback.source.isEmpty else { return }
        let codeView = NativeCodeBlockView()
        codeView.apply(language: language, code: fallback.source, palette: palette, isOpen: false)
        stack.addArrangedSubview(codeView)
    }

    /// The card a block of a `datasource:` path shows before the document's live data
    /// is loaded: what it would read, and "Load live data", which asks the
    /// document's host (`LiveDocumentHost`) for every source block at once. A
    /// document can name any source the server has enabled, so none is read
    /// until the person asks.
    init(liveDataGate path: String, title: String?, subject: Subject = .chart, palette: ThemePalette) {
        let name = (try? LiveDocumentSourcePath(path))?.name ?? path
        reason = switch subject {
        case .chart: String(localized: "This chart reads \(name) from the server.")
        case .table: String(localized: "This table reads \(name) from the server.")
        case .map: String(localized: "This map reads \(name) from the server.")
        }
        super.init(frame: .zero)
        backgroundColor = palette.ui.bgHighlight
        layer.cornerRadius = 8
        clipsToBounds = true
        accessibilityIdentifier = "liveData.gate"

        let headingLabel = UILabel()
        headingLabel.font = AppFont.systemFeedback
        headingLabel.textColor = palette.ui.fg
        headingLabel.numberOfLines = 0
        headingLabel.text = [title, String(localized: "Live data")].compactMap { $0 }.joined(separator: " · ")
        let reasonLabel = UILabel()
        reasonLabel.font = AppFont.systemSmall
        reasonLabel.textColor = palette.ui.comment
        reasonLabel.numberOfLines = 0
        reasonLabel.text = reason
        var configuration = UIButton.Configuration.plain()
        configuration.title = String(localized: "Load live data")
        configuration.image = UIImage(systemName: "arrow.down.circle")
        configuration.imagePadding = 6
        configuration.contentInsets = .zero
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFontMetrics(forTextStyle: .footnote)
                .scaledFont(for: .systemFont(ofSize: 13, weight: .semibold))
            return attributes
        }
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            self?.enclosingLiveDocumentHost?.loadLiveData()
        })
        button.tintColor = palette.ui.syntaxKeyword
        button.contentHorizontalAlignment = .leading
        button.accessibilityIdentifier = "liveData.gate.load"
        button.accessibilityHint = String(localized: "Reads this document's data sources from the server")

        let stack = UIStackView(arrangedSubviews: [headingLabel, reasonLabel, button])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private static func heading(_ failure: VegaLiteFailure, _ subject: Subject) -> (String, String) {
        switch (failure, subject) {
        case (.outside, _): (String(localized: "Can't draw here"), "chart.bar.xaxis")
        case (.tooLarge, _): (String(localized: "Too large to draw here"), "exclamationmark.triangle")
        case (.invalid, .chart): (String(localized: "Can't draw this chart"), "exclamationmark.triangle")
        case (.invalid, .table): (String(localized: "Can't read this table"), "exclamationmark.triangle")
        case (.invalid, .map): (String(localized: "Can't read this map"), "exclamationmark.triangle")
        case (.unavailable, .chart): (String(localized: "Can't read the chart's data"), "exclamationmark.triangle")
        case (.unavailable, .table): (String(localized: "Can't read the table's file"), "exclamationmark.triangle")
        case (.unavailable, .map): (String(localized: "Can't read the map's file"), "exclamationmark.triangle")
        case (.busy, _): (String(localized: "Not drawn yet"), "hourglass")
        }
    }

    private static func reasonLine(_ failure: VegaLiteFailure, _ subject: Subject) -> String {
        // Reasons name spec keys in backticks for agents; a label shows them plain.
        let reason = failure.reason.replacingOccurrences(of: "`", with: "")
        switch (failure, subject) {
        case (.outside, .chart): return String(localized: "This chart \(reason).")
        case (.outside, .table): return String(localized: "This table \(reason).")
        case (.outside, .map): return String(localized: "This map \(reason).")
        case (.tooLarge, .chart): return String(localized: "The chart's data is over this device's budget: \(reason).")
        case (.tooLarge, .table): return String(localized: "The table's file is over this device's budget: \(reason).")
        case (.tooLarge, .map): return String(localized: "The map's file is over this device's budget: \(reason).")
        // A source's own words may already end their sentence.
        case (.invalid, _), (.unavailable, _), (.busy, _):
            return reason.prefix(1).uppercased() + reason.dropFirst() + (reason.last.map { ".!?".contains($0) } == true ? "" : ".")
        }
    }
}
