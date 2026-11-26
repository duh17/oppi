import Foundation

/// A selection param as the document's ` ```vega-lite ` blocks define it, read
/// by a block that joins it without defining it: ` ```csv select=lap `,
/// ` ```geojson select=scrub ` (view grammar §3). The param's fields come from
/// the defining block; a field that block encodes as `quantitative` matches the
/// nearest value of a point selection, every other field matches exactly.
struct VegaLiteLinkedParam: Equatable, Sendable {
    var kind: VegaLiteSpec.Param.Kind
    /// The fields a tap sets, in the defining block's order.
    var fields: [String]
    /// Fields a defining block encodes as quantitative.
    var quantitative: Set<String>

    /// Every selection param `chart` defines, merged into `params` by name: a
    /// name two blocks (or a facet's panels) define is one param, so their
    /// fields unite and the first kind stays.
    static func collect(_ chart: VegaLiteChart, into params: inout [String: VegaLiteLinkedParam]) {
        for layer in chart.layers {
            for param in layer.params {
                var quantitative = Set<String>()
                for def in layer.encoding.values where def.field.type == .quantitative {
                    if let field = def.field.field, param.fields.contains(field) { quantitative.insert(field) }
                }
                guard var known = params[param.name] else {
                    params[param.name] = Self(kind: param.kind, fields: param.fields, quantitative: quantitative)
                    continue
                }
                for field in param.fields where !known.fields.contains(field) { known.fields.append(field) }
                known.quantitative.formUnion(quantitative)
                params[param.name] = known
            }
        }
    }
}

/// The params a ` ```csv ` or ` ```geojson ` block joins with `select=`: one
/// name, or several separated by commas (`select=scrub,lap`: a route that
/// shows the scrub's vertex and the tapped lap's stretch), as the document's
/// charts define them.
struct VegaLiteLinks: Equatable, Sendable {
    struct Link: Equatable, Sendable {
        let name: String
        let param: VegaLiteLinkedParam
    }

    /// The named params the document defines, in `select=` order.
    let joined: [Link]
    /// Names no chart of the document defines.
    let undefined: [String]

    init(select: String?, params: [String: VegaLiteLinkedParam]) {
        var joined: [Link] = [], undefined: [String] = []
        for name in (select ?? "").split(separator: ",").map(String.init) where !name.isEmpty {
            guard !joined.contains(where: { $0.name == name }), !undefined.contains(name) else { continue }
            if let param = params[name] { joined.append(Link(name: name, param: param)) } else { undefined.append(name) }
        }
        self.joined = joined
        self.undefined = undefined
    }

    var names: Set<String> { Set(joined.map(\.name)) }

    /// The one-line note a block shows for names no chart defines.
    var note: String? {
        guard !undefined.isEmpty else { return nil }
        return undefined.map { VegaLiteReason.selectionUndefined.text(["name": $0]) }.joined(separator: "; ")
    }

    /// The rows each joined selection holds, in `joined` order.
    func rows(_ rows: VegaLiteLinkedRows, in selections: VegaLiteSelections) -> [[Int]] {
        joined.map { rows.rows(in: selections[$0.name], param: $0.param) }
    }

    /// What a tap on `row` sets: every joined param from the row's fields, or
    /// each cleared when the row is already `selected`.
    func tap(row: Int, of rows: VegaLiteLinkedRows, selected: Bool) -> [String: VegaLiteSelection?] {
        var changes: [String: VegaLiteSelection?] = [:]
        for link in joined {
            if selected {
                changes[link.name] = .some(nil)
            } else if let selection = rows.selection(row: row, param: link.param) {
                changes[link.name] = selection
            }
        }
        return changes
    }
}

/// One table's rows, indexed for selections by field: what every block that
/// follows a selection matches with. A chart layer keeps one with its table
/// (`VegaLiteChart.Layer.rowIndex`), a ` ```csv ` table and a map's points and
/// vertices one each, so a scrub frame on any of them is a search, never a
/// walk over the rows.
///
/// A field's index is made the first time it is asked for and kept: its
/// numbers sorted (nearest value and range, a binary search) and its values by
/// row (exact match, Vega-Lite's loose equality: a CSV's `"9"` is `9`).
///
/// As a linked block's rows, a selection is a predicate over field names, so a
/// block reacts to the fields it has and ignores the others; a block with none
/// of them matches nothing.
final class VegaLiteLinkedRows: Equatable, @unchecked Sendable {
    let table: VegaLiteTable
    private let lock = NSLock()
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

    // MARK: Lookups

    /// The value of `field` nearest `wanted`, as its row holds it; between two
    /// as near, the lower. Nil when the field holds no number.
    func nearestValue(_ field: String, to wanted: Double) -> VegaLiteValue? {
        guard table.column(field) != nil, let row = sortedColumn(field).nearestRow(to: wanted) else { return nil }
        return value(row: row, field: field)
    }

    /// The rows whose `field` equals `value` (loose equality), ascending.
    func rows(_ field: String, equalTo value: VegaLiteValue) -> [Int] {
        guard table.column(field) != nil, let key = Self.key(value) else { return [] }
        return exactColumn(field)[key] ?? []
    }

    /// The rows whose `field` lies in the closed range (dates as epoch milliseconds), ascending.
    func rows(_ field: String, from low: Double, through high: Double) -> [Int] {
        guard table.column(field) != nil else { return [] }
        return sortedColumn(field).rows(from: low, through: high)
    }

    // MARK: Linked blocks

    /// The rows `selection` holds, ascending; none when nothing is selected.
    /// A point value on a quantitative field picks the rows holding the value
    /// nearest it (a scrub at km 18.43 marks the vertex nearest 18.43); an
    /// interval picks its closed range; any other value matches exactly.
    func rows(in selection: VegaLiteSelection?, param: VegaLiteLinkedParam) -> [Int] {
        switch selection {
        case nil:
            return []
        case .interval(let field, let low, let high)?:
            return rows(field, from: low, through: high)
        case .point(let fields)?:
            var result: [Int]?
            for (field, value) in fields.sorted(by: { $0.key < $1.key }) where table.column(field) != nil {
                var wanted = value
                if param.quantitative.contains(field), let number = Self.number(value) {
                    guard let nearest = nearestValue(field, to: number) else { return [] }
                    wanted = nearest
                }
                let rows = rows(field, equalTo: wanted)
                guard let previous = result else {
                    result = rows
                    continue
                }
                let keep = Set(rows)
                result = previous.filter { keep.contains($0) }
            }
            return result ?? []
        }
    }

    /// The selection a tap on `row` sets: the row's values of the param's
    /// fields, or for an interval the range of that one value. Nil when the
    /// row holds none of them.
    func selection(row: Int, param: VegaLiteLinkedParam) -> VegaLiteSelection? {
        guard table.rows.indices.contains(row) else { return nil }
        switch param.kind {
        case .point:
            var fields: [String: VegaLiteValue] = [:]
            for field in param.fields where table.column(field) != nil {
                let value = value(row: row, field: field)
                if !value.isNull { fields[field] = value }
            }
            return fields.isEmpty ? nil : .point(fields)
        case .interval:
            guard let field = param.fields.first, let number = Self.number(value(row: row, field: field)) else { return nil }
            return .interval(field: field, low: number, high: number)
        }
    }

    // MARK: Indexes

    /// A value as a number to order by: numbers (and numeric text) as they
    /// are, dates as epoch milliseconds, the way a temporal scale reads them.
    static func number(_ value: VegaLiteValue) -> Double? {
        if let number = value.finiteNumber { return number }
        if case .string(let text) = value { return VegaLiteDateParser.parse(text) }
        return nil
    }

    /// A value as an exact-match key: numbers and numeric text as one number,
    /// anything else as its text. Null matches nothing.
    private static func key(_ value: VegaLiteValue) -> VegaLiteValue? {
        if value.isNull { return nil }
        if let number = value.finiteNumber { return .number(number) }
        return .string(value.string)
    }

    private func sortedColumn(_ field: String) -> SortedColumn {
        lock.withLock {
            if let built = sorted[field] { return built }
            let column = table.column(field)
            let built = SortedColumn(table.rows.map { row in column.map { $0 < row.count ? row[$0] : .null } ?? .null })
            sorted[field] = built
            return built
        }
    }

    private func exactColumn(_ field: String) -> [VegaLiteValue: [Int]] {
        lock.withLock {
            if let built = exact[field] { return built }
            var built: [VegaLiteValue: [Int]] = [:]
            if let column = table.column(field) {
                for (row, values) in table.rows.enumerated() where column < values.count {
                    if let key = Self.key(values[column]) { built[key, default: []].append(row) }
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

        init(_ column: [VegaLiteValue]) {
            var pairs: [(value: Double, row: Int)] = []
            pairs.reserveCapacity(column.count)
            for (row, value) in column.enumerated() {
                if let number = VegaLiteLinkedRows.number(value) { pairs.append((number, row)) }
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
