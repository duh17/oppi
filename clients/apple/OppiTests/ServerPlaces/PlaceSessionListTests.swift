import Foundation
import Testing
import UIKit
@testable import Oppi

/// What a server that keeps its sessions in places changes in the app's own session lists: its marks,
/// one list, its words, and no entry it doesn't serve.
@Suite("Session lists of a server with places", .serialized)
@MainActor
struct PlaceSessionListTests {
    private static let serverId = "sha256:place-lists"

    private static func json(_ id: String, at: Int, status: String = "ready", _ mark: String) -> String {
        #"{"id":"\#(id)","workspaceId":"w","workspaceName":"Website","name":"\#(id)","status":"\#(status)","createdAt":1000,"#
            + #""lastActivity":\#(at),"lastAgentReplyAt":\#(at),"messageCount":1,"tokens":{"input":0,"output":0},"cost":0\#(mark)}"#
    }

    private static func session(_ id: String, at: Int = 1000, status: String = "ready", _ mark: String) throws -> Session {
        try JSONDecoder().decode(SessionSummary.self, from: Data(json(id, at: at, status: status, mark).utf8)).session
    }

    // MARK: The mark

    @Test("The server's mark stands over what this device was asked and has seen", arguments: [
        (#","mark":"needs_you""#, SessionStatusKind.question),
        (#","mark":"failed","reason":"No credit""#, .error),
        (#","mark":"working""#, .working),
        (#","mark":"unread""#, .done),
        (#","mark":null"#, .idle),
    ])
    func theMarkDecides(_ mark: String, _ kind: SessionStatusKind) throws {
        let session = try Self.session("s", mark)
        // Asked here, answered on another device; and seen here or never.
        #expect(SessionStatusKind.resolve(session: session, pendingAskCount: 1, seenAt: nil) == kind)
        #expect(SessionStatusKind.resolve(session: session, pendingAskCount: 0, seenAt: .distantFuture) == kind)
        // The cached list says the same after a relaunch.
        let kept = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        #expect(kept.standing == session.standing)
    }

    @Test("Without a mark, or with one from a newer server, the app goes by what it knows")
    func withoutAMark() throws {
        for mark in ["", #","mark":"dreaming""#] {
            let session = try Self.session("s", mark)
            #expect(session.standing == nil)
            #expect(SessionStatusKind.resolve(session: session, pendingAskCount: 1, seenAt: nil) == .question)
        }
    }

    @Test("A run that just started outranks the mark from before it, but not a question")
    func aRunUnderWay() throws {
        #expect(SessionStatusKind.resolve(session: try Self.session("s", status: "busy", #","mark":"failed""#), seenAt: nil) == .working)
        #expect(SessionStatusKind.resolve(session: try Self.session("s", status: "busy", #","mark":"needs_you""#), seenAt: nil) == .question)
    }

    @Test("A session event changes the mark of a row that this device touched later")
    func anEventChangesTheMark() throws {
        let store = SessionStore()
        store.upsertManySummaries([try JSONDecoder().decode(SessionSummary.self, from: Data(Self.json("s", at: 5000, #","mark":"needs_you""#).utf8))])
        let read = try JSONDecoder().decode(SessionSummary.self, from: Data(Self.json("s", at: 1000, #","mark":null"#).utf8))
        store.applySummary(read)
        #expect(store.listProjectionSessions.first?.standing == SessionStanding(mark: nil))
    }

    // MARK: The list

    @Test("One list: what has a mark first, each part by what was used last")
    func order() throws {
        let sessions = [
            try Self.session("old", at: 1000, #","mark":null"#), try Self.session("unread", at: 2000, #","mark":"unread""#),
            try Self.session("new", at: 9000, #","mark":null"#), try Self.session("waits", at: 3000, #","mark":"needs_you""#),
        ]
        #expect(SessionInboxGrouping.marked(sessions) { $0 }.map(\.id) == ["waits", "unread", "new", "old"])
    }

    @Test("A failed row says why; a waiting one says it by its mark alone")
    func reasons() throws {
        let failed = SessionRowPresentationBuilder.make(session: try Self.session("s", #","mark":"failed","reason":"No credit""#))
        #expect(failed.attentionText == "No credit")
        let waiting = SessionRowPresentationBuilder.make(session: try Self.session("s", #","mark":"needs_you""#), pendingAskCount: 1)
        #expect(waiting.attentionText == nil)
    }

    private static func labels(in view: UIView) -> [String] {
        guard !view.isHidden, view.alpha > 0 else { return [] }
        return ((view as? UILabel)?.text.map { [$0] } ?? []) + view.subviews.flatMap(labels)
    }

    private func root() async throws -> (AppRootEnvironment, ServerConnection) {
        let root = try await makeTestAppRoot(readyServerId: Self.serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: Self.serverId))
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.places = .init(version: 2)
        connection.serverCapabilities?.surfaces = try JSONDecoder().decode(ServerInfo.ServerSurfacesCapability.self, from: Data(#"""
        {"version":1,"agents":false,"extensions":false,"pairingApprovals":true,"git":false,"serverSettings":false,"files":false,"sessionOutline":false}
        """#.utf8))
        return (root, connection)
    }

    @Test("All Sessions says the server's marks in one list, and offers no files the server has not")
    func allSessions() async throws {
        let scope = TestURLProtocol.routeScope { try mockJSONResponse(status: 404, json: "{}", for: $0) }
        defer { scope.end() }
        let (root, connection) = try await root()
        connection.sessionStore.upsertManySummaries(try [
            Self.json("Calm", at: 4000, #","mark":null"#), Self.json("Asks", at: 3000, #","mark":"needs_you""#),
            Self.json("Broke", at: 2000, #","mark":"failed","reason":"No credit""#), Self.json("Fresh", at: 1000, #","mark":"unread""#),
        ].map { try JSONDecoder().decode(SessionSummary.self, from: Data($0.utf8)) })
        let list = SessionInboxViewController(root: root)
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        window.rootViewController = UINavigationController(rootViewController: list)
        window.makeKeyAndVisible()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            return Self.labels(in: list.view).contains("Unread")
        })
        let shown = Self.labels(in: list.view)
        for word in ["Sessions", "Needs you", "Failed", "No credit", "Unread"] { #expect(shown.contains(word), "\(word)") }
        for word in ["Your Turn", "Idle", "Done", "Question", "Error"] { #expect(!shown.contains(word), "\(word)") }
        #expect(list.toolbarItems?.contains { $0.accessibilityIdentifier == "workspace.files.open" } == false)

        // The server's own flags bring them back.
        connection.serverCapabilities?.surfaces = nil
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            list.toolbarItems?.contains { $0.accessibilityIdentifier == "workspace.files.open" } == true
        })
    }

    @Test("A chat offers Files, Git and Outline only where the server serves them")
    func chatEntries() async throws {
        let (_, connection) = try await root()
        #expect(!connection.offersFiles && !connection.offersGit && !connection.offersSessionOutline)
        connection.serverCapabilities?.surfaces = nil
        #expect(connection.offersFiles && connection.offersGit && connection.offersSessionOutline)
        let bare = ChatBarItems.availableActions(
            hasWorkspace: true, servesFiles: false, gitAvailable: false, showsOutline: false, hasTerminalFolder: false
        )
        #expect(bare == [.context])
    }

    // MARK: New Project

    @Test("New Project asks for a name and its folder, and says so over the form when the server can't make one")
    func newProject() async throws {
        let scope = TestURLProtocol.routeScope { try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: $0) }
        defer { scope.end() }
        let (root, _) = try await root()
        let server = try #require(root.coordinator.serverStore.server(for: Self.serverId))
        let screen = WorkspaceCreateViewController(root: root, server: server)
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.makeKeyAndVisible()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            return screen.title == "Pick a Folder"
        })
        #expect(!screen.sections().flatMap(\.items).contains { [.blank, .createWithOppi].contains($0) })
        screen.model.selectManual()
        screen.model.name = "Seed library"
        #expect(!screen.model.canCreate, "a project works in a folder")
        screen.model.selectProject(HostDirectory(
            path: "~/projects/seeds", name: "Seed library", isGitRepo: false, gitRemote: nil, hasAgentsMd: false, projectType: nil, language: nil
        ))
        #expect(screen.sections().map(\.id) == [.name, .folder, .submit])
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { screen.title == "New Project" })
        let create = try #require(screen.navigationItem.rightBarButtonItems?.first?.primaryAction)
        create.performWithSender(nil, target: nil)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { screen.presentedViewController is UIAlertController })
        let alert = try #require(screen.presentedViewController as? UIAlertController)
        #expect(alert.title == "Not Created")
        #expect(alert.message == "\(server.name) can’t make projects from the app. Make this one on your computer.")
        #expect(screen.model.name == "Seed library")
    }

    // MARK: A server that is gone

    @Test("A send whose server never said its models says the server isn't answering, not to choose a model")
    func sendWithoutTheServer() async throws {
        let scope = TestURLProtocol.routeScope { _ in throw URLError(.cannotConnectToHost) }
        defer { scope.end() }
        let (root, connection) = try await root()
        connection.chatState.modelsCacheReady = false
        connection.chatState.cachedModels = []
        let screen = UIViewController()
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        window.rootViewController = screen
        window.makeKeyAndVisible()
        let sent = await AISharingConsentPrompt.requestModelSharing(
            modelId: nil, serverId: Self.serverId, connection: connection, from: screen
        )
        #expect(!sent)
        let message = (screen.presentedViewController as? UIAlertController)?.message ?? ""
        #expect(message.contains("answering"), "\(message)")
        _ = root
    }

    @Test("A chat saves a model or thinking level as the server's default only where the server has such a setting")
    func savesDefaults() async throws {
        let (root, connection) = try await root()
        connection.sessionStore.upsert(makeTestSession(id: "s", workspaceId: "w"))
        let chat = ChatViewController(sessionId: "s", connection: connection, navigation: SceneNavigation(), historyPort: FakeChatSessionHistory())
        #expect(!chat.canPersistSessionDefaults)
        connection.serverCapabilities?.surfaces = nil
        #expect(chat.canPersistSessionDefaults, "any other server does")
        _ = root
    }

    @Test("Before it says what it serves, a server known to have places offers no Files, Git, Outline, Agents, Extensions or Server Settings, and marks no session durable")
    func beforeCapabilities() async throws {
        let (_, connection) = try await root()
        connection.serverCapabilities = nil
        #expect(
            connection.offersFiles && connection.offersGit && connection.offersSessionOutline
                && connection.offersAgents && connection.offersExtensions && connection.offersServerSettings,
            "any other server does"
        )
        var durable = makeTestSession(id: "s", workspaceId: "w")
        durable.engine = .durable
        #expect(connection.showsDurableMark(for: durable))
        connection.sessionStore.upsertManySummaries([try JSONDecoder().decode(SessionSummary.self, from: Data(Self.json("s", at: 1, #","mark":null"#).utf8))])
        #expect(!connection.offersFiles && !connection.offersGit && !connection.offersSessionOutline)
        #expect(!connection.showsDurableMark(for: durable))
        #expect(!connection.offersAgents && !connection.offersExtensions && !connection.offersServerSettings)
    }
}
