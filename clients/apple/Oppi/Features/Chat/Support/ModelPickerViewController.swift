import UIKit

/// The model picker: models grouped by provider, with the user's recent
/// picks on top, a context-window column, and (where the presenter can
/// persist one) a star that saves the Pi or Agent default.
///
/// Every presenter shows this controller at the root of a router navigation
/// controller (`.inNavigation()`), so it owns its bar (title and Cancel) and
/// its `UISearchController`: search, selection, and close
/// have one owner. The presenter passes the server's API client and
/// `ChatSessionState` explicitly; `chatState.cachedModels` opens the list
/// instantly and a refresh runs once per open. Selecting a model reports it
/// through `onSelect` and closes.
///
/// Providers collapse by tapping their header (not while searching). Search
/// uses `FuzzyMatch` across name, id, and provider, best score first.
final class ModelPickerViewController: UIViewController, UICollectionViewDelegate {
    private enum SectionID: Hashable {
        case recent
        case provider(String)
        case showAll
    }
    private static let showAllItemID = "\u{0}oppi.showAllModels"

    private struct ProviderGroup {
        let provider: String
        /// Its name with the models themselves, as the AI sharing question gives it; nil from a
        /// server that sends none.
        let name: String?
        let models: [ModelInfo]
        /// All the provider's models, not just those a search shows.
        let modelCount: Int
        let destination: ModelDestination?
    }

    /// The presenter's current model; a live presenter updates it in place.
    var currentModel: String? {
        didSet {
            if currentModel != oldValue, isViewLoaded { reload() }
        }
    }

    private let chatState: ChatSessionState
    /// The server's current client, read at each use so a picker opened while
    /// the connection is still connecting uses the client when it arrives.
    private let apiClient: @MainActor () -> APIClient?
    private let hostDisplayName: String?
    private let defaultAgentId: String?
    private let onSelect: (ModelInfo) -> Void
    private let onSetDefault: ((ModelInfo) async throws -> Void)?
    /// The host keeps each person's short list (`capabilities.modelList`): Edit checks models and Done saves them.
    private let canEditModelList: Bool

    private let search = ScreenSearchController(prompt: "Search models…")
    private var query = ""
    private var collapsedProviders: Set<String> = []
    private var providerQuotas: ProviderQuotasInfo?
    private var providerDisplayNames: [String: String] = [:]
    /// Where a provider's login comes from and its account ("Global · OAuth", "API key · sk-…"), for two with one name.
    private var providerDetails: [String: String] = [:]
    /// What a provider's sign-in program shows with its models while the plan pays: its line ("Using ChatGPT plan")
    /// and its usage page.
    private var providerPlans: [String: ModelPickerHeaderView.Plan] = [:]
    /// The later of two providers whose display names match, told apart by `providerDetails`.
    private var duplicateProviders: Set<String> = []
    private var quotaReferenceDate = Date()
    private var modelLoadError: String?
    private var didStartInitialRefresh = false
    private var isSavingDefault = false {
        didSet {
            guard isSavingDefault != oldValue, isViewLoaded else { return }
            updateSavingChrome()
            reload()
        }
    }
    private var isSavingList = false {
        didSet {
            guard isSavingList != oldValue, isViewLoaded else { return }
            updateSavingChrome()
            reload()
        }
    }
    /// "Show All Models" was tapped: this sheet lists the hidden ones too, marked. The saved list stays.
    private var showsAll = false
    /// Models checked while Edit is open, by full id.
    private var editingChosen: Set<String> = []
    private var agentDefaultModelId: String?
    private var piDefaultModelId: String?

    private var models: [ModelInfo] = []
    private var modelsCacheReady = false
    private var recentModels: [ModelInfo] = []
    private var groups: [ProviderGroup] = []
    private var modelsByID: [String: ModelInfo] = [:]
    private var themeID: ThemeID?

    private let list: UICollectionView
    private var dataSource: UICollectionViewDiffableDataSource<SectionID, String>!
    private lazy var cancelItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
        guard let self else { return }
        if self.isEditing { self.cancelEditingList() } else { Router.finish(self) }
    })
    private lazy var editItem = UIBarButtonItem(title: String(localized: "Edit"), style: .plain, target: self, action: #selector(beginEditingList))
    private lazy var doneItem = UIBarButtonItem(title: String(localized: "Done"), style: .prominent, target: self, action: #selector(finishEditingList))

    init(
        currentModel: String?,
        chatState: ChatSessionState,
        apiClient: @escaping @MainActor () -> APIClient?,
        hostDisplayName: String? = nil,
        defaultAgentId: String? = nil,
        onSelect: @escaping (ModelInfo) -> Void,
        onSetDefault: ((ModelInfo) async throws -> Void)? = nil,
        canEditModelList: Bool = false
    ) {
        self.currentModel = currentModel
        self.chatState = chatState
        self.apiClient = apiClient
        self.hostDisplayName = hostDisplayName
        self.defaultAgentId = defaultAgentId
        self.onSelect = onSelect
        self.onSetDefault = onSetDefault
        self.canEditModelList = canEditModelList
        list = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var palette: ThemePalette {
        (themeID ?? ThemeRuntimeState.currentThemeID()).palette
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        // The popover's size when wide; a sheet ignores it.
        preferredContentSize = CGSize(width: 380, height: 560)
        title = "Models"
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.leftBarButtonItem = cancelItem
        search.install(on: self, alwaysVisible: false)
        search.onTextChange = { [weak self] text in
            guard let self, text != query else { return }
            query = text
            reload()
        }
        buildViews()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.reload()
        }

        startInitialRefreshIfNeeded()
    }

    /// Refreshes once whenever the picker opens and has a client, including
    /// the Agent's own default when it has one; cached models keep the initial
    /// UI instant. A picker opened before the connection's client arrives
    /// refreshes when this pass sees it.
    private func startInitialRefreshIfNeeded() {
        guard !didStartInitialRefresh, let api = apiClient() else { return }
        didStartInitialRefresh = true
        Task { [weak self] in
            guard let self else { return }
            async let refresh: Void = loadModels(api: api)
            async let usage: Void = loadProviderQuotas(api: api)
            async let names: Void = loadProviderDisplayNames(api: api)
            async let agentDefault: Void = loadAgentDefault(api: api)
            _ = await (refresh, usage, names, agentDefault)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        search.hostDidAppear(self)
    }

    override func setEditing(_ editing: Bool, animated: Bool) {
        super.setEditing(editing, animated: animated)
        guard isViewLoaded else { return }
        list.isEditing = editing
        editingChosen = editing ? ModelPickerListPolicy.initialChoice(models) : []
        reload()
        updateBarButtons()
    }

    override func updateProperties() {
        super.updateProperties()
        // Observation tracking re-runs this when the catalog, the connection's
        // client or the theme store changes.
        let cached = chatState.cachedModels
        let ready = chatState.modelsCacheReady
        let theme = AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()
        let client = apiClient()
        guard isViewLoaded else { return }
        if client != nil { startInitialRefreshIfNeeded() }
        guard cached != models || ready != modelsCacheReady || theme != themeID else { return }
        if isEditing {
            // One that came since Edit opened is checked as the server shows it: Done would save it as left out.
            let listed = Set(models.map(ModelCatalogLookup.fullID))
            editingChosen.formUnion(ModelPickerListPolicy.initialChoice(cached).subtracting(listed))
        }
        models = cached
        modelsCacheReady = ready
        themeID = theme
        view.backgroundColor = palette.ui.bg
        reload()
    }

    // MARK: - Views

    private func buildViews() {
        view.backgroundColor = palette.ui.bg
        list.backgroundColor = .clear
        list.collectionViewLayout = UICollectionViewCompositionalLayout { [weak self] sectionIndex, environment in
            var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            config.backgroundColor = .clear
            // The Show All Models row sits alone after the groups, with no header above it.
            if self?.dataSource?.sectionIdentifier(for: sectionIndex) != .showAll {
                config.headerMode = .supplementary
            }
            return NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
        }
        list.delegate = self
        list.allowsMultipleSelectionDuringEditing = true
        let cell = UICollectionView.CellRegistration<ModelPickerCell, String> { [weak self] cell, _, id in
            guard let self, let model = modelsByID[id] else { return }
            cell.configure(
                model: model,
                id: id,
                isCurrent: isCurrent(model),
                isEnabled: !isSavingDefault && !isSavingList,
                star: onSetDefault == nil ? nil : .init(isDefault: isDefault(model), isEnabled: !isSavingDefault && !isSavingList),
                isEditingList: isEditing,
                isChosen: editingChosen.contains(id),
                showsHiddenBadge: ModelPickerListPolicy.marksHidden(model, editing: isEditing, currentModel: currentModel),
                palette: palette,
                onSelect: { [weak self] in self?.activate(id: id) },
                onStar: { [weak self] in self?.saveDefault(model) }
            )
        }
        let showAll = UICollectionView.CellRegistration<UICollectionViewListCell, String> { [weak self] cell, _, _ in
            guard let self else { return }
            var content = UIListContentConfiguration.cell()
            content.text = String(localized: "Show All Models")
            content.textProperties.font = .preferredFont(forTextStyle: .subheadline)
            content.textProperties.color = palette.ui.comment
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "model.picker.showAll"
            cell.accessibilityTraits = .button
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: list) { collectionView, indexPath, id in
            if id == Self.showAllItemID {
                return collectionView.dequeueConfiguredReusableCell(using: showAll, for: indexPath, item: id)
            }
            return collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
        }
        let header = UICollectionView.SupplementaryRegistration<ModelPickerHeaderView>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] header, _, indexPath in
            self?.configure(header, at: indexPath)
        }
        dataSource.supplementaryViewProvider = { [weak self] collectionView, _, indexPath in
            guard let self else { return nil }
            if case .showAll = dataSource.sectionIdentifier(for: indexPath.section) { return nil }
            return collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
        }
        list.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(list)
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: view.topAnchor),
            list.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        setContentScrollView(list, for: .top)
    }

    private func updateSavingChrome() {
        let busy = isSavingDefault || isSavingList
        list.isUserInteractionEnabled = !busy
        isModalInPresentation = busy
        updateBarButtons()
    }

    private func updateBarButtons() {
        let busy = isSavingDefault || isSavingList
        cancelItem.isEnabled = !busy
        editItem.isEnabled = !busy
        doneItem.isEnabled = !busy
        navigationItem.rightBarButtonItem = canEditModelList && !models.isEmpty ? (isEditing ? doneItem : editItem) : nil
    }

    // MARK: - Content

    /// Recent models first (when not searching), then one group per provider.
    private func reload() {
        guard isViewLoaded else { return }
        let fullIDs = Dictionary(models.map { (ModelSwitchPolicy.fullModelID(for: $0), $0) }, uniquingKeysWith: { first, _ in first })
        let recentIDs = AppPreferences.RecentModels.load()
        var seenRecents = Set<String>()
        recentModels = recentIDs.compactMap { recentID in
            guard let model = fullIDs[recentID] ?? ModelCatalogLookup.model(matching: recentID, in: models) else { return nil }
            guard ModelPickerListPolicy.listed([model], query: "", editing: isEditing || showsAll, currentModel: currentModel).isEmpty == false else { return nil }
            return seenRecents.insert(ModelSwitchPolicy.fullModelID(for: model)).inserted ? model : nil
        }
        duplicateProviders = duplicateProviderIDs()
        groups = makeGroups(recentIDs: seenRecents)
        modelsByID = fullIDs

        var snapshot = NSDiffableDataSourceSnapshot<SectionID, String>()
        var shown = Set<String>()
        func append(_ models: [ModelInfo], to section: SectionID) {
            // A diffable list needs unique ids; a repeated id shows once.
            let ids = models.map(ModelSwitchPolicy.fullModelID(for:)).filter { shown.insert($0).inserted }
            snapshot.appendSections([section])
            snapshot.appendItems(ids, toSection: section)
        }
        if query.isEmpty, !isEditing, !recentModels.isEmpty {
            append(recentModels, to: .recent)
        }
        for group in groups {
            append(isEditing || !isCollapsed(group.provider) ? group.models : [], to: .provider(group.provider))
        }
        if query.isEmpty, !isEditing, !showsAll, ModelPickerListPolicy.hasShortList(models) {
            snapshot.appendSections([.showAll])
            snapshot.appendItems([Self.showAllItemID], toSection: .showAll)
        }
        // Rows are keyed by id: reconfigure the ones that stay, so they pick
        // up the current/default state and the theme.
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: !isEditing && !UIAccessibility.isReduceMotionEnabled && list.window != nil) { [weak self] in
            self?.syncEditingSelection()
        }
        syncEditingSelection()
        updateBarButtons()
        refreshHeaders()

        let state = unavailableState()
        list.isHidden = state != nil
        contentUnavailableConfiguration = state.map {
            UIContentUnavailableConfiguration.loadState($0, palette: palette, background: palette.ui.bg)
        }
    }

    private func unavailableState() -> LoadState? {
        guard models.isEmpty else { return nil }
        if !modelsCacheReady, modelLoadError == nil {
            return .loading(String(localized: "Loading models…"))
        }
        guard let modelLoadError else {
            return .empty(
                title: String(localized: "No Models Available"),
                systemImage: "cpu",
                message: String(localized: "Server returned no models.")
            )
        }
        return .failed(
            title: String(localized: "Models Unavailable"),
            message: modelLoadError,
            retry: apiClient().map { _ in
                RetryAction { [weak self] in
                    guard let self, let api = self.apiClient() else { return }
                    Task { await self.loadModels(api: api) }
                }
            }
        )
    }

    /// All models grouped by provider, excluding any in the recent section.
    /// When searching, ranks across name, id, and provider.
    private func makeGroups(recentIDs: Set<String>) -> [ProviderGroup] {
        let listed = ModelPickerListPolicy.listed(models, query: query, editing: isEditing || showsAll, currentModel: currentModel)
        let filtered: [ModelInfo]
        if query.isEmpty {
            filtered = isEditing ? listed : listed.filter { !recentIDs.contains(ModelSwitchPolicy.fullModelID(for: $0)) }
        } else if let fuzzy = FuzzyMatch.Query(query) {
            let scored = listed.compactMap { model in
                FuzzyMatch.bestScore(fuzzy, fields: [model.name, model.id, model.provider]).map { (model, $0) }
            }
            filtered = scored.sorted { $0.1 > $1.1 }.map(\.0)
        } else {
            filtered = listed
        }
        let grouped = Dictionary(grouping: filtered, by: \.provider)
        let allByProvider = Dictionary(grouping: models, by: \.provider)
        let counts = allByProvider.mapValues(\.count)
        let listedByProvider = Dictionary(grouping: listed, by: \.provider)
        let providerIDs: [String]
        if !query.isEmpty {
            providerIDs = Array(grouped.keys)
        } else if isEditing {
            providerIDs = Array(allByProvider.keys)
        } else {
            providerIDs = Array(listedByProvider.keys)
        }
        let providers = ModelPickerProviderOrdering.sortProviders(providerIDs, recentModels: recentModels)
        return providers.map { provider in
            ProviderGroup(
                provider: provider,
                name: allByProvider[provider]?.first?.providerName?.trimmedNonEmpty,
                models: grouped[provider] ?? [],
                modelCount: query.isEmpty && !isEditing ? (listedByProvider[provider]?.count ?? 0) : (counts[provider] ?? grouped[provider]?.count ?? 0),
                destination: Self.uniformDestination(for: allByProvider[provider] ?? [])
            )
        }
    }

    /// Returns the shared destination only when every model in `models` carries the exact same
    /// non-nil destination, preventing mixed-endpoint providers (e.g. loopback + cloud) from
    /// showing a misleading header label.
    static func uniformDestination(for models: [ModelInfo]) -> ModelDestination? {
        guard let first = models.first?.destination else { return nil }
        guard models.allSatisfy({ $0.destination == first }) else { return nil }
        return first
    }

    private func isCollapsed(_ provider: String) -> Bool {
        query.isEmpty && !isEditing && collapsedProviders.contains(provider)
    }

    private func isCurrent(_ model: ModelInfo) -> Bool {
        ModelCatalogLookup.matches(currentModel, model: model)
    }

    private func isDefault(_ model: ModelInfo) -> Bool {
        let id = ModelSwitchPolicy.fullModelID(for: model)
        func matches(_ defaultValue: String?) -> Bool {
            guard let defaultValue else { return false }
            return ModelCatalogLookup.canonicalID(defaultValue, in: models) == id
        }
        if defaultAgentId != nil { return matches(agentDefaultModelId) }
        if let piDefaultModelId { return matches(piDefaultModelId) }
        return model.isDefault
    }

    private func displayName(for provider: String, group: ProviderGroup? = nil) -> String {
        group?.name ?? providerDisplayNames[provider] ?? providerDisplayLabel(provider)
    }

    private func duplicateProviderIDs() -> Set<String> {
        let order = ModelPickerProviderOrdering.sortProviders(Array(Set(models.map(\.provider))), recentModels: recentModels)
        var duplicate = Set<String>()
        var seen = Set<String>()
        for provider in order {
            let name = displayName(for: provider).lowercased()
            if !seen.insert(name).inserted { duplicate.insert(provider) }
        }
        return duplicate
    }

    // MARK: - Headers

    private func refreshHeaders() {
        let visible = list.indexPathsForVisibleSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader)
        guard !visible.isEmpty else { return }
        for indexPath in visible {
            if let header = list.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: indexPath) as? ModelPickerHeaderView {
                configure(header, at: indexPath)
            }
        }
        UIView.performWithoutAnimation {
            list.collectionViewLayout.invalidateLayout()
        }
    }

    private func configure(_ header: ModelPickerHeaderView, at indexPath: IndexPath) {
        guard let section = dataSource.sectionIdentifier(for: indexPath.section) else { return }
        switch section {
        case .recent:
            header.configure(recentWith: palette)
        case .showAll:
            break
        case .provider(let provider):
            guard let group = groups.first(where: { $0.provider == provider }) else { return }
            let badges = providerQuotas?.providerBadges(for: provider, relativeTo: quotaReferenceDate) ?? []
            let collapsed = isCollapsed(provider)
            let hostLabel = hostDisplayName.flatMap {
                let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            } ?? String(localized: "This server")
            let providerModels = models.filter { $0.provider == provider }
            let choice = ModelPickerListPolicy.state(of: providerModels, chosen: editingChosen)
            header.configure(
                provider: provider,
                displayName: group.name ?? providerDisplayNames[provider],
                plan: providerPlans[provider],
                note: duplicateProviders.contains(provider) ? (providerDetails[provider] ?? provider) : nil,
                destination: group.destination,
                hostLabel: hostLabel,
                badges: badges,
                modelCount: group.modelCount,
                hasVisibleModels: isEditing || !group.models.isEmpty,
                isCollapsed: collapsed,
                isSearching: !query.isEmpty,
                isEditingList: isEditing,
                providerChoice: choice,
                isEnabled: !isSavingDefault && !isSavingList,
                palette: palette
            ) { [weak self] in
                guard let self else { return }
                if isEditing {
                    toggleAll(provider: provider)
                    return
                }
                if collapsedProviders.remove(provider) == nil { collapsedProviders.insert(provider) }
                reload()
            }
        }
    }

    // MARK: - Actions

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
        if isEditing {
            setEditingSelection(id: id, selected: true)
            return
        }
        collectionView.deselectItem(at: indexPath, animated: true)
        if id == Self.showAllItemID {
            showAllModels()
            return
        }
        guard let model = modelsByID[id] else { return }
        choose(model)
    }

    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
        guard isEditing, let id = dataSource.itemIdentifier(for: indexPath) else { return }
        setEditingSelection(id: id, selected: false)
    }

    private func activate(id: String) {
        if isEditing {
            let selected = !editingChosen.contains(id)
            if let indexPath = visibleIndexPath(for: id) {
                if selected {
                    list.selectItem(at: indexPath, animated: false, scrollPosition: [])
                } else {
                    list.deselectItem(at: indexPath, animated: false)
                }
            }
            setEditingSelection(id: id, selected: selected)
            return
        }
        guard let model = modelsByID[id] else { return }
        choose(model)
    }

    private func visibleIndexPath(for id: String) -> IndexPath? {
        list.indexPathsForVisibleItems.first { dataSource.itemIdentifier(for: $0) == id }
    }

    private func setEditingSelection(id: String, selected: Bool) {
        if selected {
            editingChosen.insert(id)
        } else {
            editingChosen.remove(id)
        }
        refreshHeaders()
        if let indexPath = visibleIndexPath(for: id), let cell = list.cellForItem(at: indexPath) as? ModelPickerCell {
            cell.updateEditingSelection(selected)
        }
    }

    /// Puts the collection view's checks where `editingChosen` says, after a reload or a provider toggle.
    private func syncEditingSelection() {
        guard isEditing else { return }
        let snapshot = dataSource.snapshot()
        var wanted = Set<IndexPath>()
        for (sectionIndex, section) in snapshot.sectionIdentifiers.enumerated() {
            for (itemIndex, item) in snapshot.itemIdentifiers(inSection: section).enumerated() where editingChosen.contains(item) {
                wanted.insert(IndexPath(item: itemIndex, section: sectionIndex))
            }
        }
        for indexPath in list.indexPathsForSelectedItems ?? [] where !wanted.contains(indexPath) {
            list.deselectItem(at: indexPath, animated: false)
        }
        for indexPath in wanted {
            list.selectItem(at: indexPath, animated: false, scrollPosition: [])
        }
        for cell in list.visibleCells {
            guard let indexPath = list.indexPath(for: cell), let id = dataSource.itemIdentifier(for: indexPath),
                  let modelCell = cell as? ModelPickerCell else { continue }
            modelCell.updateEditingSelection(editingChosen.contains(id))
        }
    }

    private func toggleAll(provider: String) {
        let providerModels = models.filter { $0.provider == provider }
        editingChosen = ModelPickerListPolicy.toggleAll(providerModels: providerModels, chosen: editingChosen)
        syncEditingSelection()
        refreshHeaders()
    }

    // MARK: - Short list

    @objc private func beginEditingList() {
        guard canEditModelList, !isSavingDefault, !isSavingList, !models.isEmpty else { return }
        AppHaptics.selectionChanged()
        setEditing(true, animated: true)
    }

    @objc private func finishEditingList() {
        guard isEditing, !isSavingDefault, !isSavingList else { return }
        saveShownList(ModelPickerListPolicy.savedList(editingChosen, models: models))
    }

    private func cancelEditingList() {
        guard !isSavingDefault, !isSavingList else { return }
        setEditing(false, animated: true)
    }

    private func showAllModels() {
        showsAll = true
        reload()
    }

    private func saveShownList(_ chosen: [String: APIClient.ShownModels]) {
        guard canEditModelList, let api = apiClient(), !isSavingDefault, !isSavingList else { return }
        AppHaptics.selectionChanged()
        isSavingList = true
        Task { [weak self] in
            do {
                try await api.setShownModels(chosen)
                let catalog = try await api.modelCatalog()
                guard let self else { return }
                chatState.apply(catalog)
                showsAll = false
                isSavingList = false
                if isEditing { setEditing(false, animated: true) }
                reload()
            } catch {
                self?.isSavingList = false
                self?.showListError(error.localizedDescription)
            }
        }
    }

    private func showListError(_ message: String?) {
        errorAlerts.show(
            title: String(localized: "Couldn't Save Models"),
            message: message ?? String(localized: "Please try again."),
            tint: palette.ui.blue
        )
    }

    private func choose(_ model: ModelInfo) {
        AppHaptics.selectionChanged()
        onSelect(model)
        Router.finish(self)
    }

    private func saveDefault(_ model: ModelInfo) {
        guard let onSetDefault, !isSavingDefault else { return }
        AppHaptics.selectionChanged()
        isSavingDefault = true
        Task { [weak self] in
            do {
                try await onSetDefault(model)
                guard let self else { return }
                let id = ModelSwitchPolicy.fullModelID(for: model)
                if defaultAgentId != nil { agentDefaultModelId = id } else { piDefaultModelId = id }
                isSavingDefault = false
                Router.finish(self)
            } catch {
                self?.isSavingDefault = false
                self?.showDefaultError(error.localizedDescription)
            }
        }
    }

    private func showDefaultError(_ message: String?) {
        // The shared presenter presents from the front-most controller: with a
        // search active the picker is already presenting the search controller,
        // which would drop an alert presented from the picker itself.
        errorAlerts.show(
            title: "Couldn't Set Default Model",
            message: message ?? "Please try again.",
            tint: palette.ui.blue
        )
    }

    // MARK: - Loading

    private func loadAgentDefault(api: APIClient) async {
        guard let defaultAgentId else { return }
        do {
            let agent = try await api.getAgent(defaultAgentId)
            agentDefaultModelId = agent.definition.sessionDefaults?.model
            reload()
        } catch {
            showDefaultError(error.localizedDescription)
        }
    }

    private func loadModels(api: APIClient) async {
        modelLoadError = nil
        reload()
        do {
            chatState.apply(try await api.modelCatalog())
        } catch {
            modelLoadError = error.localizedDescription
        }
        reload()
    }

    private func loadProviderQuotas(api: APIClient) async {
        // Missing quota data must not block model selection.
        guard let quotas = try? await api.fetchProviderQuotas() else { return }
        providerQuotas = quotas
        quotaReferenceDate = Date()
        refreshHeaders()
    }

    private func loadProviderDisplayNames(api: APIClient) async {
        // Missing auth status must not block model selection; fall back to providerDisplayLabel.
        guard let statuses = try? await api.listProviderAuthStatus() else { return }
        var next: [String: String] = [:]
        var plans: [String: ModelPickerHeaderView.Plan] = [:]
        var details: [String: String] = [:]
        for status in statuses {
            let trimmed = status.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                next[status.id] = trimmed
            }
            if status.credentialType == .oauth, let presentation = status.oauth?.presentation,
               let label = presentation.planLabel {
                plans[status.id] = .init(label: label, manageUsageURL: presentation.manageUsageURL)
            }
            let place = status.signIn?.place.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let apiKey = String(localized: "API key")
            let oauth = String(localized: "OAuth")
            let account: String? = switch status.credentialType {
            case .apiKey:
                status.maskedKey.map { "\(apiKey) · \($0)" } ?? apiKey
            case .oauth:
                status.oauth?.presentation?.planLabel.map { "\(oauth) · \($0)" } ?? oauth
            case nil:
                status.configuredAuth?.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let parts = [place, account].compactMap { $0?.isEmpty == false ? $0 : nil }
            if !parts.isEmpty { details[status.id] = parts.joined(separator: " · ") }
        }
        guard next != providerDisplayNames || plans != providerPlans || details != providerDetails else { return }
        providerDisplayNames = next
        providerPlans = plans
        providerDetails = details
        duplicateProviders = duplicateProviderIDs()
        reload()
    }
}

// MARK: - Provider ordering and default persistence

@MainActor
enum ModelPickerProviderOrdering {
    struct Stats: Equatable {
        var count = 0
        var bestRecentIndex = Int.max
    }

    static func sortProviders(_ providers: [String], recentModels: [ModelInfo]) -> [String] {
        let stats = providerStats(from: recentModels)
        return providers.sorted { lhs, rhs in
            let lhsFamily = providerFamily(lhs)
            let rhsFamily = providerFamily(rhs)
            let lhsStats = stats[lhsFamily] ?? Stats()
            let rhsStats = stats[rhsFamily] ?? Stats()

            if lhsStats.count != rhsStats.count {
                return lhsStats.count > rhsStats.count
            }
            if lhsStats.bestRecentIndex != rhsStats.bestRecentIndex {
                return lhsStats.bestRecentIndex < rhsStats.bestRecentIndex
            }

            let lhsBoost = providerBoost(lhsFamily)
            let rhsBoost = providerBoost(rhsFamily)
            if lhsBoost != rhsBoost {
                return lhsBoost < rhsBoost
            }

            let lhsName = providerDisplayLabel(lhs)
            let rhsName = providerDisplayLabel(rhs)
            let nameOrder = lhsName.localizedCaseInsensitiveCompare(rhsName)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }

            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }
    }

    static func providerFamily(_ provider: String) -> String {
        let normalized = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "openai-codex":
            return "openai"
        default:
            return normalized
        }
    }

    private static func providerStats(from recentModels: [ModelInfo]) -> [String: Stats] {
        var stats: [String: Stats] = [:]
        for (index, model) in recentModels.enumerated() {
            let family = providerFamily(model.provider)
            var entry = stats[family] ?? Stats()
            entry.count += 1
            entry.bestRecentIndex = min(entry.bestRecentIndex, index)
            stats[family] = entry
        }
        return stats
    }

    private static func providerBoost(_ family: String) -> Int {
        family == "openai" ? 0 : 1
    }
}

/// One persistence path for Quick Session and an already-running saved Agent.
@MainActor
enum ModelDefaultPersistence {
    static func save(_ model: ModelInfo, agentId: String?, api: APIClient) async throws {
        let modelId = ModelSwitchPolicy.fullModelID(for: model)
        if let agentId {
            let agent = try await api.getAgent(agentId)
            guard agent.status == .active else { throw ModelDefaultSaveError.archivedAgent }
            _ = try await api.setAgentDefaultModel(
                agentId: agentId,
                version: agent.version,
                model: modelId
            )
        } else {
            try await api.setPiDefaultModel(modelId)
        }
    }
}

private enum ModelDefaultSaveError: LocalizedError {
    case archivedAgent

    var errorDescription: String? {
        "This Agent is no longer active. Choose another Agent."
    }
}
