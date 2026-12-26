import XCTest

/// Settings → a server → Remove Server in the real shell over two in-memory pairings
/// (`SCREENSHOT_SCREEN=workspace-shell`): the destructive sheet says this device needs a new
/// pairing code to reconnect, Cancel keeps the pairing, and the sheet's Remove Server removes
/// only that one. Where the sheet shows as a popover from the row, a tap outside it cancels.
@MainActor
final class ServerRemovalUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Server removal tests are simulator-only")
#endif
        continueAfterFailure = false
    }

    func testCancelKeepsTheServerAndConfirmRemovesIt() {
        launchShell()
        openSettings()
        let settings = app.navigationBars["Settings"]
        let removed = app.buttons["settings.server.sha256:rail-inbox-preview-mini"]
        let kept = app.buttons["settings.server.sha256:rail-inbox-preview"]
        let serverSettings = app.navigationBars["Server Settings"]
        let remove = app.buttons["server.remove"]
        let title = app.staticTexts["Remove mac-mini (mac-mini.invalid)?"]
        let explanation = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "To reconnect, this device will need a new pairing code")
        ).firstMatch

        XCTAssertTrue(removed.waitUntilExists(timeout: 5), "Settings does not list the second server")
        removed.tap()
        XCTAssertTrue(serverSettings.waitUntilExists(timeout: 10), "The server's row did not open Server Settings")
        reveal(remove).tap()
        XCTAssertTrue(title.waitUntilExists(timeout: 5), "Remove Server did not ask first")
        XCTAssertTrue(explanation.exists, "The sheet does not say reconnecting needs a new pairing code")
        attachScreen("remove-server-confirmation")

        cancel(sheetTitled: title)
        XCTAssertTrue(waitFor(!title.exists, timeout: 5), "Cancel did not close the sheet")
        XCTAssertTrue(serverSettings.exists, "Cancel left Server Settings")
        goBack()
        XCTAssertTrue(settings.waitUntilExists(timeout: 5), "Back did not return to Settings")
        XCTAssertTrue(removed.waitUntilExists(timeout: 5), "Cancel removed the server")
        assertRunning()

        removed.tap()
        XCTAssertTrue(serverSettings.waitUntilExists(timeout: 10), "The server's row did not open Server Settings again")
        reveal(remove).tap()
        XCTAssertTrue(title.waitUntilExists(timeout: 5), "Remove Server did not ask again")
        // An alert action's identifier matches more than one element; the first is the button.
        app.buttons.matching(identifier: "server.remove.confirm").firstMatch.tap()
        XCTAssertTrue(settings.waitUntilExists(timeout: 10), "Removing did not close Server Settings")
        XCTAssertTrue(waitFor(!removed.exists, timeout: 10), "The removed server is still listed")
        XCTAssertTrue(kept.exists, "Removing one server removed the other")
        attachScreen("remove-server-after")
        assertRunning()
    }

    // MARK: - Steps

    private func launchShell() {
        // iPad splits in landscape; iPhone stays compact in portrait.
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        launchPreview(screen: "workspace-shell", ready: nil)
        XCTAssertTrue(
            app.collectionViews["workspace.sessionList"].waitUntilExists(timeout: 10),
            "The workspace shell did not appear"
        )
    }

    /// App Settings from the drawer (compact) or the sidebar column (split).
    private func openSettings() {
        let drawerButton = app.buttons["workspace.sidebar.open"]
        if drawerButton.waitUntilExists(timeout: 3) {
            drawerButton.tap()
        } else {
            let toggle = app.buttons["workspace.split.sidebarToggle"]
            if toggle.exists, toggle.label.localizedCaseInsensitiveContains("show") { toggle.tap() }
        }
        let appSettings = app.buttons["App Settings"]
        XCTAssertTrue(appSettings.waitUntilExists(timeout: 5), "The sidebar did not offer App Settings")
        appSettings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitUntilExists(timeout: 5), "Settings did not open")
    }

    /// The sheet's Cancel when it has one; a sheet shown as a popover from the row has none,
    /// and a tap outside it cancels.
    private func cancel(sheetTitled title: XCUIElement) {
        let cancel = app.sheets.buttons["Cancel"]
        if cancel.exists {
            cancel.tap()
            return
        }
        let popover = title.frame
        let window = app.windows.allElementsBoundByIndex.filter(\.exists)
            .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height } ?? app.windows.firstMatch
        let bounds = window.frame
        // The side of the window farther from the popover.
        let x = popover.midX > bounds.midX ? bounds.minX + 40 : bounds.maxX - 40
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: x - bounds.minX, dy: bounds.height / 2))
            .tap()
    }

    /// The whole screen as the simulator stores it, for review. `attachScreenshot`'s upright
    /// capture comes out cropped on the iPad mini in landscape, so this keeps the raw screen
    /// (a landscape capture is stored rotated).
    private func attachScreen(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// UIKit's back button.
    private func goBack() {
        app.buttons["BackButton"].firstMatch.tap()
    }

    /// Scrolls the largest list on screen until `element` can take a tap; a row below the
    /// fold is not in the hierarchy yet. The drag runs in the list's right-hand part, so on an
    /// iPad split it scrolls the page and not the sidebar.
    private func reveal(_ element: XCUIElement) -> XCUIElement {
        _ = element.waitUntilExists(timeout: 5)
        for _ in 0..<8 where !element.isHittable {
            let lists = app.collectionViews.allElementsBoundByIndex.filter(\.exists)
            guard let list = lists.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
                app.swipeUp()
                continue
            }
            list.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.8))
                .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.3)))
        }
        XCTAssertTrue(element.isHittable, "\(element) is not reachable")
        return element
    }
}
