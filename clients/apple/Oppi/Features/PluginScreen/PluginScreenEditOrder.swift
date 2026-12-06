import Foundation

/// Edit's order of a page's reorderable sections (`PluginScreenPage.Section.reorderable`): each
/// such section's item ids, as the person arranges them by dragging, and what Done sends the
/// page's edit action: the sections whose items changed, each with all of its items in order.
struct PluginScreenEditOrder: Equatable {
    /// Item ids by section id, for the page's reorderable sections only.
    private(set) var sections: [String: [String]]

    /// The page's own order. A section id the page lists twice keeps its first section's items, as
    /// the list shows that one (`ListScreenController`).
    init(_ page: PluginScreenPage) {
        sections = [String: [String]](
            page.sections.filter { $0.reorderable == true }.map { section in
                (section.id, section.rows.filter { $0.kind == "item" }.map(\.id))
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Whether Edit moves items in `section`.
    func moves(_ section: String) -> Bool { sections[section] != nil }

    /// The section an item is in now, if Edit moves it.
    func section(of item: String) -> String? {
        sections.first { $0.value.contains(item) }?.key
    }

    /// The order after a drag, read from the list as it ends: each reorderable section's ids as
    /// the list shows them, any other id (a failure line, a drop placeholder) left out.
    mutating func take(_ shown: [(section: String, items: [String])]) {
        let known = Set(sections.values.joined())
        for (section, items) in shown where sections[section] != nil {
            sections[section] = items.filter(known.contains)
        }
    }

    /// The items `section` shows: this order's, then any the page gained meanwhile, in its order;
    /// an item the page lost is gone.
    func items(in section: PluginScreenPage.Section, of page: PluginScreenPage) -> [String] {
        guard let ordered = sections[section.id] else { return section.rows.map(\.id) }
        let onPage = Set(page.sections.filter { $0.reorderable == true }.flatMap(\.rows).map(\.id))
        let placed = Set(sections.values.joined())
        return ordered.filter(onPage.contains) + section.rows.map(\.id).filter { !placed.contains($0) }
    }

    /// What Done sends: each section, in the page's order, whose items differ from the page's.
    func changes(from page: PluginScreenPage) -> [PluginScreenOrder] {
        let before = Self(page)
        return page.sections.compactMap { section in
            guard let items = sections[section.id], items != before.sections[section.id] else { return nil }
            return PluginScreenOrder(section: section.id, items: items)
        }
    }
}
