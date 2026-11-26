import Foundation
import Testing
@testable import Oppi

/// Benchmarks for authored Vega-Lite charts: spec parse and preparation
/// ("parse"), then layout ("render"), on charts shaped like a training
/// dashboard's. Mermaid's chart kinds run through the same engine
/// (`MermaidPerfBench`). Charts over the inline row cap read a named
/// ```csv fence, as a reply's would.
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

    /// 1,000 rides' average power: a histogram of 20 bins.
    private static let histogram = (
        spec: #"""
        {"title": "Ride power", "data": {"name": "rides"}, "mark": "bar",
         "encoding": {"x": {"field": "watts", "bin": {"maxbins": 20}, "title": "W"}, "y": {"aggregate": "count", "title": "rides"}}}
        """#,
        named: VegaLiteSpecParser.named("rides", header: "watts", rows: (0 ..< 1000).map { i in
            String(format: "%.0f", 140 + 160 * pow(Double((i * 7919) % 1000) / 1000, 1.6))
        })
    )

    /// A 4 × 3 facet: weekly distance by sport (rows) and intensity (columns), 50 weeks each.
    private static let facet = (
        spec: #"""
        {"title": "Weekly km", "data": {"name": "weeks"},
         "facet": {"row": {"field": "sport"}, "column": {"field": "zone"}},
         "spec": {"height": 60, "mark": "line",
                  "encoding": {"x": {"field": "week", "type": "quantitative", "title": null}, "y": {"field": "km", "type": "quantitative"}}}}
        """#,
        named: VegaLiteSpecParser.named("weeks", header: "week,sport,zone,km", rows: (0 ..< 600).map { i in
            let sport = ["Ride", "Run", "Swim", "Strength"][i % 4], zone = ["easy", "tempo", "hard"][(i / 4) % 3]
            return "\(i / 12),\(sport),\(zone),\(10 + (i * 37) % 50)"
        })
    )

    /// 2,000 days of HRV and its loess trend over the raw points.
    private static let loess = (
        spec: #"""
        {"title": "HRV trend", "data": {"name": "hrv"}, "layer": [
          {"mark": {"type": "point", "opacity": 0.3}, "encoding": {"x": {"field": "day", "type": "quantitative"}, "y": {"field": "hrv", "type": "quantitative", "scale": {"zero": false}}}},
          {"transform": [{"loess": "hrv", "on": "day", "bandwidth": 0.2}], "mark": "line",
           "encoding": {"x": {"field": "day", "type": "quantitative"}, "y": {"field": "hrv", "type": "quantitative"}}}]}
        """#,
        named: VegaLiteSpecParser.named("hrv", header: "day,hrv", rows: (0 ..< 2000).map { day in
            String(format: "%d,%.1f", day, 60 + 8 * sin(Double(day) / 40) + Double((day * 7919) % 13) - 6)
        })
    )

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

    @Test("Pipeline — 1,000-row histogram")
    func pipelineHistogram() {
        RendererTestSupport.benchParseAndRender(
            parser: VegaLiteSpecParser(named: Self.histogram.named), renderer: renderer, input: Self.histogram.spec,
            config: config, prefix: "vegalite", label: "histogram_1000", totalBudgetUs: 10000
        )
    }

    @Test("Pipeline — 4 × 3 facet")
    func pipelineFacet() {
        RendererTestSupport.benchParseAndRender(
            parser: VegaLiteSpecParser(named: Self.facet.named), renderer: renderer, input: Self.facet.spec,
            config: config, prefix: "vegalite", label: "facet_4x3", totalBudgetUs: 20000
        )
    }

    @Test("Pipeline — loess over 2,000 points")
    func pipelineLoess() {
        RendererTestSupport.benchParseAndRender(
            parser: VegaLiteSpecParser(named: Self.loess.named), renderer: renderer, input: Self.loess.spec,
            // 2,000 local fits of 400 neighbours, three robustness passes: ~55 ms in a Debug simulator build.
            config: config, prefix: "vegalite", label: "loess_2000", totalBudgetUs: 120_000
        )
    }
}

/// A spec parsed and prepared, as a block's chart, reading `named` data fences.
private struct VegaLiteSpecParser: DocumentParser {
    var named = VegaLiteNamedData()

    /// A ```csv id=`name` fence of `rows` under `header`.
    static func named(_ name: String, header: String, rows: [String]) -> VegaLiteNamedData {
        var data = VegaLiteNamedData()
        data.add(VegaLiteNamedSource(language: "csv", text: ([header] + rows).joined(separator: "\n")), name: name)
        return data
    }

    func parse(_ source: String) -> VegaLiteDrawing {
        do {
            return .native(try VegaLiteChart.prepare(try VegaLiteSpec.parse(source), files: [:], named: named, deadline: VegaLiteDeadline()))
        } catch {
            Issue.record("the bench chart did not prepare: \(error)")
            return .native(VegaLiteChart(layers: [], independentScales: []))
        }
    }
}
