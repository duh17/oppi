import Foundation
import Testing
@testable import Oppi

/// What a session list's Pinned section lists: pinned sessions in pin order, a session listed
/// once (a pinned lead takes its thread out of the usual sections), only a workspace's own pins
/// in its list, and what becomes of a pin whose session is old or deleted.
@Suite("Session list Pinned")
struct SessionListPinnedTests {
    private func session(
        _ id: String,
        parent: String? = nil,
        workspace: String = "oppi",
        worktree: String? = nil,
        status: SessionStatus = .ready,
        created: TimeInterval = 100
    ) -> Session {
        var session = Session(
            id: id,
            workspaceId: workspace,
            name: id,
            status: status,
            createdAt: Date(timeIntervalSince1970: created),
            lastActivity: Date(timeIntervalSince1970: created + 1),
            currentTurnStartedAt: status == .busy ? Date(timeIntervalSince1970: created) : nil,
            messageCount: 3,
            tokens: TokenUsage(input: 0, output: 0),
            cost: 1,
            parentSessionId: parent
        )
        session.worktreeId = worktree
        return session
    }

    private func pin(_ id: String, _ target: PaneRoute, status: PinStatus = .ok) -> Pin {
        Pin(id: id, target: target, label: nil, createdAt: 1, status: status)
    }

    private func plan(
        _ pins: [Pin],
        loaded: [Session],
        known: [Session] = [],
        scope: SessionListPinned.Scope = .allSessions,
        isFoldOpen: Bool = false,
        isEditing: Bool = false
    ) -> SessionListPinned.Plan {
        let byId = Dictionary((loaded + known).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pinned = pins.compactMap { pin in
            SessionListPinned.target(of: pin, scope: scope, lookup: { byId[$0] }).map { (pinId: pin.id, target: $0) }
        }
        return SessionListPinned.plan(pinned: pinned, loaded: loaded, isFoldOpen: isFoldOpen, isEditing: isEditing)
    }

    /// The usual sections the way All Sessions builds them, from what Pinned leaves.
    private func usualSections(_ sessions: [Session], leaving claimed: Set<String>) -> SessionListSplit<SessionListEntry> {
        let attention: (Session) -> SessionListAttentionCounts = { _ in .none }
        return SessionInboxGrouping.split(
            items: SessionListEntries.threads(listed: sessions.filter { !claimed.contains($0.id) }, loaded: sessions),
            session: \.representative,
            attention: { attention($0.session) },
            sectionKind: { $0.sectionKind(attention: attention) },
            yourTurnOrder: { $0.yourTurnOrder(attention: attention) }
        )
    }

    @Test func pinnedSessionsListInPinOrderWhateverTheirStatus() {
        let sessions = [
            session("nanny", status: .ready),
            session("lead", status: .busy),
            session("old-fix", status: .stopped),
            session("review", status: .error),
        ]
        let result = plan(
            ["old-fix", "nanny", "review", "lead"].map { pin("pin-\($0)", .session($0)) },
            loaded: sessions
        )

        #expect(result.listed.map(\.entry?.session.id) == ["old-fix", "nanny", "review", "lead"])
        #expect(result.listed.map(\.pinId) == ["pin-old-fix", "pin-nanny", "pin-review", "pin-lead"])
    }

    /// A pinned lead's row leaves Working, and its thread goes with it: its children stay out of
    /// the usual sections instead of each turning into a row linked to the lead.
    @Test func aPinnedLeadTakesItsThreadOutOfTheUsualSections() throws {
        let sessions = [
            session("lead", status: .busy, created: 10),
            session("worker", parent: "lead", status: .busy, created: 20),
            session("reviewer", parent: "lead", status: .stopped, created: 30),
            session("fixer", parent: "worker", status: .ready, created: 40),
            session("nanny", status: .ready, created: 50),
            session("other", status: .busy, created: 60),
        ]
        let result = plan([pin("pin-lead", .session("lead"))], loaded: sessions)

        let lead = try #require(result.listed.first?.entry)
        #expect(result.listed.count == 1)
        #expect(lead.thread?.members.map(\.id) == ["lead", "worker", "reviewer", "fixer"], "The lead's row carries its thread")
        #expect(result.claimed == ["lead", "worker", "reviewer", "fixer"])

        let usual = usualSections(sessions, leaving: result.claimed)
        #expect(usual.working.map(\.session.id) == ["other"])
        #expect(usual.yourTurn.map(\.session.id) == ["nanny"])
        #expect(usual.stopped.isEmpty)
        let listed = (usual.yourTurn + usual.working + usual.stopped).map(\.session.id)
        #expect(!listed.contains { result.claimed.contains($0) }, "Each session is listed once: \(listed)")
    }

    /// A pinned worker gets its own row, and its lead's thread stays whole below: the thread is
    /// the whole launch tree, so it still counts the worker.
    @Test func aPinnedWorkerLeavesItsLeadsThreadWhole() {
        let sessions = [
            session("lead", status: .busy, created: 10),
            session("worker", parent: "lead", status: .busy, created: 20),
        ]
        let result = plan([pin("pin-worker", .session("worker"))], loaded: sessions)

        #expect(result.listed.map(\.entry?.session.id) == ["worker"])
        #expect(result.listed.first?.entry?.thread == nil, "A worker roots no thread")
        #expect(result.claimed == ["worker"])
        let usual = usualSections(sessions, leaving: result.claimed)
        #expect(usual.working.map(\.session.id) == ["lead"])
        #expect(usual.working.first?.thread?.members.map(\.id) == ["lead", "worker"])
    }

    /// A listed pin's thread keeps its own row and drops the members that list at their own
    /// pins: a pinned worker is one row, and its lead's strip still counts it.
    @Test func aPinnedThreadLeavesTheMembersWithPinnedRowsOfTheirOwnOut() {
        let entries = ["lead", "worker", "reviewer"].map { id in
            SessionListEntry(session: session(id), thread: nil, outsideRoot: nil)
        }
        let rows = SessionListPinned.threadRows(entries, rootID: "lead", listed: ["lead", "worker"])
        #expect(rows.map(\.id) == ["lead", "reviewer"])
        #expect(SessionListPinned.threadRows(entries, rootID: "lead", listed: ["lead"]).map(\.id)
            == ["lead", "worker", "reviewer"], "with no pinned worker, the thread lists every member")
    }

    @Test func aWorkspaceListShowsOnlyItsOwnSessionPins() {
        let loaded = [
            session("build", workspace: "oppi"),
            session("coach", workspace: "kypu"),
            session("feature", workspace: "oppi", worktree: "wt_feature"),
        ]
        let pins = [
            pin("pin-build", .session("build")),
            pin("pin-coach", .session("coach")),
            pin("pin-feature", .session("feature")),
            pin("pin-docs", .files(workspace: "oppi", path: "docs")),
            pin("pin-thread", .thread("build")),
            pin("pin-oppi", .sessions(workspace: "oppi")),
        ]

        #expect(plan(pins, loaded: loaded, scope: .workspace("oppi")).listed.map(\.entry?.session.id) == ["build", "feature"],
                "A workspace's own sessions, in any worktree")
        #expect(plan(pins, loaded: loaded, scope: .workspace("kypu")).listed.map(\.entry?.session.id) == ["coach"])
        #expect(plan(pins, loaded: loaded).listed.map(\.entry?.session.id) == ["build", "coach", "feature"],
                "All Sessions lists every session pin, and no other kind")
    }

    /// A thing lists in its pin's place in All Sessions, also one that is gone, folds with the rest and takes no
    /// session out of the list.
    @Test func aPinnedThingListsAmongTheSessionsOfAllSessionsOnly() {
        let sessions = (1...5).map { session("s\($0)", created: TimeInterval($0)) }
        let pins = [pin("pin-plan", .thing("plan"))] + (1...5).map { pin("pin-\($0)", .session("s\($0)")) }
            + [pin("pin-old", .thing("old"), status: .missing)]
        let closed = plan(pins, loaded: sessions)
        #expect(closed.leading.map(\.pinId) == ["pin-plan", "pin-1", "pin-2", "pin-3", "pin-4"])
        #expect(closed.leading.first?.content == .thing("plan"))
        #expect(closed.folded.map(\.pinId) == ["pin-5", "pin-old"])
        #expect(closed.claimed == ["s1", "s2", "s3", "s4"])
        #expect(plan(pins, loaded: sessions, scope: .workspace("oppi")).leading.map(\.pinId) == (1...5).map { "pin-\($0)" })
    }

    /// A session stopped before the list's recent days is not loaded; once its record is read,
    /// it lists as Stopped. A deleted session's pin lists nowhere, even while this device still
    /// holds its record, and neither does one nothing has named yet.
    @Test func anArchivedPinListsAsStoppedAndADeletedOneNowhere() throws {
        let loaded = [session("nanny"), session("gone")]
        let archived = session("q3-retro", status: .stopped, created: 1)
        let pins = [
            pin("pin-retro", .session("q3-retro")),
            pin("pin-gone", .session("gone"), status: .missing),
            pin("pin-unread", .session("not-read-yet")),
            pin("pin-nanny", .session("nanny")),
        ]

        let result = plan(pins, loaded: loaded, known: [archived])
        #expect(result.listed.map(\.pinId) == ["pin-retro", "pin-nanny"])
        let retro = try #require(result.listed.first?.entry?.session)
        #expect(SessionStatusKind.resolve(session: retro, seenAt: nil) == .stopped)
        #expect(plan(pins, loaded: loaded, known: [archived], scope: .workspace("oppi")).listed.map(\.pinId)
            == ["pin-retro", "pin-nanny"], "Its record names its workspace")
        #expect(!result.claimed.contains("gone"), "A deleted session's pin takes nothing out of the list")
    }

    /// Five pins and one more list whole; past that, the rest fold behind one row, and a folded
    /// pin's session stays in its usual section until the fold opens. Edit lists every pin as one
    /// row, without its thread strip.
    @Test func pinsPastTheFirstFiveFoldAndStayInTheirSectionsUntilOpened() {
        let sessions = (1...7).map { session("s\($0)", created: TimeInterval($0)) }
            + [session("child", parent: "s1", created: 20)]
        let pins = (1...7).map { pin("pin-\($0)", .session("s\($0)")) }

        let six = plan(Array(pins.prefix(6)), loaded: sessions)
        #expect(six.leading.count == 6 && six.folded.isEmpty, "A sixth pin lists rather than fold alone")

        let closed = plan(pins, loaded: sessions)
        #expect(closed.leading.map(\.pinId) == (1...5).map { "pin-\($0)" })
        #expect(closed.folded.map(\.pinId) == ["pin-6", "pin-7"])
        #expect(closed.listed.count == 5)
        #expect(closed.claimed == ["s1", "child", "s2", "s3", "s4", "s5"], "Folded pins keep their sessions in the usual sections")

        let open = plan(pins, loaded: sessions, isFoldOpen: true)
        #expect(open.listed.map(\.pinId) == (1...7).map { "pin-\($0)" })
        #expect(open.claimed.isSuperset(of: ["s6", "s7"]))

        let editing = plan(pins, loaded: sessions, isEditing: true)
        #expect(editing.leading.count == 7 && editing.folded.isEmpty, "Edit lists every pin to move")
        #expect(editing.listed.allSatisfy { $0.entry?.thread == nil }, "Edit moves one row per pin")
        #expect(editing.claimed.contains("child"), "The lead's thread stays out of the usual sections while editing")
    }

    /// Pinned threads open through the same expansion as the usual sections: a pinned orchestrator's lead
    /// card folds its stopped members under its own fold keyed by the lead's id, and opening that fold lists
    /// them. A stopped pinned worker's own row never appears inside the card's fold.
    @Test func pinnedThreadsFoldLeadCardStoppedMembersAndOpenThem() throws {
        var workerStopped = session("worker-stopped", parent: "lead", status: .stopped, created: 30)
        workerStopped.lastActivity = Date(timeIntervalSince1970: 40)
        var workerError = session("worker-error", parent: "lead", status: .stopped, created: 31)
        workerError.lastActivity = Date(timeIntervalSince1970: 35)
        workerError.programStatus = ProgramStatus(state: .error, message: "boom", since: Date(timeIntervalSince1970: 35))
        var tail = session("tail-stopped", parent: "orch", status: .stopped, created: 5)
        tail.lastActivity = Date(timeIntervalSince1970: 50)
        let sessions = [
            session("orch", status: .busy, created: 1),
            session("lead", parent: "orch", status: .busy, created: 10),
            session("worker", parent: "lead", status: .busy, created: 20),
            workerStopped,
            workerError,
            tail,
        ]
        let result = plan([pin("pin-orch", .session("orch"))], loaded: sessions)
        let pinned = try #require(result.listed.first?.entry)
        let ownRows = result.ownRowSessionIds
        func expand(_ roots: Set<String>, folds: [String: Bool]) -> (rows: [SessionListEntry], folds: [String: Bool]) {
            SessionListEntries.expanded(
                [pinned], expandedRoots: roots, stoppedFolds: folds, attention: { _ in .none }
            )
        }
        // `appendPinned` expands the pin's thread and drops members that have pinned rows of their own.
        func rows(_ roots: Set<String>, folds: [String: Bool]) -> [SessionListEntry] {
            SessionListPinned.threadRows(
                expand(roots, folds: folds).rows, rootID: pinned.session.id, listed: ownRows
            )
        }
        let closed = expand(["orch", "lead"], folds: [:])
        #expect(rows(["orch", "lead"], folds: [:]).map(\.id) == [
            "orch", "lead", "worker", "stopped-members:lead", "stopped-members:orch",
        ])
        #expect(closed.folds["lead"] == false, "The pinned lead card's fold settles closed")
        let cardFold = try #require(rows(["orch", "lead"], folds: closed.folds).compactMap(\.stoppedFold).first { $0.rootId == "lead" })
        #expect(cardFold.count == 1 && cardFold.errors == 1 && !cardFold.isOpen)
        let open = rows(["orch", "lead"], folds: closed.folds.merging(["lead": true]) { _, new in new })
        #expect(open.map(\.id) == [
            "orch", "lead", "worker", "stopped-members:lead", "worker-stopped", "worker-error",
            "stopped-members:orch",
        ])
        #expect(open.map(\.depth) == [0, 1, 2, 2, 2, 2, 1])
        #expect(open.filter(\.isLastSibling).map(\.id) == ["worker-error"])
    }
}
