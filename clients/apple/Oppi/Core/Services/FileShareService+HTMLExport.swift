import os
import UIKit
import WebKit

/// Hosted HTML PDF and image export on Oppi's single `oppi-view://<uuid>/`
/// page host (`SandboxWebHost` + `SandboxWebSchemeHandler`).
///
/// Serves the entry HTML, its folder's sibling files (`pageContext`), and
/// bundled libraries under the hosted CSP and network blocker. Plain HTML
/// documents and 2D canvases export via `WKWebView.pdf(configuration:)`
/// (vector PDF with selectable text); pages containing a WebGL/GPU `<canvas>`
/// (whose drawing buffer is cleared before printing) are captured with
/// `WKWebView.takeSnapshot(with:)` and embedded into a PDF so 3D scenes appear.
extension FileShareService {
    /// Default initial viewport height for offscreen HTML export so full-viewport
    /// scenes (e.g. three.js canvases sizing from `innerWidth`/`innerHeight`) render
    /// at a real 4:3 aspect ratio instead of 1pt tall.
    static let htmlExportViewportHeight: CGFloat = 600

    /// How long export may spend on a page once it has loaded: readiness,
    /// canvas preparation, snapshot and PDF together. A page that never yields
    /// (a script busy-looping after load) cannot hang Share.
    static let htmlExportRenderDeadline: Duration = .seconds(15)

    /// Render HTML to PDF using the hosted `oppi-view://` sandboxed WKWebView.
    /// Empty data when the page does not load, misses `renderDeadline`, or
    /// WebKit cannot make a PDF.
    static func renderHTMLToPDF(
        _ source: String,
        fileName: String?,
        pageContext: SandboxWebPageContext?,
        renderDeadline: Duration = htmlExportRenderDeadline
    ) async -> Data {
        let layoutWidth = textLayoutWidth
        let initialHeight = htmlExportViewportHeight
        let effectiveContext = pageContext ?? .entryOnly(filePath: fileName)
        let schemeHandler = SandboxWebSchemeHandler(
            pageSource: effectiveContext.pageSource,
            entryRelativePath: effectiveContext.entryRelativePath,
            entryHTMLOverride: source
        )
        let data: Data? = await withLoadedPage(
            schemeHandler, entry: effectiveContext.entryRelativePath,
            viewport: CGSize(width: layoutWidth, height: initialHeight)
        ) { webView in
            await withinDeadline(renderDeadline) {
                await captureLoadedPage(webView, layoutWidth: layoutWidth, initialHeight: initialHeight)
            }
        }
        return data ?? Data()
    }

    /// A still of the top of a page as wide and high as `viewport`, drawn `width` points wide, for a
    /// preview of a page nobody opened (`ArtifactStills`).
    ///
    /// Stricter than the reader and the export, whose sandbox it shares: no script of the page runs, so
    /// nothing in it can act, ask or wait; it goes nowhere from its first load; and only the page itself
    /// and what the app keeps of its CDN libraries already are there, nothing from a server or the
    /// network. Nil for a page that wanted more than that: the still would not be the page. Throws when
    /// it does not load or draw within `deadline` each.
    static func htmlStill(
        _ source: String,
        fileName: String,
        viewport: CGSize,
        width: CGFloat,
        style: UIUserInterfaceStyle,
        deadline: Duration
    ) async throws -> UIImage? {
        let files = StillPageFiles()
        let entry = SandboxWebPageContext.entryOnly(filePath: fileName).entryRelativePath
        let schemeHandler = SandboxWebSchemeHandler(
            pageSource: files,
            cdnLoader: files,
            entryRelativePath: entry,
            // What a page says to a browser without scripts isn't the page. At its end: a doctype must stay
            // first, and looking for a place inside would search a page nobody has checked.
            entryHTMLOverride: source + "<style>noscript{display:none !important}</style>"
        )
        let image: UIImage? = await withLoadedPage(
            schemeHandler, entry: entry, viewport: viewport, isStill: true, style: style, loadDeadline: deadline
        ) { webView in
            await withinDeadline(deadline) {
                let configuration = WKSnapshotConfiguration()
                configuration.snapshotWidth = NSNumber(value: Double(width))
                return try? await webView.takeSnapshot(configuration: configuration)
            }
        }
        guard let image else { throw URLError(.timedOut) }
        return files.wantedMore ? nil : image
    }

    /// Loads a page off screen in the hosted sandbox, runs `work` on it and takes its web view down.
    /// Nil when it does not load within `loadDeadline`. A page of a still runs no script and leaves its
    /// first load for nowhere.
    private static func withLoadedPage<Value: Sendable>(
        _ schemeHandler: SandboxWebSchemeHandler,
        entry: String,
        viewport: CGSize,
        isStill: Bool = false,
        style: UIUserInterfaceStyle = .unspecified,
        loadDeadline: Duration = .seconds(10),
        _ work: (WKWebView) async -> Value?
    ) async -> Value? {
        guard let entryURL = SandboxWebHost.pageURL(viewHost: schemeHandler.viewHost, relativePath: entry) else {
            return nil
        }
        let webView = SandboxWebHost.makeHostedDocumentWebView(
            schemeHandler: schemeHandler,
            runsPageScripts: !isStill,
            frame: CGRect(origin: .zero, size: viewport),
            WKWebView.init(frame:configuration:)
        )
        webView.overrideUserInterfaceStyle = style
        webView.isOpaque = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.topEdgeEffect.isHidden = true
        webView.scrollView.bottomEdgeEffect.isHidden = true
        webView.scrollView.leftEdgeEffect.isHidden = true
        webView.scrollView.rightEdgeEffect.isHidden = true
        guard await SandboxWebHost.installNetworkBlocker(
            in: webView.configuration.userContentController
        ) else {
            return nil
        }

        let detach = attachForExport(webView)
        let delegate = HostedExportNavigationDelegate(allowedViewHost: schemeHandler.viewHost, loadsOnce: isStill)
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        // WebKit holds its delegates weakly: `delegate` lives until the view is torn down.
        defer {
            detach()
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            withExtendedLifetime(delegate) {}
        }

        let loaded = await loadHostedPage(webView: webView, url: entryURL, delegate: delegate, timeout: loadDeadline)
        guard loaded else { return nil }
        return await work(webView)
    }

    /// Runs `work` and returns what it made, or nil once `deadline` passes
    /// first or the caller is cancelled. Then `work` is cancelled; a WebKit
    /// call it is waiting on may still never return, so the caller tears its
    /// web view down either way.
    static func withinDeadline<Value: Sendable>(
        _ deadline: Duration,
        _ work: @escaping @MainActor () async -> Value?
    ) async -> Value? {
        let race = RenderDeadlineRace<Value>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
                race.continuation = continuation
                race.work = Task { @MainActor in race.finish(await work()) }
                race.timer = Task { @MainActor in
                    try? await Task.sleep(for: deadline)
                    race.finish(nil)
                }
            }
        } onCancel: {
            Task { @MainActor in race.finish(nil) }
        }
    }

    /// Readies a loaded export page and captures it: a vector PDF, or a
    /// snapshot embedded in a PDF when the page draws with WebGL/GPU canvases.
    /// Empty data once cancelled or when WebKit cannot make a PDF.
    private static func captureLoadedPage(
        _ webView: WKWebView,
        layoutWidth: CGFloat,
        initialHeight: CGFloat
    ) async -> Data {
        // Wait for document completion, fonts, images, ES modules, and initial WebGL frames.
        await waitForContentReady(webView: webView)
        await waitForAnimationFrames(webView: webView, count: 3)
        guard !Task.isCancelled else { return Data() }

        // Resize to full content height when taller than the initial viewport.
        let contentHeight = try? await webView.evaluateJavaScript("""
            (function() {
                var bodyH = document.body ? document.body.scrollHeight : 0;
                var docH = document.documentElement ? document.documentElement.scrollHeight : 0;
                return Math.max(bodyH, docH);
            })();
        """) as? CGFloat
        guard !Task.isCancelled else { return Data() }
        let targetHeight = min(max(contentHeight ?? initialHeight, initialHeight), maxHTMLHeight)
        if abs(targetHeight - webView.frame.height) > 1 {
            webView.frame = CGRect(x: 0, y: 0, width: layoutWidth, height: targetHeight)
            webView.layoutIfNeeded()
            await waitForAnimationFrames(webView: webView, count: 2)
        }

        // Prepare canvases: freeze 2D canvases via `toDataURL` for vector PDF output,
        // and detect WebGL / GPU canvases that require `WKWebView.takeSnapshot`.
        //
        // Optional page hooks:
        // - window.__oppiReadyForCapture: Bool | () -> Bool
        // - window.__oppiPrepareForCapture: () -> Void
        let needsCompositorSnapshot = (try? await webView.evaluateJavaScript("""
            (function() {
                try {
                    if (typeof window.__oppiPrepareForCapture === 'function') {
                        window.__oppiPrepareForCapture();
                    }
                } catch (_) {}

                var canvases = Array.prototype.slice.call(document.querySelectorAll('canvas'));
                var hasGPUCanvas = false;
                for (var i = 0; i < canvases.length; i++) {
                    var canvas = canvases[i];
                    var rect = canvas.getBoundingClientRect();
                    if (rect.width <= 0 || rect.height <= 0) continue;

                    // `getContext('2d')` returns null when a canvas already owns a WebGL/WebGL2 context.
                    var ctx2d = null;
                    try { ctx2d = canvas.getContext('2d'); } catch (_) {}
                    if (!ctx2d) {
                        hasGPUCanvas = true;
                        continue;
                    }

                    try {
                        var dataURL = canvas.toDataURL('image/png');
                        if (!dataURL || dataURL === 'data:,') {
                            hasGPUCanvas = true;
                            continue;
                        }
                        var img = document.createElement('img');
                        img.src = dataURL;
                        img.style.width = rect.width + 'px';
                        img.style.height = rect.height + 'px';
                        img.style.display = 'block';
                        if (canvas.parentNode) {
                            canvas.parentNode.replaceChild(img, canvas);
                        }
                    } catch (_) {
                        hasGPUCanvas = true;
                    }
                }
                return hasGPUCanvas;
            })();
        """) as? Bool) ?? false
        guard !Task.isCancelled else { return Data() }

        if needsCompositorSnapshot {
            await waitForAnimationFrames(webView: webView, count: 2)
            guard !Task.isCancelled else { return Data() }
            let config = WKSnapshotConfiguration()
            // One bitmap of the whole page can run to hundreds of megabytes: keep it image-sized.
            config.rect = CGRect(
                x: 0,
                y: 0,
                width: webView.bounds.width,
                height: min(webView.bounds.height, maxImageHeight)
            )
            config.afterScreenUpdates = true
            config.snapshotWidth = NSNumber(value: Double(layoutWidth))
            if let snapshot = try? await webView.takeSnapshot(configuration: config),
               snapshot.size.width > 0, snapshot.size.height > 0 {
                return embedImageInPDF(snapshot)
            }
        } else {
            // Let 2D canvas-to-image swaps settle before vector PDF generation.
            try? await Task.sleep(for: .milliseconds(80))
        }
        guard !Task.isCancelled else { return Data() }

        // Generate vector PDF — omit rect for auto-pagination of full content.
        return (try? await webView.pdf(configuration: WKPDFConfiguration())) ?? Data()
    }

    /// Attaches a web view, or a view that holds one, to a real window behind the app UI
    /// so WebKit runs Metal/WebGL compositing, `requestAnimationFrame`, and
    /// `takeSnapshot` without flashing on screen. Returns a cleanup closure.
    static func attachForExport(_ view: UIView) -> () -> Void {
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        if let hostWindow = activeScene?.windows.first(where: \.isKeyWindow) ?? activeScene?.windows.first {
            hostWindow.insertSubview(view, at: 0)
            return { view.removeFromSuperview() }
        }
        guard let activeScene else { return {} }
        let window = UIWindow(windowScene: activeScene)
        window.accessibilityElementsHidden = true
        window.frame = view.frame
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue - 1)
        window.isUserInteractionEnabled = false
        window.addSubview(view)
        window.isHidden = false
        return {
            view.removeFromSuperview()
            window.isHidden = true
        }
    }

    /// Loads `url` in `webView` and waits for navigation completion, bounded by `timeout`.
    private static func loadHostedPage(
        webView: WKWebView,
        url: URL,
        delegate: HostedExportNavigationDelegate,
        timeout: Duration
    ) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                delegate.setContinuation(continuation)
                let timeoutTask = Task { @MainActor in
                    try? await Task.sleep(for: timeout)
                    delegate.finish(false)
                }
                delegate.onFinished = { timeoutTask.cancel() }
                webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
            }
        } onCancel: {
            Task { @MainActor in delegate.finish(false) }
        }
    }

    /// Waits for `count` `requestAnimationFrame` callbacks in `webView`, bounded by a
    /// short timeout so throttled views never stall export.
    private static func waitForAnimationFrames(webView: WKWebView, count: Int) async {
        _ = try? await webView.callAsyncJavaScript(
            """
            return await new Promise(function(resolve) {
                var timer = setTimeout(function() { resolve(false); }, 500);
                var remaining = Math.max(1, count);
                function tick() {
                    if (--remaining <= 0) {
                        clearTimeout(timer);
                        resolve(true);
                    } else {
                        requestAnimationFrame(tick);
                    }
                }
                requestAnimationFrame(tick);
            });
            """,
            arguments: ["count": count],
            in: nil,
            contentWorld: .page
        )
    }

    /// Poll the web view until the document and inline resources have loaded.
    /// Waits up to 4 seconds for document completion, web fonts, and inline
    /// images to settle. An optional `window.__oppiReadyForCapture` hook can
    /// return false to delay capture.
    private static func waitForContentReady(webView: WKWebView) async {
        let maxAttempts = 40  // 40 × 100ms = 4 seconds
        for _ in 0..<maxAttempts {
            let ready = try? await webView.evaluateJavaScript("""
                (function() {
                    if (document.readyState !== 'complete') return false;

                    if (document.fonts && document.fonts.status !== 'loaded') {
                        return false;
                    }

                    var images = Array.prototype.slice.call(document.images || []);
                    for (var i = 0; i < images.length; i++) {
                        if (!images[i].complete) return false;
                    }

                    try {
                        if (typeof window.__oppiReadyForCapture === 'function') {
                            if (window.__oppiReadyForCapture() === false) return false;
                        } else if (window.__oppiReadyForCapture === false) {
                            return false;
                        }
                    } catch (_) {}

                    return true;
                })();
            """) as? Bool

            if ready == true { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

// MARK: - Render Deadline

/// One continuation shared by a drawing and its deadline timer:
/// whichever finishes first resumes it and cancels the other.
@MainActor
private final class RenderDeadlineRace<Value: Sendable> {
    var continuation: CheckedContinuation<Value?, Never>?
    var work: Task<Void, Never>?
    var timer: Task<Void, Never>?

    func finish(_ value: Value?) {
        guard let continuation else { return }
        self.continuation = nil
        work?.cancel()
        timer?.cancel()
        work = nil
        timer = nil
        continuation.resume(returning: value)
    }
}

// MARK: - Still Page Files

/// What a page's still finds besides the page: what the app keeps of its CDN libraries, and nothing
/// else. Knows whether the page asked for more.
private final class StillPageFiles: PageSource, SandboxWebCDNLoading {
    private let asked = OSAllocatedUnfairLock(initialState: false)

    var wantedMore: Bool { asked.withLock { $0 } }

    func read(relativePath: String) async throws -> (data: Data, mimeType: String) {
        asked.withLock { $0 = true }
        throw PageSourceError.notFound
    }

    func cachedResponse(for validated: SandboxWebCDNPolicy.ValidatedURL) async -> SandboxWebCDNCachedResponse? {
        await SandboxWebCDNLoader.shared.cachedResponse(for: validated)
    }

    func fetchAndCache(_ validated: SandboxWebCDNPolicy.ValidatedURL) async throws -> SandboxWebCDNCachedResponse {
        asked.withLock { $0 = true }
        throw SandboxWebCDNFetchError.offline
    }
}

// MARK: - Hosted HTML Export Navigation Delegate

/// One-shot WKNavigationDelegate + WKUIDelegate for offscreen hosted HTML export.
/// Allows only loads on the view's own `oppi-view://<viewHost>/` origin, or only the
/// first of them (`loadsOnce`); cancels all external navigations, popups, and media
/// capture requests.
@MainActor
private final class HostedExportNavigationDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let allowedViewHost: String
    private let loadsOnce: Bool
    private var hasLoaded = false
    private var continuation: CheckedContinuation<Bool, Never>?
    var onFinished: (() -> Void)?

    init(allowedViewHost: String, loadsOnce: Bool) {
        self.allowedViewHost = allowedViewHost
        self.loadsOnce = loadsOnce
    }

    func setContinuation(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func finish(_ loaded: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        onFinished?()
        onFinished = nil
        continuation.resume(returning: loaded)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        // Off screen, external links have nowhere to open: allow only the view's own hosted origin.
        let decision = SandboxWebHost.hostedDocumentNavigationDecision(
            url: navigationAction.request.url,
            navigationType: navigationAction.navigationType,
            allowedViewHost: allowedViewHost
        )
        let isAllowed = decision == .allow && !(loadsOnce && hasLoaded)
        hasLoaded = true
        decisionHandler(isAllowed ? .allow : .cancel)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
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

    // swiftlint:disable no_force_unwrap_production
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish(true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(false)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        finish(false)
    }
    // swiftlint:enable no_force_unwrap_production

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(false)
    }
}
