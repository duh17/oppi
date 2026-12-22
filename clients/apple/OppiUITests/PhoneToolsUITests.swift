import XCTest

/// Phone tools for paired servers in the app: the approval sheet (`SCREENSHOT_SCREEN=phone-tools-approval`) for a
/// `calendar_create_event` call from a server session names the session and its model on the server, shows every
/// field the event adds above the answers, and offers Always Allow for servers.
@MainActor
final class PhoneToolsUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Phone tools UI tests are simulator-only")
#endif
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func testServerApprovalSheetNamesTheCallerAndOffersAlwaysAllow() throws {
        launchPreview(screen: "phone-tools-approval", colorScheme: "dark")
        let allowOnce = app.buttons["phoneTools.approval.allowOnce"]
        XCTAssertTrue(allowOnce.waitUntilExists(timeout: 10), "The phone tools approval sheet did not show")
        XCTAssertTrue(app.navigationBars["Add an event to your calendar?"].exists, "The sheet has the wrong title")

        let session = app.staticTexts["phoneTools.approval.header.session"]
        XCTAssertTrue(session.isHittable && !session.label.isEmpty, "The header does not name the session")
        let caller = app.staticTexts["phoneTools.approval.header.caller"]
        XCTAssertEqual(caller.label, "Planner · anthropic/claude-sonnet-5-5 on studio")
        XCTAssertTrue(app.staticTexts["phoneTools.approval.expires"].label.hasPrefix("Expires in"))

        let alwaysAllow = app.buttons["phoneTools.approval.alwaysAllow"]
        XCTAssertEqual(alwaysAllow.label, "Always Allow from Servers")
        XCTAssertTrue(app.staticTexts["phoneTools.approval.note"].label.contains("Always Allow adds without asking from any server session."))
        XCTAssertTrue(app.staticTexts["phoneTools.approval.note"].label.contains("Leaving Oppi denies this request."))
        assertShownWithoutScrolling([
            "phoneTools.approval.detail.title", "phoneTools.approval.detail.starts",
            "phoneTools.approval.detail.ends", "phoneTools.approval.detail.calendar",
        ])
        attachScreenshot("phone-tools-approval")

        allowOnce.tap()
        XCTAssertTrue(allowOnce.waitUntilGone(timeout: 5), "Allow Once did not close the sheet")
        assertRunning()
    }

    /// The sheet as presented shows who asks, the countdown, and these rows, above the answers.
    private func assertShownWithoutScrolling(_ rows: [String]) {
        let answers = app.buttons["phoneTools.approval.allowOnce"].frame
        for row in rows {
            let cell = app.cells[row]
            XCTAssertTrue(cell.isHittable && cell.frame.maxY <= answers.minY + 1, "\(row) is not shown above the answers")
        }
    }
}
