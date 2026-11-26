import Foundation

/// One selection's value: a predicate over field names, as Vega-Lite stores
/// it. A param name is document-wide (view grammar §3), so the same value
/// tests the rows of every block that defines a param of that name.
enum VegaLiteSelection: Equatable, Sendable {
    /// `{lap: 9}`, `{km: 18.4}`: each field equals its value.
    case point([String: VegaLiteValue])
    /// `{km: [5, 8]}`: the field lies in the closed range.
    case interval(field: String, low: Double, high: Double)

    /// What is selected, in words: "lap 9 selected", "km 5 to 8 selected".
    /// A block's accessibility value, and what UI tests read.
    var summary: String {
        switch self {
        case .point(let fields):
            fields.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.string)" }.joined(separator: ", ") + " selected"
        case .interval(let field, let low, let high):
            "\(field) \(VegaLiteValue.formatNumber(low)) to \(VegaLiteValue.formatNumber(high)) selected"
        }
    }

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
///
/// Snapping and `rows` go through the table's index (`VegaLiteLinkedRows`),
/// which a chart layer keeps (`rowIndex`): a follower chart finds its rows
/// with a search per scrub frame, not a walk over the table.
struct VegaLiteSelectionMatcher: Sendable {
    private let table: VegaLiteTable
    private let index: VegaLiteLinkedRows
    private let selections: VegaLiteSelections
    /// Point values after snapping, by param name then field.
    private var targets: [String: [(field: String, column: Int?, value: VegaLiteValue)]] = [:]

    /// `index` is `table`'s, kept with it; without one, a matcher indexes
    /// the table itself (a `filter {param}` that runs once per preparation).
    init(table: VegaLiteTable, selections: VegaLiteSelections, nearest: Set<String>, index: VegaLiteLinkedRows? = nil) {
        self.table = table
        let index = index ?? VegaLiteLinkedRows(table: table)
        self.index = index
        self.selections = selections
        for (name, selection) in selections {
            guard case .point(let fields) = selection else { continue }
            targets[name] = fields.map { field, value in
                let column = table.column(field)
                guard nearest.contains(name), column != nil, let wanted = value.finiteNumber else {
                    return (field, column, value)
                }
                return (field, column, index.nearestValue(field, to: wanted) ?? value)
            }
        }
    }

    /// The rows in the selection `name`, ascending, from the index; nil for
    /// every row (nothing selected and `empty` true).
    func rows(_ name: String, empty: Bool) -> [Int]? {
        guard let selection = selections[name] else { return empty ? nil : [] }
        switch selection {
        case .point:
            guard let targets = targets[name], !targets.isEmpty,
                  targets.allSatisfy({ $0.column != nil }) else { return [] }
            var result = index.rows(targets[0].field, equalTo: targets[0].value)
            for target in targets.dropFirst() {
                let keep = Set(index.rows(target.field, equalTo: target.value))
                result = result.filter { keep.contains($0) }
            }
            return result
        case .interval(let field, let low, let high):
            return index.rows(field, from: low, through: high)
        }
    }

    /// Whether `row` is in the selection `name`; `empty` when nothing is selected.
    func test(_ name: String, empty: Bool, row: [VegaLiteValue]) -> Bool {
        guard let selection = selections[name] else { return empty }
        return Self.contains(selection, targets: targets[name], table: table, row: row)
    }

    private static func contains(
        _ selection: VegaLiteSelection,
        targets: [(field: String, column: Int?, value: VegaLiteValue)]?,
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
                  let value = VegaLiteLinkedRows.number(row[column]) else { return false }
            return value >= low && value <= high
        }
    }
}
