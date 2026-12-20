import UIKit

/// MCP Servers: one page for every host, its host switcher in the bar as on Providers and Models. On iPhone and iPad
/// every host's page leads with the Phone row (`PhoneToolsEntry`), the device's own phone tools; then each host shows
/// its own servers:
///
/// - a paired server: its own MCP Servers view, the view it lists for `ServerFeature.mcp`, drawn by
///   `PluginScreenViewController` (its servers, Add, sign-in) under the Phone row; while it lists none, the Phone row
///   and why (`McpServersStatePageViewController`);
/// - This iPhone: the servers its own sessions call (`SettingsDeviceMcpViewController`), only while the MCP Servers
///   experiment is on (`SettingsCatalog.experimentDeviceMcp`); the Phone row always. Its sidebar always lists this page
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
            return SettingsDeviceMcpViewController(service: .shared, settings: root.settings)
        }
        let connection = Self.connection(of: server, root: root)
        guard let entry = connection?.pluginEntry(for: .mcp, scope: "server") else {
            return McpServersStatePageViewController { [weak connection] in
                LoadStatePageViewController.serverView(
                    title: String(localized: "MCP Servers"), connection: connection, root: root, feature: .mcp
                )
            }
        }
        return PluginScreenViewController(
            entry: entry.id, page: "list", title: entry.title, root: root, connection: connection,
            leadRow: PhoneToolsEntry.shows ? PhoneToolsEntry.leadRow : nil
        )
    }

    /// A server's page is stale once the view it lists for MCP Servers changes (turned off, or its plugins loaded).
    /// This iPhone's page reads its experiment itself.
    override func shouldReplace(_ page: UIViewController, for server: PairedServer) -> Bool {
        if DeviceHostIdentity.isDeviceHost(server.id) { return false }
        let listed = Self.connection(of: server, root: root)?.pluginEntry(for: .mcp, scope: "server")?.id
        return listed != (page as? PluginScreenViewController)?.entry
    }

    /// The host switcher: every paired server, and This iPhone. Each host's page puts it in the route's bar.
    override var hostSwitcherItem: UIBarButtonItem? {
        guard let id = pinnedServerId, let server = root.coordinator.serverStore.server(for: id) else { return nil }
        return switcher.item(server: server, destination: nil, root: root, traits: traitCollection)
    }

    override func updateProperties() {
        super.updateProperties()
        followHostPlace()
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
}

/// A server's MCP Servers page while the server lists no MCP Servers view: the Phone row (`PhoneToolsEntry`), then
/// why there is no list (`LoadStatePageViewController.serverView`): loading, switched off, or a server too old. A
/// refused pairing, whose two actions a state row cannot carry, takes the whole page, as every state does on the Mac,
/// which has no Phone row. The state is read on each pass, so what it reads changing redraws it. The bar holds the
/// route's host switcher.
final class McpServersStatePageViewController: ListScreenController<McpServersStatePageViewController.Section, McpServersStatePageViewController.Item> {
    enum Section: Hashable, Sendable { case phone, state }
    enum Item: Hashable, Sendable { case phone }

    private let state: @MainActor () -> LoadState

    init(state: @escaping @MainActor () -> LoadState) {
        self.state = state
        super.init(title: String(localized: "MCP Servers"), listIdentifier: "mcpServers.state.list", footers: true)
    }

    override func updateProperties() {
        super.updateProperties()
        let switcher = (parent as? any PinnedServerRouting)?.hostSwitcherItem
        ListScreen.setBarItems(trailing: [switcher].compactMap(\.self), leading: [], on: pinnedRouteNavigationItem)
    }

    override func sections() -> [ListSection<Section, Item>] {
        let state = state()
        if case .unpaired = state { return [] }
        guard PhoneToolsEntry.shows else { return [] }
        return [
            ListSection(.phone, footer: PhoneToolsEntry.footer, items: [.phone]),
            ListSection(.state, items: [], state: ListStateRow(state: state, identifier: "mcpServers.state")),
        ]
    }

    override func wholeScreenState() -> LoadState? { state() }

    override func inputs(of item: Item) -> AnyHashable { AnyHashable(PhoneToolsEntry.value) }

    private lazy var phoneRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        PhoneToolsEntry.configure(cell, from: self)
    }

    override func prepareRegistrations() {
        _ = phoneRow
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueConfiguredReusableCell(using: phoneRow, for: indexPath, item: item)
    }
}
