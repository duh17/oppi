import UIKit

/// Agents: Pi (the server's global Pi configuration) and the saved Agents,
/// with the guided composer to describe a new one. A row pushes its detail,
/// which reports edits back. A row's icon plays, as an Agent's icon does
/// everywhere it is its own: a reused row stops when it leaves its window.
///
/// A row draws its icon on the circle Settings › Icon Size sets, at the size it
/// sets, in the column a session row uses (`SessionRowIdentity`), so this list
/// shows how an Agent's icon really looks in the session list.
///
/// Where the server says itself what an Agent is (`ServerConnection.changesAgents` is false) the list is the
/// saved Agents alone: no Pi, no composer, no versions, and "+" for who may make one.
///
/// A `ListScreenController`: the base owns the list, the loading and failure
/// row, and the load on appearance and pull to refresh. This page keeps its
/// rows and its composer.
@MainActor
final class AgentListViewController: ListScreenController<AgentListViewController.Section, AgentListViewController.Item> {
    enum Section: Hashable, Sendable {
        case agents, status
    }

    enum Item: Hashable, Sendable {
        case pi
        case saved(String)
    }

    private let root: AppRootEnvironment
    private let composer: GuidedControlComposerController

    private var agents: [AgentDefinitionSummary] = [] {
        didSet { setNeedsUpdateProperties() }
    }

    private var mayMake = false {
        didSet { setNeedsUpdateProperties() }
    }
    private lazy var makeItem: UIBarButtonItem = {
        let item = UIBarButtonItem(systemItem: .add, primaryAction: UIAction { [weak self] _ in self?.makeAgent() })
        item.accessibilityLabel = String(localized: "New Agent")
        item.accessibilityIdentifier = "agents.make"
        return item
    }()

    /// What the server says is wrong with the Agents.
    private var problem: String? {
        didSet { setNeedsUpdateProperties() }
    }

    /// Icon Size while a row is on screen: the rows take a new size where they
    /// are, as the session rows do, rather than waiting for the page to reopen.
    private var iconSizeObserver: NSObjectProtocol?

    init(root: AppRootEnvironment) {
        self.root = root
        composer = GuidedControlComposerController(
            configuration: GuidedControlComposerConfiguration(
                domain: .agents,
                intent: .create,
                placeholder: "Describe a new Agent…"
            ),
            root: root
        )
        super.init(
            title: "Agents", listIdentifier: "agents.list",
            headers: true, footers: true,
            dismissesKeyboardOnDrag: true
        )
        traitOverrides.appRootEnvironment = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var palette: ThemePalette { root.themeStore.activeThemeID.palette }
    private var changesAgents: Bool { root.windowConnectionOrStandIn.changesAgents }

    /// The circle Settings › Icon Size sets now: the side each row draws its
    /// icon at, and how far past it the text starts.
    private var identity: SessionRowIdentity { .current }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        composer.install(in: self)
        // `inputs(of:)` keys each row by the circle's side, so this pass redraws
        // the rows at the new size and the list re-measures the cells it grows.
        iconSizeObserver = NotificationCenter.default.addObserver(
            forName: AppPreferenceStore.Appearance.sessionIconSizeDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.setNeedsUpdateProperties() }
        }
    }

    isolated deinit {
        if let iconSizeObserver {
            NotificationCenter.default.removeObserver(iconSizeObserver)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setToolbarHidden(true, animated: animated)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        composer.insetContent(of: collectionView)
    }

    override func updateProperties() {
        super.updateProperties()
        composer.setHidden(!changesAgents)
        let makes = mayMake && root.windowConnectionOrStandIn.hasAgentEditor
        if (navigationItem.rightBarButtonItem === makeItem) != makes { navigationItem.rightBarButtonItem = makes ? makeItem : nil }
    }

    override var loadPolicy: LoadPolicy { .eachAppearance }

    /// The server and the client serving it: a connection that comes up, drops,
    /// or moves to another server is another subject, so the list loads again
    /// without a Retry.
    override func loadSubject() -> AnyHashable? {
        AnyHashable([
            AnyHashable(root.windowServerId),
            AnyHashable(root.windowConnectionOrStandIn.apiClient.map(ObjectIdentifier.init)),
        ])
    }

    /// Agents of another server never stay up while this server loads.
    override func subjectDidChange() {
        agents = []
        problem = nil
        mayMake = false
    }

    /// The active server's connection: the base reloads the page by itself when it
    /// installs an API client again after a rebuild.
    override func loadConnection() -> ServerConnection? { root.windowConnectionOrStandIn }

    // MARK: - List

    override func sections() -> [ListSection<Section, Item>] {
        // A diffable list traps on a repeated item; a repeated agent id shows once.
        var shown = Set<Item>()
        let items = AgentManagementPresentation.rows(savedAgents: agents, showsPi: changesAgents).map { row in
            switch row {
            case .pi: Item.pi
            case .saved(let agent): Item.saved(agent.id)
            }
        }.filter { shown.insert($0).inserted }
        var sections: [ListSection<Section, Item>] = [ListSection(
            .agents,
            header: items.isEmpty ? nil : "Agents",
            footer: changesAgents ? "Pi uses the server's global Pi configuration. Saved Agents add reusable instructions, resources, and session defaults." : items.isEmpty ? nil : problem,
            items: items
        )]
        sections.append(ListSection(.status, items: []))
        return sections
    }

    /// The Agents card carries the heading; the state row's card does not, so
    /// it gets no empty header above it.
    override func showsHeader(for section: Section) -> Bool { section != .status }

    /// A load settles the list in place; its rows should not slide.
    override var animatesUpdates: Bool { false }

    /// The saved Agents are what the load fetches: until they are here the list
    /// shows the loading row under Pi, and a failure row under whatever it has.
    override func stateSection() -> Section? { .status }

    override func hasContent() -> Bool { !agents.isEmpty }

    override func emptyState() -> LoadState? {
        changesAgents ? nil : .empty(
            title: String(localized: "No Agents Yet"),
            systemImage: IconRole.statusAgentsWorking.appleName,
            message: problem ?? (mayMake
                ? String(localized: "An Agent is a chat with a role, a model and tools of its own. Tap + to make one.")
                : String(localized: "Agents you may start show here."))
        )
    }

    override func loadingCaption() -> String? { String(localized: "Loading saved Agents…") }

    override func failureTitle() -> String? { String(localized: "Couldn't Load Agents") }

    override func inputs(of item: Item) -> AnyHashable {
        // The Pi row draws the Pi mark, which follows the style and the theme, on
        // the circle Icon Size sets.
        if case .pi = item {
            return AnyHashable([
                AnyHashable(AppPreferences.Appearance.piIconStyle.rawValue),
                AnyHashable(identity.side),
            ])
        }
        guard case .saved(let id) = item, let agent = agents.first(where: { $0.id == id }) else { return AnyHashable(0) }
        // The row draws the age as text ("2h ago"), which changes without the
        // agent changing: the string is the input, so a pass redraws it. The icon's
        // load generation is an input too: a row that drew an Agent's fallback
        // symbol redraws when its Genmoji arrives.
        return AnyHashable([
            AnyHashable(agent.name), AnyHashable(agent.version), AnyHashable(agent.description),
            AnyHashable(agent.icon), AnyHashable(agent.updatedAt.relativeString()),
            AnyHashable(EntityIcon.loadGeneration), AnyHashable(identity.side),
            AnyHashable(agent.cant), AnyHashable(changesAgents), AnyHashable(traitCollection.preferredContentSizeCategory),
        ])
    }

    /// The page's rows are the kit's theme cards, filled by
    /// `configureCard(_:item:)`.
    override var rowStyle: ListRowStyle { .card }

    override func configureCard(_ cell: SidebarListCell, item: Item) {
        let palette = palette
        // Read now, not in the row's own build: the content view outlives this
        // pass, and it is the page's to let go of.
        let identity = identity
        switch item {
        case .pi:
            ListScreen.buttonRow(cell, identifier: "agents.row.pi", label: "Pi", value: "Global Pi configuration") { [weak self] in
                self?.openPi()
            }
            cell.contentConfiguration = ControlViewContent(insets: Self.rowInsets) {
                Self.row(
                    identity: identity,
                    icon: Self.icon(.piAvatar, size: identity.side),
                    title: "Pi",
                    badge: nil,
                    subtitle: "Global Pi configuration",
                    trailing: nil,
                    palette: palette
                )
            }
            cell.accessories = [.disclosureIndicator()]
        case .saved(let id):
            guard let agent = agents.first(where: { $0.id == id }) else { return }
            let changes = changesAgents
            let description = agent.cant ?? agent.description.flatMap { $0.isEmpty ? nil : $0 } ?? "No description"
            ListScreen.buttonRow(
                cell,
                identifier: "agents.row.\(agent.id)",
                label: changes ? "\(agent.name), v\(agent.version)" : agent.name,
                value: description
            ) { [weak self] in
                self?.openAgent(agent.id)
            }
            let assets = root.windowConnectionOrStandIn.iconAssetCache
            let isLarge = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
            cell.contentConfiguration = ControlViewContent(insets: Self.rowInsets) {
                guard changes else {
                    return Self.row(
                        identity: identity,
                        icon: Self.icon(.choice(agent.icon, purpose: .agent, sandbox: false), size: identity.side, assets: assets),
                        title: agent.name,
                        badge: nil,
                        subtitle: description,
                        trailing: nil,
                        palette: palette,
                        wraps: isLarge || agent.cant != nil
                    )
                }
                let badge = ControlStatusPill()
                badge.apply(
                    text: "v\(agent.version)",
                    tone: palette.ui.comment,
                    emphasis: .quiet,
                    palette: palette,
                    monospacedDigit: true
                )
                let updated = UILabel()
                updated.text = agent.updatedAt.relativeString()
                updated.font = UIFont.scaled(.caption2, monospacedDigits: true)
                updated.adjustsFontForContentSizeCategory = true
                updated.textColor = palette.ui.comment
                updated.setContentCompressionResistancePriority(.required, for: .horizontal)
                return Self.row(
                    identity: identity,
                    icon: Self.icon(.choice(agent.icon, purpose: .agent, sandbox: false), size: identity.side, assets: assets),
                    title: agent.name,
                    badge: badge,
                    subtitle: description,
                    trailing: updated,
                    palette: palette
                )
            }
            cell.accessories = [.disclosureIndicator()]
        }
    }

    /// An icon, a headline (with an optional badge) over a caption, and an
    /// optional trailing view. `wraps`: nothing of either text is cut. The text starts as far past the icon as it does
    /// in a session row, so both lists put the same Agent's icon on the same
    /// circle with the same room around it.
    private static func row(
        identity: SessionRowIdentity,
        icon: UIView,
        title: String,
        badge: UIView?,
        subtitle: String,
        trailing: UIView?,
        palette: ThemePalette,
        wraps: Bool = false
    ) -> UIView {
        let titleLabel = ControlRowViews.label(title, style: .headline, color: palette.ui.fg, lines: wraps ? 0 : 1)
        let titleRow = ControlRowViews.stack([titleLabel] + (badge.map { [$0] } ?? []), axis: .horizontal, spacing: 8, alignment: .center)
        let caption = ControlRowViews.label(subtitle, style: .caption1, color: palette.ui.comment, lines: wraps ? 0 : 2)
        let text = ControlRowViews.stack([titleRow, caption], spacing: 4, alignment: .leading)
        var views: [UIView] = [icon, text, ControlRowViews.spacer()]
        if let trailing { views.append(trailing) }
        return ControlRowViews.stack(
            views, axis: .horizontal,
            spacing: identity.textInset - identity.side, alignment: .center
        )
    }

    /// Room above and below each row, so the circles and two-line captions
    /// breathe; a larger icon grows the row and nothing else.
    private static let rowInsets = NSDirectionalEdgeInsets(top: 12, leading: 0, bottom: 12, trailing: 0)

    /// Pi's and every Agent's icon in the list: the circle Icon Size sets, drawn
    /// as a session row draws it. An Agent's icon plays here as it does on the
    /// Agent's own page; Pi's mark has nothing to play.
    private static func icon(
        _ content: IconChoiceUIView.Content,
        size: CGFloat,
        assets: IconAssetCache? = nil
    ) -> IconChoiceUIView {
        let icon = IconChoiceUIView(frameSize: size, animates: true, shape: .circle)
        icon.apply(content, assetCache: assets)
        return icon
    }

    // MARK: - Actions

    private func openPi() {
        Router.push(PiAgentDetailViewController(root: root), from: self)
    }

    /// The pushed detail reports edits here; the list shows them when it is
    /// back on screen.
    private func openAgent(_ agentId: String) {
        Router.push(AgentPages.page(root: root, agentId: agentId) { [weak self] updated in
            self?.agentUpdated(updated)
        }, from: self)
    }

    private func makeAgent() {
        AgentNativeEditViewController.present(.new(), from: self, root: root) { [weak self] made in self?.openAgent(made.id) }
    }

    private func agentUpdated(_ updated: StoredAgentDefinition) {
        guard let index = agents.firstIndex(where: { $0.id == updated.id }) else { return }
        agents[index] = AgentDefinitionSummary(
            id: updated.id,
            name: updated.name,
            icon: updated.definition.icon,
            description: updated.description,
            launchConstraints: updated.definition.launchConstraints,
            sessionDefaults: updated.definition.sessionDefaults,
            status: updated.status,
            version: updated.version,
            createdAt: updated.createdAt,
            updatedAt: updated.updatedAt,
            archivedAt: updated.archivedAt
        )
    }

    /// The active server's saved Agents: the base runs it on every appearance,
    /// on pull to refresh, after a Retry, and when the server or its client
    /// changes. Throws the reason the list's state row shows.
    override func load() async throws {
        let apiClient = try requireAPIClient()
        let loaded = try await apiClient.agentList()
        // A load the page cancelled (it left, or another subject's load replaced
        // it) never replaces what this one shows.
        guard !Task.isCancelled else { return }
        agents = loaded.agents
        problem = loaded.problem
        mayMake = loaded.mayMake == true
    }
}
