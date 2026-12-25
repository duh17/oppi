import Foundation
import Observation
import UIKit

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
    @ObservationIgnored private var asked: Set<Key> = []
    /// Those their server said it doesn't have, since it was last connected.
    @ObservationIgnored private var missing: Set<Key> = []
    /// How often each server was connected.
    private var connects: [String: Int] = [:]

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

    /// The server is back: what it didn't have may be asked for again.
    func connected(to serverId: String) {
        missing = missing.filter { $0.serverId != serverId }
        connects[serverId, default: 0] += 1
    }

    /// Has `coordinator` ask where a thing lives that is behind a lock only as long as nobody knows that; once at a time.
    fileprivate func ask(_ thingId: String, on serverId: String, _ coordinator: ConnectionCoordinator) {
        let key = Key(serverId: serverId, thingId: thingId)
        // Read, so that a pass Observation tracks asks again after `connected`.
        _ = connects[serverId]
        guard homes[key] == nil, !missing.contains(key), asked.insert(key).inserted else { return }
        Task {
            if await coordinator.lookupThing(thingId, on: serverId) == .notFound { missing.insert(key) }
            asked.remove(key)
        }
    }
}

extension ThingCard {
    /// Whether the lock where the thing lives holds it now: then nothing here says its name, its kind or its picture.
    /// One whose home isn't known counts as locked while anything on its server is: nobody has asked since the app
    /// started, or it is gone, and its server no longer says where it was.
    @MainActor
    func isBehindLock(locks: ScopedLockService = .shared, homes: ThingHomes = .shared) -> Bool {
        guard let target else { return false }
        return locks.isLocked(homes.lockTarget(target.id, on: target.server, locks: locks))
    }

    /// What is drawn from the card in `view` asks for the thing's home, where not knowing it is what hides it.
    @MainActor
    func askHome(from view: UIView) {
        guard isBehindLock(), let target, let coordinator = AppRootEnvironment.near(view)?.coordinator else { return }
        // Read, so that a pass Observation tracks asks again once the server is back.
        _ = PaneEntries.connectionStatus(serverId: target.server, coordinator: coordinator)
        ThingHomes.shared.ask(target.id, on: target.server, coordinator)
    }
}

extension ThingMentions {
    /// A message's words as they may be shown now: a thing of its behind its lock is named there no more than on its card.
    @MainActor
    static func shown(_ text: String, with context: [PromptContextItem]) -> String {
        let things = context.compactMap(\.thing)
        return hiding(Set(things.filter { $0.isBehindLock() }.map(\.title)), of: things, in: text, as: ServerPlaceWords.thing)
    }
}
