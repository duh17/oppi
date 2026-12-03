import XCTest

/// The subagents view of a durable chat against the real server on the scripted faux model: the
/// parent spawns a child that works (`sleep 300`), one that fails, and one that asks, then a
/// second working child later, so the two working rows count different times. The **Subagents**
/// pill counts them; its page lists Needs You and Working with what each child is doing, stops a
/// working child from its row's swipe after a confirmation, dismisses the failure, and a row opens its child.
///
/// Run with `e2e.sh --native --durable --faux-model` (iPad: `OPPI_SIM_DEVICE_PROFILE=ipad`);
/// skipped otherwise. Screenshots: `/tmp/oppi-screenshots/subagents-<device>-*.png`.
@MainActor
final class SubagentsViewE2ETests: E2ETestCase {
    private static let pill = "extension-strip-aboveEditor-pill-view-subagents"
    private static let drawer = "extension-strip-aboveEditor-drawer-view-subagents"
    private static let page = "screen.subagents.list"

    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", "dark",
        ]
    }

    func testSubagentsPillListsStopsDismissesAndOpensChildren() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let shot = { (name: String) throws in _ = try self.saveLabScreenshot(name: "subagents-\(device)-\(name)") }

        createSession()
        waitForWebSocketConnected()
        let parentId = waitForFocusedSessionId(timeout: 20)
        waitForAckedSubscription(sessionId: parentId, level: "full")
        sendMessage(
            "faux:subagents worker faux:bash sleep 300"
                + " || broken faux:fail Bad request: the provider refused the tool schema"
                + " || asker faux:ask Retag the vendored slice, or build a new target?"
        )

        // The pill says the most urgent thing: the failure, in red.
        let pill = app.descendants(matching: .any)[Self.pill]
        XCTAssertTrue(pill.waitForExistence(timeout: 90), "The Subagents pill did not appear")
        XCTAssertTrue(waitFor(pill, valueContains: "1 failed", timeout: 90), "Pill reads \(String(describing: pill.value))")

        // A second working child, spawned once the parent's turns end, so it has worked less long,
        // as a saved Agent with an emoji icon: its row leads with the icon.
        let agentName = "Fox \(UUID().uuidString.prefix(6))"
        _ = try e2eLabAPIJSON(
            method: "POST", path: "/agents",
            body: [
                "name": agentName, "icon": ["kind": "emoji", "value": "\u{1F98A}"],
                "capabilities": ["tools": ["read", "bash"], "ask": true, "plugins": [String](), "mcp": [String: Any]()],
            ]
        )
        waitForTurnToEnd(timeout: 180)
        sendMessage(
            #"faux:tool subagent {"action":"spawn","name":"second-worker","task":"faux:bash sleep 300","agent":""#
                + agentName + #""}"#
        )
        dismissTip()
        try shot("0-pill")

        // The page: Needs You (the failure with Dismiss, the question with Stop), and Working.
        tap(pill, named: "Subagents pill")
        XCTAssertTrue(app.descendants(matching: .any)[Self.drawer].waitForExistence(timeout: 10), "The drawer did not open")
        let list = app.collectionViews["\(Self.page).list"].firstMatch
        let worker = row("working", "worker")
        let second = row("working", "second-worker")
        let broken = row("needs-you", "broken")
        let asker = row("needs-you", "asker")
        XCTAssertTrue(broken.waitForExistence(timeout: 15), "The failed child is not under Needs You")
        XCTAssertTrue(asker.waitForExistence(timeout: 15), "The asking child is not under Needs You")
        XCTAssertTrue(waitFor(broken, valueContains: "refused the tool schema"), "Failed row reads \(String(describing: broken.value))")
        XCTAssertTrue(waitFor(asker, valueContains: "Retag the vendored slice"), "Asking row reads \(String(describing: asker.value))")
        try shot("1-needs-you")
        XCTAssertTrue(waitForRow(second, in: list, timeout: 90), "The second working child is not listed")
        XCTAssertTrue(reveal(worker, in: list), "The working child is not listed")
        // What each working child is doing, live: its running tool, then the job it waits on.
        XCTAssertTrue(
            waitFor(worker, valueContains: "sleep 300", timeout: 60) || waitFor(worker, valueContains: "Running bash", timeout: 5),
            "Working row reads \(String(describing: worker.value))"
        )
        XCTAssertTrue(waitFor(second, valueContains: "Working"), "Second row reads \(String(describing: second.value))")
        XCTAssertTrue(app.buttons["\(worker.identifier).action"].exists, "The working child has no Stop")
        try shot("2-page")
        try saveElementShot(app.descendants(matching: .any)[Self.drawer], name: "subagents-\(device)-3-working-closeup")

        // Scrolled, the drawer's open button goes with the page's first header: nothing covers a
        // row, and the rows' own controls take their taps.
        list.swipeUp(velocity: .slow)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        try saveElementShot(app.descendants(matching: .any)[Self.drawer], name: "subagents-\(device)-3b-scrolled")
        let drawerControls = [app.buttons["chatView.menu.fullScreen"], app.buttons["chatView.menu.openInPane"]]
        let rowButtons = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "\(Self.page).")).allElementsBoundByIndex
        for control in drawerControls where control.exists && control.isHittable {
            for button in rowButtons where button.exists && button.isHittable {
                XCTAssertFalse(control.frame.intersects(button.frame), "\(control.identifier) covers \(button.identifier)")
            }
        }

        // Its detail: the session id, selectable to copy.
        tap(app.buttons["\(second.identifier).detail"], named: "second worker detail")
        // The session id, as selectable text: under the row, below the drawer's fold on a phone.
        let secondId = String(second.identifier.dropFirst("\(Self.page).working.".count))
        let sessionLine = app.textViews.matching(NSPredicate(format: "value == %@", secondId)).firstMatch
        // Below the row: scroll down to it, as far as the page goes.
        for _ in 0..<6 where !sessionLine.waitForExistence(timeout: 2) {
            list.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(sessionLine.exists, "The detail has no session id")
        try shot("4-detail")
        XCTAssertTrue(reveal(app.buttons["\(second.identifier).detail"], in: list), "The detail's chevron scrolled away")
        tap(app.buttons["\(second.identifier).detail"], named: "second worker detail again")

        // Stop, from the row's swipe, asks first, then the child's session stops, as the app's own
        // Stop stops a session. Its `sleep 300` is a background job, which a session's Stop leaves
        // running to wake it: until that job ends, the child still waits on it under Working.
        XCTAssertTrue(reveal(worker, in: list), "The working child scrolled away")
        // Read now: a child stopped before its bash call went to the background leaves Working.
        let workerRow = worker.identifier
        let workerId = String(workerRow.dropFirst("\(Self.page).working.".count))
        XCTAssertTrue(app.buttons["\(workerRow).action"].exists, "The working child has no Stop button")
        worker.swipeLeft()
        let stop = swipeAction("Stop")
        XCTAssertTrue(stop.waitForExistence(timeout: 10), "The working child's swipe offers no Stop")
        try shot("5a-stop-swipe")
        tap(stop, named: "swiped Stop")
        let confirm = app.buttons["\(workerRow).actions.stop.confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10), "Stop did not ask first")
        try shot("5-stop-confirm")
        tap(confirm, named: "Stop confirm")
        let deadline = Date().addingTimeInterval(30)
        var status = ""
        while Date() < deadline {
            status = (try? e2eSession(sessionId: workerId)["status"] as? String) ?? ""
            if status == "stopped" { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        XCTAssertEqual(status, "stopped", "Stop did not stop the child's session")
        let secondStatus = try e2eSession(sessionId: secondId)["status"] as? String
        XCTAssertNotEqual(secondStatus, "stopped", "Stop reached another child")
        try shot("5b-stopped")

        // Dismiss: the failure leaves Needs You, and the pill says the next most urgent thing. The
        // button itself on screen: a row cut by the drawer's top edge is hittable below its button.
        XCTAssertTrue(reveal(broken, in: list), "The failed child scrolled away")
        let dismiss = app.buttons["\(broken.identifier).action"]
        XCTAssertTrue(reveal(dismiss, in: list), "The failure's Dismiss scrolled away")
        tap(dismiss, named: "Dismiss")
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: broken)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 20), .completed, "The failure is still under Needs You")
        XCTAssertTrue(waitFor(pill, valueContains: "1 needs you"), "Pill reads \(String(describing: pill.value))")
        XCTAssertFalse((pill.value as? String ?? "").contains("failed"), "The dismissed failure still counts")
        try shot("6-dismissed")

        // A row opens its child.
        let childId = secondId
        XCTAssertTrue(reveal(second, in: list), "The second working child scrolled away")
        tap(second, named: "second worker row")
        XCTAssertEqual(waitForFocusedSessionId(childId, timeout: 20), childId, "The child did not open")
        try shot("7-child")
    }

    /// One working child and **Recent**, folded, with the one that finished: with the drawer open
    /// the composer keeps its place, with the keyboard down and up, and the drawer stands above
    /// it. Screenshots: `/tmp/oppi-screenshots/subagents-<device>-drawer*.png`.
    func testDrawerStandsAboveTheComposer() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"

        createSession()
        waitForWebSocketConnected()
        let parentId = waitForFocusedSessionId(timeout: 20)
        waitForAckedSubscription(sessionId: parentId, level: "full")
        sendMessage("faux:subagents worker faux:bash sleep 300 || helper Name one prime number.")

        // The helper answers and finishes: one child works on, the other is Recent.
        let pill = app.descendants(matching: .any)[Self.pill]
        XCTAssertTrue(pill.waitForExistence(timeout: 90), "The Subagents pill did not appear")
        XCTAssertTrue(waitFor(pill, valueContains: "1 working", timeout: 120), "Pill reads \(String(describing: pill.value))")
        waitForTurnToEnd(timeout: 180)
        dismissTip()
        let composer = app.textViews["chat.input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 30), "No composer")
        let atRest = composer.frame

        tap(pill, named: "Subagents pill")
        let drawer = app.descendants(matching: .any)[Self.drawer]
        XCTAssertTrue(drawer.waitForExistence(timeout: 10), "The drawer did not open")
        XCTAssertTrue(row("working", "worker").waitForExistence(timeout: 15), "The working child is not listed")
        let recent = app.descendants(matching: .any)["\(Self.page).recent"].firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 30), "No Recent section")
        try saveLabScreenshot(name: "subagents-\(device)-drawer")
        assertComposer(composer, keepsItsPlace: atRest, under: drawer, "With the drawer open")
        try assertDrawerKeepsAboveTheRaisedComposer(
            composer, drawer: drawer, pill: pill, screenshot: "subagents-\(device)-drawer-keyboard"
        )
    }

    /// The page's row for the child `name` in `section`.
    private func row(_ section: String, _ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "\(Self.page).\(section).", name
        )).firstMatch
    }

    /// A row's swipe action, by its title: a button of the list's own, beside the page's ones.
    private func swipeAction(_ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(
            format: "label == %@ AND NOT (identifier BEGINSWITH %@)", title, "\(Self.page)."
        )).firstMatch
    }

    /// Scrolls the drawer's page until `element` is on screen: the list loads only the rows it
    /// shows. Up first, then down.
    private func reveal(_ element: XCUIElement, in page: XCUIElement) -> Bool {
        if element.waitForExistence(timeout: 2), element.isHittable { return true }
        for up in [true, true, true, false, false, false, false, false, false] {
            if up { page.swipeUp(velocity: .slow) } else { page.swipeDown(velocity: .slow) }
            if element.waitForExistence(timeout: 2), element.isHittable { return true }
        }
        return false
    }

    /// Waits for a row that is still coming, scrolling for it now and then.
    private func waitForRow(_ element: XCUIElement, in page: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if reveal(element, in: page) { return true }
        }
        return false
    }

    private func dismissTip() {
        let tip = app.buttons["feature-tip.dismiss"]
        if tip.waitForExistence(timeout: 2), tip.isHittable { tip.tap() }
    }

    private func waitFor(_ element: XCUIElement, valueContains text: String, timeout: TimeInterval = 30) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", text), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func waitForTurnToEnd(timeout: TimeInterval) {
        let stopped = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: app.buttons["chat.stop"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: timeout), .completed, "The parent's turn did not end")
    }

    /// `element` alone, saved beside the full screenshots.
    private func saveElementShot(_ element: XCUIElement, name: String) throws {
        let screenshot = element.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let directory = URL(fileURLWithPath: "/tmp/oppi-screenshots", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try screenshot.pngRepresentation.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
    }
}
