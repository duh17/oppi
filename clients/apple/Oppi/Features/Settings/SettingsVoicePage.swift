import UIKit

/// Settings > Voice & Dictation: how voice replies play, which engine
/// dictates, and the dictation animation (with a live preview of the composer's
/// mic), all saved on this device. Below them, for the window's server: the
/// plugin pages the server lists on this topic (its Dictation Dictionary), and,
/// while that server dictates through a speech provider, whether this device
/// sends the dictionary's selected phrases there.
@MainActor
final class SettingsVoiceViewController: ListScreenController<SettingsVoiceViewController.Section, SettingsVoiceViewController.Item> {
    enum Section: Hashable, Sendable { case replies, dictation, server, sendHints }
    enum Item: Hashable, Sendable {
        case replies, engine, animation, micPreview, finalPassChanges, sendHints
        /// A server plugin's page on this topic (`ServerConnection.settingsEntries(topic:)`), by entry id.
        case plugin(String)
    }

    private let root: AppRootEnvironment
    /// The speech provider the window's server dictates through, once read; nil while it
    /// has none (server dictation off) or before the read.
    private var provider: String? { didSet { setNeedsUpdateProperties() } }

    init(root: AppRootEnvironment) {
        self.root = root
        super.init(
            title: String(localized: "Voice & Dictation"),
            listIdentifier: "settings.voice.list",
            scope: .device,
            settings: root.settings,
            footers: true
        )
    }

    /// The window's server, whose pages and provider the last section shows.
    private var server: PairedServer? {
        root.windowServerId.flatMap { root.coordinator.serverStore.server(for: $0) }
    }

    private var entries: [PluginScreenSidebarEntry] {
        root.windowConnection?.settingsEntries(topic: "voice") ?? []
    }

    /// Whether the window's server can take a recording: `capabilities.dictationStream`, the
    /// same signal a take routes on. Nil until that server's capabilities are loaded, and with
    /// no server at all, so an unknown server keeps every engine and the footer that describes
    /// the stored one; false only when the server says it has no dictation backend.
    static func serverTakesDictation(_ connection: ServerConnection?) -> Bool? {
        guard let connection, connection.serverCapabilities != nil else { return nil }
        return connection.dictationStreamAvailable
    }

    private var serverTakesDictation: Bool? {
        Self.serverTakesDictation(root.windowConnection)
    }

    /// The engines this page offers: Server is left out on a server known to lack it.
    private var engineModes: [AppPreferences.Voice.EngineMode] {
        serverTakesDictation == false ? [.onDevice] : AppPreferences.Voice.supportedModes
    }

    /// The engine a take uses here: the stored choice, except Server on a server known to lack
    /// dictation, which dictates on-device instead. The stored choice is kept, so it applies
    /// again on a server that offers Server. An unknown server uses the stored choice as before.
    static func effectiveEngineMode(serverDictation: Bool?) -> AppPreferences.Voice.EngineMode {
        serverDictation == false ? .onDevice : AppPreferences.Voice.engineMode
    }

    private var engineMode: AppPreferences.Voice.EngineMode {
        Self.effectiveEngineMode(serverDictation: serverTakesDictation)
    }

    /// The dictation section's one footer: the engine a take uses, why Server is absent when
    /// the server has no dictation set up, and the preview's own sentence.
    private var dictationFooter: String {
        Self.dictationFooter(engine: engineMode, serverDictation: serverTakesDictation != false)
    }

    // MARK: - Load

    override var loadPolicy: LoadPolicy { .eachAppearance }
    override var offersPullToRefresh: Bool { false }
    override func loadSubject() -> AnyHashable? { AnyHashable(root.windowServerId) }
    override func loadConnection() -> ServerConnection? { root.windowConnection }
    override func subjectDidChange() { provider = nil }

    /// Reads the provider from the server's dictionary, as a take does. A failed read shows no
    /// switch: the take then sends no phrases either.
    override func load() async throws {
        guard let api = root.windowConnection?.apiClient else { return }
        let read = try? await api.dictationDictionary(workspaceId: nil).provider
        guard !Task.isCancelled else { return }
        provider = read
    }

    override func sections() -> [ListSection<Section, Item>] {
        let replyMode = AppPreferences.Voice.replyMode
        var sections = [
            ListSection<Section, Item>(
                .replies,
                footer: String(localized: "\(replyMode.detail) Session-specific changes still happen in chat."),
                items: [.replies]
            ),
            // One footer for the engine, final-pass diff visibility, the animation, and its preview.
            ListSection(
                .dictation,
                footer: dictationFooter,
                items: [.engine, .finalPassChanges, .animation, .micPreview]
            ),
        ]
        guard let server else { return sections }
        if !entries.isEmpty {
            sections.append(ListSection(.server, scope: .server(server.name), items: entries.map { .plugin($0.id) }))
        }
        if let provider {
            sections.append(ListSection(
                .sendHints,
                footer: Self.sendHintsFooter(serverName: server.name, provider: provider),
                scope: .deviceOnServer(server.name),
                items: [.sendHints]
            ))
        }
        return sections
    }

    static func dictationFooter(
        engine: AppPreferences.Voice.EngineMode,
        serverDictation: Bool = true
    ) -> String {
        let engineText = if !serverDictation {
            String(localized: "This server has no dictation set up, so dictation uses Apple's local dictation.")
        } else {
            switch engine {
            case .remote:
                String(localized: "Server dictation sends audio to the speech-to-text service configured on your paired server.")
            case .onDevice:
                String(localized: "On-device dictation uses Apple's local dictation.")
            }
        }
        return engineText
            + " " + String(localized: "Show Final-Pass Changes marks words the final pass changed, with Undo.")
            + " " + String(localized: "The preview shows the animation only; it does not use the microphone.")
    }

    /// What Send Selected Phrases means. Never names a local ASR implementation.
    static func sendHintsFooter(serverName: String, provider: String) -> String {
        let service = provider == "xai" ? "xAI speech-to-text service" : "speech-to-text service"
        return "When enabled, selected Dictation Dictionary phrases leave this device for paired server \(serverName) and its configured \(service). Default off. On-device dictation can use phrases without sending them. Selected does not mean applied; the speech provider may ignore hints."
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .replies: AnyHashable(AppPreferences.Voice.replyMode)
        case .engine: AnyHashable([AnyHashable(AppPreferences.Voice.engineMode), AnyHashable(engineModes)])
        case .animation: AnyHashable(AppPreferences.Appearance.dictationIndicatorStyle)
        case .micPreview: AnyHashable(AppPreferences.Appearance.dictationIndicatorStyle)
        case .finalPassChanges: settingInputs(SettingsCatalog.showFinalPassChanges)
        case .plugin(let id): AnyHashable([AnyHashable(entries.first { $0.id == id }), AnyHashable(server?.id)])
        case .sendHints:
            AnyHashable(server.flatMap { server in
                provider.map { DictationDictionaryConsent.isEnabled(serverId: server.id, provider: $0) }
            })
        }
    }

    // MARK: - Cells

    private lazy var menuRow = UICollectionView.CellRegistration<SettingsMenuRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        switch item {
        case .replies:
            cell.configure(
                title: String(localized: "Voice Replies"),
                identifier: "settings.voice.replies",
                value: AppPreferences.Voice.replyMode.label,
                menu: { [weak self] in
                    AppPreferences.Voice.ReplyMode.allCases.map { mode in
                        SettingsMenuOption(
                            title: mode.label,
                            selected: mode == AppPreferences.Voice.replyMode
                        ) { [weak self] in
                            AppPreferences.Voice.setReplyMode(mode)
                            self?.setNeedsUpdateProperties()
                        }
                    }
                }
            )
        case .engine:
            cell.configure(
                title: String(localized: "Dictation Engine"),
                identifier: "settings.voice.engine",
                value: engineMode.label,
                menu: { [weak self] in
                    guard let self else { return [] }
                    return engineModes.map { mode in
                        SettingsMenuOption(
                            title: mode.label,
                            selected: mode == engineMode
                        ) { [weak self] in
                            // The checked item is the one in effect: tapping it again stores nothing,
                            // so a stored Server choice survives a server that dictates on-device.
                            guard let self, mode != engineMode else { return }
                            AppPreferences.Voice.setEngineMode(mode)
                            setNeedsUpdateProperties()
                        }
                    }
                }
            )
        default:
            cell.configure(
                title: String(localized: "Dictation Animation"),
                identifier: "settings.dictationIndicatorStyle",
                value: AppPreferences.Appearance.dictationIndicatorStyle.displayName,
                menu: { [weak self] in
                    DictationIndicatorStyle.allCases.map { style in
                        SettingsMenuOption(
                            title: style.displayName,
                            selected: style == AppPreferences.Appearance.dictationIndicatorStyle
                        ) { [weak self] in
                            AppPreferences.Appearance.setDictationIndicatorStyle(style)
                            self?.setNeedsUpdateProperties()
                        }
                    }
                }
            )
        }
    }

    private lazy var previewRow = UICollectionView.CellRegistration<SettingsWorkPreviewCell, Item> { cell, _, _ in
        cell.configureMic(labelColor: SettingsStyle.current.value)
    }

    private lazy var pluginRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, item in
        guard let self, case .plugin(let id) = item, let entry = entries.first(where: { $0.id == id }) else { return }
        cell.configure(
            title: entry.title,
            image: nil,
            value: nil,
            identifier: "settings.plugin.\(id)"
        ) { [weak self] in
            guard let self else { return }
            Router.push(PluginScreenViewController(entry: id, page: "list", title: entry.title, root: root), from: self)
        }
    }

    override func prepareRegistrations() {
        _ = (menuRow, previewRow, pluginRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .replies, .engine, .animation: collectionView.dequeueConfiguredReusableCell(using: menuRow, for: indexPath, item: item)
        case .micPreview: collectionView.dequeueConfiguredReusableCell(using: previewRow, for: indexPath, item: item)
        case .plugin: collectionView.dequeueConfiguredReusableCell(using: pluginRow, for: indexPath, item: item)
        case .finalPassChanges, .sendHints: super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        switch item {
        case .finalPassChanges:
            settingToggleRow(cell, SettingsCatalog.showFinalPassChanges)
        case .sendHints:
            guard let server, let provider else { return }
            toggleRow(
                cell,
                title: String(localized: "Send Selected Phrases to Server Dictation"),
                isOn: DictationDictionaryConsent.isEnabled(serverId: server.id, provider: provider),
                identifier: "settings.voice.sendHints"
            ) { [weak self] enabled in
                DictationDictionaryConsent.setEnabled(enabled, serverId: server.id, provider: provider)
                self?.setNeedsUpdateProperties()
            }
        default:
            break
        }
    }
}
