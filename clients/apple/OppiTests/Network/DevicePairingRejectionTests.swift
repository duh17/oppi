import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// A pairing the server refuses (`DeviceAuthError.pairingRefused`) is learned by
/// the connection's device-key session from the server's own answers, and drives
/// every screen's state from it. A failure that waiting can fix never does.
@MainActor
@Suite("Refused device pairing")
struct DevicePairingRejectionTests {
    private static let serverName = "Studio"
    private static let host = "studio.example.test"
    private static let oldHost = "old.example.test"
    private static let serverId = "sha256:refused-pairing"

    /// One request's answer: a status and its JSON body.
    typealias Answer = (status: Int, json: String)

    nonisolated private static var future: Int { Int(Date().addingTimeInterval(600).timeIntervalSince1970 * 1_000) }
    nonisolated static var challenge: Answer {
        (200, #"{"nonce":"n1","audience":"oppi:refresh:v1","expiresAt":\#(future)}"#)
    }
    nonisolated private static var refreshed: Answer { (200, #"{"accessToken":"at_paired","expiresAt":\#(future)}"#) }
    /// The server's real refusals (`server/src/routes/identity.ts`).
    nonisolated private static var unknownDevice: Answer { (404, #"{"error":"unknown_device"}"#) }
    nonisolated private static var revoked: Answer { (403, #"{"error":"revoked"}"#) }

    private func credentials(
        deviceId: String = "dev_refused",
        host: String = Self.host,
        accessToken: String = "at_expired",
        expiresAt: Int64 = 0,
        refreshChallenge: DeviceAuthChallenge? = nil,
        tlsCertFingerprint: String? = nil
    ) -> ServerCredentials {
        ServerCredentials(
            host: host,
            port: 7749,
            token: "",
            name: Self.serverName,
            scheme: .https,
            serverFingerprint: Self.serverId,
            tlsCertFingerprint: tlsCertFingerprint,
            deviceCredential: DeviceCredential(
                deviceId: deviceId,
                accessToken: accessToken,
                expiresAt: expiresAt,
                refreshChallenge: refreshChallenge
            )
        )
    }

    /// Answers each request with `answer`, keyed by host and `METHOD /path`; a nil
    /// answer is a route the test did not plan.
    private func scope(
        _ answer: @escaping @Sendable (_ host: String, _ route: String) -> Answer?
    ) -> TestURLProtocol.RouteScope {
        TestURLProtocol.routeScope { request in
            let route = "\(request.httpMethod ?? "") \(request.url?.path ?? "")"
            guard let answer = answer(request.url?.host ?? "", route) else {
                throw TestURLProtocol.UnplannedRoute(route: route)
            }
            return try mockJSONResponse(status: answer.status, json: answer.json, for: request)
        }
    }

    private static let serverInfoJSON: String = {
        let data = (try? JSONEncoder().encode(makeTestServerInfo())) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }()

    private func configure(
        _ connection: ServerConnection,
        client: APIClient,
        credentials: ServerCredentials
    ) async -> Bool {
        await connection.route.configureForUse(
            credentials: credentials,
            apiClientFactory: { _, _ in client },
            serverInfoBootstrap: { client, _ in try await client.serverInfo() }
        )
    }

    private func makeConnection() -> ServerConnection {
        ServerConnection(loadDeviceKey: { InMemoryP256DeviceKey() })
    }

    // MARK: The server's refusals

    /// A store reset or a revoke: the server refuses the challenge itself, the
    /// first thing a refresh asks for.
    @Test func aChallengeRefusedForAnUnknownDeviceDrivesTheUnpairedState() async throws {
        let info = Self.serverInfoJSON
        let scope = scope { _, route in
            switch route {
            case "POST /auth/challenge": Self.unknownDevice
            case "GET /server/info": (200, info)
            default: nil
            }
        }
        defer { scope.end() }
        let connection = makeConnection()

        let configured = await configure(connection, client: makeTestURLProtocolClient(host: Self.host), credentials: credentials())

        #expect(!configured)
        #expect(await waitForMainActorCondition { connection.devicePairing == .rejected })
        #expect(connection.availability == .unpaired(serverName: Self.serverName))
        #expect(connection.availability.unavailableTitle == "Not Paired with Studio")
        #expect(connection.unreachableRemedy == .pairAgain)
    }

    /// On the LAN and paired routes alike the device is refused: a refusal on the
    /// first candidate ends the pass, so the second's failure neither drops the
    /// refusal nor arms a retry the server would refuse again.
    @Test func aRefusalOnTheLANEndsTheRoutePassAtTheUnpairedState() async throws {
        let info = Self.serverInfoJSON
        let lanHost = "192.168.1.42"
        let pairedChallenges = OSAllocatedUnfairLock(initialState: 0)
        let scope = scope { host, route in
            switch (host, route) {
            case (lanHost, "POST /auth/challenge"): return Self.unknownDevice
            case (Self.host, "POST /auth/challenge"):
                pairedChallenges.withLock { $0 += 1 }
                return (503, "<html>Service Unavailable</html>")
            case (_, "GET /server/info"): return (200, info)
            default: return nil
            }
        }
        defer { scope.end() }
        let connection = makeConnection()
        connection.route.networkPathType = { "wifi" }
        _ = connection.route.setDiscoveredLANEndpoint(LANDiscoveredEndpoint(
            host: lanHost,
            port: 7749,
            serverFingerprintPrefix: "refused",
            tlsCertFingerprintPrefix: "TLSPIN"
        ))

        let configured = await connection.route.configureForUse(
            credentials: credentials(tlsCertFingerprint: "sha256:TLSPINABCDEF"),
            apiClientFactory: { environment, _ in makeTestURLProtocolClient(host: environment.baseURL.host ?? "") },
            serverInfoBootstrap: { client, _ in try await client.serverInfo() }
        )

        #expect(!configured)
        #expect(await waitForMainActorCondition { connection.devicePairing == .rejected })
        #expect(connection.availability == .unpaired(serverName: Self.serverName))
        #expect(!connection.route.canRetryInitialTransportOnTimer, "no retry is armed against a refused device")
        #expect(pairedChallenges.withLock { $0 } == 0, "the refusal ends the pass before the paired route")
        _ = await scope.settle()
    }

    /// The device-key session's callbacks do not keep the connection alive: a
    /// connection let go is freed with its session.
    @Test func aConnectionWithADeviceKeySessionIsFreedOnceReleased() async throws {
        let info = Self.serverInfoJSON
        let scope = scope { _, route in
            switch route {
            case "POST /auth/challenge": Self.unknownDevice
            case "GET /server/info": (200, info)
            default: nil
            }
        }
        defer { scope.end() }
        weak var released: ServerConnection?
        do {
            let connection = makeConnection()
            let configured = await configure(
                connection,
                client: makeTestURLProtocolClient(host: Self.host),
                credentials: credentials()
            )
            #expect(!configured)
            #expect(await waitForMainActorCondition { connection.devicePairing == .rejected })
            released = connection
        }
        _ = await scope.settle()
        #expect(await waitForMainActorCondition { released == nil }, "the released connection is freed")
    }

    /// A refresh signed over a cached challenge, refused as the server refuses a revoked device.
    @Test func aRevokedRefreshDrivesTheUnpairedState() async throws {
        let info = Self.serverInfoJSON
        let scope = scope { _, route in
            switch route {
            case "POST /auth/refresh": Self.revoked
            case "GET /server/info": (200, info)
            default: nil
            }
        }
        defer { scope.end() }
        let connection = makeConnection()
        let cached = DeviceAuthChallenge(nonce: "n0", audience: "oppi:refresh:v1", expiresAt: Self.future)

        let configured = await configure(
            connection,
            client: makeTestURLProtocolClient(host: Self.host),
            credentials: credentials(refreshChallenge: cached)
        )

        #expect(!configured)
        #expect(await waitForMainActorCondition { connection.devicePairing == .rejected })
    }

    /// What waiting can fix: a rate limit, a server or proxy failing on its end,
    /// the gate's "HTTPS required", and a nonce still unknown after its one retry.
    enum TransientFailure: String, CaseIterable, Sendable {
        case refreshRateLimited, refreshUnavailable, nonceUnknownTwice, challengeRateLimited, challengeHTTPSRequired

        func answer(_ route: String) -> Answer? {
            let challenge = DevicePairingRejectionTests.challenge
            switch (self, route) {
            case (.refreshRateLimited, "POST /auth/challenge"): return challenge
            case (.refreshRateLimited, "POST /auth/refresh"): return (429, #"{"error":"rate_limited"}"#)
            case (.refreshUnavailable, "POST /auth/challenge"): return challenge
            case (.refreshUnavailable, "POST /auth/refresh"): return (503, "<html>Service Unavailable</html>")
            case (.nonceUnknownTwice, "POST /auth/challenge"): return challenge
            case (.nonceUnknownTwice, "POST /auth/refresh"): return (401, #"{"error":"unknown_nonce"}"#)
            case (.challengeRateLimited, "POST /auth/challenge"): return (429, #"{"error":"Too many challenge requests"}"#)
            case (.challengeHTTPSRequired, "POST /auth/challenge"): return (403, #"{"error":"HTTPS required"}"#)
            default: return nil
            }
        }

        /// The device-auth route whose answer the case is about.
        var refusedRoute: String {
            switch self {
            case .refreshRateLimited, .refreshUnavailable, .nonceUnknownTwice: "POST /auth/refresh"
            case .challengeRateLimited, .challengeHTTPSRequired: "POST /auth/challenge"
            }
        }
    }

    @Test(arguments: TransientFailure.allCases)
    func aFailureWaitingCanFixLeavesThePairingAlone(_ failure: TransientFailure) async throws {
        let info = Self.serverInfoJSON
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let scope = scope { _, route in
            if route == failure.refusedRoute { asked.withLock { $0 += 1 } }
            if route == "GET /server/info" { return (200, info) }
            return failure.answer(route)
        }
        defer { scope.end() }
        let connection = makeConnection()

        _ = await configure(connection, client: makeTestURLProtocolClient(host: Self.host), credentials: credentials())

        #expect(asked.withLock { $0 } > 0, "the server was asked and answered \(failure)")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            connection.devicePairing == .paired
        }, "\(failure) is not a refused pairing")
        if case .unpaired = connection.availability { Issue.record("\(failure) shows the unpaired state") }
        connection.tearDownAfterTerminalFailure()
        _ = await scope.settle()
    }

    // MARK: Recovery

    @Test func pairingAgainClearsTheRefusal() async throws {
        let info = Self.serverInfoJSON
        let scope = scope { _, route in
            switch route {
            case "POST /auth/challenge": Self.challenge
            case "POST /auth/refresh": Self.refreshed
            case "GET /server/info": (200, info)
            default: nil
            }
        }
        defer { scope.end() }
        let connection = makeConnection()
        connection.setDevicePairingForTesting(.rejected)

        // A credential from a new pairing: the refresh it asks for is accepted.
        let configured = await configure(
            connection,
            client: makeTestURLProtocolClient(host: Self.host),
            credentials: credentials(deviceId: "dev_paired_again")
        )

        #expect(configured)
        #expect(await waitForMainActorCondition { connection.devicePairing == .paired })
        connection.tearDownAfterTerminalFailure()
        _ = await scope.settle()
    }

    /// The same device, refused and then accepted (the server's store came back):
    /// the accepted refresh is what clears the state, not a new credential.
    @Test func anAcceptedRefreshForTheSameDeviceClearsTheRefusal() async throws {
        let info = Self.serverInfoJSON
        let refuses = OSAllocatedUnfairLock(initialState: true)
        let scope = scope { _, route in
            switch route {
            case "POST /auth/challenge": refuses.withLock { $0 } ? Self.unknownDevice : Self.challenge
            case "POST /auth/refresh": Self.refreshed
            case "GET /server/info": (200, info)
            default: nil
            }
        }
        defer { scope.end() }
        let connection = makeConnection()
        let client = makeTestURLProtocolClient(host: Self.host)

        #expect(!(await configure(connection, client: client, credentials: credentials())))
        #expect(await waitForMainActorCondition { connection.devicePairing == .rejected })

        refuses.withLock { $0 = false }
        let configured = await configure(connection, client: makeTestURLProtocolClient(host: Self.host), credentials: credentials())

        #expect(configured)
        #expect(await waitForMainActorCondition { connection.devicePairing == .paired })
        connection.tearDownAfterTerminalFailure()
        _ = await scope.settle()
    }

    // MARK: A session no longer attached

    /// The old device's session is refused after a new pairing attached: that
    /// refusal is about a credential no longer in use, so the new pairing holds.
    @Test func aRefusalFromADetachedSessionLeavesTheNewPairingAlone() async throws {
        let info = Self.serverInfoJSON
        let oldInfoCalls = OSAllocatedUnfairLock(initialState: 0)
        let oldChallenges = OSAllocatedUnfairLock(initialState: 0)
        let scope = scope { host, route in
            switch (host, route) {
            case (Self.oldHost, "GET /server/info"):
                // Accepted while attached; its token refused once the device is forgotten.
                return oldInfoCalls.withLock { $0 += 1; return $0 } == 1 ? (200, info) : (401, #"{"error":"Unauthorized"}"#)
            case (Self.oldHost, "POST /auth/challenge"):
                oldChallenges.withLock { $0 += 1 }
                return Self.unknownDevice
            case (Self.host, "POST /auth/challenge"): return Self.challenge
            case (Self.host, "POST /auth/refresh"): return Self.refreshed
            case (Self.host, "GET /server/info"): return (200, info)
            default: return nil
            }
        }
        defer { scope.end() }
        let connection = makeConnection()
        let oldClient = makeTestURLProtocolClient(host: Self.oldHost)
        #expect(await configure(connection, client: oldClient, credentials: credentials(
            deviceId: "dev_old", host: Self.oldHost, accessToken: "at_old", expiresAt: Int64(Self.future)
        )))
        #expect(await configure(connection, client: makeTestURLProtocolClient(host: Self.host), credentials: credentials(deviceId: "dev_new")))
        #expect(await waitForMainActorCondition { connection.devicePairing == .paired })

        _ = try? await oldClient.serverInfo()

        #expect(oldChallenges.withLock { $0 } == 1, "the old session asked and was refused")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            connection.devicePairing == .paired
        }, "the new pairing is not marked unpaired")
        connection.tearDownAfterTerminalFailure()
        _ = await scope.settle()
    }

    /// The new device is refused, then the old device's session refreshes: an
    /// accepted refresh of a credential no longer in use clears nothing.
    @Test func anAcceptedRefreshFromADetachedSessionKeepsTheRefusal() async throws {
        let info = Self.serverInfoJSON
        let oldInfoCalls = OSAllocatedUnfairLock(initialState: 0)
        let oldRefreshes = OSAllocatedUnfairLock(initialState: 0)
        let scope = scope { host, route in
            switch (host, route) {
            case (Self.oldHost, "GET /server/info"):
                // The second ask's token is stale, so the old session refreshes.
                return oldInfoCalls.withLock { $0 += 1; return $0 } == 2 ? (401, #"{"error":"Unauthorized"}"#) : (200, info)
            case (Self.oldHost, "POST /auth/challenge"): return Self.challenge
            case (Self.oldHost, "POST /auth/refresh"):
                oldRefreshes.withLock { $0 += 1 }
                return Self.refreshed
            case (Self.host, "POST /auth/challenge"): return Self.unknownDevice
            default: return nil
            }
        }
        defer { scope.end() }
        let connection = makeConnection()
        let oldClient = makeTestURLProtocolClient(host: Self.oldHost)
        #expect(await configure(connection, client: oldClient, credentials: credentials(
            deviceId: "dev_old", host: Self.oldHost, accessToken: "at_old", expiresAt: Int64(Self.future)
        )))
        #expect(!(await configure(connection, client: makeTestURLProtocolClient(host: Self.host), credentials: credentials(deviceId: "dev_new"))))
        #expect(await waitForMainActorCondition { connection.devicePairing == .rejected })

        _ = try? await oldClient.serverInfo()

        #expect(oldRefreshes.withLock { $0 } == 1, "the old session's refresh was accepted")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            connection.devicePairing == .rejected
        }, "the new device's refusal stands")
        _ = await scope.settle()
    }

    // MARK: Screens

    @Test func thePluginPageShowsTheUnpairedStateAndWatchesAgainOnItsStreamOncePaired() async throws {
        let root = try await makeTestAppRoot(readyServers: [
            TestReadyServer(id: Self.serverId, client: makeTestURLProtocolClient(host: Self.host)),
            TestReadyServer(
                id: "sha256:refused-pairing-other",
                name: "Mac mini",
                host: "mini.example.test",
                client: makeTestURLProtocolClient(host: "mini.example.test")
            ),
        ])
        let connection = try #require(root.coordinator.connection(for: Self.serverId))

        let screen = PluginScreenViewController(entry: "acme.pinned", page: "list", title: "Pinned", root: root, connection: connection)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        #expect(await waitForMainActorCondition { screen.watchId != nil })
        let stream = try #require(screen.stream)

        connection.setDevicePairingForTesting(.rejected)

        #expect(await waitForMainActorCondition {
            screen.updatePropertiesIfNeeded()
            screen.view.layoutIfNeeded()
            return screen.contentUnavailableConfiguration != nil
        })
        #expect(screen.watchId == nil, "a refused device's page stops watching")
        #expect(screen.stream === stream && PluginScreenStream.existing(for: connection) === stream,
                "the shared stream stays, for the screens that hold it")
        let configuration = try #require(screen.contentUnavailableConfiguration as? UIContentUnavailableConfiguration)
        #expect(configuration.text == "Not Paired with Ready")
        #expect(configuration.secondaryText?.hasSuffix("again with a new code from Ready, or switch to another server.") == true)
        #expect(configuration.button.title == "Pair Again")
        #expect(configuration.buttonProperties.primaryAction != nil)
        #expect(configuration.secondaryButton.title == "Switch Server")
        #expect(configuration.secondaryButtonProperties.menu != nil, "Switch Server is the app's server picker")
        // The page draws no loading row: nothing spins while the pairing is gone.
        #expect(screen.dataSource?.snapshot().numberOfSections == 0, "no rows, no loading row")

        connection.setDevicePairingForTesting(.paired)

        #expect(await waitForMainActorCondition {
            screen.updatePropertiesIfNeeded()
            return screen.watchId != nil
        }, "paired again, the page watches again")
        #expect(screen.stream === stream, "on the same stream, which reads its route per attempt")
    }

    /// A cold launch the server refuses commits no route: Pair Again still opens
    /// pairing for the server the screen is about.
    @Test func pairAgainAfterAColdLaunchRefusalOpensPairing() async throws {
        let info = Self.serverInfoJSON
        let scope = scope { _, route in
            switch route {
            case "POST /auth/challenge": Self.unknownDevice
            case "GET /server/info": (200, info)
            default: nil
            }
        }
        defer { scope.end() }
        let server = try #require(PairedServer(from: credentials()))
        let store = ServerStore()
        store.replaceServersForPreview([server])
        let coordinator = ConnectionCoordinator(serverStore: store)
        coordinator._initialLANEndpointForTesting = { _ in nil }
        coordinator._apiClientFactoryForTesting = { _, _ in makeTestURLProtocolClient(host: Self.host) }
        let root = makeTestAppRoot(coordinator: coordinator)
        // The launch path: the saved server's shell first, then its route.
        let connection = coordinator.activatePairedServerShell(server)
        _ = await coordinator.ensureConnectionReady(for: server)
        #expect(await waitForMainActorCondition { connection.devicePairing == .rejected })

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        root.navigation.window = window
        defer { hideTestWindow(window) }
        guard case .unpaired(_, let pairAgain, _) = UnpairedServerState.loadState(connection: connection, root: root) else {
            Issue.record("a refused pairing shows the unpaired state")
            return
        }

        pairAgain.run()

        #expect(await waitForMainActorCondition {
            let presented = window.rootViewController?.presentedViewController
            return presented is OnboardingViewController
                || (presented as? UINavigationController)?.viewControllers.first is OnboardingViewController
        }, "Pair Again opens pairing")
        window.rootViewController?.dismiss(animated: false)
        _ = await scope.settle()
    }

    @Test func theServerRowReadsNotPairedInsteadOfConnecting() async throws {
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient(host: Self.host))
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        let server = try #require(root.coordinator.serverStore.server(for: Self.serverId))
        #expect(HostSwitcherBadgeState.make(for: server, coordinator: root.coordinator) != .unpaired)

        connection.setDevicePairingForTesting(.rejected)

        #expect(HostSwitcherBadgeState.make(for: server, coordinator: root.coordinator) == .unpaired)
        #expect(ServerBadgeConnectionState.unpaired.title == "Not Paired")
        #expect(ServerBadgeConnectionState.unpaired.systemImage == "key.slash")
    }

    /// An iPad pane leaf on the unpaired server offers Pair Again, not Retry.
    @Test func aPaneLeafOnTheUnpairedServerOffersPairAgain() async throws {
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient(host: Self.host))
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setDevicePairingForTesting(.rejected)
        #expect(PaneEntries.connectionStatus(serverId: Self.serverId, coordinator: root.coordinator) == .unreachable(.pairAgain))

        let entry = PaneStackEntry(serverId: Self.serverId, route: .sessions(workspace: "ws-unknown"))
        let screen = PaneLeafStateViewController(entry: entry, root: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        screen.updatePropertiesIfNeeded()

        #expect(screen.shownState == .unreachable(.pairAgain))
        #expect(screen.view.accessibilityIdentifier == "pane.state.unpaired")
        let configuration = try #require(screen.stateConfigurationForTesting)
        #expect(configuration.text == "Not Paired with Ready")
        #expect(configuration.button.title == "Pair Again")
        #expect(configuration.secondaryButton.title == "Close Pane")
    }

    /// A revoked client held by a background uploader (telemetry or client logs)
    /// must not keep polling `/auth/challenge` after the first `unknown_device`.
    @Test func aRefusedClientDoesNotKeepPollingChallengeAcrossRepeatedCalls() async throws {
        let challenges = OSAllocatedUnfairLock(initialState: 0)
        let scope = scope { _, route in
            switch route {
            case "POST /auth/challenge":
                challenges.withLock { $0 += 1 }
                return Self.unknownDevice
            default:
                return nil
            }
        }
        defer { scope.end() }
        let connection = makeConnection()
        let client = makeTestURLProtocolClient(host: Self.host)
        let configured = await configure(connection, client: client, credentials: credentials())
        #expect(!configured)
        #expect(await waitForMainActorCondition { connection.devicePairing == .rejected })

        for _ in 0..<3 {
            do {
                _ = try await client.serverInfo()
                Issue.record("expected pairingRefused")
            } catch let error as DeviceAuthError {
                #expect(error == .pairingRefused(code: "unknown_device"))
            }
        }

        #expect(challenges.withLock { $0 } == 1, "subsequent calls on the refused client fail closed without hitting /auth/challenge")
        _ = await scope.settle()
    }

    // MARK: Upload-client ownership

    @Test func activeServerTeardownRouteRebuildAndRepairDriveUploadClient() async throws {
        let info = Self.serverInfoJSON
        let otherHost = "mini.example.test"
        let scope = scope { host, route in
            switch (host, route) {
            case (Self.host, "GET /server/info"), (otherHost, "GET /server/info"):
                return (200, info)
            default:
                return nil
            }
        }
        defer { scope.end() }

        let serverA = try #require(PairedServer(from: ServerCredentials(
            host: Self.host,
            port: 7749,
            token: "sk_a",
            name: "Studio",
            scheme: .https,
            serverFingerprint: "sha256:upload-owner-a"
        )))
        let serverB = try #require(PairedServer(from: ServerCredentials(
            host: otherHost,
            port: 7749,
            token: "sk_b",
            name: "Mini",
            scheme: .https,
            serverFingerprint: "sha256:upload-owner-b"
        )))

        let store = ServerStore()
        store.replaceServersForPreview([serverA, serverB])
        var recordedClients: [APIClient?] = []
        let coordinator = ConnectionCoordinator(
            serverStore: store,
            setUploadClient: { recordedClients.append($0) }
        )
        coordinator._initialLANEndpointForTesting = { _ in nil }
        coordinator._apiClientFactoryForTesting = { env, _ in
            makeTestURLProtocolClient(host: env.baseURL.host ?? Self.host)
        }

        // 1. Activate server A shell (nil) and bootstrap its route (installs client1).
        let connA = coordinator.activatePairedServerShell(serverA)
        #expect(recordedClients.count == 1)
        #expect(recordedClients.last.flatMap { $0 } == nil)

        _ = await coordinator.ensureConnectionReady(for: serverA)
        let client1 = try #require(connA.apiClient)
        #expect(recordedClients.last.flatMap { $0 } === client1)

        // 2. Inactive server B connecting and tearing down must not touch A's upload client.
        let countBeforeB = recordedClients.count
        let connB = await coordinator.ensureConnectionReady(for: serverB)
        #expect(connB.apiClient != nil)
        connB.tearDownAfterTerminalFailure()
        #expect(recordedClients.count == countBeforeB)

        // 3. Route-rebuild teardown detaches (nil); new route reinstalls (client2).
        _ = connA.tearDownForRouteRebuild()
        #expect(recordedClients.last.flatMap { $0 } == nil)
        _ = await coordinator.ensureConnectionReady(for: serverA, forceReconfigure: true)
        let client2 = try #require(connA.apiClient)
        #expect(client2 !== client1)
        #expect(recordedClients.last.flatMap { $0 } === client2)

        // 4. Terminal failure detaches (nil); re-pair / reconfigure reinstalls (client3).
        connA.tearDownAfterTerminalFailure()
        #expect(recordedClients.last.flatMap { $0 } == nil)
        _ = await coordinator.ensureConnectionReady(for: serverA, forceReconfigure: true)
        let client3 = try #require(connA.apiClient)
        #expect(client3 !== client2)
        #expect(recordedClients.last.flatMap { $0 } === client3)

        connA.tearDownAfterTerminalFailure()
        _ = await scope.settle()
    }

    @Test func removingLastActiveServerDetachesUploadClient() async throws {
        let info = Self.serverInfoJSON
        let scope = scope { _, route in
            route == "GET /server/info" ? (200, info) : nil
        }
        defer { scope.end() }

        let server = try #require(PairedServer(from: ServerCredentials(
            host: Self.host,
            port: 7749,
            token: "sk_last",
            name: "OnlyServer",
            scheme: .https,
            serverFingerprint: "sha256:upload-owner-last"
        )))
        let store = ServerStore(
            loadServers: { .init(records: [server], unreadableIds: []) },
            saveServer: { _, _ in }
        )
        store.load()
        let indexKey = SharedConstants.pairedServerIdsKey
        let sharedIndex = SharedConstants.sharedDefaults.stringArray(forKey: indexKey)
        let standardIndex = UserDefaults.standard.stringArray(forKey: indexKey)
        defer {
            if let sharedIndex {
                SharedConstants.sharedDefaults.set(sharedIndex, forKey: indexKey)
            } else {
                SharedConstants.sharedDefaults.removeObject(forKey: indexKey)
            }
            if let standardIndex {
                UserDefaults.standard.set(standardIndex, forKey: indexKey)
            } else {
                UserDefaults.standard.removeObject(forKey: indexKey)
            }
        }
        var recordedClients: [APIClient?] = []
        let coordinator = ConnectionCoordinator(
            serverStore: store,
            setUploadClient: { recordedClients.append($0) }
        )
        coordinator._initialLANEndpointForTesting = { _ in nil }
        coordinator._apiClientFactoryForTesting = { _, _ in
            makeTestURLProtocolClient(host: Self.host)
        }

        let conn = coordinator.activatePairedServerShell(server)
        _ = await coordinator.ensureConnectionReady(for: server)
        let installed = try #require(conn.apiClient)
        #expect(recordedClients.last.flatMap { $0 } === installed)

        await coordinator.removeServer(id: server.id)
        #expect(coordinator.activeServerId == nil)
        #expect(recordedClients.last.flatMap { $0 } == nil)
        _ = await scope.settle()
    }
}
