import UIKit

/// UIKit markdown table.
///
/// Default path keeps single-line columns in the body font with horizontal scroll
/// (pixel-aligned via tab stops). Grid mode is used when a column's natural
/// width exceeds the readable clamp, or when wrapping lets a too-wide table fit
/// the viewport (`MarkdownTableColumnLayout.plan`); a table that cannot fit
/// scrolls sideways. `TableChrome` adds the trailing fade with its column chip
/// and the bar under folded rows.
///
/// A tap on a header sorts by that column (`sortColumn`): the header shows which
/// column and which way, every row sorts, and a folded table draws the first of
/// the sorted set. The table's own order and text never change: copy, View Full
/// Screen, and the rows bar take the order on screen. A header is a button — a
/// grid cell element, or a transparent button over the header line when the text
/// view draws it — so a tap and a VoiceOver activation run the same sort.
final class NativeTableBlockView: UIView {
    private var reviewCommentSelectionRouter: ReviewCommentSelectionRouter?
    private var reviewCommentSourceContext: ReviewCommentSourceContext?
    private var resourceReferenceServerID: String?
    private var resourceReferenceWorkspaceID: String?
    private var resourceReferenceSessionID: String?

    /// Inner card that wraps the scroll view. Carries the background, border,
    /// and corner radius so it shrink-wraps to content width while the outer
    /// view (sized by SwiftUI) can be full-width and transparent.
    private let cardView: UIView = {
        let v = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.layer.cornerRadius = 8
        v.layer.borderWidth = 1
        v.clipsToBounds = true
        return v
    }()

    private let scrollView: HorizontalPanPassthroughScrollView = {
        let sv = HorizontalPanPassthroughScrollView()
        sv.showsHorizontalScrollIndicator = true
        sv.alwaysBounceVertical = false
        sv.bounces = false
        sv.isDirectionalLockEnabled = true
        sv.translatesAutoresizingMaskIntoConstraints = false
        return sv
    }()

    private let tableLabel: BaselineSafeTextView = {
        // TextKit 1: a streamed table appends rows to the text, and its layout
        // manager lays out only the appended glyphs. TextKit 2 lays out the whole
        // table again on every append.
        let tv = BaselineSafeTextView(usingTextLayoutManager: false)
        tv.isEditable = false
        // Scrolling on, but never scrolled: a text view that does not scroll has
        // an intrinsic size, and every fit of the chat row measures it, which
        // lays out the whole table each streaming tick. The table sizes the
        // label from `MarkdownTableClipText` instead.
        tv.isScrollEnabled = true
        tv.isScrollingOnlyForSizing = true
        tv.showsVerticalScrollIndicator = false
        tv.showsHorizontalScrollIndicator = false
        tv.scrollsToTop = false
        tv.bounces = false
        tv.isSelectable = false
        tv.textContainerInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        tv.textContainer.lineFragmentPadding = 0
        tv.backgroundColor = .clear
        tv.translatesAutoresizingMaskIntoConstraints = false
        tv.setContentCompressionResistancePriority(.required, for: .horizontal)
        return tv
    }()

    /// Multi-line grid used when any column clamps to `maxReadable`, drawn as
    /// one view. Lives inside `scrollView` so a wide grid can pan horizontally.
    private let gridView: MarkdownTableGridView = {
        let view = MarkdownTableGridView()
        view.isHidden = true
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    /// Explicit width constraint for the label, updated in `apply()` to the
    /// measured content width so UIScrollView knows the content is wider than
    /// the frame and enables horizontal scrolling.
    private var tableLabelWidthConstraint: NSLayoutConstraint?

    /// Clip-mode headers as buttons. The text view draws the header row and is
    /// one accessibility element, so a transparent button over each column's box
    /// is the header: a tap on it, and a VoiceOver activation, sort the table.
    /// A column sorting would mean nothing for has no button at all.
    private let clipHeaderBar = UIView()
    private var clipHeaderButtons: [UIButton] = []

    /// The hairline under the header row in clip mode, drawn along the header's
    /// bottom and scrolling sideways with the columns.
    private let clipDivider = UIView()

    /// What each column reads as, and nil where sorting it would mean nothing.
    /// Read again whenever the table's content changes.
    private var columnKinds: [TableValueKind?] = []

    /// Card width constraint — shrinks to content or expands to parent width,
    /// whichever is smaller.
    private var cardWidthConstraint: NSLayoutConstraint?

    /// Explicit grid width (sum of clamped columns + gaps + insets). This is the
    /// scroller content width; the grid is not pinned to the card trailing edge.
    private var gridViewWidthConstraint: NSLayoutConstraint?
    private var tableLabelContentConstraints: [NSLayoutConstraint] = []
    private var gridViewContentConstraints: [NSLayoutConstraint] = []

    /// The trailing fade and column chip over the scroller, and the rows bar under it.
    private lazy var chrome = TableChrome(
        card: cardView,
        scrollView: scrollView,
        open: { [weak self] in self?.openFullScreen() },
        copy: { [weak self] in self?.copyTable($0) }
    )

    /// Stored for long-press copy — rebuilt as markdown table text.
    private var currentHeaders: [[MarkdownInline]] = []
    /// `currentHeaders` as the table draws them: the sorted column's name carries
    /// its glyph. Copy and the viewer take the bare names.
    private var currentDrawnHeaders: [[MarkdownInline]] = []
    /// The rows drawn: `fullRows` in the sorted order, or its first `rowFoldLimit`
    /// rows when folded.
    private var currentRows: [[[MarkdownInline]]] = []
    /// Every row, drawn or not: what copy and the full-screen viewer take.
    private var fullRows: [[[MarkdownInline]]] = []
    /// The column the rows are drawn in, and which way; nil draws the table's own
    /// order. A header tap sets it (`sortColumn`), and a block given another
    /// table drops it.
    private(set) var sort: TableSort?
    static let chatFoldRowLimit = 20
    /// Rows past this many fold behind "Show N more rows"; nil never folds.
    var rowFoldLimit: Int?
    /// The width the owner expects to lay this table out at, used until the view
    /// has a width of its own, so it is not drawn for one width and then redrawn.
    var availableWidthHint: CGFloat?

    /// Where the table is drawn. In a message (chat, a document) it can fold and
    /// be cut, and the column chip and the rows bar open the viewer. The viewer is the
    /// table's whole page: every row, always the grid, its card centered, and a
    /// cell's text selectable with a long press.
    enum Surface { case message, viewer }
    var surface: Surface = .message {
        didSet { applySurface() }
    }
    /// Draws the rows straight on the surface under the table, as a grouped list's
    /// rows: no card, border or padding of its own, no header band or stripes, a
    /// hairline under every row, columns as wide as their values while that fits
    /// (`TablePlanning.isFlush`) and the last one out to the edge, and no fade or
    /// column chip while it scrolls. For a document on a plugin page's card.
    var isFlush = false {
        didSet { if isFlush != oldValue { applySurface() } }
    }
    /// The cells' size relative to the message body: the viewer's text size.
    var fontScale: CGFloat = 1
    /// The card the rows are drawn in: a caption lines up with it, a pinned
    /// header sits over it.
    var card: UIView { cardView }
    /// How far the rows are scrolled sideways.
    var horizontalOffset: CGFloat { scrollView.contentOffset.x }
    /// The grid's header row alone, as drawn, while the table is a grid.
    var headerRowLayout: MarkdownTableGridLayout? { isWrapMode ? gridView.layout?.headerOnly : nil }
    /// The grid was drawn again, or its rows scrolled sideways: the viewer's
    /// pinned header follows both.
    var onGridChange: (() -> Void)?
    var onHorizontalScroll: (() -> Void)?
    private lazy var cardLeading = cardView.leadingAnchor.constraint(equalTo: leadingAnchor)
    private lazy var cardCentered = cardView.centerXAnchor.constraint(equalTo: centerXAnchor)
    /// The column widths, the plan on screen, and the width it was made for.
    private var planning = TablePlanning()
    /// Right edge of each column in scroller content coordinates.
    private var columnTrailingEdges: [CGFloat] = []
    private var currentPalette: ThemePalette?
    /// Whether any cell contains a link (enables text view selectability for taps).
    private var hasLinks = false
    private var isWrapMode = false
    /// `systemLayoutSizeFitting` and `intrinsicContentSize` both measure the
    /// wrap grid. Re-entering that solve from a nested text-view layout pass
    /// overflows the main-thread stack on wide document-reader tables.
    private var isMeasuringLayout = false
    private var lastMeasuredHeight: CGFloat = 1
    /// Height of the rendered body, valid until the body changes. The chat row
    /// measures every table on each streaming tick; re-measuring a finished
    /// table there would make every tick cost O(all table cells).
    private var cachedTableHeight: CGFloat?

    private enum RenderedMode {
        case clip
        case wrap
    }

    /// Nil until the first render.
    private var renderedMode: RenderedMode?
    /// How the wrap grid was drawn. While the grid shows `currentRows`, a
    /// streamed table grows a row at a time: when the columns, header, style,
    /// and display scale hold, only rows past the unchanged prefix are built, so
    /// a tick costs O(new rows) instead of O(table).
    private var renderedWrapColumnWidths: [CGFloat] = []
    private var renderedWrapStyle: MarkdownTableGridStyle?
    /// The clip-mode text on screen, and the height of its laid-out text.
    private var clipText: MarkdownTableClipText?
    private var clipTextHeight: CGFloat = 0
    /// Measured widths of `currentHeaders` and of each row of `currentRows`,
    /// kept so a tick only measures rows that changed. Valid for the fonts they
    /// were measured in.
    private var measuredHeaderWidths: [CellWidth] = []
    private var measuredRowWidths: [[CellWidth]] = []
    private var measuredFonts: TableInlineText.Fonts?
    /// Which columns hold numbers, read as rows arrive, and the alignments drawn.
    private var alignmentDetector = MarkdownTableColumnAlignment.Detector()
    private var alignments: [MarkdownTableColumnAlignment] = []
    /// The source's delimiter-row alignments; they outrank detection.
    private var sourceAlignments: [MarkdownTableAlignment?] = []

    /// A long press on a table whose text is not selectable: View Full Screen and
    /// the copy actions. Every table can open full screen this way, not only one
    /// whose chip or bar offers it: a table that fits wears no control for it.
    private lazy var tableMenu = UIContextMenuInteraction(delegate: self)

    private(set) lazy var textLinkDelegate = TimelineTextLinkDelegate(
        classifyLink: { [weak self] url in
            guard let self else { return nil }
            return MarkdownLinkInteractionSupport.classify(
                url,
                serverID: self.resourceReferenceServerID,
                workspaceID: self.resourceReferenceWorkspaceID,
                sessionID: self.resourceReferenceSessionID
            )
        },
        editMenu: { [weak self] textView, range, suggestedActions in
            guard let self else { return nil }
            let menu = self.selectionMenu(textView, range: range, suggestedActions: suggestedActions)
            guard self.surface == .message else { return menu }
            return UIMenu(children: (menu?.children ?? suggestedActions) + [self.viewFullScreenAction()])
        }
    )

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "markdown.table"
        setupViews()
        // Row heights are rounded to the display's pixel grid. A table measured
        // before it is on screen rounds to whole points; measure it again once
        // the real scale is known.
        registerForTraitChanges([UITraitDisplayScale.self, UITraitUserInterfaceStyle.self]) { (table: Self, _: UITraitCollection) in
            table.rebuildWrapGridForTraits()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func setupViews() {
        backgroundColor = .clear

        addSubview(cardView)
        cardView.addSubview(scrollView)
        scrollView.addSubview(tableLabel)
        scrollView.addSubview(gridView)
        scrollView.addSubview(clipDivider)
        scrollView.addSubview(clipHeaderBar)
        clipDivider.isHidden = true
        clipDivider.translatesAutoresizingMaskIntoConstraints = true

        tableLabel.delegate = textLinkDelegate
        tableLabel.copyTextProvider = { TableSelectionText.text(in: $0, range: $1) }
        scrollView.delegate = self
        gridView.cellTextViewDelegate = textLinkDelegate
        gridView.onOpenLink = { [weak self] url, view in
            self?.openLink(url, from: view)
        }
        gridView.onHeaderTap = { [weak self] column in _ = self?.sortColumn(column) }
        cardView.addInteraction(tableMenu)

        let labelWidthConstraint = tableLabel.widthAnchor.constraint(equalToConstant: 0)
        tableLabelWidthConstraint = labelWidthConstraint

        let cardWidth = cardView.widthAnchor.constraint(equalTo: widthAnchor)
        cardWidthConstraint = cardWidth

        let gridWidth = gridView.widthAnchor.constraint(equalToConstant: 0)
        gridViewWidthConstraint = gridWidth

        tableLabelContentConstraints = [
            tableLabel.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            tableLabel.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            tableLabel.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            tableLabel.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            tableLabel.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
            labelWidthConstraint,
        ]

        // The grid draws its own padding, so it fills the scroller content.
        gridViewContentConstraints = [
            gridView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            gridView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            gridView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            gridView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            gridView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
            gridWidth,
        ]

        NSLayoutConstraint.activate([
            cardView.topAnchor.constraint(equalTo: topAnchor),
            cardLeading,
            cardView.bottomAnchor.constraint(equalTo: bottomAnchor),
            cardWidth,

            scrollView.topAnchor.constraint(equalTo: cardView.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
        ])
        chrome.install { [weak self] in self?.updateOverflowCue() }
        NSLayoutConstraint.activate(tableLabelContentConstraints)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        scrollView.flashScrollIndicators()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if replanIfNeeded(forWidth: bounds.width) {
            notifyHeightMayHaveChanged()
            super.layoutSubviews()
        }
        updateCardWidth()
        clampHorizontalOffset()
        layoutClipHeaderBar()
        updateOverflowCue()
    }

    /// A kept sideways scroll stays inside the rows: a header that drops its
    /// sort glyph, or a redraw for a wider window, can narrow them.
    private func clampHorizontalOffset() {
        let maxX = max(0, currentContentWidth() - scrollView.bounds.width)
        if scrollView.contentOffset.x > maxX {
            scrollView.contentOffset.x = maxX
        }
    }

    /// Places the clip-mode header buttons over the header row, which is drawn in
    /// the text view: one button per column, at the column's own box. The
    /// divider sits on the row's bottom, as the wrap grid's does.
    private func layoutClipHeaderBar() {
        guard !isWrapMode, let clipText, !clipText.columnBoxes.isEmpty,
              let width = tableLabelWidthConstraint?.constant, width > 0
        else {
            clipHeaderBar.isHidden = true
            clipDivider.isHidden = true
            return
        }
        let top = tableLabel.textContainerInset.top
        let height = clipText.headerHeight
        guard height > 0 else {
            clipHeaderBar.isHidden = true
            clipDivider.isHidden = true
            return
        }
        clipHeaderBar.isHidden = false
        clipHeaderBar.frame = CGRect(x: 0, y: 0, width: width, height: top + height)
        let hairline = 1 / max(traitCollection.displayScale, 1)
        clipDivider.isHidden = false
        clipDivider.frame = CGRect(x: 0, y: top + height, width: width, height: hairline)
        updateClipHeaderButtons(count: clipText.columnBoxes.count)
        for (column, box) in clipText.columnBoxes.enumerated() {
            let button = clipHeaderButtons[column]
            button.frame = CGRect(x: box.lowerBound, y: top, width: box.upperBound - box.lowerBound, height: height)
            applyClipHeaderButton(button, column: column)
        }
    }

    private func updateClipHeaderButtons(count: Int) {
        while clipHeaderButtons.count > count {
            clipHeaderButtons.removeLast().removeFromSuperview()
        }
        while clipHeaderButtons.count < count {
            let column = clipHeaderButtons.count
            let button = TableHeaderButton(type: .custom)
            button.isAccessibilityElement = true
            button.accessibilityIdentifier = "markdown.table.header.\(column)"
            // The same owner action for a tap and for an accessibility activation.
            button.onActivate = { [weak self] in _ = self?.sortColumn(column) }
            button.addAction(UIAction { [weak self] _ in _ = self?.sortColumn(column) }, for: .touchUpInside)
            clipHeaderBar.addSubview(button)
            clipHeaderButtons.append(button)
        }
    }

    private func applyClipHeaderButton(_ button: UIButton, column: Int) {
        let name = column < currentHeaders.count ? plainText(from: currentHeaders[column]) : ""
        button.accessibilityLabel = name.isEmpty ? String(localized: "Column \(column + 1)") : name
        button.accessibilityValue = sort?.column == column ? sort?.stateDescription : nil
        // A column that sorts nothing is not a control: a tap on it does
        // nothing, and VoiceOver skips it rather than offering a button.
        let sortable = columnKind(column) != nil
        button.isUserInteractionEnabled = sortable
        button.isAccessibilityElement = sortable
    }

    private func updateOverflowCue() {
        let visible = scrollView.bounds.width
        chrome.updateCue(
            visibleMaxX: scrollView.contentOffset.x + visible,
            contentWidth: currentContentWidth(),
            trailingEdges: columnTrailingEdges,
            headerCenter: headerRowCenter
        )
    }

    /// The header row's vertical middle, from the top of the rows: where the
    /// column chip sits.
    private var headerRowCenter: CGFloat {
        if isWrapMode, let layout = gridView.layout, let origin = layout.rowOrigins.first, let height = layout.rowHeights.first {
            return origin + height / 2
        }
        let font = measuredFonts?.bold ?? AppFont.messageBody
        return tableLabel.textContainerInset.top + font.lineHeight / 2
    }

    /// UIScrollView has no useful intrinsic height. Measure the active table
    /// body so chat self-sizing cannot clip the last wrapped row.
    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: cachedOrMeasureTableHeight())
    }

    override func systemLayoutSizeFitting(
        _ targetSize: CGSize,
        withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
        verticalFittingPriority: UILayoutPriority
    ) -> CGSize {
        let width = targetSize.width.isFinite && targetSize.width > 0
            ? targetSize.width
            : max(1, bounds.width)
        // The height depends on the width the columns are fit to: plan for the
        // width being measured, not the last one laid out.
        fit(toWidth: width)
        return CGSize(width: width, height: cachedOrMeasureTableHeight())
    }

    /// Plans the columns for `width`, so the next intrinsic height is the
    /// height there: a host measuring for a new width calls it before its
    /// bounds change (`AssistantMarkdownSegmentApplier.fitBlocks`).
    func fit(toWidth width: CGFloat) {
        guard width.isFinite, width > 0 else { return }
        if replanIfNeeded(forWidth: width) {
            cachedTableHeight = nil
            invalidateIntrinsicContentSize()
        }
    }

    private func cachedOrMeasureTableHeight() -> CGFloat {
        if let cachedTableHeight {
            return cachedTableHeight
        }
        if isMeasuringLayout {
            return lastMeasuredHeight
        }
        isMeasuringLayout = true
        defer { isMeasuringLayout = false }
        let height = measuredTableHeight()
        lastMeasuredHeight = height
        cachedTableHeight = height
        return height
    }

    private func measuredTableHeight() -> CGFloat {
        scrollerHeight() + chrome.footerHeight
    }

    /// Height of the rows, without the fold footer.
    private func scrollerHeight() -> CGFloat {
        if isWrapMode {
            return max(1, ceil(gridView.layout?.contentHeight ?? 0))
        }

        // The label scrolls, so it has no intrinsic height to fall back on.
        return max(1, clipTextHeight + tableLabel.textContainerInset.top + tableLabel.textContainerInset.bottom)
    }

    /// Card width is min(contentWidth, bounds.width) in both clip and grid mode.
    private func updateCardWidth() {
        guard let constraint = cardWidthConstraint else { return }
        let parentWidth = bounds.width
        let contentWidth = currentContentWidth()

        if contentWidth > 0, parentWidth > 0, contentWidth < parentWidth {
            if constraint.firstAnchor === cardView.widthAnchor,
               constraint.secondAnchor === widthAnchor {
                constraint.isActive = false
                let absolute = cardView.widthAnchor.constraint(equalToConstant: contentWidth)
                cardWidthConstraint = absolute
                absolute.isActive = true
            } else {
                constraint.constant = contentWidth
            }
        } else {
            setCardWidthRelativeToParent(constraint)
        }
    }

    private func currentContentWidth() -> CGFloat {
        if isWrapMode {
            return gridViewWidthConstraint?.constant ?? 0
        }
        return tableLabelWidthConstraint?.constant ?? 0
    }

    private func setCardWidthRelativeToParent(_ constraint: NSLayoutConstraint) {
        if constraint.firstAnchor === cardView.widthAnchor,
           constraint.secondAnchor === widthAnchor {
            return
        }
        constraint.isActive = false
        let relative = cardView.widthAnchor.constraint(equalTo: widthAnchor)
        cardWidthConstraint = relative
        relative.isActive = true
    }

    func configureReviewCommentSelection(
        router: ReviewCommentSelectionRouter?,
        sourceContext: ReviewCommentSourceContext?
    ) {
        reviewCommentSelectionRouter = router
        reviewCommentSourceContext = sourceContext
        tableLabel.isSelectable = isSelectionEnabled
        updateGridInteractivity()
    }

    private var isSelectionEnabled: Bool {
        reviewCommentSelectionRouter != nil && reviewCommentSourceContext != nil
    }

    private func applySurface() {
        let viewer = surface == .viewer
        planning.drawsGridOnly = viewer || isFlush
        planning.gutters = viewer ? .viewer : isFlush ? .flush : .message
        planning.isFlush = isFlush
        cardView.layer.cornerRadius = isFlush ? 0 : 8
        cardView.layer.borderWidth = isFlush ? 0 : 1
        // A flush table has no fade for the chip to sit in, so the chip would cover
        // the cut column's header: the partly shown column is the cue, and View Full
        // Screen stays in the menu and the VoiceOver actions.
        chrome.offersViewer = !viewer && !isFlush
        chrome.drawsFade = !isFlush
        cardLeading.isActive = !viewer
        cardCentered.isActive = viewer
        updateGridInteractivity()
    }

    func configureResourceReferenceScope(serverID: String?, workspaceID: String?, sessionID: String? = nil) {
        resourceReferenceServerID = serverID
        resourceReferenceWorkspaceID = workspaceID
        resourceReferenceSessionID = sessionID
    }

    #if DEBUG
    /// Applies that measured, laid out, and drew; one that changed nothing adds none.
    private(set) var debugRenderCountForTesting = 0
    var debugGridViewForTesting: MarkdownTableGridView { gridView }
    var debugClipTextForTesting: NSAttributedString? { tableLabel.attributedText }
    var debugClipDividerForTesting: UIView { clipDivider }
    /// The bottom of the drawn header row, from the top of the table.
    var debugClipHeaderBottomForTesting: CGFloat {
        tableLabel.textContainerInset.top + (clipText?.headerHeight ?? 0)
    }
    var debugMeasuredHeightForTesting: CGFloat { cachedOrMeasureTableHeight() }
    #endif

    func apply(
        headers: [[MarkdownInline]],
        rows allRows: [[[MarkdownInline]]],
        alignments source: [MarkdownTableAlignment?] = [],
        palette: ThemePalette
    ) {
        // A block handed another table draws it in the table's own order, from
        // its first column. A streamed table keeps its header row, so its sort
        // and the sideways scroll stand, as they do for a sort.
        let isAnotherTable = renderedMode != nil && (headers != currentHeaders || source != sourceAlignments)
        if isAnotherTable {
            sort = nil
            scrollView.contentOffset = .zero
        }
        // What each column reads as follows every row, folded ones too, before
        // the sort draws them; a tap re-sorts the same rows and reads nothing.
        let tableChanged = headers != currentHeaders || allRows != fullRows
        fullRows = allRows
        if tableChanged { refreshColumnKinds(headers: headers) }
        let rows = Self.displayedRows(allRows, sort: sort, foldLimit: rowFoldLimit)
        let drawnHeaders = Self.drawnHeaders(headers, sort: sort)
        let headerChanged = renderedMode == nil || headers != currentHeaders || source != sourceAlignments
            || drawnHeaders != currentDrawnHeaders
        sourceAlignments = source
        let unchangedRows = Self.commonPrefixCount(currentRows, rows)
        let contentChanged = headerChanged
            || unchangedRows != rows.count
            || unchangedRows != currentRows.count

        let fonts = TableInlineText.Fonts.current(scale: fontScale)
        let fontsChanged = fonts != measuredFonts
        // A streaming tick that finished no row applies the same table again.
        // Nothing to measure, lay out, or draw.
        if !contentChanged, !fontsChanged, currentPalette?.uiCache === palette.uiCache {
            // Same rows, but the hidden ones may have grown, and the width the
            // table is laid out at may have changed the plan.
            refreshChromeAndPlan(palette: palette)
            return
        }
        #if DEBUG
        debugRenderCountForTesting += 1
        #endif

        if fontsChanged {
            measuredFonts = fonts
            planning.characterWidth = fonts.digitWidth
            // The viewer grows a wrapping table to its reading column, not the window.
            planning.fillWidth = surface == .viewer
                ? ReaderReadingColumn(proseFontSize: fonts.body.pointSize).proseWidth
                : nil
            measuredRowWidths = []
            measuredHeaderWidths = Self.naturalCellWidths(drawnHeaders, isHeader: true, fonts: fonts)
            clipText = nil
        } else if headerChanged {
            measuredHeaderWidths = Self.naturalCellWidths(drawnHeaders, isHeader: true, fonts: fonts)
        }
        let measuredRows = min(unchangedRows, measuredRowWidths.count)
        measuredRowWidths.removeSubrange(measuredRows...)
        for row in rows[measuredRows...] {
            measuredRowWidths.append(Self.naturalCellWidths(row, isHeader: false, fonts: fonts))
        }

        currentHeaders = headers
        currentDrawnHeaders = drawnHeaders
        currentRows = rows
        currentPalette = palette
        let columnCount = Self.columnCount(headers: headers, rows: rows)
        alignmentDetector.replaceRows(keeping: unchangedRows, with: rows, columnCount: columnCount)
        let resolved = MarkdownTableColumnAlignment.resolve(explicit: source, detected: alignmentDetector.alignments)
        let alignmentsChanged = resolved != alignments
        alignments = resolved

        // Detect links in any cell for selectability.
        hasLinks = Self.containsLink(headers) || rows.contains { Self.containsLink($0) }
        updateGridInteractivity()

        cardView.backgroundColor = isFlush ? .clear : palette.ui.bgDark
        cardView.layer.borderColor = palette.ui.mdCodeBlockBorder.withAlphaComponent(0.5).cgColor

        planning.natural = Self.naturalColumnMetrics(
            headerWidths: measuredHeaderWidths,
            rowWidths: measuredRowWidths,
            columnCount: columnCount,
            font: fonts.body
        )

        // Mode and column widths come from the content and the layout width; a
        // later width change re-plans in `replanIfNeeded`.
        let previousMode = isWrapMode
        let plan = planning.plan(width: bounds.width, hint: availableWidthHint, displayScale: traitCollection.displayScale)
        let force = contentChanged || fontsChanged || alignmentsChanged || plan != planning.rendered
        let rebuilds = headerChanged || fontsChanged || alignmentsChanged
        render(plan, palette: palette, force: force, keptRows: rebuilds ? nil : unchangedRows)
        let chromeChanged = updateChrome(palette: palette)

        if previousMode != isWrapMode || chromeChanged {
            notifyHeightMayHaveChanged()
        }
        updateCardWidth()
        setNeedsLayout()
        // Do not `layoutIfNeeded()` here. The document reader measures this
        // view inside a collection-view layout pass; a nested layout re-enters
        // `cellForItem`, reuses table cells, and overflows the main thread.
    }

    private func refreshChromeAndPlan(palette: ThemePalette) {
        let plan = planning.plan(width: bounds.width, hint: availableWidthHint, displayScale: traitCollection.displayScale)
        if plan != planning.rendered { render(plan, palette: palette, force: true, keptRows: nil) }
        if updateChrome(palette: palette) { notifyHeightMayHaveChanged() }
    }

    /// Sorts by a column, the way a tap on its header does: largest or newest
    /// first for every kind but words, then the other way, then the table's own
    /// order. Every row sorts, so a folded table shows the first of the sorted
    /// set; the table itself never moves, and copy or the viewer take the order
    /// on screen. A column sorting would mean nothing for stays as it is.
    @discardableResult
    func sortColumn(_ column: Int) -> Bool {
        guard let palette = currentPalette, !fullRows.isEmpty else { return false }
        guard let kind = columnKind(column) else { return false }
        sort = TableSort.afterTap(sort, column: column, kind: kind)
        // Draws the rows in their new order, with the header's glyph; the table's
        // own data stays as it came.
        apply(headers: currentHeaders, rows: fullRows, alignments: sourceAlignments, palette: palette)
        return true
    }

    /// What `column` reads as, and nil where a header sort would mean nothing:
    /// a column of short values in many different shapes. Read from every row,
    /// not the ones drawn, so a folded table still sorts by what it holds.
    func columnKind(_ column: Int) -> TableValueKind? {
        guard column >= 0, column < columnKinds.count else { return nil }
        return columnKinds[column]
    }

    /// Reads every column again: the rows changed, so what a column is can too.
    /// A sorted column that no longer sorts drops its sort, since its header
    /// takes no tap to undo it; the headers take taps for the columns that do.
    private func refreshColumnKinds(headers: [[MarkdownInline]]) {
        let columns = Self.columnCount(headers: headers, rows: fullRows)
        let context = TableValueContext()
        columnKinds = (0 ..< columns).map { column in
            TableSort.kind(
                of: fullRows.map { column < $0.count ? plainText(from: $0[column]) : "" },
                header: column < headers.count ? plainText(from: headers[column]) : nil,
                context: context
            )
        }
        if let sort, columnKind(sort.column) == nil { self.sort = nil }
        gridView.sortableColumns = Set(columnKinds.indices.filter { columnKinds[$0] != nil })
        // The clip-mode header buttons read the kinds when they are laid out.
        setNeedsLayout()
    }

    /// The rows drawn: the whole table in the sorted order, then folded to
    /// `foldLimit`, so a folded table sorts every row and shows the first ones.
    private static func displayedRows(
        _ rows: [[[MarkdownInline]]],
        sort: TableSort?,
        foldLimit: Int?
    ) -> [[[MarkdownInline]]] {
        let ordered: [[[MarkdownInline]]] = if let sort {
            sort.order(rowCount: rows.count) { row in
                sort.column < rows[row].count ? plainText(from: rows[row][sort.column]) : ""
            }.map { rows[$0] }
        } else {
            rows
        }
        guard let foldLimit, ordered.count > foldLimit else { return ordered }
        return Array(ordered.prefix(foldLimit))
    }

    /// The header row as drawn: the sorted column's name followed by its glyph.
    private static func drawnHeaders(_ headers: [[MarkdownInline]], sort: TableSort?) -> [[MarkdownInline]] {
        guard let sort, sort.column < headers.count else { return headers }
        var drawn = headers
        drawn[sort.column] = headers[sort.column] + [.text(" " + sort.glyph)]
        return drawn
    }

    /// Shows the rows bar while rows are folded. Returns whether the bar
    /// appeared or went away.
    private func updateChrome(palette: ThemePalette) -> Bool {
        chrome.update(shownRows: currentRows.count, totalRows: fullRows.count, palette: palette)
    }

    private func render(_ plan: MarkdownTableColumnLayout.Plan, palette: ThemePalette, force: Bool, keptRows: Int?) {
        switch plan.presentation {
        case .grid:
            renderWrapMode(columnWidths: plan.columnWidths, gutters: plan.gutters, palette: palette, force: force, keptRows: keptRows)
        case .clip:
            renderClipMode(columnWidths: plan.columnWidths, palette: palette, force: force, keptRows: keptRows)
        }
        if force { columnTrailingEdges = MarkdownTableColumnLayout.trailingEdges(for: plan, gutters: plan.gutters) }
        planning.rendered = plan
    }

    /// The viewport changed: redraw if the columns plan differently for `width`,
    /// and say so, because wrapped rows are as tall as the columns are narrow.
    /// The column chip follows in `layoutSubviews`; it takes no height.
    @discardableResult
    private func replanIfNeeded(forWidth width: CGFloat) -> Bool {
        guard let palette = currentPalette,
              let plan = planning.replan(forWidth: width, displayScale: traitCollection.displayScale)
        else { return false }
        render(plan, palette: palette, force: true, keptRows: nil)
        return true
    }

    /// A touched cell mounts its text view for links and selection. In a
    /// message, VoiceOver offers View Full Screen on every cell.
    private func updateGridInteractivity() {
        gridView.isInteractive = hasLinks || isSelectionEnabled || surface == .viewer
        let actions = surface == .message ? [UIAccessibilityCustomAction(name: Self.viewFullScreenTitle) { [weak self] _ in
            self?.openFullScreen()
            return self != nil
        }] : []
        gridView.cellAccessibilityActions = actions
        tableLabel.accessibilityCustomActions = actions
    }

    static var viewFullScreenTitle: String { String(localized: "View Full Screen") }

    private func viewFullScreenAction() -> UIAction {
        UIAction(title: Self.viewFullScreenTitle, image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")) { [weak self] _ in
            self?.openFullScreen()
        }
    }

    private func notifyHeightMayHaveChanged() {
        cachedTableHeight = nil
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        ToolTimelineRowPresentationHelpers.invalidateEnclosingStreamingHeightCache(startingAt: self)
    }

    private func renderClipMode(
        columnWidths: [CGFloat],
        palette: ThemePalette,
        force: Bool,
        keptRows: Int?
    ) {
        let modeChanged = isWrapMode
        if !force, renderedMode == .clip {
            return
        }

        isWrapMode = false
        tableLabel.isHidden = false
        gridView.isHidden = true
        clipDivider.isHidden = true
        clipDivider.backgroundColor = palette.ui.comment.withAlphaComponent(0.25)
        NSLayoutConstraint.deactivate(gridViewContentConstraints)
        NSLayoutConstraint.activate(tableLabelContentConstraints)
        if modeChanged {
            gridView.clear()
            renderedWrapStyle = nil
        }

        tableLabel.isSelectable = hasLinks || isSelectionEnabled

        // Same columns and colors as the text on screen: a streamed table grows
        // a row at a time, so only the rows past the unchanged prefix are built
        // and laid out.
        if renderedMode == .clip,
           let keptRows,
           let clipText,
           clipText.columnWidths == columnWidths,
           clipText.alignments == alignments,
           clipText.paletteIdentity == ObjectIdentifier(palette.uiCache) {
            let edit = clipText.replaceRows(keeping: keptRows, with: currentRows)
            let storage = tableLabel.textStorage
            storage.beginEditing()
            storage.replaceCharacters(in: edit.range, with: edit.replacement)
            storage.endEditing()
        } else {
            let text = MarkdownTableClipText(
                headers: currentDrawnHeaders,
                columnWidths: columnWidths,
                alignments: alignments,
                palette: palette,
                fonts: measuredFonts ?? .current
            )
            text.replaceRows(keeping: 0, with: currentRows)
            clipText = text
            tableLabel.attributedText = NSAttributedString(attributedString: text.storage)
            // Underlines live on the link runs so file links can omit them.
            tableLabel.linkTextAttributes = [
                .foregroundColor: palette.ui.blue,
            ]
        }

        let size = clipText?.measuredSize ?? .zero
        tableLabelWidthConstraint?.constant = ceil(size.width)
        clipTextHeight = ceil(size.height)
        renderedMode = .clip
        if modeChanged || force {
            notifyHeightMayHaveChanged()
        }
    }

    private func renderWrapMode(
        columnWidths: [CGFloat],
        gutters: MarkdownTableColumnLayout.Gutters,
        palette: ThemePalette,
        force: Bool,
        keptRows: Int?
    ) {
        if !force, renderedMode == .wrap {
            return
        }

        let style = MarkdownTableGridStyle(
            palette: palette,
            traits: traitCollection,
            fonts: measuredFonts ?? .current,
            gutters: gutters,
            flush: isFlush
        )
        let scale = max(traitCollection.displayScale, 1)

        // Kept rows were laid out for these columns, header, colors, fonts, and
        // pixel grid; any other change builds the whole grid again.
        if renderedMode == .wrap,
           let keptRows,
           columnWidths == renderedWrapColumnWidths,
           style == renderedWrapStyle,
           var layout = gridView.layout,
           layout.scale == scale,
           layout.alignments == alignments {
            layout.replaceBodyRows(keeping: keptRows, with: currentRows)
            gridView.setLayout(layout)
            gridViewWidthConstraint?.constant = layout.contentWidth
            notifyHeightMayHaveChanged()
            onGridChange?()
            return
        }

        isWrapMode = true
        tableLabel.isHidden = true
        gridView.isHidden = false
        NSLayoutConstraint.deactivate(tableLabelContentConstraints)
        NSLayoutConstraint.activate(gridViewContentConstraints)
        tableLabel.attributedText = nil
        tableLabelWidthConstraint?.constant = 0
        clipText = nil
        clipTextHeight = 0

        let layout = MarkdownTableGridLayout(
            headers: currentDrawnHeaders,
            rows: currentRows,
            columnWidths: columnWidths,
            alignments: alignments,
            style: style,
            scale: scale
        )
        gridView.linkTextColor = style.link
        gridView.headerTitles = currentHeaders.map { plainText(from: $0) }
        gridView.sortState = sort
        gridView.setLayout(layout)
        gridViewWidthConstraint?.constant = layout.contentWidth
        onGridChange?()

        renderedMode = .wrap
        renderedWrapColumnWidths = columnWidths
        renderedWrapStyle = style
        notifyHeightMayHaveChanged()
    }

    /// The display scale or appearance changed: colors and pixel rounding are
    /// resolved against them, so a drawn grid builds again.
    private func rebuildWrapGridForTraits() {
        guard renderedMode == .wrap, let palette = currentPalette else {
            notifyHeightMayHaveChanged()
            return
        }
        renderWrapMode(
            columnWidths: renderedWrapColumnWidths,
            gutters: renderedWrapStyle?.gutters ?? .message,
            palette: palette,
            force: true,
            keptRows: nil
        )
    }

    private static func commonPrefixCount(
        _ lhs: [[[MarkdownInline]]],
        _ rhs: [[[MarkdownInline]]]
    ) -> Int {
        var count = 0
        while count < lhs.count, count < rhs.count, lhs[count] == rhs[count] {
            count += 1
        }
        return count
    }

    /// Opens a link from a drawn cell (a VoiceOver activation): the same
    /// request a tap on the link in a text view makes.
    private func openLink(_ url: URL, from view: UIView) {
        AppRootEnvironment.near(view)?.opener.follow(textLinkDelegate.classifyLink(url) ?? .system(url))
    }

    private static func containsLink(_ cells: [[MarkdownInline]]) -> Bool {
        cells.contains { containsLink($0) }
    }

    private static func containsLink(_ inlines: [MarkdownInline]) -> Bool {
        inlines.contains { inline in
            switch inline {
            case .link:
                return true
            case .emphasis(let children),
                 .strong(let children),
                 .strikethrough(let children),
                 .styled(_, let children):
                return containsLink(children)
            case .text, .code, .image, .videoEmbed, .audioEmbed, .usdzEmbed, .dataEmbed, .streamEmbed, .pageEmbed, .softBreak, .hardBreak,
                 .html, .math:
                return false
            }
        }
    }

    /// Measure the actual rendered width of a string in the given font.
    /// Correctly handles CJK, emoji, and mixed-script text via real metrics.
    static func measuredTextWidth(_ string: String, font: UIFont) -> CGFloat {
        guard !string.isEmpty else { return 0 }
        return ceil((string as NSString).size(withAttributes: [.font: font]).width)
    }

    private static func columnCount(
        headers: [[MarkdownInline]],
        rows: [[[MarkdownInline]]]
    ) -> Int {
        max(headers.count, rows.first?.count ?? 0)
    }

    /// One cell's single-line width and its widest unbreakable run, as drawn,
    /// and whether a `<br>` breaks it into lines.
    private struct CellWidth {
        let natural: CGFloat
        let word: CGFloat
        let breaksLines: Bool
    }

    private static func naturalCellWidths(
        _ cells: [[MarkdownInline]],
        isHeader: Bool,
        fonts: TableInlineText.Fonts
    ) -> [CellWidth] {
        cells.map { cell in
            let measured = TableInlineText.measure(cell, fonts: fonts, isHeader: isHeader)
            return CellWidth(natural: measured.natural, word: measured.word, breaksLines: measured.breaksLines)
        }
    }

    /// Natural single-line column metrics used to choose clip vs grid.
    static func measureNaturalColumns(
        headers: [[MarkdownInline]],
        rows: [[[MarkdownInline]]]
    ) -> MarkdownTableColumnLayout.NaturalColumns {
        let fonts = TableInlineText.Fonts.current
        return naturalColumnMetrics(
            headerWidths: naturalCellWidths(headers, isHeader: true, fonts: fonts),
            rowWidths: rows.map { naturalCellWidths($0, isHeader: false, fonts: fonts) },
            columnCount: columnCount(headers: headers, rows: rows),
            font: fonts.body
        )
    }

    /// Column metrics from already measured cell widths; cells past
    /// `columnCount` are not rendered and do not count.
    private static func naturalColumnMetrics(
        headerWidths: [CellWidth],
        rowWidths: [[CellWidth]],
        columnCount colCount: Int,
        font cellFont: UIFont
    ) -> MarkdownTableColumnLayout.NaturalColumns {
        guard colCount > 0 else { return .empty }

        var colWidths = [CGFloat](repeating: 0, count: colCount)
        var wordWidths = [CGFloat](repeating: 0, count: colCount)
        var valueWidths = [CGFloat](repeating: 0, count: colCount)
        var breaksLines = false

        func include(_ row: [CellWidth], isHeader: Bool) {
            for (index, width) in row.enumerated() where index < colCount {
                breaksLines = breaksLines || width.breaksLines
                colWidths[index] = max(colWidths[index], width.natural)
                wordWidths[index] = max(wordWidths[index], width.word)
                if !isHeader { valueWidths[index] = max(valueWidths[index], width.natural) }
            }
        }
        include(headerWidths, isHeader: true)
        for row in rowWidths { include(row, isHeader: false) }

        // Match clip-mode padding: lead + trail + the gaps between columns.
        let leadPadWidth = measuredTextWidth("  ", font: cellFont)
        let sepWidth = measuredTextWidth(MarkdownTableClipText.columnSeparator, font: cellFont)
        let trailPadWidth = leadPadWidth
        let buffer: CGFloat = 1
        let content = colWidths.reduce(0, +) + buffer * CGFloat(colCount)
        let separators = sepWidth * CGFloat(max(0, colCount - 1))
        let total = leadPadWidth + content + separators + trailPadWidth
        return MarkdownTableColumnLayout.NaturalColumns(
            columnWidths: colWidths,
            longestWordWidths: wordWidths,
            valueWidths: valueWidths,
            totalWidth: ceil(total),
            breaksLines: breaksLines
        )
    }

    private func showCopiedFlash() {
        showCopiedOverlay(on: cardView)
    }
}

private extension NativeTableBlockView {
    /// A selection in a cell offers View Full Screen after its own actions: where
    /// text selects, a long press selects instead of opening the table menu.
    func selectionMenu(
        _ textView: UITextView,
        range: NSRange,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        if let menu = ReviewCommentSelectionEditMenuSupport.buildMenu(
            textView: textView,
            range: range,
            suggestedActions: suggestedActions,
            router: reviewCommentSelectionRouter,
            sourceContext: reviewCommentSourceContext
        ) {
            return menu
        }

        guard let router = reviewCommentSelectionRouter,
              let sourceContext = reviewCommentSourceContext,
              let fallbackText = fallbackSelectedText(in: textView, range: range) else {
            return nil
        }

        return ReviewCommentSelectionMenuBuilder.editMenu(
            suggestedActions: suggestedActions,
            selectedText: fallbackText,
            sourceContext: sourceContext,
            router: router,
            textView: textView,
            selectedRange: range
        )
    }

    func fallbackSelectedText(in textView: UITextView, range: NSRange) -> String? {
        guard range.location != NSNotFound else { return nil }

        let fullText = textView.attributedText?.string ?? textView.text ?? ""
        let nsText = fullText as NSString
        guard range.location < nsText.length else { return nil }

        let lineRange = nsText.lineRange(for: NSRange(location: range.location, length: 0))
        let lineText = nsText.substring(with: lineRange)
        let normalized = ReviewCommentSelectionTextFormatter.normalizedSelectedText(lineText)
        return normalized.isEmpty ? nil : normalized
    }
}

// MARK: - Full-screen viewer and copy

/// A clip-mode table's header, over its drawn column: a shut button with the
/// column's name, whose activation sorts the table the way a tap does.
private final class TableHeaderButton: UIButton {
    /// The owner action, run by a tap and by an accessibility activation alike.
    /// A plain button answers an activation of an untitled control with false.
    var onActivate: (() -> Void)?

    override func accessibilityActivate() -> Bool {
        guard let onActivate else { return super.accessibilityActivate() }
        onActivate()
        return true
    }
}

extension NativeTableBlockView: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard surface == .message, !isSelectionEnabled else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            return UIMenu(children: [
                viewFullScreenAction(),
                UIMenu(options: .displayInline, children: TableCopyFormat.allCases.map { format in
                    UIAction(title: format.menuTitle, image: UIImage(systemName: format.menuSymbol)) { [weak self] _ in
                        self?.copyTable(format)
                    }
                }),
            ])
        }
    }
}

extension NativeTableBlockView: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateOverflowCue()
        onHorizontalScroll?()
    }

    /// Opens the whole table, every row and column, in the full-screen viewer.
    func openFullScreen() {
        ToolTimelineRowPresentationHelpers.presentFullScreenContent(.markdownTable(document), from: self)
    }

    /// The whole table, every row, in the order on screen, and where its links resolve.
    var document: MarkdownTableDocument {
        MarkdownTableDocument(
            headers: currentHeaders,
            rows: Self.displayedRows(fullRows, sort: sort, foldLimit: nil),
            alignments: sourceAlignments,
            serverID: resourceReferenceServerID,
            workspaceID: resourceReferenceWorkspaceID,
            sessionID: resourceReferenceSessionID
        )
    }

    /// The whole table as copied text: Markdown keeps inline syntax, TSV is plain cells.
    func tableText(_ format: TableCopyFormat) -> String {
        document.text(format)
    }

    fileprivate func copyTable(_ format: TableCopyFormat) {
        UIPasteboard.general.string = tableText(format)
        AppHaptics.impact(style: .light, intensity: 0.7)
        showCopiedFlash()
    }
}
