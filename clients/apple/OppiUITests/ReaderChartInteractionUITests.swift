import XCTest

/// Vega-Lite charts in the file reader, on the charts fixture
/// (`ReaderTaskEditFixture.chartsSeed`): a touch and hold on the heart-rate
/// chart scrubs it and the speed and power cursors follow (one `t1` param in
/// three blocks of the document), a tap clears the scrub, a tap on a lap bar
/// selects that lap, and full screen a drag scrubs. A chart's accessibility
/// value is its readout or what it has selected.
@MainActor
final class ReaderChartInteractionUITests: XCTestCase, PreviewUITestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
#if !targetEnvironment(simulator)
        throw XCTSkip("The reader's charts read the simulator's disk fixture")
#endif
        continueAfterFailure = false
    }

    private func launch() {
        XCUIDevice.shared.orientation = .portrait
        launchPreview(
            screen: "reader-task-edit",
            environment: ["OPPI_READER_TASK_FILE": "charts.org", "OPPI_READER_TASK_READONLY": "1"],
            colorScheme: "dark",
            readyTimeout: 20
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

    private func waitForValue(_ element: XCUIElement, containing text: String, timeout: TimeInterval = 4) -> Bool {
        let predicate = NSPredicate(format: "value CONTAINS %@", text)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    private func waitForNoValue(_ element: XCUIElement, timeout: TimeInterval = 4) -> Bool {
        let predicate = NSPredicate { object, _ in ((object as? XCUIElement)?.value as? String ?? "").isEmpty }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    private func scrollUntilHittable(_ element: XCUIElement, up: Bool = true) {
        let reader = app.collectionViews.firstMatch
        for _ in 0 ..< 12 where !element.isHittable {
            if up { reader.swipeUp(velocity: .slow) } else { reader.swipeDown(velocity: .slow) }
        }
        XCTAssertTrue(element.isHittable, "\(element) never became hittable")
    }

    /// Scrubbing the heart-rate chart moves the speed and power cursors (their
    /// shared `min` column); a tap clears all three; a tap on a lap bar
    /// highlights it and a second clears it; full screen, a drag scrubs.
    func testScrubLinksTheRidesChartsAndATapHighlightsALap() {
        launch()
        let heartRate = chart("Heart rate (bpm)")
        let speed = chart("Speed (km/h)")
        let power = chart("Power (W)")
        XCTAssertTrue(heartRate.waitUntilExists(timeout: 15), "The heart-rate chart drew")
        XCTAssertTrue(speed.waitUntilExists(timeout: 10), "The speed chart drew")
        let top = heartRate.frame.minY

        let start = heartRate.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6))
        let end = heartRate.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.6))
        start.press(forDuration: 0.8, thenDragTo: end, withVelocity: 120, thenHoldForDuration: 0.6)
        XCTAssertTrue(waitForValue(heartRate, containing: "HR: "), "The readout stays after lifting: \(value(heartRate))")
        XCTAssertTrue(waitForValue(speed, containing: "min: "), "The speed cursor follows: \(value(speed))")
        XCTAssertEqual(heartRate.frame.minY, top, accuracy: 1, "A scrub does not scroll the reader")
        scrollUntilHittable(power)
        XCTAssertTrue(waitForValue(power, containing: "min: "), "The power cursor follows: \(value(power))")

        power.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap()
        XCTAssertTrue(waitForNoValue(power), "A tap clears the scrub: \(value(power))")
        XCTAssertTrue(waitForNoValue(speed), "on every chart sharing it: \(value(speed))")

        let laps = chart("Laps")
        scrollUntilHittable(laps)
        let lap = laps.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        lap.tap()
        XCTAssertTrue(waitForValue(laps, containing: "highlighted"), "A tap highlights a lap: \(value(laps))")
        XCTAssertTrue(value(laps).hasPrefix("lap "), value(laps))
        lap.tap()
        XCTAssertTrue(waitForNoValue(laps), "A second tap clears it: \(value(laps))")

        scrollUntilHittable(power, up: false)
        power.tap()
        let fullScreen = app.descendants(matching: .any)["vegaLite.fullScreen.chart"]
        XCTAssertTrue(fullScreen.waitUntilExists(timeout: 6), "A tap with nothing selected opens the chart full screen")
        fullScreen.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.55))
            .press(forDuration: 0.05, thenDragTo: fullScreen.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.55)), withVelocity: 150, thenHoldForDuration: 0.6)
        XCTAssertTrue(waitForValue(fullScreen, containing: "km/h: "), "A drag scrubs full screen: \(value(fullScreen))")
    }
}
