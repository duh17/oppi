import CoreGraphics
import Foundation
import Testing
@testable import Oppi

/// Selections in native Vega-Lite charts (view grammar §3): the params agents
/// write, the marks a finger finds, conditions and filters that read the
/// document's selections, and one selection shared by two blocks.
@Suite("Vega-Lite selections and interaction")
struct VegaLiteInteractionTests {
    private func prepare(_ source: String, selections: VegaLiteSelections = [:]) throws -> VegaLiteChart {
        try VegaLiteChart.prepare(VegaLiteSpec.parse(source), files: [:], deadline: VegaLiteDeadline(seconds: 60), selections: selections)
    }

    private func layout(_ chart: VegaLiteChart) -> VegaLiteLayout {
        VegaLiteRenderer().layout(.native(chart), configuration: RenderConfiguration(fontSize: 14, maxWidth: 360, theme: .fallback, displayMode: .document))
    }

    private func outsideReason(_ source: String) -> String? {
        do {
            _ = try VegaLiteSpec.parse(source)
            return nil
        } catch {
            if case .outside(let reason) = error { return reason }
            return "invalid: \(error.message)"
        }
    }

    private static let laps = #"{"data": {"values": [{"lap": 1, "pace": 4.9}, {"lap": 2, "pace": 4.7}, {"lap": 3, "pace": 4.5}]}, "params": [{"name": "lap", "select": {"type": "point", "fields": ["lap"]}}], "mark": "bar", "encoding": {"x": {"field": "lap", "type": "ordinal"}, "y": {"field": "pace", "type": "quantitative"}, "opacity": {"condition": {"param": "lap", "value": 1}, "value": 0.3}}}"#

    /// A run sampled every `step` km: a line of `field` with a scrub rule.
    private static func run(_ field: String, step: Double, tooltip: Bool = false) -> String {
        let rows = (0 ..< Int(20 / step)).map { i in
            let km = (Double(i) * step * 100).rounded() / 100
            return #"{"km": \#(km), "pace": \#(4 + km * 0.05), "hr": \#(120 + Int(km * 2))}"#
        }.joined(separator: ",")
        let tip = tooltip ? #", "tooltip": [{"field": "km", "format": ".1f"}, {"field": "hr", "title": "HR", "format": ".0f"}]"# : ""
        return #"""
        {"data": {"values": [\#(rows)]},
         "encoding": {"x": {"field": "km", "type": "quantitative", "title": null, "axis": {"labelExpr": "datum.value + ' km'"}}},
         "layer": [
          {"mark": "line", "encoding": {"y": {"field": "\#(field)", "type": "quantitative", "title": "\#(field.capitalized)", "scale": {"zero": false}}\#(tip)}},
          {"params": [{"name": "scrub", "select": {"type": "point", "encodings": ["x"], "on": "pointermove", "nearest": true}}],
           "mark": "rule", "encoding": {"opacity": {"condition": {"param": "scrub", "empty": false, "value": 1}, "value": 0}}}
         ]}
        """#
    }

    private func barAlphas(_ items: [VegaLiteLayout.Item]) -> [CGFloat] {
        items.compactMap { item in
            if case .rect(_, let fill?, _, _, _, _) = item { return fill.alpha }
            return nil
        }
    }

    private func ruleXs(_ items: [VegaLiteLayout.Item]) -> [CGFloat] {
        items.compactMap { item in
            if case .segment(let a, _, _, _, _, _) = item { return a.x }
            return nil
        }
    }

    // MARK: Params

    @Test func selectionParamsAgentsWriteParseAndOthersNameWhy() throws {
        let root = try VegaLiteSpec.parse(#"""
        {"params": [
          {"name": "scrub", "select": {"type": "point", "encodings": ["x"], "on": "pointermove", "nearest": true}},
          {"name": "lap", "select": {"type": "point", "fields": ["lap"]}},
          {"name": "brush", "select": {"type": "interval", "encodings": ["x"]}},
          {"name": "pick", "select": "point"}],
         "mark": "point"}
        """#).root
        #expect(root.params.map(\.trigger) == [.scrub, .tap, .drag, .tap])
        #expect(root.params[0].encodings == [.x] && root.params[0].nearest)
        #expect(root.params[1].fields == ["lap"] && !root.params[1].nearest)
        #expect(root.params[2].kind == .interval)

        #expect(outsideReason(#"{"params": [{"name": "b", "select": {"type": "interval", "encodings": ["y"]}}], "mark": "point"}"#)
            == #"brushes an interval off x; only `encodings: ["x"]` is drawn"#)
        #expect(outsideReason(#"{"params": [{"name": "b", "select": {"type": "point", "on": "dblclick"}}], "mark": "point"}"#)
            == "selects on an event Oppi does not draw")
        #expect(outsideReason(#"{"params": [{"name": "b", "select": {"type": "point", "encodings": ["theta"]}}], "mark": "point"}"#)
            == "selects on the `theta` encoding")
        #expect(outsideReason(#"{"params": [{"name": "b", "select": {"type": "multi"}}], "mark": "point"}"#)
            == "invalid: selection type `multi`")
    }

    @Test func encodingsProjectOntoTheLayersFields() throws {
        let chart = try prepare(Self.run("hr", step: 1))
        // The scrub sits on the rule layer and selects on its x field.
        #expect(chart.layers[1].params.map(\.fields) == [["km"]])
        #expect(chart.nearestParams == ["scrub"])
    }

    // MARK: Finding marks

    @Test func nearestMarkIsABinarySearchAlongTheAxis() {
        typealias Target = VegaLiteHitIndex.Target
        let line = VegaLiteHitIndex((0 ..< 1000).map { Target(row: $0, point: CGPoint(x: CGFloat($0) * 0.5, y: CGFloat($0 % 7)), rect: nil) }.shuffled(), axis: .x)
        #expect(line.nearest(to: CGPoint(x: 100.2, y: 0))?.row == 200)
        #expect(line.nearest(to: CGPoint(x: 100.3, y: 0))?.row == 201)
        #expect(line.nearest(to: CGPoint(x: -50, y: 0))?.row == 0)
        #expect(line.nearest(to: CGPoint(x: 10_000, y: 0))?.row == 999)

        // Two series at one x: the one nearer the finger across the axis.
        let series = VegaLiteHitIndex([
            Target(row: 0, point: CGPoint(x: 10, y: 10), rect: nil),
            Target(row: 1, point: CGPoint(x: 10, y: 90), rect: nil),
            Target(row: 2, point: CGPoint(x: 20, y: 50), rect: nil),
        ], axis: .x)
        #expect(series.nearest(to: CGPoint(x: 11, y: 80))?.row == 1)

        // Horizontal bars scrub down y.
        let rows = VegaLiteHitIndex([
            Target(row: 0, point: CGPoint(x: 80, y: 10), rect: nil),
            Target(row: 1, point: CGPoint(x: 20, y: 30), rect: nil),
        ], axis: .y)
        #expect(rows.nearest(to: CGPoint(x: 80, y: 28))?.row == 1)
    }

    @Test func aTapFindsTheBarItLandsOnOrThePointWithinReach() {
        typealias Target = VegaLiteHitIndex.Target
        let bars = VegaLiteHitIndex([
            Target(row: 0, point: CGPoint(x: 10, y: 50), rect: CGRect(x: 0, y: 20, width: 20, height: 60)),
            Target(row: 1, point: CGPoint(x: 40, y: 70), rect: CGRect(x: 30, y: 60, width: 20, height: 20)),
        ], axis: .x)
        #expect(bars.hit(at: CGPoint(x: 35, y: 75), tolerance: 22, nearest: false)?.row == 1)
        // Above a short bar, within a finger's reach of its column.
        #expect(bars.hit(at: CGPoint(x: 40, y: 45), tolerance: 22, nearest: false)?.row == 1)
        #expect(bars.hit(at: CGPoint(x: 100, y: 10), tolerance: 22, nearest: false) == nil)
        // `nearest: true` takes the nearest mark anywhere.
        #expect(bars.hit(at: CGPoint(x: 100, y: 10), tolerance: 22, nearest: true)?.row == 1)

        let points = VegaLiteHitIndex([Target(row: 0, point: CGPoint(x: 50, y: 50), rect: nil)], axis: .x)
        #expect(points.hit(at: CGPoint(x: 60, y: 60), tolerance: 22, nearest: false)?.row == 0)
        #expect(points.hit(at: CGPoint(x: 80, y: 80), tolerance: 22, nearest: false) == nil)
    }

    // MARK: Conditions and filters

    @Test func conditionsReadTheSelectionAndItsEmptyBranch() throws {
        let interaction = layout(try prepare(Self.laps)).interaction
        // `empty` defaults to true: every bar is selected until a tap.
        #expect(barAlphas(interaction.selectionItems([:])) == [1, 1, 1])
        let site = try #require(interaction.tapSites.first)
        let second = try #require(interaction.selection(site, row: 1))
        #expect(second == .point(["lap": .number(2)]))
        #expect(barAlphas(interaction.selectionItems(["lap": second])) == [0.3, 1, 0.3])
        // A selection of another name leaves the chart as it was.
        #expect(barAlphas(interaction.selectionItems(["week": second])) == [1, 1, 1])

        // `empty: false`: the scrub rule draws nothing until a scrub.
        let run = layout(try prepare(Self.run("hr", step: 1))).interaction
        #expect(ruleXs(run.selectionItems([:])).isEmpty)
        let scrub = try #require(run.scrubSites.first)
        let target = try #require(run.indexes[scrub.layer]?.nearest(to: CGPoint(x: run.plot.midX, y: run.plot.midY)))
        let selection = try #require(run.selection(scrub, row: target.row))
        #expect(ruleXs(run.selectionItems(["scrub": selection])) == [target.point.x])
    }

    @Test func aFilterKeepsTheSelectedRowsAndItsEmptyBranch() throws {
        func spec(empty: Bool) -> String {
            #"{"data": {"values": [{"lap": 1}, {"lap": 2}, {"lap": 3}]}, "params": [{"name": "lap", "select": {"type": "point", "fields": ["lap"]}}], "transform": [{"filter": {"param": "lap", "empty": \#(empty)}}], "mark": "bar", "encoding": {"x": {"field": "lap", "type": "ordinal"}}}"#
        }
        let all = try prepare(spec(empty: true))
        #expect(all.filterParams == ["lap"])
        #expect(all.layers[0].table.count == 3)
        #expect(try prepare(spec(empty: true), selections: ["lap": .point(["lap": .number(2)])]).layers[0].table.count == 1)
        #expect(try prepare(spec(empty: false)).layers[0].table.count == 0)
        #expect(try prepare(spec(empty: false), selections: ["lap": .point(["lap": .number(3)])]).layers[0].table.count == 1)
    }

    @Test func aPointFromAnotherBlockSnapsToTheNearestValueWhereTheParamSaysNearest() {
        let table = VegaLiteTable(fields: ["km", "lap"], rows: [[.number(18.3), .string("9")], [.number(18.5), .string("9")], [.number(18.7), .string("10")]])
        let scrub: VegaLiteSelections = ["scrub": .point(["km": .number(18.43)])]
        let near = VegaLiteSelectionMatcher(table: table, selections: scrub, nearest: ["scrub"])
        #expect(table.rows.map { near.test("scrub", empty: false, row: $0) } == [false, true, false])
        let exact = VegaLiteSelectionMatcher(table: table, selections: scrub, nearest: [])
        #expect(table.rows.map { exact.test("scrub", empty: false, row: $0) } == [false, false, false])
        // Loose equality: the CSV's "9" is the tapped 9; a missing field matches nothing.
        let lap = VegaLiteSelectionMatcher(table: table, selections: ["lap": .point(["lap": .number(9)]), "w": .point(["week": .number(1)])], nearest: [])
        #expect(table.rows.map { lap.test("lap", empty: false, row: $0) } == [true, true, false])
        #expect(table.rows.map { lap.test("w", empty: true, row: $0) } == [false, false, false])
        let range = VegaLiteSelectionMatcher(table: table, selections: ["b": .interval(field: "km", low: 18.4, high: 18.7)], nearest: [])
        #expect(table.rows.map { range.test("b", empty: false, row: $0) } == [false, true, true])
    }

    // MARK: Readout

    @Test func theReadoutNamesTooltipFieldsElseTheAxesFormats() throws {
        let plain = layout(try prepare(Self.run("hr", step: 1))).interaction
        let line = try #require(plain.readoutLayer)
        #expect(plain.readoutLines(layer: line, row: 12) == ["12 km", "Hr: 144"])
        let tipped = layout(try prepare(Self.run("hr", step: 0.5, tooltip: true))).interaction
        #expect(tipped.readoutLines(layer: try #require(tipped.readoutLayer), row: 3) == ["km: 1.5", "HR: 123"])
    }

    // MARK: Linked blocks

    @MainActor
    @Test func aScrubOnOneBlockMovesTheCursorOfEveryBlockSharingTheParam() throws {
        let paceChart = try prepare(Self.run("pace", step: 0.2))
        // Heart rate sampled elsewhere along the run: the cursor snaps to its nearest km.
        let hrChart = try prepare(Self.run("hr", step: 0.3))
        let pace = layout(paceChart), hr = layout(hrChart)
        let store = VegaLiteSelectionStore()
        let paceView = VegaLiteChartInteractionView(mode: .inline)
        let hrView = VegaLiteChartInteractionView(mode: .inline)
        for (view, chart) in [(paceView, pace), (hrView, hr)] {
            view.configure(layout: chart, contentRect: CGRect(origin: .zero, size: chart.size), palette: ThemeID.dark.palette)
            view.attach(to: store)
        }

        paceView.scrub(at: CGPoint(x: pace.interaction.plot.midX, y: pace.interaction.plot.midY))
        guard case .point(let fields)? = store.selections["scrub"], let km = fields["km"]?.finiteNumber else {
            Issue.record("The scrub set no km: \(store.selections)")
            return
        }
        #expect(paceView.summary?.hasPrefix("\(VegaLiteValue.number(km).string) km, Pace: ") == true, "\(paceView.summary ?? "nil")")
        let rows = hrChart.layers[1].table.rows
        let nearest = try #require(rows.indices.min { abs(rows[$0][0].number - km) < abs(rows[$1][0].number - km) })
        let expectedX = try #require(hr.interaction.indexes[1]?.targets.first { $0.row == nearest }?.point.x)
        #expect(ruleXs(hr.interaction.selectionItems(store.selections)) == [expectedX])
        #expect(hrView.summary == "km \(VegaLiteValue.number(km).string) selected")

        // A tap on the heart-rate chart clears the shared scrub, and the pace readout with it.
        hrView.tap(at: CGPoint(x: 1, y: 1))
        #expect(store.selections["scrub"] == nil)
        #expect(paceView.summary == nil)
    }
}
