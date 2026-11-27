import CoreGraphics
import Foundation
import Testing
@testable import Oppi

/// Expressions, formats, scales, and transforms follow the official Vega
/// runtime, because specs are written and validated against it.
@Suite("Vega-Lite engine")
struct VegaLiteEngineTests {
    private func eval(_ source: String, _ row: [String: VegaLiteValue] = [:]) throws -> VegaLiteValue {
        try VegaLiteExpression.parse(source).evaluate { row[$0] ?? .null }
    }

    // MARK: Expressions

    @Test func expressionsCoerceLikeJavaScript() throws {
        // CSV cells are text; comparisons with numbers compare numerically, + concatenates.
        #expect(try eval("datum.hr < 140", ["hr": .string("122")]) == .bool(true))
        #expect(try eval("datum.a + datum.b", ["a": .number(15), "b": .string("25")]) == .string("1525"))
        #expect(try eval("(datum.a + datum.b) / 2", ["a": .number(15), "b": .number(25)]) == .number(20))
        // A date (milliseconds) against date text is NaN in JS, so false: the "drew nothing" trap.
        #expect(try eval("datum.date >= '2026-09-07'", ["date": .number(1_789_000_000_000)]) == .bool(false))
        #expect(try eval("'b' > 'a' && !(1 == '2')") == .bool(true))
        #expect(try eval("['M','T','W'][datum.value]", ["value": .number(1)]) == .string("T"))
        let zone = "datum.hr < 140 ? 'Z1' : datum.hr < 150 ? 'Z2' : datum.hr < 160 ? 'Z3' : 'Z4'"
        #expect(try eval(zone, ["hr": .number(155)]) == .string("Z3"))
        let pace = "floor(datum.value) + ':' + (round((datum.value % 1) * 60) < 10 ? '0' : '') + round((datum.value % 1) * 60)"
        #expect(try eval(pace, ["value": .number(4.05)]) == .string("4:03"))
        #expect(try eval("format(datum.v, '$,.0f')", ["v": .number(5425.4)]) == .string("$5,425"))
        #expect(throws: VegaLiteExpression.ParseError.outside("expression function toDate() is outside the subset")) {
            try VegaLiteExpression.parse("toDate(datum.d)")
        }
    }

    // MARK: Formats

    @Test func numberAndTimeFormatsFollowD3() throws {
        #expect(VegaLiteNumberFormat.format(1234.5, ",.1f") == "1,234.5")
        #expect(VegaLiteNumberFormat.format(0.4567, ".0%") == "46%")
        #expect(VegaLiteNumberFormat.format(-12, "$,.2f") == "−$12.00")
        #expect(VegaLiteNumberFormat.format(15300, "~s") == "15.3k")
        #expect(VegaLiteNumberFormat.format(4.94, "") == "4.94")
        #expect(VegaLiteNumberFormat.tickSpecifier(step: 0.2) == ",.1f")
        let ms = try #require(VegaLiteDateParser.parse("2026-11-01"))
        #expect(VegaLiteTimeFormat.format(ms, "%b %d, %Y", utc: false) == "Nov 01, 2026")
        #expect(VegaLiteTimeFormat.format(ms, "%a %-d", utc: false) == "Sun 1")
        let utc = try #require(VegaLiteDateParser.parse("2026-11-01T00:00:00Z"))
        #expect(VegaLiteTimeFormat.format(utc, "%b %d, %Y", utc: true) == "Nov 01, 2026")
    }

    // MARK: Scales

    @Test func linearTicksMatchD3() {
        // A pace axis with a reversed domain [5.2, 3.7] over 170 pt (ceil(170/40) = 5 ticks asked).
        let scale = VegaLiteContinuousScale(kind: .linear, domain: (5.2, 3.7), range: (170, 0))
        let ticks = scale.ticks(count: 5).map { ($0 * 10).rounded() / 10 }
        #expect(ticks == [3.8, 4.0, 4.2, 4.4, 4.6, 4.8, 5.0, 5.2])
        // The reversed domain puts the slow end at the bottom.
        #expect(scale.map(5.2) == 170)
        #expect(scale.map(3.7) == 0)
        #expect(VegaLiteContinuousScale.niced(3, 97) == (0, 100))
        let sqrt = VegaLiteContinuousScale(kind: .sqrt, domain: (0, 100), range: (0, 10))
        #expect(sqrt.map(25) == 5)
    }

    @Test func aLogDomainNicesToWholeDecadesThatHoldTheData() {
        // d3's log nice floors and ceils in log space, so the domain ends at the decade above the data
        // (100,000) and labels every decade inside it; unniced, the data's top sits on the plot's edge
        // and the axis's last label is the decade below it (10,000).
        #expect(VegaLiteContinuousScale.nicedLog(0.3, 28_624) == (0.1, 100_000))
        #expect(VegaLiteContinuousScale.nicedLog(1, 28_624) == (1, 100_000))
        #expect(VegaLiteContinuousScale.nicedLog(0.0012, 0.0032) == (0.001, 0.01))
    }

    /// A log y whose top sits between decades draws every mark inside its plot.
    @Test func aLogChartDrawsItsMarksInsideThePlot() throws {
        // The dashboard's block over a CSV: cells are text until the spec's encodings type them, so a
        // folded measure arrives as text ("6412", "28624") while its domain holds numbers. A text cell
        // read as a date would put the year 6412, 240 pt above a plot that tops out at 28,624.
        let csv = """
        t,metric,p50,tm99,max
        2026-11-19T12:00,http request,74,56.1,594
        2026-11-19T13:00,http request,3,0.5,28624
        2026-11-19T14:00,http request,0,268.2,6412
        2026-11-19T15:00,http request,3120,12.4,3268
        """
        let source = #"""
        {"title": "Latency (log)", "data": {"url": "data/latency.csv"}, "height": 140,
         "transform": [{"filter": "datum.metric == 'http request'"}, {"fold": ["p50", "tm99", "max"], "as": ["stat", "ms"]}, {"filter": "datum.ms > 0"}],
         "mark": {"type": "line", "interpolate": "monotone"},
         "encoding": {"x": {"field": "t", "type": "temporal", "title": null},
                      "y": {"field": "ms", "type": "quantitative", "scale": {"type": "log"}},
                      "color": {"field": "stat", "type": "nominal"}}}
        """#
        let chart = try VegaLiteChart.prepare(
            VegaLiteSpec.parse(source),
            files: ["data/latency.csv": Data(csv.utf8)],
            deadline: VegaLiteDeadline(seconds: 30)
        )
        let drawn = VegaLiteRenderer().layout(.native(chart), configuration: RenderConfiguration(fontSize: 14, maxWidth: 700, theme: .fallback, displayMode: .document))
        let plot = drawn.interaction.plot(layer: 0)
        // The top of the plot is the domain's 100,000; 28,624 sits inside it, not at its edge.
        let outside = (drawn.interaction.indexes[0]?.targets ?? []).filter { $0.point.y < plot.minY - 0.5 || $0.point.y > plot.maxY + 0.5 }
        #expect(outside.isEmpty, "\(outside.count) marks outside the plot: \(outside.map(\.point))")
        // A log axis labels each decade at its own precision: the decade below 1 is 0.1, not "0".
        let yLabels = drawn.items.compactMap { item -> (CGFloat, String)? in
            if case .text(let text, _) = item, text.align == .right, text.origin.x < plot.minX { return (text.origin.y, text.string) }
            return nil
        }.sorted { $0.0 < $1.0 }.map(\.1)
        #expect(yLabels == ["100,000", "10,000", "1,000", "100", "10", "1", "0.1"], "y labels: \(yLabels)")
        // Vega paints the title after the plot: a mark above the plot passes behind it.
        guard case .text(let title, _)? = drawn.items.last else {
            Issue.record("the title is the last thing drawn")
            return
        }
        #expect(title.string == "Latency (log)", "the title paints over any mark: \(title.string)")
    }

    @Test func thresholdColoursZonesByBoundary() {
        let colors = ["#565f89", "#7aa2f7", "#9ece6a"].compactMap { VegaLiteColor(css: $0)?.cgColor }
        let scale = VegaLiteScales.Scale.thresholdColor([140, 150], colors)
        #expect(scale.color(.number(139.9)) == colors[0])
        #expect(scale.color(.number(140)) == colors[1])
        #expect(scale.color(.string("155")) == colors[2])
    }

    @Test func bandScaleSpacesCategoriesWithPadding() throws {
        let band = VegaLiteBandScale(domain: [.string("a"), .string("b")], range: (0, 100), paddingInner: 0.1, paddingOuter: 0.05, isPoint: false)
        let a = try #require(band.start(.string("a"))), b = try #require(band.start(.string("b")))
        #expect(a > 0 && b > a)
        #expect(abs(b + band.bandwidth - (100 - a)) < 0.001)
    }

    // MARK: Transforms

    private func table(_ rows: [[String: VegaLiteValue]]) -> VegaLiteTable {
        VegaLiteTable.fromRows(rows.map { $0.sorted { $0.key < $1.key }.map { ($0.key, $0.value) } })
    }

    private func transformed(_ spec: String, _ rows: [[String: VegaLiteValue]]) throws -> VegaLiteTable {
        let parsed = try VegaLiteSpec.parse(spec)
        var result = table(rows)
        for transform in parsed.root.transforms { try result.apply(transform, deadline: VegaLiteDeadline(), selections: [:], nearest: []) }
        return result
    }

    @Test func filterCalculateAggregateAndFold() throws {
        let rows: [[String: VegaLiteValue]] = [
            ["cat": .string("Run"), "h": .number(1), "w": .number(2)],
            ["cat": .string("Ride"), "h": .number(3), "w": .number(1)],
            ["cat": .string("Run"), "h": .number(5), "w": .number(0)],
        ]
        let filtered = try transformed(#"{"transform": [{"filter": {"field": "h", "gte": 3}}, {"calculate": "datum.h * 2", "as": "d"}], "mark": "bar"}"#, rows)
        #expect(filtered.rows.map { filtered.value($0, "d") } == [.number(6), .number(10)])

        let summed = try transformed(#"{"transform": [{"aggregate": [{"op": "sum", "field": "h", "as": "t"}, {"op": "count", "as": "n"}], "groupby": ["cat"]}], "mark": "bar"}"#, rows)
        #expect(summed.rows.map { [summed.value($0, "cat"), summed.value($0, "t"), summed.value($0, "n")] }
            == [[.string("Run"), .number(6), .number(2)], [.string("Ride"), .number(3), .number(1)]])

        let folded = try transformed(#"{"transform": [{"fold": ["h", "w"], "as": ["k", "v"]}], "mark": "bar"}"#, rows)
        #expect(folded.count == 6)
        #expect(folded.rows.prefix(2).map { folded.value($0, "k") } == [.string("h"), .string("w")])
    }

    @Test func windowFramesSortAndPeers() throws {
        let rows: [[String: VegaLiteValue]] = (1...5).reversed().map { ["day": .number(Double($0)), "v": .number(Double($0) * 10)] }
        let cumulative = try transformed(#"{"transform": [{"window": [{"op": "sum", "field": "v", "as": "c"}, {"op": "lag", "field": "v", "as": "prev"}, {"op": "rank", "as": "r"}], "sort": [{"field": "day"}]}], "mark": "line"}"#, rows)
        let byDay = cumulative.rows.sorted { cumulative.value($0, "day").number < cumulative.value($1, "day").number }
        #expect(byDay.map { cumulative.value($0, "c") } == [10, 30, 60, 100, 150].map { .number($0) })
        #expect(cumulative.value(byDay[0], "prev") == .null)
        #expect(cumulative.value(byDay[2], "prev") == .number(20))
        #expect(byDay.map { cumulative.value($0, "r") } == [1, 2, 3, 4, 5].map { .number($0) })

        let smooth = try transformed(#"{"transform": [{"window": [{"op": "mean", "field": "v", "as": "m"}], "frame": [-1, 1]}], "mark": "line"}"#, rows)
        // Input order 50, 40, 30, 20, 10.
        #expect(smooth.rows.map { smooth.value($0, "m") } == [45, 40, 30, 20, 15].map { .number($0) })
    }

    @Test func timeUnitTruncatesInUTC() throws {
        let rows: [[String: VegaLiteValue]] = [["d": .string("2026-11-18")]]
        let result = try transformed(#"{"transform": [{"timeUnit": "utcyearmonth", "field": "d", "as": "m"}], "mark": "bar"}"#, rows)
        #expect(result.value(result.rows[0], "m") == .number(try #require(VegaLiteDateParser.parse("2026-11-01T00:00:00Z"))))
    }
}
