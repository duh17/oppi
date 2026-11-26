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
    /// Params this block defines with `nearest`: a value set on one layer
    /// snaps to the nearest value in another layer's rows.
    var nearestParams: Set<String> = []
    /// What another block of the message or note highlights (`VegaLiteLinking`):
    /// marks of rows that do not hold it draw dimmed, everything else stays.
    var highlight: VegaLiteLinkFields?
    /// Series the viewer's legend hides: values of the series legend's field.
    /// Their marks are not drawn, but every scale still spans them, so the
    /// axes and colours hold still while series come and go (as Vega-Lite's
    /// interactive legend, which fades them by opacity, keeps its axes).
    var hiddenSeries: Set<VegaLiteValue> = []
    /// The document's colour for each category this chart colours by with the
    /// default palette (`paletteCategories`): an index into the theme's
    /// categorical colours, so one value is one colour in every chart of a
    /// message or note. A category not listed takes its place in the domain.
    var categoryColors: [VegaLiteValue: Int] = [:]
    /// Small multiples, in reading order: a facet's panels (one per value,
    /// or per row and column value) or a concat's views. Empty for one view.
    var panels: [Panel] = []
    /// How many panels a row holds: the spec's `columns` (a row-by-column
    /// facet's column count, `hconcat`'s view count). Nil fits the width.
    var columns: Int?
    /// A row-by-column grid: its rows never wrap.
    var fixedColumns = false
    /// Position channels each panel scales on its own: `resolve` on a facet,
    /// and x and y of a concat unless its `resolve` shares them.
    var panelScales: Set<Spec.Channel> = []

    /// The most panels a chart draws natively; more go to the Vega engine.
    static let maxPanels = 48

    struct Panel: Equatable, Sendable {
        /// The facet value, or the concat view's title, over the panel.
        var title: String?
        /// The view's own plot height, when it sets one.
        var height: Double?
    }

    struct Layer: Equatable, Sendable {
        var mark: Spec.Mark
        var encoding: [Spec.Channel: Spec.ChannelDef]
        var table: VegaLiteTable {
            didSet { rowIndex = VegaLiteLinkedRows(table: table) }
        }
        /// The panel this layer draws in (`panels`); 0 in a single view.
        var panel = 0
        /// Selection params this layer takes taps or scrubs for, with point
        /// `fields` resolved from `encodings` (after time-unit and aggregate
        /// renames, so they name this table's columns).
        var params: [Spec.Param] = []
        /// The `tooltip` channel's fields, in order, for the readout.
        var tooltip: [Spec.FieldDef] = []
        /// The `detail` channel's fields: categories a tap shares.
        var detail: [Spec.FieldDef] = []
        /// The table's rows indexed by field, made on first use and kept with
        /// the chart: how this layer finds the rows another block shares,
        /// every scrub frame, without walking its rows.
        private(set) var rowIndex: VegaLiteLinkedRows

        init(
            mark: Spec.Mark,
            encoding: [Spec.Channel: Spec.ChannelDef],
            table: VegaLiteTable,
            panel: Int = 0,
            params: [Spec.Param] = [],
            tooltip: [Spec.FieldDef] = [],
            detail: [Spec.FieldDef] = []
        ) {
            self.mark = mark
            self.encoding = encoding
            self.table = table
            self.panel = panel
            self.params = params
            self.tooltip = tooltip
            self.detail = detail
            rowIndex = VegaLiteLinkedRows(table: table)
        }
    }

    /// A data file the block reads, with the format it is read as.
    struct DataRequest: Hashable, Sendable {
        let url: String
        let type: String
        let format: Spec.DataFormat
    }

    // MARK: Palette

    /// The categories a nominal colour, fill or stroke field draws in the
    /// default palette (no `range` or `scheme`), in each domain's order.
    func paletteCategories() -> [VegaLiteValue] {
        var seen = Set<VegaLiteValue>()
        var categories: [VegaLiteValue] = []
        for layer in layers {
            for channel in [Spec.Channel.color, .fill, .stroke] {
                guard let def = layer.encoding[channel]?.field, let field = def.field, def.type == .nominal,
                      let scale = def.scale, scale.range == nil, scale.scheme == nil, scale.type == nil || scale.type == "ordinal",
                      let column = layer.table.column(field) else { continue }
                let values = scale.domain ?? VegaLiteValue.domain(
                    layer.table.rows.map { column < $0.count ? $0[column] : .null }, sort: def.sort
                )
                for value in values where seen.insert(value).inserted { categories.append(value) }
            }
        }
        return categories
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
            view.children.forEach(visit)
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
    /// named data block is missing. `selections` are the chart's, for `filter {param}`; the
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
            view.children.forEach(collect)
        }
        collect(spec.root)
        var panels: [Panel] = []
        var panelScales = Set<Spec.Channel>()
        var columns: Int?
        var fixedColumns = false
        // A composed view's `resolve` is about its panels (`panelScales`), not its layers.
        var independentScales = spec.root.composition == nil ? spec.root.independentScales : []

        // A param on a layer parent goes to its first leaf: Vega-Lite would
        // copy it into every layer, which fails there (`Duplicate signal name`).
        func visit(
            _ view: Spec.View,
            table inherited: VegaLiteTable?,
            encoding parentEncoding: [Spec.Channel: Spec.ChannelDef],
            grouping parentGrouping: [Spec.Channel: [Spec.FieldDef]],
            params inheritedParams: [Spec.Param],
            panel: Int = 0,
            facetFields: [String] = []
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
            switch view.composition {
            case .concat(let count)?:
                // Each view is a panel; position scales are its own unless `resolve` shares them.
                columns = count
                panelScales = Set([Spec.Channel.x, .y]).subtracting(view.sharedScales).union(view.independentScales)
                guard view.children.count <= Self.maxPanels else {
                    throw .outside("concatenates \(view.children.count) views (cap \(Self.maxPanels))")
                }
                for (index, child) in view.children.enumerated() {
                    panels.append(Panel(title: child.title, height: child.height))
                    independentScales.formUnion(child.independentScales)
                    try visit(child, table: table, encoding: [:], grouping: [:], params: [], panel: index)
                }
                return
            case .facet(let facet)?:
                panelScales = view.independentScales
                guard let child = view.children.first else { return }
                independentScales = child.independentScales
                let start = layers.count
                let fields = [facet.row, facet.column, facet.wrap].compactMap { $0?.field }
                try visit(child, table: table, encoding: [:], grouping: [:], params: [], facetFields: fields)
                try splitFacet(facet, layersFrom: start, height: child.height)
                return
            case nil:
                break
            }
            let encoding = Self.merged(parentEncoding, view.encoding)
            var grouping = parentGrouping
            for (channel, defs) in view.groupingFields { grouping[channel] = defs }
            var params = inheritedParams + view.params
            if let mark = view.mark {
                var layer = try leaf(
                    mark: mark, encoding: encoding, grouping: grouping, table: table, facetFields: facetFields, deadline: deadline
                )
                let encoding = layer.encoding
                layer.params = params.map { Self.projected($0, encoding: encoding) }
                layer.panel = panel
                layers.append(layer)
                params = []
            }
            for layer in view.layers {
                try visit(layer, table: table, encoding: encoding, grouping: grouping, params: params, panel: panel, facetFields: facetFields)
                params = []
            }
        }

        /// Splits the facet's layers (from `start`) into one layer per panel,
        /// layer by layer, so still layers stay ahead of selection layers.
        /// As in Vega-Lite, the child's transforms, bins and aggregates ran over
        /// every row (aggregates grouped by the facet fields too) before the
        /// split, so panels share their bins and are cut from the same rows.
        func splitFacet(_ facet: Spec.Facet, layersFrom start: Int, height: Double?) throws(VegaLiteFailure) {
            let faceted = Array(layers[start...])
            layers.removeSubrange(start...)
            func domain(_ def: Spec.FieldDef?) -> [VegaLiteValue?] {
                guard let def, let field = def.field else { return [nil] }
                var values: [VegaLiteValue] = []
                for layer in faceted { for row in layer.table.rows { values.append(layer.table.value(row, field)) } }
                // A sort list names the panels before their rows load, so the frame holds them.
                if values.isEmpty, case .values(let order) = def.sort { return order }
                return VegaLiteValue.domain(values, sort: def.sort)
            }
            var cells: [[(def: Spec.FieldDef, value: VegaLiteValue)]] = []
            if let wrap = facet.wrap {
                cells = domain(wrap).compactMap { $0 }.map { [(wrap, $0)] }
                columns = facet.columns
            } else {
                let rows = domain(facet.row), cols = domain(facet.column)
                for row in rows {
                    for column in cols {
                        var cell: [(def: Spec.FieldDef, value: VegaLiteValue)] = []
                        if let def = facet.row, let row { cell.append((def, row)) }
                        if let def = facet.column, let column { cell.append((def, column)) }
                        cells.append(cell)
                    }
                }
                columns = facet.column == nil ? 1 : cols.count
                fixedColumns = facet.row != nil && facet.column != nil
            }
            guard cells.count <= Self.maxPanels else { throw .outside("facets into \(cells.count) panels (cap \(Self.maxPanels))") }
            // No rows and no sort list: one untitled panel frames the chart while its data loads.
            if cells.isEmpty { cells = [[]] }
            panels = cells.map { cell in
                Panel(title: cell.isEmpty ? nil : cell.map { Self.facetLabel($0.value, def: $0.def) }.joined(separator: " · "), height: height)
            }
            for layer in faceted {
                try deadline.check()
                let columnsOfCell = cells.map { cell in cell.map { (layer.table.column($0.def.field ?? ""), $0.value) } }
                var tables = [[[VegaLiteValue]]](repeating: [], count: cells.count)
                for row in layer.table.rows {
                    for (index, cell) in columnsOfCell.enumerated()
                    where cell.allSatisfy({ column, value in column.map { $0 < row.count && row[$0] == value } ?? false }) {
                        tables[index].append(row)
                        break
                    }
                }
                for (index, rows) in tables.enumerated() {
                    var panelLayer = layer
                    panelLayer.table.rows = rows
                    panelLayer.panel = index
                    layers.append(panelLayer)
                }
            }
        }

        try visit(spec.root, table: nil, encoding: [:], grouping: [:], params: [])
        return VegaLiteChart(
            title: spec.title,
            subtitle: spec.subtitle,
            plotHeight: spec.height,
            layers: layers,
            independentScales: independentScales,
            filterParams: filterParams,
            nearestParams: nearestParams,
            panels: panels,
            columns: columns,
            fixedColumns: fixedColumns,
            panelScales: panelScales.intersection([.x, .y])
        )
    }

    /// A facet value as its panel header shows it.
    static func facetLabel(_ value: VegaLiteValue, def: Spec.FieldDef) -> String {
        if def.type == .temporal || def.formatType == "time" || def.formatType == "utc",
           let ms = VegaLiteDateParser.parse(value.string) ?? value.finiteNumber {
            return VegaLiteTimeFormat.format(ms, def.format ?? "%b %d, %Y", utc: def.formatType == "utc")
        }
        if case .number(let n) = value, let format = def.format { return VegaLiteNumberFormat.format(n, format) }
        return value == .null ? "null" : value.string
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
                case .aggregate(let ops, _), .joinaggregate(let ops, _): ops.forEach { derived.insert($0.outputName) }
                case .bin(_, let field, let names):
                    parse[field] = parse[field] ?? "number"
                    names.forEach { derived.insert($0) }
                case .regression(let fit):
                    for field in [fit.x, fit.y] where parse[field] == nil { parse[field] = "number" }
                    // Outputs named like their inputs (the default) are the inputs' parse.
                    fit.outputs.filter { $0 != fit.x && $0 != fit.y }.forEach { derived.insert($0) }
                case .loess(let fit):
                    for field in [fit.x, fit.y] where parse[field] == nil { parse[field] = "number" }
                    fit.outputs.filter { $0 != fit.x && $0 != fit.y }.forEach { derived.insert($0) }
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
            for child in view.children { visit(child, [:]) }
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
        facetFields: [String],
        deadline: VegaLiteDeadline
    ) throws(VegaLiteFailure) -> Layer {
        var table = table
        var encoding = encoding
        var grouping = grouping

        // Encoding bins become a start and an end field, named as Vega-Lite names
        // them. A bar or rect spans its bin (the end is its x2 or y2); other
        // marks sit at the bin's middle.
        for channel in [Spec.Channel.x, .y] {
            guard var def = encoding[channel]?.field, let bin = def.bin, let field = def.field else { continue }
            let start = "\(bin.name)_\(field)", end = start + "_end"
            let cut = try table.bin(bin, field: field, as: [start, end], deadline: deadline)
            def.sourceField = field
            def.field = start
            if let cut { def.bins = Spec.Bins(start: cut.start, stop: cut.stop, step: cut.step, startField: start, endField: end) }
            encoding[channel]?.field = def
            let secondary: Spec.Channel = channel == .x ? .x2 : .y2
            if encoding[secondary] == nil, mark.type == .bar || mark.type == .rect {
                encoding[secondary] = Spec.ChannelDef(field: Spec.FieldDef(field: end, type: def.type, axis: nil))
            }
        }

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
                // A bin's end keeps its row, whether or not a channel draws it.
                if let end = def.bins?.endField, !dimensions.contains(end) { dimensions.append(end) }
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
            // A facet splits the aggregated rows: they keep its fields.
            for field in facetFields where !dimensions.contains(field) && table.column(field) != nil {
                dimensions.append(field)
            }
            table = try table.aggregated(ops, groupby: dimensions, deadline: deadline)
        }

        // Vega-Lite drops rows outside every bin (and without one) before drawing.
        for channel in [Spec.Channel.x, .y] {
            guard encoding[channel]?.field.bins != nil, let field = encoding[channel]?.field.field,
                  let column = table.column(field) else { continue }
            table.rows.removeAll { row in !(column < row.count && row[column].finiteNumber != nil) }
        }
        // Marks other than a bar or rect sit at the middle of their bin.
        if mark.type != .bar, mark.type != .rect {
            for channel in [Spec.Channel.x, .y] {
                guard let def = encoding[channel]?.field, let bins = def.bins, let field = def.field else { continue }
                let middle = field + "_mid"
                let column = table.ensureField(middle)
                for i in table.rows.indices {
                    let low = table.value(table.rows[i], field).number, high = table.value(table.rows[i], bins.endField).number
                    table.rows[i][column] = .number(low + (high - low) / 2)
                }
                encoding[channel]?.field.field = middle
            }
        }

        if let cap = VegaLiteBudget.markCap(mark.type), table.count > cap {
            throw .tooLarge("\(table.count.formatted()) \(mark.type.rawValue) marks in one layer (cap \(cap.formatted()))")
        }
        return Layer(mark: mark, encoding: encoding, table: table, tooltip: grouping[.tooltip] ?? [], detail: grouping[.detail] ?? [])
    }
}
