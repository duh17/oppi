import Foundation

/// Bounded read-only CSV/TSV table. Source bytes stay on the viewer plan.
struct DelimitedTable: Equatable, Sendable {
    struct Limits: Equatable, Sendable {
        static let display = Limits(maxRows: 500, maxColumns: 32, maxCellCharacters: 256)

        let maxRows: Int
        let maxColumns: Int
        let maxCellCharacters: Int
    }

    let headers: [String]
    let rows: [[String]]
    let columnCount: Int
    let totalRowCount: Int
    let totalColumnCount: Int
    let truncatedRows: Bool
    let truncatedColumns: Bool
    let truncatedCells: Bool

    var displayedRowCount: Int {
        if headers.isEmpty && rows.isEmpty { return 0 }
        return 1 + rows.count
    }

    /// The same table with its rows in `order`, a permutation of the row indices:
    /// what a grid sorted by a column copies and opens. An order that is no
    /// permutation answers the table as it is.
    func reordered(_ order: [Int]) -> DelimitedTable {
        guard order.count == rows.count, order.allSatisfy({ rows.indices.contains($0) }) else { return self }
        return DelimitedTable(
            headers: headers,
            rows: order.map { rows[$0] },
            columnCount: columnCount,
            totalRowCount: totalRowCount,
            totalColumnCount: totalColumnCount,
            truncatedRows: truncatedRows,
            truncatedColumns: truncatedColumns,
            truncatedCells: truncatedCells
        )
    }

    static func parse(
        _ text: String,
        separator: Character,
        limits: Limits = .display
    ) -> DelimitedTable {
        var working = text
        if working.first == "\u{FEFF}" {
            working.removeFirst()
        }

        var stored: [[String]] = []
        var currentRow: [String] = []
        var currentField = ""
        var inQuotes = false
        var atStartOfRecord = true
        var truncatedRows = false
        var truncatedCells = false
        var totalRowCount = 0
        var totalColumnCount = 0
        var index = working.startIndex

        func pushField() {
            currentRow.append(currentField)
            currentField.removeAll(keepingCapacity: true)
        }

        func pushRow() {
            totalRowCount += 1
            totalColumnCount = max(totalColumnCount, currentRow.count)
            if stored.count < limits.maxRows {
                stored.append(currentRow)
            } else {
                truncatedRows = true
            }
            currentRow.removeAll(keepingCapacity: true)
            atStartOfRecord = true
        }

        while index < working.endIndex {
            let character = working[index]
            let next = working.index(after: index)

            if inQuotes {
                if character == "\"" {
                    if next < working.endIndex, working[next] == "\"" {
                        currentField.append("\"")
                        index = working.index(after: next)
                        continue
                    }
                    inQuotes = false
                    index = next
                    continue
                }
                currentField.append(character)
                index = next
                continue
            }

            if character == "\"", currentField.isEmpty {
                inQuotes = true
                atStartOfRecord = false
                index = next
                continue
            }

            if character == separator {
                pushField()
                atStartOfRecord = false
                index = next
                continue
            }

            if character == "\n" || character == "\r" || character == "\r\n" {
                if atStartOfRecord && currentRow.isEmpty && currentField.isEmpty {
                    index = next
                    continue
                }
                pushField()
                pushRow()
                index = next
                continue
            }

            currentField.append(character)
            atStartOfRecord = false
            index = next
        }

        if inQuotes || !atStartOfRecord || !currentRow.isEmpty {
            pushField()
            pushRow()
        }

        let truncatedColumns = totalColumnCount > limits.maxColumns
        let columnCount = min(totalColumnCount, limits.maxColumns)

        func clipRow(_ row: [String]) -> [String] {
            var cells = Array(row.prefix(columnCount))
            if cells.count < columnCount {
                cells.append(contentsOf: repeatElement("", count: columnCount - cells.count))
            }
            return cells.map { cell in
                guard cell.count > limits.maxCellCharacters else { return cell }
                truncatedCells = true
                return String(cell.prefix(limits.maxCellCharacters))
            }
        }

        guard !stored.isEmpty else {
            return DelimitedTable(
                headers: [],
                rows: [],
                columnCount: 0,
                totalRowCount: 0,
                totalColumnCount: 0,
                truncatedRows: false,
                truncatedColumns: false,
                truncatedCells: truncatedCells
            )
        }

        let headers = clipRow(stored[0])
        let rows = stored.dropFirst().map(clipRow)
        return DelimitedTable(
            headers: headers,
            rows: rows,
            columnCount: columnCount,
            totalRowCount: totalRowCount,
            totalColumnCount: totalColumnCount,
            truncatedRows: truncatedRows,
            truncatedColumns: truncatedColumns,
            truncatedCells: truncatedCells
        )
    }
}

/// Routes a table format into the table/source document viewer without
/// rewriting bytes: the source as written, and the rows its adapter reads.
struct DelimitedTableViewerPlan: Equatable, Sendable {
    let format: FormatID
    let source: String
    let table: DelimitedTable

    var truncationSummary: String? {
        var parts: [String] = []
        if table.truncatedRows {
            parts.append("Showing \(table.displayedRowCount) of \(table.totalRowCount) rows")
        }
        if table.truncatedColumns {
            parts.append("\(table.columnCount) of \(table.totalColumnCount) columns")
        }
        if table.truncatedCells {
            parts.append("long cells clipped")
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    /// `text` read as `format` by its `TableFormatAdapter`. The caller knows
    /// the format from the document's row, and asks only for one a grid reads.
    static func parsing(_ text: String, as format: FormatID) -> DelimitedTableViewerPlan {
        guard let adapter = FormatAdapters.table(for: format) else {
            preconditionFailure("no grid reads \(format)")
        }
        return DelimitedTableViewerPlan(format: format, source: text, table: adapter.adapt(text))
    }
}
