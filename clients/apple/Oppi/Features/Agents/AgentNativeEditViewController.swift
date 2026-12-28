import UIKit

/// Edit Agent: a saved Agent's definition, plus this device's chat style for
/// its sessions. A draft form on the settings base: its edits live in
/// `AgentNativeEditDraft`, Save sends them and Cancel drops them. Presented in
/// a navigation controller; the pages that choose plugins, MCP servers, Skills,
/// and workspaces are pushed above it and edit the same draft, and the model
/// picker is a sheet over it.
///
/// Where the server names the fields itself (`ServerConnection.hasAgentEditor`) the form has those alone, and an Agent
/// without an id is a new one (`AgentHostEditor.swift`).
final class AgentNativeEditViewController: ListScreenController<
    AgentNativeEditViewController.Section, AgentNativeEditViewController.Item
> {
    enum Section: Hashable, Sendable { case identity, prompt, defaults, fallbacks, chat, tools, context, constraints, more, error }
    enum Item: Hashable, Sendable {
        case name, description
        case customPrompt, promptMode, prompt
        case model, useServerModel, thinking
        case fallbackModel(String), addFallbackModel
        case chatStyle
        case tools, askMe, notifyMe, delegate, plugins, mcpServers, skills
        case contextFiles, sessionHistory
        case runtime, engine, workspaceMode, workspaces
        case hostTools, hostPlaces, mayStart, startedAs
        case error
    }

    private let draft: AgentNativeEditDraft
    private let apiClient: APIClient?
    private let onSaved: (StoredAgentDefinition) -> Void
    private var loadTask: Task<Void, Never>?

    nonisolated(unsafe) private var chatStyleObserver: NSObjectProtocol?

    private lazy var cancelItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
        guard let self else { return }
        Router.finish(self)
    })
    private lazy var saveItem: UIBarButtonItem = {
        let item = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.save() })
        item.accessibilityLabel = "Save"
        item.accessibilityIdentifier = "agent.nativeEdit.save"
        return item
    }()
    private lazy var savingItem: UIBarButtonItem = {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        spinner.accessibilityLabel = "Saving"
        return UIBarButtonItem(customView: spinner)
    }()

    private lazy var textViewRow = UICollectionView.CellRegistration<SettingsTextViewRowCell, Item> { [weak self] cell, _, item in
        self?.configureTextView(cell, item: item)
    }
    private lazy var indexRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, item in
        self?.configureIndex(cell, item: item)
    }
    private lazy var menuRow = UICollectionView.CellRegistration<SettingsMenuRowCell, Item> { [weak self] cell, _, item in
        self?.configureMenu(cell, item: item)
    }
    private lazy var actionRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, item in
        if item == .addFallbackModel {
            cell.configure(title: "Add Fallback Model", identifier: "agent.nativeEdit.addFallbackModel") { [weak self] in
                self?.presentFallbackModelPicker()
            }
            return
        }
        cell.configure(title: "Use Server Default Model", identifier: "agent.nativeEdit.useServerModel") { [weak self] in
            self?.draft.model = ""
        }
    }
    private lazy var stateRow = UICollectionView.CellRegistration<SettingsStateRowCell, Item> { [weak self] cell, _, item in
        self?.configureState(cell, item: item)
    }

    init(
        agent: StoredAgentDefinition,
        apiClient: APIClient?,
        connection: ServerConnection,
        serverName: String,
        onSaved: @escaping (StoredAgentDefinition) -> Void
    ) {
        draft = AgentNativeEditDraft(agent: agent, connection: connection, serverName: serverName)
        self.apiClient = apiClient
        self.onSaved = onSaved
        super.init(
            title: agent.id.isEmpty ? String(localized: "New Agent") : "Edit Agent",
            listIdentifier: "agent.nativeEdit.list",
            scope: .server(serverName),
            headers: true,
            footers: true,
            // The prompt editor scrolls above the keyboard.
            endsAtKeyboard: true,
            dismissesKeyboardOnDrag: true
        )
    }

    // MARK: - Lifecycle

    deinit {
        if let chatStyleObserver {
            NotificationCenter.default.removeObserver(chatStyleObserver)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The text editors grow as their text does.
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        navigationItem.leftBarButtonItem = cancelItem
        // The Chat Style menu names the Settings style it follows.
        // "queue: .main" so a style change posted from any thread runs this
        // screen's main-actor work on the main thread; a selector observer would
        // run it on the posting thread and trap in `MainActor.assumeIsolated`
        // (`bd3b2b5d4`, the same shape as the working spinner).
        chatStyleObserver = NotificationCenter.default.addObserver(
            forName: AppPreferences.ChatDisplay.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.chatStyleDidChange() }
        }
        loadTask = Task { [draft, apiClient] in
            guard draft.host == nil else { return await draft.loadHostOptions(apiClient: apiClient) }
            async let tools: Void = draft.refreshTools(apiClient: apiClient)
            async let resources: Void = draft.refreshResources(apiClient: apiClient)
            async let servers: Void = draft.refreshMcpServers(apiClient: apiClient)
            _ = await tools
            _ = await (resources, servers)
        }
    }

    private func chatStyleDidChange() { setNeedsUpdateProperties() }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true || isMovingFromParent {
            loadTask?.cancel()
        }
    }

    override func updateProperties() {
        super.updateProperties()
        let isSaving = draft.isSaving
        let trailingItem = isSaving ? savingItem : saveItem
        if navigationItem.rightBarButtonItem !== trailingItem {
            navigationItem.rightBarButtonItem = trailingItem
        }
        saveItem.isEnabled = draft.canSave
        cancelItem.isEnabled = !isSaving
        collectionView.isUserInteractionEnabled = !isSaving
        isModalInPresentation = isSaving
    }

    private func save() {
        guard draft.canSave else { return }
        view.endEditing(true)
        Task { [weak self] in
            guard let self else { return }
            guard let updated = await draft.save(apiClient: apiClient) else { return askAboutNewer() }
            onSaved(updated)
            Router.finish(self)
        }
    }

    /// Somebody else changed it first: what was typed stays, and is written over that only when its person says so.
    private func askAboutNewer() {
        guard let newer = draft.host?.newer else { return }
        Task { [weak self] in
            guard let self else { return }
            let question = Confirmation(
                title: String(localized: "Changed Meanwhile"), message: newer, actionTitle: String(localized: "Save Anyway"), style: .alert,
                cancelTitle: String(localized: "Keep Editing"), actionIdentifier: "agent.nativeEdit.saveAnyway"
            )
            if await question.ask(from: self) { save() } else { draft.host?.newer = nil }
        }
    }

    // MARK: - Sections

    /// What a server that names the fields itself has: the few first, and what few need below.
    private func hostSections() -> [ListSection<Section, Item>] {
        [
            .init(.identity, header: "Identity", items: [.name, .description]),
            .init(.prompt, header: String(localized: "Instructions"), items: [.prompt]),
            .init(.defaults, items: [.model, .thinking, .hostTools, .hostPlaces, .chatStyle]),
            .init(
                .more, header: String(localized: "With Other Agents"),
                footer: draft.toolsAll
                    ? String(localized: "Started by another Agent, it gets a session of its own. With a list of tools it can be a subagent instead.")
                    : String(localized: "Only an Agent with every tool may start others."),
                items: draft.toolsAll ? [.mayStart] : [.startedAs]
            ),
        ] + (draft.error == nil ? [] : [.init(.error, items: [.error])])
    }

    override func sections() -> [ListSection<Section, Item>] {
        if draft.host != nil { return hostSections() }
        // A server that runs no classic sessions starts every session durable: no engine to require.
        let offersEngine = draft.connection.classicSessionsAvailable
        var sections: [ListSection<Section, Item>] = [
            .init(.identity, header: "Identity", items: [.name, .description]),
            .init(
                .prompt,
                header: "System Prompt",
                footer: promptFooter,
                items: draft.usesCustomInstructions ? [.customPrompt, .promptMode, .prompt] : [.customPrompt]
            ),
            .init(
                .defaults,
                header: "Pi Session Defaults",
                items: [.model] + (draft.model.isEmpty ? [] : [.useServerModel]) + [.thinking]
            ),
        ]
        // Only where the server keeps the list: an older server would refuse it.
        if draft.connection.editsAgentFallbackModels {
            sections.append(.init(
                .fallbacks,
                header: "Fallback Models",
                footer: "When a run fails on a quota, rate limit or 429, the session switches to the next model here and retries, trying each once. With none, the failure offers Switch model. Oppi never picks a model for you.",
                items: draft.fallbackModels.map(Item.fallbackModel) + [.addFallbackModel]
            ))
        }
        sections += [
            // The style is saved with the Agent, so every device shows the same.
            .init(
                .chat,
                header: "Chat",
                footer: "How this Agent's chats look, saved with the Agent so every device shows the same. Settings follows Settings \u{2192} Chat \u{2192} Style.",
                items: [.chatStyle]
            ),
            .init(
                .tools,
                header: "Tools",
                footer: toolsFooter,
                items: [.tools, .askMe, .notifyMe, .delegate, .plugins, .mcpServers, .skills]
            ),
            .init(
                .context,
                header: "Context",
                footer: "What this Agent's sessions read besides its own prompt. Read AGENTS.md adds the workspace's own instructions; Read past sessions lets it look up earlier sessions on this server.",
                items: [.contextFiles, .sessionHistory]
            ),
            .init(
                .constraints,
                header: "Launch Constraints",
                footer: "Only compatible workspaces appear when this Agent starts. "
                    + (offersEngine ? "Durable starts every session of this Agent on the durable engine, which the server must offer. " : "")
                    + "The server enforces the same restrictions for API and scheduled launches.",
                items: [.runtime] + (offersEngine ? [.engine] : []) + [.workspaceMode]
                    + (draft.workspaceConstraintMode == .exact ? [.workspaces] : [])
            ),
        ]
        if draft.error != nil {
            sections.append(.init(.error, items: [.error]))
        }
        return sections
    }

    private var promptFooter: String {
        guard draft.usesCustomInstructions else { return "Uses the server's default system prompt." }
        return draft.instructionMode == .append
            ? "Adds these instructions after the server's default system prompt."
            : "Uses these instructions instead of the server's default system prompt."
    }

    private var toolsSummary: String {
        AgentManagementPresentation.agentToolsSummary(tools: draft.toolsAll ? nil : draft.resolvedToolNames)
    }

    private var toolsFooter: String {
        "Pi Tools chooses the tools this Agent's sessions start with. Ask me, Notify me, and Subagents set whether it can ask you a question, send a push when it is done, and start child sessions; each is off until turned on."
    }

    /// The draft values a row is drawn from. A pass reconfigures only the rows
    /// whose inputs changed, because reconfiguring a pop-up row rebuilds its
    /// button and dismisses the menu it has open, and UIKit runs a pass for the
    /// menu itself and for a change to any other row (a pushed page returning,
    /// for one).
    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .name: AnyHashable(draft.name)
        case .description: AnyHashable(draft.description)
        case .customPrompt: AnyHashable(draft.usesCustomInstructions)
        case .promptMode: AnyHashable(draft.instructionMode)
        case .prompt: AnyHashable(draft.instructionText)
        case .model: AnyHashable(draft.model)
        case .useServerModel: AnyHashable(0)
        case .thinking: AnyHashable(draft.thinkingLevel)
        case .fallbackModel(let model): AnyHashable(model)
        case .addFallbackModel: AnyHashable(0)
        case .chatStyle: AnyHashable([AnyHashable(draft.chatStyle), AnyHashable(AppPreferences.ChatDisplay.style)])
        case .tools: AnyHashable([draft.toolsAll, draft.selectedTools] as [AnyHashable])
        case .askMe: AnyHashable(draft.canAsk)
        case .notifyMe: AnyHashable(draft.canNotify)
        case .delegate: AnyHashable(draft.canDelegate)
        case .plugins: AnyHashable(draft.pluginsSummary)
        case .mcpServers: AnyHashable(draft.mcpSummary)
        case .skills: AnyHashable(draft.skillsSummary)
        case .contextFiles: AnyHashable(draft.contextFiles)
        case .sessionHistory: AnyHashable(draft.sessionHistory)
        case .runtime: AnyHashable(draft.requiredRuntime)
        case .engine: AnyHashable(draft.requiredEngine)
        case .workspaceMode: AnyHashable(draft.workspaceConstraintMode)
        case .workspaces: AnyHashable(draft.selectedAllowedWorkspaceIds)
        case .hostTools: AnyHashable(draft.hostToolsSummary)
        case .hostPlaces: AnyHashable([AnyHashable(draft.workspaceConstraintMode), AnyHashable(draft.selectedAllowedWorkspaceIds)])
        case .mayStart: AnyHashable([AnyHashable(draft.host?.mayStart), AnyHashable(draft.host?.others.map(\.id))])
        case .startedAs: AnyHashable(draft.host?.startedAs)
        case .error: AnyHashable(draft.error)
        }
    }

    // MARK: - Rows

    override func prepareRegistrations() {
        _ = (textViewRow, indexRow, menuRow, actionRow, stateRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .name, .description, .prompt:
            collectionView.dequeueConfiguredReusableCell(using: textViewRow, for: indexPath, item: item)
        case .model, .tools, .plugins, .mcpServers, .skills, .workspaces, .hostTools, .hostPlaces, .mayStart:
            collectionView.dequeueConfiguredReusableCell(using: indexRow, for: indexPath, item: item)
        case .useServerModel, .addFallbackModel:
            collectionView.dequeueConfiguredReusableCell(using: actionRow, for: indexPath, item: item)
        case .promptMode, .thinking, .chatStyle, .runtime, .engine, .workspaceMode, .startedAs:
            collectionView.dequeueConfiguredReusableCell(using: menuRow, for: indexPath, item: item)
        case .error:
            collectionView.dequeueConfiguredReusableCell(using: stateRow, for: indexPath, item: item)
        case .customPrompt, .askMe, .notifyMe, .delegate, .contextFiles, .sessionHistory, .fallbackModel:
            super.dequeue(item, at: indexPath)
        }
    }

    override func configure(_ cell: UICollectionViewListCell, item: Item) {
        switch item {
        case .fallbackModel(let model):
            var content = UIListContentConfiguration.valueCell()
            content.text = SessionFormatting.shortModelName(model) ?? model
            content.secondaryText = model
            content.image = EntityIcon.image(.model(model), size: 22)
            cell.contentConfiguration = content
            cell.accessibilityIdentifier = "agent.nativeEdit.fallbackModel.\(model)"
        case .customPrompt:
            toggleRow(
                cell,
                title: "Custom system prompt",
                isOn: draft.usesCustomInstructions,
                identifier: "agent.nativeEdit.customPrompt"
            ) { [weak self] in self?.draft.usesCustomInstructions = $0 }
        case .askMe:
            toggleRow(cell, title: "Ask me", isOn: draft.canAsk, identifier: "agent.nativeEdit.askMe") { [weak self] in
                self?.draft.canAsk = $0
            }
        case .notifyMe:
            toggleRow(cell, title: "Notify me", isOn: draft.canNotify, identifier: "agent.nativeEdit.notifyMe") { [weak self] in
                self?.draft.canNotify = $0
            }
        case .delegate:
            toggleRow(cell, title: "Subagents", isOn: draft.canDelegate, identifier: "agent.nativeEdit.delegate") { [weak self] in
                self?.draft.canDelegate = $0
            }
        case .contextFiles:
            toggleRow(
                cell,
                title: "Read AGENTS.md",
                isOn: draft.contextFiles,
                identifier: "agent.nativeEdit.contextFiles"
            ) { [weak self] in self?.draft.contextFiles = $0 }
        case .sessionHistory:
            toggleRow(
                cell,
                title: "Read past sessions",
                isOn: draft.sessionHistory,
                identifier: "agent.nativeEdit.sessionHistory"
            ) { [weak self] in self?.draft.sessionHistory = $0 }
        default:
            break
        }
    }

    private func configureTextView(_ cell: SettingsTextViewRowCell, item: Item) {
        let lineHeight = UIFont.preferredFont(forTextStyle: .body).lineHeight
        switch item {
        case .name:
            cell.configure(
                text: draft.name,
                placeholder: "Name",
                identifier: "agent.nativeEdit.name",
                accessibilityLabel: "Name",
                minHeight: lineHeight + SettingsTextViewRowCell.verticalInsets,
                maxHeight: nil,
                singleLine: true,
                onChange: { [weak self] in self?.draft.name = $0 },
                onCaretMove: { [weak self] in self?.scrollCaretVisible(in: $0) }
            )
        case .description:
            cell.configure(
                text: draft.description,
                placeholder: "Description (optional)",
                identifier: "agent.nativeEdit.description",
                accessibilityLabel: "Description",
                minHeight: lineHeight * 2 + SettingsTextViewRowCell.verticalInsets,
                maxHeight: lineHeight * 5 + SettingsTextViewRowCell.verticalInsets,
                onChange: { [weak self] in self?.draft.description = $0 },
                onCaretMove: { [weak self] in self?.scrollCaretVisible(in: $0) }
            )
        case .prompt:
            cell.configure(
                text: draft.instructionText,
                placeholder: "",
                identifier: "agent.nativeEdit.prompt",
                accessibilityLabel: draft.host == nil ? "System prompt" : String(localized: "Instructions"),
                minHeight: 180,
                maxHeight: nil,
                onChange: { [weak self] in self?.draft.instructionText = $0 },
                onCaretMove: { [weak self] in self?.scrollCaretVisible(in: $0) }
            )
        default:
            break
        }
    }

    private func configureIndex(_ cell: SettingsIndexRowCell, item: Item) {
        switch item {
        case .model:
            // The model's own provider mark; the server's default has none to show.
            let mark = draft.model.managementNilIfBlank.map {
                SettingsIndexRowCell.Image.artwork(EntityIcon.image(.model($0), size: 22))
            }
            cell.configure(
                title: "Model", image: mark, value: draft.modelDisplayName,
                identifier: "agent.nativeEdit.model"
            ) { [weak self] in
                self?.presentModelPicker()
            }
        case .tools:
            cell.configure(
                title: "Pi Tools", image: nil, value: toolsSummary,
                identifier: "agent.nativeEdit.tools"
            ) { [weak self] in
                guard let self else { return }
                Router.push(
                    AgentToolSelectionViewController(
                        selection: .agent(draft, serverName: draft.serverName)
                    ),
                    from: self
                )
            }
        case .plugins:
            cell.configure(
                title: "Plugins", image: nil, value: draft.pluginsSummary,
                identifier: "agent.nativeEdit.plugins"
            ) { [weak self] in
                guard let self else { return }
                Router.push(AgentCapabilityPages.plugins(draft: draft), from: self)
            }
        case .mcpServers:
            cell.configure(
                title: "MCP Servers", image: nil, value: draft.mcpSummary,
                identifier: "agent.nativeEdit.mcpServers"
            ) { [weak self] in
                guard let self else { return }
                Router.push(AgentCapabilityPages.mcpServers(draft: draft), from: self)
            }
        case .skills:
            cell.configure(
                title: "Skills", image: nil, value: draft.skillsSummary,
                identifier: "agent.nativeEdit.skills"
            ) { [weak self] in
                guard let self else { return }
                Router.push(AgentCapabilityPages.skills(draft: draft), from: self)
            }
        case .workspaces:
            cell.configure(
                title: "Allowed Workspaces", image: nil,
                value: Self.selectionCount(draft.selectedAllowedWorkspaceIds.count), identifier: "agent.nativeEdit.workspaces"
            ) { [weak self] in
                guard let self else { return }
                Router.push(AgentWorkspaceSelectionViewController(draft: draft), from: self)
            }
        case .hostTools:
            cell.configure(title: String(localized: "Tools"), image: nil, value: draft.hostToolsSummary, identifier: "agent.nativeEdit.hostTools") { [weak self] in
                guard let self else { return }
                Router.push(draft.hostToolsPage(), from: self)
            }
        case .hostPlaces:
            let value = draft.workspaceConstraintMode == .inherit
                ? String(localized: "Every Project") : Self.selectionCount(draft.selectedAllowedWorkspaceIds.count)
            cell.configure(title: String(localized: "Works In"), image: nil, value: value, identifier: "agent.nativeEdit.hostPlaces") { [weak self] in
                guard let self else { return }
                Router.push(draft.hostPlacesPage(), from: self)
            }
        case .mayStart:
            let names = (draft.host?.others ?? []).filter { draft.host?.mayStart.contains($0.id) == true }.map(\.name)
            cell.configure(
                title: String(localized: "May Start"), image: nil, value: names.count > 2 ? "\(names.count)" : names.isEmpty ? "None" : names.joined(separator: ", "),
                identifier: "agent.nativeEdit.mayStart"
            ) { [weak self] in
                guard let self else { return }
                Router.push(draft.hostMayStartPage(), from: self)
            }
        default:
            break
        }
    }

    private func configureMenu(_ cell: SettingsMenuRowCell, item: Item) {
        switch item {
        case .promptMode:
            let currentMode = draft.instructionMode
            cell.configure(
                title: "Prompt Mode",
                identifier: "agent.nativeEdit.promptMode",
                value: Self.instructionModeTitle(currentMode),
                menu: { [weak self] in
                    AgentInstructionMode.allCases.map { mode in
                        SettingsMenuOption(
                            title: Self.instructionModeTitle(mode),
                            selected: currentMode == mode
                        ) { [weak self] in
                            self?.draft.instructionMode = mode
                        }
                    }
                }
            )
        case .thinking:
            let levels: [ThinkingLevel?] = (draft.host == nil ? [nil] : []) + ThinkingLevel.allCases.map(Optional.some)
            let currentLevel = draft.thinkingLevel
            cell.configure(
                title: "Thinking",
                identifier: "agent.nativeEdit.thinking",
                value: currentLevel?.displayTitle ?? "Default",
                menu: { [weak self] in
                    levels.map { option in
                        SettingsMenuOption(
                            title: option?.displayTitle ?? "Default",
                            selected: currentLevel == option
                        ) { [weak self] in
                            self?.draft.thinkingLevel = option
                        }
                    }
                }
            )
        case .chatStyle:
            cell.configureChatStyle(draft.chatStyle, identifier: "agent.nativeEdit.chatStyle") { [weak self] in
                self?.draft.chatStyle = $0
            }
        case .startedAs:
            let current = draft.host?.startedAs ?? .session
            func title(_ startedAs: AgentStartedAs) -> String {
                startedAs == .session ? String(localized: "Its Own Session") : String(localized: "Subagent")
            }
            cell.configure(
                title: String(localized: "When an Agent Starts It"), identifier: "agent.nativeEdit.startedAs", value: title(current),
                menu: { [weak self] in
                    AgentStartedAs.allCases.map { each in
                        SettingsMenuOption(title: title(each), selected: each == current) { [weak self] in self?.draft.host?.startedAs = each }
                    }
                }
            )
        case .runtime:
            let runtime = draft.requiredRuntime
            // Sandbox only where the server's host can boot one, unless the Agent already needs it.
            let sandbox = runtime == .sandbox || draft.connection.sandboxAvailable
            let options: [WorkspaceRuntime?] = [nil, .host] + (sandbox ? [.sandbox] : [])
            cell.configure(
                title: "Runtime",
                identifier: "agent.nativeEdit.requiredRuntime",
                value: Self.runtimeTitle(runtime),
                menu: { [weak self] in
                    options.map { option in
                        SettingsMenuOption(title: Self.runtimeTitle(option), selected: runtime == option) { [weak self] in
                            self?.draft.requiredRuntime = option
                        }
                    }
                }
            )
        case .engine:
            let engine = draft.requiredEngine
            let options: [SessionEngine?] = [nil, .durable]
            cell.configure(
                title: "Engine",
                identifier: "agent.nativeEdit.requiredEngine",
                value: Self.engineTitle(engine),
                menu: { [weak self] in
                    options.map { option in
                        SettingsMenuOption(title: Self.engineTitle(option), selected: engine == option) { [weak self] in
                            self?.draft.setRequiredEngine(option)
                        }
                    }
                }
            )
        case .workspaceMode:
            let mode = draft.workspaceConstraintMode
            cell.configure(
                title: "Workspaces",
                identifier: "agent.nativeEdit.workspaceMode",
                value: mode == .exact ? "Allowed list" : "Any workspace",
                menu: { [weak self] in
                    [
                        SettingsMenuOption(title: "Any workspace", selected: mode == .inherit) { [weak self] in
                            self?.draft.workspaceConstraintMode = .inherit
                        },
                        SettingsMenuOption(title: "Allowed list", selected: mode == .exact) { [weak self] in
                            self?.draft.workspaceConstraintMode = .exact
                        },
                    ]
                }
            )
        default:
            break
        }
    }

    /// How an instruction mode reads, in the row and in its choices.
    private static func instructionModeTitle(_ mode: AgentInstructionMode) -> String {
        switch mode {
        case .append: "Append"
        case .replace: "Replace"
        }
    }

    /// How a launch's required runtime reads, in the row and in its choices.
    private static func runtimeTitle(_ runtime: WorkspaceRuntime?) -> String {
        runtime?.rawValue.capitalized ?? "Any runtime"
    }

    /// How a launch's required engine reads, in the row and in its choices.
    private static func engineTitle(_ engine: SessionEngine?) -> String {
        engine?.rawValue.capitalized ?? "Any engine"
    }

    private func configureState(_ cell: SettingsStateRowCell, item: Item) {
        guard item == .error else { return }
        cell.configure(.failure(draft.error ?? "", retry: nil), identifier: "agent.nativeEdit.error")
    }

    private static func selectionCount(_ count: Int) -> String {
        count == 0 ? "None" : "\(count)"
    }

    private func scrollCaretVisible(in textView: UITextView) {
        // After the cell grows for the new line.
        DispatchQueue.main.async { [weak self, weak textView] in
            guard let self, let textView, let range = textView.selectedTextRange else { return }
            let caret = textView.convert(textView.caretRect(for: range.end), to: collectionView)
            collectionView.scrollRectToVisible(caret.insetBy(dx: 0, dy: -12), animated: false)
        }
    }

    override func rowActions(for item: Item) -> [ListRowAction] {
        guard case .fallbackModel(let model) = item else { return [] }
        return [ListRowAction(title: "Remove", systemImage: "trash", style: .destructive) { [weak self] completion in
            self?.draft.fallbackModels.removeAll { $0 == model }
            completion(true)
        }]
    }

    // MARK: - Model picker

    /// Adds the picked model to the end of the fallback list, once.
    private func presentFallbackModelPicker() {
        let draft = draft
        let picker = ModelPickerViewController(
            currentModel: nil,
            chatState: draft.connection.chatState,
            apiClient: { [connection = draft.connection] in connection.apiClient },
            hostDisplayName: draft.connection.shownServerName,
            onSelect: { selected in
                let model = ModelSwitchPolicy.fullModelID(for: selected)
                if !draft.fallbackModels.contains(model) { draft.fallbackModels.append(model) }
            },
            canEditModelList: draft.connection.keepsModelList
        )
        Router.present(picker, presentation: .sheet.inNavigation(), from: self)
    }

    /// The picker gets this editor's server explicitly.
    private func presentModelPicker() {
        let draft = draft
        let picker = ModelPickerViewController(
            currentModel: draft.model.managementNilIfBlank,
            chatState: draft.connection.chatState,
            apiClient: { [connection = draft.connection] in connection.apiClient },
            hostDisplayName: draft.connection.shownServerName,
            onSelect: { selected in
                draft.model = ModelSwitchPolicy.fullModelID(for: selected)
                AppPreferences.RecentModels.record(draft.model)
            },
            canEditModelList: draft.connection.keepsModelList
        )
        Router.present(picker, presentation: .sheet.inNavigation(), from: self)
    }
}
