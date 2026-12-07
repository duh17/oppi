import Foundation
import Network
import Testing
@testable import Oppi

// MARK: - ServerConnection.handleNetworkPathChange Tests

@Suite("ServerConnection Network Path Change", .serialized)
@MainActor
struct ServerConnectionNetworkPathChangeTests {

    // MARK: - Endpoint Clearing

    @Test func pathChangeClearsLANEndpointAndFallsToPaired() async {
        let (conn, pipe) = await makeConnectionOnLAN()
        #expect(conn.transportPath == .lan)

        conn.handleNetworkPathChange()
        // Demotion rebuilds the paired route asynchronously, as in production.
        #expect(await waitForMainActorCondition { conn.transportPath == .paired && !conn.route.isTransportDemoting })

        #expect(conn.transportPath == .paired)
        #expect(await conn.apiClient?.baseURL.absoluteString == "https://my-server.tail00000.ts.net:7749")
    }

    @Test func pathChangeWhenAlreadyPairedStaysPaired() async {
        let conn = await makeConnectionPaired()
        #expect(conn.transportPath == .paired)

        conn.handleNetworkPathChange()

        #expect(conn.transportPath == .paired)
        #expect(await conn.apiClient?.baseURL.absoluteString == "https://my-server.tail00000.ts.net:7749")
    }

    // MARK: - Plugin Screen Stream

    @Test(.timeLimit(.minutes(1)))
    func pathChangeMovesThePluginScreenSocketOntoThePairedRoute() async throws {
        let (conn, _) = await makeConnectionOnLAN()
        let factory = ScriptedScreenSocketFactory(pings: [])
        conn._pluginScreenWebSocketFactoryForTesting = factory.makeTransport
        defer { conn._pluginScreenWebSocketFactoryForTesting = nil }

        let stream = try #require(PluginScreenStream.shared(for: conn))
        let watch = stream.watch(entry: "test.entry", scope: "server", page: "list") { _ in }
        let lan = try await factory.request(0)
        #expect(lan.url?.host == "192.168.1.42", "The first socket opens on the discovered LAN host")
        #expect(lan.url?.path == "/screens/stream")

        conn.handleNetworkPathChange()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            conn.transportPath == .paired && !conn.route.isTransportDemoting
        })

        let paired = try await factory.request(1)
        #expect(paired.url?.host == "my-server.tail00000.ts.net",
                "The rebuilt route must move the plugin screen socket off the dead LAN host")
        #expect(paired.url?.scheme == "wss")
        #expect(paired.url?.port == 7749)
        #expect(await waitForMainActorCondition { factory.sockets.count > 1 && factory.sockets[1].watched == ["list"] },
                "The watch is sent again on the new socket")
        stream.unwatch(watch)
    }

    // MARK: - Reconnect Decisions by WS Status

    @Test func reconnecting_forcesImmediateReconnect() async {
        let (conn, pipe) = await makeConnectionOnLAN()
        conn.wsClient?._setStatusForTesting(.reconnecting(attempt: 5))

        conn.handleNetworkPathChange()
        // Demotion rebuilds the paired route asynchronously, as in production.
        #expect(await waitForMainActorCondition { conn.transportPath == .paired && !conn.route.isTransportDemoting })

        // cancelReconnectBackoff sets status to .disconnected, then connectStream()
        // starts a fresh connection. The WS client should exist and not be in
        // .reconnecting state anymore.
        #expect(conn.wsClient != nil)
        #expect(conn.transportPath == .paired)
        // Should NOT still be stuck in reconnecting with the old attempt count
        if case .reconnecting(let attempt) = conn.wsClient?.status {
            #expect(attempt <= 1, "Should have reset reconnect attempts, not carried forward attempt 5")
        }
    }

    @Test func connectedViaLAN_forcesReconnect() async {
        let (conn, pipe) = await makeConnectionOnLAN()
        conn.wsClient?._setStatusForTesting(.connected)
        #expect(conn.transportPath == .lan)

        conn.handleNetworkPathChange()
        // Demotion rebuilds the paired route asynchronously, as in production.
        #expect(await waitForMainActorCondition { conn.transportPath == .paired && !conn.route.isTransportDemoting })

        // After path change, endpoint should be paired and WS should be
        // reconnecting or connecting (not still .connected to dead LAN IP)
        #expect(conn.transportPath == .paired)
        #expect(conn.wsClient?.status != .connected,
                "Should not remain connected to the stale LAN IP")
    }

    @Test func connectedViaPaired_noReconnect() async {
        let conn = await makeConnectionPaired()
        conn.wsClient?._setStatusForTesting(.connected)
        #expect(conn.transportPath == .paired)

        conn.handleNetworkPathChange()

        // Paired (Tailscale) connections survive network changes —
        // Tailscale handles mobility internally. Should stay connected.
        #expect(conn.wsClient?.status == .connected)
        #expect(conn.transportPath == .paired)
    }

    @Test func disconnected_triggersReconnect() async {
        let (conn, pipe) = await makeConnectionOnLAN()
        conn.wsClient?._setStatusForTesting(.disconnected)

        conn.handleNetworkPathChange()
        // Demotion rebuilds the paired route asynchronously, as in production.
        #expect(await waitForMainActorCondition { conn.transportPath == .paired && !conn.route.isTransportDemoting })

        // Should attempt to reconnect with the updated (paired) endpoint
        #expect(conn.transportPath == .paired)
        #expect(conn.wsClient != nil)
    }

    @Test func connecting_noForceReconnect() async {
        let conn = await makeConnectionPaired()
        conn.wsClient?._setStatusForTesting(.connecting)

        conn.handleNetworkPathChange()

        // .connecting state is transient — let the in-progress handshake
        // finish or fail on its own. Endpoint is already updated for next attempt.
        #expect(conn.transportPath == .paired)
    }

    // MARK: - Session Preservation

    @Test func pathChangePreservesFocusedSessionId() async {
        let (conn, pipe) = await makeConnectionOnLAN()
        conn._setActiveSessionIdForTesting("s1")
        conn.wsClient?._setStatusForTesting(.connected)

        conn.handleNetworkPathChange()
        // Demotion rebuilds the paired route asynchronously, as in production.
        #expect(await waitForMainActorCondition { conn.transportPath == .paired && !conn.route.isTransportDemoting })

        #expect(conn.focusedSessionId == "s1",
                "Focused session must survive network path change")
    }

    @Test func pathChangePreservesReducerTimeline() async {
        let (conn, pipe) = await makeConnectionOnLAN()
        conn.wsClient?._setStatusForTesting(.connected)

        pipe.reducer.process(.agentStart(sessionId: "s1"))
        pipe.reducer.process(.textDelta(sessionId: "s1", delta: "hello world"))
        pipe.reducer.process(.agentEnd(sessionId: "s1"))
        let countBefore = pipe.reducer.items.count
        #expect(countBefore > 0)

        conn.handleNetworkPathChange()
        // Demotion rebuilds the paired route asynchronously, as in production.
        #expect(await waitForMainActorCondition { conn.transportPath == .paired && !conn.route.isTransportDemoting })

        #expect(pipe.reducer.items.count == countBefore,
                "Timeline must not be cleared by network path change")
    }

    // MARK: - No WS Client

    @Test func pathChangeWithoutWSClientIsNoOp() {
        let conn = ServerConnection()
        // Not configured — no wsClient
        conn.handleNetworkPathChange()
        // Should not crash
        #expect(conn.wsClient == nil)
    }

    // MARK: - Helpers

    private func makeLANCredentials() -> ServerCredentials {
        ServerCredentials(
            host: "my-server.tail00000.ts.net",
            port: 7749,
            token: "sk_test",
            name: "Studio",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsCertFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )
    }

    private func makeConnectionOnLAN() async -> (conn: ServerConnection, pipe: TestEventPipeline) {
        let conn = ServerConnection()
        let creds = makeLANCredentials()
        await configureTestConnection(conn, credentials: creds)
        conn._setActiveSessionIdForTesting("s1")
        let pipe = TestEventPipeline(sessionId: "s1", connection: conn)

        // Simulate Bonjour discovering a matching LAN endpoint
        await discoverTestLANEndpoint(on: conn,
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            )
        )
        return (conn, pipe)
    }

    private func makeConnectionPaired() async -> ServerConnection {
        let conn = ServerConnection()
        let creds = makeLANCredentials()
        await configureTestConnection(conn, credentials: creds)
        // No LAN endpoint — stays on paired/Tailscale
        return conn
    }
}

// MARK: - Plugin Screen Foreground Resume

/// A plugin page watching when the app goes away can come back to a server it cannot reach
/// yet. Foreground recovery must un-suspend the page's stream even with no route, or the
/// route's later commit (`installAPIClient`) and the page's Retry both drop the watch until
/// another foreground.
@Suite("Plugin Screen Foreground Resume", .serialized)
@MainActor
struct PluginScreenForegroundResumeTests {
    private struct WatchRig {
        let conn: ServerConnection
        let credentials: ServerCredentials
        let factory: ScriptedScreenSocketFactory
        let stream: PluginScreenStream
        let watch: String
        let first: ScriptedScreenSocket
    }

    @Test(.timeLimit(.minutes(1)))
    func foregroundWithoutARouteResumesTheStreamForTheCommittedRoute() async throws {
        let rig = try await makeWatchingPage()
        await failRoutePass(rig)

        rig.conn.prepareForBackground()
        #expect(rig.first.closeCode == .goingAway)
        await rig.conn.reconnectIfNeeded()
        #expect(rig.conn.apiClient == nil, "the foreground route pass failed: the server is unreachable")

        await commitRoute(rig)

        let resumed = try await rig.factory.socket(1)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { resumed.watched == ["list"] },
                "\(resumed.sent) sockets \(rig.factory.sockets.count)")
        rig.stream.unwatch(rig.watch)
    }

    /// A route torn down without a new one commits no client: the page's socket closes with
    /// it instead of retrying the old route, and the next commit sends its watch again.
    @Test(.timeLimit(.minutes(1)))
    func aRouteWithoutAClientClosesTheSocketAndTheNextCommitWatchesAgain() async throws {
        let rig = try await makeWatchingPage()

        await failRoutePass(rig)

        #expect(rig.first.isCanceled, "no client: the socket on the old route closes")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(150)) {
            rig.factory.sockets.count == 1
        }, "no route: nothing reconnects")

        await commitRoute(rig)

        let resumed = try await rig.factory.socket(1)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { resumed.watched == ["list"] },
                "\(resumed.sent) sockets \(rig.factory.sockets.count)")
        rig.stream.unwatch(rig.watch)
    }

    @Test(.timeLimit(.minutes(1)))
    func retryAfterAForegroundWithoutARouteReopensTheSocketOnceTheRouteCommits() async throws {
        let rig = try await makeWatchingPage()
        await failRoutePass(rig)

        rig.conn.prepareForBackground()
        await rig.conn.reconnectIfNeeded()
        #expect(rig.conn.apiClient == nil)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(150)) {
            rig.factory.sockets.count == 1
        }, "no route is committed: the stream must not open a socket yet")

        // The page's Retry row, still with no route: it must not be a silent no-op.
        rig.stream.reconnect()
        await commitRoute(rig)

        let resumed = try await rig.factory.socket(1)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { resumed.watched == ["list"] },
                "\(resumed.sent) sockets \(rig.factory.sockets.count)")
        rig.stream.unwatch(rig.watch)
    }

    /// A connected page whose socket the stream opened once, before the server goes away.
    private func makeWatchingPage() async throws -> WatchRig {
        let conn = ServerConnection()
        let credentials = makeTestCredentials(
            host: "plugin-foreground.test",
            fingerprint: "sha256:plugin-foreground"
        )
        #expect(await configureTestConnection(conn, credentials: credentials))
        let factory = ScriptedScreenSocketFactory(pings: [])
        conn._pluginScreenWebSocketFactoryForTesting = factory.makeTransport
        let stream = try #require(PluginScreenStream.shared(for: conn))
        let watch = stream.watch(entry: "test.entry", scope: "server", page: "list") { _ in }
        let first = try await factory.socket(0)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { first.watched == ["list"] },
                "\(first.sent) sockets \(factory.sockets.count)")
        return WatchRig(
            conn: conn, credentials: credentials, factory: factory,
            stream: stream, watch: watch, first: first
        )
    }

    /// The server went away: a route pass that reaches nothing commits no client, as at a
    /// foreground after a reboot with the Mac still off the network.
    private func failRoutePass(_ rig: WatchRig) async {
        let configured = await rig.conn.route.reconfigureForExplicitRetry(
            credentials: rig.credentials,
            apiClientFactory: { _, _ in makeTestURLProtocolClient(host: rig.credentials.host) },
            serverInfoBootstrap: { _, _ in throw URLError(.cannotConnectToHost) }
        )
        #expect(!configured)
        #expect(rig.conn.apiClient == nil)
    }

    /// The route comes back and commits: installing its client is what reconnects the stream.
    private func commitRoute(_ rig: WatchRig) async {
        let configured = await rig.conn.route.configureForUse(
            credentials: rig.credentials,
            apiClientFactory: { _, _ in makeTestURLProtocolClient(host: rig.credentials.host) },
            serverInfoBootstrap: { _, _ in makeTestServerInfo() }
        )
        #expect(configured)
        #expect(rig.conn.apiClient != nil)
    }
}

// MARK: - Reconnect Delay Sanity (complements WebSocketClientReconnectBackoffTests)

@Suite("Network Path Change — Reconnect Delay Sanity")
@MainActor
struct PathChangeReconnectDelaySanityTests {

    @Test func persistentSubscriptionsContinuePastFormerAttemptCeiling() {
        #expect(WebSocketRecoveryPolicy.nextReconnectAttempt(after: 10) == 11)
        #expect(WebSocketRecoveryPolicy.nextReconnectAttempt(after: 10_000) == 10_001)
        #expect(WebSocketRecoveryPolicy.nextReconnectAttempt(after: Int.max) == Int.max)
    }

    @Test func reconnectDelayStaysBoundedDuringProlongedOutage() {
        // Persistent streams now retry until their owner disconnects them. The
        // per-attempt cap prevents a prolonged outage from growing unbounded.
        for attempt in [7, 10, 100, Int.max] {
            let delay = WebSocketClient.reconnectDelay(attempt: attempt)
            #expect(delay >= 11.25, "Capped delay should retain jitter lower bound")
            #expect(delay <= 18.75, "Capped delay should retain jitter upper bound")
        }
    }

    @Test func protocolAndPolicyCloseCodesAreTerminal() {
        let closed = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTCONN))
        let terminalCodes: [URLSessionWebSocketTask.CloseCode] = [
            .protocolError,
            .unsupportedData,
            .invalidFramePayloadData,
            .policyViolation,
            .messageTooBig,
        ]
        for closeCode in terminalCodes {
            #expect(WebSocketRecoveryPolicy.isTerminalReceiveFailure(closed, closeCode: closeCode))
        }
        for closeCode in [
            URLSessionWebSocketTask.CloseCode.normalClosure,
            .goingAway,
            .abnormalClosure,
            .internalServerError,
            URLSessionWebSocketTask.CloseCode(
                rawValue: WebSocketRecoveryPolicy.authExpiredCloseCodeRawValue
            ) ?? .goingAway,
        ] {
            #expect(!WebSocketRecoveryPolicy.isTerminalReceiveFailure(closed, closeCode: closeCode))
        }
        // A frame over maximumMessageSize fails locally with no close code; the next socket
        // gets the same frame, so it must not reconnect.
        let tooLarge = NSError(domain: NSPOSIXErrorDomain, code: Int(EMSGSIZE))
        #expect(WebSocketRecoveryPolicy.isTerminalReceiveFailure(tooLarge, closeCode: .invalid))
        #expect(
            WebSocketRecoveryPolicy.isAuthExpiredCloseCode(
                URLSessionWebSocketTask.CloseCode(
                    rawValue: WebSocketRecoveryPolicy.authExpiredCloseCodeRawValue
                ) ?? .goingAway
            )
        )
    }
}

// MARK: - ConnectionCoordinator Path Change Integration Tests

@Suite("Network Path Recovery Boundaries")
struct NetworkPathRecoveryBoundaryTests {
    @Test func satisfiedAfterUnsatisfiedIsBoundaryWhenInterfaceSignatureIsUnchanged() {
        #expect(NetworkPathRecoveryDecision.isRecoveryBoundary(
            previousSignature: "wifi:en0",
            previousWasSatisfied: false,
            nextSignature: "wifi:en0",
            nextIsSatisfied: true
        ))
    }

    @Test func repeatedSatisfiedPathWithUnchangedSignatureIsNotBoundary() {
        #expect(!NetworkPathRecoveryDecision.isRecoveryBoundary(
            previousSignature: "wifi:en0",
            previousWasSatisfied: true,
            nextSignature: "wifi:en0",
            nextIsSatisfied: true
        ))
    }

    @Test func changedSatisfiedInterfaceIsBoundary() {
        #expect(NetworkPathRecoveryDecision.isRecoveryBoundary(
            previousSignature: "wifi:en0",
            previousWasSatisfied: true,
            nextSignature: "cell:pdp_ip0",
            nextIsSatisfied: true
        ))
    }
}

@Suite("ConnectionCoordinator Network Path Change", .serialized)
@MainActor
struct ConnectionCoordinatorPathChangeTests {

    @Test func applyNetworkPathChangeClearsLANOnAllConnections() async {
        let (coordinator, _) = makeCoordinator()

        let server = makeServer(
            id: "sha256:SERVERFINGERPRINTABCDEF",
            name: "Studio",
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )
        coordinator.serverStore.addOrUpdate(server)
        let conn = await coordinator.ensureTestConnectionReady(for: server)

        // Put connection on LAN
        await coordinator._applyLANDiscoveryForTesting([
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            ),
        ])
        #expect(conn.transportPath == .lan)

        // Simulate network path change (calls handleNetworkPathChange on all connections)
        coordinator._applyNetworkPathChangeForTesting()
        // Demotion rebuilds the paired route asynchronously, as in production.
        #expect(await waitForMainActorCondition { conn.transportPath == .paired && !conn.route.isTransportDemoting })

        #expect(conn.transportPath == .paired,
                "LAN endpoint should be cleared after network path change")
    }

    @Test func applyNetworkPathChangeAffectsMultipleServers() async {
        let (coordinator, _) = makeCoordinator()

        let serverA = makeServer(
            id: "sha256:SERVERAFINGERPRINT",
            name: "Server A",
            host: "server-a.tail00000.ts.net",
            scheme: .https,
            tlsFingerprint: "sha256:TLSAFINGERPRINTABCDEF"
        )
        let serverB = makeServer(
            id: "sha256:SERVERBFINGERPRINT",
            name: "Server B",
            host: "server-b.tail00000.ts.net",
            scheme: .https,
            tlsFingerprint: "sha256:TLSBFINGERPRINTABCDEF"
        )
        coordinator.serverStore.addOrUpdate(serverA)
        coordinator.serverStore.addOrUpdate(serverB)

        let connA = await coordinator.ensureTestConnectionReady(for: serverA)
        let connB = await coordinator.ensureTestConnectionReady(for: serverB)

        // Put server A on LAN, server B stays paired
        await coordinator._applyLANDiscoveryForTesting([
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERAFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSAFINGERPRINT"
            ),
        ])
        #expect(connA.transportPath == .lan)
        #expect(connB.transportPath == .paired)

        coordinator._applyNetworkPathChangeForTesting()
        // Demotion rebuilds the paired route asynchronously, as in production.
        #expect(await waitForMainActorCondition { connA.transportPath == .paired && !connA.route.isTransportDemoting })

        #expect(connA.transportPath == .paired, "Server A should fall back to paired")
        #expect(connB.transportPath == .paired, "Server B should remain paired")
    }

    @Test func pathMonitorStartAndStopAreIdempotent() {
        let (coordinator, _) = makeCoordinator()

        // Start twice — should not crash
        coordinator.startNetworkPathMonitor()
        coordinator.startNetworkPathMonitor()

        // Stop twice — should not crash
        coordinator.stopNetworkPathMonitor()
        coordinator.stopNetworkPathMonitor()
    }

    @Test func unsatisfiedPathCancelsPendingSatisfiedRecovery() async {
        let (coordinator, _) = makeCoordinator()
        let server = makeServer(
            id: "sha256:SERVERFINGERPRINTABCDEF",
            name: "Studio",
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )
        coordinator.serverStore.addOrUpdate(server)
        let connection = await coordinator.ensureTestConnectionReady(for: server)
        await coordinator._applyLANDiscoveryForTesting([
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            ),
        ])
        #expect(connection.transportPath == .lan)

        coordinator._handleNetworkPathStateForTesting(signature: "wifi:en0", isSatisfied: true)
        coordinator._handleNetworkPathStateForTesting(signature: "wifi:en0", isSatisfied: false)
        coordinator._handleNetworkPathStateForTesting(signature: "wifi:en0", isSatisfied: true)
        coordinator._handleNetworkPathStateForTesting(signature: "wifi:en0", isSatisfied: false)
        try? await Task.sleep(for: .milliseconds(300))

        #expect(connection.transportPath == .lan)
    }

    // MARK: - Full LAN→Tailscale Transition Simulation

    @Test func simulateLANToTailscaleTransition() async {
        let (coordinator, _) = makeCoordinator()

        let server = makeServer(
            id: "sha256:SERVERFINGERPRINTABCDEF",
            name: "Studio",
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )
        coordinator.serverStore.addOrUpdate(server)
        await coordinator.switchToTestServer(server)

        let conn = coordinator.activeConnection

        // Step 1: Bonjour discovers LAN endpoint (user is on home WiFi)
        await coordinator._applyLANDiscoveryForTesting([
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            ),
        ])
        #expect(conn.transportPath == .lan)
        #expect(await conn.apiClient?.baseURL.absoluteString == "https://192.168.1.42:7749")

        // Step 2: User has an active session
        conn._setActiveSessionIdForTesting("s1")
        conn.sessionStore.upsert(makeTestSession(id: "s1", workspaceId: "w1", status: .busy))

        // Step 3: WS was connected via LAN
        conn.wsClient?._setStatusForTesting(.connected)

        // Step 4: User walks out — network interface changes.
        // NWPathMonitor fires → coordinator calls handleNetworkPathChange on all connections.
        // (In real code, this goes through the debounce; we call directly for test.)
        coordinator._applyNetworkPathChangeForTesting()
        // Demotion rebuilds the paired route asynchronously, as in production.
        #expect(await waitForMainActorCondition { conn.transportPath == .paired && !conn.route.isTransportDemoting })

        // Step 5: Verify recovery
        #expect(conn.transportPath == .paired,
                "Should fall back to paired/Tailscale endpoint")
        #expect(await conn.apiClient?.baseURL.absoluteString == "https://my-server.tail00000.ts.net:7749",
                "API client should use Tailscale address")
        #expect(conn.focusedSessionId == "s1",
                "Focused session must survive the transition")
        #expect(conn.sessionStore.sessions.first(where: { $0.id == "s1" })?.status == .busy,
                "Session status must survive the transition")
        #expect(conn.wsClient?.status != .connected,
                "Old LAN connection should be torn down")
    }

    @Test func simulateReconnectingDuringLANToTailscale() async {
        let (coordinator, _) = makeCoordinator()

        let server = makeServer(
            id: "sha256:SERVERFINGERPRINTABCDEF",
            name: "Studio",
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )
        coordinator.serverStore.addOrUpdate(server)
        await coordinator.switchToTestServer(server)

        let conn = coordinator.activeConnection

        // LAN endpoint active
        await coordinator._applyLANDiscoveryForTesting([
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            ),
        ])
        #expect(conn.transportPath == .lan)

        // WS was already reconnecting (TCP to LAN died, backoff in progress)
        conn.wsClient?._setStatusForTesting(.reconnecting(attempt: 7))

        // NWPathMonitor fires
        coordinator._applyNetworkPathChangeForTesting()
        // Demotion rebuilds the paired route asynchronously, as in production.
        #expect(await waitForMainActorCondition { conn.transportPath == .paired && !conn.route.isTransportDemoting })

        // Should have cancelled the stale backoff and started fresh
        #expect(conn.transportPath == .paired)
        // Should NOT still be at attempt 7
        if case .reconnecting(let attempt) = conn.wsClient?.status {
            #expect(attempt <= 1,
                    "Reconnect attempt should reset after path change, not carry attempt \(attempt)")
        }
    }

    @Test func simulateTailscaleToLAN_defersPromotionDuringActiveTurn() async {
        let (coordinator, _) = makeCoordinator()

        let server = makeServer(
            id: "sha256:SERVERFINGERPRINTABCDEF",
            name: "Studio",
            host: "my-server.tail00000.ts.net",
            scheme: .https,
            tlsFingerprint: "sha256:TLSFINGERPRINTABCDEF"
        )
        coordinator.serverStore.addOrUpdate(server)
        await coordinator.switchToTestServer(server)

        let conn = coordinator.activeConnection
        #expect(conn.transportPath == .paired)

        // Connected via Tailscale
        conn.wsClient?._setStatusForTesting(.connected)

        // Network changes (walked back into LAN range)
        coordinator._applyNetworkPathChangeForTesting()

        // Tailscale connection should NOT be disrupted
        #expect(conn.wsClient?.status == .connected,
                "Working Tailscale connection should not be force-closed")
        #expect(conn.transportPath == .paired,
                "Should stay paired until Bonjour discovers LAN endpoint")

        // A Bonjour promotion must not interrupt an active turn, even when
        // the new LAN endpoint is verified and the paired socket is healthy.
        conn.route.networkPathType = { "wifi" }
        var session = makeTestSession(id: "active-turn", workspaceId: "w1")
        session.status = .busy
        conn.sessionStore.upsert(session)
        conn.route.setDiscoveredLANEndpoint(
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            )
        )
        #expect(conn.transportPath == .paired,
                "Active turn should keep its paired transport")
        #expect(await conn.apiClient?.baseURL.absoluteString == "https://my-server.tail00000.ts.net:7749",
                "API and stream must remain on the active turn's route")
    }

    // MARK: - Helpers

    private func makeCoordinator() -> (ConnectionCoordinator, ServerStore) {
        UserDefaults.standard.removeObject(forKey: "pairedServerIds")
        KeychainService.deleteAllServers()
        let store = ServerStore()
        store.load()
        let coordinator = ConnectionCoordinator(serverStore: store)
        coordinator.networkPathType = { "wifi" }
        return (coordinator, store)
    }

    private func makeServer(
        id: String,
        name: String,
        host: String = "localhost",
        scheme: ServerScheme = .http,
        tlsFingerprint: String? = nil
    ) -> PairedServer {
        let creds = ServerCredentials(
            host: host,
            port: 7749,
            token: "sk_test",
            name: name,
            scheme: scheme,
            serverFingerprint: id,
            tlsCertFingerprint: tlsFingerprint
        )

        guard let server = PairedServer(from: creds, sortOrder: 0) else {
            preconditionFailure("Failed to create PairedServer for test")
        }

        return server
    }
}

// MARK: - Reconnect Backoff Curve Tests (delay verification)

@Suite("WebSocket Reconnect Delay Curve")
@MainActor
struct ReconnectDelayCurveTests {

    @Test func firstThreeAttemptsAreSubSecond() {
        for attempt in 1...3 {
            let delay = WebSocketClient.reconnectDelay(attempt: attempt)
            #expect(delay < 1.0, "Attempt \(attempt) delay \(delay) should be sub-second for fast recovery")
        }
    }

    @Test func laterAttemptsEscalate() {
        let delay4 = WebSocketClient.reconnectDelay(attempt: 4)
        let delay6 = WebSocketClient.reconnectDelay(attempt: 6)
        let delay10 = WebSocketClient.reconnectDelay(attempt: 10)

        #expect(delay4 >= 1.0, "Attempt 4 should have at least 1s delay")
        #expect(delay6 > delay4, "Delay should escalate")
        #expect(delay10 <= 20.0, "Cap should prevent excessive delays")
    }
}
