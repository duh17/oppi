import Foundation
import Observation
import os

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "SSHTerminal")

/// Trust, password, and dial path shared by the host list and the setup form.
/// The view that starts Connect presents the password sheet and trust UI.
/// Opening either surface must not call `connect` or `password(for:)`.
///
/// It is one presentation's connect attempt. An opened shell belongs to
/// `SSHTerminalRegistry`, which keeps it when this session goes away; a later
/// Connect for the same saved host attaches to it instead of dialing again.
@MainActor @Observable
final class SSHTerminalConnectSession {
    var connecting = false
    var savingHostOnly = false
    var failure: String?
    var hostFailure: SSHConnectionError?
    var attemptedHost = ""
    var attemptedPort: UInt16 = 22
    var forgetConfirmation = false
    var passwordPrompt = false
    /// The connect that the password and host-key prompts belong to. A
    /// reconnect of a terminal shown by the switcher is for that terminal's
    /// host, not for the screen that opened this session, so the prompts act on
    /// this and never on the opening screen's own profile.
    struct PromptTarget: Equatable {
        var profile: SSHTerminalProfile
        var isReconnect: Bool
    }

    private(set) var promptTarget: PromptTarget?
    var password = ""
    var channel: SSHTerminalChannel?
    var showsTerminal = false
    var connectedProfile: SSHTerminalProfile?
    /// The profile the live terminal on `channel` runs with now, nil when the
    /// registry no longer holds it. What Fill Password reads, so it always names
    /// the channel being typed into.
    func profile(of channel: SSHTerminalChannel) -> SSHTerminalProfile? {
        registry.profile(of: channel)
    }

    /// `connectedProfile` as the live terminal knows it now: saving a password
    /// for the host (or removing one) updates the terminal's profile in place,
    /// and a stale copy would hide or show Fill Password wrongly.
    var currentProfile: SSHTerminalProfile? {
        channel.flatMap { registry.profile(of: $0) } ?? connectedProfile
    }
    /// The folder this session's shell starts in, or nil for the host's own
    /// terminal. Set before `connect`; it is part of the terminal's identity.
    var folder: String?
    /// What a folder terminal runs instead of the plain login shell, when the
    /// host's multiplexer needs a terminal of its own (tmux). Nil keeps the
    /// plain folder shell.
    var folderTerminalCommand: String?
    /// A folder to open inside the multiplexer running in the host's own
    /// terminal (Herdr), once that terminal is up. The terminal screen runs it,
    /// so a refusal shows over the terminal it leaves the person in.
    var multiplexerFolder: SSHTerminalFolderTarget?
    /// The Rex pane this session's terminal shows instead of a shell, over the
    /// same saved host. Part of the terminal's identity, like `folder`.
    var rexPane: RexPaneTarget?
    /// The lock of the page the folder was opened from (`SSHTerminalFolderTarget.lock`).
    var lock: ScopedLockTarget?
    /// Set before `connect` to open the host's Rex sessions instead of a
    /// terminal: a signed-in connection with no PTY, whose side commands read
    /// Rex (`rexSessions`). Nothing joins the registry.
    var listsRexSessions = false
    /// The connection the Rex sessions screen reads over, once signed in. Its
    /// screen closes it (`closeRexSessions`).
    private(set) var rexSessions: SSHConnection?
    var devicePasscodeChanged = false
    private var task: Task<Void, Never>?
    private var runID = UUID()
    @ObservationIgnored let registry: SSHTerminalRegistry

    /// Registry identity for `channel` (`profileID`, `folder`, `rexSession`),
    /// or nil before a host profile is known.
    func terminalIdentity(for channel: SSHTerminalChannel) -> SSHTerminalIdentity? {
        guard let profileID = connectedProfile?.id else { return nil }
        return SSHTerminalIdentity(
            profileID: profileID,
            folder: folder,
            rexSession: channel.rex?.sessionID ?? rexPane?.sessionID
        )
    }
    /// Where profiles and saved passwords live. Tests pass a store over their
    /// own defaults and an in-memory keychain.
    @ObservationIgnored private let profileStore: @Sendable () -> SSHTerminalProfileStore
    /// How a Rex reached over Tailscale alone is dialed (`RexTLSStream.open`);
    /// tests pass a stand-in Rex.
    @ObservationIgnored private let openRexDirect: RexLink.OpenDirect
    /// How a Rex open reaches the tailnet (`RexTailnetGate`); tests pin it.
    @ObservationIgnored private let rexTailnet: RexTailnetGate

    init(
        registry: SSHTerminalRegistry = .shared,
        profileStore: @escaping @Sendable () -> SSHTerminalProfileStore = { SSHTerminalProfileStore() },
        openRexDirect: @escaping RexLink.OpenDirect = RexTLSStream.open,
        rexTailnet: RexTailnetGate = .device
    ) {
        self.registry = registry
        self.profileStore = profileStore
        self.openRexDirect = openRexDirect
        self.rexTailnet = rexTailnet
    }

    /// Which hosts Rex was seen on, in the store this session's hosts live in.
    var rexHosts: SSHTerminalRexHostStore { profileStore().rexHosts }

    /// `overSSH`: a Rex pane signs in to SSH even when its Rex is reached over
    /// Tailscale (the Tailscale attempt already failed).
    func connect(
        profile: SSHTerminalProfile,
        suppliedPassword: String? = nil,
        reconnecting: Bool = false,
        sudoPassword: String? = nil,
        overSSH: Bool = false,
        onSaved: ((SSHTerminalProfile) -> Void)? = nil
    ) {
        if let host = profile.rexTailnet.flatMap({ RexTailnetHost(url: $0) }) {
            return connectTailnetRex(host)
        }
        let value = profile.normalized()
        guard value.isConfigured else { return }
        // Same host, same folder, same connection settings, shell still open:
        // show it. No dial, no sign-in. A form that also changed which
        // passwords are saved, or typed one, saves them first (and the
        // registry updates the live terminal) rather than dialing a replacement.
        if !listsRexSessions, let live = registry.terminal(for: value.id, folder: folder, rexPane: rexPane),
           live.profile.sameConnection(as: value) {
            if live.profile == value && sudoPassword == nil {
                show(live, movingTo: rexPane)
            } else if value.authentication == .password && value.savesPassword && suppliedPassword == nil
                        && !value.reusesSavedPassword(of: profileStore().profile(id: value.id)) {
                // Save Password was just turned on and no password is stored:
                // ask in connect mode, so submitting comes back through here,
                // saves it, and attaches (a save-only sheet would stop short).
                // The sheet is about this host, not whichever reconnect asked last.
                promptTarget = PromptTarget(profile: value, isReconnect: reconnecting)
                savingHostOnly = false
                passwordPrompt = true
            } else {
                saveHost(
                    profile: value, suppliedPassword: suppliedPassword, sudoPassword: sudoPassword
                ) { [weak self] saved in
                    onSaved?(saved)
                    guard let self, let live = self.registry.terminal(for: saved.id, folder: self.folder, rexPane: self.rexPane) else { return }
                    self.show(live, movingTo: self.rexPane)
                }
            }
            return
        }
        // A Rex pane whose Rex this host reaches over Tailscale opens there with
        // no SSH sign-in, as Rex's own apps do: Rex admits this device by its
        // Tailscale identity. The host as saved is what it was learned for.
        if let rexPane, !listsRexSessions, !overSSH, sudoPassword == nil, suppliedPassword == nil {
            let plan = routePlan(for: value)
            if plan.directCandidate() != nil {
                return connectRexOverTailnet(value, pane: rexPane, plan: plan, reconnecting: reconnecting, onSaved: onSaved)
            }
        }
        promptTarget = PromptTarget(profile: value, isReconnect: reconnecting)
        // A lock that is due but not applied yet covers Oppi as well.
        if AppLockService.shared.requiresUnlock() { SSHApprovalCache.shared.invalidateAll() }
        let makeStore = profileStore
        let old = makeStore().profile(id: value.id)
        if value.authentication == .password && suppliedPassword == nil
            && !(value.reusesSavedPassword(of: old) && value.savesPassword) {
            savingHostOnly = false
            passwordPrompt = true
            return
        }
        begin(value, savingHostOnly: false)
        logger.notice("Terminal connecting; reconnect: \(reconnecting, privacy: .public)")
        let attempt = runID
        // What this attempt opens, as asked now: a screen may set these for
        // its next connect while this one still waits on the save below.
        let listsRexSessions = self.listsRexSessions
        let rexPane = self.rexPane
        let folder = self.folder
        let folderCommand = self.folderTerminalCommand
        task = Task {
            defer { registry.untrack(attempt: attempt) }
            do {
                try await Task.detached { try makeStore().save(value, password: suppliedPassword, sudoPassword: sudoPassword) }.value
                guard !Task.isCancelled, runID == self.runID else { return }
                registry.reconcile(saved: value)
                onSaved?(value)
                connectedProfile = value
                let savedKey = try SSHKnownHosts().savedKey(host: value.host, port: value.port)
                let authenticate = Self.authentication(for: value, suppliedPassword: suppliedPassword, store: makeStore)
                let dial = Self.dial(value)
                if listsRexSessions {
                    let connection = try await SSHConnection.open(
                        username: value.username, savedHostKey: savedKey,
                        prepareAuthentication: authenticate, dial: dial
                    )
                    guard !Task.isCancelled, runID == self.runID else { connection.close(); return }
                    rexSessions?.close()
                    rexSessions = connection
                    task = nil
                    connecting = false
                    return
                }
                // The terminal this session showed last (a reconnect's) has the
                // screen's size: the PTY opens at it, so the host lays out its
                // first output for that screen. A first connect has no screen
                // yet and opens at the default, sized at the screen's first layout.
                let geometry = channel?.requestedGeometry
                // A Rex pane's program got its query answers from Rex's own terminal.
                let owner = try SSHTerminalChannel(answersTerminalQueries: rexPane == nil)
                channel = owner
                let queue = SSHTerminalEventQueue()
                // A folder terminal runs the login shell in that folder, or the
                // multiplexer's own attach command there: the host's Run on
                // Connect command belongs to its own terminal.
                let command: String?
                if let folder {
                    command = folderCommand ?? SSHTerminalFolderCommand.command(folder: folder)
                } else {
                    command = value.startupCommand
                }
                if let rexPane {
                    // A Rex pane runs no shell: the signed-in connection carries
                    // side commands, and Rex's control and data connections go
                    // over Tailscale when the host's Rex serves there, else over
                    // the SSH bridge (`RexHostTransport`, `RexRoutePlan`).
                    let connection: SSHConnection
                    do {
                        connection = try await SSHConnection.open(
                            username: value.username, savedHostKey: savedKey,
                            prepareAuthentication: authenticate, dial: dial
                        )
                    } catch { queue.finish(); throw error }
                    guard !Task.isCancelled, runID == self.runID else { queue.finish(); connection.close(); return }
                    let pane: RexSessionConnection
                    do {
                        // Typing travels on the control connection, so its
                        // writability is what lets the input pump resume.
                        let plan = routePlan(for: value)
                        let (transport, control) = try await RexHostTransport.open(
                            connection: connection, plan: plan, signIn: Self.signIn(value, store: makeStore)
                        ) { writable in
                            queue.push(.writabilityChanged(writable))
                        }
                        pane = try await RexSessionConnection.open(
                            transport: transport, control: control, target: rexPane, queue: queue,
                            reopen: rexReopen(for: value, queue: queue, tailscaleOnly: false)
                        )
                    } catch { queue.finish(); connection.close(); throw error }
                    guard !Task.isCancelled, runID == self.runID else { queue.finish(); await pane.cancel(); return }
                    owner.rex = RexSessionModel(connection: pane)
                    owner.opened(pane)
                } else {
                    let session: SSHPTYSession
                    if let geometry { owner.resize(geometry) }
                    do {
                        session = try await SSHPTYSession.connect(
                            username: value.username, savedHostKey: savedKey,
                            inboundFlow: queue.flow,
                            command: command,
                            window: geometry.map {
                                SSHPTYWindow(
                                    columns: $0.columns, rows: $0.rows, pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight
                                )
                            } ?? SSHPTYWindow(),
                            prepareAuthentication: authenticate,
                            dial: dial,
                            sink: { queue.push($0) }
                        )
                    } catch { queue.finish(); throw error }
                    guard !Task.isCancelled, runID == self.runID else { queue.finish(); await session.cancel(); return }
                    owner.opened(session, command: command, geometry: geometry)
                }
                // Sign-in's task (and its password capture) ends here. The
                // registry's byte consumer owns no authentication material.
                // It refuses (and closes `owner`) when Oppi is in the background
                // with no grace left to close the session.
                let adopted = registry.adopt(
                    owner, profile: value, folder: folder, folderCommand: folderCommand, rexPane: rexPane, queue: queue
                )
                task = nil
                connecting = false
                if adopted {
                    // A pane that opened is Rex seen on this host, whatever it was
                    // saved with: the Terminal tab follows it from now on.
                    if rexPane != nil { makeStore().rexHosts.markSeen(value) }
                    showsTerminal = true
                } else {
                    failure = Self.backgroundFailure
                }
            } catch {
                guard runID == self.runID, !Task.isCancelled else { return }
                noteFailure(error, profile: value)
            }
        }
        if let task {
            // Backgrounding ends this attempt even when no view of this session
            // is mounted (a reconnect from the terminal screen, for one).
            registry.track(attempt: attempt, task: task) { [weak self] in
                self?.handleBackground()
            }
        }
    }

    /// The terminals the switcher lists: every connected one.
    func openTerminals() -> [SSHTerminalRegistry.Terminal] { registry.openTerminals() }

    /// Shows a terminal the registry already holds: no dial, no sign-in. This
    /// session then stands for that terminal, so Reconnect and Edit Host act
    /// on it. Nothing happens when it has ended since the caller read it. A
    /// Rex terminal stands for its whole session: `pane` (one of that
    /// session's) is shown in it, else the pane it already shows stays.
    func show(_ terminal: SSHTerminalRegistry.Terminal, movingTo pane: RexPaneTarget? = nil) {
        guard registry.terminal(
            for: terminal.profile.id, folder: terminal.folder, rexPane: terminal.rexPane
        )?.channel === terminal.channel else { return }
        cancel()
        failure = nil
        hostFailure = nil
        folder = terminal.folder
        folderTerminalCommand = terminal.folderCommand
        rexPane = terminal.shownRexPane
        if let pane, let model = terminal.channel.rex, pane.sessionID == model.sessionID {
            model.show(pane.blockID)
            rexPane = pane
        }
        // A folder still waiting to open inside the opening terminal's
        // multiplexer belongs to that terminal, not this one.
        multiplexerFolder = nil
        connectedProfile = terminal.profile
        channel = terminal.channel
        showsTerminal = true
    }

    func saveHost(
        profile: SSHTerminalProfile,
        suppliedPassword: String? = nil,
        sudoPassword: String? = nil,
        onSaved: ((SSHTerminalProfile) -> Void)? = nil
    ) {
        let value = profile.normalized()
        guard value.isConfigured else { return }
        promptTarget = nil
        let makeStore = profileStore
        let old = makeStore().profile(id: value.id)
        if value.authentication == .password && value.savesPassword && suppliedPassword == nil
            && !value.reusesSavedPassword(of: old) {
            savingHostOnly = true
            passwordPrompt = true
            return
        }
        begin(value, savingHostOnly: true)
        let attempt = runID
        task = Task {
            do {
                // Updating a presence-protected item can wait for approval.
                // Never block the main actor on a Security call.
                try await Task.detached { try makeStore().save(value, password: suppliedPassword, sudoPassword: sudoPassword) }.value
                guard !Task.isCancelled, runID == self.runID else { return }
                registry.reconcile(saved: value)
                onSaved?(value)
            } catch {
                guard !Task.isCancelled, runID == self.runID else { return }
                failure = error.localizedDescription
            }
            // Saving may continue into a connect (Add Host for a folder
            // terminal). That attempt owns the flags now, so the save's tail
            // must not clear them.
            guard runID == attempt else { return }
            connecting = false
            savingHostOnly = false
        }
    }

    /// A fresh session using the same registry, profile store, and Rex direct
    /// transport, for a pane that opens its own terminal independently of this
    /// session's screen.
    func makePaneSession() -> SSHTerminalConnectSession {
        SSHTerminalConnectSession(
            registry: registry,
            profileStore: profileStore,
            openRexDirect: openRexDirect,
            rexTailnet: rexTailnet
        )
    }

    /// Shows a Rex pane of `profile`, the saved host Rex was read for, in a
    /// terminal of its own beside the host's shell: the open one if it is still
    /// connected, else a new connection with the host's sign-in. The host comes
    /// from the caller, not from this session's connection: a Rex list read
    /// over Tailscale has signed in nowhere. The session then stands for the
    /// pane, so Reconnect reopens it.
    func openRexPane(_ pane: RexPaneTarget, on profile: SSHTerminalProfile, suppliedPassword: String? = nil) {
        folder = nil
        folderTerminalCommand = nil
        multiplexerFolder = nil
        listsRexSessions = false
        rexPane = pane
        connect(profile: profile, suppliedPassword: suppliedPassword)
    }

    /// Shows a session of a Rex reached over Tailscale alone, on `pane`: the
    /// session's open terminal if it is still connected, else a new one
    /// (`connectTailnetRex`). The session then stands for it, so Reconnect
    /// reopens it the same way.
    func openTailnetRexPane(_ pane: RexPaneTarget, on host: RexTailnetHost) {
        folder = nil
        folderTerminalCommand = nil
        multiplexerFolder = nil
        listsRexSessions = false
        rexPane = pane
        connect(profile: host.profile)
    }

    /// A Rex pane over Rex's own Tailscale serving, with no SSH: no sign-in,
    /// password, Face ID, or host-key trust, since Rex admits this device by
    /// its Tailscale identity. The terminal is registered under the node's
    /// stand-in profile (`RexTailnetHost.profile`). A refusal says which
    /// Tailscale account Rex wants (`RexTailnetAccess`).
    private func connectTailnetRex(_ host: RexTailnetHost) {
        guard let rexPane else { return }
        let value = host.profile
        if let live = registry.terminal(for: value.id, folder: nil, rexPane: rexPane) {
            show(live, movingTo: rexPane)
            return
        }
        begin(value, savingHostOnly: false)
        promptTarget = nil
        connectedProfile = value
        let attempt = runID
        let openDirect = openRexDirect
        task = Task {
            defer { registry.untrack(attempt: attempt) }
            do {
                let owner = try SSHTerminalChannel(answersTerminalQueries: false)
                channel = owner
                let queue = SSHTerminalEventQueue()
                let pane: RexSessionConnection
                do {
                    let onWritable: @Sendable (Bool) -> Void = { writable in queue.push(.writabilityChanged(writable)) }
                    let (transport, control) = try await RexTailnetTransport.open(host: host, openDirect: openDirect, onWritable: onWritable)
                    pane = try await RexSessionConnection.open(
                        transport: transport, control: control, target: rexPane, queue: queue,
                        reopen: { token in
                            try await RexTailnetTransport.open(host: host, openDirect: openDirect, reconnectToken: token, onWritable: onWritable)
                        }
                    )
                } catch { queue.finish(); throw error }
                guard !Task.isCancelled, runID == self.runID else { queue.finish(); await pane.cancel(); return }
                owner.rex = RexSessionModel(connection: pane)
                owner.opened(pane)
                let adopted = registry.adopt(owner, profile: value, rexPane: rexPane, queue: queue)
                task = nil
                connecting = false
                if adopted {
                    showsTerminal = true
                } else {
                    failure = Self.backgroundFailure
                }
            } catch {
                guard runID == self.runID, !Task.isCancelled else { return }
                let message = RexTailnetAccess.refusal(error, host: host) ?? SSHTerminalChannel.message(error)
                failure = message
                closeUnregisteredChannel(reason: message)
                connecting = false
            }
        }
        if let task {
            registry.track(attempt: attempt, task: task) { [weak self] in
                self?.handleBackground()
            }
        }
    }

    /// A Rex pane of a saved SSH host whose Rex is reached over Tailscale: no
    /// SSH sign-in, password, Face ID, or host-key trust to open it. Side
    /// commands sign in when first needed (`RexHostTransport`). Oppi's own
    /// Tailscale node, on but not routing yet, gets a moment to come up. If
    /// it does not, or Rex does not answer there, the same pane opens over
    /// SSH (`overSSH`), as before.
    private func connectRexOverTailnet(
        _ value: SSHTerminalProfile, pane rexPane: RexPaneTarget, plan: RexRoutePlan,
        reconnecting: Bool, onSaved: ((SSHTerminalProfile) -> Void)?
    ) {
        begin(value, savingHostOnly: false)
        promptTarget = nil
        connectedProfile = value
        let attempt = runID
        let makeStore = profileStore
        task = Task {
            defer { registry.untrack(attempt: attempt) }
            do {
                let owner = try SSHTerminalChannel(answersTerminalQueries: false)
                channel = owner
                let queue = SSHTerminalEventQueue()
                let opened: (RexHostTransport, RexControl)?
                do {
                    opened = try await RexHostTransport.openOverTailnet(plan: plan, signIn: Self.signIn(value, store: makeStore)) { writable in
                        queue.push(.writabilityChanged(writable))
                    }
                } catch { queue.finish(); throw error }
                guard runID == self.runID, !Task.isCancelled else { queue.finish(); opened?.0.close(); return }
                guard let (transport, control) = opened else {
                    queue.finish()
                    connect(profile: value, reconnecting: reconnecting, overSSH: true, onSaved: onSaved)
                    return
                }
                let pane: RexSessionConnection
                do {
                    pane = try await RexSessionConnection.open(
                        transport: transport, control: control, target: rexPane, queue: queue,
                        // Opened over Tailscale with no sign-in: it comes back the same way.
                        reopen: rexReopen(for: value, queue: queue, tailscaleOnly: true)
                    )
                } catch { queue.finish(); transport.close(); throw error }
                guard !Task.isCancelled, runID == self.runID else { queue.finish(); await pane.cancel(); return }
                owner.rex = RexSessionModel(connection: pane)
                owner.opened(pane)
                let adopted = registry.adopt(owner, profile: value, rexPane: rexPane, queue: queue)
                task = nil
                connecting = false
                if adopted {
                    makeStore().rexHosts.markSeen(value)
                    showsTerminal = true
                } else {
                    failure = Self.backgroundFailure
                }
            } catch {
                guard runID == self.runID, !Task.isCancelled else { return }
                noteFailure(error, profile: value)
            }
        }
        if let task {
            registry.track(attempt: attempt, task: task) { [weak self] in
                self?.handleBackground()
            }
        }
    }

    /// How a Rex terminal of `value` reaches Rex: over Tailscale when the
    /// host's Rex said it serves there, for the host as saved now.
    private func routePlan(for value: SSHTerminalProfile) -> RexRoutePlan {
        planMaker(for: value)()
    }

    /// Makes a fresh route plan for `value` from any task: one per open, so
    /// a reconnect tries Tailscale again.
    private func planMaker(for value: SSHTerminalProfile, tailscaleOnly: Bool = false) -> @Sendable () -> RexRoutePlan {
        let makeStore = profileStore
        let host = RexDirectHost(profile: value)
        let tailnet = rexTailnet
        let openDirect = openRexDirect
        return {
            RexRoutePlan(
                host: host, store: makeStore().rexDirect, tailnet: tailnet,
                isCurrent: { makeStore().profile(id: host.id).map { RexDirectHost(profile: $0) == host } ?? false },
                tailscaleOnly: tailscaleOnly, openDirect: openDirect
            )
        }
    }

    /// How a Rex terminal of saved host `value` opens Rex again after its
    /// connection is lost (`RexHostTransport.reopen`). `tailscaleOnly`: it was
    /// opened over Tailscale with no SSH sign-in, and never signs in to come back.
    private func rexReopen(
        for value: SSHTerminalProfile, queue: SSHTerminalEventQueue, tailscaleOnly: Bool
    ) -> RexSessionConnection.Reopen {
        RexHostTransport.reopen(
            plan: planMaker(for: value, tailscaleOnly: tailscaleOnly),
            signIn: Self.signIn(value, store: profileStore),
            onWritable: { writable in queue.push(.writabilityChanged(writable)) }
        )
    }

    /// The credential a sign-in to `value` offers: the password just typed,
    /// else the saved one (approved with Face ID or the passcode), or the
    /// device key (the same approval).
    private static func authentication(
        for value: SSHTerminalProfile, suppliedPassword: String?, store makeStore: @escaping @Sendable () -> SSHTerminalProfileStore
    ) -> @Sendable () async throws -> SSHAuthentication {
        {
            switch value.authentication {
            case .password:
                if let suppliedPassword { return .password(suppliedPassword) }
                let stored = try await makeStore().approvedPassword(for: value)
                guard let stored else { throw SSHKeychainError.passwordRequired }
                return .password(stored)
            case .deviceKey:
                return .deviceKey(try await SSHIdentityKeyStore.authenticatedIdentity())
            }
        }
    }

    private static func dial(_ value: SSHTerminalProfile) -> @Sendable () async throws -> Int32 {
        { try await SSHDial.socket(host: value.host, port: value.port, whenNodeStopped: .direct) }
    }

    /// A later SSH sign-in to `value` for a Rex terminal's side commands: the
    /// saved credential only, never a password typed for one connect, and the
    /// host key as trusted then.
    private static func signIn(
        _ value: SSHTerminalProfile, store makeStore: @escaping @Sendable () -> SSHTerminalProfileStore
    ) -> RexHostTransport.SignIn {
        let authenticate = authentication(for: value, suppliedPassword: nil, store: makeStore)
        let dial = dial(value)
        return {
            let savedKey = try SSHKnownHosts().savedKey(host: value.host, port: value.port)
            return try await SSHConnection.open(
                username: value.username, savedHostKey: savedKey, prepareAuthentication: authenticate, dial: dial
            )
        }
    }

    /// Ends the Rex sessions connection; its screen has closed or Oppi left
    /// the foreground.
    func closeRexSessions() {
        rexSessions?.close()
        rexSessions = nil
    }

    /// Opens the terminal this session stands for again: its host, folder, and
    /// attach command, whichever screen opened the session. A Rex terminal
    /// reopens on the pane it showed last.
    func reconnect(suppliedPassword: String? = nil, onSaved: ((SSHTerminalProfile) -> Void)? = nil) {
        guard var profile = currentProfile else { return }
        if rexPane != nil, let shown = channel?.rex?.shownTarget { rexPane = shown }
        // A save that only changed which passwords are kept keeps this
        // connection; reconnecting with the older copy would delete the new one.
        if let stored = profileStore().profile(id: profile.id), stored.sameConnection(as: profile) {
            profile = stored
        }
        connect(
            profile: profile, suppliedPassword: suppliedPassword,
            reconnecting: true, onSaved: onSaved
        )
    }

    /// The Save Password switch on a reconnect's password sheet: it edits the
    /// profile being reconnected, not the opening screen's.
    func setPromptSavesPassword(_ saves: Bool) {
        promptTarget?.profile.savesPassword = saves
    }

    /// The password for the pending prompt, sent to the host it was asked for.
    func submitPrompt(password: String, onSaved: ((SSHTerminalProfile) -> Void)? = nil) {
        guard let target = promptTarget else { return }
        connect(
            profile: target.profile, suppliedPassword: password,
            reconnecting: target.isReconnect, onSaved: onSaved
        )
    }

    func trustAndConnect(
        profile: SSHTerminalProfile,
        onSaved: ((SSHTerminalProfile) -> Void)? = nil
    ) {
        let value = profile.normalized()
        guard value.host == attemptedHost, value.port == attemptedPort,
              case .unknownHostKey(let key) = hostFailure else { return }
        do {
            try SSHKnownHosts().trust(key, host: attemptedHost, port: attemptedPort)
            connect(profile: value, reconnecting: promptTarget?.isReconnect ?? false, onSaved: onSaved)
        } catch {
            failure = error.localizedDescription
        }
    }

    func forgetTrustedKey() {
        do {
            try SSHKnownHosts().forget(host: attemptedHost, port: attemptedPort)
            hostFailure = nil
            failure = "Trusted key forgotten. Verify the new fingerprint before trusting it."
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Stops a connect in flight. A shell the registry owns is not this
    /// session's to close: Disconnect and the host's lifecycle end it.
    func cancel() {
        stopAttempt()
        closeUnregisteredChannel(reason: "Closed by you.")
    }

    static let backgroundFailure = "Connection cancelled when Oppi entered the background. Connect again to open a fresh shell."

    /// An attempt cancelled by the background closes its channel as a
    /// background close, so a terminal screen that is up reconnects on return.
    func handleBackground() {
        password = ""
        passwordPrompt = false
        guard connecting else { return }
        stopAttempt()
        if let channel, !registry.holds(channel) { channel.closeForBackground() }
        failure = Self.backgroundFailure
    }

    private func stopAttempt() {
        registry.untrack(attempt: runID)
        runID = UUID()
        task?.cancel()
        task = nil
        password = ""
        connecting = false
        savingHostOnly = false
    }

    private func closeUnregisteredChannel(reason: String) {
        guard let channel, !registry.holds(channel) else { return }
        channel.close(reason: reason)
    }

    private func begin(_ profile: SSHTerminalProfile, savingHostOnly: Bool) {
        cancel()
        let id = UUID()
        runID = id
        attemptedHost = profile.host
        attemptedPort = profile.port
        connecting = true
        self.savingHostOnly = savingHostOnly
        failure = nil
        hostFailure = nil
        devicePasscodeChanged = false
    }

    private func noteFailure(_ error: any Error, profile: SSHTerminalProfile) {
        if (error as? SSHIdentityKeyStoreError) == .devicePasscodeChanged {
            devicePasscodeChanged = true
        }
        // A credential failure ends any kept approval: the next attempt asks again.
        if SSHApprovalCache.isAuthenticationFailure(error) { SSHApprovalCache.shared.invalidateAll() }
        hostFailure = error as? SSHConnectionError
        switch hostFailure {
        case .unknownHostKey, .hostKeyMismatch:
            failure = nil
            closeUnregisteredChannel(reason: "Host trust needs review. Use Edit Host to compare the fingerprints.")
        default:
            failure = SSHTerminalChannel.message(error)
            closeUnregisteredChannel(reason: failure ?? "Connection failed.")
        }
        connecting = false
        if let keychainError = error as? SSHKeychainError, keychainError == .passwordRequired {
            savingHostOnly = false
            passwordPrompt = true
            connectedProfile = profile
        }
    }
}
