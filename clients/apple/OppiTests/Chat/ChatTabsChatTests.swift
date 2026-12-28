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

    /// The bar is glass, and the tab begins under it: what lies behind the bar is the tab's color, not the chat's text.
    @Test func theBarOverATabShowsNothingOfTheChat() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        let chat = try #require(host.chat.view)
        #expect(chat.safeAreaInsets.top > 1)
        func hidesText() -> Bool {
            let bar = CGRect(x: 1, y: 1, width: chat.bounds.width - 2, height: chat.safeAreaInsets.top - 2)
            let text = chat.subviews.firstIndex { $0 is UICollectionView } ?? chat.subviews.count
            return chat.subviews.dropFirst(text + 1).contains {
                !$0.isHidden && $0.frame.contains(bar) && $0.backgroundColor == chat.backgroundColor
            }
        }
        #expect(!hidesText(), "at the chat its text runs under the bar")

        host.chat.showPanel(.files)
        #expect(await host.eventually { host.chat.tabCoversChat && hidesText() })

        host.chat.showTab(nil)
        #expect(await host.eventually { !host.chat.tabCoversChat && !hidesText() })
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
        #expect(host.chat.attachedLeaf.frontScreen?.navigationItem.leftBarButtonItem == nil, "a tab root has no close item")
        host.chat.closeOutline()
        #expect(host.chat.model.panel == .files)
        #expect(await host.eventually { !host.chat.timeline.holdsNavigationArrival })
        #expect(await host.eventually { host.chat.attachedLeaf.frontScreen is ChatFilePanelViewController })

        host.chat.closePanel(.files)
        host.chat.showPanel(.outline)
        #expect(await host.eventually { host.chat.attachedLeaf.frontScreen is SessionOutlineViewController })
        host.chat.closeOutline()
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

    /// With the system's bar at the side there is no bar to draw tabs in: a panel beside the chat has its own.
    @Test(arguments: [UIUserInterfaceSizeClass.compact, .regular])
    func aBarAtTheSideTakesTheTabs(sizeClass: UIUserInterfaceSizeClass) async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: sizeClass)
        defer { host.hide() }
        #expect(host.chat.usesTabs)
        host.window.standBarAtTheSide()
        try #require(SystemVerticalBar.traitIsActive(host.chat.traitCollection))
        #expect(!host.chat.usesTabs)

        host.chat.showPanel(.context)
        guard sizeClass == .regular else {
            #expect(await host.eventually { host.sheet != nil })
            return
        }
        #expect(await host.eventually { host.chat.attachedLeaf.rootScreen is ContextInspectorViewController })
        let panel = try #require(host.chat.attachedLeaf.rootScreen)
        #expect(panel.navigationController?.isNavigationBarHidden == false)
        #expect(panel.navigationItem.leftBarButtonItem?.accessibilityIdentifier == "chat.context.close")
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

    /// The question names what is written, so it does not stand over the lock's cover: gone with it, it is Keep.
    @Test func aLockClosesTheQuestionAndKeepsTheWords() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let serverId = "sha256:tabs-question-lock-\(UUID().uuidString)"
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
        let chat = try #require(route.chat)
        chat.showPanel(.files)
        #expect(await eventually { chat.tabCoversChat && chat.attachedLeaf.frontScreen != nil })
        addWords(to: try #require(chat.attachedLeaf.frontScreen))
        chat.closeTab(.files)
        #expect(await eventually { panes.presentedViewController is UIAlertController && panes.presentedViewController?.isBeingPresented == false })

        locks.lock(project.scope)
        #expect(await eventually { route.chat == nil && panes.presentedViewController == nil }, "nothing stands over the cover")
        locks.noteCreated(project)
        #expect(await eventually { route.chat?.tabCoversChat == true })
        #expect(route.chat === chat && chat.model.tabs.order == [.files])
        #expect(chat.attachedLeaf.workIDs.contains(AnyHashable(ChatPanel.files)), "the words are kept")
        chat.closeTab(.files)
        #expect(await eventually { panes.presentedViewController is UIAlertController }, "and are asked for again")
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

    // MARK: - Discarding words and VoiceOver

    private func addWords(to screen: UIViewController) {
        let field = UITextView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        field.isEditable = true
        field.text = "Half a thought"
        screen.view.addSubview(field)
    }

    private func alert(in host: Host) async -> UIAlertController? {
        var found: UIAlertController?
        _ = await waitForMainActorCondition(timeout: .seconds(3)) {
            guard let alert = host.window.rootViewController?.presentedViewController as? UIAlertController,
                  !alert.isBeingPresented else { return false }
            found = alert
            return true
        }
        return found
    }

    private func tap(_ title: String, on alert: UIAlertController) async throws {
        let action = try #require(alert.actions.first { $0.title == title })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let block = unsafeBitCast(try #require(action.value(forKey: "handler") as AnyObject?), to: Handler.self)
        alert.dismiss(animated: false)
        block(action)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { alert.presentingViewController == nil })
    }

    @Test func closingOtherTabsOrAllAsksOnceBeforeDiscardingWords() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.showPanel(.files)
        #expect(await host.eventually { host.chat.attachedLeaf.rootScreen is ChatFilePanelViewController })
        addWords(to: try #require(host.chat.attachedLeaf.rootScreen))
        #expect(host.chat.attachedLeaf.workIDs.contains(AnyHashable(ChatPanel.files)))
        host.chat.showPanel(.outline)
        #expect(await host.eventually { host.chat.attachedLeaf.rootScreen is SessionOutlineViewController })
        host.window.layoutIfNeeded()
        host.chat.updateProperties()
        host.window.layoutIfNeeded()
        let bar = host.chat.barItems.titleTabs

        bar.onCloseOthers?("outline")
        let others = try #require(await alert(in: host))
        #expect(others.title == "Discard what you wrote in Files?")
        #expect(others.actions.map(\.title) == ["Discard", "Keep"])
        try await tap("Keep", on: others)
        #expect(host.chat.model.tabs.order == [.files, .outline], "Keep leaves the tab open")

        bar.onCloseAll?()
        let all = try #require(await alert(in: host))
        #expect(all.title == "Discard what you wrote in Files?", "Close All asks once")
        try await tap("Discard", on: all)
        #expect(await host.eventually { host.chat.model.tabs.order.isEmpty && host.chat.model.panel == nil })
        #expect(host.window.rootViewController?.presentedViewController == nil, "one question, not one per tab")
    }

    @Test func closingATabWithWordsByBackOrXAsksAndWithoutWordsItDoesNot() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }

        host.chat.showPanel(.files)
        #expect(await host.eventually {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.rootScreen is ChatFilePanelViewController
        })
        addWords(to: try #require(host.chat.attachedLeaf.rootScreen))
        #expect(host.chat.attachedLeaf.workIDs.contains(AnyHashable(ChatPanel.files)))

        host.chat.navigateBackFromChat()
        let back = try #require(await alert(in: host))
        #expect(back.title == "Discard what you wrote in Files?")
        #expect(back.actions.map(\.title) == ["Discard", "Keep"])
        try await tap("Keep", on: back)
        #expect(host.chat.model.tabs.order == [.files], "Keep holds the covering tab")

        host.chat.closeTab(.files)
        let close = try #require(await alert(in: host))
        #expect(close.title == "Discard what you wrote in Files?")
        try await tap("Discard", on: close)
        #expect(await host.eventually { host.chat.model.tabs.order.isEmpty && host.chat.model.panel == nil })

        host.chat.showPanel(.outline)
        #expect(await host.eventually {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.rootScreen is SessionOutlineViewController
        })
        host.chat.closeTab(.outline)
        #expect(await host.eventually { host.chat.model.tabs.order.isEmpty })
        #expect(host.window.rootViewController?.presentedViewController == nil, "nothing asks without words")
    }

    /// A view's button in the bar and the keyboard's Close close what is shown: they ask as its × does.
    @Test func closingTheShownPanelByItsBarButtonAsksToo() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }
        host.chat.toggleContextPanel()
        #expect(await host.eventually { host.chat.attachedLeaf.rootScreen is ContextInspectorViewController && host.chat.opensPanelsBeside })
        addWords(to: try #require(host.chat.attachedLeaf.rootScreen))

        host.chat.toggleContextPanel()
        let again = try #require(await alert(in: host), "a second tap on its button asks")
        try await tap("Keep", on: again)
        #expect(host.chat.model.panel == .context && host.chat.model.tabs.order == [.context])

        host.chat.showPanel(nil)
        let close = try #require(await alert(in: host))
        try await tap("Discard", on: close)
        #expect(await host.eventually { host.chat.model.tabs.order.isEmpty && host.chat.model.panel == nil })
    }

    /// Back from a page over a tab's first, by the button and by the swipe.
    @Test func goingBackFromADeeperPageWithWordsAsks() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        host.chat.showPanel(.files)
        #expect(await host.eventually { host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.rootScreen != nil })
        let root = try #require(host.chat.attachedLeaf.rootScreen)
        let stack = try #require(root.navigationController)
        let page = UIViewController()
        page.title = "Notes"
        stack.pushViewController(page, animated: false)
        #expect(await host.eventually { stack.topViewController === page && stack.transitionCoordinator == nil })
        let swipe = try #require(stack.interactivePopGestureRecognizer)
        let delegate = try #require(swipe.delegate)
        #expect(delegate.gestureRecognizerShouldBegin?(swipe) == true, "without words it goes back")
        addWords(to: page)

        host.chat.navigateBackFromChat()
        let back = try #require(await alert(in: host))
        #expect(back.title == "Discard what you wrote in Notes?")
        try await tap("Keep", on: back)
        #expect(stack.topViewController === page)

        #expect(delegate.gestureRecognizerShouldBegin?(swipe) == false)
        let swiped = try #require(await alert(in: host))
        try await tap("Discard", on: swiped)
        #expect(await host.eventually { stack.topViewController === root })
        #expect(host.chat.model.tabs.order == [.files], "the tab stays")

        stack.pushViewController(page, animated: false)
        #expect(await host.eventually { stack.topViewController === page && stack.transitionCoordinator == nil })
        #expect(stack.accessibilityPerformEscape(), "VoiceOver's scrub is a way back too")
        try await tap("Keep", on: #require(await alert(in: host)))
        #expect(stack.topViewController === page)
    }

    enum Reader: CaseIterable {
        case file, review
    }

    /// The readers have a swipe of their own, which the stack's does not stop.
    @Test(arguments: Reader.allCases)
    func aReadersOwnSwipeAsksBeforeItTakesACommentWithIt(reader: Reader) async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard let path = request.url?.path else { return nil }
            if path.hasSuffix("/quick-actions") {
                return try mockJSONResponse(encoding: WorkspaceQuickActionsResponse(actions: []), for: request)
            }
            if path.hasSuffix("/diff") {
                return try mockJSONResponse(json: """
                {"workspaceId": "w1", "path": "Sources/App.swift", "baselineText": "let a = 1",
                 "currentText": "let a = 2", "addedLines": 1, "removedLines": 1,
                 "hunks": [{"oldStart": 1, "oldCount": 1, "newStart": 1, "newCount": 1, "lines": [
                   {"kind": "removed", "text": "let a = 1", "oldLine": 1, "newLine": null, "spans": null},
                   {"kind": "added", "text": "let a = 2", "oldLine": null, "newLine": 1, "spans": null}]}]}
                """, for: request)
            }
            guard path.hasSuffix("App.swift") || path == "/files/current" else { return nil }
            return try mockBinaryResponse(contentType: "text/plain", body: Data("let a = 2\n".utf8), for: request)
        })
        defer { routes.end() }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        host.chat.showPanel(.git)
        #expect(await host.eventually { host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.rootScreen != nil })
        let root = try #require(host.chat.attachedLeaf.rootScreen)
        let stack = try #require(root.navigationController)

        let page: UIViewController
        switch reader {
        case .file:
            page = FileViewerViewController(
                configuration: .init(workspaceId: "w1", filePath: "Sources/App.swift", fileName: "App.swift", chromeMode: .pushed),
                services: .init(apiClient: makeTestURLProtocolClient())
            )
        case .review:
            let connection = ServerConnection()
            connection.setAPIClientForTesting(makeTestURLProtocolClient())
            page = WorkspaceReviewFileDetailViewController(
                configuration: .init(
                    workspaceId: "w1", selectedSessionId: "session-1",
                    file: GitFileStatus(status: " M", path: "Sources/App.swift", addedLines: 1, removedLines: 1).toReviewFile()
                ),
                connection: connection, navigation: host.appNavigation, hostedInPanel: true
            )
        }
        stack.pushViewController(page, animated: false)
        /// Its recognizers, once what they lie on is drawn.
        func swipes() -> [(HorizontalBackSwipeGestureInstaller, UIView)] {
            timelineAllViews(in: page.view).flatMap { view in
                (view.gestureRecognizers ?? []).compactMap { ($0.delegate as? HorizontalBackSwipeGestureInstaller).map { ($0, view) } }
            }
        }
        #expect(await host.eventually {
            stack.topViewController === page && stack.transitionCoordinator == nil && !swipes().isEmpty
                && timelineAllTextViews(in: page.view).contains { timelineRenderedText(of: $0).contains("let a = 2") }
        }, "\(reader) shows the file")
        func edge(_ view: UIView) -> CGPoint { CGPoint(x: 5, y: view.bounds.midY) }
        let (swipe, text) = try #require(swipes().last {
            $0.0.shouldBeginNavigationSwipe(velocity: CGPoint(x: 900, y: 0), in: $0.1, touchLocationInHost: edge($0.1))
        })
        func swipeBack(withTheStacks: Bool = false) {
            // The stack's own hears the same finger first.
            if withTheStacks, let pop = stack.interactivePopGestureRecognizer { _ = pop.delegate?.gestureRecognizerShouldBegin?(pop) }
            swipe.handleNavigationSwipeEnded(
                translation: CGSize(width: 200, height: 0), in: text, touchLocationInHost: edge(text)
            )
        }
        ReviewCommentInlineDraftPresenter.present(
            sourceView: text,
            request: ReviewCommentSelectionRequest(
                selectedText: "let a", source: ReviewCommentSourceContext(sessionId: "s", surface: .fullScreenCode)
            ),
            router: ReviewCommentSelectionRouter(dispatch: { _ in }, inlineSave: { _, _ in true }),
            text: "Half a comment"
        )

        swipeBack(withTheStacks: true)
        let question = try #require(await alert(in: host))
        #expect(question.presentedViewController == nil, "one swipe is one question")
        try await tap("Keep", on: question)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { stack.topViewController === page })
        #expect(timelineAllTextViews(in: page.view).contains { $0.text == "Half a comment" })

        swipeBack()
        try await tap("Discard", on: #require(await alert(in: host)))
        #expect(await host.eventually { stack.topViewController === root })
    }

    /// The bubble a held line opens, in the page it was opened on: the swipe and Back ask alike.
    @Test func aCommentBeingWrittenIsAskedForBeforeItsPageGoesBack() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        host.chat.showPanel(.git)
        #expect(await host.eventually { host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.rootScreen != nil })
        let stack = try #require(host.chat.attachedLeaf.rootScreen?.navigationController)
        let page = UIViewController()
        page.title = "layout.py"
        stack.pushViewController(page, animated: false)
        #expect(await host.eventually { stack.topViewController === page && stack.transitionCoordinator == nil })
        ReviewCommentInlineDraftPresenter.present(
            sourceView: page.view,
            request: ReviewCommentSelectionRequest(
                selectedText: "ROWS", source: ReviewCommentSourceContext(sessionId: "s", surface: .fullScreenDiff)
            ),
            router: ReviewCommentSelectionRouter(dispatch: { _ in }, inlineSave: { _, _ in true }),
            text: "Half a comment"
        )

        host.chat.navigateBackFromChat()
        try await tap("Keep", on: #require(await alert(in: host)))
        #expect(stack.topViewController === page)
        let swipe = try #require(stack.interactivePopGestureRecognizer)
        #expect(swipe.delegate?.gestureRecognizerShouldBegin?(swipe) == false)
        try await tap("Discard", on: #require(await alert(in: host)))
        #expect(await host.eventually { stack.topViewController !== page })
    }

    private final class Editor: UIViewController, HoldsUnsavedWork {
        var mayDiscardWork = true
        var discarded = 0
        func discardWork() { discarded += 1 }
    }

    /// Discard is said of the work, so what the page keeps of it for another time goes too, from Back and from ×.
    @Test func discardDropsWhatThePageKeepsAndKeepDoesNot() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        host.chat.showPanel(.files)
        #expect(await host.eventually { host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.rootScreen != nil })
        let stack = try #require(host.chat.attachedLeaf.rootScreen?.navigationController)
        // The editor lies inside the file's page.
        func open() async -> (page: UIViewController, editor: Editor) {
            let page = UIViewController(), editor = Editor()
            page.addChild(editor)
            page.view.addSubview(editor.view)
            editor.didMove(toParent: page)
            addWords(to: editor)
            stack.pushViewController(page, animated: false)
            #expect(await host.eventually { stack.topViewController === page && stack.transitionCoordinator == nil })
            return (page, editor)
        }

        let first = await open()
        host.chat.navigateBackFromChat()
        try await tap("Keep", on: #require(await alert(in: host)))
        #expect(first.editor.discarded == 0)
        first.editor.mayDiscardWork = false
        host.chat.navigateBackFromChat()
        try await tap("Discard", on: #require(await alert(in: host)))
        #expect(first.editor.discarded == 0 && stack.topViewController === first.page, "a save under way holds it")
        first.editor.mayDiscardWork = true
        host.chat.navigateBackFromChat()
        try await tap("Discard", on: #require(await alert(in: host)))
        #expect(await host.eventually { stack.topViewController !== first.page })
        #expect(first.editor.discarded == 1)

        let second = await open()
        host.chat.closeTab(.files)
        try await tap("Discard", on: #require(await alert(in: host)))
        #expect(await host.eventually { host.chat.model.tabs.order.isEmpty })
        #expect(second.editor.discarded == 1)
    }

    /// The viewer's own editor: a file opened to be edited and left as it was has nothing to ask about.
    @Test func anUntouchedFileIsLeftUnasked() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let info = """
        {"name":"Test","version":"1.0","uptime":1,"os":"darwin","arch":"arm64","hostname":"test","nodeVersion":"22","piVersion":"1",
         "configVersion":1,"capabilities":{"currentFiles":{"version":1},"workspaceFileEditing":{"version":1,"maxBytes":1048576}},
         "stats":{"workspaceCount":0,"activeSessionCount":0,"totalSessionCount":0,"skillCount":0,"modelCount":0}}
        """
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard let url = request.url else { return nil }
            if url.path == "/server/info" { return try mockJSONResponse(json: info, for: request) }
            guard url.path == "/files/current", let answer = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "text/plain", "ETag": "\"sha256-\(String(repeating: "a", count: 64))\""]
            ) else { return nil }
            return (Data("Prune in April.\n".utf8), answer)
        })
        defer { routes.end() }
        let client = makeTestURLProtocolClient()
        _ = try await client.serverInfo()
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        host.chat.showPanel(.files)
        #expect(await host.eventually { host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.rootScreen != nil })
        let root = try #require(host.chat.attachedLeaf.rootScreen)
        let stack = try #require(root.navigationController)
        func edit() async throws -> CodeEditorTextView {
            let page = FileViewerViewController(
                configuration: .init(
                    workspaceId: "w1", serverId: UUID().uuidString, filePath: "notes.txt", fileName: "notes.txt", chromeMode: .pushed
                ),
                services: .init(apiClient: client)
            )
            stack.pushViewController(page, animated: false)
            #expect(await host.eventually { stack.topViewController === page && stack.transitionCoordinator == nil })
            await page.waitForLoadForTesting()
            page.beginEditingForTesting()
            func field() -> CodeEditorTextView? { timelineAllViews(in: page.view).lazy.compactMap { $0 as? CodeEditorTextView }.first }
            #expect(await host.eventually { field()?.text == "Prune in April.\n" })
            return try #require(field())
        }

        _ = try await edit()
        host.chat.navigateBackFromChat()
        #expect(await host.eventually { stack.topViewController === root })
        #expect(host.window.rootViewController?.presentedViewController == nil)

        try await edit().insertText("Water twice.")
        host.chat.navigateBackFromChat()
        try await tap("Discard", on: #require(await alert(in: host)))
        #expect(await host.eventually { stack.topViewController === root })
    }

    enum Staging: CaseIterable {
        case thing, review, gitComment, selection, editorText, markup
    }

    /// What goes into the message field from a tab over the chat brings the chat to the front with it, where the field
    /// is seen and typed in. The tab stays open.
    @Test(arguments: Staging.allCases, [false, true])
    func whatGoesIntoTheMessageFieldShowsTheChat(staging: Staging, isPadUpright: Bool) async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: isPadUpright ? .regular : .compact)
        defer { host.hide() }
        if isPadUpright { host.window.frame = CGRect(x: 0, y: 0, width: 744, height: 1133) }
        let chat = host.chat
        let tab: ChatPanel = staging == .review || staging == .gitComment ? .git : .files
        chat.showPanel(tab)
        #expect(await host.eventually { chat.tabCoversChat && chat.attachedLeaf.frontScreen != nil && chat.view.accessibilityElementsHidden })

        switch staging {
        case .thing:
            let chip = ThingCard(title: "Harvest day", symbol: "leaf", type: "Canvas", link: "oppi://thing/harvest?server=\(Self.serverId)")
            chat.connection.currentServerId = Self.serverId
            host.appNavigation.panes.hand(chip, to: chat.sessionId)
        case .review: chat.gitPanelOptions(hostedInPanel: true).onReviewInCurrentSession?("Read this again.", [])
        case .gitComment, .selection:
            let scope = staging == .selection ? .activeSession(chat.reviewCommentSelectionRouter)
                : chat.gitPanelOptions(hostedInPanel: true).fileDetailReviewCommentScope
            guard case .activeSession(let router) = scope else { return #expect(Bool(false), "comments go to this chat") }
            router.dispatch(ReviewCommentSelectionRequest(
                selectedText: "let a", source: ReviewCommentSourceContext(sessionId: chat.sessionId, surface: .fullScreenCode)
            ))
        case .editorText: chat.applyExtensionEditorText("Read this again.")
        case .markup:
            let picture = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
            let attachment = PendingImage.from(data: Data(), mimeType: "image/png", image: picture).pendingAttachment
            #expect(chat.canvasDestination.accept(attachment: attachment, recognizedText: ""))
        }
        #expect(await host.eventually { !chat.tabCoversChat && !chat.view.accessibilityElementsHidden })
        #expect(chat.model.tabs.order == [tab] && chat.model.tabs.shown == nil, "the tab stays open")
        let field = chat.composer.bar.textView
        #expect(await host.eventually { field.isFirstResponder == (staging != .markup) })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { field.isFirstResponder == (staging != .markup) })
        #expect(!chat.composerDraftController.text.isEmpty || staging != .review && staging != .editorText)
        #expect(chat.composerDraftController.repoPointers.compactMap(\.thing).count == (staging == .thing ? 1 : 0))
    }

    /// An open editor whose words are saved has nothing to ask about; one with a letter more has.
    @Test func aSavedEditorIsNotAskedFor() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        let tags = AsyncStream.makeStream(of: String.self)
        defer { tags.continuation.finish() }
        let saved = "\"sha256-\(String(repeating: "b", count: 64))\""
        let transport = WorkspaceFileEditTransport(read: { _ in .failed }, write: { [answers = tags.stream] _, _, _ in
            for await tag in answers { return .saved(etag: tag) }
            return .notSent
        })
        let opened = WorkspaceFileEditSession(
            identity: .init(serverId: "srv", workspaceId: "w1", worktreeId: nil, path: "race.txt"),
            disk: .init(bytes: Data("Alpha\n".utf8), etag: "\"sha256-\(String(repeating: "a", count: 64))\""),
            maxBytes: 1_024,
            transport: transport,
            draftStore: WorkspaceFileDraftStore(
                directory: FileManager.default.temporaryDirectory.appending(path: "tab-drafts-\(UUID().uuidString)")
            ),
            idleDelay: .milliseconds(20),
            isAutoSaveOn: { true }
        )
        let session = try #require(opened)
        let editor = DocumentEditEditorPage(
            session: session, checkoutSubtitle: nil, reviewCommentSelectionScope: nil,
            onDone: {}, onReplaced: {}, onTogglePreview: {}, makePreview: { _ in UIViewController() },
            saveConfirmationName: "race.txt", onUseDisk: {}
        )
        host.chat.showPanel(.files)
        #expect(await host.eventually { host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.rootScreen != nil })
        let stack = try #require(host.chat.attachedLeaf.rootScreen?.navigationController)
        // As a file's page holds it.
        let page = UIViewController()
        page.addChild(editor)
        page.view.addSubview(editor.view)
        editor.didMove(toParent: page)
        stack.pushViewController(page, animated: false)
        #expect(await host.eventually { stack.topViewController === page && stack.transitionCoordinator == nil })

        editor.editor.textView.insertText("Delta")
        host.chat.navigateBackFromChat()
        try await tap("Keep", on: #require(await alert(in: host), "its save is not answered yet"))
        tags.continuation.yield(saved)
        #expect(await host.eventually { session.status == .saved })
        host.chat.navigateBackFromChat()
        #expect(await host.eventually { stack.topViewController !== page }, "saved, it goes at once")
        #expect(host.window.rootViewController?.presentedViewController == nil)
        #expect(session.currentText.contains("Delta"))
    }

    enum Leaving: CaseIterable {
        case back, close
    }

    /// The bar moves to the side while the question stands: the panel goes on without tabs, and nothing of it may go.
    @Test(arguments: Leaving.allCases)
    func discardDoesNothingOnceTheTabsAreGone(leaving: Leaving) async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }
        host.chat.showPanel(.files)
        #expect(await host.eventually { host.chat.attachedLeaf.rootScreen != nil })
        let stack = try #require(host.chat.attachedLeaf.rootScreen?.navigationController)
        let editor = Editor()
        addWords(to: editor)
        stack.pushViewController(editor, animated: false)
        #expect(await host.eventually { stack.topViewController === editor && stack.transitionCoordinator == nil })

        switch leaving {
        case .back: _ = host.chat.attachedLeaf.stepBack()
        case .close: host.chat.closeTab(.files)
        }
        let question = try #require(await alert(in: host))
        host.window.standBarAtTheSide()
        #expect(await host.eventually { !host.chat.usesTabs && host.chat.model.tabs.order.isEmpty })
        try await tap("Discard", on: question)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            editor.discarded == 0 && stack.topViewController === editor && host.chat.model.panel == .files
        })
    }

    /// Its save is under way in a tab nobody sees: that tab comes to the front, where its page says so.
    @Test func closeAllShowsTheTabThatCannotCloseYet() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        host.chat.showPanel(.files)
        #expect(await host.eventually { host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.rootScreen != nil })
        let stack = try #require(host.chat.attachedLeaf.rootScreen?.navigationController)
        let editor = Editor()
        addWords(to: editor)
        editor.mayDiscardWork = false
        stack.pushViewController(editor, animated: false)
        #expect(await host.eventually { stack.topViewController === editor && stack.transitionCoordinator == nil })
        host.chat.showPanel(.outline)
        #expect(await host.eventually { host.chat.attachedLeaf.rootScreen is SessionOutlineViewController })

        host.chat.closeAllTabs()
        try await tap("Discard", on: #require(await alert(in: host)))
        #expect(await host.eventually { host.chat.attachedLeaf.frontScreen === editor })
        #expect(host.chat.model.tabs.shown == .files && host.chat.model.tabs.order == [.files, .outline])
        #expect(editor.discarded == 0)

        editor.mayDiscardWork = true
        host.chat.closeAllTabs()
        try await tap("Discard", on: #require(await alert(in: host)))
        #expect(await host.eventually { host.chat.model.tabs.order.isEmpty })
        #expect(editor.discarded == 1)
    }

    /// A form that was sent closes its tab as its answer says; one that is gone from the server still holds the words.
    @Test func aSentFormClosesItsTabUnasked() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        host.chat.showPanel(.files)
        #expect(await host.eventually { host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.rootScreen != nil })
        let stack = try #require(host.chat.attachedLeaf.rootScreen?.navigationController)
        let form = PluginScreenViewController(
            entry: "garden", page: "plant", title: "Plant a bed", root: host.appRoot,
            onClose: { [chat = host.chat] in chat.closePanel(.files) }
        )
        stack.setViewControllers([form], animated: false)
        #expect(await host.eventually { form.view.window != nil })
        addWords(to: form)

        form.receive(.ended(watch: "w", reason: "gone"))
        try await tap("Keep", on: #require(await alert(in: host)))
        #expect(host.chat.model.tabs.order == [.files])
        form.apply(.init(ok: true, nav: PluginScreenNav(kind: "pop")), section: nil)
        #expect(await host.eventually { host.chat.model.tabs.order.isEmpty })
        #expect(host.window.rootViewController?.presentedViewController == nil)
    }

    /// Without tabs a reader opened beside the chat; as the tabs come back it is one, but not in the place of a
    /// preview somebody writes in.
    @Test func aPreviewWithWordsStaysAsTheTabsComeBack() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }
        host.chat.openTimelineReader(.document(content: .fromText("one", filePath: "one.md")))
        let first = try #require(host.chat.model.tabs.order.first)
        #expect(await host.eventually { host.chat.attachedLeaf.rootScreen is ChatReaderViewController })
        addWords(to: try #require(host.chat.attachedLeaf.rootScreen))
        host.chat.showPanel(.files)
        #expect(await host.eventually { host.chat.attachedLeaf.rootScreen is ChatFilePanelViewController })

        host.window.standBarAtTheSide()
        #expect(await host.eventually { !host.chat.usesTabs && host.chat.model.tabs.order == [first] })
        host.chat.openTimelineReader(.document(content: .fromText("two", filePath: "two.md")))
        #expect(await host.eventually { host.chat.attachedLeaf.rootScreen is ChatReaderViewController })
        host.window.standBarAtTheSide(false)
        #expect(await host.eventually { host.chat.usesTabs && host.chat.model.tabs.order.count == 2 })
        #expect(host.chat.model.tabs.order.contains(first))
        #expect(host.chat.attachedLeaf.workIDs.contains(AnyHashable(first)))
    }

    @Test func voiceOverHearsTheTabCoverAndGiveTheChatBack() async throws {
        ChatTabsSwitch.override = .everywhere
        defer {
            ChatTabsSwitch.override = nil
            ChatViewController._postScreenChangedForTesting = nil
        }
        var posted: [Any?] = []
        ChatViewController._postScreenChangedForTesting = { posted.append($0) }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }

        host.chat.showPanel(.files)
        #expect(await host.eventually {
            host.window.layoutIfNeeded()
            return host.chat.tabCoversChat && host.chat.attachedLeaf.frontScreen != nil
        })
        let panelView = try #require(host.chat.attachedLeaf.frontScreen?.view)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            posted.contains { ($0 as? UIView) === panelView }
        }, "covering the chat moves VoiceOver to the panel's view")

        posted.removeAll()
        host.chat.showTab(nil)
        #expect(await host.eventually { !host.chat.tabCoversChat && !host.chat.view.accessibilityElementsHidden })
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            posted.contains { ($0 as? UIView) === host.chat.view }
        }, "giving the chat back moves VoiceOver to the chat")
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
