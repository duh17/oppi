import UIKit

// A plugin page's `session` rows: a session drawn, opened and acted on as the app's own lists do. The
// row's fields say what it shows; its menu, swipes, lock and pin are the app's (`SessionListRowMenus`).
extension PluginScreenViewController {
    /// The session row `item` is; nil for any other.
    func sessionRow(_ item: String) -> PluginScreenRow? {
        guard let row = locate(item)?.row, drawnKind(row) == "session" else { return nil }
        return row
    }

    func sessionInputs(for row: PluginScreenRow) -> AnyHashable {
        let chatLocked = isScopedChatLocked
        return AnyHashable([
            AnyHashable(redactedForLock(row)),
            AnyHashable(chatLocked),
            AnyHashable(sessionLock(row)),
            AnyHashable(SessionRowIdentity.current.side),
            AnyHashable(drawsLargeText),
            AnyHashable(traitCollection.preferredContentSizeCategory),
            AnyHashable(chatLocked ? [] : sessionTallies.tallies(for: row.id, connection: connection)),
        ])
    }

    /// The session as this device has it, else as far as its row says.
    func session(of row: PluginScreenRow) -> Session {
        if let session = connection?.sessionStore.session(id: row.id) { return session }
        let at = Date(timeIntervalSince1970: (row.at ?? 0) / 1000)
        return Session(
            id: row.id, workspaceId: row.place, name: row.title, status: row.mark == SessionMark.working.rawValue ? .busy : .ready,
            createdAt: at, lastActivity: at, messageCount: 0, tokens: .init(input: 0, output: 0), cost: 0
        )
    }

    func sessionLock(_ row: PluginScreenRow) -> ScopedLockState {
        lockTarget(of: session(of: row)).map(scopedLocks.badge) ?? .none
    }

    /// The lock of a session the page lists or its search found, which this device may not list.
    private func lockTarget(of session: Session) -> ScopedLockTarget? {
        guard let serverId = connection?.currentServerId else { return nil }
        var target = ScopedLockTarget.session(session, serverId: serverId)
        if scopedLocks.sessionLookup(serverId, session.id) == nil {
            target.workspaceIsHint = true
            target.unplacedIn = lockTarget(
                ofChat: session.id, on: serverId, home: session.workspaceId.map { .init(session: nil, workspace: $0) }
            ).unplacedIn
        }
        return target
    }

    /// Why a session failed; a locked one keeps it to itself, as in the app's own lists.
    func reason(of row: PluginScreenRow) -> String? {
        row.reason == nil || sessionLock(row) == .locked ? nil : row.reason
    }

    func sessionRowActions(_ row: PluginScreenRow) -> SessionListRowActions {
        sessionRowActions { [weak self] _ in self?.openItem(row) }
    }

    /// What any session listed on the page offers; `open` is its tap.
    func sessionRowActions(open: @escaping (Session) -> Void) -> SessionListRowActions {
        let connection = connection
        return SessionListRowActions(
            open: open,
            rename: { [weak self] session in
                guard let self else { return nil }
                return SessionListLifecycle.renameAction(session, connection: connection, from: self) { [weak self] in
                    self?.errorAlerts.show(message: $0)
                }
            },
            archive: { [weak self] session in
                guard let self else { return nil }
                return SessionListLifecycle.archiveAction(session, connection: connection) { [weak self] in
                    self?.errorAlerts.show(message: $0)
                }
            },
            lockTarget: { [weak self] session in self?.lockTarget(of: session) },
            pin: { [weak self] session in PinMenu.sessionRowToggle(session, connection: connection, view: self?.viewIfLoaded) },
            paneItems: { [weak self] session in
                guard let self, let chat = chat(session) else { return [] }
                return SessionListRowActions.paneMenuItems(near: view, chat: chat)
            },
            dragItem: { [weak self] session in
                guard let self, let chat = chat(session) else { return nil }
                return SessionListRowActions.sessionDragItem(near: view, chat: chat, name: session.displayTitle)
            }
        )
    }

    func chat(_ session: Session) -> WorkspaceSessionNavTarget? {
        connection?.currentServerId.map {
            WorkspaceSessionNavTarget(serverId: $0, sessionId: session.id, workspaceId: session.workspaceId, routeScope: session.routeScope)
        }
    }

    /// The list's own row, which it selects (`isSelectable`): a button over it would keep a long press from the
    /// list's menu and its drag.
    func configureSession(_ cell: SidebarListCell, _ row: PluginScreenRow, identifier id: String, palette: ThemePalette) {
        let chatLocked = isScopedChatLocked
        let drawn = redactedForLock(row)
        ListScreen.staticRow(cell, identifier: id)
        cell.isAccessibilityElement = true
        cell.accessibilityTraits = .button
        cell.accessibilityLabel = drawn.title
        cell.accessibilityValue = itemValue(drawn, at: Date())
        let session = session(of: drawn)
        let actions = sessionRowActions(drawn)
        // VoiceOver reaches the swipes as the row's own actions (hidden on locked chats).
        cell.accessibilityCustomActions = chatLocked ? [] : SessionListRowMenus.accessibilityActions(
            for: session, actions: actions, locks: scopedLocks
        )
        let tallies = chatLocked ? [] : sessionTallies.tallies(for: drawn.id, connection: connection)
        cell.contentConfiguration = ControlViewContent(
            insets: .init(top: 6, leading: 0, bottom: 6, trailing: 0), separatorLeading: SessionRowIdentity.current.textInset
        ) { [self] in
            PluginScreenStyle.session(
                drawn, lock: chatLocked ? .locked : sessionLock(drawn), tallies: tallies,
                large: drawsLargeText, palette: palette
            )
        }
    }

    /// The sessions the page's rows and cards show, on screen or not.
    var listedSessionIds: Set<String> {
        Set(dataSource?.snapshot().itemIdentifiers.compactMap { slot -> String? in
            guard let item = slot.pageItem else { return nil }
            if let row = sessionRow(item) { return row.id }
            if case .session(let content)? = tileDrawing(of: item) { return content.entry.session.id }
            return nil
        } ?? [])
    }

    func reconfigureSessionRow(_ sessionId: String) {
        guard let dataSource else { return }
        var snapshot = dataSource.snapshot()
        let matching = snapshot.itemIdentifiers.filter { slot in
            guard let item = slot.pageItem else { return false }
            if sessionRow(item)?.id == sessionId { return true }
            if case .session(let content)? = tileDrawing(of: item), content.entry.session.id == sessionId {
                tileDrawings.removeValue(forKey: item)
                return true
            }
            return false
        }
        guard !matching.isEmpty else { return }
        snapshot.reconfigureItems(matching)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    func willDisplayRowCell(_ cell: UICollectionViewCell, at indexPath: IndexPath) {
        guard let item = dataSource?.itemIdentifier(for: indexPath)?.pageItem else { return }
        if let row = sessionRow(item) {
            sessionTallies.willDisplay(cell: cell, sessionId: row.id, connection: connection)
        } else if case .session(let content)? = tileDrawing(of: item) {
            sessionTallies.willDisplay(cell: cell, sessionId: content.entry.session.id, connection: connection)
        }
    }
}

extension PluginScreenStyle {
    /// A session: its icon, its name, and, unlocked, how long ago it did something, its mark, its
    /// tallies, and why it failed. The name takes two lines beside the time; when `large`, the lines
    /// it needs, over the time and the mark.
    static func session(
        _ row: PluginScreenRow,
        lock: ScopedLockState,
        tallies: [PluginScreenTally] = [],
        large: Bool,
        palette: ThemePalette
    ) -> UIView {
        let row = lock == .locked ? row.redactingToName() : row
        let tallies = lock == .locked ? [] : tallies
        let icon = SessionGridBadgeView(iconSize: SessionRowIdentity.current.side, shape: .circle)
        icon.configure(sessionId: row.id, agentId: nil, agentIcon: nil, iconAssetCache: nil)
        icon.widthAnchor.constraint(equalToConstant: SessionRowIdentity.current.columnWidth).isActive = true
        let badge = UILabel()
        SessionRowText.setLockBadge(lock, on: badge, color: palette.ui.comment, key: row.id)
        // One line each: a stack shares its width among every label that may wrap.
        var end: [UILabel] = [PluginScreenElapsedLabel(row, color: palette.ui.comment)].compactMap(\.self)
        if let mark = row.mark.flatMap(SessionMark.init) {
            let color = switch mark {
            case .needsYou: palette.ui.orange
            case .failed: palette.ui.red
            case .working: palette.ui.blue
            case .unread: palette.ui.green
            }
            end.append(ControlRowViews.label(ServerPlaceWords.mark(mark), style: .caption1, weight: .semibold, color: color, lines: 1))
        }
        for label in end + [badge] { label.setContentCompressionResistancePriority(.required, for: .horizontal) }
        let side = ControlRowViews.stack(end, axis: large ? .horizontal : .vertical, spacing: large ? 8 : 4, alignment: large ? .center : .trailing)
        side.setContentHuggingPriority(.required, for: .horizontal)
        var names = [ControlRowViews.label(row.title, style: .body, color: palette.ui.fg, lines: large ? 0 : 2)]
        if let reason = row.reason { names.append(ControlRowViews.label(reason, style: .caption1, color: palette.ui.comment, lines: large ? 0 : 2)) }
        let tallyFont = UIFont.scaled(.caption1, .medium)
        if let tallyText = talliesText(tallies, font: tallyFont, palette: palette) {
            let label = UILabel()
            label.attributedText = tallyText
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = large ? 0 : 1
            label.lineBreakMode = .byTruncatingTail
            label.accessibilityIdentifier = "session.tallies.\(row.id)"
            names.append(label)
        }
        // They take the width the others leave, and wrap in it.
        for label in names { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let text = ControlRowViews.stack(names + (large ? [side] : []), spacing: 2, alignment: .leading)
        let spacer = SessionRowSpacer(minWidth: 0)
        let views = [icon, text, badge, spacer] + (large ? [] : [side])
        let line = ControlRowViews.stack(views, axis: .horizontal, spacing: SessionRowIdentity.spacing, alignment: .center)
        // One gap before the time, not one on each side of the spacer: the name gets the other.
        line.setCustomSpacing(0, after: spacer)
        line.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        return line
    }
}
