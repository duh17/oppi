import XCTest

/// Native Vega-Lite charts on the `markdown-math` preview's `charts` page,
/// driven as a user would: touch and hold scrubs while a plain swipe keeps
/// scrolling, the heart-rate chart's cursor follows a scrub on the pace chart
/// (one `scrub` param in two blocks), a tap selects a lap bar, and a drag
/// scrubs full screen. A chart's accessibility value is its readout or what
/// it has selected; unit tests own the geometry and the selection rules.
@MainActor
final class VegaLiteInteractionUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("UI harness tests are simulator-only")
#endif
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let application = OppiTestLaunch.makeApp()
        application.launchArguments.append("--screenshot-preview")
        application.launchEnvironment["SCREENSHOT_SCREEN"] = "markdown-math"
        application.launchEnvironment["SCREENSHOT_MATH_PAGE"] = "charts"
        application.launch()
        app = application
        XCTAssertTrue(
            app.descendants(matching: .any)["screenshot.ready"].waitUntilExists(timeout: 10),
            "Charts preview did not become ready"
        )
    }

    private func chart(_ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'vegaLite.chart.open' AND label == %@", "Chart: \(title)"
        )).firstMatch
    }

    private func value(_ element: XCUIElement) -> String {
        element.value as? String ?? ""
    }

    private func waitForValue(_ element: XCUIElement, containing text: String, timeout: TimeInterval = 3) -> Bool {
        let predicate = NSPredicate(format: "value CONTAINS %@", text)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    private func waitForNoValue(_ element: XCUIElement, timeout: TimeInterval = 3) -> Bool {
        let predicate = NSPredicate { object, _ in ((object as? XCUIElement)?.value as? String ?? "").isEmpty }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    private func scrollUntilHittable(_ element: XCUIElement, up: Bool = true) {
        let scroll = app.scrollViews["markdownMath.scroll"]
        for _ in 0 ..< 12 where !element.isHittable {
            if up { scroll.swipeUp(velocity: .slow) } else { scroll.swipeDown(velocity: .slow) }
        }
        XCTAssertTrue(element.isHittable, "\(element) never became hittable")
    }

    /// The pace chart scrubs under touch and hold and the heart-rate chart's
    /// cursor follows; a tap clears both. A tap on a lap bar selects that lap.
    /// Full screen, a direct drag scrubs.
    func testScrubLinksChartsTapSelectsALapAndFullScreenDragScrubs() {
        let pace = chart("Pace")
        let heartRate = chart("Heart rate")
        XCTAssertTrue(pace.waitUntilExists(timeout: 10), "The pace chart drew")
        XCTAssertTrue(heartRate.waitUntilExists(timeout: 10), "The heart-rate chart drew")
        let top = pace.frame.minY

        let start = pace.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.6))
        let end = pace.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.6))
        start.press(forDuration: 0.8, thenDragTo: end, withVelocity: 120, thenHoldForDuration: 0.6)
        XCTAssertTrue(waitForValue(pace, containing: " km"), "The pace readout stays after lifting: \(value(pace))")
        XCTAssertTrue(waitForValue(heartRate, containing: "selected"), "The heart-rate cursor follows: \(value(heartRate))")
        XCTAssertEqual(pace.frame.minY, top, accuracy: 1, "A scrub does not scroll the chat")

        pace.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap()
        XCTAssertTrue(waitForNoValue(pace), "A tap clears the scrub: \(value(pace))")
        XCTAssertTrue(waitForNoValue(heartRate), "and the linked cursor with it: \(value(heartRate))")

        let laps = chart("Mile splits by heart-rate zone")
        scrollUntilHittable(laps)
        laps.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72)).tap()
        XCTAssertTrue(waitForValue(laps, containing: "selected"), "A tap selects the lap: \(value(laps))")
        XCTAssertTrue(value(laps).hasPrefix("lap "), value(laps))

        scrollUntilHittable(pace, up: false)
        pace.tap()
        let fullScreen = app.descendants(matching: .any)["vegaLite.fullScreen.chart"]
        XCTAssertTrue(fullScreen.waitUntilExists(timeout: 6), "A tap with nothing selected opens the chart full screen")
        fullScreen.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.55))
            .press(forDuration: 0.05, thenDragTo: fullScreen.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.55)), withVelocity: 150, thenHoldForDuration: 0.6)
        XCTAssertTrue(waitForValue(fullScreen, containing: " km"), "A drag scrubs full screen: \(value(fullScreen))")
    }

    /// A plain swipe that starts on a chart scrolls the chat and scrubs nothing.
    func testASwipeOnAChartScrollsTheChat() {
        let pace = chart("Pace")
        XCTAssertTrue(pace.waitUntilExists(timeout: 10), "The pace chart drew")
        let top = pace.frame.minY
        pace.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            .press(forDuration: 0.01, thenDragTo: pace.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: -0.6)), withVelocity: 1500, thenHoldForDuration: 0)
        XCTAssertLessThan(pace.frame.minY, top - 40, "The chat scrolled")
        XCTAssertEqual(value(pace), "", "Nothing was scrubbed")
    }
}
