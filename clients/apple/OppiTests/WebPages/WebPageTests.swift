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
        #expect(read(["kind": "route", "key": "/w/a?x=1", "title": "A", "entry": "push"]) == .route("/w/a?x=1"))
        // Another version, an unknown kind or field, and values that do not fit.
        #expect(read(["kind": "hello", "appearance": "dark", "version": 2]) == nil)
        #expect(read(["kind": "bye", "version": true]) == nil)
        #expect(read(["kind": "drag", "files": [Any]()]) == nil)
        #expect(read(["kind": "bye", "extra": 1]) == nil)
        #expect(read(["kind": "hello", "appearance": "blue"]) == nil)
        for number in [0, 1.5, true, "1"] as [Any] { #expect(read(["kind": "ready", "sequence": number]) == nil) }
        #expect(WebPageBridge.read("ready") == nil)
    }

    @Test func aRouteNeverLeavesTheOrigin() {
        #expect(WebPageBridge.isRouteKey("/"))
        #expect(WebPageBridge.isRouteKey("/w/%C3%A9?modal=a/../b"))
        for key in ["", "w", "//evil.example", "/a#b", "/a\\b", "/a/../b", "/a/%2e%2E", "/a/%5c", "/%zz", "/a\nb", "/" + String(repeating: "a", count: 2048)] {
            #expect(!WebPageBridge.isRouteKey(key), "\(key.prefix(20))")
        }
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
    private static let item = #"{"title":"Board","show":"web","path":"/board"}"#
    private static let serverId = "sha256:web-page"

    /// A page that speaks the bridge, says it is at `/board/deep`, and holds a stream open.
    private static let bridged = """
    <script>
    const host = webkit.messageHandlers.piHost;
    addEventListener('pi-host', ({ detail }) => {
      if (detail.kind !== 'hello') return;
      host.postMessage({ kind: 'route', version: 1, key: '/board/deep', title: 'Deep', entry: 'replace' });
      host.postMessage({ kind: 'ready', version: 1, sequence: detail.sequence });
    });
    host.postMessage({ kind: 'hello', version: 1, appearance: 'system' });
    fetch('/stream');
    </script>
    """
    private static let signedOut = """
    <script>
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
        @MainActor var state: String? { page.flatMap { WebPageScreenTests.view("webPage.state", in: $0.view) }?.accessibilityValue }

        @MainActor var alert: UIAlertController? { window.rootViewController?.presentedViewController as? UIAlertController }

        @MainActor func end() {
            page?.close()
            hideTestWindow(window)
            scope.end()
        }
    }

    private final class AskedPaths: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        var all: [String] { lock.withLock { paths } }
        func add(_ path: String) { lock.withLock { paths.append(path) } }
    }

    private static func view(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        return view.subviews.lazy.compactMap { Self.view(identifier, in: $0) }.first
    }

    /// The route's screen over `server`, whose links lead to `/open#code`.
    private func show(_ server: PageServer, link: String = "/open#code", refusing refused: String? = nil) async throws -> Fixture {
        let port = Int(try #require(await server.ready()))
        let asked = AskedPaths()
        let scope = TestURLProtocol.routeScope { request in
            guard request.url?.path == "/web-pages/open" else { return try mockJSONResponse(json: "{}", for: request) }
            let body = try JSONSerialization.jsonObject(with: request.httpBodyStream.map(Self.read) ?? request.httpBody ?? Data())
            let path = (body as? [String: String])?["path"] ?? ""
            asked.add(path)
            if path == refused { return try mockJSONResponse(status: 400, json: #"{"error":"Bad path"}"#, for: request) }
            return try mockJSONResponse(json: #"{"url":"\#(link)"}"#, for: request)
        }
        let root = try await makeTestAppRoot(readyServers: [TestReadyServer(
            id: Self.serverId, client: makeTestURLProtocolClient(port: port, scheme: "http")
        )])
        let connection = try #require(root.windowConnection)
        connection.setSplitStreamCapabilitiesForTesting()
        let places = ScriptedPlaces(on: connection)
        try places.set(ServerPlaces.itemEntry, "board", Self.item)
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

    private nonisolated static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
        return data
    }

    @Test func aPageShowsOnItsReadyAndReloadComesBackToItsRouteInANewStore() async throws {
        let server = try PageServer(pages: ["/open": Self.bridged])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        #expect(fixture.route.navigationItem.title == "Board")
        #expect(fixture.asked.all == ["/board"])
        let store = try #require(fixture.page?.webView?.configuration.websiteDataStore)
        #expect(!store.isPersistent)

        fixture.page?.open()
        #expect(fixture.state == "loading")
        #expect(await eventually { fixture.state == "page" })
        #expect(fixture.asked.all == ["/board", "/board/deep"])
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
        let fixture = try await show(server, refusing: "/board/deep")
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "page" })
        fixture.page?.open()
        #expect(await eventually { fixture.state == "failed" })
        fixture.page?.open()
        #expect(await eventually { fixture.state == "page" })
        #expect(fixture.asked.all == ["/board", "/board/deep", "/board"])
    }

    @Test func aSignedOutPageAsksForOneNewLinkThenSaysSo() async throws {
        let server = try PageServer(pages: ["/open": Self.signedOut])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        #expect(await eventually { fixture.state == "failed" })
        #expect(fixture.asked.all == ["/board", "/board"])
        #expect(fixture.page?.webView == nil)
    }

    @Test func aPageWithoutTheBridgeShowsOnceTheLimitPasses() async throws {
        let server = try PageServer(pages: ["/open": "<p>Plain</p>"])
        let fixture = try await show(server)
        defer { fixture.end(); server.cancel() }
        let connection = try #require(fixture.root.windowConnection)
        let plain = WebPageViewController(title: "Board", path: "/board", connection: connection, root: fixture.root, coverLimit: .seconds(6))
        // Longer than WebKit takes to start on a busy machine: a page that has not come by then has failed.
        fixture.window.rootViewController = plain
        let state = { Self.view("webPage.state", in: plain.view)?.accessibilityValue }
        #expect(state() == "loading")
        #expect(await eventually { state() == "page" }, "it says \(state() ?? "nothing")")
        plain.close()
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
        page.receive(ready, from: own, isMainFrame: false)
        page.receive(ready, from: WebOrigin(scheme: "http", host: "127.0.0.1", port: 1), isMainFrame: true)
        page.receive(ready, from: nil, isMainFrame: true)
        #expect(fixture.state == "loading")
        #expect(await eventually {
            page.receive(ready, from: own, isMainFrame: true)
            return fixture.state == "page"
        })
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
