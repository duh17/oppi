import UIKit

// What a plugin page shows of a chat, a project or a server that is locked on this device: its name, a lock
// and Unlock. The page the screen draws (`content`) has it so already (`covered(_:)`), so nothing that reads
// a row, its menus, a search and VoiceOver among them, comes by more. What a row is about is what its link
// opens, or its `home`.
extension PluginScreenViewController {
    struct Cover {
        let target: ScopedLockTarget
        /// The one row it stands for, which opens once unlocked, as in the app's own lists; nil for a card or a
        /// page, which then shows.
        let row: PluginScreenRow?
        /// What the row or the card links.
        let link: String?
    }

    struct Locks {
        /// What the page was opened from, else what it is of beside its project: its lock holds the whole page.
        var about: ScopedLockTarget?
        /// The project the page is of, which its holder knows.
        var place: String?
        /// The confirmation the page asked last.
        weak var confirmation: UIViewController?
        /// By the row that stands there now.
        var covers: [String: Cover] = [:]
        /// The projects of the chats the page names, where it says them.
        var homes: [String: String] = [:]
    }

    // MARK: - What a row is about

    /// The chat a chat's own page is of (`session:<id>`).
    private var ownChat: String? { scope.hasPrefix("session:") ? String(scope.dropFirst("session:".count)) : nil }
    private var ownProject: String? { scope.hasPrefix("workspace:") ? String(scope.dropFirst("workspace:".count)) : locks.place }
    /// What one unlock of something nobody can place opens: this server's page, with what was opened from it.
    private var surface: String { locks.about?.unplacedIn ?? "\(scopedServerId ?? "").\(entry).\(scope).\(shownPage)" }

    /// The locks of what `row` names, any of which holds it: what its link opens, and its `home`. Nil for one
    /// that names nothing with a lock. A session's row keeps its own (`sessionLock(_:)`), as in the app's lists.
    func lockTarget(of row: PluginScreenRow) -> ScopedLockTarget? {
        guard row.kind == "item", let here = scopedServerId else { return nil }
        let home = row.home
        var named: [ScopedLockTarget] = []
        if let url = row.link.flatMap(URL.init(string:)), case .success(let link)? = PaneLinkCodec.decode(url) {
            let server = link.server.map(serverId(named:)) ?? here
            let linked = lockTarget(of: link.route, on: server, home: home)
            // What the row says of a thing is enough until its server says it.
            if !linked.isHomeUnknown || home == nil { named.append(linked) }
        }
        if let session = home?.session { named.append(lockTarget(ofChat: session, on: here, home: home)) }
        for workspace in [home?.workspace, row.place].compactMap(\.self) {
            named.append(.workspace(serverId: here, workspaceId: workspace))
        }
        if named.isEmpty {
            // It is about a project and doesn't say which.
            if home == nil, row.from?.place == nil || ownChat != nil { return nil }
            if home == nil, let ownProject { return .workspace(serverId: here, workspaceId: ownProject) }
            return scopedLocks.contentTarget(serverId: here, sessionId: row.id, unplacedIn: surface)
        }
        var target = named.removeFirst()
        target.others = named.filter { $0 != target }
        return target
    }

    /// The paired server a link names, by either way to write its fingerprint.
    private func serverId(named fingerprint: String) -> String {
        ([scopedServerId].compactMap(\.self) + coordinator.serverStore.servers.map(\.id))
            .first { WorkspaceDeepLink.fingerprintsMatch($0, fingerprint) } ?? fingerprint
    }

    private func lockTarget(of route: PaneRoute, on server: String, home: ServerThing.Home?) -> ScopedLockTarget {
        var route = route
        // A thread is named by its first chat.
        if case .thread(let id) = route { route = .session(id) }
        let target = PaneEntries.lockTarget(PaneStackEntry(serverId: server, route: route), locks: scopedLocks)
        if case .thing = route { return target }
        return target.sessionId.map { lockTarget(ofChat: $0, on: server, home: home) } ?? target
    }

    /// The lock of chat `id`. Where this device lists it, that says where it is; else its row does, else the
    /// page it stands on. One nobody can place counts as locked while anything on its server is.
    func lockTarget(ofChat id: String, on server: String, home: ServerThing.Home?) -> ScopedLockTarget {
        func target(in workspace: String?, unplacedIn surface: String? = nil) -> ScopedLockTarget {
            scopedLocks.contentTarget(serverId: server, sessionId: id, workspaceId: workspace, unplacedIn: surface)
        }
        guard server == scopedServerId else { return target(in: nil, unplacedIn: surface) }
        if let workspace = home?.workspace { return target(in: workspace) }
        if let ownChat, home == nil || home?.session == ownChat {
            return target(in: scopedLocks.sessionLookup(server, ownChat)?.workspaceId)
        }
        if home == nil, let ownProject { return target(in: ownProject) }
        let isPlaced = home?.session.flatMap { scopedLocks.sessionLookup(server, $0) } != nil
        return target(in: nil, unplacedIn: isPlaced ? nil : surface)
    }

    /// The one thing `section` is about: a card, or rows of which only the first names something.
    private func subject(of section: PluginScreenPage.Section) -> ScopedLockTarget? {
        guard section.layout == nil, let lead = section.rows.first, let target = lockTarget(of: lead) else { return nil }
        if section.card == true { return target }
        let others = section.rows.dropFirst()
        return others.isEmpty || others.contains(where: standsAlone) ? nil : target
    }

    private func standsAlone(_ row: PluginScreenRow) -> Bool {
        ["session", "counts"].contains(row.kind) || row.home != nil || (row.link ?? row.url ?? row.file ?? row.place) != nil
    }

    /// What holds the whole page whatever it says, and every page opened from it: what it was opened from, and the
    /// project it is of, else its server. A chat's own page says names alone behind its chat's lock.
    private var holders: [ScopedLockTarget] {
        let own = scopedServerId.flatMap { here in
            ownProject.map { .workspace(serverId: here, workspaceId: $0) } ?? (ownChat == nil ? ScopedLockTarget.server(here) : nil)
        }
        return [locks.about, own].compactMap(\.self)
    }

    /// The one thing `page` is about by what it says: the head of a form or a page with a foot. A chat's own page
    /// with cards says more of it than names.
    private func subject(of page: PluginScreenPage) -> ScopedLockTarget? {
        if page.foot != nil || page.submit != nil, let target = page.sections.first?.head.flatMap(lockTarget(of:)) { return target }
        return page.sections.contains { $0.card == true } ? scopedChatLockTarget : nil
    }

    /// The locks of what an act on `row`, or in `section`, is about, any of which holds it, the page's own too, and
    /// so the locks of a page opened from there.
    func lockTarget(ofRow row: String?, in section: String? = nil) -> ScopedLockTarget? {
        .joined([named(byRow: row, in: section)] + holders + [scopedChatLockTarget])
    }

    /// What `row` or `section` is about by the page as the server sent it.
    private func named(byRow row: String?, in section: String?) -> ScopedLockTarget? {
        guard let page = withParts(own) else { return nil }
        if let target = subject(of: page) { return target }
        for each in page.sections {
            guard let row else {
                if each.id == section { return subject(of: each) }
                continue
            }
            for outer in each.rows {
                let inner = outer.innerRows.first { $0.id == row }
                guard inner != nil || outer.id == row else { continue }
                return subject(of: each) ?? inner.flatMap(lockTarget(of:)) ?? lockTarget(of: outer)
            }
        }
        return nil
    }

    /// Runs `action`, on `row` or in `section`, once what it is about is unlocked: a question asked before the
    /// lock fell is still answered after it.
    func whenUnlocked(_ row: String?, in section: String?, _ action: @escaping @MainActor () -> Void) {
        guard let target = lockTarget(ofRow: row, in: section) else { return action() }
        if scopedLocks.gate(target, onUnlock: { [weak self] in
            self?.redraw()
            action()
        }) { action() }
    }

    // MARK: - Covers

    /// The page as the locks have it now. Read in each pass, so a lock and an unlock both show at once.
    func redraw() {
        let covered = Set(locks.covers.keys)
        let next = self.covered(withParts(own))
        // A field keeps no keyboard under the cover: what was typed waits in the draft, and it has it again after.
        if locks.covers[Self.lockedRow] != nil, !covered.contains(Self.lockedRow) { viewIfLoaded?.endEditing(true) }
        if next != content { content = next }
        // What the page asked about something covered now. Anything else over it is not the page's to close.
        if !covered.isSuperset(of: locks.covers.keys), let confirmation = locks.confirmation { Router.dismiss(confirmation) }
    }

    /// `page` with a name in the place of whatever a lock holds.
    func covered(_ page: PluginScreenPage?) -> PluginScreenPage? {
        locks.covers = [:]
        locks.homes = [:]
        guard var page, scopedLocks.mayLockUnknownScope else { return page }
        for row in page.sections.flatMap(\.rows) {
            if let session = row.home?.session, let workspace = row.home?.workspace { locks.homes[session] = workspace }
        }
        let whole = holders + [subject(of: page)].compactMap(\.self)
        if let closed = whole.first(where: scopedLocks.isLocked), let all = ScopedLockTarget.joined([closed] + whole) {
            let row = cover(Self.lockedRow, all, link: nil)
            page.title = row.title ?? ""
            (page.note, page.noteCount, page.summary, page.state, page.search) = (nil, nil, nil, nil, nil)
            (page.switcher, page.edit, page.bar, page.submit, page.foot, page.fallback) = (nil, nil, nil, nil, nil, nil)
            page.sections = [.init(id: Self.lockedSection, rows: [row])]
            return page
        }
        // A locked chat's own view keeps the names of what it lists (`redactingDetails()`): they are all it shows.
        if isScopedChatLocked { return page }
        for index in page.sections.indices { cover(&page.sections[index]) }
        return page
    }

    private func cover(_ section: inout PluginScreenPage.Section) {
        if let subject = subject(of: section), scopedLocks.isLocked(subject) {
            section.rows = [cover(section.rows[0].id, subject, link: section.rows[0].link)]
            (section.header, section.namesHost, section.footer, section.more, section.collapsed) = (nil, nil, nil, nil, nil)
            return
        }
        for index in section.rows.indices { cover(&section.rows[index]) }
    }

    private func cover(_ row: inout PluginScreenRow) {
        if let target = lockTarget(of: row), scopedLocks.isLocked(target) {
            row = cover(row.id, target, for: row, link: row.link)
            return
        }
        if var detail = row.detail {
            for index in detail.indices { cover(&detail[index]) }
            row.detail = detail
        }
        if var counts = row.counts {
            for count in counts.indices {
                guard var rows = counts[count].rows else { continue }
                for index in rows.indices { cover(&rows[index]) }
                counts[count].rows = rows
            }
            row.counts = counts
        }
    }

    private func cover(_ id: String, _ target: ScopedLockTarget, for row: PluginScreenRow? = nil, link: String?) -> PluginScreenRow {
        locks.covers[id] = Cover(target: target, row: row, link: link)
        return PluginScreenRow(coveredId: id, name: name(of: target), symbol: IconRole.statusSignIn.appleName)
    }

    /// The name this device has for what is locked, never a word of the page: the chat's, else its project's.
    /// One nobody can place has none.
    private func name(of target: ScopedLockTarget) -> String {
        if scopedLocks.isUnplaced(target) { return String(localized: "Session") }
        if let session = target.sessionId.flatMap({ scopedLocks.sessionLookup(target.serverId, $0) }) { return session.displayTitle }
        if target.serverId == connection?.currentServerId,
           let workspace = connection?.workspaceStore.workspaces.first(where: { $0.id == target.workspaceId }) { return workspace.name }
        if target.scope == .server(serverId: target.serverId), let server = coordinator.serverStore.server(for: target.serverId) { return server.name }
        return target.sessionId == nil ? String(localized: "Locked") : String(localized: "Session")
    }

    /// Whether a lock hides something of `section`: then what an act there came to stays hidden too.
    func isCovered(_ section: PluginScreenPage.Section) -> Bool {
        section.rows.contains { locks.covers[$0.id] != nil }
    }

    /// Asks for the unlock of what stands covered at `item`; then the page shows it, and one row opens.
    func uncover(_ item: String) {
        guard let cover = locks.covers[item] else { return }
        // Its server says whose lock holds a thing as it opens, and the opener asks for that one.
        if ([cover.target] + cover.target.others).contains(where: \.isHomeUnknown), let link = cover.link { return openLink(link) }
        let show: @MainActor () -> Void = { [weak self] in
            self?.redraw()
            if let row = cover.row { self?.openItem(row) }
        }
        if scopedLocks.gate(cover.target, onUnlock: show) { show() }
    }

    /// The name, the lock as the session lists draw it, and Unlock: one button.
    func configureCovered(_ cell: SidebarListCell, _ item: String, palette: ThemePalette) {
        guard let (row, section) = locate(item) else { return }
        let isUnplaced = locks.covers[item].map { scopedLocks.isUnplaced($0.target) } == true
        // The one unlock opens every such entry of the page.
        let unlock = isUnplaced ? String(localized: "Unlock These") : String(localized: "Unlock")
        let why = isUnplaced ? String(localized: "Oppi can\u{2019}t tell which project this is from") : nil
        ListScreen.buttonRow(
            cell, identifier: item == Self.lockedRow ? "screen.\(entry).\(page).locked" : identifier(row.id, in: section),
            label: row.title, value: [ScopedLockState.locked.accessibilityWord, why].compactMap(\.self).joined(separator: ", "), hint: unlock
        ) { [weak self] in self?.uncover(item) }
        cell.contentConfiguration = ControlViewContent(insets: PluginScreenStyle.itemInsets) { [self] in
            let badge = UILabel()
            SessionRowText.setLockBadge(.locked, on: badge, color: palette.ui.comment, key: row.id)
            let word = ControlRowViews.label(unlock, style: .subheadline, color: palette.ui.blue, lines: 1)
            for label in [badge, word] {
                label.setContentHuggingPriority(.required, for: .horizontal)
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            var name: UIView = ControlRowViews.stack(
                [ControlRowViews.label(row.title, style: .body, color: palette.ui.fg, lines: drawsLargeText ? 0 : 2), badge],
                axis: .horizontal, spacing: 6, alignment: .center
            )
            if let why {
                let reason = ControlRowViews.label(why, style: .footnote, color: palette.ui.comment)
                reason.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                name = ControlRowViews.stack([name, reason], spacing: 2, alignment: .leading)
            }
            return Self.atLeastRowHeight(drawsLargeText
                ? ControlRowViews.stack([name, word], spacing: 6, alignment: .leading)
                : ControlRowViews.stack([name, ControlRowViews.spacer(), word], axis: .horizontal, spacing: 8, alignment: .center))
        }
    }
}
