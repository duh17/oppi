import Testing
import Foundation
@testable import Oppi

/// What one return to the app costs the server: app-event sockets opened and list reads per
/// background cycle. A return used to open the global stream twice and read the workspace
/// catalog, skills, and session list twice (once at foreground, once in the stream's handshake).
@Suite("Foreground return cost", .serialized)
@MainActor
struct ForegroundReturnCostTests {
    @Test func returnInsideTheCloseGraceKeepsTheSocketAndReadsNothing() async throws {
        let rig = try await ReturnRig.make()
        let keepAlive = BackgroundKeepAlive(
            backgroundTasks: rig.tasks,
            sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }
        )

        keepAlive.closeAfterGrace { rig.connection.prepareForBackground() }
        keepAlive.end()
        await rig.connection.reconnectIfNeeded()

        #expect(rig.sockets.opened == 0)
        #expect(rig.listReads == ListReads(workspaces: 0, skills: 0, sessions: 0))
        #expect(rig.pairingApprovalReads == 1)
        #expect(rig.connection.appEventStreamTransportState == .connected)
        await rig.end()
    }

    @Test func returnAfterTheGraceReopensOnceAndReadsSessionsOnly() async throws {
        let rig = try await ReturnRig.make()
        let keepAlive = BackgroundKeepAlive(backgroundTasks: rig.tasks, sleep: { _ in })

        keepAlive.closeAfterGrace { rig.connection.prepareForBackground() }
        await rig.tasks.waitForEnd()
        #expect(rig.connection.appEventStreamTransportState == .disconnected)

        keepAlive.end()
        await rig.connection.reconnectIfNeeded()
        #expect(await rig.waitForSessionListRead(), "a return reads the session list: \(rig.sessionReadDiagnosis)")

        #expect(rig.sockets.opened == 1)
        // Session rows ride on events the stream dropped; the catalog is inside its freshness window.
        #expect(rig.listReads == ListReads(workspaces: 0, skills: 0, sessions: 1))
        await rig.end()
    }

    @Test func returnAfterTheCatalogWentStaleReadsItOnce() async throws {
        let rig = try await ReturnRig.make()
        rig.connection.workspaceStore.markSyncSucceeded(
            at: Date().addingTimeInterval(-ServerConnection.listRefreshMinimumInterval - 1)
        )

        rig.connection.prepareForBackground()
        await rig.connection.reconnectIfNeeded()
        #expect(await rig.waitForSessionListRead())

        #expect(rig.sockets.opened == 1)
        #expect(rig.listReads == ListReads(workspaces: 1, skills: 1, sessions: 1))
        await rig.end()
    }

    /// The path report that follows a wake finds the focused socket closed, and used to restart
    /// the stream the foreground had just started.
    @Test func pathReportDuringTheOpeningDoesNotRestartTheStream() async throws {
        let rig = try await ReturnRig.make()
        rig.sockets.holdHandshake = true

        rig.connection.prepareForBackground()
        await rig.connection.reconnectIfNeeded()
        #expect(rig.sockets.opened == 1)

        rig.connection.handleNetworkPathChange()
        #expect(rig.sockets.opened == 1)

        rig.sockets.holdHandshake = false
        rig.sockets.deliverHandshake()
        #expect(await rig.waitForSessionListRead())
        #expect(rig.sockets.opened == 1)
        await rig.end()
    }

    // MARK: Resume (`appEventStream` v2)

    @Test func aServerWithoutResumeIsAskedNothingNew() async throws {
        let rig = try await ReturnRig.make()

        rig.connection.prepareForBackground()
        await rig.connection.reconnectIfNeeded()
        #expect(await rig.waitForSessionListRead())

        #expect(rig.sockets.requests.count == 2)
        #expect(rig.sockets.requests.allSatisfy { $0.url?.query == nil })
        await rig.end()
    }

    @Test func aReturnToAResumingServerReplaysWhatItMissedAndReadsNoList() async throws {
        let server = NumberedAppEvents()
        let rig = try await ReturnRig.make(numbered: server)
        #expect(rig.sockets.requests.first?.url?.query == "resume=1")

        rig.connection.prepareForBackground()
        server.emit(#"{"type":"session_summary","sessionId":"s1","workspaceId":"w1","emittedAt":43,"summary":\#(Self.summaryJSON(id: "s1", name: "Renamed while away"))}"#)
        server.emit(#"{"type":"session_deleted","sessionId":"s2","workspaceId":"w1","emittedAt":44}"#)
        await rig.connection.reconnectIfNeeded()

        #expect(await waitForMainActorCondition {
            rig.connection.sessionStore.session(id: "s1")?.name == "Renamed while away"
                && rig.connection.sessionStore.session(id: "s2") == nil
        })
        let reopened = try #require(rig.sockets.requests.last?.url)
        #expect(Self.query(reopened) == ["resume": "1", "streamEpoch": server.streamEpoch, "afterCursor": "0"])
        _ = await rig.settle()
        #expect(rig.listReads == ListReads(workspaces: 0, skills: 0, sessions: 0))
        // Neither the return nor the resumed handshake reads approvals.
        #expect(rig.pairingApprovalReads == 0)
        await rig.end()
    }

    @Test func aServerThatNoLongerHoldsTheMissedEventsGetsTheListsReadAgain() async throws {
        let server = NumberedAppEvents()
        let rig = try await ReturnRig.make(numbered: server)

        rig.connection.prepareForBackground()
        // The server restarted: its events count from another boot.
        server.streamEpoch = "boot-2"
        await rig.connection.reconnectIfNeeded()
        #expect(await rig.waitForSessionListRead())

        #expect(Self.query(try #require(rig.sockets.requests.last?.url))["afterCursor"] == "0")
        #expect(rig.listReads == ListReads(workspaces: 0, skills: 0, sessions: 1))
        // Only the snapshot handshake reads approvals; the return skips its own read.
        #expect(await waitForMainActorCondition { rig.pairingApprovalReads == 1 })
        await rig.end()
    }

    private static func query(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    private static func summaryJSON(id: String, name: String) -> String {
        #"{"id":"\#(id)","workspaceId":"w1","name":"\#(name)","status":"ready","createdAt":1700000000000,"lastActivity":1700000001000,"messageCount":1,"tokens":{"input":1,"output":1,"cacheRead":0,"cacheWrite":0},"cost":0}"#
    }
}

/// A server that numbers its events (`appEventStream` v2): a socket opened with `resume=1` and
/// this boot's `streamEpoch` gets every event after its `afterCursor` replayed after the
/// handshake; any other socket gets a snapshot handshake.
@MainActor
private final class NumberedAppEvents {
    var streamEpoch = "boot-1"
    private var events: [String] = []

    /// An event sent while no socket was open, numbered as the server numbers it.
    func emit(_ json: String) {
        events.append(String(json.dropLast()) + ",\"cursor\":\(events.count + 1)}")
    }

    func answer(_ request: URLRequest) -> [String] {
        let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        let after = items.first { $0.name == "afterCursor" }?.value.flatMap(Int.init)
        let resumed = after != nil && items.first { $0.name == "streamEpoch" }?.value == streamEpoch
        let handshake = #"{"type":"app_events_connected","serverTime":42,"snapshotRequired":\#(!resumed),"streamEpoch":"\#(streamEpoch)","cursor":\#(events.count)}"#
        guard resumed, let after else { return [handshake] }
        return [handshake] + events.dropFirst(after)
    }
}

private struct ListReads: Equatable {
    let workspaces: Int
    let skills: Int
    let sessions: Int
}

/// One connection against an in-memory server: counted HTTP reads, and a socket that answers
/// every open with `app_events_connected`.
@MainActor
private final class ReturnRig {
    let connection = ServerConnection()
    let sockets = ReturnSockets()
    let tasks = FakeBackgroundTasks()
    private let reads = ReturnReadCounter()
    private var scope: TestURLProtocol.RouteScope?
    private(set) var pairingApprovalReads = 0

    var listReads: ListReads {
        ListReads(
            workspaces: reads.count(path: "/workspaces"),
            skills: reads.count(path: "/skills"),
            sessions: reads.count(path: "/sessions/recent")
        )
    }

    /// `numbered`: the server numbers its events and resumes (`appEventStream` v2).
    static func make(numbered: NumberedAppEvents? = nil) async throws -> ReturnRig {
        let rig = ReturnRig()
        if let numbered {
            rig.sockets.answer = { numbered.answer($0) }
        }
        let connection = rig.connection
        let reads = rig.reads
        rig.scope = TestURLProtocol.routeScope { request in
            reads.record(path: request.url?.path ?? "")
            let body: String
            switch request.url?.path {
            case "/workspaces": body = "{\"serverNow\":1700000000000,\"workspaces\":[],\"summaries\":[]}"
            case "/skills": body = "{\"skills\":[]}"
            case "/sessions/recent": body = "{\"sessions\":[]}"
            default: body = "{}"
            }
            let response = try #require(HTTPURLResponse(
                url: request.url ?? URL(string: "https://return.example.test")!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ))
            return (Data(body.utf8), response)
        }
        let configuration = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: configuration)
        // The route's own client factory, not only an installed client: a
        // foreground recovery may rebuild the route, and the rebuilt client must
        // still be this rig's URLProtocol-backed one. A real client would read an
        // unreachable host, so the return would leave the list unread and the
        // wait in each test would time out.
        let client = APIClient(
            environment: OppiClientEnvironment(
                baseURL: try #require(URL(string: "https://return.example.test:7749")),
                bearerToken: "sk_return"
            ),
            configuration: configuration
        )
        #expect(await configureTestConnection(
            connection,
            credentials: ServerCredentials(
                host: "return.example.test",
                port: 7749,
                token: "sk_return",
                name: "Return",
                scheme: .https,
                serverFingerprint: "sha256:return"
            ),
            apiClient: client
        ))
        connection.setSplitStreamCapabilitiesForTesting(appEventStream: true, appEventResume: numbered != nil)
        connection._listPairingApprovalsForTesting = { [weak rig] in
            rig?.pairingApprovalReads += 1
            return []
        }
        connection._connectStreamForTesting = { AsyncStream { $0.finish() } }
        connection._appEventWebSocketFactoryForTesting = { request in rig.sockets.make(request) }

        // A connection that has been in the foreground a while: lists loaded, stream up.
        connection.workspaceStore.isLoaded = true
        connection.workspaceStore.markSyncSucceeded(at: Date())
        connection.sessionStore.markSyncSucceeded(at: Date())
        connection.startAppEventStreamIfAvailable()
        #expect(await waitForMainActorCondition { connection.appEventStreamTransportState == .connected })
        // The first handshake's own reads belong to setup, not to a return.
        #expect(await rig.waitForSessionListRead())
        // The handshake's approvals read is the last of its repairs.
        #expect(await waitForMainActorCondition { rig.pairingApprovalReads == 1 })
        // An empty session list always reads again; a connection in use has rows.
        connection.sessionStore.upsert(makeTestSession(id: "s1", workspaceId: "w1"))
        connection.sessionStore.upsert(makeTestSession(id: "s2", workspaceId: "w1"))
        connection.sessionStore.markSyncSucceeded(at: Date())
        rig.sockets.resetCount()
        reads.reset()
        rig.pairingApprovalReads = 0
        return rig
    }

    /// The requests a return started in the background have been answered.
    func settle() async -> Bool {
        await scope?.settle() ?? true
    }

    /// Ends the test's connection and its handler once the requests a return starts in the
    /// background (the capability reload) have been answered.
    func end() async {
        _ = await scope?.settle()
        connection._appEventWebSocketFactoryForTesting = nil
        connection._connectStreamForTesting = nil
        connection.disconnectAppEventStream()
        connection.disconnectStream()
        scope?.end()
    }

    /// The handshake's repair read the session list and finished. Finished means its
    /// refresh tasks are over, not only that the store stopped syncing: a list refresh
    /// still saves the list to the cache after that, and a return made in that window
    /// joins the setup's refresh instead of reading, so the return reads nothing: the
    /// state gates failed in (no session read, nothing syncing, the stream up).
    func waitForSessionListRead() async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(10)) {
            reads.count(path: "/sessions/recent") >= 1 && !connection.sessionStore.isSyncing
                && connection.sessionListRefreshTask == nil
                && connection.workspaceCatalogRefreshTask == nil
        }
    }

    /// What a failed `waitForSessionListRead` needs to explain itself: whether the read
    /// never came, or came and left the store syncing. The repair reads the catalog before
    /// the session list and the session leg waits behind it, so the catalog's own reads,
    /// failure and refresh are named too: a leg that reaches no request here, with nothing
    /// running and nothing failed, is the one a failure has to rule out first.
    var sessionReadDiagnosis: String {
        "session reads \(reads.count(path: "/sessions/recent")), "
            + "workspace reads \(reads.count(path: "/workspaces")), "
            + "skills reads \(reads.count(path: "/skills")), "
            + "syncing \(connection.sessionStore.isSyncing), "
            + "lastSyncFailed \(connection.sessionStore.lastSyncFailed), "
            + "workspaceSyncFailed \(connection.workspaceStore.lastSyncFailed), "
            + "stream \(connection.appEventStreamTransportState), "
            + "listRefreshRunning \(connection.sessionListRefreshTask != nil), "
            + "catalogRefreshRunning \(connection.workspaceCatalogRefreshTask != nil)"
    }
}

@MainActor
private final class ReturnSockets {
    private(set) var opened = 0
    /// Every open's request, setup's included.
    private(set) var requests: [URLRequest] = []
    /// While set, an open waits for `deliverHandshake()` instead of answering at once.
    var holdHandshake = false
    /// The frames the server sends a socket as it opens: a snapshot handshake unless a test
    /// stands in a numbered server.
    var answer: (URLRequest) -> [String] = { _ in
        [#"{"type":"app_events_connected","serverTime":42,"snapshotRequired":true}"#]
    }
    /// The transport holds its socket weakly, so the sockets live here.
    private var sockets: [ReturnSocket] = []
    private var held: [(ReturnSocket, [String])] = []

    func resetCount() { opened = 0 }

    func make(_ request: URLRequest) -> PersistentWebSocketTransport {
        opened += 1
        requests.append(request)
        let socket = ReturnSocket()
        sockets.append(socket)
        let frames = answer(request)
        if holdHandshake {
            held.append((socket, frames))
        } else {
            socket.deliver(frames)
        }
        return socket.transport
    }

    func deliverHandshake() {
        held.forEach { $0.0.deliver($0.1) }
        held.removeAll()
    }
}

@MainActor
private final class ReturnSocket {
    private var queued: [Result<URLSessionWebSocketTask.Message, Error>] = []
    private var pending: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?

    lazy var transport = PersistentWebSocketTransport(
        identity: self,
        resume: {},
        receive: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.receive()
        },
        sendPing: { $0(nil) },
        cancel: { [weak self] _, _ in self?.resolve(.failure(CancellationError())) },
        response: { nil },
        closeCode: { .invalid }
    )

    func deliver(_ frames: [String]) {
        frames.forEach { resolve(.success(.string($0))) }
    }

    private func receive() async throws -> URLSessionWebSocketTask.Message {
        if !queued.isEmpty { return try queued.removeFirst().get() }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }

    private func resolve(_ result: Result<URLSessionWebSocketTask.Message, Error>) {
        if let pending {
            self.pending = nil
            pending.resume(with: result)
        } else {
            queued.append(result)
        }
    }
}

private final class ReturnReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String: Int] = [:]

    func record(path: String) {
        lock.lock()
        defer { lock.unlock() }
        paths[path, default: 0] += 1
    }

    func count(path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return paths[path, default: 0]
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        paths.removeAll()
    }
}
