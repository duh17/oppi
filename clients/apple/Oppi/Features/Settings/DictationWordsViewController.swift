import UIKit

/// Settings > Voice & Dictation > Words: this device's own list of names and terms
/// (`DictationWordsStore`), edited as a server's Dictation Dictionary is: Add in the bar takes one
/// or several, a word opens to edit or delete it, and a swipe deletes it. It needs no server; while
/// a connected one has dictionary phrases, a row copies them here after showing them.
@MainActor
final class DictationWordsViewController: ListScreenController<DictationWordsViewController.Section, DictationWordsViewController.Item> {
    enum Section: Hashable, Sendable { case words, copy }
    enum Item: Hashable, Sendable {
        case empty, word(String)
        /// A paired server's dictionary, by server id.
        case copy(String)
    }

    private struct Source: Equatable {
        let id: String
        let name: String
        let phrases: [String]
    }

    private let root: AppRootEnvironment
    private let store: DictationWordsStore
    private var sources: [Source] = [] { didSet { if sources != oldValue { setNeedsUpdateProperties() } } }

    init(root: AppRootEnvironment, store: DictationWordsStore = .shared) {
        self.root = root
        self.store = store
        super.init(
            title: String(localized: "Words"), listIdentifier: "settings.words.list", scope: .device, footers: true
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let add = UIBarButtonItem(systemItem: .add, primaryAction: UIAction { [weak self] _ in self?.edit(nil) })
        add.accessibilityLabel = String(localized: "Add Words")
        add.accessibilityIdentifier = "settings.words.add"
        navigationItem.rightBarButtonItem = add
    }

    // MARK: - Servers' dictionaries

    override var loadPolicy: LoadPolicy { .eachAppearance }

    /// Reads each connected server's lists: All Workspaces, then each workspace's own. One that
    /// does not answer has nothing to copy now.
    override func load() async throws {
        var found: [Source] = []
        for server in root.coordinator.serverStore.servers {
            guard let api = root.coordinator.apiClient(for: server.id),
                  let global = try? await api.dictationDictionary(workspaceId: nil, reportsAvailability: false)
            else { continue }
            var phrases = global.phrases
            for workspace in (try? await api.listWorkspaces()) ?? [] {
                phrases += (try? await api.dictationDictionary(workspaceId: workspace.id, reportsAvailability: false))?.phrases ?? []
            }
            guard !Task.isCancelled else { return }
            var seen = Set<String>()
            phrases = phrases.filter { seen.insert($0).inserted }
            if !phrases.isEmpty { found.append(Source(id: server.id, name: server.name, phrases: phrases)) }
        }
        sources = found
    }

    // MARK: - Rows

    override func sections() -> [ListSection<Section, Item>] {
        var sections = [ListSection<Section, Item>(
            .words,
            footer: String(localized: "Names and terms to expect when you dictate. On-device dictation uses them together with your paired server\u{2019}s dictionary, and your dictation server gets them with your audio. They are hints, not guaranteed. Up to \(DictationContextualStrings.maxPhraseCount)."),
            items: store.words.isEmpty ? [.empty] : store.words.map(Item.word)
        )]
        if !sources.isEmpty {
            sections.append(ListSection(
                .copy,
                footer: String(localized: "Shows the phrases first. The server\u{2019}s dictionary stays as it is."),
                items: sources.map { .copy($0.id) }
            ))
        }
        return sections
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .empty, .word: AnyHashable(0)
        case .copy(let id): AnyHashable(sources.first { $0.id == id }?.name)
        }
    }

    private lazy var wordRow = UICollectionView.CellRegistration<SettingsEntryRowCell, Item> { [weak self] cell, _, item in
        guard case .word(let word) = item else { return }
        cell.configure(title: word, caption: nil, identifier: "settings.words.word.\(word)") { [weak self] in
            self?.edit(word)
        }
    }

    private lazy var emptyRow = UICollectionView.CellRegistration<SettingsStateRowCell, Item> { cell, _, _ in
        cell.configure(.message(String(localized: "No words yet.")), identifier: "settings.words.empty")
    }

    private lazy var copyRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, item in
        guard let self, case .copy(let id) = item, let source = sources.first(where: { $0.id == id }) else { return }
        cell.configure(
            title: String(localized: "Copy from \(source.name)\u{2019}s Dictionary"), identifier: "settings.words.copy.\(id)"
        ) { [weak self] in
            guard let self else { return }
            Router.present(
                DictationWordsCopyViewController(store: store, serverName: source.name, phrases: source.phrases),
                presentation: .sheet.inNavigation(), from: self
            )
        }
    }

    override func prepareRegistrations() { _ = (wordRow, emptyRow, copyRow) }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .word: collectionView.dequeueConfiguredReusableCell(using: wordRow, for: indexPath, item: item)
        case .empty: collectionView.dequeueConfiguredReusableCell(using: emptyRow, for: indexPath, item: item)
        case .copy: collectionView.dequeueConfiguredReusableCell(using: copyRow, for: indexPath, item: item)
        }
    }

    override func rowActions(for item: Item) -> [ListRowAction] {
        guard case .word(let word) = item else { return [] }
        return [ListRowAction(title: String(localized: "Delete"), systemImage: IconRole.actionRemove.appleName, style: .destructive) { [weak self] done in
            self?.store.remove(word)
            done(true)
        }]
    }

    private func edit(_ word: String?) {
        Router.present(
            DictationWordEditViewController(store: store, word: word), presentation: .sheet.inNavigation(), from: self
        )
    }
}

/// Add Words (one per line, typed or pasted) or Edit Word, which also deletes it.
@MainActor
final class DictationWordEditViewController: ListScreenController<DictationWordEditViewController.Section, DictationWordEditViewController.Item> {
    enum Section: Hashable, Sendable { case text, delete }
    enum Item: Hashable, Sendable { case text, problem, delete }

    private let store: DictationWordsStore
    private let word: String?
    private(set) var text: String
    private(set) var problem: String?
    /// Counts what an add took out of the text, so the field shows it.
    private var taken = 0
    private var saveItem: UIBarButtonItem?

    init(store: DictationWordsStore, word: String?) {
        self.store = store
        self.word = word
        text = word ?? ""
        super.init(
            title: word == nil ? String(localized: "Add Words") : String(localized: "Edit Word"),
            listIdentifier: "settings.words.edit.list", scope: .device, footers: true,
            endsAtKeyboard: true, dismissesKeyboardOnDrag: true
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let cancel = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            Router.finish(self)
        })
        cancel.accessibilityIdentifier = "settings.words.edit.cancel"
        navigationItem.leftBarButtonItem = cancel
        let save = UIBarButtonItem(
            title: word == nil ? String(localized: "Add") : String(localized: "Save"),
            primaryAction: UIAction { [weak self] _ in self?.save() }
        )
        save.style = .prominent
        save.accessibilityIdentifier = "settings.words.edit.save"
        navigationItem.rightBarButtonItem = save
        saveItem = save
    }

    override func updateProperties() {
        super.updateProperties()
        saveItem?.isEnabled = !text.allSatisfy(\.isWhitespace)
    }

    override func sections() -> [ListSection<Section, Item>] {
        [ListSection(
            .text,
            footer: word == nil
                ? String(localized: "One name or term per line. Paste a list to add several.")
                : String(localized: "A name or term. Short ones work best."),
            items: [.text] + (problem == nil ? [] : [.problem])
        )] + (word == nil ? [] : [ListSection(.delete, items: [.delete])])
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .text: AnyHashable(taken)
        case .problem: AnyHashable(problem)
        case .delete: AnyHashable(0)
        }
    }

    private lazy var textRow = UICollectionView.CellRegistration<SettingsTextViewRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        let line = UIFont.preferredFont(forTextStyle: .body).lineHeight
        cell.configure(
            text: text,
            placeholder: word == nil ? String(localized: "Names or terms") : String(localized: "Name or term"),
            identifier: "settings.words.edit.text",
            accessibilityLabel: title ?? "",
            minHeight: line * (word == nil ? 5 : 1) + SettingsTextViewRowCell.verticalInsets,
            maxHeight: line * 14 + SettingsTextViewRowCell.verticalInsets,
            singleLine: word != nil,
            onChange: { [weak self] in
                self?.text = $0
                self?.problem = nil
                self?.setNeedsUpdateProperties()
            },
            onCaretMove: { _ in }
        )
        // Names are what a keyboard corrects wrongly.
        applyComposerInputTraits(to: cell.textView, autocorrectionEnabled: false)
    }

    private lazy var deleteRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, _ in
        cell.configure(
            title: String(localized: "Delete Word"), tint: .destructive, identifier: "settings.words.edit.delete"
        ) { [weak self] in
            guard let self, let word else { return }
            store.remove(word)
            Router.finish(self)
        }
    }

    override func prepareRegistrations() { _ = (textRow, deleteRow) }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .text: collectionView.dequeueConfiguredReusableCell(using: textRow, for: indexPath, item: item)
        case .delete: collectionView.dequeueConfiguredReusableCell(using: deleteRow, for: indexPath, item: item)
        case .problem: super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        guard item == .problem else { return }
        var content = content(.plain)
        content.text = problem
        content.textProperties.color = SettingsStyle.current.destructive
        content.textProperties.font = .scaled(.footnote)
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
        cell.accessibilityIdentifier = "settings.words.edit.problem"
    }

    /// Adds every line that can be added; the others stay in the field with the first reason.
    func save() {
        view.endEditing(true)
        defer { setNeedsUpdateProperties() }
        if let word {
            do {
                try store.replace(word, with: text)
            } catch {
                problem = error.message(text)
                return
            }
        } else {
            let added = store.add(lines: text)
            // One that is there already needs nothing more.
            let left = added.refused.filter { $0.why != .duplicate }
            if let first = left.first ?? (added.count < 1 ? added.refused.first : nil) {
                text = left.map(\.word).joined(separator: "\n")
                taken += 1
                problem = first.why.message(first.word)
                return
            }
        }
        Router.finish(self)
    }
}

/// The preview of Copy from a server's dictionary: what will be added, and why the rest will not.
/// Nothing is copied before Copy, and the server's lists stay as they are.
@MainActor
final class DictationWordsCopyViewController: ListScreenController<DictationWordsCopyViewController.Section, DictationWordsCopyViewController.Item> {
    enum Section: Hashable, Sendable { case new, rest }
    enum Item: Hashable, Sendable { case new(String), rest(String), nothing }

    private let store: DictationWordsStore
    private let serverName: String
    private let new: [String]
    private let rest: [(word: String, why: DictationWordsStore.Refusal)]

    init(store: DictationWordsStore, serverName: String, phrases: [String]) {
        self.store = store
        self.serverName = serverName
        let preview = store.preview(phrases)
        rest = preview.refused
        let left = Set(preview.refused.map(\.word))
        new = phrases.filter { !left.contains($0) }
        super.init(
            title: String(localized: "Copy Words"), listIdentifier: "settings.words.copy.list",
            scope: .device, headers: true, footers: true
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let cancel = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            Router.finish(self)
        })
        cancel.accessibilityIdentifier = "settings.words.copy.cancel"
        navigationItem.leftBarButtonItem = cancel
        let copy = UIBarButtonItem(title: String(localized: "Copy"), primaryAction: UIAction { [weak self] _ in self?.copyWords() })
        copy.style = .prominent
        copy.isEnabled = !new.isEmpty
        copy.accessibilityIdentifier = "settings.words.copy.confirm"
        navigationItem.rightBarButtonItem = copy
    }

    func copyWords() {
        store.add(new)
        Router.finish(self)
    }

    override func sections() -> [ListSection<Section, Item>] {
        [ListSection(
            .new,
            header: String(localized: "From \(serverName)"),
            footer: String(localized: "These join Words on this device. Nothing changes on \(serverName)."),
            items: new.isEmpty ? [.nothing] : new.map(Item.new)
        )] + (rest.isEmpty ? [] : [ListSection(
            .rest, header: String(localized: "Not Copied"), items: rest.map { .rest($0.word) }
        )])
    }

    override func inputs(of _: Item) -> AnyHashable { AnyHashable(0) }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        let style = SettingsStyle.current
        var content = content(.subtitle)
        switch item {
        case .nothing:
            content.text = String(localized: "Nothing new to copy.")
            content.textProperties.color = style.value
        case .new(let word):
            content.text = word
            cell.accessibilityIdentifier = "settings.words.copy.new"
        case .rest(let word):
            content.text = word
            content.textProperties.color = style.value
            content.secondaryText = switch rest.first(where: { $0.word == word })?.why {
            case .duplicate: String(localized: "Already in Words")
            case .tooLong: String(localized: "Too long")
            default: String(localized: "No room left")
            }
        }
        cell.contentConfiguration = content
    }
}
