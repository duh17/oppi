import Foundation
import Observation
import UIKit

/// Where the thing on a `ServerItemViewController` lives, asked of its server each time the screen
/// appears (`ThingHomes`): the screen then checks the lock there, and only after it asks for the thing.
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

    private let id: String
    private let serverId: String
    @ObservationIgnored private let root: AppRootEnvironment
    private var answer: Answer?
    @ObservationIgnored private var ask: Task<Void, Never>?
    @ObservationIgnored private var wasConnected = false

    init(_ id: String, on serverId: String, root: AppRootEnvironment) {
        self.id = id
        self.serverId = serverId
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
            let lock = ThingHomes.lockTarget(home, on: serverId)
            return .at(ServerPlaceNavTarget(serverId: serverId, placeId: home.workspace ?? "", ownLock: lock))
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
            case .notFound: answer = .gone
            case .older, .unreachable:
                if case .at? = answer { return }
                answer = .failed(nil)
            }
        }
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
