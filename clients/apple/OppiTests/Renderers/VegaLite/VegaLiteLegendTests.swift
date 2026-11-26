import CoreGraphics
import Foundation
import Testing
@testable import Oppi

/// The viewer's own touch interaction, which needs nothing in the spec: the
/// series legend's chips hide, show and solo series, the readout card lists
/// every shown series at the scrubbed category, and a pie's slice reads on a tap.
@Suite("Vega-Lite legend chips and readout")
struct VegaLiteLegendTests {
    private func chart(_ source: String) throws -> VegaLiteChart {
        try VegaLiteChart.prepare(VegaLiteSpec.parse(source), files: [:], deadline: VegaLiteDeadline(seconds: 60))
    }

    private func layout(_ chart: VegaLiteChart) -> VegaLiteLayout {
        VegaLiteRenderer().layout(.native(chart), configuration: RenderConfiguration(fontSize: 14, maxWidth: 360, theme: .fallback, displayMode: .document))
    }

    /// Three weeks of hours by sport, stacked.
    private static let weekly = #"""
    {"data": {"values": [
      {"week": "W1", "sport": "Run", "hours": 2}, {"week": "W1", "sport": "Ride", "hours": 5},
      {"week": "W2", "sport": "Run", "hours": 3}, {"week": "W2", "sport": "Ride", "hours": 4},
      {"week": "W3", "sport": "Run", "hours": 1}, {"week": "W3", "sport": "Ride", "hours": 6}]},
     "mark": "bar",
     "encoding": {"x": {"field": "week", "type": "ordinal"}, "y": {"field": "hours", "type": "quantitative"},
                  "color": {"field": "sport", "type": "nominal", "scale": {"domain": ["Run", "Ride"]}}}}
    """#

    /// The bars on the plot (legend chips and swatches sit below it).
    private func bars(_ layout: VegaLiteLayout) -> [CGRect] {
        let plot = layout.interaction.plot.insetBy(dx: -0.5, dy: -0.5)
        return layout.items.compactMap { item in
            if case .rect(let rect, _?, _, _, _, _) = item, rect.height > 0, plot.contains(rect) { return rect }
            return nil
        }
    }

    private func yLabels(_ layout: VegaLiteLayout) -> [String] {
        layout.items.compactMap { item in
            if case .text(let text, _) = item, text.align == .right { return text.string }
            return nil
        }
    }

    @Test func aChipHidesItsSeriesWhileTheAxesHoldStill() throws {
        let all = try chart(Self.weekly)
        let shown = layout(all)
        let chips = shown.interaction.legendChips
        #expect(chips.map(\.label) == ["Run", "Ride"])
        #expect(bars(shown).count == 6)

        let ride = try #require(chips.last)
        let hidden = shown.interaction.toggling(ride)
        #expect(hidden == [.string("Ride")])
        var hiding = all
        hiding.hiddenSeries = hidden
        let without = layout(hiding)
        // Only Run's three bars draw; the y axis keeps the domain both series made.
        #expect(bars(without).count == 3)
        #expect(yLabels(without) == yLabels(shown))
        #expect(without.size == shown.size)
        // Both chips stay, the hidden one dimmed, so it can be tapped back.
        #expect(without.interaction.legendChips.map(\.label) == ["Run", "Ride"])
        #expect(without.interaction.toggling(try #require(without.interaction.legendChips.last)).isEmpty)
    }

    @Test func aStackClosesUpOverTheShownSeries() throws {
        var hiding = try chart(Self.weekly)
        hiding.hiddenSeries = [.string("Run")]
        let ridesOnly = layout(hiding)
        let plotBottom = ridesOnly.interaction.plot.maxY
        // Ride stacked above Run; with Run hidden its bars stand on the baseline.
        for bar in bars(ridesOnly) {
            #expect(abs(bar.maxY - plotBottom) < 0.5, "\(bar) floats above \(plotBottom)")
        }
    }

    @Test func aLongPressShowsOnlyItsSeriesAndAgainShowsEvery() throws {
        let interaction = layout(try chart(Self.weekly)).interaction
        let run = try #require(interaction.legendChips.first)
        let solo = interaction.soloing(run)
        #expect(solo == [.string("Ride")])
        var soloed = try chart(Self.weekly)
        soloed.hiddenSeries = solo
        let alone = layout(soloed).interaction
        #expect(alone.soloing(try #require(alone.legendChips.first)).isEmpty)
        // The last series showing does not hide: a chart of nothing reads as broken.
        #expect(alone.toggling(try #require(alone.legendChips.first)) == solo)
    }

    @Test func noLegendMeansNoChips() throws {
        let source = Self.weekly.replacingOccurrences(of: #""scale": {"domain": ["Run", "Ride"]}"#, with: #""legend": null"#)
        #expect(layout(try chart(source)).interaction.legendChips.isEmpty)
    }

    @Test func theReadoutListsEveryShownSeriesAtTheCategory() throws {
        let shown = layout(try chart(Self.weekly)).interaction
        let layer = try #require(shown.readoutLayer)
        let w2 = try #require(shown.indexes[layer]?.targets.first { $0.row == 2 })
        let card = shown.readout(layer: layer, row: 2, at: w2.point)
        #expect(card.header == "W2")
        #expect(card.lines.map(\.text) == ["Run: 3", "Ride: 4"])
        #expect(card.lines.allSatisfy { $0.color != nil })

        var hiding = try chart(Self.weekly)
        hiding.hiddenSeries = [.string("Run")]
        let ridesOnly = layout(hiding).interaction
        let ride = try #require(ridesOnly.indexes[layer]?.targets.first { $0.row == 3 })
        #expect(ridesOnly.readout(layer: layer, row: 3, at: ride.point).lines.map(\.text) == ["Ride: 4"])
    }

    @MainActor
    @Test func aChipTapHidesTheSeriesAndABoundLegendSelectsInstead() throws {
        let weekly = layout(try chart(Self.weekly))
        let view = VegaLiteChartInteractionView(mode: .inline)
        view.configure(layout: weekly, contentRect: CGRect(origin: .zero, size: weekly.size), palette: ThemeID.dark.palette)
        var asked: Set<VegaLiteValue>?
        view.onHiddenSeriesChange = { asked = $0 }
        let ride = try #require(weekly.interaction.legendChips.last)
        view.tap(at: CGPoint(x: ride.rect.midX, y: ride.rect.midY))
        #expect(asked == [.string("Ride")])

        let bound = Self.weekly.replacingOccurrences(of: #""mark": "bar","#, with: #"""
        "params": [{"name": "sport", "select": {"type": "point", "fields": ["sport"]}, "bind": "legend"}], "mark": "bar",
        """#)
        let selecting = layout(try chart(bound))
        let store = VegaLiteSelectionStore()
        let boundView = VegaLiteChartInteractionView(mode: .inline)
        boundView.configure(layout: selecting, contentRect: CGRect(origin: .zero, size: selecting.size), palette: ThemeID.dark.palette)
        boundView.attach(to: store)
        asked = nil
        boundView.onHiddenSeriesChange = { asked = $0 }
        let boundRide = try #require(selecting.interaction.legendChips.last)
        boundView.tap(at: CGPoint(x: boundRide.rect.midX, y: boundRide.rect.midY))
        #expect(store.selections["sport"] == .point(["sport": .string("Ride")]))
        #expect(asked == nil)
        boundView.tap(at: CGPoint(x: boundRide.rect.midX, y: boundRide.rect.midY))
        #expect(store.selections["sport"] == nil)
    }

    @MainActor
    @Test func aTapOnASliceReadsItsValueAndShare() throws {
        guard case .chart(let document) = VegaLiteChartLoader.mermaidChart("pie\n  \"Dogs\" : 3\n  \"Cats\" : 1") else {
            Issue.record("the pie did not draw")
            return
        }
        let pie = try #require(document.drawing.chart.map(layout))
        let view = VegaLiteChartInteractionView(mode: .inline)
        view.configure(layout: pie, contentRect: CGRect(origin: .zero, size: pie.size), palette: ThemeID.dark.palette)
        var opened = false
        view.onOpenFullScreen = { opened = true }
        let plot = pie.interaction.plot
        // Dogs fill the first three quarters clockwise from twelve: right of centre.
        view.tap(at: CGPoint(x: plot.midX + 30, y: plot.midY))
        #expect(view.summary == "Dogs, Value: 3, Share: 75%")
        #expect(!opened)
        // A tap on the other slice reads that one; on the same slice again clears
        // the readout; a tap with nothing to read opens full screen.
        view.tap(at: CGPoint(x: plot.midX - 20, y: plot.midY - 30))
        #expect(view.summary == "Cats, Value: 1, Share: 25%")
        view.tap(at: CGPoint(x: plot.midX - 20, y: plot.midY - 30))
        #expect(view.summary == nil)
        view.tap(at: CGPoint(x: 2, y: 2))
        #expect(opened)
    }
}
