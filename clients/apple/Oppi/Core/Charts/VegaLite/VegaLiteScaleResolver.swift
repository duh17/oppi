import CoreGraphics
import Foundation

/// Builds every scale a chart needs from its layers: position scales map to
/// the plot rect, colour scales to theme or spec colours, and opacity, size,
/// and stroke width scales to their default ranges. Layers share a scale per
/// channel unless `resolve.scale` makes it independent, as in Vega-Lite.
struct VegaLiteScales {
    typealias Spec = VegaLiteSpec

    enum Scale {
        case continuous(VegaLiteContinuousScale)
        case band(VegaLiteBandScale)
        /// Discrete values to colours (nominal and ordinal colour).
        case ordinalColor([VegaLiteValue], [CGColor])
        /// Continuous values to a ramp; `mid` splits a diverging scheme.
        case sequentialColor(VegaLiteContinuousScale, stops: [VegaLiteColor], mid: Double?)
        case thresholdColor([Double], [CGColor])
        /// `scale: null`: the field holds the colour itself.
        case literalColor
        /// Continuous values to a numeric range (opacity, size, strokeWidth).
        case continuousNumber(VegaLiteContinuousScale)
        case ordinalNumber([VegaLiteValue], [Double])
    }

    struct Key: Hashable {
        let channel: Spec.Channel
        let group: Int
    }

    /// One channel's scale, the defs that feed it, and what its axis or
    /// legend should say.
    struct Resolved {
        let scale: Scale
        let type: Spec.DataType
        let defs: [Spec.FieldDef]
        let isTime: Bool
        let isUTC: Bool
        let timeUnit: VegaLiteTimeUnit?
        /// Layer indexes drawn with this scale.
        let layers: [Int]
    }

    private(set) var resolved: [Key: Resolved] = [:]
    let independent: Set<Spec.Channel>

    func key(_ channel: Spec.Channel, layer: Int) -> Key {
        let base = channel.scaleChannel
        return Key(channel: base, group: independent.contains(base) ? layer : 0)
    }

    func scale(_ channel: Spec.Channel, layer: Int) -> Resolved? {
        resolved[key(channel, layer: layer)]
    }

    static let colorChannels: Set<Spec.Channel> = [.color, .fill, .stroke]
    static let numberChannels: Set<Spec.Channel> = [.opacity, .fillOpacity, .strokeOpacity, .size, .strokeWidth]

    // MARK: Building

    init(
        chart: VegaLiteChart,
        stacks: [Int: VegaLiteStack],
        plot: CGRect,
        theme: RenderTheme
    ) {
        independent = chart.independentScales
        var contributions: [Key: [(layer: Int, def: Spec.FieldDef, values: [VegaLiteValue])]] = [:]
        let channels: [Spec.Channel] = [.x, .x2, .y, .y2, .xOffset, .yOffset, .color, .fill, .stroke, .opacity, .fillOpacity, .strokeOpacity, .size, .strokeWidth]
        for (index, layer) in chart.layers.enumerated() {
            for channel in channels {
                guard let channelDef = layer.encoding[channel] else { continue }
                var defs = [channelDef.field] + channelDef.conditions.map(\.def)
                defs = defs.filter { $0.field != nil || $0.datum != nil }
                for def in defs {
                    var values: [VegaLiteValue]
                    if let stack = stacks[index], stack.measure == channel.scaleChannel, def.field == channelDef.field.field {
                        values = stack.extentValues
                    } else if let field = def.field {
                        values = layer.table.rows.map { layer.table.value($0, field) }
                    } else {
                        values = [def.datum ?? .null]
                    }
                    if def.type == .temporal {
                        values = values.map(Self.dateValue)
                    }
                    contributions[key(channel, layer: index), default: []].append((index, def, values))
                }
            }
        }
        for (key, items) in contributions where key.channel != .xOffset && key.channel != .yOffset {
            let layerIndexes = Array(Set(items.map(\.layer))).sorted()
            let defs = items.map(\.def)
            // The first def that says something about the scale wins, as in Vega-Lite's merge.
            let primary = defs.first { $0.field != nil } ?? defs[0]
            let scaleSpec = defs.compactMap(\.scale).first { $0 != Spec.Scale() } ?? primary.scale
            let type = primary.type ?? (primary.datum.map { if case .number = $0 { Spec.DataType.quantitative } else { .nominal } } ?? .nominal)
            let unit = defs.compactMap(\.timeUnit).first
            let isUTC = unit?.utc == true || scaleSpec?.type == "utc"
            let marks = layerIndexes.map { chart.layers[$0].mark.type }
            let values = items.flatMap(\.values)
            let isTime = type == .temporal || unit != nil
            let scale = Self.build(
                channel: key.channel,
                type: type,
                spec: scaleSpec,
                hasScale: defs.allSatisfy { $0.scale != nil },
                values: values,
                // Datum-only domains (`color: {datum: "Pace"}` per layer) keep layer order.
                sort: defs.contains { $0.field != nil } ? primary.sort : .none,
                marks: marks,
                plot: plot,
                theme: theme,
                isUTC: isUTC,
                stacked: layerIndexes.contains { stacks[$0]?.measure == key.channel }
            )
            resolved[key] = Resolved(
                scale: scale, type: type, defs: defs, isTime: isTime, isUTC: isUTC, timeUnit: unit, layers: layerIndexes
            )
        }
        // A grouped mark nests an offset band inside each position band: Vega-Lite
        // gives xOffset/yOffset a band scale over the parent's bandwidth, so the
        // groups tile the band side by side. A continuous parent drops the offset
        // ("xOffset dropped because x is continuous"), which the layout then draws
        // as one bar in the band.
        for (key, items) in contributions where key.channel == .xOffset || key.channel == .yOffset {
            let layerIndexes = Array(Set(items.map(\.layer))).sorted()
            let parentChannel: Spec.Channel = key.channel == .xOffset ? .x : .y
            guard let parent = resolved[self.key(parentChannel, layer: layerIndexes[0])],
                  case .band(let band) = parent.scale, !band.isPoint else { continue }
            let defs = items.map(\.def)
            let primary = defs.first { $0.field != nil } ?? defs[0]
            let spec = defs.compactMap(\.scale).first { $0 != Spec.Scale() } ?? primary.scale
            let domain = Self.discreteDomain(items.flatMap(\.values), explicit: spec?.domain, sort: primary.sort)
            let inner = spec?.paddingInner ?? spec?.padding ?? 0
            let nested = VegaLiteBandScale(
                domain: domain, range: (0, band.bandwidth),
                paddingInner: inner, paddingOuter: spec?.paddingOuter ?? spec?.padding ?? 0, isPoint: false
            )
            resolved[key] = Resolved(
                scale: .band(nested), type: primary.type ?? .nominal, defs: defs,
                isTime: false, isUTC: spec?.type == "utc", timeUnit: nil, layers: layerIndexes
            )
        }
    }

    static func dateValue(_ value: VegaLiteValue) -> VegaLiteValue {
        if case .string(let text) = value, let ms = VegaLiteDateParser.parse(text) { return .number(ms) }
        return value
    }

    // swiftlint:disable:next function_parameter_count
    private static func build(
        channel: Spec.Channel,
        type: Spec.DataType,
        spec: Spec.Scale?,
        hasScale: Bool,
        values: [VegaLiteValue],
        sort: Spec.Sort,
        marks: [Spec.MarkType],
        plot: CGRect,
        theme: RenderTheme,
        isUTC: Bool,
        stacked: Bool
    ) -> Scale {
        let spec = spec ?? Spec.Scale()
        let isPosition = channel == .x || channel == .y
        if colorChannels.contains(channel), !hasScale { return .literalColor }
        let explicitType = spec.type
        let discrete = explicitType.map { ["band", "point", "ordinal"].contains($0) } ?? type.isDiscrete

        if isPosition {
            // Continuous y grows upward; discrete y lists its first value at the top.
            let range: (Double, Double) = channel == .x || discrete
                ? (channel == .x ? (Double(plot.minX), Double(plot.maxX)) : (Double(plot.minY), Double(plot.maxY)))
                : (Double(plot.maxY), Double(plot.minY))
            let oriented = spec.reverse ? (range.1, range.0) : range
            if discrete {
                let domain = discreteDomain(values, explicit: spec.domain, sort: sort)
                let usesBand = explicitType == "band" || (explicitType == nil && marks.contains { $0 == .bar || $0 == .rect })
                if usesBand {
                    let isRect = marks.allSatisfy { $0 == .rect }
                    let inner = spec.paddingInner ?? spec.padding ?? (isRect ? 0 : 0.1)
                    let outer = spec.paddingOuter ?? spec.padding ?? (isRect ? 0 : inner / 2)
                    return .band(VegaLiteBandScale(domain: domain, range: oriented, paddingInner: inner, paddingOuter: outer, isPoint: false))
                }
                return .band(VegaLiteBandScale(domain: domain, range: oriented, paddingInner: 1, paddingOuter: spec.padding ?? 0.5, isPoint: true))
            }
            let kind = continuousKind(explicitType, type: type, isUTC: isUTC)
            let domain = continuousDomain(
                values, spec: spec, kind: kind,
                zeroDefault: type == .quantitative && kind != .log && explicitType != "time",
                niceDefault: type == .quantitative
            )
            return .continuous(VegaLiteContinuousScale(kind: kind, domain: domain, range: oriented, clamp: spec.clamp))
        }

        if colorChannels.contains(channel) {
            if explicitType == "threshold" {
                let thresholds = (spec.domain ?? []).compactMap(\.finiteNumber)
                let colors = colorList(spec, count: thresholds.count + 1, theme: theme)
                return .thresholdColor(thresholds, colors)
            }
            if discrete {
                let domain = discreteDomain(values, explicit: spec.domain, sort: sort)
                var colors = colorList(spec, count: domain.count, theme: theme, ordinal: type == .ordinal)
                if spec.reverse { colors.reverse() }
                return .ordinalColor(domain, colors)
            }
            let kind = continuousKind(explicitType, type: type, isUTC: isUTC)
            let domain = continuousDomain(values, spec: spec, kind: kind, zeroDefault: false, niceDefault: false)
            var stops: [VegaLiteColor]
            if let range = spec.range?.compactMap({ VegaLiteColor(css: $0.string) }), range.count >= 2 {
                stops = range
            } else {
                // Vega-Lite's default range for a linear or sqrt colour scale is
                // Vega's `heatmap` range, yellowgreenblue.
                stops = VegaLiteScheme.ramp(spec.scheme ?? VegaLiteScheme.heatmapRamp)
                    ?? VegaLiteScheme.ramp(VegaLiteScheme.heatmapRamp) ?? []
            }
            if spec.reverse { stops.reverse() }
            return .sequentialColor(VegaLiteContinuousScale(kind: kind, domain: domain, range: (0, 1), clamp: true), stops: stops, mid: spec.domainMid)
        }

        // Opacity, size, stroke width.
        let numericRange: (Double, Double) = switch channel {
        case .size: (9, 361)
        case .strokeWidth: (1, 4)
        default: (0.3, 0.8)
        }
        let explicitRange = spec.range?.compactMap(\.finiteNumber)
        if discrete {
            let domain = discreteDomain(values, explicit: spec.domain, sort: sort)
            let outputs: [Double] = if let explicitRange, !explicitRange.isEmpty {
                domain.indices.map { explicitRange[$0 % explicitRange.count] }
            } else {
                domain.indices.map { i in
                    domain.count < 2 ? numericRange.1 : numericRange.0 + (numericRange.1 - numericRange.0) * Double(i) / Double(domain.count - 1)
                }
            }
            return .ordinalNumber(domain, outputs)
        }
        let kind = continuousKind(explicitType, type: type, isUTC: isUTC)
        let domain = continuousDomain(values, spec: spec, kind: kind, zeroDefault: channel == .size, niceDefault: false)
        let range = explicitRange.flatMap { $0.count >= 2 ? ($0[0], $0[$0.count - 1]) : nil } ?? numericRange
        return .continuousNumber(VegaLiteContinuousScale(kind: kind, domain: domain, range: spec.reverse ? (range.1, range.0) : range, clamp: true))
    }

    private static func continuousKind(_ explicit: String?, type: Spec.DataType, isUTC: Bool) -> VegaLiteContinuousScale.Kind {
        switch explicit {
        case "log": .log
        case "sqrt": .sqrt
        case "time": .time
        case "utc": .utc
        case "linear": .linear
        default: type == .temporal ? (isUTC ? .utc : .time) : .linear
        }
    }

    static func continuousDomain(
        _ values: [VegaLiteValue],
        spec: Spec.Scale,
        kind: VegaLiteContinuousScale.Kind,
        zeroDefault: Bool,
        niceDefault: Bool
    ) -> (Double, Double) {
        if let explicit = spec.domain?.compactMap({ dateValue($0).finiteNumber }), explicit.count >= 2 {
            var domain = (explicit[0], explicit[explicit.count - 1])
            if spec.nice == true {
                let niced = VegaLiteContinuousScale.niced(min(domain.0, domain.1), max(domain.0, domain.1))
                domain = domain.0 <= domain.1 ? niced : (niced.1, niced.0)
            }
            return domain
        }
        var lo = Double.infinity, hi = -Double.infinity
        for value in values {
            guard let n = value.finiteNumber else { continue }
            if kind == .log, n <= 0 { continue }
            lo = min(lo, n)
            hi = max(hi, n)
        }
        if !lo.isFinite {
            lo = 0
            hi = kind == .log ? 10 : 1
        }
        if spec.zero ?? zeroDefault, kind == .linear || kind == .sqrt {
            lo = min(lo, 0)
            hi = max(hi, 0)
        }
        if let domainMin = spec.domainMin { lo = domainMin }
        if let domainMax = spec.domainMax { hi = domainMax }
        if lo == hi {
            if lo == 0 { hi = 1 } else { lo -= abs(lo) * 0.1; hi += abs(hi) * 0.1 }
        }
        if spec.nice ?? niceDefault, kind == .linear || kind == .sqrt, spec.domainMin == nil, spec.domainMax == nil {
            (lo, hi) = VegaLiteContinuousScale.niced(lo, hi)
        }
        return (lo, hi)
    }

    static func discreteDomain(_ values: [VegaLiteValue], explicit: [VegaLiteValue]?, sort: Spec.Sort) -> [VegaLiteValue] {
        if let explicit { return explicit }
        var seen = Set<VegaLiteValue>()
        var unique: [VegaLiteValue] = []
        for value in values where !value.isNull && !seen.contains(value) {
            seen.insert(value)
            unique.append(value)
        }
        switch sort {
        case .none:
            return unique
        case .descending:
            return unique.sorted { VegaLiteValue.ascending($1, $0) }
        case .values(let order):
            let listed = order.filter { seen.contains($0) }
            let rest = unique.filter { !order.contains($0) }
            return listed + rest
        case .automatic, .ascending, .field, .channel:
            return unique.sorted { VegaLiteValue.ascending($0, $1) }
        }
    }

    /// Colours for a discrete or threshold scale: the spec's range, a named
    /// scheme, else the theme's accents (Oppi's theme replaces Vega's default
    /// palette, so colours carry meaning only when the spec gives them).
    private static func colorList(_ spec: Spec.Scale, count: Int, theme: RenderTheme, ordinal: Bool = false) -> [CGColor] {
        if let range = spec.range?.compactMap({ VegaLiteColor(css: $0.string) }), !range.isEmpty {
            return (0..<max(count, 1)).map { range[$0 % range.count].cgColor }
        }
        if let scheme = spec.scheme {
            if let palette = VegaLiteScheme.palette(scheme) {
                return (0..<max(count, 1)).map { palette[$0 % palette.count].cgColor }
            }
            if let ramp = VegaLiteScheme.ramp(scheme) {
                return sampled(ramp, count: count)
            }
        }
        if ordinal, let ramp = VegaLiteScheme.ramp("blues") {
            return sampled(ramp, count: count)
        }
        let accents = theme.diagramAccents
        return (0..<max(count, 1)).map { accents[$0 % accents.count] }
    }

    private static func sampled(_ ramp: [VegaLiteColor], count: Int) -> [CGColor] {
        guard count > 1 else { return [VegaLiteScheme.interpolate(ramp, 0.75).cgColor] }
        // Skip the palest end, which vanishes on a dark card.
        return (0..<count).map { VegaLiteScheme.interpolate(ramp, 0.25 + 0.75 * Double($0) / Double(count - 1)).cgColor }
    }
}

extension VegaLiteScales.Scale {
    /// A position in points, or nil for a value the scale cannot place.
    func position(_ value: VegaLiteValue) -> CGFloat? {
        switch self {
        case .continuous(let scale):
            guard let n = VegaLiteScales.dateValue(value).finiteNumber else { return nil }
            if scale.kind == .log, n <= 0 { return nil }
            let p = scale.map(n)
            return p.isFinite ? CGFloat(p) : nil
        case .band(let band):
            return band.center(value).map { CGFloat($0) }
        default:
            return nil
        }
    }

    func color(_ value: VegaLiteValue) -> CGColor? {
        switch self {
        case .literalColor:
            return VegaLiteColor(css: value.string)?.cgColor
        case .ordinalColor(let domain, let colors):
            guard !colors.isEmpty else { return nil }
            if let i = domain.firstIndex(of: value) ?? domain.firstIndex(where: { VegaLiteValue.looseEquals($0, value) }) {
                return colors[i % colors.count]
            }
            return nil
        case .sequentialColor(let scale, let stops, let mid):
            guard let n = VegaLiteScales.dateValue(value).finiteNumber else { return nil }
            var t = scale.normalized(n)
            if let mid {
                let lo = scale.domain.0, hi = scale.domain.1
                t = n < mid ? 0.5 * (n - lo) / max(mid - lo, 1e-12) : 0.5 + 0.5 * (n - mid) / max(hi - mid, 1e-12)
            }
            return VegaLiteScheme.interpolate(stops, t).cgColor
        case .thresholdColor(let thresholds, let colors):
            guard let n = value.finiteNumber, !colors.isEmpty else { return nil }
            let bucket = thresholds.firstIndex { n < $0 } ?? thresholds.count
            return colors[min(bucket, colors.count - 1)]
        default:
            return nil
        }
    }

    func number(_ value: VegaLiteValue) -> Double? {
        switch self {
        case .continuousNumber(let scale):
            guard let n = value.finiteNumber else { return nil }
            return scale.map(n)
        case .ordinalNumber(let domain, let outputs):
            guard let i = domain.firstIndex(of: value), !outputs.isEmpty else { return nil }
            return outputs[i % outputs.count]
        default:
            return nil
        }
    }
}

extension VegaLiteColor {
    var cgColor: CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: a)
    }
}

/// Stacked bar or area layout for one layer: each row's [start, end] along
/// the measure axis, stacked per dimension value in colour-domain order with
/// positive and negative values apart (Vega-Lite's `zero` offset).
struct VegaLiteStack {
    let measure: VegaLiteSpec.Channel
    let starts: [Double?]
    let ends: [Double?]

    var extentValues: [VegaLiteValue] {
        (starts + ends).compactMap { $0 }.map { .number($0) }
    }

    /// Nil when the layer does not stack.
    init?(layer: VegaLiteChart.Layer) {
        let encoding = layer.encoding
        guard layer.mark.type == .bar || layer.mark.type == .area else { return nil }
        let isQuant: (VegaLiteSpec.Channel) -> Bool = { channel in
            guard let def = encoding[channel]?.field, def.field != nil else { return false }
            return def.type == .quantitative && def.scale?.type != "log"
        }
        let measure: VegaLiteSpec.Channel
        let dimension: VegaLiteSpec.Channel
        if isQuant(.y), !isQuant(.x) || encoding[.x]?.field.type == .temporal, encoding[.y2] == nil {
            measure = .y
            dimension = .x
        } else if isQuant(.x), !isQuant(.y), encoding[.x2] == nil {
            measure = .x
            dimension = .y
        } else {
            return nil
        }
        guard let measureDef = encoding[measure]?.field, measureDef.stack != "none", let measureField = measureDef.field else { return nil }
        let stackBy: [String] = [.color, .fill, .stroke, .opacity, .size].compactMap { encoding[$0]?.field.field }
        guard !stackBy.isEmpty || measureDef.stack == "zero" else { return nil }
        let table = layer.table
        let dimensionField = encoding[dimension]?.field.field
        // Rows stack within one slot: an offset on the dimension axis (a grouped
        // bar) is part of the group key, as in Vega-Lite's `groupby`.
        let offsetField = encoding[measure == .y ? .xOffset : .yOffset]?.field.field
        func groupKey(_ row: [VegaLiteValue]) -> [VegaLiteValue] {
            var key = dimensionField.map { table.value(row, $0) } ?? .null
            if encoding[dimension]?.field.type == .temporal { key = VegaLiteScales.dateValue(key) }
            return offsetField.map { [key, table.value(row, $0)] } ?? [key]
        }
        // Order within a stack: the stack-by field's ascending order.
        let orderField = encoding[.order]?.field.field ?? stackBy.first
        let indices = table.rows.indices.sorted { a, b in
            guard let orderField else { return a < b }
            let x = table.value(table.rows[a], orderField), y = table.value(table.rows[b], orderField)
            if VegaLiteValue.ascending(x, y) { return true }
            if VegaLiteValue.ascending(y, x) { return false }
            return a < b
        }
        var positive: [[VegaLiteValue]: Double] = [:]
        var negative: [[VegaLiteValue]: Double] = [:]
        var starts = [Double?](repeating: nil, count: table.count)
        var ends = [Double?](repeating: nil, count: table.count)
        for i in indices {
            let row = table.rows[i]
            guard let value = table.value(row, measureField).finiteNumber else { continue }
            let key = groupKey(row)
            if value >= 0 {
                let base = positive[key] ?? 0
                starts[i] = base
                ends[i] = base + value
                positive[key] = base + value
            } else {
                let base = negative[key] ?? 0
                starts[i] = base
                ends[i] = base + value
                negative[key] = base + value
            }
        }
        self.measure = measure
        self.starts = starts
        self.ends = ends
    }
}
