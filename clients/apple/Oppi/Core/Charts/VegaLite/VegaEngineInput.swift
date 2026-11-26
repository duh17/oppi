import Foundation

/// A spec outside the native subset as the Vega engine takes it: every data
/// source inline, read through the same loader as a native chart
/// (`VegaLiteChartLoader`), so the engine never reads a file or the network.
///
/// A `data` object anywhere in the spec (a layer, a concat or facet view, a
/// `lookup`'s `from`) is rewritten: a `url` becomes its file's rows, a `name`
/// the message's ` ```csv id=NAME ` fence unless the spec's own `datasets`
/// holds it. CSV and TSV rows go to Vega as CSV text, so Vega types their
/// columns exactly as it types a file it loads; JSON rows go as values.
///
/// Rows a spec makes count too: a `sequence` generator toward the row cap,
/// and the transforms that emit rows by a parameter (`density` steps,
/// `quantile` step) are clamped to `generatedRows`. `sequence()` in an
/// expression is capped in the engine itself (`VegaEngineBridge.js`).
struct VegaEngineInput {
    /// Most rows a `density` or `quantile` transform may emit per group.
    static let generatedRows = 1_000

    private let root: [String: Any]
    /// The files the spec reads, in order of first use.
    let requests: [VegaLiteChart.DataRequest]

    init(code: String) throws(VegaLiteFailure) {
        guard let data = code.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw .invalid(VegaLiteReason.invalidJSON.text())
        }
        self.root = root
        var requests: [VegaLiteChart.DataRequest] = []
        var failure: VegaLiteFailure?
        Self.visitData(root) { data in
            guard failure == nil, let url = data["url"] as? String else { return }
            if Self.isRemote(url) {
                failure = .outside(VegaLiteReason.notLocalFile.text(["url": url]))
                return
            }
            let request = Self.request(url: url, format: data["format"] as? [String: Any])
            if !requests.contains(request) { requests.append(request) }
        }
        if let failure { throw failure }
        self.requests = requests
    }

    /// The spec with its data inline, as JSON text; `tables` holds each
    /// request's rows, keyed by its `url`.
    func spec(tables: [String: VegaLiteTable], named: VegaLiteNamedData) throws(VegaLiteFailure) -> String {
        let datasets = root["datasets"] as? [String: Any] ?? [:]
        var rows = datasets.values.reduce(0) { $0 + Self.rowCount($1) }
        var failure: VegaLiteFailure?
        let rewritten = Self.rewriteData(root) { data in
            guard failure == nil else { return data }
            let format = data["format"] as? [String: Any] ?? [:]
            var parse: [String: Any] = [:]
            if let given = format["parse"] { parse["parse"] = given }
            if let url = data["url"] as? String {
                let request = Self.request(url: url, format: format)
                guard let table = tables[url] else {
                    failure = .unavailable(VegaLiteReason.fileUnreadable.text(["file": VegaLiteTable.fileName(url)]))
                    return data
                }
                rows += table.count
                if request.type == "json" {
                    return ["values": Self.objects(table), "format": parse]
                }
                return ["values": Self.csv(table), "format": parse.merging(["type": "csv"]) { $1 }]
            }
            if let name = data["name"] as? String, datasets[name] == nil {
                if named.duplicates.contains(name) {
                    failure = .invalid(VegaLiteReason.namedDataDuplicate.text(["name": name]))
                    return data
                }
                guard let fence = named.sources[name] else {
                    failure = .invalid(VegaLiteReason.namedDataMissing.text(["name": name]))
                    return data
                }
                rows += Self.rowCount(fence.text) - 1
                return ["values": fence.text, "format": parse.merging(["type": fence.language]) { $1 }]
            }
            if let values = data["values"] { rows += Self.rowCount(values) }
            if let sequence = data["sequence"] as? [String: Any] { rows += Self.sequenceCount(sequence) }
            return data
        }
        if let failure { throw failure }
        guard rows <= VegaEngine.maxRows else {
            throw .tooLarge(VegaLiteReason.engineTooManyRows.text([
                "rows": VegaLiteReason.rows(rows), "cap": VegaLiteReason.rows(VegaEngine.maxRows),
            ]))
        }
        guard let data = try? JSONSerialization.data(withJSONObject: Self.clampGenerators(rewritten)) else {
            throw .invalid(VegaLiteReason.invalidJSON.text())
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Walking the spec

    /// Calls `visit` with every `data` object, at any depth. Inline values
    /// and datasets are data, not spec, and are not walked.
    private static func visitData(_ node: Any, _ visit: ([String: Any]) -> Void) {
        if let object = node as? [String: Any] {
            if let data = object["data"] as? [String: Any] { visit(data) }
            for (key, value) in object where key != "values" && key != "datasets" && key != "data" {
                visitData(value, visit)
            }
        } else if let array = node as? [Any] {
            for value in array { visitData(value, visit) }
        }
    }

    private static func rewriteData(_ node: Any, _ rewrite: ([String: Any]) -> [String: Any]) -> Any {
        if var object = node as? [String: Any] {
            for (key, value) in object where key != "values" && key != "datasets" {
                if key == "data", let data = value as? [String: Any] {
                    object[key] = rewrite(data)
                } else {
                    object[key] = rewriteData(value, rewrite)
                }
            }
            return object
        }
        if let array = node as? [Any] { return array.map { rewriteData($0, rewrite) } }
        return node
    }

    /// A URL with a scheme other than `file:` names something off the device.
    private static func isRemote(_ url: String) -> Bool {
        guard let colon = url.firstIndex(of: ":") else { return false }
        let scheme = url[..<colon]
        return scheme.count > 1 && scheme.allSatisfy(\.isLetter) && scheme.lowercased() != "file"
    }

    private static func request(url: String, format: [String: Any]?) -> VegaLiteChart.DataRequest {
        var dataFormat = VegaLiteSpec.DataFormat()
        dataFormat.type = format?["type"] as? String
        dataFormat.property = format?["property"] as? String
        dataFormat.delimiter = format?["delimiter"] as? String
        if let parse = format?["parse"] as? [String: Any] {
            for (field, type) in parse { dataFormat.parse[field] = type as? String ?? "" }
        }
        return VegaLiteChart.DataRequest(url: url, type: VegaLiteTable.formatType(path: url, format: dataFormat), format: dataFormat)
    }

    /// Values a `{"start", "stop", "step"}` sequence makes (held to a billion so
    /// sums cannot overflow); past the cap when they cannot be counted.
    private static func sequenceCount(_ sequence: [String: Any]) -> Int {
        let most = 1_000_000_000.0
        let start = (sequence["start"] as? NSNumber)?.doubleValue ?? 0
        let step = (sequence["step"] as? NSNumber)?.doubleValue ?? 1
        guard let stop = (sequence["stop"] as? NSNumber)?.doubleValue, step != 0 else { return VegaEngine.maxRows + 1 }
        let count = ((stop - start) / step).rounded(.up)
        return Int(count.isFinite ? min(max(count, 0), most) : most)
    }

    /// The spec with the row-emitting parameters of `density` and `quantile`
    /// transforms held to `generatedRows`, at any depth.
    private static func clampGenerators(_ node: Any) -> Any {
        if var object = node as? [String: Any] {
            if object["density"] != nil {
                for key in ["steps", "minsteps", "maxsteps"] {
                    if let value = (object[key] as? NSNumber)?.doubleValue, value > Double(generatedRows) { object[key] = generatedRows }
                }
            }
            if object["quantile"] != nil {
                let least = 1 / Double(generatedRows)
                if let step = (object["step"] as? NSNumber)?.doubleValue, step < least { object["step"] = least }
                if let probs = object["probs"] as? [Any], probs.count > generatedRows { object["probs"] = Array(probs.prefix(generatedRows)) }
            }
            for (key, value) in object where key != "values" && key != "datasets" {
                object[key] = clampGenerators(value)
            }
            return object
        }
        if let array = node as? [Any] { return array.map(clampGenerators) }
        return node
    }

    private static func rowCount(_ values: Any) -> Int {
        if let array = values as? [Any] { return array.count }
        if let text = values as? String { return text.split(whereSeparator: \.isNewline).count }
        return 0
    }

    // MARK: Rows

    /// A delimited file's rows (text cells, as `readTable` keeps them) as CSV.
    static func csv(_ table: VegaLiteTable) -> String {
        var text = table.fields.map(quoted).joined(separator: ",")
        for row in table.rows {
            text += "\n"
            text += row.map { cell -> String in
                switch cell {
                case .null: ""
                case .string(let value): quoted(value)
                default: quoted(cell.string)
                }
            }.joined(separator: ",")
        }
        return text
    }

    private static func quoted(_ value: String) -> String {
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// A JSON file's rows as JSON objects.
    private static func objects(_ table: VegaLiteTable) -> [[String: Any]] {
        table.rows.map { row in
            var object: [String: Any] = [:]
            for (index, field) in table.fields.enumerated() where index < row.count {
                object[field] = json(row[index])
            }
            return object
        }
    }

    private static func json(_ value: VegaLiteValue) -> Any {
        switch value {
        case .null: NSNull()
        case .bool(let flag): flag
        case .number(let number): number.isFinite ? number : NSNull()
        case .string(let text): text
        case .array(let items): items.map(json)
        }
    }
}
