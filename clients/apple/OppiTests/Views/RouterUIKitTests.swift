import Testing
import UIKit
@testable import Oppi

/// The UIKit router: a push carries the app root, the shell's stack follows
/// `SceneNavigation`, bar policy follows the screen in front, a slot presents and
/// replaces its modal and closes with its screen, and a presentation follows the
/// theme. Every screen is UIKit, `.controller` roots included.
@MainActor
@Suite("UIKit router")
struct RouterUIKitTests {
    /// A pushed reader that hides the navigation bar for its own chrome once it
    /// is the top screen, as the file viewers do from their updates: it says so
    /// through `NavigationBarHiding` and asks the stack to apply it.
    private final class BarHidingReaderViewController: UIViewController, NavigationBarHiding {
        var hidesNavigationBar: Bool { true }

        override func viewIsAppearing(_ animated: Bool) {
            super.viewIsAppearing(animated)
            navigationController?.updateNavigationBar(for: self, animated: false)
        }
    }

    /// The SSH host list and the Tailnet page read the root by trait while they
    /// build, before any window publishes one, so the push has to carry it.
    @Test("Router.push gives a screen the host's app root, and keeps the root it has")
    func pushCopiesTheHostRootOntoAScreenWithoutOne() {
        let hostRoot = makeTestAppRoot()
        let ownRoot = makeTestAppRoot()
        #expect(hostRoot != ownRoot)
        let host = UIViewController()
        host.traitOverrides.appRootEnvironment = hostRoot
        // Not in a window: nothing publishes a root above the host.
        let navigation = UINavigationController(rootViewController: host)

        let bare = UIViewController()
        Router.push(bare, from: host)
        #expect(bare.traitOverrides.appRootEnvironment == hostRoot)

        let owning = UIViewController()
        owning.traitOverrides.appRootEnvironment = ownRoot
        Router.push(owning, from: host)
        #expect(owning.traitOverrides.appRootEnvironment == ownRoot)
        withExtendedLifetime(navigation) {}
    }


    @Test("the shell's stack follows SceneNavigation, and Back keeps SceneNavigation in step")
    func shellStackFollowsNavigationAndReportsPops() async throws {
        let root = makeTestAppRoot()
        let navigation = root.navigation
        let window = try showInWindow(WorkspaceShellController(root: root))
        defer { hide(window) }
        var stack: ShellNavigationController?
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            stack = shellStack(in: window.rootViewController)
            return stack?.viewControllers.count == 1
        })
        let shellStack = try #require(stack)

        let entry = PaneStackEntry(serverId: "server-unpaired", route: .session("linked"))
        navigation.open(.place(.utility(.extensions)))
        navigation.open(.page(.entry(entry)))
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            shellStack.transitionCoordinator == nil && shellStack.viewControllers.count == 3
        })

        // A page a screen pushes itself sits above its route, outside SceneNavigation.
        let top = try #require(shellStack.topViewController)
        Router.push(UIViewController(), from: top)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            shellStack.transitionCoordinator == nil && shellStack.viewControllers.count == 4
        })
        shellStack.popViewController(animated: false)
        #expect(navigation.workspaceStackRouteElements == [.utility(.extensions), .entry(entry)])

        // Back from a route pops it from SceneNavigation too.
        shellStack.popViewController(animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            navigation.workspaceStackRouteElements == [.utility(.extensions)]
        })

        // Replacing the stack in SceneNavigation replaces the UIKit stack.
        navigation.open(.place(.allSessions))
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            shellStack.transitionCoordinator == nil && shellStack.viewControllers.count == 1
                && !(shellStack.viewControllers.first is ServerExtensionsViewController)
        })
        #expect(navigation.workspaceStackRouteElements.isEmpty)
    }


    /// The shell drops its whole layout on an iPad rotation (stack↔split) and
    /// when a scoped server lock engages. A chat's modal presents from the
    /// window's root, so it outlived the chat: further typing in the expanded
    /// composer went nowhere, Cancel did nothing, and a locked server's sheet
    /// stayed above the lock cover. The chat can have two up at once: its
    /// model picker over its expanded composer.
    @Test("a screen's open modals close when the shell tears the screen down, without calling back into it")
    func ownerTeardownDismissesItsModals() async throws {
        let shell = UIViewController()
        let window = try showInWindow(shell)
        defer { hide(window) }
        var clears = 0
        var dismissals = 0
        weak var weakOwner: ModalOwnerScreen?
        do {
            let owner = ModalOwnerScreen()
            weakOwner = owner
            shell.addChild(owner)
            shell.view.addSubview(owner.view)
            owner.didMove(toParent: shell)

            let root = makeTestAppRoot()
            func open(_ slot: RouterModalPresenter, _ presentation: ModalPresentation) {
                slot.update(
                    id: AnyHashable("open"),
                    presentation: presentation.inNavigation(),
                    root: root,
                    onDismiss: { dismissals += 1 },
                    clear: { clears += 1 },
                    screen: { .controller { UIViewController() } }
                )
            }
            open(owner.lower, ModalPresentation(style: .overFullScreen))
            #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
                isSettled(shell.presentedViewController)
            })
            open(owner.upper, .sheet)
            #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
                isSettled(shell.presentedViewController?.presentedViewController)
            })

            // `WorkspaceShellController.replaceLayout`: the layout leaves and
            // nothing keeps its screens.
            owner.willMove(toParent: nil)
            owner.view.removeFromSuperview()
            owner.removeFromParent()
        }
        // UIKit may hold the removed screen until its autorelease pool drains.
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) { weakOwner == nil })

        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            shell.presentedViewController == nil
        })
        #expect(clears == 0)
        #expect(dismissals == 0)
    }

    @Test("a repeated disappearance runs onDismiss once and leaves a newer presentation alone")
    func repeatedDisappearanceRunsOnDismissOnce() async throws {
        let owner = ModalSlotScreen()
        let window = try showInWindow(RouterNavigationController(rootViewController: owner))
        defer { hide(window) }

        owner.show("first", .sheet.inNavigation())
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            isSettled(owner.presentedViewController)
        })
        let first = try #require(owner.presentedViewController)
        owner.dismiss(animated: true)
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            owner.presentedViewController == nil && owner.dismissals == 1
        })

        // UIKit reporting the same disappearance again.
        first.viewDidDisappear(false)
        #expect(owner.dismissals == 1)

        owner.show("second", .sheet.inNavigation())
        #expect(await waitForMainActorCondition(timeout: .seconds(3)) {
            isSettled(owner.presentedViewController)
        })
        let second = try #require(owner.presentedViewController)
        first.viewDidDisappear(false)
        #expect(owner.dismissals == 1, "a stale disappearance must not run the newer item's onDismiss")
        #expect(owner.presentedViewController === second)
        #expect(owner.presentedID as? String == "second", "a stale callback must not clear the slot")
    }
}

/// A shell stack's routes: a route update that arrives during a transition the
/// stack owns is left to that transition's `didShow`, and one that arrives during
/// a transition it does not own is applied when that transition ends.
@MainActor
@Suite("Shell stack routes")
struct ShellStackRoutesTests {
    /// This path runs on every push and pop, so the stack's own transition must
    /// keep applying nothing until `didShow`: an early apply would race the pop
    /// already in flight.
    @Test("a route update during the stack's own push waits for didShow and lands once")
    func ownPushDefersToDidShow() async throws {
        let stack = ShellNavigationController(root: makeTestAppRoot())
        stack.setRoutes([.allSessions])
        let inbox = try #require(stack.viewControllers.first)

        let window = try makeShellWindow(root: stack)
        defer { window.isHidden = true }
        stack.view.layoutIfNeeded()

        // An addition of the stack's own: the routes set its screens animated,
        // so a transition of this stack's is in flight.
        stack.setRoutes([.allSessions, .utility(.appSettings)])
        #expect(
            await waitForMainActorCondition(timeout: .seconds(3)) { stack.transitionCoordinator != nil },
            "the stack's own transition never started"
        )
        #expect(stack.viewControllers.count == 2)

        // The routes change back while that transition runs.
        stack.setRoutes([.allSessions])
        #expect(stack.viewControllers.count == 2, "an own transition must not apply routes early")

        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) {
                stack.transitionCoordinator == nil && stack.viewControllers.count == 1
            },
            "the deferred routes never landed: \(stack.viewControllers.count) screens"
        )
        #expect(stack.viewControllers.first === inbox, "the inbox was replaced instead of kept")
    }

    /// The shell re-sends its routes on observation ticks (a streaming
    /// session, a workspace refresh), including while the person's Back runs.
    /// Those routes are what the stack was already told, so the pop stands and
    /// is reported: Back never fails because something else updated.
    @Test("routes re-sent unchanged during a pop leave the pop standing")
    func unchangedRoutesDuringAPopKeepThePop() async throws {
        let stack = ShellNavigationController(root: makeTestAppRoot())
        var popped: [Int] = []
        stack.onRoutesPopped = { popped.append($0) }
        stack.setRoutes([.allSessions, .utility(.appSettings)])

        let window = try makeShellWindow(root: stack)
        defer { window.isHidden = true }
        stack.view.layoutIfNeeded()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stack.viewControllers.count == 2 })

        // The person's Back, animated as the bar's is.
        stack.popViewController(animated: true)
        #expect(
            await waitForMainActorCondition(timeout: .seconds(3)) { stack.transitionCoordinator != nil },
            "the pop never started"
        )
        // An observation tick meanwhile: the same routes the stack has.
        stack.setRoutes([.allSessions, .utility(.appSettings)])

        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) {
                stack.transitionCoordinator == nil && stack.viewControllers.count == 1
            },
            "the pop was undone by unchanged routes: \(stack.viewControllers.count) screens"
        )
        #expect(popped == [1], "the pop was not reported: \(popped)")
    }


    /// A route that really moved on during the pop is the leaf's newer state, so
    /// the stack shows it and no pop is reported.
    @Test("a route that moved on during a pop wins over the pop")
    func aRouteThatMovedOnDuringAPopWins() async throws {
        let stack = ShellNavigationController(root: makeTestAppRoot())
        var popped: [Int] = []
        stack.onRoutesPopped = { popped.append($0) }
        stack.setRoutes([.allSessions, .utility(.appSettings)])

        let window = try makeShellWindow(root: stack)
        defer { window.isHidden = true }
        stack.view.layoutIfNeeded()
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stack.viewControllers.count == 2 })

        stack.popViewController(animated: true)
        #expect(
            await waitForMainActorCondition(timeout: .seconds(3)) { stack.transitionCoordinator != nil },
            "the pop never started"
        )
        // Navigation elsewhere: the top is another screen now.
        stack.setRoutes([.allSessions, .utility(.extensions)])

        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) {
                stack.transitionCoordinator == nil && stack.viewControllers.count == 2
            },
            "the newer route did not land: \(stack.viewControllers.count) screens"
        )
        #expect(stack.viewControllers.last?.navigationItem.title == "Extensions" || stack.topViewController is ServerExtensionsViewController,
                "the newer screen is on top: \(String(describing: stack.topViewController))")
        #expect(popped.isEmpty, "a route that moved on is not a pop: \(popped)")
    }

    /// `didShow` reports only a screen that was displayed, so a cancelled back
    /// swipe never sends it. This is the shape of that risk: after the stack's
    /// own transition, a transition it does not own must still apply its routes.
    /// A cancelled swipe cannot be driven deterministically — UIKit's is an
    /// internal edge-pan gesture — so the flag is also cleared by the
    /// transition's own completion, which fires whether it completes or cancels.
    @Test("an own transition does not stop a later transition from applying routes")
    func ownTransitionDoesNotStrandALaterTransition() async throws {
        let stack = ShellNavigationController(root: makeTestAppRoot())
        stack.setRoutes([.allSessions])

        let window = try makeShellWindow(root: stack)
        defer { window.isHidden = true }
        stack.view.layoutIfNeeded()

        // An own transition, run to completion first.
        stack.setRoutes([.allSessions, .utility(.appSettings)])
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            stack.transitionCoordinator == nil && stack.viewControllers.count == 2
        })
        stack.setRoutes([.allSessions])
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) {
            stack.transitionCoordinator == nil && stack.viewControllers.count == 1
        })

        // A modal closing over the stack: its dismissal is not this stack's
        // transition and never reports a `didShow` here.
        stack.present(UIViewController(), animated: false)
        #expect(await waitForMainActorCondition(timeout: .seconds(5)) { stack.presentedViewController != nil })
        stack.dismiss(animated: true)
        #expect(
            await waitForMainActorCondition(timeout: .seconds(3)) { stack.transitionCoordinator != nil },
            "the dismissal transition never started"
        )
        stack.setRoutes([.allSessions, .utility(.appSettings)])

        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { stack.viewControllers.count == 2 },
            "the routes set during a foreign transition were stranded: \(stack.viewControllers.count) screens"
        )
    }

    private func makeShellWindow(root: UIViewController) throws -> UIWindow {
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "the shell stack tests need the test host's window scene"
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root
        window.makeKeyAndVisible()
        return window
    }
}

/// A UIKit screen with modal slots, as the chat and its composer have.
/// `upper` is released first: it closes while `lower` asks to close too.
@MainActor
private final class ModalOwnerScreen: UIViewController {
    let upper = RouterModalPresenter()
    let lower = RouterModalPresenter()

    override func viewDidLoad() {
        super.viewDidLoad()
        upper.anchor = self
        lower.anchor = self
    }
}

/// One router modal slot whose state a test sets, the way a screen sets its
/// own in `updateProperties()`.
@MainActor
private final class ModalSlotScreen: UIViewController {
    let slot = RouterModalPresenter()
    private let root = makeTestAppRoot()
    private(set) var dismissals = 0
    private(set) var clears = 0
    private(set) var presentedID: AnyHashable?

    override func viewDidLoad() {
        super.viewDidLoad()
        slot.anchor = self
    }

    /// The slot's new state: an `id` presents `presentation` around a fresh
    /// screen, nil dismisses.
    func show(
        _ id: AnyHashable?,
        _ presentation: ModalPresentation = .sheet,
        source: UIView? = nil,
        screen makeScreen: @escaping () -> UIViewController = { UIViewController() }
    ) {
        presentedID = id
        slot.update(
            id: id,
            presentation: presentation,
            source: source,
            root: root,
            onDismiss: { [weak self] in self?.dismissals += 1 },
            clear: { [weak self] in
                self?.clears += 1
                self?.presentedID = nil
            },
            screen: { .controller(makeScreen) }
        )
    }
}

// MARK: - Helpers

/// The workspace shell's UIKit stack under `controller`.
@MainActor
private func shellStack(in controller: UIViewController?) -> ShellNavigationController? {
    guard let controller else { return nil }
    if let stack = controller as? ShellNavigationController {
        return stack
    }
    return controller.children.lazy.compactMap(shellStack(in:)).first
}

/// Animated pushes only finish in a window on the test host's scene.
@MainActor
private func showInWindow(_ controller: UIViewController) throws -> UIWindow {
    let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
        "router tests need the test host's window scene"
    )
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.view.layoutIfNeeded()
    return window
}

@MainActor
private func hide(_ window: UIWindow) {
    window.rootViewController?.dismiss(animated: false)
    window.isHidden = true
    window.rootViewController = nil
}

@MainActor
private func isSettled(_ presented: UIViewController?) -> Bool {
    guard let presented else { return false }
    return !presented.isBeingPresented && presented.viewIfLoaded?.window != nil
}

/// Theme stores persist mode and theme ids; restore what the test changed.
@MainActor
private func withCleanThemeDefaults(_ body: @MainActor () async throws -> Void) async rethrows {
    let originalThemeID = ThemeRuntimeState.currentThemeID()
    let keys = [
        ThemeID.storageKey,
        "\(AppIdentifiers.subsystem).theme.mode",
        "\(AppIdentifiers.subsystem).theme.light.id",
        "\(AppIdentifiers.subsystem).theme.dark.id",
    ]
    let originals = Dictionary(uniqueKeysWithValues: keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
    for key in keys {
        UserDefaults.standard.removeObject(forKey: key)
    }
    defer {
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
            if let value = originals[key], let value {
                UserDefaults.standard.set(value, forKey: key)
            }
        }
        ThemeRuntimeState.setThemeID(originalThemeID)
    }
    try await body()
}
