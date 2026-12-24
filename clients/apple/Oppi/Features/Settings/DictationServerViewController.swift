import UIKit

/// Settings > Voice & Dictation > Dictation Server: the address and key of any server that speaks
/// OpenAI's transcription API, typed, scanned or pasted, and below them the two optional models,
/// chosen from the server's list when it has one and typed when it has none. Save sends the key
/// nowhere but to that address, to ask whether it works; Status says the answer in plain words.
/// A model takes effect as it is chosen. One server at a time: another address asks first.
@MainActor
final class DictationServerViewController: ListScreenController<DictationServerViewController.Section, DictationServerViewController.Item>,
    UITextFieldDelegate {
    enum Section: Hashable, Sendable { case server, status, model, recordingModel, remove }
    enum Item: Hashable, Sendable {
        case address, key, scan, paste, problem
        case status, check
        case model, recordingModel
        case remove
    }

    private let store: DictationServerStore
    private let canScan: Bool
    private var address: String
    private var key = ""
    /// The models as typed; saved with a new server, or when a field of a saved one ends.
    private var model: String
    private var recordingModel: String
    /// Why the address or key could not be saved or filled in, until they change.
    private var problem: String?
    /// Counts what a scan or paste filled in, so the fields show it.
    private var fills = 0

    init(
        store: DictationServerStore = .shared,
        canScan: Bool = QRScannerViewController.isSupported
    ) {
        self.store = store
        self.canScan = canScan
        address = store.server?.url.absoluteString ?? ""
        model = store.server?.model ?? ""
        recordingModel = store.server?.recordingModel ?? ""
        super.init(
            title: String(localized: "Dictation Server"),
            listIdentifier: "settings.dictationServer.list",
            scope: .device,
            headers: true,
            footers: true,
            endsAtKeyboard: true,
            dismissesKeyboardOnDrag: true
        )
    }

    /// Opens the page over the screen that shows a dictation notice.
    static func present(from screen: UIViewController) {
        Router.present(DictationServerViewController(), presentation: .sheet.inNavigation(), from: screen)
    }

    // MARK: - Lifecycle

    private lazy var saveItem: UIBarButtonItem = {
        let save = UIBarButtonItem(title: String(localized: "Save"), primaryAction: UIAction { [weak self] _ in
            self?.save()
        })
        save.style = .prominent
        save.accessibilityIdentifier = "settings.dictationServer.save"
        return save
    }()

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard navigationItem.leftBarButtonItem == nil, navigationController?.viewControllers.first === self else { return }
        let done = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            view.endEditing(true)
            Router.finish(self)
        })
        done.accessibilityIdentifier = "settings.dictationServer.done"
        navigationItem.leftBarButtonItem = done
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        view.endEditing(true)
    }

    override var loadPolicy: LoadPolicy { .eachAppearance }
    override func load() async throws { await store.check() }

    override func updateProperties() {
        super.updateProperties()
        let item = isEditingServer ? saveItem : nil
        if navigationItem.rightBarButtonItem !== item { navigationItem.rightBarButtonItem = item }
        saveItem.isEnabled = !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the address or key differs from what is saved.
    private var isEditingServer: Bool {
        guard let server = store.server else { return true }
        return address != server.url.absoluteString || !key.isEmpty
    }

    private var device: String { ThisDevice.kind }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        let server = store.server
        var sections = [ListSection<Section, Item>(
            .server,
            footer: String(localized: "Any server that speaks OpenAI\u{2019}s transcription API: your own computer, or a company\u{2019}s service. When you dictate, your audio and your Words go to it, and a company\u{2019}s terms then apply. The key stays in this \(device)\u{2019}s keychain."),
            items: [.address, .key] + (problem == nil ? [] : [.problem]) + (canScan ? [.scan] : []) + [.paste]
        )]
        if let server, !isEditingServer {
            sections.append(ListSection(.status, footer: statusFooter(server), items: [.status, .check]))
        }
        if server == nil || !isEditingServer {
            // A typed field is as wide as its row, so its name stands above it.
            sections.append(ListSection(
                .model,
                header: listsModels ? nil : Self.modelTitle,
                footer: String(localized: "For live text. Optional: without one, the server chooses."),
                items: [.model]
            ))
            sections.append(ListSection(
                .recordingModel,
                header: listsModels ? nil : Self.recordingModelTitle,
                footer: recordingFooter(server),
                items: [.recordingModel]
            ))
        }
        if server != nil { sections.append(ListSection(.remove, items: [.remove])) }
        return sections
    }

    private static let modelTitle = String(localized: "Model")
    private static let recordingModelTitle = String(localized: "Model for Whole Recordings")

    private var listsModels: Bool { store.server != nil && !store.models.isEmpty }

    private func statusFooter(_ server: DictationServer) -> String? {
        guard case .failed(let problem) = store.status else {
            return store.refusesKeywords
                ? String(localized: "\(server.name) doesn\u{2019}t accept a word list, so your Words aren\u{2019}t sent to it. Dictation on this \(device) still uses them.")
                : nil
        }
        return problem.explanation(host: server.name, device: device) + " "
            + String(localized: "Until then, dictation runs on this \(device).")
    }

    private func recordingFooter(_ server: DictationServer?) -> String {
        let use = String(localized: "Used when the connection is too weak for live text, or live text was lost: what you say then goes as recordings. Optional.")
        guard let server, let problem = store.recordingProblem else { return use }
        return problem.recordingExplanation(host: server.name, device: device) + " " + use
    }

    private var statusText: (text: String, color: UIColor) {
        let style = SettingsStyle.current
        return switch store.status {
        case .unknown: (store.isChecking ? String(localized: "Checking\u{2026}") : String(localized: "Not Checked"), style.value)
        case .works: (String(localized: "Works"), style.value)
        case .failed(let problem): (problem.title, style.warning)
        }
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        // The fields keep their focus and text.
        case .address: AnyHashable(fills)
        case .key: AnyHashable([AnyHashable(fills), AnyHashable(store.server?.id)])
        case .problem: AnyHashable(problem)
        case .status: AnyHashable(statusText.text)
        case .check: AnyHashable(store.isChecking)
        case .model: AnyHashable([AnyHashable(store.server?.model), AnyHashable(listsModels), AnyHashable(store.models)])
        case .recordingModel:
            AnyHashable([AnyHashable(store.server?.recordingModel), AnyHashable(listsModels), AnyHashable(store.models)])
        case .remove: AnyHashable([store.server?.name, store.server?.replacedEngine])
        case .scan, .paste: AnyHashable(0)
        }
    }

    // MARK: - Cells

    private lazy var fieldRow = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        let color = SettingsStyle.current.title
        switch item {
        case .address:
            cell.configure(
                text: address,
                placeholder: "https://speech.example.com",
                identifier: "settings.dictationServer.address",
                label: String(localized: "Address"),
                keyboard: .URL,
                contentType: .URL,
                textColor: color,
                labelColor: color,
                returnKey: .done,
                onReturn: {},
                onChange: { [weak self] in self?.editAddress($0) }
            )
            cell.textField.accessibilityLabel = String(localized: "Address")
        case .key:
            cell.configure(
                text: key,
                placeholder: store.server?.hasKey == true ? String(localized: "Saved") : String(localized: "None"),
                identifier: "settings.dictationServer.key",
                label: String(localized: "Key"),
                isSecure: true,
                textColor: color,
                labelColor: color,
                returnKey: .done,
                onReturn: {},
                onChange: { [weak self] in
                    self?.key = $0
                    self?.serverEdited()
                }
            )
            cell.textField.accessibilityLabel = String(localized: "Key")
        default:
            let isRecording = item == .recordingModel
            cell.configure(
                text: isRecording ? recordingModel : model,
                placeholder: String(localized: "Server\u{2019}s Choice"),
                identifier: Self.identifier(item),
                textColor: color,
                returnKey: .done,
                onReturn: {},
                onChange: { [weak self] in
                    if isRecording { self?.recordingModel = $0 } else { self?.model = $0 }
                }
            )
            cell.textField.accessibilityLabel = isRecording ? Self.recordingModelTitle : Self.modelTitle
            cell.textField.delegate = self
        }
    }

    private lazy var modelRow = UICollectionView.CellRegistration<SettingsMenuRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        let isRecording = item == .recordingModel
        let current = isRecording ? store.server?.recordingModel : store.server?.model
        cell.configure(
            title: isRecording ? Self.recordingModelTitle : Self.modelTitle,
            identifier: Self.identifier(item),
            value: current ?? String(localized: "Server\u{2019}s Choice")
        ) { [weak self] in
            guard let self else { return [] }
            // One the server does not list stays a choice while it is the one in use.
            let unlisted = current.flatMap { self.store.models.contains($0) ? nil : $0 }
            let choices: [String?] = [nil] + (unlisted.map { [$0] } ?? []) + store.models
            return choices.map { choice in
                SettingsMenuOption(
                    title: choice ?? String(localized: "Server\u{2019}s Choice"), selected: choice == current
                ) { [weak self] in
                    self?.choose(choice, isRecording: isRecording)
                }
            }
        }
    }

    private static func identifier(_ item: Item) -> String {
        item == .recordingModel ? "settings.dictationServer.recordingModel" : "settings.dictationServer.model"
    }

    private lazy var actionRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        switch item {
        case .scan:
            cell.configure(
                title: String(localized: "Scan QR Code"), identifier: "settings.dictationServer.scan"
            ) { [weak self] in self?.scan() }
        case .paste:
            cell.configure(
                title: String(localized: "Paste Code or Address"), identifier: "settings.dictationServer.paste"
            ) { [weak self] in self?.paste(UIPasteboard.general.string) }
        case .check:
            cell.configure(
                title: String(localized: "Check Again"),
                identifier: "settings.dictationServer.check", isBusy: store.isChecking
            ) { [weak self] in self?.store.refresh() }
        default:
            let name = store.server?.name ?? ""
            cell.configure(
                title: String(localized: "Remove Dictation Server"),
                systemImage: IconRole.actionRemove.appleName,
                tint: .destructive,
                identifier: "settings.dictationServer.remove",
                confirmation: Confirmation(
                    title: String(localized: "Remove \(name)?"),
                    message: String(localized: "This deletes its address and key from this \(device).") + " " + (store.engineAfterRemoval == .remote
                        ? String(localized: "If it is your engine, dictation goes back to your paired server.")
                        : String(localized: "If it is your engine, dictation then runs on this \(device).")),
                    actionTitle: String(localized: "Remove"),
                    actionIdentifier: "settings.dictationServer.remove.confirm"
                )
            ) { [weak self] in self?.remove() }
        }
    }

    override func prepareRegistrations() {
        _ = (fieldRow, modelRow, actionRow)
    }

    override func cellKind(of item: Item) -> AnyHashable {
        switch item {
        case .model, .recordingModel: AnyHashable(listsModels)
        default: super.cellKind(of: item)
        }
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .model where listsModels, .recordingModel where listsModels:
            collectionView.dequeueConfiguredReusableCell(using: modelRow, for: indexPath, item: item)
        case .address, .key, .model, .recordingModel:
            collectionView.dequeueConfiguredReusableCell(using: fieldRow, for: indexPath, item: item)
        case .scan, .paste, .check, .remove:
            collectionView.dequeueConfiguredReusableCell(using: actionRow, for: indexPath, item: item)
        case .status, .problem:
            super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        switch item {
        case .status:
            var content = content(.info)
            content.text = String(localized: "Status")
            content.secondaryText = statusText.text
            content.secondaryTextProperties.color = statusText.color
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "settings.dictationServer.status"
        case .problem:
            var content = content(.plain)
            content.text = problem
            content.textProperties.color = SettingsStyle.current.destructive
            content.textProperties.font = .scaled(.footnote)
            content.textProperties.numberOfLines = 0
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "settings.dictationServer.problem"
        default:
            break
        }
    }

    // MARK: - Address and key

    private func editAddress(_ text: String) {
        // A code pasted into the field fills both.
        if text.contains("{"), let entry = try? DictationServerEntry(pasted: text) {
            fill(entry)
            return
        }
        address = text
        serverEdited()
    }

    private func serverEdited() {
        problem = nil
        setNeedsUpdateProperties()
    }

    /// Shows a scanned or pasted server in the fields; nothing is sent or kept before Save.
    func fill(_ entry: DictationServerEntry) {
        view.endEditing(true)
        address = entry.url.absoluteString
        key = entry.key ?? ""
        fills += 1
        serverEdited()
    }

    func paste(_ text: String?) {
        do {
            fill(try DictationServerEntry(pasted: text ?? ""))
        } catch {
            problem = text == nil
                ? String(localized: "There is no text to paste, or pasting was not allowed.")
                : error.localizedDescription
            setNeedsUpdateProperties()
        }
    }

    private func scan() {
        Router.present(makeScanner(), presentation: .sheet.inNavigation(), from: self)
    }

    /// The scanner for a server's code: a usable one fills in the fields, any other says why and
    /// scanning goes on.
    func makeScanner(availabilityOverride: QRScannerViewController.Availability? = nil) -> QRScannerViewController {
        QRScannerViewController(
            identifierPrefix: "settings.dictationServer.qr",
            availabilityOverride: availabilityOverride,
            unsupportedMessage: String(localized: "This \(device) can\u{2019}t scan QR codes here. Paste the code or type the address instead.")
        ) { [weak self] scanner, payload in
            let entry: DictationServerEntry
            do {
                entry = try DictationServerEntry(code: payload)
            } catch {
                return .reject(error.localizedDescription)
            }
            if scanner.navigationController?.presentingViewController == nil {
                self?.fill(entry)
            } else {
                Router.finish(scanner) { self?.fill(entry) }
            }
            return .accept
        }
    }

    func save() {
        view.endEditing(true)
        let entry: DictationServerEntry
        do {
            entry = try DictationServerEntry(address: address, key: key)
        } catch {
            problem = error.localizedDescription
            setNeedsUpdateProperties()
            return
        }
        guard let old = store.server, old.url != entry.url else { return commit(entry) }
        Confirmation(
            title: String(localized: "Replace \(old.name)?"),
            message: String(localized: "Oppi uses one dictation server at a time. This deletes the other one\u{2019}s key from this \(device)."),
            actionTitle: String(localized: "Replace"),
            style: .alert,
            actionIdentifier: "settings.dictationServer.replace"
        ).present(from: self, anchor: nil) { [weak self] in
            self?.commit(entry)
        }
    }

    private func commit(_ entry: DictationServerEntry) {
        // Another server has other models.
        if let old = store.server, old.url != entry.url {
            model = ""
            recordingModel = ""
        }
        do {
            try store.save(entry, model: model, recordingModel: recordingModel)
        } catch {
            problem = String(localized: "Couldn\u{2019}t save the key. \(error.localizedDescription)")
            setNeedsUpdateProperties()
            return
        }
        address = entry.url.absoluteString
        key = ""
        fills += 1
        serverEdited()
    }

    private func remove() {
        do {
            try store.remove()
        } catch {
            errorAlerts.show(title: String(localized: "Couldn\u{2019}t Remove the Server"), message: error.localizedDescription)
            return
        }
        address = ""
        key = ""
        model = ""
        recordingModel = ""
        fills += 1
        serverEdited()
    }

    // MARK: - Models

    private func choose(_ choice: String?, isRecording: Bool) {
        if isRecording {
            recordingModel = choice ?? ""
            store.setRecordingModel(choice)
        } else {
            model = choice ?? ""
            store.setModel(choice)
        }
    }

    /// A typed model counts once its field ends: each check opens a session with it.
    func textFieldDidEndEditing(_: UITextField) {
        guard store.server != nil, !isEditingServer else { return }
        store.setModel(model)
        store.setRecordingModel(recordingModel)
    }
}
