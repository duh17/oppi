import UIKit

/// Which chat a thing goes to, when it lives in none and came from none: the server's chats, the last used first.
/// One behind a lock isn't named, so it isn't here.
final class ThingChatPicker: ListScreenController<ThingChatPicker.Section, String> {
    enum Section: Hashable, Sendable { case chats }

    private let connection: ServerConnection
    private let onPick: (Session) -> Void

    init(connection: ServerConnection, onPick: @escaping (Session) -> Void) {
        self.connection = connection
        self.onPick = onPick
        super.init(title: String(localized: "Send to Chat"), listIdentifier: "thing.chats.list")
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
    }

    private var chats: [Session] { Self.chats(of: connection) }

    static func chats(of connection: ServerConnection, locks: ScopedLockService = .shared) -> [Session] {
        guard let server = connection.currentServerId else { return [] }
        return connection.sessionStore.sessions
            .filter { session in
                session.parentSessionId == nil && !locks.isLocked(locks.sessionTarget(
                    serverId: server, sessionId: session.id, workspaceId: session.workspaceId
                ))
            }
            .sorted { $0.lastActivity > $1.lastActivity }
    }

    override var rowStyle: ListRowStyle { .card }

    override func sections() -> [ListSection<Section, String>] {
        [ListSection(.chats, items: chats.map(\.id))]
    }

    override func hasContent() -> Bool { !chats.isEmpty }

    override func emptyState() -> LoadState? {
        .empty(title: String(localized: "No Chats"), systemImage: IconRole.entitySession.appleName, message: nil)
    }

    override func inputs(of id: String) -> AnyHashable {
        let chat = chats.first { $0.id == id }
        return AnyHashable([chat?.displayTitle, chat.flatMap(project)])
    }

    private func project(of chat: Session) -> String? {
        connection.workspaceStore.workspaces.first { $0.id == chat.workspaceId }?.name
    }

    override func configureCard(_ cell: SidebarListCell, item id: String) {
        guard let chat = chats.first(where: { $0.id == id }) else { return }
        let project = project(of: chat)
        ListScreen.buttonRow(cell, identifier: "thing.chats.\(id)", label: chat.displayTitle, value: project) { [weak self] in
            guard let self else { return }
            dismiss(animated: true) { [onPick] in onPick(chat) }
        }
        var content = content(.subtitle)
        content.text = chat.displayTitle
        content.secondaryText = project
        cell.contentConfiguration = content
    }
}
