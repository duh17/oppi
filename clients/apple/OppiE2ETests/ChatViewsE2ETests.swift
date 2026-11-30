import XCTest

/// A chat view (`example-board`) against the real server on the scripted faux model: in a durable
/// chat with the board turned on, the board's tool adds items, and the **Board** pill shows how
/// many are open, in the strip beside the chat's other pills (a subagent's panel pill here). The
/// pill opens the board's page in the drawer above the composer; **Done** on an item saves it and
/// the pill follows. On an iPad, the drawer's **Open in Side Pane** moves the page beside the chat.
///
/// Run with `e2e.sh --native --durable --faux-model` (iPad: `OPPI_SIM_DEVICE_PROFILE=ipad`);
/// skipped otherwise.
@MainActor
final class ChatViewsE2ETests: E2ETestCase {
    private static let pill = "extension-strip-aboveEditor-pill-view-example-board"
    private static let drawer = "extension-strip-aboveEditor-drawer-view-example-board"

    nonisolated(unsafe) private var boardExtensionId: String?

    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", "dark",
        ]
    }

    override func tearDownWithError() throws {
        // The plugin outlives a case on the shared server; leave it off, as it ships.
        if let id = boardExtensionId {
            _ = try? e2eLabAPIJSON(method: "PUT", path: "/server/resources/extensions/\(id)/enabled", body: ["enabled": false])
        }
        try super.tearDownWithError()
    }

    func testBoardPillOpensItsPageAndFollowsItsItems() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"

        let workspaceId = try createLabWorkspace(named: "Board Lab")
        try enableBoard()
        let session = try e2eLabAPIJSON(
            method: "POST", path: "/workspaces/\(workspaceId)/sessions",
            body: ["name": "Release board", "engine": "durable"]
        )
        let sessionId = try XCTUnwrap((session["session"] as? [String: Any])?["id"] as? String)
        openSessionDeepLink(id: sessionId)
        waitForAckedSubscription(sessionId: sessionId, level: "full")

        // A working subagent's panel pill, so the board's pill shares the strip with a panel's.
        sendMessageAndWaitForResponse("faux:subagent scout faux:bash sleep 900")
        let subagents = app.descendants(matching: .any)["extension-strip-aboveEditor-pill-surface-subagents"]
        XCTAssertTrue(subagents.waitForExistence(timeout: 90), "The subagent's panel pill did not appear")

        // The board's own tool adds two items: the pill shows them open.
        sendMessageAndWaitForResponse(#"faux:tool example_board_add {"title":"Write the release notes"}"#)
        sendMessageAndWaitForResponse(#"faux:tool example_board_add {"title":"Ship it"}"#)
        let pill = app.descendants(matching: .any)[Self.pill]
        XCTAssertTrue(pill.waitForExistence(timeout: 30), "The Board pill did not appear")
        XCTAssertTrue(waitFor(pill, valueContains: "2 open"), "Pill reads \(String(describing: pill.value))")
        XCTAssertEqual(pill.label, "Expand Board view")
        try saveLabScreenshot(name: "chat-views-\(device)-1-pills")

        // The pill opens the board's page in the drawer: its items, each open one with Done.
        tap(pill, named: "Board pill")
        let drawer = app.descendants(matching: .any)[Self.drawer]
        XCTAssertTrue(drawer.waitForExistence(timeout: 10), "The board's drawer did not open")
        let done = app.buttons["screen.example-board.list.items.item-1.action"]
        XCTAssertTrue(done.waitForExistence(timeout: 15), "The board's page did not show its first item's Done")
        XCTAssertTrue(app.buttons["screen.example-board.list.items.item-2.action"].exists, "The second item has its Done")
        try saveLabScreenshot(name: "chat-views-\(device)-2-drawer")

        // Done saves the item: the page and the pill both follow.
        tap(done, named: "Done on the first item")
        XCTAssertTrue(waitFor(pill, valueContains: "1 open"), "After Done the pill reads \(String(describing: pill.value))")
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: done)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 10), .completed, "The done item still offers Done")
        try saveLabScreenshot(name: "chat-views-\(device)-3-done")

        guard device == "ipad" else { return }
        // The drawer's menu moves the page to the chat's pane, which has Close. The iPad mini held
        // upright gives the pane the whole window (the pool's simulators keep a portrait display), so
        // the chat and its pill are under it.
        tap(app.buttons["chatView.drawer.menu"], named: "drawer menu")
        tap(app.buttons["chatView.menu.openInPane"], named: "Open in Side Pane")
        let close = app.buttons["screen.example-board.list.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), "The board did not open in the side pane")
        XCTAssertTrue(app.buttons["screen.example-board.list.items.item-2.action"].waitForExistence(timeout: 10),
                      "The side pane shows the board's page")
        try saveLabScreenshot(name: "chat-views-\(device)-4-side-pane")
        XCTAssertFalse(drawer.exists, "The drawer closed as the pane opened")

        // Close shuts the pane and gives the chat back.
        tap(close, named: "side pane Close")
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "Closing the pane did not give the chat back")
    }

    private func waitFor(_ element: XCUIElement, valueContains text: String, timeout: TimeInterval = 30) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", text), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func enableBoard() throws {
        let listed = try e2eLabAPIJSON(method: "GET", path: "/server/resources/extensions?plugins=true")
        let rows = try XCTUnwrap(listed["extensions"] as? [[String: Any]])
        let row = try XCTUnwrap(rows.first { $0["name"] as? String == "oppi-example-board" }, "No example-board row")
        let id = try XCTUnwrap(row["id"] as? String)
        boardExtensionId = id
        _ = try e2eLabAPIJSON(method: "PUT", path: "/server/resources/extensions/\(id)/enabled", body: ["enabled": true])
    }
}
