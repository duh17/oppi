import UIKit

/// One item of a server's place, drawn the best way the server can offer of those this app has
/// (`PlaceItemPage`): the file viewer, a page of rows, or the item's own page on the server; else a message
/// saying where it opens. The item may change, and change which of these it is, while it is open:
/// the screen follows, and only an item that is gone leaves it. The item's own page may go to another item of
/// the same place: that one is then what is open here, for the watch, the locks, pins and a relaunch.
final class ServerItemViewController: PlaceScreenController<PlaceItemPage>, PinnedServerRouting {
    private(set) var itemId: String
    /// Where the item lives. For one opened by its id alone it is asked before anything of the item is.
    private let home: ThingHomeReading
    /// The place whose list it was opened from; nil for one opened by its id.
    private let listedIn: ServerPlaceNavTarget?
    private lazy var pinItem = UIBarButtonItem(primaryAction: UIAction { [weak self] _ in self?.pin?.run() })
    private var pin: PinMenu.Toggle?
    /// What the item's page says of pins.
    private(set) var isPinnable = true
    /// The lock `hideNameWhenLocked` follows.
    private var followedLock: ScopedLockTarget?

    /// Whether the server can send this thing to a chat, once it said so (`askWhetherItSends`).
    var sends: (id: String, isIt: Bool?)?
    var sending: Task<Void, Never>?
    lazy var sendAction = makeSendAction()
    /// On a phone, the chat the page was opened from, and whether its agent has worked since.
    var chatLine: ThingChatLine?
    var chatHasWorked = false

    init(itemId: String, title: String, in place: ServerPlaceNavTarget, root: AppRootEnvironment) {
        self.itemId = itemId
        listedIn = place
        home = ThingHomeReading(itemId, on: place.serverId, listedIn: place, root: root)
        super.init(in: place, root: root, gone: ServerPlaceWords.thingGone) {
            Self.watch(itemId, on: $0)
        }
        self.title = title
    }

    /// The thing `id` of `serverId`, by its link (`oppi://thing/<id>`). It has no name until its server
    /// said where it lives, and the lock there allows.
    init(thing id: String, on serverId: String, root: AppRootEnvironment) {
        itemId = id
        listedIn = nil
        home = ThingHomeReading(id, on: serverId, root: root)
        super.init(
            in: ServerPlaceNavTarget(serverId: serverId, placeId: "", ownLock: .unknownHome(serverId: serverId)),
            root: root, gone: ServerPlaceWords.thingNotThere
        ) {
            Self.watch(id, on: $0)
        }
        title = ServerPlaceWords.thing
    }

    private static func watch(_ id: String, on connection: ServerConnection) -> ScreenWatch<PlaceItemPage> {
        ScreenWatch(entry: ServerPlaces.itemEntry, page: id, draws: { _ in PlaceItemPage.draws }, connection: connection)
    }

    override func placeUnknown() -> (state: LoadState, isGone: Bool)? {
        switch home.read() {
        case .says(let state, let isGone): return (state, isGone)
        case .at(let place):
            if reading.place != place { reading.place = place }
            return nil
        }
    }

    /// The list it was opened from says its name; any other lock hides that.
    private var hidesName: Bool { listedIn != place }

    override var coverTitle: String { hidesName ? ServerPlaceWords.thing : super.coverTitle }

    /// The name goes with the page: behind a lock the bar and the pane's title would still say it.
    override func pageWent() {
        showPin(nil)
        // Send to Chat of one that nothing here draws; what draws one takes its own along.
        if content == nil, navigationItem.rightBarButtonItem != nil { navigationItem.rightBarButtonItem = nil }
        if hidesName, title != ServerPlaceWords.thing { title = ServerPlaceWords.thing }
    }

    /// Follows the lock from the moment the name shows. A screen pushed above this one takes it out of the
    /// window and its property passes stop, while the Back menu still says its title.
    private func hideNameWhenLocked() {
        guard hidesName else { return }
        let lock = place.lockTarget
        followedLock = lock
        let isLocked = withObservationTracking {
            ScopedLockService.shared.isLocked(lock)
        } onChange: { [weak self] in
            // Before the change lands; read again on the next turn.
            Task { @MainActor in
                guard let self, self.followedLock == lock else { return }
                self.hideNameWhenLocked()
            }
        }
        guard isLocked else { return }
        pageWent()
        navigationItem.title = title
    }

    /// The web page and the page of rows write their bar into this screen's.
    var hostSwitcherItem: UIBarButtonItem? { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "serverItem.\(itemId)"
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        home.askAgain()
        navigationController?.setToolbarHidden(true, animated: animated)
    }

    override func updateProperties() {
        super.updateProperties()
        (content as? FileViewerViewController)?.bar.apply(to: navigationItem)
        chatTab?.pageMayHaveChanged()
        showChatLine()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layChatLine()
    }

    /// The viewer holds the next version back.
    override var ownLine: (says: String, tap: () -> Void)? {
        guard let viewer = content as? FileViewerViewController, viewer.nextVersion == .held else { return nil }
        return (String(localized: "Newer version. Tap to show."), { [weak viewer] in viewer?.showNextVersion() })
    }

    /// The item's own page is never a saved one: it is live, says itself that it is offline, or doesn't open.
    override func says(_ notice: PlaceNotice) -> Bool {
        if case .saved = notice { !(content is WebPageViewController) } else { true }
    }

    /// Hands the item to what already draws it, or puts what draws it now in its place.
    override func draw(_ page: PlaceItemPage, connection: ServerConnection) {
        askWhetherItSends(connection)
        defer { offerSending() }
        let web = (content as? WebPageViewController).flatMap { keeps($0, for: page.step) ? $0 : nil }
        title = web?.shownTitle ?? page.title
        web?.title = title
        defer { showPin(connection) }
        if !reading.isBetweenPages { readPinnable(page) }
        if followedLock != place.lockTarget { hideNameWhenLocked() }
        if let web, connection.devicePairing != .rejected { return web.resume() }
        switch (page.step, content) {
        case let (.file(name, rev, bytes), viewer as FileViewerViewController)
            where (viewer.currentFilePath as NSString).pathExtension == (name as NSString).pathExtension:
            viewer.update(source: .item(id: itemId, rev: rev, path: page.documentPath), fileName: name, title: page.title, fileSize: bytes)
        case let (.file(name, rev, bytes), _):
            let viewer = FileViewerViewController(
                configuration: .init(
                    workspaceId: place.placeId, serverId: place.serverId, filePath: name, fileName: name, title: page.title,
                    source: .item(id: itemId, rev: rev, path: page.documentPath), fileSize: bytes,
                    reviewCommentSelectionScope: readerCommentScope(path: page.documentPath)
                ),
                services: readerServices(connection)
            )
            viewer.onNextVersionChange = { [weak self] in self?.setNeedsUpdateProperties() }
            show(viewer)
        case let (.page(rows), screen as PluginScreenViewController):
            (screen.locks.about, screen.locks.place) = (place.ownLock, place.placeId)
            screen.show(rows)
        case let (.page(rows), _):
            let screen = PluginScreenViewController(
                entry: ServerPlaces.itemEntry, page: itemId, title: page.title, root: root, connection: connection, given: rows
            )
            (screen.locks.about, screen.locks.place) = (place.ownLock, place.placeId)
            show(screen)
        case (.dressed, _) where connection.devicePairing == .rejected:
            // The page is signed in as this device.
            say(UnpairedServerState.loadState(connection: connection, root: root) ?? .serverUnavailable)
        case let (.dressed(address), _):
            // The last thing shown, also when a lock closed before that one's own watch answered.
            let web = WebPageViewController(title: page.title, address: address.at(itemId), connection: connection, root: root) { [home] in
                await home.clear($0)
            }
            web.onMove = { [weak self, weak web] in if let web { self?.follow(web) } }
            web.commentTarget = { [weak self] in self?.commentTarget }
            show(web)
            closeWhenRefused(web)
        case let (.elsewhere(message), _):
            say(.empty(
                title: String(localized: "Can\u{2019}t Be Shown Here"),
                systemImage: IconRole.statusInfo.appleName,
                message: message ?? String(localized: "Open it on your computer, or update Oppi.")
            ))
        }
    }

    /// Whether `web` goes on showing an item that `step` draws. Each place has a web view of its own, and one
    /// that went to an item the app has a better way for stays the page: the person is on their way in it.
    private func keeps(_ web: WebPageViewController, for step: PlaceItemPage.Step) -> Bool {
        switch step {
        case .dressed(let address): address.isSamePlace(as: web.address)
        case .file, .page: web.thing != web.address.thing
        case .elsewhere: false
        }
    }

    /// The page says another title, or shows another item: that is what is open here now.
    private func follow(_ web: WebPageViewController) {
        // Behind a lock nothing of it is said; a screen above may keep this one's own pass from having seen it.
        guard web === content, !ScopedLockService.shared.isLocked(place.lockTarget) else { return }
        if let name = web.shownTitle {
            title = name
            web.title = name
            navigationItem.title = name
        }
        PaneHostController.containing(self)?.view.setNeedsLayout()
        guard web.thing != itemId else { return }
        itemId = web.thing
        view.accessibilityIdentifier = "serverItem.\(itemId)"
        home.follow(to: itemId)
        // Until its own page says otherwise.
        isPinnable = true
        showPin(web.connection)
        askWhetherItSends(web.connection)
        offerSending()
        reading.follow { [itemId] in Self.watch(itemId, on: $0) }
        (navigationController as? ShellNavigationController)?
            .follow(self, to: PaneStackEntry(serverId: place.serverId, route: .thing(itemId)))
        setNeedsUpdateProperties()
    }

    /// Pin or Unpin in the bar, where the server pins things. A text's reader, whose own bar stands in for
    /// this one, has it in its … menu.
    private func showPin(_ connection: ServerConnection?) {
        pin = connection.flatMap { connection in
            let route = PaneRoute.thing(itemId)
            guard isPinnable, connection.takesPin(route), let api = connection.apiClient else { return nil }
            return PinMenu.toggle(
                route: route, identifiers: ("serverItem.pin", "serverItem.unpin"), pins: connection.pins, api: api, view: view
            )
        }
        guard let pin else {
            if navigationItem.pinnedTrailingGroup != nil { navigationItem.pinnedTrailingGroup = nil }
            return
        }
        pinItem.title = pin.title
        pinItem.image = UIImage(systemName: pin.symbol)
        pinItem.accessibilityIdentifier = pin.identifier
        guard navigationItem.pinnedTrailingGroup == nil else { return }
        navigationItem.pinnedTrailingGroup = UIBarButtonItemGroup(barButtonItems: [pinItem], representativeItem: nil)
    }

    private func readPinnable(_ page: PlaceItemPage) {
        guard isPinnable != page.isPinnable else { return }
        isPinnable = page.isPinnable
        content?.setNeedsUpdateProperties()
    }

    private func readerServices(_ connection: ServerConnection) -> FileViewerViewController.Services {
        var services = FileViewerViewController.Services(connection: connection)
        services.pins = { [weak self, pins = services.pins] in self?.isPinnable == false ? nil : pins($0) }
        return services
    }

    override func willRemove(_ content: UIViewController) {
        (content as? WebPageViewController)?.close()
        navigationItem.rightBarButtonItems = nil
        navigationItem.additionalOverflowItems = nil
    }

    /// A web page ends with its screen; a rotation moves the screen between stacks, so it is out for
    /// good only a turn later.
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        guard parent == nil else { return }
        Task { [weak self] in
            guard let self, self.parent == nil else { return }
            (content as? WebPageViewController)?.close()
        }
    }

    /// A web page is signed in as this device: it ends as soon as the pairing, the capability or the
    /// server goes, also while a screen above hides it.
    private func closeWhenRefused(_ web: WebPageViewController) {
        let isAllowed = withObservationTracking {
            web.connection.devicePairing != .rejected && web.connection.offersPlaces
                && PaneEntries.connection(place.serverId, root.coordinator) === web.connection
        } onChange: { [weak self, weak web] in
            // Before the change lands; read again on the next turn.
            Task { @MainActor in
                guard let self, let web, web === self.content else { return }
                self.closeWhenRefused(web)
            }
        }
        if !isAllowed { web.close() }
    }
}
