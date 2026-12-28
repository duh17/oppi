import UIKit

// A `counts` row in a plugin page: numbers side by side, each a button in its tone that opens its
// inline rows in place below (one open at a time, second tap closes), or pushes its page at once
// when it has a `push` and no inline rows. While none is open, the `closed` rows show. When a
// chat is locked on this device, its views show counts and names only.
extension PluginScreenViewController {
    /// A `counts` row's "Show all" row target: the open count that has more rows on `page`.
    struct ShowAllTarget: Hashable {
        let rowId: String
        let sectionId: String
        let countId: String
        let page: String
    }

    /// The non-zero counts of `row`, in the server's order; counts of `0` are not shown.
    func visibleCounts(of row: PluginScreenRow) -> [PluginScreenRow.Count] {
        guard drawnKind(row) == "counts" else { return [] }
        return (row.counts ?? []).filter { $0.value > 0 }
    }

    /// The count currently open on `row`, if it is still visible and has inline rows.
    func openCount(of row: PluginScreenRow) -> PluginScreenRow.Count? {
        guard let openId = openCounts[row.id] else { return nil }
        return visibleCounts(of: row).first { $0.id == openId && $0.rows?.isEmpty == false }
    }

    /// The rows shown under `row` while no count is open, in `closed`'s order.
    func closedRows(of row: PluginScreenRow) -> [PluginScreenRow] {
        guard let closed = row.closed, !closed.isEmpty else { return [] }
        var byId: [String: PluginScreenRow] = [:]
        for item in row.countRows where byId[item.id] == nil {
            byId[item.id] = item
        }
        var seen: Set<String> = []
        return closed.compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return byId[id]
        }
    }

    /// All loaded inner rows of a `counts` row matching the current search query, deduplicated by id.
    func matchingCountRows(of row: PluginScreenRow) -> [PluginScreenRow] {
        var seen: Set<String> = []
        return row.countRows.filter { item in
            seen.insert(item.id).inserted && matches(item)
        }
    }

    /// The item ids shown immediately under a `counts` row: the open count's rows (plus "Show all"
    /// when `value` is more than its inline rows and it has a `push`), or `closed` rows while none
    /// is open. While searching, all loaded inner rows across every count are filtered and "Show all"
    /// is hidden. In Edit mode, "Show all" is hidden.
    func shownCountItems(of row: PluginScreenRow, searching: Bool) -> [String] {
        guard drawnKind(row) == "counts" else { return [] }
        if searching {
            return matchingCountRows(of: row).map(\.id)
        }
        if let open = openCount(of: row) {
            let rows = open.rows ?? []
            var items = rows.map(\.id)
            if editOrder == nil, open.value > rows.count, open.push != nil {
                items.append(Self.showAllRow + row.id)
            }
            return items
        }
        return closedRows(of: row).map(\.id)
    }

    /// The "Show all" target for synthetic item `item`, or nil for any other item.
    func showAllTarget(for item: String) -> ShowAllTarget? {
        guard item.hasPrefix(Self.showAllRow) else { return nil }
        let rowId = String(item.dropFirst(Self.showAllRow.count))
        guard let (row, section) = locate(rowId), let open = openCount(of: row),
              open.value > (open.rows?.count ?? 0), let page = open.push else { return nil }
        return ShowAllTarget(rowId: rowId, sectionId: section, countId: open.id, page: page)
    }

    /// The visual inputs of a `counts` row's button strip, excluding inner row bodies so changes
    /// inside a sub-row never reconfigure the counts strip itself.
    func countsInputs(for row: PluginScreenRow) -> AnyHashable {
        struct CountHeader: Hashable {
            let id: String
            let title: String
            let value: Int
            let tone: String?
            let hasRows: Bool
            let push: String?
        }
        let headers = visibleCounts(of: row).map {
            CountHeader(
                id: $0.id, title: $0.title, value: $0.value, tone: $0.tone,
                hasRows: $0.rows?.isEmpty == false, push: $0.push
            )
        }
        return AnyHashable([
            AnyHashable(headers),
            AnyHashable(openCount(of: row)?.id),
            AnyHashable(drawsLargeText),
            AnyHashable(traitCollection.preferredContentSizeCategory),
            AnyHashable(collectionView.bounds.width > 0 && collectionView.bounds.width < 430),
            AnyHashable(editOrder != nil),
            AnyHashable(isScopedChatLocked),
            AnyHashable(ThemeRuntimeState.currentThemeID()),
        ])
    }

    func tapCount(_ count: PluginScreenRow.Count, in row: PluginScreenRow) {
        guard editOrder == nil else { return }
        if count.rows?.isEmpty != false {
            if let page = count.push { open(page: page, about: lockTarget(ofRow: row.id)) }
            return
        }
        if openCounts[row.id] == count.id {
            openCounts.removeValue(forKey: row.id)
        } else {
            openCounts[row.id] = count.id
        }
    }

    func configureCounts(_ cell: PluginScreenCountsCell, id: String) {
        guard let (row, section) = locate(id) else { return }
        let counts = visibleCounts(of: row)
        let openId = openCount(of: row)?.id
        let rowIdentifier = identifier(row.id, in: section)
        let narrow = collectionView.bounds.width > 0 && collectionView.bounds.width < 430
        cell.configure(
            counts: counts,
            openId: openId,
            rowIdentifier: rowIdentifier,
            large: drawsLargeText || (narrow && counts.count >= 4),
            enabled: editOrder == nil,
            palette: palette
        ) { [weak self] count in
            self?.tapCount(count, in: row)
        }
    }

    func configureShowAll(_ cell: SidebarListCell, _ target: ShowAllTarget, palette: ThemePalette) {
        let title = String(localized: "Show all")
        let id = identifier("\(target.rowId).\(target.countId).showAll", in: target.sectionId)
        let enabled = editOrder == nil
        ListScreen.buttonRow(cell, identifier: id, label: title, enabled: enabled) { [weak self] in
            guard self?.editOrder == nil else { return }
            self?.open(page: target.page, about: self?.lockTarget(ofRow: target.rowId))
        }
        cell.accessories = [.disclosureIndicator(options: .init(tintColor: SettingsStyle.current.value))]
        cell.contentConfiguration = ControlViewContent(insets: PluginScreenStyle.itemInsets) {
            Self.atLeastRowHeight(ControlRowViews.label(title, style: .subheadline, color: enabled ? palette.blue : palette.comment))
        }
    }

    // MARK: - Device lock redaction

    /// The scoped lock target for a chat view (`session:<id>`), or nil for other scopes.
    var scopedChatLockTarget: ScopedLockTarget? {
        guard scope.hasPrefix("session:"), let serverId = scopedServerId else {
            return nil
        }
        let sessionId = String(scope.dropFirst("session:".count))
        if let session = connection?.sessionStore.session(id: sessionId) {
            return .session(session, serverId: serverId)
        }
        return scopedLocks.sessionTarget(serverId: serverId, sessionId: sessionId)
    }

    /// Whether this page belongs to a chat (`session:<id>`) that is locked on this device.
    var isScopedChatLocked: Bool {
        scopedChatLockTarget.map(scopedLocks.isLocked) ?? false
    }

    /// A chat locked on this device shows counts and names only: no question, step, timing, or
    /// failure reason. A locked chat's own row in a list is its name.
    func redactedForLock(_ row: PluginScreenRow) -> PluginScreenRow {
        if row.kind == "session", sessionLock(row) == .locked { return row.redactingToName() }
        return isScopedChatLocked ? row.redactingDetails() : row
    }

    /// Plain "Locked" row shown when a locked chat page has no visible names or counts (empty,
    /// loading, failed, or detail-only): tapping asks to unlock.
    func configureLockedRow(_ cell: SidebarListCell, palette: ThemePalette) {
        let title = String(localized: "Locked")
        ListScreen.buttonRow(cell, identifier: "screen.\(entry).\(page).locked", label: title, enabled: true) { [weak self] in
            guard let self, let target = self.scopedChatLockTarget else { return }
            _ = self.scopedLocks.gate(target) { [weak self] in self?.setNeedsUpdateProperties() }
        }
        var content = UIListContentConfiguration.cell()
        content.text = title
        content.textProperties.color = palette.blue
        cell.contentConfiguration = content
    }
}

// MARK: - Counts Cell & Button

/// A list cell holding a `counts` row's buttons side by side (wrapping vertically at accessibility
/// text sizes). Buttons are reused in place by count id so updates never jump the list.
final class PluginScreenCountsCell: UICollectionViewListCell {
    private let stack = UIStackView()
    private var buttonsById: [String: PluginScreenCountButton] = [:]
    private var orderedIds: [String] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = false
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.alignment = .fill
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        let bottom = contentView.bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 10)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            bottom,
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        counts: [PluginScreenRow.Count],
        openId: String?,
        rowIdentifier: String,
        large: Bool,
        enabled: Bool = true,
        palette: ThemePalette,
        onTap: @escaping (PluginScreenRow.Count) -> Void
    ) {
        stack.axis = large ? .vertical : .horizontal
        stack.distribution = large ? .fill : .fillEqually
        stack.spacing = 6

        let nextIds = counts.map(\.id)
        if nextIds != orderedIds {
            for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
            var kept: [String: PluginScreenCountButton] = [:]
            for count in counts {
                let button = buttonsById[count.id] ?? PluginScreenCountButton()
                kept[count.id] = button
                stack.addArrangedSubview(button)
            }
            buttonsById = kept
            orderedIds = nextIds
        }

        var elements: [UIView] = []
        for count in counts {
            guard let button = buttonsById[count.id] else { continue }
            button.configure(
                count: count,
                isOpen: openId == count.id,
                identifier: "\(rowIdentifier).\(count.id)",
                large: large,
                enabled: enabled,
                palette: palette
            ) { onTap(count) }
            elements.append(button)
        }
        accessibilityElements = elements
    }
}

/// One count button inside `PluginScreenCountsCell`: number and word in its tone, at least 44 pt
/// tall, clearly marked when open by border, indicator bar, disclosure chevron, and `.selected`
/// accessibility trait (never by colour alone).
final class PluginScreenCountButton: UIButton {
    private let numberLabel = UILabel()
    private let wordLabel = UILabel()
    private let markView = CountChevronView()
    private let indicatorBar = UIView()
    private let contentStack = UIStackView()
    private let topRow = UIStackView()
    private let largeSpacer = UIView()
    private var isLargeLayout: Bool?
    private var tapHandler: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        clipsToBounds = true

        numberLabel.adjustsFontForContentSizeCategory = true
        numberLabel.setContentHuggingPriority(.required, for: .horizontal)
        numberLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        wordLabel.adjustsFontForContentSizeCategory = true
        markView.setContentHuggingPriority(.required, for: .horizontal)
        markView.setContentCompressionResistancePriority(.required, for: .horizontal)
        indicatorBar.layer.cornerRadius = 1.25
        indicatorBar.isUserInteractionEnabled = false
        indicatorBar.translatesAutoresizingMaskIntoConstraints = false

        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.spacing = 3
        topRow.isUserInteractionEnabled = false

        contentStack.isUserInteractionEnabled = false
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentStack)
        addSubview(indicatorBar)

        for view in [numberLabel, wordLabel, markView, largeSpacer] as [UIView] {
            view.isUserInteractionEnabled = false
        }
        largeSpacer.setContentHuggingPriority(.fittingSizeLevel, for: .horizontal)
        largeSpacer.setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            contentStack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 6),
            contentStack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8),
            contentStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            indicatorBar.heightAnchor.constraint(equalToConstant: 2.5),
            indicatorBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            indicatorBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            indicatorBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])

        addAction(UIAction { [weak self] _ in self?.tapHandler?() }, for: .primaryActionTriggered)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isHighlighted: Bool {
        didSet { alpha = isEnabled && isHighlighted ? 0.72 : 1 }
    }

    func configure(
        count: PluginScreenRow.Count,
        isOpen: Bool,
        identifier: String,
        large: Bool,
        enabled: Bool = true,
        palette: ThemePalette,
        onTap: @escaping () -> Void
    ) {
        tapHandler = onTap
        applyLayout(large: large)

        let tone = PluginScreenStyle.tone(count.tone, palette: palette) ?? palette.ui.fg
        let hasInlineRows = count.rows?.isEmpty == false
        let pushesOnly = !hasInlineRows && count.push != nil
        let isActionable = hasInlineRows || pushesOnly

        numberLabel.text = "\(count.value)"
        numberLabel.font = .scaled(.headline, .semibold, monospacedDigits: true)
        numberLabel.textColor = tone

        wordLabel.text = count.title
        wordLabel.font = .scaled(.caption1, isOpen ? .semibold : .medium)
        wordLabel.textColor = tone

        if isOpen {
            markView.configure(direction: .down, color: tone)
            markView.isHidden = false
        } else if pushesOnly {
            markView.configure(direction: .right, color: tone.withAlphaComponent(0.75))
            markView.isHidden = false
        } else {
            markView.isHidden = true
        }

        backgroundColor = isOpen ? tone.withAlphaComponent(0.14) : palette.ui.fg.withAlphaComponent(0.04)
        layer.borderWidth = isOpen ? 1.5 : 0.5
        layer.borderColor = (isOpen ? tone : palette.ui.fg.withAlphaComponent(0.08)).cgColor
        indicatorBar.backgroundColor = tone
        indicatorBar.isHidden = !isOpen

        isEnabled = enabled && isActionable
        isSelected = isOpen
        if isActionable {
            var traits: UIAccessibilityTraits = [.button]
            if isOpen { traits.insert(.selected) }
            if !enabled { traits.insert(.notEnabled) }
            accessibilityTraits = traits
        } else {
            accessibilityTraits = [.staticText]
        }
        accessibilityIdentifier = identifier
        accessibilityLabel = "\(count.value) \(count.title)"
        accessibilityValue = isOpen ? String(localized: "Expanded") : (hasInlineRows ? String(localized: "Collapsed") : nil)
    }

    private func applyLayout(large: Bool) {
        guard isLargeLayout != large else { return }
        isLargeLayout = large
        for view in contentStack.arrangedSubviews { contentStack.removeArrangedSubview(view); view.removeFromSuperview() }
        for view in topRow.arrangedSubviews { topRow.removeArrangedSubview(view); view.removeFromSuperview() }

        if large {
            contentStack.axis = .horizontal
            contentStack.alignment = .center
            contentStack.spacing = 8
            wordLabel.numberOfLines = 0
            wordLabel.textAlignment = .natural
            wordLabel.adjustsFontSizeToFitWidth = false
            wordLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            [numberLabel, wordLabel, largeSpacer, markView].forEach(contentStack.addArrangedSubview)
        } else {
            contentStack.axis = .vertical
            contentStack.alignment = .center
            contentStack.spacing = 2
            wordLabel.numberOfLines = 1
            wordLabel.textAlignment = .center
            wordLabel.adjustsFontSizeToFitWidth = true
            wordLabel.minimumScaleFactor = 0.75
            wordLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            topRow.addArrangedSubview(numberLabel)
            topRow.addArrangedSubview(markView)
            contentStack.addArrangedSubview(topRow)
            contentStack.addArrangedSubview(wordLabel)
        }
    }
}

/// Static crisp chevron drawn as a path (down when a count is open, right when push-only).
private final class CountChevronView: UIView {
    enum Direction { case down, right }

    private let shape = CAShapeLayer()
    private var direction: Direction = .down

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        shape.fillColor = UIColor.clear.cgColor
        shape.lineWidth = 1.6
        shape.lineCap = .round
        shape.lineJoin = .round
        layer.addSublayer(shape)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize { CGSize(width: 9, height: 9) }

    func configure(direction: Direction, color: UIColor) {
        self.direction = direction
        shape.strokeColor = color.cgColor
        updatePath()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        shape.frame = bounds
        updatePath()
    }

    private func updatePath() {
        let path = UIBezierPath()
        switch direction {
        case .down:
            path.move(to: CGPoint(x: 1, y: 2.5))
            path.addLine(to: CGPoint(x: 4.5, y: 6.5))
            path.addLine(to: CGPoint(x: 8, y: 2.5))
        case .right:
            path.move(to: CGPoint(x: 2.5, y: 1))
            path.addLine(to: CGPoint(x: 6.5, y: 4.5))
            path.addLine(to: CGPoint(x: 2.5, y: 8))
        }
        shape.path = path.cgPath
    }
}
