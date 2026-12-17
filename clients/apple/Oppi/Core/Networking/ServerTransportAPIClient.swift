import Foundation

enum ServerAuthorization {
    static func headerValue(token: String) -> String { "Bearer \(token)" }

    /// Sets the bearer. `APIClient`, `WebSocketClient`, `AppEventStreamClient`, and
    /// `DictationStreamClient` authorize through here.
    static func apply(token: String, to request: inout URLRequest) {
        request.setValue(headerValue(token: token), forHTTPHeaderField: "Authorization")
    }

    static func resolvedToken(_ resolved: String?, fallback: String) -> String {
        DeviceAuthSession.resolvedToken(resolved, fallback: fallback)
    }
}

/// Builds the HTTPS client used by short-lived app intents and extensions.
///
/// A background launch (Siri, Shortcuts) reads servers before `ServerStore`
/// loads, so `TunnelRoute`'s host table may be empty. Callers pass the
/// `pairedServers` list they already loaded and `withClient` applies the app's
/// host rule: if `server` or any paired record on the same host
/// (`TunnelRoute.bindingKey`) is bound to WireGuard, it skips LAN and uses that
/// profile's route (blocked unless the app's tunnel runs), so an intent fails
/// rather than reach the server directly.
enum ServerTransportAPIClient {
    static func withClient<Result: Sendable>(
        for server: PairedServer,
        pairedServers: [PairedServer],
        lanEndpointProvider: @Sendable (ServerCredentials) async -> LANDiscoveredEndpoint? = { credentials in
            await discoverLANCandidate(for: credentials)
        },
        lanReachabilityProbe: @Sendable (EndpointSelection, ServerCredentials) async -> Bool = { selection, credentials in
            await LANEndpointSelection.isReachable(selection, credentials: credentials)
        },
        httpAvailabilityProbe: @Sendable (APIClient) async throws -> Void = { client in
            guard try await client.health() else { throw APIError.invalidResponse }
        },
        operation: @Sendable (APIClient) async throws -> Result
    ) async throws -> Result {
        let credentials = server.credentials
        let hostKey = TunnelRoute.bindingKey(forHost: server.host)
        let boundProfileId = pairedServers.first {
            $0.wireGuardProfileId != nil && TunnelRoute.bindingKey(forHost: $0.host) == hostKey
        }?.wireGuardProfileId ?? server.wireGuardProfileId
        let boundRoute = boundProfileId.map { TunnelRoute.Snapshot.wireGuard(profileId: $0) }
        let discovered = boundRoute == nil ? await lanEndpointProvider(credentials) : nil
        let verified: LANDiscoveredEndpoint? = if let discovered,
                          let selection = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: discovered),
                          selection.transportPath == .lan,
                          await lanReachabilityProbe(selection, credentials) {
            discovered
        } else { nil }
        guard let selection = LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: verified) else {
            throw APIError.server(status: 400, message: "Unsupported HTTPS server endpoint")
        }
        let client = try makeHTTPClient(for: server, selection: selection, tunnelRoute: boundRoute)
        try await httpAvailabilityProbe(client)
        return try await operation(client)
    }

    @MainActor
    private static func discoverLANCandidate(for credentials: ServerCredentials) async -> LANDiscoveredEndpoint? {
        await IntentLANDiscovery.shared.endpoint { endpoints in
            endpoints.first {
                LANEndpointSelection.select(credentials: credentials, discoveredEndpoint: $0)?.transportPath == .lan
            }
        }
    }

    /// `tunnelRoute` nil takes the host's route (`TunnelRoute.Snapshot.forHost`).
    private static func makeHTTPClient(
        for server: PairedServer,
        selection: EndpointSelection,
        tunnelRoute: TunnelRoute.Snapshot?
    ) throws -> APIClient {
        let client = APIClient(
            environment: OppiClientEnvironment(
                baseURL: selection.baseURL,
                bearerToken: server.credentials.effectiveAccessToken,
                pinnedCertificateFingerprint: server.tlsCertFingerprint,
                tlsServerName: selection.tlsServerName
            ),
            tunnelRoute: tunnelRoute
        )
        guard let credential = server.deviceCredential else { return client }
        let session = DeviceAuthSession(
            credential: credential,
            key: try DeviceKeyProvider.shared.loadOrCreate(
                serverId: server.id,
                isLocalUnix: server.resolvedScheme == .unix
            ),
            transport: client,
            onRefresh: { result in
                _ = try? KeychainDeviceCredentialMerger.mergeRefresh(
                    serverId: server.id,
                    expectedDeviceId: credential.deviceId,
                    accessToken: result.accessToken,
                    expiresAt: Int64(result.expiresAt),
                    refreshChallenge: result.refreshChallenge
                )
            }
        )
        client.attachAuthSession(session)
        return client
    }
}

/// LAN discovery for the short-lived clients above.
///
/// Reads that come while a browse runs share it, so the reads of one Siri refresh (an Agent
/// read and three workspace reads, each to every paired server) find a server once instead of
/// each starting and stopping a browse of its own. A read waits for its server until `window`
/// after the browse began, and the browse stops `linger` after the last read ends.
@MainActor
final class IntentLANDiscovery {
    static let shared = IntentLANDiscovery()

    /// How long a browse may take to find a server before reads use its paired address.
    static let window: Duration = .milliseconds(300)
    /// How long a browse waits after its last read for the next one: the system's calls for one
    /// refresh, and an intent's own reads, come moments apart.
    static let linger: Duration = .seconds(5)

    private let window: Duration
    private let makeDiscovery: @MainActor () -> LANDiscovery
    private let lingerSleep: @Sendable (Duration) async throws -> Void
    private var discovery: LANDiscovery?
    private var reads = 0
    private var stopAfterLinger: Task<Void, Never>?

    init(
        window: Duration = IntentLANDiscovery.window,
        makeDiscovery: @escaping @MainActor () -> LANDiscovery = { LANDiscovery() },
        lingerSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.window = window
        self.makeDiscovery = makeDiscovery
        self.lingerSleep = lingerSleep
    }

    /// The first endpoint `select` takes, or nil once the window has passed or the read is
    /// cancelled (the Siri list limit cancels a slow server's read).
    func endpoint(where select: @escaping LANDiscovery.UpdateSelection) async -> LANDiscoveredEndpoint? {
        stopAfterLinger?.cancel()
        stopAfterLinger = nil
        let discovery = self.discovery ?? startBrowse()
        reads += 1
        defer {
            reads -= 1
            if reads == 0 { stopAfterTheLinger() }
        }
        let elapsed = ContinuousClock.now - (discovery.browseStartedAt ?? .now)
        return await discovery.waitForEndpoint(deadline: .after(max(.zero, window - elapsed)), select: select)
    }

    private func startBrowse() -> LANDiscovery {
        let discovery = makeDiscovery()
        discovery.start()
        self.discovery = discovery
        return discovery
    }

    private func stopAfterTheLinger() {
        let lingerSleep = lingerSleep
        stopAfterLinger = Task { [weak self] in
            do { try await lingerSleep(Self.linger) } catch { return }
            guard !Task.isCancelled, let self, self.reads == 0 else { return }
            self.discovery?.stop()
            self.discovery = nil
            self.stopAfterLinger = nil
        }
    }
}
