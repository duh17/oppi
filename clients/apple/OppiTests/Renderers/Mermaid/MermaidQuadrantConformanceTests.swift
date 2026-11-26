import Testing
@testable import Oppi

// SPEC: https://mermaid.js.org/syntax/quadrantChart.html
//
// COVERAGE:
// [x] quadrantChart type detection
// [x] title
// [x] x-axis left / left --> right
// [x] y-axis bottom / bottom --> top
// [x] quadrant-1..4
// [x] points Name: [x, y] in 0...1
// [x] malformed input does not crash
//
// A quadrant chart draws as Vega-Lite (`VegaLiteMermaidChartTests`).
//
// DEFERRED:
// [ ] point radius/color/classDef styling

@Suite("Quadrant Conformance — Mermaid quadrantChart")
struct MermaidQuadrantConformanceTests {

    private static let gallery = """
        quadrantChart
          title Reach and engagement of campaigns
          x-axis Low Reach --> High Reach
          y-axis Low Engagement --> High Engagement
          quadrant-1 We should expand
          quadrant-2 Need to promote
          quadrant-3 Re-evaluate
          quadrant-4 May be improved
          Campaign A: [0.3, 0.6]
          Campaign B: [0.45, 0.23]
          Campaign C: [0.57, 0.69]
          Campaign D: [0.78, 0.34]
          Campaign E: [0.40, 0.34]
          Campaign F: [0.35, 0.78]
        """

    @Test func detectsQuadrantChartKeyword() {
        let result = MermaidParser().parse(Self.gallery)
        guard case .quadrantChart = result else {
            Issue.record("Expected quadrantChart, got \(result)")
            return
        }
    }

    @Test func officialAxisAndPoints() {
        let diagram = MermaidQuadrantParser.parse(lines: Self.gallery.components(separatedBy: "\n"))
        #expect(diagram.title == "Reach and engagement of campaigns")
        #expect(diagram.xAxisLeft == "Low Reach")
        #expect(diagram.xAxisRight == "High Reach")
        #expect(diagram.yAxisBottom == "Low Engagement")
        #expect(diagram.yAxisTop == "High Engagement")
        #expect(diagram.quadrant1 == "We should expand")
        #expect(diagram.quadrant2 == "Need to promote")
        #expect(diagram.quadrant3 == "Re-evaluate")
        #expect(diagram.quadrant4 == "May be improved")
        #expect(diagram.points.count == 6)
        #expect(diagram.points[0].name == "Campaign A")
        #expect(diagram.points[0].x == 0.3)
        #expect(diagram.points[0].y == 0.6)
    }

    @Test func xAxisLeftOnlyAndYAxisBottomOnly() {
        let diagram = MermaidQuadrantParser.parse(lines: [
            "quadrantChart",
            "    x-axis Reach",
            "    y-axis Engagement",
        ])
        #expect(diagram.xAxisLeft == "Reach")
        #expect(diagram.xAxisRight == nil)
        #expect(diagram.yAxisBottom == "Engagement")
        #expect(diagram.yAxisTop == nil)
    }

    @Test func malformedDoesNotCrash() {
        _ = MermaidParser().parse("quadrantChart\n    Campaign A: [nope]")
        _ = MermaidQuadrantParser.parse(lines: ["quadrantChart", "    x-axis"])
        _ = MermaidQuadrantParser.parse(lines: ["quadrantChart", "    Point: [2, 2]"])
    }
}
