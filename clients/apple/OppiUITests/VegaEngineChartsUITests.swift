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

    /// Scrolls until `element` sits whole on screen (its top on screen when it is taller),
    /// then lets it be seen. Each step drags the page by the distance still to go and holds at
    /// the end, so the page does not coast: a swipe coasts as far as the host's load lets it,
    /// and one carried a chart from below the screen to above it without ever showing it.
    private func reveal(_ element: XCUIElement) {
        let scroll = app.scrollViews["markdownMath.scroll"]
        XCTAssertTrue(element.waitUntilExists(timeout: 15), "\(element) drew")
        for _ in 0 ..< 14 {
            let visible = scroll.frame.intersection(app.windows.firstMatch.frame).insetBy(dx: 0, dy: 8)
            let frame = element.frame
            let tall = frame.height > visible.height
            let fits = tall ? (visible.minY ... visible.minY + 16).contains(frame.minY) : visible.contains(frame)
            if fits, element.isHittable { break }
            // How far the page moves up (down when negative) to bring the chart 8 pt
            // inside the edge it has to clear.
            let distance = tall || frame.minY < visible.minY
                ? frame.minY - (visible.minY + 8)
                : frame.maxY - (visible.maxY - 8)
            let step = max(-visible.height * 0.4, min(visible.height * 0.4, distance))
            // A drag moves the page only once it passes the pan's slop, so that is added on.
            let drag = step + (step > 0 ? 12 : -12)
            // From the page's leading edge, clear of a chart's touch and hold.
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.5))
            start.press(
                forDuration: 0.05,
                thenDragTo: start.withOffset(CGVector(dx: 0, dy: -drag)),
                withVelocity: .slow,
                thenHoldForDuration: 0.3
            )
        }
        XCTAssertTrue(element.isHittable, "\(element) never came on screen")
        Thread.sleep(forTimeInterval: 1.2)
    }

    /// Scrubs `element` left to right under touch and hold, and lifts. The element is the whole
    /// block, but the press has to start on the drawn plot: a scrub starts only there. An engine
    /// chart draws at its natural width (about 360 pt) and is never scaled up, so in a wider block
    /// (an iPad's) it sits centred with empty margins either side. The scrub runs 100 pt either
    /// side of the block's centre, which lies on the plot for this fixture's charts: each is about
    /// 360 pt wide with its plot spanning the centre. A much narrower chart would need less.
    private func scrub(_ element: XCUIElement, at height: CGFloat = 0.6) {
        let reach: CGFloat = 100
        let centre = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: height))
        let start = centre.withOffset(CGVector(dx: -reach, dy: 0))
        let end = centre.withOffset(CGVector(dx: reach, dy: 0))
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
