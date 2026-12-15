#if DEBUG
import UIKit

/// Production All Sessions chrome in the real workspace shell, with in-memory
/// sessions so the rail can be captured without a paired server
/// (`SCREENSHOT_SCREEN=workspace-shell`; the router's navigation smoke test
/// drives it). `SCREENSHOT_ORIENTATION` poses the Duo. With
/// `SCREENSHOT_LIVE_STREAMS=1` and `SCREENSHOT_FEATURES_ON=liveStreams`, two of
/// the server's streams are live (`LiveStreamsFixtureURLProtocol`), so the
/// switcher wears its live indicator. `SCREENSHOT_THREAD_FIXTURE=orchestrator` lists the orchestrator's
/// crew instead (`OrchestratorThreadFixture`), so a change made in the shell's own
/// Settings shows on its thread rows in the same run.
final class WorkspaceShellPreviewController: PreviewRootController {
    init() {
        let root = AppRootEnvironment.preview(coordinator: Self.makeCoordinator())
        // A paired shell, as the window shows it, so the keyboard commands and
        // Quick Session (which `AppRootViewController` hosts) work here.
        root.navigation.app.revealPairedServerShell()
        super.init(root: root, themeStore: root.themeStore, content: QuickSessionOverShellController(root: root))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The SwiftUI preview posed the scene in `.onAppear`.
        ScreenshotPreviewOrientation.applyRequested()
    }

    private static let server = pairedServer()
    /// A second paired server, never connected: the switcher menu shows each
    /// server's own badge beside the one it is on.
    private static let otherServer = pairedServer(
        name: "mac-mini",
        host: "mac-mini.invalid",
        fingerprint: "sha256:rail-inbox-preview-mini",
        badge: .macMini,
        sortOrder: 1
    )
    private static let workspace = Workspace(
        id: "oppi",
        name: "oppi",
        description: "Preview workspace",
        icon: .symbol("iphone.and.arrow.forward"),
        systemPrompt: nil,
        hostMount: "~/workspace/oppi",
        gitStatusEnabled: false,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
    )

    private static func makeCoordinator() -> ConnectionCoordinator {
        // Loaded from memory, never written to the Keychain, so Server Settings' Remove
        // Server removes a pairing here as it does in the app.
        let serverStore = ServerStore(
            loadServers: { .init(records: [server, otherServer], unreadableIds: []) },
            saveServer: { _, _ in }
        )
        serverStore.load()
        let coordinator = ConnectionCoordinator(serverStore: serverStore)
        // Sampling on, so the host pill offers Server Metrics beside Usage (its route smoke).
        let connection = coordinator.activatePreviewServer(server, apiClient: liveStreamsClient(), serverMenu: [
            PluginScreenSidebarEntry(
                id: "oppi.usage", title: "Usage", icon: "chart.bar", order: 80, scopes: ["server"], at: "serverMenu"
            ),
            PluginScreenSidebarEntry(
                id: "oppi.server-metrics", title: "Server Metrics", icon: "gauge.with.dots.needle.50percent",
                order: 90, scopes: ["server"], at: "serverMenu"
            ),
        ])
        connection.workspaceStore.upsert(workspace, serverId: server.id)
        connection.sessionStore.switchServer(to: server.id)
        if ProcessInfo.processInfo.environment["SCREENSHOT_THREAD_FIXTURE"] == "orchestrator" {
            connection.sessionStore.sessions = OrchestratorThreadFixture.sessions
            return coordinator
        }
        connection.sessionStore.sessions = [
            session(id: "rail-1", name: "Fill the Duo side rail", status: .busy, minutesAgo: 2),
            session(id: "rail-2", name: "Keep Message on the phone bar", status: .ready, minutesAgo: 18),
            // A third section, Stopped · Today: the list's headers are the screen's own.
            session(id: "rail-3", name: "Wire the sidebar toggle", status: .stopped, minutesAgo: 25),
            // Your Turn: a saved Agent's session that ended unseen, so the row
            // draws its attention dot and its icon plays its burst as the list
            // appears, then rests on its first frame.
            session(
                id: "rail-4",
                name: "Ask before I ship the rail",
                status: .ready,
                minutesAgo: 1,
                agent: ("agent-rail-reviewer", .symbol("sparkles", effect: .bounce))
            ),
        ]
        return coordinator
    }

    /// A client whose stream list and Stop the fixture answers, for `SCREENSHOT_LIVE_STREAMS=1`;
    /// every other request goes out as without it, to the server's unreachable host.
    private static func liveStreamsClient() -> APIClient? {
        guard ProcessInfo.processInfo.environment["SCREENSHOT_LIVE_STREAMS"] == "1" else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LiveStreamsFixtureURLProtocol.self] + (configuration.protocolClasses ?? [])
        return APIClient(
            baseURL: URL(string: "https://mac-studio.invalid:7749") ?? URL(fileURLWithPath: "/"),
            token: "sk_preview",
            configuration: configuration
        )
    }

    private static func pairedServer(
        name: String = "mac-studio",
        host: String = "mac-studio.invalid",
        fingerprint: String = "sha256:rail-inbox-preview",
        badge: ServerBadgeIcon? = nil,
        sortOrder: Int = 0
    ) -> PairedServer {
        let leaf = "\(fingerprint)-leaf"
        guard var server = PairedServer(from: ServerCredentials(
            host: host,
            port: 7749,
            token: "sk_preview",
            name: name,
            scheme: .https,
            serverFingerprint: fingerprint,
            tlsCertFingerprint: leaf
        ), sortOrder: sortOrder) else {
            preconditionFailure("rail inbox preview server")
        }
        server.badgeIcon = badge
        return server
    }

    /// `agent` launches the session from a saved Agent with that icon, and the
    /// session ends unseen, as one does when the person has not opened it yet:
    /// the preview's seen ledger starts at launch, so the outcome dates from
    /// just after it.
    private static func session(
        id: String,
        name: String,
        status: SessionStatus,
        minutesAgo: Double,
        agent: (id: String, icon: IconChoice)? = nil
    ) -> Session {
        let lastActivity = Date().addingTimeInterval(-minutesAgo * 60)
        var session = Session(
            id: id,
            workspaceId: workspace.id,
            workspaceName: workspace.name,
            name: name,
            status: status,
            createdAt: lastActivity.addingTimeInterval(-600),
            lastActivity: lastActivity,
            model: "anthropic/claude-opus-5-5",
            messageCount: 4,
            tokens: TokenUsage(input: 8_000, output: 1_200),
            cost: 0.18
        )
        if let agent {
            session.launch = SessionLaunchMetadata(agentId: agent.id, agentIcon: agent.icon)
            session.programStatus = ProgramStatus(state: .done, since: Date(timeIntervalSinceNow: 1))
        }
        return session
    }
}

/// The preview server's live streams: `browser`, a plugin's in a session that runs an Agent,
/// and `sim`, the owner's stream a session's publish took, are live; `desk` is not. A Stop
/// (`POST …/pause`) stops the stream, so the next read lists it stopped.
final class LiveStreamsFixtureURLProtocol: URLProtocol {
    nonisolated(unsafe) private static var paused: Set<String> = []

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.path.hasPrefix(LiveStreamWire.pathPrefix) == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        var stream: [String: Any]?
        if request.httpMethod == "POST", path.hasSuffix("/pause") {
            let name = path.dropLast("/pause".count).split(separator: "/").last.map(String.init) ?? ""
            Self.paused.insert(name)
            stream = Self.streams().first { $0["name"] as? String == name }
        }
        let body: [String: Any] = stream.map { ["stream": $0] } ?? ["streams": Self.streams()]
        let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        if let url = request.url,
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func streams() -> [[String: Any]] {
        let research: [String: Any] = [
            "kind": "plugin",
            "sessionId": "rail-4",
            "sessionName": "Ask before I ship the rail",
            "agentName": "Reviewer",
        ]
        let simulatorQA: [String: Any] = ["kind": "session", "sessionId": "rail-1", "sessionName": "Fill the Duo side rail"]
        func state(_ name: String, live: Bool, origin: [String: Any], publisher: [String: Any]?) -> [String: Any] {
            let stopped = paused.contains(name)
            var stream: [String: Any] = ["name": name, "live": live && !stopped, "paused": stopped, "viewers": 1, "origin": origin]
            if live, !stopped, let publisher { stream["publisher"] = publisher }
            return stream
        }
        return [
            state("browser", live: true, origin: research, publisher: research),
            state("sim", live: true, origin: ["kind": "owner"], publisher: simulatorQA),
            state("desk", live: false, origin: ["kind": "owner"], publisher: nil),
        ]
    }
}
#endif
