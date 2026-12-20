import os.log
import UIKit

private let appLog = Logger(subsystem: AppIdentifiers.subsystem, category: "App")
private let lifecycleSignposter = OSSignposter(
    subsystem: AppIdentifiers.subsystem,
    category: "AppLifecyclePerf"
)
#if DEBUG
/// Bounded scene-transition state for the DEBUG/E2E accessibility probe.
/// It deliberately excludes user, server, workspace, and session values.
@MainActor
final class E2ELifecycleDiagnostics {
    static let shared = E2ELifecycleDiagnostics()

    private(set) var sequence = 0
    private(set) var backgroundCompleted = 0
    private(set) var activeCompleted = 0
    private(set) var backgroundDurationMs = 0
    private(set) var activeDurationMs = 0
    private(set) var phase = "unknown"
    private(set) var step = "unknown"

    func record(phase: String, step: String) {
        sequence &+= 1
        self.phase = phase
        self.step = step
    }

    /// Completion is recorded at the full app-owned synchronous scene-handler
    /// boundary. It excludes system scene delivery and asynchronous reconnect work.
    func complete(phase: String, durationMs: Int) {
        let boundedDurationMs = min(60_000, max(0, durationMs))
        switch phase {
        case "background":
            backgroundCompleted &+= 1
            backgroundDurationMs = boundedDurationMs
        case "active":
            activeCompleted &+= 1
            activeDurationMs = boundedDurationMs
        default:
            break
        }
    }

    var accessibilityValue: String {
        "seq=\(sequence) phase=\(phase) step=\(step) bgCompleted=\(backgroundCompleted) activeCompleted=\(activeCompleted) bgMs=\(backgroundDurationMs) activeMs=\(activeDurationMs)"
    }
}
#endif

/// Gate reconnect work so foreground transitions only trigger recovery
/// after an actual background cycle (not every inactive↔active bounce).
struct ForegroundReconnectGate {
    private(set) var hasEnteredBackground = false

    mutating func shouldReconnect(for phase: AppPhase) -> Bool {
        switch phase {
        case .background:
            hasEnteredBackground = true
            return false

        case .active:
            let shouldReconnect = hasEnteredBackground
            hasEnteredBackground = false
            return shouldReconnect

        case .inactive:
            return false
        }
    }
}

/// What the server and SSH terminal connections do when the app scene enters
/// the background.
enum BackgroundConnectionPlan: Equatable {
    /// The process keeps running (the Mac): nothing closes, nothing waits.
    case keepOpen
    /// Agents are working: hold the sockets in a background task until they finish.
    case keepAliveForAgents
    /// Live streamed audio drains over the focused stream under the audio mode.
    case drainLiveAudio
    /// Idle: close the sockets after a short grace a quick return cancels.
    case closeAfterGrace

    static func resolve(
        suspendsInBackground: Bool,
        hasActiveAgent: Bool,
        hasLiveAudio: Bool
    ) -> Self {
        guard suspendsInBackground else { return .keepOpen }
        if hasActiveAgent { return .keepAliveForAgents }
        if hasLiveAudio { return .drainLiveAudio }
        return .closeAfterGrace
    }
}

/// A `[[link]]` that matched more than one resource; the user picks one.
struct LaunchRefreshTelemetryOutcome: Equatable, Sendable {
    let overall: String
    let workspace: String
    let session: String

    static func resolve(
        selectedServerReady: Bool,
        workspaceFailed: Bool,
        sessionFailed: Bool
    ) -> Self {
        guard selectedServerReady else {
            return Self(
                overall: "offline_cache_only",
                workspace: "not_attempted",
                session: "not_attempted"
            )
        }

        let workspace = workspaceFailed ? "failure" : "success"
        let session = sessionFailed ? "failure" : "success"
        let overall: String
        switch (workspaceFailed, sessionFailed) {
        case (false, false):
            overall = "online_refresh_ok"
        case (true, true):
            overall = "offline_cache_only"
        default:
            overall = "online_refresh_partial"
        }
        return Self(overall: overall, workspace: workspace, session: session)
    }
}

/// Waits for data protection to unlock app files and Keychain items. iOS can
/// launch Oppi in the background while the device is locked (a Live Activity
/// push-to-start, a locked install); reads made then fail.
@MainActor
enum ProtectedDataAvailability {
    /// Returns now when protected data is readable, else once it is.
    static func wait() async {
        while !UIApplication.shared.isProtectedDataAvailable {
            await nextCheck()
        }
    }

    /// Returns at the next unlock or the next time the app becomes active. A
    /// suspended app misses the unlock notification, so opening it after
    /// unlocking must check again.
    private static func nextCheck() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let observers = ObserverTokens()
            for name in [
                UIApplication.protectedDataDidBecomeAvailableNotification,
                UIApplication.didBecomeActiveNotification,
            ] {
                observers.tokens.append(NotificationCenter.default.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { _ in
                    MainActor.assumeIsolated {
                        guard !observers.tokens.isEmpty else { return }
                        observers.tokens.forEach(NotificationCenter.default.removeObserver)
                        observers.tokens = []
                        continuation.resume()
                    }
                })
            }
        }
    }

    @MainActor private final class ObserverTokens {
        var tokens: [NSObjectProtocol] = []
    }
}

/// The app: its scoped services, launch, scene phases, diagnostics, and
/// memory. Every open (URLs, notification taps, Siri, controls, links) goes to
/// the window's `AppOpener`; the UIKit scene (`SceneDelegate`) owns the window
/// and forwards URLs and phases, and `AppRootViewController` owns what the
/// window shows.
@MainActor @Observable
final class OppiApp {
    let root: AppRootEnvironment
    private var coordinator: ConnectionCoordinator { root.coordinator }
    private var navigation: SceneNavigation { root.navigation }
    private var composerDraftStore: ComposerDraftStore { root.composerDraftStore }
    private var opener: AppOpener { root.opener }

    /// Convenience accessor — most lifecycle code targets the active connection.
    private var connection: ServerConnection { coordinator.activeConnection }
    private var serverStore: ServerStore { coordinator.serverStore }

    /// Launch could not read the pairing list with protected data available.
    /// The root shows an error with Retry instead of onboarding.
    private(set) var pairedServersUnavailable = false

    @ObservationIgnored private let navigationRouteTelemetry = NavigationRouteTelemetryCoalescer()
    @ObservationIgnored private let mainThreadLagWatchdog = MainThreadLagWatchdog()
    @ObservationIgnored private var foregroundReconnectGate = ForegroundReconnectGate()
    @ObservationIgnored private let backgroundKeepAlive = BackgroundKeepAlive()
    @ObservationIgnored private var scenePhase: AppPhase = .inactive
    @ObservationIgnored private var appEventObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var hasConnectedScene = false
    @ObservationIgnored private var pairedServerLoad: Task<Void, Never>?
    @ObservationIgnored private var pairedServerRetry: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var pairedServerRetryObservers: [NSObjectProtocol] = []

    init() {
        FeatureEducationTips.configure()
        LocalHTTPCache.disableDiskCacheAndPurgeLeftovers()
        FileBrowserViewOptionsStore.removeRetiredKeys()
        let serverStore: ServerStore
        #if DEBUG
        if LocalServerSocketPath.debugDataDirOverride() != nil {
            serverStore = ServerStore(inMemoryOnlyForLocalQA: true)
        } else {
            serverStore = ServerStore()
        }
        #else
        serverStore = ServerStore()
        #endif
        // This iPhone's host is built and listed only while `PlatformCapabilities.onDeviceHost`.
        let coordinator = ConnectionCoordinator(
            serverStore: serverStore,
            seenStorage: SessionSeenLedgerStorage(defaults: .standard),
            deviceHost: DeviceHostProvision.appDefault()
        )
        // One AppState for the app; the window's navigation reads it as `app`.
        let navigation = SceneNavigation(app: AppState())
        let composerDraftStore = ComposerDraftStore()
        // One Live Voice call for the app. Removing its server ends it, and dictation
        // anywhere waits while it holds the microphone.
        let liveVoiceCalls = LiveVoiceCallCenter()
        coordinator.liveVoiceCalls = liveVoiceCalls
        navigation.app.onServerChosen = { AppPreferences.LastActiveServer.set($0) }
        VoiceInputManager.shared.liveVoiceCalls = liveVoiceCalls
        // The opener exists before any scene connects, so a notification
        // response or scene URL delivered during launch has its owner.
        let opener = AppOpener(
            coordinator: coordinator,
            navigation: navigation,
            composerDraftStore: composerDraftStore
        )
        root = AppRootEnvironment(
            coordinator: coordinator,
            navigation: navigation,
            themeStore: ThemeStore(),
            quickCommentTemplateStore: QuickCommentTemplateStore(),
            composerDraftStore: composerDraftStore,
            chatReaderPayloadStore: ChatReaderPayloadStore(),
            sessionRows: SessionRowDisplayStore(),
            liveVoiceCalls: liveVoiceCalls,
            opener: opener
        )
        // An invite or a background pairing deny can arrive before launch has
        // read the pairing list; acting on an unread store would miss servers.
        opener.awaitPairedServers = { [weak self] in await self?.loadPairedServers() }
        // This iPhone turned off: the window shows the server the coordinator moved to,
        // or, with none paired, onboarding (the local home once chosen).
        coordinator.onDeviceHostHidden = { [weak coordinator, weak navigation] in
            guard let coordinator, let navigation else { return }
            if let serverId = coordinator.activeServerId {
                navigation.recordChosenServer(serverId)
            } else if coordinator.serverStore.pairedRemoteServerCount == 0 {
                navigation.app.showOnboarding = true
            }
        }
    }

    /// The window's root: a debug harness chosen by launch arguments, else the app.
    func makeRootViewController() -> UIViewController {
#if DEBUG
        // The one app-side hook into clients/apple/OppiDebugHarness, which
        // only Debug builds compile (dev/testing/apple.md, "Debug harnesses").
        if let harness = DebugHarnessLaunch.rootViewController(root: root) {
            return harness
        }
#endif
        return AppRootViewController(app: self)
    }

    // MARK: - Scene

    /// The scene's window is up: wire the app-wide handlers and launch.
    func sceneDidConnect(sceneIdentifier: String) {
        guard !hasConnectedScene else { return }
        hasConnectedScene = true
        navigation.panes.connect(scene: sceneIdentifier)
        observeAppEvents()
        observeNavigation()
        RenderPreviewController.shared.start(coordinator: coordinator)
        PhoneToolsRelay.shared.start(coordinator: coordinator)
        recordDiagnosticContext(lifecycleEvent: "root", lifecycleStep: "appear")
        Task {
            await startApp()
            AgentShortcutPhrases.shared.refresh()
        }
    }

    func sceneWillEnterForeground() { changeScenePhase(to: .inactive) }
    func sceneDidBecomeActive() {
        changeScenePhase(to: .active)
        // A request whose server was unreachable retries here.
        opener.sceneDidBecomeActive()
        PairingApprovalController.shared.sceneDidBecomeActive(coordinator: coordinator)
        // Idle timer changes made in the background were held until now.
        ScreenAwakeController.shared.applicationDidBecomeActive()
        // Resume any Cohere model conversion that waited for foreground.
        if PlatformCapabilities.cohereDictation {
            CohereModelStore.shared.startConversionIfNeeded()
        }
    }
    func sceneWillResignActive() { changeScenePhase(to: .inactive) }
    func sceneDidEnterBackground() {
        opener.sceneDidEnterBackground()
        changeScenePhase(to: .background)
    }

    private func changeScenePhase(to phase: AppPhase) {
        guard phase != scenePhase else { return }
        scenePhase = phase
        handleScenePhase(phase)
        let renderPhase: RenderProviderFrame.Phase = switch phase {
        case .active: .active
        case .inactive: .inactive
        case .background: .background
        }
        RenderPreviewController.shared.scenePhaseChanged(renderPhase)
        // Nobody can answer a phone tool's or an MCP tool call's sheet from the background; servers hear the phase.
        if phase == .background {
            ApprovalQueues.phoneTools.appEnteredBackground()
            ApprovalQueues.deviceMcp.appEnteredBackground()
        }
        PhoneToolsRelay.shared.scenePhaseChanged(PhoneToolsProviderFrame.Phase(rawValue: renderPhase.rawValue) ?? .inactive)
    }

    // MARK: - App-wide events

    private func observeAppEvents() {
        observeAppEvent(UIApplication.didReceiveMemoryWarningNotification) { app, _ in
            app.handleMemoryWarning()
        }
        // A deleted session's chat leaves every pane.
        observeAppEvent(ServerConnection.sessionDeletedNotification) { app, notification in
            guard let serverId = notification.userInfo?["serverId"] as? String,
                  let sessionId = notification.userInfo?["sessionId"] as? String else { return }
            app.navigation.removeSessionRoute(serverId: serverId, sessionId: sessionId)
        }
        // A workspace deleted elsewhere (another device, the CLI) is left as
        // after this device's own delete.
        observeAppEvent(ServerConnection.workspaceDeletedNotification) { app, notification in
            guard let serverId = notification.userInfo?["serverId"] as? String,
                  let workspaceId = notification.userInfo?["workspaceId"] as? String else { return }
            app.navigation.leaveDeletedWorkspace(serverId: serverId, workspaceId: workspaceId)
        }
        observeAppEvent(AppFont.didRebuildNotification) { _, _ in
            MarkdownSegmentCache.shared.clearAll()
            ToolRowRenderCache.evictAll()
        }
        // Message fonts bake the Dynamic Type size in at rebuild.
        observeAppEvent(UIContentSizeCategory.didChangeNotification) { _, _ in
            AppFont.rebuild()
        }
    }

    private func observeAppEvent(
        _ name: Notification.Name,
        perform: @escaping @MainActor (OppiApp, Notification) -> Void
    ) {
        appEventObservers.append(NotificationCenter.default.addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Delivered on the main queue, where it stays.
            nonisolated(unsafe) let notification = notification
            MainActor.assumeIsolated {
                guard let self else { return }
                perform(self, notification)
            }
        })
    }

    /// Navigation changes feed the crash context and route telemetry.
    private func observeNavigation() {
        let navigation = navigation
        recordNavigationChanges("launch_phase") { navigation.app.launchPhase }
        recordNavigationChanges("onboarding") { navigation.app.showOnboarding }
        recordNavigationChanges("quick_session") { navigation.showQuickSession }
        recordNavigationChanges("place") { navigation.currentPlace }
        recordNavigationChanges("workspace_stack_depth") { navigation.workspaceStackRouteElements.count }
        recordNavigationChanges("stack_destination") { navigation.workspaceStackDiagnosticContext }
        recordNavigationChanges("split_destination") { navigation.visibleSplitDiagnosticContext }
    }

    private func recordNavigationChanges<Value: Equatable & Sendable>(
        _ step: String,
        of value: @escaping @MainActor @Sendable () -> Value
    ) {
        onChange(of: value) { app in
            app.recordDiagnosticContext(lifecycleEvent: "navigation", lifecycleStep: step)
        }
    }

    /// Runs `perform` each time `value` changes, not for its first value.
    private func onChange<Value: Equatable & Sendable>(
        of value: @escaping @MainActor @Sendable () -> Value,
        perform: @escaping @MainActor (OppiApp) -> Void
    ) {
        Task { [weak self] in
            var previous: Value?
            for await current in Observations(value) {
                defer { previous = current }
                guard let previous, previous != current else { continue }
                guard let self else { return }
                perform(self)
            }
        }
    }

    @MainActor
    private func startApp() async {
        await performAppStartupWork()
        // Launch is over: the opener can now run what waited for it (a
        // cold-launch URL or notification tap included).
        opener.launchDidFinish()
    }

    /// Reads the pairing list once protected data is available. Launch and
    /// invites share the one read. A read that still fails (the device
    /// locked again in between, or a Keychain error) shows the launch error
    /// state, never onboarding, and reads again on Retry or the next unlock.
    @MainActor
    private func loadPairedServers() async {
        if pairedServerLoad == nil {
            pairedServerLoad = Task { @MainActor in
                await ProtectedDataAvailability.wait()
                serverStore.load()
                while serverStore.loadState != .loaded {
                    pairedServersUnavailable = true
                    await nextPairedServerLoadAttempt()
                    serverStore.load()
                }
                pairedServersUnavailable = false
                // Read with the pairings, so Settings counts them and a server finds its tunnel.
                if PlatformCapabilities.inAppWireGuard { coordinator.wireGuardProfiles.load() }
            }
        }
        await pairedServerLoad?.value
    }

    /// The launch error state's Retry: read the pairing list again now.
    func retryPairedServerLoad() {
        guard let continuation = pairedServerRetry else { return }
        pairedServerRetry = nil
        pairedServerRetryObservers.forEach(NotificationCenter.default.removeObserver)
        pairedServerRetryObservers = []
        continuation.resume()
    }

    /// Returns at Retry, the next unlock, or the next time the app becomes
    /// active (a suspended app misses the unlock), whichever comes first.
    private func nextPairedServerLoadAttempt() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            pairedServerRetry = continuation
            pairedServerRetryObservers = [
                UIApplication.protectedDataDidBecomeAvailableNotification,
                UIApplication.didBecomeActiveNotification,
            ].map { name in
                NotificationCenter.default.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.retryPairedServerLoad() }
                }
            }
        }
    }

    @MainActor
    private func performAppStartupWork() async {
        AppFont.rebuild()
        MetricKitService.shared.configure()
        DeviceResourceSampler.shared.configure()
        configureWatchdogHooks()
        mainThreadLagWatchdog.start()
        LocalDataProtection.upgradeStoredFilesIfNeeded()
        // Draft files use `.completeUnlessOpen`: a locked background launch
        // cannot read them, so load only once protected data is available.
        await ProtectedDataAvailability.wait()
        // A launch before first unlock read App Lock's timeout as off. Fix it
        // before anything below (reconnect, ask notifications) reads it.
        AppLockService.shared.refreshStoredTimeoutAfterProtectedData()
        ScopedLockService.shared.refreshStoredFlagsAfterProtectedData()
        await composerDraftStore.load()
        // Everything below reads paired servers or the timeline cache.
        await loadPairedServers()
        if PlatformCapabilities.localUnixSocketPairing {
            await LocalServerPairingService.shared.discoverAndEnrollIfNeeded(
                coordinator: coordinator,
                navigation: navigation
            )
        }
        coordinator.startLANDiscovery()
        coordinator.startNetworkPathMonitor()
        TailnetNodeController.shared.onRouteChange = { [coordinator] in
            Task { await coordinator.handleTailnetRouteChange() }
        }
        TailnetNodeController.shared.startAtLaunchIfNeeded(
            pairedHosts: coordinator.serverStore.pairedRemoteServers.map(\.host)
        )
        // Navigation gates know sessions only by id; their workspace and
        // Incognito state come from the loaded stores.
        ScopedLockService.shared.sessionLookup = { [coordinator] serverId, sessionId in
            coordinator.connection(for: serverId)?.sessionStore.session(id: sessionId)
        }
        await setupNotifications()
        AppIconBadgeService.shared.start(coordinator: coordinator)
#if DEBUG
        opener.scheduleE2EInAppBrowserIfRequested()

        // E2E test support: process invite URL from launch environment.
        // Must run BEFORE reconnectOnLaunch to prevent stale simulator
        // Keychain entries from flooding the ephemeral Docker server with
        // 401s on every old device token.
        // A focused two-server UI test can override a stale invite inherited from
        // the simulator's test runner, or skip replay after opening its second link.
        let e2eOverride = ProcessInfo.processInfo.environment["OPPI_E2E_LAUNCH_INVITE"]
        let e2eInvite = e2eOverride == "skip" ? nil :
            (e2eOverride ?? ProcessInfo.processInfo.environment["PI_E2E_INVITE_URL"])
        if let e2eInvite, let e2eURL = URL(string: e2eInvite) {
            // This launch stands in for reconnectOnLaunch, which wires the
            // window's panes to its navigation and servers; unwired, a split
            // leaf knows no server or workspace. Each E2E launch starts from
            // a fresh tree.
            navigation.panes.restore(navigation: navigation, coordinator: coordinator, applying: false)
            if AppOpener.e2eLaunchInviteAlreadyProcessed {
                os_log(.error, "[E2E] Invite already processed this process; skipping duplicate bootstrap")
                navigation.app.launchPhase = .ready
                navigation.app.showOnboarding = false
            } else {
                // Drop leftover simulator pairings. Keep a DeviceAuthSession for
                // this invite identity so a relaunch can refresh instead of
                // replaying a consumed pairing token.
                let inviteCredentials = ServerCredentials.decodeInviteURL(e2eURL)
                var removed = 0
                for server in serverStore.pairedRemoteServers {
                    let preserve = inviteCredentials.map {
                        E2EAppAuthBootstrap.shouldPreserveServer(server, matching: $0)
                    } ?? false
                    if !preserve {
                        await coordinator.removeServer(id: server.id)
                        removed += 1
                    }
                }
                os_log(.error, "[E2E] Cleared %{public}d stale servers", removed)

                os_log(.error, "[E2E] Processing invite URL: %{public}@", e2eInvite.prefix(80).description)
                // The launch invite is launch: run its bootstrap in place.
                await opener.runInviteForLaunch(e2eURL)
                navigation.app.launchPhase = .ready
                os_log(.error, "[E2E] Invite processing complete. showOnboarding=%{public}d workspaces=%{public}d",
                       navigation.app.showOnboarding ? 1 : 0,
                       connection.workspaceStore.workspaces.count)
            }
        } else {
            await reconnectOnLaunch()
        }
#else
        await reconnectOnLaunch()
#endif
    }

    @MainActor
    private func recordDiagnosticContext(
        phase: AppPhase? = nil,
        lifecycleEvent: String? = nil,
        lifecycleStep: String? = nil
    ) {
        MetricKitCrashContextStore.recordAppContext(
            sessionId: diagnosticVisibleSessionId(),
            workspaceId: diagnosticVisibleWorkspaceId(),
            // The chat's own server when a chat is on screen (a chat beside a
            // chat can be another server's), else the transport's focus.
            activeServerId: navigation.visibleDiagnosticServerId ?? coordinator.activeServerId,
            screen: diagnosticScreenLabel(),
            scenePhase: diagnosticScenePhase(phase ?? scenePhase),
            lifecycleEvent: lifecycleEvent,
            lifecycleStep: lifecycleStep
        )
        noteNavigationRouteIfNeeded(lifecycleEvent: lifecycleEvent)
    }

    @MainActor
    private func noteNavigationRouteIfNeeded(lifecycleEvent: String?) {
        guard lifecycleEvent == "navigation" || lifecycleEvent == "root" else { return }
        navigationRouteTelemetry.note(navigation.navigationRouteSnapshot)
    }

    @MainActor
    private func activeComposerDraftRecord() -> ComposerDraftRecord? {
        // The chat on screen names its own server: the transport's focus can be
        // the other server while two chats show (Stage 4a). The last opened
        // session of the transport's server is the fallback with no chat.
        let serverID = navigation.visibleDiagnosticServerId ?? coordinator.activeServerId
        let sessionID = diagnosticVisibleSessionId() ?? connection.sessionStore.activeSessionId
        guard let serverID, let sessionID,
              let workspaceID = diagnosticVisibleWorkspaceId()
                ?? coordinator.connectionOrStandIn(for: serverID).sessionStore.workspaceId(for: sessionID),
              let key = ComposerDraftKey(
                  serverID: serverID,
                  workspaceID: workspaceID,
                  sessionID: sessionID
              ) else {
            return nil
        }
        return composerDraftStore.record(for: key)
    }

    @MainActor
    private func diagnosticVisibleSessionId() -> String? {
        navigation.visibleDiagnosticSessionId()
    }

    @MainActor
    private func diagnosticVisibleWorkspaceId() -> String? {
        navigation.visibleDiagnosticWorkspaceId()
    }

    @MainActor
    private func diagnosticScreenLabel() -> String {
        navigation.diagnosticScreenLabel()
    }

    private func diagnosticScenePhase(_ phase: AppPhase) -> String {
        switch phase {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        }
    }

    @MainActor
    private func diagnosticLifecycleMetadata(phase: AppPhase, step: String) -> [String: String] {
        var metadata: [String: String] = [
            "phase": diagnosticScenePhase(phase),
            "step": step,
            "screen": diagnosticScreenLabel(),
        ]
        if let sessionId = diagnosticVisibleSessionId() {
            metadata["sessionId"] = sessionId
        }
        if let workspaceId = diagnosticVisibleWorkspaceId() {
            metadata["workspaceId"] = workspaceId
        }
        if let activeServerId = coordinator.activeServerId {
            metadata["activeServerId"] = activeServerId
        }
        return metadata
    }

    @MainActor
    private func recordLifecycleStep(_ phase: AppPhase, _ step: String, flush: Bool = false) {
        let phaseLabel = diagnosticScenePhase(phase)
#if DEBUG
        E2ELifecycleDiagnostics.shared.record(phase: phaseLabel, step: step)
#endif
        recordDiagnosticContext(phase: phase, lifecycleEvent: "scene_phase", lifecycleStep: step)
        ClientLog.info(
            "Lifecycle",
            "Scene phase \(phaseLabel) \(step)",
            metadata: diagnosticLifecycleMetadata(phase: phase, step: step),
            flush: flush
        )
    }

    @MainActor
    private func handleScenePhase(_ phase: AppPhase) {
        let phaseLabel = diagnosticScenePhase(phase)
        let handlerStartedAt = ProcessInfo.processInfo.systemUptime
        let foregroundInterval = phase == .active
            ? lifecycleSignposter.beginInterval("scene.foreground")
            : nil
        let backgroundInterval = phase == .background
            ? lifecycleSignposter.beginInterval("scene.background")
            : nil
        let shouldReconnect = foregroundReconnectGate.shouldReconnect(for: phase)
        // Setup retries wait only while the scene is active; going inactive
        // (Control Center, a sheet) is not a boundary the gate above reconnects on.
        if phase == .active {
            coordinator.sceneDidBecomeActive()
        } else {
            coordinator.sceneDidResignActive()
        }
        recordLifecycleStep(phase, "begin", flush: phase == .background)

        switch phase {
        case .active:
            mainThreadLagWatchdog.start()
            // Footprint telemetry on foreground — helps diagnose jetsam kills.
            Telemetry.record(
                AppForeground(
                    footprintMb: AppDiagnosticsService.currentFootprintMB().map(Double.init),
                    reconnect: shouldReconnect,
                    screen: TelemetryContext.currentScreen
                )
            )
            ClientLog.info("Memory", "Foreground")

            // Pick up Live Activities started, ended, or dismissed while backgrounded.
            LiveActivityManager.shared.recoverIfNeeded()

            backgroundKeepAlive.end()
            SSHTerminalRegistry.shared.appDidBecomeActive()
            AppIconBadgeService.shared.appDidBecomeActive()
            AttentionNotificationService.shared.removeFallbackNotifications()

            if PlatformCapabilities.localUnixSocketPairing {
                Task { @MainActor in
                    await LocalServerPairingService.shared.discoverAndEnrollIfNeeded(
                        coordinator: coordinator,
                        navigation: navigation
                    )
                }
            }

            if shouldReconnect {
                let reconnectInterval = lifecycleSignposter.beginInterval("foreground.reconnect")
                Task { @MainActor in
                    defer {
                        lifecycleSignposter.endInterval("foreground.reconnect", reconnectInterval)
                    }
                    // A paired shell may still be waiting for its first usable
                    // transport. Foreground is an explicit recovery boundary for
                    // setup as well as for established streams.
                    if let activeServerId = coordinator.activeServerId,
                       let activeConnection = coordinator.connection(for: activeServerId),
                       activeConnection.credentials == nil {
                        await coordinator.recoverUnconfiguredServerAfterBoundary(activeServerId)
                    } else {
                        await connection.reconnectIfNeeded()
                    }
                    // All other servers: reconnect + refresh
                    await coordinator.refreshInactiveServers()
                }
            }

        case .background:
            let connectionPlan = BackgroundConnectionPlan.resolve(
                suspendsInBackground: PlatformCapabilities.suspendsInBackground,
                hasActiveAgent: coordinator.hasActiveAgentTransport,
                hasLiveAudio: coordinator.hasActiveAudioTransportPlayback
            )
            // First, so the background task that keeps SSH terminals running
            // for their grace period starts before anything else can take time.
            if connectionPlan != .keepOpen {
                SSHTerminalRegistry.shared.appDidEnterBackground()
            }
            // The server keeps the cards current from here and dims them two hours on.
            LiveActivityManager.shared.enterBackground()
            if PlatformCapabilities.cohereDictation {
                CohereVoiceProvider.shared.handleDidEnterBackground()
            }
            DictationMicWatch.shared.reportStillOpen()
            let draftFallbackInterval = lifecycleSignposter.beginInterval("scene.background.draft_fallback")
            composerDraftStore.saveQuickSessionLifecycleFallback()
            composerDraftStore.saveLifecycleFallback(activeComposerDraftRecord())
            Task { await composerDraftStore.flush() }
            lifecycleSignposter.endInterval("scene.background.draft_fallback", draftFallbackInterval)

            let restorationInterval = lifecycleSignposter.beginInterval("scene.background.restoration_save")
            recordLifecycleStep(phase, "restoration_save_begin", flush: true)
            navigation.panes.flush()
            recordLifecycleStep(phase, "restoration_save_done", flush: true)
            lifecycleSignposter.endInterval("scene.background.restoration_save", restorationInterval)

            switch connectionPlan {
            case .keepOpen:
                lifecycleSignposter.emitEvent("background.mode.keep_open")
                recordLifecycleStep(phase, "keep_open", flush: true)

            case .keepAliveForAgents:
                // Keep the WS alive while agents are working so we receive status
                // updates without reconnecting.
                let keepAliveInterval = lifecycleSignposter.beginInterval("scene.background.keep_alive")
                lifecycleSignposter.emitEvent("background.mode.keep_alive")
                recordLifecycleStep(phase, "keep_alive_begin", flush: true)
                backgroundKeepAlive.begin(coordinator: coordinator)
                lifecycleSignposter.endInterval("scene.background.keep_alive", keepAliveInterval)

            case .drainLiveAudio:
                // Let live streamed playback continue under the audio background mode.
                // Local clips can finish without keeping the focused session stream open; only
                // active audio_stream delivery needs the transport to drain.
                let audioTransportInterval = lifecycleSignposter.beginInterval("scene.background.audio_transport")
                lifecycleSignposter.emitEvent("background.mode.audio_transport")
                recordLifecycleStep(phase, "audio_transport_background", flush: true)
                backgroundKeepAlive.end()
                lifecycleSignposter.endInterval("scene.background.audio_transport", audioTransportInterval)

            case .closeAfterGrace:
                // No active agents or playback — send graceful close so the
                // server sees 1001 (going away) instead of discovering the
                // dead connection via ping timeout (1006). This avoids a 30-60s
                // server-side wait and produces cleaner telemetry. A short absence
                // keeps the sockets: the close waits out a grace window that a
                // return cancels.
                let gracefulCloseInterval = lifecycleSignposter.beginInterval("scene.background.graceful_close")
                lifecycleSignposter.emitEvent("background.mode.graceful_close")
                recordLifecycleStep(phase, "prepare_for_background_begin", flush: true)
                backgroundKeepAlive.closeAfterGrace { [weak coordinator = coordinator] in
                    RenderPreviewController.shared.backgroundWindowClosing()
                    coordinator?.prepareAllForBackground()
                }
                recordLifecycleStep(phase, "prepare_for_background_done", flush: true)
                lifecycleSignposter.endInterval("scene.background.graceful_close", gracefulCloseInterval)
            }

        case .inactive:
            let inactiveDraftFallbackInterval = lifecycleSignposter.beginInterval("scene.inactive.draft_fallback")
            composerDraftStore.saveQuickSessionLifecycleFallback()
            composerDraftStore.saveLifecycleFallback(activeComposerDraftRecord())
            Task { await composerDraftStore.flush() }
            lifecycleSignposter.endInterval("scene.inactive.draft_fallback", inactiveDraftFallbackInterval)
        }

        recordLifecycleStep(phase, "end", flush: phase == .background)
        if phase == .background {
            mainThreadLagWatchdog.stopAfterGracePeriod(10_000)
        }

        // This is only app-owned synchronous work in this handler. It excludes
        // UIKit/SwiftUI scene delivery, suspension time, and async reconnect work.
        let synchronousHandlerDurationMs = max(0, Int(
            ((ProcessInfo.processInfo.systemUptime - handlerStartedAt) * 1_000).rounded()
        ))
#if DEBUG
        E2ELifecycleDiagnostics.shared.complete(phase: phaseLabel, durationMs: synchronousHandlerDurationMs)
#endif
        if let foregroundInterval {
            lifecycleSignposter.endInterval("scene.foreground", foregroundInterval)
        }
        if let backgroundInterval {
            lifecycleSignposter.endInterval("scene.background", backgroundInterval)
        }
    }

    private func handleMemoryWarning() {
        let footprintBefore = AppDiagnosticsService.currentFootprintMB()

        ToolRowRenderCache.evictAll()
        VegaEngine.shared.release()
        if PlatformCapabilities.cohereDictation {
            CohereVoiceProvider.shared.handleMemoryWarning()
        }
        let cacheStats = MarkdownSegmentCache.shared.snapshot()
        MarkdownSegmentCache.shared.clearAll()

        // Per-session reducer memory cleanup is handled by ChatViewController
        // (reducer is now per-session, not on ServerConnection).

        let footprintAfter = AppDiagnosticsService.currentFootprintMB()

        let cacheEntries = cacheStats.entries
        let cacheBytes = cacheStats.totalSourceBytes

        appLog.error(
            """
            MEM warning: footprint=\(footprintBefore ?? -1, privacy: .public)→\(footprintAfter ?? -1, privacy: .public)MB \
            cache=\(cacheEntries, privacy: .public)/\(cacheBytes, privacy: .public)B
            """
        )

        Telemetry.record(
            AppMemoryWarning(
                footprintBeforeMb: footprintBefore.map(Double.init),
                footprintAfterMb: footprintAfter.map(Double.init),
                cacheEntries: cacheEntries,
                cacheBytes: cacheBytes,
                screen: TelemetryContext.currentScreen
            ),
            sessionId: diagnosticVisibleSessionId()
        )
        ClientLog.error("Memory", "Memory warning")
    }

    private func configureWatchdogHooks() {
        mainThreadLagWatchdog.onStall = { context in
            MetricKitCrashContextStore.recordMainThreadStall(
                thresholdMs: context.thresholdMs,
                footprintMB: context.footprintMB,
                sequence: context.sequence
            )
            Telemetry.record(
                AppMainThreadStallDetected(
                    thresholdMs: Double(context.thresholdMs),
                    footprintMb: context.footprintMB.map(Double.init),
                    sequence: context.sequence,
                    screen: TelemetryContext.currentScreen
                )
            )
            ClientLog.error("Diagnostics", "Main-thread stall detected", flush: true)
        }
        mainThreadLagWatchdog.onRecovery = { context in
            MetricKitCrashContextStore.recordMainThreadStallRecovery(
                sequence: context.sequence,
                durationMs: context.durationMs
            )
            Telemetry.record(
                AppMainThreadStallRecovered(
                    durationMs: Double(context.durationMs),
                    sequence: context.sequence,
                    screen: TelemetryContext.currentScreen
                )
            )
            ClientLog.info("Diagnostics", "Main-thread stall recovered", flush: true)
        }
    }

    private func setupNotifications() async {
        let notificationService = AttentionNotificationService.shared
        notificationService.configureForLaunch()
        // The service delivers its responses to the owner. AppDelegate also
        // wires this synchronously, before any response can arrive; setting it
        // again here keeps the launch path independent of that ordering.
        notificationService.opener = opener
        notificationService.isSessionOnScreen = { [coordinator] serverId, sessionId in
            coordinator.connection(for: serverId)?.isFocusedSession(sessionId) ?? false
        }
    }

    private func reconnectOnLaunch() async {
        let startedAt = Date()
        var launchOutcome = "unknown"
        var workspaceRefreshOutcome = "unknown"
        var sessionRefreshOutcome = "unknown"
        var usedCachedSessions = false

        defer {
            let outcome = launchOutcome
            let workspaceOutcome = workspaceRefreshOutcome
            let sessionOutcome = sessionRefreshOutcome
            let usedCache = usedCachedSessions
            let launchDurationMs = max(0, Int((Date().timeIntervalSince(startedAt) * 1_000.0).rounded()))

            Task.detached(priority: .utility) {
                let metrics = await TimelineCache.shared.metrics()
                let metadata: [String: String] = [
                    "outcome": outcome,
                    "workspaceOutcome": workspaceOutcome,
                    "sessionOutcome": sessionOutcome,
                    "durationMs": String(launchDurationMs),
                    "usedCachedSessions": usedCache ? "1" : "0",
                    "cacheHits": String(metrics.hits),
                    "cacheMisses": String(metrics.misses),
                    "decodeFailures": String(metrics.decodeFailures),
                    "cacheWrites": String(metrics.writes),
                    "avgLoadMs": String(metrics.averageLoadMs),
                ]

                ClientLog.info("Cache", "Launch cache telemetry", metadata: metadata)

                if launchDurationMs >= 1_500 || metrics.decodeFailures > 0 {
                    appLog.error(
                        """
                        CACHE launch outcome=\(outcome, privacy: .public) \
                        durMs=\(launchDurationMs, privacy: .public) \
                        hits=\(metrics.hits, privacy: .public) \
                        misses=\(metrics.misses, privacy: .public) \
                        decodeFailures=\(metrics.decodeFailures, privacy: .public) \
                        root=\(URL(filePath: metrics.rootPath).lastPathComponent, privacy: .public)
                        """
                    )
                } else {
                    appLog.notice(
                        """
                        CACHE launch outcome=\(outcome, privacy: .public) \
                        durMs=\(launchDurationMs, privacy: .public) \
                        usedCached=\(usedCache, privacy: .public)
                        """
                    )
                }
            }
        }

        // 1. Load credentials — prefer the last active server, then the first
        navigation.app.localModeChosen = AppPreferences.LocalMode.isChosen()
        let lastActiveId = AppPreferences.LastActiveServer.id()
        let builtInId = serverStore.builtInServer?.id
        let wantsBuiltIn: Bool
        #if DEBUG
        let launchIntoDeviceHost = UserDefaults.standard.bool(forKey: "oppi.deviceHostLaunch")
        wantsBuiltIn = builtInId != nil && (launchIntoDeviceHost || lastActiveId == builtInId)
        #else
        wantsBuiltIn = builtInId != nil && lastActiveId == builtInId
        #endif
        let effectiveServerCount: Int
        if serverStore.pairedRemoteServerCount > 0 {
            effectiveServerCount = serverStore.servers.count
        } else if wantsBuiltIn {
            effectiveServerCount = serverStore.servers.count
        } else {
            effectiveServerCount = 0
        }
        let route = AppLaunchPairingPolicy.route(
            loadState: serverStore.loadState,
            pairedServerCount: effectiveServerCount,
            localModeChosen: navigation.app.localModeChosen
        )
        #if DEBUG
        let preferredLaunchId = (launchIntoDeviceHost ? builtInId : nil) ?? lastActiveId
        #else
        let preferredLaunchId = lastActiveId
        #endif
        let targetServer = AppLaunchPairingPolicy.launchServer(
            lastActiveId: preferredLaunchId,
            servers: serverStore.servers
        )

        guard route == .pairedShell, let server = targetServer else {
            // Nothing paired to show a saved tree on: start fresh, and save from here.
            navigation.panes.restore(navigation: navigation, coordinator: coordinator, applying: false)
            workspaceRefreshOutcome = "not_attempted"
            sessionRefreshOutcome = "not_attempted"
            if route.showsNoServerContent {
                launchOutcome = route == .localHome ? "local_mode" : "no_credentials"
                navigation.app.showOnboarding = true
                navigation.app.launchPhase = .ready
            } else {
                // Never onboarding on an unread pairing list: the launch
                // canvas stays blank.
                launchOutcome = "credentials_unavailable"
            }
            return
        }

        // A persisted PairedServer is authoritative for launch presentation.
        // Publish its stores immediately so transport availability can never
        // send an already-paired user back through onboarding.
        let launchConnection = coordinator.activatePairedServerShell(server)
        navigation.recordChosenServer(server.id)

        // Show What's New after an upgrade. First install is not a changelog.
        if WhatsNewManager.shouldShow {
            navigation.app.showWhatsNew = true
        } else {
            WhatsNewManager.recordFirstLaunchIfNeeded()
        }

        // 2. Load local state before any network wait. The normal paired shell
        // renders cached content—or its ordinary empty/offline state—while the
        // connection badge reports transport preparation and recovery.
        let cache = TimelineCache.shared
        let preparedConnection = await PairedLaunchSequence.revealThenPrepare(
            loadLocalState: {
                if let cachedSessions = await loadLaunchSessionCache(
                    cache: cache,
                    serverId: server.id
                ) {
                    usedCachedSessions = true
                    launchConnection.sessionStore.applyServerSnapshot(cachedSessions)
                    launchConnection.syncAllWorkspaceSummariesFromLocalState()
                    launchConnection.syncLiveActivityState()
                }
                await launchConnection.workspaceStore.loadCachedCatalog(serverId: server.id)
            },
            reveal: {
                // 3. The window's panes, resolved against the cached stores:
                // what they hold opens now, the rest shows its leaf state.
                navigation.panes.restore(navigation: navigation, coordinator: coordinator)
                navigation.app.revealPairedServerShell()
            },
            // 4. Prepare the HTTPS endpoint after revealing the paired shell.
            prepare: {
                await coordinator.ensureConnectionReady(for: server)
            }
        )
        var selectedServerReady = false
        if preparedConnection.credentials != nil,
           preparedConnection.apiClient != nil,
           navigation.activeServerId(in: coordinator) == server.id {
            // The picker may have selected another paired shell during bootstrap.
            selectedServerReady = await coordinator.switchToServerReady(server)
        }
        // Transport not-ready is not a catalog/session sync failure. Keep the
        // cached inbox and Connecting/Recovering until an actual list request
        // fails. Launch telemetry below still records offline_cache_only.

        // Prepare other paired servers even when the selected server is offline.
        // One unavailable host must not suppress their refresh, push, or metrics setup.
        await coordinator.prepareInactiveConnectionsReady(excluding: server.id)

        // 5. Refresh workspaces + recent workspace-scoped sessions from server.
        // Avoid the legacy global `/sessions` endpoint on launch; it returns every
        // stopped session and can be multi-megabyte on long-lived installs.
        if selectedServerReady {
            await coordinator.refreshAllServers()
            let refreshOutcome = LaunchRefreshTelemetryOutcome.resolve(
                selectedServerReady: true,
                workspaceFailed: preparedConnection.workspaceStore.lastSyncFailed,
                sessionFailed: preparedConnection.sessionStore.lastSyncFailed
            )
            launchOutcome = refreshOutcome.overall
            workspaceRefreshOutcome = refreshOutcome.workspace
            sessionRefreshOutcome = refreshOutcome.session
        } else {
            await coordinator.refreshInactiveServers()
            let refreshOutcome = LaunchRefreshTelemetryOutcome.resolve(
                selectedServerReady: false,
                workspaceFailed: false,
                sessionFailed: false
            )
            launchOutcome = refreshOutcome.overall
            workspaceRefreshOutcome = refreshOutcome.workspace
            sessionRefreshOutcome = refreshOutcome.session
        }

        // 6. Each Agent's chat style lives on the server. Reading them also moves
        // the per-Agent styles an older build kept on this device onto their
        // Agents, once, so the chats look as they did.
        if LegacyAgentChatStyles.hasStoredChoices {
            for paired in serverStore.servers {
                guard let api = coordinator.connection(for: paired.id)?.apiClient else { continue }
                AgentChatStyleDirectory.load(serverId: paired.id, api: api)
            }
        }
    }

    func loadLaunchSessionCache(
        cache: TimelineCache,
        serverId: String
    ) async -> [Session]? {
        if let cached = await cache.loadSessionList(serverId: serverId) {
            return cached
        }

        return nil
    }
}
