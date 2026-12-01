import XCTest

/// The feature switches in Server Settings against a real paired server: Schedules and MCP
/// Servers off save on the server and leave the sidebar (the server drops its MCP Servers
/// entry), and one switch back on brings back exactly its place. Screenshots go to
/// `/tmp/oppi-screenshots/server-features-*.png`.
@MainActor
final class ServerFeaturesE2ETests: E2ETestCase {
    override var e2eLaunchesSessionsInboxOnly: Bool { true }
    override var e2eAutoCreatesSessionOnLaunch: Bool { false }

    /// The sidebar rows a server switch hides, by accessibility identifier. MCP Servers is the
    /// server's plugin entry, whose row the sidebar names by the entry's id, read from
    /// `/server/info` while its switch is on.
    private var switchedRows: [String] = []

    private func readSwitchedRows() throws {
        let sidebar = try e2eLabAPIJSON(method: "GET", path: "/server/info")["sidebar"] as? [[String: Any]]
        let mcp = try XCTUnwrap(sidebar?.first { $0["feature"] as? String == "mcp" }?["id"] as? String, "No mcp entry")
        switchedRows = ["workspace.schedules.open", "workspace.plugin.\(mcp).open"]
    }

    private var isPad: Bool { min(app.frame.width, app.frame.height) >= 700 }

    private var device: String { isPad ? "ipad" : "iphone" }

    override func tearDownWithError() throws {
        // The switches outlive a case on the shared server: both back on.
        _ = try? e2eLabAPIJSON(method: "PUT", path: "/server/features", body: ["schedules": true, "mcp": true])
        try super.tearDownWithError()
    }

    func testSwitchesInServerSettingsHideTheirPlacesAndOneComesBack() throws {
        try readSwitchedRows()
        openSidebar()
        expectSidebar(showing: Set(switchedRows))

        openServerSettings()
        try saveLabScreenshot(name: "server-features-\(device)-server-settings")
        setSwitch("schedules", on: false)
        setSwitch("mcp", on: false)
        let saved = try e2eLabAPIJSON(method: "GET", path: "/server/features")
        XCTAssertEqual(saved["schedules"] as? Bool, false, "The server kept Schedules on: \(saved)")
        XCTAssertEqual(saved["mcp"] as? Bool, false, "The server kept MCP on: \(saved)")
        openSidebar()
        expectSidebar(showing: [])
        try saveLabScreenshot(name: "server-features-\(device)-off-sidebar")

        // One switch back: exactly Schedules returns.
        openServerSettings()
        setSwitch("schedules", on: true)
        openSidebar()
        expectSidebar(showing: ["workspace.schedules.open"])
        try saveLabScreenshot(name: "server-features-\(device)-schedules-back-sidebar")
    }

    /// Server Settings, from wherever the app is, with its switches loaded.
    private func openServerSettings() {
        returnToInbox()
        closeSidebar()
        tap(app.buttons["server.switcher"], named: "server switcher", timeout: 15)
        tap(app.buttons["hostSwitcher.serverSettings"], named: "Server Settings", timeout: 5)
        XCTAssertTrue(app.navigationBars["Server Settings"].waitForExistence(timeout: 10), "Server Settings did not open")
    }

    /// Scrolls to the feature's switch, flips it to `on`, and waits for the saved value.
    private func setSwitch(_ feature: String, on: Bool) {
        let identifier = "server.features.\(feature)"
        let element = app.switches[identifier]
        XCTAssertTrue(scrollToElement(element, in: app.collectionViews["server.details.list"], timeout: 20), "No \(identifier) switch")
        waitForSwitch(element, identifier, on: !on)
        tap(element, named: "\(feature) switch")
        waitForSwitch(element, identifier, on: on)
    }

    /// Back until the root of the stack: the sessions inbox. Server Settings has a switcher of
    /// its own, so Back is the only sign of a page above the inbox.
    private func returnToInbox() {
        for _ in 0..<5 {
            let back = app.navigationBars.buttons["BackButton"].firstMatch
            guard back.waitForExistence(timeout: 2), back.isHittable else { return }
            back.tap()
        }
    }

    /// A portrait window's sidebar covers the inbox: a tap beside it closes it.
    private func closeSidebar() {
        let settingsRow = app.buttons["workspace.settings.open"]
        guard settingsRow.exists, settingsRow.isHittable else { return }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        _ = settingsRow.waitForNonExistence(timeout: 5)
    }

    private func openSidebar() {
        returnToInbox()
        let toggle = app.buttons["workspace.sidebar.open"]
        if toggle.waitForExistence(timeout: 5), toggle.isHittable { toggle.tap() }
        XCTAssertTrue(app.buttons["workspace.settings.open"].waitForExistence(timeout: 10), "The sidebar did not show")
    }

    private func expectSidebar(showing shown: Set<String>) {
        for row in switchedRows {
            let element = app.buttons[row]
            if shown.contains(row) {
                XCTAssertTrue(element.waitForExistence(timeout: 15), "\(row) is missing")
            } else {
                XCTAssertTrue(element.waitForNonExistence(timeout: 15), "\(row) still shows")
            }
        }
    }

    /// Waits for the switch's value.
    private func waitForSwitch(_ element: XCUIElement, _ identifier: String, on: Bool) {
        let value = NSPredicate(format: "value == %@", on ? "1" : "0")
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation(for: value, evaluatedWith: element)], timeout: 20),
            .completed,
            "\(identifier) did not turn \(on ? "on" : "off")"
        )
    }
}
