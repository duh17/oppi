import UIKit
import WebKit

/// A thing's own page on its server, as a part of the app: what an item shows as when nothing of the app's
/// own can draw it (`ServerItemViewController`). The page tells what it is (`WebPageSaid`), and the app says
/// its title, its commands and its main button; the app tells it its look (`WebPageDress`).
///
/// - Each opening asks first whether the page may open where it is now (`clear`): its server is asked anew where
///   the thing lives, and the lock there is looked at. Nothing is signed for a place not looked at.
/// - Opening signs a challenge of the server's with this device's key (`APIClient.openWebPage`) for a
///   one-use link, which signs the web view in. Each opening, a Reload included, is a new web view over a new
///   data store in memory, which goes with it: no sign-in is shared, logged, restored, or written to disk,
///   and the device's own credentials never reach the page.
/// - The page moves from thing to thing inside the place it was opened in, and nowhere else: a link out of it
///   comes to the app (`oppi.open`), which looks at its locks as for a link in that server's chat. So another
///   place is another screen's page, never this web view again.
/// - The main frame stays on the server's origin (`WebOrigin`); a web link elsewhere goes to the
///   app's opener once the person confirms it (`WebLinkConfirm`). The paired certificate rule answers for that origin alone.
/// - Back, the button and the swipe from the very edge alike, goes through the page's own places first, then
///   out of the screen. Any other stroke inside the page is the page's (`ContentPopHold`).
/// - A cover hides the page until it says it is ready (`WebPageBridge`) and what it shows. One that hasn't
///   said that once `coverLimit` passes without any progress is an error with Retry.
/// - A page that lost its sign-in, or whose web process ended, is opened again once, at the thing it
///   last showed; again within `reopenInterval`, it says so, with Retry.
final class WebPageViewController: UIViewController {
    /// Where the page was opened first.
    let address: ServerPageAddress
    let connection: ServerConnection
    private let root: AppRootEnvironment
    private let coverLimit: Duration
    private let clear: (ServerPageAddress) async -> ThingHomeReading.Clearance

    private enum State: Equatable {
        case closed, loading, showing
        case failed(title: String, message: String)
    }

    /// The page's title or thing is another one now.
    var onMove: (@MainActor () -> Void)?
    /// The thing the page shows, or showed last.
    private(set) var thing: String
    /// The page's own word for it, once it said one.
    private(set) var shownTitle: String?

    /// Sends the thing to a chat, in the app's menu; nil where the server can't.
    var sendToChat: UIAction? {
        didSet {
            guard sendToChat !== oldValue, isViewLoaded else { return }
            menuDrawn = nil
            applyMenu()
        }
    }

    /// The chat that takes comments on text selected in the page, and the thing's name as their place; nil while there
    /// is none.
    var commentTarget: (@MainActor () -> ReviewCommentWKWebView.CommentTarget?)?

    static let reopenInterval: Duration = .seconds(60)

    private var state = State.closed { didSet { applyState() } }
    private(set) var webView: WKWebView?
    /// What the page now in the web view said last; nil before its first word.
    private(set) var said: WebPageSaid?
    private var isReady = false
    /// The look the page has.
    private var dressed: WebPageDress?
    private(set) var foot: PageFootView?
    private let backSwipe = WebPageBackSwipe()
    /// The bar shows `ownBackItem`.
    private var hasOwnBack = false
    private var footDrawn: AnyHashable?
    private var menuDrawn: [WebPageSaid.Command]?
    private var observations: [NSKeyValueObservation] = []
    private var origin: WebOrigin?
    private var trust: PinnedServerTrustDelegate?
    private var bridge = WebPageBridge()
    private var saidInsets: UIEdgeInsets?
    private var opening: Task<Void, Never>?
    private var limit: Task<Void, Never>?
    private var lastReopen: ContinuousClock.Instant?
    private let linkConfirm = WebLinkConfirm()
    private var contentPop = ContentPopHold()
    private(set) var pencil: WebPagePencil?
    private let stateView = UIContentUnavailableView(loadState: .loading(nil))

    init(title: String, address: ServerPageAddress, connection: ServerConnection, root: AppRootEnvironment, coverLimit: Duration = .seconds(15),
         clear: @escaping (ServerPageAddress) async -> ThingHomeReading.Clearance) {
        self.address = address
        thing = address.thing
        self.connection = connection
        self.root = root
        self.coverLimit = coverLimit
        self.clear = clear
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit { end() }

    // MARK: Screen

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "webPage.screen"
        stateView.accessibilityIdentifier = "webPage.state"
        stateView.frame = view.bounds
        stateView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(stateView)
        applyState()
        pinnedRouteNavigationItem.rightBarButtonItem = menuItem
        chatTab?.pageMayHaveChanged()
        pencil = WebPagePencil(on: self, isShowing: { [weak self] in self?.state == .showing }, send: { [weak self] in self?.send($0) })
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardCame), name: UIResponder.keyboardDidShowNotification, object: nil)
    }

    /// A field at the page's end comes into sight. The page makes itself shorter for the keyboard, so WebKit finds
    /// nothing covered, and would show the field only once something is typed.
    @objc private func keyboardCame() {
        guard state == .showing, viewIfLoaded?.window != nil else { return }
        webView?.evaluateJavaScript("""
        requestAnimationFrame(() => requestAnimationFrame(() => {
          const at = document.activeElement;
          if (at && at !== document.body) at.scrollIntoView({ block: "nearest" });
        })); 0
        """, completionHandler: nil)
    }

    private lazy var ownBackItem: UIBarButtonItem = {
        let item = UIBarButtonItem(
            title: String(localized: "Back"), image: UINavigationBarAppearance().backIndicatorImage,
            primaryAction: UIAction { [weak self] _ in self?.webView?.goToPreviousPlace() }
        )
        item.accessibilityLabel = String(localized: "Back")
        item.accessibilityIdentifier = "webPage.back"
        return item
    }()

    private lazy var menuItem: UIBarButtonItem = {
        let item = UIBarButtonItem(title: String(localized: "More"), image: .icon(.actionMore), menu: UIMenu())
        item.accessibilityIdentifier = "webPage.menu"
        return item
    }()

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        resume()
        contentPop.hold(navigationController)
        applyBack()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        contentPop.hold(nil)
        backSwipe.watch(webView, in: nil)
    }

    /// A parent that swaps this page out sends no appearance change.
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        guard parent == nil else { return }
        contentPop.hold(nil)
        backSwipe.watch(webView, in: nil)
    }

    override func updateProperties() {
        super.updateProperties()
        // Observation tracking re-runs this when the theme changes.
        view.backgroundColor = root.themeStore.backgroundColor
        // Whether only the pen draws may have changed in Settings meanwhile.
        _ = AppScenePhase.shared.isActive
        applyState()
        dress()
    }

    private func applyState() {
        webView?.accessibilityElementsHidden = state != .showing
        stateView.isHidden = state == .showing
        applyBack()
        applyMenu()
        applyFoot()
        orderAccessibility()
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

    /// The main button before the page, over whose end it lies, and a comment being written before both.
    private func orderAccessibility() {
        guard let view = viewIfLoaded else { return }
        let page: [UIView?] = state == .showing ? [foot, webView] : [stateView]
        view.accessibilityElements = view.subviews.filter { $0 is ReviewCommentInlineDraftView } + page.compactMap(\.self)
    }

    // MARK: What the app says for the page

    /// Back goes to the page's place before this one while there is one, and the edge swipe with it.
    private func applyBack() {
        let goesBack = state == .showing && webView?.previousPlace != nil
        let item = pinnedRouteNavigationItem
        // On a screen with nothing behind it there is no button to act anew; in a chat's tab the chat's Back does it.
        let isRoot = chatTab == nil && navigationController?.viewControllers.first.map { $0 === self || $0 === parent } == true
        if (goesBack && !isRoot) != (item.backAction != nil) {
            item.backAction = goesBack && !isRoot ? UIAction(title: "") { [weak self] _ in
                self?.webView?.goToPreviousPlace()
            } : nil
        }
        if (goesBack && isRoot) != hasOwnBack {
            hasOwnBack = goesBack && isRoot
            item.setLeadingItems([], back: hasOwnBack ? ownBackItem : nil)
        }
        chatTab?.pageMayHaveChanged()
        if viewIfLoaded?.window != nil { contentPop.hold(navigationController, edge: goesBack) }
        backSwipe.watch(webView, in: viewIfLoaded?.window == nil ? nil : navigationController)
    }

    /// Send to Chat, first for a page may have many, the page's commands, then Reload. Made anew only when they change: an open menu would close.
    private func applyMenu() {
        let commands = state == .showing ? said?.menu ?? [] : []
        guard commands != menuDrawn else { return }
        menuDrawn = commands
        let reload = UIAction(title: String(localized: "Reload"), image: .icon(.actionReload)) { [weak self] _ in self?.open() }
        reload.accessibilityIdentifier = "webPage.reload"
        let actions = commands.map { command in
            let action = UIAction(
                title: command.title, image: command.symbol.flatMap { UIImage(systemName: $0) },
                attributes: command.isDestructive ? .destructive : [], state: command.isOn == true ? .on : .off
            ) { [weak self] _ in self?.press(["kind": "oppi.run", "id": command.id]) }
            action.accessibilityIdentifier = "webPage.command"
            return action
        }
        let own = sendToChat.map { [$0] } ?? []
        menuItem.menu = UIMenu(children: actions.isEmpty ? own + [reload] : own + [UIMenu(options: .displayInline, children: actions), reload])
    }

    /// The page's main button, floating over its end. A press names the thing it was meant for.
    private func applyFoot() {
        let main = state == .showing ? said?.main : nil
        let next = AnyHashable([main, String(describing: root.themeStore.activeThemeID)])
        guard let foot, next != footDrawn else { return }
        footDrawn = next
        foot.show(main.map { title in
            PageButtonsView([PageButton(title: title, meaning: .main, identifier: "webPage.main") { [weak self] in
                guard let self, let said, said.main != nil else { return }
                press(["kind": "oppi.main", "thing": said.thing])
            }], on: .floating, width: view.bounds.width - PageFootView.margin * 2, isLarge: false)
        })
    }

    /// Has the page do what the person pressed in the app's part. The page gets the focus first, as from a tap in
    /// it: else a field it then puts the cursor in shows no keyboard, and takes no tap afterwards.
    private func press(_ message: [String: Any]) {
        webView?.becomeFirstResponder()
        send(message)
    }

    /// Hands the page the app's look, once it listens and whenever a value is another one.
    private func dress() {
        let look = WebPageDress(
            theme: root.themeStore.activeThemeID, traits: traitCollection,
            pencilOnly: WebPagePencil.isPencilOnly(on: traitCollection)
        )
        guard said != nil, look != dressed else { return }
        dressed = look
        send(look.message)
    }

    // MARK: Opening and closing

    /// Opens the page afresh, where it last was, as the person asked.
    func open() {
        linkConfirm.beginLoad()
        start()
    }

    /// Opens a page that was closed while nobody saw it.
    func resume() {
        if state == .closed { open() }
    }

    /// Opens the page afresh by itself, at most once per `reopenInterval`; else says why it ended. One nobody sees
    /// only closes: it opens as it comes back into sight, past the locks.
    private func reopen(orFail message: String, title: String? = nil) {
        guard viewIfLoaded?.window != nil else { return close() }
        let now = ContinuousClock.now
        if let lastReopen, now - lastReopen < Self.reopenInterval { return fail(message, title: title) }
        lastReopen = now
        start()
    }

    private func start() {
        close()
        state = .loading
        waitForProgress()
        opening = Task { [weak self, clear, address = address.at(thing)] in
            let clearance = await clear(address)
            guard !Task.isCancelled else { return }
            switch clearance {
            case .open: break
            // The screen says it.
            case .locked, .gone: self?.close(); return
            case .unreached: self?.fail(Self.unreached); return
            case .elsewhere: self?.fail(Self.notShown); return
            }
            guard let connection = self?.connection, let api = connection.apiClient, let signer = connection.webPageSigner else {
                self?.fail(Self.unreached)
                return
            }
            do {
                let link = try await api.openWebPage(address.path, as: signer)
                guard !Task.isCancelled, let self else { return }
                guard let origin = WebOrigin(api.baseURL), let url = origin.page(at: link) else {
                    return fail(String(localized: "The server answered with an address that isn\u{2019}t its own."))
                }
                load(url, origin: origin, api: api)
            } catch {
                guard !Task.isCancelled else { return }
                // The server refused this thing: Retry opens the page's first one.
                if error is APIError, let self { thing = self.address.thing }
                self?.fail(Self.words(for: error))
            }
        }
    }

    private static var unreached: String { String(localized: "Your computer can\u{2019}t be reached.") }
    private static var late: String { String(localized: "Your computer took too long to answer.") }
    private static var notShown: String { String(localized: "Your computer couldn\u{2019}t show this now.") }

    /// Why the server gave no link.
    static func words(for error: any Error) -> String {
        switch error {
        case is WebPageRefused:
            String(localized: "Your computer didn\u{2019}t accept this device\u{2019}s signature. Try again, or pair this device again.")
        case APIError.server(404, _), APIError.codedServer(404, _, _):
            String(localized: "Your computer doesn\u{2019}t show its pages on this device now.")
        case let error as URLError where error.code == .timedOut: late
        case is URLError: unreached
        default: error.localizedDescription
        }
    }

    /// Ends the page at once: its loading, its sockets, and its data store.
    func close() {
        end()
        (said, dressed, isReady) = (nil, nil, false)
        state = .closed
    }

    private func end() {
        opening?.cancel()
        limit?.cancel()
        linkConfirm.beginLoad(preserveRefusal: true)
        observations = []
        foot?.removeFromSuperview()
        (foot, footDrawn) = (nil, nil)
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
        let webView = ReviewCommentWKWebView(frame: view.bounds, configuration: configuration)
        webView.takeComments(inAnyFrameFor: { [weak self] in
            guard let self, state == .showing, viewIfLoaded?.window != nil else { return nil }
            return commentTarget?()
        })
        webView.accessibilityIdentifier = "webPage.webView"
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = false
        // Until the page draws, and under its end, no white.
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.underPageBackgroundColor = .clear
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
        let foot = PageFootView()
        foot.install(in: view, over: webView.scrollView)
        self.foot = foot
        observations = [
            webView.observe(\.url) { [weak self] _, _ in MainActor.assumeIsolated { self?.applyBack() } },
            webView.observe(\.estimatedProgress) { [weak self] _, _ in
                MainActor.assumeIsolated { if self?.state == .loading { self?.waitForProgress() } }
            },
        ]
        cover()
        webView.load(URLRequest(url: url))
    }

    private func fail(_ message: String, title: String? = nil) {
        close()
        state = .failed(title: title ?? String(localized: "Can\u{2019}t Open \(self.title ?? "")"), message: message)
    }

    /// Hides the page until it is ready again.
    private func cover() {
        isReady = false
        state = .loading
        waitForProgress()
    }

    /// Shows the page once it is ready and names what it shows. One that only listens has nothing to show yet.
    private func uncover() {
        guard isReady, said?.thing.isEmpty == false else { return }
        limit?.cancel()
        state = .showing
    }

    /// Gives what loads another `coverLimit`. Then a page that said what it shows is shown, ready or not; under
    /// any other there may be nothing but a blank one.
    private func waitForProgress() {
        limit?.cancel()
        limit = Task { [weak self, coverLimit] in
            try? await Task.sleep(for: coverLimit)
            guard !Task.isCancelled, let self else { return }
            if said?.thing.isEmpty == false {
                state = .showing
            } else {
                fail(said == nil ? Self.late : Self.notShown)
            }
        }
    }

    // MARK: Bridge

    /// The page starts below the bar and reaches the other edges.
    private var insets: UIEdgeInsets {
        var insets = webView?.safeAreaInsets ?? .zero
        insets.top = 0
        return insets
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        orderAccessibility()
        guard webView != nil, insets != saidInsets, let values = bridge.values(insets: insets) else { return }
        saidInsets = insets
        send(values)
    }

    private func greet() {
        cover()
        saidInsets = insets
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
            isReady = true
            uncover()
        case .bye:
            cover()
        case .page(let now):
            take(now)
        case .open(let link):
            open(link)
        case .signedOut(let number):
            if bridge.answersHello(number) { signInAgain() }
        }
    }

    /// What the page is now. It listens for the look from its first word on, and says that word again, empty,
    /// after each load of its own.
    private func take(_ now: WebPageSaid) {
        if now.thing.isEmpty { dressed = nil }
        let before = (thing, shownTitle)
        said = now
        if !now.title.isEmpty { shownTitle = now.title }
        if !now.thing.isEmpty { thing = now.thing }
        dress()
        applyState()
        uncover()
        if before != (thing, shownTitle) { onMove?() }
    }

    /// Follows a link of the page's as one tapped in a chat of its server's: that server alone, through every
    /// lock. A page nobody sees leads nowhere.
    private func open(_ link: PaneLink) {
        guard state == .showing, viewIfLoaded?.window != nil, let server = connection.currentServerId, link.server == server else { return }
        // The thing it shows was moved: this screen follows that by itself.
        if case .thing(thing) = link.route { return }
        root.opener.follow(AppOpenRequest(link: link, origin: .link, sourceServerID: server))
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
            // Retry opens the page's first thing, not the one that failed.
            thing = address.thing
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
        said = nil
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

    func webView(
        _ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }
}
