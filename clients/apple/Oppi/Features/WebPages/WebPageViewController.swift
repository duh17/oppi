import UIKit
import WebKit

/// One of a server's own web pages in a web view of its own: what an item shows as when nothing of the
/// app's own can draw it (`ServerItemViewController`).
///
/// - Opening asks the server for a one-use link (`POST /web-pages/open`), which signs the web view
///   in. Each opening, a Reload included, is a new web view over a new data store in memory, which
///   goes with it: no sign-in is shared, logged, restored, or written to disk, and the device's own
///   credentials never reach the page.
/// - The main frame stays on the server's origin (`WebOrigin`); a web link elsewhere goes to the
///   app's opener once the person confirms it (`WebLinkConfirm`). The paired certificate rule answers for that origin alone.
/// - A stroke inside the page is the page's: Back is the button, or a swipe from the very edge (`ContentPopHold`).
/// - A cover hides the page until it says it is ready (`WebPageBridge`), or `coverLimit` after it
///   started, for a page without the bridge.
/// - A page that lost its sign-in, or whose web process ended, is opened again once, at the place it
///   last named; again within `reopenInterval`, it says so, with Retry.
final class WebPageViewController: UIViewController {
    /// Where the page is on the server, as `POST /web-pages/open` takes it.
    let path: String
    let connection: ServerConnection
    private let root: AppRootEnvironment
    private let coverLimit: Duration

    private enum State: Equatable {
        case closed, loading, showing
        case failed(title: String, message: String)
    }

    private struct OpenRequest: Encodable { let path: String }
    private struct OpenResponse: Decodable { let url: String }

    static let reopenInterval: Duration = .seconds(60)

    private var state = State.closed { didSet { applyState() } }
    private(set) var webView: WKWebView?
    private var origin: WebOrigin?
    private var trust: PinnedServerTrustDelegate?
    private var bridge = WebPageBridge()
    private var opening: Task<Void, Never>?
    private var limit: Task<Void, Never>?
    private var lastReopen: ContinuousClock.Instant?
    private let linkConfirm = WebLinkConfirm()
    private var contentPop = ContentPopHold()
    private let stateView = UIContentUnavailableView(loadState: .loading(nil))

    init(title: String, path: String, connection: ServerConnection, root: AppRootEnvironment, coverLimit: Duration = .seconds(10)) {
        self.path = path
        self.connection = connection
        self.root = root
        self.coverLimit = coverLimit
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit { close() }

    // MARK: Screen

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "webPage.screen"
        stateView.accessibilityIdentifier = "webPage.state"
        stateView.frame = view.bounds
        stateView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(stateView)
        applyState()

        let reload = UIAction(title: String(localized: "Reload"), image: .icon(.actionReload)) { [weak self] _ in
            self?.open()
        }
        reload.accessibilityIdentifier = "webPage.reload"
        let menu = UIBarButtonItem(title: String(localized: "More"), image: .icon(.actionMore), menu: UIMenu(children: [reload]))
        menu.accessibilityIdentifier = "webPage.menu"
        pinnedRouteNavigationItem.rightBarButtonItem = menu
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        if state == .closed { open() }
        contentPop.hold(navigationController)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        contentPop.hold(nil)
    }

    /// A parent that swaps this page out sends no appearance change.
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil { contentPop.hold(nil) }
    }

    override func updateProperties() {
        super.updateProperties()
        // Observation tracking re-runs this when the theme changes.
        view.backgroundColor = root.themeStore.backgroundColor
        applyState()
    }

    private func applyState() {
        webView?.accessibilityElementsHidden = state != .showing
        stateView.isHidden = state == .showing
        let shown: LoadState
        switch state {
        case .showing: return stateView.accessibilityValue = "page"
        case .closed, .loading:
            stateView.accessibilityValue = "loading"
            shown = .loading(String(localized: "Loading…"))
        case .failed(let title, let message):
            stateView.accessibilityValue = "failed"
            shown = .failed(title: title, message: message, retry: RetryAction { [weak self] in self?.open() })
        }
        stateView.configuration = UIContentUnavailableConfiguration.loadState(
            shown, palette: root.themeStore.activeThemeID.palette, background: root.themeStore.backgroundColor
        )
    }

    // MARK: Opening and closing

    /// Opens the page afresh, where it last was, as the person asked.
    func open() {
        linkConfirm.beginLoad()
        start()
    }

    /// Opens the page afresh by itself, at most once per `reopenInterval`; else says why it ended.
    private func reopen(orFail message: String, title: String? = nil) {
        let now = ContinuousClock.now
        if let lastReopen, now - lastReopen < Self.reopenInterval { return fail(message, title: title) }
        lastReopen = now
        start()
    }

    private func start() {
        close()
        state = .loading
        opening = Task { [weak self, path = bridge.route ?? path] in
            guard let api = self?.connection.apiClient else {
                self?.fail(String(localized: "The server isn\u{2019}t connected."))
                return
            }
            do {
                let link = try await api.post("/web-pages/open", body: OpenRequest(path: path), as: OpenResponse.self)
                guard !Task.isCancelled, let self else { return }
                guard let origin = WebOrigin(api.baseURL), let url = origin.page(at: link.url) else {
                    return fail(String(localized: "The server answered with an address that isn\u{2019}t its own."))
                }
                load(url, origin: origin, api: api)
            } catch {
                guard !Task.isCancelled else { return }
                // The server refused this place: Retry opens the page's first one.
                if error is APIError { self?.bridge.route = nil }
                self?.fail(error.localizedDescription)
            }
        }
    }

    /// Ends the page at once: its loading, its sockets, and its data store.
    func close() {
        opening?.cancel()
        limit?.cancel()
        linkConfirm.beginLoad(preserveRefusal: true)
        state = .closed
        guard let webView else { return }
        self.webView = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.removeFromSuperview()
    }

    private func load(_ url: URL, origin: WebOrigin, api: APIClient) {
        self.origin = origin
        trust = PinnedServerTrustDelegate(
            pinnedLeafFingerprint: api.tlsCertFingerprint, expectedServerName: api.environment.tlsServerName
        )
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // The in-app tunnel the server is reached through, if any.
        configuration.websiteDataStore.proxyConfigurations = api.sessionConfiguration.proxyConfigurations
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(MessageHandler(owner: self), name: WebPageBridge.handler)
        let webView = WKWebView(frame: view.bounds, configuration: configuration)
        webView.accessibilityIdentifier = "webPage.webView"
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = false
        // The page keeps out of the safe area itself, by the bridge's insets or `env()`.
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(webView, belowSubview: stateView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        self.webView = webView
        cover()
        webView.load(URLRequest(url: url))
    }

    private func fail(_ message: String, title: String? = nil) {
        close()
        state = .failed(title: title ?? String(localized: "Can\u{2019}t Open \(self.title ?? "")"), message: message)
    }

    /// Hides the page until its `ready`, or for `coverLimit`.
    private func cover() {
        state = .loading
        limit?.cancel()
        limit = Task { [weak self, coverLimit] in
            try? await Task.sleep(for: coverLimit)
            guard !Task.isCancelled, let self, let webView else { return }
            // Nothing arrived at all: there is no page to show.
            if webView.backForwardList.currentItem == nil { return fail(String(localized: "The server took too long to answer.")) }
            state = .showing
        }
    }

    // MARK: Bridge

    /// The page starts below the bar and reaches the other edges.
    private var insets: UIEdgeInsets {
        UIEdgeInsets(top: 0, left: view.safeAreaInsets.left, bottom: view.safeAreaInsets.bottom, right: view.safeAreaInsets.right)
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        if webView != nil, let values = bridge.values(insets: insets) { send(values) }
    }

    private func greet() {
        cover()
        send(bridge.hello(insets: insets))
    }

    private func send(_ message: [String: Any]) {
        webView?.callAsyncJavaScript(WebPageBridge.dispatch, arguments: ["message": message], in: nil, in: .page)
    }

    /// Takes the bridge's messages from the page's own main frame only.
    func receive(_ body: Any, from sender: WebOrigin?, isMainFrame: Bool) {
        guard webView != nil, isMainFrame, let origin, sender == origin, let message = WebPageBridge.read(body) else { return }
        switch message {
        case .hello:
            greet()
        case .ready(let number):
            guard bridge.answersHello(number) else { return }
            limit?.cancel()
            state = .showing
        case .bye:
            cover()
        case .route(let key):
            bridge.route = key
        case .signedOut(let number):
            if bridge.answersHello(number) { signInAgain() }
        }
    }

    private func signInAgain() {
        reopen(orFail: String(localized: "The server didn\u{2019}t keep this page signed in."), title: String(localized: "Signed Out"))
    }

    /// The user content controller keeps its handler, so it holds this instead of the screen.
    private final class MessageHandler: NSObject, WKScriptMessageHandler {
        weak var owner: WebPageViewController?

        init(owner: WebPageViewController) { self.owner = owner }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let owner, message.webView === owner.webView else { return }
            owner.receive(message.body, from: WebOrigin(message.frameInfo.securityOrigin), isMainFrame: message.frameInfo.isMainFrame)
        }
    }
}

// MARK: - Navigation

extension WebPageViewController: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard let trust, origin?.covers(challenge.protectionSpace) == true else { return (.performDefaultHandling, nil) }
        return await withCheckedContinuation { continuation in
            trust.handleChallenge(challenge) { continuation.resume(returning: ($0, $1)) }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        if action.shouldPerformDownload {
            refuseFile()
            return .cancel
        }
        // A new window has no frame yet: `createWebViewWith` decides.
        guard let frame = action.targetFrame else { return .allow }
        let url = action.request.url
        guard frame.isMainFrame else {
            return ["http", "https", "about", "data", "blob"].contains(url?.scheme?.lowercased()) ? .allow : .cancel
        }
        return follow(url, isLink: action.navigationType == .linkActivated) ? .allow : .cancel
    }

    /// Whether the main frame may load `url`; a web link elsewhere asks to open through the app.
    private func follow(_ url: URL?, isLink: Bool) -> Bool {
        switch origin?.navigation(to: url, isLink: isLink) ?? .refuse {
        case .load: return true
        case .askToOpen(let url):
            linkConfirm.ask(url, from: self) { [root] in root.opener.follow(.webLink(url)) }
            return false
        case .refuse: return false
        }
    }

    /// A `target=_blank` link or `window.open`: the main frame's own loads here, never a subframe's.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if follow(action.request.url, isLink: true), action.sourceFrame.isMainFrame { webView.load(action.request) }
        return nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.isForMainFrame else { return .allow }
        let status = (response.response as? HTTPURLResponse)?.statusCode ?? 200
        if status == 401 || status == 403 {
            signInAgain()
            return .cancel
        }
        if status >= 400 {
            // Retry opens the page's first place, not the one that failed.
            bridge.route = nil
            fail(String(localized: "The server answered with error \(status)."))
            return .cancel
        }
        guard response.canShowMIMEType else {
            refuseFile()
            return .cancel
        }
        return .allow
    }

    private func refuseFile() {
        errorAlerts.show(
            title: String(localized: "Can\u{2019}t Show This File"),
            message: String(localized: "Oppi can\u{2019}t download files from this page.")
        )
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
        greet()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: any Error) {
        failed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: any Error) {
        failed(error)
    }

    private func failed(_ error: any Error) {
        let error = error as NSError
        // WebKit's 102: a load this screen's own policy stopped.
        if error.domain == "WebKitErrorDomain", error.code == 102 { return }
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled {
            // A refused certificate arrives as a cancel too.
            guard trust?.rejectionCount ?? 0 > 0 else { return }
            return fail(PinnedServerTrustDelegate.rejectionMessage)
        }
        fail(error.localizedDescription)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        reopen(orFail: String(localized: "The page stopped working."))
    }

    func webView(
        _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        .deny
    }
}
