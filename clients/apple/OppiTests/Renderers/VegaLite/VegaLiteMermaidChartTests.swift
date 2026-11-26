import CoreGraphics
import Foundation
import Testing
@testable import Oppi

/// Mermaid's chart kinds draw as Vega-Lite: their translation keeps what
/// Mermaid draws (slice order and shares, grouped bars under lines, the
/// declared y range, the four tinted quadrants) inside the subset.
@Suite("Mermaid charts as Vega-Lite")
struct VegaLiteMermaidChartTests {
    private let config = RenderConfiguration.default(maxWidth: 360)

    private struct NotAChart: Error {
        let outcome: VegaLiteBlockOutcome
    }

    private func chart(_ source: String) throws -> VegaLiteChart {
        let outcome = VegaLiteChartLoader.mermaidChart(source)
        guard case .chart(let document) = outcome else { throw NotAChart(outcome: outcome) }
        guard let chart = document.drawing.chart else { throw NotAChart(outcome: outcome) }
        return chart
    }

    private func layout(_ source: String) throws -> VegaLiteLayout {
        VegaLiteRenderer().layout(.native(try chart(source)), configuration: config)
    }

    @Test func everyGalleryChartDrawsAsAChart() throws {
        let gallery = try String(contentsOf: TestFixtures.url("mermaid-rendering-gallery.md"), encoding: .utf8)
        let blocks = gallery.components(separatedBy: "```mermaid\n").dropFirst()
            .compactMap { $0.components(separatedBy: "\n```").first }
        let charts = blocks.filter(MermaidParser.isChart)
        // Two pies, an xychart and an xychart-beta, and a quadrant chart.
        #expect(charts.count == 5)
        for source in charts {
            let laidOut = try layout(source)
            #expect(laidOut.markCount > 0, "\(source.prefix(30)) drew no marks")
            #expect(laidOut.size.width <= 360 + 0.5 && laidOut.size.height > 100)
        }
    }

    @Test func aPieKeepsDeclarationOrderClockwiseFromTwelve() throws {
        let laidOut = try layout("""
        pie title Pets
            "Dogs" : 386
            "Cats" : 85
            "Rats" : 15
        """)
        let sectors = laidOut.items.compactMap { item -> (VegaLiteHitIndex.Sector, CGColor)? in
            if case .sector(let sector, let fill, _) = item { return (sector, fill) }
            return nil
        }
        #expect(sectors.count == 3)
        let total = 386.0 + 85 + 15
        #expect(abs(sectors[0].0.start) < 0.0001)
        #expect(abs(Double(sectors[0].0.end) - 386 / total * 2 * .pi) < 0.0001)
        #expect(abs(Double(sectors[2].0.end) - 2 * .pi) < 0.0001)
        // The theme's accents colour the slices in declaration order, as Mermaid did.
        let accents = RenderConfiguration.default().theme.diagramAccents
        #expect(sectors.map(\.1) == Array(accents.prefix(3)))
        // Each slice's share sits outside it; the rats' 3% is too thin to label.
        let labels = laidOut.items.compactMap { item -> String? in
            if case .text(let text, _) = item { return text.string }
            return nil
        }
        #expect(labels.contains("79%") && labels.contains("17%") && !labels.contains("3%"))
        // A tap on a slice reads its name, value and share.
        let readout = laidOut.interaction.readoutLayer
        #expect(readout.map { laidOut.interaction.readoutLines(layer: $0, row: 1) } == ["Cats", "Value: 85", "Share: 17%"])
    }

    @Test func barSeriesGroupUnderLinesWithinTheDeclaredRange() throws {
        let chart = try chart("""
        xychart
            title Mixed
            x-axis [A, B, C]
            y-axis Score 0 --> 10
            bar "Bugs" [8, 14, 4]
            bar "Fixes" [2, 3, 4]
            line "Coverage" [4, 5, 7]
        """)
        #expect(chart.layers.map(\.mark.type) == [.bar, .line])
        let bars = chart.layers[0]
        #expect(bars.encoding[.xOffset]?.field.field == "series")
        #expect(bars.encoding[.y]?.field.scale?.domain == [.number(0), .number(10)])
        #expect(bars.mark.clip)
        #expect(chart.layers[1].mark.point)
        let laidOut = VegaLiteRenderer().layout(.native(chart), configuration: config)
        // Six bars side by side in three bands, and one line.
        #expect(laidOut.markCount == 7)
    }

    @Test func aHorizontalChartRunsItsCategoriesDownY() throws {
        let chart = try chart("""
        xychart-beta horizontal
            x-axis [Mon, Tue]
            bar [3, 5]
        """)
        let layer = try #require(chart.layers.first)
        #expect(layer.encoding[.y]?.field.field == "x")
        #expect(layer.encoding[.x]?.field.field == "value")
        // One unnamed series gets the default colour and no legend.
        #expect(layer.encoding[.color] == nil)
    }

    @Test func quadrantsTintWithTheFirstFourAccents() throws {
        let laidOut = try layout("""
        quadrantChart
            x-axis Low --> High
            y-axis Low --> High
            quadrant-1 Expand
            quadrant-2 Promote
            quadrant-3 Re-evaluate
            quadrant-4 Improve
            A: [0.3, 0.6]
        """)
        let tints = laidOut.items.compactMap { item -> CGColor? in
            if case .rect(_, let fill?, _, _, _, _) = item { return fill.copy(alpha: 1) }
            return nil
        }
        let accents = RenderConfiguration.default().theme.diagramAccents
        #expect(tints == Array(accents.prefix(4)))
        let readout = try #require(laidOut.interaction.readoutLayer)
        #expect(laidOut.interaction.readoutLines(layer: readout, row: 0) == ["A", "x: 0.3", "y: 0.6"])
    }

    @Test func aChartWithNothingToDrawSaysWhy() {
        guard case .fallback(let fallback) = VegaLiteChartLoader.mermaidChart("pie title Empty") else {
            Issue.record("an empty pie drew")
            return
        }
        #expect(fallback.failure.reason == "the pie chart has no slices")
        guard case .fallback(let sideways) = VegaLiteChartLoader.mermaidChart("xychart diagonal\n  bar [1, 2]") else {
            Issue.record("a diagonal xychart drew")
            return
        }
        #expect(sideways.failure.reason.contains("diagonal"))
    }

    @Test func aMermaidChartFenceIsAChartSegment() {
        let segments = FlatSegment.build(from: [
            .codeBlock(language: "mermaid", code: "%% pets\npie\n  \"Dogs\" : 3"),
            .codeBlock(language: "mermaid", code: "flowchart TD\n  A --> B"),
        ], themeID: .dark)
        guard case .vegaLiteChart(_, _, .mermaid) = segments.first else {
            Issue.record("the pie is \(segments)")
            return
        }
        guard case .mermaidDiagram = segments.last else {
            Issue.record("the flowchart is \(segments)")
            return
        }
    }
}
