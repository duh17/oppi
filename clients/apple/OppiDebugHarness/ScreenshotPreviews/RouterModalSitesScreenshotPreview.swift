#if DEBUG
import Synchronization
import UIKit

/// Real presenters whose modals the router owns, over fixture services and an
/// in-process stub server (`SCREENSHOT_SCREEN=router-modal-sites`).
/// `SCREENSHOT_MODAL_SITE` picks the presenter: `root` (the app root's
/// extension dialog, notice, and What's New, with trigger buttons and what the
/// dialog sent), `inbox-now-playing` and `workspace-now-playing` (the
/// full-screen player over active playback), `inbox-threads` (the session list
/// over a launch tree that spans two workspaces; tap `thread.nav.thread-root`
/// to open it; `SCREENSHOT_THREAD_FIXTURE=orchestrator` lists the orchestrator
/// crew and `SCREENSHOT_PIN_ORCH=1` pins its root into Pinned), and
/// `quick-session` (its pickers, model sheet, and expanded composer;
/// `SCREENSHOT_QUICK_SESSION_WIDTH=<pt>` narrows its window). The
/// presenters and their modals share one app root over the fixture server, in
/// the dark theme. Quick Session starts on plain Pi: an Agent an earlier run
/// remembered would load its default from the stub server, which fails.
///
/// Quick Session is shown as the app shows it: mounted over the real workspace
/// shell and its sessions, opened from oppi's `router-fix` worktree, on a
/// server that offers Durable sessions and stars a default model.
final class RouterModalSitesPreviewController: PreviewRootController {
    init() {
        let environment = ProcessInfo.processInfo.environment
        ScreenshotVolatileDefaults.applyDarkTheme(true)
        // The dark default holds unless the capture names a theme.
        ScreenshotVolatileDefaults.applyThemeScheme(environment["SCREENSHOT_COLOR_SCHEME"])
        // Compact rows in a lead's card show the context gauge beside the model, whatever
        // this simulator stored before.
        ScreenshotVolatileDefaults.apply([
            AppPreferenceStore.Appearance.sessionRowDetailKey: SessionRowDetail.context.rawValue,
        ])
        // Quick Session starts on plain Pi: a remembered Agent would load its
        // default from the stub server, which fails.
        UserDefaults.standard.removeObject(forKey: "\(AppIdentifiers.subsystem).quickSession.lastAgentId")
        let site = environment["SCREENSHOT_MODAL_SITE"] ?? "quick-session"
        let quickSession = site == "quick-session"
        let navigation = SceneNavigation()
        if quickSession {
            // Opened from a linked worktree, as a workspace screen opens it.
            navigation.pendingQuickSessionStart = QuickSessionStart(context: QuickSessionLaunchContext(
                serverId: RouterModalSitesFixtures.serverId,
                workspaceId: "oppi",
                worktreeId: "router-fix"
            ))
            navigation.showQuickSession = true
        }
        // A thread link's handoff, as the opener leaves it: the list opens this
        // thread root in place.
        if let rootId = environment["SCREENSHOT_THREAD_FOCUS"] {
            navigation.pendingThreadFocus = SceneNavigation.ThreadFocus(
                serverId: RouterModalSitesFixtures.serverId, rootId: rootId
            )
        }
        let root = AppRootEnvironment(
            coordinator: RouterModalSitesFixtures.makeCoordinator(
                playing: site.hasSuffix("now-playing"),
                threads: site == "inbox-threads" || quickSession,
                durable: quickSession,
                lateIconCache: environment["SCREENSHOT_ICON_CACHE_LATE"] == "1"
            ),
            navigation: navigation,
            themeStore: ThemeStore(),
            quickCommentTemplateStore: QuickCommentTemplateStore(templates: QuickCommentTemplate.builtInDefaults),
            composerDraftStore: ComposerDraftStore(),
            chatReaderPayloadStore: ChatReaderPayloadStore(),
            sessionRows: SessionRowDisplayStore(fixed: SessionRowDisplay())
        )
        super.init(root: root, themeStore: root.themeStore, content: Self.page(site: site, root: root))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The presenter the site names, at the root of a router stack the way the
    /// router hosts a screen; Quick Session mounts over the shell the way the
    /// app root mounts it, and handles the safe area and the keyboard itself.
    private static func page(site: String, root: AppRootEnvironment) -> UIViewController {
        switch site {
        case "root":
            return RouterModalSitesRootViewController(root: root)
        case "inbox-now-playing", "inbox-threads":
            return PreviewHost.screenStack(root: root) { SessionInboxViewController(root: root) }
        case "workspace-now-playing":
            return PreviewHost.screenStack(root: root) {
                WorkspaceDetailViewController(
                    root: root,
                    target: WorkspaceNavTarget(
                        serverId: RouterModalSitesFixtures.serverId,
                        workspace: RouterModalSitesFixtures.workspaces[0]
                    )
                )
            }
        default:
            let quickSession = QuickSessionOverShellController(root: root)
            // `SCREENSHOT_QUICK_SESSION_WIDTH=<pt>` runs it in a window of that
            // width, as a Split View or Stage Manager window does (still regular
            // width from about 640 pt).
            guard let width = ProcessInfo.processInfo.environment["SCREENSHOT_QUICK_SESSION_WIDTH"]
                .flatMap(Double.init).map({ CGFloat($0) }) else { return quickSession }
            return NarrowWindowHostController(content: quickSession, width: width)
        }
    }
}

/// The real workspace shell with Quick Session over it, mounted by
/// `QuickSessionPresentation` while `SceneNavigation.showQuickSession` is set.
/// The shell goes inert under it, as under `AppRootViewController`.
@MainActor
final class QuickSessionOverShellController: UIViewController {
    private let root: AppRootEnvironment
    private let shell: WorkspaceShellController
    private lazy var presentation = QuickSessionPresentation(root: root, host: self)

    init(root: AppRootEnvironment) {
        self.root = root
        shell = WorkspaceShellController(root: root)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        PreviewHost.fill(self, with: shell)
    }

    override func updateProperties() {
        super.updateProperties()
        presentation.update()
        if let quickSessionView = presentation.controller?.view {
            view.bringSubviewToFront(quickSessionView)
        }
        let showsQuickSession = root.navigation.showQuickSession
        shell.view.isUserInteractionEnabled = !showsQuickSession
        shell.view.accessibilityElementsHidden = showsQuickSession
    }
}

/// Holds a full-height child at a fixed width, centered, over a dim backdrop.
@MainActor
private final class NarrowWindowHostController: UIViewController {
    private let content: UIViewController
    private let width: CGFloat

    init(content: UIViewController, width: CGFloat) {
        self.content = content
        self.width = width
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0.03, alpha: 1)
        addChild(content)
        content.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content.view)
        NSLayoutConstraint.activate([
            content.view.widthAnchor.constraint(equalToConstant: width),
            content.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            content.view.topAnchor.constraint(equalTo: view.topAnchor),
            content.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        content.didMove(toParent: self)
    }
}

/// The window root's app-wide modals (`AppRootModals`, which `AppRootViewController`
/// owns) over the fixture server's active connection. The dialog's responses go
/// to the connection's send hook, and the page shows the last one.
@MainActor
private final class RouterModalSitesRootViewController: UIViewController {
    private let root: AppRootEnvironment
    private let response = RouterModalSitesResponse()
    private lazy var modals = AppRootModals(root: root, anchor: self)
    private let lastResponseLabel = UILabel()
    private let noticeStateLabel = UILabel()
    private let whatsNewStateLabel = UILabel()
    private var connection: ServerConnection { root.coordinator.activeConnection }

    init(root: AppRootEnvironment) {
        self.root = root
        super.init(nibName: nil, bundle: nil)
        traitOverrides.appRootEnvironment = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        let connection = connection
        _ = connection.focusedSessionStore.focus(sessionId: "router-modal-sites-session")
        let response = response
        connection._sendMessageForTesting = { @MainActor message in
            guard case .extensionUIResponse(_, _, _, let cancelled, _) = message, cancelled == true else { return }
            response.summary = "cancelled"
        }

        let buttons = [
            button("Extension Dialog", id: "routerModalSites.dialog") { [weak self] in
                self?.showDialog(method: "custom", title: "Pick a Plan")
            },
            button("Notice", id: "routerModalSites.notice") { [weak self] in
                self?.connection.extensionToast = "Extension finished.\nDocs https://example.com/docs"
            },
            button("What's New", id: "routerModalSites.whatsNew") { [weak self] in
                self?.root.navigation.app.showWhatsNew = true
            },
        ]
        for (label, id) in [
            (lastResponseLabel, "routerModalSites.lastResponse"),
            (noticeStateLabel, "routerModalSites.noticeState"),
            (whatsNewStateLabel, "routerModalSites.whatsNewState"),
        ] {
            label.accessibilityIdentifier = id
            label.font = .preferredFont(forTextStyle: .body)
        }
        let stack = UIStackView(arrangedSubviews: buttons + [lastResponseLabel, noticeStateLabel, whatsNewStateLabel])
        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 80),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        modals.anchorDidAppear()
    }

    override func updateProperties() {
        super.updateProperties()
        let themeStore = root.themeStore
        view.backgroundColor = themeStore.backgroundColor
        view.overrideUserInterfaceStyle = themeStore.userInterfaceStyle
        let palette = themeStore.activeThemeID.palette
        for label in [lastResponseLabel, noticeStateLabel, whatsNewStateLabel] {
            label.textColor = palette.ui.fg
        }
        lastResponseLabel.text = response.summary
        noticeStateLabel.text = connection.extensionToast == nil ? "Notice cleared" : "Notice shown"
        whatsNewStateLabel.text = root.navigation.app.showWhatsNew ? "What's New shown" : "What's New cleared"
        modals.update()
    }

    private func button(_ title: String, id: String, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(configuration: .plain(), primaryAction: UIAction { _ in action() })
        button.configuration?.title = title
        button.accessibilityIdentifier = id
        return button
    }

    private func showDialog(method: String, title: String) {
        connection.activeExtensionDialog = ExtensionUIRequest(
            id: "router-modal-sites-\(method)",
            sessionId: "router-modal-sites-session",
            method: method,
            title: title,
            message: "The extension is waiting for an answer."
        )
    }
}

/// "cancelled" once the connection's send hook sees the dialog's Cancel.
@MainActor @Observable
private final class RouterModalSitesResponse {
    var summary = "none"
}

/// A fixture server whose stub answers models, worktrees, and Agents.
/// `playing` starts fixture playback, so the Now Playing pill shows.
@MainActor
private enum RouterModalSitesFixtures {
    static let workspaces = [workspace(id: "oppi", icon: "iphone"), workspace(id: "kypu", icon: "figure.run")]
    static let serverId = "sha256:router-modal-sites"

    /// `durable` advertises Durable sessions, as a current server does.
    /// `lateIconCache` draws the rows while the icons' cache cannot answer — a
    /// launch that lists this device's sessions before its connection can fetch
    /// anything — and installs the connection's real cache afterwards, so a
    /// capture shows whether an Agent's picture reaches rows that were drawn
    /// before their icons could load.
    static func makeCoordinator(
        playing: Bool,
        threads: Bool = false,
        durable: Bool = false,
        lateIconCache: Bool = false
    ) -> ConnectionCoordinator {
        let coordinator = ConnectionCoordinator(serverStore: ServerStore())
        guard let server = PairedServer(from: ServerCredentials(
            host: "router-modal-sites.invalid",
            port: 7749,
            token: "sk_preview",
            name: "modal-sites",
            scheme: .https,
            serverFingerprint: serverId,
            tlsCertFingerprint: "sha256:router-modal-sites-leaf"
        )) else { return coordinator }
        coordinator.serverStore.replaceServersForPreview([server])
        // A site with sessions also answers the list refreshes, so the shell
        // reads as synced rather than showing cached data.
        let sessions = threads ? threadSessions : nil
        RouterModalSitesURLProtocol.serveLists(sessions: sessions, workspaces: workspaces)
        let connection = coordinator.activatePreviewServer(server, apiClient: api, durableSessions: durable)
        for workspace in workspaces {
            connection.workspaceStore.upsert(workspace, serverId: server.id)
        }
        connection.sessionStore.switchServer(to: server.id)
        if let sessions { connection.sessionStore.sessions = sessions }
        if threads, ProcessInfo.processInfo.environment["SCREENSHOT_THREAD_ACTIVITY"] == "1" {
            startLiveActivity(on: connection)
        }
        if playing {
            connection.audioPlayer._setPlaybackStateForTesting(playing: "router-modal-sites-audio", loading: nil)
            connection.audioPlayer._setNowPlayingItemTitleForTesting("Fixture narration")
        }
        if lateIconCache {
            // The connection's cache exists from staging; this capture swaps in a
            // cache that cannot answer, then its real cache once the rows are on
            // screen.
            let cache = IconAssetCache(apiClient: api, serverId: server.id)
            connection.setIconAssetCacheForTesting(pendingIconCache)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                connection.setIconAssetCacheForTesting(pendingIconCache)
                try? await Task.sleep(for: .milliseconds(800))
                connection.setIconAssetCacheForTesting(cache)
            }
        }
        return coordinator
    }

    /// A cache that cannot answer inside a capture. Its fetch outlives the launch,
    /// so it draws the fallback an absent cache does and never redraws a row.
    private static let pendingIconCache = IconAssetCache(fetch: { _ in
        try await Task.sleep(for: .seconds(60))
        throw APIError.server(status: 504, message: "Icon asset is not available yet")
    })

    /// One launch tree across two workspaces: an idle root with a working child, a finished
    /// child with its own child, and a child that runs in kypu, plus a plain session.
    /// `SCREENSHOT_THREAD_STOPPED_COUNT` adds that many day-old stopped workers to the tree, the
    /// shape of a big thread whose live members sit among stopped ones. `SCREENSHOT_LIST_FILLER`
    /// adds that many plain idle sessions, which list above the thread.
    /// `SCREENSHOT_THREAD_WORKING_COUNT` adds that many of `liveWorkers`, launched in the same
    /// millisecond as a crew's fan-out launch creates them; `SCREENSHOT_THREAD_ACTIVITY=1` streams
    /// their activity.
    /// `SCREENSHOT_THREAD_FOCUS=<root id>` (the inbox site) opens that thread as a thread link does.
    /// `SCREENSHOT_SESSION_ICONS=1` launches the tree's sessions from saved Agents with their icons
    /// (an emoji, symbols, and stored images served when `SCREENSHOT_ICON_IMAGE` names an image or a
    /// folder of them on this Mac); the plain sessions stay Pi's. `SCREENSHOT_ICON_SOURCE` decides
    /// whether that icon route answers at all: `cannot-answer` never does (a cold launch with no
    /// route to the server), and `fail-once` refuses each asset's first ask, as a phone whose route
    /// was not up yet does.
    private static var threadSessions: [Session] {
        if ProcessInfo.processInfo.environment["SCREENSHOT_THREAD_FIXTURE"] == "orchestrator" {
            return OrchestratorThreadFixture.sessions
        }
        let now = Date()
        let icons = ProcessInfo.processInfo.environment["SCREENSHOT_SESSION_ICONS"] == "1"
        func session(
            _ id: String, _ name: String, workspace: String = "oppi", parent: String? = nil,
            status: SessionStatus, minutesAgo: Double, cost: Double,
            agent: (id: String, icon: IconChoice)? = nil
        ) -> Session {
            var session = Session(
                id: id,
                workspaceId: workspace,
                workspaceName: workspace,
                name: name,
                status: status,
                createdAt: now.addingTimeInterval(-minutesAgo * 60),
                lastActivity: now.addingTimeInterval(-minutesAgo * 30),
                currentTurnStartedAt: status == .busy ? now.addingTimeInterval(-90) : nil,
                model: "anthropic/claude-opus-5-5",
                messageCount: 6,
                tokens: TokenUsage(input: 12_000, output: 2_400),
                cost: cost,
                parentSessionId: parent
            )
            if icons, let agent {
                session.launch = SessionLaunchMetadata(agentId: agent.id, agentIcon: agent.icon)
            }
            return session
        }
        let extraStopped = (Int(ProcessInfo.processInfo.environment["SCREENSHOT_THREAD_STOPPED_COUNT"] ?? "") ?? 0)
        let oldWorkers = (0..<extraStopped).map { index in
            session(
                "old-worker-\(index)", "Stopped worker \(index + 1)", parent: "thread-root",
                status: .stopped, minutesAgo: 1_600 + Double(index), cost: 0.05
            )
        }
        let fillerCount = Int(ProcessInfo.processInfo.environment["SCREENSHOT_LIST_FILLER"] ?? "") ?? 0
        let filler = (0..<fillerCount).map { index in
            session("filler-\(index)", "Filler session \(index + 1)", status: .ready, minutesAgo: 5 + Double(index), cost: 0.01)
        }
        let liveCount = Int(ProcessInfo.processInfo.environment["SCREENSHOT_THREAD_WORKING_COUNT"] ?? "") ?? 0
        let addedLiveWorkers = liveWorkers.prefix(liveCount).map { worker in
            var workerSession = session(
                worker.id, worker.name, parent: "thread-root", status: .busy, minutesAgo: 40, cost: worker.cost
            )
            // A context window, so the row's gauge shows a percentage the ticker moves.
            workerSession.contextTokens = worker.contextTokens
            workerSession.contextWindow = 100_000
            return workerSession
        }
        return filler + oldWorkers + addedLiveWorkers + [
            session(
                "thread-root", "Plan the router migration", status: .ready, minutesAgo: 60, cost: 1.42,
                agent: ("agent-nanny", .emoji("🧸"))
            ),
            session(
                "child-working", "Migrate the chat routes", parent: "thread-root",
                status: .busy, minutesAgo: 40, cost: 0.61,
                agent: ("agent-reviewer", .symbol("sparkles"))
            ),
            session(
                "child-done", "Audit the old routes", parent: "thread-root", status: .stopped, minutesAgo: 35, cost: 0.33,
                agent: ("agent-auditor", .symbol("checkmark.seal"))
            ),
            session(
                "grandchild", "Write the route table", parent: "child-done", status: .stopped, minutesAgo: 30, cost: 0.12,
                agent: ("agent-writer", .emoji("🧭"))
            ),
            // A child launched from plain Pi, so the indented rows show a Pi mark too.
            session(
                "child-kypu", "Check the kypu client", workspace: "kypu", parent: "thread-root", status: .ready,
                minutesAgo: 25, cost: 0.2
            ),
            session(
                "plain", "Fix the flaky upload test", status: .ready, minutesAgo: 10, cost: 0.18,
                agent: ("agent-designer", .image(assetId: imageIconAssetId))
            ),
            // Saved Agents whose icons are imported images, as the crew's and the
            // scheduled runs' are: a row that has never had their bytes draws the
            // person symbol until they arrive, and one that has draws them at once.
            session(
                "icon-house-check", "House check", status: .stopped, minutesAgo: 180, cost: 0.01,
                agent: ("agent-house", .image(assetId: imageIconAssetId2))
            ),
            session(
                "icon-mail-triage", "Twice-daily mail triage", status: .stopped, minutesAgo: 190, cost: 0.28,
                agent: ("agent-triage", .image(assetId: imageIconAssetId3))
            ),
            session(
                "icon-night-shift", "Night shift", status: .stopped, minutesAgo: 720, cost: 3.10,
                agent: ("agent-night", .image(assetId: imageIconAssetId4))
            ),
        ]
    }

    /// One working child `SCREENSHOT_THREAD_WORKING_COUNT` adds.
    struct LiveWorker {
        let id: String
        let name: String
        let cost: Double
        let contextTokens: Int
    }

    /// The working children `SCREENSHOT_THREAD_WORKING_COUNT` adds: one crew's workers, launched in
    /// the same millisecond the way a fan-out launch creates them, in the names the report used.
    static let liveWorkers = [
        LiveWorker(id: "live-worker-1", name: "worker-lada-decode-once", cost: 0.01, contextTokens: 31_000),
        LiveWorker(id: "live-worker-2", name: "worker-lada-coreml-detect", cost: 0.02, contextTokens: 33_000),
        LiveWorker(id: "live-worker-3", name: "worker-lada-mlx-batch", cost: 0.03, contextTokens: 35_000),
    ]

    /// The task streaming the added workers' activity; one per launch.
    private static var liveActivity: Task<Void, Never>?

    /// One worker's activity per tick, in turn, so the worker with the newest activity changes every
    /// time: a list that ordered Working rows by activity swapped two of them on every tick. The
    /// worker's cost and context percentage move with it, so a capture shows activity arriving.
    private static func startLiveActivity(on connection: ServerConnection) {
        liveActivity?.cancel()
        liveActivity = Task { @MainActor in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(650))
                guard !Task.isCancelled else { return }
                tick += 1
                let lit = liveWorkers[tick % liveWorkers.count].id
                var sessions = connection.sessionStore.sessions
                for index in sessions.indices where sessions[index].id == lit {
                    sessions[index].lastActivity = Date()
                    sessions[index].cost += 0.42
                    sessions[index].contextTokens = (sessions[index].contextTokens ?? 30_000) + 900
                    sessions[index].tokens = TokenUsage(
                        input: sessions[index].tokens.input + 900,
                        output: sessions[index].tokens.output + 120
                    )
                }
                connection.sessionStore.sessions = sessions
            }
        }
    }

    /// The stored images the fixture Agents' icons are (`IconChoice.image`). The ids are ones the
    /// model accepts: `ia_` and 43 URL-safe characters.
    private static let imageIconAssetId = "ia_" + String(repeating: "c", count: 43)
    private static let imageIconAssetId2 = "ia_" + String(repeating: "d", count: 43)
    private static let imageIconAssetId3 = "ia_" + String(repeating: "e", count: 43)
    private static let imageIconAssetId4 = "ia_" + String(repeating: "f", count: 43)

    private static let api: APIClient = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RouterModalSitesURLProtocol.self]
        return APIClient(
            baseURL: URL(string: "https://router-modal-sites.oppi") ?? URL(fileURLWithPath: "/"),
            token: "preview-token",
            configuration: config
        )
    }()

    private static func workspace(id: String, icon: String) -> Workspace {
        Workspace(
            id: id,
            name: id,
            description: nil,
            icon: .symbol(icon),
            systemPrompt: nil,
            hostMount: "~/workspace/\(id)",
            gitStatusEnabled: false,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }
}

/// `SCREENSHOT_THREAD_FIXTURE=orchestrator`: a crew five levels deep, as an orchestrator runs one. The
/// root has two working leads, each with working, idle, done, error, and stopped workers (the first lead's
/// working worker runs a sub-worker, which runs one of its own), plus a long tail
/// of stopped workers and reviewers across two workspaces; every session comes from a saved Agent
/// with its icon. The modal sites list it (open it with `SCREENSHOT_THREAD_FOCUS=orch`), and
/// `workspace-shell` lists it too.
enum OrchestratorThreadFixture {
    static var sessions: [Session] {
        let now = Date()
        let orchestrator: (id: String, icon: IconChoice) = ("agent-orchestrator", .emoji("🎛️"))
        let lead: (id: String, icon: IconChoice) = ("agent-lead", .emoji("🧭"))
        let worker: (id: String, icon: IconChoice) = ("agent-worker", .emoji("🛠️"))
        let reviewer: (id: String, icon: IconChoice) = ("agent-reviewer", .emoji("🔬"))
        func session(
            _ id: String, _ name: String, parent: String?, agent: (id: String, icon: IconChoice),
            status: SessionStatusKind, minutesAgo: Double, cost: Double, context: Double = 0,
            workspace: String = "oppi", model: String = "anthropic/claude-opus-5-5"
        ) -> Session {
            let lifecycle: SessionStatus = switch status {
            case .working: .busy
            case .stopped, .error: .stopped
            default: .ready
            }
            var session = Session(
                id: id,
                workspaceId: workspace,
                workspaceName: workspace,
                name: name,
                status: lifecycle,
                createdAt: now.addingTimeInterval(-minutesAgo * 60),
                lastActivity: now.addingTimeInterval(-minutesAgo * 20),
                currentTurnStartedAt: status == .working ? now.addingTimeInterval(-minutesAgo * 9) : nil,
                model: model,
                messageCount: 24,
                tokens: TokenUsage(input: 180_000, output: 22_000),
                cost: cost,
                parentSessionId: parent
            )
            session.launch = SessionLaunchMetadata(agentId: agent.id, agentIcon: agent.icon)
            if status == .idle {
                session.programStatus = ProgramStatus(state: .idle, since: now.addingTimeInterval(-minutesAgo * 20))
            }
            if status == .done {
                session.programStatus = ProgramStatus(state: .done, since: now.addingTimeInterval(-minutesAgo * 20))
                session.lastAgentReplyAt = now.addingTimeInterval(-minutesAgo * 20)
            }
            if status == .error {
                session.programStatus = ProgramStatus(
                    state: .error, message: "429 quota", since: now.addingTimeInterval(-minutesAgo * 20)
                )
            }
            if context > 0 {
                session.contextTokens = Int(context * 200_000)
                session.contextWindow = 200_000
            }
            return session
        }
        let workspaces = ["oppi", "kypu"]
        let tail = (0..<36).map { index in
            session(
                "orch-old-\(index)", index % 5 == 0 ? "review-pass-\(index + 1)" : "worker-sweep-\(index + 1)",
                parent: "orch", agent: index % 5 == 0 ? reviewer : worker, status: .stopped,
                minutesAgo: 300 + Double(index) * 7, cost: 0.4 + Double(index % 7) * 0.9,
                workspace: workspaces[index % workspaces.count]
            )
        }
        return tail + [
            session("orch", "Orchestrator", parent: nil, agent: orchestrator, status: .working,
                    minutesAgo: 600, cost: 48.20, context: 0.41),
            session("lead-cleanup", "lead-find-and-cleanup", parent: "orch", agent: lead, status: .working,
                    minutesAgo: 95, cost: 12.85, context: 0.62),
            session("w-dead-code", "worker-dead-code-sweep-server", parent: "lead-cleanup", agent: worker,
                    status: .working, minutesAgo: 40, cost: 3.41, context: 0.48),
            session("s-dead-ios", "worker-dead-code-sweep-ios", parent: "w-dead-code", agent: worker,
                    status: .working, minutesAgo: 22, cost: 1.36, context: 0.39),
            session("s-dead-ios-proof", "review-dead-code-ios-proof", parent: "s-dead-ios", agent: reviewer,
                    status: .done, minutesAgo: 14, cost: 0.74, context: 0.27),
            session("w-empty-states", "worker-find-empty-states", parent: "lead-cleanup", agent: worker,
                    status: .done, minutesAgo: 38, cost: 1.92, context: 0.71, workspace: "kypu"),
            session("w-find-idle", "worker-find-idle-routes", parent: "lead-cleanup", agent: worker,
                    status: .idle, minutesAgo: 36, cost: 0.61, context: 0.31),
            session("w-find-proof", "worker-find-everywhere-proof", parent: "lead-cleanup", agent: reviewer,
                    status: .stopped, minutesAgo: 30, cost: 2.37, context: 0.35),
            session("w-find-old", "worker-find-old-routes", parent: "lead-cleanup", agent: worker,
                    status: .stopped, minutesAgo: 44, cost: 0.51, context: 0.12),
            session("w-find-error", "worker-find-broken-links", parent: "lead-cleanup", agent: worker,
                    status: .error, minutesAgo: 33, cost: 0.72, context: 0.24),
            session("lead-release", "lead-release-65", parent: "orch", agent: lead, status: .working,
                    minutesAgo: 80, cost: 18.40, context: 0.83),
            session("w-notes", "worker-release-notes-65", parent: "lead-release", agent: worker,
                    status: .done, minutesAgo: 55, cost: 0.88, context: 0.22),
            session("w-review-fish", "worker-review-fish-live-voice", parent: "lead-release", agent: reviewer,
                    status: .working, minutesAgo: 25, cost: 4.10, context: 0.57),
            session("w-bump", "worker-bump-version-65", parent: "lead-release", agent: worker,
                    status: .stopped, minutesAgo: 12, cost: 0.64, context: 0.18),
        ]
    }
}

/// Answers models, worktrees, and Agents, and the session, workspace, and skill
/// lists when the site serves sessions; everything else is a 404. The catalog stars
/// Opus 5.5 as the server's default, so a plain Pi launch shows it; the two
/// fixture models are what the UI tests pick.
private final class RouterModalSitesURLProtocol: URLProtocol {
    private struct Sessions: Encodable { let sessions: [Session] }
    private struct Workspaces: Encodable { let workspaces: [Workspace] }
    private struct Models: Encodable { let models: [ModelInfo] }
    private struct Worktrees: Encodable { let worktrees: [WorkspaceWorktree] }
    private struct Agents: Encodable { let agents: [AgentDefinitionSummary] }
    /// The list answers by path, encoded on the main actor; requests load off it.
    private static let lists = Mutex<[String: Data]>([:])

    /// Nil `sessions` leaves the session and workspace lists unanswered.
    static func serveLists(sessions: [Session]?, workspaces: [Workspace]) {
        let encoder = JSONEncoder()
        var answers: [String: Data] = [:]
        if let sessions {
            answers["/sessions/recent"] = try? encoder.encode(Sessions(sessions: sessions))
            answers["/workspaces"] = try? encoder.encode(Workspaces(workspaces: workspaces))
            // The workspace catalog loads with the skills; either failing marks the sync failed.
            answers["/skills"] = Data(#"{"skills":[]}"#.utf8)
        }
        lists.withLock { $0 = answers }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "router-modal-sites.oppi"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let encoder = JSONEncoder()
        let path = request.url?.path ?? ""
        // The icon route as this device reaches it: a capture can cut it off, or
        // refuse each asset's first ask, to see what a row draws and whether it heals.
        if request.httpMethod == "GET", path.hasPrefix("/icon-assets/"), Self.iconSourceRefuses(path) {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let list = request.httpMethod == "GET" ? Self.lists.withLock { $0[path] } : nil
        let response: (data: Data, contentType: String)? = switch (request.httpMethod, path) {
        case ("GET", _) where list != nil:
            list.map { ($0, "application/json") }
        case ("GET", "/models"):
            (try? encoder.encode(Models(models: [
                ModelInfo(
                    id: "claude-opus-5-5", name: "Claude Opus 5.5", provider: "anthropic",
                    contextWindow: 1_000_000, isDefault: true
                ),
                ModelInfo(id: "fixture-swift", name: "Fixture Swift", provider: "fixture", contextWindow: 200_000),
                ModelInfo(id: "fixture-steady", name: "Fixture Steady", provider: "fixture", contextWindow: 200_000),
            ]))).map { ($0, "application/json") }
        // A stored icon's bytes, so a capture draws a real image icon: the images
        // `SCREENSHOT_ICON_IMAGE` names on this Mac, for the fixture Agents' assets.
        case ("GET", let path) where path.hasPrefix("/icon-assets/"):
            Self.storedIcon(forAssetId: String(path.dropFirst("/icon-assets/".count)))
                .map { ($0, "image/png") }
        case ("GET", "/workspaces/oppi/worktrees"):
            (try? encoder.encode(Worktrees(worktrees: [
                WorkspaceWorktree(id: WorkspaceWorktree.mainId, name: "oppi", path: "~/workspace/oppi", branch: "main", headSha: nil, isMain: true, isGitRepo: true, sessionCount: nil),
                WorkspaceWorktree(id: "router-fix", name: "router-fix", path: "~/workspace/oppi-router-fix", branch: "router-fix", headSha: nil, isMain: false, isGitRepo: true, sessionCount: nil),
            ]))).map { ($0, "application/json") }
        case ("GET", "/workspaces/oppi/git/status"):
            (try? encoder.encode(GitStatus(
                isGitRepo: true, branch: "main", headSha: "7b42c0d", ahead: 3, behind: 0,
                dirtyCount: 3, untrackedCount: 0, stagedCount: 0,
                files: [
                    GitFileStatus(status: " M", path: "clients/apple/Oppi/App/Router.swift", addedLines: 96, removedLines: 4),
                    GitFileStatus(status: " M", path: "server/src/routes/workspaces.ts", addedLines: 12, removedLines: 3),
                    GitFileStatus(status: " M", path: "docs/usage.md", addedLines: 5, removedLines: 1),
                ],
                totalFiles: 3, addedLines: 113, removedLines: 8, stashCount: 0,
                lastCommitMessage: "Route fixture", lastCommitDate: nil, recentCommits: []
            ))).map { ($0, "application/json") }
        case ("GET", "/pins") where ProcessInfo.processInfo.environment["SCREENSHOT_PIN_ORCH"] == "1":
            (Data(#"{"revision":1,"pins":[{"id":"pin_PreviewOrch","target":{"kind":"session","id":"orch"},"createdAt":1794384000000,"status":"ok"}]}"#.utf8), "application/json")
        case ("GET", "/agents"):
            (try? encoder.encode(Agents(agents: [
                AgentDefinitionSummary(
                    id: "reviewer", name: "Reviewer", icon: .defaultValue, description: nil,
                    status: .active, version: 1,
                    createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1), archivedAt: nil
                ),
            ]))).map { ($0, "application/json") }
        default:
            nil
        }
        guard let url = request.url,
              let http = HTTPURLResponse(
                  url: url,
                  statusCode: response == nil ? 404 : 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": response?.contentType ?? "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response?.data ?? Data(#"{"error":"Not found"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    /// `SCREENSHOT_ICON_SOURCE` decides whether the icon route answers: `cannot-answer`
    /// never does (a cold launch with no route to the server), and `fail-once` refuses
    /// each asset's first ask only, the shape of a fetch that could not happen at launch
    /// and passes when it is asked again.
    private static func iconSourceRefuses(_ path: String) -> Bool {
        switch ProcessInfo.processInfo.environment["SCREENSHOT_ICON_SOURCE"] {
        case "cannot-answer":
            return true
        case "fail-once":
            return refusedAssetPaths.withLock { $0.insert(path).inserted }
        default:
            return false
        }
    }

    /// The asks `fail-once` already refused, so only the first one fails.
    private static let refusedAssetPaths = Mutex<Set<String>>([])

    /// The icons the fixture Agents carry: the files under `SCREENSHOT_ICON_IMAGE`,
    /// which names one image or a folder whose files are handed out by asset id, so a
    /// capture draws each Agent's own artwork. Nil draws the Agent's symbol instead.
    private static func storedIcon(forAssetId assetId: String) -> Data? {
        guard let path = ProcessInfo.processInfo.environment["SCREENSHOT_ICON_IMAGE"] else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { return nil }
        guard isFolder.boolValue else { return FileManager.default.contents(atPath: path) }
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
        guard !files.isEmpty else { return nil }
        // One asset draws the same file on every launch of the capture.
        let index = assetId.utf8.reduce(0) { ($0 + Int($1)) % files.count }
        return FileManager.default.contents(atPath: path + "/" + files[index])
    }

    override func stopLoading() {}
}
#endif
