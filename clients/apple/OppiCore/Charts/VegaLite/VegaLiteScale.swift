import Foundation

/// A continuous position or colour scale (linear, log, sqrt, time) with d3's
/// tick and nice arithmetic, so axis values land where the official
/// renderer puts them.
struct VegaLiteContinuousScale: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case linear, log, sqrt, time, utc }

    var kind: Kind
    /// In the spec's order: a reversed domain (`[5.2, 3.7]`) flips the axis.
    var domain: (Double, Double)
    var range: (Double, Double)
    var clamp = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.kind == rhs.kind && lhs.domain == rhs.domain && lhs.range == rhs.range && lhs.clamp == rhs.clamp
    }

    private func transform(_ v: Double) -> Double {
        switch kind {
        case .linear, .time, .utc: v
        case .sqrt: v < 0 ? -(-v).squareRoot() : v.squareRoot()
        case .log: v > 0 ? Foundation.log10(v) : (v < 0 ? -Foundation.log10(-v) : .nan)
        }
    }

    /// The fraction of the way from domain start to domain end.
    func normalized(_ value: Double) -> Double {
        let a = transform(domain.0), b = transform(domain.1)
        guard b != a else { return 0.5 }
        var t = (transform(value) - a) / (b - a)
        if clamp { t = min(1, max(0, t)) }
        return t
    }

    func map(_ value: Double) -> Double {
        range.0 + normalized(value) * (range.1 - range.0)
    }

    /// The domain value `map` places at `position` (an interval brush's ends).
    func invert(_ position: Double) -> Double {
        guard range.1 != range.0 else { return domain.0 }
        let t = (position - range.0) / (range.1 - range.0)
        let a = transform(domain.0), b = transform(domain.1)
        let v = a + t * (b - a)
        switch kind {
        case .linear, .time, .utc: return v
        case .sqrt: return v < 0 ? -(v * v) : v * v
        case .log: return v >= 0 ? pow(10, v) : -pow(10, -v)
        }
    }

    var lowerDomain: Double { min(domain.0, domain.1) }
    var upperDomain: Double { max(domain.0, domain.1) }

    /// About `count` ticks; a time scale's never closer than `minimum`.
    func ticks(count: Int, minimum: VegaLiteTimeTicks.Unit? = nil) -> [Double] {
        let lo = lowerDomain, hi = upperDomain
        switch kind {
        case .linear, .sqrt:
            return Self.linearTicks(lo, hi, count: count)
        case .log:
            return Self.logTicks(lo, hi, count: count)
        case .time, .utc:
            return VegaLiteTimeTicks.ticks(lo, hi, count: count, utc: kind == .utc, minimum: minimum).map(\.value)
        }
    }

    /// The tick spacing `ticks(count:)` uses, for the default label precision.
    func tickStep(count: Int) -> Double {
        Self.tickIncrement(lowerDomain, upperDomain, count: count).step
    }

    // MARK: d3-array ticks

    static func tickIncrement(_ start: Double, _ stop: Double, count: Int) -> (step: Double, power: Int, factor: Double) {
        let e10 = 50.0.squareRoot(), e5 = 10.0.squareRoot(), e2 = 2.0.squareRoot()
        let raw = (stop - start) / Double(max(1, count))
        guard raw > 0, raw.isFinite else { return (1, 0, 1) }
        let power = Int(floor(Foundation.log10(raw)))
        let error = raw / pow(10, Double(power))
        let factor: Double = error >= e10 ? 10 : (error >= e5 ? 5 : (error >= e2 ? 2 : 1))
        return (pow(10, Double(power)) * factor, power, factor)
    }

    static func linearTicks(_ start: Double, _ stop: Double, count: Int) -> [Double] {
        guard start.isFinite, stop.isFinite else { return [] }
        if start == stop { return [start] }
        let (_, power, factor) = tickIncrement(start, stop, count: count)
        var values: [Double] = []
        if power < 0 {
            let inc = pow(10, Double(-power)) / factor
            var i1 = (start * inc).rounded(), i2 = (stop * inc).rounded()
            if i1 / inc < start { i1 += 1 }
            if i2 / inc > stop { i2 -= 1 }
            guard i2 >= i1, i2 - i1 < 1000 else { return [] }
            var i = i1
            while i <= i2 { values.append(i / inc); i += 1 }
        } else {
            let inc = pow(10, Double(power)) * factor
            var i1 = (start / inc).rounded(), i2 = (stop / inc).rounded()
            if i1 * inc < start { i1 += 1 }
            if i2 * inc > stop { i2 -= 1 }
            guard i2 >= i1, i2 - i1 < 1000 else { return [] }
            var i = i1
            while i <= i2 { values.append(i * inc); i += 1 }
        }
        return values
    }

    static func logTicks(_ start: Double, _ stop: Double, count: Int) -> [Double] {
        guard start > 0, stop > 0 else { return linearTicks(start, stop, count: count) }
        let i = floor(Foundation.log10(start)), j = ceil(Foundation.log10(stop))
        var values: [Double] = []
        if j - i < Double(count) {
            var p = i
            while p <= j {
                for k in 1...9 {
                    let v = Double(k) * pow(10, p)
                    if v >= start && v <= stop { values.append(v) }
                }
                p += 1
            }
            if values.count >= count / 2 { return values.filter { [1, 2, 5].contains(Int(($0 / pow(10, floor(Foundation.log10($0)))).rounded())) } }
            return values
        }
        var p = i
        while p <= j { let v = pow(10, p); if v >= start && v <= stop { values.append(v) }; p += 1 }
        return values
    }

    /// d3's `nice`: widens [lo, hi] to tick boundaries.
    static func niced(_ lo: Double, _ hi: Double, count: Int = 10) -> (Double, Double) {
        guard lo.isFinite, hi.isFinite, hi > lo else { return (lo, hi) }
        var start = lo, stop = hi
        var previous: Double?
        for _ in 0..<10 {
            let step = tickIncrement(start, stop, count: count).step
            if step == previous { break }
            start = floor(start / step) * step
            stop = ceil(stop / step) * step
            previous = step
        }
        return (start, stop)
    }

    /// d3's log `nice`: widens [lo, hi] to whole powers of ten, so every decade
    /// the axis labels lies inside the domain and the data's top keeps headroom
    /// from the plot's top edge. A linear step here would end mid-decade
    /// (30,000 for 28,624), which no log axis labels.
    static func nicedLog(_ lo: Double, _ hi: Double) -> (Double, Double) {
        guard lo.isFinite, hi.isFinite, lo > 0, hi > lo else { return (lo, hi) }
        return (pow(10, floor(Foundation.log10(lo))), pow(10, ceil(Foundation.log10(hi))))
    }
}

/// d3-time's tick intervals: the coarsest interval that still gives about
/// `count` ticks, aligned to calendar boundaries.
enum VegaLiteTimeTicks {
    /// Calendar units, finest first.
    enum Unit: Int, Comparable, Sendable {
        case second, minute, hour, day, week, month, year

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private static let intervals: [(Unit, Int, Double)] = [
        (.second, 1, 1e3), (.second, 5, 5e3), (.second, 15, 15e3), (.second, 30, 30e3),
        (.minute, 1, 6e4), (.minute, 5, 3e5), (.minute, 15, 9e5), (.minute, 30, 1.8e6),
        (.hour, 1, 3.6e6), (.hour, 3, 1.08e7), (.hour, 6, 2.16e7), (.hour, 12, 4.32e7),
        (.day, 1, 8.64e7), (.day, 2, 1.728e8), (.week, 1, 6.048e8),
        (.month, 1, 2.592e9), (.month, 3, 7.776e9), (.year, 1, 3.1536e10),
    ]

    struct Tick: Equatable, Sendable {
        let value: Double
    }

    /// `minimum` keeps ticks at least a unit apart: d3 would tick a week of
    /// daily rows every 12 hours on a wide axis, putting ticks between the
    /// rows and, under a `%d` format, writing every day twice.
    static func ticks(_ start: Double, _ stop: Double, count: Int, utc: Bool, minimum: Unit? = nil) -> [Tick] {
        guard start.isFinite, stop.isFinite, stop > start else { return start.isFinite ? [Tick(value: start)] : [] }
        let target = (stop - start) / Double(max(1, count))
        let candidates = minimum.map { minimum in intervals.filter { $0.0 >= minimum } } ?? intervals
        var choice = candidates[candidates.count - 1]
        var yearStep = 1
        if let index = candidates.firstIndex(where: { $0.2 >= target }) {
            if index > 0 {
                let below = candidates[index - 1]
                choice = target / below.2 < candidates[index].2 / target ? below : candidates[index]
            } else {
                choice = candidates[index]
            }
        } else {
            let years = target / 3.1536e10
            yearStep = Int(VegaLiteContinuousScale.tickIncrement(0, years * Double(count), count: count).step.rounded())
            yearStep = max(1, yearStep)
        }
        let calendar = VegaLiteTimeFormat.calendar(utc: utc)
        let (unit, step, _) = choice
        var date = floorDate(Date(timeIntervalSince1970: start / 1000), unit: unit, step: unit == .year ? yearStep : step, calendar: calendar)
        var ticks: [Tick] = []
        var guardCount = 0
        while date.timeIntervalSince1970 * 1000 <= stop + 0.5, guardCount < 500 {
            let ms = date.timeIntervalSince1970 * 1000
            if ms >= start - 0.5 { ticks.append(Tick(value: ms)) }
            guard let next = advance(date, unit: unit, step: unit == .year ? yearStep : step, calendar: calendar) else { break }
            date = next
            guardCount += 1
        }
        return ticks
    }

    /// The coarsest unit every instant in `milliseconds` falls on (midnight:
    /// `.day`, the 1st at midnight: `.month`), the spacing the data can have;
    /// nil when one falls between seconds, or there is none. Weeks are skipped:
    /// days are finer and always hold.
    static func grain(of milliseconds: some Sequence<Double>, utc: Bool) -> Unit? {
        let calendar = VegaLiteTimeFormat.calendar(utc: utc)
        var grain: Unit?
        var seen = Set<Double>()
        for ms in milliseconds where ms.isFinite && seen.insert(ms).inserted {
            guard ms.truncatingRemainder(dividingBy: 1000) == 0 else { return nil }
            let unit: Unit
            if ms.truncatingRemainder(dividingBy: 60_000) != 0 {
                // A zone is offset by whole minutes: a second off the minute is off it everywhere.
                return .second
            } else {
                let date = Date(timeIntervalSince1970: ms / 1000)
                let local = ms + Double(calendar.timeZone.secondsFromGMT(for: date)) * 1000
                if local.truncatingRemainder(dividingBy: 3_600_000) != 0 {
                    unit = .minute
                } else if local.truncatingRemainder(dividingBy: 86_400_000) != 0 {
                    unit = .hour
                } else if let grain, grain <= .day {
                    unit = .day
                } else {
                    let c = calendar.dateComponents([.month, .day], from: date)
                    unit = c.day != 1 ? .day : (c.month != 1 ? .month : .year)
                }
            }
            grain = min(grain ?? unit, unit)
        }
        return grain
    }

    private static func component(_ unit: Unit) -> Calendar.Component {
        switch unit {
        case .second: .second
        case .minute: .minute
        case .hour: .hour
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        case .year: .year
        }
    }

    private static func floorDate(_ date: Date, unit: Unit, step: Int, calendar: Calendar) -> Date {
        var c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: date)
        switch unit {
        case .second: c.second = (c.second ?? 0) / step * step
        case .minute: c.second = 0; c.minute = (c.minute ?? 0) / step * step
        case .hour: c.second = 0; c.minute = 0; c.hour = (c.hour ?? 0) / step * step
        case .day:
            c.second = 0; c.minute = 0; c.hour = 0
            c.day = ((c.day ?? 1) - 1) / step * step + 1
        case .week:
            c.second = 0; c.minute = 0; c.hour = 0
            c.day = (c.day ?? 1) - ((c.weekday ?? 1) - 1)
        case .month:
            c.second = 0; c.minute = 0; c.hour = 0; c.day = 1
            c.month = ((c.month ?? 1) - 1) / step * step + 1
        case .year:
            c.second = 0; c.minute = 0; c.hour = 0; c.day = 1; c.month = 1
            c.year = (c.year ?? 1970) / step * step
        }
        c.weekday = nil
        return calendar.date(from: c) ?? date
    }

    private static func advance(_ date: Date, unit: Unit, step: Int, calendar: Calendar) -> Date? {
        if unit == .day, step > 1 {
            // Day steps restart on the 1st of each month, as d3's timeDay.every does.
            guard let next = calendar.date(byAdding: .day, value: step, to: date) else { return nil }
            let day = calendar.component(.day, from: next)
            let month = calendar.component(.month, from: next), previousMonth = calendar.component(.month, from: date)
            if month != previousMonth, day != 1 {
                return calendar.date(from: calendar.dateComponents([.year, .month], from: next))
            }
            if (day - 1) % step != 0 { return calendar.date(byAdding: .day, value: step - (day - 1) % step, to: next) }
            return next
        }
        return calendar.date(byAdding: component(unit), value: step, to: date)
    }
}

/// d3's band and point scales over a discrete domain.
struct VegaLiteBandScale: Equatable, Sendable {
    var domain: [VegaLiteValue]
    var range: (Double, Double)
    var paddingInner: Double
    var paddingOuter: Double
    var isPoint: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.domain == rhs.domain && lhs.range == rhs.range && lhs.paddingInner == rhs.paddingInner
            && lhs.paddingOuter == rhs.paddingOuter && lhs.isPoint == rhs.isPoint
    }

    private var layout: (start: Double, step: Double, bandwidth: Double, reversed: Bool) {
        let n = Double(domain.count)
        let reversed = range.1 < range.0
        let lo = min(range.0, range.1), hi = max(range.0, range.1)
        let inner = isPoint ? 1 : paddingInner
        let step = (hi - lo) / max(1, n - inner + paddingOuter * 2)
        let start = lo + (hi - lo - step * (n - inner)) * 0.5
        return (start, step, isPoint ? 0 : step * (1 - inner), reversed)
    }

    var bandwidth: Double { layout.bandwidth }
    var step: Double { layout.step }

    /// The band's start (its left or top edge), or nil for a value outside the domain.
    func start(_ value: VegaLiteValue) -> Double? {
        guard let i = domain.firstIndex(of: value) ?? domain.firstIndex(where: { VegaLiteValue.looseEquals($0, value) }) else {
            return nil
        }
        let l = layout
        let index = l.reversed ? domain.count - 1 - i : i
        return l.start + l.step * Double(index)
    }

    func center(_ value: VegaLiteValue) -> Double? {
        start(value).map { $0 + bandwidth / 2 }
    }
}

/// RGBA in 0...1, parsed from CSS colour text the way the official renderer
/// reads mark and scale colours.
struct VegaLiteColor: Equatable, Hashable, Sendable {
    var r: Double, g: Double, b: Double, a: Double

    init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    init?(css text: String) {
        let s = text.trimmingCharacters(in: .whitespaces).lowercased()
        if s.hasPrefix("#") {
            let hex = Array(s.dropFirst())
            func h(_ chars: ArraySlice<Character>) -> Double? {
                UInt8(String(chars), radix: 16).map { Double($0) / 255 }
            }
            switch hex.count {
            case 3, 4:
                let expanded = hex.flatMap { [$0, $0] }
                guard let r = h(expanded[0..<2]), let g = h(expanded[2..<4]), let b = h(expanded[4..<6]) else { return nil }
                self.init(r: r, g: g, b: b, a: hex.count == 4 ? (h(expanded[6..<8]) ?? 1) : 1)
            case 6, 8:
                guard let r = h(hex[0..<2]), let g = h(hex[2..<4]), let b = h(hex[4..<6]) else { return nil }
                self.init(r: r, g: g, b: b, a: hex.count == 8 ? (h(hex[6..<8]) ?? 1) : 1)
            default:
                return nil
            }
            return
        }
        if s.hasPrefix("rgb"), let open = s.firstIndex(of: "("), let close = s.firstIndex(of: ")") {
            let parts = s[s.index(after: open)..<close].split(whereSeparator: { $0 == "," || $0 == " " || $0 == "/" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 3 else { return nil }
            func channel(_ p: String) -> Double? {
                p.hasSuffix("%") ? Double(p.dropLast()).map { $0 / 100 } : Double(p).map { $0 / 255 }
            }
            guard let r = channel(parts[0]), let g = channel(parts[1]), let b = channel(parts[2]) else { return nil }
            var alpha = 1.0
            if parts.count > 3 {
                alpha = parts[3].hasSuffix("%") ? (Double(parts[3].dropLast()) ?? 100) / 100 : (Double(parts[3]) ?? 1)
            }
            self.init(r: r, g: g, b: b, a: alpha)
            return
        }
        guard let hex = Self.named[s], let color = VegaLiteColor(css: hex) else { return nil }
        self = color
    }

    func mixed(with other: VegaLiteColor, _ t: Double) -> VegaLiteColor {
        VegaLiteColor(r: r + (other.r - r) * t, g: g + (other.g - g) * t, b: b + (other.b - b) * t, a: a + (other.a - a) * t)
    }

    /// CSS named colours specs commonly use.
    private static let named: [String: String] = [
        "black": "#000000", "white": "#ffffff", "red": "#ff0000", "green": "#008000", "blue": "#0000ff",
        "yellow": "#ffff00", "orange": "#ffa500", "purple": "#800080", "gray": "#808080", "grey": "#808080",
        "lightgray": "#d3d3d3", "lightgrey": "#d3d3d3", "darkgray": "#a9a9a9", "darkgrey": "#a9a9a9",
        "steelblue": "#4682b4", "teal": "#008080", "navy": "#000080", "maroon": "#800000", "olive": "#808000",
        "silver": "#c0c0c0", "gold": "#ffd700", "pink": "#ffc0cb", "brown": "#a52a2a", "crimson": "#dc143c",
        "tomato": "#ff6347", "coral": "#ff7f50", "salmon": "#fa8072", "orchid": "#da70d6", "tan": "#d2b48c",
        "firebrick": "#b22222", "seagreen": "#2e8b57", "forestgreen": "#228b22", "royalblue": "#4169e1",
        "skyblue": "#87ceeb", "slategray": "#708090", "dimgray": "#696969", "cyan": "#00ffff", "magenta": "#ff00ff",
        "lime": "#00ff00", "indigo": "#4b0082", "violet": "#ee82ee", "transparent": "#00000000",
    ]
}

/// Vega's colour schemes, as their d3 stop lists. Sequential and diverging
/// schemes interpolate between stops; categorical ones cycle.
enum VegaLiteScheme {
    /// Vega's `heatmap` range: the scheme a continuous colour scale draws when
    /// the spec names none.
    static let heatmapRamp = "yellowgreenblue"

    static let sequential: [String: [String]] = [
        "blues": ["#f7fbff", "#deebf7", "#c6dbef", "#9ecae1", "#6baed6", "#4292c6", "#2171b5", "#08519c", "#08306b"],
        "greens": ["#f7fcf5", "#e5f5e0", "#c7e9c0", "#a1d99b", "#74c476", "#41ab5d", "#238b45", "#006d2c", "#00441b"],
        "greys": ["#ffffff", "#f0f0f0", "#d9d9d9", "#bdbdbd", "#969696", "#737373", "#525252", "#252525", "#000000"],
        "oranges": ["#fff5eb", "#fee6ce", "#fdd0a2", "#fdae6b", "#fd8d3c", "#f16913", "#d94801", "#a63603", "#7f2704"],
        "purples": ["#fcfbfd", "#efedf5", "#dadaeb", "#bcbddc", "#9e9ac8", "#807dba", "#6a51a3", "#54278f", "#3f007d"],
        "reds": ["#fff5f0", "#fee0d2", "#fcbba1", "#fc9272", "#fb6a4a", "#ef3b2c", "#cb181d", "#a50f15", "#67000d"],
        "yellowgreen": ["#ffffe5", "#f7fcb9", "#d9f0a3", "#addd8e", "#78c679", "#41ab5d", "#238443", "#006837", "#004529"],
        "yellowgreenblue": ["#ffffd9", "#edf8b1", "#c7e9b4", "#7fcdbb", "#41b6c4", "#1d91c0", "#225ea8", "#253494", "#081d58"],
        "yelloworangered": ["#ffffcc", "#ffeda0", "#fed976", "#feb24c", "#fd8d3c", "#fc4e2a", "#e31a1c", "#bd0026", "#800026"],
        "viridis": ["#440154", "#482878", "#3e4989", "#31688e", "#26828e", "#1f9e89", "#35b779", "#6ece58", "#b5de2b", "#fde725"],
        "magma": ["#000004", "#1c1044", "#4f127b", "#812581", "#b5367a", "#e55064", "#fb8761", "#fec287", "#fcfdbf"],
        "plasma": ["#0d0887", "#5b02a3", "#9a179b", "#cb4678", "#eb7852", "#fbb32f", "#f0f921"],
        "redyellowgreen": ["#a50026", "#d73027", "#f46d43", "#fdae61", "#fee08b", "#ffffbf", "#d9ef8b", "#a6d96a", "#66bd63", "#1a9850", "#006837"],
        "redyellowblue": ["#a50026", "#d73027", "#f46d43", "#fdae61", "#fee090", "#ffffbf", "#e0f3f8", "#abd9e9", "#74add1", "#4575b4", "#313695"],
        "redblue": ["#67001f", "#b2182b", "#d6604d", "#f4a582", "#fddbc7", "#f7f7f7", "#d1e5f0", "#92c5de", "#4393c3", "#2166ac", "#053061"],
        "blueorange": ["#134b85", "#2f78b3", "#5da2cb", "#9dcae1", "#d2e5ef", "#f2f0eb", "#fce0ba", "#fbbf74", "#e8932f", "#c5690d", "#904108"],
        "spectral": ["#9e0142", "#d53e4f", "#f46d43", "#fdae61", "#fee08b", "#ffffbf", "#e6f598", "#abdda4", "#66c2a5", "#3288bd", "#5e4fa2"],
    ]

    static let categorical: [String: [String]] = [
        "category10": ["#1f77b4", "#ff7f0e", "#2ca02c", "#d62728", "#9467bd", "#8c564b", "#e377c2", "#7f7f7f", "#bcbd22", "#17becf"],
        "tableau10": ["#4c78a8", "#f58518", "#e45756", "#72b7b2", "#54a24b", "#eeca3b", "#b279a2", "#ff9da6", "#9d755d", "#bab0ac"],
        "set2": ["#66c2a5", "#fc8d62", "#8da0cb", "#e78ac3", "#a6d854", "#ffd92f", "#e5c494", "#b3b3b3"],
        "dark2": ["#1b9e77", "#d95f02", "#7570b3", "#e7298a", "#66a61e", "#e6ab02", "#a6761d", "#666666"],
    ]

    static func ramp(_ name: String) -> [VegaLiteColor]? {
        sequential[name.lowercased()]?.compactMap { VegaLiteColor(css: $0) }
    }

    static func palette(_ name: String) -> [VegaLiteColor]? {
        categorical[name.lowercased()]?.compactMap { VegaLiteColor(css: $0) }
    }

    /// The colour `t` (0...1) of the way along `stops`.
    static func interpolate(_ stops: [VegaLiteColor], _ t: Double) -> VegaLiteColor {
        guard let first = stops.first else { return VegaLiteColor(r: 0.5, g: 0.5, b: 0.5) }
        guard stops.count > 1, t.isFinite else { return first }
        let clamped = min(1, max(0, t)) * Double(stops.count - 1)
        let i = min(stops.count - 2, Int(clamped))
        return stops[i].mixed(with: stops[i + 1], clamped - Double(i))
    }
}
