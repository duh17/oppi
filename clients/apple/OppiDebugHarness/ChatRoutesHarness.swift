#if DEBUG
import Observation
import UIKit
import os

// MARK: - Chat routes harness

/// Every router modal and side panel chat owns, on the production `ChatViewController`
/// with fixture services and an in-process stub server
/// (`SCREENSHOT_SCREEN=chat-routes`). The chat is a router screen at the root
/// of a `RouterNavigationController`. The timeline carries a user message with
/// a commit pill and a file pill; the context bar has a changed file and a
/// commit; one review comment is staged; Share is enabled.
/// `CHAT_ROUTES_STATUS=busy` makes the session busy (busy send mode picker);
/// `CHAT_ROUTES_ASK=1` puts a two-question ask in the composer (`single`: one question).
/// The `chatRoutes.raiseAsk` control raises the one-question ask later, over what is already open.
/// `CHAT_ROUTES_QUEUE=long` queues a report taller than the screen.
/// `CHAT_ROUTES_NATIVE_WIDGET_FILE=<path>` publishes a version 1 native widget read from that file
/// (`ChatRoutesNativeWidget`); `CHAT_ROUTES_SURFACE=subagents` publishes the Subagents widget.
/// `CHAT_ROUTES_TICK=1` ticks the session's activity clock, repainting the footer as a busy
/// session's does. `CHAT_ROUTES_INTERNAL_URL_FILE=<path>` serves `proc://` views from that file
/// (`ChatRoutesInternalURL`). `CHAT_ROUTES_REVIEW_COMMENT=none` stages no review comment, leaving
/// the strip to the widgets. `CHAT_ROUTES_WARNINGS=N` gives the session N launch warnings, and
/// `CHAT_ROUTES_WARNINGS=launch` one long MCP-drop warning as the server writes it; both show on
/// the notice chip above the composer, the text only in the drawer a tap opens.
/// `SCREENSHOT_COLOR_SCHEME=light` shows the chat in the light theme.
/// `CHAT_ROUTES_SESSION_TITLE=<title>` names the chat (a long-title check).
/// `CHAT_ROUTES_COST=0.17` gives the session that cost, shown in Session Info,
/// and `CHAT_ROUTES_DURABLE=1` puts it on the durable engine.
/// `CHAT_ROUTES_AGENT=1` launches the fixture session with a saved Agent, so the
/// title's and the empty hero's icon is that Agent's, and the stub answers `/agents`
/// with its name and description; `CHAT_ROUTES_EMPTY=1` leaves the timeline empty, so
/// the chat shows its own empty state. `chatRoutes.firstMessage` lands the first user
/// message in an empty timeline, as a send does; `CHAT_ROUTES_FIRST_MESSAGE=<seconds>`
/// lands it that many seconds after the screen appears, for a recording.
/// `CHAT_ROUTES_LONG_FILE=1` serves a long file with wide lines, and a diff with one;
/// `CHAT_ROUTES_LONG_FILE=<n>` serves n lines of wrapping code.
/// `CHAT_ROUTES_PANE_RESIZE=1` adds the live divider resize readout
/// (`PaneResizeReadout`).
/// `CHAT_ROUTES_TRACE_FILE=<path>` appends the trace events in that file (a JSON array, the
/// `trace` of `oppi session trace --json`) after the fixture rows, so the chat shows a real session.
/// `CHAT_ROUTES_THEME_FILE=<path>` imports that theme JSON and shows the chat in it.
/// `CHAT_ROUTES_CHAT_STYLE=chat|full` picks the Settings → Chat → Style the chat draws in.
/// `CHAT_ROUTES_QUEUE=followup` queues one follow-up; the `chatRoutes.queueFollowUp` control queues
/// one later, as a busy-time send does (the chat never connects, so the composer cannot send).
/// `CHAT_ROUTES_LIVE_WORK=1` ends the timeline on a running tool call (with `CHAT_ROUTES_STATUS=busy`,
/// a turn in progress); the `chatRoutes.endTurn` control ends the turn.
/// `CHAT_ROUTES_WIDE_IMAGE=1` ends the timeline on a reply that embeds a 1600 x 900 picture the
/// stub serves late, so a wide image arrives while the chat follows the stream. The
/// `chatRoutes.narrowWindow` control makes the window compact, as Split View does.
/// `CHAT_ROUTES_PAGES=<n>` ends the timeline on n replies that embed running pages (`ChatRoutesPages`).
/// `CHAT_ROUTES_CHART=1` adds a reply drawing a Mermaid xychart with a legend.
/// `chatRoutes.createdSessions` counts the new sessions the stub received.
/// `CHAT_ROUTES_CHAT_VIEW=jobs-finished`: serves a durable chat view (`Jobs · 20 finished`)
/// over an in-process `PluginScreenStream`; `chatRoutes.refreshCount` counts its `"refresh"` acts.
/// Leading controls open the timeline's commit and file viewers through the
/// production presenter (a test tap on a timeline pill did not reach the pill
/// control).
///
/// `topBar` goes in the argument domain before the chat is built, so the
/// simulator's saved layout is untouched and a test's bar does not depend on
/// what an earlier run left behind: `chat-routes` pins Files, Git, Outline, and
/// Context (its screens are about the panels the bar opens), and the
/// `chat-top-bar-*` screens pin the bar under test.
final class ChatRoutesPreviewController: PreviewRootController {
    private let root: AppRootEnvironment
    private let connection: ServerConnection
    private let navigation: SceneNavigation
    /// The chat's own timeline, which the harness keeps seeded (`keepTimelineSeeded`).
    private let reducer: TimelineReducer
    /// The chat's scroll owner, for `chatRoutes.queueFollowUp`.
    private let scrollController: ChatScrollController
    private let landingProbe = ChatRoutesPreviewController.probeLabel("chatRoutes.landing")
    private let createdSessionsProbe = ChatRoutesPreviewController.probeLabel("chatRoutes.createdSessions")
    private let refreshCountProbe = ChatRoutesPreviewController.probeLabel("chatRoutes.refreshCount")
    private var loops: [Task<Void, Never>] = []
    /// The reader last pushed for app navigation, so each new one pushes once.
    private var pushedReader: ChatReaderNavTarget?
    private let paneResizeReadout = ProcessInfo.processInfo.environment["CHAT_ROUTES_PANE_RESIZE"] == "1"
        ? PaneResizeReadout() : nil

    init(root: AppRootEnvironment, topBar: ChatTopBarLayout) {
        let environment = ProcessInfo.processInfo.environment
        if environment["SCREENSHOT_COLOR_SCHEME"] == "light" {
            root.themeStore.mode = .manual
            root.themeStore.manualThemeID = .light
        }
        if let path = environment["CHAT_ROUTES_THEME_FILE"],
           let data = FileManager.default.contents(atPath: path),
           let theme = try? JSONDecoder().decode(RemoteTheme.self, from: data) {
            CustomThemeStore.save(theme)
            root.themeStore.mode = .manual
            root.themeStore.manualThemeID = .custom(theme.name)
        }
        var defaults: [String: Any] = [
            AppPreferences.ChatTopBar.orderKey: topBar.storedOrder,
            AppPreferences.ChatTopBar.shownKey: topBar.storedShown,
        ]
        if let style = environment["CHAT_ROUTES_CHAT_STYLE"] {
            defaults[AppPreferences.ChatDisplay.styleKey] = style
        }
        ScreenshotVolatileDefaults.apply(defaults)
        let connection = ChatRoutesFixture.connection
        let navigation = SceneNavigation()
        let chat = ChatViewController(
            sessionId: ChatRoutesFixture.sessionId,
            connection: connection,
            navigation: navigation,
            workspaceIdHint: ChatRoutesFixture.workspace.id
        )
        self.root = root
        self.connection = connection
        self.navigation = navigation
        reducer = chat.reducer
        scrollController = chat.scrollController
        super.init(
            root: root,
            themeStore: root.themeStore,
            content: PreviewHost.screenStack(root: root) { chat }
        )
        keepTimelineSeeded()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        for loop in loops { loop.cancel() }
    }

    /// The fixture rows, and again on the next turn after anything drops them:
    /// the chat's connect resets its reducer, and the connect never reaches a
    /// server to load the rows back. Outline is on the bar only while the
    /// timeline has rows, so a timeline that sat empty for a while (a 200 ms poll
    /// did this) inserts Outline before the ring and moves Files and Git one slot
    /// left under a test's tap: a Git tap opened the outline.
    private func keepTimelineSeeded() {
        ChatRoutesFixture.seedTimelineIfNeeded(into: reducer)
        ChatRoutesFixture.seedFirstMessageIfNeeded(into: reducer)
        withObservationTracking {
            _ = reducer.items
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.keepTimelineSeeded() }
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let controls = UIStackView(arrangedSubviews: [
            control("chatRoutes.openCommitViewer") {
                ChatRoutesFixture.openFromTimeline(.commitDetail(sha: ChatRoutesFixture.commitSha))
            },
            control("chatRoutes.narrowWindow") { [weak self] in
                self?.view.window?.traitOverrides.horizontalSizeClass = .compact
            },
            control("chatRoutes.raiseAsk") {
                let connection = ChatRoutesFixture.connection
                connection.askRequestStore.switchServer(to: ChatRoutesFixture.serverId)
                _ = connection.askRequestStore.set(ChatRoutesFixture.singleQuestionAsk, for: ChatRoutesFixture.sessionId)
            },
            control("chatRoutes.openFileViewer") {
                ChatRoutesFixture.openFromTimeline(
                    .workspaceFile(UserMessagePathPill(kind: .repoFile, path: ChatRoutesFixture.changedPath))
                )
            },
            // A PDF pill, with the chat's review-comment scope as a tapped pill has it.
            control("chatRoutes.openPDF") {
                ChatRoutesFixture.openFromTimeline(
                    .workspaceFile(UserMessagePathPill(kind: .repoFile, path: ChatRoutesPDF.path)),
                    reviewCommentSelectionScope: ReviewCommentSelectionActiveRouter
                        .router(for: ChatRoutesFixture.sessionId).map { .activeSession($0) }
                )
            },
            // What a busy-time send does to the chat (`ChatActionHandler.sendPrompt`): the chat
            // scrolls to its bottom, and the queue pill lands while that scroll is still moving.
            control("chatRoutes.queueFollowUp") { [scrollController] in
                scrollController.requestScrollToBottom()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    ChatRoutesFixture.queue(
                        "When the table work lands, rerun the iPad captures.",
                        as: .followUp,
                        on: ChatRoutesFixture.connection
                    )
                }
            },
            // The first message of an empty chat: the row a send echoes lands, and
            // the greeting's circle flies into the title's.
            control("chatRoutes.firstMessage") { [reducer] in
                ChatRoutesFixture.landFirstMessage(into: reducer)
            },
            control("chatRoutes.endTurn") {
                let connection = ChatRoutesFixture.connection
                _ = connection.sessionStore.upsert(
                    ChatRoutesFixture.session(id: ChatRoutesFixture.sessionId, status: .ready)
                )
            },
        ])
        controls.axis = .vertical
        controls.spacing = 2
        paneResizeReadout?.install(in: view)
        for subview in [controls, landingProbe, createdSessionsProbe, refreshCountProbe] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        let safeArea = view.safeAreaLayoutGuide
        // Below the middle of the leading edge, clear of the bar and the composer.
        let belowMiddle = controls.topAnchor.constraint(equalTo: safeArea.centerYAnchor, constant: 107)
        belowMiddle.priority = .defaultHigh
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor),
            belowMiddle,
            // A docked software keyboard covers that spot on an iPad (a tap on the control missed at
            // hit point -1,-1), so the stack rides up to stay above the keyboard and the composer
            // that sits on it. With no keyboard the guide is the safe area's bottom and this holds.
            controls.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -Self.composerClearance),
            landingProbe.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor),
            landingProbe.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor),
            createdSessionsProbe.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor),
            createdSessionsProbe.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor),
            refreshCountProbe.centerXAnchor.constraint(equalTo: safeArea.centerXAnchor),
            refreshCountProbe.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor),
        ])
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        guard loops.isEmpty else { return }
        navigation.app.launchPhase = .ready
        navigation.app.showOnboarding = false
        loops = [
            Task { @MainActor [weak self] in
                // Holds the controller only for the write: a reference across the
                // sleep would keep a reset's previous root alive.
                while !Task.isCancelled {
                    guard let probe = self?.landingProbe else { return }
                    self?.setProbe(probe, ChatRoutesFixture.landingProbe())
                    try? await Task.sleep(for: .milliseconds(100))
                }
            },
            // The connect loop has no server to stream from, and it resets the
            // chat's state; keep Share and the queued report loaded.
            Task { @MainActor [connection] in
                while !Task.isCancelled {
                    ChatRoutesFixture.enableShare(on: connection)
                    ChatRoutesFixture.seedQueueIfNeeded(on: connection)
                    ChatRoutesFixture.seedSurfaceIfNeeded(on: connection)
                    try? await Task.sleep(for: .milliseconds(200))
                }
            },
            // A recording of the first message's arrival (`CHAT_ROUTES_FIRST_MESSAGE`).
            Task { @MainActor [weak self] in
                guard let seconds = ChatRoutesFixture.firstMessageDelay else { return }
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled, let reducer = self?.reducer else { return }
                ChatRoutesFixture.landFirstMessage(into: reducer)
            },
            // A busy session's store updates all the time, and each one repaints the footer
            // and the drawer in it (`CHAT_ROUTES_TICK=1`).
            Task { @MainActor [connection] in
                var tick = 0
                while !Task.isCancelled, ChatRoutesFixture.ticksSession {
                    tick += 1
                    _ = connection.sessionStore.upsert(
                        ChatRoutesFixture.session(id: ChatRoutesFixture.sessionId, status: .ready, activityTick: tick)
                    )
                    try? await Task.sleep(for: .milliseconds(50))
                }
            },
        ]
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        for loop in loops { loop.cancel() }
        loops = []
    }

    /// Observation re-runs this when the stub records a session or the chat
    /// asks app navigation for a reader.
    override func updateProperties() {
        super.updateProperties()
        setProbe(createdSessionsProbe, "\(ChatRoutesStubRecord.shared.createdSessions)")
        setProbe(refreshCountProbe, "\(ChatRoutesStubRecord.shared.refreshCount)")
        let target = openedChatReader
        guard target != pushedReader else { return }
        pushedReader = target
        // The chat opens its reader through app navigation; the shell that
        // pushes it is not here, so the harness does, after this update pass.
        guard let target else { return }
        let root = root
        DispatchQueue.main.async {
            ChatRoutesFixture.push(ChatReaderViewController(target: target, root: root))
        }
    }

    /// The reader the chat last asked app navigation to open.
    private var openedChatReader: ChatReaderNavTarget? {
        guard case .chatReader(let target)? = navigation.workspaceStackRouteElements.last else { return nil }
        return target
    }

    /// Room kept between the controls and the keyboard for the composer, which grows with its text.
    private static let composerClearance: CGFloat = 140

    /// A 12-point control a test taps by identifier.
    private func control(_ identifier: String, action: @escaping @MainActor () -> Void) -> UIButton {
        let button = UIButton(type: .custom)
        button.backgroundColor = UIColor.black.withAlphaComponent(0.01)
        button.accessibilityIdentifier = identifier
        button.accessibilityLabel = identifier
        button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 12),
            button.heightAnchor.constraint(equalToConstant: 12),
        ])
        return button
    }

    /// A near-invisible text a test reads by identifier; it takes no touches.
    private static func probeLabel(_ identifier: String) -> UILabel {
        let label = UILabel()
        label.font = .systemFont(ofSize: 8)
        label.alpha = 0.02
        label.isUserInteractionEnabled = false
        label.isAccessibilityElement = true
        label.accessibilityIdentifier = identifier
        return label
    }

    private func setProbe(_ label: UILabel?, _ value: String) {
        guard let label, label.text != value else { return }
        label.text = value
        label.accessibilityValue = value
    }
}

/// What the stub server received, so a test sees a save land.
@MainActor @Observable
private final class ChatRoutesStubRecord {
    static let shared = ChatRoutesStubRecord()
    var createdSessions = 0
    var refreshCount = 0
}

enum ChatRoutesFixture {
    static let serverId = "chat-routes-server"
    static let sessionId = "chat-routes-session"
    static let commitSha = "abc1234"
    static let changedPath = "Sources/App.swift"
    /// The wide picture a reply embeds (`CHAT_ROUTES_WIDE_IMAGE=1`), served by
    /// `/files/current` so a real Markdown image arrives in the timeline.
    static let wideImageName = "wide-panorama.png"
    static let wideImageData: Data = {
        let size = CGSize(width: 1_600, height: 900)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(red: 0.07, green: 0.30, blue: 0.34, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            for step in 1...4 {
                UIColor(red: 0.10, green: 0.42 + CGFloat(step) * 0.08, blue: 0.46, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: CGFloat(step) * 180, width: size.width, height: 90))
            }
            ("1600 x 900 panorama" as NSString).draw(
                at: CGPoint(x: 72, y: 72),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 64, weight: .semibold),
                    .foregroundColor: UIColor.white,
                ]
            )
        }.pngData() ?? Data()
    }()

    /// A PDF in the home folder, which `/files/current` serves as a few pages
    /// of prose, so a pane shows a real document.
    static let pdfName = "field-guide.pdf"
    static let pdfData: Data = {
        let page = CGRect(x: 0, y: 0, width: 612, height: 792)
        let paragraph = "Panes split a window into a chat and what it works on: a file, a terminal, a page. "
            + "Drag the divider to give one more room, double-tap it to share the window evenly, "
            + "and drag it past a pane to fold that pane into a strip you tap to bring back."
        return UIGraphicsPDFRenderer(bounds: page).pdfData { context in
            for number in 1...3 {
                context.beginPage()
                ("Field guide, part \(number)" as NSString).draw(
                    at: CGPoint(x: 72, y: 72),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 26, weight: .semibold)]
                )
                let body = Array(repeating: paragraph, count: 6).joined(separator: "\n\n") as NSString
                body.draw(
                    in: CGRect(x: 72, y: 124, width: page.width - 144, height: page.height - 196),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 13)]
                )
            }
        }
    }()

    /// What `/files/current` serves. `CHAT_ROUTES_LONG_FILE=1`: 60 lines, some
    /// far wider than a 369 pt pane, to see how a document wraps beside the chat.
    static let fileText: String = {
        if let lines = environment["CHAT_ROUTES_LONG_FILE"].flatMap(Int.init), lines > 1 {
            // Lines of varied length, many wider than a pane, so the reader wraps.
            return (1...lines).map { line in
                "let route\(line) = Route(name: \"route-\(line)\", path: \"/workspaces/\(line)/files\")"
                    + String(repeating: " .with(\"segment\")", count: line % 7)
            }.joined(separator: "\n") + "\n"
        }
        guard environment["CHAT_ROUTES_LONG_FILE"] == "1" else { return "let route = \"chat\"\n" }
        let wide = "let routeTable = [\"chat\": ChatRoute.chat, \"files\": ChatRoute.files, \"git\": ChatRoute.git, \"outline\": ChatRoute.outline]"
        return (1...60).map { $0 % 5 == 0 ? "    \(wide) // \($0)" : "func route\($0)() -> Int { \($0) }" }
            .joined(separator: "\n") + "\n"
    }()
    /// A Git change from outside the session.
    static let otherChangePath = "README.md"
    /// A file the session wrote outside Git's changes: the Git panel's This
    /// session opens the session's copy instead of a diff.
    static let touchedPath = "Notes/plan.md"
    /// A file the server no longer has: reading it answers 404 (`pane-restore`).
    static let removedFileName = "Removed.swift"
    static let skillName = "route-skill"
    static let seedMarkerId = "chat-routes-user"

    static let workspace = Workspace(
        id: "chat-routes-ws",
        name: "routes-workspace",
        description: nil,
        icon: .symbol("square.grid.2x2"),
        systemPrompt: nil,
        hostMount: "/tmp/oppi-chat-routes",
        tools: nil,
        gitStatusEnabled: true,
        runtime: .host,
        sandboxConfig: nil,
        createdAt: Date(timeIntervalSince1970: 1_770_000_000),
        updatedAt: Date(timeIntervalSince1970: 1_770_000_000)
    )

    private static var environment: [String: String] { ProcessInfo.processInfo.environment }

    /// Built once per launch, before the chat mounts, and again after an
    /// in-process reset (`resetForTesting`).
    @MainActor static var connection: ServerConnection {
        if let built { return built }
        resetLocalState()
        let connection = makeConnection()
        built = connection
        return connection
    }

    @MainActor private static var built: ServerConnection?

    /// Back to a fresh process's fixture (`HarnessLaunchReset`): the next chat
    /// gets a new connection and local state, and the probes start empty.
    @MainActor static func resetForTesting() {
        built = nil
        stubQueue = .empty
        lastArrival = ""
        ChatRoutesStubRecord.shared.createdSessions = 0
        ChatRoutesStubRecord.shared.refreshCount = 0
        ChatRoutesChatView.resetForTesting()
        landedFirstMessage = false
    }

    @MainActor private static func makeConnection() -> ServerConnection {
        let connection = ServerConnection()
        connection.setPreviewServerId(serverId)
        connection.setAPIClientForTesting(api)
        if ChatRoutesInternalURL.isEnabled { connection.setInternalURLViewSchemesForTesting(["proc"]) }
        // Context's usage and loaded skills come over the session socket,
        // which the harness never opens: answer `get_session_stats`, and fail
        // every other send the way an unopened socket does.
        connection._sendMessageForTesting = { [weak connection] message in
            if case .getPromptSection(let key, let requestId?) = message {
                Task { @MainActor in
                    _ = connection?.commands.resolveCommandResult(
                        command: "get_prompt_section",
                        requestId: requestId,
                        success: true,
                        data: ["key": .string(key), "text": .string("<\(key)>\nThe text of \(key), as the model got it.\n</\(key)>")],
                        error: nil
                    )
                }
                return
            }
            guard case .getSessionStats(let requestId?) = message else {
                throw WebSocketError.notConnected
            }
            Task { @MainActor in
                _ = connection?.commands.resolveCommandResult(
                    command: "get_session_stats",
                    requestId: requestId,
                    success: true,
                    data: sessionStats,
                    error: nil
                )
            }
        }
        if environment["CHAT_ROUTES_CHAT_VIEW"] == "jobs-finished" {
            ChatRoutesChatView.install(on: connection, sessionId: sessionId)
        }
        connection.workspaceStore.workspacesByServer[serverId] = [workspace]
        connection.sessionStore.switchServer(to: serverId)
        connection.sessionStore.upsert(session(
            id: sessionId,
            status: environment["CHAT_ROUTES_STATUS"] == "busy" ? .busy : .ready
        ))
        enableShare(on: connection)
        connection.chatState.cachedModels = models
        if let mode = environment["CHAT_ROUTES_ASK"], mode == "1" || mode == "single" {
            connection.askRequestStore.switchServer(to: serverId)
            _ = connection.askRequestStore.set(mode == "single" ? singleQuestionAsk : ask, for: sessionId)
        }
        return connection
    }

    /// `CHAT_ROUTES_QUEUE=long`: a subagent-style report queued as steering,
    /// far taller than the screen, so the drawer has to keep its own controls
    /// reachable. Reseeded like Share, since the connect loop clears the queue.
    @MainActor static func seedQueueIfNeeded(on connection: ServerConnection) {
        if environment["CHAT_ROUTES_QUEUE"] == "followup", stubQueue.followUp.isEmpty {
            queue("When the table work lands, rerun the iPad captures.", as: .followUp, on: connection)
        }
        if !stubQueue.steering.isEmpty || !stubQueue.followUp.isEmpty {
            if connection.messageQueueStore.queue(for: sessionId) != stubQueue {
                connection.messageQueueStore.apply(stubQueue, for: sessionId)
            }
            return
        }
        guard environment["CHAT_ROUTES_QUEUE"] == "long",
              connection.messageQueueStore.queue(for: sessionId).steering.isEmpty else { return }
        let rows = (1...40).map { "| `routes/step-\($0).ts:\($0 * 10)` | Route step \($0) | Keep |" }
        let report = (["## Route review", "", "| Path | Finding | Action |", "|---|---|---|"] + rows
            + ["", "**Edits and writes:** I edited and wrote nothing."]).joined(separator: "\n")
        connection.messageQueueStore.apply(
            MessageQueueState(
                version: 1,
                steering: [MessageQueueItem(id: "routes-queued-report", message: report, createdAt: 0)],
                followUp: []
            ),
            for: sessionId
        )
    }

    /// What the stub server's queue holds (`CHAT_ROUTES_QUEUE=followup`, `chatRoutes.queueFollowUp`);
    /// the reseed loop keeps the chat's queue on it.
    @MainActor private static var stubQueue = MessageQueueState.empty

    /// Adds a message to the stub server's queue and reports the queue, as the server does once
    /// it holds a busy-time send.
    @MainActor static func queue(_ text: String, as behavior: StreamingBehavior, on connection: ServerConnection) {
        let item = MessageQueueItem(id: "routes-queued-\(stubQueue.version + 1)", message: text, createdAt: 0)
        stubQueue.version += 1
        switch behavior {
        case .steer: stubQueue.steering.append(item)
        case .followUp: stubQueue.followUp.append(item)
        }
        connection.messageQueueStore.apply(stubQueue, for: sessionId)
    }

    /// The widget `CHAT_ROUTES_NATIVE_WIDGET_FILE` or `CHAT_ROUTES_SURFACE` names, above the
    /// composer. Reseeded like Share, since the connect loop clears surfaces.
    @MainActor static func seedSurfaceIfNeeded(on connection: ServerConnection) {
        let widget: [ExtensionUINotification]? = if let path = environment["CHAT_ROUTES_NATIVE_WIDGET_FILE"] {
            ChatRoutesNativeWidget.notifications(path: path)
        } else if environment["CHAT_ROUTES_SURFACE"] == "subagents" {
            ChatRoutesNativeWidget.notifications(data: ChatRoutesNativeWidget.subagentsJSON())
        } else if environment["CHAT_ROUTES_SURFACE"] == "subagents-many" {
            ChatRoutesNativeWidget.notifications(data: ChatRoutesNativeWidget.subagentsJSON(extraWorking: 6))
        } else {
            nil
        }
        guard let widget, connection.extensionSurfaces.surface(for: sessionId).state.nativeSurfaces.isEmpty else {
            return
        }
        for notification in widget {
            connection.extensionSurfaces.apply(notification, sessionId: sessionId)
        }
    }

    /// Whether the session's activity clock ticks, repainting the footer (`CHAT_ROUTES_TICK=1`).
    static var ticksSession: Bool { environment["CHAT_ROUTES_TICK"] == "1" }

    @MainActor static func enableShare(on connection: ServerConnection) {
        guard connection.chatState.slashCommands.isEmpty else { return }
        connection.chatState.slashCommands = [
            SlashCommand(name: "share", description: "Share session", source: .builtin),
        ]
    }

    /// One staged review comment, the recommended share policy, and the Files
    /// panel on Changed on every launch.
    @MainActor private static func resetLocalState() {
        AppPreferences.Share.setRedactionPolicy(.recommended)
        let store = ReviewCommentStore()
        store.load(workspaceId: workspace.id, sessionId: sessionId)
        for comment in store.comments {
            store.delete(commentId: comment.id)
        }
        guard environment["CHAT_ROUTES_REVIEW_COMMENT"] != "none" else { return }
        _ = try? store.create(
            workspaceId: workspace.id,
            sessionId: sessionId,
            body: "Route comment",
            reference: ReviewCommentReference(
                source: .timelineText,
                label: "Timeline",
                path: nil,
                side: nil,
                startLine: nil,
                endLine: nil,
                selectedText: "Routes",
                languageHint: nil,
                toolCallId: nil,
                timelineItemId: seedMarkerId,
                url: nil
            )
        )
    }

    static func session(id: String, status: SessionStatus, activityTick: Int = 0) -> Session {
        var session = Session(
            id: id,
            workspaceId: workspace.id,
            workspaceName: workspace.name,
            name: id == sessionId
                ? ProcessInfo.processInfo.environment["CHAT_ROUTES_SESSION_TITLE"] ?? "Routes"
                : "New routes session",
            status: status,
            createdAt: Date(timeIntervalSince1970: 1_770_000_010),
            lastActivity: Date(timeIntervalSince1970: 1_770_000_020 + TimeInterval(activityTick)),
            model: "anthropic/claude-routes",
            messageCount: 1,
            tokens: TokenUsage(input: 0, output: 0, cacheRead: nil, cacheWrite: nil),
            cost: ProcessInfo.processInfo.environment["CHAT_ROUTES_COST"].flatMap(Double.init) ?? 0,
            changeStats: SessionChangeStats(
                mutatingToolCalls: 1,
                filesChanged: 2 + manyChangePaths.count,
                changedFiles: [changedPath, touchedPath] + manyChangePaths,
                changedFilesOverflow: nil
            ),
            contextTokens: 40_000,
            contextWindow: 128_000,
            firstMessage: nil,
            lastMessage: nil,
            thinkingLevel: "medium",
            warnings: id == sessionId ? warnings : nil
        )
        if environment["CHAT_ROUTES_DURABLE"] == "1" {
            session.engine = .durable
        }
        // `CHAT_ROUTES_AGENT=1`: a session launched with a saved Agent, so the
        // chat's title and empty hero draw its icon and play its moment.
        if environment["CHAT_ROUTES_AGENT"] == "1" {
            session.launch = SessionLaunchMetadata(
                agentId: agentID,
                agentIcon: .symbol("sparkles", effect: .bounce)
            )
        }
        return session
    }

    /// `CHAT_ROUTES_WARNINGS=N`: N session launch warnings, on the notice chip above the
    /// composer. `CHAT_ROUTES_WARNINGS=launch`: the one long warning a classic Agent launch
    /// writes when the server drops every MCP tool its allowlist named.
    private static var warnings: [String]? {
        switch environment["CHAT_ROUTES_WARNINGS"] {
        case "launch":
            return [
                "Configured Agent tools are unavailable and was dropped from this session: "
                    + ["mcp__gmail__account", "mcp__gmail__search", "mcp__gmail__read", "mcp__gmail__thread",
                       "mcp__gmail__labels", "mcp__gmail__save_attachments", "mcp__gmail__modify",
                       "mcp__gmail__archive", "mcp__gmail__trash", "mcp__gmail__spam", "mcp__gmail__draft",
                       "mcp__gmail__send", "mcp__crate__queryDailyHealthData", "mcp__crate__querySleepOverview",
                       "mcp__crate__queryRecoveryStatus", "mcp__crate__queryTrainingLoadAssessment",
                       "mcp__crate__getBarrelDetail", "mcp__crate__createScheduledWorkout"].joined(separator: ", ")
                    + ". The session continues with the remaining allowed tools. Edit the Agent's Allowed "
                    + "Tools or selected Extensions to stop this warning.",
            ]
        case let raw? where (Int(raw) ?? 0) > 0:
            let count = Int(raw) ?? 0
            return (1...count).map {
                "Routes warning \($0): the fixture session launched without this one configured tool."
            }
        default:
            return nil
        }
    }

    static let sessionStats: JSONValue = [
        "tokens": ["input": 800, "output": 200, "cacheRead": 0, "cacheWrite": 0, "total": 1_000],
        "cost": 0.01,
        "contextComposition": [
            // The prompt `promptSections` joins: the rows' sizes and the blank lines between them,
            // estimated in tokens as the server does, with its AGENTS files and Skills list.
            "piSystemPromptChars": 49_456,
            "piSystemPromptTokens": 12_364,
            "agentsTokens": 2_229,
            "agentsFiles": [["path": "/tmp/oppi-chat-routes/AGENTS.md", "chars": 8_913, "tokens": 2_229]],
            "skillsListingTokens": 2_997,
            "compactionReserveTokens": 16_384,
            "tools": [
                ["name": "read", "tokens": 160, "inContext": true, "source": ["kind": "builtin", "name": ""]],
                ["name": "codemode", "tokens": 150, "inContext": true, "source": ["kind": "extension", "name": "codemode"]],
                ["name": "weather", "tokens": 120, "inContext": true, "source": ["kind": "extension", "name": "weather", "path": .string(extensionPath)]],
                ["name": "forecast", "tokens": 300, "inContext": false, "source": ["kind": "extension", "name": "weather", "path": .string(extensionPath)]],
                ["name": "mcp__docs__search", "tokens": 400, "inContext": false, "source": ["kind": "mcp", "name": "docs"]],
                ["name": "mcp__docs__fetch", "tokens": 250, "inContext": false, "source": ["kind": "mcp", "name": "docs"]],
            ],
            "promptSections": promptSections,
        ],
        "loadedResources": [
            "skills": [["name": .string(skillName), "description": "Routes through the panel", "path": "/tmp/oppi-chat-routes/.pi/skills/route-skill"]],
            // A durable session lists the extensions its prompt sections name (no file path),
            // beside a classic extension file.
            "extensions": .array([["name": "weather", "path": .string(extensionPath)]] + [
                "ask", "background-jobs", "codemode", "notebook", "oppi.file-tools", "oppi.notify",
                "oppi.sessions", "project-context", "webtools",
            ].map { JSONValue.object(["name": .string($0), "path": .string("")]) }),
        ],
    ]

    /// A durable host session's prompt as the server replays it, sized from a real
    /// session: built-in and owner plugins, Oppi's appends split into their texts,
    /// AGENTS files, Skills, codemode, and the Anthropic overlay Oppi cannot measure.
    static let promptSections: JSONValue = [
        promptSection("internal-urls", 258, "plugin", "oppi.file-tools"),
        promptSection("ask-guidelines", 542, "plugin", "ask"),
        promptSection("background-jobs", 741, "plugin", "background-jobs"),
        promptSection("sessions", 1_851, "plugin", "oppi.sessions"),
        promptSection("oppi_append/docs-hint", 816, "oppi", "Oppi Docs Hint"),
        promptSection("oppi_append/cli-hint", 636, "oppi", "Oppi CLI Hint"),
        promptSection("oppi_append/workspace", 412, "workspace", ""),
        promptSection("oppi_append/output-guide", 1_892, "oppi", "Mobile Output Guide"),
        promptSection("project_context", 8_913, "agents", ""),
        promptSection("skills", 11_986, "skills", ""),
        promptSection("notify-guidelines", 775, "plugin", "oppi.notify"),
        promptSection("codemode", 5_430, "pi", "codemode"),
        promptSection("webtools-guidelines", 1_959, "plugin", "webtools"),
        promptSection("notebook", 10_753, "plugin", "notebook"),
        promptSection("instructions", 2_464, "pi", ""),
        ["key": "provider-overlay", "source": ["kind": "provider", "name": "anthropic"]],
    ]

    private static func promptSection(_ key: String, _ chars: Int, _ kind: String, _ name: String) -> JSONValue {
        ["key": .string(key), "chars": .number(Double(chars)), "source": ["kind": .string(kind), "name": .string(name)]]
    }

    static let extensionPath = "/tmp/oppi-chat-routes/.pi/extensions/weather.ts"

    static let models = [
        ModelInfo(id: "claude-routes", name: "Claude Routes", provider: "anthropic", contextWindow: 200_000),
        ModelInfo(id: "claude-sonnet-routes", name: "Claude Sonnet Routes", provider: "anthropic", contextWindow: 200_000),
        ModelInfo(id: "gpt-routes", name: "GPT Routes", provider: "openai", contextWindow: 200_000),
    ]

    /// `CHAT_ROUTES_ASK=single`: one question, so a typed answer sent from the composer submits
    /// the whole ask.
    static let singleQuestionAsk = AskRequest(
        id: "chat-routes-ask",
        sessionId: sessionId,
        questions: [ask.questions[0]],
        allowCustom: true,
        timeout: nil,
        workspaceId: workspace.id
    )

    static let ask = AskRequest(
        id: "chat-routes-ask",
        sessionId: sessionId,
        questions: [
            AskQuestion(
                id: "first",
                question: "Which route first?",
                options: [AskOption(value: "sheet", label: "Sheet"), AskOption(value: "popover", label: "Popover")],
                multiSelect: false
            ),
            AskQuestion(
                id: "second",
                question: "Which route next?",
                options: [AskOption(value: "push", label: "Push"), AskOption(value: "column", label: "Column")],
                multiSelect: false
            ),
        ],
        allowCustom: true,
        timeout: nil,
        workspaceId: workspace.id
    )

    /// `CHAT_ROUTES_MANY_CHANGES=1`: 120 more files the session changed, so
    /// the Git button's badge reads 99+ (`chat-top-bar-reordered`).
    static let manyChangePaths: [String] = environment["CHAT_ROUTES_MANY_CHANGES"] == "1"
        ? (1...120).map { "Sources/Generated/Route\($0).swift" }
        : []

    static let gitStatus = GitStatus(
        isGitRepo: true,
        branch: "main",
        headSha: commitSha,
        ahead: 0,
        behind: 0,
        dirtyCount: 2 + manyChangePaths.count,
        untrackedCount: 0,
        stagedCount: 0,
        // README.md is a change the session did not make: the Git panel's
        // This session lists App.swift alone, All changes both.
        files: [
            GitFileStatus(status: " M", path: changedPath, addedLines: 2, removedLines: 1),
            GitFileStatus(status: " M", path: otherChangePath, addedLines: 4, removedLines: 0),
        ] + manyChangePaths.map { GitFileStatus(status: " M", path: $0, addedLines: 1, removedLines: 0) },
        totalFiles: 2 + manyChangePaths.count,
        addedLines: 6 + manyChangePaths.count,
        removedLines: 1,
        stashCount: 0,
        lastCommitMessage: "Route commit",
        lastCommitDate: nil,
        recentCommits: [GitCommitSummary(sha: commitSha, message: "Route commit", date: "2026-10-15T18:00:00Z")]
    )

    /// A user message with a commit pill and a file pill, then filler turns so
    /// the outline has entries, into the chat's own reducer.
    @MainActor static func seedTimelineIfNeeded(into reducer: TimelineReducer) {
        // `CHAT_ROUTES_EMPTY=1`: no rows, so the chat shows its empty state.
        guard environment["CHAT_ROUTES_EMPTY"] != "1" else { return }
        guard !reducer.items.contains(where: { $0.id == seedMarkerId }) else { return }
        let userText = UserMessageAttachmentPresentation.makeDisplayText(
            text: "Review the routes",
            pendingAttachments: [],
            pendingRepoPointers: [
                PendingFileReference(path: commitSha, isDirectory: false, kind: .gitCommit, commitMessage: "Route commit"),
                PendingFileReference(path: changedPath, isDirectory: false),
            ]
        )
        var events = [traceEvent(id: seedMarkerId, type: .user, text: userText)]
        for turn in 1...4 {
            events.append(traceEvent(id: "chat-routes-assistant-\(turn)", type: .assistant, text: "ROUTES_FILL_\(turn) reply."))
        }
        // Two file links and a folder link, for the link menu's panes and
        // where a tapped link opens (`PaneLinkMenuUITests`).
        events.append(traceEvent(
            id: "chat-routes-assistant-links", type: .assistant,
            text: "The routes are in [[Route.md]], the first entry in [[Alpha.txt]].\n\nViews: [Sources](Sources/)."
        ))
        if let turns = environment["CHAT_ROUTES_LONG_TURNS"].flatMap(Int.init) {
            events += longSessionEvents(turns: turns)
        }
        if let path = environment["CHAT_ROUTES_TRACE_FILE"],
           let data = FileManager.default.contents(atPath: path),
           let trace = try? JSONDecoder().decode([TraceEvent].self, from: data) {
            events += trace
        }
        events += ChatRoutesPages.events { traceEvent(id: $0, type: .assistant, text: $1) }
        // `CHAT_ROUTES_WIDE_IMAGE=1`: the last reply embeds a 1600 x 900
        // picture, so a wide image arrives at the tail of a following timeline.
        if environment["CHAT_ROUTES_WIDE_IMAGE"] == "1" {
            // The embed is its own literal: a newline escape followed by the
            // embed's bang trips the no-force-unwrap lint rule.
            let embed = "!" + "[Wide panorama](\(wideImageName))"
            events.append(traceEvent(
                id: "chat-routes-wide-image",
                type: .assistant,
                text: "Here is the wide panorama.\n\n" + embed
                    + "\n\nThe picture is 1600 by 900, so it takes the column's full width."
            ))
        }
        // `CHAT_ROUTES_CHART=1`: the last reply draws a Mermaid xychart with a
        // legend, so a long press on a chip in a chat message can be checked
        // against the message's own gestures (`VegaLiteInteractionUITests`).
        if environment["CHAT_ROUTES_CHART"] == "1" {
            events.append(traceEvent(
                id: "chat-routes-chart", type: .assistant,
                text: """
                Bugs fell while coverage climbed.

                ```mermaid
                xychart-beta
                    title "Sprint review"
                    x-axis [S1, S2, S3, S4]
                    y-axis "count" 0 --> 40
                    bar "Bugs" [34, 29, 22, 18]
                    line "Coverage" [12, 16, 21, 27]
                ```
                """
            ))
        }
        // `CHAT_ROUTES_WEB_LINK=<url>`: a reply linking a page (a UI test's own
        // server), by name and as a bare address long enough to wrap.
        if let link = environment["CHAT_ROUTES_WEB_LINK"] {
            let bare = "\(link)?ref=magic-keyboard-with-touch-id-for-mac-models-with-apple-silicon-usb-c-us-english"
            events.append(traceEvent(
                id: "chat-routes-web-link", type: .assistant,
                text: "The preview is up: [Open the preview](\(link)).\n\nThe same page:\n\(bare)"
            ))
        }
        // `CHAT_ROUTES_NOTEBOOK_LINK=1`: a reply linking the garden notebook
        // (an Org file several screens long), where a file a chat links to
        // opens and how wide it reads (`ReadingWidthUITests`).
        if environment["CHAT_ROUTES_NOTEBOOK_LINK"] == "1" {
            events.append(traceEvent(
                id: "chat-routes-notebook-link", type: .assistant,
                text: "I moved the spring planting into the season plan: peas along the trellis, lettuce once the nights "
                    + "stay above 5 °C, and the bed table now shows this year beside last. It's in "
                    + "[[garden.org]]."
            ))
        }
        if environment["CHAT_ROUTES_LIVE_WORK"] == "1" {
            events += liveWorkEvents
        }
        ChatRoutesTools.seed(&events, in: reducer)
        reducer.loadSession(events)
    }

    /// `CHAT_ROUTES_EMPTY=1` plus `chatRoutes.firstMessage`: the user row a send
    /// echoes into an empty timeline, which is what makes the chat stop being
    /// empty and sends its greeting into the title.
    @MainActor static func landFirstMessage(into reducer: TimelineReducer) {
        landedFirstMessage = true
        seedFirstMessageIfNeeded(into: reducer)
    }

    /// The row stays landed: the chat's connect resets its reducer, and a
    /// timeline that went back to empty would greet again. `keepTimelineSeeded`
    /// puts the row back, as it does the fixture rows.
    @MainActor static func seedFirstMessageIfNeeded(into reducer: TimelineReducer) {
        guard landedFirstMessage, reducer.items.isEmpty else { return }
        reducer.loadSession([
            traceEvent(id: firstMessageID, type: .user, text: "Audit the routes end to end."),
        ])
    }

    /// Set once the empty chat has its first message (`chatRoutes.firstMessage`,
    /// `CHAT_ROUTES_FIRST_MESSAGE`), and by the in-process reset.
    @MainActor private static var landedFirstMessage = false

    static let firstMessageID = "chat-routes-first-user"

    /// `CHAT_ROUTES_FIRST_MESSAGE=<seconds>`: `chatRoutes.firstMessage` on its own,
    /// after the screen has settled, so a recording shows the greeting leave.
    static var firstMessageDelay: Double? {
        environment["CHAT_ROUTES_FIRST_MESSAGE"].flatMap(Double.init)
    }

    /// The saved Agent `CHAT_ROUTES_AGENT=1` launches with: what the empty chat's
    /// greeting names, read from the stub's `/agents` as Quick Session reads it.
    static let agentID = "chat-routes-agent"

    static var agentJSON: [String: Any] {
        [
            "id": agentID,
            "name": "Routes Agent",
            "icon": ["kind": "symbol", "name": "sparkles", "effect": "bounce"],
            "description": "Reviews routes end to end, then reruns the checks.",
            "status": "active",
            "version": 1,
            "createdAt": 1_770_000_000_000,
            "updatedAt": 1_770_000_000_000,
        ]
    }

    /// `CHAT_ROUTES_LIVE_WORK=1`: a prompt, then thinking and a tool call with no result yet.
    static let liveToolCallID = "chat-routes-live-tool"
    /// The prompt is a few seconds old at launch, so the turn's clock reads like a live one.
    private static var liveWorkEvents: [TraceEvent] {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = { (secondsAgo: TimeInterval) in formatter.string(from: Date().addingTimeInterval(-secondsAgo)) }
        return [
            TraceEvent(id: "chat-routes-live-user", type: .user, timestamp: stamp(8), text: "Rerun the route checks."),
            TraceEvent(
                id: "chat-routes-live-thinking",
                type: .thinking,
                timestamp: stamp(7),
                thinking: "Run the route checks before answering."
            ),
            TraceEvent(
                id: liveToolCallID,
                type: .toolCall,
                timestamp: stamp(6),
                tool: "bash",
                args: ["command": .string("npm run check:routes")]
            ),
        ]
    }

    /// `CHAT_ROUTES_LONG_TURNS=N`: N agent turns of thinking, a bash call
    /// (`LONG_BASH_<n>`), and a reply of varying length, so rows far from
    /// the tail sit at estimated heights until a jump realizes them.
    private static func longSessionEvents(turns: Int) -> [TraceEvent] {
        var events: [TraceEvent] = []
        for turn in 0..<turns {
            if turn.isMultiple(of: 12) {
                events.append(traceEvent(id: "long-user-\(turn)", type: .user, text: "LONG_USER_\(turn) keep going."))
            }
            events.append(TraceEvent(
                id: "long-thinking-\(turn)",
                type: .thinking,
                timestamp: "2026-10-15T18:00:00.000Z",
                thinking: "LONG_THINK_\(turn) check the next step before running it. "
                    + String(repeating: "Weigh what the last output said and pick the next command. ", count: turn % 5)
            ))
            let command = "cd ~/workspace/oppi && echo LONG_BASH_\(turn)"
                + String(repeating: " && git status --short", count: turn % 4)
            events.append(TraceEvent(
                id: "long-bash-\(turn)",
                type: .toolCall,
                timestamp: "2026-10-15T18:00:00.000Z",
                tool: "bash",
                args: ["command": .string(command)]
            ))
            events.append(TraceEvent(
                id: "long-bash-result-\(turn)",
                type: .toolResult,
                timestamp: "2026-10-15T18:00:01.000Z",
                output: (0...(turn % 6)).map { "LONG_BASH_\(turn) line \($0)" }.joined(separator: "\n"),
                toolCallId: "long-bash-\(turn)",
                toolName: "bash",
                isError: false
            ))
            events.append(traceEvent(
                id: "long-assistant-\(turn)",
                type: .assistant,
                text: "LONG_REPLY_\(turn) " + String(repeating: "The step finished and the next one follows. ", count: 1 + (turn * 7) % 9)
                    + (turn.isMultiple(of: 3)
                        ? "\n\n## Notes \(turn)\n\n- first point with `code`\n- second point\n\n```swift\nlet turn = \(turn)\nprint(turn)\n```\n"
                        : "")
            ))
        }
        return events
    }

    /// The last row seen arriving, and whether a modal covered the chat then.
    /// Latched: UI tests wait for the app to idle, which outlasts the arrival.
    @MainActor private static var lastArrival = ""

    /// Where the timeline sits under its top chrome, for outline-jump tests:
    /// `top=<row id>@<y>`, the first row reaching below the top inset and its
    /// top edge relative to that inset; `arrived=<row id>/<open|covered>`, the
    /// last row seen arriving after a jump; `end=<0|1>`, whether the timeline
    /// sits at its scroll limit, where a row near the tail cannot reach the top
    /// edge because less than a viewport of content follows it.
    @MainActor static func landingProbe() -> String {
        guard let collection = timelineCollectionInWindows(),
              let controller = collection.delegate as? ChatTimelineController else { return "" }
        let insetTop = collection.adjustedContentInset.top
        var top = ""
        var topY = CGFloat.greatestFiniteMagnitude
        var lit = ""
        for indexPath in collection.indexPathsForVisibleItems where indexPath.item < controller.currentIDs.count {
            guard let attributes = collection.layoutAttributesForItem(at: indexPath) else { continue }
            let id = controller.currentIDs[indexPath.item]
            let relativeY = attributes.frame.minY - collection.contentOffset.y - insetTop
            if attributes.frame.maxY - collection.contentOffset.y > insetTop + 1, relativeY < topY {
                topY = relativeY
                top = id
            }
            if (collection.cellForItem(at: indexPath) as? SafeSizingCell)?.isShowingNavigationHighlightForTesting == true {
                lit = id
            }
        }
        if !lit.isEmpty {
            let covered = collection.window?.rootViewController?.presentedViewController != nil
            lastArrival = "\(lit)/\(covered ? "covered" : "open")"
        }
        let y = top.isEmpty ? "-" : String(Int(topY.rounded()))
        let gap = TimelineOffsetController.clampedOffsetY(.greatestFiniteMagnitude, in: collection) - collection.contentOffset.y
        return "top=\(top)@\(y) arrived=\(lastArrival) inset=\(Int(insetTop)) end=\(gap <= 1 ? 1 : 0) gap=\(Int(gap.rounded()))"
    }

    private static func traceEvent(id: String, type: TraceEventType, text: String) -> TraceEvent {
        TraceEvent(
            id: id,
            type: type,
            timestamp: "2026-10-15T18:00:00.000Z",
            text: text,
            tool: nil,
            args: nil,
            output: nil,
            toolCallId: nil,
            toolName: nil,
            isError: nil,
            thinking: nil
        )
    }

    /// What a timeline pill tap does: the destination action the chat gave its
    /// timeline (a modal or the attached leaf, by width).
    @MainActor static func openFromTimeline(
        _ destination: ChatTimelineDestination,
        reviewCommentSelectionScope: ReviewCommentSelectionScope? = nil
    ) {
        guard let timeline = timelineCollectionInWindows(),
              let open = (timeline.delegate as? ChatTimelineController)?.openDestination,
              let presenter = sequence(first: timeline as UIResponder, next: \.next)
                .lazy.compactMap({ $0 as? UIViewController }).first else { return }
        open(ChatTimelineDestinationRequest(
            destination: destination,
            serverId: serverId,
            workspaceId: workspace.id,
            sessionId: sessionId,
            reviewCommentSelectionScope: reviewCommentSelectionScope,
            sourceView: timeline,
            presenter: presenter
        ))
    }

    /// Pushes a screen onto the chat's navigation controller.
    @MainActor static func push(_ screen: UIViewController) {
        guard let timeline = timelineCollectionInWindows(),
              let navigation = sequence(first: timeline as UIResponder, next: \.next)
                .lazy.compactMap({ $0 as? UINavigationController }).first else { return }
        navigation.pushViewController(screen, animated: true)
    }

    @MainActor private static func timelineCollectionInWindows() -> UICollectionView? {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                if let collection = timelineCollection(in: window) { return collection }
            }
        }
        return nil
    }

    @MainActor private static func timelineCollection(in view: UIView) -> UICollectionView? {
        if let collection = view as? UICollectionView, collection.accessibilityIdentifier == "chat.timeline" {
            return collection
        }
        for child in view.subviews {
            if let found = timelineCollection(in: child) { return found }
        }
        return nil
    }

    /// A client whose requests `ChatRoutesURLProtocol` answers in-process.
    @MainActor static let api: APIClient = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChatRoutesURLProtocol.self]
        return APIClient(
            baseURL: URL(string: "https://\(ChatRoutesURLProtocol.host)") ?? URL(fileURLWithPath: "/"),
            token: "preview-token",
            configuration: config
        )
    }()
}

/// What the chat has made (`CHAT_ROUTES_THINGS=<n>`): all but the last at the first question, all of them from then on.
private enum ChatRoutesMadeThings {
    private static let asked = OSAllocatedUnfairLock(initialState: 0)
    private static let names = [
        ("Harvest board", "Board", "rectangle.3.group"), ("Seed prices", "Table", "tablecells"),
        ("Garden plan", "Document", "doc.richtext"), ("Watering week", "Checklist", "checklist"),
        ("Orchard map", "Map", "map"), ("Rain and yield", "Chart", "chart.xyaxis.line"),
    ]

    static func next() -> [[String: String]] {
        let count = ProcessInfo.processInfo.environment["CHAT_ROUTES_THINGS"].flatMap(Int.init) ?? 0
        let isFirst = asked.withLock { asked in
            asked += 1
            return asked == 1
        }
        return (0..<max(0, isFirst ? count - 1 : count)).map { index in
            let (title, type, symbol) = names[index % names.count]
            let link = "oppi://thing/made-\(index)?server=\(ChatRoutesFixture.serverId)"
            return ["title": title, "type": type, "symbol": symbol, "link": link]
        }
    }
}

/// The chat's server, for the requests the routes make: Git status, the
/// commit graph, a commit and its diff, a review diff, file text, the workspace root listing, a
/// skill and its file, models, session changes, and a new session (counted).
/// Everything else is a 404.
private final class ChatRoutesURLProtocol: URLProtocol {
    static let host = "chat-routes.oppi"

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == host
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let workspace = "/workspaces/chat-routes-ws"
        let body: Data?
        var contentType = "application/json"
        if let view = ChatRoutesInternalURL.answer(request.httpMethod ?? "GET", url) {
            return respond(url, body: view, contentType: "application/json")
        }
        switch (request.httpMethod ?? "GET", url.path) {
        case ("GET", "\(workspace)/git/status"):
            body = try? JSONEncoder().encode(ChatRoutesFixture.gitStatus)
        case ("GET", "\(workspace)/git/graph"):
            body = Self.json(Self.graph(url))
        case ("GET", "\(workspace)/git/commits/abc1234"):
            body = Self.json([
                "sha": "abc1234",
                "message": "Route commit",
                "date": "2026-10-15T18:00:00Z",
                "author": "Alex",
                "files": [["path": "Sources/App.swift", "status": "M", "addedLines": 2, "removedLines": 1]],
                "addedLines": 2,
                "removedLines": 1,
            ])
        case ("GET", "\(workspace)/git/commits/abc1234/diff"), ("GET", "\(workspace)/git/diff"):
            body = Self.json(Self.diff)
        case ("POST", "\(workspace)/sessions/chat-routes-session/command"):
            // The server took the command (an ask's answer) and settled it.
            body = Self.json(["messages": [Any]()])
        case ("GET", "\(workspace)/quick-actions"):
            body = Self.json(["actions": []])
        case ("GET", "\(workspace)/sessions/chat-routes-session/changes"):
            body = Self.json([
                "workspaceId": "chat-routes-ws",
                "sessionId": "chat-routes-session",
                // The full list matches the session's `changeStats`, as the server's does.
                "files": ([ChatRoutesFixture.changedPath, ChatRoutesFixture.touchedPath] + ChatRoutesFixture.manyChangePaths)
                    .map { ["path": $0] },
                "changedFileCount": 2 + ChatRoutesFixture.manyChangePaths.count,
                "changedFilesOverflow": 0,
            ])
        case ("GET", "\(workspace)/contents"):
            // Alpha.txt sorts before Route.md by name and after it by date,
            // so a re-sort visibly flips them. Sources/ holds Git's change.
            var entries: [[String: Any]] = [
                ["name": "Sources", "path": "Sources/", "type": "directory", "size": 0, "modifiedAt": 1_800_000_000_000],
                ["name": "Alpha.txt", "path": "Alpha.txt", "type": "file", "size": 10, "modifiedAt": 1_700_000_000_000],
                ["name": "Route.md", "path": "Route.md", "type": "file", "size": 40, "modifiedAt": 1_900_000_000_000],
            ]
            if ProcessInfo.processInfo.environment["CHAT_ROUTES_NOTEBOOK_LINK"] == "1" {
                // The reply's [[garden.org]] resolves against this folder.
                entries.append(["name": "garden.org", "path": "garden.org", "type": "file", "size": 9_800, "modifiedAt": 1_900_000_000_000])
            }
            body = Self.json(["path": "", "entries": entries, "truncated": false])
        case ("GET", "\(workspace)/contents/Sources"):
            body = Self.json([
                "path": "Sources/",
                "entries": [
                    ["name": "Views", "path": "Sources/Views/", "type": "directory", "size": 0, "modifiedAt": 1_800_000_000_000],
                    ["name": "App.swift", "path": "Sources/App.swift", "type": "file", "size": 20, "modifiedAt": 1_800_000_000_000],
                    ["name": "RouteView.swift", "path": "Sources/RouteView.swift", "type": "file", "size": 30, "modifiedAt": 1_800_000_000_000],
                ],
                "truncated": false,
            ])
        case ("GET", "\(workspace)/contents/Sources/Views"):
            body = Self.json([
                "path": "Sources/Views/",
                "entries": [
                    ["name": "MapView.swift", "path": "Sources/Views/MapView.swift", "type": "file", "size": 30, "modifiedAt": 1_800_000_000_000],
                ],
                "truncated": false,
            ])
        case ("GET", "/host/contents/notebook"):
            // The home folder's notebook, as a pinned folder opens it.
            let entries: [[String: Any]] = [
                ["name": "logbook", "path": "notebook/logbook/", "type": "directory", "size": 0, "modifiedAt": 1_800_000_000_000],
                ["name": "notes", "path": "notebook/notes/", "type": "directory", "size": 0, "modifiedAt": 1_800_000_000_000],
                ["name": "projects", "path": "notebook/projects/", "type": "directory", "size": 0, "modifiedAt": 1_800_000_000_000],
                ["name": "garden.org", "path": "notebook/garden.org", "type": "file", "size": 9_800, "modifiedAt": 1_900_000_000_000],
                ["name": "index.org", "path": "notebook/index.org", "type": "file", "size": 6_000, "modifiedAt": 1_900_000_000_000],
            ]
            body = Self.json(["path": "notebook/", "entries": entries, "truncated": false])
        case ("GET", "/files/current") where ChatRoutesPages.isPage(url.query):
            let file = ChatRoutesPages.file(url.query)
            contentType = file?.type ?? contentType
            body = file?.body
        case ("GET", "/files/current") where (url.query ?? "").contains(ChatRoutesPDF.fileName):
            contentType = "application/pdf"
            body = ChatRoutesPDF.data
        case ("GET", "/files/current") where (url.query ?? "").contains(ChatRoutesFixture.wideImageName):
            // A generated picture lands after its row: answer late enough that
            // the timeline has measured and followed the row first. The stub
            // answers on its own loading thread, so holding it costs the app
            // nothing.
            Thread.sleep(forTimeInterval: 1.2)
            contentType = "image/png"
            body = ChatRoutesFixture.wideImageData
        case ("GET", "/files/current") where (url.query ?? "").contains(ChatRoutesFixture.pdfName):
            contentType = "application/pdf"
            body = ChatRoutesFixture.pdfData
        case ("GET", "/files/current") where (url.query ?? "").contains(".org"):
            contentType = "text/plain"
            body = Data(FileBrowserColumnFixture.gardenOrg.utf8)
        case ("GET", "/sessions/chat-routes-session/things"):
            body = Self.json(["things": ChatRoutesMadeThings.next()])
        case ("GET", "/pins"):
            body = ChatRoutesPins.list()
        case ("POST", "/pins"):
            body = ChatRoutesPins.add(request)
        case ("PUT", "/pins"):
            body = ChatRoutesPins.reorder(request)
        case ("GET", "/skills/route-skill"):
            body = Self.json([
                "skill": ["name": "route-skill", "description": "Routes through the panel", "path": "/tmp/oppi-chat-routes/.pi/skills/route-skill"],
                "content": "# Route skill\n\nOpens inside the Context panel.",
                "files": ["SKILL.md", "notes.md"],
            ])
        case ("GET", "\(workspace)/paths"):
            // "route" matches Route.md at the root and RouteView.swift in
            // Sources/: a search there differs by scope.
            body = Self.json([
                "paths": ["Alpha.txt", "Route.md", "Sources/App.swift", "Sources/RouteView.swift"],
                "truncated": false,
            ])
        case ("GET", "/files/current") where !(url.query ?? "").contains(ChatRoutesFixture.removedFileName):
            contentType = "text/plain"
            body = Data(ChatRoutesFixture.fileText.utf8)
        case ("GET", "/server/info") where ChatRoutesTools.edits:
            body = ChatRoutesTools.serverInfo
        case ("GET", "/agents"):
            body = Self.json(["agents": [ChatRoutesFixture.agentJSON]])
        case ("GET", "/models"):
            body = Self.json([
                "models": ChatRoutesFixture.models.map { model in
                    ["id": model.id, "name": model.name, "provider": model.provider, "contextWindow": model.contextWindow, "isDefault": false]
                },
            ])
        case ("POST", "\(workspace)/sessions"):
            struct Created: Encodable { let session: Session }
            body = try? JSONEncoder().encode(Created(
                session: ChatRoutesFixture.session(id: "chat-routes-new-session", status: .ready)
            ))
            Task { @MainActor in ChatRoutesStubRecord.shared.createdSessions += 1 }
        default:
            body = nil
        }
        respond(url, body: body, contentType: contentType)
    }

    private func respond(_ url: URL, body: Data?, contentType: String) {
        let payload = body ?? Data(#"{"error":"Not found"}"#.utf8)
        guard let http = HTTPURLResponse(
            url: url,
            statusCode: body == nil ? 404 : 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType, "Content-Length": String(payload.count)]
                .merging(ChatRoutesTools.edits ? ["ETag": "\"1\""] : [:]) { $1 }
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// The Git panel's graph in two pages: the session's commit on main and a
    /// branch another worktree has out, then (offset 2) the tagged base both
    /// grew from.
    private static func graph(_ url: URL) -> [String: Any] {
        let offset = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "offset" }?.value.flatMap(Int.init) ?? 0
        let commits = graphCommits.dropFirst(offset).prefix(2)
        var page: [String: Any] = ["commits": Array(commits), "hasMore": offset + commits.count < graphCommits.count]
        if offset == 0 { page["worktrees"] = graphWorktrees }
        return page
    }

    private static var graphCommits: [[String: Any]] { [
        [
            "sha": "abc1234" + String(repeating: "0", count: 33), "shortSha": "abc1234",
            "parents": ["def5678" + String(repeating: "0", count: 33)], "message": "Route commit",
            "date": "2026-10-15T18:00:00Z",
            "refs": [["kind": "branch", "name": "main", "isHead": true]],
        ],
        [
            "sha": "9a8b7c6" + String(repeating: "0", count: 33), "shortSha": "9a8b7c6",
            "parents": ["def5678" + String(repeating: "0", count: 33)], "message": "Side branch work",
            "date": "2026-10-15T17:00:00Z",
            "refs": [["kind": "branch", "name": "feat/routes"]],
        ],
        [
            "sha": "def5678" + String(repeating: "0", count: 33), "shortSha": "def5678",
            "parents": [String](), "message": "Base commit",
            "date": "2026-10-14T18:00:00Z",
            "refs": [["kind": "tag", "name": "v1"], ["kind": "remote", "name": "origin/main"]],
        ],
    ] }

    private static var graphWorktrees: [[String: Any]] { [
        [
            "id": "main", "name": "oppi", "path": "/tmp/oppi-chat-routes", "branch": "main",
            "headSha": "abc1234", "isMain": true, "isGitRepo": true,
        ],
        [
            "id": "wt_routes", "name": "wt_routes", "path": "/tmp/oppi-chat-routes-wt", "branch": "feat/routes",
            "headSha": "9a8b7c6", "isMain": false, "isGitRepo": true,
        ],
    ] }

    private static let addedLine = "let route = \"uikit\""
        + (ProcessInfo.processInfo.environment["CHAT_ROUTES_LONG_FILE"] == "1" ? String(repeating: " + segment", count: 20) : "")

    private static var diff: [String: Any] { [
        "workspaceId": "chat-routes-ws",
        "path": "Sources/App.swift",
        "baselineText": "let route = \"swiftui\"\n",
        "currentText": "let route = \"uikit\"\n",
        "addedLines": 1,
        "removedLines": 1,
        "hunks": [
            [
                "oldStart": 1,
                "oldCount": 1,
                "newStart": 1,
                "newCount": 1,
                "lines": [
                    ["kind": "removed", "text": "let route = \"swiftui\"", "oldLine": 1, "newLine": NSNull(), "spans": NSNull()],
                    ["kind": "added", "text": addedLine, "oldLine": NSNull(), "newLine": 1, "spans": NSNull()],
                ],
            ],
        ],
    ] }

    private static func json(_ object: Any) -> Data? {
        try? JSONSerialization.data(withJSONObject: object)
    }
}

/// The pins the fixture server keeps (`GET /pins`): the chat, the home
/// folder's notebook and the field guide PDF, plus what a test pins through
/// the app (`POST /pins`) or reorders away (`PUT /pins`). The list lives off
/// the main actor because the stub answers on its own loading thread. The
/// pane-restore server's Pinned page lists them (`PaneRestorePinned`).
enum ChatRoutesPins {
    /// One saved pin: its id, its target as the route JSON the client sent
    /// (`protocol/pins-http.json`), and the name the person gave it.
    private struct Saved: Sendable {
        let id: String
        let target: String
        var label: String?
    }

    private static let saved = OSAllocatedUnfairLock<[Saved]>(initialState: [
        Saved(id: "pin_RouteChat001", target: #"{"kind":"session","id":"chat-routes-session"}"#, label: nil),
        Saved(id: "pin_Notebook0002", target: #"{"kind":"files","origin":"host","path":"~/notebook"}"#, label: nil),
        Saved(id: "pin_FieldGuide03", target: #"{"kind":"file","origin":"host","path":"~/field-guide.pdf","line":null}"#, label: nil),
    ])

    /// `GET /pins`, and the answer to a write: every pin with its target and
    /// the status the server read at it (the fixture's targets are all there).
    static func list() -> Data? {
        let pins = saved.withLock { $0 }
        let rows: [[String: Any]] = pins.enumerated().map { index, pin in
            var row: [String: Any] = [
                "id": pin.id,
                "target": Self.target(pin) ?? [String: Any](),
                "createdAt": index + 1,
                "status": "ok",
            ]
            if let label = pin.label { row["label"] = label }
            return row
        }
        return try? JSONSerialization.data(withJSONObject: ["revision": pins.count, "pins": rows])
    }

    /// `POST /pins`: the pin the body names, added unless an equal one is
    /// saved, and the list with its id.
    static func add(_ request: URLRequest) -> Data? {
        guard let json = try? JSONSerialization.jsonObject(with: Self.body(request)),
              let body = json as? [String: Any],
              let target = body["target"],
              let stored = try? JSONSerialization.data(withJSONObject: target, options: [.sortedKeys]) else { return list() }
        let label = body["label"] as? String
        let id = saved.withLock { pins -> String in
            let target = String(decoding: stored, as: UTF8.self)
            if let saved = pins.first(where: { $0.target == target }) { return saved.id }
            let id = "pin_Pinned\(String(format: "%04d", pins.count))\(UUID().uuidString.prefix(4))"
            pins.append(Saved(id: id, target: target, label: label))
            return id
        }
        guard let added = try? JSONSerialization.jsonObject(with: list() ?? Data()),
              var answer = added as? [String: Any] else { return list() }
        answer["pinId"] = id
        return try? JSONSerialization.data(withJSONObject: answer)
    }

    /// `PUT /pins`: the order the body names, with the labels it gives.
    static func reorder(_ request: URLRequest) -> Data? {
        guard let json = try? JSONSerialization.jsonObject(with: Self.body(request)),
              let body = json as? [String: Any],
              let order = body["pins"] as? [[String: Any]] else { return list() }
        // The lock's body is @Sendable: the order goes in as plain ids and names.
        let entries: [(id: String, label: String?)] = order.compactMap { entry in
            guard let id = entry["id"] as? String else { return nil }
            return (id, entry["label"] as? String)
        }
        saved.withLock { pins in
            let byId = Dictionary(pins.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            pins = entries.compactMap { entry in
                guard var pin = byId[entry.id] else { return nil }
                pin.label = entry.label
                return pin
            }
        }
        return list()
    }

    private static func target(_ pin: Saved) -> Any? {
        try? JSONSerialization.jsonObject(with: Data(pin.target.utf8))
    }

    private static func body(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// In-process `PluginScreenStream` serving a durable chat's Jobs view (`20 finished`)
/// for `CHAT_ROUTES_CHAT_VIEW=jobs-finished`, answering `refresh` acts like the server's
/// `plugin-views.ts` (`draw()` + `{ ok: true }`) and counting each `"refresh"` act in
/// `ChatRoutesStubRecord.shared.refreshCount`.
@MainActor
private enum ChatRoutesChatView {
    private static var stream: PluginScreenStream?
    private static var socket: Socket?

    static func resetForTesting() {
        stream = nil
        socket = nil
    }

    static func install(on connection: ServerConnection, sessionId: String) {
        connection.setSplitStreamCapabilitiesForTesting(
            durableSessions: true,
            pins: true,
            pluginSidebar: [],
            pluginChat: [PluginScreenSidebarEntry(
                id: "background-jobs", title: "Jobs", icon: "terminal", order: 1, scopes: ["session"],
                at: "chat", opens: "drawer", size: "wide"
            )]
        )
        guard let url = URL(string: "wss://chat-routes.invalid/screens/stream") else { return }
        let endpoint = PluginScreenStream.Endpoint(
            url: url, token: { "preview" }, renewer: nil, tlsCertFingerprint: nil, tlsServerName: nil,
            tunnelRoute: .direct
        )
        let stream = PluginScreenStream(
            endpoint: { endpoint },
            aiSharing: { AISharingGate(serverId: "chat-routes") },
            webSocketFactory: { _ in
                let socket = Socket(sessionId: sessionId)
                Self.socket = socket
                return socket.transport
            }
        )
        Self.stream = stream
        PluginScreenStream._installForTesting(stream, for: connection)
    }

    @MainActor
    private final class Socket {
        typealias Message = URLSessionWebSocketTask.Message

        private let sessionId: String
        private var queued: [Message] = []
        private var waiting: CheckedContinuation<Message, Error>?
        private var closed = false
        private var watches: [String: String] = [:]

        init(sessionId: String) {
            self.sessionId = sessionId
        }

        lazy var transport = PersistentWebSocketTransport(
            identity: self,
            resume: {},
            receive: { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.next()
            },
            send: { @MainActor [weak self] message in self?.answer(message) },
            sendPing: { handler in handler(nil) },
            cancel: { [weak self] _, _ in self?.close() },
            response: { nil },
            closeCode: { [weak self] in self?.closed == true ? .normalClosure : .invalid }
        )

        private func answer(_ message: Message) {
            guard case .string(let text) = message,
                  let frame = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let type = frame["type"] as? String else { return }
            if type == "watch", let watch = frame["watch"] as? String, let entry = frame["entry"] as? String {
                watches[watch] = entry
                let page = entry == ChatViews.indexEntry ? indexPage() : jobsPage()
                enqueue(["type": "value", "watch": watch, "value": page])
            } else if type == "act", let call = frame["call"] as? String, let watch = frame["watch"] as? String,
                      let action = frame["action"] as? String {
                if action == "refresh" {
                    ChatRoutesStubRecord.shared.refreshCount += 1
                    enqueue(["type": "value", "watch": watch, "value": jobsPage()])
                }
                enqueue(["type": "result", "call": call, "ok": true])
            }
        }

        private func indexPage() -> [String: Any] {
            let link = "oppi://panel?session=\(sessionId)&id=background-jobs"
            return [
                "title": "Chat",
                "sections": [[
                    "id": "views",
                    "rows": [[
                        "kind": "item",
                        "id": "background-jobs",
                        "title": "Jobs",
                        "symbol": "terminal",
                        "status": ["text": "20 finished", "tone": "neutral"],
                        "link": link,
                    ]],
                ]],
            ]
        }

        private func jobsPage() -> [String: Any] {
            let titles = ["git show", "while true", "bun test", "xcodebuild", "swiftlint"]
            let durations = ["1m 21s", "9m 1s", "9m 0s", "4m 0s", "26m 2s", "12m 0s"]
            let rows: [[String: Any]] = (1...20).map { index in
                [
                    "kind": "item",
                    "id": "job-\(index)",
                    "title": titles[(index - 1) % titles.count],
                    "symbol": "terminal",
                    "status": ["text": "exit 0 · \(durations[(index - 1) % durations.count])", "tone": "success"],
                    "link": "oppi://read?session=\(sessionId)&url=proc%3A%2F%2Fjob-\(index)",
                ]
            }
            return [
                "title": "Jobs",
                "sections": [[
                    "id": "finished",
                    "header": "Finished",
                    "collapsed": false,
                    "rows": rows,
                ]],
            ]
        }

        private func enqueue(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
            let reply = Message.string(String(decoding: data, as: UTF8.self))
            if let waiting {
                self.waiting = nil
                waiting.resume(returning: reply)
            } else {
                queued.append(reply)
            }
        }

        private func next() async throws -> Message {
            if closed { throw CancellationError() }
            if !queued.isEmpty { return queued.removeFirst() }
            return try await withCheckedThrowingContinuation { waiting = $0 }
        }

        private func close() {
            guard !closed else { return }
            closed = true
            waiting?.resume(throwing: CancellationError())
            waiting = nil
        }
    }
}
#endif
