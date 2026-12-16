import UIKit

/// A table of the view grammar, in chat and the reader: a table grid
/// (`DelimitedTableRenderView`) whose rows come from a ` ```csv ` or
/// ` ```tsv ` fence's body, or from a CSV or TSV file the document embeds
/// (`![[laps.csv]]`).
///
/// A file reads through the chart loader's shared, version-cached reads
/// (`VegaLiteChartLoader.loadTable`), so a table and the charts of the same
/// file read it once, and a file that cannot be shown gets a chart's card.
///
/// The table links with the other blocks of its document by column name
/// (`VegaLiteLinking`, `VegaLiteSelectionStore`): another block's scrub marks
/// the row nearest (or equal to) its value and its highlight the rows that
/// hold it, and the grid scrolls the first into view. A tap on a row, or its
/// accessibility activation, shares the row's category and id-like columns
/// (`VegaLiteLinking.tapColumns`); the highlighted row again clears it.
///
/// The grid shows at most `maxRows` rows and stands as tall as its rows, up to
/// `maxGridHeight`. A vertical swipe on it always moves the page
/// (`DelimitedTableRenderView.sitsInScrollingPage`); a longer table shows how
/// many rows it has and opens whole full screen, and a linked row past its
/// first rows still scrolls into the grid. A highlight changes colours only, so
/// the block never changes size while a chart is scrubbed. A tap on a header
/// sorts the whole table by that column (`DelimitedTableRenderView.sortColumn`),
/// so the rows on screen are the first of the sorted set and "All N rows" opens
/// it in the same order. A column of plain numbers shows each with as many
/// decimals as the column's longest (`alignedDecimals`).
///
/// The card hugs its columns, left aligned as a Markdown table does, while they
/// fit the space the block is given; columns that do not fit fill it and scroll
/// sideways (`cardWidth(content:available:)`), so no background ever shows past
/// the last column.
///
/// Inside a `::: {.stats}` div the same rows draw as headline stats instead
/// (`LiveDocumentStatsView`). A table of a `datasource:` path shows "Load live
/// data" until its document's live data is loaded, asks again as its answer
/// ages (`LiveSourceRefresh`), and keeps its rows on screen while a control's
/// new value is read.
@MainActor
final class NativeDataTableBlockView: UIView, VegaLiteSelectionObserver {
    private let codeBlockView = NativeCodeBlockView()
    private let statusLabel: UILabel = {
        let label = UILabel()
        label.font = AppFont.systemSmall
        label.textAlignment = .center
        return label
    }()
    private let stack: UIStackView = {
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }()
    private var gridView: DelimitedTableRenderView?
    /// The rows as stats, for a block inside a `::: {.stats}` div.
    private var statsView: LiveDocumentStatsView?
    /// Asks an embedded source again as its answer ages.
    private let sourceRefresh = LiveSourceRefresh()
    /// Holds the grid at its own width: the stack fills every arranged subview,
    /// so the card cannot hug inside it (`updateGridWidth()`).
    private let gridHolder = UIView()
    /// The grid's width: its columns' width, up to the block's.
    private var gridWidth: NSLayoutConstraint?
    /// Under a grid taller than `maxGridHeight`: opens the whole table full screen.
    private var allRowsButton: UIButton?
    private var cardView: VegaLiteFallbackCardView?
    private var bodyHeight: NSLayoutConstraint?
    /// Selections when no enclosing document shares its own.
    private let ownSelections = VegaLiteSelectionStore()
    private var store: VegaLiteSelectionStore?

    private struct Block: Equatable {
        let data: MarkdownDataBlock
        let identity: MarkdownResourceAccess.Identity
        /// The document's chart categories: with the id-like columns, what a row tap shares.
        let categories: Set<String>

        /// The file's name, for a table read from one.
        var fileName: String? {
            guard case .file(let embed) = data else { return nil }
            return embed.fileName
        }
    }

    private var block: Block?
    /// The reads of the file `block` embeds, kept to ask for it again.
    private var access: MarkdownResourceAccess?
    /// A revalidation asked for while a read ran (`revalidateFile`).
    private var revalidatesAfterLoad = false
    private var palette: ThemePalette?
    private var loadTask: Task<Void, Never>?
    /// What the shown rows answer a selection with.
    private var rows: VegaLiteLinkedRows?
    private var shownTable: VegaLiteTable?

    /// The most rows a block shows (view grammar: a data file holds at most 5,000).
    static let maxRows = 5_000
    /// The tallest the grid stands inline, about sixteen rows; a longer table
    /// offers its rows full screen.
    static let maxGridHeight: CGFloat = 600
    private static let loadingHeight: CGFloat = 96

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        codeBlockView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(codeBlockView)
        addSubview(stack)
        NSLayoutConstraint.activate([
            codeBlockView.topAnchor.constraint(equalTo: topAnchor),
            codeBlockView.leadingAnchor.constraint(equalTo: leadingAnchor),
            codeBlockView.trailingAnchor.constraint(equalTo: trailingAnchor),
            codeBlockView.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        stack.isHidden = true
        sourceRefresh.onFire = { [weak self] in self?.revalidateFile(fresh: false) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        sourceRefresh.resume()
        attach(to: enclosingVegaLiteSelections ?? ownSelections)
    }

    private func attach(to store: VegaLiteSelectionStore) {
        guard store !== self.store else { return }
        self.store?.removeObserver(self)
        self.store = store
        store.addObserver(self)
        showLinks(reveal: false)
    }

    /// The fence is still open: show its text as it streams.
    func applyAsCode(code: String, language: String, palette: ThemePalette, isOpen: Bool) {
        reset()
        stack.isHidden = true
        codeBlockView.isHidden = false
        codeBlockView.apply(language: language, code: code, palette: palette, isOpen: isOpen)
    }

    /// The fence is closed, or the block reads a file: show its table.
    /// `categories` are the fields the document's charts use as categories
    /// (`VegaLiteChartLoader.linkedColumns`).
    func applyAsTable(
        _ data: MarkdownDataBlock,
        access: MarkdownResourceAccess,
        categories: Set<String>,
        palette: ThemePalette
    ) {
        let next = Block(data: data, identity: access.identity, categories: categories)
        let showsRows = gridView != nil || statsView != nil
        if next == block, self.palette?.uiCache === palette.uiCache, showsRows || cardView != nil || loadTask != nil { return }
        // The same table whose document's live data changed (a control's value)
        // keeps its rows on screen until the new ones are read.
        let holdsRows = showsRows && block?.data == data && self.palette?.uiCache === palette.uiCache
            && block?.identity.hasSameOrigin(as: access.identity) == true
        if holdsRows {
            loadTask?.cancel()
            loadTask = nil
            revalidatesAfterLoad = false
            sourceRefresh.cancel()
        } else {
            reset()
        }
        block = next
        self.palette = palette
        codeBlockView.isHidden = true
        stack.isHidden = false
        let embed: MarkdownDataEmbed
        switch data {
        case .fence(let kind, let code), .statsFence(let kind, let code):
            show(Self.inlineTable(code, language: kind.rawValue))
            return
        case .file(let file):
            embed = file
        }
        if access.identity.liveData == .notLoaded, embed.sourcePath != nil {
            // Nothing reads a source before the person asks for the document's live data.
            removeBody()
            let card = VegaLiteFallbackCardView(liveDataGate: embed.filePath, title: nil, subject: .table, palette: palette)
            stack.addArrangedSubview(card)
            cardView = card
            invalidateHost()
            return
        }
        if let cached = VegaLiteChartLoader.cachedTable(embed, access: access) {
            show(.success(cached))
        } else if let failure = VegaLiteChartLoader.preparedTableFailure(embed, access: access) {
            // An export prepared this table and could not read it: its draw
            // cannot wait, so the block shows the card now.
            show(.failure(failure))
        } else if !holdsRows {
            showStatus(String(localized: "Loading table…"))
        }
        // A cached table is asked for again holding its version: an unchanged
        // file answers 304 and nothing redraws.
        load(embed, access: access, block: next, replacesRows: holdsRows)
    }

    /// Asks again for an embedded table's file (a document that knows it changed),
    /// past any answer the loader shares for a moment: a changed file replaces the
    /// table or card shown. A block still reading asks again when that read ends.
    /// Without `fresh` (a source's answer aged), an answer another block just got stands.
    func revalidateFile(fresh: Bool = true) {
        guard let block, case .file(let embed) = block.data, let access else { return }
        guard loadTask == nil else {
            revalidatesAfterLoad = true
            return
        }
        load(embed, access: access, block: block, fresh: fresh)
    }

    /// `replacesRows`: the rows shown were read for other control values, so a
    /// refusal of the new ones takes their place instead of leaving them.
    private func load(
        _ embed: MarkdownDataEmbed, access: MarkdownResourceAccess, block next: Block, fresh: Bool = false,
        replacesRows: Bool = false
    ) {
        self.access = access
        loadTask = Task { [weak self] in
            let result = await VegaLiteChartLoader.loadTable(embed, access: access, fresh: fresh)
            guard !Task.isCancelled, let self, self.block == next else { return }
            // Held through the settle wait too, so a block reused for other
            // content (`reset`) cancels the whole load. A revalidation asked for
            // meanwhile runs then: this read may have answered before the change.
            defer {
                if !Task.isCancelled {
                    self.loadTask = nil
                    self.sourceRefresh.schedule(
                        at: VegaLiteChartLoader.sourceRefreshDeadline(embed, access: access),
                        for: self,
                        clock: access.liveSourceClock
                    )
                    if self.revalidatesAfterLoad {
                        self.revalidatesAfterLoad = false
                        self.revalidateFile()
                    }
                }
            }
            if case .success(let table) = result, table == self.shownTable { return }
            if case .failure(.unavailable(_, let isFinal)) = result, self.shownTable != nil, !(replacesRows && isFinal) { return }
            self.show(result)
            // A card for a file a write got in the way of gives way to the
            // settled file; one that stays unreadable keeps it, and one the
            // server answered for (not there, refused) is not asked again.
            guard case .failure(.unavailable(_, isFinal: false)) = result else { return }
            try? await access.liveSourceClock.sleep(for: VegaLiteChartLoader.settleDelay)
            guard !Task.isCancelled, self.block == next else { return }
            let settled = await VegaLiteChartLoader.loadTable(embed, access: access)
            guard case .success = settled, !Task.isCancelled, self.block == next else { return }
            self.show(settled)
        }
    }

    /// The fence's own rows, parsed as a file of its language would be.
    private static func inlineTable(_ code: String, language: String) -> Result<VegaLiteTable, VegaLiteFailure> {
        do throws(VegaLiteFailure) {
            let table = try VegaLiteTable.load(
                bytes: Data(code.utf8), path: "table.\(language)", format: VegaLiteSpec.DataFormat(type: language),
                parse: [:], deadline: VegaLiteDeadline()
            )
            return .success(table)
        } catch {
            return .failure(error)
        }
    }

    private func reset() {
        loadTask?.cancel()
        loadTask = nil
        block = nil
        access = nil
        revalidatesAfterLoad = false
        sourceRefresh.cancel()
        rows = nil
        shownTable = nil
        removeBody()
    }

    private func removeBody() {
        gridWidth?.isActive = false
        gridWidth = nil
        gridView?.removeFromSuperview()
        gridView = nil
        statsView?.removeFromSuperview()
        statsView = nil
        gridHolder.removeFromSuperview()
        allRowsButton?.removeFromSuperview()
        allRowsButton = nil
        cardView?.removeFromSuperview()
        cardView = nil
        statusLabel.removeFromSuperview()
        bodyHeight = nil
    }

    private func showStatus(_ text: String) {
        guard let palette else { return }
        removeBody()
        statusLabel.text = text
        statusLabel.textColor = palette.ui.comment
        statusLabel.backgroundColor = palette.ui.bgHighlight
        statusLabel.layer.cornerRadius = 8
        statusLabel.clipsToBounds = true
        stack.addArrangedSubview(statusLabel)
        setBodyHeight(Self.loadingHeight, for: statusLabel)
    }

    private func show(_ result: Result<VegaLiteTable, VegaLiteFailure>) {
        guard let palette, let block else { return }
        removeBody()
        switch result {
        case .failure(let failure):
            rows = nil
            shownTable = nil
            let code = switch block.data {
            case .fence(_, let code), .statsFence(_, let code): code
            case .file: ""
            }
            let card = VegaLiteFallbackCardView(
                fallback: VegaLiteFallback(title: block.fileName, failure: failure, source: code),
                subject: .table, language: block.data.kind.rawValue, palette: palette
            )
            stack.addArrangedSubview(card)
            cardView = card
            invalidateHost()
        case .success(let table) where block.data.drawsStats:
            shownTable = table
            rows = nil
            let stats = LiveDocumentStatsView()
            stats.apply(LiveDocumentStats(table: table), palette: palette)
            stack.addArrangedSubview(stats)
            statsView = stats
            setBodyHeight(stats.height(atWidth: statsWidth), for: stats)
        case .success(let table):
            shownTable = table
            let shown = table.count > Self.maxRows ? VegaLiteTable(fields: table.fields, rows: Array(table.rows.prefix(Self.maxRows))) : table
            let plan = DelimitedTableViewerPlan(
                kind: block.data.kind == .tsv ? .tsv : .csv, source: "", table: Self.grid(shown, totalRows: table.count)
            )
            let grid = DelimitedTableRenderView(plan: plan, palette: palette)
            grid.sitsInScrollingPage = true
            grid.layer.cornerRadius = 8
            grid.clipsToBounds = true
            rows = VegaLiteLinkedRows(table: shown)
            grid.onActivateRow = { [weak self] row in self?.activate(row: row) }
            // A sorted header widens its column: the card follows it.
            grid.onSortChange = { [weak self] in self?.invalidateHost() }
            grid.translatesAutoresizingMaskIntoConstraints = false
            gridHolder.addSubview(grid)
            let width = grid.widthAnchor.constraint(equalToConstant: Self.cardWidth(content: grid.contentWidth, available: bounds.width))
            gridWidth = width
            NSLayoutConstraint.activate([
                grid.topAnchor.constraint(equalTo: gridHolder.topAnchor),
                grid.leadingAnchor.constraint(equalTo: gridHolder.leadingAnchor),
                grid.bottomAnchor.constraint(equalTo: gridHolder.bottomAnchor),
                width,
            ])
            stack.addArrangedSubview(gridHolder)
            gridView = grid
            let fitted = grid.systemLayoutSizeFitting(
                CGSize(width: max(width.constant, 1), height: 0),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
            ).height
            setBodyHeight(min(fitted, Self.maxGridHeight), for: grid)
            if fitted > Self.maxGridHeight + 0.5 { addAllRowsButton(rowCount: table.count, grid: grid, palette: palette) }
            showLinks(reveal: false)
        }
    }

    /// "All N rows" under a grid that shows only its first rows: the table
    /// full screen, where it scrolls both ways.
    private func addAllRowsButton(rowCount: Int, grid: DelimitedTableRenderView, palette: ThemePalette) {
        var configuration = UIButton.Configuration.plain()
        configuration.title = String(localized: "All \(rowCount) rows")
        configuration.image = UIImage(systemName: "arrow.up.left.and.arrow.down.right")
        configuration.imagePadding = 6
        configuration.buttonSize = .small
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)
        let name = block?.fileName ?? "table.\(block?.data.kind.rawValue ?? "csv")"
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self, weak grid] _ in
            // TSV, so a comma inside a cell stays one cell.
            let tsv = (name as NSString).deletingPathExtension + ".tsv"
            guard let self, let grid,
                  let document = DocumentFamily(text: grid.copyText(.tsv), filePath: tsv, format: ContentFormat(path: tsv))
            else { return }
            ToolTimelineRowPresentationHelpers.presentFullScreenContent(.document(document), from: self)
        })
        button.tintColor = palette.ui.syntaxKeyword
        button.contentHorizontalAlignment = .leading
        button.accessibilityIdentifier = "dataTable.allRows"
        stack.addArrangedSubview(button)
        allRowsButton = button
    }

    /// The rows as the grid shows them: every cell as text, under the grid's
    /// column and cell caps.
    private static func grid(_ table: VegaLiteTable, totalRows: Int) -> DelimitedTable {
        let limits = DelimitedTable.Limits.display
        let columns = min(table.fields.count, limits.maxColumns)
        var clipped = false
        func clip(_ text: String) -> String {
            guard text.count > limits.maxCellCharacters else { return text }
            clipped = true
            return String(text.prefix(limits.maxCellCharacters))
        }
        let headers = table.fields.prefix(columns).map(clip)
        let rows = alignedDecimals(table.rows.map { row in (0 ..< columns).map { $0 < row.count ? clip(row[$0].isNull ? "" : row[$0].string) : "" } })
        return DelimitedTable(
            headers: headers, rows: rows, columnCount: columns,
            totalRowCount: totalRows + 1, totalColumnCount: table.fields.count,
            truncatedRows: totalRows > table.count, truncatedColumns: table.fields.count > columns, truncatedCells: clipped
        )
    }

    /// Each column whose cells are all plain decimal numbers, written with the
    /// same number of decimals (the column's most, up to four), so a column of
    /// right-aligned numbers lines up on its point. Other columns, and empty
    /// cells, stay as written.
    static func alignedDecimals(_ rows: [[String]]) -> [[String]] {
        guard let width = rows.first?.count, width > 0 else { return rows }
        var rows = rows
        for column in 0 ..< width {
            var decimals = 0
            var numeric = false
            for row in rows where column < row.count && !row[column].isEmpty {
                guard let places = decimalPlaces(row[column]) else { numeric = false; break }
                numeric = true
                decimals = max(decimals, places)
            }
            decimals = min(decimals, 4)
            guard numeric, decimals > 0 else { continue }
            for index in rows.indices where column < rows[index].count && !rows[index][column].isEmpty {
                let cell = rows[index][column]
                guard let places = decimalPlaces(cell), places != decimals else { continue }
                if places < decimals {
                    rows[index][column] = cell + (places == 0 ? "." : "") + String(repeating: "0", count: decimals - places)
                } else if let value = Double(cell) {
                    rows[index][column] = String(format: "%.\(decimals)f", value)
                }
            }
        }
        return rows
    }

    /// The digits after the point of a plain decimal (`-12`, `3.50`), or nil for anything else.
    private static func decimalPlaces(_ text: String) -> Int? {
        var digits = 0, places = 0, sawPoint = false
        for (offset, byte) in text.utf8.enumerated() {
            switch byte {
            case UInt8(ascii: "-") where offset == 0: continue
            case UInt8(ascii: ".") where !sawPoint: sawPoint = true
            case UInt8(ascii: "0") ... UInt8(ascii: "9"):
                digits += 1
                if sawPoint { places += 1 }
            default: return nil
            }
        }
        return digits > 0 && (!sawPoint || places > 0) ? places : nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateGridWidth()
        // Stats wrap to the width: their height follows it.
        if let statsView, let bodyHeight, bounds.width > 0 {
            let height = statsView.height(atWidth: bounds.width)
            if abs(bodyHeight.constant - height) > 0.5 {
                bodyHeight.constant = height
                invalidateHost()
            }
        }
    }

    /// The width stats are first measured at, before the block has bounds of its own.
    private var statsWidth: CGFloat {
        if bounds.width > 0 { return bounds.width }
        return superview?.bounds.width ?? 320
    }

    /// The grid's columns are measured once (`DelimitedTableRenderView`), so the
    /// card's width follows the width the block is given.
    private func updateGridWidth() {
        guard let grid = gridView, let gridWidth else { return }
        let width = Self.cardWidth(content: grid.contentWidth, available: bounds.width)
        guard abs(gridWidth.constant - width) > 0.5 else { return }
        gridWidth.constant = width
    }

    /// The card hugs its columns while they fit the space available, and fills
    /// it (scrolling sideways) when they do not. Widths are not known before the
    /// block is laid out, so neither side is known yet: keep the content's.
    static func cardWidth(content: CGFloat, available: CGFloat) -> CGFloat {
        guard available > 0 else { return max(0, content) }
        guard content > 0 else { return available }
        return min(content, available)
    }

    private func setBodyHeight(_ height: CGFloat, for view: UIView) {
        let constraint = view.heightAnchor.constraint(equalToConstant: height)
        // Below required: a reader parks the block at a fixed frame.
        constraint.priority = .required - 1
        constraint.isActive = true
        bodyHeight = constraint
        invalidateHost()
    }

    private func invalidateHost() {
        invalidateIntrinsicContentSize()
        superview?.setNeedsLayout()
        ToolTimelineRowPresentationHelpers.forceInvalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    // MARK: Links

    func linkChanged(_ change: VegaLiteSelectionStore.Change) {
        showLinks(reveal: true)
    }

    /// Marks the scrub's row and the highlight's rows; `reveal` scrolls the
    /// first into view.
    private func showLinks(reveal: Bool) {
        guard let grid = gridView, let rows else { return }
        var marked = Set<Int>()
        if let scrub = store?.scrub, scrub.source != ObjectIdentifier(self), let row = rows.scrubRow(scrub.fields) {
            marked.insert(row)
        }
        if let highlight = store?.highlight { marked.formUnion(rows.rows(matching: highlight.fields) ?? []) }
        guard marked != grid.highlightedRows else { return }
        grid.setHighlightedRows(marked)
        if reveal, let first = marked.min() { grid.reveal(row: first) }
    }

    /// A row's tap or activation: shares the row's categories, or clears
    /// them when they are already shared.
    private func activate(row: Int) {
        guard let rows, let block, let store else { return }
        let shared = rows.share(row: row, columns: VegaLiteLinking.tapColumns(rows.table.fields, categories: block.categories))
        guard !shared.isEmpty else { return }
        AppHaptics.selectionChanged()
        store.toggleHighlight(shared, from: self)
    }
}
