import UIKit

// MARK: - Safe-sizing cell

/// A row content view whose height, while it is live, stays fixed whatever
/// its content does. `SafeSizingCell` measures such a row once per width and
/// text size and reuses that height for its live ticks.
protocol LiveFixedHeightRowContent: UIView {
    /// The height the row holds while live, or nil when its height follows
    /// its content (finished, or nothing shown yet).
    var liveFixedHeight: CGFloat? { get }
}

/// UICollectionViewCell subclass that bypasses UIKit's content-view size
/// assertion entirely.
///
/// **The problem:** `UICollectionViewCell.systemLayoutSizeFitting` internally
/// calls `systemLayoutSizeFitting` on the *UIContentView*, checks the result,
/// and throws `NSInternalInconsistencyException` if it's non-finite (DBL_MAX).
/// This happens when a content view's constraints are momentarily ambiguous
/// (e.g. during initial cell configuration). Overriding `systemLayoutSizeFitting`
/// on the cell doesn't help because the assertion fires inside UIKit's private
/// code path *before* calling the cell's method.
///
/// **The fix:** Override `preferredLayoutAttributesFittingAttributes:` — the
/// method that UIKit calls to get self-sizing dimensions. This is the CALLER
/// of `systemLayoutSizeFitting`. By overriding it, we compute the size
/// ourselves (via `contentView.systemLayoutSizeFitting`) and clamp the result,
/// completely bypassing the assertion path in `UICollectionViewCell`.
final class SafeSizingCell: UICollectionViewCell {
    /// High ceiling that still protects against bogus/non-finite layout output
    /// while allowing legitimately massive timeline rows (for example, a very
    /// long assistant markdown reply) to self-size correctly.
    private static let maxValidHeight: CGFloat = 1_000_000
    private static let fallbackHeight: CGFloat = 44

    /// When true, `preferredLayoutAttributesFitting` uses a cached height on
    /// alternate calls to avoid the O(total) `systemLayoutSizeFitting` text
    /// layout cost on every streaming tick. Between recomputations,
    /// the cached height accommodates the full text layout — UITextView
    /// lays out all characters regardless of visibility.
    var isStreamingAssistant = false
    /// The row kind this cell was last configured as. UIKit reconfigures a
    /// cell in place when its row changes kind, so this is what tells
    /// `configureCell` to drop the previous kind's state; a recycled cell
    /// clears it in `prepareForReuse`.
    var configuredTimelineKind: TimelineCellFactory.Kind?
    var cachedStreamingHeight: CGFloat?
    /// For a row that holds a fixed height while live
    /// (`LiveFixedHeightRowContent`), what `cachedStreamingHeight` was
    /// measured under; nil when the cache is the streaming assistant's.
    private var cachedLiveFixedHeightKey: LiveFixedHeightKey?
    /// Width `cachedStreamingHeight` was measured at. A height cached at another
    /// width is wrong (too tall wider, clipped narrower), so it is discarded.
    private var cachedStreamingWidth: CGFloat?
    /// Last time preferredLayoutAttributesFitting did a full computation.
    /// Used to throttle self-sizing during streaming — recompute periodically
    /// instead of every streaming tick. Between recomputations, text appends add
    /// only a few lines, and structural markdown changes explicitly invalidate
    /// the cache.
    var lastFullSizeComputeNs: UInt64 = 0
    /// Minimum interval between full self-sizing computations during streaming.
    /// Text-only tail growth can reuse the previous height briefly; structural
    /// changes still call `invalidateStreamingHeightCache()` for immediate sizing.
    private static let streamingSizeThrottleNs: UInt64 = 340_000_000 // 340ms

    private let navigationHighlightOverlay = UIView()
    private var navigationArrival: NavigationArrivalDriver?
    private var navigationArrivalTransform: CGAffineTransform = .identity
    private var preparationItemID: String?
    private var cancelPreparationDemand: (() -> Void)?
    private weak var toolHeaderContentView: UIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Cell-level clipping: UIKit resets contentView.clipsToBounds when
        // applying content configurations, but does NOT reset the cell's own
        // clipsToBounds. Setting it here provides persistent overflow
        // protection even when layoutSubviews hasn't fired yet (e.g. during
        // streaming when layoutIfNeeded is skipped and cells still have
        // estimated heights from the timeline layout).
        clipsToBounds = true
        contentView.clipsToBounds = true
        configureNavigationHighlightOverlay()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        super.prepareForReuse()
        // The sizing cache belongs to the current item, not the reusable cell.
        // Without clearing it here, a short streaming row can constrain a tall
        // wrapped-table row after UIKit recycles the cell.
        isStreamingAssistant = false
        invalidateStreamingHeightCache()
        cancelTimelinePreparationDemand()
        configuredTimelineKind = nil
        // The arrival belongs to the landed row, not to whatever reuses the cell.
        finishNavigationArrival()
        accessibilityIdentifier = nil
        accessibilityElementsHidden = false
        releaseToolHeaderAccessibility()
    }

    func bindToolHeaderContentView(_ view: UIView?) {
        toolHeaderContentView = view
    }

    /// Drop a header that belonged to the previous item, including when the
    /// next configuration is placeholder or non-tool chrome.
    func releaseToolHeaderAccessibility() {
        (toolHeaderContentView as? ToolTimelineRowContentView)?.resetHeaderAccessibility()
        (toolHeaderContentView as? CollapsedToolTimelineRowContentView)?.resetHeaderAccessibility()
        toolHeaderContentView = nil
    }

    func bindTimelinePreparationDemand(
        itemID: String,
        cancel: @escaping () -> Void
    ) {
        guard preparationItemID != itemID else { return }
        cancelTimelinePreparationDemand()
        preparationItemID = itemID
        cancelPreparationDemand = cancel
    }

    func cancelTimelinePreparationDemand() {
        cancelPreparationDemand?()
        cancelPreparationDemand = nil
        preparationItemID = nil
    }

    private func configureNavigationHighlightOverlay() {
        navigationHighlightOverlay.isUserInteractionEnabled = false
        // Hidden until a navigation arrival drives its alpha.
        navigationHighlightOverlay.alpha = 0
        navigationHighlightOverlay.backgroundColor = UIColor.themeBlue.withAlphaComponent(0.22)
        navigationHighlightOverlay.layer.borderColor = UIColor.themeBlue.withAlphaComponent(0.55).cgColor
        navigationHighlightOverlay.layer.borderWidth = 1
        navigationHighlightOverlay.layer.cornerRadius = 14
        navigationHighlightOverlay.layer.cornerCurve = .continuous
        navigationHighlightOverlay.layer.zPosition = 10_000
        navigationHighlightOverlay.translatesAutoresizingMaskIntoConstraints = false
        // On the cell, not in `contentView`: setting a content configuration
        // replaces `contentView`, which took an overlay inside it out of the
        // window, so the highlight never drew.
        addSubview(navigationHighlightOverlay)
        NSLayoutConstraint.activate([
            navigationHighlightOverlay.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            navigationHighlightOverlay.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            navigationHighlightOverlay.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            navigationHighlightOverlay.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
    }

    func ensureNavigationHighlightOverlayFrontmost() {
        bringSubviewToFront(navigationHighlightOverlay)
    }

    /// Shows where an explicit jump landed: the row lifts slightly under a
    /// soft accent tint, then settles back as the tint fades. Reduce Motion
    /// keeps only the tint.
    func performNavigationArrival(reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled) {
        ensureNavigationHighlightOverlayFrontmost()
        navigationArrival?.stop()
        let driver = NavigationArrivalDriver(cell: self, lifts: !reduceMotion)
        navigationArrival = driver
        driver.start()
    }

    /// One frame of the arrival. `lift` and `tint` run 0...1.
    fileprivate func setNavigationArrivalFrame(lift: CGFloat, tint: CGFloat) {
        // 2% (about 4pt a side on a phone row), at most 8pt taller on a tall
        // row: a lift you notice, not a bounce. No rise: the landed row sits
        // just under the top chrome.
        let scale = 1 + lift * min(0.02, 8 / max(bounds.height, 1))
        navigationArrivalTransform = CGAffineTransform(scaleX: scale, y: scale)
        transform = navigationArrivalTransform
        navigationHighlightOverlay.alpha = tint
    }

    fileprivate func finishNavigationArrival() {
        navigationArrival?.stop()
        navigationArrival = nil
        navigationArrivalTransform = .identity
        transform = .identity
        navigationHighlightOverlay.alpha = 0
    }

    /// UIKit resets the cell's transform from its layout attributes on every
    /// layout pass; keep the arrival's lift through those passes.
    override func apply(_ layoutAttributes: UICollectionViewLayoutAttributes) {
        super.apply(layoutAttributes)
        if navigationArrival != nil {
            transform = navigationArrivalTransform
        }
    }

    #if DEBUG
        var isShowingNavigationHighlightForTesting: Bool {
            navigationArrival != nil
        }

        /// In the window, above the current `contentView`.
        var isNavigationHighlightOverlayFrontmostForTesting: Bool {
            navigationHighlightOverlay.window != nil && subviews.last === navigationHighlightOverlay
        }
    #endif

    /// Safety net: re-enforce contentView clipping after UIKit resets it
    /// during content configuration changes.
    override func layoutSubviews() {
        super.layoutSubviews()
        if !contentView.clipsToBounds {
            contentView.clipsToBounds = true
        }
        ensureNavigationHighlightOverlayFrontmost()
    }

    /// The timeline layout this cell is laid out by.
    private var timelineLayout: ChatTimelineCachedHeightLayout? {
        var view = superview
        while let current = view {
            if let collection = current as? UICollectionView {
                return collection.collectionViewLayout as? ChatTimelineCachedHeightLayout
            }
            view = current.superview
        }
        return nil
    }

    func invalidateStreamingHeightCache() {
        cachedStreamingHeight = nil
        cachedStreamingWidth = nil
        cachedLiveFixedHeightKey = nil
        lastFullSizeComputeNs = 0
    }

    /// The key a live fixed-height row's measured height holds under: the
    /// height its content keeps and the text size. The width is checked
    /// apart, with the streaming assistant's.
    private struct LiveFixedHeightKey: Equatable {
        let fixedHeight: CGFloat
        let contentSizeCategory: UIContentSizeCategory
    }

    private var liveFixedHeightKey: LiveFixedHeightKey? {
        guard !isStreamingAssistant,
              let fixedHeight = (contentView as? LiveFixedHeightRowContent)?.liveFixedHeight else {
            return nil
        }
        return LiveFixedHeightKey(
            fixedHeight: fixedHeight,
            contentSizeCategory: traitCollection.preferredContentSizeCategory
        )
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        guard let attributes = layoutAttributes.copy() as? UICollectionViewLayoutAttributes else {
            return layoutAttributes
        }

        if let cachedWidth = cachedStreamingWidth, cachedWidth != attributes.size.width {
            invalidateStreamingHeightCache()
        }

        // Held for a moving divider, or back at a width this row was measured
        // at before (a divider toggled back, a second rotation): take that
        // height, measuring nothing (`ChatTimelineCachedHeightLayout`).
        if !isStreamingAssistant, let layout = timelineLayout,
           let restored = layout.unmeasuredHeight(at: attributes.indexPath, width: attributes.size.width) {
            attributes.size = CGSize(width: attributes.size.width, height: restored)
            return attributes
        }

        // A live row that holds a fixed height measures once per width and
        // text size; its ticks change only what scrolls inside it. Once it
        // stops holding (it finished), the key is nil and it measures again.
        let fixedHeightKey = liveFixedHeightKey
        if let fixedHeightKey, fixedHeightKey == cachedLiveFixedHeightKey,
           let cached = cachedStreamingHeight {
            attributes.size = CGSize(width: attributes.size.width, height: cached)
            return attributes
        }

        // Streaming throttle: avoid full self-sizing on every tick. Text-only
        // tail growth reuses the cached height briefly; structural markdown
        // changes clear the cache before the next sizing pass.
        if isStreamingAssistant, let cached = cachedStreamingHeight {
            let now = DispatchTime.now().uptimeNanoseconds
            if now &- lastFullSizeComputeNs < Self.streamingSizeThrottleNs {
                attributes.size = CGSize(width: attributes.size.width, height: cached)
                return attributes
            }
        }

        let targetSize = CGSize(
            width: attributes.size.width,
            height: UIView.layoutFittingCompressedSize.height
        )

        // Size the cell's contentView directly. This triggers auto layout on
        // all subviews (including the UIContentView) without going through
        // UICollectionViewCell's assertion-guarded systemLayoutSizeFitting.
        let measureStartNs = ChatTimelinePerf.timestampNs()
        let fitted = contentView.systemLayoutSizeFitting(
            targetSize,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .defaultLow
        )
        ChatTimelinePerf.recordRowMeasure(kind: configuredTimelineKind, startNs: measureStartNs)
        #if DEBUG
            timelineLayout?.recordRowMeasureForTesting()
        #endif

        let width = attributes.size.width
        let height: CGFloat
        if fitted.height.isFinite && fitted.height > 0 {
            height = min(fitted.height, Self.maxValidHeight)
        } else {
            height = Self.fallbackHeight
        }

        let resolvedHeight: CGFloat
        if isStreamingAssistant {
            // While text is streaming, never let self-sizing estimates shrink
            // the cell. Shrink/grow oscillation turns TextKit/layout noise into
            // visible outer-scroll bounce. The final non-streaming configure
            // clears this cache and allows one settled measurement.
            resolvedHeight = max(cachedStreamingHeight ?? 0, height)
            cachedStreamingHeight = resolvedHeight
            cachedStreamingWidth = width
            lastFullSizeComputeNs = DispatchTime.now().uptimeNanoseconds
        } else {
            resolvedHeight = height
            cachedLiveFixedHeightKey = fixedHeightKey
            cachedStreamingHeight = fixedHeightKey == nil ? nil : height
            cachedStreamingWidth = fixedHeightKey == nil ? nil : width
        }

        attributes.size = CGSize(width: width, height: resolvedHeight)
        return attributes
    }
}

/// Plays a cell's navigation arrival frame by frame. Snapshot applies strip
/// in-flight layer animations from visible cells, and the chat applies them
/// constantly, so a Core Animation lift would stop after one frame.
@MainActor
private final class NavigationArrivalDriver: NSObject {
    private static let duration: CFTimeInterval = 0.9

    private weak var cell: SafeSizingCell?
    private let lifts: Bool
    private var link: CADisplayLink?
    private var startTime: CFTimeInterval?

    init(cell: SafeSizingCell, lifts: Bool) {
        self.cell = cell
        self.lifts = lifts
    }

    func start() {
        cell?.setNavigationArrivalFrame(lift: 0, tint: 0)
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let cell else {
            stop()
            return
        }
        let now = link.targetTimestamp
        let start = startTime ?? now
        startTime = start
        let progress = CGFloat(min(max((now - start) / Self.duration, 0), 1))
        guard progress < 1 else {
            cell.finishNavigationArrival()
            return
        }
        // Rise quickly, hold, then settle: tint 0-15% / 45-100%, lift 0-25% / 50-100%.
        let tint = Self.envelope(progress, riseEnd: 0.15, fallStart: 0.45)
        let lift = lifts ? Self.envelope(progress, riseEnd: 0.25, fallStart: 0.5) : 0
        cell.setNavigationArrivalFrame(lift: lift, tint: tint)
    }

    /// 0 → 1 with an ease-out rise, a flat hold, and an ease-in-out fall to 0.
    private static func envelope(_ t: CGFloat, riseEnd: CGFloat, fallStart: CGFloat) -> CGFloat {
        if t < riseEnd {
            let x = t / riseEnd
            return 1 - (1 - x) * (1 - x) * (1 - x)
        }
        if t < fallStart { return 1 }
        let x = (t - fallStart) / (1 - fallStart)
        return 1 - x * x * (3 - 2 * x)
    }
}

// MARK: - Data Source Configuration

extension ChatTimelineController {
    func configureDataSource(collectionView: UICollectionView) {
        self.collectionView = collectionView
        collectionView.delegate = self
        collectionView.prefetchDataSource = self
        // Constraint changes (tool expand, mermaid settle) must republish
        // height through the cached-height layout without a full estimated
        // cascade. Tests that skip makeUIView still go through this path.
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints

        // Every row is a SafeSizingCell keyed by its string ID; the row's kind
        // when configured picks the content configuration `configureCell`
        // applies. UIKit reconfigures an item's existing cell — a prefetched
        // one at a later idle turn too — only through the registration that
        // made it, and a row's kind can change under its ID (a note becomes a
        // compaction marker, a card gains terminal output); dequeuing it from
        // its new kind's registration threw and crashed the app. So a row keeps
        // the registration of the kind it had at its first dequeue until it
        // leaves the snapshot. A registration per kind keeps reused cells with
        // their kind's content view: one shared registration rebuilt a content
        // view on most reuses and made configure about 3x slower in a long,
        // tool-heavy chat.
        // Indexed by `Kind.rawValue`.
        let registrations = TimelineCellFactory.Kind.allCases.map { [weak self] _ in
            UICollectionView.CellRegistration<SafeSizingCell, String> { cell, _, itemID in
                self?.configureCell(cell, itemID: itemID)
            }
        }

        dataSource = UICollectionViewDiffableDataSource<Int, String>(
            collectionView: collectionView
        ) { [weak self] collectionView, indexPath, itemID in
            let kind = self?.registrationKind(for: itemID) ?? .missingItem
            return collectionView.dequeueConfiguredReusableCell(
                using: registrations[kind.rawValue],
                for: indexPath,
                item: itemID
            )
        }
    }

    /// The kind whose registration dequeues `itemID`'s cells: its kind at the
    /// first dequeue, kept until the row leaves the snapshot.
    private func registrationKind(for itemID: String) -> TimelineCellFactory.Kind {
        if let kind = registrationKindByID[itemID] { return kind }
        let kind = TimelineCellFactory.kind(
            itemID: itemID,
            itemByID: currentItemByID,
            isCompactionMessage: Self.isCompactionMessage
        )
        registrationKindByID[itemID] = kind
        return kind
    }

    /// The row as its kind has it now, read at configure time: a reconfigured
    /// cell still draws the row it holds, whatever kind made the cell.
    private func configureCell(_ cell: SafeSizingCell, itemID: String) {
        let rowWorkStartNs = ChatTimelinePerf.timestampNs()
        let kind = TimelineCellFactory.kind(
            itemID: itemID,
            itemByID: currentItemByID,
            isCompactionMessage: Self.isCompactionMessage
        )
        defer { ChatTimelinePerf.recordRowConfigure(kind: kind, startNs: rowWorkStartNs) }
        dequeuedCellKindByID[itemID] = kind
        // A reconfigured cell keeps what its last row set; only a recycled one
        // goes through `prepareForReuse`. A row that changes kind under its ID
        // does keep the cell, so drop what the other kind left there.
        if let configured = cell.configuredTimelineKind, configured != kind {
            cell.releaseToolHeaderAccessibility()
            cell.isStreamingAssistant = false
            cell.invalidateStreamingHeightCache()
            cell.cancelTimelinePreparationDemand()
            cell.accessibilityIdentifier = nil
            cell.accessibilityElementsHidden = false
        }
        cell.configuredTimelineKind = kind

        switch kind {
        case .assistant:
            cell.bindTimelinePreparationDemand(itemID: itemID) { [weak self] in
                self?.preparationRunway.cancel(itemID: itemID, demand: .visible)
            }
            // Set streaming flag for self-sizing throttle. When streaming,
            // the cell skips expensive auto layout on alternate ticks.
            let isStreaming = isAssistantStreamingPresentationActive
                && streamingAssistantID == itemID
            cell.isStreamingAssistant = isStreaming
            if !isStreaming {
                cell.invalidateStreamingHeightCache()
            }
            configureNativeCell(
                cell,
                itemID: itemID,
                rowLabel: "assistant"
            ) { item in
                self.assistantRowConfiguration(itemID: itemID, item: item)
            }
        case .user:
            configureNativeCell(
                cell,
                itemID: itemID,
                rowLabel: "user"
            ) { item in
                if let line = self.agentMessageLine(itemID: itemID, item: item) { return line }
                let row = self.userRowConfiguration(itemID: itemID, item: item)
                if TimelineReducer.askAnswerToolCallID(itemID: itemID) != nil {
                    self.drawnAskRecapByID[itemID] = row?.askRecap != nil
                }
                return row
            }
        case .thinking:
            configureNativeCell(
                cell,
                itemID: itemID,
                rowLabel: "thinking"
            ) { item in
                self.thinkingRowConfiguration(itemID: itemID, item: item)
            }
        case .tool:
            configureNativeCell(
                cell,
                itemID: itemID,
                rowLabel: "tool"
            ) { item in
                if let collectionView = self.collectionView {
                    self.ensurePreviewOnlyExpandedToolOutputLoadedIfNeeded(
                        itemID: itemID,
                        item: item,
                        in: collectionView
                    )
                }
                return self.toolRowConfiguration(itemID: itemID, item: item)
            }
        case .audio:
            configureNativeCell(
                cell,
                itemID: itemID,
                rowLabel: "audio"
            ) { item in
                self.audioRowConfiguration(item: item)
            }
        case .system:
            configureNativeCell(
                cell,
                itemID: itemID,
                rowLabel: "system"
            ) { item in
                self.systemEventRowConfiguration(itemID: itemID, item: item)
            }
        case .compaction:
            configureNativeCell(
                cell,
                itemID: itemID,
                rowLabel: "compaction"
            ) { item in
                self.systemEventRowConfiguration(itemID: itemID, item: item)
            }
        case .error:
            configureNativeCell(
                cell,
                itemID: itemID,
                rowLabel: "error"
            ) { item in
                self.errorRowConfiguration(itemID: itemID, item: item)
            }
        case .missingItem:
            applyNativeFrictionRow(
                to: cell,
                title: "\u{26a0}\u{fe0f} Timeline row unavailable",
                detail: "Timeline item missing from snapshot.",
                rowType: "placeholder"
            )
        case .loadMore:
            let configureStartNs = ChatTimelinePerf.timestampNs()
            cell.contentConfiguration = LoadMoreTimelineRowConfiguration(
                onRequestEarlier: { [weak self] in self?.onShowEarlier?() },
                isFailed: earlierRowsFailed
            )
            cell.backgroundConfiguration = UIBackgroundConfiguration.clear()
            cell.contentView.clipsToBounds = true
            ChatTimelinePerf.recordCellConfigure(
                rowType: "load_more",
                durationMs: ChatTimelinePerf.elapsedMs(since: configureStartNs)
            )
        case .working:
            let configureStartNs = ChatTimelinePerf.timestampNs()
            // The turn's clock, from the prompt that started it: the newest user or
            // agent message (a steer restarts it).
            let turnStartedAt = reducer?.items.last { item in
                switch item {
                case .userMessage, .agentMessage: true
                default: false
                }
            }?.timestamp
            cell.contentConfiguration = WorkingIndicatorTimelineRowConfiguration(
                modelId: currentModel,
                surface: currentExtensionSurface,
                turnStartedAt: turnStartedAt
            )
            cell.backgroundConfiguration = UIBackgroundConfiguration.clear()
            cell.contentView.clipsToBounds = true
            ChatTimelinePerf.recordCellConfigure(
                rowType: "working_indicator",
                durationMs: ChatTimelinePerf.elapsedMs(since: configureStartNs)
            )
        case .quietWork:
            let configureStartNs = ChatTimelinePerf.timestampNs()
            guard let workLine = currentWorkLineByID[itemID] else {
                applyNativeFrictionRow(
                    to: cell,
                    title: "Work row unavailable",
                    detail: "Synthetic quiet-mode row missing from snapshot.",
                    rowType: "quiet_work_placeholder",
                    startNs: configureStartNs
                )
                return
            }

            let onTap = { [weak self] in
                guard let self, let collectionView = self.collectionView else { return }
                self.toggleQuietWorkLine(workLine, in: collectionView)
            }
            if itemID == currentWorkingRowLineID {
                // The running turn: one row for the indicator and its work.
                cell.contentConfiguration = WorkingIndicatorTimelineRowConfiguration(
                    modelId: currentModel,
                    surface: currentExtensionSurface,
                    work: WorkingRowWork(workLine: workLine, onTap: onTap)
                )
            } else {
                cell.contentConfiguration = QuietWorkLineTimelineRowConfiguration(
                    workLine: workLine,
                    onTap: onTap
                )
            }
            cell.backgroundConfiguration = UIBackgroundConfiguration.clear()
            cell.contentView.clipsToBounds = true
            ChatTimelinePerf.recordCellConfigure(
                rowType: "quiet_work",
                durationMs: ChatTimelinePerf.elapsedMs(since: configureStartNs)
            )
        case .childTail:
            let configureStartNs = ChatTimelinePerf.timestampNs()
            guard let tail = currentChildTailByID[itemID] else {
                applyNativeFrictionRow(
                    to: cell,
                    title: "Subagent row unavailable",
                    detail: "Synthetic child-tail row missing from snapshot.",
                    rowType: "child_tail_placeholder",
                    startNs: configureStartNs
                )
                return
            }
            let tailSessionId = tail.reference.sessionId
            cell.contentConfiguration = ChildTailTimelineRowConfiguration(tail: tail) { [weak self] in
                self?.onOpenSession?(tailSessionId)
            }
            cell.backgroundConfiguration = UIBackgroundConfiguration.clear()
            cell.contentView.clipsToBounds = true
            ChatTimelinePerf.recordCellConfigure(
                rowType: "child_tail",
                durationMs: ChatTimelinePerf.elapsedMs(since: configureStartNs)
            )
        case .liveStream:
            let configureStartNs = ChatTimelinePerf.timestampNs()
            guard let tail = currentLiveStreamByID[itemID] else {
                applyNativeFrictionRow(
                    to: cell,
                    title: "Live view unavailable",
                    detail: "Synthetic live-stream row missing from snapshot.",
                    rowType: "live_stream_placeholder",
                    startNs: configureStartNs
                )
                return
            }
            cell.contentConfiguration = LiveStreamTimelineRowConfiguration(tail: tail)
            cell.backgroundConfiguration = UIBackgroundConfiguration.clear()
            cell.contentView.clipsToBounds = true
            ChatTimelinePerf.recordCellConfigure(
                rowType: "live_stream",
                durationMs: ChatTimelinePerf.elapsedMs(since: configureStartNs)
            )
        case .mcpApp:
            let configureStartNs = ChatTimelinePerf.timestampNs()
            guard let tail = currentMcpAppByID[itemID], let mcpApps else {
                applyNativeFrictionRow(
                    to: cell,
                    title: "View unavailable",
                    detail: "Synthetic view row missing from snapshot.",
                    rowType: "mcp_app_placeholder",
                    startNs: configureStartNs
                )
                return
            }
            cell.contentConfiguration = McpAppTimelineRowConfiguration(
                tail: tail, access: mcpApps, themeID: ThemeRuntimeState.currentThemeID(), draft: { [weak self] in self?.onDraft?($0) ?? false }
            )
            cell.backgroundConfiguration = UIBackgroundConfiguration.clear()
            cell.contentView.clipsToBounds = true
            ChatTimelinePerf.recordCellConfigure(
                rowType: "mcp_app",
                durationMs: ChatTimelinePerf.elapsedMs(since: configureStartNs)
            )
        }
    }

    private static func isCompactionMessage(_ message: String) -> Bool {
        compactionPresentation(from: message) != nil
    }

    /// Whether `itemID`'s row is drawn as another kind than the one its cell
    /// was last configured with.
    func cellKindChanged(_ itemID: String) -> Bool {
        guard let dequeued = dequeuedCellKindByID[itemID] else { return false }
        return dequeued != TimelineCellFactory.kind(
            itemID: itemID,
            itemByID: currentItemByID,
            isCompactionMessage: Self.isCompactionMessage
        )
    }

    /// Every row whose kind changed since its cell was configured, whether or
    /// not an apply counted it as changed. A kept cell for a row that just
    /// scrolled off screen comes back without the data source, so nothing else
    /// redraws it: a full apply reconfigures these rows once, then forgets the
    /// ones that have no cell left.
    func cellKindChangedIDs() -> [String] {
        dequeuedCellKindByID.keys.filter(cellKindChanged)
    }

    // MARK: - Cell Configuration Helpers

    private func configureNativeCell(
        _ cell: SafeSizingCell,
        itemID: String,
        rowLabel: String,
        builder: (ChatItem) -> (any UIContentConfiguration)?
    ) {
        let configureStartNs = ChatTimelinePerf.timestampNs()
        cell.accessibilityIdentifier = "chat.timeline.row.\(itemID)"

        guard let item = currentItemByID[itemID],
              toolOutputStore != nil,
              reducer != nil,
              toolArgsStore != nil,
              toolDetailsStore != nil,
              sessionContent != nil,
              audioPlayer != nil
        else {
            applyNativeFrictionRow(
                to: cell,
                title: "\u{26a0}\u{fe0f} Timeline row unavailable",
                detail: "Native timeline dependencies missing.",
                rowType: "placeholder",
                startNs: configureStartNs
            )
            return
        }

        guard let nativeConfig = builder(item) else {
            Self.reportNativeRendererGap("Native \(rowLabel) configuration missing.")
            applyNativeFrictionRow(
                to: cell,
                title: "\u{26a0}\u{fe0f} Native \(rowLabel) row unavailable",
                detail: "Native \(rowLabel) renderer gap.",
                rowType: "\(rowLabel)_native_failsafe",
                startNs: configureStartNs
            )
            return
        }

        let configured = toolHeaderConfiguration(nativeConfig, item: item, itemID: itemID)
        let toolContext: ChatTimelinePerf.ToolCellContext?
        if case .toolCall(_, let tool, _, _, let outputByteCount, _, _) = item {
            if let toolConfig = configured as? ToolTimelineRowConfiguration {
                toolContext = ChatTimelinePerf.ToolCellContext(
                    tool: tool,
                    isExpanded: toolConfig.isExpanded,
                    contentType: toolConfig.expandedContent.map(Self.contentTypeName) ?? "collapsed",
                    outputBytes: outputByteCount
                )
            } else if configured is CollapsedToolTimelineRowConfiguration {
                toolContext = ChatTimelinePerf.ToolCellContext(
                    tool: tool,
                    isExpanded: false,
                    contentType: "collapsed",
                    outputBytes: outputByteCount
                )
            } else {
                toolContext = nil
            }
        } else {
            toolContext = nil
        }

        applyNativeRow(
            to: cell,
            configuration: configured,
            rowType: "\(rowLabel)_native",
            startNs: configureStartNs,
            toolContext: toolContext
        )
    }

    private func toolHeaderConfiguration(
        _ configuration: any UIContentConfiguration,
        item: ChatItem,
        itemID: String
    ) -> any UIContentConfiguration {
        guard Self.toolHeaderExpandsOnSelection(item) else { return configuration }
        // Ask rows expand for inspection on the same owner as every other tool
        // tap. A nil activation is the non-expandable case.
        let activation: (() -> Bool)? = { [weak self] in
            guard let self, let collectionView = self.collectionView else { return false }
            return self.activateToolHeader(itemID: itemID, in: collectionView)
        }
        if var toolConfig = configuration as? ToolTimelineRowConfiguration {
            toolConfig.onHeaderActivate = activation
            return toolConfig
        }
        if let collapsed = configuration as? CollapsedToolTimelineRowConfiguration {
            var chrome = collapsed.chrome
            chrome.onHeaderActivate = activation
            return CollapsedToolTimelineRowConfiguration(chrome: chrome)
        }
        return configuration
    }

    /// Tool-cell chrome whose collection tap expands. Terminal custom events
    /// use that cell; other custom cards do not.
    private static func toolHeaderExpandsOnSelection(_ item: ChatItem) -> Bool {
        switch item {
        case .toolCall:
            return true
        case .customEvent(_, _, let presentation):
            return presentation.terminalOutput != nil
        default:
            return false
        }
    }

    private static func contentTypeName(
        _ content: ToolPresentationBuilder.ToolExpandedContent
    ) -> String {
        switch content {
        case .bash: return "bash"
        case .diff: return "diff"
        case .code: return "code"
        case .markdown: return "markdown"
        case .document(let family): return family.kindName
        case .readMedia: return "readMedia"
        case .audioMessage: return "audioMessage"
        case .status: return "status"
        case .text: return "text"
        case .notebook: return "notebook"
        }
    }

    private func applyNativeRow(
        to cell: SafeSizingCell,
        configuration: any UIContentConfiguration,
        rowType: String,
        startNs: UInt64,
        toolContext: ChatTimelinePerf.ToolCellContext? = nil
    ) {
        cell.releaseToolHeaderAccessibility()
        cell.contentConfiguration = configuration
        if configuration is ToolTimelineRowConfiguration {
            cell.bindToolHeaderContentView(Self.firstSubview(
                ofType: ToolTimelineRowContentView.self, in: cell.contentView
            ))
        } else if configuration is CollapsedToolTimelineRowConfiguration {
            cell.bindToolHeaderContentView(Self.firstSubview(
                ofType: CollapsedToolTimelineRowContentView.self, in: cell.contentView
            ))
        } else {
            cell.bindToolHeaderContentView(nil)
        }
        cell.backgroundConfiguration = UIBackgroundConfiguration.clear()
        // Re-enforce clipping immediately — UIKit resets contentView.clipsToBounds
        // when applying content configurations, and layoutSubviews won't fire until
        // the next display link tick. Without this, cells overflow during streaming
        // when layoutIfNeeded is skipped.
        cell.contentView.clipsToBounds = true
        ChatTimelinePerf.recordCellConfigure(
            rowType: rowType,
            durationMs: ChatTimelinePerf.elapsedMs(since: startNs),
            toolContext: toolContext
        )
    }

    private func applyNativeFrictionRow(
        to cell: SafeSizingCell,
        title: String,
        detail: String,
        rowType: String,
        startNs: UInt64 = ChatTimelinePerf.timestampNs()
    ) {
        var fallback = UIListContentConfiguration.subtitleCell()
        fallback.text = title
        fallback.secondaryText = detail
        fallback.textProperties.font = AppFont.monoMediumSemibold
        fallback.textProperties.color = UIColor.themeOrange
        fallback.secondaryTextProperties.font = AppFont.mono
        fallback.secondaryTextProperties.color = UIColor.themeComment
        cell.releaseToolHeaderAccessibility()
        cell.contentConfiguration = fallback
        cell.backgroundConfiguration = UIBackgroundConfiguration.clear()
        cell.contentView.clipsToBounds = true
        ChatTimelinePerf.recordCellConfigure(
            rowType: rowType,
            durationMs: ChatTimelinePerf.elapsedMs(since: startNs)
        )
    }

    private static func reportNativeRendererGap(_ message: String) {
        #if DEBUG
            NSLog("\u{26a0}\u{fe0f} [TimelineNativeGap] %@", message)
        #endif
    }
}
