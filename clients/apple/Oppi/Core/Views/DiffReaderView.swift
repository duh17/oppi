import UIKit

/// UIKit reader for review diffs: commit file diffs and the Changes review.
///
/// The whole diff stays a compact source/token index
/// (`DiffAttributedStringBuilder.ChunkIndex`). Each chunk of rows is styled,
/// laid out by TextKit, and measured off the main thread; its text view is
/// created as soon as that finishes, ahead of the viewport, so a chunk scrolling
/// in only gets added to its cell. Row tints are GPU layers behind the text, so
/// scrolling never repaints them on the CPU (they cost ~14 ms per
/// screen-sized tile when TextKit painted them).
///
/// Text size and wrapping follow the shared full-screen diff preferences
/// (`FullScreenReaderContentFamily.diff`) through the same Viewing Options
/// panel as the full-screen readers. Its control is `viewingOptionsItem`,
/// which the host puts in its own bar: nothing floats over the diff.
final class DiffReaderView: UIView {
    private static let preparedChunkCacheLimit = 24
    private static let runwayChunkCount = 2
    /// Creating a UITextView costs ~0.35 us per character on the main thread
    /// (12 ms for 32 KB on the simulator); 8 KB keeps each one to a few ms.
    nonisolated private static let maxChunkUTF8Bytes = 8 * 1024
    private static let family = FullScreenReaderContentFamily.diff

    var reviewCommentSelectionContext: ReviewCommentSelectionContext?
    var sourceContext: ReviewCommentSourceContext?
    /// Draws a thread's card: outdated, when its lines are gone, and what to call once its height changed.
    typealias ThreadCard = (_ thread: SharedReviewThread, _ isOutdated: Bool, _ onResize: @escaping () -> Void) -> UIView
    /// The threads of comments on this file.
    private var threads: [SharedReviewThread] = []
    private var makeThreadCard: ThreadCard?
    /// The threads by the diff line they stand under, and their cards once measured.
    private var threadsByLine: [Int: [SharedReviewThread]] = [:]
    private var threadCards: [Int: (view: UIView, height: CGFloat)] = [:]
    /// The outdated threads, above the first line.
    private var outdatedCards: UIView?
    /// Viewing Options for the host's bar, offered while there is a diff to
    /// read (`offersViewingOptions`).
    private(set) lazy var viewingOptionsItem: UIBarButtonItem = {
        let item = UIBarButtonItem(
            title: String(localized: "Viewing Options"),
            image: UIImage(systemName: FullScreenViewingOptionsSymbols.readerModeIconName),
            primaryAction: UIAction { [weak self] _ in self?.showViewingOptions() }
        )
        item.accessibilityIdentifier = "fullscreen.viewingOptions.button"
        item.accessibilityHint = String(localized: "Adjust text size, wrapping, and spacing")
        item.accessibilityValue = FullScreenViewingOptionsController.accessibilityValue(for: readerPreferences)
        return item
    }()
    /// Whether `viewingOptionsItem` shows on the host's bar now, so the panel
    /// points at it; turned off into the host's … menu, the panel is a sheet.
    var viewingOptionsItemIsOnBar: () -> Bool = { true }
    var offersViewingOptions: Bool { hunks?.isEmpty == false }

    private let layout = ReaderChunkStackLayout()
    private lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var emptyView: UIView?
    private let backSwipeCoordinator = HorizontalBackSwipeActionCoordinator()
    private let scrollSampler = DiffReaderScrollSampler()
    private weak var viewingOptionsController: FullScreenViewingOptionsController?
    private var readerPreferences = FullScreenReaderPreferencesStore.shared.preferences(for: DiffReaderView.family)
    /// Width the current chunks wrapped to; a different width re-lays them out.
    private var preparedWrapWidth: CGFloat = 0

    private var hunks: [WorkspaceReviewDiffHunk]?
    private var filePath = ""
    private var emptyDescription = ""
    private var index: DiffAttributedStringBuilder.ChunkIndex?
    private var indexTask: Task<Void, Never>?
    private var preparedCache: [Int: DiffReaderPreparedChunk] = [:]
    private var preparedLRU: [Int] = []
    private var renderTasks: [Int: Task<Void, Never>] = [:]
    private var measuredHeights: [Int: CGFloat] = [:]
    /// The room for comments in each measured chunk.
    private var measuredRooms: [Int: [DiffReaderPreparedChunk.Room]] = [:]
    private var measuredContentWidth: CGFloat = 0
    /// Bumped whenever the diff or theme changes; stale chunk work drops itself.
    private var generation = 0
    private var openStartedAt: CFTimeInterval = 0
    private var openMilliseconds: Double?
    nonisolated(unsafe) private var themeObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUp()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        indexTask?.cancel()
        renderTasks.values.forEach { $0.cancel() }
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver) }
    }

    func installBackSwipe(action: (@MainActor @Sendable () -> Void)?) {
        backSwipeCoordinator.install(action: action, on: collectionView)
    }

    /// Shows `hunks`. Re-sending the same diff is a no-op.
    func setDiff(
        hunks newHunks: [WorkspaceReviewDiffHunk],
        filePath newFilePath: String,
        emptyDescription newEmptyDescription: String = "This file has no textual changes to show."
    ) {
        guard newHunks != hunks || newFilePath != filePath else { return }
        hunks = newHunks
        filePath = newFilePath
        emptyDescription = newEmptyDescription
        rebuildIndex()
        placeThreads()
    }

    // MARK: - Comments

    func setThreads(_ threads: [SharedReviewThread], card: @escaping ThreadCard) {
        makeThreadCard = card
        guard threads != self.threads else { return }
        self.threads = threads
        placeThreads()
    }

    /// Finds each thread's line, and lays out again the chunks where that changed; the others stay as they are.
    private func placeThreads() {
        let lines = hunks?.flatMap(\.lines) ?? []
        let old = threadsByLine
        let rows = threads.map { ($0, $0.row(in: lines)) }
        threadsByLine = Dictionary(grouping: rows.filter { $0.1 != nil }, by: { $0.1 ?? 0 }).mapValues { $0.map(\.0) }
        for line in Set(old.keys).union(threadsByLine.keys) where old[line] != threadsByLine[line] {
            threadCards[line] = nil
            layOutAgain(line)
        }
        outdatedCards?.removeFromSuperview()
        let outdated = lines.isEmpty ? [] : rows.filter { $0.1 == nil }.map(\.0)
        outdatedCards = outdated.isEmpty ? nil : cards(outdated, isOutdated: true) { [weak self] in self?.setNeedsLayout() }
        if let outdatedCards { collectionView.addSubview(outdatedCards) }
        setNeedsLayout()
    }

    private func cards(_ threads: [SharedReviewThread], isOutdated: Bool, onResize: @escaping () -> Void) -> UIView {
        let stack = UIStackView(arrangedSubviews: threads.compactMap { makeThreadCard?($0, isOutdated, onResize) })
        stack.axis = .vertical
        return stack
    }

    private func height(of cards: UIView) -> CGFloat {
        ceil(cards.systemLayoutSizeFitting(
            CGSize(width: wrapWidth, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        ).height)
    }

    private func layOutAgain(_ line: Int) {
        guard let chunkIndex = index?.chunks.firstIndex(where: { $0.lines.contains(line) }) else { return }
        preparedCache[chunkIndex] = nil
        renderTasks.removeValue(forKey: chunkIndex)?.cancel()
        setNeedsLayout()
    }

    /// The cards below the lines of `chunk`, measured at the width now.
    private func cards(in chunk: DiffAttributedStringBuilder.ChunkIndex.Chunk) -> [Int: (view: UIView, height: CGFloat)] {
        for (line, threads) in threadsByLine where chunk.lines.contains(line) {
            let view = threadCards[line]?.view ?? cards(threads, isOutdated: false) { [weak self] in self?.layOutAgain(line) }
            threadCards[line] = (view, height(of: view))
        }
        return threadCards.filter { chunk.lines.contains($0.key) }
    }

    private func layOutOutdated() {
        let height = outdatedCards.map(height(of:)) ?? 0
        outdatedCards?.frame = CGRect(x: 0, y: -height, width: wrapWidth, height: height)
        guard collectionView.contentInset.top != 8 + height else { return }
        let isAtTop = collectionView.contentOffset.y <= -collectionView.adjustedContentInset.top
        collectionView.contentInset.top = 8 + height
        if isAtTop { collectionView.contentOffset.y = -collectionView.adjustedContentInset.top }
    }

    // MARK: - Setup

    private func setUp() {
        applyThemeColors()
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.alwaysBounceVertical = true
        collectionView.alwaysBounceHorizontal = true
        collectionView.showsVerticalScrollIndicator = true
        collectionView.showsHorizontalScrollIndicator = true
        collectionView.contentInset = UIEdgeInsets(top: 8, left: 0, bottom: 20, right: 0)
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(DiffReaderChunkCell.self, forCellWithReuseIdentifier: DiffReaderChunkCell.reuseIdentifier)
        addSubview(collectionView)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.hidesWhenStopped = true
        addSubview(spinner)

        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: bottomAnchor),
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyReaderScrolling()

        // "queue: .main" so a theme change posted from any thread runs this
        // view's main-actor work on the main thread instead of trapping.
        themeObserver = NotificationCenter.default.addObserver(
            forName: .oppiThemeDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.themeDidChange() }
        }
    }

    private var currentPalette: ThemePalette {
        ThemeRuntimeState.currentThemeID().palette
    }

    private func applyThemeColors() {
        let background = currentPalette.ui.bgDark
        backgroundColor = background
        collectionView.backgroundColor = background
    }

    /// Chunk text and tints carry theme colors; the index does not, so a theme
    /// change only re-styles chunks.
    private func themeDidChange() {
        applyThemeColors()
        restyleChunks()
    }

    /// Drops prepared chunks and lays them out again with the current theme,
    /// text size, and wrap width. The index and scroll position stay.
    private func restyleChunks() {
        resetChunks()
        placeThreads()
        updateLayoutItemSizes()
        collectionView.reloadData()
        setNeedsLayout()
    }

    // MARK: - Viewing options

    private func showViewingOptions() {
        if let open = viewingOptionsController {
            open.dismiss(animated: true)
            return
        }
        guard let presenter = nearestViewController else { return }
        let options = FullScreenViewingOptionsController(
            family: Self.family,
            preferences: readerPreferences,
            onTextScaleChanged: { [weak self] scale in
                self?.updateReaderPreferences { $0.textScale = FullScreenReaderPreferences.clampedTextScale(scale) }
            },
            onWrappingChanged: { [weak self] wraps in
                self?.updateReaderPreferences { $0.wrapsText = wraps }
            },
            onSpacingChanged: { _ in },
            onReset: { [weak self] in
                FullScreenReaderPreferencesStore.shared.resetPreferences(for: Self.family)
                self?.applyReaderPreferences(Self.family.defaultPreferences)
            }
        )
        options.configurePresentation(barItem: viewingOptionsItemIsOnBar() && presenter.chatTab == nil ? viewingOptionsItem : nil)
        viewingOptionsController = options
        presenter.present(options, animated: true)
    }

    private func updateReaderPreferences(_ mutate: (inout FullScreenReaderPreferences) -> Void) {
        var preferences = readerPreferences
        mutate(&preferences)
        FullScreenReaderPreferencesStore.shared.setPreferences(preferences, for: Self.family)
        applyReaderPreferences(FullScreenReaderPreferencesStore.shared.preferences(for: Self.family))
    }

    private func applyReaderPreferences(_ preferences: FullScreenReaderPreferences) {
        guard preferences != readerPreferences else { return }
        let wrapChanged = preferences.wrapsText != readerPreferences.wrapsText
        readerPreferences = preferences
        viewingOptionsController?.apply(family: Self.family, preferences: preferences)
        viewingOptionsItem.accessibilityValue = FullScreenViewingOptionsController.accessibilityValue(for: preferences)
        applyReaderScrolling()
        if wrapChanged {
            collectionView.setContentOffset(
                CGPoint(x: -collectionView.adjustedContentInset.left, y: collectionView.contentOffset.y),
                animated: false
            )
        }
        restyleChunks()
    }

    private func applyReaderScrolling() {
        let wraps = readerPreferences.wrapsText
        collectionView.alwaysBounceHorizontal = !wraps
        collectionView.showsHorizontalScrollIndicator = !wraps
    }

    // MARK: - Index

    private func rebuildIndex() {
        // Moving to another file in the Changes review swaps the diff in place.
        reportSession()
        indexTask?.cancel()
        index = nil
        resetChunks()
        layout.itemSizes = []
        measuredContentWidth = 0
        collectionView.reloadData()
        emptyView?.removeFromSuperview()
        emptyView = nil

        guard let hunks, !hunks.isEmpty else {
            spinner.stopAnimating()
            showEmptyState()
            return
        }

        spinner.startAnimating()
        openStartedAt = CACurrentMediaTime()
        openMilliseconds = nil
        let generation = generation
        let filePath = filePath
        indexTask = Task { [weak self] in
            let index = await Task.detached(priority: .userInitiated) {
                DiffAttributedStringBuilder.buildChunkIndex(
                    hunks: hunks,
                    filePath: filePath,
                    options: .init(includeStats: false, includeGapSummary: true, paintsRowBackgrounds: true),
                    maxUTF8Bytes: Self.maxChunkUTF8Bytes
                )
            }.value
            guard !Task.isCancelled, let self, generation == self.generation else { return }
            self.install(index)
        }
    }

    private func install(_ newIndex: DiffAttributedStringBuilder.ChunkIndex) {
        index = newIndex
        measuredContentWidth = estimatedUnwrappedWidth(for: newIndex)
        collectionView.setContentOffset(
            CGPoint(x: 0, y: -collectionView.adjustedContentInset.top),
            animated: false
        )
        updateLayoutItemSizes()
        collectionView.reloadData()
        setNeedsLayout()
    }

    private func resetChunks() {
        generation += 1
        renderTasks.values.forEach { $0.cancel() }
        renderTasks.removeAll()
        preparedCache.removeAll()
        preparedLRU.removeAll()
        measuredHeights.removeAll()
        measuredRooms.removeAll()
        threadCards.removeAll()
        if let index {
            measuredContentWidth = estimatedUnwrappedWidth(for: index)
        }
    }

    private func estimatedUnwrappedWidth(for index: DiffAttributedStringBuilder.ChunkIndex) -> CGFloat {
        let font = FullScreenCodeTypography.codeFont(for: readerPreferences)
        let glyphWidth = ("M" as NSString).size(withAttributes: [.font: font]).width
        return ceil(CGFloat(index.widestUTF16ColumnCount) * max(1, glyphWidth)) + 20
    }

    private var estimatedLineHeight: CGFloat {
        FullScreenCodeTypography.codeFont(for: readerPreferences).lineHeight
    }

    private func showEmptyState() {
        let view = UIContentUnavailableView(configuration: .loadState(
            .empty(
                title: String(localized: "No Textual Changes"),
                systemImage: "checkmark.circle",
                message: emptyDescription
            ),
            palette: ThemeRuntimeState.currentPalette()
        ))
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        emptyView = view
    }

    // MARK: - Layout

    override func layoutSubviews() {
        if readerPreferences.wrapsText || !threadsByLine.isEmpty, index != nil, wrapWidth != preparedWrapWidth {
            preparedWrapWidth = wrapWidth
            resetChunks()
            collectionView.reloadData()
        }
        layOutOutdated()
        updateLayoutItemSizes()
        super.layoutSubviews()
        for cell in collectionView.visibleCells.compactMap({ $0 as? DiffReaderChunkCell }) {
            cell.rowFillWidth = contentWidth
        }
        prepareVisibleChunkRunway()
    }

    private var contentWidth: CGFloat {
        readerPreferences.wrapsText
            ? max(collectionView.bounds.width, 1)
            : max(measuredContentWidth, collectionView.bounds.width, 1)
    }

    private var wrapWidth: CGFloat {
        max(1, collectionView.bounds.width)
    }

    private func updateLayoutItemSizes() {
        guard let index else { return }
        let width = contentWidth
        let itemSizes = index.chunks.indices.map { chunkIndex in
            let height = measuredHeights[chunkIndex]
                ?? CGFloat(max(1, index.chunks[chunkIndex].renderedLineCount)) * estimatedLineHeight
            return CGSize(width: width, height: height)
        }
        guard itemSizes != layout.itemSizes else { return }
        layout.itemSizes = itemSizes
        layout.invalidateLayout()
    }

    // MARK: - Chunk preparation

    private func prepareVisibleChunkRunway() {
        guard let index, !index.chunks.isEmpty else { return }
        let visible = collectionView.indexPathsForVisibleItems.map(\.item)
        guard let first = visible.min(), let last = visible.max() else {
            scheduleRender(0)
            return
        }
        let lower = max(0, first - Self.runwayChunkCount)
        let upper = min(index.chunks.count - 1, last + Self.runwayChunkCount)
        for chunkIndex in lower...upper {
            scheduleRender(chunkIndex)
        }
    }

    private func scheduleRender(_ chunkIndex: Int) {
        guard let index,
              index.chunks.indices.contains(chunkIndex),
              preparedCache[chunkIndex] == nil,
              renderTasks[chunkIndex] == nil else { return }
        let chunk = index.chunks[chunkIndex]
        let generation = generation
        let preferences = readerPreferences
        let wrapWidth: CGFloat? = preferences.wrapsText ? wrapWidth : nil
        let room = cards(in: chunk).mapValues(\.height)
        renderTasks[chunkIndex] = Task { [weak self] in
            let prepared = await Task.detached(priority: .userInitiated) {
                DiffReaderPreparedChunk.prepare(chunk, preferences: preferences, wrapWidth: wrapWidth, room: room)
            }.value
            guard !Task.isCancelled, let self, generation == self.generation else { return }
            self.renderTasks[chunkIndex] = nil
            // Create the text view now, while the chunk is still ahead of the
            // viewport, so scrolling it in costs only an addSubview.
            prepared.makeTextView().delegate = self
            self.cache(prepared, at: chunkIndex)
            let shift = self.shiftOfText(with: prepared.rooms, at: chunkIndex)
            self.measuredHeights[chunkIndex] = prepared.size.height
            self.measuredRooms[chunkIndex] = prepared.rooms
            if !preferences.wrapsText {
                self.measuredContentWidth = max(self.measuredContentWidth, prepared.size.width)
            }
            self.updateLayoutItemSizes()
            if shift != 0 { self.collectionView.contentOffset.y += shift }
            if let cell = self.collectionView.cellForItem(at: IndexPath(item: chunkIndex, section: 0))
                as? DiffReaderChunkCell {
                self.attach(prepared, to: cell, chunkIndex: chunkIndex)
            }
        }
    }

    /// How far the first line in sight moves once chunk `chunkIndex` has `rooms` for its comments.
    private func shiftOfText(with rooms: [DiffReaderPreparedChunk.Room], at chunkIndex: Int) -> CGFloat {
        guard let old = measuredRooms[chunkIndex], layout.itemSizes.indices.contains(chunkIndex) else { return 0 }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
            - layout.itemSizes[..<chunkIndex].reduce(0) { $0 + $1.height }
        let above = old.filter { $0.minY < top }.reduce(0) { $0 + min($1.height, top - $1.minY) }
        // By the text alone: a room's place without the rooms before it.
        var before: CGFloat = 0
        for room in rooms where room.minY - before <= top - above { before += room.height }
        return before - above
    }

    private func attach(_ prepared: DiffReaderPreparedChunk, to cell: DiffReaderChunkCell, chunkIndex: Int) {
        guard cell.representedChunkIndex == chunkIndex else { return }
        cell.show(prepared, delegate: self, rowFillWidth: contentWidth)
        cell.show(prepared.rooms.compactMap { room in
            threadCards[room.line].map { ($0.view, CGRect(x: 0, y: room.minY, width: wrapWidth, height: $0.height)) }
        })
        if openMilliseconds == nil {
            openMilliseconds = (CACurrentMediaTime() - openStartedAt) * 1_000
            spinner.stopAnimating()
        }
    }

    private func cache(_ prepared: DiffReaderPreparedChunk, at chunkIndex: Int) {
        preparedCache[chunkIndex] = prepared
        preparedLRU.removeAll { $0 == chunkIndex }
        preparedLRU.append(chunkIndex)
        let visible = Set(collectionView.indexPathsForVisibleItems.map(\.item))
        while preparedCache.count > Self.preparedChunkCacheLimit,
              let candidate = preparedLRU.first(where: { !visible.contains($0) }) {
            // Keep its measured height: it stays valid until `resetChunks`, and
            // dropping it made the layout jump when scrolling back.
            preparedCache[candidate] = nil
            preparedLRU.removeAll { $0 == candidate }
        }
    }

    // MARK: - Telemetry

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        guard newWindow == nil else { return }
        scrollSampler.stop()
        reportSession()
    }

    /// One event per reader visit: how long the first chunk took and how
    /// scrolling went, so device smoothness is measurable from telemetry.
    private func reportSession() {
        guard let index, let openMilliseconds else { return }
        let scroll = scrollSampler.counter
        Telemetry.record(
            AppDiffReaderSession(
                openMs: openMilliseconds.rounded(),
                lines: index.renderedLineCount,
                chunks: index.chunks.count,
                contentWidthPoints: Int(contentWidth),
                scrollFrames: scroll.frames,
                hitches: scroll.hitches,
                hitchRatio: scroll.hitchRatio,
                worstFrameMs: scroll.worstFrameMilliseconds
            )
        )
        ClientLog.info("DiffReader", "Diff reader session")
        scrollSampler.reset()
    }

    #if DEBUG
    struct Diagnostics {
        let chunkCount: Int
        let cachedChunkCount: Int
        let mountedChunkCount: Int
        let mountedUTF16Count: Int
        let totalUTF16Count: Int
        let indexRanOnMainThread: Bool
        let contentWidth: CGFloat
        let boundsWidth: CGFloat
    }

    /// Applies preferences without saving them to the shared store.
    func applyReaderPreferencesForTesting(_ preferences: FullScreenReaderPreferences) {
        applyReaderPreferences(preferences)
    }

    var contentHeightForTesting: CGFloat { collectionView.contentSize.height }

    func diagnosticsForTesting() -> Diagnostics? {
        guard let index else { return nil }
        let cells = collectionView.visibleCells.compactMap { $0 as? DiffReaderChunkCell }
        return Diagnostics(
            chunkCount: index.chunks.count,
            cachedChunkCount: preparedCache.count,
            mountedChunkCount: cells.filter { $0.textView != nil }.count,
            mountedUTF16Count: cells.reduce(into: 0) { $0 += $1.textView?.textStorage.length ?? 0 },
            totalUTF16Count: index.totalUTF16Count,
            indexRanOnMainThread: index.indexRanOnMainThread,
            contentWidth: collectionView.contentSize.width,
            boundsWidth: collectionView.bounds.width
        )
    }
    #endif
}

extension DiffReaderView: UICollectionViewDataSource, UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        index?.chunks.count ?? 0
    }

    func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        guard let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: DiffReaderChunkCell.reuseIdentifier,
            for: indexPath
        ) as? DiffReaderChunkCell else { return UICollectionViewCell() }
        cell.representedChunkIndex = indexPath.item
        if let prepared = preparedCache[indexPath.item] {
            attach(prepared, to: cell, chunkIndex: indexPath.item)
        } else {
            scheduleRender(indexPath.item)
        }
        return cell
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        prepareVisibleChunkRunway()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        scrollSampler.start()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scrollSampler.stop() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scrollSampler.stop()
    }
}

extension DiffReaderView: UITextViewDelegate {
    func textView(
        _ textView: UITextView,
        editMenuForTextIn range: NSRange,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        ReviewCommentSelectionEditMenuSupport.buildMenu(
            textView: textView,
            range: range,
            suggestedActions: suggestedActions,
            router: reviewCommentSelectionContext?.dispatcher,
            sourceContext: sourceContext,
            diffLines: SharedReviewLines(rows: Self.rows(in: textView.textStorage, range: range), in: hunks ?? [])
        )
    }

    /// The rows of `text` that `range` touches: how each changed, and its shown number.
    private static func rows(in text: NSTextStorage, range: NSRange) -> [(kind: WorkspaceReviewDiffLine.Kind, number: Int)] {
        var rows: [(kind: WorkspaceReviewDiffLine.Kind, number: Int)] = []
        (text.string as NSString).enumerateSubstrings(in: range, options: [.byParagraphs, .substringNotRequired]) { _, part, _, _ in
            guard part.location < text.length,
                  let number = text.attribute(reviewLineNumberAttributeKey, at: part.location, effectiveRange: nil) as? Int else { return }
            let kind = text.attribute(diffLineKindAttributeKey, at: part.location, effectiveRange: nil) as? String
            rows.append((kind.flatMap(WorkspaceReviewDiffLine.Kind.init(rawValue:)) ?? .context, number))
        }
        return rows
    }
}

// MARK: - Prepared chunk

/// One chunk of rows, styled and laid out off the main thread. The text view
/// is created on the main thread on first display and moves between cells
/// with the chunk, so scrolling back never lays out again.
final class DiffReaderPreparedChunk: @unchecked Sendable {
    enum RowKind {
        case added, removed, header
    }

    /// One laid-out row that gets a tint.
    struct Row {
        let kind: RowKind
        let minY: CGFloat
        let height: CGFloat
        /// The row's text: the text-extent tint covers this span. A wrapped
        /// continuation starts past the gutter, as TextKit drew it before.
        let textMinX: CGFloat
        let textMaxX: CGFloat
    }

    let size: CGSize
    let rows: [Row]
    /// The room below a row, by the row's place among the diff's lines.
    struct Room {
        let line: Int
        let minY: CGFloat
        let height: CGFloat
    }

    /// From the top.
    let rooms: [Room]
    private let storage: NSTextStorage
    private let container: NSTextContainer
    private var textView: UITextView?

    private init(storage: NSTextStorage, container: NSTextContainer, size: CGSize, rows: [Row], rooms: [Room]) {
        self.storage = storage
        self.container = container
        self.size = size
        self.rows = rows
        self.rooms = rooms
    }

    /// Off the main thread: attributed text, TextKit layout, measurement, and
    /// tint rows. The TextKit objects are confined to this call until the main
    /// thread takes them over in `makeTextView`. A non-nil `wrapWidth` wraps
    /// rows to that width.
    nonisolated static func prepare(
        _ chunk: DiffAttributedStringBuilder.ChunkIndex.Chunk,
        preferences: FullScreenReaderPreferences,
        wrapWidth: CGFloat?,
        room: [Int: CGFloat] = [:]
    ) -> DiffReaderPreparedChunk {
        let styled = FullScreenDiffTextStyle.styled(
            DiffAttributedStringBuilder.buildChunk(chunk, room: room),
            preferences: preferences
        )
        let storage = NSTextStorage(attributedString: styled)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(
            width: wrapWidth ?? CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        ))
        container.lineFragmentPadding = 0
        container.lineBreakMode = wrapWidth == nil ? .byClipping : .byCharWrapping
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)

        var rooms: [Room] = []
        storage.enumerateAttribute(diffRoomAttributeKey, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let line = value as? Int else { return }
            let last = layoutManager.glyphIndexForCharacter(at: NSMaxRange(range) - 1)
            let height = room[line] ?? 0
            rooms.append(Room(line: line, minY: layoutManager.lineFragmentRect(forGlyphAt: last, effectiveRange: nil).maxY - height, height: height))
        }
        var rows: [Row] = []
        storage.enumerateAttribute(
            diffLineKindAttributeKey,
            in: NSRange(location: 0, length: storage.length)
        ) { value, range, _ in
            let kind: RowKind
            switch value as? String {
            case "added": kind = .added
            case "removed": kind = .removed
            case "header": kind = .header
            default: return
            }
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { rect, usedRect, _, _, _ in
                rows.append(Row(
                    kind: kind,
                    minY: rect.minY,
                    // The room below a row isn't the row's.
                    height: (rooms.first { rect.minY < $0.minY && $0.minY < rect.maxY }?.minY ?? rect.maxY) - rect.minY,
                    textMinX: usedRect.minX,
                    textMaxX: usedRect.maxX
                ))
            }
        }

        let used = layoutManager.usedRect(for: container)
        // A chunk ends in a newline, so TextKit adds an empty line fragment
        // after it. Counting it left a blank row between chunks.
        let textHeight = layoutManager.extraLineFragmentTextContainer == nil
            ? used.maxY
            : layoutManager.extraLineFragmentRect.minY
        return DiffReaderPreparedChunk(
            storage: storage,
            container: container,
            size: CGSize(
                width: wrapWidth ?? ceil(used.width) + 20,
                // Exact, not rounded up: chunks stack edge to edge, and rounding
                // left a hairline between the row tints of adjacent chunks.
                height: max(
                    FullScreenCodeTypography.codeFont(for: preferences).lineHeight,
                    textHeight
                )
            ),
            rows: rows,
            rooms: rooms
        )
    }

    @MainActor
    func makeTextView() -> UITextView {
        if let textView { return textView }
        let textView = UITextView(frame: CGRect(origin: .zero, size: size), textContainer: container)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        self.textView = textView
        return textView
    }
}

// MARK: - Cell

private final class DiffReaderChunkCell: UICollectionViewCell {
    static let reuseIdentifier = "DiffReaderView.ChunkCell"

    var representedChunkIndex: Int?
    private(set) var textView: UITextView?
    private let tintView = DiffReaderRowTintView()
    private var cards: [UIView] = []

    var rowFillWidth: CGFloat = 0 {
        didSet {
            guard rowFillWidth != oldValue else { return }
            tintView.rowFillWidth = rowFillWidth
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        contentView.addSubview(tintView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ prepared: DiffReaderPreparedChunk, delegate: UITextViewDelegate, rowFillWidth: CGFloat) {
        let textView = prepared.makeTextView()
        if self.textView !== textView {
            self.textView?.removeFromSuperview()
            self.textView = textView
            contentView.addSubview(textView)
        }
        textView.delegate = delegate
        textView.frame = CGRect(origin: .zero, size: prepared.size)
        self.rowFillWidth = rowFillWidth
        tintView.show(prepared.rows, rowFillWidth: rowFillWidth)
        setNeedsLayout()
    }

    /// The comments on its lines, over the room the text leaves for them.
    func show(_ cards: [(view: UIView, frame: CGRect)]) {
        self.cards.forEach { card in if card.superview === contentView, !cards.contains(where: { $0.view === card }) { card.removeFromSuperview() } }
        self.cards = cards.map(\.view)
        for card in cards {
            contentView.addSubview(card.view)
            card.view.frame = card.frame
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        tintView.frame = contentView.bounds
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        representedChunkIndex = nil
        // The text view belongs to its prepared chunk; only drop it if it is
        // still ours (another cell may already show that chunk).
        if textView?.superview === contentView {
            textView?.removeFromSuperview()
        }
        textView = nil
        show([])
        tintView.show([], rowFillWidth: rowFillWidth)
    }
}

/// Row tints as plain layers, composited on the GPU behind the text. Layers,
/// bottom to top: full-width row tint, text-extent tint, change bar. Same hue,
/// so the stack matches the colors TextKit used to paint (see
/// `DiffAttributedStringBuilder.PainterColors`).
private final class DiffReaderRowTintView: UIView {
    private var rows: [DiffReaderPreparedChunk.Row] = []
    private var rowLayers: [CALayer] = []
    var rowFillWidth: CGFloat = 0 {
        didSet { layoutRowLayers() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ newRows: [DiffReaderPreparedChunk.Row], rowFillWidth newWidth: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rowLayers.forEach { $0.removeFromSuperlayer() }
        rowLayers.removeAll(keepingCapacity: true)
        rows = newRows
        let colors = DiffAttributedStringBuilder.painterColors()
        for row in newRows {
            switch row.kind {
            case .added:
                addRowLayers(row: colors.addedRow, text: colors.addedText, bar: colors.addedBar)
            case .removed:
                addRowLayers(row: colors.removedRow, text: colors.removedText, bar: colors.removedBar)
            case .header:
                addRowLayers(row: colors.header, text: nil, bar: nil)
            }
        }
        CATransaction.commit()
        rowFillWidth = newWidth
        layoutRowLayers()
    }

    private func addRowLayers(row: UIColor, text: UIColor?, bar: UIColor?) {
        for color in [row, text, bar] {
            let layer = CALayer()
            layer.backgroundColor = color?.cgColor
            layer.isHidden = color == nil
            self.layer.addSublayer(layer)
            rowLayers.append(layer)
        }
    }

    private func layoutRowLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (rowIndex, row) in rows.enumerated() {
            let base = rowIndex * 3
            guard base + 2 < rowLayers.count else { break }
            rowLayers[base].frame = CGRect(x: 0, y: row.minY, width: rowFillWidth, height: row.height)
            rowLayers[base + 1].frame = CGRect(
                x: row.textMinX,
                y: row.minY,
                width: max(0, row.textMaxX - row.textMinX),
                height: row.height
            )
            rowLayers[base + 2].frame = CGRect(x: 0, y: row.minY, width: 2.5, height: row.height)
        }
        CATransaction.commit()
    }
}

// MARK: - Scroll smoothness

/// Counts frames and hitches while the user scrolls the reader (`FrameHitchCounter`).
@MainActor
private final class DiffReaderScrollSampler: NSObject {
    private var link: CADisplayLink?
    /// Frames and hitches since the last reset. `hitchRatio` is hitch time over scroll time.
    private(set) var counter = FrameHitchCounter()

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        counter.forgetLastFrame()
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    func reset() {
        counter.resetCounts()
    }

    @objc private func tick(_ link: CADisplayLink) {
        counter.tick(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp)
    }
}
