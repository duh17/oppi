import UIKit

/// Settings > Voice & Dictation: how voice replies play, which engine
/// dictates, the dictation animation (with a live preview of the composer's
/// mic), and on-device Cohere model downloads (iOS/iPadOS only), all saved on
/// this device. Below them, for the window's server: the plugin pages the
/// server lists on this topic (its Dictation Dictionary), and, while that
/// server dictates through a speech provider, whether this device sends the
/// dictionary's selected phrases there.
@MainActor
final class SettingsVoiceViewController: ListScreenController<SettingsVoiceViewController.Section, SettingsVoiceViewController.Item> {
    enum Section: Hashable, Sendable { case replies, dictation, models, server, sendHints }
    enum Item: Hashable, Sendable {
        case replies, engine, animation, micPreview, finalPassChanges, cohereNano, sendHints
        /// A server plugin's page on this topic (`ServerConnection.settingsEntries(topic:)`), by entry id.
        case plugin(String)
    }

    private let root: AppRootEnvironment
    private let modelStore: CohereModelStore
    private let showsCohere: Bool

    /// The speech provider the window's server dictates through, once read; nil while it
    /// has none (server dictation off) or before the read.
    private var provider: String? { didSet { setNeedsUpdateProperties() } }

    init(
        root: AppRootEnvironment,
        modelStore: CohereModelStore = .shared,
        showsCohere: Bool = PlatformCapabilities.cohereDictation
    ) {
        self.root = root
        self.modelStore = modelStore
        self.showsCohere = showsCohere
        super.init(
            title: String(localized: "Voice & Dictation"),
            listIdentifier: "settings.voice.list",
            scope: .device,
            settings: root.settings,
            headers: true,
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

    private var deviceName: String {
        UIDevice.current.model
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

    /// The engines this page offers: Server is left out on a server known to lack it;
    /// Cohere is hidden on Mac Catalyst.
    private var engineModes: [AppPreferences.Voice.EngineMode] {
        AppPreferences.Voice.supportedModes.filter { mode in
            if mode == .remote, serverTakesDictation == false { return false }
            if mode == .cohere, !showsCohere { return false }
            return true
        }
    }

    /// The engine a take uses here: the stored choice, except `.remote` on a server known to
    /// lack dictation (which dictates on-device instead), or `.cohere` on a platform where
    /// Cohere is hidden (Mac Catalyst). A stored `.cohere` choice is preserved even when the
    /// server lacks dictation.
    static func effectiveEngineMode(
        serverDictation: Bool?,
        cohereAvailable: Bool = PlatformCapabilities.cohereDictation
    ) -> AppPreferences.Voice.EngineMode {
        let stored = AppPreferences.Voice.engineMode
        if stored == .remote, serverDictation == false {
            return .onDevice
        }
        if stored == .cohere, !cohereAvailable {
            return .onDevice
        }
        return stored
    }

    private var engineMode: AppPreferences.Voice.EngineMode {
        let effective = Self.effectiveEngineMode(
            serverDictation: serverTakesDictation,
            cohereAvailable: showsCohere
        )
        if effective == .cohere, modelStore.deviceSupport == .unsupported {
            return .onDevice
        }
        return effective
    }

    /// The dictation section's one footer: the engine a take uses, why Server is absent when
    /// the server has no dictation set up, whether Cohere needs its model, and the preview's sentence.
    private var dictationFooter: String {
        Self.dictationFooter(
            engine: engineMode,
            serverDictation: serverTakesDictation != false,
            cohereReady: modelStore.isNanoReady,
            deviceName: deviceName
        )
    }

    private var modelsFooter: String {
        Self.modelsFooter(
            isSupported: modelStore.deviceSupport != .unsupported,
            deviceName: deviceName
        )
    }

    private var modelsFooterLink: ListFooterLink? {
        guard modelStore.deviceSupport != .unsupported else { return nil }
        let url = modelStore.spec.modelCardURL
        return ListFooterLink(
            text: String(localized: "Cohere Labs on Hugging Face"),
            url: url
        ) { [weak self] in
            self?.root.opener.follow(.webLink(url))
        }
    }

    // MARK: - Load

    override var loadPolicy: LoadPolicy { .eachAppearance }
    override var offersPullToRefresh: Bool { false }
    override func loadSubject() -> AnyHashable? { AnyHashable(root.windowServerId) }
    override func loadConnection() -> ServerConnection? { root.windowConnection }
    override func subjectDidChange() { provider = nil }

    /// While this page shows its mic preview, a dictation mic that opens outside a take is
    /// reported as the preview's. Will-appear and will-disappear pair up even when a swipe back
    /// is cancelled.
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        DictationMicWatch.shared.begin(.settingsPreview)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        DictationMicWatch.shared.end(.settingsPreview)
    }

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
        if showsCohere {
            sections.append(ListSection(
                .models,
                header: String(localized: "On-Device Models"),
                footer: modelsFooter,
                footerLink: modelsFooterLink,
                items: [.cohereNano]
            ))
        }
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
        serverDictation: Bool = true,
        cohereReady: Bool = false,
        deviceName: String = UIDevice.current.model
    ) -> String {
        let engineText: String = switch engine {
        case .remote:
            if !serverDictation {
                String(localized: "This server has no dictation set up, so dictation uses Apple's local dictation.")
            } else {
                String(localized: "Server dictation sends audio to the speech-to-text service configured on your paired server.")
            }
        case .onDevice:
            if !serverDictation && AppPreferences.Voice.engineMode == .remote {
                String(localized: "This server has no dictation set up, so dictation uses Apple's local dictation.")
            } else {
                String(localized: "On-device dictation uses Apple's local dictation.")
            }
        case .cohere:
            if cohereReady {
                String(localized: "Cohere runs on this \(deviceName).")
            } else {
                String(localized: "Cohere needs its model. Until the download finishes, dictation uses Apple's on-device engine.")
            }
        }
        return engineText
            + " " + String(localized: "Show Final-Pass Changes marks words the final pass changed, with Undo.")
            + " " + String(localized: "The preview shows the animation only; it does not use the microphone.")
    }

    static func modelsFooter(isSupported: Bool, deviceName: String = UIDevice.current.model) -> String {
        if !isSupported {
            return String(localized: "On-device Cohere needs a newer \(deviceName) with more memory. Dictation uses Apple's on-device engine.")
        }
        return String(localized: "Runs on this \(deviceName); audio never leaves it. Downloaded from Cohere Labs on Hugging Face (Apache 2.0).")
    }

    /// What Send Selected Phrases means. Never names a local ASR implementation.
    static func sendHintsFooter(serverName: String, provider: String) -> String {
        let service = provider == "xai" ? "xAI speech-to-text service" : "speech-to-text service"
        return "When enabled, selected Dictation Dictionary phrases leave this device for paired server \(serverName) and its configured \(service). Default off. On-device dictation can use phrases without sending them. Selected does not mean applied; the speech provider may ignore hints."
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .replies: AnyHashable(AppPreferences.Voice.replyMode)
        case .engine:
            AnyHashable([
                AnyHashable(engineMode),
                AnyHashable(engineModes),
                AnyHashable(modelStore.state),
                AnyHashable(modelStore.deviceSupport),
            ])
        case .animation: AnyHashable(AppPreferences.Appearance.dictationIndicatorStyle)
        case .micPreview: AnyHashable(AppPreferences.Appearance.dictationIndicatorStyle)
        case .finalPassChanges: settingInputs(SettingsCatalog.showFinalPassChanges)
        case .cohereNano: AnyHashable(modelStore.state)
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
                        self.engineMenuOption(for: mode)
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

    private func engineMenuOption(for mode: AppPreferences.Voice.EngineMode) -> SettingsMenuOption {
        let subtitle: String?
        let isEnabled: Bool
        switch mode {
        case .remote:
            subtitle = String(localized: "Your paired server's speech service")
            isEnabled = true
        case .onDevice:
            subtitle = nil
            isEnabled = true
        case .cohere:
            if modelStore.deviceSupport == .unsupported {
                subtitle = String(localized: "Needs a newer \(deviceName) with more memory")
                isEnabled = false
            } else if !modelStore.isNanoReady {
                subtitle = String(localized: "Download a model below first")
                isEnabled = true
            } else {
                subtitle = nil
                isEnabled = true
            }
        }
        return SettingsMenuOption(
            title: mode.label,
            subtitle: subtitle,
            selected: mode == engineMode,
            isEnabled: isEnabled
        ) { [weak self] in
            // The checked item is the one in effect: tapping it again stores nothing,
            // so a stored Server choice survives a server that dictates on-device.
            guard let self, mode != engineMode else { return }
            AppPreferences.Voice.setEngineMode(mode)
            setNeedsUpdateProperties()
        }
    }

    private lazy var previewRow = UICollectionView.CellRegistration<SettingsWorkPreviewCell, Item> { cell, _, _ in
        cell.configureMic(labelColor: SettingsStyle.current.value)
    }

    private lazy var cohereModelRow = UICollectionView.CellRegistration<SettingsCohereModelRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        configureCohereNanoRow(cell)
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
        _ = (menuRow, previewRow, cohereModelRow, pluginRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .replies, .engine, .animation: collectionView.dequeueConfiguredReusableCell(using: menuRow, for: indexPath, item: item)
        case .micPreview: collectionView.dequeueConfiguredReusableCell(using: previewRow, for: indexPath, item: item)
        case .cohereNano: collectionView.dequeueConfiguredReusableCell(using: cohereModelRow, for: indexPath, item: item)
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

    // MARK: - Cohere Nano Model Row

    private func configureCohereNanoRow(_ cell: SettingsCohereModelRowCell) {
        let spec = modelStore.spec
        let identifier = "settings.voice.models.nano"
        let actionIdentifier = "settings.voice.models.nano.action"

        switch modelStore.state {
        case .notDownloaded:
            let downloadSize = CohereModelStore.formattedSize(spec.totalDownloadBytes)
            let onDiskSize = CohereModelStore.formattedSize(spec.expectedConvertedBytes)
            cell.configure(
                title: spec.displayName,
                subtitle: String(localized: "\(downloadSize) download · \(onDiskSize) on this \(deviceName)"),
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .pill(title: String(localized: "Download")) { [weak self, weak cell] in
                    self?.requestDownload(anchor: cell?.actionAnchorView ?? cell)
                }
            )

        case .downloading(let progress, let downloadedBytes, let totalBytes):
            let downloaded = CohereModelStore.formattedSize(downloadedBytes)
            let total = CohereModelStore.formattedSize(totalBytes)
            cell.configure(
                title: spec.displayName,
                subtitle: String(localized: "Downloading · \(downloaded) of \(total)"),
                progress: progress,
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .cancel(accessibilityLabel: String(localized: "Cancel download")) { [weak self] in
                    self?.modelStore.cancel()
                }
            )

        case .downloaded:
            cell.configure(
                title: spec.displayName,
                subtitle: String(localized: "Preparing for this \(deviceName)"),
                progress: 0,
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .cancel(accessibilityLabel: String(localized: "Cancel preparation")) { [weak self] in
                    self?.modelStore.cancel()
                }
            )

        case .converting(let progress):
            let percent = Int((progress * 100).rounded())
            cell.configure(
                title: spec.displayName,
                subtitle: String(localized: "Preparing for this \(deviceName) · \(percent)%"),
                progress: progress,
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .cancel(accessibilityLabel: String(localized: "Cancel preparation")) { [weak self] in
                    self?.modelStore.cancel()
                }
            )

        case .ready(let bytes):
            let sizeText = CohereModelStore.formattedSize(bytes)
            let deleteAction = UIAction(
                title: String(localized: "Delete Model"),
                image: UIImage(systemName: "trash"),
                attributes: .destructive
            ) { [weak self, weak cell] _ in
                self?.confirmDelete(bytes: bytes, anchor: cell?.actionAnchorView ?? cell)
            }
            let menu = UIMenu(children: [deleteAction])
            cell.configure(
                title: spec.displayName,
                subtitle: String(localized: "Ready · \(sizeText) on this \(deviceName)"),
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .menu(
                    accessibilityLabel: String(localized: "Model actions"),
                    menu: menu
                )
            )

        case .failed(let reason, let resumable, _):
            let buttonTitle = resumable ? String(localized: "Resume") : String(localized: "Retry")
            cell.configure(
                title: spec.displayName,
                subtitle: reason,
                subtitleIsWarning: true,
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .pill(title: buttonTitle) { [weak self, weak cell] in
                    self?.requestDownload(anchor: cell?.actionAnchorView ?? cell)
                }
            )

        case .unsupported:
            cell.configure(
                title: spec.displayName,
                subtitle: String(localized: "Not available on this \(deviceName)"),
                isDimmed: true,
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .none
            )
        }
    }

    private func requestDownload(anchor: UIView?) {
        Task { @MainActor [weak self, weak anchor] in
            guard let self else { return }
            let isExpensive = await modelStore.isOnExpensiveNetwork()
            guard !Task.isCancelled else { return }
            if isExpensive {
                let sizeText = CohereModelStore.formattedSize(modelStore.spec.totalDownloadBytes)
                Confirmation(
                    title: String(localized: "Download Over Cellular?"),
                    message: String(localized: "\(modelStore.spec.displayName) is \(sizeText). Download using cellular data?"),
                    actionTitle: String(localized: "Download"),
                    style: .alert,
                    isDestructive: false,
                    prefersAction: true
                ).present(from: self, anchor: anchor) { [weak self] in
                    self?.modelStore.startDownload()
                }
            } else {
                modelStore.startDownload()
            }
        }
    }

    private func confirmDelete(bytes: Int64, anchor: UIView?) {
        let sizeText = CohereModelStore.formattedSize(bytes)
        Confirmation(
            title: String(localized: "Delete \(modelStore.spec.displayName)? It frees \(sizeText). You can download it again."),
            actionTitle: String(localized: "Delete Model"),
            style: .actionSheet,
            isDestructive: true
        ).present(from: self, anchor: anchor) { [weak self] in
            self?.modelStore.deleteModel()
        }
    }
}
