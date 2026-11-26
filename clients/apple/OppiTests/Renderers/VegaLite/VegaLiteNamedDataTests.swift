import Foundation
import Testing
@testable import Oppi

/// Named inline data: a ` ```csv id=NAME ` fence in the same message is what a block reads with
/// `"data": {"name": "NAME"}`, and the reason it cannot is the string `scripts/vega-lite/check-view.ts` prints.
@Suite("Vega-Lite named data")
struct VegaLiteNamedDataTests {
    private static let laps = """
    lap,pace,hr
    1,4.9,122
    2,4.7,131
    3,5.1,118
    """

    private static let bars = #"""
    {"title": "Mile splits", "data": {"name": "laps"}, "mark": "bar",
     "encoding": {"x": {"field": "lap", "type": "ordinal"},
                  "y": {"field": "pace", "type": "quantitative"}}}
    """#

    private func document(chart: String = VegaLiteNamedDataTests.bars, fence: String? = VegaLiteNamedDataTests.csvFence) -> String {
        [fence, "```vega-lite\n\(chart)\n```"].compactMap { $0 }.joined(separator: "\n\n")
    }

    private static let csvFence = "```csv id=laps\n" + laps + "\n```"

    private func failure(_ spec: VegaLiteSpec, named: VegaLiteNamedData) -> VegaLiteFailure? {
        do {
            _ = try VegaLiteChart.prepare(spec, files: [:], named: named, deadline: VegaLiteDeadline())
            return nil
        } catch {
            return error
        }
    }

    // MARK: Reading the fences

    @Test func aCsvFenceIsTheDocumentsNamedData() {
        let named = VegaLiteChartLoader.namedData(in: document())
        #expect(named.sources.keys.sorted() == ["laps"])
        #expect(named["laps"]?.language == "csv")
        #expect(named["laps"]?.text == Self.laps)
    }

    @Test func theFenceMayFollowOrPrecedeTheChart() throws {
        // Resolution is document-scoped and order-independent.
        for text in [document(), document(chart: Self.bars, fence: nil) + "\n\n" + Self.csvFence] {
            let named = VegaLiteChartLoader.namedData(in: text)
            let chart = try VegaLiteChart.prepare(try VegaLiteSpec.parse(Self.bars), files: [:], named: named, deadline: VegaLiteDeadline())
            #expect(chart.layers.count == 1)
        }
    }

    @Test func aTsvFenceParsesAsTabSeparated() throws {
        let named = VegaLiteChartLoader.namedData(in: document(fence: "```tsv id=laps\nlap\tpace\n1\t4.9\n2\t4.7\n```"))
        let chart = try VegaLiteChart.prepare(try VegaLiteSpec.parse(Self.bars), files: [:], named: named, deadline: VegaLiteDeadline())
        // Values are typed from how the spec encodes them, exactly as `data.url` CSV is.
        let table = try #require(chart.layers.first?.table)
        let row = try #require(table.rows.first)
        // `pace` is quantitative, so it parses as a number; `lap` is an ordinal category and stays text.
        #expect(table.value(row, "lap") == .string("1"))
        #expect(table.value(row, "pace") == .number(4.9))
    }

    @Test func fencesThatAreNotData() {
        let cases = [
            "an unclosed fence": "```csv id=laps\nlap,pace\n1,4.9",
            "a fence indented into a list": "- step\n\n    ```csv id=laps\n    lap,pace\n    1,4.9\n    ```",
            "a fence with no id": document(fence: "```csv\n\(Self.laps)\n```"),
            "a language that is not data": document(fence: "```json id=laps\n\(Self.laps)\n```"),
        ]
        for (name, text) in cases {
            #expect(VegaLiteChartLoader.namedData(in: text).isEmpty, "\(name)")
        }
    }

    @Test func aDuplicateNameIsAmbiguous() {
        let named = VegaLiteChartLoader.namedData(in: document(fence: Self.csvFence + "\n\n" + Self.csvFence))
        #expect(named.duplicates == ["laps"])
    }

    // MARK: Drawing and falling back

    @Test func aNamedBlockDrawsTheFencesRows() throws {
        let named = VegaLiteChartLoader.namedData(in: document())
        let chart = try VegaLiteChart.prepare(try VegaLiteSpec.parse(Self.bars), files: [:], named: named, deadline: VegaLiteDeadline())
        #expect(chart.title == "Mile splits")
        #expect(chart.layers.first?.table.count == 3)
    }

    @Test func aMissingNameSaysSo() throws {
        let spec = try VegaLiteSpec.parse(Self.bars)
        let named = VegaLiteChartLoader.namedData(in: document(fence: nil))
        #expect(failure(spec, named: named) == .invalid("no data named laps in this message"))
        #expect(failure(spec, named: named)?.reason == VegaLiteReason.namedDataMissing.text(["name": "laps"]))
    }

    @Test func aDuplicateNameSaysSo() throws {
        let spec = try VegaLiteSpec.parse(Self.bars)
        let named = VegaLiteChartLoader.namedData(in: document(fence: Self.csvFence + "\n\n" + Self.csvFence))
        #expect(failure(spec, named: named) == .invalid("two `laps` data blocks in this message"))
    }

    @Test func aNamedNameThatIsNotTextIsInvalid() {
        #expect(throws: VegaLiteSpec.Issue.invalid("data `name` must be text")) {
            try VegaLiteSpec.parse(#"{"data": {"name": 3}, "mark": "bar"}"#)
        }
    }

    // MARK: The loader

    @Test @MainActor func theLoaderResolvesNamedDataForTheBlock() async {
        let named = VegaLiteChartLoader.namedData(in: document())
        let source = VegaLiteChartLoader.Source(resourceAccess: .empty, sourceDirectory: nil, namedData: named)
        let outcome = await VegaLiteChartLoader.load(code: Self.bars, source: source)
        guard case .chart(let document) = outcome else {
            Issue.record("Expected a chart, got \(outcome)")
            return
        }
        #expect(document.drawing.chart?.layers.first?.table.count == 3)
    }

    @Test @MainActor func theLoaderShowsTheCardWhenTheNameIsMissing() async {
        let source = VegaLiteChartLoader.Source(resourceAccess: .empty, sourceDirectory: nil)
        let outcome = await VegaLiteChartLoader.load(code: Self.bars, source: source)
        guard case .fallback(let fallback) = outcome else {
            Issue.record("Expected a fallback card, got \(outcome)")
            return
        }
        #expect(fallback.failure.reason == "no data named laps in this message")
    }

    @Test @MainActor func theCacheKeyFollowsTheNamedData() async {
        let three = VegaLiteChartLoader.namedData(in: document())
        let two = VegaLiteChartLoader.namedData(in: document(fence: "```csv id=laps\nlap,pace\n1,4.9\n2,4.7\n```"))
        let first = VegaLiteChartLoader.Source(resourceAccess: .empty, sourceDirectory: nil, namedData: three)
        let second = VegaLiteChartLoader.Source(resourceAccess: .empty, sourceDirectory: nil, namedData: two)
        _ = await VegaLiteChartLoader.load(code: Self.bars, source: first)
        // The same spec against different data must not reuse the first chart.
        let cached = VegaLiteChartLoader.cached(code: Self.bars, source: second)
        #expect(cached == nil)
    }

    // MARK: The reasons the checker prints too

    @Test func theDataReasonsAreTheSharedTemplates() throws {
        #expect(throws: VegaLiteSpec.Issue.outside(VegaLiteReason.notLocalFile.text(["url": "https://example.com/laps.csv"]))) {
            try VegaLiteSpec.parse(#"{"data": {"url": "https://example.com/laps.csv"}, "mark": "bar"}"#)
        }
        #expect(throws: VegaLiteSpec.Issue.invalid(VegaLiteReason.dataNeedsSource.text())) {
            try VegaLiteSpec.parse(#"{"data": {}, "mark": "bar"}"#)
        }
        #expect(throws: VegaLiteSpec.Issue.invalid(VegaLiteReason.invalidJSON.text())) {
            try VegaLiteSpec.parse("{not json")
        }
    }

    @Test func aFileItCannotReadSaysTheSharedReason() throws {
        let spec = try VegaLiteSpec.parse(#"{"data": {"url": "laps.csv"}, "mark": "bar"}"#)
        do {
            _ = try VegaLiteChart.prepare(spec, files: [:], deadline: VegaLiteDeadline())
            Issue.record("Expected a fallback")
        } catch {
            #expect(error == .unavailable(VegaLiteReason.fileUnreadable.text(["file": "laps.csv"])))
        }
    }

    @Test func aFileOverItsCapSaysTheSharedReason() throws {
        let bytes = Data(String(repeating: "a,b\n", count: VegaLiteBudget.csvBytes / 4 + 1).utf8)
        do {
            _ = try VegaLiteTable.load(bytes: bytes, path: "laps.csv", format: .init(), parse: [:], deadline: VegaLiteDeadline())
            Issue.record("Expected a fallback")
        } catch {
            #expect(error == .tooLarge(VegaLiteReason.fileTooLarge.text([
                "file": "laps.csv",
                "size": VegaLiteBudget.describeBytes(bytes.count),
                "cap": VegaLiteBudget.describeBytes(VegaLiteBudget.csvBytes),
                "type": "CSV",
            ])))
        }
    }

    @Test func aFileOverItsRowCapSaysTheSharedReason() throws {
        let text = "lap,pace\n" + String(repeating: "1,4.9\n", count: VegaLiteBudget.parsedRows + 2)
        do {
            _ = try VegaLiteTable.load(bytes: Data(text.utf8), path: "laps.csv", format: .init(), parse: [:], deadline: VegaLiteDeadline())
            Issue.record("Expected a fallback")
        } catch {
            // It stops at the first row over the cap, and says which one that was.
            #expect(error == .tooLarge(VegaLiteReason.fileTooManyRows.text([
                "file": "laps.csv",
                "rows": VegaLiteReason.rows(VegaLiteBudget.parsedRows + 1),
                "cap": VegaLiteReason.rows(VegaLiteBudget.parsedRows),
            ])))
        }
    }
}
