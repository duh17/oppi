import XCTest

/// The background jobs view, a process manager for what one durable chat started, against the real
/// server on the scripted faux model, with real processes on the server's Mac: a `sleep`, a small
/// HTTP server on a free port of every interface beside one on loopback only, and a job that
/// fails. The **Jobs** pill counts what runs and the failure nobody opened; its drawer lists each
/// job with its CPU, memory and ports, opens the reachable port at the server's own host in the
/// browser (never the device's localhost) and says the loopback one is localhost only, stops one
/// job and kills the other's process, each after a confirmation, and clears what finished, which
/// takes the pill away.
///
/// Run with `e2e.sh --native --durable --faux-model` (iPad: `OPPI_SIM_DEVICE_PROFILE=ipad`);
/// skipped otherwise.
@MainActor
final class JobsViewE2ETests: E2ETestCase {
    private static let pill = "extension-strip-aboveEditor-pill-view-background-jobs"
    private static let drawer = "extension-strip-aboveEditor-drawer-view-background-jobs"
    private static let page = "screen.background-jobs.list"

    nonisolated(unsafe) private var jobsExtensionId: String?

    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", "dark",
        ]
    }

    override func tearDownWithError() throws {
        // The plugin outlives a case on the shared server; leave it off, as it ships.
        if let id = jobsExtensionId {
            _ = try? e2eLabAPIJSON(method: "PUT", path: "/server/resources/extensions/\(id)/enabled", body: ["enabled": false])
        }
        try super.tearDownWithError()
    }

    func testJobsPillListsStopsKillsAndClearsTheChatsProcesses() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"

        let workspaceId = try createLabWorkspace(named: "Jobs Lab")
        try enableJobs()
        let session = try e2eLabAPIJSON(
            method: "POST", path: "/workspaces/\(workspaceId)/sessions",
            body: ["name": "Dev server", "engine": "durable"]
        )
        let sessionId = try XCTUnwrap((session["session"] as? [String: Any])?["id"] as? String)
        openSessionDeepLink(id: sessionId)
        waitForAckedSubscription(sessionId: sessionId, level: "full")

        // Three background jobs: a sleep, an HTTP server on a port the system picks, one that fails.
        sendMessageAndWaitForResponse(#"faux:tool background_job {"action":"start","command":"sleep 300"}"#)
        sendMessageAndWaitForResponse(
            #"faux:tool background_job {"action":"start","command":"python3 -m http.server 0 --bind 127.0.0.1 & exec python3 -m http.server 0 --bind 0.0.0.0"}"#
        )
        sendMessageAndWaitForResponse(
            #"faux:tool background_job {"action":"start","command":"echo building; echo 'error: no config' >&2; exit 1"}"#
        )

        let pill = app.descendants(matching: .any)[Self.pill]
        XCTAssertTrue(pill.waitForExistence(timeout: 60), "The Jobs pill did not appear")
        XCTAssertTrue(waitFor(pill, valueContains: "2 running \u{00B7} 1 failed"), "Pill reads \(String(describing: pill.value))")
        try saveLabScreenshot(name: "jobs-\(device)-1-pill")

        // The drawer lists both running jobs with their usage; the failure is seen now.
        tap(pill, named: "Jobs pill")
        XCTAssertTrue(app.descendants(matching: .any)[Self.drawer].waitForExistence(timeout: 10), "The jobs drawer did not open")
        let sleeper = app.buttons["\(Self.page).running.bash-1"]
        let server = app.buttons["\(Self.page).running.bash-2"]
        XCTAssertTrue(sleeper.waitForExistence(timeout: 15), "The sleep is not listed")
        XCTAssertTrue(waitFor(sleeper, valueContains: "%"), "No CPU on the sleep: \(String(describing: sleeper.value))")
        XCTAssertTrue(waitFor(sleeper, valueContains: "MB"), "No memory on the sleep: \(String(describing: sleeper.value))")
        XCTAssertTrue(waitFor(server, valueContains: "\u{00B7} :"), "No port on the server: \(String(describing: server.value))")
        XCTAssertTrue(waitFor(pill, valueContains: "2 running"), "Pill reads \(String(describing: pill.value))")
        XCTAssertFalse((pill.value as? String ?? "").contains("failed"), "Opened, the failure is seen")
        try saveLabScreenshot(name: "jobs-\(device)-2-running")

        // The server's detail: its output, its process with Kill, its port, its full output.
        tap(app.buttons["\(Self.page).running.bash-2.detail"], named: "server detail")
        // The server's port rows: a button for a port another device can open, text otherwise.
        let portButtons = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "\(Self.page).running.bash-2.port"
        ))
        let open = portButtons.firstMatch
        // Two processes make the detail taller than the drawer: scroll it to the port rows.
        let page = app.collectionViews["\(Self.page).list"].firstMatch
        let opened = reveal(open, in: page)
        try saveLabScreenshot(name: "jobs-\(device)-3-detail")
        let rows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "\(Self.page).running.bash-2."))
            .allElementsBoundByIndex.map { "\($0.elementType.rawValue) \($0.identifier) '\($0.label)'" }
        XCTAssertTrue(opened, "The server's reachable port has no Open button: \(rows)")
        XCTAssertFalse(open.label.contains("localhost"), "Open names the device's localhost: \(open.label)")
        let loopback = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'localhost only'")).firstMatch
        XCTAssertTrue(loopback.waitForExistence(timeout: 15), "The loopback port is not marked localhost only")
        XCTAssertTrue(open.label.hasPrefix("Open "), "The reachable port reads \(open.label)")
        XCTAssertEqual(portButtons.count, 1, "Only the reachable port opens")

        // Open <host>:PORT opens the page on the server's Mac: its directory listing.
        let address = open.label.replacingOccurrences(of: "Open ", with: "")
        tap(open, named: open.label)
        let listing = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Directory listing'")).firstMatch
        XCTAssertTrue(listing.waitForExistence(timeout: 20), "\(address) did not load in the browser")
        try saveLabScreenshot(name: "jobs-\(device)-4-browser")
        // Back to the chat: a browser sheet closes; a pane beside the chat stays.
        let browser = app.otherElements["inAppBrowser.view"]
        if browser.exists {
            let close = [app.buttons["Close"], app.buttons["Done"]].first { $0.exists }
            if let close { tap(close, named: "browser Close") } else { browser.swipeDown(velocity: .fast) }
            let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: browser)
            XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 10), .completed, "The browser did not close")
        }
        if !app.descendants(matching: .any)[Self.drawer].waitForExistence(timeout: 5) { tap(pill, named: "Jobs pill again") }
        // The server's detail scrolled the sleep's row away: back to the top.
        XCTAssertTrue(reveal(sleeper, in: page), "Back from the browser, the jobs are not listed")

        // Stop asks, then the sleep ends: SIGTERM.
        tap(app.buttons["\(Self.page).running.bash-1.action"], named: "Stop")
        // The confirmation is a popover, which lists its button twice: take the first.
        let stop = app.buttons["\(Self.page).running.bash-1.action.confirm"].firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 10), "Stop did not ask first")
        try saveLabScreenshot(name: "jobs-\(device)-5-stop-confirm")
        tap(stop, named: "Stop confirm")
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: sleeper)
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 20), .completed, "The stopped job still runs")

        // Kill, from the server's detail, asks again, then ends its process: SIGKILL.
        if !app.buttons["\(Self.page).running.bash-2.detail"].exists { XCTFail("The server is no longer listed") }
        // Its detail stays open; its output may have pushed its processes' rows away.
        let kill = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier ENDSWITH '.action'", "\(Self.page).running.bash-2.pid"
        )).firstMatch
        XCTAssertTrue(reveal(kill, in: page), "The server's process has no Kill")
        tap(kill, named: "Kill")
        let confirmKill = app.buttons[kill.identifier + ".confirm"].firstMatch
        XCTAssertTrue(confirmKill.waitForExistence(timeout: 10), "Kill did not ask first")
        try saveLabScreenshot(name: "jobs-\(device)-6-kill-confirm")
        tap(confirmKill, named: "Kill confirm")
        let killed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: server)
        XCTAssertEqual(XCTWaiter.wait(for: [killed], timeout: 20), .completed, "The killed server is still listed")
        XCTAssertTrue(waitFor(pill, valueContains: "3 finished"), "Pill reads \(String(describing: pill.value))")

        // Finished is folded: its header unfolds it to each job's end, then Clear Finished.
        let finished = app.descendants(matching: .any)["\(Self.page).finished"].firstMatch
        XCTAssertTrue(reveal(finished, in: page), "No Finished section")
        try saveLabScreenshot(name: "jobs-\(device)-7-finished-folded")
        tap(finished, named: "Finished header")
        let clear = app.buttons["\(Self.page).finished.clear"]
        XCTAssertTrue(reveal(clear, in: page), "Finished did not unfold")
        XCTAssertTrue(app.buttons["\(Self.page).finished.bash-3"].exists, "The failed job is not under Finished")
        try saveLabScreenshot(name: "jobs-\(device)-8-finished")
        tap(clear, named: "Clear Finished")
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: pill)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 20), .completed, "With nothing left, the pill stays")
        try saveLabScreenshot(name: "jobs-\(device)-9-cleared")
    }

    /// One running job and **Finished**, folded: with the drawer open the composer keeps its place,
    /// with the keyboard down and up, and the drawer stands above it. The running row's chevron
    /// opens its detail in place, and the drawer stays open. Screenshots:
    /// `/tmp/oppi-screenshots/jobs-<device>-drawer*.png`.
    func testRunningJobsChevronOpensItsDetailAboveTheComposer() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"

        let workspaceId = try createLabWorkspace(named: "Jobs Drawer Lab")
        try enableJobs()
        let session = try e2eLabAPIJSON(
            method: "POST", path: "/workspaces/\(workspaceId)/sessions",
            body: ["name": "Long build", "engine": "durable"]
        )
        let sessionId = try XCTUnwrap((session["session"] as? [String: Any])?["id"] as? String)
        openSessionDeepLink(id: sessionId)
        waitForAckedSubscription(sessionId: sessionId, level: "full")
        sendMessageAndWaitForResponse(#"faux:tool background_job {"action":"start","command":"sleep 300"}"#)
        sendMessageAndWaitForResponse(#"faux:tool background_job {"action":"start","command":"echo built"}"#)

        let pill = app.descendants(matching: .any)[Self.pill]
        XCTAssertTrue(pill.waitForExistence(timeout: 60), "The Jobs pill did not appear")
        XCTAssertTrue(waitFor(pill, valueContains: "1 running"), "Pill reads \(String(describing: pill.value))")
        let composer = app.textViews["chat.input"]
        XCTAssertTrue(composer.waitForExistence(timeout: 30), "No composer")
        let atRest = composer.frame

        tap(pill, named: "Jobs pill")
        let drawer = app.descendants(matching: .any)[Self.drawer]
        XCTAssertTrue(drawer.waitForExistence(timeout: 10), "The jobs drawer did not open")
        let sleeper = app.buttons["\(Self.page).running.bash-1"]
        XCTAssertTrue(sleeper.waitForExistence(timeout: 15), "The sleep is not listed")
        let finished = app.descendants(matching: .any)["\(Self.page).finished"].firstMatch
        XCTAssertTrue(finished.waitForExistence(timeout: 15), "No Finished section")
        try saveLabScreenshot(name: "jobs-\(device)-drawer")
        assertComposer(composer, keepsItsPlace: atRest, under: drawer, "With the drawer open")

        // The chevron opens the sleep's detail under its row: its output, its process, Full output.
        tap(app.buttons["\(Self.page).running.bash-1.detail"], named: "sleep chevron")
        let full = app.buttons["\(Self.page).running.bash-1.output"]
        let list = app.collectionViews["\(Self.page).list"].firstMatch
        XCTAssertTrue(reveal(full, in: list), "The sleep's detail did not open")
        XCTAssertTrue(drawer.exists, "The drawer closed")
        XCTAssertEqual(
            app.buttons["\(Self.page).running.bash-1.detail"].value as? String, "Expanded", "The chevron does not say Expanded"
        )
        try saveLabScreenshot(name: "jobs-\(device)-drawer-detail")
        assertComposer(composer, keepsItsPlace: atRest, under: drawer, "With the detail open")

        try assertDrawerKeepsAboveTheRaisedComposer(
            composer, drawer: drawer, pill: pill, screenshot: "jobs-\(device)-drawer-keyboard"
        )
    }

    /// Scrolls the drawer's page until `element` is on screen: the list loads only the rows it shows,
    /// and an open detail can be taller than the drawer. Up first, then down.
    private func reveal(_ element: XCUIElement, in page: XCUIElement) -> Bool {
        if element.waitForExistence(timeout: 5), element.isHittable { return true }
        for up in [true, true, true, false, false, false, false, false, false] {
            if up { page.swipeUp(velocity: .slow) } else { page.swipeDown(velocity: .slow) }
            if element.waitForExistence(timeout: 2), element.isHittable { return true }
        }
        return false
    }

    private func waitFor(_ element: XCUIElement, valueContains text: String, timeout: TimeInterval = 30) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", text), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func enableJobs() throws {
        let listed = try e2eLabAPIJSON(method: "GET", path: "/server/resources/extensions?plugins=true")
        let rows = try XCTUnwrap(listed["extensions"] as? [[String: Any]])
        let row = try XCTUnwrap(rows.first { $0["name"] as? String == "background-jobs" }, "No background-jobs row")
        let id = try XCTUnwrap(row["id"] as? String)
        jobsExtensionId = id
        _ = try e2eLabAPIJSON(method: "PUT", path: "/server/resources/extensions/\(id)/enabled", body: ["enabled": true])
    }
}
