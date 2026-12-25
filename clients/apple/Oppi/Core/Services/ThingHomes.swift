import Foundation
import Observation

/// Where this app run's servers said their things live, for the locks. A link names a thing by its id
/// alone, so only its server knows whose lock holds it: the home is asked (`GET /things/<id>`) each time a
/// thing opens, and before its name is asked for or shown. Kept in memory only: after a relaunch every home
/// is unknown again, and a thing with no known home counts as locked while anything of its server may be.
@MainActor @Observable
final class ThingHomes {
    static let shared = ThingHomes()

    private struct Key: Hashable {
        let serverId: String
        let thingId: String
    }

    private var homes: [Key: ServerThing.Home] = [:]

    func learn(_ thing: ServerThing, id: String, on serverId: String) {
        learn(thing.home, id: id, on: serverId)
    }

    func learn(_ home: ServerThing.Home, id: String, on serverId: String) {
        let key = Key(serverId: serverId, thingId: id)
        if homes[key] != home { homes[key] = home }
    }

    /// The lock that holds the thing: its chat's, else its project's. One in a project the server does not list
    /// may be inside any locked one.
    func lockTarget(_ thingId: String, on serverId: String, locks: ScopedLockService = .shared) -> ScopedLockTarget {
        guard let home = homes[Key(serverId: serverId, thingId: thingId)] else { return .unknownHome(serverId: serverId) }
        return Self.lockTarget(home, on: serverId, locks: locks)
    }

    static func lockTarget(_ home: ServerThing.Home, on serverId: String, locks: ScopedLockService = .shared) -> ScopedLockTarget {
        let target: ScopedLockTarget = if let session = home.session {
            // A chat may have moved since, and takes its things along.
            locks.current(locks.sessionTarget(serverId: serverId, sessionId: session, workspaceId: home.workspace))
        } else {
            home.workspace.map { .workspace(serverId: serverId, workspaceId: $0) } ?? .server(serverId)
        }
        return target.workspaceId == nil ? target.inUnlistedProject : target
    }
}
