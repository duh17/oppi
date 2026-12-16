import Foundation

/// A table ordered by one of its columns: which column, which way, and what kind
/// of value that column holds.
///
/// View state only. The rows keep the order the file or the message gave them,
/// and a viewer draws them through this; nothing rewrites the source, and copy
/// or a full-screen open takes whatever order the reader is looking at.
struct TableSort: Equatable, Sendable {
    enum Direction: Equatable, Sendable {
        case ascending
        case descending
    }

    let column: Int
    let direction: Direction
    /// Which reader reads the column (`TableValueReaders`), so the order and the
    /// tap direction need no switch over kinds.
    let kind: TableValueKind

    /// The sort after tapping `column`'s header, whose cells read as `kind`:
    /// largest or newest first for every kind but words, then the other way,
    /// then the table's own order (nil).
    static func afterTap(_ current: Self?, column: Int, kind: TableValueKind) -> Self? {
        let start = Self(column: column, direction: firstDirection(for: kind), kind: kind)
        guard let current, current.column == column else { return start }
        guard current.direction == start.direction else { return nil }
        return Self(column: column, direction: start.direction == .ascending ? .descending : .ascending, kind: kind)
    }

    /// Where a tap on the column starts: words A→Z, and everything else largest
    /// or newest first — numbers, sizes, durations, dates, percentages,
    /// versions, and true before false.
    static func firstDirection(for kind: TableValueKind) -> Direction {
        kind == .text ? .ascending : .descending
    }

    /// The mark the sorted column's header shows after its name.
    var glyph: String {
        direction == .ascending ? "▲" : "▼"
    }

    /// What the sorted header says for VoiceOver.
    var stateDescription: String {
        switch direction {
        case .ascending: String(localized: "Sorted ascending")
        case .descending: String(localized: "Sorted descending")
        }
    }

    // MARK: - Reading a column

    /// The share of a column's non-blank cells a reader must read to name it.
    static let majority = 0.8

    /// How a column's cells read, or nil when sorting it would mean nothing.
    ///
    /// The column is the reader that reads the majority of its non-blank cells
    /// (`majority`). Cells a reader cannot read do not stop it: they draw after
    /// the ones it can. A column whose cells no reader reads as one thing — a
    /// time here, a count or a decimal there — reads as nothing when it is
    /// mostly short values that lead with a number (`isJumble`), so its header
    /// sorts nothing and shows no arrow. Words, paths and names sort A→Z.
    ///
    /// Two readers can read the same cells: "4:59" is a clock time and a lap,
    /// "1,024" is a number and a size in bytes, and a dotted value is a version
    /// or a decimal. The header's own words settle it ("Duration", "Lap pace",
    /// else "Start time"; "Version"); with no word for it the more specific
    /// reader, earlier in `TableValueReaders.all`, names the column. A reader
    /// can also refuse a column that does not show what its values are, which is
    /// how a column of decimals stays numbers (`VersionValueReader`).
    static func kind(
        of cells: [String],
        header: String? = nil,
        context: TableValueContext = .current
    ) -> TableValueKind? {
        let values = cells.filter { MarkdownTableColumnAlignment.kind(of: $0) != .empty }
        guard !values.isEmpty else { return nil }
        let needed = majorityCount(of: values)
        func readable(_ reader: any TableValueReader) -> Int {
            values.reduce(0) { $0 + (reader.key(for: $1, in: context) == nil ? 0 : 1) }
        }

        let typed = TableValueReaders.all.filter { reader in
            let read = readable(reader)
            return read >= needed && reader.namesColumn(values, read: read, majority: needed, header: header)
        }
        if !typed.isEmpty {
            if let hint = TableValueReaders.hintedKind(for: header),
               let named = typed.first(where: { $0.kind == hint }) {
                return named.kind
            }
            return typed[0].kind
        }

        // Words are the last resort, and only for a column that reads as words.
        guard readable(TableValueReaders.text) >= needed, !isJumble(values, needed: needed) else { return nil }
        return .text
    }

    /// How many of a column's non-blank cells must read alike: 80%, rounded up,
    /// so four of five cells name their column and three do not.
    private static func majorityCount(of values: [String]) -> Int {
        Int((Double(values.count) * majority - 0.0001).rounded(.up))
    }

    /// A cell this short is a value, not a sentence.
    private static let shortCell = 20

    /// Whether a column no reader names is a jumble of values: the majority of
    /// its cells are short and lead with a number ("02:35", "4,701", "83 (Dec 1)",
    /// "45–50") that no one reader reads. Words, file paths, model names and
    /// branches are not values, however differently they are shaped, and sort.
    private static func isJumble(_ values: [String], needed: Int) -> Bool {
        let numeric = values.reduce(0) { count, value in
            value.count <= shortCell && TableNumber.leading(value[...], multiplies: false) != nil ? count + 1 : count
        }
        return numeric >= needed
    }

    /// The rows' order under this sort: entry `i` is the table row drawn in
    /// position `i`. Stable, so rows that compare equal keep the table's order.
    /// Cells the reader cannot read come after the ones it can, and blanks last
    /// either way.
    func order(
        rowCount: Int,
        context: TableValueContext = .current,
        cell: (Int) -> String
    ) -> [Int] {
        order(rowCount: rowCount, context: context, isCancelled: { false }, cell: cell) ?? Array(0 ..< rowCount)
    }

    /// Cancellable variant of `order(rowCount:context:cell:)`: checks `isCancelled`
    /// every 1,024 rows while building sort keys and before sorting. Returns `nil`
    /// if cancelled.
    func order(
        rowCount: Int,
        context: TableValueContext = .current,
        isCancelled: () -> Bool,
        cell: (Int) -> String
    ) -> [Int]? {
        guard !isCancelled() else { return nil }
        let reader = TableValueReaders.reader(for: kind)
        var placements: [Placement] = []
        placements.reserveCapacity(rowCount)
        for row in 0 ..< rowCount {
            if row & 1023 == 0, isCancelled() { return nil }
            let text = cell(row)
            if MarkdownTableColumnAlignment.kind(of: text) == .empty {
                placements.append(.blank)
            } else if let value = reader.key(for: text, in: context) {
                placements.append(.value(value))
            } else {
                placements.append(.unreadable)
            }
        }
        guard !isCancelled() else { return nil }
        let rows = Array(0 ..< rowCount)
        return rows.sorted { (left: Int, right: Int) -> Bool in
            switch (placements[left], placements[right]) {
            case let (.value(lhs), .value(rhs)):
                let comparison = Self.compare(lhs, rhs)
                guard comparison != .orderedSame else { return left < right }
                return direction == .ascending ? comparison == .orderedAscending : comparison == .orderedDescending
            case (.value, _): return true
            case (_, .value): return false
            case (.unreadable, .blank): return true
            case (.blank, .unreadable): return false
            case (.unreadable, .unreadable), (.blank, .blank): return left < right
            }
        }
    }

    /// One cell read as its column's kind.
    private enum Placement {
        case value(TableValue)
        case unreadable
        case blank
    }

    /// Two cells of one column, which share one kind of key.
    private static func compare(_ lhs: TableValue, _ rhs: TableValue) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (.number(left), .number(right)):
            if left == right { return .orderedSame }
            return left < right ? .orderedAscending : .orderedDescending
        case let (.text(left), .text(right)):
            return left.localizedStandardCompare(right)
        case (.number, .text), (.text, .number):
            // Not reachable: the column's one reader gives every cell one shape.
            return .orderedSame
        }
    }
}
