import CoreLocation
import Foundation
import Testing
@testable import Oppi

/// Selections that cross into ` ```csv ` and ` ```geojson ` blocks (view
/// grammar §3): the fence attributes that join them, the params the
/// document's charts define, and the rows a selection holds.
@Suite("Vega-Lite linked blocks")
struct VegaLiteLinkingTests {
    // MARK: Fence attributes

    @Test func fenceAttributesFollowTheLanguage() {
        let fence = MarkdownFenceInfo("CSV src=runs/laps.csv  select=lap")
        #expect(fence.language == "csv")
        #expect(fence["src"] == "runs/laps.csv")
        #expect(fence["select"] == "lap")
        #expect(fence.attributes.count == 2)
    }

    @Test func tokensThatAreNotKeyValuePairsAreNotAttributes() {
        let fence = MarkdownFenceInfo("geojson title select= =x select=scrub select=other")
        #expect(fence.language == "geojson")
        // A bare word, an empty value and an empty key are skipped; the first of two keys wins.
        #expect(fence.attributes == ["select": "scrub"])
        #expect(MarkdownFenceInfo("").language.isEmpty)
        #expect(MarkdownFenceInfo("vega-lite").attributes.isEmpty)
    }

    @Test func aDataFenceWithSrcOrSelectIsATableAndAPlainOneStaysCode() {
        func segment(_ info: String) -> FlatSegment? {
            FlatSegment.build(from: [.codeBlock(language: info, code: "lap,hr\n1,140")], themeID: .dark, sourceDirectory: "runs").first
        }
        guard case .dataTable(_, let fence, let directory)? = segment("csv src=laps.csv") else {
            Issue.record("Expected a table for src=")
            return
        }
        #expect(fence["src"] == "laps.csv")
        #expect(directory == "runs")
        guard case .dataTable? = segment("tsv select=lap") else {
            Issue.record("Expected a table for select=")
            return
        }
        guard case .codeBlock? = segment("csv"), case .codeBlock? = segment("csv id=laps") else {
            Issue.record("A plain or named data fence stays code")
            return
        }
        guard case .geoJSONMap(_, .geojson, "scrub")? = segment("geojson select=scrub") else {
            Issue.record("A map carries its select=")
            return
        }
    }

    @Test func anOrgSourceBlockCarriesTheAttributesButNotOrgHeaderArguments() {
        #expect(OrgParser.sourceInfo("csv src=laps.csv :results output select=lap") == "csv src=laps.csv select=lap")
        #expect(OrgParser.sourceInfo("python :var x=1 :exports both") == "python")
        #expect(OrgParser.sourceInfo("") == nil)
    }

    @Test func namedDataStillReadsTheIdAttribute() {
        let named = VegaLiteChartLoader.namedData(in: "```csv  select=lap id=laps\nlap\n1\n```\n\n```tsv id=\n1\n```")
        #expect(named.sources.keys.sorted() == ["laps"])
    }

    // MARK: Params the document defines

    private static let pace = #"""
    {"data": {"url": "run.csv"}, "encoding": {"x": {"field": "km", "type": "quantitative"}},
     "layer": [{"mark": "line", "encoding": {"y": {"field": "pace", "type": "quantitative"}}},
      {"params": [{"name": "scrub", "select": {"type": "point", "encodings": ["x"], "on": "pointermove", "nearest": true}}],
       "mark": "rule", "encoding": {"opacity": {"condition": {"param": "scrub", "empty": false, "value": 1}, "value": 0}}}]}
    """#

    private static let laps = #"""
    {"data": {"url": "laps.csv"}, "params": [{"name": "lap", "select": {"type": "point", "fields": ["lap"]}}],
     "mark": "bar", "encoding": {"x": {"field": "lap", "type": "ordinal"}, "y": {"field": "hr", "type": "quantitative"}}}
    """#

    @Test @MainActor func theDocumentsChartsDefineTheParamsAndTheirFieldTypes() {
        let document = "```vega-lite\n\(Self.pace)\n```\n\n```csv src=laps.csv select=lap\n```\n\n```vega-lite\n\(Self.laps)\n```"
        let params = VegaLiteChartLoader.linkedParams(in: document)
        #expect(params["scrub"] == VegaLiteLinkedParam(kind: .point, fields: ["km"], quantitative: ["km"]))
        // An ordinal lap matches exactly.
        #expect(params["lap"] == VegaLiteLinkedParam(kind: .point, fields: ["lap"], quantitative: []))
        #expect(VegaLiteChartLoader.linkedParams(in: "```csv select=lap\nlap\n1\n```").isEmpty)
    }

    // MARK: Matching rows

    private static let scrub = VegaLiteLinkedParam(kind: .point, fields: ["km"], quantitative: ["km"])
    private static let lap = VegaLiteLinkedParam(kind: .point, fields: ["lap"], quantitative: [])
    private static let brush = VegaLiteLinkedParam(kind: .interval, fields: ["km"], quantitative: ["km"])

    /// Vertices along a route: km in order, laps as a CSV writes them (text).
    private static func route() -> VegaLiteLinkedRows {
        let km: [Double] = [0, 0.4, 0.9, 1.3, 1.8, 2.2, 2.7]
        return VegaLiteLinkedRows(count: km.count, columns: [
            "km": km.map { .number($0) },
            "lap": ["1", "1", "1", "2", "2", "3", "3"].map { .string($0) },
        ])
    }

    @Test func aPointOnAQuantitativeFieldMatchesTheNearestValue() {
        let rows = Self.route()
        #expect(rows.rows(in: .point(["km": .number(1.2)]), param: Self.scrub) == [3])
        #expect(rows.rows(in: .point(["km": .number(-5)]), param: Self.scrub) == [0])
        #expect(rows.rows(in: .point(["km": .number(40)]), param: Self.scrub) == [6])
        // Numeric text reads as a number.
        #expect(rows.rows(in: .point(["km": .string("1.4")]), param: Self.scrub) == [3])
    }

    @Test func everyRowHoldingTheNearestValueMatches() {
        let rows = VegaLiteLinkedRows(count: 4, columns: ["km": [.number(3), .number(2), .number(1), .number(2)]])
        #expect(rows.rows(in: .point(["km": .number(2.2)]), param: Self.scrub) == [1, 3])
        // Halfway between two values picks the lower.
        #expect(rows.rows(in: .point(["km": .number(2.5)]), param: Self.scrub) == [1, 3])
    }

    @Test func otherFieldsMatchExactlyWithLooseEquality() {
        let rows = Self.route()
        // A chart's number 2 is the CSV's "2".
        #expect(rows.rows(in: .point(["lap": .number(2)]), param: Self.lap) == [3, 4])
        // No nearest for a field the defining block does not encode as quantitative.
        #expect(rows.rows(in: .point(["lap": .number(4)]), param: Self.lap).isEmpty)
    }

    @Test func anIntervalMatchesItsClosedRange() {
        let rows = Self.route()
        #expect(rows.rows(in: .interval(field: "km", low: 0.9, high: 1.8), param: Self.brush) == [2, 3, 4])
        #expect(rows.rows(in: .interval(field: "km", low: 3, high: 4), param: Self.brush).isEmpty)
    }

    @Test func nothingSelectedOrNoSharedFieldMatchesNothing() {
        let rows = Self.route()
        #expect(rows.rows(in: nil, param: Self.scrub).isEmpty)
        #expect(rows.rows(in: .point(["date": .string("2026-11-14")]), param: Self.scrub).isEmpty)
        // A block reacts to the fields it has: {lap, sport} is {lap} here.
        #expect(rows.rows(in: .point(["lap": .number(3), "sport": .string("run")]), param: Self.lap) == [5, 6])
        // Fields it has all hold: lap 1 has no km near 2.7.
        #expect(rows.rows(in: .point(["lap": .number(1), "km": .number(2.7)]), param: Self.scrub).isEmpty)
    }

    @Test func aTapSetsTheParamFromTheRowsFields() {
        let rows = Self.route()
        #expect(rows.selection(row: 4, param: Self.lap) == .point(["lap": .string("2")]))
        #expect(rows.selection(row: 2, param: Self.brush) == .interval(field: "km", low: 0.9, high: 0.9))
        #expect(rows.selection(row: 9, param: Self.lap) == nil)
        #expect(rows.selection(row: 0, param: VegaLiteLinkedParam(kind: .point, fields: ["date"], quantitative: [])) == nil)
    }

    @Test func aBlockMayJoinSeveralParamsAndNotesTheOnesNoChartDefines() {
        let links = VegaLiteLinks(select: "scrub,lap,,scrub,pace", params: ["scrub": Self.scrub, "lap": Self.lap])
        #expect(links.joined.map(\.name) == ["scrub", "lap"])
        #expect(links.undefined == ["pace"])
        #expect(links.note == VegaLiteReason.selectionUndefined.text(["name": "pace"]))
        let rows = Self.route()
        // Each selection marks its own rows: the scrub's nearest vertex, the lap's stretch.
        #expect(links.rows(rows, in: ["scrub": .point(["km": .number(2.6)]), "lap": .point(["lap": .number(2)])]) == [[6], [3, 4]])
        // A tap sets every joined param from the row; on a selected row it clears them.
        #expect(links.tap(row: 1, of: rows, selected: false) == ["scrub": .point(["km": .number(0.4)]), "lap": .point(["lap": .string("1")])])
        let cleared: [String: VegaLiteSelection?] = ["scrub": nil, "lap": nil]
        #expect(links.tap(row: 1, of: rows, selected: true) == cleared)
        #expect(VegaLiteLinks(select: nil, params: ["lap": Self.lap]).note == nil)
    }

    // MARK: Follower charts

    @Test func aFollowerChartFindsItsRowsThroughTheLayersIndex() throws {
        let spec = try VegaLiteSpec.parse(#"""
        {"data": {"values": [{"km": 0.5, "lap": 1}, {"km": 1.0, "lap": 1}, {"km": 1.5, "lap": 2}, {"km": 1.5, "lap": 2}]},
         "params": [{"name": "scrub", "select": {"type": "point", "encodings": ["x"], "on": "pointermove", "nearest": true}}],
         "mark": "point", "encoding": {"x": {"field": "km", "type": "quantitative"},
          "opacity": {"condition": {"param": "scrub", "empty": false, "value": 1}, "value": 0}}}
        """#)
        let chart = try VegaLiteChart.prepare(spec, files: [:], deadline: VegaLiteDeadline(seconds: 60))
        let layer = try #require(chart.layers.first)
        func rows(_ selections: VegaLiteSelections, empty: Bool = false) -> [Int]? {
            VegaLiteSelectionMatcher(table: layer.table, selections: selections, nearest: chart.nearestParams, index: layer.rowIndex)
                .rows("scrub", empty: empty)
        }
        // Snapped to the nearest km, every row holding it; an interval is its range.
        #expect(rows(["scrub": .point(["km": .number(1.4)])]) == [2, 3])
        #expect(rows(["scrub": .interval(field: "km", low: 0.9, high: 1.5)]) == [1, 2, 3])
        #expect(rows(["scrub": .point(["lap": .number(1)])]) == [0, 1], "another field matches exactly")
        #expect(rows(["scrub": .point(["date": .string("2026-11-14")])])?.isEmpty == true, "a field the layer lacks matches nothing")
        // Nothing selected: no row, or every row (nil) when the condition says `empty`.
        #expect(rows([:])?.isEmpty == true)
        #expect(rows([:], empty: true) == nil)
        // The index is the chart's: a copy of the layer shares it.
        let copy = chart
        #expect(copy.layers[0].rowIndex === layer.rowIndex)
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
        #expect(features.rows.rows(in: .point(["km": .number(0.8)]), param: Self.scrub) == [3])
        #expect(features.rows.rows(in: .point(["lap": .number(1)]), param: Self.lap) == [0, 1, 2])
        #expect(features.rows.rows(in: .point(["lap": .number(3)]), param: Self.lap) == [5, 6, 7, 8])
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
