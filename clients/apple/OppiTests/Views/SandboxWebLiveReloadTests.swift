import Foundation
import Testing
import UIKit
import WebKit

@testable import Oppi

// MARK: - Simulator integration tests (real WKWebView)

@MainActor
@Suite("Sandbox web live reload integration")
struct SandboxWebLiveReloadIntegrationTests {
    @Test("hosted reload keeps document scroll position")
    func hostedReloadPreservesScrollPosition() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("oppi-live-scroll-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let indexURL = dir.appendingPathComponent("index.html")
        func makeDoc(_ version: String) -> String {
            """
            <!doctype html>
            <html>
            <head>
              <meta charset="utf-8">
              <meta name="viewport" content="width=device-width, initial-scale=1">
            </head>
            <body style="margin:0">
              <div id="ver" style="height:2400px; padding-top:20px;">\(version)</div>
            </body>
            </html>
            """
        }
        let v1 = makeDoc("doc-v1")
        try Data(v1.utf8).write(to: indexURL)

        let context = try #require(SandboxWebPageContext(
            pageSource: FixtureFolderPageSource(rootURL: dir),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(
            htmlString: v1,
            reviewCommentRouter: nil,
            sourceContext: nil,
            pageContext: context
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        renderView.frame = window.bounds
        window.addSubview(renderView)
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            renderView.removeFromSuperview()
            window.isHidden = true
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            renderView.isRenderReady && renderView.webViewForTesting.scrollView.contentSize.height >= 2000
        })

        let scrollView = renderView.webViewForTesting.scrollView
        let targetY: CGFloat = 320
        scrollView.setContentOffset(CGPoint(x: 0, y: targetY - scrollView.adjustedContentInset.top), animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            abs(scrollView.contentOffset.y + scrollView.adjustedContentInset.top - targetY) < 2
        })

        // Reload the page and verify the scroll offset survives.
        renderView.load(makeDoc("doc-v2"), force: true)
        #expect(await waitForJSString(
            renderView.webViewForTesting,
            "document.getElementById('ver')?.textContent || ''",
            equals: "doc-v2",
            timeout: .seconds(10)
        ))
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            let scrolledY = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
            return renderView.isRenderReady && abs(scrolledY - targetY) < 40
        })
    }

    @Test("pushState to a non-file path still reloads entryURL on content swap and crash recovery")
    func pushStatePageReloadsEntryURLWithout404() async throws {
        let v1 = """
        <!doctype html><html><body>
          <h1 id="title">spa-v1</h1>
        </body></html>
        """
        let v2 = """
        <!doctype html><html><body>
          <h1 id="title">spa-v2</h1>
        </body></html>
        """
        let context = try #require(SandboxWebPageContext(
            pageSource: MemoryPageSourceForLiveTests(files: ["index.html": (Data(v1.utf8), "text/html")]),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(
            htmlString: v1,
            reviewCommentRouter: nil,
            sourceContext: nil,
            pageContext: context
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        renderView.frame = window.bounds
        window.addSubview(renderView)
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            renderView.removeFromSuperview()
            window.isHidden = true
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { renderView.isRenderReady })
        let entryURL = renderView.hostedEntryURLForTesting

        // A virtual path: the page keeps its state, and its address, which has no origin to change it in.
        _ = try await renderView.webViewForTesting.evaluateJavaScript("history.pushState({ at: 'route' }, '', '/page/nonexistent-spa-route')")
        let pushed = try await renderView.webViewForTesting.evaluateJavaScript("history.state.at + location.pathname") as? String
        #expect(pushed == "route/page/index.html")

        // Content swap must load entryURL cleanly (not 404 on the pushed virtual route).
        renderView.load(v2)
        #expect(await waitForJSString(renderView.webViewForTesting, "document.getElementById('title')?.textContent || ''", equals: "spa-v2", timeout: .seconds(10)))
        #expect(renderView.webViewForTesting.url == entryURL)

        // Push another virtual route and simulate web content process termination.
        _ = try await renderView.webViewForTesting.evaluateJavaScript("history.pushState({}, '', '/page/another-virtual-route')")
        renderView.webViewWebContentProcessDidTerminate(renderView.webViewForTesting)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            renderView.isRenderReady && renderView.webViewForTesting.url == entryURL
        })
        #expect(await waitForJSString(renderView.webViewForTesting, "document.getElementById('title')?.textContent || ''", equals: "spa-v2"))
    }

    @Test("link confirm unable to present resets asking state so a later link still prompts")
    func linkConfirmUnableToPresentResetsAskingState() async throws {
        let html = "<!doctype html><html><body><p>Confirm test</p></body></html>"
        let context = try #require(SandboxWebPageContext(
            pageSource: MemoryPageSourceForLiveTests(files: ["index.html": (Data(html.utf8), "text/html")]),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(
            htmlString: html,
            reviewCommentRouter: nil,
            sourceContext: nil,
            pageContext: context
        )
        let host = UIViewController()
        host.loadViewIfNeeded()
        renderView.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        host.view.addSubview(renderView)

        // Host has no window yet -> AlertAnchor.present fails via onUnableToPresent and must reset .asking to .ready.
        let blockedURL = try #require(URL(string: "https://example.com/while-detached"))
        var policy: WKNavigationActionPolicy?
        renderView.webView(
            renderView.webViewForTesting,
            decidePolicyFor: LiveReloadNavigationAction(url: blockedURL, type: .linkActivated)
        ) { policy = $0 }
        #expect(policy == .cancel)
        #expect(host.presentedViewController == nil)

        // Now attach host to a real window; a subsequent link must present its confirm (not stuck in .asking).
        let (root, _) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        window.rootViewController = host
        window.layoutIfNeeded()
        defer {
            host.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }

        let secondURL = try #require(URL(string: "https://example.com/after-reattach"))
        renderView.webView(
            renderView.webViewForTesting,
            decidePolicyFor: LiveReloadNavigationAction(url: secondURL, type: .linkActivated)
        ) { _ in }

        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController is UIAlertController
        })
        let confirm = try #require(host.presentedViewController as? UIAlertController)
        #expect(confirm.message == "https://example.com/after-reattach")
    }

    @Test("reload while a link confirm is showing: cancelling old confirm lets new page show exactly one confirm")
    func reloadWhileConfirmIsShowingThenCancelOldConfirm() async throws {
        let oldHTML = """
        <!doctype html><html><body>
        <a id="go" href="https://example.com/old">Old</a>
        <script>
          setTimeout(() => { document.getElementById("go").click(); }, 50);
        </script>
        </body></html>
        """
        let newHTML = """
        <!doctype html><html><body>
        <a id="go" href="https://example.com/new">New</a>
        <script>
          window.__newClicks = 0;
          setInterval(() => {
            window.__newClicks += 1;
            document.getElementById("go").click();
          }, 100);
        </script>
        </body></html>
        """
        let context = try #require(SandboxWebPageContext(
            pageSource: MemoryPageSourceForLiveTests(files: ["index.html": (Data(oldHTML.utf8), "text/html")]),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(
            htmlString: oldHTML,
            reviewCommentRouter: nil,
            sourceContext: nil,
            pageContext: context
        )
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        let host = UIViewController()
        window.rootViewController = host
        renderView.frame = host.view.bounds
        host.view.addSubview(renderView)
        window.layoutIfNeeded()
        defer {
            host.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }

        // Old page shows its confirm.
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { host.presentedViewController is UIAlertController })
        let oldConfirm = try #require(host.presentedViewController as? UIAlertController)
        #expect(oldConfirm.message == "https://example.com/old")

        // Reload while oldConfirm is still on screen: the new page keeps clicking,
        // yet must NOT stack a second confirm while oldConfirm is showing.
        renderView.load(newHTML)
        let clickDeadline = ContinuousClock.now + .seconds(10)
        var newClicks = 0
        while ContinuousClock.now < clickDeadline, newClicks < 3 {
            newClicks = (try? await renderView.webViewForTesting.evaluateJavaScript("window.__newClicks || 0") as? Int) ?? 0
            if newClicks < 3 { try? await Task.sleep(for: .milliseconds(15)) }
        }
        #expect(newClicks >= 3)
        #expect(host.presentedViewController === oldConfirm)

        // Cancel the old confirm: must NOT mark the new load as refused.
        try await tap("sandbox-web.open-link-cancel", on: oldConfirm)

        // New page's link still gets a confirm — and only one at a time.
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController is UIAlertController && host.presentedViewController !== oldConfirm
        })
        let newConfirm = try #require(host.presentedViewController as? UIAlertController)
        #expect(newConfirm.message == "https://example.com/new")
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(400)) {
            host.presentedViewController === newConfirm
        })

        // Cancelling the new load's own confirm suppresses further confirms on this load.
        try await tap("sandbox-web.open-link-cancel", on: newConfirm)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(600)) {
            host.presentedViewController == nil
        })
        #expect(recorder.requests.isEmpty)
    }

    @Test("reload while a link confirm is showing: tapping Open on old confirm ignores stale link and unlocks new load")
    func reloadWhileConfirmIsShowingThenOpenOldConfirmIgnoresStaleLink() async throws {
        let oldHTML = """
        <!doctype html><html><body>
        <a id="go" href="https://example.com/stale-old">Old</a>
        <script>setTimeout(() => { document.getElementById("go").click(); }, 50);</script>
        </body></html>
        """
        let newHTML = """
        <!doctype html><html><body>
        <a id="go" href="https://example.com/fresh-new">New</a>
        <script>setInterval(() => { document.getElementById("go").click(); }, 100);</script>
        </body></html>
        """
        let context = try #require(SandboxWebPageContext(
            pageSource: MemoryPageSourceForLiveTests(files: ["index.html": (Data(oldHTML.utf8), "text/html")]),
            entryRelativePath: "index.html"
        ))
        let renderView = HTMLRenderView(
            htmlString: oldHTML,
            reviewCommentRouter: nil,
            sourceContext: nil,
            pageContext: context
        )
        let (root, recorder) = makeRecordingAppRoot()
        let window = makeAppRootWindow(root)
        let host = UIViewController()
        window.rootViewController = host
        renderView.frame = host.view.bounds
        host.view.addSubview(renderView)
        window.layoutIfNeeded()
        defer {
            host.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { host.presentedViewController is UIAlertController })
        let oldConfirm = try #require(host.presentedViewController as? UIAlertController)
        #expect(oldConfirm.message == "https://example.com/stale-old")

        // Reload while old confirm is up, then tap Open on the stale confirm.
        renderView.load(newHTML)
        #expect(await waitForMainActorCondition(timeout: .seconds(10)) { renderView.isRenderReady })
        try await tap("sandbox-web.open-link", on: oldConfirm)

        // Stale Open must not open the old URL, and the new page gets its own confirm.
        #expect(recorder.requests.isEmpty)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            host.presentedViewController is UIAlertController && host.presentedViewController !== oldConfirm
        })
        let newConfirm = try #require(host.presentedViewController as? UIAlertController)
        #expect(newConfirm.message == "https://example.com/fresh-new")
    }

    @Test("paired server workspaceFilesChanged reloads hosted HTML in place with same origin and sessionStorage")
    func pairedServerFileChangeReloadsHostedHTMLInPlace() async throws {
        let serverId = "srv-live-html-\(UUID().uuidString)"
        let workspaceId = "ws-live-html"
        let htmlBox = LockedString("""
        <!doctype html><html><body><h1 id="title">server-v1</h1></body></html>
        """)

        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path == "/files/current" else { return nil }
            let body = Data(htmlBox.value.utf8)
            return try mockBinaryResponse(status: 200, contentType: "text/html; charset=utf-8", body: body, for: request)
        })
        defer { routes.end() }
        let client = makeTestURLProtocolClient(host: "file-viewer-live-html.test")

        let viewer = FileViewerViewController(
            configuration: .init(
                workspaceId: workspaceId,
                serverId: serverId,
                filePath: "demo/index.html",
                fileName: "index.html",
                chromeMode: .pushed
            ),
            services: .init(apiClient: client)
        )
        let navigation = UINavigationController(rootViewController: viewer)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = navigation
        window.isHidden = false
        navigation.loadViewIfNeeded()
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            guard let htmlView = viewer.reader?.installedBodyView as? HTMLRenderView else { return false }
            return htmlView.isRenderReady
        })

        let htmlView = try #require(viewer.reader?.installedBodyView as? HTMLRenderView)
        let initialHost = htmlView.hostedViewHostForTesting
        #expect(await waitForJSString(htmlView.webViewForTesting, "document.getElementById('title')?.textContent || ''", equals: "server-v1"))
        _ = try await htmlView.webViewForTesting.evaluateJavaScript("sessionStorage.setItem('srvState', 'keep-me'); addEventListener('pagehide', () => sessionStorage.setItem('late', 'too'))")

        // Update entry HTML on the server and deliver the existing workspace change notification.
        htmlBox.value = "<!doctype html><html><body><h1 id=\"title\">server-v2</h1></body></html>"
        ServerConnection.postWorkspaceFilesChanged(
            serverId: serverId,
            workspaceId: workspaceId,
            worktreeId: nil
        )

        #expect(await waitForJSString(
            htmlView.webViewForTesting,
            "document.getElementById('title')?.textContent || ''",
            equals: "server-v2",
            timeout: .seconds(10)
        ))
        // Must reuse the exact same HTMLRenderView and oppi-view origin.
        let currentHTMLView = try #require(viewer.reader?.installedBodyView as? HTMLRenderView)
        #expect(currentHTMLView === htmlView)
        #expect(currentHTMLView.hostedViewHostForTesting == initialHost)
        let preserved = try await currentHTMLView.webViewForTesting.evaluateJavaScript("sessionStorage.getItem('srvState')") as? String
        #expect(preserved == "keep-me")
        #expect(try await currentHTMLView.webViewForTesting.evaluateJavaScript("sessionStorage.getItem('late')") as? String == "too")
    }

    @Test("older slow read does not overwrite newer hosted HTML")
    func staleSlowReadDoesNotOverwriteNewerHostedHTML() async throws {
        let serverId = "srv-read-order-\(UUID().uuidString)"
        let workspaceId = "ws-read-order"
        let gate = BlockingReadGate()

        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            guard request.url?.path == "/files/current" else { return nil }
            let host = request.url?.host ?? ""
            if host == "file-viewer-read-order-fast.test" {
                let html = "<!doctype html><html><body><h1 id=\"title\">fresh-v3</h1></body></html>"
                return try mockBinaryResponse(status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8), for: request)
            }
            let html: String
            if gate.consumeSlowReadSlot() {
                // Slow older read on clientSlow's session: waits while clientFast finishes on its own session.
                gate.waitForSlowReadRelease()
                gate.markSlowReadCompleted()
                html = "<!doctype html><html><body><h1 id=\"title\">stale-v2</h1></body></html>"
            } else {
                html = "<!doctype html><html><body><h1 id=\"title\">v1</h1></body></html>"
            }
            return try mockBinaryResponse(status: 200, contentType: "text/html; charset=utf-8", body: Data(html.utf8), for: request)
        })
        defer {
            gate.releaseSlowRead()
            routes.end()
        }
        let clientSlow = makeTestURLProtocolClient(host: "file-viewer-read-order-slow.test")
        let clientFast = makeTestURLProtocolClient(host: "file-viewer-read-order-fast.test")
        var activeClient = clientSlow

        let viewer = FileViewerViewController(
            configuration: .init(
                workspaceId: workspaceId,
                serverId: serverId,
                filePath: "demo/index.html",
                fileName: "index.html",
                chromeMode: .pushed
            ),
            services: .init(
                apiClientProvider: { activeClient }
            )
        )
        let navigation = UINavigationController(rootViewController: viewer)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = navigation
        window.isHidden = false
        navigation.loadViewIfNeeded()
        window.layoutIfNeeded()
        defer { window.isHidden = true }

        #expect(await waitForMainActorCondition(timeout: .seconds(10)) {
            window.layoutIfNeeded()
            guard let htmlView = viewer.reader?.installedBodyView as? HTMLRenderView else { return false }
            return htmlView.isRenderReady
        })
        let htmlView = try #require(viewer.reader?.installedBodyView as? HTMLRenderView)
        #expect(await waitForJSString(htmlView.webViewForTesting, "document.getElementById('title')?.textContent || ''", equals: "v1"))

        // Arm the slow gate, then start a slow server-triggered read on clientSlow.
        gate.armSlowRead()
        ServerConnection.postWorkspaceFilesChanged(
            serverId: serverId,
            workspaceId: workspaceId,
            worktreeId: nil
        )
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { gate.hasStartedSlowRead })

        // Trigger a newer re-show read on clientFast's separate URLSession (-> fresh-v3) while call #2 is still in flight.
        activeClient = clientFast
        viewer.viewIsAppearing(false)
        #expect(await waitForJSString(
            htmlView.webViewForTesting,
            "document.getElementById('title')?.textContent || ''",
            equals: "fresh-v3",
            timeout: .seconds(10)
        ))

        // Release the stale older read (call #2 -> stale-v2); it must not overwrite fresh-v3.
        gate.releaseSlowRead()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { gate.hasCompletedSlowRead })
        let holdDeadline = ContinuousClock.now + .milliseconds(400)
        while ContinuousClock.now < holdDeadline {
            let currentTitle = try? await htmlView.webViewForTesting.evaluateJavaScript("document.getElementById('title')?.textContent || ''") as? String
            #expect(currentTitle == "fresh-v3")
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    // MARK: - Helpers

    private func waitForJSString(
        _ webView: WKWebView,
        _ expression: String,
        equals expected: String,
        timeout: Duration = .seconds(5)
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let value = try? await webView.evaluateJavaScript(expression) as? String,
               value == expected {
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func tap(_ identifier: String, on alert: UIAlertController) async throws {
        let action = try #require(alert.actions.first { $0.accessibilityIdentifier == identifier })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let block = unsafeBitCast(try #require(action.value(forKey: "handler") as AnyObject?), to: Handler.self)
        alert.dismiss(animated: false)
        block(action)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { alert.presentingViewController == nil })
    }
}

@MainActor
private final class LiveReloadNavigationAction: WKNavigationAction {
    private let requestedURL: URL
    private let type: WKNavigationType

    init(url: URL, type: WKNavigationType) {
        requestedURL = url
        self.type = type
        super.init()
    }

    override var request: URLRequest { URLRequest(url: requestedURL) }
    override var navigationType: WKNavigationType { type }
}

private struct MemoryPageSourceForLiveTests: PageSource {
    let files: [String: (Data, String)]

    func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
        let normalized = try SandboxWebPathConfinement.normalizeRelativePath(relativePath)
        guard let entry = files[normalized] else {
            throw PageSourceError.notFound
        }
        return entry
    }
}

private final class LockedString: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: String

    init(_ value: String) {
        self.storage = value
    }

    var value: String {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class BlockingReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var slowStarted = false
    private var slowReleased = false
    private var slowCompleted = false
    private let semaphore = DispatchSemaphore(value: 0)

    func armSlowRead() {
        lock.withLock { armed = true }
    }

    func consumeSlowReadSlot() -> Bool {
        lock.withLock {
            guard armed, !slowStarted else { return false }
            slowStarted = true
            return true
        }
    }

    var hasStartedSlowRead: Bool {
        lock.withLock { slowStarted }
    }

    var hasCompletedSlowRead: Bool {
        lock.withLock { slowCompleted }
    }

    func markSlowReadCompleted() {
        lock.withLock { slowCompleted = true }
    }

    func waitForSlowReadRelease() {
        _ = semaphore.wait(timeout: .now() + 5)
    }

    func releaseSlowRead() {
        let shouldSignal: Bool = lock.withLock {
            guard !slowReleased else { return false }
            slowReleased = true
            return true
        }
        if shouldSignal {
            semaphore.signal()
        }
    }
}
