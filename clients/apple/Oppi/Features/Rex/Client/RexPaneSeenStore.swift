import Foundation
import Observation

/// Per-device record of when each Rex pane's outcome was last seen.
///
/// Mirrors `SessionSeenLedger` for native Oppi sessions: a `done` or `error`
/// status shows its unseen green or red indicator until the user opens or views
/// that pane, and stays seen until a newer outcome finishes after the last view.
/// Persisted in `UserDefaults` so seen state survives app relaunches without
/// hiding panes that finished while the user was away.
@MainActor @Observable
final class RexPaneSeenStore {
    static let shared = RexPaneSeenStore()
    static let storageKey = "\(AppIdentifiers.subsystem).ssh.terminal.rex.seen"
    static let retention: TimeInterval = SessionSeenLedgerStorage.retention

    struct PaneKey: Hashable, Sendable {
        let sessionID: String
        let blockID: String

        var storageID: String { "\(sessionID)|\(blockID)" }
    }

    private(set) var seenAtByPane: [String: Date] = [:]
    /// Panes currently shown on screen, keyed by viewer token so multiple split
    /// panes or windows never clear each other's viewing state.
    private(set) var viewingPanes: [UUID: PaneKey] = [:]

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let storageKey: String

    init(
        defaults: UserDefaults? = .standard,
        storageKey: String = RexPaneSeenStore.storageKey
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        if let defaults,
           let data = defaults.data(forKey: storageKey),
           let saved = try? JSONDecoder().decode([String: Date].self, from: data) {
            seenAtByPane = saved
        }
    }

    /// When this device last saw `(sessionID, blockID)`. Returns `.distantFuture`
    /// while the pane is actively shown on screen; returns `nil` when the pane
    /// has never been viewed on this device.
    func seenAt(sessionID: String, blockID: String) -> Date? {
        let key = PaneKey(sessionID: sessionID, blockID: blockID)
        if viewingPanes.values.contains(key) { return .distantFuture }
        return seenAtByPane[key.storageID]
    }

    /// The pane `viewer` is currently marked as viewing, if any.
    func viewingPane(for viewer: UUID) -> PaneKey? {
        viewingPanes[viewer]
    }

    /// Marks `(sessionID, blockID)` seen at `max(now, outcomeAt)`. Passing the
    /// pane's newest record timestamp (`outcomeAt`) ensures host/device clock
    /// skew cannot leave a just-viewed outcome unseen.
    func markSeen(
        sessionID: String,
        blockID: String,
        outcomeAt: Date? = nil,
        now: Date = Date()
    ) {
        let key = PaneKey(sessionID: sessionID, blockID: blockID)
        let date = outcomeAt.map { max(now, $0) } ?? now
        if let existing = seenAtByPane[key.storageID], date <= existing { return }
        seenAtByPane[key.storageID] = date
        save(now: now)
    }

    /// Sets the pane `viewer` is actively viewing (`nil` when leaving or hiding).
    /// Leaving marks the previous pane seen through `previousOutcomeAt` so an
    /// outcome that arrived while watching stays seen after leaving; entering
    /// marks the new pane seen through `outcomeAt`.
    func setViewing(
        sessionID: String?,
        blockID: String?,
        viewer: UUID,
        outcomeAt: Date? = nil,
        previousOutcomeAt: Date? = nil,
        now: Date = Date()
    ) {
        let next = sessionID.flatMap { session in
            blockID.map { PaneKey(sessionID: session, blockID: $0) }
        }
        let previous = viewingPanes[viewer]
        guard next != previous else { return }
        if let previous {
            markSeen(
                sessionID: previous.sessionID,
                blockID: previous.blockID,
                outcomeAt: previousOutcomeAt,
                now: now
            )
        }
        if let next {
            viewingPanes[viewer] = next
            markSeen(
                sessionID: next.sessionID,
                blockID: next.blockID,
                outcomeAt: outcomeAt,
                now: now
            )
        } else {
            viewingPanes.removeValue(forKey: viewer)
        }
    }

    func reset() {
        viewingPanes = [:]
        seenAtByPane = [:]
        defaults?.removeObject(forKey: storageKey)
    }

    private func save(now: Date) {
        guard let defaults else { return }
        let cutoff = now.addingTimeInterval(-Self.retention)
        let pruned = seenAtByPane.filter { $0.value >= cutoff }
        if pruned != seenAtByPane { seenAtByPane = pruned }
        defaults.set(try? JSONEncoder().encode(pruned), forKey: storageKey)
    }
}

/// Owns one terminal screen's viewing slot in `RexPaneSeenStore` and clears it
/// automatically on `deinit`.
@MainActor
final class RexPaneSeenViewer {
    let id = UUID()
    let store: RexPaneSeenStore

    init(store: RexPaneSeenStore = .shared) {
        self.store = store
    }

    isolated deinit {
        store.setViewing(sessionID: nil, blockID: nil, viewer: id)
    }
}
