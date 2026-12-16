import UIKit
import WebKit

// MARK: - HTMLContentTracker

/// Decides when a WKWebView should call `loadHTMLString`.
///
/// Solves two problems:
/// 1. **Deferred first load.** WKWebView renders blank when `loadHTMLString`
///    is called before the view has a window with a non-zero frame. Content
///    is queued until `markReady()` signals the view can render.
/// 2. **Redundant reload suppression.** Same content is not reloaded
///    unless the web content process was terminated.
///
/// Usage from the view:
/// - `setContent(_:)` whenever new HTML arrives (init, updateUIView).
/// - `markReady()` from `didMoveToWindow` + `layoutSubviews` when
///   `window != nil && bounds.width > 0`.
/// - `markNotReady()` when the window goes away.
/// - `markProcessTerminated()` from the WKNavigationDelegate.
///
/// Both `setContent` and `markReady` return the HTML to load (or nil).
/// Whichever fires last with all conditions met triggers the load.
final class HTMLContentTracker {
    private var currentHTML: String?
    private var loadedHash: Int?
    private var forceReload = false
    private(set) var isReady = false

    /// Set desired content. Returns HTML to load now, or nil if deferred/unchanged.
    @discardableResult
    func setContent(_ html: String) -> String? {
        currentHTML = html
        return evaluateLoad()
    }

    /// Mark the view as render-ready (window + non-zero frame).
    /// Returns pending content to load, or nil.
    @discardableResult
    func markReady() -> String? {
        isReady = true
        return evaluateLoad()
    }

    /// Mark the view as not ready (removed from window).
    func markNotReady() {
        isReady = false
    }

    /// Forget the loaded HTML while preserving render readiness.
    ///
    /// Use when the owning view changes identity and will wait for a fresh
    /// navigation completion before revealing the web view, even if the next
    /// HTML bytes match the prior load.
    func resetLoadedContent() {
        currentHTML = nil
        loadedHash = nil
        forceReload = false
    }

    /// Force the next evaluation to return content, even if hash matches.
    func markProcessTerminated() {
        forceReload = true
    }

    private func evaluateLoad() -> String? {
        guard isReady, let html = currentHTML else { return nil }
        let hash = html.hashValue
        guard forceReload || hash != loadedHash else { return nil }
        loadedHash = hash
        forceReload = false
        return html
    }
}

enum HostFilePreviewWebViewLoadMode: Equatable {
    case htmlString
    case none
}

/// Host HTML/SVG must stay on fetch -> `loadHTMLString` + CSP.
/// Direct WKWebView URL loads of current-file routes are forbidden.
enum HostFilePreviewPolicy {
    static func usesStringFetchViewer(for path: String) -> Bool {
        webViewLoadMode(for: path) == .htmlString
    }

    static func webViewLoadMode(for path: String) -> HostFilePreviewWebViewLoadMode {
        FileKindTable.rendersAsWebString(path: path) ? .htmlString : .none
    }
}

// MARK: - HTMLRenderView

/// Single canonical UIView for rendering HTML strings via WKWebView.
///
/// Used directly by UIKit callers. The web view is a `SandboxWebHost`
/// `.document` one, whose decisions this view applies; link routing and
/// process termination recovery live here.
///
/// Defers `loadHTMLString` until the view has a window AND a non-zero frame.
/// Checks both `didMoveToWindow` and `layoutSubviews` — whichever fires last
/// with all conditions met triggers the load.
final class HTMLRenderView: UIView, WKNavigationDelegate, ReaderBody {
    private let webView: ReviewCommentWKWebView
    private let contentTracker = HTMLContentTracker()
    private let pickController: HTMLDOMPickController
    /// A change reaches the reader through the picker's `onPickStateChange`:
    /// what can be picked and whether Annotate can snapshot change together.
    private(set) var isRenderReady = false
    var elementPicker: HTMLDOMPickController { pickController }
    var picker: (any ReaderPicking)? { pickController }
    var annotateAvailability: ReaderAnnotateAvailability { isRenderReady ? .ready : .loading }

    init(htmlString: String) {
        let wv = SandboxWebHost.makeWebView(.document, ReviewCommentWKWebView.init(frame:configuration:))
        wv.allowsBackForwardNavigationGestures = false
        wv.scrollView.contentInsetAdjustmentBehavior = .always
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        self.webView = wv
        self.pickController = HTMLDOMPickController(webView: wv)

        super.init(frame: .zero)

        configureWebView(htmlString: htmlString)
    }

    init(
        htmlString: String,
        reviewCommentRouter: ReviewCommentSelectionRouter?,
        sourceContext: ReviewCommentSourceContext?
    ) {
        let wv = SandboxWebHost.makeWebView(.document, ReviewCommentWKWebView.init(frame:configuration:))
        wv.allowsBackForwardNavigationGestures = false
        wv.scrollView.contentInsetAdjustmentBehavior = .always
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.configureReviewCommentRouter(reviewCommentRouter, sourceContext: sourceContext)
        // The reader's page: Find searches it.
        wv.isFindInteractionEnabled = true
        self.webView = wv
        self.pickController = HTMLDOMPickController(webView: wv)

        super.init(frame: .zero)

        configureWebView(htmlString: htmlString)
        pickController.configure(router: reviewCommentRouter, sourceContext: sourceContext)
    }

    private func configureWebView(htmlString: String) {
        webView.navigationDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)

        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // Queue for loading — will fire when view is ready.
        let secured = SandboxWebHost.injectContentSecurityPolicy(into: htmlString)
        pickController.setLoadedSource(secured)
        pickController.attach(to: self)
        contentTracker.setContent(secured)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: - View lifecycle

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            flushIfReady()
        } else {
            contentTracker.markNotReady()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        flushIfReady()
    }

    // MARK: - Content updates

    /// Load new HTML content. Loads immediately if ready, otherwise deferred.
    func load(_ htmlString: String) {
        let secured = SandboxWebHost.injectContentSecurityPolicy(into: htmlString)
        pickController.setLoadedSource(secured)
        if let html = contentTracker.setContent(secured) {
            setRenderReady(false)
            webView.loadHTMLString(html, baseURL: nil)
        }
    }

    func applyReaderPreferences(_ preferences: FullScreenReaderPreferences) {
        webView.pageZoom = preferences.textScale
        pickController.refreshHighlightAfterViewportChange()
    }

    func renderedSnapshot() async throws -> UIImage {
        guard isRenderReady else {
            throw PaperMarkupCanvasSession.SnapshotError.notReady
        }
        return try await withCheckedThrowingContinuation { continuation in
            webView.takeSnapshot(with: nil) { image, error in
                continuation.resume(with: PaperMarkupCanvasSession.renderedSnapshot(image: image, error: error))
            }
        }
    }

    func markRenderReadyForTesting() {
        setRenderReady(true)
    }

    private func setRenderReady(_ ready: Bool) {
        guard isRenderReady != ready else { return }
        isRenderReady = ready
        pickController.renderReadyChanged()
    }

    // MARK: - Private

    private func flushIfReady() {
        guard window != nil, bounds.width > 0, bounds.height > 0 else { return }
        if let html = contentTracker.markReady() {
            setRenderReady(false)
            webView.loadHTMLString(html, baseURL: nil)
        }
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        pickController.noteDocumentChange()
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        setRenderReady(true)
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        switch SandboxWebHost.navigationDecision(
            .document,
            url: navigationAction.request.url,
            navigationType: navigationAction.navigationType
        ) {
        case .allow:
            decisionHandler(.allow)
        case .cancel:
            decisionHandler(.cancel)
        case .openExternally(let url):
            AppRootEnvironment.near(webView)?.opener.follow(.webLink(url))
            decisionHandler(.cancel)
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = SandboxWebHost.newWindowLink(for: navigationAction.request.url) {
            AppRootEnvironment.near(webView)?.opener.follow(.webLink(url))
        }
        return nil
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        pickController.noteDocumentChange()
        setRenderReady(false)
        contentTracker.markProcessTerminated()
        flushIfReady()
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        pickController.noteDocumentChange()
        setRenderReady(false)
        contentTracker.markProcessTerminated()
        flushIfReady()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        pickController.noteDocumentChange()
        setRenderReady(false)
        contentTracker.markProcessTerminated()
        flushIfReady()
    }
}

extension HTMLRenderView {
    var webViewForTesting: ReviewCommentWKWebView { webView }
    var htmlDOMPickControllerForTesting: HTMLDOMPickController { pickController }
    var loadedSourceSHA256ForTesting: String { pickController.loadedSourceSHA256 }
    var navigationGenerationForTesting: UInt64 { pickController.navigationGeneration }
}
