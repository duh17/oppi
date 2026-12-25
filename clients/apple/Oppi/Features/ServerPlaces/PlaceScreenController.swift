import UIKit

/// A screen inside a place of a server's tree, drawn by a screen of its own (`content`) from the page it
/// watches (`PlaceReading`): the place's own page, or one of its items. With no page it says why; over one
/// that may be out of date it says so, in a line that asks again.
class PlaceScreenController<Value: Decodable & Equatable>: UIViewController {
    let root: AppRootEnvironment
    var place: ServerPlaceNavTarget { reading.place }
    let reading: PlaceReading<Value>
    /// What draws the page, or the lock's cover; none while the screen says something itself.
    private(set) var content: UIViewController?
    private(set) var isOnScreen = false
    /// The lock the cover, when it is what shows, asks for.
    private var coveredBy: ScopedLockTarget?
    /// The connection `content` was made with.
    private weak var drawnOn: ServerConnection?
    private var line: (says: String, theme: ThemeID, view: LargeFileNoteView)?

    /// `gone`: what the person reads once the server has no such page. `since`: the first version of
    /// `capabilities.places` that answers it.
    init(
        in place: ServerPlaceNavTarget, root: AppRootEnvironment, gone: String, since: Int = 1,
        watch: @escaping (ServerConnection) -> ScreenWatch<Value>
    ) {
        self.root = root
        reading = PlaceReading(in: place, root: root, gone: gone, since: since, watch: watch)
        super.init(nibName: nil, bundle: nil)
        traitOverrides.appRootEnvironment = root
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.backButtonDisplayMode = .minimal
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: For the screen of one kind of page

    /// Hands `page` to what draws it now, or shows what does.
    func draw(_ page: Value, connection: ServerConnection) {}
    /// What to say while the screen does not know which place it is in, so not whose lock holds it, and
    /// asks for no page; `isGone` as `PlaceReading.Shown` has it. Nil: `place` is where it is.
    func placeUnknown() -> (state: LoadState, isGone: Bool)? { nil }
    /// What the lock's cover names.
    var coverTitle: String { title ?? "" }
    /// There is no page to draw now.
    func pageWent() {}
    /// `content` is about to be replaced or taken away.
    func willRemove(_ content: UIViewController) {}
    /// A line of the page's own, ahead of one that says it may be old, and what a tap on it does.
    var ownLine: (says: String, tap: () -> Void)? { nil }

    /// Whether the screen's line says `notice`; not where what draws the page says it itself.
    func says(_ notice: PlaceNotice) -> Bool { true }

    // MARK: Lifecycle

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        isOnScreen = true
        setNeedsUpdateProperties()
        updatePropertiesIfNeeded()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isOnScreen = false
        reading.pause()
    }

    /// What draws the page ends above the line, so its last row scrolls clear of it.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let covered = line.map { view.bounds.maxY - view.safeAreaInsets.bottom - $0.view.frame.minY } ?? 0
        if let content, content.additionalSafeAreaInsets.bottom != covered { content.additionalSafeAreaInsets.bottom = covered }
    }

    override func updateProperties() {
        super.updateProperties()
        view.backgroundColor = root.themeStore.backgroundColor
        guard isOnScreen else { return }
        if let (state, isGone) = placeUnknown() {
            reading.pause()
            pageWent()
            say(state, offersWayBack: isGone)
            return show(line: nil)
        }
        var old: PlaceNotice?
        switch reading.read() {
        case .locked:
            pageWent()
            // A thing that moved under another lock is behind that one.
            if !(content is ScopedLockCoverViewController) || coveredBy != place.lockTarget {
                coveredBy = place.lockTarget
                show(ScopedLockCoverViewController(target: place.lockTarget, title: coverTitle))
            }
        case .says(let state, let isGone):
            pageWent()
            say(state, offersWayBack: isGone)
        case .page(let page, let connection, let notice):
            old = notice
            if connection !== drawnOn { show(nil) }
            drawnOn = connection
            draw(page, connection: connection)
        }
        if let notice = old, !says(notice) { old = nil }
        show(line: content == nil ? nil : ownLine ?? old.map { notice in
            (notice.text(retry: String(localized: "Tap to retry.")), { [weak self] in self?.answer(notice) })
        })
    }

    private func answer(_ notice: PlaceNotice) {
        if case .unpaired(let server) = notice { return PairAgainFlow.present(for: server, root: root) }
        Task { [reading] in await reading.retry() }
    }

    // MARK: Content

    private func show(line next: (says: String, tap: () -> Void)?) {
        let theme = root.themeStore.activeThemeID
        if line?.says == next?.says, line?.theme == theme { return }
        line?.view.removeFromSuperview()
        line = next.map { next in
            let note = LargeFileNoteView(message: next.says, action: nil, identifier: "serverPlace.notice", palette: theme.palette, onAction: next.tap)
            note.accessibilityTraits = .button
            note.pin(to: view)
            return (next.says, theme, note)
        }
        view.setNeedsLayout()
    }

    func say(_ state: LoadState, offersWayBack: Bool = false) {
        show(nil)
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
            root.navigation.open(.place(.allSessions))
        } else {
            Router.finish(self)
        }
    }

    func show(_ next: UIViewController?) {
        guard content != nil || next != nil else { return }
        if let content {
            willRemove(content)
            content.willMove(toParent: nil)
            content.view.removeFromSuperview()
            content.removeFromParent()
        }
        content = next
        if let next {
            contentUnavailableConfiguration = nil
            addChild(next)
            next.view.frame = view.bounds
            next.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            // Under the line.
            view.insertSubview(next.view, at: 0)
            next.didMove(toParent: self)
        }
        navigationItem.title = title
        navigationController?.updateNavigationBar(for: self, animated: false)
    }
}
