import UIKit

// A plugin page's cards (`PluginScreenPage.Section.card`): one thing with who it is from, its state, its whole
// headline, its folded details, its files and its buttons (`PageCardView`, `PageButtonsView`), and the
// buttons that float over the end of a page about one thing (`foot`, `PageFootView`). A block is one
// cell with several rows of the page in it, each still found by its own id and named by its own identifier.
extension PluginScreenViewController {
    // MARK: - Blocks

    /// Whether `row` draws as a button that says what it means: on a card, or where the page says it.
    func isMeantButton(_ row: PluginScreenRow, in section: PluginScreenPage.Section) -> Bool {
        drawnKind(row) == "button" && (section.card == true || row.meaning != nil)
    }

    /// `section`'s shown rows as cells: each row, or a block's first, whose others go into `blocks`. `rows`
    /// holds an item's open detail rows after it.
    func blocked(_ rows: [PluginScreenRow], in section: PluginScreenPage.Section) -> [PluginScreenRow] {
        let isCard = section.card == true
        let rows = rows.filter { !footIds.contains($0.id) }
        var cells: [PluginScreenRow] = []
        var index = 0
        while index < rows.count {
            let lead = rows[index]
            cells.append(lead)
            index += 1
            let leads = section.head?.id == lead.id
            guard leads || isMeantButton(lead, in: section) else { continue }
            var inside: [PluginScreenRow] = []
            // Facts and words open inside the card; any other detail opens in rows of its own under it.
            if leads {
                let detail = openDetail(of: lead)
                guard detail.allSatisfy({ ["value", "text"].contains(drawnKind($0)) }) else { continue }
                inside = detail
                index += detail.count
            }
            while index < rows.count {
                let next = rows[index]
                let isText = isCard && drawnKind(next) == "text" && next.selectable != true
                guard isMeantButton(next, in: section) || isText else { break }
                inside.append(next)
                index += 1
            }
            if !inside.isEmpty { blocks[lead.id] = inside }
        }
        return cells
    }

    /// Whether `item` is drawn as a block (`configureBlock`).
    func isBlock(_ item: String) -> Bool {
        guard !isScopedChatLocked, let (row, section) = section(of: item) else { return false }
        return section.head?.id == item || isMeantButton(row, in: section)
            // A plain button's answer is held in its own place.
            || (row.kind == "button" && heldAnswer(in: section.id)?.row == item)
    }

    private func section(of item: String) -> (row: PluginScreenRow, section: PluginScreenPage.Section)? {
        guard let (row, id) = locate(item), let section = content?.sections.first(where: { $0.id == id }) else { return nil }
        return (row, section)
    }

    /// The width a card's content has now.
    var blockWidth: CGFloat {
        let side = Self.tileMargin(width: collectionView.bounds.width) * 2 + 32
        return max(0, collectionView.bounds.width - collectionView.safeAreaInsets.left - collectionView.safeAreaInsets.right - side)
    }

    /// What a block is drawn from, beyond its own row.
    func blockInputs(_ item: String) -> AnyHashable {
        let inside = blocks[item] ?? []
        let held = locate(item).flatMap { heldAnswer(in: $0.section) }
        return AnyHashable([
            AnyHashable(inside), AnyHashable(([item] + inside.map(\.id)).map(pending.contains)),
            AnyHashable(held?.title), AnyHashable(held?.isSent), AnyHashable(held?.row), AnyHashable(blockWidth),
            AnyHashable(locate(item)?.row.artifacts?.map(isLocked)),
            // A project's picture that arrived, and a connection its files are read over.
            AnyHashable(locate(item)?.row.from?.placeIcon.map { ServerPlaceRows.image($0, symbol: nil, assets: connection?.iconAssetCache).hash }),
            AnyHashable(connection?.apiClient != nil), AnyHashable(connection?.takesRequestApprovals),
            AnyHashable(section(of: item).flatMap { wordsFollowHead($0.section) }),
        ])
    }

    /// Where the undo of an answer held for `section` stands: the block with the button that was tapped. One
    /// given by a swipe stands in the last block with buttons of its card, else in the card's head.
    private func showsHeldAnswer(_ held: PluginScreenHeldAnswer, item: String, in section: PluginScreenPage.Section) -> Bool {
        let inBlock = [item] + (blocks[item] ?? []).map(\.id)
        guard section.card == true, held.row == section.head?.id else { return inBlock.contains(held.row) }
        let buttons = section.rows.last { isMeantButton($0, in: section) && !footIds.contains($0.id) }?.id
        return buttons.map(inBlock.contains) ?? (section.head?.id == item)
    }

    func configureBlock(_ cell: SidebarListCell, item: String, palette: ThemePalette) {
        guard let (row, section) = section(of: item) else { return }
        let style = SettingsStyle.current
        let isLarge = drawsLargeText
        let width = blockWidth
        let id = identifier(row.id, in: section.id)
        let isHead = section.head?.id == item
        var controls: [UIControl] = []
        /// What VoiceOver reaches after the head besides the controls.
        var spoken: [UIView] = []
        var parts: [(view: UIView, gap: CGFloat)] = []
        var words: (() -> UIView)?
        if isHead {
            ListScreen.buttonRow(
                cell, identifier: id, label: row.title, value: itemValue(row, at: Date()), contextMenu: rowMenu(for: row.id)
            ) { [weak self] in self?.openItem(row) }
            cell.element.accessibilityCustomActions = itemAccessibilityActions(row, section: section.id)
            let from = row.from
            let icon = from?.symbol.flatMap { UIImage(systemName: $0) }
            let placeIcon = from?.place.map { _ in ServerPlaceRows.image(from?.placeIcon, symbol: nil, assets: connection?.iconAssetCache, style: .footnote) }
            words = {
                PageCardView.words(
                    source: from.map { PageCardView.source($0.title, icon: icon, place: $0.place, placeIcon: placeIcon, style: style) },
                    sign: PageCardState(word: row.state).map { PageCardView.sign($0, palette: palette) },
                    time: PluginScreenElapsedLabel(row, color: style.value),
                    headline: row.title ?? "", reason: row.subtitle, isLarge: isLarge, style: style
                )
            }
            if !row.detailRows.isEmpty {
                let fold = PageCardView.fold(isOpen: expanded.contains(row.id), identifier: "\(id).detail", style: style) { [weak self] in
                    self?.toggleDetail(row.id)
                }
                controls.append(fold)
                parts.append((fold, 0))
            }
        } else {
            ListScreen.staticRow(cell)
        }
        let inside = blocks[item] ?? []
        let details = Set(row.detailRows.map(\.id))
        for line in inside where details.contains(line.id) {
            parts.append((detailView(line, in: section.id, isLarge: isLarge, style: style, palette: palette), 6))
        }
        if let files = artifactsView(of: row, width: width, identifier: id) {
            files.removeFromSuperview()
            controls += files.controls
            parts.append((files, 12))
        }
        // The card's own words between its head and its buttons.
        let rest = (isHead ? [] : [row]) + inside.filter { !details.contains($0.id) }
        var buttons: [PluginScreenRow] = []
        var reasons: [String: String] = [:]
        for line in rest {
            if line.kind == "button" || opensApproval(line) {
                buttons.append(line)
            } else if let last = buttons.last, reasons[last.id] == nil, line.style == "footnote" {
                reasons[last.id] = line.text
            } else {
                parts.append((detailView(line, in: section.id, isLarge: isLarge, style: style, palette: palette), 10))
            }
        }
        if let held = heldAnswer(in: section.id), showsHeldAnswer(held, item: item, in: section) {
            let undo = undoView(held, on: .content, style: style)
            controls += [undo.undoButton].compactMap(\.self)
            spoken.append(undo.wordsLabel)
            parts.append((undo, PageCardView.buttonGap))
        } else if !buttons.isEmpty {
            let row = PageButtonsView(
                PageButton.withOneMain(buttons.map { pageButton($0, section: section.id, reason: reasons[$0.id]) }),
                on: .content, width: width, isLarge: isLarge, style: style
            )
            controls += row.controls
            // The fold's own height is room enough before them.
            parts.append((row, parts.last?.view is UIButton && !isLarge ? 4 : PageCardView.buttonGap))
        }
        if isHead {
            cell.trailingControls = controls
            cell.accessibilityElements = [cell.element] + spoken + controls
        }
        var insets = isHead || section.card == true ? PageCardView.insets : .init(top: 4, leading: 0, bottom: 4, trailing: 0)
        if isHead, wordsFollowHead(section) != nil { insets.bottom = PageCardView.lineGap }
        cell.contentConfiguration = ControlViewContent(insets: insets) {
            let stack = ControlRowViews.stack([], spacing: 0)
            if let words { stack.addArrangedSubview(words()) }
            for (view, gap) in parts {
                if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(gap, after: last) }
                stack.addArrangedSubview(view)
            }
            return stack
        }
    }

    /// A folded fact or a line of words inside a card.
    private func detailView(
        _ row: PluginScreenRow, in section: String, isLarge: Bool, style: SettingsStyle, palette: ThemePalette
    ) -> UIView {
        let view: UIView
        if row.kind == "value" {
            view = PageCardView.fact(row.label ?? "", row.stringValue ?? "", isLarge: isLarge, style: style)
        } else {
            let isMono = row.mono == true
            let label = ControlRowViews.label(
                row.text, style: row.style == "footnote" ? .footnote : .body,
                color: PluginScreenStyle.tone(row.tone, palette: palette) ?? (isMono ? palette.ui.toolOutput : style.title)
            )
            if isMono { label.font = .scaledMonospaced(row.style == "footnote" ? .footnote : .body) }
            view = label
        }
        view.accessibilityIdentifier = identifier(row.id, in: section)
        return view
    }

    /// Whether the text `row` names a request this device can approve on this server: a button then stands in its place.
    private func opensApproval(_ row: PluginScreenRow) -> Bool {
        drawnKind(row) == "text" && row.approval != nil && connection?.takesRequestApprovals == true
    }

    func pageButton(_ row: PluginScreenRow, section: String, reason: String? = nil) -> PageButton {
        if opensApproval(row), let request = row.approval {
            return PageButton(
                title: String(localized: "Review Request"), meaning: .normal, isEnabled: heldAnswer(in: section) == nil,
                identifier: identifier(row.id, in: section)
            ) { [weak self] in self?.open(approval: request, from: row.id, in: section) }
        }
        return PageButton(
            title: row.title ?? "", image: row.symbol.flatMap { UIImage(systemName: $0) },
            meaning: PageButtonMeaning(word: row.meaning, isDestructive: row.role == "destructive"),
            isEnabled: row.disabled != true && heldAnswer(in: section) == nil, isPending: pending.contains(row.id),
            identifier: identifier(row.id, in: section), reason: reason
        ) { [weak self] in self?.tapButton(row, section: section) }
    }

    // MARK: - Heading

    /// The formatted words right under a card's head, by id: they read as its next lines.
    func wordsFollowHead(_ section: PluginScreenPage.Section) -> String? {
        guard section.head != nil, let next = section.rows.dropFirst().first, drawnKind(next) == "markdown" else { return nil }
        return next.id
    }

    func followsHead(_ row: PluginScreenRow, in section: String) -> Bool {
        content?.sections.first { $0.id == section }.flatMap(wordsFollowHead) == row.id
    }

    /// On a page about one thing, what its headline opens (the chat that asks) as a button in the bar too.
    func headlineButton() -> UIBarButtonItem? {
        guard let content, content.foot != nil, content.state == nil, let head = content.sections.first?.head, head.link != nil, head.gone != true,
              let from = head.from, let symbol = from.symbol else { return nil }
        let button = barButtons["\u{1}headline"] ?? UIBarButtonItem()
        barButtons["\u{1}headline"] = button
        button.primaryAction = UIAction(title: from.title, image: UIImage(systemName: symbol)) { [weak self] _ in self?.openItem(head) }
        button.accessibilityLabel = String(localized: "Open \(from.title)")
        button.accessibilityIdentifier = "screen.\(entry).\(page).headline"
        return button
    }

    /// On a page about one thing, a head alone that has no state is the page's headline, on the page itself.
    func isPageHeadline(_ section: PluginScreenPage.Section) -> Bool {
        content?.foot != nil && section.rows.count == 1 && section.head?.state == nil && section.head != nil
    }

    /// The page's note as the heading of its first card, with how many things it speaks of.
    func noteHeading(of section: PluginScreenPage.Section) -> (title: String, count: Int)? {
        guard let note = content?.note, let count = content?.noteCount, !isScopedChatLocked,
              content?.sections.first(where: { $0.card == true })?.id == section.id else { return nil }
        return (note, count)
    }

    /// The note heads the first card rather than the page.
    var noteHeadsCards: Bool { content?.noteCount != nil && content?.sections.contains { $0.card == true } == true }

    // MARK: - Foot

    /// The rows that float over the page's end now. At an accessibility text size they stand in the page: two
    /// floating ones would hide what is read.
    var footIds: Set<String> {
        floatsFoot ? Set(content?.foot ?? []) : []
    }

    var floatsFoot: Bool {
        guard let content, content.foot != nil, content.state == nil else { return false }
        return !drawsLargeText && !isScopedChatLocked && editOrder == nil
    }

    func updateFoot() {
        let rows = floatsFoot ? (content?.foot ?? []).compactMap(locate) : []
        let submit = floatsFoot ? content?.submit : nil
        let held = heldInFoot
        let style = SettingsStyle.current
        let key = AnyHashable([
            AnyHashable(rows.map(\.row)), AnyHashable(rows.map { pending.contains($0.row.id) }), AnyHashable(rows.map { heldAnswer(in: $0.section) != nil }),
            AnyHashable(submit?.title), AnyHashable(submit.map { pending.contains($0.action) }), AnyHashable(requirementsMet && self.held[Self.pageScope] == nil),
            AnyHashable(held?.title), AnyHashable(held?.isSent), AnyHashable(view.bounds.width), AnyHashable(ThemeRuntimeState.currentThemeID()),
        ])
        guard key != footKey else { return }
        footKey = key
        guard !rows.isEmpty || submit != nil else {
            foot?.show(nil)
            return
        }
        let foot = foot ?? PageFootView()
        if self.foot == nil {
            self.foot = foot
            foot.install(in: view, over: collectionView)
        }
        if let held { return foot.show(undoView(held, on: .floating, style: style)) }
        var buttons = rows.map { pageButton($0.row, section: $0.section) }
        if let submit {
            buttons.insert(PageButton(
                title: submit.title, image: submit.symbol.flatMap { UIImage(systemName: $0) }, meaning: .main,
                isEnabled: requirementsMet && self.held[Self.pageScope] == nil, isPending: pending.contains(submit.action),
                identifier: "screen.\(entry).\(page).submit"
            ) { [weak self] in self?.submit() }, at: 0)
        }
        foot.show(PageButtonsView(
            PageButton.withOneMain(buttons), on: .floating, width: view.bounds.width - PageFootView.margin * 2, isLarge: false, style: style
        ))
    }

    // MARK: - Choice in sight

    /// What is picked of a choice: in a form's draft, else as the server has it.
    func picks(of row: PluginScreenRow) -> Set<String> {
        guard row.several == true else {
            let picked = choice(of: row)
            return picked.isEmpty ? [] : [picked]
        }
        return Set((row.options ?? []).map(\.value).filter { value in
            draft[value].map { $0 == .bool(true) } ?? (row.pickedValues?.contains(value) == true)
        })
    }

    /// A tap on an option in sight. One of several is a switch; the picked one of a single choice is taken back
    /// where the page has a value for none.
    private func pick(_ value: String, of row: PluginScreenRow) {
        let isPicked = picks(of: row).contains(value)
        guard row.several == true else {
            if isPicked, row.options?.contains(where: \.value.isEmpty) != true { return }
            AppHaptics.selectionChanged()
            return change(row.id, to: .string(isPicked ? "" : value))
        }
        AppHaptics.selectionChanged()
        if isForm {
            draft[value] = .bool(!isPicked)
            setNeedsUpdateProperties()
        } else if let action = row.action, let section = locate(row.id)?.section {
            act(action, row: row.id, section: section, values: [PluginScreenValue(field: value, value: .bool(!isPicked))])
        }
    }

    /// A choice whose options are all in sight (`open`): a mark, a reason and a picture each.
    func configureOpenChoice(_ cell: SidebarListCell, _ row: PluginScreenRow, section: String) {
        ListScreen.staticRow(cell, identifier: identifier(row.id, in: section))
        let options = row.options ?? []
        let list = openChoices[row.id] ?? AskOptionListView(density: .expanded)
        openChoices[row.id] = list
        let offered = options.reduce(into: [String: PluginScreenRow.Artifact]()) { $0[$1.value] = $1.file }
        // A locked chat's pictures stay behind its lock here too.
        let locked = offered.values.first(where: isLocked)
        let files = locked == nil ? offered : [:]
        // Off a card its answers are as wide as the cards around them, each a card of its own.
        let isBare = content?.sections.first { $0.id == section }.map { !onCard(section, page: $0) } ?? false
        list.surface = isBare ? SettingsStyle.current.card : nil
        list.apply(
            question: AskQuestion(
                id: row.id, question: row.label ?? "",
                options: options.filter { !$0.value.isEmpty }.map {
                    AskOption(value: $0.value, label: $0.title, recommended: $0.recommended == true, file: files[$0.value]?.shared, why: $0.why)
                },
                multiSelect: row.several == true
            ),
            picks: picks(of: row), style: .pick, colors: ComposerThemeColors(palette: palette),
            // One question's files come from one place.
            access: files.values.first.map(access(to:)) ?? .empty,
            isEnabled: row.disabled != true && !pending.contains(row.id)
        )
        list.onTap = { [weak self] option in
            guard let self, let row = locate(row.id)?.row else { return }
            pick(option.value, of: row)
        }
        list.onOpen = { [weak self] option in files[option.value].map { self?.open($0, of: row.id) } }
        list.fit(width: blockWidth + (isBare ? 32 : 0))
        let unlock = locked.map { unlockButton(for: $0, identifier: "\(identifier(row.id, in: section)).unlock") }
        cell.contentConfiguration = ControlViewContent(insets: PageCardView.insets, followsLayoutMargins: !isBare) {
            // A host of its own, since the cell pins what it is given and the list view outlives it.
            list.removeFromSuperview()
            return ControlRowViews.stack([unlock, list].compactMap(\.self), spacing: 10)
        }
    }
}
