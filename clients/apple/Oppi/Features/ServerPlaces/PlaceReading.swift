import UIKit

/// What a screen inside a place of a server's tree shows now: the page it watches (`ScreenWatch`), or
/// why there is none. A place's page and an item's screen read it in each `updateProperties()`.
@MainActor
final class PlaceReading<Value: Decodable & Equatable> {
    enum Shown {
        case locked
        /// No page. `isGone`: not until somebody brings the place or the item back.
        case says(LoadState, isGone: Bool)
        case page(Value, on: ServerConnection, PlaceNotice?)
    }

    /// Where the page is: a thing opened by its id learns it from the server (`ThingHomeReading`).
    var place: ServerPlaceNavTarget
    private let root: AppRootEnvironment
    private let gone: String
    private let since: Int
    private var makeWatch: (ServerConnection) -> ScreenWatch<Value>
    /// The page and the tree on the server's connection; pairing again makes another connection.
    private var watch: ScreenWatch<Value>?
    /// The page to show in place of `watch`'s, once it answers (`follow`).
    private var next: ScreenWatch<Value>?
    private(set) var tree: ScreenWatch<PlaceTree>?
    /// The page it says is still the one before, for the one it follows hasn't answered.
    var isBetweenPages: Bool { next != nil }

    /// `gone`: what the person reads once the server has no such page. `since`: the first version of
    /// `capabilities.places` that answers it.
    init(
        in place: ServerPlaceNavTarget, root: AppRootEnvironment, gone: String, since: Int,
        watch: @escaping (ServerConnection) -> ScreenWatch<Value>
    ) {
        self.place = place
        self.root = root
        self.gone = gone
        self.since = since
        makeWatch = watch
    }

    /// Watches another page from now on; what shows stays until that one answers.
    func follow(_ watch: @escaping (ServerConnection) -> ScreenWatch<Value>) {
        makeWatch = watch
        next?.pause()
        next = self.watch?.connection.map(watch)
        next?.resume()
    }

    func read() -> Shown {
        let connection = PaneEntries.connection(place.serverId, root.coordinator)
        let servesPlaces = connection.map { $0.serverCapabilities == nil || $0.offersPlaces } ?? false
        if let connection, servesPlaces {
            if tree?.connection !== connection { tree = connection.placeTree }
            tree?.resume()
        }
        // Behind the lock only the tree is followed, which has the name for the cover.
        guard !ScopedLockService.shared.isLocked(place.lockTarget) else {
            pause()
            return .locked
        }
        guard let connection else { return .says(.serverUnavailable, isGone: false) }
        if !servesPlaces {
            (watch, tree) = (nil, nil)
            return .says(.empty(
                title: String(localized: "Not Available Here"),
                systemImage: IconRole.statusWarning.appleName,
                message: String(localized: "This server doesn\u{2019}t serve project pages.")
            ), isGone: false)
        }
        if tree?.value?.isArchived(place.placeId) == true {
            // Made anew once the place is restored.
            watch = nil
            return .says(.missing(
                title: ServerPlaceWords.inArchive, systemImage: IconRole.entityArchive.appleName, message: ServerPlaceWords.archived, retry: nil
            ), isGone: true)
        }
        // It would call a page it does not know gone.
        if let version = connection.serverCapabilities?.places?.version, version < since {
            watch = nil
            return .says(.failed(title: String(localized: "Update Oppi on Your Computer"), message: ServerPlaceWords.olderServer, retry: askAgain), isGone: false)
        }
        if let next {
            next.resume()
            if next.connection !== connection || next.value != nil || next.end != nil {
                watch?.pause()
                (watch, self.next) = (next, nil)
            }
        }
        let watch = watch.flatMap { $0.connection === connection ? $0 : nil } ?? makeWatch(connection)
        self.watch = watch
        watch.resume()
        if watch.end == .gone {
            return .says(.missing(
                title: String(localized: "No Longer Here"), systemImage: IconRole.statusWarning.appleName, message: gone, retry: nil
            ), isGone: true)
        }
        if let value = watch.value {
            let isOld = watch.end != nil || watch.isUnreached
            return .page(value, on: connection, PlaceNotice(place.serverId, on: connection, isOld: isOld, root: root))
        }
        if let unpaired = UnpairedServerState.loadState(connection: connection, root: root) { return .says(unpaired, isGone: false) }
        let message: String?
        if case .refused(let words) = watch.end {
            message = words
        } else if watch.isUnreached {
            message = String(localized: "Your computer can\u{2019}t be reached.")
        } else {
            return .says(.loading(nil), isGone: false)
        }
        return .says(.failed(title: String(localized: "Unable to Load"), message: message, retry: askAgain), isGone: false)
    }

    private var askAgain: RetryAction {
        RetryAction { [weak self] in Task { await self?.retry() } }
    }

    func pause() {
        watch?.pause()
        next?.pause()
    }

    /// Watches anew, and asks the server for everything else it says.
    func retry() async {
        if let watch, watch.end != nil || watch.value == nil { watch.retry() }
        await root.coordinator.refreshServer(place.serverId, force: true)
    }
}

/// Why a page that shows may be out of date, in the words of All Sessions.
enum PlaceNotice: Equatable {
    case unpaired(PairedServer)
    case waking(String)
    case saved(String)

    /// `retry`: how to ask again on the screen that says it.
    func text(retry: String) -> String {
        switch self {
        case .unpaired(let server): DevicePairingState.unpairedTitle(serverName: server.name)
        case .waking(let name): ConnectionAvailability.wakingTitle(serverName: name)
        case .saved(let name): String(localized: "Showing saved data from \(name). \(retry)")
        }
    }

    /// `isOld`: the page is not followed now.
    @MainActor
    init?(_ serverId: String, on connection: ServerConnection, isOld: Bool, root: AppRootEnvironment) {
        guard let server = root.coordinator.serverStore.server(for: serverId) else { return nil }
        if connection.devicePairing == .rejected {
            self = .unpaired(server)
        } else if connection.isWakingServer {
            self = .waking(server.name)
        } else if isOld {
            self = .saved(server.name)
        } else {
            return nil
        }
    }
}
