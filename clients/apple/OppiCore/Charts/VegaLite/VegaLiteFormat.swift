import Foundation
import os

/// d3-format number specifiers (`$,.0f`, `.1%`, `~s`, `d`), the formats
/// Vega-Lite's `format`, axis `format`, and the expression `format()` take.
enum VegaLiteNumberFormat {
    struct Specifier: Equatable, Sendable {
        var fill: Character = " "
        var align: Character = ">"
        var sign: Character = "-"
        var symbol: Character?
        var zero = false
        var width: Int?
        var comma = false
        var precision: Int?
        var trim = false
        var type: Character?

        init?(_ text: String) {
            let chars = Array(text)
            var i = 0
            func peek(_ offset: Int = 0) -> Character? { i + offset < chars.count ? chars[i + offset] : nil }
            let aligns: Set<Character> = ["<", ">", "^", "="]
            if let next = peek(1), aligns.contains(next), let first = peek() {
                fill = first
                align = next
                i += 2
            } else if let first = peek(), aligns.contains(first) {
                align = first
                i += 1
            }
            if let c = peek(), "-+( ".contains(c) { sign = c; i += 1 }
            if let c = peek(), c == "$" || c == "#" { symbol = c; i += 1 }
            if peek() == "0" { zero = true; fill = "0"; align = "="; i += 1 }
            var digits = ""
            while let c = peek(), c.isNumber { digits.append(c); i += 1 }
            if !digits.isEmpty { width = Int(digits) }
            if peek() == "," { comma = true; i += 1 }
            if peek() == "." {
                i += 1
                digits = ""
                while let c = peek(), c.isNumber { digits.append(c); i += 1 }
                guard let p = Int(digits) else { return nil }
                precision = p
            }
            if peek() == "~" { trim = true; i += 1 }
            if let c = peek(), "efgrs%pbodxXcn".contains(c) { type = c; i += 1 }
            guard i == chars.count else { return nil }
        }
    }

    static func format(_ value: Double, _ specifierText: String) -> String {
        guard let spec = specifier(specifierText) else { return VegaLiteValue.formatNumber(value) }
        return format(value, spec)
    }

    /// A chart formats every tick and label with a few specifiers: parse each once.
    private static let specifiers = OSAllocatedUnfairLock<[String: Specifier?]>(initialState: [:])

    private static func specifier(_ text: String) -> Specifier? {
        specifiers.withLock { cache in
            if let parsed = cache[text] { return parsed }
            let parsed = Specifier(text)
            if cache.count > 256 { cache.removeAll() }
            cache[text] = parsed
            return parsed
        }
    }

    static func format(_ value: Double, _ specifier: Specifier) -> String {
        var spec = specifier
        var type = spec.type
        if type == nil {
            if spec.precision == nil { spec.precision = 12 }
            spec.trim = true
            type = "g"
        } else if type == "n" {
            spec.comma = true
            type = "g"
        }
        guard value.isFinite else {
            return value.isNaN ? "NaN" : (value > 0 ? "Infinity" : "-Infinity")
        }
        let negative = value < 0
        var magnitude = abs(value)
        var suffix = ""
        var body: String
        switch type {
        case "%":
            magnitude *= 100
            body = fixed(magnitude, spec.precision ?? 6)
            suffix = "%"
        case "p":
            magnitude *= 100
            body = rounded(magnitude, max(1, min(21, spec.precision ?? 6)))
            suffix = "%"
        case "f":
            body = fixed(magnitude, spec.precision ?? 6)
        case "d":
            body = fixed(magnitude.rounded(), 0)
        case "e":
            body = exponential(magnitude, spec.precision ?? 6)
        case "r":
            body = rounded(magnitude, max(1, min(21, spec.precision ?? 6)))
        case "s":
            (body, suffix) = siPrefix(magnitude, max(1, min(21, spec.precision ?? 6)))
        case "x": body = String(Int(magnitude.rounded()), radix: 16)
        case "X": body = String(Int(magnitude.rounded()), radix: 16).uppercased()
        case "o": body = String(Int(magnitude.rounded()), radix: 8)
        case "b": body = String(Int(magnitude.rounded()), radix: 2)
        case "c": body = String(UnicodeScalar(UInt32(magnitude)).map(Character.init) ?? " ")
        default: // g
            body = general(magnitude, max(1, min(21, spec.precision ?? 6)))
        }
        if spec.trim { body = trimZeros(body) }
        // A value that rounds to zero loses its sign, as in d3.
        let showsNegative = negative && Double(body.filter { $0.isNumber || $0 == "." }) != 0
        if spec.comma {
            let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
            let integer = String(parts[0])
            if integer.allSatisfy(\.isNumber) {
                body = group(integer) + (parts.count > 1 ? "." + parts[1] : "")
            }
        }
        let prefix = spec.symbol == "$" ? "$" : (spec.symbol == "#" ? (type == "x" || type == "X" ? "0x" : type == "o" ? "0o" : type == "b" ? "0b" : "") : "")
        let signText: String
        var closing = ""
        if showsNegative {
            signText = spec.sign == "(" ? "(" : "−"
            if spec.sign == "(" { closing = ")" }
        } else {
            signText = spec.sign == "+" ? "+" : (spec.sign == " " ? " " : "")
        }
        var result = signText + prefix + body + suffix + closing
        if let width = spec.width, result.count < width {
            let padding = String(repeating: spec.fill, count: width - result.count)
            switch spec.align {
            case "<": result += padding
            case "^":
                let left = padding.count / 2
                result = String(padding.prefix(left)) + result + String(padding.dropFirst(left))
            case "=": result = signText + prefix + padding + body + suffix + closing
            default: result = padding + result
            }
        }
        return result
    }

    /// `%.Nf`, through C's formatter: the same digits as `String(format:)`
    /// without building a format string and a CFString for every tick label.
    private static func fixed(_ value: Double, _ precision: Int) -> String {
        let digits = Int32(max(0, min(precision, 20)))
        var buffer = [CChar](repeating: 0, count: 64)
        let count = withVaList([digits, value]) { vsnprintf(&buffer, buffer.count, "%.*f", $0) }
        guard count >= 0, Int(count) < buffer.count else { return String(format: "%.\(digits)f", value) }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    private static func exponential(_ value: Double, _ precision: Int) -> String {
        var text = String(format: "%.\(max(0, min(precision, 20)))e", value)
        // 1.5e+03 → 1.5e+3
        if let e = text.firstIndex(of: "e") {
            let mantissa = text[..<e]
            let exponent = text[text.index(after: e)...]
            let sign = exponent.first == "-" ? "-" : "+"
            let digits = exponent.drop { $0 == "+" || $0 == "-" || $0 == "0" }
            text = "\(mantissa)e\(sign)\(digits.isEmpty ? "0" : String(digits))"
        }
        return text
    }

    /// `toPrecision` in plain decimal notation.
    private static func rounded(_ value: Double, _ significant: Int) -> String {
        guard value != 0 else { return fixed(0, significant - 1) }
        let exponent = Int(floor(log10(value)))
        let decimals = max(0, significant - 1 - exponent)
        let scale = pow(10, Double(significant - 1 - exponent))
        let roundedValue = (value * scale).rounded() / scale
        return fixed(roundedValue, decimals)
    }

    private static func general(_ value: Double, _ significant: Int) -> String {
        guard value != 0 else { return fixed(0, significant - 1) }
        let exponent = Int(floor(log10(value)))
        if exponent < -6 || exponent >= significant {
            return exponential(value, significant - 1)
        }
        return rounded(value, significant)
    }

    private static let prefixes = ["y", "z", "a", "f", "p", "n", "µ", "m", "", "k", "M", "G", "T", "P", "E", "Z", "Y"]

    private static func siPrefix(_ value: Double, _ significant: Int) -> (String, String) {
        guard value != 0 else { return (rounded(0, significant), "") }
        let exponent = Int(floor(log10(value)))
        let group = max(-8, min(8, Int(floor(Double(exponent) / 3))))
        let scaled = value / pow(10, Double(group * 3))
        return (rounded(scaled, significant), prefixes[group + 8])
    }

    private static func trimZeros(_ text: String) -> String {
        guard let dot = text.firstIndex(of: ".") else { return text }
        let exponentStart = text.firstIndex(of: "e") ?? text.endIndex
        var mantissa = String(text[..<exponentStart])
        let exponent = String(text[exponentStart...])
        guard mantissa.contains(".") else { return text }
        while mantissa.last == "0" { mantissa.removeLast() }
        if mantissa.last == "." { mantissa.removeLast() }
        _ = dot
        return mantissa + exponent
    }

    private static func group(_ integer: String) -> String {
        var out = ""
        for (index, char) in integer.reversed().enumerated() {
            if index > 0, index % 3 == 0 { out.append(",") }
            out.append(char)
        }
        return String(out.reversed())
    }

    /// Vega's default tick format: fixed with enough decimals for `step`,
    /// with thousands grouped (`,.1f`).
    static func tickSpecifier(step: Double) -> String {
        guard step.isFinite, step > 0 else { return ",f" }
        let decimals = max(0, -Int(floor(log10(step) + 1e-9)))
        return ",.\(decimals)f"
    }
}

/// d3-time-format directives in local time or UTC.
enum VegaLiteTimeFormat {
    private static let monthsLong = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
    private static let monthsShort = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    private static let daysLong = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    private static let daysShort = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

    static func calendar(utc: Bool) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc ? .gmt : .current
        return calendar
    }

    static func format(_ milliseconds: Double, _ specifier: String, utc: Bool) -> String {
        guard milliseconds.isFinite else { return "Invalid Date" }
        let calendar = calendar(utc: utc)
        let date = Date(timeIntervalSince1970: milliseconds / 1000)
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond, .weekday], from: date)
        let year = c.year ?? 1970, month = (c.month ?? 1) - 1, day = c.day ?? 1
        let hour = c.hour ?? 0, minute = c.minute ?? 0, second = c.second ?? 0
        let millis = (c.nanosecond ?? 0) / 1_000_000
        let weekday = (c.weekday ?? 1) - 1
        let dayOfYear = calendar.ordinality(of: .day, in: .year, for: date) ?? 1

        var out = ""
        var chars = specifier.makeIterator()
        while let char = chars.next() {
            guard char == "%" else { out.append(char); continue }
            guard var directive = chars.next() else { break }
            var pad: Character? = nil
            if directive == "-" || directive == "_" || directive == "0" {
                pad = directive
                guard let next = chars.next() else { break }
                directive = next
            }
            func padded(_ value: Int, _ width: Int, _ defaultPad: Character = "0") -> String {
                let text = String(value)
                let fill = pad ?? defaultPad
                guard fill != "-", text.count < width else { return text }
                return String(repeating: fill == "_" ? " " : String(fill), count: width - text.count) + text
            }
            switch directive {
            case "a": out += daysShort[weekday]
            case "A": out += daysLong[weekday]
            case "b", "h": out += monthsShort[month]
            case "B": out += monthsLong[month]
            case "d": out += padded(day, 2)
            case "e": out += padded(day, 2, " ")
            case "H": out += padded(hour, 2)
            case "I": out += padded(hour % 12 == 0 ? 12 : hour % 12, 2)
            case "j": out += padded(dayOfYear, 3)
            case "L": out += padded(millis, 3)
            case "m": out += padded(month + 1, 2)
            case "M": out += padded(minute, 2)
            case "p": out += hour < 12 ? "AM" : "PM"
            case "q": out += String(month / 3 + 1)
            case "Q": out += VegaLiteValue.formatNumber(milliseconds.rounded())
            case "s": out += String(Int((milliseconds / 1000).rounded(.down)))
            case "S": out += padded(second, 2)
            case "u": out += String(weekday == 0 ? 7 : weekday)
            case "w": out += String(weekday)
            case "U": out += padded((dayOfYear + 6 - weekday) / 7, 2)
            case "y": out += padded(year % 100, 2)
            case "Y": out += padded(year, 4)
            case "Z":
                let offset = calendar.timeZone.secondsFromGMT(for: date) / 60
                out += (offset >= 0 ? "+" : "-") + padded(abs(offset) / 60, 2) + padded(abs(offset) % 60, 2)
            case "%": out += "%"
            default: out += "%" + String(directive)
            }
        }
        return out
    }

    /// The finest calendar unit `specifier` writes (`%d`: `.day`, `%b %Y`:
    /// `.month`): ticks closer than that would repeat a label. Nil when it
    /// writes no unit, or below a second.
    static func finestUnit(_ specifier: String) -> VegaLiteTimeTicks.Unit? {
        var finest: VegaLiteTimeTicks.Unit?
        var chars = specifier.makeIterator()
        while let char = chars.next() {
            guard char == "%", var directive = chars.next() else { continue }
            if directive == "-" || directive == "_" || directive == "0" {
                guard let next = chars.next() else { break }
                directive = next
            }
            let unit: VegaLiteTimeTicks.Unit
            switch directive {
            case "L", "f", "Q": return nil
            case "S", "s": unit = .second
            case "M": unit = .minute
            case "H", "I": unit = .hour
            case "a", "A", "d", "e", "j", "u", "w": unit = .day
            case "U", "W", "V": unit = .week
            case "b", "B", "h", "m", "q": unit = .month
            case "y", "Y": unit = .year
            default: continue
            }
            finest = min(finest ?? unit, unit)
        }
        return finest
    }

    /// Vega's multi-format for time axis ticks: the coarsest unit the instant
    /// sits on decides the label.
    static func multiFormat(_ milliseconds: Double, utc: Bool) -> String {
        let calendar = calendar(utc: utc)
        let date = Date(timeIntervalSince1970: milliseconds / 1000)
        let c = calendar.dateComponents([.month, .day, .hour, .minute, .second, .nanosecond], from: date)
        let spec: String
        if (c.nanosecond ?? 0) >= 1_000_000 {
            spec = ".%L"
        } else if (c.second ?? 0) != 0 {
            spec = ":%S"
        } else if (c.minute ?? 0) != 0 || (c.hour ?? 0) != 0 {
            spec = "%H:%M"
        } else if (c.day ?? 1) != 1 {
            spec = "%b %d"
        } else if (c.month ?? 1) != 1 {
            spec = "%B"
        } else {
            spec = "%Y"
        }
        return format(milliseconds, spec, utc: utc)
    }
}

/// Vega-Lite time units: truncate an instant to the parts a unit names.
/// Parts the unit leaves out take Vega's canonical values (year 2012,
/// January, the 1st), so `month` values from different years coincide.
struct VegaLiteTimeUnit: Equatable, Sendable {
    let name: String
    let utc: Bool

    init?(_ raw: String) {
        let lower = raw
        let utc = lower.hasPrefix("utc")
        let base = utc ? String(lower.dropFirst(3)) : lower
        guard VegaLiteSubset.timeUnits.contains(base) else { return nil }
        name = base
        self.utc = utc
    }

    private var hasYear: Bool { name.hasPrefix("year") }
    private var hasMonth: Bool { name.contains("month") }
    private var hasDate: Bool { name.hasSuffix("date") }

    func truncate(_ milliseconds: Double) -> Double? {
        guard milliseconds.isFinite else { return nil }
        let calendar = VegaLiteTimeFormat.calendar(utc: utc)
        let date = Date(timeIntervalSince1970: milliseconds / 1000)
        let c = calendar.dateComponents([.year, .month, .day, .hour, .weekday], from: date)
        var year = 2012, month = 1, day = 1, hour = 0
        switch name {
        case "year": year = c.year ?? 2012
        case "quarter": month = ((c.month ?? 1) - 1) / 3 * 3 + 1
        case "month": month = c.month ?? 1
        case "yearmonth": year = c.year ?? 2012; month = c.month ?? 1
        case "yearmonthdate": year = c.year ?? 2012; month = c.month ?? 1; day = c.day ?? 1
        case "monthdate": month = c.month ?? 1; day = c.day ?? 1
        case "date": day = c.day ?? 1
        case "day": day = 1 + ((c.weekday ?? 1) - 1) // Jan 1 2012 is a Sunday
        case "hours": hour = c.hour ?? 0
        case "week", "yearweek":
            // Start of the Sunday-based week the instant falls in.
            let weekday = (c.weekday ?? 1) - 1
            guard let dayStart = calendar.date(from: DateComponents(year: c.year, month: c.month, day: c.day)),
                  let sunday = calendar.date(byAdding: .day, value: -weekday, to: dayStart) else { return nil }
            if name == "yearweek" { return sunday.timeIntervalSince1970 * 1000 }
            // `week` alone: the same week number in 2012.
            let week = calendar.component(.weekOfYear, from: sunday)
            guard let jan1 = calendar.date(from: DateComponents(year: 2012, month: 1, day: 1)),
                  let start = calendar.date(byAdding: .weekOfYear, value: week - 1, to: jan1) else { return nil }
            return start.timeIntervalSince1970 * 1000
        default: break
        }
        return VegaLiteDateParser.milliseconds(
            year: year, month: month, day: day, hour: hour, minute: 0, second: 0, zone: calendar.timeZone
        )
    }

    /// Vega-Lite's default label format for the unit.
    var defaultFormat: String {
        switch name {
        case "year": "%Y"
        case "quarter": "Q%q"
        case "month": "%b"
        case "yearmonth": "%b %Y"
        case "yearmonthdate": "%b %d, %Y"
        case "monthdate": "%b %d"
        case "date": "%d"
        case "day": "%a"
        case "week": "W%U"
        case "yearweek": "%Y W%U"
        case "hours": "%H"
        default: "%Y-%m-%d"
        }
    }

    /// Vega-Lite's derived field name, `yearmonthdate_date`.
    func fieldName(for field: String) -> String {
        (utc ? "utc" : "") + name + "_" + field
    }

    /// Axis title words, "date (year-month-date)".
    var titleSuffix: String {
        let parts: [String] = switch name {
        case "yearmonthdate": ["year", "month", "date"]
        case "yearmonth": ["year", "month"]
        case "monthdate": ["month", "date"]
        case "yearweek": ["year", "week"]
        default: [name]
        }
        return parts.joined(separator: "-")
    }
}
