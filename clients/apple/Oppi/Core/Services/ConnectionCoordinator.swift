import Foundation
import Network
import OSLog
import UIKit

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "Coordinator")

@MainActor
enum PreparedServerActivation {
    static func run<Prepared>(
        prepare: () async -> Prepared?,
        shouldActivate: () -> Bool,
        activate: (Prepared) -> Void
    ) async -> Bool {
        guard let prepared = await prepare(), shouldActivate() else { return false }
        activate(prepared)
        return true
    }
}

enum ServerPairingOutcome: Equatable {
    case failed
    /// The device could not keep the credential: what was paired before stays as it was.
    case notSaved
    case pairedWithoutSelection
    case selected

    var isPaired: Bool { self == .selected || self == .pairedWithoutSelection }
}

private struct ConnectionPreparation {
    let id: UUID
    let credentials: ServerCredentials
    let isForced: Bool
    let task: Task<ServerConnection?, Never>
}

enum NetworkPathRecoveryDecision {
    static func isRecoveryBoundary(
        previousSignature: String?,
        previousWasSatisfied: Bool?,
        nextSignature: String,
        nextIsSatisfied: Bool
    ) -> Bool {
        guard nextIsSatisfied,
              let previousSignature,
              let previousWasSatisfied else { return false }
        return !previousWasSatisfied || previousSignature != nextSignature
    }
}

/// Saves refreshed device credentials once data protection lets the Keychain
/// and its lock file open. A refresh that arrives while the phone is locked
/// (a background wake overnight) cannot be saved: the connection keeps the new
/// token in memory and the stored copy would go stale. Such a result is held,
/// the latest one per server, and saved when protected data becomes available.
@MainActor
final class DeviceCredentialRefreshSaver {
    struct Refresh {
        let serverId: String
        let expectedDeviceId: String
        let result: DeviceAuthRefreshResult
        /// Whether the server and connection this refresh came from are still
        /// the ones in use. Checked again when a held refresh is saved.
        let isCurrent: @MainActor () -> Bool
        /// Runs after a successful save with the merged credential.
        let didSave: @MainActor (DeviceCredential) -> Void
    }

    private let isProtectedDataAvailable: @MainActor () -> Bool
    private let save: @MainActor (_ serverId: String, _ expectedDeviceId: String, DeviceAuthRefreshResult) throws -> DeviceCredential
    private let didFail: @MainActor (_ serverId: String, Error) -> Void
    private var held: [String: Refresh] = [:]
    private let observers = NotificationObservers()

    /// Removes its notification observers when the saver is released.
    private final class NotificationObservers: @unchecked Sendable {
        var center: NotificationCenter?
        var tokens: [NSObjectProtocol] = []
        deinit { tokens.forEach { center?.removeObserver($0) } }
    }

    init(
        notificationCenter: NotificationCenter = .default,
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
        save: @escaping @MainActor (String, String, DeviceAuthRefreshResult) throws -> DeviceCredential,
        didFail: @escaping @MainActor (String, Error) -> Void
    ) {
        self.isProtectedDataAvailable = isProtectedDataAvailable
        self.save = save
        self.didFail = didFail
        observers.center = notificationCenter
        // A suspended app misses the unlock notification, so the next time it
        // becomes active checks again.
        observers.tokens = [
            UIApplication.protectedDataDidBecomeAvailableNotification,
            UIApplication.didBecomeActiveNotification,
        ].map { name in
            notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveHeldRefreshes() }
            }
        }
    }

    /// Saves now, or holds the refresh while protected data is unavailable.
    /// Either way it supersedes any older refresh held for the same server.
    func submit(_ refresh: Refresh) {
        held[refresh.serverId] = nil
        guard isProtectedDataAvailable() else {
            held[refresh.serverId] = refresh
            return
        }
        persist(refresh)
    }

    /// Drops the refresh held for a server that is no longer paired.
    func discard(serverId: String) {
        held[serverId] = nil
    }

    /// Saves every held refresh whose server and connection are still in use.
    /// Does nothing while protected data is still unavailable.
    func saveHeldRefreshes() {
        guard !held.isEmpty, isProtectedDataAvailable() else { return }
        let refreshes = held.values
        held = [:]
        for refresh in refreshes where refresh.isCurrent() {
            persist(refresh)
        }
    }

    private func persist(_ refresh: Refresh) {
        do {
            let merged = try save(refresh.serverId, refresh.expectedDeviceId, refresh.result)
            refresh.didSave(merged)
        } catch {
            didFail(refresh.serverId, error)
        }
    }
}

/// Orchestrates concurrent multi-server connections.
///
/// Each paired server gets its own `ServerConnection` with a persistent
/// focused session stream, its own stores, reducer, and coalescer. The
/// coordinator manages the pool and tracks which server is "focused"
/// (shown in the UI).
///
/// Views use `@Environment(ConnectionCoordinator.self)` for multi-server operations
/// and `@Environment(ServerConnection.self)` for active-connection operations.
@MainActor @Observable
final class ConnectionCoordinator {
    let serverStore: ServerStore
    /// This device's WireGuard profiles, which paired servers bind to.
    let wireGuardProfiles: WireGuardProfileStore
    /// The tunnels of the profiles bound servers use: started when such a
    /// server's route is prepared, stopped when no server uses them or the app
    /// closes its connections for suspension.
    let wireGuardTunnels: WireGuardTunnelController
    /// Profiles a pairing in flight goes through; their tunnels stay up until it ends.
    private var pairingWireGuardProfileIds: [String: Int] = [:]
    #if DEBUG
    /// The last handling of a WireGuard binding or route change, for tests to await.
    var _wireGuardChangeHandlingForTesting: Task<Void, Never>?
    #endif
    /// nil uses `TimelineCache.shared`, resolved on first use: creating it
    /// prepares the cache directory, which must wait for protected data, and
    /// the app builds the coordinator at launch, possibly while locked.
    private let injectedTimelineCache: TimelineCache?
    private var timelineCache: TimelineCache { injectedTimelineCache ?? .shared }
    private let fileBrowserCache: FileBrowserCache
    /// Seen ledgers for each server's connection; nil keeps seen state in memory.
    private let seenStorage: SessionSeenLedgerStorage?

    /// The transport focus: the server a window or a leaf brought forward
    /// last. Its connection recovers first at foreground and uploads MetricKit
    /// reports. What a window shows is that window's own server
    /// (`SceneNavigation.activeServerId(in:)`), never this.
    private(set) var activeServerId: String?
    private var selectionRevision = 0
    /// Pairing attempts in start order, across every pairing flow, so an older
    /// approval cannot undo a newer one. See `addEnrolledServer`.
    private var lastPairingAttempt: UInt64 = 0
    /// The attempt whose enrollment each server's stored credential came from.
    private var savedPairingAttempt: [String: UInt64] = [:]

    /// Per-server connections. Each has its own WS, stores, reducer.
    private(set) var connections: [String: ServerConnection] = [:]

    /// The app's Live Voice call (set by `OppiApp`). Its socket is not one of a connection's
    /// streams, so removing a server ends the call here first.
    @ObservationIgnored weak var liveVoiceCalls: LiveVoiceCallCenter?
    /// The one store for device-scoped settings (no server context).
    /// `AppRootEnvironment` publishes it. Tests replace it with a store on a
    /// suite of their own.
    @ObservationIgnored lazy var deviceSettings: SettingsStore = .liveDevice(coordinator: self)
    /// Makes a server's settings store. The app's makes one over the paired
    /// server's connection; tests replace it to point at a fake route. It is handed
    /// the coordinator rather than capturing it, so the stored closure holds no cycle.
    @ObservationIgnored var makeServerSettings: (ConnectionCoordinator, String) -> SettingsStore = { coordinator, serverId in
        .live(serverId: serverId, coordinator: coordinator)
    }
    @ObservationIgnored private var serverSettings: [String: SettingsStore] = [:]

    /// The settings store for one paired server: created on first use, the same one
    /// afterwards, dropped when the server is removed. A store never changes server,
    /// so two screens on different servers never share state. An id no paired server
    /// has (a removed one, a screen still holding it) gets a store that is not kept:
    /// it finds no connection, so its settings are unavailable, and it cannot
    /// outlive the removal in the cache.
    ///
    /// Ask for the store per operation, at the point of use, and never keep one
    /// across operations: a store held past its server's removal is an orphan that
    /// the cache no longer knows, and an id with no paired server gets a new,
    /// uncached store on every call.
    func settings(for serverId: String) -> SettingsStore {
        if let store = serverSettings[serverId] { return store }
        let store = makeServerSettings(self, serverId)
        if serverStore.server(for: serverId) != nil { serverSettings[serverId] = store }
        return store
    }

    /// `serverId`'s connection, or a disconnected stand-in when it has none,
    /// so a window with no server yet still has a connection to read.
    func connectionOrStandIn(for serverId: String?) -> ServerConnection {
        serverId.flatMap { connections[$0] } ?? disconnectedSentinel
    }

    /// The transport focus's connection (`activeServerId`), for app-wide
    /// lifecycle work. A screen reads its window's or its route's server.
    /// Falls back to a disconnected sentinel if no server is active.
    var activeConnection: ServerConnection {
        if let id = activeServerId, let conn = connections[id] {
            return conn
        }
        // Fallback: return the first connection or a disconnected sentinel.
        // This should not happen in normal operation (always have an active server).
        return connections.values.first ?? disconnectedSentinel
    }

    /// Sentinel connection used when no servers are configured.
    /// Prevents crashes from nil environment injection.
    private let disconnectedSentinel = ServerConnection()

    /// Single-flight task for `refreshAllServers()` — prevents concurrent
    /// refresh races between inbox/root `.task` and `reconnectOnLaunch`.
    private var refreshAllTask: Task<Void, Never>?

    #if DEBUG
    var _onRefreshAllServersForTesting: (() -> Void)?
    var _onRefreshInactiveServerForTesting: ((String) -> Void)?
    var _onConnectionPreparedForTesting: ((String, ServerConnection) -> Void)?
    var _onConnectionPreparationJoinedForTesting: ((String) async -> Void)?
    var _initialLANEndpointForTesting: (@MainActor (String) async -> LANDiscoveredEndpoint?)?
    var _serverInfoBootstrapForTesting: ServerConnectionInfoBootstrap?
    var _apiClientFactoryForTesting: ServerConnectionAPIClientFactory?
    func _isSetupRetryArmedForTesting(_ serverId: String) -> Bool {
        initialSetupRetries[serverId]?.task != nil
    }
    #endif

    private let lanDiscovery: LANDiscovery
    private let deviceCredentialRefreshSaver: DeviceCredentialRefreshSaver
    /// Waits between automatic retries of a first setup that failed retryably.
    /// Tests replace it to run the backoff on their own clock.
    var initialSetupRetrySleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var networkPathType: () -> String = { NetworkPathTelemetry.pathType }
    var initialLANDiscoveryDeadline: ServerConnectionBootstrapDeadlineFactory = { .after(.milliseconds(500)) }
    private var initialLANWaitCompleted: Set<String> = []
    private var loggedLANDiscoveryServerIds: Set<String> = []
    private var pendingLANDiscoveryLatencies: [String: Double] = [:]
    var recordLANDiscoveryLatency: (Double, String) -> Void = { milliseconds, pathType in
        ClientLog.info("Network", "Verified LAN discovery", metadata: [
            "discoveryMs": String(Int(milliseconds)),
            "pathType": pathType,
        ])
    }

    /// NWPathMonitor detects network interface changes (WiFi→cellular, LAN→Tailscale)
    /// so we can clear stale LAN endpoints and force-reconnect immediately instead of
    /// burning reconnect attempts against an unreachable LAN IP.
    private var pathMonitor: NWPathMonitor?
    private var lastPathInterfaceSignature: String?
    private var lastPathWasSatisfied: Bool?
    private var pathChangeDebounceTask: Task<Void, Never>?

    private static let pathMonitorQueueLabel = "oppi.path-monitor"
    private static let pathChangeDebounceDelay: Duration = .milliseconds(200)

    private let setUploadClient: @MainActor (APIClient?) -> Void

    init(
        serverStore: ServerStore,
        wireGuardProfiles: WireGuardProfileStore = WireGuardProfileStore(),
        wireGuardBridge: WireGuardTunnelController.Bridge = .live,
        lanDiscovery: LANDiscovery = LANDiscovery(),
        timelineCache: TimelineCache? = nil,
        fileBrowserCache: FileBrowserCache = .shared,
        seenStorage: SessionSeenLedgerStorage? = nil,
        setUploadClient: @escaping @MainActor (APIClient?) -> Void = { MetricKitService.shared.setUploadClient($0) }
    ) {
        self.serverStore = serverStore
        self.wireGuardProfiles = wireGuardProfiles
        wireGuardTunnels = WireGuardTunnelController(profiles: wireGuardProfiles, bridge: wireGuardBridge)
        injectedTimelineCache = timelineCache
        self.fileBrowserCache = fileBrowserCache
        self.seenStorage = seenStorage
        self.lanDiscovery = lanDiscovery
        self.setUploadClient = setUploadClient
        deviceCredentialRefreshSaver = DeviceCredentialRefreshSaver(
            save: { [serverStore] serverId, expectedDeviceId, result in
                try serverStore.persistDeviceCredentialRefresh(
                    id: serverId,
                    expectedDeviceId: expectedDeviceId,
                    result: result
                )
            },
            didFail: { serverId, error in
                ClientLog.error("DeviceCredential", "Failed to persist device-credential refresh", metadata: [
                    "serverId": serverId,
                    "error": error.localizedDescription,
                ])
            }
        )
        lanDiscovery.onUpdate = { [weak self] endpoints in
            self?.applyLANDiscovery(endpoints)
        }
        wireGuardTunnels.onRouteChange = { [weak self] profileId in
            self?.trackWireGuardChange { await self?.handleWireGuardRouteChange(profileId: profileId) }
        }
        serverStore.onWireGuardBindingsChange = { [weak self] reboundServerIds in
            self?.trackWireGuardChange { await self?.handleWireGuardBindingsChange(reboundServerIds: reboundServerIds) }
        }
    }

    // MARK: - Connection Pool

    /// Server IDs whose transport is being prepared. Views keep showing their
    /// current connection until the requested server's API surface is ready.
    private(set) var preparingServerIds: Set<String> = []
    /// Paired servers the launch has yet to try: it goes through them one after the other.
    private var launchAttemptServerIds: Set<String> = []
    private var connectionPreparationTasks: [String: ConnectionPreparation] = [:]
    private var retryPreparationAfterBoundaryServerIds: Set<String> = []
    private var serverLifetimes: [String: UUID] = [:]

    /// Whether `serverId` is being set up, or the launch still comes to it: until then no screen calls
    /// it offline. After that only an attempt that runs or waits on a timer counts
    /// (`ServerConnection.availability`).
    func attemptIsPlanned(for serverId: String) -> Bool {
        preparingServerIds.contains(serverId) || launchAttemptServerIds.contains(serverId)
    }

    /// The launch will try every paired server; `endLaunchAttempts()` when it is over.
    func planLaunchAttempts() { launchAttemptServerIds = Set(serverStore.servers.map(\.id)) }

    func endLaunchAttempts() { launchAttemptServerIds.removeAll() }

    private func serverLifetime(for id: String) -> UUID {
        if let lifetime = serverLifetimes[id] { return lifetime }
        let lifetime = UUID()
        serverLifetimes[id] = lifetime
        return lifetime
    }

    private func isCurrentPreparation(_ id: UUID, serverId: String) -> Bool {
        !Task.isCancelled && connectionPreparationTasks[serverId]?.id == id
            && serverStore.server(for: serverId) != nil
    }

    /// Publish the paired server's stores and make them active before its
    /// network transport is ready. Cold launch can render cached content from
    /// this connection while `ensureConnectionReady` performs bounded HTTPS/LAN
    /// selection in the background.
    @discardableResult
    func activatePairedServerShell(_ server: PairedServer) -> ServerConnection {
        let connection = stagePairedServerConnection(server)
        activeServerId = server.id
        selectionRevision += 1
        syncActiveUploadClient()
        return connection
    }

    /// Restore the focused server immediately from paired credentials.
    /// Used after AVKit fullscreen so Back cannot land on a foreign inbox
    /// while HTTPS preparation is still in flight.
    @discardableResult
    func restoreActiveServer(_ serverId: String) -> Bool {
        guard let server = serverStore.server(for: serverId) else { return false }
        if server.id == activeServerId { return true }
        _ = activatePairedServerShell(server)
        return true
    }

    /// Finish a picker selection without letting a late transport result choose the host.
    func prepareSelectedServerShell(for server: PairedServer) async {
        let connection = stagePairedServerConnection(server)
        await connection.workspaceStore.loadCachedCatalog(serverId: server.id, isCurrent: {
            self.serverStore.server(for: server.id) != nil
                && self.connections[server.id] === connection
        })
        _ = await ensureConnectionReady(for: server)
    }

    private func stagePairedServerConnection(_ server: PairedServer) -> ServerConnection {
        if let existing = connections[server.id] {
            return existing
        }
        let staged = makeConnection()
        initializeStores(for: staged, serverId: server.id)
        connections[server.id] = staged
        return staged
    }

    /// Await HTTPS endpoint setup before exposing the connection to navigation.
    @discardableResult
    func ensureConnectionReady(
        for server: PairedServer,
        forceReconfigure: Bool = false
    ) async -> ServerConnection {
        let serverId = server.id
        guard serverStore.server(for: serverId) != nil else { return disconnectedSentinel }
        let lifetime = serverLifetime(for: serverId)
        if let preparation = connectionPreparationTasks[serverId] {
            #if DEBUG
            await _onConnectionPreparationJoinedForTesting?(serverId)
            #endif
            let prepared = await preparation.task.value ?? disconnectedSentinel
            guard !Task.isCancelled,
                  serverLifetimes[serverId] == lifetime,
                  let latestServer = serverStore.server(for: serverId) else { return disconnectedSentinel }
            let requestChanged = preparation.credentials.transportIdentity != latestServer.credentials.transportIdentity
            if let current = connectionPreparationTasks[serverId], current.id != preparation.id {
                // Another waiter replaced this flight. Join its result rather than
                // returning the obsolete flight's sentinel to the new pairing.
                return await ensureConnectionReady(for: latestServer, forceReconfigure: forceReconfigure)
            }
            if prepared === disconnectedSentinel,
               retryPreparationAfterBoundaryServerIds.contains(serverId),
               connections[serverId]?.route.canAutomaticallyRetryInitialTransport == true {
                retryPreparationAfterBoundaryServerIds.remove(serverId)
                finishConnectionPreparation(serverId: serverId, id: preparation.id)
                return await ensureConnectionReady(for: latestServer, forceReconfigure: forceReconfigure)
            }
            if requestChanged || (forceReconfigure && !preparation.isForced) {
                finishConnectionPreparation(serverId: serverId, id: preparation.id)
                return await ensureConnectionReady(
                    for: latestServer,
                    forceReconfigure: forceReconfigure || requestChanged
                )
            }
            if connectionPreparationTasks[serverId] == nil {
                // The owner consumed this flight; it may already be retrying
                // a coalesced network boundary. Follow that new flight if present.
                guard connections[serverId] === prepared,
                      prepared.hasViableConfiguredTransport else { return disconnectedSentinel }
            }
            return prepared
        }
        let latestServer = serverStore.server(for: serverId) ?? server
        if !forceReconfigure, let existing = connections[serverId] {
            if existing.hasSameTransportIdentity(as: latestServer.credentials) {
                existing.applyPersistedSameRouteCredentials(latestServer.credentials)
                if existing.hasViableConfiguredTransport {
                    return existing
                }
            }
        }

        preparingServerIds.insert(serverId)
        let preparationID = UUID()
        let task = Task<ServerConnection?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            return await self.prepareConnection(
                for: self.serverStore.server(for: serverId) ?? latestServer,
                forceReconfigure: forceReconfigure,
                preparationID: preparationID
            )
        }
        connectionPreparationTasks[serverId] = ConnectionPreparation(
            id: preparationID,
            credentials: latestServer.credentials,
            isForced: forceReconfigure,
            task: task
        )
        let prepared = await task.value
        guard serverLifetimes[serverId] == lifetime,
              connectionPreparationTasks[serverId]?.id == preparationID else { return disconnectedSentinel }
        finishConnectionPreparation(serverId: serverId, id: preparationID)
        guard let currentServer = serverStore.server(for: serverId) else { return disconnectedSentinel }

        let retryAfterBoundary = retryPreparationAfterBoundaryServerIds.remove(serverId) != nil
        if prepared?.credentials == nil,
           retryAfterBoundary,
           connections[serverId]?.route.canAutomaticallyRetryInitialTransport == true {
            return await ensureConnectionReady(for: currentServer)
        }
        guard let prepared,
              connections[serverId] === prepared,
              prepared.hasSameTransportIdentity(as: currentServer.credentials) else {
            return disconnectedSentinel
        }
        return prepared
    }

    private func finishConnectionPreparation(serverId: String, id: UUID) {
        guard connectionPreparationTasks[serverId]?.id == id else { return }
        connectionPreparationTasks.removeValue(forKey: serverId)
        preparingServerIds.remove(serverId)
        launchAttemptServerIds.remove(serverId)
    }

    private func prepareConnection(
        for server: PairedServer,
        forceReconfigure: Bool = false,
        preparationID: UUID
    ) async -> ServerConnection? {
        if TunnelRoute.routes(host: server.host) {
            TailnetNodeController.shared.startIfEnabled()
        }
        let serverId = server.id
        let initialLANEndpoint = await initialLANEndpoint(for: server)
        guard isCurrentPreparation(preparationID, serverId: serverId) else { return nil }
        if let existing = connections[serverId] {
            let sameRoute = existing.hasSameTransportIdentity(as: server.credentials)
            if sameRoute {
                existing.applyPersistedSameRouteCredentials(server.credentials)
            }
            if !forceReconfigure, sameRoute, existing.hasViableConfiguredTransport {
                #if DEBUG
                _onConnectionPreparedForTesting?(serverId, existing)
                #endif
                endInitialSetupRetry(serverId)
                return existing
            }
            if forceReconfigure || !sameRoute || !existing.hasViableConfiguredTransport {
                if existing.credentials == nil {
                    logger.info("Preparing transport for paired server")
                } else {
                    logger.warning("Reconfiguring paired server transport")
                }
                if !forceReconfigure {
                    existing.disconnectStream()
                    existing.disconnectAppEventStream()
                }
                existing.route.setDiscoveredLANEndpoint(initialLANEndpoint)
                guard await configureConnection(
                    existing,
                    credentials: server.credentials,
                    preservingPersistentStreams: forceReconfigure,
                    preparationID: preparationID
                ) else {
                    logger.error("Failed to prepare paired server transport")
                    noteInitialSetupFailure(existing, serverId: serverId, preparationID: preparationID)
                    return nil
                }
                guard isCurrentPreparation(preparationID, serverId: serverId),
                      connections[serverId] === existing else { return nil }
                await reconcileLANDiscoveredDuringTransportSetup(
                    connection: existing,
                    server: server,
                    initialEndpoint: initialLANEndpoint,
                    preparationID: preparationID
                )
                guard isCurrentPreparation(preparationID, serverId: serverId),
                      connections[serverId] === existing else { return nil }
                adoptLatestSameRouteCredentials(on: existing, serverId: serverId)
            }
            guard isCurrentPreparation(preparationID, serverId: serverId),
                  connections[serverId] === existing else { return nil }
            #if DEBUG
            _onConnectionPreparedForTesting?(serverId, existing)
            #endif
            endInitialSetupRetry(serverId)
            return existing
        }

        let connection = makeConnection()
        // Feed verified discovery into the HTTPS endpoint selection before initial configuration.
        connection.route.setDiscoveredLANEndpoint(initialLANEndpoint)
        guard await configureConnection(
            connection,
            credentials: server.credentials,
            preparationID: preparationID
        ) else {
            logger.error("Failed to configure connection for \(server.ownName, privacy: .public)")
            noteInitialSetupFailure(connection, serverId: serverId, preparationID: preparationID)
            return nil
        }
        guard isCurrentPreparation(preparationID, serverId: serverId) else { return nil }
        await reconcileLANDiscoveredDuringTransportSetup(
            connection: connection,
            server: server,
            initialEndpoint: initialLANEndpoint,
            preparationID: preparationID
        )
        guard isCurrentPreparation(preparationID, serverId: serverId) else { return nil }
        adoptLatestSameRouteCredentials(on: connection, serverId: serverId)
        initializeStores(for: connection, serverId: serverId)
        #if DEBUG
        _onConnectionPreparedForTesting?(serverId, connection)
        #endif
        connections[serverId] = connection
        if activeServerId == serverId {
            syncActiveUploadClient()
        }
        endInitialSetupRetry(serverId)
        logger.warning("Created ready connection for \(server.ownName, privacy: .public) (\(serverId.prefix(16), privacy: .public))")
        return connection
    }

    private func initialLANEndpoint(for server: PairedServer) async -> LANDiscoveredEndpoint? {
        let endpoint = bestLANEndpoint(forServerId: server.id)
        #if DEBUG
        if endpoint == nil, let testEndpoint = _initialLANEndpointForTesting {
            return await testEndpoint(server.id)
        }
        #endif
        guard endpoint == nil,
              NetworkPathTelemetry.allowsLAN(pathType: networkPathType()) || networkPathType() == "unknown",
              initialLANWaitCompleted.insert(server.id).inserted else { return endpoint }
        startLANDiscovery()
        return await lanDiscovery.waitForEndpoint(deadline: initialLANDiscoveryDeadline()) { [weak self] endpoints in
            self?.bestLANEndpoint(forServerId: server.id, candidates: endpoints)
        }
    }

    private static let maxLANReconcileIterations = 3

    private func reconcileLANDiscoveredDuringTransportSetup(
        connection: ServerConnection,
        server: PairedServer,
        initialEndpoint: LANDiscoveredEndpoint?,
        preparationID: UUID
    ) async {
        var reconciledEndpoint = initialEndpoint
        // Bounded: a flapping advertisement must not hold preparation open.
        // Later changes reach the stored connection through applyLANDiscovery.
        for _ in 0..<Self.maxLANReconcileIterations {
            let latestEndpoint = await initialLANEndpoint(for: server)
            guard isCurrentPreparation(preparationID, serverId: server.id) else { return }
            guard latestEndpoint != reconciledEndpoint else { return }

            // Bonjour can change again while an asynchronous transport setup
            // is in flight. Repeat after each transition to close that window.
            let transition = connection.route.setDiscoveredLANEndpoint(latestEndpoint)
            await transition?.value
            reconciledEndpoint = latestEndpoint
        }
        logger.warning("LAN discovery kept changing during transport setup; deferring to later updates")
    }

    /// A refresh during bootstrap can land in the store before `credentials`
    /// is committed on the connection. Adopt that snapshot without rebuilding.
    private func adoptLatestSameRouteCredentials(on connection: ServerConnection, serverId: String) {
        guard let latest = serverStore.server(for: serverId)?.credentials else { return }
        connection.applyPersistedSameRouteCredentials(latest)
    }

    /// A refresh belongs to a paired server and to the connection being
    /// prepared for it or already stored for it.
    private func isCurrentDeviceCredentialTarget(
        _ connection: ServerConnection,
        serverId: String,
        preparationID: UUID
    ) -> Bool {
        serverStore.server(for: serverId) != nil
            && (isCurrentPreparation(preparationID, serverId: serverId) || connections[serverId] === connection)
    }

    private func configureConnection(
        _ connection: ServerConnection,
        credentials: ServerCredentials,
        preservingPersistentStreams: Bool = false,
        preparationID: UUID
    ) async -> Bool {
        connection.route.networkPathType = networkPathType
        connection.route.prepareWireGuardProxy = { [wireGuardTunnels] profileId in
            try await wireGuardTunnels.prepare(profileId: profileId)
        }
        let deviceCredentialObserver: ServerConnectionDeviceCredentialObserver = { [weak self, weak connection] result in
            guard let self, let connection,
                  let serverId = credentials.normalizedServerFingerprint,
                  let expectedDeviceId = credentials.deviceCredential?.deviceId,
                  self.isCurrentDeviceCredentialTarget(connection, serverId: serverId, preparationID: preparationID)
            else { return }
            self.deviceCredentialRefreshSaver.submit(.init(
                serverId: serverId,
                expectedDeviceId: expectedDeviceId,
                result: result,
                isCurrent: { [weak self, weak connection] in
                    guard let self, let connection else { return false }
                    return self.isCurrentDeviceCredentialTarget(connection, serverId: serverId, preparationID: preparationID)
                },
                didSave: { [weak connection] merged in connection?.applyPersistedDeviceCredential(merged) }
            ))
        }
        let defaultBootstrap: ServerConnectionInfoBootstrap = { try await $0.serverInfo(bootstrapDeadline: $1) }
        let defaultAPIFactory: ServerConnectionAPIClientFactory = { APIClient(environment: $0, availabilityObserver: $1) }
        #if DEBUG
        let bootstrap = _serverInfoBootstrapForTesting ?? defaultBootstrap
        let apiFactory = _apiClientFactoryForTesting ?? defaultAPIFactory
        #else
        let bootstrap = defaultBootstrap
        let apiFactory = defaultAPIFactory
        #endif
        if preservingPersistentStreams {
            return await connection.route.reconfigureForExplicitRetry(
                credentials: credentials,
                apiClientFactory: apiFactory,
                serverInfoBootstrap: bootstrap,
                deviceCredentialDidChange: deviceCredentialObserver
            )
        }
        return await connection.route.configureForUse(
            credentials: credentials,
            apiClientFactory: apiFactory,
            serverInfoBootstrap: bootstrap,
            deviceCredentialDidChange: deviceCredentialObserver
        )
    }

    private func initializeStores(for connection: ServerConnection, serverId: String) {
        connection.listedServerName = { [serverStore] in serverStore.server(for: serverId)?.name }
        connection.attemptIsPlanned = { [weak self] in self?.attemptIsPlanned(for: serverId) == true }
        connection.sessionStore.switchServer(to: serverId)
        connection.askRequestStore.switchServer(to: serverId)
        connection.workspaceStore.switchServer(to: serverId)
        connection.serverResourceStore.switchServer(to: serverId)
        // The server's artwork belongs to it, not to a route: a cold launch draws
        // cached rows before its first API client exists.
        connection.prepareIconAssetCache(for: serverId)
        bindUploadClientObserver(for: connection, serverId: serverId)
    }

    private func bindUploadClientObserver(for connection: ServerConnection, serverId: String) {
        connection.onAPIClientChanged = { [weak self, weak connection] client in
            guard let self,
                  let connection,
                  self.activeServerId == serverId,
                  self.connections[serverId] === connection else { return }
            self.setUploadClient(client)
        }
    }

    private func syncActiveUploadClient() {
        setUploadClient(activeServerId.flatMap { connections[$0]?.apiClient })
    }

    func prepareInactiveConnectionsReady(excluding selectedServerId: String) async {
        for server in serverStore.servers where server.id != selectedServerId {
            _ = stagePairedServerConnection(server)
            _ = await ensureConnectionReady(for: server)
        }
    }

    // MARK: - Network Path Monitoring

    /// Start monitoring network interface changes.
    ///
    /// Detects WiFi→cellular, LAN→Tailscale, and other interface transitions
    /// that make the current WebSocket endpoint unreachable. On change, clears
    /// stale LAN endpoints and forces an immediate reconnect to the paired
    /// (Tailscale) address — prevents burning reconnect attempts against a
    /// dead LAN IP when walking out of WiFi range.
    func startNetworkPathMonitor() {
        guard pathMonitor == nil else { return }

        let monitor = NWPathMonitor()
        pathMonitor = monitor

        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.handleNetworkPathUpdate(path)
            }
        }

        let queue = DispatchQueue(label: Self.pathMonitorQueueLabel, qos: .utility)
        monitor.start(queue: queue)
    }

    // periphery:ignore - used by NetworkPathChangeTests via @testable import
    func stopNetworkPathMonitor() {
        pathMonitor?.pathUpdateHandler = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        pathChangeDebounceTask?.cancel()
        pathChangeDebounceTask = nil
        lastPathInterfaceSignature = nil
        lastPathWasSatisfied = nil
    }

    private func handleNetworkPathUpdate(_ path: NWPath) {
        NetworkPathTelemetry.note(path: path)
        lanDiscovery.reevaluateWaiters()
        handleNetworkPathState(
            signature: Self.interfaceSignature(path),
            isSatisfied: path.status == .satisfied
        )
    }

    private func handleNetworkPathState(signature: String, isSatisfied: Bool) {
        if isSatisfied { recordVerifiedLANDiscovery(lanDiscovery.endpoints) }
        // Skip the initial callback, but retain satisfaction independently of
        // interface identity. A transient unsatisfied path can recover with the
        // exact same interfaces and still requires a transport boundary.
        guard let previous = lastPathInterfaceSignature,
              let previousWasSatisfied = lastPathWasSatisfied else {
            lastPathInterfaceSignature = signature
            lastPathWasSatisfied = isSatisfied
            return
        }

        let isRecoveryBoundary = NetworkPathRecoveryDecision.isRecoveryBoundary(
            previousSignature: previous,
            previousWasSatisfied: previousWasSatisfied,
            nextSignature: signature,
            nextIsSatisfied: isSatisfied
        )
        lastPathInterfaceSignature = signature
        lastPathWasSatisfied = isSatisfied

        guard isSatisfied else {
            pathChangeDebounceTask?.cancel()
            pathChangeDebounceTask = nil
            if previousWasSatisfied || signature != previous {
                logger.warning("Network path unsatisfied (\(previous, privacy: .public) -> \(signature, privacy: .public))")
                ClientLog.info("Network", "Path unsatisfied", metadata: [
                    "from": previous,
                    "to": signature,
                ])
            }
            return
        }
        guard isRecoveryBoundary else { return }

        logger.warning("Network path changed: \(previous, privacy: .public) -> \(signature, privacy: .public)")
        ClientLog.info("Network", "Path changed", metadata: [
            "from": previous,
            "to": signature,
        ])

        // Debounce rapid interface bounces (WiFi association flicker)
        pathChangeDebounceTask?.cancel()
        pathChangeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.pathChangeDebounceDelay)
            guard !Task.isCancelled else { return }
            self?.applyNetworkPathChange()
        }
    }

    private func applyNetworkPathChange() {
        // 1. Force reconnect on all connections BEFORE restarting LAN discovery.
        //    handleNetworkPathChange captures `wasOnLAN` before clearing the
        //    endpoint, so order matters — call it before lanDiscovery.stop()
        //    which also clears endpoints via the onUpdate callback.
        for (serverId, connection) in connections {
            if connection.credentials == nil {
                // A paired shell can exist before its first transport succeeds.
                // A new interface/VPN is a recovery boundary for that setup too.
                Task { @MainActor [weak self] in
                    await self?.recoverUnconfiguredServerAfterBoundary(serverId)
                }
            } else {
                connection.handleNetworkPathChange()
            }
        }

        // 2. Restart LAN discovery on the new network interface.
        //    stop() publishes [] which clears LAN endpoints (already done above).
        //    start() begins a fresh Bonjour search on the current interface.
        lanDiscovery.stop()
        loggedLANDiscoveryServerIds.removeAll()
        pendingLANDiscoveryLatencies.removeAll()
        lanDiscovery.start()
    }

    /// The embedded Tailscale node's SOCKS route appeared, moved, or went away,
    /// or the learned MagicDNS suffix changed. Transports read
    /// `TunnelRoute` only when they build their URLSession, so rebuild
    /// every paired tailnet server that is not on LAN and whose route differs.
    /// A server still configured on the node's proxy counts as tailnet even
    /// when the suffix that put it there is gone: a Headscale name's route has
    /// no failover, so it must move back to the direct route.
    func handleTailnetRouteChange() async {
        let tailnetServers = serverStore.servers
            .filter {
                TunnelRoute.routes(host: $0.host)
                    || connections[$0.id]?.route.configuredTunnelRoute.provider == .tailnet
            }
        // A server mid-setup read the old route (or none). Its pass may fail
        // for that reason, so ask for one more pass after it ends.
        for server in tailnetServers where preparingServerIds.contains(server.id) {
            await recoverUnconfiguredServerAfterBoundary(server.id)
        }
        let serverIds = tailnetServers
            .filter { !preparingServerIds.contains($0.id) }
            .filter { connections[$0.id]?.route.needsTunnelRouteRebuild ?? true }
            .map(\.id)
        // Rebuild concurrently; one slow server must not delay the others.
        let retries = serverIds.map { serverId in
            Task { await retryServerConnection(serverId) }
        }
        for retry in retries { await retry.value }
    }

    // MARK: - WireGuard

    private func trackWireGuardChange(_ work: @escaping @MainActor () async -> Void) {
        let task = Task { @MainActor in await work() }
        #if DEBUG
        _wireGuardChangeHandlingForTesting = task
        #else
        _ = task
        #endif
    }

    /// A WireGuard tunnel's proxy appeared or went away. Rebuild the servers
    /// bound to it whose installed route is not the current one; a tailnet
    /// change never reaches them (`TunnelRoute.routes(host:)`).
    func handleWireGuardRouteChange(profileId: String) async {
        let bound = serverStore.servers.filter { $0.wireGuardProfileId == profileId }
        // A server mid-setup read the old route (or none): one more pass after it ends.
        for server in bound where preparingServerIds.contains(server.id) {
            await recoverUnconfiguredServerAfterBoundary(server.id)
        }
        await rebuildStaleWireGuardRoutes(bound.filter { !preparingServerIds.contains($0.id) })
    }

    /// Bindings changed (B2's server row, a profile deletion, a pairing, a
    /// removal). Tunnels nobody uses stop; a server whose route changed (its own
    /// binding, or that of a server at its host) reconnects on its new route.
    func handleWireGuardBindingsChange(reboundServerIds: [String]) async {
        stopUnusedWireGuardTunnels()
        let retries = reboundServerIds
            .filter { connections[$0] != nil && serverStore.server(for: $0) != nil }
            .map { serverId in Task { await retryServerConnection(serverId) } }
        for retry in retries { await retry.value }
    }

    private func stopUnusedWireGuardTunnels() {
        let bound = Set(serverStore.servers.compactMap(\.wireGuardProfileId))
        wireGuardTunnels.retain(profileIds: bound.union(pairingWireGuardProfileIds.keys))
    }

    /// Bound servers whose installed route no longer matches their tunnel (it
    /// stopped while the app was away, or moved) set up again, which starts it.
    private func rebuildStaleWireGuardRoutes(_ servers: [PairedServer]) async {
        let retries = servers
            .filter { $0.wireGuardProfileId != nil }
            .filter { connections[$0.id]?.route.needsTunnelRouteRebuild ?? false }
            .map { server in Task { await retryServerConnection(server.id) } }
        for retry in retries { await retry.value }
    }

    /// The person's choice when a new IP-literal pairing matches only a
    /// full-tunnel (`/0`) WireGuard configuration.
    enum FullTunnelPairingChoice: Equatable, Sendable {
        /// Bind the new server to the full-tunnel configuration and pair through it.
        case useTunnel
        /// Pair directly over the current network without a WireGuard binding.
        case pairDirectly
        /// Stop this pairing attempt before contacting the server.
        case cancel
    }

    /// Called when the only WireGuard match for a new IP-literal pairing is a
    /// full-tunnel (`/0`) configuration.
    typealias ConfirmFullTunnelPairing = @MainActor (_ profileName: String, _ host: String) async -> FullTunnelPairingChoice

    /// The WireGuard profile a pairing with `host` goes through, its tunnel
    /// started: a known server's own binding, else, for a server this device
    /// has not paired, the one profile whose AllowedIPs hold the address with
    /// the longest prefix. A `/0`-only match asks `confirmFullTunnel` first
    /// (binding on `.useTunnel`, going direct on `.pairDirectly`, and throwing
    /// `CancellationError` on `.cancel`). Only Tailscale same-user pairing,
    /// SSH computer setup (which pair tailnet or already-reachable hosts), and
    /// headless E2E launch omit `confirmFullTunnel`, where pairing directly is
    /// right. A tie binds none. Call `endWireGuardPairing` after.
    func beginWireGuardPairing(
        host: String,
        existing: PairedServer?,
        confirmFullTunnel: ConfirmFullTunnelPairing? = nil
    ) async throws -> String? {
        let profileId: String?
        if let existing {
            profileId = existing.wireGuardProfileId
        } else {
            if wireGuardProfiles.loadState != .loaded { wireGuardProfiles.load() }
            switch WireGuardTunnelController.pairingMatch(forHost: host, among: wireGuardProfiles.profiles) {
            case .none:
                profileId = nil
            case .profile(let id):
                profileId = id
            case .fullTunnel(let id, let name):
                if let confirmFullTunnel {
                    switch await confirmFullTunnel(name, host) {
                    case .useTunnel:
                        try Task.checkCancellation()
                        profileId = id
                    case .pairDirectly:
                        try Task.checkCancellation()
                        profileId = nil
                    case .cancel:
                        throw CancellationError()
                    }
                } else {
                    profileId = nil
                }
            case .ambiguous:
                ClientLog.info("Pairing", "Address is in more than one WireGuard configuration; pairing without WireGuard")
                profileId = nil
            }
        }
        guard let profileId else { return nil }
        ClientLog.info("Pairing", "Pairing through WireGuard", metadata: ["provider": "wireguard"])
        pairingWireGuardProfileIds[profileId, default: 0] += 1
        do {
            try await wireGuardTunnels.prepare(profileId: profileId)
        } catch {
            endWireGuardPairing(profileId: profileId)
            throw error
        }
        return profileId
    }

    func endWireGuardPairing(profileId: String) {
        if let count = pairingWireGuardProfileIds[profileId], count > 1 {
            pairingWireGuardProfileIds[profileId] = count - 1
        } else {
            pairingWireGuardProfileIds[profileId] = nil
        }
        stopUnusedWireGuardTunnels()
    }

    /// Build a signature from non-loopback interface types + names.
    ///
    /// Changes when interfaces appear/disappear (WiFi→cellular, VPN up/down).
    /// Does NOT change for same-interface roaming (AP handoff on same WiFi).
    nonisolated static func interfaceSignature(_ path: NWPath) -> String {
        let sig = path.availableInterfaces
            .filter { $0.type != .loopback }
            .map { Self.interfaceTypeLabel($0.type) + ":" + $0.name }
            .sorted()
            .joined(separator: ",")
        return sig.isEmpty ? "none" : sig
    }

    nonisolated private static func interfaceTypeLabel(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: return "wifi"
        case .cellular: return "cell"
        case .wiredEthernet: return "eth"
        case .loopback: return "lo"
        case .other: return "other"
        @unknown default: return "unknown"
        }
    }

    // MARK: - LAN Discovery

    func startLANDiscovery() {
        lanDiscovery.start()
    }

    private func recordVerifiedLANDiscovery(_ endpoints: [LANDiscoveredEndpoint]) {
        guard let started = lanDiscovery.browseStartedAt else { return }
        for server in serverStore.servers where !loggedLANDiscoveryServerIds.contains(server.id) {
            guard bestLANEndpoint(forServerId: server.id, candidates: endpoints, requiresLocalPath: false) != nil else {
                pendingLANDiscoveryLatencies.removeValue(forKey: server.id)
                continue
            }
            if pendingLANDiscoveryLatencies[server.id] == nil {
                pendingLANDiscoveryLatencies[server.id] = Double((ContinuousClock.now - started) / .milliseconds(1))
            }
            if NetworkPathTelemetry.allowsLAN(pathType: networkPathType()),
               let latency = pendingLANDiscoveryLatencies.removeValue(forKey: server.id) {
                loggedLANDiscoveryServerIds.insert(server.id)
                recordLANDiscoveryLatency(latency, networkPathType())
            }
        }
    }

    private func applyLANDiscovery(_ endpoints: [LANDiscoveredEndpoint]) {
        recordVerifiedLANDiscovery(endpoints)
        for server in serverStore.servers {
            let endpoint = bestLANEndpoint(forServerId: server.id, candidates: endpoints)
            if let conn = connections[server.id] {
                conn.route.setDiscoveredLANEndpoint(endpoint)
            }
        }
    }

#if DEBUG
    // periphery:ignore - used by OppiTests via @testable import
    func _applyLANDiscoveryForTesting(_ endpoints: [LANDiscoveredEndpoint]) async {
        for server in serverStore.servers {
            let endpoint = bestLANEndpoint(forServerId: server.id, candidates: endpoints)
            await connections[server.id]?.route.setDiscoveredLANEndpoint(endpoint)?.value
        }
    }

    // periphery:ignore - used by OppiTests via @testable import
    func _applyNetworkPathChangeForTesting() {
        applyNetworkPathChange()
    }
#endif

    private func bestLANEndpoint(
        forServerId serverId: String,
        candidates: [LANDiscoveredEndpoint]? = nil,
        requiresLocalPath: Bool = true
    ) -> LANDiscoveredEndpoint? {
        guard !requiresLocalPath || NetworkPathTelemetry.allowsLAN(pathType: networkPathType()),
              let server = serverStore.server(for: serverId) else {
            return nil
        }
        return LANEndpointSelection.bestEndpoint(
            serverId: server.id,
            credentials: server.credentials,
            among: candidates ?? lanDiscovery.endpoints
        )
    }

    #if DEBUG
    // periphery:ignore - deterministic NWPath state seam for recovery tests
    func _handleNetworkPathStateForTesting(signature: String, isSatisfied: Bool) {
        handleNetworkPathState(signature: signature, isSatisfied: isSatisfied)
    }
    #endif

    // MARK: - Server Switching

    /// Prepare and switch the focused server. The previous server remains active
    /// while an unprepared HTTPS endpoint starts, so navigation never receives a
    /// disconnected sentinel.
    @discardableResult
    func switchToServerReady(
        _ serverId: String,
        shouldActivate: @escaping @MainActor () -> Bool = { true }
    ) async -> Bool {
        guard let server = serverStore.server(for: serverId) else {
            logger.error("Cannot switch to unknown server \(serverId.prefix(16), privacy: .public)")
            return false
        }
        return await switchToServerReady(server, shouldActivate: shouldActivate)
    }

    @discardableResult
    func switchToServerReady(
        _ server: PairedServer,
        shouldActivate: @escaping @MainActor () -> Bool = { true }
    ) async -> Bool {
        guard serverStore.server(for: server.id) != nil else { return false }
        if server.id == activeServerId, let connection = connections[server.id],
           connection.hasSameTransportIdentity(as: server.credentials),
           connection.hasViableConfiguredTransport {
            guard shouldActivate() else { return false }
            connection.applyPersistedSameRouteCredentials(server.credentials)
            return true
        }
        guard shouldActivate() else { return false }
        // Claim only a real pending selection; completion order must not override request order.
        selectionRevision += 1
        let requestedRevision = selectionRevision
        return await PreparedServerActivation.run(
            prepare: {
                let connection = await self.ensureConnectionReady(for: server)
                guard connection !== self.disconnectedSentinel,
                      connection.apiClient != nil else {
                    return nil
                }
                return connection
            },
            shouldActivate: {
                self.serverStore.server(for: server.id) != nil
                    && self.selectionRevision == requestedRevision
                    && shouldActivate()
            },
            activate: { connection in
                self.activatePreparedConnection(connection, server: server)
            }
        )
    }

    private func activatePreparedConnection(_ connection: ServerConnection, server: PairedServer) {
        activeServerId = server.id
        selectionRevision += 1
        syncActiveUploadClient()
        logger.warning("Switched to server \(server.ownName, privacy: .public) (\(server.id.prefix(16), privacy: .public))")
    }

    // MARK: - API Clients

    func apiClient(for serverId: String) -> APIClient? {
        connections[serverId]?.apiClient
    }

    func apiClientReady(for serverId: String) async -> APIClient? {
        guard let server = serverStore.server(for: serverId) else { return nil }
        let connection = await ensureConnectionReady(for: server)
        guard connection !== disconnectedSentinel else { return nil }
        return connection.apiClient
    }

    // MARK: - Live Activity Experiment

    /// The Live Activity experiment changed, so every server's card setting did
    /// (`LiveActivitySettings`): cards now off end, cards on again start from each
    /// connection's sessions, and each connected server with push on is registered again,
    /// so it learns whether this phone shows its card. A server that is not connected
    /// learns at its next connection; until then the relay already refuses its card pushes.
    func liveActivityExperimentChanged() {
        LiveActivityManager.shared.allSettingsChanged()
        for connection in connections.values {
            connection.syncLiveActivityState()
            guard let api = connection.apiClient, let relay = connection.pushRelay else { continue }
            PushRegistration.shared.serverAdvertisesPush(
                api: api,
                serverId: connection.currentServerId,
                deviceId: connection.credentials?.deviceCredential?.deviceId,
                relay: relay
            )
        }
    }

    // MARK: - Server Lifecycle

    /// `keepsUnreached`: the server handed this credential out once, so the server stays paired unless it
    /// refused, and is tried again (`retryUnreached`).
    @discardableResult
    func addServerReady(
        _ server: PairedServer, switchTo: Bool = true, keepsUnreached: Bool = false
    ) async -> ServerPairingOutcome {
        if switchTo { selectionRevision += 1 }
        let requestedRevision = selectionRevision
        let previous = serverStore.server(for: server.id)
        do {
            try serverStore.persistServer(
                server,
                replacingStoredDeviceCredential: server.deviceCredential == nil && !server.token.isEmpty
            )
        } catch {
            logger.error("Failed to save the pairing with \(server.ownName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .notSaved
        }
        // Re-pair preserves local badge via ServerStore. Configure from
        // that canonical merged row, not the incoming automatic PairedServer.
        guard let canonical = serverStore.server(for: server.id) else { return .failed }
        let lifetime = serverLifetime(for: server.id)
        refusedSetups.remove(server.id)
        let connection = await ensureConnectionReady(for: canonical)
        guard serverLifetimes[server.id] == lifetime else { return .failed }
        let isReady = connection !== disconnectedSentinel
        guard isReady || (keepsUnreached && !refusedSetups.contains(server.id)) else {
            // Transport setup failed closed. Do not leave unusable replacement
            // credentials persisted; restore the prior pairing when this was a re-pair.
            // Removal or a newer re-pair may have replaced this row while
            // preparation was suspended; never resurrect/overwrite either.
            if serverStore.server(for: server.id) == canonical {
                if let previous {
                    // Restore the prior pairing, including a stored at_ that a
                    // failed dt_-only re-pair must not leave discarded.
                    serverStore.addOrUpdate(
                        previous,
                        replacingStoredDeviceCredential: previous.deviceCredential != nil
                            || !previous.token.isEmpty
                    )
                } else {
                    serverStore.remove(id: server.id)
                    deviceCredentialRefreshSaver.discard(serverId: server.id)
                    // This attempt may have started while a removal was
                    // shutting down, so that removal skipped its purge.
                    // Nothing for this id is paired now: purge and close.
                    await purgeLocalData(for: server.id, connection: nil)
                }
            }
            // A removed server's caches stay closed: this pairing never committed.
            return .failed
        }
        // The pairing committed with a working transport; its caches may be
        // written again. Doing this earlier would let a failed re-pair reopen
        // them for saves still in flight from before the removal.
        resumeCaches(for: server.id)
        // Its Agents and workspaces join Siri's phrases.
        AgentShortcutPhrases.shared.refresh()
        if !isReady { retryUnreached(canonical) }
        if switchTo {
            guard selectionRevision == requestedRevision,
                  serverStore.server(for: server.id) != nil else { return .pairedWithoutSelection }
            if isReady {
                activatePreparedConnection(connection, server: canonical)
            } else {
                activatePairedServerShell(canonical)
            }
            return .selected
        }
        return .pairedWithoutSelection
    }

    /// Tries a server that stays paired but was not reached. Its connection stays, since an open chat or
    /// file holds it, but forgets an older pairing: its own retry would present the old device, where the
    /// first-setup retry, for a connection without credentials, reads the saved one.
    private func retryUnreached(_ server: PairedServer) {
        guard serverStore.server(for: server.id) == server else { return }
        let connection = stagePairedServerConnection(server)
        if connection.credentials != nil, !connection.hasSameTransportIdentity(as: server.credentials) {
            connection.tearDownAfterTerminalFailure()
            connection.credentials = nil
        }
        if initialSetupRetries[server.id] == nil { initialSetupRetries[server.id] = InitialSetupRetry() }
        armInitialSetupRetry(server.id)
    }

    /// Starts a pairing attempt. Call before contacting the server and pass the
    /// result to `addEnrolledServer`.
    func beginPairingAttempt() -> UInt64 {
        lastPairingAttempt &+= 1
        return lastPairingAttempt
    }

    /// Saves a server this device enrolled with. An older attempt approved after a
    /// newer one never replaces the credential the newer attempt saved for the same
    /// server, and does not select the server once a newer attempt has saved. A newer
    /// attempt still in flight, or one that was cancelled or failed, holds nothing:
    /// it takes the selection when it saves. The checks and the claim run with no
    /// suspension before the store write. A failed save releases the claim, so it
    /// cannot block an older credential.
    func addEnrolledServer(_ server: PairedServer, attempt: UInt64) async -> ServerPairingOutcome {
        let priorClaim = savedPairingAttempt[server.id]
        if let priorClaim, priorClaim > attempt { return .pairedWithoutSelection }
        savedPairingAttempt[server.id] = attempt
        let newerSaved = (savedPairingAttempt.values.max() ?? 0) > attempt
        let outcome = await addServerReady(server, switchTo: !newerSaved, keepsUnreached: true)
        if !outcome.isPaired, savedPairingAttempt[server.id] == attempt {
            savedPairingAttempt[server.id] = priorClaim
        }
        return outcome
    }

    /// The person removes a server: this device signs out there first, while it still can, and is then
    /// forgotten here whether or not the server answered within `limit`. False when the sign-in may
    /// still be on the server.
    func signOutAndRemoveServer(id: String, limit: Duration = .seconds(2)) async -> Bool {
        let deviceId = serverStore.server(for: id)?.deviceCredential?.deviceId
        var signedOut = true
        if let deviceId {
            let (answers, answer) = AsyncStream.makeStream(of: Bool.self)
            let request = Task { answer.yield(await endOwnSignIn(deviceId, serverId: id)) }
            let deadline = Task {
                try? await Task.sleep(for: limit)
                answer.yield(false)
            }
            signedOut = false
            for await ended in answers {
                signedOut = ended
                break
            }
            // A request that comes late could end the sign-in of a pairing made after this.
            request.cancel()
            deadline.cancel()
        }
        // Paired again meanwhile: that pairing stays.
        guard serverStore.server(for: id)?.deviceCredential?.deviceId == deviceId else { return signedOut }
        await removeServer(id: id)
        return signedOut
    }

    /// Whether the server no longer takes this device's sign-in. One it refuses already is over.
    private func endOwnSignIn(_ deviceId: String, serverId: String) async -> Bool {
        if connections[serverId]?.devicePairing == .rejected { return true }
        guard let api = await apiClientReady(for: serverId), !Task.isCancelled else { return false }
        do {
            try await api.revokeAuthDevice(id: deviceId)
            return true
        } catch {
            logger.warning("This device's sign-in was not ended: \(error.localizedDescription, privacy: .public)")
            if case .server(status: 401, _) = error as? APIError { return true }
            return connections[serverId]?.devicePairing == .rejected
        }
    }

    /// Remove a server. Cleans up all associated data.
    func removeServer(id: String) async {
        // Revoke pending activation even when an inactive pairing is removed.
        selectionRevision += 1
        serverStore.remove(id: id)
        deviceCredentialRefreshSaver.discard(serverId: id)
        serverSettings[id] = nil
        let removedLifetime = UUID()
        serverLifetimes[id] = removedLifetime
        let removedConnection = await closeConnection(id)

        logger.warning("Removed server \(id.prefix(16), privacy: .public)")

        // If re-paired during shutdown, this removal no longer owns the row.
        guard serverLifetimes[id] == removedLifetime,
              serverStore.server(for: id) == nil else { return }
        // Device-local lock flags for the server, its workspaces, and sessions.
        ScopedLockService.shared.forgetServer(id)
        // A re-paired server asks again before content goes to its AI services.
        AISharingConsent.device.withdrawAll(serverId: id)
        PluginScreenKeptForm.forget(server: id)
        // Its Agents and workspaces leave Siri's phrases.
        AgentShortcutPhrases.shared.refresh()
        // End the server's card while this phone still drives it: once push is off below, no
        // server can end it, and it would show its last counts until iOS ends it hours later.
        // After the guard, so a re-pair during shutdown keeps its card setting.
        // The saved choice goes even while the Live Activity experiment hides it, so a
        // re-paired server starts with its card off.
        let cardWasOn = LiveActivitySettings.isEnabled(serverId: id)
        LiveActivitySettings.setEnabled(false, serverId: id)
        if cardWasOn { LiveActivityManager.shared.settingsChanged(serverId: id) }
        // Push keys and the relay permission for this server. A server this device signed out of
        // dropped the registration with the sign-in; any other forgets it when its relay
        // permission 410s.
        await PushRegistration.shared.disable(serverId: id, api: nil, relay: removedConnection?.pushRelay)
        PushDiscovery.forget(serverId: id)
        await purgeLocalData(for: id, connection: removedConnection)
        await leaveRemovedActiveServer(id)
    }

    /// Ends a server's connection work and takes its connection out of the pool:
    /// preparation, retries, its Live Voice call, and its streams. Returns the closed
    /// connection.
    private func closeConnection(_ id: String) async -> ServerConnection? {
        connectionPreparationTasks.removeValue(forKey: id)?.task.cancel()
        preparingServerIds.remove(id)
        retryPreparationAfterBoundaryServerIds.remove(id)
        endInitialSetupRetry(id)
        connections[id]?.route.endRebuildRetryForRemoval()
        // Remove identity before suspension so a re-pair cannot observe or reuse it.
        let removedConnection = connections.removeValue(forKey: id)
        removedConnection?.onAPIClientChanged = nil
        if id == activeServerId {
            setUploadClient(nil)
        }
        // The call holds the microphone on its own socket; with the server gone there is no
        // chat left to end it from.
        await liveVoiceCalls?.endCall(serverId: id)
        if let conn = removedConnection {
            conn.cancelListRefreshWork()
            conn.disconnectSession()
            conn.disconnectStream()
            conn.disconnectAppEventStream()
        }
        return removedConnection
    }

    /// A server that left the list was the active one: switch to the first remaining
    /// paired remote server, or to none.
    private func leaveRemovedActiveServer(_ id: String) async {
        guard id == activeServerId else { return }
        activeServerId = nil
        if let firstServer = serverStore.servers.first {
            _ = restoreActiveServer(firstServer.id)
            await prepareSelectedServerShell(for: firstServer)
        }
    }

    /// Delete this phone's cached copies of a removed server's data: in-memory
    /// stores, traces, session lists, workspaces, skills, the server's
    /// file-browser directory, and the HTTP response cache. User-authored drafts
    /// stay; their stores never delete unsaved work. The caches also refuse later
    /// writes for this id, so a refresh, trace save, or index fetch still in
    /// flight cannot recreate the data.
    private func purgeLocalData(for serverId: String, connection: ServerConnection?) async {
        // Close the caches before the first suspension, so a re-pair that
        // resumes them during the deletes below stays resumed.
        timelineCache.markRemoved(serverId)
        fileBrowserCache.markRemoved(serverId)
        // On-device dictation's copy of its Dictation Dictionary; reads still in flight store
        // none of it back until a pairing of this id commits (`resumeCaches`).
        DictationDictionaryCache.shared.forget(serverId: serverId)
        connection?.sessionStore.removeServer(serverId)
        seenStorage?.remove(serverId: serverId)
        connection?.workspaceStore.removeServer(serverId)
        await timelineCache.removeServer(serverId)
        await fileBrowserCache.removeServer(serverId)
        // The icons this device kept, so a removed server leaves none of its art
        // behind; pairing it again fetches them.
        IconAssetCache.DiskStore.removeBytes(for: serverId)
        // URLCache cannot remove by host. It holds only disposable copies, so clear all of it.
        LocalHTTPCache.clear()
    }

    /// A pairing of this id committed: its caches may be written again.
    private func resumeCaches(for serverId: String) {
        timelineCache.resumeServer(serverId)
        fileBrowserCache.resumeServer(serverId)
        DictationDictionaryCache.shared.resumeServer(serverId)
    }

    // MARK: - Multi-Server Refresh

    /// Retry setup for a shell that has never established a usable transport.
    /// Boundaries coalesce with an in-flight attempt and request one fresh pass
    /// afterward, while terminal integrity/auth failures remain user-controlled.
    func recoverUnconfiguredServerAfterBoundary(_ serverId: String) async {
        guard let connection = connections[serverId], connection.credentials == nil else {
            return
        }
        guard connection.route.canAutomaticallyRetryInitialTransport else { return }
        if connectionPreparationTasks[serverId] != nil {
            retryPreparationAfterBoundaryServerIds.insert(serverId)
            return
        }
        await refreshServer(serverId, force: true)
    }

    // MARK: - First-setup retry

    /// One server whose first setup failed retryably and has no transport yet.
    /// `attempt` counts the timer-driven retries already run; `task` is the
    /// pending wait, nil while the scene is inactive or while a retry runs.
    private struct InitialSetupRetry {
        var attempt = 0
        var task: Task<Void, Never>?
    }

    private var initialSetupRetries: [String: InitialSetupRetry] = [:]
    /// Servers whose last failed setup pass was refused. A first connection goes with its failed pass, so
    /// the pass records it here for the pairing that asked (`addServerReady`).
    private var refusedSetups: Set<String> = []
    /// Retries run only while the app's scene is active. Starts false; `OppiApp`
    /// reports each scene phase change.
    private var sceneIsActive = false

    /// A connection whose server wake window (`ServerWakeWindow`) follows the scene.
    private func makeConnection() -> ServerConnection {
        let connection = ServerConnection(seenStorage: seenStorage)
        connection.route.sceneIsActive = sceneIsActive
        return connection
    }

    /// The scene is active: resume the waits that going inactive stopped.
    func sceneDidBecomeActive() {
        sceneIsActive = true
        for connection in connections.values {
            connection.route.sceneIsActive = true
            // Backgrounding suspended every server's plugin screens stream. All resume here, before
            // the recovery waits for any server, and also one with no route yet: a stream left
            // suspended ignores the route's later commit, and its screens, on whichever server is
            // opened next, hear nothing until another foreground.
            connection.resumePluginScreenStream()
        }
        for serverId in initialSetupRetries.keys { armInitialSetupRetry(serverId) }
        // Tunnels stopped when the app closed its connections; bound servers
        // start theirs again by setting up.
        trackWireGuardChange { [weak self] in
            guard let self else { return }
            await self.rebuildStaleWireGuardRoutes(self.serverStore.servers.filter { !self.preparingServerIds.contains($0.id) })
        }
    }

    /// The scene is inactive or in the background: stop waiting. The retry keeps
    /// its place in the backoff and resumes when the scene is active again.
    func sceneDidResignActive() {
        sceneIsActive = false
        for connection in connections.values { connection.route.sceneIsActive = false }
        for serverId in initialSetupRetries.keys {
            initialSetupRetries[serverId]?.task?.cancel()
            initialSetupRetries[serverId]?.task = nil
        }
    }

    /// A setup pass for a shell with no transport ended without one. A failure
    /// waiting can clear (unreachable, timeout, 408, 5xx) arms the backoff; an
    /// answer like 401 or 404, or a terminal failure, does not. Boundaries still
    /// retry the former two through `recoverUnconfiguredServerAfterBoundary`.
    private func noteInitialSetupFailure(
        _ connection: ServerConnection,
        serverId: String,
        preparationID: UUID
    ) {
        // A superseded pass says nothing about the server; an established
        // connection's failed pass is retried by its route (`ServerRouteController`).
        guard isCurrentPreparation(preparationID, serverId: serverId) else { return }
        if connection.route.wasRefused { refusedSetups.insert(serverId) } else { refusedSetups.remove(serverId) }
        guard connection.credentials == nil else { return }
        guard connection.route.canRetryInitialTransportOnTimer else {
            endInitialSetupRetry(serverId)
            return
        }
        if initialSetupRetries[serverId] == nil { initialSetupRetries[serverId] = InitialSetupRetry() }
        armInitialSetupRetry(serverId)
    }

    private func armInitialSetupRetry(_ serverId: String) {
        guard sceneIsActive, let retry = initialSetupRetries[serverId], retry.task == nil else { return }
        let ladder = ServerRouteController.setupRetryDelay(attempt: retry.attempt)
        let delay = connections[serverId]?.route.wake.retryDelay(ladder)
            ?? min(ladder, ServerWakeWindow.foregroundRetryCap)
        initialSetupRetries[serverId]?.task = Task { @MainActor [weak self] in
            do { try await self?.initialSetupRetrySleep(delay) } catch { return }
            // A wait that ends as the scene goes inactive is stale: its entry
            // may already belong to the wait armed when the scene came back.
            guard !Task.isCancelled else { return }
            await self?.runInitialSetupRetry(serverId)
        }
    }

    private func runInitialSetupRetry(_ serverId: String) async {
        guard sceneIsActive, initialSetupRetries[serverId] != nil else { return }
        guard serverStore.server(for: serverId) != nil,
              connections[serverId]?.credentials == nil else {
            endInitialSetupRetry(serverId)
            return
        }
        initialSetupRetries[serverId]?.attempt += 1
        initialSetupRetries[serverId]?.task = nil
        // A failed pass arms the next wait from `ensureConnectionReady`.
        await refreshServer(serverId, force: true)
    }

    private func endInitialSetupRetry(_ serverId: String) {
        initialSetupRetries.removeValue(forKey: serverId)?.task?.cancel()
    }

    /// User-requested retry may re-attempt a terminal setup failure. Configured
    /// connections first run their normal transport-boundary recovery, then
    /// refresh cached projections against the selected lane.
    func retryServerConnection(_ serverId: String) async {
        guard let server = serverStore.server(for: serverId) else { return }
        let connection = await ensureConnectionReady(
            for: server,
            forceReconfigure: true
        )
        guard connection.credentials != nil, connection.apiClient != nil else {
            // HTTPS/WSS is not ready yet. Leave lastSyncFailed unchanged so a
            // later catalog/session request can still be the first failure.
            return
        }
        await refreshServer(serverId, force: true)
    }

    /// Refresh workspace + session data for one paired server.
    ///
    /// Server-scoped surfaces use this instead of waiting on every paired host.
    /// A slow or outdated inactive server must not delay the selected server's inbox.
    func refreshServer(_ serverId: String, force: Bool = true) async {
        guard let server = serverStore.server(for: serverId) else {
            logger.error("Cannot refresh unknown server \(serverId.prefix(16), privacy: .public)")
            return
        }

        let connection = await ensureConnectionReady(for: server)
        guard connection !== disconnectedSentinel, connection.apiClient != nil else {
            logger.error("Cannot refresh server without a configured API client")
            // Missing apiClient means the request was not attempted. Do not
            // treat transport preparation as a workspace/session sync failure.
            return
        }

        await connection.refreshWorkspaceAndSessionLists(force: force)
    }

    /// Refresh workspace + session data from ALL paired servers.
    ///
    /// Uses single-flight coalescing: concurrent callers share one refresh
    /// cycle. Prevents the double-refresh race between `OppiApp.reconnectOnLaunch`
    /// and inbox/root `.task` from overwriting freshness state.
    func refreshAllServers() async {
        if let inFlight = refreshAllTask {
            await inFlight.value
            return
        }

        let task = Task { @MainActor in
            #if DEBUG
            _onRefreshAllServersForTesting?()
            #endif
            await _refreshAllServersImpl()
        }
        refreshAllTask = task
        await task.value
        refreshAllTask = nil
    }

    private func _refreshAllServersImpl() async {
        for server in serverStore.servers {
            await refreshServer(server.id, force: true)
        }
    }

    /// Refresh non-focused servers (called on foreground recovery).
    /// The focused server is handled by `ServerConnection.reconnectIfNeeded()`.
    func refreshInactiveServers() async {
        for (serverId, connection) in connections where serverId != activeServerId {
            #if DEBUG
            _onRefreshInactiveServerForTesting?(serverId)
            #endif
            guard connection.apiClient != nil else { continue }
            // Backgrounding closed this server's app-event stream; only the active
            // server runs `reconnectIfNeeded`.
            // A stream reopened here reads the lists in its own handshake; one that never
            // stopped lost no events. Without a stream (not offered, or no route), nothing
            // else tells these lists the app returned.
            let streamReopened = connection.resumeAppEventStreamIfStopped()
            if !streamReopened {
                await connection.refreshWorkspaceAndSessionLists(force: !connection.appEventStreamAvailable)
            }
            await connection.refreshPairingApprovals()
        }
    }

    // MARK: - Cross-Server Queries

    // periphery:ignore - used by ConnectionCoordinatorTests via @testable import
    /// All sessions across all servers, ordered by last activity.
    var allSessions: [Session] {
        connections.values
            .flatMap { $0.sessionStore.listProjectionSessions }
            .sorted { $0.lastActivity > $1.lastActivity }
    }

    /// Whether any server has work whose live streams should remain eligible for
    /// the app's background keep-alive window.
    var hasActiveAgentTransport: Bool {
        BackgroundKeepAlive.hasActiveAgent(in: connections.values)
    }

    /// Whether any active playback still depends on live focused-session delivery.
    var hasActiveAudioTransportPlayback: Bool {
        connections.values.contains { $0.audioPlayer.hasActiveLiveTransportPlayback }
    }

    /// Closes every server's sockets and stops the WireGuard tunnels: iOS is
    /// about to suspend Oppi, and a suspended app's tunnel cannot run. The next
    /// foreground sets bound servers up again (`sceneDidBecomeActive`).
    func prepareAllForBackground() {
        for connection in connections.values {
            connection.prepareForBackground()
        }
        wireGuardTunnels.stopAll()
    }

    /// Test seam: replace generic `GET /sessions/:id` during deep-link resolve
    /// (`ConnectionCoordinator+SessionLookup.swift`).
    var _getSessionRecordForTesting: ((_ serverId: String, _ sessionId: String) async throws -> Session)?

    /// Get the connection for a specific server.
    func connection(for serverId: String) -> ServerConnection? {
        connections[serverId]
    }

    /// Whether the server's `/server/info` listed its feature switches: a server older than
    /// them has no `/server/features` to edit.
    func serverHasFeatureSwitches(_ serverId: String) -> Bool {
        connections[serverId]?.serverCapabilities?.features != nil
    }

    #if DEBUG
    /// Install a fixture connection as the focused server without dialing it.
    func installPreviewConnection(_ connection: ServerConnection, serverId: String) {
        connections[serverId] = connection
        activeServerId = serverId
    }
    #endif
}
