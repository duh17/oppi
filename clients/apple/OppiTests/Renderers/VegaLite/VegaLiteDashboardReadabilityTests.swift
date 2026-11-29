import CoreGraphics
import Foundation
import Testing
@testable import Oppi

/// What a note of thirty charts needs to read well: one colour per category
/// across its charts, axis labels that thin evenly instead of vanishing, a
/// time axis that a single event does not stretch, and charts that keep their
/// own height (and text size) inline.
@Suite("Vega-Lite dashboard readability")
@MainActor
struct VegaLiteDashboardReadabilityTests {
    private func chart(_ source: String) throws -> VegaLiteChart {
        try VegaLiteChart.prepare(VegaLiteSpec.parse(source), files: [:], deadline: VegaLiteDeadline(seconds: 60))
    }

    private func layout(_ chart: VegaLiteChart, width: CGFloat = 360) -> VegaLiteLayout {
        VegaLiteRenderer().layout(.native(chart), configuration: RenderConfiguration(fontSize: 14, maxWidth: width, theme: .fallback, displayMode: .document))
    }

    /// Bars by model, coloured by model.
    private func modelBars(_ models: [String]) -> String {
        let values = models.enumerated().map { #"{"model": "\#($0.element)", "cost": \#($0.offset + 1)}"# }.joined(separator: ",")
        return #"""
        {"data": {"values": [\#(values)]}, "mark": "bar",
         "encoding": {"x": {"field": "model", "type": "nominal"}, "y": {"field": "cost", "type": "quantitative"},
                      "color": {"field": "model", "type": "nominal"}}}
        """#
    }

    /// Each bar's fill, by its model, in the order the chart draws them.
    private func barFills(_ chart: VegaLiteChart) -> [String: CGColor] {
        let drawn = layout(chart)
        let models = drawn.interaction.legendChips.map(\.label)
        let fills = drawn.interaction.legendChips.map(\.color)
        return Dictionary(uniqueKeysWithValues: zip(models, fills))
    }

    // MARK: Palette

    @Test func oneCategoryKeepsOneColourAcrossTheChartsOfANote() throws {
        let colors = VegaLiteCategoryColors()
        var first = try chart(modelBars(["opus", "sonnet"]))
        first.categoryColors = colors.assign(first.paletteCategories())
        // A later chart lists another model first: opus keeps its colour.
        var second = try chart(modelBars(["grok", "opus", "gemini-flash"]))
        second.categoryColors = colors.assign(second.paletteCategories())

        let a = barFills(first), b = barFills(second)
        #expect(a["opus"] == b["opus"])
        #expect(b["grok"] != a["opus"] && b["grok"] != a["sonnet"])
        #expect(b["gemini-flash"] != b["grok"] && b["gemini-flash"] != a["sonnet"])
    }

    @Test func twelveCategoriesDrawTwelveColours() throws {
        let models = (1 ... 12).map { "model-\($0)" }
        var bars = try chart(modelBars(models))
        bars.categoryColors = VegaLiteCategoryColors().assign(bars.paletteCategories())
        let fills = barFills(bars)
        #expect(fills.count == 12)
        #expect(Set(fills.values.map { $0.components ?? [] }).count == 12, "no colour repeats among twelve categories")
        // The palette starts with the theme's accents, so a short chart looks as before.
        #expect(fills["model-1"] == RenderTheme.fallback.diagramAccents[0])
    }

    @Test func aSpecsOwnColoursAreNotReassigned() throws {
        let colors = VegaLiteCategoryColors()
        _ = colors.assign([.string("Ride")])
        let spec = #"""
        {"data": {"values": [{"sport": "Run", "h": 1}, {"sport": "Ride", "h": 2}]}, "mark": "bar",
         "encoding": {"x": {"field": "sport", "type": "nominal"}, "y": {"field": "h", "type": "quantitative"},
                      "color": {"field": "sport", "type": "nominal", "scale": {"range": ["#ff0000", "#0000ff"]}}}}
        """#
        let ranged = try chart(spec)
        #expect(ranged.paletteCategories().isEmpty, "a range the spec gives carries meaning; the note's palette leaves it alone")
    }

    /// A title that is the chart's headline number (`title.fontSize`) draws large, against
    /// Vega-Lite's 13 pt title, and its subtitle keeps the small size.
    @Test func aTitleFontSizeDrawsTheHeadlineLarge() throws {
        func titles(_ title: String) throws -> [CGFloat] {
            let spec = #"{"title": \#(title), "data": {"values": [{"x": 1, "y": 2}]}, "mark": "point", "encoding": {"x": {"field": "x", "type": "quantitative"}, "y": {"field": "y", "type": "quantitative"}}}"#
            return layout(try chart(spec)).items.compactMap { item -> CGFloat? in
                if case .text(let text, _) = item, text.string == "14%" || text.string == "CPU" { return text.fontSize }
                return nil
            }
        }
        let plain = try #require(try titles(#""14%""#).first)
        let large = try titles(#"{"text": "14%", "subtitle": "CPU", "fontSize": 26}"#)
        #expect(large.count == 2)
        #expect(abs(large[0] - plain * 2) < 0.5, "26 pt is twice the 13 pt default")
        #expect(large[1] < plain, "the subtitle stays small")
    }

    /// Charts that each draw one named series (`color: {datum}`) take one colour each, in the
    /// order their shared `domain` gives, whichever chart is drawn first.
    @Test func oneSeriesChartsTakeTheirOwnColoursInTheirDomainsOrder() throws {
        func series(_ name: String) throws -> VegaLiteChart {
            try chart(#"""
            {"data": {"values": [{"t": 1, "v": 2}, {"t": 2, "v": 3}]}, "mark": "line",
             "encoding": {"x": {"field": "t", "type": "quantitative"}, "y": {"field": "v", "type": "quantitative"},
                          "color": {"datum": "\#(name)", "legend": null, "scale": {"domain": ["CPU", "GPU", "Disk"]}}}}
            """#)
        }
        func stroke(_ chart: VegaLiteChart) -> CGColor? {
            layout(chart).items.lazy.compactMap { item -> CGColor? in
                if case .line(_, _, let stroke, _, _, _) = item { return stroke }
                return nil
            }.first
        }
        let colors = VegaLiteCategoryColors()
        // Disk draws first; its domain still gives CPU the first colour.
        var disk = try series("Disk")
        disk.categoryColors = colors.assign(disk.paletteCategories())
        var cpu = try series("CPU")
        cpu.categoryColors = colors.assign(cpu.paletteCategories())
        #expect(disk.paletteCategories() == [.string("CPU"), .string("GPU"), .string("Disk")])
        #expect(stroke(cpu) != nil && stroke(cpu) != stroke(disk))
        #expect(stroke(cpu) == RenderTheme.fallback.diagramAccents[0])
    }

    // MARK: Axis labels

    /// Thirteen categories down a 150 pt plot: one label line does not fit each band.
    private static let crowded = #"""
    {"height": 150, "data": {"values": [\#((1 ... 13).map { #"{"route": "route-\#(String(format: "%02d", $0))", "n": \#($0)}"# }.joined(separator: ","))]},
     "mark": "bar",
     "encoding": {"y": {"field": "route", "type": "nominal"}, "x": {"field": "n", "type": "quantitative"}}}
    """#

    @Test func aCrowdedBandAxisLabelsEveryOtherCategoryAndTicksEachOne() throws {
        let drawn = layout(try chart(Self.crowded))
        let plot = drawn.interaction.plot
        let labels = drawn.items.compactMap { item -> String? in
            if case .text(let text, _) = item, text.align == .right, text.string.hasPrefix("route-") { return text.string }
            return nil
        }
        #expect(labels == ["route-01", "route-03", "route-05", "route-07", "route-09", "route-11", "route-13"])
        let ticks = drawn.items.filter { item in
            if case .segment(let a, let b, _, _, _, _) = item { return a.y == b.y && abs(b.x - plot.minX) < 0.5 && abs(b.x - a.x - 3) < 0.01 }
            return false
        }
        #expect(ticks.count == 13, "every category keeps a tick, so the skipped ones show")
    }

    @Test func bandLabelStrideIsOneUntilLabelsCollide() {
        #expect(ChartAxisLayout.bandLabelStride(step: 20, labelExtent: 14) == 1)
        #expect(ChartAxisLayout.bandLabelStride(step: 14, labelExtent: 14) == 1)
        #expect(ChartAxisLayout.bandLabelStride(step: 13.9, labelExtent: 14) == 2)
        #expect(ChartAxisLayout.bandLabelStride(step: 4.6, labelExtent: 14) == 4)
        #expect(ChartAxisLayout.bandLabelStride(step: 0, labelExtent: 14) == 1)
    }

    // MARK: Time axis

    @Test func oneEventSpansTheDayAroundItNotADecade() throws {
        let rare = try chart(#"""
        {"data": {"values": [{"hour": "2026-11-24T10:00:00", "timeouts": 1}]}, "mark": "bar",
         "encoding": {"x": {"field": "hour", "type": "temporal"}, "y": {"field": "timeouts", "type": "quantitative"}}}
        """#)
        let scales = VegaLiteScales(chart: rare, stacks: [:], plot: CGRect(x: 0, y: 0, width: 300, height: 200), theme: .fallback)
        guard case .continuous(let x)? = scales.resolved[VegaLiteScales.Key(channel: .x, group: 0)]?.scale else {
            Issue.record("x is a time scale")
            return
        }
        let event = try #require(VegaLiteDateParser.parse("2026-11-24T10:00:00"))
        #expect(x.domain.1 - x.domain.0 == 86_400_000)
        #expect(x.domain.0 < event && event < x.domain.1)
        let labels = layout(rare).items.compactMap { item -> String? in
            if case .text(let text, _) = item { return text.string }
            return nil
        }
        #expect(!labels.contains { $0.contains("2022") || $0.contains("2032") })
    }

    /// A week of daily rows on a phone-wide axis: d3 alone ticks every 12 hours.
    private static func daily(format: String?) -> String {
        let axis = format.map { #", "axis": {"format": "\#($0)"}"# } ?? ""
        let values = (20 ... 25).map { #"{"day": "2026-11-\#($0)", "value": \#($0 * 100)}"# }.joined(separator: ",")
        return #"""
        {"data": {"values": [\#(values)]}, "mark": {"type": "line", "point": true},
         "encoding": {"x": {"field": "day", "type": "temporal", "title": null\#(axis)}, "y": {"field": "value", "type": "quantitative"}}}
        """#
    }

    /// The x axis's labels, left to right: the text centred under the plot.
    private func xLabels(_ drawn: VegaLiteLayout) -> [String] {
        let plot = drawn.interaction.plot
        return drawn.items.compactMap { item -> (CGFloat, String)? in
            if case .text(let text, _) = item, text.align == .center, text.origin.y > plot.maxY { return (text.origin.x, text.string) }
            return nil
        }.sorted { $0.0 < $1.0 }.map(\.1)
    }

    @Test func dailyRowsTickOncePerDayUnderADayFormat() throws {
        let labels = xLabels(layout(try chart(Self.daily(format: "%d"))))
        #expect(labels == ["20", "21", "22", "23", "24", "25"], "each day labelled once: \(labels)")
    }

    /// A week of hourly rows ticks every 12 hours. Where a slot is too narrow for
    /// both a time and its day, the axis keeps the days: eight identical "12:00"s
    /// name no moment.
    @Test func aNoonAndMidnightAxisKeepsTheDays() throws {
        let start = 1_765_900_800_000.0
        let values = (0 ..< 7 * 24).map { #"{"t": \#(Double($0) * 3_600_000 + start), "v": 1}"# }.joined(separator: ",")
        let spec = #"""
        {"data": {"values": [\#(values)]}, "height": 140, "mark": "line",
         "encoding": {"x": {"field": "t", "type": "temporal", "title": null}, "y": {"field": "v", "type": "quantitative"}}}
        """#
        let labels = xLabels(layout(try chart(spec), width: 578))
        #expect(!labels.isEmpty)
        #expect(labels.contains { $0.contains { $0.isLetter } }, "a day is named: \(labels)")
        #expect(zip(labels, labels.dropFirst()).allSatisfy { $0 != $1 }, "no label repeats its neighbour: \(labels)")
    }

    @Test func dailyRowsTickNoFinerThanADayWithoutAFormat() throws {
        let drawn = layout(try chart(Self.daily(format: nil)), width: 700)
        let plot = drawn.interaction.plot
        // The x grid: a vertical line the plot's height per tick (the first shares its x with the y axis).
        let ticks = Set(drawn.items.compactMap { item -> CGFloat? in
            if case .segment(let a, let b, _, _, _, _) = item, a.x == b.x, abs(a.y - plot.minY) < 0.5, abs(b.y - plot.maxY) < 0.5 { return a.x }
            return nil
        })
        #expect(ticks.count == 6, "a tick on each of the six days, none between: \(ticks.sorted())")
    }

    @Test func aMonthFormatTicksMonthsOverSixHourlyRows() throws {
        // Rows every six hours for 45 days, a month label: the format's unit decides.
        let values = (0 ..< 4 * 45).map { #"{"t": \#(Double($0) * 21_600_000 + 1_767_225_600_000), "v": 1}"# }.joined(separator: ",")
        let spec = #"""
        {"data": {"values": [\#(values)]}, "mark": "line",
         "encoding": {"x": {"field": "t", "type": "temporal", "title": null, "axis": {"format": "%b"}}, "y": {"field": "v", "type": "quantitative"}}}
        """#
        let labels = xLabels(layout(try chart(spec), width: 700))
        #expect(!labels.isEmpty)
        #expect(labels.count == Set(labels).count, "no month written twice: \(labels)")
    }

    // MARK: Inline height

    @Test func aNoteShowsAChartAtItsOwnHeightUpToTwoScreens() {
        let tall = VegaLiteInlinePresentation(naturalSize: CGSize(width: 360, height: 900), availableWidth: 360, maxHeight: VegaLiteInlinePresentation.noteMaxHeight)
        #expect(tall.height == 900)
        #expect(!tall.isClipped)
        #expect(tall.imageFrame.size == CGSize(width: 360, height: 900))

        let huge = VegaLiteInlinePresentation(naturalSize: CGSize(width: 360, height: 2_400), availableWidth: 360, maxHeight: VegaLiteInlinePresentation.noteMaxHeight)
        #expect(huge.height == VegaLiteInlinePresentation.noteMaxHeight)
        #expect(huge.isClipped)
        #expect(huge.imageFrame.size.height == 2_400, "clipped, never scaled: text keeps its size")
    }

    @Test func aChatBubbleClipsATallChartWithoutScalingIt() {
        let tall = VegaLiteInlinePresentation(naturalSize: CGSize(width: 360, height: 900), availableWidth: 360, maxHeight: VegaLiteInlinePresentation.chatMaxHeight)
        #expect(tall.height == VegaLiteInlinePresentation.chatMaxHeight)
        #expect(tall.isClipped)
        #expect(tall.imageFrame == CGRect(x: 0, y: 0, width: 360, height: 900))

        let short = VegaLiteInlinePresentation(naturalSize: CGSize(width: 360, height: 240), availableWidth: 360, maxHeight: VegaLiteInlinePresentation.chatMaxHeight)
        #expect(short.height == 240)
        #expect(!short.isClipped)
    }

    // MARK: Table numbers

    @Test func aColumnOfNumbersSharesItsDecimalsAndOtherColumnsStayAsWritten() {
        let rows = NativeDataTableBlockView.alignedDecimals([
            ["opus", "3.7", "12", "2026-11-24", ""],
            ["sonnet", "12.25", "4", "2026-11-25", "n/a"],
            ["grok", "-0.1234567", "", "2026-11-26", "1.5"],
        ])
        #expect(rows.map { $0[1] } == ["3.7000", "12.2500", "-0.1235"], "at most four decimals")
        #expect(rows.map { $0[2] } == ["12", "4", ""], "whole numbers stay whole")
        #expect(rows.map { $0[3] } == ["2026-11-24", "2026-11-25", "2026-11-26"])
        #expect(rows.map { $0[4] } == ["", "n/a", "1.5"], "a column with text is left alone")
        #expect(rows.map { $0[0] } == ["opus", "sonnet", "grok"])
    }

    // MARK: Shape

    @Test func aShapeFieldDrawsOneSymbolPerCategory() throws {
        let points = try chart(#"""
        {"data": {"values": [{"x": 1, "y": 1, "route": "bluetooth"}, {"x": 2, "y": 2, "route": "speaker"}, {"x": 3, "y": 3, "route": "bluetooth"}]},
         "mark": "point",
         "encoding": {"x": {"field": "x", "type": "quantitative"}, "y": {"field": "y", "type": "quantitative"},
                      "shape": {"field": "route", "type": "nominal"}}}
        """#)
        let plot = layout(points).interaction.plot.insetBy(dx: -1, dy: -1)
        let shapes = layout(points).items.compactMap { item -> String? in
            if case .symbol(let center, _, let shape, _, _, _) = item, plot.contains(center) { return shape }
            return nil
        }
        #expect(shapes == ["circle", "square", "circle"])
    }
}
