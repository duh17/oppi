import UIKit

/// Settings > Privacy & Security: App Lock, Confirm New Servers, the AI services
/// this device allowed (each can be withdrawn), Load Remote Images, Draw Previews for Agents,
/// Phone Tools, Send Diagnostics, and the Privacy Policy link. All of it is saved on this device.
///
/// App Lock and Confirm New Servers guard themselves: changing or turning off an
/// active App Lock, and turning Confirm New Servers off while App Lock is on,
/// ask for device authentication first, so someone holding the unlocked app
/// cannot quietly weaken them. A cancelled prompt leaves the control where it was.
@MainActor
final class SettingsPrivacyViewController: ListScreenController<SettingsPrivacyViewController.Section, SettingsPrivacyViewController.Item> {
    enum Section: Hashable, Sendable {
        case appLock, confirmNewServers, aiServices, mcpViews, remoteImages, renderPreviews, phoneTools, diagnostics, privacyPolicy
    }
    enum Item: Hashable, Sendable {
        case appLock, confirmNewServers, remoteImages, renderPreviews, phoneTools, diagnostics, privacyPolicy
        /// One allowed AI service on one server (`AISharingConsent`).
        case aiService(serverId: String, kind: AISharingConsent.Recipient.Kind, id: String)
        /// A model for titles and suggestions this device answered Not Now.
        case declinedSideModel(serverId: String, id: String)
        /// An MCP server allowed to show views (`McpAppConsent`).
        case mcpView(McpAppConsent.Grant)
        /// No AI service allowed yet.
        case aiServicesNone
    }

    private let root: AppRootEnvironment
    private let appLock: AppLockService
    /// A switch that is on never goes out of sight, nor right as it is turned off.
    private let diagnosticsWereOn = AppPreferences.Telemetry.isEnabled

    init(root: AppRootEnvironment, appLock: AppLockService = .shared, settings: SettingsStore? = nil) {
        self.root = root
        self.appLock = appLock
        super.init(
            title: String(localized: "Privacy & Security"),
            listIdentifier: "settings.privacy.list",
            scope: .device,
            settings: settings ?? root.settings,
            headers: true,
            footers: true
        )
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Passcode and biometry can change in iOS Settings while Oppi is away.
        appLock.refreshAvailability()
    }

    // MARK: - Sections

    private var takesDiagnostics: Bool { root.coordinator.someServerTakes(\.takesDiagnostics) }

    override func sections() -> [ListSection<Section, Item>] {
        [
            ListSection(
                .appLock,
                footer: SettingsPrivacyCopy.appLockFooter(
                    timeout: appLock.timeout,
                    isAvailable: appLock.isAvailable,
                    method: appLock.method,
                    deviceName: Self.deviceName
                ),
                items: [.appLock]
            ),
            ListSection(
                .confirmNewServers,
                footer: SettingsPrivacyCopy.confirmNewServersFooter(
                    isOn: BiometricService.shared.isEnabled,
                    method: appLock.method,
                    deviceName: Self.deviceName,
                    canAuthenticate: appLock.isAvailable
                ),
                items: [.confirmNewServers]
            ),
            ListSection(
                .aiServices,
                header: String(localized: "AI Services"),
                footer: String(localized: "Before your prompts, attachments, voice, or text to read aloud first go through a server to a model provider or voice service, Oppi names it and asks. Withdraw one and Oppi asks again next time. Withdrawing doesn't delete what was already sent."),
                items: aiServiceItems.isEmpty ? [.aiServicesNone] : aiServiceItems
            ),
        ] + (McpAppConsent.device.grants.isEmpty ? [] : [
            ListSection(
                .mcpViews,
                header: String(localized: "Views in Chats"),
                footer: String(localized: "MCP servers you let show views in your chats, and where those may send what they get. Withdraw one and Oppi asks again at its next view."),
                items: McpAppConsent.device.servers.map(Item.mcpView)
            ),
        ]) + [
            ListSection(
                .remoteImages,
                footer: SettingsCatalog.remoteImages.copy.footer,
                items: [.remoteImages]
            ),
        ] + (root.coordinator.someServerTakes(\.offersRenderPreview) ? [
            ListSection(
                .renderPreviews,
                footer: SettingsCatalog.renderPreviews.copy.footer,
                items: [.renderPreviews]
            ),
        ] : []) + [ListSection(
            .phoneTools,
            footer: PhoneToolsEntry.footer,
            items: [.phoneTools]
        )] + (takesDiagnostics || diagnosticsWereOn ? [
            ListSection(
                .diagnostics,
                footer: !AppPreferences.Telemetry.isEnabled
                    ? String(localized: "Diagnostics uploads are off.")
                    : takesDiagnostics
                    ? String(localized: "Diagnostics are sent only to your server.")
                    : String(localized: "Your server takes no diagnostics, so none are sent."),
                items: [.diagnostics]
            ),
        ] : []) + [
            ListSection(
                .privacyPolicy,
                footer: String(localized: "Explains where Oppi data goes. Opens using your Open Links setting."),
                items: [.privacyPolicy]
            ),
        ]
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .appLock:
            AnyHashable([AnyHashable(appLock.timeout), AnyHashable(appLock.isAvailable), AnyHashable(appLock.isAuthenticating)])
        case .confirmNewServers:
            AnyHashable([AnyHashable(BiometricService.shared.isEnabled), AnyHashable(appLock.isAvailable), AnyHashable(appLock.isAuthenticating)])
        case .diagnostics:
            AnyHashable(AppPreferences.Telemetry.isEnabled)
        case .remoteImages:
            settingInputs(SettingsCatalog.remoteImages)
        case .renderPreviews:
            settingInputs(SettingsCatalog.renderPreviews)
        case .phoneTools:
            settingInputs(SettingsCatalog.phoneTools)
        case .privacyPolicy, .aiServicesNone:
            AnyHashable(0)
        case .mcpView(let grant):
            AnyHashable([AnyHashable(grant), AnyHashable(serverName(grant.serverID))])
        case .aiService(let serverId, _, _), .declinedSideModel(let serverId, _):
            AnyHashable([
                AnyHashable(grant(for: item)?.recipient.name), AnyHashable(grant(for: item)?.allowedHosts),
                AnyHashable(serverName(serverId)),
            ])
        }
    }

    // MARK: - Cells

    private lazy var menuRow = UICollectionView.CellRegistration<SettingsMenuRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        let shown = appLock.timeout
        cell.configure(
            title: String(localized: "App Lock"),
            identifier: "settings.appLock",
            // A change needs a successful authentication, which a device
            // without a passcode cannot give: the value shows but cannot open.
            isEnabled: appLock.isAvailable && !appLock.isAuthenticating,
            value: shown.title,
            menu: { [weak self] in
                AppLockTimeout.allCases.map { timeout in
                    SettingsMenuOption(title: timeout.title, selected: timeout == shown) { [weak self] in
                        self?.changeAppLock(to: timeout)
                    }
                }
            }
        )
    }

    private lazy var linkRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        cell.configure(
            title: String(localized: "Privacy Policy"),
            systemImage: "hand.raised",
            identifier: "settings.privacyPolicy",
            hint: String(localized: "Opens Oppi's public Privacy Policy")
        ) { [weak self] in
            self?.root.opener.follow(.webLink(AppSupportLinks.privacyPolicyURL))
        }
    }

    private lazy var aiServiceRow = UICollectionView.CellRegistration<SettingsEntryRowCell, Item> { [weak self] cell, _, item in
        guard let self, let grant = grant(for: item) else { return }
        let isDeclined = if case .declinedSideModel = item { true } else { false }
        let caption = isDeclined
            ? SettingsPrivacyCopy.declinedSideModelCaption(serverName: serverName(grant.serverId))
            : SettingsPrivacyCopy.aiServiceCaption(grant, serverName: serverName(grant.serverId))
        let systemImage = switch grant.recipient.kind {
        case .modelProvider: "sparkles"
        case .dictation, .liveVoice, .speech, .dictationServer: "waveform"
        }
        cell.configure(
            title: SettingsPrivacyCopy.aiServiceTitle(grant.recipient),
            caption: caption,
            value: isDeclined ? String(localized: "Not Allowed") : nil,
            systemImage: systemImage,
            identifier: "settings.aiServices.\(isDeclined ? "declined" : grant.recipient.kind.rawValue).\(grant.recipient.id)"
        ) { [weak self, weak cell] in
            if isDeclined {
                self?.askAgain(grant)
            } else {
                self?.confirmWithdraw(grant, anchor: cell)
            }
        }
    }

    private lazy var mcpViewRow = UICollectionView.CellRegistration<SettingsEntryRowCell, Item> { [weak self] cell, _, item in
        guard let self, case .mcpView(let grant) = item else { return }
        cell.configure(
            title: grant.name,
            caption: [
                serverName(grant.serverID),
                grant.hosts.isEmpty ? String(localized: "Reaches no website") : String(localized: "Reaches \(grant.hosts.formatted(.list(type: .and)))"),
            ].compactMap(\.self).joined(separator: " \u{00B7} "),
            systemImage: IconRole.entityMcpServer.appleName,
            identifier: "settings.mcpViews.\(grant.name)"
        ) { [weak self, weak cell] in
            guard let self else { return }
            Confirmation(
                title: String(localized: "Withdraw \(grant.name)?"),
                message: String(localized: "Its views stop showing until you allow them again."),
                actionTitle: String(localized: "Withdraw"),
                isDestructive: true,
                actionIdentifier: "settings.mcpViews.withdraw"
            ).present(from: self, anchor: cell) {
                McpAppConsent.device.withdraw(grant)
                // One that runs ends, and asks before it shows again.
                LivePageCenter.shared.stop()
            }
        }
    }

    private lazy var phoneToolsRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        PhoneToolsEntry.configure(cell, from: self, place: .privacy)
    }

    private lazy var aiServicesNoneRow = UICollectionView.CellRegistration<SettingsStateRowCell, Item> { cell, _, _ in
        cell.configure(.message(String(localized: "None yet")), identifier: "settings.aiServices.none")
    }

    override func prepareRegistrations() {
        _ = (menuRow, linkRow, aiServiceRow, mcpViewRow, phoneToolsRow, aiServicesNoneRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .appLock: collectionView.dequeueConfiguredReusableCell(using: menuRow, for: indexPath, item: item)
        case .privacyPolicy: collectionView.dequeueConfiguredReusableCell(using: linkRow, for: indexPath, item: item)
        case .aiService, .declinedSideModel: collectionView.dequeueConfiguredReusableCell(using: aiServiceRow, for: indexPath, item: item)
        case .mcpView: collectionView.dequeueConfiguredReusableCell(using: mcpViewRow, for: indexPath, item: item)
        case .aiServicesNone: collectionView.dequeueConfiguredReusableCell(using: aiServicesNoneRow, for: indexPath, item: item)
        case .phoneTools: collectionView.dequeueConfiguredReusableCell(using: phoneToolsRow, for: indexPath, item: item)
        case .confirmNewServers, .remoteImages, .renderPreviews, .diagnostics: super.dequeue(item, at: indexPath)
        }
    }

    override func rowActions(for item: Item) -> [ListRowAction] {
        guard case .aiService = item, let grant = grant(for: item) else { return [] }
        return [ListRowAction(
            title: String(localized: "Withdraw"),
            systemImage: "hand.raised.slash",
            style: .destructive
        ) { [weak self] done in
            self?.withdraw(grant)
            done(true)
        }]
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        switch item {
        case .confirmNewServers:
            toggleRow(
                cell,
                title: String(localized: "Confirm New Servers"),
                isOn: BiometricService.shared.isEnabled,
                identifier: "settings.confirmNewServers",
                isEnabled: !appLock.isAuthenticating
            ) { [weak self] in self?.changeConfirmNewServers(to: $0) }
        case .remoteImages:
            settingToggleRow(cell, SettingsCatalog.remoteImages)
        case .renderPreviews:
            settingToggleRow(cell, SettingsCatalog.renderPreviews)
        case .diagnostics:
            toggleRow(
                cell,
                title: String(localized: "Send Diagnostics"),
                isOn: AppPreferences.Telemetry.isEnabled,
                identifier: "settings.sendDiagnostics"
            ) { [weak self] in self?.setDiagnostics($0) }
        case .appLock, .privacyPolicy, .aiService, .declinedSideModel, .mcpView, .phoneTools, .aiServicesNone:
            break
        }
    }

    // MARK: - AI services

    private let aiConsent = AISharingConsent.device

    /// This device's grants, newest first. Read on each pass, so a grant made in a chat shows
    /// when the page comes back on screen.
    private var aiGrants: [AISharingConsent.Grant] {
        aiConsent.grants.sorted { $0.grantedAt > $1.grantedAt }
    }

    private var aiServiceItems: [Item] {
        aiGrants.map { .aiService(serverId: $0.serverId, kind: $0.recipient.kind, id: $0.recipient.id) }
            + aiConsent.declinedSideModels.map { .declinedSideModel(serverId: $0.serverId, id: $0.recipient.id) }
    }

    /// The permission a row shows, or the Not Now it can take back.
    private func grant(for item: Item) -> AISharingConsent.Grant? {
        switch item {
        case .aiService(let serverId, let kind, let id):
            aiConsent.grants.first {
                $0.serverId == serverId && $0.recipient.kind == kind && $0.recipient.id == id
            }
        case .declinedSideModel(let serverId, let id):
            aiConsent.declinedSideModels.first { $0.serverId == serverId && $0.recipient.id == id }
        default: nil
        }
    }

    /// The sheet of the first question again; only Allow changes anything.
    private func askAgain(_ declined: AISharingConsent.Grant) {
        var recipient = declined.recipient
        recipient.hosts = declined.allowedHosts
        recipient.isSideModel = true
        Task { [recipient] in
            guard await AISharingConsentPrompt.answer(about: recipient, from: self) == true else { return }
            aiConsent.grant(recipient, serverId: declined.serverId)
            setNeedsUpdateProperties()
        }
    }

    private func serverName(_ serverId: String) -> String? {
        root.coordinator.serverStore.server(for: serverId)?.name
    }

    private func confirmWithdraw(_ grant: AISharingConsent.Grant, anchor: UIView?) {
        Confirmation(
            title: String(localized: "Withdraw permission for \(grant.recipient.name)?"),
            message: String(localized: "Oppi asks again before it next sends to it. What was already sent isn't deleted."),
            actionTitle: String(localized: "Withdraw"),
            actionIdentifier: "settings.aiServices.withdraw"
        ).present(from: self, anchor: anchor) { [weak self] in
            self?.withdraw(grant)
        }
    }

    private func withdraw(_ grant: AISharingConsent.Grant) {
        aiConsent.withdraw(grant.recipient, serverId: grant.serverId)
        setNeedsUpdateProperties()
    }

    // MARK: - Changes

    /// Changing an active App Lock always asks for device authentication
    /// first; turning it on from Off is direct, since nothing is protected yet.
    /// A refused or impossible prompt leaves the stored timeout unchanged.
    /// Returns once the change is made or refused.
    @discardableResult
    func changeAppLock(to timeout: AppLockTimeout) -> Task<Void, Never> {
        Task { [appLock] in
            guard timeout != appLock.timeout else { return }
            guard appLock.isEnabled else {
                appLock.setTimeout(timeout)
                return
            }
            if await appLock.authorizeProtectedAction(reason: String(localized: "Change App Lock")) {
                appLock.setTimeout(timeout)
            }
        }
    }

    /// Turning Confirm New Servers off while App Lock is on asks first; every
    /// other change is made at once. Returns once the change is made or refused.
    @discardableResult
    func changeConfirmNewServers(to enabled: Bool) -> Task<Void, Never> {
        Task { [appLock, weak self] in
            if !enabled, appLock.isEnabled {
                guard await appLock.authorizeProtectedAction(reason: String(localized: "Turn off Confirm New Servers")) else {
                    self?.setNeedsUpdateProperties()
                    return
                }
            }
            BiometricService.shared.isEnabled = enabled
            self?.setNeedsUpdateProperties()
        }
    }

    private func setDiagnostics(_ enabled: Bool) {
        AppPreferences.Telemetry.setEnabled(enabled)
        MetricKitService.shared.refreshAfterPreferenceChange()
        DeviceResourceSampler.shared.refreshAfterPreferenceChange()
        setNeedsUpdateProperties()
    }

    private static var deviceName: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }
}

/// The words Privacy & Security shows under its App Lock and Confirm New
/// Servers controls, for the current setting and the device's authentication.
enum SettingsPrivacyCopy {
    static func aiServiceTitle(_ recipient: AISharingConsent.Recipient) -> String {
        switch recipient.kind {
        case .modelProvider: recipient.name
        case .dictation, .dictationServer: String(localized: "Dictation: \(recipient.name)")
        case .liveVoice: String(localized: "Live Voice: \(recipient.name)")
        case .speech: String(localized: "Read Aloud: \(recipient.name)")
        }
    }

    /// A model provider with the hosts the permission is for, when the server named them; a voice
    /// service's title is its host.
    static func aiServiceCaption(_ grant: AISharingConsent.Grant, serverName: String?) -> String {
        let server = serverName ?? String(localized: "a removed server")
        let own = AISharingConsent.Recipient.serverComputer
        let hosts = grant.allowedHosts.map { $0 == own ? String(localized: "your server's computer") : $0 }
        return switch grant.recipient.kind {
        case .modelProvider where grant.allowedHosts == [own]:
            String(localized: "Model provider on your server's computer, through \(server)")
        case .modelProvider where !hosts.isEmpty:
            String(localized: "Model provider at \(hosts.formatted(.list(type: .and))), through \(server)")
        case .modelProvider: String(localized: "Model provider, through \(server)")
        case .dictation, .liveVoice, .speech: String(localized: "Voice, through \(server)")
        case .dictationServer: String(localized: "Voice, straight from this device")
        }
    }

    static func declinedSideModelCaption(serverName: String?) -> String {
        let server = serverName ?? String(localized: "a removed server")
        return String(localized: "Not used for titles and suggestions, through \(server). Tap to allow.")
    }

    static func authenticationPhrase(method: DeviceOwnerAuthentication.Method, deviceName: String) -> String {
        method == .passcode
            ? "your \(deviceName) passcode"
            : "\(method.name) or your \(deviceName) passcode"
    }

    static func confirmNewServersFooter(
        isOn: Bool,
        method: DeviceOwnerAuthentication.Method,
        deviceName: String,
        canAuthenticate: Bool
    ) -> String {
        guard isOn else {
            return "New and changed servers are trusted without device authentication. A pairing link still asks."
        }
        guard canAuthenticate else {
            return "Asks you to confirm in Oppi before it trusts a new server or a server whose identity changed, because this \(deviceName) has no passcode."
        }
        return "Asks for \(authenticationPhrase(method: method, deviceName: deviceName)) before Oppi trusts a new server or a server whose identity changed."
    }

    static func appLockFooter(
        timeout: AppLockTimeout,
        isAvailable: Bool,
        method: DeviceOwnerAuthentication.Method,
        deviceName: String
    ) -> String {
        guard isAvailable else {
            guard timeout.isEnabled else {
                return "Set a passcode on this \(deviceName) to use App Lock."
            }
            return "App Lock is on, but this \(deviceName) has no passcode. Oppi stays locked until you set one in iOS Settings."
        }
        let scope = "It does not protect data on your servers or other paired devices."
        let when: String
        switch timeout {
        case .off:
            return "Oppi opens without asking. App Lock guards Oppi from someone holding your unlocked \(deviceName). \(scope)"
        case .immediately:
            when = "every time you return"
        case .oneMinute:
            when = "after 1 minute away"
        case .fiveMinutes:
            when = "after 5 minutes away"
        case .fifteenMinutes:
            when = "after 15 minutes away"
        }
        let unlock = method == .passcode
            ? "Oppi asks for your \(deviceName) passcode \(when), never while it is open."
            : "Oppi asks for \(method.name) \(when), never while it is open. Your \(deviceName) passcode also unlocks it."
        let share = method == .passcode ? "your passcode" : method.name
        return "\(unlock) While App Lock is on, Oppi's own notifications and Live Activities never show session text, and Share asks for \(share) each time. \(scope)"
    }
}
