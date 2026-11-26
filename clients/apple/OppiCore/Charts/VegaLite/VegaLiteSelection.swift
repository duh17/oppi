import Foundation

/// One selection's value: a predicate over field names, as Vega-Lite stores
/// it. A param name is document-wide (view grammar §3), so the same value
/// tests the rows of every block that defines a param of that name.
enum VegaLiteSelection: Equatable, Sendable {
    /// `{lap: 9}`, `{km: 18.4}`: each field equals its value.
    case point([String: VegaLiteValue])
    /// `{km: [5, 8]}`: the field lies in the closed range.
    case interval(field: String, low: Double, high: Double)

    /// A stable text form, for cache keys.
    var signature: String {
        switch self {
        case .point(let fields):
            fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.string)" }.joined(separator: ",")
        case .interval(let field, let low, let high):
            "\(field)=[\(low),\(high)]"
        }
    }
}

/// Every selection set in one document, by param name. A name that is
/// absent is an empty selection.
typealias VegaLiteSelections = [String: VegaLiteSelection]

/// Tests one table's rows against the document's selections.
///
/// A point selection from another block may name a value this table does
/// not hold: a scrub at km 18.43 on the pace chart and an HR chart sampled
/// at other distances. Where this chart defines the param with `nearest`,
/// a numeric value snaps to the table's nearest value of that field, so the
/// HR chart marks its row nearest 18.43. Other values match exactly
/// (Vega-Lite's loose equality, so a CSV's `"9"` matches `9`).
struct VegaLiteSelectionMatcher: Sendable {
    private let table: VegaLiteTable
    private let selections: VegaLiteSelections
    /// Point values after snapping, by param name then field.
    private var targets: [String: [(column: Int?, value: VegaLiteValue)]] = [:]

    init(table: VegaLiteTable, selections: VegaLiteSelections, nearest: Set<String>) {
        self.table = table
        self.selections = selections
        for (name, selection) in selections {
            guard case .point(let fields) = selection else { continue }
            targets[name] = fields.map { field, value in
                let column = table.column(field)
                guard nearest.contains(name), let column, let wanted = value.finiteNumber else {
                    return (column, value)
                }
                return (column, Self.nearestValue(to: wanted, column: column, in: table) ?? value)
            }
        }
    }

    /// Whether `row` is in the selection `name`; `empty` when nothing is selected.
    func test(_ name: String, empty: Bool, row: [VegaLiteValue]) -> Bool {
        guard let selection = selections[name] else { return empty }
        return Self.contains(selection, targets: targets[name], table: table, row: row)
    }

    /// `test` for one param with its lookups done once, for a scan of every row.
    func rowTest(_ name: String, empty: Bool) -> ([VegaLiteValue]) -> Bool {
        guard let selection = selections[name] else { return { _ in empty } }
        let fields = targets[name]
        return { [table] row in Self.contains(selection, targets: fields, table: table, row: row) }
    }

    private static func contains(
        _ selection: VegaLiteSelection,
        targets: [(column: Int?, value: VegaLiteValue)]?,
        table: VegaLiteTable,
        row: [VegaLiteValue]
    ) -> Bool {
        switch selection {
        case .point:
            guard let targets, !targets.isEmpty else { return false }
            return targets.allSatisfy { target in
                guard let column = target.column, column < row.count else { return false }
                return VegaLiteValue.looseEquals(row[column], target.value)
            }
        case .interval(let field, let low, let high):
            guard let column = table.column(field), column < row.count,
                  let value = rangeNumber(row[column]) else { return false }
            return value >= low && value <= high
        }
    }

    /// The column's value nearest `wanted`; one pass, ties to the first.
    private static func nearestValue(to wanted: Double, column: Int, in table: VegaLiteTable) -> VegaLiteValue? {
        var best: VegaLiteValue?
        var bestDistance = Double.infinity
        for row in table.rows where column < row.count {
            guard let number = row[column].finiteNumber else { continue }
            let distance = abs(number - wanted)
            if distance < bestDistance {
                bestDistance = distance
                best = row[column]
            }
        }
        return best
    }

    /// A row value as a number for a range test: numbers as they are, dates
    /// (text) as epoch milliseconds, the way a temporal scale reads them.
    private static func rangeNumber(_ value: VegaLiteValue) -> Double? {
        if let number = value.finiteNumber { return number }
        if case .string(let text) = value { return VegaLiteDateParser.parse(text) }
        return nil
    }
}
