import UIKit

// How a plugin page's section stands in the list (`PluginScreenViewController`): its card or the
// bare page, its table's lines and swipe actions, its fold, the header and footer it shows, and
// what a search leaves of it. Read from the section's own fields.
extension PluginScreenViewController {
    // MARK: - Table

    /// Whether a section's rows stand on a card (`PluginScreenStyle`): the host row, the page's
    /// state and failures, and any section with rows of its own, except one of only notes, tiles
    /// and documents, which stand on the page.
    func onCard(_ id: String, page: PluginScreenPage.Section?) -> Bool {
        if id == Self.noteSection { return false }
        guard let page else { return id != Self.updateSection }
        if page.card == true { return !isPageHeadline(page) }
        // Options in sight have outlines of their own.
        if page.rows.allSatisfy({ drawnKind($0) == "choice" && $0.open == true }), !page.rows.isEmpty { return false }
        return page.rows.contains { row in
            // Buttons that say what they mean stand on the page itself, outside a card.
            drawnKind(row) != "markdown" && !isNote(row, in: page.id) && !isMeantButton(row, in: page)
        }
    }

    /// A section as a table: Settings' inset-grouped list, its header and footer the system's
    /// around a card of its rows. Hairlines between items across the card, and an item's open
    /// detail ruled from its title.
    func tableSection(
        _ id: String, page: PluginScreenPage.Section?, environment: NSCollectionLayoutEnvironment, heading: Bool = false
    ) -> NSCollectionLayoutSection {
        var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        config.backgroundColor = .clear
        // Only a header with words: the host row's empty one would be a gap above its card. The
        // section whose line holds the holding surface's controls has one either way. A
        // collection's heading is its own (`heading`).
        config.headerMode = !heading && (page.flatMap(header(of:)) != nil || holdsTopTrailingControls(id)) ? .supplementary : .none
        config.footerMode = page.flatMap(footer(of:)) == nil ? .none : .supplementary
        config.itemSeparatorHandler = { [weak self] indexPath, configuration in
            var configuration = configuration
            guard let self else { return configuration }
            // The card's edge closes the section: no line above the first row, none under the last.
            configuration.topSeparatorVisibility = .hidden
            let last = indexPath.item == collectionView.numberOfItems(inSection: indexPath.section) - 1
            let item = dataSource?.itemIdentifier(for: indexPath)?.pageItem
            configuration.bottomSeparatorVisibility = last || (page.map { joinsNext(indexPath, in: $0) } ?? false) ? .hidden : .visible
            configuration.bottomSeparatorInsets = item.map(rulesFromTitle) == true
                ? UIListSeparatorConfiguration.automaticInsets : .zero
            return configuration
        }
        config.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
            guard let self, let item = dataSource?.itemIdentifier(for: indexPath)?.pageItem else { return nil }
            return trailingSwipeActions(for: item)
        }
        let section = NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
        // On a phone the cards of a page of sessions are wider: a name keeps the length it has in the app's own lists.
        if rowPlaces.hasSessions, environment.container.effectiveContentSize.width < 600 {
            section.contentInsets.leading = 8
            section.contentInsets.trailing = 8
        }
        return section
    }

    /// Whether the row under the one at `indexPath` belongs to it: a card is one thing, up to a row that opens
    /// something else, and buttons that say what they mean keep no lines between them.
    private func joinsNext(_ indexPath: IndexPath, in page: PluginScreenPage.Section) -> Bool {
        let next = dataSource?.itemIdentifier(for: IndexPath(item: indexPath.item + 1, section: indexPath.section))?.pageItem
        guard let next else { return false }
        return page.card == true ? locate(next)?.row.kind != "item" : isBlock(next)
    }

    /// Whether the line under `item` starts at its item's title (the row's own separator guide)
    /// rather than across the card: a detail row, and an item whose detail is open under it.
    private func rulesFromTitle(_ item: String) -> Bool {
        if parent(of: item) != nil { return true }
        guard let row = locate(item)?.row else { return false }
        return !openDetail(of: row).isEmpty
    }

    /// A footnote alone in its section is a note under the list, drawn bare like a footer.
    func isNote(_ row: PluginScreenRow, in section: String) -> Bool {
        drawnKind(row) == "text" && row.style == "footnote"
            && content?.sections.first { $0.id == section }?.rows.count == 1
    }

    /// Whether an item, session, or counts row matches the query; other rows stay.
    func matches(_ row: PluginScreenRow) -> Bool {
        if drawnKind(row) == "counts" { return !matchingCountRows(of: row).isEmpty }
        guard ["item", "session"].contains(row.kind) else { return true }
        let row = redactedForLock(row)
        let fields = [row.title, row.subtitle, row.status?.text, reason(of: row)].compactMap { $0 }
        return FuzzyMatch.matchesAny(query: query.trimmingCharacters(in: .whitespaces), fields: fields)
    }

    func shows(_ section: PluginScreenPage.Section) -> Bool {
        guard let when = section.when else { return true }
        return draft[when.field] == .string(when.is)
    }

    // MARK: - Folds

    /// Whether `section` is folded now: the person's choice on this device, else the server's. A
    /// section with no header has nothing to unfold it by, so it never folds.
    func isFolded(_ section: PluginScreenPage.Section) -> Bool {
        section.header != nil && (folds[section.id] ?? section.collapsed ?? false)
    }

    /// Whether `section` folds: one the server sent `collapsed`, either way, and every collection
    /// with a heading.
    func isFoldable(_ section: PluginScreenPage.Section) -> Bool {
        section.header != nil && (section.collapsed != nil || section.layout != nil)
    }

    /// Folds or unfolds `section`, and keeps the choice on this device.
    func setFolded(_ folded: Bool, section: String) {
        folds[section] = folded
        guard let server = connection?.currentServerId else { return }
        memory.setFolded(folded, section: section, server: server, entry: entry, scope: scope)
    }

    /// The fold of a section the server sent `collapsed`, either way; nil for any other.
    func fold(of section: PluginScreenPage.Section, folded: Bool) -> ListFold? {
        guard isFoldable(section) else { return nil }
        let id = section.id
        return ListFold(isFolded: folded, identifier: "screen.\(entry).\(page).\(id)") { [weak self] in
            self?.setFolded(!folded, section: id)
        }
    }

    /// The detail rows `row` shows under it: none until the person opens them, and none while locked.
    func openDetail(of row: PluginScreenRow) -> [PluginScreenRow] {
        !isScopedChatLocked && row.drawsAsItself && expanded.contains(row.id) ? row.detailRows : []
    }

    func toggleDetail(_ id: String) {
        guard !isScopedChatLocked else { return }
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }

    // MARK: - Header and footer

    /// The section's header, with this app's name for the server when it asks for it.
    func header(of section: PluginScreenPage.Section) -> String? {
        if let heading = noteHeading(of: section) { return heading.title }
        // A card says itself who it is from.
        if section.head?.from != nil, !isScopedChatLocked { return nil }
        guard section.namesHost == true, let name = hostServer?.name else { return section.header }
        return [section.header, name].compactMap { $0 }.joined(separator: " \u{00B7} ")
    }

    /// The chosen options' footers, then the section's own; none under a folded collection, nor
    /// while Edit's drop slot says what to do instead, nor before the section's end (`more`).
    func footer(of section: PluginScreenPage.Section) -> String? {
        if isScopedChatLocked { return nil }
        if section.layout != nil, isFolded(section) { return nil }
        if showsDropSlot(section) || ![nil, .less].contains(more(in: section)) { return nil }
        let chosen = section.rows.compactMap { row -> String? in
            guard row.kind == "choice", row.open != true else { return nil }
            let value = choice(of: row)
            return row.options?.first { $0.value == value }?.footer
        }
        let lines = chosen + [section.footer].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }
}
