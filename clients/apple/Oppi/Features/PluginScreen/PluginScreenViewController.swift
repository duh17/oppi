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
/// item, and the route replaces it when its server changes. Its holder may lead the page with one native row of its
/// own (`leadRow`), above the server's sections.
///
/// Running work: an item with `since` counts up, every such count on the page advanced by the
/// page's one clock, which runs once a second only while the page shows one; `progress` is a
/// static bar. Nothing animates: only the chat timeline does. An item's `action` is a small
/// bordered button at its trailing edge, asking first through the button rows' confirmation; its
/// `actions` are its trailing swipe and its context menu (a long press, a secondary click on Mac),
/// asking first the same way; its `menu`, when it has one, is its context menu instead; its `detail`
/// rows open in place under it from a chevron. A section the server sends `collapsed` opens folded,
/// and its header's chevron folds and unfolds it; the person's choice holds on this device
/// (`PluginScreenDeviceMemory`). How a section stands in the list, its fold, header and footer, is
/// in `+Sections`.
///
/// Cards (`+Cards`): a section with `card` is one card about one thing, its buttons on it by what they mean; a
/// page's `foot` floats its buttons over the end of the page. An answer with `undo` is held a few
/// seconds in the place of its buttons before it leaves (`+Undo`).
///
/// Collections (`+Collections`): a section with a `layout` draws its items under a heading of
/// its own (`PluginScreenSectionHeader`, with the section's menu) as rows, or as tiles drawn as
/// the Pinned screen draws pins (a chat as its session card), rows again where two tiles do not
/// fit. A page's `switcher` chooses among its pages in place: a control under the bar, the
/// person's last choice kept on the device. A page's `edit` adds Edit: its
/// reorderable sections' items move by dragging, within them and between them, and Done sends the
/// new order once (`PluginScreenEditOrder`); an empty section shows a slot to drop in
/// (`PluginScreenDropSlotCell`).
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
    /// The page this screen opened: its identity, and the page its switcher's choice is kept for.
    let page: String
    /// The page the screen watches: `page`, or the switcher option the person chose.
    var shownPage: String
    /// The sidebar's root page of the entry: the host row, and the window's server.
    let showsHost: Bool
    /// The server-menu destination this page is (a view the server lists there): its server
    /// shows as the menu's pill in the bar, in place of the host row.
    let serverMenu: HostSwitcherDestination?
    var switcher: SessionListServerSwitcher?
    /// The server the page watches when it is not the window's: a page opened from that
    /// server's Server Settings, or embedded in a route pinned to it. Nil follows the window's.
    private let pinned: ServerConnection?
    /// Closes the page where its host, not a stack or a presentation, holds it: a chat view in its
    /// chat's drawer or its pane. Its view going (`gone`) and an action's `pop` close it this way.
    let onClose: (() -> Void)?
    /// The page is the root of a pane beside its chat, which its own Close shuts.
    let showsClose: Bool
    /// What the holder adds to the page's … menu, read as it opens: a chat view's Pin or Unpin.
    /// The page shows no … without it.
    let pinMenu: (() -> [UIMenuElement])?
    /// The holder's own row above the server's sections; nil for none.
    let leadRow: PluginScreenLeadRow?
    /// The holder watches and hands over the page (`show(_:)`), as an item's screen does; the page is
    /// then only read.
    private let isGiven: Bool
    /// What a pull asks of the holder of a given page.
    private let refresh: (() async -> Void)?

    /// Embedded in a pinned server route, which owns the bar and what the server gets.
    private var isPinnedPage: Bool { parent is any PinnedServerRouting }

    let root: AppRootEnvironment
    private let fallbackTitle: String
    var stream: PluginScreenStream?
    var watchId: String?
    var replica = PluginScreenReplica()
    /// What the page draws: the server's, and the parts of its sections the person asked for.
    var content: PluginScreenPage? {
        didSet {
            rowIndex = nil
            setNeedsUpdateProperties()
        }
    }
    /// Where the rows of `content` stand, made by the first lookup after it changes.
    var rowIndex: RowIndex?
    private(set) var own: PluginScreenPage? { didSet { content = withParts(own) } }
    /// The parts of its sections (`more`), by page id, each on a watch of its own.
    var parts: [String: ScreenWatch<PluginScreenPage>] = [:] { didSet { setNeedsUpdateProperties() } }
    /// Why the page stopped: the server refused a value, or ended the watch.
    private var problem: String? { didSet { setNeedsUpdateProperties() } }
    /// The page is still loading `loadingDeadline` after its watch: it shows a failure with
    /// Retry, which reconnects the stream, instead of a spinner that may never end.
    private var stalled = false { didSet { setNeedsUpdateProperties() } }
    /// The pairing state of the last pass: a refusal stops the watch, and a new
    /// pairing starts it again, so no socket retries behind a refused device.
    private var pairingWasRejected = false
    private var stallTimer: Task<Void, Never>?
    /// How long a page may load before it shows as stalled; tests shorten it.
    var loadingDeadline: Duration = .seconds(15)
    /// A form's values by row id, kept here until Submit.
    var draft: [String: JSONValue] = [:]
    /// Rows (or the bar or the submit) whose action is in flight.
    private(set) var pending: Set<String> = [] { didSet { setNeedsUpdateProperties() } }
    /// An action's answer closed the page (`pop`); a later `ended` from an older server must not
    /// close it again.
    private var closedByAction = false
    /// The last failed action's words, by the section of the row that asked.
    var failures: [String: String] = [:] { didSet { setNeedsUpdateProperties() } }
    var barButtons: [String: UIBarButtonItem] = [:]
    /// The bar's search, once the page asks for one; the query filters item rows.
    private var search: ScreenSearchController?
    var query = "" { didSet { setNeedsUpdateProperties() } }
    private lazy var submitItem = UIBarButtonItem()
    /// Items whose detail the person opened, by row id; kept while the page is open.
    var expanded: Set<String> = [] { didSet { setNeedsUpdateProperties() } }
    /// Open count id per `counts` row id; kept while the page is open and across updates.
    var openCounts: [String: String] = [:] { didSet { setNeedsUpdateProperties() } }
    /// Answers the person can still take back or that wait for the server's word, by what they settle
    /// (`answerScope(of:)`).
    var held: [String: PluginScreenHeldAnswer] = [:] { didSet { setNeedsUpdateProperties() } }
    /// The window the page was last shown in: where a refusal is told once the page is left.
    weak var shownWindow: UIWindow?
    /// How long an answer can be taken back; tests shorten it.
    var undoTime: Duration = .seconds(5)
    /// The rows drawn inside another row's cell, by that row's id, as of the last pass (`blocked(_:in:)`).
    var blocks: [String: [PluginScreenRow]] = [:]
    /// The buttons over the page's end, once the page has some, and what they were drawn from.
    var foot: PageFootView?
    var footKey: AnyHashable?
    /// Views that read files, by row, kept while the page is open so a row drawn again reads none anew.
    var artifactViews: [String: (key: AnyHashable, view: PluginScreenArtifactsView)] = [:]
    var openChoices: [String: AskOptionListView] = [:]
    /// The list's width at the last pass: a card's buttons stand side by side or not by it.
    private var drawnWidth: CGFloat = 0
    /// Sections whose rows past the first (`more`) the person asked for; kept while the page is open.
    var showsAll: Set<String> = [] { didSet { setNeedsUpdateProperties() } }
    /// Sections the person folded or unfolded in this view, by id, as this device keeps them; the
    /// server's `collapsed` until they do.
    var folds: [String: Bool] = [:] { didSet { setNeedsUpdateProperties() } }
    let memory: PluginScreenDeviceMemory
    /// The switcher option the person chose while its page loads; nil once the page says it.
    var choosing: String? { didSet { setNeedsUpdateProperties() } }
    /// Whether the remembered switcher option was looked at for this server's first page.
    var recalledOption = false
    /// Edit's order while the person edits; nil outside Edit.
    var editOrder: PluginScreenEditOrder? { didSet { setNeedsUpdateProperties() } }
    /// The order Done sent, shown until the page that follows it comes.
    var sentOrder: PluginScreenEditOrder? { didSet { setNeedsUpdateProperties() } }
    var sentOrderAnswered = false
    /// The watch Done's order went on, kept until its answer comes.
    var orderWatch: String?
    /// A finger is down on the list in Edit: it holds still until it lifts (`holdChanged`).
    var isMoving = false
    /// The dragged tile or card, lifted off the page.
    weak var lifted: UICollectionViewCell?
    /// The section a drag would drop its item in now: its heading shows it.
    var dropTarget: String? {
        didSet { if dropTarget != oldValue { refreshHeadings() } }
    }
    /// Two tiles fit across: a tiles section draws tiles, else rows.
    private(set) var tilesFit = true
    /// Tracks lock transitions so tiles collapse to rows on lock and restore on unlock.
    private var wasScopedChatLocked = false
    /// What each tile drew from at the last pass: its place's preview or its chat.
    var tileDrawings: [String: PluginScreenTileDrawing] = [:]
    let previews = PinPreviewStore()
    /// Scoped lock service for chat view lock checks; tests inject an isolated instance.
    var scopedLocks: ScopedLockService = .shared
    /// Watches `oppi.chat` on visible `session` rows when the server lists an `inLists` chat view.
    let sessionTallies = SessionListTalliesWatcher()
    let switcherControl = PluginScreenSwitcherControl()
    /// The switcher under the bar (in the page itself where it has no bar).
    let switcherBand = UIView()
    /// The band's trailing end: the holding surface's controls, while the band shows.
    let bandControls = UIStackView()
    private var switcherBandHeight: CGFloat = 0
    /// Edit's drag of a tile: the list's interactive move.
    lazy var moveGesture: UILongPressGestureRecognizer = {
        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(moveItem(_:)))
        gesture.minimumPressDuration = 0.15
        gesture.delegate = self
        gesture.isEnabled = false
        return gesture
    }()
    /// Edit's hold: down whenever a finger is, recognized beside every other gesture.
    lazy var holdGesture: UILongPressGestureRecognizer = {
        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(holdChanged(_:)))
        gesture.minimumPressDuration = 0
        gesture.cancelsTouchesInView = false
        gesture.delaysTouchesBegan = false
        gesture.delaysTouchesEnded = false
        gesture.delegate = self
        gesture.isEnabled = false
        return gesture
    }()
    lazy var editItem: UIBarButtonItem = {
        let item = UIBarButtonItem(title: String(localized: "Edit"), primaryAction: UIAction { [weak self] _ in self?.toggleEditing() })
        item.accessibilityIdentifier = "screen.\(entry).\(page).edit"
        return item
    }()
    /// The page's one clock: it runs while the page is on screen and shows an item's count.
    var clock: Timer?

    private static let hostSection = "\u{1}host"
    private static let hostRow = "\u{1}host"
    private static let leadSection = "\u{1}lead"
    private static let leadItem = "\u{1}lead"
    /// `hasLargeTitle` when the list was last laid out.
    private var hadLargeTitle = false
    /// The page's `note`, its first row, above the host row and every section.
    static let noteSection = "\u{1}note"
    private static let noteRow = "\u{1}note"
    private static let stateSection = "\u{1}state"
    private static let lockedSection = "\u{1}locked"
    private static let lockedRow = "\u{1}locked"
    private static let noResultsSection = "\u{1}noResults"
    private static let failureSection = "\u{1}failure"
    private static let failureRow = "\u{1}failure"
    static let updateSection = "\u{1}update"
    /// Edit's drop slot in a section with no items (`showsDropSlot`), followed by its section's id.
    static let dropSlot = "\u{1}drop"
    /// The row that shows the rest of a section (`more`), followed by its section's id.
    static let moreRow = "\u{1}more"
    /// The "Show all" row under an open count, followed by its `counts` row's id.
    static let showAllRow = "\u{1}showAll"
    private static let updateRow = "\u{1}update"

    init(
        entry: String, scope: String = "server", page: String, title: String, root: AppRootEnvironment,
        showsHost: Bool = false, serverMenu: HostSwitcherDestination? = nil, connection: ServerConnection? = nil,
        leadRow: PluginScreenLeadRow? = nil, given: PluginScreenPage? = nil, refresh: (() async -> Void)? = nil,
        onClose: (() -> Void)? = nil, showsClose: Bool = false, pinMenu: (() -> [UIMenuElement])? = nil,
        memory: PluginScreenDeviceMemory = PluginScreenDeviceMemory()
    ) {
        self.entry = entry
        self.scope = scope
        self.page = page
        self.shownPage = page
        self.memory = memory
        self.showsHost = showsHost
        self.leadRow = leadRow
        self.isGiven = given != nil
        self.refresh = refresh
        self.content = given
        self.own = given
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

    /// The next value of a page its holder watches.
    func show(_ given: PluginScreenPage) { own = given }

    var palette: ThemePalette { ThemeRuntimeState.currentPalette() }
    var isForm: Bool { content?.submit != nil }
    var coordinator: ConnectionCoordinator { root.coordinator }

    /// The page's server, which the host row and `namesHost` headers show.
    var hostServer: PairedServer? {
        coordinator.serverStore.servers.first { $0.id == (pinned?.currentServerId ?? root.windowServerId) }
    }

    /// The connection the page watches and opens files over.
    var connection: ServerConnection? { pinned ?? root.windowConnection }

    /// The server id this page belongs to: never falls back to the window's server when pinned.
    var scopedServerId: String? {
        connection?.currentServerId
            ?? connection?.workspaceStore.activeServerId
            ?? (pinned == nil ? root.windowServerId : nil)
    }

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
        sendHeldAnswers()
        held = [:]
        artifactViews = [:]
        openChoices = [:]
        endWatch()
        stream = nil
        replica = PluginScreenReplica()
        parts = [:]
        own = nil
        problem = nil
        stopStallTimer()
        draft = [:]
        failures = [:]
        expanded = []
        openCounts = [:]
        showsAll = []
        sessionTallies.stopAll()
        shownPage = page
        choosing = nil
        recalledOption = false
        editOrder = nil
        sentOrder = nil
        folds = recalledFolds()
        query = ""
        search?.setText("")
    }

    /// The folds this device keeps for this view on its server.
    private func recalledFolds() -> [String: Bool] {
        guard let server = connection?.currentServerId else { return [:] }
        return memory.folds(server: server, entry: entry, scope: scope)
    }

    override func load() async throws {
        if isGiven, loadTrigger == .ask { await refresh?() }
        if pausesForRefusedPairing() { return }
        if watchId != nil, loadTrigger == .ask {
            // A pull also asks a document row's sources and files again.
            for case let cell as PluginScreenMarkdownCell in collectionView.visibleCells { cell.revalidateFiles() }
            return await perform("refresh", row: nil, section: nil)
        }
        // The host page waits for the chosen server's client before it watches there.
        if showsHost, stream == nil, let serverId = root.windowServerId {
            _ = await coordinator.apiClientReady(for: serverId)
            guard !Task.isCancelled, root.windowServerId == serverId else { return }
            if pausesForRefusedPairing() { return }
        }
        startWatching()
    }

    /// A refused pairing ends the watch, since the socket would only be refused
    /// again, but keeps the stream, which reads its route per attempt: once this
    /// device pairs again, `updateProperties` watches on it again.
    private func pausesForRefusedPairing() -> Bool {
        guard connection?.devicePairing == .rejected else { return false }
        endWatch()
        stopStallTimer()
        return true
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        sessionTallies.setActive(false)
        // Before their watches end: an answer goes out on its own.
        sendHeldAnswers()
        for part in parts.values { part.pause() }
        endWatch()
        stopStallTimer()
        updateClock()
    }

    func startWatching() {
        if isGiven { return folds = recalledFolds() }
        guard watchId == nil else { return }
        if stream == nil, let connection { stream = PluginScreenStream.shared(for: connection) }
        guard let stream else {
            problem = String(localized: "Connect to a paired server to open this page.")
            return
        }
        problem = nil
        folds = recalledFolds()
        // Only the shown watch draws: one kept for Done's answer has nothing more to show.
        var id: String?
        id = stream.watch(entry: entry, scope: scope, page: shownPage, draws: PluginScreens.draws) { [weak self] message in
            guard let self, watchId == id else { return }
            receive(message)
        }
        watchId = id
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
                let next = try replica.apply(message)
                // The option the person chose last on this device: its page, instead of this one.
                if let (option, switcher) = rememberedOption(on: next) { return choose(option, in: switcher) }
                let before = own
                own = next
                settleKeptForm(from: before, to: next)
                if choosing == next?.switcher?.selected { choosing = nil }
                if sentOrderAnswered { sentOrder = nil }
                problem = nil
                if !awaitsPage { stopStallTimer() }
            } catch {
                // An unfaithful copy: start over with a fresh value.
                replica = PluginScreenReplica()
                endWatch()
                startWatching()
            }
        case .failed(_, let message):
            stopStallTimer()
            problem = message
        case .ended(_, let reason):
            stopStallTimer()
            watchId = nil
            if reason == "gone" { keptForm?.take() }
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

    /// Sends `action` for `row` (or for `section`'s header menu, `sendsSection`) and applies its
    /// result: a failure under `section`, or the navigation it asks for.
    func act(
        _ action: String, row: String?, section: String?, values: [PluginScreenValue]? = nil, sendsSection: Bool = false
    ) {
        Task { [weak self] in
            await self?.perform(action, row: row, section: section, values: values, sendsSection: sendsSection)
        }
    }

    private func perform(
        _ action: String, row: String?, section: String?, values: [PluginScreenValue]? = nil, sendsSection: Bool = false
    ) async {
        let key = row ?? action
        let part = row.flatMap(part(holding:))
        guard part != nil || (stream != nil && watchId != nil), !pending.contains(key) else { return }
        pending.insert(key)
        if let section { failures[section] = nil }
        let carrier = stream
        let result: PluginScreenStream.Result? = if let part {
            await part.act(action, row: row, values: values)
        } else if let stream, let watchId {
            await act(on: stream, watch: watchId, action: action, row: row, section: sendsSection ? section : nil, values: values)
        } else { nil }
        pending.remove(key)
        // Another server's page can stand here by now.
        guard let result, stream === carrier else { return }
        apply(result, section: section)
    }

    /// An action's answer: its failure under `section` (at the page's end once that is gone), or the navigation it asks for.
    func apply(_ result: PluginScreenStream.Result, section: String?) {
        if !result.ok {
            let section = content?.sections.contains { $0.id == section } == true ? section : nil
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
    func close() {
        if let onClose { onClose() } else { Router.finish(self) }
    }

    /// A page pushed from one of the server menu's destinations is still that
    /// destination: it keeps the menu's pill, so its server stays named.
    func open(page: String) {
        let screen = PluginScreenViewController(
            entry: entry, scope: scope, page: page, title: "", root: root, serverMenu: serverMenu, connection: pinned
        )
        Router.push(screen, from: self)
    }

    func present(page: String) {
        let screen = PluginScreenViewController(entry: entry, scope: scope, page: page, title: "", root: root, connection: pinned)
        Router.present(screen, presentation: .sheet.inNavigation(), from: self)
    }

    func openFile(_ path: String) {
        guard let connection else { return }
        let root = root
        Task { [weak self] in
            guard let screen = await HostFileScreen.make(path: path, connection: connection, root: root), let self else { return }
            Router.push(screen, from: self)
        }
    }

    func openURL(_ text: String) {
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme) else { return }
        root.opener.follow(.webLink(url, sourceServerID: connection?.currentServerId))
    }

    /// An `oppi://` link, through the app's link router, as a link in a chat on this server opens.
    func openLink(_ text: String) {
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
        sessionTallies.onTalliesChanged = { [weak self] sessionId, _ in self?.reconfigureSessionRow(sessionId) }
        installCollections()
        NotificationCenter.default.addObserver(
            self, selector: #selector(sceneDidEnterBackground), name: UIScene.didEnterBackgroundNotification, object: nil
        )
    }

    /// Nobody can take an answer back any more: it leaves while the app may still send.
    @objc private func sceneDidEnterBackground(_ notification: Notification) {
        guard let scene = view.window?.windowScene, notification.object as? UIScene === scene else { return }
        sendHeldAnswers()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        sessionTallies.setActive(true)
        navigationController?.setToolbarHidden(true, animated: animated)
        // Each time the tiles come on screen they read their places again, as Pinned does.
        if !isScopedChatLocked { previews.refresh() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Leaving keeps what Edit changed, as Done would.
        if editOrder != nil { finishEditing() }
    }

    /// A tiles section draws rows where two tiles do not fit: a narrow pane, Slide Over.
    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        if drawnWidth != collectionView.bounds.width {
            drawnWidth = collectionView.bounds.width
            setNeedsUpdateProperties()
        }
        let fit = Self.tileColumns(width: collectionView.bounds.width) >= 2
        guard fit != tilesFit, collectionView.bounds.width > 0 else { return }
        tilesFit = fit
        collectionView.collectionViewLayout.invalidateLayout()
        setNeedsUpdateProperties()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        shownWindow = view.window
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
            // A search shows only what it finds, which Edit would take for every item: typing
            // ends Edit, as Done does.
            if !text.trimmingCharacters(in: .whitespaces).isEmpty, editOrder != nil { finishEditing() }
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
        // A drag in flight holds the list still: a new snapshot would pull the row from under it.
        guard !isMoving else { return }
        sessionTallies.syncVisibleWatches(listed: listedSessionIds)
        followParts()
        // The connection learned the pairing is gone, or this device paired again:
        // the watch follows, without waiting for a reload.
        let pairingRejected = connection?.devicePairing == .rejected
        if pairingRejected != pairingWasRejected {
            pairingWasRejected = pairingRejected
            if pairingRejected {
                endWatch()
                stopStallTimer()
            } else if isShowing {
                startWatching()
            }
        }
        let content = content
        let chatLocked = isScopedChatLocked
        if chatLocked != wasScopedChatLocked {
            wasScopedChatLocked = chatLocked
            collectionView.collectionViewLayout.invalidateLayout()
        }
        if let prompt = content?.search?.prompt { installSearch(prompt) }
        title = content.map { $0.title.isEmpty ? fallbackTitle : $0.title } ?? fallbackTitle
        tileDrawings = [:]
        super.updateProperties()
        if hasLargeTitle != hadLargeTitle {
            hadLargeTitle = hasLargeTitle
            collectionView.collectionViewLayout.invalidateLayout()
        }
        showLargeTitle(hasLargeTitle)
        updateSwitcher()
        moveGesture.isEnabled = editOrder != nil
        holdGesture.isEnabled = editOrder != nil
        collectionView.isEditing = editOrder != nil
        // A row's reorder control starts a drag while the list has a drag delegate: none in Edit.
        collectionView.dragDelegate = editOrder == nil ? self : nil
        updateFoot()
        if let submit = content?.submit, !chatLocked, floatsFoot {
            isModalInPresentation = pending.contains(submit.action)
        } else if let submit = content?.submit, !chatLocked {
            submitItem.title = submit.title
            submitItem.accessibilityIdentifier = "screen.\(entry).\(page).submit"
            submitItem.isEnabled = !pending.contains(submit.action) && requirementsMet && held[Self.pageScope] == nil
            isModalInPresentation = pending.contains(submit.action)
            let cancel = barButtons["\u{1}cancel"] ?? UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                Router.finish(self)
            })
            barButtons["\u{1}cancel"] = cancel
            ListScreen.setBarItems(trailing: [submitItem], leading: [cancel], on: pinnedRouteNavigationItem)
            return
        }
        let items = chatLocked ? [] : (content?.bar ?? []).reversed().map(barButton) + [headlineButton()].compactMap(\.self)
        let leading = showsClose || (presentingViewController != nil && navigationController?.viewControllers.first === self)
            ? [closeButton()] : []
        let more = pinMenu == nil ? [] : [moreButton()]
        let edit = chatLocked || content?.edit == nil || content?.state != nil ? [] : [updatedEditItem()]
        ListScreen.setBarItems(trailing: more + edit + serverPill() + items, leading: leading, on: pinnedRouteNavigationItem)
    }

    /// A query filters the page's items now.
    var isSearching: Bool {
        content?.search != nil && !query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// A field's text, kept in the draft. The bar redraws only when Submit turns on or off, so
    /// typing never redraws the list.
    func type(_ text: String, into id: String) {
        let before = requirementsMet
        draft[id] = .string(text)
        if requirementsMet != before { setNeedsUpdateProperties() }
    }

    func submit() {
        guard let submit = content?.submit, requirementsMet else { return }
        view.endEditing(true)
        let values = draft.keys.sorted().compactMap { key in draft[key].map { PluginScreenValue(field: key, value: $0) } }
        act(submit.action, row: nil, section: nil, values: values)
    }

    // MARK: - List

    /// A form's rows keep their text: the page's sections come in place, never animated.
    override var animatesUpdates: Bool { false }

    private var leadsWithNote: Bool { !isScopedChatLocked && content?.note?.isEmpty == false && !noteHeadsCards }

    override func sections() -> [ListSection<String, String>] {
        // A refused pairing has two actions, which a state row cannot carry: it
        // takes the whole page (`wholeScreenState`) instead of a loading row.
        if unpairedState != nil { return [] }
        var sections: [ListSection<String, String>] = []
        let chatLocked = isScopedChatLocked
        // The page's note leads it, above the host row and every section; it is absent from an
        // older server, and from a page that wrote none (and hidden on a locked chat).
        blocks = [:]
        if leadsWithNote {
            sections.append(ListSection(Self.noteSection, items: [Self.noteRow]))
        }
        // The host row leads the page, or ends it under a switcher's band, which filters what follows.
        let host = showsHost && serverMenu == nil && hostServer != nil
            ? ListSection(Self.hostSection, items: [Self.hostRow]) : nil
        if let host, !switcherInBand { sections.append(host) }
        if let leadRow { sections.append(ListSection(Self.leadSection, footer: leadRow.footer, items: [Self.leadItem])) }
        guard let content else {
            if chatLocked { return sections + [ListSection(Self.lockedSection, items: [Self.lockedRow])] }
            let state: LoadState = problem.map { .failed(title: $0, message: nil, retry: nil) } ?? (stalled ? stalledState : .loading(nil))
            return sections + [ListSection(Self.stateSection, items: [], state: ListStateRow(state: state, identifier: stateRowIdentifier))]
        }
        if let state = content.state {
            if chatLocked { return sections + [ListSection(Self.lockedSection, items: [Self.lockedRow])] }
            let shown = stalled && state.kind == "loading" ? stalledState : loadState(state)
            return sections + [ListSection(Self.stateSection, items: [], state: ListStateRow(state: shown, identifier: stateRowIdentifier))]
        }
        seedDraft(content)
        if !chatLocked, let problem {
            sections.append(ListSection(Self.stateSection, items: [], state: ListStateRow(
                state: .failed(title: problem, message: nil, retry: nil), identifier: stateRowIdentifier
            )))
        }
        let searching = isSearching
        var matched = false
        var drawsUnknownKind = false
        let order = editOrder ?? sentOrder
        for section in content.sections where shows(section) {
            let arranged = order.map { order in order.items(in: section, of: content).compactMap { locate($0)?.row } } ?? section.rows
            let visible = chatLocked ? arranged.filter { ["counts", "item", "session"].contains(drawnKind($0)) } : arranged
            // A card is found by its item, whole.
            let rows = !searching ? visible
                : section.head.map { matches($0) ? visible : [] } ?? visible.filter(matches)
            if rows.isEmpty, searching || chatLocked { continue }
            matched = true
            // A search shows what it found, folded or not.
            let folded = !searching && isFolded(section)
            let waiting = folded ? 0 : waitingRows(of: section)
            let shown = folded ? [] : rows.dropLast(waiting).flatMap { [$0] + openDetail(of: $0) }
            if shown.contains(where: { !$0.drawsAsItself }) { drawsUnknownKind = true }
            var items = (chatLocked ? shown : blocked(shown, in: section)).flatMap { row -> [String] in
                if drawnKind(row) == "counts", visibleCounts(of: row).isEmpty { return [] }
                return [row.id] + shownCountItems(of: row, searching: searching)
            }
            if items.contains(where: { locate($0)?.row.drawsAsItself == false }) { drawsUnknownKind = true }
            if !folded, more(in: section) != nil { items.append(Self.moreRow + section.id) }
            if showsDropSlot(section) { items.append(Self.dropSlot + section.id) }
            if !chatLocked, failures[section.id] != nil { items.append(Self.failureRow + section.id) }
            // All of it floats over the page's end.
            if items.isEmpty, !rows.isEmpty, !folded { continue }
            sections.append(ListSection(
                section.id, header: header(of: section), footer: chatLocked ? nil : footer(of: section), items: items,
                fold: section.layout == nil ? fold(of: section, folded: folded) : nil
            ))
        }
        if chatLocked, !matched {
            sections.append(ListSection(Self.lockedSection, items: [Self.lockedRow]))
        } else if searching, !matched {
            sections.append(ListSection(Self.noResultsSection, items: [], state: ListStateRow(
                state: .empty(title: String(localized: "No results for “\(query)”"), systemImage: "magnifyingglass", message: nil),
                identifier: stateRowIdentifier
            )))
        }
        if !chatLocked, failures[Self.failureSection] != nil {
            sections.append(ListSection(Self.failureSection, items: [Self.failureRow]))
        }
        // Once per page, however many rows stood in for kinds this app does not know.
        if drawsUnknownKind {
            sections.append(ListSection(Self.updateSection, items: [Self.updateRow]))
        }
        if let host, switcherInBand { sections.append(host) }
        return sections
    }

    /// The host row sits under an empty header, as on the native catalogs; right under a large title it has none.
    override func showsHeader(for section: String) -> Bool {
        section == Self.hostSection ? !hasLargeTitle : content?.sections.first { $0.id == section }.flatMap(header(of:)) != nil
    }

    /// The note over the cards ends with how many things it speaks of.
    override func decorate(header content: inout UIListContentConfiguration, section: String) {
        guard let heading = self.content?.sections.first(where: { $0.id == section }).flatMap(noteHeading) else { return }
        content.secondaryText = heading.count.formatted()
        content.secondaryTextProperties.color = content.textProperties.color
        content.secondaryTextProperties.font = content.textProperties.font
        content.prefersSideBySideTextAndSecondaryText = true
    }

    /// A section that is one document (a `markdown` row) with no header: the page's own body,
    /// not a card.
    func isDocument(_ section: PluginScreenPage.Section) -> Bool {
        section.rows.count == 1 && section.header == nil && section.rows.first.map(drawnKind) == "markdown"
    }

    /// The kind the row draws as: its own, or none for a row that stands in as its `fallback` (a
    /// newer kind, or a known one missing a field it needs).
    func drawnKind(_ row: PluginScreenRow) -> String {
        row.drawsAsItself ? row.kind : ""
    }

    /// A document's section keeps the list's width but not its card spacing, so the document
    /// sits under the bar as a native page's does.
    override func layoutSection(for section: String, environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection? {
        let page = content?.sections.first(where: { $0.id == section })
        if let page, let layout = page.layout {
            let drawn = layout == .tiles && tilesFit && !isScopedChatLocked
                ? tileSection(section, environment: environment)
                : tableSection(section, page: page, environment: environment, heading: true)
            if page.header != nil || holdsTopTrailingControls(section) {
                drawn.boundarySupplementaryItems += [headerItem()]
            }
            // A table's footer is the list's own; tiles take theirs under the last tile.
            if layout == .tiles, tilesFit, footer(of: page) != nil {
                drawn.boundarySupplementaryItems += [footerItem()]
            }
            return drawn
        }
        guard let page, isDocument(page) else {
            let layout = tableSection(section, page: page, environment: environment)
            // The page's note sits just under the bar, as a document does, not a card's gap below it.
            // So does the first card under a large title.
            let first = leadsWithNote ? Self.noteSection : serverMenu == nil ? Self.hostSection : content?.sections.first?.id
            if section == Self.noteSection || (hasLargeTitle && section == first && !showsHeader(for: section)) { layout.contentInsets.top = 4 }
            return layout
        }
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

    override func wholeScreenState() -> LoadState? {
        unpairedState ?? super.wholeScreenState()
    }

    /// What the page shows when the server refused this device's pairing: the
    /// connection's state, with the pairing flow for this server and the app's
    /// server picker. Nil while the pairing holds, and on a given page, whose holder says it.
    private var unpairedState: LoadState? {
        guard !isGiven, let connection else { return nil }
        return UnpairedServerState.loadState(connection: connection, root: root)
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

    /// A row redraws when what it draws changes. A field never redraws from the draft, so typing
    /// keeps its keyboard and selection.
    override func inputs(of item: String) -> AnyHashable {
        if item == Self.lockedRow { return AnyHashable(isScopedChatLocked) }
        if item == Self.noteRow { return AnyHashable(content?.note) }
        if item == Self.leadItem { return leadRow?.inputs() ?? AnyHashable(0) }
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
        if item.hasPrefix(Self.dropSlot) { return AnyHashable(dropSlotIsTile(item)) }
        if let section = moreSection(item) { return AnyHashable(more(in: section)) }
        if let target = showAllTarget(for: item) { return AnyHashable(target) }
        guard let (row, section) = locate(item) else { return AnyHashable(0) }
        if drawnKind(row) == "counts" { return countsInputs(for: row) }
        if row.kind == "session" { return sessionInputs(for: row) }
        if row.kind == "markdown" {
            // A document draws in the theme's own colours, and reads through the page's server.
            return AnyHashable([AnyHashable(row), AnyHashable(ThemeRuntimeState.currentThemeID()), AnyHashable(connection?.currentServerId), AnyHashable(followsHead(row, in: section))])
        }
        if let drawing = tileDrawing(of: item) {
            // Read here, so a preview or a chat's state arriving redraws the tile.
            return AnyHashable([
                AnyHashable(row), AnyHashable(PluginScreenTileInputs(drawing: drawing, display: root.sessionRows.display)),
                AnyHashable(editOrder?.section(of: item) != nil),
            ])
        }
        let chatLocked = isScopedChatLocked
        let draftValue: JSONValue? = row.kind == "field" ? nil : draft[item]
        // An item keeps its section's action column while any item there has an action.
        let reserves = !chatLocked && row.kind == "item" && locate(item).map { reservesAction(in: $0.section) } == true
        let drawn = chatLocked ? row.redactingDetails() : withLinkSummary(row)
        return AnyHashable([
            blockInputs(item), AnyHashable(drawsLargeText),
            // Read here, so a file's summary or lock change redraws the row.
            AnyHashable(drawn), AnyHashable(chatLocked), AnyHashable(draftValue), AnyHashable(row.kind == "choice" ? picks(of: row) : []),
            AnyHashable(row.options?.map { $0.file.map(isLocked) }), AnyHashable(pending.contains(item)), AnyHashable(expanded.contains(item)),
            // Edit takes the menu away, and gives a row it moves its handle.
            AnyHashable(reserves), AnyHashable(editOrder == nil), AnyHashable(editOrder?.section(of: item) != nil),
        ])
    }

    // MARK: - Clock

    /// The headings (not rows) and the clock follow the rows the list shows now.
    override func snapshotDidApply() {
        refreshHeadings()
        updateClock()
    }

    /// Runs the page's one clock while the page is on screen and shows a running item's count, once a
    /// second, or only past times, once a minute; stops it otherwise. A tolerant timer, not a display link.
    private func updateClock() {
        let rows = isShowing && view.window != nil ? shownItems.compactMap { locate($0).map { redactedForLock($0.row) } } : []
        let interval: TimeInterval? = rows.contains { $0.since != nil } ? 1 : rows.contains { $0.at != nil } ? 60 : nil
        guard interval != clock?.timeInterval else { return }
        clock?.invalidate()
        clock = nil
        guard let interval else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickElapsed(at: Date()) }
        }
        timer.tolerance = 0.1
        // `.common`, so the counts keep moving while the list scrolls.
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    // MARK: - Rows

    private lazy var leadCell = UICollectionView.CellRegistration<SettingsIndexRowCell, String> { [weak self] cell, _, _ in
        guard let self else { return }
        leadRow?.configure(cell, self)
    }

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

    private lazy var countsCell = UICollectionView.CellRegistration<PluginScreenCountsCell, String> { [weak self] cell, _, id in
        self?.configureCounts(cell, id: id)
    }

    private lazy var tileCell = UICollectionView.CellRegistration<PluginScreenTileCell, String> { [weak self] cell, _, id in
        guard let self, let (row, section) = locate(id), case .tile(let content)? = tileDrawing(of: id) else { return }
        cell.show(content, moves: editOrder?.section(of: id) != nil, palette: palette, identifier: identifier(row.id, in: section))
        cell.accessibilityCustomActions = itemAccessibilityActions(row, section: section)
    }

    private lazy var sessionCell = UICollectionView.CellRegistration<UICollectionViewListCell, String> { [weak self] cell, _, id in
        guard let self, let (row, section) = locate(id), case .session(let content)? = tileDrawing(of: id) else { return }
        var background = UIBackgroundConfiguration.listCell()
        background.backgroundColor = palette.ui.bgHighlight
        background.cornerRadius = 16
        cell.backgroundConfiguration = background
        // The card keeps its own background: the kit paints no card behind it.
        cell.configurationUpdateHandler = { _, _ in }
        Self.lift(cell, false)
        // In Edit it moves by a long press or its handle, as a row does.
        cell.accessories = editOrder?.section(of: id) != nil ? [.reorder(displayed: .always)] : []
        cell.contentConfiguration = SessionListEntryConfiguration(
            row: content, display: root.sessionRows.display, themeID: ThemeRuntimeState.currentThemeID(),
            iconAssetCache: connection?.iconAssetCache, actions: sessionActions(for: row)
        )
        cell.accessibilityIdentifier = identifier(row.id, in: section)
        cell.accessibilityCustomActions = itemAccessibilityActions(row, section: section)
    }

    private lazy var dropCell = UICollectionView.CellRegistration<PluginScreenDropSlotCell, String> { [weak self] cell, _, id in
        guard let self else { return }
        let section = String(id.dropFirst(Self.dropSlot.count))
        cell.show(tile: dropSlotIsTile(id), palette: palette, identifier: "\(listName).\(section).drop")
    }

    override func prepareRegistrations() {
        _ = (hostCell, leadCell, fieldCell, editorCell, menuCell, segmentedCell, markdownCell, countsCell, tileCell, sessionCell, dropCell)
    }

    override func dequeue(_ item: String, at indexPath: IndexPath) -> UICollectionViewCell {
        let cell = dequeueRow(item, at: indexPath)
        guard let cell = cell as? UICollectionViewListCell else { return cell }
        // Rows stand on their section's card; session cards keep their own.
        if !(cell is PluginScreenDropSlotCell), cell.contentConfiguration as? SessionListEntryConfiguration == nil {
            let section = dataSource?.sectionIdentifier(for: indexPath.section)
            let onCard = section.map { id in onCard(id, page: content?.sections.first { $0.id == id }) } ?? true
            PluginScreenStyle.paintRow(cell, onCard: onCard)
        }
        cell.indentationLevel = 0
        // An item's detail rows start where its title does, and so do the lines between them and
        // under the last: they read as the item's, and the next item as its peer.
        // A detail row drawn as a view moves itself in and leads its separator from there; one the
        // list draws (a switch, a fallback) indents with the list, its separator following its text.
        let detailInset = parent(of: item).map { titleInset(of: $0) } ?? 0
        if let markdown = cell as? PluginScreenMarkdownCell {
            markdown.detailInset = detailInset
        } else if let parent = parent(of: item) {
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
        case host, lead, tile, session, drop, editor, field, segmented, menu, markdown, counts, card, plain
    }

    /// Which registration draws `item` now, from its kind and fields and its section: a text row
    /// is a card as a note and a plain row otherwise, so the same row can change between them.
    func rowCell(_ item: String) -> RowCell {
        if item == Self.lockedRow { return .card }
        if item == Self.hostRow { return .host }
        if item == Self.leadItem { return .lead }
        if item.hasPrefix(Self.dropSlot) { return .drop }
        if item.hasPrefix(Self.showAllRow) { return .card }
        guard let (row, section) = locate(item) else { return .card }
        if let drawing = tileDrawing(of: item) {
            if case .session = drawing { return .session }
            return .tile
        }
        switch drawnKind(row) {
        case "field" where row.input == "multiline": return .editor
        case "field": return .field
        // Up to three options fit a segmented control; more open a menu.
        case "choice" where row.open == true: return .card
        case "choice" where (row.options?.count ?? 0) <= 3: return .segmented
        case "choice": return .menu
        case "markdown": return .markdown
        case "counts": return .counts
        case "item", "button", "session": return .card
        case "text" where isNote(row, in: section): return .card
        default: return .plain
        }
    }

    override func cellKind(of item: String) -> AnyHashable { AnyHashable(rowCell(item)) }

    private func dequeueRow(_ item: String, at indexPath: IndexPath) -> UICollectionViewCell {
        switch rowCell(item) {
        case .host: collectionView.dequeueConfiguredReusableCell(using: hostCell, for: indexPath, item: item)
        case .lead: collectionView.dequeueConfiguredReusableCell(using: leadCell, for: indexPath, item: item)
        case .tile: collectionView.dequeueConfiguredReusableCell(using: tileCell, for: indexPath, item: item)
        case .session: collectionView.dequeueConfiguredReusableCell(using: sessionCell, for: indexPath, item: item)
        case .drop: collectionView.dequeueConfiguredReusableCell(using: dropCell, for: indexPath, item: item)
        case .editor: collectionView.dequeueConfiguredReusableCell(using: editorCell, for: indexPath, item: item)
        case .field: collectionView.dequeueConfiguredReusableCell(using: fieldCell, for: indexPath, item: item)
        case .segmented: collectionView.dequeueConfiguredReusableCell(using: segmentedCell, for: indexPath, item: item)
        case .menu: collectionView.dequeueConfiguredReusableCell(using: menuCell, for: indexPath, item: item)
        case .markdown: collectionView.dequeueConfiguredReusableCell(using: markdownCell, for: indexPath, item: item)
        case .counts: collectionView.dequeueConfiguredReusableCell(using: countsCell, for: indexPath, item: item)
        case .card: cardCell(for: item, at: indexPath)
        case .plain: super.dequeue(item, at: indexPath)
        }
    }

    /// `screen.<entry>.<page>.<section>.<row>`, from the page's own ids.
    func identifier(_ row: String, in section: String) -> String { "screen.\(entry).\(page).\(section).\(row)" }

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
        if item == Self.noteRow {
            let note = content?.note ?? ""
            cell.accessibilityIdentifier = "screen.\(entry).\(page).note"
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = note
            cell.contentConfiguration = ControlViewContent { ControlRowViews.label(note, style: .footnote, color: palette.ui.comment) }
            return
        }
        guard let (rawRow, section) = locate(item) else { return }
        let row = redactedForLock(rawRow)
        let id = identifier(row.id, in: section)
        switch drawnKind(row) {
        case "value":
            // Drawn as a view, so in an item's detail it starts where the item's title does.
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 10, leading: 0, bottom: 10, trailing: 0)) {
                PluginScreenStyle.valueRow(row, style: SettingsStyle.current, large: self.drawsLargeText)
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
            let color = PluginScreenStyle.tone(row.tone, palette: palette) ?? (mono ? palette.ui.toolOutput : palette.ui.fg)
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
        if item == Self.lockedRow { return configureLockedRow(cell, palette: palette) }
        if let section = moreSection(item) { return configureMore(cell, section, palette: palette) }
        if let target = showAllTarget(for: item) { return configureShowAll(cell, target, palette: palette) }
        guard let (row, section) = locate(item) else {
            // A failed action's row, which `dequeue` draws as a card too, and the page's update
            // footnote and note, which have none: their words are `configure`'s.
            ListScreen.staticRow(cell, identifier: item == Self.noteRow ? "screen.\(entry).\(page).note" : nil)
            configure(cell, item: item)
            if item == Self.updateRow || item == Self.noteRow {
                ListScreen.background(cell, grouped: false, palette: palette)
            }
            return
        }
        if isBlock(item) { return configureBlock(cell, item: item, palette: palette) }
        let id = identifier(row.id, in: section)
        if row.kind == "choice" { return configureOpenChoice(cell, row, section: section) }
        if row.kind == "text" {
            // A note: the text row's own content, with no card behind it.
            ListScreen.staticRow(cell, identifier: id)
            configure(cell, item: item)
            ListScreen.background(cell, grouped: false, palette: palette)
            return
        }
        if row.kind == "session" { return configureSession(cell, row, identifier: id, palette: palette) }
        let enabled = row.disabled != true && !pending.contains(row.id)
            && (row.undo != true || heldAnswer(in: section) == nil)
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
        let chatLocked = isScopedChatLocked
        let row = chatLocked ? row.redactingDetails() : withLinkSummary(row)
        let hasDetail = !row.detailRows.isEmpty
        let moves = !chatLocked && editOrder?.section(of: row.id) != nil
        ListScreen.buttonRow(
            cell, identifier: id, label: row.title, value: itemValue(row, at: Date()), contextMenu: rowMenu(for: row.id)
        ) { [weak self] in
            // In Edit a row moves; it opens nothing.
            guard self?.editOrder == nil else { return }
            self?.openItem(row)
        }
        // The trailing columns every row lines up on (`PluginScreenStyle.actionWidth`,
        // `chevronWidth`): the action's button and the detail's chevron, on the title's line in the
        // row's content. In a section where any item has an action, every item keeps both, empty
        // where it has neither.
        var accessories: [UICellAccessory] = []
        var controls: [UIControl] = []
        let style = SettingsStyle.current
        let reservesAction = !chatLocked && reservesAction(in: section)
        let chevronSlot = UICellAccessory.LayoutDimension.custom(PluginScreenStyle.chevronWidth)
        let button = row.trailingAction.map { action in
            actionButton(action, row: row, section: section, identifier: id, enabled: enabled, style: style)
        }
        if let button { controls.append(button) }
        let chevron = hasDetail ? detailButton(row, identifier: id, style: style) : nil
        if let chevron {
            controls.append(chevron)
        } else if row.push != nil || row.opensPlace {
            accessories.append(.disclosureIndicator(options: .init(reservedLayoutWidth: chevronSlot, tintColor: style.value)))
        }
        if moves { accessories.append(.reorder(displayed: .always)) }
        cell.accessories = accessories
        let files = chatLocked ? nil : artifactsView(of: row, width: blockWidth - titleInset(of: row), identifier: id)
        controls += files?.controls ?? []
        let undo = heldAnswer(in: section).flatMap { $0.row == row.id ? undoView($0, on: .content, style: style) : nil }
        controls += [undo?.undoButton].compactMap(\.self)
        cell.trailingControls = controls
        cell.accessibilityElements = [cell.element] + controls
        // VoiceOver reaches the swipe actions (or the menu) as the row's own actions.
        cell.element.accessibilityCustomActions = itemAccessibilityActions(row, section: section)
        // Its lines start at its title, which its open detail lines up under (`titleInset`).
        cell.contentConfiguration = ControlViewContent(
            insets: PluginScreenStyle.itemInsets, separatorLeading: titleInset(of: row)
        ) { [self] in
            let count = PluginScreenElapsedLabel(row, color: style.value)
            // A place's own icon stands in its symbol's column, as in the tree. Any other chosen icon is
            // drawn as the session list draws an Agent's. Genmoji and images load from this server.
            let placeImage = row.opensPlace && (row.icon != nil || row.symbol != nil)
                ? ServerPlaceRows.image(row.icon, symbol: row.symbol, assets: connection?.iconAssetCache) : nil
            let icon = placeImage != nil ? nil : row.icon.map { choice -> UIView in
                let view = IconChoiceUIView(frameSize: PluginScreenStyle.symbolWidth, shape: .circle)
                view.apply(.choice(choice, purpose: .agent, sandbox: false), assetCache: connection?.iconAssetCache)
                return view
            }
            let words = Self.atLeastRowHeight(PluginScreenStyle.item(
                row, style: style, tone: PluginScreenStyle.tone(row.status?.tone, palette: palette), count: count,
                action: button, reservesAction: reservesAction, chevron: chevron, icon: icon, image: placeImage,
                large: drawsLargeText
            ))
            // Under its words, from where they start.
            let under = [files, undo].compactMap(\.self)
            guard !under.isEmpty else { return words }
            let stack = ControlRowViews.stack(under, spacing: 10)
            stack.isLayoutMarginsRelativeArrangement = true
            stack.directionalLayoutMargins = .init(top: 0, leading: titleInset(of: row), bottom: 0, trailing: 0)
            return ControlRowViews.stack([words, stack], spacing: 10)
        }
    }

    /// What an item of a tiles section draws, read once per pass; nil for any other row, and for
    /// every item while tiles do not fit (they draw as rows).
    func tileDrawing(of item: String) -> PluginScreenTileDrawing? {
        guard !isScopedChatLocked else { return nil }
        if let drawing = tileDrawings[item] { return drawing }
        guard tilesFit, let (row, section) = locate(item), drawnKind(row) == "item", parent(of: item) == nil,
              content?.sections.first(where: { $0.id == section })?.layout == .tiles else { return nil }
        let drawing = tileDrawing(row)
        tileDrawings[item] = drawing
        return drawing
    }

    /// A tile, a session card and a session's row open their item on a tap, outside Edit.
    override func isSelectable(_ item: String) -> Bool {
        editOrder == nil && (tileDrawing(of: item) != nil || sessionRow(item) != nil)
    }

    override func select(_ item: String) {
        guard let row = locate(item)?.row else { return }
        openItem(row)
    }

    /// An item's context menu: its `menu` when it has one, else its swipe actions (the kit's).
    override func rowMenu(for item: String) -> UIMenu? {
        guard editOrder == nil, !isScopedChatLocked else { return nil }
        return itemContextMenu(for: item) ?? super.rowMenu(for: item)
    }

    override func collectionView(
        _ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath
    ) {
        willDisplayRowCell(cell, at: indexPath)
    }

    override func collectionView(
        _ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath
    ) {
        sessionTallies.didEndDisplaying(cell: cell)
    }

    override func collectionView(
        _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard editOrder == nil, !isScopedChatLocked else { return nil }
        guard let item = indexPaths.first.flatMap({ dataSource?.itemIdentifier(for: $0)?.pageItem }) else {
            return super.collectionView(collectionView, contextMenuConfigurationForItemsAt: indexPaths, point: point)
        }
        if let row = sessionRow(item) {
            return SessionListRowMenus.contextMenu(for: session(of: row), actions: sessionRowActions(row), in: collectionView, locks: scopedLocks)
        }
        guard let menu = rowMenu(for: item) else {
            return super.collectionView(collectionView, contextMenuConfigurationForItemsAt: indexPaths, point: point)
        }
        return UIContextMenuConfiguration(actionProvider: { _ in menu })
    }

    /// An item's swipe actions, which its context menu offers too (`ListScreenController`).
    override func rowActions(for item: String) -> [ListRowAction] {
        itemSwipeActions(for: item)
    }

    /// A session's are its own lists'.
    override func trailingSwipeActions(for item: String) -> UISwipeActionsConfiguration? {
        guard !isScopedChatLocked else { return nil }
        guard let row = sessionRow(item) else { return super.trailingSwipeActions(for: item) }
        return SessionListRowMenus.trailingSwipe(for: session(of: row), actions: sessionRowActions(row), palette: palette, locks: scopedLocks)
    }

    /// Whether `section`'s items keep the action's column: some item in it has an action.
    private func reservesAction(in section: String) -> Bool {
        rowPlaces.withActions.contains(section)
    }

    /// The list starts under the switcher's band, which the bar's scroll edge effect covers.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        foot?.insetContent()
        let height = switcherBand.isHidden ? 0 : switcherBand.frame.height
        guard height != switcherBandHeight else { return }
        let atTop = collectionView.contentOffset.y <= -collectionView.adjustedContentInset.top + 1
        switcherBandHeight = height
        collectionView.contentInset.top = height
        collectionView.verticalScrollIndicatorInsets.top = height
        if atTop { collectionView.contentOffset.y = -collectionView.adjustedContentInset.top }
    }

    /// In Edit an item moves within its section and into any other reorderable one; anything else
    /// stays in its section, as the kit keeps it.
    override func collectionView(
        _ collectionView: UICollectionView,
        targetIndexPathForMoveOfItemFromOriginalIndexPath originalIndexPath: IndexPath,
        atCurrentIndexPath currentIndexPath: IndexPath,
        toProposedIndexPath proposedIndexPath: IndexPath
    ) -> IndexPath {
        guard let order = editOrder, let from = dataSource?.sectionIdentifier(for: originalIndexPath.section),
              let to = dataSource?.sectionIdentifier(for: proposedIndexPath.section), order.moves(from), order.moves(to) else {
            let target = super.collectionView(
                collectionView, targetIndexPathForMoveOfItemFromOriginalIndexPath: originalIndexPath,
                atCurrentIndexPath: currentIndexPath, toProposedIndexPath: proposedIndexPath
            )
            dropTarget = nil
            return target
        }
        // The heading of the section it would land in shows it.
        dropTarget = to
        return proposedIndexPath
    }

    /// Under a switcher's band the band holds the surface's controls (`updateSwitcher`).
    override func holdsControlsInList() -> Bool {
        !switcherInBand
    }
}
