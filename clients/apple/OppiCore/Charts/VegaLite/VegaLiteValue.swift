import Foundation

/// One data cell or expression result, with JavaScript's value semantics.
///
/// Vega-Lite specs are written for a JavaScript runtime, so filters and
/// calculations must coerce the way JavaScript does: `datum.hr < 140` compares
/// numerically even when the CSV cell is the string "122", while `+` with a
/// string concatenates. Dates are numbers (milliseconds since the epoch), as
/// Vega's date parser returns them, so `datum.date >= '2026-09-07'` is false
/// here exactly as it is in the official renderer.
enum VegaLiteValue: Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([VegaLiteValue])

    // MARK: Coercion (ECMAScript ToNumber / ToBoolean / ToString)

    var number: Double {
        switch self {
        case .null: 0
        case .bool(let b): b ? 1 : 0
        case .number(let n): n
        case .string(let s): Self.parseNumber(s)
        case .array(let a):
            a.isEmpty ? 0 : (a.count == 1 ? a[0].number : .nan)
        }
    }

    /// The number a chart can place, or nil for null, NaN, and text.
    var finiteNumber: Double? {
        switch self {
        case .null: return nil
        case .string(let s) where s.trimmingCharacters(in: .whitespaces).isEmpty: return nil
        default:
            let n = number
            return n.isFinite ? n : nil
        }
    }

    var truthy: Bool {
        switch self {
        case .null: false
        case .bool(let b): b
        case .number(let n): !(n == 0 || n.isNaN)
        case .string(let s): !s.isEmpty
        case .array: true
        }
    }

    var string: String {
        switch self {
        case .null: "null"
        case .bool(let b): b ? "true" : "false"
        case .number(let n): Self.formatNumber(n)
        case .string(let s): s
        case .array(let a): a.map { $0 == .null ? "" : $0.string }.joined(separator: ",")
        }
    }

    var isNull: Bool { self == .null }

    /// `isValid`: not null and not NaN.
    var isValid: Bool {
        switch self {
        case .null: false
        case .number(let n): !n.isNaN
        default: true
        }
    }

    /// JavaScript `Number(text)`: blank is 0, anything that is not a decimal
    /// literal is NaN.
    static func parseNumber(_ text: String) -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 0 }
        switch trimmed {
        case "Infinity", "+Infinity": return .infinity
        case "-Infinity": return -.infinity
        default: break
        }
        // Swift's Double accepts "nan", "inf" and hex floats; JavaScript does not.
        guard trimmed.allSatisfy({ $0.isASCII && ($0.isNumber || "+-.eE".contains($0)) }) else { return .nan }
        return Double(trimmed) ?? .nan
    }

    /// JavaScript `Number.prototype.toString()`.
    static func formatNumber(_ n: Double) -> String {
        if n.isNaN { return "NaN" }
        if n.isInfinite { return n > 0 ? "Infinity" : "-Infinity" }
        if n == n.rounded(), abs(n) < 1e21 {
            return n == 0 ? "0" : String(format: "%.0f", n)
        }
        var text = "\(n)"
        // Swift writes 1e-07; JavaScript writes 1e-7.
        if let e = text.firstIndex(of: "e") {
            let mantissa = text[..<e]
            var exponent = String(text[text.index(after: e)...])
            let sign = exponent.hasPrefix("-") ? "-" : "+"
            exponent = String(exponent.drop { $0 == "-" || $0 == "+" || $0 == "0" })
            text = "\(mantissa)e\(sign)\(exponent.isEmpty ? "0" : exponent)"
        }
        return text
    }

    // MARK: Operators

    /// `a + b`: string concatenation when either side is text (or an array).
    static func add(_ a: Self, _ b: Self) -> Self {
        switch (a, b) {
        case (.string, _), (_, .string), (.array, _), (_, .array):
            return .string(a.string + b.string)
        default:
            return .number(a.number + b.number)
        }
    }

    /// Abstract relational comparison: strings compare by code units, anything
    /// else numerically. Nil when either side is NaN (every comparison false).
    static func compare(_ a: Self, _ b: Self) -> ComparisonResult? {
        if case .string(let x) = a, case .string(let y) = b {
            if x == y { return .orderedSame }
            return Array(x.utf16).lexicographicallyPrecedes(Array(y.utf16)) ? .orderedAscending : .orderedDescending
        }
        let x = a.number, y = b.number
        if x.isNaN || y.isNaN { return nil }
        return x < y ? .orderedAscending : (x > y ? .orderedDescending : .orderedSame)
    }

    /// `==`.
    static func looseEquals(_ a: Self, _ b: Self) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case (.null, _), (_, .null): return false
        case (.string(let x), .string(let y)): return x == y
        case (.array, .array): return false // distinct objects
        default:
            let x = a.number, y = b.number
            return !x.isNaN && x == y
        }
    }

    /// `===`.
    static func strictEquals(_ a: Self, _ b: Self) -> Bool {
        switch (a, b) {
        case (.number(let x), .number(let y)): return x == y
        case (.array, .array): return false
        default: return a == b
        }
    }

    /// Order used for discrete domains and sorting: Vega's ascending
    /// comparator, which puts nulls first and compares like `<`.
    static func ascending(_ a: Self, _ b: Self) -> Bool {
        if a.isNull { return !b.isNull }
        if b.isNull { return false }
        if case .number(let x) = a, case .number(let y) = b {
            if x.isNaN { return !y.isNaN }
            return x < y
        }
        return compare(a, b) == .orderedAscending
    }

    /// The distinct non-null `values` in a discrete domain's order: first
    /// seen, descending, a listed order (then the rest as seen), or else
    /// ascending. A discrete scale's domain and a facet's panels both use it.
    static func domain(_ values: [Self], sort: VegaLiteSpec.Sort) -> [Self] {
        var seen = Set<Self>()
        var unique: [Self] = []
        for value in values where !value.isNull && !seen.contains(value) {
            seen.insert(value)
            unique.append(value)
        }
        switch sort {
        case .none:
            return unique
        case .descending:
            return unique.sorted { ascending($1, $0) }
        case .values(let order):
            let listed = order.filter { seen.contains($0) }
            let rest = unique.filter { !order.contains($0) }
            return listed + rest
        case .automatic, .ascending, .field, .channel:
            return unique.sorted { ascending($0, $1) }
        }
    }
}

// MARK: - Dates

/// Parses date text the forms data files use, as JavaScript's `Date.parse`
/// does with one exception: date-only ISO text (`2025-09-01`, `2025-09`,
/// `2025`) is local midnight, not UTC midnight, so a day labelled in local
/// time stays that day west of Greenwich. Date-time ISO text without an
/// offset is local time (ECMAScript 2015+). The Vega engine reads dates the
/// same way (`VegaEngineBridge.js` patches its `Date.parse`).
enum VegaLiteDateParser {
    static func parse(_ text: String, timeZone: TimeZone = .current) -> Double? {
        let s = text.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        if let iso = parseISO(s, timeZone: timeZone) { return iso }
        return parseSlashed(s, timeZone: timeZone)
    }

    private static func ints(_ s: Substring) -> Int? {
        guard !s.isEmpty, s.allSatisfy(\.isASCII), s.allSatisfy(\.isNumber) else { return nil }
        return Int(s)
    }

    private static func parseISO(_ s: String, timeZone: TimeZone) -> Double? {
        // YYYY, YYYY-MM, YYYY-MM-DD, then optional [T ]HH:MM[:SS[.sss]][Z|±HH:MM]
        let chars = Array(s)
        guard chars.count >= 4, let year = ints(s.prefix(4)) else { return nil }
        var month = 1, day = 1, hour = 0, minute = 0, second = 0.0
        var index = 4
        var dateOnly = true
        func take(_ n: Int) -> Int? {
            guard index + n <= chars.count else { return nil }
            let value = ints(Substring(String(chars[index..<index + n])))
            index += n
            return value
        }
        if index < chars.count {
            guard chars[index] == "-" else { return nil }
            index += 1
            guard let m = take(2) else { return nil }
            month = m
            if index < chars.count, chars[index] == "-" {
                index += 1
                guard let d = take(2) else { return nil }
                day = d
            }
        }
        var offsetSeconds: Int?
        if index < chars.count {
            guard chars[index] == "T" || chars[index] == " " else { return nil }
            index += 1
            dateOnly = false
            guard let h = take(2), index < chars.count, chars[index] == ":" else { return nil }
            index += 1
            guard let mi = take(2) else { return nil }
            hour = h
            minute = mi
            if index < chars.count, chars[index] == ":" {
                index += 1
                guard let sec = take(2) else { return nil }
                second = Double(sec)
                if index < chars.count, chars[index] == "." {
                    index += 1
                    let start = index
                    while index < chars.count, chars[index].isNumber { index += 1 }
                    if let fraction = Double("0." + String(chars[start..<index])) { second += fraction }
                }
            }
            if index < chars.count {
                if chars[index] == "Z" {
                    offsetSeconds = 0
                    index += 1
                } else if chars[index] == "+" || chars[index] == "-" {
                    let sign = chars[index] == "-" ? -1 : 1
                    index += 1
                    guard let oh = take(2) else { return nil }
                    if index < chars.count, chars[index] == ":" { index += 1 }
                    let om = take(2) ?? 0
                    offsetSeconds = sign * (oh * 3600 + om * 60)
                }
            }
        }
        guard index == chars.count, (1...12).contains(month), (1...31).contains(day),
              hour <= 24, minute < 60, second < 61 else { return nil }
        let zone: TimeZone
        if dateOnly {
            zone = timeZone
        } else if let offsetSeconds {
            zone = TimeZone(secondsFromGMT: offsetSeconds) ?? .gmt
        } else {
            zone = timeZone
        }
        return milliseconds(year: year, month: month, day: day, hour: hour, minute: minute, second: second, zone: zone)
    }

    /// `2026/11/01` and `11/01/2026`, local time (what V8 accepts).
    private static func parseSlashed(_ s: String, timeZone: TimeZone) -> Double? {
        let parts = s.split(separator: "/")
        guard parts.count == 3, let a = ints(parts[0]), let b = ints(parts[1]), let c = ints(parts[2]) else { return nil }
        let (year, month, day) = parts[0].count == 4 ? (a, b, c) : (c, a, b)
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        return milliseconds(year: year, month: month, day: day, hour: 0, minute: 0, second: 0, zone: timeZone)
    }

    static func milliseconds(
        year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Double, zone: TimeZone
    ) -> Double? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let whole = Int(second)
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: whole)
        guard let date = calendar.date(from: components) else { return nil }
        return (date.timeIntervalSince1970 + (second - Double(whole))) * 1000
    }
}
