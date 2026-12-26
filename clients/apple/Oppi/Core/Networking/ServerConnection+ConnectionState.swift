import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "Connection")

// MARK: - Connection State, Route Host & Transport Lifecycle

extension ServerConnection {
    /// Work a route rebuild must never interrupt: a starting/busy/stopping
    /// session, a turn send that has not been acknowledged yet (the session is
    /// not `.busy` until `agentStart`), or a live dictation recording.
    var hasActiveWork: Bool {
        sessionStore.sessions.contains { $0.status == .starting || $0.status.isRunning }
            || !commands.pendingTurnSendsByRequestId.isEmpty
            || (activeDictationClient?.status ?? .disconnected) != .disconnected
    }

    var requiredSplitStreamCapabilitiesStatusForDiagnostics: String {
        if streamCapabilitiesRefreshFailed, streamCapabilitiesLoaded, missingRequiredSplitStreamCapabilities.isEmpty {
            return "ready:refreshFailed"
        }
        if streamCapabilitiesRefreshFailed {
            return "refreshFailed"
        }
        if !streamCapabilitiesLoaded {
            return "loading"
        }
        if missingRequiredSplitStreamCapabilities.isEmpty {
            return "ready"
        }
        return "missing:\(missingRequiredSplitStreamCapabilities.joined(separator: ","))"
    }

    var hasRequiredSplitStreamCapabilities: Bool {
        streamCapabilitiesLoaded
            && missingRequiredSplitStreamCapabilities.isEmpty
    }

    private func isUnsupportedSplitStreamStatus(_ statusCode: Int?) -> Bool {
        guard let statusCode else { return false }
        return statusCode == 404 || statusCode == 405 || statusCode == 426 || statusCode == 501
    }

    func disableSplitStreamsForUnsupportedEndpoint() {
        dictationStreamUnsupportedByEndpoint = true
        missingRequiredSplitStreamCapabilities = ServerInfo.Capabilities.requiredSplitStreamCapabilityNames
        streamCapabilitiesRefreshFailed = false
        clearFocusedSessionStreamEndpoint()
        if let selection = endpointSelection {
            wsClient?.setPreferredEndpoint(selection)
        }
        wsClient?.setStreamURL(nil)
    }

    func focusedSessionStreamEndpointIsUnsupported() -> Bool {
        focusedStreamBinder.isBound
            && isUnsupportedSplitStreamStatus(wsClient?.lastHTTPStatusCode)
    }

    // periphery:ignore - used by ServerConnectionTests via @testable import
    /// Derived focused-session stream state. Server badges use `availability`
    /// and `serverHealth(forServer:)`.
    var isConnected: Bool {
        wsClient?.status == .connected
    }

    func serverHealth(forServer serverId: String? = nil) -> ServerHealth {
        let resolvedServerId = serverId ?? currentServerId ?? workspaceStore.activeServerId ?? ""
        let workspaceCatalog = workspaceStore.workspacesByServer[resolvedServerId] ?? []
        return ServerHealth.derive(
            freshnessState: workspaceStore.freshnessState(forServer: resolvedServerId),
            freshnessLabel: workspaceStore.freshnessLabel(forServer: resolvedServerId),
            transportStates: [
                focusedSessionTransportState(),
                appEventStreamTransportState,
            ],
            hasCachedCatalog: !workspaceCatalog.isEmpty
        )
    }

    private func focusedSessionTransportState() -> ServerHealth.TransportState {
        if route.isTransportDemoting {
            return .connecting
        }
        switch wsClient?.status {
        case .connected:
            return .connected
        case .connecting, .reconnecting:
            return .connecting
        case .disconnected, nil:
            return .disconnected
        }
    }

    // MARK: - Setup

    /// Update the in-memory device-credential snapshot for the same device ID.
    /// Does not disconnect, reconfigure, bump generations, or replace sessions.
    @discardableResult
    func applyPersistedDeviceCredential(_ credential: DeviceCredential) -> Bool {
        guard let current = credentials,
              let existing = current.deviceCredential,
              existing.deviceId == credential.deviceId else {
            return false
        }
        if existing != credential {
            credentials = current.withDeviceCredential(credential)
        }
        return true
    }

    /// Adopt the complete incoming snapshot when the HTTPS/WSS route is unchanged.
    @discardableResult
    func applyPersistedSameRouteCredentials(_ incoming: ServerCredentials) -> Bool {
        guard hasSameTransportIdentity(as: incoming) else { return false }
        if credentials != incoming {
            credentials = incoming
        }
        return true
    }

    func hasSameTransportIdentity(as incoming: ServerCredentials) -> Bool {
        credentials?.transportIdentity == incoming.transportIdentity
    }

    /// Configured HTTPS/WSS clients and a selected endpoint. A disconnected
    /// socket can still be reused; a missing client or endpoint cannot.
    var hasViableConfiguredTransport: Bool {
        credentials != nil && apiClient != nil && wsClient != nil && endpointSelection != nil
    }

    /// The one answer to "is this server connected?": a committed route's API
    /// client means connected; without one, whether a client is on its way by
    /// itself, which is what a failed page may promise.
    var availability: ConnectionAvailability {
        // A refused pairing outranks every transport answer: retrying the route
        // cannot help until this device pairs again, so no screen calls it offline.
        if devicePairing == .rejected { return .unpaired(serverName: unpairedServerName) }
        // A committed route installs its API client; until it is torn down the
        // server can be reached, whatever the saved catalog's age.
        if apiClient != nil { return .connected }
        // A terminal answer stops every automatic fallback: only configuring the
        // route again brings its client back.
        if route.hasFailedClosed { return .offline }
        if let failure = route.wireGuardFailure { return .wireGuardUnavailable(failure) }
        // The server stopped answering in the foreground a moment ago: its retry is seconds away.
        if route.wake.showsWaking { return .waking(serverName: unpairedServerName) }
        // A failed attempt is offline until one gets through: a timer that tries again every few
        // seconds must not promise a connection for ever.
        if route.hasFailed { return .offline }
        return route.isTransportDemoting || route.isConfiguringTransport ? .reconnecting : .offline
    }

    /// The server stopped answering a few seconds ago while the app is in front
    /// (`ServerWakeWindow.showsWaking`): screens that hold saved data say they
    /// are connecting to it. A refused pairing or a terminal answer is never waking.
    var isWakingServer: Bool {
        if case .waking = availability { return true }
        return false
    }

    /// What a chat says while its server doesn't answer: only once an attempt failed, so nothing while the
    /// app starts to connect, and no blinking as later attempts come and go.
    var unreachedNotice: String? {
        switch availability {
        case .connected, .unpaired: nil
        case .waking(let serverName): ConnectionAvailability.wakingTitle(serverName: serverName)
        case .offline, .reconnecting, .wireGuardUnavailable:
            route.hasFailed ? String(localized: "\(unpairedServerName) can\u{2019}t be reached. What you write stays here.") : nil
        }
    }

    /// The server is away and nothing says otherwise yet: an attempt failed, none runs and none is
    /// planned, or contact was lost with a client in hand. A first attempt still to come leaves it
    /// false, so a fresh start shows no early "offline", as do the seconds a server gets to wake.
    var isUnreached: Bool {
        switch availability {
        case .connected: contact.isLost && wsClient?.status != .connected
        case .waking, .reconnecting: false
        case .unpaired, .wireGuardUnavailable: true
        case .offline: route.hasFailed || !attemptIsPlanned()
        }
    }

    /// Why a list screen has no API client: connecting while the first attempt is still to come,
    /// else `availability.unavailableTitle`.
    var noClientTitle: String {
        availability == .offline && !isUnreached
            ? String(localized: "Connecting to the server…")
            : availability.unavailableTitle
    }

    var isFocusedSessionStreamRecovering: Bool {
        focusedStreamBinder.isRecovering(focusedSessionId: focusedSessionId)
    }

    func setFocusedSessionStreamRecovering(_ recovering: Bool, sessionId: String) {
        focusedStreamBinder.setRecovering(recovering, sessionId: sessionId, focusedSessionId: focusedSessionId)
    }

    private func attachHTTPAuthSession(to client: APIClient, credentials: ServerCredentials) {
        httpAuthSession = nil
        authSessionAttachment = nil
        attachedDeviceId = nil
        pairingServerName = credentials.name
        guard let credential = credentials.deviceCredential else { return }
        attachedDeviceId = credential.deviceId
        // Pairing again replaces the credential. The same device's retry cannot:
        // only a refresh the server accepts clears the refusal (`onRefresh`).
        if let rejectedDeviceId, rejectedDeviceId != credential.deviceId {
            clearDevicePairingRejection()
        }
        let attachment = AuthSessionAttachment()
        do {
            let session = DeviceAuthSession(
                credential: credential,
                key: try loadDeviceKey(),
                transport: client,
                // The session lives on this connection (`httpAuthSession`, and the client's
                // auth box): its callbacks hold the connection weakly, or neither is freed.
                onRefresh: { [weak self] result in
                    Task { @MainActor in
                        guard let self, self.authSessionAttachment === attachment else { return }
                        self.clearDevicePairingRejection()
                        self.route.deviceCredentialDidChange?(result)
                    }
                },
                onRejected: { [weak self] code in
                    Task { @MainActor in
                        guard let self, self.authSessionAttachment === attachment else { return }
                        self.devicePairingWasRejected(code: code)
                    }
                }
            )
            httpAuthSession = session
            authSessionAttachment = attachment
            client.attachAuthSession(session)
        } catch {
            logger.error("Device-key setup failed; HTTPS auth will fail closed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The server's name where it can't be used now: as the app lists the paired server; without a list,
    /// the committed route's, or the one the attempt in flight is for.
    var unpairedServerName: String { listedServerName() ?? credentials?.name ?? pairingServerName ?? "" }

    /// The server's name as the app shows it. `connectedServerName` is the name the server gives
    /// itself, for words about its software; it stands in only while the app lists no such server.
    var shownServerName: String? { listedServerName() ?? connectedServerName }

    /// The server the unpaired state's Pair Again opens: the committed route's, or,
    /// when a refusal came before any route committed (a cold launch), the server
    /// whose stores the coordinator bound this connection to.
    var unpairedServerId: String? { currentServerId ?? workspaceStore.activeServerId }

    /// The server refused this device's pairing (`DeviceAuthError.pairingRefused`):
    /// every screen shows the unpaired state and nothing retries behind its back.
    func devicePairingWasRejected(code: String) {
        guard devicePairing == .paired else { return }
        devicePairing = .rejected
        rejectedCode = code
        rejectedDeviceId = attachedDeviceId
        logger.error("Device pairing refused by the server; pairing again is the only way back (\(code, privacy: .public))")
        // Every retry of this route would be refused the same way: stop them.
        route.invalidateTransportAfterTerminalFailure(DeviceAuthError.pairingRefused(code: code))
    }

    private func clearDevicePairingRejection() {
        devicePairing = .paired
        rejectedCode = nil
        rejectedDeviceId = nil
    }

    private func resetTransportState(
        credentials: ServerCredentials,
        endpointSelection: EndpointSelection?,
        transportPath: ConnectionTransportPath
    ) {
        disconnectAppEventStream()
        // A new route to the same server resumes its stream; another server's lists are read whole.
        if credentials.normalizedServerFingerprint != currentServerId {
            appEventStreamCoordinator.forgetResumePoint()
        }
        capabilitiesRefresh.cancel()
        voiceBackendFollowUpTask?.cancel()
        voiceBackendFollowUpTask = nil
        workspaceGitSummaryRefreshTasks.values.forEach { $0.cancel() }
        workspaceGitSummaryRefreshTasks.removeAll()
        workspaceGitSummaryRefreshGeneration.removeAll()
        streamCapabilitiesGeneration &+= 1

        self.credentials = credentials
        self.currentServerId = credentials.normalizedServerFingerprint
        if let serverId = credentials.normalizedServerFingerprint {
            prepareIconAssetCache(for: serverId)
        }
        // Bind the catalog stores before the app-event stream starts: its
        // events refresh the catalog, which is cached per server only.
        if let serverId = credentials.normalizedServerFingerprint {
            self.workspaceStore.switchServer(to: serverId)
            self.serverResourceStore.switchServer(to: serverId)
        }
        self.endpointSelection = endpointSelection
        self.connectedServerName = nil
        self.connectedServerVersion = nil
        self.serverCapabilities = nil
        self.voiceBackends = nil
        self.dictationStreamUnsupportedByEndpoint = false
        self.appEventStreamTransportState = .disconnected
        self.missingRequiredSplitStreamCapabilities = []
        self.streamCapabilitiesLoaded = false
        self.streamCapabilitiesRefreshFailed = false
        self.clearFocusedSessionStreamEndpoint()
        self.lockAncestorState.forgetAnswers()
        self.transportPath = transportPath
    }

    /// Invalidate in-flight session-list and workspace-catalog refreshes so a
    /// late result is neither applied nor written to the cache.
    func cancelListRefreshWork() {
        listRefreshGeneration &+= 1
        sessionListRefreshTask?.cancel()
        sessionListRefreshTask = nil
        workspaceCatalogRefreshTask?.cancel()
        workspaceCatalogRefreshTask = nil
        lockAncestorState.task?.cancel()
        lockAncestorState.task = nil
    }

    /// One cache per server, created as soon as the connection knows which server
    /// it is and kept across every route rebuild. Its fetch reads the client
    /// installed at the moment it asks, so a route change neither drops the
    /// decoded tier nor points a later fetch at the old route, and a fetch made
    /// for a server this connection no longer is throws instead of asking that
    /// other server.
    func prepareIconAssetCache(for serverId: String) {
        guard iconAssetCacheServerId != serverId else { return }
        iconAssetCacheServerId = serverId
        iconAssetCache = IconAssetCache(
            fetch: { [weak self] assetId in
                guard let self else { throw CancellationError() }
                return try await self.fetchIconAsset(assetId, for: serverId)
            },
            disk: IconAssetCache.DiskStore(serverId: serverId)
        )
    }

    /// The client installed when the cache asks, not the one it had when the
    /// cache was made: a route change points later fetches at the new route, and
    /// a cache whose server is no longer this connection's asks nobody.
    nonisolated private func fetchIconAsset(_ assetId: String, for serverId: String) async throws -> Data {
        guard await currentServerId == serverId else { throw CancellationError() }
        guard let client = await apiClient else {
            // No route yet: asking again after one installs can draw it.
            throw APIError.server(status: 503, message: "No route to the server")
        }
        return try await client.fetchIconAsset(assetId: assetId)
    }

    private func makeClientEnvironment(
        selection: EndpointSelection,
        credentials: ServerCredentials,
        tlsCertFingerprint: String? = nil
    ) -> OppiClientEnvironment {
        OppiClientEnvironment(
            baseURL: selection.baseURL,
            bearerToken: credentials.effectiveAccessToken,
            pinnedCertificateFingerprint: tlsCertFingerprint ?? credentials.normalizedTLSCertFingerprint,
            tlsServerName: selection.tlsServerName,
            processOwnership: .clientOnly
        )
    }

    // MARK: - Network Path Change

    /// Handle a network interface change (WiFi→cellular, LAN→Tailscale).
    ///
    /// Called by `ConnectionCoordinator` when `NWPathMonitor` detects the
    /// device changed networks. Clears the stale LAN endpoint (falls back
    /// to paired/Tailscale) and forces a WebSocket reconnect when needed.
    ///
    /// Without this, the WS would burn all reconnect attempts against the
    /// dead LAN IP, then fully disconnect — requiring an app restart.
    func handleNetworkPathChange() {
        let wasOnLAN = transportPath == .lan
        guard route.beginNetworkPathChange() else { return }

        if wasOnLAN {
            // LAN is tied to this network context. Stop burning reconnect
            // attempts against the dead private IP immediately, then start one
            // fresh HTTPS selection pass. Stream rebind happens
            // inside reconfigureForExplicitRetry once the next route commits.
            route.demoteLANAfterPathChange {
                streamConsumptionTask?.cancel()
                streamConsumptionTask = nil
                if let wsClient {
                    wsClient.cancelReconnectBackoff()
                    wsClient.disconnect()
                }
            }
            return
        }

        if apiClient == nil {
            Task { @MainActor [weak self] in
                await self?.route.reevaluateNetworkEndpointAtBoundary()
            }
            return
        }

        guard let wsClient else { return }

        let statusBeforePathChange = wsClient.status

        let shouldReconnect: Bool
        switch statusBeforePathChange {
        case .reconnecting:
            // Stale backoff accumulated against the old LAN IP.
            // Cancel and reconnect immediately with the new endpoint.
            wsClient.cancelReconnectBackoff()
            shouldReconnect = true

        case .disconnected:
            // Dead — try to reconnect with the updated endpoint.
            shouldReconnect = true

        default:
            // Connected over a non-LAN route, or still connecting — leave it.
            // Tailscale handles network mobility internally. A socket that was
            // on the LAN never reaches here: the `wasOnLAN` branch above
            // demotes the route and drops that socket at once.
            shouldReconnect = false
        }

        guard shouldReconnect else { return }

        var pathChangeMetadata: [String: String] = [
            "wsStatus": String(describing: statusBeforePathChange),
            "hasFocusedSession": focusedSessionId == nil ? "false" : "true",
        ]
        pathChangeMetadata.merge(diagnosticEndpointMetadata(endpointSelection?.baseURL, prefix: "api")) { current, _ in current }
        pathChangeMetadata.merge(diagnosticEndpointMetadata(focusedStreamBinder.streamURL, prefix: "stream")) { current, _ in current }
        ClientLog.info("Network", "Force stream reconnect after path change", metadata: pathChangeMetadata)

        // Tear down old WS + consumption task. Per-session continuations
        // are preserved; the active endpoint will be reopened below.
        // Drop parks from the dying socket so attach does not replay two
        // bootstrap generations after a path-change reconnect.
        streamConsumptionTask?.cancel()
        streamConsumptionTask = nil
        focusedStreamBinder.dropAllParkedFrames()
        wsClient.disconnect()

        refreshPreparedFocusedSessionEndpointAfterEndpointChange()

        // Reconnect with the updated (Tailscale) endpoint.
        connectStream()
        // A stream on its first attempt is already on the current route: the foreground
        // that reopened it also found the focused socket closed, and the path report that
        // follows a wake must not drop it for an identical second attempt.
        if appEventStreamAvailable, !appEventStreamCoordinator.isOpeningFirstAttempt {
            disconnectAppEventStream()
            startAppEventStreamIfAvailable()
        }
    }

    // MARK: - Stream Capabilities & Background Lifecycle

    /// Single-flight `/server/info` load (`capabilitiesRefresh`): a caller that joins a load in
    /// flight makes it read once more when it ends and waits for that, and a read that a feature
    /// switch saved here overtook is not applied. `schedulesVoiceBackendFollowUp` applies to a
    /// load this call starts.
    func refreshStreamCapabilities(schedulesVoiceBackendFollowUp: Bool = true) async {
        guard let apiClient else { return }
        let generation = streamCapabilitiesGeneration
        await capabilitiesRefresh.refresh(
            read: { try await apiClient.serverInfo() },
            apply: { [weak self] info in
                guard let self, self.streamCapabilitiesGeneration == generation else { return }
                // Capabilities are loaded whenever a client is installed (setup reads
                // /server/info first), so a reload leaves a running app-event stream
                // alone; foreground recovery restarts a stopped one.
                self.applyStreamCapabilities(info)
                if schedulesVoiceBackendFollowUp {
                    self.scheduleVoiceBackendFollowUpIfNeeded(info.voiceBackends)
                }
            },
            failed: { [weak self] error in
                guard let self, self.streamCapabilitiesGeneration == generation else { return }
                // A transient failure keeps the snapshot setup loaded.
                self.streamCapabilitiesRefreshFailed = true

                var metadata = ClientLog.networkErrorMetadata(error)
                metadata["hadLoadedCapabilities"] = "true"
                metadata["capabilityStatus"] = self.requiredSplitStreamCapabilitiesStatusForDiagnostics
                metadata["transport"] = self.transportPath.rawValue
                let apiBaseURL = apiClient.baseURL
                metadata.merge(self.diagnosticEndpointMetadata(apiBaseURL, prefix: "api")) { current, _ in current }
                ClientLog.warning("Network", "Stream capability refresh failed", metadata: metadata)
            }
        )
    }

    /// A `/server/info` load that starts now, never one joined: a read already out may be
    /// held by a server that was asleep when it went, and fail only at its timeout.
    func restartStreamCapabilitiesRefresh() async {
        capabilitiesRefresh.cancel()
        await refreshStreamCapabilities()
    }

    static let voiceBackendFollowUpDelay: Duration = .seconds(2)

    /// `/server/info` never waits for a voice backend probe: a read that finds a backend
    /// `checking` or `unreachable` may only have started one (1.5 s timeout on the server).
    /// Read once more after it settles, so a backend that came back shows its features on
    /// this foreground rather than the next. The follow-up read schedules nothing, so a
    /// backend that stays down costs one extra request, never a loop.
    private func scheduleVoiceBackendFollowUpIfNeeded(_ backends: [ServerInfo.VoiceBackend]?) {
        guard voiceBackendFollowUpTask == nil,
              backends?.contains(where: { $0.health == .checking || $0.health == .unreachable }) == true
        else { return }
        let generation = streamCapabilitiesGeneration
        let delay = _voiceBackendFollowUpDelayForTesting ?? Self.voiceBackendFollowUpDelay
        voiceBackendFollowUpTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            // A transport reset cancels this task and bumps the generation.
            guard let self, !Task.isCancelled, self.streamCapabilitiesGeneration == generation else {
                return
            }
            self.voiceBackendFollowUpTask = nil
            await self.refreshStreamCapabilities(schedulesVoiceBackendFollowUp: false)
        }
    }

    func noteServerVersionAfterUpdate(_ version: String) {
        connectedServerVersion = version
    }

    /// The Durable Sessions setting as the server stored it. The server applies a save at
    /// once, so the loaded capabilities follow it until the next `/server/info` read.
    func noteDurableSessionsAvailable(_ available: Bool) {
        serverCapabilities?.noteDurableSessions(available)
    }

    /// A feature switch as the server stored it (Server Settings). The server applies
    /// a save at once, so the loaded capabilities follow it until the next `/server/info` read.
    func noteFeature(_ feature: ServerFeature, on: Bool) {
        capabilitiesRefresh.noteLocalChange()
        guard var capabilities = serverCapabilities else { return }
        capabilities.features = (capabilities.features ?? [:]).merging([feature.rawValue: on]) { $1 }
        serverCapabilities = capabilities
    }

    private func applyStreamCapabilities(_ info: ServerInfo) {
        let serverName = info.name.trimmingCharacters(in: .whitespacesAndNewlines)
        connectedServerName = serverName.isEmpty ? nil : serverName
        connectedServerVersion = info.version
        let tookDiagnostics = takesDiagnostics
        let capabilities = info.appCapabilities
        let previousRelay = pushRelay
        let offeredRenderPreview = offersRenderPreview
        serverCapabilities = capabilities
        if let currentServerId {
            SharedConstants.noteServerHasPlaces(hasPlaces, id: currentServerId)
            NamedPaths.shared.connected(to: currentServerId)
        }
        // A server upgraded under a running app: its stream is up, so declare the app now.
        if !offeredRenderPreview, offersRenderPreview, let currentServerId {
            RenderPreviewController.shared.streamConnected(serverId: currentServerId)
        }
        voiceBackends = info.voiceBackends
        serverWarnings = info.warnings ?? []
        dictationStreamUnsupportedByEndpoint = false
        // Only a server that pushes, and that the user opted in for, gets this device's push
        // key, once per configuration. Otherwise the app never registers with APNs or the
        // relay, and never asks for notification permission.
        if let pushRelay, pushRelay != previousRelay, let apiClient {
            PushRegistration.shared.serverAdvertisesPush(
                api: apiClient,
                serverId: currentServerId,
                deviceId: credentials?.deviceCredential?.deviceId,
                relay: pushRelay
            )
        }
        missingRequiredSplitStreamCapabilities = ServerInfo.Capabilities
            .missingRequiredSplitStreamCapabilities(in: capabilities)
        streamCapabilitiesRefreshFailed = false
        streamCapabilitiesLoaded = true
        if takesDiagnostics != tookDiagnostics { onAPIClientChanged?(apiClient) }
        followLockedProjects()
    }

    /// Close this server's live sockets before iOS suspends the app. Foreground recovery
    /// reopens the focused stream (`connectStream`), the app-event stream
    /// (`resumeAppEventStreamIfStopped`) and the plugin screens' stream (`resumePluginScreenStream`).
    func prepareForBackground() {
        wsClient?.prepareForBackground()
        disconnectAppEventStream()
        PluginScreenStream.existing(for: self)?.prepareForBackground()
    }

    /// Reopens the plugin screens' stream for the screens still watching, if backgrounding closed it.
    func resumePluginScreenStream() {
        PluginScreenStream.existing(for: self)?.resume()
    }

    /// Reopens the app-event stream when it is not running. Returns whether this call started
    /// one: its handshake then reads the lists (`refreshAfterAppEventConnection`), so the
    /// caller has nothing left to refresh.
    @discardableResult
    func resumeAppEventStreamIfStopped() -> Bool {
        guard appEventStreamAvailable, !appEventStreamCoordinator.isRunning else { return false }
        startAppEventStreamIfAvailable()
        return appEventStreamTransportState == .connecting
    }

    // MARK: - App Event Stream Transport

    func startAppEventStreamIfAvailable() {
        guard appEventStreamAvailable,
              let selection = endpointSelection,
              let credentials,
              let streamURL = makeAppEventStreamURL(selection: selection) else {
            appEventStreamTransportState = .disconnected
            return
        }

        appEventStreamTransportState = .connecting
        watchContact()

        #if DEBUG
        if let startAppEventStreamForTesting = _startAppEventStreamForTesting {
            startAppEventStreamForTesting(streamURL)
            return
        }
        #endif

        let clientGeneration = route.persistentStreamGeneration
        let session = httpAuthSession
        let currentTokenProvider: (@Sendable () async throws -> String)?
        let refreshTokenProvider: (@Sendable () async throws -> String)?
        if let session {
            currentTokenProvider = { try await session.currentAccessToken() }
            refreshTokenProvider = { try await session.refreshAccessToken() }
        } else {
            currentTokenProvider = nil
            refreshTokenProvider = nil
        }
        #if DEBUG
        let webSocketFactory = _appEventWebSocketFactoryForTesting
        #else
        let webSocketFactory: ((URLRequest) -> PersistentWebSocketTransport)? = nil
        #endif
        let resumePoint: (@MainActor () -> AppEventResumePoint?)?
        if appEventResumeAvailable {
            resumePoint = { [weak coordinator = appEventStreamCoordinator] in coordinator?.resumePoint }
        } else {
            resumePoint = nil
        }
        let client = AppEventStreamClient(
            url: streamURL,
            token: credentials.effectiveAccessToken,
            tlsCertFingerprint: credentials.normalizedTLSCertFingerprint,
            tlsServerName: selection.tlsServerName,
            transportPath: selection.transportPath,
            tunnelRoute: route.configuredTunnelRoute,
            diagnosticRemoteIdentity: nil,
            leftoverExpiresAtMs: credentials.deviceCredential?.expiresAt,
            currentTokenProvider: currentTokenProvider,
            refreshTokenProvider: refreshTokenProvider,
            authRenewer: .forSession(httpAuthSession, streamRole: "app_event_stream"),
            resumePoint: resumePoint,
            reconnectDelay: { [wake = route.wake] in
                wake.retryDelay(seconds: WebSocketRecoveryPolicy.reconnectDelay(attempt: $0))
            },
            webSocketFactory: webSocketFactory
        )
        client.onReconnecting = { [weak self, weak client] unanswered in
            guard let self, let client, self.appEventStreamCoordinator.isCurrentClient(client) else { return }
            self.watchContact(unanswered: unanswered)
        }
        client.onTransportHealthFailure = { @MainActor [weak self, weak client] failure in
            guard let self,
                  let client,
                  self.appEventStreamCoordinator.isCurrentClient(client) else { return }
            await self.route.handlePersistentStreamHealthFailure(
                failure,
                expectedGeneration: clientGeneration
            )
        }
        appEventStreamCoordinator.start(
            connection: self,
            client: client,
            streamURL: streamURL
        )
    }

    /// The app-event stream is down: finds out whether the server is (`ServerContactWatch`).
    private func watchContact(unanswered: Bool = false) {
        contact.streamDropped(unanswered: unanswered) { [weak self] in
            guard let self, let selection = endpointSelection, let credentials else { return true }
            return await route.automaticRouteReachabilityProbe(selection, credentials, route.configuredTunnelRoute)
        }
    }

    func disconnectAppEventStream() {
        contact.stop()
        appEventListRepair.streamStopped()
        appEventStreamConnectedAt = nil
        appEventStreamCoordinator.disconnect()
        appEventStreamTransportState = .disconnected
        // Rows stop updating here; the reconnect's list refresh holds again what still runs.
        screenAwakeController.reconcileSessionActivity(sessionIds: [], owner: ObjectIdentifier(self))
    }

    func setAppEventStreamTransportState(_ state: ServerHealth.TransportState) {
        appEventStreamTransportState = state
        guard state == .connected else {
            appEventStreamConnectedAt = nil
            if state == .disconnected { contact.stop() }
            return
        }

        appEventStreamConnectedAt = Date()
        contact.stop()
        route.wake.serverAnswered()
        appEventListRepair.streamConnected()
        // Pushes sent while the stream was down are lost, and a Git screen
        // restored before the client existed is still waiting. A resumed stream
        // replays the pushes, but only an Oppi tool's edit sends one: a change
        // made in a terminal or an editor is read here.
        if let apiClient { gitStatusStore.refreshTracked(apiClient: apiClient) }
    }

    private func makeAppEventStreamURL(selection: EndpointSelection) -> URL? {
        guard var components = URLComponents(url: selection.baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.scheme = selection.baseURL.scheme == "https" ? "wss" : "ws"
        components.path = "/app/events/stream"
        return components.url
    }
}

// MARK: - Route host

extension ServerConnection: ServerRouteHost {
    var hasConnectedPersistentStream: Bool {
        wsClient?.status == .connected || appEventStreamTransportState == .connected
    }

    func advanceSendGeneration() {
        sender.advanceTransportGeneration()
    }

    func makeCandidateClient(
        selection: EndpointSelection,
        credentials: ServerCredentials,
        availabilityObserver: @escaping APIClientAvailabilityObserver,
        factory: ServerConnectionAPIClientFactory
    ) -> APIClient {
        let client = factory(
            makeClientEnvironment(
                selection: selection,
                credentials: credentials,
                tlsCertFingerprint: credentials.normalizedTLSCertFingerprint
            ),
            availabilityObserver
        )
        attachHTTPAuthSession(to: client, credentials: credentials)
        return client
    }

    func installRoute(
        credentials: ServerCredentials,
        selection: EndpointSelection,
        apiClient: APIClient,
        serverInfo: ServerInfo,
        streamGeneration: UInt64
    ) {
        resetTransportState(
            credentials: credentials,
            endpointSelection: selection,
            transportPath: selection.transportPath
        )
        installAPIClient(apiClient)
        applyStreamCapabilities(serverInfo)

        // WebSocket composition is created only after authenticated bootstrap
        // succeeds and the exact winning API client is installed.
        #if DEBUG
        let focusedWebSocketFactory = _focusedWebSocketFactoryForTesting
        let reconnectDelay = _focusedStreamReconnectDelayForTesting ?? WebSocketRecoveryPolicy.reconnectDelay
        #else
        let focusedWebSocketFactory: ((URLRequest) -> PersistentWebSocketTransport)? = nil
        let reconnectDelay = WebSocketRecoveryPolicy.reconnectDelay
        #endif
        let wsClient = WebSocketClient(
            credentials: credentials,
            preferredEndpoint: selection,
            diagnosticRole: "focused_session",
            diagnosticRemoteIdentity: nil,
            tlsCertFingerprint: credentials.normalizedTLSCertFingerprint,
            tlsServerName: selection.tlsServerName,
            authSession: httpAuthSession,
            authRenewer: .forSession(httpAuthSession, streamRole: "focused_session"),
            tunnelRoute: route.configuredTunnelRoute,
            reconnectDelay: { [wake = route.wake] in
                wake.retryDelay(seconds: reconnectDelay($0))
            },
            webSocketFactory: focusedWebSocketFactory
        )
        wsClient.onTransportHealthFailure = { @MainActor [weak self, weak wsClient] failure in
            guard let self,
                  let wsClient,
                  self.wsClient === wsClient else { return }
            await self.route.handlePersistentStreamHealthFailure(
                failure,
                expectedGeneration: streamGeneration
            )
        }
        wsClient.onPingAnswered = { [weak self, weak wsClient] in
            guard let self, let wsClient, self.wsClient === wsClient else { return }
            self.silenceWatchdog.recordPingAnswered()
        }
        self.wsClient = wsClient
        wsClient.setStreamURL(nil)
        wsClient.aiSharing = aiSharing
        sender.wsClient = wsClient
        sender.aiSharing = aiSharing
        sender.focusedSessionProvider = { [weak self] in
            self?.focusedSessionStore.focused
        }
        if appEventStreamAvailable {
            startAppEventStreamIfAvailable()
        }
    }

    func tearDownForRouteRebuild() -> (sessionId: String, routeScope: SessionRouteScope)? {
        let focusedTarget = focusedStreamBinder.boundTarget
        streamConsumptionTask?.cancel()
        streamConsumptionTask = nil
        wsClient?.disconnect()
        wsClient = nil
        disconnectAppEventStream()
        installAPIClient(nil)
        endpointSelection = nil
        return focusedTarget
    }

    func rebindAfterRouteRebuild(_ focusedTarget: (sessionId: String, routeScope: SessionRouteScope)?) {
        if let focusedTarget {
            prepareFocusedSessionStreamEndpoint(sessionId: focusedTarget.sessionId, routeScope: focusedTarget.routeScope)
            connectStream()
        }
        if appEventStreamAvailable { startAppEventStreamIfAvailable() }
    }

    func tearDownAfterTerminalFailure() {
        sender.advanceTransportGeneration()
        disconnectStream()
        disconnectAppEventStream()
        installAPIClient(nil)
        wsClient = nil
        endpointSelection = nil
    }

    func refreshListsAfterRouteRecovery() async {
        await refreshWorkspaceAndSessionLists(force: true, retryAfterJoinedFailure: true)
    }
}

/// One attached device-key session, compared by identity: its callbacks count
/// only while it is still the one attached (`ServerConnection.authSessionAttachment`).
final class AuthSessionAttachment: Sendable {}
