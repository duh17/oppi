import UIKit

/// Settings › Server on This Mac: turns the Mac app's own server (`BundledServerAgent`)
/// on or off and says where it stands. Listed only where the app carries the server.
///
/// macOS owns the item's state: the person can turn it off in System Settings › General ›
/// Login Items, and `oppi server install` can take the server over. So the page reads it
/// again each time it shows and each time the app comes back to the front.
final class MacServerSettingsViewController: ListScreenController<MacServerSettingsViewController.Section, MacServerSettingsViewController.Item> {
    enum Section: Hashable, Sendable { case server }
    enum Item: Hashable, Sendable { case status, turnOn, openLoginItems, turnOff }

    private let agent: BundledServerAgent
    private var state: BundledServerAgent.State { didSet { setNeedsUpdateProperties() } }
    private var isRegistered: Bool { didSet { setNeedsUpdateProperties() } }
    private var failure: String? { didSet { setNeedsUpdateProperties() } }
    nonisolated(unsafe) private var activeObserver: NSObjectProtocol?

    init(agent: BundledServerAgent) {
        self.agent = agent
        state = agent.state
        isRegistered = agent.isRegistered
        super.init(
            title: String(localized: "Server on This Mac"),
            listIdentifier: "settings.macServer.list",
            scope: .device,
            headers: true,
            footers: true
        )
        navigationItem.largeTitleDisplayMode = .never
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
        state = agent.state
        isRegistered = agent.isRegistered
    }

    static func statusLabel(_ state: BundledServerAgent.State) -> String {
        switch state {
        case .off: String(localized: "Off")
        case .on: String(localized: "On")
        case .requiresApproval: String(localized: "Needs Approval")
        case .cliInstalled: String(localized: "CLI Server Installed")
        }
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        var items: [Item] = [.status]
        switch state {
        case .off: items.append(.turnOn)
        case .requiresApproval: items.append(.openLoginItems)
        case .on, .cliInstalled: break
        }
        if isRegistered { items.append(.turnOff) }
        return [ListSection(.server, header: String(localized: "Oppi Server"), footer: failure ?? footer, items: items)]
    }

    private var footer: String {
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

    override func inputs(of item: Item) -> AnyHashable {
        item == .status ? AnyHashable(Self.statusLabel(state)) : AnyHashable(0)
    }

    private lazy var actionRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, item in
        self?.configureAction(cell, item: item)
    }

    override func prepareRegistrations() {
        _ = actionRow
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .status: super.dequeue(item, at: indexPath)
        case .turnOn, .openLoginItems, .turnOff:
            collectionView.dequeueConfiguredReusableCell(using: actionRow, for: indexPath, item: item)
        }
    }

    override func decorate(footer content: inout UIListContentConfiguration, section: Section) {
        if failure != nil { content.textProperties.color = SettingsStyle.current.destructive }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        guard item == .status else { return }
        var content = content(.info)
        content.text = String(localized: "Status")
        content.secondaryText = Self.statusLabel(state)
        cell.contentConfiguration = content
        cell.accessibilityIdentifier = "settings.macServer.status"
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
        case .status:
            break
        }
    }

    /// Runs a registration change and shows where the item stands after it, or why it failed.
    private func perform(_ change: (BundledServerAgent) throws -> Void) {
        do {
            try change(agent)
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
        refresh()
    }
}
