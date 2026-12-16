import Foundation

/// Bounded read-only CSV/TSV table. Source bytes stay on the viewer plan.
struct DelimitedTable: Equatable, Sendable {
    struct Limits: Equatable, Sendable {
        static let display = Self(maxRows: 500, maxColumns: 32, maxCellCharacters: 256)
        static let unlimited = Self(maxRows: .max, maxColumns: .max, maxCellCharacters: .max)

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
    func reordered(_ order: [Int]) -> Self {
        guard order.count == rows.count, order.allSatisfy({ rows.indices.contains($0) }) else { return self }
        return Self(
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

    /// Body-row indices whose cells contain `query` (case-insensitive substring).
    /// Returns `nil` if cancelled.
    func filterRows(matching query: String, isCancelled: () -> Bool = { false }) -> [Int]? {
        guard !query.isEmpty else { return Array(rows.indices) }
        var matches: [Int] = []
        for index in rows.indices {
            if index & 1023 == 0, isCancelled() { return nil }
            let row = rows[index]
            for column in 0 ..< min(row.count, columnCount)
            where row[column].range(of: query, options: .caseInsensitive) != nil {
                matches.append(index)
                break
            }
        }
        return matches
    }

    static func parse(
        _ text: String,
        separator: Character,
        limits: Limits = .display
    ) -> Self {
        let indexed = IndexedDelimitedTable.parse(text, separator: separator, limits: limits)
        return indexed.materializeAll()
    }
}

/// Row-indexed CSV/TSV table backed by a single UTF-8 byte buffer.
///
/// One linear pass over the UTF-8 bytes records each body row's byte range
/// without allocating per-cell strings for the whole file, so a 20,000-row ×
/// 20-column CSV keeps bounded memory (~1× raw bytes + 16 bytes/row). Rows are
/// decoded on demand for visible cells, and filtering scans the UTF-8 buffer
/// off the main thread.
struct IndexedDelimitedTable: Sendable {
    struct RowRange: Equatable, Sendable {
        let start: Int
        let end: Int
    }

    let separator: UInt8
    let bytes: Data
    let headers: [String]
    let rowRanges: [RowRange]
    let columnCount: Int
    let totalRowCount: Int
    let totalColumnCount: Int
    let limits: DelimitedTable.Limits
    let truncatedRows: Bool
    let truncatedColumns: Bool
    /// Set if the header row (or a materialized pass) clipped any cell.
    let truncatedCells: Bool

    var bodyRowCount: Int { rowRanges.count }

    var displayedRowCount: Int {
        if headers.isEmpty && rowRanges.isEmpty { return 0 }
        return 1 + rowRanges.count
    }

    static func parse(
        _ text: String,
        separator: Character,
        limits: DelimitedTable.Limits = .unlimited
    ) -> Self {
        precondition(separator.utf8.count == 1, "IndexedDelimitedTable requires a single-byte separator")
        guard let separatorByte = separator.utf8.first else {
            return empty(separator: 0x2C, limits: limits)
        }
        return parse(Data(text.utf8), separator: separatorByte, limits: limits)
    }

    static func parse(
        _ bytes: Data,
        separator: UInt8,
        limits: DelimitedTable.Limits = .unlimited
    ) -> Self {
        parseIfNotCancelled(bytes, separator: separator, limits: limits, isCancelled: { false })
            ?? empty(separator: separator, limits: limits)
    }

    static func parseIfNotCancelled(
        _ text: String,
        separator: Character,
        limits: DelimitedTable.Limits = .unlimited,
        isCancelled: () -> Bool
    ) -> Self? {
        precondition(separator.utf8.count == 1, "IndexedDelimitedTable requires a single-byte separator")
        guard let separatorByte = separator.utf8.first else {
            return empty(separator: 0x2C, limits: limits)
        }
        return parseIfNotCancelled(Data(text.utf8), separator: separatorByte, limits: limits, isCancelled: isCancelled)
    }

    static func parseIfNotCancelled(
        _ bytes: Data,
        separator: UInt8,
        limits: DelimitedTable.Limits = .unlimited,
        isCancelled: () -> Bool
    ) -> Self? {
        guard !isCancelled() else { return nil }
        guard !bytes.isEmpty else {
            return empty(separator: separator, limits: limits)
        }

        var headerRange: RowRange?
        var rowRanges: [RowRange] = []
        var totalRowCount = 0
        var totalColumnCount = 0
        var truncatedRows = false
        var cancelled = false

        bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuffer.count
            let startOffset = (count >= 3 && base[0] == 0xEF && base[1] == 0xBB && base[2] == 0xBF) ? 3 : 0

            var rowStart = startOffset
            var inQuotes = false
            var atStartOfRecord = true
            var atStartOfField = true
            var fieldCount = 0
            var index = startOffset

            func commitRow(end: Int) {
                totalRowCount += 1
                if totalRowCount & 1023 == 0, isCancelled() {
                    cancelled = true
                    return
                }
                let cols = fieldCount + 1
                if cols > totalColumnCount { totalColumnCount = cols }
                if headerRange == nil {
                    if limits.maxRows > 0 {
                        headerRange = RowRange(start: rowStart, end: end)
                    } else {
                        truncatedRows = true
                    }
                } else if 1 + rowRanges.count < limits.maxRows {
                    rowRanges.append(RowRange(start: rowStart, end: end))
                } else {
                    truncatedRows = true
                }
                atStartOfRecord = true
                atStartOfField = true
                fieldCount = 0
            }

            while index < count {
                let byte = base[index]
                if inQuotes {
                    if byte == 0x22 {
                        let next = index + 1
                        if next < count, base[next] == 0x22 {
                            index += 2
                            continue
                        }
                        inQuotes = false
                    }
                    index += 1
                    continue
                }

                if byte == 0x22, atStartOfField {
                    if atStartOfRecord {
                        rowStart = index
                        atStartOfRecord = false
                    }
                    inQuotes = true
                    atStartOfField = false
                    index += 1
                    continue
                }

                if byte == separator {
                    if atStartOfRecord {
                        rowStart = index
                        atStartOfRecord = false
                    }
                    fieldCount += 1
                    atStartOfField = true
                    index += 1
                    continue
                }

                if byte == 0x0A || byte == 0x0D {
                    if atStartOfRecord {
                        if byte == 0x0D, index + 1 < count, base[index + 1] == 0x0A {
                            index += 2
                        } else {
                            index += 1
                        }
                        continue
                    }
                    commitRow(end: index)
                    if cancelled { return }
                    if byte == 0x0D, index + 1 < count, base[index + 1] == 0x0A {
                        index += 2
                    } else {
                        index += 1
                    }
                    continue
                }

                if atStartOfRecord {
                    rowStart = index
                    atStartOfRecord = false
                }
                atStartOfField = false
                index += 1
            }

            if !cancelled, inQuotes || !atStartOfRecord {
                commitRow(end: count)
            }
        }

        if cancelled || isCancelled() { return nil }

        let truncatedColumns = totalColumnCount > limits.maxColumns
        let columnCount = min(totalColumnCount, limits.maxColumns)

        guard let headerRange else {
            return Self(
                separator: separator,
                bytes: Data(),
                headers: [],
                rowRanges: [],
                columnCount: 0,
                totalRowCount: 0,
                totalColumnCount: 0,
                limits: limits,
                truncatedRows: truncatedRows,
                truncatedColumns: truncatedColumns,
                truncatedCells: false
            )
        }

        var clipped = false
        let headers = bytes.withUnsafeBytes { rawBuffer -> [String] in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return [] }
            var scratch: [UInt8] = []
            return Self.decodeRow(
                base: base,
                range: headerRange,
                separator: separator,
                columnCount: columnCount,
                maxCellCharacters: limits.maxCellCharacters,
                scratch: &scratch,
                truncatedCells: &clipped
            )
        }

        return Self(
            separator: separator,
            bytes: bytes,
            headers: headers,
            rowRanges: rowRanges,
            columnCount: columnCount,
            totalRowCount: totalRowCount,
            totalColumnCount: totalColumnCount,
            limits: limits,
            truncatedRows: truncatedRows,
            truncatedColumns: truncatedColumns,
            truncatedCells: clipped
        )
    }

    private static func empty(separator: UInt8, limits: DelimitedTable.Limits) -> Self {
        Self(
            separator: separator,
            bytes: Data(),
            headers: [],
            rowRanges: [],
            columnCount: 0,
            totalRowCount: 0,
            totalColumnCount: 0,
            limits: limits,
            truncatedRows: false,
            truncatedColumns: false,
            truncatedCells: false
        )
    }

    /// Decodes a single body row (0-based) on demand.
    func row(at bodyRow: Int) -> [String] {
        guard rowRanges.indices.contains(bodyRow), columnCount > 0 else { return [] }
        let range = rowRanges[bodyRow]
        return bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return [] }
            var scratch: [UInt8] = []
            var clipped = false
            return Self.decodeRow(
                base: base,
                range: range,
                separator: separator,
                columnCount: columnCount,
                maxCellCharacters: limits.maxCellCharacters,
                scratch: &scratch,
                truncatedCells: &clipped
            )
        }
    }

    /// Decodes a single cell from `bodyRow` (0-based) at `column` without
    /// allocating strings for sibling columns.
    func cell(bodyRow: Int, column: Int) -> String {
        guard rowRanges.indices.contains(bodyRow), column >= 0, column < columnCount else { return "" }
        let range = rowRanges[bodyRow]
        return bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return "" }
            var scratch: [UInt8] = []
            return Self.decodeCell(
                base: base,
                range: range,
                separator: separator,
                targetColumn: column,
                maxCellCharacters: limits.maxCellCharacters,
                scratch: &scratch
            )
        }
    }

    /// Decodes up to `maxCount` evenly distributed body rows (for column
    /// measurement, alignment detection, and sort-kind inference without
    /// scanning the entire file).
    func sampleRows(maxCount: Int) -> [[String]] {
        guard maxCount > 0, !rowRanges.isEmpty, columnCount > 0 else { return [] }
        let count = rowRanges.count
        let indices: [Int]
        if count <= maxCount {
            indices = Array(0 ..< count)
        } else {
            let step = Double(count - 1) / Double(max(1, maxCount - 1))
            var chosen: [Int] = []
            chosen.reserveCapacity(maxCount)
            var last = -1
            for i in 0 ..< maxCount {
                let row = min(count - 1, Int((Double(i) * step).rounded()))
                if row != last {
                    chosen.append(row)
                    last = row
                }
            }
            indices = chosen
        }
        return bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return [] }
            var scratch: [UInt8] = []
            var clipped = false
            var result: [[String]] = []
            result.reserveCapacity(indices.count)
            for rowIndex in indices {
                result.append(Self.decodeRow(
                    base: base,
                    range: rowRanges[rowIndex],
                    separator: separator,
                    columnCount: columnCount,
                    maxCellCharacters: limits.maxCellCharacters,
                    scratch: &scratch,
                    truncatedCells: &clipped
                ))
            }
            return result
        }
    }

    /// Decodes the first `maxCount` body rows (for width measurement).
    func prefixRows(_ maxCount: Int) -> [[String]] {
        let count = min(maxCount, rowRanges.count)
        guard count > 0, columnCount > 0 else { return [] }
        return bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return [] }
            var scratch: [UInt8] = []
            var clipped = false
            var result: [[String]] = []
            result.reserveCapacity(count)
            for rowIndex in 0 ..< count {
                result.append(Self.decodeRow(
                    base: base,
                    range: rowRanges[rowIndex],
                    separator: separator,
                    columnCount: columnCount,
                    maxCellCharacters: limits.maxCellCharacters,
                    scratch: &scratch,
                    truncatedCells: &clipped
                ))
            }
            return result
        }
    }

    /// Materializes every indexed row into a `DelimitedTable` (used by
    /// `DelimitedTable.parse` and copy/export helpers).
    func materializeAll() -> DelimitedTable {
        materialize(order: nil)
    }

    /// Materializes the rows named by `order` (or all rows when `nil`).
    func materialize(order: [Int]?) -> DelimitedTable {
        guard !headers.isEmpty || !rowRanges.isEmpty else {
            return DelimitedTable(
                headers: [],
                rows: [],
                columnCount: 0,
                totalRowCount: 0,
                totalColumnCount: 0,
                truncatedRows: truncatedRows,
                truncatedColumns: truncatedColumns,
                truncatedCells: truncatedCells
            )
        }
        var clipped = truncatedCells
        let rows: [[String]] = bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return [] }
            var scratch: [UInt8] = []
            let count = order?.count ?? rowRanges.count
            var decoded: [[String]] = []
            decoded.reserveCapacity(count)
            if let order {
                for rowIndex in order where rowRanges.indices.contains(rowIndex) {
                    decoded.append(Self.decodeRow(
                        base: base,
                        range: rowRanges[rowIndex],
                        separator: separator,
                        columnCount: columnCount,
                        maxCellCharacters: limits.maxCellCharacters,
                        scratch: &scratch,
                        truncatedCells: &clipped
                    ))
                }
            } else {
                for range in rowRanges {
                    decoded.append(Self.decodeRow(
                        base: base,
                        range: range,
                        separator: separator,
                        columnCount: columnCount,
                        maxCellCharacters: limits.maxCellCharacters,
                        scratch: &scratch,
                        truncatedCells: &clipped
                    ))
                }
            }
            return decoded
        }
        return DelimitedTable(
            headers: headers,
            rows: rows,
            columnCount: columnCount,
            totalRowCount: totalRowCount,
            totalColumnCount: totalColumnCount,
            truncatedRows: truncatedRows,
            truncatedColumns: truncatedColumns,
            truncatedCells: clipped
        )
    }

    /// Body-row indices whose cells contain `query` (case-insensitive substring).
    /// Scans the raw UTF-8 buffer directly for ASCII queries with zero per-cell
    /// string allocations, falling back to decoded Unicode comparison when a
    /// field contains non-ASCII bytes or escaped quotes. Returns `nil` if cancelled.
    func filterRows(matching query: String, isCancelled: () -> Bool = { false }) -> [Int]? {
        guard !query.isEmpty else { return Array(0 ..< rowRanges.count) }
        guard !rowRanges.isEmpty, columnCount > 0 else { return [] }

        let queryBytes = Array(query.utf8)
        let isASCIIQuery = queryBytes.allSatisfy { $0 < 0x80 }
        let lowerNeedle: [UInt8] = isASCIIQuery
            ? queryBytes.map { ($0 >= 65 && $0 <= 90) ? ($0 &+ 32) : $0 }
            : []

        return bytes.withUnsafeBytes { rawBuffer -> [Int]? in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return [] }
            var matches: [Int] = []
            var scratch: [UInt8] = []
            var clipped = false
            for rowIndex in rowRanges.indices {
                if rowIndex & 1023 == 0, isCancelled() { return nil }
                let range = rowRanges[rowIndex]
                if isASCIIQuery {
                    if Self.rowMatchesASCII(
                        base: base,
                        range: range,
                        separator: separator,
                        columnCount: columnCount,
                        maxCellCharacters: limits.maxCellCharacters,
                        lowerNeedle: lowerNeedle,
                        query: query,
                        scratch: &scratch
                    ) {
                        matches.append(rowIndex)
                    }
                } else {
                    let cells = Self.decodeRow(
                        base: base,
                        range: range,
                        separator: separator,
                        columnCount: columnCount,
                        maxCellCharacters: limits.maxCellCharacters,
                        scratch: &scratch,
                        truncatedCells: &clipped
                    )
                    if cells.contains(where: { $0.range(of: query, options: .caseInsensitive) != nil }) {
                        matches.append(rowIndex)
                    }
                }
            }
            return matches
        }
    }

    // MARK: - Single-row UTF-8 decoding & matching

    private static func decodeCell(
        base: UnsafePointer<UInt8>,
        range: RowRange,
        separator: UInt8,
        targetColumn: Int,
        maxCellCharacters: Int,
        scratch: inout [UInt8]
    ) -> String {
        var i = range.start
        let end = range.end
        var col = 0

        // Skip fields before `targetColumn` without allocating strings.
        while col < targetColumn, i < end {
            if base[i] == 0x22 {
                i += 1
                while i < end {
                    if base[i] == 0x22 {
                        if i + 1 < end, base[i + 1] == 0x22 {
                            i += 2
                            continue
                        }
                        i += 1
                        break
                    }
                    i += 1
                }
                while i < end, base[i] != separator {
                    i += 1
                }
            } else {
                while i < end, base[i] != separator {
                    i += 1
                }
            }
            guard i < end, base[i] == separator else { return "" }
            i += 1
            col += 1
        }

        guard col == targetColumn, i < end else { return "" }

        let decoded: String
        if base[i] == 0x22 {
            i += 1
            let contentStart = i
            var contentEnd = end
            var hasEscapedQuote = false
            while i < end {
                if base[i] == 0x22 {
                    if i + 1 < end, base[i + 1] == 0x22 {
                        hasEscapedQuote = true
                        i += 2
                        continue
                    }
                    contentEnd = i
                    i += 1
                    break
                }
                i += 1
            }
            let hasTrailingChars = i < end && base[i] != separator
            if !hasEscapedQuote, !hasTrailingChars {
                let slice = UnsafeBufferPointer(start: base.advanced(by: contentStart), count: contentEnd - contentStart)
                decoded = String(decoding: slice, as: UTF8.self)
            } else {
                scratch.removeAll(keepingCapacity: true)
                var j = contentStart
                while j < contentEnd {
                    if base[j] == 0x22, j + 1 < contentEnd, base[j + 1] == 0x22 {
                        scratch.append(0x22)
                        j += 2
                    } else {
                        scratch.append(base[j])
                        j += 1
                    }
                }
                while i < end, base[i] != separator {
                    scratch.append(base[i])
                    i += 1
                }
                decoded = String(decoding: scratch, as: UTF8.self)
            }
        } else {
            let fieldStart = i
            while i < end, base[i] != separator {
                i += 1
            }
            let slice = UnsafeBufferPointer(start: base.advanced(by: fieldStart), count: i - fieldStart)
            decoded = String(decoding: slice, as: UTF8.self)
        }

        if maxCellCharacters < Int.max, decoded.count > maxCellCharacters {
            return String(decoded.prefix(maxCellCharacters))
        }
        return decoded
    }

    private static func decodeRow(
        base: UnsafePointer<UInt8>,
        range: RowRange,
        separator: UInt8,
        columnCount: Int,
        maxCellCharacters: Int,
        scratch: inout [UInt8],
        truncatedCells: inout Bool
    ) -> [String] {
        guard columnCount > 0 else { return [] }
        var fields: [String] = []
        fields.reserveCapacity(columnCount)

        func appendCell(_ value: String) {
            if maxCellCharacters < Int.max, value.count > maxCellCharacters {
                truncatedCells = true
                fields.append(String(value.prefix(maxCellCharacters)))
            } else {
                fields.append(value)
            }
        }

        var i = range.start
        let end = range.end
        var endedWithSeparator = false

        while i < end, fields.count < columnCount {
            endedWithSeparator = false
            if base[i] == 0x22 {
                // Quoted field
                i += 1
                let contentStart = i
                var contentEnd = end
                var hasEscapedQuote = false
                while i < end {
                    if base[i] == 0x22 {
                        if i + 1 < end, base[i + 1] == 0x22 {
                            hasEscapedQuote = true
                            i += 2
                            continue
                        }
                        contentEnd = i
                        i += 1
                        break
                    }
                    i += 1
                }
                let hasTrailingChars = i < end && base[i] != separator
                if !hasEscapedQuote, !hasTrailingChars {
                    let slice = UnsafeBufferPointer(start: base.advanced(by: contentStart), count: contentEnd - contentStart)
                    appendCell(String(decoding: slice, as: UTF8.self))
                } else {
                    scratch.removeAll(keepingCapacity: true)
                    var j = contentStart
                    while j < contentEnd {
                        if base[j] == 0x22, j + 1 < contentEnd, base[j + 1] == 0x22 {
                            scratch.append(0x22)
                            j += 2
                        } else {
                            scratch.append(base[j])
                            j += 1
                        }
                    }
                    while i < end, base[i] != separator {
                        scratch.append(base[i])
                        i += 1
                    }
                    appendCell(String(decoding: scratch, as: UTF8.self))
                }
                if i < end, base[i] == separator {
                    i += 1
                    endedWithSeparator = true
                }
            } else {
                let fieldStart = i
                while i < end, base[i] != separator {
                    i += 1
                }
                let slice = UnsafeBufferPointer(start: base.advanced(by: fieldStart), count: i - fieldStart)
                appendCell(String(decoding: slice, as: UTF8.self))
                if i < end, base[i] == separator {
                    i += 1
                    endedWithSeparator = true
                }
            }
        }

        if endedWithSeparator, fields.count < columnCount {
            fields.append("")
        }
        while fields.count < columnCount {
            fields.append("")
        }
        return fields
    }

    private static func rowMatchesASCII(
        base: UnsafePointer<UInt8>,
        range: RowRange,
        separator: UInt8,
        columnCount: Int,
        maxCellCharacters: Int,
        lowerNeedle: [UInt8],
        query: String,
        scratch: inout [UInt8]
    ) -> Bool {
        var i = range.start
        let end = range.end
        var col = 0

        while i < end, col < columnCount {
            col += 1
            if base[i] == 0x22 {
                i += 1
                let contentStart = i
                var contentEnd = end
                var hasEscapedQuote = false
                var hasNonASCII = false
                while i < end {
                    let b = base[i]
                    if b == 0x22 {
                        if i + 1 < end, base[i + 1] == 0x22 {
                            hasEscapedQuote = true
                            i += 2
                            continue
                        }
                        contentEnd = i
                        i += 1
                        break
                    }
                    if b >= 0x80 { hasNonASCII = true }
                    i += 1
                }
                let hasTrailingChars = i < end && base[i] != separator
                if !hasEscapedQuote, !hasTrailingChars, !hasNonASCII, maxCellCharacters == Int.max {
                    if containsASCIICaseInsensitive(base: base, start: contentStart, end: contentEnd, lowerNeedle: lowerNeedle) {
                        return true
                    }
                } else {
                    scratch.removeAll(keepingCapacity: true)
                    var j = contentStart
                    while j < contentEnd {
                        if base[j] == 0x22, j + 1 < contentEnd, base[j + 1] == 0x22 {
                            scratch.append(0x22)
                            j += 2
                        } else {
                            scratch.append(base[j])
                            j += 1
                        }
                    }
                    while i < end, base[i] != separator {
                        scratch.append(base[i])
                        i += 1
                    }
                    var cell = String(decoding: scratch, as: UTF8.self)
                    if maxCellCharacters < Int.max, cell.count > maxCellCharacters {
                        cell = String(cell.prefix(maxCellCharacters))
                    }
                    if cell.range(of: query, options: .caseInsensitive) != nil {
                        return true
                    }
                }
                if i < end, base[i] == separator { i += 1 }
            } else {
                let fieldStart = i
                var hasNonASCII = false
                while i < end, base[i] != separator {
                    if base[i] >= 0x80 { hasNonASCII = true }
                    i += 1
                }
                if !hasNonASCII, maxCellCharacters == Int.max {
                    if containsASCIICaseInsensitive(base: base, start: fieldStart, end: i, lowerNeedle: lowerNeedle) {
                        return true
                    }
                } else {
                    let slice = UnsafeBufferPointer(start: base.advanced(by: fieldStart), count: i - fieldStart)
                    var cell = String(decoding: slice, as: UTF8.self)
                    if maxCellCharacters < Int.max, cell.count > maxCellCharacters {
                        cell = String(cell.prefix(maxCellCharacters))
                    }
                    if cell.range(of: query, options: .caseInsensitive) != nil {
                        return true
                    }
                }
                if i < end, base[i] == separator { i += 1 }
            }
        }
        return false
    }

    private static func containsASCIICaseInsensitive(
        base: UnsafePointer<UInt8>,
        start: Int,
        end: Int,
        lowerNeedle: [UInt8]
    ) -> Bool {
        let nLen = lowerNeedle.count
        guard nLen > 0 else { return true }
        let hLen = end - start
        guard hLen >= nLen else { return false }
        let first = lowerNeedle[0]
        let lastStart = end - nLen
        var pos = start
        while pos <= lastStart {
            let b = base[pos]
            let lb = (b >= 65 && b <= 90) ? (b &+ 32) : b
            if lb == first {
                var matched = true
                var k = 1
                while k < nLen {
                    let hb = base[pos + k]
                    let lhb = (hb >= 65 && hb <= 90) ? (hb &+ 32) : hb
                    if lhb != lowerNeedle[k] {
                        matched = false
                        break
                    }
                    k += 1
                }
                if matched { return true }
            }
            pos += 1
        }
        return false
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
    static func parsing(
        _ text: String,
        as format: FormatID,
        limits: DelimitedTable.Limits = .display
    ) -> Self {
        guard let adapter = FormatAdapters.table(for: format) else {
            preconditionFailure("no grid reads \(format)")
        }
        return Self(format: format, source: text, table: adapter.adapt(text, limits: limits))
    }
}

/// Backing storage for `DelimitedTableRenderView`: either an already-materialized
/// small table (inline cards, tool rows) or a row-indexed UTF-8 table (full-screen
/// CSV/TSV files of any row count with bounded memory).
enum DelimitedTableData: Sendable {
    case materialized(DelimitedTable)
    case indexed(IndexedDelimitedTable)

    static let empty = Self.materialized(DelimitedTable(
        headers: [],
        rows: [],
        columnCount: 0,
        totalRowCount: 0,
        totalColumnCount: 0,
        truncatedRows: false,
        truncatedColumns: false,
        truncatedCells: false
    ))

    var headers: [String] {
        switch self {
        case .materialized(let table): table.headers
        case .indexed(let table): table.headers
        }
    }

    var columnCount: Int {
        switch self {
        case .materialized(let table): table.columnCount
        case .indexed(let table): table.columnCount
        }
    }

    var bodyRowCount: Int {
        switch self {
        case .materialized(let table): table.rows.count
        case .indexed(let table): table.bodyRowCount
        }
    }

    var displayedRowCount: Int {
        switch self {
        case .materialized(let table): table.displayedRowCount
        case .indexed(let table): table.displayedRowCount
        }
    }

    var totalRowCount: Int {
        switch self {
        case .materialized(let table): table.totalRowCount
        case .indexed(let table): table.totalRowCount
        }
    }

    var totalColumnCount: Int {
        switch self {
        case .materialized(let table): table.totalColumnCount
        case .indexed(let table): table.totalColumnCount
        }
    }

    var truncatedRows: Bool {
        switch self {
        case .materialized(let table): table.truncatedRows
        case .indexed(let table): table.truncatedRows
        }
    }

    var truncatedColumns: Bool {
        switch self {
        case .materialized(let table): table.truncatedColumns
        case .indexed(let table): table.truncatedColumns
        }
    }

    var truncatedCells: Bool {
        switch self {
        case .materialized(let table): table.truncatedCells
        case .indexed(let table): table.truncatedCells
        }
    }

    var truncationSummary: String? {
        var parts: [String] = []
        if truncatedRows {
            parts.append("Showing \(displayedRowCount) of \(totalRowCount) rows")
        }
        if truncatedColumns {
            parts.append("\(columnCount) of \(totalColumnCount) columns")
        }
        if truncatedCells {
            parts.append("long cells clipped")
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    func row(at bodyRow: Int) -> [String] {
        switch self {
        case .materialized(let table):
            guard table.rows.indices.contains(bodyRow) else { return [] }
            return table.rows[bodyRow]
        case .indexed(let table):
            return table.row(at: bodyRow)
        }
    }

    func cell(bodyRow: Int, column: Int) -> String {
        switch self {
        case .materialized(let table):
            guard table.rows.indices.contains(bodyRow) else { return "" }
            let row = table.rows[bodyRow]
            return row.indices.contains(column) ? row[column] : ""
        case .indexed(let table):
            return table.cell(bodyRow: bodyRow, column: column)
        }
    }

    /// Streams `order` (or all rows when `nil`) into a formatted TSV or Markdown
    /// string without materializing all rows at once. Returns `nil` if cancelled.
    func streamCopyText(
        _ format: TableCopyFormat,
        order: [Int]?,
        isCancelled: () -> Bool = { false }
    ) -> String? {
        let count = order?.count ?? bodyRowCount
        return TableTextFormat.stream(
            format,
            headers: headers,
            columnCount: columnCount,
            rowCount: count,
            isCancelled: isCancelled
        ) { position in
            let bodyRow = order?[position] ?? position
            return row(at: bodyRow)
        }
    }

    func prefixRows(_ maxCount: Int) -> [[String]] {
        switch self {
        case .materialized(let table):
            return Array(table.rows.prefix(maxCount))
        case .indexed(let table):
            return table.prefixRows(maxCount)
        }
    }

    func sampleRows(maxCount: Int) -> [[String]] {
        switch self {
        case .materialized(let table):
            guard table.rows.count > maxCount, maxCount > 0 else { return table.rows }
            let count = table.rows.count
            let step = Double(count - 1) / Double(max(1, maxCount - 1))
            var result: [[String]] = []
            result.reserveCapacity(maxCount)
            var last = -1
            for i in 0 ..< maxCount {
                let idx = min(count - 1, Int((Double(i) * step).rounded()))
                if idx != last {
                    result.append(table.rows[idx])
                    last = idx
                }
            }
            return result
        case .indexed(let table):
            return table.sampleRows(maxCount: maxCount)
        }
    }

    func filterRows(matching query: String, isCancelled: () -> Bool = { false }) -> [Int]? {
        switch self {
        case .materialized(let table):
            return table.filterRows(matching: query, isCancelled: isCancelled)
        case .indexed(let table):
            return table.filterRows(matching: query, isCancelled: isCancelled)
        }
    }

    func materialize(order: [Int]?) -> DelimitedTable {
        switch self {
        case .materialized(let table):
            guard let order else { return table }
            let selected = order.compactMap { table.rows.indices.contains($0) ? table.rows[$0] : nil }
            return DelimitedTable(
                headers: table.headers,
                rows: selected,
                columnCount: table.columnCount,
                totalRowCount: table.totalRowCount,
                totalColumnCount: table.totalColumnCount,
                truncatedRows: table.truncatedRows,
                truncatedColumns: table.truncatedColumns,
                truncatedCells: table.truncatedCells
            )
        case .indexed(let table):
            return table.materialize(order: order)
        }
    }
}
