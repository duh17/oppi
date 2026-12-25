import UIKit

@MainActor
enum AgentPages {
    /// The page of a saved Agent: with its editor, or where the app changes none, what the server says of it.
    static func page(
        root: AppRootEnvironment,
        agentId: String,
        onUpdated: @escaping (StoredAgentDefinition) -> Void
    ) -> UIViewController {
        root.windowConnectionOrStandIn.changesAgents
            ? AgentDetailViewController(root: root, agentId: agentId, onUpdated: onUpdated)
            : AgentPageViewController(root: root, agentId: agentId)
    }
}

/// A saved Agent the app shows and starts but doesn't change (`ServerConnection.changesAgents`): its picture and
/// purpose, a new session with it, the server's own rows of what it is and may do, its instructions, folded, and the
/// file it is changed in. The new session's button floats over the end of the page (`PageFootView`), and stands in the
/// page at the accessibility text sizes. An Agent another one may start opens its own page.
@MainActor
final class AgentPageViewController: ListScreenController<AgentPageViewController.Section, AgentPageViewController.Item> {
    enum Section: Hashable, Sendable { case hero, status, start, facts(Int), instructions, file }
    enum Item: Hashable, Sendable {
        case hero
        case start
        case cant(String)
        case fact(title: String, text: String, note: String?)
        case agent(id: String, name: String)
        case instructions
        case instructionsText(String)
        case file(path: String, note: String?)
    }

    private let root: AppRootEnvironment
    private let agentId: String
    private let foot = PageFootView()
    private var footKey: AnyHashable?

    private var agent: StoredAgentDefinition? {
        didSet { setNeedsUpdateProperties() }
    }
    private var showsInstructions = false {
        didSet { setNeedsUpdateProperties() }
    }

    init(root: AppRootEnvironment, agentId: String) {
        self.root = root
        self.agentId = agentId
        super.init(title: "Agent", listIdentifier: "agents.page.list", headers: true)
        traitOverrides.appRootEnvironment = root
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var palette: ThemePalette { root.themeStore.activeThemeID.palette }
    private var connection: ServerConnection { root.windowConnectionOrStandIn }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        foot.install(in: view, over: collectionView)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        foot.insetContent()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setToolbarHidden(true, animated: animated)
    }

    override func updateProperties() {
        super.updateProperties()
        title = agent?.name ?? "Agent"
        updateFoot()
    }

    // MARK: - New session

    /// An accessibility text size: the button stands in the page, where a floating one would hide what is read.
    private var isLarge: Bool { traitCollection.preferredContentSizeCategory.isAccessibilityCategory }

    private func startButton(for agent: StoredAgentDefinition) -> PageButton {
        PageButton(
            title: String(localized: "New Session with \(agent.name)"), image: .icon(.actionNewAgentSession), meaning: .main,
            isEnabled: connection.currentServerId != nil, identifier: "agents.page.start"
        ) { [weak self] in self?.startSession() }
    }

    private func updateFoot() {
        let shown = isLarge || agent?.cant != nil ? nil : agent
        let key = AnyHashable([
            AnyHashable(shown?.name), AnyHashable(connection.currentServerId), AnyHashable(root.themeStore.activeThemeID),
            AnyHashable(view.bounds.width), AnyHashable(traitCollection.preferredContentSizeCategory),
        ])
        guard key != footKey else { return }
        footKey = key
        foot.show(shown.map {
            PageButtonsView([startButton(for: $0)], on: .floating, width: collectionView.bounds.width - PageFootView.margin * 2, isLarge: false)
        })
        view.setNeedsLayout()
    }

    override var loadPolicy: LoadPolicy { .eachAppearance }
    override func loadConnection() -> ServerConnection? { connection }
    override var animatesUpdates: Bool { false }
    override func stateSection() -> Section? { .status }
    override func hasContent() -> Bool { agent != nil }
    override func loadingCaption() -> String? { String(localized: "Loading agent…") }
    override func failureTitle() -> String? { String(localized: "Couldn't Load Agent") }

    override func load() async throws {
        let loaded = try await requireAPIClient().getAgent(agentId)
        guard !Task.isCancelled else { return }
        agent = loaded
    }

    // MARK: - List

    private static let pictureSide: CGFloat = 96

    override func sections() -> [ListSection<Section, Item>] {
        guard let agent else { return [ListSection(.status, items: [])] }
        var sections: [ListSection<Section, Item>] = [
            ListSection(.hero, items: [.hero]),
            ListSection(.status, items: []),
        ]
        if let cant = agent.cant {
            sections.append(ListSection(.start, items: [.cant(cant)]))
        } else if isLarge {
            sections.append(ListSection(.start, items: [.start]))
        }
        // Texts that follow each other share a card; the Agents a fact names are rows to open, under its title.
        var texts: [Item] = []
        func endCard() {
            guard !texts.isEmpty else { return }
            sections.append(ListSection(.facts(sections.count), items: texts))
            texts = []
        }
        for fact in agent.facts ?? [] {
            if let text = fact.text {
                texts.append(.fact(title: fact.title, text: text, note: fact.note))
            }
            if let agents = fact.agents, !agents.isEmpty {
                endCard()
                sections.append(ListSection(
                    .facts(sections.count), header: fact.title, items: agents.map { .agent(id: $0.id, name: $0.name) }
                ))
            }
        }
        endCard()
        if let text = agent.definition.instructions?.text, !text.isEmpty {
            sections.append(ListSection(.instructions, items: showsInstructions ? [.instructions, .instructionsText(text)] : [.instructions]))
        }
        if let file = agent.file {
            sections.append(ListSection(.file, items: [.file(path: file.path, note: file.note)]))
        }
        return sections
    }

    override func showsHeader(for section: Section) -> Bool {
        guard case .facts = section else { return false }
        return sections().first { $0.id == section }?.header != nil
    }

    private func mention(_ id: String) -> AgentFact.Mention? {
        agent?.facts?.lazy.compactMap(\.agents).joined().first { $0.id == id }
    }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .hero: AnyHashable([AnyHashable(agent?.icon), AnyHashable(agent?.description)])
        case .start: AnyHashable([AnyHashable(agent?.name), AnyHashable(connection.currentServerId)])
        case .agent(let id, let name): AnyHashable([AnyHashable(name), AnyHashable(mention(id)?.icon)])
        case .instructions: AnyHashable(showsInstructions)
        // The rest says all it shows: a pass that redrew it would drop a selection.
        case .cant, .fact, .instructionsText, .file: AnyHashable(item)
        }
    }

    override var rowStyle: ListRowStyle { .card }

    override func configureCard(_ cell: SidebarListCell, item: Item) {
        let palette = palette
        switch item {
        case .hero:
            ListScreen.staticRow(cell)
            ListScreen.background(cell, grouped: false, palette: palette)
            guard let agent else { return }
            let assets = connection.iconAssetCache
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 20, leading: 12, bottom: 8, trailing: 12)) {
                let picture = IconChoiceUIView(frameSize: Self.pictureSide, animates: true, shape: .circle)
                picture.apply(.choice(agent.icon, purpose: .agent, sandbox: false), assetCache: assets)
                picture.isAccessibilityElement = false
                let purpose = ControlRowViews.label(agent.description, style: .subheadline, color: palette.ui.comment)
                purpose.textAlignment = .center
                purpose.accessibilityIdentifier = "agents.page.purpose"
                purpose.isHidden = agent.description?.isEmpty ?? true
                return ControlRowViews.stack([picture, purpose], spacing: 14, alignment: .center)
            }
        case .start:
            ListScreen.staticRow(cell)
            ListScreen.background(cell, grouped: false, palette: palette)
            guard let agent else { return }
            let buttons = PageButtonsView([startButton(for: agent)], on: .content, width: collectionView.bounds.width - 64, isLarge: true)
            cell.contentConfiguration = ControlViewContent(insets: .zero) { buttons }
        case .cant(let reason):
            ListScreen.staticRow(cell, identifier: "agents.page.cant")
            cell.contentConfiguration = ControlViewContent(insets: Self.rowInsets) {
                ControlRowViews.symbolLabel(
                    reason, systemImage: IconRole.statusWarning.appleName, style: .subheadline,
                    color: palette.ui.fg, symbolColor: palette.ui.orange
                )
            }
        case .fact(let title, let text, let note):
            ListScreen.staticRow(cell)
            cell.contentConfiguration = ControlViewContent(insets: Self.rowInsets) {
                var lines: [UIView] = [
                    ControlRowViews.label(title, style: .subheadline, weight: .medium, color: palette.ui.fg),
                    ControlRowViews.selectableText(text, style: .subheadline, color: palette.ui.comment),
                ]
                if let note { lines.append(ControlRowViews.label(note, style: .footnote, color: palette.ui.comment)) }
                let block = ControlRowViews.stack(lines, spacing: 4)
                block.isAccessibilityElement = true
                block.accessibilityLabel = title
                block.accessibilityValue = [text, note].compactMap(\.self).joined(separator: ". ")
                return block
            }
        case .agent(let id, let name):
            ListScreen.buttonRow(cell, identifier: "agents.page.agent.\(id)", label: name) { [weak self] in
                guard let self else { return }
                Router.push(AgentPageViewController(root: root, agentId: id), from: self)
            }
            let icon = mention(id)?.icon ?? .defaultValue
            let assets = connection.iconAssetCache
            cell.contentConfiguration = ControlViewContent(insets: Self.rowInsets) {
                let view = IconChoiceUIView(frameSize: 28, animates: false, shape: .circle)
                view.apply(.choice(icon, purpose: .agent, sandbox: false), assetCache: assets)
                return ControlRowViews.stack(
                    [view, ControlRowViews.label(name, style: .body, color: palette.ui.fg)],
                    axis: .horizontal, spacing: 12, alignment: .center
                )
            }
            cell.accessories = [.disclosureIndicator()]
        case .instructions:
            let title = showsInstructions ? String(localized: "Hide Instructions") : String(localized: "Show Instructions")
            ListScreen.buttonRow(cell, identifier: "agents.page.instructions", label: title) { [weak self] in
                self?.showsInstructions.toggle()
            }
            cell.contentConfiguration = ControlViewContent(insets: Self.rowInsets) {
                ControlRowViews.label(title, style: .subheadline, weight: .medium, color: palette.ui.blue)
            }
        case .instructionsText(let text):
            ListScreen.staticRow(cell, identifier: "agents.page.instructionsText")
            cell.contentConfiguration = ControlViewContent(insets: Self.rowInsets) {
                ControlRowViews.selectableText(text, style: .subheadline, color: palette.ui.comment)
            }
        case .file(let path, let note):
            ListScreen.staticRow(cell, identifier: "agents.page.file")
            cell.contentConfiguration = ControlViewContent(insets: Self.rowInsets) {
                let text = ControlRowViews.selectableText(path, style: .footnote, color: palette.ui.fg)
                text.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
                var lines: [UIView] = [text]
                if let note { lines.append(ControlRowViews.label(note, style: .footnote, color: palette.ui.comment)) }
                return ControlRowViews.stack(lines, spacing: 6)
            }
        }
    }

    private static let rowInsets = NSDirectionalEdgeInsets(top: 11, leading: 0, bottom: 11, trailing: 0)

    private func startSession() {
        guard let agent, let serverId = connection.currentServerId else { return }
        root.navigation.presentQuickSession(
            QuickSessionStart(context: QuickSessionLaunchContext(serverId: serverId, agentId: agent.id)),
            from: .agents
        )
    }
}
