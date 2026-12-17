import UIKit

/// Settings › Server on This Mac: turns the Mac app's own server (`BundledServerAgent`)
/// on or off and says where it stands. Listed only where the app carries the server.
///
/// macOS owns the item's state: the person can turn it off in System Settings › General ›
/// Login Items, and `oppi server install` can take the server over. So the page reads it
/// again each time it shows and each time the app comes back to the front.
final class MacServerSettingsViewController: ListScreenController<MacServerSettingsViewController.Section, MacServerSettingsViewController.Item> {
    struct LocalConnection {
        let status: @MainActor () -> LocalServerPairingService.Status
        let connect: @MainActor () async throws -> Void
    }

    enum Section: Hashable, Sendable { case server, connection }
    enum Item: Hashable, Sendable { case status, turnOn, openLoginItems, turnOff, localStatus, connectLocal }

    private let agent: BundledServerAgent?
    private let localConnection: LocalConnection?
    private let showsCloseButton: Bool
    private var state: BundledServerAgent.State? { didSet { setNeedsUpdateProperties() } }
    private var isRegistered: Bool { didSet { setNeedsUpdateProperties() } }
    private var failure: String? { didSet { setNeedsUpdateProperties() } }
    private var localStatus: LocalServerPairingService.Status { didSet { setNeedsUpdateProperties() } }
    private var isConnectingLocal = false { didSet { setNeedsUpdateProperties() } }
    private var localFailure: String? { didSet { setNeedsUpdateProperties() } }
    nonisolated(unsafe) private var activeObserver: NSObjectProtocol?

    init(
        agent: BundledServerAgent?,
        localConnection: LocalConnection? = nil,
        showsCloseButton: Bool = false
    ) {
        self.agent = agent
        self.localConnection = localConnection
        self.showsCloseButton = showsCloseButton
        state = agent?.state
        isRegistered = agent?.isRegistered ?? false
        localStatus = localConnection?.status() ?? .notConnected
        super.init(
            title: String(localized: "Server on This Mac"),
            listIdentifier: "settings.macServer.list",
            scope: .device,
            headers: true,
            footers: true
        )
        navigationItem.largeTitleDisplayMode = .never
        if showsCloseButton {
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                barButtonSystemItem: .close,
                target: self,
                action: #selector(closeTapped)
            )
        }
    }

    @objc private func closeTapped() {
        Router.finish(self)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // "queue: .main" so becoming active posted from any thread runs this
        // page's main-actor work on the main thread instead of trapping.
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    deinit {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }

    override func viewWillAppear(_ animated: Bool) {
        refresh()
        super.viewWillAppear(animated)
    }

    private func refresh() {
        state = agent?.state
        isRegistered = agent?.isRegistered ?? false
        if let localConnection {
            localStatus = localConnection.status()
        }
    }

    static func statusLabel(_ state: BundledServerAgent.State) -> String {
        switch state {
        case .off: String(localized: "Off")
        case .on: String(localized: "On")
        case .requiresApproval: String(localized: "Needs Approval")
        case .cliInstalled: String(localized: "CLI Server Installed")
        }
    }

    static func localStatusLabel(_ status: LocalServerPairingService.Status) -> String {
        switch status {
        case .connected: String(localized: "Connected")
        case .disconnected: String(localized: "Disconnected")
        case .revoked: String(localized: "Revoked")
        case .notConnected: String(localized: "Not Connected")
        }
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        var result: [ListSection<Section, Item>] = []
        if let state {
            var items: [Item] = [.status]
            switch state {
            case .off: items.append(.turnOn)
            case .requiresApproval: items.append(.openLoginItems)
            case .on, .cliInstalled: break
            }
            if isRegistered { items.append(.turnOff) }
            result.append(ListSection(.server, header: String(localized: "Oppi Server"), footer: failure ?? footer(for: state), items: items))
        }
        if localConnection != nil {
            var items: [Item] = [.localStatus]
            if case .connected = localStatus {
                // Already paired locally over the owner socket.
            } else {
                items.append(.connectLocal)
            }
            result.append(ListSection(
                .connection,
                header: String(localized: "Local Connection"),
                footer: localFailure ?? LocalServerPairingService.shared.visibleNotice(for: localStatus) ?? localFooter,
                items: items
            ))
        }
        return result
    }

    private func footer(for state: BundledServerAgent.State) -> String {
        switch state {
        case .off:
            String(localized: "Runs Oppi's server from this app, in the background: it keeps running after you quit Oppi and starts at every login.")
        case .on:
            String(localized: "The server runs in the background, also after you quit Oppi, and starts at every login. Its log is ~/.config/oppi/server.log.")
        case .requiresApproval:
            String(localized: "Turn Oppi on in System Settings › General › Login Items to start the server.")
        case .cliInstalled:
            String(localized: "The server that “oppi server install” set up runs on this Mac, and the app uses it. To have the app run it instead, run “oppi server uninstall”, then turn it on here.")
        }
    }

    private var localFooter: String {
        switch localStatus {
        case .connected:
            String(localized: "Connected directly over this Mac's owner Unix socket using a per-device key.")
        case .disconnected:
            String(localized: "Could not reach this Mac's local server. Start the server or connect again.")
        case .revoked:
            String(localized: "This Mac's local pairing was revoked. Connect again to enroll a new device key.")
        case .notConnected:
            String(localized: "Connect directly to an Oppi server running on this Mac over its owner Unix socket, with no QR code or invite.")
        }
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .status:
            AnyHashable(state.map(Self.statusLabel) ?? "")
        case .localStatus:
            AnyHashable(Self.localStatusLabel(localStatus))
        case .connectLocal:
            AnyHashable(isConnectingLocal)
        case .turnOn, .openLoginItems, .turnOff:
            AnyHashable(0)
        }
    }

    private lazy var actionRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, item in
        self?.configureAction(cell, item: item)
    }

    override func prepareRegistrations() {
        _ = actionRow
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .status, .localStatus:
            super.dequeue(item, at: indexPath)
        case .turnOn, .openLoginItems, .turnOff, .connectLocal:
            collectionView.dequeueConfiguredReusableCell(using: actionRow, for: indexPath, item: item)
        }
    }

    override func decorate(footer content: inout UIListContentConfiguration, section: Section) {
        switch section {
        case .server:
            if failure != nil { content.textProperties.color = SettingsStyle.current.destructive }
        case .connection:
            if localFailure != nil { content.textProperties.color = SettingsStyle.current.destructive }
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        switch item {
        case .status:
            var content = content(.info)
            content.text = String(localized: "Status")
            content.secondaryText = state.map(Self.statusLabel) ?? ""
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "settings.macServer.status"
        case .localStatus:
            var content = content(.info)
            content.text = String(localized: "This Mac")
            content.secondaryText = Self.localStatusLabel(localStatus)
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "settings.macServer.localStatus"
        default:
            break
        }
    }

    private func configureAction(_ cell: SettingsActionRowCell, item: Item) {
        switch item {
        case .turnOn:
            cell.configure(title: String(localized: "Turn On"), identifier: "settings.macServer.turnOn") { [weak self] in
                self?.perform { try $0.turnOn() }
            }
        case .openLoginItems:
            cell.configure(
                title: String(localized: "Open Login Items"),
                systemImage: "arrow.up.forward.app",
                identifier: "settings.macServer.openLoginItems",
                hint: String(localized: "Opens System Settings")
            ) {
                BundledServerAgent.openLoginItemsSettings()
            }
        case .turnOff:
            cell.configure(
                title: String(localized: "Turn Off"),
                tint: .destructive,
                identifier: "settings.macServer.turnOff",
                confirmation: .init(
                    title: String(localized: "Turn Off the Server?"),
                    message: String(localized: "Phones and other apps paired with this Mac stop connecting until you turn it on again."),
                    actionTitle: String(localized: "Turn Off")
                )
            ) { [weak self] in
                self?.perform { try $0.turnOff() }
            }
        case .connectLocal:
            cell.configure(
                title: isConnectingLocal
                    ? String(localized: "Connecting…")
                    : String(localized: "Connect to this Mac's server"),
                identifier: "settings.macServer.connectLocal",
                isEnabled: !isConnectingLocal,
                isBusy: isConnectingLocal
            ) { [weak self] in
                self?.connectToLocalServer()
            }
        case .status, .localStatus:
            break
        }
    }

    private func connectToLocalServer() {
        guard let localConnection, !isConnectingLocal else { return }
        isConnectingLocal = true
        localFailure = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await localConnection.connect()
                self.localFailure = nil
            } catch {
                self.localFailure = error.localizedDescription
            }
            self.isConnectingLocal = false
            self.refresh()
        }
    }

    /// Runs a registration change and shows where the item stands after it, or why it failed.
    private func perform(_ change: (BundledServerAgent) throws -> Void) {
        guard let agent else { return }
        do {
            try change(agent)
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
        refresh()
    }
}
