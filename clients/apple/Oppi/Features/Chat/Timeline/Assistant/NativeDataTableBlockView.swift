import UIKit

/// A ` ```csv ` or ` ```tsv ` block of the view grammar, in chat and the reader:
/// a table grid (`DelimitedTableRenderView`) whose rows come from the fence's
/// body, or with `src=FILE` from that file beside the document.
///
/// `src=` reads through the chart loader's shared, version-cached reads
/// (`VegaLiteChartLoader.loadTable`), so a table and the charts of the same
/// file read it once, and a file that cannot be shown gets a chart's card.
///
/// `select=PARAM` (or a comma-separated list) joins selections the
/// ` ```vega-lite ` blocks of the same document define (`VegaLiteLinks`,
/// `VegaLiteSelectionStore`): the rows they hold highlight (`VegaLiteLinkedRows`),
/// the grid scrolls the first of them into view, and a tap on a row, or its
/// accessibility activation, sets each param from that row's fields (the
/// highlighted row again clears them). A param no block defines leaves a
/// one-line note over the grid.
///
/// The grid shows at most `maxRows` rows and stands at most `maxGridHeight`
/// tall, scrolling inside; a highlight changes colours only, so the block never
/// changes size while a chart is scrubbed.
@MainActor
final class NativeDataTableBlockView: UIView, VegaLiteSelectionObserver {
    private let codeBlockView = NativeCodeBlockView()
    private let noteLabel: UILabel = {
        let label = UILabel()
        label.font = AppFont.systemSmall
        label.numberOfLines = 0
        label.accessibilityIdentifier = "dataTable.note"
        return label
    }()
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
    private var cardView: VegaLiteFallbackCardView?
    private var bodyHeight: NSLayoutConstraint?
    /// Selections when no enclosing document shares its own.
    private let ownSelections = VegaLiteSelectionStore()
    private var store: VegaLiteSelectionStore?

    private struct Block: Equatable {
        let code: String
        let fence: MarkdownFenceInfo
        let identity: MarkdownResourceAccess.Identity
        let sourceDirectory: String?
        let links: VegaLiteLinks
    }

    private var block: Block?
    private var palette: ThemePalette?
    private var loadTask: Task<Void, Never>?
    /// What the shown rows answer a selection with.
    private var rows: VegaLiteLinkedRows?
    private var shownTable: VegaLiteTable?

    /// The most rows a block shows (view grammar: a data file holds at most 5,000).
    static let maxRows = 5_000
    /// The tallest the grid stands inline; a longer table scrolls inside it.
    static let maxGridHeight: CGFloat = 320
    private static let loadingHeight: CGFloat = 96

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        codeBlockView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(codeBlockView)
        addSubview(stack)
        stack.addArrangedSubview(noteLabel)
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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        attach(to: enclosingVegaLiteSelections ?? ownSelections)
    }

    private func attach(to store: VegaLiteSelectionStore) {
        guard store !== self.store else { return }
        self.store?.removeObserver(self)
        self.store = store
        store.addObserver(self)
        showSelection(reveal: false)
    }

    /// The fence is still open: show its text as it streams.
    func applyAsCode(code: String, language: String, palette: ThemePalette, isOpen: Bool) {
        reset()
        stack.isHidden = true
        codeBlockView.isHidden = false
        codeBlockView.apply(language: language, code: code, palette: palette, isOpen: isOpen)
    }

    /// The fence is closed: show its table. `params` are the document's
    /// selection params (`VegaLiteChartLoader.linkedParams`).
    func applyAsTable(
        code: String,
        fence: MarkdownFenceInfo,
        source: VegaLiteChartLoader.Source,
        params: [String: VegaLiteLinkedParam],
        palette: ThemePalette
    ) {
        let links = VegaLiteLinks(select: fence["select"], params: params)
        let next = Block(
            code: code, fence: fence, identity: source.resourceAccess.identity,
            sourceDirectory: source.sourceDirectory, links: links
        )
        if next == block, self.palette?.uiCache === palette.uiCache, gridView != nil || cardView != nil || loadTask != nil { return }
        reset()
        block = next
        self.palette = palette
        codeBlockView.isHidden = true
        stack.isHidden = false
        noteLabel.textColor = palette.ui.comment
        noteLabel.text = links.note?.replacingOccurrences(of: "`", with: "")
        noteLabel.isHidden = links.note == nil
        let language = fence.language
        guard let url = fence["src"] else {
            show(Self.inlineTable(code, language: language))
            return
        }
        if let cached = VegaLiteChartLoader.cachedTable(url, language: language, source: source) {
            show(.success(cached))
        } else {
            showStatus(String(localized: "Loading table…"))
        }
        // A cached table is asked for again holding its version: an unchanged
        // file answers 304 and nothing redraws.
        loadTask = Task { [weak self] in
            let result = await VegaLiteChartLoader.loadTable(url, language: language, source: source)
            guard !Task.isCancelled, let self, self.block == next else { return }
            self.loadTask = nil
            if case .success(let table) = result, table == self.shownTable { return }
            if case .failure(.unavailable) = result, self.shownTable != nil { return }
            self.show(result)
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
        rows = nil
        shownTable = nil
        removeBody()
    }

    private func removeBody() {
        gridView?.removeFromSuperview()
        gridView = nil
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
            let name = block.fence["src"].map(VegaLiteTable.fileName)
            let card = VegaLiteFallbackCardView(
                fallback: VegaLiteFallback(title: name, failure: failure, source: block.fence["src"] == nil ? block.code : ""),
                subject: .table, language: block.fence.language, palette: palette
            )
            stack.addArrangedSubview(card)
            cardView = card
            invalidateHost()
        case .success(let table):
            shownTable = table
            let shown = table.count > Self.maxRows ? VegaLiteTable(fields: table.fields, rows: Array(table.rows.prefix(Self.maxRows))) : table
            let plan = DelimitedTableViewerPlan(
                kind: block.fence.language == "tsv" ? .tsv : .csv, source: "", table: Self.grid(shown, totalRows: table.count)
            )
            let grid = DelimitedTableRenderView(plan: plan, palette: palette)
            grid.layer.cornerRadius = 8
            grid.clipsToBounds = true
            if !block.links.joined.isEmpty {
                rows = VegaLiteLinkedRows(table: shown)
                grid.onActivateRow = { [weak self] row in self?.activate(row: row) }
            }
            stack.addArrangedSubview(grid)
            gridView = grid
            let fitted = grid.systemLayoutSizeFitting(
                CGSize(width: max(bounds.width, 1), height: 0),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
            ).height
            setBodyHeight(min(fitted, Self.maxGridHeight), for: grid)
            showSelection(reveal: false)
        }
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
        let rows = table.rows.map { row in (0 ..< columns).map { $0 < row.count ? clip(row[$0].isNull ? "" : row[$0].string) : "" } }
        return DelimitedTable(
            headers: headers, rows: rows, columnCount: columns,
            totalRowCount: totalRows + 1, totalColumnCount: table.fields.count,
            truncatedRows: totalRows > table.count, truncatedColumns: table.fields.count > columns, truncatedCells: clipped
        )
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

    // MARK: Selection

    func selectionsChanged(_ names: Set<String>) {
        guard let block, !names.isDisjoint(with: block.links.names) else { return }
        showSelection(reveal: true)
    }

    /// Highlights the rows the selection holds; `reveal` scrolls the first into view.
    private func showSelection(reveal: Bool) {
        guard let grid = gridView, let rows, let block, !block.links.joined.isEmpty else { return }
        let matched = Set(block.links.rows(rows, in: store?.selections ?? [:]).joined())
        grid.setHighlightedRows(matched)
        if reveal, let first = matched.min() { grid.reveal(row: first) }
    }

    /// A row's tap or activation: sets the params from the row's fields, or
    /// clears them when the row is already highlighted.
    private func activate(row: Int) {
        guard let rows, let block, let store else { return }
        let changes = block.links.tap(row: row, of: rows, selected: gridView?.highlightedRows.contains(row) == true)
        guard !changes.isEmpty else { return }
        AppHaptics.selectionChanged()
        store.update(changes)
    }
}
