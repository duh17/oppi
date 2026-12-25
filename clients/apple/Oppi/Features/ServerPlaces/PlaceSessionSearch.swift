import UIKit

/// The search on a project's page: that project's own sessions, by name and by what was said in them, found and
/// drawn as a workspace's list does (`SessionSearchStore`, `SessionListCollection`). The results lie over the
/// page while there is a query. The page keeps one only while it shows the project, so a locked one has none.
@MainActor
final class PlaceSessionSearch {
    enum Section: Hashable { case status, results }
    enum Item: Hashable { case status, session(String) }
    enum Row: Equatable { case searching, noMatches(query: String) }
    typealias List = SessionListCollection<Section, Item, Row, Never>

    /// What draws the page, under the results.
    private(set) weak var screen: PluginScreenViewController?
    private weak var page: ServerPlaceViewController?
    private let place: ServerPlaceNavTarget
    private let root: AppRootEnvironment
    private let connection: ServerConnection
    private let search = ScreenSearchController(prompt: String(localized: "Search sessions"))
    private let store = SessionSearchStore()
    /// Made with the first query.
    private var list: List?
    /// The bar is on screen since the page last appeared, so it may hide as the list scrolls.
    private var isBarSettled = false
    /// The page came (back) on screen: the query it has is asked anew.
    private var asksAnew = true
    private var seen: Seen?

    private struct Seen: Equatable {
        var text: String
        var isPresented: Bool
        var isCovered: Bool
    }

    init(on page: ServerPlaceViewController, over screen: PluginScreenViewController, root: AppRootEnvironment, connection: ServerConnection) {
        self.page = page
        self.screen = screen
        self.root = root
        self.connection = connection
        place = page.place
        search.bind(get: { [weak self] in self?.state ?? .init() }, set: { [weak self] in self?.state = $0 })
        search.install(on: page, alwaysVisible: false)
        page.setContentScrollView(screen.collectionView, for: .top)
    }

    /// Takes the search, its query and its results off the page.
    func end() {
        if let page {
            search.uninstall(from: page)
            page.setContentScrollView(nil, for: .top)
        }
        // After the bar, which writes its text here as it goes.
        state = .init()
        list?.removeAll()
        list?.collectionView.removeFromSuperview()
    }

    // MARK: From the page's lifecycle

    /// One pass of the page's `updateProperties()`; what it says shapes the page's toolbar.
    func update(hasActivePlayback: Bool) -> InAppNowPlayingChrome.SessionListToolbar {
        followState()
        let state = state
        let toolbar = InAppNowPlayingChrome.sessionListToolbar(
            hasActivePlayback: hasActivePlayback, isSearchPresented: state.isSearchPresented
        )
        search.show(state, toolbar: toolbar)
        showResults(of: state.searchText)
        return toolbar
    }

    func pageAppeared() {
        isBarSettled = false
        settleBar()
    }

    /// A bar told to hide, or a search started, before the navigation bar holds it comes in collapsed or not at all.
    func settleBar() {
        guard !isBarSettled, let page, search.searchController.searchBar.window != nil else { return }
        isBarSettled = true
        search.hostDidAppear(page)
        search.setPresented(state.isSearchPresented)
    }

    func pageLeft() {
        // No pass may come between the push and here: Back must see covered, then uncovered.
        if isCovered {
            reduce(.coverageChanged(isCovered: true))
            seen?.isCovered = true
        }
        list?.tallies.setActive(false)
        asksAnew = true
    }

    /// The last result scrolls clear of the page's line.
    func setBottomInset(_ inset: CGFloat) {
        guard let results = list?.collectionView, results.contentInset.bottom != inset else { return }
        results.contentInset.bottom = inset
    }

    // MARK: State

    private var pane: PaneID { page?.paneLeaf ?? root.navigation.panes.mainLeafID }

    /// Kept in the window's navigation, as the other lists' are, across a chat opened from a result.
    private var state: SessionListSearchNavigationPersistence.State {
        get { root.navigation.search(of: key) }
        set { root.navigation.setSearch(newValue, of: key) }
    }

    /// Named with the server: every Pi Roam's Global has the same id.
    private var key: SessionListSearchKey {
        SessionListSearchKey(pane: pane, workspaceId: place.placeId, serverId: place.serverId)
    }

    /// Something opened on the page in its pane. A side pane's first page can stand under its link in the route.
    private var isCovered: Bool {
        let mine = WorkspaceStackRouteElement.utility(.serverPlace(place))
        if let leaf = page?.paneLeaf {
            let shown = root.navigation.panes.stack(of: leaf)?.elements ?? []
            return shown.count > 1 && shown.last != mine
        }
        let shown = root.navigation.workspaceStackRouteElements
        return shown.last != mine && shown.contains(mine)
    }

    private func reduce(_ event: SessionListSearchNavigationPersistence.Event) {
        let next = SessionListSearchNavigationPersistence.reduce(state, event: event, isCoveredByDestination: isCovered)
        if next != state { state = next }
    }

    private func followState() {
        let now = Seen(text: state.searchText, isPresented: state.isSearchPresented, isCovered: isCovered)
        let before = seen
        seen = now
        if let before, before != now {
            if before.text != now.text { reduce(.searchTextChanged(now.text)) }
            if before.isPresented != now.isPresented { reduce(.searchPresentationChanged(now.isPresented)) }
            if before.isCovered != now.isCovered { reduce(.coverageChanged(isCovered: now.isCovered)) }
        }
        if asksAnew || before?.text != now.text { ask() }
    }

    private func ask() {
        asksAnew = false
        store.search(query: state.searchText, workspaceId: place.placeId, apiClient: connection.sessionSearchClient)
    }

    // MARK: Results

    private func showResults(of query: String) {
        guard let page, let screen else { return }
        let matches = store.sessionListMatches(
            localSessions: connection.sessionStore.listProjectionSessions(workspaceId: place.placeId),
            query: query, serverId: place.serverId, connection: connection
        )
        if screen.view.isHidden != (matches != nil) {
            screen.view.isHidden = matches != nil
            let list = list ?? makeList(over: screen, on: page)
            self.list = list
            list.collectionView.isHidden = matches == nil
            page.setContentScrollView(matches == nil ? screen.collectionView : list.collectionView, for: .top)
        }
        guard let list else { return }
        list.tallies.setActive(matches != nil)
        guard let matches else { return }
        list.collectionView.backgroundColor = root.themeStore.backgroundColor
        var next = List.Snapshot()
        if matches.isEmpty {
            next.appendSection(.status, item: .status, row: store.isSearching
                ? .searching : .noMatches(query: query.trimmingCharacters(in: .whitespacesAndNewlines)))
        } else {
            next.appendSection(.results, header: .title(String(localized: "Results")))
            next.append(sessions: SessionListEntries.flat(matches.map(\.session)), to: .results, item: Item.session) { entry in
                SessionListRowContent.make(
                    entry: entry, connection: connection, searchSnippet: store.snippetsBySessionId[entry.session.id],
                    lockTarget: { [place] in .session($0, serverId: place.serverId) },
                    callBadge: root.liveVoiceCalls.rowBadge(serverId: place.serverId, sessionId: entry.session.id),
                    tallies: list.tallies.tallies(for: entry.session.id, connection: connection)
                )
            }
        }
        list.apply(next)
    }

    private func makeList(over screen: PluginScreenViewController, on page: ServerPlaceViewController) -> List {
        let list = List(
            root: root, appearance: .insetGrouped,
            actions: screen.sessionRowActions { [weak self] in self?.open($0) },
            iconAssetCache: { [connection] in connection.iconAssetCache },
            configureRow: { [weak self] cell, row in self?.configure(cell, row) },
            onToggle: { _ in }
        )
        list.connectionForSession = { [connection] _ in connection }
        list.refreshControl.addAction(UIAction { [weak self] _ in self?.refresh() }, for: .valueChanged)
        list.collectionView.frame = page.view.bounds
        list.collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        page.view.insertSubview(list.collectionView, aboveSubview: screen.view)
        return list
    }

    private func configure(_ cell: UICollectionViewListCell, _ row: Row) {
        let state: LoadState = switch row {
        case .searching: .loading(String(localized: "Searching sessions…"))
        case .noMatches(let query): .noResults(query: query)
        }
        cell.contentConfiguration = UIContentUnavailableConfiguration.loadState(state, palette: root.themeStore.activeThemeID.palette)
    }

    private func refresh() {
        ask()
        Task { [weak self] in
            await self?.page?.reading.retry()
            self?.list?.refreshControl.endRefreshing()
        }
    }

    private func open(_ session: Session) {
        guard let chat = screen?.chat(session) else { return }
        let askedAt = store.askedAt(for: session.id)
        reduce(.willOpenDestination)
        connection.sessionStore.cacheSessionForNavigation(session, askedAt: askedAt)
        root.navigation.open(.chat(chat), from: .row(pane))
        reduce(.didOpenDestination)
    }
}
