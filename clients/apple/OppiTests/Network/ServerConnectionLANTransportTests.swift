import Foundation
import Testing
@testable import Oppi

@Suite("ServerConnectionLANTransport")
@MainActor
struct ServerConnectionLANTransportTests {
    @Test func configureDefaultsToPairedTransport() async {
        let connection = ServerConnection()
        let credentials = makeCredentials()

        let configured = await configureTestConnection(connection, credentials: credentials)

        #expect(configured == true)
        #expect(connection.transportPath == .paired)
        #expect(await connection.apiClient?.baseURL.absoluteString == "https://my-server.tail00000.ts.net:7749")
    }

    @Test func verifiedLANDiscoveryUpdatesTransportClients() async {
        let connection = ServerConnection()
        let credentials = makeCredentials()
        #expect(await configureTestConnection(connection, credentials: credentials) == true)

        await discoverTestLANEndpoint(on: connection,
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            )
        )

        #expect(connection.transportPath == .lan)
        #expect(await connection.apiClient?.baseURL.absoluteString == "https://192.168.1.42:7749")
    }

    @Test func activeTurnKeepsPairedCompositionWhenLANIsDiscovered() async {
        let connection = ServerConnection()
        connection.route.networkPathType = { "wifi" }
        var session = makeTestSession(id: "active", workspaceId: "w1")
        session.status = .busy
        connection.sessionStore.upsert(session)
        let credentials = makeCredentials()
        #expect(await configureTestConnection(connection, credentials: credentials) == true)

        let initialWebSocketClient = connection.wsClient
        connection.wsClient?._setStatusForTesting(.connected)

        connection.route.setDiscoveredLANEndpoint(
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            )
        )

        #expect(connection.transportPath == .paired)
        #expect(connection.wsClient === initialWebSocketClient)
        #expect(await connection.apiClient?.baseURL.absoluteString == "https://my-server.tail00000.ts.net:7749")
    }

    @Test func removingLANDiscoveryRebuildsPairedComposition() async {
        let connection = ServerConnection()
        let credentials = makeCredentials()
        #expect(await configureTestConnection(connection, credentials: credentials) == true)

        await discoverTestLANEndpoint(on: connection,
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            )
        )
        #expect(connection.transportPath == .lan)

        let activeWebSocketClient = connection.wsClient

        await connection.route.setDiscoveredLANEndpoint(nil)?.value

        #expect(connection.transportPath == .paired)
        #expect(connection.wsClient !== activeWebSocketClient)
        #expect(await connection.apiClient?.baseURL.absoluteString == "https://my-server.tail00000.ts.net:7749")
    }

    /// A server restart drops its Bonjour advertisement, and the rebuild that
    /// follows finds the server still down. The route retries on its own until
    /// the server answers; a returning advertisement is not what brings it back.
    @Test func rebuildThatFindsTheServerDownRetriesUntilItAnswers() async {
        let clock = ManualRetryClock()
        let server = TestServerAnswer()
        let connection = await connectionWaitingOnRebuildRetry(clock: clock, server: server)
        #expect(connection.availability == .offline, "whatever the timer still tries")

        // Still down: the next wait backs off.
        await clock.fire()
        #expect(await clock.waitForSleepers(1))
        #expect(connection.apiClient == nil)

        server.failure = nil
        await clock.fire()
        for _ in 0..<2_000 where connection.apiClient == nil { await Task.yield() }

        #expect(connection.transportPath == .paired)
        #expect(await connection.apiClient?.baseURL.absoluteString == "https://my-server.tail00000.ts.net:7749")
        #expect(await clock.delays == [.seconds(1), .seconds(2)])
        #expect(await clock.pendingCount == 0, "a committed route must end the retry")
    }

    /// A retry that gets an answer waiting cannot change (401) stops retrying.
    @Test func rebuildRetryAnsweredUnauthorizedStopsRetrying() async {
        let clock = ManualRetryClock()
        let server = TestServerAnswer()
        let connection = await connectionWaitingOnRebuildRetry(clock: clock, server: server)

        let callsBefore = server.calls
        server.failure = SetupRetryFailure.unauthorized.error
        await clock.fire()
        for _ in 0..<2_000 where server.calls == callsBefore { await Task.yield() }
        for _ in 0..<200 { await Task.yield() }

        #expect(server.calls == callsBefore + 1)
        #expect(connection.apiClient == nil)
        #expect(await clock.pendingCount == 0, "a 401 must not arm another wait")
        #expect(await clock.delays == [.seconds(1)])
    }

    /// A pass started elsewhere (a foreground, a path change) replaces the
    /// pending wait; its own failure arms the next one.
    @Test func newerPassReplacesThePendingRebuildRetry() async {
        let clock = ManualRetryClock()
        let server = TestServerAnswer()
        let connection = await connectionWaitingOnRebuildRetry(clock: clock, server: server)

        await connection.route.reevaluateNetworkEndpointAtBoundary()

        #expect(await clock.waitForCancelled(1), "the newer pass must cancel the old wait")
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.pendingCount == 1)
    }

    /// An active scene never waits longer than the foreground cap between
    /// attempts. The first failure opens the 90 s waking window (2 s cap); past
    /// it the same ladder would reach 16 s and 30 s, but active stays at 4 s.
    @Test func rebuildRetryKeepsTheForegroundCap() async {
        let clock = ManualRetryClock()
        let windowClock = ManualRetryClock()
        let server = TestServerAnswer()
        let connection = await connectionWaitingOnRebuildRetry(clock: clock, server: server)
        connection.route.wake.sleep = { try await windowClock.sleep($0) }
        connection.route.sceneIsActive = true

        await clock.fire()
        #expect(await clock.waitForSleepers(1))
        #expect(await windowClock.waitForSleepers(1), "the failure opens the waking window")
        await windowClock.fire()
        #expect(await windowClock.waitForSleepers(1), "its words end before it does")
        await windowClock.fire()
        #expect(await waitUntilOnMain { !connection.route.wake.isWaking })
        #expect(await clock.delays == [1, 2].map { Duration.seconds($0) })

        for _ in 0..<4 {
            await clock.fire()
            #expect(await clock.waitForSleepers(1))
        }

        #expect(await clock.delays == [1, 2, 4, 4, 4, 4].map { Duration.seconds($0) })
    }

    /// A wait armed in the background keeps the 30 s backoff; returning to the
    /// foreground re-arms it at the cap instead of leaving the user waiting.
    @Test func foregroundReturnReschedulesALongRebuildWaitAtTheCap() async {
        let clock = ManualRetryClock()
        let server = TestServerAnswer()
        let connection = await connectionWaitingOnRebuildRetry(clock: clock, server: server)

        for _ in 0..<5 {
            await clock.fire()
            #expect(await clock.waitForSleepers(1))
        }
        #expect(await clock.delays == [1, 2, 4, 8, 16, 30].map { Duration.seconds($0) })

        connection.route.sceneIsActive = true
        #expect(await clock.waitForCancelled(1), "the background wait must be replaced")
        #expect(await clock.pendingCount == 1)
        #expect(await clock.delays.last == ServerWakeWindow.foregroundRetryCap)

        server.failure = nil
        await clock.fire()
        for _ in 0..<2_000 where connection.apiClient == nil { await Task.yield() }
        #expect(connection.apiClient != nil)
        #expect(await clock.pendingCount == 0)
        #expect(await clock.delays == [1, 2, 4, 8, 16, 30, 4].map { Duration.seconds($0) })
    }

    /// An established LAN connection whose server just went down: Bonjour
    /// dropped, the paired rebuild timed out, and one retry wait is pending.
    private func connectionWaitingOnRebuildRetry(
        clock: ManualRetryClock,
        server: TestServerAnswer,
        failure: Error = URLError(.timedOut)
    ) async -> ServerConnection {
        let connection = ServerConnection()
        connection.route.rebuildRetrySleep = { try await clock.sleep($0) }
        let info = makeTestServerInfo()
        #expect(await connection.route.configureForUse(
            credentials: makeCredentials(),
            serverInfoBootstrap: { _, _ in
                server.calls += 1
                if let failure = server.failure { throw failure }
                return info
            }
        ))
        await discoverTestLANEndpoint(on: connection,
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            )
        )
        #expect(connection.transportPath == .lan)

        server.failure = failure
        await connection.route.setDiscoveredLANEndpoint(nil)?.value
        #expect(connection.apiClient == nil)
        #expect(await clock.waitForSleepers(1))
        return connection
    }

    @Test func mismatchedLANDiscoveryKeepsPairedTransport() async {
        let connection = ServerConnection()
        let credentials = makeCredentials()
        #expect(await configureTestConnection(connection, credentials: credentials) == true)

        connection.route.setDiscoveredLANEndpoint(
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "OTHER",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            )
        )

        #expect(connection.transportPath == .paired)
        #expect(await connection.apiClient?.baseURL.absoluteString == "https://my-server.tail00000.ts.net:7749")
    }

    @Test func unpinnedTailscaleCertificateUsesSignedNameOverLANIP() async {
        let connection = ServerConnection()
        let credentials = makeCredentials(tlsFingerprint: nil)
        #expect(await configureTestConnection(connection, credentials: credentials) == true)
        #expect(connection.wsClient?.configuredTLSServerName == nil)

        await discoverTestLANEndpoint(on: connection,
            LANDiscoveredEndpoint(
                host: "192.168.1.42",
                port: 7749,
                serverFingerprintPrefix: "SERVERFINGERPRINT",
                tlsCertFingerprintPrefix: "TLSFINGERPRINT"
            )
        )

        #expect(connection.transportPath == .lan)
        #expect(await connection.apiClient?.baseURL.absoluteString == "https://192.168.1.42:7749")
        #expect(await connection.apiClient?.environment.tlsServerName == "my-server.tail00000.ts.net")
        #expect(connection.wsClient?.configuredTLSServerName == "my-server.tail00000.ts.net")
    }

    private func makeCredentials(tlsFingerprint: String? = "sha256:TLSFINGERPRINTABCDEF") -> ServerCredentials {
        ServerCredentials(
            host: "my-server.tail00000.ts.net",
            port: 7749,
            token: "sk_test",
            name: "Studio",
            scheme: .https,
            serverFingerprint: "sha256:SERVERFINGERPRINTABCDEF",
            tlsCertFingerprint: tlsFingerprint
        )
    }
}

/// True once `condition` holds; false after five seconds, so a regression
/// fails the test instead of hanging the run.
@MainActor
private func waitUntilOnMain(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return true
}

/// What the fake server answers `/server/info` with: nil is up.
@MainActor
final class TestServerAnswer {
    var failure: Error?
    var calls = 0
}
