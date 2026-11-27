import UIKit

enum MarkdownChunkSettleMotionGate {
    @MainActor
    static func allowsCurrentEnvironment() -> Bool {
        allows(
            reduceMotion: UIAccessibility.isReduceMotionEnabled,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalState: ProcessInfo.processInfo.thermalState
        )
    }

    static func allows(
        reduceMotion: Bool,
        lowPower: Bool,
        thermalState: ProcessInfo.ThermalState
    ) -> Bool {
        guard !reduceMotion, !lowPower else { return false }
        switch thermalState {
        case .serious, .critical:
            return false
        case .nominal, .fair:
            return true
        @unknown default:
            return false
        }
    }
}

@MainActor
protocol MarkdownChunkSettleAnimationDriver: AnyObject {
    func start(
        duration: TimeInterval,
        update: @escaping (CGFloat) -> Void,
        completion: @escaping () -> Void
    )
    func cancel()
}

/// TextKit rendering attributes are not animatable UIKit properties, so a
/// property animator would apply their final value immediately. Drive each
/// intermediate alpha explicitly on the display clock instead.
@MainActor
private final class UIKitMarkdownChunkSettleAnimationDriver: NSObject, MarkdownChunkSettleAnimationDriver {
    private var displayLink: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    private var duration: TimeInterval = 0
    private var update: ((CGFloat) -> Void)?
    private var completion: (() -> Void)?

    func start(
        duration: TimeInterval,
        update: @escaping (CGFloat) -> Void,
        completion: @escaping () -> Void
    ) {
        cancel()
        guard duration > 0 else {
            update(1)
            completion()
            return
        }

        self.duration = duration
        self.update = update
        self.completion = completion
        startTime = CACurrentMediaTime()

        let displayLink = CADisplayLink(target: self, selector: #selector(step(_:)))
        self.displayLink = displayLink
        displayLink.add(to: .main, forMode: .common)
    }

    func cancel() {
        displayLink?.invalidate()
        displayLink = nil
        update = nil
        completion = nil
    }

    @objc private func step(_ displayLink: CADisplayLink) {
        let linearProgress = min(max((displayLink.timestamp - startTime) / duration, 0), 1)
        let remaining = 1 - linearProgress
        let easedProgress = 1 - remaining * remaining * remaining
        update?(CGFloat(easedProgress))

        guard linearProgress >= 1 else { return }
        let completion = completion
        self.displayLink?.invalidate()
        self.displayLink = nil
        update = nil
        self.completion = nil
        completion?()
    }
}

/// Owns the only motion applied to live Markdown chunks. The newest appended
/// text range fades through TextKit 2 rendering attributes; structural edits
/// cancel the in-flight range and reveal the document attributes immediately.
@MainActor
private final class MarkdownChunkSettleAnimator {
    private struct ColorRun {
        let range: NSRange
        let color: UIColor
    }

    private static let duration: TimeInterval = 0.16

    private let motionAllowed: @MainActor @Sendable () -> Bool
    private let animationDriver: MarkdownChunkSettleAnimationDriver
    private weak var activeTextView: UITextView?
    private var activeRange: NSRange?
    private var activeColorRuns: [ColorRun] = []
    #if DEBUG
    private(set) var lastCancelSnapAlphaForTesting: CGFloat?
    private(set) var debugDocumentLayoutCountForTesting = 0
    #endif

    init(
        motionAllowed: @escaping @MainActor @Sendable () -> Bool,
        animationDriver: MarkdownChunkSettleAnimationDriver
    ) {
        self.motionAllowed = motionAllowed
        self.animationDriver = animationDriver
    }

    func animateAppendedRange(
        _ range: NSRange,
        attributedText: NSAttributedString,
        in textView: UITextView
    ) {
        cancelAndSnap()
        guard range.length > 0, motionAllowed(), let layoutManager = textView.textLayoutManager else {
            return
        }

        let localRange = NSRange(location: 0, length: attributedText.length)
        var colorRuns: [ColorRun] = []
        attributedText.enumerateAttribute(.foregroundColor, in: localRange) { value, run, _ in
            let color = value as? UIColor ?? textView.textColor ?? .label
            colorRuns.append(ColorRun(
                range: NSRange(location: range.location + run.location, length: run.length),
                color: color
            ))
        }
        guard let textRange = Self.textRange(range, in: layoutManager) else { return }

        layoutManager.addRenderingAttribute(.foregroundColor, value: UIColor.clear, for: textRange)
        activeTextView = textView
        activeRange = range
        activeColorRuns = colorRuns

        animationDriver.start(
            duration: Self.duration,
            update: { [weak self, weak textView] progress in
                guard let self, let textView, self.activeTextView === textView,
                      self.activeRange == range else { return }
                self.paintActiveRuns(progress: progress, in: textView)
            },
            completion: { [weak self, weak textView] in
                guard let self, let textView, self.activeTextView === textView,
                      self.activeRange == range else { return }
                self.paintActiveRuns(progress: 1, in: textView)
                self.removeRenderingOverride(range, from: textView)
                self.activeTextView = nil
                self.activeRange = nil
                self.activeColorRuns = []
            }
        )
    }

    func cancelAndSnap() {
        guard let range = activeRange else { return }
        animationDriver.cancel()
        if let textView = activeTextView {
            // Removing the overlay does not rebuild already-drawn fragments.
            // Paint the document color at full alpha first so cancelled chunks
            // cannot stay on the last faded frame.
            paintActiveRuns(progress: 1, in: textView)
            #if DEBUG
            lastCancelSnapAlphaForTesting = renderingAlphaForTesting(at: range.location)
            #endif
            removeRenderingOverride(range, from: textView)
        }
        activeTextView = nil
        activeRange = nil
        activeColorRuns = []
    }

    private func paintActiveRuns(progress: CGFloat, in textView: UITextView) {
        guard let layoutManager = textView.textLayoutManager else { return }
        for run in activeColorRuns {
            guard let runRange = Self.textRange(run.range, in: layoutManager) else { continue }
            let color = run.color.withAlphaComponent(run.color.cgColor.alpha * progress)
            layoutManager.addRenderingAttribute(.foregroundColor, value: color, for: runRange)
        }
    }

    private func removeRenderingOverride(_ range: NSRange, from textView: UITextView) {
        guard let layoutManager = textView.textLayoutManager else { return }
        // Rendering attributes only apply on the next fragment layout. Removing
        // the overlay without invalidating leaves the last faded glyphs on screen.
        let textRange = Self.textRange(range, in: layoutManager) ?? layoutManager.documentRange
        layoutManager.removeRenderingAttribute(.foregroundColor, for: textRange)
        layoutManager.invalidateLayout(for: textRange)
        layoutManager.ensureLayout(for: textRange)
        #if DEBUG
        if textRange.isEqual(to: layoutManager.documentRange) {
            debugDocumentLayoutCountForTesting += 1
        }
        #endif
        textView.setNeedsDisplay()
    }

    private static func textRange(
        _ range: NSRange,
        in layoutManager: NSTextLayoutManager
    ) -> NSTextRange? {
        guard range.location >= 0, range.length >= 0,
              let contentStorage = layoutManager.textContentManager as? NSTextContentStorage else {
            return nil
        }
        let documentStart = contentStorage.documentRange.location
        guard let start = contentStorage.location(documentStart, offsetBy: range.location),
              let end = contentStorage.location(start, offsetBy: range.length) else { return nil }
        return NSTextRange(location: start, end: end)
    }

    #if DEBUG
    var activeRangeForTesting: NSRange? { activeRange }

    func renderingAlphaForTesting(at offset: Int) -> CGFloat? {
        guard let textView = activeTextView,
              let layoutManager = textView.textLayoutManager,
              let contentStorage = layoutManager.textContentManager as? NSTextContentStorage,
              let location = contentStorage.location(contentStorage.documentRange.location, offsetBy: offset)
        else { return nil }

        var alpha: CGFloat?
        layoutManager.enumerateRenderingAttributes(from: location, reverse: false) { _, attributes, range in
            guard range.contains(location) else { return true }
            alpha = (attributes[.foregroundColor] as? UIColor)?.cgColor.alpha
            return false
        }
        return alpha
    }
    #endif
}

@MainActor
final class AssistantMarkdownSegmentApplier {
    private let stackView: UIStackView
    private weak var textViewDelegate: (any UITextViewDelegate)?
    /// Set by a reader that can save its file: the text views it builds then
    /// carry working task controls.
    weak var taskControlHandler: (any ReaderTaskControlHandling)?

    /// Segment types currently rendered — used for structural diff.
    private var renderedSegmentSignatures: [SegmentSignature] = []
    /// The first open segment of the last apply: blocks frozen since then were
    /// still open when their views were last given content.
    private var renderedOpenSegmentStart = 0
    /// Whether the last streaming apply ended inside an open fence.
    private var renderedOpenFence = false
    /// Scope-sensitive inputs embedded into links and rendered prefix views.
    private var renderedBuildContext: SegmentRenderContext?
    /// References to text views in the stack for in-place content updates.
    private var textViews: [Int: BaselineSafeTextView] = [:]
    /// References to code block views for in-place updates.
    private var codeBlockViews: [Int: NativeCodeBlockView] = [:]
    /// References to table views for in-place updates during streaming.
    private var tableViews: [Int: NativeTableBlockView] = [:]
    /// References to image views for in-place updates.
    private var imageViews: [Int: NativeMarkdownImageView] = [:]
    /// References to native inline video views for in-place updates.
    private var videoViews: [Int: NativeMarkdownVideoView] = [:]
    private var reusableVideoViews: [ResourceReference: NativeMarkdownVideoView] = [:]
    /// Compact audio strips for `![[audio-file]]`.
    private var audioViews: [Int: NativeMarkdownAudioView] = [:]
    /// Native inline USDZ hosts for `![[scene.usdz]]`.
    private var usdzViews: [Int: NativeMarkdownUSDZView] = [:]
    /// References to mermaid diagram views for in-place updates.
    private var mermaidViews: [Int: NativeMermaidBlockView] = [:]
    /// References to GeoJSON/TopoJSON map views for in-place updates.
    private var geoJSONViews: [Int: NativeGeoJSONBlockView] = [:]
    /// References to Vega-Lite chart views for in-place updates.
    private var vegaLiteViews: [Int: NativeVegaLiteBlockView] = [:]
    /// References to linked ` ```csv ` and embedded table views for in-place updates.
    private var dataTableViews: [Int: NativeDataTableBlockView] = [:]
    /// `::: {layout-ncol=N}` rows, each drawing its cells with appliers of its own.
    private var layoutViews: [Int: MarkdownLayoutRowView] = [:]
    /// References to LaTeX block views for in-place updates.
    private var latexViews: [Int: NativeLatexBlockView] = [:]
    private var sourceLineRanges: [ClosedRange<Int>?] = []

    private let chunkSettleAnimator: MarkdownChunkSettleAnimator
    /// Extra TextKit 2 fragments to layout above and below the visible clip.
    private static let streamingLayoutRunway: CGFloat = 320
    #if DEBUG
    private(set) var debugInPlaceTableApplyCountForTesting = 0
    private(set) var debugInPlaceMermaidApplyCountForTesting = 0
    private(set) var debugStreamingFullNSConversionCountForTesting = 0
    private(set) var debugStreamingDeltaNSConversionCountForTesting = 0
    /// Streaming edits that replaced a restyled open tail in place.
    private(set) var debugStreamingPartialReplaceCountForTesting = 0
    private var debugStreamingDocumentLayoutCount = 0
    private(set) var debugStreamingPartialLayoutCountForTesting = 0
    var debugStreamingDocumentLayoutCountForTesting: Int {
        debugStreamingDocumentLayoutCount + chunkSettleAnimator.debugDocumentLayoutCountForTesting
    }
    #endif

    /// Full-screen runway probes resolve sources but keep playback torn down
    /// until a real cell owns the segment.
    var videoPlaybackVisible = true

    func setVideoPlaybackVisible(_ visible: Bool) {
        videoPlaybackVisible = visible
        for view in videoViews.values {
            view.setPlaybackVisible(visible)
        }
        for row in layoutViews.values {
            row.setVideoPlaybackVisible(visible)
        }
    }

    func stopVideoPlayback() {
        videoPlaybackVisible = false
        for view in videoViews.values {
            view.prepareForRemoval()
        }
        for row in layoutViews.values {
            row.stopVideoPlayback()
        }
    }

    /// The markdown reader parks segment views by identity and reinstalls them.
    /// Drop applier references without tearing down playback; the parked host
    /// owns those players until it releases them.
    func releaseVideoViewOwnership() {
        videoViews.removeAll()
    }

    /// Attached to each image view before `apply` so a cache hit can publish
    /// its reserved height without `forceInvalidate` from inside `cellForItemAt`.
    var onImageDisplayHeightChange: ((CGFloat) -> Void)?

    /// Final prepared-image geometry, excluding the loading placeholder.
    var onImagePreparedGeometry: ((CGFloat) -> Void)?
    /// Prepared video height before reveal. Ignored after the embed is shown.
    var onVideoPreparedGeometry: ((CGFloat) -> Void)?

    /// Full-screen reader runway work supplies its canonical item width before
    /// child views exist. Timeline/export callers leave this nil and retain
    /// their ordinary bounds/window width resolution.
    var preparationWidth: CGFloat?

    /// Text blocks are sized by their host, not by their own intrinsic size
    /// (`BaselineSafeTextView.isScrollingOnlyForSizing`): it calls
    /// `fitBlocks(toWidth:)` before it measures or lays out the stack, so a
    /// block whose text did not change is not measured again on the next
    /// streaming tick. Set before the first apply.
    var sizesTextBlocks = false

    /// Sizes the stack's width-dependent blocks for `width` before the host
    /// measures or lays out the stack: its text blocks (when it sizes them)
    /// and its tables, whose columns and wrapped rows follow the width.
    func fitBlocks(toWidth width: CGFloat) {
        if sizesTextBlocks {
            for textView in textViews.values {
                textView.fitHeight(toWidth: width)
            }
        }
        for tableView in tableViews.values {
            tableView.fit(toWidth: width)
        }
        for row in layoutViews.values {
            row.fit(toWidth: width)
        }
    }

    /// The host learned the width it lays this content out at after the
    /// segments were applied. Later applies prepare at it, and diagrams that
    /// were waiting for a width lay out now, before the host measures.
    func adoptHostLayoutWidth(_ width: CGFloat) {
        preparationWidth = width
        for mermaidView in mermaidViews.values {
            mermaidView.adoptHostLayoutWidth(width)
        }
        for row in layoutViews.values {
            row.adoptHostLayoutWidth(width)
        }
    }

    /// A layout cell's applier: draws into `stack` as this one draws, for the
    /// same host.
    private func makeCellApplier(_ stack: UIStackView) -> AssistantMarkdownSegmentApplier {
        let applier = AssistantMarkdownSegmentApplier(stackView: stack, textViewDelegate: textViewDelegate)
        applier.taskControlHandler = taskControlHandler
        applier.sizesTextBlocks = sizesTextBlocks
        applier.videoPlaybackVisible = videoPlaybackVisible
        applier.preparesImagesForDisplay = preparesImagesForDisplay
        applier.imagePreparationContext = imagePreparationContext
        applier.onImageDisplayHeightChange = onImageDisplayHeightChange
        applier.onImagePreparedGeometry = onImagePreparedGeometry
        applier.onVideoPreparedGeometry = onVideoPreparedGeometry
        return applier
    }

    /// Chat folds a long table behind "Show N more rows"; the reader and export
    /// render every row. The hint lets the table plan its columns for the width it
    /// will be laid out at instead of redrawing once it has one.
    private func configureTableChrome(
        _ tableView: NativeTableBlockView,
        config: AssistantMarkdownContentView.Configuration
    ) {
        tableView.rowFoldLimit = config.renderingMode == .live ? NativeTableBlockView.chatFoldRowLimit : nil
        tableView.availableWidthHint = preparationWidth
    }

    /// Runway probes prepare image metadata/decode without creating WKWebView.
    /// A real cell activates SVG display when it installs the prepared view.
    var preparesImagesForDisplay = true
    /// Timeline-only destination-size raster broker. Other markdown surfaces
    /// keep their existing direct image lifecycle.
    var imagePreparationContext: TimelineImagePreparationContext?

    init(
        stackView: UIStackView,
        textViewDelegate: (any UITextViewDelegate)?,
        chunkSettleMotionAllowed: @escaping @MainActor @Sendable () -> Bool = MarkdownChunkSettleMotionGate.allowsCurrentEnvironment,
        chunkSettleAnimationDriver: MarkdownChunkSettleAnimationDriver = UIKitMarkdownChunkSettleAnimationDriver()
    ) {
        self.stackView = stackView
        self.textViewDelegate = textViewDelegate
        self.chunkSettleAnimator = MarkdownChunkSettleAnimator(
            motionAllowed: chunkSettleMotionAllowed,
            animationDriver: chunkSettleAnimationDriver
        )
    }

    func clear(preservingVideos: [NativeMarkdownVideoView] = []) {
        chunkSettleAnimator.cancelAndSnap()

        for view in imageViews.values {
            view.cancelPreparationDemand()
        }

        let preserved = Set(preservingVideos.map { ObjectIdentifier($0) })
        for view in videoViews.values where !preserved.contains(ObjectIdentifier(view)) {
            view.prepareForRemoval()
        }
        for view in usdzViews.values {
            view.prepareForRemoval()
        }
        for row in layoutViews.values {
            row.prepareForRemoval()
        }

        for view in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        textViews.removeAll()
        codeBlockViews.removeAll()
        tableViews.removeAll()
        imageViews.removeAll()
        videoViews.removeAll()
        audioViews.removeAll()
        usdzViews.removeAll()
        mermaidViews.removeAll()
        geoJSONViews.removeAll()
        vegaLiteViews.removeAll()
        dataTableViews.removeAll()
        layoutViews.removeAll()
        latexViews.removeAll()
        renderedSegmentSignatures = []
        renderedBuildContext = nil
        renderedOpenFence = false
    }

    /// Shows `segments`, and says what that took: `.append` when it only gave the
    /// views it had their new content, `.block` when it built views or the open
    /// fence closed, which changes its block's form (a chart draws, code
    /// highlights) even when the segments look the same.
    @discardableResult
    func apply(
        segments: [FlatSegment],
        config: AssistantMarkdownContentView.Configuration,
        sourceLineRanges: [ClosedRange<Int>?] = [],
        hasUnclosedCodeFence: Bool = false,
        replacesFrozenSegments: Bool = false,
        openSegmentStart: Int? = nil,
        streamingTextEdit: StreamingTextEdit? = nil
    ) -> TelemetryTag.Change {
        // Without a streaming source, only the last segment is open. A segment
        // that was open at the last apply may have changed as it froze.
        let currentOpenStart = openSegmentStart ?? max(0, segments.count - 1)
        let openSegmentStart = min(currentOpenStart, renderedOpenSegmentStart)
        renderedOpenSegmentStart = currentOpenStart
        let closesFence = renderedOpenFence && !hasUnclosedCodeFence
        renderedOpenFence = config.isStreaming && hasUnclosedCodeFence
        self.sourceLineRanges = sourceLineRanges
        if !config.isStreaming {
            chunkSettleAnimator.cancelAndSnap()
        }

        let signatures = segments.map(SegmentSignature.init)
        let buildContext = SegmentRenderContext(config)
        // A frozen segment changed (the source could not extend its own), so
        // no view can be assumed current.
        if renderedBuildContext != buildContext || (config.isStreaming && replacesFrozenSegments) {
            rebuild(
                segments: segments,
                signatures: signatures,
                config: config,
                hasUnclosedCodeFence: hasUnclosedCodeFence
            )
            return .block
        }

        if signatures == renderedSegmentSignatures {
            if config.isStreaming {
                applyOpenTables(segments, from: openSegmentStart, upTo: segments.count - 1, config: config)
            }
            updateInPlace(
                segments: segments,
                config: config,
                hasUnclosedCodeFence: hasUnclosedCodeFence,
                streamingTextEdit: streamingTextEdit
            )
            return closesFence ? .block : .append
        } else if config.isStreaming {
            // Streaming structural change: find the common prefix of segment
            // signatures and reuse existing views. Only rebuild the tail that
            // changed (e.g., a code block appeared at the end). This avoids
            // destroying and recreating expensive text views for the prefix.
            incrementalRebuild(
                segments: segments,
                signatures: signatures,
                config: config,
                hasUnclosedCodeFence: hasUnclosedCodeFence,
                openSegmentStart: openSegmentStart
            )
        } else {
            // Non-streaming structural change: full rebuild.
            rebuild(
                segments: segments,
                signatures: signatures,
                config: config,
                hasUnclosedCodeFence: hasUnclosedCodeFence
            )
        }
        return .block
    }

    private func rebuild(
        segments: [FlatSegment],
        signatures: [SegmentSignature],
        config: AssistantMarkdownContentView.Configuration,
        hasUnclosedCodeFence: Bool
    ) {
        reusableVideoViews = [:]
        for (index, signature) in renderedSegmentSignatures.enumerated() {
            if case .video(let reference) = signature, let view = videoViews[index] {
                reusableVideoViews[reference] = view
            }
        }
        clear(preservingVideos: Array(reusableVideoViews.values))

        appendSegmentViews(
            segments: segments,
            in: segments.indices,
            config: config,
            hasUnclosedCodeFence: hasUnclosedCodeFence
        )
        renderedSegmentSignatures = signatures
        renderedBuildContext = SegmentRenderContext(config)
        for leftover in reusableVideoViews.values {
            leftover.prepareForRemoval()
        }
        reusableVideoViews.removeAll()
    }

    private func appendSegmentViews(
        segments: [FlatSegment],
        in indices: Range<Array<FlatSegment>.Index>,
        config: AssistantMarkdownContentView.Configuration,
        hasUnclosedCodeFence: Bool
    ) {
        let palette = config.themeID.palette
        for index in indices {
            appendSegmentView(
                segments[index],
                at: index,
                segmentCount: segments.count,
                config: config,
                palette: palette,
                hasUnclosedCodeFence: hasUnclosedCodeFence
            )
        }
    }

    private func appendSegmentView(
        _ segment: FlatSegment,
        at index: Int,
        segmentCount: Int,
        config: AssistantMarkdownContentView.Configuration,
        palette: ThemePalette,
        hasUnclosedCodeFence: Bool
    ) {
        switch segment {
        case .text(let attributed):
            let textView = makeTextView(palette: palette)
            textView.isSelectable = config.textSelectionEnabled
            textView.attributedText = NSAttributedString(attributed)
            configureSourceLineResolver(textView, sourceLineRange: sourceLineRange(at: index))
            applyStreamingTailCompressionResistance(
                to: textView,
                isStreamingTail: config.isStreaming && index == segmentCount - 1
            )
            stackView.addArrangedSubview(textView)
            textViews[index] = textView

        case .codeBlock(let language, let code):
            let codeView = NativeCodeBlockView()
            let isOpen = isOpenStreamingCodeFence(
                at: index,
                segmentCount: segmentCount,
                isStreaming: config.isStreaming,
                hasUnclosedCodeFence: hasUnclosedCodeFence
            )
            codeView.configureReviewCommentSelection(
                router: config.reviewCommentSelectionRouter,
                sourceContext: assistantCodeBlockSourceContext(
                    language: language,
                    config: config,
                    lineRange: sourceLineRange(at: index)
                )
            )
            codeView.apply(
                language: language,
                code: code,
                palette: palette,
                isOpen: isOpen,
                themeID: config.themeID,
                highlightScheduling: highlightScheduling(isOpen: isOpen, config: config),
                isCompact: config.compactCodeBlocks
            )
            stackView.addArrangedSubview(codeView)
            codeBlockViews[index] = codeView

        case .table(let headers, let rows, let alignments):
            let tableView = NativeTableBlockView()
            tableView.configureReviewCommentSelection(
                router: config.reviewCommentSelectionRouter,
                sourceContext: assistantTableSourceContext(
                    config: config,
                    lineRange: sourceLineRange(at: index)
                )
            )
            tableView.configureResourceReferenceScope(
                serverID: config.resourceAccess.identity.serverID,
                workspaceID: config.resourceAccess.identity.workspaceID
            )
            configureTableChrome(tableView, config: config)
            tableView.apply(headers: headers, rows: rows, alignments: alignments, palette: palette)
            stackView.addArrangedSubview(tableView)
            tableViews[index] = tableView

        case .thematicBreak:
            stackView.addArrangedSubview(makeThematicBreak(palette: palette))

        case .image(let alt, let url, let size):
            let imageView = NativeMarkdownImageView()
            imageView.onDisplayHeightChange = onImageDisplayHeightChange
            imageView.onPreparedGeometry = onImagePreparedGeometry
            imageView.apply(
                url: url,
                alt: alt,
                fetchWorkspaceFile: config.resourceAccess.fetchWorkspaceFile,
                fetchSessionFile: config.resourceAccess.fetchSessionFile,
                fetchHostFile: config.resourceAccess.fetchHostFile,
                displaySize: size,
                renderingMode: config.renderingMode,
                preferredDisplayWidth: preparationWidth,
                preparesForDisplay: preparesImagesForDisplay,
                resourcePressure: config.resourcePressure,
                preparationContext: imagePreparationContext
            )
            stackView.addArrangedSubview(imageView)
            imageViews[index] = imageView

        case .video(let embed):
            let videoView = reusableVideoViews.removeValue(forKey: embed.reference) ?? NativeMarkdownVideoView()
            videoView.onPreparedGeometry = onVideoPreparedGeometry
            videoView.apply(
                embed: embed,
                sourceProvider: config.resourceAccess.makeMarkdownVideoSource,
                renderingMode: config.renderingMode,
                preferredDisplayWidth: preparationWidth,
                sidecarProvider: config.resourceAccess.makeTimedTextSidecar
            )
            videoView.setPlaybackVisible(videoPlaybackVisible)
            stackView.addArrangedSubview(videoView)
            videoViews[index] = videoView

        case .audio(let embed):
            let audioView = NativeMarkdownAudioView()
            audioView.apply(
                embed: embed,
                sourceProvider: config.resourceAccess.makeMarkdownAudioSource,
                audioPlayer: config.resourceAccess.audioPlayer,
                renderingMode: config.renderingMode,
                preferredDisplayWidth: preparationWidth,
                worktreeID: config.resourceAccess.identity.worktreeId,
                sidecarProvider: config.resourceAccess.makeTimedTextSidecar
            )
            stackView.addArrangedSubview(audioView)
            audioViews[index] = audioView

        case .usdz(let embed):
            let usdzView = NativeMarkdownUSDZView()
            usdzView.onPreparedGeometry = onVideoPreparedGeometry
            usdzView.apply(
                embed: embed,
                fileProvider: config.resourceAccess.makeMarkdownUSDZFile,
                renderingMode: config.renderingMode,
                preferredDisplayWidth: preparationWidth
            )
            stackView.addArrangedSubview(usdzView)
            usdzViews[index] = usdzView

        case .mermaidDiagram(let code):
            let mermaidView = NativeMermaidBlockView()
            let isOpen = isOpenStreamingCodeFence(
                at: index,
                segmentCount: segmentCount,
                isStreaming: config.isStreaming,
                hasUnclosedCodeFence: hasUnclosedCodeFence
            )
            mermaidView.configureReviewCommentSelection(
                router: config.reviewCommentSelectionRouter,
                sourceContext: assistantCodeBlockSourceContext(
                    language: "mermaid",
                    config: config,
                    lineRange: sourceLineRange(at: index)
                )
            )
            applyMermaid(
                mermaidView,
                code: code,
                isOpen: isOpen,
                config: config,
                palette: palette
            )
            stackView.addArrangedSubview(mermaidView)
            mermaidViews[index] = mermaidView

        case .geoJSONMap(let data):
            let mapView = NativeGeoJSONBlockView()
            let isOpen = isOpenStreamingCodeFence(
                at: index,
                segmentCount: segmentCount,
                isStreaming: config.isStreaming,
                hasUnclosedCodeFence: hasUnclosedCodeFence
            )
            mapView.configureReviewCommentSelection(
                router: config.reviewCommentSelectionRouter,
                sourceContext: assistantCodeBlockSourceContext(
                    language: data.kind.rawValue,
                    config: config,
                    lineRange: sourceLineRange(at: index)
                )
            )
            applyGeoJSON(
                mapView,
                data: data,
                isOpen: isOpen,
                config: config,
                palette: palette
            )
            stackView.addArrangedSubview(mapView)
            geoJSONViews[index] = mapView

        case .dataTable(let data):
            let tableView = NativeDataTableBlockView()
            applyDataTable(
                tableView,
                data: data,
                isOpen: isOpenStreamingCodeFence(
                    at: index,
                    segmentCount: segmentCount,
                    isStreaming: config.isStreaming,
                    hasUnclosedCodeFence: hasUnclosedCodeFence
                ),
                config: config,
                palette: palette
            )
            stackView.addArrangedSubview(tableView)
            dataTableViews[index] = tableView

        case .layout(let layout):
            // Weak: this applier holds the row. Only it applies the row (the
            // reader rebuilds a row rather than parking it), so it is there
            // whenever the row makes a cell; the plain applier only fills the type.
            let row = MarkdownLayoutRowView(segmentIndex: index) { [weak self] stack in
                guard let self else { return AssistantMarkdownSegmentApplier(stackView: stack, textViewDelegate: nil) }
                return self.makeCellApplier(stack)
            }
            row.apply(
                layout,
                config: config,
                hasUnclosedCodeFence: config.isStreaming && index == segmentCount - 1 && hasUnclosedCodeFence,
                width: preparationWidth
            )
            stackView.addArrangedSubview(row)
            layoutViews[index] = row

        case .vegaLiteChart(let code, let sourceDirectory, let syntax):
            let chartView = NativeVegaLiteBlockView()
            chartView.configureReviewCommentSelection(
                router: config.reviewCommentSelectionRouter,
                sourceContext: assistantCodeBlockSourceContext(
                    language: syntax.language,
                    config: config,
                    lineRange: sourceLineRange(at: index)
                )
            )
            applyVegaLite(
                chartView,
                code: code,
                sourceDirectory: sourceDirectory,
                syntax: syntax,
                isOpen: isOpenStreamingCodeFence(
                    at: index,
                    segmentCount: segmentCount,
                    isStreaming: config.isStreaming,
                    hasUnclosedCodeFence: hasUnclosedCodeFence
                ),
                config: config,
                palette: palette
            )
            stackView.addArrangedSubview(chartView)
            vegaLiteViews[index] = chartView

        case .latexBlock(let code):
            let latexView = NativeLatexBlockView()
            let isOpen = isOpenStreamingCodeFence(
                at: index,
                segmentCount: segmentCount,
                isStreaming: config.isStreaming,
                hasUnclosedCodeFence: hasUnclosedCodeFence
            )
            latexView.configureReviewCommentSelection(
                router: config.reviewCommentSelectionRouter,
                sourceContext: assistantCodeBlockSourceContext(
                    language: "latex",
                    config: config,
                    lineRange: sourceLineRange(at: index)
                )
            )
            applyLatex(
                latexView,
                code: code,
                isOpen: isOpen,
                config: config,
                palette: palette
            )
            stackView.addArrangedSubview(latexView)
            latexViews[index] = latexView
        }
    }

    private func isOpenStreamingCodeFence(
        at index: Int,
        segmentCount: Int,
        isStreaming: Bool,
        hasUnclosedCodeFence: Bool
    ) -> Bool {
        isStreaming && index == segmentCount - 1 && hasUnclosedCodeFence
    }

    /// Streaming-aware structural rebuild that reuses views for unchanged
    /// prefix segments. The previous last segment is rebuilt when it is a
    /// mutable tail (text or an open fence) whose content can change as a new
    /// block appears. Finished tables, images, and videos stay mounted.
    private func incrementalRebuild(
        segments: [FlatSegment],
        signatures: [SegmentSignature],
        config: AssistantMarkdownContentView.Configuration,
        hasUnclosedCodeFence: Bool,
        openSegmentStart: Int
    ) {
        chunkSettleAnimator.cancelAndSnap()
        let oldSigs = renderedSegmentSignatures

        // Find the common prefix length.
        var commonPrefix = 0
        let minLen = min(oldSigs.count, signatures.count)
        while commonPrefix < minLen && oldSigs[commonPrefix] == signatures[commonPrefix] {
            commonPrefix += 1
        }

        // Adjacent-text merge can leave a pipe header in the last `.text`
        // while the new segments are `.text` + `.table`. Open fences also
        // need a remount when a following block closes them. Do not remount
        // a finished table, image, or video just because prose follows.
        if let lastOld = oldSigs.last, lastOld.isMutableStreamingTail {
            commonPrefix = min(commonPrefix, oldSigs.count - 1)
        }

        // If no common prefix, fall back to full rebuild.
        guard commonPrefix > 0 else {
            rebuild(
                segments: segments,
                signatures: signatures,
                config: config,
                hasUnclosedCodeFence: hasUnclosedCodeFence
            )
            return
        }

        // A table kept as a view here may still have gained rows: the old tail,
        // which the flush that started the next block may have finished, and
        // any table still open. Once frozen a table is not applied again until
        // the message settles, so its rows and "Show N more rows" would lag.
        applyOpenTables(segments, from: min(oldSigs.count - 1, openSegmentStart), upTo: commonPrefix, config: config)

        // Earlier prefix views are already configured. Skip re-assigning them.
        // incrementalRebuild is only called during streaming; non-streaming
        // structural changes use full rebuild.

        // Remove extra views beyond the common prefix.
        while stackView.arrangedSubviews.count > commonPrefix {
            guard let view = stackView.arrangedSubviews.last else { break }
            if let video = view as? NativeMarkdownVideoView {
                video.prepareForRemoval()
            }
            if let audio = view as? NativeMarkdownAudioView {
                audio.prepareForRemoval()
            }
            if let usdz = view as? NativeMarkdownUSDZView {
                usdz.prepareForRemoval()
            }
            if let row = view as? MarkdownLayoutRowView {
                row.prepareForRemoval()
            }
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        // Remove stale references for indices >= commonPrefix.
        for index in commonPrefix ..< max(oldSigs.count, signatures.count) {
            textViews.removeValue(forKey: index)
            codeBlockViews.removeValue(forKey: index)
            tableViews.removeValue(forKey: index)
            imageViews.removeValue(forKey: index)
            videoViews.removeValue(forKey: index)
            audioViews.removeValue(forKey: index)
            usdzViews.removeValue(forKey: index)
            mermaidViews.removeValue(forKey: index)
            geoJSONViews.removeValue(forKey: index)
            vegaLiteViews.removeValue(forKey: index)
            dataTableViews.removeValue(forKey: index)
            layoutViews.removeValue(forKey: index)
            latexViews.removeValue(forKey: index)
        }

        // Build and append new tail views.
        appendSegmentViews(
            segments: segments,
            in: commonPrefix ..< segments.count,
            config: config,
            hasUnclosedCodeFence: hasUnclosedCodeFence
        )

        renderedSegmentSignatures = signatures

        ToolTimelineRowPresentationHelpers.invalidateEnclosingStreamingHeightCache(startingAt: stackView)
    }

    /// Applies the tables in `start ..< end` that already have views: a table
    /// among the open blocks can gain rows while a later segment is the
    /// streaming tail. `NativeTableBlockView.apply` returns early when nothing
    /// changed.
    private func applyOpenTables(
        _ segments: [FlatSegment],
        from start: Int,
        upTo end: Int,
        config: AssistantMarkdownContentView.Configuration
    ) {
        for index in max(0, start) ..< max(max(0, start), min(end, segments.count)) {
            guard case .table(let headers, let rows, let alignments) = segments[index], let tableView = tableViews[index] else { continue }
            configureTableChrome(tableView, config: config)
            tableView.apply(headers: headers, rows: rows, alignments: alignments, palette: config.themeID.palette)
        }
    }

    private func updateInPlace(
        segments: [FlatSegment],
        config: AssistantMarkdownContentView.Configuration,
        hasUnclosedCodeFence: Bool,
        streamingTextEdit: StreamingTextEdit?
    ) {
        let lastTextIndex = segments.lastIndex(where: { if case .text = $0 { return true } else { return false } })

        if config.isStreaming,
           let lastTextIndex,
           lastTextIndex == segments.count - 1,
           case .text(let attributed) = segments[lastTextIndex],
           let textView = textViews[lastTextIndex] {
            configureSourceLineResolver(textView, sourceLineRange: sourceLineRange(at: lastTextIndex))
            applyStreamingTailCompressionResistance(to: textView, isStreamingTail: true)
            updateStreamingTextTail(
                attributed,
                in: textView,
                edit: streamingTextEdit
            )
            return
        }

        let palette = config.themeID.palette

        for (index, segment) in segments.enumerated() {
            // During streaming, only the last segment can change. Frozen prefix
            // tables, mermaid, LaTeX, images, and videos must not be re-applied
            // on every 50ms flush.
            if config.isStreaming && index != segments.count - 1 {
                continue
            }
            let isStreamingTail = config.isStreaming && index == lastTextIndex

            switch segment {
            case .text(let attributed):
                if let textView = textViews[index] {
                    configureSourceLineResolver(textView, sourceLineRange: sourceLineRange(at: index))
                    applyStreamingTailCompressionResistance(
                        to: textView,
                        isStreamingTail: isStreamingTail && index == segments.count - 1
                    )
                    if !config.isStreaming || isStreamingTail {
                        // Skip isSelectable during streaming when unchanged — UITextView
                        // does internal state work on assignment even if value is identical.
                        if !config.isStreaming || textView.isSelectable != config.textSelectionEnabled {
                            textView.isSelectable = config.textSelectionEnabled
                        }

                        if isStreamingTail {
                            updateStreamingTextTail(
                                attributed,
                                in: textView,
                                edit: streamingTextEdit
                            )
                        } else {
                            // Non-streaming: re-enable data detectors if they were disabled
                            // during streaming, then do full replacement.
                            if textView.dataDetectorTypes != [.link] {
                                textView.dataDetectorTypes = [.link]
                            }
                            let attrText = NSAttributedString(attributed)
                            textView.attributedText = attrText
                                            refreshTextViewLayoutAfterContentChange(textView)
                        }
                    }
                }

            case .codeBlock(let language, let code):
                if let codeView = codeBlockViews[index] {
                    let isOpen = config.isStreaming
                        && index == segments.count - 1
                        && hasUnclosedCodeFence
                    if !config.isStreaming || isOpen {
                        codeView.configureReviewCommentSelection(
                            router: config.reviewCommentSelectionRouter,
                            sourceContext: assistantCodeBlockSourceContext(
                                language: language,
                                config: config,
                                lineRange: sourceLineRange(at: index)
                            )
                        )
                        codeView.apply(
                            language: language,
                            code: code,
                            palette: palette,
                            isOpen: isOpen,
                            themeID: config.themeID,
                            highlightScheduling: highlightScheduling(isOpen: isOpen, config: config),
                            isCompact: config.compactCodeBlocks
                        )
                        if isOpen {
                            ToolTimelineRowPresentationHelpers.invalidateEnclosingStreamingHeightCache(startingAt: codeView)
                        }
                    }
                }

            case .table(let headers, let rows, let alignments):
                if let tableView = tableViews[index] {
                    #if DEBUG
                    debugInPlaceTableApplyCountForTesting += 1
                    #endif
                    tableView.configureReviewCommentSelection(
                        router: config.reviewCommentSelectionRouter,
                        sourceContext: assistantTableSourceContext(
                            config: config,
                            lineRange: sourceLineRange(at: index)
                        )
                    )
                    tableView.configureResourceReferenceScope(
                        serverID: config.resourceAccess.identity.serverID,
                        workspaceID: config.resourceAccess.identity.workspaceID
                    )
                    configureTableChrome(tableView, config: config)
                    tableView.apply(headers: headers, rows: rows, alignments: alignments, palette: palette)
                }

            case .thematicBreak:
                break

            case .image(let alt, let url, let size):
                // Image views manage their own load lifecycle — nothing to diff in-place.
                if let imageView = imageViews[index] {
                    imageView.onDisplayHeightChange = onImageDisplayHeightChange
                    imageView.onPreparedGeometry = onImagePreparedGeometry
                    imageView.apply(
                        url: url,
                        alt: alt,
                        fetchWorkspaceFile: config.resourceAccess.fetchWorkspaceFile,
                        fetchSessionFile: config.resourceAccess.fetchSessionFile,
                        fetchHostFile: config.resourceAccess.fetchHostFile,
                        displaySize: size,
                        renderingMode: config.renderingMode,
                        preferredDisplayWidth: preparationWidth,
                        preparesForDisplay: preparesImagesForDisplay,
                        resourcePressure: config.resourcePressure,
                        preparationContext: imagePreparationContext
                    )
                }

            case .video(let embed):
                videoViews[index]?.onPreparedGeometry = onVideoPreparedGeometry
                videoViews[index]?.apply(
                    embed: embed,
                    sourceProvider: config.resourceAccess.makeMarkdownVideoSource,
                    renderingMode: config.renderingMode,
                    preferredDisplayWidth: preparationWidth,
                    sidecarProvider: config.resourceAccess.makeTimedTextSidecar
                )
                videoViews[index]?.setPlaybackVisible(videoPlaybackVisible)

            case .audio(let embed):
                audioViews[index]?.apply(
                    embed: embed,
                    sourceProvider: config.resourceAccess.makeMarkdownAudioSource,
                    audioPlayer: config.resourceAccess.audioPlayer,
                    renderingMode: config.renderingMode,
                    preferredDisplayWidth: preparationWidth,
                    worktreeID: config.resourceAccess.identity.worktreeId,
                    sidecarProvider: config.resourceAccess.makeTimedTextSidecar
                )

            case .usdz(let embed):
                usdzViews[index]?.onPreparedGeometry = onVideoPreparedGeometry
                usdzViews[index]?.apply(
                    embed: embed,
                    fileProvider: config.resourceAccess.makeMarkdownUSDZFile,
                    renderingMode: config.renderingMode,
                    preferredDisplayWidth: preparationWidth
                )

            case .geoJSONMap(let data):
                if let mapView = geoJSONViews[index] {
                    let isOpen = config.isStreaming
                        && index == segments.count - 1
                        && hasUnclosedCodeFence
                    mapView.configureReviewCommentSelection(
                        router: config.reviewCommentSelectionRouter,
                        sourceContext: assistantCodeBlockSourceContext(
                            language: data.kind.rawValue,
                            config: config,
                            lineRange: sourceLineRange(at: index)
                        )
                    )
                    applyGeoJSON(
                        mapView,
                        data: data,
                        isOpen: isOpen,
                        config: config,
                        palette: palette
                    )
                }

            case .dataTable(let data):
                if let tableView = dataTableViews[index] {
                    applyDataTable(
                        tableView,
                        data: data,
                        isOpen: config.isStreaming && index == segments.count - 1 && hasUnclosedCodeFence,
                        config: config,
                        palette: palette
                    )
                }

            case .layout(let layout):
                layoutViews[index]?.apply(
                    layout,
                    config: config,
                    hasUnclosedCodeFence: config.isStreaming && index == segments.count - 1 && hasUnclosedCodeFence,
                    width: preparationWidth
                )

            case .vegaLiteChart(let code, let sourceDirectory, let syntax):
                if let chartView = vegaLiteViews[index] {
                    applyVegaLite(
                        chartView,
                        code: code,
                        sourceDirectory: sourceDirectory,
                        syntax: syntax,
                        isOpen: config.isStreaming && index == segments.count - 1 && hasUnclosedCodeFence,
                        config: config,
                        palette: palette
                    )
                }

            case .mermaidDiagram(let code):
                if let mermaidView = mermaidViews[index] {
                    #if DEBUG
                    debugInPlaceMermaidApplyCountForTesting += 1
                    #endif
                    let isOpen = config.isStreaming
                        && index == segments.count - 1
                        && hasUnclosedCodeFence
                    mermaidView.configureReviewCommentSelection(
                        router: config.reviewCommentSelectionRouter,
                        sourceContext: assistantCodeBlockSourceContext(
                            language: "mermaid",
                            config: config,
                            lineRange: sourceLineRange(at: index)
                        )
                    )
                    applyMermaid(
                        mermaidView,
                        code: code,
                        isOpen: isOpen,
                        config: config,
                        palette: palette,
                        invalidateStreamingHeightOnCode: true
                    )
                }

            case .latexBlock(let code):
                if let latexView = latexViews[index] {
                    let isOpen = config.isStreaming
                        && index == segments.count - 1
                        && hasUnclosedCodeFence
                    latexView.configureReviewCommentSelection(
                        router: config.reviewCommentSelectionRouter,
                        sourceContext: assistantCodeBlockSourceContext(
                            language: "latex",
                            config: config,
                            lineRange: sourceLineRange(at: index)
                        )
                    )
                    applyLatex(
                        latexView,
                        code: code,
                        isOpen: isOpen,
                        config: config,
                        palette: palette,
                        invalidateStreamingHeightOnCode: true
                    )
                }
            }
        }
    }

    /// Edits only what `edit` says changed: the segment source's proof that
    /// the first `unchangedUTF16Length` characters are the previous tick's,
    /// attributes included. A plain append replaces nothing; a tick that
    /// restyled the open tail (a closing span, a setext underline) replaces
    /// only that tail. Without the proof, or when the view no longer shows
    /// the previous tick's text (a tick built but not applied, a reused cell),
    /// the whole text is replaced: a stale style is never kept.
    private func updateStreamingTextTail(
        _ attributed: AttributedString,
        in textView: BaselineSafeTextView,
        edit: StreamingTextEdit?
    ) {
        // Disable data detectors during streaming to avoid O(n) text
        // scanning on every textStorage change. Data detection runs
        // against the ENTIRE text content on each modification, which
        // is increasingly expensive as the response grows. Detectors
        // are re-enabled when streaming ends (next non-streaming apply).
        if !textView.dataDetectorTypes.isEmpty {
            textView.dataDetectorTypes = []
        }
        // Convert only the changed suffix to NSAttributedString. Boxing the
        // whole tail on every 50ms tick is the cost this path avoids.
        guard let edit,
              textView.textStorage.length == edit.previousUTF16Length,
              let replacement = StreamingMarkdownDelta.nsAttributedSuffix(
                  attributed,
                  afterUTF16Offset: edit.unchangedUTF16Length
              )
        else {
            replaceStreamingText(attributed, in: textView)
            return
        }
        let replacedRange = NSRange(
            location: edit.unchangedUTF16Length,
            length: edit.previousUTF16Length - edit.unchangedUTF16Length
        )
        guard replacedRange.length > 0 || replacement.length > 0 else { return }
        #if DEBUG
        debugStreamingDeltaNSConversionCountForTesting += 1
        if replacedRange.length > 0 {
            debugStreamingPartialReplaceCountForTesting += 1
        }
        #endif

        chunkSettleAnimator.cancelAndSnap()
        editStreamingText(in: textView, replacing: replacedRange, with: replacement)
        refreshTextViewLayoutAfterContentChange(textView)
        // Only what lies past the old text is new to the reader and fades in;
        // a restyled stretch they already saw stays put.
        let newLength = edit.unchangedUTF16Length + replacement.length
        let appendedRange = NSRange(
            location: min(edit.previousUTF16Length, newLength),
            length: max(0, newLength - edit.previousUTF16Length)
        )
        // Layout the appended range (chunk fade) plus the on-screen runway.
        // `layoutIfNeeded()` grows the text view inside a stale
        // collection-view frame between self-sizing passes.
        layoutStreamingText(in: textView, appendedRange: appendedRange)
        guard appendedRange.length > 0 else { return }
        let appendedInReplacement = NSRange(
            location: edit.previousUTF16Length - edit.unchangedUTF16Length,
            length: appendedRange.length
        )
        chunkSettleAnimator.animateAppendedRange(
            appendedRange,
            attributedText: appendedInReplacement.location == 0
                ? replacement
                : replacement.attributedSubstring(from: appendedInReplacement),
            in: textView
        )
    }

    private func replaceStreamingText(
        _ attributed: AttributedString,
        in textView: BaselineSafeTextView
    ) {
        chunkSettleAnimator.cancelAndSnap()
        let fullNS = NSAttributedString(attributed)
        #if DEBUG
        debugStreamingFullNSConversionCountForTesting += 1
        #endif
        textView.attributedText = fullNS
        refreshTextViewLayoutAfterContentChange(textView)
    }

    private func editStreamingText(
        in textView: BaselineSafeTextView,
        replacing range: NSRange,
        with replacement: NSAttributedString
    ) {
        if let contentStorage = textView.textLayoutManager?.textContentManager as? NSTextContentStorage,
           let storage = contentStorage.textStorage {
            contentStorage.performEditingTransaction(for: storage) {
                storage.replaceCharacters(in: range, with: replacement)
            }
            return
        }

        textView.textStorage.beginEditing()
        textView.textStorage.replaceCharacters(in: range, with: replacement)
        textView.textStorage.endEditing()
    }

    private func layoutStreamingText(
        in textView: UITextView,
        appendedRange: NSRange
    ) {
        guard let layoutManager = textView.textLayoutManager else { return }

        if let textRange = Self.textKitRange(appendedRange, in: layoutManager) {
            ensureStreamingLayout(layoutManager, for: textRange)
        }

        if let visible = Self.visibleRunwayRect(in: textView),
           visible.width > 0.5, visible.height > 0.5 {
            ensureStreamingLayout(layoutManager, for: visible)
        }
    }

    private func ensureStreamingLayout(
        _ layoutManager: NSTextLayoutManager,
        for range: NSTextRange
    ) {
        layoutManager.ensureLayout(for: range)
        #if DEBUG
        if range.isEqual(to: layoutManager.documentRange) {
            debugStreamingDocumentLayoutCount += 1
        } else {
            debugStreamingPartialLayoutCountForTesting += 1
        }
        #endif
    }

    private func ensureStreamingLayout(
        _ layoutManager: NSTextLayoutManager,
        for rect: CGRect
    ) {
        layoutManager.ensureLayout(for: rect)
        #if DEBUG
        debugStreamingPartialLayoutCountForTesting += 1
        #endif
    }

    private static func textKitRange(
        _ range: NSRange,
        in layoutManager: NSTextLayoutManager
    ) -> NSTextRange? {
        guard range.location >= 0, range.length >= 0,
              let contentStorage = layoutManager.textContentManager as? NSTextContentStorage else {
            return nil
        }
        let documentStart = contentStorage.documentRange.location
        guard let start = contentStorage.location(documentStart, offsetBy: range.location),
              let end = contentStorage.location(start, offsetBy: range.length) else {
            return nil
        }
        return NSTextRange(location: start, end: end)
    }

    private static func visibleRunwayRect(in textView: UITextView) -> CGRect? {
        let visibleInText: CGRect
        if let clip = enclosingClipView(of: textView) {
            visibleInText = textView.convert(clip.bounds, from: clip)
        } else if let window = textView.window {
            visibleInText = textView.convert(window.bounds, from: window)
        } else if textView.bounds.height > 1 {
            visibleInText = textView.bounds
        } else {
            return nil
        }

        return visibleInText.insetBy(dx: 0, dy: -streamingLayoutRunway)
    }

    private static func enclosingClipView(of view: UIView) -> UIView? {
        var current: UIView? = view.superview
        while let candidate = current {
            if candidate is UICollectionView || candidate is UIScrollView {
                return candidate
            }
            current = candidate.superview
        }
        return nil
    }

    private func makeTextView(palette: ThemePalette) -> BaselineSafeTextView {
        let textView = BaselineSafeTextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.isScrollingOnlyForSizing = sizesTextBlocks
        textView.alwaysBounceVertical = false
        textView.alwaysBounceHorizontal = false
        textView.bounces = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.adjustsFontForContentSizeCategory = true
        textView.dataDetectorTypes = [.link]
        textView.textColor = palette.ui.fg
        textView.font = AppFont.messageBody
        textView.tintColor = palette.ui.blue
        // Underlines live on the link runs (see `MarkdownText`) so file links
        // can omit them; an underline here would cover every link.
        textView.linkTextAttributes = [
            .foregroundColor: palette.ui.blue,
        ]
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.delegate = textViewDelegate
        return textView
    }

    private func refreshTextViewLayoutAfterContentChange(_ textView: UITextView) {
        textView.invalidateIntrinsicContentSize()
        textView.setNeedsLayout()
        stackView.setNeedsLayout()
        stackView.superview?.setNeedsLayout()
    }

    /// While streaming, `SafeSizingCell` throttles self-sizing passes so the
    /// cell height stays fixed briefly as tail text grows. Keep the growing
    /// tail slightly more compressible than frozen prefix segments so Auto
    /// Layout clips the tail at the bottom instead of compressing earlier
    /// paragraphs and pulling headings upward.
    private func applyStreamingTailCompressionResistance(
        to textView: BaselineSafeTextView,
        isStreamingTail: Bool
    ) {
        let priority = isStreamingTail
            ? UILayoutPriority(UILayoutPriority.defaultHigh.rawValue - 1)
            : .defaultHigh
        textView.setContentCompressionResistancePriority(priority, for: .vertical)
    }

    private func sourceLineRange(at index: Int) -> ClosedRange<Int>? {
        sourceLineRanges.indices.contains(index) ? sourceLineRanges[index] : nil
    }

    private func configureSourceLineResolver(
        _ textView: BaselineSafeTextView,
        sourceLineRange: ClosedRange<Int>?
    ) {
        textView.taskControlHandler = taskControlHandler
        textView.reviewCommentSourceLineRangeResolver = { [weak textView] range in
            guard let sourceLineRange else { return nil }
            guard let textView else { return sourceLineRange }
            let text = textView.attributedText?.string ?? textView.text ?? ""
            guard let localRange = ReviewCommentSelectionEditMenuSupport.textLineRange(in: text, range: range) else {
                return sourceLineRange
            }
            return ReviewCommentSelectionEditMenuSupport.offsetLineRange(localRange, from: sourceLineRange)
        }
    }

    private func nestedBlockSurface(
        base: ReviewCommentSourceContext,
        fallback: ReviewCommentSurfaceKind
    ) -> ReviewCommentSurfaceKind {
        // Full-screen and expanded readers decide inline composer behavior from
        // their surface. Keep that surface for nested blocks rendered by the
        // shared markdown renderer; timeline markdown keeps block-specific tags.
        base.surface.usesInlineCommentWidget ? base.surface : fallback
    }

    private func assistantCodeBlockSourceContext(
        language: String?,
        config: AssistantMarkdownContentView.Configuration,
        lineRange: ClosedRange<Int>?
    ) -> ReviewCommentSourceContext? {
        guard let base = config.reviewCommentSourceContext else { return nil }
        let surface = nestedBlockSurface(base: base, fallback: .assistantCodeBlock)
        return ReviewCommentSourceContext(
            sessionId: base.sessionId,
            surface: surface,
            sourceLabel: base.sourceLabel,
            filePath: base.filePath,
            lineRange: lineRange ?? base.lineRange,
            languageHint: language,
            timelineItemId: base.timelineItemId
        )
    }

    private func assistantTableSourceContext(
        config: AssistantMarkdownContentView.Configuration,
        lineRange: ClosedRange<Int>?
    ) -> ReviewCommentSourceContext? {
        guard let base = config.reviewCommentSourceContext else { return nil }
        let surface = nestedBlockSurface(base: base, fallback: .assistantTable)
        return ReviewCommentSourceContext(
            sessionId: base.sessionId,
            surface: surface,
            sourceLabel: base.sourceLabel,
            filePath: base.filePath,
            lineRange: lineRange ?? base.lineRange,
            languageHint: base.languageHint,
            timelineItemId: base.timelineItemId
        )
    }

    private func makeThematicBreak(palette: ThemePalette) -> UIView {
        let hr = UIView()
        hr.backgroundColor = palette.ui.mdHr.withAlphaComponent(0.6)
        hr.translatesAutoresizingMaskIntoConstraints = false
        hr.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return hr
    }

    private func applyGeoJSON(
        _ mapView: NativeGeoJSONBlockView,
        data: MarkdownDataBlock,
        isOpen: Bool,
        config: AssistantMarkdownContentView.Configuration,
        palette: ThemePalette
    ) {
        let categories = VegaLiteChartLoader.linkedColumns(in: config.content).categories
        // An export captures a still of the map it prepared: a live map has no
        // tiles to draw off screen and captures as an empty box.
        let stillWidth = config.renderingMode == .export ? preparationWidth ?? 0 : nil
        switch data {
        case .fence(let kind, let code):
            if isOpen {
                mapView.applyAsCode(language: kind.rawValue, code: code, palette: palette, isOpen: true)
                return
            }
            let mapKind: GeoJSONViewerPlan.Kind = kind == .topojson ? .topojson : .geojson
            if let stillWidth, mapView.applyAsStill(code: code, kind: mapKind, width: stillWidth) { return }
            mapView.applyAsMap(code: code, kind: mapKind, categories: categories, palette: palette)
        case .file(let embed):
            mapView.applyAsMap(
                file: embed,
                access: config.resourceAccess,
                categories: categories,
                palette: palette,
                stillWidth: stillWidth
            )
        }
    }

    private func applyDataTable(
        _ tableView: NativeDataTableBlockView,
        data: MarkdownDataBlock,
        isOpen: Bool,
        config: AssistantMarkdownContentView.Configuration,
        palette: ThemePalette
    ) {
        if isOpen, case .fence(let kind, let code) = data {
            tableView.applyAsCode(code: code, language: kind.rawValue, palette: palette, isOpen: true)
            return
        }
        tableView.applyAsTable(
            data,
            access: config.resourceAccess,
            categories: VegaLiteChartLoader.linkedColumns(in: config.content).categories,
            palette: palette
        )
    }

    private func applyVegaLite(
        _ chartView: NativeVegaLiteBlockView,
        code: String,
        sourceDirectory: String?,
        syntax: VegaLiteChartSyntax,
        isOpen: Bool,
        config: AssistantMarkdownContentView.Configuration,
        palette: ThemePalette
    ) {
        guard !isOpen else {
            chartView.applyAsCode(code: code, language: syntax.language, palette: palette, isOpen: true)
            return
        }
        chartView.applyAsChart(
            code: code,
            source: VegaLiteChartLoader.Source(
                resourceAccess: config.resourceAccess,
                sourceDirectory: sourceDirectory,
                syntax: syntax
            ),
            palette: palette,
            categoryColors: VegaLiteChartLoader.categoryColors(in: config.content),
            // A chat bubble caps a tall chart; a note shows it whole.
            maxHeight: config.renderingMode == .live
                ? VegaLiteInlinePresentation.chatMaxHeight : VegaLiteInlinePresentation.noteMaxHeight,
            availableWidth: preparationWidth,
            drawsSynchronously: config.renderingMode.rendersHeightChangingBlocksSynchronously
        )
    }

    private func applyMermaid(
        _ mermaidView: NativeMermaidBlockView,
        code: String,
        isOpen: Bool,
        config: AssistantMarkdownContentView.Configuration,
        palette: ThemePalette,
        invalidateStreamingHeightOnCode: Bool = false
    ) {
        if isOpen {
            mermaidView.applyAsCode(language: "mermaid", code: code, palette: palette, isOpen: true)
            if invalidateStreamingHeightOnCode {
                ToolTimelineRowPresentationHelpers.invalidateEnclosingStreamingHeightCache(startingAt: mermaidView)
            }
            return
        }

        switch config.decorativeDecision(for: .mermaidDiagram) {
        case .allow, .reducedDetail:
            if config.renderingMode.rendersHeightChangingBlocksSynchronously {
                mermaidView.applyAsDiagramSync(code: code, palette: palette, availableWidth: preparationWidth)
            } else {
                mermaidView.applyAsDiagram(code: code, palette: palette, availableWidth: preparationWidth)
            }
        case .deferToPlain, .refuse:
            if mermaidView.isDisplayingRenderedDiagram {
                return
            }
            mermaidView.applyAsCode(language: "mermaid", code: code, palette: palette, isOpen: false)
        }
    }

    private func applyLatex(
        _ latexView: NativeLatexBlockView,
        code: String,
        isOpen: Bool,
        config: AssistantMarkdownContentView.Configuration,
        palette: ThemePalette,
        invalidateStreamingHeightOnCode: Bool = false
    ) {
        if isOpen {
            latexView.applyAsCode(language: "latex", code: code, palette: palette, isOpen: true)
            if invalidateStreamingHeightOnCode {
                ToolTimelineRowPresentationHelpers.invalidateEnclosingStreamingHeightCache(startingAt: latexView)
            }
            return
        }

        switch config.decorativeDecision(for: .latexDiagram) {
        case .allow, .reducedDetail:
            let textScale = config.readerPreferences?.textScale ?? 1
            if config.renderingMode.rendersHeightChangingBlocksSynchronously {
                latexView.applyAsFormulaSync(
                    code: code,
                    palette: palette,
                    availableWidth: preparationWidth,
                    textScale: textScale
                )
            } else {
                latexView.applyAsFormula(
                    code: code,
                    palette: palette,
                    availableWidth: preparationWidth,
                    textScale: textScale
                )
            }
        case .deferToPlain, .refuse:
            if latexView.isDisplayingRenderedFormula {
                return
            }
            latexView.applyAsCode(language: "latex", code: code, palette: palette, isOpen: false)
        }
    }

    private func highlightScheduling(
        isOpen: Bool,
        config: AssistantMarkdownContentView.Configuration
    ) -> NativeCodeBlockView.HighlightScheduling {
        guard !isOpen, config.decorativeDecision(for: .syntaxHighlight) == .allow else {
            return .none
        }
        return config.renderingMode == .export ? .synchronous : .asynchronous
    }
}

#if DEBUG
extension AssistantMarkdownSegmentApplier {
    var debugActiveChunkRangeForTesting: NSRange? {
        chunkSettleAnimator.activeRangeForTesting
    }

    func debugRenderingAlphaForTesting(at offset: Int) -> CGFloat? {
        chunkSettleAnimator.renderingAlphaForTesting(at: offset)
    }

    var debugCancelSnapAlphaForTesting: CGFloat? {
        chunkSettleAnimator.lastCancelSnapAlphaForTesting
    }

    func debugTextContentStorageIdentifierForTesting() -> ObjectIdentifier? {
        guard let index = textViews.keys.max(),
              let textView = textViews[index],
              let storage = textView.textLayoutManager?.textContentManager as? NSTextContentStorage else {
            return nil
        }
        return ObjectIdentifier(storage)
    }

    static var highlightDelayForTesting: Duration? {
        get { NativeCodeBlockView.highlightDelayForTesting }
        set { NativeCodeBlockView.highlightDelayForTesting = newValue }
    }

    var debugHighlightWorkCountForTesting: Int {
        codeBlockViews.values.reduce(0) { $0 + $1.debugHighlightWorkCountForTesting }
    }

    func debugClearHighlightTasksForTesting() {
        for view in codeBlockViews.values {
            view.debugCancelHighlightTaskForTesting()
        }
    }
}
#endif

private struct SegmentRenderContext: Equatable {
    let themeID: ThemeID
    let serverID: String?
    let workspaceID: String?
    let sessionID: String?
    let serverBaseURL: URL?
    let sourceDirectory: String?
    let worktreeId: String?

    init(_ config: AssistantMarkdownContentView.Configuration) {
        themeID = config.themeID
        let identity = config.resourceAccess.identity
        serverID = identity.serverID
        workspaceID = identity.workspaceID
        sessionID = identity.sessionID
        serverBaseURL = identity.serverBaseURL
        sourceDirectory = config.sourceDirectory
        worktreeId = identity.worktreeId
    }
}

private enum SegmentSignature: Equatable {
    case text
    case codeBlock
    case table
    case thematicBreak
    case image(url: URL, size: MarkdownEmbedSize?)
    case video(reference: ResourceReference)
    case audio(reference: ResourceReference)
    case usdz(reference: ResourceReference)
    case mermaidDiagram
    case geoJSONMap
    case vegaLiteChart
    case dataTable
    case layout
    case latexBlock

    /// Streaming tail whose rendered content can change when a later block appears.
    var isMutableStreamingTail: Bool {
        switch self {
        case .text, .codeBlock, .mermaidDiagram, .geoJSONMap, .vegaLiteChart, .dataTable, .layout, .latexBlock:
            true
        case .table, .thematicBreak, .image, .video, .audio, .usdz:
            false
        }
    }

    init(_ segment: FlatSegment) {
        switch segment {
        case .text:
            self = .text
        case .codeBlock:
            self = .codeBlock
        case .table:
            self = .table
        case .thematicBreak:
            self = .thematicBreak
        case .image(_, let url, let size):
            self = .image(url: url, size: size)
        case .video(let embed):
            self = .video(reference: embed.reference)
        case .audio(let embed):
            self = .audio(reference: embed.reference)
        case .usdz(let embed):
            self = .usdz(reference: embed.reference)
        case .mermaidDiagram:
            self = .mermaidDiagram
        case .geoJSONMap:
            self = .geoJSONMap
        case .vegaLiteChart:
            self = .vegaLiteChart
        case .dataTable:
            self = .dataTable
        case .layout:
            self = .layout
        case .latexBlock:
            self = .latexBlock
        }
    }
}
