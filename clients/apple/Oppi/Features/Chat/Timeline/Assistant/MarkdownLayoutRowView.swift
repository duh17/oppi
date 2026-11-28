import UIKit

/// A `::: {layout-ncol=N}` div of a message or note (`FlatSegment.Layout`):
/// its cells in N equal columns, filled row by row, each cell's blocks drawn
/// by a segment applier of its own, so a chart, table or map in a cell is the
/// same block it is anywhere else and links with the document the same way.
///
/// When a column would be narrower than `minimumColumnWidth` (an iPhone, a
/// narrow pane) the cells stack in one column instead, at the document's
/// width. The arrangement follows the width the row is fitted or laid out at,
/// and keeps every cell's views when it changes.
@MainActor
final class MarkdownLayoutRowView: UIView {
    /// The narrowest a column may be before the cells stack: about a phone's
    /// half, where a chart's axes and a table's columns stop reading.
    static let minimumColumnWidth: CGFloat = 280
    static let columnSpacing: CGFloat = 12

    private struct Cell {
        let stack: UIStackView
        let applier: AssistantMarkdownSegmentApplier
    }

    private let rows: UIStackView = {
        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }()

    /// The document segment this row draws: a document may hold more than one
    /// layout, so the row's and its cells' identifiers are scoped to it.
    private let segmentIndex: Int
    private let makeApplier: (UIStackView) -> AssistantMarkdownSegmentApplier
    private var cells: [Cell] = []
    private var columns = 1
    /// Columns the cells sit in now: `columns`, or 1 when they stack; 0 before
    /// the first arrangement.
    private(set) var arrangedColumns = 0
    private var arrangedWidth: CGFloat = 0

    /// `makeApplier` builds a cell's applier over the stack it draws into,
    /// configured as the document's own.
    init(segmentIndex: Int, makeApplier: @escaping (UIStackView) -> AssistantMarkdownSegmentApplier) {
        self.segmentIndex = segmentIndex
        self.makeApplier = makeApplier
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        accessibilityIdentifier = Self.identifier(segmentIndex: segmentIndex)
        addSubview(rows)
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: topAnchor),
            rows.leadingAnchor.constraint(equalTo: leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: trailingAnchor),
            rows.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// One layout row of the document, by the segment that draws it.
    static func identifier(segmentIndex: Int) -> String {
        "markdown.layout.\(segmentIndex)"
    }

    /// One cell of the layout row at `segmentIndex`, by the cell it draws in it.
    static func cellIdentifier(segmentIndex: Int, cellIndex: Int) -> String {
        "markdown.layout.\(segmentIndex).cell.\(cellIndex)"
    }

    /// Applies the layout's cells at `width` (the width the row will be laid
    /// out at, when the host knows it). Each cell's applier diffs its own
    /// segments, so a block keeps its view while the row updates; the last
    /// cell holds the document's open fence while it streams.
    func apply(
        _ layout: FlatSegment.Layout,
        config: AssistantMarkdownContentView.Configuration,
        hasUnclosedCodeFence: Bool,
        width: CGFloat?
    ) {
        columns = max(1, layout.columns)
        rows.spacing = config.readerPreferences?.spacing.markdownStackSpacing ?? 8
        var cellsChanged = false
        while cells.count < layout.cells.count {
            let stack = UIStackView()
            stack.axis = .vertical
            stack.alignment = .fill
            stack.accessibilityIdentifier = Self.cellIdentifier(
                segmentIndex: segmentIndex,
                cellIndex: cells.count
            )
            cells.append(Cell(stack: stack, applier: makeApplier(stack)))
            cellsChanged = true
        }
        while cells.count > layout.cells.count, let cell = cells.popLast() {
            cell.applier.clear()
            cell.stack.removeFromSuperview()
            cellsChanged = true
        }
        for cell in cells { cell.stack.spacing = rows.spacing }
        arrange(forWidth: width ?? bounds.width, rebuilding: cellsChanged)
        for (index, cell) in layout.cells.enumerated() {
            cells[index].applier.apply(
                segments: cell.segments,
                config: config,
                sourceLineRanges: cell.sourceLineRanges,
                hasUnclosedCodeFence: hasUnclosedCodeFence && index == layout.cells.count - 1
            )
        }
    }

    /// The host is about to measure or lay out the row at `width`.
    func fit(toWidth width: CGFloat) {
        arrange(forWidth: width)
        let columnWidth = Self.columnWidth(columns, width: width)
        for cell in cells { cell.applier.fitBlocks(toWidth: columnWidth) }
    }

    /// The host learned the width it lays this row out at.
    func adoptHostLayoutWidth(_ width: CGFloat) {
        arrange(forWidth: width)
        let columnWidth = Self.columnWidth(columns, width: width)
        for cell in cells { cell.applier.adoptHostLayoutWidth(columnWidth) }
    }

    func setVideoPlaybackVisible(_ visible: Bool) {
        for cell in cells { cell.applier.setVideoPlaybackVisible(visible) }
    }

    func stopVideoPlayback() {
        for cell in cells { cell.applier.stopVideoPlayback() }
    }

    func revalidateFiles() {
        for cell in cells { cell.applier.revalidateFiles() }
    }

    /// Stops what the cells play before the row leaves the document.
    func prepareForRemoval() {
        for cell in cells { cell.applier.clear() }
    }

    override func layoutSubviews() {
        if abs(bounds.width - arrangedWidth) > 0.5, bounds.width > 0, arrange(forWidth: bounds.width) {
            // The cells moved between columns and one: the row's height changed.
            ToolTimelineRowPresentationHelpers.forceInvalidateEnclosingCollectionViewLayout(startingAt: self)
        }
        super.layoutSubviews()
    }

    /// The columns the cells sit in at `width`: all of them while each is at
    /// least `minimumColumnWidth`, else one.
    static func arrangedColumns(_ columns: Int, width: CGFloat) -> Int {
        guard columns > 1, width > 0 else { return 1 }
        let column = (width - CGFloat(columns - 1) * columnSpacing) / CGFloat(columns)
        return column >= minimumColumnWidth ? columns : 1
    }

    /// The width a cell's blocks draw at when a row of `columns` is `width` wide.
    static func columnWidth(_ columns: Int, width: CGFloat) -> CGFloat {
        let count = arrangedColumns(columns, width: width)
        return max(1, (width - CGFloat(count - 1) * columnSpacing) / CGFloat(count))
    }

    /// Puts the cells in rows for `width`; true when the arrangement changed.
    @discardableResult
    private func arrange(forWidth width: CGFloat, rebuilding: Bool = false) -> Bool {
        if width > 0 { arrangedWidth = width }
        let count = Self.arrangedColumns(columns, width: width)
        let changed = count != arrangedColumns
        if changed || rebuilding {
            for row in rows.arrangedSubviews {
                rows.removeArrangedSubview(row)
                row.removeFromSuperview()
            }
            for start in stride(from: 0, to: cells.count, by: count) {
                let row = UIStackView()
                row.axis = .horizontal
                row.alignment = .top
                row.distribution = .fillEqually
                row.spacing = Self.columnSpacing
                let members = cells[start ..< min(start + count, cells.count)]
                for cell in members { row.addArrangedSubview(cell.stack) }
                // A short last row keeps the other rows' column width.
                for _ in members.count ..< count { row.addArrangedSubview(UIView()) }
                rows.addArrangedSubview(row)
            }
            arrangedColumns = count
        }
        if width > 0 {
            let columnWidth = Self.columnWidth(columns, width: width)
            for cell in cells { cell.applier.preparationWidth = columnWidth }
        }
        return changed
    }
}
