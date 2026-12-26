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

    /// A subagent is a row of its own only on a server without places, folded under its lead there.
    @Test("All Sessions draws no thread on a server with places, and Session Rows offers nothing for one", arguments: [true, false])
    func threads(hasPlaces: Bool) async throws {
        let scope = TestURLProtocol.routeScope { try mockJSONResponse(status: 404, json: "{}", for: $0) }
        defer { scope.end() }
        let (root, connection) = try await root()
        if !hasPlaces { connection.serverCapabilities?.places = nil }
        let mark = hasPlaces ? #","mark":"working""# : ""
        for more in [mark, mark + #","parentSessionId":"Lead""#] {
            connection.sessionStore.upsert(try Self.session(more == mark ? "Lead" : "Lead.2", at: 4000, status: "busy", more))
        }
        let list = SessionInboxViewController(root: root)
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        window.rootViewController = UINavigationController(rootViewController: list)
        window.makeKeyAndVisible()
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            return Self.labels(in: list.view).contains("Lead")
        })
        func strips(in view: UIView) -> Int {
            (view is SessionThreadStripView && !view.isHidden ? 1 : 0) + view.subviews.map(strips).reduce(0, +)
        }
        #expect(strips(in: list.view) == (hasPlaces ? 0 : 1))
        #expect(!Self.labels(in: list.view).contains("Lead.2"))

        let settings = SessionRowDisplayEditorViewController(root: root)
        #expect(settings.sections().contains { $0.id == .thread } == !hasPlaces)
    }

    /// The whole way: opened before, archived in the list, found by a word said in it, tapped.
    @Test("An archived chat opened from its search hit has the name the hit gave it")
    func anArchivedChatFoundBySearchKeepsItsName() async throws {
        let archived = String(decoding: try JSONEncoder().encode(
            makeTestSession(id: "s-plan", workspaceId: "w", name: "Fence plan · Archived")
        ), as: UTF8.self)
        let scope = TestURLProtocol.routeScope { request in
            guard request.url?.path == "/sessions/search" else { return try mockJSONResponse(status: 404, json: "{}", for: request) }
            let hit = #"{"sessionId":"s-plan","workspaceId":"w","title":"Fence plan","snippet":"the walnut posts","rank":1,"session":\#(archived)}"#
            return try mockJSONResponse(status: 200, json: #"{"query":"walnut","totalResults":1,"results":[\#(hit)]}"#, for: request)
        }
        defer { scope.end() }
        let (root, connection) = try await root()
        connection.sessionStore.upsert(makeTestSession(id: "s-plan", workspaceId: "w", name: "Fence plan"))
        connection.sessionStore.remove(id: "s-plan")
        let list = SessionInboxViewController(root: root)
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        window.rootViewController = UINavigationController(rootViewController: list)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        root.navigation.setSearch(
            .init(searchText: "walnut", isSearchPresented: true),
            of: SessionListSearchKey(pane: root.navigation.panes.mainLeafID, workspaceId: nil)
        )
        func rows(in view: UIView) -> UICollectionView? {
            (view as? UICollectionView) ?? view.subviews.lazy.compactMap { rows(in: $0) }.first
        }
        func hit() -> UICollectionViewCell? {
            rows(in: list.view)?.visibleCells.first { Self.labels(in: $0).contains("Fence plan · Archived") }
        }
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            list.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return hit() != nil
        })
        let collection = try #require(rows(in: list.view))
        let path = try #require(hit().flatMap(collection.indexPath(for:)))
        collection.delegate?.collectionView?(collection, didSelectItemAt: path)

        let chat = ChatViewController(
            sessionId: "s-plan", connection: connection, navigation: SceneNavigation(), historyPort: FakeChatSessionHistory()
        )
        #expect(chat.sessionDisplayName == "Fence plan · Archived")
        #expect(connection.sessionStore.listProjectionSessions.isEmpty, "the archived chat stays out of the lists")
    }

    /// A bar turns an item it has no room for into a "…" that opens nothing.
    @Test("The server switcher stays in the bar beside All Sessions, whatever the server's name and state", arguments: [
        ("Mac-Studio", CGFloat(375), false), ("Mac-Studio", 402, false),
        ("A computer with a rather long name", 402, false),
        ("Mac-Studio", 375, true), ("Mac-Studio", 402, true),
    ])
    func theSwitcherFitsTheBar(name: String, width: CGFloat, hasLargestText: Bool) async throws {
        let server = try #require(PairedServer(from: ServerCredentials(
            host: "switcher.invalid", port: 7749, token: "sk_test", name: name, serverFingerprint: "sha256:switcher"
        )))
        let root = makeTestAppRoot()
        root.coordinator.serverStore.replaceServersForPreview([server])
        #expect(root.navigation.chooseServer(server.id, coordinator: root.coordinator))
        let connection = try #require(root.coordinator.connection(for: server.id))
        connection.attemptIsPlanned = { true }
        #expect(HostSwitcherBadgeState.make(for: server, coordinator: root.coordinator) == .connecting)
        let list = SessionInboxViewController(root: root)
        let window = makeSceneWindow()
        defer { hideTestWindow(window) }
        window.frame = CGRect(x: 0, y: 0, width: width, height: 800)
        window.traitOverrides.preferredContentSizeCategory = hasLargestText ? .accessibilityExtraExtraExtraLarge : .large
        let stack = UINavigationController(rootViewController: list)
        window.rootViewController = stack
        // As on the phone, whose stack puts the sidebar button first.
        list.navigationItem.setMainPaneSidebarItem(MainPaneSidebarItem {})
        window.makeKeyAndVisible()
        func pill(in view: UIView) -> UIView? {
            (view as? ServerSwitcherPillButton) ?? view.subviews.lazy.compactMap { pill(in: $0) }.first
        }
        func title(in view: UIView) -> UIView? {
            view.accessibilityIdentifier == "workspace.inbox.title" ? view : view.subviews.lazy.compactMap { title(in: $0) }.first
        }
        // The bar drops an item only once it has laid the others out.
        for _ in 0..<10 {
            list.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        let shown = pill(in: stack.navigationBar)
        let frame = shown.map { $0.convert($0.bounds, to: window) } ?? .zero
        #expect(
            shown?.window != nil && frame.width >= 44 && frame.minX >= 0 && frame.maxX <= width,
            "the bar dropped the switcher: \(frame) in \(window.bounds.width)"
        )
        #expect(title(in: stack.navigationBar)?.window != nil, "the bar dropped the title")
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
