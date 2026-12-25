import XCTest

/// Oppi without a computer, in the real app from a fresh install (sim-pool
/// uninstalls the app and resets the Keychain, so nothing is paired):
/// onboarding's Continue Without a Computer, under More Ways to Connect, opens the local home, its text
/// survives a relaunch that skips onboarding, Settings lists only pages that
/// work without a server, and Connect a Computer opens the pairing sheet,
/// whose Cancel comes back to the local home. Pinned to the dark theme so the
/// captures match.
@MainActor
final class LocalModeUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    private static let typed = "Pick up oat milk, then call the dentist about Thursday."

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Local mode tests are simulator-only")
#endif
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testContinueWithoutComputerDictationSettingsAndRelaunch() {
        launchApp()
        let moreWays = app.buttons["onboarding.moreWays"]
        XCTAssertTrue(moreWays.waitUntilExists(timeout: 20), "Onboarding does not offer More Ways to Connect")
        attachScreenshot("1-onboarding")
        moreWays.tap()
        let local = app.buttons["onboarding.local"]
        XCTAssertTrue(local.waitUntilExists(timeout: 5), "More Ways to Connect does not offer Continue Without a Computer")
        attachScreenshot("1-onboarding-more-ways")

        local.tap()
        let text = app.textViews["localHome.text"]
        let mic = app.buttons["localHome.mic"]
        XCTAssertTrue(mic.waitUntilExists(timeout: 10), "Continue Without a Computer did not open the local home")
        XCTAssertTrue(text.exists, "The local home has no text")
        XCTAssertFalse(app.buttons["localHome.copy"].isEnabled, "Copy needs text")
        let emptyConnect = app.buttons["localHome.empty.connect"]
        XCTAssertTrue(emptyConnect.exists, "The empty text shows no empty state")
        attachScreenshot("2-local-home-empty")

        // Above the empty state, whose button sits mid-text.
        text.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
        text.typeText(Self.typed)
        XCTAssertTrue(emptyConnect.waitUntilGone(timeout: 3), "The empty state stays over the text")
        attachScreenshot("3-local-home-text")
        app.buttons["localHome.copy"].tap()
        XCTAssertTrue(waitFor(app.staticTexts["localHome.status"].label == "Copied", timeout: 3), "Copy did not say Copied")

        app.buttons["localHome.settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitUntilExists(timeout: 5), "Settings did not open")
        XCTAssertTrue(app.buttons["settings.row.voice"].waitUntilExists(timeout: 5), "Settings lists no Voice & Dictation")
        for serverBacked in ["settings.addServer", "settings.row.chat", "settings.row.sessions", "settings.row.text", "settings.sshTerminal"] {
            XCTAssertFalse(app.buttons[serverBacked].exists, "\(serverBacked) shows without a server")
        }
        attachScreenshot("4-settings-local")
        app.buttons["settings.row.voice"].tap()
        XCTAssertTrue(app.navigationBars["Voice & Dictation"].waitUntilExists(timeout: 5), "Voice & Dictation did not open")
        attachScreenshot("5-settings-voice")
        goBack()
        XCTAssertTrue(app.navigationBars["Settings"].waitUntilExists(timeout: 5))
        goBack()
        XCTAssertTrue(mic.waitUntilExists(timeout: 5), "Back did not return to the local home")

        app.buttons["localHome.connect"].tap()
        let cancel = app.buttons["onboarding.cancel"]
        XCTAssertTrue(cancel.waitUntilExists(timeout: 5), "Connect a Computer did not open the pairing sheet")
        attachScreenshot("6-connect-sheet")
        moreWays.tap()
        XCTAssertTrue(app.buttons["onboarding.manual"].waitUntilExists(timeout: 5), "More Ways to Connect does not offer manual entry")
        XCTAssertFalse(local.exists, "Add Server offers Continue Without a Computer")
        cancel.tap()
        XCTAssertTrue(cancel.waitUntilGone(timeout: 5), "Cancel did not close the pairing sheet")
        XCTAssertTrue(mic.exists, "Cancel did not come back to the local home")

        // Relaunch: the choice and the text stay, and onboarding does not show.
        launchApp()
        XCTAssertTrue(app.buttons["localHome.mic"].waitUntilExists(timeout: 20), "Relaunch did not open the local home")
        XCTAssertFalse(app.buttons["onboarding.moreWays"].exists, "Relaunch showed onboarding")
        XCTAssertEqual(app.textViews["localHome.text"].value as? String, Self.typed, "The text did not survive the relaunch")
        attachScreenshot("7-relaunch")
        assertRunning()
    }

    // MARK: - Steps

    /// The real app, not a preview. Every launch in the test shares its reset
    /// token, so a relaunch keeps what the first launch saved.
    private func launchApp() {
        app?.terminate()
        let application = OppiTestLaunch.makeApp()
        application.launchArguments += [
            "-dev.chenda.Oppi.theme.mode", "manual",
            "-dev.chenda.Oppi.theme.id", "dark",
        ]
        application.launch()
        app = application
    }

    private func goBack() {
        app.buttons["BackButton"].firstMatch.tap()
    }
}
