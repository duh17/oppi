import Foundation

typealias ServerConnectionAPIClientFactory = @MainActor (
    OppiClientEnvironment,
    APIClientAvailabilityObserver?
) -> APIClient
typealias ServerConnectionInfoBootstrap = @MainActor (
    APIClient,
    APIClient.BootstrapDeadline
) async throws -> ServerInfo
typealias ServerConnectionBootstrapDeadlineFactory = @Sendable () -> APIClient.BootstrapDeadline
typealias ServerConnectionDeviceCredentialObserver = @MainActor (DeviceAuthRefreshResult) -> Void

enum ServerListRefreshOrigin: Equatable {
    case external
    case appEventReconciliation
}

/// Top-level connection coordinator.
///
/// Owns the APIClient and WebSocketClient and shared stores.
/// Timeline pipeline (coalescer/reducer/correlator) is per-session,
/// owned by ChatSessionManager.
@MainActor @Observable
final class ServerConnection {
    // Public state
    var credentials: ServerCredentials?
    /// `GET /server/info` display name from the last successful bootstrap or capability refresh.
    var connectedServerName: String?
    /// `GET /server/info` version from the last successful bootstrap or capability refresh.
    var connectedServerVersion: String?
    /// Pending pairing approvals for this server (`GET /auth/pairing-approvals` + app events).
    let pairingApprovals = PairingApprovalList()
    /// This server's pins (`GET /pins` + `pins_changed`).
    let pins = PinStore()
    /// This server's live streams and their states (`GET /media/v1/streams` +
    /// `live_streams_changed`), read once something asks (a pinned stream's row).
    let liveStreams = LiveStreamDirectory()

    // Networking
    private(set) var apiClient: APIClient?
    /// Notified whenever `installAPIClient(_:)` commits or clears `apiClient`.
    @ObservationIgnored var onAPIClientChanged: ((APIClient?) -> Void)?
    var iconAssetCache: IconAssetCache?
    var iconAssetCacheServerId: String?
    var wsClient: WebSocketClient?
    var httpAuthSession: DeviceAuthSession?
    /// Where this connection's device key comes from; a test hands in its own.
    let loadDeviceKey: () throws -> any DeviceKey
    /// Whether the server still accepts this device's pairing. The device-key
    /// session sets it from the one refresh the server refuses, and every screen
    /// reads it here, so the state is learned once and never guessed per screen.
    var devicePairing: DevicePairingState = .paired
    /// The server's refusal code (`"revoked"` vs `"unknown_device"`) when `devicePairing == .rejected`.
    var rejectedCode: String?
    /// The device whose refresh the server refused; a credential for another
    /// device means this device paired again.
    var rejectedDeviceId: String?
    /// The device of the session this connection attached last.
    var attachedDeviceId: String?
    /// The session attached last, by identity: a refusal or a refresh from an
    /// earlier session (its request still in flight when a new pairing attached)
    /// says nothing about the credential in use now.
    var authSessionAttachment: AuthSessionAttachment?
    /// The name the credential in hand gives the server: an attempt's name, before
    /// its route commits and `credentials` holds one.
    var pairingServerName: String?
    /// The paired server's name in the app's list now, which the coordinator that made this connection gives.
    @ObservationIgnored var listedServerName: () -> String? = { nil }
    /// Whether the coordinator that made this connection is setting it up or will on its own
    /// (`ConnectionCoordinator.attemptIsPlanned`). A connection nobody made for a server has no attempt coming.
    @ObservationIgnored var attemptIsPlanned: @MainActor () -> Bool = { false }
    /// Whether the server is gone though the client for it is still installed.
    let contact = ServerContactWatch()
    /// Route selection: candidates, LAN promotion and demotion, Tailnet
    /// rebuilds, transport generations, and route recovery.
    @ObservationIgnored private(set) lazy var route = ServerRouteController(host: self)

    /// Live dictation socket handed out by `makeDictationStreamClient`. Promotion
    /// is deferred while it is open (rather than rebinding it mid-recording), so
    /// a recording never straddles two routes.
    private(set) weak var activeDictationClient: DictationStreamClient?

    var appEventStreamTransportState: ServerHealth.TransportState = .disconnected
    /// Identity of the current connected app-event window. Equality only.
    var appEventStreamConnectedAt: Date?
    /// REST list repair for the current app-event window (owner slot, follow-up budget).
    var appEventListRepair = AppEventListRepair()
    /// Ask ids stored from replayed app events since the last `app_events_connected` handshake.
    var replayedAskIds: Set<String> = []
    var missingRequiredSplitStreamCapabilities: [String] = []
    var streamCapabilitiesLoaded = false
    var streamCapabilitiesRefreshFailed = false
    /// `/server/info` reads, one at a time: a `features_changed` during a read makes it read
    /// once more, and a read a feature switch saved here (`noteFeature`) overtook is not applied.
    let capabilitiesRefresh = RefreshCoalescer<ServerInfo>()
    var streamCapabilitiesGeneration: UInt64 = 0
    /// The one `/server/info` read scheduled after a load found a voice backend still
    /// `checking` or `unreachable` (`scheduleVoiceBackendFollowUpIfNeeded`).
    var voiceBackendFollowUpTask: Task<Void, Never>?
    /// The focused-session stream binding: endpoint, parked frames, external-open
    /// claim, recovery presentation owner, deferred playback disconnects.
    let focusedStreamBinder = FocusedSessionStreamBinder()
    var transportPath: ConnectionTransportPath = .paired
    var endpointSelection: EndpointSelection?

    /// Last capabilities snapshot from `/server/info`; nil until loaded and after a transport reset.
    /// The `*Available` flags in `ServerConnection+Capabilities.swift` read it.
    var serverCapabilities: ServerInfo.Capabilities?
    /// The server's tree of places while a screen holds it (`placeTree`).
    @ObservationIgnored weak var heldPlaceTree: ScreenWatch<PlaceTree>?
    /// The same tree, held for the locks while one of its projects is locked (`followLockedProjects`).
    @ObservationIgnored var lockedPlaceTree: ScreenWatch<PlaceTree>?
    /// Each voice feature's backend from the same snapshot; the AI sharing consent names
    /// where dictation and Live Voice audio goes from it.
    var voiceBackends: [ServerInfo.VoiceBackend]?
    /// Server-level warnings from the latest `/server/info` read.
    var serverWarnings: [ServerInfo.StatusWarning] = []
    /// Set when the dictation stream endpoint answered 404/405/426/501. Overrides the snapshot's
    /// dictation flag until the next capabilities load or transport reset.
    var dictationStreamUnsupportedByEndpoint = false

    // Stores
    let sessionStore: SessionStore
    let askRequestStore = AskRequestStore()
    let workspaceStore = WorkspaceStore()
    let serverResourceStore = ServerResourceStore()
    let gitStatusStore = GitStatusStore(environment: .app)
    /// By chat, made as its diffs or its stream first ask (`sharedReview`).
    @ObservationIgnored var sharedReviews: [String: SharedReview] = [:]
    @ObservationIgnored private(set) lazy var fileIndexStore: FileIndexStore = {
        let store = FileIndexStore(
            environment: .app(serverId: { [weak self] in self?.currentServerId })
        )
        store.onSuggestionRankerInstalled = { [weak self] in
            self?.replayPendingFileSuggestionQuery()
        }
        return store
    }()
    let messageQueueStore = MessageQueueStore(telemetry: .appMetrics)

    /// Session content access for assistant/tool rows. It reads this connection's
    /// current API client and server id on demand; the connection keeps client
    /// installation, authentication, and lifecycle authority.
    @ObservationIgnored private(set) lazy var sessionContent = SessionContentAccess(
        apiClient: { [weak self] in self?.apiClient },
        serverId: { [weak self] in self?.currentServerId },
        // The text goes to the server's voice service: ask before the first, as dictation does.
        allowsSpeech: { [weak self] in
            guard let self, let currentServerId else { return false }
            return await AISharingConsentPrompt.request(
                [.voice(.speech, backends: voiceBackends)], serverId: currentServerId, from: nil
            )
        },
        // A failed read aloud may mean its backend went away: reload `capabilities.speech`
        // (single-flight with every other capability refresh).
        speechRequestFailed: { [weak self] in
            Task { await self?.refreshStreamCapabilities() }
        },
        offersServerPageFolders: { [weak self] in self?.offersServerPageFolders ?? true },
        sessionStore: sessionStore,
        workspaceStore: workspaceStore
    )

    // Audio
    let audioPlayer = AudioPlayerService()

    // Screen awake — injectable for tests; defaults to the process-wide singleton.
    var screenAwakeController: ScreenAwakeController = .shared

    // Runtime pipeline — coalescer/reducer/correlator are per-session,
    // owned by ChatSessionManager. Tests use TestEventPipeline instead.

    // Stream lifecycle
    let focusedSessionStore = FocusedSessionStore()

    var focusedSessionId: String? {
        focusedSessionStore.focused?.sessionId
    }

    func isFocusedSession(_ sessionId: String) -> Bool {
        focusedSessionStore.isFocused(sessionId)
    }
    let sessionStreamCoordinator = SessionStreamCoordinator()
    let appEventStreamCoordinator = AppEventStreamCoordinator()
    /// Send protocol — turn ack, command correlation, retry.
    let sender = MessageSender()

    /// Convenience accessor for command tracker (owned by sender).
    var commands: CommandTracker { sender.commands }
    static let initialQueueSyncTimeout: Duration = .seconds(1)
    static let deferredQueueSyncTimeout: Duration = .seconds(3)
    static let deferredQueueSyncDelay: Duration = .milliseconds(250)

    // periphery:ignore - test seam used by ServerConnection*Tests via @testable import
    /// Test seam: override outbound send path without opening a real WebSocket.
    var _sendMessageForTesting: ((ClientMessage) async throws -> Void)? {
        get { sender._sendMessageForTesting }
        set { sender._sendMessageForTesting = newValue }
    }

    // periphery:ignore - test seam used by ServerConnection*Tests via @testable import
    /// Test seam: shorten ack timeout in integration-style tests.
    var _sendAckTimeoutForTesting: Duration? {
        get { sender._sendAckTimeoutForTesting }
        set { sender._sendAckTimeoutForTesting = newValue }
    }

    // periphery:ignore - test seam used by ServerConnection*Tests via @testable import
    /// Test seam: shorten retry delay in integration-style tests.
    var _turnSendRetryDelayForTesting: Duration? {
        get { sender._turnSendRetryDelayForTesting }
        set { sender._turnSendRetryDelayForTesting = newValue }
    }

    /// Test seam: observe refresh events emitted by list refresh paths.
    var _onRefreshEventForTesting: ((_ message: String, _ metadata: [String: String], _ level: ClientLogLevel) -> Void)?

    /// Test seam: replace WebSocket opening with a deterministic stream.
    var _connectStreamForTesting: (() -> AsyncStream<StreamFrameEvent>)?

    /// Test seam: observe app-event stream start without opening a real socket.
    var _startAppEventStreamForTesting: ((URL) -> Void)?
    var _appEventWebSocketFactoryForTesting: ((URLRequest) -> PersistentWebSocketTransport)?
    /// Test seam: the plugin screens' socket transport, from its next connect.
    var _pluginScreenWebSocketFactoryForTesting: ((URLRequest) -> PersistentWebSocketTransport)?
    /// Test seam: the focused session socket's transport, used from the next transport setup.
    var _focusedWebSocketFactoryForTesting: ((URLRequest) -> PersistentWebSocketTransport)?
    /// Test seam: each live stream viewer's socket transport, from its next connect.
    var _liveStreamWebSocketFactoryForTesting: ((URLRequest) -> PersistentWebSocketTransport)?

    /// Test seam: override the cache actor used by list refresh paths.
    var _cacheForTesting: TimelineCache?
    var timelineCache: TimelineCache { _cacheForTesting ?? .shared }

    /// Test seam: observe view-driven session re-entry preparation.
    var _onPrepareForSessionReentryForTesting: ((String) -> Void)?

    /// Test seam: inspect bounded focus-arbitration telemetry.
    var _onFocusArbitrationForTesting: ((_ outcome: String, _ metadata: [String: String]) -> Void)?

    /// Test seam: shorten the bounded external-open claim window.
    var _externalSessionOpenClaimWindowForTesting: Duration?

    /// Test seam: the focused stream's wait before reconnect attempt N, in place of the backoff curve
    /// (500 ms, 500 ms, 500 ms, 2 s, 4 s, 8 s, 15 s, each ±25%).
    var _focusedStreamReconnectDelayForTesting: ((Int) -> TimeInterval)?

    /// Test seam: shorten how long `streamSession` waits for the socket to report connected.
    var _connectedStreamWaitTimeoutForTesting: Duration?

    /// Test seam: shorten how long `setModel` waits for the session's `connected` bootstrap.
    var _sessionBootstrapWaitTimeoutForTesting: Duration?

    /// Test seam: shorten the wait before the voice backend follow-up read.
    var _voiceBackendFollowUpDelayForTesting: Duration?

    /// Test seam: replace compact sidebar Git summary HTTP fetches.
    var _getWorkspaceGitSummaryForTesting: ((String) async throws -> WorkspaceGitSummary)?
    /// Test seam: replace `GET /auth/pairing-approvals`.
    var _listPairingApprovalsForTesting: (() async throws -> [PendingPairingApproval])?

    /// Test seam: replace session dialog hydration HTTP fetches.
    var _getSessionDialogsForTesting: ((String) async throws -> APIClient.SessionDialogsResponse)?

    /// Test seam: replace generic `GET /sessions/:id` during external open.
    var _getSessionRecordForTesting: ((String) async throws -> Session)?

#if DEBUG
    var _focusedStreamReadinessPollForTesting: Duration?
    var _onFocusedStreamReadinessWaitForTesting: (() -> Void)?
#endif

    // Extension UI
    var activeExtensionDialog: ExtensionUIRequest? {
        get {
            // Read the queue before the focus guard. The window root observes this
            // from its `updateProperties()`, and a getter that returns early while
            // nothing is focused registers no dependency on the queue: the first
            // dialog to arrive then never invalidates the root, so its sheet never
            // presents and the extension waits for an answer that cannot be given.
            let queues = extensionDialogs.queues
            guard let focusedSessionId else { return nil }
            return queues[focusedSessionId]?.first
        }
        set {
            if let newValue {
                replaceActiveExtensionDialog(newValue, for: newValue.sessionId)
            }
            // Sheet dismissal is a view lifecycle event, not authoritative
            // settlement. Responses and server settled messages clear by id.
        }
    }
    /// Queued sheet-backed generic extension dialogs keyed by session id.
    let extensionDialogs = ExtensionDialogQueue()
    var extensionToast: String?
    /// Per-session extension `notify` chip. App-originated `extensionToast` stays a sheet.
    let extensionNotifyChipStore: ExtensionNotifyChipStore
    /// The Schedules calendar's last answer, so the screen opens on it while it asks again.
    let scheduleCalendarCache = ScheduleCalendarCache()
    /// Observed per session, not as one value: see `SessionExtensionSurface`.
    let extensionSurfaces = ExtensionSurfaceStore()
    /// Server, workspace, and session locks: hide ask text, forget deleted sessions.
    @ObservationIgnored var scopedLocks: ScopedLockService = .shared

    /// Per-connection chat UI state (composer, caches, thinking level).
    /// Views observe this directly via `@Environment(ChatSessionState.self)`.
    let chatState = ChatSessionState()

    /// Deferred queue refresh retry when initial streamSession queue sync times out.
    var deferredQueueSyncTask: Task<Void, Never>?

    /// Silence watchdog — detects zombie WS connections during busy sessions.
    let silenceWatchdog = SilenceWatchdog()

    /// Set when server sends a fatal error (e.g. session limit).
    /// ChatSessionManager checks this to suppress auto-reconnect.
    var fatalSetupError = false

    /// Per-session `AppSessionUsage` telemetry and its de-duplication state.
    let sessionUsageMetrics = SessionUsageMetricsReporter()

    init(
        seenStorage: SessionSeenLedgerStorage? = nil,
        loadDeviceKey: (() throws -> any DeviceKey)? = nil,
        noticeTimerEnvironment: NoticeTimerEnvironment = NoticeTimerEnvironment()
    ) {
        self.loadDeviceKey = loadDeviceKey ?? { try DeviceKeyProvider.shared.loadOrCreate() }
        extensionNotifyChipStore = ExtensionNotifyChipStore(environment: noticeTimerEnvironment)
        sessionStore = SessionStore(seenStorage: seenStorage)
        // Opening a session clears its notifications; the app icon badge counts down with the seen ledger.
        sessionStore.onMarkSeen = { serverId, sessionIds in
            AttentionNotificationService.shared.removeDeliveredNotifications(serverId: serverId, sessionIds: sessionIds)
        }
        // Wire silence watchdog probe to request a state refresh.
        silenceWatchdog.onProbe = { [weak self] in
            try? await self?.requestState()
        }
        sender.transportPathProvider = { [weak self] in
            self?.transportPath ?? .paired
        }
    }

    /// Fingerprint of the currently connected server (set after configure).
    var currentServerId: String?

    /// This device's permissions for this server, and the question when it refuses a send.
    var aiSharing: AISharingGate? {
        currentServerId.map { serverId in
            AISharingGate(serverId: serverId) { recipient in
                await AISharingConsentPrompt.request([recipient], serverId: serverId, from: nil)
            }
        }
    }

    // MARK: - Setup

    func installAPIClient(_ client: APIClient?) {
        // Route epoch + stream teardown are one structural invariant: any new
        // API client invalidates in-flight list work and the app-event window.
        cancelListRefreshWork()
        disconnectAppEventStream()
        if client == nil {
            route.forgetInstalledClient()
        }
        client?.aiSharing = aiSharing
        apiClient = client
        onAPIClientChanged?(client)
        // A committed route carries a new address and auth session. The plugin screens' stream
        // reads both on each attempt, so reconnecting it here moves every watch onto this route;
        // a socket left on the old one would retry it until the app relaunches.
        // No client means no route: the socket closes and its watches wait for the next one.
        if client != nil {
            PluginScreenStream.existing(for: self)?.reconnect()
            // A route that can answer a fetch arrived: an icon that could not load
            // before this route asks again now, not when its retry ladder next fires.
            if let iconAssetCache {
                EntityIcon.retryAfterRouteChange(assets: iconAssetCache)
            }
        } else {
            PluginScreenStream.existing(for: self)?.disconnect()
        }
    }

    // MARK: - Stream Lifecycle

    /// Background task consuming the active session WebSocket.
    internal var streamConsumptionTask: Task<Void, Never>?

    /// Monotonic generation for consumption task ownership.
    /// Prevents a stale task's cleanup from nil-ing a newer task reference
    /// when `handleNetworkPathChange` or `reconnectIfNeeded` tears down
    /// and recreates the stream in quick succession.
    private var streamConsumptionGeneration: UInt64 = 0

    /// Per-session continuations for routing stream messages with metadata in-band.
    internal var sessionEventContinuations: [String: AsyncStream<SessionStreamEvent>.Continuation] = [:]

    /// Connect the active session WebSocket endpoint.
    ///
    /// Opens the WS and starts a consumption task that routes messages
    /// to per-session streams. Safe to call multiple times (idempotent
    /// if already connected). If the previous consumption task finished
    /// (e.g., WS gave up after max reconnect attempts), a new one is created.
    func connectStream() {
        guard let wsClient else { return }

        // If consumption task is still running, nothing to do
        if let task = streamConsumptionTask, !task.isCancelled {
            // Check if the WS is in a terminal state (disconnected after max retries)
            if wsClient.status != .disconnected {
                return
            }
            // WS is dead but task is waiting on a finished stream — clean up
            task.cancel()
            streamConsumptionTask = nil
        }

        // Don't tear down a healthy connection. wsClient.connect() calls
        // disconnect() internally, which would drop a working socket just
        // to re-establish it — causing an 8s+ re-entry delay while
        // waitForConnection() blocks command sends such as get_queue.
        if wsClient.status == .connected {
            return
        }

        let stream = _connectStreamForTesting?() ?? wsClient.connect()

        streamConsumptionGeneration &+= 1
        let generation = streamConsumptionGeneration

        streamConsumptionTask = Task { [weak self] in
            for await streamMessage in stream {
                guard let self, !Task.isCancelled else { break }
                self.routeStreamMessage(streamMessage)
            }
            // Stream ended (WS disconnected or max reconnect attempts).
            // Nil out so future connectStream() calls can restart.
            // Guard on generation to prevent a stale task from nil-ing
            // a newer task created by handleNetworkPathChange/reconnectIfNeeded.
            await MainActor.run { [weak self] in
                guard let self, self.streamConsumptionGeneration == generation else { return }
                self.streamConsumptionTask = nil
                // The socket will not come back on its own, and a reconnect would get the same
                // oversized frame. End the session streams so their chat sees the stream end
                // and says why, instead of waiting on a dead socket.
                if wsClient.closedForOversizedMessage {
                    for sessionId in Array(self.sessionEventContinuations.keys) {
                        self.closeSessionStreamContinuations(sessionId)
                    }
                }
            }
        }
    }

    /// Disconnect the active session WebSocket endpoint.
    func disconnectStream() {
        cancelDeferredQueueSync()
        sessionStreamCoordinator.noteStreamDisconnected()
        streamConsumptionTask?.cancel()
        streamConsumptionTask = nil
        focusedStreamBinder.dropAllParkedFrames()
        for (_, cont) in sessionEventContinuations {
            cont.finish()
        }
        sessionEventContinuations.removeAll()
        sessionUsageMetrics.forgetAll()
        clearFocusedSessionStreamEndpoint()
        wsClient?.disconnect()

        if let currentServerId {
            LiveActivityManager.shared.removeConnection(currentServerId)
        }
    }

    func routeStreamMessage(_ frameEvent: StreamFrameEvent) {
        let message = frameEvent.message
        // Conversation stream frames carry no sessionId: they belong to the session the
        // focused socket is bound to.
        let sessionId: String? = if case .conversationStream = message {
            frameEvent.sessionId ?? focusedStreamBinder.boundSessionId
        } else {
            frameEvent.sessionId
        }

        // Handle stream-level events (no sessionId)
        if case .streamConnected = message {
            sessionStreamCoordinator.clearSessionBootstrap()
            handleStreamReconnected()
            return
        }

        // Record bootstrap here, in socket order next to the clear above. Downstream
        // `connected` handling can be delayed by catch-up past a newer socket's
        // `stream_connected`, and must not re-mark a session whose new runtime failed.
        if case .connected(let session) = message, isFocusedSession(session.id) {
            sessionStreamCoordinator.noteSessionBootstrapped(sessionId: session.id)
        }

        // Resolve pending command waiters directly at the stream boundary,
        // BEFORE yielding to the per-session stream. Semantic effects still
        // flow downstream, but request waiters do not depend on a session
        // consumer being attached and running.
        resolveBoundaryCommandResult(message, meta: frameEvent.meta)
        if case .commandResult("extension_ui_response", _, false, _, _, _) = message, let sessionId {
            // The answer did not arrive (a sign-in that took too long): its question comes back.
            Task { await hydrateSessionDialogs(sessionId: sessionId) }
        }
        if case .sharingRequired(let command, let requestId?, let required) = message {
            let failed = SessionStreamEvent(
                sessionId: sessionId ?? "",
                message: .commandResult(
                    command: command, requestId: requestId, success: false, data: nil,
                    error: AISharingRequiredError(required: required).localizedDescription,
                    code: AISharingRequired.code
                ),
                meta: frameEvent.meta
            )
            sender.sharingRefused(requestId: requestId, required: required) { [weak self] in
                // Not Now: the session hears of the failure, as of any other.
                self?.sessionEventContinuations[failed.sessionId]?.yield(failed)
                if command == "extension_ui_response" { Task { await self?.hydrateSessionDialogs(sessionId: failed.sessionId) } }
            }
            return
        }

        // Route to per-session continuation if active. Metadata stays attached
        // to the message through SessionStreamEvent. If the session is already
        // focused but ChatViewController has not attached yet, park the frame so the
        // bootstrap is not lost.
        if let sessionId {
            let event = SessionStreamEvent(
                sessionId: sessionId,
                message: message,
                meta: frameEvent.meta
            )
            if let cont = sessionEventContinuations[sessionId] {
                cont.yield(event)
            } else if isFocusedSession(sessionId) {
                focusedStreamBinder.park(event)
            }
        }

        // Also process events from non-focused sessions. If a non-focused full
        // session has its own live consumer, the per-session pipeline owns the
        // timeline-specific work.
        if let sessionId, !isFocusedSession(sessionId) {
            let hasLiveSessionConsumer = sessionEventContinuations[sessionId] != nil
            handleCrossSessionMessage(
                message,
                sessionId: sessionId,
                deferSharedStoreToLiveSession: hasLiveSessionConsumer
            )
        }
    }

    /// Resolve command waiters at the stream boundary for every command_result
    /// with a requestId. Semantic effects still flow through session routing.
    private func resolveBoundaryCommandResult(_ message: ServerMessage, meta: InboundStreamMeta?) {
        guard case .commandResult(let command, let requestId, let success, let data, let error, let code) = message,
              let requestId else {
            return
        }

        let resolved: Bool
        if command == "prompt" || command == "steer" || command == "follow_up" {
            resolved = commands.resolveTurnCommandResult(
                command: command,
                requestId: requestId,
                success: success,
                error: error,
                code: code
            )
        } else {
            resolved = commands.resolveCommandResult(
                command: command,
                requestId: requestId,
                success: success,
                data: data,
                error: error
            )
        }

        guard resolved, let receivedAtMs = meta?.receivedAtMs else { return }
        let lagMs = max(0, Date.nowMs() - receivedAtMs)
        let transport = meta?.transportPath ?? transportPath
        Telemetry.record(
            AppCommandResolveLag(
                lagMs: Double(lagMs),
                command: command,
                transport: transport.commandResolveLagTransport,
                status: success ? .ok : .error
            )
        )
    }

    /// Handle focused session stream reconnection.
    private func handleStreamReconnected() {
        Task { [weak self] in
            guard let self else { return }
            await sessionStreamCoordinator.handleStreamReconnected(connection: self)
        }
    }

    /// Handle events from non-focused sessions delivered by active session streams.
    ///
    /// Delegates store mutations to `applySharedStoreUpdate` (same logic
    /// as the active-session path), then records Live Activity events
    /// directly (cross-session events bypass the coalescer).
    private func handleCrossSessionMessage(
        _ message: ServerMessage,
        sessionId: String,
        deferSharedStoreToLiveSession: Bool = false
    ) {
        if deferSharedStoreToLiveSession,
           shouldDeferSharedStoreUpdateToLiveSessionConsumer(message) {
            handleInactiveSessionUI(message, sessionId: sessionId)
            return
        }

        applySharedStoreUpdate(for: message, sessionId: sessionId)
        handleInactiveSessionUI(message, sessionId: sessionId)
    }

    private func shouldDeferSharedStoreUpdateToLiveSessionConsumer(_ message: ServerMessage) -> Bool {
        switch message {
        case .agentStart,
             .agentEnd,
             .agentSettled,
             .state,
             .sessionSummary,
             .sessionEnded,
             .sessionDeleted,
             .stopRequested,
             .stopConfirmed,
             .stopFailed:
            return true
        default:
            return false
        }
    }

    // MARK: - External Session Open Claim

    private var effectiveExternalSessionOpenClaimWindow: Duration {
        _externalSessionOpenClaimWindowForTesting ?? FocusedSessionStreamBinder.externalOpenClaimWindow
    }

    /// A scoped-lock prompt was cancelled after `prepareExternalSessionOpen`
    /// (only pending dialogs named the locked workspace): the open never
    /// navigates. Its claim must not keep refusing other sessions, the
    /// active-session pointer goes back, and focus and the stream return to
    /// the session this connection had before, or close.
    func abandonExternalSessionOpen(
        sessionId: String,
        restoringActiveSessionId previousActive: String?,
        restoringFocusedSessionId previousFocused: String?
    ) {
        focusedStreamBinder.resolveExternalOpenClaim(for: sessionId)
        if sessionStore.activeSessionId == sessionId {
            sessionStore.activeSessionId = previousActive
        }
        guard focusedSessionId == sessionId else { return }
        if let previousFocused, previousFocused != sessionId {
            prepareForSessionReentry(previousFocused)
        } else {
            disconnectSession(sessionId: sessionId)
        }
    }

    private func recordExternalSessionOpenClaimRefusal(_ sessionId: String, context: String) {
        recordFocusArbitration(
            outcome: "refused",
            previousSessionId: focusedStreamBinder.externalOpenClaimSessionId,
            nextSessionId: sessionId,
            context: context
        )
    }

    // MARK: - Session Streaming

    func clearFocusedSessionStreamEndpoint() {
        focusedStreamBinder.clearBinding()
        wsClient?.setStreamURL(nil)
    }

    private func hasActiveFocusedSessionStreamTransport() -> Bool {
        if streamConsumptionTask != nil { return true }
        switch wsClient?.status {
        case .connected, .connecting, .reconnecting:
            return true
        case .disconnected, nil:
            return false
        }
    }

    /// Open the URL-bound focused session stream for the holder of `claim`.
    /// Every rebind or socket side effect happens only while `claim` is current.
    func streamSession(
        _ sessionId: String,
        routeScope: SessionRouteScope,
        claim: FocusedSessionContext
    ) async -> AsyncStream<SessionStreamEvent>? {
        guard !focusedStreamBinder.externalOpenClaimBlocks(sessionId) else {
            recordExternalSessionOpenClaimRefusal(sessionId, context: "stream_bind")
            return nil
        }
        guard !Task.isCancelled else { return nil }
        await waitForFocusedStreamBindReadinessIfNeeded(sessionId: sessionId)
        // Cancellation can retain the claim when the same runtime reconnects.
        // Do not let its old opener rebind or reopen the replacement socket.
        guard !Task.isCancelled else { return nil }
        // The owner may have been superseded while waiting. Refuse before the
        // endpoint is rebound and the shared socket reconnected underneath the
        // newer owner (this or another session). The coordinator checks again
        // right before its own focus/attach/connect side effects.
        if !focusedSessionStore.isCurrent(claim) {
            recordFocusArbitration(
                outcome: "stale_open_refused",
                previousSessionId: claim.sessionId,
                nextSessionId: focusedSessionId ?? "none",
                context: "stream_bind"
            )
            return nil
        }
        guard hasRequiredSplitStreamCapabilities else {
            recordSessionStreamUnavailable(reason: streamCapabilityUnavailableReason())
            return nil
        }
        prepareFocusedSessionStreamEndpoint(sessionId: sessionId, routeScope: routeScope)
        // The tapped session's own timeline now owns the stream; ordinary focus
        // arbitration resumes for later navigation.
        focusedStreamBinder.resolveExternalOpenClaim(for: sessionId)
        guard !Task.isCancelled else { return nil }
        return await sessionStreamCoordinator.streamSession(
            connection: self,
            claim: claim,
            sessionId: sessionId,
            routeScope: routeScope
        )
    }

    /// Silence watchdog and session re-entry can race a Wi‑Fi→cell demotion or
    /// cold-launch capability load. Wait for a bindable route instead of failing
    /// open on that hole. Loaded-missing capability and fail-closed stay terminal.
    func waitForFocusedStreamBindReadinessIfNeeded(sessionId: String) async {
        if isFocusedStreamBindReady() || isFocusedStreamBindTerminal() {
            return
        }
        setFocusedSessionStreamRecovering(true, sessionId: sessionId)
#if DEBUG
        _onFocusedStreamReadinessWaitForTesting?()
#endif
        let poll = focusedStreamReadinessPoll()
        defer {
            setFocusedSessionStreamRecovering(false, sessionId: sessionId)
        }
        for _ in 0..<50 {
            if Task.isCancelled { return }
            if isFocusedStreamBindReady() || isFocusedStreamBindTerminal() {
                return
            }
            do {
                try await Task.sleep(for: poll)
            } catch {
                return
            }
        }
    }

    func isFocusedStreamBindReady() -> Bool {
        !route.isTransportDemoting
            && endpointSelection != nil
            && wsClient != nil
            && hasRequiredSplitStreamCapabilities
    }

    func isFocusedStreamBindTerminal() -> Bool {
        route.hasFailedClosed
            || (streamCapabilitiesLoaded && !missingRequiredSplitStreamCapabilities.isEmpty)
            || focusedSessionStreamEndpointIsUnsupported()
    }

    private func focusedStreamReadinessPoll() -> Duration {
#if DEBUG
        if let poll = _focusedStreamReadinessPollForTesting {
            return poll
        }
#endif
        return .milliseconds(100)
    }

    func prepareFocusedSessionStreamEndpoint(sessionId: String, routeScope: SessionRouteScope) {
        let previousBoundSessionId = focusedStreamBinder.boundSessionId
        if previousBoundSessionId != sessionId {
            recordFocusArbitration(
                outcome: "requested",
                previousSessionId: previousBoundSessionId,
                nextSessionId: sessionId,
                context: "stream_bind"
            )
        }

        if focusedStreamBinder.isBound(sessionId: sessionId, routeScope: routeScope) {
            // Keep a live/reconnecting transport for the same bound endpoint,
            // but still recompute the URL below. Endpoint selection may have
            // changed after Wi-Fi/cellular handoff while the session target did not.
        } else if focusedStreamBinder.isBound,
                  hasActiveFocusedSessionStreamTransport() {
            recordFocusArbitration(
                outcome: "cancelled",
                previousSessionId: previousBoundSessionId,
                nextSessionId: sessionId,
                context: "stream_bind"
            )
            disconnectStream()
        } else {
            clearFocusedSessionStreamEndpoint()
        }

        guard hasRequiredSplitStreamCapabilities, let selection = endpointSelection else {
            recordSessionStreamUnavailable(reason: hasRequiredSplitStreamCapabilities ? "missingEndpointSelection" : streamCapabilityUnavailableReason())
            return
        }
        guard let sessionStreamURL = FocusedSessionStreamBinder.streamURL(
            selection: selection,
            sessionId: sessionId,
            routeScope: routeScope
        ) else {
            recordSessionStreamUnavailable(reason: "invalidStreamURL")
            return
        }

        let previousURL = focusedStreamBinder.streamURL
        focusedStreamBinder.bind(sessionId: sessionId, routeScope: routeScope, url: sessionStreamURL)
        wsClient?.setPreferredEndpoint(selection)
        wsClient?.setStreamURL(sessionStreamURL, sessionId: sessionId, workspaceId: routeScope.workspaceId)

        if previousBoundSessionId != sessionId {
            recordFocusArbitration(
                outcome: "won",
                previousSessionId: previousBoundSessionId,
                nextSessionId: sessionId,
                context: "stream_bind"
            )
        }

        if let previousURL, previousURL != sessionStreamURL {
            var metadata: [String: String] = [
                "transport": selection.transportPath.rawValue,
                "urlChanged": "true",
            ]
            metadata.merge(diagnosticEndpointMetadata(previousURL, prefix: "previousStream")) { current, _ in current }
            metadata.merge(diagnosticEndpointMetadata(sessionStreamURL, prefix: "nextStream")) { current, _ in current }
            ClientLog.info("Network", "Focused stream endpoint changed", metadata: metadata)
        }
    }

    func refreshPreparedFocusedSessionEndpointAfterEndpointChange() {
        guard focusedStreamBinder.isBound,
              let sessionId = focusedStreamBinder.boundSessionId,
              let routeScope = focusedStreamBinder.boundRouteScope else {
            return
        }

        prepareFocusedSessionStreamEndpoint(sessionId: sessionId, routeScope: routeScope)
    }

    private func streamCapabilityUnavailableReason() -> String {
        if !streamCapabilitiesLoaded {
            return "capabilityNotLoaded"
        }
        if !missingRequiredSplitStreamCapabilities.isEmpty {
            return "missingCapability:\(missingRequiredSplitStreamCapabilities.joined(separator: ","))"
        }
        return "unknown"
    }

    private func recordSessionStreamUnavailable(reason: String) {
        var metadata: [String: String] = [
            "reason": route.isTransportDemoting ? "transportDemoting" : reason,
            "capabilityStatus": requiredSplitStreamCapabilitiesStatusForDiagnostics,
            "transport": route.isTransportDemoting ? "demoting" : transportPath.rawValue,
            "demoting": route.isTransportDemoting ? "true" : "false",
            "hasWebSocketClient": wsClient == nil ? "false" : "true",
        ]
        metadata.merge(diagnosticEndpointMetadata(endpointSelection?.baseURL, prefix: "api")) { current, _ in current }
        metadata.merge(diagnosticEndpointMetadata(focusedStreamBinder.streamURL, prefix: "stream")) { current, _ in current }
        ClientLog.warning("Network", "Session stream unavailable", metadata: metadata)
    }

    func diagnosticEndpointMetadata(_ url: URL?, prefix: String) -> [String: String] {
        ClientLog.endpointMetadata(url, prefix: prefix)
    }

    private func recordFocusArbitration(
        outcome: String,
        previousSessionId: String?,
        nextSessionId: String,
        context: String
    ) {
        let metadata = [
            "outcome": outcome,
            "previousSessionId": previousSessionId ?? "none",
            "nextSessionId": nextSessionId,
            "context": context,
            "transport": transportPath.rawValue,
        ]
        ClientLog.info("Focus", "Focused stream arbitration", metadata: metadata)
        _onFocusArbitrationForTesting?(outcome, metadata)
    }

    func cancelDeferredQueueSync() {
        deferredQueueSyncTask?.cancel()
        deferredQueueSyncTask = nil
    }

    func waitForFocusedFullSubscription(
        sessionId: String,
        timeout: Duration,
        pollInterval: Duration = .milliseconds(50)
    ) async -> Bool {
        let startedAt = ContinuousClock.now

        while !sessionStreamCoordinator.hasFullSubscription(sessionId: sessionId) {
            if Task.isCancelled {
                return false
            }

            if ContinuousClock.now - startedAt >= timeout {
                return false
            }

            try? await Task.sleep(for: pollInterval)
        }

        return true
    }

    func waitForConnectedStream(
        timeout: Duration,
        pollInterval: Duration = .milliseconds(50)
    ) async -> Bool {
        let startedAt = ContinuousClock.now

        while wsClient?.status != .connected {
            if Task.isCancelled {
                return false
            }

            if ContinuousClock.now - startedAt >= timeout {
                return false
            }

            try? await Task.sleep(for: pollInterval)
        }

        return true
    }

    func streamEndpointHostKindForMetrics() -> String {
        ClientLog.hostKind(endpointSelection?.baseURL.host ?? credentials?.host)
    }

    /// Close local continuations for a specific session stream.
    func closeSessionStreamContinuations(_ sessionId: String) {
        focusedStreamBinder.dropParkedFrames(for: sessionId)
        sessionEventContinuations[sessionId]?.finish()
        sessionEventContinuations.removeValue(forKey: sessionId)
    }

    /// Attach the live consumer and replay any frames parked while the socket
    /// was already bound. Drain happens before later `connectStream()` work so
    /// bootstrap stays ahead of newly arriving live frames.
    func attachSessionEventContinuation(
        _ sessionId: String,
        _ continuation: AsyncStream<SessionStreamEvent>.Continuation
    ) {
        if wsClient?.status == .connected, !focusedStreamBinder.hasParkedBootstrap(for: sessionId) {
            // A connected socket is not reusable by a new runtime unless its
            // bootstrap can be delivered to that consumer. It may have gone to
            // an old continuation or been dropped during a focus change. Reopen
            // the socket before attaching; disconnectStream() would also clear
            // the bound endpoint and finish the new consumer.
            ClientLog.info("Stream", "Reopening focused socket for missing consumer bootstrap", metadata: [
                "sessionId": sessionId,
            ])
            cancelDeferredQueueSync()
            streamConsumptionTask?.cancel()
            streamConsumptionTask = nil
            focusedStreamBinder.dropAllParkedFrames()
            wsClient?.disconnect()
        }
        sessionEventContinuations[sessionId]?.finish()
        sessionEventContinuations[sessionId] = continuation
        drainParkedFocusedSessionFrames(for: sessionId)
    }

    private func drainParkedFocusedSessionFrames(for sessionId: String) {
        guard let continuation = sessionEventContinuations[sessionId] else { return }
        let parked = focusedStreamBinder.takeParkedFrames(for: sessionId)
        guard !parked.isEmpty else { return }
        ClientLog.info("Stream", "Draining parked focused session frames", metadata: [
            "sessionId": sessionId,
            "count": String(parked.count),
        ])
        for event in parked {
            continuation.yield(event)
        }
    }

    private func deferDisconnectSessionUntilLiveAudioStreamFinishes(_ claim: FocusedSessionContext) {
        let sessionId = claim.sessionId
        focusedStreamBinder.cancelDeferredDisconnect(of: sessionId)
        focusedStreamBinder.deferDisconnect(of: sessionId, until: Task { @MainActor [weak self] in
            while let self,
                  !Task.isCancelled,
                  self.audioPlayer.activeLiveTransportSessionID == sessionId {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self, !Task.isCancelled else { return }
            self.focusedStreamBinder.finishDeferredDisconnect(of: sessionId)
            // Re-validate after the wait: a newer owner may have claimed this
            // same session while audio drained, and its stream must survive.
            // (Focus on another session keeps the old per-session teardown.)
            if let focused = self.focusedSessionStore.focused,
               focused.sessionId == sessionId,
               focused != claim {
                return
            }
            self.disconnectSession(sessionId: sessionId)
        })
    }

    private func disconnectSessionResources(for sessionId: String) {
        closeSessionStreamContinuations(sessionId)
        messageQueueStore.clear(sessionId: sessionId)
        sessionUsageMetrics.forget(sessionId: sessionId)
    }

    /// Resolve the workspace needed to bind a session stream during deep-link or notification re-entry.
    /// Permission-gate app events can arrive before the session summary is cached, so pending UI state is a valid source.
    func sessionReentryWorkspaceId(for sessionId: String, workspaceIdHint: String? = nil) -> String? {
        if let workspaceId = normalizedWorkspaceId(sessionStore.session(id: sessionId)?.workspaceId) {
            return workspaceId
        }
        if let workspaceId = normalizedWorkspaceId(workspaceIdHint) {
            return workspaceId
        }
        if let workspaceId = normalizedWorkspaceId(askRequestStore.pending(for: sessionId)?.workspaceId) {
            return workspaceId
        }
        return extensionDialogs.requests(for: sessionId)
            .compactMap { normalizedWorkspaceId($0.workspaceId) }
            .first
    }

    private func normalizedWorkspaceId(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    /// Focus the connection on a session for command routing (prompt/stop/etc).
    ///
    /// Unlike `disconnectSession`, this does NOT close the previous session stream
    /// continuations or tear down streams. The previous session's ChatSessionManager keeps
    /// receiving events via its per-session continuation and coalescer/reducer.
    func focusSession(_ sessionId: String) {
        applyFocus(sessionId, startsClaim: false)
    }

    /// Focus `sessionId` and start a new ownership claim on it. Only the holder
    /// of the returned claim may release the focus with `releaseFocusedSession`;
    /// an older claim on the same session (a stale chat runtime) stops matching
    /// until that newer claim is released (see `releaseFocusedSession`).
    func claimFocusedSession(
        _ sessionId: String,
        holder: FocusClaimHolder? = nil
    ) -> FocusedSessionContext? {
        applyFocus(sessionId, startsClaim: true, holder: holder)
    }

    /// Release focus and its session stream only if `claim` is still current.
    /// A stale claim is a no-op for the stream, so a destroyed or superseded
    /// chat runtime can never tear down the stream of a newer owner of the same
    /// session. When an older runtime for the same session is still mounted
    /// (a layout swap briefly mounted a duplicate chat that is now leaving),
    /// focus and the stream go back to it instead of being closed.
    func releaseFocusedSession(_ claim: FocusedSessionContext) {
        guard focusedSessionStore.isCurrent(claim) else {
            focusedSessionStore.forget(claim)
            recordFocusArbitration(
                outcome: "stale_release_ignored",
                previousSessionId: claim.sessionId,
                nextSessionId: focusedSessionId ?? "none",
                context: "release"
            )
            return
        }
        if !focusedStreamBinder.externalOpenClaimBlocks(claim.sessionId),
           let holder = focusedSessionStore.handBack(from: claim) {
            recordFocusArbitration(
                outcome: "handed_back",
                previousSessionId: claim.sessionId,
                nextSessionId: claim.sessionId,
                context: "release"
            )
            holder.regain()
            return
        }
        if audioPlayer.activeLiveTransportSessionID == claim.sessionId {
            // Focus stays on the released claim until audio drains, but its
            // runtime is gone: it must never be kept for a later hand-back.
            focusedSessionStore.detachHolder(from: claim)
            deferDisconnectSessionUntilLiveAudioStreamFinishes(claim)
            return
        }
        disconnectSession(sessionId: claim.sessionId)
    }

    /// Whether `sessionId` is focused and its URL-bound socket is live. A chat
    /// can still read `.streaming` after the socket dropped or focus moved; turn
    /// dispatch checks this instead of the runtime's entry state alone.
    func focusedStreamLiveness(sessionId: String) -> FocusedStreamLiveness {
        guard focusedSessionStore.isFocused(sessionId),
              focusedStreamBinder.isBound,
              focusedStreamBinder.boundSessionId == sessionId,
              let wsClient else {
            return .down
        }
        switch wsClient.status {
        case .connected:
            return .connected
        case .connecting, .reconnecting:
            return .recovering
        case .disconnected:
            return .down
        }
    }

    @discardableResult
    private func applyFocus(
        _ sessionId: String,
        startsClaim: Bool,
        holder: FocusClaimHolder? = nil
    ) -> FocusedSessionContext? {
        guard !focusedStreamBinder.externalOpenClaimBlocks(sessionId) else {
            recordExternalSessionOpenClaimRefusal(sessionId, context: "focus")
            return nil
        }
        focusedStreamBinder.cancelDeferredDisconnect(of: sessionId)
        let previousSessionId = focusedSessionId
        if previousSessionId != sessionId {
            if let previousSessionId {
                focusedStreamBinder.dropParkedFrames(for: previousSessionId)
            }
            recordFocusArbitration(
                outcome: "requested",
                previousSessionId: previousSessionId,
                nextSessionId: sessionId,
                context: "focus"
            )
            // Stop the old focused-session watchdog before switching command
            // routing. Pending AskCard state already lives in AskRequestStore.
            silenceWatchdog.stop()
        }

        let context = startsClaim
            ? focusedSessionStore.claim(sessionId: sessionId, holder: holder)
            : focusedSessionStore.focus(sessionId: sessionId)
        sessionStore.setViewingSession(sessionId)
        // Reset per-connection chat state for a newly focused session. Re-focusing the
        // session already in focus (a chat coming back from a reader pushed over it)
        // keeps its state: the stream never dropped, so no `connected` follows to refill
        // the slash command list the reset would empty.
        // Sheet-backed extension dialogs are derived from extensionDialogs.
        if previousSessionId != sessionId {
            chatState.resetSessionState()
        }

        syncActiveAskWorkspaceSummary()
        return context
    }

    /// Re-establish command routing before a session view re-enters foreground interaction.
    ///
    /// If we already know the split-stream endpoint for an active session, eagerly
    /// reopen the transport so toolbar actions like Stop work immediately while the
    /// chat view's async connect loop is still spinning up its per-session timeline.
    func prepareForSessionReentry(
        _ sessionId: String,
        workspaceIdHint: String? = nil
    ) {
        // Do not settle the claim here. Same-session re-entry is already
        // unblocked; releasing on appear re-opens the steal window before
        // streamSession binds.
        bindSessionForReentry(sessionId, workspaceIdHint: workspaceIdHint)
    }

    private func bindSessionForReentry(_ sessionId: String, workspaceIdHint: String?) {
        _onPrepareForSessionReentryForTesting?(sessionId)
        guard !focusedStreamBinder.externalOpenClaimBlocks(sessionId) else {
            recordExternalSessionOpenClaimRefusal(sessionId, context: "reentry")
            return
        }
        focusSession(sessionId)

        let session = sessionStore.session(id: sessionId)
        guard hasRequiredSplitStreamCapabilities, session?.status != .stopped else {
            return
        }

        guard let resolvedScope = sessionReentryWorkspaceId(
            for: sessionId,
            workspaceIdHint: workspaceIdHint
        ).map(SessionRouteScope.workspace) else { return }

        prepareFocusedSessionStreamEndpoint(sessionId: sessionId, routeScope: resolvedScope)
        connectStream()
    }

    /// Notification / deep-link open: focus first, then hydrate pending dialogs.
    ///
    /// If `/dialogs` is the first place we learn the workspace, re-enter so a
    /// live session can bind its stream after the ask card is restored.
    /// The caller refreshes the session record first
    /// (`refreshSessionRecordIfPossible`), so its scoped-lock gate runs before
    /// anything here focuses the session.
    func prepareExternalSessionOpen(
        sessionId: String,
        workspaceIdHint: String? = nil
    ) async {
        // Claim before the first await: the timeline prefetch and dialog
        // hydration below are exactly the window in which a still-mounted
        // ChatViewController for another session re-enters and steals the transport.
        focusedStreamBinder.beginExternalOpenClaim(for: sessionId, window: effectiveExternalSessionOpenClaimWindow)
        sessionStore.activeSessionId = sessionId
        await prefetchSessionTimelineIfPossible(sessionId: sessionId)
        let initialWorkspaceId = sessionReentryWorkspaceId(
            for: sessionId,
            workspaceIdHint: workspaceIdHint
        )
        bindSessionForReentry(sessionId, workspaceIdHint: initialWorkspaceId)
        await hydrateSessionDialogs(sessionId: sessionId)
        let resolvedWorkspaceId = sessionReentryWorkspaceId(
            for: sessionId,
            workspaceIdHint: initialWorkspaceId
        )
        if resolvedWorkspaceId != initialWorkspaceId {
            bindSessionForReentry(sessionId, workspaceIdHint: resolvedWorkspaceId)
        }
        // Re-assert the active session: a losing ChatViewController's connect loop can
        // still have overwritten this pointer during the awaits above.
        sessionStore.activeSessionId = sessionId
    }

    /// The open of a session whose record and workspace are already loaded:
    /// everything `prepareExternalSessionOpen` does before its first network
    /// read, so the route can be pushed now. The claim keeps a still-mounted
    /// chat for another session from stealing the transport until the target
    /// mounts. `completeExternalSessionOpen` finishes the rest.
    func beginExternalSessionOpen(sessionId: String, workspaceIdHint: String? = nil) {
        focusedStreamBinder.beginExternalOpenClaim(for: sessionId, window: effectiveExternalSessionOpenClaimWindow)
        sessionStore.activeSessionId = sessionId
        bindSessionForReentry(
            sessionId,
            workspaceIdHint: sessionReentryWorkspaceId(for: sessionId, workspaceIdHint: workspaceIdHint)
        )
    }

    /// The network half of `prepareExternalSessionOpen` for an open that
    /// `beginExternalSessionOpen` already routed: hydrate pending dialogs,
    /// binding again when they name a new workspace. The chat on screen loads
    /// its own timeline, so this does not prefetch one: a late prefetch could
    /// overwrite a newer cache. It does not re-assert the active session: the
    /// route is up, and the person may have moved on while the read ran.
    func completeExternalSessionOpen(sessionId: String, workspaceIdHint: String? = nil) async {
        let initialWorkspaceId = sessionReentryWorkspaceId(for: sessionId, workspaceIdHint: workspaceIdHint)
        await hydrateSessionDialogs(sessionId: sessionId)
        let resolvedWorkspaceId = sessionReentryWorkspaceId(for: sessionId, workspaceIdHint: initialWorkspaceId)
        if resolvedWorkspaceId != initialWorkspaceId {
            bindSessionForReentry(sessionId, workspaceIdHint: resolvedWorkspaceId)
        }
    }

    /// Load current session JSON so tap does not trust a stale cached status.
    /// Failure keeps the cached row; it must not block ask-card hydration.
    func refreshSessionRecordIfPossible(sessionId: String) async {
        _ = await loadSessionRecord(sessionId: sessionId)
    }

    /// What reading one session record from the server came to.
    enum SessionRecordLoad: Equatable {
        /// The record is in the session store.
        case loaded
        /// The server answered that it has no such session (404).
        case notFound
        /// No answer: no client, a network error, or another failure.
        case failed
    }

    /// `refreshSessionRecordIfPossible` that says how the read ended, for a caller that must tell a
    /// session the server does not have from a server it could not ask.
    func loadSessionRecord(sessionId: String, asksAgain: Bool = true) async -> SessionRecordLoad {
        let askedAt = Date()
        do {
            let session: Session
            if let fetchHook = _getSessionRecordForTesting {
                session = try await fetchHook(sessionId)
            } else if let apiClient {
                session = try await apiClient.getSessionRecord(sessionId: sessionId)
            } else {
                return .failed
            }
            // Deleted or archived while this answer was on its way: only a new one says which. Once:
            // with the clock set back, every answer looks older than the deletion.
            guard sessionStore.upsertFetched(session, askedAt: askedAt) else {
                return asksAgain ? await loadSessionRecord(sessionId: sessionId, asksAgain: false) : .failed
            }
            rememberSessionParent(session)
            return .loaded
        } catch {
            recordRefreshEvent(
                "session_record.refresh_failed",
                level: .warning,
                metadata: Self.refreshErrorMetadata(error)
            )
            guard Self.isNotFoundError(error) else { return .failed }
            // Gone for good, also where an archive had only taken it off the lists.
            if let serverId = currentServerId { await timelineCache.dropSessions([sessionId], serverId: serverId) }
            return .notFound
        }
    }

    /// Warm the timeline cache so ChatViewController's normal connect path is not blank
    /// while the focused session WebSocket is opening.
    func prefetchSessionTimelineIfPossible(sessionId: String) async {
        // A trace is cached under its server so Remove Server can delete it.
        guard let serverId = currentServerId,
              let apiClient,
              let routeScope = sessionStore.routeScope(for: sessionId) else { return }
        let askedAt = Date()
        do {
            let session: Session
            let trace: [TraceEvent]
            var page: TracePageMetadata?
            do {
                let response = try await apiClient.getSessionTracePage(
                    scope: routeScope,
                    sessionId: sessionId,
                    previewBytes: 4_096
                )
                session = response.session
                trace = response.trace
                page = response.page
            } catch {
                guard IOSChatSessionRuntimeAdapter.shouldFallbackToFullTrace(error) else { throw error }
                let fallback = try await apiClient.getSession(
                    scope: routeScope,
                    sessionId: sessionId,
                    traceView: .full
                )
                session = fallback.session
                trace = fallback.trace
                page = nil
            }
            guard sessionStore.upsertFetched(session, askedAt: askedAt) else { return }
            await timelineCache.saveTrace(
                sessionId,
                serverId: serverId,
                events: trace,
                page: page
            )
        } catch {
            recordRefreshEvent(
                "session_trace.prefetch_failed",
                level: .warning,
                metadata: Self.refreshErrorMetadata(error)
            )
        }
    }

    func disconnectSession(sessionId: String) {
        focusedStreamBinder.cancelDeferredDisconnect(of: sessionId)
        let isFocusedSession = focusedSessionId == sessionId

        if isFocusedSession {
            cancelDeferredQueueSync()
            commands.failAllTurnSends(error: WebSocketError.notConnected)
            commands.failAllCommands(error: WebSocketError.notConnected)
            setFocusedSessionStreamRecovering(false, sessionId: sessionId)
        }

        disconnectSessionResources(for: sessionId)

        guard isFocusedSession else { return }

        // Pending AskCard state already lives in AskRequestStore and will be
        // visible again when focus returns to this session.

        focusedSessionStore.clear()
        sessionStore.setViewingSession(nil)
        sessionStreamCoordinator.noteStreamDisconnected()
        silenceWatchdog.stop()
        chatState.resetSessionState()

        disconnectStream()

        // Don't end Live Activity on disconnect — it should persist
        // on Lock Screen until the session actually ends.
    }

    /// Disconnect from the current session stream.
    func disconnectSession() {
        guard let focusedSessionId else {
            cancelDeferredQueueSync()
            commands.failAllTurnSends(error: WebSocketError.notConnected)
            commands.failAllCommands(error: WebSocketError.notConnected)
            return
        }
        disconnectSession(sessionId: focusedSessionId)
    }

    // MARK: - Actions (delegated to MessageSender)

    /// Split streams bind the destination in the URL, so the envelope override
    /// cannot redirect a frame. Repair a stale binding before any turn command.
    private func prepareFocusedSessionBindingForSendIfNeeded(
        sessionIdOverride: String?
    ) throws {
        guard let requestedSessionId = sessionIdOverride,
              focusedStreamBinder.isBound,
              let boundSessionId = focusedStreamBinder.boundSessionId,
              boundSessionId != requestedSessionId else {
            return
        }

        prepareForSessionReentry(
            requestedSessionId,
            workspaceIdHint: sessionReentryWorkspaceId(for: requestedSessionId)
        )

        guard focusedStreamBinder.isBound,
              focusedStreamBinder.boundSessionId == requestedSessionId else {
            throw FocusedSessionBindingError.rebindUnavailable(
                requestedSessionId: requestedSessionId,
                boundSessionId: boundSessionId
            )
        }
    }

    func sendPrompt(_ text: String, attachments: [ChatAttachmentRef]? = nil, context: [PromptContextItem]? = nil, streamingBehavior: StreamingBehavior? = nil, clientTurnId: String? = nil, sessionIdOverride: String? = nil) async throws {
        try prepareFocusedSessionBindingForSendIfNeeded(sessionIdOverride: sessionIdOverride)
        try await sender.sendPrompt(text, attachments: attachments, context: context, streamingBehavior: streamingBehavior, clientTurnId: clientTurnId, sessionIdOverride: sessionIdOverride)
    }

    func sendStop(sessionIdOverride: String? = nil) async throws {
        try prepareFocusedSessionBindingForSendIfNeeded(sessionIdOverride: sessionIdOverride)
        try await sender.sendStop(sessionIdOverride: sessionIdOverride)
    }

    func send(_ message: ClientMessage) async throws { try await sender.send(message) }

    func requestState() async throws { try await sender.requestState() }

    func requestMessageQueue(timeout: Duration = MessageSender.commandRequestTimeoutDefault, sessionIdOverride: String? = nil) async throws {
        try await sender.requestMessageQueue(timeout: timeout, sessionIdOverride: sessionIdOverride)
    }

    func removeQueuedMessage(itemId: String, sessionIdOverride: String? = nil) async throws {
        try await sender.removeQueuedMessage(itemId: itemId, sessionIdOverride: sessionIdOverride)
    }

    func takeMessageQueue(sessionIdOverride: String? = nil) async throws -> MessageQueueState {
        try await sender.takeMessageQueue(sessionIdOverride: sessionIdOverride)
    }

    func getReturnedMessages(sessionIdOverride: String? = nil) async throws -> [MessageQueueItem] {
        try await sender.getReturnedMessages(sessionIdOverride: sessionIdOverride)
    }

    func takeReturnedMessage(itemId: String, sessionIdOverride: String? = nil) async throws -> Bool {
        try await sender.takeReturnedMessage(itemId: itemId, sessionIdOverride: sessionIdOverride)
    }

    func sendCommandAwaitingResult(
        command: String,
        timeout: Duration = MessageSender.commandRequestTimeoutDefault,
        message: (String) -> ClientMessage
    ) async throws -> JSONValue? {
        try await sender.sendCommandAwaitingResult(command: command, timeout: timeout, message: message)
    }

    func getForkMessages() async throws -> [ForkMessage] { try await sender.getForkMessages() }

    func respondToExtensionUI(
        id: String,
        sessionId: String,
        payload: ExtensionUIResponsePayload
    ) async throws {
        let routeScope = sessionStore.routeScope(for: sessionId)

        let focusedStreamReady = isFocusedSession(sessionId) && wsClient?.status == .connected
        if !focusedStreamReady, let routeScope, apiClient != nil {
            try await respondToExtensionUI(
                routeScope: routeScope,
                sessionId: sessionId,
                id: id,
                payload: payload
            )
            return
        }

        if offersAskAnswers {
            do {
                // The host may read picked files again before it takes the answer.
                _ = try await sender.sendCommandAwaitingResult(
                    command: "extension_ui_response",
                    timeout: .seconds(60),
                    sessionIdOverride: sessionId
                ) { requestId in
                    .extensionUIResponse(
                        id: id,
                        value: payload.value,
                        confirmed: payload.confirmed,
                        cancelled: payload.cancelled,
                        requestId: requestId
                    )
                }
            } catch CommandRequestError.rejected(_, let reason?) {
                throw AskAnswerRefused(words: reason)
            }
        } else {
            try await sender.dispatchSend(
                .extensionUIResponse(
                    id: id,
                    value: payload.value,
                    confirmed: payload.confirmed,
                    cancelled: payload.cancelled,
                    requestId: UUID().uuidString
                ),
                sessionIdOverride: sessionId
            )
        }
        clearExtensionDialog(id: id)
        clearAskRequest(id: id)
    }

    func _setActiveSessionIdForTesting(_ sessionId: String?) {
        if let sessionId {
            focusedSessionStore.focus(sessionId: sessionId)
            sessionStore.setViewingSession(sessionId)
        } else {
            focusedSessionStore.clear()
            sessionStore.setViewingSession(nil)
        }
    }

    /// A new live socket's access for `role`: its renewer, and the token it opens with.
    func streamAccess(role: String) -> (renewer: StreamAuthRenewer?, token: @Sendable () async throws -> String) {
        let session = httpAuthSession, fallback = credentials?.effectiveAccessToken ?? ""
        return (.forSession(session, streamRole: role), { try await session?.currentAccessToken() ?? fallback })
    }

    func makeDictationStreamClient() -> DictationStreamClient? {
        guard let selection = endpointSelection,
              let credentials else { return nil }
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
        let client = DictationStreamClient(
            baseURL: selection.baseURL,
            token: credentials.effectiveAccessToken,
            tlsCertFingerprint: credentials.normalizedTLSCertFingerprint,
            tlsServerName: selection.tlsServerName,
            tunnelRoute: route.configuredTunnelRoute,
            currentTokenProvider: currentTokenProvider,
            refreshTokenProvider: refreshTokenProvider,
            authRenewer: .forSession(httpAuthSession, streamRole: "dictation")
        )
        client?.aiSharing = aiSharing
        activeDictationClient = client
        return client
    }

    /// A second stream to a session that carries its Live Voice call and audio. It must not
    /// steal the focused chat WebSocket, and the connection keeps no reference to it: the
    /// call's channel owns it, so changing the focused session or the active server never
    /// touches a running call.
    func makeLiveVoiceWebSocketClient(sessionId: String, routeScope: SessionRouteScope) -> WebSocketClient? {
        guard let selection = endpointSelection,
              let credentials,
              let streamURL = FocusedSessionStreamBinder.streamURL(
                  selection: selection,
                  sessionId: sessionId,
                  routeScope: routeScope
              ) else {
            return nil
        }

        let client = WebSocketClient(
            credentials: credentials,
            preferredEndpoint: selection,
            diagnosticRole: "live_voice",
            diagnosticRemoteIdentity: nil,
            tlsCertFingerprint: credentials.normalizedTLSCertFingerprint,
            tlsServerName: selection.tlsServerName,
            authSession: httpAuthSession,
            authRenewer: .forSession(httpAuthSession, streamRole: "live_voice")
        )
        client.aiSharing = aiSharing
        client.setPreferredEndpoint(selection)
        client.setStreamURL(streamURL, sessionId: sessionId, workspaceId: routeScope.workspaceId)
        return client
    }

    // MARK: - Reconnect State (used by ServerConnection+Refresh)

    /// Reentrancy guard — prevents concurrent `reconnectIfNeeded` calls.
    var foregroundRecoveryInFlight = false
    /// A foreground arrived while a recovery ran; that recovery runs once more.
    var foregroundRecoveryRequestedAgain = false

    /// Skip expensive list refreshes when data was synced very recently.
    static let listRefreshMinimumInterval: TimeInterval = 120

    /// Shared in-flight tasks to coalesce overlapping refresh requests.
    var sessionListRefreshTask: Task<Void, Never>?
    var workspaceCatalogRefreshTask: Task<Void, Never>?
    var lockAncestorState = LockAncestorRefreshState()
    var listRefreshGeneration: UInt64 = 0
    /// Workspaces a route or pin named that the catalog did not hold, each
    /// read for once (`refreshCatalog(forUnknownWorkspace:)`).
    @ObservationIgnored var catalogRereadWorkspaceIds: Set<String> = []

    var workspaceGitSummaryRefreshTasks: [String: Task<Void, Never>] = [:]

    var workspaceGitSummaryRefreshGeneration: [String: UInt64] = [:]
    var workspaceGitSummaryRefreshDebounce: Duration = .seconds(2)

#if DEBUG
    /// Set the server ID for screenshot preview harness (no real credentials needed).
    func setPreviewServerId(_ id: String) {
        currentServerId = id
        prepareIconAssetCache(for: id)
        workspaceStore.setActiveServer(id)
    }

    /// Install a fixture-backed client so API-driven pages render without a server.
    func setPreviewAPIClient(_ client: APIClient) {
        client.aiSharing = aiSharing
        apiClient = client
    }

    func setAPIClientForTesting(_ client: APIClient?) {
        installAPIClient(client)
    }

    /// The state a refused refresh leaves behind, for a preview or a test that
    /// needs it without a server to refuse one.
    func setDevicePairingForTesting(_ state: DevicePairingState) {
        devicePairing = state
        rejectedDeviceId = state == .rejected ? (attachedDeviceId ?? credentials?.deviceCredential?.deviceId) : nil
    }

    func failTransportTerminallyForTesting() {
        route.invalidateTransportAfterTerminalFailure(
            APIError.server(status: 503, message: "test terminal failure")
        )
    }

    func setIconAssetCacheForTesting(_ cache: IconAssetCache?) {
        iconAssetCache = cache
    }

    func prepareFocusedSessionStreamEndpointForTesting(sessionId: String, workspaceId: String) {
        prepareFocusedSessionStreamEndpoint(sessionId: sessionId, routeScope: .workspace(workspaceId))
    }

    func prepareFocusedSessionStreamEndpointForTesting(sessionId: String, routeScope: SessionRouteScope) {
        prepareFocusedSessionStreamEndpoint(sessionId: sessionId, routeScope: routeScope)
    }

    /// Whether this server advertises the v2 Agent shape, for a test of the editor's gate.
    func setAgentCapabilitiesForTesting(_ offered: Bool) {
        var capabilities = serverCapabilities
            ?? ServerInfo.Capabilities(sessionStream: nil, dictationStream: nil, appEventStream: nil)
        capabilities.agentCapabilities = offered
            ? ServerInfo.CapabilityVersion(version: 2)
            : nil
        serverCapabilities = capabilities
    }

    /// What the server's host has (`capabilities.host`), on whatever capabilities the connection
    /// holds.
    func setHostCapabilityForTesting(_ host: ServerInfo.HostCapability) {
        var capabilities = serverCapabilities
            ?? ServerInfo.Capabilities(sessionStream: nil, dictationStream: nil, appEventStream: nil)
        capabilities.host = host
        serverCapabilities = capabilities
    }

    /// The conversation stream version (`capabilities.conversationStream`), on whatever
    /// capabilities the connection holds; nil removes it.
    func setConversationStreamVersionForTesting(_ version: Int?) {
        var capabilities = serverCapabilities
            ?? ServerInfo.Capabilities(sessionStream: nil, dictationStream: nil, appEventStream: nil)
        capabilities.conversationStream = version.map(ServerInfo.CapabilityVersion.init(version:))
        serverCapabilities = capabilities
    }

    /// The internal URL schemes the viewer shows (`capabilities.internalUrlViews`), on whatever
    /// capabilities the connection holds.
    func setInternalURLViewSchemesForTesting(_ schemes: [String]) {
        var capabilities = serverCapabilities
            ?? ServerInfo.Capabilities(sessionStream: nil, dictationStream: nil, appEventStream: nil)
        capabilities.internalUrlViews = ServerInfo.InternalURLViewsCapability(version: 1, schemes: schemes)
        serverCapabilities = capabilities
    }

    func setSplitStreamCapabilitiesForTesting(
        sessionStream: Bool = true,
        dictationStream: Bool = false,
        appEventStream: Bool = false,
        appEventResume: Bool = false,
        durableSessions: Bool = false,
        speech: Bool = false,
        liveVoice: Bool = false,
        pushRelay: URL? = nil,
        pins: Bool = false,
        pinTargets: [String]? = nil,
        promptContext: Bool = false,
        uploads: Bool = true,
        features: [String: Bool]? = nil,
        pluginSidebar: [PluginScreenSidebarEntry]? = nil,
        pluginServerMenu: [PluginScreenSidebarEntry]? = nil,
        pluginChat: [PluginScreenSidebarEntry]? = nil,
        pluginPlaces: [PluginScreenSidebarEntry]? = nil
    ) {
        func version(_ enabled: Bool) -> ServerInfo.CapabilityVersion? {
            enabled ? ServerInfo.CapabilityVersion(version: 1) : nil
        }
        let capabilities = ServerInfo.Capabilities(
            sessionStream: version(sessionStream),
            dictationStream: version(dictationStream),
            appEventStream: appEventStream
                ? ServerInfo.CapabilityVersion(version: appEventResume ? 2 : 1)
                : nil,
            sessionEngines: ServerInfo.SessionEnginesCapability(
                version: 1,
                default: (durableSessions ? SessionEngine.durable : .classic).rawValue
            ),
            speech: version(speech),
            liveVoice: version(liveVoice),
            pushNotifications: pushRelay.map {
                ServerInfo.PushNotificationsCapability(version: 1, relay: $0.absoluteString)
            }
        )
        serverCapabilities = capabilities
        serverCapabilities?.pins = pinTargets.map { ServerInfo.PinsCapability(version: 0, targets: $0) }
            ?? (pins ? ServerInfo.PinsCapability(version: 3) : nil)
        serverCapabilities?.features = features
        serverCapabilities?.pluginSidebar = pluginSidebar
        serverCapabilities?.pluginServerMenu = pluginServerMenu
        serverCapabilities?.pluginChat = pluginChat
        serverCapabilities?.pluginPlaces = pluginPlaces
        serverCapabilities?.promptContext = version(promptContext)
        serverCapabilities?.uploadProtocol = uploads
            ? ServerInfo.UploadProtocolInfo(version: 1, maxFileBytes: nil, maxTurnBytes: nil)
            : nil
        dictationStreamUnsupportedByEndpoint = false
        missingRequiredSplitStreamCapabilities = capabilities.missingRequiredSplitStreamCapabilities
        streamCapabilitiesLoaded = true
    }
#endif
}
