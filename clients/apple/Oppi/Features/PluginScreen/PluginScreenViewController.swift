import UIKit

/// One page of a server plugin's sidebar entry, drawn from the page the server watches for it
/// (`PluginScreenStream`, `protocol/screens.json`). The page is data in a closed vocabulary:
/// sections of rows (`PluginScreens.rowFields`), the page's own state, up to two bar buttons, and
/// an optional submit that makes it a form. A `markdown` row is a document drawn bare on the page
/// (`PluginScreenMarkdownCell`): charts and tables reading host files in its folder. Every page
/// draws as one dense table in the look of Settings (`PluginScreenStyle`): a card per section on
/// the list kit's base (`ListScreenController`), styled by row kind and fields only, so
/// nothing here knows which plugin it draws.
///
/// The page watches while it is on screen: appearing watches again and takes the current value,
/// leaving unwatches and keeps the last rows. A form keeps a local draft of its toggles,
/// choices and fields, so typing never goes to the server until Submit. A tap's row shows as
/// pending until its result; a failure shows under the row's section. Navigation comes only
/// from the person's taps: an item's `push`, a bar button's `present`, or an action's result.
///
/// An entry's sidebar page (`showsHost`) leads with the host row, as the native catalogs do: it
/// follows the window's server, and choosing another server watches the same page there. A page
/// that is a destination of the server menu (`serverMenu`) shows its server as that menu's bar
/// pill instead, as the other server pages do. A page with `search` filters its item rows on the
/// device; an item with `file` opens that host file in the app's own viewer (`HostFileScreen`).
/// A page a pinned server route embeds (`PinnedServerRouting`) writes its bar into that route's
/// item, and the route replaces it when its server changes.
///
/// Running work: an item with `since` counts up, every such count on the page advanced by the
/// page's one clock, which runs once a second only while the page shows one; `progress` is a
/// static bar. Nothing animates: only the chat timeline does. An item's `action` is a small
/// bordered button at its trailing edge, asking first through the button rows' confirmation; its
/// `actions` are its trailing swipe and its context menu (a long press, a secondary click on Mac),
/// asking first the same way; its `detail` rows open in place under it from a chevron. A section the server sends `collapsed`
/// opens folded, and its header's chevron folds and unfolds it; the person's choice holds while
/// the page is open. A `tiles` row draws its places as the Pinned screen does (`PlaceTilesView`).
///
/// A row of a kind this app does not know, from a newer server, or of a known kind missing a field
/// it needs (`PluginScreenRow.drawsAsItself`), draws its `fallback` as plain text that does nothing
/// on tap, so an action it carries is never sent; the page then ends with
/// one footnote to update the app.
@MainActor
final class PluginScreenViewController: ListScreenController<String, String> {
    let entry: String
    /// `server`, `workspace:<id>`, or `session:<id>` for a chat view.
    let scope: String
    let page: String
    /// The sidebar's root page of the entry: the host row, and the window's server.
    let showsHost: Bool
    /// The server-menu destination this page is (a view the server lists there): its server
    /// shows as the menu's pill in the bar, in place of the host row.
    let serverMenu: HostSwitcherDestination?
    private var switcher: SessionListServerSwitcher?
    /// The server the page watches when it is not the window's: a page opened from that
    /// server's Server Settings, or embedded in a route pinned to it. Nil follows the window's.
    private let pinned: ServerConnection?
    /// Closes the page where its host, not a stack or a presentation, holds it: a chat view in its
    /// chat's drawer or its pane. Its view going (`gone`) and an action's `pop` close it this way.
    private let onClose: (() -> Void)?
    /// The page is the root of a pane beside its chat, which its own Close shuts.
    private let showsClose: Bool
    /// What the holder adds to the page's … menu, read as it opens: a chat view's Pin or Unpin.
    /// The page shows no … without it.
    let pinMenu: (() -> [UIMenuElement])?

    /// Embedded in a pinned server route, which owns the bar and what the server gets.
    private var isPinnedPage: Bool { parent is any PinnedServerRouting }

    private let root: AppRootEnvironment
    private let fallbackTitle: String
    private var stream: PluginScreenStream?
    private var watchId: String?
    private var replica = PluginScreenReplica()
    private var content: PluginScreenPage? { didSet { setNeedsUpdateProperties() } }
    /// Why the page stopped: the server refused a value, or ended the watch.
    private var problem: String? { didSet { setNeedsUpdateProperties() } }
    /// The page is still loading `loadingDeadline` after its watch: it shows a failure with
    /// Retry, which reconnects the stream, instead of a spinner that may never end.
    private var stalled = false { didSet { setNeedsUpdateProperties() } }
    private var stallTimer: Task<Void, Never>?
    /// How long a page may load before it shows as stalled; tests shorten it.
    var loadingDeadline: Duration = .seconds(15)
    /// A form's values by row id, kept here until Submit.
    private var draft: [String: JSONValue] = [:]
    /// Rows (or the bar or the submit) whose action is in flight.
    private var pending: Set<String> = [] { didSet { setNeedsUpdateProperties() } }
    /// An action's answer closed the page (`pop`); a later `ended` from an older server must not
    /// close it again.
    private var closedByAction = false
    /// The last failed action's words, by the section of the row that asked.
    private var failures: [String: String] = [:] { didSet { setNeedsUpdateProperties() } }
    private var barButtons: [String: UIBarButtonItem] = [:]
    /// The bar's search, once the page asks for one; the query filters item rows.
    private var search: ScreenSearchController?
    private var query = "" { didSet { setNeedsUpdateProperties() } }
    private lazy var submitItem = UIBarButtonItem()
    /// Items whose detail the person opened, by row id; kept while the page is open.
    private var expanded: Set<String> = [] { didSet { setNeedsUpdateProperties() } }
    /// Sections the person folded or unfolded, by id; the server's `collapsed` until they do.
    private var folds: [String: Bool] = [:] { didSet { setNeedsUpdateProperties() } }
    /// The page's one clock: it runs while the page is on screen and shows an item's count.
    private var clock: Timer?

    private static let hostSection = "\u{1}host"
    private static let hostRow = "\u{1}host"
    private static let stateSection = "\u{1}state"
    private static let noResultsSection = "\u{1}noResults"
    private static let failureSection = "\u{1}failure"
    private static let failureRow = "\u{1}failure"
    private static let updateSection = "\u{1}update"
    private static let updateRow = "\u{1}update"

    init(
        entry: String, scope: String = "server", page: String, title: String, root: AppRootEnvironment,
        showsHost: Bool = false, serverMenu: HostSwitcherDestination? = nil, connection: ServerConnection? = nil,
        onClose: (() -> Void)? = nil, showsClose: Bool = false, pinMenu: (() -> [UIMenuElement])? = nil
    ) {
        self.entry = entry
        self.scope = scope
        self.page = page
        self.showsHost = showsHost
        self.serverMenu = serverMenu
        self.pinned = connection
        self.onClose = onClose
        self.showsClose = showsClose && onClose != nil
        self.pinMenu = pinMenu
        self.root = root
        self.fallbackTitle = title
        super.init(
            title: title, listIdentifier: "screen.\(entry).\(page).list",
            headers: true, footers: true, endsAtKeyboard: true, dismissesKeyboardOnDrag: true
        )
        traitOverrides.appRootEnvironment = root
    }

    private var palette: ThemePalette { ThemeRuntimeState.currentPalette() }
    private var isForm: Bool { content?.submit != nil }
    private var coordinator: ConnectionCoordinator { root.coordinator }

    /// The page's server, which the host row and `namesHost` headers show.
    private var hostServer: PairedServer? {
        coordinator.serverStore.servers.first { $0.id == (pinned?.currentServerId ?? root.windowServerId) }
    }

    /// The connection the page watches and opens files over.
    private var connection: ServerConnection? { pinned ?? root.windowConnection }

    // MARK: - Watch

    /// Appearing watches the page again (the server answers with its current value); a pull to
    /// refresh asks the plugin to read its source again.
    override var loadPolicy: LoadPolicy { .eachAppearance }

    /// The host page follows the window's server; any other page stays on the server it opened on.
    override func loadSubject() -> AnyHashable? {
        showsHost ? AnyHashable(root.windowServerId) : nil
    }

    /// Another server: the old one's page and draft go, and its watch with them.
    override func subjectDidChange() {
        if let watchId { stream?.unwatch(watchId) }
        watchId = nil
        stream = nil
        replica = PluginScreenReplica()
        content = nil
        problem = nil
        stopStallTimer()
        draft = [:]
        failures = [:]
        expanded = []
        folds = [:]
        query = ""
        search?.setText("")
    }

    override func load() async throws {
        if watchId != nil, loadTrigger == .ask {
            // A pull also asks a document row's sources and files again.
            for case let cell as PluginScreenMarkdownCell in collectionView.visibleCells { cell.revalidateFiles() }
            return await perform("refresh", row: nil, section: nil)
        }
        // The host page waits for the chosen server's client before it watches there.
        if showsHost, stream == nil, let serverId = root.windowServerId {
            _ = await coordinator.apiClientReady(for: serverId)
            guard !Task.isCancelled, root.windowServerId == serverId else { return }
        }
        startWatching()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if let watchId { stream?.unwatch(watchId) }
        watchId = nil
        stopStallTimer()
        updateClock()
    }

    private func startWatching() {
        guard watchId == nil else { return }
        if stream == nil, let connection { stream = PluginScreenStream.shared(for: connection) }
        guard let stream else {
            problem = String(localized: "Connect to a paired server to open this page.")
            return
        }
        problem = nil
        watchId = stream.watch(entry: entry, scope: scope, page: page) { [weak self] message in self?.receive(message) }
        startStallTimer()
    }

    /// Whether the page has nothing to show yet: no value, or the server's own loading state.
    private var awaitsPage: Bool { content == nil || content?.state?.kind == "loading" }

    /// Arms the stall deadline for a watch that just started (or started again).
    private func startStallTimer() {
        stopStallTimer()
        let deadline = loadingDeadline
        stallTimer = Task { [weak self] in
            try? await Task.sleep(for: deadline)
            guard !Task.isCancelled, let self, self.awaitsPage, self.problem == nil else { return }
            ClientLog.info("PluginScreen", "Page still loading past its deadline", metadata: ["entry": self.entry, "page": self.page])
            self.stalled = true
        }
    }

    private func stopStallTimer() {
        stallTimer?.cancel()
        stallTimer = nil
        stalled = false
    }

    /// Retry on a stalled page: a new socket, on which the stream sends this watch again and the
    /// server answers with the page's current value.
    private func retryStalled() {
        guard let stream, watchId != nil else {
            stopStallTimer()
            return startWatching()
        }
        stream.reconnect()
        startStallTimer()
    }

    func receive(_ message: PluginScreenServerMessage) {
        switch message {
        case .value, .ops:
            do {
                content = try replica.apply(message)
                problem = nil
                if !awaitsPage { stopStallTimer() }
            } catch {
                // An unfaithful copy: start over with a fresh value.
                replica = PluginScreenReplica()
                if let watchId { stream?.unwatch(watchId) }
                watchId = nil
                startWatching()
            }
        case .failed(_, let message):
            stopStallTimer()
            problem = message
        case .ended(_, let reason):
            stopStallTimer()
            watchId = nil
            // A page its own action closed is on its way out: finishing it again would close what
            // is under it (the sheet, the pane, the stack's root).
            guard !closedByAction else { return }
            if reason == "gone", !showsHost, !isPinnedPage {
                close()
            } else {
                // The host page stays: another server may have it. A route's pinned page stays
                // too: the route, not the page, decides what its server gets.
                problem = switch reason {
                case "off": String(localized: "This page is turned off on this server. Turn it on in Server Settings.")
                case "gone": String(localized: "This server does not have this page.")
                default: String(localized: "Update Oppi to open this page.")
                }
            }
        case .result, .authRenewResult, .unknown:
            break
        }
    }

    /// Sends `action` for `row` and applies its result: a failure under `section`, or the
    /// navigation it asks for.
    private func act(_ action: String, row: String?, section: String?, values: [PluginScreenValue]? = nil) {
        Task { [weak self] in await self?.perform(action, row: row, section: section, values: values) }
    }

    private func perform(_ action: String, row: String?, section: String?, values: [PluginScreenValue]? = nil) async {
        let key = row ?? action
        guard let stream, let watchId, !pending.contains(key) else { return }
        pending.insert(key)
        if let section { failures[section] = nil }
        let result = await stream.act(watch: watchId, action: action, row: row, values: values)
        pending.remove(key)
        apply(result, section: section)
    }

    /// An action's answer: its failure under `section`, or the navigation it asks for.
    func apply(_ result: PluginScreenStream.Result, section: String?) {
        if !result.ok {
            failures[section ?? Self.failureSection] = result.message ?? String(localized: "That didn't work.")
        }
        if let nav = result.nav { navigate(nav) }
    }

    private func navigate(_ nav: PluginScreenNav) {
        switch nav.kind {
        case "pop":
            closedByAction = true
            close()
        case "push": nav.page.map(open(page:))
        case "present": nav.page.map(present(page:))
        default: break
        }
    }

    /// Leaves the page: its host closes it, else its stack or presentation does.
    private func close() {
        if let onClose { onClose() } else { Router.finish(self) }
    }

    /// A page pushed from one of the server menu's destinations is still that
    /// destination: it keeps the menu's pill, so its server stays named.
    private func open(page: String) {
        let screen = PluginScreenViewController(
            entry: entry, scope: scope, page: page, title: "", root: root, serverMenu: serverMenu, connection: pinned
        )
        Router.push(screen, from: self)
    }

    private func present(page: String) {
        let screen = PluginScreenViewController(entry: entry, scope: scope, page: page, title: "", root: root, connection: pinned)
        Router.present(screen, presentation: .sheet.inNavigation(), from: self)
    }

    private func openFile(_ path: String) {
        guard let connection else { return }
        let root = root
        Task { [weak self] in
            guard let screen = await HostFileScreen.make(path: path, connection: connection, root: root), let self else { return }
            Router.push(screen, from: self)
        }
    }

    private func openURL(_ text: String) {
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme) else { return }
        root.opener.follow(.webLink(url))
    }

    /// An `oppi://` link, through the app's link router, as a link in a chat on this server opens.
    private func openLink(_ text: String) {
        guard let url = URL(string: text), url.scheme?.lowercased() == "oppi" else { return }
        root.opener.follow(AppOpenRequest(url: url, origin: .link, sourceServerID: connection?.currentServerId))
    }

    // MARK: - Bars

    override func viewDidLoad() {
        super.viewDidLoad()
        // A row is measured again when the page reconfigures it, or when it says it grew (a
        // `markdown` row as its charts and tables draw, a multiline field as its text wraps), never
        // for a constraint that changes as it is laid out. On iOS 27.3, with every constraint change
        // measured, a jobs page's live rows kept invalidating the layout of the pass that measured
        // them until UIKit stopped the app as a recursive layout loop.
        collectionView.selfSizingInvalidation = .enabled
        submitItem.style = .prominent
        submitItem.primaryAction = UIAction { [weak self] _ in self?.submit() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setToolbarHidden(true, animated: animated)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        search?.hostDidAppear(self)
        updateClock()
    }

    /// The bar's search, installed the first time the page asks for one.
    private func installSearch(_ prompt: String) {
        guard search == nil else { return }
        let search = ScreenSearchController(prompt: prompt)
        search.install(on: self, alwaysVisible: false)
        search.onTextChange = { [weak self] text in
            guard let self, text != query else { return }
            query = text
        }
        self.search = search
        // Shown first, as on a screen that had it from the start; it hides as the list scrolls
        // once the bar has laid out.
        if view.window != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                search.hostDidAppear(self)
            }
        }
    }

    override func updateProperties() {
        let content = content
        if let prompt = content?.search?.prompt { installSearch(prompt) }
        title = content.map { $0.title.isEmpty ? fallbackTitle : $0.title } ?? fallbackTitle
        super.updateProperties()
        if let submit = content?.submit {
            submitItem.title = submit.title
            submitItem.accessibilityIdentifier = "screen.\(entry).\(page).submit"
            submitItem.isEnabled = !pending.contains(submit.action) && requirementsMet
            isModalInPresentation = pending.contains(submit.action)
            let cancel = barButtons["\u{1}cancel"] ?? UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                Router.finish(self)
            })
            barButtons["\u{1}cancel"] = cancel
            ListScreen.setBarItems(trailing: [submitItem], leading: [cancel], on: pinnedRouteNavigationItem)
            return
        }
        let items = (content?.bar ?? []).reversed().map(barButton)
        let leading = showsClose || (presentingViewController != nil && navigationController?.viewControllers.first === self)
            ? [closeButton()] : []
        let more = pinMenu == nil ? [] : [moreButton()]
        ListScreen.setBarItems(trailing: more + serverPill() + items, leading: leading, on: pinnedRouteNavigationItem)
    }

    /// The server menu's pill (on the Duo's rail, its symbol) for a page that is one of that
    /// menu's destinations: the shared switcher, with its servers and destinations.
    private func serverPill() -> [UIBarButtonItem] {
        guard let serverMenu, let server = hostServer else {
            switcher = nil
            return []
        }
        let joinsRail = SessionListBarItems.joinsRail(traitCollection)
        let model = HostSwitcherModel(
            coordinator: coordinator, serverStore: coordinator.serverStore, navigation: root.navigation,
            current: server, destination: serverMenu
        )
        if let switcher, switcher.joinsRail == joinsRail {
            switcher.update(model)
        } else {
            switcher = SessionListServerSwitcher(model: model, joinsRail: joinsRail)
        }
        guard let item = switcher?.item else { return [] }
        return [joinsRail ? SessionListBarItems.railItem(item, priority: .keep) : item]
    }

    /// One bar button per id, kept across passes so an open menu or a highlight survives.
    private func barButton(_ item: PluginScreenPage.BarItem) -> UIBarButtonItem {
        let button = barButtons[item.id] ?? UIBarButtonItem()
        barButtons[item.id] = button
        button.title = item.title
        button.image = item.symbol.flatMap { UIImage(systemName: $0) }
        button.accessibilityLabel = item.title
        button.accessibilityIdentifier = "screen.\(entry).\(page).bar.\(item.id)"
        button.isEnabled = item.disabled != true && !pending.contains(item.id) && content?.state == nil
        button.primaryAction = UIAction(title: item.title, image: button.image) { [weak self] _ in
            if let page = item.present { self?.present(page: page) }
            if let page = item.push { self?.open(page: page) }
            if let action = item.action { self?.act(action, row: item.id, section: nil) }
        }
        return button
    }

    /// The page's … menu: what its holder adds (`pinMenu`), read each time it opens.
    private func moreButton() -> UIBarButtonItem {
        if let button = barButtons["\u{1}more"] { return button }
        let menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            MainActor.assumeIsolated { completion(self?.pinMenu?() ?? []) }
        }])
        let button = UIBarButtonItem(title: String(localized: "More"), image: UIImage(systemName: "ellipsis"), menu: menu)
        button.accessibilityIdentifier = "screen.\(entry).\(page).more"
        barButtons["\u{1}more"] = button
        return button
    }

    private func closeButton() -> UIBarButtonItem {
        let button = barButtons["\u{1}close"] ?? UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.close()
        })
        button.accessibilityIdentifier = "screen.\(entry).\(page).close"
        barButtons["\u{1}close"] = button
        return button
    }

    /// Whether every field the submit requires, among the shown sections, holds text.
    private var requirementsMet: Bool {
        guard let content, let required = content.submit?.requires else { return true }
        let shown = Set(content.sections.filter(shows).flatMap(\.rows).map(\.id))
        return required.filter(shown.contains).allSatisfy { id in
            if case .string(let text) = draft[id] { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return false
        }
    }

    /// A field's text, kept in the draft. The bar redraws only when Submit turns on or off, so
    /// typing never redraws the list.
    private func type(_ text: String, into id: String) {
        let before = requirementsMet
        draft[id] = .string(text)
        if requirementsMet != before { setNeedsUpdateProperties() }
    }

    private func submit() {
        guard let submit = content?.submit, requirementsMet else { return }
        view.endEditing(true)
        let values = draft.keys.sorted().compactMap { key in draft[key].map { PluginScreenValue(field: key, value: $0) } }
        act(submit.action, row: nil, section: nil, values: values)
    }

    // MARK: - List

    /// A form's rows keep their text: the page's sections come in place, never animated.
    override var animatesUpdates: Bool { false }

    override func sections() -> [ListSection<String, String>] {
        var sections: [ListSection<String, String>] = []
        if showsHost, serverMenu == nil, hostServer != nil {
            sections.append(ListSection(Self.hostSection, items: [Self.hostRow]))
        }
        guard let content else {
            let state: LoadState = problem.map { .failed(title: $0, message: nil, retry: nil) } ?? (stalled ? stalledState : .loading(nil))
            return sections + [ListSection(Self.stateSection, items: [], state: ListStateRow(state: state, identifier: stateRowIdentifier))]
        }
        if let state = content.state {
            let shown = stalled && state.kind == "loading" ? stalledState : loadState(state)
            return sections + [ListSection(Self.stateSection, items: [], state: ListStateRow(state: shown, identifier: stateRowIdentifier))]
        }
        seedDraft(content)
        if let problem {
            sections.append(ListSection(Self.stateSection, items: [], state: ListStateRow(
                state: .failed(title: problem, message: nil, retry: nil), identifier: stateRowIdentifier
            )))
        }
        let searching = content.search != nil && !query.trimmingCharacters(in: .whitespaces).isEmpty
        var matched = false
        var drawsUnknownKind = false
        for section in content.sections where shows(section) {
            let rows = searching ? section.rows.filter(matches) : section.rows
            if searching, rows.isEmpty { continue }
            matched = true
            // A search shows what it found, folded or not.
            let folded = !searching && isFolded(section)
            let shown = folded ? [] : rows.flatMap { [$0] + openDetail(of: $0) }
            if shown.contains(where: { !$0.drawsAsItself }) { drawsUnknownKind = true }
            var items = shown.map(\.id)
            if failures[section.id] != nil { items.append(Self.failureRow + section.id) }
            sections.append(ListSection(
                section.id, header: header(of: section), footer: footer(of: section), items: items,
                fold: fold(of: section, folded: folded)
            ))
        }
        if searching, !matched {
            sections.append(ListSection(Self.noResultsSection, items: [], state: ListStateRow(
                state: .empty(title: String(localized: "No results for “\(query)”"), systemImage: "magnifyingglass", message: nil),
                identifier: stateRowIdentifier
            )))
        }
        if failures[Self.failureSection] != nil {
            sections.append(ListSection(Self.failureSection, items: [Self.failureRow]))
        }
        // Once per page, however many rows stood in for kinds this app does not know.
        if drawsUnknownKind {
            sections.append(ListSection(Self.updateSection, items: [Self.updateRow]))
        }
        return sections
    }

    /// The host row sits under an empty header, as on the native catalogs.
    override func showsHeader(for section: String) -> Bool {
        section == Self.hostSection || content?.sections.first { $0.id == section }?.header != nil
    }

    /// A section that is one document (a `markdown` row) with no header: the page's own body,
    /// not a card.
    private func isDocument(_ section: PluginScreenPage.Section) -> Bool {
        section.rows.count == 1 && section.header == nil && section.rows.first.map(drawnKind) == "markdown"
    }

    /// The kind the row draws as: its own, or none for a row that stands in as its `fallback` (a
    /// newer kind, or a known one missing a field it needs).
    private func drawnKind(_ row: PluginScreenRow) -> String {
        row.drawsAsItself ? row.kind : ""
    }

    /// A document's section keeps the list's width but not its card spacing, so the document
    /// sits under the bar as a native page's does.
    override func layoutSection(for section: String, environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection? {
        let page = content?.sections.first(where: { $0.id == section })
        guard let page, isDocument(page) else { return tableSection(section, page: page, environment: environment) }
        var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        config.backgroundColor = .clear
        // A document has no header, unless its line holds the holding surface's controls.
        config.headerMode = holdsTopTrailingControls(section) ? .supplementary : .none
        config.footerMode = footer(of: page) == nil ? .none : .supplementary
        let layout = NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
        layout.contentInsets.top = 4
        if footer(of: page) == nil { layout.contentInsets.bottom = 4 }
        return layout
    }

    // MARK: - Table

    /// Whether a section's rows stand on a card (`PluginScreenStyle`): the host row, the page's
    /// state and failures, and any section with rows of its own, except one of only notes, tiles
    /// and documents, which stand on the page.
    private func onCard(_ id: String, page: PluginScreenPage.Section?) -> Bool {
        guard let page else { return id != Self.updateSection }
        return page.rows.contains { row in
            let kind = drawnKind(row)
            return kind != "tiles" && kind != "markdown" && !isNote(row, in: page.id)
        }
    }

    /// A section as a table: Settings' inset-grouped list, its header and footer the system's
    /// around a card of its rows. Hairlines between items across the card, and an item's open
    /// detail ruled from its title.
    private func tableSection(
        _ id: String, page: PluginScreenPage.Section?, environment: NSCollectionLayoutEnvironment
    ) -> NSCollectionLayoutSection {
        var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        config.backgroundColor = .clear
        // Only a header with words: the host row's empty one would be a gap above its card. The
        // section whose line holds the holding surface's controls has one either way.
        config.headerMode = page.flatMap(header(of:)) != nil || holdsTopTrailingControls(id) ? .supplementary : .none
        config.footerMode = page.flatMap(footer(of:)) == nil ? .none : .supplementary
        config.itemSeparatorHandler = { [weak self] indexPath, configuration in
            var configuration = configuration
            guard let self else { return configuration }
            // The card's edge closes the section: no line above the first row, none under the last.
            configuration.topSeparatorVisibility = .hidden
            let last = indexPath.item == collectionView.numberOfItems(inSection: indexPath.section) - 1
            configuration.bottomSeparatorVisibility = last ? .hidden : .visible
            let item = dataSource?.itemIdentifier(for: indexPath)?.pageItem
            configuration.bottomSeparatorInsets = item.map(rulesFromTitle) == true
                ? UIListSeparatorConfiguration.automaticInsets : .zero
            return configuration
        }
        config.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
            guard let self, let item = dataSource?.itemIdentifier(for: indexPath)?.pageItem else { return nil }
            return trailingSwipeActions(for: item)
        }
        return NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
    }

    /// Whether the line under `item` starts at its item's title (the row's own separator guide)
    /// rather than across the card: a detail row, and an item whose detail is open under it.
    private func rulesFromTitle(_ item: String) -> Bool {
        if parent(of: item) != nil { return true }
        guard let row = locate(item)?.row else { return false }
        return !openDetail(of: row).isEmpty
    }

    /// A footnote alone in its section is a note under the list, drawn bare like a footer.
    private func isNote(_ row: PluginScreenRow, in section: String) -> Bool {
        drawnKind(row) == "text" && row.style == "footnote"
            && content?.sections.first { $0.id == section }?.rows.count == 1
    }

    /// Whether an item row matches the query by its title, subtitle or status; other rows stay.
    private func matches(_ row: PluginScreenRow) -> Bool {
        guard row.kind == "item" else { return true }
        let fields = [row.title, row.subtitle, row.status?.text].compactMap { $0 }
        return FuzzyMatch.matchesAny(query: query.trimmingCharacters(in: .whitespaces), fields: fields)
    }

    private func shows(_ section: PluginScreenPage.Section) -> Bool {
        guard let when = section.when else { return true }
        return draft[when.field] == .string(when.is)
    }

    /// Whether `section` is folded now: the person's choice, else the server's. A section with no
    /// header has nothing to unfold it by, so it never folds.
    private func isFolded(_ section: PluginScreenPage.Section) -> Bool {
        section.header != nil && (folds[section.id] ?? section.collapsed ?? false)
    }

    /// The fold of a section the server sent `collapsed`, either way; nil for any other.
    private func fold(of section: PluginScreenPage.Section, folded: Bool) -> ListFold? {
        guard section.collapsed != nil, section.header != nil else { return nil }
        let id = section.id
        return ListFold(isFolded: folded, identifier: "screen.\(entry).\(page).\(id)") { [weak self] in
            self?.folds[id] = !folded
        }
    }

    /// The detail rows `row` shows under it: none until the person opens them.
    private func openDetail(of row: PluginScreenRow) -> [PluginScreenRow] {
        row.drawsAsItself && expanded.contains(row.id) ? row.detailRows : []
    }

    private func toggleDetail(_ id: String) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }

    /// The section's header, with this app's name for the server when it asks for it.
    private func header(of section: PluginScreenPage.Section) -> String? {
        guard section.namesHost == true, let name = hostServer?.name else { return section.header }
        return [section.header, name].compactMap { $0 }.joined(separator: " \u{00B7} ")
    }

    /// The chosen options' footers, then the section's own.
    private func footer(of section: PluginScreenPage.Section) -> String? {
        let chosen = section.rows.compactMap { row -> String? in
            guard row.kind == "choice" else { return nil }
            let value = choice(of: row)
            return row.options?.first { $0.value == value }?.footer
        }
        let lines = chosen + [section.footer].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }

    /// A form starts from the values its rows carry; the person's edits win from then on.
    private func seedDraft(_ page: PluginScreenPage) {
        guard page.submit != nil else { return }
        for row in page.sections.flatMap(\.rows) where draft[row.id] == nil {
            switch row.kind {
            case "toggle", "choice", "field": draft[row.id] = row.value ?? (row.kind == "field" ? .string("") : nil)
            default: break
            }
        }
    }

    private var stalledState: LoadState {
        .failed(
            title: String(localized: "This Page Isn't Loading"),
            message: String(localized: "The server hasn't answered. Check the connection, then try again."),
            retry: RetryAction { [weak self] in self?.retryStalled() }
        )
    }

    private func loadState(_ state: PluginScreenPage.State) -> LoadState {
        switch state.kind {
        case "empty":
            return .empty(title: state.title ?? "", systemImage: "tray", message: state.message)
        case "failed":
            return .failed(
                title: state.title ?? String(localized: "Couldn't Load"),
                message: state.message,
                retry: RetryAction { [weak self] in self?.act("refresh", row: nil, section: nil) }
            )
        default:
            return .loading(state.message)
        }
    }

    /// The row with `id` on the page now, an item's detail rows included, and its section's id.
    func locate(_ id: String) -> (row: PluginScreenRow, section: String)? {
        for section in content?.sections ?? [] {
            for row in section.rows {
                if row.id == id { return (row, section.id) }
                if let inner = row.detailRows.first(where: { $0.id == id }) { return (inner, section.id) }
            }
        }
        return nil
    }

    /// The item whose detail holds the row `id`, if it is a detail row.
    private func parent(of id: String) -> PluginScreenRow? {
        for section in content?.sections ?? [] {
            if let parent = section.rows.first(where: { $0.detailRows.contains { $0.id == id } }) { return parent }
        }
        return nil
    }

    /// A row redraws when what it draws changes. A field never redraws from the draft, so typing
    /// keeps its keyboard and selection.
    override func inputs(of item: String) -> AnyHashable {
        if item == Self.hostRow {
            // A reconfigured host row would close the server menu it has open.
            let server = hostServer
            return AnyHashable([
                AnyHashable(server?.id), AnyHashable(server?.name), AnyHashable(server?.resolvedBadgeIcon),
                AnyHashable(server.map { HostSwitcherBadgeState.make(for: $0, coordinator: coordinator).title }),
                AnyHashable(coordinator.serverStore.servers.count),
            ])
        }
        if item.hasPrefix(Self.failureRow) {
            let section = String(item.dropFirst(Self.failureRow.count))
            return AnyHashable(failures[section.isEmpty ? Self.failureSection : section])
        }
        guard let (row, _) = locate(item) else { return AnyHashable(0) }
        if row.kind == "markdown" {
            // A document draws in the theme's own colours, and reads through the page's server.
            return AnyHashable([AnyHashable(row), AnyHashable(ThemeRuntimeState.currentThemeID()), AnyHashable(connection?.currentServerId)])
        }
        if row.kind == "tiles" {
            return AnyHashable([AnyHashable(row), AnyHashable(connection?.currentServerId)])
        }
        let draftValue: JSONValue? = row.kind == "field" ? nil : draft[item]
        // An item keeps its section's action column while any item there has an action.
        let reserves = row.kind == "item" && locate(item).map { reservesAction(in: $0.section) } == true
        return AnyHashable([
            AnyHashable(row), AnyHashable(draftValue), AnyHashable(pending.contains(item)), AnyHashable(expanded.contains(item)),
            AnyHashable(reserves),
        ])
    }

    // MARK: - Clock

    /// The clock follows the rows the list shows now.
    override func snapshotDidApply() {
        updateClock()
    }

    /// Runs the page's one clock while the page is on screen and shows a running item's count, and
    /// stops it otherwise. A count changes once a second, so a tolerant timer, not a display link.
    private func updateClock() {
        let counts = isShowing && view.window != nil && shownItems.contains { locate($0)?.row.since != nil }
        guard counts != (clock != nil) else { return }
        guard counts else {
            clock?.invalidate()
            clock = nil
            return
        }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickElapsed(at: Date()) }
        }
        timer.tolerance = 0.1
        // `.common`, so the counts keep moving while the list scrolls.
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    /// Whether the page's clock runs now.
    var isCounting: Bool { clock != nil }

    /// Advances every count the list shows to `now`, and what their rows say to VoiceOver: text
    /// only, no row is configured again.
    func tickElapsed(at now: Date) {
        for cell in collectionView.visibleCells {
            let labels = Self.elapsedLabels(in: cell)
            guard !labels.isEmpty else { continue }
            for label in labels { label.refresh(at: now) }
            if let cell = cell as? SidebarListCell,
               let path = collectionView.indexPath(for: cell),
               let id = dataSource?.itemIdentifier(for: path)?.pageItem,
               let row = locate(id)?.row {
                cell.element.accessibilityValue = itemValue(row, at: now)
            }
        }
    }

    private static func elapsedLabels(in view: UIView) -> [PluginScreenElapsedLabel] {
        view.subviews.flatMap { subview in
            (subview as? PluginScreenElapsedLabel).map { [$0] } ?? elapsedLabels(in: subview)
        }
    }

    // MARK: - Rows

    private lazy var hostCell = UICollectionView.CellRegistration<ServerCatalogServerRowCell, String> { [weak self] cell, _, _ in
        guard let self, let server = hostServer else { return }
        cell.configure(
            server: server,
            state: HostSwitcherBadgeState.make(for: server, coordinator: coordinator),
            palette: palette,
            menu: coordinator.serverStore.servers.count > 1
                ? ServerCatalogServerMenu.make(
                    coordinator: coordinator, navigation: root.navigation,
                    shownServerId: { [weak self] in self?.hostServer?.id }
                )
                : nil
        )
    }

    private lazy var fieldCell = UICollectionView.CellRegistration<SSHTerminalTextFieldCell, String> { [weak self] cell, _, id in
        self?.configureField(cell, id: id)
    }

    private lazy var editorCell = UICollectionView.CellRegistration<SettingsTextViewRowCell, String> { [weak self] cell, _, id in
        self?.configureEditor(cell, id: id)
    }

    private lazy var menuCell = UICollectionView.CellRegistration<SettingsMenuRowCell, String> { [weak self] cell, _, id in
        self?.configureMenu(cell, id: id)
    }

    private lazy var segmentedCell = UICollectionView.CellRegistration<AgentNativeEditSegmentedCell, String> { [weak self] cell, _, id in
        self?.configureSegmented(cell, id: id)
    }

    private lazy var markdownCell = UICollectionView.CellRegistration<PluginScreenMarkdownCell, String> { [weak self] cell, _, id in
        self?.configureMarkdown(cell, id: id)
    }

    private lazy var tilesCell = UICollectionView.CellRegistration<PluginScreenTilesCell, String> { [weak self] cell, _, id in
        guard let self, let (row, section) = locate(id) else { return }
        cell.configure(row, identifier: identifier(row.id, in: section), connection: connection, palette: palette)
    }

    override func prepareRegistrations() {
        _ = (hostCell, fieldCell, editorCell, menuCell, segmentedCell, markdownCell, tilesCell)
    }

    override func dequeue(_ item: String, at indexPath: IndexPath) -> UICollectionViewCell {
        let cell = dequeueRow(item, at: indexPath)
        guard let cell = cell as? UICollectionViewListCell else { return cell }
        // Rows stand on their section's card; tiles and documents keep their own.
        if !(cell is PluginScreenTilesCell), !(cell is PluginScreenMarkdownCell) {
            let section = dataSource?.sectionIdentifier(for: indexPath.section)
            let onCard = section.map { id in onCard(id, page: content?.sections.first { $0.id == id }) } ?? true
            PluginScreenStyle.paintRow(cell, onCard: onCard)
        }
        cell.indentationLevel = 0
        // An item's detail rows start where its title does, and so do the lines between them and
        // under the last: they read as the item's, and the next item as its peer.
        // A detail row drawn as a view moves itself in and leads its separator from there; one the
        // list draws (a switch, a fallback) indents with the list, its separator following its text.
        if let parent = parent(of: item) {
            let inset = titleInset(of: parent)
            if var content = cell.contentConfiguration as? ControlViewContent {
                content.insets.leading += inset
                content.separatorLeading = 0
                cell.contentConfiguration = content
            } else if inset > 0 {
                cell.indentationWidth = inset
                cell.indentationLevel = 1
            }
        }
        return cell
    }

    /// The registrations a row can be drawn by.
    enum RowCell: Hashable {
        case host, tiles, editor, field, segmented, menu, markdown, card, plain
    }

    /// Which registration draws `item` now, from its kind and fields and its section: a text row
    /// is a card as a note and a plain row otherwise, so the same row can change between them.
    func rowCell(_ item: String) -> RowCell {
        if item == Self.hostRow { return .host }
        guard let (row, section) = locate(item) else { return .card }
        switch drawnKind(row) {
        case "tiles": return .tiles
        case "field" where row.input == "multiline": return .editor
        case "field": return .field
        // Up to three options fit a segmented control; more open a menu.
        case "choice" where (row.options?.count ?? 0) <= 3: return .segmented
        case "choice": return .menu
        case "markdown": return .markdown
        case "item", "button": return .card
        case "text" where isNote(row, in: section): return .card
        default: return .plain
        }
    }

    override func cellKind(of item: String) -> AnyHashable { AnyHashable(rowCell(item)) }

    private func dequeueRow(_ item: String, at indexPath: IndexPath) -> UICollectionViewCell {
        switch rowCell(item) {
        case .host: collectionView.dequeueConfiguredReusableCell(using: hostCell, for: indexPath, item: item)
        case .tiles: collectionView.dequeueConfiguredReusableCell(using: tilesCell, for: indexPath, item: item)
        case .editor: collectionView.dequeueConfiguredReusableCell(using: editorCell, for: indexPath, item: item)
        case .field: collectionView.dequeueConfiguredReusableCell(using: fieldCell, for: indexPath, item: item)
        case .segmented: collectionView.dequeueConfiguredReusableCell(using: segmentedCell, for: indexPath, item: item)
        case .menu: collectionView.dequeueConfiguredReusableCell(using: menuCell, for: indexPath, item: item)
        case .markdown: collectionView.dequeueConfiguredReusableCell(using: markdownCell, for: indexPath, item: item)
        case .card: cardCell(for: item, at: indexPath)
        case .plain: super.dequeue(item, at: indexPath)
        }
    }

    /// `screen.<entry>.<page>.<section>.<row>`, from the page's own ids.
    private func identifier(_ row: String, in section: String) -> String { "screen.\(entry).\(page).\(section).\(row)" }

    /// `value`, `text`, `toggle`, and a kind this app does not know.
    override func configure(_ cell: UICollectionViewListCell, item: String) {
        let palette = palette
        // A read-only row is one element that says all it shows (`app.cells[id]`); a toggle row's
        // element is its switch. Reuse clears both.
        cell.isAccessibilityElement = false
        cell.accessibilityLabel = nil
        cell.accessibilityValue = nil
        if item.hasPrefix(Self.failureRow) {
            let section = String(item.dropFirst(Self.failureRow.count))
            let message = failures[section.isEmpty ? Self.failureSection : section]
            cell.accessibilityIdentifier = "screen.\(entry).\(page).failure"
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = message
            cell.contentConfiguration = ControlViewContent { ControlRowViews.label(message, style: .body, color: palette.ui.red) }
            return
        }
        if item == Self.updateRow {
            let text = String(localized: "Update Oppi for the full page.")
            cell.accessibilityIdentifier = "screen.\(entry).\(page).update"
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = text
            cell.contentConfiguration = ControlViewContent { ControlRowViews.label(text, style: .footnote, color: palette.ui.comment) }
            return
        }
        guard let (row, section) = locate(item) else { return }
        let id = identifier(row.id, in: section)
        switch drawnKind(row) {
        case "value":
            // Drawn as a view, so in an item's detail it starts where the item's title does.
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
                PluginScreenStyle.valueRow(row, style: SettingsStyle.current)
            }
            cell.accessibilityIdentifier = id
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = row.label
            cell.accessibilityValue = row.stringValue
        case "text":
            let text = row.text ?? ""
            let style: UIFont.TextStyle = row.style == "footnote" ? .footnote : .body
            let mono = row.mono == true
            // Monospaced text (a job's output) is written in the theme's tool-output colour.
            let color = tone(row.tone, palette: palette) ?? (mono ? palette.ui.toolOutput : palette.ui.fg)
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
                if row.selectable == true {
                    let selectable = ControlRowViews.selectableText(text, style: style, color: color)
                    if mono { selectable.font = .scaledMonospaced(style) }
                    return selectable
                }
                let label = ControlRowViews.label(text, style: style, color: color)
                if mono { label.font = .scaledMonospaced(style) }
                return label
            }
            cell.accessibilityIdentifier = id
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = text
        case "toggle":
            let isOn = draft[row.id].map { $0 == .bool(true) } ?? row.boolValue
            toggleRow(
                cell, title: row.label ?? "", isOn: isOn, identifier: id,
                isEnabled: row.disabled != true && !pending.contains(row.id)
            ) { [weak self] value in self?.change(row.id, to: .bool(value)) }
        default:
            // A newer server's kind, or a known one missing a field it needs: its text floor,
            // plain and inert (any action it carries cannot be sent from here); a notice when the
            // server wrote none.
            if let fallback = row.fallback, !fallback.isEmpty {
                cell.contentConfiguration = ControlViewContent(insets: .init(top: 11, leading: 0, bottom: 11, trailing: 0)) {
                    ControlRowViews.label(fallback, style: .body, color: palette.ui.fg)
                }
                cell.accessibilityLabel = fallback
            } else {
                var content = UIListContentConfiguration.cell()
                content.text = String(localized: "Update Oppi to see this row.")
                content.textProperties.color = palette.ui.comment
                cell.contentConfiguration = content
                cell.accessibilityLabel = content.text
            }
            cell.accessibilityIdentifier = id
            cell.isAccessibilityElement = true
        }
    }

    /// `item` and `button`: one button each, the row's first accessibility element (an item's own
    /// action and chevron follow it). A note and a failed action's words: one read-only element.
    override func configureCard(_ cell: SidebarListCell, item: String) {
        let palette = palette
        guard let (row, section) = locate(item) else {
            // A failed action's row, which `dequeue` draws as a card too, and the page's update
            // footnote, which has none: their words are `configure`'s.
            ListScreen.staticRow(cell)
            configure(cell, item: item)
            if item == Self.updateRow { ListScreen.background(cell, grouped: false, palette: palette) }
            return
        }
        let id = identifier(row.id, in: section)
        if row.kind == "text" {
            // A note: the text row's own content, with no card behind it.
            ListScreen.staticRow(cell, identifier: id)
            configure(cell, item: item)
            ListScreen.background(cell, grouped: false, palette: palette)
            return
        }
        let enabled = row.disabled != true && !pending.contains(row.id)
        if row.kind == "item" {
            // Its action in flight turns off its button, never the row: it still opens.
            return configureItem(cell, row: row, section: section, identifier: id, enabled: enabled, palette: palette)
        }
        let title = row.title ?? ""
        ListScreen.buttonRow(cell, identifier: id, label: title, enabled: enabled) { [weak self] in
            self?.tapButton(row, section: section)
        }
        var content = UIListContentConfiguration.cell()
        content.text = title
        content.textProperties.color = !enabled ? palette.comment : row.role == "destructive" ? palette.red : palette.blue
        cell.contentConfiguration = content
    }

    /// An item: one button that opens what it names (or its detail, when it names nothing else),
    /// and at its trailing edge its own action's button and its detail's chevron, each its own
    /// control, which take their own taps and follow the row's element for VoiceOver.
    private func configureItem(
        _ cell: SidebarListCell, row: PluginScreenRow, section: String, identifier id: String, enabled: Bool,
        palette: ThemePalette
    ) {
        let hasDetail = !row.detailRows.isEmpty
        ListScreen.buttonRow(cell, identifier: id, label: row.title, value: itemValue(row, at: Date())) { [weak self] in
            if let page = row.push {
                self?.open(page: page)
            } else if let url = row.url {
                self?.openURL(url)
            } else if let file = row.file {
                self?.openFile(file)
            } else if let link = row.link {
                self?.openLink(link)
            } else if hasDetail {
                self?.toggleDetail(row.id)
            }
        }
        // The trailing columns every row lines up on (`PluginScreenStyle.actionWidth`,
        // `chevronWidth`): the action's button and the detail's chevron, on the title's line in the
        // row's content. In a section where any item has an action, every item keeps both, empty
        // where it has neither.
        var accessories: [UICellAccessory] = []
        var controls: [UIControl] = []
        let style = SettingsStyle.current
        let reservesAction = reservesAction(in: section)
        let chevronSlot = UICellAccessory.LayoutDimension.custom(PluginScreenStyle.chevronWidth)
        let button = row.itemAction.map { action in
            actionButton(action, row: row, section: section, identifier: id, enabled: enabled, style: style)
        }
        if let button { controls.append(button) }
        let chevron = hasDetail ? detailButton(row, identifier: id, style: style) : nil
        if let chevron {
            controls.append(chevron)
        } else if row.push != nil {
            accessories.append(.disclosureIndicator(options: .init(reservedLayoutWidth: chevronSlot, tintColor: style.value)))
        }
        cell.accessories = accessories
        cell.trailingControls = controls
        cell.accessibilityElements = [cell.element] + controls
        // VoiceOver reaches the swipe actions as the row's own actions.
        cell.element.accessibilityCustomActions = rowActions(for: row.id).map { action in
            UIAccessibilityCustomAction(name: action.title) { _ in
                action.handler { _ in }
                return true
            }
        }
        // Its lines start at its title, which its open detail lines up under (`titleInset`).
        cell.contentConfiguration = ControlViewContent(
            insets: PluginScreenStyle.itemInsets, separatorLeading: titleInset(of: row)
        ) { [self] in
            let count = row.since.map { PluginScreenElapsedLabel(start: ElapsedCount.start(epochMilliseconds: $0), color: style.value) }
            // A chosen icon, drawn as the session list draws an Agent's: its Genmoji and images
            // load from this server.
            let icon = row.icon.map { choice -> UIView in
                let view = IconChoiceUIView(frameSize: PluginScreenStyle.symbolWidth, shape: .circle)
                view.apply(.choice(choice, purpose: .agent, sandbox: false), assetCache: connection?.iconAssetCache)
                return view
            }
            return Self.atLeastRowHeight(PluginScreenStyle.item(
                row, style: style, tone: tone(row.status?.tone, palette: palette), count: count,
                action: button, reservesAction: reservesAction, chevron: chevron, icon: icon
            ))
        }
    }

    /// An item's swipe actions, which its context menu offers too (`ListScreenController`): each
    /// asks first when its action has a confirmation, then sends `act` for the row, as the row's
    /// button does. One whose action runs (`disabled`) is left out, and so is every one while the
    /// row's own act is in flight. Only an action that asks nothing runs on a full swipe.
    override func rowActions(for item: String) -> [ListRowAction] {
        guard let (row, section) = locate(item), drawnKind(row) == "item", !pending.contains(row.id) else { return [] }
        let id = identifier(row.id, in: section)
        let style = SettingsStyle.current
        return (row.itemActions ?? []).filter { $0.disabled != true }.map { action in
            let destructive = action.role == "destructive"
            // Its own colour keeps a destructive swipe from animating the row away before it asks.
            return ListRowAction(
                title: action.title, systemImage: action.symbol, style: destructive ? .destructive : .normal,
                tint: destructive ? style.destructive : style.accent, performsWithFullSwipe: action.confirm == nil
            ) { [weak self] done in
                done(false)
                guard let self else { return }
                ask(
                    action.confirm, destructive: destructive, identifier: "\(id).actions.\(action.id).confirm",
                    anchor: indexPath(for: item).flatMap(collectionView.cellForItem(at:))
                ) { [weak self] in self?.act(action.id, row: row.id, section: section) }
            }
        }
    }

    /// Whether `section`'s items keep the action's column: some item in it has an action.
    private func reservesAction(in section: String) -> Bool {
        content?.sections.first { $0.id == section }?.rows.contains { $0.drawsAsItself && $0.itemAction != nil } == true
    }

    /// What an item's element says after its title: its subtitle, status, count and progress.
    private func itemValue(_ row: PluginScreenRow, at now: Date) -> String {
        [
            row.subtitle,
            row.status?.text,
            row.since.map { ElapsedCount.spokenText(since: ElapsedCount.start(epochMilliseconds: $0), at: now) },
            row.progress.map { (min(max($0, 0), 1)).formatted(.percent.precision(.fractionLength(0))) },
        ].compactMap { $0 }.joined(separator: ", ")
    }

    /// `content` in a view at least as tall as a list row's minimum (44 pt with the item's insets),
    /// centred in it: a one-line row is a full tap target, a taller one is as tall as its lines.
    private static func atLeastRowHeight(_ content: UIView) -> UIView {
        let container = UIView()
        content.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            content.topAnchor.constraint(greaterThanOrEqualTo: container.topAnchor),
            container.heightAnchor.constraint(
                greaterThanOrEqualToConstant: 44 - PluginScreenStyle.itemInsets.top - PluginScreenStyle.itemInsets.bottom
            ),
        ])
        return container
    }

    /// How far an item sets its title in from the row's content margin: the symbol's column and
    /// the space after it.
    private func titleInset(of row: PluginScreenRow) -> CGFloat {
        row.symbol == nil && row.icon == nil ? 0 : PluginScreenStyle.symbolWidth + PluginScreenStyle.symbolGap
    }

    /// An item's action: a small bordered button, red for a destructive one, off while it
    /// runs. It asks first when its action has a confirmation.
    private func actionButton(
        _ action: PluginScreenRow.ItemAction, row: PluginScreenRow, section: String, identifier id: String, enabled: Bool,
        style: SettingsStyle
    ) -> UIButton {
        let tint = action.role == "destructive" ? style.destructive : style.accent
        // The list cell does not pass its tint down to an accessory: the colours are the button's.
        let button = UIButton(configuration: PluginScreenStyle.actionConfiguration(title: action.title, tint: tint))
        button.tintColor = tint
        button.isEnabled = enabled && action.disabled != true
        button.accessibilityIdentifier = "\(id).action"
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.addAction(UIAction { [weak self, weak button] _ in
            self?.ask(
                action.confirm, destructive: action.role == "destructive", identifier: "\(id).action.confirm", anchor: button
            ) { self?.act(action.id, row: row.id, section: section) }
        }, for: .primaryActionTriggered)
        return button
    }

    /// The chevron that opens an item's detail in place: right while closed, down while open.
    private func detailButton(_ row: PluginScreenRow, identifier id: String, style: SettingsStyle) -> UIButton {
        let open = expanded.contains(row.id)
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: open ? "chevron.down" : "chevron.right")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .footnote)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
        configuration.baseForegroundColor = style.value
        // No vertical insets: on the title's line it sits on the text's baseline, as a glyph would;
        // the cell widens its tap target (`SidebarListCell.hitTest`).
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 0)
        let button = UIButton(configuration: configuration)
        button.contentHorizontalAlignment = .trailing
        button.accessibilityIdentifier = "\(id).detail"
        button.accessibilityLabel = String(localized: "Details")
        button.accessibilityValue = open ? String(localized: "Expanded") : String(localized: "Collapsed")
        button.addAction(UIAction { [weak self] _ in self?.toggleDetail(row.id) }, for: .primaryActionTriggered)
        return button
    }

    private func tapButton(_ row: PluginScreenRow, section: String) {
        if let url = row.url { return openURL(url) }
        guard let action = row.action else { return }
        ask(
            row.confirm, destructive: row.role == "destructive", identifier: "\(identifier(row.id, in: section)).confirm",
            anchor: indexPath(for: row.id).flatMap(collectionView.cellForItem(at:))
        ) { [weak self] in self?.act(action, row: row.id, section: section) }
    }

    /// Runs `perform`, after the confirmation `confirm` describes when there is one: a button
    /// row's and an item's action ask the same way.
    private func ask(
        _ confirm: PluginScreenRow.Confirm?, destructive: Bool, identifier: String, anchor: UIView?,
        perform: @escaping () -> Void
    ) {
        guard let confirm else { return perform() }
        Confirmation(
            title: confirm.title, message: confirm.message, actionTitle: confirm.button,
            isDestructive: destructive, actionIdentifier: identifier
        ).present(from: self, anchor: anchor, onConfirm: perform)
    }

    private func configureField(_ cell: SSHTerminalTextFieldCell, id: String) {
        guard let (row, section) = locate(id) else { return }
        cell.configure(
            text: draft[id].flatMap { if case .string(let text) = $0 { text } else { nil } } ?? "",
            placeholder: row.placeholder ?? row.label ?? "",
            identifier: identifier(row.id, in: section),
            label: row.label,
            isSecure: row.input == "secret",
            keyboard: row.input == "number" ? .numberPad : row.input == "url" ? .URL : .default,
            textColor: palette.ui.fg,
            enabled: pending.isEmpty
        ) { [weak self] text in self?.type(text, into: id) }
    }

    private func configureEditor(_ cell: SettingsTextViewRowCell, id: String) {
        guard let (row, section) = locate(id) else { return }
        let lineHeight = UIFont.preferredFont(forTextStyle: .body).lineHeight
        let placeholder = row.placeholder ?? row.label ?? ""
        cell.configure(
            text: draft[id].flatMap { if case .string(let text) = $0 { text } else { nil } } ?? "",
            placeholder: placeholder,
            identifier: identifier(row.id, in: section),
            accessibilityLabel: placeholder,
            minHeight: lineHeight * 3 + SettingsTextViewRowCell.verticalInsets,
            maxHeight: lineHeight * 8 + SettingsTextViewRowCell.verticalInsets,
            onChange: { [weak self] text in self?.type(text, into: id) },
            onCaretMove: { [weak self] textView in
                guard let self, let range = textView.selectedTextRange else { return }
                let caret = textView.convert(textView.caretRect(for: range.end), to: collectionView)
                collectionView.scrollRectToVisible(caret.insetBy(dx: 0, dy: -12), animated: false)
            }
        )
        cell.textView.textColor = palette.ui.fg
        cell.textView.autocapitalizationType = .none
        cell.textView.autocorrectionType = .no
    }

    private func configureMenu(_ cell: SettingsMenuRowCell, id: String) {
        guard let (row, section) = locate(id) else { return }
        let options = row.options ?? []
        let current = choice(of: row)
        cell.configure(
            title: row.label ?? "",
            identifier: identifier(row.id, in: section),
            isEnabled: row.disabled != true && !pending.contains(row.id),
            value: options.first { $0.value == current }?.title ?? current
        ) { [weak self] in
            options.map { option in
                SettingsMenuOption(title: option.title, selected: option.value == current) {
                    self?.change(row.id, to: .string(option.value))
                }
            }
        }
    }

    private func configureSegmented(_ cell: AgentNativeEditSegmentedCell, id: String) {
        guard let (row, section) = locate(id) else { return }
        let options = row.options ?? []
        let current = choice(of: row)
        cell.configure(
            titles: options.map(\.title),
            selectedIndex: options.firstIndex { $0.value == current } ?? 0,
            identifier: identifier(row.id, in: section)
        ) { [weak self] index in
            guard options.indices.contains(index) else { return }
            self?.change(row.id, to: .string(options[index].value))
        }
    }

    /// A `markdown` row: its document, reading host files in its folder through the page's server.
    /// Its audio cards play through the connection's one player, as a chat's do, so a track
    /// started here is the one the now-playing pill shows and outlives the page.
    private func configureMarkdown(_ cell: PluginScreenMarkdownCell, id: String) {
        guard let (row, section) = locate(id) else { return }
        let connection = connection
        let access = connection?.apiClient.map { api in
            FileViewerFileAccess(
                source: .hostFile, serverId: connection?.currentServerId, workspaceId: "", worktreeId: nil,
                sessionId: nil, workspaceRuntime: nil
            ).markdownResourceAccess(api: api, audioPlayer: connection?.audioPlayer)
        }
        cell.configure(
            row, identifier: identifier(row.id, in: section), access: access ?? .empty,
            themeID: ThemeRuntimeState.currentThemeID()
        )
    }

    private func choice(of row: PluginScreenRow) -> String {
        if case .string(let value) = draft[row.id] { return value }
        return row.stringValue ?? ""
    }

    /// A toggle or choice changed: a form keeps it in its draft, any other page acts on it.
    private func change(_ id: String, to value: JSONValue) {
        if isForm {
            draft[id] = value
            setNeedsUpdateProperties()
            return
        }
        guard let (row, section) = locate(id), let action = row.action else { return }
        act(action, row: id, section: section, values: [PluginScreenValue(field: id, value: value)])
    }

    private func tone(_ tone: String?, palette: ThemePalette) -> UIColor? {
        switch tone {
        case "secondary": palette.ui.comment
        case "accent": palette.ui.blue
        case "success": palette.ui.green
        case "warning": palette.ui.orange
        case "danger": palette.ui.red
        default: nil
        }
    }
}
