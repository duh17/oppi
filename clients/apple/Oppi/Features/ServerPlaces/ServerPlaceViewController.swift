import UIKit

/// One place of a server's tree: the server's page of what it holds, drawn from its rows
/// (`PluginScreenViewController`), under a title that leads up the tree and a search of its sessions, and over a
/// Message bar that starts a session here.
final class ServerPlaceViewController: PlaceScreenController<PluginScreenPage> {
    private var columnWidth: CGFloat = 0 { didSet { if columnWidth != oldValue { setNeedsUpdateProperties() } } }
    private lazy var bottomBar = SessionListBottomBar(
        root: root,
        onStart: { [weak self] in self?.startQuickSession(dictate: false) },
        onDictate: { [weak self] in self?.startQuickSession(dictate: true) },
        onNowPlaying: { [weak self] in
            guard let self, let player = PaneEntries.connection(place.serverId, root.coordinator)?.audioPlayer else { return }
            InAppNowPlayingChrome.presentPlayer(player, from: self)
        }
    )
    private let titleButton = WorkspaceTitleButton()
    private weak var gitPanel: GitPanelViewController?
    private var sessionSearch: PlaceSessionSearch?
    private var hasAppeared = false
    /// What the bars were last built from.
    private var bars: [Bool]?
    /// The way up shows projects' pictures, which may arrive after it is drawn.
    nonisolated(unsafe) private var iconLoadObserver: NSObjectProtocol?

    init(target: ServerPlaceNavTarget, root: AppRootEnvironment) {
        super.init(in: target, root: root, gone: ServerPlaceWords.projectGone, since: ServerPlaces.placeEntryVersion) {
            ScreenWatch(entry: ServerPlaces.placeEntry, page: target.placeId, draws: { $0.placeDraws }, connection: $0)
        }
    }

    deinit {
        if let iconLoadObserver { NotificationCenter.default.removeObserver(iconLoadObserver) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "serverPlace.\(place.placeId)"
        SessionListBarItems.updatesWithVerticalBarEdge(self)
        iconLoadObserver = NotificationCenter.default.addObserver(
            forName: .oppiEntityIconDidLoad, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.setNeedsUpdateProperties() }
        }
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        navigationController?.setToolbarHidden(toolbarItems?.isEmpty ?? true, animated: animated)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        sessionSearch?.pageAppeared()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        hasAppeared = false
        sessionSearch?.pageLeft()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if hasAppeared { sessionSearch?.settleBar() }
        sessionSearch?.setBottomInset(content?.additionalSafeAreaInsets.bottom ?? 0)
        columnWidth = view.bounds.width - view.safeAreaInsets.left - view.safeAreaInsets.right
    }

    override func updateProperties() {
        super.updateProperties()
        // A page that opens locked is not read: the tree has its name.
        if title == nil { title = reading.tree?.value?[place.placeId]?.title }
        if let cover = content as? ScopedLockCoverViewController {
            let name = title ?? String(localized: "Project")
            cover.coverTitle = name
            showTitle(name, above: [], menu: [])
        } else if bars == nil {
            navigationItem.titleView = nil
        }
    }

    override func draw(_ page: PluginScreenPage, connection: ServerConnection) {
        title = page.title
        let screen: PluginScreenViewController
        if let shown = content as? PluginScreenViewController {
            screen = shown
            screen.show(page)
        } else {
            screen = PluginScreenViewController(
                entry: ServerPlaces.placeEntry, page: place.placeId, title: page.title, root: root, connection: connection,
                given: page, refresh: { [reading] in await reading.retry() }
            )
            screen.locks.place = place.placeId
            show(screen)
        }
        if sessionSearch?.screen !== screen {
            sessionSearch?.end()
            sessionSearch = PlaceSessionSearch(on: self, over: screen, root: root, connection: connection)
        }
        showTitle(page.title, connection)
        showBars(connection)
    }

    override func pageWent() {
        sessionSearch?.end()
        sessionSearch = nil
        guard bars != nil else { return }
        bars = nil
        navigationItem.trailingItemGroups = []
        setToolbar([])
    }

    // MARK: Bars

    /// The name, over the places it is inside; a tap on it goes up to one of them, chooses the project's
    /// icon, opens a terminal in its folder, shows the model providers in effect here, or locks it.
    private func showTitle(_ name: String, _ connection: ServerConnection) {
        let above = reading.tree?.value?.ancestors(of: place.placeId) ?? []
        var own: [UIMenuElement] = []
        let places: [UIMenuElement] = above.reversed().map { up in
            UIAction(
                title: up.title, image: ServerPlaceRows.image(up.icon, symbol: up.symbol, assets: connection.iconAssetCache)
            ) { [weak self] _ in
                guard let self else { return }
                root.navigation.open(.place(.utility(.serverPlace(.init(serverId: place.serverId, placeId: up.id)))))
            }
        }
        if ProjectIcons.offersChoice(of: place.placeId, on: connection) {
            let choose = UIAction(title: ProjectIcons.choiceTitle, image: .icon(ProjectIcons.choiceIcon)) { [weak self] _ in
                guard let self else { return }
                IconPickerViewController.chooseIcon(ofProject: place, from: self, root: root)
            }
            choose.accessibilityIdentifier = "serverPlace.icon"
            own.append(choose)
        }
        // As a chat of the project offers it (`ChatViewController.hasUsableTerminalFolder`).
        if let workspace = connection.workspaceStore.workspaces.first(where: { $0.id == place.placeId }),
           SSHTerminalFolderAvailability.offers(workspace: workspace, connection: connection) {
            let terminal = UIAction(
                title: ChatTopBarAction.terminal.label, image: ChatTopBarAction.terminal.image(textStyle: nil)
            ) { [weak self] _ in self?.openTerminal() }
            terminal.accessibilityIdentifier = "serverPlace.terminal"
            own.append(terminal)
        }
        if connection.signsProviderSignIn {
            let destination = HostSwitcherDestination.modelProviders
            let providers = UIAction(title: destination.title, image: UIImage(systemName: destination.systemImage)) { [weak self] _ in
                guard let self else { return }
                root.navigation.open(.page(.modelProviders(ModelProvidersNavTarget(serverId: place.serverId, placeId: place.placeId))))
            }
            providers.accessibilityIdentifier = "serverPlace.providers"
            own.append(providers)
        }
        showTitle(name, above: above, menu: own.isEmpty ? places : [UIMenu(options: .displayInline, children: places)] + own)
    }

    /// `menu` over the lock's items; behind the cover those alone.
    private func showTitle(_ name: String, above: [PlaceTree.Node], menu: [UIMenuElement]) {
        let lock = ScopedLockService.shared.badge(place.lockTarget)
        titleButton.configure(
            name: name, worktreeName: above.map(\.title).joined(separator: " › "), lockSymbol: lock.symbolName,
            showsChevron: true, palette: root.themeStore.activeThemeID.palette
        )
        let tree = PaneEntries.connection(place.serverId, root.coordinator)?.heldPlaceTree?.value
        let lockItems = ProjectLock.items(place, tree: tree, server: root.coordinator.serverStore.server(for: place.serverId)?.name).map(\.element)
        titleButton.menu = UIMenu(children: [
            UIMenu(options: .displayInline, children: menu), UIMenu(options: .displayInline, children: lockItems),
        ])
        titleButton.accessibilityLabel = above.isEmpty
            ? name : String(localized: "\(name), inside \(above.map(\.title).joined(separator: ", "))")
        titleButton.accessibilityValue = lock.accessibilityWord
        titleButton.accessibilityIdentifier = "serverPlace.title"
        navigationItem.titleView = titleButton
    }

    private func showBars(_ connection: ServerConnection) {
        let hasPlayback = connection.audioPlayer.hasActivePlayback
        let toolbar = sessionSearch?.update(hasActivePlayback: hasPlayback)
            ?? InAppNowPlayingChrome.sessionListToolbar(hasActivePlayback: hasPlayback)
        let showsDictation = SessionInboxComposeChrome.showsDictationShortcut(hasActivePlayback: hasPlayback)
            && !root.liveVoiceCalls.ownsMicrophone
        let showsFiles = connection.offersFiles
        let showsGit = connection.offersGit
        let joinsRail = SessionListBarItems.joinsRail(traitCollection)
        if !joinsRail {
            bottomBar.update(
                showsDictation: showsDictation, hasActivePlayback: hasPlayback, toolbar: toolbar, player: connection.audioPlayer,
                columnWidth: columnWidth, trailingReserve: showsFiles ? 56 : 0, placeholder: String(localized: "New session here")
            )
        }
        let next = [joinsRail, showsDictation, showsFiles, showsGit, toolbar.showsNowPlayingPill, toolbar.parksNowPlayingNextToCompose]
        guard next != bars else { return }
        bars = next
        let palette = root.themeStore.activeThemeID.palette
        let tint = SessionListBarItems.railTint(palette)
        let openFilesAction: () -> Void = { [weak self] in self?.openFiles() }
        let gitItem: UIBarButtonItem? = showsGit ? makeGitItem(tint: joinsRail ? tint : palette.ui.fg, joinsRail: joinsRail) : nil

        if joinsRail {
            var rail = [bottomBar.railCompose(showsDictation: showsDictation, tint: tint)]
            if let gitItem { rail.append(SessionListBarItems.railItem(gitItem, priority: .keep)) }
            if toolbar.showsNowPlayingPill { rail.append(bottomBar.railNowPlaying(tint: tint)) }
            navigationItem.trailingItemGroups = [UIBarButtonItemGroup(barButtonItems: rail, representativeItem: nil)]
            let bottom = showsFiles ? [SessionListBarItems.files(
                isEnabled: true,
                accessibilityLabel: String(localized: "Open project files"),
                railTitle: String(localized: "Files"),
                palette: palette,
                action: openFilesAction
            )] : []
            setToolbar(bottom)
        } else {
            navigationItem.trailingItemGroups = gitItem.map { [UIBarButtonItemGroup(barButtonItems: [$0], representativeItem: nil)] } ?? []
            setToolbar(bottomBar.items(
                showsNowPlaying: toolbar.showsNowPlayingPill,
                parksNowPlayingNextToCompose: toolbar.parksNowPlayingNextToCompose,
                files: showsFiles ? SessionListBarItems.files(
                    isEnabled: true,
                    accessibilityLabel: String(localized: "Open project files"),
                    railTitle: nil,
                    palette: palette,
                    action: openFilesAction
                ) : nil
            ))
        }
    }

    private func makeGitItem(tint: UIColor, joinsRail: Bool) -> UIBarButtonItem {
        let item = UIBarButtonItem(
            title: joinsRail ? String(localized: "Git") : nil,
            image: GitLogoImage.image(textStyle: .body),
            primaryAction: UIAction { [weak self] _ in self?.openGit() }
        )
        item.tintColor = tint
        item.accessibilityLabel = String(localized: "Git status")
        item.accessibilityIdentifier = "serverPlace.git"
        return item
    }

    private func setToolbar(_ items: [UIBarButtonItem]) {
        setToolbarItems(items, animated: false)
        guard navigationController?.topViewController === self else { return }
        navigationController?.setToolbarHidden(items.isEmpty, animated: false)
    }

    private func openFiles() {
        guard isFrontOfNavigationStack else { return }
        let target = FileBrowserNavTarget(serverId: place.serverId, workspaceId: place.placeId, path: "")
        root.navigation.open(.page(.fileBrowser(target)))
    }

    private func openTerminal() {
        guard let (workspace, host) = PaneEntries.workspace(
            place.placeId, serverId: place.serverId, coordinator: root.coordinator
        ) else { return }
        SSHTerminalFolderEntry.open(
            SSHTerminalFolderTarget(
                serverHost: host, folder: SSHTerminalFolderTarget.workspace(workspace) ?? "", label: workspace.name, lock: place.lockTarget
            ),
            from: self
        )
    }

    private func openGit() {
        guard gitPanel == nil, let connection = PaneEntries.connection(place.serverId, root.coordinator) else { return }
        let placeId = place.placeId
        let serverId = place.serverId
        let panel = GitPanelViewController(
            context: { [weak connection] in
                guard let connection else { return nil }
                return WorkspaceContextBarView.Context(
                    gitStatus: connection.gitStatusStore.status(workspaceId: placeId, worktreeId: nil),
                    isLoading: connection.gitStatusStore.isAwaitingStatus(workspaceId: placeId, worktreeId: nil),
                    workspaceId: placeId,
                    sessionId: nil,
                    worktreeId: nil,
                    serverId: serverId
                )
            },
            options: .init(
                pushChat: { [weak self] chat in
                    guard let self else { return }
                    if let gitPanel { Router.finish(gitPanel) }
                    Router.push(chat, from: self)
                }
            ),
            connection: connection,
            apiClient: connection.apiClient,
            navigation: root.navigation,
            lockTarget: place.lockTarget,
            onClose: { [weak self] in
                guard let gitPanel = self?.gitPanel else { return }
                Router.finish(gitPanel)
            }
        )
        gitPanel = panel
        Router.present(
            panel,
            presentation: .sheet.detents([.medium(), .large()], grabber: true, selected: .large).inNavigation(),
            from: self,
            theme: root.themeStore
        )
    }

    func startQuickSession(dictate: Bool) {
        guard isFrontOfNavigationStack else { return }
        root.navigation.presentQuickSession(
            QuickSessionStart(
                context: QuickSessionLaunchContext(serverId: place.serverId, workspaceId: place.placeId),
                mode: dictate ? .dictation : .message
            ),
            from: .workspaceBar
        )
    }
}
