import Network
import UIKit
import WebKit

/// The one owner of Oppi's sandboxed web views: their configuration, content
/// security policy and navigation decisions, in two profiles.
///
/// - `.image` draws image bytes (SVG, formats only WebKit decodes) with page
///   scripts off and only the first, app-started load allowed.
/// - `.document` renders agent HTML with its own inline scripts, no network,
///   and only local (about, data, blob) navigations; a tapped http(s) link
///   leaves for the app's opener.
///
/// Both use a non-persistent data store, refuse script-opened windows, need a
/// user action for media and are not inspectable. The browser pane is not a
/// profile: it needs a persistent store and the network.
enum SandboxWebHost {
    /// Custom URL scheme for per-view isolated HTML pages and bundled libraries.
    static let viewScheme = "oppi-view"

    enum Profile {
        case image
        case document
    }

    enum NavigationDecision: Equatable {
        case allow
        case cancel
        /// Cancel in the web view and hand the link to the app's opener.
        case openExternally(URL)
    }

    /// Generates a fresh, per-view origin host (`oppi-view://<uuid>/`).
    static func makeViewHost() -> String {
        UUID().uuidString.lowercased()
    }

    /// Builds `oppi-view://<viewHost>/page/<relativePath>` for a confined page entry.
    static func pageURL(viewHost: String, relativePath: String) -> URL? {
        guard let normalized = try? SandboxWebPathConfinement.normalizeRelativePath(relativePath) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = viewScheme
        components.host = viewHost.lowercased()
        components.path = "/page/\(normalized)"
        return components.url
    }

    static func contentSecurityPolicy(for profile: Profile) -> String {
        switch profile {
        case .image:
            "default-src 'none'; img-src data:; style-src 'unsafe-inline'; media-src data:"
        case .document:
            "default-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'; img-src data: blob:; media-src data: blob:; font-src data: blob:; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'none'; child-src 'none'; frame-src 'none'; object-src 'none'; worker-src 'none'"
        }
    }

    /// Header `Content-Security-Policy` for every response served over `oppi-view://<uuid>/`.
    ///
    /// Matches render-scope §3.4, RD4 (`script-src oppi-view: 'unsafe-inline'` with no nonce),
    /// and Phase 0 check (c) (`connect-src 'self'` matches only the view's own `oppi-view://<uuid>`
    /// origin while blocking cross-view `oppi-view://` and all `http(s):` fetches).
    /// `connect-src` also allows `blob:` and `data:`: in-memory payloads such as a
    /// model loader's embedded textures, which never reach the network.
    static let hostedDocumentContentSecurityPolicy: String = {
        [
            "default-src 'none'",
            "script-src \(viewScheme): 'unsafe-inline'",
            "style-src \(viewScheme): 'unsafe-inline'",
            "img-src \(viewScheme): data: blob:",
            "font-src \(viewScheme):",
            "media-src \(viewScheme): blob:",
            "connect-src 'self' blob: data:",
            "worker-src 'none'",
            "frame-src 'none'",
            "object-src 'none'",
            "frame-ancestors 'none'",
            "base-uri 'none'",
            "form-action 'none'",
        ].joined(separator: "; ")
    }()

    /// The native confirm a hosted page's http(s) link needs before it reaches
    /// the app's opener: WebKit reports a script's `a.click()` as a tapped
    /// link, so the person reads the address, which may carry page data, and
    /// decides.
    static func externalLinkConfirmation(for url: URL) -> Confirmation {
        Confirmation(
            title: String(localized: "Open Link?"),
            message: linkAddressForDisplay(url),
            actionTitle: String(localized: "Open"),
            style: .alert,
            isDestructive: false,
            actionIdentifier: "sandbox-web.open-link",
            cancelIdentifier: "sandbox-web.open-link-cancel"
        )
    }

    /// The longest address the open-link confirm shows, beyond scheme and host.
    static let linkAddressLimit = 300

    /// The longest host the open-link confirm shows whole: a DNS name's limit.
    static let linkHostLimit = 253

    /// `url` as the open-link confirm shows it: whole when it fits
    /// `linkAddressLimit`. Otherwise the scheme, the host (up to a DNS name's
    /// length) and the port stay whole and the user info and the rest are
    /// shortened in the middle, so a page can neither fill the alert nor push
    /// the host out of sight.
    static func linkAddressForDisplay(_ url: URL) -> String {
        let full = url.absoluteString
        guard full.count > linkAddressLimit else { return full }
        // The component ranges index `components.string`, which may differ from `full`.
        guard let components = URLComponents(string: full),
              let text = components.string,
              let schemeEnd = components.rangeOfScheme?.upperBound,
              text[schemeEnd...].hasPrefix("://"),
              let host = components.rangeOfHost
        else { return middleShortened(full[...], to: linkAddressLimit) }
        let authorityStart = text.index(schemeEnd, offsetBy: 3)
        let authorityEnd = components.rangeOfPort?.upperBound ?? host.upperBound
        let head = String(text[..<authorityStart])
            + middleShortened(text[authorityStart..<host.lowerBound], to: 40)
            + middleShortened(text[host], to: linkHostLimit)
            + text[host.upperBound..<authorityEnd]
        let rest = middleShortened(text[authorityEnd...], to: max(linkAddressLimit - head.count, 1))
        return head + rest
    }

    private static func middleShortened(_ text: Substring, to limit: Int) -> String {
        guard text.count > limit else { return String(text) }
        let kept = max(limit - 1, 0)
        return String(text.prefix(kept - kept / 2)) + "…" + text.suffix(kept / 2)
    }

    /// Whether hosted `oppi-view://` web views expose Web Inspector in this build.
    static var hostedWebViewInspectable: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    @MainActor
    static func makeConfiguration(for profile: Profile) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = profile == .document
        return configuration
    }

    /// `.document` configuration wired with a per-view `oppi-view://` scheme handler
    /// and a fresh non-persistent data store.
    ///
    /// CSP does not govern two channels, so the hosted view closes them itself:
    /// its data store sends every network connection (preconnect included) to
    /// a proxy that refuses it, and WebRTC is removed from the page before any
    /// page script runs. CSP's `frame-src 'none'` and `worker-src 'none'` keep
    /// the page from making a fresh realm that would still have WebRTC.
    ///
    /// The caller must `installNetworkBlocker(in:)` on the view's user content
    /// controller before its first load.
    @MainActor
    static func makeHostedDocumentConfiguration(
        schemeHandler: any WKURLSchemeHandler
    ) -> WKWebViewConfiguration {
        let configuration = makeConfiguration(for: .document)
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: viewScheme)
        configuration.websiteDataStore.proxyConfigurations = [deadEndProxy]
        configuration.userContentController.addUserScript(WKUserScript(
            source: removeWebRTCScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .page
        ))
        return configuration
    }

    /// An HTTP CONNECT proxy on a closed loopback port, with no direct
    /// fallback. Every http(s) connection WebKit opens, whatever CSP allowed,
    /// fails at the proxy before the target host is looked up. Custom-scheme
    /// loads never use a proxy. Network framework never proxies an IP literal
    /// that is loopback (`127.0.0.1`, `[::1]`), one of this device's own
    /// addresses, or link-local (`169.254.x.x`); the network blocker stops
    /// those before a connection starts.
    static var deadEndProxy: ProxyConfiguration {
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 9))
        proxy.allowFailover = false
        return proxy
    }

    /// A content rule list that blocks every http(s) load, preconnect
    /// included, before WebKit opens a connection: it stops the IP literals
    /// the dead-end proxy cannot. Custom-scheme, `blob:` and `data:` loads
    /// don't match it.
    static let networkBlockerRules = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#

    @MainActor private static var networkBlocker: Task<WKContentRuleList?, Never>?

    /// Adds the network blocker, compiled once per launch, to `controller`.
    /// Returns false when it could not be compiled: the page must not load.
    @MainActor
    static func installNetworkBlocker(in controller: WKUserContentController) async -> Bool {
        let compile = networkBlocker ?? Task {
            try? await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "oppi-view-network-blocker",
                encodedContentRuleList: networkBlockerRules
            )
        }
        networkBlocker = compile
        guard let list = await compile.value else { return false }
        controller.add(list)
        return true
    }

    /// Replaces every WebRTC interface and `navigator.mediaDevices` with a
    /// read-only, non-configurable `undefined`, so the page can neither use
    /// nor restore them.
    static let removeWebRTCScript = """
    (() => {
      const gone = { value: undefined, writable: false, enumerable: false, configurable: false };
      const lock = (target, name) => { try { Object.defineProperty(target, name, gone); } catch (_) {} };
      const names = new Set([
        "RTCPeerConnection", "webkitRTCPeerConnection", "RTCDataChannel", "RTCIceCandidate",
        "RTCSessionDescription", "RTCRtpSender", "RTCRtpReceiver", "RTCRtpTransceiver",
      ]);
      for (const name of Object.getOwnPropertyNames(window)) {
        if (/^(webkit)?RTC/.test(name)) names.add(name);
      }
      for (const name of names) lock(window, name);
      if (typeof Navigator === "function") lock(Navigator.prototype, "mediaDevices");
      lock(navigator, "mediaDevices");
    })();
    """

    /// A web view of `profile`, built by `make` (a `WKWebView` subclass's
    /// initializer) from the profile's configuration.
    @MainActor
    static func makeWebView<View: WKWebView>(
        _ profile: Profile,
        frame: CGRect = .zero,
        _ make: (CGRect, WKWebViewConfiguration) -> View
    ) -> View {
        let webView = make(frame, makeConfiguration(for: profile))
        webView.isInspectable = false
        return webView
    }

    /// A `.document` web view hosted on `oppi-view://<view-id>/` with its own
    /// scheme handler and non-persistent data store. Inspectable in DEBUG only.
    @MainActor
    static func makeHostedDocumentWebView<View: WKWebView>(
        schemeHandler: any WKURLSchemeHandler,
        frame: CGRect = .zero,
        _ make: (CGRect, WKWebViewConfiguration) -> View
    ) -> View {
        let webView = make(frame, makeHostedDocumentConfiguration(schemeHandler: schemeHandler))
        webView.isInspectable = hostedWebViewInspectable
        return webView
    }

    /// Puts the `.document` policy in a `<meta>` tag at the top of `<head>`,
    /// making a head (and wrapping fragments) where there is none.
    static func injectContentSecurityPolicy(into html: String) -> String {
        let metaTag = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(contentSecurityPolicy(for: .document))\">"

        if let headRange = html.range(of: "<head\\b[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            var secured = html
            secured.insert(contentsOf: metaTag, at: headRange.upperBound)
            return secured
        }

        if let htmlRange = html.range(of: "<html\\b[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            var secured = html
            secured.insert(contentsOf: "<head>\(metaTag)</head>", at: htmlRange.upperBound)
            return secured
        }

        return "<head>\(metaTag)</head>\(html)"
    }

    /// Inserts `<script type="importmap">...</script>` right after `<head>`,
    /// or at document start when `<head>` is absent.
    static func injectImportMap(_ importMapJSON: String, into html: String) -> String {
        // Defensively prevent closing the script tag if malformed JSON ever contained `</script`.
        let safeJSON = importMapJSON.replacingOccurrences(of: "</", with: "<\\/")
        let tag = "<script type=\"importmap\">\(safeJSON)</script>"

        if let headRange = html.range(of: "<head\\b[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            var updated = html
            updated.insert(contentsOf: tag, at: headRange.upperBound)
            return updated
        }

        if let htmlRange = html.range(of: "<html\\b[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            var updated = html
            updated.insert(contentsOf: "<head>\(tag)</head>", at: htmlRange.upperBound)
            return updated
        }

        return "\(tag)\(html)"
    }

    static func navigationDecision(
        _ profile: Profile,
        url: URL?,
        navigationType: WKNavigationType,
        allowedViewHost: String? = nil
    ) -> NavigationDecision {
        if isCurrentFileReadURL(url) {
            return .cancel
        }
        switch profile {
        case .image:
            return navigationType == .other ? .allow : .cancel
        case .document:
            if let allowedViewHost {
                if navigationType == .formSubmitted {
                    return .cancel
                }
                if let url,
                   url.scheme?.lowercased() == viewScheme,
                   url.host?.lowercased() == allowedViewHost.lowercased() {
                    return .allow
                }
                if let url, isHTTPURL(url), navigationType == .linkActivated {
                    return .openExternally(url)
                }
                return .cancel
            }
            if allowsEmbeddedNavigation(to: url) {
                return .allow
            }
            if let url, isHTTPURL(url), navigationType != .other {
                return .openExternally(url)
            }
            return .cancel
        }
    }

    /// A page's request for a new window never gets a web view; an http(s)
    /// link it names goes to the app's opener.
    static func newWindowLink(for url: URL?) -> URL? {
        guard let url, !isCurrentFileReadURL(url), isHTTPURL(url) else { return nil }
        return url
    }

    /// Hosted variant: only user-activated http(s) links (`linkActivated`) open
    /// externally; programmatic `window.open(...)` (`.other`) is dropped.
    static func newWindowLink(for url: URL?, navigationType: WKNavigationType) -> URL? {
        guard navigationType == .linkActivated else { return nil }
        return newWindowLink(for: url)
    }

    static func allowsEmbeddedNavigation(to url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return true }
        return scheme == "about" || scheme == "data" || scheme == "blob"
    }

    static func isHTTPURL(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Authenticated current-file routes (`/files/current` and its sidecars,
    /// media-info and media-artwork companions) must never be URL-loaded by
    /// WKWebView.
    static func isCurrentFileReadURL(_ url: URL?) -> Bool {
        guard let url, isHTTPURL(url) else { return false }
        return [
            "/files/current",
            "/files/current/sidecars",
            "/files/current/media-info",
            "/files/current/media-artwork",
        ].contains { route in
            url.path == route || url.path.hasSuffix(route)
        }
    }
}

/// The `.image` profile's navigation delegate: applies its decisions and
/// reports load results.
final class SandboxImageNavigationDelegate: NSObject, WKNavigationDelegate {
    var onDidFinish: (() -> Void)?
    var onDidFail: ((any Error) -> Void)?
    var onWebContentProcessDidTerminate: (() -> Void)?

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let decision = SandboxWebHost.navigationDecision(
            .image,
            url: navigationAction.request.url,
            navigationType: navigationAction.navigationType
        )
        decisionHandler(decision == .allow ? .allow : .cancel)
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onDidFinish?()
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        onDidFail?(error)
    }

    // swiftlint:disable:next no_force_unwrap_production
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        onDidFail?(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onWebContentProcessDidTerminate?()
    }
}
