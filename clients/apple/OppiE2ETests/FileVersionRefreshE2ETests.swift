import Foundation
import UIKit
import XCTest

/// Paired-server proof that an edited file is never shown from a stale cache:
/// a Markdown note draws a picture and a Vega-Lite chart over a CSV; both files
/// change on the server; opening the note again draws the new picture and the
/// new rows. Run through `clients/apple/scripts/e2e.sh --native`.
@MainActor
final class FileVersionRefreshE2ETests: E2ETestCase {
    nonisolated(unsafe) private var workspaceName = ""
    nonisolated(unsafe) private var directoryName = ""

    override var e2eLaunchesWorkspaceHomeOnly: Bool { true }

    override var e2eRequiresFreshLaunch: Bool { true }

    override func seedE2EFixtures() throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        workspaceName = "fresh-files-\(suffix)"
        directoryName = "oppi-e2e-fresh-files-\(suffix)"
        let fixture = try createLabWorkspaceFileFixture(
            directoryName: directoryName,
            filename: Self.noteName,
            base64: Data(Self.note.utf8).base64EncodedString()
        )
        try write(try Self.picture(width: 400, height: 200), as: "trend.png")
        try write(Data("week,km\n1,40\n2,52\n".utf8), as: "weekly.csv")
        _ = try createLabWorkspace(named: workspaceName, hostMount: fixture.hostMount)
    }

    func testAnEditedPictureAndChartDataShowWhenTheNoteOpensAgain() throws {
        XCTAssertTrue(revealWorkspace(named: workspaceName, timeout: 25), "Seeded workspace did not appear")
        app.buttons["workspace.open.\(workspaceName)"].coordinate(withNormalizedOffset: CGVector(dx: 0.90, dy: 0.50)).tap()
        XCTAssertTrue(app.buttons["workspace.files.open"].waitForExistence(timeout: 15), "Workspace detail did not load")
        tap(app.buttons["workspace.files.open"], named: "workspace files button")

        // The picture sits between the heading and the chart, so the chart's
        // top moves with the picture's height.
        let chartBefore = try openNote()
        let chartTopBefore = chartBefore.frame.minY
        let chartPixelsBefore = chartBefore.screenshot().pngRepresentation
        try saveReviewScreenshot(name: "1-before-edit")

        // Both files change on the server; the note itself does not.
        try write(try Self.picture(width: 400, height: 300), as: "trend.png")
        try write(Data("week,km\n1,40\n2,52\n3,61\n4,75\n".utf8), as: "weekly.csv")
        goBack()

        let chartAfter = try openNote()
        // 2:1 became 4:3: at the same width the picture is half again as tall.
        let lower = NSPredicate { _, _ in chartAfter.exists && chartAfter.frame.minY > chartTopBefore + 60 }
        wait(for: [XCTNSPredicateExpectation(predicate: lower, object: nil)], timeout: 15)
        XCTAssertGreaterThan(chartAfter.frame.minY, chartTopBefore + 60, "The edited picture shows, not the cached one")
        let redrawn = NSPredicate { _, _ in chartAfter.exists && chartAfter.screenshot().pngRepresentation != chartPixelsBefore }
        wait(for: [XCTNSPredicateExpectation(predicate: redrawn, object: nil)], timeout: 15)
        try saveReviewScreenshot(name: "2-after-edit")
    }

    // MARK: Helpers

    /// Opens the note and waits for its chart; the picture above it is drawn by then.
    private func openNote() throws -> XCUIElement {
        let row = app.staticTexts[Self.noteName]
        XCTAssertTrue(row.waitForExistence(timeout: 15), "The note is not listed")
        tap(row, named: "note row")
        let chart = app.descendants(matching: .any)["vegaLite.chart.open"].firstMatch
        XCTAssertTrue(chart.waitForExistence(timeout: 20), "The chart did not draw")
        // Let the picture's height settle before anything measures the chart's place.
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        return chart
    }

    private func goBack() {
        let back = app.navigationBars.buttons["BackButton"].firstMatch
        if back.exists { back.tap() } else { app.navigationBars.buttons.element(boundBy: 0).tap() }
        XCTAssertTrue(app.staticTexts[Self.noteName].waitForExistence(timeout: 15), "Back did not return to the folder")
    }

    private func write(_ data: Data, as name: String) throws {
        _ = try createLabWorkspaceFileFixture(directoryName: directoryName, filename: name, base64: data.base64EncodedString())
    }

    private func saveReviewScreenshot(name: String) throws {
        _ = try saveLabScreenshot(name: "file-version-\(name)")
    }

    nonisolated private static let noteName = "fresh-note.md"

    nonisolated private static let note = """
    # Fresh files

    ![Trend](trend.png)

    ```vega-lite
    {"title": "Weekly km", "data": {"url": "weekly.csv"}, "mark": "bar", "encoding": {"x": {"field": "week", "type": "ordinal"}, "y": {"field": "km", "type": "quantitative"}}}
    ```
    """

    private static func picture(width: CGFloat, height: CGFloat) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: width, height: height)
        return try XCTUnwrap(UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }.pngData())
    }
}
