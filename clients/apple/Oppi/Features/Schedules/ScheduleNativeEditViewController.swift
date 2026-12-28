import UIKit

/// Edit Schedule: a schedule's name, trigger, prompt, and what it starts. A
/// draft form on the settings base: its edits live in `ScheduleEditDraft`, Save
/// sends them and Cancel drops them. Presented in a navigation controller; the
/// time zone list and the model picker are sheets over it.
///
/// Schedule Agent (`init(event:…)`) is the same form for a new one-time schedule
/// made from a calendar event: no Cadence, a When row that sets Run At from the
/// event (at its start, minutes before, at its end), and Save creates it once this
/// device allows the model's provider (AI sharing consent), since its runs send the
/// event's details there.
final class ScheduleNativeEditViewController: ListScreenController<
    ScheduleNativeEditViewController.Section, ScheduleNativeEditViewController.Item
> {
    enum Section: Hashable, Sendable { case schedule, instructions, target, error }
    enum Item: Hashable, Sendable {
        case name, cadence, eventOffset, runAt, interval, weekday, time, cron, timeZone
        case prompt
        case workspace, agent, model, useDefaultModel, thinking, sessionName, session, delivery
        case error
    }

    private let draft: ScheduleEditDraft
    private let projectIcons = ProjectIcons()
    private let apiClient: APIClient?
    private let onSaved: (AgentSchedule, AgentScheduleSummary) -> Void
    private var loadTask: Task<Void, Never>?

    private lazy var cancelItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
        guard let self else { return }
        Router.finish(self)
    })
    private lazy var saveItem: UIBarButtonItem = {
        let item = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.save() })
        item.accessibilityLabel = "Save"
        item.accessibilityIdentifier = "schedule.nativeEdit.save"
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
    private lazy var dateRow = UICollectionView.CellRegistration<ScheduleDateRowCell, Item> { [weak self] cell, _, item in
        self?.configureDate(cell, item: item)
    }
    private lazy var cronRow = UICollectionView.CellRegistration<ScheduleCronRowCell, Item> { [weak self] cell, _, _ in
        guard let self else { return }
        let trigger = draft.triggerDraft
        cell.configure(
            expression: trigger.customExpression,
            fieldLabels: trigger.customFieldLabels,
            hint: trigger.customAccessibilityHint,
            error: trigger.customExpressionError,
            guidance: trigger.customGuidanceText,
            identifier: "schedule.nativeEdit.cronExpression"
        ) { [weak self] in self?.draft.triggerDraft.customExpression = $0 }
    }
    private lazy var indexRow = UICollectionView.CellRegistration<SettingsIndexRowCell, Item> { [weak self] cell, _, item in
        self?.configureIndex(cell, item: item)
    }
    private lazy var menuRow = UICollectionView.CellRegistration<SettingsMenuRowCell, Item> { [weak self] cell, _, item in
        self?.configureMenu(cell, item: item)
    }
    private lazy var actionRow = UICollectionView.CellRegistration<SettingsActionRowCell, Item> { [weak self] cell, _, _ in
        cell.configure(title: "Use Agent or Server Default Model", identifier: "schedule.nativeEdit.useDefaultModel") { [weak self] in
            self?.draft.model = ""
        }
    }
    private lazy var errorRow = UICollectionView.CellRegistration<SettingsStateRowCell, Item> { [weak self] cell, _, _ in
        cell.configure(.failure(self?.draft.error ?? "", retry: nil), identifier: "schedule.nativeEdit.error")
    }

    convenience init(
        schedule: AgentSchedule,
        apiClient: APIClient?,
        connection: ServerConnection,
        serverName: String,
        onSaved: @escaping (AgentSchedule, AgentScheduleSummary) -> Void
    ) {
        self.init(
            draft: ScheduleEditDraft(schedule: schedule, connection: connection, serverName: serverName),
            title: "Edit Schedule",
            apiClient: apiClient,
            onSaved: onSaved
        )
    }

    /// Schedule Agent: a new one-time schedule for `event`.
    convenience init(
        event: ScheduleCalendarEvent,
        apiClient: APIClient?,
        connection: ServerConnection,
        serverName: String,
        onSaved: @escaping (AgentSchedule, AgentScheduleSummary) -> Void
    ) {
        self.init(
            draft: ScheduleEditDraft(event: event, connection: connection, serverName: serverName),
            title: String(localized: "Schedule Agent"),
            apiClient: apiClient,
            onSaved: onSaved
        )
    }

    private init(
        draft: ScheduleEditDraft,
        title: String,
        apiClient: APIClient?,
        onSaved: @escaping (AgentSchedule, AgentScheduleSummary) -> Void
    ) {
        self.draft = draft
        self.apiClient = apiClient
        self.onSaved = onSaved
        super.init(
            title: title,
            listIdentifier: "schedule.nativeEdit.list",
            scope: .server(draft.serverName),
            headers: true,
            // The prompt editor scrolls above the keyboard.
            endsAtKeyboard: true,
            dismissesKeyboardOnDrag: true
        )
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        // The prompt editor grows as its text does.
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        navigationItem.leftBarButtonItem = cancelItem
        loadTask = Task { [draft, apiClient] in await draft.loadAgents(apiClient: apiClient) }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true || isMovingFromParent {
            loadTask?.cancel()
        }
    }

    override func updateProperties() {
        // Ahead of the pass that draws the rows.
        projectIcons.follow([draft.connection])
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
            // A new schedule's runs send its prompt to the model's provider with no app
            // present, so this device allows that provider before it is saved.
            if draft.schedule == nil {
                let allowed = await AISharingConsentPrompt.requestModelSharing(
                    modelId: draft.model.managementNilIfBlank, serverId: nil, connection: draft.connection, from: self
                )
                guard allowed else { return }
            }
            guard let saved = await draft.save(apiClient: apiClient) else {
                showError()
                return
            }
            onSaved(saved.schedule, saved.summary)
            Router.finish(self)
        }
    }

    /// The refusal's row is the form's last, usually off screen: brings it into view.
    private func showError() {
        setNeedsUpdateProperties()
        updatePropertiesIfNeeded()
        view.layoutIfNeeded()
        guard let row = indexPath(for: .error) else { return }
        collectionView.scrollToItem(at: row, at: .bottom, animated: true)
    }

    // MARK: - Sections

    override func sections() -> [ListSection<Section, Item>] {
        // An event's schedule runs once, so it has no Cadence.
        var schedule: [Item] = draft.event == nil ? [.name, .cadence] : [.name, .eventOffset]
        switch draft.triggerDraft.cadence {
        case .oneTime: schedule.append(.runAt)
        case .interval: schedule.append(.interval)
        case .daily: schedule.append(.time)
        case .weekly: schedule += [.weekday, .time]
        case .custom: schedule.append(.cron)
        }
        schedule.append(.timeZone)

        let target: [Item] = draft.isNewSessionAction
            ? [.workspace, .agent, .model] + (draft.model.isEmpty ? [] : [.useDefaultModel]) + [.thinking, .sessionName]
            : [.workspace, .session, .delivery]
        var sections: [ListSection<Section, Item>] = [
            .init(.schedule, header: "Schedule", items: schedule),
            .init(.instructions, header: "Instructions", items: [.prompt]),
            .init(.target, header: draft.isNewSessionAction ? "Start New Session" : "Existing Session", items: target),
        ]
        if draft.error != nil {
            sections.append(.init(.error, items: [.error]))
        }
        return sections
    }

    /// The draft values a row is drawn from; see `AgentNativeEditViewController`.
    override func inputs(of item: Item) -> AnyHashable {
        let trigger = draft.triggerDraft
        switch item {
        case .name: return AnyHashable(draft.name)
        case .cadence: return AnyHashable(trigger.cadence)
        case .eventOffset: return AnyHashable(trigger.oneTimeDate)
        case .runAt: return AnyHashable([AnyHashable(trigger.oneTimeDate), AnyHashable(trigger.timeZone)])
        case .interval: return AnyHashable([AnyHashable(trigger.intervalMs), AnyHashable(draft.intervalOptions)])
        case .weekday: return AnyHashable(trigger.weekday)
        case .time: return AnyHashable([AnyHashable(trigger.timeOfDay), AnyHashable(trigger.timeZone)])
        case .cron: return AnyHashable([trigger.customExpression])
        case .timeZone: return AnyHashable(trigger.timeZone)
        case .prompt: return AnyHashable(draft.prompt)
        case .workspace: return AnyHashable([
            AnyHashable(draft.workspaceId), AnyHashable(draft.workspaces.map(\.id)),
            AnyHashable(draft.workspaces.map { ProjectIcons.entity(of: $0, on: draft.connection) }), AnyHashable(EntityIcon.loadGeneration),
        ])
        case .agent: return AnyHashable([
            AnyHashable(draft.agentId), AnyHashable(draft.agents.map(\.id)), AnyHashable(EntityIcon.loadGeneration),
        ])
        case .model: return AnyHashable(draft.model)
        case .useDefaultModel: return AnyHashable(0)
        case .thinking: return AnyHashable(draft.thinkingLevel)
        case .sessionName: return AnyHashable(draft.sessionName)
        case .session: return AnyHashable([AnyHashable(draft.targetSessionId), AnyHashable(draft.availableSessions.map(\.id))])
        case .delivery: return AnyHashable(draft.streamingBehavior)
        case .error: return AnyHashable(draft.error)
        }
    }

    // MARK: - Rows

    override func prepareRegistrations() {
        _ = (textViewRow, dateRow, cronRow, indexRow, menuRow, actionRow, errorRow)
    }

    override func dequeue(_ item: Item, at indexPath: IndexPath) -> UICollectionViewCell {
        switch item {
        case .name, .sessionName, .prompt:
            collectionView.dequeueConfiguredReusableCell(using: textViewRow, for: indexPath, item: item)
        case .runAt, .time:
            collectionView.dequeueConfiguredReusableCell(using: dateRow, for: indexPath, item: item)
        case .cron:
            collectionView.dequeueConfiguredReusableCell(using: cronRow, for: indexPath, item: item)
        case .timeZone, .model:
            collectionView.dequeueConfiguredReusableCell(using: indexRow, for: indexPath, item: item)
        case .cadence, .eventOffset, .interval, .weekday, .workspace, .agent, .thinking, .session, .delivery:
            collectionView.dequeueConfiguredReusableCell(using: menuRow, for: indexPath, item: item)
        case .useDefaultModel:
            collectionView.dequeueConfiguredReusableCell(using: actionRow, for: indexPath, item: item)
        case .error:
            collectionView.dequeueConfiguredReusableCell(using: errorRow, for: indexPath, item: item)
        }
    }

    private func configureTextView(_ cell: SettingsTextViewRowCell, item: Item) {
        let line = UIFont.preferredFont(forTextStyle: .body).lineHeight + SettingsTextViewRowCell.verticalInsets
        let scroll: (UITextView) -> Void = { [weak self] in self?.scrollCaretVisible(in: $0) }
        switch item {
        case .name:
            cell.configure(
                text: draft.name, placeholder: "Name", identifier: "schedule.nativeEdit.name",
                accessibilityLabel: "Name", minHeight: line, maxHeight: nil, singleLine: true,
                onChange: { [weak self] in self?.draft.name = $0 }, onCaretMove: scroll
            )
        case .sessionName:
            cell.configure(
                text: draft.sessionName, placeholder: "Session title (optional)",
                identifier: "schedule.nativeEdit.sessionName", accessibilityLabel: "Session title",
                minHeight: line, maxHeight: nil, singleLine: true,
                onChange: { [weak self] in self?.draft.sessionName = $0 }, onCaretMove: scroll
            )
        default:
            cell.configure(
                text: draft.prompt, placeholder: "", identifier: "schedule.nativeEdit.prompt",
                accessibilityLabel: "Schedule prompt", minHeight: 180, maxHeight: nil,
                onChange: { [weak self] in self?.draft.prompt = $0 }, onCaretMove: scroll
            )
        }
    }

    private func configureDate(_ cell: ScheduleDateRowCell, item: Item) {
        let trigger = draft.triggerDraft
        let timeZone = TimeZone(identifier: trigger.timeZone) ?? .current
        if item == .runAt {
            cell.configure(
                title: "Run At", mode: .dateAndTime, date: trigger.oneTimeDate, timeZone: timeZone,
                identifier: "schedule.nativeEdit.runAt"
            ) { [weak self] in self?.draft.triggerDraft.oneTimeDate = $0 }
        } else {
            cell.configure(
                title: "Time", mode: .time, date: trigger.timeOfDay, timeZone: timeZone,
                identifier: "schedule.nativeEdit.time"
            ) { [weak self] in self?.draft.triggerDraft.timeOfDay = $0 }
        }
    }

    private func configureIndex(_ cell: SettingsIndexRowCell, item: Item) {
        if item == .timeZone {
            cell.configure(
                title: "Time Zone",
                image: nil,
                value: Self.timeZoneDisplayName(draft.triggerDraft.timeZone),
                identifier: "schedule.nativeEdit.timeZone"
            ) { [weak self] in self?.presentTimeZonePicker() }
        } else {
            // The model's own provider mark; a model that follows the Agent or the
            // server has none to show.
            let mark = draft.model.managementNilIfBlank.map {
                SettingsIndexRowCell.Image.artwork(EntityIcon.image(.model($0), size: 22))
            }
            cell.configure(
                title: "Model",
                image: mark,
                value: draft.modelDisplayName,
                identifier: "schedule.nativeEdit.model"
            ) { [weak self] in self?.presentModelPicker() }
        }
    }

    private func configureMenu(_ cell: SettingsMenuRowCell, item: Item) {
        let trigger = draft.triggerDraft
        let assets = draft.connection.iconAssetCache
        switch item {
        case .cadence:
            cell.configure(
                title: "Cadence",
                identifier: "schedule.nativeEdit.cadence",
                value: trigger.cadence.title,
                menu: { [weak self] in
                    ScheduleTriggerDraft.Cadence.allCases.map { cadence in
                        SettingsMenuOption(title: cadence.title, selected: trigger.cadence == cadence) { [weak self] in
                            self?.draft.triggerDraft.cadence = cadence
                        }
                    }
                }
            )
        case .eventOffset:
            let current = draft.eventOffset
            cell.configure(
                title: String(localized: "When"),
                identifier: "schedule.nativeEdit.eventOffset",
                value: current?.title ?? String(localized: "Custom"),
                menu: { [weak self] in
                    ScheduleEventOffset.allCases.map { offset in
                        SettingsMenuOption(title: offset.title, selected: offset == current) { [weak self] in
                            self?.draft.chooseEventOffset(offset)
                        }
                    }
                }
            )
        case .interval:
            let intervals = draft.intervalOptions
            cell.configure(
                title: "Repeat",
                identifier: "schedule.nativeEdit.interval",
                value: "Every \(AgentScheduleTrigger.intervalSummary(trigger.intervalMs))",
                menu: { [weak self] in
                    intervals.map { interval in
                        SettingsMenuOption(
                            title: "Every \(AgentScheduleTrigger.intervalSummary(interval))",
                            selected: trigger.intervalMs == interval
                        ) { [weak self] in
                            self?.draft.triggerDraft.intervalMs = interval
                        }
                    }
                }
            )
        case .weekday:
            cell.configure(
                title: "Day",
                identifier: "schedule.nativeEdit.weekday",
                value: ScheduleTriggerDraft.weekdayTitle(trigger.weekday),
                menu: { [weak self] in
                    (0..<7).map { weekday in
                        SettingsMenuOption(
                            title: ScheduleTriggerDraft.weekdayTitle(weekday),
                            selected: trigger.weekday == weekday
                        ) { [weak self] in
                            self?.draft.triggerDraft.weekday = weekday
                        }
                    }
                }
            )
        case .workspace:
            let workspaces = draft.workspaces
            let listed = workspaces.first { $0.id == draft.workspaceId }
            let current = draft.connection.hasPlaces ? String(localized: "Current project") : "Current workspace"
            cell.configure(
                title: draft.connection.hasPlaces ? String(localized: "Project") : "Workspace",
                image: workspaceIcon(listed, assets: assets),
                identifier: "schedule.nativeEdit.workspace",
                value: listed?.name ?? current,
                menu: { [weak self] in
                    guard let self else { return [] }
                    var options: [SettingsMenuOption] = []
                    if listed == nil {
                        options.append(SettingsMenuOption(title: current, selected: true) {})
                    }
                    options += workspaces.map { workspace in
                        SettingsMenuOption(
                            title: workspace.name,
                            image: workspaceIcon(workspace, assets: assets),
                            selected: workspace.id == draft.workspaceId
                        ) { [weak self] in self?.draft.selectWorkspace(workspace.id) }
                    }
                    return options
                }
            )
        case .agent:
            let agents = draft.agents
            // No saved Agent follows Pi: the row and its choice wear the Pi avatar.
            let saved = agents.first { $0.id == draft.agentId }
            let current: IconEntity = saved.map { .agent($0.icon) } ?? (draft.agentId.isEmpty ? .pi : .agent(nil))
            cell.configure(
                title: "Agent",
                image: EntityIcon.image(current, size: 22, assets: assets),
                identifier: "schedule.nativeEdit.agent",
                value: saved?.name ?? (draft.agentId.isEmpty ? "No saved Agent" : "Current saved Agent"),
                menu: { [weak self] in
                    guard let self else { return [] }
                    var options: [SettingsMenuOption] = [
                        SettingsMenuOption(
                            title: "No saved Agent",
                            image: EntityIcon.image(.pi, size: 22),
                            selected: draft.agentId.isEmpty
                        ) { [weak self] in self?.draft.agentId = "" },
                    ]
                    if !draft.agentId.isEmpty, saved == nil {
                        options.append(SettingsMenuOption(title: "Current saved Agent", selected: true) {})
                    }
                    options += agents.map { agent in
                        SettingsMenuOption(
                            title: agent.name,
                            image: EntityIcon.image(.agent(agent.icon), size: 22, assets: assets),
                            selected: agent.id == draft.agentId
                        ) { [weak self] in self?.draft.agentId = agent.id }
                    }
                    return options
                }
            )
        case .thinking:
            let levels: [ThinkingLevel?] = [nil] + ThinkingLevel.allCases.map(Optional.some)
            let currentLevel = draft.thinkingLevel
            cell.configure(
                title: "Thinking",
                identifier: "schedule.nativeEdit.thinking",
                value: currentLevel?.displayTitle ?? "Agent or server default",
                menu: { [weak self] in
                    levels.map { option in
                        SettingsMenuOption(
                            title: option?.displayTitle ?? "Agent or server default",
                            selected: currentLevel == option
                        ) { [weak self] in
                            self?.draft.thinkingLevel = option
                        }
                    }
                }
            )
        case .session:
            let sessions = draft.availableSessions
            var options: [SettingsMenuOption] = []
            if !draft.targetSessionId.isEmpty, !sessions.contains(where: { $0.id == draft.targetSessionId }) {
                options.append(SettingsMenuOption(title: "Current session", selected: true) {})
            }
            options += sessions.map { session in
                SettingsMenuOption(title: session.displayTitle, selected: session.id == draft.targetSessionId) { [weak self] in
                    self?.draft.targetSessionId = session.id
                }
            }
            let shown = options.first { $0.selected }?.title
            cell.configure(
                title: "Session",
                identifier: "schedule.nativeEdit.session",
                value: shown,
                menu: { options }
            )
        case .delivery:
            let behaviors: [ExistingSessionStreamingBehavior?] = [nil] + ExistingSessionStreamingBehavior.allCases.map(Optional.some)
            let currentBehavior = draft.streamingBehavior
            cell.configure(
                title: "Delivery",
                identifier: "schedule.nativeEdit.delivery",
                value: currentBehavior?.displayName ?? "Automatic",
                menu: { [weak self] in
                    behaviors.map { option in
                        SettingsMenuOption(
                            title: option?.displayName ?? "Automatic",
                            selected: currentBehavior == option
                        ) { [weak self] in
                            self?.draft.streamingBehavior = option
                        }
                    }
                }
            )
        default:
            break
        }
    }

    private static func timeZoneDisplayName(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "_", with: " ")
    }

    /// A workspace's artwork with its sandbox mark, as every other row draws it.
    /// A workspace the server no longer lists draws the default icon, so the
    /// section's rows keep one left edge.
    private func workspaceIcon(_ workspace: Workspace?, assets: IconAssetCache?) -> UIImage {
        EntityIcon.image(ProjectIcons.entity(of: workspace, on: draft.connection), size: 22, assets: assets)
    }

    private func scrollCaretVisible(in textView: UITextView) {
        // After the cell grows for the new line.
        DispatchQueue.main.async { [weak self, weak textView] in
            guard let self, let textView, let range = textView.selectedTextRange else { return }
            let caret = textView.convert(textView.caretRect(for: range.end), to: collectionView)
            collectionView.scrollRectToVisible(caret.insetBy(dx: 0, dy: -12), animated: false)
        }
    }

    // MARK: - Sheets

    private func presentTimeZonePicker() {
        let draft = draft
        let picker = ScheduleTimeZonePickerViewController(
            selection: draft.triggerDraft.timeZone,
            serverName: draft.serverName
        ) { draft.triggerDraft.timeZone = $0 }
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

/// The time zones a schedule can run in, filtered by the search bar in the
/// navigation bar. Choosing one reports it and closes the sheet.
final class ScheduleTimeZonePickerViewController: ListScreenController<
    ScheduleTimeZonePickerViewController.Section, String
> {
    enum Section: Hashable, Sendable { case zones }

    private let selection: String
    private let onSelect: (String) -> Void
    private let search = ScreenSearchController(prompt: "Search time zones")
    private var searchText = "" {
        didSet { setNeedsUpdateProperties() }
    }
    private lazy var zoneRow = UICollectionView.CellRegistration<SettingsSelectionRowCell, String> { [weak self] cell, _, identifier in
        guard let self else { return }
        cell.configure(
            title: identifier.replacingOccurrences(of: "_", with: " "),
            mark: .trailingCheck,
            isChosen: identifier == selection,
            identifier: "schedule.timeZone.\(identifier)"
        ) { [weak self] in
            guard let self else { return }
            onSelect(identifier)
            Router.finish(self)
        }
    }

    init(selection: String, serverName: String, onSelect: @escaping (String) -> Void) {
        self.selection = selection
        self.onSelect = onSelect
        super.init(title: "Time Zone", listIdentifier: "schedule.timeZone.list", scope: .server(serverName))
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            Router.finish(self)
        })
        search.install(on: self, alwaysVisible: false)
        search.onTextChange = { [weak self] text in
            guard let self, text != searchText else { return }
            searchText = text
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        search.hostDidAppear(self)
    }

    /// `_` is a word separator for the matcher, so "new york" finds America/New_York.
    override func sections() -> [ListSection<Section, String>] {
        let identifiers = searchText.isEmpty
            ? TimeZone.knownTimeZoneIdentifiers
            : TimeZone.knownTimeZoneIdentifiers.filter { FuzzyMatch.matchesAny(query: searchText, fields: [$0]) }
        return [ListSection(.zones, items: identifiers)]
    }

    override func inputs(of item: String) -> AnyHashable {
        AnyHashable(item == selection)
    }

    override func prepareRegistrations() {
        _ = zoneRow
    }

    override func dequeue(_ item: String, at indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueConfiguredReusableCell(using: zoneRow, for: indexPath, item: item)
    }
}
