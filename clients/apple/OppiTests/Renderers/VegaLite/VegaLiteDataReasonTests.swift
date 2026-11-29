import Foundation
import Testing
@testable import Oppi

/// The reasons a chart's card gives about its data are the strings
/// `oppi render` (`server/src/view-check/check-view.ts`) prints (`protocol/vega-lite-subset.json`).
@Suite("Vega-Lite data reasons")
struct VegaLiteDataReasonTests {
    @Test func theDataReasonsAreTheSharedTemplates() throws {
        #expect(throws: VegaLiteSpec.Issue.outside(VegaLiteReason.notLocalFile.text(["url": "https://example.com/laps.csv"]))) {
            try VegaLiteSpec.parse(#"{"data": {"url": "https://example.com/laps.csv"}, "mark": "bar"}"#)
        }
        #expect(throws: VegaLiteSpec.Issue.invalid(VegaLiteReason.dataNeedsSource.text())) {
            try VegaLiteSpec.parse(#"{"data": {}, "mark": "bar"}"#)
        }
        // A spec that names its data reads nothing: the data is a file or inline values.
        #expect(throws: VegaLiteSpec.Issue.invalid(VegaLiteReason.dataNeedsSource.text())) {
            try VegaLiteSpec.parse(#"{"data": {"name": "laps"}, "mark": "bar"}"#)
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
