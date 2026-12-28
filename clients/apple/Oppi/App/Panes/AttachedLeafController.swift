import UIKit
import WebKit

/// A screen's attached leaf: the panel it shows beside itself in its pane
/// host's companion slot, like an iPadOS inspector (the chat's Files, Git,
/// Outline, Context, Share and readers; a commit's diff; a review's file
/// list). An invisible child of the screen that asked for it: the screen
/// calls `show` with the panel (nil hides it), and presents the same panel
/// as a sheet instead where `opensBeside` is false (compact width, or no
/// host). A new panel id with the leaf already open replaces its content
/// without re-running the open transition; nil, from nothing, and from
/// something each animate. The panel is one UIKit screen at the root of the
/// leaf's own navigation controller.
///
/// It mounts while its screen is in the window, so a page pushed above the
/// screen, or a full-screen modal over it, parks the leaf
/// (`PaneHostController.parkCompanion`), and the leaf's own pushed pages
/// survive until the screen returns. The leaf keeps its panel's own
/// full-or-beside state across that park (`fillsWindowWhenParked`), so two
/// screens on one stack each come back to their own panel as they left it. A
/// memory warning while parked drops the leaf's screens; it is rebuilt from
/// the panel, in that state, when the screen returns.
final class AttachedLeafController: UIViewController {
    struct Panel {
        let id: AnyHashable
        /// The screen and what the panel shows beside it, which decide its
        /// widths (`PaneReadingWidth`) and the share its divider remembers.
        let pairing: PanePairing
        /// The panel's link, when it has one, so the window can restore it.
        var route: PaneStackEntry? = nil
        /// Builds the panel's UIKit screen when the leaf installs it.
        let makeScreen: () -> UIViewController

        @MainActor var widths: PaneCompanionWidths { PaneReadingWidth.widths(for: pairing.role) }
    }

    /// The divider was dragged or flung past the close threshold, same as
    /// the panel's own Close or Done. The owner closes the same way that
    /// control does, so the model stays the single source of truth and this
    /// leaf never reopens itself on the next update pass.
    var onDismissRequested: (() -> Void)?

    /// How many hidden panels stay built; more do only while somebody writes in them. With 0 none is kept, and those
    /// kept before go, but for their words.
    var keepLimit = 0 {
        didSet { if keepLimit < oldValue { pruneKept() } }
    }
    /// Whether a panel may cover its screen's content, below that screen's navigation bar.
    var coversBelowBar = false {
        didSet { if coversBelowBar != oldValue, isMounted { host?.companionCoverRuleChanged() } }
    }
    /// The page in front of the installed panel says something else of itself (`page(of:)`), or another panel came.
    var onPageChange: (() -> Void)?
    /// The … that lists the pages' buttons.
    var menuAnchor: (() -> (any UIPopoverPresentationControllerSourceItem)?)?
    /// Called on the next main-queue turn after `isUnderBar` changed.
    var onPlacementChanged: (() -> Void)?
    /// A 44 pt row above the panel.
    var header: UIView? {
        didSet { updateHeader() }
    }
    /// An edge swipe from the left while under the bar, at the panel's first screen.
    var onBackRequested: (() -> Void)?
    /// Asks before a page goes back with words on it; what it is given goes back.
    var onLeaveWords: ((@escaping () -> Void) -> Void)?

    private weak var owningScreen: UIViewController?
    private var root: AppRootEnvironment?
    /// The panel the screen asked for last; installed once any panel being
    /// removed is gone.
    private var requested: Panel?
    /// The panel the leaf shows, mounted, parked, or dropped by a memory
    /// warning (then `container` is nil until the screen returns).
    private var installed: Installed?

    /// What the leaf keeps of the panel it shows, for the host.
    private struct Installed {
        let id: AnyHashable
        var widths: PaneCompanionWidths
        let pairing: String
        let route: PaneStackEntry?

        @MainActor init(_ panel: Panel) {
            id = panel.id
            widths = panel.widths
            pairing = panel.pairing.key
            route = panel.route
        }
    }
    private var container: RouterNavigationController?
    private weak var headerHost: RouterNavigationController?
    private weak var attachedHeader: UIView?
    private var headerConstraints: [NSLayoutConstraint] = []
    private var backSwipe: PanelBackSwipe?
    /// What `onPlacementChanged` said last, and whether it is about to speak.
    private var toldUnderBar = false
    private var isTellingPlacement = false
    private struct KeptPanel {
        let id: AnyHashable
        let container: RouterNavigationController
    }
    /// Hidden panels still built, oldest first.
    private var kept: [KeptPanel] = []
    /// The installed panel `forget(_:)` said to drop when it leaves.
    private var forgottenInstalledID: AnyHashable?
    /// The host the leaf is mounted or parked in.
    private weak var host: PaneHostController?
    private var isMounted = false
    private var isOnScreen = false
    /// Whether the panel filled the window by the person's choice when its
    /// screen left it, so that screen comes back to the panel as it left it.
    /// The host records it as it parks the panel; each leaf keeps its own, so
    /// two screens on one stack each return their own panel's state.
    var fillsWindowWhenParked = false
    /// True while a removed panel waits for its search to end and slide out.
    private var isRemoving = false
    /// Work waiting for the panel being removed to be gone (`whenClosed`).
    private var closedWaiters: [() -> Void] = []
    /// True while a panel waits for the search of the one it replaces to end, and the work waiting for it (`whenSwapped`).
    private var isSwapping = false
    private var swappedWaiters: [() -> Void] = []
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?

    init(screen: UIViewController) {
        owningScreen = screen
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let memoryWarningObserver { NotificationCenter.default.removeObserver(memoryWarningObserver) }
    }

    override func loadView() {
        // Never drawn: the panel shows in the host. Hidden, so a walk of the
        // screens in front (`FrontScreens`) takes the screen, not this.
        let view = UIView(frame: .zero)
        view.isHidden = true
        view.isUserInteractionEnabled = false
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // "queue: .main" so a memory warning posted from any thread runs this
        // screen's main-actor work on the main thread instead of trapping.
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.memoryWarning() }
        }
    }

    /// Whether a panel opens beside the screen: a wide screen in a pane
    /// host's primary leaf, or a screen whose panel may cover below the bar.
    /// Elsewhere (compact width, a sheet, a screen inside a companion) the
    /// screen presents it as a sheet.
    var opensBeside: Bool {
        guard let owningScreen else { return false }
        return (AdaptiveWidth.isWide(owningScreen.traitCollection) || coversBelowBar)
            && PaneHostController.hosting(owningScreen) != nil
    }

    /// Mounted, and drawn under the bar.
    var isUnderBar: Bool {
        guard isMounted, let container else { return false }
        return host?.companionIsUnderBar(container) ?? false
    }

    /// True while a panel swaps or closes on a later turn, so the screen's
    /// title or placement is not final yet.
    var isSettling: Bool { isSwapping || isRemoving }

    /// Whether a panel of `widths` would open under the bar now.
    func opensUnderBar(_ widths: PaneCompanionWidths) -> Bool {
        guard coversBelowBar, let owningScreen, let host = PaneHostController.hosting(owningScreen) else { return false }
        return host.wouldCover(widths)
    }

    /// Tells the screen when `isUnderBar` is no longer what it heard: after a layout pass, and as the panel leaves.
    func placementMayHaveChanged() {
        guard isUnderBar != toldUnderBar, !isTellingPlacement else { return }
        isTellingPlacement = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            isTellingPlacement = false
            // Also when it is back as it was: the screen may have looked in between.
            toldUnderBar = isUnderBar
            onPlacementChanged?()
        }
    }

    /// The leaf's view lies at its screen's top, so it hears when the bar there moves (a strip comes in above). The
    /// screen lays out inside the host's pass, so the panel follows in the next one.
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        guard isUnderBar else { return }
        DispatchQueue.main.async { [weak self] in self?.host?.view.setNeedsLayout() }
    }

    /// The screen's top safe-area edge, in `view`.
    func barBottom(in view: UIView) -> CGFloat? {
        guard let owningScreen, let screenView = owningScreen.viewIfLoaded else { return nil }
        let top = screenView.safeAreaLayoutGuide.layoutFrame.minY
        return screenView.convert(CGPoint(x: screenView.bounds.minX, y: top), to: view).y
    }

    /// The panel's own swipe back from anywhere on a page.
    var contentPop: UIGestureRecognizer? { container?.interactiveContentPopGestureRecognizer }

    /// Whether an edge swipe that ended here asks to go back.
    func shouldRequestBack(state: UIGestureRecognizer.State, translationX: CGFloat, velocityX: CGFloat) -> Bool {
        guard state == .ended, isUnderBar || frontScreen !== rootScreen else { return false }
        return translationX > 60 || velocityX > 300
    }

    /// Keeps the header above the navigation bar of the panel beside the screen. Under the bar, and with no panel,
    /// it is in no view.
    func updateHeader() {
        let target = header == nil || !isMounted || isUnderBar ? nil : container
        if let host = headerHost, host !== target || attachedHeader !== header {
            detachHeader(from: host)
        }
        guard let header, let target else { return }
        if headerHost === target, header.superview === target.view, headerConstraints.count == 4 { return }
        target.additionalSafeAreaInsets.top = 44
        header.translatesAutoresizingMaskIntoConstraints = false
        target.view.addSubview(header)
        let constraints = [
            header.leadingAnchor.constraint(equalTo: target.view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: target.view.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 44),
            header.bottomAnchor.constraint(equalTo: target.view.safeAreaLayoutGuide.topAnchor),
        ]
        NSLayoutConstraint.activate(constraints)
        headerConstraints = constraints
        headerHost = target
        attachedHeader = header
    }

    private func detachHeader(from container: RouterNavigationController) {
        if !headerConstraints.isEmpty {
            NSLayoutConstraint.deactivate(headerConstraints)
            headerConstraints = []
        }
        attachedHeader?.removeFromSuperview()
        attachedHeader = nil
        headerHost = nil
        container.additionalSafeAreaInsets.top = 0
    }

    /// The screen in front inside the open panel, for the commands that ask
    /// what the panel shows.
    var frontScreen: UIViewController? { isMounted ? container?.topViewController : nil }

    /// The installed panel's first screen.
    var rootScreen: UIViewController? { container?.viewControllers.first }

    /// The page in front of the panel `id` in a chat's tab, once that is the installed one.
    func page(of id: AnyHashable) -> ChatTabPage? {
        guard installed?.id == id, let container, container.isChatTab else { return nil }
        return container.page
    }

    /// Goes one step back inside the open tab. False where its first page stands at its first place. A tap while a
    /// page still slides is taken and does nothing, as on a bar's own Back.
    func stepBack() -> Bool {
        guard isMounted, let container, container.isChatTab else { return false }
        guard container.transitionCoordinator == nil else { return true }
        switch container.page.step {
        case nil: return false
        case .search(let search)?: Router.endSearch(search)
        case .rowSearch(let row)?: row.endRowSearch()
        case .place(let action)?: action.performWithSender(nil, target: nil)
        case .page? where asksBeforeLeaving(container): break
        case .page?: container.popViewController(animated: true)
        }
        return true
    }

    /// Whether the page in front holds words. Then it asks, and goes back once they may go. A panel's first page goes
    /// with its tab, which asks itself.
    private func asksBeforeLeaving(_ container: UINavigationController) -> Bool {
        guard container.viewControllers.count > 1, let page = container.topViewController,
              Router.losesWords(page), let onLeaveWords else { return false }
        onLeaveWords { [weak container, weak page] in
            guard let container, let page, container.topViewController === page, Router.discardWork(on: [page]) else { return }
            container.popViewController(animated: true)
        }
        return true
    }

    /// Hidden panels still built, oldest first.
    var keptIDs: [AnyHashable] { kept.map(\.id) }

    /// The shown panel and the hidden ones still built.
    private var built: [KeptPanel] {
        guard let installed, let container else { return kept }
        return [KeptPanel(id: installed.id, container: container)] + kept
    }

    /// The shown and the kept panels somebody writes in.
    var workIDs: Set<AnyHashable> { Set(built.filter { Router.holdsWork($0.container) }.map(\.id)) }

    /// Those of them that would lose words by closing.
    var wordIDs: Set<AnyHashable> { Set(built.filter { Router.losesWords($0.container) }.map(\.id)) }

    /// Whether somebody writes or draws in the panel, shown or parked, or in a hidden panel still built.
    var holdsWork: Bool {
        container.map { Router.holdsWork($0) } == true || kept.contains { Router.holdsWork($0.container) }
    }

    /// Drops what the pages of `ids` keep of their unsaved work (`Router.discardWork`). Where one can't now, nothing is
    /// dropped and its panel is given back.
    func discardWork(in ids: Set<AnyHashable>) -> AnyHashable? {
        let panels = built.filter { ids.contains($0.id) }
        if let busy = panels.first(where: { !Router.mayDiscardWork(on: $0.container) }) { return busy.id }
        Router.discardWork(on: panels.map(\.container))
        return nil
    }

    /// Drops a kept panel now; called for the installed one, it is not kept when it leaves.
    func forget(_ id: AnyHashable) {
        kept.removeAll { $0.id == id }
        if installed?.id == id { forgottenInstalledID = id }
    }

    /// Whether the open panel fills the window by the person's choice, its
    /// screen collapsed to the strip at the leading edge; nil while it is
    /// not mounted beside its screen or has no room beside it (then it is
    /// full already, and can only close).
    var fillsWindow: Bool? {
        guard isMounted, let container else { return nil }
        return host?.companionFillsWindow(container)
    }

    /// Fills the window with the panel, or gives its screen its room back,
    /// as the divider's drag and its strip's tap do.
    func setFillsWindow(_ fills: Bool) {
        guard isMounted, let container else { return }
        host?.setCompanion(container, fillsWindow: fills)
    }

    func show(_ panel: Panel?, root: AppRootEnvironment?) {
        guard let panel, let root else {
            requested = nil
            removePanel()
            return
        }
        self.root = root
        requested = panel
        if let installed, installed.id == panel.id, !isRemoving {
            // Already open on this id: a content-only refresh (new widths
            // from the same screen) never replays the open transition.
            self.installed?.widths = panel.widths
            forgottenInstalledID = nil
            if let container { host?.updateCompanionWidths(container, panel.widths) }
            return
        }
        if installed != nil, !isRemoving {
            // A different panel while the leaf is open: swap the screen in
            // place, so the leaf does not close and reopen for a second
            // reflow. The full state stays; the width stays within a pairing
            // (`PaneHostController.replaceCompanion`).
            swapPanel(panel)
            return
        }
        removePanel()
    }

    /// Runs `body` once no panel is mounted: now when none is, otherwise
    /// after the one being removed has slid out and left the host. Close
    /// the panel (`show(nil, root:)`) first. A push onto the screen's stack
    /// waits for this: the close animates the host's layout, which under a
    /// running push transition left the screen's view out of the window
    /// after Back.
    func whenClosed(_ body: @escaping () -> Void) {
        guard installed != nil || isRemoving else {
            body()
            return
        }
        closedWaiters.append(body)
    }

    /// Runs `body` once a panel shown in place of another (`show`) stands there: now, unless the other's search is
    /// still ending.
    func whenSwapped(_ body: @escaping () -> Void) {
        if isSwapping { swappedWaiters.append(body) } else { body() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        screenCame()
    }

    /// Tells the leaf its screen is on screen again after it was held away (`ChatRouteViewController`), without
    /// waiting for appearance, which a chat held under a lock and put back never hears. Repeated calls are harmless.
    func screenCame() {
        isOnScreen = true
        attach(opening: false)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        screenLeft()
    }

    /// The screen goes away; `ChatRouteViewController` says so itself. Repeated calls are harmless.
    func screenLeft() {
        isOnScreen = false
        guard isMounted, let container, let host else { return }
        isMounted = false
        host.parkCompanion(container)
        placementMayHaveChanged()
    }

    override func updateProperties() {
        super.updateProperties()
        // Observation tracking re-runs this when the theme store changes.
        guard let themeStore = root?.themeStore else { return }
        container?.view.backgroundColor = themeStore.backgroundColor
    }

    /// The host's divider asked to close (`onDismissRequested`).
    func dividerRequestedClose() {
        onDismissRequested?()
    }

    private func makeContainer(_ panel: Panel) -> RouterNavigationController {
        let container = RouterNavigationController(rootViewController: panel.makeScreen())
        container.isChatTab = (owningScreen as? ChatViewController)?.usesTabs == true
        container.menuAnchor = { [weak self] in self?.menuAnchor?() }
        container.asksBeforeLeaving = { [weak self, weak container] in
            container.map { self?.asksBeforeLeaving($0) == true } ?? false
        }
        container.onPageChange = { [weak self, weak container] in
            guard let self, self.container === container else { return }
            onPageChange?()
        }
        if container.isChatTab { container.view.addGestureRecognizer(SidewaysDragRecognizer()) }
        let themeStore = root?.themeStore
        container.interfaceStyle = { themeStore?.userInterfaceStyle ?? .unspecified }
        // The leaf lays out compact, as an inspector or a split view's side
        // column does. In a regular-width window an inset grouped list
        // (Context) misplaced and clipped its rows.
        container.traitOverrides.horizontalSizeClass = .compact
        container.view.backgroundColor = themeStore?.backgroundColor
        if coversBelowBar {
            let swipe = backSwipe ?? PanelBackSwipe(leaf: self)
            backSwipe = swipe
            swipe.watch(container)
        }
        return container
    }

    private func installRequestedPanel() {
        guard let panel = requested, root != nil, installed == nil else { return }
        installed = Installed(panel)
        forgottenInstalledID = nil
        container = takeKept(panel.id) ?? makeContainer(panel)
        setNeedsUpdateProperties()
        attach(opening: true)
    }

    /// Mounts the leaf in the screen's host while the screen is on screen.
    /// A leaf dropped by a memory warning is rebuilt from its panel here.
    private func attach(opening: Bool) {
        guard isOnScreen, !isMounted, !isRemoving, let installed,
              let owningScreen, let host = PaneHostController.hosting(owningScreen) else { return }
        if container == nil, let requested { container = makeContainer(requested) }
        guard let container else { return }
        self.host = host
        isMounted = true
        host.mountCompanion(
            container, widths: installed.widths, pairing: installed.pairing, route: installed.route, owner: self, opening: opening
        )
        container.pageMayHaveChanged()
        onPageChange?()
    }

    private func swapPanel(_ panel: Panel) {
        let swap = { [weak self] in
            guard let self else { return }
            let old = self.container
            let keeping = self.keepsInstalled
            let new = self.takeKept(panel.id) ?? self.makeContainer(panel)
            if keeping { self.keepInstalled() }
            self.installed = Installed(panel)
            self.forgottenInstalledID = nil
            self.container = new
            if let old, self.isMounted, let host = self.host {
                host.replaceCompanion(
                    old, with: new, widths: panel.widths, pairing: panel.pairing.key, route: panel.route, keeping: keeping
                )
            } else if let old {
                self.host?.releaseParked(old)
            }
            self.setNeedsUpdateProperties()
            new.pageMayHaveChanged()
            self.onPageChange?()
            self.isSwapping = false
            let waiters = self.swappedWaiters
            self.swappedWaiters = []
            for waiter in waiters { waiter() }
        }
        guard let container else {
            swap()
            return
        }
        isSwapping = true
        Router.endSearch(in: container, then: swap)
    }

    /// Removes the current panel, then installs the requested one. A panel
    /// removed under an active search left its bar over the chat, as a
    /// dismissed modal did (`Router.dismiss`), so the panel stays until the
    /// search has ended; ending a presented search completes later.
    private func removePanel() {
        guard !isRemoving else { return }
        guard installed != nil else {
            installRequestedPanel()
            return
        }
        isRemoving = true
        // Holds `self` until the panel is gone: a dismantled screen must
        // still take its leaf off the host.
        let finish = { [self] in
            if self.keepsInstalled { self.keepInstalled() }
            self.container = nil
            self.installed = nil
            self.forgottenInstalledID = nil
            self.isMounted = false
            self.host = nil
            self.isRemoving = false
            self.updateHeader()
            self.placementMayHaveChanged()
            let waiters = self.closedWaiters
            self.closedWaiters = []
            for waiter in waiters { waiter() }
            self.installRequestedPanel()
        }
        guard let container else {
            finish()
            return
        }
        Router.endSearch(in: container) { [self] in
            if self.isMounted, let host = self.host {
                host.closeCompanion(container, keeping: self.keepsInstalled, completion: finish)
            } else {
                self.host?.releaseParked(container)
                finish()
            }
        }
    }

    /// Whether the installed panel stays built as it gives way.
    private var keepsInstalled: Bool {
        keepLimit > 0 && container != nil && installed != nil && installed?.id != forgottenInstalledID
    }

    /// Keeps the installed panel's navigation controller, then drops what may not stay. In no hierarchy, it knows
    /// itself what it stood beside, for what it opens late (`Router.pages(around:)`).
    private func keepInstalled() {
        guard let installed, let container else { return }
        container.hiddenBeside = Router.pages(around: self)
        kept.append(KeptPanel(id: installed.id, container: container))
        pruneKept()
    }

    private func takeKept(_ id: AnyHashable) -> RouterNavigationController? {
        guard let index = kept.firstIndex(where: { $0.id == id }) else { return nil }
        let container = kept.remove(at: index).container
        container.hiddenBeside = []
        return container
    }

    /// Drops kept panels a web view has taken over, unless somebody writes in
    /// them, then the oldest without work past `keepLimit`.
    private func pruneKept() {
        kept.removeAll { panel in
            !Router.holdsWork(panel.container)
                && panel.container.viewControllers.contains { Self.hasWebView($0.viewIfLoaded) }
        }
        while kept.count > keepLimit, let index = kept.firstIndex(where: { !Router.holdsWork($0.container) }) {
            kept.remove(at: index)
        }
    }

    private static func hasWebView(_ view: UIView?) -> Bool {
        guard let view else { return false }
        if view is WKWebView { return true }
        return view.subviews.contains { hasWebView($0) }
    }

    /// A parked leaf gives its screens back; the panel rebuilds them when
    /// the screen returns.
    private func memoryWarning() {
        kept.removeAll { !Router.holdsWork($0.container) }
        guard !isMounted, !isRemoving, let container, !Router.holdsWork(container) else { return }
        host?.releaseParked(container)
        self.container = nil
    }
}

/// The swipe from the left that closes a panel under the bar, at the panel's first screen. Two recognizers hear it. The
/// system's edge is only a few points wide, and a thumb lands beside it; the second takes the strip the chat's own swipe
/// has. In that strip the swipe is the panel's, also over what scrolls sideways and over a web page; further in, every
/// stroke is theirs. On a later screen, also beside the chat, the strip goes back one: a diff lets no swipe of the stack's
/// own through.
@MainActor
final class PanelBackSwipe: NSObject, UIGestureRecognizerDelegate {
    /// The recognizer's name: the system puts others of its kind on a stack.
    static let name = "panel.backSwipe"
    static let sideName = "panel.backSwipe.side"
    private weak var leaf: AttachedLeafController?

    init(leaf: AttachedLeafController) {
        self.leaf = leaf
    }

    func watch(_ container: UINavigationController) {
        let pan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(swiped))
        pan.edges = .left
        pan.name = Self.name
        pan.delegate = self
        container.view.addGestureRecognizer(pan)
        let side = UIPanGestureRecognizer(target: self, action: #selector(swiped))
        side.maximumNumberOfTouches = 1
        side.name = Self.sideName
        side.delegate = self
        container.view.addGestureRecognizer(side)
    }

    @objc private func swiped(_ pan: UIPanGestureRecognizer) {
        if pan.state == .began, let panel = pan.view {
            // A page hears its touches past UIKit: it has to be told that this one is no stroke.
            let now = pan.location(in: panel), moved = pan.translation(in: panel)
            let under = panel.hitTest(CGPoint(x: now.x - moved.x, y: now.y - moved.y), with: nil)
            sequence(first: under, next: { $0?.superview }).lazy.compactMap { $0 as? WKWebView }.first
                .map(WebPageBackSwipe.takeTouch)
        }
        guard let leaf, leaf.shouldRequestBack(
            state: pan.state, translationX: pan.translation(in: pan.view).x, velocityX: pan.velocity(in: pan.view).x
        ) else { return }
        leaf.onBackRequested?()
    }

    func gestureRecognizer(_ pan: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard pan.name == Self.sideName, let panel = pan.view else { return true }
        return HorizontalBackSwipeGesturePolicy.isLeadingEdgeStart(location: touch.location(in: panel), in: panel)
    }

    func gestureRecognizerShouldBegin(_ pan: UIGestureRecognizer) -> Bool {
        let isFirst = leaf?.frontScreen === leaf?.rootScreen
        guard pan.name == Self.sideName, let side = pan as? UIPanGestureRecognizer else {
            return isFirst && leaf?.isUnderBar == true
        }
        guard !isFirst || leaf?.isUnderBar == true else { return false }
        return HorizontalBackSwipeGesturePolicy.shouldBegin(velocity: side.velocity(in: side.view))
    }

    /// A web page that takes every touch for itself ends the others' gestures as it does (`WebPageBackSwipe.takeTouch`
    /// then ends its own).
    func gestureRecognizer(_ pan: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        sequence(first: other.view, next: { $0?.superview }).contains { $0 is WKWebView }
    }

    /// What scrolls sideways in the panel waits for the swipe, as it does for a stack's pop.
    func gestureRecognizer(_ pan: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other is UIPanGestureRecognizer && !isEdge(other) && isInside(other, pan)
    }

    /// A web page's own way back goes first (`WebPageBackSwipe`), and so does the stack's.
    func gestureRecognizer(_ pan: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        isEdge(other) && other !== pan && isInside(other, pan)
    }

    /// The stack's swipe from anywhere on a page is of the edge's class too, but it waits: over a diff it takes the
    /// swipe and goes nowhere.
    private func isEdge(_ other: UIGestureRecognizer) -> Bool {
        other is UIScreenEdgePanGestureRecognizer && other !== leaf?.contentPop
    }

    private func isInside(_ other: UIGestureRecognizer, _ pan: UIGestureRecognizer) -> Bool {
        guard let panel = pan.view else { return false }
        return other.view?.isDescendant(of: panel) == true
    }
}

/// Does nothing itself, but takes the touch from a list's row: a sideways drag that nobody takes ends as a tap on the
/// row it began on, which a page with none behind it would open.
class SidewaysDragRecognizer: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
    init() {
        super.init(target: nil, action: nil)
        delegate = self
    }

    func gestureRecognizer(_ drag: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // A slider in a row keeps its own drag.
        let taker = sequence(first: touch.view, next: { $0?.superview }).first {
            $0 is UIControl || $0 is UICollectionView || $0 is UITableView
        }
        return taker != nil && !(taker is UIControl)
    }

    func gestureRecognizerShouldBegin(_ drag: UIGestureRecognizer) -> Bool {
        let velocity = velocity(in: view)
        return abs(velocity.x) > abs(velocity.y)
    }

    func gestureRecognizer(_ drag: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}
