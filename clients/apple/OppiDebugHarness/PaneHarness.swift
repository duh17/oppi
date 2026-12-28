#if DEBUG
import UIKit

/// A chat over a session-list stand-in in one navigation stack, the pane
/// host's primary leaf (`SCREENSHOT_SCREEN=panes`), so a back-button tap, an
/// interactive edge-swipe pop, and a cancelled edge swipe can all be driven
/// against the production `ChatViewController`, its `AttachedLeafController`
/// and the `PaneHostController` around the stack. Reuses the chat-routes
/// fixtures (Git status, timeline, bar layout) so the Git panel opens the
/// same way `ChatRoutesUITests` already proves it does.
/// `CHAT_ROUTES_SESSION_TITLE` names the chat, for a long-title check;
/// `CHAT_ROUTES_THINGS=<n>` lets the server list a view for the chat's menu,
/// offer a thing and say the chat has made `n`, the last of them new.
final class PanePreviewController: PreviewRootController {
    private let reducer: TimelineReducer
    private let stack: RouterNavigationController
    private let chat: ChatViewController
    private var didPushChat = false
    private var readCount = 0

    init(root: AppRootEnvironment) {
        if let scheme = ProcessInfo.processInfo.environment["SCREENSHOT_COLOR_SCHEME"] {
            root.themeStore.mode = .manual
            root.themeStore.manualThemeID = scheme == "light" ? .light : .dark
        }
        let topBar = ChatTopBarLayout(
            order: ChatTopBarAction.allCases, shown: Self.pinned
        )
        ScreenshotVolatileDefaults.apply([
            AppPreferences.ChatTopBar.orderKey: topBar.storedOrder,
            AppPreferences.ChatTopBar.shownKey: topBar.storedShown,
        ])
        let connection = ChatRoutesFixture.connection
        let made = ProcessInfo.processInfo.environment["CHAT_ROUTES_THINGS"].flatMap(Int.init)
        if made != nil { Self.offerThings(on: connection) }
        if ChatRoutesTools.edits { Task { _ = try? await connection.apiClient?.serverInfo() } }
        let chat = ChatViewController(
            sessionId: ChatRoutesFixture.sessionId,
            connection: connection,
            navigation: SceneNavigation(),
            workspaceIdHint: ChatRoutesFixture.workspace.id
        )
        chat.traitOverrides.appRootEnvironment = root
        reducer = chat.reducer

        let sessionList = PaneSessionListPlaceholder()
        sessionList.traitOverrides.appRootEnvironment = root
        let stack = RouterNavigationController(rootViewController: sessionList)
        let themeStore = root.themeStore
        stack.interfaceStyle = { themeStore.userInterfaceStyle }
        self.stack = stack
        self.chat = chat

        super.init(root: root, themeStore: root.themeStore, content: stack)
        keepTimelineSeeded()
        if made != nil {
            chat.model.offers = [ChatOffer(id: "sketch", title: "Sketch", symbol: "scribble")]
            Task {
                // The first answer is all seen, so the thing the second adds is the new one.
                for _ in 0..<2 {
                    chat.madeThings.load(
                        chat.sessionId, on: ChatRoutesFixture.serverId, api: connection.apiClient, offered: true
                    )
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    private static func form(root: AppRootEnvironment) -> UIViewController {
        let page = Data(#"""
        {"title":"Plant a bed","sections":[{"id":"bed","header":"Bed","rows":[
        {"id":"name","kind":"field","placeholder":"Name"},
        {"id":"water","kind":"toggle","label":"Water by hand","value":true}]}],
        "submit":{"title":"Plant","action":"submit"}}
        """#.utf8)
        return PluginScreenViewController(
            entry: "acme.almanac", page: "form", title: "Plant a bed", root: root,
            connection: ChatRoutesFixture.connection, given: try? JSONDecoder().decode(PluginScreenPage.self, from: page)
        )
    }

    /// The bar's own buttons: `CHAT_ROUTES_PINNED=files,git`, else four of them.
    private static var pinned: Set<ChatTopBarAction> {
        guard let names = ProcessInfo.processInfo.environment["CHAT_ROUTES_PINNED"] else { return [.files, .git, .outline, .context] }
        return Set(names.split(separator: ",").compactMap { ChatTopBarAction(rawValue: String($0)) })
    }

    /// The chat's connect resets its reducer; the fixture's rows go back in.
    private func keepTimelineSeeded() {
        ChatRoutesFixture.seedTimelineIfNeeded(into: reducer)
        withObservationTracking {
            _ = reducer.items
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.keepTimelineSeeded() }
        }
    }

    private static func offerThings(on connection: ServerConnection) {
        connection.setSplitStreamCapabilitiesForTesting(pins: true, pluginChat: [PluginScreenSidebarEntry(
            id: "acme.almanac", title: "Almanac", icon: "calendar", order: 0, scopes: ["session"],
            at: "chat", opens: "pane", size: "wide", inMenu: true
        )])
        connection.serverCapabilities?.chatOffers = ServerInfo.CapabilityVersion(version: 1)
        connection.serverCapabilities?.things = ServerInfo.ThingsCapability(version: 1, origins: [])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The list is on screen first, as it is in the app, before the chat opens
    /// above it.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didPushChat else { return }
        didPushChat = true
        stack.pushViewController(chat, animated: false)
        // `CHAT_ROUTES_OPEN=git,context,chat`: the tabs that are open, the last of them shown. `page:guide`
        // is one of `ChatRoutesPages`; `form` and `quick` are pages over the last one: a plugin's form, and Quick
        // Comments being edited.
        if let names = ProcessInfo.processInfo.environment["CHAT_ROUTES_OPEN"] {
            Task { [chat] in
                try? await Task.sleep(for: .seconds(1))
                let panels: [String: ChatPanel] = ["files": .files, "git": .git, "outline": .outline, "context": .context, "view": .panel("acme.almanac")]
                for name in names.split(separator: ",").map(String.init) {
                    if name == "file" {
                        ChatRoutesFixture.openFromTimeline(.workspaceFile(UserMessagePathPill(kind: .repoFile, path: ChatRoutesFixture.changedPath)))
                    } else if name.hasPrefix("page:") {
                        let path = "pages/\(name.dropFirst(5)).html"
                        ChatRoutesFixture.openFromTimeline(.workspaceFile(UserMessagePathPill(kind: .repoFile, path: path)))
                    } else if name == "share" {
                        chat.showPanel(.share)
                    } else if name == "form" || name == "quick", let root = chat.root {
                        let page = name == "form" ? Self.form(root: root) : QuickCommentsViewController(root: root)
                        if let first = chat.attachedLeaf.rootScreen { Router.push(page, from: first) }
                        page.loadViewIfNeeded()
                        if name == "quick" { page.setEditing(true, animated: false) }
                    } else if let made = name.split(separator: "-").last, name.hasPrefix("made-") {
                        chat.showPanel(.thing("made-\(made)"))
                    } else if name == "chat" {
                        chat.showTab(nil)
                    } else {
                        chat.showPanel(panels[name])
                    }
                    try? await Task.sleep(for: .seconds(0.4))
                }
            }
        }
        // A near-invisible control a UI test taps to open a real file as a tab.
        let openFile = UIButton(type: .custom)
        openFile.backgroundColor = UIColor.black.withAlphaComponent(0.01)
        openFile.accessibilityIdentifier = "tabs.openFile"
        openFile.accessibilityLabel = "tabs.openFile"
        openFile.addAction(UIAction { _ in
            ChatRoutesFixture.openFromTimeline(
                .workspaceFile(UserMessagePathPill(kind: .repoFile, path: ChatRoutesFixture.changedPath))
            )
        }, for: .primaryActionTriggered)
        openFile.frame = CGRect(x: 2, y: 70, width: 12, height: 12)
        view.addSubview(openFile)
        let openRead = UIButton(type: .custom)
        openRead.backgroundColor = UIColor.black.withAlphaComponent(0.01)
        openRead.accessibilityIdentifier = "tabs.openRead"
        openRead.accessibilityLabel = "tabs.openRead"
        openRead.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            readCount += 1
            chat.showPanel(.read("proc://read-\(readCount)"))
        }, for: .primaryActionTriggered)
        openRead.frame = CGRect(x: 2, y: 86, width: 12, height: 12)
        view.addSubview(openRead)
    }
}

/// Stands in for All Sessions: a full-width content view pinned to the safe
/// area. A leftover companion width from a popped chat's attached leaf
/// narrows this instead of letting it fill the window, which is the
/// regression this harness exists to show.
private final class PaneSessionListPlaceholder: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Sessions"
        view.accessibilityIdentifier = "panes.sessionList"
        view.backgroundColor = .systemBackground
        let content = UIView()
        content.backgroundColor = .secondarySystemBackground
        content.accessibilityIdentifier = "panes.sessionList.content"
        content.isAccessibilityElement = true
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            content.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
        ])
    }
}
#endif
