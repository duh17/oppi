import XCTest

/// Focused Quick Session coverage kept outside the release gate.
final class QuickSessionE2ETests: E2ETestCase {
    /// The E2E server's model lane (server/e2e/model-lane.ts).
    private static let e2eModel = "opencode-go/deepseek-v4.1-flash"

    override var e2eLaunchesSessionsInboxOnly: Bool { true }

    @MainActor
    func testQuickSessionChoosesWorkspaceModelThinkingAndSendsToChat() throws {
        XCTAssertTrue(
            waitForElementToExist(app.collectionViews["workspace.sessionList"], timeout: 20),
            "Sessions inbox did not appear"
        )

        tap(app.buttons["workspace.quickSession.start"], named: "quick session button")
        let input = app.textViews["chat.input"]
        XCTAssertTrue(waitForElementToExist(input, timeout: 20), "Quick Session input did not appear")

        tap(app.buttons["quickSession.workspacePicker"], named: "quick session workspace picker", timeout: 5)
        let workspaceRow = app.buttons["quickSession.workspace.e2e-workspace"]
        XCTAssertTrue(waitForElementToExist(workspaceRow, timeout: 10), "E2E workspace did not appear in Quick Session picker")
        tap(workspaceRow, named: "e2e workspace quick session row", timeout: 1)
        let expectedWorkspaceId = try e2eWorkspaceId()

        tap(app.buttons["session.toolbar.model"], named: "quick session model picker", timeout: 5)
        let modelSearch = app.searchFields["Search models\u{2026}"]
        if !modelSearch.exists { app.swipeDown() }
        tap(modelSearch, named: "search models")
        modelSearch.typeText("DeepSeek V4.1")
        let selectedModel = Self.e2eModel
        let modelRow = app.descendants(matching: .any)["model.picker.row.\(selectedModel)"].firstMatch
        XCTAssertTrue(waitForElementToExist(modelRow, timeout: 20), "Model picker did not show the E2E DeepSeek model")
        tap(modelRow, named: "E2E DeepSeek model row", timeout: 1)
        XCTAssertTrue(waitForElementToExist(input, timeout: 10), "Quick Session input did not return after model selection")

        tap(app.buttons["session.toolbar.thinking"], named: "quick session thinking menu", timeout: 5)
        assertThinkingMenuRunsFromMaxToLow()
        tap(thinkingOption("high"), named: "High thinking option", timeout: 5)

        let marker = "E2E_QUICK_SESSION_SEND_OK"
        typeIntoTextView(input, text: marker)
        tap(app.buttons["chat.send"], named: "quick session send button", timeout: 5)
        allowAISharingIfAsked()

        let chatInput = app.textViews["chat.input"]
        XCTAssertTrue(waitForElementToExist(chatInput, timeout: 30), "Created chat did not open")
        let sessionId = waitForFocusedSessionId(timeout: 30)
        XCTAssertTrue(waitForTimelineTextContaining(marker, timeout: 30), "Quick Session prompt did not appear in the created chat")

        focusTextView(chatInput)
        XCTAssertTrue(
            app.keyboards.firstMatch.waitForExistence(timeout: 5),
            "Normal chat keyboard did not appear before opening the thinking picker"
        )
        tap(app.buttons["session.toolbar.thinking"], named: "normal chat thinking menu", timeout: 5)
        assertThinkingMenuRunsFromMaxToLow()
        tap(thinkingOption("high"), named: "current High thinking option", timeout: 5)

        let session = try e2eSession(sessionId: sessionId)
        XCTAssertEqual(session["workspaceId"] as? String, expectedWorkspaceId)
        let actualModel = try XCTUnwrap(session["model"] as? String, "Quick Session did not send the selected model override")
        XCTAssertTrue(
            actualModel == selectedModel || selectedModel.hasSuffix("/\(actualModel)"),
            "Quick Session model mismatch. selected=\(selectedModel), actual=\(actualModel)"
        )
        XCTAssertEqual(session["thinkingLevel"] as? String, "high")
    }

    /// A new server has Durable Sessions on, and a device that never chose starts Quick Session
    /// on Durable. `e2e.sh --durable` leaves both as installed, so the session Quick Session
    /// creates is durable without anyone asking for it.
    @MainActor
    func testQuickSessionStartsDurableOnANewServer() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable")
        }
        XCTAssertTrue(
            waitForElementToExist(app.collectionViews["workspace.sessionList"], timeout: 20),
            "Sessions inbox did not appear"
        )
        openQuickSession()
        let enginePill = app.descendants(matching: .any)["quickSession.durableEngine"].firstMatch
        XCTAssertTrue(
            waitForElementToExist(enginePill, timeout: 10),
            "Quick Session shows no engine pill on a server with Durable Sessions on"
        )
        XCTAssertEqual(enginePill.label, "Durable session")

        let marker = "E2E_QS_DEFAULT_ENGINE \(UUID().uuidString.prefix(8))"
        replaceText(in: app.textViews["chat.input"], with: marker)
        tap(app.buttons["chat.send"], named: "quick session send", timeout: 5)
        allowAISharingIfAsked()
        let session = try e2eSession(sessionId: waitForFocusedSessionId(timeout: 30))
        XCTAssertNotNil(session["serverDurable"], "Quick Session's default launch was not durable: \(session)")
    }

    @MainActor
    func testQuickSessionStarSavesPiOrSelectedAgentDefault() throws {
        XCTAssertTrue(waitForElementToExist(app.collectionViews["workspace.sessionList"], timeout: 20))
        let initialModels = try e2eLabAPIJSON(method: "GET", path: "/models")["models"] as? [[String: Any]] ?? []
        let modelId = try XCTUnwrap(
            initialModels.compactMap { $0["id"] as? String }.first { $0 == Self.e2eModel },
            "The isolated E2E server must expose the DeepSeek model lane"
        )
        let originalPiDefault = initialModels.first(where: { $0["isDefault"] as? Bool == true })?["id"] as? String
        XCTAssertNil(originalPiDefault, "The isolated E2E Pi settings must have no default before this test")

        let agentResponse = try e2eLabAPIJSON(method: "POST", path: "/agents", body: [
            "name": "Quick star agent \(UUID().uuidString.prefix(8))",
            "sessionDefaults": ["thinkingLevel": "high"],
        ])
        let agent = try XCTUnwrap(agentResponse["agent"] as? [String: Any])
        let agentId = try XCTUnwrap(agent["id"] as? String)
        openQuickSession()
        tap(app.buttons["quickSession.agentPicker"], named: "choose saved Agent")
        tap(app.buttons["quickSession.agent.\(agentId)"], named: "saved Agent", timeout: 10)
        tap(app.buttons["session.toolbar.model"], named: "Agent model picker")
        let agentModelSearch = app.searchFields["Search models…"]
        if !agentModelSearch.exists { app.swipeDown() }
        tap(agentModelSearch, named: "search for the DeepSeek Agent model")
        agentModelSearch.typeText("DeepSeek V4.1")
        let agentStar = app.buttons["model.picker.star.\(modelId)"]
        if !waitForElementToExist(agentStar, timeout: 5) {
            print("[e2e] Agent model picker accessibility: \(app.debugDescription)")
        }
        XCTAssertTrue(agentStar.exists, "Pinned Agent model star was not accessible")
        tap(agentStar, named: "save Agent default")
        assertModelPickerDismissed()
        let saved = try e2eLabAPIJSON(method: "GET", path: "/agents/\(agentId)")
        let definition = try XCTUnwrap((saved["agent"] as? [String: Any])?["definition"] as? [String: Any])
        let defaults = try XCTUnwrap(definition["sessionDefaults"] as? [String: Any])
        XCTAssertEqual(defaults["model"] as? String, modelId)
        XCTAssertEqual(defaults["thinkingLevel"] as? String, "high")
        let unchangedPiModels = try e2eLabAPIJSON(method: "GET", path: "/models")["models"] as? [[String: Any]] ?? []
        XCTAssertNil(unchangedPiModels.first(where: { $0["isDefault"] as? Bool == true }),
                     "Saving an Agent default must not change Pi's global default")
        dismissQuickSession()

        openQuickSession()
        tap(app.buttons["quickSession.agentPicker"], named: "choose Pi")
        tap(app.buttons["quickSession.agent.pi"], named: "plain Pi", timeout: 10)
        tap(app.buttons["session.toolbar.model"], named: "Pi model picker")
        let piModelSearch = app.searchFields["Search models…"]
        if !piModelSearch.exists { app.swipeDown() }
        tap(piModelSearch, named: "search for the DeepSeek Pi model")
        piModelSearch.typeText("DeepSeek V4.1")
        let piStar = app.buttons["model.picker.star.\(modelId)"]
        if !waitForElementToExist(piStar, timeout: 5) {
            print("[e2e] Pi model picker accessibility: \(app.debugDescription)")
        }
        tap(piStar, named: "save Pi default")
        assertModelPickerDismissed()
        let piModels = try e2eLabAPIJSON(method: "GET", path: "/models")["models"] as? [[String: Any]] ?? []
        XCTAssertEqual(piModels.first(where: { $0["isDefault"] as? Bool == true })?["id"] as? String, modelId)
    }

    @MainActor
    func testQuickSessionDraftSurvivesDismissalAndRelaunch() {
        XCTAssertTrue(
            waitForElementToExist(app.collectionViews["workspace.sessionList"], timeout: 20),
            "Sessions inbox did not appear"
        )

        let marker = "E2E_QUICK_SESSION_RESTORED_\(UUID().uuidString)"
        openQuickSession()
        replaceText(in: app.textViews["chat.input"], with: marker)
        dismissQuickSession()

        openQuickSession()
        XCTAssertEqual(
            app.textViews["chat.input"].value as? String,
            marker,
            "Quick Session draft did not survive overlay dismissal"
        )
        dismissQuickSession()

        app.terminate()
        app.launch()
        XCTAssertTrue(
            waitForElementToExist(app.collectionViews["workspace.sessionList"], timeout: 30),
            "Sessions inbox did not return after relaunch"
        )

        openQuickSession()
        let restoredInput = app.textViews["chat.input"]
        XCTAssertEqual(
            restoredInput.value as? String,
            marker,
            "Quick Session draft did not survive app relaunch"
        )

        replaceText(in: restoredInput, with: "")
        dismissQuickSession()
    }

    /// A sent Quick Session must not come back as the next Quick Session's draft,
    /// whether it started from All Sessions or from a workspace's session list.
    @MainActor
    func testSentQuickSessionDoesNotReturnAsDraft() {
        XCTAssertTrue(
            waitForElementToExist(app.collectionViews["workspace.sessionList"], timeout: 20),
            "Sessions inbox did not appear"
        )

        sendQuickSessionAndReturn("E2E_QS_SENT_FROM_INBOX \(UUID().uuidString.prefix(8))")
        openQuickSession()
        XCTAssertEqual(
            app.textViews["chat.input"].value as? String, "",
            "A message sent from All Sessions came back as the Quick Session draft"
        )
        dismissQuickSession()

        let sessionList = app.collectionViews["workspace.sessionList"]
        sessionList.swipeDown()
        tap(app.buttons["workspace.sidebar.open"], named: "workspace sidebar", timeout: 10)
        tap(app.buttons["workspace.open.e2e-workspace"], named: "E2E workspace", timeout: 10)
        XCTAssertTrue(sessionList.waitForExistence(timeout: 15), "Workspace session list did not appear")

        sendQuickSessionAndReturn("E2E_QS_SENT_FROM_WORKSPACE \(UUID().uuidString.prefix(8))")
        openQuickSession()
        XCTAssertEqual(
            app.textViews["chat.input"].value as? String, "",
            "A message sent from a workspace came back as the Quick Session draft"
        )
        dismissQuickSession()
    }

    @MainActor
    func testTappingTheScrimAboveTheContentClosesQuickSession() {
        XCTAssertTrue(waitForElementToExist(app.collectionViews["workspace.sessionList"], timeout: 20), "Sessions inbox did not appear")

        openQuickSession()
        let overlay = app.buttons["quickSession.overlay"].firstMatch
        XCTAssertTrue(overlay.waitForExistence(timeout: 5), "Quick Session overlay did not appear")
        // The content sits at the bottom, above the keyboard; the top is bare scrim.
        overlay.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()

        let dismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: overlay
        )
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed, "A tap on the scrim did not close Quick Session")
    }

    /// The Incognito pill starts an in-memory session, and leaving its chat
    /// deletes it on the server and from the list.
    @MainActor
    func testIncognitoQuickSessionIsDeletedWhenItsChatCloses() throws {
        let sessionList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(waitForElementToExist(sessionList, timeout: 20), "Sessions inbox did not appear")

        openQuickSession()
        // The toggle trait makes the pill a switch to XCUITest.
        tap(app.switches["quickSession.incognito"], named: "incognito pill", timeout: 5)

        let marker = "E2E_QS_INCOGNITO \(UUID().uuidString.prefix(8))"
        replaceText(in: app.textViews["chat.input"], with: marker)
        tap(app.buttons["chat.send"], named: "quick session send", timeout: 5)
        allowAISharingIfAsked()
        let sessionId = waitForFocusedSessionId(timeout: 30)
        XCTAssertTrue(waitForTimelineTextContaining(marker, timeout: 30), "Incognito prompt did not reach the new chat")
        XCTAssertEqual(try e2eSession(sessionId: sessionId)["ephemeral"] as? Bool, true, "Session was not created incognito")

        tap(app.buttons["chat.toolbar.back"], named: "chat back button", timeout: 5)
        XCTAssertTrue(
            waitForElementToExist(app.buttons["workspace.quickSession.start"], timeout: 10),
            "Did not return to the session list"
        )

        let deadline = Date().addingTimeInterval(20)
        var status = 0
        while Date() < deadline {
            status = try e2eLabAPIBytes(method: "GET", path: "/sessions/\(sessionId)").statusCode
            if status == 404 { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        XCTAssertEqual(status, 404, "Incognito session still exists on the server after its chat closed")
        XCTAssertFalse(
            app.descendants(matching: .any)["session.nav.\(sessionId)"].exists,
            "Incognito session row is still listed after its chat closed"
        )
    }

    /// Sends `text` through Quick Session, waits for the new chat, and goes back
    /// to the session list the Quick Session opened from.
    @MainActor
    private func sendQuickSessionAndReturn(_ text: String) {
        openQuickSession()
        let input = app.textViews["chat.input"]
        replaceText(in: input, with: text)
        tap(app.buttons["chat.send"], named: "quick session send", timeout: 5)
        allowAISharingIfAsked()
        _ = waitForFocusedSessionId(timeout: 30)
        XCTAssertTrue(waitForTimelineTextContaining(text, timeout: 30), "Sent prompt did not reach the new chat")

        tap(app.buttons["chat.toolbar.back"], named: "chat back button", timeout: 5)
        let launcher = app.buttons["workspace.quickSession.start"]
        XCTAssertTrue(waitForElementToExist(launcher, timeout: 10), "Did not return to the session list")
    }

    @MainActor
    private func assertModelPickerDismissed() {
        let title = app.navigationBars["Models"]
        let dismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: title
        )
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 10), .completed)
    }

    @MainActor
    private func openQuickSession() {
        tap(app.buttons["workspace.quickSession.start"], named: "quick session button", timeout: 10)
        XCTAssertTrue(
            waitForElementToExist(app.textViews["chat.input"], timeout: 20),
            "Quick Session input did not appear"
        )
    }

    /// The Quick Session composer grows with a multi-line draft inside its own
    /// overlay (no system sheet), keeps the sessions list behind it inert, and
    /// gives the list back once swiped away.
    @MainActor
    func testQuickSessionComposerGrowthFitsMeasuredContent() throws {
        let sessionsList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(sessionsList.waitForExistence(timeout: 10), "Sessions inbox not visible")

        tap(app.buttons["workspace.quickSession.start"], named: "quick session button")
        defer {
            clearQuickSessionDraft()
            dismissQuickSessionSheetIfNeeded()
        }

        let chatInput = app.textViews["chat.input"]
        XCTAssertTrue(chatInput.waitForExistence(timeout: 10), "Quick Session input not visible")
        // Clear first, then assert: a draft an earlier case left behind must not fail this one,
        // and the assertion still proves the clear worked.
        clearQuickSessionDraft()
        XCTAssertEqual(chatInput.value as? String, "", "Clearing the Quick Session draft left text in the composer")
        let overlay = app.buttons["quickSession.overlay"].firstMatch
        XCTAssertTrue(overlay.waitForExistence(timeout: 5), "Quick Session overlay not visible")
        XCTAssertFalse(
            sessionsList.isHittable,
            "Modal Quick Session must make the background sessions hierarchy inert"
        )
        XCTAssertFalse(app.buttons["Sheet Grabber"].exists, "Quick Session should not use a system sheet container")
        let initialInputHeight = chatInput.frame.height

        focusTextView(chatInput)
        chatInput.typeText("first quick session line\nsecond quick session line\nthird quick session line")

        let multilineExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let element = object as? XCUIElement else { return false }
                return element.frame.height > initialInputHeight + 20
            },
            object: chatInput
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [multilineExpectation], timeout: 10),
            .completed,
            "Quick Session input did not grow for multiline content"
        )
        XCTAssertFalse(app.buttons["Sheet Grabber"].exists, "Multiline growth restored the system sheet container")

        // Quick Session saves its draft on every edit and restores it on the next open, so the
        // next case would start with these lines already typed.
        clearQuickSessionDraft()
        dismissQuickSessionSheetIfNeeded()
        XCTAssertTrue(
            sessionsList.waitForExistence(timeout: 5),
            "Swiping down on Quick Session must restore the sessions accessibility hierarchy"
        )
        let launchButton = app.buttons["workspace.quickSession.start"]
        XCTAssertTrue(
            launchButton.waitForExistence(timeout: 5) && launchButton.isHittable,
            "Dismissing Quick Session must restore its launch control to the interactive hierarchy"
        )
    }

    /// In compact height (landscape iPhone) with the keyboard up, the composer
    /// stays above the keyboard and its controls scroll into reach.
    @MainActor
    func testQuickSessionComposerScrollsInCompactHeight() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer {
            clearQuickSessionDraft()
            dismissQuickSessionSheetIfNeeded()
            XCUIDevice.shared.orientation = .portrait
        }

        let sessionsList = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(sessionsList.waitForExistence(timeout: 10), "Sessions inbox not visible")
        tap(app.buttons["workspace.quickSession.start"], named: "quick session button")

        let input = app.textViews["chat.input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10), "Quick Session input not visible in compact height")
        clearQuickSessionDraft()
        XCTAssertEqual(input.value as? String, "", "Clearing the Quick Session draft left text in the composer")
        tap(input, named: "quick session input", timeout: 5)
        input.typeText("one\ntwo\nthree\nfour\nfive\nsix")

        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "Keyboard not visible in compact height")
        let viewport = app.scrollViews["quickSession.viewport"].firstMatch
        XCTAssertTrue(viewport.waitForExistence(timeout: 5), "Bounded Quick Session viewport not visible")
        // Read once: the keyboard does not move, but its element drops out of the accessibility
        // tree for a moment after a scroll gesture.
        let keyboardTop = keyboard.frame.minY
        XCTAssertLessThanOrEqual(
            input.frame.maxY,
            keyboardTop + 1,
            "Compact-height composer input must stay above the keyboard"
        )

        // The destination row (workspace picker) sits above the composer. With the software
        // keyboard up the viewport is shorter than its content, so the picker can be scrolled out
        // of view; the swipe up only attempts to push it away (from the viewport's middle it may
        // land on the composer's text view instead), and the drag down reverses whatever scrolled.
        // With a hardware keyboard (the simulator hides the software one once it has seen one)
        // the content fits, nothing scrolls, and the picker stays put. Both end with the picker
        // hittable at a settled frame, above the keyboard.
        let workspacePicker = app.buttons["quickSession.workspacePicker"]
        viewport.swipeUp()
        XCTAssertTrue(workspacePicker.waitForExistence(timeout: 5), "Workspace picker missing after scrolling")
        for _ in 0..<3 where !waitForSettledHittable(workspacePicker, timeout: 1.5) {
            dragViewportDown(viewport)
        }
        XCTAssertTrue(
            waitForSettledHittable(workspacePicker, timeout: 1.5),
            "Compact-height fallback must allow scrolling to the composer controls"
        )
        XCTAssertLessThanOrEqual(
            workspacePicker.frame.maxY,
            keyboardTop + 1,
            "Scrolled composer controls must remain above the keyboard"
        )
        XCTAssertFalse(app.buttons["Sheet Grabber"].exists, "Compact fallback must not restore a system sheet")
    }

    /// Scrolls the viewport back toward its top. The drag starts on the controls row at the
    /// bottom of the viewport: a swipe from its middle lands on the composer's own text view,
    /// which scrolls its text instead and leaves the viewport where it is.
    @MainActor
    private func dragViewportDown(_ viewport: XCUIElement) {
        let start = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92))
        let end = viewport.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.6))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    /// Empties the open Quick Session composer, if there is one with text in it.
    @MainActor
    private func clearQuickSessionDraft() {
        let input = app.textViews["chat.input"]
        guard input.exists, !(input.value as? String ?? "").isEmpty else { return }
        emptyTextView(input, named: "The Quick Session draft")
    }

    /// Swipes an open Quick Session away, if one is up.
    @MainActor
    private func dismissQuickSessionSheetIfNeeded() {
        let overlay = app.buttons["quickSession.overlay"].firstMatch
        guard overlay.waitForExistence(timeout: 1) else { return }
        let start = overlay.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let end = overlay.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    @MainActor
    private func dismissQuickSession() {
        let overlay = app.buttons["quickSession.overlay"].firstMatch
        XCTAssertTrue(overlay.waitForExistence(timeout: 5), "Quick Session overlay did not appear")
        let start = overlay.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let end = overlay.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        start.press(forDuration: 0.05, thenDragTo: end)

        let dismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: overlay
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [dismissed], timeout: 5),
            .completed,
            "Quick Session did not dismiss"
        )
    }

    @MainActor
    private func replaceText(in element: XCUIElement, with text: String) {
        focusTextView(element)
        let currentValue = element.value as? String ?? ""
        if !currentValue.isEmpty {
            element.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: currentValue.count))
        }
        if !text.isEmpty {
            element.typeText(text)
        }
        XCTAssertEqual(element.value as? String, text)
    }

    @MainActor
    private func assertThinkingMenuRunsFromMaxToLow() {
        // The E2E model is DeepSeek V4.1 Flash, whose Pi metadata maps only Max,
        // High, and Low; the picker shows exactly the levels it advertises.
        let expectedOptions = [
            (id: "max", label: "Max"),
            (id: "high", label: "High"),
            (id: "low", label: "Low"),
        ]
        let options = expectedOptions.map { thinkingOption($0.id) }
        for (option, expected) in zip(options, expectedOptions) {
            XCTAssertTrue(
                option.waitForExistence(timeout: 5),
                "Thinking option \(expected.label) did not appear"
            )
            XCTAssertEqual(option.label, expected.label)
        }
        for (upper, lower) in zip(options, options.dropFirst()) {
            XCTAssertLessThan(
                upper.frame.midY,
                lower.frame.midY,
                "Thinking menu must run from Max at the top to Low at the bottom"
            )
        }
    }

    private func thinkingOption(_ level: String) -> XCUIElement {
        app.buttons["session.toolbar.thinking.option.\(level)"]
    }

    @MainActor
    private func typeIntoTextView(_ element: XCUIElement, text: String) {
        focusTextView(element)
        element.typeText(text)
    }

    @MainActor
    private func focusTextView(_ element: XCUIElement) {
        tap(element, named: "text input", timeout: 5)
        let focusPredicate = NSPredicate(format: "hasKeyboardFocus == true")
        if !focusPredicate.evaluate(with: element) {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        }
        let deadline = Date().addingTimeInterval(5)
        while !focusPredicate.evaluate(with: element) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertTrue(focusPredicate.evaluate(with: element), "Text input did not gain keyboard focus")
    }
}

/// Message launcher must not sit under a pushed chat, including the interactive
/// pop that previously turned a composer tap into Quick Session.
final class QuickSessionCoveredLauncherE2ETests: E2ETestCase {
    private var rootId = ""
    private var childId = ""

    override var e2eLaunchesSessionsInboxOnly: Bool { true }
    override var e2eAutoCreatesSessionOnLaunch: Bool { false }
    override var e2eRequiresFreshLaunch: Bool { true }

    override func seedE2EFixtures() throws {
        let workspaceId = try e2eWorkspaceId()
        let response = try e2eLabAPIJSON(
            method: "POST",
            path: "/e2e/ui/fixtures/session-threads",
            body: [
                "workspaceId": workspaceId,
                "sessions": [
                    [
                        "key": "root",
                        "name": "Covered launcher root",
                        "status": "stopped",
                        "createdAtOffsetMs": -120_000,
                        "lastActivityOffsetMs": -60_000,
                        "messageCount": 1,
                    ],
                    [
                        "key": "child",
                        "parentKey": "root",
                        "name": "Covered launcher child",
                        "status": "stopped",
                        "createdAtOffsetMs": -90_000,
                        "lastActivityOffsetMs": -30_000,
                        "messageCount": 1,
                    ],
                ],
            ]
        )
        let ids = try XCTUnwrap(response["sessionIds"] as? [String: String])
        rootId = try XCTUnwrap(ids["root"])
        childId = try XCTUnwrap(ids["child"])
    }

    @MainActor
    func testCoveredListsOmitQuickSessionLauncherUntilBack() throws {
        let inbox = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(inbox.waitForExistence(timeout: 20), "All Sessions did not appear")
        let rootRow = app.descendants(matching: .any)["session.nav.\(rootId)"]
        XCTAssertTrue(
            waitForSeededRow(rootRow, in: inbox),
            "Root session row missing for \(rootId). \(visibleControlIDs())"
        )
        tap(rootRow, named: "root session row")
        assertChatPushedWithoutLauncher(from: "all sessions")
        assertComposerBandTapDoesNothing(whileChatPushedFrom: "all sessions")
        returnToInbox()
        assertLauncherTapOpensQuickSession(on: "all sessions")
        dismissQuickSessionOverlay()

        // A child row of an expanded thread covers the list the same way.
        let thread = app.buttons["thread.nav.\(rootId)"]
        XCTAssertTrue(revealSessionRow(thread, in: inbox), "Thread strip missing")
        thread.tap()
        // A thread with nothing live opens with its stopped members listed directly: the strip's
        // chevron is its only fold, so there is no separate Stopped row to open first. The
        // expansion lands through an animated snapshot apply: wait for the row beside the strip.
        let childRow = app.descendants(matching: .any)["session.nav.\(childId)"]
        XCTAssertTrue(childRow.waitForExistence(timeout: 15), "Expanding the thread did not list its child")
        XCTAssertTrue(revealSessionRow(childRow, in: inbox), "Child row did not scroll into reach")
        assertLauncherPresent(on: "expanded thread")
        childRow.tap()
        assertChatPushedWithoutLauncher(from: "expanded thread")
        assertComposerBandTapDoesNothing(whileChatPushedFrom: "expanded thread")
        returnToInbox()
        assertLauncherTapOpensQuickSession(on: "expanded thread")
    }

    @MainActor
    private func assertChatPushedWithoutLauncher(from source: String) {
        XCTAssertTrue(
            app.buttons["chat.toolbar.files"].waitForExistence(timeout: 20),
            "Chat did not open from \(source)"
        )
        let launcher = app.buttons["workspace.quickSession.start"]
        XCTAssertFalse(launcher.exists, "Message launcher visible while chat from \(source) is pushed")
        XCTAssertFalse(app.buttons["quickSession.overlay"].exists, "Quick Session opened with the chat from \(source)")
    }

    @MainActor
    private func assertLauncherPresent(on surface: String) {
        let launcher = app.buttons["workspace.quickSession.start"]
        XCTAssertTrue(launcher.waitForExistence(timeout: 8), "Message launcher missing on \(surface)")
        XCTAssertTrue(launcher.isHittable, "Message launcher not hittable on \(surface)")
    }

    /// The composer band is where a covered launcher used to land. Chat must
    /// still be pushed, and the tap must not open Quick Session.
    @MainActor
    private func assertComposerBandTapDoesNothing(whileChatPushedFrom source: String) {
        XCTAssertTrue(app.buttons["chat.toolbar.files"].exists, "Chat was not pushed before the composer-band tap from \(source)")
        let composer = app.coordinate(withNormalizedOffset: CGVector(dx: 0.425, dy: 0.94))
        composer.tap()
        let overlay = app.buttons["quickSession.overlay"]
        XCTAssertFalse(
            overlay.waitForExistence(timeout: 2),
            "Composer-band tap opened Quick Session while chat from \(source) was still pushed"
        )
        XCTAssertTrue(
            app.buttons["chat.toolbar.files"].exists,
            "Composer-band tap left the chat pushed from \(source)"
        )
        XCTAssertFalse(
            app.buttons["workspace.quickSession.start"].exists,
            "Message launcher visible while chat from \(source) stayed pushed"
        )
    }

    /// A completed return must restore a launcher that still opens Quick Session.
    @MainActor
    private func assertLauncherTapOpensQuickSession(on surface: String) {
        let launcher = app.buttons["workspace.quickSession.start"]
        XCTAssertTrue(launcher.waitForExistence(timeout: 8), "Message launcher missing on \(surface) after returning")
        XCTAssertTrue(launcher.isHittable, "Message launcher not hittable on \(surface) after returning")
        launcher.tap()
        XCTAssertTrue(
            app.buttons["quickSession.overlay"].waitForExistence(timeout: 8),
            "Tap after returning to \(surface) did not open Quick Session"
        )
    }

    @MainActor
    private func dismissQuickSessionOverlay() {
        let overlay = app.buttons["quickSession.overlay"]
        XCTAssertTrue(overlay.waitForExistence(timeout: 5), "Quick Session overlay missing before dismiss")
        let start = overlay.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let end = overlay.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        start.press(forDuration: 0.05, thenDragTo: end)
        let dismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: overlay
        )
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed, "Quick Session did not dismiss")
    }

    /// Fixture sessions are stored before launch. Scroll to the row by its id, retry while the
    /// first snapshot may have raced an empty store, and expand today's stopped group if it is
    /// collapsed. The 30 seconds bound the whole wait, scrolling included.
    @MainActor
    private func waitForSeededRow(_ row: XCUIElement, in list: XCUIElement) -> Bool {
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if revealSessionRow(row, in: list, timeout: max(1, deadline.timeIntervalSinceNow)) { return true }
            let collapsed = app.buttons.matching(
                NSPredicate(format: "identifier BEGINSWITH %@ AND value == %@",
                            "workspace.sessionList.", "Collapsed")
            ).firstMatch
            if collapsed.exists {
                collapsed.tap()
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }
        return row.exists
    }

    @MainActor
    private func visibleControlIDs() -> String {
        let ids = app.descendants(matching: .any)
            .allElementsBoundByIndex
            .prefix(40)
            .map { "\($0.identifier)" }
            .filter { !$0.isEmpty }
        return ids.joined(separator: ", ")
    }

    @MainActor
    private func returnToInbox() {
        for _ in 0..<4 {
            if app.collectionViews["workspace.sessionList"].exists,
               !app.buttons["chat.toolbar.files"].exists {
                return
            }
            if app.buttons["chat.toolbar.back"].exists {
                app.buttons["chat.toolbar.back"].tap()
            } else if app.navigationBars.buttons["Back"].exists {
                app.navigationBars.buttons["Back"].tap()
            } else {
                break
            }
        }
        XCTAssertTrue(app.collectionViews["workspace.sessionList"].waitForExistence(timeout: 10), "All Sessions did not return")
    }
}
