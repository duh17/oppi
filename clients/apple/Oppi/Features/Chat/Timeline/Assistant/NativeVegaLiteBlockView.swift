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
/// the bubble's width, scaled to the same 400 pt inline cap as Mermaid. A
/// static reader draws a chart whose data is already read on the spot, as it
/// draws Mermaid, so it measures the block at its final height. The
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
    /// Selections when no enclosing document shares its own.
    private let ownSelections = VegaLiteSelectionStore()
    private var cardView: VegaLiteFallbackCardView?
    private var heightConstraint: NSLayoutConstraint?

    private var code: String?
    private var source: VegaLiteChartLoader.Source?
    private var palette: ThemePalette?
    private var document: VegaLiteChartDocument?
    private var loadTask: Task<Void, Never>?
    private var rasterTask: Task<Void, Never>?
    private var filterTask: Task<Void, Never>?
    /// The chart as loaded, before any `filter {param}` selection.
    private var loadedDocument: VegaLiteChartDocument?
    /// Series the legend hides. They stay hidden at a new width and across a
    /// `filter {param}` refilter; new content starts with every series.
    private var hiddenSeries: Set<VegaLiteValue> = []
    /// What another block of the document highlights (`VegaLiteLinking`).
    private var highlight: VegaLiteLinkFields?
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
            if let document = self.document, self.drawn(document).identity != before, self.imageView.image != nil {
                self.renderForCurrentWidth()
            }
        }
    }

    /// The chart as drawn: without the series its legend hides, dimmed outside the highlight.
    private func drawn(_ document: VegaLiteChartDocument) -> VegaLiteChartDocument {
        document.hiding(hiddenSeries).highlighting(highlight)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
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
    /// width the owner will lay the block out at; `drawsSynchronously` draws a
    /// chart whose data is cached before returning (a static reader).
    func applyAsChart(
        code: String,
        source: VegaLiteChartLoader.Source,
        palette: ThemePalette,
        availableWidth: CGFloat? = nil,
        drawsSynchronously: Bool = false
    ) {
        let sameBlock = self.code == code && self.source?.resourceAccess.identity == source.resourceAccess.identity
            && self.source?.sourceDirectory == source.sourceDirectory
            && self.source?.namedData == source.namedData
        if sameBlock, self.palette?.uiCache === palette.uiCache, document != nil || cardView != nil || loadTask != nil {
            return
        }
        reset()
        self.code = code
        self.source = source
        self.palette = palette
        preparationWidth = availableWidth.flatMap { $0 > 0 ? $0 : nil }
        codeBlockView.isHidden = true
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
            reservedHeight = MermaidInlinePresentation(naturalSize: frame, availableWidth: width).height
        }
        showStatus(String(localized: "Loading chart…"))
        loadTask = Task { [weak self] in
            let outcome = await VegaLiteChartLoader.load(code: code, source: source)
            guard !Task.isCancelled, let self, self.code == code else { return }
            self.loadTask = nil
            self.show(outcome)
        }
    }

    /// A cached chart's data files may have changed since it was drawn: ask
    /// for each holding the version drawn, and draw again only when one did,
    /// holding the drawn height while it does.
    private func revalidate(code: String, source: VegaLiteChartLoader.Source) {
        loadTask = Task { [weak self] in
            let fresh = await VegaLiteChartLoader.revalidated(code: code, source: source)
            guard !Task.isCancelled, let self, self.code == code else { return }
            self.loadTask = nil
            guard let fresh else { return }
            let width = self.preparationWidth
            let height = self.heightConstraint?.constant ?? Self.loadingHeight
            self.reset()
            self.preparationWidth = width
            self.reservedHeight = height
            self.show(fresh)
        }
    }

    private func reset() {
        loadTask?.cancel()
        loadTask = nil
        rasterTask?.cancel()
        rasterTask = nil
        filterTask?.cancel()
        filterTask = nil
        resizeSettle.cancel()
        document = nil
        loadedDocument = nil
        hiddenSeries = []
        interactionView.isHidden = true
        rasterWidth = nil
        naturalSize = nil
        preparationWidth = nil
        reservedHeight = Self.loadingHeight
        imageView.image = nil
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

    private static func configuration(_ palette: ThemePalette, width: CGFloat) -> RenderConfiguration {
        DocumentRenderPipeline.mermaidConfiguration(
            theme: palette.renderTheme,
            availableWidth: width,
            maxDisplayHeight: MermaidInlinePresentation.maxHeight
        )
    }

    private func show(_ outcome: VegaLiteBlockOutcome) {
        switch outcome {
        case .chart(let document):
            self.document = document
            loadedDocument = document
            if !document.filterSelections(interactionView.selections).isEmpty {
                refilter(interactionView.selections)
            } else {
                renderForCurrentWidth()
            }
        case .fallback(let fallback):
            guard let palette else { return }
            chartView.isHidden = true
            heightConstraint?.isActive = false
            let canSendToAgent = reviewCommentSelectionRouter != nil && reviewCommentSourceContext != nil
            let card = VegaLiteFallbackCardView(
                fallback: fallback,
                language: source?.syntax == .mermaid ? "mermaid" : "json",
                palette: palette,
                sendToAgent: canSendToAgent ? { [weak self] in self?.sendToAgent(fallback) } : nil
            )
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
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let naturalSize, bounds.width > 0 {
            let presentation = MermaidInlinePresentation(naturalSize: naturalSize, availableWidth: bounds.width)
            imageView.frame = presentation.imageFrame
            interactionView.setContentRect(presentation.imageFrame)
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
        rasterTask?.cancel()
        rasterTask = Task { [weak self] in
            let raster = await Task.detached(priority: .userInitiated) { Self.raster(document, config: config) }.value
            guard !Task.isCancelled, let self, self.document.map(self.drawn)?.identity == document.identity else { return }
            self.rasterTask = nil
            self.show(raster, of: document, palette: palette)
        }
    }

    /// Draws a chart whose data is read before returning, as a static reader
    /// draws Mermaid, so the block measures at its drawn height. False when the
    /// block has no width yet.
    private func drawSynchronously(_ document: VegaLiteChartDocument, palette: ThemePalette) -> Bool {
        let width = layoutWidth
        guard width > 0 else { return false }
        self.document = document
        loadedDocument = document
        rasterWidth = width
        let shown = drawn(document)
        show(Self.raster(shown, config: Self.configuration(palette, width: width)), of: shown, palette: palette)
        return true
    }

    /// The still layers, rastered and cached; the selection layers draw live above.
    nonisolated private static func raster(_ document: VegaLiteChartDocument, config: RenderConfiguration) -> RasterBox? {
        let renderer = VegaLiteRenderer(part: .still)
        let identity = VegaLiteRenderer.stillIdentity(document.identity)
        guard let layout = DocumentRenderPipeline.layoutGraphical(
            renderer: renderer, document: document.drawing, identity: identity, config: config
        ).result as? VegaLiteLayout,
            let image = DocumentRenderPipeline.renderInlineGraphicalImage(
                renderer: renderer, document: document.drawing, identity: identity, config: config, scale: 3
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
        let presentation = MermaidInlinePresentation(naturalSize: raster.size, availableWidth: layoutWidth)
        imageView.frame = presentation.imageFrame
        interactionView.isHidden = false
        interactionView.configure(layout: raster.layout, contentRect: presentation.imageFrame, palette: palette)
        setHeight(presentation.height)
        isAccessibilityElement = true
        accessibilityIdentifier = "vegaLite.chart.open"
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
            .vegaLite(document),
            from: self,
            reviewCommentSelectionRouter: reviewCommentSelectionRouter,
            reviewCommentSessionId: reviewCommentSourceContext?.sessionId,
            reviewCommentSourceLabel: reviewCommentSourceContext?.sourceLabel
        )
        return true
    }
}

/// The card a block shows instead of a chart: its title, one line on why,
/// its spec, and — when the chat can stage a comment — a way to hand the
/// failure back to the agent that wrote the block. A ` ```csv src= ` table
/// whose file cannot be shown says the same of its table.
@MainActor
final class VegaLiteFallbackCardView: UIView {
    /// What the block would have shown.
    enum Subject { case chart, table }

    init(
        fallback: VegaLiteFallback,
        subject: Subject = .chart,
        language: String = "json",
        palette: ThemePalette,
        sendToAgent: (() -> Void)? = nil
    ) {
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

        let reason = UILabel()
        reason.font = AppFont.systemSmall
        reason.textColor = palette.ui.comment
        reason.numberOfLines = 0
        reason.text = Self.reasonLine(fallback.failure, subject)
        reason.accessibilityIdentifier = "vegaLite.card.reason"
        stack.addArrangedSubview(reason)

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

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private static func heading(_ failure: VegaLiteFailure, _ subject: Subject) -> (String, String) {
        switch (failure, subject) {
        case (.outside, _): (String(localized: "Can't draw here"), "chart.bar.xaxis")
        case (.tooLarge, _): (String(localized: "Too large to draw here"), "exclamationmark.triangle")
        case (.invalid, .chart): (String(localized: "Can't draw this chart"), "exclamationmark.triangle")
        case (.invalid, .table): (String(localized: "Can't read this table"), "exclamationmark.triangle")
        case (.unavailable, .chart): (String(localized: "Can't read the chart's data"), "exclamationmark.triangle")
        case (.unavailable, .table): (String(localized: "Can't read the table's file"), "exclamationmark.triangle")
        case (.busy, _): (String(localized: "Not drawn yet"), "hourglass")
        }
    }

    private static func reasonLine(_ failure: VegaLiteFailure, _ subject: Subject) -> String {
        // Reasons name spec keys in backticks for agents; a label shows them plain.
        let reason = failure.reason.replacingOccurrences(of: "`", with: "")
        switch (failure, subject) {
        case (.outside, .chart): return String(localized: "This chart \(reason).")
        case (.outside, .table): return String(localized: "This table \(reason).")
        case (.tooLarge, .chart): return String(localized: "The chart's data is over this device's budget: \(reason).")
        case (.tooLarge, .table): return String(localized: "The table's file is over this device's budget: \(reason).")
        case (.invalid, _), (.unavailable, _), (.busy, _): return reason.prefix(1).uppercased() + reason.dropFirst() + "."
        }
    }
}
