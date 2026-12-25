import UIKit

// Pins in the session lists: the Pinned section at the top of All Sessions and
// of a workspace's list. `SessionListPinned` decides what it lists and which
// sessions leave the usual sections; `SessionListCollection` draws it
// (`Snapshot.appendPinned`). Its rows are session rows, one line each, so a
// pinned session keeps its row's tap, swipes, and menu, Unpin included; a
// pinned thing of a server with places has a row of its own among them.

/// The Pinned section of one session list. The list's collection draws the
/// rows and forwards the header's Edit and Edit mode's removals and moves to
/// `PinsSection`, which saves them on Done.
///
/// A session the list's recent days no longer hold (it stopped before them)
/// is read once, so its pin still names it; a read that fails is asked again
/// the next time the list appears.
@MainActor
final class SessionListPinsSection: PinsSection {
    struct Hooks {
        let connection: @MainActor () -> ServerConnection?
        /// Opens a pinned session the way the list's row does.
        let open: @MainActor (Session) -> Void
        let setEditing: @MainActor (Bool) -> Void
        let changed: @MainActor () -> Void
        /// Opens a pinned thing the way its link does; for a list that has any (`SessionListPinned`).
        var openThing: @MainActor (String) -> Void = { _ in }
    }

    let scope: SessionListPinned.Scope
    private let sessions: Sessions
    private let connection: @MainActor () -> ServerConnection?
    private let changed: @MainActor () -> Void

    /// The sessions a pin can name: the list's loaded ones, then the records
    /// read for pinned sessions the list does not hold.
    @MainActor
    private final class Sessions {
        var loaded: [String: Session] = [:]
        var read: [String: Session] = [:]
        /// Read or being read; a failed read leaves when the list appears again.
        var asked: Set<String> = []
        /// Reads still running: appearing again asks again for a failed read, never for
        /// one that is already on its way.
        var reading: Set<String> = []

        func session(_ id: String) -> Session? {
            loaded[id] ?? read[id]
        }
    }

    init(serverId: String, scope: SessionListPinned.Scope, presenter: UIViewController, hooks: Hooks) {
        let sessions = Sessions()
        self.scope = scope
        self.sessions = sessions
        connection = hooks.connection
        changed = hooks.changed
        super.init(serverId: serverId, identifierPrefix: "workspace.sessionList", presenter: presenter, hooks: .init(
            connection: hooks.connection,
            shows: { pin in
                SessionListPinned.target(of: pin, scope: scope, lookup: { sessions.session($0) }) != nil
            },
            open: { pin, _ in
                switch SessionListPinned.target(of: pin, scope: scope, lookup: { sessions.session($0) }) {
                case .session(let session)?: hooks.open(session)
                case .thing(let id)?: hooks.openThing(id)
                case nil: break
                }
            },
            paneSource: { [weak presenter] in presenter?.viewIfLoaded },
            // Pinned stays open; the pins past its first few fold instead (`SessionListPinned`).
            isCollapsed: { false },
            setCollapsed: { _ in },
            setEditing: hooks.setEditing,
            changed: hooks.changed
        ))
    }

    /// What Pinned lists this pass, or nil when it lists nothing (no pins
    /// here, or a server without pins). `loaded` is every session the list
    /// has loaded, across workspaces; `isFoldOpen` is the list's choice for the
    /// fold of the pins past the first few. Call from `updateProperties()`.
    func plan(loaded: [Session], isFoldOpen: Bool) -> SessionListPinned.Plan? {
        sessions.loaded = Dictionary(loaded.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        readUnloadedSessions()
        guard let pins = shownPins() else { return nil }
        let pinned = pins.compactMap { pin in
            SessionListPinned.target(of: pin, scope: scope, lookup: { sessions.session($0) })
                .map { (pinId: pin.id, target: $0) }
        }
        return SessionListPinned.plan(pinned: pinned, loaded: loaded, isFoldOpen: isFoldOpen, isEditing: isEditing)
    }

    /// The list appears again: a session whose read failed is asked again, and what a thing is called.
    func retryUnreadSessions() {
        ThingNames.shared.refresh()
        sessions.asked = Set(sessions.read.keys).union(sessions.reading)
    }

    /// Reads, once each, every pinned session the list does not hold, so its
    /// pin names it. A session the server no longer has reads nothing: its
    /// pin says it is gone on the next list read.
    private func readUnloadedSessions() {
        guard let connection = connection(), connection.pinsAvailable, let api = connection.apiClient else { return }
        for pin in connection.pins.pins {
            guard case .session(let id) = pin.target, pin.status != .missing,
                  sessions.session(id) == nil, !sessions.asked.contains(id) else { continue }
            // A pin this list's scope cannot show is not read: a workspace list reads a
            // session pin only when this device does not already place it elsewhere.
            if let placed = connection.sessionStore.session(id: id),
               SessionListPinned.session(for: pin, scope: scope, lookup: { _ in placed }) == nil {
                continue
            }
            sessions.asked.insert(id)
            sessions.reading.insert(id)
            Task { [weak self, sessions] in
                let record = try? await api.getSessionRecord(sessionId: id)
                sessions.reading.remove(id)
                guard let record else { return }
                sessions.read[id] = record
                self?.changed()
            }
        }
    }
}
