import UIKit

/// The workspace list: the split shell's primary column and the compact
/// shell's drawer.
///
/// A scrolling `UICollectionView` list holds the places (All Sessions first,
/// then the built-in and plugin places by order), the Workspaces disclosure,
/// and the workspace rows. New Workspace and App Settings sit in a
/// second, non-scrolling list pinned below it. Everything reads
/// `SceneNavigation` and the stores in `updateProperties()`: the selection a row
/// paints is `SceneNavigation.currentPlace`, never the collection view's own. A store tick
/// reconfigures only the rows whose content changed.
///
/// Places, the disclosure, state rows, and the footer are native list
/// cells. The workspace row (`WorkspaceSidebarRowConfiguration`) draws the
/// runtime icon, lock badge, status counts, and git line.
///
/// The header row belongs to the sidebar, so the column shows no bar above it:
/// an empty bar left a band, a bar's height of nothing, between the status bar
/// and the header (`hidesNavigationBar`).
final class WorkspaceSidebarViewController: UIViewController, NavigationBarHiding {
    private let root: AppRootEnvironment
    private let onSelect: (() -> Void)?

    private var navigation: SceneNavigation { root.navigation }
    private var coordinator: ConnectionCoordinator { root.coordinator }

    /// The app icon's π heads the column in place of a written name, drawn
    /// on the sidebar itself with its elves at work, with the Edit Sidebar
    /// glyph at the row's trailing end. The icon and the glyph are the column's
    /// top row: nothing sits above them.
    private let appIconView = LivingPiMarkView()
    private let editButton = UIButton(configuration: .plain())
    private let list: UICollectionView
    private let footerList: FooterListView
    private let footerDivider = UIView()
    private let footerHeight: NSLayoutConstraint
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>?
    private var footerDataSource: UICollectionViewDiffableDataSource<Section, Item>?

    private var model = Model()
    private var appliedThemeID: ThemeID?
    private var lastDefaults: Defaults?
    private var isPresentingCreate = false
    /// The next snapshot animates: the user toggled the disclosure.
    private var animatesNextSnapshot = false
    nonisolated(unsafe) private var defaultsObserver: NSObjectProtocol?

    private enum Section: Hashable { case main }

    /// Fixed ids for everything but workspaces, which use the workspace id.
    private enum Item: Hashable {
        case place(NavigationPlace)
        case disclosure
        case workspace(String)
        case loading
        case unavailable
        case empty
        case stale
        /// The server refused this device's pairing: in place of `stale` and `unavailable`,
        /// whose Retry is refused again.
        case unpaired
        /// The server is waking (`ServerConnection.isWakingServer`): in place of `loading`,
        /// `stale` and `unavailable`, since the app retries on its own.
        case waking
        case noServer
        case newWorkspace
    }

    /// The device's sidebar choices: the Workspaces fold and the places'
    /// layout (Edit Sidebar).
    private struct Defaults: Equatable {
        var workspacesExpanded: Bool
        var placesLayout: WorkspaceSidebarLayout

        static func read() -> Self {
            let defaults = UserDefaults.standard
            return Self(
                workspacesExpanded: defaults.object(forKey: AppIdentifiers.workspaceSidebarExpandedKey) as? Bool
                    ?? WorkspaceSidebarDisclosurePolicy.defaultExpanded,
                placesLayout: WorkspaceSidebarPlaces.layoutPreference.layout(in: defaults)
            )
        }
    }

    private struct PlaceRow: Equatable {
        let item: WorkspaceSidebarPlace
        let isSelected: Bool
    }

    private struct WorkspaceRow: Equatable {
        let target: WorkspaceNavTarget
        let status: WorkspaceSidebarSessionStatus
        let gitSummary: WorkspaceSidebarGitSummary?
        let isSelected: Bool
        let lockBadge: ScopedLockState
    }

    /// Everything the cells draw, built in `updateProperties()`.
    private struct Model {
        var mainItems: [Item] = []
        var footerItems: [Item] = []
        var places: [NavigationPlace: PlaceRow] = [:]
        var workspaces: [String: WorkspaceRow] = [:]
        var workspacesExpanded = WorkspaceSidebarDisclosurePolicy.defaultExpanded
        var server: PairedServer?

        func contentDiffers(_ item: Item, from previous: Self) -> Bool {
            switch item {
            case .place(let place): places[place] != previous.places[place]
            case .workspace(let id): workspaces[id] != previous.workspaces[id]
            case .disclosure: workspacesExpanded != previous.workspacesExpanded
            default: false
            }
        }
    }

    init(root: AppRootEnvironment, onSelect: (() -> Void)? = nil) {
        self.root = root
        self.onSelect = onSelect
        list = UICollectionView(frame: .zero, collectionViewLayout: Self.listLayout(bottomInset: 12))
        footerList = FooterListView(frame: .zero, collectionViewLayout: Self.listLayout(topInset: 2, bottomInset: 8))
        footerHeight = footerList.heightAnchor.constraint(equalToConstant: 112)
        super.init(nibName: nil, bundle: nil)
        // Controllers presented from here find the root.
        traitOverrides.appRootEnvironment = root
    }

    /// The header row is the sidebar's own; no stack draws a bar over it.
    var hidesNavigationBar: Bool { true }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Lifecycle

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        // The split view wraps its primary column in a navigation controller;
        // the sidebar brings its own header row.
        navigationController?.updateNavigationBar(for: self, animated: false)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.updateNavigationBar(for: self, animated: false)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        appIconView.isAccessibilityElement = true
        appIconView.accessibilityLabel = InstalledAppIcon.displayName
        appIconView.accessibilityTraits = [.image, .header]
        appIconView.accessibilityIdentifier = "workspace.sidebar.appIcon"
        // The long press is the touch half of a quiet easter egg; the hint is how
        // VoiceOver (whose activation the mark answers the same way) hears of it.
        appIconView.accessibilityHint = String(localized: "Shows the living π's elves at work in 3D")
        appIconView.onOpenScene = { [weak self] in
            guard let self else { return }
            LivingPiSceneViewController.present(from: self)
        }
        appIconView.translatesAutoresizingMaskIntoConstraints = false

        // Sliders read as arranging the sidebar: not the gear App Settings
        // uses below, nor a pencil-and-square that reads as composing a new
        // session. Sized like the places' glyphs.
        editButton.configuration?.image = UIImage(systemName: "slider.horizontal.3")
        editButton.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .title3)
        editButton.configuration?.contentInsets = .zero
        editButton.accessibilityIdentifier = "workspace.sidebar.edit"
        editButton.accessibilityLabel = String(localized: "Edit Sidebar")
        editButton.accessibilityHint = String(localized: "Shows, hides, and orders the sidebar's places on this device")
        editButton.addAction(UIAction { [weak self] _ in self?.presentEditSidebar() }, for: .primaryActionTriggered)
        editButton.setContentHuggingPriority(.required, for: .horizontal)
        editButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        editButton.translatesAutoresizingMaskIntoConstraints = false

        list.backgroundColor = .clear
        list.allowsSelection = false
        list.accessibilityIdentifier = "workspace.sidebar.scroll"
        list.translatesAutoresizingMaskIntoConstraints = false
        footerList.backgroundColor = .clear
        footerList.allowsSelection = false
        footerList.isScrollEnabled = false
        footerList.translatesAutoresizingMaskIntoConstraints = false
        footerDivider.backgroundColor = .separator
        footerDivider.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(appIconView)
        view.addSubview(editButton)
        view.addSubview(list)
        view.addSubview(footerDivider)
        view.addSubview(footerList)
        let safeArea = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            appIconView.topAnchor.constraint(equalTo: safeArea.topAnchor, constant: 20),
            appIconView.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor, constant: 20),
            appIconView.widthAnchor.constraint(equalToConstant: Self.appIconSide),
            appIconView.heightAnchor.constraint(equalToConstant: Self.appIconSide),
            // A 44 pt square centred on the glyph; the glyph's trailing edge
            // sits about 20 pt in, mirroring the icon's leading inset.
            editButton.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor, constant: -8),
            editButton.centerYAnchor.constraint(equalTo: appIconView.centerYAnchor),
            editButton.leadingAnchor.constraint(greaterThanOrEqualTo: appIconView.trailingAnchor, constant: 8),
            editButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            editButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            list.topAnchor.constraint(equalTo: appIconView.bottomAnchor, constant: 12),
            list.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor),
            list.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),
            footerDivider.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor, constant: 16),
            footerDivider.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor, constant: -16),
            footerDivider.heightAnchor.constraint(equalToConstant: 1 / max(1, traitCollection.displayScale)),
            footerDivider.bottomAnchor.constraint(equalTo: footerList.topAnchor),
            footerList.leadingAnchor.constraint(equalTo: safeArea.leadingAnchor),
            footerList.trailingAnchor.constraint(equalTo: safeArea.trailingAnchor),
            footerList.bottomAnchor.constraint(equalTo: safeArea.bottomAnchor),
            footerHeight,
        ])
        footerList.onContentHeightChange = { [weak self] height in
            guard height > 0, self?.footerHeight.constant != height else { return }
            self?.footerHeight.constant = height
        }

        dataSource = makeDataSource(for: list)
        footerDataSource = makeDataSource(for: footerList)
        // Not "queue: .main" (rule 8's exception): any thread writes defaults, and a
        // main-queue observer would hold that writer until main runs it, which deadlocks
        // a main thread waiting on a queue that writes defaults. Hop with a Task instead.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.defaultsDidChange() }
        }
        setNeedsUpdateProperties()
    }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    override func updateProperties() {
        super.updateProperties()
        guard isViewLoaded else { return }
        let themeStore = root.themeStore
        overrideUserInterfaceStyle = themeStore.userInterfaceStyle
        let themeID = themeStore.activeThemeID
        let themeChanged = themeID != appliedThemeID
        if themeChanged {
            appliedThemeID = themeID
            view.backgroundColor = themeID.palette.ui.bg
            appIconView.inkColor = themeID.palette.ui.fg
            // Secondary, like the Workspaces header: a quiet control, not a link.
            editButton.tintColor = themeID.palette.ui.comment
        }
        let previous = model
        model = makeModel()
        apply(previous: previous, themeChanged: themeChanged)
    }

    /// The disclosure or the places' layout changed, here, in Edit Sidebar,
    /// or in another window. Posted on whichever thread wrote the default.
    private func defaultsDidChange() {
        let defaults = Defaults.read()
        guard defaults != lastDefaults else { return }
        // A place shown, hidden, or dragged in Edit Sidebar moves in view.
        if defaults.placesLayout != lastDefaults?.placesLayout { animatesNextSnapshot = true }
        setNeedsUpdateProperties()
    }

    // MARK: Model

    private var selectedServer: PairedServer? {
        ServerSelection.resolve(
            selectedId: root.windowServerId,
            from: coordinator.serverStore.servers
        )
    }

    private func makeModel() -> Model {
        let defaults = Defaults.read()
        lastDefaults = defaults
        let server = selectedServer
        var model = Model()
        model.server = server
        model.workspacesExpanded = defaults.workspacesExpanded

        let currentPlace = navigation.currentPlace

        // The pages the window's server offers, and its plugin entries.
        let connection = root.windowConnection
        let plugins = connection?.serverCapabilities?.pluginSidebar ?? []
        let items = WorkspaceSidebarPlaces.items(
            plugins: plugins,
            places: connection?.serverCapabilities?.pluginPlaces ?? [],
            layout: defaults.placesLayout,
            offersAgents: connection?.offersAgents ?? true,
            offersExtensions: connection?.offersExtensions ?? true
        ) { connection?.offers($0) ?? true }
        for item in items {
            model.places[item.place] = PlaceRow(item: item, isSelected: item.place == currentPlace)
            model.mainItems.append(.place(item.place))
        }
        model.mainItems.append(.disclosure)

        if model.workspacesExpanded, let server {
            let serverId = server.id
            let connection = coordinator.connection(for: serverId)
            let workspaceStore = connection?.workspaceStore
            let summaries = workspaceStore?.workspaceSummaries(forServer: serverId) ?? [:]
            let workspaces = sortedWorkspacesForList(workspaceStore?.workspaces ?? [], summaries: summaries)
            let availability = WorkspaceCatalogAvailability(
                hasWorkspaces: !workspaces.isEmpty,
                isLoaded: workspaceStore?.isLoaded ?? false,
                isSyncing: workspaceStore?.isSyncing ?? false,
                lastSyncFailed: workspaceStore?.lastSyncFailed ?? false,
                hasAPIClient: connection?.apiClient != nil,
                isPreparing: coordinator.preparingServerIds.contains(serverId)
            )
            let isUnpaired = connection?.devicePairing == .rejected
            let isWaking = connection?.isWakingServer == true
            switch availability {
            case .loading:
                model.mainItems.append(isWaking ? .waking : .loading)
            case .unavailable:
                model.mainItems.append(isUnpaired ? .unpaired : isWaking ? .waking : .unavailable)
            case .empty:
                model.mainItems.append(.empty)
            case .available:
                if isUnpaired {
                    model.mainItems.append(.unpaired)
                } else if isWaking {
                    model.mainItems.append(.waking)
                } else if connection == nil
                    || connection?.serverHealth(forServer: serverId).transportState == .disconnected
                    || workspaceStore?.lastSyncFailed == true {
                    model.mainItems.append(.stale)
                }
                // A diffable list traps on a repeated item; a repeated workspace id shows once.
                var seenWorkspaceIds = Set<String>()
                for workspace in workspaces where seenWorkspaceIds.insert(workspace.id).inserted {
                    let target = WorkspaceNavTarget(serverId: serverId, workspace: workspace)
                    model.workspaces[workspace.id] = WorkspaceRow(
                        target: target,
                        status: workspaceSessionStatus(workspaceId: workspace.id, connection: connection),
                        gitSummary: workspaceGitSummary(summaries[workspace.id]?.gitSummary),
                        isSelected: currentPlace == .sessions(target),
                        lockBadge: ScopedLockService.shared.badge(
                            .workspace(serverId: serverId, workspaceId: workspace.id)
                        )
                    )
                    model.mainItems.append(.workspace(workspace.id))
                }
            }
        } else if model.workspacesExpanded {
            model.mainItems.append(.noServer)
        }

        if server != nil { model.footerItems.append(.newWorkspace) }
        let appSettings = WorkspaceSidebarPlaces.appSettings
        model.places[appSettings.place] = PlaceRow(item: appSettings, isSelected: appSettings.place == currentPlace)
        model.footerItems.append(.place(appSettings.place))
        return model
    }

    private func workspaceSessionStatus(
        workspaceId: String,
        connection: ServerConnection?
    ) -> WorkspaceSidebarSessionStatus {
        guard let connection else {
            return WorkspaceSidebarSessionStatus(sessions: [])
        }

        return WorkspaceSidebarSessionStatus(
            sessions: connection.sessionStore.listProjectionSessions(workspaceId: workspaceId),
            pendingAskCountForSession: { sessionId in
                SessionListAttentionMerger.askCount(
                    listCount: connection.sessionStore.listPendingAskCount(for: sessionId),
                    hasPendingAsk: connection.askRequestStore.hasPending(for: sessionId),
                    hasPendingExtensionDialog: connection.extensionDialogs.hasPending(for: sessionId)
                )
            }
        )
    }

    private func workspaceGitSummary(_ summary: WorkspaceGitSummary?) -> WorkspaceSidebarGitSummary? {
        guard let summary, summary.isGitRepo else { return nil }
        let sidebarSummary = WorkspaceSidebarGitSummary(
            changedCount: summary.changedCount,
            aheadCount: summary.ahead ?? 0,
            behindCount: summary.behind ?? 0
        )
        return sidebarSummary.isVisible ? sidebarSummary : nil
    }

    private func workspaceAccessibilityValue(
        status: WorkspaceSidebarSessionStatus,
        gitSummary: WorkspaceSidebarGitSummary?
    ) -> String {
        [status.accessibilityValue, gitSummary?.accessibilityValue]
            .compactMap { value in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            .joined(separator: ", ")
    }

    // MARK: Snapshots

    private func apply(previous: Model, themeChanged: Bool) {
        let animates = animatesNextSnapshot && view.window != nil
        animatesNextSnapshot = false
        for (source, items) in [(dataSource, model.mainItems), (footerDataSource, model.footerItems)] {
            guard let source else { continue }
            var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
            snapshot.appendSections([.main])
            snapshot.appendItems(items, toSection: .main)
            let existing = Set(source.snapshot().itemIdentifiers)
            let changed = items.filter {
                existing.contains($0) && (themeChanged || model.contentDiffers($0, from: previous))
            }
            snapshot.reconfigureItems(changed)
            source.apply(snapshot, animatingDifferences: animates)
        }
        footerDivider.isHidden = model.server == nil
    }

    // MARK: Cells

    private func makeDataSource(for collectionView: UICollectionView) -> UICollectionViewDiffableDataSource<Section, Item> {
        let registration = UICollectionView.CellRegistration<SidebarListCell, Item> { [weak self] cell, _, item in
            cell.element.onActivate = { [weak self] in self?.activate(item) }
            cell.element.onHighlightChange = { [weak cell] in cell?.setNeedsUpdateConfiguration() }
            cell.hoverStyle = UIHoverStyle(effect: .highlight, shape: .rect(cornerRadius: 12))
            self?.configure(cell, item: item)
        }
        return UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, item in
            collectionView.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: item)
        }
    }

    private var palette: ThemePalette {
        (appliedThemeID ?? root.themeStore.activeThemeID).palette
    }

    private func configure(_ cell: SidebarListCell, item: Item) {
        // Reuse: every cell sets all of these. The cell's one accessibility
        // element is a button, as the SwiftUI rows were.
        cell.accessories = []
        cell.accessibilityIdentifier = nil
        cell.accessibilityElements = [cell.element]
        cell.element.isHidden = false
        cell.element.paneItems = nil
        cell.element.accessibilityIdentifier = nil
        cell.element.accessibilityLabel = nil
        cell.element.accessibilityValue = nil
        cell.element.accessibilityHint = nil
        cell.element.isAccessibilityElement = true
        cell.element.accessibilityTraits = .button
        cell.automaticallyUpdatesContentConfiguration = false
        let palette = palette
        var paintsSelection = false
        var isSelected = false

        switch item {
        case .place(let place):
            guard let row = model.places[place] else { return }
            paintsSelection = true
            isSelected = row.isSelected
            cell.element.paneItems = { [weak self] in self?.placePaneItems(place) ?? [] }
            configurePlace(cell, row: row, palette: palette)
        case .disclosure:
            configureDisclosure(cell, palette: palette)
        case .workspace(let id):
            guard let row = model.workspaces[id] else { return }
            let workspace = row.target.workspace
            cell.element.paneItems = { [weak self] in self?.placePaneItems(.sessions(row.target)) ?? [] }
            cell.contentConfiguration = WorkspaceSidebarRowConfiguration(
                workspace: workspace,
                status: row.status,
                gitSummary: row.gitSummary,
                isSelected: row.isSelected,
                lockBadge: row.lockBadge,
                themeID: appliedThemeID ?? root.themeStore.activeThemeID,
                iconAssetCache: root.windowConnectionOrStandIn.iconAssetCache
            )
            cell.element.accessibilityIdentifier = WorkspaceHomeView.workspaceOpenAccessibilityIdentifier(
                workspaceName: workspace.name
            )
            cell.element.accessibilityLabel = "Open \(workspace.name)"
            cell.element.accessibilityValue = workspaceAccessibilityValue(status: row.status, gitSummary: row.gitSummary)
            if row.isSelected { cell.element.accessibilityTraits.insert(.selected) }
        case .loading:
            configureNotice(
                cell, text: "Loading workspaces…", symbol: "arrow.triangle.2.circlepath",
                color: palette.ui.comment, margins: 12
            )
        case .unavailable:
            configureUnavailable(cell, palette: palette)
        case .empty:
            configureNotice(cell, text: "No workspaces", symbol: nil, color: palette.ui.comment, margins: 12)
        case .stale:
            configureNotice(
                cell, text: "Saved workspaces may be out of date",
                symbol: "exclamationmark.arrow.triangle.2.circlepath",
                color: palette.ui.orange, margins: 8
            )
        case .unpaired:
            configureNotice(
                cell, text: DevicePairingState.unpairedTitle(serverName: model.server?.name ?? ""),
                symbol: "key.slash", color: palette.ui.red, margins: 8
            )
            cell.accessibilityIdentifier = "workspace.sidebar.unpaired"
        case .waking:
            configureNotice(
                cell, text: ConnectionAvailability.wakingTitle(serverName: model.server?.name ?? ""),
                symbol: IconRole.statusRunning.appleName, color: palette.ui.comment, margins: 8,
                symbolColor: palette.ui.blue
            )
            cell.accessibilityIdentifier = "workspace.sidebar.waking"
        case .noServer:
            configureNotice(cell, text: "No server selected", symbol: nil, color: palette.ui.comment, margins: 12)
        case .newWorkspace:
            configureNewWorkspace(cell, palette: palette)
        }
        applyBackground(to: cell, paintsSelection: paintsSelection, isSelected: isSelected, palette: palette)
        // After the content configuration: a list cell makes itself the
        // element once it has content. The unavailable notice stays a
        // container so its label and Retry button are separate elements.
        cell.isAccessibilityElement = cell.element.isHidden && item != .unavailable
    }

    private func configurePlace(_ cell: SidebarListCell, row: PlaceRow, palette: ThemePalette) {
        let item = row.item
        let tint = row.isSelected ? palette.blue : palette.fg
        var content = UIListContentConfiguration.cell()
        let symbol = UIImage.SymbolConfiguration(textStyle: .title3)
        content.image = item.logo.flatMap {
            SymbolSizedLogo.image(named: $0, reference: item.systemImage, configuration: symbol, fallbackSide: 24)
        } ?? UIImage(systemName: item.systemImage)
        content.imageProperties.preferredSymbolConfiguration = symbol
        content.imageProperties.tintColor = tint
        content.imageProperties.reservedLayoutSize = CGSize(width: 32, height: 32)
        content.imageToTextPadding = 10
        content.text = item.title
        content.textProperties.font = Self.font(.body, .semibold)
        content.textProperties.color = tint
        content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        cell.contentConfiguration = content
        cell.element.accessibilityIdentifier = item.accessibilityIdentifier
        cell.element.accessibilityLabel = item.accessibilityLabel
        cell.element.accessibilityHint = item.accessibilityHint ?? "Opens \(item.title.lowercased()) management"
        if row.isSelected { cell.element.accessibilityTraits.insert(.selected) }
    }

    private func configureDisclosure(_ cell: SidebarListCell, palette: ThemePalette) {
        let expanded = model.workspacesExpanded
        let comment = palette.ui.comment
        var content = UIListContentConfiguration.cell()
        content.text = "Workspaces"
        content.textProperties.font = Self.font(.caption1, .semibold)
        content.textProperties.color = comment
        content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 12, leading: 8, bottom: 6, trailing: 8)
        cell.contentConfiguration = content
        let chevron = UIImageView(image: UIImage(systemName: expanded ? "chevron.down" : "chevron.right"))
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: Self.font(.caption1, .semibold))
        chevron.tintColor = comment
        cell.accessories = [.customView(configuration: .init(customView: chevron, placement: .trailing()))]
        cell.element.accessibilityIdentifier = "workspace.sidebar.disclosure"
        cell.element.accessibilityLabel = "Workspaces"
        cell.element.accessibilityValue = expanded ? "Expanded" : "Collapsed"
        cell.element.accessibilityHint = expanded ? "Hides workspace rows" : "Shows workspace rows"
    }

    private func configureNotice(
        _ cell: SidebarListCell,
        text: String,
        symbol: String?,
        color: UIColor,
        margins: CGFloat,
        symbolColor: UIColor? = nil
    ) {
        var content = UIListContentConfiguration.cell()
        content.text = text
        content.textProperties.font = Self.font(.subheadline, .regular)
        content.textProperties.color = color
        content.textProperties.numberOfLines = 0
        if let symbol {
            content.image = UIImage(systemName: symbol)
            content.imageProperties.tintColor = symbolColor ?? color
            content.imageToTextPadding = 8
        }
        content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: margins, leading: 8, bottom: margins, trailing: 8)
        cell.contentConfiguration = content
        // Not actionable: the cell speaks for itself.
        cell.element.isHidden = true
        cell.accessibilityElements = nil
    }

    /// The warning with a Retry button. The cell is not an accessibility
    /// element itself, so its label and the button stay separate.
    private func configureUnavailable(_ cell: SidebarListCell, palette: ThemePalette) {
        configureNotice(
            cell, text: "Workspaces unavailable", symbol: "exclamationmark.triangle.fill",
            color: palette.ui.orange, margins: 12
        )
        var configuration = UIButton.Configuration.tinted()
        configuration.title = "Retry"
        configuration.baseForegroundColor = palette.ui.blue
        configuration.baseBackgroundColor = palette.ui.blue
        let retry = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            self?.retryServer()
        })
        cell.accessories = [.customView(configuration: .init(customView: retry, placement: .trailing()))]
    }

    private func configureNewWorkspace(_ cell: SidebarListCell, palette: ThemePalette) {
        let tint = palette.ui.fg
        var content = UIListContentConfiguration.cell()
        content.image = UIImage(systemName: "folder.badge.plus")
        content.imageProperties.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: Self.font(.body, .semibold))
        content.imageProperties.tintColor = tint
        content.imageProperties.reservedLayoutSize = CGSize(width: 32, height: 32)
        content.imageToTextPadding = 10
        content.text = "New Workspace"
        content.textProperties.font = Self.font(.body, .semibold)
        content.textProperties.color = tint
        content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8)
        cell.contentConfiguration = content
        cell.element.accessibilityIdentifier = "workspace.create.sidebar.open"
        cell.element.accessibilityLabel = "Create New Workspace"
    }

    /// Selected destinations paint the theme's wash; every row dims while
    /// touched. The workspace row paints its own selection.
    private func applyBackground(
        to cell: SidebarListCell,
        paintsSelection: Bool,
        isSelected: Bool,
        palette: ThemePalette
    ) {
        let wash = palette.ui.fg
        cell.configurationUpdateHandler = { cell, _ in
            var background = UIBackgroundConfiguration.clear()
            if paintsSelection && isSelected {
                background.backgroundColor = wash.withAlphaComponent(0.08)
            } else if (cell as? SidebarListCell)?.element.isHighlighted == true {
                background.backgroundColor = wash.withAlphaComponent(0.05)
            }
            background.cornerRadius = 12
            // Rows sit 2pt apart.
            background.backgroundInsets = NSDirectionalEdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0)
            cell.backgroundConfiguration = background
        }
    }

    // MARK: Pane menu

    /// Open in New Pane ▸ Right / Below for a row's place (N7c, §2.5): the
    /// place opens beside the main pane, which is where the row's own tap lands
    /// — the owner's answer is that the sidebar never opens into the pane that
    /// has focus. Nothing on a compact window, where the window holds one pane.
    private func placePaneItems(_ place: NavigationPlace) -> [PaneMenuItem] {
        guard let host = navigation.paneArea, let serverId = model.server?.id else { return [] }
        let main = navigation.panes.mainLeafID
        let content = PaneOpenContent(place: place, serverId: serverId)
        return PaneOpenMenu.items(in: host, from: main, includesOpenHere: false, offersOtherPanes: false) { [weak self] placement in
            // The drawer steps out of the way, so the pane it opens is in sight.
            self?.onSelect?()
            PaneOpenMenu.place(placement, in: host, from: main) { content }
        }
    }

    // MARK: Actions

    /// A tap and accessibility activation run the same action.
    private func activate(_ item: Item) {
        switch item {
        case .place(let place):
            navigation.open(.place(place))
            onSelect?()
        case .workspace(let id):
            guard let row = model.workspaces[id] else { return }
            navigation.open(.place(.sessions(row.target)))
            onSelect?()
        case .disclosure:
            animatesNextSnapshot = true
            UserDefaults.standard.set(!model.workspacesExpanded, forKey: AppIdentifiers.workspaceSidebarExpandedKey)
            setNeedsUpdateProperties()
        case .newWorkspace:
            presentCreateWorkspace()
        case .loading, .unavailable, .empty, .stale, .unpaired, .waking, .noServer:
            break
        }
    }

    private func retryServer() {
        guard let serverId = model.server?.id else { return }
        let coordinator = coordinator
        Task {
            if coordinator.connection(for: serverId)?.apiClient == nil {
                await coordinator.retryServerConnection(serverId)
            } else {
                await coordinator.refreshServer(serverId, force: true)
            }
        }
    }

    /// Edit does not close the drawer: Edit Sidebar opens over it, so the
    /// sidebar redraws in view.
    private func presentEditSidebar() {
        guard presentedViewController == nil else { return }
        WorkspaceSidebarEditViewController(root: root).present(from: self, source: editButton)
    }

    private func presentCreateWorkspace() {
        guard !isPresentingCreate, let server = model.server else { return }
        isPresentingCreate = true
        WorkspaceCreateSheetContext(
            server: server,
            presentation: .standard,
            openWorkspaceAfterCreate: false,
            prefillName: nil,
            prefillPath: nil
        )
        .present(root: root, from: self) { [weak self] in
            self?.isPresentingCreate = false
        }
    }

    // MARK: Layout

    private static func listLayout(topInset: CGFloat = 0, bottomInset: CGFloat) -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { _, environment in
            var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
            configuration.backgroundColor = .clear
            configuration.showsSeparators = false
            let section = NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
            section.contentInsets = NSDirectionalEdgeInsets(top: topInset, leading: 16, bottom: bottomInset, trailing: 16)
            return section
        }
    }

    /// A navigation-bar title's height. Fixed: Dynamic Type scales text, not the mark.
    private static let appIconSide: CGFloat = 32

    private static func font(_ style: UIFont.TextStyle, _ weight: UIFont.Weight) -> UIFont {
        let descriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: style)
            .addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight.rawValue]])
        return UIFont(descriptor: descriptor, size: 0)
    }
}

/// A list that reports when its rows change height, for the pinned footer.
/// A list with no height lays out no rows, so the footer starts with an
/// estimate and follows the content from there.
private final class FooterListView: UICollectionView {
    var onContentHeightChange: ((CGFloat) -> Void)?

    override var contentSize: CGSize {
        didSet {
            if oldValue.height != contentSize.height { onContentHeightChange?(contentSize.height) }
        }
    }
}

/// A sidebar row's tap target and its one accessibility element: a button,
/// since XCUITest types a collection view cell as a Cell whatever its traits.
/// A tap and accessibility activation both run `onActivate`.
final class SidebarRowElement: UIButton {
    var onActivate: (() -> Void)?
    var onHighlightChange: (() -> Void)?
    /// The place this row opens in a new pane, built when the person long
    /// presses or VoiceOver reads the row's actions: nil for a row that opens
    /// nothing beside. One menu and one set of actions serve every row a cell
    /// is reused for, and both run the same `PaneMenuItem.run`.
    var paneItems: (@MainActor () -> [PaneMenuItem])?
    private var rowActions: [UIAccessibilityCustomAction] = []

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { onHighlightChange?() } }
    }

    /// The row's own actions (a plugin page item's Stop) and then its pane items. One getter
    /// serves both: with UIKit's accessibility bundles loaded (VoiceOver), an
    /// `accessibilityCustomActionsBlock` would hide the actions a row assigns.
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get { rowActions + PaneOpenMenu.accessibilityActions(of: paneItems?() ?? []) }
        set { rowActions = newValue ?? [] }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        addAction(UIAction { [weak self] _ in self?.onActivate?() }, for: .touchUpInside)
        PaneOpenContextMenu.install(on: self) { [weak self] in self?.paneItems?() ?? [] }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

final class SidebarListCell: UICollectionViewListCell {
    let element = SidebarRowElement()
    /// Buttons in the row that take their own taps ahead of the row's element (an accessory, or a
    /// plugin page item's Stop on its title line). The row builders clear them on reuse.
    var trailingControls: [UIControl] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        element.translatesAutoresizingMaskIntoConstraints = false
        // Above the content view, so it takes the taps.
        addSubview(element)
        NSLayoutConstraint.activate([
            element.topAnchor.constraint(equalTo: topAnchor),
            element.bottomAnchor.constraint(equalTo: bottomAnchor),
            element.leadingAnchor.constraint(equalTo: leadingAnchor),
            element.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The list configures its own subviews on top of earlier ones.
        bringSubviewToFront(element)
    }

    /// The content never takes the tap; a trailing control takes its own, a few points around it
    /// included and at least 44 pt tall, so a small button is not a near miss that acts on the row.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        for control in trailingControls where control.window != nil && !control.isHidden {
            // At least a 44 pt target tall: a title-line chevron is a glyph high.
            let slop = max(8, (44 - control.bounds.height) / 2)
            if control.bounds.insetBy(dx: -6, dy: -slop).contains(convert(point, to: control)) { return control }
        }
        let hit = super.hitTest(point, with: event)
        return hit != nil && !element.isHidden ? element : hit
    }
}
