import UIKit

extension ServerConnection {
    /// Chat views whose `/server/info` `chat` entry sets `inLists: true`, so their summary tallies
    /// stand on a session's row in lists. Empty on an ordinary server without `inLists`.
    var listTallyEntryIds: Set<String> {
        Set((serverCapabilities?.pluginChat ?? []).filter { $0.inLists == true }.map(\.id))
    }
}

/// Watches `oppi.chat` (`scope: "session:<id>"`, `page: "list"`) for session rows that stay on
/// screen on servers with an `inLists` chat view, and notifies the list only when a session's
/// tallies actually change so only that row redraws. Last known tallies stay in memory while the
/// screen lives, and rows that scroll past quickly start no watch. Servers without `inLists` start
/// no watches at all.
@MainActor
final class SessionListTalliesWatcher {
    struct Key: Hashable {
        let serverId: String
        let sessionId: String
    }

    private struct CellRegistration {
        let key: Key
        weak var connection: ServerConnection?
    }

    private struct ActiveWatch {
        let stream: PluginScreenStream
        let watchId: String
        var replica = PluginScreenReplica()
    }

    private struct WeakConnection {
        weak var value: ServerConnection?
    }

    /// Called only when a session's tallies change, so the list reconfigures only that row.
    var onTalliesChanged: (@MainActor (_ sessionId: String, _ tallies: [PluginScreenTally]) -> Void)?

    /// Brief dwell before starting a watch so rows scrolling by quickly start no watch.
    var watchStartDelay: Duration = .milliseconds(80)

    /// Currently active watch ids by `(serverId, sessionId)`.
    var watches: [Key: String] {
        activeWatches.mapValues(\.watchId)
    }

    private var activeWatches: [Key: ActiveWatch] = [:]
    private var pendingStarts: [Key: Task<Void, Never>] = [:]
    /// Last known non-zero tallies per session while this screen lives.
    private var cachedTallies: [Key: [PluginScreenTally]] = [:]
    /// Sessions whose `oppi.chat` watch ended with `gone`; skipped until the server reconnects or the
    /// list has been without them, as one archived and restored has.
    private var goneKeys: Set<Key> = []
    /// Tracks servers observed disconnected so a reconnect clears their `goneKeys`.
    private var wasDisconnected: [String: Bool] = [:]
    private var isActive = true
    private var cells: [ObjectIdentifier: CellRegistration] = [:]
    private var refCounts: [Key: Int] = [:]
    private var connectionsByKey: [Key: WeakConnection] = [:]

    isolated deinit {
        stopAll()
    }

    /// Last known non-zero tallies for `sessionId` from views listed with `inLists: true`, in index
    /// order. Returns `[]` without starting a watch when the server has no `inLists` chat view.
    func tallies(for sessionId: String, connection: ServerConnection?) -> [PluginScreenTally] {
        guard let connection, let serverId = Self.serverId(of: connection) else { return [] }
        guard !connection.listTallyEntryIds.isEmpty else { return [] }
        return cachedTallies[Key(serverId: serverId, sessionId: sessionId)] ?? []
    }

    /// Pure extraction of non-zero tallies from an `oppi.chat` index page for views in `allowedEntryIds`.
    static func tallies(
        in page: PluginScreenPage,
        sessionId: String,
        allowedEntryIds: Set<String>
    ) -> [PluginScreenTally] {
        guard !allowedEntryIds.isEmpty else { return [] }
        return ChatViews.pills(in: page, sessionId: sessionId)
            .filter { allowedEntryIds.contains($0.id) }
            .flatMap(\.visibleTallies)
    }

    /// Records that `cell` is now on screen for `sessionId`, scheduling a watch after a brief dwell
    /// only when its server lists an `inLists` chat view and the watcher is active.
    func willDisplay(cell: UICollectionViewCell, sessionId: String, connection: ServerConnection?) {
        let cellId = ObjectIdentifier(cell)
        if let previous = cells.removeValue(forKey: cellId) {
            release(previous.key)
        }
        guard let connection, let serverId = Self.serverId(of: connection) else { return }
        let key = Key(serverId: serverId, sessionId: sessionId)
        cells[cellId] = CellRegistration(key: key, connection: connection)
        refCounts[key, default: 0] += 1
        connectionsByKey[key] = WeakConnection(value: connection)
        scheduleWatchIfNeeded(for: key, connection: connection)
    }

    /// Releases the watch contribution for `cell` as it leaves the screen, keeping cached tallies
    /// in memory while the screen lives.
    func didEndDisplaying(cell: UICollectionViewCell) {
        let cellId = ObjectIdentifier(cell)
        guard let previous = cells.removeValue(forKey: cellId) else { return }
        release(previous.key)
    }

    /// Reconciles active watches with current server capabilities (e.g. when `/server/info`
    /// arrives after cells were already displayed). `listed` is what the list holds as this pass
    /// begins, on screen or not: a gone session missing there is asked about again when it returns.
    func syncVisibleWatches(listed: @autoclosure () -> Set<String>? = nil) {
        if !goneKeys.isEmpty, let listed = listed() {
            goneKeys = goneKeys.filter { listed.contains($0.sessionId) }
        }
        guard isActive else { return }
        for (key, count) in refCounts where count > 0 {
            guard let connection = connectionsByKey[key]?.value else {
                stopWatch(for: key)
                continue
            }
            let connected = connection.serverHealth().transportState == .connected
            if !connected {
                wasDisconnected[key.serverId] = true
            } else if wasDisconnected[key.serverId] == true {
                wasDisconnected[key.serverId] = false
                goneKeys = goneKeys.filter { $0.serverId != key.serverId }
            }
            if connection.listTallyEntryIds.isEmpty {
                stopWatch(for: key)
                if cachedTallies.removeValue(forKey: key)?.isEmpty == false {
                    onTalliesChanged?(key.sessionId, [])
                }
            } else {
                scheduleWatchIfNeeded(for: key, connection: connection)
            }
        }
    }

    /// Pauses all watches while the list is off screen, and resumes visible ones when it returns.
    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active {
            syncVisibleWatches()
        } else {
            cancelAllActiveWatches()
        }
    }

    /// Stops and drops every watch, visible cell registration, and cached tally.
    func stopAll() {
        cells.removeAll()
        refCounts.removeAll()
        connectionsByKey.removeAll()
        cachedTallies.removeAll()
        goneKeys.removeAll()
        wasDisconnected.removeAll()
        cancelAllActiveWatches()
    }

    private static func serverId(of connection: ServerConnection) -> String? {
        connection.currentServerId ?? connection.workspaceStore.activeServerId
    }

    private func scheduleWatchIfNeeded(for key: Key, connection: ServerConnection) {
        guard isActive,
              !goneKeys.contains(key),
              activeWatches[key] == nil,
              pendingStarts[key] == nil,
              !connection.listTallyEntryIds.isEmpty else { return }
        let delay = watchStartDelay
        pendingStarts[key] = Task { [weak self, weak connection] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, let connection else { return }
            self.pendingStarts.removeValue(forKey: key)
            guard self.isActive,
                  (self.refCounts[key] ?? 0) > 0,
                  !connection.listTallyEntryIds.isEmpty else { return }
            self.startWatch(for: key, connection: connection)
        }
    }

    private func startWatch(for key: Key, connection: ServerConnection) {
        guard activeWatches[key] == nil,
              connection.devicePairing != .rejected,
              let stream = PluginScreenStream.shared(for: connection) else { return }
        var assignedId: String?
        let watchId = stream.watch(
            entry: ChatViews.indexEntry,
            scope: ChatViews.scope(sessionId: key.sessionId),
            page: ChatViews.indexPage,
            coalescePing: true
        ) { [weak self, weak connection] message in
            guard let self, let connection, let assignedId else { return }
            self.receive(message, for: key, watchId: assignedId, connection: connection)
        }
        assignedId = watchId
        activeWatches[key] = ActiveWatch(stream: stream, watchId: watchId)
    }

    private func receive(
        _ message: PluginScreenServerMessage,
        for key: Key,
        watchId: String,
        connection: ServerConnection
    ) {
        guard activeWatches[key]?.watchId == watchId else { return }
        switch message {
        case .value, .ops:
            do {
                guard let page = try activeWatches[key]?.replica.apply(message, as: PluginScreenPage.self) else { return }
                let next = Self.tallies(
                    in: page,
                    sessionId: key.sessionId,
                    allowedEntryIds: connection.listTallyEntryIds
                )
                setCachedTallies(next, for: key)
            } catch {
                stopWatch(for: key)
                if case .ops = message {
                    scheduleWatchIfNeeded(for: key, connection: connection)
                }
            }
        case .ended(_, let reason):
            activeWatches.removeValue(forKey: key)
            if reason == "gone" {
                goneKeys.insert(key)
                setCachedTallies([], for: key)
            }
        case .failed, .result, .authRenewResult, .unknown:
            break
        }
    }

    private func setCachedTallies(_ next: [PluginScreenTally], for key: Key) {
        let previous = cachedTallies[key] ?? []
        guard next != previous else { return }
        if next.isEmpty {
            cachedTallies.removeValue(forKey: key)
        } else {
            cachedTallies[key] = next
        }
        onTalliesChanged?(key.sessionId, next)
    }

    private func release(_ key: Key) {
        let next = (refCounts[key] ?? 0) - 1
        if next > 0 {
            refCounts[key] = next
            return
        }
        refCounts.removeValue(forKey: key)
        connectionsByKey.removeValue(forKey: key)
        stopWatch(for: key)
    }

    private func stopWatch(for key: Key) {
        pendingStarts.removeValue(forKey: key)?.cancel()
        if let active = activeWatches.removeValue(forKey: key) {
            active.stream.unwatch(active.watchId)
        }
    }

    private func cancelAllActiveWatches() {
        for task in pendingStarts.values { task.cancel() }
        pendingStarts.removeAll()
        guard !activeWatches.isEmpty else { return }
        let active = activeWatches
        activeWatches.removeAll()
        for watch in active.values { watch.stream.unwatch(watch.watchId) }
    }
}
