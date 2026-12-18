import XCTest

/// The Live view of a durable chat against the real server on the scripted faux model: the chat's
/// `bash` adds a stream with the CLI and publishes a test pattern into it with ffmpeg, so the
/// publish is the chat's Session's. The **Live** pill reads the stream's name and `live`; its
/// drawer plays the stream, which opens full screen on iPhone and beside the chat on iPad; and the
/// stream has a viewer only while the drawer is open. A stream embedded in a document the chat
/// reads (a tool row's Markdown viewport, a scroll view inside the timeline) has a viewer only
/// while it shows: not scrolled away by the timeline, not with the app in the background, not
/// with the device locked.
///
/// Run with `e2e.sh --native --durable --faux-model` (iPad: `OPPI_SIM_DEVICE_PROFILE=ipad`), with
/// ffmpeg on the server's PATH; skipped otherwise. Screenshots:
/// `/tmp/oppi-screenshots/live-<device>-*.png`.
@MainActor
final class LiveStreamsViewE2ETests: E2ETestCase {
    private static let pill = "extension-strip-aboveEditor-pill-view-live-streams"
    private static let drawer = "extension-strip-aboveEditor-drawer-view-live-streams"
    private static let stream = "pattern"
    /// The document the chat writes and reads, with the stream embedded.
    private static let document = "live-embed.md"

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
        let pill = try publishFromTheChat()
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

    func testAnEmbedInAToolRowWatchesOnlyWhileItShows() throws {
        guard E2ELabServerContext.durableSessions else {
            throw XCTSkip("Needs e2e.sh --native --durable --faux-model")
        }
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let shot = { (name: String) throws in _ = try self.saveLabScreenshot(name: "live-\(device)-embed-\(name)") }
        _ = try publishFromTheChat(also: [
            // Split, so the faux reply that echoes the command embeds no stream of its own.
            #"printf '# Live\n\n!%s(stream:%s)\n' '[\#(Self.stream)]' \#(Self.stream) > \#(Self.document)"#,
        ])

        // The chat reads the document: its row shows it as Markdown, in a viewport of its own.
        let read = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: ["path": Self.document]), encoding: .utf8))
        sendMessage("faux:tool read \(read)")
        waitForTurnToEnd(timeout: 120)
        let timeline = app.collectionViews["chat.timeline"]
        let header = timeline.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH 'chat.timeline.row.' AND identifier ENDSWITH '.header' AND label CONTAINS %@",
            Self.document
        )).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 20), "No row reads \(Self.document)")
        if !String(describing: header.value).contains("Expanded") {
            tap(header, named: "read row header")
        }
        // The row's own embed: the timeline keeps others (the publish's live view) idle.
        let row = timeline.descendants(matching: .any)[String(header.identifier.dropLast(".header".count))]
        let embed = row.descendants(matching: .any).matching(identifier: "markdown.liveStream").firstMatch
        XCTAssertTrue(embed.waitForExistence(timeout: 15), "The read row shows no stream")
        XCTAssertTrue(waitFor(embed, valueContains: "live", timeout: 30), "The stream reads \(String(describing: embed.value))")
        XCTAssertTrue(waitForViewers { $0 == 1 }, "The embed on screen does not watch the stream")
        try shot("1-shown")

        // The timeline scrolls the row away, and back.
        for _ in 0..<8 where embed.exists && embed.isHittable {
            timeline.swipeDown()
        }
        timeline.swipeDown()
        XCTAssertFalse(embed.exists && embed.isHittable, "The timeline did not scroll the embed away")
        XCTAssertTrue(waitForViewers { $0 == 0 }, "The embed scrolled away still watches the stream")
        try shot("2-scrolled-away")
        for _ in 0..<10 where !(embed.exists && embed.isHittable) {
            timeline.swipeUp()
        }
        XCTAssertTrue(embed.exists && embed.isHittable, "The embed did not scroll back")
        XCTAssertTrue(waitForViewers { $0 == 1 }, "The embed scrolled back does not watch the stream")

        // The app in the background, and back.
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(waitForViewers { $0 == 0 }, "The embed watches the stream from the background")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "The app did not come back")
        XCTAssertTrue(waitForViewers { $0 == 1 }, "The embed back in the foreground does not watch the stream")

        // The device locked, and unlocked. The simulator has no passcode: the lock screen only
        // needs a swipe.
        let lock = NSSelectorFromString("pressLockButton")
        guard XCUIDevice.shared.responds(to: lock) else {
            throw XCTSkip("This simulator cannot lock")
        }
        XCUIDevice.shared.perform(lock)
        XCTAssertTrue(waitForViewers { $0 == 0 }, "The embed watches the stream on a locked device")
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if !app.wait(for: .runningForeground, timeout: 2) {
            springboard.swipeUp()
            app.activate()
        }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "The app did not come back after the unlock")
        XCTAssertTrue(waitForViewers { $0 == 1 }, "The embed after the unlock does not watch the stream")
        try shot("3-unlocked")
    }

    /// Turns Live Streams on, opens a chat, and has its own `bash` add the stream and publish a
    /// test pattern into it, after `also`; returns the Live pill once it reads `live` and the turn
    /// has ended.
    private func publishFromTheChat(also: [String] = []) throws -> XCUIElement {
        _ = try e2eLabAPIJSON(method: "PUT", path: "/server/features", body: ["liveStreams": true])
        createSession()
        waitForWebSocketConnected()
        let sessionId = waitForFocusedSessionId(timeout: 20)
        waitForAckedSubscription(sessionId: sessionId, level: "full")

        // The chat's own tool call adds the stream, so its publish is this Session's.
        let command = (also + [
            #"oppi() { node "$OPPI_E2E_CLI" "$@"; }"#,
            "oppi stream remove \(Self.stream) >/dev/null 2>&1",
            #"url=$(oppi stream add \#(Self.stream) | grep -o -m1 'rtmp://[^ ]*')"#,
            #"(ffmpeg -loglevel error -re -f lavfi -i testsrc2=size=640x360:rate=15 -t 600 -c:v libx264 -preset ultrafast -tune zerolatency -g 15 -bf 0 -pix_fmt yuv420p -f flv "$url" >/dev/null 2>&1 &)"#,
            #"echo "publishing to ${url%%/live/*}""#,
        ]).joined(separator: "; ")
        let arguments = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: ["command": command]), encoding: .utf8))
        sendMessage("faux:tool bash \(arguments)")

        // The pill: the stream's name and `live`, beside a red dot that does not move.
        let pill = app.descendants(matching: .any)[Self.pill]
        XCTAssertTrue(pill.waitForExistence(timeout: 90), "The Live pill did not appear")
        XCTAssertTrue(waitFor(pill, valueContains: "live", timeout: 30), "Pill reads \(String(describing: pill.value))")
        XCTAssertTrue((pill.label as String).contains(Self.stream), "Pill is labelled \(pill.label)")
        waitForTurnToEnd(timeout: 120)
        return pill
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
