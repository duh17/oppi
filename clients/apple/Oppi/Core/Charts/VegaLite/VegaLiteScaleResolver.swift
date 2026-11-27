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
        /// Discrete values to symbol names (the shape channel).
        case ordinalShape([VegaLiteValue], [String])
    }

    /// A scale's identity: its channel, the layer it is independent to (else
    /// 0), and the panel it is independent to (else 0).
    struct Key: Hashable {
        let channel: Spec.Channel
        let group: Int
        var panel = 0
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
        /// A time scale's data spacing (`VegaLiteTimeTicks.grain`): its axis ticks no finer.
        var timeGrain: VegaLiteTimeTicks.Unit?
    }

    private(set) var resolved: [Key: Resolved] = [:]
    let independent: Set<Spec.Channel>
    /// Position channels each panel scales on its own, and each layer's panel.
    let panelIndependent: Set<Spec.Channel>
    let layerPanels: [Int]

    func key(_ channel: Spec.Channel, layer: Int) -> Key {
        let base = channel.scaleChannel
        // An offset band nests in its position band, so it follows that band's panels.
        let position: Spec.Channel = base == .xOffset ? .x : (base == .yOffset ? .y : base)
        let panel = panelIndependent.contains(position) ? layerPanels[layer] : 0
        return Key(channel: base, group: independent.contains(base) ? layer : 0, panel: panel)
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
        panelIndependent = chart.panelScales
        layerPanels = chart.layers.map(\.panel)
        // What every layer's defs give each scale, gathered with plain loops:
        // a Debug build pays for every generic closure over these.
        struct Contribution {
            var layers: [Int] = []
            var defs: [Spec.FieldDef] = []
            var values: [VegaLiteValue] = []
        }
        var contributions: [Key: Contribution] = [:]
        let channels: [Spec.Channel] = [.x, .x2, .y, .y2, .xOffset, .yOffset, .color, .fill, .stroke, .opacity, .fillOpacity, .strokeOpacity, .size, .strokeWidth, .shape]
        for (index, layer) in chart.layers.enumerated() {
            for channel in channels {
                guard let channelDef = layer.encoding[channel] else { continue }
                let key = key(channel, layer: index)
                var contribution = contributions.removeValue(forKey: key) ?? Contribution()
                for def in [channelDef.field] + channelDef.conditions.map(\.def) where def.field != nil || def.datum != nil {
                    let start = contribution.values.count
                    if let stack = stacks[index], stack.measure == channel.scaleChannel, def.field == channelDef.field.field {
                        contribution.values += stack.extentValues
                    } else if let field = def.field {
                        if let column = layer.table.column(field) {
                            contribution.values.reserveCapacity(start + layer.table.count)
                            for row in layer.table.rows { contribution.values.append(column < row.count ? row[column] : .null) }
                        } else {
                            contribution.values += [VegaLiteValue](repeating: .null, count: layer.table.count)
                        }
                    } else {
                        contribution.values.append(def.datum ?? .null)
                    }
                    if def.type == .temporal {
                        for i in start ..< contribution.values.count { contribution.values[i] = Self.dateValue(contribution.values[i]) }
                    }
                    if !contribution.layers.contains(index) { contribution.layers.append(index) }
                    contribution.defs.append(def)
                }
                contributions[key] = contribution
            }
        }
        for (key, items) in contributions where key.channel != .xOffset && key.channel != .yOffset && !items.defs.isEmpty {
            let layerIndexes = items.layers.sorted()
            let defs = items.defs
            // The first def that says something about the scale wins, as in Vega-Lite's merge.
            let primary = defs.first { $0.field != nil } ?? defs[0]
            var scaleSpec = defs.compactMap(\.scale).first { $0 != Spec.Scale() } ?? primary.scale
            // A binned axis spans its bins, unniced and without zero (Vega-Lite's bin domain).
            if let bins = defs.lazy.compactMap(\.bins).first, scaleSpec != nil, scaleSpec?.domain == nil {
                scaleSpec?.domain = [.number(bins.start), .number(bins.stop)]
            }
            let type = primary.type ?? (primary.datum.map { if case .number = $0 { Spec.DataType.quantitative } else { .nominal } } ?? .nominal)
            let unit = defs.compactMap(\.timeUnit).first
            let isUTC = unit?.utc == true || scaleSpec?.type == "utc"
            var marks: [Spec.MarkType] = []
            for index in layerIndexes { marks.append(chart.layers[index].mark.type) }
            let values = items.values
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
                stacked: layerIndexes.contains { stacks[$0]?.measure == key.channel },
                categoryColors: chart.categoryColors
            )
            var timeGrain: VegaLiteTimeTicks.Unit?
            if case .continuous(let continuous) = scale, continuous.kind == .time || continuous.kind == .utc {
                timeGrain = VegaLiteTimeTicks.grain(of: values.lazy.compactMap(\.finiteNumber), utc: continuous.kind == .utc)
            }
            resolved[key] = Resolved(
                scale: scale, type: type, defs: defs, isTime: isTime, isUTC: isUTC, timeUnit: unit, layers: layerIndexes,
                timeGrain: timeGrain
            )
        }
        // A grouped mark nests an offset band inside each position band: Vega-Lite
        // gives xOffset/yOffset a band scale over the parent's bandwidth, so the
        // groups tile the band side by side. A continuous parent drops the offset
        // ("xOffset dropped because x is continuous"), which the layout then draws
        // as one bar in the band.
        for (key, items) in contributions where (key.channel == .xOffset || key.channel == .yOffset) && !items.defs.isEmpty {
            let layerIndexes = items.layers.sorted()
            let parentChannel: Spec.Channel = key.channel == .xOffset ? .x : .y
            guard let parent = resolved[self.key(parentChannel, layer: layerIndexes[0])],
                  case .band(let band) = parent.scale, !band.isPoint else { continue }
            let defs = items.defs
            let primary = defs.first { $0.field != nil } ?? defs[0]
            let spec = defs.compactMap(\.scale).first { $0 != Spec.Scale() } ?? primary.scale
            let domain = Self.discreteDomain(items.values, explicit: spec?.domain, sort: primary.sort)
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

    /// These scales on another plot. Only position ranges depend on the plot,
    /// so a layout measures its tick labels on a provisional plot and moves the
    /// scales onto the final one instead of resolving every domain twice.
    func moved(from old: CGRect, to new: CGRect) -> Self {
        let sx = old.width > 0 ? Double(new.width / old.width) : 1
        let sy = old.height > 0 ? Double(new.height / old.height) : 1
        func x(_ v: Double) -> Double { Double(new.minX) + (v - Double(old.minX)) * sx }
        func y(_ v: Double) -> Double { Double(new.minY) + (v - Double(old.minY)) * sy }
        var moved = self
        for (key, entry) in resolved {
            var scale = entry.scale
            switch (key.channel, scale) {
            case (.x, .continuous(var s)): s.range = (x(s.range.0), x(s.range.1)); scale = .continuous(s)
            case (.y, .continuous(var s)): s.range = (y(s.range.0), y(s.range.1)); scale = .continuous(s)
            case (.x, .band(var b)): b.range = (x(b.range.0), x(b.range.1)); scale = .band(b)
            case (.y, .band(var b)): b.range = (y(b.range.0), y(b.range.1)); scale = .band(b)
            // An offset band spans its parent's bandwidth, which grows with the plot.
            case (.xOffset, .band(var b)): b.range = (b.range.0 * sx, b.range.1 * sx); scale = .band(b)
            case (.yOffset, .band(var b)): b.range = (b.range.0 * sy, b.range.1 * sy); scale = .band(b)
            default: continue
            }
            moved.resolved[key] = Resolved(
                scale: scale, type: entry.type, defs: entry.defs, isTime: entry.isTime, isUTC: entry.isUTC,
                timeUnit: entry.timeUnit, layers: entry.layers, timeGrain: entry.timeGrain
            )
        }
        return moved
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
        stacked: Bool,
        categoryColors: [VegaLiteValue: Int]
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
                var colors: [CGColor]
                if type == .nominal, spec.range == nil, spec.scheme == nil, !domain.isEmpty {
                    // The document's colour per category (`VegaLiteChart.categoryColors`).
                    let palette = theme.categoricalAccents
                    colors = domain.enumerated().map { i, value in palette[(categoryColors[value] ?? i) % palette.count] }
                } else {
                    colors = colorList(spec, count: domain.count, theme: theme, ordinal: type == .ordinal)
                }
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

        if channel == .shape {
            // A shape field names categories, as Vega-Lite's `symbol` range draws
            // them; `scale: null` takes its values as shape names.
            guard hasScale else { return .ordinalShape([], []) }
            let domain = discreteDomain(values, explicit: spec.domain, sort: sort)
            let range = spec.range?.map(\.string).filter { !$0.isEmpty } ?? []
            return .ordinalShape(domain, range.isEmpty ? Self.symbolRange : range)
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

    /// Vega's default `symbol` range.
    static let symbolRange = ["circle", "square", "triangle-up", "cross", "diamond", "triangle-right", "triangle-down", "triangle-left"]

    private static let dayMs = 86_400_000.0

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
                let lo = min(domain.0, domain.1), hi = max(domain.0, domain.1)
                let niced = kind == .log ? VegaLiteContinuousScale.nicedLog(lo, hi) : VegaLiteContinuousScale.niced(lo, hi)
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
            if kind == .time || kind == .utc {
                // One instant (a single rare event): the day around it. A tenth of
                // its epoch milliseconds spread one event over a decade.
                lo -= Self.dayMs / 2
                hi += Self.dayMs / 2
            } else if lo == 0 { hi = 1 } else { lo -= abs(lo) * 0.1; hi += abs(hi) * 0.1 }
        }
        // Vega-Lite nices a quantitative position scale by default; a log one
        // to whole decades, so its top covers the data instead of ending at the
        // last decade below it.
        if spec.nice ?? niceDefault, spec.domainMin == nil, spec.domainMax == nil {
            switch kind {
            case .linear, .sqrt: (lo, hi) = VegaLiteContinuousScale.niced(lo, hi)
            case .log: (lo, hi) = VegaLiteContinuousScale.nicedLog(lo, hi)
            default: break
            }
        }
        return (lo, hi)
    }

    static func discreteDomain(_ values: [VegaLiteValue], explicit: [VegaLiteValue]?, sort: Spec.Sort) -> [VegaLiteValue] {
        explicit ?? VegaLiteValue.domain(values, sort: sort)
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
        let accents = theme.categoricalAccents
        return (0..<max(count, 1)).map { accents[$0 % accents.count] }
    }

    private static func sampled(_ ramp: [VegaLiteColor], count: Int) -> [CGColor] {
        guard count > 1 else { return [VegaLiteScheme.interpolate(ramp, 0.75).cgColor] }
        // Skip the palest end, which vanishes on a dark card.
        return (0..<count).map { VegaLiteScheme.interpolate(ramp, 0.25 + 0.75 * Double($0) / Double(count - 1)).cgColor }
    }
}

extension VegaLiteScales.Scale {
    /// The number a continuous scale places. Date text is a date only on a time
    /// axis, which is in epoch milliseconds; on any other scale a numeric cell
    /// is a number, so `"6412"` stays 6412 and is not read as the year 6412
    /// (which lands 240 pt above a plot whose domain runs to 28,624).
    static func number(_ value: VegaLiteValue, for scale: VegaLiteContinuousScale) -> Double? {
        let isTime = scale.kind == .time || scale.kind == .utc
        return (isTime ? VegaLiteScales.dateValue(value) : value).finiteNumber
    }

    /// A position in points, or nil for a value the scale cannot place.
    func position(_ value: VegaLiteValue) -> CGFloat? {
        switch self {
        case .continuous(let scale):
            guard let n = Self.number(value, for: scale) else { return nil }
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
            guard let n = Self.number(value, for: scale) else { return nil }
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

    /// The symbol a shape scale gives `value`: its value itself when the
    /// field holds shape names (`scale: null`).
    func shape(_ value: VegaLiteValue) -> String? {
        guard case .ordinalShape(let domain, let shapes) = self else { return nil }
        guard !shapes.isEmpty else { return value.string }
        guard let i = domain.firstIndex(of: value) ?? domain.firstIndex(where: { VegaLiteValue.looseEquals($0, value) }) else { return nil }
        return shapes[i % shapes.count]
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
/// the measure axis, stacked per dimension value in colour-domain order, by
/// Vega's offsets: `zero` keeps positive and negative values apart,
/// `normalize` makes each stack a share of its total (0 to 1), and `center`
/// centres each stack on the tallest one's middle.
struct VegaLiteStack {
    let measure: VegaLiteSpec.Channel
    let starts: [Double?]
    let ends: [Double?]
    /// The highest end: a ring's whole turn.
    let top: Double
    /// `normalize`: the measure is a share, which its axis labels as a percentage.
    let isNormalized: Bool

    var extentValues: [VegaLiteValue] {
        (starts + ends).compactMap { $0 }.map { .number($0) }
    }

    /// Nil when the layer does not stack. Rows `skipping` names take no place
    /// in a stack (a hidden series), so the rest close up.
    init?(layer: VegaLiteChart.Layer, skipping: (Int) -> Bool = { _ in false }) {
        let encoding = layer.encoding
        let isQuant: (VegaLiteSpec.Channel) -> Bool = { channel in
            guard let def = encoding[channel]?.field, def.field != nil else { return false }
            return def.type == .quantitative && def.scale?.type != "log"
        }
        // An arc's theta stacks into one ring (a text mark's when it asks to,
        // so labels sit at their slices).
        let stacksTheta = layer.mark.type == .arc || encoding[.theta]?.field.stack == "zero"
        guard layer.mark.type == .bar || layer.mark.type == .area || stacksTheta && isQuant(.theta) else { return nil }
        let measure: VegaLiteSpec.Channel
        let dimension: VegaLiteSpec.Channel
        if stacksTheta, isQuant(.theta) {
            measure = .theta
            dimension = .detail
        } else if isQuant(.y), !isQuant(.x) || encoding[.x]?.field.type == .temporal, encoding[.y2] == nil {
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
        guard !stackBy.isEmpty || measureDef.stack != nil || measure == .theta else { return nil }
        let offset = measureDef.stack ?? "zero"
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
        // Order within a stack: an `order` field ascending, else the stack-by
        // field, descending up a y stack and ascending along x or a ring, as
        // Vega-Lite sorts its stack (`compile/data/stack.ts`).
        let orderField = encoding[.order]?.field.field ?? stackBy.first
        let descending = encoding[.order] == nil && measure == .y
        let indices = table.rows.indices.sorted { a, b in
            guard let orderField else { return a < b }
            var x = table.value(table.rows[a], orderField), y = table.value(table.rows[b], orderField)
            if descending { swap(&x, &y) }
            if VegaLiteValue.ascending(x, y) { return true }
            if VegaLiteValue.ascending(y, x) { return false }
            return a < b
        }
        var starts = [Double?](repeating: nil, count: table.count)
        var ends = [Double?](repeating: nil, count: table.count)
        // Each stack's rows in order, and the sum of their sizes (Vega's `partition`).
        var groupOrder: [[VegaLiteValue]] = []
        var groups: [[VegaLiteValue]: (rows: [(Int, Double)], sum: Double)] = [:]
        for i in indices where !skipping(i) {
            let row = table.rows[i]
            guard let value = table.value(row, measureField).finiteNumber else { continue }
            let key = groupKey(row)
            if groups[key] == nil { groupOrder.append(key) }
            groups[key, default: ([], 0)].rows.append((i, value))
            groups[key]?.sum += abs(value)
        }
        let tallest = groups.values.reduce(0) { max($0, $1.sum) }
        for key in groupOrder {
            guard let group = groups[key] else { continue }
            switch offset {
            case "normalize", "center":
                let scale = offset == "normalize" ? (group.sum > 0 ? 1 / group.sum : 0) : 1
                var last = offset == "center" ? (tallest - group.sum) / 2 : 0
                var running = 0.0
                for (i, value) in group.rows {
                    starts[i] = last
                    running += abs(value)
                    last = offset == "center" ? last + abs(value) : scale * running
                    ends[i] = last
                }
            default:
                var positive = 0.0, negative = 0.0
                for (i, value) in group.rows {
                    if value < 0 {
                        starts[i] = negative
                        negative += value
                        ends[i] = negative
                    } else {
                        starts[i] = positive
                        positive += value
                        ends[i] = positive
                    }
                }
            }
        }
        self.measure = measure
        self.starts = starts
        self.ends = ends
        isNormalized = offset == "normalize"
        top = ends.reduce(0) { max($0, $1 ?? 0) }
    }
}
