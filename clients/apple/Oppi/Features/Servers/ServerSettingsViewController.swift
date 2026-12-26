import UIKit

/// Server Settings for one server: a summary of it, one index row per focused
/// page, its name and badge, the Mobile Output Guide, prompt hint, Server Metrics, Durable
/// Sessions and feature switches (Schedules, MCP Servers, Live Streams), this device's
/// Notifications for it, its lock, and Remove Server.
///
/// The page is pinned to the server it was made for: its `SettingsStore`, its
/// `ServerSettingsModel`, its Notifications controller, the switcher's current
/// server, and every action closure use that server, never the visible one.
/// `ServerSettingsRouteViewController` shows the visible server's page and
/// replaces it when the visible server changes; a page never follows a switch.
///
/// The page scope is the server (every device on it). Five sections are not:
/// Notifications (this device's, kept for this server), Name and Badge Icon, Start Sessions
/// as Durable, Lock, and Remove Server (this device only). Each says so in its footer.
@MainActor
final class ServerSettingsViewController: ListScreenController<ServerSettingsViewController.Section, ServerSettingsViewController.Item> {
    enum Section: Hashable, Sendable {
        case summary, warnings, pages, badge, wireGuard, mobileOutputGuide, oppiDocsPrompt, oppiCliPrompt
        case serverMetrics, durableSessions, startDurable
        case feature(ServerFeature)
        case notifications, lock, lockPrivate, remove
    }

    enum Item: Hashable, Sendable {
        case summary
        case warning(Int)
        case modelProviders, workspaces, promptTexts, pairedDevices, about
        /// A server plugin's page listed in Settings (`ServerConnection.settingsEntries`), by entry id.
        case plugin(String)
        case mobileOutputGuide, oppiDocsPrompt, oppiCliPrompt
        case serverMetrics, durableSessions, startDurable, settingFailure(String)
        case feature(ServerFeature)
        case pushSwitch, pushWorking, pushError
        case liveActivitySwitch, liveActivityWorking, liveActivityError, liveActivitySystemOff
        case name, badge, wireGuard, lock, lockPrivate, remove
    }

    /// The server this page is pinned to, as it was when the page was made.
    let server: PairedServer
    let model: ServerSettingsModel
    let notifications: ServerNotificationsController
    private let root: AppRootEnvironment
    private let locks = ScopedLockService.shared
    private let switcher = PinnedServerSwitcher()
    private var pushed: [WeakScreen] = []
    private struct WeakScreen {
        weak var screen: UIViewController?
    }
    private var hasAppeared = false
    /// Counts the redraws a switch needs when its state did not change (a cancelled
    /// save, a refused unlock), so the switch returns to what the state says.
    private var toggleRevision = 0
    /// What the person typed in the Name row and has not saved; nil shows the saved name.
    private var nameText: String?
    /// Counts the saves of the Name row, which then shows what was kept of the typed text.
    private var nameRevision = 0

    /// `model` is for the screenshot harness and tests: a model that is already
    /// loaded (or never loads). The app makes the server's own.
    init(server: PairedServer, root: AppRootEnvironment, model: ServerSettingsModel? = nil) {
        self.server = server
        self.root = root
        self.model = model ?? ServerSettingsModel(coordinator: root.coordinator, serverId: server.id)
        notifications = ServerNotificationsController(serverId: server.id)
        super.init(
            title: HostSwitcherDestination.serverSettings.title,
            listIdentifier: "server.details.list",
            scope: .server(server.name),
            settings: root.coordinator.settings(for: server.id),
            headers: true,
            footers: true,
            endsAtKeyboard: true,
            dismissesKeyboardOnDrag: true
        )
        traitOverrides.appRootEnvironment = root
    }

    private var coordinator: ConnectionCoordinator { root.coordinator }

    /// The pinned server as the pairing list has it now (a new badge icon or name).
    private var current: PairedServer { coordinator.serverStore.server(for: server.id) ?? server }

    /// This server's plugin pages listed in Settings, such as its Dictation Dictionary.
    private var settingsEntries: [PluginScreenSidebarEntry] {
        model.connection()?.settingsEntries(scope: "server") ?? []
    }

    /// The pages this page pushed and that are still on screen: pinned to this server, so
    /// the route closes them when it replaces this page.
    var pushedScreens: [UIViewController] { pushed.compactMap(\.screen) }

    /// Records a page this one pushed above itself.
    func track(_ screen: UIViewController?) {
        guard let screen else { return }
        pushed.removeAll { $0.screen == nil }
        pushed.append(WeakScreen(screen: screen))
    }

    /// The Server Settings route this page is shown in, which also owns the bar.
    private var route: ServerSettingsRouteViewController? { parent as? ServerSettingsRouteViewController }

    /// The navigation item the bar shows: the route's when this page is embedded in it.
    private var barItem: UINavigationItem { pinnedRouteNavigationItem }

    // MARK: - Lifecycle

    override func viewWillAppear(_ animated: Bool) {
        // Another surface (the discovery card) may have turned push on.
        notifications.reload()
        // Another device may have changed a server setting while this page sat under one it
        // pushed. The first appearance already reads them.
        if hasAppeared, let settings, offersServerSettings {
            let hasFeatures = hasFeatureSwitches
            let engineChoice = offersEngineChoice
            Task {
                _ = await settings.reload(SettingsCatalog.mobileOutputGuideEnabled)
                _ = await settings.reload(SettingsCatalog.oppiDocsPromptEnabled)
                _ = await settings.reload(SettingsCatalog.oppiCliPromptEnabled)
                _ = await settings.reload(SettingsCatalog.serverMetricsEnabled)
                if engineChoice { _ = await settings.reload(SettingsCatalog.durableSessionsEnabled) }
                // One read brings every switch: they share the route's document.
                if hasFeatures { _ = await settings.reload(SettingsCatalog.feature(.schedules)) }
            }
        }
        // Back from a page it pushed, such as the Dictation Dictionary: on-device dictation's
        // copy of the dictionary reads it again.
        if hasAppeared, let api = model.connection()?.apiClient {
            let serverId = server.id
            Task { await DictationDictionaryCache.shared.refresh(serverId: serverId, api: api) }
        }
        hasAppeared = true
        // The WireGuard row names the chosen configuration; a read that failed reads again here.
        if coordinator.wireGuardProfiles.loadState != .loaded {
            coordinator.wireGuardProfiles.load()
        }
        super.viewWillAppear(animated)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // An alert of this page's would go with it: the window says it.
        commitName(errorsOn: view.window?.rootViewController)
    }

    override func updateProperties() {
        super.updateProperties()
        updateBar()
    }

    // MARK: - Load

    /// The server's facts, once: a page back from one it pushed keeps what it
    /// has, and `viewWillAppear` reads the three settings again.
    override var loadPolicy: LoadPolicy { .onceUntilSubjectChanges }

    /// The server's summary, its providers, its devices, and — for a pull or a
    /// Retry — the three settings this page switches. The model keeps the failure,
    /// so the row is built from its facts.
    ///
    /// Only an ask re-reads the settings: a re-read replaces a switch's state with
    /// the document it fetched, so one landing after a save the server refused would
    /// take the refusal away a moment after the row said it. The page appearing
    /// takes the documents the store already holds (its rows read them).
    override func load() async throws {
        // Which of those asked, before anything suspends: a pull that arrives while
        // this load runs replaces the task and reads the trigger for itself.
        let asked = loadTrigger == .ask
        await model.load()
        guard asked, let settings, offersServerSettings else { return }
        _ = await settings.reload(SettingsCatalog.serverMetricsEnabled)
        _ = await settings.reload(SettingsCatalog.mobileOutputGuideEnabled)
        _ = await settings.reload(SettingsCatalog.oppiDocsPromptEnabled)
        _ = await settings.reload(SettingsCatalog.oppiCliPromptEnabled)
        if offersEngineChoice {
            _ = await settings.reload(SettingsCatalog.durableSessionsEnabled)
        }
        if hasFeatureSwitches {
            _ = await settings.reload(SettingsCatalog.feature(.schedules))
        }
    }

    override func failureTitle() -> String? { String(localized: "Couldn't Load Server Settings") }

    override func loadingCaption() -> String? { String(localized: "Loading server settings…") }

    // MARK: - Bar

    /// The switcher for the pinned server. A switch changes the visible server,
    /// and the route then replaces this page.
    private func updateBar() {
        switcher.update(
            server: current,
            destination: .serverSettings,
            root: root,
            traits: traitCollection,
            item: barItem
        )
    }

    // MARK: - Snapshot

    /// The snapshot of this server's settings, with the load's own row at the
    /// top of the summary section: the model's failure, or the compact loading
    /// row until its facts are here.
    override func sections() -> [ListSection<Section, Item>] {
        let name = current.name
        let summaryState = stateRow(
            hasContent: model.info != nil,
            isLoading: isLoading,
            failure: failureReport(reason: model.loadError)
        )
        let summary: [Item] = [.summary]

        var notificationItems: [Item] = []
        if relayHost != nil {
            notificationItems.append(.pushSwitch)
            if notifications.pushStatus == .working { notificationItems.append(.pushWorking) }
            if notifications.pushFailure != nil { notificationItems.append(.pushError) }
        }
        if showsLiveActivity {
            notificationItems.append(.liveActivitySwitch)
            if notifications.liveActivityStatus == .working { notificationItems.append(.liveActivityWorking) }
            if notifications.liveActivityStatus == .failed, notifications.liveActivityEnabled {
                notificationItems.append(.liveActivityError)
            }
            if notifications.liveActivityEnabled, !LiveActivityManager.systemAllowsActivities {
                notificationItems.append(.liveActivitySystemOff)
            }
        }

        let warningsSection: [ListSection<Section, Item>] = model.warnings.isEmpty ? [] : [
            ListSection(
                .warnings,
                header: String(localized: "Warnings"),
                items: model.warnings.indices.map { .warning($0) }
            ),
        ]

        let serverConfigSections: [ListSection<Section, Item>] = offersServerSettings ? [
            ListSection(
                .mobileOutputGuide,
                footer: SettingsCatalog.mobileOutputGuideEnabled.copy.footer,
                items: settingRows(SettingsCatalog.mobileOutputGuideEnabled, .mobileOutputGuide) { .settingFailure($0) }
            ),
            ListSection(
                .oppiDocsPrompt,
                footer: SettingsCatalog.oppiDocsPromptEnabled.copy.footer,
                items: settingRows(SettingsCatalog.oppiDocsPromptEnabled, .oppiDocsPrompt) { .settingFailure($0) }
            ),
            ListSection(
                .oppiCliPrompt,
                footer: SettingsCatalog.oppiCliPromptEnabled.copy.footer,
                items: settingRows(SettingsCatalog.oppiCliPromptEnabled, .oppiCliPrompt) { .settingFailure($0) }
            ),
            ListSection(
                .serverMetrics,
                footer: String(localized: "Off by default. When on, this server samples its CPU, memory, disk, and GPU every 30 seconds for the Server Metrics page, and keeps the samples for 30 days."),
                items: settingRows(SettingsCatalog.serverMetricsEnabled, .serverMetrics) { .settingFailure($0) }
            ),
        ] + durableSessionsSection : []

        let serverSections: [ListSection<Section, Item>] = [
            ListSection(.summary, items: summary, state: summaryState),
        ] + warningsSection + [
            ListSection(.pages, items: [.modelProviders]
                // A server with places makes and changes its projects itself.
                + (serverHasPlaces ? [] : [.workspaces])
                + settingsEntries.map { .plugin($0.id) }
                // Only a server that edits Oppi's prompt texts (`origin=oppi`) has the page.
                + (model.info?.capabilities?.oppiFileEditing != nil ? [.promptTexts] : [])
                // A server with places lists its devices itself.
                + (serverHasPlaces ? [] : [.pairedDevices])
                + [.about]),
            ListSection(
                .badge,
                footer: badgeFooter,
                scope: .device,
                items: [.name, .badge]
            ),
        ] + wireGuardSection + serverConfigSections
        // A server without push, with the Live Activity experiment off, has nothing to notify with.
        let notificationSection: [ListSection<Section, Item>] = notificationItems.isEmpty ? [] : [ListSection(
            .notifications,
            header: String(localized: "Notifications"),
            footer: ServerNotificationsSection.footer(
                relayHost: relayHost,
                relayRefusesThisDevice: ServerNotificationsSection.relayRefusesThisDevice,
                pushEnabled: notifications.pushEnabled,
                liveActivity: showsLiveActivity
            ),
            scope: .deviceOnServer(name),
            items: notificationItems
        )]
        let deviceSections: [ListSection<Section, Item>] = notificationSection + [
            ListSection(
                .lock,
                footer: ScopedLockToggleRow.footer(for: serverHasPlaces ? "this server and its projects and sessions" : "this server and its workspaces and sessions"),
                scope: .device,
                items: [.lock]
            ),
        ] + (locks.saysPrivate(server.id) ? [ListSection(
            .lockPrivate,
            footer: String(localized: "Locks what is Private in \(name), with everything inside it, on this device only."),
            scope: .device,
            items: [.lockPrivate]
        )] : []) + [
            ListSection(
                .remove,
                footer: String(localized: "Removing a server only unpairs this device. It does not delete the server or its data."),
                scope: .device,
                items: [.remove]
            ),
        ]
        // The feature switches follow Durable Sessions and the device row it shows.
        return serverSections + startDurableSection + featureSections + deviceSections
    }

    /// What the badge's color says and, under a name chosen here, which server it is.
    private var badgeFooter: String {
        guard current.chosenName != nil else { return ServerBadgeViewController.footer }
        return String(localized: "This server calls itself \(current.ownName), at \(current.host).") + " " + ServerBadgeViewController.footer
    }

    /// This device's way to the server through a WireGuard configuration.
    private var wireGuardSection: [ListSection<Section, Item>] {
        [ListSection(
            .wireGuard,
            footer: String(localized: "Reach this server through a WireGuard configuration."),
            scope: .device,
            items: [.wireGuard]
        )]
    }

    /// The WireGuard row's value: the chosen configuration's name, None, or
    /// blank while the list cannot be read.
    private var wireGuardSummary: String {
        guard let id = current.wireGuardProfileId else { return String(localized: "None") }
        let store = coordinator.wireGuardProfiles
        guard store.loadState == .loaded else { return "" }
        return store.profile(id: id)?.name ?? String(localized: "Missing")
    }

    /// Whether this server serves Server Settings routes (`capabilities.surfaces.serverSettings`).
    private var offersServerSettings: Bool {
        model.info?.capabilities?.offersServerSettings
            ?? model.connection()?.offersServerSettings
            ?? true
    }

    /// Whether the server lists its feature switches (`features` in `/server/info`) and serves
    /// Server Settings routes; a server without `surfaces.serverSettings` has no `/server/features`
    /// endpoint to toggle.
    private var hasFeatureSwitches: Bool {
        offersServerSettings && coordinator.serverHasFeatureSwitches(server.id)
    }

    /// One switch per feature (`GET|PUT /server/features`), for every device that uses the
    /// server, each with a footer that says what off does.
    private var featureSections: [ListSection<Section, Item>] {
        guard hasFeatureSwitches else { return [] }
        return ServerFeature.allCases.map { feature in
            let setting = SettingsCatalog.feature(feature)
            return ListSection(
                .feature(feature),
                footer: setting.copy.footer,
                items: settingRows(setting, .feature(feature)) { .settingFailure($0) }
            )
        }
    }

    /// This device's default engine, shown under the server's switch while it is on: it
    /// changes nothing on a server that offers no durable sessions.
    private var startDurableSection: [ListSection<Section, Item>] {
        guard offersEngineChoice else { return [] }
        let durableOn = offersServerSettings
            ? settings?.read(SettingsCatalog.durableSessionsEnabled).current == true
            : model.connection()?.durableSessionsAvailable == true
        guard durableOn else { return [] }
        return [ListSection(
            .startDurable,
            footer: SettingsCatalog.startSessionsAsDurable.copy.footer,
            scope: .device,
            items: [.startDurable]
        )]
    }

    /// Whether this server lets anyone choose an engine: one that runs no classic sessions
    /// (`capabilities.profile`) keeps Durable Sessions on, so neither switch would do anything.
    private var offersEngineChoice: Bool {
        model.info?.capabilities?.offersClassicSessions ?? true
    }

    /// The server's Durable Sessions switch, where the server offers an engine choice.
    private var durableSessionsSection: [ListSection<Section, Item>] {
        guard offersEngineChoice else { return [] }
        return [ListSection(
            .durableSessions,
            footer: SettingsCatalog.durableSessionsEnabled.copy.footer,
            items: settingRows(SettingsCatalog.durableSessionsEnabled, .durableSessions) { .settingFailure($0) }
        )]
    }

    /// The device store, which holds Start Sessions as Durable and the experiments.
    private var deviceSettings: SettingsStore { coordinator.deviceSettings }

    /// The Live Activity switch shows while its experiment is on; read through the store, so
    /// the page redraws as the experiment flips. Off, each server's choice is kept, unshown.
    private var showsLiveActivity: Bool {
        deviceSettings.read(SettingsCatalog.experimentLiveActivity).current == true
    }

    /// The host the server's push relay is on, known while the server is connected.
    private var relayHost: String? {
        coordinator.connection(for: server.id)?.pushRelay?.host()
    }

    /// The relay this device registered with names it while the server is offline or reconnecting.
    private var relayHostForConsent: String? {
        relayHost ?? PushRegistration.savedRelay(serverId: server.id)?.host()
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .summary:
            let state = HostSwitcherBadgeState.make(for: current, coordinator: coordinator)
            return AnyHashable([
                AnyHashable(current.name),
                AnyHashable(current.resolvedBadgeIcon),
                AnyHashable(String(describing: state)),
                AnyHashable(Self.connectionStatusTitle(for: current, coordinator: coordinator)),
                AnyHashable(String(describing: locks.badge(.server(server.id)))),
                AnyHashable(ThemeRuntimeState.currentThemeID()),
            ])
        case .warning(let index):
            return AnyHashable(model.warnings.indices.contains(index) ? model.warnings[index].message : "")
        case .modelProviders:
            return AnyHashable([model.providerSummary, String(describing: model.providerSetupState)])
        case .workspaces:
            return AnyHashable(workspaceCount ?? "")
        case .pairedDevices:
            return AnyHashable(pairedDeviceCount ?? "")
        case .about:
            return AnyHashable(model.aboutSummary ?? "")
        case .plugin(let id):
            return AnyHashable(settingsEntries.first { $0.id == id })
        case .promptTexts, .liveActivityError, .liveActivitySystemOff, .badge:
            return AnyHashable(0)
        case .name:
            return AnyHashable([current.name, current.ownName, String(nameRevision)])
        case .wireGuard:
            return AnyHashable(wireGuardSummary)
        case .mobileOutputGuide:
            return settingInputs(SettingsCatalog.mobileOutputGuideEnabled)
        case .oppiDocsPrompt:
            return settingInputs(SettingsCatalog.oppiDocsPromptEnabled)
        case .oppiCliPrompt:
            return settingInputs(SettingsCatalog.oppiCliPromptEnabled)
        case .serverMetrics:
            return settingInputs(SettingsCatalog.serverMetricsEnabled)
        case .durableSessions:
            return settingInputs(SettingsCatalog.durableSessionsEnabled)
        case .startDurable:
            return settingInputs(SettingsCatalog.startSessionsAsDurable, store: deviceSettings)
        case .feature(let feature):
            return settingInputs(SettingsCatalog.feature(feature))
        case .settingFailure(let id):
            return settingFailureInputs(id)
        case .pushSwitch:
            return AnyHashable([
                AnyHashable(notifications.pushEnabled),
                AnyHashable(notifications.pushStatus),
                AnyHashable(notifications.redraws),
                AnyHashable(ServerNotificationsSection.relayRefusesThisDevice),
            ])
        case .pushWorking:
            return AnyHashable(0)
        case .pushError:
            return AnyHashable(notifications.pushFailure ?? "")
        case .liveActivitySwitch:
            return AnyHashable([
                AnyHashable(notifications.liveActivityEnabled),
                AnyHashable(notifications.liveActivityStatus),
                AnyHashable(notifications.redraws),
            ])
        case .liveActivityWorking:
            return AnyHashable(0)
        case .lock:
            return AnyHashable([
                AnyHashable(locks.isFlagged(lockScope)),
                AnyHashable(locks.isAuthenticating),
                AnyHashable(toggleRevision),
            ])
        case .lockPrivate:
            return AnyHashable([
                AnyHashable(locks.locksPrivate(on: server.id)),
                AnyHashable(locks.isAuthenticating),
                AnyHashable(toggleRevision),
            ])
        case .remove:
            return AnyHashable([current.nameWithHost, String(removingLastServer)])
        }
    }

    private var serverHasPlaces: Bool {
        model.info?.capabilities?.hasPlaces ?? model.connection()?.hasPlaces ?? false
    }

    private var workspaceCount: String? {
        coordinator.connection(for: server.id).map { String($0.workspaceStore.workspaces.count) }
    }

    private var pairedDeviceCount: String? {
        let current = coordinator.serverStore.server(for: server.id) ?? server
        guard let devices = model.pairedDevices else { return nil }
        return String(
            PairedDeviceRoster.rows(from: devices, currentDeviceId: current.deviceCredential?.deviceId).count
        )
    }

    private var lockScope: ScopedLockScope { .server(serverId: server.id) }

    // MARK: - Cells

    private lazy var indexRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        configureIndex(cell, item: item)
    }

    /// The failures a setting or a switch reports, and nothing the load says: the
    /// kit's state row, under each one's identifier.
    private lazy var noticeRow = UICollectionView.CellRegistration<SettingsStateRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        configureState(cell, item: item)
    }

    private lazy var actionRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        configureRemove(cell)
    }

    private lazy var summaryRow = UICollectionView.CellRegistration<ServerSettingsSummaryCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        let state = HostSwitcherBadgeState.make(for: current, coordinator: coordinator)
        cell.configure(
            name: current.name,
            status: Self.connectionStatusTitle(for: current, coordinator: coordinator),
            state: state,
            icon: current.resolvedBadgeIcon,
            lock: locks.badge(.server(server.id)),
            identifier: "server.summary"
        )
    }

    private lazy var nameRow = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        let color = SettingsStyle.current.title
        cell.configure(
            text: nameText ?? current.chosenName ?? "",
            placeholder: current.ownName,
            identifier: "server.name",
            label: String(localized: "Name"),
            autocapitalization: .words,
            textColor: color,
            labelColor: color,
            returnKey: .done,
            onReturn: { [weak self] in self?.commitName() },
            onChange: { [weak self, weak cell] typed in
                // An unfinished composition (marked text) is cut once it is done.
                if typed.count > PairedServer.maxChosenNameLength, let field = cell?.textField, field.markedTextRange == nil {
                    field.text = String(typed.prefix(PairedServer.maxChosenNameLength))
                }
                self?.nameText = cell?.textField.text ?? typed
            }
        )
    }

    override func prepareRegistrations() {
        _ = (indexRow, noticeRow, actionRow, summaryRow, nameRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .summary:
            collectionView.dequeueConfiguredReusableCell(using: summaryRow, for: indexPath, item: item)
        case .name:
            collectionView.dequeueConfiguredReusableCell(using: nameRow, for: indexPath, item: item)
        case .modelProviders, .workspaces, .plugin, .promptTexts, .pairedDevices, .about, .badge, .wireGuard:
            collectionView.dequeueConfiguredReusableCell(using: indexRow, for: indexPath, item: item)
        case .settingFailure, .pushWorking, .pushError,
             .liveActivityWorking, .liveActivityError, .liveActivitySystemOff:
            collectionView.dequeueConfiguredReusableCell(using: noticeRow, for: indexPath, item: item)
        case .remove:
            collectionView.dequeueConfiguredReusableCell(using: actionRow, for: indexPath, item: item)
        case .warning, .mobileOutputGuide, .oppiDocsPrompt, .oppiCliPrompt, .serverMetrics, .durableSessions, .startDurable,
             .feature, .pushSwitch, .liveActivitySwitch, .lock, .lockPrivate:
            super.dequeue(item, at: indexPath)
        }
    }

    /// Switch rows and the loading row, which are plain list cells.
    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        switch item {
        case .warning(let index):
            guard model.warnings.indices.contains(index) else { return }
            ServerWarningRow.configure(cell, warning: model.warnings[index], identifier: "server.warning.\(index)")
        case .mobileOutputGuide:
            settingToggleRow(cell, SettingsCatalog.mobileOutputGuideEnabled)
        case .oppiDocsPrompt:
            settingToggleRow(cell, SettingsCatalog.oppiDocsPromptEnabled)
        case .oppiCliPrompt:
            settingToggleRow(cell, SettingsCatalog.oppiCliPromptEnabled)
        case .serverMetrics:
            settingToggleRow(cell, SettingsCatalog.serverMetricsEnabled)
        case .durableSessions:
            settingToggleRow(cell, SettingsCatalog.durableSessionsEnabled)
        case .startDurable:
            settingToggleRow(cell, SettingsCatalog.startSessionsAsDurable, store: deviceSettings)
        case .feature(let feature):
            settingToggleRow(cell, SettingsCatalog.feature(feature))
        case .pushSwitch:
            switchRow(
                cell,
                title: String(localized: "Push Notifications"),
                systemImage: "bell.badge",
                isOn: notifications.pushEnabled,
                identifier: "server.push.enabled",
                isEnabled: notifications.pushStatus != .working && !ServerNotificationsSection.relayRefusesThisDevice
            ) { [weak self] isOn in self?.pushSwitchChanged(isOn) }
        case .liveActivitySwitch:
            switchRow(
                cell,
                title: String(localized: "Live Activities"),
                systemImage: "platter.filled.bottom.iphone",
                isOn: notifications.liveActivityEnabled,
                identifier: "server.liveActivity.enabled",
                isEnabled: notifications.liveActivityStatus != .working
            ) { [weak self] isOn in self?.liveActivitySwitchChanged(isOn) }
        case .lock:
            switchRow(
                cell,
                title: String(localized: "Lock Server"),
                isOn: locks.isFlagged(lockScope),
                identifier: "server.lock",
                isEnabled: !locks.isAuthenticating
            ) { [weak self] isOn in self?.lockSwitchChanged(isOn) }
        case .lockPrivate:
            switchRow(
                cell,
                title: String(localized: "Lock Private Projects"),
                isOn: locks.locksPrivate(on: server.id),
                identifier: "server.lockPrivate",
                isEnabled: !locks.isAuthenticating
            ) { [weak self] isOn in self?.lockPrivateSwitchChanged(isOn) }
        default:
            break
        }
    }

    /// A switch row. The one place this page builds one, so every switch reads the same.
    private func switchRow(
        _ cell: UICollectionViewListCell,
        title: String,
        systemImage: String? = nil,
        isOn: Bool,
        identifier: String,
        isEnabled: Bool,
        onChange: @escaping (Bool) -> Void
    ) {
        toggleRow(cell, title: title, isOn: isOn, identifier: identifier, isEnabled: isEnabled, onChange: onChange)
        guard let systemImage, var content = cell.contentConfiguration as? UIListContentConfiguration else { return }
        content.image = UIImage(systemName: systemImage)
        content.imageProperties.tintColor = SettingsStyle.current.accent
        cell.contentConfiguration = content
    }

    private func configureIndex(_ cell: SettingsIndexRowCell, item: Item) {
        switch item {
        case .modelProviders:
            cell.configure(
                title: HostSwitcherDestination.modelProviders.menuTitle,
                image: .symbol(HostSwitcherDestination.modelProviders.systemImage),
                value: model.providerSummary,
                valueNeedsAttention: model.providerSetupState == .needsConfiguration,
                identifier: "server.modelProviders.open"
            ) { [weak self] in self?.open(.modelProviders) }
        case .workspaces:
            cell.configure(
                title: String(localized: "Workspaces"),
                image: .symbol("square.grid.2x2"),
                value: workspaceCount,
                identifier: "server.manageWorkspaces"
            ) { [weak self] in self?.open(.workspaces) }
        case .plugin(let id):
            guard let entry = settingsEntries.first(where: { $0.id == id }) else { return }
            cell.configure(
                title: entry.title,
                image: .symbol(entry.icon),
                value: nil,
                identifier: "server.plugin.\(id)"
            ) { [weak self] in self?.open(item) }
        case .promptTexts:
            cell.configure(
                title: String(localized: "Prompt Texts"),
                image: .symbol("text.quote"),
                value: nil,
                identifier: "server.row.promptTexts"
            ) { [weak self] in self?.open(.promptTexts) }
        case .pairedDevices:
            cell.configure(
                title: String(localized: "Paired Devices"),
                image: .symbol("iphone.gen3"),
                value: pairedDeviceCount,
                identifier: "server.row.pairedDevices"
            ) { [weak self] in self?.open(.pairedDevices) }
        case .about:
            cell.configure(
                title: String(localized: "About This Server"),
                image: .symbol("info.circle"),
                value: model.aboutSummary,
                identifier: "server.row.about"
            ) { [weak self] in self?.open(.about) }
        case .badge:
            cell.configure(
                title: String(localized: "Badge Icon"),
                image: .symbol("app.badge"),
                value: nil,
                identifier: "server.row.badge"
            ) { [weak self] in self?.open(.badge) }
        case .wireGuard:
            cell.configure(
                title: String(localized: "WireGuard"),
                image: .symbol("network.badge.shield.half.filled"),
                value: wireGuardSummary,
                identifier: "server.row.wireGuard"
            ) { [weak self] in self?.open(.wireGuard) }
        default:
            break
        }
    }

    private func configureState(_ cell: SettingsStateRowCell, item: Item) {
        switch item {
        case .settingFailure(let id):
            guard let settings else { return }
            let retry: (() -> Void)? = settings.canRetry(id: id) ? { settings.retry(id: id) } : nil
            cell.configure(.failure(settings.failureReason(id: id) ?? "", retry: retry), identifier: "\(id).failure")
        case .pushWorking:
            cell.configure(.loading(String(localized: "Updating push notifications…")), identifier: "server.push.working")
        case .pushError:
            cell.configure(.failure(notifications.pushFailure ?? "", retry: nil), identifier: "server.push.error")
        case .liveActivityWorking:
            cell.configure(.loading(String(localized: "Updating Live Activities…")), identifier: "server.liveActivity.working")
        case .liveActivityError:
            cell.configure(
                .failure(String(localized: "Couldn't let this server update the Live Activity while Oppi is closed. Oppi tries again when it reconnects."), retry: nil),
                identifier: "server.liveActivity.error"
            )
        case .liveActivitySystemOff:
            cell.configure(
                .failure(String(localized: "Live Activities are off for Oppi in the Settings app."), retry: nil),
                identifier: "server.liveActivity.systemOff"
            )
        default:
            break
        }
    }

    private func configureRemove(_ cell: SettingsActionRowCell) {
        cell.configure(
            title: String(localized: "Remove Server"),
            systemImage: "trash",
            tint: .destructive,
            identifier: "server.remove",
            confirmation: Self.removal(serverName: current.nameWithHost, isLastServer: removingLastServer)
        ) { [weak self] in self?.removeServer() }
    }

    /// What asks before Remove Server: this device's pairing ends, so coming back takes a
    /// new pairing code or link, as a first pairing does.
    static func removal(serverName: String, isLastServer: Bool) -> Confirmation {
        Confirmation(
            title: isLastServer ? String(localized: "Remove only paired server?") : String(localized: "Remove \(serverName)?"),
            message: isLastServer
                ? String(localized: "This is the only paired server on this device. Removing it deletes its cached sessions and files from this device and returns you to onboarding. To reconnect, this device will need a new pairing code or link.")
                : String(localized: "This removes the server and its cached sessions and files from this device. It does not delete anything on the server. To reconnect, this device will need a new pairing code or link."),
            actionTitle: isLastServer ? String(localized: "Remove Last Server") : String(localized: "Remove Server"),
            style: .actionSheet,
            actionIdentifier: "server.remove.confirm"
        )
    }

    override func copyText(of item: Item) -> String? {
        guard case .warning(let index) = item, model.warnings.indices.contains(index) else { return nil }
        return model.warnings[index].message
    }

    // MARK: - Selection

    override func isSelectable(_ item: Item) -> Bool {
        switch item {
        case .modelProviders, .workspaces, .plugin, .promptTexts, .pairedDevices, .about, .badge, .wireGuard: true
        default: false
        }
    }

    override func select(_ item: Item) {
        open(item)
    }

    // MARK: - Actions

    /// Each page named here belongs to the pinned server: the pages take this page's
    /// model and server, and are tracked so the route can close them with this page.
    /// Providers is a routed screen and is not.
    private func open(_ item: Item) {
        let server = current
        switch item {
        case .modelProviders:
            root.navigation.open(.page(.modelProviders(ModelProvidersNavTarget(serverId: server.id))))
        case .workspaces:
            push(WorkspaceListViewController(server: server, root: root))
        case .plugin(let id):
            guard let entry = settingsEntries.first(where: { $0.id == id }), let connection = model.connection() else { return }
            push(PluginScreenViewController(entry: id, page: "list", title: entry.title, root: root, connection: connection))
        case .promptTexts:
            push(OppiPromptTextsViewController(root: root, connection: model.connection()))
        case .pairedDevices:
            push(ServerPairedDevicesViewController(model: model, server: server, root: root))
        case .about:
            push(ServerAboutViewController(model: model, server: server, root: root))
        case .badge:
            push(ServerBadgeViewController(server: server, root: root))
        case .wireGuard:
            push(ServerWireGuardViewController(server: server, root: root))
        default:
            break
        }
    }

    /// Pushes a page of this server's and tracks it.
    private func push(_ screen: UIViewController) {
        Router.push(screen, from: self)
        track(screen)
    }

    /// A save that settled without changing what the state says leaves the switch
    /// where the finger put it; drawing the rows again puts it back.
    private func redrawToggles() {
        toggleRevision += 1
        setNeedsUpdateProperties()
    }

    // MARK: - Name

    /// Saves what was typed: Done, or leaving the page. An empty name gives the server its own back.
    /// `errorsOn` says a failure instead of this page.
    private func commitName(errorsOn screen: UIViewController? = nil) {
        guard let typed = nameText else { return }
        nameText = nil
        nameRevision += 1
        let before = current.name
        do {
            try coordinator.serverStore.setName(id: server.id, to: typed)
        } catch {
            (screen ?? self).errorAlerts.show(
                title: String(localized: "Couldn\u{2019}t Rename Server"),
                message: String(localized: "The previous name stays. \(error.localizedDescription)")
            )
        }
        // Siri and Shortcuts keep the names they last read.
        if current.name != before { AgentShortcutPhrases.shared.refresh() }
        setNeedsUpdateProperties()
    }

    // MARK: - Lock

    /// Turning the lock on never asks and keeps this screen open for now; turning
    /// it off asks for device authentication and stays on after a cancel.
    private func lockSwitchChanged(_ isOn: Bool) {
        let scope = lockScope
        if isOn {
            locks.lock(scope, unlockedForNow: true)
            redrawToggles()
        } else {
            let locks = locks
            Task { [weak self] in
                _ = await locks.removeLock(scope)
                self?.redrawToggles()
            }
        }
    }

    /// As the lock's own switch: on never asks, off asks and stays on after a cancel.
    private func lockPrivateSwitchChanged(_ isOn: Bool) {
        if isOn {
            locks.lockPrivate(on: server.id)
            redrawToggles()
        } else {
            let (locks, id) = (locks, server.id)
            Task { [weak self] in
                await locks.stopLockingPrivate(on: id)
                self?.redrawToggles()
            }
        }
    }

    // MARK: - Notifications

    private func pushSwitchChanged(_ isOn: Bool) {
        guard isOn else {
            notifications.turnPushOff(connection: coordinator.connection(for: server.id))
            return
        }
        // The switch shows only while the relay is known.
        guard let connection = coordinator.connection(for: server.id), connection.pushRelay != nil else {
            notifications.redraw()
            return
        }
        let notifications = notifications
        PushEnableFlow.start(
            connection: connection,
            presenter: self,
            openPrivacyPolicy: { [weak self] in
                self?.root.opener.follow(.webLink(AppSupportLinks.privacyPolicyURL))
            },
            progress: { notifications.apply($0) }
        )
        // Nothing is on until the person agrees; the switch stays where the state says.
        notifications.redraw()
    }

    private func liveActivitySwitchChanged(_ isOn: Bool) {
        let server = server
        guard isOn,
              let consent = ServerNotificationsSection.consentForLiveActivityOn(
                  pushEnabled: notifications.pushEnabled,
                  relayHost: relayHostForConsent
              ) else {
            notifications.setLiveActivity(isOn, connection: coordinator.connection(for: server.id))
            return
        }
        presentConsent(consent) { [weak self] in
            guard let self else { return }
            notifications.setLiveActivity(true, connection: coordinator.connection(for: server.id))
        }
        notifications.redraw()
    }

    /// The same disclosure `PushEnableFlow` shows for push, for Live Activities.
    private func presentConsent(_ consent: ServerNotificationsSection.Consent, turnOn: @escaping () -> Void) {
        consent.present(
            from: self,
            identifier: "liveActivity.enable.disclosure",
            onTurnOn: turnOn,
            onCancel: { [weak self] in self?.notifications.redraw() },
            onPrivacyPolicy: { [weak self] in self?.root.opener.follow(.webLink(AppSupportLinks.privacyPolicyURL)) }
        )
    }

    // MARK: - Remove Server

    private var isRemoving = false

    private var removingLastServer: Bool {
        let remoteServers = coordinator.serverStore.servers
        return remoteServers.count == 1 && remoteServers.first?.id == server.id
    }

    /// What a removal says when the server did not confirm that this device is signed out: where to
    /// end the sign-in. A server with places keeps its own list of them.
    static func signInMayRemain(serverName: String, hasPlaces: Bool, software: String?) -> String {
        guard hasPlaces else {
            return String(localized: "This device may still be signed in to \(serverName): end that in Paired Devices on another device, or with “oppi devices” on the server.")
        }
        guard let software else {
            return String(localized: "This device may still be signed in to \(serverName): end that on the computer it runs on.")
        }
        return String(localized: "This device may still be signed in to \(serverName): end that in \(software) on your computer.")
    }

    /// Signs this device out of the pinned server, not whichever one is visible when this
    /// runs, and removes it, then closes the screen; the last server's removal goes to onboarding.
    private func removeServer() {
        guard !isRemoving else { return }
        isRemoving = true
        let server = current
        let coordinator = coordinator
        let root = root
        // Removing the visible server makes another one visible, which would swap the
        // route's page; the route is captured now, before that, so it can close.
        let route = route
        Task { @MainActor [self] in
            defer { isRemoving = false }
            guard await AppLockService.shared.authorizeProtectedAction(
                reason: String(localized: "Remove \(server.nameWithHost) from this device")
            ) else { return }
            route?.willFinish()
            // Read before the server is gone.
            let mayRemain = Self.signInMayRemain(
                serverName: server.nameWithHost, hasPlaces: serverHasPlaces,
                software: model.info?.name ?? model.connection()?.connectedServerName
            )
            let leave = { [self] in
                if coordinator.serverStore.servers.isEmpty {
                    root.navigation.app.showOnboarding = true
                } else if let route {
                    route.finish()
                } else {
                    Router.finish(self)
                }
            }
            let window = view.window
            let signedOut = await coordinator.signOutAndRemoveServer(id: server.id)
            if signedOut {
                leave()
            } else if viewIfLoaded?.window == nil {
                // The person left this page meanwhile: the window says it.
                leave()
                window?.rootViewController?.errorAlerts.show(title: String(localized: "Server Removed"), message: mayRemain)
            } else {
                errorAlerts.show(title: String(localized: "Server Removed"), message: mayRemain, onDismiss: leave)
            }
        }
    }

    // MARK: - Shared with About

    /// The connection line the summary and About This Server both show.
    static func connectionStatusTitle(for server: PairedServer, coordinator: ConnectionCoordinator) -> String {
        let state = HostSwitcherBadgeState.make(for: server, coordinator: coordinator)
        return ServerConnectionLanePresentation.title(
            server: server,
            connection: coordinator.connection(for: server.id),
            state: state,
            isPreparing: coordinator.preparingServerIds.contains(server.id)
        )
    }
}

// MARK: - Summary cell

/// The server's badge in its connection state's tint, its name with a lock badge, the
/// connection line under it. Read-only: one
/// accessibility element that reads the name, the state, and the lock.
final class ServerSettingsSummaryCell: UICollectionViewListCell {
    private let badge = SettingsServerBadgeView()
    private let nameLabel = UILabel()
    private let lockView = UIImageView()
    private let statusLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        for view in [badge, nameLabel, lockView, statusLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        nameLabel.font = .preferredFont(forTextStyle: .body)
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.numberOfLines = 0
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        lockView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption2, scale: .small)
        lockView.contentMode = .scaleAspectFit
        lockView.setContentHuggingPriority(.required, for: .horizontal)
        lockView.isAccessibilityElement = false
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.numberOfLines = 0
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            badge.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 24),
            badge.heightAnchor.constraint(equalToConstant: 24),
            nameLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 12),
            nameLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            lockView.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 5),
            lockView.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            statusLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
            statusLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            lockView.trailingAnchor.constraint(lessThanOrEqualTo: contentView.layoutMarginsGuide.trailingAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: contentView.layoutMarginsGuide.trailingAnchor),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            separatorLayoutGuide.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        name: String,
        status: String,
        state: ServerBadgeConnectionState,
        icon: ServerBadgeIcon,
        lock: ScopedLockState,
        identifier: String
    ) {
        let palette = ThemeRuntimeState.currentPalette()
        badge.apply(icon: icon, tint: state.uiColor(ComposerThemeColors(palette: palette)))
        nameLabel.text = name
        nameLabel.textColor = palette.ui.fg
        statusLabel.text = status
        statusLabel.textColor = palette.ui.comment
        var value = status
        switch lock {
        case .none:
            lockView.image = nil
        case .locked:
            lockView.image = UIImage(systemName: "lock.fill")
            value += ", " + String(localized: "Locked")
        case .unlocked:
            lockView.image = UIImage(systemName: "lock.open.fill")
            value += ", " + String(localized: "Unlocked")
        }
        lockView.tintColor = palette.ui.comment
        accessibilityIdentifier = identifier
        accessibilityLabel = name
        accessibilityValue = value
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        nameLabel.text = nil
        statusLabel.text = nil
        lockView.image = nil
        accessibilityIdentifier = nil
        accessibilityLabel = nil
        accessibilityValue = nil
    }
}
