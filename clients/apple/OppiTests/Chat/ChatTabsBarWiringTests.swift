import Foundation
import os
import Testing
import UIKit
@testable import Oppi

/// The chat's tabs, "+" and the compact bar behind `ChatTabsSwitch`: what the
/// title view, trailing group, leaf header and menus hold in each shape.
@Suite("Chat tabs bar wiring", .serialized)
@MainActor
struct ChatTabsBarWiringTests {
    private struct Host {
        let chat: ChatViewController
        let appNavigation: SceneNavigation
        let appRoot: AppRootEnvironment
        let connection: ServerConnection
        let window: UIWindow
        let stack: UINavigationController

        func hide() {
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    private static let serverId = "sha256:tabs-bar-wiring"
    private static let almanac = #"{"id":"acme.almanac","title":"Almanac","icon":"calendar","order":0,"scopes":["session"],"at":"chat","opens":"pane","size":"wide","inMenu":true}"#

    private func makeHost(
        horizontalSizeClass: UIUserInterfaceSizeClass,
        apiClient: APIClient? = nil,
        knowsSession: Bool = true
    ) async throws -> Host {
        let sessionId = "tabs-bar-\(UUID().uuidString)"
        let connection = ServerConnection()
        await configureTestConnection(connection, apiClient: apiClient)
        connection._setActiveSessionIdForTesting(sessionId)
        var session = makeTestSession(id: sessionId, workspaceId: "w1", status: .ready)
        session.engine = .durable
        if knowsSession { connection.sessionStore.upsert(session) }
        connection.workspaceStore.workspaces = [makeTestWorkspace(id: "w1", hostMount: "/tmp/tabs-bar")]

        let appRoot = makeTestAppRoot()
        let appNavigation = SceneNavigation()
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
            "chat tabs bar tests need the test host's window scene"
        )
        let window = UIWindow(windowScene: scene)
        let wide = AdaptiveWidth.isWide(horizontalSizeClass)
        window.frame = wide
            ? CGRect(x: 0, y: 0, width: 1200, height: 900)
            : CGRect(x: 0, y: 0, width: 393, height: 852)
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
        return Host(
            chat: chat,
            appNavigation: appNavigation,
            appRoot: appRoot,
            connection: connection,
            window: window,
            stack: stack
        )
    }

    private func settle(_ host: Host) {
        host.window.layoutIfNeeded()
        host.chat.updateProperties()
        host.window.layoutIfNeeded()
    }

    private func find(_ identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for subview in root.subviews {
            if let found = find(identifier, in: subview) { return found }
        }
        return nil
    }

    private func views(in root: UIView, where matching: (UIView) -> Bool) -> [UIView] {
        var found = matching(root) ? [root] : []
        for subview in root.subviews { found += views(in: subview, where: matching) }
        return found
    }

    private func tabControls(in root: UIView) -> [UIView] {
        views(in: root) { view in
            guard let id = view.accessibilityIdentifier, !(view is ChatTitleControl) else { return false }
            return id == "chat.title" || id.hasPrefix("chat.tabs.tab.")
        }
    }

    private func rightItems(_ chat: ChatViewController) -> [UIBarButtonItem] {
        chat.navigationItem.rightBarButtonItems ?? []
    }

    private func rightItemViews(_ chat: ChatViewController) -> [UIView] {
        rightItems(chat).compactMap(\.customView)
    }

    private func trailingStack(_ chat: ChatViewController) -> UIStackView? {
        rightItemViews(chat).compactMap { $0 as? UIStackView }.first
    }

    private func menuActions(_ elements: [UIMenuElement]) -> [UIAction] {
        elements.flatMap { element -> [UIAction] in
            if let menu = element as? UIMenu { return menuActions(menu.children) }
            return [element as? UIAction].compactMap(\.self)
        }
    }

    private func makeThing(_ id: String, title: String, type: String = "Board", symbol: String = "doc.text") -> ThingCard {
        ThingCard(title: title, symbol: symbol, type: type, link: "oppi://thing/\(id)?server=\(Self.serverId)")
    }

    private static func thingsJSON(_ cards: [ThingCard]) throws -> String {
        struct Answer: Encodable { let things: [ThingCard] }
        return String(decoding: try JSONEncoder().encode(Answer(things: cards)), as: UTF8.self)
    }

    /// Only the chat's own tab is in the title.
    private func titleIsAlone(_ chat: ChatViewController) -> Bool {
        chat.navigationItem.titleView === chat.barItems.titleTabs
            && tabControls(in: chat.barItems.titleTabs).map(\.accessibilityIdentifier) == ["chat.title"]
    }

    private func adds(_ bar: ChatTabsBarView) -> Bool { bar.addButton.alpha == 1 }

    // MARK: - Shape

    @Test func withNothingOpenTheTitleIsTheChatsTabAndPlusWhileOffHasNoPlus() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }
        settle(host)

        #expect(titleIsAlone(host.chat))
        let add = try #require(find("chat.toolbar.add", in: host.chat.barItems.titleTabs))
        #expect(add.accessibilityLabel == "Add a view" && adds(host.chat.barItems.titleTabs))
        #expect(rightItemViews(host.chat).compactMap(\.accessibilityIdentifier) == ["chat.toolbar.more"], "the ring is no button of its own any more")
        let tab = try #require(find("chat.title", in: host.chat.barItems.titleTabs) as? UIButton)
        #expect(!tab.showsMenuAsPrimaryAction && tab.menu == nil)
        #expect(tab.accessibilityValue == host.chat.contextUsageSnapshot.accessibilityLabel)
        #expect(host.chat.barItems.chatIcon.isDescendant(of: tab), "the ring is around the chat's icon")

        ChatTabsSwitch.override = .off
        settle(host)
        #expect(host.chat.navigationItem.titleView === host.chat.barItems.titleControl)
        #expect(rightItems(host.chat).count == 1, "with the switch off the right items are today's")
        #expect(rightItemViews(host.chat).compactMap { $0.accessibilityIdentifier }.contains("chat.toolbar.add") == false)
    }

    @Test func compactEverywhereWithFilesOpenPutsTabsInTheTitleAndOnlyMoreAtTheRight() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }

        host.chat.showPanel(.files)
        let covered = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.isUnderBar
        }
        #expect(covered, "the Files panel should cover the chat below its bar")
        settle(host)

        #expect(host.chat.navigationItem.titleView === host.chat.barItems.titleTabs)
        #expect(tabControls(in: host.chat.barItems.titleTabs).count == 2, "the chat's tab and the Files tab")
        #expect(find("chat.title", in: host.chat.barItems.titleTabs) != nil)
        #expect(find("chat.tabs.tab.files", in: host.chat.barItems.titleTabs) != nil)

        #expect(rightItemViews(host.chat).compactMap(\.accessibilityIdentifier) == ["chat.toolbar.more"])
        #expect(trailingStack(host.chat) == nil)
        #expect(host.chat.barItems.placement(of: host.chat).bar.isEmpty, "capacity is 0, so no chosen button shows")
        #expect(adds(host.chat.barItems.titleTabs))
    }

    @Test func wideBesideKeepsTitleControlAndTheLeafHeaderCarriesTheColumnTabsWithoutTheChatItem() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.showPanel(.files)
        let mounted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen != nil && !host.chat.attachedLeaf.isUnderBar
        }
        #expect(mounted)
        settle(host)

        #expect(host.chat.columnIsBeside)
        #expect(titleIsAlone(host.chat))
        #expect(!adds(host.chat.barItems.titleTabs) && adds(host.chat.barItems.columnTabs), "one +, with the column's tabs")
        let header = try #require(host.chat.attachedLeaf.header)
        #expect(views(in: header) { $0 === host.chat.barItems.columnTabs }.count == 1)
        #expect(find("chat.title", in: host.chat.barItems.columnTabs) == nil, "the column bar has no chat item")
        #expect(find("chat.tabs.tab.files", in: host.chat.barItems.columnTabs) != nil)
        #expect(header.backgroundColor == host.appRoot.themeStore.backgroundColor)
    }

    // MARK: - The "+" menu

    @Test func plusMenuListsOfferedActionsInLayoutOrderIncludingAReorderedView() async throws {
        let defaults = UserDefaults.standard
        let oldOrder = defaults.stringArray(forKey: AppPreferences.ChatTopBar.orderKey)
        let oldShown = defaults.stringArray(forKey: AppPreferences.ChatTopBar.shownKey)
        defer {
            if let oldOrder { defaults.set(oldOrder, forKey: AppPreferences.ChatTopBar.orderKey) } else { defaults.removeObject(forKey: AppPreferences.ChatTopBar.orderKey) }
            if let oldShown { defaults.set(oldShown, forKey: AppPreferences.ChatTopBar.shownKey) } else { defaults.removeObject(forKey: AppPreferences.ChatTopBar.shownKey) }
            NotificationCenter.default.post(name: AppPreferences.ChatTopBar.didChangeNotification, object: nil)
        }
        let order: [ChatTopBarAction] = [.view("acme.almanac"), .outline, .context, .files, .git, .terminal]
        defaults.set(order.map(\.rawValue), forKey: AppPreferences.ChatTopBar.orderKey)
        defaults.set([ChatTopBarAction.files.rawValue, ChatTopBarAction.context.rawValue], forKey: AppPreferences.ChatTopBar.shownKey)
        NotificationCenter.default.post(name: AppPreferences.ChatTopBar.didChangeNotification, object: nil)

        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }
        host.connection.serverCapabilities?.pluginChat = [
            try JSONDecoder().decode(PluginScreenSidebarEntry.self, from: Data(Self.almanac.utf8)),
        ]
        settle(host)

        let elements = host.chat.barItems.viewsMenu(of: host.chat)
        let actions = menuActions(elements)
        let expected = order.filter { host.chat.barItems.isAvailable($0) }
        #expect(actions.dropLast().map(\.accessibilityIdentifier) == expected.map { "chat.toolbar.add.\($0.rawValue)" }, "those in the bar too")
        #expect(actions.last?.title == "Edit Views…")
        #expect(actions.first?.accessibilityIdentifier == "chat.toolbar.add.view.acme.almanac", "the reordered view comes first")
        let files = try #require(actions.first { $0.accessibilityIdentifier == "chat.toolbar.add.files" })
        #expect(files.title == "Files")
        let context = try #require(actions.first { $0.accessibilityIdentifier == "chat.toolbar.add.context" })
        #expect(context.title == "Session Info", "the ring says how full it is")
        let git = try #require(actions.first { $0.accessibilityIdentifier == "chat.toolbar.add.git" })
        #expect(git.title.hasPrefix("Changes"))
    }

    @Test func whatIsNewStandsFirstInPlusUntilItIsOpened() async throws {
        let a = makeThing("a", title: "Garden plan")
        let b = makeThing("b", title: "Route")
        let first = try Self.thingsJSON([a])
        let both = try Self.thingsJSON([a, b])
        let answer = OSAllocatedUnfairLock(initialState: first)
        let scope = TestURLProtocol.routeScope { request in
            if request.url?.path.hasSuffix("/things") == true {
                let json = answer.withLock { $0 }
                return try mockJSONResponse(json: json, for: request)
            }
            return try mockJSONResponse(status: 404, json: "{}", for: request)
        }
        defer { scope.end() }
        let api = makeTestURLProtocolClient()

        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular, apiClient: api)
        defer { host.hide() }

        host.chat.madeThings.load(host.chat.sessionId, on: Self.serverId, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { host.chat.madeThings.things.map(\.title) == ["Garden plan"] })
        answer.withLock { $0 = both }
        host.chat.madeThings.load(host.chat.sessionId, on: Self.serverId, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { host.chat.madeThings.things.count == 2 })
        #expect(host.chat.madeThings.unseen == [b.link])

        host.chat.showPanel(.thing("a"))
        settle(host)
        #expect(host.chat.model.tabs.order.contains(.thing("a")))
        let bar = host.chat.barItems
        #expect(bar.columnTabs.addButton.accessibilityValue == "1 new")
        #expect(!bar.columnTabs.addDot.isHidden)

        func things() -> [UIAction] {
            menuActions(bar.viewsMenu(of: host.chat)).filter { $0.accessibilityIdentifier?.hasPrefix("chat.toolbar.add.thing.") == true }
        }
        let new = try #require(bar.viewsMenu(of: host.chat).first as? UIMenu)
        #expect(new.title == "New")
        #expect(menuActions(new.children).map(\.title) == ["Route"], "no Mark All for one")
        #expect(things().map(\.accessibilityIdentifier) == ["chat.toolbar.add.thing.b", "chat.toolbar.add.thing.a"], "each once")
        #expect(things().map(\.state) == [.off, .on])
        let route = try #require(things().first)
        #expect(route.subtitle == "Board")
        #expect(route.image != nil)
        settle(host)
        #expect(host.chat.madeThings.unseen == [b.link], "the menu alone has shown nobody the thing")

        route.performWithSender(nil, target: nil)
        settle(host)
        #expect(host.chat.model.tabs.shown == .thing("b"))
        #expect(host.chat.madeThings.unseen.isEmpty)
        #expect(bar.columnTabs.addButton.accessibilityValue == nil && bar.columnTabs.addDot.isHidden)
        host.chat.closeTab(.thing("b"))
        settle(host)
        #expect(bar.columnTabs.addDot.isHidden, "and closed it is not new again")
        #expect((bar.viewsMenu(of: host.chat).first as? UIMenu)?.title == "")
    }

    /// A plugin installed now offers a view that was not there: new by its name, and only in the first section.
    @Test func newViewsCountAsNewAndMoreThanThreeCanBeMarkedSeen() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        func view(_ name: String) throws -> PluginScreenSidebarEntry {
            try JSONDecoder().decode(PluginScreenSidebarEntry.self, from: Data(
                #"{"id":"acme.\#(name)","title":"\#(name)","icon":"calendar","order":0,"scopes":["workspace"],"inMenu":true,"opens":"panel"}"#.utf8
            ))
        }
        let names = ["Almanac", "Moon", "Tides", "Frost", "Rain"]
        let views = try names.map(view)
        let bar = host.chat.barItems
        host.connection.serverCapabilities?.pluginChat = [views[0]]
        host.chat.madeThings.list(views: [views[0]])
        settle(host)
        #expect(bar.titleTabs.newCount == 0, "what is there at first is not new")

        host.connection.serverCapabilities?.pluginChat = Array(views.prefix(2))
        host.chat.madeThings.list(views: Array(views.prefix(2)))
        settle(host)
        #expect(bar.titleTabs.newCount == 1)
        #expect(bar.titleTabs.isArriving == !UIAccessibility.isReduceMotionEnabled, "its symbol shows once")
        #expect(menuActions(bar.viewsMenu(of: host.chat)).filter { $0.title == "Moon" }.count == 1)
        #expect(menuActions(bar.viewsMenu(of: host.chat)).first?.accessibilityIdentifier == "chat.toolbar.add.view.acme.Moon")

        host.connection.serverCapabilities?.pluginChat = views
        host.chat.madeThings.list(views: views)
        settle(host)
        #expect(bar.titleTabs.addButton.accessibilityValue == "4 new")
        let new = try #require(bar.viewsMenu(of: host.chat).first as? UIMenu)
        #expect(new.children.map(\.title) == names.dropFirst() + ["Mark All as Seen"])
        try #require(new.children.last as? UIAction).performWithSender(nil, target: nil)
        settle(host)
        #expect(bar.titleTabs.newCount == 0 && bar.titleTabs.addDot.isHidden)
    }

    /// What the server can do may be known before the chat's own record: the views that come with that are not new.
    @Test func theViewsAreNotNewOnceTheSessionIsKnown() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular, knowsSession: false)
        defer { host.hide() }
        let views = try [JSONDecoder().decode(PluginScreenSidebarEntry.self, from: Data(Self.almanac.utf8))]
        host.connection.setSplitStreamCapabilitiesForTesting(pluginChat: views)
        host.connection.serverCapabilities?.chatOffers = ServerInfo.CapabilityVersion(version: 1)
        host.connection.serverCapabilities?.things = ServerInfo.ThingsCapability(version: 1, origins: [])
        host.chat.loadMadeThingsIfNeeded()
        #expect(host.chat.session == nil && host.chat.madeThings.news.isEmpty)

        var session = makeTestSession(id: host.chat.sessionId, workspaceId: "w1", status: .ready)
        session.engine = .durable
        host.connection.sessionStore.upsert(session)
        host.chat.loadMadeThingsIfNeeded()
        #expect(host.chat.madeThings.views == views)
        #expect(host.chat.madeThings.news.isEmpty)
    }

    /// Its work is seen in the chat, and heard on its tab.
    @Test func theChatsTabSaysThatItWorksWithoutADot() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        host.chat.showPanel(.files)
        settle(host)
        let chat = try #require(find("chat.title", in: host.chat.barItems.titleTabs))
        #expect(chat.accessibilityValue?.contains("Working") == false)
        var session = try #require(host.chat.session)
        session.status = .busy
        host.connection.sessionStore.upsert(session)
        settle(host)
        #expect(host.chat.sessionManager.isBusy)
        #expect(chat.accessibilityValue?.hasPrefix("Working, ") == true)
        // Its picture's alpha is set as the tabs take their places.
        host.chat.barItems.titleTabs.setNeedsLayout()
        settle(host)
        #expect(views(in: chat) { $0.alpha > 0 && $0.bounds.size == CGSize(width: 9, height: 9) }.isEmpty)
    }

    // MARK: - Tabs

    @Test func aTabsNameFollowsItsScreensTitle() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.openTimelineReader(.document(content: .fromText("hello", filePath: "notes.md")))
        let mounted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen != nil
        }
        #expect(mounted)
        let panel = try #require(host.chat.model.tabs.shown)
        let screen = try #require(host.chat.attachedLeaf.rootScreen)
        let key = panel.tabKey
        #expect(key.hasPrefix("file."))

        screen.title = ""
        settle(host)
        var control = try #require(find("chat.tabs.tab.\(key)", in: host.chat.barItems.columnTabs))
        #expect(control.accessibilityLabel == "File")

        screen.title = "Notes"
        settle(host)
        control = try #require(find("chat.tabs.tab.\(key)", in: host.chat.barItems.columnTabs))
        #expect(control.accessibilityLabel == "Notes")

        screen.title = "Later Title"
        settle(host)
        #expect(host.chat.model.tabTitles[panel] == "Later Title")
        control = try #require(find("chat.tabs.tab.\(key)", in: host.chat.barItems.columnTabs))
        #expect(control.accessibilityLabel == "Later Title")
    }

    @Test func aTapOnATabShowsItAndTheCloseButtonClosesIt() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }

        host.chat.showPanel(.files)
        var covered = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.isUnderBar
        }
        #expect(covered)
        host.chat.showPanel(.outline)
        covered = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.model.tabs.shown == .outline && host.chat.attachedLeaf.isUnderBar
        }
        #expect(covered)
        settle(host)
        let files = try #require(find("chat.tabs.tab.files", in: host.chat.barItems.titleTabs) as? UIButton)
        files.sendActions(for: .touchUpInside)
        #expect(host.chat.model.tabs.shown == .files)
        #expect(host.chat.model.panel == .files)
        settle(host)
        #expect(find("chat.tabs.close", in: host.chat.barItems.titleTabs) != nil, "a short name leaves room for ×")
    }

    @Test func theCloseButtonClosesTheOnlyTitleTab() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }

        host.chat.showPanel(.files)
        let covered = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.isUnderBar
        }
        #expect(covered)
        settle(host)
        let close = try #require(find("chat.tabs.close", in: host.chat.barItems.titleTabs) as? UIButton)
        close.sendActions(for: .touchUpInside)
        #expect(host.chat.model.tabs.order.isEmpty)
        #expect(host.chat.model.panel == nil)
        settle(host)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { titleIsAlone(host.chat) }, "the closed tab leaves in the pill's motion")
    }

    // MARK: - Repairs

    @Test func readerTabIsNamedFromItsPayloadWithoutSettingATitle() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.openTimelineReader(.document(content: .fromText("hello", filePath: "notes.md")))
        let mounted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen != nil
        }
        #expect(mounted)
        settle(host)
        let panel = try #require(host.chat.model.tabs.shown)
        let control = try #require(find("chat.tabs.tab.\(panel.tabKey)", in: host.chat.barItems.columnTabs))
        #expect(control.accessibilityLabel == "notes.md", "the reader's tab is named from its payload, not File")
    }

    /// A tool call opened from the chat is the tab of that call: its row's name and icon, in the bar, in the menu of
    /// "+" and for VoiceOver.
    @Test func aToolCallsTabHasItsRowsNameAndIcon() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        let icon = UIImage.chatIcon(.toolShell)
        host.chat.openTimelineReader(
            ChatReaderPayload(content: .terminal(content: "On branch main", command: "git status"))
                .opened(from: ChatReaderSource(name: "bash", picture: icon))
        )
        let panel = try #require(host.chat.model.tabs.shown)
        #expect(panel.tabImage(in: host.chat) == icon)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settle(host)
            return find("chat.tabs.tab.\(panel.tabKey)", in: host.chat.barItems.titleTabs)?.accessibilityLabel == "bash"
        })
        let row = try #require(menuActions(host.chat.barItems.viewsMenu(of: host.chat)).first)
        #expect(row.title == "bash" && row.image == icon)

        let reader = try #require(host.chat.attachedLeaf.rootScreen as? ChatReaderViewController)
        host.chat.showPanel(.files)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settle(host)
            return host.chat.attachedLeaf.page(of: AnyHashable(ChatPanel.files)) != nil
        })
        // A test's window sends no appearance to what leaves it.
        reader.viewDidDisappear(false)
        #expect(panel.tabTitle(in: host.chat) == "bash" && panel.tabImage(in: host.chat) == icon, "hidden too")
        host.chat.closeTab(panel)
        guard case .reader(let target) = panel else { return }
        #expect(host.appRoot.chatReaderPayloadStore.payload(for: target.id) == nil, "closed, nothing of it stays")
    }

    /// A page of an internal URL is remembered between launches; hidden, it has no screen to ask for its name.
    @Test func anInternalPagesTabIsNamedBeforeItIsShown() async throws {
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        #expect(ChatPanel.read("proc://bash-3").tabTitle(in: host.chat) == "proc://bash-3")
        #expect(ChatPanel.read("proc://bash-3").tabImage(in: host.chat) == .chatIcon(.toolShell))
    }

    @Test func linkedFileTabIsNamedFromItsTarget() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.showPanel(.linkedFile(.workspaceFile(
            serverId: Self.serverId, workspaceId: "w1", path: "Docs/Plan.md"
        )))
        let mounted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen != nil
        }
        #expect(mounted)
        settle(host)
        let panel = try #require(host.chat.model.tabs.shown)
        let control = try #require(find("chat.tabs.tab.\(panel.tabKey)", in: host.chat.barItems.columnTabs))
        #expect(control.accessibilityLabel == "Plan.md")
    }

    @Test func timelineFileTabIsNamedFromItsTarget() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        let target = ChatTimelinePanelTarget(
            destination: .workspaceFile(UserMessagePathPill(kind: .repoFile, path: "Docs/Guide.md")),
            serverId: Self.serverId,
            workspaceId: "w1",
            sessionId: host.chat.sessionId
        )
        host.chat.showPanel(.timeline(target))
        let mounted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen != nil
        }
        #expect(mounted)
        settle(host)
        let panel = try #require(host.chat.model.tabs.shown)
        let control = try #require(find("chat.tabs.tab.\(panel.tabKey)", in: host.chat.barItems.columnTabs))
        #expect(control.accessibilityLabel == "Guide.md")
    }

    @Test func extensionPanelTabIsNamedFromItsScreenNotItsSurfaceId() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.showPanel(.panel("surface-raw-id"))
        let mounted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen != nil
        }
        #expect(mounted)
        settle(host)
        settle(host)
        let panel = try #require(host.chat.model.tabs.shown)
        let control = try #require(find("chat.tabs.tab.\(panel.tabKey)", in: host.chat.barItems.columnTabs))
        #expect(control.accessibilityLabel == "Panel", "an extension panel is named by its screen, not its raw surface id")
        let root = try #require(host.chat.attachedLeaf.rootScreen)
        #expect(root.navigationItem.leftBarButtonItem == nil)
        #expect(root.navigationController?.isNavigationBarHidden == true)
    }

    @Test func filesContextReadAndCommitTabRootsHideTheirCloseAndTitle() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.showPanel(.files)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen is ChatFilePanelViewController
        })
        settle(host)
        var root = try #require(host.chat.attachedLeaf.rootScreen)
        #expect(root.navigationItem.leftBarButtonItems?.isEmpty != false)
        #expect(root.navigationController?.isNavigationBarHidden == true)

        host.chat.showPanel(.context)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen is ContextInspectorViewController
        })
        settle(host)
        root = try #require(host.chat.attachedLeaf.rootScreen)
        #expect(root.navigationItem.leftBarButtonItem == nil)
        #expect(root.navigationController?.isNavigationBarHidden == true)

        host.chat.showPanel(.read("proc://bash-3"))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen is InternalURLViewController
        })
        settle(host)
        root = try #require(host.chat.attachedLeaf.rootScreen)
        #expect(root.navigationItem.leftBarButtonItem == nil)
        #expect(root.navigationController?.isNavigationBarHidden == true)
        #expect(root.title == "proc://bash-3")
        let panel = ChatPanel.read("proc://bash-3")
        let control = try #require(find("chat.tabs.tab.\(panel.tabKey)", in: host.chat.barItems.columnTabs))
        #expect(control.accessibilityLabel == "proc://bash-3")

        let commit = ChatTimelinePanelTarget(
            destination: .commitDetail(sha: "abcdef1234567"),
            serverId: Self.serverId,
            workspaceId: "w1",
            sessionId: host.chat.sessionId
        )
        host.chat.showPanel(.timeline(commit))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen is CommitDetailViewController
        })
        settle(host)
        root = try #require(host.chat.attachedLeaf.rootScreen)
        #expect(root.navigationItem.leftBarButtonItem == nil)
        #expect(root.navigationController?.isNavigationBarHidden == true)
    }

    @Test func plusOnAShownFilesViewKeepsItOpen() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }

        host.chat.showPanel(.files)
        let covered = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.isUnderBar
        }
        #expect(covered)
        settle(host)
        let actions = menuActions(host.chat.barItems.viewsMenu(of: host.chat))
        let files = try #require(actions.first { $0.accessibilityIdentifier == "chat.toolbar.add.files" })
        files.performWithSender(nil, target: nil)
        #expect(host.chat.model.panel == .files, "+ on a shown Files keeps it open")
        #expect(host.chat.model.tabs.shown == .files)
        #expect(host.chat.model.tabs.order.contains(.files))
    }

    @Test func plusOnAPluginViewNotListedAsAPaneOpensItAsATab() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        let pushed = #"{"id":"acme.pushed","title":"Pushed View","icon":"calendar","order":0,"scopes":["session"],"at":"chat","opens":"push","size":"wide","inMenu":true}"#
        host.connection.serverCapabilities?.pluginChat = [
            try JSONDecoder().decode(PluginScreenSidebarEntry.self, from: Data(pushed.utf8)),
        ]
        settle(host)
        let actions = menuActions(host.chat.barItems.viewsMenu(of: host.chat))
        let view = try #require(actions.first { $0.accessibilityIdentifier == "chat.toolbar.add.view.acme.pushed" })
        view.performWithSender(nil, target: nil)
        settle(host)
        #expect(host.chat.model.tabs.order.contains(.panel("acme.pushed")), "a plugin view opens as a tab")
        #expect(host.stack.viewControllers.count == 2, "nothing was pushed onto the chat's stack")
    }

    @Test func newDotIgnoresAnUnseenThingAlreadyOpenAsATab() async throws {
        let a = makeThing("a", title: "Garden plan")
        let b = makeThing("b", title: "Route")
        let first = try Self.thingsJSON([a])
        let both = try Self.thingsJSON([a, b])
        let answer = OSAllocatedUnfairLock(initialState: first)
        let scope = TestURLProtocol.routeScope { request in
            if request.url?.path.hasSuffix("/things") == true {
                let json = answer.withLock { $0 }
                return try mockJSONResponse(json: json, for: request)
            }
            return try mockJSONResponse(status: 404, json: "{}", for: request)
        }
        defer { scope.end() }
        let api = makeTestURLProtocolClient()

        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular, apiClient: api)
        defer { host.hide() }

        host.chat.madeThings.load(host.chat.sessionId, on: Self.serverId, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { host.chat.madeThings.things.count == 1 })
        answer.withLock { $0 = both }
        host.chat.madeThings.load(host.chat.sessionId, on: Self.serverId, api: api, offered: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { host.chat.madeThings.things.count == 2 })
        #expect(host.chat.madeThings.unseen == [b.link])
        host.chat.showPanel(.thing("b"))
        settle(host)
        #expect(host.chat.model.tabs.order.contains(.thing("b")))
        #expect(host.chat.madeThings.unseen.isEmpty)
        #expect(host.chat.barItems.columnTabs.addButton.accessibilityValue == nil, "an open thing does not show the New dot")
        #expect(host.chat.barItems.columnTabs.addDot.isHidden)
    }

    @Test func capacityCountsThePlusButtonWhenTabsAreOn() {
        #expect(ChatBarItems.capacity(barWidth: 402, leadingItems: 1) == 4)
        #expect(ChatBarItems.capacity(barWidth: 402, leadingItems: 1, addsButton: true) == 2, "the 46 pt + keeps the title's 96 pt minimum")
    }

    @Test func columnPlusEndsItsTabsAndHeaderIsCapped() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.showPanel(.files)
        let mounted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen != nil
        }
        #expect(mounted)
        settle(host)
        let header = try #require(host.chat.attachedLeaf.header)
        let button = try #require(find("chat.tabs.add", in: header) as? UIButton)
        #expect(button.accessibilityLabel == "Add a view")
        #expect(button.isDescendant(of: host.chat.barItems.columnTabs))
        #expect(button.bounds.width == 44 && button.bounds.height == 44)
        let colors = ComposerThemeColors(palette: host.appRoot.themeStore.activeThemeID.palette)
        #expect(button.tintColor == colors.fg)
        #expect(header.maximumContentSizeCategory == .extraExtraExtraLarge)
        let stack = try #require(header.subviews.compactMap { $0 as? UIStackView }.first)
        #expect(header.constraints.contains { ($0.firstItem as? UIView) === stack && $0.firstAttribute == .leading && $0.constant == 10 })
        #expect(header.constraints.contains { ($0.firstItem as? UIView) === stack && $0.firstAttribute == .trailing && $0.constant == -10 })
    }

    @Test func tabRootSkipsItsCloseItemAndHidesItsBarOnlyWithTabs() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.showPanel(.git)
        let mounted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen != nil
        }
        #expect(mounted)
        settle(host)
        let root = try #require(host.chat.attachedLeaf.rootScreen)
        #expect(root is GitPanelViewController)
        #expect(root.navigationItem.leftBarButtonItem == nil, "a tab root has no close item of its own")
        #expect(root.navigationController?.isNavigationBarHidden == true, "a page in a tab has no bar")

        ChatTabsSwitch.override = .off
        host.chat.showPanel(nil)
        settle(host)
        host.chat.showPanel(.git)
        let plainMounted = await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen != nil && host.chat.attachedLeaf.rootScreen !== root
        }
        #expect(plainMounted)
        settle(host)
        let plain = try #require(host.chat.attachedLeaf.rootScreen)
        #expect(plain is GitPanelViewController)
        #expect(plain.navigationItem.leftBarButtonItem?.accessibilityIdentifier == "git.panel.close")
        #expect(plain.navigationController?.isNavigationBarHidden == false)
    }

    // MARK: One row

    private func rows(_ section: UIMenu?) -> [String] {
        section?.children.map { ($0 as? UIAction)?.title ?? ($0 as? UIMenu)?.title ?? "" } ?? []
    }

    /// Files covering the chat on a phone, or beside it in the column.
    private func openFiles(_ level: ChatTabsSwitch.Level, _ size: UIUserInterfaceSizeClass) async throws -> (Host, RouterNavigationController) {
        ChatTabsSwitch.override = level
        let host = try await makeHost(horizontalSizeClass: size)
        host.chat.showPanel(.files)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen?.navigationController != nil
        })
        settle(host)
        let stack = try #require(host.chat.attachedLeaf.rootScreen?.navigationController as? RouterNavigationController)
        return (host, stack)
    }

    private final class Editor: UIViewController, EditsInTab {
        var isEditingInTab = true { didSet { chatTab?.pageMayHaveChanged() } }
    }

    @Test(arguments: [UIUserInterfaceSizeClass.compact, .regular])
    func aPageBeingEditedHasOneBarWithItsNameAndItsDone(size: UIUserInterfaceSizeClass) async throws {
        defer { ChatTabsSwitch.override = nil }
        let isColumn = size == .regular
        let (host, stack) = try await openFiles(.everywhere, size)
        defer { host.hide() }
        host.chat.showPanel(.context)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen is ContextInspectorViewController
        })
        host.chat.showTab(.files)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settle(host)
            return stack.viewIfLoaded?.window != nil
        })
        let items = host.chat.barItems
        let bar = isColumn ? items.columnTabs : items.titleTabs
        let add = bar.addButton
        func tabs() -> Set<String> {
            Set(tabControls(in: bar).filter { $0.alpha > 0 && $0.bounds.width > 0 }.compactMap(\.accessibilityIdentifier))
        }
        func shownDone() -> NSObject? {
            isColumn ? (items.columnDoneButton.isHidden ? nil : items.columnDoneButton)
                : rightItems(host.chat).first.flatMap { $0 === items.doneItem ? $0 : nil }
        }
        let chat: Set<String> = isColumn ? [] : ["chat.title"]
        #expect(tabs() == chat.union(["chat.tabs.tab.files", "chat.tabs.tab.context"]) && add.alpha == 1 && shownDone() == nil)

        var saved = 0
        let editor = Editor()
        editor.title = "Notes.md"
        let done = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in saved += 1 })
        done.style = .prominent
        done.accessibilityIdentifier = "editor.done"
        editor.navigationItem.rightBarButtonItems = [
            done, UIBarButtonItem(title: "Preview", primaryAction: UIAction(title: "Preview") { _ in }),
        ]
        stack.pushViewController(editor, animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settle(host)
            return shownDone() != nil && tabs() == chat.union(["chat.tabs.tab.files"])
        }, "the chat's picture and the page's name: \(tabs())")
        #expect(stack.isNavigationBarHidden, "no second bar")
        #expect(add.alpha == 0)
        #expect(views(in: bar) { $0.accessibilityIdentifier == "chat.tabs.close" && $0.alpha > 0 && $0.superview != nil }.isEmpty)
        #expect(find("chat.tabs.tab.files", in: bar)?.accessibilityLabel == "Notes.md")
        #expect(shownDone()?.accessibilityLabel == "Done")
        #expect(items.pageMenuButton(for: host.chat) as? NSObject === shownDone(), "what Done asks points at it")
        items.pageDone(from: nil)
        #expect(saved == 1)

        editor.isEditingInTab = false
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settle(host)
            return tabs() == chat.union(["chat.tabs.tab.files", "chat.tabs.tab.context"]) && add.alpha == 1 && shownDone() == nil
        }, "the tabs are back")
    }

    /// Says something in a wide window, on an iPad.
    @Test func aSearchBesideTheChatHasNoSecondTitle() async throws {
        defer { ChatTabsSwitch.override = nil }
        ChatTabsSwitch.override = .everywhere
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }
        host.chat.showPanel(.outline)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen?.viewIfLoaded?.window != nil
        })
        let outline = try #require(host.chat.attachedLeaf.rootScreen)
        let search = try #require(outline.navigationItem.searchController)
        ScreenSearchController.begin(search, on: outline)
        settle(host)
        #expect(search.isActive && search.hidesNavigationBarDuringPresentation)
    }

    @Test func endingOutlineSearchWithBackHidesThePagesOwnBarAgain() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }

        host.chat.showPanel(.outline)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.rootScreen is SessionOutlineViewController
        })
        let outline = try #require(host.chat.attachedLeaf.rootScreen as? SessionOutlineViewController)
        let stack = try #require(outline.navigationController as? RouterNavigationController)
        let search = try #require(outline.navigationItem.searchController)
        ScreenSearchController.begin(search, on: outline)
        settle(host)
        #expect(search.isActive)
        #expect(!stack.isNavigationBarHidden, "the search brings the page its bar while it lasts")
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stack.transitionCoordinator == nil })

        host.chat.navigateBackFromChat()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settle(host)
            return !search.isActive && stack.isNavigationBarHidden
        }, "ending the search must take its bar away again")
    }

    @Test func changingOrShowingThePagesNamesThemChangesAndSessionInfo() async throws {
        ChatTabsSwitch.override = .beside
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .regular)
        defer { host.hide() }

        host.chat.showPanel(.git)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen is GitPanelViewController
        })
        settle(host)
        let git = try #require(host.chat.attachedLeaf.rootScreen)
        #expect(git.title == "Changes")
        let gitStack = try #require(git.navigationController)
        let gitPage = UIViewController()
        gitPage.title = "Notes"
        gitStack.pushViewController(gitPage, animated: false)
        settle(host)
        #expect(host.chat.attachedLeaf.page(of: AnyHashable(ChatPanel.git))?.stepLabel == "Back to Changes")

        host.chat.showPanel(.context)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.window.layoutIfNeeded()
            return host.chat.attachedLeaf.rootScreen is ContextInspectorViewController
        })
        settle(host)
        let context = try #require(host.chat.attachedLeaf.rootScreen)
        #expect(context.title == "Session Info")
        let contextStack = try #require(context.navigationController)
        let contextPage = UIViewController()
        contextPage.title = "Instructions"
        contextStack.pushViewController(contextPage, animated: false)
        settle(host)
        #expect(host.chat.attachedLeaf.page(of: AnyHashable(ChatPanel.context))?.stepLabel == "Back to Session Info")
    }

    @Test func backStepsInsideTheTabThenClosesItThenLeavesTheChat() async throws {
        defer { ChatTabsSwitch.override = nil }
        let (host, stack) = try await openFiles(.everywhere, .compact)
        defer { host.hide() }
        let back = try #require(find("chat.toolbar.back", in: host.chat.navigationItem.leadingItemGroups
            .flatMap(\.barButtonItems).compactMap(\.customView).first ?? UIView()))
        #expect(back.accessibilityLabel == "Close Files")

        let file = UIViewController()
        file.title = "Notes.md"
        file.navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Copy", primaryAction: UIAction(title: "Copy") { _ in })
        stack.pushViewController(file, animated: false)
        settle(host)
        #expect(stack.isNavigationBarHidden, "a pushed page has no bar either")
        let tab = try #require(find("chat.tabs.tab.files", in: host.chat.barItems.titleTabs))
        #expect(tab.accessibilityLabel == "Notes.md", "the shown tab carries its page's name")
        #expect(back.accessibilityLabel == "Back to Files")
        let section = host.chat.barItems.pageMenu(of: host.chat).first as? UIMenu
        #expect(section?.title == "Notes.md")
        #expect(rows(section) == ["Copy"])

        host.chat.navigateBackFromChat()
        settle(host)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stack.viewControllers.count == 1 && stack.transitionCoordinator == nil })
        settle(host)
        #expect(host.chat.model.tabs.shown == .files, "the first Back stays in the tab")
        #expect(tab.accessibilityLabel == "Files")
        host.chat.navigateBackFromChat()
        settle(host)
        #expect(host.chat.model.tabs.order.isEmpty, "the second closes it")
        #expect(host.stack.topViewController === host.chat)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { settle(host); return back.accessibilityLabel == "Back" })
    }

    @Test func columnHeaderStepsBackAndDimsItsDotsWithoutButtons() async throws {
        defer { ChatTabsSwitch.override = nil }
        let (host, stack) = try await openFiles(.beside, .regular)
        defer { host.hide() }
        let bar = host.chat.barItems
        #expect(bar.columnBackButton.isHidden && !bar.columnMoreButton.isHidden && !bar.columnMoreButton.isEnabled)

        let file = UIViewController()
        file.title = "Notes.md"
        file.navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Copy", primaryAction: UIAction(title: "Copy") { _ in })
        stack.pushViewController(file, animated: false)
        settle(host)
        #expect(!bar.columnBackButton.isHidden && bar.columnMoreButton.isEnabled)
        #expect(bar.columnBackButton.accessibilityLabel == "Back to Files")
        #expect(rows(bar.pageMenu(of: host.chat).first as? UIMenu) == ["Copy"])
        let header = try #require(bar.columnBackButton.superview as? UIStackView)
        #expect(header.arrangedSubviews == [bar.columnBackButton, bar.columnTabs, bar.columnMoreButton, bar.columnDoneButton])

        bar.columnBackButton.sendActions(for: .primaryActionTriggered)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settle(host)
            return stack.viewControllers.count == 1 && bar.columnBackButton.isHidden
        })
    }

    // MARK: - "+" opens, "…" acts

    private func titles(_ elements: [UIMenuElement]) -> [String] { menuActions(elements).map(\.title) }

    /// Every scenario of the design's table that a page alone makes: what "+" and "…" hold, and nothing in both.
    @Test func everyItemIsInExactlyOnePlace() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        host.connection.serverCapabilities?.pluginChat = [try JSONDecoder().decode(PluginScreenSidebarEntry.self, from: Data(Self.almanac.utf8))]
        host.chat.chatState.slashCommands = [SlashCommand(name: "share", description: "Share session", source: .builtin)]
        host.chat.outlineAvailability.isAvailable = true
        settle(host)
        let bar = host.chat.barItems
        let rows = menuActions(bar.viewsMenu(of: host.chat)).map(\.accessibilityIdentifier)
        let views = titles(bar.viewsMenu(of: host.chat))
        #expect(Set(views).isSuperset(of: ["Files", "Outline", "Session Info", "Almanac", "Edit Views…"]))

        let own = bar.chatMenu(of: host.chat)
        #expect((own.first as? UIMenu)?.title.hasPrefix(host.chat.sessionDisplayName) == true)
        #expect((own.first as? UIMenu)?.title.contains("$") == false, "what the chat cost stands only in Session Info")
        #expect(titles(own).filter { $0 != "Pin Session" } == ["Rename", "Share Session", "Copy Session ID", "Pi Settings"])
        #expect(Set(views).isDisjoint(with: titles(own)))
        #expect(bar.actionsButton.isEnabled && bar.actionsButton.showsMenuAsPrimaryAction)

        // Each view as a tab: "+" lists the same with a check on it, "…" what its page has.
        for panel in [ChatPanel.files, .git, .outline, .context, .panel("acme.almanac")] {
            host.chat.showPanel(panel)
            #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
                host.window.layoutIfNeeded()
                return host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.page(of: AnyHashable(panel)) != nil
            })
            settle(host)
            let open = menuActions(bar.viewsMenu(of: host.chat))
            #expect(open.map(\.accessibilityIdentifier) == rows, "\(panel) changes nothing in +")
            #expect(open.filter { $0.state == .on }.count == host.chat.model.tabs.order.count, "a check on each open one")
            let page = titles(bar.pageMenu(of: host.chat))
            #expect(Set(open.map(\.title)).isDisjoint(with: page), "\(panel): \(page)")
            #expect(Set(titles(own)).isDisjoint(with: page))
            #expect(!page.contains(""), "each has a name")
            if panel == .context { #expect(page == ["Reload"] && bar.actionsButton.accessibilityLabel == "Reload") }
            #expect(bar.actionsButton.isEnabled == !page.isEmpty || page.count == 1, "\(panel): \(page)")
        }
    }

    @Test func aFileOpenAsATabStandsFirstInPlus() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        host.chat.showPanel(.files)
        host.chat.openTimelineReader(.document(content: .fromText("hello", filePath: "notes.md")))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settle(host)
            return menuActions(host.chat.barItems.viewsMenu(of: host.chat)).first?.title == "notes.md"
        })
        let rows = menuActions(host.chat.barItems.viewsMenu(of: host.chat))
        #expect(rows.first?.state == .on)
        #expect(rows.count { $0.title == "notes.md" } == 1)
        // An open one is shown again, not opened twice.
        try #require(rows.first { $0.title == "Files" }).performWithSender(nil, target: nil)
        #expect(host.chat.model.tabs.shown == .files)
        #expect(host.chat.model.tabs.order.count == 2)
    }

    @Test func aPagesOnlyButtonTakesTheDotsPlace() async throws {
        defer { ChatTabsSwitch.override = nil }
        let (host, stack) = try await openFiles(.everywhere, .compact)
        defer { host.hide() }
        let more = host.chat.barItems.actionsButton
        #expect(!more.isEnabled, "Files has all it offers in its own row")

        var taps = 0
        func page(_ names: [String]) -> UIViewController {
            let page = UIViewController()
            page.title = "Page"
            page.navigationItem.rightBarButtonItems = names.map { name in
                UIBarButtonItem(title: name, image: UIImage(systemName: "star"), primaryAction: UIAction(title: name) { _ in taps += 1 })
            }
            return page
        }
        stack.pushViewController(page(["Reload"]), animated: false)
        settle(host)
        #expect(more.isEnabled && !more.showsMenuAsPrimaryAction)
        #expect(more.accessibilityLabel == "Reload")
        #expect(more.configuration?.image == UIImage(systemName: "star"))
        more.sendActions(for: .touchUpInside)
        #expect(taps == 1)

        stack.pushViewController(page(["Reload", "Other"]), animated: false)
        settle(host)
        #expect(more.isEnabled && more.showsMenuAsPrimaryAction)
        #expect(more.accessibilityLabel == "More actions")
    }

    /// A file's menu: its first few as pictures under its name, the files beside it as a pair, and last the bar's buttons.
    @Test func aReadersMenuPutsItsPicturesFirstAndItsPairTogether() throws {
        func item(_ action: ReaderBarAction) -> UIBarButtonItem {
            let item = UIBarButtonItem(title: action.label, image: UIImage(systemName: action.systemImage), primaryAction: UIAction(title: action.label) { _ in })
            item.readerAction = action
            return item
        }
        func sections(_ actions: [ReaderBarAction]) -> [UIMenu] {
            let screen = UIViewController()
            screen.navigationItem.rightBarButtonItems = actions.map(item).reversed()
            return ChatTabPage(stack: UINavigationController(rootViewController: screen)).menu(titled: "Notes.md").compactMap { $0 as? UIMenu }
        }
        let file = sections([.share, .viewingOptions, .find, .copy, .previousFile, .edit, .nextFile])
        #expect(file.map(titles(of:)) == [["Edit File", "Find", "Copy", "Share"], ["Viewing Options"], ["Previous File", "Next File"]])
        #expect(file.map(\.title) == ["Notes.md", "", ""])
        #expect(file.map(\.preferredElementSize) == [.small, .automatic, .medium])
        #expect(sections([.find, .copy, .share]).first?.preferredElementSize == .medium, "three have their names")
        let few = sections([.share, .copy, .nextFile])
        #expect(few.map(titles(of:)) == [["Share", "Copy", "Next File"]], "two are rows, and one file beside it is no pair")
    }

    private func titles(of menu: UIMenu) -> [String] { titles(menu.children) }

    // MARK: Hit areas

    /// Four points 2 pt inside a 44 pt glass circle centered on `view`, in the bar's coordinates.
    private func circleEdgePoints(around view: UIView, in bar: UINavigationBar) -> [(String, CGPoint)] {
        let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: bar)
        let inset = CGFloat(22 - 2)
        return [
            ("left", CGPoint(x: center.x - inset, y: center.y)),
            ("right", CGPoint(x: center.x + inset, y: center.y)),
            ("top", CGPoint(x: center.x, y: center.y - inset)),
            ("bottom", CGPoint(x: center.x, y: center.y + inset)),
        ]
    }

    private func expectWholeCircleHits(_ view: UIView, in bar: UINavigationBar, _ name: String) {
        for (edge, point) in circleEdgePoints(around: view, in: bar) {
            let hit = bar.hitTest(point, with: nil)
            #expect(
                hit === view || hit?.isDescendant(of: view) == true,
                "\(name) \(edge) at \(point) missed the button; hit \(String(describing: hit)); frame \(view.frame)"
            )
        }
    }

    @Test func theBackButtonsWholeGlassCircleTakesTaps() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        settle(host)
        let bar = host.stack.navigationBar
        bar.layoutIfNeeded()
        let back = try #require(find("chat.toolbar.back", in: bar) as? UIButton)
        expectWholeCircleHits(back, in: bar, "Back")
    }

    @Test func otherLoneBarButtonsTakeTheWholeCircleToo() async throws {
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        settle(host)
        let bar = host.stack.navigationBar
        bar.layoutIfNeeded()
        let more = try #require(find("chat.toolbar.more", in: bar) as? UIButton)
        expectWholeCircleHits(more, in: bar, "…")
        let add = try #require(find("chat.toolbar.add", in: bar) as? UIButton)
        expectWholeCircleHits(add, in: bar, "+")

        host.chat.showPanel(.context)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            settle(host)
            return host.chat.attachedLeaf.isUnderBar && host.chat.attachedLeaf.page(of: AnyHashable(ChatPanel.context)) != nil
        })
        settle(host)
        let action = try #require(find("chat.toolbar.more", in: bar) as? UIButton)
        #expect(action.accessibilityLabel == "Reload", "Context's only action stands in …")
        expectWholeCircleHits(action, in: bar, "page's only action")
    }

    /// Without tabs the bar's … sits in the stack holding the trailing controls; alone, it is the one control there.
    @Test func theLoneMoreButtonInTheTrailingGroupTakesTheWholeCircle() async throws {
        let defaults = UserDefaults.standard
        let order = defaults.stringArray(forKey: AppPreferences.ChatTopBar.orderKey)
        let shown = defaults.stringArray(forKey: AppPreferences.ChatTopBar.shownKey)
        defer {
            if let order { defaults.set(order, forKey: AppPreferences.ChatTopBar.orderKey) } else { defaults.removeObject(forKey: AppPreferences.ChatTopBar.orderKey) }
            if let shown { defaults.set(shown, forKey: AppPreferences.ChatTopBar.shownKey) } else { defaults.removeObject(forKey: AppPreferences.ChatTopBar.shownKey) }
            NotificationCenter.default.post(name: AppPreferences.ChatTopBar.didChangeNotification, object: nil)
        }
        defaults.set(ChatTopBarAction.allCases.map(\.rawValue), forKey: AppPreferences.ChatTopBar.orderKey)
        defaults.set([], forKey: AppPreferences.ChatTopBar.shownKey)
        NotificationCenter.default.post(name: AppPreferences.ChatTopBar.didChangeNotification, object: nil)
        ChatTabsSwitch.override = .off
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        settle(host)
        let bar = host.stack.navigationBar
        bar.layoutIfNeeded()
        let more = try #require(find("chat.toolbar.more", in: bar) as? UIButton)
        #expect(trailingStack(host.chat)?.arrangedSubviews.count == 1)
        expectWholeCircleHits(more, in: bar, "…")
    }

    @Test func chosenButtonsShareTheBarWithTheDotsAndStayInPlus() async throws {
        let defaults = UserDefaults.standard
        let order = defaults.stringArray(forKey: AppPreferences.ChatTopBar.orderKey)
        let shown = defaults.stringArray(forKey: AppPreferences.ChatTopBar.shownKey)
        defer {
            defaults.set(order, forKey: AppPreferences.ChatTopBar.orderKey)
            defaults.set(shown, forKey: AppPreferences.ChatTopBar.shownKey)
            NotificationCenter.default.post(name: AppPreferences.ChatTopBar.didChangeNotification, object: nil)
        }
        defaults.set(ChatTopBarAction.allCases.map(\.rawValue), forKey: AppPreferences.ChatTopBar.orderKey)
        defaults.set(["files", "context"], forKey: AppPreferences.ChatTopBar.shownKey)
        ChatTabsSwitch.override = .everywhere
        defer { ChatTabsSwitch.override = nil }
        let host = try await makeHost(horizontalSizeClass: .compact)
        defer { host.hide() }
        settle(host)
        let bar = host.chat.barItems
        #expect(rightItems(host.chat).first === bar.actionsItem)
        #expect(trailingStack(host.chat)?.arrangedSubviews.map(\.accessibilityIdentifier) == ["chat.toolbar.files", "chat.toolbar.context"])
        #expect(trailingStack(host.chat)?.arrangedSubviews.contains { $0 is ContextUsageRingButton } == false, "one ring, around the icon")
        #expect(titles(bar.viewsMenu(of: host.chat)).contains("Files"))

        host.chat.showPanel(.files)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { settle(host); return host.chat.tabCoversChat })
        settle(host)
        #expect(rightItems(host.chat) == [bar.actionsItem])
    }
}
