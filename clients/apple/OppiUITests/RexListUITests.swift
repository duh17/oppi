import XCTest

/// The Rex screen (`RexListViewController`) over the preview's two saved hosts,
/// each reading a fake Rex (`SCREENSHOT_SCREEN=ssh-terminal-rex-list`): a
/// session's ⊕ New Pane, the chevron that folds its panes, and the heading's ⋯
/// with New Session.
@MainActor
final class RexListUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!
    static var reusesLaunch: Bool { true }

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Rex list tests are simulator-only")
#endif
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    /// One session is folded and the other left open, which is what the capture shows.
    func testRexSectionsOfferNewPaneNewSessionAndACollapseChevron() {
        let hostID = "5E5E5E5E-0000-4000-8000-000000000001"
        let oppi = "session:01a18a26-6620-76be-b529-4d9ad2b36c63"
        let dotfiles = "session:01a18a26-6620-76be-b529-4d9ad2b36c64"
        launchPreview(
            screen: "ssh-terminal-rex-list",
            colorScheme: "dark"
        )
        let prefix = "sshTerminal.rexList.\(hostID)."
        XCTAssertTrue(app.buttons[prefix + oppi].waitUntilExists(timeout: 15), "The Rex section did not list its sessions")

        // The session's own ⊕ adds a pane to it.
        XCTAssertTrue(app.buttons[prefix + oppi + ".newPane"].exists, "A session has no ⊕ New Pane")
        // The heading is the Rex, so its ⋯ carries New Session.
        let menu = app.buttons[prefix + "menu"]
        XCTAssertTrue(menu.waitUntilExists(timeout: 5), "The heading has no ⋯ menu")
        menu.tap()
        // The ＋ in the bar is titled New Session too, so the item is the element with
        // that label that is not the bar button.
        let newSession = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ AND identifier != %@", "New Session", "rex.newSession")
        ).firstMatch
        XCTAssertTrue(newSession.waitUntilExists(timeout: 5), "The heading must offer New Session")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()

        // Every session shows its panes until its chevron folds them.
        let pane = app.cells[prefix + "block:01a18a7e-911a-721b-a50b-14dfc0cc62ca"]
        XCTAssertTrue(pane.waitUntilExists(timeout: 5), "An open session lists its panes")
        let dotfilesDisclosure = app.buttons[prefix + dotfiles + ".disclosure"]
        XCTAssertEqual(dotfilesDisclosure.value as? String, "Expanded")
        dotfilesDisclosure.tap()
        XCTAssertTrue(waitFor((dotfilesDisclosure.value as? String) == "Collapsed"), "The chevron must fold the session")
        XCTAssertEqual(app.buttons[prefix + oppi + ".disclosure"].value as? String, "Expanded")
        XCTAssertTrue(pane.exists, "Folding one session leaves the other's panes")
        attachScreenshot("rex-screen-panes")
        assertRunning()
    }

    /// A pane's swipe closes that one pane, and the session keeps its other; a
    /// session's ⋯ closes the whole session, asking while it still has panes, and
    /// an emptied session closes on the same menu with nothing to ask.
    func testClosingAPaneBySwipeAndASessionFromItsMenu() {
        let hostID = "5E5E5E5E-0000-4000-8000-000000000001"
        let oppi = "session:01a18a26-6620-76be-b529-4d9ad2b36c63"
        let dotfiles = "session:01a18a26-6620-76be-b529-4d9ad2b36c64"
        let pi = "block:01a18a7e-911a-721b-a50b-14dfc0cc62ca"
        let claude = "block:01a18a26-6620-78ba-80d4-4e8caa018b37"
        let codex = "block:01a18a7e-911a-721b-a50b-14dfc0cc62cc"
        launchPreview(screen: "ssh-terminal-rex-list", colorScheme: "dark")
        let prefix = "sshTerminal.rexList.\(hostID)."
        XCTAssertTrue(app.buttons[prefix + oppi].waitUntilExists(timeout: 15), "The Rex section did not list its sessions")

        // A pane's swipe offers Close; the pane's row goes, the session and its
        // other pane stay.
        let piRow = app.cells[prefix + pi]
        XCTAssertTrue(piRow.waitUntilExists(timeout: 5), "The session lists its panes")
        piRow.swipeLeft()
        let closePane = app.buttons["Close"].firstMatch
        XCTAssertTrue(closePane.waitUntilExists(timeout: 5), "A pane's swipe has no Close")
        attachScreenshot("rex-pane-swipe-close")
        closePane.tap()
        XCTAssertTrue(waitFor(!piRow.exists, timeout: 5), "The closed pane leaves the list")
        XCTAssertTrue(app.cells[prefix + claude].exists, "The session keeps its other pane")
        XCTAssertTrue(app.buttons[prefix + oppi].exists, "Closing a pane leaves its session")

        // The session's ⋯ carries Close Session; with a pane still in it, it asks
        // first, and confirming takes the session and its panes away.
        let menu = app.buttons[prefix + oppi + ".menu"]
        XCTAssertTrue(menu.waitUntilExists(timeout: 5), "A session's heading has no ⋯")
        menu.tap()
        let closeSession = app.buttons["Close Session"].firstMatch
        XCTAssertTrue(closeSession.waitUntilExists(timeout: 5), "The session menu offers Close Session")
        attachScreenshot("rex-session-menu")
        closeSession.tap()
        // The alert's confirming button, by its identifier: iOS 27 exposes an
        // alert's action twice in the tree, so the label is ambiguous.
        let confirm = app.buttons["sshTerminal.rexList.close.confirm"].firstMatch
        XCTAssertTrue(confirm.waitUntilExists(timeout: 5), "Closing a session with panes asks first")
        confirm.tap()
        XCTAssertTrue(waitFor(!app.buttons[prefix + oppi].exists, timeout: 5), "The closed session leaves the list")
        XCTAssertTrue(waitFor(!app.cells[prefix + claude].exists, timeout: 5), "Its panes go with it")

        // dotfiles' only pane closes the same way; the session stays as its heading
        // saying No panes, with nothing to fold, and its ⋯ now closes it with
        // nothing to ask.
        let codexRow = app.cells[prefix + codex]
        XCTAssertTrue(codexRow.waitUntilExists(timeout: 5))
        codexRow.swipeLeft()
        let closeLastPane = app.buttons["Close"].firstMatch
        XCTAssertTrue(closeLastPane.waitUntilExists(timeout: 5))
        closeLastPane.tap()
        let emptied = app.buttons[prefix + dotfiles]
        XCTAssertTrue(waitFor(emptied.exists && emptied.label == "dotfiles, No panes", timeout: 5), "An emptied session says it has no panes")
        XCTAssertFalse(app.buttons[prefix + dotfiles + ".disclosure"].exists, "An empty session has nothing to fold")
        attachScreenshot("rex-session-no-panes")
        app.buttons[prefix + dotfiles + ".menu"].tap()
        let closeEmpty = app.buttons["Close Session"].firstMatch
        XCTAssertTrue(closeEmpty.waitUntilExists(timeout: 5))
        closeEmpty.tap()
        XCTAssertTrue(waitFor(!app.buttons[prefix + dotfiles].exists, timeout: 5), "An empty session closes without asking")
        XCTAssertFalse(app.alerts.firstMatch.exists, "Nothing was left to confirm")
        assertRunning()
    }
}
