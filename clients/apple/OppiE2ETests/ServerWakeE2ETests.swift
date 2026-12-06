import XCTest

/// A paired server that is asleep when the app opens: the harness holds the
/// second real server asleep (SIGSTOP: connections reach it, nothing answers)
/// for longer than a request's 15 s, the way a sleeping Mac takes 36–80 s to
/// answer. The app says it is connecting to that server while it waits, and
/// connects on its own once the server answers, with no tap. Run with
/// `TWO_SERVER_TEST=ServerWakeE2ETests bun server/scripts/e2e-two-server.ts`
/// (`OPPI_SIM_DEVICE_PROFILE=ipad` for the iPad mini) or name it to the batch
/// gate, not plain `clients/apple/scripts/e2e.sh`.
@MainActor
final class ServerWakeE2ETests: E2ETestCase {
    override var e2eLaunchesSessionsInboxOnly: Bool { true }
    override var e2eAutoCreatesSessionOnLaunch: Bool { false }
    override var e2eRequiresFreshLaunch: Bool { true }
    /// The iPad mini in landscape keeps the sidebar beside the session list.
    override var e2eOrientation: UIDeviceOrientation {
        UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
    }

    private let asleepFor = 45
    private let waking = "Connecting to Offline E2E… (waking up)"
    private var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone" }

    override func configureE2ELaunch(_ application: XCUIApplication) {
        do {
            application.launchEnvironment["OPPI_E2E_LAUNCH_INVITE"] = try TwoServerFixture.firstServerLaunchInvite()
        } catch {
            XCTFail("\(error)")
        }
    }

    func testASleepingServerSaysItIsWakingAndConnectsWithNoTap() async throws {
        let fixture = try TwoServerFixture.load()
        let first = app.serverSwitcher(named: "e2e-server")
        XCTAssertTrue(first.waitForExistence(timeout: 15), "The first server did not pair")

        // Pair the second server, which becomes the window's, and give its list a session.
        app.launchEnvironment.removeValue(forKey: "PI_E2E_INVITE_URL")
        app.launchEnvironment["OPPI_E2E_LAUNCH_INVITE"] = "skip"
        app.terminate()
        app.open(try await fixture.mintInvite())
        let second = app.serverSwitcher(named: "Offline E2E")
        assertExists(second, within: 25, "The second server did not pair and become selected")
        let list = app.collectionViews["workspace.sessionList"]
        XCTAssertTrue(list.waitUntilExists(timeout: 30), "The second server's session list did not appear")
        let sessionId = try await fixture.createSession(named: "Before the server slept")
        let row = app.descendants(matching: .any)["session.nav.\(sessionId)"]
        let listed = Date().addingTimeInterval(60)
        while !row.exists, Date() < listed {
            list.swipeDown()
            _ = row.waitForExistence(timeout: 3)
        }
        XCTAssertTrue(row.exists, "The second server's session did not reach its list")

        // The server falls asleep; the app opens again while it sleeps.
        app.terminate()
        try await fixture.holdSecondServerAsleep(seconds: asleepFor)
        let asleepSince = Date()
        app.launch()

        let wakingText = app.staticTexts[waking].firstMatch
        XCTAssertTrue(wakingText.waitForExistence(timeout: 20), "The app does not say it is connecting to the sleeping server")
        if UIDevice.current.userInterfaceIdiom == .pad {
            let sidebar = app.descendants(matching: .any)["workspace.sidebar.waking"]
            XCTAssertTrue(sidebar.waitUntilExists(timeout: 10), "The sidebar does not say the server is waking")
        }
        try saveLabScreenshot(name: "server-wake-\(device)-waking")

        // No tap: once the server answers, the list connects by itself.
        XCTAssertTrue(row.waitForExistence(timeout: secondsLeft(since: asleepSince) + 10),
                      "The app did not connect once the server woke")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(asleepSince), Double(asleepFor) - 1,
                                    "The list came back before the server woke: the harness did not hold it")
        XCTAssertTrue(waitUntil(timeout: 10) { !self.app.staticTexts[self.waking].firstMatch.exists },
                      "The waking words stayed after the server answered")
        try saveLabScreenshot(name: "server-wake-\(device)-connected")

        // The server falls asleep while the app is away; coming back, the list it
        // saved says the server is waking instead of passing for live.
        XCUIDevice.shared.press(.home)
        try await fixture.holdSecondServerAsleep(seconds: asleepFor)
        let asleepAgainSince = Date()
        app.activate()
        let notice = app.descendants(matching: .any)["workspace.sessionList.waking"]
        XCTAssertTrue(notice.waitUntilExists(timeout: 15), "The saved list does not say the server is waking")
        XCTAssertEqual(notice.label, waking)
        XCTAssertTrue(row.exists, "The saved session stays listed")
        try saveLabScreenshot(name: "server-wake-\(device)-foreground-waking")
        XCTAssertTrue(waitUntil(timeout: secondsLeft(since: asleepAgainSince) + 10) { !notice.exists },
                      "The list did not come back by itself once the server woke")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(asleepAgainSince), Double(asleepFor) - 1,
                                    "The notice left before the server woke")
        XCTAssertTrue(row.exists)
        try saveLabScreenshot(name: "server-wake-\(device)-foreground-connected")
    }

    private func secondsLeft(since start: Date) -> TimeInterval {
        max(Double(asleepFor) - Date().timeIntervalSince(start), 0)
    }
}
