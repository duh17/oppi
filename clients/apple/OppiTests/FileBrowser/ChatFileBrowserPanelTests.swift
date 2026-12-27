import Foundation
import os
import Testing
import UIKit
@testable import Oppi

@Suite("Chat file browser panel")
struct ChatFileBrowserPanelTests {
    @Test func fileBrowserColumnStaysOnRegularWidthInEitherOrientation() {
        #expect(
            FileBrowserColumnPolicy.showsColumn(layoutMode: .adaptive, horizontalSizeClass: .regular)
        )
        #expect(
            FileBrowserColumnPolicy.showsColumn(layoutMode: .adaptive, horizontalSizeClass: .compact) == false
        )
        #expect(
            FileBrowserColumnPolicy.showsColumn(layoutMode: .compactOnly, horizontalSizeClass: .regular) == false
        )
    }

    @MainActor
    @Test func panelReaderUsesTheSessionCheckoutAndServer() throws {
        let inputs = ChatFilePanelInputs(
            sessionId: "session-1",
            workspaceId: "workspace-1",
            serverId: "server-1",
            worktreeId: "wt-agent",
            reviewCommentSelectionScope: nil,
            connection: ServerConnection(),
            fileIndexStore: FileIndexStore(),
            navigation: SceneNavigation()
        )
        let root = makeTestAppRoot()

        // A tapped file pushes the full reader (own chrome and Edit) on the session checkout.
        let reader = try #require(
            ChatFilePanelViewController.debugBrowserForTesting(root: root, inputs: inputs, workspaceId: "workspace-1")
                .debugPushedReaderForTesting(path: "docs/notes.md", name: "notes.md", size: nil)
        )
        #expect(reader.worktreeId == "wt-agent")
        #expect(reader.serverId == "server-1")
        #expect(reader.source == .workspaceFile)
        #expect(reader.chromeMode == .pushed)
    }

    @MainActor
    @Test func panelUsesSessionFolderOnPlacesServerAndSubagentChatIds() throws {
        let connection = ServerConnection()
        connection.serverCapabilities = ServerInfo.Capabilities(
            sessionStream: nil,
            dictationStream: nil,
            appEventStream: nil,
            surfaces: .init(
                version: 1, agents: false, extensions: false, pairingApprovals: true,
                git: false, serverSettings: false, files: true, hostFiles: false
            ),
            places: .init(version: 2)
        )
        let inputs = ChatFilePanelInputs(
            sessionId: "sess-1.3",
            workspaceId: "project-1",
            serverId: "server-roam",
            worktreeId: nil,
            reviewCommentSelectionScope: nil,
            connection: connection,
            fileIndexStore: FileIndexStore(),
            navigation: SceneNavigation()
        )
        let root = makeTestAppRoot()
        let reader = try #require(
            ChatFilePanelViewController.debugBrowserForTesting(root: root, inputs: inputs, workspaceId: "project-1")
                .debugPushedReaderForTesting(path: "src/app.ts", name: "app.ts", size: nil)
        )
        #expect(reader.source == .sessionFile(sessionId: "sess-1.3"))
        #expect(reader.worktreeId == nil)
        #expect(reader.serverId == "server-roam")
        #expect(FileBrowserDirectoryRequest.make(
            scope: .session(workspaceId: "project-1", sessionId: "sess-1.3"),
            path: "src/"
        ) == .session(workspaceId: "project-1", sessionId: "sess-1.3", path: "src/"))
    }

    private nonisolated static func makeSessionFolderRouteHandler(
        requestedURLs: OSAllocatedUnfairLock<[URL]>
    ) -> TestURLProtocol.Handler {
        { req in
            if let url = req.url {
                requestedURLs.withLock { $0.append(url) }
            }
            if req.url?.path.contains("/workspaces/proj-1/contents") == true,
               URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "sessionId" && $0.value == "sess-moved" }) == true {
                return try mockJSONResponse(
                    status: 200,
                    json: #"{"path":"src/","entries":[{"name":"app.ts","type":"file","size":42,"modifiedAt":1000}],"truncated":false,"next":null}"#,
                    for: req
                )
            }
            return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: req)
        }
    }

    @MainActor
    @Test func relativeChatLinkResolvesAgainstSessionFolderOnPlacesServer() async throws {
        let serverId = "sha256:roam-links"
        let requestedURLs = OSAllocatedUnfairLock<[URL]>(initialState: [])
        let scope = TestURLProtocol.routeScope(Self.makeSessionFolderRouteHandler(requestedURLs: requestedURLs))
        defer { scope.end() }

        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient())
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.serverCapabilities = ServerInfo.Capabilities(
            sessionStream: nil,
            dictationStream: nil,
            appEventStream: nil,
            surfaces: .init(
                version: 1, agents: false, extensions: false, pairingApprovals: true,
                git: false, serverSettings: false, files: true, hostFiles: false
            ),
            places: .init(version: 2)
        )
        // Intentionally empty workspaceStore.workspaces (Project Tree mode doesn't require workspaceStore).
        connection.workspaceStore.workspaces = []

        let ref = ResourceReference(
            target: "src/app.ts",
            sourceServerID: serverId,
            workspaceID: "proj-1",
            sourceSessionID: "sess-moved",
            fileCandidatePath: "src/app.ts",
            kind: .workspaceFile
        )
        let lookup = try await root.opener.currentWorkspaceFileMatches(for: ref)
        guard case .complete(let matches) = lookup,
              case .workspaceFile(let matched)? = matches.first else {
            Issue.record("Expected session-scoped file match, got \(lookup)")
            return
        }
        #expect(matched.sessionID == "sess-moved")
        #expect(matched.path == "src/app.ts")
        let target = AppOpener.linkedFileTarget(matched, reference: ref)
        #expect(target.kind == WorkspaceLinkedFileKind.sessionFile(path: "src/app.ts", fileName: "app.ts", sessionId: "sess-moved"))
        #expect(requestedURLs.withLock { $0.contains { $0.absoluteString.contains("sessionId=sess-moved") } })

        // Host file references are refused when hostFiles=false (no /files/current?origin=host request).
        let hostRef = ResourceReference(
            target: "~/secret.txt",
            sourceServerID: serverId,
            workspaceID: "proj-1",
            sourceSessionID: "sess-moved",
            fileCandidatePath: "~/secret.txt",
            kind: .hostFile
        )
        let hostLookup = await root.opener.currentHostFileMatches(for: hostRef)
        guard case .complete(let hostMatches) = hostLookup else {
            Issue.record("Expected empty host matches when hostFiles=false, got \(hostLookup)")
            return
        }
        #expect(hostMatches.isEmpty)
    }

    @Test func checkoutSubtitleNamesWorktreeOrWarnsWhenChatIsOnOne() {
        #expect(FileBrowserContentRenderingPolicy.checkoutSubtitle(
            source: .workspaceFile, worktreeId: "wt-agent", sessionWorktreeId: "wt-agent"
        ) == "Worktree wt-agent")
        #expect(FileBrowserContentRenderingPolicy.checkoutSubtitle(
            source: .workspaceFile, worktreeId: nil, sessionWorktreeId: "wt-agent"
        ) == "Main checkout")
        #expect(FileBrowserContentRenderingPolicy.checkoutSubtitle(
            source: .workspaceFile, worktreeId: nil, sessionWorktreeId: nil
        ) == nil)
        #expect(FileBrowserContentRenderingPolicy.checkoutSubtitle(
            source: .hostFile, worktreeId: "wt-agent", sessionWorktreeId: nil
        ) == nil)
    }

    // MARK: Restored chat

    private static let restoredListing = #"{"path":"","entries":[{"name":"notes.md","type":"file","size":12,"modifiedAt":1000}],"truncated":false}"#

    /// A chat built by restore before the app has connected its server: the
    /// route creates it from the connection while the connection has no API
    /// client yet. Opening Files shows why it is empty; the client's arrival
    /// makes the chat and its open panel use it without reopening either.
    @MainActor
    @Test func restoredChatFilesPanelLoadsWhenConnectionArrivesLater() async throws {
        let requests = ChatFilePanelRequestCounter()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path.hasPrefix("/workspaces/ws-1/contents") == true else { return nil }
            requests.increment()
            return try mockJSONResponse(json: Self.restoredListing, for: request)
        })
        defer { routes.end() }

        let (chat, connection, panel, window) = try makeRestoredChatPanel()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }
        #expect(chat.apiClient == nil, "restore builds the chat before its server has a client")

        let showedFailure = await waitForMainActorCondition(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            let labels = panelLabels(in: panel.view)
            return labels.contains("Unable to Load") && labels.contains("Not connected")
        }
        #expect(showedFailure, "a panel without a client says why it has nothing")
        #expect(requests.value == 0)

        let client = makeTestURLProtocolClient(host: "restored.test")
        connection.setAPIClientForTesting(client)
        #expect(chat.apiClient === client, "the restored chat reads its connection's current client")

        let loaded = await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            let texts = panelTexts(in: panel.view)
            return texts.contains("notes.md") && !texts.contains("Unable to Load")
        }
        #expect(loaded, "the panel loads by itself once the connection has its client")
        #expect(requests.value >= 1)
        _ = await routes.settle()
    }

    /// Retry after the connection arrives asks the connection as it is now,
    /// not the client it had when the restored chat was built.
    @MainActor
    @Test func retryUsesTheConnectionThatArrivedAfterRestore() async throws {
        let requests = ChatFilePanelRequestCounter()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path.hasPrefix("/workspaces/ws-1/contents") == true else { return nil }
            requests.increment()
            return try mockJSONResponse(json: Self.restoredListing, for: request)
        })
        defer { routes.end() }

        let (_, connection, panel, window) = try makeRestoredChatPanel()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }
        let showedFailure = await waitForMainActorCondition(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            let labels = panelLabels(in: panel.view)
            return labels.contains("Unable to Load") && panelRetryButton(in: panel.view) != nil
        }
        #expect(showedFailure)

        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "retry.test"))
        // Same turn, before the connection's arrival can run an update pass:
        // the retry itself must ask what the connection has now.
        let retry = try #require(panelRetryButton(in: panel.view))
        retry.sendActions(for: .primaryActionTriggered)

        let loaded = await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return panelTexts(in: panel.view).contains("notes.md")
        }
        #expect(loaded, "Retry loads with the connection's current client")
        #expect(requests.value >= 1)
        _ = await routes.settle()
    }

    /// A server that really is away keeps saying so: no client stays Not
    /// connected, and a client that cannot reach it keeps its failure even
    /// after Retry.
    @MainActor
    @Test func aServerThatIsAwayStillShowsItsFailure() async throws {
        let requests = ChatFilePanelRequestCounter()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path.hasPrefix("/workspaces/ws-1/contents") == true else { return nil }
            requests.increment()
            throw URLError(.cannotConnectToHost)
        })
        defer { routes.end() }

        let (_, connection, panel, window) = try makeRestoredChatPanel()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }
        let showedFailure = await waitForMainActorCondition(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            let labels = panelLabels(in: panel.view)
            return labels.contains("Unable to Load") && labels.contains("Not connected")
                && panelRetryButton(in: panel.view) != nil
        }
        #expect(showedFailure)

        // Retry while the server has no client still says Not connected.
        try #require(panelRetryButton(in: panel.view)).sendActions(for: .primaryActionTriggered)
        let stillUnconnected = await waitForMainActorCondition(timeout: .seconds(2)) {
            window.layoutIfNeeded()
            let labels = panelLabels(in: panel.view)
            return labels.contains("Unable to Load") && labels.contains("Not connected")
        }
        #expect(stillUnconnected, "Retry without a client still explains the server is not connected")
        #expect(requests.value == 0)

        // With a client that cannot reach the server, the failure is the
        // server's, not a missing client, and Retry tries it again.
        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "away.test"))
        let tried = await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            let labels = panelLabels(in: panel.view)
            return requests.value >= 1 && labels.contains("Unable to Load") && !labels.contains("Not connected")
        }
        #expect(tried, "an unreachable server still says it could not load")
        try #require(panelRetryButton(in: panel.view)).sendActions(for: .primaryActionTriggered)
        let retried = await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            let labels = panelLabels(in: panel.view)
            return requests.value >= 2 && labels.contains("Unable to Load") && !labels.contains("Not connected")
        }
        #expect(retried, "Retry tries the unreachable server again and keeps its failure")
        _ = await routes.settle()
    }

    /// A chat and its Files panel as launch restore builds them: the chat
    /// exists while its connection has no API client yet.
    @MainActor
    private func makeRestoredChatPanel(
        workspaceId: String = "ws-1"
    ) throws -> (chat: ChatViewController, connection: ServerConnection, panel: ChatFilePanelViewController, window: UIWindow) {
        let sessionId = "restored-\(UUID().uuidString)"
        let connection = ServerConnection()
        connection.sessionStore.upsert(makeTestSession(id: sessionId, workspaceId: workspaceId, status: .stopped))
        let root = makeTestAppRoot()
        let chat = ChatViewController(
            sessionId: sessionId,
            connection: connection,
            navigation: root.navigation,
            serverIdHint: "server-1",
            workspaceIdHint: workspaceId,
            historyPort: FakeChatSessionHistory()
        )
        chat.traitOverrides.appRootEnvironment = root
        let panel = try #require(chat.filePanelController()() as? ChatFilePanelViewController)
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = UINavigationController(rootViewController: panel)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return (chat, connection, panel, window)
    }

    private func panelLabels(in view: UIView) -> [String] {
        guard !view.isHidden else { return [] }
        let own = (view as? UILabel)?.text.map { [$0] } ?? []
        return own + view.subviews.flatMap { panelLabels(in: $0) }
    }

    private func panelTexts(in view: UIView) -> [String] {
        let labels = panelLabels(in: view)
        let rows = view.allSubviews(of: UICollectionView.self)
            .filter { !$0.isHidden }
            .flatMap { list -> [String] in
                list.layoutIfNeeded()
                return list.visibleCells.compactMap { ($0.contentConfiguration as? UIListContentConfiguration)?.text }
            }
        return labels + rows
    }

    private func panelRetryButton(in view: UIView) -> UIButton? {
        view.allSubviews(of: UIButton.self).first { $0.configuration?.title == "Retry" }
    }

    // MARK: Client route changes

    private static let editableServerInfoJSON = """
    {"name":"Test","version":"1.0","uptime":1,"os":"darwin","arch":"arm64","hostname":"test","nodeVersion":"22","piVersion":"1","configVersion":1,"capabilities":{"currentFiles":{"version":1},"workspaceFileEditing":{"version":1,"maxBytes":1048576}},"stats":{"workspaceCount":0,"activeSessionCount":0,"totalSessionCount":0,"skillCount":0,"modelCount":0}}
    """

    /// The route replaces its client while a file is open in the browser's
    /// sheet with its editor open and words typed: the reader and its editor
    /// stay, with the words still in them.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func clientRouteChangeKeepsTheOpenEditorAndItsWords() async throws {
        let serverId = "sha256:editor-route-\(UUID().uuidString)"
        let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
        let serverInfo = try JSONDecoder().decode(ServerInfo.self, from: Data(Self.editableServerInfoJSON.utf8))
        let listing = #"{"path":"","entries":[{"name":"notes.md","type":"file","size":6,"modifiedAt":1000,"path":"notes.md"}],"truncated":false}"#
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try Self.editableRouteAnswer(request, listing: listing, asked: asked)
        })
        defer { routes.end() }
        let client = makeTestURLProtocolClient(host: "editor-route.test")
        _ = try await client.serverInfo()
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client, serverInfo: serverInfo)
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.workspaceStore.upsert(makeTestWorkspace(id: "ws-1", name: "garden-site"), serverId: serverId)
        let browser = FileBrowserViewController(
            root: root,
            target: FileBrowserNavTarget(serverId: serverId, scope: .workspace(workspaceId: "ws-1", worktreeId: nil), path: "")
        )
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 1_133, height: 744)
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = PaneHostController(primary: UINavigationController(rootViewController: browser))
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }

        var row: (list: UICollectionView, indexPath: IndexPath)?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            browser.updatePropertiesIfNeeded()
            let list = browser.view.allSubviews(of: UICollectionView.self)
                .first { $0.delegate is FileBrowserViewController }
            row = list.flatMap { list -> (UICollectionView, IndexPath)? in
                for section in 0..<list.numberOfSections {
                    for item in 0..<list.numberOfItems(inSection: section) {
                        let indexPath = IndexPath(item: item, section: section)
                        let cell = list.cellForItem(at: indexPath) as? UICollectionViewListCell
                        let content = cell?.contentConfiguration as? UIListContentConfiguration
                        if content?.text == "notes.md" || content?.attributedText?.string == "notes.md" {
                            return (list, indexPath)
                        }
                    }
                }
                return nil
            }
            return row != nil
        }, "the file row never showed; services: \(browser.services != nil), asked: \(asked.withLock { $0 }), row: \(String(describing: row))")
        let (list, indexPath) = try #require(row)
        list.delegate?.collectionView?(list, didSelectItemAt: indexPath)

        var foundViewer: FileViewerViewController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            browser.setNeedsUpdateProperties()
            browser.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            foundViewer = Self.findViewController(FileViewerViewController.self, in: window.rootViewController)
            return foundViewer?.shownTextContent == "Alpha\n"
        }, "the reader never opened the file")
        let viewer = try #require(foundViewer)

        viewer.beginEditingForTesting()
        var foundEditor: WorkspaceFileEditorViewController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            viewer.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            foundEditor = Self.findViewController(WorkspaceFileEditorViewController.self, in: viewer)
            return foundEditor != nil
        }, "the editor never opened")
        let editor = try #require(foundEditor)
        let textView = editor.textView
        textView.selectedRange = NSRange(location: (textView.text as NSString).length, length: 0)
        textView.insertText(" typed words")
        #expect(textView.text == "Alpha\n typed words")

        connection.setAPIClientForTesting(nil)
        browser.setNeedsUpdateProperties()
        browser.updatePropertiesIfNeeded()
        window.layoutIfNeeded()
        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "editor-route.test"))
        browser.setNeedsUpdateProperties()
        browser.updatePropertiesIfNeeded()
        window.layoutIfNeeded()

        let kept = await waitForMainActorConditionToStayTrue(for: .milliseconds(600), poll: .milliseconds(10)) {
            browser.setNeedsUpdateProperties()
            browser.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            guard let current = Self.findViewController(FileViewerViewController.self, in: window.rootViewController),
                  current === viewer,
                  let open = Self.findViewController(WorkspaceFileEditorViewController.self, in: current) else { return false }
            return open.textView.text == "Alpha\n typed words"
        }
        #expect(kept, "a client route change must not replace the reader or close its editor")
    }

    /// The route replaces its client while an editor is open with words typed:
    /// Save reaches the connection's new client, not the one the session opened with.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func clientRouteChangeSavesThroughTheNewClient() async throws {
        let serverId = "sha256:save-route-\(UUID().uuidString)"
        let wroteHosts = OSAllocatedUnfairLock<[String]>(initialState: [])
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard let path = request.url?.path else { return nil }
            switch path {
            case "/server/info":
                return try mockJSONResponse(json: Self.editableServerInfoJSON, for: request)
            case "/pins":
                return try mockJSONResponse(json: #"{"revision":1,"pins":[]}"#, for: request)
            case "/files/current":
                if request.httpMethod == "PUT" {
                    wroteHosts.withLock { $0.append(request.url?.host ?? "") }
                    return try mockJSONResponse(json: #"{"etag":"\"b\""}"#, for: request)
                }
                let body = Data("Alpha\n".utf8)
                let url = try #require(request.url)
                let response = try #require(HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: nil,
                    headerFields: [
                        "Content-Type": "text/plain; charset=utf-8",
                        "Content-Length": "\(body.count)",
                        "ETag": "\"a\"",
                    ]
                ))
                return (body, response)
            default:
                return nil
            }
        })
        defer { routes.end() }

        let client = makeTestURLProtocolClient(host: "save-route-a.test")
        _ = try await client.serverInfo()
        let connection = ServerConnection()
        connection.sessionStore.switchServer(to: serverId)
        connection.setAPIClientForTesting(client)
        let viewer = FileViewerViewController(
            configuration: .init(workspaceId: "ws-save", serverId: serverId, filePath: "notes.md", fileName: "notes.md"),
            services: .init(connection: connection)
        )
        let window = makeSceneWindow()
        window.rootViewController = UINavigationController(rootViewController: viewer)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            viewer.setNeedsUpdateProperties()
            viewer.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return viewer.shownTextContent == "Alpha\n"
        }, "the reader never showed the file")
        viewer.beginEditingForTesting()
        var foundEditor: WorkspaceFileEditorViewController?
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            viewer.setNeedsUpdateProperties()
            viewer.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            foundEditor = Self.findViewController(WorkspaceFileEditorViewController.self, in: viewer)
            return foundEditor != nil
        }, "the editor never opened")
        let editor = try #require(foundEditor)
        editor.textView.selectedRange = NSRange(location: 6, length: 0)
        editor.textView.insertText(" typed words")
        #expect(editor.textView.text == "Alpha\n typed words")

        connection.setAPIClientForTesting(nil)
        viewer.setNeedsUpdateProperties()
        viewer.updatePropertiesIfNeeded()
        window.layoutIfNeeded()
        let newClient = makeTestURLProtocolClient(host: "save-route-b.test")
        _ = try await newClient.serverInfo()
        connection.setAPIClientForTesting(newClient)
        viewer.setNeedsUpdateProperties()
        viewer.updatePropertiesIfNeeded()
        window.layoutIfNeeded()

        editor.codeEditor(editor.textView, perform: "save")
        let saved = await waitForMainActorCondition(timeout: .seconds(5)) {
            viewer.setNeedsUpdateProperties()
            viewer.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return !wroteHosts.withLock { $0 }.isEmpty
        }
        let hosts = wroteHosts.withLock { $0 }
        #expect(saved, "Save went out")
        #expect(hosts == ["save-route-b.test"], "the save must reach the connection's new client, not \(hosts)")
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { editor.session.status == .saved })
        _ = editor.session.discardChanges()
    }

    /// A long folder loaded page by page and scrolled deep keeps its shown
    /// rows and place when the connection's client is replaced.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func clientRouteChangeKeepsAScrolledLongFolderInPlace() async throws {
        let serverId = "sha256:long-folder-route-\(UUID().uuidString)"
        let requests = ChatFilePanelRequestCounter()
        let pageSize = 60
        let total = 140
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try Self.longFolderListing(request, requests: requests, pageSize: pageSize, total: total)
        })
        defer { routes.end() }

        let client = makeTestURLProtocolClient(host: "long-folder-route.test")
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.workspaceStore.upsert(makeTestWorkspace(id: "ws-1", name: "garden-site"), serverId: serverId)
        let browser = FileBrowserViewController(
            root: root,
            target: FileBrowserNavTarget(serverId: serverId, scope: .workspace(workspaceId: "ws-1", worktreeId: nil), path: "")
        )
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 1_133, height: 744)
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = UINavigationController(rootViewController: browser)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }

        var list: UICollectionView?
        let loaded = await waitForMainActorCondition(timeout: .seconds(8)) {
            browser.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            list = browser.view.allSubviews(of: UICollectionView.self)
                .first { $0.delegate is FileBrowserViewController }
            return (list.map { $0.numberOfSections > 0 ? $0.numberOfItems(inSection: 0) : 0 } ?? 0) == total
        }
        #expect(loaded, "the whole folder listed across pages; services: \(browser.services != nil), list: \(String(describing: list))")
        let collectionView = try #require(list)
        let loadsAfterListing = requests.value
        #expect(loadsAfterListing >= 3)

        collectionView.scrollToItem(at: IndexPath(item: 100, section: 0), at: .centeredVertically, animated: false)
        window.layoutIfNeeded()
        let offset = collectionView.contentOffset.y
        #expect(offset > 1_000, "the long folder scrolled")

        connection.setAPIClientForTesting(nil)
        browser.setNeedsUpdateProperties()
        browser.updatePropertiesIfNeeded()
        window.layoutIfNeeded()
        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "long-folder-route.test"))
        browser.setNeedsUpdateProperties()
        browser.updatePropertiesIfNeeded()
        window.layoutIfNeeded()

        var detail = ""
        let kept = await waitForMainActorConditionToStayTrue(for: .milliseconds(500), poll: .milliseconds(10)) {
            browser.setNeedsUpdateProperties()
            browser.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            let ok = requests.value == loadsAfterListing
                && collectionView.numberOfItems(inSection: 0) == total
                && abs(collectionView.contentOffset.y - offset) < 1
            if !ok {
                detail = "requests \(requests.value)/\(loadsAfterListing), count \(collectionView.numberOfItems(inSection: 0))/\(total), offset \(collectionView.contentOffset.y)/\(offset)"
            }
            return ok
        }
        #expect(kept, "a loaded folder must not relist or lose its place when the client is replaced: \(detail)")
    }

    /// A folder whose first listing is still waiting for its next page is
    /// reloaded with the new client, but its shown rows stay until the
    /// replacement listing is whole, so the scrolled row keeps its place.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func clientRouteChangeReloadsAPartialFolderWithoutThrowingAwayWhatIsShown() async throws {
        let serverId = "sha256:partial-folder-route-\(UUID().uuidString)"
        let route = PartialFolderRoute()
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try Self.partialFolderListing(request, route: route)
        })
        defer { routes.end() }

        let client = makeTestURLProtocolClient(host: "partial-folder-route.test")
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: client)
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.workspaceStore.upsert(makeTestWorkspace(id: "ws-1", name: "garden-site"), serverId: serverId)
        let browser = FileBrowserViewController(
            root: root,
            target: FileBrowserNavTarget(serverId: serverId, scope: .workspace(workspaceId: "ws-1", worktreeId: nil), path: "")
        )
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 1_133, height: 744)
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.appRootEnvironment = root
        window.rootViewController = UINavigationController(rootViewController: browser)
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }

        var list: UICollectionView?
        let firstPageShown = await waitForMainActorCondition(timeout: .seconds(8)) {
            browser.setNeedsUpdateProperties()
            browser.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            list = browser.view.allSubviews(of: UICollectionView.self)
                .first { $0.delegate is FileBrowserViewController }
            return (list.map { $0.numberOfSections > 0 ? $0.numberOfItems(inSection: 0) : 0 } ?? 0) == 60
        }
        #expect(firstPageShown, "the first page showed while its next page failed")
        let collectionView = try #require(list)
        collectionView.scrollToItem(at: IndexPath(item: 30, section: 0), at: .centeredVertically, animated: false)
        window.layoutIfNeeded()
        let offset = collectionView.contentOffset.y
        #expect(offset > 100, "the partial folder scrolled")

        route.beginNewClient()
        connection.setAPIClientForTesting(nil)
        browser.setNeedsUpdateProperties()
        browser.updatePropertiesIfNeeded()
        window.layoutIfNeeded()
        connection.setAPIClientForTesting(makeTestURLProtocolClient(host: "partial-folder-route.test"))

        let firstPageWhileNextHeld = await waitForMainActorCondition(timeout: .seconds(5)) {
            browser.setNeedsUpdateProperties()
            browser.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return route.newClientFirstPages == 1
        }
        #expect(firstPageWhileNextHeld)
        // The new client's first page is smaller than what was loading; the
        // shown rows must stay until the whole replacement arrives.
        let whileHeld = await waitForMainActorConditionToStayTrue(for: .milliseconds(250), poll: .milliseconds(10)) {
            browser.setNeedsUpdateProperties()
            browser.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return collectionView.numberOfItems(inSection: 0) == 60
                && abs(collectionView.contentOffset.y - offset) < 1
        }
        #expect(whileHeld, "the shown rows and place stay while the reload is still loading: count \(collectionView.numberOfItems(inSection: 0)), offset \(collectionView.contentOffset.y)/\(offset)")

        route.releaseSecondPage()
        let whole = await waitForMainActorCondition(timeout: .seconds(5)) {
            browser.setNeedsUpdateProperties()
            browser.updatePropertiesIfNeeded()
            window.layoutIfNeeded()
            return collectionView.numberOfItems(inSection: 0) == 140
        }
        #expect(whole, "the replacement listing lands whole")
        #expect(abs(collectionView.contentOffset.y - offset) < 1, "the scrolled row keeps its place after the reload")
        _ = await routes.settle()
    }

    nonisolated private static func partialFolderListing(
        _ request: URLRequest,
        route: PartialFolderRoute
    ) throws -> (Data, HTTPURLResponse)? {
        if request.url?.path == "/pins" {
            return try mockJSONResponse(json: #"{"revision":1,"pins":[]}"#, for: request)
        }
        guard let path = request.url?.path, path.hasPrefix("/workspaces/ws-1/contents") else { return nil }
        let after = request.queryValue("after")
        if route.isNewClient {
            if after == nil {
                route.noteNewClientFirstPage()
                return try mockJSONResponse(json: Self.folderPage(0..<5, truncated: true, next: "page-5"), for: request)
            }
            if after == "page-5" {
                try route.gate.pass()
                return try mockJSONResponse(json: Self.folderPage(5..<140, truncated: false, next: nil), for: request)
            }
            return try mockJSONResponse(json: Self.folderPage(135..<140, truncated: false, next: nil), for: request)
        }
        if after == nil {
            return try mockJSONResponse(json: Self.folderPage(0..<60, truncated: true, next: "page-60"), for: request)
        }
        return try mockJSONResponse(status: 500, json: #"{"error":"next page failed"}"#, for: request)
    }

    nonisolated private static func folderPage(_ range: Range<Int>, truncated: Bool, next: String?) -> String {
        var entries: [String] = []
        for index in range {
            let name = String(format: "file-%03d.txt", index)
            entries.append(#"{"name":"\#(name)","type":"file","size":6,"modifiedAt":1000,"path":"\#(name)"}"#)
        }
        let nextJSON = next.map { #""\#($0)""# } ?? "null"
        return #"{"path":"","entries":[\#(entries.joined(separator: ","))],"truncated":\#(truncated ? "true" : "false"),"next":\#(nextJSON)}"#
    }

    nonisolated private static func editableRouteAnswer(
        _ request: URLRequest,
        listing: String,
        asked: OSAllocatedUnfairLock<[String]>
    ) throws -> (Data, HTTPURLResponse)? {
        guard let path = request.url?.path else { return nil }
        asked.withLock { $0.append("\(request.httpMethod ?? "GET") \(path)") }
        if path == "/server/info" {
            return try mockJSONResponse(json: editableServerInfoJSON, for: request)
        }
        if path.hasPrefix("/workspaces/ws-1/contents") {
            return try mockJSONResponse(json: listing, for: request)
        }
        if path == "/files/current" {
            if request.httpMethod == "PUT" {
                return try mockJSONResponse(json: #"{"etag":"\"b\""}"#, for: request)
            }
            let body = Data("Alpha\n".utf8)
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil,
                headerFields: [
                    "Content-Type": "text/plain; charset=utf-8",
                    "Content-Length": "\(body.count)",
                    "ETag": "\"a\"",
                ]
            ))
            return (body, response)
        }
        if path == "/pins" {
            return try mockJSONResponse(json: #"{"revision":1,"pins":[]}"#, for: request)
        }
        return nil
    }

    nonisolated private static func longFolderListing(
        _ request: URLRequest,
        requests: ChatFilePanelRequestCounter,
        pageSize: Int,
        total: Int
    ) throws -> (Data, HTTPURLResponse)? {
        if request.url?.path == "/pins" {
            return try mockJSONResponse(json: #"{"revision":1,"pins":[]}"#, for: request)
        }
        guard let path = request.url?.path, path.hasPrefix("/workspaces/ws-1/contents") else { return nil }
        requests.increment()
        let after = request.queryValue("after")
        let start = after.flatMap { Int($0.replacingOccurrences(of: "page-", with: "")) } ?? 0
        let end = min(start + pageSize, total)
        var entries: [String] = []
        for index in start..<end {
            let name = String(format: "file-%03d.txt", index)
            entries.append(#"{"name":"\#(name)","type":"file","size":6,"modifiedAt":1000,"path":"\#(name)"}"#)
        }
        let truncated = end < total ? "true" : "false"
        let next = end < total ? #""page-\#(end)""# : "null"
        let body = #"{"path":"","entries":[\#(entries.joined(separator: ","))],"truncated":\#(truncated),"next":\#(next)}"#
        return try mockJSONResponse(json: body, for: request)
    }

    private static func findViewController<Controller: UIViewController>(
        _ type: Controller.Type,
        in controller: UIViewController?
    ) -> Controller? {
        guard let controller else { return nil }
        if let match = controller as? Controller { return match }
        for child in controller.children {
            if let match = findViewController(type, in: child) { return match }
        }
        return findViewController(type, in: controller.presentedViewController)
    }
}

/// Counts the chat panel's folder listings from the URL loader's thread.
private final class ChatFilePanelRequestCounter: @unchecked Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)

    var value: Int { count.withLock { $0 } }

    func increment() { count.withLock { $0 += 1 } }
}

/// Two clients' answers for a folder whose first listing wants another page.
private final class PartialFolderRoute: @unchecked Sendable {
    let gate = TestURLProtocol.Gate(isOpen: false)
    private let state = OSAllocatedUnfairLock(initialState: (isNewClient: false, firstPages: 0))

    var isNewClient: Bool { state.withLock { $0.isNewClient } }
    var newClientFirstPages: Int { state.withLock { $0.firstPages } }

    func beginNewClient() { state.withLock { $0.isNewClient = true } }
    func noteNewClientFirstPage() { state.withLock { $0.firstPages += 1 } }
    func releaseSecondPage() { gate.open() }
}
