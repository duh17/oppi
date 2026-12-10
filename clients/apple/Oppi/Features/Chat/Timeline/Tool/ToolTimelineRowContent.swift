import UIKit

/// Native UIKit tool row.
///
/// Supports both collapsed and expanded presentation for tool rows, so row
/// expansion uses the same native renderer in both states.
struct ToolCurrentFileOpenIntent: Equatable {
    let path: String
}

struct ToolTimelineRowConfiguration: UIContentConfiguration {
    let itemID: String
    let title: String
    let preview: String?
    /// Single discriminated union for expanded content rendering.
    /// Replaces the previous 13 boolean/optional fields, making it
    /// impossible to set conflicting rendering modes.
    var expandedContent: ToolPresentationBuilder.ToolExpandedContent?
    let copyCommandText: String?
    let copyOutputText: String?
    var isInteractive = false
    var glyph: String? = nil
    var inspectionSupplement: String? = nil
    var rawMarkdownText: String? = nil
    var rawMarkdownOutputPrefix: String? = nil
    let languageBadge: String?
    let trailing: String?
    let titleLineBreakMode: NSLineBreakMode
    let toolNamePrefix: String?
    let toolNameColor: UIColor
    let editAdded: Int?
    let editRemoved: Int?
    /// Base64-encoded image data for collapsed inline thumbnail (read tool, image files).
    let collapsedImageBase64: String?
    let collapsedImageMimeType: String?
    let isExpanded: Bool
    let isDone: Bool
    let isError: Bool
    /// Terminal without canonical tool_end/toolResult (old trace or forced stop).
    var isInterrupted: Bool = false
    /// When the tool call started (live sessions only). Used to tick elapsed time while running.
    let startedAt: Date?
    /// Frozen elapsed seconds for completed tool calls. Takes priority over startedAt.
    let elapsedSeconds: Int?
    /// Pre-rendered attributed title from server segments. When set, takes
    /// priority over the plain `title` + `toolNamePrefix` + `toolNameColor` path.
    let segmentAttributedTitle: NSAttributedString?
    /// Pre-rendered attributed trailing from server result segments.
    let segmentAttributedTrailing: NSAttributedString?
    var audioPlayer: AudioPlayerService? = nil
    /// Stored-attachment and session-file media for the hosted media views.
    var sessionMedia: SessionMediaAccess = .unavailable
    /// Route commits for refetching a stored image that failed while reconnecting.
    var sessionContentReconnect: ContentReconnectSignal? = nil
    var reviewCommentSelectionRouter: ReviewCommentSelectionRouter? = nil
    var reviewCommentSessionId: String? = nil
    var resourcePressure: StreamingRenderPolicy.ResourcePressure = .nominal
    /// Width the timeline lays this row out at; nil outside the timeline or
    /// before it has a width. A new cell has no bounds when it is
    /// configured, and Markdown diagrams need the real width before the row
    /// is first sized.
    var rowWidth: CGFloat? = nil
    /// Bound source identity and file providers for this row's Markdown viewport and
    /// its full-screen reader. Tool Markdown hosts file reads only, so inline media
    /// providers stay unset here.
    var resourceAccess: MarkdownResourceAccess = .empty
    /// Document location. Relative links and images resolve against it, independent
    /// of which origin serves the bytes.
    var sourceFilePath: String? = nil
    var currentFileOpenIntent: ToolCurrentFileOpenIntent? = nil
    /// Opens the file the tool changed: `.here` as a tap does, or in a pane
    /// from the row's menu.
    var openCurrentFile: ((PaneOpenPlacement) -> Void)? = nil
    var openFullScreen: ((ChatReaderPayload) -> Void)? = nil
    /// Same owner as a timeline selection tap. Nil when the row cannot expand.
    var onHeaderActivate: (() -> Bool)? = nil
    /// Spoken header summary. Not an identifier.
    var headerAccessibilitySummary: String? = nil
    var toolOutputSidecarSource: ToolOutputSidecarWindowSource? = nil
    /// Copy/share fetches the complete output: the sidecar, or the stored result over a held
    /// preview. Expand must not use this path.
    var fetchCompleteToolOutput: (() async throws -> String?)? = nil
    /// The row shows a preview while its whole text loads: no reader opens on the preview.
    var awaitsCompleteOutput = false
    /// Set while a finished row holds only a preview of its output: the note the row and
    /// reader show. Copy never falls back to the preview, and no reader settles on it.
    var previewOutputNote: String? = nil
    /// Fetches the whole output again after a fetch ended without it; a tap on the row does.
    var retryToolOutputFetch: (() -> Void)? = nil

    /// Done, with the whole output: what a reader may settle on.
    var showsCompleteOutput: Bool { isDone && previewOutputNote == nil }
    /// The timeline's live traces, when this row belongs to one. A running
    /// call's reader is fed from the apply's rows by item id; the row's own
    /// streams stop as soon as its cell leaves the viewport, which is exactly
    /// when a push covers the chat (`ChatTimelineReaderTraces`).
    weak var traceOwner: ChatTimelineReaderTraces? = nil

    func makeContentView() -> any UIView & UIContentView {
        ToolTimelineRowContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> Self {
        self
    }

    func withReviewCommentSelection(router: ReviewCommentSelectionRouter?, sessionId: String?) -> Self {
        var copy = self
        copy.reviewCommentSelectionRouter = router
        copy.reviewCommentSessionId = sessionId
        return copy
    }

    func withAudioPlayer(_ audioPlayer: AudioPlayerService?) -> Self {
        var copy = self
        copy.audioPlayer = audioPlayer
        return copy
    }

    func withSessionMedia(_ media: SessionMediaAccess) -> Self {
        var copy = self
        copy.sessionMedia = media
        return copy
    }

    func withSessionContentReconnect(_ reconnect: ContentReconnectSignal?) -> Self {
        var copy = self
        copy.sessionContentReconnect = reconnect
        return copy
    }

}

/// The expanded body keeps its touches. A single tap there must not reach the
/// collection view, whose row selection collapses the row and steals the first
/// tap of the reader double-tap. Text and scroll views already keep touches;
/// plain views such as the notebook cell's calls would pass them up the
/// responder chain. Gesture recognizers and controls inside still see them.
final class ToolExpandedBodyView: UIView {
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {}
}

final class ToolTimelineRowContentView: UIView, UIContentView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    static var activeInlineFeatureTipIDs: Set<String> = []
#if DEBUG
    static var forcesInlineFeatureTipsForTesting = false
    static var featureEducationTipLayoutInvalidationHookForTesting: (() -> Void)?
#endif
    private static let maxValidHeight: CGFloat = 10_000
    static let minOutputViewportHeight: CGFloat = 56
    static let minDiffViewportHeight: CGFloat = 68
    /// Unified max viewport height for all expanded content types.
    /// Keeps tool row expansion visually consistent regardless of content kind.
    static let maxExpandedViewportHeight: CGFloat = 620
    static let maxOutputViewportHeight: CGFloat = maxExpandedViewportHeight
    static let maxDiffViewportHeight: CGFloat = maxExpandedViewportHeight
    /// Fixed viewport height used during streaming. The cell height stays
    /// constant while content grows inside, eliminating the nested-scroll
    /// invalidation cascade (inner content resize → cell height change →
    /// outer collection layout → contentOffset fight). Double-tap opens
    /// full-screen for the complete content. On completion (isDone), the
    /// viewport resizes once to the natural bucketed height.
    static let streamingViewportHeight: CGFloat = 200
    static let outputViewportCloseSafeAreaReserve: CGFloat = 128
    static let diffViewportCloseSafeAreaReserve: CGFloat = 88
    private static let collapsedImagePreviewHeight: CGFloat = 136

    @MainActor
    enum ExpandedViewportMode {
        case none
        case diff
        case code
        case text
    }

    typealias ViewportMode = ToolRowViewportCalculator.ViewportMode

    enum ContextMenuTarget {
        case command
        case output
        case expanded
        case imagePreview
    }

    private let statusImageView = UIImageView()
    private let toolImageView = UIImageView()
    private let titleLabel = UILabel()
    private let trailingStack = UIStackView()
    private let languageBadgeIconView = UIImageView()
    private let audioPlaybackButton = UIButton(type: .system)
    private let addedLabel = UILabel()
    private let removedLabel = UILabel()
    private let trailingLabel = UILabel()
    private let elapsedLabel = UILabel()
    private let bodyStack = UIStackView()
    private let previewLabel = UILabel()
    let bashToolRowView = BashToolRowView()
    let expandedContainer = ToolExpandedBodyView()
    let expandedScrollView = HorizontalPanPassthroughScrollView()
    private let expandedSurfaceHostView = ToolExpandedSurfaceHostView()
    private var inspectionSupplementView: AssistantMarkdownContentView?
    private let compactHostedSurfaceHostView = ToolExpandedSurfaceHostView()
    private let featureTipPresentationOwnerID = UUID()
    private var featureTipView: FeatureEducationTipBannerView?
    private var featureTipID: String?
    let expandedLabel = UITextView()
    /// Owns the expanded Markdown viewport (live and completed); the row mounts
    /// it through `expandedSurfaceHostView` and forwards layout and scroll events.
    let markdownSurface: ToolExpandedMarkdownSurface
    /// Owns the hosted media and document viewport (read-media, voice message,
    /// CSV/TSV table, GeoJSON/TopoJSON map); mounted through whichever host
    /// view the surface policy selects.
    let hostedSurface: ToolExpandedHostedSurface
    private let imagePreviewContainer = UIView()
    private let imagePreviewImageView = UIImageView()
    private let borderView = UIView()
    private lazy var headerElement = ToolTimelineHeaderElement(accessibilityContainer: borderView)

    private var currentConfiguration: ToolTimelineRowConfiguration
    private var currentInteractionPolicy: ToolTimelineRowInteractionPolicy?
    private lazy var collapsedAudioController = ToolRowAudioController(button: audioPlaybackButton)
    private var bodyStackCollapsedHeightConstraint: NSLayoutConstraint?
    private var expandedViewportHeightConstraint: NSLayoutConstraint?
    private var expandedLabelWidthConstraint: NSLayoutConstraint?
    private var expandedLabelHeightLockConstraint: NSLayoutConstraint?
    private var imagePreviewHeightConstraint: NSLayoutConstraint?
    private var toolLeadingConstraint: NSLayoutConstraint?
    private var toolWidthConstraint: NSLayoutConstraint?
    private var titleLeadingToStatusConstraint: NSLayoutConstraint?
    private var titleLeadingToToolConstraint: NSLayoutConstraint?
    var expandedShouldAutoFollow = true
    var expandedRenderSignature: Int?
    private var expandedUsesViewport = false
    private var activeExpandedViewportPolicy: ToolRowViewportPolicy?
    /// Tracks which base64 image is currently being decoded / displayed.
    private var imagePreviewDecodedKey: String?
    private var imagePreviewDecodeTask: Task<Void, Never>?
    var expandedCodeDeferredHighlightSignature: Int?
    var expandedCodeDeferredHighlightTask: Task<Void, Never>?
    var expandedViewportMode: ExpandedViewportMode = .none
    var expandedRenderedText: String? {
        didSet { expandedWidthEstimateCache.invalidate(); expandedViewportHeightCache.invalidate() }
    }
    private var expandedWidthEstimateCache = ToolTimelineRowWidthEstimateCache()
    private var expandedViewportHeightCache = ToolTimelineRowViewportHeightCache()
    private var expandedPinchDidTriggerFullScreen = false
    nonisolated(unsafe) private var elapsedTimer: Timer?

    private lazy var commandDoubleTapGesture = DoubleTapCopyGesture.makeGesture(
        target: self,
        action: #selector(handleCommandDoubleTap),
        cancelsTouchesInView: true
    )

    private lazy var outputDoubleTapGesture = DoubleTapCopyGesture.makeGesture(
        target: self,
        action: #selector(handleOutputDoubleTap),
        cancelsTouchesInView: true
    )

    private lazy var expandedDoubleTapGesture = DoubleTapCopyGesture.makeGesture(
        target: self,
        action: #selector(handleExpandedDoubleTap),
        cancelsTouchesInView: true
    )

    private lazy var expandedContainerDoubleTapGesture = DoubleTapCopyGesture.makeGesture(
        target: self,
        action: #selector(handleExpandedDoubleTap),
        cancelsTouchesInView: true
    )

    private lazy var expandedPinchGesture: UIPinchGestureRecognizer = {
        let recognizer = UIPinchGestureRecognizer(target: self, action: #selector(handleExpandedPinch(_:)))
        recognizer.cancelsTouchesInView = false
        return recognizer
    }()

    private lazy var commandSingleTapBlocker = makeTapBlocker(requiringFailureOf: commandDoubleTapGesture)
    private lazy var outputSingleTapBlocker = makeTapBlocker(requiringFailureOf: outputDoubleTapGesture)
    private lazy var bashPreviewNoteRetryTap: UITapGestureRecognizer = {
        let recognizer = UITapGestureRecognizer(target: self, action: #selector(handlePreviewRetryTap))
        recognizer.delegate = self
        return recognizer
    }()
    /// A tap on the expanded body retries a failed whole-output fetch; otherwise the
    /// tap passes to the timeline as before (`gestureRecognizerShouldBegin`).
    private lazy var expandedRetryTap: UITapGestureRecognizer = {
        let recognizer = makeTapBlocker(requiringFailureOf: expandedContainerDoubleTapGesture)
        recognizer.addTarget(self, action: #selector(handlePreviewRetryTap))
        recognizer.delegate = self
        return recognizer
    }()

    init(configuration: ToolTimelineRowConfiguration) {
        self.currentConfiguration = configuration
        self.markdownSurface = ToolExpandedMarkdownSurface(viewport: expandedScrollView)
        self.hostedSurface = ToolExpandedHostedSurface(viewport: expandedScrollView)
        super.init(frame: .zero)
        setupViews()
        apply(configuration: configuration)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        elapsedTimer?.invalidate()
        imagePreviewDecodeTask?.cancel()
        expandedCodeDeferredHighlightTask?.cancel()
        if let featureTipID {
            let ownerID = featureTipPresentationOwnerID
            Task { @MainActor in
                Self.activeInlineFeatureTipIDs.remove(featureTipID)
                FeatureEducationTipPresentationCoordinator.shared.release(
                    tipID: featureTipID,
                    ownerID: ownerID
                )
            }
        }
    }

    var configuration: UIContentConfiguration {
        get { currentConfiguration }
        set {
            guard let config = newValue as? ToolTimelineRowConfiguration else { return }
            apply(configuration: config)
        }
    }

    private var reviewCommentSelectionRouter: ReviewCommentSelectionRouter? {
        currentConfiguration.reviewCommentSelectionRouter
    }

    private var reviewCommentSessionId: String? {
        currentConfiguration.reviewCommentSessionId
    }

    private var reviewCommentSelectionContext: ReviewCommentSelectionContext? {
        ReviewCommentSelectionContext(
            router: reviewCommentSelectionRouter,
            sessionId: reviewCommentSessionId,
            sourceLabel: currentConfiguration.title,
            timelineItemId: currentConfiguration.itemID,
            sourceSurfaceOverride: .toolExpandedText
        )
    }

    /// Width of the row body, which Markdown in the row fills: from the
    /// timeline's row width when given (bounds are zero in a new cell and
    /// stale during a resize), else from bounds.
    private var bodyLayoutWidth: CGFloat? {
        let rowWidth = currentConfiguration.rowWidth ?? (bounds.width > 0 ? bounds.width : nil)
        guard let rowWidth else { return nil }
        let width = rowWidth - 2 * ToolTimelineRowLayoutBuilder.bodyHorizontalInset
        return width > 0 ? width : nil
    }

    private var perfSessionId: String? {
        currentConfiguration.reviewCommentSessionId
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        let fitted = super.systemLayoutSizeFitting(
            targetSize,
            withHorizontalFittingPriority: horizontalFittingPriority,
            verticalFittingPriority: verticalFittingPriority
        )
        return Self.sanitizedFittingSize(fitted, fallbackWidth: targetSize.width)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else {
            clearInlineFeatureEducationTip()
            return
        }
        scheduleFeatureEducationTipIfNeeded(
            configuration: currentConfiguration,
            showExpanded: !expandedContainer.isHidden,
            showOutput: !bashToolRowView.outputContainer.isHidden
        )
    }

    override func updateConstraints() {
        hostedSurface.updateWidthPriority()
        markdownSurface.updateCompletedWidthPriority()
        super.updateConstraints()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if ToolTimelineRowDisplayState.updateCollapsedFileTitleForCurrentWidth(
            configuration: currentConfiguration,
            titleLabel: titleLabel,
            availableWidth: collapsedTitleAvailableWidth()
        ) {
            super.layoutSubviews()
        }
        bashToolRowView.updateOutputLabelWidthIfNeeded()
        updateExpandedLabelWidthIfNeeded()
        updateExpandedMarkdownWidthIfNeeded()
        hostedSurface.updateWidthPriority()
        updateViewportHeightsIfNeeded()
        ToolTimelineRowUIHelpers.clampScrollOffsetIfNeeded(bashToolRowView.outputScrollView)
        ToolTimelineRowUIHelpers.clampScrollOffsetIfNeeded(expandedScrollView)
        hostedSurface.pinViewportHorizontalOffset()

        // Deferred follow-tail: settle the inner scroll view's content size,
        // then scroll to the bottom. A plain scrollToBottom() here can lag one
        // update behind because UITextView contentSize has not necessarily
        // caught up to the newly assigned text yet.
        if expandedPendingScrollToBottom {
            let contentView: UIView = hostedSurface.isActive
                ? hostedSurface.container
                : (markdownSurface.followTailTarget ?? expandedLabel)
            expandedPendingScrollToBottom = false
            ToolTimelineRowUIHelpers.followTail(
                in: expandedScrollView,
                contentLabel: contentView
            )
        }
        bashToolRowView.flushDeferredScrollToBottom()
        updateHeaderAccessibilityFrame()
    }

    func resetHeaderAccessibility() {
        headerElement.reset()
        borderView.accessibilityElements = nil
        borderView.accessibilityElementsHidden = false
        accessibilityElementsHidden = false
        accessibilityCustomActions = nil
    }

    private func updateHeaderAccessibilityFrame() {
        headerElement.updateMeasuredFrame(
            borderWidth: borderView.bounds.width,
            titleMaxY: titleLabel.frame.maxY,
            statusMaxY: statusImageView.frame.maxY,
            excludedFrames: headerExcludedFrames()
        )
    }

    private func headerExcludedFrames() -> [CGRect] {
        var frames: [CGRect] = []
        if !audioPlaybackButton.isHidden, audioPlaybackButton.bounds.width > 1 {
            frames.append(
                audioPlaybackButton.convert(audioPlaybackButton.bounds, to: borderView).insetBy(dx: -4, dy: -1)
            )
        }
        guard case .audioMessage = currentConfiguration.expandedContent,
              let audioBody = hostedSurface.contentView,
              !audioBody.isHidden,
              audioBody.bounds.width > 1,
              audioBody.bounds.height > 1 else {
            return frames
        }
        frames.append(audioBody.convert(audioBody.bounds, to: borderView).insetBy(dx: -1, dy: -4))
        return frames
    }

    private func collapsedTitleAvailableWidth() -> CGFloat {
        let containerWidth = max(borderView.bounds.width, bounds.width)
        let titleMinX = titleLabel.frame.minX
        let rightLimit: CGFloat
        if trailingStack.isHidden {
            rightLimit = containerWidth - 14
        } else {
            let fittingWidth = trailingStack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width
            let trailingWidth = max(trailingStack.bounds.width, fittingWidth)
            rightLimit = containerWidth - 8 - trailingWidth - 6
        }
        return max(0, rightLimit - titleMinX)
    }

    private func updateViewportHeightsIfNeeded() {
        let isStreaming = !currentConfiguration.isDone
        let geometry = currentGeometryContext

        if bashToolRowView.outputUsesViewport,
           let outputViewportHeightConstraint = bashToolRowView.outputViewportHeightConstraint {
            let outputPolicy = ToolRowViewportPolicy.bashOutput
            let mode = outputPolicy.viewportCalculatorMode
            if isStreaming {
                outputViewportHeightConstraint.constant = ToolRowViewportCalculator.streamingConstrainedHeight(
                    for: mode, geometry: geometry
                )
            } else {
                outputViewportHeightConstraint.constant = ToolTimelineRowLayoutPerformance.resolveViewportHeight(
                    cache: &bashToolRowView.outputViewportHeightCache,
                    signature: bashToolRowView.outputRenderSignature,
                    widthBucket: Int(bashToolRowView.outputContainer.bounds.width.rounded()),
                    mode: mode,
                    inputBytes: bashToolRowView.outputRenderedText?.utf8.count ?? 0,
                    profile: currentOutputViewportProfile,
                    availableHeight: ToolRowViewportCalculator.availableViewportHeight(for: mode, geometry: geometry),
                    sessionId: perfSessionId
                ) {
                    ToolRowViewportCalculator.preferredViewportHeight(
                        for: self.bashToolRowView.outputLabel,
                        in: self.bashToolRowView.outputContainer,
                        mode: mode,
                        expandedScrollView: self.expandedScrollView,
                        expandedLabelWidthConstraint: self.expandedLabelWidthConstraint,
                        outputScrollView: self.bashToolRowView.outputScrollView,
                        outputUsesUnwrappedLayout: self.bashToolRowView.outputUsesUnwrappedLayout,
                        outputLabelWidthConstraint: self.bashToolRowView.outputLabelWidthConstraint,
                        geometry: geometry
                    )
                }
            }
        }

        if let policy = activeExpandedViewportPolicy,
           !policy.usesExpandedViewport,
           let expandedViewportHeightConstraint {
            expandedViewportHeightConstraint.constant = compactExpandedViewportHeight(for: policy)
            return
        }

        if expandedUsesViewport,
           let expandedViewportHeightConstraint {
            let policy = activeExpandedViewportPolicy ?? fallbackExpandedViewportPolicy()
            updateExpandedViewportHeight(
                expandedViewportHeightConstraint,
                policy: policy,
                isStreaming: isStreaming,
                geometry: geometry
            )
        }
    }

    private func updateExpandedViewportHeight(
        _ constraint: NSLayoutConstraint,
        policy: ToolRowViewportPolicy,
        isStreaming: Bool,
        geometry: ToolRowViewportCalculator.GeometryContext
    ) {
        let setHeight: (CGFloat) -> Void = { [weak self] height in
            constraint.constant = height
            guard let self else { return }
            let policyOwnsMarkdownViewport = self.activeExpandedViewportPolicy?.surface == .markdownViewport
            if self.markdownSurface.recordViewportHeight(
                height,
                policyOwnsViewport: policyOwnsMarkdownViewport
            ) {
                ToolTimelineRowPresentationHelpers.invalidateEnclosingCollectionViewLayout(startingAt: self)
            }
        }

        switch policy.heightBehavior {
        case .voiceReadMedia(let minHeight, let maxHeight):
            setHeight(measuredHostedReadMediaHeight(minHeight: minHeight, maxHeight: maxHeight))

        case .compactMeasured:
            setHeight(compactExpandedViewportHeight(for: policy))

        case .markdownViewport(let maxHeight):
            let mode = policy.viewportCalculatorMode
            if isStreaming {
                setHeight(ToolRowViewportCalculator.streamingConstrainedHeight(
                    for: mode,
                    geometry: geometry
                ))
            } else {
                // Completed markdown is always a capped viewport. Do not first-fit
                // at the 200pt streaming height: that grow is the tap animation
                // and it replays when fitting runs before the row is parented.
                let availableHeight = ToolRowViewportCalculator.availableViewportHeight(
                    for: mode,
                    geometry: geometry
                )
                let targetHeight = window == nil
                    ? maxHeight
                    : min(availableHeight, maxHeight)
                setHeight(max(mode.minHeight, targetHeight))
            }

        case .naturalReadMedia(let minHeight, let maxHeight):
            if isStreaming {
                setHeight(ToolRowViewportCalculator.streamingConstrainedHeight(
                    for: policy.viewportCalculatorMode,
                    geometry: geometry
                ))
            } else {
                setHeight(measuredHostedReadMediaHeight(minHeight: minHeight, maxHeight: maxHeight))
            }

        case .cachedMeasured(let mode):
            if isStreaming {
                setHeight(ToolRowViewportCalculator.streamingConstrainedHeight(
                    for: mode,
                    geometry: geometry
                ))
            } else {
                setHeight(cachedExpandedViewportHeight(mode: mode, geometry: geometry))
            }
        }
    }

    private func measuredHostedReadMediaHeight(minHeight: CGFloat, maxHeight: CGFloat) -> CGFloat {
        let measured = hostedSurface.measuredHeight(width: max(100, expandedContainer.bounds.width))
        return min(maxHeight, max(minHeight, measured))
    }

    private func compactExpandedViewportHeight(for policy: ToolRowViewportPolicy) -> CGFloat {
        guard case .compactMeasured(let minHeight, let maxHeight) = policy.heightBehavior else {
            return 1
        }
        // A new cell is measured before it has bounds. Guessing a phone width
        // there wraps long lines that fit the real row, and the timeline keeps
        // that taller first height: the spare space stretched the header.
        let fallbackWidth = (superview?.bounds.width).flatMap { $0 > 0 ? $0 : nil } ?? 375
        let width = max(1, bodyLayoutWidth ?? fallbackWidth - 48)
        let measured = hostedSurface.measuredHeight(width: width)
        let lowerBounded = max(minHeight, ceil(measured))
        guard let maxHeight else { return lowerBounded }
        return min(maxHeight, lowerBounded)
    }

    private func cachedExpandedViewportHeight(
        mode: ViewportMode,
        geometry: ToolRowViewportCalculator.GeometryContext
    ) -> CGFloat {
        let expandedContentView: UIView = markdownSurface.isLiveLayoutActive
            ? markdownSurface.liveView
            : expandedLabel
        let widthBucket = Int(expandedContainer.bounds.width.rounded())
        let signature = expandedRenderSignature

        return ToolTimelineRowLayoutPerformance.resolveViewportHeight(
            cache: &expandedViewportHeightCache,
            signature: signature,
            widthBucket: widthBucket,
            mode: mode,
            inputBytes: expandedRenderedText?.utf8.count ?? 0,
            profile: currentExpandedViewportProfile,
            availableHeight: ToolRowViewportCalculator.availableViewportHeight(for: mode, geometry: geometry),
            sessionId: perfSessionId
        ) {
            ToolRowViewportCalculator.preferredViewportHeight(
                for: expandedContentView,
                in: self.expandedContainer,
                mode: mode,
                expandedScrollView: self.expandedScrollView,
                expandedLabelWidthConstraint: self.expandedLabelWidthConstraint,
                outputScrollView: self.bashToolRowView.outputScrollView,
                outputUsesUnwrappedLayout: self.bashToolRowView.outputUsesUnwrappedLayout,
                outputLabelWidthConstraint: self.bashToolRowView.outputLabelWidthConstraint,
                geometry: geometry
            )
        }
    }

    private func fallbackExpandedViewportPolicy() -> ToolRowViewportPolicy {
        switch expandedViewportMode {
        case .diff:
            return .diff
        case .code:
            return .code
        case .text, .none:
            return .text
        }
    }

    func updateExpandedLabelWidthIfNeeded() {
        guard let expandedLabelWidthConstraint else { return }

        switch expandedViewportMode {
        case .diff, .code:
            // Horizontal-scroll modes need a hard width to keep lines unwrapped.
            expandedLabelWidthConstraint.priority = .required
            guard let expandedRenderedText else { return }
            expandedLabelWidthConstraint.constant = expandedLabelWidthConstant(for: expandedRenderedText)

        case .text, .none:
            // Wrapped text modes can arrive before frameLayoutGuide has a real
            // width. Keep this at high priority so fitting width can win.
            expandedLabelWidthConstraint.priority = .defaultHigh
            expandedLabelWidthConstraint.constant = -12
        }
    }

    private func expandedLabelWidthConstant(for renderedText: String) -> CGFloat {
        let metricMode: String = switch expandedViewportMode {
        case .code: "expanded.code"
        case .diff: "expanded.diff"
        case .text, .none: "expanded.text"
        }
        return ToolTimelineRowLayoutPerformance.monospaceWidthConstant(
            frameWidth: max(1, expandedScrollView.bounds.width),
            renderedText: renderedText,
            cache: &expandedWidthEstimateCache,
            metricMode: metricMode,
            sessionId: perfSessionId
        )
    }

    private func updateExpandedMarkdownWidthIfNeeded() {
        let policyOwnsMarkdownViewport = activeExpandedViewportPolicy?.surface == .markdownViewport
        if markdownSurface.refreshWidthSignature(policyOwnsViewport: policyOwnsMarkdownViewport) {
            // Request one outer pass for the geometry change only.
            ToolTimelineRowPresentationHelpers.invalidateEnclosingCollectionViewLayout(startingAt: self)
        }
        markdownSurface.updateCompletedWidthPriority()
    }

    func setExpandedVerticalLockEnabled(_ enabled: Bool) {
        expandedLabelHeightLockConstraint?.isActive = enabled
    }

    private var currentOutputViewportProfile: ToolTimelineRowViewportProfile? {
        guard bashToolRowView.outputUsesViewport else { return nil }
        return ToolTimelineRowViewportProfile(kind: .bashOutput, text: bashToolRowView.outputRenderedText)
    }

    private var currentExpandedViewportProfile: ToolTimelineRowViewportProfile? {
        guard expandedUsesViewport else { return nil }

        let kind: ToolTimelineRowViewportKind
        if markdownSurface.isLiveLayoutActive {
            kind = .markdown
        } else if hostedSurface.isActive {
            kind = .readMedia
        } else {
            kind = switch expandedViewportMode {
            case .diff: .diff
            case .code: .code
            case .text, .none: .text
            }
        }

        return ToolTimelineRowViewportProfile(kind: kind, text: expandedRenderedText)
    }

    /// Build the geometry context from the current view hierarchy for viewport calculations.
    private var currentGeometryContext: ToolRowViewportCalculator.GeometryContext {
        let cellWidth = bounds.width > 10
            ? bounds.width
            : (window?.bounds.width ?? 375)
        return ToolRowViewportCalculator.geometryContext(
            for: self,
            cellWidth: cellWidth,
            fallbackHeight: superview?.bounds.height ?? max(bounds.height, 600)
        )
    }

    private static func sanitizedFittingSize(_ size: CGSize, fallbackWidth: CGFloat) -> CGSize {
        let width = size.width.isFinite && size.width > 0 ? size.width : max(1, fallbackWidth)

        let rawHeight: CGFloat
        if size.height.isFinite {
            rawHeight = max(1, size.height)
        } else {
            rawHeight = 44
        }

        let height = min(rawHeight, Self.maxValidHeight)
        return CGSize(width: width, height: height)
    }

    /// The row's media providers, handed to the hosted surface as values.
    private var hostedMediaResources: ToolExpandedHostedSurface.MediaResources {
        ToolExpandedHostedSurface.MediaResources(
            audioPlayer: currentConfiguration.audioPlayer,
            sessionId: perfSessionId,
            media: currentConfiguration.sessionMedia,
            attachmentReconnect: currentConfiguration.sessionContentReconnect
        )
    }

    /// A hosted install changed the mounted content: measure the row again.
    /// The invalidation is coalesced to the end of the runloop tick, so all
    /// synchronous changes from the enclosing apply() settle first.
    private func scheduleHostedRemeasure() {
        setNeedsLayout()
        ToolTimelineRowPresentationHelpers.invalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    /// Hands the strategy's Markdown install intent and this row's configuration
    /// to the Markdown surface, which owns the viewport from there.
    private func installExpandedMarkdownViewport(
        text: String,
        isStreaming: Bool,
        reviewCommentSelectionRouter: ReviewCommentSelectionRouter?,
        reviewCommentSourceContext: ReviewCommentSourceContext?,
        textSelectionEnabled: Bool,
        wasVisible: Bool,
        shouldRerender: Bool
    ) {
        // The Markdown viewport replaces whatever hosted content the row showed.
        hostedSurface.retire()
        let outcome = markdownSurface.apply(ToolExpandedMarkdownSurface.Input(
            itemID: currentConfiguration.itemID,
            text: text,
            isStreaming: isStreaming,
            textSelectionEnabled: textSelectionEnabled,
            reviewCommentSelectionRouter: reviewCommentSelectionRouter,
            reviewCommentSourceContext: reviewCommentSourceContext,
            resourceAccess: currentConfiguration.resourceAccess,
            sourceFilePath: markdownRewriteSourceFilePath,
            resourcePressure: currentConfiguration.resourcePressure,
            viewportWidth: bodyLayoutWidth,
            viewportFollowsTail: expandedShouldAutoFollow,
            wasVisible: wasVisible,
            previousText: expandedRenderedText,
            shouldRerender: shouldRerender
        ))
        if outcome != .completedUnchanged {
            setNeedsLayout()
        }
    }

    private var markdownRewriteSourceFilePath: String? {
        if case .markdown(_, let filePath) = currentConfiguration.expandedContent {
            let trimmed = filePath?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty {
                return trimmed
            }
        }
        let fallback = currentConfiguration.sourceFilePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback?.isEmpty == false ? fallback : nil
    }

    // MARK: - Collapsed Image Preview

    private func applyImagePreview(configuration: ToolTimelineRowConfiguration) {
        // Show only when collapsed and base64 data is available.
        guard !configuration.isExpanded,
              let base64 = configuration.collapsedImageBase64,
              !base64.isEmpty else {
            imagePreviewDecodeTask?.cancel()
            imagePreviewDecodeTask = nil
            imagePreviewDecodedKey = nil
            imagePreviewImageView.image = nil
            imagePreviewContainer.isHidden = true
            return
        }

        imagePreviewContainer.isHidden = false

        // Stable key uses both prefix and suffix to avoid collisions.
        let key = ImageDecodeCache.decodeKey(for: base64, maxPixelSize: 720)
        guard key != imagePreviewDecodedKey else { return }
        imagePreviewDecodedKey = key

        // Keep a stable placeholder height until decode completes.
        imagePreviewHeightConstraint?.constant = Self.collapsedImagePreviewHeight

        // Cancel previous decode task if still running.
        imagePreviewDecodeTask?.cancel()
        imagePreviewImageView.image = nil

        let currentKey = key
        imagePreviewDecodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            let image = ImageDecodeCache.decode(base64: base64, maxPixelSize: 720)
            await MainActor.run { [weak self] in
                guard let self, self.imagePreviewDecodedKey == currentKey else { return }
                self.imagePreviewImageView.image = image
                if let image,
                   image.size.width > 0,
                   image.size.height > 0 {
                    self.layoutIfNeeded()
                    let availableWidth = max(1, self.imagePreviewContainer.bounds.width - 12)
                    let targetHeight = Self.collapsedPreviewHeight(
                        for: image.size,
                        availableWidth: availableWidth,
                        windowHeight: self.window?.bounds.height
                    )
                    self.imagePreviewHeightConstraint?.constant = targetHeight
                    self.setNeedsLayout()
                    ToolTimelineRowPresentationHelpers.invalidateEnclosingCollectionViewLayout(startingAt: self)
                }
            }
        }
    }

    private static func collapsedPreviewHeight(
        for imageSize: CGSize,
        availableWidth: CGFloat,
        windowHeight: CGFloat?
    ) -> CGFloat {
        ImageViewportSizing.fittedHeight(
            forWidth: availableWidth,
            aspectRatio: imageSize.height / imageSize.width,
            screenHeight: windowHeight
        ) + 12
    }

    // MARK: - Expanded Content Helpers

    /// Prepare for label-based expanded content (diff, code, plain text).
    func showExpandedLabel() {
        compactHostedSurfaceHostView.clearActiveSurface()
        compactHostedSurfaceHostView.isHidden = true
        expandedScrollView.isHidden = false
        expandedSurfaceHostView.activateSurfaceView(expandedLabel)
        expandedLabel.isHidden = false
        hostedSurface.retire()
        // The label owns the viewport now; the Markdown surface drops its
        // parsed content and completed reader.
        markdownSurface.retire(.replaced)
    }

    /// Prepare for the expanded Markdown viewport (live while streaming,
    /// immutable reader once done). The surface picks the view and its insets.
    private func showExpandedMarkdownSurface() {
        compactHostedSurfaceHostView.clearActiveSurface()
        compactHostedSurfaceHostView.isHidden = true
        expandedScrollView.isHidden = false
        expandedSurfaceHostView.activateSurfaceView(
            markdownSurface.mountedView,
            contentInsets: markdownSurface.mountInsets
        )
        expandedLabel.attributedText = nil
        expandedLabel.text = nil
        expandedLabel.isHidden = true
        // The Markdown install action already retired the hosted surface; this
        // repeat is defensive and idempotent.
        hostedSurface.retire()
        markdownSurface.didActivate()
        expandedLabelWidthConstraint?.priority = .defaultHigh
        expandedLabelWidthConstraint?.constant = -12
        setExpandedContainerGestureInterceptionEnabled(true)
    }

    /// Prepare for embedded expanded content.
    private func showExpandedHostedView() {
        compactHostedSurfaceHostView.clearActiveSurface()
        compactHostedSurfaceHostView.isHidden = true
        expandedScrollView.isHidden = false
        expandedSurfaceHostView.activateSurfaceView(hostedSurface.container, contentInsets: .zero)
        expandedLabel.attributedText = nil
        expandedLabel.text = nil
        expandedLabel.isHidden = true
        hostedSurface.didActivate()
        markdownSurface.retire(.replaced)
        // Reset the label width constraint from code/diff mode to prevent
        // the hidden label from dominating contentLayoutGuide width.
        expandedLabelWidthConstraint?.priority = .defaultHigh
        expandedLabelWidthConstraint?.constant = -12
        hostedSurface.updateWidthPriority()
    }

    private func showCompactHostedView() {
        expandedSurfaceHostView.clearActiveSurface()
        expandedScrollView.isHidden = true
        compactHostedSurfaceHostView.isHidden = false
        compactHostedSurfaceHostView.activateSurfaceView(hostedSurface.container, contentInsets: .zero)
        expandedLabel.attributedText = nil
        expandedLabel.text = nil
        expandedLabel.isHidden = true
        hostedSurface.didActivate()
        markdownSurface.retire(.replaced)
        expandedLabelWidthConstraint?.priority = .defaultHigh
        expandedLabelWidthConstraint?.constant = -12
    }

    /// Activate the expanded viewport height constraint.
    func showExpandedViewport(policy: ToolRowViewportPolicy? = nil) {
        let policy = policy ?? activeExpandedViewportPolicy ?? fallbackExpandedViewportPolicy()
        expandedViewportHeightConstraint?.priority = policy.constraintPriority
        expandedViewportHeightConstraint?.isActive = true
        expandedUsesViewport = policy.usesExpandedViewport
    }

    /// Reset expanded container to hidden/default state.
    private func hideExpandedContainer(outputColor: UIColor) {
        cancelDeferredCodeHighlight()
        expandedSurfaceHostView.clearActiveSurface()
        compactHostedSurfaceHostView.clearActiveSurface()
        expandedLabel.attributedText = nil
        expandedLabel.text = nil
        expandedLabel.textColor = outputColor
        expandedLabel.textContainer.lineBreakMode = .byCharWrapping
        expandedLabel.isHidden = true
        hostedSurface.retire()
        markdownSurface.retire(.collapsed)
        expandedScrollView.isHidden = false
        compactHostedSurfaceHostView.isHidden = true
        expandedScrollView.alwaysBounceHorizontal = false
        expandedScrollView.showsHorizontalScrollIndicator = false
        expandedScrollView.isScrollEnabled = false
        setExpandedVerticalLockEnabled(false)
        expandedViewportMode = .none
        activeExpandedViewportPolicy = nil
        expandedRenderedText = nil
        expandedRenderSignature = nil
        updateExpandedLabelWidthIfNeeded()
        expandedViewportHeightConstraint?.isActive = false
        expandedUsesViewport = false
        expandedShouldAutoFollow = true
        ToolTimelineRowUIHelpers.resetScrollPosition(expandedScrollView)
    }

    private func setupViews() {
        backgroundColor = .clear

        ToolTimelineRowViewStyler.styleBorderView(borderView)

        addSubview(borderView)

        ToolTimelineRowViewStyler.styleHeader(
            statusImageView: statusImageView,
            toolImageView: toolImageView,
            titleLabel: titleLabel,
            trailingStack: trailingStack,
            languageBadgeIconView: languageBadgeIconView,
            addedLabel: addedLabel,
            removedLabel: removedLabel,
            trailingLabel: trailingLabel,
            elapsedLabel: elapsedLabel
        )
        ToolTimelineRowViewStyler.stylePreviewLabel(previewLabel)
        ToolTimelineRowViewStyler.styleExpanded(
            expandedContainer: expandedContainer,
            expandedScrollView: expandedScrollView,
            expandedLabel: expandedLabel,
            delegate: self
        )

        // Bash views (commandLabel/outputLabel) are styled by BashToolRowView.
        // Set UITextViewDelegate here for selected-text edit-menu integration.
        bashToolRowView.commandLabel.delegate = self
        bashToolRowView.outputLabel.delegate = self
        expandedLabel.delegate = self

        ToolTimelineRowViewStyler.styleImagePreview(
            imagePreviewContainer: imagePreviewContainer,
            imagePreviewImageView: imagePreviewImageView
        )
        imagePreviewContainer.addGestureRecognizer(
            UITapGestureRecognizer(target: self, action: #selector(handleImagePreviewTap))
        )
        imagePreviewContainer.addInteraction(UIContextMenuInteraction(delegate: self))
        imagePreviewContainer.addSubview(imagePreviewImageView)

        bodyStackCollapsedHeightConstraint = ToolTimelineRowViewStyler.styleBodyStack(bodyStack)

        audioPlaybackButton.translatesAutoresizingMaskIntoConstraints = false
        trailingStack.addArrangedSubview(audioPlaybackButton)
        trailingStack.addArrangedSubview(elapsedLabel)
        trailingStack.addArrangedSubview(addedLabel)
        trailingStack.addArrangedSubview(removedLabel)
        trailingStack.addArrangedSubview(trailingLabel)
        trailingStack.addArrangedSubview(languageBadgeIconView)

        // This scroll view is nested inside a self-sizing timeline cell. Automatic
        // safe-area insets can shift the entire media surface and its overlays.
        expandedScrollView.contentInsetAdjustmentBehavior = .never
        expandedContainer.addSubview(expandedScrollView)
        expandedContainer.addSubview(compactHostedSurfaceHostView)

        NSLayoutConstraint.activate(
            ToolTimelineRowLayoutBuilder.makeLanguageBadgeConstraints(
                languageBadgeIconView: languageBadgeIconView
            ) + [
                audioPlaybackButton.widthAnchor.constraint(equalToConstant: 32),
                audioPlaybackButton.heightAnchor.constraint(equalToConstant: 32),
                compactHostedSurfaceHostView.leadingAnchor.constraint(equalTo: expandedContainer.leadingAnchor),
                compactHostedSurfaceHostView.trailingAnchor.constraint(equalTo: expandedContainer.trailingAnchor),
                compactHostedSurfaceHostView.topAnchor.constraint(equalTo: expandedContainer.topAnchor),
                compactHostedSurfaceHostView.bottomAnchor.constraint(equalTo: expandedContainer.bottomAnchor),
            ]
        )

        expandedScrollView.addSubview(expandedSurfaceHostView)
        expandedSurfaceHostView.prepareSurfaceView(expandedLabel)
        markdownSurface.mount(in: expandedSurfaceHostView)
        hostedSurface.mount(in: expandedSurfaceHostView)
        compactHostedSurfaceHostView.isHidden = true
        bodyStack.addArrangedSubview(previewLabel)
        bodyStack.addArrangedSubview(imagePreviewContainer)
        bodyStack.addArrangedSubview(bashToolRowView)
        bodyStack.addArrangedSubview(expandedContainer)

        // Gesture recognizers for the bash containers owned by BashToolRowView.
        let commandContainer = bashToolRowView.commandContainer
        let previewNoteContainer = bashToolRowView.previewNoteContainer
        let outputContainer = bashToolRowView.outputContainer
        commandContainer.isUserInteractionEnabled = true
        previewNoteContainer.isUserInteractionEnabled = true
        outputContainer.isUserInteractionEnabled = true
        expandedContainer.isUserInteractionEnabled = true

        commandContainer.addGestureRecognizer(commandDoubleTapGesture)
        outputContainer.addGestureRecognizer(outputDoubleTapGesture)
        expandedScrollView.addGestureRecognizer(expandedDoubleTapGesture)
        expandedDoubleTapGesture.delegate = self
        // The notebook cell sits outside the scroll view. A permanent
        // require-to-fail would wait on a hidden gesture and never open the
        // reader. The delegate waits only while that scroll view is visible.
        expandedContainerDoubleTapGesture.delegate = self
        expandedContainer.addGestureRecognizer(expandedContainerDoubleTapGesture)
        // The notebook cell is hosted outside the scroll view. The pinch has to
        // live on the container so it reaches that cell and the other rows.
        expandedContainer.addGestureRecognizer(expandedPinchGesture)

        commandContainer.addGestureRecognizer(commandSingleTapBlocker)
        previewNoteContainer.addGestureRecognizer(bashPreviewNoteRetryTap)
        outputContainer.addGestureRecognizer(outputSingleTapBlocker)
        outputSingleTapBlocker.addTarget(self, action: #selector(handlePreviewRetryTap))
        expandedContainer.addGestureRecognizer(expandedRetryTap)

        commandContainer.addInteraction(UIContextMenuInteraction(delegate: self))
        outputContainer.addInteraction(UIContextMenuInteraction(delegate: self))
        expandedContainer.addInteraction(UIContextMenuInteraction(delegate: self))

        borderView.addSubview(statusImageView)
        borderView.addSubview(toolImageView)
        borderView.addSubview(titleLabel)
        borderView.addSubview(trailingStack)
        borderView.addSubview(bodyStack)
        borderView.isAccessibilityElement = false
        bodyStack.isAccessibilityElement = false
        isAccessibilityElement = false

        let layout = ToolTimelineRowLayoutBuilder.makeConstraints(
            containerView: self,
            borderView: borderView,
            statusImageView: statusImageView,
            toolImageView: toolImageView,
            titleLabel: titleLabel,
            trailingStack: trailingStack,
            bodyStack: bodyStack,
            expandedContainer: expandedContainer,
            expandedScrollView: expandedScrollView,
            expandedSurfaceHostView: expandedSurfaceHostView,
            expandedLabel: expandedLabel,
            imagePreviewContainer: imagePreviewContainer,
            imagePreviewImageView: imagePreviewImageView,
            minDiffViewportHeight: Self.minDiffViewportHeight,
            collapsedImagePreviewHeight: Self.collapsedImagePreviewHeight
        )

        toolLeadingConstraint = layout.toolLeading
        toolWidthConstraint = layout.toolWidth
        titleLeadingToStatusConstraint = layout.titleLeadingToStatus
        titleLeadingToToolConstraint = layout.titleLeadingToTool
        expandedLabelWidthConstraint = layout.expandedLabelWidth
        expandedLabelHeightLockConstraint = layout.expandedLabelHeightLock
        imagePreviewHeightConstraint = layout.imagePreviewHeight
        expandedViewportHeightConstraint = layout.expandedViewportHeight

        NSLayoutConstraint.activate(layout.all)
    }

    private func apply(configuration: ToolTimelineRowConfiguration) {
        // 1. Save previous state
        let previousConfiguration = currentConfiguration
        let isExpandingTransition = !previousConfiguration.isExpanded && configuration.isExpanded
        currentConfiguration = configuration
        if let text = configuration.inspectionSupplement, configuration.isExpanded {
            let supplement = inspectionSupplementView ?? AssistantMarkdownContentView()
            inspectionSupplementView = supplement
            if supplement.superview == nil { bodyStack.insertArrangedSubview(supplement, at: 0) }
            supplement.isHidden = false
            supplement.hostLayoutWidth = bodyLayoutWidth
            supplement.apply(configuration: .make(content: text, isStreaming: false,
                themeID: ThemeRuntimeState.currentThemeID(), textSelectionEnabled: true,
                resourceAccess: configuration.resourceAccess, perfSurface: .toolExpanded))
        } else {
            inspectionSupplementView?.removeFromSuperview()
            inspectionSupplementView = nil
        }

        let palette = ThemeRuntimeState.currentPalette()
        ToolTimelineRowViewStyler.applyTheme(
            statusImageView: statusImageView,
            toolImageView: toolImageView,
            titleLabel: titleLabel,
            languageBadgeIconView: languageBadgeIconView,
            addedLabel: addedLabel,
            removedLabel: removedLabel,
            trailingLabel: trailingLabel,
            elapsedLabel: elapsedLabel,
            previewLabel: previewLabel,
            expandedContainer: expandedContainer
        )
        bashToolRowView.applyTheme(palette)

        // 2. Header: title, icon, badge, trailing, preview
        let showPreview = applyHeader(configuration: configuration)

        // Collapsed image thumbnail for read tool image files
        applyImagePreview(configuration: configuration)

        // 3. Build render plan and dispatch expanded content
        let outputColor = configuration.isError ? UIColor.themeRed : UIColor.themeFg
        let renderPlan = ToolRowPlanBuilder.build(configuration: configuration)
        let wasExpandedVisible = !expandedContainer.isHidden
        let wasCommandVisible = !bashToolRowView.commandContainer.isHidden
        let wasOutputVisible = !bashToolRowView.outputContainer.isHidden
        let previousBashPreviewNote = bashToolRowView.previewNoteLabel.text

        expandedNeedsFollowTail = false
        setExpandedContainerGestureInterceptionEnabled(true)
        currentInteractionPolicy = renderPlan.interactionPolicy

        var showExpanded = false
        var showCommand = false
        var showOutput = false
        var activeExpandedContent: ToolPresentationBuilder.ToolExpandedContent?

        if configuration.isExpanded, let expandedContent = configuration.expandedContent {
            activeExpandedContent = expandedContent

            if case .bash(let command, let output, let unwrapped) = expandedContent {
                cancelDeferredCodeHighlight()
                hideExpandedContainer(outputColor: outputColor)
                // Follow, signature and a withheld live paint belong to one
                // call. A reused cell must not carry them onto another call.
                if previousConfiguration.itemID != configuration.itemID {
                    bashToolRowView.resetOutputState(outputColor: outputColor)
                }

                let input = BashRenderInput(
                    command: command,
                    output: output,
                    unwrapped: unwrapped,
                    isError: configuration.isError,
                    isStreaming: !configuration.isDone,
                    sessionId: perfSessionId,
                    resourcePressure: configuration.resourcePressure,
                    previewNote: configuration.previewOutputNote
                )
                let result = bashToolRowView.apply(
                    input: input,
                    outputColor: outputColor,
                    wasOutputVisible: wasOutputVisible
                )

                if result.showOutput {
                    bashToolRowView.setOutputVerticalLockEnabled(bashToolRowView.outputUsesUnwrappedLayout)
                    bashToolRowView.updateOutputLabelWidthIfNeeded()
                } else {
                    bashToolRowView.setOutputVerticalLockEnabled(false)
                }

                showCommand = result.showCommand
                showOutput = result.showOutput
            } else if shouldRenderExpandedContent(expandedContent) {
                let output = makeExpandedRenderOutput(
                    expandedContent: expandedContent,
                    configuration: configuration,
                    renderPlan: renderPlan,
                    outputColor: outputColor,
                    wasExpandedVisible: wasExpandedVisible
                )
                applyExpandedRenderOutput(output)
                showExpanded = true
            } else {
                hideExpandedContainer(outputColor: outputColor)
            }
        }

        // 4. Container visibility
        applyContainerVisibility(
            showExpanded: showExpanded,
            showCommand: showCommand,
            showOutput: showOutput,
            wasExpandedVisible: wasExpandedVisible,
            wasCommandVisible: wasCommandVisible,
            wasOutputVisible: wasOutputVisible,
            bashPreviewNoteChanged: previousBashPreviewNote != bashToolRowView.previewNoteLabel.text,
            outputColor: outputColor
        )

        // 5. Interactions, review comments, viewport updates, follow-tail
        applyInteractionsAndScrolling(
            plan: renderPlan,
            showCommand: showCommand,
            showOutput: showOutput,
            showExpanded: showExpanded,
            showPreview: showPreview,
            expandedContent: activeExpandedContent,
            configuration: configuration,
            isExpandingTransition: isExpandingTransition
        )

        let currentFileActions: [UIAccessibilityCustomAction]? = currentFileActivationAvailable
            ? [UIAccessibilityCustomAction(
                name: String(localized: "Open Current File"),
                target: self,
                selector: #selector(handleCurrentFileAccessibilityAction)
            )]
            : nil
        accessibilityCustomActions = currentFileActions
        headerElement.apply(
            configuration: configuration,
            onActivate: configuration.onHeaderActivate,
            customActions: currentFileActions
        )
        headerElement.paneActions = currentFileActivationAvailable ? { [weak self] in
            guard let self else { return [] }
            return PaneOpenMenu.accessibilityActions(near: self, includesOpenHere: false, open: self.openCurrentFile)
        } : nil
        updateAccessibilityChildren()

        // 6. Status appearance
        ToolTimelineRowDisplayState.applyStatusAppearance(
            isDone: configuration.isDone,
            isError: configuration.isError,
            isInterrupted: configuration.isInterrupted,
            statusImageView: statusImageView,
            borderView: borderView
        )

        // 7. Elapsed timer
        updateElapsedTimer(configuration: configuration)

        // 8. Contextual education for hidden row gestures.
        scheduleFeatureEducationTipIfNeeded(
            configuration: configuration,
            showExpanded: showExpanded,
            showOutput: showOutput
        )
    }

    // MARK: - apply() decomposition

    /// Apply header elements: title, tool icon, language badge, trailing labels, preview.
    /// Returns whether the preview label is visible.
    private func applyHeader(configuration: ToolTimelineRowConfiguration) -> Bool {
        ToolTimelineRowDisplayState.applyTitle(
            configuration: configuration,
            titleLabel: titleLabel
        )
        applyToolIcon(
            toolNamePrefix: configuration.glyph,
            toolNameColor: configuration.toolNameColor
        )

        ToolTimelineRowDisplayState.applyLanguageBadge(
            badge: configuration.languageBadge,
            languageBadgeIconView: languageBadgeIconView
        )

        ToolTimelineRowDisplayState.applyTrailing(
            configuration: configuration,
            addedLabel: addedLabel,
            removedLabel: removedLabel,
            trailingLabel: trailingLabel
        )
        ToolTimelineRowDisplayState.applyElapsed(
            startedAt: configuration.startedAt,
            elapsedSeconds: configuration.elapsedSeconds,
            isDone: configuration.isDone,
            elapsedLabel: elapsedLabel
        )
        collapsedAudioController.apply(configuration: configuration)
        ToolTimelineRowDisplayState.updateTrailingVisibility(
            trailingStack: trailingStack,
            languageBadgeIconView: languageBadgeIconView,
            addedLabel: addedLabel,
            removedLabel: removedLabel,
            trailingLabel: trailingLabel,
            elapsedLabel: elapsedLabel
        )
        if !audioPlaybackButton.isHidden {
            trailingStack.isHidden = false
        }

        if ToolTimelineRowDisplayState.updateCollapsedFileTitleForCurrentWidth(
            configuration: configuration,
            titleLabel: titleLabel,
            availableWidth: collapsedTitleAvailableWidth()
        ) {
            setNeedsLayout()
        }

        return ToolTimelineRowDisplayState.applyPreview(
            configuration: configuration,
            previewLabel: previewLabel
        )
    }

    private func scheduleFeatureEducationTipIfNeeded(
        configuration: ToolTimelineRowConfiguration,
        showExpanded: Bool,
        showOutput: Bool
    ) {
        if shouldShowToolDetailsTip(configuration: configuration) {
            showInlineFeatureEducationTip(
                FeatureEducationTips.openToolDetails,
                before: previewLabel
            )
            return
        }

        if shouldShowToolOutputShortcutsTip(
            configuration: configuration,
            showExpanded: showExpanded,
            showOutput: showOutput
        ) {
            showInlineFeatureEducationTip(
                FeatureEducationTips.toolOutputShortcuts,
                before: showExpanded ? expandedContainer : bashToolRowView
            )
            return
        }

        clearInlineFeatureEducationTip()
    }

    private func showInlineFeatureEducationTip(
        _ descriptor: FeatureEducationTipDescriptor,
        before arrangedView: UIView
    ) {
        let presenter = FeatureEducationTipPresenter.live
#if DEBUG
        let force = Self.forcesInlineFeatureTipsForTesting
            || ProcessInfo.processInfo.arguments.contains("--show-feature-tips-for-testing")
        let shouldDisplay = presenter.shouldDisplay(descriptor) || force
#else
        let force = false
        let shouldDisplay = presenter.shouldDisplay(descriptor)
#endif
        guard shouldDisplay else {
            if featureTipID == descriptor.id { clearInlineFeatureEducationTip() }
            return
        }
        if featureTipID == descriptor.id, featureTipView?.superview === bodyStack { return }
        guard !Self.activeInlineFeatureTipIDs.contains(descriptor.id) else { return }
        guard FeatureEducationTipPresentationCoordinator.shared.claim(
            tipID: descriptor.id,
            ownerID: featureTipPresentationOwnerID,
            force: force
        ) else { return }

        clearInlineFeatureEducationTip()

        let tipView = FeatureEducationTipBannerView()
        tipView.configure(descriptor: descriptor) { [weak self] in
            presenter.invalidate(descriptor, reason: .closed)
            self?.clearInlineFeatureEducationTip()
        }
        tipView.translatesAutoresizingMaskIntoConstraints = false
        featureTipView = tipView
        featureTipID = descriptor.id
        Self.activeInlineFeatureTipIDs.insert(descriptor.id)

        let index = bodyStack.arrangedSubviews.firstIndex(of: arrangedView) ?? 0
        bodyStack.insertArrangedSubview(tipView, at: index)
        invalidateLayoutForFeatureEducationTipSizeChange()
    }

    func dismissFeatureEducationTipForAction() {
        clearInlineFeatureEducationTip()
    }

    private func clearInlineFeatureEducationTip() {
        guard let featureTipView else { return }
        bodyStack.removeArrangedSubview(featureTipView)
        featureTipView.removeFromSuperview()
        if let featureTipID {
            Self.activeInlineFeatureTipIDs.remove(featureTipID)
            FeatureEducationTipPresentationCoordinator.shared.release(
                tipID: featureTipID,
                ownerID: featureTipPresentationOwnerID
            )
        }
        self.featureTipView = nil
        featureTipID = nil
        invalidateLayoutForFeatureEducationTipSizeChange()
    }

    private func updateAccessibilityChildren() {
        let hasBody = featureTipView != nil
            || !previewLabel.isHidden
            || !imagePreviewContainer.isHidden
            || !expandedContainer.isHidden
            || !bashToolRowView.isHidden
            || inspectionSupplementView?.isHidden == false
        if hasBody {
            bodyStackCollapsedHeightConstraint?.isActive = false
            bodyStack.isHidden = false
        }
        borderView.isAccessibilityElement = false
        bodyStack.isAccessibilityElement = false
        expandedContainer.isAccessibilityElement = false
        bashToolRowView.isAccessibilityElement = false
        if case .audioMessage = currentConfiguration.expandedContent {
            hostedSurface.contentView?.isAccessibilityElement = false
        }
        var elements: [Any] = [headerElement]
        if !audioPlaybackButton.isHidden {
            elements.append(audioPlaybackButton)
        }
        if hasBody || !bodyStack.isHidden {
            elements.append(bodyStack)
        }
        borderView.accessibilityElements = elements
        updateHeaderAccessibilityFrame()
    }

    private func invalidateLayoutForFeatureEducationTipSizeChange() {
        updateAccessibilityChildren()
#if DEBUG
        Self.featureEducationTipLayoutInvalidationHookForTesting?()
#endif
        setNeedsLayout()
        ToolTimelineRowPresentationHelpers.invalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    private func shouldShowToolDetailsTip(configuration: ToolTimelineRowConfiguration) -> Bool {
        guard configuration.isDone, !configuration.isExpanded else { return false }
        return !configuration.isInteractive
    }

    private func shouldShowToolOutputShortcutsTip(
        configuration: ToolTimelineRowConfiguration,
        showExpanded: Bool,
        showOutput: Bool
    ) -> Bool {
        guard configuration.isExpanded, showExpanded || showOutput else { return false }
        return canActivateExpandedContent || outputCopyText != nil
    }

    private func shouldRenderExpandedContent(_ content: ToolPresentationBuilder.ToolExpandedContent) -> Bool {
        switch content {
        case .audioMessage(let text, let attachmentId, _, _, _):
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachmentId.isEmpty
        case .bash, .diff, .code, .markdown, .document, .notebook, .readMedia, .status, .text:
            return true
        }
    }

    /// Show/hide containers based on which content is active.
    private func applyContainerVisibility(
        showExpanded: Bool,
        showCommand: Bool,
        showOutput: Bool,
        wasExpandedVisible: Bool,
        wasCommandVisible: Bool,
        wasOutputVisible: Bool,
        bashPreviewNoteChanged: Bool,
        outputColor: UIColor
    ) {
        if !showExpanded {
            hideExpandedContainer(outputColor: outputColor)
        }
        expandedContainer.isHidden = !showExpanded

        if !showCommand {
            bashToolRowView.resetCommandState()
        }
        bashToolRowView.commandContainer.isHidden = !showCommand

        if !showOutput {
            bashToolRowView.resetOutputState(outputColor: outputColor)
            bashToolRowView.updateOutputLabelWidthIfNeeded()
            bashToolRowView.outputScrollView.isScrollEnabled = false
            bashToolRowView.setOutputVerticalLockEnabled(false)
        }
        bashToolRowView.isHidden = !showCommand && !showOutput
        bashToolRowView.outputContainer.isHidden = !showOutput

        let containerVisibilityChanged = wasExpandedVisible != showExpanded
            || wasCommandVisible != showCommand
            || wasOutputVisible != showOutput
            || bashPreviewNoteChanged
        if containerVisibilityChanged {
            ToolTimelineRowPresentationHelpers.invalidateEnclosingCollectionViewLayout(startingAt: self)
        }
    }

    /// Apply interaction policy, review comment selection, viewport heights, and follow-tail.
    private func applyInteractionsAndScrolling(
        plan: ToolRowRenderPlan,
        showCommand: Bool,
        showOutput: Bool,
        showExpanded: Bool,
        showPreview: Bool,
        expandedContent: ToolPresentationBuilder.ToolExpandedContent?,
        configuration: ToolTimelineRowConfiguration,
        isExpandingTransition: Bool
    ) {
        if let policy = currentInteractionPolicy,
           showExpanded || showOutput {
            applyInteractionPolicy(
                policy,
                spec: plan.interactionSpec,
                showOutputContainer: showOutput
            )
        } else {
            setExpandedContainerGestureInterceptionEnabled(true)
            expandedScrollView.isScrollEnabled = false
            bashToolRowView.outputScrollView.isScrollEnabled = false
        }

        updateReviewCommentSelectionIntegration(
            plan: plan,
            showCommandContainer: showCommand,
            showExpandedContainer: showExpanded,
            expandedContent: expandedContent
        )

        let showImagePreview = !imagePreviewContainer.isHidden
        let showBody = showPreview || showImagePreview || showExpanded || showCommand || showOutput
            || inspectionSupplementView?.isHidden == false
        bodyStackCollapsedHeightConstraint?.isActive = !showBody
        bodyStack.isHidden = !showBody
        updateViewportHeightsIfNeeded()

        flushPendingFollowTail()
    }

    // MARK: - Elapsed Timer

    private func updateElapsedTimer(configuration: ToolTimelineRowConfiguration) {
        let needsTimer = configuration.startedAt != nil && !configuration.isDone

        if needsTimer, let startedAt = configuration.startedAt {
            // Timer already running — just update the label (apply already called applyElapsed)
            if elapsedTimer != nil { return }

            // Start a 1s timer to tick the elapsed label while the tool runs.
            // Captures startedAt by value — stable for the lifetime of this tool call.
            // Timer fires on main RunLoop; [weak self] ensures no work after dealloc.
            elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    ToolTimelineRowDisplayState.applyElapsed(
                        startedAt: startedAt,
                        elapsedSeconds: nil,
                        isDone: false,
                        elapsedLabel: self.elapsedLabel
                    )
                }
            }
        } else {
            elapsedTimer?.invalidate()
            elapsedTimer = nil
        }
    }

    // MARK: - Expanded render dispatch + apply

    private func makeExpandedRenderOutput(
        expandedContent: ToolPresentationBuilder.ToolExpandedContent,
        configuration: ToolTimelineRowConfiguration,
        renderPlan: ToolRowRenderPlan,
        outputColor: UIColor,
        wasExpandedVisible: Bool
    ) -> ExpandedRenderOutput {
        let isStreaming = !configuration.isDone
        let viewportPolicy = ToolRowViewportPolicy.forExpandedContent(
            expandedContent,
            toolNamePrefix: configuration.toolNamePrefix
        )

        switch expandedContent {
        case .bash:
            // Bash is handled inline in apply() — should never reach here.
            fatalError("Bash mode must not route through makeExpandedRenderOutput")

        case .diff(let lines, let path):
            return ToolRowDiffRenderStrategy.render(
                lines: lines,
                path: path,
                isStreaming: isStreaming,
                expandedLabel: expandedLabel,
                expandedScrollView: expandedScrollView,
                previousSignature: expandedRenderSignature,
                previousRenderedText: expandedRenderedText,
                previousAutoFollow: expandedShouldAutoFollow,
                isCurrentModeDiff: expandedViewportMode == .diff,
                wasExpandedVisible: wasExpandedVisible,
                sessionId: perfSessionId,
                viewportPolicy: viewportPolicy
            )

        case .code(let text, let language, let startLine, _):
            return ToolRowCodeRenderStrategy.render(
                text: text,
                language: language,
                startLine: startLine,
                isStreaming: isStreaming,
                expandedLabel: expandedLabel,
                expandedScrollView: expandedScrollView,
                previousSignature: expandedRenderSignature,
                previousRenderedText: expandedRenderedText,
                previousAutoFollow: expandedShouldAutoFollow,
                isCurrentModeCode: expandedViewportMode == .code,
                wasExpandedVisible: wasExpandedVisible,
                sessionId: perfSessionId,
                viewportPolicy: viewportPolicy,
                resourcePressure: configuration.resourcePressure
            )

        case .markdown(let text, _):
            let markdownSelectionEnabled = renderPlan.interactionSpec.markdownSelectionEnabled
            let reviewCommentSourceContext = reviewCommentSessionId.flatMap { sessionId in
                ToolTimelineRowReviewCommentSelectionSupport.sourceContext(
                    surface: .expandedMarkdown,
                    expandedContent: .markdown(text: text),
                    sessionId: sessionId,
                    sourceLabel: configuration.title,
                    timelineItemId: configuration.itemID,
                    expandedLabelText: nil
                )
            }
            return ToolRowMarkdownRenderStrategy.render(
                text: text,
                isStreaming: isStreaming,
                expandedScrollView: expandedScrollView,
                previousSignature: expandedRenderSignature,
                previousRenderedText: expandedRenderedText,
                previousAutoFollow: expandedShouldAutoFollow,
                wasExpandedVisible: wasExpandedVisible,
                isUsingMarkdownViewportLayout: markdownSurface.isViewportActive,
                isThemeChanged: markdownSurface.isThemeStale,
                reviewCommentSelectionRouter: markdownSelectionEnabled ? reviewCommentSelectionRouter : nil,
                reviewCommentSourceContext: markdownSelectionEnabled ? reviewCommentSourceContext : nil,
                textSelectionEnabled: markdownSelectionEnabled,
                viewportPolicy: viewportPolicy
            )

        case .readMedia(let output, let filePath, let startLine, let attachments, _):
            return ToolRowReadMediaRenderStrategy.render(
                output: output,
                filePath: filePath,
                startLine: startLine,
                attachments: attachments,
                isError: configuration.isError,
                hasAttachmentFetcher: configuration.sessionMedia.fetchAttachment != nil,
                hasAttachmentMediaSourceProvider: configuration.sessionMedia.makeAttachmentMediaSource != nil,
                hasSessionFileDataFetcher: configuration.sessionMedia.fetchSessionFile != nil,
                hasSessionFileMediaSourceProvider: configuration.sessionMedia.makeSessionFileMediaSource != nil,
                previousSignature: expandedRenderSignature,
                isUsingReadMediaLayout: hostedSurface.isActive,
                hasExpandedReadMediaContentView: hostedSurface.contentView != nil,
                viewportPolicy: viewportPolicy
            )

        case .audioMessage(let text, let attachmentId, let mimeType, let durationSeconds, let playbackBehavior):
            let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            var hasher = Hasher()
            hasher.combine(trimmedText)
            hasher.combine(attachmentId)
            hasher.combine(mimeType)
            hasher.combine(durationSeconds)
            let signature = hasher.finalize()
            return ExpandedRenderOutput(
                renderSignature: signature,
                renderedText: trimmedText,
                shouldAutoFollow: false,
                viewportPolicy: viewportPolicy,
                verticalLock: false,
                scrollBehavior: .preserve,
                lineBreakMode: .byWordWrapping,
                horizontalScroll: false,
                deferredHighlight: nil,
                invalidateLayout: signature != expandedRenderSignature,
                installAction: .audioMessage(
                    text: trimmedText,
                    attachmentId: attachmentId,
                    mimeType: mimeType,
                    durationSeconds: durationSeconds,
                    playbackBehavior: playbackBehavior
                )
            )

        case .status(let message):
            return ToolRowTextRenderStrategy.render(
                text: message,
                language: nil,
                isError: configuration.isError,
                isStreaming: isStreaming,
                outputColor: outputColor,
                expandedLabel: expandedLabel,
                expandedScrollView: expandedScrollView,
                previousSignature: expandedRenderSignature,
                previousRenderedText: expandedRenderedText,
                previousAutoFollow: expandedShouldAutoFollow,
                wasExpandedVisible: wasExpandedVisible,
                isCurrentModeText: expandedViewportMode == .text,
                isUsingMarkdownLayout: markdownSurface.isLiveLayoutActive,
                isUsingReadMediaLayout: hostedSurface.isActive,
                sessionId: perfSessionId,
                viewportPolicy: viewportPolicy
            )

        case .text(let text, let language):
            return ToolRowTextRenderStrategy.render(
                text: text,
                language: language,
                isError: configuration.isError,
                isStreaming: isStreaming,
                outputColor: outputColor,
                expandedLabel: expandedLabel,
                expandedScrollView: expandedScrollView,
                previousSignature: expandedRenderSignature,
                previousRenderedText: expandedRenderedText,
                previousAutoFollow: expandedShouldAutoFollow,
                wasExpandedVisible: wasExpandedVisible,
                isCurrentModeText: expandedViewportMode == .text,
                isUsingMarkdownLayout: markdownSurface.isLiveLayoutActive,
                isUsingReadMediaLayout: hostedSurface.isActive,
                sessionId: perfSessionId,
                viewportPolicy: viewportPolicy
            )

        case .notebook(let plan):
            var hasher = Hasher()
            hasher.combine(plan)
            hasher.combine(ThemeRuntimeState.currentThemeID())
            let signature = hasher.finalize()
            return ExpandedRenderOutput(
                renderSignature: signature,
                renderedText: plan.sources.map(\.code).joined(separator: "\n"),
                shouldAutoFollow: false,
                viewportPolicy: viewportPolicy,
                verticalLock: false,
                scrollBehavior: .preserve,
                lineBreakMode: .byWordWrapping,
                horizontalScroll: false,
                deferredHighlight: nil,
                // A repeated apply of the same cell must not remeasure the
                // timeline. The first expansion still invalidates.
                invalidateLayout: signature != expandedRenderSignature,
                installAction: .notebook(plan)
            )

        case .document(let family):
            var hasher = Hasher()
            hasher.combine(family.text)
            hasher.combine(family.filePath ?? "")
            hasher.combine(ThemeRuntimeState.currentThemeID())
            let signature = hasher.finalize()
            return ExpandedRenderOutput(
                renderSignature: signature,
                renderedText: family.text,
                shouldAutoFollow: false,
                viewportPolicy: viewportPolicy,
                verticalLock: false,
                scrollBehavior: .preserve,
                lineBreakMode: .byWordWrapping,
                horizontalScroll: false,
                deferredHighlight: nil,
                invalidateLayout: signature != expandedRenderSignature,
                installAction: .document(family)
            )
        }
    }

    private func applyExpandedRenderOutput(_ output: ExpandedRenderOutput) {
        let wasMarkdownViewport = markdownSurface.isViewportActive

        // Execute view-installation intent before surface switch so the
        // hosted view is in the hierarchy when showExpandedHostedView() runs.
        switch output.installAction {
        case .none:
            break
        case .readMedia(let mediaOutput, let isError, let filePath, let startLine, let attachments):
            if hostedSurface.installReadMedia(
                output: mediaOutput,
                isError: isError,
                filePath: filePath,
                startLine: startLine,
                attachments: attachments,
                resources: hostedMediaResources
            ) {
                scheduleHostedRemeasure()
            }
        case .audioMessage(let text, let attachmentId, let mimeType, let durationSeconds, let playbackBehavior):
            if hostedSurface.installAudioMessage(
                itemID: currentConfiguration.itemID,
                text: text,
                attachmentId: attachmentId,
                mimeType: mimeType,
                playbackBehavior: playbackBehavior,
                durationSeconds: durationSeconds,
                resources: hostedMediaResources
            ) {
                scheduleHostedRemeasure()
            }
        case .markdownViewport(
            let text,
            let isStreaming,
            let reviewCommentSelectionRouter,
            let reviewCommentSourceContext,
            let textSelectionEnabled
        ):
            installExpandedMarkdownViewport(
                text: text,
                isStreaming: isStreaming,
                reviewCommentSelectionRouter: reviewCommentSelectionRouter,
                reviewCommentSourceContext: reviewCommentSourceContext,
                textSelectionEnabled: textSelectionEnabled,
                wasVisible: wasMarkdownViewport,
                shouldRerender: output.scrollBehavior != .preserve
            )
        case .document(let family):
            if hostedSurface.installDocument(itemID: currentConfiguration.itemID, family: family) {
                scheduleHostedRemeasure()
            }
        case .notebook(let plan):
            if hostedSurface.installNotebook(
                plan,
                pressure: currentConfiguration.resourcePressure,
                width: bodyLayoutWidth
            ) {
                scheduleHostedRemeasure()
            }
        }

        switch output.surface {
        case .label: showExpandedLabel()
        case .hostedView: showExpandedHostedView()
        case .compactHostedView: showCompactHostedView()
        case .markdownViewport: showExpandedMarkdownSurface()
        }

        if output.surface == .markdownViewport {
            expandedShouldAutoFollow = markdownSurface.followsTail
        } else {
            expandedShouldAutoFollow = output.shouldAutoFollow
        }
        expandedRenderSignature = output.renderSignature
        expandedRenderedText = output.renderedText
        activeExpandedViewportPolicy = output.viewportPolicy
        expandedViewportMode = output.viewportMode

        expandedLabel.textContainer.lineBreakMode = output.lineBreakMode
        expandedScrollView.alwaysBounceHorizontal = output.horizontalScroll
        expandedScrollView.showsHorizontalScrollIndicator = output.horizontalScroll

        setExpandedVerticalLockEnabled(output.verticalLock)
        updateExpandedLabelWidthIfNeeded()
        applyExpandedViewportPolicy(output.viewportPolicy)

        if let deferred = output.deferredHighlight {
            scheduleDeferredCodeHighlightIfNeeded(deferred, sessionId: perfSessionId)
        } else {
            cancelDeferredCodeHighlight()
        }

        switch output.scrollBehavior {
        case .followTail: scheduleExpandedAutoScrollToBottomIfNeeded()
        case .resetToTop: ToolTimelineRowUIHelpers.resetScrollPosition(expandedScrollView)
        case .preserve: break
        }

        let markdownViewportWasRemoved = wasMarkdownViewport && output.surface != .markdownViewport
        if output.invalidateLayout || markdownViewportWasRemoved {
            setNeedsLayout()
            ToolTimelineRowPresentationHelpers.invalidateEnclosingCollectionViewLayout(startingAt: self)
        }
    }

    private func applyExpandedViewportPolicy(_ policy: ToolRowViewportPolicy) {
        if policy.usesExpandedViewport {
            showExpandedViewport(policy: policy)
        } else {
            expandedUsesViewport = false
            expandedViewportHeightConstraint?.priority = policy.constraintPriority
            expandedViewportHeightConstraint?.constant = compactExpandedViewportHeight(for: policy)
            expandedViewportHeightConstraint?.isActive = true
        }

        if policy.surface == .markdownViewport {
            expandedScrollView.isScrollEnabled = markdownSurface.usesIncrementalViewport
            expandedScrollView.alwaysBounceVertical = false
            expandedScrollView.bounces = false
            setExpandedContainerGestureInterceptionEnabled(true)
        }
    }

    private func updateReviewCommentSelectionIntegration(
        plan: ToolRowRenderPlan,
        showCommandContainer: Bool,
        showExpandedContainer: Bool,
        expandedContent: ToolPresentationBuilder.ToolExpandedContent?
    ) {
        let hasSession = reviewCommentSelectionRouter != nil && reviewCommentSessionId != nil
        let hasExpandedContext = hasSession && {
            guard let sessionId = reviewCommentSessionId else { return false }
            return ToolTimelineRowReviewCommentSelectionSupport.sourceContext(
                surface: .expandedLabel,
                expandedContent: expandedContent,
                sessionId: sessionId,
                sourceLabel: currentConfiguration.title,
                timelineItemId: currentConfiguration.itemID,
                expandedLabelText: expandedLabel.text ?? expandedLabel.attributedText?.string
            ) != nil
        }()

        let flags = ToolTimelineRowReviewCommentSelectionSupport.selectionFlags(
            spec: plan.interactionSpec,
            showCommand: showCommandContainer,
            showExpanded: showExpandedContainer,
            hasCommandContext: hasSession,
            hasExpandedContext: hasExpandedContext,
            hasMarkdownContext: hasSession,
            isMarkdownLayout: markdownSurface.isLiveLayoutActive,
            isReadMediaLayout: hostedSurface.isActive
        )

        bashToolRowView.commandLabel.isSelectable = flags.commandSelectable
        commandDoubleTapGesture.isEnabled = !flags.commandSelectable
        commandSingleTapBlocker.isEnabled = !flags.commandSelectable

        expandedLabel.isSelectable = flags.expandedLabelSelectable

        if flags.disableGestureInterception {
            setExpandedContainerTapCopyGestureEnabled(false)
            expandedPinchGesture.isEnabled = false
        }
    }

    private func resolveReviewCommentSourceContext(for textView: UITextView) -> ReviewCommentSourceContext? {
        guard let sessionId = reviewCommentSessionId,
              reviewCommentSelectionRouter != nil else {
            return nil
        }
        let surface: ToolTimelineRowReviewCommentSelectionSupport.Surface
        if textView === bashToolRowView.commandLabel { surface = .command } else if textView === expandedLabel { surface = .expandedLabel } else { return nil }
        return toolReviewCommentSourceContext(
            surface: surface,
            expandedContent: currentConfiguration.expandedContent,
            sessionId: sessionId,
            expandedLabelText: expandedLabel.text ?? expandedLabel.attributedText?.string
        )
    }

    private func toolReviewCommentSourceContext(
        surface: ToolTimelineRowReviewCommentSelectionSupport.Surface,
        expandedContent: ToolPresentationBuilder.ToolExpandedContent?,
        sessionId: String,
        expandedLabelText: String?
    ) -> ReviewCommentSourceContext? {
        ToolTimelineRowReviewCommentSelectionSupport.sourceContext(
            surface: surface,
            expandedContent: expandedContent,
            sessionId: sessionId,
            sourceLabel: currentConfiguration.title,
            timelineItemId: currentConfiguration.itemID,
            expandedLabelText: expandedLabelText
        )
    }

    private func applyInteractionPolicy(
        _ policy: ToolTimelineRowInteractionPolicy,
        spec: TimelineInteractionSpec,
        showOutputContainer: Bool
    ) {
        setExpandedContainerTapCopyGestureEnabled(spec.enablesTapCopyGesture)
        expandedPinchGesture.isEnabled = spec.enablesPinchGesture

        expandedScrollView.alwaysBounceHorizontal = policy.allowsHorizontalScroll
        expandedScrollView.showsHorizontalScrollIndicator = policy.allowsHorizontalScroll
        expandedScrollView.isScrollEnabled = policy.allowsHorizontalScroll

        if showOutputContainer, case .bash(let unwrapped) = policy.mode {
            bashToolRowView.outputScrollView.alwaysBounceHorizontal = spec.allowsHorizontalScroll
            bashToolRowView.outputScrollView.showsHorizontalScrollIndicator = spec.allowsHorizontalScroll
            bashToolRowView.outputScrollView.isScrollEnabled = unwrapped
            bashToolRowView.setOutputVerticalLockEnabled(unwrapped)
        } else {
            bashToolRowView.outputScrollView.isScrollEnabled = false
            bashToolRowView.setOutputVerticalLockEnabled(false)
        }
    }

    private func setExpandedContainerGestureInterceptionEnabled(_ enabled: Bool) {
        setExpandedContainerTapCopyGestureEnabled(enabled)
        expandedPinchGesture.isEnabled = enabled
    }

    /// The interaction policy decides these once per apply
    /// (`applyInteractionsAndScrolling`). Never switch them off on the way
    /// there: disabling a recognizer cancels a double tap between its taps,
    /// and a running call applies many times a second.
    private func setExpandedContainerTapCopyGestureEnabled(_ enabled: Bool) {
        expandedDoubleTapGesture.isEnabled = enabled
        expandedContainerDoubleTapGesture.isEnabled = enabled
    }

    #if DEBUG
    enum ActiveExpandedSurfaceKindForTesting: String {
        case none
        case label
        case markdown
        case hosted
    }

    // periphery:ignore - used by ToolRowContentViewTests via @testable import
    var expandedTapCopyGestureEnabledForTesting: Bool {
        expandedDoubleTapGesture.isEnabled
            && expandedContainerDoubleTapGesture.isEnabled
    }

    // periphery:ignore - used by ToolExpandedSurfaceHostTests via @testable import
    var activeExpandedSurfaceKindForTesting: ActiveExpandedSurfaceKindForTesting {
        switch expandedSurfaceHostView.activeView {
        case expandedLabel:
            .label
        case markdownSurface.liveView, markdownSurface.completedContainer:
            .markdown
        case hostedSurface.container:
            .hosted
        default:
            .none
        }
    }
    #endif

    /// Creates a target-less tap recognizer that consumes single taps so the
    /// collection view's row-selection tap doesn't fire through gesture-enabled
    /// containers. Waits for the paired double-tap to fail before recognizing.
    private func makeTapBlocker(
        requiringFailureOf doubleTap: UITapGestureRecognizer
    ) -> UITapGestureRecognizer {
        let r = UITapGestureRecognizer()
        r.require(toFail: doubleTap)
        return r
    }

    @objc private func handleCommandDoubleTap() {
        guard let text = commandCopyText else { return }
        copy(text: text, feedbackView: bashToolRowView.commandContainer)
    }

    @objc private func handlePreviewRetryTap() {
        currentConfiguration.retryToolOutputFetch?()
    }

    @objc private func handleImagePreviewTap() {
        _ = presentCollapsedImagePreviewIfAvailable()
    }

    @discardableResult
    func presentCollapsedImagePreviewIfAvailable() -> Bool {
        let image: UIImage?
        if let preview = imagePreviewImageView.image {
            image = preview
        } else if let base64 = currentConfiguration.collapsedImageBase64,
                  !base64.isEmpty {
            image = ImageDecodeCache.decode(base64: base64, maxPixelSize: 1600)
        } else {
            image = nil
        }
        guard let image else { return false }

        if let openFullScreen = currentConfiguration.openFullScreen {
            openFullScreen(imageReaderPayload(image))
            return true
        }
        if ChatReaderOpenLookup.open(.image(image), from: self) {
            return true
        }

        // Requires a presenter in the responder chain. UI test harnesses that
        // attach collection views directly to windows may intentionally skip
        // modal presentation and fall back to default row expansion behavior.
        guard nearestViewController != nil else {
            return false
        }
        ToolTimelineRowPresentationHelpers.presentFullScreenImage(image, from: self)
        return true
    }

    private func imageReaderPayload(_ image: UIImage) -> ChatReaderPayload {
        .image(image)
    }

    @objc private func handleExpandedPinch(_ recognizer: UIPinchGestureRecognizer) {
        guard canActivateExpandedContent else { return }

        switch recognizer.state {
        case .began:
            expandedPinchDidTriggerFullScreen = false

        case .changed:
            guard !expandedPinchDidTriggerFullScreen,
                  recognizer.scale >= 1.10 else {
                return
            }

            expandedPinchDidTriggerFullScreen = true
            activateExpandedContent()
            FeatureEducationTips.markToolOutputShortcutUsed()
            dismissFeatureEducationTipForAction()

        case .ended, .cancelled, .failed:
            expandedPinchDidTriggerFullScreen = false

        default:
            break
        }
    }

    private var commandCopyText: String? {
        let explicit = currentConfiguration.copyCommandText?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        return nil
    }

    var outputCopyText: String? {
        if let explicit = currentConfiguration.copyOutputText,
           !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return explicit
        }
        return nil
    }

    /// Nil when there is nothing to copy, or when a row holding a preview cannot fetch its
    /// whole output: copying the preview would pass it off as the whole.
    func resolveOutputCopyText() async -> String? {
        // Capture the row contract before awaiting I/O; reuse may replace it.
        let configuration = currentConfiguration
        if let fetch = configuration.fetchCompleteToolOutput {
            do {
                if let complete = try await fetch() {
                    let trimmed = complete.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return await resolveTerminalCopy(complete, content: configuration.expandedContent)
                    }
                }
            } catch {
                // A sidecar row keeps the already-held preview rather than failing copy.
            }
        }
        guard configuration.previewOutputNote == nil, let preview = configuration.copyOutputText else { return nil }
        return await resolveTerminalCopy(preview, content: configuration.expandedContent)
    }

    private func resolveTerminalCopy(
        _ source: String, content: ToolPresentationBuilder.ToolExpandedContent?
    ) async -> String? {
        guard case .bash = content else { return source }
        return await withCancellableDetachedTask(priority: .userInitiated) { () -> String? in
            try? TerminalLogEngine.plainText(source)
        }
    }

    /// Availability only: a live trace belongs to the timeline and is attached
    /// when the reader opens (`openFullScreenTraces`).
    private var fullScreenContent: FullScreenCodeContent? {
        ToolTimelineRowFullScreenSupport.fullScreenContent(
            configuration: currentConfiguration,
            outputCopyText: outputCopyText,
            interactionPolicy: currentInteractionPolicy,
            terminalTrace: nil,
            sourceTrace: nil
        )
    }

    private var currentFileActivationAvailable: Bool {
        currentConfiguration.currentFileOpenIntent != nil
            && currentConfiguration.openCurrentFile != nil
    }

    var awaitsCompleteOutput: Bool { currentConfiguration.awaitsCompleteOutput }

    var canActivateExpandedContent: Bool {
        currentFileActivationAvailable || canShowFullScreenContent
    }

    var canShowFullScreenContent: Bool {
        fullScreenContent != nil
    }

    func activateExpandedContent() {
        if currentFileActivationAvailable {
            currentConfiguration.openCurrentFile?(.here)
            return
        }
        showFullScreenContent()
    }

    @objc private func handleCurrentFileAccessibilityAction() -> Bool {
        guard currentFileActivationAvailable else { return false }
        activateExpandedContent()
        FeatureEducationTips.markToolOutputShortcutUsed()
        dismissFeatureEducationTipForAction()
        return true
    }

    func showFullScreenContent() {
        guard !currentConfiguration.awaitsCompleteOutput else { return }
        // Opening a reader is what claims the timeline's trace: from here on
        // the apply feeds it, not this cell (`ChatTimelineReaderTraces`).
        let traces = openFullScreenTraces()
        guard let content = ToolTimelineRowFullScreenSupport.fullScreenContent(
            configuration: currentConfiguration,
            outputCopyText: outputCopyText,
            interactionPolicy: currentInteractionPolicy,
            terminalTrace: traces.terminal,
            sourceTrace: traces.source
        ) else {
            return
        }
        currentConfiguration.openFullScreen?(
            ChatReaderPayload(
                content: content,
                reviewCommentSelectionContext: reviewCommentSelectionContext
            )
        )
    }

    /// The timeline's traces for this row. Without a timeline (a preview or a
    /// standalone row) the reader is static, like a finished row's.
    private func openFullScreenTraces() -> (terminal: ReaderTrace<TerminalSnapshot>?, source: ReaderTrace<SourceSnapshot>?) {
        guard let owner = currentConfiguration.traceOwner else {
            return (nil, nil)
        }
        let itemID = currentConfiguration.itemID
        let terminal = owner.terminalTrace(
            itemID: itemID,
            ToolTimelineRowFullScreenSupport.terminalTraceUpdate(configuration: currentConfiguration)
        )
        let source = ToolTimelineRowFullScreenSupport.sourceTraceUpdate(
            configuration: currentConfiguration,
            outputCopyText: outputCopyText
        ).map { owner.sourceTrace(itemID: itemID, $0) }
        return (terminal, source)
    }

    /// Opens the changed file where a menu or action asks.
    private func openCurrentFile(_ placement: PaneOpenPlacement) {
        currentConfiguration.openCurrentFile?(placement)
    }

    /// The row's menu; on the output it opens the changed file, also in a pane.
    func contextMenu(for target: ContextMenuTarget) -> UIMenu? {
        let menu = rowMenu(for: target)
        guard let menu, target == .output || target == .expanded, currentFileActivationAvailable,
              let panes = PaneOpenMenu.section(near: self, includesOpenHere: false, open: { [weak self] in
                  self?.openCurrentFile($0)
              }) else { return menu }
        // Beside Open Current File, which is Open Here.
        return UIMenu(title: menu.title, children: [panes] + menu.children)
    }

    private func rowMenu(for target: ContextMenuTarget) -> UIMenu? {
        let command = commandCopyText
        let output = outputCopyText

        return ToolTimelineRowContextMenuBuilder.menu(
            target: target,
            hasCommand: command != nil,
            hasOutput: output != nil,
            canShowFullScreenContent: canActivateExpandedContent,
            opensCurrentFile: currentFileActivationAvailable,
            hasPreviewImage: imagePreviewImageView.image != nil,
            onCopyCommand: { [weak self] copyTarget in
                guard let self, let command else { return }
                let feedbackView = ToolTimelineRowContextMenuTargeting.feedbackView(
                    for: copyTarget,
                    commandContainer: self.bashToolRowView.commandContainer,
                    outputContainer: self.bashToolRowView.outputContainer,
                    expandedContainer: self.expandedContainer,
                    imagePreviewContainer: self.imagePreviewContainer
                )
                self.copy(text: command, feedbackView: feedbackView)
            },
            onCopyOutput: { [weak self] copyTarget in
                guard let self else { return }
                let feedbackView = ToolTimelineRowContextMenuTargeting.feedbackView(
                    for: copyTarget,
                    commandContainer: self.bashToolRowView.commandContainer,
                    outputContainer: self.bashToolRowView.outputContainer,
                    expandedContainer: self.expandedContainer,
                    imagePreviewContainer: self.imagePreviewContainer
                )
                self.copyResolvedOutput(feedbackView: feedbackView)
            },
            onOpenFullScreenContent: { [weak self] in
                self?.activateExpandedContent()
                FeatureEducationTips.markToolOutputShortcutUsed()
                self?.dismissFeatureEducationTipForAction()
            },
            onViewFullScreenImage: { [weak self] in
                guard let self, let image = self.imagePreviewImageView.image else { return }
                if let openFullScreen = self.currentConfiguration.openFullScreen {
                    openFullScreen(self.imageReaderPayload(image))
                    return
                }
                ToolTimelineRowPresentationHelpers.presentFullScreenImage(image, from: self)
            },
            onCopyImage: { [weak self] in
                guard let image = self?.imagePreviewImageView.image else { return }
                UIPasteboard.general.image = image
            },
            onSaveImage: { [weak self] in
                guard let image = self?.imagePreviewImageView.image else { return }
                PhotoLibrarySaver.save(image)
            }
        )
    }

    func copy(text: String, feedbackView: UIView) {
        TimelineCopyFeedback.copy(text, feedbackView: feedbackView)
    }

    func copyResolvedOutput(feedbackView: UIView) {
        let refusesPreview = currentConfiguration.previewOutputNote != nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let text = await self.resolveOutputCopyText() else {
                if refusesPreview {
                    UIAccessibility.post(
                        notification: .announcement,
                        argument: String(localized: "Couldn't load full output to copy")
                    )
                }
                return
            }
            self.copy(text: text, feedbackView: feedbackView)
            FeatureEducationTips.markToolOutputShortcutUsed()
            self.dismissFeatureEducationTipForAction()
        }
    }

    /// Flags set by render strategies during apply(). Consumed at the end of
    /// apply() after container visibility is established and bounds are valid.
    private var expandedNeedsFollowTail = false

    func scheduleExpandedAutoScrollToBottomIfNeeded() {
        guard expandedShouldAutoFollow else { return }
        expandedNeedsFollowTail = true
    }

    /// Called at the end of apply() after containers are visible and have bounds.
    ///
    /// Defers the expensive TextKit2 layout + scroll-to-bottom to the next
    /// `layoutSubviews()` pass. The old approach forced `layoutIfNeeded()`
    /// synchronously during cell reconfiguration, triggering a full TextKit2
    /// viewport layout (adding/removing subviews for text fragments). By
    /// deferring, the layout happens once during the collection view's natural
    /// layout pass instead of redundantly during the batch update.
    private func flushPendingFollowTail() {
        bashToolRowView.flushFollowTail()
        if expandedNeedsFollowTail, !expandedContainer.isHidden {
            let label: UIView = markdownSurface.isLiveLayoutActive ? markdownSurface.liveView : expandedLabel
            label.invalidateIntrinsicContentSize()
            expandedScrollView.setNeedsLayout()
            expandedPendingScrollToBottom = true
            setNeedsLayout()
            expandedNeedsFollowTail = false
        }
    }

    /// Whether a deferred scroll-to-bottom is pending for the expanded content.
    private var expandedPendingScrollToBottom = false

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard scrollView === expandedScrollView, markdownSurface.isLiveLayoutActive else { return }
        markdownSurface.viewportInteractionBegan()
        expandedShouldAutoFollow = markdownSurface.followsTail
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard scrollView === expandedScrollView, markdownSurface.isLiveLayoutActive, !decelerate else { return }
        finishMarkdownLiveFollowInteraction()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard scrollView === expandedScrollView, markdownSurface.isLiveLayoutActive else { return }
        finishMarkdownLiveFollowInteraction()
    }

    private func finishMarkdownLiveFollowInteraction() {
        let resumesTailFollow = markdownSurface.viewportInteractionEnded(isStreaming: !currentConfiguration.isDone)
        expandedShouldAutoFollow = markdownSurface.followsTail
        if resumesTailFollow {
            scheduleExpandedAutoScrollToBottomIfNeeded()
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === expandedRetryTap || gestureRecognizer === bashPreviewNoteRetryTap else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        return currentConfiguration.retryToolOutputFetch != nil
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        gestureRecognizer === expandedContainerDoubleTapGesture
            && otherGestureRecognizer === expandedDoubleTapGesture
            && !expandedScrollView.isHidden
    }

    /// A single tap inside the expanded content (a formula, an image, a
    /// table's bar) waits for the row's double tap to fail. Otherwise the
    /// first tap of a double tap opens that block's own viewer and the second
    /// opens the row's reader over it: two screens in a row.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === expandedDoubleTapGesture || gestureRecognizer === expandedContainerDoubleTapGesture,
              let tap = otherGestureRecognizer as? UITapGestureRecognizer,
              tap.numberOfTapsRequired == 1,
              let ownView = gestureRecognizer.view,
              let tapView = tap.view else { return false }
        return tapView !== ownView && tapView.isDescendant(of: ownView)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // outputScrollView scroll events are handled by BashToolRowView (its own delegate).
        if scrollView === expandedScrollView {
            if expandedLabelHeightLockConstraint?.isActive == true {
                let lockedY = -expandedScrollView.adjustedContentInset.top
                if abs(expandedScrollView.contentOffset.y - lockedY) > 0.5 {
                    expandedScrollView.contentOffset.y = lockedY
                }
            }
            if markdownSurface.isLiveLayoutActive { return }
            expandedShouldAutoFollow = ToolTimelineRowUIHelpers.isNearBottom(expandedScrollView)
        }
    }

    private func applyToolIcon(toolNamePrefix: String?, toolNameColor: UIColor) {
        guard let symbolName = toolNamePrefix,
              let baseImage = UIImage(systemName: symbolName) else {
            toolImageView.image = nil
            toolImageView.isHidden = true
            toolLeadingConstraint?.constant = 0
            toolWidthConstraint?.constant = 0
            titleLeadingToToolConstraint?.isActive = false
            titleLeadingToStatusConstraint?.isActive = true
            return
        }

        let configuredImage = baseImage.applyingSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        )

        toolImageView.image = configuredImage
        toolImageView.tintColor = toolNameColor
        toolImageView.isHidden = false
        toolLeadingConstraint?.constant = 5
        toolWidthConstraint?.constant = 12
        titleLeadingToStatusConstraint?.isActive = false
        titleLeadingToToolConstraint?.isActive = true
    }

}

extension ToolTimelineRowContentView: UITextViewDelegate {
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
            router: reviewCommentSelectionRouter,
            sourceContext: resolveReviewCommentSourceContext(for: textView)
        )
    }
}

extension ToolTimelineRowContentView: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let target = ToolTimelineRowContextMenuTargeting.target(
            for: interaction.view,
            commandContainer: bashToolRowView.commandContainer,
            outputContainer: bashToolRowView.outputContainer,
            expandedContainer: expandedContainer,
            imagePreviewContainer: imagePreviewContainer
        ),
              contextMenu(for: target) != nil else {
            return nil
        }

        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            self?.contextMenu(for: target)
        }
    }
}
