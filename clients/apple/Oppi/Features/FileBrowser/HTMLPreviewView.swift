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
    /// Pass `force: true` to reload even when `html` matches the last loaded hash.
    @discardableResult
    func setContent(_ html: String, force: Bool = false) -> String? {
        currentHTML = html
        if force {
            forceReload = true
        }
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
final class HTMLRenderView: UIView, WKNavigationDelegate, WKUIDelegate, ReaderBody {
    private struct HostedSession {
        let schemeHandler: SandboxWebSchemeHandler
        let entryRelativePath: String
        let entryURL: URL
        let localFolderURL: URL?
    }

    private let webView: ReviewCommentWKWebView
    private let hostedSession: HostedSession?
    private let contentTracker = HTMLContentTracker()
    private let pickController: HTMLDOMPickController
    private var folderWatcher: SandboxWebFolderWatcher?
    /// Scroll distance from top-left preserved across hosted live reloads.
    private var pendingReloadScrollDistance: CGPoint?
    /// Whether a hosted view's network blocker is in place; it loads nothing before.
    private var networkBlocker = NetworkBlockerState.missing
    /// Where this load of a hosted page stands with its open-link confirm.
    private var linkConfirmState = LinkConfirmState.ready
    /// Monotonic load counter so an old confirm's answer never affects a newer load.
    private var linkConfirmLoadGeneration: UInt64 = 0
    /// Notified when the local page folder changes on disk.
    /// Polling runs only while an owner is attached and the view is in a foreground scene.
    var onHostedFolderChanged: (() -> Void)? {
        didSet {
            folderWatcher?.setEnabled(onHostedFolderChanged != nil)
        }
    }
    /// A change reaches the reader through the picker's `onPickStateChange`:
    /// what can be picked and whether Annotate can snapshot change together.
    private(set) var isRenderReady = false
    var elementPicker: HTMLDOMPickController { pickController }
    var picker: (any ReaderPicking)? { pickController }
    var annotateAvailability: ReaderAnnotateAvailability { isRenderReady ? .ready : .loading }

    init(htmlString: String) {
        let wv = SandboxWebHost.makeWebView(.document, ReviewCommentWKWebView.init(frame:configuration:))
        Self.configureChrome(on: wv)
        self.webView = wv
        self.hostedSession = nil
        self.pickController = HTMLDOMPickController(webView: wv)

        super.init(frame: .zero)

        configureWebView(htmlString: htmlString)
    }

    init(
        htmlString: String,
        reviewCommentRouter: ReviewCommentSelectionRouter?,
        sourceContext: ReviewCommentSourceContext?,
        pageContext: SandboxWebPageContext? = nil
    ) {
        let hosted: HostedSession?
        let wv: ReviewCommentWKWebView
        if let pageContext {
            let handler = SandboxWebSchemeHandler(
                pageSource: pageContext.pageSource,
                entryRelativePath: pageContext.entryRelativePath,
                entryHTMLOverride: htmlString
            )
            if let entryURL = SandboxWebHost.pageURL(
                viewHost: handler.viewHost,
                relativePath: pageContext.entryRelativePath
            ) {
                hosted = HostedSession(
                    schemeHandler: handler,
                    entryRelativePath: pageContext.entryRelativePath,
                    entryURL: entryURL,
                    localFolderURL: (pageContext.pageSource as? LocalFolderPageSource)?.rootURL
                )
                wv = SandboxWebHost.makeHostedDocumentWebView(
                    schemeHandler: handler,
                    ReviewCommentWKWebView.init(frame:configuration:)
                )
            } else {
                hosted = nil
                wv = SandboxWebHost.makeWebView(.document, ReviewCommentWKWebView.init(frame:configuration:))
            }
        } else {
            hosted = nil
            wv = SandboxWebHost.makeWebView(.document, ReviewCommentWKWebView.init(frame:configuration:))
        }

        Self.configureChrome(on: wv)
        wv.configureReviewCommentRouter(reviewCommentRouter, sourceContext: sourceContext)
        // The reader's page: Find searches it.
        wv.isFindInteractionEnabled = true
        self.webView = wv
        self.hostedSession = hosted
        self.pickController = HTMLDOMPickController(webView: wv)

        super.init(frame: .zero)

        configureWebView(htmlString: htmlString)
        pickController.configure(router: reviewCommentRouter, sourceContext: sourceContext)
        if let localFolderURL = hosted?.localFolderURL {
            self.folderWatcher = SandboxWebFolderWatcher(rootURL: localFolderURL, isEnabled: false) { [weak self] in
                self?.onHostedFolderChanged?()
            }
        }
    }

    private static func configureChrome(on webView: ReviewCommentWKWebView) {
        webView.allowsBackForwardNavigationGestures = false
        webView.scrollView.contentInsetAdjustmentBehavior = .always
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
    }

    private func configureWebView(htmlString: String) {
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)

        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // Queue for loading — will fire when view is ready.
        let tracked = trackedSource(for: htmlString)
        pickController.setLoadedSource(tracked)
        pickController.attach(to: self)
        contentTracker.setContent(tracked)
    }

    private func trackedSource(for htmlString: String) -> String {
        if hostedSession != nil {
            return htmlString
        }
        return SandboxWebHost.injectContentSecurityPolicy(into: htmlString)
    }

    private func loadTrackedContent(_ content: String, captureFolderBaseline: Bool = true) {
        if hostedSession != nil, isRenderReady {
            captureScrollDistanceForReload()
        }
        setRenderReady(false)
        beginLinkConfirmLoad()
        guard let hostedSession else {
            webView.loadHTMLString(content, baseURL: nil)
            return
        }
        hostedSession.schemeHandler.updateEntryHTMLOverride(
            relativePath: hostedSession.entryRelativePath,
            html: content
        )
        if captureFolderBaseline {
            folderWatcher?.captureBaselineNow()
        }
        loadHostedRequest(for: hostedSession)
    }

    private func loadHostedRequest(for hostedSession: HostedSession) {
        switch networkBlocker {
        case .installed:
            webView.load(URLRequest(url: hostedSession.entryURL, cachePolicy: .reloadIgnoringLocalCacheData))
        case .installing:
            break
        case .missing:
            networkBlocker = .installing
            Task { [weak self] in
                guard let controller = self?.webView.configuration.userContentController,
                      await SandboxWebHost.installNetworkBlocker(in: controller),
                      let self
                else { return }
                networkBlocker = .installed
                // The entry override holds the latest content by now.
                webView.load(URLRequest(url: hostedSession.entryURL, cachePolicy: .reloadIgnoringLocalCacheData))
            }
        }
    }

    private func beginLinkConfirmLoad() {
        linkConfirmLoadGeneration &+= 1
        if linkConfirmState != .asking {
            linkConfirmState = .ready
        }
    }

    private func captureScrollDistanceForReload() {
        let scrollView = webView.scrollView
        let insets = scrollView.adjustedContentInset
        let distance = CGPoint(
            x: max(0, scrollView.contentOffset.x + insets.left),
            y: max(0, scrollView.contentOffset.y + insets.top)
        )
        pendingReloadScrollDistance = (distance.x > 0.5 || distance.y > 0.5) ? distance : nil
    }

    private func restoreScrollDistanceAfterReloadIfNeeded() {
        guard let distance = pendingReloadScrollDistance else { return }
        pendingReloadScrollDistance = nil
        let loadGeneration = linkConfirmLoadGeneration
        applyClampedScrollDistance(distance)
        // WebKit occasionally finalizes document contentSize after didFinish.
        let reapply: () -> Void = { [weak self] in
            guard let self, self.linkConfirmLoadGeneration == loadGeneration else { return }
            let scrollView = self.webView.scrollView
            guard !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating else { return }
            self.applyClampedScrollDistance(distance)
        }
        DispatchQueue.main.async(execute: reapply)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60), execute: reapply)
    }

    private func applyClampedScrollDistance(_ distance: CGPoint) {
        let scrollView = webView.scrollView
        let insets = scrollView.adjustedContentInset
        let minX = -insets.left
        let minY = -insets.top
        let maxX = max(minX, scrollView.contentSize.width - scrollView.bounds.width + insets.right)
        let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + insets.bottom)
        let clamped = CGPoint(
            x: min(max(distance.x - insets.left, minX), maxX),
            y: min(max(distance.y - insets.top, minY), maxY)
        )
        scrollView.setContentOffset(clamped, animated: false)
    }

    private enum NetworkBlockerState {
        case missing, installing, installed
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: - View lifecycle

    override func didMoveToWindow() {
        super.didMoveToWindow()
        folderWatcher?.updateAttachment(onScreen: window != nil, windowScene: window?.windowScene)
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
    /// Pass `force: true` to reload even when `htmlString` matches the last loaded
    /// HTML (e.g. when a sibling asset in the page folder changed on disk).
    func load(_ htmlString: String, force: Bool = false) {
        let tracked = trackedSource(for: htmlString)
        pickController.setLoadedSource(tracked)
        if let html = contentTracker.setContent(tracked, force: force) {
            loadTrackedContent(html, captureFolderBaseline: !force)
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
            loadTrackedContent(html)
        }
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        pickController.noteDocumentChange()
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        restoreScrollDistanceAfterReloadIfNeeded()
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
            navigationType: navigationAction.navigationType,
            allowedViewHost: hostedSession?.schemeHandler.viewHost
        ) {
        case .allow:
            decisionHandler(.allow)
        case .cancel:
            decisionHandler(.cancel)
        case .openExternally(let url):
            decisionHandler(.cancel)
            openWebLink(url)
        }
    }

    /// A hosted page's link reaches the opener only after the person confirms
    /// its full address: WebKit cannot tell a page script's click from a tap.
    private func openWebLink(_ url: URL) {
        guard hostedSession != nil else {
            AppRootEnvironment.near(webView)?.opener.follow(.webLink(url))
            return
        }
        // A page that keeps clicking can't stack confirms, and after Cancel it
        // gets none until the next load.
        guard linkConfirmState == .ready, let screen = nearestViewController else { return }
        let loadGeneration = linkConfirmLoadGeneration
        linkConfirmState = .asking
        SandboxWebHost.externalLinkConfirmation(for: url).present(
            from: screen,
            anchor: nil,
            onConfirm: { [weak self] in
                guard let self else { return }
                linkConfirmState = .ready
                guard linkConfirmLoadGeneration == loadGeneration else { return }
                AppRootEnvironment.near(webView)?.opener.follow(.webLink(url))
            },
            onCancel: { [weak self] in
                guard let self else { return }
                linkConfirmState = linkConfirmLoadGeneration == loadGeneration ? .refused : .ready
            },
            onUnableToPresent: { [weak self] in
                guard let self else { return }
                linkConfirmState = .ready
            }
        )
    }

    private enum LinkConfirmState {
        /// The next link gets a confirm.
        case ready
        /// A confirm is on screen.
        case asking
        /// The person cancelled one; no more this load.
        case refused
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let url: URL? = if hostedSession != nil {
            SandboxWebHost.newWindowLink(
                for: navigationAction.request.url,
                navigationType: navigationAction.navigationType
            )
        } else {
            SandboxWebHost.newWindowLink(for: navigationAction.request.url)
        }
        if let url {
            openWebLink(url)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }

    private static func isPolicyCancellation(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }
        // WebKitErrorFrameLoadInterruptedByPolicyChange (102)
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return true
        }
        return false
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if hostedSession != nil && Self.isPolicyCancellation(error) {
            return
        }
        pickController.noteDocumentChange()
        setRenderReady(false)
        contentTracker.markProcessTerminated()
        flushIfReady()
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        if hostedSession != nil && Self.isPolicyCancellation(error) {
            return
        }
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
    var hostedViewHostForTesting: String? { hostedSession?.schemeHandler.viewHost }
    var hostedEntryURLForTesting: URL? { hostedSession?.entryURL }
    var isFolderWatcherPollingForTesting: Bool { folderWatcher?.isPolling ?? false }
}
