import Foundation

// MARK: - Inbox threads

/// One launch tree among the sessions a list has loaded.
struct SessionThreadRollup: Sendable, Equatable {
    let root: Session
    /// Root first, then descendants in launch order.
    let members: [Session]

    var descendants: ArraySlice<Session> { members.dropFirst() }

    /// What an open thread lists after its root, in two groups (`Member`: depth 1 is a first-level row).
    ///
    /// - `live`: members that are not stopped, in the order the list's own sections use: the
    ///   Your Turn ones (blocked, done, idle) first, sorted by
    ///   `SessionListPresentation.yourTurnOrder` (the most recent wait on the person first, then the id),
    ///   then the Working ones, sorted by `compareWorking`, then the failed ones, newest first: a failure
    ///   never lists ahead of running work. The section is the one the list
    ///   classifies by (`activeSectionKind`), without this device's seen state, so a glance
    ///   never reorders the rows, and neither a working member's activity ticking nor a waiting
    ///   member's does.
    /// - `stopped`: the stopped members, most recent activity first, as the list sorts stopped rows.
    ///
    /// A stopped member under a live one (a lead's finished worker) stays in that member's branch: it lists
    /// in `live`, after its live siblings, so a lead's card counts and lists every one of its sessions.
    /// Only stopped members with no live ancestor below the root list in `stopped`.
    ///
    /// The two counts read members as the thread card does (`SessionListClassification.settledKind`), where
    /// one that stopped on an error is an error, not stopped: `stoppedInLive` counts the stopped members in
    /// `live` that did not, so the thread's fold can say it holds only part of the thread's stopped sessions,
    /// and `errorsInStopped` counts the members in `stopped` that did, so the fold can count them apart.
    ///
    /// A group is a forest. A member's parent is its nearest ancestor in the same group, skipping
    /// the root and members of the other group; with none it is first level (depth 1). A member
    /// therefore keeps its depth under a parent listed in its group, and a live grandchild whose
    /// parent is stopped hangs off the nearest live ancestor, or sits at depth 1. Children follow
    /// their parent directly, and a branch sorts where its most urgent member would, as a thread
    /// does in the list's sections. A parent cycle never reaches a first-level member: those
    /// members are listed last, at depth 1, so every descendant appears exactly once.
    typealias Member = (session: Session, depth: Int)

    /// Whether a row sits behind an open lead card's fold: Done (open or stopped), Error, and Stopped do;
    /// working, idle, and blocked rows stay above it.
    static func foldsBehindCardFold(_ status: SessionStatusKind) -> Bool {
        switch status {
        case .done, .error, .stopped: true
        case .working, .idle, .needsApproval, .question, .signIn: false
        }
    }

    /// An open lead card's rows in tree order: working, idle, and blocked members above its fold; Done
    /// (open or stopped), Error, and stopped members behind it. `done`, `stopped`, and `errors` count the
    /// behind-fold rows by the status word each row shows.
    func cardListing(
        attention: (Session) -> SessionListAttentionCounts
    ) -> (above: [Session], behind: [Session], done: Int, stopped: Int, errors: Int) {
        var above: [Session] = []
        var behind: [Session] = []
        var done = 0
        var stopped = 0
        var errors = 0
        for member in descendants {
            let classification = SessionListPresentation.classify(member, attention: attention(member))
            let status = classification.status
            if classification.section != nil, !Self.foldsBehindCardFold(status) {
                above.append(member)
                continue
            }
            behind.append(member)
            switch status {
            case .done: done += 1
            case .error: errors += 1
            case .stopped, .working, .idle, .needsApproval, .question, .signIn: stopped += 1
            }
        }
        return (above: above, behind: behind, done: done, stopped: stopped, errors: errors)
    }

    func listing(
        attention: (Session) -> SessionListAttentionCounts
    ) -> (live: [Member], stopped: [Member], stoppedInLive: Int, errorsInStopped: Int) {
        var live: [Session] = []
        var stopped: [Session] = []
        // Stopped members that stopped on an error, which the thread card counts as errors.
        var erroredIds: Set<String> = []
        // Section of each live member, as the list classifies a row.
        var sectionById: [String: SessionListActiveSectionKind] = [:]
        // Live members that failed.
        var failedIds: Set<String> = []
        for member in descendants {
            let classification = SessionListPresentation.classify(member, attention: attention(member))
            guard let section = classification.section else {
                stopped.append(member)
                if classification.stoppedOnError { erroredIds.insert(member.id) }
                continue
            }
            live.append(member)
            sectionById[member.id] = section
            if classification.status == .error { failedIds.insert(member.id) }
        }
        // A stopped member whose ancestors below the root include a live one lists in that branch.
        let byId = Dictionary(members.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func hasLiveAncestor(_ session: Session) -> Bool {
            var parentId = session.parentSessionId
            var seen: Set<String> = [session.id]
            while let id = parentId, id != root.id, seen.insert(id).inserted, let ancestor = byId[id] {
                if sectionById[id] != nil { return true }
                parentId = ancestor.parentSessionId
            }
            return false
        }
        let underLive = stopped.filter(hasLiveAncestor)
        let underLiveIds = Set(underLive.map(\.id))
        let folded = stopped.filter { !underLiveIds.contains($0.id) }
        // The list's stopped sort: most recent activity first.
        func stoppedPrecedes(_ lhs: Session, _ rhs: Session) -> Bool {
            if lhs.lastActivity != rhs.lastActivity { return lhs.lastActivity > rhs.lastActivity }
            return lhs.id < rhs.id
        }
        return (
            forest(live + underLive) { lhs, rhs in
                switch (sectionById[lhs.id], sectionById[rhs.id]) {
                case (nil, nil): return stoppedPrecedes(lhs, rhs)
                case (nil, _?): return false
                case (_?, nil): return true
                case let (lhsSection?, rhsSection?):
                    let lhsFailed = failedIds.contains(lhs.id)
                    if lhsFailed != failedIds.contains(rhs.id) { return !lhsFailed }
                    if lhsSection != rhsSection { return lhsSection == .yourTurn }
                    if lhsSection == .working { return SessionListPresentation.compareWorking(lhs, rhs) }
                    return SessionListPresentation.yourTurnOrder(lhs) < SessionListPresentation.yourTurnOrder(rhs)
                }
            },
            forest(folded, precedes: stoppedPrecedes),
            underLive.count { !erroredIds.contains($0.id) },
            folded.count { erroredIds.contains($0.id) }
        )
    }

    /// `group` as an outline ordered by `precedes` (a strict total order).
    private func forest(_ group: [Session], precedes: (Session, Session) -> Bool) -> [Member] {
        let groupIds = Set(group.map(\.id))
        let byId = Dictionary(members.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var childrenByParent: [String: [Session]] = [:]
        var firstLevel: [Session] = []
        for session in group {
            // Nearest ancestor in this group. The walk passes over the root and members of the other
            // group, and ends at a missing parent or a cycle.
            var parentId = session.parentSessionId
            var seen: Set<String> = [session.id]
            var listedParent: String?
            while let id = parentId, seen.insert(id).inserted, let ancestor = byId[id] {
                if groupIds.contains(id) { listedParent = id; break }
                parentId = ancestor.parentSessionId
            }
            if let listedParent {
                childrenByParent[listedParent, default: []].append(session)
            } else {
                firstLevel.append(session)
            }
        }

        // The member of a branch that sorts first stands for the whole branch.
        var leaders: [String: Session] = [:]
        func leader(_ session: Session) -> Session {
            if let known = leaders[session.id] { return known }
            var winner = session
            for child in childrenByParent[session.id] ?? [] {
                let candidate = leader(child)
                if precedes(candidate, winner) { winner = candidate }
            }
            leaders[session.id] = winner
            return winner
        }
        func ordered(_ sessions: [Session]) -> [Session] {
            sessions.sorted { precedes(leader($0), leader($1)) }
        }

        var rows: [Member] = []
        var listed: Set<String> = []
        func visit(_ session: Session, depth: Int) {
            guard listed.insert(session.id).inserted else { return }
            rows.append((session, depth))
            for child in ordered(childrenByParent[session.id] ?? []) { visit(child, depth: depth + 1) }
        }
        for session in ordered(firstLevel) { visit(session, depth: 1) }
        for session in group.sorted(by: precedes) where !listed.contains(session.id) {
            rows.append((session, 1))
            listed.insert(session.id)
        }
        return rows
    }

    /// Subagents whose failure is over, so the strip counts them as stopped (idle while not stopped). A failure
    /// is an ended subagent, not one that waits on the person: it reads as an error only until this device opens
    /// it (`seenAt`), a day passes, or `recentEndCount` others end after it. Running again clears it on its own.
    /// Its row and the stopped fold keep saying Error.
    ///
    /// "After it" is read from the members as they are now, idle ones included, so a dot can come back while one
    /// of the later ones runs again. A lead's card asks about its own branch only.
    func expiredFailures(now: Date = Date(), seenAt: (Session) -> Date) -> Set<String> {
        func endedAt(_ member: Session) -> Date { member.programStatus?.since ?? member.lastActivity }
        var failed: [Session] = []
        var ended: [Date] = []
        for member in descendants {
            switch SessionListPresentation.classify(member).settledKind {
            case .error:
                failed.append(member)
                ended.append(endedAt(member))
            case .idle, .done, .stopped: ended.append(endedAt(member))
            case .working, .needsApproval, .question, .signIn: break
            }
        }
        guard !failed.isEmpty else { return [] }
        return Set(failed.filter { member in
            let end = endedAt(member)
            return end <= seenAt(member) || now.timeIntervalSince(end) >= Self.failureLifetime
                || ended.count { $0 > end } >= Self.recentEndCount
        }.map(\.id))
    }

    /// A failure keeps its dot while it is one of this many subagents that ended last.
    static let recentEndCount = 3
    static let failureLifetime: TimeInterval = 24 * 60 * 60

    var latestActivity: Date { members.lazy.map(\.lastActivity).max() ?? root.lastActivity }
    var totalCost: Double { members.reduce(0) { $0 + $1.cost } }
    /// Distinct workspaces the loaded members run in; above 1 marks a cross-workspace thread.
    var workspaceCount: Int { Set(members.compactMap(\.workspaceId)).count }

    /// Where the thread lists in Your Turn: whether any live member needs an answer, under the root's id since
    /// the thread is the root's row, at the wait of its most recently waiting live member. A member that is
    /// still working does not wait on the person, so its streaming activity never moves the thread. A thread
    /// with nothing waiting falls back to the root's own state.
    func yourTurnOrder(attention: (Session) -> SessionListAttentionCounts) -> SessionYourTurnOrder {
        var blocked = false
        var newest: Date?
        for member in members {
            let classification = SessionListPresentation.classify(member, attention: attention(member))
            blocked = blocked || classification.isBlocked
            guard classification.section == .yourTurn else { continue }
            let waiting = SessionListPresentation.waitingSince(member)
            newest = newest.map { max($0, waiting) } ?? waiting
        }
        return SessionYourTurnOrder(
            isBlocked: blocked,
            waitingSince: newest ?? SessionListPresentation.waitingSince(root),
            id: root.id
        )
    }
}

enum SessionThreadGrouping {
    /// Group sessions by launch root. A session whose parent is not loaded is a
    /// root, so a partial list never hides sessions. Roots keep input order.
    static func rollups(from sessions: [Session]) -> [SessionThreadRollup] {
        let byId = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var rootIdBySession: [String: String] = [:]

        func rootId(of session: Session) -> String {
            if let known = rootIdBySession[session.id] { return known }
            var path = [session.id]
            var visited: Set<String> = [session.id]
            var current = session
            var root: String?
            while let parentId = current.parentSessionId,
                  let parent = byId[parentId],
                  visited.insert(parent.id).inserted {
                if let known = rootIdBySession[parent.id] {
                    root = known
                    break
                }
                path.append(parent.id)
                current = parent
            }
            // Every session on the walk shares one root, so a parent cycle still
            // resolves to a single thread.
            let resolved = root ?? current.id
            for id in path { rootIdBySession[id] = resolved }
            return resolved
        }

        var membersByRoot: [String: [Session]] = [:]
        var rootOrder: [String] = []
        for session in sessions {
            let root = rootId(of: session)
            if membersByRoot[root] == nil { rootOrder.append(root) }
            membersByRoot[root, default: []].append(session)
        }

        return rootOrder.compactMap { rootId in
            guard let root = byId[rootId], let members = membersByRoot[rootId] else { return nil }
            let descendants = members
                .filter { $0.id != rootId }
                .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            return SessionThreadRollup(root: root, members: [root] + descendants)
        }
    }

    /// Root of the launch tree `sessionId` belongs to among the loaded `sessions`: the session
    /// itself when it has no loaded parent. Nil when `sessionId` is not among them.
    static func rootId(of sessionId: String, in sessions: [Session]) -> String? {
        // The rollup's own root, so a parent cycle resolves to the root the list shows for it.
        rollups(from: sessions).first { rollup in rollup.members.contains { $0.id == sessionId } }?.root.id
    }

    /// The first parent on `sessionId`'s chain that is not among `sessions`, so a caller can load
    /// it and find the whole chain. Nil when the chain is complete or `sessionId` is not among them.
    static func missingAncestorId(of sessionId: String, in sessions: [Session]) -> String? {
        let byId = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var current = byId[sessionId]
        var visited: Set<String> = [sessionId]
        while let parentId = current?.parentSessionId, visited.insert(parentId).inserted {
            guard let parent = byId[parentId] else { return parentId }
            current = parent
        }
        return nil
    }

    /// Thread section: a blocked member anywhere > any member working > any member
    /// idle > stopped. A root that is idle or stopped while a child works still
    /// lists the thread as Working, so detached hand-offs stay visible.
    static func sectionKind(
        for rollup: SessionThreadRollup,
        attention: (Session) -> SessionListAttentionCounts
    ) -> SessionListActiveSectionKind? {
        var sawWorking = false
        var sawYourTurn = false
        for member in rollup.members {
            let classification = SessionListPresentation.classify(member, attention: attention(member))
            if classification.isBlocked { return .yourTurn }
            sawWorking = sawWorking || classification.section == .working
            sawYourTurn = sawYourTurn || classification.section == .yourTurn
        }
        if sawWorking { return .working }
        return sawYourTurn ? .yourTurn : nil
    }
}

// MARK: - List entries

/// One row of a session list, the same in All Sessions and a workspace list.
/// In Threads layout a launch tree is listed once, at its root; a session whose
/// root belongs to another list links to that root instead of folding away.
struct SessionListEntry: Sendable, Equatable, Identifiable {
    let session: Session
    /// Loaded launch tree this session roots; nil when it has no loaded children or in Flat List.
    let thread: SessionThreadRollup?
    /// Root of this session's thread when that root is not in this list.
    let outsideRoot: Session?
    /// Indent level: 0 for every list row, 1 for a direct child of an open thread's root (a lead), 2 for
    /// every session listed in an open lead's card, however deep it runs.
    var depth = 0
    /// The thread this row roots is open, so its children are listed after it.
    var isExpanded = false
    /// The last row listed in its lead's card, so its tree guide ends at its icon.
    var isLastSibling = false
    /// Set on the row that folds an open thread's stopped members; `session` is the thread root.
    var stoppedFold: SessionThreadStoppedFold?

    var id: String { stoppedFold?.rowID ?? session.id }

    /// Session that dates the row and orders the stopped groups: a thread by its latest member. Your Turn
    /// orders rows by `yourTurnOrder` instead, so a thread whose workers stream holds its place.
    var representative: Session {
        guard let thread else { return session }
        var representative = session
        representative.lastActivity = thread.latestActivity
        return representative
    }

    /// Where this row lists in Your Turn: a thread when any of its live members needs an answer or waits.
    func yourTurnOrder(attention: (Session) -> SessionListAttentionCounts) -> SessionYourTurnOrder {
        guard let thread else { return SessionListPresentation.yourTurnOrder(session, attention: attention(session)) }
        return thread.yourTurnOrder(attention: attention)
    }

    /// A thread sits where its most urgent member would; a plain row by its own state.
    func sectionKind(attention: (Session) -> SessionListAttentionCounts) -> SessionListActiveSectionKind? {
        if let thread {
            return SessionThreadGrouping.sectionKind(for: thread, attention: attention)
        }
        return SessionListPresentation.activeSectionKind(for: session, attention: attention(session))
    }
}

/// The row at the end of an open thread that folds its stopped members.
struct SessionThreadStoppedFold: Sendable, Equatable {
    let rootId: String
    /// The folded members that stopped, apart from `errors`: what the thread card counts as stopped.
    let count: Int
    /// The folded members that stopped on an error, which the thread card counts as errors.
    var errors = 0
    /// The stopped members are listed after this row.
    let isOpen: Bool
    /// Other stopped members list in live leads' cards, so `count` is not all of the thread's stopped ones.
    var othersInCards = false
    /// Done rows folded behind an open lead card's fold; a thread-level fold leaves this zero.
    var done = 0

    /// List item id; never a session id, so it cannot collide with a member's row.
    var rowID: String { "stopped-members:\(rootId)" }
}

/// What a list does about the scroll a thread link asked for, snapshot by snapshot.
enum SessionThreadLinkScroll {
    enum Step: Equatable {
        /// The root is in the list: scrolled to it, done.
        case scroll
        /// The root is not in the list yet and sessions are still loading: try the next snapshot.
        case wait
        /// Sessions have loaded and the root is not among them (an old stopped thread, say): nothing to wait for.
        case drop
    }

    static func step(rootIsListed: Bool, sessionsHaveLoaded: Bool) -> Step {
        if rootIsListed { return .scroll }
        return sessionsHaveLoaded ? .drop : .wait
    }
}

enum SessionListEntries {
    /// One plain row per session: search results, which never fold into threads.
    static func flat(_ sessions: [Session]) -> [SessionListEntry] {
        sessions.map { SessionListEntry(session: $0, thread: nil, outsideRoot: nil) }
    }

    /// The rows of `entries` with each thread in `expandedRoots` open, and the folds they settled, in one
    /// pass: each open thread's `listing` is built once for both.
    ///
    /// A thread's rows are its root row, its live members, then one fold row for its stopped members and,
    /// when the fold is open, those members. Each member is its own row, indented by `depth`; order and depth
    /// rules are `SessionThreadRollup.listing`. Members that run in another workspace are listed too: a thread
    /// is the whole launch tree, not the part this list's workspace shows. Other entries pass through.
    ///
    /// `stoppedFolds` holds what the person chose for a thread's fold (true: open), by root id; `folds` also
    /// carries the state every open thread's unset fold settled to, for the owner to keep: a thread opens with
    /// its fold open when it has nothing live (the strip's chevron is then its only fold), and closed when it
    /// lists live members above its stopped ones. Settling the first state a thread opens with keeps its rows
    /// steady after that: a member starting or stopping changes which rows the thread lists, never whether the
    /// stopped ones are folded away, so a thread whose last live member stops does not unfold its stopped rows
    /// inline. A settled or chosen entry is kept as it is, so passing `folds` back changes nothing.
    ///
    /// A settled (or chosen) open fold lists the thread's stopped members under its fold row. A thread with
    /// nothing live and no closed fold of its own has no fold row at all: it lists its stopped members
    /// directly, since its strip's chevron is the only fold there is and a second card would repeat what the
    /// strip already says. A thread that lists live members above its stopped ones keeps the fold, so a big
    /// thread does not bury them. `attention` supplies each member's pending asks, which make it blocked.
    ///
    /// The fold row is an entry whose `session` is the root and whose `stoppedFold` is set.
    /// A thread with no stopped member has no fold row.
    ///
    /// A first-level member with descendants of its own (a lead) rolls them up: its row carries them as a
    /// thread of their own (its card), and lists them under it only while `expandedRoots` holds the lead, so
    /// every lead's card starts closed. An open card lists its branch's working, idle, and blocked members in
    /// tree order at depth 2, then one fold row for its Done, Error, and stopped members, and, while that
    /// fold is open, those members after it. A card with nothing above its fold lists them directly, as a
    /// thread does. Its fold settles and stays settled in `stoppedFolds` under the lead's id, the way a
    /// thread's settles under its root's. So a thread shows at most two levels under its root and no card
    /// sits inside another. When some stopped members list in live leads' cards, the thread's fold says so
    /// (`othersInCards`).
    static func expanded(
        _ entries: [SessionListEntry],
        expandedRoots: Set<String>,
        stoppedFolds: [String: Bool],
        attention: (Session) -> SessionListAttentionCounts
    ) -> (rows: [SessionListEntry], folds: [String: Bool]) {
        guard !expandedRoots.isEmpty else { return (entries, stoppedFolds) }
        var folds = stoppedFolds
        var rows: [SessionListEntry] = []
        rows.reserveCapacity(entries.count)
        for entry in entries {
            guard let thread = entry.thread, expandedRoots.contains(entry.session.id) else {
                rows.append(entry)
                continue
            }
            var root = entry
            root.isExpanded = true
            rows.append(root)
            let listing = thread.listing(attention: attention)
            func rolledUp(_ outline: [SessionThreadRollup.Member], folds: inout [String: Bool]) -> [SessionListEntry] {
                Self.rolledUp(
                    outline[...], expandedRoots: expandedRoots, stoppedFolds: &folds, attention: attention
                )
            }
            rows.append(contentsOf: rolledUp(listing.live, folds: &folds))
            guard !listing.stopped.isEmpty else { continue }
            // Nothing live, and no closed fold of the person's own: the stopped members list directly, under
            // the strip's chevron, rather than behind a row that repeats the strip's count. A fold they
            // closed keeps its row. The settled state is recorded here, so the pass below needs no second
            // `listing`.
            rows.append(contentsOf: Self.settledFold(
                key: entry.session.id,
                session: entry.session,
                depth: 1,
                liveIsEmpty: listing.live.isEmpty,
                stoppedCount: listing.stopped.count - listing.errorsInStopped,
                errors: listing.errorsInStopped,
                othersInCards: listing.stoppedInLive > 0,
                folds: &folds,
                stoppedRows: { (map: inout [String: Bool]) in
                    rolledUp(listing.stopped, folds: &map)
                }
            ))
        }
        return (rows, folds)
    }

    /// Settles a stopped-members fold under `key` (`folds[key] ?? liveIsEmpty`) and returns the fold row plus
    /// its stopped rows while open, or the stopped rows directly when nothing live has the fold open.
    private static func settledFold(
        key: String,
        session: Session,
        depth: Int,
        liveIsEmpty: Bool,
        stoppedCount: Int,
        errors: Int,
        done: Int = 0,
        othersInCards: Bool = false,
        folds: inout [String: Bool],
        stoppedRows: (inout [String: Bool]) -> [SessionListEntry]
    ) -> [SessionListEntry] {
        let state = folds[key] ?? liveIsEmpty
        folds[key] = state
        var rows: [SessionListEntry] = []
        if !(liveIsEmpty && state) {
            rows.append(SessionListEntry(
                session: session,
                thread: nil,
                outsideRoot: nil,
                depth: depth,
                stoppedFold: SessionThreadStoppedFold(
                    rootId: key,
                    count: stoppedCount,
                    errors: errors,
                    isOpen: state,
                    othersInCards: othersInCards,
                    done: done
                )
            ))
        }
        if state {
            rows.append(contentsOf: stoppedRows(&folds))
        }
        return rows
    }

    /// The rows of one outline (`SessionThreadRollup.listing`'s order and depths): each first-level member
    /// with descendants carries its whole branch as its card's thread, and lists it at depth 2 only while
    /// `expandedRoots` holds it. The branch's working, idle, and blocked members list in tree order, then its
    /// fold row for Done, Error, and stopped members and, when open, those members. The last session row
    /// listed in the card ends its tree guide.
    private static func rolledUp(
        _ outline: ArraySlice<SessionThreadRollup.Member>,
        expandedRoots: Set<String>,
        stoppedFolds: inout [String: Bool],
        attention: (Session) -> SessionListAttentionCounts
    ) -> [SessionListEntry] {
        var rows: [SessionListEntry] = []
        var index = outline.startIndex
        while index < outline.endIndex {
            let lead = outline[index].session
            var end = index + 1
            while end < outline.endIndex, outline[end].depth > 1 { end += 1 }
            let branch = outline[(index + 1)..<end]
            let isOpen = !branch.isEmpty && expandedRoots.contains(lead.id)
            let thread = branch.isEmpty ? nil : SessionThreadRollup(root: lead, members: [lead] + branch.map(\.session))
            rows.append(SessionListEntry(
                session: lead,
                thread: thread,
                outsideRoot: nil,
                depth: 1,
                isExpanded: isOpen
            ))
            if isOpen, let thread {
                let listing = thread.cardListing(attention: attention)
                var cardRows: [SessionListEntry] = listing.above.map {
                    SessionListEntry(session: $0, thread: nil, outsideRoot: nil, depth: 2)
                }
                if !listing.behind.isEmpty {
                    cardRows.append(contentsOf: Self.settledFold(
                        key: lead.id,
                        session: lead,
                        depth: 2,
                        liveIsEmpty: listing.above.isEmpty,
                        stoppedCount: listing.stopped,
                        errors: listing.errors,
                        done: listing.done,
                        folds: &stoppedFolds,
                        stoppedRows: { _ in
                            listing.behind.map {
                                SessionListEntry(session: $0, thread: nil, outsideRoot: nil, depth: 2)
                            }
                        }
                    ))
                }
                if let lastShown = cardRows.lastIndex(where: { $0.stoppedFold == nil }) {
                    cardRows[lastShown].isLastSibling = true
                }
                rows.append(contentsOf: cardRows)
            }
            index = end
        }
        return rows
    }

    /// Thread rows for the sessions a list shows (`listed`). Launch trees are
    /// built over every loaded session (`loaded`), so a thread keeps members
    /// that run in another workspace or worktree. A listed root carries its
    /// whole tree; a listed descendant of a listed root folds away; a listed
    /// session whose root is not listed stays a row linked to that root.
    /// Output keeps `listed` order.
    static func threads(listed: [Session], loaded: [Session]) -> [SessionListEntry] {
        let listedIds = Set(listed.map(\.id))
        var pool = listed
        var seen = listedIds
        for session in loaded where seen.insert(session.id).inserted {
            pool.append(session)
        }

        var rollupByMember: [String: SessionThreadRollup] = [:]
        for rollup in SessionThreadGrouping.rollups(from: pool) {
            for member in rollup.members {
                rollupByMember[member.id] = rollup
            }
        }

        return listed.compactMap { session in
            guard let rollup = rollupByMember[session.id] else {
                return SessionListEntry(session: session, thread: nil, outsideRoot: nil)
            }
            if rollup.root.id == session.id {
                return SessionListEntry(
                    session: session,
                    thread: rollup.descendants.isEmpty ? nil : rollup,
                    outsideRoot: nil
                )
            }
            if listedIds.contains(rollup.root.id) { return nil }
            return SessionListEntry(session: session, thread: nil, outsideRoot: rollup.root)
        }
    }
}

// MARK: - Agents

/// Sessions launched by the same saved Agent; `agentId == nil` is plain Pi.
struct SessionThreadAgentGroup: Sendable, Equatable, Identifiable {
    let agentId: String?
    let agentIcon: IconChoice?
    /// A member's id, for the Pi avatar's per-session rendering.
    let sampleSessionId: String
    let count: Int

    var id: String { agentId ?? "pi" }

    /// Largest group first; ties keep first-launch order.
    static func groups(_ sessions: [Session]) -> [SessionThreadAgentGroup] {
        var order: [String] = []
        var byKey: [String: (agentId: String?, icon: IconChoice?, sample: String, count: Int)] = [:]
        for session in sessions {
            let agentId = session.launch?.agentId
            let key = agentId ?? "pi"
            if var existing = byKey[key] {
                existing.count += 1
                byKey[key] = existing
            } else {
                order.append(key)
                byKey[key] = (agentId, session.launch?.agentIcon, session.id, 1)
            }
        }
        return order.enumerated()
            .compactMap { index, key in byKey[key].map { (index, $0) } }
            .sorted { $0.1.count != $1.1.count ? $0.1.count > $1.1.count : $0.0 < $1.0 }
            .map { SessionThreadAgentGroup(agentId: $0.1.agentId, agentIcon: $0.1.icon, sampleSessionId: $0.1.sample, count: $0.1.count) }
    }
}
