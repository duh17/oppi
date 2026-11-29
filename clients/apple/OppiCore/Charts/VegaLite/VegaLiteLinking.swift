import Foundation
import os

/// One value a block shares with the others of its message or note: a
/// value, or a bin's range (`low ..< high`).
enum VegaLiteLinkValue: Hashable, Sendable {
    case value(VegaLiteValue)
    case range(Double, Double)

    var text: String {
        switch self {
        case .value(let value): value.string
        case .range(let low, let high): "\(VegaLiteValue.formatNumber(low))–\(VegaLiteValue.formatNumber(high))"
        }
    }
}

/// What a block shares, by column name.
typealias VegaLiteLinkFields = [String: VegaLiteLinkValue]

/// How the blocks of one message or note link (view grammar §3): through
/// shared column names, with no syntax, as Power BI cross-highlights and
/// Grafana shares a crosshair.
///
/// - A scrub on a natively drawn chart shares its x field at the scrubbed
///   mark (`VegaLiteInteraction.scrubShare`). Every block with a column of
///   that name follows: a chart moves its cursor, a table marks a row, a map
///   a point, each at the nearest value of a number or date column and the
///   equal value of a text one (`VegaLiteLinkedRows.scrubRow`).
/// - A tap on a bar, point or slice shares the item's categories, never a
///   measure (`VegaLiteInteraction.tapShare`); a table row or map feature
///   shares the columns the document's charts use as categories plus any
///   id-like column (`tapColumns`). Every block with one of those columns
///   highlights the rows holding them all and dims the rest; axes, sizes
///   and layout stay as they are.
///
/// A chart's own Vega-Lite params stay inside that chart. Charts the Vega
/// engine draws neither share nor follow.
enum VegaLiteLinking {
    /// Columns any row or feature tap shares besides the charts' categories:
    /// `id`, `*_id`, `lap`, `week` and `date`. Kept small on purpose; the
    /// checker (`server/src/view-check/links.ts`) uses the same list.
    static func isIDLike(_ column: String) -> Bool {
        let name = column.lowercased()
        return ["id", "lap", "week", "date"].contains(name) || name.hasSuffix("_id")
    }

    /// The fields a document's natively drawn charts link on, read from
    /// their specs alone: every field they encode (a csv fence sharing one
    /// draws as a table) and the ones they use as categories (what a row or
    /// feature tap shares).
    struct Columns: Equatable, Sendable {
        var encoded: Set<String> = []
        var categories: Set<String> = []

        init(specs: [String]) {
            for source in specs {
                guard let spec = try? VegaLiteSpec.parse(source) else { continue }
                add(spec.root)
            }
        }

        private mutating func add(_ view: VegaLiteSpec.View) {
            for (channel, def) in view.encoding {
                guard let field = def.field.field else { continue }
                encoded.insert(field)
                if VegaLiteLinking.isCategory(channel, def.field) { categories.insert(field) }
            }
            for (channel, defs) in view.groupingFields {
                for field in defs.compactMap(\.field) {
                    encoded.insert(field)
                    if channel == .detail { categories.insert(field) }
                }
            }
            view.layers.forEach { add($0) }
            view.children.forEach { add($0) }
        }
    }

    /// `Columns(specs:)`, keeping the last answer: a streaming message asks
    /// again for the same specs with every token.
    static func columns(specs: [String]) -> Columns {
        columnsCache.withLock { cache in
            if let cache, cache.specs == specs { return cache.columns }
            let columns = Columns(specs: specs)
            cache = (specs, columns)
            return columns
        }
    }

    private static let columnsCache = OSAllocatedUnfairLock<(specs: [String], columns: Columns)?>(initialState: nil)

    /// Whether a ` ```csv ` or ` ```tsv ` fence's header shares a column with
    /// `encoded`, the fields the document's charts encode: such a fence draws
    /// as a linked table, a plain one stays code.
    static func headerShares(_ code: String, language: String, with encoded: Set<String>) -> Bool {
        guard !encoded.isEmpty,
              let header = code.split(whereSeparator: \.isNewline).first(where: { !$0.allSatisfy(\.isWhitespace) }) else { return false }
        return header.split(separator: language == "tsv" ? "\t" : ",").contains { cell in
            let name = cell.trimmingCharacters(in: .whitespaces)
            return encoded.contains(name.hasPrefix("\"") && name.hasSuffix("\"") && name.count > 1 ? String(name.dropFirst().dropLast()) : name)
        }
    }

    /// Whether a chart's `def` on `channel` names a category a tap shares: a
    /// nominal, ordinal or binned x or y, or a colour series.
    static func isCategory(_ channel: VegaLiteSpec.Channel, _ def: VegaLiteSpec.FieldDef) -> Bool {
        guard def.aggregate == nil else { return false }
        switch channel {
        case .x, .y: return def.type?.isDiscrete == true || def.bin != nil || def.bins != nil
        case .color, .fill, .stroke: return def.type?.isDiscrete == true
        default: return false
        }
    }

    /// What a row or feature tap shares: of `fields`, the document's chart
    /// categories and the id-like ones.
    static func tapColumns(_ fields: [String], categories: Set<String>) -> [String] {
        fields.filter { categories.contains($0) || isIDLike($0) }
    }
}

/// One table's rows, indexed by column for links and selections: what every
/// block that follows matches with. A chart layer keeps one with its table
/// (`VegaLiteChart.Layer.rowIndex`), a ` ```csv ` table and a map's points
/// and vertices one each, so a scrub frame on any of them is a search, never
/// a walk over the rows.
///
/// A column is read by kind, from its values: numbers (numeric text too) and
/// dates, which compare as numbers (a date as its epoch milliseconds, as a
/// chart's temporal column holds it), or text when any value is neither.
/// Text compares exactly, so `"09"` is not `"9"` in a text column. Each
/// column's kind, value index (exact match) and sorted numbers (nearest
/// value and ranges, a binary search) are made the first time they are
/// asked for and kept.
final class VegaLiteLinkedRows: Equatable, @unchecked Sendable {
    enum Kind: Sendable { case number, text }

    let table: VegaLiteTable
    private let lock = NSLock()
    private var kinds: [String: Kind] = [:]
    private var sorted: [String: SortedColumn] = [:]
    private var exact: [String: [VegaLiteValue: [Int]]] = [:]

    init(table: VegaLiteTable) {
        self.table = table
    }

    /// Rows built from one value per row for each field (`.null` where a row lacks it).
    convenience init(count: Int, columns: [String: [VegaLiteValue]]) {
        let fields = columns.keys.sorted()
        let rows = (0 ..< count).map { row in fields.map { columns[$0].map { row < $0.count ? $0[row] : .null } ?? .null } }
        self.init(table: VegaLiteTable(fields: fields, rows: rows))
    }

    var count: Int { table.count }

    static func == (lhs: VegaLiteLinkedRows, rhs: VegaLiteLinkedRows) -> Bool {
        lhs === rhs || lhs.table == rhs.table
    }

    func value(row: Int, field: String) -> VegaLiteValue {
        guard table.rows.indices.contains(row) else { return .null }
        return table.value(table.rows[row], field)
    }

    // MARK: Links

    /// The row a scrub's `fields` lands on: of the first field (by name) this
    /// table has, the nearest value in a number or date column, else the
    /// first equal one; nil when it has none of them or nothing matches.
    func scrubRow(_ fields: VegaLiteLinkFields) -> Int? {
        guard let (field, shared) = fields.sorted(by: { $0.key < $1.key }).first(where: { table.column($0.key) != nil }) else {
            return nil
        }
        switch shared {
        case .range(let low, let high):
            return rows(field, from: low, through: high.nextDown).first
        case .value(let value):
            guard let kind = kind(field) else { return nil }
            if kind == .text { return rows(field, equalTo: value).first }
            guard let number = Self.key(value, kind)?.finiteNumber else { return nil }
            return sortedColumn(field, kind).nearestRow(to: number)
        }
    }

    /// The rows a highlight's `fields` holds, ascending: every row holding
    /// each field this table has. Nil when it has none of them, so it does
    /// not follow (and dims nothing).
    func rows(matching fields: VegaLiteLinkFields) -> [Int]? {
        var result: [Int]?
        for (field, shared) in fields.sorted(by: { $0.key < $1.key }) where table.column(field) != nil {
            let matched: [Int] = switch shared {
            case .value(let value): rows(field, equalTo: value)
            case .range(let low, let high): rows(field, from: low, through: high.nextDown)
            }
            guard let previous = result else {
                result = matched
                continue
            }
            let keep = Set(matched)
            result = previous.filter { keep.contains($0) }
        }
        return result
    }

    /// What a tap on `row` shares: its values of `columns`, the null ones left out.
    func share(row: Int, columns: [String]) -> VegaLiteLinkFields {
        var fields: VegaLiteLinkFields = [:]
        for column in columns where table.column(column) != nil {
            let value = value(row: row, field: column)
            if !value.isNull { fields[column] = .value(value) }
        }
        return fields
    }

    // MARK: Lookups

    /// The kind of `field`'s values; nil when the table has no such column.
    func kind(_ field: String) -> Kind? {
        guard let column = table.column(field) else { return nil }
        return lock.withLock {
            if let known = kinds[field] { return known }
            var kind: Kind?
            for row in table.rows where column < row.count {
                let value = row[column]
                if value.isNull || value == .string("") { continue }
                kind = Self.number(value) == nil ? .text : .number
                if kind == .text { break }
            }
            let resolved = kind ?? .text
            kinds[field] = resolved
            return resolved
        }
    }

    /// The value of `field` nearest `wanted`, as its row holds it; between two
    /// as near, the lower. Nil when the field holds no number.
    func nearestValue(_ field: String, to wanted: Double) -> VegaLiteValue? {
        guard let kind = kind(field), kind != .text, let row = sortedColumn(field, kind).nearestRow(to: wanted) else { return nil }
        return value(row: row, field: field)
    }

    /// The rows whose `field` equals `value` as the column's kind compares, ascending.
    func rows(_ field: String, equalTo value: VegaLiteValue) -> [Int] {
        guard let kind = kind(field), let key = Self.key(value, kind) else { return [] }
        return exactColumn(field, kind)[key] ?? []
    }

    /// The rows whose `field` lies in the closed range (dates as epoch milliseconds), ascending.
    func rows(_ field: String, from low: Double, through high: Double) -> [Int] {
        guard let kind = kind(field), kind != .text else { return [] }
        return sortedColumn(field, kind).rows(from: low, through: high)
    }

    // MARK: Indexes

    /// A value as a number to order by: numbers (and numeric text) as they
    /// are, dates as epoch milliseconds, the way a temporal scale reads them.
    static func number(_ value: VegaLiteValue) -> Double? {
        if let number = value.finiteNumber { return number }
        if case .string(let text) = value { return VegaLiteDateParser.parse(text) }
        return nil
    }

    /// `value` as a key of a `kind` column: a number (a date's epoch
    /// milliseconds), or the exact text. Nil when it is null or not that kind.
    private static func key(_ value: VegaLiteValue, _ kind: Kind) -> VegaLiteValue? {
        if value.isNull { return nil }
        switch kind {
        case .number: return number(value).map { .number($0) }
        case .text: return .string(value.string)
        }
    }

    private func sortedColumn(_ field: String, _ kind: Kind) -> SortedColumn {
        lock.withLock {
            if let built = sorted[field] { return built }
            let column = table.column(field)
            let built = SortedColumn(table.rows.map { row in
                column.flatMap { $0 < row.count ? Self.key(row[$0], kind)?.finiteNumber : nil }
            })
            sorted[field] = built
            return built
        }
    }

    private func exactColumn(_ field: String, _ kind: Kind) -> [VegaLiteValue: [Int]] {
        lock.withLock {
            if let built = exact[field] { return built }
            var built: [VegaLiteValue: [Int]] = [:]
            if let column = table.column(field) {
                for (row, values) in table.rows.enumerated() where column < values.count {
                    if let key = Self.key(values[column], kind) { built[key, default: []].append(row) }
                }
            }
            exact[field] = built
            return built
        }
    }

    /// One field's numeric rows in value order (ties in row order).
    private struct SortedColumn {
        let values: [Double]
        let rows: [Int]

        init(_ column: [Double?]) {
            var pairs: [(value: Double, row: Int)] = []
            pairs.reserveCapacity(column.count)
            for (row, value) in column.enumerated() {
                if let value { pairs.append((value, row)) }
            }
            pairs.sort { $0.value != $1.value ? $0.value < $1.value : $0.row < $1.row }
            values = pairs.map(\.value)
            rows = pairs.map(\.row)
        }

        /// The first index whose value is at or above `value`; with
        /// `includingEqual` false, the first above it.
        private func boundary(_ value: Double, includingEqual: Bool) -> Int {
            var low = 0, high = values.count
            while low < high {
                let mid = (low + high) / 2
                if values[mid] < value || (!includingEqual && values[mid] == value) { low = mid + 1 } else { high = mid }
            }
            return low
        }

        func rows(from low: Double, through high: Double) -> [Int] {
            let start = boundary(low, includingEqual: true), end = boundary(high, includingEqual: false)
            return start < end ? rows[start ..< end].sorted() : []
        }

        /// The first row (in row order) holding the value nearest `wanted`;
        /// between two values as near, the lower.
        func nearestRow(to wanted: Double) -> Int? {
            guard !values.isEmpty else { return nil }
            let above = boundary(wanted, includingEqual: true)
            if above == values.count { return rows[boundary(values[above - 1], includingEqual: true)] }
            if above > 0, wanted - values[above - 1] <= values[above] - wanted {
                return rows[boundary(values[above - 1], includingEqual: true)]
            }
            return rows[above]
        }
    }
}
