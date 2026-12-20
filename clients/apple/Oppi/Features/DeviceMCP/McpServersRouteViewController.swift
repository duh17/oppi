import UIKit

/// MCP Servers: one page for every host, its host switcher in the bar as on Providers and Models. Each host shows its
/// own servers:
///
/// - a paired server: its own MCP Servers view, the view it lists for `ServerFeature.mcp`, drawn by
///   `PluginScreenViewController` (its servers, Add, sign-in);
/// - This iPhone: the servers its own sessions call (`SettingsDeviceMcpViewController`). It is a host here only while
///   the MCP Servers experiment is on (`PlatformCapabilities.deviceMcp`), and then lists this page in its sidebar too
///   (`DeviceHostServer.deviceHostSidebar`).
///
/// The page is a sidebar place and follows the window's server (`PinnedServerRouteViewController`): its switcher
/// changes the window's server, and the new host's sidebar row is then the page's place. Settings › Experiments › MCP
/// Servers makes This iPhone the window's server and opens its row (`DeviceHostServer.mcpServersViewId`).
@MainActor
final class McpServersRouteViewController: PinnedServerRouteViewController<UIViewController> {
    private let switcher = PinnedServerSwitcher()
    /// The sidebar entry this page is the place of.
    private let placeEntry: String
    /// The page asked the window to make another entry its place; this route is on its way out.
    private var movedPlace = false

    /// The page for the window's server, as the place of sidebar entry `placeEntry`.
    init(root: AppRootEnvironment, placeEntry: String) {
        self.placeEntry = placeEntry
        super.init(root: root, openedServerId: nil, title: String(localized: "MCP Servers")) { server in
            Self.page(for: server, root: root)
        }
    }

    /// Settings › Experiments › MCP Servers: makes This iPhone the window's server, as the host switcher does (from
    /// the local home, as its This iPhone button does), then opens This iPhone's MCP Servers row. Nothing while
    /// This iPhone is off.
    static func openOnThisDevice(root: AppRootEnvironment, fromLocalHome: Bool) {
        let coordinator = root.coordinator
        let navigation = root.navigation
        guard let device = coordinator.serverStore.server(for: DeviceHostIdentity.serverId) else { return }
        let place = NavigationDestination.place(.utility(.pluginScreen(DeviceHostServer.mcpServersViewId)))
        guard !fromLocalHome else {
            navigation.openDeviceHost(coordinator: coordinator)
            navigation.open(place)
            return
        }
        var switcher = HostSwitcherModel(
            coordinator: coordinator, serverStore: coordinator.serverStore, navigation: navigation,
            current: device, destination: nil
        )
        switcher.onSwitch = { _ in navigation.open(place) }
        switcher.switchHost(device)
    }

    private static func page(for server: PairedServer, root: AppRootEnvironment) -> UIViewController {
        if DeviceHostIdentity.isDeviceHost(server.id) {
            guard PlatformCapabilities.deviceMcp else {
                return LoadStatePageViewController(root: root) { Self.deviceOff }
            }
            return SettingsDeviceMcpViewController(service: .shared)
        }
        let connection = Self.connection(of: server, root: root)
        guard let entry = connection?.pluginEntry(for: .mcp, scope: "server") else {
            return LoadStatePageViewController(root: root) { [weak connection] in
                LoadStatePageViewController.serverView(
                    title: String(localized: "MCP Servers"), connection: connection, root: root, feature: .mcp
                )
            }
        }
        return PluginScreenViewController(
            entry: entry.id, page: "list", title: entry.title, root: root, connection: connection
        )
    }

    /// This iPhone while its MCP Servers experiment is off.
    private static var deviceOff: LoadState {
        .empty(
            title: String(localized: "MCP Servers Is Off"),
            systemImage: IconRole.entityMcpServer.appleName,
            message: String(localized: "Turn on MCP Servers in Settings \u{203A} Experiments to add servers This \(PlatformCapabilities.deviceName)\u{2019}s sessions use.")
        )
    }

    /// A host's page is stale once what it shows changes: This iPhone's experiment, or the view a server lists for
    /// MCP Servers (turned off, or its plugins loaded).
    override func shouldReplace(_ page: UIViewController, for server: PairedServer) -> Bool {
        if DeviceHostIdentity.isDeviceHost(server.id) {
            return (page is SettingsDeviceMcpViewController) != PlatformCapabilities.deviceMcp
        }
        let listed = Self.connection(of: server, root: root)?.pluginEntry(for: .mcp, scope: "server")?.id
        return listed != (page as? PluginScreenViewController)?.entry
    }

    /// The host switcher: every paired server, This iPhone only while its experiment is on. A host's page puts it in
    /// its own bar; the route's bar shows it for a page with no bar of its own.
    override var hostSwitcherItem: UIBarButtonItem? {
        guard let id = pinnedServerId, let server = root.coordinator.serverStore.server(for: id) else { return nil }
        return switcher.item(
            server: server, destination: nil, listsDeviceHost: PlatformCapabilities.deviceMcp,
            root: root, traits: traitCollection
        )
    }

    override func updateProperties() {
        super.updateProperties()
        followHostPlace()
        guard page is LoadStatePageViewController || page == nil else { return }
        let trailing = hostSwitcherItem.map { [$0] } ?? []
        if !(navigationItem.rightBarButtonItems ?? []).elementsEqual(trailing, by: ===) {
            navigationItem.rightBarButtonItems = trailing
        }
    }

    /// The window moved to a host whose sidebar lists MCP Servers under another entry: that entry's row becomes the
    /// page's place, so the sidebar keeps it selected.
    private func followHostPlace() {
        guard let id = pinnedServerId, let server = root.coordinator.serverStore.server(for: id),
              let listed = Self.connection(of: server, root: root)?.pluginEntry(for: .mcp, scope: "server")?.id,
              listed != placeEntry, !movedPlace,
              root.navigation.currentPlace == .utility(.pluginScreen(placeEntry)) else { return }
        movedPlace = true
        // After this pass: the open replaces this route with the new entry's.
        let navigation = root.navigation
        Task { navigation.open(.place(.utility(.pluginScreen(listed)))) }
    }

    /// What the old host's page pushed belongs to that host.
    override func willChangeServer(from page: UIViewController) {
        closePushedScreens()
    }

    /// The new page needs the route's bar again.
    override func willReplace(_ page: UIViewController) {
        setNeedsUpdateProperties()
    }
}
