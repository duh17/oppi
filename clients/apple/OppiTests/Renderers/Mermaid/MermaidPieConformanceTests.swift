import Testing
@testable import Oppi

// SPEC: https://mermaid.js.org/syntax/pie.html (tagged v11.17.0)
//
// Tests call the dedicated parser directly. A pie draws as Vega-Lite
// (`VegaLiteMermaidChartTests` covers its translation).
//
// COVERAGE:
// [x] pie keyword + dataset
// [x] showData flag (on pie line and as own line)
// [x] title (quoted, unquoted, and on the pie header line)
// [x] official `pie title Pets adopted by volunteers` example
// [x] quoted labels containing colons
// [x] slice order preserved (declaration order)
// [x] values parsed and summed
// [x] huge showData values format without Int overflow
// [x] non-positive values skipped without crashing
// [x] non-numeric values skipped without crashing

@Suite("Pie Conformance — Mermaid v11.17.0")
struct MermaidPieConformanceTests {

    /// Official v11.17 example from the pie syntax page.
    private static let officialPetsLines = [
        "pie title Pets adopted by volunteers",
        "    \"Dogs\" : 386",
        "    \"Cats\" : 85",
        "    \"Rats\" : 15",
    ]

    // MARK: - Parser

    /// SPEC: basic `pie` with quoted labels and positive values.
    @Test func basicPie() {
        let diagram = MermaidPieParser.parse(lines: [
            "pie",
            "\"Dogs\" : 50",
            "\"Cats\" : 30",
            "\"Birds\" : 20",
        ])
        #expect(diagram.title == nil)
        #expect(diagram.showData == false)
        #expect(diagram.slices.count == 3)
        #expect(diagram.slices[0] == PieSlice(label: "Dogs", value: 50))
        #expect(diagram.slices[1] == PieSlice(label: "Cats", value: 30))
        #expect(diagram.slices[2] == PieSlice(label: "Birds", value: 20))
    }

    /// SPEC: `pie showData` renders the actual data values after the legend text.
    @Test func showDataOnHeaderLine() {
        let diagram = MermaidPieParser.parse(lines: [
            "pie showData",
            "\"A\" : 1",
            "\"B\" : 2",
        ])
        #expect(diagram.showData == true)
        #expect(diagram.slices.count == 2)
    }

    /// A bare `showData` line in the body is also accepted.
    @Test func showDataAsOwnLine() {
        let diagram = MermaidPieParser.parse(lines: [
            "pie",
            "showData",
            "\"A\" : 1",
        ])
        #expect(diagram.showData == true)
    }

    /// SPEC: optional `title` followed by its value.
    @Test func titleUnquoted() {
        let diagram = MermaidPieParser.parse(lines: [
            "pie",
            "title Pets in a household",
            "\"Dogs\" : 50",
        ])
        #expect(diagram.title == "Pets in a household")
        #expect(diagram.slices.count == 1)
    }

    /// `title` value may be quoted.
    @Test func titleQuoted() {
        let diagram = MermaidPieParser.parse(lines: [
            "pie",
            "title \"Pets\"",
            "\"Dogs\" : 1",
        ])
        #expect(diagram.title == "Pets")
    }

    /// SPEC official example: `pie title Pets adopted by volunteers`.
    @Test func officialExampleKeepsTitleOnHeaderLine() {
        let diagram = MermaidPieParser.parse(lines: Self.officialPetsLines)
        #expect(diagram.title == "Pets adopted by volunteers")
        #expect(diagram.showData == false)
        #expect(diagram.slices.map(\.label) == ["Dogs", "Cats", "Rats"])
        #expect(diagram.slices.map(\.value) == [386, 85, 15])
    }

    /// SPEC: `pie showData title ...` on one line keeps both the flag and title.
    @Test func showDataAndTitleOnOneLine() {
        let diagram = MermaidPieParser.parse(lines: [
            "pie showData title Pets adopted by volunteers",
            "\"Dogs\" : 386",
            "\"Cats\" : 85",
            "\"Rats\" : 15",
        ])
        #expect(diagram.showData == true)
        #expect(diagram.title == "Pets adopted by volunteers")
        #expect(diagram.slices.count == 3)
    }

    /// Quoted labels may contain colons. Split after the closing quote.
    @Test func quotedLabelContainingColon() {
        let diagram = MermaidPieParser.parse(lines: [
            "pie",
            "\"HTTP: 5xx\" : 10",
            "\"HTTP: 4xx\" : 20",
        ])
        #expect(diagram.slices.count == 2)
        #expect(diagram.slices[0] == PieSlice(label: "HTTP: 5xx", value: 10))
        #expect(diagram.slices[1] == PieSlice(label: "HTTP: 4xx", value: 20))
    }

    /// SPEC: slice order is declaration order (Mermaid draws clockwise in label order).
    @Test func sliceOrderPreserved() {
        let diagram = MermaidPieParser.parse(lines: [
            "pie",
            "\"First\" : 10",
            "\"Second\" : 20",
            "\"Third\" : 30",
            "\"Fourth\" : 40",
        ])
        let labels = diagram.slices.map(\.label)
        #expect(labels == ["First", "Second", "Third", "Fourth"])
        let values = diagram.slices.map(\.value)
        #expect(values == [10, 20, 30, 40])
    }

    /// SPEC: values support up to two decimal places.
    @Test func decimalValues() {
        let diagram = MermaidPieParser.parse(lines: [
            "pie",
            "\"A\" : 12.5",
            "\"B\" : 0.25",
            "\"C\" : 87.25",
        ])
        #expect(diagram.slices.map(\.value) == [12.5, 0.25, 87.25])
    }

    /// Finite values above Int.max stay parseable. Formatting must not
    /// trap on `Int(rounded)`.
    @Test func hugePositiveValueParsesAndFormats() {
        let raw = "100000000000000000000"
        let diagram = MermaidPieParser.parse(lines: [
            "pie showData",
            "\"Huge\" : \(raw)",
        ])
        #expect(diagram.slices.count == 1)
        #expect(diagram.slices[0].label == "Huge")
        #expect(diagram.slices[0].value.isFinite)
        #expect(diagram.slices[0].value > Double(Int.max))
        #expect(MermaidTextUtils.formatDataValue(diagram.slices[0].value) == raw)
        #expect(MermaidTextUtils.formatDataValue(12.5) == "12.5")
        #expect(MermaidTextUtils.formatDataValue(15) == "15")
    }

    /// SPEC: pie values must be positive numbers greater than zero.
    /// Negative values are not allowed and would error upstream. We skip
    /// them without crashing.
    @Test func nonPositiveValuesSkipped() {
        let diagram = MermaidPieParser.parse(lines: [
            "pie",
            "\"A\" : 10",
            "\"B\" : 0",
            "\"C\" : -5",
            "\"D\" : 20",
        ])
        #expect(diagram.slices.count == 2)
        #expect(diagram.slices[0].label == "A")
        #expect(diagram.slices[1].label == "D")
    }

    /// Non-numeric values are skipped without crashing.
    @Test func nonNumericValuesSkipped() {
        let diagram = MermaidPieParser.parse(lines: [
            "pie",
            "\"A\" : 10",
            "\"B\" : not-a-number",
            "\"C\" : 20",
        ])
        #expect(diagram.slices.count == 2)
        #expect(diagram.slices.map(\.label) == ["A", "C"])
    }

    /// `%%` comments and blank lines are ignored.
    @Test func commentsAndBlanksIgnored() {
        let diagram = MermaidPieParser.parse(lines: [
            "%% a comment",
            "",
            "pie",
            "%% another comment",
            "\"A\" : 1",
            "",
            "\"B\" : 2",
        ])
        #expect(diagram.slices.count == 2)
        #expect(diagram.slices.map(\.label) == ["A", "B"])
    }

    /// Empty body yields an empty diagram, not a crash.
    @Test func emptyBody() {
        let diagram = MermaidPieParser.parse(lines: ["pie"])
        #expect(diagram.slices.isEmpty)
        #expect(diagram.showData == false)
        #expect(diagram.title == nil)
    }
}
