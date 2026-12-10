import UIKit

/// Add Configuration: a name and a pasted wg-quick `.conf`. Save reads the
/// configuration (`WireGuardConfigParser`); one it cannot use stays here with
/// the reason under it, naming the line and key, and the reason follows the
/// text as it is fixed. A usable one is saved to the Keychain and the sheet
/// closes. The name defaults to the first peer's host. Once there is text,
/// Cancel and a swipe down ask before throwing it away.
@MainActor
final class WireGuardAddViewController: ListScreenController<WireGuardAddViewController.Section, WireGuardAddViewController.Item>,
    UIAdaptivePresentationControllerDelegate {
    enum Section: Hashable, Sendable { case name, configuration }
    enum Item: Hashable, Sendable { case name, text, problem, ignored }

    private let store: WireGuardProfileStore
    private var nameText: String
    private(set) var configText: String
    /// Whether Save was tried: a problem shows from then on, not while pasting.
    private var triedSave = false
    /// Why the Keychain refused the last save, until the text changes.
    private var saveFailure: String?
    private var saveItem: UIBarButtonItem?
    private var cancelItem: UIBarButtonItem?
    /// The discard question on screen, so a second Cancel or swipe asks no second one.
    private weak var discardPrompt: UIAlertController?
    private let onSave: ((WireGuardProfile) -> Void)?

    /// `text` is a configuration that came from elsewhere, to check and save.
    /// `onSave` gets the saved profile, as the sheet closes.
    init(
        store: WireGuardProfileStore,
        name: String = "",
        text: String = "",
        onSave: ((WireGuardProfile) -> Void)? = nil
    ) {
        self.store = store
        nameText = name
        configText = text
        self.onSave = onSave
        super.init(
            title: String(localized: "Add Configuration"),
            listIdentifier: "settings.wireGuard.add.list",
            scope: .device,
            headers: true,
            footers: true,
            endsAtKeyboard: true,
            dismissesKeyboardOnDrag: true
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let cancel = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.cancel()
        })
        cancel.accessibilityIdentifier = "settings.wireGuard.add.cancel"
        navigationItem.leftBarButtonItem = cancel
        cancelItem = cancel
        let save = UIBarButtonItem(title: String(localized: "Save"), primaryAction: UIAction { [weak self] _ in
            self?.save()
        })
        save.style = .prominent
        save.accessibilityIdentifier = "settings.wireGuard.add.save"
        navigationItem.rightBarButtonItem = save
        saveItem = save
    }

    override func updateProperties() {
        super.updateProperties()
        saveItem?.isEnabled = !configText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Swipe-down is refused while there is text to lose, and comes here to ask instead.
        isModalInPresentation = hasText
        navigationController?.isModalInPresentation = hasText
        navigationController?.presentationController?.delegate = self
    }

    private var hasText: Bool { !configText.isEmpty }

    // MARK: - Reading

    /// The pasted text, read. Cheap enough to read on every pass.
    private var parsed: Result<WireGuardConfigParser.Parsed, WireGuardConfigError> {
        Result { try WireGuardConfigParser.parse(configText) }
            .mapError { $0 as? WireGuardConfigError ?? WireGuardConfigError(line: nil, key: nil, reason: $0.localizedDescription) }
    }

    private var problem: String? {
        guard triedSave else { return nil }
        if let saveFailure { return saveFailure }
        if case .failure(let error) = parsed { return error.errorDescription }
        return nil
    }

    /// The wg-quick keys a usable configuration had, which Oppi skips.
    private var ignoredNote: String? {
        guard case .success(let result) = parsed, !result.ignoredKeys.isEmpty else { return nil }
        let keys = ListFormatter.localizedString(byJoining: result.ignoredKeys)
        return String(localized: "Oppi doesn\u{2019}t use \(keys) on this \(UIDevice.current.model).")
    }

    private var defaultName: String {
        WireGuardProfile.defaultName(for: try? parsed.get().configuration)
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        var items: [Item] = [.text]
        if problem != nil { items.append(.problem) }
        if ignoredNote != nil { items.append(.ignored) }
        return [
            ListSection(.name, items: [.name]),
            ListSection(
                .configuration,
                header: String(localized: "Configuration"),
                footer: String(localized: "Paste or review the contents of a WireGuard .conf file. Its private key is kept in this \(UIDevice.current.model)\u{2019}s keychain."),
                items: items
            ),
        ]
    }

    /// The fields keep focus and text: the name only redraws for its
    /// placeholder, and the editor never.
    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .name: AnyHashable(defaultName)
        case .text: AnyHashable(0)
        case .problem: AnyHashable(problem)
        case .ignored: AnyHashable(ignoredNote)
        }
    }

    private lazy var nameRow = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        let color = SettingsStyle.current.title
        cell.configure(
            text: nameText,
            placeholder: defaultName,
            identifier: "settings.wireGuard.add.name",
            label: String(localized: "Name"),
            autocapitalization: .words,
            textColor: color,
            labelColor: color,
            returnKey: .done,
            onChange: { [weak self] in self?.nameText = $0 }
        )
    }

    private lazy var textRow = UICollectionView.CellRegistration<SettingsTextViewRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        let font = UIFont.scaledMonospaced(.footnote)
        cell.configure(
            text: configText,
            placeholder: "[Interface]\nPrivateKey = \u{2026}",
            identifier: "settings.wireGuard.add.config",
            accessibilityLabel: String(localized: "Configuration"),
            minHeight: font.lineHeight * 8 + SettingsTextViewRowCell.verticalInsets,
            maxHeight: font.lineHeight * 18 + SettingsTextViewRowCell.verticalInsets,
            onChange: { [weak self] in self?.editText($0) },
            onCaretMove: { _ in }
        )
        let textView = cell.textView
        textView.font = font
        // The text holds a private key: no Writing Tools, predictions or corrections.
        applyComposerInputTraits(to: textView, autocorrectionEnabled: false)
        textView.inlinePredictionType = .no
    }

    override func prepareRegistrations() {
        _ = (nameRow, textRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .name: collectionView.dequeueConfiguredReusableCell(using: nameRow, for: indexPath, item: item)
        case .text: collectionView.dequeueConfiguredReusableCell(using: textRow, for: indexPath, item: item)
        case .problem, .ignored: super.dequeue(item, at: indexPath)
        }
    }

    /// The problem in the warning color, and the skipped keys in the value color.
    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        let style = SettingsStyle.current
        var content = content(.plain)
        switch item {
        case .problem:
            content.text = problem
            content.textProperties.color = style.destructive
            cell.accessibilityIdentifier = "settings.wireGuard.add.problem"
        case .ignored:
            content.text = ignoredNote
            content.textProperties.color = style.value
            cell.accessibilityIdentifier = "settings.wireGuard.add.ignored"
        case .name, .text:
            return
        }
        content.textProperties.font = .scaled(.footnote)
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
    }

    // MARK: - Actions

    private func editText(_ text: String) {
        configText = text
        saveFailure = nil
        setNeedsUpdateProperties()
    }

    private func save() {
        triedSave = true
        saveFailure = nil
        defer { setNeedsUpdateProperties() }
        guard case .success(let result) = parsed else { return }
        let typed = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile: WireGuardProfile
        do {
            profile = try store.add(name: typed.isEmpty ? defaultName : typed, configuration: result.configuration)
        } catch {
            saveFailure = String(localized: "Couldn\u{2019}t save the configuration. \(error.localizedDescription)")
            return
        }
        view.endEditing(true)
        Router.finish(self)
        onSave?(profile)
    }

    private func cancel() {
        guard hasText else {
            Router.finish(self)
            return
        }
        askToDiscard()
    }

    /// Discard, or Keep Editing; on iPad it points at Cancel.
    private func askToDiscard() {
        guard discardPrompt == nil else { return }
        view.endEditing(true)
        discardPrompt = Confirmation(
            title: String(localized: "Discard Configuration?"),
            message: String(localized: "This configuration will be lost."),
            actionTitle: String(localized: "Discard"),
            cancelTitle: String(localized: "Keep Editing"),
            actionIdentifier: "settings.wireGuard.add.discard"
        ).present(from: self, anchor: nil, barItem: cancelItem) { [weak self] in
            guard let self else { return }
            Router.finish(self)
        }
    }

    // MARK: - UIAdaptivePresentationControllerDelegate

    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        askToDiscard()
    }
}
