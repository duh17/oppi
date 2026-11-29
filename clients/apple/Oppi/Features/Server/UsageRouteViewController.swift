import UIKit

/// The shell's `.utility(.manageServers)` route: Usage for the visible server. A server that
/// serves the Usage live document (`HostSwitcherDestination.usageOpensDocument`) gets that
/// document, pinned to it; any other (before 0.57) gets the app's own Usage page.
///
/// The native page is temporary. After the next App Store release, as with the old panel
/// renderer, delete it with everything it is the only reader of: `UsageViewController`,
/// `UsageModel`, `UsageViews`, `UsageCharts`, this route's native branch and `shouldReplace`,
/// `HostSwitcherDestination.usageOpensDocument`, `ServerInfo.ScreensCapability.entries`, and the
/// `screens:` argument of `setSplitStreamCapabilitiesForTesting`. The server's
/// `capabilities.screens.entries` goes once no supported app reads it. From then an app against
/// an older server says the server does not have the page.
///
/// One rule for the Server area (`PinnedServerRouteViewController`): each page is pinned to one
/// server, with its own model, requests or watch, and this route replaces the page when the
/// visible server changes, or when that server starts or stops serving the document. With no
/// server paired it offers Add Server.
@MainActor
final class UsageRouteViewController: PinnedServerRouteViewController<UIViewController> {
    init(root: AppRootEnvironment) {
        super.init(
            root: root,
            openedServerId: nil,
            title: HostSwitcherDestination.usage.title,
            makePage: { usagePage(for: $0, root: root) }
        )
    }

    /// A known answer that differs from the page shown. Capabilities not loaded yet, or reset
    /// with the transport, keep the page.
    override func shouldReplace(_ page: UIViewController, for server: PairedServer) -> Bool {
        guard let capabilities = root.coordinator.connectionOrStandIn(for: server.id).serverCapabilities else {
            return false
        }
        return (page is PluginScreenViewController) != HostSwitcherDestination.usageOpensDocument(capabilities)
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

/// `server`'s Usage: the document, watched over that server's connection, where it serves it;
/// else the native page. A server with no connection yet has no capabilities, so native.
@MainActor
private func usagePage(for server: PairedServer, root: AppRootEnvironment) -> UIViewController {
    let connection = root.coordinator.connectionOrStandIn(for: server.id)
    guard HostSwitcherDestination.usageOpensDocument(connection.serverCapabilities) else {
        return UsageViewController(server: server, root: root)
    }
    // The server's pill goes in this route's bar (`pinnedRouteNavigationItem`).
    return PluginScreenViewController(
        entry: HostSwitcherDestination.usageScreen, page: "list",
        title: HostSwitcherDestination.usage.title, root: root,
        serverMenu: .usage, connection: connection
    )
}
