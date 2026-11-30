import XCTest

/// Durable subagents on the scripted faux model (`server/src/e2e-faux-provider.ts`): the parent
/// spawns a background child whose task runs a ticking `bash`, then answers with the streamed
/// faux reply, so the child stays busy for about twenty seconds.
///
/// Run with `e2e.sh --native --durable --faux-model`; skipped otherwise.
@MainActor
final class DurableSubagentE2ETests: E2ETestCase {
    private static let liveAssistantPrefix = "chat.timeline.assistant.pi.live-"
    private static let replyStart = "Durable faux reply to"
    /// A child's row on the subagents chat view's page, under Working.
    private static let workingRowPrefix = "screen.subagents.list.working."
    private static let childTailPrefix = "chat.timeline.childTail."
    /// Ticks once a second for fourteen seconds, inside bash's fifteen-second foreground window.
    private static let childTask = "faux:bash for i in $(seq 1 14); do echo tick $i; sleep 1; done"

    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    func testOpeningChildFromPillStreamsItLive() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }

        createSession()
        waitForWebSocketConnected()
        let parentId = waitForFocusedSessionId(timeout: 20)
        waitForAckedSubscription(sessionId: parentId, level: "full")
        sendMessage("faux:subagent kid \(Self.childTask)")

        // The page lists the child once its Session is bound.
        openSubagentsPage(timeout: 30)
        let childRow = workingRow()
        XCTAssertTrue(childRow.waitForExistence(timeout: 15), "The page did not list the child")
        let childId = String(childRow.identifier.dropFirst(Self.workingRowPrefix.count))
        try saveLabScreenshot(name: "durable-subagent-pill")

        tap(childRow, named: "child row on the subagents page")
        XCTAssertEqual(waitForFocusedSessionId(childId, timeout: 20), childId, "The child did not open")
        waitForAckedSubscription(sessionId: childId, level: "full")

        // Still busy when opened: its bash output keeps arriving, then its reply streams live.
        let timeline = app.collectionViews["chat.timeline"]
        XCTAssertTrue(
            timelineShows(timeline, "faux:bash", timeout: 15),
            "The child's task did not show"
        )
        try saveLabScreenshot(name: "durable-subagent-child-busy")
        let liveReply = timeline.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", Self.liveAssistantPrefix)
        ).firstMatch
        XCTAssertTrue(
            waitForElementToExist(liveReply, timeout: 40),
            "The child's reply never streamed as a live row"
        )
        XCTAssertTrue(app.buttons["chat.stop"].exists, "The child was not running while its reply streamed")
        try saveLabScreenshot(name: "durable-subagent-child-streaming")
    }

    /// What a background child is doing shows on its row of the open subagents page, not under
    /// the spawn row, and the page follows it again after a reconnect while the child still works.
    func testBackgroundChildActivityShowsOnItsRowAcrossAReconnect() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }

        createSession()
        waitForWebSocketConnected()
        let parentId = waitForFocusedSessionId(timeout: 20)
        waitForAckedSubscription(sessionId: parentId, level: "full")
        sendMessage("faux:subagent kid \(Self.childTask)")

        openSubagentsPage(timeout: 30)
        let childRow = workingRow()
        XCTAssertTrue(childRow.waitForExistence(timeout: 15), "The page did not list the child")
        // The row's subtitle is what the child is doing: its running bash call.
        XCTAssertTrue(
            waitForValue(of: childRow, containing: "Running bash", timeout: 20),
            "The row did not show the child's running bash call: \(elementValue(childRow))"
        )
        // The spawn call returned, so nothing hangs under its row.
        let timeline = app.collectionViews["chat.timeline"]
        let tail = timeline.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", Self.childTailPrefix)
        ).firstMatch
        XCTAssertFalse(tail.exists, "A background child's tail showed under its spawn row")
        try saveLabScreenshot(name: "durable-subagent-tail-pill")

        // The parent's own turn ends while the child still works; an idle app closes its
        // socket on background, and foreground opens a new one.
        waitForTurnToEnd(timeout: 40)
        _ = try backgroundAndActivate(after: e2eLifecycleSnapshot(), scenario: "durable_subagent_busy", cycle: 1)
        waitForWebSocketConnected()
        XCTAssertEqual(waitForFocusedSessionId(parentId), parentId)
        waitForAckedSubscription(sessionId: parentId, level: "full")

        // The child's answer streams after its bash call: its latest line, on the new socket.
        openSubagentsPage(timeout: 15)
        XCTAssertTrue(
            waitForCondition(timeout: 40) {
                let value = self.elementValue(childRow)
                return value.contains(Self.replyStart) || value.contains("This answer comes from")
            },
            "The row did not show the child's streaming answer after the reconnect: \(elementValue(childRow))"
        )
        try saveLabScreenshot(name: "durable-subagent-tail-pill-after-reconnect")
    }

    /// A child the parent waits on shows its live tail under the running spawn row, and tapping
    /// the tail opens the child.
    func testForegroundChildLiveTailShowsUnderItsToolRowAndOpensTheChild() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }

        createSession()
        waitForWebSocketConnected()
        let parentId = waitForFocusedSessionId(timeout: 20)
        waitForAckedSubscription(sessionId: parentId, level: "full")
        sendMessage("faux:subagent-wait kid \(Self.childTask)")

        let timeline = app.collectionViews["chat.timeline"]
        let tail = timeline.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", Self.childTailPrefix)
        ).firstMatch
        XCTAssertTrue(waitForElementToExist(tail, timeout: 30), "No live tail under the waiting spawn row")
        XCTAssertTrue(
            waitForValue(of: tail, containing: "$ for i in", timeout: 20),
            "The tail did not show the child's running bash call: \(elementValue(tail))"
        )
        try saveLabScreenshot(name: "durable-subagent-tail-foreground")

        tap(tail, named: "foreground child live tail")
        let childId = waitForFocusedSessionId(excluding: parentId, timeout: 20)
        XCTAssertNotEqual(childId, parentId, "Tapping the tail did not open the child")
        waitForAckedSubscription(sessionId: childId, level: "full")
        XCTAssertTrue(
            timelineShows(timeline, "faux:bash", timeout: 15),
            "The opened session is not the child running the task"
        )
        try saveLabScreenshot(name: "durable-subagent-foreground-child-opened")
    }

    /// A long task brief opened on a working child's tail is read from its top: the card stays where
    /// the reader opened it while the child's bash output and reply arrive below.
    func testOpenedTaskCardHoldsWhileTheChildWorks() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }

        createSession()
        waitForWebSocketConnected()
        let parentId = waitForFocusedSessionId(timeout: 20)
        waitForAckedSubscription(sessionId: parentId, level: "full")
        let brief = (1...10).map { step in
            "\(step). Step \(step) of the brief: verify the finding before acting, keep the data rules, "
                + "never read the real database, and report what ran with the exact command and its result."
        }.joined(separator: "\\n\\n")
        let ticks = "faux:bash for i in $(seq 1 14); do echo tick $i; sleep 1; done"
        sendMessage("faux:subagent brief-reader You are working in your own git worktree.\\n\\n\(brief)\\n\(ticks)")

        // The faux model streams the spawn call's long task at its token rate before the child exists.
        openSubagentsPage(timeout: 120)
        let openChild = workingRow()
        XCTAssertTrue(openChild.waitForExistence(timeout: 15), "The page did not list the child")
        let childId = String(openChild.identifier.dropFirst(Self.workingRowPrefix.count))
        tap(openChild, named: "child row on the subagents page")
        XCTAssertEqual(waitForFocusedSessionId(childId, timeout: 20), childId, "The child did not open")
        waitForAckedSubscription(sessionId: childId, level: "full")

        let timeline = app.collectionViews["chat.timeline"]
        let header = timeline.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@", "chat.agent-message.", ".header")
        ).firstMatch
        XCTAssertTrue(waitForElementToExist(header, timeout: 15), "The child's task card did not show")
        // The chevron end: the sender's name in the middle opens the parent.
        header.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertTrue(waitForValue(of: header, containing: "Expanded", timeout: 5), "The task card did not open")
        RunLoop.current.run(until: Date().addingTimeInterval(1))

        // The chat landed on its tail, so the reader opened the brief there. Its top stays put while
        // the child's bash finishes and its reply streams below.
        XCTAssertTrue(app.buttons["chat.stop"].exists, "The child stopped before the reader opened the brief")
        let readingY = header.frame.minY
        XCTAssertTrue(
            readingY >= timeline.frame.minY && readingY < timeline.frame.midY,
            "The opened brief's top is not near the top of the chat: \(readingY)"
        )
        try saveLabScreenshot(name: "task-card-hold-top")
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            XCTAssertEqual(
                header.exists ? header.frame.minY : .nan, readingY, accuracy: 2,
                "The task card moved while the child worked"
            )
        }
        XCTAssertTrue(app.buttons["chat.stop"].exists, "The child stopped before the check ended")
        try saveLabScreenshot(name: "task-card-hold-after")

        // Below the brief, the child's work kept arriving.
        for _ in 0..<4 { timeline.swipeUp(velocity: .fast) }
        XCTAssertTrue(timelineShows(timeline, Self.replyStart, timeout: 10), "The child's reply did not arrive below the brief")
        try saveLabScreenshot(name: "task-card-hold-tail")
    }

    private func elementValue(_ element: XCUIElement) -> String {
        element.exists ? (element.value as? String) ?? "" : ""
    }

    private func waitForValue(of element: XCUIElement, containing text: String, timeout: TimeInterval) -> Bool {
        waitForCondition(timeout: timeout) { self.elementValue(element).contains(text) }
    }

    private func waitForCondition(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return condition()
    }

    private func waitForTurnToEnd(timeout: TimeInterval) {
        let stopped = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: app.buttons["chat.stop"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: timeout), .completed, "The parent's turn did not end")
    }

    private func timelineShows(_ timeline: XCUIElement, _ text: String, timeout: TimeInterval) -> Bool {
        let match = timeline.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        ).firstMatch
        return waitForElementToExist(match, timeout: timeout)
    }

    /// Opens the subagents chat view's drawer from its pill, unless it is open.
    private func openSubagentsPage(timeout: TimeInterval) {
        let drawer = app.descendants(matching: .any)["extension-strip-aboveEditor-drawer-view-subagents"]
        if drawer.waitForExistence(timeout: 0.5) { return }
        let pill = app.descendants(matching: .any)["extension-strip-aboveEditor-pill-view-subagents"]
        XCTAssertTrue(pill.waitForExistence(timeout: timeout), "The Subagents pill did not appear")
        tap(pill, named: "Subagents pill", timeout: timeout)
        XCTAssertTrue(drawer.waitForExistence(timeout: 10), "The Subagents drawer did not open")
    }

    /// The first child row under Working on the subagents page.
    private func workingRow() -> XCUIElement {
        app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND NOT (identifier ENDSWITH '.action' OR identifier ENDSWITH '.detail')",
            Self.workingRowPrefix
        )).firstMatch
    }
}
