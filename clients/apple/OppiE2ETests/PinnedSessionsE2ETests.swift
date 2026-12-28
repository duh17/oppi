import XCTest

/// Pinned sessions at the top of the session lists, against the real server. Three
/// workspaces hold a long-lived lead with its crew of Agent sessions, an idle helper, and the
/// day's other work; the lead and the helper are pinned through the API. All Sessions lists
/// them first, once each, the lead's crew waiting in its closed thread strip until the strip opens
/// it under the pinned row, and a workspace's list pins only its own. A session pinned from its row's swipe moves into Pinned, and Unpin from
/// its pinned row's swipe puts it back; Edit's reorder control moves a pin. Run through
/// `clients/apple/scripts/e2e.sh --native` (iPad: `OPPI_SIM_DEVICE_PROFILE=ipad`).
@MainActor
final class PinnedSessionsE2ETests: E2ETestCase {
    nonisolated(unsafe) private var sessionIds: [String: String] = [:]

    override var e2eLaunchesSessionsInboxOnly: Bool { true }
    override var e2eAutoCreatesSessionOnLaunch: Bool { false }
    // An outcome before the launch reads as seen: the idle sessions read Idle, not Done.
    override var e2eRequiresFreshLaunch: Bool { true }
    /// The iPad's sidebar beside the list, as the iPad mini shows it held sideways.
    override var e2eOrientation: UIDeviceOrientation {
        UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
    }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", "dark",
        ]
        // Two one-time cards can stand above Pinned and push Your Turn below the fold: the one about Pi Roam,
        // on every Oppi server, and the push card, due once sessions earlier cases left finish or ask. Start
        // with both closed (`RoamMoveNotice`, `PushDiscovery`, by the server's fingerprint).
        do {
            let fingerprint = try E2ELabServerContext.serverFingerprint()
            application.launchArguments += [
                "-dev.chenda.Oppi.push.discovery.\(fingerprint)", "closed",
                "-dev.chenda.Oppi.roamMove.closed", "(\"\(fingerprint)\")",
            ]
        } catch {
            XCTFail("The lab invite names no server fingerprint: \(error)")
        }
    }

    override func seedE2EFixtures() throws {
        let oppi = try createLabWorkspace(named: "oppi")
        let notebook = try createLabWorkspace(named: "notebook")
        let kiwi = try createLabWorkspace(named: "kiwi")
        let minute = 60_000.0
        let sessions: [[String: Any]] = [
            Self.session("lead", "Build 60: App Store release lead", "busy", oppi, agent: "🧭",
                         created: -300 * minute, activity: -0.3 * minute, cost: 41.8, messages: 312),
            Self.session("worker", "Worker: pinned sessions in the lists", "busy", oppi, parent: "lead", agent: "🛠️",
                         created: -40 * minute, activity: -0.1 * minute, cost: 6.12, messages: 96),
            Self.session("reviewer", "Reviewer: land queue batch 412", "busy", oppi, parent: "lead", agent: "🔬",
                         created: -12 * minute, activity: -0.5 * minute, cost: 2.4, messages: 41),
            Self.session("fold", "Worker: one fold row for threads and pins", "stopped", oppi, parent: "lead", agent: "🛠️",
                         created: -180 * minute, activity: -120 * minute, cost: 5.3, messages: 88),
            Self.session("qa", "QA: iPad mini recording", "stopped", oppi, parent: "lead", agent: "🎬",
                         created: -150 * minute, activity: -100 * minute, cost: 1.9, messages: 37),
            Self.session("scout", "Scout: friction scan", "stopped", oppi, parent: "lead", agent: "🔎",
                         created: -240 * minute, activity: -210 * minute, cost: 0.8, messages: 22),
            Self.session("paneFix", "Fix the iPad pane divider drag", "ready", oppi,
                         created: -120 * minute, activity: -25 * minute, cost: 3.1, messages: 58),
            Self.session("retro", "Build 59 retrospective notes", "stopped", oppi,
                         created: -360 * minute, activity: -240 * minute, cost: 2.2, messages: 47),
            Self.session("nashi", "Nashi", "ready", notebook, agent: "🌿",
                         created: -20 * 1_440 * minute, activity: -180 * minute, cost: 18.2, messages: 640),
            Self.session("week", "Plan the week", "stopped", notebook,
                         created: -420 * minute, activity: -300 * minute, cost: 0.6, messages: 12),
            Self.session("cider", "Cider: market week check-in", "busy", kiwi, agent: "🧺",
                         created: -15 * minute, activity: -1 * minute, cost: 0.9, messages: 18),
            Self.session("press", "Plan the cider run", "ready", kiwi,
                         created: -90 * minute, activity: -45 * minute, cost: 1.4, messages: 26),
            Self.session("tally", "Import crate tallies", "stopped", kiwi,
                         created: -500 * minute, activity: -420 * minute, cost: 0.3, messages: 9),
        ]
        let response = try e2eLabAPIJSON(
            method: "POST",
            path: "/e2e/ui/fixtures/session-threads",
            body: ["workspaceId": oppi, "nowMs": Date().timeIntervalSince1970 * 1_000, "sessions": sessions]
        )
        sessionIds = try XCTUnwrap(response["sessionIds"] as? [String: String], "Session fixture ids missing")
        for key in ["lead", "nashi"] {
            _ = try e2eLabAPIJSON(method: "POST", path: "/pins", body: ["target": ["kind": "session", "id": try id(key)]])
        }
    }

    override func tearDownWithError() throws {
        // Pins outlive a case on the shared server; leave none behind.
        if let revision = try? e2eLabAPIJSON(method: "GET", path: "/pins")["revision"] as? Int {
            _ = try? e2eLabAPIJSON(method: "PUT", path: "/pins", body: ["baseRevision": revision, "pins": [Any]()])
        }
        sessionIds = [:]
        try super.tearDownWithError()
    }

    func testPinnedSessionsLeadAllSessionsAndTheirWorkspacesList() throws {
        let lead = try id("lead")
        let nashi = try id("nashi")
        let list = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(list.buttons["workspace.sessionList.pinned.edit"].waitForExistence(timeout: 20), "Pinned shows, with its Edit")
        let leadRow = list.buttons["session.nav.\(lead)"]
        let nashiRow = list.buttons["session.nav.\(nashi)"]
        let yourTurn = list.staticTexts["Your Turn"]
        XCTAssertTrue(leadRow.waitForExistence(timeout: 20) && nashiRow.exists && yourTurn.exists, "the pinned rows and Your Turn")
        XCTAssertLessThan(leadRow.frame.minY, nashiRow.frame.minY, "pin order")
        XCTAssertLessThan(nashiRow.frame.maxY, yourTurn.frame.minY, "Pinned comes before Your Turn")
        XCTAssertEqual(list.buttons.matching(identifier: "session.nav.\(lead)").count, 1, "the lead is listed once")
        XCTAssertEqual(list.buttons.matching(identifier: "session.nav.\(nashi)").count, 1, "the helper is listed once")
        // The lead's strip starts closed: its crew is listed nowhere, so Your Turn stays on the first screen.
        let strip = list.buttons["thread.nav.\(lead)"]
        let worker = list.buttons["session.nav.\(try id("worker"))"]
        XCTAssertEqual(strip.value as? String, "Collapsed", "the lead's thread strip starts closed")
        XCTAssertFalse(worker.exists, "the crew is listed nowhere until the strip opens")
        XCTAssertLessThan(yourTurn.frame.maxY, list.frame.maxY, "Your Turn is on the first screen")
        beat(2)
        try saveLabScreenshot(name: "pinned-all-sessions")

        // The strip opens the crew under the pinned lead, above Your Turn.
        tap(strip, named: "the pinned lead's thread strip")
        XCTAssertTrue(worker.waitForExistence(timeout: 10), "the lead's working child lists under it")
        XCTAssertTrue(waitUntil { worker.frame.maxY < yourTurn.frame.minY && worker.frame.minY > leadRow.frame.minY },
                      "the crew lists in Pinned, under the lead")
        beat(2)

        // A workspace's list pins only its own sessions.
        revealSplitSidebarIfNeeded(in: app)
        let openOppi = app.buttons["workspace.open.oppi"]
        // Held sideways, the iPad mini's sidebar lists its places down to Workspaces, and the
        // workspace rows wait below, out of sight until the list scrolls.
        if !waitUntil(timeout: 3, { openOppi.exists && openOppi.isHittable }) {
            app.collectionViews["workspace.sidebar.scroll"].swipeUp()
        }
        XCTAssertTrue(waitUntil { openOppi.exists && openOppi.isHittable }, "the oppi workspace in the sidebar")
        openOppi.coordinate(withNormalizedOffset: CGVector(dx: 0.90, dy: 0.50)).tap()
        let workspaceList = app.collectionViews["workspace.sessionList"]
        let paneFix = workspaceList.buttons["session.nav.\(try id("paneFix"))"]
        XCTAssertTrue(paneFix.waitForExistence(timeout: 20), "the oppi workspace's own sessions")
        XCTAssertTrue(workspaceList.buttons["workspace.sessionList.pinned.edit"].exists, "its Pinned")
        XCTAssertTrue(workspaceList.buttons["session.nav.\(lead)"].exists, "the lead runs in oppi")
        XCTAssertFalse(workspaceList.buttons["session.nav.\(try id("worker"))"].exists, "its strip starts closed here too")
        XCTAssertFalse(workspaceList.buttons["session.nav.\(nashi)"].exists, "the helper runs in notebook")
        beat(2)
        try saveLabScreenshot(name: "pinned-workspace-oppi")
    }

    func testPinASessionFromItsSwipeThenUnpinIt() throws {
        let paneFix = try id("paneFix")
        let list = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(list.buttons["workspace.sessionList.pinned.edit"].waitForExistence(timeout: 20), "Pinned shows")
        let row = list.buttons["session.nav.\(paneFix)"]
        let yourTurn = list.staticTexts["Your Turn"]
        XCTAssertTrue(revealSessionRow(row, in: list), "the session's row")
        XCTAssertGreaterThan(row.frame.minY, yourTurn.frame.minY, "it starts in Your Turn")
        beat(2)

        row.swipeLeft()
        beat(0.8)
        tap(app.buttons["Pin"], named: "swipe Pin", timeout: 5)
        XCTAssertTrue(waitForPins { $0.contains(paneFix) }, "the server keeps the row's pin")
        XCTAssertTrue(waitUntil { row.exists && yourTurn.exists && row.frame.maxY < yourTurn.frame.minY },
                      "the row moves up into Pinned")
        XCTAssertEqual(list.buttons.matching(identifier: "session.nav.\(paneFix)").count, 1, "and is listed once")
        beat(2)

        row.swipeLeft()
        beat(0.8)
        tap(app.buttons["Unpin"], named: "swipe Unpin", timeout: 5)
        XCTAssertTrue(waitForPins { !$0.contains(paneFix) }, "the server drops the pin")
        XCTAssertTrue(waitUntil { row.exists && yourTurn.exists && row.frame.minY > yourTurn.frame.minY },
                      "the row goes back to Your Turn")
        beat(2)
    }

    /// Edit's reorder control moves a pin, to the top too, and Done saves the order on the server.
    func testEditMovesAPinToTheTop() throws {
        let lead = try id("lead")
        let nashi = try id("nashi")
        let list = app.collectionViews["workspace.sessionList"]
        let edit = list.buttons["workspace.sessionList.pinned.edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 20), "Pinned shows, with its Edit")
        let leadRow = list.buttons["session.nav.\(lead)"]
        let nashiRow = list.buttons["session.nav.\(nashi)"]
        XCTAssertTrue(leadRow.waitForExistence(timeout: 20) && nashiRow.exists, "the pinned rows")
        beat()

        tap(edit, named: "Pinned's Edit")
        XCTAssertTrue(waitUntil { edit.label == "Done" }, "Edit turns into Done")
        beat()
        // A row's reorder control sits at its trailing edge: the helper's goes onto the lead's
        // row, near its top. Above the row is Pinned's header, where a drop moves nothing.
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: list.frame.maxX - 24, dy: nashiRow.frame.midY))
        let end = origin.withOffset(CGVector(dx: list.frame.maxX - 24, dy: leadRow.frame.minY + leadRow.frame.height * 0.2))
        start.press(forDuration: 0.6, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.6)
        XCTAssertTrue(waitUntil { nashiRow.frame.minY < leadRow.frame.minY }, "the helper moves above the lead")
        beat()
        tap(edit, named: "Pinned's Done")
        XCTAssertTrue(waitForPins { $0 == [nashi, lead] }, "Done saves the new order")
        XCTAssertTrue(waitUntil { edit.label == "Edit" && nashiRow.frame.minY < leadRow.frame.minY }, "the order stays")
        beat(2)
    }

    // MARK: Helpers

    private func id(_ key: String) throws -> String {
        try XCTUnwrap(sessionIds[key], "Fixture session \(key) was not seeded")
    }

    private static func session(
        _ key: String,
        _ name: String,
        _ status: String,
        _ workspaceId: String,
        parent: String? = nil,
        agent: String? = nil,
        created: Double,
        activity: Double,
        cost: Double,
        messages: Int
    ) -> [String: Any] {
        var session: [String: Any] = [
            "key": key, "name": name, "status": status, "workspaceId": workspaceId,
            "createdAtOffsetMs": created, "lastActivityOffsetMs": activity,
            "model": "anthropic/claude-opus-5-5", "cost": cost, "messageCount": messages,
            "contextTokens": 180_000, "contextWindow": 1_000_000,
        ]
        if let parent { session["parentKey"] = parent }
        // An Agent's session draws the Agent's icon; the launch names it, so no Agent record is needed.
        if let agent {
            session["agentId"] = "agent-\(key)"
            session["agentIcon"] = ["kind": "emoji", "value": agent]
        }
        return session
    }

    /// The pinned session ids satisfy `condition` within `timeout`.
    private func waitForPins(timeout: TimeInterval = 10, _ condition: ([String]) -> Bool) -> Bool {
        waitUntil(timeout: timeout) {
            let pins = (try? self.e2eLabAPIJSON(method: "GET", path: "/pins")["pins"] as? [[String: Any]]) ?? []
            return condition(pins.compactMap { ($0["target"] as? [String: Any])?["id"] as? String })
        }
    }

    /// Lets a recorded run show each state before the next interaction.
    private func beat(_ seconds: TimeInterval = 1.5) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
