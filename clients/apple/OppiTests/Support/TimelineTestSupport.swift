import Foundation
import Testing
import UIKit
@testable import Oppi

/// A Markdown table as a message draws it when it fits: the tab-stop text of a
/// real table view, applied at a width the table fits in.
@MainActor
func timelineClipTableText(
    headers: [[MarkdownInline]],
    rows: [[[MarkdownInline]]],
    alignments: [MarkdownTableAlignment?] = [],
    palette: ThemePalette
) throws -> NSAttributedString {
    let table = NativeTableBlockView()
    table.frame = CGRect(x: 0, y: 0, width: 4000, height: 800)
    table.apply(headers: headers, rows: rows, alignments: alignments, palette: palette)
    table.layoutIfNeeded()
    return try #require(table.debugClipTextForTesting, "The table draws as tab-stop text")
}

@MainActor
func timelineAllLabels(in root: UIView) -> [UILabel] {
    var labels: [UILabel] = []
    if let label = root as? UILabel {
        labels.append(label)
    }

    for child in root.subviews {
        labels.append(contentsOf: timelineAllLabels(in: child))
    }

    return labels
}

@MainActor
func timelineAllViews(in root: UIView) -> [UIView] {
    var views: [UIView] = [root]
    for child in root.subviews {
        views.append(contentsOf: timelineAllViews(in: child))
    }
    return views
}

@MainActor
func timelineViewIsVisible(_ view: UIView) -> Bool {
    var current: UIView? = view
    while let candidate = current {
        if candidate.isHidden { return false }
        current = candidate.superview
    }
    return true
}

@MainActor
func timelineAllTextViews(in root: UIView) -> [UITextView] {
    var textViews: [UITextView] = []
    if let textView = root as? UITextView {
        textViews.append(textView)
    }

    for child in root.subviews {
        textViews.append(contentsOf: timelineAllTextViews(in: child))
    }

    return textViews
}

/// Find all text-rendering views (UILabel + UITextView) in depth-first order.
@MainActor
func timelineAllTextRenderViews(in root: UIView) -> [UIView] {
    var textViews: [UIView] = []

    if root is UILabel || root is UITextView {
        textViews.append(root)
    }

    for child in root.subviews {
        textViews.append(contentsOf: timelineAllTextRenderViews(in: child))
    }

    return textViews
}

/// Find the first UITextView anywhere in the view hierarchy.
@MainActor
func timelineFirstTextView(in root: UIView) -> UITextView? {
    timelineAllTextViews(in: root).first
}

/// Find the first view of a specific type anywhere in the view hierarchy.
@MainActor
func timelineFirstView<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
    if let match = root as? T { return match }
    for child in root.subviews {
        if let found = timelineFirstView(ofType: type, in: child) { return found }
    }
    return nil
}

@MainActor
func timelineAllImageViews(in root: UIView) -> [UIImageView] {
    var views: [UIImageView] = []
    if let iv = root as? UIImageView { views.append(iv) }
    for child in root.subviews { views.append(contentsOf: timelineAllImageViews(in: child)) }
    return views
}

@MainActor
func timelineAllGestureRecognizers(in root: UIView) -> [UIGestureRecognizer] {
    var recognizers: [UIGestureRecognizer] = root.gestureRecognizers ?? []
    for child in root.subviews {
        recognizers.append(contentsOf: timelineAllGestureRecognizers(in: child))
    }
    return recognizers
}

@MainActor
func assertHasDoubleTapGesture(in root: UIView) {
    let recognizers = timelineAllGestureRecognizers(in: root)
    let hasDoubleTap = recognizers.contains {
        guard let tap = $0 as? UITapGestureRecognizer else { return false }
        return tap.numberOfTapsRequired == 2
    }
    #expect(hasDoubleTap)
}

@MainActor
func timelineAllScrollViews(in root: UIView) -> [UIScrollView] {
    var views: [UIScrollView] = []
    if let scrollView = root as? UIScrollView { views.append(scrollView) }
    for child in root.subviews { views.append(contentsOf: timelineAllScrollViews(in: child)) }
    return views
}

@MainActor
func timelineRenderedText(of label: UILabel) -> String {
    label.attributedText?.string ?? label.text ?? ""
}

@MainActor
func timelineRenderedText(of textView: UITextView) -> String {
    textView.attributedText?.string ?? textView.text ?? ""
}

@MainActor
func timelineRenderedText(of view: UIView) -> String {
    if let label = view as? UILabel {
        return timelineRenderedText(of: label)
    }
    if let textView = view as? UITextView {
        return timelineRenderedText(of: textView)
    }
    return ""
}

/// Attributed text of every visible cell of a markdown table in either mode.
@MainActor
func timelineRenderedTableCells(in tableView: NativeTableBlockView) -> [NSAttributedString] {
    if let grid = timelineFirstView(ofType: MarkdownTableGridView.self, in: tableView),
       !grid.isHidden,
       let layout = grid.layout {
        return layout.cells.flatMap { $0 }
    }
    return timelineAllTextViews(in: tableView)
        .filter { !$0.isHidden }
        .compactMap(\.attributedText)
}

/// Join visible text from a markdown table in either clip or wrap mode.
@MainActor
func timelineRenderedTableText(in tableView: NativeTableBlockView) -> String {
    // A wrap grid is drawn from its layout, not from a text view per cell.
    if let grid = timelineFirstView(ofType: MarkdownTableGridView.self, in: tableView),
       !grid.isHidden,
       let layout = grid.layout {
        return layout.cells.flatMap { $0 }
            .map(\.string)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n")
    }
    return timelineAllTextViews(in: tableView)
        .filter { !$0.isHidden }
        .map { timelineRenderedText(of: $0) }
        .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        .joined(separator: "\n")
}

/// Height a finished assistant row adds below its Markdown for the read-aloud
/// bar (bar plus spacing); 0 while the bar is hidden.
@MainActor
func assistantActionBarHeight(in row: UIView) -> CGFloat {
    guard let markdown = timelineFirstView(ofType: AssistantMarkdownContentView.self, in: row),
          let content = markdown.superview as? UIStackView else { return 0 }
    return content.bounds.height - markdown.bounds.height
}

@MainActor
func timelineActionTitles(in menu: UIMenu) -> [String] {
    menu.children.compactMap { ($0 as? UIAction)?.title }
}

actor TimelineFetchProbe {
    private var startedCount = 0
    private var canceledCount = 0

    func markStarted() {
        startedCount += 1
    }

    func markCanceled() {
        canceledCount += 1
    }

    func snapshot() -> (started: Int, canceled: Int) {
        (startedCount, canceledCount)
    }
}

@MainActor
final class TimelineScrollMetricsCollectionView: UICollectionView {
    var testContentSize: CGSize = .zero
    var testAdjustedContentInset: UIEdgeInsets = .zero
    var testVisibleIndexPaths: [IndexPath] = []
    var testIsTracking = false
    var testIsDragging = false
    var testIsDecelerating = false

    override var contentSize: CGSize {
        get { testContentSize }
        set { testContentSize = newValue }
    }

    override var adjustedContentInset: UIEdgeInsets {
        testAdjustedContentInset
    }

    override var indexPathsForVisibleItems: [IndexPath] {
        testVisibleIndexPaths
    }

    override var isTracking: Bool {
        testIsTracking
    }

    override var isDragging: Bool {
        testIsDragging
    }

    override var isDecelerating: Bool {
        testIsDecelerating
    }

    init(frame: CGRect) {
        super.init(frame: frame, collectionViewLayout: UICollectionViewFlowLayout())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }
}

@MainActor
func timelineOffsetY(forDistanceFromBottom distance: CGFloat, in collectionView: TimelineScrollMetricsCollectionView) -> CGFloat {
    let insets = collectionView.adjustedContentInset
    let visibleHeight = collectionView.bounds.height - insets.top - insets.bottom
    return max(-insets.top, collectionView.contentSize.height - visibleHeight - distance)
}

@MainActor
struct TimelineTestHarness {
    let sessionId: String
    let coordinator: ChatTimelineController
    let collectionView: UICollectionView
    let reducer: TimelineReducer
    let toolOutputStore: ToolOutputStore
    let toolArgsStore: ToolArgsStore
    let toolSegmentStore: ToolSegmentStore
    let connection: ServerConnection
    let scrollController: ChatScrollController
    let audioPlayer: AudioPlayerService
}

@MainActor
extension TimelineTestHarness {
    func applyAndLayout(
        items: [ChatItem] = [
            .toolCall(
                id: "tool-1",
                tool: "bash",
                argsSummary: "echo hi",
                outputPreview: "hi",
                outputByteCount: 128,
                isError: false,
                isDone: true
            ),
        ],
        hiddenCount: Int = 0,
        renderWindowStep: Int = 50,
        isBusy: Bool = false,
        streamingAssistantID: String? = nil,
        reviewCommentSelectionRouter: ReviewCommentSelectionRouter? = nil,
        onShowEarlier: @escaping () -> Void = {}
    ) {
        let config = makeTimelineConfiguration(
            items: items,
            hiddenCount: hiddenCount,
            renderWindowStep: renderWindowStep,
            isBusy: isBusy,
            streamingAssistantID: streamingAssistantID,
            onShowEarlier: onShowEarlier,
            sessionId: sessionId,
            reducer: reducer,
            toolOutputStore: toolOutputStore,
            toolArgsStore: toolArgsStore,
            toolSegmentStore: toolSegmentStore,
            connection: connection,
            scrollController: scrollController,
            audioPlayer: audioPlayer,
            reviewCommentSelectionRouter: reviewCommentSelectionRouter
        )
        coordinator.apply(configuration: config, to: collectionView)
        collectionView.layoutIfNeeded()
    }

    /// Apply the reducer's current state using reducer-owned tool stores.
    ///
    /// Use this when tests drive `TimelineReducer.processBatch(...)` and want
    /// collection rendering to reflect the same authoritative tool args/output.
    func applyReducerState(
        hiddenCount: Int = 0,
        renderWindowStep: Int = 50,
        isBusy: Bool = false,
        onShowEarlier: @escaping () -> Void = {},
        scrollCommand: ChatTimelineScrollCommand? = nil
    ) {
        let config = makeTimelineConfiguration(
            items: reducer.items,
            hiddenCount: hiddenCount,
            renderWindowStep: renderWindowStep,
            isBusy: isBusy,
            streamingAssistantID: reducer.streamingAssistantID,
            onShowEarlier: onShowEarlier,
            scrollCommand: scrollCommand,
            sessionId: sessionId,
            reducer: reducer,
            toolOutputStore: reducer.toolOutputStore,
            toolArgsStore: reducer.toolArgsStore,
            toolSegmentStore: reducer.toolSegmentStore,
            connection: connection,
            scrollController: scrollController,
            audioPlayer: audioPlayer
        )
        coordinator.apply(configuration: config, to: collectionView)
        collectionView.layoutIfNeeded()
    }
}

@MainActor
struct WindowedTimelineHarness {
    let window: UIWindow
    let harness: TimelineTestHarness

    var sessionId: String { harness.sessionId }
    var coordinator: ChatTimelineController { harness.coordinator }
    var collectionView: UICollectionView { harness.collectionView }
    var reducer: TimelineReducer { harness.reducer }
    var toolOutputStore: ToolOutputStore { harness.toolOutputStore }
    var toolArgsStore: ToolArgsStore { harness.toolArgsStore }
    var toolSegmentStore: ToolSegmentStore { harness.toolSegmentStore }
    var connection: ServerConnection { harness.connection }
    var scrollController: ChatScrollController { harness.scrollController }
    var audioPlayer: AudioPlayerService { harness.audioPlayer }

    func applyItems(
        _ items: [ChatItem],
        hiddenCount: Int = 0,
        renderWindowStep: Int = 50,
        isBusy: Bool = true,
        streamingID: String? = nil,
        reviewCommentSelectionRouter: ReviewCommentSelectionRouter? = nil,
        onShowEarlier: @escaping () -> Void = {}
    ) {
        harness.applyAndLayout(
            items: items,
            hiddenCount: hiddenCount,
            renderWindowStep: renderWindowStep,
            isBusy: isBusy,
            streamingAssistantID: streamingID,
            reviewCommentSelectionRouter: reviewCommentSelectionRouter,
            onShowEarlier: onShowEarlier
        )
    }

    func applyReducerState(
        hiddenCount: Int = 0,
        renderWindowStep: Int = 50,
        isBusy: Bool = false,
        onShowEarlier: @escaping () -> Void = {},
        scrollCommand: ChatTimelineScrollCommand? = nil
    ) {
        harness.applyReducerState(
            hiddenCount: hiddenCount,
            renderWindowStep: renderWindowStep,
            isBusy: isBusy,
            onShowEarlier: onShowEarlier,
            scrollCommand: scrollCommand
        )
    }
}

@MainActor
func makeTimelineHarness(sessionId: String) -> TimelineTestHarness {
    let collectionView = UICollectionView(
        frame: CGRect(x: 0, y: 0, width: 390, height: 844),
        collectionViewLayout: UICollectionViewFlowLayout()
    )

    return makeTimelineHarness(sessionId: sessionId, collectionView: collectionView)
}

@MainActor
func makeWindowedTimelineHarness(
    sessionId: String,
    frame: CGRect = CGRect(x: 0, y: 0, width: 390, height: 844),
    useAnchoredCollectionView: Bool = true,
    window sceneWindow: UIWindow? = nil
) -> WindowedTimelineHarness {
    // Tool rows grow a one-time tip banner while the app's persisted tip state says the tip was never shown
    // (UserDefaults `oppi.featureEducationTips.shownTipIDs.v1`). On an app freshly installed on the
    // simulator the first tool row in the process shows it, so a layout test that measures a row before and
    // after its async render saw the row change height: AssistantMarkdownLayoutTests' Mermaid tests
    // failed on every run after an uninstall and passed from the second run on. Windowed layout tests
    // measure rows, not tips, so mark the tool tips shown; tests that want the banner force it
    // (`forcesInlineFeatureTipsForTesting`), which ignores this state.
    // The mark is deliberately left in place for the rest of the process: putting the previous history back
    // when the last harness goes (tried: restoring it, a volatile store, an occupied presenter) makes
    // asyncMermaidRenderReflowsTimelineWithoutUserTouch fail again on a fresh install, so that test depends
    // on the history staying marked after the harnesses are gone (cause not found; tracked as a follow-up).
    // The pool's per-run uninstall bounds the leak to one run's process, and tests that expect a first-run
    // tip already cannot rely on it: they `resetForTesting()` and force it.
    for descriptor in [FeatureEducationTips.openToolDetails, FeatureEducationTips.toolOutputShortcuts] {
        FeatureEducationTipPresentationStore.standard.markShown(id: descriptor.id)
    }
    let window = sceneWindow ?? makeTestWindow(frame: frame)
    let layout = ChatTimelineController.makeTestLayout()
    let collectionView: UICollectionView

    if useAnchoredCollectionView {
        collectionView = AnchoredCollectionView(frame: window.bounds, collectionViewLayout: layout)
    } else {
        collectionView = UICollectionView(frame: window.bounds, collectionViewLayout: layout)
    }

    collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    window.addSubview(collectionView)
    window.makeKeyAndVisible()

    let harness = makeTimelineHarness(sessionId: sessionId, collectionView: collectionView)
    return WindowedTimelineHarness(window: window, harness: harness)
}

@MainActor
private func makeTimelineHarness(sessionId: String, collectionView: UICollectionView) -> TimelineTestHarness {
    let coordinator = ChatTimelineController()
    coordinator.debugInstallResourcePressureSnapshotForTesting(.nominal)
    coordinator.configureDataSource(collectionView: collectionView)

    let reducer = TimelineReducer()
    let toolOutputStore = ToolOutputStore()
    let toolArgsStore = ToolArgsStore()
    let toolSegmentStore = ToolSegmentStore()
    let connection = ServerConnection()
    let scrollController = ChatScrollController()
    let audioPlayer = AudioPlayerService()

    let initial = makeTimelineConfiguration(
        sessionId: sessionId,
        reducer: reducer,
        toolOutputStore: toolOutputStore,
        toolArgsStore: toolArgsStore,
        toolSegmentStore: toolSegmentStore,
        connection: connection,
        scrollController: scrollController,
        audioPlayer: audioPlayer
    )
    coordinator.apply(configuration: initial, to: collectionView)

    return TimelineTestHarness(
        sessionId: sessionId,
        coordinator: coordinator,
        collectionView: collectionView,
        reducer: reducer,
        toolOutputStore: toolOutputStore,
        toolArgsStore: toolArgsStore,
        toolSegmentStore: toolSegmentStore,
        connection: connection,
        scrollController: scrollController,
        audioPlayer: audioPlayer
    )
}

@MainActor
func makeTimelineConfiguration(
    items: [ChatItem] = [
        .toolCall(
            id: "tool-1",
            tool: "bash",
            argsSummary: "echo hi",
            outputPreview: "hi",
            outputByteCount: 128,
            isError: false,
            isDone: true
        ),
    ],
    fullTimelineItemIDs: [String]? = nil,
    displayRows: [TimelineDisplayRow]? = nil,
    workLineByID: [String: QuietTimelineWorkLine] = [:],
    hiddenCount: Int = 0,
    renderWindowStep: Int = 50,
    isBusy: Bool = false,
    streamingAssistantID: String? = nil,
    liveRowIDs: Set<String> = [],
    onShowEarlier: @escaping () -> Void = {},
    onOpenChatReader: ((ChatReaderPayload) -> Void)? = nil,
    scrollCommand: ChatTimelineScrollCommand? = nil,
    sessionId: String,
    reducer: TimelineReducer,
    toolOutputStore: ToolOutputStore,
    toolArgsStore: ToolArgsStore,
    toolSegmentStore: ToolSegmentStore = ToolSegmentStore(),
    connection: ServerConnection,
    scrollController: ChatScrollController,
    audioPlayer: AudioPlayerService,
    onBackSwipe: @escaping () -> Void = {},
    onQuietWorkLineToggle: @escaping (String) -> Void = { _ in },
    topOverlap: CGFloat = 0,
    bottomOverlap: CGFloat = 0,
    reviewCommentSelectionRouter: ReviewCommentSelectionRouter? = nil,
    workspaceId: String? = "ws-test",
    serverId: String? = nil,
    routeScope: SessionRouteScope? = nil,
    ownsTimelineProjection: Bool = false,
    quietModeEnabled: Bool = false,
    chromeStyle: ChatTimelineChromeStyle = .standard,
    sessionManager: ChatSessionManager? = nil,
    hasOlderServerPage: Bool = false,
    openDestination: ChatTimelineOpenDestination? = nil,
    loadOlderPage: (@MainActor (_ isAutomatic: Bool) async -> Bool)? = nil,
    readAloudAvailable: Bool = false,
    extensionSurface: SessionExtensionSurface? = nil
) -> ChatTimelineConfiguration {
    var configuration = ChatTimelineConfiguration(
        items: items,
        displayRows: displayRows,
        workLineByID: workLineByID,
        fullTimelineItemIDs: fullTimelineItemIDs,
        hiddenCount: hiddenCount,
        hasOlderServerPage: hasOlderServerPage,
        renderWindowStep: renderWindowStep,
        isBusy: isBusy,
        streamingAssistantID: streamingAssistantID,
        sessionId: sessionId,
        serverId: serverId,
        workspaceId: workspaceId,
        readAloudAvailable: readAloudAvailable,
        routeScope: routeScope,
        onFork: { _ in },
        onOpenChatReader: onOpenChatReader,
        onBackSwipe: onBackSwipe,
        onQuietWorkLineToggle: onQuietWorkLineToggle,
        onShowEarlier: onShowEarlier,
        scrollCommand: scrollCommand,
        scrollController: scrollController,
        reducer: reducer,
        toolOutputStore: toolOutputStore,
        toolArgsStore: toolArgsStore,
        toolSegmentStore: toolSegmentStore,
        sessionContent: connection.sessionContent,
        iconAssetCache: connection.iconAssetCache,
        openDestination: openDestination,
        loadOlderPage: loadOlderPage,
        extensionSurface: extensionSurface,
        audioPlayer: audioPlayer,
        reviewCommentSelectionRouter: reviewCommentSelectionRouter,
        topOverlap: topOverlap,
        bottomOverlap: bottomOverlap,
        ownsTimelineProjection: ownsTimelineProjection,
        quietModeEnabled: quietModeEnabled,
        chromeStyle: chromeStyle,
        sessionManager: sessionManager
    )
    configuration.liveRowIDs = liveRowIDs
    return configuration
}

@MainActor
func configuredTimelineCell(
    in collectionView: UICollectionView,
    item: Int,
    section: Int = 0
) throws -> UICollectionViewCell {
    let indexPath = IndexPath(item: item, section: section)

    // Never call dataSource.collectionView(_:cellForItemAt:) directly in tests.
    // UIKit expects dequeued cells to flow through its normal display pipeline;
    // bypassing that can trip diffable snapshot assertions on reconfigure.
    collectionView.layoutIfNeeded()
    if let cell = collectionView.cellForItem(at: indexPath) {
        return cell
    }

    collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
    collectionView.layoutIfNeeded()

    return try #require(collectionView.cellForItem(at: indexPath))
}

@MainActor
func timelineToolRowConfiguration(
    from config: (any UIContentConfiguration)?
) -> ToolTimelineRowConfiguration? {
    if let full = config as? ToolTimelineRowConfiguration {
        return full
    }
    if let collapsed = config as? CollapsedToolTimelineRowConfiguration {
        return collapsed.chrome
    }
    return nil
}

@MainActor
func expectTimelineRowsUseConfigurationType<T>(
    in collectionView: UICollectionView,
    items: [Int],
    section: Int = 0,
    as type: T.Type
) throws {
    for item in items {
        let cell = try configuredTimelineCell(in: collectionView, item: item, section: section)
        #expect(cell.contentConfiguration is T, "Expected \(type) at item \(item)")
    }
}

@MainActor
func setTimelineUserScrollOffsetY(_ collectionView: UICollectionView, _ rawOffsetY: CGFloat) {
    if let anchoredCV = collectionView as? AnchoredCollectionView {
        anchoredCV.clearExpandCollapseAnchor()
        anchoredCV.applyOffsetCorrection(rawOffsetY, freezeUntilCapture: true)
        settleTimelineLayout(collectionView)
    } else {
        collectionView.contentOffset.y = rawOffsetY
    }
}

@MainActor
func settleTimelineLayout(_ collectionView: UICollectionView, passes: Int = 2) {
    for _ in 0..<max(1, passes) {
        collectionView.setNeedsLayout()
        collectionView.layoutIfNeeded()
    }
}

func timelineDuplicateIDs(in items: [ChatItem]) -> [String] {
    var counts: [String: Int] = [:]
    for id in items.map(\.id) {
        counts[id, default: 0] += 1
    }
    return counts
        .filter { $0.value > 1 }
        .map(\.key)
        .sorted()
}

func timelineToolRowCount(for itemID: String, in items: [ChatItem]) -> Int {
    items.reduce(into: 0) { count, item in
        guard case .toolCall(let id, _, _, _, _, _, _) = item,
              id == itemID else {
            return
        }
        count += 1
    }
}

func waitForTimelineCondition(
    timeoutMs: Int,
    pollMs: Int = 10,
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(timeoutMs))

    while ContinuousClock.now < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(for: .milliseconds(pollMs))
    }

    return await condition()
}

func makeTimelineToolConfiguration(
    itemID: String = "tool-row-test-item",
    title: String = "$ bash",
    preview: String? = nil,
    expandedContent: ToolPresentationBuilder.ToolExpandedContent? = nil,
    copyCommandText: String? = nil,
    copyOutputText: String? = nil,
    languageBadge: String? = nil,
    trailing: String? = nil,
    titleLineBreakMode: NSLineBreakMode = .byTruncatingTail,
    toolNamePrefix: String? = "$",
    toolNameColor: UIColor = .systemGreen,
    editAdded: Int? = nil,
    editRemoved: Int? = nil,
    collapsedImageBase64: String? = nil,
    collapsedImageMimeType: String? = nil,
    isExpanded: Bool,
    isDone: Bool = true,
    isError: Bool = false,
    startedAt: Date? = nil,
    reviewCommentSelectionRouter: ReviewCommentSelectionRouter? = nil,
    reviewCommentSessionId: String? = nil
) -> ToolTimelineRowConfiguration {
    ToolTimelineRowConfiguration(
        itemID: itemID,
        title: title,
        preview: preview,
        expandedContent: expandedContent,
        copyCommandText: copyCommandText,
        copyOutputText: copyOutputText,
        languageBadge: languageBadge,
        trailing: trailing,
        titleLineBreakMode: titleLineBreakMode,
        toolNamePrefix: toolNamePrefix,
        toolNameColor: toolNameColor,
        editAdded: editAdded,
        editRemoved: editRemoved,
        collapsedImageBase64: collapsedImageBase64,
        collapsedImageMimeType: collapsedImageMimeType,
        isExpanded: isExpanded,
        isDone: isDone,
        isError: isError,
        startedAt: startedAt,
        elapsedSeconds: nil,
        segmentAttributedTitle: nil,
        segmentAttributedTrailing: nil,
        reviewCommentSelectionRouter: reviewCommentSelectionRouter,
        reviewCommentSessionId: reviewCommentSessionId
    )
}

func makeTimelineAssistantConfiguration(
    text: String = "Assistant response with https://example.com"
) -> AssistantTimelineRowConfiguration {
    AssistantTimelineRowConfiguration(
        text: text,
        isStreaming: false,
        canFork: false,
        onFork: nil
    )
}

@MainActor
func fittedTimelineSize(for view: UIView, width: CGFloat) -> CGSize {
    let container = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 800))
    view.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(view)

    NSLayoutConstraint.activate([
        view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
        view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        view.topAnchor.constraint(equalTo: container.topAnchor),
    ])

    container.setNeedsLayout()
    container.layoutIfNeeded()

    return view.systemLayoutSizeFitting(
        CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
        withHorizontalFittingPriority: .required,
        verticalFittingPriority: .fittingSizeLevel
    )
}

@MainActor
func fittedTimelineSizeWithoutPrelayout(for view: UIView, width: CGFloat) -> CGSize {
    let container = UIView(frame: CGRect(x: 0, y: 0, width: width, height: 800))
    view.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(view)

    NSLayoutConstraint.activate([
        view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
        view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        view.topAnchor.constraint(equalTo: container.topAnchor),
    ])

    // Intentionally skip layoutIfNeeded to mirror the first self-sizing pass,
    // where scrollView.frameLayoutGuide widths can still be zero.
    return view.systemLayoutSizeFitting(
        CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
        withHorizontalFittingPriority: .required,
        verticalFittingPriority: .fittingSizeLevel
    )
}

/// The timeline as the chat screen mounts it: the controller owns the
/// projection and observes the reducer; the host pushes chrome once.
@MainActor
final class OwnedTimelineHostController: UIViewController {
    let timeline = ChatTimelineController()
    private(set) var collectionView: UICollectionView?
    private let configuration: ChatTimelineConfiguration

    init(configuration: ChatTimelineConfiguration) {
        self.configuration = configuration
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        let collectionView = timeline.makeCollectionView(configuration: configuration, contentRoot: makeTestAppRoot())
        collectionView.frame = view.bounds
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(collectionView)
        self.collectionView = collectionView
        timeline.update(configuration: configuration, collectionView: collectionView)
    }
}

/// What the chat screen hands an owned timeline, with test defaults.
///
/// `isBusy` binds the runtime to a session of that status, which is what the
/// busy owner reads before a durable replica's first frame. Pass nil to leave
/// the runtime's own state (a scripted stream) as the busy input.
@MainActor
func makeOwnedTimelineConfiguration(
    sessionManager: ChatSessionManager,
    reducer: TimelineReducer,
    scrollController: ChatScrollController,
    connection: ServerConnection,
    audioPlayer: AudioPlayerService,
    isBusy: Bool? = nil,
    serverId: String? = nil,
    workspaceId: String? = nil,
    quietModeEnabled: Bool = false,
    topOverlap: CGFloat = 0,
    onOpenChatReader: ((ChatReaderPayload) -> Void)? = nil
) -> ChatTimelineConfiguration {
    if let isBusy {
        bindSessionStatus(isBusy ? .busy : .ready, sessionManager: sessionManager, connection: connection)
    }
    return ChatTimelineConfiguration(
        items: [],
        hiddenCount: 0,
        renderWindowStep: TimelineRenderWindowPolicy.renderWindowStep,
        streamingAssistantID: nil,
        sessionId: sessionManager.sessionId,
        serverId: serverId,
        workspaceId: workspaceId,
        onFork: { _ in },
        onOpenCurrentFile: { _, _ in },
        onOpenChatReader: onOpenChatReader,
        onBackSwipe: {},
        onShowEarlier: {},
        scrollController: scrollController,
        reducer: reducer,
        toolOutputStore: reducer.toolOutputStore,
        toolArgsStore: reducer.toolArgsStore,
        toolSegmentStore: reducer.toolSegmentStore,
        toolDetailsStore: reducer.toolDetailsStore,
        sessionContent: connection.sessionContent,
        audioPlayer: audioPlayer,
        topOverlap: topOverlap,
        ownsTimelineProjection: true,
        quietModeEnabled: quietModeEnabled,
        sessionManager: sessionManager
    )
}

/// Points a chat runtime at a connection and a session status, the way the chat
/// screen does when it is built: the busy owner reads that status until a durable
/// replica's first frame says otherwise. The runtime holds the adapter's store
/// weakly, so a fixture keeps its connection alive for as long as it needs the
/// bound status.
@MainActor
func bindSessionStatus(
    _ status: SessionStatus,
    sessionManager: ChatSessionManager,
    connection: ServerConnection
) {
    guard let adapter = sessionManager.historyPort as? IOSChatSessionRuntimeAdapter else {
        Issue.record("ChatSessionManager was not built with the iOS runtime adapter")
        return
    }
    adapter.bind(connection: connection, sessionStore: connection.sessionStore)
    connection.sessionStore.upsert(
        makeTestSession(id: sessionManager.sessionId, workspaceId: "ws-test", status: status)
    )
}

/// A 390×844 window in the test host's scene. UIKit services a controller's
/// `updateProperties()` (its `@Observable` reads) only for windows in a scene.
@MainActor
func makeSceneWindow() -> UIWindow {
    guard let scene = UIApplication.shared.connectedScenes
        .compactMap({ $0 as? UIWindowScene })
        .first else {
        fatalError("Missing UIWindowScene in the test host")
    }
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    return window
}

extension DocumentFamily {
    /// The table a file at `filePath` (`.csv` or `.tsv`) renders as.
    static func delimitedTable(text: String, filePath: String) -> DocumentFamily {
        guard let document = DocumentFamily(text: text, filePath: filePath, format: ContentFormat(path: filePath)) else {
            preconditionFailure("\(filePath) does not render as a table")
        }
        return document
    }

    /// The map a block of format `kind` opens, read from `filePath` when it names one.
    static func geoJSON(text: String, filePath: String?, kind: FormatID) -> DocumentFamily {
        guard let document = DocumentFamily(
            text: text,
            filePath: filePath,
            format: ContentFormat(row: FileKindTable.row(for: kind))
        ) else {
            preconditionFailure("\(kind) does not render as a map")
        }
        return document
    }
}
