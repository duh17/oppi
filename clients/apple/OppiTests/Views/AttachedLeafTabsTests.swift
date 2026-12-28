import Testing
import UIKit
import WebKit
@testable import Oppi

/// The attached leaf's new abilities, all off by default: keeping hidden
/// panels, parking a replaced panel's viewer, a panel under the bar, a header
/// row, the edge-swipe back, and following the owner's lock.
@MainActor
@Suite("Attached leaf tabs", .serialized)
struct AttachedLeafTabsTests {
    private func showPanel(
        _ host: PaneTestHost,
        id: String,
        minWidth: CGFloat = 320,
        idealWidth: CGFloat = 400,
        maxWidth: CGFloat? = 640,
        makeScreen: @escaping () -> UIViewController
    ) {
        host.screen.leaf.show(
            AttachedLeafController.Panel(
                id: AnyHashable(id),
                pairing: PanePairing(
                    .custom(PaneCompanionWidths(minimum: minWidth, ideal: idealWidth, maximum: maxWidth)), beside: .chat
                ),
                makeScreen: makeScreen
            ),
            root: host.root
        )
    }

    private func ids(_ leaf: AttachedLeafController) -> [String] {
        leaf.keptIDs.map { "\($0)" }
    }

    /// A screen somebody writes `words` on.
    private func writer(_ words: String) -> UIViewController {
        let screen = UIViewController()
        let field = UITextView()
        field.isEditable = true
        field.text = words
        screen.view.addSubview(field)
        return screen
    }

    // MARK: Keep

    @Test func aKeptPanelComesBackForItsIDAndZeroKeepsNothing() throws {
        let host = PaneTestHost(width: 1000)
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.keepLimit = 2
        var firstA: UIViewController?
        host.act { showPanel(host, id: "A") { let screen = UIViewController(); firstA = screen; return screen } }
        let rootA = try #require(leaf.rootScreen)
        #expect(firstA === rootA)
        host.act { showPanel(host, id: "B") { UIViewController() } }
        #expect(ids(leaf) == ["A"])
        host.act { showPanel(host, id: "A") { UIViewController() } }
        #expect(leaf.rootScreen === rootA, "the kept panel's first screen is shown again")

        let unbounded = PaneTestHost(width: 1000)
        defer { unbounded.hide() }
        let unboundedLeaf = unbounded.screen.leaf
        #expect(unboundedLeaf.keepLimit == 0)
        var first0: UIViewController?
        unbounded.act { showPanel(unbounded, id: "A") { let screen = UIViewController(); first0 = screen; return screen } }
        let root0 = try #require(unboundedLeaf.rootScreen)
        #expect(first0 === root0)
        unbounded.act { showPanel(unbounded, id: "B") { UIViewController() } }
        #expect(unboundedLeaf.keptIDs.isEmpty, "with keepLimit 0 and no work nothing is kept")
        unbounded.act { showPanel(unbounded, id: "A") { UIViewController() } }
        #expect(unboundedLeaf.rootScreen !== root0, "with keepLimit 0 the panel is built again")
    }

    /// Without a limit nothing hidden is kept, words or not: nothing could show it again, and it would hold its screen
    /// through a lock.
    @Test func withoutALimitAPanelWithWordsIsNotKeptEither() throws {
        let host = PaneTestHost(width: 1000)
        defer { host.hide() }
        let leaf = host.screen.leaf
        host.act { showPanel(host, id: "notes") { writer("Half a thought") } }
        let notes = try #require(leaf.rootScreen)
        #expect(leaf.holdsWork)
        host.act { showPanel(host, id: "other") { UIViewController() } }
        #expect(leaf.keptIDs.isEmpty)
        #expect(!leaf.holdsWork)
        host.act { showPanel(host, id: "notes") { UIViewController() } }
        #expect(leaf.rootScreen !== notes, "the panel is built again")
        host.act { leaf.show(nil, root: nil) }
        #expect(leaf.keptIDs.isEmpty)
    }

    @Test func aLimitThatEndsDropsWhatHoldsNoWords() {
        let host = PaneTestHost(width: 1000)
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.keepLimit = 2
        host.act {
            showPanel(host, id: "write") { writer("Half a thought") }
            showPanel(host, id: "list") { UIViewController() }
            showPanel(host, id: "shown") { UIViewController() }
        }
        #expect(ids(leaf) == ["write", "list"])
        leaf.keepLimit = 0
        #expect(ids(leaf) == ["write"], "the tab comes back with the limit, and its words with it")
    }

    @Test func withKeepLimitTwoTheOldestPanelsAreDropped() async throws {
        let host = PaneTestHost(width: 1000)
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.keepLimit = 2
        weak var weakA: UIViewController?
        host.act {
            showPanel(host, id: "A") { let screen = UIViewController(); weakA = screen; return screen }
            showPanel(host, id: "B") { UIViewController() }
            showPanel(host, id: "C") { UIViewController() }
        }
        #expect(ids(leaf) == ["A", "B"])
        host.act { showPanel(host, id: "D") { UIViewController() } }
        #expect(ids(leaf) == ["B", "C"], "the oldest kept panel gave way")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { weakA == nil }, "the dropped panel's screens went away")
    }

    @Test func aKeptPanelWithWordsSurvivesMorePanelsAndAMemoryWarning() async throws {
        let host = PaneTestHost(width: 1000)
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.keepLimit = 2
        host.act { showPanel(host, id: "write") { writer("Half a thought") } }
        for index in 1...5 {
            host.act { showPanel(host, id: "panel-\(index)") { UIViewController() } }
        }
        #expect(leaf.holdsWork, "the hidden panel holds words")
        #expect(leaf.workIDs.contains(AnyHashable("write")))
        #expect(ids(leaf).contains("write"))
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(leaf.holdsWork)
        #expect(ids(leaf).contains("write"), "a memory warning keeps the panel with words")
    }

    @Test func aWebViewPanelWithoutWordsIsDroppedAsItHides() async throws {
        let host = PaneTestHost(width: 1000)
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.keepLimit = 2
        weak var weakScreen: UIViewController?
        host.act {
            let screen = UIViewController()
            screen.view.addSubview(WKWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100)))
            weakScreen = screen
            showPanel(host, id: "web") { screen }
        }
        #expect(leaf.keptIDs.isEmpty)
        host.act { leaf.show(nil, root: nil) }
        #expect(leaf.keptIDs.isEmpty, "the web view panel is not kept")
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { weakScreen == nil })
    }

    /// A stack draws its top screen alone: a page under it is a page all the same.
    @Test func aWebViewUnderAnotherScreenIsFoundToo() throws {
        let host = PaneTestHost(width: 1000)
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.keepLimit = 2
        host.act {
            showPanel(host, id: "web") {
                let screen = UIViewController()
                screen.view.addSubview(WKWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100)))
                return screen
            }
        }
        let stack = try #require(host.companion as? UINavigationController)
        host.act { stack.pushViewController(UIViewController(), animated: false) }
        #expect(stack.viewControllers.first?.view.window == nil)
        host.act { showPanel(host, id: "B") { UIViewController() } }
        #expect(leaf.keptIDs.isEmpty)
    }

    @Test func aForgottenPanelShownAgainBeforeItLeavesIsKept() {
        let host = PaneTestHost(width: 1000)
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.keepLimit = 2
        host.act { showPanel(host, id: "A") { UIViewController() } }
        leaf.forget(AnyHashable("A"))
        host.act {
            showPanel(host, id: "A") { UIViewController() }
            showPanel(host, id: "B") { UIViewController() }
        }
        #expect(ids(leaf) == ["A"])
    }

    @Test func forgettingDropsAKeptPanelAndTheShownOneIsNotKept() async throws {
        let host = PaneTestHost(width: 1000)
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.keepLimit = 2
        weak var weakA: UIViewController?
        host.act { showPanel(host, id: "A") { let screen = UIViewController(); weakA = screen; return screen } }
        host.act { showPanel(host, id: "B") { UIViewController() } }
        #expect(ids(leaf) == ["A"])
        leaf.forget(AnyHashable("A"))
        #expect(leaf.keptIDs.isEmpty)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { weakA == nil })

        weak var weakC: UIViewController?
        host.act { showPanel(host, id: "C") { let screen = UIViewController(); weakC = screen; return screen } }
        leaf.forget(AnyHashable("C"))
        host.act { showPanel(host, id: "D") { UIViewController() } }
        #expect(!ids(leaf).contains("C"), "a forgotten shown panel is not kept when it leaves")
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { weakC == nil })
    }

    // MARK: Parked

    @Test func aHiddenPanelHearsParkedAndVisibleAgain() throws {
        let host = PaneTestHost(width: 1000)
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.keepLimit = 2
        let first = PaneCompanionScreen()
        host.act { showPanel(host, id: "A") { first } }
        #expect(first.visibilities.last == .visible(focused: false))
        host.act { showPanel(host, id: "B") { PaneCompanionScreen() } }
        #expect(first.visibilities.last == .parked, "the hidden panel pauses")
        host.act { showPanel(host, id: "A") { PaneCompanionScreen() } }
        #expect(first.visibilities.last == .visible(focused: false), "the kept panel hears it is visible again")
        host.act { leaf.show(nil, root: nil) }
        #expect(ids(leaf) == ["B", "A"])
        #expect(first.visibilities.last == .parked, "a panel hidden without another in its place pauses too")
    }

    // MARK: Under the bar

    private func compactHost(width: CGFloat = 393, height: CGFloat = 852) -> PaneTestHost {
        let host = PaneTestHost(width: width, height: height, inNavigation: true)
        host.window.traitOverrides.horizontalSizeClass = .compact
        host.window.layoutIfNeeded()
        return host
    }

    @Test func aCompactPanelWithCoversBelowBarOpenBesideUnderTheBar() throws {
        let host = compactHost()
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.coversBelowBar = true
        #expect(leaf.opensBeside, "coversBelowBar opens beside on a compact screen in a pane host")
        let companion = PaneCompanionScreen()
        host.showPanel(minWidth: 320, idealWidth: 400, maxWidth: 640, makeScreen: { companion })
        #expect(leaf.isUnderBar)
        let container = try #require(host.companion)
        #expect(host.panes.companionIsUnderBar(container))
        let view: UIView = host.panes.view
        let top = try #require(leaf.barBottom(in: view))
        #expect(top > 0, "the screen's top safe-area edge is below the navigation bar")
        #expect(container.view.frame.minY == top)
        #expect(abs(container.view.frame.width - view.bounds.width) < 0.5, "the panel is as wide as the host")
        #expect(abs(container.view.frame.maxY - view.bounds.maxY) < 0.5)
        #expect(host.panes.primary.view.frame == view.bounds, "the primary keeps the whole cell")
        #expect(host.divider.isHidden)
        #expect(host.cover.isHidden)
        #expect(!host.panes.primary.view.accessibilityElementsHidden)
    }

    /// A strip that comes in at the window's top moves the bar down, and the panel with it.
    @Test func aPanelUnderTheBarFollowsTheBar() async throws {
        let host = compactHost()
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.coversBelowBar = true
        host.showPanel(makeScreen: { PaneCompanionScreen() })
        let container = try #require(host.companion)
        let before = container.view.frame.minY
        host.panes.primary.additionalSafeAreaInsets.top = 40
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            host.window.layoutIfNeeded()
            return container.view.frame.minY == leaf.barBottom(in: host.panes.view) && container.view.frame.minY == before + 40
        }, "the panel stands at \(container.view.frame.minY), the bar was at \(before)")
        #expect(abs(container.view.frame.maxY - host.panes.view.bounds.maxY) < 0.5)
    }

    /// A phone on its side: the safe area at its left is no sidebar, and no chat shows there.
    @Test func aPanelUnderTheBarCoversTheSafeAreaAtTheSide() throws {
        let host = compactHost(width: 852, height: 393)
        defer { host.hide() }
        host.panes.additionalSafeAreaInsets.left = 59
        host.window.layoutIfNeeded()
        host.screen.leaf.coversBelowBar = true
        host.showPanel(makeScreen: { PaneCompanionScreen() })
        #expect(host.screen.leaf.isUnderBar)
        let container = try #require(host.companion)
        #expect(container.view.frame.minX == 0)
        #expect(container.view.frame.width == 852)
    }

    /// Full by choice in a wide window, then no room beside: a step of the divider ends in the whole cell.
    @Test func aStepAfterAFullPanelNarrowedCoversTheWholeCell() throws {
        let host = PaneTestHost(width: 1200)
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.coversBelowBar = true
        host.showPanel(makeScreen: { PaneCompanionScreen() })
        host.act { leaf.setFillsWindow(true) }
        host.act { host.resize(width: 600) }
        host.act { host.divider.onStep?(-20) }
        #expect(leaf.isUnderBar)
        #expect(host.companionWidth == 600)
    }

    @Test func aWideWindowWithCoversBelowBarLaysOutExactlyAsWithoutIt() {
        let plain = PaneTestHost(width: 1200)
        defer { plain.hide() }
        plain.showPanel(minWidth: 320, idealWidth: 400, maxWidth: 640, makeScreen: { PaneCompanionScreen() })
        let plainFrames = plain.panes.view.subviews.map(\.frame)
        let plainPrimary = plain.panes.primary.view.frame
        let plainCoverHidden = plain.cover.isHidden
        let plainMode = plain.divider.mode

        let covered = PaneTestHost(width: 1200)
        defer { covered.hide() }
        covered.screen.leaf.coversBelowBar = true
        covered.showPanel(minWidth: 320, idealWidth: 400, maxWidth: 640, makeScreen: { PaneCompanionScreen() })
        #expect(!covered.screen.leaf.isUnderBar)
        #expect(covered.panes.primary.view.frame == plainPrimary)
        #expect(covered.panes.view.subviews.map(\.frame) == plainFrames)
        #expect(covered.cover.isHidden == plainCoverHidden)
        #expect(covered.divider.mode == plainMode)
    }

    @Test func aRegularWindowTooNarrowFitsUnderTheBarOnlyWithCoversBelowBar() throws {
        let covered = PaneTestHost(width: 600)
        defer { covered.hide() }
        covered.screen.leaf.coversBelowBar = true
        let companion = PaneCompanionScreen()
        covered.showPanel(minWidth: 320, idealWidth: 400, maxWidth: 640, makeScreen: { companion })
        #expect(covered.screen.leaf.isUnderBar)
        #expect(covered.divider.isHidden)
        #expect(covered.panes.primary.view.frame == covered.panes.view.bounds)
        let top = try #require(covered.screen.leaf.barBottom(in: covered.panes.view))
        let container = try #require(covered.companion)
        #expect(container.view.frame.minY == top)
        #expect(abs(container.view.frame.width - 600) < 0.5, "under the bar the panel takes the whole width")
        #expect(!covered.panes.primary.view.accessibilityElementsHidden)

        let plain = PaneTestHost(width: 600)
        defer { plain.hide() }
        plain.showPanel(minWidth: 320, idealWidth: 400, maxWidth: 640, makeScreen: { PaneCompanionScreen() })
        #expect(!plain.screen.leaf.isUnderBar)
        #expect(plain.divider.mode == .noRoomBeside)
        #expect(plain.panes.primary.view.accessibilityElementsHidden, "without the flag it is today's full panel")
        #expect(plain.companion?.view.frame.width == 600 - PaneWidthPolicy.fullWindowGrabEdge)
        #expect(!plain.divider.isHidden)
    }

    @Test func aResizeAcrossTheFitCallsOnPlacementChangedOnceOnTheNextTurn() async throws {
        let host = PaneTestHost(width: 1200)
        defer { host.hide() }
        host.screen.leaf.coversBelowBar = true
        host.showPanel(minWidth: 320, idealWidth: 400, maxWidth: 640, makeScreen: { PaneCompanionScreen() })
        #expect(!host.screen.leaf.isUnderBar)
        var calls = 0
        var afterPass = false
        var sawAfterPass = true
        host.screen.leaf.onPlacementChanged = {
            calls += 1
            if !afterPass { sawAfterPass = false }
        }
        host.act { host.resize(width: 600) }
        afterPass = true
        #expect(host.screen.leaf.isUnderBar)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { calls == 1 })
        #expect(sawAfterPass, "the callback comes on the next main-queue turn, not inside the layout pass")
        try await Task.sleep(for: .milliseconds(100))
        #expect(calls == 1, "one change is one callback")

        host.act { host.resize(width: 1200) }
        #expect(!host.screen.leaf.isUnderBar)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { calls == 2 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(calls == 2)
    }

    /// Its screen draws other bars while a panel stands under its own, so it hears of every way there and back.
    @Test func openingClosingAndComingBackAreSaidToo() async throws {
        let host = compactHost()
        defer { host.hide() }
        let leaf = host.screen.leaf
        let stack = try #require(host.panes.primary as? UINavigationController)
        leaf.coversBelowBar = true
        var heard: [Bool] = []
        leaf.onPlacementChanged = { heard.append(leaf.isUnderBar) }
        func hears(_ expected: [Bool]) async -> Bool {
            await waitForMainActorCondition(timeout: .seconds(2)) {
                host.window.layoutIfNeeded()
                return heard == expected
            }
        }
        host.showPanel(makeScreen: { PaneCompanionScreen() })
        #expect(heard.isEmpty, "never inside the pass")
        #expect(await hears([true]), "opening: \(heard)")
        host.act { host.screen.hidePanel() }
        #expect(await hears([true, false]), "closing: \(heard)")
        host.showPanel(makeScreen: { PaneCompanionScreen() })
        #expect(await hears([true, false, true]), "\(heard)")

        // Under a pushed page the window grows, and the panel comes back beside its screen.
        stack.pushViewController(UIViewController(), animated: false)
        #expect(await hears([true, false, true, false]), "leaving: \(heard)")
        host.window.traitOverrides.horizontalSizeClass = .regular
        host.act { host.resize(width: 1200) }
        stack.popViewController(animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { host.companion != nil })
        #expect(!leaf.isUnderBar)
        #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(200)) { heard == [true, false, true, false] })
    }

    // MARK: Header

    @Test func aHeaderSitsAboveThePanelAndMovesItsNavigationBarDown() throws {
        let host = PaneTestHost(width: 1000)
        defer { host.hide() }
        host.showPanel(minWidth: 320, idealWidth: 400, maxWidth: 640, makeScreen: { PaneCompanionScreen() })
        host.window.layoutIfNeeded()
        let container = try #require(host.companion)
        let navigation = try #require(container as? UINavigationController)
        let topWithout = navigation.navigationBar.frame.minY
        let header = UIView()
        host.screen.leaf.header = header
        host.act {}
        #expect(header.superview === container.view)
        #expect(container.additionalSafeAreaInsets.top == 44)
        #expect(abs(header.frame.height - 44) < 0.5)
        #expect(abs(header.frame.minX - container.view.bounds.minX) < 0.5)
        #expect(abs(header.frame.width - container.view.bounds.width) < 0.5)
        #expect(abs(header.frame.maxY - container.view.safeAreaLayoutGuide.layoutFrame.minY) < 0.5,
                "header bottom \(header.frame.maxY), safe top \(container.view.safeAreaLayoutGuide.layoutFrame.minY)")
        let topWith = navigation.navigationBar.frame.minY
        #expect(abs((topWith - topWithout) - 44) < 0.5, "nav \(topWithout) -> \(topWith)")
        host.screen.leaf.header = nil
        host.act {}
        #expect(header.superview == nil)
        #expect(container.additionalSafeAreaInsets.top == 0)
        #expect(abs(navigation.navigationBar.frame.minY - topWithout) < 0.5)
    }

    @Test func aKeptContainerComingBackTakesTheHeaderOver() throws {
        let host = PaneTestHost(width: 1000)
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.keepLimit = 2
        host.act { showPanel(host, id: "A") { PaneCompanionScreen() } }
        let containerA = try #require(host.companion)
        let header = UIView()
        leaf.header = header
        host.act {}
        #expect(header.superview === containerA.view)
        #expect(containerA.additionalSafeAreaInsets.top == 44)

        host.act { showPanel(host, id: "B") { PaneCompanionScreen() } }
        let containerB = try #require(host.companion)
        #expect(containerB !== containerA)
        #expect(header.superview === containerB.view)
        #expect(containerB.additionalSafeAreaInsets.top == 44)
        #expect(containerA.additionalSafeAreaInsets.top == 0)

        host.act { showPanel(host, id: "A") { PaneCompanionScreen() } }
        #expect(host.companion === containerA)
        #expect(header.superview === containerA.view)
        #expect(containerA.additionalSafeAreaInsets.top == 44)
        #expect(containerB.additionalSafeAreaInsets.top == 0)
    }

    @Test func aHeaderIsOutOfAContainerUnderTheBar() throws {
        let host = compactHost()
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.coversBelowBar = true
        let header = MovesCountingView()
        leaf.header = header
        host.showPanel(minWidth: 320, idealWidth: 400, maxWidth: 640, makeScreen: { PaneCompanionScreen() })
        let container = try #require(host.companion)
        #expect(leaf.isUnderBar)
        #expect(header.superview == nil)
        #expect(header.moves == 0, "it is not put in and taken out as the panel opens")
        #expect(container.additionalSafeAreaInsets.top == 0)

        host.window.traitOverrides.horizontalSizeClass = .regular
        host.act { host.resize(width: 1200) }
        #expect(!leaf.isUnderBar)
        #expect(header.superview === container.view)
        #expect(container.additionalSafeAreaInsets.top == 44)
    }

    // MARK: Back

    private func backSwipe(of container: UIViewController) -> UIGestureRecognizer? {
        container.view.gestureRecognizers?.first { $0.name == PanelBackSwipe.name }
    }

    @Test func theEdgeSwipeBackDecisionAndRecognizer() throws {
        let host = compactHost()
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.coversBelowBar = true
        host.showPanel(minWidth: 320, idealWidth: 400, maxWidth: 640, makeScreen: { PaneCompanionScreen() })
        #expect(leaf.isUnderBar)
        let container = try #require(host.companion as? UINavigationController)
        #expect((backSwipe(of: container) as? UIScreenEdgePanGestureRecognizer)?.edges == .left)
        #expect(leaf.shouldRequestBack(state: .ended, translationX: 61, velocityX: 0), "61 pt right at ended")
        #expect(!leaf.shouldRequestBack(state: .ended, translationX: 59, velocityX: 100), "59 pt and slow")
        #expect(leaf.shouldRequestBack(state: .ended, translationX: 0, velocityX: 301), "fast enough to the right")
        #expect(!leaf.shouldRequestBack(state: .changed, translationX: 100, velocityX: 500), "only at ended")

        let beside = PaneTestHost(width: 1200)
        defer { beside.hide() }
        beside.screen.leaf.coversBelowBar = true
        beside.showPanel(minWidth: 320, idealWidth: 400, maxWidth: 640, makeScreen: { PaneCompanionScreen() })
        #expect(!beside.screen.leaf.isUnderBar)
        #expect(!beside.screen.leaf.shouldRequestBack(state: .ended, translationX: 100, velocityX: 500), "not under the bar")
    }

    /// The swipe is the tab's only at its first screen; in a folder it goes up one, as everywhere.
    @Test func theEdgeSwipeBeginsAtTheFirstScreenAndGoesBeforeTheContent() throws {
        let host = compactHost()
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.coversBelowBar = true
        let companion = PaneCompanionScreen()
        host.showPanel(makeScreen: { companion })
        let stack = try #require(host.companion as? UINavigationController)
        let edge = try #require(backSwipe(of: stack))
        let delegate = try #require(edge.delegate)
        #expect(delegate.gestureRecognizerShouldBegin?(edge) == true)

        let code = UIScrollView()
        companion.view.addSubview(code)
        #expect(delegate.gestureRecognizer?(edge, shouldBeRequiredToFailBy: code.panGestureRecognizer) == true)
        let page = UIScreenEdgePanGestureRecognizer()
        companion.view.addGestureRecognizer(page)
        #expect(delegate.gestureRecognizer?(edge, shouldBeRequiredToFailBy: page) != true)
        #expect(delegate.gestureRecognizer?(edge, shouldRequireFailureOf: page) == true, "a page's own way back goes first")
        let elsewhere = UIScrollView()
        host.screen.view.addSubview(elsewhere)
        #expect(delegate.gestureRecognizer?(edge, shouldBeRequiredToFailBy: elsewhere.panGestureRecognizer) != true)

        host.act { stack.pushViewController(UIViewController(), animated: false) }
        #expect(delegate.gestureRecognizerShouldBegin?(edge) == false, "a second screen: the stack's own pop")

        let beside = PaneTestHost(width: 1200)
        defer { beside.hide() }
        beside.screen.leaf.coversBelowBar = true
        beside.showPanel(makeScreen: { PaneCompanionScreen() })
        let wide = try #require((beside.companion as? UINavigationController).flatMap(backSwipe(of:)))
        #expect(wide.delegate?.gestureRecognizerShouldBegin?(wide) == false, "not under the bar")
    }

    /// The system's edge is a few points wide: a thumb that lands beside it swipes the tab away all the same, as it
    /// does the chat, also over a web page and over what is scrolled sideways.
    @Test func aSwipeFromBesideTheEdgeGoesBackToo() throws {
        let host = compactHost()
        defer { host.hide() }
        let leaf = host.screen.leaf
        leaf.coversBelowBar = true
        let companion = PaneCompanionScreen()
        host.showPanel(makeScreen: { companion })
        let stack = try #require(host.companion as? UINavigationController)
        let edge = try #require(backSwipe(of: stack))
        let side = try #require(
            stack.view.gestureRecognizers?.first { $0.name == PanelBackSwipe.sideName } as? UIPanGestureRecognizer
        )
        let delegate = try #require(side.delegate)
        final class Touch: UITouch {
            var place = CGPoint.zero
            var under: UIView?
            override var view: UIView? { under }
            override func location(in view: UIView?) -> CGPoint { place }
        }
        let touch = Touch()
        touch.under = companion.view
        touch.place = CGPoint(x: 16, y: 300)
        #expect(delegate.gestureRecognizer?(side, shouldReceive: touch) == true)
        touch.place = CGPoint(x: 60, y: 300)
        #expect(delegate.gestureRecognizer?(side, shouldReceive: touch) == false, "not in the middle of the page")
        let page = WKWebView()
        companion.view.addSubview(page)
        touch.under = page
        touch.place = CGPoint(x: 16, y: 300)
        #expect(delegate.gestureRecognizer?(side, shouldReceive: touch) == true, "a web page keeps nothing of the strip")
        touch.place = CGPoint(x: 21, y: 300)
        #expect(delegate.gestureRecognizer?(side, shouldReceive: touch) == false, "beyond it a stroke is the page's")
        #expect(delegate.gestureRecognizer?(edge, shouldReceive: touch) == true)
        #expect(delegate.gestureRecognizer?(side, shouldRequireFailureOf: edge) == true, "one swipe goes back once")
        #expect(delegate.gestureRecognizer?(edge, shouldRequireFailureOf: side) != true)

        // A file scrolled sideways lets the first swipe go back.
        final class Side: UIPanGestureRecognizer {
            override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: 900, y: 10) }
            override func location(in view: UIView?) -> CGPoint { CGPoint(x: 16, y: 300) }
        }
        page.removeFromSuperview()
        let code = UIScrollView(frame: companion.view.bounds)
        code.contentSize = CGSize(width: 2_000, height: 4_000)
        companion.view.addSubview(code)
        code.contentOffset.x = 300
        let swipe = Side()
        swipe.name = PanelBackSwipe.sideName
        stack.view.addGestureRecognizer(swipe)
        #expect(delegate.gestureRecognizerShouldBegin?(swipe) == true)

        // On a page over the first too, a diff lets no swipe of the stack's own through.
        host.act { stack.pushViewController(UIViewController(), animated: false) }
        #expect(delegate.gestureRecognizerShouldBegin?(swipe) == true)
        let pop = try #require(stack.interactiveContentPopGestureRecognizer)
        #expect(delegate.gestureRecognizer?(side, shouldBeRequiredToFailBy: pop) == true, "one of them, always the same")
        #expect(delegate.gestureRecognizer?(side, shouldRequireFailureOf: pop) != true)

        // On a page over the first both of the stack's own swipes answer, though a chat's tab hides its bar.
        let tab = RouterNavigationController(rootViewController: UIViewController())
        tab.isChatTab = true
        #expect(tab.interactivePopGestureRecognizer?.delegate is HiddenBarBackSwipe)
        #expect(tab.interactiveContentPopGestureRecognizer?.delegate is HiddenBarBackSwipe)
    }

    /// The drag takes the row's touch, not a slider's, and nothing from the swipes and scrolls beside it.
    @Test func aSidewaysDragIsNoTapOnARow() throws {
        final class Touch: UITouch {
            var under: UIView?
            override var view: UIView? { under }
        }
        final class Drag: SidewaysDragRecognizer {
            var speed = CGPoint.zero
            override func velocity(in view: UIView?) -> CGPoint { speed }
        }
        let list = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())
        let row = UICollectionViewCell(), slider = UISlider(), plain = UIView()
        list.addSubview(row)
        row.addSubview(slider)
        let drag = Drag(), touch = Touch()
        for (view, takes) in [(row, true), (slider, false), (plain, false)] as [(UIView, Bool)] {
            touch.under = view
            #expect(drag.gestureRecognizer(drag, shouldReceive: touch) == takes)
        }
        for (x, y, begins) in [(200, 20, true), (-200, 20, true), (20, 200, false)] {
            drag.speed = CGPoint(x: x, y: y)
            #expect(drag.gestureRecognizerShouldBegin(drag) == begins)
        }
        #expect(drag.cancelsTouchesInView && drag.gestureRecognizer(drag, shouldRecognizeSimultaneouslyWith: list.panGestureRecognizer))
    }

    // MARK: Lock

    /// A kept panel is in no hierarchy, and a lock takes its screen away: what it opens late is behind the lock all the
    /// same, and it keeps nobody alive for that.
    @Test func aKeptPanelIsBehindTheLockOfTheScreenItStoodBeside() async throws {
        let root = makeTestAppRoot()
        let locks = ScopedLockService.shared
        let serverId = "sha256:attached-leaf-tabs-\(UUID().uuidString)"
        let target = ScopedLockTarget.workspace(serverId: serverId, workspaceId: "w")
        let window = makeSceneWindow()
        window.frame = CGRect(x: 0, y: 0, width: 1000, height: 900)
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.appRootEnvironment = root
        defer {
            hideTestWindow(window)
            window.rootViewController = nil
            locks.forgetServer(serverId)
        }
        let navigation = UINavigationController()
        let panes = PaneHostController(primary: navigation, panes: root.navigation.panes)
        panes.traitOverrides.appRootEnvironment = root
        let plain = UIViewController()
        weak var gone: LockedOwnerScreen?
        var container: UIViewController?
        func open() async throws {
            let owner = LockedOwnerScreen(target: target, locks: locks)
            gone = owner
            owner.leaf.keepLimit = 2
            navigation.setViewControllers([owner], animated: false)
            window.rootViewController = panes
            window.makeKeyAndVisible()
            func show(_ id: String, _ screen: UIViewController) {
                UIView.performWithoutAnimation {
                    owner.leaf.show(
                        AttachedLeafController.Panel(
                            id: id, pairing: PanePairing(.list, beside: .chat), makeScreen: { screen }
                        ),
                        root: root
                    )
                }
                window.layoutIfNeeded()
            }
            show("p", plain)
            container = plain.parent
            #expect(Router.pages(around: plain).map(\.lock) == [target])
            show("q", UIViewController())
            #expect(owner.leaf.keptIDs == [AnyHashable("p")])
            #expect(container?.parent == nil)
            #expect(Router.pages(around: plain).map(\.lock) == [target], "hidden, it is still its screen's")
            show("p", UIViewController())
            #expect(Router.pages(around: plain).map(\.lock) == [target], "shown again, once")
            show("q", UIViewController())
        }
        try await open()
        locks.lock(target.scope)
        navigation.setViewControllers([UIViewController()], animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return gone == nil
        }, "the hidden panel holds its screen")
        #expect(container != nil)
        #expect(!Router.note(UIViewController(), from: plain), "a sheet from it would open over the lock")
    }
}

/// Counts how often it was put into a view or taken out of one.
private final class MovesCountingView: UIView {
    private(set) var moves = 0
    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        moves += 1
    }
}

@MainActor
private final class LockedOwnerScreen: UIViewController, LockedPage {
    let lockTarget: ScopedLockTarget?
    let locks: ScopedLockService
    lazy var leaf = AttachedLeafController(screen: self)
    var pageLock: ScopedLockTarget? { lockTarget }
    var pageLocks: ScopedLockService { locks }

    init(target: ScopedLockTarget?, locks: ScopedLockService) {
        self.lockTarget = target
        self.locks = locks
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(leaf)
        leaf.view.frame = .zero
        view.addSubview(leaf.view)
        leaf.didMove(toParent: self)
    }
}
