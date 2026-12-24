import Testing
import Foundation
@testable import Oppi

@Suite("ServerConnection Foreground Recovery")
@MainActor
struct ServerConnectionForegroundRecoveryTests {

    @Test func reconnectIfNeededWithoutApiClientIsNoOp() async {
        let conn = ServerConnection()
        await conn.reconnectIfNeeded()
        #expect(!conn.foregroundRecoveryInFlight)
    }

    @Test func reconnectIfNeededReentrancyGuard() async {
        let conn = await makeForegroundRecoveryConnection()

        await conn.reconnectIfNeeded()
        #expect(!conn.foregroundRecoveryInFlight, "Flag should be reset after completion")
    }

    /// Background, then foreground again, while the first recovery still awaits the server:
    /// the second foreground must reopen what backgrounding closed, not be dropped.
    @Test func foregroundDuringARunningRecoveryReopensTheClosedAppEventStream() async {
        let backend = HeldSessionRecordScript(host: "fg-reopen-\(UUID().uuidString).test")
        defer { backend.unregister() }
        let conn = ServerConnection()
        await configureTestConnection(conn, credentials: ServerCredentials(
            host: backend.host, port: 7749, token: "sk_test", name: "Test",
            serverFingerprint: "sha256:\(backend.host)"
        ))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldSessionRecordURLProtocol.self]
        conn.setAPIClientForTesting(APIClient(
            baseURL: testUnwrap(URL(string: "http://\(backend.host):7749")),
            token: "sk_test",
            configuration: config
        ))
        conn.setSplitStreamCapabilitiesForTesting(appEventStream: true)
        conn._setActiveSessionIdForTesting("s1")
        var opens = 0
        conn._startAppEventStreamForTesting = { _ in opens += 1 }
        var pairingReads = 0
        conn._listPairingApprovalsForTesting = {
            pairingReads += 1
            return []
        }

        let firstForeground = Task { @MainActor in await conn.reconnectIfNeeded() }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { backend.sessionReads == 1 })
        #expect(opens == 1)
        #expect(pairingReads == 0)

        conn.prepareForBackground()
        await conn.reconnectIfNeeded()
        backend.releaseHeldRead()
        await firstForeground.value

        #expect(opens == 2)
        #expect(pairingReads == 0)
        #expect(!conn.foregroundRecoveryInFlight)
    }

    @Test func configuredOfflineConnectionRetriesAtForegroundAndNetworkBoundaries() async throws {
        let conn = ServerConnection()
        let credentials = ServerCredentials(
            host: "recover.example.test",
            port: 443,
            token: "sk_recover",
            name: "Recover",
            scheme: .https,
            serverFingerprint: "sha256:recover"
        )
        var routeReachable = true
        var bootstrapAttempts = 0
        let apiFactory: ServerConnectionAPIClientFactory = { environment, _ in
            makeForegroundRecoveryFailingAPIClient(environment: environment)
        }
        let bootstrap: ServerConnectionInfoBootstrap = { _, _ in
            bootstrapAttempts += 1
            guard routeReachable else { throw URLError(.cannotConnectToHost) }
            return foregroundRecoveryServerInfo()
        }
        #expect(await conn.route.configureForUse(
            credentials: credentials,
            apiClientFactory: apiFactory,
            serverInfoBootstrap: bootstrap
        ))

        routeReachable = false
        #expect(!(await conn.route.reconfigureForExplicitRetry(
            credentials: credentials,
            apiClientFactory: apiFactory,
            serverInfoBootstrap: bootstrap
        )))
        #expect(conn.credentials != nil)
        #expect(conn.apiClient == nil)

        routeReachable = true
        let now = Date()
        conn.sessionStore.markSyncSucceeded(at: now)
        conn.workspaceStore.isLoaded = true
        conn.workspaceStore.markSyncSucceeded(at: now)
        await conn.reconnectIfNeeded()
        #expect(conn.apiClient != nil)

        routeReachable = false
        #expect(!(await conn.route.reconfigureForExplicitRetry(
            credentials: credentials,
            apiClientFactory: apiFactory,
            serverInfoBootstrap: bootstrap
        )))
        routeReachable = true
        conn.handleNetworkPathChange()
        for _ in 0..<100 where conn.apiClient == nil {
            await Task.yield()
        }

        #expect(conn.apiClient != nil)
        #expect(bootstrapAttempts == 5)
    }

    /// A manual Retry that cannot reach the server must not leave the route "recovering":
    /// the connection would keep showing recovery and chat opens would keep waiting for an
    /// attempt that is not coming, even after a later ordinary setup succeeds.
    @Test func failedExplicitRetryDoesNotLeaveTheRouteRecovering() async throws {
        let conn = ServerConnection()
        let credentials = ServerCredentials(
            host: "retry.example.test",
            port: 443,
            token: "sk_retry",
            name: "Retry",
            scheme: .https,
            serverFingerprint: "sha256:retry"
        )
        var routeReachable = false
        let apiFactory: ServerConnectionAPIClientFactory = { environment, _ in
            makeForegroundRecoveryFailingAPIClient(environment: environment)
        }
        let bootstrap: ServerConnectionInfoBootstrap = { _, _ in
            guard routeReachable else { throw URLError(.cannotConnectToHost) }
            return foregroundRecoveryServerInfo()
        }

        #expect(!(await conn.route.reconfigureForExplicitRetry(
            credentials: credentials,
            apiClientFactory: apiFactory,
            serverInfoBootstrap: bootstrap
        )))
        #expect(!conn.route.isTransportDemoting, "a failed Retry is not a route on its way back")

        routeReachable = true
        #expect(await conn.route.configureForUse(
            credentials: credentials,
            apiClientFactory: apiFactory,
            serverInfoBootstrap: bootstrap
        ))
        #expect(!conn.route.isTransportDemoting)
    }

    @Test func reconnectDoesNotTouchReducerTimeline() async {
        // With per-session reducers, the connection has no reducer to touch.
        // This test verifies foreground recovery doesn't crash without one.
        let conn = await makeForegroundRecoveryConnection()
        conn._setActiveSessionIdForTesting("s1")

        await conn.reconnectIfNeeded()

        // If we reach here without crash, the connection correctly avoids
        // reducer access during foreground recovery.
    }

    @Test func reconnectRefreshesWithoutActiveSession() async {
        let conn = await makeForegroundRecoveryConnection()
        await conn.reconnectIfNeeded()
        #expect(!conn.foregroundRecoveryInFlight)
    }

    @Test func reconnectSkipsFullListRefreshWhenRecentSyncIsFresh() async {
        let conn = await makeForegroundRecoveryConnection()

        let now = Date()
        conn.sessionStore.applyServerSnapshot([makeTestSession(workspaceId: "w1")])
        conn.sessionStore.markSyncSucceeded(at: now)
        conn.workspaceStore.isLoaded = true
        conn.workspaceStore.markSyncSucceeded(at: now)

        await conn.reconnectIfNeeded()

        #expect(conn.sessionStore.lastSyncFailed == false)
        #expect(conn.workspaceStore.lastSyncFailed == false)
        #expect(!conn.foregroundRecoveryInFlight)
    }

    @Test func reconnectPerformsFullListRefreshWhenCachedDataIsStale() async {
        let conn = await makeForegroundRecoveryConnection()

        let stale = Date().addingTimeInterval(-600)
        conn.sessionStore.applyServerSnapshot([makeTestSession(workspaceId: "w1")])
        conn.sessionStore.markSyncSucceeded(at: stale)
        conn.workspaceStore.isLoaded = true
        conn.workspaceStore.markSyncSucceeded(at: stale)

        await conn.reconnectIfNeeded()

        #expect(conn.sessionStore.lastSyncFailed == true)
        #expect(conn.workspaceStore.lastSyncFailed == true)
        #expect(!conn.foregroundRecoveryInFlight)
    }

    /// A server that fell asleep before its capabilities ever loaded answers the
    /// foreground's read with a timeout. When it wakes, recovery reads them before it
    /// decides on the app-event stream; without that read the stream stays off until the
    /// user next leaves and returns to the app.
    @Test func wakeRecoveryLoadsCapabilitiesThatNeverLoadedSoTheAppEventStreamStarts() async throws {
        let backend = WakeServerScript(host: "wake-caps.test")
        defer { backend.unregister() }
        backend.sleeping = true
        backend.info = foregroundRecoveryServerInfo()
        let conn = await makeWakeServerConnection(backend, capabilities: nil)
        conn.route.sceneIsActive = true
        let (_, probeClock) = installWakeClocks(conn)
        var awake = false
        var probes = 0
        conn.route.automaticRouteReachabilityProbe = { _, _, _ in
            probes += 1
            return awake
        }
        var streamStarts = 0
        conn._startAppEventStreamForTesting = { _ in streamStarts += 1 }
        conn._listPairingApprovalsForTesting = { [] }

        await conn.reconnectIfNeeded()
        #expect(await waitForMainActorCondition { probes == 1 })
        #expect(await waitForMainActorCondition { conn.route.wake.isWaking })
        #expect(conn.serverCapabilities == nil, "the load against the sleeping server failed")
        #expect(!conn.appEventStreamAvailable)
        #expect(backend.infoReads == 1)

        // The server wakes: its next probe answers, and the wake recovery reads
        // capabilities while reopening.
        awake = true
        backend.sleeping = false
        #expect(await probeClock.waitForSleepers(1), "the wake watch asks again in 2 s")
        await probeClock.fire()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { streamStarts == 1 }, "the app-event stream starts on wake")
        #expect(conn.appEventStreamAvailable)
        #expect(backend.infoReads == 2)
    }

    /// Capabilities loaded before the sleep are stale: the foreground's reload timed out
    /// against the sleeping server. Wake recovery reloads them, so what came back with the
    /// server (here, read aloud) shows without another foreground.
    @Test func wakeRecoveryReloadsCapabilitiesLoadedBeforeTheSleep() async throws {
        let backend = WakeServerScript(host: "wake-speech.test")
        defer { backend.unregister() }
        backend.sleeping = true
        backend.info = foregroundRecoveryServerInfo(capabilities: .init(
            sessionStream: .init(version: 1),
            dictationStream: nil,
            appEventStream: .init(version: 1),
            speech: .init(version: 1)
        ))
        let conn = await makeWakeServerConnection(backend, capabilities: .init(
            sessionStream: .init(version: 1),
            dictationStream: nil,
            appEventStream: .init(version: 1)
        ))
        conn.route.sceneIsActive = true
        let (_, probeClock) = installWakeClocks(conn)
        var awake = false
        conn.route.automaticRouteReachabilityProbe = { _, _, _ in awake }
        conn._startAppEventStreamForTesting = { _ in }
        conn._listPairingApprovalsForTesting = { [] }

        await conn.reconnectIfNeeded()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            conn.requiredSplitStreamCapabilitiesStatusForDiagnostics == "ready:refreshFailed"
        }, "the foreground's reload failed against the sleeping server")
        #expect(!conn.speechAvailable)

        awake = true
        backend.sleeping = false
        #expect(await probeClock.waitForSleepers(1))
        await probeClock.fire()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { conn.speechAvailable }, "the wake reloads capabilities")
    }

    /// A sleeping server holds the foreground's background reload for its full timeout. When the
    /// server wakes inside that window, wake recovery must read afresh rather than wait on the
    /// held read: that read fails, and what came back with the server must still show.
    @Test func wakeRecoveryReadsAgainWhileTheForegroundsReloadIsStillHeld() async throws {
        let backend = WakeServerScript(host: "wake-held.test")
        defer { backend.unregister() }
        backend.sleeping = true
        backend.holdsSleepingReads = true
        backend.info = foregroundRecoveryServerInfo(capabilities: .init(
            sessionStream: .init(version: 1),
            dictationStream: nil,
            appEventStream: .init(version: 1),
            speech: .init(version: 1)
        ))
        let conn = await makeWakeServerConnection(backend, capabilities: .init(
            sessionStream: .init(version: 1),
            dictationStream: nil,
            appEventStream: .init(version: 1)
        ))
        conn.route.sceneIsActive = true
        let (_, probeClock) = installWakeClocks(conn)
        var awake = false
        conn.route.automaticRouteReachabilityProbe = { _, _, _ in awake }
        var streamStarts = 0
        conn._startAppEventStreamForTesting = { _ in streamStarts += 1 }
        conn._listPairingApprovalsForTesting = { [] }

        await conn.reconnectIfNeeded()
        #expect(await waitForMainActorCondition { backend.infoReads == 1 }, "the foreground's reload is out")
        #expect(await waitForMainActorCondition { conn.route.wake.isWaking })
        let startsBeforeWake = streamStarts

        // The server wakes while the foreground's reload still waits on it.
        awake = true
        backend.sleeping = false
        #expect(await probeClock.waitForSleepers(1))
        await probeClock.fire()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { streamStarts > startsBeforeWake }, "wake recovery ran")
        _ = await waitForMainActorCondition(timeout: .milliseconds(300)) { conn.speechAvailable }

        // The held read times out at last.
        backend.failHeldReads()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { conn.speechAvailable }, "the wake read the awake server afresh")
        #expect(backend.infoReads == 2)
    }

    /// The user re-pairs while the foreground's reachability probe is still in flight
    /// against the old credential. Its late "no answer" must not reopen a wake window for
    /// the route it no longer describes.
    @Test func foregroundProbeThatFinishesAfterARepairDoesNotOpenAWakeWindow() async {
        let conn = await makeForegroundRecoveryConnection()
        conn.route.sceneIsActive = true
        let probeHold = AsyncGate()
        var probes = 0
        conn.route.automaticRouteReachabilityProbe = { _, _, _ in
            probes += 1
            await probeHold.wait()
            return false
        }
        let (expiryClock, probeClock) = installWakeClocks(conn)

        await conn.reconnectIfNeeded()
        #expect(await waitForMainActorCondition { probes == 1 })

        #expect(await conn.route.reconfigureForExplicitRetry(
            credentials: ServerCredentials(host: "replacement.test", port: 7749, token: "sk_new", name: "Replacement"),
            serverInfoBootstrap: { _, _ in foregroundRecoveryServerInfo() }
        ))
        #expect(conn.credentials?.host == "replacement.test")
        await probeHold.open()

        _ = await waitForMainActorCondition(timeout: .milliseconds(300)) { conn.route.wake.isWaking }
        #expect(!conn.route.wake.isWaking, "the replaced credential's probe is not a wake signal")
        #expect(await expiryClock.pendingCount == 0)
        #expect(await probeClock.pendingCount == 0)
    }

    @Test func refreshSessionListSkipsNetworkWhenFreshAndNotForced() async {
        let conn = await makeForegroundRecoveryConnection()

        let now = Date()
        conn.sessionStore.applyServerSnapshot([makeTestSession(workspaceId: "w1")])
        conn.sessionStore.markSyncSucceeded(at: now)

        await conn.refreshSessionList(force: false)

        #expect(conn.sessionStore.lastSyncFailed == false)
    }

    @Test func refreshSessionListSkipEmitsStructuredRefreshEvent() async {
        let conn = await makeForegroundRecoveryConnection()

        let now = Date()
        conn.sessionStore.applyServerSnapshot([makeTestSession(workspaceId: "w1")])
        conn.sessionStore.markSyncSucceeded(at: now)

        var skipMetadata: [String: String] = [:]
        conn._onRefreshEventForTesting = { message, metadata, _ in
            if message == "session_list.skip" {
                skipMetadata = metadata
            }
        }

        await conn.refreshSessionList(force: false)

        #expect(skipMetadata["force"] == "0")
        #expect(skipMetadata["cachedSessionCount"] == "1")
        #expect(skipMetadata["durationMs"] != nil)
    }

    @Test func refreshSessionListForceRefreshesEvenWhenFresh() async {
        let conn = await makeForegroundRecoveryConnection()

        let now = Date()
        conn.sessionStore.applyServerSnapshot([makeTestSession(workspaceId: "w1")])
        conn.sessionStore.markSyncSucceeded(at: now)

        await conn.refreshSessionList(force: true)

        #expect(conn.sessionStore.lastSyncFailed == true)
    }

    @Test func refreshWorkspaceCatalogSkipsNetworkWhenFreshAndNotForced() async {
        let conn = await makeForegroundRecoveryConnection()

        let now = Date()
        conn.workspaceStore.workspaces = [makeTestWorkspace()]
        conn.workspaceStore.isLoaded = true
        conn.workspaceStore.markSyncSucceeded(at: now)

        await conn.refreshWorkspaceCatalog(force: false)

        #expect(conn.workspaceStore.lastSyncFailed == false)
    }

    @Test func refreshWorkspaceCatalogForceEmitsEndRefreshEventWithCounts() async {
        let conn = await makeForegroundRecoveryConnection()

        var endMetadata: [String: String] = [:]
        var endLevel: ClientLogLevel?
        conn._onRefreshEventForTesting = { message, metadata, level in
            if message == "workspace_catalog.end" {
                endMetadata = metadata
                endLevel = level
            }
        }

        await conn.refreshWorkspaceCatalog(force: true)

        #expect(endMetadata["force"] == "1")
        #expect(endMetadata["durationMs"] != nil)
        #expect(endMetadata["workspaceCount"] != nil)
        #expect(endMetadata["sessionCount"] != nil)
        #expect(endMetadata["skillCount"] != nil)
        #expect(endLevel != nil)
    }

    /// Voice features follow their backend: foreground recovery reloads capabilities that are
    /// already loaded (without waiting for them), and a failed read aloud reloads them too, so
    /// the speaker goes away with its backend and comes back with it.
    @Test func voiceCapabilitiesReloadOnForegroundAndAfterFailedReadAloud() async throws {
        let backend = VoiceBackendScript(host: "voice-reload.test", speechStates: ["ready"])
        let conn = await makeVoiceCapabilityConnection(backend)
        defer { backend.unregister() }
        conn.setSplitStreamCapabilitiesForTesting(speech: true)

        // The backend stopped while the app was away.
        backend.setSpeechStates(["unreachable"])
        await conn.reconnectIfNeeded()
        #expect(await waitForMainActorCondition { !conn.speechAvailable })

        backend.setSpeechStates(["ready"])
        await conn.reconnectIfNeeded()
        #expect(await waitForMainActorCondition { conn.speechAvailable })

        // It stops again; the next read aloud fails and takes the speaker with it.
        backend.setSpeechStates(["unreachable"])
        let serverId = "sha256:read-aloud-\(UUID().uuidString)"
        conn.currentServerId = serverId
        AISharingConsent.device.grant(.voice(.speech, backends: conn.voiceBackends), serverId: serverId)
        defer { AISharingConsent.device.withdrawAll(serverId: serverId) }
        let read = try #require(conn.sessionContent.speechReader())
        await #expect(throws: (any Error).self) { _ = try await read("Hello.") }
        #expect(await waitForMainActorCondition { !conn.speechAvailable })
    }

    /// `/server/info` answers before a backend probe settles, so the first read after a
    /// backend comes back can still say `unreachable`. The app reads once more after the
    /// probe's timeout, and the speaker returns on that same foreground. A backend that
    /// stays down costs that one extra read, never a loop.
    @Test func voiceBackendNotReadyIsReadOnceMoreAfterItsProbe() async throws {
        // Read 1 started the server's probe; read 2 sees its result.
        let backend = VoiceBackendScript(
            host: "voice-follow-up.test",
            speechStates: ["unreachable", "ready"],
            reportsVoiceBackends: true
        )
        let conn = await makeVoiceCapabilityConnection(backend)
        defer { backend.unregister() }
        conn._voiceBackendFollowUpDelayForTesting = .milliseconds(50)
        conn.setSplitStreamCapabilitiesForTesting(speech: false)

        await conn.reconnectIfNeeded()
        #expect(await waitForMainActorCondition { conn.speechAvailable })
        #expect(backend.infoReads == 2)

        backend.setSpeechStates(["unreachable"])
        await conn.refreshStreamCapabilities()
        #expect(!conn.speechAvailable)
        #expect(await waitForMainActorCondition { backend.infoReads == 4 })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            backend.infoReads == 4
        })
        #expect(!conn.speechAvailable)
    }

    private func makeVoiceCapabilityConnection(_ backend: VoiceBackendScript) async -> ServerConnection {
        let conn = ServerConnection()
        await configureTestConnection(conn, credentials: ServerCredentials(
            host: backend.host, port: 7749, token: "sk_test", name: "Test",
            serverFingerprint: "sha256:\(backend.host)"
        ))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VoiceCapabilityURLProtocol.self]
        conn.setAPIClientForTesting(APIClient(
            baseURL: testUnwrap(URL(string: "http://\(backend.host):7749")),
            token: "sk_test",
            configuration: config
        ))
        return conn
    }

    private func makeForegroundRecoveryConnection() async -> ServerConnection {
        let conn = ServerConnection()
        await configureTestConnection(conn, credentials: ServerCredentials(
            host: "test.local", port: 7749, token: "sk_test", name: "Test",
            serverFingerprint: "sha256:foreground-recovery"
        ))
        conn.setAPIClientForTesting(makeForegroundRecoveryFailingAPIClient())
        return conn
    }

    /// A connection whose setup answered `capabilities`, so a test can start it with
    /// none loaded, and whose later reads reach `backend`.
    private func makeWakeServerConnection(
        _ backend: WakeServerScript,
        capabilities: ServerInfo.Capabilities?
    ) async -> ServerConnection {
        let conn = ServerConnection()
        await configureTestConnection(
            conn,
            credentials: ServerCredentials(
                host: backend.host, port: 7749, token: "sk_test", name: "Wake",
                serverFingerprint: "sha256:\(backend.host)"
            ),
            serverInfo: foregroundRecoveryServerInfo(capabilities: capabilities)
        )
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WakeServerURLProtocol.self]
        conn.setAPIClientForTesting(APIClient(
            baseURL: testUnwrap(URL(string: "http://\(backend.host):7749")),
            token: "sk_test",
            configuration: config
        ))
        return conn
    }
}

/// The wake window and its 2 s probe wait on separate clocks, so a test fires the probe
/// and leaves the 90 s expiry alone.
@MainActor
private func installWakeClocks(_ conn: ServerConnection) -> (expiry: ManualRetryClock, probe: ManualRetryClock) {
    let expiry = ManualRetryClock()
    let probe = ManualRetryClock()
    conn.route.wake.sleep = { duration in
        if duration == ServerWakeWindow.retryCap {
            try await probe.sleep(duration)
        } else {
            try await expiry.sleep(duration)
        }
    }
    return (expiry, probe)
}

private func makeForegroundRecoveryFailingAPIClient(
    environment: OppiClientEnvironment? = nil
) -> APIClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ForegroundRecoveryFailingURLProtocol.self]
    config.timeoutIntervalForRequest = 0.1
    config.timeoutIntervalForResource = 0.1
    config.waitsForConnectivity = false
    return APIClient(
        environment: environment ?? OppiClientEnvironment(
            baseURL: URL(string: "http://test.local:7749")!,
            bearerToken: "sk_test"
        ),
        configuration: config
    )
}

private func foregroundRecoveryServerInfo(
    capabilities: ServerInfo.Capabilities? = .init(
        sessionStream: .init(version: 1),
        dictationStream: nil,
        appEventStream: .init(version: 1)
    )
) -> ServerInfo {
    ServerInfo(
        name: "Test",
        version: "1.0.0",
        uptime: 1,
        os: "darwin",
        arch: "arm64",
        hostname: "test.local",
        nodeVersion: "22",
        piVersion: "1",
        configVersion: 1,
        identity: nil,
        uploadProtocol: nil,
        images: nil,
        capabilities: capabilities,
        stats: .init(
            workspaceCount: 0,
            activeSessionCount: 0,
            totalSessionCount: 0,
            skillCount: 0,
            modelCount: 0
        )
    )
}

/// A server whose `/server/info` the test scripts: asleep it times out, awake it answers
/// `info`. Registered by host so tests running side by side keep their own.
private final class WakeServerScript: @unchecked Sendable {
    let host: String
    private let lock = NSLock()
    private var reads = 0
    private var isSleeping = true
    private var holding = false
    private var held: [WakeServerURLProtocol] = []
    private var answer = foregroundRecoveryServerInfo()

    nonisolated(unsafe) private static var registry: [String: WakeServerScript] = [:]
    private static let registryLock = NSLock()

    init(host: String) {
        self.host = host
        Self.registryLock.withLock { Self.registry[host] = self }
    }

    static func script(for host: String?) -> WakeServerScript? {
        registryLock.withLock { host.flatMap { registry[$0] } }
    }

    func unregister() {
        Self.registryLock.withLock { _ = Self.registry.removeValue(forKey: host) }
    }

    var sleeping: Bool {
        get { lock.withLock { isSleeping } }
        set { lock.withLock { isSleeping = newValue } }
    }

    var info: ServerInfo {
        get { lock.withLock { answer } }
        set { lock.withLock { answer = newValue } }
    }

    /// Asleep, `/server/info` stays pending until `failHeldReads`, as a sleeping server holds
    /// a request for its full timeout, instead of failing at once.
    var holdsSleepingReads: Bool {
        get { lock.withLock { holding } }
        set { lock.withLock { holding = newValue } }
    }

    var infoReads: Int { lock.withLock { reads } }

    /// Every held read times out now.
    func failHeldReads() {
        let requests = lock.withLock {
            defer { held.removeAll() }
            return held
        }
        requests.forEach { $0.fail(URLError(.timedOut)) }
    }

    func stopHolding(_ request: WakeServerURLProtocol) {
        lock.withLock { held.removeAll { $0 === request } }
    }

    /// The answer, or nil when the request is held.
    func respond(to url: URL, request: WakeServerURLProtocol) throws -> (Data, Int)? {
        switch url.path {
        case "/server/info":
            let (sleeping, holds, info) = lock.withLock {
                reads += 1
                if isSleeping, holding { held.append(request) }
                return (isSleeping, holding, answer)
            }
            if sleeping {
                if holds { return nil }
                throw URLError(.timedOut)
            }
            return (try JSONEncoder().encode(info), 200)
        default:
            return (Data(#"{"error":"not found"}"#.utf8), 404)
        }
    }
}

/// Serves each request from the `WakeServerScript` registered for its host.
private final class WakeServerURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let script = WakeServerScript.script(for: url.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        self.script = script
        do {
            guard let (data, status) = try script.respond(to: url, request: self) else { return }
            let response = testUnwrap(HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private var script: WakeServerScript?

    func fail(_ error: Error) {
        client?.urlProtocol(self, didFailWithError: error)
    }

    override func stopLoading() {
        script?.stopHolding(self)
    }
}

/// A server whose read-aloud backend state the test scripts, one `/server/info` read at a
/// time. Registered by host so tests running side by side keep their own.
private final class VoiceBackendScript: @unchecked Sendable {
    let host: String
    private let reportsVoiceBackends: Bool
    private let lock = NSLock()
    private var speechStates: [String]
    private var reads = 0

    nonisolated(unsafe) private static var registry: [String: VoiceBackendScript] = [:]
    private static let registryLock = NSLock()

    init(host: String, speechStates: [String], reportsVoiceBackends: Bool = false) {
        self.host = host
        self.speechStates = speechStates
        self.reportsVoiceBackends = reportsVoiceBackends
        Self.registryLock.withLock { Self.registry[host] = self }
    }

    static func script(for host: String?) -> VoiceBackendScript? {
        registryLock.withLock { host.flatMap { registry[$0] } }
    }

    func unregister() {
        Self.registryLock.withLock { _ = Self.registry.removeValue(forKey: host) }
    }

    /// States for the next reads, in order; the last one repeats.
    func setSpeechStates(_ states: [String]) {
        lock.withLock { speechStates = states }
    }

    var infoReads: Int { lock.withLock { reads } }

    func respond(to url: URL) throws -> (Data, Int) {
        switch url.path {
        case "/server/info":
            let state = lock.withLock {
                reads += 1
                return speechStates.count > 1 ? speechStates.removeFirst() : speechStates[0]
            }
            return (try JSONEncoder().encode(serverInfo(speechState: state)), 200)
        case "/speech":
            return (Data(#"{"error":"Read aloud backend is not reachable"}"#.utf8), 503)
        default:
            return (Data(#"{"error":"not found"}"#.utf8), 404)
        }
    }

    private func serverInfo(speechState: String) -> ServerInfo {
        let base = foregroundRecoveryServerInfo()
        return ServerInfo(
            name: base.name, version: base.version, uptime: base.uptime, os: base.os,
            arch: base.arch, hostname: base.hostname, nodeVersion: base.nodeVersion,
            piVersion: base.piVersion, configVersion: base.configVersion,
            identity: nil, uploadProtocol: nil, images: nil,
            capabilities: .init(
                sessionStream: .init(version: 1),
                dictationStream: nil,
                appEventStream: nil,
                speech: speechState == "ready" ? .init(version: 1) : nil
            ),
            stats: base.stats,
            voiceBackends: reportsVoiceBackends
                ? [.init(feature: "speech", label: "Read aloud", state: speechState)]
                : nil
        )
    }
}

/// Serves each request from the `VoiceBackendScript` registered for its host.
private final class VoiceCapabilityURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let script = VoiceBackendScript.script(for: url.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let (data, status) = try script.respond(to: url)
            let response = testUnwrap(HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class ForegroundRecoveryFailingURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }

    override func stopLoading() {}
}

/// Holds the first `/sessions/` read in flight so a test can interleave background +
/// foreground while `recoverAtForeground()` is suspended after reopening the stream.
private final class HeldSessionRecordScript: @unchecked Sendable {
    let host: String
    private let lock = NSLock()
    private var reads = 0
    private var held: HeldSessionRecordURLProtocol?

    nonisolated(unsafe) private static var registry: [String: HeldSessionRecordScript] = [:]
    private static let registryLock = NSLock()

    init(host: String) {
        self.host = host
        Self.registryLock.withLock { Self.registry[host] = self }
    }

    static func script(for host: String?) -> HeldSessionRecordScript? {
        registryLock.withLock { host.flatMap { registry[$0] } }
    }

    func unregister() {
        Self.registryLock.withLock { _ = Self.registry.removeValue(forKey: host) }
    }

    var sessionReads: Int { lock.withLock { reads } }

    func handle(url: URL, request: HeldSessionRecordURLProtocol) -> Bool {
        guard url.path.hasPrefix("/sessions/") else { return false }
        return lock.withLock {
            reads += 1
            if reads == 1 {
                held = request
                return true
            }
            return false
        }
    }

    func releaseHeldRead() {
        let request = lock.withLock {
            defer { held = nil }
            return held
        }
        request?.fail(URLError(.cannotConnectToHost))
    }

    func stopHolding(_ request: HeldSessionRecordURLProtocol) {
        lock.withLock {
            if held === request { held = nil }
        }
    }
}

private final class HeldSessionRecordURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var script: HeldSessionRecordScript?

    override func startLoading() {
        guard let url = request.url, let script = HeldSessionRecordScript.script(for: url.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        self.script = script
        if !script.handle(url: url, request: self) {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        }
    }

    func fail(_ error: Error) {
        client?.urlProtocol(self, didFailWithError: error)
    }

    override func stopLoading() {
        script?.stopHolding(self)
    }
}
