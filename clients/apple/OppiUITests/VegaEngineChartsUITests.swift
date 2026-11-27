import XCTest

/// Charts outside the native Vega-Lite subset on the `markdown-math`
/// preview's `vega-engine` page: a native chart, then a facet, a `bin`
/// histogram, a `boxplot`, a `regression` layer and an `hconcat`, which draw
/// through the Vega engine (the fixture keeps them there with a `sample`
/// transform, which the subset lacks). Each draws as a chart, not its card, and
/// touch and hold reads a Vega-drawn mark out in the engine's words: the
/// histogram reads `rides: 3`, where the native renderer reads its bin instead
/// (`110–120 km: 3`). Unit tests own the scene drawing.
@MainActor
final class VegaEngineChartsUITests: XCTestCase {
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
        application.launchEnvironment["SCREENSHOT_MATH_PAGE"] = "vega-engine"
        application.launch()
        app = application
        XCTAssertTrue(
            app.descendants(matching: .any)["screenshot.ready"].waitUntilExists(timeout: 10),
            "Engine charts preview did not become ready"
        )
    }

    private func chart(_ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'vegaLite.chart.open' AND label == %@", label
        )).firstMatch
    }

    private func waitForValue(_ element: XCUIElement, containing text: String, timeout: TimeInterval = 4) -> Bool {
        let predicate = NSPredicate(format: "value CONTAINS %@", text)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    /// Scrolls until `element` sits whole on screen, then lets it be seen.
    private func reveal(_ element: XCUIElement) {
        let scroll = app.scrollViews["markdownMath.scroll"]
        XCTAssertTrue(element.waitUntilExists(timeout: 15), "\(element) drew")
        for _ in 0 ..< 14 where !(element.isHittable && app.windows.firstMatch.frame.contains(element.frame)) {
            scroll.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(element.isHittable, "\(element) never came on screen")
        Thread.sleep(forTimeInterval: 1.2)
    }

    /// Scrubs `element` left to right under touch and hold, and lifts.
    private func scrub(_ element: XCUIElement, at height: CGFloat = 0.6) {
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: height))
        let end = element.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: height))
        start.press(forDuration: 0.8, thenDragTo: end, withVelocity: 90, thenHoldForDuration: 0.8)
    }

    func testChartsOutsideTheSubsetDrawThroughVegaAndReadOut() {
        let native = chart("Chart: Weekly hours")
        reveal(native)
        scrub(native)
        XCTAssertTrue(waitForValue(native, containing: "Run"), "The native chart's readout: \(native.value ?? "")")

        let facet = chart("Chart: Weekly hours by sport")
        reveal(facet)
        scrub(facet, at: 0.3)
        XCTAssertTrue(waitForValue(facet, containing: "hours: "), "A facet cell reads out: \(facet.value ?? "")")

        let histogram = chart("Chart: Ride distance")
        reveal(histogram)
        scrub(histogram)
        XCTAssertTrue(waitForValue(histogram, containing: "rides: "), "A Vega-drawn bar reads its bin and count: \(histogram.value ?? "")")

        let boxplot = chart("Chart: Distance by sport")
        reveal(boxplot)
        scrub(boxplot, at: 0.5)
        XCTAssertTrue(waitForValue(boxplot, containing: "Median"), "A box reads its summary: \(boxplot.value ?? "")")

        let regression = chart("Chart: Ride distance against heart rate")
        reveal(regression)
        scrub(regression)
        XCTAssertTrue(waitForValue(regression, containing: "km: "), "A point reads out: \(regression.value ?? "")")

        // The hconcat has no title of its own.
        let concat = chart("Chart")
        reveal(concat)
        scrub(concat)
        XCTAssertTrue(waitForValue(concat, containing: "week: "), "A concat view reads out: \(concat.value ?? "")")

        XCTAssertFalse(app.descendants(matching: .any)["vegaLite.card"].exists, "No chart fell back to its card")
    }
}
