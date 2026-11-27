import CoreLocation
import Foundation
import Testing
import UIKit
@testable import Oppi

/// Blocks that link by column name (view grammar §3, `VegaLiteLinking`):
/// which fences take part, what a document's charts link on, how a shared
/// value matches each block's rows, and that two messages never link.
@Suite("Vega-Lite linked blocks")
struct VegaLiteLinkingTests {
    // MARK: Which blocks take part

    @Test func fenceAttributesFollowTheLanguage() {
        let fence = MarkdownFenceInfo("CSV src=runs/laps.csv  id=laps")
        #expect(fence.language == "csv")
        #expect(fence["src"] == "runs/laps.csv")
        #expect(fence["id"] == "laps")
        #expect(fence.attributes.count == 2)
        // A bare word, an empty value and an empty key are skipped; the first of two keys wins.
        #expect(MarkdownFenceInfo("geojson title src= =x src=a src=b").attributes == ["src": "a"])
    }

    private static let lapBars = #"""
    {"data": {"url": "laps.csv"}, "mark": "bar",
     "encoding": {"x": {"field": "lap", "type": "ordinal"}, "y": {"field": "hr", "type": "quantitative"},
      "color": {"field": "sport", "type": "nominal"}, "detail": {"field": "split"}, "tooltip": [{"field": "pace"}]}}
    """#

    @Test func aDataFenceIsATableWithSrcOrAColumnAChartEncodesAndAPlainOneStaysCode() {
        func segment(_ info: String, _ code: String = "lap,note\n1,easy") -> FlatSegment? {
            let chart = MarkdownBlock.codeBlock(language: "vega-lite", code: Self.lapBars)
            return FlatSegment.build(from: [chart, .codeBlock(language: info, code: code)], themeID: .dark, sourceDirectory: "runs").last
        }
        guard case .dataTable(_, let fence, let directory)? = segment("csv src=laps.csv", "") else {
            Issue.record("Expected a table for src=")
            return
        }
        #expect(fence["src"] == "laps.csv")
        #expect(directory == "runs")
        guard case .dataTable? = segment("tsv", "\"lap\"\tnote\n1\teasy") else {
            Issue.record("A table sharing the chart's lap column draws as a table")
            return
        }
        guard case .codeBlock? = segment("csv", "day,mood\n1,ok"),
              case .codeBlock? = FlatSegment.build(from: [.codeBlock(language: "csv", code: "lap\n1")], themeID: .dark).first else {
            Issue.record("A csv sharing no column with a chart stays code")
            return
        }
        guard case .geoJSONMap(_, .geojson)? = segment("geojson", "{}") else {
            Issue.record("A map always takes part")
            return
        }
    }

    @Test func anOrgSourceBlockCarriesTheAttributesButNotOrgHeaderArguments() {
        #expect(OrgParser.sourceInfo("csv src=laps.csv :results output id=laps") == "csv src=laps.csv id=laps")
        #expect(OrgParser.sourceInfo("python :var x=1 :exports both") == "python")
        #expect(OrgParser.sourceInfo("") == nil)
    }

    @Test func theDocumentsChartsLinkOnTheirFieldsAndShareTheirCategories() {
        let histogram = #"{"data": {"url": "run.csv"}, "mark": "bar", "encoding": {"x": {"field": "km", "bin": true}, "y": {"aggregate": "count"}}}"#
        let columns = VegaLiteLinking.Columns(specs: [Self.lapBars, histogram, "not a spec"])
        #expect(columns.encoded == ["lap", "hr", "sport", "split", "pace", "km"])
        // Measures (a quantitative y, a tooltip) are never categories; a binned x is.
        #expect(columns.categories == ["lap", "sport", "split", "km"])
        // A row tap shares those plus id-like columns.
        let shared = VegaLiteLinking.tapColumns(["lap", "hr", "date", "run_id", "Week", "note"], categories: ["lap", "sport"])
        #expect(shared == ["lap", "date", "run_id", "Week"])
    }

    // MARK: Matching by kind

    /// Vertices along a route: km in order, laps and dates as a CSV writes them (text).
    private static func route() -> VegaLiteLinkedRows {
        VegaLiteLinkedRows(count: 6, columns: [
            "km": [0, 0.4, 0.9, 1.3, 1.8, 2.2].map { .number($0) },
            "lap": ["1", "1", "1", "2", "2", "3"].map { .string($0) },
            "date": ["2026-11-14", "2026-11-14", "2026-11-14", "2026-11-15", "2026-11-15", "2026-11-16"].map { .string($0) },
            "zone": ["09", "09", "9", "Z2", "Z2", "Z3"].map { .string($0) },
        ])
    }

    @Test func aScrubLandsOnTheNearestNumberOrDateAndTheEqualText() throws {
        let rows = Self.route()
        #expect(rows.scrubRow(["km": .value(.number(1.2))]) == 3)
        #expect(rows.scrubRow(["km": .value(.number(-5))]) == 0)
        #expect(rows.scrubRow(["km": .value(.number(40))]) == 5)
        // A chart's temporal column holds epoch milliseconds; a table's dates are text.
        let morning = try #require(VegaLiteDateParser.parse("2026-11-15T09:00"))
        #expect(rows.scrubRow(["date": .value(.number(morning))]) == 3)
        // Text matches exactly: "9" is not "09".
        #expect(rows.scrubRow(["zone": .value(.string("9"))]) == 2)
        #expect(rows.scrubRow(["zone": .value(.string("Z9"))]) == nil)
        // A bin lands on its first row; a field the table lacks, nowhere.
        #expect(rows.scrubRow(["km": .range(0.5, 1.5)]) == 2)
        #expect(rows.scrubRow(["pace": .value(.number(5))]) == nil)
    }

    @Test func aHighlightHoldsTheRowsOfEveryFieldTheBlockHasComparedByKind() {
        let rows = Self.route()
        // A number column: the CSV's "2" is a chart's 2, and "09" is 9.
        #expect(rows.rows(matching: ["lap": .value(.number(2))]) == [3, 4])
        // A text column compares exactly.
        #expect(rows.rows(matching: ["zone": .value(.string("09"))]) == [0, 1])
        #expect(rows.rows(matching: ["zone": .value(.number(9))]) == [2])
        // Dates compare as instants, whatever their form.
        #expect(rows.rows(matching: ["date": .value(.string("2026-11-15T00:00"))]) == [3, 4])
        // Every field it has holds; a field it lacks is ignored; none of them, and it does not follow.
        #expect(rows.rows(matching: ["lap": .value(.number(1)), "sport": .value(.string("Run"))]) == [0, 1, 2])
        #expect(rows.rows(matching: ["lap": .value(.number(1)), "zone": .value(.string("9"))]) == [2])
        #expect(rows.rows(matching: ["sport": .value(.string("Run"))]) == nil)
        // A bin holds `low ..< high`.
        #expect(rows.rows(matching: ["km": .range(0.4, 1.3)]) == [1, 2])
    }

    @Test func aRowSharesItsValuesWithoutNulls() {
        let rows = VegaLiteLinkedRows(count: 2, columns: ["lap": [.number(1), .null], "date": [.string("2026-11-14"), .string("2026-11-15")]])
        #expect(rows.share(row: 0, columns: ["lap", "date", "nope"]) == ["lap": .value(.number(1)), "date": .value(.string("2026-11-14"))])
        #expect(rows.share(row: 1, columns: ["lap"]).isEmpty)
    }

    // MARK: Scope

    /// A chat message's Markdown view with a heart-rate chart over km in it.
    @MainActor
    private func message(_ chart: VegaLiteLayout) -> (scope: AssistantMarkdownContentView, chart: VegaLiteChartInteractionView) {
        let scope = AssistantMarkdownContentView()
        let view = VegaLiteChartInteractionView(mode: .inline)
        scope.addSubview(view)
        view.configure(layout: chart, contentRect: CGRect(origin: .zero, size: chart.size), palette: ThemeID.dark.palette)
        view.attach(to: view.enclosingVegaLiteSelections)
        return (scope, view)
    }

    @MainActor
    @Test func blocksLinkWithinOneMessageAndNeverAcrossTwo() throws {
        func chart(_ field: String) throws -> VegaLiteLayout {
            let rows = (0 ..< 40).map { #"{"km": \#(Double($0) * 0.5), "\#(field)": \#(100 + $0)}"# }.joined(separator: ",")
            let spec = #"{"data": {"values": [\#(rows)]}, "mark": "line", "encoding": {"x": {"field": "km", "type": "quantitative"}, "y": {"field": "\#(field)", "type": "quantitative"}}}"#
            let prepared = try VegaLiteChart.prepare(VegaLiteSpec.parse(spec), files: [:], deadline: VegaLiteDeadline(seconds: 60))
            return VegaLiteRenderer().layout(.native(prepared), configuration: RenderConfiguration(fontSize: 14, maxWidth: 360, theme: .fallback, displayMode: .document))
        }
        let first = message(try chart("pace"))
        let firstHR = VegaLiteChartInteractionView(mode: .inline)
        let hr = try chart("hr")
        first.scope.addSubview(firstHR)
        firstHR.configure(layout: hr, contentRect: CGRect(origin: .zero, size: hr.size), palette: ThemeID.dark.palette)
        firstHR.attach(to: firstHR.enclosingVegaLiteSelections)
        let second = message(hr)

        let plot = try #require(first.chart.layout?.interaction.plot)
        first.chart.scrub(at: CGPoint(x: plot.midX, y: plot.midY))
        guard case .value(let shared)? = first.scope.vegaLiteSelections.scrub?.fields["km"], let km = shared.finiteNumber else {
            Issue.record("The scrub shared no km")
            return
        }
        // The heart-rate chart reads out its own row at that km.
        let hrThere = 100 + Int((km / 0.5).rounded())
        #expect(firstHR.summary?.contains("\(hrThere)") == true, "\(firstHR.summary ?? "nil")")
        #expect(second.chart.summary == nil, "A chart in another message does not follow")
        #expect(second.scope.vegaLiteSelections.scrub == nil)

        // A tap on the follower releases the scrub everywhere.
        firstHR.tap(at: CGPoint(x: 1, y: 1))
        #expect(first.scope.vegaLiteSelections.scrub == nil)
        #expect(first.chart.summary == nil)
    }

    /// Two charts of a note over one file, read ahead together. A tap in a
    /// third chart highlights the iPhone rows while one draws off the main
    /// thread, and the other joins the note (a reader's cell coming on screen)
    /// while it draws: both still finish, never left on "Drawing chart…".
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func aHighlightArrivingWhileChartsDrawStillLetsThemDraw() async throws {
        let file = TestServedFile(Data("""
        day,device,metric,value
        2026-11-20,iPhone,foreground s,1200
        2026-11-20,iPad,foreground s,600
        2026-11-21,iPhone,foreground s,1300
        2026-11-21,iPad,background s,700

        """.utf8))
        let access = MarkdownResourceAccess(
            identity: .init(serverID: "server-1", workspaceID: UUID().uuidString),
            fetchWorkspaceFile: { _, path, held in try file.read(at: path, holding: held) }
        )
        let source = VegaLiteChartLoader.Source(resourceAccess: access, sourceDirectory: "dashboards")
        let bars = #"{"data": {"url": "data/daily.csv"}, "mark": "bar", "encoding": {"x": {"field": "day", "type": "ordinal"}, "y": {"field": "value", "type": "quantitative", "aggregate": "sum"}, "color": {"field": "device", "type": "nominal"}}}"#
        let panels = #"{"data": {"url": "data/daily.csv"}, "facet": {"field": "metric", "type": "nominal"}, "columns": 2, "spec": {"mark": "line", "encoding": {"x": {"field": "day", "type": "temporal"}, "y": {"field": "value", "type": "quantitative"}, "color": {"field": "device", "type": "nominal"}}}}"#
        let note = "```vega-lite\n\(bars)\n```\n\n```vega-lite\n\(panels)\n```\n"
        // A block asks for its chart while the note reads ahead: it joins that preparation.
        let joined = Task { @MainActor in await VegaLiteChartLoader.load(code: bars, source: source) }
        await VegaLiteChartLoader.prefetch(document: note, source: source)
        guard case .chart = await joined.value else {
            Issue.record("the chart prepared")
            return
        }

        let scope = AssistantMarkdownContentView()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 744, height: 1133))
        defer { hideTestWindow(window) }
        window.addSubview(scope)
        scope.frame = window.bounds
        window.makeKeyAndVisible()
        func isDrawn(_ block: NativeVegaLiteBlockView) -> Bool { block.accessibilityIdentifier == "vegaLite.chart.open" }

        let onScreen = NativeVegaLiteBlockView()
        scope.addSubview(onScreen)
        onScreen.applyAsChart(code: bars, source: source, palette: ThemeID.dark.palette, availableWidth: 700, drawsSynchronously: true)
        try #require(!isDrawn(onScreen), "its raster is still being drawn")
        scope.vegaLiteSelections.toggleHighlight(["device": .value(.string("iPhone"))], from: scope)

        let arriving = NativeVegaLiteBlockView()
        arriving.applyAsChart(code: panels, source: source, palette: ThemeID.dark.palette, availableWidth: 700, drawsSynchronously: true)
        try #require(!isDrawn(arriving), "its raster is still being drawn")
        scope.addSubview(arriving)

        let drew = await waitForMainActorCondition(timeout: .seconds(10)) { isDrawn(onScreen) && isDrawn(arriving) }
        #expect(drew, "both charts drew: \(isDrawn(onScreen)), \(isDrawn(arriving))")
    }

    // MARK: Maps

    private static let geojson = #"""
    {"type": "FeatureCollection", "features": [
     {"type": "Feature", "properties": {"title": "Start", "lap": 1}, "geometry": {"type": "Point", "coordinates": [-122.10, 47.66]}},
     {"type": "Feature", "properties": {"stroke": "#7aa2f7", "coordinateProperties": {"km": [0, 0.5, 1.0, 1.5], "lap": [1, 1, 2, 2]}},
      "geometry": {"type": "LineString", "coordinates": [[-122.10, 47.66], [-122.11, 47.66], [-122.12, 47.67], [-122.13, 47.67]]}},
     {"type": "Feature", "properties": {"lap": 3},
      "geometry": {"type": "MultiLineString", "coordinates": [[[-122.14, 47.68], [-122.15, 47.68]], [[-122.16, 47.69], [-122.17, 47.69]]]}}]}
    """#

    @Test func aMapLinksPointPropertiesAndLineVertices() throws {
        let features = try #require(GeoJSONLinkedFeatures.read(Data(Self.geojson.utf8)))
        #expect(features.coordinates.count == 9)
        #expect(features.coordinates[2].latitude == 47.66)
        #expect(features.coordinates[2].longitude == -122.11)
        #expect(features.lines == [nil, 0, 0, 0, 0, 1, 1, 2, 2])
        // A vertex takes its value from coordinateProperties; a point and a plain line from properties.
        #expect(features.rows.scrubRow(["km": .value(.number(0.8))]) == 3)
        #expect(features.rows.rows(matching: ["lap": .value(.number(1))]) == [0, 1, 2])
        #expect(features.rows.rows(matching: ["lap": .value(.string("3"))]) == [5, 6, 7, 8])
    }

    @Test func matchedRowsDrawAsDotsAndStretchesOfEachLine() throws {
        let features = try #require(GeoJSONLinkedFeatures.read(Data(Self.geojson.utf8)))
        // The point and a lone vertex are dots; consecutive vertices of one line are a stretch,
        // and a stretch never joins two lines.
        #expect(features.marks([0, 1, 2]) == GeoJSONLinkedFeatures.Marks(points: [0], runs: [1 ..< 3]))
        #expect(features.marks([4, 5, 6, 7, 8]) == GeoJSONLinkedFeatures.Marks(points: [4], runs: [5 ..< 7, 7 ..< 9]))
        #expect(features.marks([]) == GeoJSONLinkedFeatures.Marks())
        #expect(GeoJSONLinkedFeatures.read(Data("not json".utf8)) == nil)
    }
}
