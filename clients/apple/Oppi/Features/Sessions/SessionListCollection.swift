import UIKit

// UIKit pieces every session list shares (All Sessions, a workspace's
// sessions): the collection view with its snapshot, the values a row draws,
// the trailing swipes and long-press menu, the search bar binding, Stop,
// Resume, and Delete requests, the delete confirmation and error alert, the
// section header (titled or expandable), and the bar items. The row is
// `SessionListEntryConfiguration`.

/// What one session-list cell draws, computed by the list in
/// `updateProperties()`. A list reconfigures an item only when this changes.
struct SessionListRowContent: Equatable {
    let entry: SessionListEntry
    /// The row session's presentation (`entry.session`).
    let presentation: SessionRowPresentation
    /// Status of every session the entry draws: the row, its thread members,
    /// and the root it links to.
    let statuses: [String: SessionStatusKind]
    /// Pending asks of every drawn session. A thread strip reads them with each member's record to say what
    /// the thread holds, without this device's seen state.
    var askCounts: [String: Int] = [:]
    /// Members of the entry's thread whose failure is over (`SessionThreadRollup.expiredFailures`).
    var expiredFailures: Set<String> = []
    /// Workspace names to show for sessions outside the list's workspace.
    var foreignWorkspaceNames: [String: String] = [:]
    /// Lock badge of every drawn session that has one (`lockBadges(of:target:)`).
    var lockBadges: [String: ScopedLockState] = [:]
    /// The row session shows the durable mark (`ServerConnection.showsDurableMark(for:)`).
    var isDurable = false
    /// The row session has the app's live Live Voice call (`LiveVoiceCallCenter.rowBadge`).
    var callBadge: SessionRowCallBadge?
    /// The row says the marks of a server with places (`ServerConnection.hasPlaces`).
    var hasPlaces = false
    /// The icon of the row session's project (`ProjectIcons`), beside the project's name.
    var projectIcon: IconChoice?
    /// Non-zero tallies from `inLists` chat views, shown on the row's metrics line.
    var tallies: [PluginScreenTally] = []
    /// One line for a pinned session's row in Pinned; every detail elsewhere.
    var layout = SessionRowView.Layout.full

    /// The layout the row draws: a full row listed in a lead's card (depth 2) is compact.
    var rowLayout: SessionRowView.Layout {
        layout == .full && entry.depth >= 2 ? .compact : layout
    }

    func status(of session: Session) -> SessionStatusKind {
        statuses[session.id] ?? SessionStatusKind.resolve(session: session, seenAt: nil)
    }

    func lockBadge(of session: Session) -> ScopedLockState {
        lockBadges[session.id] ?? .none
    }

    /// Lock badges for the sessions an entry draws. Read in `updateProperties()`,
    /// so a lock or unlock reconfigures the row.
    @MainActor
    static func lockBadges(
        of entry: SessionListEntry,
        target: (Session) -> ScopedLockTarget?
    ) -> [String: ScopedLockState] {
        var badges: [String: ScopedLockState] = [:]
        for session in drawnSessions(of: entry) {
            guard let target = target(session) else { continue }
            let badge = ScopedLockService.shared.badge(target)
            if badge != .none { badges[session.id] = badge }
        }
        return badges
    }

    /// Every session whose status the entry draws.
    static func drawnSessions(of entry: SessionListEntry) -> [Session] {
        var sessions = [entry.session]
        if let thread = entry.thread {
            sessions.append(contentsOf: thread.members)
        }
        if let root = entry.outsideRoot {
            sessions.append(root)
        }
        return sessions
    }

    /// A row's values from its server's stores. `workspaceContext` names the
    /// row's workspace (All Sessions); `foreignWorkspaceName` names a drawn
    /// session's workspace when it is not the list's own.
    @MainActor
    static func make(
        entry: SessionListEntry,
        connection: ServerConnection,
        workspaceContext: String? = nil,
        foreignWorkspaceName: (Session) -> String? = { _ in nil },
        searchSnippet: AttributedString?,
        lockTarget: (Session) -> ScopedLockTarget?,
        callBadge: SessionRowCallBadge? = nil,
        tallies: [PluginScreenTally] = []
    ) -> Self {
        var statuses: [String: SessionStatusKind] = [:]
        var askCounts: [String: Int] = [:]
        var foreignNames: [String: String] = [:]
        for session in Self.drawnSessions(of: entry) {
            let askCount = connection.sessionListAskCount(for: session.id)
            askCounts[session.id] = askCount
            statuses[session.id] = SessionStatusKind.resolve(
                session: session,
                pendingAskCount: askCount,
                seenAt: connection.sessionStore.seenAt(for: session.id)
            )
            if let name = foreignWorkspaceName(session) {
                foreignNames[session.id] = name
            }
        }
        let session = entry.session
        return Self(
            entry: entry,
            presentation: SessionRowPresentationBuilder.make(
                session: session,
                pendingAskCount: connection.sessionListAskCount(for: session.id),
                pendingAsk: connection.askRequestStore.pending(for: session.id),
                workspaceContext: workspaceContext,
                seenAt: connection.sessionStore.seenAt(for: session.id),
                searchSnippet: searchSnippet,
                catalogModels: connection.chatState.cachedModels
            ),
            statuses: statuses,
            askCounts: askCounts,
            expiredFailures: entry.thread?.expiredFailures { connection.sessionStore.seenAt(for: $0.id) } ?? [],
            foreignWorkspaceNames: foreignNames,
            lockBadges: Self.lockBadges(of: entry, target: lockTarget),
            isDurable: connection.showsDurableMark(for: session),
            callBadge: callBadge,
            hasPlaces: connection.hasPlaces,
            projectIcon: ProjectIcons.icon(of: session.workspaceId, on: connection),
            tallies: tallies
        )
    }
}

extension ServerConnection {
    /// What goes on in a workspace's listed sessions, for a row that names it. A locked session is not counted.
    func sidebarStatus(ofWorkspace id: String) -> WorkspaceSidebarSessionStatus {
        WorkspaceSidebarSessionStatus(
            sessions: sessionStore.listProjectionSessions(workspaceId: id).filter { session in
                currentServerId.map { scopedLocks.isLocked(.session(session, serverId: $0)) } != true
            },
            pendingAskCountForSession: { self.sessionListAskCount(for: $0) }
        )
    }

    /// Questions and extension dialogs waiting on a session, as its list row counts them.
    func sessionListAskCount(for sessionId: String) -> Int {
        SessionListAttentionMerger.askCount(
            listCount: sessionStore.listPendingAskCount(for: sessionId),
            hasPendingAsk: askRequestStore.hasPending(for: sessionId),
            hasPendingExtensionDialog: extensionDialogs.hasPending(for: sessionId)
        )
    }
}

// MARK: - Collection

/// What a session list animates: a pass that lists the same rows in the same sections only reconfigures
/// them, and a row configured inside an animated update can be drawn squeezed into the height the cell
/// had (see `SessionRowView.arrangeDetailRows`). A row that is inserted, removed, or listed elsewhere
/// moves, and that animates.
enum SessionListSnapshotStructure {
    static func movesRows<Section: Hashable & Sendable, Item: Hashable & Sendable>(
        from applied: NSDiffableDataSourceSnapshot<Section, Item>,
        to next: NSDiffableDataSourceSnapshot<Section, Item>
    ) -> Bool {
        // Sections first: `itemIdentifiers(inSection:)` traps for a section the snapshot does not hold.
        guard applied.sectionIdentifiers == next.sectionIdentifiers else { return true }
        return next.sectionIdentifiers.contains {
            applied.itemIdentifiers(inSection: $0) != next.itemIdentifiers(inSection: $0)
        }
    }
}

/// A session list's collection view: the list layout, the diffable data
/// source, the values each cell and header draws, and the row taps, trailing
/// swipes, and long-press menu. Session rows draw `SessionListRowContent`;
/// every other row (a prompt, a state, a local session) is the list's own
/// `Row`, drawn by `configureRow`. The list builds a `Snapshot` in
/// `updateProperties()` and applies it; only items whose values changed
/// reconfigure, and a theme, row-appearance, or icon-cache change reconfigures
/// them all.
@MainActor
final class SessionListCollection<
    Section: Hashable & Sendable,
    Item: Hashable & Sendable,
    Row: Equatable,
    Toggle: Equatable
>: NSObject, UICollectionViewDelegate, UICollectionViewDragDelegate {
    typealias Header = SessionListSectionHeader<Toggle>

    /// One pass's sections and items and what each draws.
    struct Snapshot {
        enum Cell {
            case session(SessionListRowContent)
            /// The fold row of an open thread's stopped members.
            case stoppedFold(SessionThreadStoppedFold, depth: Int)
            /// Pinned's fold row of the pins past its first few.
            case pinnedFold(count: Int, isOpen: Bool)
            /// A pinned thing's row (`PinsSection.configureThing`).
            case pinnedThing(PinsSection.Row)
            case row(Row)

            /// The cell of a list entry: its fold row, or the session row `content` makes.
            static func entry(_ entry: SessionListEntry, content: (SessionListEntry) -> SessionListRowContent?) -> Self? {
                if let fold = entry.stoppedFold { return .stoppedFold(fold, depth: entry.depth) }
                return content(entry).map(Self.session)
            }
        }

        /// What a fold row folds: a thread's stopped members, or Pinned's later pins.
        fileprivate enum Fold: Equatable {
            case stoppedMembers(SessionThreadStoppedFold, depth: Int)
            case pinned(count: Int, isOpen: Bool)
        }

        fileprivate var items = NSDiffableDataSourceSnapshot<Section, Item>()
        fileprivate var sessions: [Item: SessionListRowContent] = [:]
        fileprivate var folds: [Item: Fold] = [:]
        fileprivate var things: [Item: PinsSection.Row] = [:]
        fileprivate var rows: [Item: Row] = [:]
        fileprivate var headers: [Section: Header] = [:]
        /// Pinned's section, and the pin each of its pinned rows is: Edit mode
        /// removes and moves those rows, and only them.
        fileprivate var pinnedSection: Section?
        fileprivate var pinIds: [Item: String] = [:]

        /// A section, with its header when it has one.
        mutating func appendSection(_ section: Section, header: Header? = nil) {
            items.appendSections([section])
            headers[section] = header
        }

        /// A section holding one row that is not a session: a prompt or a state.
        mutating func appendSection(_ section: Section, item: Item, row: Row) {
            appendSection(section)
            items.appendItems([item], toSection: section)
            rows[item] = row
        }

        /// Rows in order. A diffable snapshot traps on a repeated item, so a
        /// repeat is skipped before its values are made; so is an element
        /// with no cell.
        mutating func append<Element>(
            _ elements: [Element],
            to section: Section,
            item: (Element) -> Item,
            cell: (Element) -> Cell?
        ) {
            var ids: [Item] = []
            ids.reserveCapacity(elements.count)
            for element in elements {
                let id = item(element)
                guard sessions[id] == nil, folds[id] == nil, things[id] == nil, rows[id] == nil else { continue }
                switch cell(element) {
                case .session(let content): sessions[id] = content
                case .stoppedFold(let fold, let depth): folds[id] = .stoppedMembers(fold, depth: depth)
                case .pinnedFold(let count, let isOpen): folds[id] = .pinned(count: count, isOpen: isOpen)
                case .pinnedThing(let row): things[id] = row
                case .row(let row): rows[id] = row
                case nil: continue
                }
                ids.append(id)
            }
            items.appendItems(ids, toSection: section)
        }

        /// Session rows in order, and the fold rows of open threads.
        mutating func append(
            sessions entries: [SessionListEntry],
            to section: Section,
            item: (String) -> Item,
            content: (SessionListEntry) -> SessionListRowContent?
        ) {
            append(entries, to: section, item: { item($0.id) }, cell: { Cell.entry($0, content: content) })
        }

        /// Pinned (`SessionListPinned`): its header with Edit, each listed pin's
        /// one-line row with its thread under it (`expand` opens the threads the
        /// list holds open), and the fold row of the pins past the first few.
        /// `item` names a row by its entry's or its thing's id; `foldItem` is the fold row; `thing` draws a
        /// pinned thing's row, by its pin.
        mutating func appendPinned(
            _ plan: SessionListPinned.Plan,
            isEditing: Bool,
            to section: Section,
            item: (String) -> Item,
            foldItem: Item,
            thing: (String) -> PinsSection.Row? = { _ in nil },
            expand: ([SessionListEntry]) -> [SessionListEntry],
            content: (SessionListEntry) -> SessionListRowContent?
        ) {
            appendSection(section, header: .pinned(isEditing: isEditing))
            pinnedSection = section
            // A session with a pinned row of its own lists once, at that row: a pinned
            // worker is not listed again as a child of its pinned lead (`threadRows`).
            let ownRows = plan.ownRowSessionIds
            func appendRows(_ rows: [SessionListPinned.Row]) {
                for row in rows {
                    let root: SessionListEntry
                    switch row.content {
                    case .session(let entry): root = entry
                    case .thing(let id):
                        pinIds[item(id)] = row.pinId
                        append([row.pinId], to: section, item: { _ in item(id) }, cell: { thing($0).map(Cell.pinnedThing) })
                        continue
                    }
                    pinIds[item(root.id)] = row.pinId
                    let entries = SessionListPinned.threadRows(expand([root]), rootID: root.id, listed: ownRows)
                    append(entries, to: section, item: { item($0.id) }, cell: { entry in
                        guard entry.id == root.id else { return Cell.entry(entry, content: content) }
                        return content(entry).map { pinned in
                            var pinned = pinned
                            pinned.layout = .pinned
                            return .session(pinned)
                        }
                    })
                }
            }
            appendRows(plan.leading)
            guard !plan.folded.isEmpty else { return }
            append([foldItem], to: section, item: { $0 }, cell: { _ in
                .pinnedFold(count: plan.folded.count, isOpen: plan.isFoldOpen)
            })
            if plan.isFoldOpen { appendRows(plan.folded) }
        }
    }

    let collectionView: UICollectionView
    let refreshControl = UIRefreshControl()
    /// Whether a row that is not a session takes a tap, and what the tap does.
    var isRowSelectable: (Row) -> Bool = { _ in false }
    var didSelectRow: (Row) -> Void = { _ in }
    /// The session a row of the list's own shows, for the session rows' swipe, menu and drag.
    var sessionOfRow: (Row) -> Session? = { _ in nil }
    /// The connection a session belongs to, for watching `inLists` chat views on visible rows.
    var connectionForSession: (Session) -> ServerConnection? = { _ in nil }
    /// Watches `oppi.chat` on visible session rows when their server lists an `inLists` chat view.
    let tallies = SessionListTalliesWatcher()
    /// A finger starts dragging the list (never a scroll the list made itself).
    var onUserScroll: () -> Void = {}
    /// The list's Pinned section (`SessionListPinsSection`): its header's Edit,
    /// and Edit mode's removals and moves of the pinned rows.
    weak var pins: PinsSection?
    /// Opens or closes Pinned's fold of the pins past its first few.
    var togglePinnedFold: () -> Void = {}

    private let root: AppRootEnvironment
    private let actions: SessionListRowActions
    private let iconAssetCache: () -> IconAssetCache?
    private let configureRow: (UICollectionViewListCell, Row) -> Void
    private let onToggle: (Toggle) -> Void
    private let leadingDragGuard = SessionListLeadingDragGuard()
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>?
    private var current = Snapshot()
    /// The saved row appearance (Settings, Sessions, Session Rows) and the
    /// theme the cells last drew.
    private var display = SessionRowDisplay.standard
    private var themeID: ThemeID?
    /// The icons' cache the rows on screen were configured with. A row draws its
    /// Agent's picture from it, so another cache is new configuration for every row.
    private var configuredIconAssetCache: IconAssetCache?
    private var hasApplied = false

    /// `iconAssetCache` is the list's server's, for saved-Agent Genmoji.
    /// `configureRow` draws a non-session row on a cell already given the
    /// list's background; `onToggle` runs an expandable header's toggle.
    init(
        root: AppRootEnvironment,
        appearance: UICollectionLayoutListConfiguration.Appearance,
        actions: SessionListRowActions,
        iconAssetCache: @escaping () -> IconAssetCache?,
        configureRow: @escaping (UICollectionViewListCell, Row) -> Void,
        onToggle: @escaping (Toggle) -> Void
    ) {
        self.root = root
        self.actions = actions
        self.iconAssetCache = iconAssetCache
        self.configureRow = configureRow
        self.onToggle = onToggle
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())
        super.init()
        collectionView.setCollectionViewLayout(makeLayout(appearance), animated: false)
        collectionView.delegate = self
        collectionView.dragDelegate = self
        // A row's height follows its content: Compact rejoins its details at a
        // narrower width, a search snippet, Thread strip, or lock appears, and
        // the row rearranges its stacks for all of those without the list
        // reconfiguring the item. Measure a cell again whenever its constraints
        // change, not only when its configuration does.
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        collectionView.keyboardDismissMode = .interactive
        collectionView.accessibilityIdentifier = "workspace.sessionList"
        collectionView.refreshControl = refreshControl
        // Pull-to-refresh needs the bounce even when the rows fit on screen.
        collectionView.alwaysBounceVertical = true
        leadingDragGuard.install(on: collectionView)
        installDataSource()
        tallies.onTalliesChanged = { [weak self] sessionId, next in
            self?.updateTallies(for: sessionId, to: next)
        }
    }

    /// Reconfigures only the row(s) whose tallies changed, without rebuilding the list snapshot.
    private func updateTallies(for sessionId: String, to next: [PluginScreenTally]) {
        guard let dataSource else { return }
        var changed: [Item] = []
        for (item, row) in current.sessions where row.entry.session.id == sessionId && row.tallies != next {
            var updated = row
            updated.tallies = next
            current.sessions[item] = updated
            changed.append(item)
        }
        guard !changed.isEmpty else { return }
        var snapshot = dataSource.snapshot()
        let existing = Set(snapshot.itemIdentifiers)
        let present = changed.filter(existing.contains)
        guard !present.isEmpty else { return }
        snapshot.reconfigureItems(present)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// Applies the pass's snapshot, animated once the list has rows on
    /// screen. Call from `updateProperties()`: the row appearance and theme
    /// read here are tracked.
    func apply(_ next: Snapshot) {
        guard let dataSource else { return }
        tallies.syncVisibleWatches(listed: Set(current.sessions.values.map(\.entry.session.id)))
        let display = root.sessionRows.display
        let themeID = root.themeStore.activeThemeID
        // A row draws its Agent's picture from the connection's icon cache, and a
        // launch can list its sessions from this device before the connection has
        // one: the rows drawn then keep the fallback symbol, because a row asks
        // that cache for the bytes and nothing would ask again. Read here, the
        // cache is also the input a screen's `updateProperties()` tracks, so
        // installing it reconfigures the rows that were drawn without it.
        let cache = iconAssetCache()
        let reconfigureAll = display != self.display || themeID != self.themeID
            || cache !== configuredIconAssetCache
        self.display = display
        self.themeID = themeID
        configuredIconAssetCache = cache

        var items = next.items
        let applied = dataSource.snapshot()
        let existing = Set(applied.itemIdentifiers)
        let changed = items.itemIdentifiers.filter { item in
            guard existing.contains(item) else { return false }
            if reconfigureAll || current.pinIds[item] != next.pinIds[item] { return true }
            if let session = next.sessions[item] { return current.sessions[item] != session }
            if let fold = next.folds[item] { return current.folds[item] != fold }
            if let thing = next.things[item] { return current.things[item] != thing }
            return current.rows[item] != next.rows[item]
        }
        let headersChanged = reconfigureAll || current.headers != next.headers
        let rowsMoved = SessionListSnapshotStructure.movesRows(from: applied, to: items)
        current = next
        items.reconfigureItems(changed)

        // A row that only streams new values (a working session's cost, tokens, and time) is
        // reconfigured in place; animating that pass configures it inside an animated update, where a
        // row can keep the height its cell had and draw squeezed. Rows animate when they move.
        let animated = hasApplied && rowsMoved && collectionView.window != nil
        hasApplied = true
        dataSource.apply(items, animatingDifferences: animated) { [weak self] in
            if headersChanged { self?.refreshVisibleHeaders() }
        }
    }

    /// Pinned's Edit mode. A row's reorder control moves rows only while the list has no drag
    /// delegate: with one, the control starts a drag that nothing drops. So Edit leaves out the
    /// rows' drag to a pane, which no row offers while editing, and Done brings it back.
    func setEditing(_ editing: Bool) {
        collectionView.isEditing = editing
        collectionView.dragDelegate = editing ? nil : self
    }

    /// Empties the list; the next snapshot applies without animation.
    func removeAll() {
        tallies.stopAll()
        current = Snapshot()
        hasApplied = false
        dataSource?.apply(NSDiffableDataSourceSnapshot<Section, Item>(), animatingDifferences: false)
    }

    /// Scrolls the first of `items` that the list holds to the top. False when it holds none.
    @discardableResult
    func scrollToTop(ofFirstOf items: [Item]) -> Bool {
        guard let dataSource, let indexPath = items.lazy.compactMap({ dataSource.indexPath(for: $0) }).first else {
            return false
        }
        collectionView.layoutIfNeeded()
        collectionView.scrollToItem(at: indexPath, at: .top, animated: false)
        return true
    }

    /// The first of `items` with a cell on screen (a confirmation's anchor).
    func cell(forFirstOf items: [Item]) -> UIView? {
        for item in items {
            if let indexPath = dataSource?.indexPath(for: item), let cell = collectionView.cellForItem(at: indexPath) {
                return cell
            }
        }
        return nil
    }

    /// A section has a header exactly when the snapshot gave it one. A plain
    /// list draws separators between session rows only, never under a
    /// prompt or state row.
    private func makeLayout(_ appearance: UICollectionLayoutListConfiguration.Appearance) -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { [weak self] index, environment in
            var configuration = UICollectionLayoutListConfiguration(appearance: appearance)
            configuration.backgroundColor = .clear
            let hasHeader = self?.dataSource?.sectionIdentifier(for: index)
                .flatMap { self?.current.headers[$0] } != nil
            configuration.headerMode = hasHeader ? .supplementary : .none
            if appearance == .plain {
                configuration.showsSeparators = hasHeader
            }
            configuration.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
                self?.trailingSwipe(at: indexPath)
            }
            return NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
        }
    }

    private func installDataSource() {
        let configureSession = { [weak self] (cell: UICollectionViewListCell, item: Item) in
            guard let self, let row = current.sessions[item] else { return }
            cell.contentConfiguration = SessionListEntryConfiguration(
                row: row,
                display: display,
                themeID: root.themeStore.activeThemeID,
                iconAssetCache: iconAssetCache(),
                actions: actions
            )
            cell.backgroundConfiguration = rowBackground()
            // No tap highlight, as the rows have always had none.
            cell.automaticallyUpdatesBackgroundConfiguration = false
            // A pointer over the row highlights it, which a tap never does. The
            // rows are plain and full width: the system's own shape fits them.
            cell.hoverStyle = UIHoverStyle(effect: .highlight)
        }
        // A cell keeps one row layout (`SessionRowView.Layout`): a pinned row has its own cells.
        let sessionCell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { cell, _, item in
            configureSession(cell, item)
        }
        // Edit mode removes and moves a pinned row (`PinsSection`).
        let pinnedCell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            configureSession(cell, item)
            cell.accessories = self?.current.pinIds[item].map { pinId in
                [
                    .delete(displayed: .whenEditing) { [weak self] in self?.pins?.removeWhileEditing(pinId) },
                    .reorder(displayed: .whenEditing),
                ]
            } ?? []
        }
        let thingCell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            guard let self, let row = current.things[item] else { return }
            cell.backgroundConfiguration = rowBackground()
            cell.automaticallyUpdatesBackgroundConfiguration = false
            pins?.configureThing(cell, row: row, palette: root.themeStore.activeThemeID.palette)
        }
        let rowCell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            guard let self, let row = current.rows[item] else { return }
            cell.accessibilityIdentifier = nil
            cell.accessories = []
            cell.backgroundConfiguration = rowBackground()
            cell.automaticallyUpdatesBackgroundConfiguration = false
            configureRow(cell, row)
        }
        let foldCell = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            guard let self, let fold = current.folds[item] else { return }
            // The fold's own control carries the identifier and the action; the cell is only its frame.
            cell.accessibilityIdentifier = nil
            cell.accessories = []
            let themeID = root.themeStore.activeThemeID
            let configuration: SessionListFoldConfiguration = switch fold {
            case .stoppedMembers(let fold, let depth):
                SessionListFoldConfiguration(row: .stoppedMembers(fold, depth: depth), themeID: themeID) { [actions] in
                    actions.toggleStoppedMembers(fold)
                }
            case .pinned(let count, let isOpen):
                SessionListFoldConfiguration(row: .pinned(count: count, isOpen: isOpen), themeID: themeID) { [weak self] in
                    self?.togglePinnedFold()
                }
            }
            cell.contentConfiguration = configuration
            cell.backgroundConfiguration = rowBackground()
            cell.automaticallyUpdatesBackgroundConfiguration = false
        }
        let dataSource = UICollectionViewDiffableDataSource<Section, Item>(
            collectionView: collectionView
        ) { [weak self] collectionView, indexPath, item in
            if let row = self?.current.sessions[item] {
                collectionView.dequeueConfiguredReusableCell(
                    using: row.layout == .pinned ? pinnedCell : sessionCell, for: indexPath, item: item
                )
            } else if self?.current.folds[item] != nil {
                collectionView.dequeueConfiguredReusableCell(using: foldCell, for: indexPath, item: item)
            } else if self?.current.things[item] != nil {
                collectionView.dequeueConfiguredReusableCell(using: thingCell, for: indexPath, item: item)
            } else {
                collectionView.dequeueConfiguredReusableCell(using: rowCell, for: indexPath, item: item)
            }
        }
        let header = UICollectionView.SupplementaryRegistration<SessionListSectionHeaderView>(
            elementKind: SessionListSectionHeaderView.elementKind
        ) { [weak self] view, _, indexPath in
            self?.configure(view, at: indexPath)
        }
        dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
            collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }
        // Edit mode moves Pinned's rows, within Pinned (`targetIndexPathForMove`).
        dataSource.reorderingHandlers.canReorderItem = { [weak self] item in
            self?.pins?.isEditing == true && self?.current.pinIds[item] != nil
        }
        dataSource.reorderingHandlers.didReorder = { [weak self] transaction in
            guard let self, let section = current.pinnedSection,
                  transaction.finalSnapshot.sectionIdentifiers.contains(section) else { return }
            let order = transaction.finalSnapshot.itemIdentifiers(inSection: section).compactMap { current.pinIds[$0] }
            pins?.didReorder([order])
        }
        self.dataSource = dataSource
    }

    private func rowBackground() -> UIBackgroundConfiguration {
        var background = UIBackgroundConfiguration.listCell()
        background.backgroundColor = root.themeStore.backgroundColor
        return background
    }

    private func configure(_ view: SessionListSectionHeaderView, at indexPath: IndexPath) {
        guard let section = dataSource?.sectionIdentifier(for: indexPath.section),
              let header = current.headers[section] else { return }
        let palette = root.themeStore.activeThemeID.palette
        view.accessories = []
        switch header {
        case .title(let title):
            view.configure(title: title, palette: palette)
        case .pinned(let isEditing):
            view.configure(title: String(localized: "Pinned"), palette: palette)
            // The pins section's one Edit button, Done while editing.
            let edit = pins?.editAccessory(.init(isCollapsed: false, isEditing: isEditing, count: 0), palette: palette)
            view.accessories = edit.map { [$0] } ?? []
        case .group(let title, let detail, let isExpanded, let accessibilityIdentifier, let toggle):
            view.configure(
                title: title,
                detail: detail,
                isExpanded: isExpanded,
                accessibilityIdentifier: accessibilityIdentifier,
                palette: palette
            ) { [weak self] in
                self?.onToggle(toggle)
            }
        }
    }

    private func refreshVisibleHeaders() {
        let kind = SessionListSectionHeaderView.elementKind
        for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: kind) {
            guard let view = collectionView.supplementaryView(forElementKind: kind, at: indexPath)
                as? SessionListSectionHeaderView else { continue }
            configure(view, at: indexPath)
        }
    }

    private func session(at indexPath: IndexPath) -> Session? {
        guard let item = dataSource?.itemIdentifier(for: indexPath) else { return nil }
        return current.sessions[item]?.entry.session ?? current.rows[item].flatMap(sessionOfRow)
    }

    /// The pin whose thing the row at `indexPath` is.
    private func thingPin(at indexPath: IndexPath) -> String? {
        dataSource?.itemIdentifier(for: indexPath).flatMap { current.things[$0]?.id }
    }

    /// A row in Pinned's Edit mode has none: Edit removes and moves pins.
    private func trailingSwipe(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        if let pin = thingPin(at: indexPath) { return pins?.trailingSwipe(pinId: pin) }
        guard pins?.isEditing != true, let session = session(at: indexPath) else { return nil }
        return SessionListRowMenus.trailingSwipe(
            for: session,
            actions: actions,
            palette: root.themeStore.activeThemeID.palette
        )
    }

    // MARK: UICollectionViewDelegate

    func collectionView(
        _ collectionView: UICollectionView,
        willDisplay cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        guard let item = dataSource?.itemIdentifier(for: indexPath),
              let row = current.sessions[item],
              row.rowLayout == .full else { return }
        let session = row.entry.session
        tallies.willDisplay(cell: cell, sessionId: session.id, connection: connectionForSession(session))
    }

    func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        tallies.didEndDisplaying(cell: cell)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        onUserScroll()
    }

    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        guard let item = dataSource?.itemIdentifier(for: indexPath) else { return false }
        if current.sessions[item] != nil || current.things[item] != nil { return true }
        // The fold row is a button of its own; the list never selects it.
        if current.folds[item] != nil { return false }
        return current.rows[item].map(isRowSelectable) ?? false
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let item = dataSource?.itemIdentifier(for: indexPath) else { return }
        if let session = current.sessions[item]?.entry.session {
            actions.open(session)
        } else if let pin = current.things[item]?.id {
            pins?.select(pin)
        } else if let row = current.rows[item], isRowSelectable(row) {
            didSelectRow(row)
        }
    }

    /// A session row lifts as its chat (`SessionListRowActions.dragItem`), so a
    /// drop on a pane's edge opens that chat there, as the row's pane menu does.
    func collectionView(
        _ collectionView: UICollectionView,
        itemsForBeginning session: UIDragSession,
        at indexPath: IndexPath
    ) -> [UIDragItem] {
        if let pin = thingPin(at: indexPath) { return pins?.dragItems(pinId: pin) ?? [] }
        guard let row = self.session(at: indexPath), let item = actions.dragItem(row) else { return [] }
        return [item]
    }

    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        if indexPaths.count == 1, let pin = thingPin(at: indexPaths[0]) { return pins?.contextMenu(pinId: pin) }
        guard pins?.isEditing != true, indexPaths.count == 1, let indexPath = indexPaths.first,
              let session = session(at: indexPath) else {
            return nil
        }
        return SessionListRowMenus.contextMenu(for: session, actions: actions, in: collectionView)
    }

    /// Edit mode moves a pinned row only among Pinned's rows.
    func collectionView(
        _ collectionView: UICollectionView,
        targetIndexPathForMoveOfItemFromOriginalIndexPath originalIndexPath: IndexPath,
        atCurrentIndexPath currentIndexPath: IndexPath,
        toProposedIndexPath proposedIndexPath: IndexPath
    ) -> IndexPath {
        guard proposedIndexPath.section != originalIndexPath.section else { return proposedIndexPath }
        let last = collectionView.numberOfItems(inSection: originalIndexPath.section) - 1
        return IndexPath(item: proposedIndexPath.section < originalIndexPath.section ? 0 : last, section: originalIndexPath.section)
    }
}

/// A session-list section's header: a plain title ("Your Turn"), Pinned's
/// title with its Edit (Done while editing), or an expandable group (a
/// stopped day) whose `toggle` the list runs on a tap. `detail` is a count
/// shown before the chevron.
enum SessionListSectionHeader<Toggle: Equatable>: Equatable {
    case title(String)
    case pinned(isEditing: Bool)
    case group(title: String, detail: String? = nil, isExpanded: Bool, accessibilityIdentifier: String?, toggle: Toggle)
}

// MARK: - Search

extension ScreenSearchController {
    /// Keeps a session list's saved search (`SceneNavigation`, kept across
    /// pushes) in step with this bar: typing and presenting write it, and
    /// `show(_:toolbar:)` puts it back on the bar.
    func bind(
        get: @escaping () -> SessionListSearchNavigationPersistence.State,
        set: @escaping (SessionListSearchNavigationPersistence.State) -> Void
    ) {
        onTextChange = { text in
            var next = get()
            guard next.searchText != text else { return }
            next.searchText = text
            set(next)
        }
        onPresentationChange = { presented in
            var next = get()
            guard next.isSearchPresented != presented else { return }
            next.isSearchPresented = presented
            set(next)
        }
    }

    /// The saved search on the bar. While Now Playing shares the bottom bar,
    /// searching keeps the navigation bar in place.
    func show(_ state: SessionListSearchNavigationPersistence.State, toolbar: InAppNowPlayingChrome.SessionListToolbar) {
        searchController.hidesNavigationBarDuringPresentation = !toolbar.avoidsHidingContentWhileSearching
        setText(state.searchText)
        setPresented(state.isSearchPresented)
    }
}

extension SessionSearchStore {
    /// A list's matches for `query`: its sessions by name (and
    /// `extraCandidates`), then the server's content matches; nil without a
    /// query. A content match would say what a locked session contains, so
    /// locked sessions match by name only; one deleted since the search is no
    /// match at all, for its lock is gone (`isDeleted`).
    @MainActor
    func sessionListMatches(
        localSessions: [Session],
        query: String,
        serverId: String?,
        connection: ServerConnection?,
        extraCandidates: (Session) -> [String?] = { _ in [] }
    ) -> [SessionListSearchPresentation.Match]? {
        SessionListSearchPresentation.flattenedMatches(
            localSessions: localSessions,
            query: query,
            extraCandidates: extraCandidates,
            serverResults: results.filter { result in
                if let askedAt = askedAt(for: result.sessionId),
                   connection?.isDeleted(result, askedAt: askedAt) == true { return false }
                guard let session = result.session, let serverId else { return true }
                return !ScopedLockService.shared.isLocked(.session(session, serverId: serverId))
            },
            completedServerQuery: completedServerQuery,
            activeServerQuery: activeServerQuery,
            snippetsBySessionId: snippetsBySessionId
        )
    }
}

// MARK: - Swipes and menu

/// Long-press menu (Open, Dismiss, Stop/Resume, Lock/Unlock, Pin/Unpin, Copy
/// Session ID, Delete) and trailing swipes for every session row. Swipe left is
/// lifecycle, then Pin: full swipe stops; a stopped row offers Resume and
/// Delete with no full swipe, so a swipe never starts or deletes a session
/// without a deliberate tap. A row that stopped on an error offers Dismiss
/// first, where its server can dismiss. Pin (or Unpin) pins the row's one session, a
/// thread member's too, never its thread. There
/// is no leading swipe: a row's leading-edge drag belongs to the workspace
/// drawer, and Lock/Unlock lives only in the long-press menu. The list's
/// `SessionListRowActions` is the owner of every action.
@MainActor
enum SessionListRowMenus {
    /// Stop anything not stopped (idle included); Resume or Delete a stopped
    /// session. Swipe buttons are filled glyphs on a tinted background.
    static func trailingSwipe(
        for session: Session,
        actions: SessionListRowActions,
        palette: ThemePalette,
        locks: ScopedLockService = .shared
    ) -> UISwipeActionsConfiguration {
        if let archive = archiveAction(session, actions, locks: locks) {
            let configuration = UISwipeActionsConfiguration(actions: [
                swipeButton("Archive", symbol: IconRole.entityArchive.appleName, color: palette.ui.orange, action: archive),
            ] + (actions.pin(session).map { [$0.swipeAction(color: palette.ui.yellow)] } ?? []))
            // Only the computer restores one, so a swipe alone never archives.
            configuration.performsFirstActionWithFullSwipe = false
            return configuration
        }
        let isStopped = session.status == .stopped
        var buttons: [UIContextualAction] = []
        // UIContextualAction has no public accessibilityIdentifier: UI tests
        // find these by their visible titles after the swipe.
        if let dismiss = dismissAction(session, actions, locks: locks) {
            buttons.append(swipeButton("Dismiss", symbol: "xmark", color: palette.ui.blue, action: dismiss))
        }
        if isStopped {
            if let resume = resumeAction(session, actions, locks: locks) {
                buttons.append(swipeButton("Resume", symbol: "play.fill", color: palette.ui.green, action: resume))
            }
            if let delete = deleteAction(session, actions, locks: locks) {
                // Delete only asks (the confirmation deletes), so it is not destructive here.
                buttons.append(swipeButton("Delete", symbol: "trash.fill", color: palette.ui.red, action: delete))
            }
        } else if let stop = stopAction(session, actions, locks: locks) {
            buttons.append(swipeButton("Stop", symbol: "stop.fill", color: palette.ui.orange, action: stop))
        }
        if let pin = actions.pin(session) {
            buttons.append(pin.swipeAction(color: palette.ui.yellow))
        }
        let configuration = UISwipeActionsConfiguration(actions: buttons)
        // Without Stop only Pin is left, which a pull alone should not do.
        configuration.performsFirstActionWithFullSwipe = !isStopped && actions.stop != nil
        return configuration
    }

    /// `list` is the list the menu opens in; its window shows the menu's
    /// confirmations.
    static func contextMenu(
        for session: Session,
        actions: SessionListRowActions,
        in list: UIView,
        locks: ScopedLockService = .shared
    ) -> UIContextMenuConfiguration {
        UIContextMenuConfiguration(identifier: session.id as NSString, previewProvider: nil) { [weak list] _ in
            guard let list else { return nil }
            return menu(for: session, actions: actions, in: list, locks: locks)
        }
    }

    /// System menu rows: plain outline symbols, no tint, like Mail and Files.
    static func menu(
        for session: Session,
        actions: SessionListRowActions,
        in list: UIView,
        locks: ScopedLockService = .shared
    ) -> UIMenu {
        var main: [UIMenuElement] = [
            UIAction(title: String(localized: "Open"), image: UIImage(systemName: "bubble.left.and.text.bubble.right")) { _ in
                actions.open(session)
            },
        ]
        let archive = archiveAction(session, actions, locks: locks)
        if archive == nil, let dismiss = dismissAction(session, actions, locks: locks) {
            main.append(menuAction("Dismiss", symbol: "xmark.circle", id: "session.dismiss.\(session.id)", action: dismiss))
        }
        if archive != nil {
            // Its server rests and wakes a session by itself.
        } else if session.status == .stopped {
            if let resume = resumeAction(session, actions, locks: locks) {
                main.append(menuAction("Resume", symbol: "play.circle", id: "session.resume.\(session.id)", action: resume))
            }
        } else if let stop = stopAction(session, actions, locks: locks) {
            main.append(menuAction("Stop", symbol: "stop.circle", id: "session.stop.\(session.id)", action: stop))
        }
        if let rename = renameAction(session, actions, locks: locks) {
            main.append(menuAction("Rename", symbol: IconRole.actionRename.appleName, id: "session.rename.\(session.id)", action: rename))
        }
        if let target = actions.lockTarget(session) {
            main.append(lockAction(target, sessionId: session.id, locks: locks))
        }
        if let pin = actions.pin(session) {
            main.append(pin.action)
        }
        let panes = actions.paneItems(session)
        let copy = menuAction("Copy Session ID", symbol: "doc.on.doc", id: "session.copyId.\(session.id)") {
            UIPasteboard.general.string = session.id
            AppHaptics.impact(style: .light, intensity: 0.8)
            TransientConfirmationPill.show(String(localized: "Session ID Copied"), in: list)
        }
        // Inline groups draw a divider between them: the chat's own actions,
        // the panes it can open in, then Copy and Delete.
        var groups: [UIMenu] = [UIMenu(options: .displayInline, children: main)]
        if !panes.isEmpty {
            groups.append(UIMenu(options: .displayInline, children: panes.map(\.element)))
        }
        var last: [UIMenuElement] = [copy]
        if let archive {
            last.append(menuAction("Archive", symbol: IconRole.entityArchive.appleName, id: "session.archive.\(session.id)", action: archive))
        } else if session.status == .stopped, let delete = deleteAction(session, actions, locks: locks) {
            let deleteAction = menuAction("Delete", symbol: "trash", id: "session.menuDelete.\(session.id)", action: delete)
            deleteAction.attributes = .destructive
            last.append(deleteAction)
        }
        groups.append(UIMenu(options: .displayInline, children: last))
        return UIMenu(children: groups)
    }

    /// VoiceOver custom actions mirroring the row's trailing swipes, with the same lock gate.
    static func accessibilityActions(
        for session: Session, actions: SessionListRowActions, locks: ScopedLockService = .shared
    ) -> [UIAccessibilityCustomAction] {
        func vo(_ title: String, _ run: @escaping @MainActor () -> Void) -> UIAccessibilityCustomAction {
            UIAccessibilityCustomAction(name: title) { _ in run(); return true }
        }
        var result: [UIAccessibilityCustomAction] = []
        if let archive = archiveAction(session, actions, locks: locks) {
            result.append(vo(ServerPlaceWords.archiveSession, archive))
        } else {
            if let dismiss = dismissAction(session, actions, locks: locks) { result.append(vo(String(localized: "Dismiss"), dismiss)) }
            if session.status == .stopped {
                if let resume = resumeAction(session, actions, locks: locks) { result.append(vo(String(localized: "Resume"), resume)) }
                if let delete = deleteAction(session, actions, locks: locks) { result.append(vo(String(localized: "Delete"), delete)) }
            } else if let stop = stopAction(session, actions, locks: locks) {
                result.append(vo(String(localized: "Stop"), stop))
            }
        }
        if let pin = actions.pin(session)?.accessibilityAction { result.append(pin) }
        return result
    }

    /// Runs `action` only once `session` (including any parent, workspace, or server lock) is unlocked;
    /// cancelled or refused authentication does nothing.
    private static func gated(
        _ session: Session, _ actions: SessionListRowActions, locks: ScopedLockService, perform action: @escaping () -> Void
    ) -> @MainActor () -> Void {
        { @MainActor in
            guard let target = actions.lockTarget(session) else { action(); return }
            if locks.gate(target, onUnlock: { action() }) { action() }
        }
    }

    private static func renameAction(_ session: Session, _ actions: SessionListRowActions, locks: ScopedLockService) -> (@MainActor () -> Void)? {
        actions.rename(session).map { gated(session, actions, locks: locks, perform: $0) }
    }

    private static func archiveAction(_ session: Session, _ actions: SessionListRowActions, locks: ScopedLockService) -> (@MainActor () -> Void)? {
        actions.archive(session).map { gated(session, actions, locks: locks, perform: $0) }
    }

    private static func deleteAction(_ session: Session, _ actions: SessionListRowActions, locks: ScopedLockService) -> (@MainActor () -> Void)? {
        actions.delete(session).map { gated(session, actions, locks: locks, perform: $0) }
    }

    private static func stopAction(_ session: Session, _ actions: SessionListRowActions, locks: ScopedLockService) -> (@MainActor () -> Void)? {
        actions.stop.map { stop in gated(session, actions, locks: locks) { stop(session) } }
    }

    /// Dismiss only for a session that stopped on an error, on a server that can dismiss.
    private static func dismissAction(_ session: Session, _ actions: SessionListRowActions, locks: ScopedLockService) -> (@MainActor () -> Void)? {
        guard session.stoppedErrorReason != nil, let dismiss = actions.dismiss(session) else { return nil }
        return gated(session, actions, locks: locks, perform: dismiss)
    }

    /// Incognito sessions cannot resume, nor can a session its server no longer runs.
    private static func resumeAction(_ session: Session, _ actions: SessionListRowActions, locks: ScopedLockService) -> (@MainActor () -> Void)? {
        guard session.status == .stopped, session.ephemeral != true, actions.resumes(session),
              let resume = actions.resume else { return nil }
        return gated(session, actions, locks: locks) { resume(session) }
    }

    /// Lock never asks; Unlock removes the lock and asks for device authentication.
    private static func lockAction(_ target: ScopedLockTarget, sessionId: String, locks: ScopedLockService) -> UIAction {
        let scope = target.scope
        if locks.isFlagged(scope) {
            return menuAction("Unlock", symbol: IconRole.actionUnlock.appleName, id: "session.unlock.\(sessionId)") {
                Task { _ = await locks.removeLock(scope) }
            }
        }
        return menuAction("Lock", symbol: IconRole.actionLock.appleName, id: "session.lock.\(sessionId)") {
            // What a page says of a session it lists is no record of where it is.
            let workspace = target.workspaceIsHint ? locks.sessionLookup(target.serverId, sessionId)?.workspaceId : target.workspaceId
            locks.lock(scope, workspaceId: workspace)
        }
    }

    private static func menuAction(
        _ title: String.LocalizationValue,
        symbol: String,
        id: String,
        action: @escaping @MainActor () -> Void
    ) -> UIAction {
        let item = UIAction(title: String(localized: title), image: UIImage(systemName: symbol)) { _ in action() }
        item.accessibilityIdentifier = id
        return item
    }

    private static func swipeButton(
        _ title: String.LocalizationValue,
        symbol: String,
        color: UIColor,
        action: @escaping @MainActor () -> Void
    ) -> UIContextualAction {
        let button = UIContextualAction(style: .normal, title: String(localized: title)) { _, _, completion in
            action()
            completion(true)
        }
        button.image = UIImage(systemName: symbol)
        button.backgroundColor = color
        return button
    }
}

// MARK: - Leading drag

/// Keeps a row's leading-edge drag from opening it. There is no leading swipe,
/// so nothing claims a rightward drag and the cell would select on touch-up.
/// This pan claims it alongside every other recognizer (vertical scroll, the
/// trailing swipe and its swipe-back close, the workspace drawer's edge pan)
/// and cancels the cell's touch, the way the SwiftUI row's tap recognizer
/// failed once the touch became a drag. A tap still selects.
@MainActor
final class SessionListLeadingDragGuard: NSObject, UIGestureRecognizerDelegate {
    private let pan = UIPanGestureRecognizer()

    func install(on collectionView: UICollectionView) {
        pan.delegate = self
        pan.cancelsTouchesInView = true
        collectionView.addGestureRecognizer(pan)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let view = pan.view else { return false }
        let velocity = pan.velocity(in: view)
        let leading: CGFloat = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        return velocity.x * leading > 0 && abs(velocity.x) > abs(velocity.y)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

// MARK: - Section headers

/// A session-list section header: a plain title ("Your Turn"), or an
/// expandable group (a stopped day) that is one button with its title,
/// an optional count, an Expanded/Collapsed value, and a chevron. The list
/// puts Pinned's Edit beside its title as a cell accessory.
///
/// A list cell, not a plain reusable view: the list lays a header out across the
/// full width of the list, which on iPad runs under the sidebar, and sets a plain
/// reusable view's margins from that frame. Its safe-area inset then counted twice
/// and went stale when the sidebar toggled, which left the title mid-screen. A list
/// cell's content margins stay level with the rows' own at any width.
final class SessionListSectionHeaderView: UICollectionViewListCell {
    static let elementKind = UICollectionView.elementKindSectionHeader

    /// Covers the header for an expandable group; hidden for a titled one.
    private let button = UIButton(type: .custom)
    private let row = UIStackView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let chevron = UIImageView()
    private var onToggle: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        let header = UIListContentConfiguration.header()
        titleLabel.font = header.textProperties.font
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption1, scale: .default)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        detailLabel.font = .preferredFont(forTextStyle: .caption1)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.setContentHuggingPriority(.required, for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addArrangedSubview(titleLabel)
        row.addArrangedSubview(detailLabel)
        row.addArrangedSubview(chevron)
        row.alignment = .center
        row.spacing = 8
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        button.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        contentView.addSubview(button)
        button.addAction(UIAction { [weak self] _ in self?.onToggle?() }, for: .touchUpInside)

        let margins = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: contentView.topAnchor),
            button.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            button.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            row.topAnchor.constraint(equalTo: margins.topAnchor),
            row.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
        ])
        contentView.directionalLayoutMargins.top = header.directionalLayoutMargins.top
        contentView.directionalLayoutMargins.bottom = header.directionalLayoutMargins.bottom
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// A titled header. Reuse clears the expandable state.
    func configure(title: String, palette: ThemePalette) {
        apply(title: title, palette: palette)
        onToggle = nil
        detailLabel.setHiddenIfChanged(true)
        chevron.setHiddenIfChanged(true)
        button.setHiddenIfChanged(true)
        button.accessibilityIdentifier = nil
        button.accessibilityValue = nil
        row.accessibilityElementsHidden = false
        titleLabel.accessibilityTraits = .header
    }

    /// An expandable group header: the whole header toggles the group, for
    /// touch and accessibility activation alike. `detail` (a count) sits
    /// before the chevron.
    func configure(
        title: String,
        detail: String? = nil,
        isExpanded: Bool,
        accessibilityIdentifier: String?,
        palette: ThemePalette,
        onToggle: @escaping () -> Void
    ) {
        apply(title: title, palette: palette)
        self.onToggle = onToggle
        detailLabel.text = detail
        detailLabel.textColor = palette.ui.comment
        detailLabel.setHiddenIfChanged(detail == nil)
        chevron.setHiddenIfChanged(false)
        chevron.image = UIImage(systemName: isExpanded ? "chevron.down" : "chevron.right")
        chevron.tintColor = palette.ui.comment
        button.setHiddenIfChanged(false)
        button.accessibilityLabel = detail.map { "\(title), \($0)" } ?? title
        button.accessibilityValue = isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed")
        button.accessibilityIdentifier = accessibilityIdentifier
        // The button speaks for the row beneath it.
        row.accessibilityElementsHidden = true
    }

    private func apply(title: String, palette: ThemePalette) {
        titleLabel.text = title
        // SwiftUI's section header color; the chevron and count keep the theme's.
        titleLabel.textColor = .secondaryLabel
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = palette.ui.bg
        backgroundConfiguration = background
        automaticallyUpdatesBackgroundConfiguration = false
    }
}

// MARK: - Bar items

/// Bar items the session lists share, in UIKit. On the Duo's vertical rail an
/// item prefers the rail (`axisBehavior`) and keeps its overflow rank
/// (`visibilityPriority` from `VerticalRailItemPriority`); a top-leading item
/// stays in the horizontal bar.
@MainActor
enum SessionListBarItems {
    /// Whether the system places a vertical bar for these traits.
    static func joinsRail(_ traits: UITraitCollection) -> Bool {
        SystemVerticalBar.traitIsActive(traits)
    }

    /// The tint of a rail control. SwiftUI toolbar buttons on the vertical rail
    /// ignored `.foregroundStyle(.themeFg)` and drew in the app tint
    /// (`.tint(.themeBlue)`); only a menu label or a static label stayed
    /// `themeFg`. Horizontal bars honor the foreground style and keep `fg`.
    static func railTint(_ palette: ThemePalette) -> UIColor {
        palette.ui.blue
    }

    /// Navigation outranks the frequent actions, and an accessory leaves first.
    static func railItem(_ item: UIBarButtonItem, priority: VerticalRailItemPriority) -> UIBarButtonItem {
        SystemVerticalBar.prefersRail(item)
        if #available(iOS 27.1, *) {
            item.visibilityPriority = switch priority {
            case .navigation: UIBarButtonItemVisibilityPriority(higherThan: .high)
            case .keep: .high
            case .overflowFirst: .low
            }
        }
        return item
    }

    /// Keeps a leading control in the top-left corner when a side rail exists.
    static func horizontalOnly(_ item: UIBarButtonItem) -> UIBarButtonItem {
        SystemVerticalBar.keepsHorizontal(item)
        return item
    }

    /// Folder for the trailing bottom-bar capsule. On the rail, `railTitle`
    /// makes it a labeled symbol so the system shows the folder and keeps the
    /// title for overflow.
    static func files(
        isEnabled: Bool,
        accessibilityLabel: String,
        railTitle: String?,
        palette: ThemePalette,
        action: @escaping () -> Void
    ) -> UIBarButtonItem {
        let item = UIBarButtonItem(
            title: railTitle,
            image: UIImage(systemName: "folder"),
            primaryAction: UIAction { _ in action() }
        )
        item.isEnabled = isEnabled
        // The rail draws the app tint; a disabled item dims itself.
        item.tintColor = railTitle != nil
            ? railTint(palette)
            : isEnabled ? palette.fg : palette.fgDim
        item.accessibilityLabel = accessibilityLabel
        item.accessibilityIdentifier = "workspace.files.open"
        return railTitle == nil ? item : railItem(item, priority: .keep)
    }

    /// Rail or horizontal bar: the bars rebuild when the vertical bar edge changes.
    static func updatesWithVerticalBarEdge(_ controller: UIViewController) {
        SystemVerticalBar.observeEdgeChanges(of: controller) { $0.setNeedsUpdateProperties() }
    }
}

extension UIViewController {
    /// This screen is the top of its navigation stack and nothing is moving it.
    /// The session lists keep their bottom bar (Message, Now Playing, Files)
    /// installed under a pushed chat, where a tap meant for the chat's composer
    /// can reach it; its actions run only while the list is in front.
    var isFrontOfNavigationStack: Bool {
        guard let navigationController else { return false }
        return navigationController.topViewController === self
            && navigationController.transitionCoordinator == nil
    }
}

/// A session list's Message and Now Playing controls. On the horizontal
/// bottom bar they are the Message capsule and the Now Playing pill, kept
/// across passes so they update in place instead of rebuilding the bar
/// item; on the vertical rail, labeled symbols. Each opens Quick Session,
/// dictation, or the player through the list's closures.
@MainActor
final class SessionListBottomBar {
    /// The Message capsule, once the horizontal bar has asked for it.
    private(set) var messageCapsule: SessionInboxMessageCapsule?
    private var pill: InAppNowPlayingPillView?
    private let root: AppRootEnvironment
    private let onStart: () -> Void
    private let onDictate: () -> Void
    private let onNowPlaying: () -> Void

    init(
        root: AppRootEnvironment,
        onStart: @escaping () -> Void,
        onDictate: @escaping () -> Void,
        onNowPlaying: @escaping () -> Void
    ) {
        self.root = root
        self.onStart = onStart
        self.onDictate = onDictate
        self.onNowPlaying = onNowPlaying
    }

    /// Brings the horizontal bar's capsule up to date, and the pill when
    /// Now Playing shows. Call from `updateProperties()`: the theme read here is tracked.
    func update(
        showsDictation: Bool,
        hasActivePlayback: Bool,
        toolbar: InAppNowPlayingChrome.SessionListToolbar,
        player: AudioPlayerService?,
        columnWidth: CGFloat,
        trailingReserve: CGFloat = SessionInboxComposeChrome.messageCapsuleFolderReserve,
        placeholder: String = SessionInboxComposeChrome.compactBarPlaceholder
    ) {
        let content = SessionInboxMessageCapsule.Content(
            showsDictation: showsDictation,
            hasActivePlayback: hasActivePlayback,
            columnWidth: columnWidth,
            trailingReserve: trailingReserve,
            placeholder: placeholder
        )
        let palette = root.themeStore.activeThemeID.palette
        if let messageCapsule {
            messageCapsule.apply(content, palette: palette)
        } else {
            let capsule = SessionInboxMessageCapsule(content: content, onStart: onStart, onDictate: onDictate)
            capsule.apply(content, palette: palette)
            messageCapsule = capsule
        }
        guard toolbar.showsNowPlayingPill, let player else { return }
        if let pill {
            pill.update(audioPlayer: player, density: toolbar.pillDensity)
        } else {
            pill = InAppNowPlayingPillView(
                audioPlayer: player,
                accessibilityPrefix: "sessionList.nowPlaying",
                density: toolbar.pillDensity,
                onOpen: onNowPlaying
            )
        }
    }

    /// The horizontal bottom bar: Message, then Now Playing parked beside it
    /// or centered, then `files` trailing, on a list that has files.
    func items(showsNowPlaying: Bool, parksNowPlayingNextToCompose: Bool, files: UIBarButtonItem?) -> [UIBarButtonItem] {
        var items: [UIBarButtonItem] = []
        if let messageCapsule {
            items.append(UIBarButtonItem(customView: messageCapsule))
        }
        if showsNowPlaying, let pill {
            items.append(parksNowPlayingNextToCompose ? .fixedSpace() : .flexibleSpace())
            items.append(UIBarButtonItem(customView: pill))
        }
        // Holds the capsule at the leading edge when it is intrinsic (regular
        // width, Now Playing); when the capsule fills the bar, it takes no width.
        items.append(.flexibleSpace())
        if let files { items.append(files) }
        return items
    }

    /// Drops the controls with the list's content; the next update makes them again.
    func reset() {
        messageCapsule = nil
        pill = nil
    }

    /// The rail's compose control. The rail has no room for the capsule's
    /// mic, so long-press keeps Dictate.
    func railCompose(showsDictation: Bool, tint: UIColor) -> UIBarButtonItem {
        let onStart = onStart
        let onDictate = onDictate
        var menuItems: [UIMenuElement] = []
        if showsDictation {
            menuItems.append(UIAction(title: String(localized: "Dictate"), image: UIImage(systemName: "mic")) { _ in onDictate() })
        }
        let item = UIBarButtonItem(
            title: String(localized: "Message"),
            image: UIImage(systemName: "square.and.pencil"),
            primaryAction: UIAction { _ in onStart() },
            menu: menuItems.isEmpty ? nil : UIMenu(children: menuItems)
        )
        item.tintColor = tint
        item.accessibilityLabel = String(localized: "Start Quick Session")
        item.accessibilityIdentifier = "workspace.quickSession.start"
        // Dictate is offered only where the mic is.
        item.accessibilityCustomActions = showsDictation ? [
            UIAccessibilityCustomAction(name: String(localized: "Dictate Quick Session")) { _ in
                onDictate()
                return true
            },
        ] : nil
        return SessionListBarItems.railItem(item, priority: .keep)
    }

    /// Now Playing is a wide pill. On the rail it is a labeled symbol that
    /// opens the same player.
    func railNowPlaying(tint: UIColor) -> UIBarButtonItem {
        let onOpen = onNowPlaying
        let item = UIBarButtonItem(
            title: String(localized: "Playing"),
            image: UIImage(systemName: "waveform"),
            primaryAction: UIAction { _ in onOpen() }
        )
        item.tintColor = tint
        item.accessibilityLabel = String(localized: "Now Playing")
        item.accessibilityIdentifier = "sessionList.nowPlaying.rail"
        return SessionListBarItems.railItem(item, priority: .overflowFirst)
    }
}
