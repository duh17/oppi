import UIKit

/// Chat's Context panel: where the context window goes, top to bottom as a request
/// fills it, the whole prompt in one text, then collapsible sections in the order the
/// prompt is built: the Base prompt (what Pi, the person, their Agent, or the provider
/// wrote), Oppi's additions, then each source (AGENTS files, Skills, tools, MCP servers,
/// extensions) with the prompt sections it adds, and the session's usage and cost. Every
/// size is in tokens, the window's unit. A provider an extension streams itself reports the
/// sections it sends: each takes the place of the group it belongs to, so a part of the prompt is
/// listed once, under the source that adds it.
///
/// The session row drives the window totals live; the breakdown comes from
/// `get_session_stats`, loaded when the panel opens and after each reload. The bar's
/// Reload button asks first, then runs the session's `/reload`, prints its outcome at
/// the top of this list, and then re-fetches those stats, so the sections show the
/// runtime the session has now. The window card follows the live session row, so
/// there is no pull to refresh.
final class ContextInspectorViewController: UIViewController, UICollectionViewDelegate {
    private let readSession: () -> Session?
    private let readWorkspace: () -> Workspace?
    private let connection: ServerConnection
    private let loadSessionStats: @MainActor () async throws -> SessionStatsSnapshot?
    /// One prompt section's text, read only when its row is opened.
    private let loadPromptSection: @MainActor (String) async throws -> String
    private let reloadSession: @MainActor () async -> ReloadOutcome
    private let reviewCommentSelectionScope: ReviewCommentSelectionScope?
    private let onClose: () -> Void

    private let collectionView: UICollectionView
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!
    private var model = Model.empty
    private var stats: SessionStatsSnapshot?
    private var statsLoading = false
    private var statsError: String?
    private var loadTask: Task<Void, Never>?
    private var themeID: ThemeID?
    private var reloadItem: UIBarButtonItem?
    /// A `/reload` this panel started and has not seen finish.
    private var isReloading = false
    /// The question the bar button put up, held weakly so it is gone once it closes.
    private weak var reloadConfirmation: UIAlertController?
    /// What the last reload reported: the panel's own notice, since the composer's
    /// toast is presented from the app root behind this sheet. Cleared by the next
    /// reload.
    private var reloadOutcome: ReloadOutcome?
    /// Why the last prompt text the person opened could not be read, shown at the top of
    /// the section they opened it from.
    private var promptReadError: (section: Section, text: String)?

    /// Open groups, kept for the app run so the panel reopens the way it was left.
    @MainActor private static var expanded: Set<Item> = []

    enum Section: String, Hashable, CaseIterable {
        case context
        /// The whole prompt in one row, above the sections that each hold a part of it.
        case wholePrompt
        /// Named apart from the window card's System prompt, which also counts Oppi's additions
        /// and the text tools, MCP servers, and extensions add.
        case basePrompt
        case oppiAdditions
        case agentsFiles
        case skills
        case tools
        case mcpServers
        case extensions
        case usage
    }

    enum UsageMetric: String, Hashable {
        case promptInput, cached, uncached, output, cost, cacheWaste
    }

    enum Item: Hashable {
        case card
        case segment(SessionContextCompositionKind)
        case freeSpace
        case onDemand
        case header(Section)
        case status(Section)
        /// The one line the last reload left, above the window card.
        case reloadStatus
        /// One prompt section, by key; a provider's reported sections are rows too.
        case promptSection(String)
        /// The whole prompt in one text: every section's, in prompt order.
        case wholePrompt
        case promptReadStatus
        case agentsFile(String)
        case skill(String)
        case toolGroup(String)
        case tool(group: String, name: String)
        case extensionResource(String)
        case usage(UsageMetric)
        case modelUsage(String)
    }

    init(
        session: @escaping () -> Session?,
        workspace: @escaping () -> Workspace?,
        connection: ServerConnection,
        reviewCommentSelectionScope: ReviewCommentSelectionScope?,
        loadSessionStats: @escaping @MainActor () async throws -> SessionStatsSnapshot?,
        loadPromptSection: @escaping @MainActor (String) async throws -> String,
        reloadSession: @escaping @MainActor () async -> ReloadOutcome,
        onClose: @escaping () -> Void
    ) {
        readSession = session
        readWorkspace = workspace
        self.connection = connection
        self.reviewCommentSelectionScope = reviewCommentSelectionScope
        self.loadSessionStats = loadSessionStats
        self.loadPromptSection = loadPromptSection
        self.reloadSession = reloadSession
        self.onClose = onClose
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: Self.layout())
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        loadTask?.cancel()
    }

    private var palette: ThemePalette {
        (themeID ?? ThemeRuntimeState.currentThemeID()).palette
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Context"
        navigationItem.largeTitleDisplayMode = .never
        // Set before the bar first draws; `updateProperties` follows theme changes.
        overrideUserInterfaceStyle = ThemeRuntimeState.currentThemeID().preferredColorScheme == .light ? .light : .dark
        let close = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.onClose()
        })
        close.accessibilityIdentifier = "chat.context.close"
        navigationItem.leftBarButtonItem = close
        let reload = UIBarButtonItem(
            image: UIImage(systemName: "arrow.clockwise"),
            primaryAction: UIAction { [weak self] _ in self?.reloadFromBarButton() }
        )
        reload.accessibilityLabel = "Reload"
        reload.accessibilityHint = "Reloads tools, extensions, skills, and prompts"
        reload.accessibilityIdentifier = "chat.context.refresh"
        navigationItem.rightBarButtonItem = reload
        reloadItem = reload

        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.delegate = self
        collectionView.accessibilityIdentifier = "chat.context.list"
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        configureDataSource()
        updateReloadButton()
        reloadStats()
    }

    override func updateProperties() {
        super.updateProperties()
        // Observation tracking re-runs this when the session row or theme changes.
        let current = AppRootEnvironment.near(self)?.themeStore.activeThemeID ?? ThemeRuntimeState.currentThemeID()
        if current != themeID {
            themeID = current
            // System cards follow the trait; match it to the palette's scheme.
            overrideUserInterfaceStyle = current.preferredColorScheme == .light ? .light : .dark
            view.backgroundColor = palette.ui.bg
            collectionView.backgroundColor = palette.ui.bg
        }
        updateReloadButton()
        rebuild(session: readSession(), workspace: readWorkspace())
    }

    /// The bar button asks before it reloads. A `/reload` keeps the conversation but
    /// rebuilds the system prompt and tool list from the files the host has now, so
    /// when anything changed the next message sends that whole conversation again
    /// without the provider's prompt cache: slower and dearer the longer the session
    /// runs.
    private func reloadFromBarButton() {
        guard !isReloading, sessionCanReload else { return }
        // The button stays enabled over its own question; a second tap must not stack
        // a second alert.
        guard reloadConfirmation == nil else { return }
        reloadConfirmation = Confirmation(
            title: "Reload this session?",
            message: reloadConfirmationMessage,
            actionTitle: "Reload",
            style: .alert,
            isDestructive: false,
            prefersAction: true,
            actionIdentifier: "chat.context.reload.confirm"
        ).present(from: self, anchor: nil) { [weak self] in
            self?.reloadConfirmed()
        }
    }

    /// The question's message, naming the conversation's size when the session
    /// reports one: that is what the next message re-reads without a cache.
    private var reloadConfirmationMessage: String {
        guard let tokens = readSession()?.contextTokens else {
            return String(
                localized: "Reloads extensions, skills, instructions, and settings. The conversation stays. If any of them changed, your next message re-reads the whole conversation without the prompt cache, so it is slower and costs more."
            )
        }
        return String(
            localized: "Reloads extensions, skills, instructions, and settings. The conversation stays. If any of them changed, your next message re-reads the whole conversation (\(SessionFormatting.tokenCount(tokens)) tokens) without the prompt cache, so it is slower and costs more."
        )
    }

    /// The reload the question confirmed: the session's own `/reload`, then the stats
    /// that reload changes.
    private func reloadConfirmed() {
        isReloading = true
        // The line belongs to the reload that finished; a new one retires it.
        reloadOutcome = nil
        updateReloadButton()
        rebuild()
        // Read the closure before the task: a panel that closes mid-reload is not
        // kept alive until the command returns, and a closed one fetches no stats.
        let reload = reloadSession
        Task { [weak self] in
            let outcome = await reload()
            guard let self else { return }
            isReloading = false
            updateReloadButton()
            showReloadOutcome(outcome)
            // Whatever happened, the runtime may have changed: read the stats again.
            reloadStats()
        }
    }

    /// Reload runs while this sheet covers the chat, so neither the toast nor the
    /// timeline behind it is reachable: the panel shows the result itself and hands
    /// the same words to VoiceOver. The line stays until the next reload.
    private func showReloadOutcome(_ outcome: ReloadOutcome) {
        reloadOutcome = outcome
        rebuild()
        // A sheet that is already leaving still holds `self` until the dismissal
        // finishes; announcing then would speak over the chat it returned to.
        guard let text = reloadStatusText, viewIfLoaded?.window != nil else { return }
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    /// A failure reads as a warning, the colour the stats error already uses.
    private var reloadStatusIsFailure: Bool {
        switch reloadOutcome {
        case .failed?: true
        default: false
        }
    }

    private var reloadStatusText: String? {
        switch reloadOutcome {
        case nil: nil
        case .reloaded?: ChatActionHandler.reloadSuccessMessage
        case .failed(let message)?: message
        }
    }

    /// The server reloads only an idle runtime: it refuses whenever the session is
    /// not `.ready`, which covers starting, streaming, stopping, stopped, and a
    /// failed runtime. A refusal would land on the timeline behind this sheet, so
    /// the button does not offer what the server would reject.
    private var sessionCanReload: Bool {
        readSession()?.status == .ready
    }

    private func updateReloadButton() {
        reloadItem?.isEnabled = !isReloading && sessionCanReload
    }

    private func reloadStats() {
        loadTask?.cancel()
        statsLoading = true
        statsError = nil
        rebuild()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let loaded = try await loadSessionStats()
                guard !Task.isCancelled else { return }
                stats = loaded
            } catch {
                guard !Task.isCancelled else { return }
                stats = nil
                statsError = error.localizedDescription
            }
            statsLoading = false
            rebuild()
        }
    }

    // MARK: - Model

    /// Everything a cell paints, rebuilt from the session row and the loaded stats.
    private struct Model {
        var usage: ContextUsageSnapshot
        var segments: [SessionContextCompositionSegment]
        var freeSpace: Int
        var onDemandCount: Int
        var onDemandTokens: Int
        var promptSections: [ContextPromptSectionSnapshot]
        /// Each prompt section under what adds it.
        var prompt: ContextPromptPlacement
        /// The whole prompt's size in tokens, as the server estimates the prompt the model got
        /// for the window card's split.
        var promptTokens: Int
        /// The saved Agent the session launched with; its page holds the switches for
        /// what the Agent chose.
        var agentId: String?
        var agentsFiles: [ContextFileTokenSnapshot]
        var skills: [SessionResourceSnapshot]
        var toolGroups: [ContextToolGroup]
        var mcpGroups: [ContextToolGroup]
        var extensions: [SessionResourceSnapshot]
        var tools: [ContextToolSnapshot]
        var usageStats: SessionStatsSnapshot?
        /// The session runs on the host, so the paths it reports are host paths. A sandbox
        /// (or a workspace not loaded yet) reports guest paths, and a host read of one would
        /// follow links the guest planted, so nothing here opens on the host then.
        var isHostSession: Bool
        var skillCwd: String?

        static let empty = Self(
            usage: ContextUsageSnapshot(tokens: nil, window: nil),
            segments: [], freeSpace: 0, onDemandCount: 0, onDemandTokens: 0,
            promptSections: [], prompt: ContextPromptPlacement(), promptTokens: 0, agentId: nil, agentsFiles: [], skills: [], toolGroups: [], mcpGroups: [], extensions: [],
            tools: [], usageStats: nil, isHostSession: false, skillCwd: nil
        )

        var groupsByID: [String: ContextToolGroup] {
            Dictionary(uniqueKeysWithValues: (toolGroups + mcpGroups).map { ($0.id, $0) })
        }
    }

    private var lastSession: Session?
    private var lastWorkspace: Workspace?

    private func rebuild(session: Session?, workspace: Workspace?) {
        lastSession = session
        lastWorkspace = workspace
        rebuild()
    }

    private func rebuild() {
        let session = lastSession
        let usage = ContextUsageSnapshot(
            tokens: session?.contextTokens,
            window: session?.contextWindow ?? session?.model.flatMap(inferContextWindow(from:))
        )
        let composition = stats?.contextComposition
        let segments = composition.map {
            SessionContextCompositionProjection.segments(
                totalContextTokens: usage.usedTokens,
                contextWindow: usage.window,
                composition: $0
            )
        } ?? []
        let reserve = segments.first { $0.kind == .compactionReserve }?.tokens ?? 0
        let tools = composition?.tools ?? []
        let onDemand = tools.filter { !$0.inContext }
        let groups = ContextToolGroup.groups(tools)
        let toolGroups = groups.filter { $0.kind != .mcp }
        let extensions = (stats?.loadedResources?.extensions ?? [])
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let promptSections = composition?.promptSections ?? []
        model = Model(
            usage: usage,
            segments: segments,
            freeSpace: max(usage.windowTokens - usage.usedTokens - reserve, 0),
            onDemandCount: onDemand.count,
            onDemandTokens: onDemand.reduce(0) { $0 + $1.tokens },
            promptSections: promptSections,
            prompt: ContextPromptPlacement(promptSections, toolGroups: toolGroups, extensions: extensions),
            promptTokens: composition?.piSystemPromptTokens ?? 0,
            agentId: session?.launch?.agentId.flatMap { $0.isEmpty ? nil : $0 },
            agentsFiles: composition?.agentsFiles ?? [],
            skills: (stats?.loadedResources?.skills ?? []).sorted { $0.name < $1.name },
            toolGroups: toolGroups,
            mcpGroups: groups.filter { $0.kind == .mcp },
            extensions: extensions,
            tools: tools,
            usageStats: stats ?? session.map(SessionStatsSnapshot.fallback(from:)),
            isHostSession: lastWorkspace?.runtime == .host,
            skillCwd: lastWorkspace?.runtime == .host ? lastWorkspace?.hostMount : nil
        )
        applySnapshot()
    }

    // MARK: - Layout and data source

    private static func layout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { sectionIndex, environment in
            var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            config.backgroundColor = .clear
            // The window card heads the first section and the whole prompt's row is the
            // second; every other section opens with its own collapsible header row.
            let headed = Section.allCases.indices.contains(sectionIndex)
                && ![.context, .wholePrompt].contains(Section.allCases[sectionIndex])
            config.headerMode = headed ? .firstItemInSection : .none
            return .list(using: config, layoutEnvironment: environment)
        }
    }

    private func configureDataSource() {
        let card = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, _ in
            guard let self else { return }
            cell.contentConfiguration = cardConfiguration()
            cell.accessibilityIdentifier = "chat.context.card"
        }
        let row = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            self?.configure(cell, item: item)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, item in
            if case .card = item {
                return collectionView.dequeueConfiguredReusableCell(using: card, for: indexPath, item: item)
            }
            return collectionView.dequeueConfiguredReusableCell(using: row, for: indexPath, item: item)
        }
        dataSource.sectionSnapshotHandlers.willExpandItem = { item in
            Self.expanded.insert(item)
        }
        dataSource.sectionSnapshotHandlers.willCollapseItem = { item in
            Self.expanded.remove(item)
        }
    }

    private func applySnapshot() {
        guard dataSource != nil else { return }
        for section in Section.allCases {
            var snapshot = NSDiffableDataSourceSectionSnapshot<Item>()
            switch section {
            case .context:
                snapshot.append(contextItems())
            case .wholePrompt:
                if !model.prompt.wholePrompt.isEmpty {
                    snapshot.append(promptReadError?.section == .wholePrompt ? [.promptReadStatus, .wholePrompt] : [.wholePrompt])
                }
            default:
                let header = Item.header(section)
                snapshot.append([header])
                let children = childItems(for: section)
                snapshot.append(children.map(\.item), to: header)
                for child in children where !child.grandchildren.isEmpty {
                    snapshot.append(child.grandchildren, to: child.item)
                }
                let openable = Set(snapshot.items)
                snapshot.expand(Self.expanded.filter { openable.contains($0) }.map { $0 })
                // An extension's row opens its page rather than folding, so the prompt
                // sections it adds stay open under it.
                snapshot.expand(children.filter { child in
                    if case .extensionResource = child.item { !child.grandchildren.isEmpty } else { false }
                }.map(\.item))
            }
            dataSource.apply(snapshot, to: section, animatingDifferences: false)
        }
        // Items keep their identity across loads; repaint them with the new model.
        var whole = dataSource.snapshot()
        whole.reconfigureItems(whole.itemIdentifiers)
        dataSource.apply(whole, animatingDifferences: false)
    }

    private func contextItems() -> [Item] {
        var items: [Item] = []
        if reloadStatusText != nil {
            items.append(.reloadStatus)
        }
        items.append(.card)
        items += model.segments.map { .segment($0.kind) }
        if model.usage.windowTokens > 0, !model.segments.isEmpty {
            items.append(.freeSpace)
        }
        if model.onDemandCount > 0 {
            items.append(.onDemand)
        }
        if model.segments.isEmpty, needsStatusRow {
            items.append(.status(.context))
        }
        return items
    }

    private var needsStatusRow: Bool {
        statsLoading || statsError != nil || stats != nil
    }

    /// A section's rows: the prompt sections its source adds first, then the source's own
    /// rows. A tool group or an extension holds the prompt sections it adds itself.
    private func childItems(for section: Section) -> [(item: Item, grandchildren: [Item])] {
        let prompt = model.prompt
        func rows(_ sections: [ContextPromptSectionSnapshot]) -> [Item] {
            sections.map { .promptSection($0.key) }
        }
        func leaves(_ items: [Item]) -> [(item: Item, grandchildren: [Item])] {
            items.map { ($0, []) }
        }
        var children: [(item: Item, grandchildren: [Item])]
        switch section {
        case .context, .wholePrompt:
            return []
        case .basePrompt:
            children = leaves(rows(prompt.basePrompt))
        case .oppiAdditions:
            children = leaves(rows(prompt.oppiAdditions))
        case .agentsFiles:
            children = leaves(rows(prompt.agentsFiles) + model.agentsFiles.map { .agentsFile($0.path) })
        case .skills:
            children = leaves(rows(prompt.skills) + model.skills.map { .skill($0.name) })
        case .tools:
            children = groupItems(model.toolGroups)
        case .mcpServers:
            children = leaves(rows(prompt.mcpServers)) + groupItems(model.mcpGroups)
        case .extensions:
            children = leaves(rows(prompt.extensions))
            for resource in model.extensions {
                children.append((.extensionResource(resource.id), rows(prompt.extensionRows[resource.id] ?? [])))
            }
        case .usage:
            return usageItems().map { ($0, []) }
        }
        if children.isEmpty { return [(.status(section), [])] }
        if promptReadError?.section == section {
            children.insert((.promptReadStatus, []), at: 0)
        }
        // A diffable snapshot traps on a repeated item; keep the first of any repeat.
        var seen = Set<Item>()
        return children.filter { seen.insert($0.item).inserted }
    }

    private func groupItems(_ groups: [ContextToolGroup]) -> [(item: Item, grandchildren: [Item])] {
        groups.map { group in
            var seen = Set<String>()
            let tools = group.tools.filter { seen.insert($0.name).inserted }
            let guidance = (model.prompt.toolGroups[group.id] ?? []).map { Item.promptSection($0.key) }
            return (.toolGroup(group.id), guidance + tools.map { Item.tool(group: group.id, name: $0.name) })
        }
    }

    private func usageItems() -> [Item] {
        guard let stats = model.usageStats else { return [.status(.usage)] }
        var items: [Item] = [.usage(.promptInput), .usage(.cached), .usage(.uncached), .usage(.output), .usage(.cost)]
        if let waste = stats.cacheWaste, waste.missedTokens > 0 {
            items.append(.usage(.cacheWaste))
        }
        if stats.modelBreakdown.count > 1 {
            items += stats.modelBreakdown.map { .modelUsage($0.id) }
        }
        return items
    }

    // MARK: - Cells

    private func cardConfiguration() -> ContextWindowCardConfiguration {
        let palette = palette
        let usage = model.usage
        let window = Double(usage.windowTokens)
        var segments: [ContextWindowCardConfiguration.Segment] = []
        if window > 0 {
            segments = model.segments.map { segment in
                .init(
                    color: color(for: segment.kind),
                    fraction: Double(segment.tokens) / window,
                    isReserve: segment.kind == .compactionReserve
                )
            }
            if segments.isEmpty, let progress = usage.progress {
                segments = [.init(color: palette.ui.blue, fraction: progress, isReserve: false)]
            }
        }
        let percentColor: UIColor = switch usage.progress ?? 0 {
        case 0.9...: palette.ui.red
        case 0.7...: palette.ui.orange
        default: palette.ui.comment
        }
        let usageText: String = if let tokens = usage.tokens, usage.windowTokens > 0 {
            "\(SessionFormatting.tokenCount(tokens)) of \(SessionFormatting.tokenCount(usage.windowTokens)) tokens"
        } else if usage.windowTokens > 0 {
            "Usage unknown until the next response, for example right after compaction."
        } else {
            "Context window unknown."
        }
        return ContextWindowCardConfiguration(
            percentText: usage.progress == nil ? "" : "\(Self.percent(usage.usedTokens, of: usage.windowTokens)) used",
            percentColor: percentColor,
            usageText: usageText,
            segments: segments,
            foreground: palette.ui.fg,
            secondary: palette.ui.comment,
            track: palette.ui.comment.withAlphaComponent(0.2),
            accessibilityLabel: usage.accessibilityLabel
        )
    }

    /// The one footnote line every status row paints, shared so the stats rows and
    /// the reload line cannot drift apart. A line can be long (a reload failure carries
    /// the server's own message), so it wraps to a second line.
    private func statusRow(_ cell: UICollectionViewListCell, text: String, isWarning: Bool) {
        var content = UIListContentConfiguration.cell()
        content.text = text
        content.textProperties.font = .preferredFont(forTextStyle: .footnote)
        content.textProperties.color = isWarning ? palette.ui.orange : palette.ui.comment
        content.textProperties.numberOfLines = 2
        cell.contentConfiguration = content
    }

    private func configure(_ cell: UICollectionViewListCell, item: Item) {
        let palette = palette
        cell.accessories = []
        cell.accessibilityIdentifier = nil
        cell.accessibilityTraits = []
        cell.accessibilityValue = nil
        switch item {
        case .card:
            return
        case .header(let section):
            var content = UIListContentConfiguration.header()
            content.text = headerTitle(section)
            content.textProperties.color = palette.ui.fg
            cell.contentConfiguration = content
            var accessories: [UICellAccessory] = []
            if let summary = headerSummary(section) {
                accessories.append(.label(text: summary, options: .init(tintColor: palette.ui.comment)))
            }
            accessories.append(.outlineDisclosure(options: .init(style: .header)))
            cell.accessories = accessories
            cell.accessibilityIdentifier = "chat.context.section.\(section.rawValue)"
        case .segment(let kind):
            guard let segment = model.segments.first(where: { $0.kind == kind }) else { return }
            legendRow(
                cell,
                symbol: "circle.fill",
                tint: color(for: kind),
                title: segment.label,
                detail: segment.detail,
                tokens: segment.tokens,
                share: true
            )
            cell.accessibilityIdentifier = "chat.context.segment.\(kind.rawValue)"
        case .freeSpace:
            legendRow(cell, symbol: "circle", tint: palette.ui.comment, title: "Free space", tokens: model.freeSpace, share: true)
            cell.accessibilityIdentifier = "chat.context.segment.free"
        case .onDemand:
            legendRow(
                cell,
                symbol: "circle.dashed",
                tint: palette.ui.comment,
                title: "Loaded on demand (\(model.onDemandCount))",
                tokens: model.onDemandTokens,
                share: false
            )
            cell.accessibilityIdentifier = "chat.context.segment.onDemand"
        case .status(let section):
            statusRow(
                cell,
                text: statusText(section),
                isWarning: statsError != nil && stats == nil && section != .usage
            )
        case .reloadStatus:
            guard let text = reloadStatusText else { return }
            statusRow(cell, text: text, isWarning: reloadStatusIsFailure)
            cell.accessibilityIdentifier = "chat.context.reloadStatus"
        case .promptReadStatus:
            guard let promptReadError else { return }
            statusRow(cell, text: promptReadError.text, isWarning: true)
        case .promptSection(let key):
            guard let section = model.promptSections.first(where: { $0.key == key }) else { return }
            promptSectionRow(cell, section: section)
        case .wholePrompt:
            wholePromptRow(cell)
        case .agentsFile(let path):
            guard let file = model.agentsFiles.first(where: { $0.path == path }) else { return }
            var content = UIListContentConfiguration.cell()
            content.text = Self.displayPath(file.path)
            content.textProperties.font = .preferredFont(forTextStyle: .subheadline)
            content.textProperties.color = palette.ui.fg
            content.textProperties.numberOfLines = 2
            cell.contentConfiguration = content
            cell.accessories = [tokenLabel(file.tokens)] + (opensOnHost(file.path) ? [.disclosureIndicator()] : [])
            cell.accessibilityIdentifier = "chat.context.agentsFile"
        case .skill(let name):
            guard let skill = model.skills.first(where: { $0.name == name }) else { return }
            var content = UIListContentConfiguration.subtitleCell()
            content.text = skill.name
            content.secondaryText = skill.description ?? "No description available"
            content.textProperties.color = palette.ui.fg
            content.secondaryTextProperties.color = palette.ui.comment
            content.secondaryTextProperties.numberOfLines = 2
            cell.contentConfiguration = content
            cell.accessories = [tokenLabel(Self.skillPromptTokens(skill), approximate: true)]
                + (model.isHostSession ? [.disclosureIndicator()] : [])
            cell.accessibilityIdentifier = "chat.context.skill.\(skill.name)"
        case .toolGroup(let id):
            guard let group = model.groupsByID[id] else { return }
            var content = UIListContentConfiguration.subtitleCell()
            content.text = Self.groupTitle(group)
            content.secondaryText = Self.groupDetail(group)
            content.textProperties.color = palette.ui.fg
            content.secondaryTextProperties.color = palette.ui.comment
            cell.contentConfiguration = content
            cell.accessories = [
                tokenLabel(group.inContextTokens + group.onDemandTokens),
                .outlineDisclosure(options: .init(style: .cell)),
            ]
            cell.accessibilityIdentifier = "chat.context.toolGroup"
        case .tool(let groupID, let name):
            guard let tool = model.groupsByID[groupID]?.tools.first(where: { $0.name == name }) else { return }
            var content = UIListContentConfiguration.subtitleCell()
            content.text = tool.name
            content.textProperties.font = .monospacedSystemFont(
                ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize,
                weight: .regular
            )
            content.textProperties.color = palette.ui.fg
            content.secondaryText = tool.inContext ? nil : "On demand"
            content.secondaryTextProperties.color = palette.ui.comment
            cell.contentConfiguration = content
            cell.accessories = [tokenLabel(tool.tokens)]
        case .extensionResource(let id):
            guard let resource = model.extensions.first(where: { $0.id == id }) else { return }
            let tools = tools(of: resource)
            var content = UIListContentConfiguration.subtitleCell()
            content.text = resource.name
            content.secondaryText = tools.isEmpty
                ? (resource.path.isEmpty ? nil : Self.displayPath(resource.path))
                : Self.toolCountDetail(tools)
            content.textProperties.color = palette.ui.fg
            content.secondaryTextProperties.color = palette.ui.comment
            content.secondaryTextProperties.numberOfLines = 2
            cell.contentConfiguration = content
            cell.accessories = [.disclosureIndicator()]
            cell.accessibilityIdentifier = "chat.context.extension.\(resource.name)"
        case .usage(let metric):
            guard let stats = model.usageStats else { return }
            usageRow(cell, metric: metric, stats: stats)
        case .modelUsage(let id):
            guard let usage = model.usageStats?.modelBreakdown.first(where: { $0.id == id }) else { return }
            var content = UIListContentConfiguration.subtitleCell()
            content.text = usage.model
            let tokens = "\(SessionFormatting.tokenCount(usage.tokens)) tokens"
            content.secondaryText = usage.provider.map { $0.isEmpty ? tokens : "\($0) · \(tokens)" } ?? tokens
            content.textProperties.color = palette.ui.fg
            content.secondaryTextProperties.color = palette.ui.comment
            cell.contentConfiguration = content
            cell.accessories = [.label(text: SessionFormatting.costString(usage.cost), options: .init(tintColor: palette.ui.fg))]
        }
    }

    /// One part of the window card's legend: its colour, its name, and its size. A part whose name
    /// leaves what it holds open says so on a second line, with its size beside both.
    private func legendRow(
        _ cell: UICollectionViewListCell,
        symbol: String,
        tint: UIColor,
        title: String,
        detail: String? = nil,
        tokens: Int,
        share: Bool
    ) {
        var content = detail == nil ? UIListContentConfiguration.valueCell() : .subtitleCell()
        content.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .bold))
        content.imageProperties.tintColor = tint
        content.imageProperties.reservedLayoutSize = CGSize(width: 14, height: 14)
        content.text = title
        content.textProperties.color = palette.ui.fg
        let tokenText = SessionFormatting.tokenCount(tokens)
        let size = share && model.usage.windowTokens > 0
            ? "\(tokenText)  \(Self.percent(tokens, of: model.usage.windowTokens))"
            : tokenText
        let sizeFont = UIFont.monospacedDigitSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize,
            weight: .regular
        )
        if let detail {
            content.secondaryText = detail
            content.secondaryTextProperties.font = .preferredFont(forTextStyle: .footnote)
            content.secondaryTextProperties.color = palette.ui.comment
            content.textToSecondaryTextVerticalPadding = 3
            cell.accessories = [.label(text: size, options: .init(tintColor: palette.ui.comment, font: sizeFont))]
            // A label accessory reaches no assistive technology; the value cell's size does, so
            // hand VoiceOver the same size here.
            cell.accessibilityValue = size
        } else {
            content.secondaryText = size
            content.secondaryTextProperties.color = palette.ui.comment
            content.secondaryTextProperties.font = sizeFont
        }
        cell.contentConfiguration = content
    }

    private func usageRow(_ cell: UICollectionViewListCell, metric: UsageMetric, stats: SessionStatsSnapshot) {
        let tokens = stats.tokens
        var content = UIListContentConfiguration.valueCell()
        content.textProperties.color = palette.ui.fg
        content.secondaryTextProperties.color = palette.ui.comment
        switch metric {
        case .promptInput:
            content.text = "Prompt input"
            content.secondaryText = SessionFormatting.tokenCount(tokens.promptInput)
        case .cached:
            content.text = "Cached"
            let hit = tokens.cacheHitRate.map { String(format: " · %.1f%% hit", $0 * 100) } ?? ""
            content.secondaryText = "\(SessionFormatting.tokenCount(tokens.cacheRead))\(hit)"
        case .uncached:
            content.text = "Uncached"
            let written = tokens.cacheWrite > 0 ? " · \(SessionFormatting.tokenCount(tokens.cacheWrite)) written" : ""
            content.secondaryText = "\(SessionFormatting.tokenCount(tokens.uncachedInput))\(written)"
        case .output:
            content.text = "Output"
            content.secondaryText = SessionFormatting.tokenCount(tokens.output)
        case .cost:
            content.text = "Total cost"
            content.secondaryText = SessionFormatting.costString(stats.cost)
            content.secondaryTextProperties.color = palette.ui.fg
        case .cacheWaste:
            guard let waste = stats.cacheWaste else { return }
            var subtitle = UIListContentConfiguration.subtitleCell()
            subtitle.image = UIImage(systemName: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90")
            subtitle.imageProperties.tintColor = palette.ui.orange
            subtitle.text = "Cache re-billed"
            subtitle.secondaryText = Self.cacheWasteDetail(waste)
            subtitle.textProperties.color = palette.ui.fg
            subtitle.secondaryTextProperties.color = palette.ui.comment
            cell.contentConfiguration = subtitle
            return
        }
        cell.contentConfiguration = content
    }

    /// `unit`: the size names its unit, for the one row the others follow.
    private func tokenLabel(_ tokens: Int, approximate: Bool = false, unit: Bool = false) -> UICellAccessory {
        let count = (approximate ? "~" : "") + SessionFormatting.tokenCount(tokens)
        let text = unit ? String(localized: "\(count) tokens") : count
        return .label(text: text, options: .init(tintColor: palette.ui.comment, font: .monospacedDigitSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize,
            weight: .regular
        )))
    }

    private func color(for kind: SessionContextCompositionKind) -> UIColor {
        let palette = palette
        return switch kind {
        case .systemPrompt: palette.ui.purple
        case .agentsFiles: palette.ui.cyan
        case .skills: palette.ui.yellow
        case .messages: palette.ui.blue
        case .tools: palette.ui.orange
        case .mcpTools: palette.ui.green
        case .compactionReserve: palette.ui.comment
        }
    }

    // MARK: - Copy

    private func headerTitle(_ section: Section) -> String {
        switch section {
        case .context: "Context window"
        case .wholePrompt: "Whole prompt"
        case .basePrompt: "Base prompt"
        case .oppiAdditions: "Oppi additions"
        case .agentsFiles: "AGENTS files"
        case .skills: "Skills"
        case .tools: "Tools"
        case .mcpServers: "MCP servers"
        case .extensions: "Extensions"
        case .usage: "Session usage"
        }
    }

    private func headerSummary(_ section: Section) -> String? {
        switch section {
        case .context, .wholePrompt:
            return nil
        case .basePrompt:
            return Self.promptSummary(model.prompt.basePrompt)
        case .oppiAdditions:
            return Self.promptSummary(model.prompt.oppiAdditions)
        case .agentsFiles:
            guard !model.agentsFiles.isEmpty else { return nil }
            return "\(model.agentsFiles.count) · \(SessionFormatting.tokenCount(model.agentsFiles.reduce(0) { $0 + $1.tokens }))"
        case .skills:
            guard !model.skills.isEmpty else { return nil }
            let tokens = stats?.contextComposition?.skillsListingTokens ?? 0
            return tokens > 0
                ? "\(model.skills.count) · \(SessionFormatting.tokenCount(tokens))"
                : "\(model.skills.count)"
        case .tools:
            return Self.sectionToolSummary(model.toolGroups.flatMap(\.tools))
        case .mcpServers:
            guard !model.mcpGroups.isEmpty else { return nil }
            let tools = model.mcpGroups.reduce(0) { $0 + $1.tools.count }
            return "\(model.mcpGroups.count) · \(tools) tools"
        case .extensions:
            return model.extensions.isEmpty ? nil : "\(model.extensions.count)"
        case .usage:
            return model.usageStats.map { SessionFormatting.costString($0.cost) }
        }
    }

    private func statusText(_ section: Section) -> String {
        if stats == nil {
            if statsLoading { return "Loading…" }
            if let statsError { return "Breakdown unavailable: \(statsError)" }
        }
        let unreported = "This session's runtime does not report its prompt sections."
        return switch section {
        case .context: "No breakdown for this session yet."
        case .wholePrompt, .basePrompt: unreported
        // Every text Oppi adds is off until turned on: the Docs and CLI hints and the Mobile
        // Output Guide (Server Settings), and a sandbox's note on the host extension tools it
        // was given.
        case .oppiAdditions: model.promptSections.isEmpty
            ? unreported
            : "None. Oppi adds nothing to the prompt unless you turn it on."
        case .agentsFiles: "No AGENTS files loaded."
        case .skills: "No skills loaded."
        case .tools: "This session's runtime does not report its tools."
        case .mcpServers: "No MCP servers."
        case .extensions: "No extensions loaded."
        case .usage: "Session usage is not available yet."
        }
    }

    private static func sectionToolSummary(_ tools: [ContextToolSnapshot]) -> String? {
        guard !tools.isEmpty else { return nil }
        let inContext = tools.filter(\.inContext)
        return "\(inContext.count) · \(SessionFormatting.tokenCount(inContext.reduce(0) { $0 + $1.tokens }))"
    }

    private static func groupTitle(_ group: ContextToolGroup) -> String {
        group.kind == .builtIn ? "Built-in" : group.name
    }

    private static func groupDetail(_ group: ContextToolGroup) -> String {
        var parts: [String] = []
        if group.inContextCount > 0 { parts.append("\(group.inContextCount) in context") }
        if group.onDemandCount > 0 { parts.append("\(group.onDemandCount) on demand") }
        return parts.joined(separator: " · ")
    }

    static func toolCountDetail(_ tools: [ContextToolSnapshot]) -> String {
        let tokens = tools.reduce(0) { $0 + $1.tokens }
        let noun = tools.count == 1 ? "tool" : "tools"
        return "\(tools.count) \(noun) · \(SessionFormatting.tokenCount(tokens))"
    }

    /// Share of the context window, one decimal: what the legend's right column shows.
    static func percent(_ tokens: Int, of window: Int) -> String {
        guard window > 0 else { return "" }
        return String(format: "%.1f%%", Double(tokens) / Double(window) * 100)
    }

    /// Host paths under a home folder read as `~/…`.
    static func displayPath(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 3, parts[0].isEmpty, parts[1] == "Users" || parts[1] == "home" else { return path }
        return "~/" + parts.dropFirst(3).joined(separator: "/")
    }

    private static func cacheWasteDetail(_ waste: SessionCacheWasteSnapshot) -> String {
        let misses = waste.missCount == 1 ? "1 miss" : "\(waste.missCount) misses"
        let cost = waste.missedCost >= 0.0005
            ? ", about \(SessionFormatting.costString(waste.missedCost)) extra"
            : ""
        return "\(SessionFormatting.tokenCount(waste.missedTokens)) tokens across \(misses)\(cost)."
    }

    /// The `<skill>` entry the Skills list adds to the system prompt for one Skill.
    private static func skillPromptTokens(_ skill: SessionResourceSnapshot) -> Int {
        let snippet = """
          <skill>
            <name>\(skill.name)</name>
            <description>\(skill.description ?? "")</description>
            <location>\(skill.path)</location>
          </skill>
        """
        return max(1, Int(ceil(Double(snippet.count) / 4.0)))
    }

    private func tools(of resource: SessionResourceSnapshot) -> [ContextToolSnapshot] {
        model.tools.filter { tool in
            tool.sourceKind == .piExtension
                && (resource.path.isEmpty ? tool.sourceName == resource.name : tool.sourcePath == resource.path)
        }
    }

    // MARK: - Selection

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        switch dataSource.itemIdentifier(for: indexPath) {
        case .header, .toolGroup, .extensionResource, .wholePrompt: true
        case .promptSection(let key):
            // A row opens what the server recorded for it; one with no size has no text to read.
            model.promptSections.first { $0.key == key }?.chars != nil
        case .skill: model.isHostSession
        case .agentsFile(let path): opensOnHost(path)
        default: false
        }
    }

    /// A path the host file viewer can open for this session: a host session's
    /// absolute or home-relative path. Host reads have no working directory.
    private func opensOnHost(_ path: String) -> Bool {
        model.isHostSession && Self.isHostReadablePath(path)
    }

    /// One line, and absolute or under `~/`: the paths a host-origin read resolves.
    static func isHostReadablePath(_ path: String) -> Bool {
        !path.contains(where: \.isNewline) && (path.hasPrefix("/") || path.hasPrefix("~/"))
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        switch item {
        case .header, .toolGroup:
            toggle(item, at: indexPath)
        case .promptSection(let key):
            guard let section = dataSource.sectionIdentifier(for: indexPath.section) else { return }
            openPrompt([key], title: key, from: section)
        case .wholePrompt:
            openPrompt(model.prompt.wholePrompt, title: String(localized: "Whole prompt"), from: .wholePrompt)
        case .skill(let name):
            openSkill(name)
        case .agentsFile(let path):
            openHostFile(path)
        case .extensionResource(let id):
            openExtension(id)
        default:
            break
        }
    }

    private func toggle(_ item: Item, at indexPath: IndexPath) {
        guard let section = dataSource.sectionIdentifier(for: indexPath.section) else { return }
        var snapshot = dataSource.snapshot(for: section)
        if snapshot.isExpanded(item) {
            snapshot.collapse([item])
            Self.expanded.remove(item)
        } else {
            snapshot.expand([item])
            Self.expanded.insert(item)
        }
        dataSource.apply(snapshot, to: section, animatingDifferences: true)
    }

    private func openSkill(_ name: String) {
        guard let root = AppRootEnvironment.near(self) else {
            assertionFailure("Context panel push needs appRootEnvironment")
            return
        }
        let page = SkillDetailViewController(
            skillName: name,
            cwd: model.skillCwd,
            connection: connection,
            root: root,
            reviewCommentSelectionScope: reviewCommentSelectionScope,
            sourceSessionId: readSession()?.id
        )
        Router.push(page, from: self)
    }

    private func openHostFile(_ path: String) {
        let fileName = (path as NSString).lastPathComponent
        let viewer = FileViewerViewController(
            configuration: .init(
                workspaceId: "",
                serverId: connection.currentServerId,
                filePath: path,
                fileName: fileName,
                title: fileName,
                source: .hostFile,
                reviewCommentSelectionScope: reviewCommentSelectionScope
            ),
            services: .init(connection: connection)
        )
        Router.push(viewer, from: self)
    }

    private func openExtension(_ id: String) {
        guard let resource = model.extensions.first(where: { $0.id == id }) else { return }
        let page = SessionExtensionContextViewController(
            resource: resource,
            tools: tools(of: resource),
            isHostSession: model.isHostSession,
            openHostFile: { [weak self] path in self?.openHostFile(path) },
            editWithOppi: { [weak self] in self?.editExtension(resource) }
        )
        Router.push(page, from: self)
    }

    // MARK: - Prompt

    /// One prompt section: its key, where it comes from, its size, and a link to the
    /// screen that controls it. A provider row with no size is one line: the extension that
    /// streams the provider rewrote the prompt and did not report what it sent.
    private func promptSectionRow(_ cell: UICollectionViewListCell, section: ContextPromptSectionSnapshot) {
        cell.accessibilityIdentifier = "chat.context.prompt.\(section.key)"
        guard let chars = section.chars else {
            statusRow(cell, text: Self.promptOverlayText(section), isWarning: false)
            return
        }
        // A readable name over a tag: the source's colour (the window card's colour for the
        // same part), its kind, and what names it in the prompt.
        let tint = promptColor(section)
        var content = UIListContentConfiguration.subtitleCell()
        content.image = UIImage(systemName: "circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .bold))
        content.imageProperties.tintColor = tint
        content.imageProperties.reservedLayoutSize = CGSize(width: 14, height: 14)
        content.text = Self.promptTitle(section)
        content.textProperties.color = palette.ui.fg
        content.textProperties.numberOfLines = 1
        content.secondaryAttributedText = promptTag(section, tint: tint)
        content.secondaryTextProperties.numberOfLines = 1
        content.textToSecondaryTextVerticalPadding = 3
        cell.contentConfiguration = content
        var accessories = [promptSizeLabel(Self.promptSizeText(chars, signed: section.sourceKind == .extensions))]
        if let control = Self.promptControl(for: section, agentId: model.agentId, hasWorkspace: lastWorkspace != nil) {
            accessories.append(.customView(configuration: .init(
                customView: promptControlButton(control, key: section.key),
                placement: .trailing(),
                reservedLayoutWidth: .actual
            )))
        }
        accessories.append(.disclosureIndicator())
        cell.accessories = accessories
    }

    /// The whole prompt as the model gets it: every section's text below, in prompt order. Its
    /// size names its unit, the window card's, which every size under it shares.
    private func wholePromptRow(_ cell: UICollectionViewListCell) {
        var content = UIListContentConfiguration.subtitleCell()
        content.image = UIImage(systemName: "text.alignleft", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold))
        content.imageProperties.tintColor = palette.ui.fg
        content.imageProperties.reservedLayoutSize = CGSize(width: 14, height: 14)
        content.text = String(localized: "Whole prompt")
        content.textProperties.color = palette.ui.fg
        content.secondaryText = String(localized: "Every section below, in prompt order")
        content.secondaryTextProperties.font = .preferredFont(forTextStyle: .footnote)
        content.secondaryTextProperties.color = palette.ui.comment
        content.textToSecondaryTextVerticalPadding = 3
        cell.contentConfiguration = content
        cell.accessories = [
            tokenLabel(model.promptTokens, unit: true),
            .disclosureIndicator(),
        ]
        cell.accessibilityIdentifier = "chat.context.wholePrompt"
    }

    /// A prompt row's size, one width for every size, so the sizes and switch icons line up
    /// in columns.
    private func promptSizeLabel(_ text: String) -> UICellAccessory {
        let size = UIFont.preferredFont(forTextStyle: .footnote).pointSize
        return .label(text: text, options: .init(
            reservedLayoutWidth: .custom(size * 3.6),
            tintColor: palette.ui.comment,
            font: .monospacedDigitSystemFont(ofSize: size, weight: .regular)
        ))
    }

    /// The tag under a row's name: its kind in the source's colour, then what else names it.
    private func promptTag(_ section: ContextPromptSectionSnapshot, tint: UIColor) -> NSAttributedString {
        let footnote = UIFont.preferredFont(forTextStyle: .footnote)
        let tag = NSMutableAttributedString(
            string: Self.promptKindLabel(section.sourceKind),
            attributes: [
                .font: UIFont.systemFont(ofSize: footnote.pointSize, weight: .semibold),
                .foregroundColor: tint,
            ]
        )
        if let detail = Self.promptDetail(section) {
            tag.append(NSAttributedString(
                string: "  \(detail)",
                attributes: [
                    .font: UIFont.monospacedSystemFont(ofSize: footnote.pointSize - 1, weight: .regular),
                    .foregroundColor: palette.ui.comment,
                ]
            ))
        }
        return tag
    }

    /// The same colour the window card gives the part of the prompt a source fills; a row a
    /// provider reported takes the colour of the group it was filed under.
    private func promptColor(_ section: ContextPromptSectionSnapshot) -> UIColor {
        switch section.group {
        case .agents?:
            return palette.ui.cyan
        case .skills?:
            return palette.ui.yellow
        case .oppi?:
            return palette.ui.blue
        case .extensions?:
            return palette.ui.comment
        case .base?, nil:
            return promptColor(section.sourceKind)
        }
    }

    private func promptColor(_ kind: ContextPromptSectionSnapshot.SourceKind) -> UIColor {
        let palette = palette
        return switch kind {
        case .pi: palette.ui.purple
        case .oppi: palette.ui.blue
        case .plugin: palette.ui.orange
        case .mcp: palette.ui.green
        case .skills: palette.ui.yellow
        case .agents, .workspace: palette.ui.cyan
        case .agent: palette.ui.red
        case .extensions, .provider: palette.ui.comment
        }
    }

    /// A small switch icon: the screen that turns the section on or off.
    private func promptControlButton(_ control: PromptControl, key: String) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(
            systemName: "switch.2",
            withConfiguration: UIImage.SymbolConfiguration(textStyle: .footnote, scale: .medium)
        )
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8)
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            self?.openPromptControl(control)
        })
        button.tintColor = palette.ui.blue
        button.accessibilityIdentifier = "chat.context.prompt.\(key).control"
        button.accessibilityLabel = String(localized: "Open \(control.title)")
        return button
    }

    /// The screen that turns a prompt section on or off, or changes it.
    enum PromptControl: Equatable {
        /// The saved Agent's page, whose switches chose what it gets.
        case agent(String)
        /// Pi's page: its system prompt and tools.
        case pi
        /// The plugin's row on the Extensions page, by extension name.
        case extensions(String)
        case skills
        case mcpServers
        case workspaceInstructions
        case promptTexts

        var title: String {
            switch self {
            case .agent: String(localized: "Agent")
            case .pi: String(localized: "Pi")
            case .extensions: String(localized: "Extensions")
            case .skills: String(localized: "Skills")
            case .mcpServers: String(localized: "MCP Servers")
            case .workspaceInstructions: String(localized: "Instructions")
            case .promptTexts: String(localized: "Prompt Texts")
            }
        }
    }

    /// Where a section is controlled. A session with a saved Agent got what the Agent
    /// chose, so its page holds those switches; the workspace's instructions and Oppi's
    /// own texts are the same for every session. An extension's edit and a provider's
    /// rows have no screen.
    nonisolated static func promptControl(
        for section: ContextPromptSectionSnapshot,
        agentId: String?,
        hasWorkspace: Bool
    ) -> PromptControl? {
        switch section.sourceKind {
        case .workspace: return hasWorkspace ? .workspaceInstructions : nil
        case .oppi: return .promptTexts
        case .extensions, .provider: return nil
        default: break
        }
        if let agentId { return .agent(agentId) }
        switch section.sourceKind {
        case .pi: return .pi
        case .plugin: return section.sourceName.isEmpty ? nil : .extensions(section.sourceName)
        case .skills: return hasWorkspace ? .skills : nil
        case .mcp: return hasWorkspace ? .mcpServers : nil
        default: return nil
        }
    }

    /// A row's name: what the section is, in words where its kind says it, without repeating
    /// the panel section it is listed in; otherwise the part's own name (Oppi's texts), or the
    /// last part of its key.
    nonisolated static func promptTitle(_ section: ContextPromptSectionSnapshot) -> String {
        let key = section.key.split(separator: "/").last.map(String.init) ?? section.key
        return switch section.sourceKind {
        case .workspace: String(localized: "Workspace instructions")
        case .agents: String(localized: "Project context")
        case .skills: String(localized: "Skills list")
        case .mcp: String(localized: "Server list")
        case .extensions: String(localized: "Edited by extensions")
        case .oppi: section.sourceName.isEmpty ? key : section.sourceName
        case .pi, .plugin, .agent, .provider: key
        }
    }

    nonisolated static func promptKindLabel(_ kind: ContextPromptSectionSnapshot.SourceKind) -> String {
        switch kind {
        case .pi: String(localized: "Pi")
        case .oppi: String(localized: "Oppi")
        case .plugin: String(localized: "Plugin")
        case .mcp: String(localized: "MCP")
        case .skills: String(localized: "Skills")
        case .agents: String(localized: "AGENTS")
        case .agent: String(localized: "Agent")
        case .workspace: String(localized: "Workspace")
        case .extensions: String(localized: "Extensions")
        case .provider: String(localized: "Provider")
        }
    }

    /// What else names the section, after its kind: the plugin or Agent that adds it, the source
    /// a provider reported for it, else its key in the prompt. Nil when that only repeats the
    /// row's name or kind. A provider row always shows the source it reported: it is what the
    /// extension called that part of the prompt, and a key that spells it differently is still
    /// worth both.
    nonisolated static func promptDetail(_ section: ContextPromptSectionSnapshot) -> String? {
        let title = promptTitle(section)
        let kind = promptKindLabel(section.sourceKind)
        let named: String? = switch section.sourceKind {
        case .plugin, .agent, .pi, .provider: section.sourceName.isEmpty ? nil : section.sourceName
        default: nil
        }
        let detail = named ?? section.key
        let others = section.sourceKind == .provider ? [kind] : [title, kind]
        return others.contains { $0.caseInsensitiveCompare(detail) == .orderedSame } ? nil : detail
    }

    /// What a session's prompt says when the extension that streams its provider rewrote it and
    /// reported no sections: named by the extension where it declared one, else by the provider.
    nonisolated static func promptOverlayText(_ section: ContextPromptSectionSnapshot) -> String {
        String(localized: "Rewritten by \(section.sourceName), not reported")
    }

    /// A prompt text's size in tokens, from its characters as the server estimates the window
    /// card's split (`estimateTokensFromChars`), so every size in the panel shares the card's
    /// unit. An extensions' edit keeps its sign.
    nonisolated static func promptTokens(_ chars: Int) -> Int {
        guard chars != 0 else { return 0 }
        let tokens = max(1, (chars.magnitude + 3) / 4)
        return chars > 0 ? Int(tokens) : -Int(tokens)
    }

    /// A section's size; an extensions' edit shows what it added or cut.
    nonisolated static func promptSizeText(_ chars: Int, signed: Bool) -> String {
        let tokens = promptTokens(chars)
        let number = SessionFormatting.tokenCount(abs(tokens))
        guard signed else { return number }
        return tokens >= 0 ? "+\(number)" : "-\(number)"
    }

    /// The section count and their size, in the unit of every other section's summary.
    nonisolated static func promptSummary(_ sections: [ContextPromptSectionSnapshot]) -> String? {
        let measured = sections.compactMap(\.chars)
        guard !measured.isEmpty else { return nil }
        let tokens = measured.reduce(0) { $0 + promptTokens($1) }
        return "\(measured.count) · \(SessionFormatting.tokenCount(tokens))"
    }

    /// Reads the sections' texts in order, then pushes them as one text in the reader inside
    /// the panel, joined with a blank line as Pi joins a prompt's sections. A failed read
    /// says so at the top of the panel section the row is in.
    private func openPrompt(_ keys: [String], title: String, from section: Section) {
        let load = loadPromptSection
        Task { [weak self] in
            do {
                var texts: [String] = []
                for key in keys {
                    texts.append(try await load(key))
                }
                let text = texts.filter { !$0.isEmpty }.joined(separator: "\n\n")
                guard let self, let root = AppRootEnvironment.near(self) else { return }
                if promptReadError != nil {
                    promptReadError = nil
                    rebuild()
                }
                Router.push(
                    ServerExtensionReaderViewController(
                        title: title,
                        content: .markdown(content: text, filePath: title, rawText: text),
                        root: root
                    ),
                    from: self
                )
            } catch {
                guard let self else { return }
                promptReadError = (section, String(localized: "Couldn't read \(title): \(error.localizedDescription)"))
                rebuild()
            }
        }
    }

    private func openPromptControl(_ control: PromptControl) {
        guard let root = AppRootEnvironment.near(self) else { return }
        switch control {
        case .agent(let agentId):
            Router.push(AgentDetailViewController(root: root, agentId: agentId) { _ in }, from: self)
        case .pi:
            Router.push(PiAgentDetailViewController(root: root), from: self)
        case .extensions(let name):
            // The plugin's own row when the catalog has it; the Extensions page otherwise.
            let serverId = connection.currentServerId
            if let serverId,
               let row = connection.serverResourceStore.extensions(forServer: serverId)
                .first(where: { $0.plugin?.extensionName == name }) {
                Router.push(ServerExtensionDetailViewController(
                    target: ServerResourceDetailNavTarget(serverId: serverId, kind: .extension, resourceId: row.id),
                    root: root,
                    connection: connection
                ), from: self)
            } else {
                Router.push(ServerExtensionsViewController(root: root), from: self)
            }
        case .skills:
            guard let model = workspaceSettings() else { return }
            Router.push(WorkspaceSkillsViewController(model: model, connection: connection, root: root), from: self)
        case .mcpServers:
            // As Workspace Settings opens it: a host workspace's servers are the MCP
            // plugin's page; a sandbox picks from the global servers.
            guard let model = workspaceSettings() else { return }
            if model.isSandbox {
                Router.push(WorkspaceSandboxMcpViewController(model: model, root: root), from: self)
            } else if let entry = connection.pluginEntry(for: .mcp, scope: "workspace") {
                Router.push(PluginScreenViewController(
                    entry: entry.id,
                    scope: "workspace:\(model.workspace.id)",
                    page: "list",
                    title: entry.title,
                    root: root
                ), from: self)
            }
        case .workspaceInstructions:
            guard let model = workspaceSettings() else { return }
            Router.push(WorkspaceInstructionsViewController(model: model, root: root), from: self)
        case .promptTexts:
            Router.push(OppiPromptTextsViewController(root: root, connection: connection), from: self)
        }
    }

    /// The session's workspace as Workspace Settings' pages read it.
    private func workspaceSettings() -> WorkspaceSettingsModel? {
        guard let workspace = lastWorkspace else { return nil }
        let model = WorkspaceSettingsModel(seed: workspace)
        model.attach(connection: connection, workspace: workspace)
        return model
    }

    // MARK: - Edit with Oppi

    private weak var editSheet: UIViewController?

    /// Starts a session that edits the extension's file, then closes the
    /// panel and opens that session.
    private func editExtension(_ resource: SessionResourceSnapshot) {
        guard let root = AppRootEnvironment.near(self) else { return }
        let connection = connection
        let sheet = GuidedControlSessionViewController(
            configuration: GuidedControlComposerConfiguration(
                domain: .extensions,
                intent: .revise,
                targetId: resource.path,
                targetName: resource.name,
                targetPath: resource.path,
                sessionWorkspaceId: lastWorkspace?.id,
                allowsEmptyRequest: true,
                placeholder: "Describe how this extension should change…"
            ),
            root: root,
            connection: { connection },
            onSessionPrepared: { [weak self] target in self?.openEditSession(target) }
        )
        editSheet = sheet
        Router.present(sheet, presentation: .sheet.inNavigation(), from: self)
    }

    private func openEditSession(_ target: WorkspaceSessionNavTarget) {
        guard let navigation = AppRootEnvironment.near(self)?.navigation else { return }
        if let editSheet { Router.finish(editSheet) }
        onClose()
        Task { @MainActor in
            await Task.yield()
            navigation.open(.chat(target))
        }
    }
}
