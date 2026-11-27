import CoreGraphics
import Foundation
import Testing
@testable import Oppi

/// The everyday charts the native renderer draws beyond one view: a
/// histogram's readout, a facet's and a concat's panels (touch stays in the
/// touched panel, a shared scrub moves every panel's cursor, legend chips
/// hide a series in every panel), and frames that hold their size while the
/// rows load. Their numbers against the engine's are `VegaLiteParityTests`.
@Suite("Vega-Lite histograms and small multiples")
struct VegaLiteSmallMultiplesTests {
    private func chart(_ source: String, missingFilesAreEmpty: Bool = false) throws -> VegaLiteChart {
        try VegaLiteChart.prepare(
            VegaLiteSpec.parse(source), files: [:], deadline: VegaLiteDeadline(seconds: 60), missingFilesAreEmpty: missingFilesAreEmpty
        )
    }

    private func layout(_ chart: VegaLiteChart, part: VegaLiteRenderer.Part = .whole) -> VegaLiteLayout {
        VegaLiteRenderer(part: part).layout(.native(chart), configuration: RenderConfiguration(
            fontSize: 14, maxWidth: 360, theme: .fallback, displayMode: .document
        ))
    }

    private func texts(_ layout: VegaLiteLayout) -> [String] {
        layout.items.compactMap { item in
            if case .text(let text, _) = item { return text.string }
            return nil
        }
    }

    /// Thirty days of three sports.
    private static let days: String = {
        let sports = ["Ride", "Run", "Swim"]
        return (0 ..< 30).map { day in
            #"{"day": \#(day), "sport": "\#(sports[day % 3])", "km": \#(10 + (day * 7) % 23), "kind": "\#(day % 4 == 0 ? "race" : "easy")"}"#
        }.joined(separator: ",")
    }()

    @Test func aHistogramReadsOutItsBinRangeAndCount() throws {
        let rides = (0 ..< 40).map { #"{"km": \#(20 + ($0 * 17) % 60)}"# }.joined(separator: ",")
        let histogram = try chart(#"{"data": {"values": [\#(rides)]}, "mark": "bar", "encoding": {"x": {"field": "km", "bin": true}, "y": {"aggregate": "count"}}}"#)
        let laidOut = layout(histogram)
        let interaction = laidOut.interaction
        let layer = try #require(interaction.readoutLayer)
        let lines = (interaction.indexes[layer]?.targets ?? []).map { interaction.readoutLines(layer: layer, row: $0.row) }
        #expect(lines.count == 6)
        #expect(lines.contains(["40–50 km: 6"]) && lines.contains(["70–80 km: 7"]), "\(lines)")
        // Each bin boundary is an axis tick, under a binned title.
        #expect(texts(laidOut).contains("km (binned)"))
        #expect(["20", "30", "40", "50", "60", "70", "80"].allSatisfy(texts(laidOut).contains))
    }

    private static let facetScrub = #"""
    {"data": {"values": [\#(days)]}, "facet": {"field": "sport"}, "columns": 3,
     "spec": {"encoding": {"x": {"field": "day", "type": "quantitative"}}, "layer": [
       {"mark": "line", "encoding": {"y": {"field": "km", "type": "quantitative"}}},
       {"params": [{"name": "day", "select": {"type": "point", "encodings": ["x"], "on": "pointermove", "nearest": true}}],
        "mark": "rule", "encoding": {"opacity": {"condition": {"param": "day", "empty": false, "value": 1}, "value": 0}}}]}}
    """#

    @Test func aFacetScrubsTheTouchedPanelAndMovesEveryPanelsCursor() throws {
        let faceted = try chart(Self.facetScrub)
        #expect(faceted.panels.map(\.title) == ["Ride", "Run", "Swim"])
        let interaction = layout(faceted).interaction
        #expect(interaction.plots.count == 3)
        // Equal plots; three columns do not fit a phone, so the third panel wraps under the first.
        #expect(Set(interaction.plots.map(\.width)).count == 1)
        #expect(interaction.plots[0].minY == interaction.plots[1].minY && interaction.plots[2].minY > interaction.plots[0].maxY)
        #expect(interaction.plots[2].minX == interaction.plots[0].minX)
        let run = interaction.plots[1]
        let touch = CGPoint(x: run.midX, y: run.midY)
        // The scrub param repeats in every panel; only the touched panel's sets it.
        #expect(interaction.scrubSites.count == 3)
        let site = try #require(interaction.scrubSites(at: touch).first)
        #expect(interaction.scrubSites(at: touch).count == 1)
        #expect(faceted.layers[site.layer].panel == 1)
        let readout = try #require(interaction.readoutLayer(at: touch))
        #expect(faceted.layers[readout].panel == 1)
        let target = try #require(interaction.nearest(layer: readout, to: touch))
        #expect(run.insetBy(dx: -1, dy: -1).contains(target.point))
        #expect(interaction.cursorSpan(layer: readout, row: target.row) == run.minY ... run.maxY)
        // The selection it sets draws the cursor rule in all three panels.
        let scrubbed = try #require(interaction.indexes[site.layer]?.nearest(to: touch))
        let selection = try #require(interaction.selection(site, row: scrubbed.row))
        let rules = interaction.selectionItems(["day": selection]).compactMap { item -> CGPoint? in
            if case .segment(let a, _, _, _, _, _) = item { return a }
            return nil
        }
        #expect(Set(rules.compactMap { point in interaction.plots.firstIndex { $0.insetBy(dx: -1, dy: -1).contains(point) } }) == [0, 1, 2])
    }

    /// A dashboard note's shape: a facet whose spec declares the scrub param
    /// (so every panel's layer carries it), and a plain chart linked on `t`.
    private static let hourly: String = (0 ..< 24).flatMap { hour in
        ["https handshake", "ws ping rtt"].flatMap { metric in
            ["iPhone", "iPad"].map { device in
                #"{"t": "2026-11-26T\#(String(format: "%02d", hour)):00:00Z", "metric": "\#(metric)", "device": "\#(device)", "p50": \#(40 + (hour * 7) % 30)}"#
            }
        }
    }.joined(separator: ",")

    @MainActor
    @Test func anotherChartsScrubClearsAFacetsRepeatedScrubParamOnce() throws {
        let param = #""params": [{"name": "t", "select": {"type": "point", "encodings": ["x"], "on": "pointermove", "nearest": true}}]"#
        let line = #""mark": {"type": "line", "interpolate": "monotone"}, "encoding": {"x": {"field": "t", "type": "temporal", "title": null}, "y": {"field": "p50", "type": "quantitative", "title": null}, "color": {"field": "device", "type": "nominal", "title": null}}"#
        let faceted = layout(try chart(#"""
        {"data": {"values": [\#(Self.hourly)]}, "height": 85,
         "facet": {"field": "metric", "type": "nominal", "title": null, "sort": ["https handshake", "ws ping rtt"]}, "columns": 2,
         "spec": {\#(param), \#(line)}, "resolve": {"scale": {"y": "independent"}}}
        """#))
        let plain = layout(try chart(#"{"data": {"values": [\#(Self.hourly)]}, \#(param), \#(line)}"#))
        #expect(faceted.interaction.scrubSites.map(\.param.name) == ["t", "t"])

        let store = VegaLiteSelectionStore()
        let facetView = VegaLiteChartInteractionView(mode: .inline)
        let plainView = VegaLiteChartInteractionView(mode: .inline)
        for (view, laidOut) in [(facetView, faceted), (plainView, plain)] {
            view.configure(layout: laidOut, contentRect: CGRect(origin: .zero, size: laidOut.size), palette: ThemeID.dark.palette)
            view.attach(to: store)
        }
        let panel = faceted.interaction.plots[1]
        facetView.scrub(at: CGPoint(x: panel.midX, y: panel.midY))
        #expect(facetView.selections["t"] != nil)

        // The other chart's scrub replaces the facet's own: its one `t` selection clears.
        let plot = plain.interaction.plot
        plainView.scrub(at: CGPoint(x: plot.minX + plot.width / 4, y: plot.midY))
        #expect(store.scrub?.source == ObjectIdentifier(plainView))
        #expect(facetView.selections["t"] == nil)
        #expect(facetView.summary != nil, "The facet follows the other chart's cursor")
    }

    @Test func legendChipsHideASeriesInEveryPanel() throws {
        let spec = #"{"data": {"values": [\#(Self.days)]}, "mark": "bar", "encoding": {"x": {"field": "day", "type": "ordinal"}, "y": {"field": "km", "type": "quantitative"}, "color": {"field": "kind", "type": "nominal"}, "facet": {"field": "sport", "columns": 2}}}"#
        var faceted = try chart(spec)
        let shown = layout(faceted)
        #expect(shown.interaction.legendChips.map(\.label) == ["easy", "race"])
        let race = try #require(shown.interaction.legendChips.last)
        faceted.hiddenSeries = shown.interaction.toggling(race)
        let hidden = layout(faceted)
        func barsPerPanel(_ laidOut: VegaLiteLayout) -> [Int] {
            laidOut.interaction.plots.map { plot in
                laidOut.items.filter { item in
                    if case .rect(let rect, _?, _, _, _, _) = item { return plot.insetBy(dx: -0.5, dy: -0.5).contains(rect) && rect.height > 0 }
                    return false
                }.count
            }
        }
        // Races fall on days 0, 4, 8…: some in every panel.
        let before = barsPerPanel(shown), after = barsPerPanel(hidden)
        #expect(before == [10, 10, 10])
        #expect(zip(before, after).allSatisfy { $0 > $1 }, "\(before) → \(after)")
        #expect(after.reduce(0, +) == 30 - 8)
        // Axes hold still: the shared y spans the hidden series too.
        #expect(hidden.interaction.plots == shown.interaction.plots)
    }

    @Test func aFacetOrConcatFrameHoldsItsSizeWhileRowsLoad() throws {
        // A facet whose sort list names its panels, and a concat, frame at their drawn size.
        let facet = #"""
        {"data": {"url": "days.csv"}, "facet": {"field": "sport", "sort": ["Ride", "Run", "Swim"]}, "columns": 2,
         "spec": {"height": 90, "mark": "bar", "encoding": {"x": {"field": "kind", "type": "nominal"}, "y": {"aggregate": "count"}}}}
        """#
        let concat = #"""
        {"data": {"url": "days.csv"}, "vconcat": [
          {"title": "Distance", "height": 80, "mark": "line", "encoding": {"x": {"field": "day", "type": "quantitative"}, "y": {"field": "km", "type": "quantitative"}}},
          {"title": "Races", "height": 60, "mark": "bar", "encoding": {"x": {"field": "kind", "type": "nominal"}, "y": {"aggregate": "count"}}}]}
        """#
        for spec in [facet, concat] {
            let frame = layout(try chart(spec, missingFilesAreEmpty: true), part: .still).size
            let drawn = layout(try chart(spec.replacingOccurrences(of: #"{"url": "days.csv"}"#, with: #"{"values": [\#(Self.days)]}"#))).size
            #expect(frame == drawn, "\(spec.prefix(60))…")
        }
    }

    @Test func aConcatScalesEachViewOnItsOwnAndRepeatFillsItsFields() throws {
        let repeated = try chart(#"{"data": {"values": [\#(Self.days)]}, "repeat": ["km", "day"], "spec": {"mark": "point", "encoding": {"x": {"field": "sport", "type": "nominal"}, "y": {"field": {"repeat": "repeat"}, "type": "quantitative"}}}}"#)
        #expect(repeated.panels.count == 2)
        #expect(repeated.panelScales == [.x, .y])
        #expect(repeated.layers.map { $0.encoding[.y]?.field.field } == ["km", "day"])
        let laidOut = layout(repeated)
        // Each view titles its own y axis over its own panel.
        #expect(texts(laidOut).contains("km") && texts(laidOut).contains("day"))
        #expect(laidOut.interaction.plots.count == 2)
    }

    @Test func anErrorBandReadsOutAsItsRangeBesideItsMean() throws {
        let banded = try chart(#"""
        {"data": {"values": [\#(Self.days)]}, "transform": [{"calculate": "floor(datum.day / 10)", "as": "decade"}],
         "encoding": {"x": {"field": "decade", "type": "quantitative"}, "color": {"field": "kind", "type": "nominal"}},
         "layer": [{"mark": {"type": "errorband", "extent": "stdev"}, "encoding": {"y": {"field": "km", "type": "quantitative"}}},
                   {"mark": "line", "encoding": {"y": {"aggregate": "mean", "field": "km", "type": "quantitative"}}}]}
        """#)
        let interaction = layout(banded).interaction
        let layer = try #require(interaction.readoutLayer)
        let target = try #require(interaction.indexes[layer]?.targets.first)
        let lines = interaction.readout(layer: layer, row: target.row, at: target.point).lines.map(\.text)
        // Each kind's band as low–high, and its mean as one value.
        #expect(lines.filter { $0.contains("–") }.count == 2, "\(lines)")
        #expect(lines.filter { !$0.contains("–") }.count == 2, "\(lines)")
    }

    @Test func aNormalizedStackLabelsSharesAndReadsOutValues() throws {
        let shares = try chart(#"{"data": {"values": [\#(Self.days)]}, "mark": "bar", "encoding": {"x": {"field": "sport", "type": "nominal"}, "y": {"aggregate": "sum", "field": "km", "stack": "normalize"}, "color": {"field": "kind", "type": "nominal"}}}"#)
        let laidOut = layout(shares)
        #expect(texts(laidOut).contains("100%") && texts(laidOut).contains("0%"))
        let interaction = laidOut.interaction
        let layer = try #require(interaction.readoutLayer)
        let target = try #require(interaction.indexes[layer]?.targets.first)
        // The readout gives the kilometres, not the share.
        let card = interaction.readout(layer: layer, row: target.row, at: target.point)
        #expect(card.lines.allSatisfy { !$0.text.contains("%") }, "\(card.summary)")
    }
}
