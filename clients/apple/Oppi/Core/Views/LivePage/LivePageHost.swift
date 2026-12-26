import UIKit
import WebKit

/// One running page: a web view whose own page, the shell, frames the embedded one.
///
/// - The page runs as it does in the reader (`SandboxWebHost`'s offline configuration): its own
///   `oppi-view://<uuid>/` origin, its folder's files, the pinned CDN copies, no network, nothing
///   of the app's. Here it is a sandboxed frame. The shell around it is ours, has no script, and
///   can frame that one origin alone, so the page can't lead its own frame anywhere else.
/// - What the page says (its height, that it is drawn) comes from a script of ours in a private
///   content world, which the page can neither see nor call.
/// - In a document (`Place.document`) the document scrolls and the page is tapped: the frame has no
///   scroller of its own, a touch the page would keep for itself still scrolls the document
///   (`touchScript`), and nothing zooms. Full screen the page has all of it.
///
/// It belongs to `LivePageCenter`, which decides when it runs; a view only shows `webView`.
@MainActor
final class LivePageHost: NSObject {
    enum Place { case document, fullScreen }

    enum Event: Equatable {
        /// The page is drawn for the first time.
        case drawn
        /// Its content is `content` tall in a box of `viewport`.
        case height(content: CGFloat, viewport: CGFloat)
        /// A view asks for this height, in the protocol's own way.
        case asked(CGFloat)
        /// Where the text field with the cursor stands in the box, from its top; nil: none has it any more.
        case field(top: CGFloat, bottom: CGFloat)
        case noField
        /// It never came, or its process ended.
        case ended
        /// It runs in circles and answers nothing any more.
        case stuck
    }

    let webView: WKWebView
    /// What it was started from (`LivePageContent.revision`).
    let revision: Int
    private(set) var isDrawn = false
    private(set) var place: Place = .document
    /// What the page says, to whoever shows it.
    var onEvent: ((Event) -> Void)?
    /// A view asks for the full screen, or back; whoever shows it answers whether it went.
    var onFullScreen: ((Bool) async -> Bool)?
    /// Puts words a view offers into the message field of the chat that shows it.
    var onDraft: ((String) -> Bool)?

    private let relay: Relay
    private let touchSwitch: String
    private let reach: McpAppReach
    private let bridge: McpAppBridge?
    /// The last touch in the web view, by UIKit's word: a page can't make one.
    private let touches = TouchWatch()
    private let linkConfirm = WebLinkConfirm()
    private var loading: Task<Void, Never>?
    /// Scrollers inside the page whose pan is off while it stands in a document.
    private let heldPans = NSHashTable<UIGestureRecognizer>.weakObjects()

    private static let world = WKContentWorld.world(name: "oppi.live-page")
    private static let handler = "livePage"
    /// How long a page may take to be drawn.
    private static let limit: Duration = .seconds(15)

    /// A page of an agent's.
    convenience init(content: LivePageContent, title: String) {
        let shell = SandboxWebHost.makeViewHost()
        let pages = SandboxWebSchemeHandler(
            pageSource: content.context.pageSource,
            entryRelativePath: content.context.entryRelativePath,
            entryHTMLOverride: content.html,
            framedBy: Self.origin(shell)
        )
        self.init(
            relay: Relay(shell: shell, pages: pages, host: pages.viewHost, entry: content.context.entryRelativePath, title: title),
            revision: content.revision, reach: .none, bridge: nil
        )
    }

    /// The view of an MCP server's tool: its page as it came, under a policy of the places it declared, and the
    /// protocol's bridge.
    convenience init(app html: String, reach: McpAppReach, bridge: McpAppBridge, title: String) {
        let shell = SandboxWebHost.makeViewHost()
        let page = McpAppPageHandler(html: html, policy: reach.contentSecurityPolicy(framedBy: Self.origin(shell)))
        self.init(
            relay: Relay(shell: shell, pages: page, host: page.viewHost, entry: McpAppPageHandler.entry, title: title),
            revision: html.hashValue, reach: reach, bridge: bridge
        )
    }

    private static func origin(_ host: String) -> String { "\(SandboxWebHost.viewScheme)://\(host)" }

    private init(relay: Relay, revision: Int, reach: McpAppReach, bridge: McpAppBridge?) {
        self.relay = relay
        self.revision = revision
        self.reach = reach
        self.bridge = bridge
        touchSwitch = "oppi-\(UUID().uuidString)"
        webView = SandboxWebHost.makeHostedDocumentWebView(schemeHandler: relay, reachesPlaces: !reach.isEmpty) { WKWebView(frame: $0, configuration: $1) }
        super.init()
        relay.owner = self
        let scripts = webView.configuration.userContentController
        scripts.add(relay, contentWorld: Self.world, name: Self.handler)
        scripts.addUserScript(WKUserScript(
            source: Self.touchScript(switch: touchSwitch), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page
        ))
        scripts.addUserScript(WKUserScript(
            source: Self.sizeScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Self.world
        ))
        if let bridge {
            scripts.addUserScript(WKUserScript(source: Self.bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.world))
            bridge.post = { [weak self] in self?.post($0) }
        }
        webView.addGestureRecognizer(touches)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // The shell never scrolls: in full screen the page's frame does.
        webView.scrollView.isScrollEnabled = false
    }

    /// Loads the page. Its web view must be in a window: a page out of sight draws nothing.
    func start() {
        guard loading == nil else { return }
        loading = Task { [weak self] in
            guard let controller = self?.webView.configuration.userContentController, let reach = self?.reach,
                  await SandboxWebHost.installReach(reach, in: controller), !Task.isCancelled,
                  let self else {
                if !Task.isCancelled { self?.onEvent?(.ended) }
                return
            }
            linkConfirm.beginLoad()
            webView.load(URLRequest(url: relay.shellURL, cachePolicy: .reloadIgnoringLocalCacheData))
            // The web process is the page's alone, so one that never stops can't hold up the app; but it would take the
            // chat's touches over it, and power.
            var waited = Duration.zero
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.beat)
                waited += Self.beat
                guard !Task.isCancelled else { return }
                if await !answers() { return stops() }
                if !isDrawn, waited >= Self.limit { onEvent?(.ended); return }
            }
        }
    }

    private static let beat: Duration = .seconds(3)
    private static let patience: Duration = .seconds(5)

    private func stops() {
        if !Task.isCancelled { onEvent?(.stuck) }
    }

    /// Whether the page's process still runs scripts. In the background it is the system that holds it.
    private func answers() async -> Bool {
        let answer = Answer()
        webView.callAsyncJavaScript("return 1", arguments: [:], in: relay.frame, in: Self.world) { _ in answer.came = true }
        let end = ContinuousClock.now + Self.patience
        while !answer.came, ContinuousClock.now < end, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
        return answer.came || Task.isCancelled || UIApplication.shared.applicationState != .active || webView.window == nil
    }

    private final class Answer { var came = false }

    /// Ends the page, its web process with it: at once, or for a view with a bridge after the moment it has to keep
    /// what it holds.
    func end() {
        loading?.cancel()
        onEvent = nil
        webView.removeFromSuperview()
        guard let bridge, isDrawn else { return close() }
        bridge.end()
        Task { [self] in
            try? await Task.sleep(for: .milliseconds(300))
            close()
        }
    }

    private func close() {
        relay.owner = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
    }

    // MARK: Bridge

    private func post(_ message: JSONValue) {
        guard let data = try? JSONEncoder().encode(message), let text = String(data: data, encoding: .utf8) else { return }
        // Its frame shows the view's own origin and can't be led elsewhere, so any origin is that one.
        webView.callAsyncJavaScript(
            "document.querySelector('iframe')?.contentWindow.postMessage(JSON.parse(text), '*')",
            arguments: ["text": text], in: nil, in: Self.world
        )
    }

    fileprivate func said(_ text: String, isActive: Bool) {
        // WebKit counts a script the app runs as the person's own act, so its word on that isn't enough; for VoiceOver,
        // whose tap is no touch, it is all there is.
        let isTouched = touches.isRecent || (isActive && UIAccessibility.isVoiceOverRunning)
        Task { [bridge] in await bridge?.heard(text, isTouched: isTouched) }
    }

    /// What the view posts to its parent, from its frame's window alone, as text and only so much of it.
    private static let bridgeScript = """
    (() => {
      let since = 0, count = 0;
      addEventListener("message", (event) => {
        const frame = document.querySelector("iframe");
        if (!frame || event.source !== frame.contentWindow) return;
        const now = Date.now();
        if (now - since > 1000) { since = now; count = 0; }
        if (++count > 200) return;
        let said;
        try { said = JSON.stringify(event.data); } catch { return; }
        if (typeof said !== "string" || said.length > 2097152) return;
        webkit.messageHandlers.livePage.postMessage({ said, active: navigator.userActivation?.isActive === true });
      });
    })();
    """

    /// Puts the running page into `container`, for `place`, without loading it again.
    func show(in container: UIView, at place: Place) {
        if webView.superview !== container {
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            webView.frame = container.bounds
            container.insertSubview(webView, at: 0)
        }
        guard place != self.place else { return }
        self.place = place
        applyPlace()
    }

    /// A picture of the page as it stands; none comes when it has none. Nobody waits for it: whoever did would keep the
    /// web view, and with it the process, of a page that never answers again.
    func still(_ done: @escaping @MainActor (UIImage) -> Void) {
        guard isDrawn, webView.window != nil, webView.bounds.width > 1, webView.bounds.height > 1 else { return }
        // As it is on the screen: with its next picture awaited, WebKit itself would keep the web view that long.
        let look = WKSnapshotConfiguration()
        look.afterScreenUpdates = false
        webView.takeSnapshot(with: look) { image, _ in
            if let image { done(image) }
        }
    }

    /// WebKit moves the web view's content for a field under the keyboard. In a document it is the document that moves.
    func settle() {
        if place == .document, webView.scrollView.contentOffset != .zero { webView.scrollView.contentOffset = .zero }
    }

    /// Before a touch in a document: a scroller inside the page leaves the drag to the document.
    func holdScrollers(under view: UIView?) {
        guard place == .document else { return }
        var current = view
        while let candidate = current, candidate !== webView {
            if let scroller = candidate as? UIScrollView, scroller !== webView.scrollView, scroller.panGestureRecognizer.isEnabled {
                scroller.panGestureRecognizer.isEnabled = false
                heldPans.add(scroller.panGestureRecognizer)
            }
            current = candidate.superview
        }
    }

    private func applyPlace() {
        if place == .fullScreen {
            for pan in heldPans.allObjects { pan.isEnabled = true }
            heldPans.removeAllObjects()
        }
        guard isDrawn, let frame = relay.frame else { return }
        webView.callAsyncJavaScript(
            "dispatchEvent(new CustomEvent(name, { detail: inDocument }))",
            arguments: ["name": touchSwitch, "inDocument": place == .document],
            in: frame, in: .page
        )
        webView.callAsyncJavaScript(
            "document.querySelector('iframe')?.setAttribute('scrolling', inDocument ? 'no' : 'auto')",
            arguments: ["inDocument": place == .document],
            in: nil, in: Self.world
        )
    }

    fileprivate func heard(_ message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if let field = body["field"] {
            guard let ends = field as? [Double], ends.count == 2, ends.allSatisfy(\.isFinite) else { return onEvent?(.noField) ?? () }
            onEvent?(.field(top: ends[0], bottom: ends[1]))
            return
        }
        guard let content = body["content"] as? Double,
              let viewport = body["viewport"] as? Double else { return }
        if !isDrawn {
            isDrawn = true
            applyPlace()
            onEvent?(.drawn)
        }
        onEvent?(.height(content: content, viewport: viewport))
    }

    /// Runs in the page before its own scripts. In a document, no touch is the page's alone: its
    /// `preventDefault` on one does nothing, and every element lets the document pan up and down.
    /// Taps, sideways drags and the page's own handlers work. The app switches it by an event whose
    /// name the page doesn't know; one that finds a way around only keeps its own box from scrolling.
    private static func touchScript(switch name: String) -> String {
        """
        (() => {
          if (self === top) return;
          let inDocument = true;
          const ours = document.createElement("style");
          ours.textContent = "*,*::before,*::after{touch-action:pan-y !important}html,body{overscroll-behavior:auto !important}";
          const apply = () => {
            if (inDocument && document.documentElement) ours.isConnected || document.documentElement.append(ours);
            else ours.remove();
          };
          const nothing = () => {};
          for (const type of ["touchstart", "touchmove"])
            addEventListener(type, (event) => {
              if (inDocument) Object.defineProperty(event, "preventDefault", { value: nothing });
            }, { capture: true, passive: true });
          addEventListener("\(name)", (event) => { event.stopImmediatePropagation(); inDocument = event.detail === true; apply(); }, true);
          addEventListener("DOMContentLoaded", apply);
          apply();
        })();
        """
    }

    /// Runs beside the page, unseen by it: says how tall its content is once it is drawn, and after
    /// each change. Content that reaches the box's end by itself (a full canvas) is as tall as the box.
    private static let sizeScript = """
    (() => {
      if (self === top || parent !== top) return;
      let said = "", timer;
      const tell = () => {
        timer = undefined;
        const root = document.documentElement;
        if (!root) return;
        const reaches = [0.2, 0.5, 0.8].some((x) => {
          const hit = document.elementFromPoint(innerWidth * x, innerHeight - 2);
          return hit && hit !== root && hit !== document.body;
        });
        let content = Math.ceil(root.getBoundingClientRect().height);
        if (root.scrollHeight > innerHeight + 1) content = Math.max(content, root.scrollHeight);
        else if (reaches) content = Math.max(content, innerHeight);
        const words = content + " " + innerHeight + " " + innerWidth;
        if (words === said) return;
        said = words;
        webkit.messageHandlers.livePage.postMessage({ content, viewport: innerHeight });
      };
      const later = () => { timer ??= setTimeout(tell, 120); };
      // A page that knows no dark look and paints no ground of its own gets the white one it was written for, as a
      // browser gives a frame, instead of dark words on the app's dark one.
      const dark = matchMedia("(prefers-color-scheme: dark)");
      let isOurs = false;
      const ground = () => {
        const root = document.documentElement, body = document.body;
        if (!root || !body) return;
        if (isOurs) root.style.removeProperty("background-color");
        isOurs = false;
        const isClear = (element) => {
          const style = getComputedStyle(element);
          return style.backgroundImage === "none" && (style.backgroundColor === "transparent" || /[,/]\\s*0\\)$/.test(style.backgroundColor));
        };
        if (!dark.matches || !isClear(root) || !isClear(body)) return;
        const parts = getComputedStyle(body).color.match(/^rgba?\\((\\d+), (\\d+), (\\d+)/);
        if (!parts || 0.3 * parts[1] + 0.6 * parts[2] + 0.1 * parts[3] > 90) return;
        root.style.setProperty("background-color", "#fff");
        isOurs = true;
      };
      // The field with the cursor, which the document brings into sight over the keyboard.
      const kinds = "input:not([type=button],[type=submit],[type=reset],[type=checkbox],[type=radio],[type=range],[type=color],[type=file],[type=image]),textarea,[contenteditable]";
      let field = "";
      const focused = () => {
        let element = document.activeElement;
        while (element?.shadowRoot?.activeElement) element = element.shadowRoot.activeElement;
        return element?.matches(kinds) ? element : null;
      };
      const tellField = () => {
        const place = focused()?.getBoundingClientRect();
        const words = place ? place.top + " " + place.bottom : "";
        if (words === field) return;
        field = words;
        webkit.messageHandlers.livePage.postMessage({ field: place ? [place.top, place.bottom] : null });
      };
      for (const type of ["focusin", "focusout", "input"]) addEventListener(type, () => requestAnimationFrame(tellField), true);
      // In full screen the keyboard makes the page shorter.
      addEventListener("resize", () => {
        const element = focused();
        if (element && element.getBoundingClientRect().bottom > innerHeight) element.scrollIntoView({ block: "nearest" });
      });
      const begin = () => requestAnimationFrame(() => requestAnimationFrame(() => {
        ground();
        tell();
        dark.addEventListener("change", ground);
        addEventListener("load", ground);
        const watch = new ResizeObserver(later);
        watch.observe(document.documentElement);
        if (document.body) {
          watch.observe(document.body);
          new MutationObserver(later).observe(document.body, { childList: true, subtree: true });
        }
        addEventListener("resize", later);
        addEventListener("load", later);
      }));
      if (document.readyState === "loading") addEventListener("DOMContentLoaded", begin, { once: true });
      else begin();
    })();
    """
}

// MARK: - Navigation

extension LivePageHost: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        let url = action.request.url
        // A new window has no frame yet: `createWebViewWith` decides.
        guard let frame = action.targetFrame else { return .allow }
        if frame.isMainFrame { return url == relay.shellURL ? .allow : .cancel }
        switch SandboxWebHost.hostedDocumentNavigationDecision(
            url: url, navigationType: action.navigationType, allowedViewHost: relay.host
        ) {
        case .allow: return .allow
        case .cancel: return .cancel
        case .openExternally(let url):
            Task { await open(url) }
            return .cancel
        }
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = SandboxWebHost.newWindowLink(for: action.request.url, navigationType: action.navigationType) { Task { await open(url) } }
        return nil
    }

    func webView(
        _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        .deny
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onEvent?(.ended)
    }

    /// Asks about `url`, which a page would like opened, once no finger was on it for a moment: a question that comes up
    /// under a second tap would be answered by it. The answer is whether the person opened it.
    @discardableResult
    func open(_ url: URL) async -> Bool {
        for _ in 0 ..< 50 where !touches.isQuiet { try? await Task.sleep(for: .milliseconds(100)) }
        guard touches.isQuiet, webView.window != nil, let screen = webView.nearestViewController else { return false }
        return await withCheckedContinuation { done in
            linkConfirm.ask(url, isWhole: true, from: screen, onRefuse: { done.resume(returning: false) }, onOpen: { [weak self] in
                done.resume(returning: true)
                guard let self else { return }
                AppRootEnvironment.near(webView)?.opener.follow(.webLink(url))
            })
        }
    }

    /// Where the view stands now, for its bridge.
    func surround(_ change: (inout McpAppBridge.Surroundings) -> Void) { bridge?.stand(change) }
}

// MARK: - What the web view keeps

/// Serves the shell and the page, and takes the page's messages. A web view keeps its handlers for
/// good, so they are this object, which knows its host only weakly.
@MainActor
private final class Relay: NSObject, WKURLSchemeHandler, WKScriptMessageHandler {
    weak var owner: LivePageHost?
    private let pages: any WKURLSchemeHandler
    /// The page's origin's.
    let host: String
    /// The page's own frame, once it spoke.
    private(set) var frame: WKFrameInfo?
    let shellURL: URL
    private let page: Data
    private let shellPolicy: String

    init(shell: String, pages: any WKURLSchemeHandler, host: String, entry: String, title: String) {
        guard let shellURL = URL(string: "\(SandboxWebHost.viewScheme)://\(shell)/"),
              let entryURL = SandboxWebHost.pageURL(viewHost: host, relativePath: entry) else {
            preconditionFailure("A page context's entry path is already confined")
        }
        self.pages = pages
        self.host = host
        self.shellURL = shellURL
        shellPolicy = [
            "default-src 'none'", "style-src 'unsafe-inline'", "frame-src \(SandboxWebHost.viewScheme)://\(host)",
            "frame-ancestors 'none'", "base-uri 'none'", "form-action 'none'",
        ].joined(separator: "; ")
        // The frame has no `allow-same-origin`: with an origin the page could reach into a frame it makes, whose first
        // document no script of ours ever ran in, and take WebRTC from there.
        page = Data("""
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <style>:root{color-scheme:light dark}html,body{margin:0;height:100%;overflow:hidden;background:transparent}
        iframe{display:block;width:100%;height:100%;border:0}</style></head>
        <body><iframe title="\(Self.escaped(title))" sandbox="allow-scripts allow-forms" scrolling="no" \
        referrerpolicy="no-referrer" src="\(Self.escaped(entryURL.absoluteString))"></iframe></body></html>
        """.utf8)
    }

    private static func escaped(_ text: String) -> String {
        [("&", "&amp;"), ("\"", "&quot;"), ("<", "&lt;"), (">", "&gt;")].reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    private func isShell(_ url: URL?) -> Bool {
        url?.scheme == shellURL.scheme && url?.host() == shellURL.host()
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, isShell(url) else { return pages.webView(webView, start: task) }
        let response = HTTPURLResponse(url: url, statusCode: url == shellURL ? 200 : 404, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": shellPolicy, "Cache-Control": "no-store",
            "X-DNS-Prefetch-Control": "off",
        ])
        guard let response else { return task.didFailWithError(URLError(.badServerResponse)) }
        task.didReceive(response)
        task.didReceive(url == shellURL ? page : Data())
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        if !isShell(task.request.url) { pages.webView(webView, stop: task) }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let owner, message.webView === owner.webView else { return }
        if message.frameInfo.isMainFrame {
            // The shell's own script, with what the view posted.
            guard let body = message.body as? [String: Any], let said = body["said"] as? String else { return }
            return owner.said(said, isActive: body["active"] as? Bool == true)
        }
        guard message.frameInfo.request.url?.scheme == SandboxWebHost.viewScheme, message.frameInfo.request.url?.host() == host else { return }
        frame = message.frameInfo
        owner.heard(message)
    }
}

/// Serves the page of an MCP server's tool, as it came, at its one address.
@MainActor
private final class McpAppPageHandler: NSObject, WKURLSchemeHandler {
    static let entry = "index.html"
    let viewHost = SandboxWebHost.makeViewHost()
    private let html: Data
    private let policy: String

    init(html: String, policy: String) {
        self.html = Data(html.utf8)
        self.policy = policy
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return task.didFailWithError(URLError(.badURL)) }
        let isPage = url.host() == viewHost && url.path() == "/page/\(Self.entry)"
        let response = HTTPURLResponse(url: url, statusCode: isPage ? 200 : 404, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": policy, "Cache-Control": "no-store",
            // Else a name alone, looked up, would carry words out.
            "X-DNS-Prefetch-Control": "off",
        ])
        guard let response else { return task.didFailWithError(URLError(.badServerResponse)) }
        task.didReceive(response)
        task.didReceive(isPage ? html : Data())
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// Sees when a finger, a pen or a pointer last touched the view, and takes nothing.
private final class TouchWatch: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private var last: ContinuousClock.Instant?
    /// The last time a finger came or went.
    private var moved: ContinuousClock.Instant?
    /// Long enough for what a tap sets off, too short for a page to save one up.
    var isRecent: Bool { last.map { ContinuousClock.now - $0 < .seconds(1) } ?? false }

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
        delegate = self
    }

    private var start = CGPoint.zero
    /// No finger for the time a second tap takes, and well more.
    var isQuiet: Bool { moved.map { ContinuousClock.now - $0 > .milliseconds(500) } ?? true }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        moved = .now
        if let touch = touches.first { start = touch.location(in: nil) }
    }
    /// A tap, not the end of a stroke that scrolled the chat.
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if let end = touches.first?.location(in: nil), hypot(end.x - start.x, end.y - start.y) < 12 { last = .now }
        moved = .now
        state = .failed
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        moved = .now
        state = .failed
    }
    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
