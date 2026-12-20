import UIKit

// The shell's route screens. UIKit owns the stacks (`ShellRouter.swift`,
// `WorkspaceShellController.swift`); every route is a UIKit screen, built here.

/// The shell's UIKit screens: one per route, plus the covers and placeholders
/// the shell shows in their place.
@MainActor
enum ShellRouteScreens {
    /// The screen a leaf's route shows. A side leaf's `.entry` is its content
    /// (`PaneSplitScreens`), which reports back into the leaf's route; the
    /// window's own stack shows a linked or restored entry through its leaf
    /// state until its content can open.
    static func make(_ route: WorkspaceStackRouteElement, root: AppRootEnvironment, side: PaneSplitScreens.Actions? = nil) -> UIViewController {
        switch route {
        case .allSessions:
            return SessionInboxViewController(root: root)
        case .workspace(let target):
            return WorkspaceDetailViewController(root: root, target: target)
        case .session(let target):
            return ChatRouteViewController(target: target, root: root)
        case .fileBrowser(let target):
            return FileBrowserViewController(root: root, target: target)
        case .linkedFile(let target):
            return WorkspaceLinkedFileViewController(target: target, root: root)
        case .chatReader(let target):
            return ChatReaderViewController(target: target, root: root)
        case .workspaceConfiguration(let target):
            return WorkspaceSettingsViewController(serverId: target.serverId, workspace: target.workspace, root: root)
        case .utility(let target):
            return utilityScreen(target, root: root)
        case .serverDetails(let target):
            return ServerSettingsRouteViewController(target: target, root: root)
        case .modelProviders(let target):
            // Keyed by the route, not the visible host: a host-pill switch
            // reloads in place and keeps a live provider sign-in.
            return ModelProvidersViewController(target: target, root: root)
        case .models(let target):
            // Keyed by the route, as Providers is: a host-pill switch reloads in place.
            return ModelsViewController(target: target, root: root)
        case .serverResourceDetail(let target):
            return ServerExtensionDetailViewController(target: target, root: root)
        case .entry(let entry):
            if let side { return PaneSplitScreens.make(entry, root: root, actions: side) }
            return entryScreen(entry, root: root)
        case .terminal(let target):
            let screen = target.screen
            if screen.traitOverrides.appRootEnvironment == nil {
                screen.traitOverrides.appRootEnvironment = root
            }
            return screen
        }
    }

    /// An entry the window's own stack shows: a workspace's Git or a commit
    /// (pushed, with Back to close it), else its leaf state, which hands its
    /// place to the content once it can open.
    private static func entryScreen(_ entry: PaneStackEntry, root: AppRootEnvironment) -> UIViewController {
        // A pushed page's own close pops it.
        weak var pushed: UIViewController?
        if let git = PaneGitScreens.screen(for: entry, root: root, inPane: false, close: { if let pushed { Router.finish(pushed) } }) {
            pushed = git
            return git
        }
        if let stream = LiveStreamScreens.screen(for: entry, root: root) { return stream }
        if let view = PluginViewScreens.screen(for: entry, root: root, close: nil) { return view }
        return PaneLeafStateViewController(entry: entry, root: root)
    }

    private static func utilityScreen(_ target: WorkspaceUtilityNavTarget, root: AppRootEnvironment) -> UIViewController {
        switch target {
        case .pinned:
            return AppPlaceRouteViewController(target: target, title: String(localized: "Pinned"), root: root)
        case .sshTerminal:
            let screen = SSHTerminalHostListViewController()
            screen.traitOverrides.appRootEnvironment = root
            return screen
        case .rex:
            return PaneSplitScreens.rex(root: root)
        case .schedules:
            return SchedulesViewController(root: root)
        case .agents:
            return AgentListViewController(root: root)
        case .pluginScreen(let entry):
            let listed = root.windowConnection?.serverCapabilities?.pluginSidebar?.first { $0.id == entry }
            // A host's MCP Servers view is one host of the MCP Servers page. This iPhone's is named before its
            // capabilities may have loaded (Settings › Experiments opens it), and it serves no plugin page.
            if listed?.feature == ServerFeature.mcp.rawValue || entry == DeviceHostServer.mcpServersViewId {
                return McpServersRouteViewController(root: root, placeEntry: entry)
            }
            return PluginScreenViewController(entry: entry, page: "list", title: listed?.title ?? "", root: root, showsHost: true)
        case .appSettings:
            return SettingsRootViewController(root: root)
        case .serverMenuView(let view):
            return PluginScreenViewController(
                entry: view.id, page: "list", title: view.title, root: root, showsHost: true,
                serverMenu: .view(view)
            )
        case .extensions:
            return ServerExtensionsViewController(root: root)
        }
    }

    /// Newer content for the same screen (a refreshed workspace). The main
    /// pane's sidebar button is the stack's, not the screen's.
    static func update(_ screen: UIViewController, route: WorkspaceStackRouteElement) {
        if let detail = screen as? WorkspaceDetailViewController, case .workspace(let target) = route {
            detail.update(workspace: target.workspace)
        }
    }

    /// The workspace list beneath the compact stack.
    static func drawerSidebar(root: AppRootEnvironment, onSelect: @escaping () -> Void) -> UIViewController {
        WorkspaceSidebarViewController(root: root, onSelect: onSelect)
    }

    static func serverLockCover(serverId: String, root: AppRootEnvironment) -> UIViewController {
        let serverStore = root.coordinator.serverStore
        return ScopedLockCoverViewController(
            target: .server(serverId),
            titleSource: { serverStore.server(for: serverId)?.name ?? String(localized: "Server") },
            accessory: LockedServerSwitchButton(root: root)
        )
    }

    /// A locked session's cover in place of its chat.
    static func sessionLockCover(target: ScopedLockTarget, title: String) -> UIViewController {
        ScopedLockCoverViewController(target: target, title: title)
    }

    /// A session route waiting for its server.
    static func connecting(root: AppRootEnvironment) -> UIViewController {
        ConnectingViewController(root: root)
    }
}

/// "Connecting…" on the theme's page background, until the route's server is up.
private final class ConnectingViewController: UIViewController {
    private let root: AppRootEnvironment

    init(root: AppRootEnvironment) {
        self.root = root
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    override func updateProperties() {
        super.updateProperties()
        // Observation tracking re-runs this when the theme changes.
        contentUnavailableConfiguration = UIContentUnavailableConfiguration.loadState(
            .connecting,
            palette: ThemeRuntimeState.currentPalette(),
            background: root.themeStore.backgroundColor
        )
    }
}
