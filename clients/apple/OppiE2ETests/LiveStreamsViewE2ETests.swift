import XCTest

/// The Live view of a durable chat against the real server on the scripted faux model: the chat's
/// `bash` adds a stream with the CLI and publishes a test pattern into it with ffmpeg, so the
/// publish is the chat's Session's. The **Live** pill reads the stream's name and `live`; its
/// drawer plays the stream, which opens full screen on iPhone and beside the chat on iPad; and the
/// stream has a viewer only while the drawer is open.
///
/// Run with `e2e.sh --native --durable --faux-model` (iPad: `OPPI_SIM_DEVICE_PROFILE=ipad`), with
/// ffmpeg on the server's PATH; skipped otherwise. Screenshots:
/// `/tmp/oppi-screenshots/live-<device>-*.png`.
@MainActor
final class LiveStreamsViewE2ETests: E2ETestCase {
    private static let pill = "extension-strip-aboveEditor-pill-view-live-streams"
    private static let drawer = "extension-strip-aboveEditor-drawer-view-live-streams"
    private static let stream = "pattern"

    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", "dark",
        ]
    }

    override func tearDownWithError() throws {
        // Live Streams ships off; turning it off drops the publisher, so ffmpeg exits.
        _ = try? e2eLabAPIJSON(method: "PUT", path: "/server/features", body: ["liveStreams": false])
        try super.tearDownWithError()
    }

    func testLivePillPlaysTheChatsStreamOnlyWhileOpen() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let shot = { (name: String) throws in _ = try self.saveLabScreenshot(name: "live-\(device)-\(name)") }
        _ = try e2eLabAPIJSON(method: "PUT", path: "/server/features", body: ["liveStreams": true])

        createSession()
        waitForWebSocketConnected()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        waitForAckedSubscription(sessionId: sessionId, level: "full")

        // The chat's own tool call adds the stream, so its publish is this Session's.
        let command = [
            #"oppi() { node "$OPPI_E2E_CLI" "$@"; }"#,
            "oppi stream remove \(Self.stream) >/dev/null 2>&1",
            #"url=$(oppi stream add \#(Self.stream) | grep -o -m1 'rtmp://[^ ]*')"#,
            #"(ffmpeg -loglevel error -re -f lavfi -i testsrc2=size=640x360:rate=15 -t 600 -c:v libx264 -preset ultrafast -tune zerolatency -g 15 -bf 0 -pix_fmt yuv420p -f flv "$url" >/dev/null 2>&1 &)"#,
            #"echo "publishing to ${url%%/live/*}""#,
        ].joined(separator: "; ")
        let arguments = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: ["command": command]), encoding: .utf8))
        sendMessage("faux:tool bash \(arguments)")

        // The pill: the stream's name and `live`, beside a red dot that does not move.
        let pill = app.descendants(matching: .any)[Self.pill]
        XCTAssertTrue(pill.waitForExistence(timeout: 90), "The Live pill did not appear")
        XCTAssertTrue(waitFor(pill, valueContains: "live", timeout: 30), "Pill reads \(String(describing: pill.value))")
        XCTAssertTrue((pill.label as String).contains(Self.stream), "Pill is labelled \(pill.label)")
        waitForTurnToEnd(timeout: 120)
        XCTAssertEqual(try viewers(), 0, "The stream plays before its drawer opens")
        try shot("1-pill")

        // The drawer plays it.
        tap(pill, named: "Live pill")
        XCTAssertTrue(app.descendants(matching: .any)[Self.drawer].waitForExistence(timeout: 10), "The drawer did not open")
        let player = app.descendants(matching: .any).matching(identifier: "markdown.liveStream").firstMatch
        XCTAssertTrue(player.waitForExistence(timeout: 15), "The drawer shows no stream")
        XCTAssertTrue(waitFor(player, valueContains: "live", timeout: 30), "The stream reads \(String(describing: player.value))")
        XCTAssertTrue(waitForViewers { $0 >= 1 }, "The open drawer does not watch the stream")
        try shot("2-drawer")

        // Closed, it decodes nothing: the server counts no viewer.
        tap(pill, named: "Live pill, to close")
        XCTAssertTrue(waitForViewers { $0 == 0 }, "The closed drawer still watches the stream")

        // Full screen on iPhone, beside the chat on iPad: the same page, playing.
        tap(pill, named: "Live pill, again")
        let open = device == "ipad" ? app.buttons["chatView.menu.openInPane"] : app.buttons["chatView.menu.fullScreen"]
        XCTAssertTrue(open.waitForExistence(timeout: 10), "The drawer has no open button")
        tap(open, named: "Open the Live page")
        let opened = app.descendants(matching: .any).matching(identifier: "markdown.liveStream").firstMatch
        XCTAssertTrue(opened.waitForExistence(timeout: 15), "The opened page shows no stream")
        XCTAssertTrue(waitFor(opened, valueContains: "live", timeout: 30), "The stream reads \(String(describing: opened.value))")
        try shot("3-\(device == "ipad" ? "pane" : "full-screen")")
    }

    /// Devices watching the stream now, as the server counts them.
    private func viewers() throws -> Int {
        let streams = try e2eLabAPIJSON(method: "GET", path: "/media/v1/streams")["streams"] as? [[String: Any]] ?? []
        return try XCTUnwrap(streams.first { $0["name"] as? String == Self.stream }?["viewers"] as? Int, "No stream \(Self.stream)")
    }

    private func waitForViewers(timeout: TimeInterval = 20, _ matches: (Int) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let count = try? viewers(), matches(count) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        return false
    }

    private func waitFor(_ element: XCUIElement, valueContains text: String, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", text), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func waitForTurnToEnd(timeout: TimeInterval) {
        let stopped = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: app.buttons["chat.stop"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: timeout), .completed, "The turn did not end")
    }
}
