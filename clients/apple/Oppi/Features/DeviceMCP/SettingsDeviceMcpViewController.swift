import UIKit

/// MCP Servers on This iPhone (`McpServersRouteViewController`): the Phone row (`PhoneToolsEntry`), then, while the
/// MCP Servers experiment is on (`SettingsCatalog.experimentDeviceMcp`), the network MCP servers This iPhone's
/// sessions use, each with its status (`DeviceMcpService.status`), opening its page. The bar holds the route's host
/// switcher and, with the experiment, Add Server, as a server's MCP Servers view does. The experiment is read through
/// the settings store, so a flip while the page shows redraws it.
final class SettingsDeviceMcpViewController: ListScreenController<SettingsDeviceMcpViewController.Section, SettingsDeviceMcpViewController.Item> {
    enum Section: Hashable, Sendable { case phone, servers }
    enum Item: Hashable, Sendable {
        case phone
        case server(UUID)
        case none
    }

    private let service: DeviceMcpService
    private var statuses: [UUID: DeviceMcpServerStatus] = [:]
    private var probes: [Task<Void, Never>] = []

    init(service: DeviceMcpService, settings: SettingsStore) {
        self.service = service
        super.init(
            title: String(localized: "MCP Servers"), listIdentifier: "settings.deviceMcp.list",
            settings: settings, headers: true, footers: true
        )
    }

    /// The MCP Servers experiment, where This iPhone runs (`PlatformCapabilities.deviceHostAvailable`).
    private var experimentOn: Bool {
        PlatformCapabilities.deviceHostAvailable && settings?.read(SettingsCatalog.experimentDeviceMcp).current == true
    }

    /// What the page last showed of the experiment: a flip asks the servers again.
    private var shownExperiment: Bool?

    private lazy var addItem: UIBarButtonItem = {
        let item = UIBarButtonItem(
            title: String(localized: "Add Server"), image: UIImage.icon(.actionAdd),
            primaryAction: UIAction { [weak self] _ in self?.presentAdd() }
        )
        item.accessibilityIdentifier = "settings.deviceMcp.add"
        return item
    }()

    override func updateProperties() {
        super.updateProperties()
        let switcher = (parent as? any PinnedServerRouting)?.hostSwitcherItem
        let on = experimentOn
        let add = on ? addItem : nil
        ListScreen.setBarItems(trailing: [switcher, add].compactMap(\.self), leading: [], on: pinnedRouteNavigationItem)
        if isShowing, let shown = shownExperiment, shown != on { refreshStatuses() }
        shownExperiment = on
    }

    private func presentAdd() {
        let sheet = DeviceMcpAddServerViewController(service: service) { [weak self] in self?.refreshStatuses() }
        Router.present(sheet, presentation: .sheet.inNavigation(), from: self)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshStatuses()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        for probe in probes { probe.cancel() }
        probes = []
    }

    /// Every server shows Checking… until its own answer arrives. None is asked while the experiment is off.
    private func refreshStatuses() {
        for probe in probes { probe.cancel() }
        let servers = experimentOn ? service.store.servers : []
        statuses = Dictionary(uniqueKeysWithValues: servers.map { ($0.id, .checking) })
        setNeedsUpdateProperties()
        probes = servers.map { server in
            Task { [weak self] in
                guard let status = await self?.service.status(of: server), !Task.isCancelled, let self else { return }
                statuses[server.id] = status
                setNeedsUpdateProperties()
            }
        }
    }

    override func sections() -> [ListSection<Section, Item>] {
        let phone = PhoneToolsEntry.shows
            ? [ListSection<Section, Item>(.phone, footer: PhoneToolsEntry.footer, items: [.phone])] : []
        guard experimentOn else { return phone }
        let servers = service.store.servers
        return phone + [
            ListSection(
                .servers,
                header: String(localized: "Servers"),
                footer: String(localized: "Scripts in This \(PlatformCapabilities.deviceName)'s sessions call a server's tools as mcp__<name>__<tool>. A tool's arguments go to the server you added; sign-in tokens stay on this device."),
                items: servers.isEmpty ? [.none] : servers.map { .server($0.id) }
            ),
        ]
    }

    override func inputs(of item: Item) -> AnyHashable {
        if item == .phone { return AnyHashable(PhoneToolsEntry.value) }
        guard case .server(let id) = item, let server = service.store.server(id) else { return AnyHashable(0) }
        return AnyHashable([AnyHashable(server), AnyHashable(statuses[id])])
    }

    private lazy var serverRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, item in
        guard let self, case .server(let id) = item, let server = service.store.server(id) else { return }
        cell.configure(
            title: server.name,
            image: .symbol(IconRole.entityMcpServer.appleName),
            value: (statuses[id] ?? .checking).text,
            identifier: "settings.deviceMcp.server.\(server.name)"
        ) { [weak self] in
            guard let self else { return }
            Router.push(DeviceMcpServerViewController(service: service, serverId: id), from: self)
        }
    }

    private lazy var phoneRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        PhoneToolsEntry.configure(cell, from: self)
    }

    override func prepareRegistrations() {
        _ = (phoneRow, serverRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .phone: collectionView.dequeueConfiguredReusableCell(using: phoneRow, for: indexPath, item: item)
        case .server: collectionView.dequeueConfiguredReusableCell(using: serverRow, for: indexPath, item: item)
        case .none: super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        var content = content(.info)
        content.text = String(localized: "None")
        cell.contentConfiguration = content
        cell.accessibilityIdentifier = "settings.deviceMcp.none"
    }
}

/// One server's page: its URL and whether sessions use it; its access: the status, Allow… when its origin isn't
/// allowed, and its credentials (a pasted token to replace or remove, or a sign-in to start, redo or end); the tools
/// that run without asking (each removable); and Remove Server.
final class DeviceMcpServerViewController: ListScreenController<DeviceMcpServerViewController.Section, DeviceMcpServerViewController.Item> {
    enum Section: Hashable, Sendable { case server, access, approvals, remove }
    enum Item: Hashable, Sendable {
        case url, enabled
        case status, allow, signIn, signOut, enterToken, removeToken
        case grant(String)
        case noGrants
        case remove
    }

    /// What the page knows of the server's credentials on this device.
    private struct Credentials: Hashable {
        var token = false
        var signedIn = false
    }

    private let service: DeviceMcpService
    private let serverId: UUID
    private var status: DeviceMcpServerStatus = .checking
    private var credentials = Credentials()
    private var signingIn = false
    private var browser: DeviceMcpAuthenticationSessionBrowser?
    private var probe: Task<Void, Never>?

    init(service: DeviceMcpService, serverId: UUID) {
        self.service = service
        self.serverId = serverId
        let name = service.store.server(serverId)?.name ?? ""
        super.init(title: name, listIdentifier: "settings.deviceMcp.detail.list", headers: true, footers: true)
    }

    private var server: DeviceMcpServer? { service.store.server(serverId) }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refresh()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        probe?.cancel()
    }

    /// Reads the credentials, then asks the server; the status shows Checking… until it answers.
    private func refresh() {
        guard let server else { return }
        probe?.cancel()
        status = .checking
        setNeedsUpdateProperties()
        probe = Task { [weak self, service] in
            let token = service.credentials.pastedToken(server) != nil
            let signedIn = await service.credentials.signIn(server) != nil
            let status = await service.status(of: server)
            guard !Task.isCancelled, let self else { return }
            credentials = Credentials(token: token, signedIn: signedIn)
            self.status = status
            setNeedsUpdateProperties()
        }
    }

    override func sections() -> [ListSection<Section, Item>] {
        guard let server else { return [] }
        let grants = service.store.grants.filter { $0.server == serverId }.map(\.tool).sorted()
        let canSignIn = DeviceMcpCredentials.resource(of: server.url) != nil
        var access: [Item] = [.status]
        if status == .notAllowed { access.append(.allow) }
        if credentials.token {
            access += [.enterToken, .removeToken]
        } else if credentials.signedIn {
            access += [.signIn, .signOut]
        } else if status == .needsSignIn, canSignIn {
            access += [.signIn, .enterToken]
        } else if status != .checking {
            // Without a token and with no Sign In to offer (Can't Reach, Off, or a sign-in Oppi can't do), a token is
            // the way in.
            access.append(.enterToken)
        }
        let host = server.url.host(percentEncoded: false) ?? server.url.absoluteString
        let kept = String(localized: "Tokens stay in this device's Keychain and go only to requests for this server's URL.")
        let accessFooter = if status == .notAllowed {
            String(localized: "This device may not send tool calls to \(host), so sessions don't use this server. Allow… asks again.")
        } else if status == .needsSignIn, !canSignIn, !credentials.token {
            String(localized: "Over http, this server can't use sign-in; it needs a token.") + " " + kept
        } else {
            kept
        }
        return [
            ListSection(
                .server,
                footer: String(localized: "Sessions that open while it's on can call this server's tools. Turning it off stops their calls at once."),
                items: [.url, .enabled]
            ),
            ListSection(.access, header: String(localized: "Access"), footer: accessFooter, items: access),
            ListSection(
                .approvals,
                header: String(localized: "Always Allowed"),
                footer: String(localized: "These tools run without asking. Read-only tools never ask. Swipe to remove one; it then asks again."),
                items: grants.isEmpty ? [.noGrants] : grants.map(Item.grant)
            ),
            ListSection(.remove, items: [.remove]),
        ]
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .enabled, .url: AnyHashable(server)
        case .status: AnyHashable(status)
        case .signIn: AnyHashable([AnyHashable(credentials), AnyHashable(signingIn)])
        case .enterToken: AnyHashable(credentials)
        case .allow, .signOut, .removeToken, .grant, .noGrants, .remove: AnyHashable(0)
        }
    }

    private lazy var actionRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, item in
        guard let self, let server else { return }
        switch item {
        case .allow:
            cell.configure(title: String(localized: "Allow…"), systemImage: IconRole.actionAllow.appleName, identifier: "settings.deviceMcp.allow") { [weak self] in
                self?.allow(server)
            }
        case .signIn:
            cell.configure(
                title: credentials.signedIn ? String(localized: "Sign In Again") : String(localized: "Sign In"),
                systemImage: IconRole.actionSignIn.appleName,
                identifier: "settings.deviceMcp.signIn",
                isBusy: signingIn
            ) { [weak self] in self?.signIn() }
        case .signOut:
            cell.configure(
                title: String(localized: "Sign Out"),
                systemImage: IconRole.actionSignOut.appleName,
                tint: .destructive,
                identifier: "settings.deviceMcp.signOut"
            ) { [weak self] in
                self?.change { try await $0.signOut(server) }
            }
        case .enterToken:
            cell.configure(
                title: credentials.token ? String(localized: "Replace Token…") : String(localized: "Use a Token…"),
                systemImage: IconRole.actionEnterToken.appleName,
                identifier: "settings.deviceMcp.token"
            ) { [weak self] in
                guard let self else { return }
                let sheet = DeviceMcpTokenViewController(service: service, server: server, replacing: credentials.token) { [weak self] in
                    self?.refresh()
                }
                Router.present(sheet, presentation: .sheet.detents([.medium()]).inNavigation(), from: self)
            }
        case .removeToken:
            cell.configure(
                title: String(localized: "Remove Token"),
                systemImage: IconRole.actionRemove.appleName,
                tint: .destructive,
                identifier: "settings.deviceMcp.removeToken",
                confirmation: Confirmation(
                    title: String(localized: "Remove the token?"),
                    message: String(localized: "\(server.name) gets no token from this device until you enter one again."),
                    actionTitle: String(localized: "Remove Token"),
                    actionIdentifier: "settings.deviceMcp.removeToken.confirm"
                )
            ) { [weak self] in
                self?.change { try $0.setToken(nil, for: server) }
            }
        default:
            cell.configure(
                title: String(localized: "Remove Server"),
                systemImage: IconRole.actionRemove.appleName,
                tint: .destructive,
                identifier: "settings.deviceMcp.remove",
                confirmation: Confirmation(
                    title: String(localized: "Remove \(server.name)?"),
                    message: String(localized: "Its sign-in, token, Always Allow choices and permission to send tool calls are removed from this device."),
                    actionTitle: String(localized: "Remove Server"),
                    actionIdentifier: "settings.deviceMcp.remove.confirm"
                )
            ) { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    do {
                        try await self.service.remove(server)
                        Router.finish(self)
                    } catch {
                        self.errorAlerts.show(title: String(localized: "Not Removed"), message: error.localizedDescription)
                        self.refresh()
                    }
                }
            }
        }
    }

    override func prepareRegistrations() {
        _ = actionRow
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .allow, .signIn, .signOut, .enterToken, .removeToken, .remove:
            collectionView.dequeueConfiguredReusableCell(using: actionRow, for: indexPath, item: item)
        case .url, .enabled, .status, .grant, .noGrants:
            super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        guard let server else { return }
        var content = content(.info)
        switch item {
        case .url:
            content.text = String(localized: "URL")
            content.secondaryText = server.url.absoluteString
            content.secondaryTextProperties.numberOfLines = 0
            cell.accessibilityIdentifier = "settings.deviceMcp.url"
        case .enabled:
            toggleRow(cell, title: String(localized: "Use in Sessions"), isOn: server.enabled, identifier: "settings.deviceMcp.enabled") { [weak self] on in
                guard let self else { return }
                service.store.setEnabled(serverId, on)
                refresh()
            }
            return
        case .status:
            content.text = String(localized: "Status")
            content.secondaryText = status.text
            cell.accessibilityIdentifier = "settings.deviceMcp.status"
        case .grant(let tool):
            content.text = tool
            cell.accessibilityIdentifier = "settings.deviceMcp.grant.\(tool)"
        case .noGrants:
            content.text = String(localized: "None")
            cell.accessibilityIdentifier = "settings.deviceMcp.noGrants"
        case .allow, .signIn, .signOut, .enterToken, .removeToken, .remove:
            break
        }
        cell.contentConfiguration = content
    }

    override func rowActions(for item: Item) -> [ListRowAction] {
        guard case .grant(let tool) = item else { return [] }
        return [ListRowAction(title: String(localized: "Remove"), systemImage: IconRole.actionRemove.appleName, style: .destructive) { [weak self] completion in
            guard let self else { return completion(false) }
            service.store.revoke(DeviceMcpGrant(server: serverId, tool: tool))
            setNeedsUpdateProperties()
            completion(true)
        }]
    }

    /// Runs a change to the server's credentials; a failure shows and the page stays.
    private func change(_ body: @escaping @MainActor (DeviceMcpService) async throws -> Void) {
        Task { @MainActor in
            do { try await body(service) } catch { errorAlerts.show(message: error.localizedDescription) }
            refresh()
        }
    }

    /// Asks again whether this device may send tool calls to the server's origin.
    private func allow(_ server: DeviceMcpServer) {
        guard let recipient = DeviceMcpService.recipient(server) else { return }
        Task { @MainActor in
            _ = await AISharingConsentPrompt.request([recipient], serverId: DeviceHostIdentity.serverId, from: self, consent: service.consent)
            refresh()
        }
    }

    private func signIn() {
        guard let server, !signingIn, let window = view.window else { return }
        signingIn = true
        setNeedsUpdateProperties()
        let browser = DeviceMcpAuthenticationSessionBrowser(anchor: window)
        self.browser = browser
        Task {
            defer {
                signingIn = false
                self.browser = nil
                setNeedsUpdateProperties()
            }
            do {
                if try await service.signIn(server, browser: browser) == .noSignInNeeded {
                    errorAlerts.show(
                        title: String(localized: "No Sign-In Needed"),
                        message: String(localized: "\(server.name) answers without signing in.")
                    )
                }
            } catch is CancellationError {
            } catch {
                errorAlerts.show(title: String(localized: "Sign-In Failed"), message: error.localizedDescription)
            }
            refresh()
        }
    }
}

/// Use a Token… or Replace Token…: one secure field; Save stores the token in this device's Keychain, where sessions
/// read it at their next request.
final class DeviceMcpTokenViewController: ListScreenController<DeviceMcpTokenViewController.Section, DeviceMcpTokenViewController.Item> {
    enum Section: Hashable, Sendable { case token }
    enum Item: Hashable, Sendable { case token }

    private let service: DeviceMcpService
    private let server: DeviceMcpServer
    private let onSaved: () -> Void
    private let saveItem = UIBarButtonItem()
    private var token = "" {
        didSet { setNeedsUpdateProperties() }
    }

    init(service: DeviceMcpService, server: DeviceMcpServer, replacing: Bool, onSaved: @escaping () -> Void) {
        self.service = service
        self.server = server
        self.onSaved = onSaved
        super.init(
            title: replacing ? String(localized: "Replace Token") : String(localized: "Use a Token"),
            listIdentifier: "settings.deviceMcp.token.list",
            footers: true
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            Router.finish(self)
        })
        saveItem.primaryAction = UIAction(title: String(localized: "Save")) { [weak self] _ in self?.save() }
        saveItem.style = .prominent
        saveItem.accessibilityIdentifier = "settings.deviceMcp.token.save"
        navigationItem.rightBarButtonItem = saveItem
    }

    override func updateProperties() {
        saveItem.isEnabled = !trimmed.isEmpty
        isModalInPresentation = !token.isEmpty
        super.updateProperties()
    }

    private var trimmed: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }

    override func sections() -> [ListSection<Section, Item>] {
        [ListSection(
            .token,
            footer: String(localized: "Sent to \(server.name) as Authorization: Bearer, only with requests for the server's URL, and kept in this device's Keychain."),
            items: [.token]
        )]
    }

    private lazy var field = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        let palette = ThemeRuntimeState.currentPalette()
        cell.configure(
            text: token,
            placeholder: String(localized: "Bearer token"),
            identifier: "settings.deviceMcp.token.field",
            label: String(localized: "Token"),
            isSecure: true,
            keyboard: .default,
            textColor: palette.ui.fg,
            labelColor: palette.ui.fg,
            onChange: { [weak self] text in self?.token = text }
        )
    }

    override func prepareRegistrations() {
        _ = field
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueConfiguredReusableCell(using: field, for: indexPath, item: item)
    }

    private func save() {
        view.endEditing(true)
        do {
            try service.setToken(trimmed, for: server)
        } catch {
            return errorAlerts.show(message: error.localizedDescription)
        }
        onSaved()
        Router.finish(self)
    }
}

/// Add Server: a name scripts use and the server's URL, and under Advanced a token for a server without sign-in or a
/// pre-registered OAuth client. Adding asks once whether this device may send tool calls to the server's origin.
final class DeviceMcpAddServerViewController: ListScreenController<DeviceMcpAddServerViewController.Section, DeviceMcpAddServerViewController.Item> {
    enum Section: Hashable, Sendable { case name, url, advanced }
    enum Item: Hashable, Sendable { case name, url, error, token, clientId, clientSecret }

    private let service: DeviceMcpService
    private let onAdded: () -> Void
    private let addItem = UIBarButtonItem()
    private var fields: [Item: String] = [:] {
        didSet { setNeedsUpdateProperties() }
    }
    private var errorMessage: String? {
        didSet { setNeedsUpdateProperties() }
    }
    private var advancedFolded = true {
        didSet { setNeedsUpdateProperties() }
    }

    init(service: DeviceMcpService, onAdded: @escaping () -> Void) {
        self.service = service
        self.onAdded = onAdded
        super.init(
            title: String(localized: "Add MCP Server"),
            listIdentifier: "settings.deviceMcp.add.list",
            headers: true, footers: true, dismissesKeyboardOnDrag: true
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            Router.finish(self)
        })
        addItem.primaryAction = UIAction(title: String(localized: "Add")) { [weak self] _ in self?.add() }
        addItem.style = .prominent
        addItem.accessibilityIdentifier = "settings.deviceMcp.add.save"
        navigationItem.rightBarButtonItem = addItem
    }

    override func updateProperties() {
        addItem.isEnabled = !value(.name).isEmpty && !value(.url).isEmpty
        isModalInPresentation = !fields.values.allSatisfy(\.isEmpty)
        super.updateProperties()
    }

    private func value(_ item: Item) -> String {
        (fields[item] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    override func sections() -> [ListSection<Section, Item>] {
        [
            ListSection(
                .name,
                footer: String(localized: "Scripts call its tools as mcp__<name>__<tool>."),
                items: [.name]
            ),
            ListSection(
                .url,
                footer: String(localized: "The server's Streamable HTTP endpoint: https, or http to this device or a Tailscale address. Over http to a Tailscale address, sign-in isn't possible: add a token under Advanced."),
                items: errorMessage == nil ? [.url] : [.url, .error]
            ),
            ListSection(
                .advanced,
                header: String(localized: "Advanced"),
                footer: advancedFolded ? nil : String(localized: "Most servers need none of these: sign in from the server's page instead. Paste a token for a server without sign-in; enter a client ID when the server's owner registered one for you. Each is kept in this device's Keychain."),
                items: advancedFolded ? [] : [.token, .clientId, .clientSecret],
                fold: ListFold(isFolded: advancedFolded, identifier: "settings.deviceMcp.add.advanced") { [weak self] in
                    self?.advancedFolded.toggle()
                }
            ),
        ]
    }

    override func inputs(of item: Item) -> AnyHashable {
        item == .error ? AnyHashable(errorMessage) : AnyHashable(0)
    }

    private lazy var field = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        let palette = ThemeRuntimeState.currentPalette()
        let (label, placeholder): (String, String) = switch item {
        case .name: (String(localized: "Name"), "docs")
        case .url: (String(localized: "URL"), "https://example.com/mcp")
        case .token: (String(localized: "Token"), String(localized: "Bearer token"))
        case .clientId: (String(localized: "Client ID"), String(localized: "Pre-registered client"))
        default: (String(localized: "Client Secret"), String(localized: "With the client ID"))
        }
        let secure = item == .token || item == .clientSecret
        let keyboard: UIKeyboardType = item == .url ? .URL : secure ? .default : .asciiCapable
        cell.configure(
            text: fields[item] ?? "",
            placeholder: placeholder,
            identifier: "settings.deviceMcp.add.\(item)",
            label: label,
            isSecure: secure,
            keyboard: keyboard,
            textColor: palette.ui.fg,
            labelColor: palette.ui.fg,
            onChange: { [weak self] text in self?.fields[item] = text }
        )
    }

    override func prepareRegistrations() {
        _ = field
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        item == .error
            ? super.dequeue(item, at: indexPath)
            : collectionView.dequeueConfiguredReusableCell(using: field, for: indexPath, item: item)
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        var content = content(.info)
        content.text = errorMessage
        content.textProperties.color = ThemeRuntimeState.currentPalette().ui.red
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
        cell.accessibilityIdentifier = "settings.deviceMcp.add.error"
    }

    private func add() {
        view.endEditing(true)
        let checked: (name: String, url: URL)
        switch DeviceMcpServerInput.validate(name: value(.name), url: value(.url), taken: service.store.servers) {
        case .success(let value): checked = value
        case .failure(let failure): return errorMessage = failure.message
        }
        errorMessage = nil
        let clientId = value(.clientId)
        let server = DeviceMcpServer(id: UUID(), name: checked.name, url: checked.url, enabled: true, clientId: clientId.isEmpty ? nil : clientId)
        guard let recipient = DeviceMcpService.recipient(server) else { return }
        let token = value(.token)
        let secret = value(.clientSecret)
        Task {
            guard await AISharingConsentPrompt.request([recipient], serverId: DeviceHostIdentity.serverId, from: self, consent: service.consent) else { return }
            do {
                try service.add(server, token: token.isEmpty ? nil : token, clientSecret: secret.isEmpty ? nil : secret)
            } catch {
                return errorMessage = error.localizedDescription
            }
            onAdded()
            Router.finish(self)
        }
    }
}
