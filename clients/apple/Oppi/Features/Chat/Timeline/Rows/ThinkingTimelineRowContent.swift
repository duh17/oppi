import UIKit

enum ThinkingRowHeightPolicy {
    static let defaultMaxBubbleHeight: CGFloat = 200
}

/// Native UIKit thinking row.
///
/// Single-vertical-owner policy:
/// - Inner bubble never owns vertical scrolling.
/// - Timeline collection view remains the only vertical scroll surface.
/// - Streaming overflow auto-follows tail programmatically for deterministic
///   readability while preserving outer follow semantics.
///
/// Long-form/full-screen policy:
/// - No floating expand icon in thinking bubbles.
/// - Context menu exposes "Open Full Screen" and "Copy" when overflowed.
/// - Double-tap or pinch-out opens full screen.
/// - Completed bubbles without a full-screen affordance allow link interaction
///   and selection; overflow and streaming bubbles keep timeline-owned gestures.
struct ThinkingTimelineRowConfiguration: UIContentConfiguration {
    let isDone: Bool
    let previewText: String
    let maxBubbleHeight: CGFloat
    let itemID: String?
    let sourceLabel: String?
    var interactionContext: TimelineInteractionContext? = nil
    var openFullScreen: ((ChatReaderPayload) -> Void)? = nil
    /// The stream is still writing this row (`TimelineReducer.liveRowIDs`). A durable
    /// live tail can rewrite a thinking block that already reports done, so `isDone`
    /// alone cannot decide whether a full-screen reader holds a live trace.
    var isLive: Bool = false
    /// The timeline's live traces, when this row belongs to one. A reader's trace
    /// is fed from the apply's rows by item id; the row's own stream stops the
    /// moment its cell leaves the viewport, which is exactly when a push covers
    /// the chat (`ChatTimelineReaderTraces`).
    weak var traceOwner: ChatTimelineReaderTraces? = nil

    init(
        isDone: Bool,
        previewText: String,
        maxBubbleHeight: CGFloat = ThinkingRowHeightPolicy.defaultMaxBubbleHeight,
        itemID: String? = nil,
        sourceLabel: String? = nil,
        interactionContext: TimelineInteractionContext? = nil
    ) {
        self.isDone = isDone
        self.previewText = previewText
        self.maxBubbleHeight = maxBubbleHeight
        self.itemID = itemID
        self.sourceLabel = sourceLabel
        self.interactionContext = interactionContext
    }

    /// Whether the trace can no longer grow: its block finished and the stream
    /// stopped writing it. Only then may a full-screen reader mount the finished
    /// body instead of a live one; `isDone` on its own is a spinner flag.
    var traceIsComplete: Bool {
        Self.traceIsComplete(isDone: isDone, isLive: isLive)
    }

    /// The rule on its own, for the timeline that feeds a reader's trace
    /// (`ChatTimelineReaderTraces`): one place decides what "finished" means.
    static func traceIsComplete(isDone: Bool, isLive: Bool) -> Bool {
        isDone && !isLive
    }

    var normalizedSourceLabel: String {
        let normalized = sourceLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalized, !normalized.isEmpty {
            return normalized
        }
        return String(localized: "Thinking")
    }

    func makeContentView() -> any UIView & UIContentView {
        ThinkingTimelineRowContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        self
    }
}

final class ThinkingTimelineRowContentView: UIView, UIContentView, TimelineRowInteractionProvider,
    LiveFixedHeightRowContent {
    private static let bubblePadding: CGFloat = 10
    private static let brainIndent: CGFloat = 14 + 6 // icon width + spacing
    /// Fraction of the bubble height where the fade begins (bottom 30%).
    private static let fadeStartFraction: Float = 0.7
    private static let fullScreenOverflowThreshold: CGFloat = 2
    /// Collapsed thinking renders only one bounded window. Full source remains
    /// available to Copy and the virtualized full-screen reader.
    static let renderWindowUTF8ByteLimit = 4_096
    /// A live row lays out only the newest whole paragraphs within this budget.
    /// Paragraphs wrap on their own, so each line of that tail is the same line
    /// the bounded window lays out; the fixed bubble shows only the bottom few.
    /// `updateBubbleHeight` falls back to the bounded window when the tail is
    /// too short to fill the bubble at the current width.
    static let liveTailUTF8ByteBudget = 2_048

    private struct RenderWindow {
        let text: String
        let omittedSource: Bool
    }

    private struct TextMeasurementKey: Equatable {
        let renderSignature: Int
        let width: CGFloat
        let contentSizeCategory: UIContentSizeCategory
    }

    // Header removed — the unified WorkingIndicator in the timeline
    // already shows the Game of Life while the agent is working.
    // Thinking rows now only show the bubble (streaming or done).

    // Bubble
    private let bubbleView = UIView()
    private let brainIcon = UIImageView()
    private let scrollView = UIScrollView()
    private let textLabel = VerticalPanPassthroughTextView()
    private let fadeMask = CAGradientLayer()
    private var bubbleHeightConstraint: NSLayoutConstraint?
    private var textLeadingConstraint: NSLayoutConstraint?
    private var pinchDidTriggerFullScreen = false

    /// True when the text exceeds the bubble cap.
    private(set) var contentIsTruncated = false
    /// Whether the fade mask is currently applied.
    private var fadeApplied = false
    /// Render signature to skip redundant text updates.
    private var renderSignature: Int?
    private var measuredTextHeight: (key: TextMeasurementKey, height: CGFloat)?
    private var liveStreamingFollow = LiveStreamingPresentation.ViewportPolicy(followsTail: true)
    private var needsStreamingTailFollow = false
    private var currentSourceText: String
    private var sourceIsOmitted = false
    /// The live label holds `liveTail(of:)` rather than the bounded window.
    private var rendersLiveTail = false

    #if DEBUG
    private(set) var measurementPassCountForTesting = 0
    #endif

    private var currentConfiguration: ThinkingTimelineRowConfiguration

    // MARK: - TimelineRowInteractionProvider

    var copyableText: String? {
        let text = trimmedDisplayText
        return text.isEmpty ? nil : text
    }

    var interactionFeedbackView: UIView { bubbleView }

    private lazy var bubbleDoubleTapGesture = DoubleTapCopyGesture.makeGesture(
        target: self,
        action: #selector(handleBubbleDoubleTap),
        cancelsTouchesInView: true
    )

    private lazy var bubblePinchGesture: UIPinchGestureRecognizer = {
        let recognizer = UIPinchGestureRecognizer(target: self, action: #selector(handleBubblePinch(_:)))
        recognizer.cancelsTouchesInView = false
        return recognizer
    }()

    init(configuration: ThinkingTimelineRowConfiguration) {
        self.currentConfiguration = configuration
        self.currentSourceText = configuration.previewText.trimmingCharacters(in: .whitespacesAndNewlines)
        super.init(frame: .zero)
        setupViews()
        apply(configuration: configuration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var configuration: UIContentConfiguration {
        get { currentConfiguration }
        set {
            guard let config = newValue as? ThinkingTimelineRowConfiguration else { return }
            apply(configuration: config)
        }
    }

    private var isReviewCommentSelectionEnabled: Bool {
        currentConfiguration.interactionContext?.reviewCommentSelectionContext != nil
    }

    private var currentInteractionSpec: TimelineExpandableTextInteractionSpec {
        TimelineExpandableTextInteractionSpec.build(
            hasReviewCommentContext: isReviewCommentSelectionEnabled,
            supportsFullScreenPreview: canShowFullScreen
        )
    }

    // MARK: - Layout

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        updateBubbleHeight(forWidth: targetSize.width)
        let fitted = super.systemLayoutSizeFitting(
            targetSize,
            withHorizontalFittingPriority: horizontalFittingPriority,
            verticalFittingPriority: verticalFittingPriority
        )
        let w = fitted.width.isFinite && fitted.width > 0 ? fitted.width : max(1, targetSize.width)
        let h = fitted.height.isFinite && fitted.height > 0 ? min(fitted.height, 10_000) : 44
        return CGSize(width: w, height: h)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let textHeight = updateBubbleHeight(forWidth: bounds.width)
        followStreamingTailIfNeeded(textHeight: textHeight)
        syncFadeMaskFrame()
    }

    // MARK: - Setup

    private func setupViews() {
        backgroundColor = .clear

        // --- Bubble ---
        bubbleView.translatesAutoresizingMaskIntoConstraints = false
        bubbleView.layer.cornerRadius = TimelineBubbleStyle.bubbleCornerRadius
        bubbleView.clipsToBounds = true
        bubbleView.addGestureRecognizer(bubbleDoubleTapGesture)
        bubbleView.addGestureRecognizer(bubblePinchGesture)
        bubbleView.addInteraction(UIContextMenuInteraction(delegate: self))

        // Inner scroll view is for layout/content-size bookkeeping only.
        // Keep scrolling disabled so the timeline stays the sole vertical owner.
        // Short completed rows re-enable touches for links without owning pans.
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceVertical = false
        scrollView.isScrollEnabled = false
        scrollView.isUserInteractionEnabled = false

        brainIcon.translatesAutoresizingMaskIntoConstraints = false
        brainIcon.image = UIImage(systemName: "sparkle")
        brainIcon.contentMode = .scaleAspectFit

        textLabel.translatesAutoresizingMaskIntoConstraints = false
        textLabel.font = .preferredFont(forTextStyle: .callout)
        textLabel.isEditable = false
        textLabel.isScrollEnabled = false
        textLabel.isSelectable = false
        textLabel.delegate = self
        textLabel.textContainerInset = .zero
        textLabel.textContainer.lineFragmentPadding = 0
        textLabel.textContainer.lineBreakMode = .byWordWrapping
        textLabel.adjustsFontForContentSizeCategory = true
        textLabel.backgroundColor = .clear

        // Fade mask — applied to bubbleView.layer.mask when done + truncated.
        fadeMask.startPoint = CGPoint(x: 0.5, y: 0)
        fadeMask.endPoint = CGPoint(x: 0.5, y: 1)
        fadeMask.colors = [UIColor.white.cgColor, UIColor.white.cgColor, UIColor.clear.cgColor]
        fadeMask.locations = [0, NSNumber(value: Self.fadeStartFraction), 1]

        // Scroll view fills bubble; brain icon floats on top (done state only).
        bubbleView.addSubview(scrollView)
        scrollView.addSubview(textLabel)
        bubbleView.addSubview(brainIcon)

        // --- Container (bubble is the only child now) ---
        addSubview(bubbleView)

        let bubbleHeight = bubbleView.heightAnchor.constraint(equalToConstant: 0)
        bubbleHeightConstraint = bubbleHeight

        // Text leading offset changes between done (after brain icon) and streaming (flush).
        let textLeading = textLabel.leadingAnchor.constraint(
            equalTo: scrollView.contentLayoutGuide.leadingAnchor,
            constant: Self.bubblePadding + Self.brainIndent
        )
        textLeadingConstraint = textLeading

        NSLayoutConstraint.activate([
            bubbleView.leadingAnchor.constraint(equalTo: leadingAnchor),
            bubbleView.trailingAnchor.constraint(equalTo: trailingAnchor),
            bubbleView.topAnchor.constraint(equalTo: topAnchor),
            bubbleView.bottomAnchor.constraint(equalTo: bottomAnchor),

            brainIcon.leadingAnchor.constraint(equalTo: bubbleView.leadingAnchor, constant: Self.bubblePadding),
            brainIcon.topAnchor.constraint(equalTo: bubbleView.topAnchor, constant: Self.bubblePadding),
            brainIcon.widthAnchor.constraint(equalToConstant: 14),
            brainIcon.heightAnchor.constraint(equalToConstant: 14),

            // Scroll view fills bubble.
            scrollView.leadingAnchor.constraint(equalTo: bubbleView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: bubbleView.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: bubbleView.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bubbleView.bottomAnchor),

            // Content width = frame width (no horizontal scroll).
            scrollView.contentLayoutGuide.widthAnchor.constraint(
                equalTo: scrollView.frameLayoutGuide.widthAnchor
            ),

            // Text label pinned to content layout guide with padding.
            textLeading,
            textLabel.trailingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.trailingAnchor,
                constant: -Self.bubblePadding
            ),
            textLabel.topAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.topAnchor,
                constant: Self.bubblePadding
            ),
            textLabel.bottomAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.bottomAnchor,
                constant: -Self.bubblePadding
            ),

            bubbleHeight,
        ])
    }

    // MARK: - Apply

    private func apply(configuration: ThinkingTimelineRowConfiguration) {
        let wasStreaming = !currentConfiguration.isDone
        let isNowStreaming = !configuration.isDone
        let previousText = currentSourceText
        currentConfiguration = configuration
        currentSourceText = configuration.previewText.trimmingCharacters(in: .whitespacesAndNewlines)

        if isNowStreaming && !wasStreaming {
            scrollView.contentOffset = .zero
        }
        _ = liveStreamingFollow.applyStreamTick(
            isStreaming: isNowStreaming,
            shouldRerender: true,
            wasVisible: wasStreaming,
            previousText: wasStreaming ? previousText : nil,
            currentText: currentSourceText
        )

        let themeID = ThemeRuntimeState.currentThemeID()
        let palette = themeID.palette
        brainIcon.tintColor = palette.ui.purple.withAlphaComponent(0.7)
        let liveTail = configuration.isDone ? nil : Self.liveTail(of: currentSourceText)
        rendersLiveTail = liveTail != nil
        let renderWindow = liveTail.map {
            RenderWindow(
                text: String($0),
                omittedSource: currentSourceText.utf8.count > Self.renderWindowUTF8ByteLimit
            )
        } ?? Self.renderWindow(for: currentSourceText, isDone: configuration.isDone)
        let text = renderWindow.text.trimmingCharacters(in: .whitespacesAndNewlines)
        sourceIsOmitted = renderWindow.omittedSource
        let sourceLabel = configuration.normalizedSourceLabel
        textLabel.accessibilityLabel = currentSourceText.isEmpty ? nil : "\(sourceLabel): \(currentSourceText)"

        let signature = Self.textSignature(
            text: text,
            omittedSource: sourceIsOmitted,
            isDone: configuration.isDone,
            themeID: themeID
        )
        let needsTextUpdate = signature != renderSignature

        if configuration.isDone {
            needsStreamingTailFollow = false
            // Done: show bubble with brain icon + text.
            textLeadingConstraint?.constant = Self.bubblePadding + Self.brainIndent

            if text.isEmpty {
                textLabel.attributedText = nil
                textLabel.accessibilityLabel = nil
                renderSignature = signature
                bubbleView.isHidden = true
                bubbleHeightConstraint?.constant = 0
                removeFadeMask()
                updateReviewCommentSelectionPolicy()
                return
            }

            bubbleView.isHidden = false
            brainIcon.isHidden = false
            bubbleView.backgroundColor = palette.ui.comment.withAlphaComponent(TimelineBubbleStyle.subtleBgAlpha)
            if needsTextUpdate {
                measuredTextHeight = nil
                textLabel.attributedText = makeThinkingAttributedText(
                    text,
                    color: palette.ui.fg.withAlphaComponent(0.94)
                )
                renderSignature = signature
            }

            // Done state starts at top of clipped preview.
            scrollView.contentOffset = .zero
            updateBubbleHeight(forWidth: bounds.width)
        } else {
            // Streaming: just the preview bubble (no header — the unified
            // WorkingIndicator in the timeline already shows the GoL).
            brainIcon.isHidden = true

            // Full-width text (no brain icon indent).
            textLeadingConstraint?.constant = Self.bubblePadding

            if text.isEmpty {
                textLabel.attributedText = nil
                textLabel.accessibilityLabel = nil
                renderSignature = signature
                needsStreamingTailFollow = false
                bubbleView.isHidden = true
                bubbleHeightConstraint?.constant = 0
                removeFadeMask()
            } else {
                bubbleView.isHidden = false
                bubbleView.backgroundColor = palette.ui.comment.withAlphaComponent(TimelineBubbleStyle.streamingBgAlpha)
                if needsTextUpdate {
                    setStreamingText(text, palette: palette, signature: signature)
                }
                let textHeight = updateBubbleHeight(forWidth: bounds.width)
                followStreamingTailIfNeeded(textHeight: textHeight)
            }
        }

        updateReviewCommentSelectionPolicy()
    }

    /// Streaming: plain text — skip expensive markdown parsing.
    /// Full markdown rendering applies once on isDone transition.
    private func setStreamingText(_ text: String, palette: ThemePalette, signature: Int) {
        measuredTextHeight = nil
        textLabel.attributedText = nil
        textLabel.text = text
        textLabel.textColor = palette.ui.comment.withAlphaComponent(0.88)
        textLabel.font = .preferredFont(forTextStyle: .callout)
        renderSignature = signature
        needsStreamingTailFollow = true
    }

    private func updateReviewCommentSelectionPolicy() {
        let interaction = currentInteractionSpec
        textLabel.isSelectable = allowsInlineTextInteraction
        textLabel.dataDetectorTypes = currentConfiguration.isDone ? [.link] : []
        scrollView.isUserInteractionEnabled = allowsInlineTextInteraction
        bubbleDoubleTapGesture.isEnabled = interaction.enablesTapActivation
        bubblePinchGesture.isEnabled = interaction.enablesPinchActivation
    }

    private var allowsInlineTextInteraction: Bool {
        currentConfiguration.isDone && !currentInteractionSpec.supportsFullScreenPreview
    }

    /// Hash the complete bounded window so same-length edits repaint reliably.
    private static func textSignature(
        text: String,
        omittedSource: Bool,
        isDone: Bool,
        themeID: ThemeID
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(text)
        hasher.combine(omittedSource)
        hasher.combine(isDone)
        hasher.combine(themeID)
        return hasher.finalize()
    }

    /// Completed rows show the beginning; live rows show the newest tail. This
    /// mirrors their existing top/tail viewport semantics while bounding every
    /// Markdown parse and TextKit measurement by a fixed amount of source.
    private static func renderWindow(for source: String, isDone: Bool) -> RenderWindow {
        guard !source.isEmpty else {
            return RenderWindow(text: "", omittedSource: false)
        }

        var remainingBytes = renderWindowUTF8ByteLimit

        if isDone {
            var end = source.startIndex
            while end < source.endIndex {
                let next = source.index(after: end)
                let characterBytes = source[end..<next].utf8.count
                guard characterBytes <= remainingBytes else {
                    let text = end == source.startIndex ? "…" : String(source[..<end])
                    return RenderWindow(text: text, omittedSource: true)
                }
                remainingBytes -= characterBytes
                end = next
            }
        } else {
            var start = source.endIndex
            while start > source.startIndex {
                let previous = source.index(before: start)
                let characterBytes = source[previous..<start].utf8.count
                guard characterBytes <= remainingBytes else {
                    let text = start == source.endIndex ? "…" : String(source[start...])
                    return RenderWindow(text: text, omittedSource: true)
                }
                remainingBytes -= characterBytes
                start = previous
            }
        }

        return RenderWindow(text: source, omittedSource: false)
    }

    /// The newest whole paragraphs within `liveTailUTF8ByteBudget`, or nil when
    /// the source fits the budget or no paragraph starts inside it. The tail
    /// starts right after a line feed (always a character boundary) at a
    /// character trimming keeps, so its first paragraph wraps exactly as it does
    /// inside the bounded window, which always contains it.
    private static func liveTail(of source: String) -> Substring? {
        let utf8 = source.utf8
        guard utf8.count > liveTailUTF8ByteBudget else { return nil }
        var searchStart = utf8.index(utf8.endIndex, offsetBy: -liveTailUTF8ByteBudget)
        while let lineFeed = utf8[searchStart...].firstIndex(of: UInt8(ascii: "\n")) {
            let start = utf8.index(after: lineFeed)
            guard start < utf8.endIndex else { return nil }
            if !CharacterSet.whitespacesAndNewlines.contains(source.unicodeScalars[start]) {
                return source[start...]
            }
            searchStart = start
        }
        return nil
    }

    private func makeThinkingAttributedText(_ text: String, color: UIColor) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )

        let rendered: NSMutableAttributedString
        if let markdown = try? AttributedString(markdown: text, options: options) {
            rendered = NSMutableAttributedString(attributedString: NSAttributedString(markdown))
        } else {
            rendered = NSMutableAttributedString(string: text)
        }

        let fullRange = NSRange(location: 0, length: rendered.length)
        guard fullRange.length > 0 else { return rendered }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 1
        paragraph.lineBreakMode = .byWordWrapping

        rendered.addAttribute(.paragraphStyle, value: paragraph, range: fullRange)
        rendered.addAttribute(.foregroundColor, value: color, range: fullRange)

        AttributedStringNormalizer.ensureFont(
            in: rendered,
            fallback: .preferredFont(forTextStyle: .callout)
        )

        return rendered
    }

    // MARK: - Height

    /// While streaming, the bubble is `maxBubbleHeight` at every width and
    /// length (`updateBubbleHeight`); an empty live row hides it instead.
    var liveFixedHeight: CGFloat? {
        guard !currentConfiguration.isDone, !bubbleView.isHidden else { return nil }
        return currentConfiguration.maxBubbleHeight
    }

    /// Sizes the bubble and returns the text height it measured, or nil when
    /// the bubble is hidden or has no width (then nothing is truncated).
    @discardableResult
    private func updateBubbleHeight(forWidth width: CGFloat) -> CGFloat? {
        guard !bubbleView.isHidden, width > 0 else {
            bubbleHeightConstraint?.constant = 0
            contentIsTruncated = false
            removeFadeMask()
            configureScrollBehavior()
            updateReviewCommentSelectionPolicy()
            return nil
        }

        let isDone = currentConfiguration.isDone
        let leadingOffset = isDone ? (Self.bubblePadding + Self.brainIndent) : Self.bubblePadding
        let textWidth = max(1, width - leadingOffset - Self.bubblePadding)
        let maxBubbleHeight = currentConfiguration.maxBubbleHeight
        let displayScale = max(1, traitCollection.displayScale)
        let measuredWidth = (textWidth * displayScale).rounded() / displayScale
        var textHeight = measureText(width: measuredWidth)
        // The bubble shows the text's bottom `maxBubbleHeight - bubblePadding`
        // at most (tail follow scrolls to the bottom inset). One more line keeps
        // whatever the bounded window has above the tail out of view.
        let lineHeight = ceil(textLabel.font?.lineHeight ?? 18)
        if !isDone, rendersLiveTail,
           ceil(textHeight) < maxBubbleHeight + Self.bubblePadding * 2 + lineHeight {
            rendersLiveTail = false
            let themeID = ThemeRuntimeState.currentThemeID()
            let text = Self.renderWindow(for: currentSourceText, isDone: false).text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            setStreamingText(
                text,
                palette: themeID.palette,
                signature: Self.textSignature(
                    text: text,
                    omittedSource: sourceIsOmitted,
                    isDone: false,
                    themeID: themeID
                )
            )
            textHeight = measureText(width: measuredWidth)
        }
        let intrinsic = ceil(textHeight) + Self.bubblePadding * 2

        if !isDone {
            // Streaming: fixed viewport height. Cell height never changes
            // during streaming — only contentOffset moves inside the bubble.
            // Matches the tool row fixed-viewport-during-streaming contract.
            bubbleHeightConstraint?.constant = maxBubbleHeight
            contentIsTruncated = intrinsic > maxBubbleHeight
            removeFadeMask()
        } else if intrinsic <= maxBubbleHeight {
            // Done + fits: natural height. A bounded source still keeps the
            // fade/full-screen affordance even when its rendered window fits.
            contentIsTruncated = false
            bubbleHeightConstraint?.constant = intrinsic
            if sourceIsOmitted {
                applyFadeMask()
            } else {
                removeFadeMask()
            }
        } else {
            // Done + overflow: snap to complete lines + fade mask.
            contentIsTruncated = true
            let lineHeight = ceil(textLabel.font?.lineHeight ?? 18)
            let maxTextHeight = maxBubbleHeight - Self.bubblePadding * 2
            let visibleLines = floor(maxTextHeight / lineHeight)
            let snappedHeight = visibleLines * lineHeight + Self.bubblePadding * 2
            bubbleHeightConstraint?.constant = snappedHeight
            applyFadeMask()
        }

        configureScrollBehavior()
        updateReviewCommentSelectionPolicy()
        return textHeight
    }

    private func measureText(width: CGFloat) -> CGFloat {
        let measurementKey = TextMeasurementKey(
            renderSignature: renderSignature ?? 0,
            width: width,
            contentSizeCategory: traitCollection.preferredContentSizeCategory
        )
        if measuredTextHeight?.key == measurementKey, let cachedHeight = measuredTextHeight?.height {
            return cachedHeight
        }
        // A live row measures its plain text as its tail follow scrolls by,
        // with Core Text, and that follow reuses this height: each tick lays
        // the text out once less. `sizeThatFits` would also throw away the
        // text view's own TextKit 2 layout. Finished rows keep `sizeThatFits`
        // for their Markdown.
        let textHeight = currentConfiguration.isDone
            ? textLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            : ToolTimelineRowUIHelpers.wrappedTextViewContentHeight(textLabel, width: width)
        measuredTextHeight = (measurementKey, textHeight)
        #if DEBUG
        measurementPassCountForTesting += 1
        #endif
        return textHeight
    }

    // MARK: - Scroll Behavior

    /// `textHeight` is what `updateBubbleHeight` just measured for the current
    /// text at `bounds.width`.
    private func followStreamingTailIfNeeded(textHeight: CGFloat?) {
        guard needsStreamingTailFollow, !currentConfiguration.isDone else { return }
        guard bounds.width > 0, scrollView.bounds.height > 0 else { return }
        needsStreamingTailFollow = false
        guard contentIsTruncated, let textHeight,
              liveStreamingFollow.handle(.requestFollowTail) == .followTail else {
            return
        }
        ToolTimelineRowUIHelpers.followTail(
            in: scrollView,
            textView: textLabel,
            measuredContentHeight: textHeight
        )
    }

    private func configureScrollBehavior() {
        // Single-vertical-owner policy: inner thinking bubble never scrolls.
        scrollView.isScrollEnabled = false
        scrollView.isUserInteractionEnabled = allowsInlineTextInteraction
        scrollView.showsVerticalScrollIndicator = false
    }

    #if DEBUG
    /// Whether the tail of the streaming content is visible in the viewport.
    ///
    /// Pure observation — does NOT trigger layout or auto-scroll. Reads
    /// the state that `apply()` left behind. This is critical: if this
    /// property called `layoutIfNeeded()`, it would propagate up the view
    /// hierarchy, trigger `layoutSubviews()` → `performAutoScrollIfNeeded()`,
    /// and mask bugs where `apply()` fails to drive auto-scroll.
    ///
    /// Returns `true` when:
    /// - content is not truncated (everything visible), OR
    /// - the scroll offset is positive (apply drove the scroll toward tail)
    ///
    /// Returns `true` for done state (no streaming to follow).
    var isShowingTailForTesting: Bool { // periphery:ignore
        guard !currentConfiguration.isDone else { return true }
        guard contentIsTruncated, scrollView.bounds.height > 0 else { return true }
        // If content overflows, apply() must have driven the scroll.
        // A positive offset proves auto-scroll happened.
        return scrollView.contentOffset.y > 0
    }

    var liveStreamingFollowsTailForTesting: Bool { // periphery:ignore
        liveStreamingFollow.followsTail
    }
    #endif

    // MARK: - Full Screen

    private var trimmedDisplayText: String {
        currentSourceText
    }

    /// The reader's trace belongs to the timeline, which keeps feeding it while
    /// the row's cell is gone. Without a timeline (a preview or a standalone
    /// row) the reader is static, like a finished trace's.
    private var fullScreenTrace: ReaderTrace<ThinkingSnapshot>? {
        guard let owner = currentConfiguration.traceOwner,
              let itemID = currentConfiguration.itemID else {
            return nil
        }
        return owner.thinkingTrace(
            itemID: itemID,
            text: trimmedDisplayText,
            isDone: currentConfiguration.traceIsComplete
        )
    }

    private var canShowFullScreen: Bool {
        guard !trimmedDisplayText.isEmpty else { return false }
        guard !bubbleView.isHidden else { return false }
        if sourceIsOmitted { return true }

        let viewportHeight = max(0, scrollView.bounds.height - scrollView.adjustedContentInset.top - scrollView.adjustedContentInset.bottom)
        guard viewportHeight > 1 else {
            return contentIsTruncated
        }

        let overflowY = scrollView.contentSize.height - viewportHeight
        return overflowY > Self.fullScreenOverflowThreshold
    }

    @objc private func handleBubbleDoubleTap() {
        showFullScreen()
    }

    @objc private func handleBubblePinch(_ recognizer: UIPinchGestureRecognizer) {
        guard canShowFullScreen else { return }

        switch recognizer.state {
        case .began:
            pinchDidTriggerFullScreen = false

        case .changed:
            guard !pinchDidTriggerFullScreen,
                  recognizer.scale >= 1.10 else {
                return
            }

            pinchDidTriggerFullScreen = true
            showFullScreen()

        case .ended, .cancelled, .failed:
            pinchDidTriggerFullScreen = false

        default:
            break
        }
    }

    func showFullScreen() {
        guard canShowFullScreen else { return }

        let content = FullScreenCodeContent.thinking(
            content: trimmedDisplayText,
            trace: fullScreenTrace
        )
        let reviewCommentSelectionContext = currentConfiguration.interactionContext?
            .reviewCommentSelectionContext?
            .overriding(
                sourceLabel: currentConfiguration.normalizedSourceLabel,
                timelineItemId: currentConfiguration.itemID
            )
        let payload = ChatReaderPayload.document(
            content: content,
            reviewCommentSelectionContext: reviewCommentSelectionContext
        )
        if let openFullScreen = currentConfiguration.openFullScreen {
            openFullScreen(payload)
            return
        }
        ToolTimelineRowPresentationHelpers.presentFullScreenContent(
            content,
            from: self,
            reviewCommentSelectionContext: reviewCommentSelectionContext
        )
    }

    private func copyDisplayText() {
        guard !trimmedDisplayText.isEmpty else { return }
        TimelineCopyFeedback.copy(trimmedDisplayText, feedbackView: bubbleView)
    }

    private func contextMenu() -> UIMenu? {
        guard currentInteractionSpec.supportsFullScreenPreview else { return nil }

        return UIMenu(title: "", children: [
            UIAction(
                title: String(localized: "Open Full Screen"),
                image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")
            ) { [weak self] _ in
                self?.showFullScreen()
            },
            UIAction(
                title: String(localized: "Copy"),
                image: UIImage(systemName: "doc.on.doc")
            ) { [weak self] _ in
                self?.copyDisplayText()
            },
        ])
    }

    #if DEBUG
    // periphery:ignore - used by ThinkingRowContentViewTests via @testable import
    func contextMenuForTesting() -> UIMenu? {
        contextMenu()
    }
    #endif

    // MARK: - Fade Mask

    private func applyFadeMask() {
        guard !fadeApplied else {
            syncFadeMaskFrame()
            return
        }
        fadeApplied = true
        bubbleView.layer.mask = fadeMask
        syncFadeMaskFrame()
    }

    private func removeFadeMask() {
        guard fadeApplied else { return }
        fadeApplied = false
        bubbleView.layer.mask = nil
    }

    private func syncFadeMaskFrame() {
        guard fadeApplied else { return }
        let h = bubbleHeightConstraint?.constant ?? bubbleView.bounds.height
        let w = max(1, bubbleView.bounds.width > 0 ? bubbleView.bounds.width : bounds.width)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = CGRect(x: 0, y: 0, width: w, height: h)
        CATransaction.commit()
    }
}

extension ThinkingTimelineRowContentView: UITextViewDelegate {
    func primaryAction(
        for url: URL,
        from textView: UITextView,
        defaultAction: UIAction
    ) -> UIAction? {
        guard let request = MarkdownLinkInteractionSupport.contextFreeRequest(for: url) else { return defaultAction }
        return MarkdownLinkInteractionSupport.primaryAction(
            for: request,
            from: textView,
            defaultAction: defaultAction
        )
    }

    func textView(
        _ textView: UITextView,
        primaryActionFor textItem: UITextItem,
        defaultAction: UIAction
    ) -> UIAction? {
        guard case let .link(url) = textItem.content else { return defaultAction }
        return primaryAction(for: url, from: textView, defaultAction: defaultAction)
    }

    func textView(
        _ textView: UITextView,
        menuConfigurationFor textItem: UITextItem,
        defaultMenu: UIMenu
    ) -> UITextItem.MenuConfiguration? {
        guard case let .link(url) = textItem.content else {
            return UITextItem.MenuConfiguration(menu: defaultMenu)
        }
        return MarkdownLinkInteractionSupport.menuConfiguration(
            for: MarkdownLinkInteractionSupport.classify(url, workspaceID: nil),
            defaultMenu: defaultMenu,
            textView: textView
        ) { url, sourceView in
            FileSharePresenter.share(url, sourceView: sourceView)
        }
    }

    func textView(
        _ textView: UITextView,
        editMenuForTextIn range: NSRange,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        ReviewCommentSelectionEditMenuSupport.buildMenu(
            textView: textView,
            range: range,
            suggestedActions: suggestedActions,
            router: currentConfiguration.interactionContext?.reviewCommentSelectionContext?.dispatcher,
            sourceContext: currentConfiguration.interactionContext?.sourceContext(
                surface: .thinking,
                sourceLabel: currentConfiguration.normalizedSourceLabel,
                timelineItemId: currentConfiguration.itemID
            )
        )
    }
}

extension ThinkingTimelineRowContentView: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard contextMenu() != nil else { return nil }

        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            self?.contextMenu()
        }
    }
}
