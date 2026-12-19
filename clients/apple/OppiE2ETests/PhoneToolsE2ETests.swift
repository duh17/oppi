import XCTest

/// Phone tools from a paired server: a durable host-workspace session on the scripted faux model runs code mode
/// scripts that call the phone's built-in MCP server `phone` (`tools.mcp__phone__calendar_*`). The sheet on the
/// phone names the server (the app's own record), the session and its model; Always Allow lets the next call of
/// that tool through with no sheet; a script lists next week's events, filters the object, and adds one; and a
/// call while Oppi is in the background fails at once with `phone_offline`.
///
/// Run with `e2e.sh --native --durable --faux-model` on a simulator whose calendar daemon runs (`OPPI_SIM_SLIM=0`:
/// slimmed pool simulators disable `calaccessd`); skipped without durable sessions.
@MainActor
final class PhoneToolsE2ETests: E2ETestCase {
    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchArguments += ["-dev.chenda.Oppi.experiments.phoneTools", "<true/>"]
    }

    /// Adds an event; the create sheet is answered Always Allow.
    private static let createScript = [
        "const created = await tools.mcp__phone__calendar_create_event({ title: \"Design review\", start: \"2026-12-22T10:00:00\", end: \"2026-12-22T11:00:00\", idempotencyKey: \"e2e-design-review\" });",
        "return created.error ?? { id: created.event.id, duplicate: created.duplicate };",
    ].joined(separator: #"\n"#)

    /// Lists next week, filters the object, adds another event: only the read asks.
    private static let weekScript = [
        "const week = await tools.mcp__phone__calendar_events({ start: \"2026-12-21\", end: \"2026-12-28\" });",
        "if (week.error) return week.error;",
        "const reviews = week.events.filter((event) => event.title.includes(\"review\")).map((event) => `${event.title} ${event.start}`);",
        "const lunch = await tools.mcp__phone__calendar_create_event({ title: \"Lunch with Sam\", start: \"2026-12-23T12:30:00\", end: \"2026-12-23T13:30:00\", idempotencyKey: \"e2e-lunch-sam\" });",
        "return { reviews, total: week.events.length, lunch: lunch.error ?? lunch.event.title };",
    ].joined(separator: #"\n"#)

    /// Calls the phone a moment after it starts; the app is in the background by then.
    private static let offlineScript = [
        "await tools.bash({ command: \"sleep 3\" });",
        "const result = await tools.mcp__phone__calendar_events({ start: \"2026-12-21\", end: \"2026-12-28\" });",
        "return result.error ?? result;",
    ].joined(separator: #"\n"#)

    func testServerSessionCallsPhoneToolsWithApproval() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }
        // The phone's offer reaches the server, which lists its tools before the session opens.
        sleep(5)
        createSession()
        waitForWebSocketConnected()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        waitForAckedSubscription(sessionId: sessionId, level: "full")

        // 1. Create: the sheet names the server, the session and the model; Always Allow.
        sendMessage("faux:codemode \(Self.createScript)")
        let createSheet = app.navigationBars["Add an event to your calendar?"]
        XCTAssertTrue(createSheet.waitForExistence(timeout: 90), "The create sheet did not show")
        sleep(1)
        try saveLabScreenshot(name: "phone-tools-b1-create-sheet")
        // As it opens, the header names the session, and the model on the server (never This iPhone).
        XCTAssertTrue(app.staticTexts["phoneTools.approval.header.session"].isHittable, "The sheet does not name the session")
        let caller = app.staticTexts["phoneTools.approval.header.caller"]
        XCTAssertTrue(caller.isHittable && caller.label.contains("oppi-e2e-faux"), "The sheet does not name the model: \(caller.label)")
        XCTAssertTrue(caller.label.contains(" on ") && !caller.label.contains("This iPhone"), "The machine is the server: \(caller.label)")
        XCTAssertTrue(app.cells["phoneTools.approval.detail.title"].isHittable, "The sheet does not show the event")
        let alwaysAllow = app.buttons["phoneTools.approval.alwaysAllow"]
        XCTAssertEqual(alwaysAllow.label, "Always Allow from Servers")
        XCTAssertTrue(app.staticTexts["phoneTools.approval.note"].label.contains("from any server session"))
        alwaysAllow.tap()
        allowCalendarAccess()
        try waitForTurnEnd()
        try expandRow(startingWith: "const created", screenshot: "phone-tools-b2-create-result")
        XCTAssertTrue(text(containing: "duplicate").exists, "The script did not get the created event")

        // 2. Next week: the read asks once (Always Allow); the create goes through with no sheet.
        sendMessage("faux:codemode \(Self.weekScript)")
        let readSheet = app.navigationBars["Read your calendar events?"]
        XCTAssertTrue(readSheet.waitForExistence(timeout: 90), "The read sheet did not show")
        try saveLabScreenshot(name: "phone-tools-b3-read-sheet")
        app.buttons["phoneTools.approval.alwaysAllow"].tap()
        try waitForTurnEnd()
        XCTAssertFalse(createSheet.exists, "The second create asked again")
        try expandRow(startingWith: "const week", screenshot: "phone-tools-b4-week-result")
        XCTAssertTrue(text(containing: "Design review").exists, "The week's events did not include the created one")
        XCTAssertTrue(text(containing: "Lunch with Sam").exists, "The second create did not run")

        // 3. Offline: Oppi in the background, the call fails at once.
        sendMessage("faux:codemode \(Self.offlineScript)")
        // The model starts streaming the script; Oppi leaves the screen for longer than the script takes to
        // arrive and run, so the phone call happens while Oppi is in the background.
        let streaming = app.collectionViews["chat.timeline"].descendants(matching: .any).matching(NSPredicate(
            format: "identifier ENDSWITH '.header' AND label BEGINSWITH %@", "await t"
        )).firstMatch
        XCTAssertTrue(streaming.waitForExistence(timeout: 90), "The offline script did not start")
        XCUIDevice.shared.press(.home)
        sleep(45)
        app.activate()
        try waitForTurnEnd()
        try expandRow(startingWith: "await tools.bash", screenshot: "phone-tools-b5-offline-result")
        XCTAssertTrue(text(containing: "phone_offline").waitForExistence(timeout: 5), "The background call did not fail with phone_offline")
    }

    // MARK: - Steps

    private func text(containing needle: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", needle, needle)).firstMatch
    }

    private func waitForTurnEnd() throws {
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.buttons["chat.stop"])
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 120), .completed, "The turn did not end")
        sleep(1)
    }

    private func expandRow(startingWith firstLine: String, screenshot: String) throws {
        let header = app.collectionViews["chat.timeline"].descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH 'chat.timeline.row.' AND identifier ENDSWITH '.header' AND label BEGINSWITH %@",
            firstLine
        )).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 20), "No codemode row for \(firstLine)")
        tap(header, named: "codemode row \(firstLine)")
        sleep(1)
        for _ in 0..<2 { app.collectionViews["chat.timeline"].swipeUp() }
        try saveLabScreenshot(name: screenshot)
    }

    /// iOS asks for calendar access once the first call is allowed.
    private func allowCalendarAccess() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Allow")).firstMatch
        if allow.waitForExistence(timeout: 10) { allow.tap() }
    }
}
