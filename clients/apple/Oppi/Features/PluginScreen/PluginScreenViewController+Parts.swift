import UIKit

// How a section of a plugin page goes on past what it shows first (`PluginScreenPage.Section.More`): the
// rest of the page's own rows, then the parts on pages after it. Each part is watched by itself while the
// page is on screen and drawn as if its rows were the page's own.
extension PluginScreenViewController {
    /// The row that ends a section with more to show.
    enum More: Hashable {
        /// The page holds the rest.
        case rest(title: String)
        /// The page named `page` holds the next ones.
        case part(title: String, page: String)
        case loading
        case failed(page: String)
        /// All of it shows, more than the first rows.
        case less
    }

    func more(in section: PluginScreenPage.Section) -> More? {
        guard let more = section.more, !isSearching, editOrder == nil else { return nil }
        if waitingRows(of: section) > 0 { return .rest(title: more.title) }
        guard let page = more.page else { return more.after.map { $0 < section.rows.count } == true ? .less : nil }
        guard let part = parts[page] else { return .part(title: more.title, page: page) }
        return part.end == nil ? .loading : .failed(page: page)
    }

    /// How many of `section`'s last rows wait until the person asks: none in a search, and none in Edit,
    /// which moves any of them.
    func waitingRows(of section: PluginScreenPage.Section) -> Int {
        guard let after = section.more?.after, !showsAll.contains(section.id), !isSearching, editOrder == nil else { return 0 }
        return max(0, section.rows.count - after)
    }

    /// The section whose `more` row `item` is.
    func moreSection(_ item: String) -> PluginScreenPage.Section? {
        guard item.hasPrefix(Self.moreRow) else { return nil }
        return content?.sections.first { Self.moreRow + $0.id == item }
    }

    func configureMore(_ cell: SidebarListCell, _ section: PluginScreenPage.Section, palette: ThemePalette) {
        let more = more(in: section)
        let title = switch more {
        case .rest(let title), .part(let title, _): title
        case .failed: String(localized: "Couldn\u{2019}t load more. Tap to try again.")
        case .less: String(localized: "Show less")
        case .loading, nil: String(localized: "Loading\u{2026}")
        }
        let id = identifier("more", in: section.id)
        ListScreen.buttonRow(cell, identifier: id, label: title, enabled: more != .loading) { [weak self] in
            guard let self else { return }
            switch more {
            case .rest: showsAll.insert(section.id)
            case .less:
                // To the first rows, which stay: the end the person tapped goes.
                if let first = section.rows.first, let top = indexPath(for: first.id) {
                    collectionView.scrollToItem(at: top, at: .centeredVertically, animated: false)
                }
                showsAll.remove(section.id)
            case .part(_, let page):
                guard let connection else { return }
                parts[page] = ScreenWatch(entry: entry, scope: scope, page: page, draws: { _ in PluginScreens.draws }, connection: connection)
            case .failed(let page): parts[page]?.retry()
            case .loading, nil: break
            }
        }
        var content = UIListContentConfiguration.cell()
        content.text = title
        content.textProperties.font = .scaled(.subheadline)
        content.textProperties.color = more == .loading ? palette.comment : palette.blue
        cell.contentConfiguration = content
    }

    /// Keeps the parts watched while the page shows, and draws what came and what a lock covers or gives back.
    func followParts() {
        guard !parts.isEmpty || !locks.covers.isEmpty || scopedLocks.mayLockUnknownScope else { return }
        if isShowing { for part in parts.values { part.resume() } }
        redraw()
    }

    /// `page` with the rows of its sections' parts, each following the part before it. A row that is on
    /// two of them, as one moves up, stands on the first; the list has each id once, a detail or count row's too.
    func withParts(_ page: PluginScreenPage?) -> PluginScreenPage? {
        guard var page, !parts.isEmpty else { return page }
        var ids = Set(page.sections.flatMap(\.rows).flatMap { [$0] + $0.innerRows }.map(\.id))
        var asked: Set<String> = []
        for index in page.sections.indices {
            let id = page.sections[index].id
            while let more = page.sections[index].more, let next = more.page, asked.insert(next).inserted,
                  let part = parts[next]?.value?.sections.first(where: { $0.id == id }) {
                for var row in part.rows where ids.insert(row.id).inserted {
                    row.detail?.removeAll { !ids.insert($0.id).inserted }
                    if var counts = row.counts {
                        for ci in counts.indices {
                            counts[ci].rows?.removeAll { !ids.insert($0.id).inserted }
                        }
                        row.counts = counts
                    }
                    page.sections[index].rows.append(row)
                }
                page.sections[index].footer = part.footer
                page.sections[index].more = .init(after: more.after, title: part.more?.title ?? more.title, page: part.more?.page)
            }
        }
        return page
    }

    /// The part whose row `row` is, or whose detail/count row, which its actions go to; nil for one of the page's own.
    func part(holding row: String) -> ScreenWatch<PluginScreenPage>? {
        func holds(_ page: PluginScreenPage?) -> Bool {
            page?.sections.contains { $0.rows.contains { $0.id == row || $0.innerRows.contains { $0.id == row } } } == true
        }
        return holds(own) ? nil : parts.values.first { holds($0.value) }
    }

    // MARK: - Rows by id

    /// Where a page's rows stand, by id. Each pass looks every row up, so a scan for each would cost the
    /// square of the page's length.
    struct RowIndex {
        fileprivate enum Inner {
            case detail(Int)
            case count(count: Int, row: Int)
        }

        fileprivate var rows: [String: (section: Int, row: Int, inner: Inner?)] = [:]
        /// The sections where an item has an action, by id.
        private(set) var withActions: Set<String> = []
        private(set) var hasSessions = false

        fileprivate init(_ page: PluginScreenPage?) {
            for (number, section) in (page?.sections ?? []).enumerated() {
                for (at, row) in section.rows.enumerated() {
                    rows[row.id] = (number, at, nil)
                    for (inner, detail) in row.detailRows.enumerated() {
                        rows[detail.id] = (number, at, .detail(inner))
                        if detail.drawsAsItself, detail.trailingAction != nil { withActions.insert(section.id) }
                    }
                    if row.drawsAsItself, row.kind == "counts", let counts = row.counts {
                        for (ci, count) in counts.enumerated() {
                            for (ri, item) in (count.rows ?? []).enumerated() {
                                rows[item.id] = (number, at, .count(count: ci, row: ri))
                                if item.drawsAsItself, item.trailingAction != nil { withActions.insert(section.id) }
                            }
                        }
                    }
                    if row.drawsAsItself, row.trailingAction != nil { withActions.insert(section.id) }
                    if row.kind == "session" { hasSessions = true }
                }
            }
        }
    }

    var rowPlaces: RowIndex {
        if let rowIndex { return rowIndex }
        let made = RowIndex(content)
        rowIndex = made
        return made
    }

    /// The row with `id` on the page now, an item's detail rows and a counts row's items included,
    /// and its section's id: in Edit, the section it was dragged to.
    func locate(_ id: String) -> (row: PluginScreenRow, section: String)? {
        guard let at = rowPlaces.rows[id], let section = content?.sections[at.section] else { return nil }
        switch at.inner {
        case .detail(let detail):
            return (section.rows[at.row].detailRows[detail], section.id)
        case let .count(count, row):
            guard let item = section.rows[at.row].counts?[count].rows?[row] else { return nil }
            return (item, section.id)
        case nil:
            return (section.rows[at.row], (editOrder ?? sentOrder)?.section(of: id) ?? section.id)
        }
    }

    /// The item whose detail holds the row `id`, if it is a detail row.
    func parent(of id: String) -> PluginScreenRow? {
        guard let at = rowPlaces.rows[id], case .detail = at.inner else { return nil }
        return content?.sections[at.section].rows[at.row]
    }
}
