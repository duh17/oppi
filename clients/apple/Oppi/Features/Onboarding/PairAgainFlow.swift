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

    private static func present(
        for server: PairedServer,
        from presenter: UIViewController,
        root: AppRootEnvironment
    ) {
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
