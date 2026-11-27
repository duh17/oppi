import XCTest

/// The living π in 3D from the sidebar's app icon, over fixture services
/// (`SCREENSHOT_SCREEN=workspace-shell`): a long press on the mark opens the
/// scene in a sheet, the model loads and animates, and Done closes it. The mark
/// is not a button, so the sheet comes only from the press.
@MainActor
final class LivingPiSceneUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Gesture journeys are simulator-only")
#endif
        continueAfterFailure = false
    }

    /// The compact shell: the mark heads the drawer.
    func testLongPressOnTheAppIconOpensTheSceneOnIPhone() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The drawer on a phone")
        XCUIDevice.shared.orientation = .portrait
        launchShell()
        app.buttons["workspace.sidebar.open"].tap()
        let icon = app.descendants(matching: .any)["workspace.sidebar.appIcon"]
        XCTAssertTrue(icon.waitUntilExists(timeout: 10), "The drawer did not open on its header")
        openSceneAndClose(from: icon)
    }

    /// The split shell: the mark heads the sidebar, which is always in view.
    func testLongPressOnTheAppIconOpensTheSceneOnTheIPadMini() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "The split view needs the iPad mini")
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        launchShell()
        let icon = app.descendants(matching: .any)["workspace.sidebar.appIcon"]
        XCTAssertTrue(icon.waitUntilExists(timeout: 10), "The sidebar has no app icon")
        openSceneAndClose(from: icon)
    }

    private func openSceneAndClose(from icon: XCUIElement) {
        icon.press(forDuration: 0.8)
        let scene = app.descendants(matching: .any)["workspace.appIcon.scene"]
        XCTAssertTrue(scene.waitUntilExists(timeout: 10), "The long press opened no scene")
        // The play control appears with the model: it says the file loaded and
        // brought an animation to loop.
        XCTAssertTrue(
            app.buttons["model3D.playPause"].waitUntilExists(timeout: 20),
            "The scene loaded no animation to play"
        )
        attachScreenshot("living-pi-scene")
        // The loop runs 8 s: hold past a third of it, so the scene is proven to
        // stay up and keep playing rather than play one frame and settle.
        hold(for: 3)

        let done = app.buttons["workspace.appIcon.done"]
        XCTAssertTrue(done.waitUntilExists(timeout: 5), "The scene sheet has no Done")
        done.tap()
        XCTAssertTrue(scene.waitUntilGone(timeout: 10), "Done did not close the scene")
    }

    private func launchShell() {
        launchPreview(screen: "workspace-shell", colorScheme: "dark", ready: nil)
        XCTAssertTrue(app.collectionViews["workspace.sessionList"].waitUntilExists(timeout: 10), "The workspace shell did not appear")
    }
}
