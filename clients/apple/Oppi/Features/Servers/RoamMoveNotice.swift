import Foundation

/// "Oppi is moving to Pi Roam", for a server without places (`capabilities.places`): this version of the
/// app is the last that works with one. A card in All Sessions says it once per server, until it is
/// closed, and About This Server says it for good.
@MainActor @Observable
final class RoamMoveNotice {
    static let device = RoamMoveNotice(defaults: .standard)

    static let title = String(localized: "Oppi is moving to Pi Roam")
    static let message = String(
        localized: "This is the last version of the app that works with an Oppi server. Your chats stay on your computer. Set up Pi Roam to go on, or stay with this version: turn off App Updates in Settings › Apps › App Store. That switch is for all your apps."
    )
    static let action = String(localized: "Set Up Pi Roam")

    private static let key = "\(AppIdentifiers.subsystem).roamMove.closed"
    private let defaults: UserDefaults
    private var closed: Set<String>

    init(defaults: UserDefaults) {
        self.defaults = defaults
        closed = Set(defaults.stringArray(forKey: Self.key) ?? [])
    }

    func isClosed(serverId: String) -> Bool { closed.contains(serverId) }

    /// The person closed the card. It never comes back for this server.
    func close(serverId: String) { save(closed.union([serverId])) }

    /// The server was removed.
    func forget(serverId: String) { save(closed.subtracting([serverId])) }

    private func save(_ next: Set<String>) {
        guard next != closed else { return }
        closed = next
        defaults.set(next.sorted(), forKey: Self.key)
    }
}
