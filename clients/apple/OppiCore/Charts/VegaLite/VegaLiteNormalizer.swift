import Foundation

/// Vega-Lite's own rewrites, run on a spec's JSON before `VegaLiteSpec`
/// parses it, so the parser reads only views, layers, facets and concats:
///
/// - `repeat` becomes a concat of its `spec` with each `{"repeat": ...}`
///   field filled in (a `layer` repeat becomes layers).
/// - `row`, `column` and `facet` encodings become a facet of the rest of the
///   view, as Vega-Lite's faceted-unit normalizer does.
/// - `errorbar` and `errorband` become the aggregate, the calculations and
///   the rule, tick, area, rect and line layers Vega-Lite expands them into
///   (`compositemark/errorbar.ts`), with the same field names and tooltips.
enum VegaLiteNormalizer {
    typealias Issue = VegaLiteSpec.Issue

    static func normalize(_ json: OrderedJSON) throws(Issue) -> OrderedJSON {
        guard case .object = json else { return json }
        var json = json
        if json["repeat"] != nil { json = try repeated(json) }
        if let type = json["mark"].flatMap({ $0.stringValue ?? $0["type"]?.stringValue }),
           VegaLiteSubset.compositeMarks.contains(type) {
            json = try errorMark(json, kind: type)
        }
        json = facetFromEncoding(json)
        guard case .object(let fields) = json else { return json }
        var normalized: [OrderedJSON.Field] = []
        for field in fields {
            switch field.key {
            case "layer":
                // A composite mark groups by every field it encodes, inherited ones too, so
                // it takes its parent's encoding first, as Vega-Lite pushes encoding down.
                guard case .array(let items) = field.value else { normalized.append(field); continue }
                let inherited = json["encoding"]
                normalized.append(.init(key: field.key, value: .array(try items.map { item throws(Issue) in
                    try normalize(inheriting(inherited, into: item))
                })))
            case "concat", "hconcat", "vconcat":
                guard case .array(let items) = field.value else { normalized.append(field); continue }
                normalized.append(.init(key: field.key, value: .array(try items.map { item throws(Issue) in try normalize(item) })))
            case "spec":
                normalized.append(.init(key: field.key, value: try normalize(field.value)))
            default:
                normalized.append(field)
            }
        }
        return .object(normalized)
    }

    /// `layer` with `encoding` under its own, when it is a composite mark.
    private static func inheriting(_ encoding: OrderedJSON?, into layer: OrderedJSON) -> OrderedJSON {
        guard case .object(let parent)? = encoding,
              let type = layer["mark"].flatMap({ $0.stringValue ?? $0["type"]?.stringValue }),
              VegaLiteSubset.compositeMarks.contains(type) else { return layer }
        var merged = OrderedJSON.object(parent)
        if case .object(let own)? = layer["encoding"] {
            for field in own { merged = merged.setting(field.key, field.value) }
        }
        return layer.setting("encoding", merged)
    }

    // MARK: Repeat

    private static func repeated(_ json: OrderedJSON) throws(Issue) -> OrderedJSON {
        guard let spec = json["spec"], case .object = spec else { throw .invalid("repeat needs a `spec`") }
        let outer = json.removing(["repeat", "spec"])
        switch json["repeat"] {
        case .array(let items)?:
            let fields = items.compactMap(\.stringValue)
            return outer.setting("concat", .array(fields.map { substitute(spec, kind: "repeat", field: $0) }))
        case .object?:
            let repeatJSON = json["repeat"]
            func list(_ key: String) -> [String] {
                guard case .array(let items)? = repeatJSON?[key] else { return [] }
                return items.compactMap(\.stringValue)
            }
            let rows = list("row"), columns = list("column"), layers = list("layer")
            var base = spec
            if !layers.isEmpty {
                base = .object([.init(key: "layer", value: .array(layers.map { substitute(spec, kind: "layer", field: $0) }))])
            }
            guard !rows.isEmpty || !columns.isEmpty else {
                guard case .object(let fields) = base else { return outer }
                var merged = outer
                for field in fields { merged = merged.setting(field.key, field.value) }
                return merged
            }
            var children: [OrderedJSON] = []
            for row in rows.isEmpty ? [nil] : rows.map(Optional.some) {
                for column in columns.isEmpty ? [nil] : columns.map(Optional.some) {
                    var child = base
                    if let row { child = substitute(child, kind: "row", field: row) }
                    if let column { child = substitute(child, kind: "column", field: column) }
                    children.append(child)
                }
            }
            return outer
                .setting("concat", .array(children))
                .setting("columns", .number(String(max(columns.count, 1))))
        default:
            throw .invalid("repeat must be a list of fields or an object")
        }
    }

    /// `json` with every `{"repeat": kind}` replaced by `field`.
    private static func substitute(_ json: OrderedJSON, kind: String, field: String) -> OrderedJSON {
        switch json {
        case .object(let fields):
            if fields.count == 1, fields[0].key == "repeat", fields[0].value.stringValue == kind { return .string(field) }
            return .object(fields.map { .init(key: $0.key, value: substitute($0.value, kind: kind, field: field)) })
        case .array(let items):
            return .array(items.map { substitute($0, kind: kind, field: field) })
        default:
            return json
        }
    }

    // MARK: Facet channels

    private static let facetChannels = ["row", "column", "facet"]

    private static func facetFromEncoding(_ json: OrderedJSON) -> OrderedJSON {
        guard case .object(let channels)? = json["encoding"],
              channels.contains(where: { facetChannels.contains($0.key) }) else { return json }
        var facet: OrderedJSON
        var columns: OrderedJSON?
        if let wrap = json["encoding"]?["facet"] {
            facet = wrap.removing(["columns"])
            columns = wrap["columns"]
        } else {
            facet = .object([])
            for key in ["row", "column"] {
                if let def = json["encoding"]?[key] { facet = facet.setting(key, def) }
            }
        }
        let innerKeys = ["mark", "width", "height", "params", "projection", "view"]
        var inner = OrderedJSON.object([])
        for key in innerKeys {
            if let value = json[key] { inner = inner.setting(key, value) }
        }
        inner = inner.setting("encoding", .object(channels.filter { !facetChannels.contains($0.key) }))
        var outer = json.removing(innerKeys + ["encoding"]).setting("facet", facet).setting("spec", inner)
        if let columns { outer = outer.setting("columns", columns) }
        return outer
    }

    // MARK: Error bars and bands

    /// The layers of an `errorbar` or `errorband` (`kind`), as Vega-Lite's
    /// normalizer writes them for raw values (an aggregate by every other
    /// encoded field) and for a given lower and upper (`y` and `y2`).
    private static func errorMark(_ json: OrderedJSON, kind: String) throws(Issue) -> OrderedJSON {
        let markJSON = json["mark"] ?? .null
        let markDef: OrderedJSON = markJSON.stringValue.map { .object([.init(key: "type", value: .string($0))]) } ?? markJSON
        guard case .object(let channels)? = json["encoding"] else { throw .invalid("\(kind) needs an encoding") }
        for channel in channels where channel.key.hasSuffix("Error") || channel.key.hasSuffix("Error2") {
            throw .outside("uses the `\(channel.key)` channel")
        }
        let encoding = json["encoding"] ?? .null
        func isContinuous(_ def: OrderedJSON?) -> Bool {
            guard let def, def["field"] != nil || def["datum"] != nil else { return false }
            let type = def["type"]?.stringValue
            return type == "quantitative" || type == "temporal" || (type == nil && def["aggregate"] != nil)
        }
        let x = encoding["x"], y = encoding["y"]
        let upperLower = encoding["x2"] != nil || encoding["y2"] != nil
        let orient: String
        if let written = markDef["orient"]?.stringValue {
            orient = written
        } else if upperLower {
            orient = encoding["x2"] != nil ? "horizontal" : "vertical"
        } else if isContinuous(x), isContinuous(y) {
            let xAggregate = x?["aggregate"]?.stringValue, yAggregate = y?["aggregate"]?.stringValue
            if xAggregate == kind, yAggregate == nil {
                orient = "horizontal"
            } else if yAggregate == nil, xAggregate == nil, y?["type"]?.stringValue == "temporal", x?["type"]?.stringValue != "temporal" {
                orient = "horizontal"
            } else {
                orient = "vertical"
            }
        } else if isContinuous(x) {
            orient = "horizontal"
        } else if isContinuous(y) {
            orient = "vertical"
        } else {
            throw .invalid("\(kind) needs a quantitative x or y")
        }
        let axis = orient == "vertical" ? "y" : "x"
        guard let continuous = encoding[axis]?.removing(["aggregate"]), let field = continuous["field"]?.stringValue else {
            throw .invalid("\(kind) needs a field on \(axis)")
        }
        let fieldTitle = continuous["title"]?.stringValue ?? field
        let quoted = { (name: String) in "datum[\"\(name)\"]" }

        var transforms: [OrderedJSON] = []
        if case .array(let outerTransforms)? = json["transform"] { transforms = outerTransforms }
        // The other channels group the rows; a time unit is computed first, as Vega-Lite extracts it.
        var shared: [OrderedJSON.Field] = []
        var groupby: [String] = []
        for channel in channels where ![axis, axis + "2", "tooltip"].contains(channel.key) {
            var def = channel.value
            if let unit = def["timeUnit"], let source = def["field"]?.stringValue {
                let unitName = unit.stringValue ?? unit["unit"]?.stringValue ?? ""
                let derived = "\(unitName)_\(source)"
                transforms.append(.object([
                    .init(key: "timeUnit", value: unit), .init(key: "field", value: .string(source)), .init(key: "as", value: .string(derived)),
                ]))
                def = def.removing(["timeUnit"]).setting("field", .string(derived)).setting("type", .string("temporal"))
            }
            if def["bin"] != nil, def["bin"] != .bool(false) { throw .outside("bins the groups of an \(kind)") }
            if let name = def["field"]?.stringValue, def["aggregate"] == nil, !groupby.contains(name) { groupby.append(name) }
            shared.append(.init(key: channel.key, value: def))
        }

        var summary: [(prefix: String, title: String)] = []
        func aggregateOp(_ op: String, _ name: String) -> OrderedJSON {
            .object([.init(key: "op", value: .string(op)), .init(key: "field", value: .string(field)), .init(key: "as", value: .string(name))])
        }
        func calculate(_ expression: String, _ name: String) -> OrderedJSON {
            .object([.init(key: "calculate", value: .string(expression)), .init(key: "as", value: .string(name))])
        }
        if upperLower {
            guard let upper = encoding[axis + "2"]?["field"]?.stringValue else { throw .invalid("\(kind) needs a field on \(axis)2") }
            transforms.append(calculate(quoted(upper), "upper_\(field)"))
            transforms.append(calculate(quoted(field), "lower_\(field)"))
        } else {
            let extent = markDef["extent"]?.stringValue ?? "stderr"
            guard VegaLiteSubset.errorExtents.contains(extent) else { throw .invalid("\(kind) extent `\(extent)`") }
            var ops: [OrderedJSON] = []
            var calculates: [OrderedJSON] = []
            switch extent {
            case "stderr", "stdev":
                ops = [aggregateOp(extent, "extent_\(field)"), aggregateOp("mean", "center_\(field)")]
                calculates = [
                    calculate("\(quoted("center_\(field)")) + \(quoted("extent_\(field)"))", "upper_\(field)"),
                    calculate("\(quoted("center_\(field)")) - \(quoted("extent_\(field)"))", "lower_\(field)"),
                ]
                summary = [("center_", "Mean of \(fieldTitle)"), ("upper_", "Mean + \(extent) of \(fieldTitle)"), ("lower_", "Mean - \(extent) of \(fieldTitle)")]
            case "ci":
                ops = [aggregateOp("ci0", "lower_\(field)"), aggregateOp("ci1", "upper_\(field)"), aggregateOp("mean", "center_\(field)")]
                summary = [("upper_", "Ci1 of \(fieldTitle)"), ("lower_", "Ci0 of \(fieldTitle)"), ("center_", "Mean of \(fieldTitle)")]
            default:
                ops = [aggregateOp("q1", "lower_\(field)"), aggregateOp("q3", "upper_\(field)"), aggregateOp("median", "center_\(field)")]
                summary = [("upper_", "Q3 of \(fieldTitle)"), ("lower_", "Q1 of \(fieldTitle)"), ("center_", "Median of \(fieldTitle)")]
            }
            transforms.append(.object([
                .init(key: "aggregate", value: .array(ops)),
                .init(key: "groupby", value: .array(groupby.map { .string($0) })),
            ]))
            transforms += calculates
        }

        // Each part's encoding: the continuous axis at `prefix_field`, the rest as written, and the summary tooltip.
        var tooltip: [OrderedJSON] = summary.map { item in
            .object([
                .init(key: "field", value: .string(item.prefix + field)),
                .init(key: "type", value: continuous["type"] ?? .string("quantitative")),
                .init(key: "title", value: .string(item.title)),
            ])
        }
        if let written = encoding["tooltip"] {
            tooltip = if case .array(let items) = written { items } else { [written] }
        } else {
            for channel in shared where channel.value["field"] != nil {
                let def = channel.value
                var entry = OrderedJSON.object([.init(key: "field", value: def["field"] ?? .null)])
                if let type = def["type"] { entry = entry.setting("type", type) }
                if let title = def["title"] { entry = entry.setting("title", title) }
                if !tooltip.contains(entry) { tooltip.append(entry) }
            }
        }
        func part(_ mark: OrderedJSON, _ prefix: String, end: String? = nil) -> OrderedJSON {
            var position = OrderedJSON.object([.init(key: "field", value: .string("\(prefix)_\(field)"))])
            for key in ["type", "title", "scale", "axis"] {
                if let value = continuous[key] { position = position.setting(key, value) }
            }
            if continuous["title"] == nil { position = position.setting("title", .string(field)) }
            var fields: [OrderedJSON.Field] = [.init(key: axis, value: position)]
            if let end { fields.append(.init(key: axis + "2", value: .object([.init(key: "field", value: .string("\(end)_\(field)"))]))) }
            fields += shared
            if !tooltip.isEmpty { fields.append(.init(key: "tooltip", value: .array(tooltip))) }
            return .object([.init(key: "mark", value: mark), .init(key: "encoding", value: .object(fields))])
        }
        /// A part's mark: its config, the composite's colour, opacity and clip, then the part's own settings.
        func partMark(_ name: String, type: String, config: [OrderedJSON.Field] = [], enabledByDefault: Bool) -> OrderedJSON? {
            let setting = markDef[name]
            let enabled = setting.map { $0 != .bool(false) && $0 != .null } ?? enabledByDefault
            guard enabled else { return nil }
            var mark = OrderedJSON.object(config)
            for key in ["clip", "color", "opacity"] {
                if let value = markDef[key] { mark = mark.setting(key, value) }
            }
            mark = mark.setting("type", .string(type))
            if case .object(let own)? = setting {
                for field in own { mark = mark.setting(field.key, field.value) }
            }
            return mark
        }

        var layers: [OrderedJSON] = []
        if kind == "errorbar" {
            var tick: [OrderedJSON.Field] = [.init(key: "orient", value: .string(orient == "vertical" ? "horizontal" : "vertical"))]
            if let thickness = markDef["thickness"] { tick.append(.init(key: "thickness", value: thickness)) }
            if let size = markDef["size"] { tick.append(.init(key: "size", value: size)) }
            if let mark = partMark("ticks", type: "tick", config: tick, enabledByDefault: false) {
                layers.append(part(mark, "lower"))
                layers.append(part(mark, "upper"))
            }
            var rule: [OrderedJSON.Field] = []
            if let thickness = markDef["thickness"] { rule.append(.init(key: "size", value: thickness)) }
            if let mark = partMark("rule", type: "rule", config: rule, enabledByDefault: true) {
                layers.append(part(mark, "lower", end: "upper"))
            }
        } else {
            let is2D = encoding["x"] != nil && encoding["y"] != nil
            var interpolate: [OrderedJSON.Field] = []
            if is2D, let value = markDef["interpolate"] { interpolate.append(.init(key: "interpolate", value: value)) }
            let band = [.init(key: "opacity", value: .number("0.3"))] + interpolate
            if let mark = partMark("band", type: is2D ? "area" : "rect", config: band, enabledByDefault: true) {
                layers.append(part(mark, "lower", end: "upper"))
            }
            if let mark = partMark("borders", type: is2D ? "line" : "rule", config: interpolate, enabledByDefault: false) {
                layers.append(part(mark, "lower"))
                layers.append(part(mark, "upper"))
            }
        }
        var outer = json.removing(["mark", "encoding", "params", "transform"])
        if !transforms.isEmpty { outer = outer.setting("transform", .array(transforms)) }
        // A single part stays a plain view, as Vega-Lite returns it.
        if kind == "errorbar", layers.count == 1, case .object(let fields) = layers[0] {
            for field in fields { outer = outer.setting(field.key, field.value) }
            return outer
        }
        return outer.setting("layer", .array(layers))
    }
}

extension OrderedJSON {
    /// This object with `key` set to `value`: replaced in place, else appended.
    func setting(_ key: String, _ value: OrderedJSON) -> OrderedJSON {
        guard case .object(var fields) = self else { return self }
        if let index = fields.firstIndex(where: { $0.key == key }) {
            fields[index] = Field(key: key, value: value)
        } else {
            fields.append(Field(key: key, value: value))
        }
        return .object(fields)
    }

    /// This object without `keys`.
    func removing(_ keys: [String]) -> OrderedJSON {
        guard case .object(let fields) = self else { return self }
        return .object(fields.filter { !keys.contains($0.key) })
    }
}
