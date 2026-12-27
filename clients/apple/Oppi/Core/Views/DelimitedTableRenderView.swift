import UIKit

/// Read-only CSV/TSV grid. Cells are virtualized so 20,000+ row tables scroll
/// smoothly with bounded memory.
///
/// The grid lays out only the cells in view and pins the header row while it
/// scrolls. In the full-screen viewer it also freezes the first column while
/// scrolling horizontally, offers a debounced off-main-thread filter bar with
/// live row count ("N of M rows"), opens full cell text on tap, and supports
/// Find (`installFind`). A tap on a header sorts by that column (`sortColumn`)
/// and draws the sorted order over the table's own: a linked row stays
/// highlighted where it moved, and copy takes the order on screen.
final class DelimitedTableRenderView: UIView, UICollectionViewDataSource, UICollectionViewDelegate, UITextFieldDelegate, ReaderBody {
    struct Configuration: Equatable, Sendable {
        var showsFilterBar = false
        var freezesFirstColumn = false
        var allowsCellDetail = false
        var bouncesVertically = false
        var installsFind = false

        static let inline = Self()
        static let fullScreen = Self(
            showsFilterBar: true,
            freezesFirstColumn: true,
            allowsCellDetail: true,
            bouncesVertically: true,
            installsFind: true
        )
    }

    /// Files up to this UTF-8 byte count parse synchronously so small tables
    /// render on frame 0 without a loading flicker; larger files parse off the
    /// main thread.
    static let syncParseByteThreshold = 64_000
    /// Row count threshold above which column sorting runs off the main thread.
    private static let asyncSortRowThreshold = 2_000
    /// Row count threshold above which Copy formats off the main thread.
    private static let asyncCopyRowThreshold = 1_000
    /// Displayed cell ceiling for `SegmentedFindSession` indexing; above this,
    /// Find routes directly to the filter field to keep memory bounded.
    static let findCellBudget = 50_000
    /// Maximum decoded rows kept in the LRU cache for indexed tables.
    private static let maxCachedRows = 128

    private let identityFormat: FormatID
    private let identitySource: String
    private let materializedPlan: DelimitedTableViewerPlan?
    private let configuration: Configuration
    private let themeID: ThemeID
    private var data: DelimitedTableData
    private var cachedSamplePrefix: [[String]]?

    private let filterBarContainer = UIView()
    private let filterBarStack = UIStackView()
    private let filterField = UISearchTextField()
    private let rowCountLabel = UILabel()
    private let filterBarDivider = UIView()
    private var filterBarDividerHeight: NSLayoutConstraint?

    private let summaryLabel = UILabel()
    private let layout = DelimitedTableGridLayout()
    private let collectionView: DelimitedTableGridCollectionView
    private let emptyLabel = UILabel()
    private var emptyLabelTopConstraint: NSLayoutConstraint?
    private let loadingLabel = UILabel()
    /// Covers the strip between the grid's top edge and its pinned header (the
    /// floating bars' inset), so rows scrolled past the header do not show above it.
    private let headerBackdrop = UIView()
    /// Subtle drop shadow along the trailing edge of the frozen first column
    /// while scrolled horizontally.
    private let frozenColumnShadow = FrozenColumnShadowView()
    private var palette: ThemePalette
    private var textScale: CGFloat = 1
    /// Unclamped column widths from header + prefix measurement.
    private var rawColumnWidths: [CGFloat] = []
    /// Numeric columns read from their trailing edge, as in a Markdown table.
    private var alignments: [MarkdownTableColumnAlignment] = []
    /// Find's bar over the cells, where the grid is the page (`installFind`).
    private(set) var activeFindInteraction: UIFindInteraction?
    /// The cells as Find searches them, built once per drawn order.
    private let findTextCache = FindTextCache<DelimitedTableFindIndex>()
    /// The cells as the last search read them, which its matches are ranges of.
    private var searchedFindIndex: DelimitedTableFindIndex?
    /// Every match Find found, as ranges of the whole, and by the cell holding it.
    private var findMatches: [NSRange] = []
    private var findMarks: [DelimitedTableFindIndex.Cell: [NSRange]] = [:]
    /// The cell holding the match Find is on, and the match within its text.
    private var findCurrent: (cell: DelimitedTableFindIndex.Cell, range: NSRange)?

    /// Bounded LRU cache of decoded body rows for `.indexed` data.
    private var decodedRowCache: [Int: [String]] = [:]
    private var decodedRowLRU: [Int] = []

    /// A tap on a cell opens its full text. Set only where the grid owns taps:
    /// the full-screen viewer. Inline in a tool row, a tap opens that viewer.
    var allowsCellDetail = false

    /// Keeps column 0 pinned to the viewport's leading edge while scrolling horizontally.
    var freezesFirstColumn: Bool {
        get { layout.freezesFirstColumn }
        set {
            guard layout.freezesFirstColumn != newValue else { return }
            layout.freezesFirstColumn = newValue
            applyColumnWidths(forceInvalidate: true)
            collectionView.reloadData()
            updateFrozenColumnShadow()
        }
    }

    /// True while a large CSV/TSV is being indexed off the main thread.
    private(set) var isLoading = false

    /// Called once when an off-main-thread parse completes.
    var onLoadComplete: (() -> Void)?

    /// Debounce interval for typing in the filter search field.
    var filterDebounce: Duration = .milliseconds(150)

    /// Active filter query (empty when unfiltered).
    private(set) var filterQuery = ""

    /// Body rows (from 0) drawn highlighted: the rows another block shares (`VegaLiteLinking`).
    private(set) var highlightedRows: Set<Int> = []

    /// The column the grid is sorted by and which way, from a header tap; nil
    /// draws the table's own order. Committed only after an async sort lands.
    private(set) var sort: TableSort?
    /// In-flight async sort target, so rapid header taps cycle cleanly while
    /// `sort` keeps reflecting the rows actually on screen.
    private var pendingSort: TableSort?
    /// Precomputed or lazily inferred sort kinds per column.
    private var resolvedColumnKinds: [TableValueKind?]?
    private var columnKinds: [TableValueKind?] {
        if let resolved = resolvedColumnKinds { return resolved }
        let computed = Self.inferColumnKinds(headers: data.headers, sampleRows: data.sampleRows(maxCount: 256), columnCount: data.columnCount)
        resolvedColumnKinds = computed
        return computed
    }

    /// Full permutation of `0 ..< data.bodyRowCount` when sorted, else nil.
    private var sortedOrder: [Int]?
    /// Ascending list of body-row indices matching `filterQuery`, else nil.
    private var filteredRows: [Int]?
    /// Drawn body-row order (`nil` means identity `0 ..< data.bodyRowCount`).
    private var displayedRows: [Int]?

    private var loadTask: Task<Void, Never>?
    private var filterTask: Task<Void, Never>?
    private var filterGeneration: UInt64 = 0
    private var sortTask: Task<Void, Never>?
    private var sortGeneration: UInt64 = 0
    private var copyTask: Task<Void, Never>?

    /// The grid drew again (a header tap changed the sort): the host's card width
    /// and height may have changed with it.
    var onSortChange: (() -> Void)?

    /// The owner's action for a body row (a linked ` ```csv ` table): a tap
    /// on any of the row's cells and an accessibility activation of one both
    /// call it with the row. Its cells are then buttons with stable ids,
    /// `dataTable.row.<row>.<column>`.
    var onActivateRow: ((Int) -> Void)? {
        didSet { collectionView.reloadData() }
    }

    /// Whether the grid bounces vertically even when its rows fit. The full-screen
    /// viewer turns it on: its body runs under the floating bar, and UIKit adds the
    /// bar's top inset only on an axis that can scroll, so a short table without it
    /// draws its header under the bar. Inline in a tool row the row owns vertical
    /// scrolling, so it stays off.
    var bouncesVertically: Bool {
        get { collectionView.alwaysBounceVertical }
        set { collectionView.alwaysBounceVertical = newValue }
    }

    /// Set when the grid stands inside a page that scrolls vertically (a
    /// note, a chat): a vertical swipe moves the page, never the grid
    /// (`GridCollectionView`). Off in the full-screen viewer, where the grid is the page.
    var sitsInScrollingPage: Bool {
        get { collectionView.sitsInScrollingPage }
        set {
            collectionView.sitsInScrollingPage = newValue
            // The page keeps clear of the bars; a grid inside it that took their
            // insets as well would shift its rows under its pinned header.
            collectionView.contentInsetAdjustmentBehavior = newValue ? .never : .automatic
        }
    }

    init(
        plan: DelimitedTableViewerPlan,
        palette: ThemePalette? = nil,
        configuration: Configuration = .inline
    ) {
        self.identityFormat = plan.format
        self.identitySource = plan.source
        self.materializedPlan = plan
        self.configuration = configuration
        self.themeID = ThemeRuntimeState.currentThemeID()
        self.palette = palette ?? ThemeRuntimeState.currentPalette()
        self.data = .materialized(plan.table)
        collectionView = DelimitedTableGridCollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: .zero)
        allowsCellDetail = configuration.allowsCellDetail
        layout.freezesFirstColumn = configuration.freezesFirstColumn
        configure()
        if configuration.bouncesVertically {
            bouncesVertically = true
        }
        if configuration.installsFind {
            installFind()
        }
        reloadMetrics()
        updateRowCountLabel()
    }

    /// Full-screen / large-file initializer: indexes UTF-8 bytes directly with
    /// unlimited rows. Small inputs parse synchronously on frame 0; inputs past
    /// `syncParseByteThreshold` parse off the main thread without blocking UI.
    init(
        source: String,
        format: FormatID,
        palette: ThemePalette? = nil,
        configuration: Configuration = .fullScreen
    ) {
        guard let adapter = FormatAdapters.table(for: format) else {
            preconditionFailure("no grid reads \(format)")
        }
        self.identityFormat = format
        self.identitySource = source
        self.materializedPlan = nil
        self.configuration = configuration
        self.themeID = ThemeRuntimeState.currentThemeID()
        self.palette = palette ?? ThemeRuntimeState.currentPalette()
        collectionView = DelimitedTableGridCollectionView(frame: .zero, collectionViewLayout: layout)

        if source.utf8.count <= Self.syncParseByteThreshold {
            let indexed = adapter.adaptIndexed(source, limits: .unlimited)
            self.data = .indexed(indexed)
            self.isLoading = false
            super.init(frame: .zero)
            allowsCellDetail = configuration.allowsCellDetail
            layout.freezesFirstColumn = configuration.freezesFirstColumn
            configure()
            if configuration.bouncesVertically { bouncesVertically = true }
            if configuration.installsFind { installFind() }
            reloadMetrics()
            updateRowCountLabel()
        } else {
            self.data = .empty
            self.isLoading = true
            super.init(frame: .zero)
            allowsCellDetail = configuration.allowsCellDetail
            layout.freezesFirstColumn = configuration.freezesFirstColumn
            configure()
            if configuration.bouncesVertically { bouncesVertically = true }
            if configuration.installsFind { installFind() }
            updateLoadingUI()
            startBackgroundParse(source: source, adapter: adapter)
        }
    }

    deinit {
        loadTask?.cancel()
        filterTask?.cancel()
        sortTask?.cancel()
        copyTask?.cancel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Background parsing

    private struct PreparedIndex: Sendable {
        let indexed: IndexedDelimitedTable
        let prefixRows: [[String]]
        let alignments: [MarkdownTableColumnAlignment]
        let columnKinds: [TableValueKind?]
    }

    private func startBackgroundParse(source: String, adapter: any TableFormatAdapter.Type) {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            let prepared = await withCancellableDetachedTask(priority: .userInitiated) { () -> PreparedIndex? in
                guard let indexed = adapter.adaptIndexedIfNotCancelled(
                    source,
                    limits: .unlimited,
                    isCancelled: { Task.isCancelled }
                ) else { return nil }
                guard !Task.isCancelled else { return nil }
                let prefix = indexed.prefixRows(40)
                let sampled = indexed.sampleRows(maxCount: 256)
                let alignments = Self.detectAlignments(sampleRows: sampled, columnCount: indexed.columnCount)
                let kinds = Self.inferColumnKinds(headers: indexed.headers, sampleRows: sampled, columnCount: indexed.columnCount)
                guard !Task.isCancelled else { return nil }
                return PreparedIndex(indexed: indexed, prefixRows: prefix, alignments: alignments, columnKinds: kinds)
            }
            guard !Task.isCancelled, let self, let prepared else { return }
            self.finishBackgroundParse(prepared)
        }
    }

    private func finishBackgroundParse(_ prepared: PreparedIndex) {
        isLoading = false
        data = .indexed(prepared.indexed)
        cachedSamplePrefix = prepared.prefixRows
        alignments = prepared.alignments
        resolvedColumnKinds = prepared.columnKinds
        clearDecodedRowCache()
        sort = nil
        pendingSort = nil
        sortedOrder = nil
        filteredRows = nil
        displayedRows = nil
        invalidateFindState()
        updateLoadingUI()
        reloadMetrics()
        updateRowCountLabel()
        collectionView.reloadData()
        updateFrozenColumnShadow()
        if !filterQuery.isEmpty {
            scheduleFilter(query: filterQuery, immediate: true)
        }
        onLoadComplete?()
    }

    /// Number of body rows currently shown (after filtering).
    var displayedBodyRowCount: Int {
        displayedRows?.count ?? data.bodyRowCount
    }

    /// Total body rows in the parsed table (before filtering).
    var totalBodyRowCount: Int {
        data.bodyRowCount
    }

    /// Header + displayed body rows.
    private var gridRowCount: Int {
        guard data.columnCount > 0 else { return 0 }
        return 1 + displayedBodyRowCount
    }

    private func bodyRowIndex(at position: Int) -> Int {
        if let displayedRows {
            return displayedRows.indices.contains(position) ? displayedRows[position] : position
        }
        return position
    }

    private func decodedRow(at bodyRow: Int) -> [String] {
        switch data {
        case .materialized(let table):
            guard table.rows.indices.contains(bodyRow) else { return [] }
            return table.rows[bodyRow]
        case .indexed(let indexed):
            if let cached = decodedRowCache[bodyRow] {
                return cached
            }
            let row = indexed.row(at: bodyRow)
            decodedRowCache[bodyRow] = row
            decodedRowLRU.append(bodyRow)
            if decodedRowLRU.count > Self.maxCachedRows {
                let evicted = decodedRowLRU.removeFirst()
                decodedRowCache.removeValue(forKey: evicted)
            }
            return row
        }
    }

    private func clearDecodedRowCache() {
        decodedRowCache.removeAll(keepingCapacity: true)
        decodedRowLRU.removeAll(keepingCapacity: true)
    }

    /// What the columns need: their measured widths, and room for the one-line
    /// caption or "Empty table" a card with no caption would wrap or clip. The
    /// card hugs it while the space it is given allows, else it fills that space
    /// and the grid scrolls sideways (`NativeDataTableBlockView.cardWidth`).
    var contentWidth: CGFloat {
        let columns = layout.columnWidths.reduce(0, +)
        let caption = data.truncationSummary != nil ? summaryLabel : emptyLabel
        guard !caption.isHidden else { return columns }
        return max(columns, ceil(caption.intrinsicContentSize.width) + 24)
    }

    /// The displayed table as copied text.
    func copyText(_ format: TableCopyFormat) -> String { drawnTable.copyText(format) }

    /// The table as the reader sees it: the shown rows in their drawn order, so
    /// a sorted or filtered grid copies what is on screen.
    private var drawnTable: DelimitedTable {
        data.materialize(order: displayedRows)
    }

    // MARK: - Filtering

    /// Formats the row count caption shown next to the filter field.
    static func formatRowCount(shown: Int, total: Int, isFiltered: Bool) -> String {
        if isFiltered {
            return "\(shown.formatted()) of \(total.formatted()) rows"
        }
        return total == 1 ? "1 row" : "\(total.formatted()) rows"
    }

    /// Sets the filter query programmatically (used by previews and tests).
    func setFilterQuery(_ query: String, immediate: Bool = false) {
        if filterField.text != query {
            filterField.text = query
        }
        scheduleFilter(query: query, immediate: immediate)
    }

    /// Waits for any in-flight background parse, filter, sort, or copy task to finish.
    func waitForPendingWorkForTesting() async {
        while true {
            if let task = loadTask {
                await task.value
                loadTask = nil
                continue
            }
            if let task = filterTask {
                await task.value
                filterTask = nil
                continue
            }
            if let task = sortTask {
                await task.value
                sortTask = nil
                continue
            }
            if let task = copyTask {
                await task.value
                copyTask = nil
                continue
            }
            break
        }
    }

    @objc private func filterFieldDidChange() {
        scheduleFilter(query: filterField.text ?? "", immediate: false)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    func textFieldShouldClear(_ textField: UITextField) -> Bool {
        scheduleFilter(query: "", immediate: true)
        return true
    }

    private func scheduleFilter(query: String, immediate: Bool) {
        if query.isEmpty, filteredRows == nil, filterTask == nil, !isLoading {
            filterQuery = ""
            return
        }
        filterQuery = query
        filterGeneration &+= 1
        let generation = filterGeneration
        filterTask?.cancel()
        filterTask = nil

        guard !isLoading else { return }

        if query.isEmpty {
            filteredRows = nil
            recomputeDisplayedRows()
            applyDisplayedRowsChange(resetVerticalScroll: true)
            return
        }

        let delay = immediate ? .zero : filterDebounce
        let currentData = data
        filterTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled else { return }
            let matches = await withCancellableDetachedTask(priority: .userInitiated) {
                currentData.filterRows(matching: query, isCancelled: { Task.isCancelled })
            }
            guard !Task.isCancelled, let self, self.filterGeneration == generation, let matches else { return }
            self.filteredRows = matches
            self.recomputeDisplayedRows()
            self.applyDisplayedRowsChange(resetVerticalScroll: true)
        }
    }

    private func recomputeDisplayedRows() {
        switch (sortedOrder, filteredRows) {
        case (nil, nil):
            displayedRows = nil
        case (nil, let filtered?):
            displayedRows = filtered
        case (let sorted?, nil):
            displayedRows = sorted
        case (let sorted?, let filtered?):
            let total = data.bodyRowCount
            var mask = [Bool](repeating: false, count: total)
            for row in filtered where row >= 0 && row < total {
                mask[row] = true
            }
            displayedRows = sorted.filter { $0 >= 0 && $0 < total && mask[$0] }
        }
    }

    private func applyDisplayedRowsChange(resetVerticalScroll: Bool) {
        invalidateFindState()
        updateRowCountLabel()
        updateEmptyLabel()
        collectionView.reloadData()
        if resetVerticalScroll {
            let topY = -collectionView.adjustedContentInset.top
            if abs(collectionView.contentOffset.y - topY) > 0.5 {
                collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: topY), animated: false)
            }
        }
        updateFrozenColumnShadow()
    }

    private func updateRowCountLabel() {
        guard configuration.showsFilterBar else { return }
        if isLoading {
            rowCountLabel.text = ""
            return
        }
        rowCountLabel.text = Self.formatRowCount(
            shown: displayedBodyRowCount,
            total: data.bodyRowCount,
            isFiltered: filteredRows != nil
        )
    }

    private func updateEmptyLabel() {
        if isLoading {
            emptyLabel.isHidden = true
            return
        }
        if data.displayedRowCount == 0 {
            emptyLabel.text = String(localized: "Empty table")
            emptyLabelTopConstraint?.constant = 16
            emptyLabel.isHidden = false
        } else if filteredRows != nil, displayedBodyRowCount == 0 {
            emptyLabel.text = String(localized: "No matching rows")
            emptyLabelTopConstraint?.constant = layout.headerHeight + 16
            emptyLabel.isHidden = false
        } else {
            emptyLabel.isHidden = true
        }
    }

    private func updateLoadingUI() {
        loadingLabel.isHidden = !isLoading
        filterField.isEnabled = !isLoading
        updateEmptyLabel()
        updateRowCountLabel()
    }

    // MARK: - Sorting

    /// Sorts by `column`'s header: largest or newest first for every kind but
    /// words, then the other way, then the table's own order. The whole table
    /// sorts, not the rows on screen: a capped grid shows the first rows of the
    /// sorted set. A column sorting would mean nothing for stays as it is.
    @discardableResult
    func sortColumn(_ column: Int) -> Bool {
        guard !isLoading, column >= 0, column < data.columnCount, column < columnKinds.count,
              let kind = columnKinds[column]
        else { return false }

        let targetSort = TableSort.afterTap(pendingSort ?? sort, column: column, kind: kind)
        sortGeneration &+= 1
        let generation = sortGeneration
        sortTask?.cancel()
        sortTask = nil

        guard let targetSort else {
            pendingSort = nil
            sort = nil
            sortedOrder = nil
            recomputeDisplayedRows()
            finishSortUIUpdate()
            return true
        }

        if data.bodyRowCount <= Self.asyncSortRowThreshold {
            let currentData = data
            pendingSort = nil
            sort = targetSort
            sortedOrder = targetSort.order(rowCount: currentData.bodyRowCount) { row in
                currentData.cell(bodyRow: row, column: column)
            }
            recomputeDisplayedRows()
            finishSortUIUpdate()
            return true
        }

        pendingSort = targetSort
        let currentData = data
        sortTask = Task { [weak self] in
            let order = await withCancellableDetachedTask(priority: .userInitiated) {
                targetSort.order(
                    rowCount: currentData.bodyRowCount,
                    isCancelled: { Task.isCancelled },
                    cell: { row in currentData.cell(bodyRow: row, column: column) }
                )
            }
            guard !Task.isCancelled, let self, self.sortGeneration == generation, let order else { return }
            self.sort = targetSort
            self.pendingSort = nil
            self.sortedOrder = order
            self.recomputeDisplayedRows()
            self.finishSortUIUpdate()
        }
        return true
    }

    private func finishSortUIUpdate() {
        invalidateFindState()
        // The sorted header shows its glyph past its name, which the column's
        // width has to hold.
        reloadMetrics()
        collectionView.reloadData()
        updateFrozenColumnShadow()
        onSortChange?()
    }

    /// Copy as TSV or Markdown, for the viewer's Copy button. Built lazily via
    /// `UIDeferredMenuElement.uncached` so loading/filtered state is read when
    /// the menu opens, and large tables stream off the main thread.
    func makeCopyMenu(didCopy: @escaping (String) -> Void) -> UIMenu? {
        UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                MainActor.assumeIsolated {
                    guard let self else {
                        completion([])
                        return
                    }
                    completion(self.copyMenuActions(didCopy: didCopy))
                }
            },
        ])
    }

    func copyMenuActions(didCopy: @escaping (String) -> Void) -> [UIMenuElement] {
        let partial = data.truncatedRows || data.truncatedColumns || data.truncatedCells
        let subtitle: String? = if isLoading {
            String(localized: "Loading…")
        } else if filteredRows != nil {
            String(localized: "Filtered rows only")
        } else if partial {
            String(localized: "Only the part shown")
        } else {
            nil
        }
        let attributes: UIMenuElement.Attributes = isLoading ? .disabled : []
        return TableCopyFormat.allCases.map { format in
            UIAction(
                title: format.menuTitle,
                subtitle: subtitle,
                image: UIImage(systemName: format.menuSymbol),
                attributes: attributes
            ) { [weak self] _ in
                self?.performCopy(format: format, didCopy: didCopy)
            }
        }
    }

    private func performCopy(format: TableCopyFormat, didCopy: @escaping (String) -> Void) {
        guard !isLoading else { return }
        copyTask?.cancel()
        copyTask = nil
        if displayedBodyRowCount <= Self.asyncCopyRowThreshold {
            didCopy(copyText(format))
            return
        }
        let currentData = data
        let order = displayedRows
        copyTask = Task { [weak self] in
            let text = await withCancellableDetachedTask(priority: .userInitiated) {
                currentData.streamCopyText(format, order: order, isCancelled: { Task.isCancelled })
            }
            guard !Task.isCancelled, let self, let text else { return }
            self.copyTask = nil
            didCopy(text)
        }
    }

    /// Highlights `rows`, redrawing only the cells on screen: a highlight
    /// changes a cell's colour, never the grid's size. `rows` are the table's own
    /// rows, which a sort may have drawn elsewhere.
    func setHighlightedRows(_ rows: Set<Int>) {
        guard rows != highlightedRows else { return }
        highlightedRows = rows
        for case let cell as DelimitedTableCell in collectionView.visibleCells where cell.dataRow != nil {
            mark(cell, highlighted: rows.contains(cell.dataRow ?? -1))
        }
    }

    /// A body cell's highlight, and for a linked row its button state.
    private func mark(_ cell: DelimitedTableCell, highlighted: Bool) {
        cell.setHighlighted(highlighted, palette: palette)
        guard onActivateRow != nil else { return }
        cell.accessibilityTraits = highlighted ? [.button, .selected] : .button
        cell.accessibilityValue = highlighted ? String(localized: "Selected") : nil
    }

    /// Scrolls the grid, not its host, so body `row` shows below the pinned
    /// header; nothing moves when it already shows. `row` is the table's own row,
    /// which a sort may have drawn elsewhere.
    func reveal(row: Int) {
        let position: Int? = if let displayedRows {
            displayedRows.firstIndex(of: row)
        } else {
            (row >= 0 && row < data.bodyRowCount) ? row : nil
        }
        guard let position else { return }
        let rowTop = layout.headerHeight + CGFloat(position) * layout.rowHeight
        let offset = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let visible = collectionView.bounds.height - collectionView.adjustedContentInset.top - layout.headerHeight
        guard visible > layout.rowHeight else { return }
        let shownTop = offset + layout.headerHeight
        guard rowTop < shownTop || rowTop + layout.rowHeight > shownTop + visible else { return }
        let maxOffset = max(0, collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        let target = min(max(0, rowTop - layout.headerHeight - (visible - layout.rowHeight) / 2), maxOffset)
        collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: target - collectionView.adjustedContentInset.top), animated: false)
    }

    /// Turns on Find over the cells: the full-screen viewer, where the grid is
    /// the page. Inline in a tool row or a note the page around it finds.
    func installFind() {
        guard activeFindInteraction == nil else { return }
        let interaction = UIFindInteraction(sessionDelegate: self)
        addInteraction(interaction)
        activeFindInteraction = interaction
    }

    /// The drawn grid item showing `cell`: the header row is 0, body rows follow in the drawn order.
    private func item(showing cell: DelimitedTableFindIndex.Cell) -> Int? {
        let row: Int
        if let dataRow = cell.dataRow {
            let position: Int? = if let displayedRows {
                displayedRows.firstIndex(of: dataRow)
            } else {
                (dataRow >= 0 && dataRow < data.bodyRowCount) ? dataRow : nil
            }
            guard let position else { return nil }
            row = position + 1
        } else {
            row = 0
        }
        return row * max(data.columnCount, 1) + cell.column
    }

    /// Scrolls the grid so `item` shows whole: beside the columns in view (and
    /// clear of a frozen first column), and for a body cell below the pinned
    /// header and above the keyboard and the find bar riding on it. A cell
    /// already in view stays where it is.
    private func revealFindItem(_ item: Int) {
        let columns = max(data.columnCount, 1)
        let column = item % columns
        guard let frame = layout.unpinnedFrameForItem(at: IndexPath(item: item, section: 0)) else { return }
        let inset = collectionView.adjustedContentInset
        let bounds = collectionView.bounds
        var offset = collectionView.contentOffset
        let frozenWidth = layout.pinnedColumnWidth
        if !(freezesFirstColumn && column == 0 && columns > 1) {
            let left = offset.x + inset.left + frozenWidth
            let width = max(1, bounds.width - inset.left - inset.right - frozenWidth)
            if frame.minX < left || frame.maxX > left + width {
                offset.x = frame.minX - inset.left - frozenWidth - max(0, (width - frame.width) / 2)
            }
        }
        if item >= columns {
            // The keyboard's top, in the grid's visible frame.
            let keyboardTop = keyboardLayoutGuide.layoutFrame.minY - collectionView.frame.minY
            let bandTop = inset.top + layout.headerHeight
            let bandBottom = min(bounds.height - inset.bottom, keyboardTop)
            if frame.minY < offset.y + bandTop || frame.maxY > offset.y + bandBottom {
                offset.y = frame.minY - bandTop - max(0, bandBottom - bandTop - frame.height) / 3
            }
        }
        let content = collectionView.contentSize
        offset.x = min(max(-inset.left, offset.x), max(-inset.left, content.width - bounds.width + inset.right))
        offset.y = min(max(-inset.top, offset.y), max(-inset.top, content.height - bounds.height + inset.bottom))
        collectionView.setContentOffset(offset, animated: false)
    }

    func displays(_ other: DelimitedTableViewerPlan) -> Bool {
        guard themeID == ThemeRuntimeState.currentThemeID() else { return false }
        if let materializedPlan {
            return materializedPlan == other
        }
        return identityFormat == other.format && identitySource == other.source
    }

    func applyReaderPreferences(_ preferences: FullScreenReaderPreferences) {
        let nextScale = CGFloat(preferences.textScale)
        guard abs(nextScale - textScale) > 0.001 else { return }
        textScale = nextScale
        reloadMetrics()
        collectionView.reloadData()
        updateFrozenColumnShadow()
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        let width = targetSize.width > 0 ? targetSize.width : bounds.width
        return CGSize(width: max(1, width), height: fittedContentHeight(forWidth: width))
    }

    private func fittedContentHeight(forWidth width: CGFloat) -> CGFloat {
        var height: CGFloat = 0
        if configuration.showsFilterBar {
            height += 50
        }
        if data.truncationSummary != nil {
            let summaryWidth = max(1, width - 24)
            height += 8
            height += ceil(summaryLabel.sizeThatFits(
                CGSize(width: summaryWidth, height: .greatestFiniteMagnitude)
            ).height)
            height += 4
        }
        if gridRowCount == 0 {
            height += 48
        } else {
            height += layout.headerHeight + CGFloat(gridRowCount - 1) * layout.rowHeight
        }
        return max(1, ceil(height))
    }

    private func configure() {
        backgroundColor = palette.ui.bgDark
        collectionView.backgroundColor = .clear
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(DelimitedTableCell.self, forCellWithReuseIdentifier: DelimitedTableCell.reuseID)
        collectionView.alwaysBounceVertical = false
        collectionView.alwaysBounceHorizontal = true
        collectionView.keyboardDismissMode = configuration.showsFilterBar ? .onDrag : .none
        collectionView.accessibilityIdentifier = "delimited-table.grid"
        collectionView.translatesAutoresizingMaskIntoConstraints = false

        summaryLabel.font = .preferredFont(forTextStyle: .caption1)
        summaryLabel.adjustsFontForContentSizeCategory = true
        summaryLabel.textColor = palette.ui.comment
        summaryLabel.numberOfLines = 0
        summaryLabel.text = data.truncationSummary
        summaryLabel.isHidden = data.truncationSummary == nil
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = .preferredFont(forTextStyle: .caption1)
        emptyLabel.adjustsFontForContentSizeCategory = true
        emptyLabel.textColor = palette.ui.comment
        emptyLabel.text = String(localized: "Empty table")
        emptyLabel.accessibilityIdentifier = "dataTable.empty"
        emptyLabel.isHidden = isLoading || data.displayedRowCount > 0
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        loadingLabel.font = .preferredFont(forTextStyle: .subheadline)
        loadingLabel.adjustsFontForContentSizeCategory = true
        loadingLabel.textColor = palette.ui.comment
        loadingLabel.text = String(localized: "Loading table…")
        loadingLabel.accessibilityIdentifier = "dataTable.loading"
        loadingLabel.isHidden = !isLoading
        loadingLabel.translatesAutoresizingMaskIntoConstraints = false

        headerBackdrop.backgroundColor = palette.ui.bgDark
        headerBackdrop.isUserInteractionEnabled = false

        frozenColumnShadow.isUserInteractionEnabled = false
        frozenColumnShadow.isHidden = true

        addSubview(summaryLabel)
        addSubview(collectionView)
        addSubview(headerBackdrop)
        addSubview(frozenColumnShadow)
        addSubview(emptyLabel)
        addSubview(loadingLabel)

        var constraints: [NSLayoutConstraint] = []
        let summaryVisible = data.truncationSummary != nil

        if configuration.showsFilterBar {
            configureFilterBar()
            addSubview(filterBarContainer)
            constraints += [
                filterBarContainer.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
                filterBarContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
                filterBarContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
                summaryLabel.topAnchor.constraint(equalTo: filterBarContainer.bottomAnchor, constant: 6),
                collectionView.topAnchor.constraint(
                    equalTo: summaryVisible ? summaryLabel.bottomAnchor : filterBarContainer.bottomAnchor,
                    constant: summaryVisible ? 4 : 0
                ),
                collectionView.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
            ]
        } else {
            constraints += [
                summaryLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
                collectionView.topAnchor.constraint(
                    equalTo: summaryVisible ? summaryLabel.bottomAnchor : topAnchor,
                    constant: summaryVisible ? 4 : 0
                ),
                collectionView.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
        }

        let emptyTop = emptyLabel.topAnchor.constraint(equalTo: collectionView.topAnchor, constant: 16)
        emptyLabelTopConstraint = emptyTop

        constraints += [
            summaryLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            summaryLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            collectionView.leadingAnchor.constraint(equalTo: leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: trailingAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyTop,

            loadingLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            loadingLabel.centerYAnchor.constraint(equalTo: collectionView.centerYAnchor),
        ]

        NSLayoutConstraint.activate(constraints)

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: Self, _) in
            view.handleContentSizeCategoryChange()
        }
    }

    private func configureFilterBar() {
        filterBarContainer.backgroundColor = palette.ui.bgDark
        filterBarContainer.translatesAutoresizingMaskIntoConstraints = false

        filterField.font = .preferredFont(forTextStyle: .subheadline)
        filterField.adjustsFontForContentSizeCategory = true
        filterField.textColor = palette.ui.fg
        filterField.tintColor = palette.ui.cyan
        filterField.backgroundColor = palette.ui.bgHighlight
        filterField.attributedPlaceholder = NSAttributedString(
            string: String(localized: "Filter rows"),
            attributes: [.foregroundColor: palette.ui.comment]
        )
        filterField.leftView?.tintColor = palette.ui.comment
        filterField.clearButtonMode = .whileEditing
        filterField.returnKeyType = .search
        filterField.autocorrectionType = .no
        filterField.autocapitalizationType = .none
        filterField.spellCheckingType = .no
        filterField.delegate = self
        filterField.addTarget(self, action: #selector(filterFieldDidChange), for: .editingChanged)
        filterField.accessibilityIdentifier = "dataTable.filter"
        filterField.accessibilityLabel = String(localized: "Filter rows")
        filterField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        filterField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let countBase = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        rowCountLabel.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: countBase)
        rowCountLabel.adjustsFontForContentSizeCategory = true
        rowCountLabel.textColor = palette.ui.comment
        rowCountLabel.accessibilityIdentifier = "dataTable.rowCount"
        rowCountLabel.setContentHuggingPriority(.required, for: .horizontal)
        rowCountLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        filterBarStack.addArrangedSubview(filterField)
        filterBarStack.addArrangedSubview(rowCountLabel)
        filterBarStack.translatesAutoresizingMaskIntoConstraints = false
        updateFilterBarAxis()

        filterBarDivider.backgroundColor = palette.ui.comment.withAlphaComponent(0.25)
        filterBarDivider.translatesAutoresizingMaskIntoConstraints = false
        let hairline = filterBarDivider.heightAnchor.constraint(equalToConstant: 1 / max(traitCollection.displayScale, 1))
        filterBarDividerHeight = hairline

        filterBarContainer.addSubview(filterBarStack)
        filterBarContainer.addSubview(filterBarDivider)

        let minFieldWidth = filterField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120)
        minFieldWidth.priority = .defaultHigh

        NSLayoutConstraint.activate([
            filterBarStack.topAnchor.constraint(equalTo: filterBarContainer.topAnchor, constant: 6),
            filterBarStack.bottomAnchor.constraint(equalTo: filterBarContainer.bottomAnchor, constant: -8),
            filterBarStack.leadingAnchor.constraint(equalTo: filterBarContainer.leadingAnchor, constant: 12),
            filterBarStack.trailingAnchor.constraint(equalTo: filterBarContainer.trailingAnchor, constant: -12),
            filterField.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
            minFieldWidth,
            filterBarDivider.leadingAnchor.constraint(equalTo: filterBarContainer.leadingAnchor),
            filterBarDivider.trailingAnchor.constraint(equalTo: filterBarContainer.trailingAnchor),
            filterBarDivider.bottomAnchor.constraint(equalTo: filterBarContainer.bottomAnchor),
            hairline,
        ])
    }

    private func updateFilterBarAxis() {
        if traitCollection.preferredContentSizeCategory.isAccessibilityCategory {
            filterBarStack.axis = .vertical
            filterBarStack.alignment = .fill
            filterBarStack.spacing = 4
            rowCountLabel.textAlignment = .natural
        } else {
            filterBarStack.axis = .horizontal
            filterBarStack.alignment = .center
            filterBarStack.spacing = 10
            rowCountLabel.textAlignment = .right
        }
    }

    private func handleContentSizeCategoryChange() {
        if configuration.showsFilterBar {
            updateFilterBarAxis()
        }
        reloadMetrics()
        updateEmptyLabel()
        collectionView.reloadData()
        updateFrozenColumnShadow()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        filterBarDividerHeight?.constant = 1 / max(traitCollection.displayScale, 1)
        applyColumnWidths(forceInvalidate: false)
        let grid = collectionView.frame
        headerBackdrop.frame = CGRect(
            x: grid.minX,
            y: grid.minY,
            width: grid.width,
            height: max(0, collectionView.adjustedContentInset.top)
        )
        updateFrozenColumnShadow()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateFrozenColumnShadow()
    }

    private func updateFrozenColumnShadow() {
        let frozenWidth = layout.pinnedColumnWidth
        let leftInset = max(0, collectionView.adjustedContentInset.left)
        let scrollX = collectionView.contentOffset.x + leftInset
        guard freezesFirstColumn, frozenWidth > 0, scrollX > 0.5, gridRowCount > 0 else {
            frozenColumnShadow.isHidden = true
            return
        }
        let topInset = max(0, collectionView.adjustedContentInset.top)
        let grid = collectionView.frame
        frozenColumnShadow.frame = CGRect(
            x: grid.minX + leftInset + frozenWidth,
            y: grid.minY + topInset,
            width: 8,
            height: max(0, grid.height - topInset)
        )
        frozenColumnShadow.isHidden = false
    }

    private func reloadMetrics() {
        if alignments.isEmpty, data.columnCount > 0 {
            let sample = cachedSamplePrefix ?? data.sampleRows(maxCount: 200)
            alignments = Self.detectAlignments(sampleRows: sample, columnCount: data.columnCount)
        }
        let font = cellFont(isHeader: false)
        rawColumnWidths = measuredColumnWidths(font: font)
        layout.rowHeight = ceil(font.lineHeight + 14)
        layout.headerHeight = ceil(cellFont(isHeader: true).lineHeight + 16)
        applyColumnWidths(forceInvalidate: true)
    }

    private func applyColumnWidths(forceInvalidate: Bool) {
        var effective = rawColumnWidths
        if freezesFirstColumn, effective.count > 1, bounds.width > 0 {
            let maxFrozen = max(72, floor(bounds.width * 0.42))
            effective[0] = min(effective[0], maxFrozen)
        }
        if forceInvalidate || effective != layout.columnWidths {
            layout.columnWidths = effective
            layout.invalidateLayout()
        }
    }

    /// Detects right-aligned numeric columns directly from raw cell strings
    /// without allocating `[MarkdownInline]` arrays.
    nonisolated private static func detectAlignments(
        sampleRows: [[String]],
        columnCount: Int
    ) -> [MarkdownTableColumnAlignment] {
        guard columnCount > 0 else { return [] }
        var hasNumber = [Bool](repeating: false, count: columnCount)
        var hasText = [Bool](repeating: false, count: columnCount)
        for row in sampleRows {
            let limit = min(row.count, columnCount)
            for col in 0 ..< limit where !hasText[col] {
                switch MarkdownTableColumnAlignment.kind(of: row[col]) {
                case .empty: break
                case .number: hasNumber[col] = true
                case .text: hasText[col] = true
                }
            }
        }
        return (0 ..< columnCount).map { col in
            (hasNumber[col] && !hasText[col]) ? .trailing : .leading
        }
    }

    nonisolated private static func inferColumnKinds(
        headers: [String],
        sampleRows: [[String]],
        columnCount: Int
    ) -> [TableValueKind?] {
        (0 ..< columnCount).map { column in
            let context = TableValueContext()
            return TableSort.kind(
                of: sampleRows.map { column < $0.count ? $0[column] : "" },
                header: column < headers.count ? headers[column] : nil,
                context: context
            )
        }
    }

    /// Proportional, as the Markdown table reads, with tabular digits so numbers
    /// stack by place value.
    private func cellFont(isHeader: Bool) -> UIFont {
        let size = 15 * textScale
        let base = UIFont.monospacedDigitSystemFont(ofSize: size, weight: isHeader ? .semibold : .regular)
        return UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: base)
    }

    private func measuredColumnWidths(font: UIFont) -> [CGFloat] {
        let columns = data.columnCount
        guard columns > 0 else { return [] }
        let minWidth: CGFloat = 72
        let maxWidth: CGFloat = 240
        var widths = Array(repeating: minWidth, count: columns)
        let prefix = cachedSamplePrefix ?? data.prefixRows(40)
        let sampleRows = [data.headers] + prefix
        // The header draws semibold, wider than the cells: measure it so.
        let headerFont = cellFont(isHeader: true)
        for (rowIndex, row) in sampleRows.enumerated() {
            for (index, cell) in row.enumerated() where index < columns {
                let raw = rowIndex == 0 ? cell + sortGlyph(column: index) : cell
                let clipped = raw.count > 64 ? String(raw.prefix(64)) : raw
                let width = (clipped as NSString).size(withAttributes: [.font: rowIndex == 0 ? headerFont : font]).width + 20
                widths[index] = min(maxWidth, max(widths[index], ceil(width)))
            }
        }
        return widths
    }

    /// The mark after a sorted header's name: its glyph, or nothing.
    private func sortGlyph(column: Int) -> String {
        guard let sort, sort.column == column else { return "" }
        return " " + sort.glyph
    }

    private struct CellContent {
        let text: String
        let isHeader: Bool
        let header: String
        /// The drawn row: 0 is the header, body rows from 1.
        let row: Int
        /// The table's own body row the cell shows, which a sort or filter may have moved.
        let dataRow: Int?
    }

    private func cellContent(at item: Int) -> CellContent {
        let columns = max(data.columnCount, 1)
        let row = item / columns
        let column = item % columns
        let header = data.headers.indices.contains(column) ? data.headers[column] : ""
        if row == 0 {
            return CellContent(text: header + sortGlyph(column: column), isHeader: true, header: header, row: 0, dataRow: nil)
        }
        let dataRow = bodyRowIndex(at: row - 1)
        let body = decodedRow(at: dataRow)
        let text = body.indices.contains(column) ? body[column] : ""
        return CellContent(text: text, isHeader: false, header: header, row: row, dataRow: dataRow)
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        gridRowCount * data.columnCount
    }

    func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        guard let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: DelimitedTableCell.reuseID,
            for: indexPath
        ) as? DelimitedTableCell else {
            return UICollectionViewCell()
        }
        let item = cellContent(at: indexPath.item)
        let column = indexPath.item % max(data.columnCount, 1)
        let shownCell = DelimitedTableFindIndex.Cell(dataRow: item.dataRow, column: column)
        let isFrozenColumn = freezesFirstColumn && column == 0 && data.columnCount > 1
        cell.apply(
            text: item.text,
            row: item.row,
            dataRow: item.dataRow,
            alignment: column < alignments.count ? alignments[column] : .leading,
            palette: palette,
            font: cellFont(isHeader: item.isHeader),
            isFrozenColumn: isFrozenColumn,
            findMatches: findMarks[shownCell] ?? [],
            currentFindMatch: findCurrent.flatMap { $0.cell == shownCell ? $0.range : nil }
        )
        let title = columnTitle(of: item, at: indexPath)
        cell.accessibilityIdentifier = nil
        cell.accessibilityValue = nil
        cell.onActivate = nil
        if item.isHeader {
            // Every sortable header sorts its column: a tap and an accessibility
            // activation run the same owner action. A column sorting would mean
            // nothing for is not a control.
            cell.accessibilityLabel = title
            let sortable = column < columnKinds.count && columnKinds[column] != nil
            cell.accessibilityTraits = sortable ? [.header, .button] : .header
            if sortable {
                cell.accessibilityIdentifier = "dataTable.header.\(column)"
                if let sort, sort.column == column {
                    cell.accessibilityValue = sort.stateDescription
                }
                cell.onActivate = { [weak self] in self?.sortColumn(column) ?? false }
            }
        } else if let dataRow = item.dataRow {
            cell.accessibilityLabel = "\(title), row \(item.row), \(item.text)"
            cell.accessibilityTraits = (allowsCellDetail && !item.text.isEmpty) ? .button : .staticText
            mark(cell, highlighted: highlightedRows.contains(dataRow))
            if onActivateRow != nil {
                cell.accessibilityIdentifier = "dataTable.row.\(dataRow).\(column)"
                cell.onActivate = { [weak self] in self?.activate(row: dataRow) ?? false }
            }
        }
        return cell
    }

    /// A body row's owner action, for a tap and an accessibility activation alike.
    private func activate(row: Int) -> Bool {
        guard let onActivateRow, row >= 0, row < data.bodyRowCount else { return false }
        onActivateRow(row)
        return true
    }

    /// The column's header, or "Column N" for a column without one.
    private func columnTitle(of item: CellContent, at indexPath: IndexPath) -> String {
        guard item.header.isEmpty else { return item.header }
        return String(localized: "Column \(indexPath.item % max(data.columnCount, 1) + 1)")
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        let item = cellContent(at: indexPath.item)
        if item.isHeader {
            let column = indexPath.item % max(data.columnCount, 1)
            return column < columnKinds.count && columnKinds[column] != nil
        }
        if onActivateRow != nil { return true }
        guard allowsCellDetail else { return false }
        return !item.text.isEmpty
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        let column = indexPath.item % max(data.columnCount, 1)
        let item = cellContent(at: indexPath.item)
        if item.isHeader {
            _ = sortColumn(column)
            return
        }
        if onActivateRow != nil {
            _ = activate(row: item.dataRow ?? item.row - 1)
            return
        }
        guard allowsCellDetail else { return }
        guard let presenter = nearestViewController else { return }
        let detail = TableCellDetailViewController.makeNavigationController(
            title: columnTitle(of: item, at: indexPath),
            text: item.text,
            palette: palette
        )
        guard Router.note(detail, from: presenter) else { return }
        presenter.present(detail, animated: true)
    }
}

// MARK: - Find

extension DelimitedTableRenderView: SegmentedFindable, UIFindInteractionDelegate {
    /// Large full-screen tables above `findCellBudget` route Find (⌘F / bar
    /// Find button) directly to the filter field instead of building a full-table
    /// `DelimitedTableFindIndex` across hundreds of thousands of cells.
    var routesFindToFilterField: Bool {
        configuration.showsFilterBar && (isLoading || gridRowCount * data.columnCount > Self.findCellBudget)
    }

    func presentFind() {
        if routesFindToFilterField {
            activeFindInteraction?.dismissFindNavigator()
            filterField.becomeFirstResponder()
            return
        }
        becomeFirstResponder()
        activeFindInteraction?.presentFindNavigator(showingReplace: false)
    }

    private func invalidateFindState() {
        findTextCache.invalidate()
        searchedFindIndex = nil
        findMatches = []
        findMarks = [:]
        findCurrent = nil
        if routesFindToFilterField {
            activeFindInteraction?.dismissFindNavigator()
        }
        (activeFindInteraction?.activeFindSession as? SegmentedFindSession)?.contentDidChange()
    }

    func findInteraction(_ interaction: UIFindInteraction, sessionFor view: UIView) -> UIFindSession? {
        SegmentedFindSession(body: self)
    }

    func findInteraction(_ interaction: UIFindInteraction, didEnd session: UIFindSession) {
        markFindMatches([])
    }

    /// The find bar rides on the first responder (`presentFind`).
    override var canBecomeFirstResponder: Bool { activeFindInteraction != nil || super.canBecomeFirstResponder }

    /// The cells in the order drawn: the header, then the body rows as filtered and sorted.
    func findText(then: @escaping @MainActor (SegmentedFindText) -> Void) {
        let currentData = data
        let order = displayedRows
        let cellBudget = Self.findCellBudget
        findTextCache.value(building: {
            DelimitedTableFindIndex(data: currentData, order: order, maxCells: cellBudget)
        }, then: { [weak self] index in
            self?.searchedFindIndex = index
            then(index.text)
        })
    }

    func markFindMatches(_ matches: [NSRange]) {
        var marks: [DelimitedTableFindIndex.Cell: [NSRange]] = [:]
        if let index = searchedFindIndex {
            for match in matches {
                guard let found = index.cell(at: match) else { continue }
                marks[found.cell, default: []].append(found.range)
            }
        }
        findMatches = matches
        findMarks = marks
        findCurrent = nil
        collectionView.reconfigureItems(at: collectionView.indexPathsForVisibleItems)
    }

    func showFindMatch(at index: Int) {
        guard findMatches.indices.contains(index) else { return }
        let previous = findCurrent.flatMap { item(showing: $0.cell) }
        findCurrent = searchedFindIndex?.cell(at: findMatches[index])
        let current = findCurrent.flatMap { item(showing: $0.cell) }
        if let current { revealFindItem(current) }
        let changed = Set([previous, current].compactMap { $0 }).map { IndexPath(item: $0, section: 0) }
        let visible = Set(collectionView.indexPathsForVisibleItems)
        collectionView.reconfigureItems(at: changed.filter(visible.contains))
    }
}

/// A table's cells as find searches them: one run of text, cell after cell in
/// the order drawn (the header, then the body rows as sorted, left to right).
/// Each cell starts one past the end of the one before, so no match spans two
/// cells and every match maps back to the one cell that holds it.
struct DelimitedTableFindIndex: Sendable {
    /// A cell by what it shows, which a sort does not change: its body row
    /// (nil for the header) and its column.
    struct Cell: Hashable, Sendable {
        let dataRow: Int?
        let column: Int
    }

    /// Each cell's text and its start in the whole. Empty cells are left out.
    let text: SegmentedFindText
    private let lengths: [Int]
    private let cells: [Cell]

    /// `order[position]` is the body row drawn at `position`.
    init(headers: [String], rows: [[String]], order: [Int], columnCount: Int) {
        var starts: [Int] = []
        var texts: [String] = []
        var lengths: [Int] = []
        var cells: [Cell] = []
        var start = 0
        func add(_ row: [String], dataRow: Int?) {
            for column in 0 ..< min(row.count, columnCount) where !row[column].isEmpty {
                let length = row[column].utf16.count
                starts.append(start)
                texts.append(row[column])
                lengths.append(length)
                cells.append(Cell(dataRow: dataRow, column: column))
                start += length + 1
            }
        }
        add(headers, dataRow: nil)
        for dataRow in order where rows.indices.contains(dataRow) {
            add(rows[dataRow], dataRow: dataRow)
        }
        text = SegmentedFindText(starts: starts, texts: texts)
        self.lengths = lengths
        self.cells = cells
    }

    /// Builds a bounded find index over `data` in `order` (or all rows when `order` is nil).
    init(data: DelimitedTableData, order: [Int]?, maxCells: Int = .max) {
        var starts: [Int] = []
        var texts: [String] = []
        var lengths: [Int] = []
        var cells: [Cell] = []
        var start = 0
        let columnCount = data.columnCount
        func add(_ row: [String], dataRow: Int?) -> Bool {
            for column in 0 ..< min(row.count, columnCount) where !row[column].isEmpty {
                if cells.count >= maxCells { return false }
                let length = row[column].utf16.count
                starts.append(start)
                texts.append(row[column])
                lengths.append(length)
                cells.append(Cell(dataRow: dataRow, column: column))
                start += length + 1
            }
            return true
        }
        if add(data.headers, dataRow: nil) {
            if let order {
                for dataRow in order where dataRow >= 0 && dataRow < data.bodyRowCount {
                    if !add(data.row(at: dataRow), dataRow: dataRow) { break }
                }
            } else {
                for dataRow in 0 ..< data.bodyRowCount where !add(data.row(at: dataRow), dataRow: dataRow) {
                    break
                }
            }
        }
        text = SegmentedFindText(starts: starts, texts: texts)
        self.lengths = lengths
        self.cells = cells
    }

    /// The cell holding `range` of the whole, and the range within its text;
    /// nil when no one cell holds it.
    func cell(at range: NSRange) -> (cell: Cell, range: NSRange)? {
        let starts = text.starts
        var low = 0
        var high = starts.count - 1
        while low <= high {
            let middle = (low + high) / 2
            if range.location < starts[middle] {
                high = middle - 1
            } else if range.location > starts[middle] + lengths[middle] {
                low = middle + 1
            } else {
                let local = NSRange(location: range.location - starts[middle], length: range.length)
                return NSMaxRange(local) <= lengths[middle] ? (cells[middle], local) : nil
            }
        }
        return nil
    }
}
