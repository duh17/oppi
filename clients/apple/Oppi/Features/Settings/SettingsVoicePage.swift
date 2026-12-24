import CohereKit
import UIKit

/// Settings > Voice & Dictation: how voice replies play, where dictation runs
/// (Engine: On-device, Server, or the dictation server the person set up), that
/// server's page, this device's own Words, which model dictates on this device
/// (Apple or the catalog's Cohere model, with its download), and the dictation
/// animation (with a live preview of the composer's mic), all saved on this
/// device. Below them, for the window's server: the plugin pages the server
/// lists on this topic (its Dictation Dictionary), and, while that server
/// dictates through a speech provider, whether this device sends the
/// dictionary's selected phrases there. With no paired server (the local home)
/// only the on-device choices, the dictation server and Words show.
@MainActor
final class SettingsVoiceViewController: ListScreenController<SettingsVoiceViewController.Section, SettingsVoiceViewController.Item> {
    typealias OnDeviceModel = AppPreferences.Voice.OnDeviceModel

    enum Section: Hashable, Sendable { case replies, engine, setUp, models, dictation, server, sendHints }
    enum Item: Hashable, Sendable {
        case replies, engine, customServer, words, model(OnDeviceModel), finalPassChanges, animation, micPreview, sendHints
        /// A server plugin's page on this topic (`ServerConnection.settingsEntries(topic:)`), by entry id.
        case plugin(String)
    }

    private let root: AppRootEnvironment
    private let modelStore: CohereModelStore
    private let dictationServer: DictationServerStore
    private let words: DictationWordsStore

    /// The speech provider the window's server dictates through, once read; nil while it
    /// has none (server dictation off) or before the read.
    private var provider: String? { didSet { setNeedsUpdateProperties() } }

    init(
        root: AppRootEnvironment,
        modelStore: CohereModelStore = .shared,
        dictationServer: DictationServerStore = .shared,
        words: DictationWordsStore = .shared
    ) {
        self.root = root
        self.dictationServer = dictationServer
        self.words = words
        self.modelStore = modelStore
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

    /// The device the copy names ("this iPhone").
    private var deviceName: String { UIDevice.current.model }

    /// Whether the window's server can take a recording: `capabilities.dictationStream`, the
    /// same signal a take routes on. Nil until that server's capabilities are loaded, and with
    /// no server at all, so an unknown server keeps every engine and the footer that describes
    /// the stored one; false only when the server says it has no dictation backend.
    static func serverTakesDictation(_ connection: ServerConnection?) -> Bool? {
        guard let connection, connection.serverCapabilities != nil else { return nil }
        return connection.dictationStreamAvailable
    }

    /// No paired remote server at all (the local home): only on-device dictation exists.
    private var hasServer: Bool { !root.coordinator.serverStore.servers.isEmpty }

    private var serverTakesDictation: Bool? {
        hasServer ? Self.serverTakesDictation(root.windowConnection) : false
    }

    private var selection: AppPreferences.Voice.DictationEngineSelection {
        AppPreferences.Voice.engineSelection
    }

    /// Where a take goes, as a take routes it. A server whose capabilities are not loaded yet
    /// counts as dictating, so the stored choice shows until the server says otherwise.
    private var route: DictationRoute {
        selection.route(
            serverDictationAvailable: serverTakesDictation != false,
            customServerAvailable: dictationServer.takesDictation
        )
    }

    /// The dictation server while it is the chosen engine, working or not.
    private var chosenServer: DictationServer? {
        selection.mode == .customServer ? dictationServer.server : nil
    }

    /// Whether this device can run Cohere at all: not on a device the probe found too small
    /// (an unknown device counts as able until the probe answers).
    private var canRunCohere: Bool { modelStore.deviceSupport != .unsupported }

    /// The engine the menu shows: Server only while a take would go there, so a stored Server
    /// choice on a server without dictation shows On-device, which is what runs. A chosen
    /// dictation server shows also while it does not work: the footer says what dictates then.
    private var shownMode: AppPreferences.Voice.EngineMode {
        if chosenServer != nil { return .customServer }
        return route == .server ? .remote : .onDevice
    }

    private func label(_ mode: AppPreferences.Voice.EngineMode) -> String {
        guard mode == .customServer, let server = dictationServer.server else { return mode.label }
        return server.name
    }

    /// The checked model: the stored one, or Apple when this device cannot run Cohere, since
    /// Apple is what dictates there.
    private var shownModel: OnDeviceModel {
        selection.onDeviceModel == .cohereNano && !canRunCohere ? .apple : selection.onDeviceModel
    }

    /// The engines this page offers: Server is left out on a server known to lack it, and the
    /// dictation server joins once one is set.
    private var engineModes: [AppPreferences.Voice.EngineMode] {
        AppPreferences.Voice.supportedModes.filter { mode in
            !(mode == .remote && serverTakesDictation == false)
        } + (dictationServer.server == nil ? [] : [.customServer])
    }

    /// Whether a take goes to the person's dictation server now.
    static func dictatesWithCustomServer(_ dictationServer: DictationServerStore = .shared) -> Bool {
        AppPreferences.Voice.engineSelection.mode == .customServer && dictationServer.takesDictation
    }

    /// What dictates, for the Settings main page: "Server", the dictation server's host, "Apple",
    /// or the Cohere model's name. Cohere counts once its model is ready on a device that runs
    /// it; until then Apple dictates. A take can still drop to Apple for memory, heat, or language.
    static func dictatingEngineName(
        serverDictation: Bool?,
        modelStore: CohereModelStore = .shared,
        dictationServer: DictationServerStore = .shared
    ) -> String {
        switch AppPreferences.Voice.engineSelection.route(
            serverDictationAvailable: serverDictation != false, customServerAvailable: dictationServer.takesDictation
        ) {
        case .server:
            return String(localized: "Server")
        case .customServer:
            return dictationServer.server?.name ?? AppPreferences.Voice.EngineMode.customServer.label
        case .onDevice(.apple):
            return String(localized: "Apple")
        case .onDevice(.cohereNano):
            guard modelStore.deviceSupport != .unsupported, modelStore.isNanoReady else {
                return String(localized: "Apple")
            }
            return modelStore.spec.displayName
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
        var sections: [ListSection<Section, Item>] = []
        // Agent voice replies are a choice only once a server is paired, and Engine once there is
        // a paired or a dictation server beside this device.
        if hasServer {
            sections.append(ListSection(
                .replies,
                footer: String(localized: "\(replyMode.detail) Session-specific changes still happen in chat."),
                items: [.replies]
            ))
        }
        if hasServer || dictationServer.server != nil {
            sections.append(ListSection(.engine, footer: engineFooter, items: [.engine]))
        }
        sections.append(ListSection(
            .setUp,
            footer: dictationServer.server == nil
                ? String(localized: "Dictate through a server of your choice that speaks OpenAI\u{2019}s transcription API: your own computer, or a company\u{2019}s service.")
                : nil,
            items: [.words, .customServer]
        ))
        sections.append(modelsSection())
        sections.append(ListSection(
            .dictation,
            footer: String(localized: "Show Final-Pass Changes marks words the final pass changed, with Undo. The preview shows the animation only; it does not use the microphone."),
            items: [.finalPassChanges, .animation, .micPreview]
        ))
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

    /// On a device that cannot run Cohere the dimmed row gives the reason, so the section
    /// has no footer. Otherwise the footer names Cohere's source, after the per-take fallback
    /// while Cohere dictates here.
    private func modelsSection() -> ListSection<Section, Item> {
        let items = OnDeviceModel.allCases.map(Item.model)
        let header = String(localized: "On-Device Model")
        guard canRunCohere else {
            return ListSection(.models, header: header, items: items)
        }
        let url = modelStore.spec.modelCardURL
        return ListSection(
            .models,
            header: header,
            footer: Self.modelsFooter(
                spec: modelStore.spec,
                cohereDictates: route == .onDevice(.cohereNano),
                deviceName: deviceName
            ),
            footerLink: ListFooterLink(text: String(localized: "Cohere Labs on Hugging Face"), url: url) { [weak self] in
                self?.root.opener.follow(.webLink(url))
            },
            items: items
        )
    }

    private var engineFooter: String {
        if let server = chosenServer {
            return Self.customServerFooter(
                server: server, status: dictationServer.status, deviceName: deviceName
            )
        }
        return Self.engineFooter(
            selection: selection,
            serverDictation: serverTakesDictation,
            deviceName: deviceName
        )
    }

    /// Where audio goes with the dictation server chosen, and why it stays here while that server
    /// does not work.
    static func customServerFooter(
        server: DictationServer, status: DictationServerStore.Status, deviceName: String
    ) -> String {
        if case .failed(let problem) = status {
            return problem.explanation(host: server.name, device: deviceName) + " "
                + String(localized: "Until then, the model below dictates on this \(deviceName); audio never leaves it.")
        }
        return String(localized: "Audio goes to \(server.name), the dictation server you set up.") + " "
            + String(localized: "The model below dictates when it can\u{2019}t be reached.")
    }

    /// Where audio goes. Server dictation that the server cannot take runs on this device,
    /// with the model below.
    static func engineFooter(
        selection: AppPreferences.Voice.DictationEngineSelection,
        serverDictation: Bool?,
        deviceName: String
    ) -> String {
        if selection.route(serverDictationAvailable: serverDictation != false) == .server {
            return String(localized: "Server dictation sends audio to the speech-to-text service on your paired server.") + " " + String(localized: "The model below is used when Engine is On-device or the server has no dictation.")
        }
        if selection.mode == .remote {
            return String(localized: "This server has no dictation, so the model below dictates on this \(deviceName); audio never leaves it.")
        }
        return String(localized: "On-device dictation runs on this \(deviceName); audio never leaves it.")
    }

    /// `cohereDictates`: Cohere is the chosen model and the take runs on this device.
    static func modelsFooter(spec: CohereModelSpec, cohereDictates: Bool, deviceName: String) -> String {
        let source = String(localized: "\(spec.familyName) comes from Cohere Labs on Hugging Face (Apache 2.0).")
        guard cohereDictates else { return source }
        return String(localized: "A take also uses Apple when the \(deviceName) is short on memory, too hot, or your keyboard is in a language \(spec.familyName) doesn't know.")
            + " " + source
    }

    /// What Send Selected Phrases means. Never names a local ASR implementation.
    static func sendHintsFooter(serverName: String, provider: String) -> String {
        let service = provider == "xai" ? "xAI speech-to-text service" : "speech-to-text service"
        return "When enabled, selected Dictation Dictionary phrases leave this device for paired server \(serverName) and its configured \(service). Default off. The phrases also improve on-device dictation without being sent; this device keeps a copy for when the server can't be reached. Selected does not mean applied; the speech provider may ignore hints."
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .replies: AnyHashable(AppPreferences.Voice.replyMode)
        case .engine: AnyHashable([AnyHashable(label(shownMode)), AnyHashable(engineModes)])
        case .customServer: AnyHashable([AnyHashable(dictationServer.server?.name), AnyHashable(serverProblem?.title)])
        case .words: AnyHashable(words.words.count)
        case .model(let model):
            AnyHashable([
                AnyHashable(model),
                AnyHashable(shownModel),
                AnyHashable(route),
                AnyHashable(modelStore.state),
                AnyHashable(canRunCohere),
            ])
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
                value: label(shownMode),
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
        let subtitle = switch mode {
        case .remote: String(localized: "Your paired server's speech service")
        case .customServer: String(localized: "The dictation server you set up")
        case .onDevice: String(localized: "Runs on this \(deviceName)")
        }
        return SettingsMenuOption(
            title: label(mode),
            subtitle: subtitle,
            selected: mode == shownMode
        ) { [weak self] in
            // The checked item is the one in effect: tapping it again stores nothing,
            // so a stored Server choice survives a server that dictates on-device.
            guard let self, mode != shownMode else { return }
            var selection = selection
            selection.mode = mode
            store(selection)
            // It was not asked while another engine was chosen.
            if mode == .customServer { dictationServer.refresh() }
        }
    }

    private lazy var previewRow = UICollectionView.CellRegistration<SettingsWorkPreviewCell, Item> { cell, _, _ in
        cell.configureMic(labelColor: SettingsStyle.current.value)
    }

    private lazy var modelRow = UICollectionView.CellRegistration<SettingsModelRowCell, Item> { [weak self] cell, _, item in
        guard let self, case .model(let model) = item else { return }
        switch model {
        case .apple: configureAppleRow(cell)
        case .cohereNano: configureCohereNanoRow(cell)
        }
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

    private var serverProblem: DictationServerProblem? {
        if case .failed(let problem) = dictationServer.status { return problem }
        return nil
    }

    private lazy var customServerRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        cell.configure(
            title: String(localized: "Dictation Server"),
            image: nil,
            value: serverProblem?.title ?? dictationServer.server?.name ?? String(localized: "None"),
            valueNeedsAttention: serverProblem != nil,
            identifier: "settings.voice.dictationServer"
        ) { [weak self] in
            guard let self else { return }
            Router.push(DictationServerViewController(store: dictationServer), from: self)
        }
    }

    private lazy var wordsRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        cell.configure(
            title: String(localized: "Words"),
            image: nil,
            value: words.words.isEmpty ? String(localized: "None") : String(words.words.count),
            identifier: "settings.voice.words"
        ) { [weak self] in
            guard let self else { return }
            Router.push(DictationWordsViewController(root: root, store: words), from: self)
        }
    }

    override func prepareRegistrations() {
        _ = (menuRow, previewRow, modelRow, pluginRow, customServerRow, wordsRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .replies, .engine, .animation: collectionView.dequeueConfiguredReusableCell(using: menuRow, for: indexPath, item: item)
        case .micPreview: collectionView.dequeueConfiguredReusableCell(using: previewRow, for: indexPath, item: item)
        case .model: collectionView.dequeueConfiguredReusableCell(using: modelRow, for: indexPath, item: item)
        case .plugin: collectionView.dequeueConfiguredReusableCell(using: pluginRow, for: indexPath, item: item)
        case .customServer: collectionView.dequeueConfiguredReusableCell(using: customServerRow, for: indexPath, item: item)
        case .words: collectionView.dequeueConfiguredReusableCell(using: wordsRow, for: indexPath, item: item)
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

    // MARK: - Model Rows

    private func configureAppleRow(_ cell: SettingsModelRowCell) {
        cell.configure(
            title: String(localized: "Apple"),
            spokenTitle: String(localized: "Apple"),
            detail: String(localized: "Built in. Starts fastest. Less accurate, more languages."),
            status: nil,
            isChosen: shownModel == .apple,
            identifier: "settings.voice.models.apple",
            actionIdentifier: "settings.voice.models.apple.action",
            trailingAction: .none
        ) { [weak self] in
            self?.choose(.apple)
        }
    }

    private func configureCohereNanoRow(_ cell: SettingsModelRowCell) {
        let spec = modelStore.spec
        let name = spec.spokenName
        let detail = Self.cohereDetail
        let isChosen = shownModel == .cohereNano
        // Cohere is chosen and the take runs here, so Apple stands in until the model is ready.
        let appleStandsIn = isChosen && route == .onDevice(.cohereNano)
        let untilReady = appleStandsIn ? " · " + String(localized: "Apple until ready") : ""
        let identifier = "settings.voice.models.nano"
        let actionIdentifier = "settings.voice.models.nano.action"
        let download: () -> Void = { [weak self, weak cell] in
            self?.requestDownload(anchor: cell?.actionAnchorView ?? cell)
        }
        let choose: () -> Void = { [weak self] in self?.choose(.cohereNano) }

        let unsupported = {
            cell.configure(
                title: spec.displayName,
                spokenTitle: name,
                detail: detail,
                status: String(localized: "Needs a newer \(self.deviceName) with more memory"),
                isChosen: false,
                isEnabled: false,
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .none
            ) {}
        }
        guard canRunCohere else { return unsupported() }

        switch modelStore.state {
        case .unsupported:
            unsupported()

        case .notDownloaded:
            // The download and what stays on the device after conversion differ, so the row
            // names both; while the model is chosen, a second line says Apple stands in.
            let size = CohereModelStore.formattedSize(spec.totalDownloadBytes)
            let onDisk = CohereModelStore.formattedSize(spec.expectedConvertedBytes)
            let sizes = String(localized: "\(size) download · \(onDisk) on \(deviceName)")
            cell.configure(
                title: spec.displayName,
                spokenTitle: name,
                detail: detail,
                status: appleStandsIn
                    ? sizes + "\n" + String(localized: "Not downloaded · Apple dictates until ready")
                    : sizes,
                isChosen: isChosen,
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .pill(
                    title: String(localized: "Download"),
                    accessibilityLabel: String(localized: "Download \(name), \(size)"),
                    handler: download
                ),
                choose: download
            )

        case .downloading(let progress, let downloadedBytes, let totalBytes):
            let amount = Self.downloadedText(downloadedBytes, of: totalBytes)
            cell.configure(
                title: spec.displayName,
                spokenTitle: name,
                detail: detail,
                status: String(localized: "Downloading · \(amount)") + untilReady,
                progress: .init(fraction: progress, label: String(localized: "Download progress")),
                isChosen: isChosen,
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .cancel(accessibilityLabel: String(localized: "Cancel download")) { [weak self] in
                    self?.modelStore.cancel()
                },
                choose: choose
            )

        case .downloaded, .converting:
            let progress: Double = if case .converting(let progress) = modelStore.state { progress } else { 0 }
            let percent = Int((progress * 100).rounded())
            cell.configure(
                title: spec.displayName,
                spokenTitle: name,
                detail: detail,
                status: String(localized: "Preparing · \(percent)%") + untilReady,
                progress: .init(fraction: progress, label: String(localized: "Preparation progress")),
                isChosen: isChosen,
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .cancel(accessibilityLabel: String(localized: "Cancel preparation")) { [weak self] in
                    self?.modelStore.cancel()
                },
                choose: choose
            )

        case .ready(let bytes):
            let deleteAction = UIAction(
                title: String(localized: "Delete Model"),
                image: UIImage(systemName: "trash"),
                attributes: .destructive
            ) { [weak self, weak cell] _ in
                self?.confirmDelete(bytes: bytes, anchor: cell?.actionAnchorView ?? cell)
            }
            cell.configure(
                title: spec.displayName,
                spokenTitle: name,
                detail: detail,
                status: String(localized: "Ready · \(CohereModelStore.formattedSize(bytes)) on this \(deviceName)"),
                isChosen: isChosen,
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .menu(
                    accessibilityLabel: String(localized: "More actions, \(name)"),
                    menu: UIMenu(children: [deleteAction])
                ),
                choose: choose
            )

        case .failed(let reason, let resumable, _):
            let buttonTitle = resumable ? String(localized: "Resume") : String(localized: "Retry")
            cell.configure(
                title: spec.displayName,
                spokenTitle: name,
                detail: detail,
                status: appleStandsIn ? reason + " " + String(localized: "Apple dictates until ready.") : reason,
                statusIsWarning: true,
                isChosen: isChosen,
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                trailingAction: .pill(
                    title: buttonTitle,
                    accessibilityLabel: String(localized: "\(buttonTitle) \(name) download"),
                    handler: download
                ),
                choose: download
            )
        }
    }

    /// The Cohere row's description. The language count comes from the tokenizer; no accuracy
    /// claim beyond "more accurate" (measured against Apple's dictation) until one is measured.
    static var cohereDetail: String {
        String(localized: "More accurate. \(CohereTokenizer.supportedLanguages.count) languages.")
    }

    /// "312 of 916 MB": the downloaded amount in the total's unit, which is named once.
    static func downloadedText(_ downloaded: Int64, of total: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = total >= 1_000_000_000 ? .useGB : .useMB
        formatter.countStyle = .file
        formatter.includesUnit = false
        formatter.isAdaptive = false
        let amount = formatter.string(fromByteCount: max(0, downloaded))
        return String(localized: "\(amount) of \(CohereModelStore.formattedSize(total))")
    }

    private func choose(_ model: OnDeviceModel) {
        guard model != selection.onDeviceModel else { return }
        var selection = selection
        selection.onDeviceModel = model
        store(selection)
    }

    /// The page's one write of the engine selection, from the engine menu and the model list.
    private func store(_ selection: AppPreferences.Voice.DictationEngineSelection) {
        AppPreferences.Voice.setEngineSelection(selection)
        setNeedsUpdateProperties()
    }

    /// Downloading a model chooses it: people download a model to use it. Apple dictates
    /// until it is ready, and the row says so.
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
                    self?.startDownload()
                }
            } else {
                startDownload()
            }
        }
    }

    private func startDownload() {
        choose(.cohereNano)
        modelStore.startDownload()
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
            // The user chose to delete the model, so they no longer want it dictating:
            // the checkmark moves to Apple.
            self?.choose(.apple)
        }
    }
}
