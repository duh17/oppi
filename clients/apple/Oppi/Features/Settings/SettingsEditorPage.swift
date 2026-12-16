import UIKit

/// Settings > Editor: keybindings, display, indentation, typing, the
/// keyboard bar, and the file reader's bar. Values are
/// `CodeEditorPreferences.shared`, which an open editor observes, so changes
/// apply without reopening the file. Everything here is saved on this device.
final class SettingsEditorViewController: ListScreenController<SettingsEditorViewController.Section, SettingsEditorViewController.Item> {
    enum Section: Hashable, Sendable { case keyboard, display, saving, indentation, typing, reader }
    enum Item: Hashable, Sendable {
        case keybindings, keyBar, customizeKeyBar, readerBar
        case syntax, lineNumbers, currentLine, wrapText, wrapCode
        case autoSave
        case detectIndentation, indentWith, tabWidth
        case closeBrackets
    }

    private let preferences: CodeEditorPreferences
    nonisolated(unsafe) private var readerBarObserver: NSObjectProtocol?

    /// Auto-Save is declared in `SettingsCatalog` and stored on the key the
    /// editor's "…" menu writes, so this row and that menu are one setting. The
    /// store is required: a declared row cannot be drawn without one.
    init(preferences: CodeEditorPreferences = .shared, settings: SettingsStore) {
        self.preferences = preferences
        super.init(
            title: String(localized: "Editor"),
            listIdentifier: "settings.editor.list",
            scope: .device,
            settings: settings,
            headers: true,
            footers: true
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The Reader Bar row's summary follows the layout Customize writes.
        // "queue: .main" so the layout change posted from any thread runs this
        // page's main-actor work on the main thread instead of trapping.
        readerBarObserver = NotificationCenter.default.addObserver(
            forName: AppPreferences.ReaderBar.preference.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.readerBarDidChange() }
        }
    }

    deinit {
        if let readerBarObserver { NotificationCenter.default.removeObserver(readerBarObserver) }
    }

    private func readerBarDidChange() { setNeedsUpdateProperties() }

    override func sections() -> [ListSection<Section, Item>] {
        // Read every value so any change re-runs this pass.
        _ = (preferences.keybindings, preferences.showsKeyBar, preferences.keyBarKeys, preferences.highlightsSyntax)
        _ = (preferences.showsLineNumbers, preferences.highlightsCurrentLine, preferences.wrapsText, preferences.wrapsCode)
        _ = (preferences.detectsIndentation, preferences.indentsWithTabs, preferences.tabWidth, preferences.closesBrackets)
        return [
            ListSection(
                .keyboard,
                header: String(localized: "Keyboard"),
                footer: String(localized: "Vim starts in Normal mode: type commands, press i to insert, and Esc (or the esc key in the bar) to go back. ⌘ shortcuts work in both. Hold ⌘ on a hardware keyboard to see them."),
                items: [.keybindings, .keyBar] + (preferences.showsKeyBar ? [.customizeKeyBar] : [])
            ),
            ListSection(
                .display,
                header: String(localized: "Display"),
                footer: String(localized: "The editor uses your code font and size from Text."),
                items: [.syntax, .lineNumbers, .currentLine, .wrapText, .wrapCode]
            ),
            ListSection(
                .saving,
                header: String(localized: "Saving"),
                footer: SettingsCatalog.autoSave.copy.footer,
                items: [.autoSave]
            ),
            ListSection(
                .indentation,
                header: String(localized: "Indentation"),
                footer: String(localized: "With Detect From File, Tab and Return follow the tabs or spaces the file already uses."),
                items: [.detectIndentation, .indentWith, .tabWidth]
            ),
            ListSection(
                .typing,
                header: String(localized: "Typing"),
                footer: String(localized: "Typing an opening bracket or quote adds its closer, and Backspace removes an empty pair."),
                items: [.closeBrackets]
            ),
            ListSection(
                .reader,
                header: String(localized: "Reader"),
                footer: String(localized: "The buttons a file's bar shows when you read it, and their order. The rest are in its \u{2026} menu."),
                items: [.readerBar]
            ),
        ]
    }

    /// The preference values a row is drawn from.
    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .keybindings: AnyHashable(preferences.keybindings)
        case .keyBar: AnyHashable(preferences.showsKeyBar)
        case .customizeKeyBar: AnyHashable(preferences.keyBarKeys.count)
        case .readerBar: AnyHashable(AppPreferences.ReaderBar.layout())
        case .syntax: AnyHashable(preferences.highlightsSyntax)
        case .lineNumbers: AnyHashable(preferences.showsLineNumbers)
        case .currentLine: AnyHashable(preferences.highlightsCurrentLine)
        case .wrapText: AnyHashable(preferences.wrapsText)
        case .wrapCode: AnyHashable(preferences.wrapsCode)
        case .autoSave: settingInputs(SettingsCatalog.autoSave)
        case .detectIndentation: AnyHashable(preferences.detectsIndentation)
        case .indentWith: AnyHashable(preferences.indentsWithTabs)
        case .tabWidth: AnyHashable(preferences.tabWidth)
        case .closeBrackets: AnyHashable(preferences.closesBrackets)
        }
    }

    // MARK: - Cells

    private lazy var menuRow = UICollectionView.CellRegistration<SettingsMenuRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        switch item {
        case .keybindings:
            let shownKeybindings = preferences.keybindings
            cell.configure(
                title: String(localized: "Keybindings"),
                identifier: "settings.editor.keybindings.menu",
                value: shownKeybindings.label,
                menu: { [weak self] in
                    CodeEditorKeybindings.allCases.map { keybindings in
                        SettingsMenuOption(
                            title: keybindings.label,
                            selected: keybindings == shownKeybindings
                        ) { [weak self] in
                            self?.preferences.keybindings = keybindings
                        }
                    }
                }
            )
        case .indentWith:
            let indentsWithTabs = preferences.indentsWithTabs
            cell.configure(
                title: String(localized: "Indent With"),
                identifier: "settings.editor.indentWith.menu",
                value: indentsWithTabs ? String(localized: "Tabs") : String(localized: "Spaces"),
                menu: { [weak self] in
                    [
                        SettingsMenuOption(title: String(localized: "Spaces"), selected: !indentsWithTabs) { [weak self] in
                            self?.preferences.indentsWithTabs = false
                        },
                        SettingsMenuOption(title: String(localized: "Tabs"), selected: indentsWithTabs) { [weak self] in
                            self?.preferences.indentsWithTabs = true
                        },
                    ]
                }
            )
        default:
            let shownWidth = preferences.tabWidth
            cell.configure(
                title: String(localized: "Tab Width"),
                identifier: "settings.editor.tabWidth.menu",
                value: String(shownWidth),
                menu: { [weak self] in
                    CodeEditorPreferences.tabWidths.map { width in
                        SettingsMenuOption(title: String(width), selected: width == shownWidth) { [weak self] in
                            self?.preferences.tabWidth = width
                        }
                    }
                }
            )
        }
    }

    private lazy var indexRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        if item == .readerBar {
            let layout = AppPreferences.ReaderBar.layout()
            cell.configure(
                title: String(localized: "Reader Bar"),
                image: nil,
                value: String(localized: "\(layout.shown.count) of \(layout.order.count) buttons"),
                identifier: "settings.editor.readerBar"
            ) { [weak self] in
                guard let self else { return }
                Router.push(BarCustomizeViewController<ReaderBarAction, Never>(surface: .readerBar()), from: self)
            }
            return
        }
        cell.configure(
            title: String(localized: "Customize Keys"),
            image: nil,
            value: String(localized: "\(preferences.keyBarKeys.count) keys"),
            identifier: "settings.editor.keyBar.customize"
        ) { [weak self] in
            guard let self else { return }
            Router.push(SettingsEditorKeyBarViewController(preferences: preferences), from: self)
        }
    }

    override func prepareRegistrations() {
        _ = (menuRow, indexRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .keybindings, .indentWith, .tabWidth:
            collectionView.dequeueConfiguredReusableCell(using: menuRow, for: indexPath, item: item)
        case .customizeKeyBar, .readerBar:
            collectionView.dequeueConfiguredReusableCell(using: indexRow, for: indexPath, item: item)
        default:
            super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        // A declared row's switch carries the setting's id (and a recycled cell must
        // not keep the cell id a plain row gave it); every other row is the cell.
        cell.accessibilityIdentifier = item == .autoSave ? nil : "settings.editor.\(item)"
        switch item {
        case .autoSave:
            settingToggleRow(cell, SettingsCatalog.autoSave)
        case .keyBar:
            toggleRow(cell, title: String(localized: "Keyboard Bar"), isOn: preferences.showsKeyBar) { [weak self] in self?.preferences.showsKeyBar = $0 }
        case .syntax:
            toggleRow(cell, title: String(localized: "Syntax Highlighting"), isOn: preferences.highlightsSyntax) { [weak self] in self?.preferences.highlightsSyntax = $0 }
        case .lineNumbers:
            toggleRow(cell, title: String(localized: "Line Numbers"), isOn: preferences.showsLineNumbers) { [weak self] in self?.preferences.showsLineNumbers = $0 }
        case .currentLine:
            toggleRow(cell, title: String(localized: "Highlight Current Line"), isOn: preferences.highlightsCurrentLine) { [weak self] in self?.preferences.highlightsCurrentLine = $0 }
        case .wrapText, .wrapCode:
            let kind: CodeEditorWrapKind = item == .wrapText ? .text : .code
            let title = kind == .text ? String(localized: "Wrap Markdown and Text") : String(localized: "Wrap Code")
            toggleRow(cell, title: title, isOn: preferences.wrapsLines(for: kind)) { [weak self] in self?.preferences.setWrapsLines($0, for: kind) }
        case .detectIndentation:
            toggleRow(cell, title: String(localized: "Detect From File"), isOn: preferences.detectsIndentation) { [weak self] in self?.preferences.detectsIndentation = $0 }
        case .closeBrackets:
            toggleRow(cell, title: String(localized: "Close Brackets and Quotes"), isOn: preferences.closesBrackets) { [weak self] in self?.preferences.closesBrackets = $0 }
        case .keybindings, .customizeKeyBar, .readerBar, .indentWith, .tabWidth:
            break
        }
    }
}

/// Choose and order the keyboard bar's keys. Shown keys reorder with their
/// handles and leave with the remove control; More Keys adds one.
final class SettingsEditorKeyBarViewController: ListScreenController<SettingsEditorKeyBarViewController.Section, String> {
    enum Section: Hashable, Sendable { case shown, more }

    private let preferences: CodeEditorPreferences

    init(preferences: CodeEditorPreferences) {
        self.preferences = preferences
        super.init(
            title: String(localized: "Keyboard Bar"),
            listIdentifier: "settings.editor.keyBar.list",
            scope: .device,
            headers: true
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        collectionView.isEditing = true
        let reset = UIBarButtonItem(title: String(localized: "Reset"), primaryAction: UIAction { [weak self] _ in
            self?.preferences.resetKeyBar()
        })
        reset.accessibilityIdentifier = "settings.editor.keyBar.reset"
        navigationItem.rightBarButtonItem = reset
        dataSource?.reorderingHandlers.canReorderItem = { [weak self] slot in
            guard let id = slot.pageItem else { return false }
            return self?.preferences.keyBarKeys.contains { $0.id == id } ?? false
        }
        dataSource?.reorderingHandlers.didReorder = { [weak self] transaction in
            self?.preferences.keyBarKeys = transaction.finalSnapshot.itemIdentifiers(inSection: .shown)
                .compactMap(\.pageItem)
                .compactMap(CodeEditorBarKey.init(id:))
        }
    }

    override func sections() -> [ListSection<Section, String>] {
        let shown = preferences.keyBarKeys
        return [
            ListSection(.shown, header: String(localized: "In the Bar"), items: shown.map(\.id)),
            ListSection(
                .more,
                header: String(localized: "More Keys"),
                items: CodeEditorBarKey.catalog.filter { !shown.contains($0) }.map(\.id)
            ),
        ]
    }

    /// Whether the key is in the bar decides its accessories.
    override func inputs(of id: String) -> AnyHashable {
        AnyHashable(preferences.keyBarKeys.contains { $0.id == id })
    }

    override func configure(_ cell: UICollectionViewListCell, item id: String) {
        guard let key = CodeEditorBarKey(id: id) else { return }
        var content = content(.plain)
        content.text = key.label
        if let systemImage = key.systemImage {
            content.image = UIImage(systemName: systemImage)
        } else if case .symbol = key {
            content.text = key.title
        } else {
            content.secondaryText = key.title
        }
        cell.contentConfiguration = content
        cell.accessibilityIdentifier = "settings.editor.keyBar.\(id)"
        let shown = preferences.keyBarKeys.contains(key)
        cell.accessories = shown
            ? [.delete(displayed: .always) { [weak self] in self?.remove(key) }, .reorder(displayed: .always)]
            : [.insert(displayed: .always) { [weak self] in self?.add(key) }]
    }

    private func remove(_ key: CodeEditorBarKey) {
        preferences.keyBarKeys.removeAll { $0 == key }
    }

    private func add(_ key: CodeEditorBarKey) {
        guard !preferences.keyBarKeys.contains(key) else { return }
        preferences.keyBarKeys.append(key)
    }
}
