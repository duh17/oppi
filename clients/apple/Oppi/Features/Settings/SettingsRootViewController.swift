import UIKit

/// App Settings root: paired servers, then one row per focused section page.
///
/// Every control lives on a section page (`Settings*Page`); this screen only
/// shows each page's current value so the index reads at a glance. Rows are
/// real buttons, so a tap, a VoiceOver activation, and `app.buttons[id]` all run
/// the row's own push. The index reads its summaries in `updateProperties()`,
/// which Observation re-runs when a store it read changes, and again whenever
/// this screen comes back from a page that wrote a preference
/// (`ListScreenController`).
@MainActor
final class SettingsRootViewController: ListScreenController<SettingsRootViewController.Section, SettingsRootViewController.Item> {
    private let root: AppRootEnvironment
    /// The on-device Cohere models, whose readiness names the model that dictates.
    private let cohereModels: CohereModelStore
    /// Opened from the local home, with no server: only pages that work
    /// without one (`localPages`), and no Servers section.
    private let isLocal: Bool

    private var coordinator: ConnectionCoordinator { root.coordinator }
    private var navigation: SceneNavigation { root.navigation }
    private var serverStore: ServerStore { root.coordinator.serverStore }

    private var cacheSizeText = ""

    enum Section: Hashable, Sendable { case servers, pages }

    enum Item: Hashable, Sendable {
        case server(String)
        case addServer
        /// The Mac app's own server (`BundledServerAgent`), where the app carries one.
        case macServer
        case general, appearance, text, editor, chat, sessions, panes, voice, tailscale, wireGuard
        case sshTerminal, privacy, experiments, storage
    }

    /// The rows of the pages section, in the order Settings shows them.
    /// Tailscale and WireGuard are Oppi's own tunnels, which the Mac does not
    /// have. Panes is dropped per pass where panes do not split (`showsPanes`).
    private static let pages: [Item] = [
        .general, .appearance, .text, .editor, .chat, .sessions, .panes,
        .voice, .tailscale, .wireGuard, .sshTerminal, .privacy, .experiments, .storage,
    ].filter {
        ($0 != .tailscale || PlatformCapabilities.inAppTailnet)
            && ($0 != .wireGuard || PlatformCapabilities.inAppWireGuard)
    }

    /// The pages that work with no server: device settings the local home uses,
    /// and Experiments where this device can run This iPhone, the one experiment
    /// it lists there. Chat, Session Rows, Panes and Editor shape server-backed
    /// screens, and Text sizes code and messages the local home never shows;
    /// Terminal, Tailscale and WireGuard reach computers, which Connect a
    /// Computer sets up.
    static let localPages: [Item] = [.general, .appearance, .voice, .privacy, .experiments, .storage].filter {
        $0 != .experiments || PlatformCapabilities.deviceHostAvailable
    }

    /// The pages section's rows: every page, or the local ones; Panes only
    /// where the window splits.
    static func pageItems(isLocal: Bool, showsPanes: Bool) -> [Item] {
        (isLocal ? localPages : pages).filter { $0 != .panes || showsPanes }
    }

    init(root: AppRootEnvironment, cohereModels: CohereModelStore = .shared, isLocal: Bool = false) {
        self.root = root
        self.cohereModels = cohereModels
        self.isLocal = isLocal
        // App Settings is the root of its pages, so it keeps the large title
        // the shell used to give it. `applyTitleDisplayMode` drops it where the
        // system puts the bar on a vertical edge.
        super.init(title: String(localized: "Settings"), listIdentifier: "settings.list", scope: .device, headers: true, largeTitle: true)
        traitOverrides.appRootEnvironment = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        SystemVerticalBar.observeEdgeChanges(of: self) { $0.setNeedsUpdateProperties() }
    }

    override func viewWillAppear(_ animated: Bool) {
        // Clear Local Cache on the Storage page writes nothing this screen
        // observes, so the cache size is measured again on the way back.
        refreshCacheSize()
        applyTitleDisplayMode()
        super.viewWillAppear(animated)
    }

    /// Measures the local cache again and redraws only when it moved.
    private func refreshCacheSize() {
        Task { [weak self] in
            let size = await LocalCache.formattedSize()
            guard let self, cacheSizeText != size else { return }
            cacheSizeText = size
            setNeedsUpdateProperties()
        }
    }

    /// A large title shows nothing where the system puts the bar on a vertical
    /// edge, so the title stays inline there. `SystemVerticalBar` reads the trait
    /// the chat's rail items use, and a trait change re-runs this pass.
    private func applyTitleDisplayMode() {
        let large = !SystemVerticalBar.traitIsActive(traitCollection)
        // The bar's own flag, not the item's mode, is what makes a large title
        // draw; it has to be set on the first pass too, where the mode already
        // matches the one `init` set.
        if large { navigationController?.navigationBar.prefersLargeTitles = true }
        let mode: UINavigationItem.LargeTitleDisplayMode = large ? .always : .never
        guard navigationItem.largeTitleDisplayMode != mode else { return }
        navigationItem.largeTitleDisplayMode = mode
    }

    override func updateProperties() {
        applyTitleDisplayMode()
        super.updateProperties()
    }

    // MARK: - Snapshot

    private var showsMacServerRow: Bool {
        BundledServerAgent.current != nil || PlatformCapabilities.localUnixSocketPairing
    }

    override func sections() -> [ListSection<Section, Item>] {
        let pages = ListSection<Section, Item>(.pages, items: Self.pageItems(isLocal: isLocal, showsPanes: showsPanes))
        guard !isLocal else {
            guard showsMacServerRow else { return [pages] }
            return [
                ListSection(.servers, header: String(localized: "Servers"), items: [.macServer]),
                pages,
            ]
        }
        return [
            ListSection(
                .servers,
                header: String(localized: "Servers"),
                items: serverStore.pairedRemoteServers.map { .server($0.id) } + [.addServer]
                    + (showsMacServerRow ? [.macServer] : [])
            ),
            pages,
        ]
    }

    /// Whether the window's server takes dictation; never without a server.
    private var serverDictation: Bool? {
        isLocal ? false : SettingsVoiceViewController.serverTakesDictation(root.windowConnection)
    }

    /// Panes holds where new panes open, which only matters where the window
    /// splits. A compact window (iPhone, a narrow iPad window) opens everything
    /// in place, so the row is not listed there. Reading the traits in
    /// `sections()` redraws the index as the window turns wide or compact.
    private var showsPanes: Bool { AdaptiveWidth.isWide(traitCollection) }

    /// The values a row is drawn from.
    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .server(let id):
            guard let server = serverStore.servers.first(where: { $0.id == id }) else {
                return AnyHashable(["missing", id])
            }
            let state = serverBadge(server)
            let tint = state.uiColor(ComposerThemeColors(palette: ThemeRuntimeState.currentPalette()))
            return AnyHashable([
                AnyHashable(server.name),
                AnyHashable(server.resolvedBadgeIcon),
                AnyHashable(state.title),
                AnyHashable(tint),
                AnyHashable(lockWord(ScopedLockService.shared.badge(.server(id)))),
            ])
        case .addServer, .general, .chat, .sessions, .panes, .sshTerminal:
            return AnyHashable(0)
        case .privacy:
            return AnyHashable(privacySummary)
        case .appearance:
            return AnyHashable(themeSummary)
        case .text:
            return AnyHashable(FontPreferences.codeFont.displayName)
        case .editor:
            return AnyHashable(CodeEditorPreferences.shared.keybindings.label)
        case .voice:
            return AnyHashable([
                AnyHashable(SettingsVoiceViewController.dictatingEngineName(
                    serverDictation: serverDictation, modelStore: cohereModels
                )),
                AnyHashable(serverDictation),
            ])
        case .tailscale:
            return AnyHashable(tailscaleSummary)
        case .wireGuard:
            return AnyHashable(wireGuardSummary)
        case .macServer:
            return AnyHashable(macServerSummary)
        case .experiments:
            return AnyHashable(experimentsSummary)
        case .storage:
            return AnyHashable(cacheSizeText)
        }
    }

    private lazy var row = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        cell.configure(
            title: title(of: item),
            image: .symbol(systemImage(of: item)),
            value: value(of: item),
            identifier: accessibilityIdentifier(of: item)
        ) { [weak self] in self?.open(item) }
    }

    /// Add Server does something rather than open a page, so it is an action
    /// row in the accent color the button always had.
    private lazy var addServerRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        cell.configure(
            title: title(of: item),
            systemImage: systemImage(of: item),
            identifier: accessibilityIdentifier(of: item)
        ) { [weak self] in self?.open(item) }
    }

    private lazy var serverRow = UICollectionView.CellRegistration<SettingsServerRowCell, Item> { [weak self] cell, _, item in
        guard let self, case .server(let id) = item,
              let paired = serverStore.servers.first(where: { $0.id == id }) else { return }
        cell.configure(
            name: paired.name,
            state: serverBadge(paired),
            icon: paired.resolvedBadgeIcon,
            lock: ScopedLockService.shared.badge(.server(paired.id)),
            identifier: "settings.server.\(paired.id)",
            pairAgain: serverBadge(paired) == .unpaired ? { [weak self] in
                guard let self else { return }
                PairAgainFlow.present(for: paired, root: root)
            } : nil
        ) { [weak self] in self?.openServerSettings(paired) }
    }

    override func prepareRegistrations() {
        _ = (row, serverRow, addServerRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .server:
            collectionView.dequeueConfiguredReusableCell(using: serverRow, for: indexPath, item: item)
        case .addServer:
            collectionView.dequeueConfiguredReusableCell(using: addServerRow, for: indexPath, item: item)
        default:
            collectionView.dequeueConfiguredReusableCell(using: row, for: indexPath, item: item)
        }
    }

    // MARK: - Rows

    private func serverBadge(_ server: PairedServer) -> ServerBadgeConnectionState {
        HostSwitcherBadgeState.make(for: server, coordinator: coordinator)
    }

    /// The lock state a server row draws, as the value it is compared by.
    private func lockWord(_ state: ScopedLockState) -> String {
        switch state {
        case .none: ""
        case .locked: String(localized: "Locked")
        case .unlocked: String(localized: "Unlocked")
        }
    }

    private func title(of item: Item) -> String {
        switch item {
        case .server: ""
        case .addServer: String(localized: "Add Server")
        case .macServer: String(localized: "Server on This Mac")
        case .general: String(localized: "General")
        case .appearance: String(localized: "Appearance")
        case .text: String(localized: "Text")
        case .editor: String(localized: "Editor")
        case .chat: String(localized: "Chat")
        case .sessions: String(localized: "Session Rows")
        case .panes: String(localized: "Panes")
        case .voice: String(localized: "Voice & Dictation")
        case .tailscale: String(localized: "Tailscale")
        case .wireGuard: String(localized: "WireGuard")
        case .sshTerminal: String(localized: "Terminal")
        case .privacy: String(localized: "Privacy & Security")
        case .experiments: String(localized: "Experiments")
        case .storage: String(localized: "Storage & About")
        }
    }

    private func systemImage(of item: Item) -> String {
        switch item {
        case .server: "desktopcomputer"
        case .addServer: "plus"
        case .macServer: "server.rack"
        case .general: "gearshape"
        case .appearance: "paintpalette"
        case .text: "textformat.size"
        case .editor: "chevron.left.forwardslash.chevron.right"
        case .chat: "bubble.left.and.text.bubble.right"
        case .sessions: "rectangle.stack"
        case .panes: "rectangle.split.2x1"
        case .voice: "mic"
        case .tailscale: "network"
        case .wireGuard: "network.badge.shield.half.filled"
        case .sshTerminal: "terminal"
        case .privacy: "hand.raised"
        case .experiments: "flask"
        case .storage: "internaldrive"
        }
    }

    private func value(of item: Item) -> String? {
        switch item {
        // General stays blank: it holds three unrelated switches, so no one
        // value of them says anything about the page. Session Rows stays blank
        // for the same reason.
        case .privacy: privacySummary
        case .appearance: themeSummary
        case .text: FontPreferences.codeFont.displayName
        case .editor: CodeEditorPreferences.shared.keybindings.label
        case .voice:
            SettingsVoiceViewController.dictatingEngineName(serverDictation: serverDictation, modelStore: cohereModels)
        case .tailscale: tailscaleSummary
        case .wireGuard: wireGuardSummary
        case .macServer: macServerSummary
        case .experiments: experimentsSummary
        case .storage: cacheSizeText
        default: nil
        }
    }

    private func accessibilityIdentifier(of item: Item) -> String {
        switch item {
        case .server: "settings.server"
        case .addServer: "settings.addServer"
        case .macServer: "settings.row.macServer"
        case .general: "settings.row.general"
        case .appearance: "settings.row.appearance"
        case .text: "settings.row.text"
        case .editor: "settings.row.editor"
        case .chat: "settings.row.chat"
        case .sessions: "settings.row.sessions"
        case .panes: "settings.row.panes"
        case .voice: "settings.row.voice"
        case .tailscale: "settings.tailscale"
        case .wireGuard: "settings.wireGuard"
        case .sshTerminal: "settings.sshTerminal"
        case .privacy: "settings.row.privacy"
        case .experiments: "settings.row.experiments"
        case .storage: "settings.row.storage"
        }
    }

    // MARK: - Summaries

    private var themeSummary: String {
        switch root.themeStore.mode {
        case .manual: root.themeStore.manualThemeID.displayName
        case .system: ThemeMode.system.displayName
        }
    }

    /// Whether App Lock is on; the timeout is one tap away on the page.
    private var privacySummary: String {
        AppLockService.shared.isEnabled ? String(localized: "App Lock On") : String(localized: "App Lock Off")
    }

    private var tailscaleSummary: String {
        TailnetSettingsViewController.statusLabel(TailnetNodeController.shared.state)
    }

    /// How many configurations there are; blank while there are none or the
    /// list has not been read.
    private var wireGuardSummary: String {
        let store = coordinator.wireGuardProfiles
        guard store.loadState == .loaded, !store.profiles.isEmpty else { return "" }
        return String(store.profiles.count)
    }

    private var macServerSummary: String {
        if let agent = BundledServerAgent.current {
            return MacServerSettingsViewController.statusLabel(agent.state)
        }
        guard PlatformCapabilities.localUnixSocketPairing else { return "" }
        return MacServerSettingsViewController.localStatusLabel(
            LocalServerPairingService.shared.status(in: coordinator)
        )
    }

    private var experimentsSummary: String {
        let count = SettingsExperimentsViewController.enabledCount(root.coordinator, isLocal: isLocal)
        return "\(count) on"
    }

    // MARK: - Actions

    /// A row's own push.
    private func open(_ item: Item) {
        switch item {
        case .addServer:
            presentAddServer()
        case .macServer:
            if showsMacServerRow {
                let localConnection: MacServerSettingsViewController.LocalConnection? =
                    PlatformCapabilities.localUnixSocketPairing
                    ? MacServerSettingsViewController.LocalConnection(
                        status: { [coordinator] in
                            LocalServerPairingService.shared.status(in: coordinator)
                        },
                        connect: { [coordinator, navigation] in
                            _ = try await LocalServerPairingService.shared.connectManually(
                                coordinator: coordinator,
                                navigation: navigation
                            )
                        }
                    )
                    : nil
                Router.push(
                    MacServerSettingsViewController(
                        agent: BundledServerAgent.current,
                        localConnection: localConnection
                    ),
                    from: self
                )
            }
        case .general:
            Router.push(SettingsGeneralViewController(root: root), from: self)
        case .appearance:
            Router.push(SettingsAppearanceViewController(root: root), from: self)
        case .text:
            Router.push(SettingsTextViewController(), from: self)
        case .editor:
            Router.push(SettingsEditorViewController(settings: root.settings), from: self)
        case .chat:
            Router.push(SettingsChatViewController(root: root), from: self)
        case .sessions:
            Router.push(SessionRowDisplayEditorViewController(root: root), from: self)
        case .panes:
            Router.push(SettingsPanesViewController(settings: root.settings), from: self)
        case .voice:
            Router.push(SettingsVoiceViewController(root: root, modelStore: cohereModels), from: self)
        case .tailscale:
            Router.push(TailnetSettingsViewController(coordinator: coordinator), from: self)
        case .wireGuard:
            Router.push(WireGuardSettingsViewController(coordinator: coordinator), from: self)
        case .sshTerminal:
            // Settings › Terminal is the terminal's setup (its hosts' forms, Rex on
            // Your Tailnet, and the Bottom Bar); the Terminal page itself is a
            // route of its own, reached from the sidebar.
            Router.push(SSHTerminalSettingsViewController(), from: self)
        case .privacy:
            Router.push(SettingsPrivacyViewController(root: root), from: self)
        case .experiments:
            Router.push(SettingsExperimentsViewController(root: root, isLocal: isLocal), from: self)
        case .storage:
            Router.push(SettingsStorageViewController(root: root), from: self)
        case .server:
            break
        }
    }

    /// Server Settings follows the window's server, so opening another paired
    /// server's settings first makes it the window's, as the host switcher
    /// does. A locked server asks first; cancel stays in Settings.
    private func openServerSettings(_ server: PairedServer) {
        guard server.id != serverStore.builtInServer?.id else { return }
        let coordinator = coordinator
        let navigation = navigation
        let perform: @MainActor () -> Void = {
            if navigation.activeServerId(in: coordinator) != server.id {
                guard navigation.chooseServer(server.id, coordinator: coordinator) else { return }
                Task { await coordinator.prepareSelectedServerShell(for: server) }
            }
            navigation.open(.page(.serverDetails(ServerDetailsNavTarget(serverId: server.id))))
        }
        if ScopedLockService.shared.gate(.server(server.id), onUnlock: perform) {
            perform()
        }
    }

    private func presentAddServer() {
        Router.present(
            OnboardingViewController(root: root, mode: .addServer),
            presentation: .sheet,
            from: self,
            theme: root.themeStore
        )
    }

    override func isSelectable(_ item: Item) -> Bool { true }

    /// Rows push themselves; selecting one runs the same owner action as its
    /// button, so the two can never diverge.
    override func select(_ item: Item) {
        if case .server(let id) = item, let server = serverStore.servers.first(where: { $0.id == id }) {
            openServerSettings(server)
        } else {
            open(item)
        }
    }

    /// A refused pairing's way out, on the row itself so a long press or a
    /// secondary click reaches it (the row's trailing button is the visible one).
    override func rowActions(for item: Item) -> [ListRowAction] {
        guard case .server(let id) = item,
              let server = serverStore.server(for: id),
              serverBadge(server) == .unpaired else { return [] }
        return [ListRowAction(title: String(localized: "Pair Again"), systemImage: "key.slash") { [weak self] completion in
            guard let self else { return completion(false) }
            PairAgainFlow.present(for: server, root: root)
            completion(true)
        }]
    }
}

/// A paired server row: its badge in the connection state's tint, the server's
/// name, its lock badge, and the state word under it, like the SwiftUI row the
/// host switcher drew.
final class SettingsServerRowCell: UICollectionViewListCell {
    private let button = SettingsRowButton(type: .system)
    private let badge = SettingsServerBadgeView()
    private let nameLabel = UILabel()
    private let lockView = UIImageView()
    private let stateLabel = UILabel()
    private var tapAction: UIAction?

    override init(frame: CGRect) {
        super.init(frame: frame)
        for view in [badge, nameLabel, lockView, stateLabel, button] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        // The system highlight is the cell's own: it fills the whole row and
        // keeps the card's corners, which a content-view fill cannot.
        button.onHighlight = { [weak self] in self?.isHighlighted = $0 }
        // A server row pushes Server Settings, so it carries the same
        // disclosure chevron as every other row that pushes.
        accessories = [.disclosureIndicator()]
        nameLabel.font = .preferredFont(forTextStyle: .body)
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.numberOfLines = 0
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        lockView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption2, scale: .small)
        lockView.contentMode = .scaleAspectFit
        lockView.setContentHuggingPriority(.required, for: .horizontal)
        stateLabel.font = .preferredFont(forTextStyle: .footnote)
        stateLabel.adjustsFontForContentSizeCategory = true
        stateLabel.numberOfLines = 0
        button.accessibilityTraits = .button
        accessibilityElements = [button]
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            badge.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 24),
            badge.heightAnchor.constraint(equalToConstant: 24),
            nameLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 12),
            nameLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            lockView.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 5),
            lockView.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            lockView.trailingAnchor.constraint(lessThanOrEqualTo: contentView.layoutMarginsGuide.trailingAnchor),
            stateLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            stateLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
            stateLabel.trailingAnchor.constraint(lessThanOrEqualTo: contentView.layoutMarginsGuide.trailingAnchor),
            stateLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            button.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            button.topAnchor.constraint(equalTo: contentView.topAnchor),
            button.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            // The separator starts where the server's name does, past its badge.
            separatorLayoutGuide.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// A trailing Pair Again for a server whose pairing the server refused, in
    /// place of the disclosure: the row's state word says what is wrong, and this
    /// is the way out of it without opening Server Settings.
    private var pairAgainButton: UIButton?
    private var pairAgainAction: UIAction?

    private func showPairAgain(_ action: (() -> Void)?, serverName: String = "", identifier: String? = nil) {
        guard let action else {
            if let pairAgainButton, let pairAgainAction {
                pairAgainButton.removeAction(pairAgainAction, for: .primaryActionTriggered)
            }
            pairAgainButton = nil
            pairAgainAction = nil
            accessories = [.disclosureIndicator()]
            return
        }
        let button = pairAgainButton ?? UIButton(configuration: .bordered())
        if let pairAgainAction { button.removeAction(pairAgainAction, for: .primaryActionTriggered) }
        var configuration = UIButton.Configuration.bordered()
        configuration.title = String(localized: "Pair Again")
        configuration.buttonSize = .small
        button.configuration = configuration
        button.accessibilityIdentifier = identifier.map { "\($0).pairAgain" }
        // Two unpaired servers give two of these buttons: VoiceOver names the server.
        button.accessibilityLabel = String(localized: "Pair Again with \(serverName)")
        let uiAction = UIAction { _ in action() }
        button.addAction(uiAction, for: .primaryActionTriggered)
        pairAgainButton = button
        pairAgainAction = uiAction
        accessories = [.customView(configuration: .init(customView: button, placement: .trailing()))]
    }

    func configure(
        name: String,
        state: ServerBadgeConnectionState,
        icon: ServerBadgeIcon,
        lock: ScopedLockState,
        identifier: String,
        pairAgain: (() -> Void)? = nil,
        action: @escaping () -> Void
    ) {
        let palette = ThemeRuntimeState.currentPalette()
        // The state's own color, in UIKit (`ServerBadgeConnectionState.uiColor`).
        badge.apply(icon: icon, tint: state.uiColor(ComposerThemeColors(palette: palette)))
        nameLabel.text = name
        nameLabel.textColor = palette.ui.fg
        stateLabel.text = state.title
        stateLabel.textColor = palette.ui.comment
        switch lock {
        case .none:
            lockView.image = nil
            button.accessibilityValue = state.title
        case .locked:
            lockView.image = UIImage(systemName: "lock.fill")
            lockView.tintColor = palette.ui.comment
            button.accessibilityValue = "\(state.title), \(String(localized: "Locked"))"
        case .unlocked:
            lockView.image = UIImage(systemName: "lock.open.fill")
            lockView.tintColor = palette.ui.comment
            button.accessibilityValue = "\(state.title), \(String(localized: "Unlocked"))"
        }
        lockView.isAccessibilityElement = false
        button.accessibilityIdentifier = identifier
        button.accessibilityLabel = name
        showPairAgain(pairAgain, serverName: name, identifier: identifier)
        if let tapAction { button.removeAction(tapAction, for: .touchUpInside) }
        let tap = UIAction { _ in action() }
        tapAction = tap
        button.addAction(tap, for: .touchUpInside)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        showPairAgain(nil)
        if let tapAction {
            button.removeAction(tapAction, for: .touchUpInside)
            self.tapAction = nil
        }
        button.accessibilityIdentifier = nil
        button.accessibilityLabel = nil
        button.accessibilityValue = nil
        nameLabel.text = nil
        stateLabel.text = nil
        lockView.image = nil
        isHighlighted = false
    }
}

/// A server's mark on a tinted circle.
final class SettingsServerBadgeView: UIView {
    private let symbol = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        symbol.translatesAutoresizingMaskIntoConstraints = false
        symbol.contentMode = .scaleAspectFit
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        addSubview(symbol)
        NSLayoutConstraint.activate([
            symbol.centerXAnchor.constraint(equalTo: centerXAnchor),
            symbol.centerYAnchor.constraint(equalTo: centerYAnchor),
            symbol.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.55),
            symbol.heightAnchor.constraint(equalTo: heightAnchor, multiplier: 0.55),
        ])
        layer.masksToBounds = true
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(icon: ServerBadgeIcon, tint: UIColor) {
        let name = UIImage(systemName: icon.symbolName) != nil ? icon.symbolName : "desktopcomputer"
        symbol.image = UIImage(systemName: name)
        symbol.tintColor = tint
        backgroundColor = tint.withAlphaComponent(0.16)
        layer.borderColor = tint.withAlphaComponent(0.5).cgColor
        layer.borderWidth = 1
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(bounds.width, bounds.height) / 2
    }
}
