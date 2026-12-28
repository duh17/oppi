import Observation
import UIKit

/// An action on a list row, offered both as the row's trailing swipe and in its
/// context menu. `handler` reports whether it acted, as a swipe's completion does.
struct ListRowAction {
    enum Style {
        case normal
        /// Red in the swipe and the menu. An action that asks first still has
        /// this style: the confirmation is its handler's.
        case destructive
    }

    var title: String
    /// Nil draws the title alone.
    var systemImage: String?
    var style = Style.normal
    /// The swipe button's color; nil takes the style's.
    var tint: UIColor?
    var accessibilityLabel: String?
    /// A long swipe runs the first action unless it asks first.
    var performsWithFullSwipe = true
    var handler: @MainActor (_ completion: @escaping (Bool) -> Void) -> Void

    @MainActor
    var contextualAction: UIContextualAction {
        // A destructive swipe with its own color keeps the normal style, which
        // does not animate the row away before the confirmation.
        let action = UIContextualAction(
            style: style == .destructive && tint == nil ? .destructive : .normal,
            title: title
        ) { _, _, completion in
            // UIKit calls this on the main thread.
            nonisolated(unsafe) let completion = completion
            MainActor.assumeIsolated { handler(completion) }
        }
        action.image = systemImage.flatMap { UIImage(systemName: $0) }
        action.backgroundColor = tint
        action.accessibilityLabel = accessibilityLabel
        return action
    }

    @MainActor
    var menuAction: UIAction {
        let action = UIAction(
            title: title,
            image: systemImage.flatMap { UIImage(systemName: $0) },
            attributes: style == .destructive ? .destructive : []
        ) { _ in handler { _ in } }
        return action
    }
}

/// One section of a list screen: its rows, and the header and footer text the
/// section shows. A page returns these from `sections()` and the base list owns
/// the snapshot, the headings, and the redraw.
///
/// `scope` is where the section's settings are kept, when that differs from the
/// page's own scope. The base puts one sentence about it in front of the
/// footer, so a page that mixes scopes says which rows are which.
struct ListSection<Section: Hashable & Sendable, Item: Hashable & Sendable> {
    var id: Section
    var header: String?
    var footer: String?
    var footerLink: ListFooterLink?
    var scope: SettingsScope?
    var items: [Item]
    /// The list's own state where the section's rows would be: loading, empty,
    /// nothing matched, or failed with one Retry. The base draws it as the
    /// section's first row, from `LoadState` (`SettingsStateRowCell`'s shape),
    /// so a section whose only row is the state shows what the whole screen
    /// used to: the same words, and `identifier` on its text or its Retry.
    var state: ListStateRow?
    /// A fold: the header is one button that shows or hides the rows, with a
    /// chevron at its trailing edge, as a system sidebar's section has. The
    /// page keeps the state and leaves the rows out while folded.
    var fold: ListFold?

    init(
        _ id: Section,
        header: String? = nil,
        footer: String? = nil,
        footerLink: ListFooterLink? = nil,
        scope: SettingsScope? = nil,
        items: [Item],
        state: ListStateRow? = nil,
        fold: ListFold? = nil
    ) {
        self.id = id
        self.header = header
        self.footer = footer
        self.footerLink = footerLink
        self.scope = scope
        self.items = items
        self.state = state
        self.fold = fold
    }
}

/// A section header that folds its rows: whether it is folded now, the
/// identifier the header button carries, and what a tap does.
struct ListFold {
    var isFolded: Bool
    /// `app.buttons[identifier]`: the header.
    var identifier: String
    var toggle: @MainActor () -> Void
}

/// A section header, which a fold (`ListSection.fold`) makes one button: a
/// tap anywhere on it, or VoiceOver's activation, runs the fold's toggle.
final class ListHeaderCell: UICollectionViewListCell {
    /// The fold chevron's glyph, which a holding surface's control beside it on the header line
    /// (`ListScreenController.topTrailingControls`) takes too, so the two stand at one size.
    static let symbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote, scale: .medium)
        .applying(UIImage.SymbolConfiguration(weight: .semibold))

    /// What opens or closes a fold, as it stands.
    static func chevron(isFolded: Bool) -> UIImage? { UIImage(systemName: isFolded ? "chevron.right" : "chevron.down") }

    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(toggle))

    /// The header's fold; nil leaves it a plain heading.
    var fold: ListFold? {
        didSet {
            tap.isEnabled = fold != nil
            isAccessibilityElement = fold != nil && hostControls.isEmpty
            accessibilityIdentifier = fold?.identifier
            accessibilityTraits = fold == nil ? [] : [.header, .button]
            accessibilityValue = fold.map { $0.isFolded ? String(localized: "Collapsed") : String(localized: "Expanded") }
        }
    }

    /// The holding surface's controls on this header line (`ListScreenController.topTrailingControls`).
    /// A folding header with them is no longer one element: its fold and each control are their own.
    var hostControls: [UIView] = [] {
        didSet { isAccessibilityElement = fold != nil && hostControls.isEmpty }
    }

    override var accessibilityElements: [Any]? {
        get {
            guard fold != nil, !hostControls.isEmpty else { return super.accessibilityElements }
            return [FoldElement(header: self)] + hostControls
        }
        set { super.accessibilityElements = newValue }
    }

    /// The fold as its own element beside the host's controls: activating it folds.
    private final class FoldElement: UIAccessibilityElement {
        private weak var header: ListHeaderCell?

        init(header: ListHeaderCell) {
            self.header = header
            super.init(accessibilityContainer: header)
            accessibilityFrameInContainerSpace = header.bounds
            accessibilityIdentifier = header.accessibilityIdentifier
            accessibilityLabel = header.accessibilityLabel
            accessibilityValue = header.accessibilityValue
            accessibilityTraits = header.accessibilityTraits
        }

        override func accessibilityActivate() -> Bool { header?.accessibilityActivate() ?? false }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        addGestureRecognizer(tap)
        tap.isEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func toggle() { fold?.toggle() }

    override func accessibilityActivate() -> Bool {
        guard let fold else { return false }
        fold.toggle()
        return true
    }
}

/// A header's place for the holding surface's controls (`ListScreenController.topTrailingControls`),
/// as its trailing accessory, with the header's fold chevron right before them: the two end the
/// line together, centred on one another. A cell owns its accessories' views: a header that drops
/// one puts it back in itself to animate it away, even after another header took it. With the
/// controls themselves as the accessory, two headers took them from each other (five times for
/// one new first section), and each move had the list measure its headers again. Each header
/// that holds them gets a slot of its own, so only configuring a header moves the controls.
private final class HostControlsSlot: UIStackView {
    private let chevron = UIImageView()

    init() {
        super.init(frame: .zero)
        axis = .horizontal
        alignment = .center
        spacing = 14
        chevron.preferredSymbolConfiguration = ListHeaderCell.symbolConfiguration
        chevron.isHidden = true
        addArrangedSubview(chevron)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Shows the fold's chevron, `folded` or open, in `color`; nil shows none.
    func showFold(_ folded: Bool?, color: UIColor) {
        chevron.isHidden = folded == nil
        guard let folded else { return }
        chevron.image = UIImage(systemName: folded ? "chevron.right" : "chevron.down")
        chevron.tintColor = color
    }

    /// Puts `controls` in this slot, after the chevron, out of the slot that held them before.
    func hold(_ controls: UIView) {
        guard controls.superview !== self else { return }
        addArrangedSubview(controls)
    }
}

/// A section's state row: the list's own state (`LoadState`, the type every
/// screen's whole-screen state is) and the identifier that finds it.
struct ListStateRow {
    var state: LoadState
    /// `app.staticTexts[identifier]`, or `app.buttons[identifier]` when the
    /// state has a Retry. One per page: two sections cannot share a row.
    var identifier: String
}

/// A page's failed load: the words that title its failure (“Couldn't Load Agent”,
/// or its own sentence when only it can say why), and the request's reason under
/// them, which a load that could not run does not have.
struct LoadFailureReport: Equatable {
    var title: String
    var reason: String?
    /// The load could not run because the page's connection has no API client.
    /// The base keeps these words in step with the connection and reloads the
    /// page by itself once a client is installed again; see
    /// `ListScreenController.loadConnection()`.
    var waitsForConnection = false
}

/// The cell a page draws its rows in. `.card` is the kit's theme-card row
/// (`SidebarListCell`, filled by `configureCard(_:item:)`); `.plain` is a plain
/// list cell, filled by `configure(_:item:)`.
enum ListRowStyle {
    case plain
    case card
}

/// Why a page's load could not run, in the words its failure row shows ("Server is
/// offline"). A page throws one from `load()` when its server is not there yet;
/// anything else it throws is the request's own error.
struct LoadFailure: LocalizedError, Equatable {
    var message: String
    /// The page has no API client, not a request that failed: the base reloads it
    /// when the connection has one again.
    var waitsForConnection = false

    init(_ message: String, waitsForConnection: Bool = false) {
        self.message = message
        self.waitsForConnection = waitsForConnection
    }

    /// The page's connection has no client: a rebuild or a reconnect is under way,
    /// or it has no route at all. `ListScreenController.requireAPIClient()` throws
    /// this, and `ListScreenController` reloads the page when a client arrives.
    static func noConnection(_ availability: ConnectionAvailability) -> Self {
        Self(availability.unavailableTitle, waitsForConnection: true)
    }

    @MainActor
    static func noConnection(_ connection: ServerConnection?) -> Self {
        Self(connection?.noClientTitle ?? ConnectionAvailability.offline.unavailableTitle, waitsForConnection: true)
    }

    var errorDescription: String? { message }
}

/// A row of the list: one of the page's items, or the base's own state row for
/// a section that declared one. The state is not an `Item` because a page has
/// no case for it and no cell to fill: the base draws it from `LoadState`.
/// A page that reorders or finds a row (`dataSource`) reads its own out with
/// `pageItem`.
enum ListSlot<Section: Hashable & Sendable, Item: Hashable & Sendable>: Hashable {
    case item(Item)
    case state(Section)

    /// The page's row, when this slot is one; nil for a state row.
    var pageItem: Item? {
        if case .item(let item) = self { return item }
        return nil
    }
}

/// The base of a list screen: a themed inset-grouped list with section headers
/// and footers, rows redrawn only when their inputs change, and the page's load
/// — one task, cancelled when the page leaves or its subject changes. The
/// list's own background is clear, so the theme's `bg` shows behind the cards.
///
/// A page subclasses it, names its `Section` and `Item` types, says its scope
/// (where the page's settings are kept, if it has settings), and overrides:
/// - `sections()`: the sections and rows now. It runs inside
///   `updateProperties()`, so every `@Observable` store it reads re-runs the
///   page when it changes. Preferences that are not observable call
///   `setNeedsUpdateProperties()` after writing; `viewWillAppear` does the
///   same when the page comes back from a pushed page.
/// - `showsHeader(for:)`: which sections show a header. A page whose sections
///   carry headings only on some (a catalog's groups) narrows the `headers:`
///   it was built with.
/// - `layoutSection(for:environment:)`: the layout of the sections the page
///   draws as something other than a list of rows (a grid); the kit's list
///   section is the default for every other one.
/// - `loadPolicy`, `loadSubject()`, `load()` and `subjectDidChange()`: what the
///   page loads, when, and what it is for. One task: started on appearance (per
///   the policy), on pull to refresh, on a subject change, and on
///   `setNeedsLoad()`; cancelled when the page leaves; a cancelled load is never
///   a failure. `loadTrigger` says which of those started it, so a page re-reads
///   a store it shares only when somebody asked — capture it (`let force =
///   loadTrigger == .ask`) before the first `await`: a pull that arrives while
///   the load runs replaces the task, and reads the trigger for itself. `loadTrigger` says whether the load running now was the page
///   appearing or an ask for it (a pull, a Retry), for a page whose store caches
///   its own read. `isLoading` and `loadFailure` are what the rows read.
/// - `animatesUpdates`: whether a snapshot change animates its rows.
/// - `stateSection()` with `emptyState()`, `hasContent()`, `loadingCaption()`
///   and `failureTitle()`: the list's one state row (the compact loading row, a
///   failure titled by the page with the request's reason under it and one Retry,
///   the page's empty state), which the base writes and draws. A store-backed
///   page builds the row with `stateRow(hasContent:isLoading:failure:)`;
///   `ListSection.state` remains for a section that states itself on its own.
/// - `wholeScreenState()`: the same state for a page with no rows at all, drawn
///   over the whole screen.
/// - `inputs(of:)`: the values a row is drawn from. Only rows whose inputs
///   changed are reconfigured; the default differs every pass, so a row a page
///   does not key cannot go stale. A row that holds an open menu, a switch in
///   flight, or text is keyed by what it draws. The theme is added for every row.
/// - `configure(_:item:)`: a plain list cell (`content(_:)` fills its title in
///   the theme's title color, `toggleRow` makes a switch row);
///   `configureCard(_:item:)` with `rowStyle` `.card` for the kit's theme-card
///   rows; or `dequeue(_:at:)` for pages with their own cell classes: the
///   kit's `SettingsIndexRowCell`, `SettingsMenuRowCell`,
///   `SettingsActionRowCell`, and `SettingsStateRowCell`.
/// - `isSelectable(_:)` and `select(_:)`: the rows that act when tapped. A
///   selectable row carries the button trait, and VoiceOver activation runs the
///   same `select(_:)`.
/// - `copyText(of:)`: the text a long press on an info row copies.
/// - `trailingSwipeActions(for:)`, `decorate(header:section:)`,
///   `decorate(footer:section:)`: swipe actions, and an icon or tone on a
///   section heading.
/// - `loadConnection()`: the connection the page loads through. Its load takes
///   the client with `requireAPIClient()`, which throws `noConnectionFailure()`
///   when the connection has none: a route rebuild says it is reconnecting, a
///   connection that gave up says the server is offline, and either way the base
///   reloads the page by itself — once, on the pass that can act on a client
///   arriving — so a page caught mid-rebuild heals without a pull or a Retry. A
///   page covered while that happens loads when it appears again instead.
///
/// A page keeps its own data, except for the settings it declares in
/// `SettingsCatalog`: those are read and written through its `settings` store
/// by `settingToggleRow` and `settingChoiceRow` (`SettingsDeclaredRows.swift`),
/// which draw their state, scope, and failures from the declaration.
@MainActor
class ListScreenController<Section: Hashable & Sendable, Item: Hashable & Sendable>: UIViewController, UICollectionViewDelegate {
    private(set) lazy var collectionView: UICollectionView = {
        // One section at a time: the page says which show a header. Everything
        // else is the kit's list, so the theme's `bg` shows behind the cards.
        let layout = ListScreenLayout { [weak self] index, environment in
            // A section the page lays out itself (a grid) keeps its own shape; every
            // other section is the kit's list of rows.
            if let section = self?.dataSource?.sectionIdentifier(for: index),
               let pageSection = self?.layoutSection(for: section, environment: environment) {
                return pageSection
            }
            var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            config.backgroundColor = .clear
            let section = self?.dataSource?.sectionIdentifier(for: index)
            // The first section with rows always has a header line while a holding surface puts
            // its controls there (`topTrailingControls`).
            let headers = (index == self?.controlsSection())
                || (section.map { self?.showsHeader(for: $0) ?? false } ?? self?.showsHeaders ?? false)
            config.headerMode = headers ? .supplementary : .none
            config.footerMode = self?.showsFooters == true ? .supplementary : .none
            config.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
                guard let item = self?.pageItem(at: indexPath) else { return nil }
                return self?.trailingSwipeActions(for: item)
            }
            return NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
        }
        return UICollectionView(frame: .zero, collectionViewLayout: layout)
    }()
    private(set) var dataSource: UICollectionViewDiffableDataSource<Section, ListSlot<Section, Item>>?
    /// Whether the page is on screen: set when it appears and leaves. A page
    /// asks this before reacting to something that changed while it was covered.
    private(set) var isShowing = false
    /// The page's load: one task, cancelled on leave and before another starts.
    private var loadTask: Task<Void, Never>?
    /// The subject of the last load (a page's subject can be nil) and whether it
    /// was ever taken; compared on every pass.
    private var loadedSubject: AnyHashable?
    private var hasLoadedSubject = false
    /// Whether a load succeeded here: a page that loads once keeps it.
    private var hasLoadedOnce = false
    /// Why the load running now was started: the page appearing, or something
    /// asking for it (a pull to refresh, a Retry, `setNeedsLoad()`). Set before
    /// `load()` runs, so a page whose store caches its own read forces it only
    /// for an ask.
    private(set) var loadTrigger: LoadTrigger = .appearance
    /// Whether the page is loading its content now.
    private(set) var isLoading = false {
        didSet { if isLoading != oldValue { setNeedsUpdateProperties() } }
    }
    /// Why the page's last load failed. A load that succeeds clears it; a load
    /// the page cancelled never sets it.
    private(set) var loadFailure: LoadFailureReport? {
        didSet { if loadFailure != oldValue { setNeedsUpdateProperties() } }
    }
    /// The connection's readiness as the last pass read it: a page reloads on the
    /// pass that sees a client arrive, not on every one after it.
    private var hadLoadAPIClient: Bool?
    /// A client arrived on a pass that could not reload the page (a load was in
    /// flight, the page was covered). Held until a pass acts on it, so a pass that
    /// skips cannot spend the recovery: a load in flight is the page's own answer
    /// to it, and a covered page answers it when it appears.
    private var pendingConnectionRecovery = false
    /// The list's pull to refresh, for a page that loads. Only the base touches
    /// it: it starts the page's load and ends when that load settles.
    private lazy var pullToRefreshControl = UIRefreshControl()
    /// A load finished while the person's finger was still dragging the list: end the
    /// spinner when they lift, so UIRefreshControl does not reset mid-drag and re-fire.
    private var pendingEndRefreshing = false
    /// Where the page's settings are kept; `nil` for a page that has none.
    let pageScope: SettingsScope?
    /// The store behind the page's declared settings (`SettingsCatalog`).
    let settings: SettingsStore?
    /// The list's accessibility identifier, `<feature>.<page>.list`: the base
    /// derives the state row's identifier from it.
    let listIdentifier: String
    private let showsHeaders: Bool
    private let showsFooters: Bool
    private let dismissesKeyboardOnDrag: Bool
    private var appliedThemeID: ThemeID?
    /// Whether the list ends at the top of the keyboard, so a field in it scrolls above it. A page
    /// another surface holds above the keyboard already (a chat view in its chat's drawer, over the
    /// composer) turns it off: the view's keyboard guide follows the window's bottom, so it would
    /// pull that surface down to the window's bottom edge. Set before it loads.
    var endsAtKeyboard: Bool
    /// Whether the page paints the theme's background behind its cards. A page another surface
    /// holds (a chat view in its chat's drawer) leaves that surface showing. Set before it loads.
    var paintsBackground = true
    /// Whether the surface holding the page allows pull to refresh. A chat view in its chat's
    /// drawer turns it off: the drawer updates live on its watch, and a refresh control in a
    /// compact floating drawer fights the scroll view. Set before it loads.
    var allowsPullToRefresh = true
    /// Controls of the surface that holds the page (a chat view's drawer: its open button), drawn
    /// at the trailing end of the first section's header line, right after its fold's chevron.
    /// They are part of the page, so they scroll away with its rows and never cover one. The
    /// header holds them at their fitting size (`HostControlsSlot`). Set before it loads.
    var topTrailingControls: UIView?
    /// The header that holds `topTrailingControls` now, and the slot it holds them in.
    private weak var controlsHolder: UICollectionViewListCell?
    private var controlsSlot: HostControlsSlot?
    private var changedRows = ChangedRows<ListSlot<Section, Item>>()
    nonisolated(unsafe) private var pageObservers: [NSObjectProtocol] = []
    private var models: [Section: ListSection<Section, Item>] = [:]
    /// Which registration drew each shown row, by `cellKind(of:)`, as of the last snapshot.
    private var drawnKinds: [Item: AnyHashable] = [:]
    /// Counts `updateProperties()` passes: the default `inputs(of:)` key differs
    /// on every one, so a row a page does not key is drawn again each pass.
    private var pass = 0
    /// What the last `updateProperties()` pass built, for the list to take after the pass
    /// (`applyPendingSnapshot`).
    private var pendingSnapshot: (sections: [ListSection<Section, Item>], themeID: ThemeID)?
    /// The list is taking a pass's rows now (`applyPendingSnapshot`).
    private var isApplyingSnapshot = false
    /// Which apply's store registration is current (`applyPendingSnapshot`).
    private let storeWatch = ListStoreWatch()

    /// - Parameters:
    ///   - listIdentifier: the list's accessibility identifier,
    ///     `<feature>.<page>.list` (`agents.list`, `mcp.detail.list`); the
    ///     Settings family's own pages say `settings.<page>.list`.
    ///   - scope: where the page's settings are kept. A page of declared
    ///     settings takes it from their `SettingStorage`; a page that has no
    ///     settings leaves it nil.
    ///   - settings: the store a page with declared settings reads and writes.
    ///   - headers: whether sections can show a header.
    ///   - footers: whether sections can show a footer. A page with a section
    ///     scope needs them, since the scope sentence is part of the footer.
    ///   - largeTitle: a page that roots its stack keeps the large title.
    ///   - endsAtKeyboard: a page that edits text in place ends its list at the
    ///     keyboard (`endsAtKeyboard`), so the field scrolls above it.
    ///   - dismissesKeyboardOnDrag: whether dragging the list puts the keyboard
    ///     away. The list dismisses it interactively and bounces even when its
    ///     rows do not fill it, which is what a list that built its own
    ///     collection view got; a page that edits text turns it on.
    init(
        title: String,
        listIdentifier: String,
        scope: SettingsScope? = nil,
        settings: SettingsStore? = nil,
        headers: Bool = false,
        footers: Bool = false,
        largeTitle: Bool = false,
        endsAtKeyboard: Bool = false,
        dismissesKeyboardOnDrag: Bool = false
    ) {
        pageScope = scope
        self.settings = settings
        self.listIdentifier = listIdentifier
        showsHeaders = headers
        showsFooters = footers
        self.endsAtKeyboard = endsAtKeyboard
        self.dismissesKeyboardOnDrag = dismissesKeyboardOnDrag
        super.init(nibName: nil, bundle: nil)
        self.title = title
        navigationItem.largeTitleDisplayMode = largeTitle ? .always : .inline
        collectionView.accessibilityIdentifier = listIdentifier
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        pageObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Draws the title large over the list, or small in the bar. A large title shows nothing where the
    /// system puts the bar on a vertical edge, so the title stays small there. `SystemVerticalBar` reads the
    /// trait the chat's rail items use, and a trait change re-runs a page's `updateProperties()`, which calls this.
    func showLargeTitle(_ wanted: Bool) {
        let large = wanted && !SystemVerticalBar.traitIsActive(traitCollection)
        // The bar's own flag, not the item's mode, is what makes a large title
        // draw; it has to be set on the first pass too, where the mode already
        // matches the one `init` set.
        if large { navigationController?.navigationBar.prefersLargeTitles = true }
        let mode: UINavigationItem.LargeTitleDisplayMode = large ? .always : .inline
        guard navigationItem.largeTitleDisplayMode != mode else { return }
        navigationItem.largeTitleDisplayMode = mode
    }

    // MARK: - Page hooks

    /// The sections and rows the page shows now.
    func sections() -> [ListSection<Section, Item>] { [] }

    /// Whether `section` shows its header: the `headers:` the page was built
    /// with, unless the page answers for each.
    func showsHeader(for section: Section) -> Bool { showsHeaders }

    /// The layout of `section`, when the page draws something that is not the
    /// kit's list of rows: a grid of theme cards, a grid of symbols. nil (the
    /// default) is the kit's inset-grouped list section. A page that lays a
    /// section out itself declares that section's boundary header item, and the
    /// kit fills it from the section's `ListSection.header`.
    func layoutSection(
        for section: Section,
        environment: NSCollectionLayoutEnvironment
    ) -> NSCollectionLayoutSection? { nil }

    // MARK: - Load

    /// What the page loads, and when. The default loads nothing.
    var loadPolicy: LoadPolicy { .none }

    /// Whether the list offers a pull to refresh, which `loadPolicy` installs for
    /// every page that loads. A page whose load is not a read (a server switch)
    /// says no: the spinner would do nothing.
    var offersPullToRefresh: Bool { true }

    /// What the page's load is for: the server it follows, the route it serves.
    /// Compared on every pass; a change cancels the running load, runs
    /// `subjectDidChange()`, and starts one for the new subject.
    func loadSubject() -> AnyHashable? { nil }

    /// The connection the page's load reads through, when it loads from a server:
    /// read on every pass, so a connection that installs an API client reloads a
    /// page that failed for lack of one, and `requireAPIClient()` guards on it.
    /// nil for a page that loads nothing from a server (or that has no server at
    /// all).
    func loadConnection() -> ServerConnection? { nil }

    /// The page's API client, or the failure its row shows while the connection
    /// has none. A page that throws `noConnectionFailure()` is reloaded by the
    /// base when the connection installs a client again; a request's own error is
    /// the page's to retry.
    func requireAPIClient() throws -> APIClient {
        guard let client = loadConnection()?.apiClient else { throw noConnectionFailure() }
        return client
    }

    /// Why a load cannot run now: a rebuild or a reconnect says it is reconnecting,
    /// an unattempted connection says it is connecting, and a connection that gave up
    /// (or has no server at all) says it is offline.
    func noConnectionFailure() -> LoadFailure {
        .noConnection(loadConnection())
    }

    /// The page's subject changed: drop what the old one showed.
    func subjectDidChange() {}

    /// Loads the page's content. A throw becomes `loadFailure`; a cancelled load
    /// (the page left, its subject changed, another load replaced it) is not a
    /// failure and stores nothing.
    func load() async throws {}

    /// Runs the page's `load()` now, cancelling one already running: a Retry, a
    /// foreground return, a settled sign-in. A page that keeps up by itself says `.page`.
    func setNeedsLoad(_ trigger: LoadTrigger = .ask) {
        startLoad(trigger)
    }

    /// Takes the failure back, for a page that says a load failed another way:
    /// a later failure sets it again.
    func clearLoadFailure() { loadFailure = nil }

    /// Runs `load()` for the page's subject now, replacing a load in flight.
    private func startLoad(_ trigger: LoadTrigger = .appearance) {
        guard loadPolicy != .none else { return }
        // A subject that changed while the page was covered ran no pass to drop
        // its rows, so the load that starts here does it.
        let subject = loadSubject()
        if hasLoadedSubject, subject != loadedSubject {
            hasLoadedOnce = false
            subjectDidChange()
        }
        loadTask?.cancel()
        pendingEndRefreshing = false
        loadedSubject = subject
        hasLoadedSubject = true
        loadTrigger = trigger
        isLoading = true
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await load()
                guard !Task.isCancelled else { return }
                loadFailure = nil
                isLoading = false
                // Only a load that succeeded is what a page keeps.
                hasLoadedOnce = true
            } catch {
                // A load this page cancelled leaves the flags to the load that
                // replaced it; the page is still here otherwise.
                guard !Task.isCancelled else { return }
                isLoading = false
                if trigger != .page, !error.isLoadCancellation { loadFailure = failureReport(for: error) }
            }
            finishPullToRefresh()
        }
    }

    /// Ends pull to refresh once its load settles. When the load finishes while the person is
    /// still dragging, waits until they lift so `UIRefreshControl` does not exit `.refreshing`
    /// while pulled past its threshold and fire again on the next touch move.
    private func finishPullToRefresh() {
        guard collectionView.refreshControl != nil, pullToRefreshControl.isRefreshing else {
            pendingEndRefreshing = false
            return
        }
        if collectionView.isDragging {
            pendingEndRefreshing = true
        } else {
            pendingEndRefreshing = false
            pullToRefreshControl.endRefreshing()
        }
    }

    /// Compares the page's subject every pass: a new one belongs to another
    /// server, route, or connection.
    private func updateLoadSubject() {
        guard loadPolicy != .none else { return }
        let subject = loadSubject()
        guard hasLoadedSubject else {
            hasLoadedSubject = true
            loadedSubject = subject
            return
        }
        guard subject != loadedSubject else { return }
        loadedSubject = subject
        // The new subject has loaded nothing yet, so a page that loads once
        // loads it (and tries again if that fails).
        hasLoadedOnce = false
        subjectDidChange()
        // A covered page loads when it appears again.
        if isShowing { startLoad() }
    }

    /// The page's state while it has no rows to show at all: the same failure
    /// with Retry and the same loading as the row, then the page's empty state.
    /// A page whose whole-screen states differ (connecting to its server, a
    /// server that is gone) overrides this.
    func wholeScreenState() -> LoadState? {
        if isLoading { return .loading(loadingCaption()) }
        if let loadFailure {
            return .failed(
                title: loadFailure.title,
                message: loadFailure.reason,
                retry: RetryAction { [weak self] in self?.setNeedsLoad() }
            )
        }
        return emptyState()
    }

    // MARK: - State row

    /// The title of the page's failed row: “Couldn't Load Agent”, under which the
    /// request's own reason shows. nil says the failure is its own title, which a
    /// page uses for the words it throws from `load()` (`LoadFailure`).
    func failureTitle() -> String? { nil }

    /// The section the base puts the list's own state row in, as its first row:
    /// the page lists the section even when it holds nothing else. nil leaves the
    /// row to the page: a store-backed page builds the same row with
    /// `stateRow(hasContent:isLoading:failure:)`, and a page with nothing to list
    /// at all states itself over the whole screen.
    func stateSection() -> Section? { nil }

    /// Whether the load's content is on screen yet: false while the first load is
    /// on its way, so the base shows its loading row where the rows will be.
    func hasContent() -> Bool { true }

    /// The words under the compact loading row's spinner: “Loading skills…”. The
    /// whole-screen loading state draws the same.
    func loadingCaption() -> String? { nil }

    /// What the list says when it has nothing to show and nothing failed.
    func emptyState() -> LoadState? { nil }

    /// The list's own name, the scope of its rows' identifiers (`skills.list` →
    /// `skills`).
    var listName: String {
        listIdentifier.hasSuffix(".list")
            ? String(listIdentifier.dropLast(".list".count))
            : listIdentifier
    }

    /// The one identifier the base's state row carries, whatever it shows: the
    /// list's own name (`skills.list` → `skills.state`).
    var stateRowIdentifier: String { "\(listName).state" }

    /// The list's one state row: a load in flight where the rows will be (a Retry
    /// keeps its row and turns it into this one), the failure with one Retry, and
    /// the page's empty state while it has nothing to show. The base fills its
    /// `stateSection()` with it; a page whose store owns the load passes the
    /// store's facts instead of the base's `isLoading` and `loadFailure`.
    func stateRow(hasContent: Bool, isLoading: Bool, failure: LoadFailureReport?) -> ListStateRow? {
        if isLoading, !hasContent || failure != nil {
            return ListStateRow(state: .loading(loadingCaption()), identifier: stateRowIdentifier)
        }
        if let failure {
            return ListStateRow(
                state: .failed(
                    title: failure.title,
                    message: failure.reason,
                    retry: RetryAction { [weak self] in self?.setNeedsLoad() }
                ),
                identifier: stateRowIdentifier
            )
        }
        guard !hasContent, let settled = emptyState() else { return nil }
        return ListStateRow(state: settled, identifier: stateRowIdentifier)
    }

    /// A store-backed page's failure: its reason under the page's `failureTitle()`.
    /// nil stays nil, so a page with nothing to say passes it straight through.
    func failureReport(reason: String?) -> LoadFailureReport? {
        guard let reason else { return nil }
        let title = failureTitle()
        return LoadFailureReport(title: title ?? reason, reason: title == nil ? nil : reason)
    }

    /// Why `error` failed the page's load: the page's own words when it threw a
    /// `LoadFailure`, else the request's reason under the page's `failureTitle()`.
    private func failureReport(for error: any Error) -> LoadFailureReport {
        if let words = error as? LoadFailure {
            return LoadFailureReport(title: words.message, reason: nil, waitsForConnection: words.waitsForConnection)
        }
        return LoadFailureReport(
            title: failureTitle() ?? String(localized: "Couldn't Load"),
            reason: error.localizedDescription
        )
    }

    /// Whether a snapshot change animates its rows (the default: once the list
    /// has rows).
    var animatesUpdates: Bool {
        (dataSource?.snapshot().numberOfItems ?? 0) > 0
    }

    /// The values `item` is drawn from; the row redraws when they change. The
    /// default differs on every pass, so a page that does not key a row gets it
    /// drawn again; a row that holds an open menu, a switch in flight, or a text
    /// field is keyed with what it draws instead.
    func inputs(of item: Item) -> AnyHashable { AnyHashable(pass) }

    /// Fills a plain list cell for `item`. The cell arrives reset.
    func configure(_ cell: UICollectionViewListCell, item: Item) {}

    /// Fills a card row for `item`. The cell arrives as the theme card, so only
    /// the content is left (`ListScreen.buttonRow`, `ListScreen.staticRow`, the
    /// cell's own configuration). A page whose rows are all cards answers
    /// `rowStyle` with `.card`; a page that mixes them in dequeue
    /// `cardCell(for:at:)`.
    func configureCard(_ cell: SidebarListCell, item: Item) {}

    /// Which cell the page's rows are. A page with only its own cell classes
    /// keeps `.plain` and overrides `dequeue(_:at:)`.
    var rowStyle: ListRowStyle { .plain }

    /// Which cell registration draws `item` now: a page that dequeues more than one answers with
    /// the one `dequeue(_:at:)` will take. A row whose kind changes under the same item is
    /// reloaded, not reconfigured: UIKit refuses to reconfigure a cell into another registration.
    func cellKind(of item: Item) -> AnyHashable { AnyHashable(0) }

    /// The cell for `item`. Override to dequeue a page's own cell classes;
    /// the default is the cell `rowStyle` names.
    func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch rowStyle {
        case .plain:
            return collectionView.dequeueConfiguredReusableCell(using: plainCell, for: indexPath, item: item)
        case .card:
            return cardCell(for: item, at: indexPath)
        }
    }

    /// The cell for one of a mixed page's rows: the kit's theme card, filled by
    /// `configureCard(_:item:)`.
    func cardCell(for item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueConfiguredReusableCell(using: cardCell, for: indexPath, item: item)
    }

    /// Called once before the first row is dequeued. A page with its own cell
    /// registrations creates them here (touching its `lazy var`s): UIKit refuses
    /// a registration created while a cell is being dequeued.
    func prepareRegistrations() {}

    /// Whether tapping `item` does something.
    func isSelectable(_ item: Item) -> Bool { false }

    /// The row of the page's `item`, when the list shows it: for a page that
    /// anchors something to a row (a confirmation) or focuses it.
    func indexPath(for item: Item) -> IndexPath? {
        dataSource?.indexPath(for: .item(item))
    }

    /// The page's items the list shows now, in order (a state row is not one).
    var shownItems: [Item] {
        dataSource?.snapshot().itemIdentifiers.compactMap(\.pageItem) ?? []
    }

    /// The page's items in `section`, in the order the list shows them; none
    /// while the list does not show the section (a page still loading).
    func items(in section: Section) -> [Item] {
        guard let snapshot = dataSource?.snapshot(), snapshot.indexOfSection(section) != nil else { return [] }
        return snapshot.itemIdentifiers(inSection: section).compactMap(\.pageItem)
    }

    /// Runs when a selectable row is tapped or activated.
    func select(_ item: Item) {}

    /// The text a long press on `item` copies: an info row's value. `nil`
    /// leaves the row without a menu.
    func copyText(of item: Item) -> String? { nil }

    /// The actions a row offers at its trailing swipe and in its context menu
    /// (a trackpad's secondary click, a long press): one handler for both.
    func rowActions(for item: Item) -> [ListRowAction] { [] }

    /// `rowActions` as a menu, for a row whose own button owns the context
    /// menu (a button row takes it as its `menu`); nil without actions.
    func rowMenu(for item: Item) -> UIMenu? {
        let actions = rowActions(for: item)
        return actions.isEmpty ? nil : UIMenu(children: actions.map(\.menuAction))
    }

    /// The swipe actions at a row's trailing edge. By default `rowActions`.
    func trailingSwipeActions(for item: Item) -> UISwipeActionsConfiguration? {
        let actions = rowActions(for: item)
        guard !actions.isEmpty else { return nil }
        let configuration = UISwipeActionsConfiguration(actions: actions.map(\.contextualAction))
        configuration.performsFirstActionWithFullSwipe = actions[0].performsWithFullSwipe
        return configuration
    }

    /// Adjusts a section's header after the base filled its text: an icon.
    func decorate(header content: inout UIListContentConfiguration, section: Section) {}

    /// Adjusts a section's footer after the base filled its text: a tone.
    func decorate(footer content: inout UIListContentConfiguration, section: Section) {}

    // MARK: - Row helpers

    /// A plain list row's content: the title in the theme's title color, and
    /// the value in its value color. `.info` is a read-only fact.
    func content(_ kind: SettingsStyle.Content) -> UIListContentConfiguration {
        SettingsStyle.content(kind)
    }

    /// Makes `cell` a switch row: the title, and a trailing switch. `identifier`
    /// is the switch's, which is what `app.switches[id]` finds. For a switch
    /// that is not a setting's value (a draft's field, a reorder list's
    /// visibility); a setting declared in `SettingsCatalog` uses
    /// `settingToggleRow`, and the settings-write guard counts the rest.
    func toggleRow(
        _ cell: UICollectionViewListCell,
        title: String,
        isOn: Bool,
        identifier: String? = nil,
        isEnabled: Bool = true,
        onChange: @escaping (Bool) -> Void
    ) {
        var content = content(.plain)
        content.text = title
        cell.contentConfiguration = content
        cell.accessories = [.settingsToggle(isOn, identifier: identifier, label: title, isEnabled: isEnabled, reusing: cell, onChange: onChange)]
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        collectionView.delegate = self
        pinCollectionView()
        if dismissesKeyboardOnDrag {
            collectionView.keyboardDismissMode = .interactive
            collectionView.alwaysBounceVertical = true
        }
        let installsRefreshControl = loadPolicy != .none && offersPullToRefresh && allowsPullToRefresh
        collectionView.refreshControl = installsRefreshControl ? pullToRefreshControl : nil
        if installsRefreshControl {
            pullToRefreshControl.addAction(UIAction { [weak self] _ in
                self?.startLoad(.ask)
            }, for: .valueChanged)
        }
        installDataSource()
        // Rows are configured after the pass (`applyPendingSnapshot`), where UIKit does not run the
        // pass again for the traits they read: a new text size, bold text, or size class (a schedule
        // card's wide layout) runs one here and applies it at once, while the rows still have their
        // old traits. Left to the next layout, the rows already have the new ones, so each grows as
        // the apply reconfigures it, and a row pushed past the shown ones before its turn is never
        // reconfigured and keeps its old height when it shows again.
        registerForTraitChanges(
            [UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self, UITraitHorizontalSizeClass.self]
        ) { (self: Self, _) in
            self.setNeedsUpdateProperties()
            self.updatePropertiesIfNeeded()
            self.applyPendingSnapshot()
        }
        // "queue: .main" so theme and icon changes posted from any thread run
        // this screen's main-actor work on the main thread; selector observers
        // would run them on the posting thread and trap in `MainActor.assumeIsolated`.
        pageObservers = [
            NotificationCenter.default.addObserver(forName: .oppiThemeDidChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.redrawRows() }
            },
            NotificationCenter.default.addObserver(forName: .oppiEntityIconDidLoad, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.redrawRows() }
            },
        ]
        setNeedsUpdateProperties()
    }

    /// Pins the list to the view at the readable form width. With
    /// `endsAtKeyboard` the list ends at the top of the keyboard rather than
    /// the bottom of the view, so a field or editor in it can scroll above the
    /// keyboard. Without it the view never makes its keyboard guide.
    private func pinCollectionView() {
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        let bottom: NSLayoutConstraint
        if endsAtKeyboard {
            view.keyboardLayoutGuide.usesBottomSafeArea = false
            bottom = collectionView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        } else {
            bottom = collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        }
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            bottom,
        ] + ReadableContentWidth.constrain(collectionView, to: view))
    }

    /// Paint the page and the list in the theme. The list's own background is
    /// clear so the theme's `bg` shows behind the cards.
    private func applyTheme(_ themeID: ThemeID) {
        view.overrideUserInterfaceStyle = themeID.preferredColorScheme == .light ? .light : .dark
        let bg = paintsBackground ? themeID.palette.ui.bg : .clear
        view.backgroundColor = bg
        collectionView.backgroundColor = bg
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // A pushed page writes straight to preferences, so what this page
        // shows is read again on the way back.
        setNeedsUpdateProperties()
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        isShowing = true
        // The page's own policy says whether appearing loads: every appearance,
        // or once — a page back from a pushed editor keeps what that editor
        // saved until its subject changes or something asks again.
        switch loadPolicy {
        case .none:
            break
        case .eachAppearance:
            startLoad()
        case .onceUntilSubjectChanges:
            if !hasLoadedOnce || loadSubject() != loadedSubject { startLoad() }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isShowing = false
        // Leaving cancels the page's load: what it finds after the page is gone
        // is nobody's answer, and a cancelled load is not a failure.
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
        pendingEndRefreshing = false
        if collectionView.refreshControl != nil { pullToRefreshControl.endRefreshing() }
    }

    /// A theme change repaints the rows, and so does artwork arriving: a row that
    /// drew an Agent's fallback symbol redraws once its Genmoji is decoded.
    private func redrawRows() { setNeedsUpdateProperties() }

    /// Whether the page's last load failed because it had no API client, and why
    /// it has none: the pass keeps the row's words in step with the connection and
    /// reloads the page once the client is back.
    private func updateConnectionRecovery() {
        let connection = loadConnection()
        let hasClient = connection?.apiClient != nil
        // A page that failed for lack of a client says what the connection is
        // doing now: an attempt on its way is reconnecting, nothing pending is
        // offline.
        if !hasClient, let failure = loadFailure, failure.waitsForConnection,
           let words = connection?.noClientTitle, failure.title != words {
            loadFailure = LoadFailureReport(title: words, waitsForConnection: true)
        }
        // A client arriving is the recovery, whatever this pass can do with it.
        if hasClient, hadLoadAPIClient == false { pendingConnectionRecovery = true }
        hadLoadAPIClient = hasClient
        guard pendingConnectionRecovery else { return }
        // Nothing left to recover: the page loaded, or its failure moved on.
        guard hasClient, loadFailure?.waitsForConnection == true else {
            pendingConnectionRecovery = false
            return
        }
        // Only the pass that reloads spends it: a load already running is the
        // page's answer to the client arriving, and a covered page loads when it
        // appears again.
        guard isShowing, !isLoading else { return }
        pendingConnectionRecovery = false
        setNeedsLoad()
    }

    override func updateProperties() {
        super.updateProperties()
        updateLoadSubject()
        updateConnectionRecovery()
        pass &+= 1
        let themeID = ThemeRuntimeState.currentThemeID()
        if appliedThemeID != themeID {
            appliedThemeID = themeID
            applyTheme(themeID)
        }
        let sections = stateSections()
        // The list takes the rows after the pass, in the layout that follows it in the same
        // commit: applied inside the pass, a shown row that changed height had UIKit lay out the
        // visible cells again and again from within the apply until it stopped the app (iOS 27.3,
        // a running job's live row in the Jobs drawer). A list out of the window has no shown
        // cells, so it takes them now, and whoever loaded it reads them at once.
        pendingSnapshot = (sections, themeID)
        if view.window == nil { applyPendingSnapshot() } else { view.setNeedsLayout() }
        // A page with nothing to list is its state: no rows, one screen.
        showWholeScreenState(hasRows(sections) ? nil : wholeScreenState(), themeID: themeID)
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        applyPendingSnapshot()
    }

    /// Runs after the list took a pass's rows: for a page that reads what the list shows.
    func snapshotDidApply() {}

    /// Applies what the last pass built. The rows' configurations run here, out of the pass, so a
    /// store one of them reads asks for another pass when it changes, as it did inside the pass.
    /// Each apply's store registration replaces the last one, as UIKit's own tracking does for
    /// a pass. A registration stays until a store it watches changes, so a page that applies
    /// every 2 s (the Jobs drawer) would otherwise gather one per apply on a store that never does.
    ///
    /// An apply can lay the page out itself: removing the row that has the keyboard sends the keyboard
    /// away, and the sheet around the page lays out for that at once. UIKit stops the app on an apply
    /// inside an apply, so a pass that comes then waits until the one under way is done.
    private func applyPendingSnapshot() {
        guard !isApplyingSnapshot, let pending = pendingSnapshot else { return }
        isApplyingSnapshot = true
        pendingSnapshot = nil
        // Bumping the generation fires the last registration, which lets go of every store it
        // watched; its pass is skipped as stale.
        storeWatch.generation &+= 1
        let generation = storeWatch.generation
        withObservationTracking {
            _ = self.storeWatch.generation
            self.applySnapshot(pending.sections, themeID: pending.themeID)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.storeWatch.generation == generation else { return }
                self.setNeedsUpdateProperties()
            }
        }
        snapshotDidApply()
        isApplyingSnapshot = false
        applyPendingSnapshot()
    }

    /// The page's sections with the base's own state row in the section that
    /// carries it (`stateSection()`). A section that comes out with nothing in it
    /// — no rows, no state, no heading, no footer — is dropped: an empty card is a
    /// gap between the rows, not information.
    ///
    /// A section or row whose id the page lists twice shows once, where it is first: the list
    /// keys its sections and rows by id, and UIKit stops the app on an id it is given twice.
    private func stateSections() -> [ListSection<Section, Item>] {
        var shownSections = Set<Section>()
        var shownItems = Set<Item>()
        var sections = sections().compactMap { section -> ListSection<Section, Item>? in
            guard shownSections.insert(section.id).inserted else { return nil }
            var section = section
            section.items = section.items.filter { shownItems.insert($0).inserted }
            return section
        }
        if let stateSection = stateSection(),
           let index = sections.firstIndex(where: { $0.id == stateSection }) {
            sections[index].state = stateRow(hasContent: hasContent(), isLoading: isLoading, failure: loadFailure)
        }
        sections.removeAll { $0.items.isEmpty && $0.state == nil && $0.header == nil && $0.footer == nil }
        return sections
    }

    /// Whether `sections` show anything: a row, or a section's state row.
    private func hasRows(_ sections: [ListSection<Section, Item>]) -> Bool {
        sections.contains { !$0.items.isEmpty || $0.state != nil }
    }

    /// Rebuilt on every pass, so a theme change recolors it.
    private func showWholeScreenState(_ state: LoadState?, themeID: ThemeID) {
        guard let state else {
            contentUnavailableConfiguration = nil
            return
        }
        contentUnavailableConfiguration = UIContentUnavailableConfiguration.loadState(
            state, palette: themeID.palette, background: paintsBackground ? themeID.palette.ui.bg : .clear
        )
    }

    // MARK: - Snapshot

    private func applySnapshot(_ sections: [ListSection<Section, Item>], themeID: ThemeID) {
        guard let dataSource else { return }
        let previous = models
        models = Dictionary(uniqueKeysWithValues: sections.map { ($0.id, $0) })
        var snapshot = NSDiffableDataSourceSnapshot<Section, ListSlot<Section, Item>>()
        for section in sections {
            snapshot.appendSections([section.id])
            var slots: [ListSlot<Section, Item>] = section.state.map { _ in [.state(section.id)] } ?? []
            slots += section.items.map { .item($0) }
            snapshot.appendItems(slots, toSection: section.id)
        }
        let shown = Set(dataSource.snapshot().itemIdentifiers)
        // The theme is in the key: a light/dark or theme change repaints every
        // row, which otherwise keeps the colors it was configured with.
        let changed = changedRows.changed(in: snapshot.itemIdentifiers) { slot in
            AnyHashable([AnyHashable(themeID), inputs(of: slot)])
        }
        // A shown row that another registration draws now is reloaded; the rest that changed are
        // reconfigured in place.
        let kinds = Dictionary(uniqueKeysWithValues: snapshot.itemIdentifiers.compactMap(\.pageItem).map { ($0, cellKind(of: $0)) })
        let swapped = Set(shown.filter { slot in
            guard let item = slot.pageItem, let before = drawnKinds[item], let now = kinds[item] else { return false }
            return now != before
        })
        drawnKinds = kinds
        snapshot.reloadItems(Array(swapped))
        snapshot.reconfigureItems(changed.filter { shown.contains($0) && !swapped.contains($0) })
        // A header's class is picked when it is dequeued (`installDataSource`): a shown section
        // whose fold comes or goes is reloaded, so its header is dequeued again as the other one.
        let shownSections = Set(dataSource.snapshot().sectionIdentifiers)
        let flipped = sections.filter { section in
            shownSections.contains(section.id)
                && previous[section.id].map {
                    ($0.fold == nil) != (section.fold == nil)
                        || ($0.footerLink == nil) != (section.footerLink == nil)
                } == true
        }
        if !flipped.isEmpty { snapshot.reloadSections(flipped.map(\.id)) }
        dataSource.apply(snapshot, animatingDifferences: animatesUpdates)
        // Headings are not rows, so a reconfigure does not reach them. They are
        // redrawn in place: reloading the section would rebuild its rows and
        // move VoiceOver focus off the one the person is on.
        SetupListSupplementaries.refresh(collectionView) { [weak self] view, kind, indexPath in
            self?.configureSupplementary(view, kind: kind, at: indexPath)
        }
    }

    /// The values a row is drawn from. A state row's are its own words: the
    /// base draws it, so the page's `inputs(of:)` never sees it.
    private func inputs(of slot: ListSlot<Section, Item>) -> AnyHashable {
        switch slot {
        case .item(let item):
            return inputs(of: item)
        case .state(let section):
            guard let row = models[section]?.state else { return AnyHashable(0) }
            return AnyHashable([
                AnyHashable(row.identifier), AnyHashable(row.state.rowText), AnyHashable(row.state.rowRetry != nil),
            ])
        }
    }

    /// The page's item at `indexPath`, for the swipe actions and the rows that
    /// act.
    private func pageItem(at indexPath: IndexPath) -> Item? {
        dataSource?.itemIdentifier(for: indexPath)?.pageItem
    }

    /// The failure line under a declared setting that failed: the reason and
    /// Retry, from the store, keyed by the setting's id.
    private(set) lazy var settingFailureCell = UICollectionView.CellRegistration<SettingsStateRowCell, String> { [weak self] cell, _, id in
        guard let settings = self?.settings else { return }
        let retry: (() -> Void)? = settings.canRetry(id: id) ? { settings.retry(id: id) } : nil
        cell.configure(.failure(settings.failureReason(id: id) ?? "", retry: retry), identifier: "\(id).failure")
    }

    private lazy var plainCell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        // Reuse clears everything a previous row set.
        cell.contentConfiguration = nil
        cell.accessories = []
        cell.accessibilityIdentifier = nil
        cell.accessibilityTraits.remove([.button, .notEnabled])
        configure(cell, item: item)
        if isSelectable(item) { cell.accessibilityTraits.insert(.button) }
    }

    /// The page's rows as the theme's cards: the card's background, then the
    /// page's content. The row builders (`ListScreen.buttonRow`,
    /// `ListScreen.staticRow`) reset the rest, so a reused row keeps nothing.
    private lazy var cardCell = UICollectionView.CellRegistration<SidebarListCell, Item> { [weak self] cell, _, item in
        guard let self else { return }
        ListScreen.background(cell, grouped: true, palette: ThemeRuntimeState.currentPalette(), settingsCard: true)
        configureCard(cell, item: item)
    }

    /// The section's state row: `LoadState`'s words, and its Retry when it has
    /// one, under the identifier the page gave it.
    private lazy var stateCell = UICollectionView.CellRegistration<SettingsStateRowCell, ListSlot<Section, Item>> { [weak self] cell, _, slot in
        guard let self, case .state(let section) = slot, let row = models[section]?.state else { return }
        cell.configure(SettingsStateRowCell.State(row.state), identifier: row.identifier)
    }

    private func installDataSource() {
        _ = (plainCell, cardCell, settingFailureCell, stateCell)
        prepareRegistrations()
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(elementKind: UICollectionView.elementKindSectionHeader) { [weak self] view, kind, indexPath in
            self?.configureSupplementary(view, kind: kind, at: indexPath)
        }
        // A folding section's header is its own class, so every other header stays the plain
        // heading it was. A section whose fold comes or goes is reloaded (`applySnapshot`), so
        // its header is dequeued again as the other class.
        let foldHeader = UICollectionView.SupplementaryRegistration<ListHeaderCell>(elementKind: UICollectionView.elementKindSectionHeader) { [weak self] view, kind, indexPath in
            self?.configureSupplementary(view, kind: kind, at: indexPath)
        }
        let footer = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(elementKind: UICollectionView.elementKindSectionFooter) { [weak self] view, kind, indexPath in
            self?.configureSupplementary(view, kind: kind, at: indexPath)
        }
        let linkFooter = UICollectionView.SupplementaryRegistration<ListLinkFooterCell>(elementKind: UICollectionView.elementKindSectionFooter) { [weak self] view, kind, indexPath in
            self?.configureSupplementary(view, kind: kind, at: indexPath)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView, cellProvider: { [weak self] collectionView, indexPath, slot in
            guard let self else { return nil }
            let cell: UICollectionViewCell?
            switch slot {
            case .item(let item):
                cell = dequeue(item, at: indexPath)
            case .state:
                cell = collectionView.dequeueConfiguredReusableCell(using: stateCell, for: indexPath, item: slot)
            }
            return cell.map(card)
        })
        dataSource?.supplementaryViewProvider = { [weak self] collectionView, kind, indexPath in
            let section = self?.dataSource?.sectionIdentifier(for: indexPath.section)
            guard kind == UICollectionView.elementKindSectionHeader else {
                return section.flatMap { self?.models[$0]?.footerLink } == nil
                    ? collectionView.dequeueConfiguredReusableSupplementary(using: footer, for: indexPath)
                    : collectionView.dequeueConfiguredReusableSupplementary(using: linkFooter, for: indexPath)
            }
            return section.flatMap { self?.models[$0]?.fold } == nil
                ? collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
                : collectionView.dequeueConfiguredReusableSupplementary(using: foldHeader, for: indexPath)
        }
    }

    /// Paints a row's card in the theme. A cell that already has its own
    /// background handler (the kit's `cardCell`, a page's own card row) keeps it.
    private func card(_ cell: UICollectionViewCell) -> UICollectionViewCell {
        guard let cell = cell as? UICollectionViewListCell else { return cell }
        if cell.configurationUpdateHandler == nil {
            cell.configurationUpdateHandler = { cell, state in
                cell.backgroundConfiguration = SettingsStyle.cardBackground(for: state)
            }
        }
        // A theme change reconfigures the row through the data source, which
        // comes back here; the handler reads the theme again.
        cell.setNeedsUpdateConfiguration()
        return cell
    }

    /// The section whose header line holds `topTrailingControls`: the first the page shows, with
    /// rows or a header (a folded one has only its header; a page's own state section stays empty
    /// and headerless while its content shows). Nil without controls.
    private func controlsSection() -> Int? {
        guard topTrailingControls != nil, holdsControlsInList(), let snapshot = dataSource?.snapshot() else { return nil }
        return snapshot.sectionIdentifiers.firstIndex { section in
            snapshot.numberOfItems(inSection: section) > 0 || showsHeader(for: section)
        }
    }

    /// Whether a header line holds `topTrailingControls`; a page that draws them elsewhere (a
    /// switcher's band) says no.
    func holdsControlsInList() -> Bool { true }

    /// Whether `section`'s header line holds `topTrailingControls`: a page that lays a section
    /// out itself (`layoutSection`) gives that section a header, words or not.
    func holdsTopTrailingControls(_ section: Section) -> Bool {
        guard let index = controlsSection(), let sections = dataSource?.snapshot().sectionIdentifiers,
              sections.indices.contains(index) else { return false }
        return sections[index] == section
    }

    private func configureSupplementary(_ view: UICollectionViewListCell, kind: String, at indexPath: IndexPath) {
        // The holding surface's controls, on the first header line only; a header dequeued again
        // for another section lets them go.
        let controls = kind == UICollectionView.elementKindSectionHeader && indexPath.section == controlsSection()
            ? topTrailingControls : nil
        // The header holds them in a slot of its own (`HostControlsSlot`): a new slot when they
        // move to another header, the same one while they stay.
        var slot: HostControlsSlot?
        if let controls {
            if controlsHolder !== view || controlsSlot == nil {
                controlsHolder = view
                controlsSlot = HostControlsSlot()
            }
            controlsSlot?.hold(controls)
            slot = controlsSlot
        } else if controlsHolder === view {
            controlsHolder = nil
            controlsSlot = nil
        }
        // At the trailing edge itself, after every other trailing accessory, with the fold's chevron
        // right before the controls in the slot.
        let hostControls: [UICellAccessory] = slot.map {
            [.customView(configuration: .init(
                customView: $0, placement: .trailing(at: { $0.count }), reservedLayoutWidth: .actual
            ))]
        } ?? []
        (view as? ListHeaderCell)?.hostControls = controls.map { [$0] } ?? []
        let comment = ThemeRuntimeState.currentPalette().ui.comment
        guard let section = dataSource?.sectionIdentifier(for: indexPath.section), let model = models[section] else {
            slot?.showFold(nil, color: comment)
            view.contentConfiguration = nil
            view.accessories = hostControls
            return
        }
        if kind == UICollectionView.elementKindSectionHeader {
            var content = UIListContentConfiguration.header()
            content.text = model.header
            decorate(header: &content, section: section)
            view.contentConfiguration = content
            var accessories: [UICellAccessory] = []
            let fold = (view as? ListHeaderCell).flatMap { _ in model.fold }
            if let foldHeader = view as? ListHeaderCell {
                foldHeader.fold = model.fold
                foldHeader.accessibilityLabel = model.fold == nil ? nil : model.header
            }
            if let slot {
                slot.showFold(fold?.isFolded, color: comment)
            } else if let fold {
                let chevron = UIImageView(image: ListHeaderCell.chevron(isFolded: fold.isFolded))
                chevron.preferredSymbolConfiguration = ListHeaderCell.symbolConfiguration
                chevron.tintColor = comment
                accessories = [.customView(configuration: .init(customView: chevron, placement: .trailing()))]
            }
            view.accessories = accessories + hostControls
        } else if let linkFooter = view as? ListLinkFooterCell {
            let text = SettingsScope.footer(model.footer, scope: model.scope, pageScope: pageScope)
            linkFooter.configure(text: text, link: model.footerLink)
        } else {
            var content = UIListContentConfiguration.footer()
            content.text = SettingsScope.footer(model.footer, scope: model.scope, pageScope: pageScope)
            content.textProperties.numberOfLines = 0
            decorate(footer: &content, section: section)
            view.contentConfiguration = content
        }
    }

    // MARK: - UICollectionViewDelegate

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard pendingEndRefreshing else { return }
        pendingEndRefreshing = false
        if collectionView.refreshControl != nil, pullToRefreshControl.isRefreshing {
            pullToRefreshControl.endRefreshing()
        }
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {}

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {}

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        pageItem(at: indexPath).map(isSelectable) ?? false
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let item = pageItem(at: indexPath) else { return }
        select(item)
    }

    /// Long press or secondary click: the row's actions (the swipe's, so a
    /// pointer reaches them) and, on an info row, Copy for its value.
    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first, let item = pageItem(at: indexPath) else { return nil }
        var children: [UIMenuElement] = rowActions(for: item).map(\.menuAction)
        if let text = copyText(of: item), !text.isEmpty {
            children.append(UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.string = text
            })
        }
        guard !children.isEmpty else { return nil }
        return UIContextMenuConfiguration(actionProvider: { _ in UIMenu(children: children) })
    }

    /// A row dragged by its handle stays in its own section.
    func collectionView(
        _ collectionView: UICollectionView,
        targetIndexPathForMoveOfItemFromOriginalIndexPath originalIndexPath: IndexPath,
        atCurrentIndexPath currentIndexPath: IndexPath,
        toProposedIndexPath proposedIndexPath: IndexPath
    ) -> IndexPath {
        guard proposedIndexPath.section != originalIndexPath.section else { return proposedIndexPath }
        // Dragged past its section: the nearest end of the section it came from.
        let count = collectionView.numberOfItems(inSection: originalIndexPath.section)
        let item = proposedIndexPath.section < originalIndexPath.section ? 0 : max(0, count - 1)
        return IndexPath(item: item, section: originalIndexPath.section)
    }
}

/// A list page's layout: the kit's compositional layout, where a self-sized row, header or footer
/// that measures one device pixel shorter than it stands keeps its height. UIKit rounds a measure to
/// the nearest pixel before the layout sees it, so a measure that wanders within a pixel (text a
/// hair either side of a half pixel) comes out on the pixel line above it, then the one below, and
/// each is a change UIKit lays out again, without end (`UICollectionViewFeedbackLoopDebugger`'s
/// "stuck in its update loop"). Keeping the taller line settles it where rounding the measure up
/// would, and never cuts a row short; a row that really shrinks by one pixel keeps that pixel.
/// On iOS 27.3 a running job's live row in the Jobs drawer is suspected of such a loop.
private final class ListScreenLayout: UICollectionViewCompositionalLayout {
    override func shouldInvalidateLayout(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> Bool {
        // The same attributes go on to the invalidation and to the row, so both keep the height.
        let scale = collectionView?.traitCollection.displayScale ?? 0
        let shrink = originalAttributes.size.height - preferredAttributes.size.height
        if scale > 0, shrink > 0, shrink * scale < 1.001 {
            preferredAttributes.size.height = originalAttributes.size.height
        }
        return super.shouldInvalidateLayout(
            forPreferredLayoutAttributes: preferredAttributes, withOriginalAttributes: originalAttributes
        )
    }
}

/// A list page's store registration generation: every registration reads it, so bumping it ends the
/// one before (`ListScreenController.applyPendingSnapshot`).
@MainActor
@Observable
private final class ListStoreWatch {
    var generation = 0
}
