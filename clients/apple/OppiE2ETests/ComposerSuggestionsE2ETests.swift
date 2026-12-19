import XCTest

/// Composer suggestions against the real server on the scripted faux model: with the built-in
/// `composer-suggestions` plugin on, a durable chat's reply is followed by the plugin's side call,
/// which the faux model answers with three next messages. They show as chips above the empty
/// composer; a tap puts one in the composer without sending it, and typing hides them.
///
/// Run with `e2e.sh --native --durable --faux-model` (iPad: `OPPI_SIM_DEVICE_PROFILE=ipad`);
/// skipped otherwise.
@MainActor
final class ComposerSuggestionsE2ETests: E2ETestCase {
    nonisolated(unsafe) private var pluginExtensionId: String?
    nonisolated(unsafe) private var askExtensionId: String?

    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    private var activeThemeId: String {
        if let override = ProcessInfo.processInfo.environment["OPPI_E2E_THEME_ID"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return UIDevice.current.userInterfaceIdiom == .pad ? "light" : "dark"
    }

    /// Defaults to dark on iPhone and light on iPad; `TEST_RUNNER_OPPI_E2E_THEME_ID` overrides.
    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", activeThemeId,
        ]
    }

    override func tearDownWithError() throws {
        // The plugins outlive a case on the shared server: turn off only those this case turned on.
        // e2e.sh turns `ask` on for every durable case.
        for id in [pluginExtensionId, askExtensionId].compactMap(\.self) {
            _ = try? e2eLabAPIJSON(method: "PUT", path: "/server/resources/extensions/\(id)/enabled", body: ["enabled": false])
        }
        try super.tearDownWithError()
    }

    func testSuggestionsFillTheComposerAndHideWhileTyping() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"

        let workspaceId = try createLabWorkspace(named: "Suggestions Lab")
        try enablePlugin()
        let session = try e2eLabAPIJSON(
            method: "POST", path: "/workspaces/\(workspaceId)/sessions",
            body: ["name": "Flaky login test", "engine": "durable"]
        )
        let sessionId = try XCTUnwrap((session["session"] as? [String: Any])?["id"] as? String)
        openSessionDeepLink(id: sessionId)
        waitForAckedSubscription(sessionId: sessionId, level: "full")

        // A working subagent's pill, so the chips share the composer's top with the strip.
        sendMessageAndWaitForResponse("faux:subagent scout faux:bash sleep 900")
        let subagents = app.descendants(matching: .any)["extension-strip-aboveEditor-pill-view-subagents"]
        XCTAssertTrue(subagents.waitForExistence(timeout: 90), "The subagents pill did not appear")

        sendMessageAndWaitForResponse("Fix the flaky login test")
        let first = app.descendants(matching: .any)["chat.composerSuggestion.0"]
        XCTAssertTrue(first.waitForExistence(timeout: 60), "No suggestion chips appeared after the reply")
        XCTAssertEqual(first.label, "Run the tests")
        XCTAssertEqual(app.descendants(matching: .any)["chat.composerSuggestion.1"].label, "Show me the diff")
        XCTAssertEqual(app.descendants(matching: .any)["chat.composerSuggestion.2"].label, "Commit this change")
        try saveLabScreenshot(name: "composer-suggestions-\(device)-1-chips")

        // A tap fills the composer and focuses it; nothing is sent.
        tap(first, named: "first suggestion")
        let input = app.textViews["chat.input"]
        XCTAssertTrue(waitFor(input, value: "Run the tests"), "The composer reads \(String(describing: input.value))")
        XCTAssertTrue(waitForNonExistence(first), "The chips stayed while the composer held a draft")
        XCTAssertFalse(app.buttons["chat.stop"].waitForExistence(timeout: 3), "The tap sent the suggestion")
        try saveLabScreenshot(name: "composer-suggestions-\(device)-2-filled")

        // An emptied composer shows them again; typing hides them.
        emptyTextView(input, named: "chat input")
        XCTAssertTrue(first.waitForExistence(timeout: 10), "The chips did not come back with an empty composer")
        focusChatInput().typeText("Also check")
        XCTAssertTrue(waitForNonExistence(first), "Typing did not hide the chips")
        try saveLabScreenshot(name: "composer-suggestions-\(device)-3-typing")
    }

    func testAskSuggestionsDraftIntoComposerAndClearOnSubmit() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let theme = activeThemeId

        let workspaceId = try createLabWorkspace(named: "Ask Suggestions Lab")
        try enablePlugin(named: "composer-suggestions", storeIn: &pluginExtensionId)
        try enablePlugin(named: "ask", storeIn: &askExtensionId)
        let session = try e2eLabAPIJSON(
            method: "POST", path: "/workspaces/\(workspaceId)/sessions",
            body: ["name": "Local database setup", "engine": "durable"]
        )
        let sessionId = try XCTUnwrap((session["session"] as? [String: Any])?["id"] as? String)
        openSessionDeepLink(id: sessionId)
        waitForAckedSubscription(sessionId: sessionId, level: "full")

        // Trigger a pending single-question ask card with realistic options that allows a custom
        // typed answer. The faux ask suggestion reply also emits "Use PostgreSQL", which the
        // plugin must filter out against the shown option label.
        sendMessage(
            #"faux:tool ask {"questions":[{"id":"db","question":"Which database should we use for local development?","options":[{"value":"pg","label":"Use PostgreSQL"},{"value":"mysql","label":"Use MySQL"}]}]}"#
        )

        let pgOption = app.buttons["ask.option.pg"]
        XCTAssertTrue(pgOption.waitForExistence(timeout: 60), "Ask option Use PostgreSQL did not appear")
        XCTAssertTrue(app.buttons["ask.option.mysql"].exists, "Ask option Use MySQL did not appear")

        let first = app.descendants(matching: .any)["chat.composerSuggestion.0"]
        XCTAssertTrue(first.waitForExistence(timeout: 60), "No ask-scoped suggestion chips appeared above the ask card")
        XCTAssertEqual(first.label, "Use SQLite for local dev")
        XCTAssertEqual(app.descendants(matching: .any)["chat.composerSuggestion.1"].label, "Keep the current setup")
        XCTAssertEqual(app.descendants(matching: .any)["chat.composerSuggestion.2"].label, "Skip this step for now")
        try saveLabScreenshot(name: "ask-suggestions-\(device)-\(theme)-1-chips")

        // Tapping a chip puts the custom answer draft in the composer without sending.
        tap(first, named: "first ask suggestion")
        let composerInput = app.textViews["chat.input"]
        XCTAssertTrue(waitFor(composerInput, value: "Use SQLite for local dev"), "Composer reads \(String(describing: composerInput.value))")
        XCTAssertTrue(waitForNonExistence(first), "Chips stayed visible while the composer held a draft")
        try saveLabScreenshot(name: "ask-suggestions-\(device)-\(theme)-2-tapped")

        // Sending submits the drafted custom answer, never flashes chips back, dismisses the Ask
        // card, and finishes the turn cleanly.
        tap(app.buttons["chat.send"], named: "send drafted ask answer")
        allowAISharingIfAsked()
        XCTAssertTrue(waitFor(composerInput, value: ""), "Composer did not clear after submitting ask answer")
        XCTAssertFalse(first.exists, "Ask suggestion chips flashed back after tapping Send")
        XCTAssertTrue(waitForNonExistence(pgOption, timeout: 30), "Ask card did not dismiss after submitting answer")
        let stopButton = app.buttons["chat.stop"]
        if stopButton.waitForExistence(timeout: 15) {
            XCTAssertTrue(waitForNonExistence(stopButton, timeout: 60), "Turn did not finish after submitting ask answer")
        }
        XCTAssertFalse(first.exists, "Suggestion chips reappeared after ask turn completed")
    }

    private func waitFor(_ element: XCUIElement, value: String, timeout: TimeInterval = 10) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func waitForNonExistence(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func enablePlugin() throws {
        try enablePlugin(named: "composer-suggestions", storeIn: &pluginExtensionId)
    }

    private func enablePlugin(named name: String, storeIn slot: inout String?) throws {
        let listed = try e2eLabAPIJSON(method: "GET", path: "/server/resources/extensions?plugins=true")
        let rows = try XCTUnwrap(listed["extensions"] as? [[String: Any]])
        let row = try XCTUnwrap(rows.first { $0["name"] as? String == name }, "No \(name) row")
        let id = try XCTUnwrap(row["id"] as? String)
        if row["state"] as? String == "on" { return }
        slot = id
        _ = try e2eLabAPIJSON(method: "PUT", path: "/server/resources/extensions/\(id)/enabled", body: ["enabled": true])
    }
}
