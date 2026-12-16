import UIKit

/// Soft horizontal shadow cast to the right of the frozen first column while scrolled.
final class FrozenColumnShadowView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        guard let gradient = layer as? CAGradientLayer else { return }
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        gradient.colors = [
            UIColor.black.withAlphaComponent(0.28).cgColor,
            UIColor.black.withAlphaComponent(0.0).cgColor,
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// The grid's scroll view. Inside a vertically scrolling page it never takes a
/// vertical swipe, which moves the page instead: Apple's guidance is not to
/// nest scroll views of one direction, and a swipe down a note that lands on a
/// table must not get stuck in it. It still scrolls sideways, and its owner can
/// still scroll it to a row (`reveal(row:)`).
final class DelimitedTableGridCollectionView: UICollectionView {
    var sitsInScrollingPage = false

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard sitsInScrollingPage, gestureRecognizer === panGestureRecognizer else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        let velocity = panGestureRecognizer.velocity(in: self)
        return abs(velocity.x) > abs(velocity.y) && super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01, self.point(inside: point, with: event) else {
            return nil
        }
        // Core Animation composites by layer.zPosition, but UIKit's default hitTest
        // follows subview order. Check visible cells in descending zPosition so the
        // frozen corner (3), pinned header (2), and frozen first column (1) always
        // intercept touches over cells sliding behind them.
        let orderedCells = visibleCells.sorted { lhs, rhs in
            lhs.layer.zPosition > rhs.layer.zPosition
        }
        for cell in orderedCells where !cell.isHidden && cell.isUserInteractionEnabled && cell.alpha > 0.01 {
            let local = convert(point, to: cell)
            if let hit = cell.hitTest(local, with: event) {
                return hit
            }
        }
        return super.hitTest(point, with: event)
    }
}

final class DelimitedTableCell: UICollectionViewCell {
    static let reuseID = "delimited-table-cell"
    private let label = UILabel()
    private let divider = UIView()
    private let trailingDivider = UIView()
    /// The header's rule: a hairline, not a point, so it reads as a line and not
    /// as a band under the header.
    private var dividerHeight: NSLayoutConstraint?
    private var trailingDividerWidth: NSLayoutConstraint?
    /// The grid row this cell shows; 0 is the header.
    private(set) var row = 0
    /// The table's own body row it shows, which a sort may have drawn elsewhere.
    private(set) var dataRow: Int?
    /// A row's or a header's owner action, for accessibility activation.
    var onActivate: (() -> Bool)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.adjustsFontForContentSizeCategory = true
        label.lineBreakMode = .byTruncatingTail
        label.numberOfLines = 1
        divider.translatesAutoresizingMaskIntoConstraints = false
        trailingDivider.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(label)
        contentView.addSubview(divider)
        contentView.addSubview(trailingDivider)
        let hairline = divider.heightAnchor.constraint(equalToConstant: 1)
        dividerHeight = hairline
        let trailingHairline = trailingDivider.widthAnchor.constraint(equalToConstant: 1)
        trailingDividerWidth = trailingHairline
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            divider.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            hairline,
            trailingDivider.topAnchor.constraint(equalTo: contentView.topAnchor),
            trailingDivider.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            trailingDivider.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            trailingHairline,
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
        font: UIFont,
        isFrozenColumn: Bool = false,
        findMatches: [NSRange] = [],
        currentFindMatch: NSRange? = nil
    ) {
        self.row = row
        self.dataRow = dataRow
        let isHeader = row == 0
        // Opaque base so scrolled cells passing behind a frozen column or header
        // never bleed through translucent row bands.
        backgroundColor = palette.ui.bgDark
        label.font = font
        label.textAlignment = alignment == .trailing ? .right : .natural
        let ink = isHeader ? palette.ui.cyan : palette.ui.fg
        label.textColor = ink
        // Find's matches, marked as a text view marks them. The current
        // one's cell is outlined too, since a long cell can clip its words.
        let length = (text as NSString).length
        let marks = findMatches.filter { NSMaxRange($0) <= length }
        if marks.isEmpty {
            label.text = text
        } else {
            let marked = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink])
            for range in marks {
                marked.addAttributes(FindMatchStyle.attributes(current: range == currentFindMatch), range: range)
            }
            label.attributedText = marked
        }
        if currentFindMatch != nil {
            contentView.layer.borderColor = UIColor.systemYellow.cgColor
            contentView.layer.borderWidth = 2
        } else {
            contentView.layer.borderWidth = 0
        }
        setHighlighted(false, palette: palette)
        let hairline = 1 / max(traitCollection.displayScale, 1)
        divider.isHidden = !isHeader
        divider.backgroundColor = palette.ui.comment.withAlphaComponent(0.25)
        dividerHeight?.constant = hairline
        trailingDivider.isHidden = !isFrozenColumn
        trailingDivider.backgroundColor = palette.ui.comment.withAlphaComponent(0.32)
        trailingDividerWidth?.constant = hairline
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

    override func prepareForReuse() {
        super.prepareForReuse()
        row = 0
        dataRow = nil
        onActivate = nil
        accessibilityIdentifier = nil
        accessibilityLabel = nil
        accessibilityValue = nil
        accessibilityTraits = .none
        layer.zPosition = 0
        contentView.layer.borderWidth = 0
        divider.isHidden = true
        trailingDivider.isHidden = true
    }

    override func apply(_ layoutAttributes: UICollectionViewLayoutAttributes) {
        super.apply(layoutAttributes)
        layer.zPosition = CGFloat(layoutAttributes.zIndex)
    }

    override func accessibilityActivate() -> Bool {
        onActivate?() ?? super.accessibilityActivate()
    }
}

/// Row-major grid: item `row * columns + column`, row 0 the header. Attributes are
/// computed for the visible rows and columns only, so scrolling a 20,000-row table
/// costs only the cells on screen. The header row stays pinned vertically, and when
/// `freezesFirstColumn` is enabled column 0 stays pinned horizontally.
final class DelimitedTableGridLayout: UICollectionViewLayout {
    var columnWidths: [CGFloat] = []
    var rowHeight: CGFloat = 30
    var headerHeight: CGFloat = 34
    var freezesFirstColumn = false

    private var xOffsets: [CGFloat] = []
    private var rowCount = 0
    private var cachedSize: CGSize = .zero

    override var collectionViewContentSize: CGSize { cachedSize }

    var pinnedColumnWidth: CGFloat {
        (freezesFirstColumn && columnWidths.count > 1) ? columnWidths[0] : 0
    }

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

    /// The pinned header follows vertical scroll; when `freezesFirstColumn` is
    /// enabled column 0 also follows horizontal scroll.
    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        guard let collectionView else { return false }
        if newBounds.origin.y != collectionView.bounds.origin.y
            || newBounds.size != collectionView.bounds.size {
            return true
        }
        return freezesFirstColumn && columnWidths.count > 1 && newBounds.origin.x != collectionView.bounds.origin.x
    }

    /// Top of the viewport below any bar, where the header row sits.
    private var pinnedHeaderY: CGFloat {
        guard let collectionView else { return 0 }
        return max(0, collectionView.contentOffset.y + collectionView.adjustedContentInset.top)
    }

    /// Leading edge of the viewport, where the frozen first column sits.
    private var pinnedColumnX: CGFloat {
        guard let collectionView else { return 0 }
        return max(0, collectionView.contentOffset.x + collectionView.adjustedContentInset.left)
    }

    /// Natural content-space frame before header/column pinning (for Find scrolling).
    func unpinnedFrameForItem(at indexPath: IndexPath) -> CGRect? {
        let columns = columnWidths.count
        guard columns > 0, indexPath.item >= 0, indexPath.item / columns < rowCount else { return nil }
        let row = indexPath.item / columns
        let column = indexPath.item % columns
        return CGRect(
            x: xOffsets[column],
            y: row == 0 ? 0 : headerHeight + CGFloat(row - 1) * rowHeight,
            width: columnWidths[column],
            height: row == 0 ? headerHeight : rowHeight
        )
    }

    private func attributes(row: Int, column: Int) -> UICollectionViewLayoutAttributes {
        let attribute = UICollectionViewLayoutAttributes(
            forCellWith: IndexPath(item: row * columnWidths.count + column, section: 0)
        )
        let isFrozen = freezesFirstColumn && column == 0 && columnWidths.count > 1
        let x = isFrozen ? pinnedColumnX : xOffsets[column]
        let y = row == 0 ? pinnedHeaderY : headerHeight + CGFloat(row - 1) * rowHeight
        let height = row == 0 ? headerHeight : rowHeight
        attribute.frame = CGRect(x: x, y: y, width: columnWidths[column], height: height)
        if row == 0 && isFrozen {
            attribute.zIndex = 3
        } else if row == 0 {
            attribute.zIndex = 2
        } else if isFrozen {
            attribute.zIndex = 1
        } else {
            attribute.zIndex = 0
        }
        return attribute
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !xOffsets.isEmpty, rowCount > 0 else { return [] }
        let freezing = freezesFirstColumn && columnWidths.count > 1
        let hiddenTrailingEdge = freezing ? max(rect.minX, pinnedColumnX + columnWidths[0]) : rect.minX
        var columns: [Int] = []
        if freezing {
            columns.append(0)
            for col in 1 ..< xOffsets.count {
                if xOffsets[col] < rect.maxX && xOffsets[col] + columnWidths[col] > hiddenTrailingEdge {
                    columns.append(col)
                }
            }
        } else {
            for col in 0 ..< xOffsets.count {
                if xOffsets[col] < rect.maxX && xOffsets[col] + columnWidths[col] > rect.minX {
                    columns.append(col)
                }
            }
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
