import UIKit

/// A ` ```vega-lite ` block in Markdown: a still chart in chat and the
/// reader, full screen on tap.
///
/// While the fence streams it is a code block. Once closed, the block reads
/// its data (`VegaLiteChartLoader`), prepares the chart off the main thread,
/// and rasterizes it through `DocumentRenderPipeline` at the bubble's width,
/// scaled to the same 400 pt inline cap as Mermaid. A block that cannot draw
/// shows its card instead: "Can't draw natively" with its data and spec for a
/// spec outside the subset, "Too large to draw here" for one over a budget.
/// Charts take no Visual Markup comments.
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
    private var cardView: VegaLiteFallbackCardView?
    private var heightConstraint: NSLayoutConstraint?

    private var code: String?
    private var source: VegaLiteChartLoader.Source?
    private var palette: ThemePalette?
    private var document: VegaLiteChartDocument?
    private var loadTask: Task<Void, Never>?
    private var rasterTask: Task<Void, Never>?
    private var rasterWidth: CGFloat?
    private var naturalSize: CGSize?
    private let resizeSettle = MermaidWidthSettle()
    private var reviewCommentSelectionRouter: ReviewCommentSelectionRouter?
    private var reviewCommentSourceContext: ReviewCommentSourceContext?

    /// Height held while the data loads, so the row does not start at zero.
    private static let loadingHeight: CGFloat = 120

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        codeBlockView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(codeBlockView)
        chartView.addSubview(imageView)
        chartView.addSubview(statusLabel)
        chartView.isHidden = true
        addSubview(chartView)
        let height = heightAnchor.constraint(equalToConstant: Self.loadingHeight)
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
        chartView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleTap)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configureReviewCommentSelection(router: ReviewCommentSelectionRouter?, sourceContext: ReviewCommentSourceContext?) {
        reviewCommentSelectionRouter = router
        reviewCommentSourceContext = sourceContext
        codeBlockView.configureReviewCommentSelection(router: router, sourceContext: sourceContext)
    }

    /// The fence is still open: show the spec as it streams.
    func applyAsCode(code: String, palette: ThemePalette, isOpen: Bool) {
        reset()
        self.code = code
        codeBlockView.isHidden = false
        codeBlockView.apply(language: "vega-lite", code: code, palette: palette, isOpen: isOpen)
    }

    /// The fence is closed: draw the chart, or its card.
    func applyAsChart(code: String, source: VegaLiteChartLoader.Source, palette: ThemePalette) {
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
        codeBlockView.isHidden = true
        if let outcome = VegaLiteChartLoader.cached(code: code, source: source) {
            show(outcome)
            return
        }
        showStatus(String(localized: "Loading chart…"))
        loadTask = Task { [weak self] in
            let outcome = await VegaLiteChartLoader.load(code: code, source: source)
            guard !Task.isCancelled, let self, self.code == code else { return }
            self.loadTask = nil
            self.show(outcome)
        }
    }

    private func reset() {
        loadTask?.cancel()
        loadTask = nil
        rasterTask?.cancel()
        rasterTask = nil
        resizeSettle.cancel()
        document = nil
        rasterWidth = nil
        naturalSize = nil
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
        setHeight(Self.loadingHeight)
    }

    private func show(_ outcome: VegaLiteBlockOutcome) {
        switch outcome {
        case .chart(let document):
            self.document = document
            renderForCurrentWidth()
        case .fallback(let fallback):
            guard let palette else { return }
            chartView.isHidden = true
            heightConstraint?.isActive = false
            let canSendToAgent = reviewCommentSelectionRouter != nil && reviewCommentSourceContext != nil
            let card = VegaLiteFallbackCardView(
                fallback: fallback,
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
        guard let document, let palette else { return }
        let width = bounds.width > 0 ? bounds.width : (superview?.bounds.width ?? 0)
        guard width > 0 else {
            showStatus(String(localized: "Loading chart…"))
            setNeedsLayout()
            return
        }
        rasterWidth = width
        if imageView.image == nil { showStatus(String(localized: "Drawing chart…")) }
        let theme = palette.renderTheme
        let config = DocumentRenderPipeline.mermaidConfiguration(
            theme: theme,
            availableWidth: width,
            maxDisplayHeight: MermaidInlinePresentation.maxHeight
        )
        rasterTask?.cancel()
        rasterTask = Task { [weak self] in
            let raster = await Task.detached(priority: .userInitiated) {
                DocumentRenderPipeline.renderInlineGraphicalImage(
                    renderer: VegaLiteRenderer(),
                    document: document.chart,
                    identity: document.identity,
                    config: config,
                    scale: 3
                ).map { RasterBox(image: $0.image, size: $0.size) }
            }.value
            guard !Task.isCancelled, let self, self.document?.identity == document.identity else { return }
            self.rasterTask = nil
            guard let raster else {
                self.show(.fallback(VegaLiteFallback(
                    title: document.chart.title, failure: .tooLarge("the chart is too large to draw at this size"),
                    source: document.source
                )))
                return
            }
            self.showRaster(raster, palette: palette)
        }
    }

    private struct RasterBox: @unchecked Sendable {
        let image: UIImage
        let size: CGSize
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
        let presentation = MermaidInlinePresentation(naturalSize: raster.size, availableWidth: max(bounds.width, 1))
        imageView.frame = presentation.imageFrame
        setHeight(presentation.height)
        isAccessibilityElement = true
        accessibilityIdentifier = "vegaLite.chart.open"
        accessibilityLabel = document?.chart.title.map { String(localized: "Chart: \($0)") } ?? String(localized: "Chart")
        accessibilityHint = String(localized: "Opens chart full screen")
        // One element: as an accessibility element the view hides its image and label.
        accessibilityTraits = [.image, .button]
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
        accessibilityTraits = []
    }

    override func accessibilityActivate() -> Bool {
        openFullScreen()
    }

    @objc private func handleTap() {
        _ = openFullScreen()
    }

    @discardableResult
    private func openFullScreen() -> Bool {
        guard let document, imageView.image != nil else { return false }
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
/// failure back to the agent that wrote the block.
@MainActor
final class VegaLiteFallbackCardView: UIView {
    init(fallback: VegaLiteFallback, palette: ThemePalette, sendToAgent: (() -> Void)? = nil) {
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

        let (heading, symbol) = Self.heading(fallback.failure)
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
        reason.text = Self.reasonLine(fallback.failure)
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

        if case .tooLarge = fallback.failure {
            return
        }
        let codeView = NativeCodeBlockView()
        codeView.apply(language: "json", code: fallback.source, palette: palette, isOpen: false)
        stack.addArrangedSubview(codeView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private static func heading(_ failure: VegaLiteFailure) -> (String, String) {
        switch failure {
        case .outside: (String(localized: "Can't draw natively"), "chart.bar.xaxis")
        case .tooLarge: (String(localized: "Too large to draw here"), "exclamationmark.triangle")
        case .invalid: (String(localized: "Can't draw this chart"), "exclamationmark.triangle")
        case .unavailable: (String(localized: "Can't read the chart's data"), "exclamationmark.triangle")
        }
    }

    private static func reasonLine(_ failure: VegaLiteFailure) -> String {
        // Reasons name spec keys in backticks for agents; a label shows them plain.
        let reason = failure.reason.replacingOccurrences(of: "`", with: "")
        switch failure {
        case .outside: return String(localized: "This chart \(reason).")
        case .tooLarge: return String(localized: "The chart's data is over this device's budget: \(reason).")
        case .invalid, .unavailable: return reason.prefix(1).uppercased() + reason.dropFirst() + "."
        }
    }
}
