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
        VegaLiteRenderer().layout(.native(chart), configuration: RenderConfiguration(fontSize: 14, maxWidth: width, theme: .fallback, displayMode: .document))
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
        // The card names the row it stopped on: the first one over the cap.
        #expect(failure { _ = try prepare(#"{"data": {"url": "a.csv"}, "mark": "line"}"#, files: ["a.csv": Data(rows.utf8)]) }
            == .tooLarge("a.csv has 100,001 rows (cap 100,000)"))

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

    /// A row with no value (an empty CSV cell: a server down for a while) breaks a line or an
    /// area there, as Vega-Lite's paths do, rather than joining its neighbours across the gap.
    @Test func aMissingValueBreaksALineAndAnArea() throws {
        let csv = Data("x,y\n1,2\n2,3\n3,\n4,5\n5,6\n6,4\n".utf8)
        for mark in ["line", "area"] {
            let chart = try prepare(#"{"data": {"url": "g.csv"}, "mark": "\#(mark)", "encoding": {"x": {"field": "x", "type": "quantitative"}, "y": {"field": "y", "type": "quantitative"}}}"#, files: ["g.csv": csv])
            let runs = layout(chart).items.compactMap { item -> Int? in
                switch item {
                case .line(let line, _, _, _, _, _): line.count
                case .area(let top, _, _, _, _): top.count
                default: nil
                }
            }
            #expect(runs == [2, 3], "\(mark): one run on each side of the missing value")
        }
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

    private func bars(_ result: VegaLiteLayout) -> [(rect: CGRect, fill: CGColor?)] {
        result.items.compactMap { item in
            if case .rect(let rect, let fill, _, _, _, _) = item { return (rect, fill) }
            return nil
        }
    }

    private func scales(_ chart: VegaLiteChart, height: CGFloat = 200) -> VegaLiteScales {
        VegaLiteScales(chart: chart, stacks: [:], plot: CGRect(x: 0, y: 0, width: 300, height: height), theme: .fallback)
    }

    @Test func groupedBarsTileTheirBandOneSlotPerGroup() throws {
        // Vega-Lite gives xOffset a band scale over the parent bandwidth, so a
        // category's groups sit side by side and fill its band exactly.
        for groups in 2...4 {
            let names = (1...groups).map { "g\($0)" }
            let rows = names.map { #"{"c": "A", "m": "\#($0)", "v": 10}"# }.joined(separator: ",")
            let chart = try prepare(#"""
            {"data": {"values": [\#(rows)]}, "mark": "bar",
             "encoding": {"x": {"field": "c", "type": "nominal"}, "xOffset": {"field": "m"},
                          "y": {"field": "v", "type": "quantitative"}, "color": {"field": "m"}}}
            """#)
            let resolved = scales(chart)
            guard case .band(let parent)? = resolved.scale(.x, layer: 0)?.scale,
                  case .band(let nested)? = resolved.scale(.xOffset, layer: 0)?.scale else {
                Issue.record("\(groups) groups: x and xOffset are band scales")
                continue
            }
            let slot = parent.bandwidth / Double(groups)
            #expect(abs(nested.bandwidth - slot) < 0.001, "\(groups) groups")
            #expect(nested.start(.string(names[0])) == 0, "the first group starts the band")
            #expect(abs((nested.start(.string(names[groups - 1])) ?? 0) + nested.bandwidth - parent.bandwidth) < 0.001)
            let rects = bars(layout(chart))
            // The bars come first, then one legend chip and its swatch per group.
            #expect(rects.count == groups * 3, "\(groups) groups")
            let slots = rects.prefix(groups).map { $0.rect }
            #expect(Set(slots.map { Int(($0.width * 100).rounded()) }).count == 1)
            for (left, right) in zip(slots, slots.dropFirst()) {
                #expect(abs(left.maxX - right.minX) < 0.001, "\(groups) groups tile")
            }
        }
    }

    @Test func groupedBarsKeepTheirColoursAndLeaveAMissingGroupEmpty() throws {
        let chart = try prepare(#"""
        {"data": {"values": [
           {"c": "Groceries", "m": "Sep", "v": 610}, {"c": "Groceries", "m": "Oct", "v": 655},
           {"c": "Groceries", "m": "Nov", "v": 702}, {"c": "Groceries", "m": "Dec", "v": 640},
           {"c": "Dining", "m": "Sep", "v": 220}, {"c": "Dining", "m": "Oct", "v": 310}, {"c": "Dining", "m": "Dec", "v": 280}]},
         "mark": "bar",
         "encoding": {"x": {"field": "c", "type": "nominal"}, "xOffset": {"field": "m"},
                      "y": {"field": "v", "type": "quantitative"}, "color": {"field": "m"}}}
        """#)
        let result = layout(chart)
        let rects = bars(result)
        // Seven bars, then the legend's four chips and their swatches.
        #expect(rects.count == 7 + 4 * 2)
        let drawn = rects.prefix(7).map { $0.rect }
        let slot = drawn[0].width
        #expect(Set(drawn.map { Int(($0.width * 100).rounded()) }).count == 1)
        // Groceries fills its band with one slot per month.
        let groceries = drawn.prefix(4).map(\.minX).sorted()
        for (left, right) in zip(groceries, groceries.dropFirst()) {
            #expect(abs(right - left - slot) < 0.001)
        }
        // Nov sorts second (Dec, Nov, Oct, Sep), so Dining's missing row leaves
        // the second slot of its band empty and the other bars where they were.
        let dining = drawn.dropFirst(4).map(\.minX).sorted()
        #expect(abs(dining[1] - dining[0] - 2 * slot) < 0.001)
        #expect(abs(dining[2] - dining[1] - slot) < 0.001)
        // Colour still runs by month, across categories.
        #expect(rects[0].fill == rects[4].fill)
        #expect(rects[1].fill == rects[5].fill)
        #expect(rects[3].fill == rects[6].fill)
        for i in 0..<4 {
            for j in (i + 1)..<4 {
                #expect(rects[i].fill != rects[j].fill)
            }
        }
        let labels = result.items.compactMap { item -> String? in
            if case .text(let text, _) = item { return text.string }
            return nil
        }
        #expect(labels.contains("Sep") && labels.contains("Oct") && labels.contains("Nov") && labels.contains("Dec"))
    }

    @Test func horizontalGroupedBarsStackVerticallyInsideTheCategory() throws {
        let chart = try prepare(#"""
        {"data": {"values": [
           {"c": "Run", "m": "Sep", "v": 12}, {"c": "Run", "m": "Oct", "v": 9}, {"c": "Run", "m": "Nov", "v": 14},
           {"c": "Ride", "m": "Sep", "v": 20}, {"c": "Ride", "m": "Oct", "v": 6}, {"c": "Ride", "m": "Nov", "v": 11}]},
         "height": 120, "mark": "bar",
         "encoding": {"y": {"field": "c", "type": "nominal"}, "yOffset": {"field": "m"},
                      "x": {"field": "v", "type": "quantitative"}, "color": {"field": "m"}}}
        """#)
        let drawn = bars(layout(chart)).prefix(6).map { $0.rect }
        #expect(drawn.count == 6)
        guard case .band(let parent)? = scales(chart, height: 120).scale(.y, layer: 0)?.scale else {
            Issue.record("y is a band scale")
            return
        }
        // Each category's three groups tile a third of its band.
        #expect(Set(drawn.map { Int(($0.height * 100).rounded()) }).count == 1)
        #expect(abs(drawn[0].height - parent.bandwidth / 3) < 0.001)
        for category in [Array(drawn.prefix(3)), Array(drawn.dropFirst(3))] {
            let ordered = category.sorted { $0.minY < $1.minY }
            for (above, below) in zip(ordered, ordered.dropFirst()) {
                #expect(abs(above.maxY - below.minY) < 0.001)
                #expect(abs(above.minX - below.minX) < 0.001)
            }
        }
        // The two categories occupy separate bands, one above the other.
        let first = drawn.prefix(3), second = drawn.dropFirst(3)
        #expect((second.map(\.minY).min() ?? 0) > (first.map(\.maxY).max() ?? 0)
            || (first.map(\.minY).min() ?? 0) > (second.map(\.maxY).max() ?? 0))
    }

    @Test func aHiddenAxisHidesTheSharedAxisItsGridAndItsTitle() throws {
        // One layer saying `axis: null` hides the axis every layer shares, as in
        // Vega-Lite: a calendar heatmap draws no numeric axes over its cells.
        let cells = #"{"mark": {"type": "rect"}, "encoding": {"x": {"field": "cx0", "type": "quantitative", "scale": {"domain": [0, 23]}, "axis": null}, "x2": {"field": "cx1"}, "y": {"field": "cy0", "type": "quantitative", "scale": {"domain": [0, 17]}, "axis": null}, "y2": {"field": "cy1"}}}"#
        let labels = #"{"mark": {"type": "text"}, "encoding": {"x": {"field": "lx", "type": "quantitative"}, "y": {"field": "ly", "type": "quantitative"}, "text": {"field": "label", "type": "nominal"}}}"#
        let rows = #"{"cx0": 1, "cx1": 3, "cy0": 1, "cy1": 3, "lx": 2, "ly": 2, "label": "June"}"#
        let hidden = try prepare(#"{"data": {"values": [\#(rows)]}, "layer": [\#(cells), \#(labels)]}"#)
        let result = layout(hidden)
        // Neither axis line, grid line, label nor title is drawn, and the
        // layers' field names are not joined into a title either.
        let segments = result.items.filter { if case .segment = $0 { true } else { false } }
        #expect(segments.isEmpty)
        let texts = result.items.compactMap { item -> String? in
            if case .text(let text, _) = item { return text.string }
            return nil
        }
        #expect(texts == ["June"])

        // A control: the same chart without `axis: null` draws both axes.
        let plain = cells.replacingOccurrences(of: #""axis": null"#, with: #""axis": {}"#)
        let shown = try prepare(#"{"data": {"values": [\#(rows)]}, "layer": [\#(plain), \#(labels)]}"#)
        let drawn = layout(shown)
        #expect(drawn.items.contains { if case .segment = $0 { true } else { false } })
    }

    @Test func continuousColourDefaultsToVegasHeatmapRamp() throws {
        let rows = #"{"v": 0}, {"v": 150}"#
        func stops(_ encoding: String) throws -> [VegaLiteColor] {
            let chart = try prepare(#"{"data": {"values": [\#(rows)]}, "mark": "rect", "encoding": {"color": \#(encoding)}}"#)
            guard case .sequentialColor(_, let stops, _)? = scales(chart).scale(.color, layer: 0)?.scale else {
                Issue.record("\(encoding) is a sequential colour scale")
                return []
            }
            return stops
        }
        func colour(_ hex: String) -> VegaLiteColor? { VegaLiteColor(css: hex) }
        // No scheme: Vega-Lite's default range for a linear or sqrt colour scale
        // is Vega's heatmap range, yellowgreenblue, not blues.
        let fallback = try stops(#"{"field": "v", "type": "quantitative", "scale": {"type": "sqrt"}}"#)
        #expect(fallback.first == colour("#ffffd9"))
        #expect(fallback.last == colour("#081d58"))
        // A named scheme still wins, and each name maps to its own stops.
        #expect(try stops(#"{"field": "v", "type": "quantitative", "scale": {"type": "linear", "scheme": "blues"}}"#).last == colour("#08306b"))
        #expect(try stops(#"{"field": "v", "type": "quantitative", "scale": {"scheme": "yellowgreen"}}"#).last == colour("#004529"))
        #expect(try stops(#"{"field": "v", "type": "quantitative", "scale": {"scheme": "yellowgreenblue"}}"#) == fallback)
    }
}
