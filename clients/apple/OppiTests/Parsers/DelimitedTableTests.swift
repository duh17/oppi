import Foundation
import Testing
@testable import Oppi

@Suite("Delimited table parser")
struct DelimitedTableTests {
    @Test func csvSplitsOnCommasAndUsesFirstRowAsHeaders() {
        let table = DelimitedTable.parse(
            "name,watts,seconds\nEasy,150,1800\nThreshold,250,1200\n",
            separator: ","
        )

        #expect(table.headers == ["name", "watts", "seconds"])
        #expect(table.rows == [
            ["Easy", "150", "1800"],
            ["Threshold", "250", "1200"],
        ])
        #expect(table.columnCount == 3)
        #expect(table.totalRowCount == 3)
        #expect(!table.truncatedRows)
        #expect(!table.truncatedColumns)
        #expect(!table.truncatedCells)
    }

    @Test func tsvSplitsOnTabsNotCommas() {
        let table = DelimitedTable.parse(
            "city\tlat,long\nSeattle\t47.6,-122.3\n",
            separator: "\t"
        )

        #expect(table.headers == ["city", "lat,long"])
        #expect(table.rows == [["Seattle", "47.6,-122.3"]])
    }

    @Test func quotedCommaStaysOneCell() {
        let table = DelimitedTable.parse(
            "name,note\n\"Doe, Alex\",\"hello, world\"\n",
            separator: ","
        )

        #expect(table.headers == ["name", "note"])
        #expect(table.rows == [["Doe, Alex", "hello, world"]])
    }

    @Test func doubledQuotesUnescapeInsideQuotedFields() {
        let table = DelimitedTable.parse(
            "title\n\"He said \"\"go\"\"\"\n",
            separator: ","
        )

        #expect(table.rows == [["He said \"go\""]])
    }

    @Test func quotedNewlineStaysOneCell() {
        let table = DelimitedTable.parse(
            "name,note\nAda,\"line 1\nline 2\"\n",
            separator: ","
        )

        #expect(table.rows == [["Ada", "line 1\nline 2"]])
        #expect(table.totalRowCount == 2)
    }

    @Test func crlfDoesNotCreateEmptyTrailingRow() {
        let table = DelimitedTable.parse("a,b\r\n1,2\r\n", separator: ",")

        #expect(table.headers == ["a", "b"])
        #expect(table.rows == [["1", "2"]])
        #expect(table.totalRowCount == 2)
    }

    @Test func emptyFieldsArePreserved() {
        let table = DelimitedTable.parse("a,b,c\n,2,\n", separator: ",")

        #expect(table.rows == [["", "2", ""]])
    }

    @Test func formulaTextStaysLiteral() {
        let table = DelimitedTable.parse(
            "value\n=SUM(A1:A2)\n=1+1\n",
            separator: ","
        )

        #expect(table.rows == [["=SUM(A1:A2)"], ["=1+1"]])
    }

    @Test func semicolonIsNotACsvSeparator() {
        let table = DelimitedTable.parse("a;b,c\n1;2,3\n", separator: ",")

        #expect(table.headers == ["a;b", "c"])
        #expect(table.rows == [["1;2", "3"]])
    }

    @Test func boundsTruncateRowsColumnsAndCells() {
        let limits = DelimitedTable.Limits(maxRows: 3, maxColumns: 2, maxCellCharacters: 4)
        let table = DelimitedTable.parse(
            "h1,h2,h3\none,two,three\nfour,five,six\nseven,eight,nine\n",
            separator: ",",
            limits: limits
        )

        #expect(table.headers == ["h1", "h2"])
        #expect(table.rows == [
            ["one", "two"],
            ["four", "five"],
        ])
        #expect(table.columnCount == 2)
        #expect(table.totalRowCount == 4)
        #expect(table.totalColumnCount == 3)
        #expect(table.truncatedRows)
        #expect(table.truncatedColumns)
        #expect(!table.truncatedCells)

        let clipped = DelimitedTable.parse(
            "name\nverylong\n",
            separator: ",",
            limits: limits
        )
        #expect(clipped.rows == [["very"]])
        #expect(clipped.truncatedCells)
    }

    @Test func utf8BomIsIgnoredForCells() {
        let table = DelimitedTable.parse("\u{FEFF}name,watts\nEasy,150\n", separator: ",")

        #expect(table.headers == ["name", "watts"])
        #expect(table.rows == [["Easy", "150"]])
    }

    // MARK: - Indexed large-table parser & filter

    static func makeSyntheticCSV(rows: Int, columns: Int = 20, separator: String = ",") -> String {
        let headers = (0 ..< columns).map { $0 == 0 ? "id" : "col_\($0)" }.joined(separator: separator)
        let regions = ["us-west-2", "us-east-1", "eu-west-1", "eu-central-1", "ap-northeast-1"]
        var lines: [String] = []
        lines.reserveCapacity(rows + 1)
        lines.append(headers)
        for i in 1 ... rows {
            var cells: [String] = []
            cells.reserveCapacity(columns)
            cells.append("ROW-\(String(format: "%05d", i))")
            if columns > 1 { cells.append(regions[(i - 1) % regions.count]) }
            for col in 2 ..< columns {
                cells.append("\((i * col) % 997)")
            }
            lines.append(cells.joined(separator: separator))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    @Test func indexedParserHandles20000RowsAnd20ColumnsWithoutTruncation() {
        let csv = Self.makeSyntheticCSV(rows: 20_000, columns: 20)
        let table = IndexedDelimitedTable.parse(csv, separator: ",", limits: .unlimited)

        #expect(table.columnCount == 20)
        #expect(table.bodyRowCount == 20_000)
        #expect(table.totalRowCount == 20_001)
        #expect(!table.truncatedRows)
        #expect(!table.truncatedColumns)
        #expect(!table.truncatedCells)
        #expect(table.headers.first == "id")
        #expect(table.headers.last == "col_19")

        let first = table.row(at: 0)
        #expect(first[0] == "ROW-00001")
        #expect(first[1] == "us-west-2")

        let middle = table.row(at: 10_000)
        #expect(middle[0] == "ROW-10001")
        #expect(middle[1] == "us-west-2")

        let last = table.row(at: 19_999)
        #expect(last[0] == "ROW-20000")
        #expect(last[1] == "ap-northeast-1")
    }

    @Test func indexedParserHandlesQuotedCommasDoubledQuotesNewlinesAndBom() {
        let csv = "\u{FEFF}name,note,tags\r\n\"Doe, Alex\",\"line 1\nline 2\",\"He said \"\"go\"\"\"\r\n,plain,\r\n"
        let table = IndexedDelimitedTable.parse(csv, separator: ",", limits: .unlimited)

        #expect(table.headers == ["name", "note", "tags"])
        #expect(table.bodyRowCount == 2)
        #expect(table.totalRowCount == 3)
        #expect(table.row(at: 0) == ["Doe, Alex", "line 1\nline 2", "He said \"go\""])
        #expect(table.row(at: 1) == ["", "plain", ""])
    }

    @Test func indexedParserHandlesLargeTSV() {
        let tsv = Self.makeSyntheticCSV(rows: 2_500, columns: 8, separator: "\t")
        let table = IndexedDelimitedTable.parse(tsv, separator: "\t", limits: .unlimited)

        #expect(table.bodyRowCount == 2_500)
        #expect(table.columnCount == 8)
        #expect(table.row(at: 2_499)[0] == "ROW-02500")
    }

    @Test func indexedFilterIsCaseInsensitiveAcrossCellsAndRespectsBoundaries() {
        let csv = """
        id,name,note
        1,"Doe, Alex","He said ""GO"" loudly"
        2,Café,Parisian espresso
        3,foo,bar
        4,Delta,Quiet
        """
        let table = IndexedDelimitedTable.parse(csv, separator: ",", limits: .unlimited)

        #expect(table.filterRows(matching: "doe, alex") == [0])
        #expect(table.filterRows(matching: "\"go\"") == [0])
        #expect(table.filterRows(matching: "CAFÉ") == [1])
        #expect(table.filterRows(matching: "quiet") == [3])
        // Must not match across the comma separating adjacent cells "foo" and "bar".
        #expect(table.filterRows(matching: "o,b")?.isEmpty == true)
        #expect(table.filterRows(matching: "") == [0, 1, 2, 3])
        #expect(table.filterRows(matching: "absent")?.isEmpty == true)
        #expect(table.filterRows(matching: "a", isCancelled: { true }) == nil)
    }

    @Test func indexedFilterOn20000RowCSVReturnsExactSubset() {
        let csv = Self.makeSyntheticCSV(rows: 20_000, columns: 20)
        let table = IndexedDelimitedTable.parse(csv, separator: ",", limits: .unlimited)

        // 5 regions cycled evenly across 20,000 rows => exactly 4,000 rows in eu-west-1.
        let matches = table.filterRows(matching: "EU-WEST-1")
        #expect(matches?.count == 4_000)
        #expect(matches?.first == 2)
        #expect(matches?.last == 19_997)
    }

    @Test func indexedParserHandlesEdgeCases() {
        let empty = IndexedDelimitedTable.parse("", separator: ",", limits: .unlimited)
        #expect(empty.headers.isEmpty)
        #expect(empty.bodyRowCount == 0)
        #expect(empty.displayedRowCount == 0)
        #expect(empty.columnCount == 0)

        let bomOnly = IndexedDelimitedTable.parse("\u{FEFF}", separator: ",", limits: .unlimited)
        #expect(bomOnly.headers.isEmpty)
        #expect(bomOnly.bodyRowCount == 0)
        #expect(bomOnly.displayedRowCount == 0)

        let headerOnly = IndexedDelimitedTable.parse("a,b,c\n", separator: ",", limits: .unlimited)
        #expect(headerOnly.headers == ["a", "b", "c"])
        #expect(headerOnly.bodyRowCount == 0)
        #expect(headerOnly.displayedRowCount == 1)

        let ragged = IndexedDelimitedTable.parse("a,b\n1\n2,3,4\n", separator: ",", limits: .unlimited)
        #expect(ragged.columnCount == 3)
        #expect(ragged.headers == ["a", "b", ""])
        #expect(ragged.row(at: 0) == ["1", "", ""])
        #expect(ragged.row(at: 1) == ["2", "3", "4"])

        let quotedCRLF = IndexedDelimitedTable.parse("a,b\r\n\"line1\r\nline2\",ok\r\n", separator: ",", limits: .unlimited)
        #expect(quotedCRLF.bodyRowCount == 1)
        #expect(quotedCRLF.row(at: 0) == ["line1\r\nline2", "ok"])

        let bareCR = IndexedDelimitedTable.parse("a,b\r1,2\r3,4\r", separator: ",", limits: .unlimited)
        #expect(bareCR.headers == ["a", "b"])
        #expect(bareCR.bodyRowCount == 2)
        #expect(bareCR.row(at: 0) == ["1", "2"])
        #expect(bareCR.row(at: 1) == ["3", "4"])

        let unclosed = IndexedDelimitedTable.parse("a,b\n1,\"unclosed", separator: ",", limits: .unlimited)
        #expect(unclosed.bodyRowCount == 1)
        #expect(unclosed.row(at: 0) == ["1", "unclosed"])
    }

    @Test func indexedSingleColumnDecodeMatchesFullRowDecode() {
        let csv = "id,name,quote,tail\n1,\"Doe, Alex\",\"He said \"\"go\"\"\",last\n2,,plain,\n3,short\n"
        let table = IndexedDelimitedTable.parse(csv, separator: ",", limits: .unlimited)
        for rowIndex in 0 ..< table.bodyRowCount {
            let fullRow = table.row(at: rowIndex)
            for col in 0 ..< table.columnCount {
                #expect(table.cell(bodyRow: rowIndex, column: col) == fullRow[col])
            }
            #expect(table.cell(bodyRow: rowIndex, column: -1).isEmpty)
            #expect(table.cell(bodyRow: rowIndex, column: table.columnCount).isEmpty)
        }
    }

    @Test func indexedParserAndSortHonorCancellation() {
        let csv = Self.makeSyntheticCSV(rows: 3_000, columns: 4)
        #expect(IndexedDelimitedTable.parseIfNotCancelled(csv, separator: ",", isCancelled: { true }) == nil)

        var checks = 0
        let midCancelled = IndexedDelimitedTable.parseIfNotCancelled(csv, separator: ",") {
            checks += 1
            return checks >= 2
        }
        #expect(midCancelled == nil)

        let sort = TableSort(column: 0, direction: .ascending, kind: .text)
        #expect(sort.order(rowCount: 3_000, isCancelled: { true }, cell: { "r\($0)" }) == nil)
    }

    @Test func indexedFilterMatchesMaterializedForGermanEszett() {
        let csv = "city,street\nBerlin,Friedrichstraße\nMunich,Hauptstrasse\nParis,Rivoli\n"
        let indexed = IndexedDelimitedTable.parse(csv, separator: ",", limits: .unlimited)
        let materialized = DelimitedTable.parse(csv, separator: ",", limits: .unlimited)

        let indexedMatches = indexed.filterRows(matching: "ss")
        let materializedMatches = materialized.filterRows(matching: "ss")
        #expect(indexedMatches == materializedMatches)
        #expect(indexedMatches == [0, 1])
    }

    @Test func streamingCopyMatchesMaterializedAndHonorsCancellation() {
        let csv = "name,note\n\"\"\"quoted\"\"\",\"a|b\nc\"\nPlain,ok\n"
        let indexed = IndexedDelimitedTable.parse(csv, separator: ",", limits: .unlimited)
        let data = DelimitedTableData.indexed(indexed)

        for format in TableCopyFormat.allCases {
            #expect(data.streamCopyText(format, order: nil) == indexed.materializeAll().copyText(format))
            #expect(data.streamCopyText(format, order: [1, 0]) == indexed.materialize(order: [1, 0]).copyText(format))
            #expect(data.streamCopyText(format, order: nil, isCancelled: { true }) == nil)
        }
    }
}

@Suite("Delimited table viewer plan")
struct DelimitedTableViewerPlanTests {
    @Test func csvAndTsvOpenATablePlanInsteadOfPlainText() throws {
        let csv = "name,watts\nEasy,150\n"
        let tsv = "name\twatts\nEasy\t150\n"

        let csvPlan = DelimitedTableViewerPlan.parsing(csv, as: .csv)
        let tsvPlan = DelimitedTableViewerPlan.parsing(tsv, as: .tsv)

        #expect(csvPlan.format == .csv)
        #expect(tsvPlan.format == .tsv)
        #expect(csvPlan.table.headers == ["name", "watts"])
        #expect(tsvPlan.table.rows == [["Easy", "150"]])
        #expect(FileKind.detect(from: "rides.csv") == .csv)
        #expect(FileKind.detect(from: "rides.tsv") == .tsv)
        #expect(FileKind.detect(from: "rides.csv") != .plain)
        #expect(FileKind.detect(from: "notes.txt") == .plain)
        #expect(TableContentRenderer.renders(.csv) && TableContentRenderer.renders(.tsv))
        #expect(ContentFormat(path: "notes.txt").id == nil)
        #expect(ContentFormat(path: "sheet.xlsx").id == nil)
    }

    @Test func sourceModeKeepsOriginalBytesIncludingBomAndTrailingNewline() throws {
        let original = "\u{FEFF}name,note\n\"a,b\",\n"
        let plan = DelimitedTableViewerPlan.parsing(original, as: .csv)

        #expect(plan.source == original)
        #expect(plan.source != plan.table.headers.joined(separator: ","))
        #expect(plan.table.headers == ["name", "note"])
        #expect(plan.table.rows == [["a,b", ""]])
    }

    @Test func fullScreenContentRoutesCsvAndTsvToTheTableViewer() {
        let csv = FullScreenCodeContent.fromText("a,b\n1,2\n", filePath: "export.csv")
        let tsv = FullScreenCodeContent.fromText("a\tb\n1\t2\n", filePath: "export.tsv")
        let txt = FullScreenCodeContent.fromText("hello\n", filePath: "notes.txt")

        guard case .document(let csvTable) = csv, csvTable.format == .csv else {
            Issue.record("CSV still has no table plan, got \(csv)")
            return
        }
        guard case .document(let tsvTable) = tsv, tsvTable.format == .tsv else {
            Issue.record("TSV still has no table plan, got \(tsv)")
            return
        }

        #expect(csvTable.text == "a,b\n1,2\n")
        #expect(csvTable.filePath == "export.csv")
        #expect(tsvTable.text == "a\tb\n1\t2\n")
        #expect(tsvTable.filePath == "export.tsv")
        guard case .plainText = txt else {
            Issue.record("Plain text should stay a source viewer, got \(txt)")
            return
        }
    }
}
