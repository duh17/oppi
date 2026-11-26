import Foundation
import Testing
@testable import Oppi

/// Benchmarks for authored Vega-Lite charts: spec parse and preparation
/// ("parse"), then layout ("render"), on charts shaped like a training
/// dashboard's. Mermaid's chart kinds run through the same engine
/// (`MermaidPerfBench`).
///
/// Output format: METRIC name=number (microseconds)
@Suite("VegaLitePerfBench", .tags(.perf))
struct VegaLitePerfBench {
    private let parser = VegaLiteSpecParser()
    private let renderer = VegaLiteRenderer()
    private let config = RenderConfiguration.default()

    /// 26 weeks of hours by sport: stacked bars over time with a legend and tooltips.
    private static let weeklyBars: String = {
        let rows = (0 ..< 26).flatMap { week -> [String] in
            let day = String(format: "2026-%02d-%02d", 5 + week / 4, 1 + (week % 4) * 7)
            return [
                #"{"week": "\#(day)", "sport": "Run", "hours": \#(Double((week * 3) % 5) + 1.5)}"#,
                #"{"week": "\#(day)", "sport": "Ride", "hours": \#(Double((week * 7) % 6) + 3)}"#,
            ]
        }
        return """
        {"title": "Weekly hours", "height": 150, "data": {"values": [\(rows.joined(separator: ","))]},
         "mark": {"type": "bar", "width": 8},
         "encoding": {"x": {"field": "week", "type": "temporal", "title": null, "axis": {"format": "%b %d"}},
          "y": {"field": "hours", "type": "quantitative", "title": "hours"},
          "color": {"field": "sport", "type": "nominal", "title": null, "scale": {"domain": ["Run", "Ride"]}},
          "tooltip": [{"field": "week", "type": "temporal", "title": "week of"}, {"field": "sport"}, {"field": "hours", "format": ".1f"}]}}
        """
    }()

    /// 120 days of fitness, fatigue and form: three folded lines.
    private static let foldedLines: String = {
        let rows = (0 ..< 120).map { day -> String in
            let fitness = 80 + Double(day) * 0.25 + 4 * sin(Double(day) / 9)
            let fatigue = 70 + 25 * sin(Double(day) / 4)
            return String(
                format: #"{"date": "2026-%02d-%02d", "fitness": %.1f, "fatigue": %.1f, "form": %.1f}"#,
                7 + day / 30, 1 + day % 28, fitness, fatigue, fitness - fatigue
            )
        }
        return """
        {"title": "Fitness, fatigue and form", "height": 170, "data": {"values": [\(rows.joined(separator: ","))]},
         "transform": [{"fold": ["fitness", "fatigue", "form"], "as": ["measure", "value"]}],
         "mark": {"type": "line", "strokeWidth": 2},
         "encoding": {"x": {"field": "date", "type": "temporal", "title": null, "axis": {"format": "%b %d"}},
          "y": {"field": "value", "type": "quantitative", "title": "load / day"},
          "color": {"field": "measure", "type": "nominal", "title": null, "scale": {"domain": ["fitness", "fatigue", "form"]}},
          "tooltip": [{"field": "date", "type": "temporal"}, {"field": "measure"}, {"field": "value"}]}}
        """
    }()

    @Test("Pipeline — weekly stacked bars")
    func pipelineWeeklyBars() {
        RendererTestSupport.benchParseAndRender(
            parser: parser, renderer: renderer, input: Self.weeklyBars,
            config: config, prefix: "vegalite", label: "weekly_bars", totalBudgetUs: 10000
        )
    }

    @Test("Pipeline — folded lines")
    func pipelineFoldedLines() {
        RendererTestSupport.benchParseAndRender(
            parser: parser, renderer: renderer, input: Self.foldedLines,
            config: config, prefix: "vegalite", label: "folded_lines", totalBudgetUs: 10000
        )
    }
}

/// A spec parsed and prepared, as a block's chart.
private struct VegaLiteSpecParser: DocumentParser {
    func parse(_ source: String) -> VegaLiteDrawing {
        do {
            return .native(try VegaLiteChart.prepare(try VegaLiteSpec.parse(source), files: [:], deadline: VegaLiteDeadline()))
        } catch {
            Issue.record("the bench chart did not prepare: \(error)")
            return .native(VegaLiteChart(layers: [], independentScales: []))
        }
    }
}
