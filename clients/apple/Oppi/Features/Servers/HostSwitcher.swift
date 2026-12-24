import Foundation
import UIKit

// The server switcher's model and its destinations. `HostSwitcherModel` owns the
// rows and actions; the UIKit menu (`SessionListServerSwitcher`) renders it for the
// session lists, Model Providers, the server's server-menu views, and Server Settings.

enum HostSwitcherDestination: Hashable {
    case inbox
    case modelProviders
    /// The Models page: which model does each job, on a host that serves `/model-jobs`.
    case models
    case serverSettings
    /// A view the server lists in its server menu, drawn by the generic plugin page. The entry
    /// carries all the menu shows; the app never names a view.
    case view(PluginScreenSidebarEntry)

    /// Where an item sorts: the native ones among a server's views by their own `order`, and before
    /// a view of the same order, as the sidebar sorts its places.
    private var menuRank: (order: Double, view: Int) {
        switch self {
        case .modelProviders: (10, 0)
        case .models: (11, 0)
        case .view(let entry): (entry.order, 1)
        default: (100, 0)
        }
    }

    /// The server menu: Providers, Models where the host serves it (`offersModels`), the
    /// views the server lists there (`serverMenu`) by their `order`, then Server Settings; a view the server unlists (Server Metrics while sampling is
    /// off) is not in the list. `serverMenu` is nil for a server from before placements (0.57), one
    /// whose plugins have not loaded yet (it says so with `features_changed` once they have), or
    /// before its `/server/info` arrives: the menu then has the two native items alone.
    static func menuItems(
        serverMenu: [PluginScreenSidebarEntry]?,
        offersServerSettings: Bool = true,
        offersModels: Bool = false
    ) -> [Self] {
        let settings: [Self] = offersServerSettings ? [.serverSettings] : []
        let models: [Self] = offersModels ? [.models] : []
        let items: [Self] = [.modelProviders] + models + (serverMenu ?? []).map(Self.view) + settings
        return items.enumerated()
            .sorted {
                ($0.element.menuRank.order, $0.element.menuRank.view, $0.offset)
                    < ($1.element.menuRank.order, $1.element.menuRank.view, $1.offset)
            }
            .map(\.element)
    }

    var title: String {
        switch self {
        case .inbox: "All Sessions"
        case .modelProviders: "Providers"
        case .models: "Models"
        case .serverSettings: "Server Settings"
        case .view(let entry): entry.title
        }
    }

    var menuTitle: String { title }

    var systemImage: String {
        switch self {
        case .inbox: "tray.full"
        case .modelProviders: "cpu"
        case .models: "square.stack.3d.up"
        case .serverSettings: "gearshape"
        case .view(let entry): entry.icon
        }
    }

    var accessibilityIdentifier: String {
        switch self {
        case .inbox: "hostSwitcher.inbox"
        case .modelProviders: "workspace.modelProviders.open"
        case .models: "hostSwitcher.models"
        case .serverSettings: "hostSwitcher.serverSettings"
        case .view(let entry): "hostSwitcher.view.\(entry.id)"
        }
    }

    /// A view is the same destination by its id, however the server words it now.
    func shouldNavigate(from current: Self) -> Bool {
        if case .view(let entry) = self, case .view(let shown) = current { return entry.id != shown.id }
        return self != current
    }
}

/// The server switcher's one owner: the servers it lists, how each row reads,
/// the connection row, the destinations, and what choosing one does. The
/// UIKit menu (`SessionListServerSwitcher`) only renders it.
@MainActor
struct HostSwitcherModel {
    let coordinator: ConnectionCoordinator
    let serverStore: ServerStore
    let navigation: SceneNavigation
    let current: PairedServer
    /// The destination the screen shows; nil on a page that is none of them (MCP Servers).
    let destination: HostSwitcherDestination?
    var onSwitch: ((PairedServer) -> Void)?

    private var locks: ScopedLockService { .shared }

    func badgeState(for server: PairedServer) -> ServerBadgeConnectionState {
        HostSwitcherBadgeState.make(for: server, coordinator: coordinator)
    }

    var currentLockBadge: ScopedLockState { locks.badge(.server(current.id)) }

    /// The connection of the server the switcher shows, which need not be the active one.
    private var currentConnection: ServerConnection? { coordinator.connection(for: current.id) }

    /// The bar's switcher, on the rail or as the pill. Tests find it by this id and read the
    /// current server from its label.
    static let switcherIdentifier = "server.switcher"

    var accessibilityLabel: String { "Current server: \(current.name)" }

    /// The Connection row: the current server's lane, and a retry when it is not connected.
    /// A server whose pairing it refused offers Pair Again instead: retrying would be
    /// refused the same way.
    var connection: (title: String, icon: IconRole, state: ServerBadgeConnectionState) {
        let state = badgeState(for: current)
        if state == .unpaired {
            return (String(localized: "Pair Again"), state.icon, state)
        }
        let title = ServerConnectionLanePresentation.title(
            server: current,
            connection: currentConnection,
            state: state,
            isPreparing: coordinator.preparingServerIds.contains(current.id)
        )
        return (title, state.icon, state)
    }

    func retryConnection() {
        guard badgeState(for: current) != .connected else { return }
        if badgeState(for: current) == .unpaired {
            return pairAgain()
        }
        let coordinator = coordinator
        let serverId = current.id
        Task { await coordinator.retryServerConnection(serverId) }
    }

    /// Opens the app's pairing flow for this server, ready for a new code.
    func pairAgain() {
        PairAgainFlow.present(for: current, navigation: navigation)
    }

    /// The current server's live streams now (`LiveStreamDirectory`), once it is known to offer
    /// them. Reading it starts the server's first list read; read from `updateProperties()`, it
    /// repaints the switcher whenever the list changes.
    var liveStreams: LiveStreamIndicator {
        guard let connection = currentConnection,
              connection.serverCapabilities?.offers(.liveStreams) == true else { return .none }
        return LiveStreamIndicator(streams: connection.liveStreams.all(api: connection.apiClient))
    }

    /// Stops stream `name` on the current server: pauses it, as Stop Stream in its viewer does,
    /// so its publisher is disconnected and refused until someone resumes it. The list is read
    /// again once the server answers, so the indicator does not wait for `live_streams_changed`;
    /// a refusal shows on the window's front screen.
    func stopLiveStream(_ name: String) {
        let connection = currentConnection
        let window = navigation.window
        Task {
            do {
                guard let connection, let api = connection.apiClient else { throw URLError(.notConnectedToInternet) }
                try await api.setLiveStreamPaused(name: name, paused: true)
                await connection.liveStreams.refresh(api: api)
            } catch {
                window?.rootViewController.map(Router.topPresenter(from:))?.errorAlerts.show(
                    title: String(localized: "Couldn\u{2019}t Stop Stream"),
                    message: error.localizedDescription
                )
            }
        }
    }

    var destinations: [HostSwitcherDestination] {
        HostSwitcherDestination.menuItems(
            serverMenu: currentConnection?.serverCapabilities?.pluginServerMenu,
            offersServerSettings: currentConnection?.offersServerSettings ?? true,
            offersModels: currentConnection?.offersModelJobs ?? false
        )
    }

    func open(_ item: HostSwitcherDestination) {
        if let destination, !item.shouldNavigate(from: destination) { return }
        navigation.open(.serverJob(item, serverId: current.id))
    }

    /// Makes `server` the window's server. `ServerSwitchMenu` asks for the lock
    /// before it calls this, and this asks again: the guarantee must not rest
    /// on every caller remembering to. A second ask is harmless, because an
    /// unlocked server passes at once.
    func switchHost(_ server: PairedServer) {
        // Capture now: the unlock callback runs after this update.
        let coordinator = coordinator
        let navigation = navigation
        let onSwitch = onSwitch
        let perform: @MainActor () -> Void = {
            // Selection is local; a failed HTTPS bootstrap must not keep the old host selected.
            guard navigation.chooseServer(server.id, coordinator: coordinator) else { return }
            onSwitch?(server)
            Task {
                // Preparation updates this host's transport, never the current selection.
                await coordinator.prepareSelectedServerShell(for: server)
            }
        }
        // A locked server asks first; cancel keeps the current host.
        if locks.gate(.server(server.id), onUnlock: perform) {
            perform()
        }
    }
}

/// Every menu that lists paired servers: the session lists' switcher, a catalog
/// list's server row, and the locked cover's switch button. One owner for how a
/// server's row reads (its badge, a gated server's lock, the current server's
/// checkmark) and for what choosing one does (ask for its lock, then the
/// caller's activation). Rows are built each time the menu opens, so they list
/// current states and artwork.
@MainActor
struct ServerSwitchMenu {
    let coordinator: ConnectionCoordinator
    /// The server the menu marks as current. The menu's own checkmark says so,
    /// so that row keeps its badge.
    var currentServerId: String?
    /// A server the menu leaves out (a cover that is already that server).
    var omitting: String?
    /// The rows the caller adds after the servers: Connection, Usage, the
    /// switcher's destinations.
    var extras: () -> [UIMenuElement] = { [] }
    /// What choosing a server means. Runs once the server's lock is open.
    var activate: (PairedServer) -> Void

    private var locks: ScopedLockService { .shared }

    /// A menu whose rows are read when it opens.
    static func menu(_ elements: @escaping @MainActor () -> [UIMenuElement]) -> UIMenu {
        UIMenu(children: [UIDeferredMenuElement.uncached { completion in
            completion(elements())
        }])
    }

    func elements() -> [UIMenuElement] {
        let servers: [UIMenuElement] = coordinator.serverStore.servers
            .filter { $0.id != omitting }
            .map(row)
        return [UIMenu(options: .displayInline, children: servers)] + extras()
    }

    private func row(_ server: PairedServer) -> UIAction {
        let state = HostSwitcherBadgeState.make(for: server, coordinator: coordinator)
        let title = state == .connected ? server.name : "\(server.name) — \(state.title)"
        let action = UIAction.choice(
            title,
            .server(server.id, server.resolvedBadgeIcon),
            selected: server.id == currentServerId,
            assets: nil
        ) { [self] in choose(server) }
        // A menu cannot draw a trailing badge, so a gated server's row wears its
        // lock instead of its badge.
        let gate = locks.badge(.server(server.id))
        switch gate {
        case .locked: action.image = EntityIcon.menuMark(.symbol("lock.fill"))
        case .unlocked: action.image = EntityIcon.menuMark(.symbol("lock.open.fill"))
        case .none: break
        }
        action.accessibilityValue = switch gate {
        case .locked: "\(state.title), Locked"
        case .unlocked: "\(state.title), Unlocked"
        case .none: state.title
        }
        return action
    }

    private func choose(_ server: PairedServer) {
        let activate = activate
        // A locked server asks first; cancel keeps the current host.
        if locks.gate(.server(server.id), onUnlock: { activate(server) }) {
            activate(server)
        }
    }
}

enum HostSwitcherBadgeState {
    @MainActor
    static func make(
        for server: PairedServer,
        coordinator: ConnectionCoordinator
    ) -> ServerBadgeConnectionState {
        guard let connection = coordinator.connection(for: server.id) else {
            return ServerBadgeConnectionState(
                WorkspaceServerStatusPresentation.derive(
                    health: ServerHealth.derive(
                        freshnessState: .offline,
                        freshnessLabel: "Offline",
                        transportStates: [.disconnected],
                        hasCachedCatalog: false
                    )
                ),
                availability: .offline,
                isPreparing: coordinator.preparingServerIds.contains(server.id),
                isUnreached: !coordinator.attemptIsPlanned(for: server.id)
            )
        }
        let hasSyncFailure = connection.workspaceStore.lastSyncFailed
            || connection.sessionStore.lastSyncFailed
        return ServerBadgeConnectionState(
            WorkspaceServerStatusPresentation.derive(
                health: connection.serverHealth(forServer: server.id)
            ),
            availability: connection.availability,
            hasSyncFailure: hasSyncFailure,
            isPreparing: coordinator.preparingServerIds.contains(server.id),
            isFocusedStreamRecovering: connection.isFocusedSessionStreamRecovering,
            isUnreached: connection.isUnreached || hasSyncFailure
        )
    }
}
