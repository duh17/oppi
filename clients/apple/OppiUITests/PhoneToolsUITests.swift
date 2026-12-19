import XCTest

/// Phone tools on This iPhone in the real app, from a fresh install: Phone Tools and This iPhone switched on, a
/// chat whose model (the faux provider, scripted) runs one code mode script that lists the calendars, reads next
/// week, adds an event with an idempotency key, and reads the day back. Each call shows the approval sheet (read
/// and create are captured); the first allowed call asks iOS for calendar access; the script's result shows the
/// event read back from the simulator's calendar; Settings › Experiments › Phone Tools lists the Always Allow
/// given on the way. Dark theme for the captures.
@MainActor
final class PhoneToolsUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    /// The script the faux model runs, as code mode receives it.
    static let script = """
    const calendars = await tools.mcp__phone__calendar_list({});
    if (calendars.error) return { failed: "calendar_list", ...calendars.error };
    const week = await tools.mcp__phone__calendar_events({ start: "2026-12-21", end: "2026-12-28" });
    const created = await tools.mcp__phone__calendar_create_event({
      title: "Lunch with Sam", start: "2026-12-23T12:30:00", end: "2026-12-23T13:30:00",
      location: "Tartine", notes: "Booked by the phone tools demo", idempotencyKey: "demo-lunch-sam"
    });
    const day = await tools.mcp__phone__calendar_events({ start: "2026-12-23", end: "2026-12-24" });
    return {
      calendars: calendars.calendars.map((calendar) => calendar.title),
      nextWeek: week.events.length,
      created: created.event,
      readBack: day.events.filter((event) => event.id === created.event.id).map((event) => event.title),
    };
    """

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Phone tools journey is simulator-only")
#endif
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testScriptReadsAndAddsCalendarEventsWithApproval() throws {
        // A failure keeps the script's output: its row expanded, and the screen's text.
        addTeardownBlock { @MainActor [weak self] in
            guard let self, let app, (testRun?.failureCount ?? 0) > 0 else { return }
            let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "const calendars")).firstMatch
            if row.exists { row.tap(); sleep(1) }
            attachScreenshot("failure-script")
            add(XCTAttachment(string: app.debugDescription))
        }
        launchApp()
        let local = app.buttons["onboarding.local"]
        XCTAssertTrue(local.waitUntilExists(timeout: 20), "Onboarding does not offer Continue Without a Computer")
        local.tap()
        let deviceHost = app.buttons["localHome.deviceHost"]
        XCTAssertTrue(deviceHost.waitUntilExists(timeout: 10), "The local home has no This iPhone")
        deviceHost.tap()

        let start = app.buttons["workspace.quickSession.start"]
        XCTAssertTrue(start.waitUntilExists(timeout: 30), "This iPhone's sessions did not appear")
        setPlaceholderProviderKey()
        XCTAssertTrue(start.waitUntilExists(timeout: 10), "Model Providers did not return to the sessions")
        start.tap()
        let input = app.textViews["chat.input"]
        XCTAssertTrue(input.waitUntilExists(timeout: 20), "Quick Session input did not appear")
        input.tap()
        input.typeText("Plan lunch with Sam next week")
        app.buttons["chat.send"].tap()
        let consent = app.buttons["aiConsent.allow"]
        if consent.waitForExistence(timeout: 3) { consent.tap() }

        // calendar_list: a read, Always Allow first.
        let alwaysAllow = app.buttons["phoneTools.approval.alwaysAllow"]
        XCTAssertTrue(alwaysAllow.waitUntilExists(timeout: 30), "The first phone tool sheet did not show")
        XCTAssertTrue(app.navigationBars["List your calendars?"].exists, "The list sheet has the wrong title")
        app.buttons["phoneTools.approval.allowOnce"].tap()
        allowCalendarAccess()

        // calendar_events: the read sheet as it opens, captured: who asks and what it reads with no scroll.
        XCTAssertTrue(app.navigationBars["Read your calendar events?"].waitUntilExists(timeout: 20), "The read sheet did not show")
        sleep(1)
        attachScreenshot("1-sheet-read")
        assertShownWithoutScrolling(["phoneTools.approval.detail.from", "phoneTools.approval.detail.reads"])
        XCTAssertEqual(app.buttons["phoneTools.approval.alwaysAllow"].label, "Always Allow on This iPhone")
        XCTAssertEqual(app.staticTexts["phoneTools.approval.note"].label, "Leaving Oppi denies this request.")
        app.buttons["phoneTools.approval.alwaysAllow"].tap()

        // calendar_create_event: the create sheet as it opens, every field, Allow Once.
        XCTAssertTrue(app.navigationBars["Add an event to your calendar?"].waitUntilExists(timeout: 20), "The create sheet did not show")
        sleep(1)
        attachScreenshot("2-sheet-create")
        assertShownWithoutScrolling(["phoneTools.approval.detail.title", "phoneTools.approval.detail.starts", "phoneTools.approval.detail.calendar"])
        XCTAssertTrue(app.staticTexts["phoneTools.approval.note"].label.contains("Always Allow adds without asking from any This iPhone chat."))
        app.buttons["phoneTools.approval.allowOnce"].tap()

        // The read back is allowed by the Always Allow above: no sheet, and the script's result shows.
        let reply = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Added it", "Added it")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 30), "The turn did not finish")
        XCTAssertFalse(app.buttons["phoneTools.approval.allowOnce"].exists, "The read back asked again")
        attachScreenshot("3-chat-result")
        let codemodeRow = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "const calendars")).firstMatch
        if codemodeRow.waitForExistence(timeout: 3) {
            codemodeRow.tap()
            sleep(1)
            attachScreenshot("4-script-result-expanded")
            add(XCTAttachment(string: app.debugDescription))
        }
        let calls = app.descendants(matching: .any).matching(identifier: "tool.notebook.call")
        let okCalls = calls.matching(NSPredicate(format: "label CONTAINS %@", ", ok,")).count
        XCTAssertEqual(okCalls, 4, "Every phone tool call in the script must succeed")
        for _ in 0..<3 { app.swipeUp() }
        sleep(1)
        attachScreenshot("4b-script-calls-and-output")

        // Settings › Experiments › Phone Tools, and its page.
        app.buttons["chat.toolbar.back"].firstMatch.tap()
        let settings = app.buttons["workspace.settings.open"]
        if !settings.waitUntilExists(timeout: 5) {
            let sidebar = app.buttons["workspace.sidebar.open"]
            XCTAssertTrue(sidebar.waitUntilExists(timeout: 10), "Back did not return to This iPhone's sessions")
            sidebar.tap()
        }
        XCTAssertTrue(settings.waitUntilExists(timeout: 10), "No Settings button in This iPhone's shell")
        settings.tap()
        let experiments = app.buttons["settings.row.experiments"]
        XCTAssertTrue(experiments.waitUntilExists(timeout: 10), "Settings has no Experiments")
        experiments.tap()
        let page = app.buttons["settings.experiments.phoneTools.page"]
        let phoneToolsSwitch = app.switches["settings.experiments.phoneTools"]
        let deviceHostSwitch = app.switches["settings.experiments.deviceHost"]
        if !deviceHostSwitch.waitUntilExists(timeout: 4) { experiments.tap() }
        XCTAssertTrue(deviceHostSwitch.waitUntilExists(timeout: 10), "Experiments did not open")
        for _ in 0..<4 where !page.exists { app.swipeUp() }
        XCTAssertEqual(phoneToolsSwitch.value as? String, "1", "Phone Tools is not on")
        XCTAssertTrue(page.waitUntilExists(timeout: 5), "Experiments has no Phone Tools page")
        attachScreenshot("5-experiments")
        page.tap()
        XCTAssertTrue(app.cells["settings.phoneTools.grant.calendarEvents.thisIPhone"].waitUntilExists(timeout: 10),
                      "The Always Allow is not listed")
        XCTAssertTrue(app.cells["settings.phoneTools.access"].exists)
        attachScreenshot("6-settings-phone-tools")
        assertRunning()
    }

    // MARK: - Steps

    /// The sheet as presented shows who asks, the countdown, and these rows, above the answers.
    private func assertShownWithoutScrolling(_ rows: [String]) {
        let session = app.staticTexts["phoneTools.approval.header.session"]
        XCTAssertTrue(session.isHittable, "The header does not name the session")
        XCTAssertFalse(session.label.isEmpty, "The header does not name the session")
        XCTAssertTrue(app.staticTexts["phoneTools.approval.header.caller"].label.hasSuffix("on This iPhone"))
        XCTAssertTrue(app.staticTexts["phoneTools.approval.expires"].label.hasPrefix("Expires in"))
        let answers = app.buttons["phoneTools.approval.allowOnce"].frame
        for row in rows {
            let cell = app.cells[row]
            XCTAssertTrue(cell.isHittable && cell.frame.maxY <= answers.minY + 1, "\(row) is not shown above the answers")
        }
    }

    private func launchApp() {
        let steps: [[String: Any]] = [
            ["type": "toolCall", "name": "codemode", "id": "call_phone", "arguments": ["code": Self.script]],
            ["type": "text", "text": "Added it: lunch with Sam on Wednesday at 12:30, read back from your calendar."],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: steps)) ?? Data()
        let json = String(decoding: data, as: UTF8.self)
        // The argument domain reads a value starting with `[` as a property list: pass a quoted string.
        let quoted = "\"" + json.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        let application = OppiTestLaunch.makeApp()
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", "dark",
            // Property-list booleans, so Settings reads them as stored switches, not strings.
            "-dev.chenda.Oppi.experiments.deviceHost", "<true/>",
            "-dev.chenda.Oppi.experiments.phoneTools", "<true/>",
            "-oppi.deviceHostFauxSteps", quoted,
        ]
        // A pooled simulator keeps an earlier run's answer; iOS must ask again, as on a fresh install.
        application.resetAuthorizationStatus(for: .calendar)
        application.launch()
        app = application
    }

    /// The faux model answers every turn, but Quick Session sends only with a provider chosen: a placeholder
    /// Anthropic key (never sent anywhere; the faux provider takes the requests) gives it the default model.
    private func setPlaceholderProviderKey() {
        let providers = app.buttons["workspace.providerSetup.open"]
        XCTAssertTrue(providers.waitUntilExists(timeout: 10), "No Providers in This iPhone's shell")
        providers.tap()
        let addProvider = app.buttons["server.modelProviders.addProvider"]
        XCTAssertTrue(addProvider.waitUntilExists(timeout: 10), "Providers has no Add Provider")
        addProvider.tap()
        let connect = app.buttons["server.modelProviders.anthropic.connect"]
        XCTAssertTrue(connect.waitUntilExists(timeout: 10), "Add Provider has no Anthropic")
        connect.tap()
        let field = app.secureTextFields["server.modelProviders.apiKey.field"]
        XCTAssertTrue(field.waitUntilExists(timeout: 5), "The key sheet did not open")
        field.tap()
        field.typeText("sk-ant-placeholder-for-faux-demo")
        app.buttons["server.modelProviders.apiKey.save"].tap()
        XCTAssertTrue(field.waitUntilGone(timeout: 10), "The key sheet did not close")
        app.buttons["BackButton"].firstMatch.tap()
    }

    /// iOS asks for calendar access once the first call is allowed.
    private func allowCalendarAccess() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Allow")).firstMatch
        if allow.waitForExistence(timeout: 10) {
            attachScreenshot("0-ios-permission")
            allow.tap()
        } else {
            add(XCTAttachment(string: springboard.debugDescription))
        }
    }
}
