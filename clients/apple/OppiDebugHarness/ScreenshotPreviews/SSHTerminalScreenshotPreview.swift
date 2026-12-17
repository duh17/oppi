#if DEBUG
import Synchronization
import DictationCore
import UIKit

/// Which OSC 7501 report this preview feeds through the real terminal engine.
enum SSHTerminalScreenshotStatus: String {
    case none, blocked
    /// A program reporting OSC 7501 working, so the status glyph draws the working spinner.
    case working
    /// A Rex session terminal: three panes in one window, over a fake host,
    /// so the pane switcher, the minimap, and the swipe draw.
    case rexPanes
    /// The scroll-smoothness runs: a plain shell, and the Rex session, each with
    /// thousands of history rows to fling through. `rexBusy` has its two
    /// neighbour panes stream output the whole time.
    case scrollback, rexScrollback, rexBusy
    /// The Rex session's connection drops a few seconds in, the first try to
    /// open it again fails, and the next resumes it where it was: the
    /// terminal's reconnecting status, then the pane carrying on.
    case rexReconnect
    /// A shell that asked for bracketed paste and echoes what it gets, under a
    /// Dictate whose recogniser plays a script (`PreviewScriptedVoiceSession`):
    /// words accumulate in the growing bubble and paste once on Insert or Send.
    case dictation
    /// A Rex pane whose Rex streams a dark theme (Tokyo Night), with pi drawn
    /// for it full screen and taking the mouse: what the pane looks like on
    /// the light app theme.
    case rexTheme
    /// A Rex pane running a program like Claude Code's full-screen view: it
    /// takes the mouse, marks a drag itself, and copies the mark on release
    /// (`PreviewSelectingProgram`).
    case rexClaude

    var isRex: Bool {
        self == .rexPanes || self == .rexScrollback || self == .rexBusy || self == .rexReconnect || self == .rexTheme
            || self == .rexClaude
    }
    /// Prints the latest scroll gesture's measurement (`SSHTerminalPreviewReadout.scrolled`).
    var measuresScroll: Bool { self == .scrollback || self == .rexScrollback || self == .rexBusy }
}

/// `SCREENSHOT_SCREEN=ssh-terminal`, `-status-blocked`, `-status-working`, `-rex-panes`, `-dictation`: the real
/// terminal at the root of a router stack, over an in-memory connection. A
/// Herdr-like screen in the grid, and `herdr api snapshot` answered with one
/// blocked agent so the toolbar overview and its badge render, beside two saved
/// machines: `mac-mini` with a working agent and `build box`, which cannot be
/// reached. The host runs Rex too, with a pane waiting on a permission, so the
/// Back pill's attention dot counts it. `status: .blocked`
/// also feeds real OSC 7501 bytes through libghostty.
final class SSHTerminalPreviewController: PreviewRootController {
    private enum DictationStage: String {
        case empty
        case oneLine = "1line"
        case threeLines = "3lines"
        case max
        case finishing
        case highlight
        case notice
        case show
        case busyLive
        case busyReview
        case backToLive
        case paneSwitchAway
        case paneSwitchReturn
        case topWithMinimap
        case reconnectKeepsTake

        var usesBusyBottomCursorScreen: Bool {
            self == .busyLive || self == .busyReview
        }

        var usesRexPanes: Bool {
            self == .paneSwitchAway || self == .paneSwitchReturn || self == .topWithMinimap
        }
    }

    private let status: SSHTerminalScreenshotStatus
    private let dictationStage: DictationStage?
    private let channel: SSHTerminalChannel?
    private let dictation: SSHTerminalDictation
    private let previewConnection: ServerConnection
    private let readout: SSHTerminalPreviewReadout
    private weak var terminalController: SSHTerminalViewController?
    private var didPresentDictationShow = false
    /// The fixture bytes the terminal plays, and the Rex session's event
    /// stream: tasks this controller owns, so a re-used launch leaves nothing
    /// running behind the preview it dropped.
    private var playback: Task<Void, Never>?
    private var consumption: Task<Void, Never>?

    init(status: SSHTerminalScreenshotStatus = .none, hostLabel: String = "alex@mac-studio") {
        self.status = status
        let rawStage = ProcessInfo.processInfo.environment["SCREENSHOT_STAGE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let dictationStage = status == .dictation ? rawStage.flatMap(DictationStage.init(rawValue:)) : nil
        self.dictationStage = dictationStage
        // `SCREENSHOT_COLOR_SCHEME` picks the side; a fresh `ThemeStore` reads it
        // and puts it in `ThemeRuntimeState`, which the terminal's chrome reads.
        if ProcessInfo.processInfo.environment["SCREENSHOT_COLOR_SCHEME"] == "light" {
            ScreenshotVolatileDefaults.applyTheme(.light)
        } else {
            ScreenshotVolatileDefaults.applyDarkTheme(true)
        }
        let themeStore = ThemeStore()
        // A server-scoped connection, as the app root injects, so the bar offers
        // Dictate on the shared dictation manager. The terminal holds it.
        let connection = ServerConnection()
        connection.setPreviewServerId("preview-server")
        let channel = try? SSHTerminalChannel()
        self.channel = channel
        let readout = SSHTerminalPreviewReadout()
        self.readout = readout
        let root = AppRootEnvironment.preview(
            coordinator: ConnectionCoordinator(serverStore: ServerStore()),
            themeStore: themeStore
        )
        let dictation: SSHTerminalDictation
        if status == .dictation {
            if dictationStage != nil {
                dictation = SSHTerminalDictation(
                    manager: VoiceInputManager(
                        noticeEnvironment: .neverExpiring,
                        showsFinalPassChanges: { true }
                    )
                )
            } else {
                dictation = PreviewScriptedVoiceSession.dictation()
            }
        } else {
            dictation = SSHTerminalDictation()
        }
        self.dictation = dictation
        self.previewConnection = connection
        let previewIdentity: SSHTerminalIdentity? = dictationStage == .reconnectKeepsTake
            ? SSHTerminalIdentity(profileID: UUID(), folder: nil)
            : nil
        var madeTerminal: SSHTerminalViewController?
        super.init(
            root: root,
            themeStore: themeStore,
            content: PreviewHost.screenStack(root: root) {
                // A channel that will not open leaves an empty window.
                guard let channel else { return UIViewController() }
                let controller = SSHTerminalViewController(
                    channel: channel,
                    reconnect: {},
                    editHost: {},
                    hostLabel: hostLabel,
                    dictationConnection: connection,
                    // No host to dial: a pane of another session is recorded, not opened.
                    rexPaneOpener: { readout.opened($0.blockID) },
                    dictation: dictation,
                    terminalIdentity: previewIdentity
                )
                madeTerminal = controller
                return controller
            }
        )
        self.terminalController = madeTerminal
        if let dictationStage, !dictationStage.usesRexPanes {
            Self.applyDictationStage(dictationStage, to: dictation, connection: connection)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        playback?.cancel()
        consumption?.cancel()
        if status.measuresScroll { SSHTerminalScrollMeter._gestureObserverForTesting = nil }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        readout.install(in: view)
        guard let channel else { return }
        let status = self.status
        if status.measuresScroll {
            let readout = readout
            SSHTerminalScrollMeter._gestureObserverForTesting = { readout.scrolled($0) }
        }
        let readout = readout
        var drops: (@MainActor () -> Void)?
        if status == .rexReconnect {
            drops = { readout.resumed() }
        }
        // The fixture's bytes, once the terminal above is its view controller.
        let panes: [RexFakeSession.Pane]? = switch status {
        case .rexTheme: [Self.darkThemedPiPane()]
        case .rexClaude: [Self.selectingClaudePane()]
        default: nil
        }
        playback = Task { @MainActor [weak self, drops] in
            guard let self else { return }
            if status.isRex || self.dictationStage?.usesRexPanes == true {
                self.consumption = await Self.playRexSession(
                    on: channel, workload: status.measuresScroll ? Self.scrollWorkload(status) : nil, drops: drops,
                    panes: panes
                )
                if let stage = self.dictationStage, stage.usesRexPanes {
                    await self.driveRexDictationPaneStage(stage, on: channel)
                }
            } else {
                self.play(on: channel)
            }
        }
        if dictationStage != nil, dictationStage != .show, dictationStage?.usesRexPanes != true {
            view.accessibilityIdentifier = "screenshot.ready"
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard dictationStage == .show, !didPresentDictationShow else { return }
        didPresentDictationShow = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let terminal = self.terminalController else { return }
            terminal.updatePropertiesIfNeeded()
            terminal.view.layoutIfNeeded()
            terminal.presentDictationFinalPassChanges(from: terminal.dictationTail.finalPassShowButton)
            self.view.accessibilityIdentifier = "screenshot.ready"
        }
    }

    private static let dictationLongLiveCommitted = "okay so the nightly build broke again on the release branch. i looked at the logs this morning and the blinker is complaining about a duplicate symbol in the networking module. did someone merge the retreat patch twice. it looks like the same file got added to both targets which would explain it. can you check the project file and remove the extra reference. after that run the unit tests locally before you push because the cache on the build machine is stable and it will hide the problem. I would also bump the version number since the last tag was already uploaded to the store last week. if the tests pass open a pull request against main and tag me as a reviewer. Let's not touch the database migration today, that one needs a proper review from Prius. thanks and ping me in the channel"
    private static let dictationLongLiveActive = "when it's green"
    private static let dictationLongLiveFull = "\(dictationLongLiveCommitted) \(dictationLongLiveActive)"
    private static let dictationLongFinal = "Okay, so the nightly build broke again on the release branch. I looked at the logs this morning and the linker is complaining about a duplicate symbol in the networking module. Did someone merge the retry patch twice? It looks like the same file got added to both targets, which would explain it. Can you check the project file and remove the extra reference? After that, run the unit tests locally before you push, because the cache on the build machine is stale and it will hide the problem. I would also bump the version number since the last tag was already uploaded to the store last week. If the tests pass, open a pull request against main and tag me as a reviewer. Let's not touch the database migration today; that one needs a proper review from Priya. Thanks, and ping me in the channel when it's green."

    private static func applyDictationStage(
        _ stage: DictationStage,
        to dictation: SSHTerminalDictation,
        connection: ServerConnection
    ) {
        let owner = SSHTerminalDictation.owner.rawValue
        dictation.claim(connection: connection)
        switch stage {
        case .empty:
            dictation.debugPublishLivePreview(committedText: "", activeText: "")
        case .oneLine:
            dictation.debugPublishLivePreview(
                committedText: "Check the logs on the",
                activeText: "build host"
            )
        case .threeLines:
            dictation.debugPublishLivePreview(
                committedText: "Check the logs on the build host and compare the networking module symbols against the last release tag",
                activeText: "before we merge"
            )
        case .max:
            dictation.debugPublishLivePreview(
                committedText: dictationLongLiveCommitted,
                activeText: dictationLongLiveActive
            )
        case .finishing:
            dictation.debugPublishProcessingPreview(
                text: "Check the logs on the build host and compare the networking module symbols against the last release tag before we merge"
            )
        case .busyLive:
            dictation.debugPublishLivePreview(
                committedText: "Run the unit tests locally before pushing and check the",
                activeText: "linker warnings"
            )
        case .busyReview:
            dictation.debugSetDraftText(dictationLongFinal)
            dictation.manager.debugPublishFinalPass(
                owner: owner,
                liveText: dictationLongLiveFull,
                finalText: dictationLongFinal,
                phase: .settled
            )
        case .highlight:
            dictation.debugSetDraftText(dictationLongFinal)
            dictation.manager.debugPublishFinalPass(
                owner: owner,
                liveText: dictationLongLiveFull,
                finalText: dictationLongFinal,
                phase: .landing
            )
        case .notice, .show, .backToLive, .paneSwitchAway, .paneSwitchReturn, .topWithMinimap, .reconnectKeepsTake:
            dictation.debugSetDraftText(dictationLongFinal)
            dictation.manager.debugPublishFinalPass(
                owner: owner,
                liveText: dictationLongLiveFull,
                finalText: dictationLongFinal,
                phase: .settled
            )
        }
    }

    private func driveRexDictationPaneStage(
        _ stage: DictationStage,
        on channel: SSHTerminalChannel
    ) async {
        // Wait briefly for the first Rex pane ("block:preview-pi") to settle.
        for _ in 0..<40 where channel.rex?.state.shown != "block:preview-pi" {
            try? await Task.sleep(for: .milliseconds(25))
        }
        terminalController?.syncDictationPane()
        Self.applyDictationStage(stage, to: dictation, connection: previewConnection)
        terminalController?.setNeedsUpdateProperties()
        terminalController?.updatePropertiesIfNeeded()

        if stage == .topWithMinimap {
            try? await Task.sleep(for: .milliseconds(150))
            terminalController?.rexMinimap.isAvailable = true
            terminalController?.rexMinimap.setSwitching(true)
            terminalController?.updateDictationTailPlacement()
            terminalController?.view.layoutIfNeeded()
            view.accessibilityIdentifier = "screenshot.ready"
            return
        }

        // Switch away to pane 2 ("block:preview-logs"): bubble must hide while draft stays on pane 1.
        _ = channel.rex?.show("block:preview-logs")
        for _ in 0..<40 where channel.rex?.state.shown != "block:preview-logs" {
            try? await Task.sleep(for: .milliseconds(25))
        }
        terminalController?.setNeedsUpdateProperties()
        terminalController?.updatePropertiesIfNeeded()

        if stage == .paneSwitchReturn {
            // Switch back to pane 1 ("block:preview-pi"): bubble must reappear with pane 1's draft.
            _ = channel.rex?.show("block:preview-pi")
            for _ in 0..<40 where channel.rex?.state.shown != "block:preview-pi" {
                try? await Task.sleep(for: .milliseconds(25))
            }
            terminalController?.setNeedsUpdateProperties()
            terminalController?.updatePropertiesIfNeeded()
        }
        try? await Task.sleep(for: .milliseconds(150))
        terminalController?.updateDictationTailPlacement()
        view.accessibilityIdentifier = "screenshot.ready"
    }

    private func play(on channel: SSHTerminalChannel) {
        guard !channel.connected else { return }
        // Echo what the composer and key strip send, escaped, so a driven run
        // (OPPI_UI_VALIDATE_TAPS) shows the bytes that reached the "PTY".
        // Both previews start in direct typing: a report never brings up the
        // chat bar, so the blocked variant shows the card and status symbol
        // over the terminal's own bar. The status variants run a login shell,
        // so only the root record picks the key strip.
        let readout = readout
        if status == .dictation {
            // A shell's line editor: pasted text arrives bracketed and is echoed as typed.
            channel.opened(PreviewConnection { [weak channel] bytes in
                readout.sent(bytes)
                let text = String(decoding: bytes, as: UTF8.self)
                    .replacingOccurrences(of: "\u{1b}[200~", with: "")
                    .replacingOccurrences(of: "\u{1b}[201~", with: "")
                channel?.event(.data(Data(text.utf8)))
            }, command: nil)
            if let grid = terminalController?.gridView,
               let geometry = grid.geometry(for: grid.bounds.size) {
                channel.engine.resize(geometry)
            }
            let initialScreen: String
            if dictationStage == .backToLive {
                initialScreen = scrollbackScreen("\u{1b}[", lines: 120)
            } else if dictationStage?.usesBusyBottomCursorScreen == true {
                initialScreen = busyDictationScreen("\u{1b}[")
            } else {
                initialScreen = dictationScreen("\u{1b}[")
            }
            channel.event(.data(Data(initialScreen.utf8)))
            if dictationStage == .backToLive {
                channel.engine.scroll(rows: -30)
                terminalController?.gridView?.drawFrame()
            } else if dictationStage == .reconnectKeepsTake, let reconnected = try? SSHTerminalChannel() {
                reconnected.opened(PreviewConnection { _ in }, command: nil)
                if let grid = terminalController?.gridView,
                   let geometry = grid.geometry(for: grid.bounds.size) {
                    reconnected.engine.resize(geometry)
                }
                let esc = "\u{1b}["
                reconnected.event(.data(Data(
                    "\(esc)2J\(esc)H\(esc)2mReconnected to alex@mac-studio (new SSH channel)\(esc)0m\r\n\(esc)32malex@mac-studio\(esc)0m \(esc)34m~/oppi\(esc)0m\r\n\(esc)?2004h\(esc)1m\u{276F}\(esc)0m ".utf8
                )))
                terminalController?.replaceChannel(reconnected)
            }
            terminalController?.dictationBubblePlacedAtTop = nil
            terminalController?.dictationBubbleHasMoved = false
            terminalController?.lastAppliedDictationPlacement = nil
            terminalController?.setNeedsUpdateProperties()
            terminalController?.updatePropertiesIfNeeded()
            terminalController?.updateDictationTailPlacement()
            return
        }
        channel.opened(PreviewConnection { [weak channel] bytes in
            readout.sent(bytes)
            let shown = String(decoding: bytes, as: UTF8.self).unicodeScalars.map { scalar -> String in
                switch scalar.value {
                case 0x1b: "\\e"
                case 0x0d: "\\r"
                case 0x0a: "\\n"
                case 0..<0x20: "^" + String(UnicodeScalar(UInt8(scalar.value + 0x40)))
                default: String(scalar)
                }
            }.joined()
            channel?.event(.data(Data("\r\nsent: \(shown)".utf8)))
        }, command: status == .none ? "herdr" : nil)
        let esc = "\u{1b}["
        let screen = switch status {
        case .none: herdrScreen(esc)
        case .scrollback: scrollbackScreen(esc, lines: Self.historyLines)
        case .blocked, .working, .rexPanes, .rexScrollback, .rexBusy, .rexReconnect, .dictation, .rexTheme, .rexClaude:
            statusScreen(esc)
        }
        var bytes = Data(screen.utf8)
        bytes.append(statusReports(status))
        channel.event(.data(bytes))
    }

    /// The terminal's connection is a `RexSessionConnection` to a fake Rex
    /// session of three panes (`RexFakeSession`), opened on the first. Its
    /// real control and data protocols run against the fake host, so a tap on
    /// the switcher menu or a minimap cell switches panes for real.
    /// Returns the task consuming the connection's events, which the caller owns.
    /// `drops`: the connection is lost and comes back (`rexReconnect`), and
    /// this runs once the pane has printed after it.
    static func playRexSession(
        on channel: SSHTerminalChannel, workload: RexScrollWorkload? = nil, drops: (@MainActor () -> Void)? = nil,
        panes given: [RexFakeSession.Pane]? = nil
    ) async -> Task<Void, Never>? {
        guard !channel.connected else { return nil }
        let esc = "\u{1b}["
        // Three icons for the bar's switcher: programs that report status put
        // their own mark first in the title (π, ✳), a plain shell has the
        // terminal glyph.
        let panes = given ?? [
            RexFakeSession.Pane(block: "block:preview-pi", label: "shell", title: "\u{03C0} - oppi", screen: (1...(workload?.historyLines ?? 80)).map { "\(esc)2mbuild log line \($0)\(esc)0m\r\n" }.joined() + "\(esc)1m\u{03C0}\(esc)0m in ~/oppi\r\n\(esc)32m>\(esc)0m refactor the connection\r\n\r\nThe terminal stands for the session.\r\nSwipe sideways to move between its panes.\r\n", records: #"[{"state":"working","app":"pi"}]"#),
            RexFakeSession.Pane(block: "block:preview-logs", label: "shell", title: "tail -f server.log", screen: "\(esc)2m12:01:09\(esc)0m listening on :7749\r\n\(esc)2m12:01:11\(esc)0m GET /health 200\r\n", records: #"[{"state":"blocked","kind":"permission"}]"#),
            RexFakeSession.Pane(block: "block:preview-claude", label: "shell", title: "\u{2733} Fixing the build", screen: "\(esc)1mclaude\(esc)0m in ~/dotfiles\r\n\(esc)32m>\(esc)0m fix the build\r\n\r\nReading the failing target.\r\n", records: #"[{"state":"idle","app":"claude"}]"#),
        ]
        let fake = RexFakeSession(sessionID: "session:preview", panes: panes)
        guard let (transport, control) = try? await fake.connect() else { return nil }
        let queue = SSHTerminalEventQueue()
        let tries = Mutex(0)
        // The first try finds the host still away; the next one gets back in.
        let reopen: RexSessionConnection.Reopen = { token in
            let attempt = tries.withLock { tries in
                tries += 1
                return tries
            }
            try await Task.sleep(for: .milliseconds(1500))
            if attempt == 1 { throw RexClientError.timedOut }
            return try await fake.connect(reconnectToken: token)
        }
        guard let connection = try? await RexSessionConnection.open(
            transport: transport, control: control,
            target: RexPaneTarget(sessionID: fake.sessionID, blockID: panes[0].block, label: "pi"), queue: queue,
            reopen: drops == nil ? nil : reopen
        ) else { return nil }
        channel.rex = RexSessionModel(connection: connection)
        channel.opened(PreviewRexHostConnection(session: connection))
        let consume = Task { await channel.consume(queue) }
        let drive: Task<Void, Never>? = if let drops {
            dropAndResume(panes[0].block, in: fake, then: drops)
        } else if workload?.busyNeighbours == true {
            driveNeighbours(of: panes[0].block, in: fake)
        } else {
            nil
        }
        return Task {
            await withTaskCancellationHandler { await consume.value } onCancel: {
                consume.cancel()
                drive?.cancel()
            }
        }
    }

    /// pi full screen in a Rex pane, drawn for the dark theme its Rex reports
    /// (Tokyo Night, as Rex.app sets it from the Mac's Ghostty config): pi's
    /// navy prompt bar and dark green tool box, with the rest in the
    /// terminal's own foreground. It takes the mouse, as pi's full-screen view does.
    nonisolated static func darkThemedPiPane() -> RexFakeSession.Pane {
        let esc = "\u{1b}["
        func bar(_ rgb: String, _ lines: [String]) -> String {
            lines.map { "\(esc)48;2;\(rgb)m \($0)\(esc)K\(esc)0m\r\n" }.joined()
        }
        let text = "\(esc)38;2;225;226;230m"
        let blue = "\(esc)38;2;140;158;230m"
        let muted = "\(esc)38;2;166;168;176m"
        let screen = "\(esc)?1049h\(esc)?1000h\(esc)?1002h\(esc)?1006h\(esc)H\(esc)2J"
            + bar("43;49;80", ["\(text)List the last five commits."])
            + "\r\n"
            + bar("31;61;48", ["\(blue)$ git log main -5 --oneline", "", "Agent-Model: anthropic/claude", "Agent-Reasoning: high", "", "\(muted)Took 0.0s"])
            + "\r\n"
            + "The last five commits on \(blue)main\(esc)39m,\r\nnewest first.\r\n\r\n"
            + "\(blue)1.\(esc)39m \(blue)658463483\(esc)39m: a Pushing busy\r\n   animation in Settings > Chat.\r\n"
            + "\(blue)2.\(esc)39m \(blue)07507e635\(esc)39m: the now-playing\r\n   drawer stays as tall as its content.\r\n\r\n"
            + "\(muted)oppi (main) | claude-opus-5-5\(esc)0m\r\n"
        return RexFakeSession.Pane(
            block: "block:preview-pi", label: "shell", title: "\u{03C0} - oppi", screen: screen,
            records: #"[{"state":"idle","app":"pi"}]"#,
            theme: ##""foreground":"#c0caf5","background":"#1a1b26","cursor":"#c0caf5","palette":["0=#15161e","1=#f7768e","2=#9ece6a","3=#e0af68","4=#7aa2f7","5=#bb9af7","6=#7dcfff","7=#a9b1d6","8=#414868"]"##
        )
    }

    /// Claude Code in a Rex pane, answering the user's question, with its
    /// prompt box and status line under the answer. It selects for itself, so
    /// a drag the terminal hands it marks and copies its text.
    nonisolated static func selectingClaudePane() -> RexFakeSession.Pane {
        let rule = PreviewSelectingProgram.Line(String(repeating: "\u{2500}", count: 38), dim: true)
        let program = PreviewSelectingProgram(lines: [
            .init("> which tools read my keybindings file?", dim: true),
            .init(""),
            .init("\u{25CF} Oppi is the only one that reads"),
            .init("  your own keybindings file. Pi and"),
            .init("  Claude Code keep their own."),
            .init(""),
            rule,
            .init("\u{276F} "),
            rule,
            .init("  main                        66k/1M", dim: true),
            .init("  \u{23F5}\u{23F5} auto mode on (shift+tab to cycle)", dim: true),
        ])
        return RexFakeSession.Pane(
            block: "block:preview-claude", label: "shell", title: "\u{2733} Claude Code",
            screen: program.screen, records: #"[{"state":"idle","app":"claude"}]"#,
            program: { program.received($0) }
        )
    }

    /// The world a Rex panel over `playRexSession`'s terminal reads: the usual
    /// preview (`RexFakeWorld.preview()`) plus that terminal's own session, its
    /// panes under the same block ids and folders, so the panel's pane rows say
    /// what runs where and the host's other sessions sit under them.
    nonisolated static func rexPanelWorld() -> RexFakeWorld {
        func pane(_ block: String, _ title: String, _ folder: String, _ command: String?, _ records: String) -> RexFakeWorld.Pane {
            RexFakeWorld.Pane(
                block: block, title: title, pwd: "file://mac-studio" + folder, records: records,
                command: command, commandPwd: command == nil ? nil : folder
            )
        }
        let session = RexFakeWorld.Session(
            id: "session:preview", label: "oppi", serverLabel: "oppi",
            windows: [RexFakeWorld.Window(
                id: "window:preview", label: "Window 1", focused: "block:preview-pi",
                panes: [
                    pane("block:preview-pi", "\u{03C0} - oppi", "/Users/alex/workspace/oppi", "pi", #"[{"state":"working","app":"pi"}]"#),
                    pane("block:preview-logs", "tail -f server.log", "/Users/alex/workspace/oppi/server/logs", "tail", "[]"),
                    pane("block:preview-claude", "\u{2733} Fixing the build", "/Users/alex/dotfiles", "claude", #"[{"state":"idle","app":"claude"}]"#),
                ]
            )]
        )
        return RexFakeWorld(sessions: [session] + RexFakeWorld.preview().sessions)
    }

    /// What a scroll-smoothness run plays: how much history the shown pane has
    /// and whether the other panes stream output meanwhile.
    struct RexScrollWorkload {
        let historyLines: Int
        let busyNeighbours: Bool
    }

    static let historyLines = 6_000

    private static func scrollWorkload(_ status: SSHTerminalScreenshotStatus) -> RexScrollWorkload {
        RexScrollWorkload(historyLines: historyLines, busyNeighbours: status == .rexBusy)
    }

    /// The shown pane prints, the network goes away three seconds in, and once
    /// its stream has resumed the pane prints again; then `resumed` runs.
    private static func dropAndResume(
        _ shown: String, in fake: RexFakeSession, then resumed: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            fake.dataHosts.first { $0.block == shown }?.emit("\r\nstep 1: reading the failing target\r\n")
            try? await Task.sleep(for: .milliseconds(500))
            fake.dropConnections()
            while !Task.isCancelled {
                if let host = fake.dataHosts.first(where: { $0.resumedAt != nil && $0.isWelcomed }) {
                    try? await Task.sleep(for: .milliseconds(300))
                    host.emit("step 2: resumed where it left off\r\n")
                    try? await Task.sleep(for: .milliseconds(500))
                    resumed()
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Output from every pane but the shown one, as busy agents print it: about
    /// 100 KB of coloured lines each, as fast as the stream takes them, until cancelled.
    private static func driveNeighbours(of shown: String, in fake: RexFakeSession) -> Task<Void, Never> {
        let esc = "\u{1b}["
        let chunk = (0..<1000).map { "\(esc)3\($0 % 6 + 1)magent\(esc)0m step \($0): reading Sources/Feature/File\($0).swift and rewriting the failing case\r\n" }.joined()
        return Task.detached {
            while !Task.isCancelled {
                for host in fake.dataHosts where host.isStreaming && host.block != shown { host.emit(chunk) }
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    private func herdrScreen(_ esc: String) -> String {
        [
            "\(esc)2J\(esc)H",
            "\(esc)38;5;3m\u{25d0} \(esc)1mdotfiles\(esc)0m                     \(esc)2mtab 1\(esc)0m\r\n",
            "\(esc)38;5;3m\u{25d0} 1 needs you\(esc)0m\r\n",
            "\(esc)38;5;4m\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\(esc)0m\r\n\r\n",
            "\(esc)48;5;236m can you tidy the ssh terminal header \(esc)0m\r\n\r\n",
            "\(esc)3;38;5;67mThe header has a status row and a warning\r\nthat duplicate the toolbar. Let me check.\(esc)0m\r\n\r\n",
            "\(esc)42;30m[bash]\(esc)0m rg -n networkChanged Oppi/\r\n\r\n",
            "Allow running \(esc)1mrg\(esc)0m?  \(esc)7m Yes \(esc)0m  No  Always\r\n\r\n",
            "\(esc)38;5;5m\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\(esc)0m\r\n",
            "\(esc)2m$0.146 \u{2502} 1.9%/1.0M \u{2502} mac-studio\(esc)0m",
        ].joined()
    }

    /// A shell that has printed `lines` rows: the history a fling scrolls through.
    private func scrollbackScreen(_ esc: String, lines: Int) -> String {
        (1...lines).map { "\(esc)2mbuild log line \($0)\(esc)0m\r\n" }.joined() + "\(esc)32m$\(esc)0m "
    }

    /// A login shell that turned on bracketed paste, as bash 5.1 and zsh do.
    private func dictationScreen(_ esc: String) -> String {
        [
            "\(esc)2J\(esc)H",
            "\(esc)2mLast login: Fri Nov 13 09:12:44 on ttys004\(esc)0m\r\n",
            "\(esc)32malex@mac-studio\(esc)0m \(esc)34m~/oppi\(esc)0m\r\n",
            "\(esc)?2004h\(esc)1m\u{276F}\(esc)0m ",
        ].joined()
    }

    /// A busy terminal session (build output + Claude Code prompt on the last
    /// row) so the cursor sits at the bottom and the dictation bubble lifts to
    /// the top instead of hiding where Insert will paste.
    private func busyDictationScreen(_ esc: String) -> String {
        let logLines = (1...38).map { line in
            let step = switch line % 4 {
            case 0: "\(esc)32m\u{2713}\(esc)0m Suite \"NetworkingTests\" case \(line) passed (0.0\(line % 9)s)"
            case 1: "\(esc)2m[build]\(esc)0m Compiling Oppi/Features/SSHTerminal/File\(line).swift"
            case 2: "\(esc)33m[warn]\(esc)0m Checking symbol table in module group \(line)"
            default: "\(esc)34m[git]\(esc)0m  comparing release-63 against main (chunk \(line))"
            }
            return "\(step)\r\n"
        }.joined()
        let rule = "\(esc)2m" + String(repeating: "\u{2500}", count: 44) + "\(esc)0m\r\n"
        return [
            "\(esc)2J\(esc)H",
            logLines,
            "\(esc)1m\u{25CF}\(esc)0m Ready to patch the linker target and rerun.\r\n",
            rule,
            "\(esc)?2004h\(esc)1m\u{276F}\(esc)0m ",
        ].joined()
    }

    private func statusScreen(_ esc: String) -> String {
        "\(esc)2J\(esc)H Allow running rg?  Yes  No  Always\r\n"
    }

    private func statusReports(_ status: SSHTerminalScreenshotStatus) -> Data {
        switch status {
        case .none, .rexPanes, .scrollback, .rexScrollback, .rexBusy, .rexReconnect, .dictation, .rexTheme, .rexClaude:
            return Data()
        case .blocked:
            return osc("state=blocked:kind=permission:app=pi:msg=\(b64("Allow running rg in the repo?"))")
        case .working:
            return osc("state=working:app=pi:msg=\(b64("Running the test suite"))")
        }
    }

    private func osc(_ body: String) -> Data { Data("\u{1b}]7501;\(body)\u{1b}\\".utf8) }

    private func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
}

/// A recogniser that plays one take's reports on a timer, as on-device
/// dictation sends them: guesses for the phrase being spoken, revised as it
/// goes, then the phrase's final result. Its last phrase is still a guess when
/// the script ends, so Stop has words left to type.
@MainActor
final class PreviewScriptedVoiceSession: DictationEngineSession {
    let events: AsyncThrowingStream<DictationEvent, Error>
    let levels: AsyncStream<DictationLevelFrame>
    var metrics: DictationEngineMetrics? { nil }
    var finalPassReport: DictationFinalPassReport { DictationFinalPassReport() }
    var keptAudio: DictationKeptAudio? { nil }
    var finalWords: [DictationWord]? { nil }
    private let eventSink: AsyncThrowingStream<DictationEvent, Error>.Continuation
    private let levelSink: AsyncStream<DictationLevelFrame>.Continuation
    private var playback: Task<Void, Never>?

    static let script: [DictationEvent] = [
        .partialTranscript("Find"), .partialTranscript("Find the"), .partialTranscript("Find the flaky"),
        .partialTranscript("Find the flaky test"), .partialTranscript("Find the flaky test in the"),
        .partialTranscript("Find the flaky test in the terminal"),
        .appendFinalTranscript("Find the flaky test in the terminal sweet"),
        .partialTranscript(" and"), .partialTranscript(" and fix it"), .partialTranscript(" and fix it with"),
        .partialTranscript(" and fix it with out"), .partialTranscript(" and fix it without adding"),
        .partialTranscript(" and fix it without adding retries"),
    ]

    static let finalText = "Find the flaky test in the terminal suite and fix it without adding retries."

    /// The terminal's Dictate on a manager whose only recogniser is this one.
    static func dictation() -> SSHTerminalDictation {
        SSHTerminalDictation(manager: VoiceInputManager(
            providerRegistry: VoiceProviderRegistry(providers: [
                PreviewScriptedVoiceProvider(engine: .classicDictation),
                PreviewScriptedVoiceProvider(engine: .modernSpeech),
            ]),
            systemAccess: PreviewVoiceSystemAccess(),
            showsFinalPassChanges: { true }
        ))
    }

    init() {
        (events, eventSink) = AsyncThrowingStream.makeStream()
        (levels, levelSink) = AsyncStream.makeStream()
    }

    func start() async throws -> DictationStartTimings {
        let eventSink = eventSink
        let levelSink = levelSink
        playback = Task {
            for (step, event) in Self.script.enumerated() {
                // A voice level every 50 ms, so the orb moves as if someone spoke.
                for tick in 0..<14 {
                    try? await Task.sleep(for: .milliseconds(50))
                    if Task.isCancelled { return }
                    levelSink.yield(DictationLevelFrame(level: 0.35 + 0.3 * Float((tick + step) % 5) / 4))
                }
                eventSink.yield(event)
            }
        }
        return DictationStartTimings(analyzerStartMs: 0, audioStartMs: 0)
    }

    func rebuildCapture() async throws {}

    func stop() async {
        playback?.cancel()
        eventSink.yield(.replaceFinalTranscript(Self.finalText, snap: true, committedText: Self.finalText, activeText: ""))
        eventSink.finish()
        levelSink.finish()
    }

    func cancel() async { end() }

    private func end() {
        playback?.cancel()
        eventSink.finish()
        levelSink.finish()
    }
}

@MainActor
private final class PreviewScriptedVoiceProvider: DictationEngine {
    nonisolated let id: DictationEngineID
    nonisolated let capabilities = DictationEngineCapabilities(onDevice: true)

    init(engine: VoiceInputManager.TranscriptionEngine) {
        self.id = engine.engineID
    }

    func prewarm(_: DictationTakeRequest) async throws {}
    func prepare(_: DictationTakeRequest) async throws -> DictationPreparation {
        DictationPreparation()
    }

    nonisolated func makeSession(
        _: DictationTakeRequest,
        preparation _: DictationPreparation,
        clock _: any DictationClock
    ) throws -> any DictationEngineSession {
        MainActor.assumeIsolated { PreviewScriptedVoiceSession() }
    }

    func unload() async {}
}

/// Permissions granted and no audio session: the script needs no microphone.
@MainActor
private struct PreviewVoiceSystemAccess: VoiceInputSystemAccessing {
    var hasMicPermission: Bool { true }
    func requestMicPermission() async -> Bool { true }
    func activateAudioSession(inAppPlaybackActive: Bool) throws {}
    func activateBuiltInAudioSession(inAppPlaybackActive: Bool) throws {}
    func deactivateAudioSession() {}
    func allowSystemAlertInterruptions() {}
    func allowServerDictation(to recipient: AISharingConsent.Recipient, serverId: String?) async -> Bool { true }
}

/// What a driven run (a UI test) reads of the preview: the bytes the terminal
/// sent to its "host" as hex (`04` for ^D, one group per write; `none` before any), and the pane
/// of another Rex session the panel asked to open (`none` until one is). Two
/// tiny labels, nearly transparent and untouchable, still in the accessibility tree.
@MainActor
final class SSHTerminalPreviewReadout {
    private let sentLabel = UILabel()
    private let openedLabel = UILabel()
    private let scrollLabel = UILabel()
    private let resumedMarker = UILabel()
    private var sentGroups: [String] = []
    private var gestures = 0

    func install(in view: UIView) {
        let labels = [
            (sentLabel, "sshTerminal.preview.sent"), (openedLabel, "sshTerminal.preview.opened"),
            (scrollLabel, "sshTerminal.preview.scroll"),
        ]
        for (label, id) in labels {
            label.translatesAutoresizingMaskIntoConstraints = false
            label.font = .systemFont(ofSize: 1)
            label.alpha = 0.02
            label.isUserInteractionEnabled = false
            label.isAccessibilityElement = true
            label.accessibilityIdentifier = id
            // Not empty: an element with no text is not in the accessibility tree.
            label.accessibilityLabel = "none"
            label.text = "none"
            view.addSubview(label)
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: 6).isActive = true
            label.heightAnchor.constraint(greaterThanOrEqualToConstant: 6).isActive = true
        }
        NSLayoutConstraint.activate([
            sentLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            sentLabel.topAnchor.constraint(equalTo: view.topAnchor),
            openedLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            openedLabel.topAnchor.constraint(equalTo: sentLabel.bottomAnchor),
            scrollLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollLabel.topAnchor.constraint(equalTo: openedLabel.bottomAnchor),
        ])
    }

    /// The latest terminal scroll gesture the grid measured, as `key=value` words
    /// after a running count (`none` before the first): what the device's
    /// per-visit event sums, so a UI run reads the same numbers.
    func scrolled(_ gesture: SSHTerminalScrollMeter.Gesture) {
        gestures += 1
        let words = [
            "gesture=\(gestures)", "duration_ms=\(String(format: "%.4g", gesture.durationMs))",
            "frames=\(gesture.frames)", "hitches=\(gesture.hitches)",
            "hitch_ratio=\(String(format: "%.4g", gesture.hitchRatio))",
            "worst_frame_ms=\(String(format: "%.4g", gesture.worstFrameMs))",
            "deferred_bytes=\(gesture.deferredBytes)", "terminal_mode=\(gesture.mode.rawValue)",
            "scroll_path=\(gesture.path.rawValue)",
        ]
        scrollLabel.text = words.joined(separator: " ")
        scrollLabel.accessibilityLabel = scrollLabel.text
    }

    func sent(_ bytes: Data) {
        sentGroups.append(bytes.map { String(format: "%02X", $0) }.joined(separator: " "))
        sentLabel.text = sentGroups.joined(separator: " ")
        sentLabel.accessibilityLabel = sentLabel.text
    }

    func opened(_ block: String) {
        openedLabel.text = block
        openedLabel.accessibilityLabel = block
    }

    /// The Rex session came back by itself (`rexReconnect`): a marker that is
    /// only there once it has, for a UI run to wait on.
    func resumed() {
        guard let host = sentLabel.superview, resumedMarker.superview == nil else { return }
        resumedMarker.translatesAutoresizingMaskIntoConstraints = false
        resumedMarker.font = .systemFont(ofSize: 1)
        resumedMarker.alpha = 0.02
        resumedMarker.isAccessibilityElement = true
        resumedMarker.accessibilityIdentifier = "sshTerminal.preview.resumed"
        resumedMarker.text = "resumed"
        host.addSubview(resumedMarker)
        NSLayoutConstraint.activate([
            resumedMarker.leadingAnchor.constraint(equalTo: scrollLabel.leadingAnchor),
            resumedMarker.topAnchor.constraint(equalTo: scrollLabel.bottomAnchor),
        ])
    }
}

/// A Rex pane's connection with the host's own side channels: the pane's
/// terminal is the fake session's, and the bridge stream beside it (which the
/// Rex panel reads the session's panes and the host's other sessions over) is
/// the fake host that lists them (`rexPanelWorld()`).
private struct PreviewRexHostConnection: SSHTerminalConnection {
    let session: RexSessionConnection
    /// The fake Rex beside the pane's own session, which answers every bridge.
    private let host: RexFakeWorld

    init(session: RexSessionConnection) {
        self.session = session
        host = SSHTerminalPreviewController.rexPanelWorld()
    }

    func send(_ bytes: Data) async throws { try await session.send(bytes) }
    func resize(columns: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async throws {
        try await session.resize(columns: columns, rows: rows, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }
    func run(_ command: String, input: Data) async throws -> SSHExecResult { try await session.run(command, input: input) }
    func openStream(command: String, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream {
        guard RexBridge.isBridge(command) else { throw SSHConnectionError.notConnected }
        return host.host().open(sink: sink)
    }
    func checkAlive() async throws { try await session.checkAlive() }
    func close() { session.close() }
    func cancel() async { await session.cancel() }
}

private actor PreviewConnection: SSHTerminalConnection {
    let echo: @MainActor (Data) -> Void
    init(echo: @escaping @MainActor (Data) -> Void) {
        self.echo = echo
    }

    func send(_ bytes: Data) async throws { await echo(bytes) }
    func resize(columns: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async throws {}
    func checkAlive() async throws {}
    nonisolated func close() {}
    func cancel() async {}

    func openStream(command: String, sink: @escaping SSHPTYByteSink) async throws -> SSHExecStream {
        guard RexBridge.isBridge(command) else { throw SSHConnectionError.notConnected }
        return RexFakeHost.preview().open(sink: sink)
    }
    func run(_ command: String, input: Data) async throws -> SSHExecResult {
        if command == "sh -s" { // a keybinding file read: none here, so defaults
            return SSHExecResult(output: Data(), errorOutput: Data("No such file".utf8), exitStatus: 1)
        }
        if command == HerdrRemote.machinesCommand {
            let machines = #"[{"id":"aa11","label":"mac-mini","enabled":true},{"id":"bb22","label":"build box","enabled":true}]"#
            return SSHExecResult(output: Data(machines.utf8), errorOutput: Data(), exitStatus: 0)
        }
        if command == HerdrRemote.snapshotCommand(machine: "aa11") {
            let json = #"{"result":{"snapshot":{"workspaces":[{"workspace_id":"w1","label":"tools","focused":true}],"tabs":[{"tab_id":"w1:t1","workspace_id":"w1","label":"1"}],"agents":[{"pane_id":"w1:p1","workspace_id":"w1","tab_id":"w1:t1","agent":"pi","agent_status":"working","focused":true,"terminal_title_stripped":"Adding skill frontmatter"}]}}}"#
            return SSHExecResult(output: Data(json.utf8), errorOutput: Data(), exitStatus: 0)
        }
        if command == HerdrRemote.snapshotCommand(machine: "bb22") {
            return SSHExecResult(output: Data(), errorOutput: Data("ssh: connect to host build port 22: Operation timed out".utf8), exitStatus: 255)
        }
        let json = #"{"result":{"snapshot":{"workspaces":[{"workspace_id":"w1","label":"dotfiles","focused":true},{"workspace_id":"w2","label":"oppi","focused":false}],"tabs":[{"tab_id":"w1:t1","workspace_id":"w1","label":"1"},{"tab_id":"w2:t1","workspace_id":"w2","label":"1"}],"agents":[{"pane_id":"w1:p1","workspace_id":"w1","tab_id":"w1:t1","agent":"pi","agent_status":"blocked","focused":true,"terminal_title_stripped":"Allow running rg?"},{"pane_id":"w2:p1","workspace_id":"w2","tab_id":"w2:t1","agent":"claude","agent_status":"working","focused":false,"terminal_title_stripped":"Fixing the build"},{"pane_id":"w2:p2","workspace_id":"w2","tab_id":"w2:t1","agent":"grok","agent_status":"done","focused":false,"terminal_title_stripped":"Summarized the diff"},{"pane_id":"w2:p3","workspace_id":"w2","tab_id":"w2:t1","agent":"codex","agent_status":"idle","focused":false,"terminal_title_stripped":"Ready"}]}}}"#
        return SSHExecResult(output: Data(json.utf8), errorOutput: Data(), exitStatus: 0)
    }
}
/// A stand-in for the host's Rex server, behind the byte pipe `RexBridge.command`
/// opens: it upgrades the connection, welcomes the hello, answers each request
/// from `responder`, and sends events the caller makes up (`emit…`), all as
/// Rex frames them. Previews and the Rex overview's tests use it, so the
/// client under test speaks the real wire protocol to something that only
/// decides the answers.
final class RexFakeHost: Sendable {
    enum Answer: Sendable {
        /// The result's JSON.
        case result(String)
        case refuse(code: String, message: String)
        /// No answer until `respond` or `refuse` gives one.
        case hold
    }

    struct Request: Sendable, Equatable {
        let id: String
        let method: String
        /// The request's payload as JSON, keys sorted.
        let payload: String

        /// A string field of the payload, such as `block_id`.
        func string(_ key: String) -> String? {
            let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
            return object?[key] as? String
        }
    }

    private struct State {
        var sink: SSHPTYByteSink?
        var inbound = Data()
        var upgraded = false
        var requests: [Request] = []
        var seq = 0
        var closed = false
        var helloToken: String?
        /// The connection is half open (`silence`): nothing reaches the client.
        var silent = false
        var pings = 0
    }

    private let state = Mutex(State())
    private let responder: @Sendable (Request) -> Answer
    private let reportsClose: Bool
    /// The welcome's `client` for the hello's reconnect token (nil without
    /// one), as Rex's JSON; nil leaves `client` out.
    private let welcomeClient: (@Sendable (String?) -> String?)?

    /// `reportsClose` false models a host whose close comes back late, as
    /// SSH's does (the channel is only closed once the peer answers): closing
    /// the stream reports nothing until `end(status:)`.
    init(
        reportsClose: Bool = true,
        welcomeClient: (@Sendable (String?) -> String?)? = nil,
        _ responder: @escaping @Sendable (Request) -> Answer
    ) {
        self.reportsClose = reportsClose
        self.welcomeClient = welcomeClient
        self.responder = responder
    }

    /// The reconnect token the client's hello carried, if any.
    var helloToken: String? { state.withLock { $0.helloToken } }

    /// The network under the stream went away: no close frame, the channel
    /// just ends with a signal, as an SSH channel or a TLS stream reports it.
    func drop() {
        let sink = state.withLock { state -> SSHPTYByteSink? in
            guard !state.closed else { return nil }
            state.closed = true
            return state.sink
        }
        sink?(.exitSignal("the network went away"))
        sink?(.closed)
    }

    /// The far end went away without a word (a phone's network left the
    /// Wi-Fi it was on, a host that slept): the client's bytes still go out,
    /// but nothing comes back, not even a pong.
    func silence() {
        state.withLock { $0.silent = true }
    }

    /// The client's pings, each answered with a pong while the host is not silent.
    var pings: Int { state.withLock { $0.pings } }

    /// Every request received, in order.
    var requests: [Request] { state.withLock { $0.requests } }
    /// The client closed its end of the pipe.
    var isClosed: Bool { state.withLock { $0.closed } }
    /// A stream has been opened on this host.
    var isOpen: Bool { state.withLock { $0.sink != nil } }

    /// The client's end of the pipe. Its output reaches `sink`, as the SSH
    /// channel's does; closing it reports `.closed` there.
    func open(sink: @escaping SSHPTYByteSink) -> SSHExecStream {
        state.withLock { $0.sink = sink }
        return SSHExecStream(
            send: { [self] in receive($0) },
            close: { [self] in
                let sink = state.withLock { state -> SSHPTYByteSink? in
                    guard !state.closed else { return nil }
                    state.closed = true
                    return state.sink
                }
                if reportsClose { sink?(.closed) }
            }
        )
    }

    func respond(to request: Request, _ json: String) {
        deliver([Self.text(#"{"type":"response","id":\#(Self.quoted(request.id)),"seq":0,"payload":\#(json)}"#)])
    }

    func refuse(_ request: Request, code: String, message: String) {
        deliver([Self.text(Self.refusal(request.id, code, message))])
    }

    /// A server event: `type` with `payload` (JSON), framed with the next `seq`.
    func emit(_ type: String, _ payload: String) {
        let seq = state.withLock { state -> Int in
            state.seq += 1
            return state.seq
        }
        deliver([Self.text(#"{"type":"event","seq":\#(seq),"payload":{"type":\#(Self.quoted(type)),"payload":\#(payload)}}"#)])
    }

    func sessionEvent(_ session: String, _ type: String, _ payload: String) {
        emit("session_event", #"{"session_id":\#(Self.quoted(session)),"event":{"type":\#(Self.quoted(type)),"payload":\#(payload)}}"#)
    }

    func blockEvent(_ session: String, _ block: String, _ name: String, _ payload: String) {
        sessionEvent(session, "block_event", #"{"block_id":\#(Self.quoted(block)),"creator_name":"com.superlogical.terminal","name":\#(Self.quoted(name)),"payload":\#(payload)}"#)
    }

    func viewChanged(_ session: String, revision: Int) {
        sessionEvent(session, "session_view_changed", #"{"revision":\#(revision)}"#)
    }

    /// The bridge command ended: its exit status, then the channel closing.
    func end(status: Int) {
        let sink = state.withLock { state -> SSHPTYByteSink? in
            state.closed = true
            return state.sink
        }
        sink?(.exitStatus(status))
        sink?(.closed)
    }

    /// Bytes from the client: the upgrade request, then masked frames.
    private func receive(_ bytes: Data) {
        var answers: [Data] = []
        var held: [Request] = []
        state.withLock { state in
            guard !state.closed else { return }
            state.inbound.append(bytes)
            while true {
                if !state.upgraded {
                    guard let end = state.inbound.range(of: Data("\r\n\r\n".utf8)) else { return }
                    let head = String(decoding: state.inbound[..<end.lowerBound], as: UTF8.self)
                    state.inbound.removeSubrange(..<end.upperBound)
                    let key = head.split(separator: "\r\n")
                        .first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                        .map { $0.dropFirst("sec-websocket-key:".count).trimmingCharacters(in: .whitespaces) } ?? ""
                    answers.append(Data("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nSec-Websocket-Accept: \(RexWebSocketCodec.accept(for: key))\r\nSec-Websocket-Protocol: rex.control.v1\r\nUpgrade: websocket\r\n\r\n".utf8))
                    state.upgraded = true
                    continue
                }
                let bytes = [UInt8](state.inbound)
                guard bytes.count >= 2 else { return }
                var length = Int(bytes[1] & 0x7F)
                var offset = 2
                if length == 126 {
                    guard bytes.count >= 4 else { return }
                    length = Int(bytes[2]) << 8 | Int(bytes[3])
                    offset = 4
                } else if length == 127 {
                    guard bytes.count >= 10 else { return }
                    length = (2..<10).reduce(0) { $0 << 8 | Int(bytes[$1]) }
                    offset = 10
                }
                guard bytes.count >= offset + 4 + length else { return }
                let mask = bytes[offset..<(offset + 4)].map { $0 }
                let payload = bytes[(offset + 4)..<(offset + 4 + length)].enumerated().map { $0.element ^ mask[$0.offset % 4] }
                state.inbound.removeSubrange(..<(offset + 4 + length))
                if bytes[0] & 0x0F == RexWebSocketCodec.Opcode.ping.rawValue {
                    state.pings += 1
                    answers.append(Data([0x80 | RexWebSocketCodec.Opcode.pong.rawValue, UInt8(payload.count)]) + payload)
                    continue
                }
                guard bytes[0] & 0x0F == RexWebSocketCodec.Opcode.text.rawValue,
                      let object = try? JSONSerialization.jsonObject(with: Data(payload)) as? [String: Any] else { continue }
                switch object["type"] as? String {
                case "hello":
                    let token = object["reconnect_token"] as? String
                    state.helloToken = token
                    let client = welcomeClient?(token).map { #","client":\#($0)"# } ?? ""
                    answers.append(Self.text(#"{"type":"welcome","protocol":"rex.control.v1","limits":{"max_message_bytes":1048576}\#(client),"api_revision":7,"api_server_revision":7}"#))
                case "request":
                    guard let id = object["id"] as? String, let method = object["method"] as? String else { continue }
                    let body = (object["payload"] as? [String: Any]).flatMap {
                        try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys])
                    }
                    let request = Request(id: id, method: method, payload: body.map { String(decoding: $0, as: UTF8.self) } ?? "{}")
                    state.requests.append(request)
                    held.append(request)
                default:
                    break
                }
            }
        }
        // The responder runs outside the lock, and in order.
        for request in held {
            switch responder(request) {
            case .result(let json):
                answers.append(Self.text(#"{"type":"response","id":\#(Self.quoted(request.id)),"seq":0,"payload":\#(json)}"#))
            case .refuse(let code, let message):
                answers.append(Self.text(Self.refusal(request.id, code, message)))
            case .hold:
                break
            }
        }
        deliver(answers)
    }

    private func deliver(_ frames: [Data]) {
        let sink = state.withLock { $0.closed || $0.silent ? nil : $0.sink }
        for frame in frames { sink?(.data(frame)) }
    }

    private static func refusal(_ id: String, _ code: String, _ message: String) -> String {
        #"{"type":"response","id":\#(quoted(id)),"seq":0,"error":{"code":\#(quoted(code)),"message":\#(quoted(message))}}"#
    }

    private static func quoted(_ text: String) -> String {
        guard let data = try? JSONEncoder().encode(text) else { return "\"\"" }
        return String(decoding: data, as: UTF8.self)
    }

    /// An unmasked server text frame.
    private static func text(_ json: String) -> Data {
        let payload = Data(json.utf8)
        var frame = Data([0x80 | RexWebSocketCodec.Opcode.text.rawValue])
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else if payload.count <= 0xFFFF {
            frame.append(126)
            frame.append(contentsOf: [UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        } else {
            frame.append(127)
            frame.append(contentsOf: (0..<8).reversed().map { UInt8((UInt64(payload.count) >> ($0 * 8)) & 0xFF) })
        }
        return frame + payload
    }

    /// The preview's Rex (`RexFakeWorld.preview()`): two sessions, one with a
    /// pane waiting on a permission.
    static func preview() -> RexFakeHost {
        RexFakeWorld.preview().host()
    }
}

/// A full-screen program that selects text itself, as Claude Code 2.1's
/// default view does: the alternate screen, bracketed paste, focus reports,
/// and every mouse report (1000, 1002, 1003, SGR 1006), the modes Claude Code
/// sets. A button-1 drag marks the cells from the press to the finger in
/// reverse video; the release keeps the mark and copies the marked text with
/// OSC 52, as Claude Code's Copy on select does.
final class PreviewSelectingProgram: Sendable {
    struct Line: Sendable {
        let text: String
        let dim: Bool

        init(_ text: String, dim: Bool = false) {
            self.text = text
            self.dim = dim
        }
    }

    /// A screen cell, 1-based as mouse reports count them.
    private struct Cell: Equatable, Comparable {
        let row: Int
        let column: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.row, lhs.column) < (rhs.row, rhs.column)
        }
    }

    private let lines: [Line]
    /// Where the drag pressed and where the finger is now.
    private let mark = Mutex<(anchor: Cell, head: Cell)?>(nil)

    init(lines: [Line]) {
        self.lines = lines
    }

    /// What the program prints when it starts: its modes, then its screen.
    var screen: String {
        "\u{1b}[?1049h\u{1b}[?2004h\u{1b}[?1004h\u{1b}[?1000h\u{1b}[?1002h\u{1b}[?1003h\u{1b}[?1006h\u{1b}[H\u{1b}[2J"
            + draw(nil)
    }

    /// What it prints back for what the terminal wrote: a redraw for each
    /// press or drag, and the copy on a release that marked something.
    func received(_ data: String) -> String? {
        var output = ""
        for report in data.components(separatedBy: "\u{1b}[<").dropFirst() {
            guard let end = report.firstIndex(where: { $0 == "M" || $0 == "m" }) else { continue }
            let fields = report[..<end].split(separator: ";").compactMap { Int($0) }
            guard fields.count == 3 else { continue }
            let cell = Cell(row: fields[2], column: fields[1])
            let released = report[end] == "m"
            switch (fields[0], released) {
            case (0, false):
                mark.withLock { $0 = (cell, cell) }
                output += draw(nil)
            case (32, false):
                guard let marked = mark.withLock({ mark -> (anchor: Cell, head: Cell)? in
                    mark?.head = cell
                    return mark
                }) else { continue }
                output += draw(marked)
            case (0, true):
                guard let marked = mark.withLock({ $0 }), marked.anchor != marked.head else { continue }
                let text = Data(selectedText(marked).utf8).base64EncodedString()
                output += draw(marked) + "\u{1b}]52;c;\(text)\u{07}"
            default:
                continue
            }
        }
        return output.isEmpty ? nil : output
    }

    /// The columns of `row` the mark covers, 1-based and inclusive.
    private func marked(row: Int, in mark: (anchor: Cell, head: Cell)?) -> ClosedRange<Int>? {
        guard let mark else { return nil }
        let start = min(mark.anchor, mark.head)
        let end = max(mark.anchor, mark.head)
        guard (start.row...end.row).contains(row) else { return nil }
        return (row == start.row ? start.column : 1)...(row == end.row ? end.column : Int.max)
    }

    private func draw(_ mark: (anchor: Cell, head: Cell)?) -> String {
        lines.enumerated().map { index, line in
            let row = index + 1
            var drawn = "\u{1b}[\(row);1H\u{1b}[2K" + (line.dim ? "\u{1b}[2m" : "")
            for (offset, character) in line.text.enumerated() {
                let reversed = marked(row: row, in: mark)?.contains(offset + 1) == true
                drawn += reversed ? "\u{1b}[7m\(character)\u{1b}[27m" : String(character)
            }
            return drawn + "\u{1b}[0m"
        }.joined()
    }

    private func selectedText(_ mark: (anchor: Cell, head: Cell)) -> String {
        lines.enumerated().compactMap { index, line -> String? in
            guard let columns = marked(row: index + 1, in: mark) else { return nil }
            let characters = Array(line.text)
            let lower = min(columns.lowerBound - 1, characters.count)
            let upper = min(columns.upperBound == Int.max ? characters.count : columns.upperBound, characters.count)
            guard lower < upper else { return "" }
            return String(characters[lower..<upper]).replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        }.joined(separator: "\n")
    }
}
#endif
