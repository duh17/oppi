import XCTest

/// The terminal an `oppi://terminal/rex` link opens, in the production shell
/// over the chat-routes fixtures (`SCREENSHOT_SCREEN=pane-restore`): the link's
/// Rex screen beside the chat (`PANE_RESTORE_TERMINAL_LINK`), its pane opened
/// once Rex has been read, over a fake Rex (`RexFakeWorld`). A link's terminal
/// must sit where the same pane opened from Rex sits: below the status bar.
@MainActor
final class TerminalDeepLinkUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    private let rexSession = "session:01a18a26-6620-76be-b529-4d9ad2b36c63"
    /// The pane the link names: a shell of the fake Rex's first session.
    private var link: String {
        "oppi://terminal/rex?session=\(rexSession)&block=block:01a18a26-6620-78ba-80d4-4e8caa018b37"
    }
    private let rexPaneRow = "sshTerminal.rexList.5E5E5E5E-0000-4000-8000-000000000001"
        + ".session:01a18a26-6620-76be-b529-4d9ad2b36c63"

    /// Isolated, so the orientation is set where the device allows it.
    override func setUp() async throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Terminal link tests are simulator-only")
#endif
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    /// The pane the link names opens in a terminal of its own, and that
    /// terminal's first row starts below the status bar, as the terminal of the
    /// same pane opened from the Rex screen does.
    func testALinkedPaneTerminalDrawsBelowTheStatusBar() throws {
        // The reference: the same pane, opened from the Rex screen.
        launchPreview(
            screen: "pane-restore",
            environment: ["PANE_RESTORE_REX": "1"],
            colorScheme: "dark",
            ready: nil
        )
        openTheRexScreenFromTheSidebar()
        let bar = app.navigationBars.firstMatch
        XCTAssertTrue(bar.waitUntilExists(timeout: 15), "The Rex screen shows its bar")
        // A navigation bar starts under the status bar: its top is the safe
        // area's, which the phone draws no element for that XCUITest can read.
        let safeTop = bar.frame.minY
        let row = app.buttons[rexPaneRow]
        XCTAssertTrue(row.waitUntilExists(timeout: 20), "The Rex screen did not list the pane")
        row.tap()
        let listed = gridFrame(waiting: 20)
        print("terminal rows: Rex screen \(listed.minY), safe top \(safeTop)")
        XCTAssertGreaterThanOrEqual(
            listed.minY, safeTop - 1,
            "The Rex screen's terminal draws below the status bar: \(listed) under \(safeTop)"
        )

        // The link: `oppi://terminal/rex` for that pane, from a chat.
        launchPreview(
            screen: "pane-restore",
            environment: ["PANE_RESTORE_TERMINAL_LINK": link],
            colorScheme: "dark",
            ready: nil
        )
        let linked = gridFrame(waiting: 20)
        print("terminal rows: link \(linked.minY), safe top \(safeTop)")
        XCTAssertGreaterThanOrEqual(
            linked.minY, safeTop - 1,
            "The link's terminal must draw below the status bar: \(linked) under \(safeTop)"
        )
        XCTAssertEqual(
            linked.minY, listed.minY, accuracy: 1,
            "The link's terminal starts where the Rex screen's does: \(linked) vs \(listed)"
        )
        capture("terminal-from-link")

        // The route that opens one pane without the pane list first (a saved
        // host whose Multiplexer is not Rex): the same terminal, in the same place.
        launchPreview(
            screen: "pane-restore",
            environment: ["PANE_RESTORE_TERMINAL_LINK": link, "PANE_RESTORE_TERMINAL_LINK_HOST": "plain"],
            colorScheme: "dark",
            ready: nil
        )
        let direct = gridFrame(waiting: 25)
        print("terminal rows: link without a pane list \(direct.minY), safe top \(safeTop)")
        XCTAssertGreaterThanOrEqual(
            direct.minY, safeTop - 1,
            "The link's pane without its list draws below the status bar too: \(direct) under \(safeTop)"
        )
        capture("terminal-from-link-without-list")
    }

    /// The grid's frame once the terminal is up.
    private func gridFrame(waiting timeout: TimeInterval) -> CGRect {
        let grid = app.descendants(matching: .any)["sshTerminal.grid"]
        XCTAssertTrue(grid.waitUntilExists(timeout: timeout), "The pane's terminal did not open")
        return grid.frame
    }

    /// The capture in the result bundle and, with `OPPI_TERMINAL_LINK_SHOTS`
    /// set, that folder: the review copy of what this test saw.
    private func capture(_ name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(uprightScreenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let folder = ProcessInfo.processInfo.environment["OPPI_TERMINAL_LINK_SHOTS"] else { return }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try? screenshot.uprightPNG.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    /// The … menu closes a Rex pane at any time; a program still running asks
    /// first, as Close Session in the Rex screen does.
    func testTheMenuClosesARunningPaneAfterAsking() throws {
        launchPreview(
            screen: "pane-restore",
            environment: ["PANE_RESTORE_TERMINAL_LINK": link],
            colorScheme: "dark",
            ready: nil
        )
        let grid = app.descendants(matching: .any)["sshTerminal.grid"]
        XCTAssertTrue(grid.waitUntilExists(timeout: 25), "The link's pane terminal did not open")
        let more = app.buttons["sshTerminal.more"]
        XCTAssertTrue(more.waitUntilExists(timeout: 10), "The terminal's bar has a … menu")
        more.tap()
        let closePane = app.buttons["sshTerminal.menu.closePane"]
        XCTAssertTrue(closePane.waitUntilExists(timeout: 5), "The … menu offers Close Pane")
        capture("terminal-menu-close-pane")
        closePane.tap()
        // iOS 27 exposes an alert's action twice, so the identifier is ambiguous.
        let confirm = app.buttons["sshTerminal.closePane.confirm"].firstMatch
        XCTAssertTrue(confirm.waitUntilExists(timeout: 5), "Closing a running pane asks first")
        capture("terminal-close-pane-confirm")
        let switcher = app.buttons["sshTerminal.bar.rexPanes"]
        XCTAssertTrue((switcher.value as? String)?.contains("of 3") == true, "Three panes to start")
        confirm.tap()
        XCTAssertTrue(
            waitFor((switcher.value as? String)?.contains("of 2") == true, timeout: 25),
            "The confirmed Close Pane closes it in Rex: \(String(describing: switcher.value))"
        )
        XCTAssertTrue(grid.exists, "The session's next pane is still on screen")
    }

    /// The pane the host closes ends its terminal, and the link's terminal
    /// screen leaves with it, back to the Rex screen it covered.
    func testALinkedPaneThatEndsClosesItsScreen() throws {
        launchPreview(
            screen: "pane-restore",
            environment: ["PANE_RESTORE_TERMINAL_LINK": link, "PANE_RESTORE_TERMINAL_LINK_END": "6"],
            colorScheme: "dark",
            ready: nil
        )
        let grid = app.descendants(matching: .any)["sshTerminal.grid"]
        XCTAssertTrue(grid.waitUntilExists(timeout: 20), "The link's pane terminal did not open")
        capture("terminal-from-link-before-its-pane-ended")
        XCTAssertTrue(grid.waitUntilGone(timeout: 20), "The ended pane's terminal must leave its screen")
        XCTAssertTrue(
            app.navigationBars["alex@chat-routes.oppi"].waitUntilExists(timeout: 10),
            "The Rex screen the terminal covered is back"
        )
        capture("terminal-after-pane-ended")
    }

    /// The sidebar's Rex, the way the phone opens the Rex screen: the drawer,
    /// then its row.
    private func openTheRexScreenFromTheSidebar() {
        let toggle = app.buttons["workspace.sidebar.open"]
        XCTAssertTrue(toggle.waitUntilExists(timeout: 15), "The window has a sidebar button")
        toggle.tap()
        let rex = app.buttons["workspace.rex.open"]
        XCTAssertTrue(rex.waitUntilExists(timeout: 10), "The sidebar offers Rex")
        rex.tap()
    }
}
