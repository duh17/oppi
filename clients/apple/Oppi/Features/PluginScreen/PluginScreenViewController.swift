import UIKit

/// One page of a server plugin's sidebar entry, drawn from the page the server watches for it
/// (`PluginScreenStream`, `protocol/screens.json`). The page is data in a closed vocabulary:
/// sections of eight row kinds, the page's own state, up to two bar buttons, and an optional
/// submit that makes it a form. A `markdown` row is a document drawn bare on the page
/// (`PluginScreenMarkdownCell`): charts and tables reading host files in its folder. Every row is the list kit's own (`ListScreenController`), so a
/// plugin page looks and reads like a native one, and nothing here knows which plugin it draws.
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
/// A row of a kind this app does not know, from a newer server, or of a known kind missing a field
/// it needs (`PluginScreenRow.drawsAsItself`), draws its `fallback` as plain text that does nothing
/// on tap, so an action it carries is never sent; the page then ends with
/// one footnote to update the app.
@MainActor
final class PluginScreenViewController: ListScreenController<String, String> {
    let entry: String
    /// `server`, or `workspace:<id>`.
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
        showsHost: Bool = false, serverMenu: HostSwitcherDestination? = nil, connection: ServerConnection? = nil
    ) {
        self.entry = entry
        self.scope = scope
        self.page = page
        self.showsHost = showsHost
        self.serverMenu = serverMenu
        self.pinned = connection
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
                Router.finish(self)
            } else {
                // The host page stays: another server may have it. A route's pinned page stays
                // too: the route, not the page, decides what its server gets.
                problem = switch reason {
                case "off": String(localized: "This page is turned off on this server. Turn it on in Server Settings › Features.")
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
            Router.finish(self)
        case "push": nav.page.map(open(page:))
        case "present": nav.page.map(present(page:))
        default: break
        }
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

    // MARK: - Bars

    override func viewDidLoad() {
        super.viewDidLoad()
        // A `markdown` row grows as its charts and tables draw.
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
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
        let leading = presentingViewController != nil && navigationController?.viewControllers.first === self
            ? [closeButton()] : []
        ListScreen.setBarItems(trailing: serverPill() + items, leading: leading, on: pinnedRouteNavigationItem)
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

    private func closeButton() -> UIBarButtonItem {
        let close = barButtons["\u{1}close"] ?? UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            Router.finish(self)
        })
        barButtons["\u{1}close"] = close
        return close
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
            if rows.contains(where: { !$0.drawsAsItself }) { drawsUnknownKind = true }
            var items = rows.map(\.id)
            if failures[section.id] != nil { items.append(Self.failureRow + section.id) }
            sections.append(ListSection(section.id, header: header(of: section), footer: footer(of: section), items: items))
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
        guard let page = content?.sections.first(where: { $0.id == section }), isDocument(page) else { return nil }
        var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        config.backgroundColor = .clear
        config.headerMode = .none
        config.footerMode = footer(of: page) == nil ? .none : .supplementary
        let layout = NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
        layout.contentInsets.top = 4
        if footer(of: page) == nil { layout.contentInsets.bottom = 4 }
        return layout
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

    /// The row with `id` on the page now, and its section's id.
    func locate(_ id: String) -> (row: PluginScreenRow, section: String)? {
        for section in content?.sections ?? [] {
            if let row = section.rows.first(where: { $0.id == id }) { return (row, section.id) }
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
        let draftValue: JSONValue? = row.kind == "field" ? nil : draft[item]
        return AnyHashable([AnyHashable(row), AnyHashable(draftValue), AnyHashable(pending.contains(item))])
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

    override func prepareRegistrations() {
        _ = (hostCell, fieldCell, editorCell, menuCell, segmentedCell, markdownCell)
    }

    override func dequeue(_ item: String, at indexPath: IndexPath) -> UICollectionViewCell {
        if item == Self.hostRow {
            return collectionView.dequeueConfiguredReusableCell(using: hostCell, for: indexPath, item: item)
        }
        guard let (row, section) = locate(item) else { return cardCell(for: item, at: indexPath) }
        switch drawnKind(row) {
        case "field" where row.input == "multiline":
            return collectionView.dequeueConfiguredReusableCell(using: editorCell, for: indexPath, item: item)
        case "field":
            return collectionView.dequeueConfiguredReusableCell(using: fieldCell, for: indexPath, item: item)
        // Up to three options fit a segmented control; more open a menu.
        case "choice" where (row.options?.count ?? 0) <= 3:
            return collectionView.dequeueConfiguredReusableCell(using: segmentedCell, for: indexPath, item: item)
        case "choice":
            return collectionView.dequeueConfiguredReusableCell(using: menuCell, for: indexPath, item: item)
        case "markdown":
            return collectionView.dequeueConfiguredReusableCell(using: markdownCell, for: indexPath, item: item)
        case "item", "button":
            return cardCell(for: item, at: indexPath)
        case "text" where isNote(row, in: section):
            return cardCell(for: item, at: indexPath)
        default:
            return super.dequeue(item, at: indexPath)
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
            var content = UIListContentConfiguration.valueCell()
            content.text = row.label
            content.secondaryText = row.stringValue
            if row.mono == true {
                // A key and its value: both monospaced, the key quieter.
                content.textProperties.font = .scaledMonospaced(.body)
                content.textProperties.color = palette.ui.comment
                content.secondaryTextProperties.font = .scaledMonospaced(.body)
                content.secondaryTextProperties.color = palette.ui.fg
            }
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = id
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = row.label
            cell.accessibilityValue = row.stringValue
        case "text":
            let text = row.text ?? ""
            let style: UIFont.TextStyle = row.style == "footnote" ? .footnote : .body
            let color = tone(row.tone, palette: palette) ?? palette.ui.fg
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 11, leading: 0, bottom: 11, trailing: 0)) {
                if row.selectable == true {
                    let selectable = ControlRowViews.selectableText(text, style: style, color: color)
                    if row.mono == true { selectable.font = .scaledMonospaced(style) }
                    return selectable
                }
                let label = ControlRowViews.label(text, style: style, color: color)
                if row.mono == true { label.font = .scaledMonospaced(style) }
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

    /// `item` and `button`: one button each, the row's one accessibility element. A note and a
    /// failed action's words: one read-only element.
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
            let status = row.status
            ListScreen.buttonRow(
                cell, identifier: id, label: row.title,
                value: [row.subtitle, status?.text].compactMap { $0 }.joined(separator: ", "),
                enabled: enabled
            ) { [weak self] in
                if let page = row.push {
                    self?.open(page: page)
                } else if let url = row.url {
                    self?.openURL(url)
                } else if let file = row.file {
                    self?.openFile(file)
                }
            }
            cell.accessories = row.push != nil ? [.disclosureIndicator()] : []
            if let symbol = row.symbol {
                cell.contentConfiguration = symbolContent(row, symbol: symbol, palette: palette)
                return
            }
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 4, leading: 0, bottom: 4, trailing: 0)) {
                var views: [UIView] = [ControlRowViews.label(row.title, style: .headline, color: palette.ui.fg)]
                if let subtitle = row.subtitle {
                    views.append(ControlRowViews.label(subtitle, style: .subheadline, color: palette.ui.comment))
                }
                if let status {
                    views.append(ControlRowViews.symbolLabel(
                        status.text, systemImage: status.symbol ?? "circle", style: .caption1,
                        color: self.tone(status.tone, palette: palette) ?? palette.ui.comment
                    ))
                }
                return ControlRowViews.stack(views, spacing: 4)
            }
            return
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

    /// An item led by its symbol: the list kit's subtitle cell, the subtitle's lines and then the
    /// status, led by its own symbol, as secondary text.
    private func symbolContent(_ row: PluginScreenRow, symbol: String, palette: ThemePalette) -> UIListContentConfiguration {
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        content.textProperties.color = palette.ui.fg
        content.image = UIImage(systemName: symbol)
        content.imageProperties.tintColor = palette.ui.blue
        let secondary = NSMutableAttributedString()
        if let subtitle = row.subtitle, !subtitle.isEmpty {
            secondary.append(NSAttributedString(string: subtitle, attributes: [.foregroundColor: palette.ui.comment]))
        }
        if let status = row.status {
            let color = tone(status.tone, palette: palette) ?? palette.ui.comment
            let font = UIListContentConfiguration.subtitleCell().secondaryTextProperties.font
            if secondary.length > 0 { secondary.append(NSAttributedString(string: "\n")) }
            if let image = UIImage(systemName: status.symbol ?? "circle", withConfiguration: UIImage.SymbolConfiguration(font: font))?
                .withTintColor(color, renderingMode: .alwaysOriginal) {
                secondary.append(NSAttributedString(attachment: NSTextAttachment(image: image)))
                secondary.append(NSAttributedString(string: " "))
            }
            secondary.append(NSAttributedString(string: status.text, attributes: [.foregroundColor: color]))
        }
        content.secondaryAttributedText = secondary
        content.secondaryTextProperties.numberOfLines = 0
        return content
    }

    private func tapButton(_ row: PluginScreenRow, section: String) {
        if let url = row.url { return openURL(url) }
        guard let action = row.action else { return }
        guard let confirm = row.confirm else { return act(action, row: row.id, section: section) }
        let anchor = indexPath(for: row.id).flatMap(collectionView.cellForItem(at:))
        Confirmation(
            title: confirm.title, message: confirm.message, actionTitle: confirm.button,
            isDestructive: row.role == "destructive",
            actionIdentifier: "\(identifier(row.id, in: section)).confirm"
        ).present(from: self, anchor: anchor) { [weak self] in
            self?.act(action, row: row.id, section: section)
        }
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
