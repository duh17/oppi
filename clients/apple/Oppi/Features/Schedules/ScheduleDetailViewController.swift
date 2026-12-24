import UIKit

/// One schedule: how its last run went, when and what it runs with, the Enabled
/// switch, what each run is told, and its recent runs. Edit and Run Now (or
/// Restore) float over the end of the page (`PageFootView`), above the compact
/// Oppi bar that describes a change; they step back while that is typed in, and
/// stand in the page at the accessibility text sizes. The actions menu offers
/// Archive. Changes go back to the list through `onChanged`.
///
/// A `ListScreenController`: the base owns the list, the snapshot, the section
/// headings, and the load on appearance and pull to refresh. This page keeps
/// its rows, its bar items, the composer, and the sheets it opens.
@MainActor
final class ScheduleDetailViewController: ListScreenController<ScheduleDetailViewController.Section, ScheduleDetailViewController.Item> {
    enum Section: Hashable, Sendable { case summary, status, facts, instructions, history }
    enum Item: Hashable, Sendable {
        case summary
        case when
        case detail(title: String, value: String)
        case enabled
        case prompt
        case noRuns
        case run(String)
    }

    private let root: AppRootEnvironment
    private let scheduleId: String
    private let onChanged: (AgentScheduleSummary) -> Void
    private let actionsItem = UIBarButtonItem()

    private let nativeEditor = RouterModalPresenter()
    private let promptReader = RouterModalPresenter()
    private let composer: GuidedControlComposerController
    /// Edit and Run Now, or Restore, over the end of the page.
    private let foot = PageFootView()
    private var footKey: AnyHashable?

    private var schedule: AgentSchedule? {
        didSet { setNeedsUpdateProperties() }
    }
    private var runs: [AgentScheduleRunSummary] = [] {
        didSet { setNeedsUpdateProperties() }
    }
    /// The runs as the server's calendar has them, by id, on a server that keeps its own marks:
    /// most of the listed runs' sessions aren't loaded in the app.
    private var calendarRuns: [String: ScheduleCalendarRun] = [:] {
        didSet { setNeedsUpdateProperties() }
    }
    private var agentNamesById: [String: String] = [:] {
        didSet { setNeedsUpdateProperties() }
    }
    /// The run whose put-away session is being brought back, until its answer comes, another run
    /// is tapped, or the page leaves.
    private var openingRun: String? {
        didSet { setNeedsUpdateProperties() }
    }
    private var isMutating = false {
        didSet { setNeedsUpdateProperties() }
    }
    /// A failure of something the page did (a failed run or change), which shows
    /// as an alert. A failed load is the base's `loadFailure`.
    private var error: String? {
        didSet { setNeedsUpdateProperties() }
    }
    private var showNativeEdit = false {
        didSet { setNeedsUpdateProperties() }
    }
    private var showPromptReader = false {
        didSet { setNeedsUpdateProperties() }
    }

    init(root: AppRootEnvironment, scheduleId: String, onChanged: @escaping (AgentScheduleSummary) -> Void) {
        self.root = root
        self.scheduleId = scheduleId
        self.onChanged = onChanged
        composer = GuidedControlComposerController(
            configuration: GuidedControlComposerConfiguration(
                domain: .schedules,
                intent: .revise,
                presentation: .compact,
                placeholder: "Describe a change…"
            ),
            root: root
        )
        super.init(
            title: "Schedule", listIdentifier: "schedule.detail.list",
            headers: true, footers: true,
            dismissesKeyboardOnDrag: true
        )
        traitOverrides.appRootEnvironment = root
        actionsItem.image = UIImage(systemName: "ellipsis.circle")
        actionsItem.accessibilityLabel = "Schedule actions"
        actionsItem.accessibilityIdentifier = "schedule.detail.actions"
        SystemVerticalBar.prefersRail(actionsItem)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var palette: ThemePalette { root.themeStore.activeThemeID.palette }
    private var connection: ServerConnection { root.windowConnectionOrStandIn }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        composer.install(in: self)
        foot.install(in: view, over: collectionView)
        for presenter in [nativeEditor, promptReader] { presenter.anchor = self }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setToolbarHidden(true, animated: animated)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        for presenter in [nativeEditor, promptReader] { presenter.sync() }
        // An error that arrived while the screen was off screen shows now.
        setNeedsUpdateProperties()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        followTask?.cancel()
        followTask = nil
        openingRun = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The bar grows with what is typed, and the keyboard stands under it: the buttons leave it the room.
        let keyboardTop = view.keyboardLayoutGuide.layoutFrame.minY
        let isTyping = keyboardTop < view.bounds.maxY - view.safeAreaInsets.bottom - 1
        if isTyping != stepsBackForTyping {
            stepsBackForTyping = isTyping
            setNeedsUpdateProperties()
        }
        foot.rest(on: composer.view.isHidden ? nil : composer.view)
        if foot.isHidden { composer.insetContent(of: collectionView) } else { foot.insetContent() }
    }

    /// The keyboard is up for the Oppi bar.
    private var stepsBackForTyping = false

    override func updateProperties() {
        let open = openSessions
        super.updateProperties()
        // Once a mark says its question was answered or its run ended, the calendar's facts are out
        // of date: the question would show again when the answer is read, and a run cut at its time
        // limit says so only there. A covered page loads when it appears.
        let changed = open.filter { openSessions[$0.key] != $0.value }.keys
        if isShowing, !changed.isEmpty {
            changedRuns.formUnion(changed)
            settles = true
            loadRunsAgain()
        }
        followOpenRuns()
        title = schedule?.name ?? "Schedule"
        updateBarItems()
        updateComposer()
        updateFoot()
        updateModals()
        // OK clears only the error the person read, never a newer one. A failed
        // load is the base's row, not this alert.
        errorAlerts.sync(title: "Schedule", message: error) { [weak self] shown in
            guard let self, error == shown else { return }
            error = nil
        }
    }

    /// Any loaded schedule can be revised, archived or not, until a change to
    /// it is in flight, as its menu item was.
    private func updateComposer() {
        composer.model.updateTarget(
            id: schedule?.id, name: schedule?.name, path: nil, workspaceId: schedule?.action.workspaceId
        )
        composer.model.isDisabled = isMutating
        composer.setHidden(schedule == nil)
    }

    private func updateBarItems() {
        guard let schedule else {
            ListScreen.setBarItems(trailing: [], leading: [], on: navigationItem)
            return
        }
        // An archived schedule has only Restore and the Oppi bar.
        guard schedule.status != .archived else {
            ListScreen.setBarItems(trailing: [], leading: [], on: navigationItem)
            return
        }
        let archive = UIAction(
            title: "Archive",
            image: UIImage(systemName: "archivebox"),
            attributes: isMutating ? [.disabled, .destructive] : .destructive
        ) { [weak self] _ in
            self?.confirmArchive()
        }
        archive.accessibilityIdentifier = "schedule.detail.archive"
        actionsItem.menu = UIMenu(children: [archive])
        ListScreen.setBarItems(trailing: [actionsItem], leading: [], on: navigationItem)
    }

    // MARK: - Buttons

    /// An accessibility text size: the buttons stand in the page, where floating ones would hide what is read.
    private var isLarge: Bool { traitCollection.preferredContentSizeCategory.isAccessibilityCategory }

    /// Run Now and Edit; an archived schedule has Restore alone.
    private func pageButtons() -> [PageButton] {
        guard let schedule else { return [] }
        if schedule.status == .archived {
            return [PageButton(
                title: "Restore and Activate", image: .icon(.actionUndo), meaning: .main, isEnabled: !isMutating,
                identifier: "schedule.detail.restore"
            ) { [weak self] in self?.mutate(.restore) }]
        }
        return [
            PageButton(
                title: "Run Now", image: UIImage(systemName: "play.fill"), meaning: .main, isEnabled: !isMutating, identifier: "schedule.detail.run"
            ) { [weak self] in self?.runNow() },
            PageButton(
                title: "Edit", image: .icon(.actionEdit), meaning: .normal, isEnabled: !isMutating, identifier: "schedule.detail.nativeEdit"
            ) { [weak self] in self?.showNativeEdit = true },
        ]
    }

    private func updateFoot() {
        let shows = schedule != nil && !isLarge && !stepsBackForTyping
        let key = AnyHashable([
            AnyHashable(shows), AnyHashable(schedule?.status.rawValue), AnyHashable(isMutating),
            AnyHashable(root.themeStore.activeThemeID), AnyHashable(view.bounds.width),
            AnyHashable(traitCollection.preferredContentSizeCategory),
        ])
        guard key != footKey else { return }
        footKey = key
        foot.show(shows ? PageButtonsView(
            pageButtons(), on: .floating, width: collectionView.bounds.width - PageFootView.margin * 2, isLarge: false
        ) : nil)
        view.setNeedsLayout()
    }

    // MARK: - List

    /// What a run's session says of it now, on a server that marks its sessions, by run: made in `sections()` for the rows drawn after it. A run without one (nothing is known
    /// of its session, or it went into an existing session, which does more than this run) says how
    /// its dispatch went.
    private var runStates: [String: ScheduleCalendarAgenda.SessionState] = [:]
    /// What the loaded sessions of the runs that are working or waiting say, by run, made with
    /// `runStates`.
    private var openSessions: [String: ScheduleCalendarOutcome] = [:]
    /// The listed runs that have not ended, by any of what is known of them: made with `runStates`.
    private var unfinishedRuns: Set<String> = []
    /// What the loaded sessions said before the calendar was last asked about their runs.
    private var asRead: [String: ScheduleCalendarAgenda.SessionFacts] = [:]
    /// A mark changed: one more read follows after `settleInterval`, since the change can reach the
    /// app before the run's end is written.
    private var settles = false
    /// The runs whose marks changed since the calendar was last read, or until it has settled.
    private var changedRuns: Set<String> = []
    /// How soon the page loads again for the listed runs that have not ended, by any of what is
    /// known of them; nil when all have. Made with `runStates`.
    private var followWait: Duration?
    /// The wait under way before the page loads again, and how long it is.
    private var followTask: Task<Void, Never>?
    private var followingWait: Duration?
    /// How long that wait is; a test shortens it.
    var followInterval: Duration = .seconds(10)
    /// The wait after a changed mark.
    var settleInterval: Duration = .seconds(5)
    /// The same while every run that has not ended waits for the person.
    var waitingFollowInterval: Duration = .seconds(60)

    private func makeRunStates() {
        let marked = Dictionary(
            connection.sessionStore.listProjectionSessions.filter { $0.standing != nil }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let keepsMarks = connection.hasPlaces
        runStates = [:]
        openSessions = [:]
        // A read that a changed mark asked for and that failed is tried again.
        followWait = changedRuns.isEmpty ? nil : followInterval
        unfinishedRuns = []
        for run in runs {
            if run.skipped {
                runStates[run.id] = .init(outcome: .skipped, message: SchedulePresentation.runErrorSummary(run.error))
                continue
            }
            if run.status == .failed { continue }
            guard run.action.type == .newSession else {
                if run.status != .completed { followWait = followInterval }
                continue
            }
            let listed = calendarRuns[run.id]
            let known = listed?.session.map { ScheduleCalendarAgenda.SessionFacts($0) }
            let loaded = run.sessionId.flatMap { marked[$0] }.map { ScheduleCalendarAgenda.SessionFacts($0) }
            // An ordinary server's completed run says how its dispatch went, error or not.
            var state = ScheduleCalendarAgenda.SessionState(
                loaded: loaded, calendar: known, runError: keepsMarks ? run.error : nil,
                unchangedSinceRead: loaded != nil && run.sessionId.flatMap { asRead[$0] } == loaded
            )
            // As the calendar has a run that opened no session: a quiet one.
            if state == nil, listed != nil, run.status == .completed { state = .init(outcome: .done) }
            runStates[run.id] = state

            let now = ScheduleCalendarAgenda.SessionState(loaded: loaded, calendar: nil, runError: nil)?.outcome
            let then = ScheduleCalendarAgenda.SessionState(loaded: nil, calendar: known, runError: nil)?.outcome
            if let now, now.isOpen { openSessions[run.id] = now }
            // The calendar can still say working after the mark says it ended, and only the
            // calendar's next answer says how.
            guard run.status != .completed || state?.outcome.isOpen == true || then?.isOpen == true else { continue }
            unfinishedRuns.insert(run.id)
            if state?.outcome.isNeedsYou != true {
                followWait = followInterval
            } else if followWait == nil {
                followWait = waitingFollowInterval
            }
        }
    }

    /// While a listed run has not ended, the page loads again: its row gets its session, and how it
    /// ended. A failed one of these is tried again after the next wait. A failed load the person asked
    /// for is left to Retry, and what the person is doing or being told goes first.
    private func followOpenRuns() {
        let next = settles ? min(settleInterval, followWait ?? settleInterval) : followWait
        guard isShowing, let next, !isLoading, !isMutating, loadFailure == nil, error == nil else {
            followTask?.cancel()
            followTask = nil
            return
        }
        guard followTask == nil || followingWait != next else { return }
        followTask?.cancel()
        followingWait = next
        followTask = Task { [weak self] in
            try? await Task.sleep(for: next)
            guard !Task.isCancelled, let self else { return }
            followTask = nil
            settles = false
            setNeedsLoad(.page)
        }
    }

    override func sections() -> [ListSection<Section, Item>] {
        makeRunStates()
        // Without a schedule there are no rows: the page is its state.
        guard let schedule else { return [] }
        // A diffable list traps on a repeated item; a repeated run id shows once.
        var seenRuns = Set<String>()
        let runItems = runs.filter { seenRuns.insert($0.id).inserted }.map { Item.run($0.id) }
        return [
            ListSection(.summary, items: [.summary]),
            ListSection(.status, items: []),
            ListSection(.facts, footer: factsCaption(schedule.action), items: [.when] + runWithItems(schedule.action) + (schedule.status == .archived ? [] : [.enabled])),
            ListSection(.instructions, header: "What each run is told", items: [.prompt]),
            ListSection(.history, header: "Runs", items: runs.isEmpty ? [.noRuns] : runItems),
        ]
    }

    /// A load settles the page in place; its rows should not slide.
    override var animatesUpdates: Bool { false }

    override var loadPolicy: LoadPolicy { .eachAppearance }

    /// The active server's connection: the base reloads the page by itself when it
    /// installs an API client again after a rebuild.
    override func loadConnection() -> ServerConnection? { connection }

    /// The last run and the facts carry no heading.
    override func showsHeader(for section: Section) -> Bool {
        section == .instructions || section == .history
    }

    /// The runs' heading carries how many runs it lists.
    override func decorate(header content: inout UIListContentConfiguration, section: Section) {
        guard section == .history, !runs.isEmpty else { return }
        content.secondaryText = "\(runs.count) recent"
        content.secondaryTextProperties.color = palette.ui.comment
        content.prefersSideBySideTextAndSecondaryText = true
    }

    /// A failed load keeps the rows it already had and says so under them, with
    /// Retry; with no schedule there is nothing to list, so the page is its whole
    /// screen's state.
    override func stateSection() -> Section? { .status }

    override func loadingCaption() -> String? { String(localized: "Loading schedule…") }

    override func failureTitle() -> String? { String(localized: "Couldn't Load Schedule") }

    override func inputs(of item: Item) -> AnyHashable {
        switch item {
        case .summary:
            guard let schedule else { return AnyHashable(0) }
            let last = lastRun
            return AnyHashable([
                AnyHashable(schedule.name), AnyHashable(schedule.status.rawValue), AnyHashable(last?.id),
                AnyHashable(last.map(standing(of:))), AnyHashable(last.map { ago($0.createdAt) }),
                AnyHashable(isMutating), AnyHashable(collectionView.bounds.width), AnyHashable(isLarge),
            ])
        case .when:
            return AnyHashable(schedule?.trigger.detailTimingSummary())
        case .enabled:
            return AnyHashable([AnyHashable(schedule?.status.rawValue), AnyHashable(isMutating)])
        case .run(let id):
            guard let run = runs.first(where: { $0.id == id }) else { return AnyHashable(0) }
            return AnyHashable([
                AnyHashable(run.status.rawValue), AnyHashable(run.createdAt), AnyHashable(run.kind),
                AnyHashable(run.sessionId), AnyHashable(SchedulePresentation.runErrorSummary(run.error)),
                AnyHashable(runStates[id]), AnyHashable(run.archivedSessionId), AnyHashable(openingRun == id),
                AnyHashable(cost(of: run)),
            ])
        case .prompt:
            // The row draws the schedule's prompt: a native edit or a guided
            // change replaces it, and only a changed input redraws the row.
            guard let schedule else { return AnyHashable(0) }
            return AnyHashable(SchedulePresentation.prompt(in: schedule.action))
        case .detail(let title, let value):
            // The value is selectable text: a pass that redrew the row would drop
            // a selection or the copy menu, so the row is keyed by it.
            return AnyHashable([AnyHashable(title), AnyHashable(value)])
        // A caption or the no-runs state row holds nothing a reconfigure would
        // disturb, so the kit's default draws it again.
        default:
            return super.inputs(of: item)
        }
    }

    // MARK: - Rows

    /// The page's rows are the kit's theme cards, filled by
    /// `configureCard(_:item:)`.
    override var rowStyle: ListRowStyle { .card }

    private func runWithItems(_ action: AgentScheduleAction) -> [Item] {
        switch action {
        case .newSession(let workspaceId, _, let agentId, let model, let thinkingLevel, _, let name):
            var items: [Item] = [.detail(title: workspaceWord, value: humanWorkspaceName(workspaceId))]
            if let agent = humanAgentName(agentId) {
                items.append(.detail(title: "Agent", value: agent))
            }
            if let model, !model.isEmpty {
                items.append(.detail(title: "Model", value: SessionFormatting.shortModelName(model) ?? model))
            } else if connection.hasPlaces, agentId == nil {
                items.append(.detail(title: "Model", value: String(localized: "The project\u{2019}s own")))
            }
            if let thinkingLevel {
                items.append(.detail(title: "Thinking", value: thinkingLevel.displayTitle))
            }
            if let name, !name.isEmpty {
                items.append(.detail(title: "Session title", value: name))
            }
            return items
        case .existingSession(let workspaceId, let sessionId, _, let streamingBehavior):
            return [
                .detail(title: workspaceWord, value: humanWorkspaceName(workspaceId)),
                .detail(title: "Session", value: humanSessionTitle(sessionId)),
                .detail(
                    title: "Delivery",
                    value: streamingBehavior.map { $0 == .steer ? "Steers a busy session" : "Follow-up if busy" } ?? "Automatic: follow-up if busy"
                ),
            ]
        }
    }

    private func factsCaption(_ action: AgentScheduleAction) -> String {
        switch action {
        case .newSession: "Starts a new session each run"
        case .existingSession: "Sends into an existing session"
        }
    }

    // MARK: - Last run

    /// How a run stands, in the calendar's words where they are known: else how its dispatch went.
    private struct Standing: Hashable {
        var outcome: ScheduleCalendarOutcome?
        var word: String
        var spoken: String
        var reason: String?
        var status: AgentScheduleRunStatus
    }

    private func standing(of run: AgentScheduleRunSummary) -> Standing {
        let state = runStates[run.id]
        let word = state?.outcome.label ?? SchedulePresentation.runStatusLabel(run.status)
        return Standing(
            outcome: state?.outcome, word: word, spoken: state?.outcome.spokenLabel ?? word,
            reason: state?.message ?? SchedulePresentation.runErrorSummary(run.error), status: run.status
        )
    }

    /// The run the page leads with, by the list's own rule (`ScheduleListOverview`): the latest, but one that
    /// has not ended stands over those skipped after it, often because of it.
    private var lastRun: AgentScheduleRunSummary? {
        func isOpen(_ run: AgentScheduleRunSummary) -> Bool {
            runStates[run.id]?.outcome.isOpen ?? (run.status != .completed && run.status != .failed)
        }
        return runs.sorted { $0.createdAt < $1.createdAt }.reduce(nil) { last, run in
            run.skipped && last.map(isOpen) == true ? last : run
        }
    }

    private func headline(_ standing: Standing) -> String {
        switch standing.outcome {
        case .failed: String(localized: "Last run failed")
        case .didNotStart: String(localized: "Last run didn\u{2019}t start")
        case .skipped: String(localized: "Last run was skipped")
        case .done: String(localized: "Last run is done")
        case .sent: String(localized: "Last run was sent")
        case .starting, .running, .needsYou: standing.word
        case .upcoming, .other, nil:
            standing.status == .failed ? String(localized: "Last run didn\u{2019}t start")
                : standing.status == .completed ? String(localized: "Last run completed") : standing.word
        }
    }

    private func ago(_ date: Date) -> String { ScheduleCalendarText.past(date, now: Date(), calendar: .current) }

    /// What a run cost, once the server says.
    private func cost(of run: AgentScheduleRunSummary) -> String? {
        calendarRuns[run.id]?.session?.cost.map(SessionFormatting.costString)
    }

    override func configureCard(_ cell: SidebarListCell, item: Item) {
        let palette = palette
        switch item {
        case .summary:
            ListScreen.staticRow(cell)
            guard let schedule else { return }
            let last = lastRun
            let standing = last.map(standing(of:))
            let buttons = isLarge ? PageButtonsView(
                pageButtons(), on: .content, width: collectionView.bounds.width - 64, isLarge: true
            ) : nil
            cell.contentConfiguration = ControlViewContent(insets: PageCardView.insets) { [self, palette] in
                summaryView(schedule, last: last, standing: standing, buttons: buttons, palette: palette)
            }
        case .when:
            guard let schedule else { return }
            ListScreen.staticRow(cell)
            let timing = schedule.trigger.detailTimingSummary()
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 11, leading: 0, bottom: 11, trailing: 0)) { [palette] in
                let row = ControlRowViews.valueRow("When", timing, palette: palette)
                row.accessibilityLabel = timing
                row.accessibilityValue = nil
                row.accessibilityTraits = .staticText
                row.accessibilityIdentifier = "schedule.detail.when"
                return row
            }
        case .prompt:
            guard let schedule else { return }
            let prompt = SchedulePresentation.prompt(in: schedule.action)
            ListScreen.buttonRow(
                cell,
                identifier: "schedule.detail.prompt",
                label: "What each run is told. \(prompt). Show full schedule instructions",
                hint: "Opens the prompt as full-screen Markdown"
            ) { [weak self] in
                self?.showPromptReader = true
            }
            cell.contentConfiguration = ControlViewContent { [palette] in
                ControlRowViews.stack([
                    ControlRowViews.label(prompt, style: .body, color: palette.ui.fg, lines: 5),
                    ControlRowViews.label("Show instructions", style: .footnote, weight: .medium, color: palette.ui.blue, lines: 1),
                ], spacing: 6)
            }
        case .detail(let title, let value):
            ListScreen.staticRow(cell)
            cell.contentConfiguration = ControlViewContent(insets: .init(top: 11, leading: 0, bottom: 11, trailing: 0)) { [palette] in
                ControlRowViews.valueRow(title, value, palette: palette)
            }
        case .enabled:
            ListScreen.staticRow(cell)
            var content = UIListContentConfiguration.cell()
            content.text = "Enabled"
            content.textProperties.color = palette.ui.fg
            cell.contentConfiguration = content
            let toggle = UISwitch()
            toggle.isOn = schedule?.status == .active
            toggle.isEnabled = !isMutating
            toggle.accessibilityIdentifier = "schedule.detail.enabled"
            toggle.accessibilityLabel = "Enabled"
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                self?.setEnabled(toggle?.isOn ?? false)
            }, for: .valueChanged)
            cell.accessories = [.customView(configuration: .init(customView: toggle, placement: .trailing()))]
        case .noRuns:
            // The list's own state, inside the card this page's rows are.
            ListScreen.stateRow(
                cell,
                .empty(
                    title: String(localized: "No Runs Yet"),
                    systemImage: "clock.arrow.circlepath",
                    message: String(localized: "Scheduled and manual runs will appear here.")
                ),
                palette: palette,
                keepsCard: true
            )
        case .run(let id):
            guard let run = runs.first(where: { $0.id == id }) else { return }
            configureRun(cell, run: run, palette: palette)
        }
    }

    private func configureRun(_ cell: SidebarListCell, run: AgentScheduleRunSummary, palette: ThemePalette) {
        let standing = self.standing(of: run)
        let detail = [
            run.createdAt.formatted(date: .abbreviated, time: .shortened), SchedulePresentation.runSourceLabel(run.kind), cost(of: run),
        ].compactMap(\.self).joined(separator: " · ")
        let errorSummary = standing.reason
        let label = [standing.spoken, detail, errorSummary].compactMap { $0 }.joined(separator: ", ")
        let opensSession = run.opensSession
        let isOpening = openingRun == run.id
        if opensSession {
            ListScreen.buttonRow(
                cell,
                identifier: "schedule.run.\(run.id)",
                label: label,
                value: isOpening ? String(localized: "Opening") : nil,
                hint: "Opens the run session"
            ) { [weak self] in
                self?.openRunSession(run)
            }
        } else {
            ListScreen.staticRow(cell, identifier: "schedule.run.\(run.id)")
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = label
        }
        let reasonColor = standing.outcome == .skipped ? palette.ui.comment : palette.ui.red
        cell.contentConfiguration = ControlViewContent { [palette] in
            let icon = Self.glyph(standing, palette: palette)
            icon.widthAnchor.constraint(equalToConstant: 24).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 28).isActive = true
            var lines: [UIView] = [
                ControlRowViews.label(standing.word, style: .body, color: palette.ui.fg),
                ControlRowViews.label(detail, style: .footnote, color: palette.ui.comment),
            ]
            if let errorSummary {
                lines.append(ControlRowViews.label(errorSummary, style: .footnote, color: reasonColor))
            }
            var row: [UIView] = [icon, ControlRowViews.stack(lines, spacing: 4)]
            if isOpening {
                row.append(ScheduleCalendarRowViews.openingSpinner(palette))
            } else if opensSession {
                let chevron = UIImageView(image: UIImage(
                    systemName: "chevron.forward",
                    withConfiguration: UIImage.SymbolConfiguration(font: UIFont.scaled(.footnote, .semibold))
                ))
                chevron.tintColor = palette.ui.comment
                chevron.setContentHuggingPriority(.required, for: .horizontal)
                row.append(chevron)
            }
            return ControlRowViews.stack(row, axis: .horizontal, spacing: 12, alignment: .top)
        }
    }

    /// The schedule's name whole, for the bar cuts a long one, with Paused or Archived beside it; then how its
    /// last run went, when, and why.
    private func summaryView(
        _ schedule: AgentSchedule, last: AgentScheduleRunSummary?, standing: Standing?, buttons: UIView?, palette: ThemePalette
    ) -> UIView {
        let name = ControlRowViews.selectableText(schedule.name, style: .footnote, color: palette.ui.comment)
        var top: [UIView] = [name]
        if schedule.status != .active {
            let pill = ControlStatusPill()
            pill.apply(
                text: schedule.status.rawValue.capitalized,
                tone: schedule.status == .paused ? palette.orange : palette.comment,
                emphasis: .tinted,
                palette: palette
            )
            top += [ControlRowViews.spacer(), pill]
        }
        let time = last.map { ControlRowViews.label(ago($0.createdAt), style: .footnote, color: palette.ui.comment, lines: 1) }
        let words = PageCardView.words(
            sign: standing.map { Self.glyph($0, palette: palette) }, time: time,
            headline: standing.map(headline) ?? String(localized: "No runs yet"),
            reason: standing.map { $0.reason ?? "" } ?? String(localized: "Scheduled and manual runs will appear here."),
            isLarge: isLarge, style: .current
        )
        let stack = ControlRowViews.stack(
            [ControlRowViews.stack(top, axis: .horizontal, spacing: 8, alignment: .center), words] + [buttons].compactMap(\.self), spacing: 6
        )
        if buttons != nil { stack.setCustomSpacing(PageCardView.buttonGap, after: words) }
        return stack
    }

    private static func glyph(_ standing: Standing, palette: ThemePalette) -> UIView {
        let icon: UIView
        if let outcome = standing.outcome {
            icon = ScheduleCalendarRowViews.glyph(
                ScheduleCalendarOutcomeStyle(outcome, palette: palette), palette: palette, textStyle: .title3
            )
        } else {
            icon = UIImageView(image: .icon(runIcon(standing.status), UIImage.SymbolConfiguration(textStyle: .title3)))
            icon.tintColor = runTone(standing.status, palette: palette)
        }
        icon.contentMode = .center
        return icon
    }

    private static func runTone(_ status: AgentScheduleRunStatus, palette: ThemePalette) -> UIColor {
        switch status {
        case .completed: palette.ui.green
        case .running, .claimed, .pending: palette.ui.blue
        case .failed: palette.ui.red
        }
    }

    private static func runIcon(_ status: AgentScheduleRunStatus) -> IconRole {
        switch status {
        case .completed: .statusDone
        case .running: .statusRunning
        case .claimed, .pending: .statusQueued
        case .failed: .statusError
        }
    }

    // MARK: - Modals

    private func updateModals() {
        let schedule = schedule
        let connection = connection
        let root = root
        nativeEditor.update(
            id: showNativeEdit && schedule != nil ? "native-edit" : nil,
            presentation: .fullScreen.inNavigation(),
            root: root,
            clear: { [weak self] in self?.showNativeEdit = false },
            screen: {
                .controller { [weak self] in
                    // Opened only from the loaded schedule's Edit.
                    guard let schedule else { preconditionFailure("The editor presents only with its schedule") }
                    return ScheduleNativeEditViewController(
                        schedule: schedule,
                        apiClient: connection.apiClient,
                        connection: connection,
                        serverName: root.windowServerName
                    ) { [weak self] updated, summary in
                        self?.schedule = updated
                        self?.onChanged(summary)
                    }
                }
            }
        )
        promptReader.update(
            id: showPromptReader && schedule != nil ? "prompt" : nil,
            presentation: .sheet,
            root: root,
            clear: { [weak self] in
                self?.showPromptReader = false
                // The prompt may have been edited in place: the row and the version
                // this page holds follow the server.
                self?.setNeedsLoad()
            },
            screen: {
                .controller {
                    // Opened only from the loaded schedule's prompt row.
                    guard let schedule else { preconditionFailure("The prompt review opens only for a loaded schedule") }
                    return ReviewableControlMarkdownViewController(
                        content: SchedulePresentation.prompt(in: schedule.action),
                        domain: .schedules,
                        targetId: schedule.id,
                        targetName: schedule.name,
                        targetWorkspaceId: schedule.action.workspaceId,
                        sourceLabel: "\(schedule.name) prompt",
                        sourcePath: "Schedules/\(schedule.id)/Prompt.md",
                        // The pencil edits the schedule's own prompt, saved against
                        // the version this screen read.
                        subject: .schedulePrompt(scheduleId: schedule.id),
                        connection: connection,
                        // After an edit the reader shows the schedule's prompt as the
                        // server now holds it.
                        refreshDocument: {
                            guard let fresh = try? await connection.apiClient?.getAgentSchedule(schedule.id)
                            else { return nil }
                            return SchedulePresentation.prompt(in: fresh.action)
                        }
                    )
                }
            }
        )
    }

    private func confirmArchive() {
        Confirmation(
            title: "Archive this schedule?",
            message: "It stops running and moves to Archived. You can restore it later.",
            actionTitle: "Archive",
            style: .alert
        ).present(from: self, anchor: nil) { [weak self] in self?.mutate(.archive) }
    }

    // MARK: - Data

    private enum Mutation {
        case pause, resume, archive, restore
    }

    /// The schedule, its runs with their sessions, and the Agent names: the base runs it
    /// on every appearance, on pull to refresh, and after a Retry. A load the page starts by itself
    /// to follow its runs leaves the Agents out, and reads the calendar only for the runs that can
    /// have changed. None clears `error`: only the person's OK, or a
    /// change that worked, does.
    override func load() async throws {
        let readsAgents = loadTrigger != .page
        let apiClient = try requireAPIClient()
        let before = ScheduleCalendarAgenda.facts(of: connection.sessionStore.listProjectionSessions)
        async let fetchedSchedule = apiClient.getAgentSchedule(scheduleId)
        async let fetchedRuns = apiClient.listAgentScheduleRuns(scheduleId: scheduleId, limit: 20)
        async let fetchedAgents = readsAgents ? apiClient.listAgents(includeArchived: true) : nil
        let loadedSchedule = try await fetchedSchedule
        let loadedRuns = try await fetchedRuns
        var asked = loadedRuns
        if !readsAgents {
            let before = Dictionary(runs.map { ($0.id, $0.status) }, uniquingKeysWith: { first, _ in first })
            asked = loadedRuns.filter { run in
                let isUnderWay = run.status != .completed && run.status != .failed
                return isUnderWay || before[run.id] != run.status
                    || unfinishedRuns.contains(run.id) || changedRuns.contains(run.id)
            }
        }
        let readsCalendar = connection.hasPlaces && !asked.isEmpty
        let listed = readsCalendar ? await Self.calendarRuns(of: asked, apiClient) : nil
        let agents = try? await fetchedAgents
        guard !Task.isCancelled else { return }
        schedule = loadedSchedule
        runs = loadedRuns
        if let listed {
            let askedIds = Set(asked.map(\.id))
            for sessionId in asked.compactMap(\.sessionId) { asRead[sessionId] = before[sessionId] }
            calendarRuns = calendarRuns.filter { !askedIds.contains($0.key) }.merging(listed) { $1 }
        }
        if !settles, listed != nil || !readsCalendar { changedRuns = [] }
        if let agents {
            agentNamesById = Dictionary(agents.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// The calendar's `runs`, by id; nil when it can't be read. Of runs further apart than one
    /// request may span, the newest.
    private static func calendarRuns(
        of runs: [AgentScheduleRunSummary],
        _ apiClient: APIClient
    ) async -> [String: ScheduleCalendarRun]? {
        let times = runs.map(\.createdAt)
        guard let oldest = times.min(), let newest = times.max() else { return nil }
        // The range leaves its end out. A second inside the server's 62 days, as the request
        // rounds both ends to milliseconds.
        let end = newest.addingTimeInterval(1)
        let start = max(oldest, end.addingTimeInterval(1 - 62 * 86_400))
        guard let answer = try? await apiClient.scheduleCalendar(from: start, to: end) else { return nil }
        let ids = Set(runs.map(\.id))
        return Dictionary(
            answer.entries.compactMap(\.run).filter { ids.contains($0.id) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private func setEnabled(_ isEnabled: Bool) {
        guard !isMutating, let schedule else { return }
        if isEnabled, schedule.status == .paused {
            mutate(.resume)
        } else if !isEnabled, schedule.status == .active {
            mutate(.pause)
        }
    }

    /// A run sends the schedule's prompt to its model provider, so it waits for AI sharing
    /// consent; Not Now runs nothing.
    private func runNow() {
        guard let apiClient = connection.apiClient, let action = schedule?.action else { return }
        isMutating = true
        let scheduleId = scheduleId
        let connection = connection
        Task { [weak self] in
            defer { self?.isMutating = false }
            do {
                let modelId = try await Self.runModelId(of: action, apiClient: apiClient, sessionStore: connection.sessionStore)
                guard let run = try await ScheduleRunNow.run(
                    scheduleId,
                    modelId: modelId,
                    apiClient: apiClient,
                    connection: connection,
                    from: self
                ), let self else { return }
                runs = scheduleRunsByInsertingNewest(run, into: runs, limit: 20)
                // The calendar's facts of it, and a load sent before it would drop its row.
                loadRunsAgain()
                if run.sessionId != nil {
                    openRunSession(run)
                }
                error = nil
            } catch {
                self?.error = error.localizedDescription
            }
        }
    }

    /// The model a run asks for, as the server picks it: a new session's own model, else its
    /// Agent's; an existing session's model. Nil leaves the server's default.
    private static func runModelId(
        of action: AgentScheduleAction,
        apiClient: APIClient,
        sessionStore: SessionStore
    ) async throws -> String? {
        switch action {
        case .newSession(_, _, let agentId, let model, _, _, _):
            if let model { return model }
            guard let agentId else { return nil }
            return try await apiClient.getAgent(agentId).definition.sessionDefaults?.model
        case .existingSession(_, let sessionId, _, _):
            if let session = sessionStore.session(id: sessionId) { return session.model }
            return try await apiClient.getSessionRecord(sessionId: sessionId).model
        }
    }

    private func mutate(_ mutation: Mutation) {
        guard let apiClient = connection.apiClient else { return }
        isMutating = true
        let scheduleId = scheduleId
        Task { [weak self] in
            defer { self?.isMutating = false }
            do {
                let updated: AgentScheduleSummary = switch mutation {
                case .pause: try await apiClient.pauseAgentSchedule(scheduleId)
                case .resume: try await apiClient.resumeAgentSchedule(scheduleId)
                case .archive: try await apiClient.archiveAgentSchedule(scheduleId)
                case .restore: try await apiClient.restoreAgentSchedule(scheduleId)
                }
                guard let self else { return }
                if var current = schedule {
                    current.status = updated.status
                    current.updatedAt = updated.updatedAt
                    current.archivedAt = updated.archivedAt
                    // A pause leaves the definition's version alone, but keep it in
                    // step if the server's answer carries a different one.
                    if let version = updated.version { current.version = version }
                    schedule = current
                }
                // A load sent before the change would put the old state back.
                if isLoading { loadRunsAgain() }
                onChanged(updated)
                error = nil
            } catch {
                self?.error = error.localizedDescription
            }
        }
    }

    /// Reads the page again by itself. A load it replaces may be the person's, which reads the
    /// Agents too.
    private func loadRunsAgain() {
        setNeedsLoad(isLoading ? loadTrigger : .page)
    }

    /// The server brings the run's put-away session back, then it opens, unless the person left
    /// the page or tapped another run meanwhile.
    private func bringBackSession(of run: AgentScheduleRunSummary) {
        guard openingRun != run.id else { return }
        let connection = connection
        guard let apiClient = connection.apiClient else {
            error = connection.noClientTitle
            return
        }
        openingRun = run.id
        let scheduleId = scheduleId
        Task { [weak self] in
            let answer: Result<AgentScheduleRunSummary, any Error>
            do {
                answer = .success(try await apiClient.openAgentScheduleRun(scheduleId: scheduleId, runId: run.id))
            } catch {
                answer = .failure(error)
            }
            guard let self else { return }
            // The window may show another server by now, which has no such session.
            let isWanted = openingRun == run.id && presentedViewController == nil && self.connection === connection
            if openingRun == run.id { openingRun = nil }
            switch answer {
            case .success(let opened):
                runs = runs.map { $0.id == opened.id ? opened : $0 }
                // A load sent before would put the old row back.
                if isLoading { loadRunsAgain() }
                if isWanted, let sessionId = opened.sessionId { openChat(sessionId, of: opened) }
            case .failure(let failure):
                if isWanted { error = failure.localizedDescription }
                // A run whose session is gone loses its chevron.
                if isShowing { loadRunsAgain() }
            }
        }
    }

    private func openRunSession(_ run: AgentScheduleRunSummary) {
        if let sessionId = run.sessionId {
            openingRun = nil
            openChat(sessionId, of: run)
        } else if let sessionId = run.archivedSessionId, let serverId = connection.workspaceStore.activeServerId {
            // A locked one asks before anything is sent, as the session lists' actions do.
            let locks = connection.scopedLocks
            let target = locks.sessionTarget(serverId: serverId, sessionId: sessionId, workspaceId: run.action.workspaceId)
            if locks.gate(target, onUnlock: { [weak self] in self?.bringBackSession(of: run) }) { bringBackSession(of: run) }
        }
    }

    private func openChat(_ sessionId: String, of run: AgentScheduleRunSummary) {
        guard let serverId = connection.workspaceStore.activeServerId else { return }
        root.navigation.open(.chat(WorkspaceSessionNavTarget(serverId: serverId, sessionId: sessionId, workspaceId: run.action.workspaceId)))
    }

    private func humanWorkspaceName(_ workspaceId: String) -> String {
        connection.workspaceStore.workspaces.first(where: { $0.id == workspaceId })?.name ?? (connection.hasPlaces ? String(localized: "Unknown project") : "Unknown workspace")
    }

    private var workspaceWord: String { connection.hasPlaces ? String(localized: "Project") : "Workspace" }

    private func humanSessionTitle(_ sessionId: String) -> String {
        connection.sessionStore.session(id: sessionId)?.displayTitle ?? "Existing session"
    }

    /// Prefer a resolved agent name. Never surface opaque agent IDs in primary UI.
    private func humanAgentName(_ agentId: String?) -> String? {
        guard let agentId, !agentId.isEmpty else { return nil }
        if let name = agentNamesById[agentId], !name.isEmpty {
            return name
        }
        return "Saved agent"
    }
}
