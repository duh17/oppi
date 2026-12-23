import UIKit

/// One item of a server's place, drawn the best way the server can offer of those this app has
/// (`PlaceItemPage`): the file viewer, a page of rows, or the server's own web page; else a message
/// saying where it opens. The item may change, and change which of these it is, while it is open:
/// the screen follows, and only an item that is gone leaves it.
final class ServerItemViewController: UIViewController, PinnedServerRouting {
    private let root: AppRootEnvironment
    private let place: ServerPlaceNavTarget
    private let itemId: String
    private lazy var reading = PlaceReading<PlaceItemPage>(in: place, root: root, gone: ServerPlaceWords.thingGone) { [itemId] in
        ScreenWatch(entry: ServerPlaces.itemEntry, page: itemId, draws: PlaceItemPage.draws, connection: $0)
    }
    private var isOnScreen = false
    /// The connection `content` was made with.
    private weak var drawnOn: ServerConnection?
    /// What a line over the item says, and a tap on it answers.
    private enum Notice: Equatable {
        /// Why the item may be out of date.
        case old(PlaceNotice)
        /// The viewer holds the next version back.
        case newer
    }
    private var notice: (says: Notice, theme: ThemeID, view: LargeFileNoteView)?
    /// What draws the item: `FileViewerViewController`, `PluginScreenViewController`, `WebPageViewController`,
    /// or the lock's cover; none while the screen says something itself.
    private(set) var content: UIViewController?

    init(item: PlaceItem, in place: ServerPlaceNavTarget, root: AppRootEnvironment) {
        self.place = place
        self.root = root
        self.itemId = item.id
        super.init(nibName: nil, bundle: nil)
        traitOverrides.appRootEnvironment = root
        navigationItem.largeTitleDisplayMode = .never
        title = item.title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The web page and the page of rows write their bar into this screen's.
    var hostSwitcherItem: UIBarButtonItem? { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "serverItem.\(itemId)"
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setToolbarHidden(true, animated: animated)
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        isOnScreen = true
        setNeedsUpdateProperties()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isOnScreen = false
        reading.pause()
    }

    override func updateProperties() {
        super.updateProperties()
        view.backgroundColor = root.themeStore.backgroundColor
        if isOnScreen { show() }
        (content as? FileViewerViewController)?.bar.apply(to: navigationItem)
    }

    private func show() {
        var notice: PlaceNotice?
        switch reading.read() {
        case .locked:
            if !(content is ScopedLockCoverViewController) {
                show(ScopedLockCoverViewController(target: place.lockTarget, title: title ?? ""))
            }
        case .says(let state, _):
            say(state)
        case .page(let page, let connection, let said):
            notice = said
            if connection !== drawnOn { show(nil) }
            drawnOn = connection
            title = page.title
            draw(page, connection: connection)
        }
        let holdsNext = (content as? FileViewerViewController)?.nextVersion == .held
        showNotice(content == nil ? nil : holdsNext ? .newer : notice.map(Notice.old))
    }

    // MARK: Notice

    private func showNotice(_ next: Notice?) {
        let theme = root.themeStore.activeThemeID
        if let notice, notice.says == next, notice.theme == theme { return }
        notice?.view.removeFromSuperview()
        notice = next.map { says in
            let message = switch says {
            case .old(let notice): notice.text(retry: String(localized: "Tap to retry."))
            case .newer: String(localized: "Newer version. Tap to show.")
            }
            let note = LargeFileNoteView(
                message: message, action: nil, identifier: "serverItem.notice", palette: theme.palette
            ) { [weak self] in self?.answer(says) }
            note.accessibilityTraits = .button
            note.pin(to: view)
            return (says, theme, note)
        }
    }

    private func answer(_ notice: Notice) {
        switch notice {
        case .newer: (content as? FileViewerViewController)?.showNextVersion()
        case .old(.unpaired(let server)): PairAgainFlow.present(for: server, root: root)
        case .old: Task { [reading] in await reading.retry() }
        }
    }

    // MARK: Content

    /// Hands the item to what already draws it, or puts what draws it now in its place.
    private func draw(_ page: PlaceItemPage, connection: ServerConnection) {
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

    private func say(_ state: LoadState) {
        show(nil)
        contentUnavailableConfiguration = UIContentUnavailableConfiguration.loadState(
            state, palette: root.themeStore.activeThemeID.palette, background: root.themeStore.backgroundColor
        )
    }

    private func show(_ next: UIViewController?) {
        guard content != nil || next != nil else { return }
        if let content {
            (content as? WebPageViewController)?.close()
            content.willMove(toParent: nil)
            content.view.removeFromSuperview()
            content.removeFromParent()
            navigationItem.rightBarButtonItems = nil
            navigationItem.additionalOverflowItems = nil
        }
        content = next
        if let next {
            contentUnavailableConfiguration = nil
            addChild(next)
            next.view.frame = view.bounds
            next.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            // Under the notice.
            view.insertSubview(next.view, at: 0)
            next.didMove(toParent: self)
        }
        navigationItem.title = title
        navigationController?.updateNavigationBar(for: self, animated: false)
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

    /// A web page is signed in as this device: it ends as soon as the pairing, the experiment or the
    /// server goes, also while a screen above hides it.
    private func closeWhenRefused(_ web: WebPageViewController) {
        let isAllowed = withObservationTracking {
            web.connection.devicePairing != .rejected && web.connection.offersPlaces(settings: root.settings)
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
