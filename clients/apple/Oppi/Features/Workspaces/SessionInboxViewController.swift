import UIKit

/// All Sessions: the active server's sessions, the compact stack's root and
/// the split detail root when nothing is selected.
///
/// The workspace sidebar owns project selection. This screen keeps the main
/// content focused on session rows and uses small row context instead of a
/// workspace header card. It reads the app's stores in `updateProperties()`,
/// builds a value per row, and applies a diffable snapshot keyed by session
/// id to its `SessionListCollection`, which owns the cells, taps, swipes, and
/// long-press menu.
final class SessionInboxViewController: UIViewController {
    private let root: AppRootEnvironment
    private var coordinator: ConnectionCoordinator { root.coordinator }
    private var navigation: SceneNavigation { root.navigation }

    private typealias List = SessionListCollection<Section, Item, Row, StoppedDay>
    private lazy var list = List(
        root: root,
        appearance: .plain,
        actions: rowActions,
        iconAssetCache: { [weak self] in self?.root.windowConnectionOrStandIn.iconAssetCache },
        configureRow: { [weak self] cell, row in self?.configure(cell, row: row) },
        onToggle: { [weak self] day in self?.toggleStoppedDayExpansion(day.groupID, day: day.day) }
    )
    private let search = ScreenSearchController(prompt: String(localized: "Search sessions"))
    private let searchStore = SessionSearchStore()
    private let titleLabel = UILabel()
    private let hiddenSystemTitle = UIView()

    // Screen-local state (the SwiftUI screen's @State).
    private var failedRetryServerId: String? {
        didSet { setNeedsUpdateProperties() }
    }
    private var expandedStoppedGroupIDs: Set<String> = [] {
        didSet { setNeedsUpdateProperties() }
    }
    private var collapsedStoppedGroupIDs: Set<String> = [] {
        didSet { setNeedsUpdateProperties() }
    }
    /// Thread roots whose child rows are listed (the strip's chevron points down).
    private var expandedThreadRoots: Set<String> = [] {
        didSet { setNeedsUpdateProperties() }
    }
    /// What the person chose for an open thread's Stopped fold, by thread root. A root without a choice
    /// settles when its thread first lists open (`SessionListEntries.expanded`) and is kept after that.
    private var threadStoppedFolds: [String: Bool] = [:] {
        didSet { setNeedsUpdateProperties() }
    }
    private let projectIcons = ProjectIcons()
    /// The window server's Pinned section; a new one when the window's server changes.
    private var pinsSection: SessionListPinsSection?
    /// Pinned's fold of the pins past its first few is open.
    private var showsAllPins = false {
        didSet { setNeedsUpdateProperties() }
    }
    /// A thread link's root row to bring into view in the first snapshot that holds it. A finger on
    /// the list, another server, or the sessions finishing loading without it ends it.
    private var pendingThreadScroll: String?
    private var providerSetupState: ProviderSetupState = .unknown {
        didSet { setNeedsUpdateProperties() }
    }
    /// The push discovery card's own progress: the relay disclosure was accepted and
    /// registration is running, or it failed.
    private var pushDiscoveryProgress: PushDiscoveryProgress? {
        didSet { setNeedsUpdateProperties() }
    }
    /// Servers that said they have no places. One that connects anew says it again only after a
    /// moment, and the card about Pi Roam stays meanwhile.
    private var oppiServerIds: Set<String> = []
    private var hasAutoOpenedE2EWorkspace = false
    private var hasAutoOpenedE2ESession = false
    private var columnWidth: CGFloat = 0 {
        didSet { if columnWidth != oldValue { setNeedsUpdateProperties() } }
    }

    /// Between `viewIsAppearing` and `viewDidDisappear`. A covered screen
    /// neither renders nor reacts, the way a hosted SwiftUI screen stops.
    private var isOnScreen = false
    /// Values whose changes this screen reacts to; nil until it first shows.
    private var observed: Observed?
    /// The active server's refresh, run on appearance and server change and
    /// cancelled when the screen leaves (SwiftUI `.task(id:)`).
    private var serverTask: Task<Void, Never>?
    nonisolated(unsafe) private var pushDiscoveryObserver: NSObjectProtocol?
    private var serverTaskServerId: String??

    /// The listed sessions' context and routing, by session id.
    private var itemsById: [String: InboxItem] = [:]
    /// The sessions in the order the list shows them: the search's matches
    /// while searching, else Pinned's, Your Turn, then Working.
    private var liveSessionIds: [String] = []
    private var lastThemeID: ThemeID?

    // Bars.
    private var barState: BarState?
    lazy var bottomBar = SessionListBottomBar(
        root: root,
        onStart: { [weak self] in self?.startQuickSession(dictate: false) },
        onDictate: { [weak self] in self?.startQuickSession(dictate: true) },
        onNowPlaying: { [weak self] in self?.openNowPlaying() }
    )
    private var switcher: SessionListServerSwitcher?

    private lazy var rowActions = SessionListRowActions(
        open: { [weak self] session in
            // Pinned's Edit mode opens nothing, as a tap selects nothing then.
            guard let self, pinsSection?.isEditing != true, let item = item(for: session) else { return }
            open(item)
        },
        toggleThread: { [weak self] rootSession in
            self?.toggleThread(rootSession)
        },
        toggleStoppedMembers: { [weak self] fold in
            self?.threadStoppedFolds[fold.rootId] = !fold.isOpen
        },
        stop: { [weak self] session in
            guard let self, let item = item(for: session) else { return }
            Task { await self.setRunning(false, item) }
        },
        resume: { [weak self] session in
            guard let self, let item = item(for: session) else { return }
            Task { await self.setRunning(true, item) }
        },
        resumes: { [weak self] session in
            self?.item(for: session)?.connection.resumes(session) ?? true
        },
        delete: { [weak self] session in
            guard let self, let item = item(for: session),
                  let routeScope = SessionInboxSessionRouting.routeScope(for: session) else { return nil }
            let pending = PendingDelete(serverId: item.serverId, routeScope: routeScope, session: session)
            return { [weak self] in self?.confirmDelete(pending) }
        },
        rename: { [weak self] session in
            guard let self else { return nil }
            return SessionListLifecycle.renameAction(
                session, connection: item(for: session)?.connection, from: self
            ) { [weak self] in self?.showError($0) }
        },
        archive: { [weak self] session in
            guard let self else { return nil }
            return SessionListLifecycle.archiveAction(
                session, connection: item(for: session)?.connection
            ) { [weak self] in self?.showError($0) }
        },
        dismiss: { [weak self] session in
            guard let self, let connection = item(for: session)?.connection,
                  connection.sessionDismissAvailable else { return nil }
            return { [weak self] in
                Task { @MainActor in
                    await SessionListLifecycle.dismiss(session, connection: connection) { self?.showError($0) }
                }
            }
        },
        lockTarget: { [weak self] session in
            self?.root.windowServerId.map { ScopedLockTarget.session(session, serverId: $0) }
        },
        pin: { [weak self] session in
            guard let self else { return nil }
            return PinMenu.sessionRowToggle(session, connection: item(for: session)?.connection, view: viewIfLoaded)
        },
        paneItems: { [weak self] session in
            guard let self, let item = item(for: session), let chat = chatTarget(item) else { return [] }
            return SessionListRowActions.paneMenuItems(near: view, chat: chat)
        },
        dragItem: { [weak self] session in
            guard let self, let item = item(for: session), let chat = chatTarget(item) else { return nil }
            return SessionListRowActions.sessionDragItem(near: view, chat: chat, name: session.displayTitle)
        }
    )

    init(root: AppRootEnvironment) {
        self.root = root
        super.init(nibName: nil, bundle: nil)
        traitOverrides.appRootEnvironment = root
        title = String(localized: "All Sessions")
        navigationItem.largeTitleDisplayMode = .never
        // Pushed screens show a bare chevron (the shell's `.minimal` Back) that
        // speaks "All Sessions". A UIKit item's minimal Back otherwise speaks
        // "Back"; the hosted SwiftUI screen spoke its title.
        let back = UIBarButtonItem(title: "", style: .plain, target: nil, action: nil)
        back.accessibilityLabel = String(localized: "All Sessions")
        navigationItem.backBarButtonItem = back
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        serverTask?.cancel()
        if let pushDiscoveryObserver { NotificationCenter.default.removeObserver(pushDiscoveryObserver) }
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        let collectionView = list.collectionView
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        list.refreshControl.addAction(UIAction { [weak self] _ in self?.pullToRefresh() }, for: .valueChanged)
        list.onUserScroll = { [weak self] in self?.pendingThreadScroll = nil }
        list.togglePinnedFold = { [weak self] in self?.showsAllPins.toggle() }
        list.connectionForSession = { [weak self] session in self?.item(for: session)?.connection }

        titleLabel.text = String(localized: "All Sessions")
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.75
        titleLabel.accessibilityLabel = String(localized: "All Sessions")
        titleLabel.accessibilityIdentifier = "workspace.inbox.title"

        search.install(on: self, alwaysVisible: false)
        search.bind(
            get: { [weak self] in self.map { $0.navigation.search(of: $0.searchKey) } ?? .init() },
            set: { [weak self] in
                guard let self else { return }
                navigation.setSearch($0, of: searchKey)
            }
        )
        SessionListBarItems.updatesWithVerticalBarEdge(self)
        // The card's stage lives in UserDefaults: a first finished session, a dismissal, or
        // turning push on elsewhere changes whether it shows.
        // "queue: .main" so the change posted from any thread runs this screen's
        // main-actor work on the main thread instead of trapping.
        pushDiscoveryObserver = NotificationCenter.default.addObserver(
            forName: PushDiscovery.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pushDiscoveryDidChange() }
        }
    }

    private func pushDiscoveryDidChange() {
        setNeedsUpdateProperties()
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        isOnScreen = true
        pinsSection?.retryUnreadSessions()
        // Like SwiftUI `.task(id:)`, the refresh starts again each time the
        // screen shows. The vertical bar edge is known only in the window.
        startServerTask(for: root.windowServerId)
        setNeedsUpdateProperties()
        updatePropertiesIfNeeded()
        list.tallies.setActive(true)
        navigationController?.setToolbarHidden(toolbarItems?.isEmpty ?? true, animated: animated)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        search.hostDidAppear(self)
        // A search asked for while covered starts on return.
        search.setPresented(navigation.search(of: searchKey).isSearchPresented)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        recordCoverageBeforeGoingQuiet()
        // Leaving keeps what Pinned's Edit changed, as Done would.
        pinsSection?.finishEditing()
        isOnScreen = false
        list.tallies.setActive(false)
        serverTask?.cancel()
        serverTask = nil
        serverTaskServerId = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The bottom bar lays out inside the safe area; see WorkspaceDetailViewController.
        columnWidth = view.bounds.width - view.safeAreaInsets.left - view.safeAreaInsets.right
    }

    override func updateProperties() {
        super.updateProperties()
        let themeStore = root.themeStore
        overrideUserInterfaceStyle = themeStore.userInterfaceStyle
        guard isOnScreen else { return }

        projectIcons.follow([root.windowConnection])
        reactToChanges()
        consumeThreadFocus()

        let themeID = themeStore.activeThemeID
        if lastThemeID != themeID {
            lastThemeID = themeID
            view.backgroundColor = themeStore.backgroundColor
            list.collectionView.backgroundColor = themeStore.backgroundColor
            titleLabel.textColor = themeID.palette.ui.fg
        }

        let state = readState()
        search.show(state.search, toolbar: state.toolbar)
        applySnapshot(state)
        scrollToPendingThreadRoot(state)
        syncBars(state)
    }

    // MARK: State

    /// What the screen shows, read from the stores. Reads here are tracked,
    /// so a store change runs `updateProperties()` again.
    private func readState() -> InboxState {
        let activeServerId = root.windowServerId
        let connection = root.windowConnection
        let selectedServer = ServerSelection.resolve(
            selectedId: activeServerId,
            from: coordinator.serverStore.servers
        )
        let searchState = navigation.search(of: searchKey)
        let hasActivePlayback = connection?.audioPlayer.hasActivePlayback == true
        let showsVersionNotice = selectedServer != nil
            && ServerReleaseVersion.isBelowMinimum(connection?.connectedServerVersion)
        let showsProviderPrompt = ProviderSetupPromptPolicy.shouldShow(for: providerSetupState)
            && selectedServer != nil
            && !showsVersionNotice
        if let activeServerId, let capabilities = connection?.serverCapabilities {
            if capabilities.hasPlaces { oppiServerIds.remove(activeServerId) } else { oppiServerIds.insert(activeServerId) }
        }
        let showsRoamMove = !showsVersionNotice && !showsProviderPrompt && selectedServer != nil
            && activeServerId.map { oppiServerIds.contains($0) && !RoamMoveNotice.device.isClosed(serverId: $0) } == true
        // One setup card at a time: the push card waits behind the others.
        // A turn-on in progress keeps its card, though push is already marked on, so the
        // progress and a failure stay visible.
        let showsPushDiscovery = !showsVersionNotice && !showsProviderPrompt && !showsRoamMove
            && activeServerId.map { serverId in
                PushDiscoveryProgress.status(of: pushDiscoveryProgress, for: serverId) != .idle || PushDiscovery.shouldShow(
                    stage: PushDiscovery.stage(serverId: serverId),
                    pushAvailable: PushDiscovery.isPushAvailable(relay: connection?.pushRelay),
                    pushEnabled: PushRegistration.isEnabled(serverId: serverId)
                )
            } == true
        return InboxState(
            activeServerId: activeServerId,
            connection: connection,
            selectedServer: selectedServer,
            search: searchState,
            hasSearchQuery: SessionListSearchPresentation.hasQuery(searchState.searchText),
            hasActivePlayback: hasActivePlayback,
            toolbar: InAppNowPlayingChrome.sessionListToolbar(
                hasActivePlayback: hasActivePlayback,
                isSearchPresented: searchState.isSearchPresented
            ),
            showsVersionNotice: showsVersionNotice,
            showsProviderPrompt: showsProviderPrompt,
            showsRoamMove: showsRoamMove,
            showsPushDiscovery: showsPushDiscovery,
            refreshFailed: connection.map { $0.workspaceStore.lastSyncFailed || $0.sessionStore.lastSyncFailed } ?? false,
            isUnpaired: connection?.devicePairing == .rejected,
            isWaking: connection?.isWakingServer == true,
            transportUnavailable: connection?.isUnreached == true,
            isSyncing: (activeServerId.map { coordinator.preparingServerIds.contains($0) } ?? false)
                || connection?.workspaceStore.isSyncing == true
                || connection?.sessionStore.isSyncing == true
        )
    }

    private func viewData(_ state: InboxState) -> ViewData {
        let items = sessionItems(serverId: state.activeServerId, connection: state.connection)
        var itemsById = Dictionary(items.map { ($0.session.id, $0) }, uniquingKeysWith: { first, _ in first })
        if let matches = searchStore.sessionListMatches(
            localSessions: items.map(\.session),
            query: state.search.searchText,
            serverId: state.activeServerId,
            connection: state.connection,
            extraCandidates: { session in [itemsById[session.id]?.workspace?.name] }
        ) {
            let searchItems = matches.compactMap { match in
                itemsById[match.session.id] ?? inboxItem(for: match.session, state: state)
            }
            for item in searchItems { itemsById[item.session.id] = item }
            return ViewData(
                pinned: nil,
                yourTurn: [],
                working: [],
                stoppedGroups: [],
                searchMatches: SessionListEntries.flat(searchItems.map(\.session)),
                itemsById: itemsById,
                isSearching: searchStore.isSearching,
                isEmpty: searchItems.isEmpty && !searchStore.isSearching
            )
        }

        // All Sessions lists every loaded session, so every thread root is here. Pinned lists its
        // sessions first (`SessionListPinned`), and the usual sections leave them out.
        let sessions = items.map(\.session)
        let pinned = pinnedSection(serverId: state.activeServerId)?.plan(loaded: sessions, isFoldOpen: showsAllPins)
        for session in pinned?.listed.compactMap(\.entry?.session) ?? [] where itemsById[session.id] == nil {
            // A pinned session older than the list's recent days, read on its own.
            itemsById[session.id] = inboxItem(for: session, state: state)
        }
        let claimed = pinned?.claimed ?? []
        let entries = SessionListEntries.threads(listed: sessions.filter { !claimed.contains($0.id) }, loaded: sessions)
        let connection = state.connection
        let attention = { (session: Session) in
            SessionListAttentionCounts(askCount: connection?.sessionListAskCount(for: session.id) ?? 0)
        }
        // A server with places has one list, under its own marks.
        let grouped = connection?.hasPlaces == true ? SessionInboxSections(
            yourTurn: SessionInboxGrouping.marked(entries, session: \.representative), working: [], stoppedGroups: []
        ) : SessionInboxGrouping.make(
            items: entries,
            now: Date(),
            calendar: Calendar.current,
            session: \.representative,
            attention: { attention($0.session) },
            sectionKind: { $0.sectionKind(attention: attention) },
            yourTurnOrder: { $0.yourTurnOrder(attention: attention) }
        )
        return ViewData(
            pinned: pinned,
            yourTurn: grouped.yourTurn,
            working: grouped.working,
            stoppedGroups: grouped.stoppedGroups,
            searchMatches: [],
            itemsById: itemsById,
            isSearching: false,
            isEmpty: grouped.isEmpty && (pinned?.listed.isEmpty ?? true)
        )
    }

    /// The Pinned section of the window's server (`SessionListPinsSection`); nil without one.
    /// Another server makes a new section, and an Edit in progress goes with the old one.
    private func pinnedSection(serverId: String?) -> SessionListPinsSection? {
        guard let serverId else {
            // The window lost its server mid-Edit: the list keeps Edit mode's drags for a
            // section that is gone unless it leaves Edit with it.
            if pinsSection != nil { list.setEditing(false) }
            pinsSection = nil
            return nil
        }
        if let pinsSection, pinsSection.serverId == serverId { return pinsSection }
        list.setEditing(false)
        let section = SessionListPinsSection(serverId: serverId, scope: .allSessions, presenter: self, hooks: .init(
            connection: { [weak self] in self?.root.windowConnection },
            open: { [weak self] session in self?.rowActions.open(session) },
            setEditing: { [weak self] editing in self?.list.setEditing(editing) },
            changed: { [weak self] in self?.setNeedsUpdateProperties() },
            openThing: { [weak self] in self?.root.opener.follow(.thing(ThingOpen(serverId: serverId, thingId: $0))) }
        ))
        pinsSection = section
        list.pins = section
        return section
    }

    private func sessionItems(serverId: String?, connection: ServerConnection?) -> [InboxItem] {
        guard let serverId, let connection else { return [] }
        let workspaces = Dictionary(
            connection.workspaceStore.workspaces.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return connection.sessionStore.listProjectionSessions.map { session in
            InboxItem(
                serverId: serverId,
                connection: connection,
                session: session,
                workspace: session.workspaceId.flatMap { workspaces[$0] }
            )
        }
    }

    private func inboxItem(for session: Session, state: InboxState) -> InboxItem? {
        guard let serverId = state.activeServerId, let connection = state.connection else { return nil }
        return InboxItem(
            serverId: serverId,
            connection: connection,
            session: session,
            workspace: session.workspaceId.flatMap { workspaceId in
                connection.workspaceStore.workspaces.first { $0.id == workspaceId }
            }
        )
    }

    /// The row's context and routing; a session no longer listed (a search
    /// match, a row acted on after a refresh) resolves against the active server.
    private func item(for session: Session) -> InboxItem? {
        if let item = itemsById[session.id] { return item }
        guard let serverId = root.windowServerId, let connection = root.windowConnection else {
            return nil
        }
        return InboxItem(
            serverId: serverId,
            connection: connection,
            session: session,
            workspace: session.workspaceId.flatMap { workspaceId in
                connection.workspaceStore.workspaces.first { $0.id == workspaceId }
            }
        )
    }

    /// Every listed entry has its item, which names the row's workspace
    /// (every All Sessions row does) and carries the active connection.
    private func rowContent(for entry: SessionListEntry, data: ViewData) -> SessionListRowContent? {
        guard let item = data.itemsById[entry.session.id] else { return nil }
        return SessionListRowContent.make(
            entry: entry,
            connection: item.connection,
            workspaceContext: SessionInboxSessionRouting.allSessionsContext(
                for: item.session,
                workspaceName: item.workspace?.name
            ),
            searchSnippet: searchStore.snippetsBySessionId[item.session.id],
            lockTarget: rowActions.lockTarget,
            callBadge: root.liveVoiceCalls.rowBadge(serverId: item.serverId, sessionId: item.session.id),
            tallies: list.tallies.tallies(for: item.session.id, connection: item.connection)
        )
    }

    private func isStoppedDayExpanded(_ groupID: String, day: Date) -> Bool {
        if expandedStoppedGroupIDs.contains(groupID) {
            return true
        }
        if collapsedStoppedGroupIDs.contains(groupID) {
            return false
        }
        return SessionInboxStoppedDayPolicy.isExpandedByDefault(day: day, now: Date(), calendar: Calendar.current)
    }

    private func toggleStoppedDayExpansion(_ groupID: String, day: Date) {
        if isStoppedDayExpanded(groupID, day: day) {
            expandedStoppedGroupIDs.remove(groupID)
            collapsedStoppedGroupIDs.insert(groupID)
        } else {
            collapsedStoppedGroupIDs.remove(groupID)
            expandedStoppedGroupIDs.insert(groupID)
        }
    }

    // MARK: Reactions

    /// Side effects of state changes, in the order the SwiftUI screen
    /// declared them. They run before this pass reads state; a change they
    /// make runs another pass.
    private func reactToChanges() {
        let current = Observed(
            searchText: navigation.search(of: searchKey).searchText,
            isSearchPresented: navigation.search(of: searchKey).isSearchPresented,
            covered: isSearchListCoveredByDestination,
            activeServerId: root.windowServerId,
            stackCount: navigation.workspaceStackRouteElements.count
        )
        guard let previous = observed else {
            observed = current
            return
        }
        guard previous != current else { return }
        observed = current
        if previous.searchText != current.searchText {
            applySearchNavigation(.searchTextChanged(current.searchText))
            refreshSearch()
        }
        if previous.isSearchPresented != current.isSearchPresented {
            applySearchNavigation(.searchPresentationChanged(current.isSearchPresented))
        }
        if previous.covered != current.covered {
            applySearchNavigation(.coverageChanged(isCovered: current.covered))
        }
        if previous.activeServerId != current.activeServerId {
            resetLocalHostState()
            startServerTask(for: current.activeServerId)
        }
        if current.stackCount < previous.stackCount {
            Task { await loadProviderSetupState() }
        }
    }

    /// A thread link (`oppi://thread/<id>`) names a root: its thread opens in place and the list
    /// scrolls to it. It runs after `reactToChanges()`, so a server switch's reset has already
    /// cleared the open threads. A search lists sessions flat, so it is cleared. A link for
    /// another server than the one shown is stale and dropped.
    private func consumeThreadFocus() {
        guard let focus = navigation.pendingThreadFocus else { return }
        navigation.pendingThreadFocus = nil
        guard focus.serverId == root.windowServerId else { return }
        applySearchNavigation(.reset)
        expandedThreadRoots.insert(focus.rootId)
        pendingThreadScroll = focus.rootId
    }

    /// Scrolls to the link's root in the first snapshot that holds it. Once the sessions have loaded
    /// the scroll ends even when the root never appeared.
    private func scrollToPendingThreadRoot(_ state: InboxState) {
        guard let rootId = pendingThreadScroll else { return }
        let scrolled = list.scrollToTop(ofFirstOf: [.pinnedSession(rootId), .session(rootId), .stoppedSession(rootId)])
        let store = state.connection?.sessionStore
        let step = SessionThreadLinkScroll.step(
            rootIsListed: scrolled,
            sessionsHaveLoaded: store.map { $0.lastSuccessfulSyncAt != nil && !$0.isSyncing } ?? false
        )
        if step != .wait { pendingThreadScroll = nil }
    }

    private func startServerTask(for serverId: String?) {
        if serverTask != nil, serverTaskServerId == .some(serverId) { return }
        serverTask?.cancel()
        serverTaskServerId = .some(serverId)
        serverTask = Task { [weak self] in
            guard let self else { return }
            if SessionListSearchPresentation.hasQuery(navigation.search(of: searchKey).searchText) {
                refreshSearch()
            }
            providerSetupState = .unknown
            async let refresh: () = refreshVisibleServer()
            async let providers: () = loadProviderSetupState()
            _ = await (refresh, providers)
            applyE2ELaunchHintsIfNeeded()
        }
    }

    /// A covered screen stops reacting, and no update pass is guaranteed
    /// between the push and here (a non-animated push, a route restore). Take
    /// the covered state now so Back always sees covered then uncovered and
    /// presents the search again.
    private func recordCoverageBeforeGoingQuiet() {
        guard isSearchListCoveredByDestination else { return }
        applySearchNavigation(.coverageChanged(isCovered: true))
        observed?.covered = true
        observed?.stackCount = navigation.workspaceStackRouteElements.count
    }

    private var isSearchListCoveredByDestination: Bool {
        navigation.sessionListCovered(workspaceId: nil, in: paneLeaf)
    }

    /// All Sessions' search, kept in `SceneNavigation` across pushes, in the
    /// pane the list is drawn in.
    private var searchKey: SessionListSearchKey {
        SessionListSearchKey(pane: paneLeaf ?? navigation.panes.mainLeafID, workspaceId: nil)
    }

    private func applySearchNavigation(_ event: SessionListSearchNavigationPersistence.Event) {
        let state = navigation.search(of: searchKey)
        let next = SessionListSearchNavigationPersistence.reduce(
            state,
            event: event,
            isCoveredByDestination: isSearchListCoveredByDestination
        )
        if next != state {
            navigation.setSearch(next, of: searchKey)
        }
    }

    private func refreshSearch() {
        searchStore.search(
            query: navigation.search(of: searchKey).searchText,
            workspaceId: nil,
            apiClient: root.windowConnection?.sessionSearchClient
        )
    }

    private func resetLocalHostState() {
        applySearchNavigation(.reset)
        navigation.clearSearch(in: paneLeaf)
        let reset = SessionInboxHostChange.reset(
            searchText: navigation.search(of: searchKey).searchText,
            expandedStoppedGroupIDs: expandedStoppedGroupIDs,
            collapsedStoppedGroupIDs: collapsedStoppedGroupIDs,
            searchStore: searchStore
        )
        expandedStoppedGroupIDs = reset.expandedStoppedGroupIDs
        collapsedStoppedGroupIDs = reset.collapsedStoppedGroupIDs
        expandedThreadRoots = []
        threadStoppedFolds = [:]
        showsAllPins = false
        pendingThreadScroll = nil
        // Another server's sessions replace the list; they are not edits of
        // this one. Emptying it makes this pass's snapshot apply without
        // animation. Animated, the old server's deleted headers fade out
        // over the new rows, and while the bar is collapsed the top scroll
        // edge effect grows to cover them and stays that tall: a blurred
        // band over a list too short to scroll, until the next relayout.
        list.removeAll()
    }

    private func pullToRefresh() {
        Task { [weak self] in
            guard let self else { return }
            async let refresh: () = refreshVisibleServer()
            async let providers: () = loadProviderSetupState()
            _ = await (refresh, providers)
            list.refreshControl.endRefreshing()
        }
    }

    private func refreshVisibleServer() async {
        guard let serverId = root.windowServerId else { return }
        await coordinator.refreshServer(serverId, force: true)
    }

    private func retryVisibleServer() async {
        guard let serverId = root.windowServerId else { return }
        failedRetryServerId = nil
        if coordinator.connection(for: serverId)?.apiClient == nil {
            await coordinator.retryServerConnection(serverId)
        } else {
            await refreshVisibleServer()
        }
        guard root.windowServerId == serverId else { return }
        let state = readState()
        failedRetryServerId = state.refreshFailed || state.transportUnavailable ? serverId : nil
    }

    private func loadProviderSetupState() async {
        guard let requestedServerId = root.windowServerId else {
            providerSetupState = .unavailable
            return
        }
        guard let client = await coordinator.apiClientReady(for: requestedServerId) else {
            guard requestedServerId == root.windowServerId else { return }
            providerSetupState = .unavailable
            return
        }
        do {
            let statuses = try await client.listProviderAuthStatus()
            guard requestedServerId == root.windowServerId else { return }
            providerSetupState = ProviderSetupState(providerStatuses: statuses)
        } catch {
            guard requestedServerId == root.windowServerId else { return }
            providerSetupState = .unavailable
        }
    }

    // MARK: Snapshot

    private func applySnapshot(_ state: InboxState) {
        let data = viewData(state)
        itemsById = data.itemsById
        let pinnedEntries = data.pinned?.listed.compactMap(\.entry) ?? []
        liveSessionIds = (state.hasSearchQuery ? data.searchMatches : pinnedEntries + data.yourTurn + data.working)
            .map(\.session.id)
        // A thread link's root that sits in a collapsed stopped day would stay out of sight.
        if let rootId = pendingThreadScroll,
           let group = data.stoppedGroups.first(where: { $0.items.contains { $0.id == rootId } }),
           !isStoppedDayExpanded(group.id, day: group.day) {
            toggleStoppedDayExpansion(group.id, day: group.day)
        }
        var next = List.Snapshot()
        func expand(_ entries: [SessionListEntry]) -> [SessionListEntry] {
            let attention: (Session) -> SessionListAttentionCounts = {
                SessionListAttentionCounts(askCount: state.connection?.sessionListAskCount(for: $0.id) ?? 0)
            }
            // A thread's fold is settled the first time it lists open, and kept, so a member starting or
            // stopping never unfolds the stopped rows under the person's hand.
            let expanded = SessionListEntries.expanded(
                entries, expandedRoots: expandedThreadRoots, stoppedFolds: threadStoppedFolds, attention: attention
            )
            if expanded.folds != threadStoppedFolds { threadStoppedFolds = expanded.folds }
            return expanded.rows
        }
        func appendSessions(_ entries: [SessionListEntry], to section: Section, item: (String) -> Item) {
            next.append(sessions: expand(entries), to: section, item: item) { rowContent(for: $0, data: data) }
        }

        if state.showsVersionNotice, let server = state.selectedServer {
            next.appendSection(.prompt, item: .prompt, row: .serverVersion(serverId: server.id))
        } else if state.showsProviderPrompt, let server = state.selectedServer {
            next.appendSection(.prompt, item: .prompt, row: .providerSetup(serverId: server.id, serverName: server.name))
        } else if state.showsRoamMove, let server = state.selectedServer {
            next.appendSection(.prompt, item: .prompt, row: .roamMove(serverId: server.id))
        }

        if state.showsPushDiscovery, let serverId = state.activeServerId {
            next.appendSection(
                .pushDiscovery,
                item: .pushDiscovery,
                row: .pushDiscovery(serverId: serverId, status: PushDiscoveryProgress.status(of: pushDiscoveryProgress, for: serverId))
            )
        }

        // A refused pairing is why the data is cached, and pulling to retry is refused again.
        // A waking server is retried on its own: the list says so instead of Pull to retry.
        if !data.isEmpty, let server = state.selectedServer {
            if state.isUnpaired {
                next.appendSection(.cachedWarning, item: .unpaired, row: .unpaired(server))
            } else if state.isWaking {
                next.appendSection(.cachedWarning, item: .waking, row: .waking(serverName: server.name))
            } else if state.refreshFailed || state.transportUnavailable {
                next.appendSection(.cachedWarning, item: .cachedWarning, row: .cachedWarning(serverName: server.name))
            }
        }

        if state.hasSearchQuery {
            if data.isSearching && data.searchMatches.isEmpty {
                next.appendSection(.status, item: .searching, row: .searching)
            } else if data.searchMatches.isEmpty {
                let query = state.search.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                next.appendSection(.status, item: .noMatches, row: .noMatches(query: query))
            } else {
                next.appendSection(.results, header: .title(String(localized: "Results")))
                appendSessions(data.searchMatches, to: .results, item: Item.session)
            }
        } else {
            if let pinned = data.pinned {
                next.appendPinned(
                    pinned, isEditing: pinsSection?.isEditing == true, to: .pinned,
                    item: Item.pinnedSession, foldItem: .pinnedFold, thing: { pinsSection?.row(pinId: $0) }, expand: expand,
                    content: { rowContent(for: $0, data: data) }
                )
            }
            if !data.yourTurn.isEmpty {
                let title = state.connection?.hasPlaces == true ? SessionInboxSectionTitle.sessions : SessionInboxSectionTitle.yourTurn
                next.appendSection(.yourTurn, header: .title(title))
                appendSessions(data.yourTurn, to: .yourTurn, item: Item.session)
            }
            if !data.working.isEmpty {
                next.appendSection(.working, header: .title(SessionInboxSectionTitle.working))
                appendSessions(data.working, to: .working, item: Item.session)
            }
            let now = Date()
            for group in data.stoppedGroups {
                let section = Section.stopped(group.id)
                let isExpanded = isStoppedDayExpanded(group.id, day: group.day)
                next.appendSection(section, header: .group(
                    title: SessionInboxSectionTitle.stopped(day: group.day, now: now, calendar: Calendar.current),
                    isExpanded: isExpanded,
                    accessibilityIdentifier: "workspace.sessionList.\(group.id)",
                    toggle: StoppedDay(groupID: group.id, day: group.day)
                ))
                if isExpanded {
                    appendSessions(group.items, to: section, item: Item.stoppedSession)
                }
            }
            if ProviderSetupPromptPolicy.shouldShowInboxEmptyState(
                isEmpty: data.isEmpty,
                showsProviderSetup: state.showsProviderPrompt || state.showsVersionNotice
            ) {
                next.appendSection(.empty, item: .empty, row: .empty(emptyState(state)))
            }
        }
        list.apply(next)
    }

    private func emptyState(_ state: InboxState) -> EmptyState {
        guard state.activeServerId != nil else { return .noServers }
        if state.isUnpaired, let server = state.selectedServer { return .unpaired(server) }
        if state.isWaking, let server = state.selectedServer { return .waking(serverName: server.name) }
        if state.isSyncing, !state.transportUnavailable, let server = state.selectedServer {
            return .loading(serverName: server.name)
        }
        if state.refreshFailed || state.transportUnavailable, let server = state.selectedServer {
            return .unavailable(serverName: server.name, afterRetry: failedRetryServerId == state.activeServerId)
        }
        return .noActiveSessions(
            serverName: state.selectedServer?.name ?? String(localized: "this server"), hasPlaces: state.connection?.hasPlaces == true
        )
    }

    private func configure(_ cell: UICollectionViewListCell, row: Row) {
        let palette = root.themeStore.activeThemeID.palette
        switch row {
        case .serverVersion(let serverId):
            cell.backgroundConfiguration = .clear()
            cell.contentConfiguration = ServerNoticeConfiguration.olderThanApp(themeID: root.themeStore.activeThemeID) { [weak self] in
                self?.navigation.open(.serverJob(.serverSettings, serverId: serverId))
            }
        case .roamMove(let serverId):
            cell.backgroundConfiguration = .clear()
            cell.contentConfiguration = ServerNoticeConfiguration.roamMove(
                themeID: root.themeStore.activeThemeID,
                onOpen: { [weak self] in
                    guard let self else { return }
                    OnboardingViewController.presentAddServer(from: self, root: root)
                },
                onClose: { RoamMoveNotice.device.close(serverId: serverId) }
            )
        case .providerSetup(let serverId, let serverName):
            cell.backgroundConfiguration = .clear()
            cell.contentConfiguration = ProviderSetupPromptListRow.providerSetup(
                root: root,
                message: String(localized: "Connect a model provider before starting a session on \(serverName)."),
                openAccessibilityIdentifier: "workspace.providerSetup.open"
            ) { [weak self] in
                self?.navigation.open(.page(.modelProviders(ModelProvidersNavTarget(serverId: serverId))))
            }
        case .pushDiscovery(let serverId, let status):
            cell.backgroundConfiguration = .clear()
            cell.contentConfiguration = PushDiscoveryCardConfiguration(
                themeID: root.themeStore.activeThemeID,
                status: status,
                onTurnOn: { [weak self] in self?.turnOnPush(serverId: serverId) },
                onDismiss: { [weak self] in self?.dismissPushDiscovery(serverId: serverId) }
            )
        case .cachedWarning(let serverName):
            var content = UIListContentConfiguration.cell()
            content.image = UIImage(systemName: "exclamationmark.arrow.triangle.2.circlepath")
            content.imageProperties.tintColor = palette.ui.orange
            content.text = String(localized: "Showing cached server data for \(serverName). Pull to retry.")
            content.textProperties.font = .preferredFont(forTextStyle: .subheadline)
            content.textProperties.color = palette.ui.orange
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "workspace.sessionList.cachedWarning"
        case .waking(let serverName):
            var content = UIListContentConfiguration.cell()
            content.image = .icon(.statusRunning)
            content.imageProperties.tintColor = palette.ui.blue
            content.text = ConnectionAvailability.wakingTitle(serverName: serverName)
            content.textProperties.font = .preferredFont(forTextStyle: .subheadline)
            content.textProperties.color = palette.ui.comment
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "workspace.sessionList.waking"
        case .unpaired(let server):
            UnpairedServerState.configureNoticeRow(
                cell, server: server, root: root, palette: palette,
                identifier: "workspace.sessionList.unpaired"
            )
        case .searching:
            cell.contentConfiguration = UIContentUnavailableConfiguration.loadState(
                .loading(String(localized: "Searching sessions…")),
                palette: palette
            )
        case .noMatches(let query):
            cell.contentConfiguration = UIContentUnavailableConfiguration.loadState(
                .noResults(query: query),
                palette: palette
            )
        case .empty(let empty):
            cell.contentConfiguration = UIContentUnavailableConfiguration.loadState(
                loadState(for: empty),
                palette: palette
            )
        }
    }

    private func loadState(for empty: EmptyState) -> LoadState {
        switch empty {
        case .noServers:
            return .empty(
                title: String(localized: "No Servers"),
                systemImage: "server.rack",
                message: String(localized: "Pair with a server to get started.")
            )
        case .loading(let serverName):
            return .loading(String(localized: "Refreshing \(serverName)…"))
        case .waking(let serverName):
            return .empty(
                title: ConnectionAvailability.wakingTitle(serverName: serverName),
                systemImage: IconRole.statusRunning.appleName
            )
        case .unavailable(let serverName, let afterRetry):
            return .failed(
                title: String(localized: "Server Data Unavailable"),
                message: afterRetry
                    ? String(localized: "\(serverName) is still unavailable after retry.")
                    : String(localized: "What is on \(serverName) can't be shown now."),
                retry: RetryAction { [weak self] in
                    Task { await self?.retryVisibleServer() }
                }
            )
        case .unpaired(let server):
            return UnpairedServerState.loadState(serverId: server.id, serverName: server.name, root: root)
        case .noActiveSessions(let serverName, let hasPlaces):
            return .empty(
                title: hasPlaces ? String(localized: "No Sessions") : String(localized: "No Active Sessions"),
                systemImage: "text.bubble",
                message: hasPlaces
                    ? String(localized: "No sessions on \(serverName) yet. Start one below, or choose a project from the sidebar.")
                    : String(localized: "No active sessions on \(serverName). Start a quick session or choose a workspace from the sidebar.")
            )
        }
    }

    // MARK: Actions

    /// Server Settings' turn-on path: the relay disclosure, then registration, which asks
    /// iOS for notification permission. The card leaves when push is on (`PushDiscovery`
    /// closes as the opt-in is saved) and says why when it could not turn on.
    private func turnOnPush(serverId: String) {
        guard let connection = coordinator.connection(for: serverId) else { return }
        PushEnableFlow.start(
            connection: connection,
            presenter: self,
            openPrivacyPolicy: { [weak self] in
                self?.root.opener.follow(.webLink(AppSupportLinks.privacyPolicyURL))
            },
            progress: { [weak self] outcome in
                switch outcome {
                case .cancelled, .enabled: self?.pushDiscoveryProgress = nil
                case .working: self?.pushDiscoveryProgress = PushDiscoveryProgress(serverId: serverId, status: .working)
                case .failed(let message):
                    self?.pushDiscoveryProgress = PushDiscoveryProgress(serverId: serverId, status: .failed(message))
                }
            }
        )
    }

    private func dismissPushDiscovery(serverId: String) {
        pushDiscoveryProgress = nil
        PushDiscovery.close(serverId: serverId)
    }

    private func open(_ item: InboxItem) {
        guard let chat = chatTarget(item) else {
            showError(String(localized: "Session route is unavailable"))
            return
        }
        let askedAt = searchStore.askedAt(for: item.session.id)
        applySearchNavigation(.willOpenDestination)
        item.connection.sessionStore.cacheSessionForNavigation(normalized(item), askedAt: askedAt)
        let workspaceTarget = item.workspace.map { WorkspaceNavTarget(serverId: item.serverId, workspace: $0) }
        // A list in a side pane opens its rows there; the window's own pane is
        // the main leaf, as every row opened before panes could hold a chat.
        navigation.open(
            .chat(chat),
            from: .row(paneLeaf ?? navigation.panes.mainLeafID, workspace: workspaceTarget)
        )
        applySearchNavigation(.didOpenDestination)
    }

    /// The row's record with its workspace filled from the row when it has
    /// none, so its lock and its list are its own.
    private func normalized(_ item: InboxItem) -> Session {
        var session = item.session
        if session.workspaceId == nil || session.workspaceId?.isEmpty == true {
            session.workspaceId = item.workspace?.id
        }
        if session.workspaceName == nil || session.workspaceName?.isEmpty == true {
            session.workspaceName = item.workspace?.name
        }
        return session
    }

    /// The row's chat as the open names it; nil when its route cannot be
    /// scoped. Reading it caches nothing: a menu or a drag asks for it too.
    private func chatTarget(_ item: InboxItem) -> WorkspaceSessionNavTarget? {
        let session = normalized(item)
        guard let routeScope = SessionInboxSessionRouting.routeScope(for: session) else { return nil }
        return WorkspaceSessionNavTarget(
            serverId: item.serverId, sessionId: item.session.id,
            workspaceId: session.workspaceId, routeScope: routeScope
        )
    }

    /// The Next and Previous Session commands: opens the session `offset`
    /// places from `sessionId` in this list's order, the way tapping its row does.
    /// Nil when this list has no such session to open.
    func openerForAdjacentSession(to sessionId: String?, offset: Int) -> (@MainActor () -> Void)? {
        guard let id = SessionAdjacency.neighbor(of: sessionId, in: liveSessionIds, offset: offset),
              let item = itemsById[id] else { return nil }
        return { [weak self] in self?.open(item) }
    }

    private func toggleThread(_ root: Session) {
        if expandedThreadRoots.remove(root.id) == nil {
            expandedThreadRoots.insert(root.id)
        }
    }

    /// Stops or resumes on the session's own route.
    private func setRunning(_ running: Bool, _ item: InboxItem) async {
        guard let routeScope = SessionInboxSessionRouting.routeScope(for: item.session) else { return }
        await SessionListLifecycle.setRunning(
            running, item.session, scope: routeScope, connection: item.connection
        ) { showError($0) }
    }

    private func confirmDelete(_ pending: PendingDelete) {
        let id = pending.session.id
        let sourceView = list.cell(forFirstOf: [.pinnedSession(id), .session(id), .stoppedSession(id)])
        Confirmation.deleteSession(pending.session).present(from: self, anchor: sourceView) { [weak self] in
            Task { await self?.delete(pending) }
        }
    }

    func delete(_ pending: PendingDelete) async {
        guard let connection = coordinator.connection(for: pending.serverId) else { return }
        guard await connection.scopedLocks.authorize(.session(pending.session, serverId: pending.serverId)) else { return }
        await SessionListLifecycle.delete(
            pending.session,
            scope: pending.routeScope,
            serverId: pending.serverId,
            connection: connection,
            drafts: root.composerDraftStore
        ) { showError($0) }
    }

    private func showError(_ message: String) {
        errorAlerts.show(message: message)
    }

    private func switchVisibleServer() {
        errorAlerts.dismiss()
        navigation.open(.place(.allSessions))
    }

    func startQuickSession(dictate: Bool) {
        guard isFrontOfNavigationStack else { return }
        navigation.presentQuickSession(
            QuickSessionStart(context: root.windowQuickSessionContext, mode: dictate ? .dictation : .message),
            from: .sessionListBar
        )
    }

    func openNowPlaying() {
        guard isFrontOfNavigationStack,
              let player = root.windowConnection?.audioPlayer else {
            return
        }
        InAppNowPlayingChrome.presentPlayer(player, from: self)
    }

    private func openFiles() {
        guard isFrontOfNavigationStack, let serverId = root.windowServerId else { return }
        navigation.open(.page(.fileBrowser(FileBrowserNavTarget.hostHome(serverId: serverId))))
    }

    // MARK: E2E launch hints

    private func applyE2ELaunchHintsIfNeeded() {
        autoOpenE2EWorkspaceIfRequested()
        autoOpenE2ESessionIfRequested()
    }

    private func autoOpenE2EWorkspaceIfRequested() {
        guard !hasAutoOpenedE2EWorkspace,
              navigation.workspaceStackRouteElements.isEmpty,
              let workspaceName = ProcessInfo.processInfo.environment["OPPI_E2E_AUTO_OPEN_WORKSPACE"],
              !workspaceName.isEmpty,
              let serverId = root.windowServerId,
              let connection = root.windowConnection,
              let workspace = connection.workspaceStore.workspaces.first(where: { $0.name == workspaceName })
        else { return }

        hasAutoOpenedE2EWorkspace = true
        navigation.open(.place(.sessions(WorkspaceNavTarget(serverId: serverId, workspace: workspace))))
    }

    private func autoOpenE2ESessionIfRequested() {
        let serverId = root.windowServerId
        guard !hasAutoOpenedE2ESession,
              let sessionId = ProcessInfo.processInfo.environment["OPPI_E2E_AUTO_OPEN_SESSION_ID"],
              !sessionId.isEmpty,
              // A requested workspace opens the session from its own list instead.
              ProcessInfo.processInfo.environment["OPPI_E2E_AUTO_OPEN_WORKSPACE"] == nil,
              let item = sessionItems(serverId: serverId, connection: root.windowConnection)
                .first(where: { $0.session.id == sessionId })
        else { return }

        hasAutoOpenedE2ESession = true
        open(item)
    }

    // MARK: Bars

    /// Rail and compact bars. Items rebuild when their set changes; the
    /// SwiftUI controls inside them update in place.
    ///
    /// Message stays installed while a chat is pushed over this list. Bar
    /// items belong to this controller, and the chat shows its own (none,
    /// with the toolbar hidden), so the capsule never sits on the chat's
    /// composer. Kept installed, it slides in with the pop instead of
    /// appearing after it, when the shell's routes catch up.
    private func syncBars(_ state: InboxState) {
        let joinsRail = SessionListBarItems.joinsRail(traitCollection)
        let palette = root.themeStore.activeThemeID.palette
        let titleFont = UIFont.barScaled(.headline, .semibold, traits: traitCollection)
        if titleLabel.font != titleFont { titleLabel.font = titleFont }
        // No Message mic while a Live Voice call holds the microphone; read here, in the
        // observed pass, so the mic goes and comes back with the call.
        let showsDictation = SessionInboxComposeChrome.showsDictationShortcut(hasActivePlayback: state.hasActivePlayback)
            && !root.liveVoiceCalls.ownsMicrophone
        let player = state.connection?.audioPlayer
        let showsFiles = state.connection?.offersHostFiles ?? true

        if !joinsRail {
            bottomBar.update(
                showsDictation: showsDictation,
                hasActivePlayback: state.hasActivePlayback,
                toolbar: state.toolbar,
                player: player,
                columnWidth: columnWidth,
                trailingReserve: SessionInboxComposeChrome.messageCapsuleTrailingReserve(showsFiles: showsFiles)
            )
        }
        if let server = state.selectedServer {
            let model = HostSwitcherModel(
                coordinator: coordinator,
                serverStore: coordinator.serverStore,
                navigation: navigation,
                current: server,
                destination: .inbox
            ) { [weak self] _ in self?.switchVisibleServer() }
            if let switcher, switcher.joinsRail == joinsRail {
                switcher.update(model)
            } else {
                switcher = SessionListServerSwitcher(model: model, joinsRail: joinsRail)
            }
        }

        let bars = BarState(
            joinsRail: joinsRail,
            hasServer: state.selectedServer != nil,
            showsNowPlaying: state.toolbar.showsNowPlayingPill && player != nil,
            parksNowPlayingNextToCompose: state.toolbar.parksNowPlayingNextToCompose,
            showsFiles: showsFiles,
            canOpenFiles: SessionInboxComposeChrome.canOpenFiles(hasServer: state.activeServerId != nil),
            showsDictation: showsDictation,
            themeID: root.themeStore.activeThemeID
        )
        if bars != barState {
            barState = bars
            installBarItems(bars, palette: palette, showsDictation: showsDictation)
        }
    }

    private func installBarItems(_ bars: BarState, palette: ThemePalette, showsDictation: Bool) {
        let railTint = SessionListBarItems.railTint(palette)
        var trailing: [UIBarButtonItem] = []
        var pinned: [UIBarButtonItem] = []
        var bottom: [UIBarButtonItem] = []

        if bars.joinsRail {
            // Message, then the pinned server switcher. A text principal would
            // keep a horizontal bar, so the system title stays.
            navigationItem.titleView = nil
            trailing.append(bottomBar.railCompose(showsDictation: showsDictation, tint: railTint))
            if bars.hasServer, let switcher {
                pinned.append(SessionListBarItems.railItem(switcher.item, priority: .keep))
            }
            if bars.showsNowPlaying {
                trailing.append(bottomBar.railNowPlaying(tint: railTint))
            }
            // Bottom-anchored: spacers cannot push a rail item down.
            if bars.showsFiles {
                bottom.append(SessionListBarItems.files(
                    isEnabled: bars.canOpenFiles,
                    accessibilityLabel: String(localized: "Open server files"),
                    railTitle: String(localized: "Files"),
                    palette: palette
                ) { [weak self] in self?.openFiles() })
            }
        } else {
            // The title leads, after the sidebar button. An empty title view
            // hides the centered system title but keeps `title` for Back.
            navigationItem.titleView = hiddenSystemTitle
            if bars.hasServer, let switcher {
                trailing.append(switcher.item)
            }
            bottom = bottomBar.items(
                showsNowPlaying: bars.showsNowPlaying,
                parksNowPlayingNextToCompose: bars.parksNowPlayingNextToCompose,
                files: bars.showsFiles ? SessionListBarItems.files(
                    isEnabled: bars.canOpenFiles,
                    accessibilityLabel: String(localized: "Open server files"),
                    railTitle: nil,
                    palette: palette
                ) { [weak self] in self?.openFiles() } : nil
            )
        }

        var leadingGroups: [UIBarButtonItemGroup] = []
        if !bars.joinsRail {
            let titleItem = SessionListBarItems.horizontalOnly(UIBarButtonItem(customView: titleLabel))
            titleItem.hidesSharedBackground = true
            leadingGroups.append(UIBarButtonItemGroup(barButtonItems: [titleItem], representativeItem: nil))
        }
        navigationItem.setLeadingGroups(leadingGroups)
        navigationItem.trailingItemGroups = trailing.isEmpty
            ? [] : [UIBarButtonItemGroup(barButtonItems: trailing, representativeItem: nil)]
        navigationItem.pinnedTrailingGroup = pinned.isEmpty
            ? nil : UIBarButtonItemGroup(barButtonItems: pinned, representativeItem: nil)
        setToolbarItems(bottom, animated: false)
        if navigationController?.topViewController === self {
            navigationController?.setToolbarHidden(bottom.isEmpty, animated: false)
        }
    }
}

// MARK: - Model

extension SessionInboxViewController {
    struct PendingDelete {
        let serverId: String
        let routeScope: SessionRouteScope
        let session: Session
    }
}

private extension SessionInboxViewController {
    struct InboxItem {
        let serverId: String
        let connection: ServerConnection
        let session: Session
        let workspace: Workspace?
    }

    struct ViewData {
        /// Pinned's rows (`SessionListPinned`); nil while searching or with no pins here.
        let pinned: SessionListPinned.Plan?
        /// Every session, on a server with places.
        let yourTurn: [SessionListEntry]
        let working: [SessionListEntry]
        let stoppedGroups: [SessionInboxStoppedDayGroup<SessionListEntry>]
        let searchMatches: [SessionListEntry]
        /// Inbox items by session id, for row context and routing.
        let itemsById: [String: InboxItem]
        let isSearching: Bool
        let isEmpty: Bool
    }

    struct InboxState {
        let activeServerId: String?
        let connection: ServerConnection?
        let selectedServer: PairedServer?
        let search: SessionListSearchNavigationPersistence.State
        let hasSearchQuery: Bool
        let hasActivePlayback: Bool
        let toolbar: InAppNowPlayingChrome.SessionListToolbar
        let showsVersionNotice: Bool
        let showsProviderPrompt: Bool
        let showsRoamMove: Bool
        let showsPushDiscovery: Bool
        let refreshFailed: Bool
        /// The server refused this device's pairing (`ServerConnection.devicePairing`).
        let isUnpaired: Bool
        /// The server is waking (`ServerConnection.isWakingServer`).
        let isWaking: Bool
        let transportUnavailable: Bool
        let isSyncing: Bool
    }

    struct Observed: Equatable {
        var searchText: String
        var isSearchPresented: Bool
        var covered: Bool
        var activeServerId: String?
        var stackCount: Int
    }

    enum Section: Hashable {
        case prompt
        case pushDiscovery
        case cachedWarning
        case status
        case results
        case pinned
        case yourTurn
        case working
        case stopped(String)
        case empty
    }

    /// Session rows by session id; one fixed id per state row. A stopped row
    /// has its own id, so a session that stops leaves Working and arrives in
    /// its day group instead of moving between them; so does a pinned row
    /// (and its thread's rows), and Pinned's fold row.
    enum Item: Hashable {
        case prompt
        case pushDiscovery
        case cachedWarning
        case unpaired
        case waking
        case searching
        case noMatches
        case empty
        case session(String)
        case stoppedSession(String)
        case pinnedSession(String)
        case pinnedFold
    }

    /// A row that is not a session.
    enum Row: Equatable {
        case serverVersion(serverId: String)
        case providerSetup(serverId: String, serverName: String)
        case roamMove(serverId: String)
        case pushDiscovery(serverId: String, status: PushDiscoveryCardConfiguration.Status)
        case cachedWarning(serverName: String)
        case unpaired(PairedServer)
        case waking(serverName: String)
        case searching
        case noMatches(query: String)
        case empty(EmptyState)
    }

    enum EmptyState: Equatable {
        case noServers
        case loading(serverName: String)
        case waking(serverName: String)
        case unavailable(serverName: String, afterRetry: Bool)
        case unpaired(PairedServer)
        case noActiveSessions(serverName: String, hasPlaces: Bool)
    }

    /// An expandable stopped-day group's toggle.
    struct StoppedDay: Equatable {
        let groupID: String
        let day: Date
    }

    struct BarState: Equatable {
        let joinsRail: Bool
        let hasServer: Bool
        let showsNowPlaying: Bool
        let parksNowPlayingNextToCompose: Bool
        /// The server serves its folders.
        let showsFiles: Bool
        let canOpenFiles: Bool
        /// The rail's Message item offers Dictate only with the mic.
        let showsDictation: Bool
        let themeID: ThemeID
    }
}

/// Inbox-local search and stopped-group expansion belong to the visible host.
/// Compact host jobs stay mounted over inbox, so a host change must reset these
/// without popping to All Sessions.
enum SessionInboxHostChange {
    @MainActor
    static func reset(
        searchText _: String,
        expandedStoppedGroupIDs _: Set<String>,
        collapsedStoppedGroupIDs _: Set<String>,
        searchStore: SessionSearchStore
    ) -> (searchText: String, expandedStoppedGroupIDs: Set<String>, collapsedStoppedGroupIDs: Set<String>) {
        searchStore.clear()
        return ("", [], [])
    }
}

/// Which session the Next and Previous Session commands move to.
enum SessionAdjacency {
    /// The id `offset` places from `current` in `ids`, wrapping at the ends.
    /// A current session the list does not hold (a stopped one, a thread
    /// child) starts at the first id going forward and the last going back.
    /// Nil when moving would land on `current` itself or `ids` is empty.
    static func neighbor(of current: String?, in ids: [String], offset: Int) -> String? {
        guard !ids.isEmpty, offset != 0 else { return nil }
        let target: String
        if let current, let index = ids.firstIndex(of: current) {
            let count = ids.count
            target = ids[((index + offset) % count + count) % count]
        } else {
            target = offset > 0 ? ids[0] : ids[ids.count - 1]
        }
        return target == current ? nil : target
    }
}

enum SessionInboxSessionRouting {
    static func routeScope(for session: Session) -> SessionRouteScope? {
        session.routeScope
    }

    static func allSessionsContext(for session: Session, workspaceName: String?) -> String? {
        SessionRowPresentationBuilder.allSessionsWorkspaceContext(
            for: session,
            workspaceName: workspaceName
        )
    }
}
