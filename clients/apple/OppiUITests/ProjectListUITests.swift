import XCTest

/// The sidebar's projects under a finger, over a made-up server whose projects nest
/// (`SCREENSHOT_SCREEN=project-list`): the chevron folds and nothing else, the row opens its project, whose
/// path then shows, and a long press opens the row's menu.
@MainActor
final class ProjectListUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("Sidebar journeys are simulator-only")
#endif
        continueAfterFailure = false
    }

    private func project(_ id: String) -> XCUIElement { app.buttons["workspace.project.\(id)"] }
    private func fold(_ id: String) -> XCUIElement { app.buttons["workspace.project.\(id).fold"] }

    func testTheChevronFoldsTheRowOpensAndALongPressShowsTheMenu() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The drawer on a phone")
        launchPreview(screen: "project-list", colorScheme: "dark", ready: nil)
        XCTAssertTrue(waitForSettledHittable(project("bakery"), timeout: 15), "The menu lists the projects")
        XCTAssertFalse(project("recipes").exists, "Projects start folded")
        XCTAssertEqual(project("bakery").value as? String, "Needs you, Collapsed")

        fold("bakery").tap()
        XCTAssertTrue(waitForSettledHittable(project("recipes")), "The chevron unfolds")
        XCTAssertTrue(project("bakery").isHittable, "and leaves the menu open")
        fold("bakery").tap()
        XCTAssertTrue(project("recipes").waitUntilGone(timeout: 5), "and folds")
        fold("bakery").tap()
        XCTAssertTrue(waitForSettledHittable(fold("recipes")))
        fold("recipes").tap()
        XCTAssertTrue(waitForSettledHittable(project("sourdough")))

        project("sourdough").press(forDuration: 1.2)
        let icon = app.buttons["workspace.project.icon"]
        XCTAssertTrue(icon.waitUntilExists(timeout: 5), "A long press shows the project's menu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)).tap()
        XCTAssertTrue(icon.waitUntilGone(timeout: 5))

        XCTAssertTrue(waitForSettledHittable(project("sourdough")))
        project("sourdough").tap()
        let title = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Sourdough, inside Bakery, Recipes'")).firstMatch
        XCTAssertTrue(title.waitUntilExists(timeout: 10), "The row opens its project")
        XCTAssertTrue(waitFor(!project("sourdough").isHittable), "and closes the menu")
    }

    /// Beside the project it shows, on the iPad mini in landscape: the open project's path is there from the
    /// start, and folding it away leaves the project open and its name marked on the row that holds it.
    func testFoldingTheOpenProjectAwayMarksTheRowThatHoldsIt() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "The split view needs the iPad mini in landscape")
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        launchPreview(screen: "project-list", environment: ["SCREENSHOT_PROJECT": "germination", "SCREENSHOT_ROW": "6"], colorScheme: "dark", ready: nil)
        XCTAssertTrue(waitForSettledHittable(project("seeds"), timeout: 15), "The open project's path shows")
        XCTAssertEqual(project("seeds").value as? String, "Expanded, Level 5, in Heirloom Varieties")
        capture("ipadmini-dark-landscape")
        fold("tomatoes").tap()
        XCTAssertTrue(project("heirloom").waitUntilGone(timeout: 5))
        XCTAssertEqual(project("tomatoes").value as? String, "Needs you, The open project is inside, Collapsed, Level 3")
        XCTAssertFalse(project("tomatoes").isSelected)
        capture("ipadmini-dark-landscape-folded-away")
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(uprightScreenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
