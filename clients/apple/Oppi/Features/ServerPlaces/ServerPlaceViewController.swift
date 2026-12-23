import UIKit

/// One place of a server's tree: its items first, then its sessions in one list with their marks
/// (`SessionMark`), and the places inside it, over a Message bar that starts a session here. It draws what the server
/// says (`PlacePage`), so a rename, a move or a new item shows by itself; the tree names the places
/// around it.
final class ServerPlaceViewController: UIViewController {
    private enum Section: Hashable { case notice, items, sessions, projects, empty }
    private enum Item: Hashable { case notice, item(String), session(String), loadMore, olderSessions, project(String), empty }
    private enum Row: Equatable {
        case notice(PlaceNotice)
        case item(PlaceItem)
        case session(PlaceSession, ServerPlaceRows.Session)
        case loadMore
        case olderSessions
        case project(PlaceTree.Node, note: String?)
        case empty(hasThings: Bool)
    }
    private enum Toggle: Equatable { case items }
    private typealias List = SessionListCollection<Section, Item, Row, Toggle>

    private let root: AppRootEnvironment
    private let target: ServerPlaceNavTarget
    private var navigation: SceneNavigation { root.navigation }
    private lazy var reading = PlaceReading<PlacePage>(in: target, root: root, gone: ServerPlaceWords.projectGone) { [target] in
        ScreenWatch(entry: ServerPlaces.placeEntry, page: target.placeId, connection: $0)
    }
    private var isOnScreen = false
    private var lockCover: ScopedLockCoverViewController?

    private var showsAllItems = false { didSet { setNeedsUpdateProperties() } }
    private var showsAllSessions = false { didSet { setNeedsUpdateProperties() } }
    /// Moves the sessions' times on while the page shows.
    private var clock: Timer?
    /// An accessibility text size: the rows stack what stands side by side.
    private var isLarge = false
    private var columnWidth: CGFloat = 0 { didSet { if columnWidth != oldValue { setNeedsUpdateProperties() } } }

    /// Items shown before the header's "All 9", and sessions without a mark before "Load more".
    private static let firstItems = 4
    private static let firstSessions = 5

    private lazy var list = List(
        root: root, appearance: .plain, actions: rowActions,
        iconAssetCache: { [weak self] in self?.connection?.iconAssetCache },
        configureRow: { [weak self] cell, row in self?.configure(cell, row) },
        onToggle: { [weak self] _ in self?.showsAllItems.toggle() }
    )
    private lazy var bottomBar = SessionListBottomBar(
        root: root,
        onStart: { [weak self] in self?.startSession(.message) },
        onDictate: { [weak self] in self?.startSession(.dictation) },
        onNowPlaying: { [weak self] in
            guard let self, let player = connection?.audioPlayer else { return }
            InAppNowPlayingChrome.presentPlayer(player, from: self)
        }
    )
    private let titleButton = WorkspaceTitleButton()
    /// What the bars were last built from.
    private var bars: [Bool]?

    init(target: ServerPlaceNavTarget, root: AppRootEnvironment) {
        self.target = target
        self.root = root
        super.init(nibName: nil, bundle: nil)
        traitOverrides.appRootEnvironment = root
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.backButtonDisplayMode = .minimal
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var connection: ServerConnection? { PaneEntries.connection(target.serverId, root.coordinator) }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "serverPlace.\(target.placeId)"
        list.collectionView.frame = view.bounds
        list.collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(list.collectionView)
        list.refreshControl.addAction(UIAction { [weak self] _ in self?.refresh() }, for: .valueChanged)
        list.isRowSelectable = { row in
            switch row {
            case .item, .session, .loadMore, .project: true
            case .notice, .olderSessions, .empty: false
            }
        }
        list.didSelectRow = { [weak self] row in
            guard let self else { return }
            switch row {
            case .item(let item): Router.push(ServerItemViewController(item: item, in: target, root: root), from: self)
            case .session(let row, _): rowActions.open(row.session)
            case .loadMore: showsAllSessions = true
            case .project(let project, _): open(project.id)
            case .notice, .olderSessions, .empty: break
            }
        }
        list.sessionOfRow = { if case .session(let row, _) = $0 { row.session } else { nil } }
        SessionListBarItems.updatesWithVerticalBarEdge(self)
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        isOnScreen = true
        // A back swipe given up appears again without having gone.
        clock?.invalidate()
        clock = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.setNeedsUpdateProperties() }
        }
        setNeedsUpdateProperties()
        updatePropertiesIfNeeded()
        navigationController?.setToolbarHidden(toolbarItems?.isEmpty ?? true, animated: animated)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isOnScreen = false
        clock?.invalidate()
        reading.pause()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        columnWidth = view.bounds.width - view.safeAreaInsets.left - view.safeAreaInsets.right
    }

    override func updateProperties() {
        super.updateProperties()
        let themeStore = root.themeStore
        overrideUserInterfaceStyle = themeStore.userInterfaceStyle
        view.backgroundColor = themeStore.backgroundColor
        list.collectionView.backgroundColor = themeStore.backgroundColor
        guard isOnScreen else { return }

        let isLarge = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        if isLarge != self.isLarge {
            self.isLarge = isLarge
            list.removeAll()
        }
        let shown = reading.read()
        let tree = reading.tree?.value
        if title == nil { title = tree?[target.placeId]?.title }
        switch shown {
        case .locked:
            hidePage()
            contentUnavailableConfiguration = nil
        case .says(let state, let isGone):
            hidePage()
            say(state, offersWayBack: isGone)
        case .page(let page, let connection, let notice):
            contentUnavailableConfiguration = nil
            list.collectionView.isHidden = false
            showTitle(page, tree: tree)
            showBars(connection)
            list.apply(snapshot(page, tree: tree, notice: notice, connection: connection))
        }
        let isLocked = if case .locked = shown { true } else { false }
        lockCover = ScopedLockCoverViewController.sync(lockCover, locked: isLocked, over: self, target: target.lockTarget, title: title ?? "")
    }

    // MARK: Without a page

    private func hidePage() {
        list.collectionView.isHidden = true
        guard bars != nil else { return }
        bars = nil
        navigationItem.titleView = nil
        navigationItem.trailingItemGroups = []
        setToolbar([])
    }

    private func say(_ state: LoadState, offersWayBack: Bool) {
        var configuration = UIContentUnavailableConfiguration.loadState(
            state, palette: root.themeStore.activeThemeID.palette, background: root.themeStore.backgroundColor
        )
        if offersWayBack {
            configuration.button = .bordered()
            configuration.button.title = String(localized: "Go Back")
            configuration.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.goBack() }
        }
        contentUnavailableConfiguration = configuration
    }

    /// To the screen this one opened from; picked in a sidebar beside it, to All Sessions.
    private func goBack() {
        if navigationController?.viewControllers.first === self {
            navigation.open(.place(.allSessions))
        } else {
            Router.finish(self)
        }
    }

    // MARK: Bars

    /// The name, over the places it is inside; a tap on it goes up to one of them.
    private func showTitle(_ page: PlacePage, tree: PlaceTree?) {
        title = page.title
        guard !page.path.isEmpty else { return navigationItem.titleView = nil }
        let above = tree?.ancestors(of: target.placeId) ?? []
        let palette = root.themeStore.activeThemeID.palette
        titleButton.configure(
            name: page.title, worktreeName: page.path.joined(separator: " › "), lockSymbol: nil,
            showsChevron: !above.isEmpty, palette: palette
        )
        titleButton.menu = UIMenu(children: above.reversed().map { place in
            UIAction(title: place.title, image: ServerPlaceRows.image(place.symbol, or: .entityWorkspace)) { [weak self] _ in
                guard let self else { return }
                navigation.open(.place(.utility(.serverPlace(.init(serverId: target.serverId, placeId: place.id)))))
            }
        })
        titleButton.isUserInteractionEnabled = !above.isEmpty
        titleButton.accessibilityLabel = String(localized: "\(page.title), inside \(page.path.joined(separator: ", "))")
        titleButton.accessibilityIdentifier = "serverPlace.title"
        navigationItem.titleView = titleButton
    }

    private func showBars(_ connection: ServerConnection) {
        let hasPlayback = connection.audioPlayer.hasActivePlayback
        let toolbar = InAppNowPlayingChrome.sessionListToolbar(hasActivePlayback: hasPlayback, isSearchPresented: false)
        let showsDictation = SessionInboxComposeChrome.showsDictationShortcut(hasActivePlayback: hasPlayback)
            && !root.liveVoiceCalls.ownsMicrophone
        let joinsRail = SessionListBarItems.joinsRail(traitCollection)
        if !joinsRail {
            bottomBar.update(
                showsDictation: showsDictation, hasActivePlayback: hasPlayback, toolbar: toolbar, player: connection.audioPlayer,
                columnWidth: columnWidth, trailingReserve: 56, placeholder: String(localized: "New session here")
            )
        }
        let next = [joinsRail, showsDictation, toolbar.showsNowPlayingPill, toolbar.parksNowPlayingNextToCompose]
        guard next != bars else { return }
        bars = next
        let tint = SessionListBarItems.railTint(root.themeStore.activeThemeID.palette)
        let rail = joinsRail
            ? [bottomBar.railCompose(showsDictation: showsDictation, tint: tint)]
                + (toolbar.showsNowPlayingPill ? [bottomBar.railNowPlaying(tint: tint)] : [])
            : []
        navigationItem.trailingItemGroups = rail.isEmpty ? [] : [UIBarButtonItemGroup(barButtonItems: rail, representativeItem: nil)]
        setToolbar(joinsRail ? [] : bottomBar.items(
            showsNowPlaying: toolbar.showsNowPlayingPill, parksNowPlayingNextToCompose: toolbar.parksNowPlayingNextToCompose, files: nil
        ))
    }

    private func setToolbar(_ items: [UIBarButtonItem]) {
        setToolbarItems(items, animated: false)
        guard navigationController?.topViewController === self else { return }
        navigationController?.setToolbarHidden(items.isEmpty, animated: false)
    }

    // MARK: Rows

    private func snapshot(_ page: PlacePage, tree: PlaceTree?, notice: PlaceNotice?, connection: ServerConnection) -> List.Snapshot {
        var next = List.Snapshot()
        if let notice { next.appendSection(.notice, item: .notice, row: .notice(notice)) }
        if !page.items.isEmpty {
            let folds = page.items.count > Self.firstItems
            next.appendSection(.items, header: folds
                ? .group(
                    title: ServerPlaceWords.things, detail: ServerPlaceWords.all(page.items.count), isExpanded: showsAllItems,
                    accessibilityIdentifier: "serverPlace.allItems", toggle: .items
                )
                : .title(ServerPlaceWords.things))
            let shown = showsAllItems ? page.items[...] : page.items.prefix(Self.firstItems)
            next.append(Array(shown), to: .items, item: { .item($0.id) }, cell: { .row(.item($0)) })
        }
        if !page.sessions.isEmpty {
            next.appendSection(.sessions, header: .title(ServerPlaceWords.sessions))
            let mark = { (row: PlaceSession) in row.mark(seenAt: connection.sessionStore.seenAt(for: row.session.id)) }
            let sessions = PlaceSession.listed(page.sessions, few: showsAllSessions ? .max : Self.firstSessions, mark: mark)
            let now = Date()
            next.append(sessions.shown, to: .sessions, item: { .session($0.session.id) }, cell: { row in
                .row(.session(row, .init(
                    id: row.session.id, title: row.session.displayTitle,
                    time: row.session.lastActivity.relativeString(relativeTo: now), mark: mark(row), reason: mark(row) == .failed ? row.reason : nil,
                    lock: ScopedLockService.shared.badge(.session(row.session, serverId: target.serverId))
                )))
            })
            if !sessions.more.isEmpty {
                next.append([Item.loadMore], to: .sessions, item: { $0 }, cell: { _ in .row(.loadMore) })
            } else if page.olderSessions == true {
                next.append([Item.olderSessions], to: .sessions, item: { $0 }, cell: { _ in .row(.olderSessions) })
            }
        }
        let inside = page.places.compactMap { tree?[$0] }
        if !inside.isEmpty {
            next.appendSection(.projects, header: .title(ServerPlaceWords.projects))
            next.append(inside, to: .projects, item: { .project($0.id) }, cell: { place in
                .row(.project(place, note: self.note(place, tree: tree, connection: connection)))
            })
        }
        if page.sessions.isEmpty { next.appendSection(.empty, item: .empty, row: .empty(hasThings: !page.items.isEmpty)) }
        return next
    }

    /// What goes on in a place inside this one.
    private func note(_ place: PlaceTree.Node, tree: PlaceTree?, connection: ServerConnection) -> String? {
        let working = connection.sidebarStatus(ofWorkspace: place.id).workingCount
        let inside = tree?.places(inside: place.id).count ?? 0
        var parts: [String] = []
        if working > 0 { parts.append(String(localized: "\(working) working")) }
        if inside > 0 { parts.append(inside == 1 ? String(localized: "1 project inside") : String(localized: "\(inside) projects inside")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func configure(_ cell: UICollectionViewListCell, _ row: Row) {
        let palette = root.themeStore.activeThemeID.palette
        let identity = SessionRowIdentity.current
        func named(_ title: String, _ image: UIImage, tint: UIColor) -> UIListContentConfiguration {
            ServerPlaceRows.named(title, image: image, tint: tint, column: identity.columnWidth, large: isLarge, palette: palette)
        }
        cell.accessibilityTraits = list.isRowSelectable(row) ? .button : .staticText
        switch row {
        case .notice(.unpaired(let server)):
            UnpairedServerState.configureNoticeRow(cell, server: server, root: root, palette: palette, identifier: "serverPlace.unpaired")
        case .notice(let notice):
            let isWaking = if case .waking = notice { true } else { false }
            cell.contentConfiguration = named(
                notice.text(retry: String(localized: "Pull to retry.")), .icon(isWaking ? .statusRunning : .statusOffline),
                tint: isWaking ? palette.ui.blue : palette.ui.orange
            )
            cell.accessibilityIdentifier = "serverPlace.notice"
        case .item(let item):
            var content = named(item.title, ServerPlaceRows.image(item.symbol, or: .fileDocument), tint: palette.ui.fgDim)
            content.secondaryText = item.type
            content.prefersSideBySideTextAndSecondaryText = !isLarge
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "serverPlace.item.\(item.id)"
        case .session(_, let row):
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 6, leading: 0, bottom: 6, trailing: 0), separatorLeading: identity.textInset) { [isLarge] in
                ServerPlaceRows.session(row, large: isLarge, palette: palette)
            }
        case .loadMore:
            var content = named(ServerPlaceWords.loadMore, UIImage(), tint: .clear)
            content.textProperties.color = palette.ui.blue
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "serverPlace.loadMore"
        case .olderSessions:
            var content = named(ServerPlaceWords.olderSessions, UIImage(), tint: .clear)
            content.textProperties.color = palette.ui.comment
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "serverPlace.olderSessions"
        case .project(let place, let note):
            var content = named(place.title, ServerPlaceRows.image(place.symbol, or: .entityWorkspace), tint: palette.ui.blue)
            content.textProperties.font = .scaled(.body)
            content.secondaryText = note
            cell.contentConfiguration = content
            cell.accessories = (place.waiting ?? 0 > 0 ? [ServerPlaceRows.waitingMark(palette: palette)] : [])
                + [.disclosureIndicator(options: .init(tintColor: palette.ui.comment))]
            cell.accessibilityIdentifier = "serverPlace.project.\(place.id)"
        case .empty(let hasThings):
            var empty = UIContentUnavailableConfiguration.loadState(
                .empty(
                    title: String(localized: "No Sessions"), systemImage: IconRole.entitySession.appleName,
                    message: hasThings ? ServerPlaceWords.startHereWithThings : ServerPlaceWords.startHere
                ),
                palette: palette
            )
            empty.directionalLayoutMargins.top = 56
            cell.contentConfiguration = empty
        }
    }

    // MARK: Actions

    private func open(_ placeId: String) {
        navigation.open(.page(.utility(.serverPlace(.init(serverId: target.serverId, placeId: placeId)))), from: .row(leaf))
    }

    /// The pane this page is drawn in, where its rows open.
    private var leaf: PaneID { paneLeaf ?? navigation.panes.mainLeafID }

    private func startSession(_ mode: QuickSessionMode) {
        guard isFrontOfNavigationStack else { return }
        navigation.presentQuickSession(
            QuickSessionStart(context: QuickSessionLaunchContext(serverId: target.serverId, workspaceId: target.placeId), mode: mode),
            from: .workspaceBar
        )
    }

    private func refresh() {
        Task { [weak self, reading] in
            await reading.retry()
            self?.list.refreshControl.endRefreshing()
        }
    }

    private lazy var rowActions = SessionListRowActions(
        open: { [weak self] session in
            guard let self, let chat = chat(session) else { return }
            connection?.sessionStore.cacheSessionForNavigation(session)
            navigation.open(.chat(chat), from: .row(leaf))
        },
        archive: { [weak self] session in
            guard let self else { return nil }
            return SessionListLifecycle.archiveAction(session, connection: connection, settings: root.settings) { [weak self] in
                self?.errorAlerts.show(message: $0)
            }
        },
        lockTarget: { [target] session in .session(session, serverId: target.serverId) },
        pin: { [weak self] session in PinMenu.sessionRowToggle(session, connection: self?.connection, view: self?.viewIfLoaded) },
        paneItems: { [weak self] session in
            guard let self, let chat = chat(session) else { return [] }
            return SessionListRowActions.paneMenuItems(near: view, chat: chat)
        },
        dragItem: { [weak self] session in
            guard let self, let chat = chat(session) else { return nil }
            return SessionListRowActions.sessionDragItem(near: view, chat: chat, name: session.displayTitle)
        }
    )

    private func chat(_ session: Session) -> WorkspaceSessionNavTarget? {
        session.routeScope.map {
            WorkspaceSessionNavTarget(serverId: target.serverId, sessionId: session.id, workspaceId: session.workspaceId, routeScope: $0)
        }
    }
}
