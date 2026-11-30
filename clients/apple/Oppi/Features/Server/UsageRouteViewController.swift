import UIKit

/// The shell's `.utility(.manageServers)` route: the app's own Usage page for the visible server.
/// The server menu offers it only for a server from before placements
/// (`HostSwitcherDestination.menuItems`); a newer server lists its Usage view there instead.
///
/// The native page is temporary. Once no supported server predates placements, delete it with
/// everything it is the only reader of: this route, `UsageViewController`, `UsageModel`,
/// `UsageViews`, `UsageCharts`, and `HostSwitcherDestination.usage`.
///
/// One rule for the Server area (`PinnedServerRouteViewController`): each page is pinned to one
/// server, with its own model and requests, and this route replaces the page when the visible
/// server changes. With no server paired it offers Add Server.
@MainActor
final class UsageRouteViewController: PinnedServerRouteViewController<UsageViewController> {
    init(root: AppRootEnvironment) {
        super.init(
            root: root,
            openedServerId: nil,
            title: HostSwitcherDestination.usage.title,
            makePage: { UsageViewController(server: $0, root: root) }
        )
    }

    override func unavailableContent(palette: ThemePalette) -> UIContentUnavailableConfiguration {
        var content = UIContentUnavailableConfiguration.loadState(
            .empty(
                title: String(localized: "No Servers"),
                systemImage: "server.rack",
                message: String(localized: "Pair a server to view usage.")
            ),
            palette: palette
        )
        content.setProminentButton(String(localized: "Add Server")) { [weak self] in self?.addServer() }
        return content
    }

    private func addServer() {
        Router.present(
            OnboardingViewController(root: root, mode: .addServer),
            presentation: .sheet,
            from: self,
            theme: root.themeStore
        )
    }
}
