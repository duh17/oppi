import Foundation

/// The client's own limits (view grammar §7.7). They hold even when a
/// producer ignores every rule: a file over its load cap is never parsed,
/// parsing and transforms stop at the time budget, and layers over their mark
/// caps say so instead of drawing.
enum VegaLiteBudget {
    static let csvBytes = 5 * 1024 * 1024
    static let jsonBytes = 2 * 1024 * 1024
    static let viewBytes = 128 * 1024 * 1024
    static let parsedRows = 100_000
    static let inlineRows = 200
    /// Parse + transforms, measured from the first byte parsed.
    static let preparationSeconds: Double = 1
    /// Line and area points per pixel column of the plot (min-max reduction).
    static let linePointsPerColumn = 2

    static func markCap(_ type: VegaLiteSpec.MarkType) -> Int? {
        switch type {
        case .line, .area: nil // reduced to the pixel budget instead
        case .point, .circle, .square: 10_000
        case .bar, .rect, .rule, .tick: 5_000
        case .text: 500
        case .arc: 500
        }
    }

    static func describeBytes(_ count: Int) -> String {
        if count >= 1024 * 1024 { return String(format: "%.1f MB", Double(count) / 1_048_576) }
        if count >= 1024 { return "\(count / 1024) KB" }
        return "\(count) bytes"
    }
}

/// Why a block draws its card instead of a chart.
enum VegaLiteFailure: Error, Equatable, Sendable {
    /// Broken for every renderer (bad JSON, a missing field name).
    case invalid(String)
    /// Valid Vega-Lite outside the native subset.
    case outside(String)
    /// Over a load, row, mark, or time budget.
    case tooLarge(String)
    /// A data file could not be read.
    case unavailable(String)
    /// The chart engine is still running a chart that went over its budget.
    case busy(String)

    var reason: String {
        switch self {
        case .invalid(let text), .outside(let text), .tooLarge(let text), .unavailable(let text), .busy(let text): text
        }
    }
}

/// Stops preparation at the time budget. Checked every few thousand rows, so
/// a pathological file costs at most one budget of CPU before its card shows.
struct VegaLiteDeadline: Sendable {
    let limit: Date
    let isCancelled: @Sendable () -> Bool

    init(seconds: Double = VegaLiteBudget.preparationSeconds, isCancelled: @escaping @Sendable () -> Bool = { false }) {
        limit = Date().addingTimeInterval(seconds)
        self.isCancelled = isCancelled
    }

    func check() throws(VegaLiteFailure) {
        if isCancelled() { throw .tooLarge("cancelled") }
        if Date() > limit {
            throw .tooLarge("took longer than \(VegaLiteBudget.preparationSeconds.formatted()) s to prepare")
        }
    }
}

/// A named inline data fence (` ```csv id=rows `) as the document wrote it.
struct VegaLiteNamedSource: Equatable, Sendable {
    /// The fence language, which is also the format its text parses as (`csv`, `tsv`).
    let language: String
    let text: String
}

/// A message's named inline data. Resolution is document-scoped and order-independent: a chart
/// reads `"data": {"name": "rows"}` from a fence anywhere in the same message.
struct VegaLiteNamedData: Equatable, Sendable {
    private(set) var sources: [String: VegaLiteNamedSource] = [:]
    /// Names two fences share. A chart cannot tell which one it means, so both stay unread.
    private(set) var duplicates: Set<String> = []

    var isEmpty: Bool { sources.isEmpty }

    subscript(name: String) -> VegaLiteNamedSource? { sources[name] }

    mutating func add(_ source: VegaLiteNamedSource, name: String) {
        if sources[name] != nil { duplicates.insert(name) } else { sources[name] = source }
    }
}

/// Rows of one data source, column-major by name and row-major in storage.
/// Transforms append columns; every row has every column.
struct VegaLiteTable: Equatable, Sendable {
    private(set) var fields: [String]
    private var index: [String: Int]
    var rows: [[VegaLiteValue]]

    init(fields: [String] = [], rows: [[VegaLiteValue]] = []) {
        self.fields = fields
        index = Dictionary(fields.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        self.rows = rows
    }

    var count: Int { rows.count }

    func column(_ name: String) -> Int? { index[name] }

    func value(_ row: [VegaLiteValue], _ name: String) -> VegaLiteValue {
        guard let i = index[name], i < row.count else { return .null }
        return row[i]
    }

    /// Adds `name` (or reuses it) and returns its column.
    mutating func ensureField(_ name: String) -> Int {
        if let existing = index[name] { return existing }
        fields.append(name)
        index[name] = fields.count - 1
        for i in rows.indices { rows[i].append(.null) }
        return fields.count - 1
    }

    func lookup(_ row: [VegaLiteValue]) -> (String) -> VegaLiteValue {
        { name in self.value(row, name) }
    }

    // MARK: Loading

    /// csv, tsv, or json, from the format or the file's extension.
    static func formatType(path: String, format: VegaLiteSpec.DataFormat) -> String {
        if let type = format.type?.lowercased() { return type == "dsv" ? "csv" : type }
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "tsv", "tab": return "tsv"
        case "json": return "json"
        default: return "csv"
        }
    }

    /// Parses file bytes under the load caps. Cells stay text unless `parse`
    /// names a type for the field: a CSV column's type comes from how the spec
    /// encodes it, never from guessing (view grammar §6).
    static func load(
        bytes: Data,
        path: String,
        format: VegaLiteSpec.DataFormat,
        parse: [String: String],
        deadline: VegaLiteDeadline
    ) throws(VegaLiteFailure) -> VegaLiteTable {
        let type = formatType(path: path, format: format)
        let cap = type == "json" ? VegaLiteBudget.jsonBytes : VegaLiteBudget.csvBytes
        guard bytes.count <= cap else {
            throw .tooLarge(VegaLiteReason.fileTooLarge.text([
                "file": fileName(path),
                "size": VegaLiteBudget.describeBytes(bytes.count),
                "cap": VegaLiteBudget.describeBytes(cap),
                "type": type.uppercased(),
            ]))
        }
        try deadline.check()
        var table: VegaLiteTable
        switch type {
        case "json":
            table = try loadJSON(bytes, path: path, property: format.property)
        case "csv", "tsv":
            let separator: UInt8 = type == "tsv" ? 9 : (format.delimiter?.utf8.first ?? 44)
            table = try parseDelimited(bytes, separator: separator, path: path, deadline: deadline)
        default:
            throw .outside("reads `\(type)` data")
        }
        try deadline.check()
        table.applyParse(parse, deadline: deadline)
        try deadline.check()
        return table
    }

    /// RFC 4180 over UTF-8 bytes: quoted fields, doubled quotes, CRLF. Stops
    /// at the row cap and checks the deadline as it goes, so a pathological
    /// file costs at most one budget before its card shows.
    private static func parseDelimited(
        _ bytes: Data,
        separator: UInt8,
        path: String,
        deadline: VegaLiteDeadline
    ) throws(VegaLiteFailure) -> VegaLiteTable {
        var records: [[VegaLiteValue]] = []
        var record: [VegaLiteValue] = []
        var field: [UInt8] = []
        var inQuotes = false
        var fieldStarted = false
        func pushField() {
            record.append(.string(String(decoding: field, as: UTF8.self)))
            field.removeAll(keepingCapacity: true)
            fieldStarted = false
        }
        func pushRecord() throws(VegaLiteFailure) {
            pushField()
            if !(record.count == 1 && record[0] == .string("")) { records.append(record) }
            record.removeAll(keepingCapacity: true)
            if records.count & 4095 == 0 { try deadline.check() }
            if records.count > VegaLiteBudget.parsedRows + 1 {
                throw .tooLarge(VegaLiteReason.fileTooManyRows.text([
                    "file": fileName(path),
                    "rows": VegaLiteReason.rows(records.count - 1),
                    "cap": VegaLiteReason.rows(VegaLiteBudget.parsedRows),
                ]))
            }
        }
        var start = bytes.startIndex
        // Skip a UTF-8 byte-order mark.
        if bytes.count >= 3, bytes[start] == 0xEF, bytes[start + 1] == 0xBB, bytes[start + 2] == 0xBF { start += 3 }
        var index = start
        while index < bytes.endIndex {
            let byte = bytes[index]
            index += 1
            if inQuotes {
                if byte == 34 {
                    if index < bytes.endIndex, bytes[index] == 34 {
                        field.append(34)
                        index += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(byte)
                }
                continue
            }
            switch byte {
            case 34 where field.isEmpty && !fieldStarted:
                inQuotes = true
                fieldStarted = true
            case separator:
                pushField()
            case 10:
                try pushRecord()
            case 13:
                if index < bytes.endIndex, bytes[index] == 10 { index += 1 }
                try pushRecord()
            default:
                field.append(byte)
                fieldStarted = true
            }
        }
        if !field.isEmpty || !record.isEmpty || fieldStarted { try pushRecord() }
        guard let header = records.first else { return VegaLiteTable() }
        let fields = header.map(\.string)
        let width = fields.count
        let rows = records.dropFirst().map { row -> [VegaLiteValue] in
            if row.count == width { return row }
            return row.count > width ? Array(row.prefix(width)) : row + Array(repeating: .string(""), count: width - row.count)
        }
        return VegaLiteTable(fields: fields, rows: rows)
    }

    private static func loadJSON(_ bytes: Data, path: String, property: String?) throws(VegaLiteFailure) -> VegaLiteTable {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed])
        } catch {
            throw .invalid("\(fileName(path)) is not valid JSON")
        }
        var root = object
        if let property {
            for key in property.split(separator: ".") {
                guard let dict = root as? [String: Any], let next = dict[String(key)] else {
                    throw .invalid("\(fileName(path)) has no `\(property)`")
                }
                root = next
            }
        }
        guard let items = root as? [Any] else { throw .invalid("\(fileName(path)) is not an array of rows") }
        guard items.count <= VegaLiteBudget.parsedRows else {
            throw .tooLarge(VegaLiteReason.fileTooManyRows.text([
                "file": fileName(path),
                "rows": VegaLiteReason.rows(items.count),
                "cap": VegaLiteReason.rows(VegaLiteBudget.parsedRows),
            ]))
        }
        return fromRows(items.map(jsonValue))
    }

    /// Rows from JSON objects (or scalars, which Vega wraps as `data`).
    static func fromRows(_ objects: [[(String, VegaLiteValue)]?]) -> VegaLiteTable {
        var fields: [String] = []
        var seen = Set<String>()
        for object in objects {
            for (key, _) in object ?? [("data", .null)] where !seen.contains(key) {
                seen.insert(key)
                fields.append(key)
            }
        }
        var table = VegaLiteTable(fields: fields)
        table.rows = objects.map { object in
            var row = Array(repeating: VegaLiteValue.null, count: fields.count)
            for (key, value) in object ?? [] {
                if let i = table.column(key) { row[i] = value }
            }
            return row
        }
        return table
    }

    static func fromInline(_ values: [OrderedJSON], parse: [String: String]) -> VegaLiteTable {
        var table = fromRows(values.map { item -> [(String, VegaLiteValue)]? in
            if case .object(let fields) = item { return fields.map { ($0.key, $0.value.value) } }
            return [("data", item.value)]
        })
        table.applyParse(parse, deadline: VegaLiteDeadline(seconds: .infinity))
        return table
    }

    private static func jsonValue(_ any: Any) -> [(String, VegaLiteValue)]? {
        if let dict = any as? [String: Any] {
            return dict.sorted { $0.key < $1.key }.map { ($0.key, scalar($0.value)) }
        }
        return [("data", scalar(any))]
    }

    private static func scalar(_ any: Any) -> VegaLiteValue {
        switch any {
        case is NSNull: return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            return .number(number.doubleValue)
        case let text as String: return .string(text)
        case let items as [Any]: return .array(items.map(scalar))
        default: return .null
        }
    }

    /// Vega's type parsers: `number` and `integer` (text that is not a number
    /// is NaN), `boolean`, and `date` (milliseconds, NaN when unparseable).
    /// Blank cells are null for every type.
    mutating func applyParse(_ parse: [String: String], deadline: VegaLiteDeadline) {
        for (field, type) in parse {
            guard let column = index[field] else { continue }
            for i in rows.indices {
                let value = rows[i][column]
                rows[i][column] = Self.parsed(value, as: type)
            }
        }
    }

    static func parsed(_ value: VegaLiteValue, as type: String) -> VegaLiteValue {
        switch value {
        case .null: return .null
        case .string(let text) where text.isEmpty: return .null
        default: break
        }
        switch type {
        case "number", "integer":
            if case .number = value { return value }
            return .number(value.number)
        case "boolean":
            if case .bool = value { return value }
            let text = value.string.lowercased()
            return .bool(!(text == "false" || text == "0" || text.isEmpty))
        case "date":
            switch value {
            case .number: return value
            case .string(let text): return VegaLiteDateParser.parse(text).map { .number($0) } ?? .number(.nan)
            default: return .number(.nan)
            }
        case "string":
            return .string(value.string)
        default:
            return value
        }
    }

    static func fileName(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }
}
