import Foundation
import Testing
import UIKit
@testable import Oppi

/// The window root's launch content: which screen `AppRootViewController`
/// installs for the launch phase, and what it comes back to after a
/// window-covering modal closes.
@MainActor
@Suite("App root launch", .serialized, .timeLimit(.minutes(1)))
struct AppRootLaunchTests {
    /// The control for the test below: the same launch with no What's New over
    /// it. A red control means the empty stack is the test host's, not the app's.
    @Test("the shell the launch resolved to mounts its session list with no cover")
    func launchWithoutWhatsNewMountsTheInbox() async throws {
        let shown = try showRoot()
        let root = shown.root
        let app = shown.app
        let window = shown.window
        let expectsSplit = shown.expectsSplit
        defer { hide(window) }

        app.root.navigation.app.revealPairedServerShell()
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { root.children.contains { $0 is WorkspaceShellController } },
            "no shell under the root: \(childKinds(of: root))"
        )
        let shell = try #require(root.children.first { $0 is WorkspaceShellController })
        expectLayout(of: shell, expectsSplit: expectsSplit)
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { descendants(of: shell).contains { $0 is SessionInboxViewController } },
            "the shell mounted no session list: \(descendantKinds(of: shell))"
        )
    }

    /// The bootstrap asks for What's New before it reveals the shell, so the
    /// cover is up while the launch resolves.
    @Test("the shell the launch resolved to shows once What's New is dismissed")
    func whatsNewDismissalRevealsTheShell() async throws {
        let shown = try showRoot()
        let root = shown.root
        let app = shown.app
        let window = shown.window
        let expectsSplit = shown.expectsSplit
        defer { hide(window) }
        #expect(
            root.children.contains { $0 is LaunchBackdropViewController },
            "the launch phase did not start on the backdrop: \(childKinds(of: root))"
        )

        app.root.navigation.app.showWhatsNew = true
        // The slot presents within a few run-loop turns; the animated cover
        // then takes as long as the machine needs, so wait for its transition
        // to end rather than for a wall-clock budget.
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { root.presentedViewController is WhatsNewViewController },
            "What's New was not presented: \(String(describing: root.presentedViewController))"
        )
        let whatsNew = try #require(root.presentedViewController as? WhatsNewViewController)
        await transitionEnd(of: whatsNew)
        #expect(!whatsNew.isBeingPresented && whatsNew.viewIfLoaded?.window != nil, "What's New did not settle on screen")

        // The launch resolves behind the cover.
        app.root.navigation.app.revealPairedServerShell()

        // What's New's Done button.
        Router.finish(whatsNew)
        await transitionEnd(of: whatsNew)
        #expect(root.presentedViewController == nil, "What's New is still up: \(String(describing: root.presentedViewController))")
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { root.children.contains { $0 is WorkspaceShellController } },
            "the root came back showing \(childKinds(of: root))"
        )
        let shell = try #require(root.children.first { $0 is WorkspaceShellController })
        expectLayout(of: shell, expectsSplit: expectsSplit)
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { descendants(of: shell).contains { $0 is SessionInboxViewController } },
            "the shell mounted no session list: \(descendantKinds(of: shell))"
        )
    }

    @Test("with no server the root shows onboarding, the local home once chosen, and the shell once a pairing commits")
    func noServerContentFollowsTheLocalChoice() async throws {
        let shown = try showRoot(paired: false)
        let root = shown.root
        let state = shown.app.root.navigation.app
        let serverStore = shown.app.root.coordinator.serverStore
        defer { hide(shown.window) }

        state.showOnboarding = true
        state.launchPhase = .ready
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { root.children.contains { $0 is OnboardingViewController } },
            "no onboarding under the root: \(childKinds(of: root))"
        )

        state.localModeChosen = true
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { showsLocalHome(root) },
            "no local home under the root: \(descendantKinds(of: root))"
        )

        // Connect a Computer's pairing commits once its server is connected,
        // and the shell opens under the sheet.
        serverStore.replaceServersForPreview([try Self.server()])
        state.showOnboarding = false
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { root.children.contains { $0 is WorkspaceShellController } },
            "the pairing left the root showing \(childKinds(of: root))"
        )

        // Removing the last server in Settings comes back to the local home.
        serverStore.replaceServersForPreview([])
        state.showOnboarding = true
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { showsLocalHome(root) },
            "removing the last server left the root showing \(childKinds(of: root))"
        )
    }

    /// `addServerReady` saves the server before its connection is ready, and
    /// removes it again when the connection fails closed. The pairing never
    /// commits, so the person stays on the local home throughout.
    @Test("a server saved, then removed by a failed connection, leaves the local home showing")
    func failedPairingKeepsTheLocalHome() async throws {
        let shown = try showRoot(paired: false)
        let root = shown.root
        let state = shown.app.root.navigation.app
        let serverStore = shown.app.root.coordinator.serverStore
        defer { hide(shown.window) }

        state.localModeChosen = true
        state.launchPhase = .ready
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { showsLocalHome(root) },
            "no local home under the root: \(descendantKinds(of: root))"
        )

        serverStore.replaceServersForPreview([try Self.server()])
        root.updatePropertiesIfNeeded()
        #expect(showsLocalHome(root), "a saved, unconnected server left the local home: \(childKinds(of: root))")

        serverStore.replaceServersForPreview([])
        root.updatePropertiesIfNeeded()
        #expect(showsLocalHome(root), "the failed pairing left the root showing \(childKinds(of: root))")
        #expect(state.showOnboarding, "the failed pairing left onboarding for a shell with no server")
    }

    @Test("first-run onboarding keeps its Connected beat over a just-saved server")
    func onboardingStaysUntilItLeavesItself() async throws {
        let shown = try showRoot(paired: false)
        let root = shown.root
        let state = shown.app.root.navigation.app
        defer { hide(shown.window) }

        state.showOnboarding = true
        state.launchPhase = .ready
        #expect(
            await waitForMainActorCondition(timeout: .seconds(5)) { root.children.contains { $0 is OnboardingViewController } },
            "no onboarding under the root: \(childKinds(of: root))"
        )
        shown.app.root.coordinator.serverStore.replaceServersForPreview([try Self.server()])
        root.updatePropertiesIfNeeded()
        #expect(root.children.contains { $0 is OnboardingViewController }, "a saved server left onboarding before its Connected beat")
        #expect(state.showOnboarding, "a saved server left onboarding before its Connected beat")
    }

    // MARK: Fixtures

    /// Which layout the window's size and traits ask for, so the profile in use
    /// decides: the iPad profile covers the split's detail stack, which sets its
    /// routes the same way the drawer's stack does.
    private func expectLayout(of shell: UIViewController, expectsSplit: Bool) {
        let mounted = descendants(of: shell).contains { expectsSplit ? $0 is WorkspaceSplitController : $0 is WorkspaceDrawerController }
        #expect(mounted, "the shell mounted no \(expectsSplit ? "split" : "drawer") layout: \(descendantKinds(of: shell))")
    }

    /// A paired launch that has not resolved yet, in a window, as
    /// `OppiApp.startApp()` leaves it before `revealPairedServerShell()`.
    private struct ShownRoot {
        let root: AppRootViewController
        let app: OppiApp
        let window: UIWindow
        let expectsSplit: Bool
    }

    private static func server() throws -> PairedServer {
        try #require(PairedServer(from: ServerCredentials(
            host: "launch.root.test",
            port: 7749,
            token: "sk_test",
            name: "Launch",
            scheme: .https,
            serverFingerprint: "sha256:root-launch",
            tlsCertFingerprint: "sha256:root-launch-leaf"
        )))
    }

    private func showRoot(paired: Bool = true) throws -> ShownRoot {
        let app = OppiApp()
        if paired {
            let server = try Self.server()
            app.root.coordinator.serverStore.replaceServersForPreview([server])
            app.root.coordinator.activatePairedServerShell(server)
        }

        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "the launch tests need the test host's window scene"
        )
        let window = UIWindow(windowScene: scene)
        // Regular width and height resolves the split layout, which sets its
        // detail stack's routes the same way the drawer does; the iPad profile
        // covers that path with this same test.
        let traits = window.traitCollection
        let regular = traits.horizontalSizeClass == .regular && traits.verticalSizeClass == .regular
        window.frame = CGRect(origin: .zero, size: regular ? CGSize(width: 1024, height: 768) : CGSize(width: 390, height: 844))
        let root = AppRootViewController(app: app)
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.view.layoutIfNeeded()
        let expectsSplit = WorkspaceNavigationPresentation.resolve(
            horizontalSizeClass: traits.horizontalSizeClass,
            verticalSizeClass: traits.verticalSizeClass,
            size: window.frame.size
        ) == .split
        return ShownRoot(root: root, app: app, window: window, expectsSplit: expectsSplit)
    }

    private func showsLocalHome(_ root: AppRootViewController) -> Bool {
        root.children.contains { ($0 as? UINavigationController)?.viewControllers.first is LocalHomeViewController }
    }

    /// The classes of the children the root installed.
    private func childKinds(of root: UIViewController) -> String {
        root.children.isEmpty ? "nothing" : root.children.map { String(describing: type(of: $0)) }.joined(separator: ", ")
    }

    private func descendantKinds(of root: UIViewController) -> String {
        descendants(of: root).map { String(describing: type(of: $0)) }.joined(separator: ", ")
    }

    /// `parent` and every view controller under it, including the screens of
    /// the navigation stacks it mounts.
    private func descendants(of parent: UIViewController) -> [UIViewController] {
        let stacks = (parent as? UINavigationController)?.viewControllers ?? []
        return stacks + parent.children + parent.children.flatMap(descendants)
    }

    private func hide(_ window: UIWindow) {
        window.rootViewController?.dismiss(animated: false)
        window.isHidden = true
        window.rootViewController = nil
    }

    /// Returns once `controller`'s presentation or dismissal transition has
    /// ended, or at once when none is running. A coordinator that cannot
    /// queue the completion has already ended its transition.
    private func transitionEnd(of controller: UIViewController) async {
        guard let transition = controller.transitionCoordinator else { return }
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            if !transition.animate(alongsideTransition: nil, completion: { _ in finished.resume() }) {
                finished.resume()
            }
        }
    }
}
