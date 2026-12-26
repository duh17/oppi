import Network
import UIKit
import WebKit

/// The one owner of Oppi's sandboxed web views: their configuration, content
/// security policy and navigation decisions.
///
/// - Image views (`makeImageWebView`) draw image bytes (SVG, formats only WebKit decodes) with page
///   scripts off and only the first, app-started load allowed.
/// - Hosted HTML pages (`makeHostedDocumentWebView`) run agent HTML on a
///   per-view `oppi-view://<uuid>/` origin with scripts enabled, pinned CDN
///   assets through `oppi-cdn://` and no direct network unless the person
///   allows internet for that view. The full-screen reader and offscreen
///   PDF/image share export use the same configuration; export never allows
///   internet.
///
/// Both use a non-persistent data store, refuse script-opened windows, and need
/// a user action for media. The browser pane is not managed here: it needs a
/// persistent store and the network.
enum SandboxWebHost {
    /// Custom URL scheme for per-view isolated HTML pages and bundled libraries.
    static let viewScheme = "oppi-view"
    /// Custom URL scheme giving each allowlisted CDN its own isolated origin
    /// (`oppi-cdn://<cdn-host>/...`) so root-relative module imports resolve natively.
    static let cdnScheme = "oppi-cdn"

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

    static let imageContentSecurityPolicy =
        "default-src 'none'; img-src data:; style-src 'unsafe-inline'; media-src data:"

    /// Header `Content-Security-Policy` for every response served over `oppi-view://<uuid>/`
    /// and `oppi-cdn://<cdn-host>/` in the default (offline + app-cached CDN) mode.
    ///
    /// Matches render-scope §3.4, RD4 (`script-src oppi-view: oppi-cdn: 'unsafe-inline'` with no nonce),
    /// and Phase 0 check (c) (`connect-src` names only the view's own `oppi-view://<uuid>`, which
    /// `'self'` doesn't match without an origin, while blocking cross-view `oppi-view://` and all `http(s):` fetches).
    /// Widened only for `oppi-cdn:` (handled natively by the scheme handler with strict pinned-CDN rules).
    /// `connect-src` also allows `blob:` and `data:`: in-memory payloads such as a
    /// model loader's embedded textures, which never reach the network. `font-src`
    /// allows `data:` for inline `@font-face` fonts (lil-gui injects one).
    ///
    /// `sandbox` without `allow-same-origin` gives the page an origin nothing shares. Its own files answer it
    /// through `Access-Control-Allow-Origin`, and `PageStorage` stands in for what else its origin gave it.
    ///
    /// `ancestor`: the one place that may frame it, for a page one of the app's own pages frames (`LivePageHost`).
    static func hostedDocumentContentSecurityPolicy(viewHost: String, framedBy ancestor: String = "'none'") -> String {
        [
            "sandbox allow-scripts allow-forms allow-modals allow-popups allow-popups-to-escape-sandbox allow-downloads allow-pointer-lock",
            "default-src 'none'",
            "script-src \(viewScheme): \(cdnScheme): 'unsafe-inline'",
            "style-src \(viewScheme): \(cdnScheme): 'unsafe-inline'",
            "img-src \(viewScheme): \(cdnScheme): data: blob:",
            "font-src \(viewScheme): \(cdnScheme): data:",
            "media-src \(viewScheme): \(cdnScheme): blob:",
            "connect-src \(viewScheme)://\(viewHost) \(cdnScheme): blob: data:",
            "worker-src 'none'",
            "frame-src 'none'",
            "object-src 'none'",
            "frame-ancestors \(ancestor)",
            "base-uri 'none'",
            "form-action 'none'",
        ].joined(separator: "; ")
    }

    /// Relaxed `Content-Security-Policy` used only after the person explicitly
    /// confirms "Allow Internet for This Page?" for this view's lifetime.
    static let hostedDocumentInternetAllowedContentSecurityPolicy: String = {
        [
            "default-src 'none'",
            "script-src \(viewScheme): \(cdnScheme): http: https: 'unsafe-inline'",
            "style-src \(viewScheme): \(cdnScheme): http: https: 'unsafe-inline'",
            "img-src \(viewScheme): \(cdnScheme): http: https: data: blob:",
            "font-src \(viewScheme): \(cdnScheme): http: https: data:",
            "media-src \(viewScheme): \(cdnScheme): http: https: blob:",
            "connect-src 'self' \(cdnScheme): http: https: blob: data:",
            "worker-src 'none'",
            "frame-src 'none'",
            "object-src 'none'",
            "frame-ancestors 'none'",
            "base-uri 'none'",
            "form-action 'none'",
        ].joined(separator: "; ")
    }()

    /// Native confirmation required every time before granting a hosted HTML view
    /// direct internet access (App Store Guideline 4.7.3: consent each time, never persisted).
    static func allowInternetConfirmation() -> Confirmation {
        Confirmation(
            title: String(localized: "Allow Internet for This Page?"),
            message: String(localized: "The page will reload with internet access. Until you close it, the page can send any data from its folder to any website."),
            actionTitle: String(localized: "Allow Internet"),
            style: .alert,
            isDestructive: true,
            actionIdentifier: "sandbox-web.allow-internet",
            cancelIdentifier: "sandbox-web.allow-internet-cancel"
        )
    }

    /// The native confirm a hosted page's http(s) link needs before it reaches
    /// the app's opener: WebKit reports a script's `a.click()` as a tapped
    /// link, so the person reads the address, which may carry page data, and
    /// decides.
    ///
    /// `isWhole`: never shortened, for a view of an MCP server's tool, whose links are short enough.
    static func externalLinkConfirmation(for url: URL, isWhole: Bool = false) -> Confirmation {
        Confirmation(
            title: String(localized: "Open Link?"),
            message: isWhole ? wrappable(url.absoluteString) : linkAddressForDisplay(url),
            actionTitle: String(localized: "Open"),
            style: .alert,
            isDestructive: false,
            actionIdentifier: "sandbox-web.open-link",
            cancelIdentifier: "sandbox-web.open-link-cancel"
        )
    }

    /// `address` with places to break it at: an alert measures one that has none as fewer lines than it
    /// needs, and cuts off its end.
    private static func wrappable(_ address: String) -> String {
        var run = 0
        return address.reduce(into: "") { text, character in
            text.append(character)
            run = character.isLetter || character.isNumber ? run + 1 : 0
            if run == 0 || run == 12 {
                text.append("\u{200B}")
                run = 0
            }
        }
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
    static func makeImageConfiguration() -> WKWebViewConfiguration {
        makeBaseConfiguration(allowsContentJavaScript: false)
    }

    @MainActor
    private static func makeBaseConfiguration(allowsContentJavaScript: Bool) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = allowsContentJavaScript
        return configuration
    }

    /// Hosted document configuration wired with a per-view `oppi-view://` and
    /// `oppi-cdn://` scheme handler and a fresh non-persistent data store.
    ///
    /// When `allowInternet` is false (default), CSP does not govern two channels, so the
    /// hosted view closes them itself: its data store sends every network connection
    /// (preconnect included) to a proxy that refuses it, and WebRTC is removed from the
    /// page before any page script runs. CSP's `sandbox`, `frame-src 'none'` and
    /// `worker-src 'none'` keep the page out of any other realm it could make. The caller
    /// must `installNetworkBlocker(in:)` on the view's user content controller before its
    /// first load.
    ///
    /// When `allowInternet` is true (explicit per-view user consent), neither the dead-end
    /// proxy nor the network blocker is installed so http(s) requests reach the network.
    ///
    /// `reachesPlaces` is for a page with declared places (`McpAppReach`): no dead-end proxy, since
    /// some hosts must be reached, and WebRTC removed all the same. The caller must
    /// `installReach(_:in:)` before the first load, in the blocker's stead.
    ///
    /// `runsPageScripts` is off for a still nobody opened (`FileShareService.htmlStill`).
    @MainActor
    static func makeHostedDocumentConfiguration(
        schemeHandler: any WKURLSchemeHandler,
        allowInternet: Bool = false,
        reachesPlaces: Bool = false,
        runsPageScripts: Bool = true
    ) -> WKWebViewConfiguration {
        let configuration = makeBaseConfiguration(allowsContentJavaScript: runsPageScripts)
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: viewScheme)
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: cdnScheme)
        if !allowInternet {
            if !reachesPlaces { configuration.websiteDataStore.proxyConfigurations = [deadEndProxy] }
            configuration.userContentController.addUserScript(WKUserScript(
                source: removeWebRTCScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            ))
            let storage = PageStorage.install(in: configuration.userContentController)
            (schemeHandler as? SandboxWebSchemeHandler)?.pageStorage = storage
        }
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

    /// Adds rules that block every address but those of `reach`. Returns false when they could not be
    /// compiled: the page must not load.
    @MainActor
    static func installReach(_ reach: McpAppReach, in controller: WKUserContentController) async -> Bool {
        guard !reach.isEmpty else { return await installNetworkBlocker(in: controller) }
        let store = WKContentRuleListStore.default()
        let name = "oppi.view.reach." + UUID().uuidString
        guard let list = try? await store?.compileContentRuleList(forIdentifier: name, encodedContentRuleList: reach.contentRules) else { return false }
        controller.add(list)
        // The list in use stays; what it was compiled to has no business on disk.
        try? await store?.removeContentRuleList(forIdentifier: name)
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

    /// An image web view, built by `make` (a `WKWebView` subclass's
    /// initializer) from the image configuration.
    @MainActor
    static func makeImageWebView<View: WKWebView>(
        frame: CGRect = .zero,
        _ make: (CGRect, WKWebViewConfiguration) -> View
    ) -> View {
        let webView = make(frame, makeImageConfiguration())
        webView.isInspectable = false
        return webView
    }

    /// A hosted HTML web view on `oppi-view://<view-id>/` with its own
    /// scheme handler and non-persistent data store. Inspectable in DEBUG only.
    @MainActor
    static func makeHostedDocumentWebView<View: WKWebView>(
        schemeHandler: any WKURLSchemeHandler,
        allowInternet: Bool = false,
        reachesPlaces: Bool = false,
        runsPageScripts: Bool = true,
        frame: CGRect = .zero,
        _ make: (CGRect, WKWebViewConfiguration) -> View
    ) -> View {
        let webView = make(
            frame,
            makeHostedDocumentConfiguration(
                schemeHandler: schemeHandler, allowInternet: allowInternet, reachesPlaces: reachesPlaces, runsPageScripts: runsPageScripts
            )
        )
        webView.isInspectable = hostedWebViewInspectable
        return webView
    }

    /// A page as the hosted view serves it: `<script src>` and `<link href>`
    /// CDN attributes rewritten to `oppi-cdn://` (when offline), its own import
    /// maps tokenized and folded into one with the host's entries (earlier page
    /// maps win over later ones; page entries win over host defaults; invalid
    /// JSON maps stay for WebKit to report), and the host's head first in `<head>`:
    /// a viewport when the page sets none, `hostedPageDefaults`, the merged import
    /// map, and `loadErrorNoticeScript` (when offline).
    static func hostedPage(
        _ html: String,
        viewHost: String,
        hostImports: [String: String],
        allowInternet: Bool = false
    ) -> String {
        SandboxWebHTMLRewriter.hostedPage(
            html,
            viewHost: viewHost,
            hostImports: hostImports,
            allowInternet: allowInternet
        )
    }

    /// What a plain page gets without asking, each under `:where` so any rule
    /// of the page's own wins: light and dark from the system unless the page
    /// sets `color-scheme`, and a canvas placed in `<body>` (a three.js
    /// example's `document.body.appendChild(renderer.domElement)`) fills the
    /// viewport with no margin or scroll and takes touches itself.
    static let hostedPageDefaults = [
        ":where(:root){color-scheme:light dark}",
        ":where(html:has(> body > canvas),body:has(> canvas)){margin:0;height:100%;overflow:hidden}",
        ":where(body > canvas){display:block;touch-action:none}",
    ].joined()

    /// Shows, on the page, why something it needed did not load or fell back:
    /// a script or stylesheet that failed, a module that did not resolve, an
    /// address CSP refused, and scheme-handler notices (`/oppi/notices`: blocked
    /// or unpinned CDN addresses and offline/limit bundled-version fallbacks).
    ///
    /// Notices carry a kind (`error` or `info`): the box stays neutral with
    /// `role="status"` when holding only info notices, and turns red with
    /// `role="alert"` while holding at least one error. Blocked requests never
    /// render an in-page consent trigger; they point the person to the viewer's
    /// `··· > Allow Internet` menu item instead.
    static let loadErrorNoticeScript = #"""
    (() => {
      const blockedLead = "Internet is off for this page. To allow it, use \u00b7\u00b7\u00b7 > Allow Internet.";
      const said = new Set();
      let box = null;
      let textEl = null;
      let hasError = false;
      let blockedLeadShown = false;
      const syncScrollability = () => {
        if (!box) return;
        box.style.pointerEvents = box.scrollHeight > box.clientHeight + 1 ? "auto" : "none";
      };
      const applyStyle = () => {
        if (!box) return;
        box.setAttribute("role", hasError ? "alert" : "status");
        box.setAttribute("data-oppi-notice-kind", hasError ? "error" : "info");
        if (hasError) {
          box.style.background = "#b3261e";
          box.style.color = "#fff";
        } else {
          box.style.background = "light-dark(rgba(242,242,247,0.96),rgba(44,44,46,0.96))";
          box.style.color = "light-dark(#000,#fff)";
        }
      };
      const ensureBox = () => {
        if (box) return;
        box = document.createElement("div");
        box.setAttribute("data-oppi-load-error", "");
        box.style.cssText = "position:fixed;left:12px;right:12px;bottom:calc(env(safe-area-inset-bottom) + 84px);z-index:2147483647;padding:10px 12px;border-radius:10px;color-scheme:light dark;font:-apple-system-footnote;white-space:pre-wrap;pointer-events:none;display:flex;align-items:flex-start;gap:10px;max-height:30vh;overflow-y:auto;box-sizing:border-box";
        textEl = document.createElement("div");
        textEl.style.cssText = "flex:1;min-width:0;overflow-wrap:anywhere";
        const closeBtn = document.createElement("button");
        closeBtn.type = "button";
        closeBtn.setAttribute("aria-label", "Dismiss");
        closeBtn.textContent = "\u2715";
        closeBtn.style.cssText = "flex:none;pointer-events:auto;width:44px;height:44px;margin:-10px -12px -10px 0;border:0;background:none;color:inherit;font-size:15px";
        closeBtn.addEventListener("click", () => {
          if (box) box.remove();
          box = null;
          textEl = null;
          hasError = false;
        });
        box.append(textEl, closeBtn);
        (document.body || document.documentElement).append(box);
      };
      const appendLine = (line) => {
        textEl.textContent += (textEl.textContent ? "\n" : "") + line;
      };
      const say = (text, kind = "error", blocked = false) => {
        if (!text || said.has(text)) return;
        said.add(text);
        if (kind !== "info") hasError = true;
        ensureBox();
        applyStyle();
        if (blocked && !blockedLeadShown) {
          blockedLeadShown = true;
          appendLine(blockedLead);
        }
        appendLine(text);
        syncScrollability();
        if (typeof requestAnimationFrame === "function") requestAnimationFrame(syncScrollability);
      };
      const shown = (url) => String(url)
        .replace(/^oppi-cdn:\/\//, "https://")
        .replace(/^oppi-view:\/\/[^/]+\/page\//, "");
      let noticeTimer = null;
      const fetchNotices = () => fetch("/oppi/notices")
        .then((r) => r.ok ? r.json() : null)
        .then((data) => {
          const list = (data && Array.isArray(data.notices)) ? data.notices : [];
          for (const item of list) {
            if (item && typeof item.text === "string") {
              say(item.text, item.kind === "info" ? "info" : "error", !!item.blocked);
            }
          }
          return list.length;
        })
        .catch(() => 0);
      const scheduleNotices = () => {
        if (noticeTimer) return;
        noticeTimer = setTimeout(() => { noticeTimer = null; fetchNotices(); }, 100);
      };
      addEventListener("error", (event) => {
        const el = event.target;
        if (el && (el.tagName === "SCRIPT" || el.tagName === "LINK")) {
          const url = el.src || el.href || "";
          if (!url) {
            fetchNotices().then((n) => { if (!n) say("A module this page imports did not load.", "error", false); });
          } else if (/^oppi-view:\/\/[^/]+\/page\//.test(url)) {
            say("Could not load " + shown(url) + ": no such file beside the page.", "error", false);
          } else if (/^oppi-cdn:\/\//.test(url)) {
            fetchNotices().then((n) => { if (!n) say("Could not load " + shown(url), "error", false); });
          } else {
            say("Blocked: " + shown(url), "error", true);
            fetchNotices();
          }
        } else if (el === window && /module|resolve|import/i.test(event.message || "")) {
          const msg = event.message || "A module could not be resolved.";
          fetchNotices().then(() => { say(msg, "error", false); });
        }
      }, true);
      addEventListener("unhandledrejection", (event) => {
        const message = String((event.reason && event.reason.message) || event.reason);
        if (/module|resolve|import/i.test(message)) {
          fetchNotices().then(() => { say(message, "error", false); });
        }
      });
      document.addEventListener("securitypolicyviolation", (event) => {
        if (/^(script|style|connect|img|font|media)/.test(event.effectiveDirective)) {
          say("Blocked: " + shown(event.blockedURI), "error", true);
        }
      });
      addEventListener("DOMContentLoaded", syncScrollability);
      addEventListener("resize", syncScrollability);
      addEventListener("load", () => { fetchNotices(); syncScrollability(); });
      if (typeof PerformanceObserver === "function") {
        try {
          const observer = new PerformanceObserver((list) => {
            for (const entry of list.getEntries()) {
              if (entry.name && entry.name.startsWith("oppi-cdn://")) { scheduleNotices(); break; }
            }
          });
          observer.observe({ type: "resource", buffered: true });
        } catch (_) {}
      }
    })();
    """#

    static func imageNavigationDecision(
        url: URL?,
        navigationType: WKNavigationType
    ) -> NavigationDecision {
        if isCurrentFileReadURL(url) {
            return .cancel
        }
        return navigationType == .other ? .allow : .cancel
    }

    /// Navigation policy for a hosted `oppi-view://<allowedViewHost>/` page:
    /// allows only navigations on its own view host (no form submissions), hands
    /// tapped `http(s)` links to the app's opener, and cancels everything else.
    static func hostedDocumentNavigationDecision(
        url: URL?,
        navigationType: WKNavigationType,
        allowedViewHost: String
    ) -> NavigationDecision {
        if isCurrentFileReadURL(url) || navigationType == .formSubmitted {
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

    /// A page's request for a new window never gets a web view; only a tapped
    /// http(s) link (`linkActivated`) goes to the app's opener, and a
    /// programmatic `window.open(...)` (`.other`) is dropped.
    static func newWindowLink(for url: URL?, navigationType: WKNavigationType) -> URL? {
        guard navigationType == .linkActivated, let url, !isCurrentFileReadURL(url), isHTTPURL(url) else { return nil }
        return url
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

/// The image web view's navigation delegate: applies its decisions and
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
        let decision = SandboxWebHost.imageNavigationDecision(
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
