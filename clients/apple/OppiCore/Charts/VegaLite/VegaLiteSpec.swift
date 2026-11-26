import Foundation

/// A ` ```vega-lite ` block parsed into the part of Vega-Lite Oppi draws
/// natively. Parsing is also the subset check: anything outside throws
/// `.outside` with a one-line reason for the fallback card, and anything
/// broken throws `.invalid`.
///
/// Selection params (`point` on fields or an encoding, `interval` on x) and
/// their uses (`condition {param}`, `filter {param}`) parse here and are
/// evaluated against the document's selections (`VegaLiteSelections`); with
/// nothing selected they draw exactly as the official renderer draws before
/// the first tap. `href` parses and is not drawn.
struct VegaLiteSpec: Equatable, Sendable {
    var title: String?
    var subtitle: String?
    /// Plot height in points, when the spec gives one.
    var height: Double?
    var root: View

    enum Issue: Error, Equatable, Sendable {
        /// Not valid Vega-Lite for any renderer.
        case invalid(String)
        /// Valid Vega-Lite outside what Oppi draws natively.
        case outside(String)

        var message: String {
            switch self {
            case .invalid(let text), .outside(let text): text
            }
        }
    }

    /// Specs are capped like every other Markdown block payload.
    static let maxSourceBytes = 64 * 1024

    static func parse(_ source: String) throws(Issue) -> Self {
        guard source.utf8.count <= maxSourceBytes else {
            throw .invalid("the spec is \(source.utf8.count / 1024) KB (cap \(maxSourceBytes / 1024) KB)")
        }
        guard let json = OrderedJSON.parse(source) else { throw .invalid(VegaLiteReason.invalidJSON.text()) }
        guard case .object = json else { throw .invalid("the spec is not a JSON object") }
        var params = Set<String>()
        collectParams(json, into: &params)
        let parser = SpecParser(params: params)
        let root = try parser.view(json, top: true)
        var spec = VegaLiteSpec(root: root)
        if let title = json["title"] {
            switch title {
            case .string(let text): spec.title = text
            case .array: spec.title = SpecParser.lines(title)
            case .object:
                spec.title = title["text"].flatMap(SpecParser.lines)
                spec.subtitle = title["subtitle"].flatMap(SpecParser.lines)
            default: throw .invalid("title must be text or an object")
            }
        }
        if let height = json["height"], let value = height.doubleValue { spec.height = value }
        return spec
    }

    /// The block's title, read without the subset check, for its fallback card.
    static func previewTitle(_ source: String) -> String? {
        guard let title = OrderedJSON.parse(source)?["title"] else { return nil }
        return SpecParser.lines(title) ?? title["text"].flatMap(SpecParser.lines)
    }

    private static func collectParams(_ json: OrderedJSON, into names: inout Set<String>) {
        if case .array(let params)? = json["params"] {
            for param in params {
                if case .string(let name)? = param["name"] { names.insert(name) }
            }
        }
        if case .array(let layers)? = json["layer"] {
            for layer in layers { collectParams(layer, into: &names) }
        }
    }

    // MARK: Model

    struct View: Equatable, Sendable {
        var data: DataSource?
        var transforms: [Transform] = []
        var mark: Mark?
        var encoding: [Channel: ChannelDef] = [:]
        /// Tooltip and detail may list several fields; they only group rows.
        var groupingFields: [Channel: [FieldDef]] = [:]
        var layers: [View] = []
        var independentScales: Set<Channel> = []
        var params: [Param] = []
    }

    /// A selection param. A point selection projects onto `fields`, or onto
    /// the fields of its `encodings` once the chart is prepared; an interval
    /// selects a range of x.
    struct Param: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case point, interval }
        /// What sets a point selection: a tap (`click`, the default) or a
        /// scrub (`pointermove` and its aliases). An interval is a drag.
        enum Trigger: Equatable, Sendable { case tap, scrub, drag }
        var name: String
        var kind: Kind
        var trigger: Trigger
        var fields: [String]
        var encodings: [Channel]
        var nearest: Bool
        /// `bind: "legend"`: tapping a legend chip sets this selection to
        /// that series, instead of the viewer hiding it.
        var bindsLegend = false
    }

    enum DataSource: Equatable, Sendable {
        case url(String, DataFormat)
        case values([OrderedJSON])
        /// A ` ```csv id=NAME ` fence in the same document, resolved when the chart prepares.
        case named(String)
        /// Rows already typed, built in memory (a Mermaid chart's): never read from JSON.
        case table(VegaLiteTable)
    }

    struct DataFormat: Hashable, Sendable {
        var type: String?
        var property: String?
        var delimiter: String?
        var parse: [String: String] = [:]
    }

    enum Channel: String, CaseIterable, Sendable {
        case x, y, x2, y2, theta, xOffset, yOffset, color, fill, stroke, opacity, fillOpacity, strokeOpacity
        case strokeWidth, strokeDash, size, shape, text, tooltip, detail, order, href

        var isPosition: Bool { self == .x || self == .y || self == .x2 || self == .y2 }
        // A raw-value enum compares and hashes its string; these key every
        // encoding lookup in a layout's hot loop, so they use the case instead.
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.ordinal == rhs.ordinal }
        func hash(into hasher: inout Hasher) { hasher.combine(ordinal) }
        /// The case's position in `allCases`, to index per-channel arrays.
        var ordinal: UInt8 { unsafeBitCast(self, to: UInt8.self) }
        /// The scale a secondary channel shares (x2 → x).
        var scaleChannel: Channel {
            switch self {
            case .x2: .x
            case .y2: .y
            default: self
            }
        }
    }

    enum DataType: String, Equatable, Sendable {
        case quantitative, temporal, ordinal, nominal
        var isDiscrete: Bool { self == .ordinal || self == .nominal }
        // A raw-value enum compares and hashes its string; these key every
        // encoding lookup in a layout's hot loop, so they use the case instead.
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.ordinal == rhs.ordinal }
        func hash(into hasher: inout Hasher) { hasher.combine(ordinal) }
        private var ordinal: UInt8 { unsafeBitCast(self, to: UInt8.self) }
    }

    enum MarkType: String, CaseIterable, Sendable {
        case bar, line, area, point, circle, rule, rect, text, arc
        // A raw-value enum compares and hashes its string; these key every
        // encoding lookup in a layout's hot loop, so they use the case instead.
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.ordinal == rhs.ordinal }
        func hash(into hasher: inout Hasher) { hasher.combine(ordinal) }
        private var ordinal: UInt8 { unsafeBitCast(self, to: UInt8.self) }
    }

    struct Mark: Equatable, Sendable {
        var type: MarkType
        var color: String?
        var fill: String?
        var stroke: String?
        var opacity: Double?
        var fillOpacity: Double?
        var strokeOpacity: Double?
        var strokeWidth: Double?
        var strokeDash: [Double]?
        var interpolate: String?
        var point = false
        var size: Double?
        var filled: Bool?
        var shape: String?
        var cornerRadius: Double?
        var cornerRadiusEnd: Double?
        var orient: String?
        var clip = false
        var align: String?
        var baseline: String?
        var dx: Double = 0
        var dy: Double = 0
        var fontSize: Double?
        var fontWeight: String?
        var text: String?
        var angle: Double?
        /// `tooltip: true`: the readout names every encoded field.
        var tooltip = false
        /// Bar thickness (`width` on vertical bars, `height` on horizontal).
        var width: Double?
        var height: Double?
        /// An arc's radius in points; nil fills the plot.
        var outerRadius: Double?
        /// Where a text mark positioned by `theta` sits from the centre.
        var radius: Double?
    }

    enum Title: Equatable, Sendable {
        case automatic
        case hidden
        case text(String)
    }

    struct ChannelDef: Equatable, Sendable {
        var field: FieldDef
        var conditions: [Condition] = []
    }

    struct FieldDef: Equatable, Sendable {
        var field: String?
        var type: DataType?
        var aggregate: String?
        var timeUnit: VegaLiteTimeUnit?
        var title: Title = .automatic
        var axis: Axis? = Axis()
        /// The spec wrote `axis: null`: Vega-Lite disables the axis every layer
        /// sharing this scale would draw.
        var hidesAxis = false
        var legend: Legend? = Legend()
        /// nil is `scale: null`: the field holds literal values (colours).
        var scale: Scale? = Scale()
        var sort: Sort = .automatic
        var stack: String?
        var format: String?
        var formatType: String?
        var value: VegaLiteValue?
        var datum: VegaLiteValue?
        /// The field as written, once preparation renamed `field` to the
        /// derived time-unit or aggregate column (axis titles name it).
        var sourceField: String?
    }

    struct Condition: Equatable, Sendable {
        enum Test: Equatable, Sendable {
            /// A selection param; `empty` is the result while nothing is selected.
            case param(String, empty: Bool)
            case expression(VegaLiteExpression)
        }
        var test: Test
        var def: FieldDef
    }

    struct Axis: Equatable, Sendable {
        var title: Title = .automatic
        var orient: String?
        var format: String?
        var formatType: String?
        var labelExpr: VegaLiteExpression?
        var labelAngle: Double?
        var tickCount: Int?
        var values: [VegaLiteValue]?
        var grid: Bool?
        var labels = true
        var ticks = true
        var domain = true
    }

    struct Legend: Equatable, Sendable {
        var title: Title = .automatic
        var orient: String?
        var direction: String?
        var format: String?
        var labelExpr: VegaLiteExpression?
        var values: [VegaLiteValue]?
    }

    struct Scale: Equatable, Sendable {
        var type: String?
        var domain: [VegaLiteValue]?
        var domainMin: Double?
        var domainMax: Double?
        var domainMid: Double?
        var range: [VegaLiteValue]?
        var scheme: String?
        var reverse = false
        var zero: Bool?
        var nice: Bool?
        var clamp = false
        var padding: Double?
        var paddingInner: Double?
        var paddingOuter: Double?
    }

    enum Sort: Equatable, Sendable {
        case automatic
        case ascending
        case descending
        case none
        case values([VegaLiteValue])
        case field(String, op: String?, descending: Bool)
        case channel(Channel, descending: Bool)
    }

    struct Aggregate: Equatable, Sendable {
        var op: String
        var field: String?
        var outputName: String
    }

    struct WindowOp: Equatable, Sendable {
        var op: String
        var field: String?
        var param: Int?
        var outputName: String
    }

    struct SortField: Equatable, Sendable {
        var field: String
        var descending: Bool
    }

    enum Filter: Equatable, Sendable {
        case expression(VegaLiteExpression)
        case predicate(field: String, timeUnit: VegaLiteTimeUnit?, test: Predicate)
        case selection(String, empty: Bool)
    }

    enum Predicate: Equatable, Sendable {
        case equal(VegaLiteValue)
        case less(VegaLiteValue, orEqual: Bool)
        case greater(VegaLiteValue, orEqual: Bool)
        case range(VegaLiteValue?, VegaLiteValue?)
        case oneOf([VegaLiteValue])
        case valid(Bool)
    }

    enum Transform: Equatable, Sendable {
        case filter(Filter)
        case calculate(VegaLiteExpression, as: String)
        case aggregate([Aggregate], groupby: [String])
        case window([WindowOp], frame: (Int?, Int?), sort: [SortField], groupby: [String], ignorePeers: Bool)
        case fold([String], key: String, value: String)
        case timeUnit(VegaLiteTimeUnit, field: String, as: String)

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case let (.filter(a), .filter(b)): a == b
            case let (.calculate(a, x), .calculate(b, y)): a == b && x == y
            case let (.aggregate(a, x), .aggregate(b, y)): a == b && x == y
            case let (.window(a, f, s, g, i), .window(b, f2, s2, g2, i2)):
                a == b && f.0 == f2.0 && f.1 == f2.1 && s == s2 && g == g2 && i == i2
            case let (.fold(a, k, v), .fold(b, k2, v2)): a == b && k == k2 && v == v2
            case let (.timeUnit(a, f, x), .timeUnit(b, f2, y)): a == b && f == f2 && x == y
            default: false
            }
        }
    }
}

// MARK: - Parser

private struct SpecParser {
    typealias Spec = VegaLiteSpec
    typealias Issue = VegaLiteSpec.Issue

    let params: Set<String>

    /// Vega-Lite marks that are valid but drawn by a later slice.
    static let laterMarks: Set<String> = ["tick", "square", "trail", "geoshape", "image", "boxplot", "errorbar", "errorband"]

    static func lines(_ json: OrderedJSON) -> String? {
        switch json {
        case .string(let text): return text
        case .array(let items): return items.compactMap { $0.stringValue }.joined(separator: "\n")
        default: return nil
        }
    }

    func view(_ json: OrderedJSON, top: Bool) throws(Issue) -> Spec.View {
        guard case .object(let fields) = json else { throw .invalid("a layer is not a JSON object") }
        var view = Spec.View()
        for field in fields {
            let key = field.key
            if ["vconcat", "hconcat", "concat", "facet", "repeat", "spec"].contains(key) {
                throw .outside("uses `\(key)`; write one chart per block")
            }
            if key == "projection" { throw .outside("uses `projection`; draw maps with a geojson block") }
            if key == "datasets" || key == "selection" { throw .outside("uses `\(key)`") }
            if VegaLiteSubset.ignoredTopLevelKeys.contains(key) {
                guard top else { throw .outside("uses `\(key)` inside a layer") }
                continue
            }
            guard VegaLiteSubset.topLevelKeys.contains(key) else { throw .outside("uses `\(key)`") }
        }
        if let data = json["data"] { view.data = try dataSource(data) }
        if case .array(let transforms)? = json["transform"] {
            view.transforms = try transforms.map(transform)
        } else if json["transform"] != nil {
            throw .invalid("transform must be a list")
        }
        if case .array(let params)? = json["params"] {
            view.params = try params.map(param)
        }
        if let markJSON = json["mark"] { view.mark = try mark(markJSON) }
        if case .object(let channels)? = json["encoding"] {
            for channel in channels {
                guard let name = Spec.Channel(rawValue: channel.key) else {
                    if ["theta2", "radius", "radius2"].contains(channel.key) {
                        throw .outside("uses the `\(channel.key)` channel")
                    }
                    if ["row", "column", "facet"].contains(channel.key) {
                        throw .outside("uses the `\(channel.key)` channel; write one chart per block")
                    }
                    throw .outside("uses the `\(channel.key)` channel")
                }
                if case .array(let items) = channel.value {
                    guard name == .tooltip || name == .detail || name == .order else {
                        throw .invalid("`\(channel.key)` takes one definition")
                    }
                    view.groupingFields[name] = try items.map { item throws(Issue) in try fieldDef(item, channel: name) }
                    continue
                }
                let def = try fieldDef(channel.value, channel: name)
                // A grouped mark takes one slot per offset value, so the offset
                // field has to be a category. A continuous offset scale draws
                // nothing in the official renderer (it takes no mark width).
                if name == .xOffset || name == .yOffset, let field = def.field, let type = def.type, !type.isDiscrete,
                   def.timeUnit == nil {
                    throw .outside("offsets `\(field)` continuously; group by a nominal field")
                }
                if name == .tooltip || name == .detail {
                    view.groupingFields[name] = [def]
                    continue
                }
                var conditions: [Spec.Condition] = []
                if let condition = channel.value["condition"] {
                    let items: [OrderedJSON] = if case .array(let list) = condition { list } else { [condition] }
                    conditions = try items.map(self.condition)
                }
                view.encoding[name] = Spec.ChannelDef(field: def, conditions: conditions)
            }
        } else if json["encoding"] != nil {
            throw .invalid("encoding must be an object")
        }
        if case .array(let layers)? = json["layer"] {
            view.layers = try layers.map { layer throws(Issue) in try self.view(layer, top: false) }
        }
        if case .object(let resolve)? = json["resolve"] {
            for entry in resolve {
                guard ["scale", "axis", "legend"].contains(entry.key) else { throw .outside("resolves `\(entry.key)`") }
                guard entry.key == "scale", case .object(let channels) = entry.value else { continue }
                for channel in channels where channel.value.stringValue == "independent" {
                    if let name = Spec.Channel(rawValue: channel.key) { view.independentScales.insert(name) }
                }
            }
        }
        if view.mark == nil && view.layers.isEmpty {
            throw .invalid("a chart needs a `mark` or a `layer`")
        }
        return view
    }

    /// The selections agents write: a tap on `fields` or an encoding, a
    /// `pointermove` scrub on x with `nearest`, and an interval on x.
    func param(_ json: OrderedJSON) throws(Issue) -> Spec.Param {
        guard let select = json["select"] else { throw .outside("uses a variable param; only selections are drawn") }
        guard let name = json["name"]?.stringValue else { throw .invalid("a param needs a `name`") }
        let bindsLegend = json["bind"]?.stringValue.map { VegaLiteSubset.selectionBindings.contains($0) } ?? false
        if json["bind"] != nil, !bindsLegend { throw .outside("binds a param to a control") }
        let typeName = select.stringValue ?? select["type"]?.stringValue ?? ""
        guard VegaLiteSubset.selectionTypes.contains(typeName) else { throw .invalid("selection type `\(typeName)`") }
        let kind: Spec.Param.Kind = typeName == "interval" ? .interval : .point
        var encodings: [Spec.Channel] = []
        for raw in Self.strings(select["encodings"]) {
            let channel = Spec.Channel(rawValue: raw)
            guard let channel, VegaLiteSubset.selectionEncodings.contains(raw) else {
                throw .outside("selects on the `\(raw)` encoding")
            }
            encodings.append(channel)
        }
        let fields = Self.strings(select["fields"])
        var trigger: Spec.Param.Trigger = kind == .interval ? .drag : .tap
        if kind == .interval {
            guard encodings == [.x], fields.isEmpty else { throw .outside("brushes an interval off x; only `encodings: [\"x\"]` is drawn") }
        } else if let on = select["on"] {
            guard let event = on.stringValue, VegaLiteSubset.selectionEvents.contains(event) else {
                throw .outside("selects on an event Oppi does not draw")
            }
            if event != "click" { trigger = .scrub }
        }
        if bindsLegend, kind != .point { throw .invalid("only a point selection binds to the legend") }
        return Spec.Param(
            name: name, kind: kind, trigger: trigger, fields: fields, encodings: encodings,
            nearest: select["nearest"]?.boolValue ?? false, bindsLegend: bindsLegend
        )
    }

    func dataSource(_ json: OrderedJSON) throws(Issue) -> Spec.DataSource {
        if case .string(let url)? = json["url"] {
            if let scheme = url.split(separator: ":", maxSplits: 1).first, url.contains(":"),
               scheme.allSatisfy({ $0.isLetter }), scheme.count > 1 {
                throw .outside(VegaLiteReason.notLocalFile.text(["url": url]))
            }
            var format = Spec.DataFormat()
            if let formatJSON = json["format"] {
                format.type = formatJSON["type"]?.stringValue
                format.property = formatJSON["property"]?.stringValue
                format.delimiter = formatJSON["delimiter"]?.stringValue
                if case .object(let parse)? = formatJSON["parse"] {
                    for entry in parse { format.parse[entry.key] = entry.value.stringValue ?? "" }
                }
            }
            return .url(url, format)
        }
        if case .array(let values)? = json["values"] {
            guard values.count <= VegaLiteBudget.inlineRows else {
                throw .outside(VegaLiteReason.inlineTooManyRows.text([
                    "rows": VegaLiteReason.rows(values.count),
                    "cap": VegaLiteReason.rows(VegaLiteBudget.inlineRows),
                ]))
            }
            return .values(values)
        }
        if case .string(let name)? = json["name"], !name.trimmingCharacters(in: .whitespaces).isEmpty {
            return .named(name)
        }
        if json["name"] != nil { throw .invalid("data `name` must be text") }
        if json["sequence"] != nil || json["graticule"] != nil || json["sphere"] != nil {
            throw .outside("uses a data generator")
        }
        throw .invalid(VegaLiteReason.dataNeedsSource.text())
    }

    func expression(_ text: String) throws(Issue) -> VegaLiteExpression {
        do {
            return try VegaLiteExpression.parse(text, params: params)
        } catch {
            switch error {
            case .outside(let message): throw .outside(message)
            case .syntax(let message): throw .invalid(message)
            }
        }
    }

    func transform(_ json: OrderedJSON) throws(Issue) -> Spec.Transform {
        let known = ["filter", "calculate", "aggregate", "window", "fold", "timeUnit", "joinaggregate", "bin", "density", "loess", "regression", "quantile", "lookup", "pivot", "flatten", "impute", "sample", "stack", "extent", "sort"]
        guard case .object(let fields) = json, let kind = fields.first(where: { known.contains($0.key) })?.key else {
            throw .invalid("unknown transform")
        }
        guard VegaLiteSubset.transforms.contains(kind) else { throw .outside("uses the `\(kind)` transform") }
        if let filter = json["filter"] { return .filter(try self.filter(filter)) }
        if let calculate = json["calculate"]?.stringValue {
            guard let name = json["as"]?.stringValue else { throw .invalid("calculate needs `as`") }
            return .calculate(try expression(calculate), as: name)
        }
        if case .array(let ops)? = json["aggregate"] {
            return .aggregate(try ops.map(aggregate), groupby: Self.strings(json["groupby"]))
        }
        if case .array(let ops)? = json["window"] {
            let windowOps = try ops.map { op throws(Issue) -> Spec.WindowOp in
                guard let name = op["op"]?.stringValue else { throw .invalid("window op needs `op`") }
                guard VegaLiteSubset.windowOps.contains(name) else { throw .outside("uses window op `\(name)`") }
                guard let output = op["as"]?.stringValue else { throw .invalid("window op needs `as`") }
                return Spec.WindowOp(op: name, field: op["field"]?.stringValue, param: op["param"]?.doubleValue.map { Int($0) }, outputName: output)
            }
            var frame: (Int?, Int?) = (nil, 0)
            if case .array(let bounds)? = json["frame"], bounds.count == 2 {
                frame = (bounds[0].doubleValue.map { Int($0) }, bounds[1].doubleValue.map { Int($0) })
            }
            var sort: [Spec.SortField] = []
            if case .array(let fields)? = json["sort"] {
                sort = fields.compactMap { item in
                    item["field"]?.stringValue.map { Spec.SortField(field: $0, descending: item["order"]?.stringValue == "descending") }
                }
            }
            let ignorePeers = if case .bool(true)? = json["ignorePeers"] { true } else { false }
            return .window(windowOps, frame: frame, sort: sort, groupby: Self.strings(json["groupby"]), ignorePeers: ignorePeers)
        }
        if case .array(let fields)? = json["fold"] {
            let names = Self.strings(json["as"])
            return .fold(fields.compactMap(\.stringValue), key: names.first ?? "key", value: names.count > 1 ? names[1] : "value")
        }
        if let unitJSON = json["timeUnit"] {
            let raw = unitJSON.stringValue ?? unitJSON["unit"]?.stringValue ?? ""
            guard let unit = VegaLiteTimeUnit(raw) else { throw .outside("uses time unit `\(raw)`") }
            guard let field = json["field"]?.stringValue, let name = json["as"]?.stringValue else {
                throw .invalid("timeUnit needs `field` and `as`")
            }
            return .timeUnit(unit, field: field, as: name)
        }
        throw .invalid("`\(kind)` is missing its fields")
    }

    func aggregate(_ json: OrderedJSON) throws(Issue) -> Spec.Aggregate {
        guard let op = json["op"]?.stringValue else { throw .invalid("aggregate needs `op`") }
        guard VegaLiteSubset.aggregates.contains(op) else { throw .outside("uses aggregate `\(op)`") }
        let field = json["field"]?.stringValue
        guard let name = json["as"]?.stringValue else { throw .invalid("aggregate needs `as`") }
        return Spec.Aggregate(op: op, field: field, outputName: name)
    }

    func filter(_ json: OrderedJSON) throws(Issue) -> Spec.Filter {
        if case .string(let text) = json { return .expression(try expression(text)) }
        guard case .object = json else { throw .invalid("filter must be an expression or a predicate") }
        if let name = json["param"]?.stringValue {
            return .selection(name, empty: json["empty"]?.boolValue ?? true)
        }
        if json["and"] != nil || json["or"] != nil || json["not"] != nil {
            throw .outside("combines filter predicates with and/or/not")
        }
        guard let field = json["field"]?.stringValue else { throw .invalid("filter predicate needs `field`") }
        var unit: VegaLiteTimeUnit?
        if let raw = json["timeUnit"]?.stringValue {
            guard let parsed = VegaLiteTimeUnit(raw) else { throw .outside("uses time unit `\(raw)`") }
            unit = parsed
        }
        let test: Spec.Predicate
        if let value = json["equal"] { test = .equal(value.value) }
        else if let value = json["lt"] { test = .less(value.value, orEqual: false) }
        else if let value = json["lte"] { test = .less(value.value, orEqual: true) }
        else if let value = json["gt"] { test = .greater(value.value, orEqual: false) }
        else if let value = json["gte"] { test = .greater(value.value, orEqual: true) }
        else if case .array(let bounds)? = json["range"], bounds.count == 2 {
            test = .range(bounds[0] == .null ? nil : bounds[0].value, bounds[1] == .null ? nil : bounds[1].value)
        }
        else if case .array(let values)? = json["oneOf"] { test = .oneOf(values.map(\.value)) }
        else if let valid = json["valid"]?.boolValue { test = .valid(valid) }
        else { throw .outside("uses a filter predicate Oppi does not draw") }
        return .predicate(field: field, timeUnit: unit, test: test)
    }

    func mark(_ json: OrderedJSON) throws(Issue) -> Spec.Mark {
        let typeName: String
        var props: [OrderedJSON.Field] = []
        switch json {
        case .string(let name): typeName = name
        case .object(let fields):
            guard let name = json["type"]?.stringValue else { throw .invalid("mark needs a `type`") }
            typeName = name
            props = fields
        default: throw .invalid("mark must be a name or an object")
        }
        guard let type = Spec.MarkType(rawValue: typeName) else {
            if Self.laterMarks.contains(typeName) { throw .outside("uses the `\(typeName)` mark") }
            throw .invalid("unknown mark `\(typeName)`")
        }
        var mark = Spec.Mark(type: type)
        for prop in props {
            let v = prop.value
            switch prop.key {
            case "color": mark.color = v.stringValue
            case "fill": mark.fill = v.stringValue
            case "stroke": mark.stroke = v.stringValue
            case "opacity": mark.opacity = v.doubleValue
            case "fillOpacity": mark.fillOpacity = v.doubleValue
            case "strokeOpacity": mark.strokeOpacity = v.doubleValue
            case "strokeWidth": mark.strokeWidth = v.doubleValue
            case "strokeDash":
                if case .array(let items) = v { mark.strokeDash = items.compactMap(\.doubleValue) }
            case "interpolate":
                let name = v.stringValue ?? ""
                guard VegaLiteSubset.interpolations.contains(name) else { throw .outside("uses interpolate `\(name)`") }
                mark.interpolate = name
            case "point": mark.point = v.boolValue ?? (v.objectFields != nil)
            case "size": mark.size = v.doubleValue
            case "filled": mark.filled = v.boolValue
            case "shape": mark.shape = v.stringValue
            case "cornerRadius": mark.cornerRadius = v.doubleValue
            case "cornerRadiusEnd": mark.cornerRadiusEnd = v.doubleValue
            case "orient": mark.orient = v.stringValue
            case "clip": mark.clip = v.boolValue ?? false
            case "align": mark.align = v.stringValue
            case "baseline": mark.baseline = v.stringValue
            case "dx": mark.dx = v.doubleValue ?? 0
            case "dy": mark.dy = v.doubleValue ?? 0
            case "fontSize": mark.fontSize = v.doubleValue
            case "fontWeight": mark.fontWeight = v.stringValue ?? v.doubleValue.map { String(Int($0)) }
            case "text": mark.text = v.stringValue
            case "angle": mark.angle = v.doubleValue
            case "tooltip": mark.tooltip = v.boolValue ?? (v.objectFields != nil)
            case "width": mark.width = v.doubleValue
            case "height": mark.height = v.doubleValue
            case "outerRadius": mark.outerRadius = v.doubleValue
            case "radius": mark.radius = v.doubleValue
            default:
                // Style keys the native renderer does not draw are warnings in
                // the validator; the chart draws without them.
                continue
            }
        }
        return mark
    }

    func condition(_ json: OrderedJSON) throws(Issue) -> Spec.Condition {
        let test: Spec.Condition.Test
        if let name = json["param"]?.stringValue {
            test = .param(name, empty: json["empty"]?.boolValue ?? true)
        } else if let text = json["test"]?.stringValue {
            test = .expression(try expression(text))
        } else if let name = json["test"]?["param"]?.stringValue {
            test = .param(name, empty: json["test"]?["empty"]?.boolValue ?? true)
        } else {
            throw .outside("uses a condition Oppi does not draw")
        }
        return Spec.Condition(test: test, def: try fieldDef(json, channel: nil))
    }

    func fieldDef(_ json: OrderedJSON, channel: Spec.Channel?) throws(Issue) -> Spec.FieldDef {
        guard case .object(let fields) = json else {
            if json == .null { return Spec.FieldDef(value: .null) }
            throw .invalid("`\(channel?.rawValue ?? "condition")` must be an object")
        }
        var def = Spec.FieldDef()
        for entry in fields {
            let v = entry.value
            switch entry.key {
            case "field":
                guard let name = v.stringValue else { throw .outside("uses a non-text field") }
                def.field = name
            case "type":
                guard let type = Spec.DataType(rawValue: v.stringValue ?? "") else {
                    throw .outside("uses type `\(v.stringValue ?? "?")`")
                }
                def.type = type
            case "aggregate":
                guard let op = v.stringValue, VegaLiteSubset.aggregates.contains(op) else { throw .outside("uses an aggregate Oppi does not draw") }
                def.aggregate = op
            case "timeUnit":
                let raw = v.stringValue ?? v["unit"]?.stringValue ?? ""
                guard let unit = VegaLiteTimeUnit(raw) else { throw .outside("uses time unit `\(raw)`") }
                def.timeUnit = unit
            case "title":
                def.title = Self.title(v)
            case "axis":
                def.axis = v == .null ? nil : try axis(v)
                def.hidesAxis = v == .null
            case "legend":
                def.legend = v == .null ? nil : try legend(v)
            case "scale":
                def.scale = v == .null ? nil : try scale(v)
            case "sort":
                def.sort = sort(v)
            case "stack":
                def.stack = v == .null ? "none" : (v.boolValue.map { $0 ? "zero" : "none" } ?? v.stringValue)
                if let stack = def.stack, !["zero", "none"].contains(stack) {
                    throw .outside("stacks with `\(stack)`")
                }
            case "format":
                guard let text = v.stringValue else { throw .outside("uses an object format") }
                def.format = text
            case "formatType":
                guard let type = v.stringValue, ["number", "time", "utc"].contains(type) else {
                    throw .outside("uses a custom formatType")
                }
                def.formatType = type
            case "value": def.value = v.value
            case "datum": def.datum = v.value
            case "bin":
                if v != .bool(false) && v != .null { throw .outside("bins a field") }
            case "condition", "band", "param", "test", "empty":
                continue
            default:
                throw .outside("uses `\(entry.key)` in an encoding")
            }
        }
        // A secondary channel shares its primary's axis and adds nothing to it.
        if channel == .x2 || channel == .y2 { def.axis = nil }
        if def.type == nil, def.timeUnit != nil { def.type = .temporal }
        if def.type == nil, def.aggregate != nil { def.type = .quantitative }
        return def
    }

    static func title(_ json: OrderedJSON) -> Spec.Title {
        if json == .null { return .hidden }
        if let text = lines(json) { return text.isEmpty ? .hidden : .text(text) }
        return .automatic
    }

    func axis(_ json: OrderedJSON) throws(Issue) -> Spec.Axis {
        var axis = Spec.Axis()
        guard case .object(let fields) = json else { return axis }
        for entry in fields {
            let v = entry.value
            switch entry.key {
            case "title": axis.title = Self.title(v)
            case "orient": axis.orient = v.stringValue
            case "format": axis.format = v.stringValue
            case "formatType": axis.formatType = v.stringValue
            case "labelExpr": if let text = v.stringValue { axis.labelExpr = try expression(text) }
            case "labelAngle": axis.labelAngle = v.doubleValue
            case "tickCount": axis.tickCount = v.doubleValue.map { Int($0) }
            case "values": if case .array(let items) = v { axis.values = items.map(\.value) }
            case "grid": axis.grid = v.boolValue
            case "labels": axis.labels = v.boolValue ?? true
            case "ticks": axis.ticks = v.boolValue ?? true
            case "domain": axis.domain = v.boolValue ?? true
            default: continue
            }
        }
        return axis
    }

    func legend(_ json: OrderedJSON) throws(Issue) -> Spec.Legend {
        var legend = Spec.Legend()
        guard case .object(let fields) = json else { return legend }
        for entry in fields {
            let v = entry.value
            switch entry.key {
            case "title": legend.title = Self.title(v)
            case "orient": legend.orient = v.stringValue
            case "direction": legend.direction = v.stringValue
            case "format": legend.format = v.stringValue
            case "labelExpr": if let text = v.stringValue { legend.labelExpr = try expression(text) }
            case "values": if case .array(let items) = v { legend.values = items.map(\.value) }
            default: continue
            }
        }
        return legend
    }

    func scale(_ json: OrderedJSON) throws(Issue) -> Spec.Scale {
        var scale = Spec.Scale()
        guard case .object(let fields) = json else { return scale }
        for entry in fields {
            let v = entry.value
            switch entry.key {
            case "type":
                let type = v.stringValue ?? ""
                guard VegaLiteSubset.scaleTypes.contains(type) else { throw .outside("uses a `\(type)` scale") }
                scale.type = type
            case "domain":
                if case .array(let items) = v {
                    scale.domain = items.map(\.value)
                } else if v["param"] == nil, v.stringValue != "unaggregated" {
                    throw .outside("uses a scale domain Oppi does not draw")
                }
            case "domainMin": scale.domainMin = v.doubleValue
            case "domainMax": scale.domainMax = v.doubleValue
            case "domainMid": scale.domainMid = v.doubleValue
            case "range":
                if case .array(let items) = v { scale.range = items.map(\.value) }
            case "scheme": scale.scheme = v.stringValue ?? v["name"]?.stringValue
            case "reverse": scale.reverse = v.boolValue ?? false
            case "zero": scale.zero = v.boolValue
            case "nice": scale.nice = v.boolValue ?? (v.doubleValue != nil)
            case "clamp": scale.clamp = v.boolValue ?? false
            case "padding": scale.padding = v.doubleValue
            case "paddingInner": scale.paddingInner = v.doubleValue
            case "paddingOuter": scale.paddingOuter = v.doubleValue
            default: continue
            }
        }
        return scale
    }

    func sort(_ json: OrderedJSON) -> Spec.Sort {
        switch json {
        case .null: return .none
        case .string(let text):
            if text == "ascending" { return .ascending }
            if text == "descending" { return .descending }
            let descending = text.hasPrefix("-")
            let name = descending ? String(text.dropFirst()) : text
            if let channel = Spec.Channel(rawValue: name) { return .channel(channel, descending: descending) }
            return .automatic
        case .array(let items): return .values(items.map(\.value))
        case .object:
            let descending = json["order"]?.stringValue == "descending"
            if let field = json["field"]?.stringValue {
                return .field(field, op: json["op"]?.stringValue, descending: descending)
            }
            if let encoding = json["encoding"]?.stringValue, let channel = Spec.Channel(rawValue: encoding) {
                return .channel(channel, descending: descending)
            }
            return descending ? .descending : .ascending
        default: return .automatic
        }
    }

    static func strings(_ json: OrderedJSON?) -> [String] {
        guard case .array(let items)? = json else { return [] }
        return items.compactMap(\.stringValue)
    }
}

// MARK: - OrderedJSON reading

extension OrderedJSON {
    var stringValue: String? {
        if case .string(let text) = self { return text }
        return nil
    }

    var doubleValue: Double? {
        if case .number(let text) = self { return Double(text) }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let flag) = self { return flag }
        return nil
    }

    var objectFields: [Field]? {
        if case .object(let fields) = self { return fields }
        return nil
    }

    /// The JSON scalar as a chart value; objects read as null.
    var value: VegaLiteValue {
        switch self {
        case .null: .null
        case .bool(let flag): .bool(flag)
        case .number(let text): .number(Double(text) ?? .nan)
        case .string(let text): .string(text)
        case .array(let items): .array(items.map(\.value))
        case .object: .null
        }
    }
}
