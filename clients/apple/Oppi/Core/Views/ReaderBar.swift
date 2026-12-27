import UIKit

/// A button a file reader's bar can show, or offer in its … menu when it is
/// turned off. The cases read in the default order, leading to trailing (top
/// to bottom on the side rail).
enum ReaderBarAction: String, CaseIterable, Identifiable, BarLayoutAction {
    case edit
    case find
    case outline
    case copy
    case share
    /// Source and rendered views of the same file (Markdown, a table, HTML).
    case sourceToggle
    /// Text size, wrapping, and spacing.
    case viewingOptions
    /// The file before and after this one in the list it was opened from.
    case previousFile
    case nextFile
    /// Floating controls that join the bar on the side rail only.
    case annotate
    case stash

    /// Every button the reader drew before the bar was customizable, so nothing
    /// disappears from it on upgrade.
    static let defaultShown = Set(allCases)
    /// A button a later version adds waits in the … menu of a layout saved
    /// before it.
    static let unseen = BarLayoutUnseenRule.appendHidden

    var id: String { rawValue }

    @MainActor var label: String {
        switch self {
        case .edit: String(localized: "Edit File")
        case .find: String(localized: "Find")
        case .outline: String(localized: "Outline")
        case .copy: String(localized: "Copy")
        case .share: String(localized: "Share")
        case .sourceToggle: String(localized: "Source or Preview")
        case .viewingOptions: String(localized: "Viewing Options")
        case .previousFile: String(localized: "Previous File")
        case .nextFile: String(localized: "Next File")
        case .annotate: PaperMarkupCanvasSession.AnnotateAction.title
        case .stash: FullScreenReviewCommentStashControl.accessibilityLabel
        }
    }

    @MainActor var systemImage: String {
        switch self {
        case .edit: "pencil"
        case .find: "magnifyingglass"
        case .outline: "list.bullet.indent"
        case .copy: "doc.on.doc"
        case .share: "square.and.arrow.up"
        case .sourceToggle: "curlybraces"
        case .viewingOptions: FullScreenViewingOptionsSymbols.readerModeIconName
        case .previousFile: "chevron.left"
        case .nextFile: "chevron.right"
        case .annotate: PaperMarkupCanvasSession.AnnotateAction.systemImage
        case .stash: FullScreenReviewCommentStashControl.systemImage
        }
    }

    /// The … menu item's identifier while the button is turned off.
    var menuIdentifier: String { "fileViewer.menu.\(rawValue)" }
}

extension ReaderBarAction {
    /// The actions a reader showing `content` can offer, whatever the person's
    /// layout turns on: `ReaderBar` draws these, its … menu holds their
    /// turned-off rows, and Customize lists what the bar offers, these among
    /// them. The one place that says which reader actions a kind of content
    /// has, exhaustive with no `default`, so a new `FullScreenCodeContent` case
    /// has to answer here.
    ///
    /// `hasOutline` comes from the installed body (`ReaderBody`): a Markdown
    /// file lists an Outline once it finds headings, and a Markdown tool
    /// output, which has no file behind it, has none. `supportsFind` says the
    /// body carries content the system find bar searches (`findableContent`),
    /// whatever kind it is.
    /// Edit, Previous and Next File, and the side rail's Annotate and Staged
    /// Comments are not here: the screen that hosts the reader offers those for
    /// the file it shows.
    @MainActor
    static func available(
        in content: FullScreenCodeContent,
        hasOutline: Bool,
        supportsFind: Bool
    ) -> Set<Self> {
        var actions = contentActions(in: content, hasOutline: hasOutline)
        if supportsFind { actions.insert(.find) }
        return actions
    }

    @MainActor
    private static func contentActions(in content: FullScreenCodeContent, hasOutline: Bool) -> Set<Self> {
        switch content {
        case .markdown, .orgMode:
            var actions: Set<Self> = [.copy, .share, .sourceToggle, .viewingOptions]
            if hasOutline { actions.insert(.outline) }
            return actions
        case .code:
            // A file too large to highlight opens as its plain text, with a way
            // to highlight it anyway.
            return content.opensPlain
                ? [.copy, .share, .sourceToggle, .viewingOptions]
                : [.copy, .share, .viewingOptions]
        case .html, .latex:
            return [.copy, .share, .sourceToggle, .viewingOptions]
        case .diff(let document):
            // Only a diff of an HTML file has a rendered view to switch to.
            return FullScreenCodeContent.isHTMLFilePath(document.filePath)
                ? [.copy, .share, .sourceToggle, .viewingOptions]
                : [.copy, .share, .viewingOptions]
        case .terminal:
            return [.copy, .share, .viewingOptions]
        case .document(let family):
            // A map ignores reader preferences, so it has no Viewing Options;
            // a binary format (FIT) has no text source to toggle or copy.
            var actions: Set<Self> = [.share]
            if !family.isBinary {
                actions.insert(.copy)
                actions.insert(.sourceToggle)
            }
            if family.readerFamily != nil {
                actions.insert(.viewingOptions)
            }
            return actions
        case .mermaid, .vegaLite:
            // A rendered diagram or chart ignores reader preferences too.
            return [.copy, .share, .sourceToggle]
        case .book:
            // A book's Share sends its archive, which only the viewer that read
            // it holds.
            return [.copy, .viewingOptions]
        case .plainText, .thinking, .graphviz, .markdownTable, .notebook:
            return [.copy, .share, .viewingOptions]
        case .liveSource(let trace, _):
            return contentActions(in: trace.snapshot.readerContent, hasOutline: hasOutline)
        }
    }

    /// The actions a reader shows while it shows `shown` of `file`: what the
    /// view on screen offers (the file itself, or its Source), plus the source
    /// toggle, which belongs to the file — showing Source must never drop the
    /// button that goes back.
    @MainActor
    static func available(
        showing shown: FullScreenCodeContent,
        of file: FullScreenCodeContent,
        hasOutline: Bool,
        supportsFind: Bool
    ) -> Set<Self> {
        var actions = available(in: shown, hasOutline: hasOutline, supportsFind: supportsFind)
        if available(in: file, hasOutline: false, supportsFind: false).contains(.sourceToggle) {
            actions.insert(.sourceToggle)
        }
        return actions
    }
}

typealias ReaderBarLayout = BarLayout<ReaderBarAction>

/// What a file reader offers in its bar now, and the person's Reader Bar
/// layout over it: the one owner for a reader's trailing items and its … menu,
/// whichever bar shows them (the reader's own, or the screen that embeds the
/// viewer).
///
/// The … is the system's overflow menu (`additionalOverflowItems`), never a
/// second one of ours: it holds the turned-off buttons, the document's own
/// actions (Edit with Session), and Edit, which customizes the bar, and UIKit
/// adds whatever a narrow bar crowds out. A bar short enough to crowd nothing
/// out, offering nothing but Edit, draws Edit itself (`drawsCustomizeItem`):
/// the … would open one word in a menu as wide as the bar. While the editor is
/// open its status, Preview, and Done own the bar instead.
@MainActor
final class ReaderBar {
    /// Each offered action's buttons, leading to trailing. Most actions are
    /// one button; the editor's controls are several.
    private(set) var offers: [ReaderBarAction: [UIBarButtonItem]] = [:]
    /// Menu items of the document's own (Edit with Session).
    private(set) var documentActions: [UIMenuElement] = []
    /// Presents the Customize screen (`Edit` in the … menu).
    weak var presenter: UIViewController?
    /// Runs when the person changes the layout (in Customize, here or in
    /// another window), so the owner lays its bar out again.
    var onLayoutChange: (() -> Void)?
    /// Whether the bar offers Edit, to choose its buttons. A picture has none of a reader's to choose from.
    var offersCustomize = true

    private let defaults: UserDefaults
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        observer = NotificationCenter.default.addObserver(
            forName: AppPreferences.ReaderBar.preference.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onLayoutChange?() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    var layout: ReaderBarLayout { AppPreferences.ReaderBar.layout(in: defaults) }

    /// Replaces what the reader offers. Returns whether anything changed, so a
    /// caller reassigns its bar only then.
    @discardableResult
    func update(offers next: [ReaderBarAction: [UIBarButtonItem]], documentActions nextActions: [UIMenuElement]) -> Bool {
        let same = next.count == offers.count && next.allSatisfy { action, items in
            offers[action].map { $0.elementsEqual(items, by: ===) } ?? false
        } && nextActions.elementsEqual(documentActions, by: ===)
        guard !same else { return false }
        offers = next
        documentActions = nextActions
        return true
    }

    /// The shown actions' buttons in `rightBarButtonItems` order: the first is
    /// the trailing-most.
    ///
    /// A bar too narrow for all of them crowds the rest into the system's …
    /// from the end of the person's order: each button's visibility priority
    /// falls from standard with its place, so the first stays longest and
    /// Back or Close (high) outlasts them all on the Duo's shared rail. Every
    /// button is titled with an icon, so UIKit's crowded-out rows read like
    /// the turned-off ones (`menuElement`), and none is a text button, which
    /// would split the bar into two glass groups.
    var trailingItems: [UIBarButtonItem] {
        var items = layout.bar(available: Set(offers.keys)).flatMap { offers[$0] ?? [] }
        if drawsCustomizeItem { items.append(customizeItem) }
        if #available(iOS 27.0, *) {
            let first = UIBarButtonItemVisibilityPriority.standard.rawValue
            for (place, item) in items.enumerated() {
                item.visibilityPriority = UIBarButtonItemVisibilityPriority(rawValue: first - place)
            }
        }
        return items.reversed()
    }

    /// Whether the bar draws Edit itself instead of offering it in a … menu
    /// that would hold nothing else.
    ///
    /// UIKit gives a menu one width whatever it holds — 250 pt on an iPhone for
    /// a one-row menu and a five-row one alike, and `.small`, a palette, and an
    /// inline group all measure the same — so a menu whose only row is the word
    /// "Edit" is a wide empty pill, and nothing in `UIMenu` asks for less. The
    /// bar takes Edit in the …'s place when nothing is turned off, the document
    /// has no actions of its own, and the bar is short enough that UIKit crowds
    /// no button into the …: then there is nothing to overflow, and the entry is
    /// one tap instead of two. A fuller bar keeps its … — that is where the
    /// buttons it crowds out go (`trailingItems`).
    var drawsCustomizeItem: Bool {
        offersCustomize && !offers.isEmpty && holdsNothingButCustomize && buttonsDrawn <= Self.mostButtonsBesideEdit
    }

    /// The … menu's rows would be Edit alone: nothing turned off, and no
    /// document actions to offer under them.
    private var holdsNothingButCustomize: Bool {
        layout.menu(available: Set(offers.keys)).isEmpty && documentActions.isEmpty
    }

    /// The buttons the bar draws now, counting an action that stands for
    /// several (the side rail's Annotate, a Staged Comments count).
    private var buttonsDrawn: Int {
        layout.bar(available: Set(offers.keys)).reduce(0) { $0 + (offers[$1]?.count ?? 0) }
    }

    /// Four buttons beside Edit's: a reader's bar on an iPhone holds five slots,
    /// the four buttons a Markdown file draws and the … the rest crowd into, so a
    /// bar drawing four trades the …'s slot for Edit's without crowding anything
    /// out. A longer bar keeps its ….
    private static let mostButtonsBesideEdit = 4

    /// Edit as a button, for the bars that draw it (`drawsCustomizeItem`), at
    /// the trailing edge where the … was. One item for every redraw, so a bar
    /// reassigns its items only when they change, and the identifier the … row
    /// has, so a caller that knows the entry finds it either way.
    ///
    /// It keeps the entry's own word, "Edit", because the reader's pencil is the
    /// bar's "Edit File" (`DocumentEditLabels.editFile`): one button edits the
    /// file, the other edits what the bar offers, and neither is the other's
    /// twin by title.
    private lazy var customizeItem: UIBarButtonItem = {
        let item = UIBarButtonItem(
            image: UIImage(systemName: BarCustomizeEntry.systemImage),
            primaryAction: UIAction { [weak self] _ in self?.customize() }
        )
        item.title = BarCustomizeEntry.title
        item.accessibilityIdentifier = "fileViewer.menu.customize"
        return item
    }()

    /// The … menu, built once: what it lists is read when it opens, so a
    /// redraw never replaces a menu someone is holding. Nil while the bar
    /// draws Edit instead (`drawsCustomizeItem`).
    var overflow: UIDeferredMenuElement? {
        drawsCustomizeItem || (!offersCustomize && holdsNothingButCustomize) ? nil : overflowMenu
    }

    private lazy var overflowMenu = makeOverflow()

    /// The actions this bar can offer here, turned on or off: the content's
    /// (`ReaderBarAction.available`), the host's (Edit, the adjacent files...),
    /// and the rail's. Customize lists these, so a switch it shows always moves
    /// a button that exists.
    var listed: Set<ReaderBarAction> { Set(offers.keys) }

    private func makeOverflow() -> UIDeferredMenuElement {
        UIDeferredMenuElement.uncached { [weak self] completion in
            // The menu asks on the main thread.
            MainActor.assumeIsolated { completion(self?.overflowElements() ?? []) }
        }
    }

    func overflowElements() -> [UIMenuElement] {
        var sections: [UIMenuElement] = []
        let hidden = layout.menu(available: Set(offers.keys)).compactMap { action -> UIMenuElement? in
            guard let item = offers[action]?.first else { return nil }
            return Self.menuElement(for: action, item: item)
        }
        if !hidden.isEmpty { sections.append(UIMenu(options: .displayInline, children: hidden)) }
        if !documentActions.isEmpty { sections.append(UIMenu(options: .displayInline, children: documentActions)) }
        // Edit has its own button on a bar that draws it (`drawsCustomizeItem`).
        if offersCustomize, !drawsCustomizeItem {
            sections.append(BarCustomizeEntry.item(identifier: "fileViewer.menu.customize") { [weak self] in
                self?.customize()
            })
        }
        return sections
    }

    private func customize() {
        guard let presenter else { return }
        BarCustomizeViewController<ReaderBarAction, Never>(surface: .readerBar(defaults: defaults, listed: listed))
            .presentSheet(from: presenter)
    }

    /// A turned-off button as a menu item that does what the button does: the
    /// row it shows when the bar crowds it into the … (`menuRepresentation`:
    /// Share, Outline, the source toggle), else its own menu (a table's Copy)
    /// as a submenu, else its action.
    private static func menuElement(for action: ReaderBarAction, item: UIBarButtonItem) -> UIMenuElement {
        if let representation = item.menuRepresentation { return representation }
        let image = UIImage(systemName: action.systemImage)
        if item.primaryAction == nil, item.action == nil, let menu = item.menu {
            let submenu = UIMenu(title: action.label, image: image, children: menu.children)
            submenu.accessibilityIdentifier = action.menuIdentifier
            return submenu
        }
        let element = UIAction(title: action.label, image: image, attributes: item.isEnabled ? [] : .disabled) { _ in
            if let primary = item.primaryAction {
                primary.performWithSender(item, target: nil)
            } else if let selector = item.action {
                UIApplication.shared.sendAction(selector, to: item.target, from: item, for: nil)
            }
        }
        element.accessibilityIdentifier = action.menuIdentifier
        return element
    }
}

extension BarSurface where Action == ReaderBarAction {
    /// Customize for a file reader's bar: Settings → Editor → Reader Bar, and
    /// the reader's … menu. `listed` is what the bar that opens it can offer
    /// (`ReaderBar.listed`); Settings names none, so its page lists every
    /// action, and the saved layout keeps the toggle of a row left out here.
    static func readerBar(defaults: UserDefaults = .standard, listed: Set<ReaderBarAction>? = nil) -> Self {
        BarSurface(
            title: BarCustomizeEntry.title,
            footer: String(localized: "A button turned off moves into the \u{2026} menu. A button shows only where the file offers it: Outline for a file with headings, Source or Preview for a file with both, Previous File and Next File for a file opened from a list. Annotate and Staged Comments join the bar on a side toolbar; elsewhere they float over the page. While you edit, the editor's controls take the bar."),
            identifierPrefix: "settings.reader.bar",
            preference: AppPreferences.ReaderBar.preference,
            defaults: defaults,
            isListed: { listed?.contains($0) ?? true },
            row: { Row(title: $0.label, image: UIImage(systemName: $0.systemImage, withConfiguration: UIImage.SymbolConfiguration(textStyle: .body))) }
        )
    }
}
