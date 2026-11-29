import Foundation

/// A table's rows as headline stats (`::: {.stats}`): what is measured, its
/// value now, a line of detail, and a tone. Columns are found by name (`key`,
/// `value`, `detail`, `tone`); a table without `key` and `value` columns uses
/// its first two, so any two-column file draws.
struct LiveDocumentStats: Equatable, Sendable {
    enum Tone: String, Sendable, CaseIterable {
        case neutral, accent, success, warning, danger
    }

    struct Stat: Equatable, Sendable {
        let key: String
        let value: String
        let detail: String
        let tone: Tone
    }

    /// The most stats one block draws.
    static let maxStats = 24

    let stats: [Stat]

    init(table: VegaLiteTable) {
        let names = LiveDocumentGrammar.statColumns
        let keyColumn = table.column(names[0]) ?? 0
        let valueColumn = table.column(names[1]) ?? (table.column(names[0]) == nil ? 1 : nil)
        let detailColumn = table.column(names[2])
        let toneColumn = table.column(names[3])
        func cell(_ row: [VegaLiteValue], _ column: Int?) -> String {
            guard let column, column < row.count else { return "" }
            return row[column].string
        }
        stats = table.rows.prefix(Self.maxStats).map { row in
            Stat(
                key: cell(row, keyColumn),
                value: cell(row, valueColumn),
                detail: cell(row, detailColumn),
                tone: Tone(rawValue: cell(row, toneColumn)) ?? .neutral
            )
        }
    }
}
