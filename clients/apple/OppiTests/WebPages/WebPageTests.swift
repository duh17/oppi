import Foundation
import Network
import Testing
import UIKit
import WebKit
@testable import Oppi

@Suite("Web page origin and bridge")
@MainActor
struct WebPagePolicyTests {
    private let origin = WebOrigin(URL(string: "https://Mac.example:8443/base")!)!

    @Test func theMainFrameStaysOnTheServersOrigin() {
        func goes(_ address: String, isLink: Bool = false) -> WebOrigin.Navigation {
            origin.navigation(to: URL(string: address), isLink: isLink)
        }
        #expect(goes("https://mac.example:8443/w/a?b=1#c") == .load)
        for other in ["http://mac.example:8443/", "https://mac.example/", "https://mac.example:8444/", "https://evil.example:8443/",
                      "https://mac.example.evil:8443/", "https://mac.example:8443@evil.example/"] {
            #expect(goes(other) == .refuse, "\(other)")
            #expect(goes(other, isLink: true) == .askToOpen(URL(string: other)!), "\(other)")
        }
        for scheme in ["about:blank", "data:text/html,x", "oppi://connect?x=1", "mailto:a@b.example", "tel:1", "file:///etc/hosts"] {
            #expect(goes(scheme, isLink: true) == .refuse, "\(scheme)")
        }
        #expect(WebOrigin(URL(string: "https://mac.example")!) == WebOrigin(scheme: "https", host: "mac.example", port: 0))
        #expect(WebOrigin(URL(string: "https://[fd00::1]:8443")!)?.page(at: "/w")?.absoluteString == "https://[fd00::1]:8443/w")
    }

    @Test func aLinkIsAPathOnTheServer() {
        #expect(origin.page(at: "/open/x#code")?.absoluteString == "https://mac.example:8443/open/x#code")
        for refused in ["https://mac.example:8443/a", "//evil.example/a", "a", "", "javascript:alert(1)", "/\\evil.example/a"] {
            let url = origin.page(at: refused)
            #expect(url == nil || WebOrigin(url) == origin, "\(refused)")
            if !refused.hasPrefix("/\\") { #expect(url == nil, "\(refused)") }
        }
    }

    @Test func thePairedCertificateAnswersForTheServerAlone() {
        func covers(_ host: String, _ port: Int) -> Bool {
            origin.covers(URLProtectionSpace(
                host: host, port: port, protocol: "https", realm: nil, authenticationMethod: NSURLAuthenticationMethodServerTrust
            ))
        }
        #expect(covers("mac.example", 8443))
        #expect(!covers("mac.example", 443))
        #expect(!covers("cdn.example", 8443))
    }

    @Test func theBridgeReadsOnlyWhatTheSpecAllows() {
        func read(_ fields: [String: Any]) -> WebPageBridge.Message? {
            WebPageBridge.read(fields.merging(["version": 1]) { given, _ in given })
        }
        #expect(read(["kind": "hello", "appearance": "dark"]) == .hello)
        #expect(read(["kind": "ready", "sequence": 3]) == .ready(3))
        #expect(read(["kind": "signedOut", "sequence": 3]) == .signedOut(3))
        #expect(read(["kind": "bye"]) == .bye)
        // Where the page is comes from `oppi.page` alone, never from an address of the bridge's.
        #expect(read(["kind": "route", "key": "/w/a?x=1", "title": "A", "entry": "push"]) == nil)
        // Another version, an unknown kind or field, and values that do not fit.
        #expect(read(["kind": "hello", "appearance": "dark", "version": 2]) == nil)
        #expect(read(["kind": "bye", "version": true]) == nil)
        #expect(read(["kind": "drag", "files": [Any]()]) == nil)
        #expect(read(["kind": "bye", "extra": 1]) == nil)
        #expect(read(["kind": "hello", "appearance": "blue"]) == nil)
        for number in [0, 1.5, true, "1"] as [Any] { #expect(read(["kind": "ready", "sequence": number]) == nil) }
        #expect(WebPageBridge.read("ready") == nil)
    }

    @Test func onlyAnAnswerToTheLatestHelloCounts() {
        var bridge = WebPageBridge()
        #expect(bridge.values(insets: .zero) == nil)
        #expect(!bridge.answersHello(1))
        let hello = bridge.hello(insets: UIEdgeInsets(top: 0, left: 1, bottom: 34, right: 2))
        #expect(hello["sequence"] as? Int == 1)
        #expect(((hello["values"] as? [String: Any])?["insets"] as? [String: CGFloat])?["bottom"] == 34)
        #expect(bridge.values(insets: .zero)?["sequence"] as? Int == 2)
        #expect(bridge.answersHello(1))
        _ = bridge.hello(insets: .zero)
        #expect(!bridge.answersHello(2))
        #expect(bridge.answersHello(3))
    }
}

/// The screen against a page server on this device's loopback.
@Suite("Web page screen", .serialized)
@MainActor
struct WebPageScreenTests {
    private static func item(_ thing: String = "board", place: String = "p", title: String = "Board") -> String {
        #"{"title":"\#(title)","show":"dressed","path":"\#(path(thing, place: place))"}"#
    }
    private nonisolated static func path(_ thing: String, place: String = "p") -> String { "/at/w/\(place)/t/\(thing)?app=oppi.mobile.thing" }
    fileprivate static let serverId = "sha256:web-page"

    /// A thing's page as the server's plugin makes it: it listens, then says what it is, and holds a stream open.
    /// `go` moves it to another thing as a tap inside it does.
    private static let bridged = """
    <script>
    const host = webkit.messageHandlers.piHost, heard = [];
    const tell = (title, thing, menu = [], main = null) => host.postMessage({ kind: 'oppi.page', version: 1, title, thing, menu, main });
    const names = { board: 'Board', deep: 'Deep', unheard: 'Unheard' };
    const show = (thing) => tell(names[thing], thing, [{ id: 'pen@' + thing, title: 'Pen' }], { title: 'Share ' + names[thing] });
    const go = (thing) => { history.pushState(thing, '', '/open?' + thing); show(thing); };
    addEventListener('popstate', (event) => show(event.state ?? 'board'));
    addEventListener('pi-host', ({ detail }) => {
      heard.push(detail);
      if (detail.kind === 'hello') host.postMessage({ kind: 'ready', version: 1, sequence: detail.sequence });
    });
    host.postMessage({ kind: 'hello', version: 1, appearance: 'system' });
    tell('', '');
    show('board');
    fetch('/stream');
    </script>
    """
    private static let signedOut = """
    <script>
    webkit.messageHandlers.piHost.postMessage({ kind: 'oppi.page', version: 1, title: '', thing: '', menu: [], main: null });
    addEventListener('pi-host', ({ detail }) =>
      webkit.messageHandlers.piHost.postMessage({ kind: 'signedOut', version: 1, sequence: detail.sequence }));
    </script>
    """

    /// Web content starts its own process, which can take seconds on a busy machine.
    private func eventually(_ predicate: () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(20), predicate)
    }

    private struct Fixture {
        let root: AppRootEnvironment
        let route: ServerItemViewController
        let places: ScriptedPlaces
        let opened: TestOpenRequestRecorder
        let window: UIWindow
        let scope: TestURLProtocol.RouteScope
        let asked: AskedPaths

        @MainActor var page: WebPageViewController? { route.content as? WebPageViewController }
        @MainActor var main: UIButton? { page.flatMap { WebPageScreenTests.view("webPage.main", in: $0.view) } as? UIButton }
        @MainActor var state: String? { page.flatMap { WebPageScreenTests.view("webPage.state", in: $0.view) }?.accessibilityValue }

        @MainActor var alert: UIAlertController? { window.rootViewController?.presentedViewController as? UIAlertController }

        @MainActor func end() {
            page?.close()
            hideTestWindow(window)
            ScopedLockService.shared.forgetServer(WebPageScreenTests.serverId)
            scope.end()
        }

        /// What a script in the page answers.
        @MainActor func run(_ script: String) async throws -> Any? { try await #require(page?.webView).evaluateJavaScript(script) }
    }

    private final class AskedPaths: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        var all: [String] { lock.withLock { paths } }
        func add(_ path: String) { lock.withLock { paths.append(path) } }

        private var home = #"{"session":null,"workspace":"p"}"#
        /// Where the server says its things live, as JSON.
        var lives: String {
            get { lock.withLock { home } }
            set { lock.withLock { home = newValue } }
        }

        private var pins: [String] = []
        /// What was sent to be pinned.
        var pinned: [String] {
            get { lock.withLock { pins } }
            set { lock.withLock { pins = newValue } }
        }

        private var nonces: [String: String] = [:]
        /// A challenge for `path`, usable once.
        func challenge(_ path: String) -> String {
            lock.withLock {
                let nonce = "n-\(nonces.count + 1)"
                nonces[nonce] = path
                return nonce
            }
        }
        func redeem(_ nonce: String, for path: String) -> Bool {
            lock.withLock {
                defer { nonces[nonce] = "" }
                return nonces[nonce] == path
            }
        }
    }

    private static func view(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        return view.subviews.lazy.compactMap { Self.view(identifier, in: $0) }.first
    }

    /// The route's screen over `server`, whose links lead to `/open#code`.
    private func show(
        _ server: PageServer, link: String = "/open#code", refusing refused: String? = nil, locked: Bool = false,
        before: (AskedPaths, ScriptedPlaces) throws -> Void = { _, _ in }
    ) async throws -> Fixture {
        let port = Int(try #require(await server.ready()))
        let asked = AskedPaths()
        let scope = TestURLProtocol.routeScope { request in
            if let parts = request.url?.path.split(separator: "/"), parts.first == "things", let id = parts.last {
                return try mockJSONResponse(json: #"{"id":"\#(id)","type":"Board","home":\#(asked.lives)}"#, for: request)
            }
            if request.url?.path == "/pins", request.httpMethod == "POST" {
                let body = try JSONSerialization.jsonObject(with: request.httpBodyStream.map(ServerPageDoorTests.read) ?? request.httpBody ?? Data())
                asked.pinned.append(((body as? [String: Any])?["target"] as? [String: Any])?["id"] as? String ?? "")
            }
            guard request.url?.path.hasPrefix("/web-pages/") == true else { return try mockJSONResponse(json: "{}", for: request) }
            let body = try JSONSerialization.jsonObject(with: request.httpBodyStream.map(ServerPageDoorTests.read) ?? request.httpBody ?? Data()) as? [String: String]
            let path = body?["path"] ?? ""
            if request.url?.path == "/web-pages/challenge" {
                return try mockJSONResponse(json: #"{"nonce":"\#(asked.challenge(path))","person":"person-1","expiresAt":0}"#, for: request)
            }
            asked.add(path)
            let nonce = body?["nonce"] ?? ""
            let lines = "oppi-web-page-v1\nperson-1\ndev-1\nsha256:web-page\n\(path)\n\(nonce)"
            let isRight = try DeviceKeyProvider.shared.loadOrCreate().publicKey
                .verifies(body?["signature"] ?? "", of: Data(lines.utf8))
            guard isRight, asked.redeem(nonce, for: path) else {
                return try mockJSONResponse(status: 401, json: #"{"error":"The signature isn't right."}"#, for: request)
            }
            if path == refused { return try mockJSONResponse(status: 400, json: #"{"error":"Bad path"}"#, for: request) }
            return try mockJSONResponse(json: #"{"url":"\#(link)"}"#, for: request)
        }
        let root = try await makeTestAppRoot(readyServers: [TestReadyServer(
            id: Self.serverId, client: makeTestURLProtocolClient(port: port, scheme: "http")
        )])
        let connection = try #require(root.windowConnection)
        connection.setSplitStreamCapabilitiesForTesting()
        connection.attachedDeviceId = "dev-1"
        connection.serverCapabilities?.things = .init(version: 1, origins: [])
        let places = ScriptedPlaces(on: connection)
        try places.set(ServerPlaces.itemEntry, "board", Self.item())
        try places.set(ServerPlaces.itemEntry, "deep", Self.item("deep", title: "Deep"))
        try before(asked, places)
        if locked { ScopedLockService.shared.lock(.workspace(serverId: Self.serverId, workspaceId: "p")) }
        let route = ServerItemViewController(
            itemId: "board", title: "Board",
            in: ServerPlaceNavTarget(serverId: Self.serverId, placeId: "p"), root: root
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let opened = TestOpenRequestRecorder()
        root.opener._openRequestObserverForTesting = { opened.record($0) }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UINavigationController(rootViewController: route)
        window.makeKeyAndVisible()
        return Fixture(root: root, route: route, places: places, opened: opened, window: window, scope: scope, asked: asked)
    }

    @Test func aPageShowsOnItsReadyAndReloadComesBackToItsThingInANewStore() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        #expect(fixture.route.navigationItem.title == "Board")
        #expect(fixture.asked.all == [Self.path("board")])
        _ = try await fixture.run("go('deep')")
        #expect(await eventually { fixture.route.navigationItem.title == "Deep" })
        let store = try #require(fixture.page?.webView?.configuration.websiteDataStore)
        #expect(!store.isPersistent)

        fixture.page?.open()
        #expect(fixture.state == "loading")
        #expect(await eventually { fixture.state == "page" })
        #expect(fixture.asked.all == [Self.path("board"), Self.path("deep")])
        #expect(fixture.page?.webView?.configuration.websiteDataStore !== store)
    }

    @Test func aStrokeInsideThePageIsThePagesAndNotBack() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        let stack = try #require(fixture.route.navigationController)
        #expect(stack.interactiveContentPopGestureRecognizer?.isEnabled == false)
        #expect(stack.interactivePopGestureRecognizer?.isEnabled == true)

        stack.pushViewController(UIViewController(), animated: false)
        #expect(await eventually { stack.interactiveContentPopGestureRecognizer?.isEnabled == true })
    }

    @Test func losingPlacesEndsThePageAndItsConnections() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" && server.streams == 1 })
        weak let webView = fixture.page?.webView
        weak let store = webView?.configuration.websiteDataStore
        #expect(store != nil)

        fixture.root.windowConnection?.serverCapabilities?.places = nil
        #expect(await eventually { fixture.page == nil })
        #expect(await eventually { server.streams == 0 && webView == nil && store == nil })
    }

    @Test func aRefusedPairingAndALeftScreenEndThePage() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        let connection = try #require(fixture.root.windowConnection)
        weak let webView = fixture.page?.webView
        weak let store = webView?.configuration.websiteDataStore
        connection.devicePairing = .rejected
        #expect(await eventually { fixture.page == nil && webView == nil && store == nil })
        connection.devicePairing = .paired
        #expect(await eventually { fixture.state == "page" && server.streams == 1 })

        let page = try #require(fixture.page)
        (fixture.window.rootViewController as? UINavigationController)?.setViewControllers([UIViewController()], animated: false)
        #expect(await eventually { page.webView == nil && server.streams == 0 })
    }

    @Test(arguments: ["places", "pairing", "server"])
    func aCoveredPageEndsWithWhatLetItIn(_ what: String) async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" && server.streams == 1 })
        let page = try #require(fixture.page)
        (fixture.window.rootViewController as? UINavigationController)?.pushViewController(UIViewController(), animated: false)
        #expect(await eventually { page.view.window == nil })
        #expect(page.webView != nil, "a screen above alone keeps the page")
        switch what {
        case "places": page.connection.serverCapabilities?.places = nil
        case "pairing": page.connection.devicePairing = .rejected
        default: await fixture.root.coordinator.removeServer(id: Self.serverId)
        }
        #expect(await eventually { page.webView == nil && server.streams == 0 })
    }

    @Test func removingTheServerDropsTheWebViewAndItsStore() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" && server.streams == 1 })
        weak let webView = fixture.page?.webView
        weak let store = webView?.configuration.websiteDataStore
        await fixture.root.coordinator.removeServer(id: Self.serverId)
        #expect(await eventually { fixture.page == nil && server.streams == 0 && webView == nil && store == nil })
    }

    /// WebKit reports a script's `a.click()` as a tapped link, so only the confirm reaches the opener.
    @Test func aScriptsLinkReachesTheOpenerOnlyThroughTheConfirm() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged + """
        <a id=app href="oppi://connect?x=1">App</a><a id=web href="https://outside.example/a">Web</a>
        """])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        let webView = try #require(fixture.page?.webView)
        // Scripts opening windows without a gesture are this configuration's to refuse; here one is let through.
        webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true

        _ = try? await webView.evaluateJavaScript("document.getElementById('app').click()")
        _ = try? await webView.evaluateJavaScript("document.getElementById('web').click()")
        #expect(await eventually { fixture.alert != nil })
        let first = try #require(fixture.alert)
        #expect(first.message == "https://outside.example/a")
        #expect(fixture.opened.requests.isEmpty)
        try await tapAlertAction("sandbox-web.open-link", on: first)
        #expect(fixture.opened.requests == [.webLink(try #require(URL(string: "https://outside.example/a")))])

        _ = try? await webView.evaluateJavaScript("window.open('https://outside.example/b'); 0")
        #expect(await eventually { fixture.alert != nil })
        try await tapAlertAction("sandbox-web.open-link-cancel", on: try #require(fixture.alert))
        _ = try? await webView.evaluateJavaScript("document.getElementById('web').click()")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { fixture.alert == nil })
        #expect(fixture.opened.requests.count == 1)
    }

    @Test func aSubframesNewWindowNeverMovesTheMainFrame() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged + "<iframe src='/frame'></iframe>", "/frame": "<p>Frame</p>", "/moved": "<p>Moved</p>"])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" && server.served.contains("/frame") })
        let webView = try #require(fixture.page?.webView)
        webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        _ = try? await webView.evaluateJavaScript("frames[0].eval(\"window.open('/moved')\"); 0")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { !server.served.contains("/moved") })
        #expect(webView.url?.path == "/open")
        // The main frame's own new window loads in place.
        _ = try? await webView.evaluateJavaScript("window.open('/moved'); 0")
        #expect(await eventually { server.served.contains("/moved") })
    }

    @Test func aPageThatKeepsCrashingIsReopenedOnce() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        let page = try #require(fixture.page)
        page.webViewWebContentProcessDidTerminate(try #require(page.webView))
        #expect(await eventually { fixture.state == "page" && fixture.asked.all.count == 2 })
        page.webViewWebContentProcessDidTerminate(try #require(page.webView))
        #expect(fixture.state == "failed")
        #expect(fixture.asked.all.count == 2)
    }

    @Test func retryAfterARefusedRouteOpensTheFirstPlace() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server, refusing: Self.path("deep"))
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        _ = try await fixture.run("go('deep')")
        #expect(await eventually { fixture.page?.thing == "deep" })
        fixture.page?.open()
        #expect(await eventually { fixture.state == "failed" })
        fixture.page?.open()
        #expect(await eventually { fixture.state == "page" })
        #expect(fixture.asked.all == ["board", "deep", "board"].map { Self.path($0) })
    }

    @Test func aSignedOutPageAsksForOneNewLinkThenSaysSo() async throws {
        let server = try PageServer(pages: ["/open": Self.signedOut])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "failed" })
        #expect(fixture.asked.all == [Self.path("board"), Self.path("board")])
        #expect(fixture.page?.webView == nil)
    }

    /// Ready or not: a page that says nothing, or only that it listens, may be blank.
    @Test(arguments: ["", "tell('', '');"])
    func aPageThatNeverSaysWhatItShowsFailsWithRetry(says: String) async throws {
        let mute = Self.bridged.replacingOccurrences(of: "tell('', '');", with: says).replacingOccurrences(of: "show('board');", with: "")
        let server = try PageServer(pages: ["/open": mute])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        let connection = try #require(fixture.root.windowConnection)
        let address = try #require(ServerPageAddress(Self.path("board")))
        let page = WebPageViewController(title: "Board", address: address, connection: connection, root: fixture.root, coverLimit: .seconds(6)) { _ in .open }
        fixture.window.rootViewController = page
        let state = { Self.view("webPage.state", in: page.view)?.accessibilityValue }
        #expect(state() == "loading")
        #expect(await eventually { state() == "failed" }, "it says \(state() ?? "nothing")")
        #expect(page.webView == nil)
        let words = ((Self.view("webPage.state", in: page.view) as? UIContentUnavailableView)?.configuration as? UIContentUnavailableConfiguration)?.secondaryText
        #expect(words == (says.isEmpty ? "Your computer took too long to answer." : "Your computer couldn\u{2019}t show this now."))
        page.close()
    }

    @Test func anErrorAnswerAndAForeignLinkFail() async throws {
        let server = try PageServer(pages: [:])
        let missing = try await show(server)
        #expect(await eventually { missing.state == "failed" })
        missing.end()
        let foreign = try await show(server, link: "https://evil.example/#code")
        defer { foreign.end(); server.cancel() }
        #expect(await eventually { foreign.state == "failed" })
        #expect(foreign.page?.webView == nil)
    }

    @Test func onlyTheMainFrameOfTheServersOriginSpeaksForThePage() async throws {
        let server = try PageServer(pages: ["/open": "<p>Plain</p>"])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.page?.webView?.backForwardList.currentItem != nil })
        let page = try #require(fixture.page)
        let own = WebOrigin(page.webView?.url)
        // Numbered far above any `hello`, so only the sender decides.
        let ready: [String: Any] = ["kind": "ready", "version": 1, "sequence": 1000]
        let says: [String: Any] = ["kind": "oppi.page", "version": 1, "title": "Forged", "thing": "deep", "menu": [Any](), "main": ["title": "Press"]]
        let link: [String: Any] = ["kind": "oppi.open", "link": "oppi://thing/other?server=\(Self.serverId)"]
        func send(from sender: WebOrigin?, isMainFrame: Bool) {
            for message in [ready, says, link] { page.receive(message, from: sender, isMainFrame: isMainFrame) }
        }
        send(from: own, isMainFrame: false)
        send(from: WebOrigin(scheme: "http", host: "127.0.0.1", port: 1), isMainFrame: true)
        send(from: nil, isMainFrame: true)
        #expect(fixture.state == "loading" && page.said == nil && fixture.route.title == "Board")
        #expect(fixture.opened.requests.isEmpty)
        #expect(await eventually {
            send(from: own, isMainFrame: true)
            return fixture.state == "page"
        })
        #expect(fixture.route.title == "Forged" && !fixture.opened.requests.isEmpty)
    }

    // MARK: Comments on selected text

    /// A page with text of its own and a frame of another origin, which does what it is told; both forge `getSelection`.
    private static let framed: String = {
        let forged = "window.getSelection = document.getSelection = () => ({ toString: () => 'forged', removeAllRanges() {} });"
        let select = "const real = getSelection(), select = (id) => real.selectAllChildren(document.getElementById(id));"
        return bridged + """
        <p id=own>Own words</p><script>\(select)\(forged)</script>
        <iframe sandbox="allow-scripts" srcdoc="<p id=words>Frame words</p><p id=edited contenteditable>Edited words</p><textarea id=field>Field words</textarea>
        <script>\(select)\(forged) onmessage = ({ data }) => { eval(data); };</script>"></iframe>
        """
    }()

    @Test func aCommentTakesTheTextSelectedInAnyFrameButNotInATextFieldToTheChatBesideThePage() async throws {
        let server = try PageServer(pages: ["/open": Self.framed])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        var requests: [ReviewCommentSelectionRequest] = []
        let router = ReviewCommentSelectionRouter(dispatch: { requests.append($0) })
        ReviewCommentSelectionActiveRouter.register(router, sessionId: "s-1")
        defer { ReviewCommentSelectionActiveRouter.unregister(router, sessionId: "s-1") }
        func offered() -> [UIAction] { (fixture.page?.webView as? ReviewCommentWKWebView)?.commentActions ?? [] }
        func inFrame(_ script: String) async throws { _ = try await fixture.run("frames[0].postMessage(\"\(script)\", '*'); 0") }

        _ = try await fixture.run("select('own')")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(500)) { offered().isEmpty }, "no chat is beside it")
        let chat = ChatRouteViewController(target: .init(serverId: Self.serverId, sessionId: "s-1", workspaceId: "p-1"), root: fixture.root)
        fixture.route.navigationController?.setViewControllers([chat, fixture.route], animated: false)
        #expect(await eventually { offered().map(\.title) == ["Comment"] })

        try await inFrame("select('words')")
        for expected in ["Frame words", "Own words"] {
            #expect(await eventually {
                offered().first?.performWithSender(nil, target: nil)
                return requests.last?.selectedText == expected
            })
            #expect(requests.last?.source.sourceLabel == "Board" && requests.last?.source.sessionId == "s-1")
            _ = try await fixture.run("real.removeAllRanges(); select('own')")
        }
        for field in ["select('edited')", "document.getElementById('field').focus(); document.getElementById('field').select()"] {
            try await inFrame("select('words')")
            #expect(await eventually { !offered().isEmpty })
            try await inFrame(field)
            #expect(await eventually { offered().isEmpty }, "\(field)")
        }

        try await inFrame("select('words')")
        #expect(await eventually { !offered().isEmpty })
        ScopedLockService.shared.lock(.session(serverId: Self.serverId, sessionId: "s-1"))
        #expect(offered().isEmpty, "the chat is locked")
        ScopedLockService.shared.forgetServer(Self.serverId)
        #expect(!offered().isEmpty)
        fixture.route.navigationController?.pushViewController(UIViewController(), animated: false)
        #expect(await eventually { offered().isEmpty }, "nobody sees the page")
    }

    /// Also Pi Roam's page can't: what tells of a selection is in a world no page's script is in.
    @Test func aPageCanNeitherSeeNorForgeWhatTellsOfASelection() async throws {
        let server = try PageServer(pages: ["/open": Self.framed])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        #expect(try await fixture.run("typeof webkit.messageHandlers.oppiFrameSelection") as? String == "undefined")
    }

    // MARK: What page and app say to each other

    @Test func thePageGetsTheAppsLookFirstAndAtEachChangeAndItsMenuAndButtonAreTheApps() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        let (mode, theme) = (fixture.root.themeStore.mode, fixture.root.themeStore.manualThemeID)
        defer { (fixture.root.themeStore.manualThemeID, fixture.root.themeStore.mode) = (theme, mode) }
        fixture.root.themeStore.selectedThemeID = .light
        #expect(await eventually { fixture.state == "page" })
        func looks() async throws -> [[String: Any]] {
            let text = try await fixture.run("JSON.stringify(heard.filter(({ kind }) => kind === 'oppi.dress').map(({ values }) => values))") as? String
            return try JSONSerialization.jsonObject(with: Data((text ?? "").utf8)) as? [[String: Any]] ?? []
        }
        let first = try #require(try await looks().last)
        #expect(first["scheme"] as? String == "light")
        #expect(first["background"] as? String == WebPageDress.hex(ThemeID.light.palette.ui.bg))
        #expect((first["textSize"] as? Double ?? 0) >= 10)
        let before = try await looks().count
        fixture.root.themeStore.selectedThemeID = .night
        var now: [[String: Any]] = []
        for _ in 0..<100 where now.count <= before {
            try await Task.sleep(for: .milliseconds(50))
            now = try await looks()
        }
        #expect(now.count == before + 1, "sent once")
        #expect(now.last?["scheme"] as? String == "dark")
        #expect(now.last?["background"] as? String == WebPageDress.hex(ThemeID.night.palette.ui.bg))

        let menu = try #require(fixture.route.navigationItem.rightBarButtonItem?.menu)
        let commands = try #require((menu.children.first as? UIMenu)?.children as? [UIAction])
        #expect(commands.map(\.title) == ["Pen"])
        #expect((menu.children.last as? UIAction)?.accessibilityIdentifier == "webPage.reload")
        commands.first?.performWithSender(nil, target: nil)
        let button = try #require(fixture.main)
        #expect(button.configuration?.title == "Share Board")
        button.sendActions(for: .primaryActionTriggered)
        var pressed = ""
        for _ in 0..<100 where !pressed.contains("oppi.main") {
            try await Task.sleep(for: .milliseconds(50))
            pressed = try await fixture.run("JSON.stringify(heard.filter(({ kind }) => kind === 'oppi.run' || kind === 'oppi.main').map(({ kind, id, thing }) => [kind, id ?? thing]))") as? String ?? ""
        }
        #expect(pressed == #"[["oppi.run","pen@board"],["oppi.main","board"]]"#)
        // The app's parts before the page.
        #expect(fixture.page?.view.accessibilityElements?.first as? UIView === fixture.page?.foot)

        _ = try await fixture.run("tell('Board', 'board'); 0")
        #expect(await eventually { fixture.page?.foot?.isHidden == true && fixture.route.navigationItem.rightBarButtonItem?.menu?.children.count == 1 })
    }

    @Test func thePagesPenIsToldToItOnlyWhileItIsInFront() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        let page = try #require(fixture.page), pencil = try #require(page.pencil)
        #expect(page.view.interactions.contains { ($0 as? UIPencilInteraction)?.delegate === pencil })
        func heard() async throws -> String {
            try await fixture.run("heard.filter(({ kind }) => kind === 'oppi.pencil').map(({ gesture }) => gesture).join()") as? String ?? ""
        }
        func tell(_ gestures: WebPagePencil.Gesture...) async throws {
            gestures.forEach(pencil.tell)
            try await Task.sleep(for: .milliseconds(200))
        }
        try await tell(.doubleTap, .squeeze, .twoFingerTap)
        #expect(try await heard() == "doubleTap,squeeze,twoFingerTap")

        // The app's own canvas over it has the pen, then another screen, then a pane in front.
        let route = fixture.route, stack = try #require(route.navigationController)
        stack.present(UIViewController(), animated: false)
        try await tell(.doubleTap)
        stack.dismiss(animated: false)
        #expect(await eventually { stack.presentedViewController == nil })
        stack.pushViewController(UIViewController(), animated: false)
        #expect(await eventually { page.view.window == nil })
        try await tell(.squeeze)
        stack.popViewController(animated: false)
        #expect(await eventually { page.view.window != nil })
        stack.view.isHidden = true
        try await tell(.twoFingerTap)
        stack.view.isHidden = false
        #expect(try await heard() == "doubleTap,squeeze,twoFingerTap")
        try await tell(.squeeze)
        #expect(try await heard() == "doubleTap,squeeze,twoFingerTap,squeeze")
    }

    /// iOS says on an iPad whether only the pen draws; an iPhone has no such thing, and the page is told none.
    @Test func whetherOnlyThePenDrawsIsSaidOnAniPadAlone() {
        func values(_ idiom: UIUserInterfaceIdiom, asSet: Bool) -> [String: Any]? {
            let only = WebPagePencil.isPencilOnly(on: UITraitCollection(userInterfaceIdiom: idiom), asSet: asSet)
            return WebPageDress(theme: .light, traits: .current, pencilOnly: only).message["values"] as? [String: Any]
        }
        #expect(values(.pad, asSet: true)?["pencilOnly"] as? Bool == true)
        #expect(values(.pad, asSet: false)?["pencilOnly"] as? Bool == false)
        #expect(values(.phone, asSet: true)?.keys.contains("pencilOnly") == false)
    }

    @Test func theLineOfAChatSaysOnlyWhatIsNewsThere() {
        func says(_ status: SessionStatusKind, works: Bool = false, hasWorked: Bool = false, isListed: Bool = false) -> ThingChatLine.Says? {
            .init(status, works: works, hasWorked: hasWorked, isListed: isListed)
        }
        // A row from before: unread, though he was just there; and the agent works, though the row doesn't know it yet.
        #expect(says(.done) == nil && says(.error) == nil && says(.idle) == nil)
        #expect(says(.done, works: true, hasWorked: true) == .working && says(.idle, works: true, hasWorked: true) == .working)
        #expect(says(.idle, hasWorked: true) == .answered && says(.done, hasWorked: true) == .answered)
        #expect(says(.error, hasWorked: true) == .failed)
        #expect(says(.question, works: true, hasWorked: true) == .needsYou)
        // After a relaunch the row is all there is.
        #expect(says(.done, isListed: true) == .answered && says(.error, isListed: true) == .failed && says(.idle, isListed: true) == nil)
        #expect(says(.stopped, hasWorked: true) == nil)
    }

    @Test func aPageOverItsChatSaysHowTheChatIsAndATapGoesBackToIt() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        let connection = try #require(fixture.root.windowConnection), stack = try #require(fixture.route.navigationController)
        func session(_ status: SessionStatus, name: String = "Garden") {
            var session = makeTestSession(id: "s-1", workspaceId: "p-1", name: name, status: status)
            session.standing = .init(mark: nil)
            connection.sessionStore.upsert(session)
        }
        session(.ready)
        var says: [String?] { [fixture.route.chatLine?.accessibilityLabel, fixture.route.chatLine?.accessibilityValue] }
        #expect(await eventually { fixture.state == "page" })
        #expect(fixture.route.chatLine == nil, "it was opened from no chat")

        let chat = ChatRouteViewController(target: .init(serverId: Self.serverId, sessionId: "s-1", workspaceId: "p-1"), root: fixture.root)
        stack.setViewControllers([chat, fixture.route], animated: false)
        fixture.route.setNeedsUpdateProperties()
        #expect(await eventually { says == ["Garden", nil] })
        let page = try #require(fixture.page)
        #expect(await eventually { page.webView?.frame.minY == fixture.route.chatLine?.frame.maxY }, "the page starts under the line")
        #expect(fixture.route.chatLine?.frame.height == 44)
        session(.busy)
        #expect(await eventually { says == ["Garden", "Working"] })
        // As high as its text, and the name keeps its room beside the state.
        session(.busy, name: "Garden beds")
        fixture.route.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        #expect(await eventually { fixture.route.chatLine?.frame.height ?? 0 > 60 })
        #expect(await eventually { page.webView?.frame.minY == fixture.route.chatLine?.frame.maxY })
        let line = try #require(fixture.route.chatLine), words = line.subviews.flatMap(\.subviews).flatMap(\.subviews).compactMap { $0 as? UILabel }
        #expect(words.map(\.text) == ["Garden beds", "Working"])
        #expect(words.allSatisfy { $0.bounds.width >= $0.intrinsicContentSize.width - 1 && $0.bounds.height >= $0.intrinsicContentSize.height - 1 })
        fixture.route.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
        #expect(await eventually { fixture.route.chatLine?.frame.height == 44 })
        session(.ready)
        #expect(await eventually { says == ["Garden", "Answered"] })

        ScopedLockService.shared.lock(.session(serverId: Self.serverId, sessionId: "s-1"))
        #expect(await eventually { fixture.route.chatLine == nil })
        ScopedLockService.shared.forgetServer(Self.serverId)
        #expect(await eventually { fixture.route.chatLine != nil })
        fixture.route.chatLine?.sendActions(for: .touchUpInside)
        #expect(await eventually { stack.topViewController === chat })
    }

    /// Also before the server has said anything of what the page went to.
    @Test func pinIsForWhatThePageShowsNow() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        let connection = try #require(fixture.root.windowConnection)
        connection.serverCapabilities?.pins = .init(version: 0, targets: ["thing"])
        func pin() -> UIBarButtonItem? { fixture.route.navigationItem.pinnedTrailingGroup?.barButtonItems.first }
        #expect(await eventually { fixture.state == "page" && pin()?.accessibilityIdentifier == "serverItem.pin" })
        try fixture.places.set(ServerPlaces.itemEntry, "board", Self.item().replacing(#""show":"#, with: #""pinnable":false,"show":"#))
        #expect(await eventually { pin() == nil }, "the board's own page says so")
        fixture.places.silent = ["\(ServerPlaces.itemEntry)/unheard"]
        _ = try await fixture.run("go('unheard')")
        #expect(await eventually { fixture.route.itemId == "unheard" })
        fixture.route.setNeedsUpdateProperties()
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { pin() != nil }, "the board's answer is not this one's")
        let item = try #require(pin())
        item.primaryAction?.performWithSender(item, target: nil)
        #expect(await eventually { fixture.asked.pinned == ["unheard"] })
    }

    /// With a screen behind it the bar's own Back; at a pane's root, where the bar has none, one of the page's.
    @Test(arguments: [false, true])
    func backGoesThroughThePageFirstAndThenOutAndTheSwipeWithIt(isRoot: Bool) async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        let stack = try #require(fixture.route.navigationController)
        let item = fixture.route.navigationItem
        func own() -> UIBarButtonItem? { item.leadingItemGroups.flatMap(\.barButtonItems).first { $0.accessibilityIdentifier == "webPage.back" } }
        func back() -> UIAction? { isRoot ? own()?.primaryAction : item.backAction }
        if !isRoot { stack.setViewControllers([UIViewController(), fixture.route], animated: false) }
        #expect(own() == nil && item.backAction == nil && stack.interactivePopGestureRecognizer?.isEnabled == true)

        _ = try await fixture.run("go('deep')")
        #expect(await eventually { back() != nil && fixture.route.title == "Deep" })
        #expect(stack.interactivePopGestureRecognizer?.isEnabled == false, "the edge is the page's while it has a place to go back to")
        // The page's scrolling waits for the swipe; the stack's own pop doesn't.
        // A test can't swipe: that the page then hears a cancel is seen in the app alone.
        let swipe = try #require(fixture.page?.webView?.gestureRecognizers?.compactMap { $0 as? UIScreenEdgePanGestureRecognizer }.first)
        let scroll = try #require(fixture.page?.webView?.scrollView.panGestureRecognizer)
        let pop = try #require(stack.interactivePopGestureRecognizer)
        #expect(swipe.isEnabled)
        #expect(swipe.delegate?.gestureRecognizer?(swipe, shouldBeRequiredToFailBy: scroll) == true)
        #expect(swipe.delegate?.gestureRecognizer?(swipe, shouldBeRequiredToFailBy: pop) == false)
        // What is open here is the thing the page shows now.
        #expect(fixture.route.itemId == "deep")
        #expect(await eventually { fixture.places.watched == ["oppi.item/deep"] })

        #expect((own() == nil) == !isRoot && (item.backAction == nil) == isRoot)
        #expect(own()?.accessibilityLabel == (isRoot ? "Back" : nil))
        if !isRoot {
            #expect(back()?.title == "", "the chat's Back names the place, not \"Back to Back\"")
        }
        back()?.performWithSender(nil, target: nil)
        #expect(await eventually { fixture.route.title == "Board" && fixture.route.itemId == "board" })
        #expect(await eventually { back() == nil })
        #expect(stack.interactivePopGestureRecognizer?.isEnabled == true)
        #expect(stack.interactiveContentPopGestureRecognizer?.isEnabled == false)
        #expect(fixture.asked.all.count == 1, "moving loads nothing anew")

        // Left for another screen, the stack has both gestures again.
        _ = try await fixture.run("go('deep')")
        #expect(await eventually { stack.interactivePopGestureRecognizer?.isEnabled == false })
        stack.pushViewController(UIViewController(), animated: false)
        #expect(await eventually {
            stack.interactivePopGestureRecognizer?.isEnabled == true && stack.interactiveContentPopGestureRecognizer?.isEnabled == true
        })
    }

    @Test func anotherPlaceIsAnotherWebViewAndAThingTheAppDrawsItselfStaysThePageUntilItIsOpenedAgain() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        let first = try #require(fixture.page?.webView)
        try fixture.places.set(ServerPlaces.itemEntry, "deep", #"{"title":"Deep","show":"file","name":"Deep.md","rev":"1","bytes":4}"#)
        _ = try await fixture.run("go('deep')")
        #expect(await eventually { fixture.places.watched == ["oppi.item/deep"] })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { fixture.page?.webView === first })
        // It moved to another place, which no lock holds.
        fixture.asked.lives = #"{"session":null,"workspace":"q"}"#
        try fixture.places.set(ServerPlaces.itemEntry, "deep", Self.item("deep", place: "q", title: "Deep"))
        #expect(await eventually { fixture.page?.webView != nil && fixture.page?.webView !== first })
        #expect(fixture.asked.all == [Self.path("board"), Self.path("deep", place: "q")])
        fixture.places.end(ServerPlaces.itemEntry, "deep")
        #expect(await eventually { fixture.page == nil })
    }

    enum Lock: CaseIterable {
        case project, chat

        /// The place the thing moves to, where its server says that is, and the lock that holds it.
        var place: String { self == .project ? "q" : "chat-1" }
        var home: String { self == .project ? #"{"session":null,"workspace":"q"}"# : #"{"session":"chat-1","workspace":"p"}"# }
        @MainActor var scope: ScopedLockScope {
            switch self {
            case .project: .workspace(serverId: WebPageScreenTests.serverId, workspaceId: "q")
            case .chat: .session(serverId: WebPageScreenTests.serverId, sessionId: "chat-1")
            }
        }
    }

    /// Opened from its project's list, it is moved on the computer to where a lock holds it. The app asks where it
    /// lives before it signs for the new address, and says no more of it than that it is locked.
    @Test(arguments: Lock.allCases, [false, true])
    func aThingMovedBehindALockIsSignedForNowhere(_ lock: Lock, whileOpen: Bool) async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        ScopedLockService.shared.lock(lock.scope)
        let fixture = try await show(server) { asked, places in
            guard !whileOpen else { return }
            asked.lives = lock.home
            try places.set(ServerPlaces.itemEntry, "board", Self.item(place: lock.place))
        }
        defer { fixture.end(); server.cancel() }
        if whileOpen {
            #expect(await eventually { fixture.state == "page" && server.streams == 1 })
            fixture.asked.lives = lock.home
            try fixture.places.set(ServerPlaces.itemEntry, "board", Self.item(place: lock.place))
        }
        #expect(await eventually { fixture.route.content is ScopedLockCoverViewController && server.streams == 0 })
        #expect((fixture.route.content as? ScopedLockCoverViewController)?.coverTitle == "Item")
        #expect(fixture.asked.all == (whileOpen ? [Self.path("board")] : []))

        ScopedLockService.shared.noteCreated(PaneEntries.lockTarget(PaneStackEntry(serverId: Self.serverId, route: .thing("board"))))
        #expect(await eventually { fixture.state == "page" })
        #expect(fixture.asked.all.last == Self.path("board", place: lock.place))
    }

    /// The address is from before the thing moved on. Whether its own place is locked nobody has said.
    @Test func anAddressThatIsNotWhereTheThingLivesIsNotSignedForWhileAnythingIsLocked() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        ScopedLockService.shared.lock(.workspace(serverId: Self.serverId, workspaceId: "elsewhere"))
        let fixture = try await show(server) { asked, _ in asked.lives = #"{"session":null,"workspace":"r"}"# }
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "failed" })
        #expect(fixture.asked.all.isEmpty)
    }

    /// The chat it lives in has moved on the computer, and this device's row of the chat doesn't say so yet.
    @Test func theProjectTheServerNamesCountsOverTheOneTheChatsRowStillHas() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let locks = ScopedLockService.shared, lookup = locks.sessionLookup
        defer { locks.sessionLookup = lookup }
        locks.sessionLookup = { _, id in id == "chat-1" ? makeTestSession(id: id, workspaceId: "p") : nil }
        locks.lock(.workspace(serverId: Self.serverId, workspaceId: "q"))
        let fixture = try await show(server) { asked, places in
            asked.lives = #"{"session":"chat-1","workspace":"q"}"#
            try places.set(ServerPlaces.itemEntry, "board", Self.item(place: "chat-1"))
        }
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "failed" })
        #expect(fixture.asked.all.isEmpty)
    }

    /// Any locked project may hold a place this device doesn't list; a locked chat holds none.
    @Test(arguments: ["chat", "elsewhere", "hidden"])
    func aThingInAPlaceNotListedOpensWhileNoProjectIsLocked(locked: String) async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        ScopedLockService.shared.lock(locked == "chat"
            ? .session(serverId: Self.serverId, sessionId: locked) : .workspace(serverId: Self.serverId, workspaceId: locked))
        let fixture = try await show(server) { asked, places in
            asked.lives = #"{"session":null,"workspace":null}"#
            try places.set(ServerPlaces.itemEntry, "board", Self.item(place: "hidden"))
        }
        defer { fixture.end(); server.cancel() }
        guard locked != "chat" else {
            #expect(await eventually { fixture.state == "page" })
            return
        }
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(800)) { fixture.state != "page" && fixture.asked.all.isEmpty })
    }

    @Test func aPageNobodySeesOnlyClosesAndOpensAsItComesBack() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        let page = try #require(fixture.page)
        let stack = try #require(fixture.route.navigationController)
        stack.pushViewController(UIViewController(), animated: false)
        #expect(await eventually { page.view.window == nil })
        page.webViewWebContentProcessDidTerminate(try #require(page.webView))
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) { page.webView == nil && fixture.asked.all.count == 1 })
        stack.popViewController(animated: false)
        #expect(await eventually { fixture.state == "page" && fixture.asked.all.count == 2 })
    }

    @Test func aLinkOfThePagesGoesToTheOpenerOnlyForItsServersChatsProjectsAndThings() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        let own = "server=\(Self.serverId)"
        for refused in [
            "oppi://connect?v=3&invite=x", "oppi://workspace?path=/tmp&name=x&\(own)", "oppi://terminal/rex?session=1", "oppi://browser?url=https://outside.example&\(own)",
            "oppi://file?host=1&path=/etc/hosts&\(own)", "oppi://sessions?\(own)", "oppi://pins", "https://outside.example/", "oppi://thing/other",
            "oppi://thing/other?server=sha256:another", "oppi://session/s-1",
            // The thing it shows, once that was moved: the screen follows it, and a second one would open beside.
            "oppi://thing/board?\(own)",
        ] {
            _ = try await fixture.run("host.postMessage({ kind: 'oppi.open', link: '\(refused)' }); 0")
        }
        _ = try await fixture.run("host.postMessage({ kind: 'oppi.open', link: 'oppi://session/s-1?\(own)' }); alert('x'); 0")
        #expect(await eventually { !fixture.opened.requests.isEmpty })
        #expect(fixture.opened.requests == [.session(SessionOpen(serverId: Self.serverId, sessionId: "s-1", origin: .link))])
        #expect(fixture.alert == nil)
    }

    @Test func aLockedPlaceAsksForNothingAndOneThatLocksEndsThePage() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server, locked: true)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.route.content is ScopedLockCoverViewController })
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) {
            fixture.asked.all.isEmpty && fixture.places.watched.isEmpty && server.served.isEmpty
        })
        // What a device authentication records.
        ScopedLockService.shared.noteCreated(.workspace(serverId: Self.serverId, workspaceId: "p"))
        #expect(await eventually { fixture.state == "page" && server.streams == 1 })
        _ = try await fixture.run("go('deep')")
        #expect(await eventually { fixture.route.itemId == "deep" })

        ScopedLockService.shared.forgetServer(Self.serverId)
        ScopedLockService.shared.lock(.workspace(serverId: Self.serverId, workspaceId: "p"))
        #expect(await eventually { fixture.route.content is ScopedLockCoverViewController && server.streams == 0 })
        ScopedLockService.shared.noteCreated(.workspace(serverId: Self.serverId, workspaceId: "p"))
        #expect(await eventually { fixture.page != nil && fixture.asked.all.last == Self.path("deep") })
    }

}

/// Serves `pages` by path (404 for any other) and holds `/stream` open.
private final class PageServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var open: Set<ObjectIdentifier> = []
    private var paths: Set<String> = []

    /// The paths asked for so far.
    var served: Set<String> { lock.withLock { paths } }

    /// How many `/stream` requests are open.
    var streams: Int { lock.withLock { open.count } }

    init(pages: [String: String]) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
                let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? ""
                guard let self else { return }
                _ = lock.withLock { paths.insert(path) }
                if path == "/stream" { return hold(connection) }
                let body = pages[path].map { "<!doctype html>\($0)" }
                let head = "HTTP/1.1 \(body == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: text/html\r\n"
                    + "Content-Length: \(body?.utf8.count ?? 0)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data((head + (body ?? "")).utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    private func hold(_ connection: NWConnection) {
        _ = lock.withLock { open.insert(ObjectIdentifier(connection)) }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
            _ = self?.lock.withLock { self?.open.remove(ObjectIdentifier(connection)) }
            connection.cancel()
        }
    }

    /// The bound port once listening; the same one when asked again.
    func ready() async -> UInt16? {
        if let port = listener.port?.rawValue, port != 0 { return port }
        listener.start(queue: .global())
        for _ in 0..<200 {
            if let port = listener.port?.rawValue, port != 0 { return port }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    func cancel() { listener.cancel() }
}
