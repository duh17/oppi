import CoreGraphics
import Foundation
import Testing
@testable import Oppi

/// The client protects itself (view grammar §7.7): files over their load cap
/// are never parsed, too many marks or too much time say so, and long series
/// are reduced to the pixel budget before they are stroked.
@Suite("Vega-Lite budgets and drawing")
struct VegaLiteBudgetTests {
    private func prepare(_ spec: String, files: [String: Data] = [:], deadline: VegaLiteDeadline = VegaLiteDeadline(seconds: 60)) throws(VegaLiteFailure) -> VegaLiteChart {
        let parsed: VegaLiteSpec
        do { parsed = try VegaLiteSpec.parse(spec) } catch { throw .invalid(error.message) }
        return try VegaLiteChart.prepare(parsed, files: files, deadline: deadline)
    }

    /// The card reason `body` ends in, or nil when it succeeds.
    private func failure(_ body: () throws -> Void) -> VegaLiteFailure? {
        do {
            try body()
            return nil
        } catch {
            return error as? VegaLiteFailure
        }
    }

    private func layout(_ chart: VegaLiteChart, width: CGFloat = 360) -> VegaLiteLayout {
        VegaLiteRenderer().layout(chart, configuration: RenderConfiguration(fontSize: 14, maxWidth: width, theme: .fallback, displayMode: .document))
    }

    @Test func aFileOverItsLoadCapIsRefusedUnparsed() {
        // 6 MB of bytes that are not even CSV: refused on size before any parse.
        let huge = Data(repeating: 0xFF, count: 6 * 1024 * 1024)
        let result = failure { _ = try prepare(#"{"data": {"url": "run.csv"}, "mark": "line"}"#, files: ["run.csv": huge]) }
        #expect(result == .tooLarge("run.csv is 6.0 MB (cap 5.0 MB for CSV)"))
        let json = Data(repeating: 0x20, count: 3 * 1024 * 1024)
        #expect(failure { _ = try prepare(#"{"data": {"url": "rows.json"}, "mark": "point"}"#, files: ["rows.json": json]) }
            == .tooLarge("rows.json is 3.0 MB (cap 2.0 MB for JSON)"))
    }

    @Test func rowsMarksAndTimeOverBudgetSaySo() {
        let rows = "x\n" + String(repeating: "1\n", count: VegaLiteBudget.parsedRows + 1)
        #expect(failure { _ = try prepare(#"{"data": {"url": "a.csv"}, "mark": "line"}"#, files: ["a.csv": Data(rows.utf8)]) }
            == .tooLarge("a.csv has more than 100,000 rows (cap 100,000)"))

        let bars = "x\n" + (0..<6_000).map(String.init).joined(separator: "\n")
        let tooMany = failure { _ = try prepare(#"{"data": {"url": "b.csv"}, "mark": "bar", "encoding": {"x": {"field": "x"}}}"#, files: ["b.csv": Data(bars.utf8)]) }
        #expect(tooMany?.reason.contains("bar marks in one layer (cap 5,000)") == true)

        let expired = VegaLiteDeadline(seconds: -1)
        let late = failure { _ = try prepare(#"{"data": {"url": "c.csv"}, "mark": "bar"}"#, files: ["c.csv": Data("x\n1\n".utf8)], deadline: expired) }
        #expect(late?.reason.hasPrefix("took longer than") == true)

        #expect(failure { _ = try prepare(#"{"data": {"url": "gone.csv"}, "mark": "bar"}"#) } == .unavailable("gone.csv could not be read"))
    }

    @Test func csvColumnsTakeTheirTypeFromTheEncoding() throws {
        // `lap` is ordinal, so it stays text and sorts as text, as in the official renderer.
        let csv = Data("lap,pace\n1,4.9\n2,4.7\n10,4.0\n".utf8)
        let chart = try prepare(#"{"data": {"url": "laps.csv"}, "mark": "bar", "encoding": {"x": {"field": "lap", "type": "ordinal"}, "y": {"field": "pace", "type": "quantitative"}}}"#, files: ["laps.csv": csv])
        let table = chart.layers[0].table
        #expect(table.rows.map { table.value($0, "lap") } == [.string("1"), .string("2"), .string("10")])
        #expect(table.rows.map { table.value($0, "pace") } == [.number(4.9), .number(4.7), .number(4.0)])
        let domain = VegaLiteScales.discreteDomain(table.rows.map { table.value($0, "lap") }, explicit: nil, sort: .automatic)
        #expect(domain == [.string("1"), .string("10"), .string("2")])
    }

    @Test func encodingAggregateGroupsByTheOtherFieldsAndStacks() throws {
        let csv = Data("week,sport,hours\nw1,Run,1\nw1,Run,2\nw1,Ride,4\nw2,Run,1\n".utf8)
        let chart = try prepare(#"""
        {"data": {"url": "h.csv"}, "mark": "bar", "encoding": {
          "x": {"field": "week", "type": "ordinal"},
          "y": {"aggregate": "sum", "field": "hours", "type": "quantitative"},
          "color": {"field": "sport", "type": "nominal"}}}
        """#, files: ["h.csv": Data(csv)])
        let layer = chart.layers[0]
        #expect(layer.encoding[.y]?.field.field == "sum_hours")
        #expect(layer.table.count == 3)
        let stack = try #require(VegaLiteStack(layer: layer))
        #expect(stack.measure == .y)
        // w1: Ride 4 then Run 3 (ascending by sport), stacked to 7.
        #expect(stack.ends.compactMap { $0 }.max() == 7)
    }

    @Test func longLinesAreReducedToThePixelBudget() throws {
        let points = 50_000
        let csv = "x,y\n" + (0..<points).map { "\($0),\(sin(Double($0) / 50))" }.joined(separator: "\n")
        let chart = try prepare(#"{"data": {"url": "s.csv"}, "mark": "line", "encoding": {"x": {"field": "x", "type": "quantitative"}, "y": {"field": "y", "type": "quantitative"}}}"#, files: ["s.csv": Data(csv.utf8)])
        let result = layout(chart)
        let reduction = try #require(result.reduction)
        #expect(reduction.from == points)
        // Two points per pixel column at 2x across a plot narrower than 360 pt.
        #expect(reduction.to <= 360 * 2 * VegaLiteBudget.linePointsPerColumn)
        let lineCounts = result.items.compactMap { item -> Int? in
            if case .line(let line, _, _, _, _, _) = item { return line.count }
            return nil
        }
        #expect(lineCounts == [reduction.to])
    }

    @Test func thresholdColourDrawsAStepPerZone() throws {
        let chart = try prepare(#"""
        {"data": {"values": [{"lap": "1", "hr": 122}, {"lap": "2", "hr": 165}]}, "mark": "bar",
         "encoding": {"x": {"field": "lap", "type": "ordinal"}, "y": {"field": "hr", "type": "quantitative"},
          "color": {"field": "hr", "type": "quantitative", "scale": {"type": "threshold", "domain": [140, 150, 160], "range": ["#111111", "#222222", "#333333", "#444444"]}}}}
        """#)
        let result = layout(chart)
        let fills = result.items.compactMap { item -> CGColor? in
            if case .rect(_, let fill, _, _, _, _) = item { return fill }
            return nil
        }
        let zone = { (hex: String) in VegaLiteColor(css: hex)?.cgColor }
        // Two bars in their zones, then the stepped legend's four blocks.
        #expect(fills.prefix(2).map { Optional($0) } == [zone("#111111"), zone("#444444")])
        #expect(fills.dropFirst(2).map { Optional($0) } == ["#111111", "#222222", "#333333", "#444444"].map(zone))
        let labels = result.items.compactMap { item -> String? in
            if case .text(let text, _) = item { return text.string }
            return nil
        }
        #expect(labels.contains("140") && labels.contains("150") && labels.contains("160"))
        #expect(result.size.width == 360)
    }
}
