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

    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    /// iPhone in dark, iPad in light: a run on each covers both themes.
    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", UIDevice.current.userInterfaceIdiom == .pad ? "light" : "dark",
        ]
    }

    override func tearDownWithError() throws {
        // The plugin outlives a case on the shared server; leave it off, as it ships.
        if let id = pluginExtensionId {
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

    private func waitFor(_ element: XCUIElement, value: String, timeout: TimeInterval = 10) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func waitForNonExistence(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func enablePlugin() throws {
        let listed = try e2eLabAPIJSON(method: "GET", path: "/server/resources/extensions?plugins=true")
        let rows = try XCTUnwrap(listed["extensions"] as? [[String: Any]])
        let row = try XCTUnwrap(rows.first { $0["name"] as? String == "composer-suggestions" }, "No composer-suggestions row")
        let id = try XCTUnwrap(row["id"] as? String)
        pluginExtensionId = id
        _ = try e2eLabAPIJSON(method: "PUT", path: "/server/resources/extensions/\(id)/enabled", body: ["enabled": true])
    }
}
