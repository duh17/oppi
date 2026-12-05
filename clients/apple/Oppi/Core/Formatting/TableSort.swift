import Foundation

/// A table ordered by one of its columns: which column, which way, and what kind
/// of value that column holds.
///
/// View state only. The rows keep the order the file or the message gave them,
/// and a viewer draws them through this; nothing rewrites the source, and copy
/// or a full-screen open takes whatever order the reader is looking at.
struct TableSort: Equatable {
    enum Direction: Equatable {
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
    /// measure name per row, a batch of unrelated values — reads as nothing when
    /// it is mostly short cells of many different shapes (`isJumble`), so its
    /// header sorts nothing and shows no arrow.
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

    /// Whether a column of otherwise unreadable cells is a jumble: mostly short
    /// cells, and no one shape for the majority of them. A measure name per row
    /// ("Start time (mean)", "Lap pace (min/mi)", "Daily steps") is one; a column
    /// of words of one shape ("build", "lint", "test") is not, and sorts.
    private static func isJumble(_ values: [String], needed: Int) -> Bool {
        let short = values.filter { $0.count <= shortCell }.count
        guard short >= needed else { return false }
        var shapes: [String: Int] = [:]
        for value in values { shapes[Self.shape(of: value), default: 0] += 1 }
        return (shapes.values.max() ?? 0) < needed
    }

    /// What a cell looks like with its words and numbers generalized: "Nov 30"
    /// and "Dec 1" share a shape, "4:11 (Nov 30)" and "02:35" do not.
    static func shape(of cell: String) -> String {
        var shape = ""
        for character in cell.lowercased() {
            let next: Character = if character.isLetter {
                "w"
            } else if character.isWholeNumber {
                "0"
            } else if character.isWhitespace {
                " "
            } else {
                character
            }
            // A run of words, digits or spaces is one mark: a longer name says
            // nothing about the value it names.
            if let last = shape.last, last == next, "w0 ".contains(next) { continue }
            shape.append(next)
        }
        return shape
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
        let reader = TableValueReaders.reader(for: kind)
        var placements: [Placement] = []
        placements.reserveCapacity(rowCount)
        for row in 0 ..< rowCount {
            let text = cell(row)
            if MarkdownTableColumnAlignment.kind(of: text) == .empty {
                placements.append(.blank)
            } else if let value = reader.key(for: text, in: context) {
                placements.append(.value(value))
            } else {
                placements.append(.unreadable)
            }
        }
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
