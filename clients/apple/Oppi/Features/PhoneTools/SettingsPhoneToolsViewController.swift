import UIKit

/// The Phone page, opened from the Phone row at the top of every paired server's MCP Servers page and from the Phone
/// Tools row on Settings › Privacy & Security (`PhoneToolsEntry`):
/// the switch that offers phone tools (`SettingsCatalog.phoneTools`); the tools the device's built-in `phone` server
/// offers; iOS calendar access with the way to Oppi's page in the system Settings, where it is changed; and the
/// tools the owner chose Always Allow for, per kind of caller (servers or local clients), each removable with a swipe
/// or its context menu.
final class SettingsPhoneToolsViewController: ListScreenController<SettingsPhoneToolsViewController.Section, SettingsPhoneToolsViewController.Item> {
    enum Section: Hashable, Sendable { case enabled, tools, access, approvals }
    enum Item: Hashable, Sendable {
        case enabled
        case tool(PhoneTool)
        case access
        case openSettings
        case grant(PhoneToolsGrantStore.Grant)
        case noGrants
        /// The failure line under the switch.
        case failure(String)
    }

    private let service: PhoneToolsService
    private var activeObserver: NSObjectProtocol?

    init(service: PhoneToolsService, settings: SettingsStore) {
        self.service = service
        super.init(
            title: String(localized: "Phone"),
            listIdentifier: "settings.phoneTools.list",
            scope: .device,
            settings: settings,
            headers: true,
            footers: true
        )
    }

    isolated deinit {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Access changes in the system Settings app while Oppi is in the background.
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.setNeedsUpdateProperties() }
        }
    }

    override func sections() -> [ListSection<Section, Item>] {
        let enabled = Self.enabled
        let grants = service.grants.grants.sorted {
            ($0.tool.rawValue, $0.caller.rawValue) < ($1.tool.rawValue, $1.caller.rawValue)
        }
        return [
            ListSection(.enabled, footer: enabled.copy.footer, items: settingRows(enabled, .enabled) { .failure($0) }),
            ListSection(
                .tools,
                header: String(localized: "Tools"),
                footer: String(localized: "Scripts in a session call them as mcp__phone__<tool>."),
                items: PhoneTool.allCases.map(Item.tool)
            ),
            ListSection(
                .access,
                header: String(localized: "Calendar Access"),
                footer: String(localized: "Oppi asks iOS for calendar access the first time you allow a calendar tool. Reading events needs Full Access; adding events works with either."),
                items: [.access, .openSettings]
            ),
            ListSection(
                .approvals,
                header: String(localized: "Always Allowed"),
                footer: String(localized: "These tools run without asking. Servers means every session on every paired server. Swipe to remove one; it then asks again."),
                items: grants.isEmpty ? [.noGrants] : grants.map(Item.grant)
            ),
        ]
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .enabled: settingInputs(Self.enabled)
        case .access: AnyHashable(Self.accessText(service.calendar.authorization))
        case .failure(let id): settingFailureInputs(id)
        case .tool, .openSettings, .noGrants, .grant: AnyHashable(0)
        }
    }

    private lazy var openSettingsRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, _ in
        cell.configure(
            title: String(localized: "Open Settings"),
            systemImage: "gear",
            identifier: "settings.phoneTools.openSettings",
            hint: String(localized: "Opens Oppi in Settings")
        ) { [weak self] in
            guard let self, let opener = AppRootEnvironment.near(self)?.opener else { return }
            DeviceCalendar.openSystemSettings(opener)
        }
    }

    override func prepareRegistrations() {
        _ = openSettingsRow
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .openSettings: collectionView.dequeueConfiguredReusableCell(using: openSettingsRow, for: indexPath, item: item)
        case .failure(let id): dequeueSettingFailure(id, at: indexPath)
        case .enabled, .tool, .access, .grant, .noGrants: super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        var content = content(.info)
        switch item {
        case .enabled:
            settingToggleRow(cell, Self.enabled)
            return
        case .tool(let tool):
            content = self.content(.subtitle)
            content.image = UIImage.icon(tool.icon)
            content.text = tool.title
            content.secondaryText = tool.name
            content.secondaryTextProperties.font = .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .regular)
            cell.accessibilityIdentifier = "settings.phoneTools.tool.\(tool.key)"
        case .access:
            content.text = String(localized: "Calendars")
            content.secondaryText = Self.accessText(service.calendar.authorization)
            cell.accessibilityIdentifier = "settings.phoneTools.access"
        case .grant(let grant):
            content.text = grant.tool.title
            content.secondaryText = Self.callerText(grant.caller)
            cell.accessibilityIdentifier = "settings.phoneTools.grant.\(grant.tool.key).\(grant.caller.rawValue)"
        case .noGrants:
            content.text = String(localized: "None")
            cell.accessibilityIdentifier = "settings.phoneTools.noGrants"
        case .openSettings, .failure:
            break
        }
        cell.contentConfiguration = content
    }

    override func rowActions(for item: Item) -> [ListRowAction] {
        guard case .grant(let grant) = item else { return [] }
        return [ListRowAction(title: String(localized: "Remove"), systemImage: "trash", style: .destructive) { [weak self] completion in
            self?.service.grants.revoke(grant)
            completion(true)
        }]
    }

    private static var enabled: SettingDeclaration<Bool> { SettingsCatalog.phoneTools }

    static func accessText(_ authorization: PhoneCalendarAuthorization) -> String {
        switch authorization {
        case .full: String(localized: "Full Access")
        case .writeOnly: String(localized: "Add Events Only")
        case .denied: String(localized: "Off")
        case .notDetermined: String(localized: "Not Asked Yet")
        }
    }

    static func callerText(_ caller: PhoneToolCallerKind) -> String {
        switch caller {
        case .server: String(localized: "Servers")
        case .localClient: String(localized: "Local Clients")
        }
    }
}

/// The Phone Tools row: it leads every paired server's MCP Servers page (`McpServersRouteViewController`) as "Phone",
/// and stands on Settings › Privacy & Security as "Phone Tools", where this device finds the switch with no Oppi
/// server paired. Either says phone tools On or Off, opening the Phone page.
@MainActor
enum PhoneToolsEntry {
    /// Where the row stands: the title and the accessibility identifier it carries there.
    enum Placement: Hashable, Sendable {
        case mcpServers, privacy

        var title: String {
            switch self {
            case .mcpServers: String(localized: "Phone")
            case .privacy: String(localized: "Phone Tools")
            }
        }

        var identifier: String {
            switch self {
            case .mcpServers: "mcpServers.phone"
            case .privacy: "settings.privacy.phoneTools"
            }
        }
    }

    /// What the row shows: On or Off, from the Phone page's switch.
    static var value: String {
        AppPreferenceStore.PhoneTools.isEnabled ? String(localized: "On") : String(localized: "Off")
    }

    /// The line under the row's section: what the row is, on this device.
    static var footer: String {
        String(localized: "Calendar tools on this \(ThisDevice.kind) that agents can call. You approve each call here.")
    }

    /// Draws `cell` as the row in `place`, opening the Phone page over `screen`. Its icon is this device: an iPhone or an iPad.
    static func configure(_ cell: SettingsIndexRowCell, from screen: UIViewController, place: Placement = .mcpServers) {
        let icon: IconRole = ThisDevice.badgeIcon == .ipad ? .entityPad : .entityPhone
        cell.configure(
            title: place.title,
            image: .symbol(icon.appleName),
            value: value,
            identifier: place.identifier
        ) { [weak screen] in
            guard let screen, let root = AppRootEnvironment.near(screen) else { return }
            Router.push(SettingsPhoneToolsViewController(service: .shared, settings: root.settings), from: screen)
        }
    }

    /// The row as a native lead row of a server-drawn page (`PluginScreenViewController`).
    static var leadRow: PluginScreenLeadRow {
        PluginScreenLeadRow(
            configure: { cell, screen in configure(cell, from: screen, place: .mcpServers) },
            inputs: { AnyHashable(value) },
            footer: footer
        )
    }
}
