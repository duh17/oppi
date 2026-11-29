import UIKit
import WebKit
@testable import Oppi

/// Waits for a web view's page, not a clock. The first page a test process
/// loads launches WebKit's GPU, content and networking processes, which took
/// up to 15 s on a loaded gate machine, so a fixed deadline fails a correct
/// renderer. `condition` is checked now and after each navigation the web view
/// finishes; a test that calls this sets a `.timeLimit` to bound it.
@MainActor
func waitForWebNavigation(
    of webView: WKWebView,
    until condition: @MainActor () async -> Bool
) async -> Bool {
    let relay = NavigationFinishRelay(forwardingTo: webView.navigationDelegate)
    webView.navigationDelegate = relay
    defer { webView.navigationDelegate = relay.forwardee }
    var finishes = relay.finished.makeAsyncIterator()
    while await !condition() {
        // nil only once the test task is cancelled, as its time limit does.
        guard await finishes.next() != nil else { return false }
    }
    return true
}

/// Waits until a Markdown image's SVG renderer exists, then until WebKit has
/// finished its page and the image view shows it. Creating the renderer is
/// in-process work after the fetch and a layout pass, so it is awaited in
/// main-actor turns; the page itself through `waitForWebNavigation`.
@MainActor
func waitForMarkdownSVGShown(
    _ imageView: NativeMarkdownImageView,
    layingOut root: UIView
) async -> Bool {
    let created = await waitForMainActorCondition(timeout: .seconds(10)) {
        root.layoutIfNeeded()
        return imageView.debugWebRendererForTesting != nil
    }
    guard created, let renderer = imageView.debugWebRendererForTesting else { return false }
    return await waitForWebNavigation(of: renderer) { !renderer.isHidden }
}

/// Stands in as a WKWebView's navigation delegate: passes each callback to the
/// delegate it replaced, then reports a finished navigation.
@MainActor
private final class NavigationFinishRelay: NSObject, WKNavigationDelegate {
    let finished: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    weak var forwardee: (any WKNavigationDelegate)?

    init(forwardingTo forwardee: (any WKNavigationDelegate)?) {
        (finished, continuation) = AsyncStream.makeStream(of: Void.self)
        self.forwardee = forwardee
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if forwardee?.webView?(webView, decidePolicyFor: navigationAction, decisionHandler: decisionHandler) == nil {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        forwardee?.webView?(webView, didFinish: navigation)
        continuation.yield()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        forwardee?.webView?(webView, didFailProvisionalNavigation: navigation, withError: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        forwardee?.webView?(webView, didFail: navigation, withError: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        forwardee?.webViewWebContentProcessDidTerminate?(webView)
    }
}
