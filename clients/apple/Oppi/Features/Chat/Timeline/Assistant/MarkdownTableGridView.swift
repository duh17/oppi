import UIKit

/// Draws a `MarkdownTableGridLayout` with Core Graphics and `NSAttributedString`
/// drawing. Immutable inputs are swapped under a lock, so a tiled layer can draw
/// from a background thread while the main thread appends rows.
final class MarkdownTableGridRenderer: NSObject, CALayerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var layout: MarkdownTableGridLayout?

    func update(layout: MarkdownTableGridLayout?) {
        lock.lock()
        self.layout = layout
        lock.unlock()
    }

    /// The grid layer is never animated. A standalone layer cross-fades `contents`
    /// over 0.25s on every redisplay unless its delegate says otherwise.
    func action(for layer: CALayer, forKey event: String) -> (any CAAction)? {
        NSNull()
    }

    func draw(_ layer: CALayer, in ctx: CGContext) {
        lock.lock()
        let layout = layout
        lock.unlock()
        guard let layout else { return }

        let clip = ctx.boundingBoxOfClipPath
        let rows = layout.rows(intersecting: clip.minY, clip.maxY)
        guard !rows.isEmpty else { return }

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let inset = layout.style.gutters.inset
        for row in rows where !layout.style.isFlush {
            let color: UIColor? = if row == 0 {
                layout.style.headerBackground
            } else if (row - 1) % 2 == 1 {
                layout.style.zebraBackground
            } else {
                nil
            }
            guard let color else { continue }
            color.setFill()
            ctx.fill(CGRect(
                x: inset,
                y: layout.rowOrigins[row],
                width: layout.gridWidth,
                height: layout.rowHeights[row]
            ))
        }

        let separator = CGRect(
            x: inset,
            y: layout.separatorOrigin,
            width: layout.gridWidth,
            height: layout.separatorHeight
        )
        layout.style.separator.setFill()
        if separator.intersects(clip) {
            ctx.fill(separator)
        }
        // A flush grid's rows part as a list's do: a hairline along the foot of
        // every body row but the last.
        if layout.style.isFlush {
            for row in rows where row > 0 && row < layout.cells.count - 1 {
                ctx.fill(CGRect(
                    x: inset,
                    y: layout.rowOrigins[row] + layout.rowHeights[row] - layout.separatorHeight,
                    width: layout.gridWidth,
                    height: layout.separatorHeight
                ))
            }
        }

        let columns = layout.columns(intersecting: clip.minX, clip.maxX)
        for row in rows {
            for column in columns {
                let frame = layout.cellFrame(row: row, column: column)
                layout.drawnCells[row][column].draw(
                    with: CGRect(
                        x: frame.minX,
                        y: frame.minY + layout.style.cellVerticalInset,
                        width: frame.width,
                        height: frame.height - layout.style.cellVerticalInset
                    ),
                    options: MarkdownTableGridLayout.cellDrawingOptions,
                    context: nil
                )
            }
        }
    }
}

/// A tiled layer whose tiles appear without a fade.
private final class MarkdownTableTiledLayer: CATiledLayer {
    override class func fadeDuration() -> CFTimeInterval { 0 }
}

/// One accessibility element per cell, read with its column header.
private final class MarkdownTableAccessibilityCell: UIAccessibilityElement, UIAccessibilityContainerDataTableCell {
    let row: Int
    let column: Int
    var links: [(text: String, url: URL)] = []
    var onOpenLink: ((URL) -> Void)?
    /// A header's owner action, for an accessibility activation: the block sorts
    /// by its column.
    var onActivate: (() -> Void)?

    init(container: Any, row: Int, column: Int) {
        self.row = row
        self.column = column
        super.init(accessibilityContainer: container)
    }

    func accessibilityRowRange() -> NSRange { NSRange(location: row, length: 1) }
    func accessibilityColumnRange() -> NSRange { NSRange(location: column, length: 1) }

    override func accessibilityActivate() -> Bool {
        if let onActivate {
            onActivate()
            return true
        }
        guard links.count == 1, let onOpenLink else { return false }
        onOpenLink(links[0].url)
        return true
    }
}

/// The whole wrap grid as one view.
///
/// Cells are drawn, not mounted, so a grid costs one text-measure pass instead
/// of a text view per cell. Small grids draw into a plain layer; a grid whose
/// backing store would be large draws into a tiled layer that only renders what
/// is on screen.
///
/// Cells that take touches (links, review-comment selection) mount one
/// `UITextView` over the cell being touched, in `hitTest`, so native link taps,
/// link menus, selection handles, and the edit menu behave as they did when every
/// cell was a text view. The text view paints the cell's own background opaque
/// and covers the drawn cell, so the drawn layer is never invalidated for a
/// touch: a redisplay swaps `contents` (or blanks whole 512pt tiles) and the
/// cells around the touch would flicker. A flush grid has no color under its
/// cells, so its text view is clear and a mask hides the drawn cell under it.
final class MarkdownTableGridView: UIView {
    /// Backing store above this area (in points squared) is tiled: a plain layer
    /// of 400k pt² is about 14 MB at 3x.
    static let plainBackingAreaLimit: CGFloat = 400_000

    let renderer = MarkdownTableGridRenderer()
    private(set) var layout: MarkdownTableGridLayout?
    private var contentLayer: CALayer?
    private(set) var isTiled = false

    /// Mount a text view on touched cells. Off, the grid is a picture.
    var isInteractive = false {
        didSet {
            if !isInteractive { deactivateCell() }
        }
    }

    weak var cellTextViewDelegate: UITextViewDelegate?
    var linkTextColor: UIColor = .link
    /// Opens a link from a VoiceOver activation.
    var onOpenLink: ((URL, UIView) -> Void)?
    /// VoiceOver actions every cell offers after its links' (View Full Screen).
    var cellAccessibilityActions: [UIAccessibilityCustomAction] = [] {
        didSet { accessibilityCells = nil }
    }
    /// A tap on the header row: the block sorts by that column. Every header is a
    /// button for a finger and for VoiceOver alike, and the sorted one says so.
    var onHeaderTap: ((Int) -> Void)? {
        didSet {
            headerTap.isEnabled = onHeaderTap != nil
            accessibilityCells = nil
        }
    }
    /// The columns whose header sorts: a column sorting would mean nothing for
    /// has no button and no sort action, for a finger and for VoiceOver alike.
    var sortableColumns: Set<Int> = [] {
        didSet { accessibilityCells = nil }
    }
    /// The sort the header row was drawn with: which column's button is pressed
    /// and what it says.
    var sortState: TableSort? {
        didSet { accessibilityCells = nil }
    }
    /// The columns' names, which the header buttons read: the drawn header row
    /// carries the sort glyph.
    var headerTitles: [String] = [] {
        didSet { accessibilityCells = nil }
    }

    private(set) var activeCell: (row: Int, column: Int)?
    private(set) var activeTextView: BaselineSafeTextView?
    private var accessibilityCells: [MarkdownTableAccessibilityCell]?
    private lazy var headerTap = UITapGestureRecognizer(target: self, action: #selector(handleHeaderTap(_:)))

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true
        addGestureRecognizer(headerTap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Layout

    func setLayout(_ layout: MarkdownTableGridLayout) {
        deactivateCell()
        self.layout = layout
        accessibilityCells = nil
        renderer.update(layout: layout)
        let wantsTiles = layout.contentWidth * layout.contentHeight > Self.plainBackingAreaLimit
        if contentLayer == nil || wantsTiles != isTiled {
            installContentLayer(tiled: wantsTiles)
        }
        setNeedsLayout()
        contentLayer?.setNeedsDisplay()
    }

    /// Makes links of the paths found since the cells were drawn; none changes its size.
    func linkPaths(by look: (ResourceReference) -> PathLook) {
        guard var layout, layout.linkPaths(by: look) else { return }
        setLayout(layout)
    }

    /// Drops the grid and its backing store; the table switched to clip mode.
    func clear() {
        deactivateCell()
        layout = nil
        accessibilityCells = nil
        renderer.update(layout: nil)
        contentLayer?.removeFromSuperlayer()
        contentLayer = nil
        isTiled = false
    }

    private var displayScale: CGFloat { max(traitCollection.displayScale, 1) }

    private func installContentLayer(tiled: Bool) {
        contentLayer?.removeFromSuperlayer()
        let layer: CALayer
        if tiled {
            let tiledLayer = MarkdownTableTiledLayer()
            tiledLayer.levelsOfDetail = 1
            tiledLayer.levelsOfDetailBias = 0
            layer = tiledLayer
        } else {
            layer = CALayer()
        }
        layer.delegate = renderer
        layer.isOpaque = false
        layer.needsDisplayOnBoundsChange = false
        isTiled = tiled
        contentLayer = layer
        self.layer.addSublayer(layer)
        configureContentsScale()
    }

    private func configureContentsScale() {
        guard let contentLayer else { return }
        contentLayer.contentsScale = displayScale
        if let tiled = contentLayer as? CATiledLayer {
            let side = 512 * displayScale
            tiled.tileSize = CGSize(width: side, height: side)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let contentLayer else { return }
        if contentLayer.bounds.size != bounds.size {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentLayer.frame = bounds
            CATransaction.commit()
            if contentLayer.mask != nil { updateActiveCellMask() }
            // New area has no content yet.
            contentLayer.setNeedsDisplay()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            deactivateCell()
        } else if let contentLayer, contentLayer.contentsScale != displayScale {
            configureContentsScale()
            contentLayer.setNeedsDisplay()
        }
    }

    // MARK: Touched cells

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        // Only a finger on the screen mounts: UIKit also hit-tests with no event,
        // and a touch that lands on a scroll in progress stops it, it does not tap.
        guard hit === self,
              isInteractive,
              event?.type == .touches,
              !isInScrollInProgress,
              let layout,
              let cell = layout.cell(at: point),
              cell.row > 0
        else { return hit }
        activateCell(row: cell.row, column: cell.column)
        // The mounted text view now covers the point.
        return super.hitTest(point, with: event)
    }

    private var isInScrollInProgress: Bool {
        var view = superview
        while let current = view {
            if let scroll = current as? UIScrollView, scroll.isDragging || scroll.isDecelerating { return true }
            view = current.superview
        }
        return false
    }

    func activateCell(row: Int, column: Int) {
        if let activeCell, activeCell.row == row, activeCell.column == column { return }
        deactivateCell()
        guard let layout, row < layout.cells.count, column < layout.columnWidths.count else { return }
        let text = layout.cells[row][column]
        guard !text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let textView = BaselineSafeTextView()
        textView.isEditable = false
        textView.isScrollEnabled = false
        textView.isSelectable = true
        // Opaque, the color the grid shows under the cell, so it covers the drawn
        // text without the grid redrawing. A flush grid has no color of its own
        // under the cell: its text view is clear, and the drawn cell is masked out.
        textView.backgroundColor = layout.style.cellBackground(row: row)
        textView.textContainerInset = UIEdgeInsets(
            top: layout.style.cellVerticalInset,
            left: 0,
            bottom: layout.style.cellVerticalInset,
            right: 0
        )
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.widthTracksTextView = false
        textView.textContainer.size = CGSize(
            width: max(1, layout.columnWidths[column]),
            height: .greatestFiniteMagnitude
        )
        textView.delegate = cellTextViewDelegate
        // Underlines live on the link runs so file links can omit them.
        textView.linkTextAttributes = [.foregroundColor: linkTextColor]
        textView.attributedText = text
        textView.frame = layout.cellFrame(row: row, column: column)
        addSubview(textView)
        // The touch that mounted the text view is its first. A text view finds
        // the link under a touch in laid-out text; one laid out on the next
        // pass lets the first tap on a link fall through.
        textView.layoutIfNeeded()

        activeCell = (row, column)
        activeTextView = textView
        updateActiveCellMask()
    }

    func deactivateCell() {
        guard let textView = activeTextView else { return }
        textView.removeFromSuperview()
        activeTextView = nil
        activeCell = nil
        updateActiveCellMask()
    }

    /// On a flush grid, hides the drawn text under the mounted (clear) text view so
    /// it is not painted twice. A mask, not a redisplay, for the flicker a redisplay
    /// would cause. The row's hairline at its foot stays drawn.
    private func updateActiveCellMask() {
        guard let contentLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let layout, let activeCell, layout.style.isFlush else {
            contentLayer.mask = nil
            return
        }
        var hole = layout.cellFrame(row: activeCell.row, column: activeCell.column)
        hole.size.height -= layout.separatorHeight
        let path = CGMutablePath()
        path.addRect(contentLayer.bounds)
        path.addRect(hole)
        let mask = contentLayer.mask as? CAShapeLayer ?? CAShapeLayer()
        mask.frame = contentLayer.bounds
        mask.fillRule = .evenOdd
        mask.path = path
        contentLayer.mask = mask
    }

    // MARK: Header taps

    /// The column a point on the header row names; nil above the header and in a
    /// body cell.
    func headerColumn(at point: CGPoint) -> Int? {
        guard let cell = layout?.cell(at: point), cell.row == 0 else { return nil }
        return cell.column
    }

    @objc private func handleHeaderTap(_ recognizer: UITapGestureRecognizer) {
        guard let column = headerColumn(at: recognizer.location(in: self)),
              sortableColumns.contains(column)
        else { return }
        onHeaderTap?(column)
    }

    /// A tap that does not land on the header row is the cells' (a link, a
    /// selection): the grid takes it only there. Asked as the grid is any view
    /// a recognizer sits on (`GridCollectionView` overrides it too).
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === headerTap else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        return headerColumn(at: gestureRecognizer.location(in: self)).map(sortableColumns.contains) ?? false
    }

    // MARK: Accessibility

    override var isAccessibilityElement: Bool {
        get { false }
        set {}
    }

    override var accessibilityContainerType: UIAccessibilityContainerType {
        get { .dataTable }
        set {}
    }

    override var accessibilityElements: [Any]? {
        get { cellElements() }
        set {}
    }

    private func cellElements() -> [MarkdownTableAccessibilityCell] {
        if let accessibilityCells { return accessibilityCells }
        guard let layout else { return [] }
        var elements: [MarkdownTableAccessibilityCell] = []
        elements.reserveCapacity(layout.cells.count * layout.columnWidths.count)
        for row in layout.cells.indices {
            for column in layout.columnWidths.indices {
                let text = layout.cells[row][column]
                let element = MarkdownTableAccessibilityCell(container: self, row: row, column: column)
                element.accessibilityLabel = text.words(in: NSRange(location: 0, length: text.length))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                element.accessibilityFrameInContainerSpace = layout.cellFrame(row: row, column: column)
                var traits: UIAccessibilityTraits = row == 0 ? .header : .staticText
                if row == 0, onHeaderTap != nil, sortableColumns.contains(column) {
                    // A header sorts its column: a tap and an accessibility
                    // activation run the same owner action.
                    traits.insert(.button)
                    element.accessibilityLabel = column < headerTitles.count ? headerTitles[column] : element.accessibilityLabel
                    element.accessibilityIdentifier = "markdown.table.header.\(column)"
                    if let sortState, sortState.column == column {
                        element.accessibilityValue = sortState.stateDescription
                    }
                    element.onActivate = { [weak self] in self?.onHeaderTap?(column) }
                }
                var links: [(text: String, url: URL)] = []
                text.enumerateAttribute(
                    .link,
                    in: NSRange(location: 0, length: text.length)
                ) { value, range, _ in
                    guard let url = value as? URL else { return }
                    links.append(((text.string as NSString).substring(with: range), url))
                }
                if !links.isEmpty {
                    traits.insert(.link)
                    element.links = links
                    element.onOpenLink = { [weak self] url in
                        guard let self else { return }
                        onOpenLink?(url, self)
                    }
                    if links.count > 1 {
                        element.accessibilityCustomActions = links.map { link in
                            UIAccessibilityCustomAction(name: link.text) { [weak self] _ in
                                guard let self else { return false }
                                onOpenLink?(link.url, self)
                                return true
                            }
                        }
                    }
                }
                element.accessibilityCustomActions = (element.accessibilityCustomActions ?? []) + cellAccessibilityActions
                element.accessibilityTraits = traits
                elements.append(element)
            }
        }
        accessibilityCells = elements
        return elements
    }
}

extension MarkdownTableGridView: UIAccessibilityContainerDataTable {
    func accessibilityDataTableCellElement(
        forRow row: Int,
        column: Int
    ) -> UIAccessibilityContainerDataTableCell? {
        guard let layout, row >= 0, row < layout.cells.count,
              column >= 0, column < layout.columnWidths.count
        else { return nil }
        let elements = cellElements()
        return elements[row * layout.columnWidths.count + column]
    }

    func accessibilityRowCount() -> Int { layout?.cells.count ?? 0 }

    func accessibilityColumnCount() -> Int { layout?.columnWidths.count ?? 0 }

    func accessibilityHeaderElements(forColumn column: Int) -> [any UIAccessibilityContainerDataTableCell]? {
        guard let layout, column >= 0, column < layout.columnWidths.count else { return nil }
        return [cellElements()[column]]
    }

    /// A body row reads with its first cell, which in Markdown tables names the
    /// row ("273 KB session"), so moving down a column says which row a value is in.
    func accessibilityHeaderElements(forRow row: Int) -> [any UIAccessibilityContainerDataTableCell]? {
        guard let layout, row > 0, row < layout.cells.count, layout.columnWidths.count > 1 else { return nil }
        return [cellElements()[row * layout.columnWidths.count]]
    }
}
