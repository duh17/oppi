import UIKit

/// Read-only CSV/TSV grid. Cells are clipped to the parser bounds; source bytes stay elsewhere.
///
/// The grid lays out only the cells in view and pins the header row while it
/// scrolls. A tap on a header sorts by that column (`sortColumn`) and draws the
/// sorted order over the table's own: a linked row stays highlighted where it
/// moved, and copy takes the order on screen. In the full-screen viewer a tap on
/// a body cell opens its whole text.
final class DelimitedTableRenderView: UIView, UICollectionViewDataSource, UICollectionViewDelegate, ReaderBody {
    private let plan: DelimitedTableViewerPlan
    private let themeID: ThemeID
    private let summaryLabel = UILabel()
    private let layout = DelimitedTableGridLayout()
    private let collectionView: GridCollectionView
    private let emptyLabel = UILabel()
    /// Covers the strip between the grid's top edge and its pinned header (the
    /// floating bars' inset), so rows scrolled past the header do not show above it.
    private let headerBackdrop = UIView()
    private var palette: ThemePalette
    private var textScale: CGFloat = 1
    /// Numeric columns read from their trailing edge, as in a Markdown table.
    private var alignments: [MarkdownTableColumnAlignment] = []

    /// A tap on a cell opens its full text. Set only where the grid owns taps:
    /// the full-screen viewer. Inline in a tool row, a tap opens that viewer.
    var allowsCellDetail = false

    /// Body rows (from 0) drawn highlighted: the rows another block shares (`VegaLiteLinking`).
    private(set) var highlightedRows: Set<Int> = []

    /// The column the grid is sorted by and which way, from a header tap; nil
    /// draws the table's own order. The rows themselves never move.
    private(set) var sort: TableSort?
    /// What each column reads as, and nil where a header sort would mean
    /// nothing. Read once, on the first header that asks: the rows do not change
    /// under a sort.
    private lazy var columnKinds: [TableValueKind?] = (0 ..< plan.table.columnCount).map { column in
        let context = TableValueContext()
        return TableSort.kind(
            of: plan.table.rows.map { column < $0.count ? $0[column] : "" },
            header: column < plan.table.headers.count ? plan.table.headers[column] : nil,
            context: context
        )
    }
    /// `rowOrder[position]` is the body row drawn at `position`.
    private var rowOrder: [Int]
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

    init(plan: DelimitedTableViewerPlan, palette: ThemePalette? = nil) {
        self.plan = plan
        self.themeID = ThemeRuntimeState.currentThemeID()
        self.palette = palette ?? ThemeRuntimeState.currentPalette()
        rowOrder = Array(0 ..< plan.table.rows.count)
        collectionView = GridCollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: .zero)
        configure()
        reloadMetrics()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// What the columns need: their measured widths, and room for the one-line
    /// caption or "Empty table" a card with no caption would wrap or clip. The
    /// card hugs it while the space it is given allows, else it fills that space
    /// and the grid scrolls sideways (`NativeDataTableBlockView.cardWidth`).
    var contentWidth: CGFloat {
        let columns = layout.columnWidths.reduce(0, +)
        let caption = plan.truncationSummary != nil ? summaryLabel : emptyLabel
        guard !caption.isHidden else { return columns }
        return max(columns, ceil(caption.intrinsicContentSize.width) + 24)
    }

    /// The displayed table as copied text.
    func copyText(_ format: TableCopyFormat) -> String { drawnTable.copyText(format) }

    /// The table as the reader sees it: every row, in the drawn order, so a
    /// sorted grid copies and opens sorted.
    private var drawnTable: DelimitedTable {
        guard sort != nil else { return plan.table }
        return plan.table.reordered(rowOrder)
    }

    /// Sorts by `column`'s header: largest or newest first for every kind but
    /// words, then the other way, then the table's own order. The whole table
    /// sorts, not the rows on screen: a capped grid shows the first rows of the
    /// sorted set. A column sorting would mean nothing for stays as it is.
    @discardableResult
    func sortColumn(_ column: Int) -> Bool {
        let rows = plan.table.rows
        guard column >= 0, column < plan.table.columnCount, column < columnKinds.count,
              let kind = columnKinds[column]
        else { return false }
        sort = TableSort.afterTap(sort, column: column, kind: kind)
        rowOrder = sort?.order(rowCount: rows.count) { row in
            column < rows[row].count ? rows[row][column] : ""
        } ?? Array(0 ..< rows.count)
        // The sorted header shows its glyph past its name, which the column's
        // width has to hold.
        reloadMetrics()
        collectionView.reloadData()
        onSortChange?()
        return true
    }

    /// Copy as TSV or Markdown, for the viewer's Copy button. `didCopy` gets the
    /// text; the viewer puts it on the pasteboard and flashes its confirmation.
    func makeCopyMenu(didCopy: @escaping (String) -> Void) -> UIMenu? {
        // The parser may have dropped rows, columns, or characters: say so.
        let table = plan.table
        let partial = table.truncatedRows || table.truncatedColumns || table.truncatedCells
        let subtitle = partial ? String(localized: "Only the part shown") : nil
        return UIMenu(children: TableCopyFormat.allCases.map { format in
            UIAction(title: format.menuTitle, subtitle: subtitle, image: UIImage(systemName: format.menuSymbol)) { [weak self] _ in
                guard let self else { return }
                didCopy(copyText(format))
            }
        })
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
        guard let position = rowOrder.firstIndex(of: row) else { return }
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

    func displays(_ other: DelimitedTableViewerPlan) -> Bool {
        plan == other && themeID == ThemeRuntimeState.currentThemeID()
    }

    func applyReaderPreferences(_ preferences: FullScreenReaderPreferences) {
        let nextScale = CGFloat(preferences.textScale)
        guard abs(nextScale - textScale) > 0.001 else { return }
        textScale = nextScale
        reloadMetrics()
        collectionView.reloadData()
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
        if plan.truncationSummary != nil {
            let summaryWidth = max(1, width - 24)
            height += 8
            height += ceil(summaryLabel.sizeThatFits(
                CGSize(width: summaryWidth, height: .greatestFiniteMagnitude)
            ).height)
            height += 4
        }
        if plan.table.displayedRowCount == 0 {
            height += 48
        } else {
            height += layout.headerHeight + CGFloat(plan.table.displayedRowCount - 1) * layout.rowHeight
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
        collectionView.accessibilityIdentifier = "delimited-table.grid"
        collectionView.translatesAutoresizingMaskIntoConstraints = false

        summaryLabel.font = .preferredFont(forTextStyle: .caption1)
        summaryLabel.textColor = palette.ui.comment
        summaryLabel.numberOfLines = 0
        summaryLabel.text = plan.truncationSummary
        summaryLabel.isHidden = plan.truncationSummary == nil
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = .preferredFont(forTextStyle: .caption1)
        emptyLabel.textColor = palette.ui.comment
        emptyLabel.text = "Empty table"
        emptyLabel.isHidden = plan.table.displayedRowCount > 0
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        headerBackdrop.backgroundColor = palette.ui.bgDark
        headerBackdrop.isUserInteractionEnabled = false

        addSubview(summaryLabel)
        addSubview(collectionView)
        addSubview(headerBackdrop)
        addSubview(emptyLabel)

        let summaryVisible = plan.truncationSummary != nil
        let collectionTop = summaryVisible
            ? collectionView.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: 4)
            : collectionView.topAnchor.constraint(equalTo: topAnchor)

        NSLayoutConstraint.activate([
            summaryLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            summaryLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            summaryLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            collectionTop,
            collectionView.leadingAnchor.constraint(equalTo: leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: bottomAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: collectionView.topAnchor, constant: 16),
        ])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let grid = collectionView.frame
        headerBackdrop.frame = CGRect(
            x: grid.minX,
            y: grid.minY,
            width: grid.width,
            height: max(0, collectionView.adjustedContentInset.top)
        )
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    private func reloadMetrics() {
        if alignments.isEmpty {
            var detector = MarkdownTableColumnAlignment.Detector()
            detector.replaceRows(
                keeping: 0,
                with: plan.table.rows.map { $0.map { [.text($0)] } },
                columnCount: plan.table.columnCount
            )
            alignments = detector.alignments
        }
        let font = cellFont(isHeader: false)
        layout.columnWidths = measuredColumnWidths(font: font)
        layout.rowHeight = ceil(font.lineHeight + 14)
        layout.headerHeight = ceil(cellFont(isHeader: true).lineHeight + 16)
        layout.invalidateLayout()
    }

    /// Proportional, as the Markdown table reads, with tabular digits so numbers
    /// stack by place value.
    private func cellFont(isHeader: Bool) -> UIFont {
        let size = 15 * textScale
        let base = UIFont.monospacedDigitSystemFont(ofSize: size, weight: isHeader ? .semibold : .regular)
        return UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: base)
    }

    private func measuredColumnWidths(font: UIFont) -> [CGFloat] {
        let columns = plan.table.columnCount
        guard columns > 0 else { return [] }
        let minWidth: CGFloat = 72
        let maxWidth: CGFloat = 240
        var widths = Array(repeating: minWidth, count: columns)
        let sampleRows = [plan.table.headers] + Array(plan.table.rows.prefix(40))
        // The header draws semibold, wider than the cells: measure it so.
        let headerFont = cellFont(isHeader: true)
        for (rowIndex, row) in sampleRows.enumerated() {
            for (index, cell) in row.enumerated() where index < columns {
                let text = rowIndex == 0 ? cell + sortGlyph(column: index) : cell
                let width = (text as NSString).size(withAttributes: [.font: rowIndex == 0 ? headerFont : font]).width + 20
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
        /// The table's own body row the cell shows, which a sort may have moved.
        let dataRow: Int?
    }

    private func cellContent(at item: Int) -> CellContent {
        let columns = max(plan.table.columnCount, 1)
        let row = item / columns
        let column = item % columns
        let header = plan.table.headers.indices.contains(column) ? plan.table.headers[column] : ""
        if row == 0 {
            return CellContent(text: header + sortGlyph(column: column), isHeader: true, header: header, row: 0, dataRow: nil)
        }
        let dataRow = row - 1 < rowOrder.count ? rowOrder[row - 1] : row - 1
        let body = plan.table.rows[dataRow]
        let text = body.indices.contains(column) ? body[column] : ""
        return CellContent(text: text, isHeader: false, header: header, row: row, dataRow: dataRow)
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        plan.table.displayedRowCount * plan.table.columnCount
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
        let column = indexPath.item % max(plan.table.columnCount, 1)
        cell.apply(
            text: item.text,
            row: item.row,
            dataRow: item.dataRow,
            alignment: column < alignments.count ? alignments[column] : .leading,
            palette: palette,
            font: cellFont(isHeader: item.isHeader)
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
            cell.accessibilityTraits = allowsCellDetail ? .button : .staticText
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
        guard let onActivateRow, plan.table.rows.indices.contains(row) else { return false }
        onActivateRow(row)
        return true
    }

    /// The column's header, or "Column N" for a column without one.
    private func columnTitle(of item: CellContent, at indexPath: IndexPath) -> String {
        guard item.header.isEmpty else { return item.header }
        return String(localized: "Column \(indexPath.item % max(plan.table.columnCount, 1) + 1)")
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        let item = cellContent(at: indexPath.item)
        if item.isHeader {
            let column = indexPath.item % max(plan.table.columnCount, 1)
            return column < columnKinds.count && columnKinds[column] != nil
        }
        if onActivateRow != nil { return true }
        guard allowsCellDetail else { return false }
        return !item.text.isEmpty
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        let column = indexPath.item % max(plan.table.columnCount, 1)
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
        presenter.present(TableCellDetailViewController.makeNavigationController(
            title: columnTitle(of: item, at: indexPath),
            text: item.text,
            palette: palette
        ), animated: true)
    }
}

/// The grid's scroll view. Inside a vertically scrolling page it never takes a
/// vertical swipe, which moves the page instead: Apple's guidance is not to
/// nest scroll views of one direction, and a swipe down a note that lands on a
/// table must not get stuck in it. It still scrolls sideways, and its owner can
/// still scroll it to a row (`reveal(row:)`).
private final class GridCollectionView: UICollectionView {
    var sitsInScrollingPage = false

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard sitsInScrollingPage, gestureRecognizer === panGestureRecognizer else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        let velocity = panGestureRecognizer.velocity(in: self)
        return abs(velocity.x) > abs(velocity.y) && super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

private final class DelimitedTableCell: UICollectionViewCell {
    static let reuseID = "delimited-table-cell"
    private let label = UILabel()
    private let divider = UIView()
    /// The header's rule: a hairline, not a point, so it reads as a line and not
    /// as a band under the header.
    private var dividerHeight: NSLayoutConstraint?
    /// The grid row this cell shows; 0 is the header.
    private(set) var row = 0
    /// The table's own body row it shows, which a sort may have drawn elsewhere.
    private(set) var dataRow: Int?
    /// A row's or a header's owner action, for accessibility activation.
    var onActivate: (() -> Bool)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.numberOfLines = 1
        divider.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(label)
        contentView.addSubview(divider)
        let hairline = divider.heightAnchor.constraint(equalToConstant: 1)
        dividerHeight = hairline
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            divider.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            hairline,
        ])
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Drawn as the Markdown table's grid: a filled header in the header ink
    /// with a hairline under it, full-contrast cells, and every other row banded.
    func apply(
        text: String,
        row: Int,
        dataRow: Int?,
        alignment: MarkdownTableColumnAlignment,
        palette: ThemePalette,
        font: UIFont
    ) {
        self.row = row
        self.dataRow = dataRow
        let isHeader = row == 0
        label.text = text
        label.font = font
        label.textAlignment = alignment == .trailing ? .right : .natural
        label.textColor = isHeader ? palette.ui.cyan : palette.ui.fg
        setHighlighted(false, palette: palette)
        divider.isHidden = !isHeader
        divider.backgroundColor = palette.ui.comment.withAlphaComponent(0.25)
        dividerHeight?.constant = 1 / max(traitCollection.displayScale, 1)
    }

    /// A highlighted body row draws in the accent tint over its band.
    func setHighlighted(_ highlighted: Bool, palette: ThemePalette) {
        contentView.backgroundColor = if row == 0 {
            palette.ui.bgHighlight
        } else if highlighted {
            palette.ui.blue.withAlphaComponent(0.32)
        } else if row % 2 == 0 {
            palette.ui.bgHighlight.withAlphaComponent(0.45)
        } else {
            palette.ui.bgDark
        }
    }

    override func accessibilityActivate() -> Bool {
        onActivate?() ?? super.accessibilityActivate()
    }
}

/// Row-major grid: item `row * columns + column`, row 0 the header. Attributes are
/// computed for the visible rows and columns only, so scrolling a 500-row table
/// costs the cells on screen. The header row stays at the top of the viewport.
private final class DelimitedTableGridLayout: UICollectionViewLayout {
    var columnWidths: [CGFloat] = []
    var rowHeight: CGFloat = 30
    var headerHeight: CGFloat = 34

    private var xOffsets: [CGFloat] = []
    private var rowCount = 0
    private var cachedSize: CGSize = .zero

    override var collectionViewContentSize: CGSize { cachedSize }

    override func prepare() {
        guard let collectionView else { return }
        let columns = columnWidths.count
        let itemCount = collectionView.numberOfItems(inSection: 0)
        guard columns > 0, itemCount > 0 else {
            xOffsets = []
            rowCount = 0
            cachedSize = .zero
            return
        }
        var x: CGFloat = 0
        xOffsets = columnWidths.map { width in
            defer { x += width }
            return x
        }
        rowCount = itemCount / columns
        cachedSize = CGSize(
            width: x,
            height: headerHeight + CGFloat(max(0, rowCount - 1)) * rowHeight
        )
    }

    /// The pinned header follows the vertical scroll; nothing else depends on it.
    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        guard let collectionView else { return false }
        return newBounds.origin.y != collectionView.bounds.origin.y
            || newBounds.size != collectionView.bounds.size
    }

    /// Top of the viewport below any bar, where the header row sits.
    private var pinnedHeaderY: CGFloat {
        guard let collectionView else { return 0 }
        return max(0, collectionView.contentOffset.y + collectionView.adjustedContentInset.top)
    }

    private func attributes(row: Int, column: Int) -> UICollectionViewLayoutAttributes {
        let attribute = UICollectionViewLayoutAttributes(
            forCellWith: IndexPath(item: row * columnWidths.count + column, section: 0)
        )
        if row == 0 {
            attribute.frame = CGRect(x: xOffsets[column], y: pinnedHeaderY, width: columnWidths[column], height: headerHeight)
            attribute.zIndex = 1
        } else {
            attribute.frame = CGRect(
                x: xOffsets[column],
                y: headerHeight + CGFloat(row - 1) * rowHeight,
                width: columnWidths[column],
                height: rowHeight
            )
        }
        return attribute
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !xOffsets.isEmpty, rowCount > 0 else { return [] }
        let columns = (0 ..< xOffsets.count).filter {
            xOffsets[$0] < rect.maxX && xOffsets[$0] + columnWidths[$0] > rect.minX
        }
        guard !columns.isEmpty else { return [] }

        var result = columns.map { attributes(row: 0, column: $0) }
        if rowCount > 1, rect.maxY > headerHeight {
            let first = max(1, 1 + Int(floor((rect.minY - headerHeight) / rowHeight)))
            let last = min(rowCount - 1, 1 + Int(floor((rect.maxY - headerHeight) / rowHeight)))
            if first <= last {
                for row in first ... last {
                    for column in columns {
                        result.append(attributes(row: row, column: column))
                    }
                }
            }
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let columns = columnWidths.count
        guard columns > 0, indexPath.item >= 0, indexPath.item / columns < rowCount else { return nil }
        return attributes(row: indexPath.item / columns, column: indexPath.item % columns)
    }
}
