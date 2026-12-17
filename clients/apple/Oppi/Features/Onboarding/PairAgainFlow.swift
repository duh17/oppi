import UIKit

/// Pair Again: the app's one pairing flow (Add Server), opened for the server
/// whose pairing the server refused, with that server's address filled in so a
/// new code from `oppi pair` is all it needs. Every unpaired surface calls this,
/// so pairing is never rebuilt per screen.
@MainActor
enum PairAgainFlow {
    static func present(for server: PairedServer, root: AppRootEnvironment) {
        guard let window = root.navigation.window, let controller = window.rootViewController else { return }
        present(for: server, from: Router.topPresenter(from: controller), root: root)
    }

    /// For a caller that holds the window's navigation but not its app root (a
    /// sidebar menu): the root is the one above the screen it presents from.
    static func present(for server: PairedServer, navigation: SceneNavigation) {
        guard let window = navigation.window, let controller = window.rootViewController else { return }
        let presenter = Router.topPresenter(from: controller)
        guard let root = AppRootEnvironment.near(presenter) else { return }
        present(for: server, from: presenter, root: root)
    }

    static func present(
        for server: PairedServer,
        from presenter: UIViewController,
        root: AppRootEnvironment,
        localUnixSocketPairing: Bool = PlatformCapabilities.localUnixSocketPairing
    ) {
        if server.resolvedScheme == .unix, localUnixSocketPairing {
            weak var presentedController: MacServerSettingsViewController?
            let controller = MacServerSettingsViewController(
                agent: BundledServerAgent.current,
                localConnection: MacServerSettingsViewController.LocalConnection(
                    status: { [coordinator = root.coordinator] in
                        LocalServerPairingService.shared.status(in: coordinator)
                    },
                    connect: { [coordinator = root.coordinator, navigation = root.navigation] in
                        _ = try await LocalServerPairingService.shared.connectManually(
                            coordinator: coordinator,
                            navigation: navigation
                        )
                        if let controller = presentedController {
                            Router.finish(controller)
                        }
                    }
                ),
                showsCloseButton: true
            )
            presentedController = controller
            Router.present(
                controller,
                presentation: .sheet.inNavigation(),
                from: presenter,
                theme: root.themeStore
            )
            return
        }
        Router.present(
            OnboardingViewController(
                root: root,
                mode: .addServer,
                suggestedAddress: server.baseURL?.absoluteString
            ),
            presentation: .sheet,
            from: presenter,
            theme: root.themeStore
        )
    }
}
