import Foundation
import Testing
@testable import Oppi

@Suite("Session threads")
struct SessionThreadsTests {
    private func session(
        _ id: String,
        parent: String? = nil,
        workspace: String = "ws",
        status: SessionStatus = .stopped,
        created: TimeInterval,
        last: TimeInterval? = nil,
        cost: Double = 1
    ) -> Session {
        Session(
            id: id,
            workspaceId: workspace,
            name: id,
            status: status,
            createdAt: Date(timeIntervalSince1970: created),
            lastActivity: Date(timeIntervalSince1970: last ?? created + 1),
            currentTurnStartedAt: status == .busy ? Date(timeIntervalSince1970: created) : nil,
            messageCount: 3,
            tokens: TokenUsage(input: 0, output: 0),
            cost: cost,
            parentSessionId: parent
        )
    }

    private func attentionFree(_: Session) -> SessionListAttentionCounts { .none }

    // MARK: Grouping

    @Test func groupsDescendantsUnderTheirLoadedRootAndOrphansBecomeRoots() {
        let rollups = SessionThreadGrouping.rollups(from: [
            session("grandchild", parent: "child", created: 30),
            session("root", status: .ready, created: 10),
            session("orphan", parent: "not-loaded", created: 5),
            session("child", parent: "root", created: 20),
        ])

        #expect(rollups.map(\.root.id) == ["root", "orphan"])
        #expect(rollups[0].members.map(\.id) == ["root", "child", "grandchild"])
        #expect(rollups[1].members.map(\.id) == ["orphan"])
    }

    // MARK: Thread links

    @Test func aSessionsThreadRootIsTheTopOfItsLoadedChain() {
        let loaded = [
            session("grandchild", parent: "child", created: 30),
            session("root", status: .ready, created: 10),
            session("child", parent: "root", created: 20),
            session("other", status: .ready, created: 5),
        ]

        #expect(SessionThreadGrouping.rootId(of: "grandchild", in: loaded) == "root")
        #expect(SessionThreadGrouping.rootId(of: "root", in: loaded) == "root")
        #expect(SessionThreadGrouping.rootId(of: "other", in: loaded) == "other", "A session with no children is its own root")
        #expect(SessionThreadGrouping.rootId(of: "missing", in: loaded) == nil)
        // With the parent not loaded, the loaded top of the chain stands in for the root.
        #expect(SessionThreadGrouping.rootId(of: "grandchild", in: [loaded[0], loaded[2]]) == "child")
        // A parent cycle resolves both members to the one root the list shows for it.
        let cycle = [session("a", parent: "b", created: 1), session("b", parent: "a", created: 2)]
        let cycleRoot = SessionThreadGrouping.rollups(from: cycle).first?.root.id
        #expect(cycleRoot != nil)
        #expect(SessionThreadGrouping.rootId(of: "a", in: cycle) == cycleRoot)
        #expect(SessionThreadGrouping.rootId(of: "b", in: cycle) == cycleRoot)
    }

    @Test func theMissingAncestorIsTheFirstUnloadedParentOnTheChain() {
        let grandchild = session("grandchild", parent: "child", created: 30)
        let child = session("child", parent: "root", created: 20)
        let root = session("root", status: .ready, created: 10)

        #expect(SessionThreadGrouping.missingAncestorId(of: "grandchild", in: [grandchild]) == "child")
        #expect(SessionThreadGrouping.missingAncestorId(of: "grandchild", in: [grandchild, child]) == "root")
        #expect(SessionThreadGrouping.missingAncestorId(of: "grandchild", in: [grandchild, child, root]) == nil)
        #expect(SessionThreadGrouping.missingAncestorId(of: "absent", in: [root]) == nil)
        // A parent cycle has no end to load.
        let a = session("a", parent: "b", created: 1)
        let b = session("b", parent: "a", created: 2)
        #expect(SessionThreadGrouping.missingAncestorId(of: "a", in: [a, b]) == nil)
    }

    @Test func aThreadLinksScrollEndsWhenTheRootIsListedOrTheSessionsLoadedWithoutIt() {
        func step(listed: Bool, loaded: Bool) -> SessionThreadLinkScroll.Step {
            SessionThreadLinkScroll.step(rootIsListed: listed, sessionsHaveLoaded: loaded)
        }
        #expect(step(listed: true, loaded: false) == .scroll)
        #expect(step(listed: true, loaded: true) == .scroll)
        #expect(step(listed: false, loaded: false) == .wait, "Sessions are still loading: the root may arrive")
        #expect(step(listed: false, loaded: true) == .drop, "Loaded without the root: nothing left to wait for")
    }

    // MARK: List entries

    /// A workspace list: its own sessions are listed, every loaded session feeds the trees.
    @Test func workspaceListShowsThreadsAtTheirRootAndLinksMembersRootedElsewhere() {
        let root = session("root", workspace: "a", status: .ready, created: 10)
        let localChild = session("local-child", parent: "root", workspace: "a", created: 20)
        let remoteChild = session("remote-child", parent: "root", workspace: "b", status: .busy, created: 30)
        let remoteGrandchild = session("remote-grandchild", parent: "remote-child", workspace: "b", created: 40)
        let solo = session("solo", workspace: "b", created: 5)
        let loaded = [root, localChild, remoteChild, remoteGrandchild, solo]

        let inA = SessionListEntries.threads(listed: [root, localChild], loaded: loaded)
        #expect(inA.map(\.id) == ["root"], "A listed child folds under its listed root")
        #expect(inA[0].thread?.members.map(\.id) == ["root", "local-child", "remote-child", "remote-grandchild"])
        #expect(inA[0].thread?.workspaceCount == 2)
        #expect(inA[0].outsideRoot == nil)

        let inB = SessionListEntries.threads(listed: [solo, remoteChild, remoteGrandchild], loaded: loaded)
        #expect(inB.map(\.id) == ["solo", "remote-child", "remote-grandchild"], "Rows keep list order and nothing is hidden")
        #expect(inB[0].thread == nil && inB[0].outsideRoot == nil)
        #expect(inB[1].outsideRoot?.id == "root" && inB[1].thread == nil)
        #expect(inB[2].outsideRoot?.id == "root")
    }

    @Test func flatListAndAllSessionsNeverLinkOutward() {
        let root = session("root", workspace: "a", created: 10)
        let child = session("child", parent: "root", workspace: "b", created: 20)

        let flat = SessionListEntries.flat([root, child])
        #expect(flat.map(\.id) == ["root", "child"])
        #expect(flat.allSatisfy { $0.thread == nil && $0.outsideRoot == nil })

        // All Sessions lists every loaded session, so each thread appears once at its root.
        let all = SessionListEntries.threads(listed: [child, root], loaded: [child, root])
        #expect(all.map(\.id) == ["root"])
        #expect(all[0].thread?.workspaceCount == 2)
    }

    @Test func threadRowSortsByItsLatestMember() {
        let root = session("root", created: 10, last: 11)
        let child = session("child", parent: "root", created: 20, last: 90)
        let entry = SessionListEntries.threads(listed: [root, child], loaded: [])[0]

        #expect(entry.representative.lastActivity == Date(timeIntervalSince1970: 90))
        #expect(entry.session.lastActivity == Date(timeIntervalSince1970: 11), "The row still shows the root itself")
    }

    @Test func parentCycleStillYieldsOneThread() {
        let rollups = SessionThreadGrouping.rollups(from: [
            session("a", parent: "b", created: 1),
            session("b", parent: "a", created: 2),
        ])

        #expect(rollups.count == 1)
        #expect(Set(rollups[0].members.map(\.id)) == ["a", "b"])
    }

    @Test(arguments: [
        // Idle orchestrator whose child works is Working, not Your Turn.
        ([SessionStatus.ready, .busy, .stopped], nil as Int?, SessionListActiveSectionKind.working as SessionListActiveSectionKind?),
        // A question anywhere beats work elsewhere.
        ([.ready, .busy, .ready], 2, .yourTurn),
        // A detached child still working after its root stopped keeps the thread visible.
        ([.stopped, .busy], nil, .working),
        // Idle root with only finished children waits on the user.
        ([.ready, .stopped, .stopped], nil, .yourTurn),
        ([.stopped, .stopped], nil, nil),
    ])
    func threadSectionFollowsEveryMember(
        statuses: [SessionStatus],
        attentionIndex: Int?,
        expected: SessionListActiveSectionKind?
    ) {
        let members = statuses.enumerated().map { index, status in
            session("s\(index)", parent: index == 0 ? nil : "s0", status: status, created: TimeInterval(index))
        }
        let rollup = SessionThreadGrouping.rollups(from: members)[0]

        let kind = SessionThreadGrouping.sectionKind(for: rollup) { member in
            member.id == attentionIndex.map { "s\($0)" }
                ? SessionListAttentionCounts(askCount: 1)
                : .none
        }

        #expect(kind == expected)
    }

    @Test func blockedChildPutsTheThreadInYourTurnEvenWhileOthersWork() {
        var members = [
            session("s0", status: .busy, created: 0),
            session("s1", parent: "s0", status: .busy, created: 1),
            session("s2", parent: "s0", status: .ready, created: 2),
        ]
        members[2].programStatus = ProgramStatus(state: .blocked, kind: .permission, since: Date())
        let rollup = SessionThreadGrouping.rollups(from: members)[0]

        #expect(SessionThreadGrouping.sectionKind(for: rollup, attention: attentionFree) == .yourTurn)
    }

    // MARK: Expanded threads

    /// Live statuses by the kinds the list sorts on, from lifecycle and program status.
    private enum Live { case blocked, working, error, done, idle }

    private func live(
        _ id: String,
        _ kind: Live,
        parent: String? = nil,
        created: TimeInterval,
        last: TimeInterval? = nil
    ) -> Session {
        var member = session(id, parent: parent, status: kind == .working ? .busy : .ready, created: created, last: last)
        let since = Date(timeIntervalSince1970: created)
        switch kind {
        case .blocked: member.programStatus = ProgramStatus(state: .blocked, kind: .question, since: since)
        case .working: member.programStatus = ProgramStatus(state: .working, since: since)
        case .error: member.programStatus = ProgramStatus(state: .error, since: since)
        case .done: member.programStatus = ProgramStatus(state: .done, since: since)
        case .idle: member.programStatus = ProgramStatus(state: .idle, since: since)
        }
        return member
    }

    private func expand(
        _ sessions: [Session],
        roots: Set<String> = ["root"],
        folds: [String: Bool] = [:],
        attention: (Session) -> SessionListAttentionCounts = { _ in .none }
    ) -> [SessionListEntry] {
        SessionListEntries.expanded(
            SessionListEntries.threads(listed: sessions, loaded: []),
            expandedRoots: roots,
            stoppedFolds: folds,
            attention: attention
        ).rows
    }

    /// A stopped member that stopped on an error it still holds.
    private func failed(_ id: String, parent: String, created: TimeInterval, last: TimeInterval) -> Session {
        var member = session(id, parent: parent, created: created, last: last)
        member.programStatus = ProgramStatus(state: .error, message: "429 quota", since: Date(timeIntervalSince1970: last))
        return member
    }

    /// A row's id, with the Stopped fold written `fold(<count>)` or `fold(<count>, open)`, `<count> other`
    /// when other stopped members list in leads' cards, `<n> done` for Done rows behind a card's fold, and
    /// `<n> error` for the members that stopped on one.
    private func label(_ row: SessionListEntry) -> String {
        guard let fold = row.stoppedFold else { return row.id }
        let done = fold.done > 0 ? ", \(fold.done) done" : ""
        let errors = fold.errors > 0 ? ", \(fold.errors) error" : ""
        return "fold(\(fold.count)\(fold.othersInCards ? " other" : "")\(done)\(errors)\(fold.isOpen ? ", open" : ""))"
    }

    /// The count of `bucket` a thread card's counts line shows for `rollup`.
    private func cardCount(_ bucket: SessionThreadStripSummary.Bucket, _ rollup: SessionThreadRollup?) -> Int {
        guard let rollup else { return 0 }
        let summary = SessionThreadStripSummary(rollup: rollup) { SessionListPresentation.classify($0) }
        return summary.counts.first { $0.bucket == bucket }?.count ?? 0
    }

    /// The fold states the list would settle for these sessions, as an owner keeps them.
    private func settling(
        _ sessions: [Session],
        roots: Set<String> = ["root"],
        folds: [String: Bool] = [:]
    ) -> [String: Bool] {
        SessionListEntries.expanded(
            SessionListEntries.threads(listed: sessions, loaded: []),
            expandedRoots: roots,
            stoppedFolds: folds,
            attention: { _ in .none }
        ).folds
    }

    /// A thread's fold is settled when it opens and kept afterwards, so a member starting or stopping never
    /// unfolds the stopped rows under the person's hand. A thread opened with nothing live lists its stopped
    /// members directly; a member coming live must not hide the rows they were looking at.
    @Test func aThreadOpenedWithNothingLiveKeepsItsStoppedMembersWhenOneComesLive() {
        let root = session("root", status: .ready, created: 0)
        let stopped = session("stopped", parent: "root", created: 10)
        let working = live("working", .working, parent: "root", created: 20)

        let settled = settling([root, stopped])
        #expect(settled == ["root": true], "A thread opened with nothing live settles its fold open")
        #expect(
            expand([root, stopped, working], folds: settled).map(label) == ["root", "working", "fold(1, open)", "stopped"],
            "A member starting hid the stopped member the person was looking at"
        )
        #expect(settling([root, stopped], folds: settled) == settled, "A settled fold stays settled")
    }

    /// The other way: a thread opened with live members settles its fold closed, and keeps that row when the
    /// last live member stops, instead of unfolding its stopped members inline.
    @Test func aThreadWhoseLastLiveMemberStopsKeepsItsStoppedMembersFolded() {
        let root = session("root", status: .ready, created: 0)
        let stopped = session("stopped", parent: "root", created: 10)
        let working = live("working", .working, parent: "root", created: 20)

        #expect(expand([root, working, stopped], folds: ["root": false]).map(label) == ["root", "working", "fold(1)"])
        #expect(
            expand([root, stopped], folds: ["root": false]).map(label) == ["root", "fold(1)"],
            "The last member stopping unfolded the stopped members inline"
        )
        // A fold the person opened overrides the settled state either way.
        #expect(expand([root, stopped], folds: ["root": true]).map(label) == ["root", "stopped"])
        #expect(settling([root, working, stopped]) == ["root": false], "A thread with live members settles its fold closed")
    }

    @Test func anOpenThreadListsLiveMembersFirstByKindAndFoldsTheStoppedOnes() {
        let root = session("root", status: .ready, created: 0)
        // Launch order puts the stopped workers first and the live ones last, as in a big thread.
        let sessions = [
            root,
            session("stopped-old", parent: "root", created: 10, last: 20),
            session("stopped-new", parent: "root", created: 11, last: 500),
            live("idle", .idle, parent: "root", created: 30, last: 300),
            live("done-old", .done, parent: "root", created: 31, last: 100),
            live("done-new", .done, parent: "root", created: 32, last: 400),
            live("error", .error, parent: "root", created: 33, last: 50),
            live("working-old", .working, parent: "root", created: 34, last: 600),
            live("working-new", .working, parent: "root", created: 35, last: 60),
            live("blocked", .blocked, parent: "root", created: 36, last: 10),
        ]

        let rows = expand(sessions)

        // The list's own order: Your Turn (the wait that began most recently first), then Working
        // (newest launched first), then what failed.
        #expect(rows.map(label) == [
            "root", "blocked", "done-new", "done-old", "idle", "working-new", "working-old", "error", "fold(2)",
        ])
        #expect(rows.map(\.isExpanded) == [true] + Array(repeating: false, count: 8))
        #expect(rows.dropFirst().allSatisfy { $0.thread == nil && $0.outsideRoot == nil }, "Children are ordinary rows")
        #expect(rows.last?.session.id == "root", "The fold row stands for the thread root")
    }

    @Test func aPendingQuestionRanksAMemberBlockedWithoutProgressStatus() {
        let sessions = [
            session("root", status: .ready, created: 0),
            session("busy", parent: "root", status: .busy, created: 10),
            session("asking", parent: "root", status: .ready, created: 5),
        ]

        let rows = expand(sessions) { SessionListAttentionCounts(askCount: $0.id == "asking" ? 1 : 0) }

        #expect(rows.map(\.id) == ["root", "asking", "busy"])
    }

    @Test func theStoppedFoldIsClosedUntilOpenedThenListsNewestFirst() {
        let sessions = [
            session("root", status: .ready, created: 0),
            session("old", parent: "root", created: 10, last: 100),
            session("new", parent: "root", created: 11, last: 900),
            session("middle", parent: "root", created: 12, last: 500),
            live("working", .working, parent: "root", created: 20),
        ]

        #expect(expand(sessions).map(label) == ["root", "working", "fold(3)"])
        #expect(expand(sessions, folds: ["root": false]).map(label) == ["root", "working", "fold(3)"])
        #expect(expand(sessions, folds: ["root": true]).map(label) == [
            "root", "working", "fold(3, open)", "new", "middle", "old",
        ])
    }

    @Test func aThreadWithNoStoppedMembersHasNoFold() {
        let rows = expand([
            session("root", status: .ready, created: 0),
            live("a", .done, parent: "root", created: 10),
            live("b", .working, parent: "root", created: 20),
        ])

        #expect(rows.map(label) == ["root", "a", "b"], "Your Turn lists before Working")
        #expect(rows.allSatisfy { $0.stoppedFold == nil })
    }

    /// A thread with nothing live has no second card to open: its strip's chevron is the only fold, so
    /// opening it lists the stopped members directly. The N Stopped row stays for threads that list
    /// live members above it.
    @Test func aThreadWithOnlyStoppedMembersListsThemAsSoonAsItOpens() {
        let sessions = [
            session("root", status: .ready, created: 0),
            session("first", parent: "root", created: 10, last: 100),
            session("second", parent: "root", created: 11, last: 200),
        ]

        #expect(expand(sessions).map(label) == ["root", "second", "first"], "No fold row repeats the strip's count")
        #expect(
            expand(sessions, folds: ["root": true]).map(label) == ["root", "second", "first"],
            "The thread's own open state lists them; a remembered fold changes nothing here"
        )
        #expect(expand(sessions, roots: []).map(label) == ["root"], "A closed thread still lists nothing")
        #expect(expand(sessions).allSatisfy { $0.stoppedFold == nil })
        #expect(expand(sessions).dropFirst().allSatisfy { $0.depth == 1 }, "Its members keep their first-level depth")
    }

    /// A working member's activity ticks as it streams; its row must not move for that, and a member
    /// that stops or resumes moves between the list and the fold with its row id.
    @Test func rowsKeepTheirPlaceWhileActivityTicksAndMembersMoveInAndOutOfTheFold() {
        func rows(_ sessions: [Session]) -> [String] { expand(sessions, folds: ["root": true]).map(label) }
        var working = live("working", .working, parent: "root", created: 20, last: 30)
        let otherWorking = live("other-working", .working, parent: "root", created: 10, last: 90)
        let done = live("done", .done, parent: "root", created: 5, last: 40)
        let root = session("root", status: .ready, created: 0)
        let before = rows([root, working, otherWorking, done])
        #expect(before == ["root", "done", "working", "other-working"])

        working.lastActivity = Date(timeIntervalSince1970: 500)
        #expect(rows([root, working, otherWorking, done]) == before, "A working member's activity does not reorder it")

        // Stopping moves the member into the fold; resuming brings it back to its place.
        var stopped = working
        stopped.status = .stopped
        #expect(rows([root, stopped, otherWorking, done]) == ["root", "done", "other-working", "fold(1, open)", "working"])
        #expect(rows([root, working, otherWorking, done]) == before)
    }

    @Test func eachThreadKeepsItsOwnFoldChoice() {
        let sessions = [
            session("a", status: .ready, created: 0),
            live("a-live", .working, parent: "a", created: 1),
            session("a-stopped", parent: "a", created: 2),
            session("b", status: .ready, created: 5),
            live("b-live", .working, parent: "b", created: 6),
            session("b-stopped", parent: "b", created: 7),
        ]

        let rows = expand(sessions, roots: ["a", "b"], folds: ["b": true])

        #expect(rows.map(label) == ["a", "a-live", "fold(1)", "b", "b-live", "fold(1, open)", "b-stopped"])
        #expect(Set(rows.map(\.id)).count == rows.count, "Each fold row has an id of its own")
    }

    /// A lead's card holds its whole branch, three and four levels below the root too. Open, it lists the
    /// branch's live members in tree order, then one fold row for its stopped members (errors counted apart),
    /// and lists the stopped members only while that fold is open. A stopped member under a live one stays in
    /// that branch. The thread's fold says "other" when some stopped members sit in leads' cards, and counts
    /// a member that stopped on an error as an error, as the card does, so both counts add up: thread card =
    /// fold + leads' cards.
    @Test func aLeadsCardListsLiveMembersThenFoldsStoppedOnes() throws {
        let sessions = [
            session("root", status: .ready, created: 0),
            live("parent", .done, parent: "root", created: 10),
            live("child", .idle, parent: "parent", created: 11),
            session("stopped-mid", parent: "child", created: 12, last: 20),
            live("under-stopped", .idle, parent: "stopped-mid", created: 13),
            session("stopped-top", parent: "root", created: 14, last: 30),
            live("under-stopped-top", .idle, parent: "stopped-top", created: 15),
            session("stopped-leaf", parent: "stopped-mid", created: 16, last: 10),
            failed("failed-mid", parent: "child", created: 17, last: 5),
            failed("failed-top", parent: "root", created: 18, last: 25),
        ]

        // Only the root open: `parent`'s branch is one card, closed. `stopped-mid`, `stopped-leaf` and
        // `failed-mid` sit under the live `child`, so only `stopped-top` and `failed-top` are left for the
        // thread's fold.
        let closed = expand(sessions, folds: ["root": true])
        #expect(closed.map(label) == [
            "root", "under-stopped-top", "parent", "fold(1 other, 1 error, open)", "stopped-top", "failed-top",
        ])
        let card = try #require(closed.first { $0.id == "parent" })
        #expect(card.thread?.descendants.map(\.id) == ["child", "stopped-mid", "under-stopped", "stopped-leaf", "failed-mid"])
        #expect(!card.isExpanded, "A lead's card starts closed")

        // Open the card: its live members list in tree order, then its fold row; stopped members stay
        // folded away. The thread's fold row and open stopped members follow.
        let rows = expand(sessions, roots: ["root", "parent"], folds: ["root": true])
        #expect(rows.map(label) == [
            "root",
            "under-stopped-top",       // idle, parent stopped: nothing listed above it
            "parent", "child", "under-stopped",
            "fold(2, 1 error)",        // the card's stopped members: stopped-mid, stopped-leaf, failed-mid
            "fold(1 other, 1 error, open)",
            "stopped-top",
            "failed-top",
        ])
        #expect(rows.map(\.depth) == [0, 1, 1, 2, 2, 2, 1, 1, 1])
        #expect(rows.filter(\.isLastSibling).map(\.id) == ["under-stopped"], "The last live row ends the guide while the fold is closed")
        let cardFold = try #require(rows.compactMap(\.stoppedFold).first { $0.rootId == "parent" })
        #expect(cardFold.count == 2 && cardFold.errors == 1 && !cardFold.isOpen && !cardFold.othersInCards)
        #expect(rows.first { $0.id == "parent" }?.thread?.descendants.map(\.id)
            == ["child", "stopped-mid", "under-stopped", "stopped-leaf", "failed-mid"])

        // Open the card's fold: its stopped members (the error too) list after it, and the last one ends
        // the tree guide.
        let opened = expand(sessions, roots: ["root", "parent"], folds: ["root": true, "parent": true])
        #expect(opened.map(label) == [
            "root",
            "under-stopped-top",
            "parent", "child", "under-stopped",
            "fold(2, 1 error, open)", "stopped-mid", "stopped-leaf", "failed-mid",
            "fold(1 other, 1 error, open)",
            "stopped-top",
            "failed-top",
        ])
        #expect(opened.map(\.depth) == [0, 1, 1, 2, 2, 2, 2, 2, 2, 1, 1, 1])
        #expect(opened.filter(\.isLastSibling).map(\.id) == ["failed-mid"])
        let listedWithCardOpen = opened.filter { $0.stoppedFold == nil }.map(\.session.id)
        #expect(listedWithCardOpen.sorted() == sessions.map(\.id).sorted(), "Every session lists exactly once")

        // No card opens inside a card: the ids of deeper sessions change nothing.
        let deeper = expand(
            sessions, roots: ["root", "parent", "child", "stopped-mid"], folds: ["root": true, "parent": true]
        )
        #expect(deeper.map(label) == opened.map(label))

        // Thread card: 3 stopped = the fold's 1 other + the lead card's 2, and 2 errors = the fold's 1 + the
        // lead card's 1.
        let thread = try #require(rows.first?.thread)
        let leadCard = rows.first { $0.id == "parent" }?.thread
        let fold = try #require(rows.compactMap(\.stoppedFold).first { $0.rootId == "root" })
        #expect(cardCount(.stopped, thread) == 3)
        #expect(cardCount(.stopped, leadCard) == 2)
        #expect(fold.count == 1)
        #expect(cardCount(.error, thread) == 2)
        #expect(cardCount(.error, leadCard) == 1)
        #expect(fold.errors == 1)
    }

    /// A lead card folds Done-but-open children with Error and stopped ones; idle, working, and blocked rows
    /// stay above the fold, and the card's fold counts its rows by the status word each one shows.
    @Test func aLeadsCardFoldsDoneButOpenChildrenAndCountsRowsByStatus() throws {
        let root = session("root", status: .ready, created: 0)
        let lead = live("lead", .working, parent: "root", created: 10)
        let sessions = [
            root,
            lead,
            live("working", .working, parent: "lead", created: 20),
            live("idle", .idle, parent: "lead", created: 21),
            live("blocked", .blocked, parent: "lead", created: 22),
            live("done-open", .done, parent: "lead", created: 23),
            live("error-open", .error, parent: "lead", created: 24),
            session("stopped", parent: "lead", created: 25, last: 26),
            failed("failed", parent: "lead", created: 26, last: 27),
        ]
        #expect(sessions[5].status == .ready && sessions[5].programStatus?.state == .done, "The Done child is still open")

        let closed = expand(sessions, roots: ["root", "lead"])
        #expect(closed.map(\.id) == ["root", "lead", "blocked", "idle", "working", "stopped-members:lead"])
        let fold = try #require(closed.compactMap(\.stoppedFold).first { $0.rootId == "lead" })
        #expect(fold.count == 1 && fold.done == 1 && fold.errors == 2 && !fold.isOpen)
        #expect(
            SessionListFoldRow.stoppedMembers(fold, depth: 2).title == "1 Done · 1 Stopped · 2 Errors",
            "The card's fold counts Done, Stopped, and Error rows by their status word"
        )

        let opened = expand(sessions, roots: ["root", "lead"], folds: ["lead": true])
        #expect(opened.map(\.id) == [
            "root", "lead", "blocked", "idle", "working", "stopped-members:lead",
            "done-open", "error-open", "failed", "stopped",
        ])
        #expect(opened.map(\.depth) == [0, 1, 2, 2, 2, 2, 2, 2, 2, 2])
        #expect(opened.filter(\.isLastSibling).map(\.id) == ["stopped"])
    }

    /// A seen Done child still folds behind its lead's card fold and reads Done, as its fold counts it;
    /// a seen Done top-level row keeps reading Idle.
    @MainActor @Test func aSeenDoneChildFoldsAndReadsDoneWhileATopLevelSeenRowReadsIdle() throws {
        let since = Date(timeIntervalSince1970: 100)
        let seenAt = since.addingTimeInterval(60)
        var root = session("root", status: .ready, created: 0)
        root.programStatus = ProgramStatus(state: .done, since: since)
        let lead = live("lead", .working, parent: "root", created: 10)
        let idle = live("idle", .idle, parent: "lead", created: 19)
        var done = live("done-child", .done, parent: "lead", created: 20)
        done.programStatus = ProgramStatus(state: .done, since: since)
        let errorChild = failed("failed-child", parent: "lead", created: 21, last: 22)
        let stopped = session("stopped-child", parent: "lead", created: 23, last: 24)
        let sessions = [root, lead, idle, done, errorChild, stopped]

        let closed = expand(sessions, roots: ["root", "lead"])
        let fold = try #require(closed.compactMap(\.stoppedFold).first { $0.rootId == "lead" })
        #expect(fold.done == 1 && fold.count == 1 && fold.errors == 1)
        #expect(SessionListFoldRow.stoppedMembers(fold, depth: 2).title == "1 Done · 1 Stopped · 1 Error")

        func rowStatus(_ session: Session, depth: Int) -> SessionStatusKind {
            SessionRowView.Content(
                presentation: SessionRowPresentationBuilder.make(session: session, seenAt: seenAt),
                showsUnseenOutcome: depth == 0
            ).statusKind
        }
        #expect(rowStatus(root, depth: 0) == .idle, "A top-level row keeps reading Idle once seen")
        #expect(rowStatus(done, depth: 2) == .done, "A finished row inside a thread reads Done whether seen or not")
        #expect(rowStatus(errorChild, depth: 2) == .error)
        #expect(rowStatus(stopped, depth: 2) == .stopped)

        let opened = expand(sessions, roots: ["root", "lead"], folds: ["lead": true])
        let behind = opened.filter {
            $0.depth == 2 && $0.stoppedFold == nil && $0.id != "idle"
        }.map(\.session)
        #expect(behind.map(\.id).sorted() == ["done-child", "failed-child", "stopped-child"])
        let words = behind.map { rowStatus($0, depth: 2) }
        #expect(words.filter { $0 == .done }.count == fold.done)
        #expect(words.filter { $0 == .stopped }.count == fold.count)
        #expect(words.filter { $0 == .error }.count == fold.errors)
    }

    /// A lead's card lists its stopped sessions behind its own fold too, and folded stopped members roll up
    /// the same way: a stopped lead's stopped workers are one card inside the thread's fold.
    @Test func leadsRollUpTheirSessionsInTheFoldToo() throws {
        let sessions = [
            session("root", status: .ready, created: 0),
            live("lead", .working, parent: "root", created: 10),
            live("worker", .working, parent: "lead", created: 11),
            session("worker-done", parent: "lead", created: 12, last: 50),
            session("old-lead", parent: "root", created: 1, last: 40),
            session("old-worker", parent: "old-lead", created: 2, last: 30),
        ]

        let rows = expand(sessions, folds: ["root": true])
        // The fold counts both stopped sessions, though the old lead's worker is inside its card.
        #expect(rows.map(label) == ["root", "lead", "fold(2 other, open)", "old-lead"])
        #expect(rows[1].thread?.descendants.map(\.id) == ["worker", "worker-done"])
        #expect(rows[3].thread?.descendants.map(\.id) == ["old-worker"])

        // `lead`'s card has a live worker, so its stopped worker sits behind its own fold. The stopped
        // `old-lead`'s card has nothing live, so its stopped worker lists directly with no fold row.
        let open = expand(sessions, roots: ["root", "lead", "old-lead"], folds: ["root": true])
        #expect(open.map(label) == [
            "root", "lead", "worker", "fold(1)", "fold(2 other, open)", "old-lead", "old-worker",
        ])
        #expect(open.map(\.depth) == [0, 1, 2, 2, 1, 1, 2])
        let cardFold = try #require(open.compactMap(\.stoppedFold).first { $0.rootId == "lead" })
        #expect(cardFold.count == 1 && cardFold.errors == 0 && !cardFold.othersInCards)

        let cardOpen = expand(sessions, roots: ["root", "lead", "old-lead"], folds: ["root": true, "lead": true])
        #expect(cardOpen.map(label) == [
            "root", "lead", "worker", "fold(1, open)", "worker-done", "fold(2 other, open)", "old-lead", "old-worker",
        ])
    }

    /// A live grandchild under a stopped child still shows in its lead's card: the live members list above
    /// the card's fold, and the stopped parent sits with the card's other stopped members behind it.
    @Test func aLiveGrandchildUnderAStoppedChildStillShowsInItsLeadsCard() throws {
        let sessions = [
            session("root", status: .ready, created: 0),
            live("lead", .working, parent: "root", created: 10),
            session("stopped-mid", parent: "lead", created: 11, last: 20),
            live("live-grandchild", .working, parent: "stopped-mid", created: 12),
        ]

        let rows = expand(sessions, roots: ["root", "lead"], folds: ["root": true])
        #expect(rows.map(label) == ["root", "lead", "live-grandchild", "fold(1)"])
        #expect(rows.map(\.depth) == [0, 1, 2, 2])
        #expect(rows.filter(\.isLastSibling).map(\.id) == ["live-grandchild"])

        let opened = expand(sessions, roots: ["root", "lead"], folds: ["root": true, "lead": true])
        #expect(opened.map(label) == ["root", "lead", "live-grandchild", "fold(1, open)", "stopped-mid"])
        #expect(opened.map(\.depth) == [0, 1, 2, 2, 2])
        #expect(opened.filter(\.isLastSibling).map(\.id) == ["stopped-mid"])
    }

    /// A card whose stopped sessions have nothing live lists them directly with no fold row, as a thread
    /// does, and its fold state settles under the lead's id and stays settled.
    @Test func aLeadsCardWithNothingLiveListsStoppedMembersDirectlyAndSettlesItsFold() throws {
        let root = session("root", status: .ready, created: 0)
        let lead = live("lead", .working, parent: "root", created: 10)
        let stopped = session("stopped", parent: "lead", created: 11, last: 20)
        let error = failed("failed", parent: "lead", created: 12, last: 5)
        let liveWorker = live("worker", .working, parent: "lead", created: 13)

        let settled = settling([root, lead, stopped, error], roots: ["root", "lead"])
        #expect(settled == ["lead": true], "A card with nothing live settles open")
        let rows = expand([root, lead, stopped, error], roots: ["root", "lead"], folds: settled)
        #expect(rows.map(label) == ["root", "lead", "stopped", "failed"], "No fold row repeats the card's count")
        #expect(rows.allSatisfy { $0.stoppedFold?.rootId != "lead" })
        #expect(settling([root, lead, stopped, error], roots: ["root", "lead"], folds: settled) == settled)

        // A worker coming live keeps the stopped members listed; a settled fold stays settled.
        let withLive = expand([root, lead, stopped, error, liveWorker], roots: ["root", "lead"], folds: settled)
        #expect(withLive.map(label) == ["root", "lead", "worker", "fold(1, 1 error, open)", "stopped", "failed"])

        // A card opened with a live member settles closed, and stays folded when that member stops.
        let settledClosed = settling([root, lead, stopped, liveWorker], roots: ["root", "lead"])
        #expect(settledClosed["lead"] == false)
        let onlyStopped = expand([root, lead, stopped], roots: ["root", "lead"], folds: settledClosed)
        #expect(onlyStopped.map(label) == ["root", "lead", "fold(1)"], "The last live member stopping stays folded")
        // A fold the person opened overrides the settled state either way.
        let opened = expand([root, lead, stopped], roots: ["root", "lead"], folds: ["root": false, "lead": true])
        #expect(opened.map(label) == ["root", "lead", "stopped"])
    }

    /// A branch lists where its first member would, so a tree's rows stay together in the section that
    /// member sits in instead of floating off on their own.
    @Test func aLiveTreeSitsWhereItsMostUrgentMemberWould() {
        let sessions = [
            session("root", status: .ready, created: 0),
            // Your Turn: the child waited most recently, so the pair lists above the row that waited less.
            live("wait-parent", .done, parent: "root", created: 10),
            live("wait-child", .done, parent: "wait-parent", created: 20),
            live("wait-solo", .done, parent: "root", created: 15),
            // Working: the child launched last, so the pair lists first there too.
            live("work-parent", .working, parent: "root", created: 30),
            live("work-child", .working, parent: "work-parent", created: 40),
            live("work-solo", .working, parent: "root", created: 35),
        ]

        #expect(expand(sessions).map(\.id) == ["root", "wait-parent", "wait-solo", "work-parent", "work-solo"])
        let rows = expand(sessions, roots: ["root", "wait-parent", "work-parent"])

        #expect(rows.map(\.id) == [
            "root",
            "wait-parent", "wait-child", "wait-solo",
            "work-parent", "work-child", "work-solo",
        ])
        #expect(rows.map(\.depth) == [0, 1, 2, 1, 1, 2, 1])
    }

    @Test func collapsedAndUnknownRootsListNothingExtra() {
        let root = session("root", status: .ready, created: 0)
        let child = live("child", .working, parent: "root", created: 10)
        let entries = SessionListEntries.threads(listed: [root, child], loaded: [])
        func expanding(_ roots: Set<String>) -> [SessionListEntry] {
            SessionListEntries.expanded(entries, expandedRoots: roots, stoppedFolds: ["root": true], attention: { _ in .none }).rows
        }

        #expect(expanding([]) == entries)
        #expect(expanding(["child", "elsewhere"]) == entries)
        #expect(expanding(["root"]).map(\.id) == ["root", "child"])
    }

    /// A thread is the whole launch tree: members running in another workspace are rows too. Every
    /// member here is stopped, so the open thread lists them directly and keeps no fold row.
    @Test func expandingAWorkspaceListThreadIncludesMembersFromOtherWorkspaces() {
        let root = session("root", workspace: "a", status: .ready, created: 10)
        let local = session("local", parent: "root", workspace: "a", created: 20)
        let remote = session("remote", parent: "root", workspace: "b", created: 30)
        let remoteChild = session("remote-child", parent: "remote", workspace: "b", created: 40)
        let entries = SessionListEntries.threads(listed: [root, local], loaded: [root, local, remote, remoteChild])

        let rows = SessionListEntries.expanded(
            entries, expandedRoots: ["root"], stoppedFolds: ["root": true], attention: { _ in .none }
        ).rows

        // All stopped, so nothing live lists first and there is no fold to open. The newest member's
        // tree lists first, its child in its card.
        #expect(rows.map(label) == ["root", "remote", "local"])
        #expect(rows.map(\.depth) == [0, 1, 1])
        #expect(rows.dropFirst().map(\.session.workspaceId) == ["b", "a"])
        #expect(rows[1].thread?.descendants.map(\.workspaceId) == ["b"])
    }

    @Test func outlineListsEveryDescendantOnceEvenAroundAParentCycle() {
        let root = session("root", status: .ready, created: 0)
        // a and b name each other as parent; neither reaches the root.
        let rollup = SessionThreadRollup(
            root: root,
            members: [
                root,
                session("a", parent: "b", created: 1),
                session("b", parent: "a", created: 2),
                session("c", parent: "gone", created: 3),
            ]
        )

        let listing = rollup.listing(attention: { _ in .none })
        #expect(listing.live.isEmpty)
        #expect(Set(listing.stopped.map(\.session.id)) == ["a", "b", "c"])
        #expect(listing.stopped.count == 3)
        #expect(listing.stopped.first { $0.session.id == "c" }?.depth == 1, "An absent parent hangs the member off the root")
    }

    // MARK: Agents and waterfall

    private func withAgent(_ session: Session, _ agentId: String?) -> Session {
        var copy = session
        copy.launch = agentId.map { SessionLaunchMetadata(agentId: $0, agentIcon: .emoji("🛠️")) }
        return copy
    }

    @Test func agentGroupsCountLargestFirstAndTreatNoAgentAsPi() {
        let sessions = [
            withAgent(session("a", created: 1), nil),
            withAgent(session("b", created: 2), "reviewer"),
            withAgent(session("c", created: 3), "worker"),
            withAgent(session("d", created: 4), "worker"),
            withAgent(session("e", created: 5), "reviewer"),
            withAgent(session("f", created: 6), "worker"),
        ]

        let groups = SessionThreadAgentGroup.groups(sessions)

        #expect(groups.map(\.id) == ["worker", "reviewer", "pi"])
        #expect(groups.map(\.count) == [3, 2, 1])
        #expect(groups.first?.agentIcon == .emoji("🛠️"))
    }
}
