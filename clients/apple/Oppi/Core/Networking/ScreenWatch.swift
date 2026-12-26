import Observation
import UIKit

/// One page of a screens-stream entry, held as a value (`ServerPlaces`) while a screen keeps this.
/// The last value stays while the connection is away or the watch is paused; the stream sends the
/// watch again as it reconnects, and the current value comes back.
@MainActor @Observable
final class ScreenWatch<Value: Decodable & Equatable> {
    /// Why the server stopped answering.
    enum End: Equatable {
        /// There is no such page any more.
        case gone
        /// The server has no such entry, or refused the page's value, in its words.
        case refused(String?)
    }

    private(set) var value: Value?
    private(set) var end: End?

    /// The server is not reached, or its last refresh failed: what the app has of it may be out of date.
    /// While the first connect attempt is still to come, this stays false so screens show loading instead of an early error.
    var isUnreached: Bool {
        guard let connection else { return true }
        if connection.apiClient == nil { return connection.isUnreached }
        return connection.isUnreached
            || connection.workspaceStore.lastSyncFailed
            || stream?.health.isLost == true
    }

    @ObservationIgnored private(set) weak var connection: ServerConnection?
    @ObservationIgnored private let entry: String
    @ObservationIgnored private let scope: String
    @ObservationIgnored private let page: String
    @ObservationIgnored private let drawsNow: (ServerConnection) -> [String]?
    /// Hears each value before a screen does.
    @ObservationIgnored private let onValue: (Value) -> Void
    /// What the watch said it draws.
    @ObservationIgnored private(set) var draws: [String]?
    @ObservationIgnored private var stream: PluginScreenStream?
    @ObservationIgnored private var watchId: String?
    @ObservationIgnored private var replica = PluginScreenReplica()
    /// Ends a first load the server never answers, as a plugin page does; a later value still counts.
    @ObservationIgnored private var stall: Task<Void, Never>?
    /// The server was reached at the last pass.
    @ObservationIgnored private var wasReached = false
    @ObservationIgnored nonisolated(unsafe) private var foreground: NSObjectProtocol?

    /// `draws`: what this app draws of the page on that server; once it changes the page is watched anew.
    init(
        entry: String, scope: String = "server", page: String,
        draws: @escaping (ServerConnection) -> [String]? = { _ in nil }, connection: ServerConnection,
        onValue: @escaping (Value) -> Void = { _ in }
    ) {
        self.entry = entry
        self.scope = scope
        self.page = page
        drawsNow = draws
        self.onValue = onValue
        self.connection = connection
        foreground = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.askAgainIfGone() }
        }
    }

    isolated deinit {
        pause()
        if let foreground { NotificationCenter.default.removeObserver(foreground) }
    }

    /// A page can be back without a word: a role given again, a place restored. One that is gone is
    /// asked for again as the server is reached again and as the app comes to the front.
    private func askAgainIfGone() {
        if end == .gone { end = nil }
    }

    /// Watches while the server takes this device: a refused pairing would only be refused again.
    /// A screen calls it in each `updateProperties()`, so pairing again watches again.
    func resume() {
        guard let connection, connection.devicePairing != .rejected else { return pause() }
        let isReached = connection.serverHealth().transportState == .connected
        if isReached, !wasReached { askAgainIfGone() }
        wasReached = isReached
        let draws = drawsNow(connection)
        if watchId != nil, draws != self.draws { pause() }
        guard watchId == nil, end == nil else { return }
        // Read so the screen's pass runs again once the connection has a route to stream over.
        _ = connection.apiClient
        if stream == nil { stream = PluginScreenStream.shared(for: connection) }
        guard let stream else { return }
        self.draws = draws
        watchId = stream.watch(entry: entry, scope: scope, page: page, draws: draws) { [weak self] in self?.receive($0) }
        guard value == nil else { return }
        stall = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(15))) != nil, let self, value == nil, end == nil else { return }
            end = .refused(String(localized: "Your computer did not answer."))
        }
    }

    /// Whether the last `resume()` asked the server: it doesn't without credentials or once the pairing was
    /// refused, and then no value and no end comes.
    var isWatching: Bool { watchId != nil }

    /// Ends the watch until `resume()`, which asks a server that refused it once more.
    func pause() {
        stall?.cancel()
        if case .refused = end { end = nil }
        if let watchId { stream?.unwatch(watchId) }
        watchId = nil
    }

    /// Watches anew after the server stopped answering, without waiting for its own next try.
    func retry() {
        pause()
        end = nil
        resume()
        stream?.reconnect()
    }

    /// Runs `action` for `row` of the page, as the server sent it.
    func act(_ action: String, row: String?, values: [PluginScreenValue]?) async -> PluginScreenStream.Result {
        guard let stream, let watchId else { return .init(ok: false, message: String(localized: "Connection lost. Try again.")) }
        return await stream.act(watch: watchId, action: action, row: row, values: values)
    }

    /// Sends an answer the page has already taken from the person, also once this is paused
    /// (`PluginScreenStream.deliver`).
    func deliver(
        _ action: String, row: String?, values: [PluginScreenValue]?,
        completion: @escaping @MainActor (PluginScreenStream.Result) -> Void
    ) {
        guard let stream, let watchId else {
            return completion(.init(ok: false, message: String(localized: "Connection lost. Try again.")))
        }
        stream.deliver(watch: watchId, action: action, row: row, values: values, completion: completion)
    }

    private func receive(_ message: PluginScreenServerMessage) {
        switch message {
        case .value, .ops:
            do {
                let next = try replica.apply(message, as: Value.self)
                if next != value {
                    next.map(onValue)
                    value = next
                }
                end = nil
            } catch {
                // An unfaithful copy: start over with a fresh value.
                pause()
                if case .value = message { end = .refused(nil) } else { resume() }
            }
        case .failed(_, let message):
            end = .refused(message)
        case .ended(_, let reason):
            watchId = nil
            if reason == "gone" { value = nil }
            end = reason == "gone" ? .gone : .refused(nil)
        case .result, .authRenewResult, .unknown:
            break
        }
    }
}

extension ServerConnection {
    /// The server's tree of places, one watch for the sidebar and every page that names a place;
    /// it lasts while one of them holds it.
    var placeTree: ScreenWatch<PlaceTree> {
        if let heldPlaceTree { return heldPlaceTree }
        let tree = ScreenWatch<PlaceTree>(
            entry: ServerPlaces.treeEntry, page: ServerPlaces.treePage, draws: { $0.placeDraws }, connection: self,
            onValue: { [weak self] tree in
                guard let self, let serverId = currentServerId else { return }
                scopedLocks.rememberProjects(
                    serverId: serverId, parents: Dictionary(uniqueKeysWithValues: tree.places.map { ($0.id, $0.parent ?? "") }),
                    isPrivate: Dictionary(uniqueKeysWithValues: tree.places.compactMap { place in place.private.map { (place.id, $0) } })
                )
            }
        )
        heldPlaceTree = tree
        return tree
    }

    /// Follows the tree for the locks while one of its projects is locked, or a Private one would be, whatever
    /// shows: a project moved into a locked one, and one made Private, is locked at once.
    func followLockedProjects() {
        guard let currentServerId, offersPlaces,
              scopedLocks.hasWorkspaceLock(on: currentServerId) || scopedLocks.locksPrivate(on: currentServerId) else {
            lockedPlaceTree = nil
            return
        }
        lockedPlaceTree = placeTree
        lockedPlaceTree?.resume()
    }
}
