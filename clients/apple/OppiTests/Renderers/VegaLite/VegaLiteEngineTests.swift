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
