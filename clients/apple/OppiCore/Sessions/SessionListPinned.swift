import Foundation

/// What a session list's Pinned section lists (All Sessions, a workspace's list), and which
/// sessions it takes out of the list's usual sections (Your Turn, Working, the stopped days,
/// older history).
///
/// Pinned lists its sessions in pin order, whatever their status: each row shows its own
/// status. A session is listed once. While Pinned lists a session, its own row leaves its
/// usual section, and a pinned session that roots a thread takes the thread with it: the
/// strip and the child rows list under its pinned row. A pin Pinned does not list now (past
/// the fold while the fold is closed) leaves its session in its usual section, so a pin never
/// puts a session out of sight.
///
/// All Sessions lists every pinned thing of a server with places among its sessions, one row each, also one
/// that is gone: no other screen of such a server lists its pins.
///
/// All Sessions lists every session pin it can name; a workspace's list only those whose
/// session runs in that workspace, in any worktree. A deleted session's pin is listed in no
/// session list: there is no session to show, and the Pinned screen keeps the pin as Not
/// found, where Remove Pin clears it, so no pin goes without the person asking. A session
/// the list's recent days no longer hold (it stopped before them) is listed as Stopped once
/// its record is read: getting back to it is what its pin is for.
enum SessionListPinned {
    enum Scope: Equatable, Sendable {
        case allSessions
        case workspace(String)
    }

    /// Pins listed before the fold row. One pin more is listed without a fold: its row is
    /// no taller than the fold row that would stand for it.
    static let leadingCount = 5

    /// What a pin this section lists is of.
    enum Target: Sendable {
        case session(Session)
        case thing(String)
    }

    /// One pin's row: the pin, and its session's entry with the thread the session roots, or its thing.
    struct Row: Equatable, Sendable {
        enum Content: Equatable, Sendable {
            case session(SessionListEntry)
            case thing(String)
        }

        let pinId: String
        let content: Content

        var entry: SessionListEntry? {
            if case .session(let entry) = content { entry } else { nil }
        }
    }

    struct Plan: Equatable, Sendable {
        /// Listed first, in pin order.
        let leading: [Row]
        /// The pins after the fold row, in pin order, listed while it is open; empty when
        /// there is no fold.
        let folded: [Row]
        let isFoldOpen: Bool
        /// Sessions whose own rows Pinned lists, and the members of the threads they root:
        /// the list's usual sections leave them out.
        let claimed: Set<String>

        /// The rows Pinned lists now.
        var listed: [Row] { isFoldOpen ? leading + folded : leading }

        /// The sessions Pinned lists as rows of their own.
        var ownRowSessionIds: Set<String> { Set(listed.compactMap(\.entry?.session.id)) }
    }

    /// A listed pin's thread as its rows: the pin's own row, then the members of its thread
    /// that have no pinned row of their own — a pinned worker lists once, at its own pin, and
    /// the lead's strip still counts it. `listed` is `Plan.ownRowSessionIds`.
    static func threadRows(_ entries: [SessionListEntry], rootID: String, listed: Set<String>) -> [SessionListEntry] {
        entries.filter { $0.id == rootID || !listed.contains($0.id) }
    }

    /// The session `pin` lists in a list of `scope`: a session pin whose session `lookup`
    /// knows, in the list's workspace for a workspace's list. Nil for any other pin, and for
    /// a session the server says is gone.
    static func session(for pin: Pin, scope: Scope, lookup: (String) -> Session?) -> Session? {
        guard case .session(let id) = pin.target,
              pin.status != .missing, pin.status != .workspaceMissing,
              let session = lookup(id) else { return nil }
        switch scope {
        case .allSessions:
            return session
        case .workspace(let workspaceId):
            return session.workspaceId == workspaceId ? session : nil
        }
    }

    /// What `pin` lists in a list of `scope`: its session (`session(for:scope:lookup:)`), or a thing in All Sessions.
    static func target(of pin: Pin, scope: Scope, lookup: (String) -> Session?) -> Target? {
        if case .thing(let id) = pin.target { return scope == .allSessions ? .thing(id) : nil }
        return session(for: pin, scope: scope, lookup: lookup).map(Target.session)
    }

    /// The section for `pinned`, what the list's pins are of, in the order it shows them.
    /// `loaded` holds every session the list has loaded, across workspaces, so a pinned
    /// session's thread keeps its members wherever they run. While editing, every pin is
    /// listed as one row with no thread strip, so each moves as one row.
    static func plan(
        pinned: [(pinId: String, target: Target)],
        loaded: [Session],
        isFoldOpen: Bool,
        isEditing: Bool
    ) -> Plan {
        // A pinned session the list read on its own (older than its recent days) roots a thread too.
        var pool = loaded
        var known = Set(loaded.map(\.id))
        for pin in pinned {
            if case .session(let session) = pin.target, known.insert(session.id).inserted { pool.append(session) }
        }
        var threadByRoot: [String: SessionThreadRollup] = [:]
        for rollup in SessionThreadGrouping.rollups(from: pool) where !rollup.descendants.isEmpty {
            threadByRoot[rollup.root.id] = rollup
        }

        let rows = pinned.map { pin in
            let content: Row.Content = switch pin.target {
            case .session(let session):
                .session(SessionListEntry(session: session, thread: isEditing ? nil : threadByRoot[session.id], outsideRoot: nil))
            case .thing(let id):
                .thing(id)
            }
            return Row(pinId: pin.pinId, content: content)
        }
        let folds = !isEditing && rows.count > leadingCount + 1
        let plan = Plan(
            leading: folds ? Array(rows.prefix(leadingCount)) : rows,
            folded: folds ? Array(rows.dropFirst(leadingCount)) : [],
            isFoldOpen: folds && isFoldOpen,
            claimed: []
        )
        var claimed: Set<String> = []
        for session in plan.listed.compactMap(\.entry?.session) {
            claimed.insert(session.id)
            if let thread = threadByRoot[session.id] {
                claimed.formUnion(thread.members.map(\.id))
            }
        }
        return Plan(leading: plan.leading, folded: plan.folded, isFoldOpen: plan.isFoldOpen, claimed: claimed)
    }
}
