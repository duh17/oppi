import Testing
import UIKit
@testable import Oppi

/// The Schedules list: what it shows of its own state, and that a failed change
/// to one schedule never stands in for the list.
@Suite("Schedules list")
@MainActor
struct ScheduleListPageTests {
    private let serverId = "schedules-list-server"

    private func schedule(_ id: String, status: AgentScheduleStatus = .active) -> AgentScheduleSummary {
        AgentScheduleSummary(
            id: id,
            name: "Nightly digest",
            status: status,
            trigger: .every(intervalMs: 3_600_000, timeZone: "America/Los_Angeles"),
            action: AgentScheduleActionSummary(
                type: .newSession, workspaceId: "ws", sessionId: nil, agentId: nil, promptChars: 12
            ),
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 1),
            archivedAt: nil
        )
    }

    private func makeRoot() async throws -> AppRootEnvironment {
        try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
    }

    @Test("a failed pause keeps the list on screen and is not the list's own failure")
    func failedActionKeepsTheList() async throws {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            if let calendar = Self.noCalendar(request) { return calendar }
            guard request.url?.path.hasSuffix("/schedules") == true else {
                guard request.url?.path.contains("/pause") == true else { return nil }
                // The pause is refused: a 500 of its own, not the list's route.
                return (Data(#"{"error":"nope"}"#.utf8), Self.status(500, for: request))
            }
            return (try JSONEncoder().encode(SchedulesBody(schedules: [schedule("nightly")])), Self.status(200, for: request))
        })
        defer { routes.end() }
        let root = try await makeRoot()
        let screen = ScheduleListViewController(root: root, agents: ScheduleAgentDirectory())
        let window = try show(screen)
        defer { window.isHidden = true; window.rootViewController = nil }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            screen.shownScheduleIDs == ["nightly"]
        }, "the list loads its schedules")

        // The pause is refused: the list keeps the schedule it shows and says
        // what failed where an action says it, never as the list's own failure.
        screen.mutate(schedule("nightly"), .pause)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            screen.actionError != nil
        }, "a failed pause says why")
        #expect(screen.shownScheduleIDs == ["nightly"], "the failed pause keeps the list")
        #expect(screen.loadFailure == nil, "an action's failure is not the list's")
    }

    @Test("a load that fails with schedules on screen keeps them and adds the failure row")
    func failedReloadKeepsTheRows() async throws {
        let answers = ScheduleAnswers(listed: [schedule("nightly")])
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            if let calendar = Self.noCalendar(request) { return calendar }
            guard request.url?.path.hasSuffix("/schedules") == true else { return nil }
            return try answers.answer(for: request)
        })
        defer { routes.end() }
        let root = try await makeRoot()
        let screen = ScheduleListViewController(root: root, agents: ScheduleAgentDirectory())
        let window = try show(screen)
        defer { window.isHidden = true; window.rootViewController = nil }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            screen.shownScheduleIDs == ["nightly"]
        })

        answers.isReachable = false
        screen.setNeedsLoad()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { screen.loadFailure != nil })
        #expect(screen.shownScheduleIDs == ["nightly"], "the refresh that failed keeps what it had")
    }

    @Test("the calendar reads its runs again on a switch from the list, and when a session starts where a schedule runs")
    func theCalendarReadsAgain() async throws {
        let log = CalendarReads()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            switch request.url?.path {
            case "/schedules/calendar":
                log.add()
                return (Data(#"""
                {"from":0,"to":1,"now":1000,"entries":[],"schedules":[{"id":"nightly","name":"Nightly digest","status":"active",
                 "trigger":{"type":"every","intervalMs":3600000,"timeZone":"America/Los_Angeles"},
                 "action":{"type":"new_session","workspaceId":"ws","promptChars":12}}]}
                """#.utf8), Self.status(200, for: request))
            case "/schedules":
                return (try JSONEncoder().encode(SchedulesBody(schedules: [schedule("nightly")])), Self.status(200, for: request))
            case "/agents":
                return (Data(#"{"agents":[]}"#.utf8), Self.status(200, for: request))
            default:
                return nil
            }
        })
        defer { routes.end() }
        let root = try await makeRoot()
        let screen = SchedulesViewController(root: root)
        let window = try show(screen)
        defer { window.isHidden = true; window.rootViewController = nil }
        func settles(at count: Int) async -> Bool {
            let reached = await waitForMainActorCondition(timeout: .seconds(5)) { log.count == count }
            guard reached else { return false }
            return await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { log.count == count }
        }
        func choose(_ index: Int) throws {
            let control = try #require(screen.navigationItem.titleView as? UISegmentedControl)
            control.selectedSegmentIndex = index
            control.sendActions(for: .valueChanged)
        }
        #expect(await settles(at: 1), "Day is the first view")
        try choose(0)
        #expect(await settles(at: 2), "The list reads the runs too, once")
        try choose(1)
        #expect(await settles(at: 3))

        root.windowConnectionOrStandIn.sessionStore.upsert(
            makeTestSession(id: "run-elsewhere", workspaceId: "ws", status: .busy)
        )
        #expect(await settles(at: 4))

        // An old run's session on its way back opens only for who waits for it here.
        let day = try #require(screen.children.compactMap { $0 as? ScheduleCalendarDayViewController }.first)
        day.model.openingEntry = "nightly.cron:1"
        try choose(0)
        #expect(day.model.openingEntry == nil, "The list took the calendar's place")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { log.count >= 5 }, "The list reads whenever it comes on screen")
        try choose(1)
        day.model.openingEntry = "nightly.cron:1"
        screen.navigationController?.setViewControllers([UIViewController()], animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { day.model.openingEntry == nil }, "The screen left")
    }

    @Test("the list follows its runs: a session's change and a new session read again, twice; a minute while a run is open; no failure shows")
    func theListFollowsItsRuns() async throws {
        let server = ListedRuns()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            switch request.url?.path {
            case "/schedules/calendar":
                guard let body = server.read() else { return (Data(#"{"error":"down"}"#.utf8), Self.status(500, for: request)) }
                return (Data(body.utf8), Self.status(200, for: request))
            case "/schedules":
                server.countRead()
                guard server.isReachable else { return (Data(#"{"error":"down"}"#.utf8), Self.status(500, for: request)) }
                return (try JSONEncoder().encode(SchedulesBody(schedules: [schedule("nightly")])), Self.status(200, for: request))
            default:
                return nil
            }
        })
        defer { routes.end() }
        let root = try await makeRoot()
        let store = root.windowConnectionOrStandIn.sessionStore
        func session(_ id: String, _ mark: SessionMark?) -> Session {
            var session = makeTestSession(id: id, workspaceId: "ws", status: mark == .working ? .busy : .ready)
            session.standing = SessionStanding(mark: mark)
            return session
        }
        store.upsert(session("run-1", .working))
        let screen = ScheduleListViewController(root: root, agents: ScheduleAgentDirectory())
        screen.settleAfter = .milliseconds(300)
        let window = try show(screen)
        defer { window.isHidden = true; window.rootViewController = nil }
        func label() -> String {
            screen.collectionView.visibleCells.compactMap { ($0 as? SidebarListCell)?.element.accessibilityLabel }.first ?? ""
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { label().contains("Running") })
        #expect(server.reads == 1)

        // Its row stays at Working though the run failed: the minute's read says so.
        server.state = #"{"state":"error","message":"The model's answer failed","since":2000}"#
        screen.minutePassed()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { label().contains("Failed") })
        #expect(server.reads == 2)
        screen.minutePassed()
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { server.reads == 2 }, "Nothing is open")

        // A session starts where the schedule runs: at once, and once more.
        store.upsert(session("run-2", .working))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { server.reads == 4 })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { server.reads == 4 })

        // A read nobody asked for fails without a word, and the next minute tries again.
        server.isReachable = false
        store.upsert(session("run-3", .working))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { server.reads == 6 && !screen.isLoading })
        #expect(screen.loadFailure == nil && screen.shownScheduleIDs == ["nightly"])
        server.isReachable = true
        screen.minutePassed()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { server.reads == 7 })
    }

    // MARK: - Helpers

    private func show(_ page: UIViewController) throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: page)
        window.makeKeyAndVisible()
        return window
    }

    /// The list also reads the calendar's runs; these tests leave them out, so the cards
    /// show their definitions alone.
    private static func noCalendar(_ request: URLRequest) -> (Data, HTTPURLResponse)? {
        guard request.url?.path.hasSuffix("/schedules/calendar") == true else { return nil }
        return (Data(#"{"error":"not in this test"}"#.utf8), status(500, for: request))
    }

    private static func status(_ code: Int, for request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url ?? URL(fileURLWithPath: "/"),
            statusCode: code,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) ?? HTTPURLResponse()
    }
}

/// The calendar of one schedule with one run, whose session is `run-1`.
private final class ListedRuns: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var program = #"{"state":"working","since":1000}"#
    private var reachable = true

    /// Reads of the list: a failed one may drop its calendar request on the way.
    var reads: Int { lock.withLock { count } }
    /// The session's program status, as JSON.
    var state: String {
        get { lock.withLock { program } }
        set { lock.withLock { program = newValue } }
    }
    var isReachable: Bool {
        get { lock.withLock { reachable } }
        set { lock.withLock { reachable = newValue } }
    }

    func countRead() { lock.withLock { count += 1 } }

    /// The calendar's body; nil while the server can't be reached.
    func read() -> String? {
        lock.withLock {
            guard reachable else { return nil }
            return """
            {"from":0,"to":1,"now":1000,"schedules":[{"id":"nightly","name":"Nightly digest","status":"active",
              "trigger":{"type":"every","intervalMs":3600000,"timeZone":"America/Los_Angeles"},
              "action":{"type":"new_session","workspaceId":"ws","promptChars":12}}],
             "entries":[{"scheduleId":"nightly","slotKey":"every:1","at":1000,"run":{"id":"r","kind":"due","status":"completed",
              "createdAt":1000,"session":{"id":"run-1","status":"ready","programStatus":\(program)}}}]}
            """
        }
    }
}

private final class CalendarReads: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    var count: Int { lock.withLock { reads } }
    func add() { lock.withLock { reads += 1 } }
}

/// The schedules route's body, which the app reads as `AgentScheduleListResponse`.
private struct SchedulesBody: Encodable {
    let schedules: [AgentScheduleSummary]
}

/// The schedules route, reachable until the test says otherwise.
private final class ScheduleAnswers: @unchecked Sendable {
    private let listed: [AgentScheduleSummary]
    private let lock = NSLock()
    private var reachable = true

    init(listed: [AgentScheduleSummary]) {
        self.listed = listed
    }

    var isReachable: Bool {
        get { lock.withLock { reachable } }
        set { lock.withLock { reachable = newValue } }
    }

    func answer(for request: URLRequest) throws -> (Data, HTTPURLResponse)? {
        let url = request.url ?? URL(fileURLWithPath: "/")
        let reachable = isReachable
        let status = reachable ? 200 : 500
        let body = reachable
            ? try JSONEncoder().encode(SchedulesBody(schedules: listed))
            : Data(#"{"error":"down"}"#.utf8)
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
        ) ?? HTTPURLResponse()
        return (body, response)
    }
}
