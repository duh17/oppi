import UIKit

// MARK: - Rendering Mode

/// Controls how async content (mermaid diagrams, syntax highlighting, images)
/// is rendered in the markdown pipeline.
///
/// The same `AssistantMarkdownContentView` is used for both live chat display
/// and static export (image/PDF). Live mode dispatches expensive work to
/// background threads for scroll performance. Export mode renders everything
/// synchronously so the view is complete before snapshotting.
enum ContentRenderingMode: Equatable, Sendable {
    /// Async rendering for live display. Mermaid renders on background thread,
    /// syntax highlighting is scheduled, images load via URLSession.
    case live

    /// Static full-screen reader documents. Height-changing blocks (LaTeX,
    /// Mermaid) render synchronously so self-sizing cells measure their final
    /// height on the first pass — a later async resize would invalidate the
    /// reader's collection layout without a viewport anchor and visibly shift
    /// the scroll position. Images still load asynchronously like `.live`.
    case staticReader

    /// Synchronous rendering for export/snapshot. All content renders on the
    /// current thread so `view.layer.render(in:)` captures complete output.
    case export

    /// Whether block renderers that change their own height (LaTeX formulas,
    /// Mermaid diagrams) must finish synchronously before cell self-sizing.
    var rendersHeightChangingBlocksSynchronously: Bool {
        self == .staticReader || self == .export
    }
}

// MARK: - Native Markdown Content View

/// Native UIKit markdown renderer for assistant messages.
///
/// `AssistantMarkdownContentView` is now a thin coordinator over three layers:
/// - `AssistantMarkdownSegmentSource` builds `FlatSegment` arrays from markdown.
/// - `AssistantMarkdownSegmentApplier` maps those segments onto reusable UIKit views.
/// - `NativeCodeBlockView` owns fence highlight scheduling; `NativeTableBlockView` renders tables.
final class AssistantMarkdownContentView: UIView {
    struct Configuration: Equatable {
        let content: String
        let isStreaming: Bool
        let themeID: ThemeID
        let textSelectionEnabled: Bool
        let reviewCommentSelectionRouter: ReviewCommentSelectionRouter?
        let reviewCommentSourceContext: ReviewCommentSourceContext?
        /// Bound source identity and resource providers. Only the identity takes part
        /// in equality: a fresh provider set with the same identity must not re-render,
        /// yet every apply hands the newest providers to the segment views it builds.
        private(set) var resourceAccess: MarkdownResourceAccess
        /// Path of the source markdown file in the workspace (e.g. "docs/readme.md").
        /// Used to resolve relative image paths against the file's directory.
        let sourceFilePath: String?
        /// Optional source line focus used by full-screen anchored file readers.
        let lineAnchor: SourceLineAnchor?

        /// Directory containing the source file, derived from `sourceFilePath`.
        /// e.g. "docs/readme.md" → "docs", "readme.md" → nil
        var sourceDirectory: String? {
            resourceAccess.identity.documentFolder(fromFilePath: sourceFilePath)
        }
        /// Runway completion generation. It changes only to make an existing
        /// content view consume a newly prepared identity-keyed artifact.
        let preparationRevision: UInt64
        /// Surface tag for streaming markdown perf instrumentation.
        let perfSurface: MarkdownStreamingPerf.Surface?
        /// Optional full-screen reader styling. Inline/timeline markdown leaves
        /// this nil so chat rendering keeps its compact default metrics.
        let readerPreferences: FullScreenReaderPreferences?
        /// Optional book typography. A book chapter sets this so its text is
        /// typeset by the reader's appearance instead of the chat metrics.
        let bookAppearance: BookReaderAppearance?
        /// The traits book type is measured in. Dynamic Type resolves against
        /// these rather than whatever the current context happens to be, so a
        /// chapter set at a non-default text size is set at that size.
        let bookTraits: UITraitCollection?
        /// Controls whether async work (mermaid rendering, syntax highlighting,
        /// image loading) runs on background threads or the current thread.
        ///
        /// - `.live`: async rendering for scroll performance (default)
        /// - `.export`: synchronous rendering so snapshots capture all content
        let renderingMode: ContentRenderingMode
        /// Timeline-owned thermal/power snapshot. Export and full-screen readers
        /// keep full decorative work; live chat consults StreamingRenderPolicy.
        let resourcePressure: StreamingRenderPolicy.ResourcePressure
        /// Draws fenced code without its header toolbar and with tight padding, for
        /// capped previews that need the first lines of code, not chrome.
        let compactCodeBlocks: Bool
        /// Wraps fenced code's long lines by default, for a document whose rows are narrower
        /// than their commands (a plugin page's drawer detail) so nothing starts cut off.
        let wrapsCodeBlocks: Bool
        /// Draws tables as rows straight on the card the document sits on, not as a
        /// card of their own inside it (`NativeTableBlockView.isFlush`), for a document
        /// on a grouped list (a plugin page). The chat keeps its table cards.
        let flushTables: Bool
        /// A chart whose spec changes keeps its drawn picture until the new one is
        /// ready, for a document rewritten in place (a plugin page). Off where a
        /// view is reused for another document (the timeline).
        let holdsDrawnCharts: Bool
        /// `AppFont.revision` when the configuration was made. Rendered text
        /// bakes fonts in, so a font or Dynamic Type change must re-render.
        let typographyRevision = AppFont.revision

        private init(
            content: String,
            isStreaming: Bool,
            themeID: ThemeID,
            textSelectionEnabled: Bool = true,
            reviewCommentSelectionRouter: ReviewCommentSelectionRouter? = nil,
            reviewCommentSourceContext: ReviewCommentSourceContext? = nil,
            resourceAccess: MarkdownResourceAccess = .empty,
            sourceFilePath: String? = nil,
            lineAnchor: SourceLineAnchor? = nil,
            readerPreferences: FullScreenReaderPreferences? = nil,
            bookAppearance: BookReaderAppearance? = nil,
            bookTraits: UITraitCollection? = nil,
            preparationRevision: UInt64 = 0,
            perfSurface: MarkdownStreamingPerf.Surface? = nil,
            renderingMode: ContentRenderingMode = .live,
            resourcePressure: StreamingRenderPolicy.ResourcePressure = .nominal,
            compactCodeBlocks: Bool = false,
            wrapsCodeBlocks: Bool = false,
            flushTables: Bool = false,
            holdsDrawnCharts: Bool = false
        ) {
            self.compactCodeBlocks = compactCodeBlocks
            self.wrapsCodeBlocks = wrapsCodeBlocks
            self.flushTables = flushTables
            self.holdsDrawnCharts = holdsDrawnCharts
            self.content = content
            self.isStreaming = isStreaming
            self.themeID = themeID
            self.textSelectionEnabled = textSelectionEnabled
            self.reviewCommentSelectionRouter = reviewCommentSelectionRouter
            self.reviewCommentSourceContext = reviewCommentSourceContext
            self.resourceAccess = resourceAccess
            self.sourceFilePath = sourceFilePath
            self.lineAnchor = lineAnchor
            self.readerPreferences = readerPreferences
            self.bookAppearance = bookAppearance
            self.bookTraits = bookTraits
            self.preparationRevision = preparationRevision
            self.perfSurface = perfSurface
            self.renderingMode = renderingMode
            self.resourcePressure = resourcePressure
        }

        static func make(
            content: String,
            isStreaming: Bool,
            themeID: ThemeID,
            textSelectionEnabled: Bool = true,
            reviewCommentSelectionRouter: ReviewCommentSelectionRouter? = nil,
            reviewCommentSourceContext: ReviewCommentSourceContext? = nil,
            resourceAccess: MarkdownResourceAccess = .empty,
            sourceFilePath: String? = nil,
            lineAnchor: SourceLineAnchor? = nil,
            readerPreferences: FullScreenReaderPreferences? = nil,
            bookAppearance: BookReaderAppearance? = nil,
            bookTraits: UITraitCollection? = nil,
            preparationRevision: UInt64 = 0,
            perfSurface: MarkdownStreamingPerf.Surface? = nil,
            renderingMode: ContentRenderingMode = .live,
            resourcePressure: StreamingRenderPolicy.ResourcePressure = .nominal,
            compactCodeBlocks: Bool = false,
            wrapsCodeBlocks: Bool = false,
            flushTables: Bool = false,
            holdsDrawnCharts: Bool = false
        ) -> Self {
            Self(
                content: content,
                isStreaming: isStreaming,
                themeID: themeID,
                textSelectionEnabled: textSelectionEnabled,
                reviewCommentSelectionRouter: reviewCommentSelectionRouter,
                reviewCommentSourceContext: reviewCommentSourceContext,
                resourceAccess: resourceAccess,
                sourceFilePath: sourceFilePath,
                lineAnchor: lineAnchor,
                readerPreferences: readerPreferences,
                bookAppearance: bookAppearance,
                bookTraits: bookTraits,
                preparationRevision: preparationRevision,
                perfSurface: perfSurface,
                renderingMode: renderingMode,
                resourcePressure: resourcePressure,
                compactCodeBlocks: compactCodeBlocks,
                wrapsCodeBlocks: wrapsCodeBlocks,
                flushTables: flushTables,
                holdsDrawnCharts: holdsDrawnCharts
            )
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.content == rhs.content
                && lhs.isStreaming == rhs.isStreaming
                && lhs.themeID == rhs.themeID
                && lhs.textSelectionEnabled == rhs.textSelectionEnabled
                && lhs.reviewCommentSelectionRouter === rhs.reviewCommentSelectionRouter
                && lhs.reviewCommentSourceContext == rhs.reviewCommentSourceContext
                && lhs.resourceAccess.identity == rhs.resourceAccess.identity
                && lhs.sourceFilePath == rhs.sourceFilePath
                && lhs.lineAnchor == rhs.lineAnchor
                && lhs.readerPreferences == rhs.readerPreferences
                && lhs.bookAppearance == rhs.bookAppearance
                && lhs.bookTraits == rhs.bookTraits
                && lhs.preparationRevision == rhs.preparationRevision
                && lhs.perfSurface == rhs.perfSurface
                && lhs.renderingMode == rhs.renderingMode
                && lhs.resourcePressure == rhs.resourcePressure
                && lhs.compactCodeBlocks == rhs.compactCodeBlocks
                && lhs.wrapsCodeBlocks == rhs.wrapsCodeBlocks
                && lhs.flushTables == rhs.flushTables
                && lhs.holdsDrawnCharts == rhs.holdsDrawnCharts
                && lhs.typographyRevision == rhs.typographyRevision
        }

        /// This document reading its live data as `reads` (`LiveDocumentModel.reads`).
        func reading(_ reads: LiveDocumentReads) -> Self {
            var copy = self
            copy.resourceAccess = resourceAccess.reading(reads)
            return copy
        }

        @MainActor
        func decorativeDecision(
            for work: StreamingRenderPolicy.DecorativeWork
        ) -> StreamingRenderPolicy.DecorativeDecision {
            guard renderingMode == .live else { return .allow }
            return StreamingRenderPolicy.decision(
                for: work,
                pressure: resourcePressure,
                consumer: .visible
            )
        }
    }

    private let stackView: UIStackView = {
        let stackView = UIStackView()
        stackView.axis = .vertical
        stackView.alignment = .fill
        stackView.spacing = 8
        stackView.translatesAutoresizingMaskIntoConstraints = false
        return stackView
    }()

    private let segmentSource = AssistantMarkdownSegmentSource()
    private(set) lazy var textLinkDelegate = TimelineTextLinkDelegate(
        classifyLink: { [weak self] url in
            guard let self else { return nil }
            let identity = self.currentConfig?.resourceAccess.identity
            return MarkdownLinkInteractionSupport.classify(
                url,
                serverID: identity?.serverID,
                workspaceID: identity?.workspaceID,
                sessionID: identity?.sessionID,
                routesFileReferencesThroughSession: identity?.routesFileReferencesThroughSession ?? false,
                workspaceRuntime: identity?.workspaceRuntime,
                hostFolder: identity?.hostFolder(ofFilePath: self.currentConfig?.sourceFilePath)
            )
        },
        shareWebLink: { normalizedURL, sourceView in
            // This shares a URL from a text interaction menu, not file content.
            guard let sourceView else { return }
            let activityVC = UIActivityViewController(
                activityItems: [normalizedURL],
                applicationActivities: nil
            )
            activityVC.popoverPresentationController?.sourceView = sourceView
            sourceView.window?.rootViewController?
                .presentedViewController?.present(activityVC, animated: true)
                ?? sourceView.window?.rootViewController?.present(activityVC, animated: true)
        },
        editMenu: { [weak self] textView, range, suggestedActions in
            guard let self else { return nil }
            guard let config = self.currentConfig else { return nil }
            return ReviewCommentSelectionEditMenuSupport.buildMenu(
                textView: textView,
                range: range,
                suggestedActions: suggestedActions,
                router: config.reviewCommentSelectionRouter,
                sourceContext: config.reviewCommentSourceContext
            )
        }
    )
    private lazy var segmentApplier: AssistantMarkdownSegmentApplier = {
        let applier = AssistantMarkdownSegmentApplier(stackView: stackView, textViewDelegate: textLinkDelegate)
        // Each measure and layout below fits the text blocks to its width
        // first, so only a block whose text changed is measured again.
        applier.sizesTextBlocks = true
        return applier
    }()

    private var currentConfig: Configuration?
    /// The configuration as its owner gave it, and the message's live data when it
    /// names a `datasource:` path and nobody above this view shows it as a document: a
    /// chat reply has no front matter, reads its sources only after "Load live
    /// data", and keeps what it read (`LiveDocumentModel`, `refreshes: false`).
    private var givenConfig: Configuration?
    private var liveData: (key: String, model: LiveDocumentModel)?
    /// The finished message's charts and file tables read ahead, with one line of progress.
    private let blockPrefetch = DocumentBlockPrefetch()
    /// The message's chart selections: its Vega-Lite blocks share params by name.
    let vegaLiteSelections = VegaLiteSelectionStore()
    /// Host-owned link routing. Extension surfaces route classified taps through
    /// their session-aware handler; nil sends every classified tap to the app
    /// opener. Unclassified links keep UIKit's default action either way, and
    /// links the handler declines still reach the opener.
    var linkOpenHandler: ((URL) -> Bool)? {
        get { textLinkDelegate.linkOpenHandler }
        set { textLinkDelegate.linkOpenHandler = newValue }
    }
    var preparedBlocks: [MarkdownBlock]?
    var imagePreparationContext: TimelineImagePreparationContext? {
        didSet { segmentApplier.imagePreparationContext = imagePreparationContext }
    }
    /// Width the host will lay this view out at, when it knows before
    /// layout (a timeline row configured in a new cell, or a host about to
    /// measure at a known width). Preferred over `bounds`, which is zero in
    /// a new cell and stale after a resize. Setting it after content was
    /// applied lays out any diagram still waiting for a width, so the host's
    /// first measurement includes it.
    var hostLayoutWidth: CGFloat? {
        didSet {
            guard let width = usableHostLayoutWidth, width != oldValue else { return }
            segmentApplier.adoptHostLayoutWidth(width)
            invalidateIntrinsicContentSize()
        }
    }

    private var usableHostLayoutWidth: CGFloat? {
        guard let hostLayoutWidth, hostLayoutWidth.isFinite, hostLayoutWidth > 0 else { return nil }
        return hostLayoutWidth
    }

    /// Width at which Auto Layout last captured `intrinsicContentSize`.
    /// The intrinsic height is width-dependent (320pt fallback while bounds is
    /// zero), and the AL engine caches it until invalidated. Without width-
    /// change invalidation, the first self-sizing pass (bounds.width == 0)
    /// freezes the 320pt measurement and long markdown keeps a blank tail once
    /// the real width arrives.
    private var intrinsicCapturedWidth: CGFloat = -1

    /// The width a host's measurement is taken at, while it runs
    /// (`measure(atWidth:_:)`).
    private var measuringWidth: CGFloat?

    /// Runs a host's Auto Layout measurement with this view sized for
    /// `width` instead of its bounds. Auto Layout reads a subview's height from
    /// `intrinsicContentSize`, which follows the bounds; a row measured for a
    /// new width (a pane opened or closed beside the chat, a rotation) still
    /// had the old bounds, and a newly created content view (including one
    /// built when a cell from the shared pool is reused from another row kind)
    /// has zero bounds and would otherwise measure at the 320 pt fallback on
    /// first fit and jump once laid out.
    func measure<T>(atWidth width: CGFloat, _ body: () -> T) -> T {
        guard width.isFinite, width > 0, abs(width - bounds.width) > 0.5 else { return body() }
        measuringWidth = width
        invalidateIntrinsicContentSize()
        defer {
            measuringWidth = nil
            invalidateIntrinsicContentSize()
        }
        return body()
    }

    override func layoutSubviews() {
        segmentApplier.fitBlocks(toWidth: bounds.width)
        super.layoutSubviews()
        guard abs(intrinsicCapturedWidth - bounds.width) > 0.5 else { return }
        intrinsicCapturedWidth = bounds.width
        invalidateIntrinsicContentSize()
        ToolTimelineRowPresentationHelpers.invalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    func setVideoPlaybackVisible(_ visible: Bool) {
        segmentApplier.setVideoPlaybackVisible(visible)
    }

    /// The document's data files changed (its text did not): charts and embedded
    /// tables ask for them again and redraw in place.
    func revalidateFiles() {
        segmentApplier.revalidateFiles()
    }

    func stopMarkdownVideoPlayback() {
        segmentApplier.stopVideoPlayback()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func setupViews() {
        stackView.setContentHuggingPriority(.required, for: .vertical)
        stackView.setContentCompressionResistancePriority(.required, for: .vertical)
        addSubview(stackView)
        let blockProgress = blockPrefetch.progressView
        blockProgress.translatesAutoresizingMaskIntoConstraints = false
        addSubview(blockProgress)

        NSLayoutConstraint.activate([
            // Over the message, so it never changes the row's height.
            blockProgress.topAnchor.constraint(equalTo: topAnchor),
            blockProgress.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        ])
    }

    /// Remove all rendered content and reset internal state.
    func clearContent() {
        segmentSource.reset()
        segmentApplier.clear()
        currentConfig = nil
        givenConfig = nil
        liveData = nil
        vegaLiteSelections.reset()
        blockPrefetch.cancel()
        stackView.invalidateIntrinsicContentSize()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    /// `given` with this message's own live data, when it has any to decide. A
    /// document host above (a plugin page's row) has decided already, and a
    /// message still streaming waits for its last word before it can be loaded.
    private func readingLiveData(_ given: Configuration) -> Configuration {
        guard given.resourceAccess.identity.liveData == .notLoaded, !given.isStreaming,
              given.content.contains(LiveDocumentGrammar.scheme) else {
            liveData = nil
            return given
        }
        let key = LiveDocumentModel.key(
            identity: given.resourceAccess.identity, sourceFilePath: given.sourceFilePath, document: given.content
        )
        if liveData?.key != key {
            liveData = (key, LiveDocumentModel(frontMatter: nil, refreshes: false, loadsOnOpen: false, key: key))
        }
        return liveData.map { given.reading($0.model.reads) } ?? given
    }

    func apply(configuration given: Configuration) {
        // The same message as last time: nothing to decide or draw again.
        if given == givenConfig, currentConfig != nil { return }
        givenConfig = given
        let config = readingLiveData(given)
        guard config != currentConfig else { return }
        // Another message in a reused view starts with nothing selected; a
        // streaming message keeps its selections as it grows.
        if let previous = currentConfig?.content, !config.content.hasPrefix(previous) {
            vegaLiteSelections.reset()
        }
        currentConfig = config
        stackView.spacing = config.readerPreferences?.spacing.markdownStackSpacing ?? 8

        if let hostLayoutWidth = usableHostLayoutWidth {
            segmentApplier.preparationWidth = hostLayoutWidth
        } else if bounds.width > 0 {
            segmentApplier.preparationWidth = bounds.width
        }
        let cycleStart = MarkdownStreamingPerf.timestampNs()
        let shouldResolveFileLines = !config.isStreaming && config.reviewCommentSourceContext?.filePath != nil
        let build: FlatSegment.BuildResult
        if shouldResolveFileLines {
            build = segmentSource.buildSegmentsWithSourceLineRanges(config)
        } else {
            build = FlatSegment.BuildResult(
                segments: segmentSource.buildSegments(
                    config,
                    preparedBlocks: preparedBlocks
                ),
                sourceLineRanges: []
            )
        }
        let change = segmentApplier.apply(
            segments: build.segments,
            config: config,
            sourceLineRanges: build.sourceLineRanges,
            hasUnclosedCodeFence: segmentSource.lastBuildHasUnclosedCodeFence,
            replacesFrozenSegments: segmentSource.lastBuildReplacedFrozenSegments,
            openSegmentStart: segmentSource.lastBuildOpenSegmentStart,
            streamingTextEdit: segmentSource.lastStreamingTextEdit
        )

        NamedPaths.shared.shows(self)
        stackView.invalidateIntrinsicContentSize()
        invalidateIntrinsicContentSize()
        // A finished message reads its charts and tables together, with one
        // line of progress; the reader does the same for a note.
        if config.renderingMode == .live, !config.isStreaming {
            blockPrefetch.start(
                document: config.content,
                segments: build.segments,
                access: config.resourceAccess,
                palette: config.themeID.palette
            )
        } else {
            blockPrefetch.cancel()
        }

        if let surface = config.perfSurface {
            let elapsed = MarkdownStreamingPerf.timestampNs() - cycleStart
            MarkdownStreamingPerf.recordFullCycle(
                totalNs: elapsed,
                segmentCount: build.segments.count,
                isStreaming: config.isStreaming,
                surface: surface,
                change: change,
                tail: MarkdownStreamingPerf.tail(of: build.segments)
            )
        }
    }

    override var intrinsicContentSize: CGSize {
        let width = measuringWidth ?? (bounds.width > 0 ? bounds.width : usableHostLayoutWidth ?? 320)
        segmentApplier.fitBlocks(toWidth: width)
        let size = stackView.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        return CGSize(width: UIView.noIntrinsicMetric, height: max(1, size.height))
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        let width = targetSize.width.isFinite && targetSize.width > 0
            ? targetSize.width
            : max(1, bounds.width)
        segmentApplier.fitBlocks(toWidth: width)
        let size = stackView.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: verticalFittingPriority
        )
        return CGSize(width: width, height: max(1, size.height))
    }
}

// MARK: - Link Classification

@MainActor
// Apple: replace UITextView's external default action here; AppOpener owns modal Safari presentation (https://developer.apple.com/documentation/uikit/uitextviewdelegate/textview(_:primaryactionfor:defaultaction:), https://developer.apple.com/documentation/safariservices/sfsafariviewcontroller).
enum MarkdownLinkInteractionSupport {
    /// The request a tapped link makes, or nil for UIKit's default action. `hostFolder`: the folder on the server's
    /// computer the document is in too (`MarkdownResourceAccess.Identity.hostFolder`).
    static func classify(
        _ url: URL,
        serverID: String? = nil,
        workspaceID: String?,
        sessionID: String? = nil,
        routesFileReferencesThroughSession: Bool = false,
        workspaceRuntime: WorkspaceRuntime? = nil,
        hostFolder: String? = nil
    ) -> AppOpenRequest? {
        let normalizedURL = AssistantMarkdownContentView.normalizedInteractionURL(url)
        guard let scheme = normalizedURL.scheme?.lowercased() else {
            return nil
        }
        if scheme == "oppi" || AgentInternalURL.schemes.contains(scheme) {
            // A session link keeps the back stack; any other oppi:// route
            // (workspace, invite) is the same request the system delivers.
            // An agent's internal URL (`history://`, `proc://`, ...) has no
            // other app to open it, so Oppi answers it here.
            return AppOpenRequest(
                url: normalizedURL,
                origin: .link,
                sourceServerID: serverID,
                sourceSessionID: sessionID
            )
        }
        if scheme == "http" || scheme == "https" {
            return .webLink(normalizedURL, sourceServerID: serverID)
        }
        if scheme == ResourceReferenceURL.scheme,
           let reference = ResourceReferenceURL.parse(normalizedURL).map({ placed($0, in: hostFolder) }),
           ResourceReferenceTapScope.matches(reference, serverID: serverID, workspaceID: workspaceID) {
            // The mounted chat or reader owns origin. A serialized link supplies a
            // path/anchor, never replacement server, workspace, or session authority.
            let pinned = ResourceReference(
                target: reference.target,
                sourceServerID: serverID,
                workspaceID: workspaceID,
                sourceSessionID: sessionID,
                fileCandidatePath: reference.fileCandidatePath,
                kind: reference.kind,
                lineAnchor: reference.lineAnchor,
                headingAnchor: reference.headingAnchor,
                visibleLabel: reference.visibleLabel,
                isWrittenPath: reference.isWrittenPath,
                nearFolders: reference.nearFolders,
                otherPath: reference.kind == .hostFile ? hostFolder.flatMap {
                    MarkdownWikiLinkRewriter.resolveFileReference(reference.target, sourceDirectory: $0)?.path
                } : nil
            )
            if routesFileReferencesThroughSession, !pinned.isWrittenFolder,
               SessionOriginLinkedFileRouting.routesThroughSessionRaw(
                   kind: reference.kind,
                   workspaceRuntime: workspaceRuntime,
                   routesFileReferencesThroughSession: true
               ) {
                return .sessionFile(pinned)
            }
            return .resourceReference(pinned)
        }
        if scheme == "file",
           normalizedURL.isFileURL,
           let workspaceID,
           !workspaceID.isEmpty {
            let filePath = normalizedURL.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !filePath.isEmpty else { return nil }
            return .fileLink(FileLinkPayload(
                workspaceID: workspaceID,
                filePath: filePath,
                originalURL: normalizedURL
            ))
        }
        return nil
    }

    /// `reference`, or where it names nothing in the workspace, the file it leads to out of it: from `folder`, where the
    /// document is on the computer.
    private static func placed(_ reference: ResourceReference, in folder: String?) -> ResourceReference {
        guard let folder, reference.fileCandidatePath == nil else { return reference }
        return MarkdownWikiLinkRewriter.linkReference(
            reference.target, sourceDirectory: folder, serverID: reference.sourceServerID,
            workspaceID: reference.workspaceID, sessionID: reference.sourceSessionID
        ) ?? reference
    }

    /// What a link in a row without a chat's context (tool output, thinking,
    /// a user message, a notebook cell) opens in Oppi: a web page, a server's
    /// thing, an agent's internal URL, which no other app opens, or a link Oppi
    /// says it cannot open. Nil keeps UIKit's default: any other `oppi://` link comes back
    /// through the system as a scene URL, and `mailto:` goes to its app.
    static func contextFreeRequest(for url: URL) -> AppOpenRequest? {
        let request = classify(url, workspaceID: nil)
        switch request {
        case .webLink, .thing, .sessionPrefix, .unsupportedLink:
            return request
        default:
            return nil
        }
    }

    /// The tap action: deliver the request to the window's opener, which waits
    /// for App Lock, launch, and the target server.
    static func primaryAction(
        for request: AppOpenRequest?,
        from view: UIView,
        defaultAction: UIAction
    ) -> UIAction? {
        guard let request else { return defaultAction }
        return UIAction { [weak view] _ in
            guard let view else { return }
            AppRootEnvironment.near(view)?.opener.follow(sourced(request, by: view))
        }
    }

    /// `request` with the server of the chat `view` is in, for a row that does not know its chat's.
    private static func sourced(_ request: AppOpenRequest, by view: UIView) -> AppOpenRequest {
        let chat = sequence(first: view.nearestViewController, next: { $0?.parent }).first { $0 == nil || $0 is ChatViewController }
        return request.sourced(from: (chat as? ChatViewController)?.connection.currentServerId)
    }

    static func menuConfiguration(
        for request: AppOpenRequest?,
        defaultMenu: UIMenu,
        textView: UITextView,
        shareWebLink: @escaping (_ url: URL, _ sourceView: UITextView?) -> Void
    ) -> UITextItem.MenuConfiguration? {
        guard let request, case .webLink(let normalizedURL, _) = request else {
            return UITextItem.MenuConfiguration(menu: addingLinkItems(to: defaultMenu, for: request, textView: textView))
        }

        let copyAction = UIAction(
            title: "Copy Link",
            image: UIImage(systemName: "doc.on.doc")
        ) { _ in
            UIPasteboard.general.string = normalizedURL.absoluteString
        }

        let openAction = UIAction(
            title: AppPreferences.Browser.linkOpeningMode.openActionTitle,
            image: UIImage(systemName: "safari")
        ) { [weak textView] _ in
            guard let textView else { return }
            AppRootEnvironment.near(textView)?.opener.follow(sourced(request, by: textView))
        }

        let shareAction = UIAction(
            title: "Share...",
            image: UIImage(systemName: "square.and.arrow.up")
        ) { [weak textView] _ in
            shareWebLink(normalizedURL, textView)
        }

        // The page's own open (what a tap does) stands in for Open Here.
        return UITextItem.MenuConfiguration(
            menu: addingLinkItems(
                to: UIMenu(children: [openAction, copyAction, shareAction]), for: request, textView: textView
            )
        )
    }

    /// The items a link's menu adds above the system's: Open Here (a file or
    /// folder in the main pane), Open in New Pane to the Right or Below, and
    /// for a file or folder Open in Pane ▸, on a window wide enough for panes;
    /// then Pin or Unpin, which every window offers (a pane needs a wide
    /// window, a pin does not). A tap opens a link beside the chat where there
    /// is room (`PanePlacement.sideContent`).
    static func linkItems(for request: AppOpenRequest?, textView: UITextView) -> [UIMenuElement] {
        guard let request else { return [] }
        var items: [UIMenuElement] = []
        if AppOpener.opensInPane(request) {
            let isWebPage = if case .webLink = request { true } else { false }
            if let section = PaneOpenMenu.section(
                near: textView, includesOpenHere: !isWebPage, offersOtherPanes: !isWebPage,
                open: { [weak textView] placement in
                    guard let textView, let opener = AppRootEnvironment.near(textView)?.opener else { return }
                    guard placement != .here else {
                        opener.follow(request, from: .here)
                        return
                    }
                    PaneOpenMenu.place(placement, from: textView) { await opener.paneContent(for: sourced(request, by: textView)) }
                }
            ) {
                items.append(section)
            }
        }
        if LinkPinMenu.offers(request) {
            items.append(LinkPinMenu.element(for: sourced(request, by: textView), in: textView))
        }
        return items
    }

    /// `menu` with `linkItems` above its own items; `menu` itself when it adds
    /// nothing, so the system's own menu is handed back as it came.
    private static func addingLinkItems(
        to menu: UIMenu,
        for request: AppOpenRequest?,
        textView: UITextView
    ) -> UIMenu {
        let items = linkItems(for: request, textView: textView)
        return items.isEmpty ? menu : UIMenu(children: items + menu.children)
    }
}

extension AssistantMarkdownContentView: VegaLiteSelectionScope {}

extension AssistantMarkdownContentView: PathShowing {
    func linkPaths(by look: (ResourceReference) -> PathLook) {
        // One that grows is plain code until its end.
        if currentConfig?.isStreaming == false { linkPathsBelow(by: look) }
    }
}

extension AssistantMarkdownContentView: LiveDocumentHost {
    /// "Load live data" in one of the message's blocks: the document host above
    /// loads its document, else this message loads its own and draws again.
    func loadLiveData() {
        if let outer = enclosingLiveDocumentHost {
            outer.loadLiveData()
            return
        }
        guard let liveData, let given = givenConfig else { return }
        liveData.model.loadLiveData()
        givenConfig = nil
        apply(configuration: given)
    }
}

// MARK: - Link URL normalization

extension AssistantMarkdownContentView {
    private static let trailingLinkDelimiters: Set<Character> = ["`", "'", "\"", "\u{2018}", "\u{201C}"]
    private static let trailingEncodedLinkDelimiters = ["%60", "%27", "%22"]

    static func normalizedInteractionURL(_ url: URL) -> URL {
        let normalized = normalizedURLString(url.absoluteString)
        return URL(string: normalized) ?? url
    }

    private static func normalizedURLString(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        while !value.isEmpty {
            if let suffix = trailingEncodedLinkDelimiters.first(where: { value.lowercased().hasSuffix($0) }) {
                value = String(value.dropLast(suffix.count))
                continue
            }
            guard let last = value.last, trailingLinkDelimiters.contains(last) else { break }
            value.removeLast()
        }

        return value
    }
}

#if DEBUG
extension AssistantMarkdownContentView {
    var debugMaxRenderedSegmentOverlapPoints: CGFloat {
        let frames = stackView.arrangedSubviews
            .filter { !$0.isHidden && $0.alpha > 0.01 }
            .map { $0.convert($0.bounds, to: self) }
            .sorted { $0.minY < $1.minY }

        guard frames.count >= 2 else { return 0 }

        var maxOverlap: CGFloat = 0
        for index in 0..<(frames.count - 1) {
            maxOverlap = max(maxOverlap, frames[index].maxY - frames[index + 1].minY)
        }

        return max(0, maxOverlap)
    }

    func debugReleaseVideoViewOwnershipForTesting() {
        segmentApplier.releaseVideoViewOwnership()
    }

    var debugStreamingFullNSConversionCountForTesting: Int {
        segmentApplier.debugStreamingFullNSConversionCountForTesting
    }

    var debugStreamingDeltaNSConversionCountForTesting: Int {
        segmentApplier.debugStreamingDeltaNSConversionCountForTesting
    }

    var debugStreamingPartialReplaceCountForTesting: Int {
        segmentApplier.debugStreamingPartialReplaceCountForTesting
    }

    var debugStreamingDocumentLayoutCountForTesting: Int {
        segmentApplier.debugStreamingDocumentLayoutCountForTesting
    }

    var debugStreamingPartialLayoutCountForTesting: Int {
        segmentApplier.debugStreamingPartialLayoutCountForTesting
    }

    var debugTextContentStorageIdentifierForTesting: ObjectIdentifier? {
        segmentApplier.debugTextContentStorageIdentifierForTesting()
    }

    var debugHighlightWorkCountForTesting: Int {
        segmentApplier.debugHighlightWorkCountForTesting
    }

    func debugClearHighlightTasksForTesting() {
        segmentApplier.debugClearHighlightTasksForTesting()
    }

    var debugRenderedContentOverflowPoints: CGFloat {
        let maxRenderedY = stackView.arrangedSubviews
            .filter { !$0.isHidden && $0.alpha > 0.01 }
            .map { $0.convert($0.bounds, to: self).maxY }
            .max() ?? 0

        return max(0, maxRenderedY - bounds.maxY)
    }
}
#endif
