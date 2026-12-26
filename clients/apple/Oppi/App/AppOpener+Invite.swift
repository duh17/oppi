import Foundation

/// Generation is the lock for invite overlay pairing. A new invite cancels the
/// previous attempt first: superseded, that one can no longer clear its own
/// in-flight flag.
struct InvitePairingGate {
    private(set) var generation: UInt64 = 0
    private(set) var inFlight = false

    mutating func beginIncoming() -> UInt64 {
        generation &+= 1
        return generation
    }

    mutating func cancel() {
        generation &+= 1
        inFlight = false
    }

    func shouldRun(_ attempt: UInt64) -> Bool {
        attempt == generation
    }

    mutating func markStarted(_ attempt: UInt64) {
        guard shouldRun(attempt) else { return }
        inFlight = true
    }

    mutating func markFinished(_ attempt: UInt64) {
        guard shouldRun(attempt) else { return }
        inFlight = false
    }
}

// Pairing from an invite link. An invite keeps its own generation: pairing is
// a long modal wait, and a session tap must not cancel it. Other opens park
// while it runs and drain when it finishes.
extension AppOpener {
    func cancelInvitePairing() {
        invitePairingGate.cancel()
        invitePairingTask?.cancel()
        invitePairingTask = nil
        invitePairingWait = nil
    }

    /// The launch invite is launch: it runs in place instead of waiting for
    /// launch to finish.
    func runInviteForLaunch(_ url: URL) async {
        cancelInvitePairing()
        let attempt = invitePairingGate.beginIncoming()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runInviteBootstrap(url, attempt: attempt)
        }
        invitePairingTask = task
        await task.value
    }

    func startInvite(_ url: URL, generation: UInt64) {
        guard generation == self.generation else { return }
        // A newer invite takes over: the old one's code goes at once, so it is
        // never compared for the new one and covers none of its questions.
        cancelInvitePairing()
        let attempt = invitePairingGate.beginIncoming()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runInviteBootstrap(url, attempt: attempt)
        }
        invitePairingTask = task
    }

    func runInviteBootstrap(_ url: URL, attempt: UInt64) async {
        // An invite that cold-launched the app arrives before launch has read
        // the pairing list; enrolling against an unread store would fail.
        await awaitPairedServers()
#if DEBUG
        // The E2E launch passes its invite both through the environment and,
        // on a relaunch, as a URL. Pair once per process.
        guard Self.claimE2ELaunchInvite(url) else { return }
#endif
        guard invitePairingGate.shouldRun(attempt) else { return }
        guard let credentials = ServerCredentials.decodeInviteURL(url) else {
            if InAppInviteLink.claims(url) {
                toast(String(localized: "This is not an Oppi pairing link."))
            }
            return
        }
        invitePairingGate.markStarted(attempt)
        defer {
            invitePairingGate.markFinished(attempt)
            if invitePairingGate.shouldRun(attempt) {
                invitePairingWait = nil
            }
            // A session or workspace request that arrived during pairing is
            // still parked; it opens now.
            drainParkedIfPossible()
        }
#if DEBUG
        let isE2EInviteLaunch = ProcessInfo.processInfo.environment["PI_E2E_INVITE_URL"] != nil
            || ProcessInfo.processInfo.environment["OPPI_E2E_LAUNCH_INVITE"] != nil
#endif
        do {
            let enrollment: InviteEnrollment
#if DEBUG
            if isE2EInviteLaunch {
                enrollment = try await E2EAppAuthBootstrap.enroll(
                    credentials: credentials,
                    serverStore: serverStore,
                    coordinator: coordinator
                )
            } else {
                enrollment = try await enrollInvite(credentials, attempt: attempt)
            }
#else
            enrollment = try await enrollInvite(credentials, attempt: attempt)
#endif
            // A newer invite only takes over the UI; this pairing is saved.
            guard invitePairingGate.shouldRun(attempt), !Task.isCancelled else { return }
            // A newer selection owns the active connection; pairing still succeeded.
            guard enrollment.selected else { return }

            await showPaired(enrollment)
#if DEBUG
            if isE2EInviteLaunch { return }
#endif
            let connection = coordinator.connectionOrStandIn(for: enrollment.serverId)
            connection.extensionToast = connection.apiClient == nil ? "Paired with \(enrollment.name)" : "Connected to \(enrollment.name)"
        } catch is CancellationError {
            guard invitePairingGate.shouldRun(attempt) else { return }
            activeConnection.sessionStore.markSyncFailed()
        } catch {
            guard invitePairingGate.shouldRun(attempt) else { return }
            activeConnection.sessionStore.markSyncFailed()
#if DEBUG
            if isE2EInviteLaunch, !serverStore.servers.isEmpty {
                navigation.app.showOnboarding = false
                navigation.app.launchPhase = .ready
                return
            }
#endif
            if AppLaunchPairingPolicy.route(
                loadState: serverStore.loadState,
                pairedServerCount: serverStore.servers.count,
                localModeChosen: navigation.app.localModeChosen
            ).showsNoServerContent {
                navigation.app.showOnboarding = true
            }
            toast("Couldn’t pair: \(error.localizedDescription)")
        }
    }

    /// Shows the server just paired in this window, its connection reset and its lists read anew: the
    /// window could still show the previous server during deep-link handling. The pairing pages that
    /// were open close. All by the server's id, since another may become active while its lists are read.
    func showPaired(_ enrollment: InviteEnrollment) async {
        navigation.recordChosenServer(enrollment.serverId)
        let connection = coordinator.connectionOrStandIn(for: enrollment.serverId)
        connection.disconnectSession()
        connection.sessionStore.sessions.removeAll()
        connection.sessionStore.activeSessionId = nil
        connection.syncLiveActivityState()
        navigation.app.showOnboarding = false
        // The reset clears focus under any on-screen chat; landing on the
        // inbox dismisses it, so its claim release is a no-op and the
        // re-synced list shows.
        navigation.open(.place(.allSessions))
        // Settings, when Add Server was opened there, went with the open above: who comes from a link
        // lands in the chats, not back in Settings.
        await OnboardingViewController.closePairingPages(in: navigation.window)
        await coordinator.refreshServer(enrollment.serverId)
    }

    func enrollInvite(
        _ credentials: ServerCredentials,
        attempt: UInt64
    ) async throws -> InviteEnrollment {
        try await InviteBootstrapService.enroll(
            credentials: credentials,
            serverStore: serverStore,
            coordinator: coordinator,
            onWaitingForApproval: { [self] wait in
                guard invitePairingGate.shouldRun(attempt) else { return }
                var wait = wait
                wait?.serverId = credentials.normalizedServerFingerprint
                wait?.keyThumbprint = try? DeviceKeyProvider.shared.loadOrCreate().publicKey.thumbprint
                invitePairingWait = wait
            },
            confirmFullTunnel: { [self] profileName, host in
                guard invitePairingGate.shouldRun(attempt),
                      let window = navigation.window,
                      let screen = Router.focusedScreen(in: window) ?? window.rootViewController else {
                    return .cancel
                }
                return await WireGuardPairingPrompt.ask(profileName: profileName, host: host, from: screen)
            },
            confirmTrust: { [self] request in
                let screen = navigation.window.flatMap { Router.focusedScreen(in: $0) ?? $0.rootViewController }
                return await BiometricService.shared.confirmTrust(request, fromLink: true, from: screen)
            }
        )
    }
}

/// True only for invite-shaped connect/pair routes (host or path form).
/// Failed leftover `oppi://` URLs must not use the invite-format toast.
enum InAppInviteLink {
    static func claims(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "oppi" else { return false }
        let route = url.host?.lowercased()
            ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        return route == "connect" || route == "pair"
    }
}
