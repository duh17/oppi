import Foundation
import Testing
import UIKit
@testable import Oppi

/// A chat view's drawer in a durable chat, opened from its pill, with the page served over a
/// scripted screens stream: the composer keeps its height and its place inside the safe area
/// whatever the drawer holds; the drawer is as tall as its page, however short, up to the room
/// above the composer, and scrolls past it; an item's chevron opens its detail in place, with the
/// drawer still open; and the page's own screen offers Pin only for a view its server lists as
/// pinnable.
@MainActor
@Suite("Chat view drawer in a chat", .serialized)
struct ChatViewDrawerInChatTests {
    private static let view = "background-jobs"
    private static let pill = "extension-strip-aboveEditor-pill-view-\(view)"
    private static let drawer = "extension-strip-aboveEditor-drawer-view-\(view)"
    private static let row = "screen.\(view).list.running.bash-1"

    @Test("a tall drawer leaves the composer in place, and its chevron opens the detail in it")
    func tallDrawerLeavesTheComposerInPlace() async throws {
        let host = try await Host.open()
        defer { host.hide() }
        let composer = try #require(host.chat.composer.viewIfLoaded)
        let atRest = host.frame(of: composer)
        try #require(atRest.height > 40, "the composer never laid out: \(atRest)")

        try await host.openDrawer(page: Self.jobs(lines: 8))
        let drawer = try #require(host.find(Self.drawer), "the drawer did not open")
        let page = try #require(host.page, "the drawer did not mount the view's page")
        try host.expectComposer(at: atRest, "with the drawer open")
        // One way out of the drawer besides its pill: the page full screen, on its first header.
        #expect(host.find("chatView.menu.fullScreen", in: page.view) != nil, "the first header has no full-screen button")
        #expect(host.find("chatView.drawer.menu") == nil && host.find("extension-strip-aboveEditor-drawer-collapse") == nil)
        #expect(host.frame(of: drawer).maxY <= host.frame(of: composer).minY + 0.5, "the drawer covers the composer")

        // The chevron, as a tap sends it: the detail opens under its row, the drawer stays.
        let chevron = try #require(host.find("\(Self.row).detail", in: page.view) as? UIControl, "the row has no chevron")
        chevron.sendActions(for: .primaryActionTriggered)
        let opened = await host.settle { page.items(in: "running").contains("bash-1.tail") }
        #expect(opened, "the detail did not open: \(page.items(in: "running"))")
        #expect(host.find(Self.drawer) === drawer, "the drawer closed")
        try host.expectComposer(at: atRest, "with the detail open")
        // Taller than the view's cap (`wide`, 440 pt) now: the drawer stops there and scrolls.
        let list = page.collectionView
        #expect(list.bounds.height <= ChatViewDrawerMetrics.maxHeight(.wide) + 0.5, "the drawer outgrew its cap: \(list.bounds)")
        #expect(list.contentSize.height > list.bounds.height, "the open detail fits: \(list.contentSize) in \(list.bounds)")

        // Closed again by its chevron, and the drawer shrinks back to its rows.
        chevron.sendActions(for: .primaryActionTriggered)
        let closed = await host.settle { page.items(in: "running") == ["bash-1"] }
        #expect(closed, "the detail did not close: \(page.items(in: "running"))")
        try host.expectComposer(at: atRest, "with the detail closed")
    }

    @Test("with less room above the composer, as with the keyboard up, the drawer gives way and scrolls")
    func drawerGivesWayToTheComposer() async throws {
        let host = try await Host.open()
        defer { host.hide() }
        try await host.openDrawer(page: Self.jobs(lines: 8))
        let page = try #require(host.page)
        let chevron = try #require(host.find("\(Self.row).detail", in: page.view) as? UIControl)
        chevron.sendActions(for: .primaryActionTriggered)
        let opened = await host.settle { page.items(in: "running").contains("bash-1.tail") }
        try #require(opened, "the detail did not open")

        // The keyboard takes the bottom of the chat: the composer rides on it at its own height.
        let composer = try #require(host.chat.composer.viewIfLoaded)
        let atRest = host.frame(of: composer)
        let keyboard = host.window.bounds.height * 0.45
        host.navigation.additionalSafeAreaInsets.bottom = keyboard
        _ = await host.settle { abs(host.frame(of: composer).maxY - (atRest.maxY - keyboard)) < 0.5 }
        let raised = host.frame(of: composer)
        #expect(abs(raised.height - atRest.height) < 0.5, "the composer lost height: \(raised) from \(atRest)")
        #expect(abs(raised.maxY - (atRest.maxY - keyboard)) < 0.5, "the composer is not on the keyboard: \(raised)")
        // The drawer takes the room left above the composer, under the bar, and scrolls its page.
        let drawer = try #require(host.find(Self.drawer))
        let top = host.window.safeAreaInsets.top
        #expect(host.frame(of: drawer).minY >= top, "the drawer runs under the bar: \(host.frame(of: drawer)), safe top \(top)")
        #expect(host.frame(of: drawer).maxY <= raised.minY + 0.5, "the drawer covers the composer")
        let list = page.collectionView
        #expect(list.bounds.height > 0 && list.contentSize.height > list.bounds.height, "the page does not scroll: \(list.contentSize) in \(list.bounds)")
    }

    @Test("a drawer whose page is one folded section is as tall as that section's header")
    func drawerFitsAFoldedSection() async throws {
        let host = try await Host.open()
        defer { host.hide() }
        try await host.openDrawer(page: Self.finishedOnly()) { page in page.collectionView.contentSize.height > 0 }
        let page = try #require(host.page)
        let list = page.collectionView
        let drawer = try #require(host.find(Self.drawer))
        let body = try #require(Host.subviews(of: ChatViewDrawerBody.self, in: drawer).first)
        let fits = await host.settle {
            let content = list.contentSize.height + list.adjustedContentInset.top + list.adjustedContentInset.bottom
            return abs(body.bounds.height - content) < 1
        }
        #expect(fits, "the drawer \(body.bounds.height) pt for a page of \(list.contentSize.height) pt")
        let pixels = body.bounds.height * body.traitCollection.displayScale
        #expect(abs(pixels.rounded() - pixels) < 0.0001, "the drawer stands between pixels: \(body.bounds.height) pt")
        // Folded, the section shows its header and no row, so the drawer is its header's height.
        let items = page.dataSource?.snapshot().itemIdentifiers ?? []
        let shown = items.contains { slot in
            if case .item(let id) = slot { id.contains("bash-0") } else { false }
        }
        #expect(!shown, "the folded section shows its row: \(items)")
    }

    @Test("the page's own screen offers Pin only for a view its server lists as pinnable", arguments: [true, false])
    func pageOffersPinOnlyForAPinnableView(pinnable: Bool) async throws {
        let host = try await Host.open(pinnable: pinnable)
        defer { host.hide() }
        let page = try #require(host.chat.makeChatViewScreen(Self.view, page: nil, closes: false))
        page.loadViewIfNeeded()
        page.setNeedsUpdateProperties()
        page.updatePropertiesIfNeeded()
        let more = page.navigationItem.rightBarButtonItems?.first { $0.accessibilityIdentifier == "screen.\(Self.view).list.more" }
        let items = (page.pinMenu?() ?? []).map { ($0 as? UIAction)?.accessibilityIdentifier }
        #expect((more != nil) == pinnable, "the page's … menu shows \(more != nil) for pinnable \(pinnable)")
        #expect(items == (pinnable ? ["chatView.menu.pin"] : []))
    }

    @Test("a chat view in its drawer has no pull to refresh, while its own screen keeps it")
    func drawerHasNoPullToRefreshWhileOwnScreenKeepsIt() async throws {
        let host = try await Host.open()
        defer { host.hide() }
        try await host.openDrawer(page: Self.finishedOnly()) { page in page.collectionView.contentSize.height > 0 }
        let drawerPage = try #require(host.page, "the drawer did not mount the view's page")
        #expect(
            drawerPage.collectionView.refreshControl == nil,
            "a live chat-view drawer must not install a pull-to-refresh control"
        )

        let fullScreenPage = try #require(host.chat.makeChatViewScreen(Self.view, page: nil, closes: false))
        fullScreenPage.loadViewIfNeeded()
        #expect(
            fullScreenPage.collectionView.refreshControl != nil,
            "the chat view's own full-screen page keeps pull-to-refresh"
        )
    }

    // MARK: - Pages

    /// The jobs view's page with nothing running: Finished alone, folded.
    private static func finishedOnly() -> JSONValue {
        .object([
            "title": .string("Jobs"),
            "sections": .array([.object([
                "id": .string("finished"), "header": .string("Finished"), "collapsed": .bool(true),
                "rows": .array([.object([
                    "kind": .string("item"), "id": .string("bash-0"), "title": .string("ls"), "symbol": .string("terminal"),
                    "status": .object(["text": .string("exit 0 · 1s"), "tone": .string("success")]),
                ])]),
            ])]),
        ])
    }

    /// The jobs view's page: one running job with Stop, its detail (its last output, `lines` long
    /// lines, a port, Full output), and Finished, folded.
    private static func jobs(lines: Int) -> JSONValue {
        let output = (1...lines).map { "step \($0): compiling and linking the targets of the build, then signing them" }
        var detail: [JSONValue] = [
            .object(["kind": .string("text"), "id": .string("bash-1.tail"), "text": .string(output.joined(separator: "\n")),
                     "mono": .bool(true), "style": .string("footnote")]),
        ]
        detail += [
            .object(["kind": .string("text"), "id": .string("bash-1.port54720"), "text": .string("Port 54720 · localhost only"),
                     "style": .string("footnote")]),
            .object(["kind": .string("item"), "id": .string("bash-1.output"), "title": .string("Full output"),
                     "symbol": .string("doc.text"), "link": .string("oppi://read?session=s&url=proc%3A%2F%2Fbash-1")]),
        ]
        let job: JSONValue = .object([
            "kind": .string("item"), "id": .string("bash-1"), "title": .string("e2e.sh"), "symbol": .string("terminal"),
            "subtitle": .string("kills in 1h 22m"),
            "status": .object(["text": .string("Running · worktree · 72.3% · 751 MB · :54720"), "tone": .string("accent")]),
            "since": .number(Date().timeIntervalSince1970 * 1000 - 466_000),
            "action": .object(["id": .string("stop"), "title": .string("Stop"), "role": .string("destructive")]),
            "detail": .array(detail),
        ])
        return .object([
            "title": .string("Jobs"),
            "sections": .array([
                .object(["id": .string("running"), "header": .string("Running"), "rows": .array([job])]),
                .object([
                    "id": .string("finished"), "header": .string("Finished"), "collapsed": .bool(true),
                    "rows": .array([.object([
                        "kind": .string("item"), "id": .string("bash-0"), "title": .string("ls"), "symbol": .string("terminal"),
                        "status": .object(["text": .string("exit 0 · 1s"), "tone": .string("success")]),
                    ])]),
                ]),
            ]),
        ])
    }

    // MARK: - Host

    /// A durable chat on an iPhone-sized scene window, its server's screens over scripted sockets.
    @MainActor
    private final class Host {
        let chat: ChatViewController
        let navigation: UINavigationController
        let window: UIWindow
        let sessionId: String
        private let factory: ScriptedScreenSocketFactory
        // Held for the test: the chat and the window trait do not own them.
        private let appNavigation: SceneNavigation
        private let appRoot: AppRootEnvironment
        private var watchedPage: String?

        private init(
            chat: ChatViewController, navigation: UINavigationController, window: UIWindow, sessionId: String,
            factory: ScriptedScreenSocketFactory, appNavigation: SceneNavigation, appRoot: AppRootEnvironment
        ) {
            self.chat = chat
            self.navigation = navigation
            self.window = window
            self.sessionId = sessionId
            self.factory = factory
            self.appNavigation = appNavigation
            self.appRoot = appRoot
        }

        /// `pinnable`: the server lists the view as pinnable, on a server that keeps pins.
        static func open(pinnable: Bool? = nil) async throws -> Host {
            let sessionId = "drawer-\(UUID().uuidString)"
            let (connection, _) = await makeTestConnection(sessionId: sessionId)
            var session = makeTestSession(id: sessionId, status: .ready)
            session.engine = .durable
            connection.sessionStore.upsert(session)
            connection.setSplitStreamCapabilitiesForTesting(
                durableSessions: true,
                pins: true,
                pluginSidebar: [],
                pluginChat: [PluginScreenSidebarEntry(
                    id: ChatViewDrawerInChatTests.view, title: "Jobs", icon: "terminal", order: 1, scopes: ["session"],
                    at: "chat", opens: "drawer", size: "wide", pinnable: pinnable
                )]
            )
            let factory = ScriptedScreenSocketFactory(pings: [])
            let screenURL = try #require(URL(string: "wss://127.0.0.1:7749/screens/stream"))
            let stream = PluginScreenStream(
                endpoint: {
                    PluginScreenStream.Endpoint(
                        url: screenURL,
                        token: { "test-token" }, renewer: nil, tlsCertFingerprint: nil,
                        tlsServerName: nil, tunnelRoute: .direct
                    )
                },
                webSocketFactory: factory.makeTransport
            )
            PluginScreenStream._installForTesting(stream, for: connection)

            let appNavigation = SceneNavigation()
            let appRoot = makeTestAppRoot()
            let chat = ChatViewController(sessionId: sessionId, connection: connection, navigation: appNavigation)
            let navigation = UINavigationController(rootViewController: chat)
            let window = makeSceneWindow()
            window.traitOverrides.appRootEnvironment = appRoot
            window.rootViewController = navigation
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            let host = Host(
                chat: chat, navigation: navigation, window: window, sessionId: sessionId, factory: factory,
                appNavigation: appNavigation, appRoot: appRoot
            )
            // The chat watches its index of views: one, the jobs view, as its pill.
            let index = try await host.watch(entry: ChatViews.indexEntry)
            let link = "oppi://panel?session=\(sessionId)&id=\(ChatViewDrawerInChatTests.view)"
            try host.send(.object([
                "title": .string("Chat"),
                "sections": .array([.object(["id": .string("views"), "rows": .array([.object([
                    "kind": .string("item"), "id": .string(ChatViewDrawerInChatTests.view), "title": .string("Jobs"),
                    "symbol": .string("terminal"), "status": .object(["text": .string("1 running"), "tone": .string("accent")]),
                    "link": .string(link),
                ])])])]),
            ]), to: index)
            let shown = await host.settle { host.find(ChatViewDrawerInChatTests.pill) != nil }
            if !shown { host.hide() }
            try #require(shown, "the chat never showed the view's pill")
            return host
        }

        /// Taps the pill, and serves `page` to the drawer's watch, until `ready` holds for the page.
        func openDrawer(
            page value: JSONValue,
            ready: @escaping (PluginScreenViewController) -> Bool = { $0.shownItems.contains("bash-1") }
        ) async throws {
            let pill = try #require(find(ChatViewDrawerInChatTests.pill) as? UIControl)
            pill.sendActions(for: .touchUpInside)
            let watch = try await watch(entry: ChatViewDrawerInChatTests.view)
            try send(value, to: watch)
            let rows = await settle { [self] in page.map(ready) == true }
            try #require(
                rows,
                "the drawer's page never showed its rows: page \(page.map { "\($0.shownItems)" } ?? "none"), drawer \(find(ChatViewDrawerInChatTests.drawer) != nil), sent \(factory.sockets.map(\.sent))"
            )
        }

        /// The drawer's page while it is open.
        var page: PluginScreenViewController? {
            chat.children.compactMap { $0 as? PluginScreenViewController }.first { $0.entry == ChatViewDrawerInChatTests.view }
        }

        func frame(of view: UIView) -> CGRect { view.convert(view.bounds, to: window) }

        static func subviews<T: UIView>(of type: T.Type, in root: UIView) -> [T] {
            root.subviews.flatMap { child -> [T] in ((child as? T).map { [$0] } ?? []) + subviews(of: type, in: child) }
        }

        /// The composer is where it was at rest, at its height, inside the safe area.
        func expectComposer(at rest: CGRect, _ when: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
            let frame = frame(of: chat.composer.view)
            let bottom = window.bounds.maxY - window.safeAreaInsets.bottom
            #expect(abs(frame.minY - rest.minY) < 0.5 && abs(frame.height - rest.height) < 0.5,
                    "\(when), the composer moved: \(frame) from \(rest)", sourceLocation: sourceLocation)
            #expect(frame.maxY <= bottom + 0.5, "\(when), the composer runs past the safe area: \(frame), bottom \(bottom)",
                    sourceLocation: sourceLocation)
        }

        /// Runs the window's passes until `ready` holds.
        func settle(_ ready: @escaping () -> Bool) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(5)) { [window] in
                window.layoutIfNeeded()
                return ready()
            }
        }

        func find(_ identifier: String, in root: UIView? = nil) -> UIView? {
            func search(_ view: UIView) -> UIView? {
                if view.accessibilityIdentifier == identifier { return view }
                for child in view.subviews { if let found = search(child) { return found } }
                return nil
            }
            return search(root ?? window)
        }

        /// The id of the watch the app opened for `entry`, once it has.
        private func watch(entry: String) async throws -> String {
            let socket = try await factory.socket(0)
            var id: String?
            let watched = await settle {
                id = socket.sent.compactMap { text -> String? in
                    guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                          object["type"] as? String == "watch", object["entry"] as? String == entry else { return nil }
                    return object["watch"] as? String
                }.last
                return id != nil
            }
            try #require(watched, "the app never watched \(entry)")
            return try #require(id)
        }

        private func send(_ value: JSONValue, to watch: String) throws {
            let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
            factory.sockets[0].yield(#"{"type":"value","watch":"\#(watch)","value":\#(json)}"#)
        }

        func hide() {
            window.isHidden = true
            window.rootViewController = nil
        }
    }
}
