import Foundation
import Testing
import UIKit
@testable import Oppi

/// A chat keeps its panels as tabs behind `ChatTabsSwitch`: the switch `.off`
/// keeps one panel as today, while the tab levels open, show, close, keep and
/// remember panels and let Back close a tab that covers the chat.
@Suite("Chat tabs in a chat", .serialized)
@MainActor
struct ChatTabsChatTests {
    @MainActor private struct Host {
        let chat: ChatViewController
        let appNavigation: SceneNavigation
        let appRoot: AppRootEnvironment
        let window: UIWindow
        let stack: UINavigationController

        func hide() {
            window.isHidden = true
            window.rootViewController = nil
        }

        /// The window gets another width class and the size it comes with, as in Split View.
        func resize(to sizeClass: UIUserInterfaceSizeClass) {
            window.traitOverrides.horizontalSizeClass = sizeClass
            window.frame = Self.frame(for: sizeClass)
            window.layoutIfNeeded()
        }

        static func frame(for sizeClass: UIUserInterfaceSizeClass) -> CGRect {
            AdaptiveWidth.isWide(sizeClass)
                ? CGRect(x: 0, y: 0, width: 1200, height: 900)
                : CGRect(x: 0, y: 0, width: 393, height: 852)
        }

        func eventually(_ predicate: () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return predicate()
            }
        }

        /// The sheet over the window, once it stands.
        var sheet: UIViewController? {
            window.rootViewController?.presentedViewController.flatMap { $0.isBeingPresented || $0.isBeingDismissed ? nil : $0 }
        }
    }

    private static let serverId = "sha256:tabs-chat"

    private func makeHost(horizontalSizeClass: UIUserInterfaceSizeClass) async throws -> Host {
        try await makeHost(
            horizontalSizeClass: horizontalSizeClass,
            appNavigation: SceneNavigation(),
            sessionId: nil,
            ephemeral: false
        )
    }

    private func makeHost(
        horizontalSizeClass: UIUserInterfaceSizeClass,
        appNavigation: SceneNavigation,
        sessionId: String?,
        ephemeral: Bool
    ) async throws -> Host {
        let sessionId = sessionId ?? "tabs-chat-\(UUID().uuidString)"
        let (connection, _) = await makeTestConnection(sessionId: sessionId)
        var session = makeTestSession(id: sessionId, workspaceId: "w1", status: .ready)
        if ephemeral { session.ephemeral = true }
        connection.sessionStore.upsert(session)

        let appRoot = makeTestAppRoot()
        let chat = ChatViewController(
            sessionId: sessionId,
            connection: connection,
            navigation: appNavigation,
            serverIdHint: Self.serverId
        )
        let base = UIViewController()
        let stack = UINavigationController(rootViewController: base)
        stack.pushViewController(chat, animated: false)

        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "chat tabs tests need the test host's window scene"
        )
        let window = UIWindow(windowScene: scene)
        window.frame = Host.frame(for: horizontalSizeClass)
        window.traitOverrides.appRootEnvironment = appRoot
        window.traitOverrides.horizontalSizeClass = horizontalSizeClass
        window.rootViewController = PaneHostController(primary: stack, panes: appNavigation.panes)
        window.makeKeyAndVisible()
        stack.view.layoutIfNeeded()
        chat.view.setNeedsLayout()
        chat.view.layoutIfNeeded()
        chat.setNeedsUpdateProperties()
        chat.updatePropertiesIfNeeded()
        chat.view.layoutIfNeeded()
        return Host(chat: chat, appNavigation: appNavigation, appRoot: appRoot, window: window, stack: stack)
    }

    private func readerTarget(_ panel: ChatPanel?) -> ChatReaderNavTarget? {
        if case .reader(let target)? = panel { return target }
        return nil
    }

    // MARK: - Opening and closing

    @Test func offKeepsOnePanelAndNoTabs() async throws {
        ChatTabsSwitch.override = .off
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.showPanel(.files)
        host.chat.showPanel(.git)
        #expect(host.chat.model.tabs.order.isEmpty)
        #expect(host.chat.model.panel == .git)
    }

    @Test func besideWideKeepsBothPanelsAndClosesTheShownOneToItsNeighbour() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.showPanel(.files)
        host.chat.showPanel(.git)
        #expect(host.chat.model.tabs.order == [.files, .git])
        #expect(host.chat.model.tabs.shown == .git)
        #expect(host.chat.model.panel == .git)

        host.chat.showPanel(nil)
        #expect(host.chat.model.tabs.order == [.files])
        #expect(host.chat.model.tabs.shown == .files)
        #expect(host.chat.model.panel == .files)

        host.chat.showPanel(.git)
        #expect(host.chat.model.tabs.order == [.files, .git])
        #expect(host.chat.model.tabs.shown == .git)
        host.chat.attachedLeaf.onDismissRequested?()
        #expect(host.chat.model.tabs.order == [.files, .git], "the divider hides the panel, closing no tab")
        #expect(host.chat.model.tabs.shown == nil)
        #expect(host.chat.model.panel == nil)
    }

    @Test func twoReadersInARowAreOneTabAndKeptReaderMakesTwoWithAThird() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.openTimelineReader(.document(content: .fromText("one", filePath: "one.md")))
        #expect(host.chat.model.tabs.order.count == 1)
        let firstPanel = try #require(host.chat.model.tabs.order.first)
        let firstTarget = try #require(readerTarget(firstPanel))

        host.chat.openTimelineReader(.document(content: .fromText("two", filePath: "two.md")))
        #expect(host.chat.model.tabs.order.count == 1, "a new preview replaces the preview still waiting")
        let secondPanel = try #require(host.chat.model.tabs.order.first)
        let secondTarget = try #require(readerTarget(secondPanel))
        #expect(secondTarget != firstTarget)
        #expect(host.chat.model.panel == secondPanel)

        host.chat.keepTab(secondPanel)
        host.chat.openTimelineReader(.document(content: .fromText("three", filePath: "three.md")))
        #expect(host.chat.model.tabs.order.count == 2)
        #expect(host.chat.model.tabs.order.contains(secondPanel))
        #expect(host.chat.model.tabs.preview == host.chat.model.tabs.shown)
    }

    @Test func everywhereCompactDrawsOutlineUnderTheBarAndBackClosesItBeforePoppingTheChat() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }

        host.chat.showPanel(.outline)
        #expect(host.chat.model.tabs.order == [.outline])
        let underBar = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.isUnderBar
        }
        #expect(underBar, "the leaf should cover the chat below its bar")
        #expect(host.chat.model.panel == .outline)
        #expect(host.chat.presentedViewController == nil, "nothing should present as a sheet")
        #expect(host.stack.presentedViewController == nil)
        #expect(host.stack.topViewController === host.chat)
        let holding = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.chat.view.accessibilityElementsHidden
                && host.stack.interactivePopGestureRecognizer?.isEnabled == false
        }
        #expect(holding, "a covering tab hides the chat from accessibility and holds the stack's back gesture")

        host.chat.navigateBackFromChat()
        #expect(host.chat.model.tabs.order.isEmpty)
        #expect(host.chat.model.tabs.shown == nil)
        #expect(host.chat.model.panel == nil)
        #expect(host.stack.topViewController === host.chat, "closing the tab leaves the chat on screen")
        let released = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return !host.chat.view.accessibilityElementsHidden
                && host.stack.interactivePopGestureRecognizer?.isEnabled != false
        }
        #expect(released, "closing the covering tab gives the chat its back gesture again")

        host.chat.navigateBackFromChat()
        let popped = await waitForMainActorCondition(timeout: .seconds(5)) {
            !host.stack.viewControllers.contains(host.chat)
        }
        #expect(popped, "a second Back pops the chat")
        #expect(host.stack.viewControllers.count == 1)
    }

    @Test func besideCompactKeepsOutlineAsASheetAndNoTabs() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }

        host.chat.showPanel(.outline)
        #expect(host.chat.model.panel == .outline)
        #expect(host.chat.model.tabs.order.isEmpty)
        let presented = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.chat.presentedViewController != nil
                || host.stack.presentedViewController != nil
                || host.window.rootViewController?.presentedViewController != nil
        }
        #expect(presented, "compact width keeps today's Outline sheet")
    }

    @Test func theEdgeSwipeClosesTheCoveringTab() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        host.chat.showPanel(.files)
        host.chat.showPanel(.outline)
        #expect(await host.eventually { host.chat.tabCoversChat })
        host.chat.attachedLeaf.onBackRequested?()
        #expect(host.chat.model.tabs.order == [.files])
        #expect(host.chat.model.panel == nil, "the chat follows a tab that covered it")
        #expect(await host.eventually { !host.chat.tabCoversChat })
        #expect(host.stack.topViewController === host.chat)
    }

    /// The tab's hold on the stack's back gestures must not end the very swipe that brings the chat back.
    @Test func comingBackToACoveringTabHoldsTheBackGestureOnlyOnceThere() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        let pop = try #require(host.stack.interactivePopGestureRecognizer)
        host.chat.showPanel(.outline)
        #expect(await host.eventually { host.chat.tabCoversChat && !pop.isEnabled })
        host.stack.pushViewController(UIViewController(), animated: false)
        #expect(await host.eventually { host.chat.viewIfLoaded?.window == nil && pop.isEnabled })

        host.stack.popViewController(animated: true)
        var coveredOnTheWay = false
        while host.stack.transitionCoordinator != nil {
            host.window.layoutIfNeeded()
            host.chat.updatePropertiesIfNeeded()
            if host.chat.tabCoversChat {
                coveredOnTheWay = true
                #expect(pop.isEnabled, "the swipe under way would be cancelled")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(coveredOnTheWay, "the tab never came back during the pop")
        #expect(await host.eventually { !pop.isEnabled })
    }

    @Test func theKeyboardGoesWhereATabCoversTheChat() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        let field = UITextField(frame: CGRect(x: 0, y: 200, width: 100, height: 40))
        host.chat.view.addSubview(field)
        #expect(field.becomeFirstResponder())
        host.chat.showPanel(.outline)
        #expect(await host.eventually { host.chat.tabCoversChat && !field.isFirstResponder })

        host.chat.showTab(nil)
        #expect(await host.eventually { !host.chat.tabCoversChat && !host.chat.view.accessibilityElementsHidden })
        #expect(field.becomeFirstResponder())
        host.chat.showTab(.outline)
        #expect(await host.eventually { host.chat.tabCoversChat && !field.isFirstResponder }, "also for a tab shown again")

        ChatTabsSwitch.override = .beside
        let wide = try await makeHost(horizontalSizeClass: .regular)
        defer { wide.hide() }
        let besideField = UITextField(frame: field.frame)
        wide.chat.view.addSubview(besideField)
        #expect(besideField.becomeFirstResponder())
        wide.chat.showPanel(.outline)
        #expect(await wide.eventually { wide.chat.attachedLeaf.frontScreen != nil })
        #expect(besideField.isFirstResponder, "beside the chat one writes on")
    }

    @Test func closingTheOthersAndSteppingThroughTheTabs() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }
        let chat = host.chat
        chat.openTimelineReader(.document(content: .fromText("one", filePath: "one.md")))
        let reader = try #require(chat.model.panel)
        let target = try #require(readerTarget(reader))
        chat.showPanel(.files)
        chat.showPanel(.git)

        chat.stepTab(by: -1)
        #expect(chat.model.panel == .files)
        chat.stepTab(by: -2)
        #expect(chat.model.panel == nil, "the chat comes first")
        chat.stepTab(by: 9)
        #expect(chat.model.panel == .git, "and the last tab last")
        #expect(chat.model.tabs.order == [reader, .files, .git])

        chat.closeOtherTabs(than: .files)
        #expect(chat.model.tabs.order == [.files])
        #expect(chat.model.panel == .files)
        #expect(host.appRoot.chatReaderPayloadStore.payload(for: target.id) == nil, "each one closed is cleaned up")
    }

    /// A row picked in the outline lands once the leaf is still; with a neighbour in the outline's place the leaf stays.
    @Test func anOutlineRowLandsWithAnotherTabInTheOutlinesPlace() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }
        host.chat.showPanel(.files)
        host.chat.showPanel(.outline)
        #expect(await host.eventually { host.chat.attachedLeaf.frontScreen is SessionOutlineViewController })
        let close = try #require(host.chat.attachedLeaf.frontScreen?.navigationItem.leftBarButtonItem?.primaryAction)
        close.performWithSender(nil, target: nil)
        #expect(host.chat.model.panel == .files)
        #expect(await host.eventually { !host.chat.timeline.holdsNavigationArrival })
        #expect(await host.eventually { host.chat.attachedLeaf.frontScreen is ChatFilePanelViewController })

        host.chat.closePanel(.files)
        host.chat.showPanel(.outline)
        #expect(await host.eventually { host.chat.attachedLeaf.frontScreen is SessionOutlineViewController })
        let last = try #require(host.chat.attachedLeaf.frontScreen?.navigationItem.leftBarButtonItem?.primaryAction)
        last.performWithSender(nil, target: nil)
        #expect(host.chat.timeline.holdsNavigationArrival, "the leaf slides out first")
        #expect(await host.eventually { !host.chat.timeline.holdsNavigationArrival && host.chat.attachedLeaf.frontScreen == nil })
    }

    /// Share starts a new review each time; one kept from before would show no preview.
    @Test func shareIsBuiltAnewEachTimeItShows() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }
        host.chat.showPanel(.share)
        #expect(await host.eventually { host.chat.attachedLeaf.frontScreen != nil })
        weak var first = host.chat.attachedLeaf.rootScreen
        host.chat.showPanel(.files)
        #expect(await host.eventually { host.chat.attachedLeaf.frontScreen is ChatFilePanelViewController })
        #expect(host.chat.attachedLeaf.keptIDs.isEmpty)
        #expect(await host.eventually { first == nil })
        host.chat.showTab(nil)
        #expect(await host.eventually { host.chat.attachedLeaf.frontScreen == nil })
        #expect(host.chat.attachedLeaf.keptIDs == [AnyHashable(ChatPanel.files)])
    }

    // MARK: - The width changes

    @Test func anOpenPanelBecomesATabAsTheWindowWidensAndLeavesThemAsItNarrows() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        let chat = host.chat
        chat.showPanel(.context)
        #expect(await host.eventually { host.sheet != nil })

        host.resize(to: .regular)
        #expect(await host.eventually {
            chat.attachedLeaf.frontScreen is ContextInspectorViewController && host.window.rootViewController?.presentedViewController == nil
        })
        #expect(chat.model.tabs.order == [.context])
        #expect(chat.model.tabs.shown == .context)
        chat.closePanel(.context)
        #expect(chat.model.panel == nil, "its Close works")
        #expect(chat.model.tabs.order.isEmpty)

        chat.showPanel(.files)
        chat.showPanel(.context)
        #expect(await host.eventually { chat.attachedLeaf.frontScreen is ContextInspectorViewController })
        host.resize(to: .compact)
        #expect(await host.eventually { host.sheet != nil && chat.attachedLeaf.frontScreen == nil })
        #expect(chat.model.panel == .context)
        #expect(chat.model.tabs.order == [.files])
        #expect(chat.model.tabs.shown == nil)
        chat.closePanel(.context)
        #expect(await host.eventually { host.window.rootViewController?.presentedViewController == nil })

        host.resize(to: .regular)
        #expect(await host.eventually { chat.attachedLeaf.keepLimit == 2 })
        #expect(chat.model.panel == nil, "what was closed stays closed")
        #expect(chat.model.tabs.order == [.files])
        #expect(chat.model.tabs.shown == nil)
        chat.showPanel(.context)
        #expect(chat.model.panel == .context)
        #expect(await host.eventually { chat.attachedLeaf.frontScreen is ContextInspectorViewController })
    }

    // MARK: - The iPad turns

    /// The real shell turns between the stack and split layouts by moving the
    /// pane host into another layout, without appearance calls: a chat's open
    /// panel stays open at every tab level.
    @Test(arguments: [ChatTabsSwitch.Level.off, .beside, .everywhere])
    func turningTheIPadKeepsTheChatsOpenPanel(level: ChatTabsSwitch.Level) async throws {
        ChatTabsSwitch.override = level
        defer { ChatTabsSwitch.override = nil }
        let serverId = "sha256:tabs-turn-\(UUID().uuidString)"
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
        })
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.sessionStore.upsert(makeTestSession(id: "s", workspaceId: "w", status: .stopped))
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 1133, height: 744)
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        window.traitOverrides.appRootEnvironment = root
        let shell = WorkspaceShellController(root: root)
        window.rootViewController = shell
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
        }
        func eventually(_ predicate: () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(6)) {
                window.layoutIfNeeded()
                return predicate()
            }
        }
        func find<T: UIViewController>(_ type: T.Type, in at: UIViewController) -> T? {
            if let found = at as? T { return found }
            for child in at.children {
                if let found = find(type, in: child) { return found }
            }
            return nil
        }
        #expect(await eventually { root.navigation.workspaceNavigationPresentation == .split })
        _ = root.navigation.open(
            .chat(.init(serverId: serverId, sessionId: "s", workspaceId: "w")), from: .external
        )
        #expect(await eventually { find(ChatRouteViewController.self, in: shell)?.chat?.opensPanelsBeside == true })
        try await Task.sleep(for: .seconds(1))
        let chat = try #require(find(ChatRouteViewController.self, in: shell)?.chat)
        let host = try #require(PaneHostController.hosting(chat))
        chat.showPanel(.files)
        #expect(await eventually { host.shownCompanion != nil })
        try await Task.sleep(for: .seconds(1))
        for (name, size, presentation) in [
            ("upright", CGSize(width: 744, height: 1133), WorkspaceNavigationPresentation.stack),
            ("side", CGSize(width: 1133, height: 744), WorkspaceNavigationPresentation.split),
        ] {
            window.frame.size = size
            #expect(
                await eventually { root.navigation.workspaceNavigationPresentation == presentation },
                "\(name): the shell did not change layout"
            )
            try await Task.sleep(for: .milliseconds(1500))
            window.layoutIfNeeded()
            #expect(find(ChatRouteViewController.self, in: shell)?.chat === chat, "\(name): the chat was rebuilt")
            #expect(
                host.shownCompanion != nil && chat.attachedLeaf.frontScreen != nil,
                "\(name): the open panel vanished while the chat still shows it"
            )
        }
    }

    @Test func aReaderKeepsItsPayloadAsTheWindowNarrows() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }
        host.chat.openTimelineReader(.document(content: .fromText("one", filePath: "one.md")))
        let hidden = try #require(host.chat.model.panel.flatMap(readerTarget))
        host.chat.keepTab(.reader(hidden))
        host.chat.openTimelineReader(.document(content: .fromText("two", filePath: "two.md")))
        let shown = try #require(host.chat.model.panel.flatMap(readerTarget))
        #expect(await host.eventually { host.chat.attachedLeaf.frontScreen is ChatReaderViewController })

        host.resize(to: .compact)
        #expect(await host.eventually { host.appNavigation.containsChatReader(shown) })
        host.chat.openTimelineReader(.document(content: .fromText("three", filePath: "three.md")))
        let payloads = host.appRoot.chatReaderPayloadStore
        #expect(payloads.payload(for: shown.id) != nil, "the pushed page reads it")
        #expect(payloads.payload(for: hidden.id) != nil, "the tab reads it once the window is wide again")
        #expect(host.chat.model.tabs.order == [.reader(hidden)])
    }

    @Test func theRememberedTabsAndTheOpenSheetComeTogether() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let navigation = SceneNavigation()
        let sessionId = "tabs-merge-\(UUID().uuidString)"
        let first = try await makeHost(
            horizontalSizeClass: .regular, appNavigation: navigation, sessionId: sessionId, ephemeral: false
        )
        first.chat.showPanel(.files)
        first.chat.showPanel(.git)
        first.hide()

        let second = try await makeHost(
            horizontalSizeClass: .compact, appNavigation: navigation, sessionId: sessionId, ephemeral: false
        )
        defer { second.hide() }
        second.chat.showPanel(.context)
        #expect(await second.eventually { second.sheet != nil })
        second.resize(to: .regular)
        #expect(await second.eventually { second.chat.model.tabs.order == [.files, .git, .context] }, "\(second.chat.model.tabs.order)")
        #expect(second.chat.model.panel == .context)
        #expect(second.chat.model.tabs.shown == .context)
    }

    // MARK: - Memory

    /// The memory outlives the chat, so it holds nothing of it: a remembered file's comments go to the chat now shown.
    @Test func aRememberedFileTabTakesTheCommentsOfTheNewChat() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let navigation = SceneNavigation()
        let sessionId = "tabs-comments-\(UUID().uuidString)"
        func scope(_ panel: ChatPanel?) -> ReviewCommentSelectionScope? {
            if case .timeline(let target)? = panel { return target.reviewCommentSelectionScope }
            return nil
        }
        weak var router: ReviewCommentSelectionRouter?
        func openAndLeave() async throws {
            let first = try await makeHost(
                horizontalSizeClass: .regular, appNavigation: navigation, sessionId: sessionId, ephemeral: false
            )
            let own = first.chat.reviewCommentSelectionRouter
            router = own
            first.chat.showPanel(.timeline(ChatTimelineDestinationRequest(
                destination: .commitDetail(sha: "abc123"), serverId: nil, workspaceId: "w1", sessionId: sessionId,
                reviewCommentSelectionScope: .activeSession(own), sourceView: first.chat.view, presenter: first.chat
            ).panelTarget))
            #expect(scope(first.chat.model.panel)?.router === own)
            first.hide()
        }
        try await openAndLeave()
        let stored = navigation.panes.chatTabs.tabs(for: ChatTabsKey(serverId: Self.serverId, sessionId: sessionId))
        #expect(stored?.order.count == 1)
        #expect(stored?.shown != nil && scope(stored?.shown) == nil, "the memory keeps no chat's router")

        let second = try await makeHost(
            horizontalSizeClass: .regular, appNavigation: navigation, sessionId: sessionId, ephemeral: false
        )
        defer { second.hide() }
        #expect(await second.eventually { second.chat.attachedLeaf.frontScreen is CommitDetailViewController })
        #expect(scope(second.chat.model.panel)?.router === second.chat.reviewCommentSelectionRouter)
        #expect(second.chat.model.panel == stored?.shown)
    }

    /// The lock takes the chat away and the unlock builds a new one: its tabs are there again, the same one over it.
    @Test func theTabsOutliveALock() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let serverId = "sha256:tabs-lock-\(UUID().uuidString)"
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
        })
        defer { routes.end() }
        let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "ready-server.test"))
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.sessionStore.upsert(makeTestSession(id: "s", workspaceId: "w", status: .stopped))
        let locks = ScopedLockService.shared, project = ScopedLockTarget.workspace(serverId: serverId, workspaceId: "w")
        let window = makeSceneWindow()
        window.traitOverrides.appRootEnvironment = root
        window.traitOverrides.horizontalSizeClass = .compact
        let route = ChatRouteViewController(target: .init(serverId: serverId, sessionId: "s", workspaceId: "w"), root: root)
        let stack = UINavigationController(rootViewController: UIViewController())
        stack.pushViewController(route, animated: false)
        let panes = PaneHostController(primary: stack, panes: root.navigation.panes)
        panes.traitOverrides.appRootEnvironment = root
        window.rootViewController = panes
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
            locks.forgetServer(serverId)
        }
        func eventually(_ predicate: () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(10)) {
                window.layoutIfNeeded()
                return predicate()
            }
        }
        #expect(await eventually { route.chat?.usesTabs == true })
        weak var before = route.chat
        before?.showPanel(.files)
        before?.showPanel(.outline)
        #expect(await eventually { before?.tabCoversChat == true })

        // At once: the chat may still be coming in, and then hears of no disappearance.
        locks.lock(project.scope)
        #expect(before?.attachedLeaf.holdsWork != true)
        #expect(await eventually { route.chat == nil && panes.shownCompanion == nil }, "nothing of the project stands over its cover")
        #expect(await eventually { before == nil }, "left: \(String(describing: before))")
        #expect(stack.interactivePopGestureRecognizer?.isEnabled == true)
        locks.noteCreated(project)
        #expect(await eventually { route.chat?.tabCoversChat == true })
        #expect(route.chat?.model.tabs.order == [.files, .outline])
        #expect(route.chat?.model.panel == .outline)
    }

    /// A panel closed while its chat is held under a lock closes its tab
    /// too: neither comes back with the chat.
    @Test(arguments: [ChatTabsSwitch.Level.off, .beside])
    func aPanelClosedWhileItsChatIsHeldUnderALockStaysClosedAfterUnlock(level: ChatTabsSwitch.Level) async throws {
        ChatTabsSwitch.override = level
        defer { ChatTabsSwitch.override = nil }
        let serverId = "sha256:tabs-closed-held-\(UUID().uuidString)"
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try mockJSONResponse(status: 404, json: #"{"error":"Not found"}"#, for: request)
        })
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId, apiClient: makeTestURLProtocolClient(host: "ready-server.test")
        )
        let connection = try #require(root.coordinator.connection(for: serverId))
        connection.sessionStore.upsert(makeTestSession(id: "s", workspaceId: "w", status: .stopped))
        let locks = ScopedLockService.shared
        let project = ScopedLockTarget.workspace(serverId: serverId, workspaceId: "w")
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 1133, height: 744)
        window.traitOverrides.appRootEnvironment = root
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        let route = ChatRouteViewController(
            target: .init(serverId: serverId, sessionId: "s", workspaceId: "w"), root: root
        )
        let stack = UINavigationController(rootViewController: UIViewController())
        stack.pushViewController(route, animated: false)
        let panes = PaneHostController(primary: stack, panes: root.navigation.panes)
        panes.traitOverrides.appRootEnvironment = root
        root.navigation.paneArea = panes
        window.rootViewController = panes
        window.makeKeyAndVisible()
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
            locks.forgetServer(serverId)
        }
        func eventually(_ predicate: () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(6)) {
                window.layoutIfNeeded()
                return predicate()
            }
        }
        #expect(await eventually { route.chat?.opensPanelsBeside == true })
        let chat = try #require(route.chat)
        chat.showPanel(.files)
        #expect(await eventually { panes.shownCompanion != nil })
        let field = UITextView(frame: CGRect(x: 20, y: 300, width: 300, height: 80))
        field.text = "Half a thought"
        try #require(chat.attachedLeaf.frontScreen?.view).addSubview(field)

        locks.lock(project.scope)
        #expect(await eventually {
            route.chat == nil && route.children.contains { $0 is ScopedLockCoverViewController }
        }, "the chat stayed under the lock")
        chat.closePanel(.files)
        #expect(chat.model.panel == nil)
        #expect(chat.model.tabs.order.isEmpty && chat.model.tabs.shown == nil, "the closed panel's tab stayed open")

        locks.noteCreated(project)
        #expect(await eventually {
            route.chat === chat && chat.opensPanelsBeside && panes.shownCompanion == nil && chat.attachedLeaf.rootScreen == nil
        }, "the closed panel came back after the unlock")
        #expect(chat.model.panel == nil && chat.model.tabs.order.isEmpty)
    }

    @Test func tabsAreRememberedPerSessionWithoutReadersOrShareAndIncognitoNeverStoresThem() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let appNavigation = SceneNavigation()
        let sessionId = "tabs-memory-\(UUID().uuidString)"

        let first = try await makeHost(
            horizontalSizeClass: .regular,
            appNavigation: appNavigation,
            sessionId: sessionId,
            ephemeral: false
        )
        first.chat.showPanel(.files)
        first.chat.showPanel(.git)
        first.chat.showPanel(.outline)
        first.chat.showPanel(.share)
        first.chat.openTimelineReader(.document(content: .fromText("read", filePath: "read.md")))
        first.chat.showTab(.git)
        #expect(first.chat.model.tabs.shown == .git)
        first.hide()

        let second = try await makeHost(
            horizontalSizeClass: .regular,
            appNavigation: appNavigation,
            sessionId: sessionId,
            ephemeral: false
        )
        let restored = await waitForMainActorCondition(timeout: .seconds(5)) {
            second.chat.model.tabs.order == [.files, .git, .outline]
        }
        #expect(restored, "the second chat starts with the remembered tabs: \(second.chat.model.tabs.order)")
        #expect(second.chat.model.tabs.shown == .git)
        #expect(second.chat.model.panel == .git)
        #expect(!second.chat.model.tabs.order.contains(.share))
        #expect(!second.chat.model.tabs.order.contains { readerTarget($0) != nil })
        second.hide()

        let other = try await makeHost(
            horizontalSizeClass: .regular,
            appNavigation: appNavigation,
            sessionId: "tabs-other-\(UUID().uuidString)",
            ephemeral: false
        )
        #expect(other.chat.model.tabs.order.isEmpty)
        #expect(other.chat.model.panel == nil)
        other.hide()

        let incognitoId = "tabs-incognito-\(UUID().uuidString)"
        let incognito = try await makeHost(
            horizontalSizeClass: .regular,
            appNavigation: appNavigation,
            sessionId: incognitoId,
            ephemeral: true
        )
        incognito.chat.showPanel(.files)
        #expect(incognito.chat.model.tabs.order == [.files])
        #expect(appNavigation.panes.chatTabs.tabs(for: ChatTabsKey(serverId: Self.serverId, sessionId: incognitoId)) == nil)

        var seeded = ChatTabs<ChatPanel>()
        _ = seeded.open(.files, preview: false)
        let key = ChatTabsKey(serverId: Self.serverId, sessionId: incognitoId)
        appNavigation.panes.chatTabs.store(seeded, for: key)
        IncognitoSessionEnd(
            sessionId: incognitoId,
            serverId: Self.serverId,
            scope: nil,
            apiClient: nil,
            sessionStore: incognito.chat.sessionStore,
            navigation: appNavigation
        ).forgetLocally()
        #expect(appNavigation.panes.chatTabs.tabs(for: key) == nil, "ending an incognito chat forgets its key")
        incognito.hide()
    }

    // MARK: - Reveal

    @Test func openingSessionRevealsTheChatUnderACoveringTabAndKeepsBesideUnchanged() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let compact = try await makeHost(horizontalSizeClass: .compact)
        defer { compact.hide() }

        compact.chat.showPanel(.outline)
        let covered = await waitForMainActorCondition(timeout: .seconds(5)) {
            compact.window.layoutIfNeeded()
            return compact.chat.attachedLeaf.isUnderBar
        }
        #expect(covered)
        compact.appNavigation.panes.openChat(compact.chat.sessionId, at: nil)
        let revealed = await waitForMainActorCondition(timeout: .seconds(5)) {
            compact.chat.model.panel == nil && compact.chat.model.tabs.shown == nil
        }
        #expect(revealed)
        #expect(compact.chat.model.tabs.order == [.outline], "the reveal hides the tab without closing it")

        ChatTabsSwitch.override = .beside
        let wide = try await makeHost(horizontalSizeClass: .regular)
        defer { wide.hide() }
        wide.chat.showPanel(.outline)
        wide.appNavigation.panes.openChat(wide.chat.sessionId, at: nil)
        let consumed = await waitForMainActorCondition(timeout: .seconds(5)) {
            !wide.appNavigation.panes.pendingReveal(for: wide.chat.sessionId)
        }
        #expect(consumed)
        #expect(wide.chat.model.panel == .outline, "a panel beside the chat is not changed by the reveal")
        #expect(wide.chat.model.tabs.order == [.outline])
        #expect(wide.chat.model.tabs.shown == .outline)
    }

    /// A notification opens a chat that is not on screen yet: neither the tab it remembers nor the panel a relaunch
    /// brings back comes over it.
    @Test func aChatOpenedByANotificationShowsItself() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let navigation = SceneNavigation()
        let sessionId = "tabs-notified-\(UUID().uuidString)"
        let first = try await makeHost(
            horizontalSizeClass: .compact, appNavigation: navigation, sessionId: sessionId, ephemeral: false
        )
        first.chat.showPanel(.outline)
        first.hide()

        navigation.panes.openPanel(.git(workspace: "w1", worktree: nil), beside: sessionId)
        navigation.panes.openChat(sessionId, at: nil)
        let second = try await makeHost(
            horizontalSizeClass: .compact, appNavigation: navigation, sessionId: sessionId, ephemeral: false
        )
        #expect(await second.eventually { second.chat.model.tabs.order == [.outline] })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) {
            second.window.layoutIfNeeded()
            return second.chat.model.panel == nil && !second.chat.tabCoversChat
        })
        #expect(second.chat.model.tabs.order == [.outline])

        second.hide()

        // Beside the chat they are in nobody's way.
        ChatTabsSwitch.override = .beside
        navigation.panes.openPanel(.git(workspace: "w1", worktree: nil), beside: sessionId)
        navigation.panes.openChat(sessionId, at: nil)
        let wide = try await makeHost(
            horizontalSizeClass: .regular, appNavigation: navigation, sessionId: sessionId, ephemeral: false
        )
        defer { wide.hide() }
        #expect(await wide.eventually { wide.chat.model.panel == .git })
    }

    @Test func revealDoesNotCloseAPanelALinkJustAskedFor() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }

        host.chat.showPanel(.outline)
        let covered = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.isUnderBar
        }
        #expect(covered)

        let panes = host.appNavigation.panes
        panes.openPanel(.git(workspace: "w1", worktree: nil), beside: host.chat.sessionId)
        panes.openChat(host.chat.sessionId, at: nil, withPanel: true)
        let opened = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.chat.model.panel == .git
        }
        #expect(opened, "the link's Git panel opens as a tab")
        try await Task.sleep(for: .milliseconds(150))
        #expect(host.chat.model.panel == .git, "the reveal must not hide the panel the link asked for")
        #expect(host.chat.model.tabs.order.contains(.git))

        // The real link order: the panel opens while the server answer is
        // still awaited, and the chat note arrives after it.
        host.chat.showTab(.outline)
        let outlineCovered = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.model.panel == .outline && host.chat.attachedLeaf.isUnderBar
        }
        #expect(outlineCovered)
        panes.openPanel(.git(workspace: "w1", worktree: nil), beside: host.chat.sessionId)
        let reopened = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.chat.model.panel == .git && host.chat.attachedLeaf.rootScreen is GitPanelViewController
        }
        #expect(reopened)
        panes.openChat(host.chat.sessionId, at: nil, withPanel: true)
        try await Task.sleep(for: .milliseconds(150))
        #expect(host.chat.model.panel == .git, "a late chat note must not hide the panel link the chat already opened")
    }

    // MARK: - The tab limit and work

    @Test func aNinthTabClosesTheOneShownLongestAgoExceptOneWithWords() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.showPanel(.files)
        let mounted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.chat.attachedLeaf.rootScreen is ChatFilePanelViewController
        }
        #expect(mounted, "the Files panel mounts before the tab limit is measured")
        let filesScreen = try #require(host.chat.attachedLeaf.rootScreen)
        let field = UITextView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        field.isEditable = true
        field.text = "Half a thought"
        filesScreen.view.addSubview(field)
        #expect(host.chat.attachedLeaf.workIDs.contains(AnyHashable(ChatPanel.files)), "the Files tab holds words now")

        for panel: ChatPanel in [.git, .outline, .context, .panel("1"), .panel("2"), .panel("3"), .panel("4")] {
            host.chat.showPanel(panel)
        }
        #expect(host.chat.model.tabs.order.count == 8)
        #expect(host.chat.model.tabs.shown == .panel("4"))

        host.chat.showPanel(.panel("5"))
        #expect(host.chat.model.tabs.order.count == 8)
        #expect(host.chat.model.tabs.order.contains(.files), "the tab holding words stays")
        #expect(!host.chat.model.tabs.order.contains(.git), "the tab shown longest ago that can close goes")
        #expect(host.chat.model.tabs.shown == .panel("5"))
    }

    // MARK: - Reader payloads

    @Test func closingAReadersTabRemovesItsPayload() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.openTimelineReader(.document(content: .fromText("hello", filePath: "notes.md")))
        let panel = try #require(host.chat.model.tabs.order.first)
        let target = try #require(readerTarget(panel))
        #expect(host.appRoot.chatReaderPayloadStore.payload(for: target.id) != nil)

        host.chat.closeTab(panel)
        #expect(host.chat.model.tabs.order.isEmpty)
        #expect(host.chat.model.panel == nil)
        #expect(host.appRoot.chatReaderPayloadStore.payload(for: target.id) == nil)
    }

    @Test func aSecondReaderKeepsTheFirstPayloadWhileTheFirstTabIsKept() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.openTimelineReader(.document(content: .fromText("one", filePath: "one.md")))
        let firstPanel = try #require(host.chat.model.tabs.order.first)
        let firstTarget = try #require(readerTarget(firstPanel))
        host.chat.keepTab(firstPanel)

        host.chat.openTimelineReader(.document(content: .fromText("two", filePath: "two.md")))
        #expect(host.chat.model.tabs.order.count == 2)
        #expect(host.chat.model.tabs.order.contains(firstPanel))
        #expect(host.appRoot.chatReaderPayloadStore.payload(for: firstTarget.id) != nil)
    }
}
