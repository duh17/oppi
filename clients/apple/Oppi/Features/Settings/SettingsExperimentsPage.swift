import PiDeviceKit
import UIKit

/// Settings > Experiments: features on trial, saved on this device, each off by
/// default; where new panes open is Settings > Panes
/// (`SettingsPanesViewController`). Calendar Events and Live Activity are
/// declared in `SettingsCatalog` (`experimentCalendarEvents`,
/// `experimentLiveActivity`) and read and
/// written through the app's device `SettingsStore`, so a switch saves as it flips
/// and the feature follows without a relaunch. Live Voice still writes its own
/// default key here, as it did before the settings kit; it is the one row this page
/// writes itself.
///
/// Calendar Events asks for calendar access once it is on and nobody has answered
/// yet, while this page is on screen: the switch is the only place that asks. With
/// access, its section offers Calendars (which ones Schedules shows); refused, it
/// offers the system Settings page where access is given back.
///
/// Live Voice shows only while a server could take a call: hidden once every server
/// whose capabilities loaded lacks `capabilities.liveVoice`, shown before any has
/// loaded. Hiding it keeps the stored choice for a server that offers it later.
///
/// This iPhone (This iPad on iPad; `SettingsCatalog.experimentDeviceHost`) runs Pi in
/// the app with no server. The coordinator starts or stops its host as the switch
/// flips; the Mac, which has no in-process host, leaves the row out.
///
/// Phone Tools (`SettingsCatalog.experimentPhoneTools`) offers calendar tools to This iPhone's sessions and to
/// paired servers; while on, its section opens the Phone Tools page (remembered approvals, calendar access). The
/// Mac leaves it out (`PlatformCapabilities.phoneToolsAvailable`).
///
/// MCP Servers (`SettingsCatalog.experimentDeviceMcp`) offers network MCP servers the owner adds to This iPhone's
/// sessions; while on, its section makes This iPhone the window's server and opens its MCP Servers page
/// (`McpServersRouteViewController`), its sidebar row. Only where This iPhone runs.
///
/// From the local home (no server paired) the page lists This iPhone, Phone Tools and MCP Servers alone: Live Voice
/// needs a server's voice backend, Calendar Events shows beside runs in Schedules, and
/// Live Activity is turned on per server, none of which the local home has. They come
/// back in the shell, This iPhone's included.
final class SettingsExperimentsViewController: ListScreenController<SettingsExperimentsViewController.Section, SettingsExperimentsViewController.Item> {
    enum Section: Hashable, Sendable { case liveVoice, calendarEvents, liveActivity, deviceHost, phoneTools, deviceMcp }
    enum Item: Hashable, Sendable {
        case liveVoice, calendarEvents, liveActivity, deviceHost, phoneTools, deviceMcp
        /// Opens the Phone Tools page; while Phone Tools is on.
        case phoneToolsPage
        /// Opens This iPhone's MCP Servers page; while MCP Servers and This iPhone are on.
        case deviceMcpPage
        /// Which calendars Schedules shows; with access only.
        case calendars
        /// Access was refused: opens Oppi's page in the system Settings.
        case calendarAccess
        /// The failure line under the declared setting with this id.
        case failure(String)
    }

    /// Live Voice's own key, for the switch this page still writes directly.
    private let defaults: UserDefaults
    private let deviceCalendar: DeviceCalendar
    /// The servers whose capabilities decide whether Live Voice shows; nil for a test's page.
    private let coordinator: ConnectionCoordinator?
    /// Set when this page asked for calendar access, so it asks once.
    private var askedCalendarAccess = false
    /// Opened from the local home: This iPhone only.
    private let isLocal: Bool

    init(root: AppRootEnvironment, isLocal: Bool = false) {
        self.defaults = .standard
        deviceCalendar = root.deviceCalendar
        coordinator = root.coordinator
        self.isLocal = isLocal
        super.init(
            title: String(localized: "Experiments"),
            listIdentifier: "settings.experiments.list",
            scope: .device,
            settings: root.settings,
            footers: true
        )
        traitOverrides.appRootEnvironment = root
    }

    /// The page over its own defaults: a test's store, with no live settings store.
    convenience init(
        defaults: UserDefaults,
        deviceCalendar: DeviceCalendar = DeviceCalendar(),
        coordinator: ConnectionCoordinator? = nil,
        isLocal: Bool = false
    ) {
        self.init(
            settings: SettingsStore(serverId: nil, device: DeviceAdapter(defaults: defaults), server: ServerAdapter { _ in nil }),
            defaults: defaults,
            deviceCalendar: deviceCalendar,
            coordinator: coordinator,
            isLocal: isLocal
        )
    }

    private init(
        settings: SettingsStore,
        defaults: UserDefaults,
        deviceCalendar: DeviceCalendar,
        coordinator: ConnectionCoordinator?,
        isLocal: Bool
    ) {
        self.defaults = defaults
        self.deviceCalendar = deviceCalendar
        self.coordinator = coordinator
        self.isLocal = isLocal
        super.init(
            title: String(localized: "Experiments"),
            listIdentifier: "settings.experiments.list",
            scope: .device,
            settings: settings,
            footers: true
        )
    }

    /// Whether any server offers Live Voice (`capabilities.liveVoice`). Nil until some
    /// server's capabilities load, so an unknown server keeps the row; false only when
    /// every server whose capabilities loaded lacks it.
    static func serverOffersLiveVoice(_ coordinator: ConnectionCoordinator?) -> Bool? {
        guard let coordinator else { return nil }
        var offered: Bool?
        for connection in coordinator.connections.values where connection.serverCapabilities != nil {
            if connection.liveVoiceAvailable { return true }
            offered = false
        }
        return offered
    }

    /// How many experiments are currently on and shown, for the root row summary;
    /// from the local home, only This iPhone is shown.
    @MainActor
    static func enabledCount(_ coordinator: ConnectionCoordinator?, isLocal: Bool = false) -> Int {
        guard !isLocal else {
            return [PlatformCapabilities.onDeviceHost, PlatformCapabilities.phoneTools, PlatformCapabilities.deviceMcp].count { $0 }
        }
        return [
            serverOffersLiveVoice(coordinator) != false && AppPreferences.Experiments.liveVoiceEnabled,
            AppPreferenceStore.Experiments.calendarEventsEnabled,
            PlatformCapabilities.liveActivities && AppPreferenceStore.Experiments.liveActivityEnabled,
            PlatformCapabilities.onDeviceHost,
            PlatformCapabilities.phoneTools,
            PlatformCapabilities.deviceMcp,
        ].count { $0 }
    }

    override func updateProperties() {
        super.updateProperties()
        // The switch just turned on, with no answer yet: the system asks now.
        guard let settings, DeviceCalendar.isEnabled(settings), deviceCalendar.access == .notDetermined,
              !askedCalendarAccess else { return }
        askedCalendarAccess = true
        Task { [deviceCalendar] in await deviceCalendar.requestAccess() }
    }

    override func sections() -> [ListSection<Section, Item>] {
        guard !isLocal else { return deviceHostSection + phoneToolsSection + deviceMcpSection }
        let calendarEvents = SettingsCatalog.experimentCalendarEvents
        return liveVoiceSection + [
            ListSection(
                .calendarEvents,
                footer: calendarFooter,
                items: settingRows(calendarEvents, .calendarEvents) { .failure($0) } + calendarRows
            ),
        ] + liveActivitySection + deviceHostSection + phoneToolsSection + deviceMcpSection
    }

    /// Only where This iPhone runs (`PlatformCapabilities.deviceHostAvailable`).
    private var deviceMcpSection: [ListSection<Section, Item>] {
        guard PlatformCapabilities.deviceHostAvailable else { return [] }
        let deviceMcp = SettingsCatalog.experimentDeviceMcp
        let on = settings?.read(deviceMcp).current == true
        // Its servers are for This iPhone's sessions: with This iPhone off, the switch alone does nothing yet.
        let deviceOff = PlatformCapabilities.onDeviceHost
            ? nil : String(localized: "Turn on This \(PlatformCapabilities.deviceName) to add servers.")
        return [ListSection(
            .deviceMcp,
            footer: [deviceMcp.copy.footer, deviceOff].compactMap(\.self).joined(separator: " "),
            // The page row opens This iPhone's MCP Servers, so it needs This iPhone running too.
            items: settingRows(deviceMcp, .deviceMcp) { .failure($0) } + (on && PlatformCapabilities.onDeviceHost ? [.deviceMcpPage] : [])
        )]
    }

    /// The Mac has no phone tools (`PlatformCapabilities.phoneToolsAvailable`).
    private var phoneToolsSection: [ListSection<Section, Item>] {
        guard PlatformCapabilities.phoneToolsAvailable else { return [] }
        let phoneTools = SettingsCatalog.experimentPhoneTools
        let on = settings?.read(phoneTools).current == true
        return [ListSection(
            .phoneTools,
            footer: phoneTools.copy.footer,
            items: settingRows(phoneTools, .phoneTools) { .failure($0) } + (on ? [.phoneToolsPage] : [])
        )]
    }

    /// Left out once every loaded server lacks Live Voice (`serverOffersLiveVoice`).
    private var liveVoiceSection: [ListSection<Section, Item>] {
        guard Self.serverOffersLiveVoice(coordinator) != false else { return [] }
        return [ListSection(
            .liveVoice,
            footer: String(localized: "Adds Live Voice to the composer's mic menu and Quick Session, to talk to a session hands-free. Needs a server with a voice backend."),
            items: [.liveVoice]
        )]
    }

    /// The Mac has no Live Activities (`PlatformCapabilities.liveActivities`).
    private var liveActivitySection: [ListSection<Section, Item>] {
        guard PlatformCapabilities.liveActivities else { return [] }
        let liveActivity = SettingsCatalog.experimentLiveActivity
        return [ListSection(
            .liveActivity,
            footer: liveActivity.copy.footer,
            items: settingRows(liveActivity, .liveActivity) { .failure($0) }
        )]
    }

    /// The Mac has no in-process host (`PlatformCapabilities.deviceHostAvailable`).
    private var deviceHostSection: [ListSection<Section, Item>] {
        guard PlatformCapabilities.deviceHostAvailable else { return [] }
        let deviceHost = Self.deviceHost
        var footer = deviceHost.copy.footer
        if PlatformCapabilities.onDeviceHost, !CodemodeLimits.isWebAssemblyAvailable {
            let note = String(localized: "Code mode is hidden because WebAssembly is unavailable on this device (for example, in Lockdown Mode).")
            footer = footer.map { "\($0)\n\n\(note)" } ?? note
        }
        return [ListSection(
            .deviceHost,
            footer: footer,
            items: settingRows(deviceHost, .deviceHost) { .failure($0) }
        )]
    }

    /// Titled with this device's name: This iPhone, or This iPad.
    private static var deviceHost: SettingDeclaration<Bool> {
        SettingsCatalog.experimentDeviceHost(
            deviceName: DeviceHostIdentity.displayName(deviceModel: DeviceHostIdentity.currentDeviceModel())
        )
    }

    /// Calendars with access; the way back to access when it was refused.
    private var calendarRows: [Item] {
        guard let settings, DeviceCalendar.isEnabled(settings) else { return [] }
        switch deviceCalendar.access {
        case .granted: return [.calendars]
        case .denied: return [.calendarAccess]
        case .notDetermined: return []
        }
    }

    private var calendarFooter: String? {
        let footer = SettingsCatalog.experimentCalendarEvents.copy.footer
        guard calendarRows == [.calendarAccess] else { return footer }
        return String(localized: "Oppi can't read your calendar. Allow Full Access to calendars for Oppi in Settings to show its events in Schedules.")
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .liveVoice: AnyHashable(isOn(AppPreferences.Experiments.liveVoiceKey))
        case .calendarEvents: settingInputs(SettingsCatalog.experimentCalendarEvents)
        case .liveActivity: settingInputs(SettingsCatalog.experimentLiveActivity)
        case .deviceHost: settingInputs(Self.deviceHost)
        case .phoneTools: settingInputs(SettingsCatalog.experimentPhoneTools)
        case .phoneToolsPage: AnyHashable(0)
        case .deviceMcp: settingInputs(SettingsCatalog.experimentDeviceMcp)
        case .deviceMcpPage: AnyHashable(0)
        case .calendars: AnyHashable([
            settingInputs(SettingsCatalog.calendarEventsHiddenCalendars), AnyHashable(deviceCalendar.calendars().map(\.id)),
        ])
        case .calendarAccess: AnyHashable(0)
        case .failure(let id): settingFailureInputs(id)
        }
    }

    private lazy var calendarsRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        cell.configure(
            title: SettingsCatalog.calendarEventsHiddenCalendars.copy.title,
            image: .symbol("calendar"),
            value: calendarsSummary,
            identifier: SettingsCatalog.calendarEventsHiddenCalendars.id
        ) { [weak self] in
            guard let self, let settings else { return }
            Router.push(SettingsCalendarsViewController(settings: settings, deviceCalendar: deviceCalendar), from: self)
        }
    }

    private lazy var calendarAccessRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, _ in
        cell.configure(
            title: String(localized: "Allow Calendar Access"),
            systemImage: "gear",
            identifier: "settings.experiments.calendarEvents.access",
            hint: String(localized: "Opens Oppi in Settings")
        ) { [weak self] in
            guard let self, let opener = AppRootEnvironment.near(self)?.opener else { return }
            DeviceCalendar.openSystemSettings(opener)
        }
    }

    private lazy var phoneToolsPageRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, _ in
        cell.configure(
            title: String(localized: "Phone Tools"),
            image: .symbol("checkmark.shield"),
            value: nil,
            identifier: "settings.experiments.phoneTools.page"
        ) { [weak self] in
            guard let self else { return }
            Router.push(SettingsPhoneToolsViewController(service: .shared), from: self)
        }
    }

    private lazy var deviceMcpPageRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, _ in
        cell.configure(
            title: String(localized: "MCP Servers"),
            image: .symbol(IconRole.entityMcpServer.appleName),
            value: nil,
            identifier: "settings.experiments.deviceMcp.page"
        ) { [weak self] in
            guard let self, let root = AppRootEnvironment.near(self) else { return }
            McpServersRouteViewController.openOnThisDevice(root: root, fromLocalHome: isLocal)
        }
    }

    /// "All", or "3 of 5".
    private var calendarsSummary: String {
        let all = deviceCalendar.calendars()
        let hidden = Set(settings?.read(SettingsCatalog.calendarEventsHiddenCalendars).current ?? [])
        let shown = all.count { !hidden.contains($0.id) }
        return shown == all.count ? String(localized: "All") : String(localized: "\(shown) of \(all.count)")
    }

    override func prepareRegistrations() {
        _ = (calendarsRow, calendarAccessRow, phoneToolsPageRow, deviceMcpPageRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .liveVoice, .calendarEvents, .liveActivity, .deviceHost, .phoneTools, .deviceMcp:
            super.dequeue(item, at: indexPath)
        case .phoneToolsPage: collectionView.dequeueConfiguredReusableCell(using: phoneToolsPageRow, for: indexPath, item: item)
        case .deviceMcpPage: collectionView.dequeueConfiguredReusableCell(using: deviceMcpPageRow, for: indexPath, item: item)
        case .calendars: collectionView.dequeueConfiguredReusableCell(using: calendarsRow, for: indexPath, item: item)
        case .calendarAccess: collectionView.dequeueConfiguredReusableCell(using: calendarAccessRow, for: indexPath, item: item)
        case .failure(let id): dequeueSettingFailure(id, at: indexPath)
        }
    }

    // MARK: - Cells

    private func isOn(_ key: String) -> Bool { defaults.bool(forKey: key) }

    /// Saves the experiment and re-reads the page.
    private func set(_ key: String, _ enabled: Bool) {
        defaults.set(enabled, forKey: key)
        setNeedsUpdateProperties()
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        switch item {
        case .calendarEvents:
            settingToggleRow(cell, SettingsCatalog.experimentCalendarEvents)
        case .liveActivity:
            settingToggleRow(cell, SettingsCatalog.experimentLiveActivity)
        case .deviceHost:
            settingToggleRow(cell, Self.deviceHost)
        case .phoneTools:
            settingToggleRow(cell, SettingsCatalog.experimentPhoneTools)
        case .deviceMcp:
            settingToggleRow(cell, SettingsCatalog.experimentDeviceMcp)
        case .liveVoice:
            toggleRow(cell, title: String(localized: "Live Voice"), isOn: isOn(AppPreferences.Experiments.liveVoiceKey), identifier: "settings.experiments.liveVoice") { [weak self] in
                self?.set(AppPreferences.Experiments.liveVoiceKey, $0)
            }
        case .calendars, .calendarAccess, .phoneToolsPage, .deviceMcpPage, .failure:
            break
        }
    }
}

/// Settings > Experiments > Calendars: this device's event calendars by account, each
/// checked while Schedules shows its events. Saved on this device as the hidden ones
/// (`SettingsCatalog.calendarEventsHiddenCalendars`), so a calendar added later shows.
final class SettingsCalendarsViewController: ListScreenController<String, String> {
    private let deviceCalendar: DeviceCalendar

    private lazy var calendarRow = UICollectionView.CellRegistration<SettingsSelectionRowCell, String> { [weak self] cell, _, id in
        guard let self, let calendar = deviceCalendar.calendars().first(where: { $0.id == id }) else { return }
        let shown = !hidden.contains(id)
        cell.configure(
            title: calendar.title,
            mark: .trailingCheck,
            isChosen: shown,
            identifier: "settings.experiments.calendarEvents.calendar.\(id)"
        ) { [weak self] in self?.toggle(id) }
    }

    init(settings: SettingsStore, deviceCalendar: DeviceCalendar) {
        self.deviceCalendar = deviceCalendar
        super.init(
            title: String(localized: "Calendars"),
            listIdentifier: "settings.experiments.calendars.list",
            scope: .device,
            settings: settings,
            headers: true
        )
    }

    private var hidden: Set<String> {
        Set(settings?.read(SettingsCatalog.calendarEventsHiddenCalendars).current ?? [])
    }

    /// One section per account, in the order EventKit lists them, calendars by title.
    override func sections() -> [ListSection<String, String>] {
        var accounts: [String] = []
        var calendars: [String: [DeviceCalendarInfo]] = [:]
        for calendar in deviceCalendar.calendars() {
            if calendars[calendar.account] == nil { accounts.append(calendar.account) }
            calendars[calendar.account, default: []].append(calendar)
        }
        return accounts.map { account in
            ListSection(
                account,
                header: account,
                items: (calendars[account] ?? []).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }.map(\.id)
            )
        }
    }

    override func inputs(of item: String) -> AnyHashable {
        AnyHashable([AnyHashable(hidden.contains(item)), AnyHashable(deviceCalendar.calendars().first { $0.id == item }?.title)])
    }

    override func prepareRegistrations() {
        _ = calendarRow
    }

    override func dequeue(_ item: String, at indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueConfiguredReusableCell(using: calendarRow, for: indexPath, item: item)
    }

    private func toggle(_ id: String) {
        var hidden = hidden
        if hidden.contains(id) { hidden.remove(id) } else { hidden.insert(id) }
        settings?.set(SettingsCatalog.calendarEventsHiddenCalendars, hidden.sorted())
    }
}
