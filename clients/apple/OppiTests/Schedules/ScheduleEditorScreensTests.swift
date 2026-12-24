import Testing
import UIKit
@testable import Oppi

@MainActor
@Suite("Edit Schedule screens")
struct ScheduleEditorScreensTests {
    private func makeSchedule(
        trigger: AgentScheduleTrigger = .every(intervalMs: 3_600_000, timeZone: "America/Los_Angeles")
    ) -> AgentSchedule {
        AgentSchedule(
            id: "schedule-editor-tests",
            name: "Nightly digest",
            status: .active,
            trigger: trigger,
            action: .newSession(
                workspaceId: "ws-1", prompt: "Summarize the day.", agentId: nil, model: nil,
                thinkingLevel: nil, worktreeId: nil, name: nil
            ),
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 1),
            archivedAt: nil
        )
    }

    private func makeEditor(
        schedule: AgentSchedule? = nil, connection: ServerConnection = ServerConnection()
    ) -> ScheduleNativeEditViewController {
        ScheduleNativeEditViewController(
            schedule: schedule ?? makeSchedule(),
            apiClient: nil,
            connection: connection,
            serverName: "mac-studio"
        ) { _, _ in }
    }

    @Test("the cadence decides which trigger rows show, and a cron expression the server would refuse blocks Save")
    func cadenceRowsAndCronValidation() async throws {
        let screen = try ScheduleScreen(makeEditor())
        defer { screen.hide() }
        #expect(await screen.waitFor { screen.root.navigationItem.rightBarButtonItem != nil })
        let save = try #require(screen.root.navigationItem.rightBarButtonItem)
        #expect(await screen.waitFor { save.isEnabled })

        // Every hour: a Repeat menu, no time.
        #expect(await screen.waitForButton("schedule.nativeEdit.interval") != nil)
        #expect(screen.datePicker("schedule.nativeEdit.time") == nil)

        let cadence = try #require(await screen.waitForButton("schedule.nativeEdit.cadence"))
        #expect(cadence.accessibilityValue == "Interval")
        try ScheduleScreen.choose("Weekly", in: cadence)
        #expect(await screen.waitFor {
            screen.button("schedule.nativeEdit.weekday") != nil && screen.datePicker("schedule.nativeEdit.time") != nil
        })
        #expect(screen.button("schedule.nativeEdit.interval") == nil)

        try ScheduleScreen.choose("Custom", in: cadence)
        let field = try #require(await screen.waitForField("schedule.nativeEdit.cronExpression"))
        // A seeded hourly interval has no expression yet, so the field starts empty and invalid.
        #expect(await screen.waitFor { !save.isEnabled })
        #expect(screen.cronError() == "Enter 5 fields, or 6 with seconds first.")
        field.text = "61 * * * *"
        field.sendActions(for: .editingChanged)
        #expect(await screen.waitFor { screen.cronError() == "Use valid numbers, *, lists, ranges, or / steps for each field." })
        #expect(!save.isEnabled)
        field.text = "0 9 * * 1-5"
        field.sendActions(for: .editingChanged)
        #expect(await screen.waitFor { save.isEnabled && screen.cronError() == nil })
    }

    @Test("a time chosen on the date row reaches the draft in the trigger's own time zone")
    func timeRowFollowsTheTimeZone() async throws {
        let editor = makeEditor(schedule: makeSchedule(trigger: .cron(expression: "30 9 * * *", timeZone: "Asia/Tokyo")))
        let screen = try ScheduleScreen(editor)
        defer { screen.hide() }
        let picker = try #require(await screen.waitForDatePicker("schedule.nativeEdit.time"))
        #expect(picker.timeZone == TimeZone(identifier: "Asia/Tokyo"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo") ?? .current
        let parts = calendar.dateComponents([.hour, .minute], from: picker.date)
        #expect(parts.hour == 9 && parts.minute == 30, "a daily 09:30 schedule shows 09:30 in its own zone")
    }

    @Test("the form says project on a server with places, workspace on any other", arguments: [true, false])
    func theWordForAWorkspace(hasPlaces: Bool) async throws {
        let connection = ServerConnection()
        connection.setSplitStreamCapabilitiesForTesting()
        connection.serverCapabilities?.places = hasPlaces ? .init(version: 2) : nil
        let screen = try ScheduleScreen(makeEditor(connection: connection))
        defer { screen.hide() }
        let row = try #require(await screen.waitForButton("schedule.nativeEdit.workspace"))
        #expect(row.accessibilityLabel == (hasPlaces ? "Project" : "Workspace"))
        #expect(row.accessibilityValue == (hasPlaces ? "Current project" : "Current workspace"))
    }

    @Test("a refused save brings its reason into view")
    func aRefusedSaveShowsItsReason() async throws {
        let host = "schedule-refused.test"
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            if request.httpMethod == "PATCH" {
                return try mockJSONResponse(status: 400, json: #"{"error":"That day never comes."}"#, for: request)
            }
            return try mockJSONResponse(json: #"{"agents":[]}"#, for: request)
        })
        defer { routes.end() }
        let editor = ScheduleNativeEditViewController(
            schedule: makeSchedule(), apiClient: makeTestURLProtocolClient(host: host),
            connection: ServerConnection(), serverName: "mac-studio"
        ) { _, _ in }
        let screen = try ScheduleScreen(editor, height: 560)
        defer { screen.hide() }
        #expect(await screen.waitFor { editor.navigationItem.rightBarButtonItem?.isEnabled == true })
        let list = editor.collectionView
        #expect(list.contentSize.height > list.bounds.height, "The form is longer than its screen")

        editor.navigationItem.rightBarButtonItem?.primaryAction?.performWithSender(nil, target: nil)
        #expect(await screen.waitFor {
            guard let row = editor.indexPath(for: .error), let cell = list.cellForItem(at: row) else { return false }
            let visible = list.bounds.inset(by: list.adjustedContentInset)
            return cell.frame.minY >= visible.minY - 1 && cell.frame.maxY <= visible.maxY + 1
        })
    }

    @Test("the time zone list filters by the search text and reports the choice")
    func timeZoneListFiltersAndChooses() async throws {
        let chosen = Chosen()
        let picker = ScheduleTimeZonePickerViewController(selection: "America/Los_Angeles", serverName: "mac-studio") {
            chosen.zone = $0
        }
        let screen = try ScheduleScreen(picker, modal: true)
        defer { screen.hide() }

        let search = try #require(picker.navigationItem.searchController)
        search.searchBar.text = "los angeles"
        search.searchResultsUpdater?.updateSearchResults(for: search)
        let current = try #require(await screen.waitForButton("schedule.timeZone.America/Los_Angeles"))
        #expect(current.accessibilityTraits.contains(.selected), "the saved zone is marked")

        search.searchBar.text = "new york"
        search.searchResultsUpdater?.updateSearchResults(for: search)
        #expect(await screen.waitFor {
            screen.button("schedule.timeZone.America/New_York") != nil
                && screen.button("schedule.timeZone.Asia/Tokyo") == nil
        })
        let newYork = try #require(screen.button("schedule.timeZone.America/New_York"))
        #expect(newYork.accessibilityLabel == "America/New York")
        #expect(newYork.accessibilityTraits.contains(.selected) == false)

        newYork.sendActions(for: .touchUpInside)
        #expect(chosen.zone == "America/New_York", "choosing a zone reports its identifier, not its label")
    }
}

@MainActor
@Suite("A schedule's page")
struct ScheduleDetailPageTests {
    @Test("a schedule the server changed redraws its What it does row")
    func aChangedScheduleRedrawsItsPrompt() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.")
        let (screen, routes) = try makeScreen(answers: answers)
        defer {
            screen.hide()
            routes.end()
        }

        let first = try #require(await screen.waitForButton("schedule.detail.prompt"))
        #expect(first.accessibilityLabel?.contains("Summarize the day.") == true)

        // Edit Schedule saved another prompt; the pull to refresh finds it.
        answers.prompt = "Summarize the week."
        screen.root.collectionView.refreshControl?.sendActions(for: .valueChanged)
        #expect(await screen.waitFor {
            screen.button("schedule.detail.prompt")?.accessibilityLabel?.contains("Summarize the week.") == true
        }, "the row draws the schedule's prompt, so a changed one redraws it")
    }

    @Test("a change described on the page, or with Edit with Session on its prompt, belongs to the schedule's own project")
    func revisionsKnowTheSchedulesProject() async throws {
        let (screen, routes) = try makeScreen(answers: ScheduleDetailAnswers(prompt: "Summarize the day."), keepsMarks: true)
        defer {
            screen.root.presentedViewController?.dismiss(animated: false)
            screen.hide()
            routes.end()
        }
        let prompt = try #require(await screen.waitForButton("schedule.detail.prompt"))
        let bar = try #require(screen.root.children.compactMap { $0 as? GuidedControlComposerController }.first)
        #expect(await screen.waitFor { bar.model.configuration.targetWorkspaceId == "ws-1" })

        prompt.sendActions(for: .touchUpInside)
        func reader() -> ReviewableControlMarkdownViewController? {
            var screens = [screen.window.rootViewController?.presentedViewController].compactMap(\.self)
            while let next = screens.popLast() {
                if let reader = next as? ReviewableControlMarkdownViewController { return reader }
                screens += next.children
            }
            return nil
        }
        #expect(await screen.waitFor { reader() != nil })
        #expect(reader()?.revision.targetWorkspaceId == "ws-1")
    }

    @Test("a tap on a run whose session was put away brings it back once and opens it; one that is there opens with no call")
    func aPutAwayRunOpens() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [
            .init(id: "there", createdAt: 4), .init(id: "s:cron:3", createdAt: 3, isAway: true),
        ])
        let (screen, root, routes) = try await makeReadyScreen(answers: answers)
        defer {
            screen.hide()
            routes.end()
        }
        func opened() -> [String] { root.navigation.workspaceStackRouteElements.compactMap { element -> String? in
                guard case .session(let target) = element else { return nil }
                return target.sessionId
            } }
        func row(_ id: String) -> UIButton? { screen.button("schedule.run.\(id)") }

        let away = try #require(await screen.waitForButton("schedule.run.s:cron:3"))
        #expect(away.accessibilityHint == "Opens the run session")
        answers.openGate.close()
        away.sendActions(for: .touchUpInside)
        #expect(await screen.waitFor { row("s:cron:3")?.accessibilityValue == "Opening" })
        row("s:cron:3")?.sendActions(for: .touchUpInside)
        #expect(await screen.waitFor { answers.openGate.arrivals >= 1 })
        #expect(await screen.staysTrue(for: .milliseconds(300)) { answers.openGate.arrivals == 1 && opened().isEmpty })
        answers.openGate.open()
        #expect(await screen.waitFor { opened() == ["sess-s:cron:3"] })
        #expect(answers.opens == ["s:cron:3"])
        #expect(await screen.waitFor { row("s:cron:3") != nil && row("s:cron:3")?.accessibilityValue == nil })

        try #require(await screen.waitForButton("schedule.run.there")).sendActions(for: .touchUpInside)
        #expect(await screen.waitFor { opened().contains("sess-there") })
        #expect(answers.opens.count == 1)
    }

    @Test("a locked put-away run asks before anything is sent: a cancel sends nothing, an unlock opens it")
    func aLockedPutAwayRun() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [.init(id: "private", createdAt: 3, isAway: true)])
        let (screen, root, routes) = try await makeReadyScreen(answers: answers)
        defer {
            screen.hide()
            routes.end()
        }
        let locks = try makeTestLocks([.cancelled, .success])
        screen.connection.scopedLocks = locks
        let serverId = try #require(screen.connection.workspaceStore.activeServerId)
        locks.lock(.session(serverId: serverId, sessionId: "sess-private"))
        let depth = root.navigation.workspaceStackRouteElements.count

        let row = try #require(await screen.waitForButton("schedule.run.private"))
        row.sendActions(for: .touchUpInside)
        #expect(await screen.staysTrue(for: .milliseconds(400)) { answers.openGate.arrivals == 0 })
        #expect(root.navigation.workspaceStackRouteElements.count == depth)

        try #require(screen.button("schedule.run.private")).sendActions(for: .touchUpInside)
        #expect(await screen.waitFor { answers.opens == ["private"] })
        #expect(await screen.waitFor { root.navigation.workspaceStackRouteElements.count == depth + 1 })
    }

    @Test("the page says project on a server with places, workspace on any other", arguments: [true, false])
    func theWordForAWorkspace(hasPlaces: Bool) async throws {
        let (screen, routes) = try makeScreen(answers: ScheduleDetailAnswers(prompt: "Summarize the day."), keepsMarks: hasPlaces)
        defer {
            screen.hide()
            routes.end()
        }
        #expect(await screen.waitForButton("schedule.detail.prompt") != nil)
        let texts = screen.root.collectionView.visibleCells.flatMap { $0.allSubviews(of: UILabel.self) }.compactMap(\.text)
        #expect(texts.contains(hasPlaces ? "Project" : "Workspace"))
        #expect(!texts.contains { $0.localizedCaseInsensitiveContains(hasPlaces ? "workspace" : "project") }, "\(texts)")
    }

    @Test("an answer without a session opens nothing and isn't asked for again")
    func anAnswerWithoutASession() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [.init(id: "stuck", createdAt: 3, isAway: true)])
        answers.leavesAway = true
        let (screen, root, routes) = try await makeReadyScreen(answers: answers)
        defer {
            screen.hide()
            routes.end()
        }
        let depth = root.navigation.workspaceStackRouteElements.count
        try #require(await screen.waitForButton("schedule.run.stuck")).sendActions(for: .touchUpInside)
        #expect(await screen.waitFor { answers.opens.count == 1 })
        #expect(await screen.staysTrue(for: .milliseconds(400)) { answers.opens.count == 1 })
        #expect(root.navigation.workspaceStackRouteElements.count == depth)
        #expect(screen.button("schedule.run.stuck")?.accessibilityValue == nil, "It can be tapped again")
    }

    @Test("a put-away run whose answer comes once the window shows another server opens nothing there")
    func anotherServerOpensNothing() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [.init(id: "slow", createdAt: 3, isAway: true)])
        let otherId = "sha256:schedule-other-\(UUID().uuidString)"
        let (screen, root, routes) = try await makeReadyScreen(answers: answers, otherServerId: otherId)
        defer {
            screen.hide()
            routes.end()
        }
        answers.openGate.close()
        try #require(await screen.waitForButton("schedule.run.slow")).sendActions(for: .touchUpInside)
        #expect(await screen.waitFor { answers.openGate.arrivals >= 1 })
        #expect(root.navigation.chooseServer(otherId, coordinator: root.coordinator))
        #expect(root.windowConnectionOrStandIn !== screen.connection)
        let depth = root.navigation.workspaceStackRouteElements.count
        answers.openGate.open()
        #expect(await screen.waitFor { answers.opens == ["slow"] })
        #expect(await screen.staysTrue(for: .milliseconds(400)) { root.navigation.workspaceStackRouteElements.count == depth })
    }

    @Test("a reload the page starts by itself that fails says nothing and is tried again; a pull that fails says so")
    func aFailedReloadByItself() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [.init(id: "new", createdAt: 3, status: "claimed")])
        let (screen, routes) = try makeScreen(answers: answers, keepsMarks: true, followInterval: .milliseconds(200))
        defer {
            screen.hide()
            routes.end()
        }
        #expect(await screen.waitFor { screen.label(of: "new").hasPrefix("Starting") })
        answers.failsRuns = true
        let before = answers.runsGate.arrivals
        #expect(await screen.waitFor { answers.runsGate.arrivals >= before + 3 }, "It goes on trying")
        #expect(screen.root.loadFailure == nil)
        #expect(screen.label(of: "new").hasPrefix("Starting"))

        screen.root.collectionView.refreshControl?.sendActions(for: .valueChanged)
        #expect(await screen.waitFor { screen.root.loadFailure != nil })
        #expect(screen.label(of: "new").hasPrefix("Starting"))

        answers.failsRuns = false
        answers.update("new") { $0.status = "completed" }
        screen.root.setNeedsLoad()
        #expect(await screen.waitFor { screen.root.loadFailure == nil && screen.label(of: "new").hasPrefix("Done") })
    }

    @Test("the page's own reloads ask the calendar only from the oldest run that has not ended, and keep what it said of the others")
    func readsOnlyWhatCanHaveChanged() async throws {
        let day = 86_400_000
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [
            .init(id: "new", createdAt: 50 * day, programStatus: #"{"state":"working","since":1000}"#),
            .init(id: "asks", createdAt: 49 * day, programStatus: #"{"state":"blocked","kind":"question","since":1000}"#),
            .init(id: "broke", createdAt: 2 * day, programStatus: #"{"state":"error","message":"Rate limited","since":1000}"#),
        ])
        let (screen, routes) = try makeScreen(answers: answers, keepsMarks: true, followInterval: .milliseconds(200))
        defer {
            screen.hide()
            routes.end()
        }
        #expect(await screen.waitFor { answers.calendarStarts.count >= 3 })
        #expect(answers.calendarStarts.first == 2 * day)
        #expect(answers.calendarStarts.dropFirst().allSatisfy { $0 == 49 * day }, "\(answers.calendarStarts)")
        #expect(screen.label(of: "broke").hasPrefix("Failed") && screen.label(of: "broke").hasSuffix("Rate limited"))
        #expect(screen.label(of: "asks").hasPrefix("Needs you"))

        answers.update("new") { $0.programStatus = #"{"state":"done","since":2000}"# }
        #expect(await screen.waitFor { screen.label(of: "new").hasPrefix("Done") })
        #expect(screen.label(of: "broke").hasPrefix("Failed"))
    }

    @Test("a refused put-away run says why, opens nothing, and loses its chevron once its session is gone")
    func aRefusedPutAwayRun() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [.init(id: "gone", createdAt: 3, isAway: true)])
        answers.refusesOpen = true
        let (screen, root, routes) = try await makeReadyScreen(answers: answers)
        defer {
            screen.root.presentedViewController?.dismiss(animated: false)
            screen.hide()
            routes.end()
        }
        let depth = root.navigation.workspaceStackRouteElements.count
        let row = try #require(await screen.waitForButton("schedule.run.gone"))
        answers.update("gone") {
            $0.isAway = false
            $0.isGone = true
        }
        row.sendActions(for: .touchUpInside)
        func alert() -> UIAlertController? { screen.window.rootViewController?.presentedViewController as? UIAlertController }
        #expect(await screen.waitFor { alert()?.message?.contains("This session is gone.") == true })
        #expect(await screen.waitFor { screen.button("schedule.run.gone") == nil && screen.label(of: "gone") != "" })
        #expect(await screen.staysTrue(for: .milliseconds(300)) { alert()?.isBeingDismissed == false })
        #expect(root.navigation.workspaceStackRouteElements.count == depth)
    }

    @Test("a put-away run whose answer comes after the person left the page opens nothing")
    func leavingThePageOpensNothing() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [.init(id: "slow", createdAt: 3, isAway: true)])
        let (screen, root, routes) = try await makeReadyScreen(answers: answers)
        defer {
            screen.hide()
            routes.end()
        }
        let depth = root.navigation.workspaceStackRouteElements.count
        answers.openGate.close()
        try #require(await screen.waitForButton("schedule.run.slow")).sendActions(for: .touchUpInside)
        #expect(await screen.waitFor { answers.openGate.arrivals == 1 })
        screen.root.navigationController?.setViewControllers([UIViewController()], animated: false)
        #expect(await screen.waitFor { !screen.root.isShowing })
        answers.openGate.open()
        #expect(await screen.waitFor { answers.opens == ["slow"] })
        #expect(await screen.staysTrue(for: .milliseconds(400)) { root.navigation.workspaceStackRouteElements.count == depth })
    }

    @Test("Run Now waits for AI sharing consent: Not Now runs nothing, Allow runs it")
    func runNowWaitsForConsent() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.")
        let serverId = "sha256:schedule-consent-\(UUID().uuidString)"
        defer { AISharingConsent.device.withdrawAll(serverId: serverId) }
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try answers.answer(for: request)
        })
        defer { routes.end() }
        let root = try await makeTestAppRoot(
            readyServerId: serverId,
            apiClient: makeTestURLProtocolClient(host: ScheduleDetailAnswers.host)
        )
        // The schedule names no model or Agent, so its run goes to the server's default.
        root.coordinator.activeConnection.chatState.cachedModels = [
            ModelInfo(id: "anthropic/claude-sonnet-5", name: "Sonnet", provider: "anthropic", contextWindow: 200_000, isDefault: true),
        ]
        let screen = try DetailScreen(
            ScheduleDetailViewController(root: root, scheduleId: answers.scheduleId) { _ in },
            connection: root.windowConnectionOrStandIn
        )
        defer { screen.hide() }

        try #require(await screen.waitForButton("schedule.detail.run")).sendActions(for: .touchUpInside)
        let consent = try #require(await ConsentSheet.find(in: screen.window))
        #expect(consent.title == "Send to Anthropic?")
        #expect(answers.runs == 0, "nothing runs before Allow")
        consent.answer(.notNow)
        #expect(await ConsentSheet.closes(in: screen.window))
        #expect(await screen.staysTrue(for: .milliseconds(300)) { answers.runs == 0 })

        try #require(await screen.waitForButton("schedule.detail.run")).sendActions(for: .touchUpInside)
        try #require(await ConsentSheet.find(in: screen.window)).answer(.allow)
        #expect(await screen.waitFor { answers.runs == 1 })
        #expect(await screen.waitFor { screen.label(of: "run-1").hasPrefix("Starting") }, "Not the server's word, claimed")
    }

    @Test("a run says what its session's mark says; one whose session has none says how its dispatch went")
    func runsReadTheirSessionsMark() async throws {
        let day = 86_400_000
        let question = #"{"state":"blocked","kind":"question","since":1000}"#
        let failure = #"{"state":"error","message":"Rate limited","since":1000}"#
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [
            .init(id: "asks", createdAt: 100 * day), .init(id: "fails", createdAt: 99 * day),
            .init(id: "plain", createdAt: 98 * day),
            // Only the calendar's answer has these two's sessions.
            .init(id: "waits", createdAt: 97 * day, programStatus: question),
            .init(id: "broke", createdAt: 96 * day, programStatus: failure),
            .init(id: "read", createdAt: 95 * day, programStatus: failure),
            .init(id: "cut", createdAt: 94 * day, programStatus: failure),
            .init(id: "open", createdAt: 93 * day, programStatus: question),
            .init(id: "answered", createdAt: 92 * day, programStatus: question),
            // The calendar has the run and its error, and leaves its session out.
            .init(id: "away", createdAt: 91 * day, error: "no_credit: at Anthropic"),
            .init(id: "left", createdAt: 90 * day, error: "The Pi was off", skipped: true),
            // Older than one calendar request reaches.
            .init(id: "old", createdAt: 20 * day, error: "No credit"),
        ])
        let (screen, routes) = try makeScreen(answers: answers, keepsMarks: true)
        defer {
            screen.hide()
            routes.end()
        }
        #expect(await screen.waitForButton("schedule.run.old") != nil)
        #expect(answers.calendarRequests == 1)
        let store = screen.connection.sessionStore
        store.upsertManySummaries([
            try row("asks", #""mark":"needs_you""#), try row("fails", #""mark":"failed","reason":"No credit""#),
            try row("plain", #""programStatus":{"state":"blocked","kind":"question","since":1000}"#),
            try row("read", #""mark":null"#), try row("cut", #""mark":"unread""#),
            try row("open", #""mark":null"#), try row("answered", #""mark":"unread""#),
        ])
        func label(_ id: String) -> String { screen.label(of: id) }
        #expect(await screen.waitFor { label("asks").hasPrefix("Needs you, Question") })
        #expect(label("fails").hasPrefix("Failed") && label("fails").hasSuffix("No credit"))
        #expect(label("plain").hasPrefix("Done"), "As in the calendar, which has the run and no session of it")
        #expect(label("waits").hasPrefix("Needs you, Question"))
        #expect(label("broke").hasPrefix("Failed") && label("broke").hasSuffix("Rate limited"))
        #expect(label("read").hasPrefix("Failed"), "A read session's empty mark doesn't undo its failure")
        #expect(label("cut").hasPrefix("Failed") && label("cut").hasSuffix("Rate limited"), "Nor does an unread answer")
        #expect(label("open").hasPrefix("Needs you, Question"))
        #expect(label("answered").hasPrefix("Done"), "An unread answer came after the question")
        #expect(label("away").hasPrefix("Failed") && label("away").hasSuffix("no credit: at Anthropic"))
        #expect(label("left").hasPrefix("Skipped") && label("left").hasSuffix("The Pi was off"))
        #expect(label("old").hasPrefix("Failed") && label("old").hasSuffix("No credit"))

        store.applySummary(try row("asks", #""mark":null"#))
        #expect(await screen.waitFor { label("asks").hasPrefix("Done") }, "Answered on another device")
    }

    @Test("an answered question doesn't come back once its answer is read, while the page stays open")
    func anAnsweredQuestionStaysAnswered() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [
            .init(id: "asks", createdAt: 3, programStatus: #"{"state":"blocked","kind":"question","since":1000}"#),
        ])
        let (screen, routes) = try makeScreen(answers: answers, keepsMarks: true)
        defer {
            screen.hide()
            routes.end()
        }
        #expect(await screen.waitForButton("schedule.run.asks") != nil)
        let store = screen.connection.sessionStore
        func label() -> String { screen.label(of: "asks") }
        store.upsertManySummaries([try row("asks", #""mark":"needs_you""#)])
        #expect(await screen.staysTrue(for: .milliseconds(300)) { label().hasPrefix("Needs you") })
        #expect(answers.calendarRequests == 1)

        answers.update("asks") { $0.programStatus = #"{"state":"done","since":2000}"# }
        store.applySummary(try row("asks", #""mark":"unread""#))
        #expect(await screen.waitFor { answers.calendarRequests == 2 && label().hasPrefix("Done") })
        store.applySummary(try row("asks", #""mark":null"#))
        // The second load may still be out when the empty mark arrives.
        #expect(await screen.waitFor { store.session(id: "sess-asks")?.standing == SessionStanding(mark: nil) && label().hasPrefix("Done") })
        #expect(await screen.staysTrue(for: .milliseconds(300)) { label().hasPrefix("Done") })
        #expect(answers.calendarRequests == 2, "Only a mark that leaves needs_you asks again")
    }

    @Test("an answer given elsewhere shows a few seconds later, though the calendar wrote the run's end after the mark's change")
    func anAnswerTheCalendarHearsOfLater() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [
            .init(id: "asks", createdAt: 3, programStatus: #"{"state":"blocked","kind":"question","since":1000}"#),
        ])
        let (screen, routes) = try makeScreen(answers: answers, keepsMarks: true, settleInterval: .seconds(1))
        defer {
            screen.hide()
            routes.end()
        }
        #expect(await screen.waitForButton("schedule.run.asks") != nil)
        let store = screen.connection.sessionStore
        store.upsertManySummaries([try row("asks", #""mark":"needs_you""#)])
        #expect(await screen.staysTrue(for: .milliseconds(200)) { screen.label(of: "asks").hasPrefix("Needs you") })
        store.applySummary(try row("asks", #""mark":null"#))
        #expect(await screen.waitFor { answers.calendarRequests == 2 && !screen.root.isLoading })
        #expect(screen.label(of: "asks").hasPrefix("Needs you"))
        answers.update("asks") { $0.programStatus = #"{"state":"done","since":2000}"# }
        #expect(await screen.waitFor { screen.label(of: "asks").hasPrefix("Done") })
        #expect(await screen.staysTrue(for: .milliseconds(1_300)) { answers.calendarRequests == 3 })
    }

    @Test("a session's row left behind at Working doesn't keep its failed run Running, nor the page reading")
    func aStaleRowOnThePage() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [
            .init(id: "fails", createdAt: 3, programStatus: #"{"state":"working","since":1000}"#),
        ])
        let (screen, routes) = try makeScreen(answers: answers, keepsMarks: true, followInterval: .milliseconds(200))
        defer {
            screen.hide()
            routes.end()
        }
        screen.connection.sessionStore.upsertManySummaries([try row("fails", #""mark":"working""#)])
        #expect(await screen.waitFor { screen.label(of: "fails").hasPrefix("Running") })
        answers.update("fails") {
            $0.error = "The model's answer failed"
            $0.programStatus = #"{"state":"error","message":"The model's answer failed","since":2000}"#
        }
        #expect(await screen.waitFor { screen.label(of: "fails").hasPrefix("Failed") })
        let settled = answers.calendarRequests
        #expect(await screen.staysTrue(for: .milliseconds(700)) { answers.calendarRequests == settled })
    }

    @Test("a run that ends at its time limit while the page is open reads Failed, though its mark empties before the calendar knows")
    func aRunCutWhileThePageIsOpen() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [
            .init(id: "long", createdAt: 3, programStatus: #"{"state":"working","since":1000}"#),
        ])
        let (screen, routes) = try makeScreen(answers: answers, keepsMarks: true, followInterval: .milliseconds(200))
        defer {
            screen.hide()
            routes.end()
        }
        let store = screen.connection.sessionStore
        store.upsertManySummaries([try row("long", #""mark":"working""#)])
        #expect(await screen.waitFor { screen.label(of: "long").hasPrefix("Running") })

        store.applySummary(try row("long", #""mark":null"#))
        let before = answers.calendarRequests
        #expect(await screen.waitFor { answers.calendarRequests > before + 1 }, "The calendar still says working")
        answers.update("long") { $0.programStatus = #"{"state":"error","message":"Stopped at its time limit","since":2000}"# }
        #expect(await screen.waitFor {
            screen.label(of: "long").hasPrefix("Failed") && screen.label(of: "long").hasSuffix("Stopped at its time limit")
        })
    }

    @Test("the page loads again while a listed run has not ended, loaded session or not, then stops")
    func followsARunToItsEnd() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [
            .init(id: "new", createdAt: 3, status: "claimed"),
        ])
        let (screen, routes) = try makeScreen(
            answers: answers, keepsMarks: true, followInterval: .milliseconds(200), waitingFollowInterval: .milliseconds(200)
        )
        defer {
            screen.hide()
            routes.end()
        }
        func label() -> String { screen.label(of: "new") }
        #expect(await screen.waitFor { label().hasPrefix("Starting") })
        #expect(screen.button("schedule.run.new") == nil)

        answers.update("new") {
            $0.status = "completed"
            $0.programStatus = #"{"state":"blocked","kind":"question","since":1000}"#
        }
        #expect(await screen.waitFor { label().hasPrefix("Needs you") && screen.button("schedule.run.new") != nil })
        answers.update("new") { $0.programStatus = #"{"state":"done","since":2000}"# }
        #expect(await screen.waitFor { label().hasPrefix("Done") })
        let settled = answers.calendarRequests
        #expect(await screen.staysTrue(for: .milliseconds(700)) { answers.calendarRequests == settled })
    }

    @Test("a run that only waits for the person takes the long wait; a changed mark reloads at once, without the Agents")
    func followsAWaitingRunSlowly() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [
            .init(id: "asks", createdAt: 3, programStatus: #"{"state":"blocked","kind":"question","since":1000}"#),
        ])
        let (screen, routes) = try makeScreen(answers: answers, keepsMarks: true, followInterval: .milliseconds(100))
        defer {
            screen.hide()
            routes.end()
        }
        #expect(await screen.waitFor { screen.label(of: "asks").hasPrefix("Needs you") })
        let store = screen.connection.sessionStore
        store.upsertManySummaries([try row("asks", #""mark":"needs_you""#)])
        #expect(await screen.staysTrue(for: .milliseconds(600)) { answers.calendarRequests == 1 })
        #expect(answers.agentRequests == 1)

        // Answered: the mark's change loads at once, and the run works on, so the short wait is back.
        store.applySummary(try row("asks", #""mark":"working""#))
        #expect(await screen.waitFor { answers.calendarRequests >= 4 })
        #expect(answers.agentRequests == 1, "Loads the page starts by itself leave the Agents out")
        screen.root.collectionView.refreshControl?.sendActions(for: .valueChanged)
        #expect(await screen.waitFor { answers.agentRequests == 2 })
    }

    @Test("a change that fails while the page reloads by itself keeps its alert when the reload ends")
    func aReloadKeepsAnUnreadError() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [.init(id: "new", createdAt: 3, status: "claimed")])
        let (screen, routes) = try makeScreen(answers: answers, keepsMarks: true, followInterval: .milliseconds(500))
        defer {
            screen.root.presentedViewController?.dismiss(animated: false)
            screen.hide()
            routes.end()
        }
        #expect(await screen.waitFor { screen.label(of: "new").hasPrefix("Starting") })
        answers.runsGate.close()
        let before = answers.runsGate.arrivals
        #expect(await screen.waitFor { answers.runsGate.arrivals > before }, "The page reloads by itself")

        let enabled = try #require(screen.root.collectionView.visibleCells.flatMap { $0.allSubviews(of: UISwitch.self) }.first)
        enabled.isOn = false
        enabled.sendActions(for: .valueChanged)
        func alert() -> UIAlertController? { screen.window.rootViewController?.presentedViewController as? UIAlertController }
        #expect(await screen.waitFor { alert()?.message?.contains("The Pi is busy") == true })
        let calendarRequests = answers.calendarRequests
        answers.runsGate.open()
        #expect(await screen.waitFor { answers.calendarRequests > calendarRequests && !screen.root.isLoading })
        #expect(await screen.staysTrue(for: .milliseconds(700)) { alert()?.isBeingDismissed == false })
    }

    @Test("a skipped run says so with its reason; a failed one without the field reads Failed")
    func aSkippedRunOnThePage() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [
            .init(id: "late", createdAt: 4, error: "The Pi was off", status: "failed", skipped: true),
            .init(id: "broke", createdAt: 3, error: "No workspace", status: "failed"),
        ])
        let (screen, routes) = try makeScreen(answers: answers, keepsMarks: true)
        defer {
            screen.hide()
            routes.end()
        }
        #expect(await screen.waitFor { screen.label(of: "late").hasPrefix("Skipped") })
        #expect(screen.label(of: "late").hasSuffix("The Pi was off"))
        #expect(screen.label(of: "broke").hasPrefix("Failed"))
    }

    /// A session list's row of the run `id`'s session.
    private func row(_ id: String, _ fields: String) throws -> SessionSummary {
        try JSONDecoder().decode(SessionSummary.self, from: Data("""
        {"id":"sess-\(id)","workspaceId":"ws-1","status":"ready","createdAt":1000,"lastActivity":2000,
         "messageCount":1,"tokens":{"input":0,"output":0},"cost":0,\(fields)}
        """.utf8))
    }

    @Test("a server that keeps no marks is not asked for the calendar, and its runs say how their dispatch went")
    func anOrdinaryServersRunsKeepTheirDispatchStatus() async throws {
        let answers = ScheduleDetailAnswers(prompt: "Summarize the day.", runs: [
            .init(id: "ran", createdAt: 3, error: "Odd", programStatus: #"{"state":"error","since":1000}"#),
        ])
        let (screen, routes) = try makeScreen(answers: answers)
        defer {
            screen.hide()
            routes.end()
        }
        let row = try #require(await screen.waitForButton("schedule.run.ran"))
        #expect(row.accessibilityLabel?.hasPrefix("Completed") == true)
        #expect(answers.calendarRequests == 0)
    }

    /// The page in an app that can open a chat.
    private func makeReadyScreen(
        answers: ScheduleDetailAnswers, otherServerId: String? = nil
    ) async throws -> (screen: DetailScreen, root: AppRootEnvironment, routes: TestURLProtocol.RouteScope) {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in try answers.answer(for: request) })
        let client = makeTestURLProtocolClient(host: ScheduleDetailAnswers.host)
        var servers = [TestReadyServer(id: "sha256:schedule-reopen-\(UUID().uuidString)", client: client)]
        if let otherServerId {
            servers.append(TestReadyServer(id: otherServerId, name: "Other", host: "other-server.test", client: client))
        }
        let root = try await makeTestAppRoot(readyServers: servers)
        root.navigation.app.launchPhase = .ready
        root.navigation.app.showOnboarding = false
        let page = ScheduleDetailViewController(root: root, scheduleId: answers.scheduleId) { _ in }
        return (try DetailScreen(page, connection: root.windowConnectionOrStandIn), root, routes)
    }

    private func makeScreen(
        answers: ScheduleDetailAnswers, keepsMarks: Bool = false, followInterval: Duration = .seconds(10),
        waitingFollowInterval: Duration = .seconds(60), settleInterval: Duration = .seconds(600)
    ) throws -> (screen: DetailScreen, routes: TestURLProtocol.RouteScope) {
        let routes = TestURLProtocol.routeScope(mockPageRoutes { request in
            try answers.answer(for: request)
        })
        let root = makeTestAppRoot()
        root.coordinator.activeConnection.setAPIClientForTesting(
            makeTestURLProtocolClient(host: ScheduleDetailAnswers.host)
        )
        root.coordinator.activeConnection.setSplitStreamCapabilitiesForTesting()
        root.coordinator.activeConnection.serverCapabilities?.places = keepsMarks ? .init(version: 2) : nil
        let page = ScheduleDetailViewController(root: root, scheduleId: answers.scheduleId) { _ in }
        page.followInterval = followInterval
        page.waitingFollowInterval = waitingFollowInterval
        page.settleInterval = settleInterval
        return (try DetailScreen(page, connection: root.windowConnectionOrStandIn), routes)
    }
}

/// A window over the page, with the lookups these claims need.
@MainActor
private final class DetailScreen {
    let window: UIWindow
    let root: ScheduleDetailViewController
    let connection: ServerConnection

    init(_ root: ScheduleDetailViewController, connection: ServerConnection) throws {
        self.connection = connection
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1800)
        window.rootViewController = UINavigationController(rootViewController: root)
        window.makeKeyAndVisible()
        self.root = root
    }

    func hide() {
        window.isHidden = true
        window.rootViewController = nil
    }

    func button(_ identifier: String) -> UIButton? {
        root.view.allSubviews(of: UIButton.self).first { $0.accessibilityIdentifier == identifier }
    }

    /// What VoiceOver says of a run's row: its button, or the row itself for a run without a session.
    func label(of run: String) -> String {
        let identifier = "schedule.run.\(run)"
        let row = button(identifier) ?? root.collectionView.visibleCells.first { $0.accessibilityIdentifier == identifier }
        return row?.accessibilityLabel ?? ""
    }

    func waitForButton(_ identifier: String) async -> UIButton? {
        _ = await waitFor { [self] in button(identifier) != nil }
        return button(identifier)
    }

    func waitFor(_ predicate: @escaping @MainActor () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(5)) { [self] in
            window.layoutIfNeeded()
            return predicate()
        }
    }

    /// A claim about what stays: the condition holds for `duration`.
    func staysTrue(for duration: Duration, _ predicate: @escaping @MainActor () -> Bool) async -> Bool {
        await waitForMainActorConditionToStayTrue(for: duration) { [self] in
            window.layoutIfNeeded()
            return predicate()
        }
    }
}

/// Answers a schedule's page: the schedule, its runs, and the Agents it names.
/// The prompt is what the server holds, so a test can change the schedule
/// between loads. One per test, so no two pages share a schedule.
private final class ScheduleDetailAnswers: @unchecked Sendable {
    static let host = "schedule-page.test"
    let scheduleId = "schedule-page-tests"

    private let lock = NSLock()
    private var currentPrompt: String
    private var countedRequests = 0

    /// A run the server lists: completed, its dispatch went into the session `sess-<id>`.
    struct Run {
        let id: String
        /// Epoch milliseconds.
        let createdAt: Int
        var error: String?
        /// Its session's, as JSON, in the calendar; without one the calendar leaves the session out.
        var programStatus: String?
        var status = "completed"
        var skipped = false
        /// Its session is put away, and can be brought back.
        var isAway = false
        /// Its session was removed for good.
        var isGone = false

        func json(scheduleId: String) -> String {
            let session = status != "completed" || isGone ? ""
                : isAway ? #""archivedSessionId":"sess-\#(id)","# : #""sessionId":"sess-\#(id)","#
            return """
            {"id":"\(id)","scheduleId":"\(scheduleId)","kind":"due","slotKey":"\(id)","idempotencyKey":"\(id)",
            "status":"\(status)","createdAt":\(createdAt),"updatedAt":\(createdAt),
            \(session)\(skipped ? #""skipped":true,"# : "")
            \(error.map { #""error":"\#($0)","# } ?? "")
            "action":{"type":"new_session","workspaceId":"ws-1","promptChars":18}}
            """
        }
    }

    /// Holds the answers that bring a put-away session back while closed.
    let openGate = TestURLProtocol.Gate(isOpen: true)
    /// The runs whose sessions were asked back, once answered.
    var opens: [String] { lock.withLock { opened } }
    private var opened: [String] = []
    var refusesOpen: Bool {
        get { lock.withLock { refuses } }
        set { lock.withLock { refuses = newValue } }
    }
    private var refuses = false
    /// The answer to an open still has its session put away, as no server should say.
    var leavesAway: Bool {
        get { lock.withLock { isLeftAway } }
        set { lock.withLock { isLeftAway = newValue } }
    }
    private var isLeftAway = false
    /// The runs' list can't be read.
    var failsRuns: Bool {
        get { lock.withLock { areRunsFailing } }
        set { lock.withLock { areRunsFailing = newValue } }
    }
    private var areRunsFailing = false
    /// Where each calendar request began, in epoch milliseconds.
    var calendarStarts: [Int] { lock.withLock { countedStarts } }
    private var countedStarts: [Int] = []

    private var currentRuns: [Run]
    private var listedRuns: [Run] { lock.withLock { currentRuns } }

    func update(_ id: String, _ change: (inout Run) -> Void) {
        lock.withLock {
            for index in currentRuns.indices where currentRuns[index].id == id { change(&currentRuns[index]) }
        }
    }

    init(prompt: String, runs: [Run] = []) {
        currentPrompt = prompt
        currentRuns = runs
    }

    var prompt: String {
        get { lock.withLock { currentPrompt } }
        set { lock.withLock { currentPrompt = newValue } }
    }

    var requests: Int { lock.withLock { countedRequests } }
    /// Run Now requests the server received.
    var runs: Int { lock.withLock { countedRuns } }
    private var countedRuns = 0
    var calendarRequests: Int { lock.withLock { countedCalendarRequests } }
    private var countedCalendarRequests = 0
    var agentRequests: Int { lock.withLock { countedAgentRequests } }
    private var countedAgentRequests = 0
    /// Holds the runs' list while closed.
    let runsGate = TestURLProtocol.Gate(isOpen: true)

    func answer(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        lock.withLock { countedRequests += 1 }
        let path = request.url?.path ?? ""
        if path.hasSuffix("/run"), request.httpMethod == "POST" {
            lock.withLock {
                countedRuns += 1
                currentRuns.append(Run(id: "run-1", createdAt: 3, status: "claimed"))
            }
            return try mockJSONResponse(json: """
            {"run":{"id":"run-1","scheduleId":"\(scheduleId)","kind":"manual","slotKey":"manual",
            "idempotencyKey":"run-1","status":"claimed","createdAt":3,"updatedAt":3,
            "action":{"type":"new_session","workspaceId":"ws-1","promptChars":18}}}
            """, for: request)
        }
        if path.hasSuffix("/open"), request.httpMethod == "POST" {
            try openGate.pass()
            let id = path.split(separator: "/").dropLast().last.map(String.init) ?? ""
            lock.withLock { opened.append(id) }
            if refusesOpen {
                return try mockJSONResponse(status: 400, json: #"{"error":"This session is gone."}"#, for: request)
            }
            if !leavesAway { update(id) { $0.isAway = false } }
            let run = listedRuns.first { $0.id == id }?.json(scheduleId: scheduleId) ?? "null"
            return try mockJSONResponse(json: #"{"run":\#(run)}"#, for: request)
        }
        if path.hasSuffix("/pause") {
            return try mockJSONResponse(status: 409, json: #"{"error":"The Pi is busy"}"#, for: request)
        }
        if path.hasSuffix("/runs") {
            try runsGate.pass()
            if failsRuns { return try mockJSONResponse(status: 503, json: #"{"error":"Not now"}"#, for: request) }
            let runs = listedRuns.map { $0.json(scheduleId: scheduleId) }
            return try mockJSONResponse(json: #"{"runs":[\#(runs.joined(separator: ","))]}"#, for: request)
        }
        if path.hasSuffix("/schedules/calendar") {
            lock.withLock { countedCalendarRequests += 1 }
            return try calendar(for: request)
        }
        if path.hasSuffix("/agents") {
            lock.withLock { countedAgentRequests += 1 }
            return try mockJSONResponse(json: #"{"agents":[]}"#, for: request)
        }
        struct Body: Encodable { let schedule: AgentSchedule }
        return try mockJSONResponse(encoding: Body(schedule: schedule()), for: request)
    }

    /// The runs created in `[from, to)`; a range over the server's 62 days is refused.
    private func calendar(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems ?? []
        func milliseconds(_ name: String) -> Int { query.first { $0.name == name }?.value.flatMap { Int($0) } ?? 0 }
        let (from, to) = (milliseconds("from"), milliseconds("to"))
        lock.withLock { countedStarts.append(from) }
        guard to > from, to - from <= 62 * 86_400_000 else {
            return try mockJSONResponse(status: 400, json: #"{"error":"The range may span at most 62 days"}"#, for: request)
        }
        let entries = listedRuns.filter { $0.createdAt >= from && $0.createdAt < to }.map { run in
            let session = run.programStatus.map {
                #","session":{"id":"sess-\#(run.id)","status":"ready","programStatus":\#($0)}"#
            } ?? ""
            let error = run.error.map { #","error":"\#($0)""# } ?? ""
            let skipped = run.skipped ? #","skipped":true"# : ""
            return """
            {"scheduleId":"\(scheduleId)","slotKey":"\(run.id)","at":\(run.createdAt),
             "run":{"id":"\(run.id)","kind":"due","status":"\(run.status)","createdAt":\(run.createdAt)\(session)\(error)\(skipped)}}
            """
        }
        return try mockJSONResponse(
            json: #"{"from":\#(from),"to":\#(to),"now":\#(to),"schedules":[],"entries":[\#(entries.joined(separator: ","))]}"#,
            for: request
        )
    }

    private func schedule() -> AgentSchedule {
        AgentSchedule(
            id: scheduleId,
            name: "Nightly digest",
            status: .active,
            trigger: .every(intervalMs: 3_600_000, timeZone: "America/Los_Angeles"),
            action: .newSession(
                workspaceId: "ws-1", prompt: prompt, agentId: nil, model: nil,
                thinkingLevel: nil, worktreeId: nil, name: nil
            ),
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 2),
            archivedAt: nil
        )
    }
}

// MARK: - Harness

private final class Chosen {
    var zone: String?
}

@MainActor
private final class ScheduleScreen {
    let window: UIWindow
    let navigation: UINavigationController
    let root: UIViewController

    /// `modal` presents `root` the way the router presents a sheet, so it can finish itself.
    init(_ root: UIViewController, modal: Bool = false, height: CGFloat = 2600) throws {
        self.root = root
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: height)
        if modal {
            navigation = RouterNavigationController(rootViewController: root)
            let presenter = UIViewController()
            window.rootViewController = presenter
            window.makeKeyAndVisible()
            presenter.present(navigation, animated: false)
        } else {
            navigation = UINavigationController(rootViewController: root)
            window.rootViewController = navigation
            window.makeKeyAndVisible()
        }
    }

    func hide() {
        window.isHidden = true
        window.rootViewController = nil
    }

    func waitFor(_ predicate: @escaping @MainActor () -> Bool) async -> Bool {
        await waitForMainActorCondition(timeout: .seconds(5)) {
            self.window.layoutIfNeeded()
            return predicate()
        }
    }

    func waitForButton(_ identifier: String) async -> UIButton? {
        _ = await waitFor { self.button(identifier) != nil }
        return button(identifier)
    }

    func waitForField(_ identifier: String) async -> UITextField? {
        _ = await waitFor { self.views(of: UITextField.self).contains { $0.accessibilityIdentifier == identifier } }
        return views(of: UITextField.self).first { $0.accessibilityIdentifier == identifier }
    }

    func waitForDatePicker(_ identifier: String) async -> UIDatePicker? {
        _ = await waitFor { self.datePicker(identifier) != nil }
        return datePicker(identifier)
    }

    func button(_ identifier: String) -> UIButton? {
        views(of: UIButton.self).first { $0.accessibilityIdentifier == identifier }
    }

    func datePicker(_ identifier: String) -> UIDatePicker? {
        views(of: UIDatePicker.self).first { $0.accessibilityIdentifier == identifier }
    }

    /// The cron error line, nil when the row shows its example instead.
    func cronError() -> String? {
        views(of: UILabel.self).first { $0.accessibilityIdentifier == "schedule.nativeEdit.cronError" }?.text
    }

    func views<T: UIView>(of type: T.Type) -> [T] {
        guard let list = navigation.topViewController?.view.firstSubview(of: UICollectionView.self) else { return [] }
        return list.visibleCells.flatMap { $0.allSubviews(of: type) }
    }

    static func choose(_ title: String, in button: UIButton) throws {
        try KitMenuRow.choose(title, in: button)
    }
}

private extension UIView {
    func firstSubview<T: UIView>(of type: T.Type) -> T? {
        if let match = self as? T { return match }
        for subview in subviews {
            if let found = subview.firstSubview(of: type) { return found }
        }
        return nil
    }

    func allSubviews<T: UIView>(of type: T.Type) -> [T] {
        var found = (self as? T).map { [$0] } ?? []
        for subview in subviews { found += subview.allSubviews(of: type) }
        return found
    }
}
