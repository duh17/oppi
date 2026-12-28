import XCTest

/// E2E tests for session lifecycle: stopping mid-stream,
/// multi-turn conversations, and switching between sessions.
///
/// Requires the E2E server and local model endpoint to be running.
/// The E2E server harness writes the invite URL to `/tmp/oppi-e2e-invite.txt`.
final class SessionLifecycleE2ETests: E2ETestCase {

    // MARK: - Tests

    @MainActor
    func testStopMidStream() throws {
        createAndEnterSession()

        // Send a prompt that produces a long response
        let chatInput = focusChatInput()
        chatInput.typeText("Write a detailed 500 word essay about the history of computing")

        let sendButton = app.buttons["chat.send"]
        tap(sendButton, named: "send button", timeout: 3)
        allowAISharingIfAsked()

        // Wait for streaming to start
        let stopButton = app.buttons["chat.stop"]
        XCTAssertTrue(
            stopButton.waitForExistence(timeout: 30),
            "Stop button never appeared — streaming did not start"
        )

        // Stop mid-stream
        tap(stopButton, named: "stop button")

        // Verify streaming stopped (stop button disappears)
        let gonePredicate = NSPredicate(format: "exists == false")
        let stopGone = XCTNSPredicateExpectation(predicate: gonePredicate, object: stopButton)
        XCTAssertEqual(
            XCTWaiter.wait(for: [stopGone], timeout: 30), .completed,
            "Stop button did not disappear after tapping stop"
        )

        // Verify composer re-enables
        XCTAssertTrue(
            chatInput.waitForExistence(timeout: 15),
            "Chat input did not reappear after stopping stream"
        )
    }

    @MainActor
    func testSlashCommandSuggestionsRemainAvailableMidTurn() throws {
        createAndEnterSession()
        waitForRequiredSplitStreamCapabilities()
        waitForWebSocketConnected()
        waitForSessionStreamEndpoint()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        waitForAckedSubscription(sessionId: sessionId, level: "full")

        // The active turn comes from the harness, not the real model: a real reply can finish
        // before the checks below run. The harness agent_start moves the server session to busy
        // and only agent_settled clears it, so the turn stays active until this test ends it.
        // The composer is not focused yet: the action row follows focus, so the Stop action is
        // only looked for before the keyboard is up, as after a real send.
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_start"])
        defer {
            _ = try? sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])
            _ = try? sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_settled"])
        }

        let stopButton = app.buttons["chat.stop"]
        XCTAssertTrue(
            waitForElementToExist(stopButton, timeout: 10),
            "Busy state did not reach the composer before checking slash suggestions"
        )

        let chatInput = focusChatInput()
        chatInput.typeText("/")

        let reloadSuggestion = app.buttons
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "/reload"))
            .firstMatch
        XCTAssertTrue(
            reloadSuggestion.waitForExistence(timeout: 10),
            "Slash command suggestions did not appear during the active turn"
        )
        tap(reloadSuggestion, named: "reload slash suggestion")
        XCTAssertEqual(
            chatInput.value as? String,
            "/reload ",
            "Selecting a slash suggestion did not update the active-turn composer"
        )
        XCTAssertTrue(
            app.buttons["chat.busyMode"].exists,
            "Selecting a slash command left active-turn Steering/Follow-up mode"
        )

        chatInput.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8))
        XCTAssertTrue(
            stopButton.waitForExistence(timeout: 3),
            "Stop action did not return after clearing the selected slash command"
        )
        tap(stopButton, named: "stop button")
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_settled"])
        XCTAssertTrue(
            waitForNonExistence(stopButton, timeout: 10),
            "Stop button did not disappear after the harness turn settled"
        )
    }

    @MainActor
    func testBusyModePickerUsesStablePopoverOrderAndSelection() throws {
        createAndEnterSession()
        waitForRequiredSplitStreamCapabilities()
        waitForWebSocketConnected()
        waitForSessionStreamEndpoint()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        waitForAckedSubscription(sessionId: sessionId, level: "full")

        // The busy turn comes from the harness, as in the slash-command case above: a real
        // model can finish its reply before the picker is checked, and the pill leaves with it.
        try sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_start"])
        defer {
            _ = try? sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_end"])
            _ = try? sendE2EHarnessMessage(sessionId: sessionId, ["type": "agent_settled"])
        }

        let stopButton = app.buttons["chat.stop"]
        XCTAssertTrue(
            waitForElementToExist(stopButton, timeout: 10),
            "Busy state did not reach the composer before checking the busy mode picker"
        )

        // The action row that holds the busy-mode pill follows focus.
        focusChatInput()
        let picker = app.buttons["chat.busyMode"]
        tap(picker, named: "busy mode picker", timeout: 5)

        let steering = app.buttons["chat.busyMode.option.steer"]
        let followUp = app.buttons["chat.busyMode.option.followUp"]
        XCTAssertTrue(steering.waitForExistence(timeout: 5), "Steering option did not appear")
        XCTAssertTrue(followUp.waitForExistence(timeout: 5), "Follow-up option did not appear")
        XCTAssertEqual(steering.label, "Steering")
        XCTAssertEqual(followUp.label, "Follow-up")
        XCTAssertLessThan(
            steering.frame.midY,
            followUp.frame.midY,
            "Busy mode picker must keep Steering above Follow-up"
        )
        XCTAssertEqual(steering.value as? String, "Selected")

        tap(followUp, named: "Follow-up busy mode", timeout: 5)
        XCTAssertEqual(picker.value as? String, "Follow-up")
    }

    @MainActor
    func testContextToolbarControlUsesAFullHitTargetAndOpensContext() throws {
        createAndEnterSession()
        sendMessageAndWaitForResponse(localEchoPrompt("CONTEXT_TOOLBAR_LAYOUT_READY"))

        // `/compact` refuses a session whose history fits the runtime's recent-messages
        // budget ("Nothing to compact (session too small)"), so give the summarizer
        // history to cut: two persisted assistant fixtures of about 15k estimated tokens
        // each (a token per four characters), then one more real turn, whose user message
        // is the cut point after them.
        let sessionId = try waitForSessionIdContaining("CONTEXT_TOOLBAR_LAYOUT_READY")
        for index in 0..<2 {
            try sendE2EHarnessMessage(sessionId: sessionId, [
                "type": "message_end",
                "role": "assistant",
                "content": String(repeating: "Seeded history for compaction \(index). ", count: 1875),
                "persist": true,
            ])
        }
        sendMessageAndWaitForResponse(localEchoPrompt("CONTEXT_TOOLBAR_HISTORY_READY"))

        let backButton = app.buttons["chat.toolbar.back"]
        let filesButton = app.buttons["chat.toolbar.files"]
        let outlineButton = app.buttons["chat.toolbar.outline"]
        let contextButton = app.buttons["chat.toolbar.context"]
        for button in [backButton, filesButton, outlineButton, contextButton] {
            XCTAssertTrue(button.waitForExistence(timeout: 10), "Expected chat toolbar control did not appear")
        }

        // Every action control takes the bar's own slot width, and the width is
        // 38 pt on purpose: 44 pt slots squeezed the session title out of an
        // iPhone bar with four controls pinned. Back is not one of them: it sits
        // alone in its own glass circle at the leading edge. The edge tap below
        // proves the whole slot opens Context, so the narrow slot costs no reach.
        for button in [filesButton, outlineButton, contextButton] {
            XCTAssertEqual(
                button.frame.width,
                38,
                accuracy: 0.5,
                "Every action control must keep the bar's 38 pt slot: \(button.identifier)"
            )
        }
        XCTAssertEqual(
            backButton.frame.width,
            36,
            accuracy: 0.5,
            "Back keeps its own 36 pt circle"
        )
        XCTAssertEqual(
            contextButton.frame.height,
            backButton.frame.height,
            accuracy: 0.5,
            "Context toolbar control must fill the bar's control row"
        )
        XCTAssertGreaterThanOrEqual(
            contextButton.frame.height,
            36,
            "Context toolbar control must keep the bar row's full height"
        )

        contextButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
        let contextNavigationBar = app.navigationBars["Session Info"]
        XCTAssertTrue(
            contextNavigationBar.waitForExistence(timeout: 10),
            "A tap near the lower edge of the Context hit target did not open Context"
        )
        tap(contextNavigationBar.buttons["chat.context.close"], named: "Context close button")

        let chatInput = focusChatInput()
        chatInput.typeText("/compact")

        let compactSuggestion = app.buttons
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "/compact"))
            .firstMatch
        XCTAssertTrue(
            compactSuggestion.waitForExistence(timeout: 5) && compactSuggestion.isHittable,
            "Local /compact was not visibly available in inline composer autocomplete"
        )

        chatInput.typeText("\none\ntwo\nthree\nfour")
        let expandButton = app.buttons["chat.expand"]
        XCTAssertTrue(expandButton.waitForExistence(timeout: 5), "Expanded composer button did not appear")
        tap(expandButton, named: "expanded composer button", timeout: 3)

        let expandedEditor = app.textViews["expanded.composer.editor"]
        XCTAssertTrue(expandedEditor.waitForExistence(timeout: 5), "Expanded composer editor did not appear")
        tap(expandedEditor, named: "expanded composer editor")
        // Cmd-A does not select the text (the typed command then lands inside it as
        // `//compactcompact`), so empty the editor with backspaces from the end of the text. The
        // editor fills the screen and the keyboard covers its lower half: tap above the keyboard.
        emptyTextView(
            expandedEditor,
            named: "The expanded composer",
            endTapOffset: CGVector(dx: 0.5, dy: 0.4)
        )
        expandedEditor.typeText("/compact")

        let expandedCompactSuggestion = app.buttons
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "/compact"))
            .firstMatch
        XCTAssertTrue(
            expandedCompactSuggestion.waitForExistence(timeout: 5) && expandedCompactSuggestion.isHittable,
            "Local /compact was not visibly available in expanded composer autocomplete"
        )
        tap(expandedCompactSuggestion, named: "expanded compact suggestion")
        tap(app.buttons["expanded.composer.submit"], named: "expanded compact submit", timeout: 3)

        XCTAssertTrue(
            waitForTimelineTextContaining("Compacting context", timeout: 5)
                || waitForTimelineTextContaining("Context compacted", timeout: 5),
            "Exact /compact did not invoke the local compaction action"
        )
        // The row appears before the server answers; the summary itself is a model call, so
        // completion gets its own ceiling and the seeded history gives it something to keep.
        XCTAssertTrue(
            waitForTimelineTextContaining("Context compacted", timeout: 60),
            "The seeded history never reported a finished compaction"
        )
        XCTAssertFalse(
            waitForTimelineTextContaining("/compact", timeout: 2),
            "Exact /compact was appended as a normal user prompt"
        )
    }

    @MainActor
    func testMultiTurnConversation() throws {
        createAndEnterSession()

        // Turn 1
        sendMessageAndWaitForResponse(localEchoPrompt("TURN_ONE_OK"))
        XCTAssertTrue(
            waitForTimelineTextContaining("TURN_ONE_OK"),
            "TURN_ONE_OK not found in timeline after first turn"
        )

        // Turn 2
        sendMessageAndWaitForResponse(localEchoPrompt("TURN_TWO_OK"))
        XCTAssertTrue(
            waitForTimelineTextContaining("TURN_TWO_OK"),
            "TURN_TWO_OK not found in timeline after second turn"
        )

        // Turn 3
        sendMessageAndWaitForResponse(localEchoPrompt("TURN_THREE_OK"))
        XCTAssertTrue(
            waitForTimelineTextContaining("TURN_THREE_OK"),
            "TURN_THREE_OK not found in timeline after third turn"
        )
    }

    @MainActor
    func testTreeNavigationSwitchesBranchWithoutSummary() throws {
        createAndEnterSession()

        let firstMarker = "TREE_BRANCH_ONE"
        let abandonedMarker = "TREE_BRANCH_TWO"
        sendMessageAndWaitForResponse(localEchoPrompt(firstMarker))
        sendMessageAndWaitForResponse(localEchoPrompt(abandonedMarker))

        let outlineButton = app.buttons["chat.toolbar.outline"]
        tap(outlineButton, named: "session outline toolbar button")
        XCTAssertTrue(
            app.navigationBars["Session Outline"].waitForExistence(timeout: 10),
            "Session outline did not open"
        )

        let treeTab = app.buttons["Tree"]
        tap(treeTab, named: "session tree tab")

        let firstBranchNode = app.buttons
            .matching(NSPredicate(format: "label CONTAINS %@", firstMarker))
            .firstMatch
        XCTAssertTrue(
            firstBranchNode.waitForExistence(timeout: 10),
            "First branch target did not appear in the real session tree"
        )
        tap(firstBranchNode, named: "first branch tree node")

        let switchWithoutSummary = app.buttons["Switch without summary"]
        tap(switchWithoutSummary, named: "switch without summary")

        let outlineNavigationBar = app.navigationBars["Session Outline"]
        let outlineDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: outlineNavigationBar
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [outlineDismissed], timeout: 15),
            .completed,
            "Successful tree navigation did not dismiss the session outline"
        )

        let chatInput = app.textViews["chat.input"]
        XCTAssertTrue(chatInput.waitForExistence(timeout: 10), "Chat input did not return after tree navigation")
        XCTAssertTrue(
            (chatInput.value as? String)?.contains(firstMarker) == true,
            "Tree navigation did not restore the selected user message into the composer"
        )

        let timeline = app.collectionViews["chat.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5), "Chat timeline did not return after tree navigation")
        for marker in [firstMarker, abandonedMarker] {
            let staleTimelineText = timeline.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", marker, marker))
                .firstMatch
            XCTAssertFalse(
                staleTimelineText.exists,
                "Tree navigation left \(marker) in the active timeline instead of rewinding before the selected prompt"
            )
        }
    }

    @MainActor
    func testSessionSwitching() throws {
        // Create session A, then go back and create session B.
        createSession()
        let sessionAId = waitForFocusedSessionId(timeout: 30)
        navigateBackToWorkspace()
        createSession()
        _ = waitForFocusedSessionId(excluding: sessionAId, timeout: 30)

        sendMessageAndWaitForResponse(localEchoPrompt("SESSION_B_MARKER"))
        XCTAssertTrue(
            waitForTimelineTextContaining("SESSION_B_MARKER"),
            "SESSION_B_MARKER not found in session B"
        )

        // Navigate back and enter session A by stable session identifier.
        navigateBackToWorkspace()
        enterSession(id: sessionAId)

        // Verify session B's marker is not in session A
        XCTAssertFalse(
            waitForTimelineTextContaining("SESSION_B_MARKER", timeout: 5),
            "SESSION_B_MARKER leaked into session A"
        )

        // Send a message in session A
        sendMessageAndWaitForResponse(localEchoPrompt("SESSION_A_MARKER"))
        XCTAssertTrue(
            waitForTimelineTextContaining("SESSION_A_MARKER"),
            "SESSION_A_MARKER not found in session A"
        )

        // Confirm session B's marker still absent
        XCTAssertFalse(
            waitForTimelineTextContaining("SESSION_B_MARKER", timeout: 2),
            "SESSION_B_MARKER appeared in session A after sending a message"
        )
    }
}
