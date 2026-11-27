import Foundation
import XCTest

/// A real note on a paired server, opened from the workspace's Files in the reader: a run's laps
/// file embedded beside the chart that reads it in a `::: {layout-ncol=2}` row, its route
/// embedded as a map, and a heart-rate chart. On an iPad the row stands side by side; on an
/// iPhone, where two columns would be narrower than 280 points, it stacks. Scrubbing the pace
/// chart marks the lap's row in the embedded table and a dot on the route. Run through
/// `clients/apple/scripts/e2e.sh --native` (iPad: `OPPI_SIM_DEVICE_PROFILE=ipad`); screenshots
/// land in `/tmp/oppi-screenshots/`.
@MainActor
final class DocumentGrammarLabE2ETests: E2ETestCase {
    nonisolated(unsafe) private var workspaceName = ""
    nonisolated(unsafe) private var directoryName = ""

    override var e2eLaunchesWorkspaceHomeOnly: Bool { true }

    override var e2eRequiresFreshLaunch: Bool { true }

    override func seedE2EFixtures() throws {
        let suffix = UUID().uuidString.prefix(8).lowercased()
        workspaceName = "run-notes-\(suffix)"
        directoryName = "oppi-e2e-run-notes-\(suffix)"
        let fixture = try createLabWorkspaceFileFixture(
            directoryName: directoryName,
            filename: Self.noteName,
            base64: Data(Self.note.utf8).base64EncodedString()
        )
        for (name, text) in [("laps.csv", Self.lapsCSV), ("stream.csv", Self.streamCSV), ("route.geojson", Self.routeGeoJSON)] {
            _ = try createLabWorkspaceFileFixture(directoryName: directoryName, filename: name, base64: Data(text.utf8).base64EncodedString())
        }
        _ = try createLabWorkspace(named: workspaceName, hostMount: fixture.hostMount)
    }

    func testTheNotesLayoutRowEmbedsTheLapsBesideTheirChartAndAScrubMarksTheLap() throws {
        let device = min(app.frame.width, app.frame.height) >= 700 ? "ipad" : "iphone"
        // An iPad in landscape gives the reader room for two columns beside the sidebar.
        if device == "ipad" { XCUIDevice.shared.orientation = .landscapeLeft }
        XCTAssertTrue(revealWorkspace(named: workspaceName, timeout: 25), "Seeded workspace did not appear")
        app.buttons["workspace.open.\(workspaceName)"].coordinate(withNormalizedOffset: CGVector(dx: 0.90, dy: 0.50)).tap()
        XCTAssertTrue(app.buttons["workspace.files.open"].waitForExistence(timeout: 15), "Workspace detail did not load")
        tap(app.buttons["workspace.files.open"], named: "workspace files button")
        let row = app.staticTexts[Self.noteName]
        XCTAssertTrue(row.waitForExistence(timeout: 15), "The note is not listed")
        tap(row, named: "note row")

        let table = app.descendants(matching: .any)["delimited-table.grid"].firstMatch
        let pace = chart("Pace by lap")
        XCTAssertTrue(table.waitForExistence(timeout: 20), "The embedded laps file did not draw as a table")
        XCTAssertTrue(pace.waitForExistence(timeout: 20), "The pace chart did not draw")
        // Let the reader settle its heights before anything is measured.
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        // A layout row is scoped to the document segment that draws it, so more than one
        // layout in a note keeps its own identifier.
        let layoutRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier MATCHES %@", #"markdown\.layout\.[0-9]+"#))
            .firstMatch
        XCTAssertTrue(layoutRow.exists, "The layout div draws as a row")
        // Two columns of at least 280 points and their 12-point gap, or one stacked.
        if layoutRow.frame.width >= 572 {
            XCTAssertEqual(table.frame.minY, pace.frame.minY, accuracy: 40, "side by side: \(table.frame) \(pace.frame)")
            XCTAssertGreaterThan(pace.frame.minX, table.frame.minX + 200, "the chart sits in the second column")
        } else {
            XCTAssertGreaterThanOrEqual(pace.frame.minY, table.frame.maxY - 1, "stacked: \(table.frame) \(pace.frame)")
        }
        if device == "ipad" { XCTAssertGreaterThanOrEqual(layoutRow.frame.width, 572, "an iPad in landscape has room for both columns") }
        if device == "iphone" { XCTAssertLessThan(layoutRow.frame.width, 572, "an iPhone stacks the columns") }
        try saveScreenshot("doc-grammar-\(device)-1-layout")

        // Scrub the pace chart over its later laps: the table marks the nearest lap's row.
        if !pace.isHittable { scrollReader() }
        let start = pace.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.6))
        let end = pace.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.6))
        start.press(forDuration: 0.8, thenDragTo: end, withVelocity: 120, thenHoldForDuration: 0.6)
        let marked = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH 'dataTable.row.' AND value == 'Selected'"
        ))
        XCTAssertTrue(marked.firstMatch.waitForExistence(timeout: 6), "The embedded table follows the scrub")
        XCTAssertTrue(waitForValue(pace, containing: "split: "), "The pace chart reads out the scrubbed lap: \(pace.value ?? "")")
        try saveScreenshot("doc-grammar-\(device)-2-scrub")

        // The route below follows the same scrub with a dot on the lap; scroll it fully on screen.
        let map = app.descendants(matching: .any)["geojson.diagram.open"].firstMatch
        let screenBottom = app.windows.firstMatch.frame.maxY
        for _ in 0 ..< 8 where !(map.exists && map.isHittable && map.frame.maxY < screenBottom - 40) {
            scrollReader()
        }
        XCTAssertTrue(map.waitForExistence(timeout: 10), "The embedded route did not draw as a map")
        XCTAssertTrue(waitForValue(map, containing: "points"), "The map marks the scrubbed lap: \(map.value ?? "")")
        try saveScreenshot("doc-grammar-\(device)-3-map")
    }

    // MARK: Helpers

    /// The whole screen, upright, attached and in `/tmp/oppi-screenshots/`. `saveLabScreenshot`
    /// captures the app, which an iPad mini in landscape returns cropped on a portrait canvas.
    private func saveScreenshot(_ name: String) throws {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(uprightScreenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let directory = URL(fileURLWithPath: "/tmp/oppi-screenshots", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try screenshot.uprightPNG.write(to: directory.appendingPathComponent("\(name).png"), options: .atomic)
    }

    private func chart(_ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'vegaLite.chart.open' AND label == %@", "Chart: \(title)"
        )).firstMatch
    }

    /// A slow drag up on the reader's side of the window: a press too short to scrub a chart.
    private func scrollReader() {
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.72))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.38)), withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    private func waitForValue(_ element: XCUIElement, containing text: String, timeout: TimeInterval = 6) -> Bool {
        let predicate = NSPredicate(format: "value CONTAINS %@", text)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    // MARK: The note and its files

    nonisolated private static let noteName = "morning-run.md"

    /// Two laps of Green Lake: the first easy, the second steady.
    nonisolated private static let note = """
    # Morning run · Green Lake

    Two laps of the lake, the first easy and the second steady: 9.6 km in 48:02, average heart rate 151.

    ::: {layout-ncol=2}
    ![[laps.csv]]

    ```vega-lite
    {"title": "Pace by lap", "data": {"url": "laps.csv", "format": {"parse": {"lap": "number"}}}, "height": 190,
     "mark": {"type": "bar", "cornerRadiusEnd": 3},
     "encoding": {"x": {"field": "lap", "type": "ordinal", "title": "Lap", "axis": {"labelAngle": 0}},
      "y": {"field": "pace", "type": "quantitative", "title": "min/km", "scale": {"domain": [5.6, 4.4]},
            "axis": {"labelExpr": "floor(datum.value) + ':' + (round((datum.value % 1) * 60) < 10 ? '0' : '') + round((datum.value % 1) * 60)"}},
      "y2": {"datum": 5.6},
      "tooltip": [{"field": "lap"}, {"field": "time", "title": "split"}, {"field": "hr", "title": "HR"}]}}
    ```
    :::

    ## Route

    The second lap held 4:46/km from the boathouse on.

    ![[route.geojson]]

    ```vega-lite
    {"title": "Heart rate", "data": {"url": "stream.csv"}, "height": 150,
     "mark": {"type": "line", "strokeWidth": 1.6, "color": "#f7768e"},
     "encoding": {"x": {"field": "km", "type": "quantitative", "title": "km"},
      "y": {"field": "hr", "type": "quantitative", "title": "bpm", "scale": {"zero": false}},
      "tooltip": [{"field": "km", "format": ".1f"}, {"field": "hr", "title": "HR"}]}}
    ```
    """

    /// Pace through the run, in minutes per km: easy, then steady.
    nonisolated private static func pace(atKm km: Double) -> Double {
        let base = km < 4.8 ? 5.32 - km * 0.03 : 4.82 - (km - 4.8) * 0.012
        return base + 0.05 * sin(km * 2.1)
    }

    nonisolated private static func heartRate(atKm km: Double) -> Double {
        let drift = km < 4.8 ? 132 + km * 3.1 : 152 + (km - 4.8) * 2.2
        return drift + 2.5 * sin(km * 3.7)
    }

    /// One row per kilometre split, the last one 600 m.
    nonisolated private static let lapsCSV: String = {
        var rows = ["lap,km,time,pace,hr"]
        var start = 0.0
        for lap in 1 ... 10 {
            let end = min(Double(lap), 9.6)
            let middle = (start + end) / 2
            let minutesPerKm = pace(atKm: middle)
            let seconds = Int((minutesPerKm * 60 * (end - start)).rounded())
            rows.append(String(
                format: "%d,%.1f,%d:%02d,%.2f,%.0f", lap, end, seconds / 60, seconds % 60, minutesPerKm, heartRate(atKm: middle)
            ))
            start = end
        }
        return rows.joined(separator: "\n") + "\n"
    }()

    /// Every 100 m: the heart-rate chart's rows.
    nonisolated private static let streamCSV: String = {
        let rows = (0 ... 96).map { step -> String in
            let km = Double(step) * 0.1
            return String(format: "%.1f,%.0f,%.2f", km, heartRate(atKm: km), pace(atKm: km))
        }
        return "km,hr,pace\n" + rows.joined(separator: "\n") + "\n"
    }()

    /// The path around the lake, twice, with each vertex's km and lap for the charts to find.
    nonisolated private static let routeGeoJSON: String = {
        let center = (lat: 47.6797, lon: -122.3407)
        var coordinates: [String] = []
        var kms: [String] = []
        var laps: [String] = []
        for step in 0 ... 96 {
            let km = Double(step) * 0.1
            // 4.8 km a lap; the loop is an ellipse about the lake's size, wobbled like a shoreline.
            let angle = km / 4.8 * 2 * Double.pi
            let shore = 1 + 0.06 * sin(angle * 5) + 0.03 * cos(angle * 9)
            let lat = center.lat + 0.0086 * cos(angle) * shore
            let lon = center.lon + 0.0069 * sin(angle) * shore
            coordinates.append(String(format: "[%.6f,%.6f]", lon, lat))
            kms.append(String(format: "%.1f", km))
            laps.append("\(min(Int(km) + 1, 10))")
        }
        return """
        {"type": "FeatureCollection", "features": [
         {"type": "Feature", "properties": {"title": "Green Lake loop", "stroke": "#7aa2f7", "stroke-width": 4,
          "coordinateProperties": {"km": [\(kms.joined(separator: ","))], "lap": [\(laps.joined(separator: ","))]}},
          "geometry": {"type": "LineString", "coordinates": [\(coordinates.joined(separator: ","))]}},
         {"type": "Feature", "properties": {"title": "Boathouse", "marker-color": "#9ece6a"},
          "geometry": {"type": "Point", "coordinates": [\(String(format: "%.6f,%.6f", center.lon, center.lat + 0.0086))]}}
        ]}
        """
    }()
}
