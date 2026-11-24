import Foundation
import Testing
@testable import Oppi

/// Rows that are working keep their order while their activity ticks.
///
/// A worker's `lastActivity` moves on every streaming event, and a fan-out
/// launch creates its children in the same millisecond (three workers of one
/// crew shared `createdAt`, seen on a real server). Ordering a working row by
/// its activity makes those rows trade places on every event, so the list
/// animates a swap several times a second while the person reads it. Where a
/// working row lists is its launch: the newest first, then the id, neither of
/// which changes during a run.
@MainActor
@Suite("Working rows keep their order")
struct SessionWorkingRowOrderTests {
    /// The millisecond a fan-out launch creates its children in.
    private let launch = Date(timeIntervalSince1970: 1_795_508_689.296)

    /// A worker that is working: busy, with messages, launched at `launch` (or `offset` ms later).
    private func worker(
        _ id: String,
        activity: TimeInterval,
        createdOffset: TimeInterval = 0
    ) -> Session {
        makeTestSession(
            id: id,
            workspaceId: "ws-lada",
            workspaceName: "lada",
            name: id,
            status: .busy,
            createdAt: launch.addingTimeInterval(createdOffset),
            lastActivity: launch.addingTimeInterval(activity),
            messageCount: 3
        )
    }

    private func order(_ sessions: [Session]) -> [String] {
        sessions.sorted(by: SessionListPresentation.compareWorking).map(\.id)
    }

    /// Two workers created in the same millisecond alternate their activity as
    /// they stream. Their order stays what the launch set.
    @Test func sameMillisecondWorkersDoNotTradePlacesAsTheyStream() {
        var decodeOnce = worker("worker-decode-once", activity: 40)
        var coremlDetect = worker("worker-coreml-detect", activity: 35)
        var mlxBatch = worker("worker-mlx-batch", activity: 30)
        let launched = order([decodeOnce, coremlDetect, mlxBatch])
        #expect(launched.count == 3)

        // Each event bumps one worker's activity, in any order.
        let ticks: [(Int, TimeInterval)] = [
            (0, 41), (1, 42), (2, 43), (1, 44), (0, 45), (2, 46), (0, 47), (1, 48),
        ]
        for (index, activity) in ticks {
            switch index {
            case 0: decodeOnce.lastActivity = launch.addingTimeInterval(activity)
            case 1: coremlDetect.lastActivity = launch.addingTimeInterval(activity)
            default: mlxBatch.lastActivity = launch.addingTimeInterval(activity)
            }
            #expect(
                order([decodeOnce, coremlDetect, mlxBatch]) == launched,
                "A streaming tick moved a working row: \(order([decodeOnce, coremlDetect, mlxBatch])) was \(launched)"
            )
        }
    }

    /// The newest launch lists first. A tick never outranks a later launch.
    @Test func newestLaunchListsFirstHoweverItsActivityTicks() {
        let older = worker("worker-older", activity: 900)
        let newer = worker("worker-newer", activity: 1, createdOffset: 0.003)
        #expect(order([older, newer]) == ["worker-newer", "worker-older"])
        #expect(order([newer, older]) == ["worker-newer", "worker-older"])
    }

    /// The top-level Working section: the same rows, ordered the same way.
    @Test func workingSectionKeepsItsOrderAsItsRowsStream() {
        var first = worker("worker-decode-once", activity: 40)
        var second = worker("worker-coreml-detect", activity: 35)
        func section(_ sessions: [Session]) -> [String] {
            SessionInboxGrouping.split(
                items: sessions,
                session: { $0 },
                attention: { _ in .none }
            ).working.map(\.id)
        }
        let launched = section([first, second])
        #expect(launched.count == 2)

        for activity in stride(from: 41.0, through: 48.0, by: 1.0) {
            first.lastActivity = launch.addingTimeInterval(activity)
            #expect(section([first, second]) == launched, "The Working section reordered at \(activity)")
            second.lastActivity = launch.addingTimeInterval(activity + 0.5)
            #expect(section([first, second]) == launched, "The Working section reordered at \(activity) on the second row")
        }
    }

    /// An open thread lists its working children in the same launch order, which
    /// is the strip of rows the person sees under the root.
    @Test func openThreadKeepsItsWorkingChildrenWhereTheyLaunched() {
        var root = makeTestSession(
            id: "root",
            workspaceId: "ws-lada",
            workspaceName: "lada",
            name: "Lada upgrade and speed bench",
            status: .busy,
            createdAt: launch.addingTimeInterval(-600),
            lastActivity: launch.addingTimeInterval(60),
            messageCount: 9
        )
        root.status = .busy
        var decodeOnce = worker("worker-decode-once", activity: 40)
        var coremlDetect = worker("worker-coreml-detect", activity: 35)
        var mlxBatch = worker("worker-mlx-batch", activity: 30, createdOffset: 0.004)
        decodeOnce.parentSessionId = "root"
        coremlDetect.parentSessionId = "root"
        mlxBatch.parentSessionId = "root"
        func children() -> [String] {
            // Rebuilt per call: a session is a value, so the rollup must be made from the current ones.
            let current = [root, decodeOnce, coremlDetect, mlxBatch]
            let rollup = SessionThreadGrouping.rollups(from: current).first { $0.root.id == "root" }
            return rollup?.listing(attention: { _ in .none }).live.map(\.session.id) ?? []
        }
        let launched = children()
        #expect(launched.count == 3, "the thread lost a live member: \(launched)")

        for activity in stride(from: 41.0, through: 47.0, by: 1.0) {
            decodeOnce.lastActivity = launch.addingTimeInterval(activity)
            #expect(children() == launched, "The thread reordered at \(activity)")
            coremlDetect.lastActivity = launch.addingTimeInterval(activity + 0.5)
            #expect(children() == launched, "The thread reordered at \(activity) on the second child")
        }
    }

    /// A session waiting on the person, whose wait on him began at `since`: the program status is what
    /// the list dates a row's wait by.
    private func waiting(
        _ id: String,
        since: Date,
        activity: Date? = nil,
        parent: String? = nil
    ) -> Session {
        var session = makeTestSession(
            id: id,
            workspaceId: "ws-lada",
            workspaceName: "lada",
            name: id,
            status: .ready,
            createdAt: launch.addingTimeInterval(-900),
            lastActivity: activity ?? since,
            messageCount: 2
        )
        session.programStatus = ProgramStatus(state: .idle, since: since)
        session.parentSessionId = parent
        return session
    }

    /// Your Turn holds its rows the way Working does: the section is ordered by when each row started
    /// waiting on the person, never by the activity that arrives on it afterwards.
    @Test func aWaitingRowKeepsItsPlaceAsActivityArrives() {
        // The one that has waited a minute and the one that has waited ten. The turn that ended a minute
        // ago wrote no message of its own, so the row's own activity is older than its wait.
        var waitingNewer = waiting("waiting-newer", since: launch.addingTimeInterval(-60), activity: launch.addingTimeInterval(-600))
        let waitingLonger = waiting("waiting-longer", since: launch.addingTimeInterval(-600), activity: launch.addingTimeInterval(-60))
        func section(_ sessions: [Session]) -> [String] {
            SessionInboxGrouping.split(items: sessions, session: { $0 }, attention: { _ in .none })
                .yourTurn.map(\.id)
        }
        let newestWaitFirst = section([waitingNewer, waitingLonger])
        #expect(newestWaitFirst == ["waiting-newer", "waiting-longer"], "the most recent wait lists first")

        // Activity arrives on the row that waits: its place in Your Turn does not change.
        for activity in [-30.0, -5.0, 5.0, 30.0] {
            waitingNewer.lastActivity = launch.addingTimeInterval(activity)
            #expect(
                section([waitingNewer, waitingLonger]) == newestWaitFirst,
                "Activity at \(activity) moved a waiting row: \(section([waitingNewer, waitingLonger])) was \(newestWaitFirst)"
            )
        }
    }

    /// The reported case: a thread sits in Your Turn because one member waits on the person, and its
    /// other workers stream. The row dates from when its wait began, so it holds its place while they
    /// work instead of sliding down Your Turn as their activity becomes the newest.
    @Test func aWaitingThreadHoldsItsPlaceWhileItsWorkersStream() {
        let root = waiting("thread-root", since: launch.addingTimeInterval(-60))
        var blocked = worker("worker-blocked", activity: -120)
        blocked.parentSessionId = "thread-root"
        blocked.programStatus = ProgramStatus(state: .blocked, kind: .question, since: launch.addingTimeInterval(-120))
        var working = worker("worker-working", activity: -10)
        working.parentSessionId = "thread-root"
        let plain = waiting("waiting-longer", since: launch.addingTimeInterval(-300))

        func section() -> [String] {
            // Rebuilt per call: a session is a value, so the rows must be made from the current ones.
            let sessions = [root, blocked, working, plain]
            let attention = { (_: Session) in SessionListAttentionCounts.none }
            return SessionInboxGrouping.split(
                items: SessionListEntries.threads(listed: sessions, loaded: sessions),
                session: \.representative,
                attention: { attention($0.session) },
                sectionKind: { $0.sectionKind(attention: attention) }
            ).yourTurn.map(\.id)
        }

        let waitingThreadFirst = section()
        #expect(waitingThreadFirst == ["thread-root", "waiting-longer"], "Your Turn orders by wait, newest first")
        for activity in stride(from: 5.0, through: 44.0, by: 3.0) {
            working.lastActivity = launch.addingTimeInterval(activity)
            #expect(
                section() == waitingThreadFirst,
                "Streaming activity moved the waiting thread: \(section()) was \(waitingThreadFirst)"
            )
        }
    }
}
