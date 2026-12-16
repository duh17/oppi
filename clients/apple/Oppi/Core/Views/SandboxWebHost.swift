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

    static func contentSecurityPolicy(for profile: Profile) -> String {
        switch profile {
        case .image:
            "default-src 'none'; img-src data:; style-src 'unsafe-inline'; media-src data:"
        case .document:
            "default-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'; img-src data: blob:; media-src data: blob:; font-src data: blob:; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'none'; child-src 'none'; frame-src 'none'; object-src 'none'; worker-src 'none'"
        }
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

    static func navigationDecision(
        _ profile: Profile,
        url: URL?,
        navigationType: WKNavigationType
    ) -> NavigationDecision {
        if isCurrentFileReadURL(url) {
            return .cancel
        }
        switch profile {
        case .image:
            return navigationType == .other ? .allow : .cancel
        case .document:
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
