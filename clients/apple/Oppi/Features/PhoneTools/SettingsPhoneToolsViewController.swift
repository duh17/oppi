import UIKit

/// Settings › Experiments › Phone Tools (the page row under the switch): the tools the owner chose Always Allow for, per
/// caller (This iPhone, or servers), each removable with a swipe or its context menu; and iOS calendar access with
/// the way to Oppi's page in the system Settings, where it is changed.
final class SettingsPhoneToolsViewController: ListScreenController<SettingsPhoneToolsViewController.Section, SettingsPhoneToolsViewController.Item> {
    enum Section: Hashable, Sendable { case access, approvals }
    enum Item: Hashable, Sendable {
        case access
        case openSettings
        case grant(PhoneToolsGrantStore.Grant)
        case noGrants
    }

    private let service: PhoneToolsService
    private var activeObserver: NSObjectProtocol?

    init(service: PhoneToolsService) {
        self.service = service
        super.init(title: String(localized: "Phone Tools"), listIdentifier: "settings.phoneTools.list", headers: true, footers: true)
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
        let grants = service.grants.grants.sorted {
            ($0.tool.rawValue, $0.caller.rawValue) < ($1.tool.rawValue, $1.caller.rawValue)
        }
        return [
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
        case .access: AnyHashable(Self.accessText(service.calendar.authorization))
        case .openSettings, .noGrants, .grant: AnyHashable(0)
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
        case .access, .grant, .noGrants: super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        var content = content(.info)
        switch item {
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
        case .openSettings:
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
        case .thisIPhone: DeviceHostIdentity.displayName(deviceModel: DeviceHostIdentity.currentDeviceModel())
        case .server: String(localized: "Servers")
        }
    }
}
