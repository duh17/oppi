import Testing
@testable import Oppi

// SPEC: https://mermaid.js.org/syntax/xyChart.html
//
// Tests call the dedicated parser and the shared dispatcher. An XY chart
// draws as Vega-Lite (`VegaLiteMermaidChartTests`).
//
// COVERAGE:
// [x] xychart and xychart-beta type detection
// [x] title (quoted, unquoted with spaces / parentheses)
// [x] categorical x-axis
// [x] numeric y-axis title + min --> max
// [x] unnamed bar + line
// [x] named series + legend only for named series
// [x] official simplest line example
// [x] decimal / signed / leading-dot numbers
// [x] comments and blank lines
// [x] three session plots parse
//
// DEFERRED:
// [ ] YAML theme/config
// [ ] bar data labels
// [ ] line per-point text labels
// [ ] accTitle / accDescr

@Suite("XY Chart Conformance — Mermaid xychart")
struct MermaidXYChartConformanceTests {

    private static let issuesRemaining = """
        xychart-beta
            title Oracle issues remaining (crash counted as 10)
            x-axis [B, 1, 2, 3, 4, 5, 6, 7, 8]
            y-axis "issues" 0 --> 10
            bar [10, 9, 9, 9, 6, 1, 0, 0, 0]
            line [10, 9, 9, 9, 6, 1, 0, 0, 0]
        """

    private static let testTime = """
        xychart-beta
            title Actual test time when it finished (ms, log-ish)
            x-axis [B, 1, 2, 3, 4, 5, 6, 7, 8]
            y-axis "test ms" 0 --> 800
            bar [56000, 253, 360, 273, 325, 559, 538, 550, 550]
        """

    private static let fullLayout = """
        xychart-beta
            title Official full_layout_ms (measure.sh wall clock)
            x-axis [B, 1, 2, 3, 4, 5, 6, 7, 8]
            y-axis "ms" 0 --> 120000
            bar [120000, 120000, 120000, 120000, 120000, 120000, 19044, 19000, 19433]
        """

    // MARK: - Type detection

    @Test func detectsXYChartKeyword() {
        let result = MermaidParser().parse("xychart\n    line [1, 2, 3]")
        guard case .xyChart(let diagram) = result else {
            Issue.record("Expected xyChart, got \(result)")
            return
        }
        #expect(diagram.series.count == 1)
        #expect(diagram.series[0].kind == .line)
    }

    @Test func detectsXYChartBetaKeyword() {
        let result = MermaidParser().parse(Self.issuesRemaining)
        guard case .xyChart = result else {
            Issue.record("Expected xyChart for xychart-beta, got \(result)")
            return
        }
    }

    // MARK: - Parser

    @Test func officialSimplestLineExample() {
        let diagram = MermaidXYChartParser.parse(lines: [
            "xychart",
            "    line [+1.3, .6, 2.4, -.34]",
        ])
        #expect(diagram.title == nil)
        #expect(diagram.series.count == 1)
        #expect(diagram.series[0].kind == .line)
        #expect(diagram.series[0].name == nil)
        #expect(diagram.series[0].values == [1.3, 0.6, 2.4, -0.34])
    }

    @Test func unquotedTitleKeepsSpacesAndParentheses() {
        let diagram = MermaidXYChartParser.parse(lines: Self.issuesRemaining.components(separatedBy: "\n"))
        #expect(diagram.title == "Oracle issues remaining (crash counted as 10)")
    }

    @Test func quotedTitle() {
        let diagram = MermaidXYChartParser.parse(lines: [
            "xychart",
            "    title \"This is a simple example\"",
            "    line [1, 2]",
        ])
        #expect(diagram.title == "This is a simple example")
    }

    @Test func categoricalXAxisWithoutTitle() {
        let diagram = MermaidXYChartParser.parse(lines: Self.issuesRemaining.components(separatedBy: "\n"))
        guard case .categorical(let title, let categories) = diagram.xAxis else {
            Issue.record("Expected categorical x-axis")
            return
        }
        #expect(title == nil)
        #expect(categories == ["B", "1", "2", "3", "4", "5", "6", "7", "8"])
    }

    @Test func categoricalXAxisWithQuotedTitleAndSpacedCategory() {
        let diagram = MermaidXYChartParser.parse(lines: [
            "xychart",
            #"    x-axis "title with space" [cat1, "cat2 with space", cat3]"#,
            "    bar [1, 2, 3]",
        ])
        guard case .categorical(let title, let categories) = diagram.xAxis else {
            Issue.record("Expected categorical x-axis")
            return
        }
        #expect(title == "title with space")
        #expect(categories == ["cat1", "cat2 with space", "cat3"])
    }

    @Test func numericYAxisQuotedTitleAndRange() {
        let diagram = MermaidXYChartParser.parse(lines: Self.issuesRemaining.components(separatedBy: "\n"))
        #expect(diagram.yAxis.title == "issues")
        #expect(diagram.yAxis.min == 0)
        #expect(diagram.yAxis.max == 10)
    }

    @Test func unnamedBarAndLinePreserveOrder() {
        let diagram = MermaidXYChartParser.parse(lines: Self.issuesRemaining.components(separatedBy: "\n"))
        #expect(diagram.series.count == 2)
        #expect(diagram.series[0].kind == .bar)
        #expect(diagram.series[0].name == nil)
        #expect(diagram.series[0].values == [10, 9, 9, 9, 6, 1, 0, 0, 0])
        #expect(diagram.series[1].kind == .line)
        #expect(diagram.series[1].name == nil)
        #expect(diagram.series[1].values == [10, 9, 9, 9, 6, 1, 0, 0, 0])
    }

    @Test func namedSeriesAreCaptured() {
        let diagram = MermaidXYChartParser.parse(lines: [
            "xychart",
            "    x-axis [A, B]",
            #"    bar "Revenue" [10, 20]"#,
            #"    line "Forecast" [12, 18]"#,
        ])
        #expect(diagram.series.map(\.name) == ["Revenue", "Forecast"])
        #expect(diagram.series.map(\.kind) == [.bar, .line])
    }

    @Test func parsesHorizontalAndVerticalHeaderOrientation() {
        let horizontal = MermaidXYChartParser.parse(lines: [
            "xychart horizontal",
            "    x-axis [A, B, C]",
            "    bar [1, 2, 3]",
        ])
        let betaHorizontal = MermaidXYChartParser.parse(lines: [
            "xychart-beta horizontal",
            "    x-axis [A, B]",
            "    line [4, 5]",
        ])
        let vertical = MermaidXYChartParser.parse(lines: [
            "xychart vertical",
            "    bar [1, 2]",
        ])
        let implicit = MermaidXYChartParser.parse(lines: [
            "xychart",
            "    bar [1, 2]",
        ])
        #expect(horizontal.orientation == .horizontal)
        #expect(betaHorizontal.orientation == .horizontal)
        #expect(vertical.orientation == .vertical)
        #expect(implicit.orientation == .vertical)
        #expect(horizontal.series.first?.values == [1, 2, 3])
    }

    @Test func sharedParserKeepsHorizontalOnXYChartBetaHeader() {
        let result = MermaidParser().parse("""
        xychart-beta horizontal
            x-axis [A, B, C]
            y-axis "n" 0 --> 10
            bar [1, 2, 3]
        """)
        guard case .xyChart(let diagram) = result else {
            Issue.record("Expected xyChart, got \(result)")
            return
        }
        #expect(diagram.orientation == .horizontal)
        #expect(diagram.series.first?.values == [1, 2, 3])
    }

    /// Official orientation tokens are only `horizontal` / `vertical` on
    /// the header line. Leftovers must not silently render vertical.
    @Test func leftoverXYOrientationFailsVisibly() {
        let diagonal = MermaidXYChartParser.parse(lines: [
            "xychart diagonal",
            "    x-axis [A, B]",
            "    bar [1, 2]",
        ])
        let extra = MermaidXYChartParser.parse(lines: [
            "xychart-beta horizontal sideways",
            "    bar [1, 2, 3]",
        ])
        #expect(diagonal.orientation == .unsupported("diagonal"))
        guard case .unsupported(let leftover) = extra.orientation else {
            Issue.record("Expected unsupported leftover after horizontal, got \(extra.orientation)")
            return
        }
        #expect(leftover.localizedCaseInsensitiveContains("sideways"))

    }

    @Test func commentsAndBlanksIgnored() {
        let diagram = MermaidXYChartParser.parse(lines: [
            "%% comment",
            "",
            "xychart-beta",
            "    %% another",
            "    title Demo",
            "",
            "    bar [1, 2]",
        ])
        #expect(diagram.title == "Demo")
        #expect(diagram.series.first?.values == [1, 2])
    }

    @Test func sessionPlotsParse() {
        let issues = MermaidParser().parse(Self.issuesRemaining)
        let time = MermaidParser().parse(Self.testTime)
        let layout = MermaidParser().parse(Self.fullLayout)
        guard case .xyChart(let issuesChart) = issues,
              case .xyChart(let timeChart) = time,
              case .xyChart(let layoutChart) = layout
        else {
            Issue.record("Expected all three session plots to parse as xyChart")
            return
        }
        #expect(issuesChart.series.count == 2)
        #expect(timeChart.series.first?.values.first == 56_000)
        #expect(layoutChart.yAxis.max == 120_000)
        #expect(timeChart.yAxis.title == "test ms")
        #expect(layoutChart.title == "Official full_layout_ms (measure.sh wall clock)")
    }
}
