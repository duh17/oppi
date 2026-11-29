import Foundation

/// What the native renderer draws, by name. `protocol/vega-lite-subset.json`
/// is the same table: the renderer's tests and the view-check skill script
/// both read it, so the app and the validator agents run cannot disagree
/// about the subset. Change both together.
enum VegaLiteSubset {
    /// `facet`, `spec`, `columns` and the concats compose views, at the top level only;
    /// `repeat` and its `spec` arrive rewritten as a concat (`VegaLiteNormalizer`).
    static let topLevelKeys: Set<String> = ["$schema", "title", "description", "width", "height", "data", "transform", "params", "mark", "encoding", "layer", "resolve", "name", "facet", "spec", "columns", "concat", "hconcat", "vconcat", "repeat"]
    /// Accepted at the top level and not drawn: Oppi applies its own theme and spacing.
    static let ignoredTopLevelKeys: Set<String> = ["config", "background", "padding", "autosize", "usermeta", "spacing", "align", "bounds", "center"]
    /// Composite marks, drawn as the layers Vega-Lite expands them into.
    static let compositeMarks: Set<String> = ["errorbar", "errorband"]
    static let marks: Set<String> = Set(VegaLiteSpec.MarkType.allCases.map(\.rawValue)).union(compositeMarks)
    /// Mark properties the renderer reads; others are drawn without.
    static let markProperties: Set<String> = ["type", "color", "fill", "stroke", "opacity", "fillOpacity", "strokeOpacity", "strokeWidth", "strokeDash", "interpolate", "point", "size", "filled", "shape", "cornerRadius", "cornerRadiusEnd", "orient", "clip", "tooltip", "align", "baseline", "dx", "dy", "fontSize", "fontWeight", "text", "angle", "width", "height", "outerRadius", "radius", "thickness", "extent", "center", "ticks", "rule", "band", "borders"]
    /// Extents an `errorbar` or `errorband` draws around the mean or median.
    static let errorExtents: Set<String> = ["stderr", "stdev", "ci", "iqr"]
    /// Vega-Lite marks the Vega engine draws instead of the native renderer.
    static let laterMarks: Set<String> = ["trail", "geoshape", "image", "boxplot"]
    /// Keys that compose views: allowed at the top level only.
    static let compositionKeys: Set<String> = ["facet", "spec", "concat", "hconcat", "vconcat", "columns"]
    /// `row`, `column` and `facet` become a facet of the rest of the view.
    static let channels: Set<String> = Set(VegaLiteSpec.Channel.allCases.map(\.rawValue)).union(["row", "column", "facet"])
    static let fieldKeys: Set<String> = ["field", "type", "aggregate", "timeUnit", "title", "axis", "legend", "scale", "sort", "stack", "format", "formatType", "condition", "value", "datum", "bin"]
    /// Keys of a facet field (`facet`, `row`, `column`); headers draw in Oppi's theme.
    static let facetFieldKeys: Set<String> = ["field", "type", "title", "sort", "format", "formatType", "header", "columns", "spacing", "align", "center", "bounds"]
    /// `bin` parameters, on an encoding (x or y) or the `bin` transform.
    static let binKeys: Set<String> = ["maxbins", "step", "steps", "extent", "nice", "base", "divide", "minstep", "anchor", "binned"]
    static let stackOffsets: Set<String> = ["zero", "normalize", "center"]
    static let regressionMethods: Set<String> = ["linear", "log", "exp", "pow", "quad", "poly"]
    static let types: Set<String> = ["quantitative", "temporal", "ordinal", "nominal"]
    static let aggregates: Set<String> = ["count", "sum", "mean", "average", "median", "min", "max", "distinct", "stdev", "stdevp", "variance", "variancep", "stderr", "q1", "q3", "ci0", "ci1"]
    /// Each also in its `utc` form.
    static let timeUnits: Set<String> = ["year", "quarter", "month", "yearmonth", "yearmonthdate", "monthdate", "date", "day", "week", "yearweek", "hours"]
    static let scaleTypes: Set<String> = ["linear", "log", "sqrt", "time", "utc", "band", "point", "ordinal", "threshold"]
    static let scaleKeys: Set<String> = ["type", "domain", "domainMin", "domainMax", "domainMid", "range", "scheme", "reverse", "zero", "nice", "clamp", "padding", "paddingInner", "paddingOuter"]
    static let axisKeys: Set<String> = ["title", "orient", "format", "formatType", "labelExpr", "labelAngle", "tickCount", "values", "grid", "labels", "ticks", "domain"]
    static let legendKeys: Set<String> = ["title", "orient", "direction", "format", "labelExpr", "values"]
    static let transforms: Set<String> = ["filter", "calculate", "aggregate", "joinaggregate", "window", "fold", "timeUnit", "bin", "regression", "loess"]
    static let windowOps: Set<String> = ["row_number", "rank", "count", "sum", "mean", "average", "min", "max", "first_value", "last_value", "lag", "lead"]
    static let interpolations: Set<String> = ["linear", "monotone", "step", "step-before", "step-after"]
    /// Selection params: a `point` on `fields` or these encodings, or an
    /// `interval` on `encodings: ["x"]` only.
    static let selectionTypes: Set<String> = ["point", "interval"]
    static let selectionEncodings: Set<String> = ["x", "y", "color", "fill", "stroke", "shape", "xOffset", "yOffset"]
    /// `on` for a point selection: a tap, or a scrub (the pointer aliases).
    static let selectionEvents: Set<String> = ["click", "pointermove", "mousemove", "pointerover", "mouseover"]
    /// `bind` on a point selection: `legend` makes the chart's legend chips set it.
    static let selectionBindings: Set<String> = ["legend"]
    static let expressionFunctions: Set<String> = [
        "abs", "ceil", "floor", "round", "sqrt", "pow", "log", "exp", "min", "max", "clamp",
        "isValid", "toNumber", "toString", "format", "timeFormat", "utcFormat",
        "year", "month", "date", "day", "hours",
    ]
    static let expressionConstants: Set<String> = ["datum", "true", "false", "null", "NaN", "Infinity", "PI", "E"]
}

/// The reasons the app and `oppi render` (`server/src/view-check/check-view.ts`) both print, so the reason an agent
/// reads from the checker is the one the card shows. `protocol/vega-lite-subset.json` holds
/// the same templates (the device locale never changes them); `VegaLiteSpecTests` compares them.
enum VegaLiteReason: String, CaseIterable, Sendable {
    case invalidJSON
    case notLocalFile
    case dataNeedsSource
    case inlineTooManyRows
    case fileUnreadable
    case fileTooLarge
    case fileTooManyRows
    case engineTooManyRows

    var template: String {
        switch self {
        case .invalidJSON: "the spec is not valid JSON"
        case .notLocalFile: "reads `{url}`; data must be a local file"
        case .dataNeedsSource: "data needs a `url` or `values`"
        case .inlineTooManyRows: "has {rows} inline rows (cap {cap}); put them in a file"
        case .fileUnreadable: "{file} could not be read"
        case .fileTooLarge: "{file} is {size} (cap {cap} for {type})"
        case .fileTooManyRows: "{file} has {rows} rows (cap {cap})"
        case .engineTooManyRows: "has {rows} rows for the chart engine (cap {cap})"
        }
    }

    /// The reason with its placeholders filled: `\{url\}`, `\{file\}`, `\{size\}`, `\{cap\}`, `\{type\}`, `\{rows\}`.
    func text(_ values: [String: String] = [:]) -> String {
        var text = template
        for (key, value) in values { text = text.replacingOccurrences(of: "{\(key)}", with: value) }
        return text
    }

    /// A row count in a shared reason: grouped, and the same on a device in any locale.
    static func rows(_ count: Int) -> String {
        count.formatted(.number.locale(Locale(identifier: "en_US")))
    }

    /// The kind a reason's text is one of, when it is one: the template's own words
    /// around its placeholders, in order. A filled-in reason (`x.csv is 6 MB (cap 5
    /// MB for CSV)`) names its kind without anything keeping the file's name.
    static func kind(of text: String) -> Self? {
        allCases.first { $0.matches(text) }
    }

    /// Each fixed piece of the template, between its `{placeholder}`s.
    private var fixedParts: [String] {
        var parts: [String] = []
        var piece = ""
        var inPlaceholder = false
        for character in template {
            switch character {
            case "{" where !inPlaceholder:
                parts.append(piece)
                piece = ""
                inPlaceholder = true
            case "}" where inPlaceholder:
                inPlaceholder = false
            default:
                if !inPlaceholder { piece.append(character) }
            }
        }
        parts.append(piece)
        return parts
    }

    /// Every fixed piece in order, with a value between each pair: a placeholder's
    /// value is never empty, so `has {rows} rows (cap {cap})` needs both numbers.
    private func matches(_ text: String) -> Bool {
        var rest = Substring(text)
        for (index, piece) in fixedParts.enumerated() where !piece.isEmpty {
            guard let found = rest.range(of: piece) else { return false }
            if index == 0 {
                guard found.lowerBound == rest.startIndex else { return false }
            } else if found.lowerBound == rest.startIndex {
                return false
            }
            rest = rest[found.upperBound...]
        }
        // A template that ends in a placeholder takes whatever is left.
        return fixedParts.last?.isEmpty == true || rest.isEmpty
    }

    static var templates: [String: String] {
        Dictionary(uniqueKeysWithValues: allCases.map { ($0.rawValue, $0.template) })
    }
}
