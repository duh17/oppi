import XCTest

/// Native Vega-Lite charts on the `markdown-math` preview's `charts` page,
/// driven as a user would: touch and hold scrubs while a plain swipe keeps
/// scrolling, the heart-rate chart's cursor follows a scrub on the pace chart
/// (their shared `km` column), a tap highlights a lap bar, and a drag scrubs
/// full screen. A chart's accessibility value is its readout or what it
/// highlights; unit tests own the geometry and the linking rules.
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
    /// cursor follows; a tap clears both. A tap on a lap bar highlights that
    /// lap and a second clears it. Full screen, a direct drag scrubs.
    func testScrubLinksChartsTapHighlightsALapAndFullScreenDragScrubs() {
        let pace = chart("Pace")
        let heartRate = chart("Heart rate")
        XCTAssertTrue(pace.waitUntilExists(timeout: 10), "The pace chart drew")
        XCTAssertTrue(heartRate.waitUntilExists(timeout: 10), "The heart-rate chart drew")
        let top = pace.frame.minY

        let start = pace.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.6))
        let end = pace.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.6))
        start.press(forDuration: 0.8, thenDragTo: end, withVelocity: 120, thenHoldForDuration: 0.6)
        XCTAssertTrue(waitForValue(pace, containing: " km"), "The pace readout stays after lifting: \(value(pace))")
        XCTAssertTrue(waitForValue(heartRate, containing: "HR: "), "The heart-rate cursor follows: \(value(heartRate))")
        XCTAssertEqual(pace.frame.minY, top, accuracy: 1, "A scrub does not scroll the chat")

        pace.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap()
        XCTAssertTrue(waitForNoValue(pace), "A tap clears the scrub: \(value(pace))")
        XCTAssertTrue(waitForNoValue(heartRate), "and the linked cursor with it: \(value(heartRate))")

        let laps = chart("Mile splits by heart-rate zone")
        scrollUntilHittable(laps)
        let lap = laps.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        lap.tap()
        XCTAssertTrue(waitForValue(laps, containing: "highlighted"), "A tap highlights the lap: \(value(laps))")
        XCTAssertTrue(value(laps).hasPrefix("lap "), value(laps))
        lap.tap()
        XCTAssertTrue(waitForNoValue(laps), "A second tap clears it: \(value(laps))")

        scrollUntilHittable(pace, up: false)
        pace.tap()
        let fullScreen = app.descendants(matching: .any)["vegaLite.fullScreen.chart"]
        XCTAssertTrue(fullScreen.waitUntilExists(timeout: 6), "A tap with nothing selected opens the chart full screen")
        fullScreen.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.55))
            .press(forDuration: 0.05, thenDragTo: fullScreen.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.55)), withVelocity: 150, thenHoldForDuration: 0.6)
        XCTAssertTrue(waitForValue(fullScreen, containing: " km"), "A drag scrubs full screen: \(value(fullScreen))")
    }

    /// On a chart with a colour legend, a tap on a chip hides its series and a
    /// long press shows only it; a scrub's readout lists every shown series.
    /// The grouped chart's first chip (Nov: the months sort by name) sits at
    /// the legend's left, its row at the chart's foot.
    func testALegendChipHidesAndSolosASeriesAndTheScrubReadsEveryShownSeries() {
        let months = chart("September to November")
        XCTAssertTrue(months.waitUntilExists(timeout: 10), "The grouped chart drew")
        scrollUntilHittable(months)
        // The chips sit at the chart's foot: bring all of it on screen.
        let scroll = app.scrollViews["markdownMath.scroll"]
        for _ in 0 ..< 6 where months.frame.maxY > app.windows.firstMatch.frame.maxY - 80 {
            let from = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.6))
            from.press(forDuration: 0.01, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -150)), withVelocity: 300, thenHoldForDuration: 0.3)
        }
        let novChip = months.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 1)).withOffset(CGVector(dx: 34, dy: -35))

        novChip.tap()
        XCTAssertTrue(waitForValue(months, containing: "Hidden: Nov"), "A tap hides Nov: \(value(months))")
        novChip.tap()
        XCTAssertTrue(waitForNoValue(months), "Another tap shows it again: \(value(months))")

        novChip.press(forDuration: 0.8)
        XCTAssertTrue(waitForValue(months, containing: "Hidden: Oct, Sep"), "A long press shows only Nov: \(value(months))")
        novChip.press(forDuration: 0.8)
        XCTAssertTrue(waitForNoValue(months), "Again shows every month: \(value(months))")

        // Categories sort by name too: Dining is the left band.
        let dining = months.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.45))
        dining.press(forDuration: 0.8, thenDragTo: months.coordinate(withNormalizedOffset: CGVector(dx: 0.32, dy: 0.45)), withVelocity: 60, thenHoldForDuration: 0.4)
        XCTAssertTrue(waitForValue(months, containing: "Dining"), "The readout names the category: \(value(months))")
        XCTAssertTrue(value(months).contains("Sep: 220") && value(months).contains("Nov: 395"), "and every month: \(value(months))")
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

/// A chart's legend in a real chat message (`chat-routes` with
/// `CHAT_ROUTES_CHART=1`): a long press on a chip solos its series and opens
/// no menu of the message's.
@MainActor
final class VegaLiteChatLegendUITests: XCTestCase {
    func testALongPressOnAChipInAChatMessageSolosItsSeriesAndOpensNoMenu() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("UI harness tests are simulator-only")
#endif
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = OppiTestLaunch.makeApp()
        app.launchArguments.append("--screenshot-preview")
        app.launchEnvironment["SCREENSHOT_SCREEN"] = "chat-routes"
        app.launchEnvironment["SCREENSHOT_COLOR_SCHEME"] = "dark"
        app.launchEnvironment["CHAT_ROUTES_CHART"] = "1"
        app.launch()
        let chart = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'vegaLite.chart.open' AND label == %@", "Chart: Sprint review"
        )).firstMatch
        XCTAssertTrue(chart.waitUntilExists(timeout: 15), "The chart drew in the chat")
        XCTAssertLessThan(chart.frame.maxY, app.windows.firstMatch.frame.maxY - 60, "The chart's legend is on screen")
        func hidden(_ text: String) -> Bool {
            let predicate = NSPredicate(format: "value CONTAINS %@", text)
            return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: chart)], timeout: 3) == .completed
        }

        // Bugs, the first chip, at the legend's left; its row at the chart's foot.
        let bugs = chart.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 1)).withOffset(CGVector(dx: 45, dy: -35))
        bugs.press(forDuration: 1.2)
        XCTAssertTrue(hidden("Hidden: Coverage"), "A long press shows only Bugs: \(chart.value as? String ?? "")")
        XCTAssertFalse(app.menuItems.firstMatch.exists, "No menu opened over the chat")
        XCTAssertFalse(app.buttons["Copy"].exists, "No message menu opened")

        bugs.press(forDuration: 1.2)
        let shown = NSPredicate { object, _ in ((object as? XCUIElement)?.value as? String ?? "").isEmpty }
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: shown, object: chart)], timeout: 3), .completed,
            "Again shows every series"
        )
        XCTAssertFalse(app.menuItems.firstMatch.exists, "Still no menu")
    }
}
