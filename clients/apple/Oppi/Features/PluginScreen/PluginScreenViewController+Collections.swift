import UIKit

// A plugin page's collections (`PluginScreenPage.Section.layout`): sections of items drawn as
// tiles, as the Pinned screen draws pins (`PinTileView`, each a session card when its link is a
// chat this device has), or as rows; their headings (`PluginScreenSectionHeader`) and menus; and
// an item's context menu (`menu`). Everything here is read from the page's own fields: nothing
// knows which plugin draws it.

/// What one tile draws: a place, or a chat as the session lists draw it.
enum PluginScreenTileDrawing: Equatable {
    case tile(PinTileView.Content)
    case session(SessionListRowContent)
}

/// What a tile draws from, as a row's inputs (`ListScreenController.inputs(of:)`): its drawing,
/// and how the session lists draw a chat. Equal or not is all the list asks; the hash is one
/// bucket.
struct PluginScreenTileInputs: Hashable {
    let drawing: PluginScreenTileDrawing
    let display: SessionRowDisplay

    func hash(into hasher: inout Hasher) {}
}

extension PluginScreenViewController {
    // MARK: - Menus

    /// An item's own context menu (`menu`), with its pane-open links ahead of it; nil in Edit,
    /// while locked, or when the item has no menu (letting `ListScreenController` fall back to swipes).
    func itemContextMenu(for item: String) -> UIMenu? {
        guard editOrder == nil, !isScopedChatLocked else { return nil }
        guard let (row, section) = locate(item), drawnKind(row) == "item", let menu = row.menu, !menu.isEmpty else {
            return nil
        }
        let open = paneEntry(of: row) == nil ? [] : [
            UIDeferredMenuElement.uncached { [weak self] show in show(self?.linkOpenElements(row) ?? []) },
        ]
        return UIMenu(children: open + menuElements(menu, row: row.id, section: section, identifier: identifier(row.id, in: section)))
    }

    /// `entries` as menu elements: an action asks first when it has a confirmation, then sends
    /// `act` for `row` or for the header of `section` with the entry's values; a page opens; a
    /// group is a submenu, or a run set apart by separators.
    func menuElements(_ entries: [PluginScreenMenuEntry], row: String?, section: String, identifier: String) -> [UIMenuElement] {
        entries.map { entry -> UIMenuElement in
            switch entry {
            case let .action(action, values, checked):
                let destructive = action.role == "destructive"
                var attributes: UIMenuElement.Attributes = destructive ? .destructive : []
                if action.disabled == true || pending.contains(row ?? action.id) { attributes.insert(.disabled) }
                let element = UIAction(
                    title: action.title, image: action.symbol.flatMap { UIImage(systemName: $0) }, attributes: attributes,
                    state: checked ? .on : .off
                ) { [weak self] _ in
                    guard let self else { return }
                    ask(
                        question(before: action, on: row), destructive: destructive, identifier: "\(identifier).menu.\(action.id).confirm",
                        anchor: row.flatMap(indexPath(for:)).flatMap(collectionView.cellForItem(at:))
                    ) { [weak self] in
                        guard let row, action.undo == true else {
                            self?.act(action.id, row: row, section: section, values: values, sendsSection: row == nil)
                            return
                        }
                        self?.answer(action.id, title: action.title, undo: true, row: row, section: section, values: values)
                    }
                }
                element.accessibilityIdentifier = "\(identifier).menu.\(action.id)"
                return element
            case let .page(title, symbol, push, present):
                return UIAction(title: title, image: symbol.flatMap { UIImage(systemName: $0) }) { [weak self] _ in
                    let about = self?.lockTarget(ofRow: row, in: section)
                    if let push { self?.open(page: push, about: about) }
                    if let present { self?.present(page: present, about: about) }
                }
            case let .group(title, symbol, inline, children):
                return UIMenu(
                    title: title ?? "", image: symbol.flatMap { UIImage(systemName: $0) }, options: inline ? .displayInline : [],
                    children: menuElements(children, row: row, section: section, identifier: identifier)
                )
            }
        }
    }

    /// Where an item with a pane link opens, ahead of its own menu: Open Here, Open in New Pane
    /// and Open in Pane on a wide window, else Open. Nothing for an item without such a link.
    func linkOpenElements(_ row: PluginScreenRow) -> [UIMenuElement] {
        guard let entry = paneEntry(of: row) else { return [] }
        let source: UIView = collectionView
        let panes = PaneOpenMenu.items(near: source) { [weak self, weak source] placement in
            if placement == .here {
                self?.openLink(entry, from: .here)
                return
            }
            guard let source else { return }
            PaneOpenMenu.place(placement, from: source) { PaneOpenContent(entry: entry) }
        }
        let open = panes.isEmpty
            ? [UIAction(title: String(localized: "Open"), image: UIImage(systemName: "arrow.up.forward.square")) { [weak self] _ in
                self?.openItem(row)
            }]
            : panes.map(\.element)
        return [UIMenu(options: .displayInline, children: open)]
    }

    /// The pane items of `linkOpenElements` as VoiceOver's actions; a tap is its Open Here.
    func linkOpenAccessibilityActions(_ row: PluginScreenRow) -> [UIAccessibilityCustomAction] {
        guard let entry = paneEntry(of: row) else { return [] }
        let source: UIView = collectionView
        return PaneOpenMenu.accessibilityActions(near: source, includesOpenHere: false) { [weak source] placement in
            guard let source else { return }
            PaneOpenMenu.place(placement, from: source) { PaneOpenContent(entry: entry) }
        }
    }

    /// The pane an item's `link` opens, on the page's server; nil for an item without a pane link,
    /// and for a gone one.
    func paneEntry(of row: PluginScreenRow) -> PaneStackEntry? {
        guard row.gone != true, let link = row.link, let url = URL(string: link), case .success(let decoded)? = PaneLinkCodec.decode(url),
              let serverId = connection?.currentServerId else { return nil }
        return PaneStackEntry(serverId: serverId, route: decoded.route)
    }

    private func openLink(_ entry: PaneStackEntry, from origin: OpenOrigin) {
        let link = PaneLink(server: entry.serverId, route: entry.route)
        root.opener.follow(AppOpenRequest(link: link, origin: .link, sourceServerID: entry.serverId), from: origin)
    }

    /// VoiceOver's actions for a menu: each action entry, named by its submenus' titles.
    func menuAccessibilityActions(_ entries: [PluginScreenMenuEntry], row: String, section: String, path: [String] = []) -> [UIAccessibilityCustomAction] {
        entries.flatMap { entry -> [UIAccessibilityCustomAction] in
            switch entry {
            case let .action(action, values, _):
                guard action.disabled != true else { return [] }
                let name = (path + [action.title]).joined(separator: ", ")
                return [UIAccessibilityCustomAction(name: name) { [weak self] _ in
                    guard let self else { return false }
                    ask(question(before: action, on: row), destructive: action.role == "destructive", identifier: "\(row).menu.\(action.id).confirm", anchor: nil) { [weak self] in
                        self?.answer(action.id, title: action.title, undo: action.undo == true, row: row, section: section, values: values)
                    }
                    return true
                }]
            case let .page(title, _, push, present):
                return [UIAccessibilityCustomAction(name: (path + [title]).joined(separator: ", ")) { [weak self] _ in
                    let about = self?.lockTarget(ofRow: row, in: section)
                    if let push { self?.open(page: push, about: about) }
                    if let present { self?.present(page: present, about: about) }
                    return true
                }]
            case let .group(title, _, _, children):
                return menuAccessibilityActions(children, row: row, section: section, path: path + (title.map { [$0] } ?? []))
            }
        }
    }

    // MARK: - Tiles

    /// An item with a pane link drags out as that pane, which a pane takes as a drop (iPad, Mac);
    /// outside Edit only, where a drag moves the item instead.
    func dragItems(at indexPath: IndexPath) -> [UIDragItem] {
        guard editOrder == nil, !isScopedChatLocked, let item = dataSource?.itemIdentifier(for: indexPath)?.pageItem,
              let row = locate(item)?.row else { return [] }
        if row.kind == "session" { return sessionRowActions(row).dragItem(session(of: row)).map { [$0] } ?? [] }
        guard let entry = paneEntry(of: row) else { return [] }
        let provider = NSItemProvider()
        provider.suggestedName = row.title
        let drag = UIDragItem(itemProvider: provider)
        drag.localObject = PaneDragPayload(entry: entry.opened(from: self))
        return [drag]
    }

    /// What an item of a tiles section draws: a chat this device has as its session card (a link to one
    /// message of a chat is a tile of the item's own words); a place
    /// a pin could name as that pin's tile, with what its preview has read; anything else as a
    /// tile of its symbol and words. A gone item's place draws dimmed, its preview unread.
    func tileDrawing(_ row: PluginScreenRow) -> PluginScreenTileDrawing {
        let palette = ThemeRuntimeState.currentPalette()
        let cover = locks.covers[row.id]
        let gone = row.gone == true
        let place = row.link.map {
            PlaceTile(
                id: row.id, link: $0, title: row.title, subtitle: row.subtitle, titleFromLink: row.titleFromLink == true,
                isGone: gone
            )
        }
        // A chat this device has is its session card, which keeps to the lock as in the lists.
        if place?.isMessage != true, let id = cover?.target.sessionId, let connection, cover?.target.serverId == connection.currentServerId,
           let content = sessionContent(id, connection: connection) {
            return .session(content)
        }
        if isScopedChatLocked || cover != nil {
            let redacted = row.redactingDetails()
            let tint = palette.ui.blue
            return .tile(PinTileView.Content(
                artwork: PinArtwork(
                    image: redacted.symbol.flatMap { UIImage(systemName: $0) }, fit: .glyph, tint: tint,
                    backdrop: tint.withAlphaComponent(0.14)
                ),
                title: redacted.title ?? "", detail: nil, children: [], isDimmed: redacted.gone == true, isLocked: true
            ))
        }
        guard let place, !place.isMessage, let route = place.route, let kind = PinKind(route) else {
            let tint = palette.ui.blue
            return .tile(PinTileView.Content(
                artwork: PinArtwork(
                    image: UIImage(systemName: row.symbol ?? "square.grid.2x2"), fit: .glyph, tint: tint,
                    backdrop: tint.withAlphaComponent(0.14)
                ),
                title: row.title ?? "", detail: row.subtitle, children: [], isDimmed: gone, isLocked: false
            ))
        }
        let serverId = connection?.currentServerId
        if !gone, case .session(let sessionId) = route, let connection,
           let content = sessionContent(sessionId, connection: connection) {
            return .session(content)
        }
        let preview = gone ? nil : connection.flatMap { connection in
            serverId.flatMap { previews.preview(for: route, serverId: $0, connection: connection, checksPresence: true) }
        }
        let tile = place.place(route: route, preview: preview, serverID: serverId, connection: connection)
        return .tile(PinTileView.Content.make(place: tile, kind: kind, preview: preview, palette: palette))
    }

    /// `row` as an item drawn as a row says it: under the title of an item whose link is a file,
    /// what that file's tile says (its summary, else its kind and size, else when it changed),
    /// read through the page's previews as a tile's is, so one arriving redraws the row. Its own
    /// subtitle until then, and for anything else.
    func withLinkSummary(_ row: PluginScreenRow) -> PluginScreenRow {
        guard !isScopedChatLocked, row.kind == "item", row.gone != true, let link = row.link, let url = URL(string: link),
              case .success(let decoded)? = PaneLinkCodec.decode(url), case .file = decoded.route,
              let connection, let serverId = connection.currentServerId,
              let preview = previews.preview(for: decoded.route, serverId: serverId, connection: connection, checksPresence: true),
              !preview.isMissing else { return row }
        let updated = preview.modifiedAt.map { String(localized: "Updated \($0.relativeOrShortDateString())") }
        var drawn = row
        drawn.subtitle = preview.summary ?? preview.detail ?? updated ?? row.subtitle
        return drawn
    }

    /// A chat this device has, as the session lists draw it; nil for one it has not loaded.
    private func sessionContent(_ id: String, connection: ServerConnection) -> SessionListRowContent? {
        guard let session = connection.sessionStore.listProjectionSessions.first(where: { $0.id == id })
            ?? connection.sessionStore.session(id: id) else { return nil }
        let serverId = connection.currentServerId
        let workspaceName = session.workspaceId.flatMap { workspace in
            connection.workspaceStore.workspaces.first { $0.id == workspace }?.name
        }
        return SessionListRowContent.make(
            entry: SessionListEntry(session: session, thread: nil, outsideRoot: nil),
            connection: connection,
            workspaceContext: SessionInboxSessionRouting.allSessionsContext(for: session, workspaceName: workspaceName),
            searchSnippet: nil,
            lockTarget: { session in serverId.map { ScopedLockTarget.session(session, serverId: $0) } },
            callBadge: serverId.flatMap { root.liveVoiceCalls.rowBadge(serverId: $0, sessionId: session.id) },
            tallies: sessionTallies.tallies(for: session.id, connection: connection)
        )
    }

    /// A session card's own controls: the card opens its chat, as the item's link does.
    func sessionActions(for row: PluginScreenRow) -> SessionListRowActions {
        let connection = connection
        let serverId = connection?.currentServerId
        return SessionListRowActions(
            open: { [weak self] _ in self?.openItem(row) },
            rename: { [weak self] session in
                guard let self else { return nil }
                return SessionListLifecycle.renameAction(session, connection: connection, from: self) { [weak self] in
                    self?.errorAlerts.show(message: $0)
                }
            },
            lockTarget: { session in serverId.map { ScopedLockTarget.session(session, serverId: $0) } }
        )
    }

    // MARK: - Layout

    static let tileSpacing = 14.0

    /// The inset grouped list's side margin at `width`.
    static func tileMargin(width: Double) -> Double {
        width >= 600 ? 20 : 16
    }

    /// How many tiles at least 160 points wide fit across `width`: two on an iPhone, four on an
    /// iPad mini; fewer than two draws the tiles as rows.
    static func tileColumns(width: Double) -> Int {
        let usable = width - tileMargin(width: width) * 2
        return Int((usable + tileSpacing) / (160 + tileSpacing))
    }

    /// A tiles section: its tiles (and Edit's drop line) as many across as fit, and each wider item
    /// (a session card, a failed action's words) across the whole width, in the items' order.
    func tileSection(_ id: String, environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
        let width = environment.container.effectiveContentSize.width
        let margin = Self.tileMargin(width: width)
        let spacing = Self.tileSpacing
        let columns = max(1, Self.tileColumns(width: width))
        let tileWidth = (((width - margin * 2) - spacing * Double(columns - 1)) / Double(columns)).rounded(.down)
        let tileHeight = PinTileView.height(forWidth: tileWidth, traits: environment.traitCollection)
        let tile = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(tileWidth), heightDimension: .absolute(tileHeight)))
        let wide = { NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(76))) }
        /// A row exactly as wide as `count` tiles, so it takes that many: a short row keeps its
        /// tiles the width of the full rows above it, from the leading edge.
        func row(_ count: Int) -> NSCollectionLayoutGroup {
            let size = NSCollectionLayoutSize(
                widthDimension: .absolute(tileWidth * Double(count) + spacing * Double(count - 1)),
                heightDimension: .absolute(tileHeight)
            )
            let row = NSCollectionLayoutGroup.horizontal(layoutSize: size, repeatingSubitem: tile, count: count)
            row.interItemSpacing = .fixed(spacing)
            return row
        }
        // Each slot the section shows: whether it takes a tile's place. Edit's drop slot in an
        // empty section does, so a tile dragged in lands beside it in the grid.
        let slots = dataSource?.snapshot().itemIdentifiers(inSection: id) ?? []
        let tiles = slots.map { $0.pageItem.map(rowCell).map { [.tile, .drop].contains($0) } ?? true }
        if !tiles.isEmpty, !tiles.contains(false) {
            // Tiles only: one row that repeats, so a tile dragged in or out moves the others
            // along and opens its gap.
            let section = NSCollectionLayoutSection(group: row(columns))
            section.interGroupSpacing = 16
            section.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: margin, bottom: Self.tilesBottom, trailing: margin)
            return section
        }
        // Runs of tiles, row by row, between the wide items.
        var parts: [NSCollectionLayoutItem] = []
        var run = 0
        var estimate = 0.0
        func closeRun() {
            var left = run
            while left > 0 {
                let count = min(columns, left)
                parts.append(row(count))
                estimate += tileHeight
                left -= count
            }
            run = 0
        }
        for isTile in tiles {
            if isTile {
                run += 1
            } else {
                closeRun()
                parts.append(wide())
                estimate += 76
            }
        }
        closeRun()
        let section: NSCollectionLayoutSection
        // Tiles end on their caption's own room; a wide item or a heading alone needs its gap.
        let bottom = tiles.last == true ? Self.tilesBottom : 20
        if parts.isEmpty {
            // An empty or folded section: its heading alone.
            let none = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(1)))
            section = NSCollectionLayoutSection(group: .vertical(
                layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(1)), subitems: [none]
            ))
        } else {
            let group = NSCollectionLayoutGroup.vertical(
                layoutSize: .init(
                    widthDimension: .fractionalWidth(1),
                    heightDimension: .estimated(estimate + 16 * Double(parts.count - 1))
                ),
                subitems: parts
            )
            group.interItemSpacing = .fixed(16)
            section = NSCollectionLayoutSection(group: group)
        }
        section.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: margin, bottom: bottom, trailing: margin)
        return section
    }

    /// The space under a section's last tiles: none past the caption's own room (`PinTileView`
    /// keeps two lines of title and one of detail), so the next heading sits as close as it does
    /// under a card of rows.
    static let tilesBottom = 0.0

    /// A tiles section's footer, the list's own (`ListScreenController`), under its last tile.
    func footerItem() -> NSCollectionLayoutBoundarySupplementaryItem {
        let footer = NSCollectionLayoutBoundarySupplementaryItem(
            layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(32)),
            elementKind: UICollectionView.elementKindSectionFooter, alignment: .bottom
        )
        // The footer's words start at the tiles' edge, as the heading's do.
        footer.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: -8, bottom: 0, trailing: -8)
        return footer
    }

    /// The heading a collection section draws, when it has words or holds the surface's controls.
    func headerItem() -> NSCollectionLayoutBoundarySupplementaryItem {
        let header = NSCollectionLayoutBoundarySupplementaryItem(
            layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(44)),
            elementKind: PluginScreenSectionHeader.kind, alignment: .top
        )
        // The section's own insets already set it on the list's margins; the title lines up with
        // the cards' content.
        header.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 0)
        return header
    }
}

extension PluginScreenViewController: UICollectionViewDragDelegate {
    func collectionView(
        _ collectionView: UICollectionView, itemsForBeginning session: UIDragSession, at indexPath: IndexPath
    ) -> [UIDragItem] {
        dragItems(at: indexPath)
    }
}
