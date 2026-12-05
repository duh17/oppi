import XCTest

/// A server that refused this device's pairing, in the production shell over
/// the chat-routes fixtures (`SCREENSHOT_SCREEN=pane-restore`,
/// `PANE_RESTORE_UNPAIRED=1`): Pinned says Not Paired with Pair Again and
/// Switch Server, the Switch Server menu lists the other server and none of
/// the unpaired server's own pages, the server row offers Pair Again, and a
/// chat keeps its timeline with the notice above its composer.
@MainActor
final class UnpairedServerUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    private let title = "Not Paired with mac-studio"

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Preview tests are simulator-only")
#endif
        continueAfterFailure = false
    }

    func testOnAnIPadPinnedAndTheServerRowSayNotPaired() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("The split shell with its sidebar is the iPad's")
        }
        // Landscape: the split shell keeps its sidebar beside the content.
        launch(orientation: .landscapeLeft)
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let sidebarNotice = app.descendants(matching: .any)["workspace.sidebar.unpaired"]
        XCTAssertTrue(sidebarNotice.waitUntilExists(timeout: 10), "The sidebar's workspaces say it is not paired")
        XCTAssertEqual(sidebarNotice.label, title)
        XCTAssertFalse(app.staticTexts["Saved workspaces may be out of date"].exists, "not that they may be out of date")
        attachScreenCapture("ipad-sidebar")

        let pinned = app.descendants(matching: .any)["workspace.pinned.open"]
        XCTAssertTrue(pinned.waitUntilExists(timeout: 10), "The sidebar offers Pinned")
        pinned.tap()

        XCTAssertTrue(app.staticTexts[title].waitUntilExists(timeout: 10), "Pinned says it is not paired")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Pair this iPad again with a new code from mac-studio'"))
            .firstMatch.exists, "and what pairing again needs")
        XCTAssertTrue(app.buttons["Pair Again"].exists, "Pinned offers Pair Again")
        let switchServer = app.buttons["Switch Server"]
        XCTAssertTrue(switchServer.exists, "and Switch Server")
        attachScreenCapture("ipad-pinned")

        switchServer.tap()
        let mini = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'mac-mini'")).firstMatch
        XCTAssertTrue(mini.waitUntilExists(timeout: 5), "Switch Server lists the other server")
        XCTAssertFalse(app.buttons["Usage"].exists, "and none of the unpaired server's own pages")
        attachScreenCapture("ipad-switch-server")
        app.tap()

        let settings = app.descendants(matching: .any)["workspace.settings.open"]
        XCTAssertTrue(settings.waitUntilExists(timeout: 5), "The sidebar offers Settings")
        settings.tap()
        let pairAgain = app.buttons["settings.server.sha256:pane-restore.pairAgain"]
        XCTAssertTrue(pairAgain.waitUntilExists(timeout: 10), "The server row offers Pair Again")
        XCTAssertEqual(pairAgain.label, "Pair Again with mac-studio", "VoiceOver names the server")
        XCTAssertTrue(app.staticTexts["Not Paired"].exists, "The row's state reads Not Paired")
        attachScreenCapture("ipad-server-row")
    }

    func testOnAPhoneAChatKeepsItsTimelineAndSaysItIsNotPaired() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("The chat's full-width composer is the phone's")
        }
        launch()
        let session = app.descendants(matching: .any)["session.nav.chat-routes-session"]
        XCTAssertTrue(session.waitUntilExists(timeout: 10), "The fixture session is listed")
        let listNotice = app.descendants(matching: .any)["workspace.sessionList.unpaired"]
        XCTAssertTrue(listNotice.waitUntilExists(timeout: 10), "The session list says it is not paired")
        XCTAssertTrue(app.staticTexts[title].exists)
        XCTAssertTrue(app.buttons["workspace.sessionList.unpaired.pairAgain"].exists, "with Pair Again")
        XCTAssertFalse(
            app.descendants(matching: .any)["workspace.sessionList.cachedWarning"].exists,
            "in place of Pull to retry"
        )
        attachScreenCapture("phone-session-list")
        session.tap()

        let notice = app.descendants(matching: .any)["chat.unpaired.message"]
        XCTAssertTrue(notice.waitUntilExists(timeout: 10), "The chat says it is not paired")
        XCTAssertEqual(notice.label, title)
        XCTAssertTrue(app.buttons["chat.unpaired.pairAgain"].exists, "with Pair Again")
        let composer = app.descendants(matching: .any)["chat.input"]
        XCTAssertTrue(composer.exists, "The composer stays")
        XCTAssertLessThan(notice.frame.maxY, composer.frame.maxY, "The notice sits above the composer")
        attachScreenCapture("phone-chat")
    }

    private func launch(orientation: UIDeviceOrientation = .portrait) {
        XCUIDevice.shared.orientation = orientation
        launchPreview(
            screen: "pane-restore",
            environment: ["PANE_RESTORE_PINS": "1", "PANE_RESTORE_UNPAIRED": "1"],
            colorScheme: "dark",
            ready: nil
        )
    }

    /// The screen's capture, upright on the iPad.
    private func attachScreenCapture(_ name: String) {
        let attachment = XCTAttachment(uprightScreenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
