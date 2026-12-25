import Foundation
import Observation
import UIKit

/// Where the thing on a `ServerItemViewController` lives, asked of its server each time the screen
/// appears (`ThingHomes`): the screen then checks the lock there, and only after it asks for the thing. One
/// opened from a place's list is taken to live there until the answer. Its own page is asked for each time it
/// opens (`clear`), for it could have moved since.
@MainActor @Observable
final class ThingHomeReading {
    enum Shown {
        case says(LoadState, isGone: Bool)
        case at(ServerPlaceNavTarget)
    }

    private enum Answer {
        case at(ServerThing.Home)
        case gone
        /// The server did not answer; what it said, when it did.
        case failed(String?)
    }

    /// Whether a page may open now.
    enum Clearance {
        case open
        /// Behind a lock, or gone: this reading says so from now on.
        case locked, gone
        case unreached
        /// It isn't where its address says, and a lock may hold that place.
        case elsewhere
    }

    private var id: String
    /// The place whose list it was opened from.
    private let listedIn: ServerPlaceNavTarget?
    private let serverId: String
    @ObservationIgnored private let root: AppRootEnvironment
    private var answer: Answer?
    @ObservationIgnored private var ask: Task<Void, Never>?
    @ObservationIgnored private var wasConnected = false

    init(_ id: String, on serverId: String, listedIn: ServerPlaceNavTarget? = nil, root: AppRootEnvironment) {
        self.id = id
        self.serverId = serverId
        self.listedIn = listedIn
        self.root = root
    }

    deinit { ask?.cancel() }

    func read() -> Shown {
        guard let connection = PaneEntries.connection(serverId, root.coordinator) else { return .says(.serverUnavailable, isGone: false) }
        // A server that came back is asked again.
        let isConnected = PaneEntries.connectionStatus(serverId: serverId, coordinator: root.coordinator) == .connected
        defer { wasConnected = isConnected }
        if isConnected, !wasConnected, case .failed? = answer { askAgain() }
        if case .at(let home)? = answer {
            let place = ServerPlaceNavTarget(
                serverId: serverId, placeId: home.workspace ?? "", ownLock: ThingHomes.lockTarget(home, on: serverId)
            )
            if let listedIn, listedIn.placeId == place.placeId, listedIn.lockTarget == place.lockTarget { return .at(listedIn) }
            return .at(place)
        }
        if let listedIn {
            guard case .gone? = answer else { return .at(listedIn) }
        }
        if let capabilities = connection.serverCapabilities, !capabilities.offersThings {
            return .says(.failed(
                title: String(localized: "Update Oppi on Your Computer"), message: ServerPlaceWords.olderServer, retry: RetryAction { [weak self] in self?.retry() }
            ), isGone: false)
        }
        if let unpaired = UnpairedServerState.loadState(connection: connection, root: root) { return .says(unpaired, isGone: false) }
        switch answer {
        case .gone?:
            return .says(.missing(
                title: String(localized: "Not Here"), systemImage: IconRole.statusWarning.appleName, message: ServerPlaceWords.thingNotThere, retry: nil
            ), isGone: true)
        case .failed(let message)?:
            return .says(.failed(
                title: String(localized: "Unable to Load"),
                message: message ?? String(localized: "Your computer can\u{2019}t be reached."),
                retry: RetryAction { [weak self] in self?.retry() }
            ), isGone: false)
        case .at?, nil:
            return .says(.loading(nil), isGone: false)
        }
    }

    /// Asks where the thing lives now. What is known stands until the answer: a home that was locked stays
    /// locked, and the item of one that was not is still the one the person opened.
    func askAgain() {
        ask?.cancel()
        ask = Task { [weak self, id, serverId, coordinator = root.coordinator] in
            let found = await coordinator.lookupThing(id, on: serverId)
            guard let self, !Task.isCancelled else { return }
            switch found {
            case .found(let thing): answer = .at(thing.home)
            case .notFound:
                // What a list opened may be no thing at all, as a text of a project's settings: its own page says
                // when that is gone.
                if listedIn != nil { guard case .at? = answer else { return } }
                answer = .gone
            case .older, .unreachable:
                if case .at? = answer { return }
                answer = .failed(nil)
            }
        }
    }

    /// The thing's page went to thing `id` of the same place by itself. It lives where the last one does, and
    /// its server is asked all the same.
    func follow(to id: String) {
        self.id = id
        if case .at(let home)? = answer { ThingHomes.shared.learn(home, id: id, on: serverId) }
        askAgain()
    }

    /// Whether the page at `address` may open: its server is asked now where the thing lives, whatever it said
    /// before, and the lock there is looked at.
    func clear(_ address: ServerPageAddress) async -> Clearance {
        let found = await root.coordinator.lookupThing(address.thing, on: serverId)
        guard !Task.isCancelled else { return .unreached }
        let locks = ScopedLockService.shared
        switch found {
        case .found(let thing):
            if address.thing == id { settle(.at(thing.home)) }
            guard !locks.isLocked(ThingHomes.lockTarget(thing.home, on: serverId)) else { return .locked }
            // Its server has just said the project. This device's row of the chat may still have the one before.
            if let project = thing.home.workspace, locks.isLocked(.workspace(serverId: serverId, workspaceId: project)) { return .elsewhere }
            // The address's own place is checked too: it could be from before the thing moved.
            let said = thing.home.session ?? thing.home.workspace
            // Said to be in a place this device doesn't list: only that place itself can have a lock.
            let own: ScopedLockTarget = said == nil
                ? .workspace(serverId: serverId, workspaceId: address.place) : .unknownHome(serverId: serverId)
            return said == address.place || !locks.isLocked(own) ? .open : .elsewhere
        case .notFound:
            if address.thing == id { settle(.gone) }
            return .gone
        case .older, .unreachable:
            return .unreached
        }
    }

    /// Takes an answer newer than the one still asked for.
    private func settle(_ now: Answer) {
        ask?.cancel()
        answer = now
    }

    private func retry() {
        answer = nil
        askAgain()
        Task { [root, serverId] in await root.coordinator.refreshServer(serverId, force: true) }
    }
}

/// The screen of a `thing` route (`oppi://thing/<id>`): a pane's root or a page pushed on a compact window.
/// Nil for another route, or a server that is not paired, which shows the entry's leaf state.
@MainActor
enum ThingScreens {
    static func screen(for entry: PaneStackEntry, root: AppRootEnvironment) -> UIViewController? {
        guard case .thing(let id) = entry.route, root.coordinator.serverStore.server(for: entry.serverId) != nil else { return nil }
        return ServerItemViewController(thing: id, on: entry.serverId, root: root)
    }
}
