import UIKit

/// One item of a server's place, drawn the best way the server can offer of those this app has
/// (`PlaceItemPage`): the file viewer, a page of rows, or the server's own web page; else a message
/// saying where it opens. The item may change, and change which of these it is, while it is open:
/// the screen follows, and only an item that is gone leaves it.
final class ServerItemViewController: PlaceScreenController<PlaceItemPage>, PinnedServerRouting {
    private let itemId: String
    /// Where the item lives, for one opened by its id alone: asked before anything of the item is.
    private let home: ThingHomeReading?
    /// The lock `hideNameWhenLocked` follows.
    private var followedLock: ScopedLockTarget?

    init(itemId: String, title: String, in place: ServerPlaceNavTarget, root: AppRootEnvironment) {
        self.itemId = itemId
        home = nil
        super.init(in: place, root: root, gone: ServerPlaceWords.thingGone) {
            ScreenWatch(entry: ServerPlaces.itemEntry, page: itemId, draws: { _ in PlaceItemPage.draws }, connection: $0)
        }
        self.title = title
    }

    /// The thing `id` of `serverId`, by its link (`oppi://thing/<id>`). It has no name until its server
    /// said where it lives, and the lock there allows.
    init(thing id: String, on serverId: String, root: AppRootEnvironment) {
        itemId = id
        home = ThingHomeReading(id, on: serverId, root: root)
        super.init(
            in: ServerPlaceNavTarget(serverId: serverId, placeId: "", ownLock: .unknownHome(serverId: serverId)),
            root: root, gone: ServerPlaceWords.thingNotThere
        ) {
            ScreenWatch(entry: ServerPlaces.itemEntry, page: id, draws: { _ in PlaceItemPage.draws }, connection: $0)
        }
        title = ServerPlaceWords.thing
    }

    override func placeUnknown() -> (state: LoadState, isGone: Bool)? {
        guard let home else { return nil }
        switch home.read() {
        case .says(let state, let isGone): return (state, isGone)
        case .at(let place):
            if reading.place != place { reading.place = place }
            return nil
        }
    }

    override var coverTitle: String { home == nil ? super.coverTitle : ServerPlaceWords.thing }

    /// The name goes with the page: behind a lock the bar and the pane's title would still say it.
    override func pageWent() {
        if home != nil, title != ServerPlaceWords.thing { title = ServerPlaceWords.thing }
    }

    /// Follows the lock from the moment the name shows. A screen pushed above this one takes it out of the
    /// window and its property passes stop, while the Back menu still says its title.
    private func hideNameWhenLocked() {
        guard home != nil else { return }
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
        home?.askAgain()
        navigationController?.setToolbarHidden(true, animated: animated)
    }

    override func updateProperties() {
        super.updateProperties()
        (content as? FileViewerViewController)?.bar.apply(to: navigationItem)
    }

    /// The viewer holds the next version back.
    override var ownLine: (says: String, tap: () -> Void)? {
        guard let viewer = content as? FileViewerViewController, viewer.nextVersion == .held else { return nil }
        return (String(localized: "Newer version. Tap to show."), { [weak viewer] in viewer?.showNextVersion() })
    }

    /// Hands the item to what already draws it, or puts what draws it now in its place.
    override func draw(_ page: PlaceItemPage, connection: ServerConnection) {
        title = page.title
        if followedLock != place.lockTarget { hideNameWhenLocked() }
        switch (page.step, content) {
        case let (.file(name, rev, bytes), viewer as FileViewerViewController)
            where (viewer.currentFilePath as NSString).pathExtension == (name as NSString).pathExtension:
            viewer.update(source: .item(id: itemId, rev: rev), fileName: name, title: page.title, fileSize: bytes)
        case let (.file(name, rev, bytes), _):
            let viewer = FileViewerViewController(
                configuration: .init(
                    workspaceId: place.placeId, serverId: place.serverId, filePath: name, fileName: name, title: page.title,
                    source: .item(id: itemId, rev: rev), fileSize: bytes
                ),
                services: .init(connection: connection)
            )
            viewer.onNextVersionChange = { [weak self] in self?.setNeedsUpdateProperties() }
            show(viewer)
        case let (.page(rows), screen as PluginScreenViewController):
            screen.show(rows)
        case let (.page(rows), _):
            show(PluginScreenViewController(
                entry: ServerPlaces.itemEntry, page: itemId, title: page.title, root: root, connection: connection, given: rows
            ))
        case (.web, _) where connection.devicePairing == .rejected:
            // The page is signed in as this device.
            say(UnpairedServerState.loadState(connection: connection, root: root) ?? .serverUnavailable)
        case let (.web(path), web as WebPageViewController) where web.path == path:
            web.title = page.title
        case let (.web(path), _):
            let web = WebPageViewController(title: page.title, path: path, connection: connection, root: root)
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
