import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// What a server that keeps its sessions in places changes in the app's own screens: its words,
/// the pages it doesn't serve, and Rename in its lists. Every other server keeps what it had.
@Suite("Words and actions of a server with places", .serialized)
@MainActor
struct PlaceWordsAndActionsTests {
    private static let serverId = "sha256:place-words"

    // MARK: Fixtures

    private static let surfaces = #"{"version":1,"agents":false,"extensions":false,"pairingApprovals":true,"git":false,"hostFiles":false,"serverSettings":false}"#

    /// A server with places as it describes itself, or an Oppi server that serves everything.
    private static func info(places: Bool) throws -> ServerInfo {
        guard places else { return makeTestServerInfo() }
        var object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(makeTestServerInfo())) as? [String: Any]
        )
        var capabilities = try #require(object["capabilities"] as? [String: Any])
        capabilities["places"] = ["version": 2]
        capabilities["surfaces"] = try JSONSerialization.jsonObject(with: Data(surfaces.utf8))
        capabilities["sessionCommands"] = ["version": 1, "commands": ["set_session_name", "get_session_stats", "get_prompt_section"]]
        object["capabilities"] = capabilities
        object["features"] = ["schedules": false, "mcp": false, "liveStreams": false, "providerAuth": false]
        object["name"] = "Greenhouse Host"
        object["version"] = "0.9.0"
        object["piVersion"] = "1.11.0"
        return try JSONDecoder().decode(ServerInfo.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func makeRoot(places: Bool) async throws -> (AppRootEnvironment, ServerConnection) {
        let root = try await makeTestAppRoot(
            readyServerId: Self.serverId,
            apiClient: makeTestURLProtocolClient(host: "place-words.test"),
            serverInfo: Self.info(places: places)
        )
        return (root, try #require(root.coordinator.connection(for: Self.serverId)))
    }

    private func show(_ screen: UIViewController, root: AppRootEnvironment? = nil, height: CGFloat = 844) -> UIWindow {
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: height)
        if let root { window.traitOverrides.appRootEnvironment = root }
        window.rootViewController = screen
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    private static func views(in view: UIView) -> [UIView] {
        view.isHidden || view.alpha == 0 ? [] : [view] + view.subviews.flatMap(views)
    }

    private static func view(_ id: String, in root: UIView) -> UIView? {
        views(in: root).first { $0.accessibilityIdentifier == id }
    }

    private static func labels(in root: UIView) -> [String] {
        views(in: root).compactMap { ($0 as? UILabel)?.text }
    }

    private static func titles(_ element: UIMenuElement) -> [String] {
        (element as? UIMenu)?.children.flatMap(titles) ?? [element.title]
    }

    /// The reads Quick Session makes for the project it starts in, refused.
    nonisolated private static func projectReads(_ request: URLRequest) throws -> (Data, HTTPURLResponse)? {
        let path = request.url?.path ?? ""
        guard path.hasSuffix("/quick-actions") || path.hasSuffix("/worktrees") || path == "/skills" else { return nil }
        return try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
    }

    nonisolated private static func bodyData(_ request: URLRequest) -> Data {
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

    // MARK: Quick Session

    @Test(arguments: [true, false])
    func quickSessionOffersAgentsOnlyWhereTheServerHasThem(places: Bool) async throws {
        let routes = TestURLProtocol.routeScope(mockPageRoutes(Self.projectReads))
        defer { routes.end() }
        let (root, connection) = try await makeRoot(places: places)
        let workspace = makeTestWorkspace(id: "w", name: "Orchard")
        connection.workspaceStore.workspaces = [workspace]
        let screen = QuickSessionViewController(root: root, onDismiss: {})
        let window = show(screen)
        defer {
            screen.tearDown()
            hideTestWindow(window)
        }
        screen.model.selectWorkspace(workspace, serverId: Self.serverId)
        screen.model.isInitialized = true
        // The pills sit in the action row, and at accessibility text sizes in a panel below the composer.
        for size in [UIContentSizeCategory.large, .accessibilityExtraLarge] {
            screen.traitOverrides.preferredContentSizeCategory = size
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                screen.setNeedsUpdateProperties()
                screen.updatePropertiesIfNeeded()
                screen.composer.setNeedsUpdateProperties()
                screen.composer.updatePropertiesIfNeeded()
                window.layoutIfNeeded()
                return (Self.view("quickSession.agentPicker", in: screen.view) == nil) == places
            }, "\(size.rawValue)")
        }
    }

    // MARK: Chat title menu and Context panel

    @Test(arguments: [true, false])
    func theChatOffersOnlyPagesTheServerServes(places: Bool) async throws {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        defer { routes.end() }
        let (root, connection) = try await makeRoot(places: places)
        let workspace = makeTestWorkspace(id: "w", name: "Studio")
        let session = makeTestSession(id: "s", workspaceId: "w", name: "Sketch")
        connection.sessionStore.upsert(session)
        let chat = ChatViewController(
            sessionId: "s", connection: connection, navigation: SceneNavigation(), historyPort: FakeChatSessionHistory()
        )
        chat.barItems.chat = chat
        #expect(Self.titles(chat.barItems.makeSessionMenu()) == ["Copy Session ID", "Rename"] + (places ? [] : ["Pi Settings"]))

        let sections = [
            ContextPromptSectionSnapshot(key: "base", chars: 400, sourceKind: .pi, sourceName: ""),
            ContextPromptSectionSnapshot(key: "instructions", chars: 200, sourceKind: .workspace, sourceName: ""),
            ContextPromptSectionSnapshot(key: "skills", chars: 160, sourceKind: .skills, sourceName: ""),
            ContextPromptSectionSnapshot(key: "sample", chars: 120, sourceKind: .plugin, sourceName: "sample"),
        ]
        let stats = SessionStatsSnapshot(
            tokens: SessionTokenStats(input: 1000, output: 200, cacheRead: 0, cacheWrite: 0, total: 1200),
            cost: 0,
            cacheWaste: nil,
            modelBreakdown: [],
            contextComposition: SessionContextCompositionSnapshot(
                piSystemPromptChars: 400, piSystemPromptTokens: 100, agentsChars: 0, agentsTokens: 0, agentsFiles: [],
                skillsListingChars: 160, skillsListingTokens: 40, promptSections: sections
            ),
            loadedResources: nil
        )
        let panel = ContextInspectorViewController(
            session: { session }, workspace: { workspace }, connection: connection, reviewCommentSelectionScope: nil,
            loadSessionStats: { stats }, loadPromptSection: { _ in "text" }, reloadSession: { .reloaded }, onClose: {}
        )
        // A list makes only the cells that fit.
        let window = show(UINavigationController(rootViewController: panel), root: root, height: 2400)
        defer { hideTestWindow(window) }
        typealias Rows = UICollectionViewDiffableDataSource<ContextInspectorViewController.Section, ContextInspectorViewController.Item>
        let list = try #require(Self.views(in: panel.view).compactMap { $0 as? UICollectionView }.first)
        let rows = try #require(list.dataSource as? Rows)
        // The parts of the prompt sit under headers that start closed, on every server.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            for section in ContextInspectorViewController.Section.allCases where rows.snapshot().sectionIdentifiers.contains(section) {
                guard let header = rows.indexPath(for: .header(section)),
                      !rows.snapshot(for: section).isExpanded(.header(section)) else { continue }
                panel.collectionView(list, didSelectItemAt: header)
            }
            window.layoutIfNeeded()
            return sections.allSatisfy { Self.view("chat.context.prompt.\($0.key)", in: panel.view) != nil }
        })
        let offered = sections.map(\.key).filter { Self.view("chat.context.prompt.\($0).control", in: panel.view) != nil }
        #expect(offered == (places ? [] : sections.map(\.key)))
        #expect(Self.labels(in: panel.view).contains(places ? "Project instructions" : "Workspace instructions"))
    }

    // MARK: Rename from a list

    @Test func aRowRenamesWhereTheServerHasPlacesAndRuns() async throws {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        defer { routes.end() }
        let (root, connection) = try await makeRoot(places: true)
        let session = makeTestSession(id: "s", workspaceId: "w", name: "Old Title")
        connection.sessionStore.upsert(session)
        let detail = WorkspaceDetailViewController(
            root: root, target: .init(serverId: Self.serverId, workspace: makeTestWorkspace(id: "w", name: "Mill"))
        )
        detail.connection = connection
        #expect(Self.titles(SessionListRowMenus.menu(for: session, actions: detail.rowActions, in: UIView())).contains("Rename"))

        let host = UIViewController()
        let window = show(host)
        defer { hideTestWindow(window) }
        let rename = try #require(SessionListLifecycle.renameAction(session, connection: connection, from: host) { _ in })
        rename()
        let alert = try #require(host.presentedViewController as? UIAlertController)
        #expect(alert.title == "Rename Session")
        #expect(alert.textFields?.first?.text == "Old Title")
        alert.dismiss(animated: false)

        connection.serverCapabilities?.sessionCommands = .init(version: 1, commands: ["get_session_stats"])
        #expect(detail.rowActions.rename(session) == nil, "a server that does not rename")
        connection.serverCapabilities?.sessionCommands = nil
        connection.serverCapabilities?.places = nil
        #expect(detail.rowActions.rename(session) == nil, "a server without places keeps its menu")
    }

    @Test func aLockedRowAsksToUnlockBeforeItRenames() {
        let serverId = "place-rename-lock-\(UUID().uuidString)"
        ScopedLockService.shared.lock(.session(serverId: serverId, sessionId: "s"))
        defer { ScopedLockService.shared.forgetServer(serverId) }
        var renamed = 0
        let actions = SessionListRowActions(
            open: { _ in }, rename: { _ in { renamed += 1 } }, lockTarget: { .session($0, serverId: serverId) }
        )
        func rename(in element: UIMenuElement) -> UIAction? {
            if let action = element as? UIAction { return action.title == "Rename" ? action : nil }
            return (element as? UIMenu)?.children.compactMap { rename(in: $0) }.first
        }
        let menu = SessionListRowMenus.menu(for: makeTestSession(id: "s", workspaceId: "w"), actions: actions, in: UIView())
        let action = rename(in: menu)
        #expect(action != nil)
        action?.performWithSender(nil, target: nil)
        #expect(renamed == 0)
    }

    @Test(arguments: [true, false])
    func aRenameReachesTheServerOrTakesTheOldNameBack(accepted: Bool) async throws {
        let sent = OSAllocatedUnfairLock(initialState: [String]())
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path == "/workspaces/w/sessions/s/command" else { return nil }
            let body = try JSONSerialization.jsonObject(with: Self.bodyData(request)) as? [String: Any]
            // No closure here: the URL protocol calls this off the main actor.
            let command = "\(body?["type"] as? String ?? "") \(body?["name"] as? String ?? "")"
            sent.withLock { $0.append(command) }
            return try mockJSONResponse(
                status: accepted ? 200 : 403, json: accepted ? #"{"messages":[]}"# : #"{"error":"Not yours"}"#, for: request
            )
        })
        defer { routes.end() }
        let (_, connection) = try await makeRoot(places: true)
        let session = makeTestSession(id: "s", workspaceId: "w", name: "Old Title")
        connection.sessionStore.upsert(session)
        var errors: [String] = []
        await SessionListLifecycle.rename(session, to: "  New Title ", scope: .workspace("w"), connection: connection) { errors.append($0) }
        #expect(sent.withLock { $0 } == ["set_session_name New Title"])
        #expect(connection.sessionStore.session(id: "s")?.name == (accepted ? "New Title" : "Old Title"))
        #expect(errors.count == (accepted ? 0 : 1))
    }

    // MARK: Project

    @Test(arguments: [true, false])
    func whatHoldsASessionIsAProject(places: Bool) async throws {
        let word = places ? "project" : "workspace"
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        defer { routes.end() }
        let (root, connection) = try await makeRoot(places: places)
        let quick = QuickSessionModel(root: root)
        quick.selectedServerId = Self.serverId
        quick.isInitialized = true
        quick.handleSend()
        #expect(quick.error == "Choose a \(word) first.")
        connection.workspaceStore.workspaces = [makeTestWorkspace(id: "w", name: "Orchard")]
        #expect(ScheduleRowBadges(connection: connection).badge(workspaceId: "w", agentId: nil)?.spoken == "Orchard \(word)")

        let files = ChatFilePanelViewController(
            root: root,
            inputs: {
                ChatFilePanelInputs(
                    sessionId: "s", workspaceId: nil, serverId: Self.serverId, worktreeId: nil,
                    reviewCommentSelectionScope: nil, connection: connection, apiClient: connection.apiClient,
                    fileIndexStore: connection.fileIndexStore, navigation: root.navigation
                )
            },
            onClose: {}
        )
        let window = show(UINavigationController(rootViewController: files))
        defer { hideTestWindow(window) }
        files.updatePropertiesIfNeeded()
        window.layoutIfNeeded()
        let labels = Self.labels(in: files.view)
        #expect(labels.contains("No \(word.capitalized)"))
        #expect(labels.contains("This session is not attached to a \(word)."))

        let suite = "PlaceWords-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var reasons: [String] = []
        let appLock = AppLockService(
            defaults: defaults,
            monotonicNow: { 10_000 },
            availability: { .available },
            method: { .faceID },
            authenticator: { reason, _ in
                reasons.append(reason)
                return .cancelled
            },
            didTurnOn: {}
        )
        let locks = ScopedLockService(defaults: defaults, appLock: appLock, didLock: { _ in })
        locks.serverHasPlaces = { root.coordinator.connection(for: $0)?.hasPlaces == true }
        locks.lock(.workspace(serverId: Self.serverId, workspaceId: "w"))
        _ = await locks.authorize(.workspace(serverId: Self.serverId, workspaceId: "w"))
        #expect(reasons == ["Unlock this \(word)"])
    }

    // MARK: Steer and Queue

    @Test(arguments: [true, false])
    func theBusySendModesAreInTheServersWords(places: Bool) async throws {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        defer { routes.end() }
        let (_, connection) = try await makeRoot(places: places)
        let chat = ChatViewController(
            sessionId: "s", connection: connection, navigation: SceneNavigation(), historyPort: FakeChatSessionHistory()
        )
        let words = chat.composerContent.busyWords
        #expect(chat.expandedComposerLiveState.busyWords == words)
        #expect(chat.messageQueueSurfaceConfiguration.words == words)
        let modes = places ? ["Steer", "Queue"] : ["Steering", "Follow-up"]

        let placeholders = [StreamingBehavior.steer, .followUp].map { behavior in
            ComposerPolicy.composerPlaceholder(
                askRequest: nil, pendingReviewCommentCount: 0, isBusy: true, busyStreamingBehavior: behavior, busyWords: words
            )
        }
        #expect(placeholders == (places ? ["Steer…", "Queue…"] : ["Steer agent…", "Queue follow-up…"]))
        #expect(MessageQueueAttachmentPresentation.countSubtitle(steeringCount: 1, followUpCount: 2, words: words)
            == (places ? "1 steer • 2 queued" : "1 steering • 2 follow-ups"))
        #expect(FeatureEducationTips.busySendMode(words).message.contains(places ? "Use Queue" : "Use Follow-up"))

        let colors = ComposerThemeColors(palette: ThemeID.dark.palette)
        let picker = ComposerBusyModePickerController(selected: .steer, words: words, colors: colors) { _ in }
        picker.loadViewIfNeeded()
        #expect(Self.views(in: picker.view).compactMap { ($0 as? UIButton)?.configuration?.title } == modes)

        let queue = MessageQueueView(presentation: .drawer)
        queue.apply(
            MessageQueueSurfaceConfiguration(
                queue: MessageQueueState(
                    version: 1,
                    steering: [MessageQueueItem(id: "s1", message: "Stop and pivot", createdAt: 1)],
                    followUp: [MessageQueueItem(id: "f1", message: "Then summarize", createdAt: 2)]
                ),
                onRemove: nil, onEditInComposer: nil, words: words
            ),
            themeID: .dark
        )
        #expect(Self.labels(in: queue).filter { modes.contains($0) } == modes)

        let expanded = ExpandedComposerViewController(
            configuration: ExpandedComposerConfiguration(onSend: {}, onTextChange: { _ in }),
            live: ExpandedComposerLiveState(
                text: "", isBusy: true, busyStreamingBehavior: .followUp, busyWords: words, colors: colors, thinkingTint: colors.blue
            )
        )
        let window = show(UINavigationController(rootViewController: expanded))
        defer { hideTestWindow(window) }
        #expect(expanded.navigationItem.title == (places ? "Queue" : "Queue Follow-up"))
    }

    // MARK: Server Settings, About, Providers

    /// The device list goes by the places alone: a server that only leaves out Oppi's settings keeps it.
    @Test(arguments: [true, false])
    func pairedDevicesAreHiddenOnlyWhereTheServerHasPlaces(places: Bool) async throws {
        let withoutSettings = makeTestServerInfo(
            surfaces: try JSONDecoder().decode(ServerInfo.ServerSurfacesCapability.self, from: Data(Self.surfaces.utf8))
        )
        let answer = try JSONEncoder().encode(places ? Self.info(places: true) : withoutSettings)
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path == "/server/info" else { return nil }
            return try mockBinaryResponse(contentType: "application/json", body: answer, for: request)
        })
        defer { routes.end() }
        let (root, _) = try await makeRoot(places: places)
        let model = ServerSettingsModel(coordinator: root.coordinator, serverId: Self.serverId)
        await model.load()
        let server = try #require(root.coordinator.serverStore.server(for: Self.serverId))
        let settings = ServerSettingsViewController(server: server, root: root, model: model)
        #expect(settings.sections().flatMap(\.items).contains(.pairedDevices) == !places)
        #expect((model.pairedDevicesError == nil) == places, "and a hidden list is not asked for")
    }

    @Test func aRowOfAServerWithPlacesNeedsNoTotalsAndNoEngine() throws {
        func row(_ more: String) throws -> Session {
            try JSONDecoder().decode(Session.self, from: Data(#"{"id":"s","status":"ready","createdAt":1000,"lastActivity":2000\#(more)}"#.utf8))
        }
        let placed = try row(#","mark":null"#)
        #expect(placed.engine == .durable && placed.messageCount == 0 && placed.cost == 0 && placed.tokens.input == 0)
        #expect(throws: DecodingError.self) { try row("") }
    }

    /// What a server with places doesn't serve is not offered there, and stays everywhere else.
    @Test(arguments: [true, false])
    func nothingIsOfferedThatTheServerDoesNotServe(places: Bool) async throws {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { _ in nil })
        defer { routes.end() }
        let (root, connection) = try await makeRoot(places: places)

        let menu = WorkspaceQuickActionMenu.elements(
            offersTemplates: connection.offersPromptTemplates, options: [], isLoading: false,
            newSessionDisabled: false, templatesDisabled: false, onNewSession: {}, onTemplate: { _ in }
        )
        #expect(menu.flatMap(Self.titles) == (places ? ["New Session"] : ["New Session", "No prompt templates"]))

        let sendsDiagnostics = AppPreferences.Telemetry.isEnabled
        defer { AppPreferences.Telemetry.setEnabled(sendsDiagnostics) }
        AppPreferences.Telemetry.setEnabled(true)
        #expect(SettingsPrivacyViewController(root: root).sections().contains { $0.id == .diagnostics }, "one that is on stays in sight")
        #expect(connection.takesDiagnostics == !places)
        AppPreferences.Telemetry.setEnabled(false)
        func switches() -> Set<SettingsPrivacyViewController.Section> {
            Set(SettingsPrivacyViewController(root: root).sections().map(\.id)).intersection([.renderPreviews, .diagnostics])
        }
        #expect(switches() == (places ? [] : [.renderPreviews, .diagnostics]))
        connection.serverCapabilities?.renderPreview = .init(version: 1)
        #expect(switches() == (places ? [.renderPreviews] : [.renderPreviews, .diagnostics]), "by the server's own word")

        let host = try #require(root.coordinator.serverStore.server(for: Self.serverId)).host
        let session = SSHTerminalConnectSession()
        session.connectedProfile = SSHTerminalProfile(host: host, username: "ann")
        session.showsTerminal = true
        let channel = try SSHTerminalChannel()
        channel.opened(TerminalConnectionFixture())
        channel.event(.data(Data("$ ".utf8)))
        let terminal = SSHTerminalViewController(channel: channel, reconnect: {}, editHost: {}, hostLabel: "ann@\(host)", session: session)
        let stack = UINavigationController(rootViewController: UIViewController())
        stack.pushViewController(terminal, animated: false)
        let window = show(stack, root: root)
        defer { hideTestWindow(window) }
        let open = try #require(terminal.gridView?.openTargetForHeldCell)
        #expect((open(SSHTerminalHeldCell(text: "~/beds.md", spans: [])) == nil) == places, "a path is only copied")
        #expect(open(SSHTerminalHeldCell(text: "https://example.com/beds", spans: [])) != nil)
    }

    @Test func aboutAndProvidersNameTheServersOwnSoftware() async throws {
        let answer = try JSONEncoder().encode(Self.info(places: true))
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            switch request.url?.path {
            case "/server/info": try mockBinaryResponse(contentType: "application/json", body: answer, for: request)
            case "/provider-auth/status": try mockJSONResponse(json: #"{"providers":[]}"#, for: request)
            case "/server/provider-quotas": try mockJSONResponse(json: #"{"providers":[],"fetchedAt":0}"#, for: request)
            default: nil
            }
        })
        defer { routes.end() }
        let (root, connection) = try await makeRoot(places: true)
        let server = try #require(root.coordinator.serverStore.server(for: Self.serverId))
        let model = ServerSettingsModel(coordinator: root.coordinator, serverId: Self.serverId)
        await model.load()
        let about = ServerAboutViewController(model: model, server: server, root: root)
        let window = show(UINavigationController(rootViewController: about))
        defer { hideTestWindow(window) }
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return Self.labels(in: about.view).contains("1.11.0")
        })
        let labels = Self.labels(in: about.view)
        #expect(labels.contains("Greenhouse Host"))
        #expect(labels.contains("Oppi plugin") && labels.contains("0.9.0"), "Oppi's own version stays: \(labels)")
        #expect(!labels.contains("Oppi Server"))
        #expect(about.sections().flatMap(\.items).contains(.minimumVersion), "and so does the notice that it is too old")
        #expect(labels.contains("Manage paired devices in Greenhouse Host on your computer."))
        #expect(!labels.contains { $0 == "Pi SDK" || $0.contains("Oppi sessions") }, "\(labels)")

        let providers = ModelProvidersViewController(target: ModelProvidersNavTarget(serverId: Self.serverId), root: root)
        window.rootViewController = UINavigationController(rootViewController: providers)
        func says(_ end: String) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(5)) {
                providers.updatePropertiesIfNeeded()
                window.layoutIfNeeded()
                return Self.labels(in: providers.view).contains { $0.hasSuffix("Its providers are set up \(end).") }
            }
        }
        #expect(await says("in Greenhouse Host"))
        connection.connectedServerName = nil
        #expect(await says("on this server"))
    }
}
