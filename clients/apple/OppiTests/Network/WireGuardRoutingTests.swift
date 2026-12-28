import Foundation
import Network
import Testing
import UIKit
@testable import Oppi

/// Servers bound to a WireGuard profile: their every connection goes through
/// that profile's tunnel or nowhere, the tunnel runs while a bound server needs
/// it, and nothing about an unbound server changes. The bridge is a fake that
/// hands out loopback proxies on made-up ports; no tunnel runs.
@Suite("WireGuard routing", .serialized)
@MainActor
struct WireGuardRoutingTests {
    // MARK: - Routes

    @Test func aBoundServerGetsItsTunnelsProxyForEveryHostWithoutFailover() async throws {
        let bridge = FakeWireGuardBridge()
        let profile = try makeProfile(allowedIPs: "10.0.0.0/8")
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        let server = makeServer(host: uniqueHost(), profileId: profile.id)
        coordinator.serverStore.addOrUpdate(server)
        defer { cleanUp(coordinator, servers: [server]) }

        let connection = await coordinator.ensureConnectionReady(for: server)
        defer { connection.disconnectAppEventStream() }

        let route = try #require(connection.apiClient?.tunnelRoute)
        #expect(route.provider == .wireGuard(profileId: profile.id))
        #expect(route.proxy == bridge.proxies.first)
        #expect(route.proxy != nil)
        #expect(route.matchDomains.isEmpty)
        #expect(!route.allowFailover)
        let socks = try #require(TunnelRoute.socksConfiguration(route))
        #expect(socks.matchDomains.isEmpty, "every destination of the session")
        #expect(!socks.allowFailover)
        #expect(connection.wsClient?.tunnelRoute == route)
        #expect(route.generation > 0)
        #expect(route.telemetryGeneration == 0, "uploads never tell a WireGuard route from a direct one")
    }

    /// `PairedServer.host` keeps an IPv6 literal bracketed; `URL.host` does not.
    /// Every client and stream of the server still finds its binding.
    @Test func aBoundIPv6ServerGoesThroughItsTunnelOnEveryClientAndTakesNoLAN() async throws {
        let bridge = FakeWireGuardBridge()
        let profile = try makeProfile(allowedIPs: "fd00::/8")
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        let suffix = String(UInt16.random(in: 1...UInt16.max), radix: 16)
        let server = makeServer(host: "[FD00:0:0::66:\(suffix)]", profileId: profile.id)
        coordinator.serverStore.addOrUpdate(server)
        defer { cleanUp(coordinator, servers: [server]) }

        let connection = await coordinator.ensureConnectionReady(for: server)
        defer { connection.disconnectAppEventStream() }

        let route = try #require(connection.apiClient?.tunnelRoute)
        #expect(route.provider == .wireGuard(profileId: profile.id))
        #expect(route.proxy == bridge.proxies.first)
        #expect(route.proxy != nil)
        #expect(connection.wsClient?.tunnelRoute == route)
        let liveVoice = try #require(connection.makeLiveVoiceWebSocketClient(sessionId: "s1", routeScope: .workspace("w1")))
        #expect(liveVoice.tunnelRoute == route)
        #expect(TunnelRoute.wireGuardProfileId(forHost: "fd00::66:\(suffix)") == profile.id)
        #expect(TunnelRoute.wireGuardProfileId(forHost: "fd00:0000:0000:0000:0000:0000:0066:\(suffix)") == profile.id)

        let endpoint = LANDiscoveredEndpoint(
            host: "192.168.1.9",
            port: 7749,
            serverFingerprintPrefix: String(server.id.dropFirst("sha256:".count)),
            tlsCertFingerprintPrefix: nil
        )
        #expect(LANEndpointSelection.select(credentials: server.credentials, discoveredEndpoint: endpoint)?.transportPath == .paired)
    }

    /// A Siri or Shortcuts launch in the background reads servers before the
    /// app's binding table loads; the intent's client takes the route from the
    /// server's own record and is blocked while the app runs no tunnel.
    @Test func anIntentClientForABoundServerIsBlockedWithoutTheAppsBindings() async throws {
        let server = makeServer(host: uniqueHost(), profileId: "not-running-\(UUID().uuidString)")
        #expect(TunnelRoute.wireGuardProfileId(forHost: server.host) == nil, "no ServerStore loaded the binding")
        let lanReads = LANReadCounter()

        var built: TunnelRoute.Snapshot?
        do {
            _ = try await ServerTransportAPIClient.withClient(
                for: server,
                pairedServers: [server],
                lanEndpointProvider: { _ in
                    await lanReads.note()
                    return nil
                },
                httpAvailabilityProbe: { client in throw CapturedRoute(route: client.tunnelRoute) },
                operation: { _ in }
            )
        } catch let captured as CapturedRoute {
            built = captured.route
        }

        let route = try #require(built)
        let profileId = try #require(server.wireGuardProfileId)
        #expect(route.provider == .wireGuard(profileId: profileId))
        #expect(route.isBlocked)
        #expect(await lanReads.count == 0, "a bound server takes no LAN candidate")
    }

    /// On a cold background launch, an unbound server that shares a host with
    /// a bound record still takes that profile's WireGuard route and skips LAN.
    @Test func anIntentClientForAnUnboundServerOnABoundHostIsBlockedWithoutTheAppsBindings() async throws {
        let host = uniqueHost()
        let profileId = "not-running-\(UUID().uuidString)"
        let unbound = makeServer(host: host, profileId: nil)
        let bound = makeServer(host: host, profileId: profileId)
        #expect(TunnelRoute.wireGuardProfileId(forHost: host) == nil, "no ServerStore loaded the binding")
        let lanReads = LANReadCounter()

        var built: TunnelRoute.Snapshot?
        do {
            _ = try await ServerTransportAPIClient.withClient(
                for: unbound,
                pairedServers: [unbound, bound],
                lanEndpointProvider: { _ in
                    await lanReads.note()
                    return nil
                },
                httpAvailabilityProbe: { client in throw CapturedRoute(route: client.tunnelRoute) },
                operation: { _ in }
            )
        } catch let captured as CapturedRoute {
            built = captured.route
        }

        let route = try #require(built)
        #expect(route.provider == .wireGuard(profileId: profileId))
        #expect(route.isBlocked)
        #expect(await lanReads.count == 0, "a server on a bound host takes no LAN candidate")
    }

    /// A blocked client never hands a file upload to the out-of-process
    /// background session, which has no proxy and would connect directly.
    @Test func aBlockedClientKeepsFileUploadsInTheApp() throws {
        let environment = OppiClientEnvironment(
            baseURL: try #require(URL(string: "https://\(uniqueHost()):7749")),
            bearerToken: "sk_test",
            pinnedCertificateFingerprint: nil
        )
        let blocked = APIClient(environment: environment, tunnelRoute: .wireGuard(profileId: "never-started-\(UUID().uuidString)"))
        #expect(blocked.tunnelRoute.isBlocked)
        #expect(!blocked.fileUploadsContinueInBackground)
        #expect(APIClient(environment: environment, tunnelRoute: .direct).fileUploadsContinueInBackground)
    }

    @Test func anUnboundServerKeepsTheDirectRouteAndStartsNoTunnel() async throws {
        let bridge = FakeWireGuardBridge()
        // The address is inside the profile, but the server is not bound to it.
        let profile = try makeProfile(allowedIPs: "10.0.0.0/8")
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        let server = makeServer(host: uniqueHost(), profileId: nil)
        coordinator.serverStore.addOrUpdate(server)
        defer { cleanUp(coordinator, servers: [server]) }

        let connection = await coordinator.ensureConnectionReady(for: server)
        defer { connection.disconnectAppEventStream() }

        #expect(connection.apiClient?.tunnelRoute == .direct)
        #expect(bridge.events.isEmpty)
    }

    @Test func aMissingProfileFailsClosedWithoutADirectAttempt() async throws {
        let bridge = FakeWireGuardBridge()
        let coordinator = makeCoordinator(profiles: [], bridge: bridge)
        let server = makeServer(host: uniqueHost(), profileId: "deleted-\(UUID().uuidString)")
        coordinator.serverStore.addOrUpdate(server)
        defer { cleanUp(coordinator, servers: [server]) }
        let connection = coordinator.activatePairedServerShell(server)
        var builds = 0
        var bootstraps = 0
        coordinator._apiClientFactoryForTesting = { environment, observer in
            builds += 1
            return APIClient(environment: environment, availabilityObserver: observer)
        }
        coordinator._serverInfoBootstrapForTesting = { _, _ in
            bootstraps += 1
            return serverInfo()
        }

        let prepared = await coordinator.ensureConnectionReady(for: server)

        #expect(prepared.apiClient == nil)
        #expect(connection.apiClient == nil)
        #expect(builds == 0, "no client, so no request, is built for the server")
        #expect(bootstraps == 0)
        #expect(bridge.events.isEmpty)
        #expect(connection.availability == .wireGuardUnavailable(.profileMissing))
        #expect(connection.availability.unavailableTitle.contains("WireGuard configuration is missing"))
        #expect(TunnelRoute.Snapshot.forHost(server.host).isBlocked, "any other session to the host is blocked too")
    }

    @Test func unreadableProfilesFailClosed() async throws {
        let bridge = FakeWireGuardBridge()
        let locked = WireGuardProfileStorage(
            loadIds: { ["home"] },
            saveIds: { _ in },
            read: { _ in throw KeychainError.saveFailed(errSecInteractionNotAllowed) },
            save: { _ in },
            delete: { _ in },
            deleteAll: { _ in }
        )
        let coordinator = makeCoordinator(store: WireGuardProfileStore(storage: locked), bridge: bridge)
        let server = makeServer(host: uniqueHost(), profileId: "home")
        coordinator.serverStore.addOrUpdate(server)
        defer { cleanUp(coordinator, servers: [server]) }
        let connection = coordinator.activatePairedServerShell(server)

        _ = await coordinator.ensureConnectionReady(for: server)

        #expect(connection.apiClient == nil)
        #expect(connection.availability == .wireGuardUnavailable(.profilesUnavailable))
        #expect(bridge.events.isEmpty)
    }

    /// A blocked route's sessions fail at once on the device. The address is
    /// unroutable TEST-NET-1, so a direct attempt would wait out its timeout
    /// instead; and the same session shape with a live hop does reach that hop,
    /// so the route's proxy entry is what the session follows. (Loopback
    /// destinations bypass proxies, so a listener cannot be the target.)
    @Test func aBlockedRouteFailsAtOnceInsteadOfGoingDirect() async throws {
        let url = try #require(URL(string: "https://192.0.2.1/"))
        let route = TunnelRoute.Snapshot.wireGuard(profileId: "never-started-\(UUID().uuidString)")
        #expect(route.isBlocked)
        let blocked = URLSessionConfiguration.ephemeral
        blocked.timeoutIntervalForRequest = 10
        TunnelRoute.apply(to: blocked, route: route)
        let started = ContinuousClock.now
        var failure: URLError?
        do { _ = try await URLSession(configuration: blocked).data(from: url) } catch { failure = error as? URLError }
        #expect(failure?.code == .cannotConnectToHost)
        #expect(ContinuousClock.now - started < .seconds(3))

        let listener = try LoopbackListener()
        defer { listener.stop() }
        let port = try await listener.start()
        let live = URLSessionConfiguration.ephemeral
        live.timeoutIntervalForRequest = 3
        TunnelRoute.applyToEveryHost(live, proxy: TunnelSOCKSProxy(host: "127.0.0.1", port: port, username: "tsnet", credential: "fixture"))
        _ = try? await URLSession(configuration: live).data(from: url)
        #expect(listener.accepted >= 1)
    }

    @Test func aBoundServerTakesNoLANCandidate() throws {
        let host = uniqueHost()
        let credentials = ServerCredentials(
            host: host,
            port: 7749,
            token: "sk_test",
            name: "Bound",
            scheme: .https,
            serverFingerprint: "sha256:wg-lan-rule",
            tlsCertFingerprint: "sha256:pinned"
        )
        let endpoint = LANDiscoveredEndpoint(
            host: "192.168.1.9",
            port: 7749,
            serverFingerprintPrefix: "wg-lan-rule",
            tlsCertFingerprintPrefix: nil
        )
        #expect(LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: endpoint)?.transportPath == .lan)

        TunnelRoute.updateWireGuardBindings(removed: [:], added: [host: "profile"])
        defer { TunnelRoute.updateWireGuardBindings(removed: [host: "profile"], added: [:]) }
        #expect(LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: endpoint)?.transportPath == .paired)
    }

    // MARK: - Rebuilds

    @Test func aWireGuardRouteChangeRebuildsOnlyItsBoundServers() async throws {
        let bridge = FakeWireGuardBridge()
        let first = try makeProfile(allowedIPs: "10.0.0.0/8")
        let second = try makeProfile(allowedIPs: "10.0.0.0/8")
        let coordinator = makeCoordinator(profiles: [first, second], bridge: bridge)
        let onFirst = makeServer(host: uniqueHost(), profileId: first.id)
        let onSecond = makeServer(host: uniqueHost(), profileId: second.id)
        let unbound = makeServer(host: uniqueHost(), profileId: nil)
        let servers = [onFirst, onSecond, unbound]
        for server in servers { coordinator.serverStore.addOrUpdate(server) }
        defer { cleanUp(coordinator, servers: servers) }
        var builtHosts: [String] = []
        coordinator._apiClientFactoryForTesting = { environment, observer in
            builtHosts.append(environment.baseURL.host() ?? "")
            return APIClient(environment: environment, availabilityObserver: observer)
        }
        var connections: [ServerConnection] = []
        for server in servers { connections.append(await coordinator.ensureConnectionReady(for: server)) }
        defer { for connection in connections { connection.disconnectAppEventStream() } }
        let oldRoute = try #require(connections[0].apiClient?.tunnelRoute)
        let sockets = connections.map(\.wsClient)
        builtHosts = []

        // The first profile's tunnel goes away and its route changes.
        coordinator.wireGuardTunnels.retain(profileIds: [second.id])
        await coordinator.handleWireGuardRouteChange(profileId: first.id)

        #expect(builtHosts == [onFirst.host])
        let newRoute = try #require(connections[0].apiClient?.tunnelRoute)
        #expect(newRoute.provider == .wireGuard(profileId: first.id))
        #expect(newRoute.proxy != nil && newRoute.proxy != oldRoute.proxy)
        #expect(connections[1].wsClient === sockets[1])
        #expect(connections[2].wsClient === sockets[2])
    }

    @Test func aTailnetRouteChangeLeavesWireGuardBoundServersAlone() async throws {
        let bridge = FakeWireGuardBridge()
        let profile = try makeProfile(allowedIPs: "10.0.0.0/8")
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        // A Tailscale name, bound to WireGuard: the binding wins.
        let server = makeServer(host: "wg-\(UUID().uuidString.prefix(8).lowercased()).tail1234.ts.net", profileId: profile.id)
        coordinator.serverStore.addOrUpdate(server)
        defer { cleanUp(coordinator, servers: [server]) }
        let original = (proxy: TunnelRoute.proxy(for: .tailnet), generation: TunnelRoute.generation(for: .tailnet))
        defer { TunnelRoute.publish(original.proxy, generation: original.generation, for: .tailnet) }
        TunnelRoute.publish(TunnelSOCKSProxy.tailnet(host: "127.0.0.1", port: 1080, credential: "fixture"), generation: 61, for: .tailnet)
        var builds = 0
        coordinator._apiClientFactoryForTesting = { environment, observer in
            builds += 1
            return APIClient(environment: environment, availabilityObserver: observer)
        }
        let connection = await coordinator.ensureConnectionReady(for: server)
        defer { connection.disconnectAppEventStream() }
        #expect(!TunnelRoute.routes(host: server.host))
        #expect(connection.apiClient?.tunnelRoute.provider == .wireGuard(profileId: profile.id))
        let socket = connection.wsClient
        let priorBuilds = builds

        TunnelRoute.publish(TunnelSOCKSProxy.tailnet(host: "127.0.0.1", port: 1081, credential: "fixture"), generation: 62, for: .tailnet)
        await coordinator.handleTailnetRouteChange()

        #expect(builds == priorBuilds)
        #expect(connection.wsClient === socket)
    }

    @Test func bindingAndUnbindingReconnectTheServerOnItsNewRoute() async throws {
        let bridge = FakeWireGuardBridge()
        let profile = try makeProfile(allowedIPs: "10.0.0.0/8")
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        // Unbound, the route is direct and nothing answers the made-up 10.x host: each list read
        // would sit out the API's 15 s timeout, three in a row. The client keeps the route it is built
        // for (`tunnelRoute` follows the host); only its network is replaced, and every read fails at
        // once, as the bound phase's refused loopback proxy does.
        let network = TestURLProtocol.routeScope { _ in throw URLError(.notConnectedToInternet) }
        defer { network.end() }
        let stubbedSession = URLSessionConfiguration.ephemeral
        TestURLProtocol.install(in: stubbedSession)
        coordinator._apiClientFactoryForTesting = { environment, observer in
            APIClient(environment: environment, configuration: stubbedSession, availabilityObserver: observer)
        }
        let server = makeServer(host: uniqueHost(), profileId: nil)
        coordinator.serverStore.addOrUpdate(server)
        defer { cleanUp(coordinator, servers: [server]) }
        let connection = await coordinator.ensureConnectionReady(for: server)
        defer { connection.disconnectAppEventStream() }
        #expect(connection.apiClient?.tunnelRoute == .direct)

        try coordinator.serverStore.setWireGuardProfile(id: server.id, to: profile.id)
        await coordinator._wireGuardChangeHandlingForTesting?.value
        let bound = try #require(connection.apiClient?.tunnelRoute)
        #expect(bound.provider == .wireGuard(profileId: profile.id))
        #expect(bound.proxy == bridge.proxies.first)

        try coordinator.serverStore.setWireGuardProfile(id: server.id, to: nil)
        await coordinator._wireGuardChangeHandlingForTesting?.value
        await coordinator.wireGuardTunnels.settle()
        #expect(connection.apiClient?.tunnelRoute == .direct)
        #expect(coordinator.wireGuardTunnels.activeProfileIds.isEmpty, "nobody uses the tunnel, so it stopped")
        #expect(bridge.events.last == "stop:\(bridge.proxies[0].port)")
        #expect(TunnelRoute.proxy(for: .wireGuard(profileId: profile.id)) == nil)
    }

    /// Routes are by host: binding one server moves an unbound server at the
    /// same host onto the tunnel too, so its direct connection is rebuilt.
    @Test func bindingAServerRebuildsAnUnboundServerAtTheSameHost() async throws {
        let bridge = FakeWireGuardBridge()
        let profile = try makeProfile(allowedIPs: "10.0.0.0/8")
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        let host = uniqueHost()
        let unbound = makeServer(host: host, profileId: nil)
        let rebound = makeServer(host: host, profileId: nil)
        for server in [unbound, rebound] { coordinator.serverStore.addOrUpdate(server) }
        defer { cleanUp(coordinator, servers: [unbound, rebound]) }
        let neighbour = await coordinator.ensureConnectionReady(for: unbound)
        let target = await coordinator.ensureConnectionReady(for: rebound)
        defer {
            neighbour.disconnectAppEventStream()
            target.disconnectAppEventStream()
        }
        #expect(neighbour.apiClient?.tunnelRoute == .direct)
        let directSocket = neighbour.wsClient

        try coordinator.serverStore.setWireGuardProfile(id: rebound.id, to: profile.id)
        await coordinator._wireGuardChangeHandlingForTesting?.value

        #expect(target.apiClient?.tunnelRoute.provider == .wireGuard(profileId: profile.id))
        #expect(neighbour.apiClient?.tunnelRoute.provider == .wireGuard(profileId: profile.id))
        #expect(neighbour.apiClient?.tunnelRoute.proxy == bridge.proxies.first)
        #expect(neighbour.wsClient !== directSocket)
    }

    // MARK: - Lifecycle

    @Test func suspensionStopsTunnelsAndTheNextForegroundStartsThemAgain() async throws {
        let bridge = FakeWireGuardBridge()
        let profile = try makeProfile(allowedIPs: "10.0.0.0/8")
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        let server = makeServer(host: uniqueHost(), profileId: profile.id)
        coordinator.serverStore.addOrUpdate(server)
        defer { cleanUp(coordinator, servers: [server]) }
        let connection = await coordinator.ensureConnectionReady(for: server)
        defer { connection.disconnectAppEventStream() }

        coordinator.prepareAllForBackground()
        await coordinator.wireGuardTunnels.settle()
        #expect(bridge.events == ["begin", "started:\(bridge.proxies[0].port)", "stop:\(bridge.proxies[0].port)"])
        #expect(TunnelRoute.proxy(for: .wireGuard(profileId: profile.id)) == nil)
        #expect(connection.route.needsTunnelRouteRebuild)

        coordinator.sceneDidBecomeActive()
        await coordinator._wireGuardChangeHandlingForTesting?.value
        #expect(bridge.proxies.count == 2)
        #expect(connection.apiClient?.tunnelRoute.proxy == bridge.proxies[1])
        #expect(!connection.route.needsTunnelRouteRebuild)
    }

    /// A start that is still running when its tunnel is stopped finishes and is
    /// stopped before the next start of the same profile begins: two tunnels
    /// with one key never run at once.
    @Test func startsAndStopsOfOneProfileNeverOverlap() async throws {
        let gate = WireGuardStartGate()
        let bridge = FakeWireGuardBridge(gate: gate)
        let profile = try makeProfile(allowedIPs: "10.0.0.0/8")
        let controller = WireGuardTunnelController(
            profiles: WireGuardProfileStore(storage: .memory([profile])),
            bridge: bridge.bridge
        )
        defer { TunnelRoute.publish(nil, for: .wireGuard(profileId: profile.id)) }

        let first = Task { try await controller.prepare(profileId: profile.id) }
        await gate.waitUntilHeld()
        controller.stopAll()
        await #expect(throws: WireGuardRouteError.stopped) { try await first.value }
        let second = Task { try await controller.prepare(profileId: profile.id) }
        // Give the second start every chance to run early.
        for _ in 0..<5 { await Task.yield() }
        #expect(bridge.events == ["begin"], "the second start waits for the first and its stop")
        await gate.release()
        try await second.value
        await controller.settle()

        let ports = bridge.proxies.map(\.port)
        #expect(bridge.events == ["begin", "started:\(ports[0])", "stop:\(ports[0])", "begin", "started:\(ports[1])"])
        #expect(bridge.maxRunning == 1)
        #expect(TunnelRoute.proxy(for: .wireGuard(profileId: profile.id)) == bridge.proxies[1])
    }

    /// A tunnel still marked running after a background wake may have lost its
    /// loopback listener; the next preparation restarts it instead of handing
    /// out a dead proxy.
    @Test func aRunningTunnelWhoseProxyStoppedListeningIsRestartedOnce() async throws {
        let bridge = FakeWireGuardBridge()
        let profile = try makeProfile(allowedIPs: "10.0.0.0/8")
        let controller = WireGuardTunnelController(
            profiles: WireGuardProfileStore(storage: .memory([profile])),
            bridge: bridge.bridge
        )
        defer {
            controller.stopAll()
            TunnelRoute.publish(nil, for: .wireGuard(profileId: profile.id))
        }
        try await controller.prepare(profileId: profile.id)
        try await controller.prepare(profileId: profile.id)
        #expect(bridge.proxies.count == 1, "a listening tunnel is reused")

        bridge.markDead(bridge.proxies[0].port)
        try await controller.prepare(profileId: profile.id)
        await controller.settle()

        let ports = bridge.proxies.map(\.port)
        #expect(bridge.events == ["begin", "started:\(ports[0])", "stop:\(ports[0])", "begin", "started:\(ports[1])"])
        #expect(bridge.maxRunning == 1)
        #expect(TunnelRoute.proxy(for: .wireGuard(profileId: profile.id)) == bridge.proxies[1])
    }

    /// If suspension (`stopAll`) removes the tunnel while `prepare` is paused
    /// on its liveness check, `prepare` throws `.stopped` instead of starting a
    /// new tunnel in the background.
    @Test func aTunnelStoppedDuringItsLivenessCheckFailsInsteadOfRestarting() async throws {
        let livenessGate = WireGuardStartGate()
        let bridge = FakeWireGuardBridge(livenessGate: livenessGate)
        let profile = try makeProfile(allowedIPs: "10.0.0.0/8")
        let controller = WireGuardTunnelController(
            profiles: WireGuardProfileStore(storage: .memory([profile])),
            bridge: bridge.bridge
        )
        defer {
            controller.stopAll()
            TunnelRoute.publish(nil, for: .wireGuard(profileId: profile.id))
        }
        try await controller.prepare(profileId: profile.id)
        let firstPort = try #require(bridge.proxies.first?.port)

        let check = Task { try await controller.prepare(profileId: profile.id) }
        await livenessGate.waitUntilHeld()
        controller.stopAll()
        await livenessGate.release()

        await #expect(throws: WireGuardRouteError.stopped) { try await check.value }
        await controller.settle()
        #expect(bridge.proxies.count == 1, "stopAll during liveness check must not start another tunnel")
        #expect(bridge.events == ["begin", "started:\(firstPort)", "stop:\(firstPort)"])
        #expect(controller.activeProfileIds.isEmpty)
        #expect(TunnelRoute.proxy(for: .wireGuard(profileId: profile.id)) == nil)
    }

    /// Even when the liveness probe returns false, if `retain` already removed
    /// the tunnel (server unbound) while the probe ran, `prepare` throws
    /// `.stopped` instead of starting a tunnel nobody uses.
    @Test func aDeadTunnelRemovedByRetainDuringItsLivenessCheckFailsInsteadOfRestarting() async throws {
        let livenessGate = WireGuardStartGate()
        let bridge = FakeWireGuardBridge(livenessGate: livenessGate)
        let profile = try makeProfile(allowedIPs: "10.0.0.0/8")
        let controller = WireGuardTunnelController(
            profiles: WireGuardProfileStore(storage: .memory([profile])),
            bridge: bridge.bridge
        )
        defer {
            controller.stopAll()
            TunnelRoute.publish(nil, for: .wireGuard(profileId: profile.id))
        }
        try await controller.prepare(profileId: profile.id)
        let firstPort = try #require(bridge.proxies.first?.port)
        bridge.markDead(firstPort)

        let check = Task { try await controller.prepare(profileId: profile.id) }
        await livenessGate.waitUntilHeld()
        controller.retain(profileIds: [])
        await livenessGate.release()

        await #expect(throws: WireGuardRouteError.stopped) { try await check.value }
        await controller.settle()
        #expect(bridge.proxies.count == 1, "retain during a failing liveness check must not start another tunnel")
        #expect(bridge.events == ["begin", "started:\(firstPort)", "stop:\(firstPort)"])
        #expect(controller.activeProfileIds.isEmpty)
        #expect(TunnelRoute.proxy(for: .wireGuard(profileId: profile.id)) == nil)
    }

    /// `WireGuardBridge.isListening` reports a live loopback listener and
    /// rejects a closed port. Its poll timeout has no deterministic loopback
    /// trigger (a full backlog still admits a probe while fillers are
    /// half-open), so it is not tested here.
    @Test func bridgeLivenessCheckDetectsLiveAndClosedListeners() async throws {
        let listener = try LoopbackListener()
        defer { listener.stop() }
        let livePort = try await listener.start()
        let live = WireGuardTunnel(
            handle: 1,
            proxy: TunnelSOCKSProxy(host: "127.0.0.1", port: livePort, username: "tsnet", credential: "fixture")
        )
        #expect(WireGuardBridge.isListening(live))

        // Bind and immediately close an ephemeral loopback socket for a guaranteed refused port.
        let closedPort = try unusedLoopbackPort()
        let closed = WireGuardTunnel(
            handle: 2,
            proxy: TunnelSOCKSProxy(host: "127.0.0.1", port: closedPort, username: "tsnet", credential: "fixture")
        )
        #expect(!WireGuardBridge.isListening(closed))
    }

    @Test func aStartThatOutlivesItsDeadlineFailsThePreparation() async throws {
        let gate = WireGuardStartGate()
        let bridge = FakeWireGuardBridge(gate: gate)
        let profile = try makeProfile(allowedIPs: "10.0.0.0/8")
        let controller = WireGuardTunnelController(
            profiles: WireGuardProfileStore(storage: .memory([profile])),
            bridge: bridge.bridge,
            startDeadline: .milliseconds(50)
        )
        defer { TunnelRoute.publish(nil, for: .wireGuard(profileId: profile.id)) }

        await #expect(throws: WireGuardRouteError.timedOut) { try await controller.prepare(profileId: profile.id) }
        controller.stopAll()
        await gate.release()
        await controller.settle()
        #expect(bridge.maxRunning == 1)
        #expect(bridge.events.last == "stop:\(bridge.proxies[0].port)", "the late tunnel is stopped, never published")
        #expect(TunnelRoute.proxy(for: .wireGuard(profileId: profile.id)) == nil)
    }

    // MARK: - Pairing

    @Test func pairingPicksTheProfileWithTheLongestMatchingPrefix() throws {
        let wide = try makeProfile(id: "wide", allowedIPs: "10.66.0.0/16")
        let narrow = try makeProfile(id: "narrow", allowedIPs: "10.66.0.0/24, 192.168.0.0/16")
        let other = try makeProfile(id: "other", allowedIPs: "172.16.0.0/12")
        let profiles = [wide, narrow, other]
        let match = WireGuardTunnelController.pairingMatch
        #expect(match("10.66.0.1", profiles) == .profile("narrow"))
        #expect(match("10.66.9.1", profiles) == .profile("wide"))
        #expect(match("172.20.1.1", profiles) == .profile("other"))
        #expect(match("8.8.8.8", profiles) == .none)
        #expect(match("studio.example.com", profiles) == .none, "a host name never binds")
        #expect(match("10.66.0.1/8", profiles) == .none)
    }

    @Test func aTieBetweenProfilesBindsNone() throws {
        let home = try makeProfile(id: "home", allowedIPs: "10.66.0.0/24")
        let office = try makeProfile(id: "office", allowedIPs: "10.66.0.0/24")
        #expect(WireGuardTunnelController.pairingMatch(forHost: "10.66.0.1", among: [home, office]) == .ambiguous)
        #expect(WireGuardTunnelController.pairingMatch(forHost: "[fd00::1]", among: [home]) == .none)
    }

    /// A full-tunnel profile's default routes hold every address of that
    /// address family; they never auto-bind on their own and instead report
    /// `.fullTunnel` so pairing can ask the person first. A specific prefix
    /// still wins without asking, and two `/0` profiles tie as `.ambiguous`.
    @Test func aDefaultRouteReportsFullTunnelAndNeverAutoBindsWithoutConfirmation() async throws {
        let home = try makeProfile(id: "home", name: "Home", allowedIPs: "10.66.0.0/24, fd66::/64")
        let everything = try makeProfile(id: "everything", name: "Everything VPN", allowedIPs: "0.0.0.0/0, ::/0")
        let backup = try makeProfile(id: "backup", name: "Backup VPN", allowedIPs: "0.0.0.0/0")
        let match = WireGuardTunnelController.pairingMatch
        #expect(match("192.168.1.20", [everything]) == .fullTunnel(profileId: "everything", name: "Everything VPN"))
        #expect(match("[fd00::1]", [everything]) == .fullTunnel(profileId: "everything", name: "Everything VPN"))
        #expect(match("192.168.1.20", [everything, backup]) == .ambiguous)
        #expect(match("[fd00::1]", [everything, backup]) == .fullTunnel(profileId: "everything", name: "Everything VPN"))
        #expect(match("studio.example.com", [everything]) == .none, "a host name never matches /0")
        #expect(match("10.66.0.1", [home, everything]) == .profile("home"))
        #expect(match("[fd66::1]", [home, everything]) == .profile("home"))

        let bridge = FakeWireGuardBridge()
        let coordinator = makeCoordinator(profiles: [everything], bridge: bridge)
        #expect(try await coordinator.beginWireGuardPairing(host: "192.168.1.20", existing: nil) == nil)
        #expect(bridge.events.isEmpty, "without confirmation, the pairing goes direct; no tunnel starts")
    }

    @Test func fullTunnelMatchAsksAndChoosingUseBindsAndPairsThroughTunnel() async throws {
        let bridge = FakeWireGuardBridge()
        let host = uniqueHost()
        let profile = try makeProfile(name: "Full VPN", allowedIPs: "0.0.0.0/0")
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        let serverId = "sha256:wg-full-use-\(UUID().uuidString)"
        let invite = makeInvite(host: host, serverId: serverId)
        defer {
            coordinator.serverStore.remove(id: serverId)
            coordinator.wireGuardTunnels.stopAll()
        }
        let api = TunnelCheckingInviteAPI(provider: .wireGuard(profileId: profile.id))
        var asked: [(profileName: String, host: String)] = []

        _ = try await InviteBootstrapService.enroll(
            credentials: invite,
            serverStore: coordinator.serverStore,
            coordinator: coordinator,
            confirmFullTunnel: { profileName, askedHost in
                asked.append((profileName, askedHost))
                return .useTunnel
            },
            confirmTrust: { _ in true },
            apiFactory: { _, _, _ in api },
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )

        #expect(asked.count == 1)
        #expect(asked.first?.profileName == "Full VPN")
        #expect(asked.first?.host == host)
        #expect(await api.callsWithoutTunnel() == 0, "probe and /pair ran while the full-tunnel proxy was up")
        #expect(await api.calls() > 0)
        let saved = try #require(coordinator.serverStore.server(for: serverId))
        #expect(saved.wireGuardProfileId == profile.id)
        coordinator.connection(for: serverId)?.disconnectAppEventStream()
        #expect(coordinator.connection(for: serverId)?.apiClient?.tunnelRoute.provider == .wireGuard(profileId: profile.id))
    }

    @Test func fullTunnelMatchChoosingDirectPairsWithoutBindingOrTunnel() async throws {
        let bridge = FakeWireGuardBridge()
        let host = uniqueHost()
        let profile = try makeProfile(name: "Full VPN", allowedIPs: "0.0.0.0/0")
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        let serverId = "sha256:wg-full-direct-\(UUID().uuidString)"
        let invite = makeInvite(host: host, serverId: serverId)
        defer {
            coordinator.serverStore.remove(id: serverId)
            coordinator.wireGuardTunnels.stopAll()
        }
        let api = TunnelCheckingInviteAPI(provider: .wireGuard(profileId: profile.id))
        var promptCount = 0

        _ = try await InviteBootstrapService.enroll(
            credentials: invite,
            serverStore: coordinator.serverStore,
            coordinator: coordinator,
            confirmFullTunnel: { _, _ in
                promptCount += 1
                return .pairDirectly
            },
            confirmTrust: { _ in true },
            apiFactory: { _, _, _ in api },
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )

        #expect(promptCount == 1)
        #expect(bridge.events.isEmpty, "choosing Pair Directly starts no tunnel")
        #expect(await api.calls() > 0)
        let saved = try #require(coordinator.serverStore.server(for: serverId))
        #expect(saved.wireGuardProfileId == nil)
        coordinator.connection(for: serverId)?.disconnectAppEventStream()
        #expect(coordinator.connection(for: serverId)?.apiClient?.tunnelRoute == .direct)
    }

    @Test func fullTunnelMatchChoosingCancelStopsBeforeServerWithoutBindingOrTunnel() async throws {
        let bridge = FakeWireGuardBridge()
        let host = uniqueHost()
        let profile = try makeProfile(name: "Full VPN", allowedIPs: "0.0.0.0/0")
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        let serverId = "sha256:wg-full-cancel-\(UUID().uuidString)"
        let invite = makeInvite(host: host, serverId: serverId)
        defer {
            coordinator.serverStore.remove(id: serverId)
            coordinator.wireGuardTunnels.stopAll()
        }
        let api = TunnelCheckingInviteAPI(provider: .wireGuard(profileId: profile.id))
        var promptCount = 0
        var trustCount = 0

        await #expect(throws: CancellationError.self) {
            _ = try await InviteBootstrapService.enroll(
                credentials: invite,
                serverStore: coordinator.serverStore,
                coordinator: coordinator,
                confirmFullTunnel: { _, _ in
                    promptCount += 1
                    return .cancel
                },
                confirmTrust: { _ in
                    trustCount += 1
                    return true
                },
                apiFactory: { _, _, _ in api },
                deviceKeyProvider: { InMemoryP256DeviceKey() }
            )
        }

        #expect(promptCount == 1)
        #expect(trustCount == 0, "cancelling stops before trust or any network call")
        #expect(bridge.events.isEmpty, "cancelling starts no tunnel")
        #expect(await api.calls() == 0, "cancelling contacts no server")
        #expect(coordinator.serverStore.server(for: serverId) == nil, "no server or binding is saved")
    }

    @Test func onboardingFullTunnelCancelAfterSheetDismissReturnsToIdle() async throws {
        let bridge = FakeWireGuardBridge()
        let host = uniqueHost()
        let profile = try makeProfile(name: "Home VPN", allowedIPs: "0.0.0.0/0")
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        let serverId = "sha256:wg-onboarding-cancel-\(UUID().uuidString)"
        let invite = makeInvite(host: host, serverId: serverId)
        defer {
            coordinator.serverStore.remove(id: serverId)
            coordinator.wireGuardTunnels.stopAll()
        }

        let root = makeTestAppRoot(coordinator: coordinator)
        let onboarding = OnboardingViewController(root: root, mode: .addServer, canScan: false)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = onboarding
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer { hideTestWindow(window) }

        // Present a sheet over onboarding, then dismiss animated and immediately
        // startPairing — reproducing the exact ManualEntry/QRScanner handoff.
        let sheet = UIViewController()
        Router.present(sheet, presentation: .sheet.inNavigation(), from: onboarding, theme: root.themeStore)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            onboarding.presentedViewController != nil && onboarding.presentedViewController?.isBeingPresented == false
        })

        Router.finish(sheet)
        onboarding.startPairing(invite)

        var presentedAlert: UIAlertController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            guard let alert = onboarding.presentedViewController as? UIAlertController,
                  !alert.isBeingPresented else { return false }
            presentedAlert = alert
            return true
        }, "Pair Through WireGuard? alert must appear after the sheet finishes dismissing")

        let alert = try #require(presentedAlert)
        #expect(alert.title == "Pair Through WireGuard?")
        #expect(alert.actions.map(\.title) == ["Use Home VPN", "Pair Directly", "Cancel"])
        #expect(alert.actions.map(\.style) == [.default, .default, .cancel])
        #expect(alert.preferredAction?.title == "Use Home VPN")

        let cancelAction = try #require(alert.actions.first { $0.style == .cancel })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let block = unsafeBitCast(try #require(cancelAction.value(forKey: "handler") as AnyObject?), to: Handler.self)
        alert.dismiss(animated: false)
        block(cancelAction)

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            onboarding.updatePropertiesIfNeeded()
            let pairing = Self.descendant("onboarding.pairing", in: onboarding.view)
            let failure = Self.descendant("onboarding.failure", in: onboarding.view)
            let choices = Self.descendant("onboarding.moreWays", in: onboarding.view)
            return pairing.map(Self.isVisible) == false
                && failure.map(Self.isVisible) == false
                && choices.map(Self.isVisible) == true
        }, "Cancel returns onboarding to idle with no error card")
        #expect(bridge.events.isEmpty)
        #expect(coordinator.serverStore.server(for: serverId) == nil)
    }

    private static func isVisible(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let node = current {
            if node.isHidden { return false }
            current = node.superview
        }
        return true
    }

    private static func descendant(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        for subview in view.subviews {
            if let found = descendant(identifier, in: subview) { return found }
        }
        return nil
    }

    @Test func specificPrefixMatchAutoBindsWithoutAskingFullTunnelPrompt() async throws {
        let bridge = FakeWireGuardBridge()
        let host = uniqueHost()
        let network = host.split(separator: ".").prefix(3).joined(separator: ".") + ".0/24"
        let specific = try makeProfile(id: "specific", name: "Lab", allowedIPs: network)
        let full = try makeProfile(id: "full", name: "Full VPN", allowedIPs: "0.0.0.0/0")
        let coordinator = makeCoordinator(profiles: [specific, full], bridge: bridge)
        let serverId = "sha256:wg-specific-\(UUID().uuidString)"
        let invite = makeInvite(host: host, serverId: serverId)
        defer {
            coordinator.serverStore.remove(id: serverId)
            coordinator.wireGuardTunnels.stopAll()
        }
        let api = TunnelCheckingInviteAPI(provider: .wireGuard(profileId: specific.id))
        var promptCount = 0

        _ = try await InviteBootstrapService.enroll(
            credentials: invite,
            serverStore: coordinator.serverStore,
            coordinator: coordinator,
            confirmFullTunnel: { _, _ in
                promptCount += 1
                return .pairDirectly
            },
            confirmTrust: { _ in true },
            apiFactory: { _, _, _ in api },
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )

        #expect(promptCount == 0, "a non-/0 match auto-binds without asking")
        #expect(await api.callsWithoutTunnel() == 0)
        let saved = try #require(coordinator.serverStore.server(for: serverId))
        #expect(saved.wireGuardProfileId == specific.id)
        coordinator.connection(for: serverId)?.disconnectAppEventStream()
    }

    @Test func fullTunnelPromptCopyNamesConfigurationAndHost() {
        let confirmation = WireGuardPairingPrompt.confirmation(profileName: "Home VPN", host: "10.67.0.1")
        #expect(confirmation.title == "Pair Through WireGuard?")
        #expect(confirmation.message?.contains("Home VPN") == true)
        #expect(confirmation.message?.contains("10.67.0.1") == true)
        #expect(confirmation.actionTitle == "Use Home VPN")
        #expect(confirmation.actionIdentifier == "onboarding.wireGuard.use")
        #expect(confirmation.prefersAction)
        #expect(confirmation.additionalActions.count == 1)
        #expect(confirmation.additionalActions.first?.title == "Pair Directly")
        #expect(confirmation.additionalActions.first?.identifier == "onboarding.wireGuard.direct")
        #expect(confirmation.additionalActions.first?.style == .default)
        #expect(confirmation.cancelTitle == "Cancel")
        #expect(confirmation.cancelIdentifier == "onboarding.wireGuard.cancel")
        #expect(confirmation.style == .alert)
        #expect(!confirmation.isDestructive)
    }

    @Test func pairingAnAddressInsideAProfileGoesThroughItsTunnelAndBindsTheServer() async throws {
        let bridge = FakeWireGuardBridge()
        let host = uniqueHost()
        let network = host.split(separator: ".").prefix(3).joined(separator: ".") + ".0/24"
        let profile = try makeProfile(allowedIPs: network)
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        let serverId = "sha256:wg-pairing-\(UUID().uuidString)"
        let invite = makeInvite(host: host, serverId: serverId)
        defer {
            coordinator.serverStore.remove(id: serverId)
            coordinator.wireGuardTunnels.stopAll()
        }
        let api = TunnelCheckingInviteAPI(provider: .wireGuard(profileId: profile.id))

        _ = try await InviteBootstrapService.enroll(
            credentials: invite,
            serverStore: coordinator.serverStore,
            coordinator: coordinator,
            confirmTrust: { _ in true },
            apiFactory: { _, _, _ in api },
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )

        #expect(await api.callsWithoutTunnel() == 0, "the probe and /pair ran while the tunnel was up")
        #expect(await api.calls() > 0)
        let saved = try #require(coordinator.serverStore.server(for: serverId))
        #expect(saved.wireGuardProfileId == profile.id)
        coordinator.connection(for: serverId)?.disconnectAppEventStream()
        #expect(coordinator.connection(for: serverId)?.apiClient?.tunnelRoute.provider == .wireGuard(profileId: profile.id))
    }

    /// The tunnel stops right after the server took the device, as when the app leaves the foreground.
    @Test func aTunnelThatStopsAfterTheApprovalKeepsThePairing() async throws {
        let bridge = FakeWireGuardBridge()
        let host = uniqueHost()
        let network = host.split(separator: ".").prefix(3).joined(separator: ".") + ".0/24"
        let profile = try makeProfile(allowedIPs: network)
        let coordinator = makeCoordinator(profiles: [profile], bridge: bridge)
        let serverId = "sha256:wg-stopped-\(UUID().uuidString)"
        defer {
            coordinator.serverStore.remove(id: serverId)
            coordinator.wireGuardTunnels.stopAll()
        }
        // The first thing the new credential's setup does.
        coordinator._initialLANEndpointForTesting = { [unowned coordinator] _ in
            bridge.failsToStart = true
            coordinator.wireGuardTunnels.stopAll()
            return nil
        }

        let enrollment = try await InviteBootstrapService.enroll(
            credentials: makeInvite(host: host, serverId: serverId),
            serverStore: coordinator.serverStore,
            coordinator: coordinator,
            confirmTrust: { _ in true },
            apiFactory: { _, _, _ in TunnelCheckingInviteAPI(provider: .wireGuard(profileId: profile.id)) },
            deviceKeyProvider: { InMemoryP256DeviceKey() }
        )
        #expect(enrollment.selected)
        #expect(coordinator.serverStore.server(for: serverId)?.deviceCredential?.deviceId == "dev_wireguard")
        #expect(coordinator.connection(for: serverId)?.apiClient == nil)

        // The tunnel comes back, and with it the server.
        coordinator._initialLANEndpointForTesting = { _ in nil }
        bridge.failsToStart = false
        await coordinator.refreshServer(serverId)
        #expect(coordinator.connection(for: serverId)?.apiClient?.tunnelRoute.provider == .wireGuard(profileId: profile.id))
        coordinator.connection(for: serverId)?.disconnectAppEventStream()
    }

    // MARK: - Fixtures

    private func makeInvite(host: String, serverId: String) -> ServerCredentials {
        ServerCredentials(
            host: host,
            port: 7749,
            token: "",
            name: "Tunnel Server",
            scheme: .https,
            pairingToken: "one-time-token",
            serverFingerprint: serverId,
            tlsCertFingerprint: "sha256:pinned"
        )
    }

    private func makeProfile(id: String = UUID().uuidString, name: String = "Test", allowedIPs: String) throws -> WireGuardProfile {
        let text = """
            [Interface]
            PrivateKey = \(Data(repeating: 3, count: 32).base64EncodedString())
            Address = 10.200.0.2/32
            [Peer]
            PublicKey = \(Data(repeating: 4, count: 32).base64EncodedString())
            Endpoint = 127.0.0.1:51820
            AllowedIPs = \(allowedIPs)
            """
        return WireGuardProfile(id: id, name: name, configuration: try WireGuardConfigParser.parse(text).configuration)
    }

    private func makeCoordinator(profiles: [WireGuardProfile], bridge: FakeWireGuardBridge) -> ConnectionCoordinator {
        makeCoordinator(store: WireGuardProfileStore(storage: .memory(profiles)), bridge: bridge)
    }

    private func makeCoordinator(store: WireGuardProfileStore, bridge: FakeWireGuardBridge) -> ConnectionCoordinator {
        // In memory: every suite in the test process shares the simulator
        // Keychain and pairing index, and a server another suite left there
        // would join this coordinator's route-change passes.
        let serverStore = ServerStore(loadServers: { .init(records: [], unreadableIds: []) }, saveServer: { _, _ in })
        serverStore.load()
        let coordinator = ConnectionCoordinator(
            serverStore: serverStore,
            wireGuardProfiles: store,
            wireGuardBridge: bridge.bridge
        )
        coordinator.networkPathType = { "wifi" }
        coordinator._initialLANEndpointForTesting = { _ in nil }
        coordinator._serverInfoBootstrapForTesting = { _, _ in serverInfo() }
        return coordinator
    }

    /// A 10.x address no other test uses.
    private func uniqueHost() -> String {
        "10.\(Int.random(in: 1...254)).\(Int.random(in: 1...254)).\(Int.random(in: 1...254))"
    }

    private func makeServer(host: String, profileId: String?) -> PairedServer {
        let credentials = ServerCredentials(
            host: host,
            port: 7749,
            token: "sk_test",
            name: "WireGuard test",
            scheme: .https,
            serverFingerprint: "sha256:wg-\(UUID().uuidString)",
            tlsCertFingerprint: "sha256:pinned"
        )
        guard var server = PairedServer(from: credentials, sortOrder: 0) else {
            preconditionFailure("Failed to create PairedServer for test")
        }
        server.wireGuardProfileId = profileId
        return server
    }

    private func cleanUp(_ coordinator: ConnectionCoordinator, servers: [PairedServer]) {
        for server in servers { coordinator.serverStore.remove(id: server.id) }
        coordinator.wireGuardTunnels.stopAll()
    }
}

private func serverInfo() -> ServerInfo {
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
        capabilities: .init(sessionStream: .init(version: 1), dictationStream: nil, appEventStream: nil),
        stats: .init(workspaceCount: 0, activeSessionCount: 0, totalSessionCount: 0, skillCount: 0, modelCount: 0)
    )
}

/// Holds the first start until released.
private actor WireGuardStartGate {
    private var isHolding = true
    private var held: CheckedContinuation<Void, Never>?
    private var heldWaiter: CheckedContinuation<Void, Never>?

    func hold() async {
        guard isHolding else { return }
        await withCheckedContinuation { continuation in
            held = continuation
            heldWaiter?.resume()
            heldWaiter = nil
        }
    }

    func waitUntilHeld() async {
        guard held == nil else { return }
        await withCheckedContinuation { heldWaiter = $0 }
    }

    func release() {
        isHolding = false
        held?.resume()
        held = nil
    }
}

/// Hands out loopback proxies on made-up ports and records every start and stop.
private final class FakeWireGuardBridge: @unchecked Sendable {
    private let lock = NSLock()
    private let gate: WireGuardStartGate?
    private let livenessGate: WireGuardStartGate?
    private var recorded: [String] = []
    private var started: [TunnelSOCKSProxy] = []
    private var nextPort: UInt16 = 41_000
    private var running = 0
    private var peak = 0
    private var dead: Set<UInt16> = []
    private var refusesStart = false

    init(gate: WireGuardStartGate? = nil, livenessGate: WireGuardStartGate? = nil) {
        self.gate = gate
        self.livenessGate = livenessGate
    }

    var events: [String] { lock.withLock { recorded } }
    var proxies: [TunnelSOCKSProxy] { lock.withLock { started } }
    var maxRunning: Int { lock.withLock { peak } }

    var failsToStart: Bool {
        get { lock.withLock { refusesStart } }
        set { lock.withLock { refusesStart = newValue } }
    }

    /// The tunnel on `port` stays running but its proxy refuses connections.
    func markDead(_ port: UInt16) {
        lock.withLock { _ = dead.insert(port) }
    }

    var bridge: WireGuardTunnelController.Bridge {
        WireGuardTunnelController.Bridge(
            start: { [self] _ in try await start() },
            stop: { [self] tunnel in stop(tunnel) },
            isListening: { [self] tunnel in
                await livenessGate?.hold()
                return lock.withLock { !dead.contains(tunnel.proxy.port) }
            }
        )
    }

    private func start() async throws -> WireGuardTunnel {
        lock.withLock { recorded.append("begin") }
        await gate?.hold()
        if failsToStart { throw URLError(.cannotConnectToHost) }
        return lock.withLock {
            let proxy = TunnelSOCKSProxy(host: "127.0.0.1", port: nextPort, username: "tsnet", credential: "fake")
            nextPort += 1
            started.append(proxy)
            running += 1
            peak = max(peak, running)
            recorded.append("started:\(proxy.port)")
            return WireGuardTunnel(handle: Int32(proxy.port), proxy: proxy)
        }
    }

    private func stop(_ tunnel: WireGuardTunnel) {
        lock.withLock {
            running -= 1
            recorded.append("stop:\(tunnel.proxy.port)")
        }
    }
}

private struct CapturedRoute: Error {
    let route: TunnelRoute.Snapshot
}

private actor LANReadCounter {
    private(set) var count = 0
    func note() { count += 1 }
}

private func loopbackAddress(port: UInt16) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = port.bigEndian
    return address
}

private func bindLoopbackSocket() throws -> (fd: Int32, port: UInt16) {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    try #require(fd >= 0)
    var address = loopbackAddress(port: 0)
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0 else {
        close(fd)
        try #require(bound == 0)
        fatalError("unreachable")
    }
    var assigned = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let queried = withUnsafeMutablePointer(to: &assigned) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &length)
        }
    }
    guard queried == 0 else {
        close(fd)
        try #require(queried == 0)
        fatalError("unreachable")
    }
    return (fd, UInt16(bigEndian: assigned.sin_port))
}

private func unusedLoopbackPort() throws -> UInt16 {
    let (fd, port) = try bindLoopbackSocket()
    close(fd)
    return port
}

/// Pairing's API, which notes each call made while the tunnel published no proxy.
private actor TunnelCheckingInviteAPI: InviteBootstrapAPI {
    private let provider: TunnelProviderID
    private var total = 0
    private var withoutTunnel = 0

    init(provider: TunnelProviderID) {
        self.provider = provider
    }

    func calls() -> Int { total }
    func callsWithoutTunnel() -> Int { withoutTunnel }

    private func note() {
        total += 1
        if TunnelRoute.proxy(for: provider) == nil { withoutTunnel += 1 }
    }

    func startPairDevice(pairingToken: String, deviceName: String?, devicePublicKey: DevicePublicKey) async throws -> PairDeviceStart {
        note()
        return .enrolled(PairDeviceResponse(
            deviceId: "dev_wireguard",
            accessToken: "at_wireguard",
            expiresAt: 4_102_444_800_000,
            refreshChallenge: DeviceAuthChallenge(nonce: "next", audience: DeviceAuthSession.refreshAudience, expiresAt: 4_102_444_800_000)
        ))
    }

    func pollPairingApprovalStatus(approvalId: String, pendingToken: String) async throws -> PairingApprovalPoll {
        throw APIError.invalidResponse
    }

    func withdrawPairingApproval(approvalId: String, pendingToken: String) async throws {}

    func health() async throws -> Bool {
        note()
        return true
    }

    func me() async throws -> User {
        note()
        return User(user: "owner", name: "Owner")
    }

    func revokeAuthDevice(id: String) async throws {}
}

/// A loopback TCP listener that counts the connections it accepts and closes them.
private final class LoopbackListener: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var count = 0
    private var reported = false

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    var accepted: Int { lock.withLock { count } }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            lock.withLock { count += 1 }
            connection.cancel()
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [self] state in
                let result: Result<UInt16, Error>
                switch state {
                case .ready: result = .success(listener.port?.rawValue ?? 0)
                case .failed(let error): result = .failure(error)
                default: return
                }
                let first = lock.withLock {
                    defer { reported = true }
                    return !reported
                }
                if first { continuation.resume(with: result) }
            }
            listener.start(queue: .global())
        }
    }

    func stop() {
        listener.cancel()
    }
}
