import Foundation

/// A Vega-Lite block ready to lay out: its leaf layers, each with merged
/// encoding and the rows left after every transform, encoding time unit, and
/// encoding aggregate. This is the renderer's document; it holds no file
/// paths, so the same chart lays out again at any width without reading data.
struct VegaLiteChart: Equatable, Sendable {
    typealias Spec = VegaLiteSpec

    var title: String?
    var subtitle: String?
    var plotHeight: Double?
    var layers: [Layer]
    var independentScales: Set<Spec.Channel>
    /// Params a `filter {param}` transform reads: their selections decide
    /// which rows exist, so a change to one prepares the chart again.
    var filterParams: Set<String> = []
    /// Params this block defines with `nearest`: a value set from another
    /// block snaps to the nearest value in this block's rows.
    var nearestParams: Set<String> = []
    /// Series the viewer's legend hides: values of the series legend's field.
    /// Their marks are not drawn, but every scale still spans them, so the
    /// axes and colours hold still while series come and go (as Vega-Lite's
    /// interactive legend, which fades them by opacity, keeps its axes).
    var hiddenSeries: Set<VegaLiteValue> = []

    struct Layer: Equatable, Sendable {
        var mark: Spec.Mark
        var encoding: [Spec.Channel: Spec.ChannelDef]
        var table: VegaLiteTable
        /// Selection params this layer takes taps or scrubs for, with point
        /// `fields` resolved from `encodings` (after time-unit and aggregate
        /// renames, so they name this table's columns).
        var params: [Spec.Param] = []
        /// The `tooltip` channel's fields, in order, for the readout.
        var tooltip: [Spec.FieldDef] = []
    }

    /// A data file the block reads, with the format it is read as.
    struct DataRequest: Hashable, Sendable {
        let url: String
        let type: String
        let format: Spec.DataFormat
    }

    // MARK: Requests

    static func dataRequests(_ spec: Spec) -> [DataRequest] {
        var requests: [DataRequest] = []
        func visit(_ view: Spec.View) {
            if case .url(let url, let format)? = view.data {
                let request = DataRequest(url: url, type: VegaLiteTable.formatType(path: url, format: format), format: format)
                if !requests.contains(request) { requests.append(request) }
            }
            view.layers.forEach(visit)
        }
        visit(spec.root)
        return requests
    }

    /// A data file's rows as read, before any chart types its columns: what
    /// `prepare` takes in `tables`, so charts reading one file share one parse.
    static func readTable(_ bytes: Data, for request: DataRequest, deadline: VegaLiteDeadline) throws(VegaLiteFailure) -> VegaLiteTable {
        try VegaLiteTable.load(bytes: bytes, path: request.url, format: request.format, parse: [:], deadline: deadline)
    }

    // MARK: Preparation

    /// Builds the chart from the spec, the bytes of each file it reads (keyed by `data.url` as
    /// written), and the document's named inline data (keyed by the name a fence carries). Runs off
    /// the main thread under `deadline`; throws the card's reason when a budget is exceeded or a
    /// named data block is missing. `selections` are the document's, for `filter {param}`; the
    /// official renderer's first draw is `[:]` (nothing selected). With `missingFilesAreEmpty`, a
    /// file not in `files` reads as no rows: the chart's frame (title, axes, a legend whose domain the
    /// spec names) lays out before its data arrives. `tables` holds files already read
    /// (`readTable`), keyed like `files`: they are typed here, not parsed again.
    static func prepare(
        _ spec: Spec,
        files: [String: Data],
        tables: [String: VegaLiteTable] = [:],
        named: VegaLiteNamedData = VegaLiteNamedData(),
        deadline: VegaLiteDeadline,
        selections: VegaLiteSelections = [:],
        missingFilesAreEmpty: Bool = false
    ) throws(VegaLiteFailure) -> VegaLiteChart {
        // How the spec types its fields, worked out once a source needs it:
        // rows already typed (`.table`) never do.
        var implicitTypes: [String: String]?
        func parseTypes() -> [String: String] {
            if let implicitTypes { return implicitTypes }
            let types = implicitParse(spec)
            implicitTypes = types
            return types
        }
        var loaded: [String: VegaLiteTable] = [:]
        var namedTables: [String: VegaLiteTable] = [:]
        var layers: [Layer] = []
        var filterParams = Set<String>()
        var nearestParams = Set<String>()

        func source(_ data: Spec.DataSource) throws(VegaLiteFailure) -> VegaLiteTable {
            switch data {
            case .table(let table):
                return table
            case .values(let values):
                return VegaLiteTable.fromInline(values, parse: parseTypes())
            case .named(let name):
                if let table = namedTables[name] { return table }
                guard !named.duplicates.contains(name) else {
                    throw .invalid(VegaLiteReason.namedDataDuplicate.text(["name": name]))
                }
                guard let fence = named[name] else {
                    throw .invalid(VegaLiteReason.namedDataMissing.text(["name": name]))
                }
                // A named fence types its values the way a CSV file of that name would.
                let table = try VegaLiteTable.load(
                    bytes: Data(fence.text.utf8),
                    path: "\(name).\(fence.language)",
                    format: Spec.DataFormat(),
                    parse: parseTypes(),
                    deadline: deadline
                )
                namedTables[name] = table
                return table
            case .url(let url, let format):
                if let table = loaded[url] { return table }
                var fileParse = parseTypes()
                for (field, type) in format.parse { fileParse[field] = type }
                if var table = tables[url] {
                    table.applyParse(fileParse, deadline: deadline)
                    loaded[url] = table
                    return table
                }
                guard let bytes = files[url] else {
                    if missingFilesAreEmpty { return VegaLiteTable() }
                    throw .unavailable(VegaLiteReason.fileUnreadable.text(["file": VegaLiteTable.fileName(url)]))
                }
                let table = try VegaLiteTable.load(bytes: bytes, path: url, format: format, parse: fileParse, deadline: deadline)
                loaded[url] = table
                return table
            }
        }

        func collect(_ view: Spec.View) {
            for transform in view.transforms {
                if case .filter(.selection(let name, _)) = transform { filterParams.insert(name) }
            }
            for param in view.params where param.nearest { nearestParams.insert(param.name) }
            view.layers.forEach(collect)
        }
        collect(spec.root)

        // A param on a layer parent goes to its first leaf: Vega-Lite would
        // copy it into every layer, which fails there (`Duplicate signal name`).
        func visit(
            _ view: Spec.View,
            table inherited: VegaLiteTable?,
            encoding parentEncoding: [Spec.Channel: Spec.ChannelDef],
            grouping parentGrouping: [Spec.Channel: [Spec.FieldDef]],
            params inheritedParams: [Spec.Param]
        ) throws(VegaLiteFailure) {
            var table: VegaLiteTable
            if let data = view.data {
                table = try source(data)
            } else if let inherited {
                table = inherited
            } else {
                // A chart of constants (a rule at a datum) draws one mark.
                table = VegaLiteTable(fields: [], rows: [[]])
            }
            for transform in view.transforms {
                try table.apply(transform, deadline: deadline, selections: selections, nearest: nearestParams)
            }
            let encoding = Self.merged(parentEncoding, view.encoding)
            var grouping = parentGrouping
            for (channel, defs) in view.groupingFields { grouping[channel] = defs }
            var params = inheritedParams + view.params
            if let mark = view.mark {
                var layer = try leaf(mark: mark, encoding: encoding, grouping: grouping, table: table, deadline: deadline)
                let encoding = layer.encoding
                layer.params = params.map { Self.projected($0, encoding: encoding) }
                layers.append(layer)
                params = []
            }
            for layer in view.layers {
                try visit(layer, table: table, encoding: encoding, grouping: grouping, params: params)
                params = []
            }
        }

        try visit(spec.root, table: nil, encoding: [:], grouping: [:], params: [])
        return VegaLiteChart(
            title: spec.title,
            subtitle: spec.subtitle,
            plotHeight: spec.height,
            layers: layers,
            independentScales: spec.root.independentScales,
            filterParams: filterParams,
            nearestParams: nearestParams
        )
    }

    /// A point param's fields: its own `fields`, else the fields its
    /// `encodings` name. With neither, Vega-Lite selects the tapped datum;
    /// its encoded fields stand in for it.
    private static func projected(_ param: Spec.Param, encoding: [Spec.Channel: Spec.ChannelDef]) -> Spec.Param {
        guard param.fields.isEmpty else { return param }
        var param = param
        let channels: [Spec.Channel] = param.encodings.isEmpty ? [.x, .y, .color, .xOffset, .yOffset] : param.encodings
        for channel in channels {
            if let field = encoding[channel]?.field.field, !param.fields.contains(field) { param.fields.append(field) }
        }
        return param
    }

    /// Vega-Lite parses a field by how the spec uses it: quantitative fields
    /// as numbers, temporal fields and time units as dates, and a field
    /// predicate's field by its operands. Fields a transform makes are not
    /// in the source and are left alone.
    /// A layer's encoding over its parent's. Secondary channels (x2, y2) take
    /// their primary channel's type, as Vega-Lite reads them.
    static func merged(
        _ parent: [Spec.Channel: Spec.ChannelDef],
        _ child: [Spec.Channel: Spec.ChannelDef]
    ) -> [Spec.Channel: Spec.ChannelDef] {
        var encoding = parent
        for (channel, def) in child { encoding[channel] = def }
        for (secondary, primary) in [(Spec.Channel.x2, Spec.Channel.x), (.y2, .y)] {
            if encoding[secondary]?.field.type == nil, let type = encoding[primary]?.field.type {
                encoding[secondary]?.field.type = type
            }
        }
        return encoding
    }

    static func implicitParse(_ spec: Spec) -> [String: String] {
        var parse: [String: String] = [:]
        var derived = Set<String>()
        func note(_ def: Spec.FieldDef) {
            guard let field = def.field else { return }
            if def.type == .temporal || def.timeUnit != nil {
                parse[field] = "date"
            } else if def.type == .quantitative, def.aggregate != "count", parse[field] == nil {
                parse[field] = "number"
            }
        }
        func visit(_ view: Spec.View, _ parentEncoding: [Spec.Channel: Spec.ChannelDef]) {
            let encoding = merged(parentEncoding, view.encoding)
            for transform in view.transforms {
                switch transform {
                case .calculate(_, let name), .timeUnit(_, _, let name): derived.insert(name)
                case .aggregate(let ops, _): ops.forEach { derived.insert($0.outputName) }
                case .window(let ops, _, _, _, _): ops.forEach { derived.insert($0.outputName) }
                case .fold(_, let key, let value): derived.insert(key); derived.insert(value)
                case .filter(.predicate(let field, let unit, let test)):
                    if unit != nil {
                        parse[field] = "date"
                    } else {
                        let operands: [VegaLiteValue] = switch test {
                        case .equal(let v), .less(let v, _), .greater(let v, _): [v]
                        case .range(let a, let b): [a, b].compactMap { $0 }
                        case .oneOf(let values): values
                        case .valid: []
                        }
                        if operands.contains(where: { if case .number = $0 { true } else { false } }) {
                            parse[field] = parse[field] ?? "number"
                        }
                    }
                case .filter: break
                }
            }
            for def in encoding.values {
                note(def.field)
                def.conditions.forEach { note($0.def) }
            }
            view.groupingFields.values.forEach { $0.forEach(note) }
            for layer in view.layers { visit(layer, encoding) }
        }
        visit(spec.root, [:])
        for name in derived { parse.removeValue(forKey: name) }
        return parse
    }

    /// One drawable layer: applies encoding time units and aggregates the way
    /// Vega-Lite compiles them, resolves sort-by-field orders while the raw
    /// rows still exist, and enforces the layer's mark cap.
    private static func leaf(
        mark: Spec.Mark,
        encoding: [Spec.Channel: Spec.ChannelDef],
        grouping: [Spec.Channel: [Spec.FieldDef]],
        table: VegaLiteTable,
        deadline: VegaLiteDeadline
    ) throws(VegaLiteFailure) -> Layer {
        var table = table
        var encoding = encoding
        var grouping = grouping

        // Encoding time units become derived fields.
        func applyTimeUnit(_ def: inout Spec.FieldDef) throws(VegaLiteFailure) {
            guard let unit = def.timeUnit, let field = def.field else { return }
            let name = unit.fieldName(for: field)
            if table.column(name) == nil {
                let column = table.ensureField(name)
                for i in table.rows.indices {
                    if i & 4095 == 0 { try deadline.check() }
                    table.rows[i][column] = VegaLiteTable.truncated(table.value(table.rows[i], field), unit: unit)
                }
            }
            def.sourceField = def.sourceField ?? field
            def.field = name
        }
        for (channel, var def) in encoding {
            try applyTimeUnit(&def.field)
            encoding[channel] = def
        }
        for (channel, var defs) in grouping {
            for i in defs.indices { try applyTimeUnit(&defs[i]) }
            grouping[channel] = defs
        }

        // Sort-by-field orders come from the rows before aggregation.
        for (channel, def) in encoding {
            guard case .field(let sortField, let op, let descending) = def.field.sort,
                  let field = def.field.field else { continue }
            var groups: [VegaLiteValue: [VegaLiteValue]] = [:]
            var order: [VegaLiteValue] = []
            for row in table.rows {
                let key = table.value(row, field)
                if groups[key] == nil { order.append(key) }
                groups[key, default: []].append(table.value(row, sortField))
            }
            let keyed = order.map { key -> (VegaLiteValue, Double) in
                let values = groups[key] ?? []
                let result = VegaLiteTable.aggregate(op ?? "min", values: values, rowCount: values.count)
                return (key, result.number)
            }
            let sorted = keyed.enumerated().sorted { a, b in
                let x = a.element.1, y = b.element.1
                if x.isNaN != y.isNaN { return !x.isNaN }
                if x != y { return descending ? x > y : x < y }
                return a.offset < b.offset
            }.map(\.element.0)
            encoding[channel]?.field.sort = .values(sorted)
        }

        // Encoding aggregates group by every other field the layer encodes.
        let aggregated = encoding.values.contains { $0.field.aggregate != nil }
            || grouping.values.contains { $0.contains { $0.aggregate != nil } }
        if aggregated {
            var dimensions: [String] = []
            var ops: [Spec.Aggregate] = []
            func classify(_ def: inout Spec.FieldDef) {
                if let op = def.aggregate {
                    let name = op == "count" ? "__count" : "\(op)_\(def.field ?? "")"
                    if !ops.contains(where: { $0.outputName == name }) {
                        ops.append(Spec.Aggregate(op: op, field: def.field, outputName: name))
                    }
                    def.sourceField = def.sourceField ?? def.field
                    def.field = name
                } else if let field = def.field, !dimensions.contains(field) {
                    dimensions.append(field)
                }
            }
            for channel in Spec.Channel.allCases {
                guard var def = encoding[channel] else { continue }
                classify(&def.field)
                encoding[channel] = def
            }
            for channel in Spec.Channel.allCases {
                guard var defs = grouping[channel] else { continue }
                for i in defs.indices { classify(&defs[i]) }
                grouping[channel] = defs
            }
            table = try table.aggregated(ops, groupby: dimensions, deadline: deadline)
        }

        if let cap = VegaLiteBudget.markCap(mark.type), table.count > cap {
            throw .tooLarge("\(table.count.formatted()) \(mark.type.rawValue) marks in one layer (cap \(cap.formatted()))")
        }
        return Layer(mark: mark, encoding: encoding, table: table, tooltip: grouping[.tooltip] ?? [])
    }
}
