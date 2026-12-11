import XCTest

/// The server's feature switches as Server Settings shows them: Schedules, MCP Servers and Live
/// Streams are toggle rows beside Server Metrics and Durable Sessions, each reading what the
/// server stored.
@MainActor
final class ServerFeatureSwitchesUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Server feature journeys are simulator-only")
#endif
        continueAfterFailure = false
    }

    /// The fixture server keeps its defaults: Schedules and MCP Servers on, Live Streams off.
    func testServerSettingsListsTheFeatureSwitchesAsTheServerStoredThem() throws {
        launchPreview(
            screen: "settings-sweep",
            environment: ["SCREENSHOT_SWEEP_PAGE": "server-settings", "SCREENSHOT_FEATURES_OFF": "liveStreams"],
            colorScheme: "dark",
            ready: nil
        )
        let list = app.collectionViews["server.details.list"]
        let schedules = app.switches["server.features.schedules"]
        let mcp = app.switches["server.features.mcp"]
        let streams = app.switches["server.features.liveStreams"]
        // The rows sit below the fold on a phone, and the list builds only the rows on screen.
        scroll(list, to: schedules)
        // The switches load from the server, then settle.
        XCTAssertTrue(waitFor(schedules.isEnabled && schedules.value as? String == "1", timeout: 10), "Schedules reads on")
        // A short drag brings the three switches into one screen for the review capture.
        list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
            .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)))
        scroll(list, to: streams)
        attachScreenshot("server-settings-feature-switches")
        XCTAssertTrue(waitFor(mcp.isEnabled && mcp.value as? String == "1", timeout: 5), "MCP Servers reads on")
        XCTAssertTrue(waitFor(streams.isEnabled && streams.value as? String == "0", timeout: 5), "Live Streams reads off")
    }

    /// Server Settings shows active `/server/info` warnings verbatim under the server summary.
    func testServerSettingsShowsServerInfoWarnings() throws {
        launchPreview(
            screen: "settings-sweep",
            environment: ["SCREENSHOT_SWEEP_PAGE": "server-settings-warnings"],
            colorScheme: "dark",
            ready: nil
        )
        let list = app.collectionViews["server.details.list"]
        XCTAssertTrue(list.waitUntilExists(timeout: 10), "Server Settings list did not appear")
        let warning = app.staticTexts["server.warning.0"]
        XCTAssertTrue(warning.waitUntilExists(timeout: 10), "Server warning row did not appear")
        XCTAssertTrue(
            warning.label.contains("oppi extensions enable flaky-plugin"),
            "Expected verbatim server warning message, got: \(warning.label)"
        )
        attachScreenshot("server-warnings-dark")
    }

    /// A list builds only the rows on screen: swipes until `row` is built and hittable.
    private func scroll(_ list: XCUIElement, to row: XCUIElement) {
        XCTAssertTrue(list.waitUntilExists(timeout: 10), "The list did not appear")
        for _ in 0..<6 where !(row.exists && row.isHittable) { list.swipeUp() }
    }
}
