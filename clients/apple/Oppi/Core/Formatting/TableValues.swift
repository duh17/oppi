import Foundation

/// What a table column holds, as one reader reads it.
///
/// A column is read by exactly one kind of value: the reader that reads the
/// majority of its cells (`TableSort.kind(of:header:context:)`). Adding a kind is
/// one type conforming to `TableValueReader` plus its entry in
/// `TableValueReaders.all`; nothing here or in `TableSort` switches on the kind.
enum TableValueKind: String, Sendable, CaseIterable {
    /// Numbers with thousands separators, a short unit, and a k/M/B multiplier.
    case number
    /// Sizes in bytes, decimal or binary: "1.2 MB", "512 KiB", `ls -h`'s "4.0K".
    case size
    /// Spans of time: "4:59", "1h 20m", "250 ms", "3 days".
    case duration
    /// Instants: ISO dates, clock times, month names, locale numeric dates, and
    /// relatives such as "yesterday".
    case date
    /// A number written with a percent sign.
    case percentage
    /// Dot-separated versions, where 1.10 is newer than 1.9. Read only in a
    /// column that shows it holds versions, since 1.10 and 1.1 are not the same
    /// value.
    case version
    /// Yes and no, ticks and crosses: true first.
    case boolean
    /// Everything else words: the Finder's number-aware text order.
    case text
}

/// One cell's value as its column's reader reads it: what the order compares.
enum TableValue: Equatable, Sendable {
    case number(Double)
    case text(String)
}

/// What a reader needs besides the cell: the clock that relative dates resolve
/// against, and the locale that says how a numeric date is written.
struct TableValueContext: Sendable {
    /// The order a numeric date writes its fields in this locale.
    enum DateField: Sendable {
        case day
        case month
        case year
    }

    let now: Date
    let locale: Locale
    let timeZone: TimeZone
    /// The reader's calendar: Gregorian, in the reader's zone, so "yesterday" is
    /// the yesterday the clock on the wall shows. Made once, not per cell.
    let calendar: Calendar
    /// "30/11/2026" is day first in en_GB and de_DE, month first in en_US.
    let numericDateOrder: [DateField]

    init(now: Date = Date(), locale: Locale = .current, timeZone: TimeZone = .current) {
        self.now = now
        self.locale = locale
        self.timeZone = timeZone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
        // The locale's own short date pattern, fields only: separators, literals
        // and quoting do not matter, the order of day, month and year does. A
        // pattern writes a field once or twice ("dd/MM/y"), so each counts once.
        let pattern = DateFormatter.dateFormat(fromTemplate: "yMd", options: 0, locale: locale) ?? "M/d/y"
        var order: [DateField] = []
        for character in pattern {
            let field: DateField? = switch character {
            case "d": .day
            case "M": .month
            case "y": .year
            default: nil
            }
            guard let field, !order.contains(field) else { continue }
            order.append(field)
        }
        numericDateOrder = order.count == 3 ? order : [.month, .day, .year]
    }

    /// The current clock and locale, read at the moment it is asked.
    static var current: Self { Self() }
}

/// One kind of value a table column can hold.
///
/// A reader answers for a cell it can read, and for nothing else; the column's
/// kind is the reader that answers for the majority of its non-blank cells.
protocol TableValueReader: Sendable {
    /// What this reader reads: the kind the column is, and the registry's key.
    var kind: TableValueKind { get }
    /// The value one cell spells out, cell and nothing else; nil when this
    /// reader cannot read it.
    func value(ofCell text: String, in context: TableValueContext) -> TableValue?
    /// Whether this reader names a column whose cells it reads this way: `read`
    /// of the column's non-blank `cells` read, and the column's `header` may
    /// name it. A reader whose value has look-alikes asks for a column that says
    /// which it is — a version column, not a column of decimals.
    func namesColumn(_ cells: [String], read: Int, majority: Int, header: String?) -> Bool
}

extension TableValueReader {
    /// A reader whose cells cannot be mistaken for another kind names any column
    /// it reads the majority of.
    func namesColumn(_: [String], read _: Int, majority _: Int, header _: String?) -> Bool { true }
}

extension TableValueReader {
    /// The value a cell sorts by: what it says, or, when it says nothing this
    /// reader reads, the value it leads with. "83 (Dec 1)" leads with 83, and
    /// the note in brackets — the day it was measured — only follows it.
    func key(for cell: String, in context: TableValueContext) -> TableValue? {
        let trimmed = cell.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let value = value(ofCell: trimmed, in: context) { return value }
        guard let head = TableCellText.leadingValue(of: trimmed) else { return nil }
        return value(ofCell: head, in: context)
    }
}

/// What a cell says besides its value: the note it leads with, and the shape of
/// the text it is.
enum TableCellText {
    /// A cell's own value without the note that follows it: "83 (Dec 1)" is 83.
    static func leadingValue(of cell: String) -> String? {
        guard let open = cell.firstIndex(of: "("), cell[cell.index(after: open)...].contains(")") else { return nil }
        let head = cell[..<open].trimmingCharacters(in: .whitespaces)
        return head.isEmpty ? nil : head
    }
}

/// The readers a column's cells are tried against.
enum TableValueReaders {
    /// Every reader, in the order a tie is broken: when two readers read the
    /// same cells the earlier one names the column, so the more specific
    /// reading wins over the plainer one ("1.2 MB" is a size, not 1.2).
    static let all: [any TableValueReader] = [
        BooleanValueReader(),
        PercentageValueReader(),
        VersionValueReader(),
        SizeValueReader(),
        DateValueReader(),
        DurationValueReader(),
        NumberValueReader(),
    ]

    /// The fallback for a column of words. Not in `all`: a column only reads as
    /// text when it has something to say as text (`TableSort.kind(of:)`).
    static let text: any TableValueReader = TextValueReader()

    private static let byKind: [TableValueKind: any TableValueReader] =
        Dictionary(uniqueKeysWithValues: (all + [text]).map { ($0.kind, $0) })

    /// The reader that reads `kind`.
    static func reader(for kind: TableValueKind) -> any TableValueReader {
        // Every kind has a reader; one without is a registry mistake.
        byKind[kind] ?? TextValueReader()
    }

    /// The kinds a header's words name, when they name one. A cell like "4:59"
    /// reads as a clock time or as a lap, so "Lap pace" or "Duration" settles
    /// which the column is; with no word for it the earlier reader wins.
    private static let headerWords: [(words: [String], kind: TableValueKind)] = [
        (["duration", "took", "elapsed", "runtime", "run time", "pace", "lap", "split", "spent"], .duration),
        (["size", "bytes", "disk", "memory", "storage", "usage"], .size),
        (["percent", "pct", "share"], .percentage),
        // Not "build": a build's cost, time or size is not a version.
        (["version", "release"], .version),
        (["done", "ok", "yes", "passed", "enabled", "flag"], .boolean),
        (["date", "day", "when", "start", "end", "bed", "wake", "time", "created", "updated", "since", "due"], .date),
        (["count", "calls", "lines", "files", "number", "total", "amount", "rows"], .number),
    ]

    /// The kind `header` names, if it names one, by whole words: "Disk space"
    /// names a size, not a pace, and "Conversion rate" no version.
    static func hintedKind(for header: String?) -> TableValueKind? {
        guard let header, !header.isEmpty else { return nil }
        let words = header.lowercased().split { !$0.isLetter && !$0.isNumber }
        guard !words.isEmpty else { return nil }
        return headerWords.first { entry in
            entry.words.contains { phrase in
                let parts = phrase.split(separator: " ")
                return words.indices.contains { words[$0...].starts(with: parts) }
            }
        }?.kind
    }
}

// MARK: - Booleans

/// Yes and no, ticks and crosses.
struct BooleanValueReader: TableValueReader {
    let kind = TableValueKind.boolean

    private static let trueWords: Set<String> = ["true", "yes", "y", "on", "enabled", "✓", "✔", "✅", "☑"]
    private static let falseWords: Set<String> = ["false", "no", "n", "off", "disabled", "✗", "✘", "❌", "☒"]

    func value(ofCell text: String, in context: TableValueContext) -> TableValue? {
        let word = text.lowercased()
        if Self.trueWords.contains(word) { return .number(1) }
        if Self.falseWords.contains(word) { return .number(0) }
        return nil
    }
}

// MARK: - Numbers

/// Numbers with thousands separators, a short unit, a k/M/B multiplier, and the
/// hedges a report writes ahead of them.
struct NumberValueReader: TableValueReader {
    let kind = TableValueKind.number

    func value(ofCell text: String, in context: TableValueContext) -> TableValue? {
        // The table's own rule for a number cell, so a column right-aligns as a
        // number exactly when it sorts as one.
        guard MarkdownTableColumnAlignment.kind(of: text) == .number,
              let parsed = TableNumber.leading(text[...], multiplies: true)
        else { return nil }
        return .number(parsed.value)
    }
}

/// Numbers written with a percent sign.
struct PercentageValueReader: TableValueReader {
    let kind = TableValueKind.percentage

    func value(ofCell text: String, in context: TableValueContext) -> TableValue? {
        guard text.hasSuffix("%") else { return nil }
        let body = text.dropLast().trimmingCharacters(in: .whitespaces)
        guard let parsed = TableNumber.leading(body[...], multiplies: false),
              parsed.rest.trimmingCharacters(in: .whitespaces).isEmpty
        else { return nil }
        return .number(parsed.value)
    }
}

/// Sizes in bytes: "1.2 MB" is 1,200,000 bytes and "1 MiB" is 1,048,576, and
/// the `ls -h` and `du -h` short forms "512B", "4.0K", "1.2M", "3G" in powers
/// of 1,024, with a bare count as bytes.
///
/// A B, K or M on the digits is also a count's multiplier ("1.2B" is 1.2
/// billion), and a bare count is a number. So a column reads as sizes only where
/// it shows it holds them: a header that names a size, or a cell no count
/// writes ("3G", "1.5T", "20 B", "512 KB").
struct SizeValueReader: TableValueReader {
    let kind = TableValueKind.size

    /// Decimal units are 1,000 to the next, binary ones 1,024.
    private static let units: [String: Double] = [
        "b": 1, "byte": 1, "bytes": 1,
        "kb": 1e3, "mb": 1e6, "gb": 1e9, "tb": 1e12, "pb": 1e15,
        "kib": 1_024, "mib": 1_048_576, "gib": 1_073_741_824, "tib": 1_099_511_627_776,
        "pib": 1_125_899_906_842_624,
    ]

    /// The `ls -h` letters, one capital on the digits.
    private static let shortUnits: [String: Double] = [
        "B": 1, "K": 1_024, "M": 1_048_576, "G": 1_073_741_824, "T": 1_099_511_627_776,
        "P": 1_125_899_906_842_624,
    ]

    func value(ofCell text: String, in context: TableValueContext) -> TableValue? {
        Self.parse(text).map { .number($0.bytes) }
    }

    func namesColumn(_ cells: [String], read: Int, majority: Int, header: String?) -> Bool {
        TableValueReaders.hintedKind(for: header) == .size || cells.contains { Self.isClear($0) }
    }

    /// A cell's bytes, and whether no count could have written it.
    private static func parse(_ text: String) -> (bytes: Double, clear: Bool)? {
        // Money is never a size: "$1.2B" is 1.2 billion dollars.
        guard !text.contains(where: TableNumber.currencies.contains),
              let parsed = TableNumber.leading(text[...], multiplies: false)
        else { return nil }
        let unit = parsed.rest.trimmingCharacters(in: .whitespaces)
        if unit.isEmpty { return (parsed.value, false) }
        let glued = parsed.rest.first != " "
        if glued, let multiplier = shortUnits[unit] {
            return (parsed.value * multiplier, !TableNumber.multiplies(unit))
        }
        // A small b on the digits is bits, not bytes; bytes stand apart ("20 B").
        guard !glued || unit.lowercased() != "b", let multiplier = units[unit.lowercased()] else { return nil }
        return (parsed.value * multiplier, true)
    }

    /// Whether one cell is a size and not a count, read the way a key is read.
    private static func isClear(_ cell: String) -> Bool {
        let trimmed = cell.trimmingCharacters(in: .whitespacesAndNewlines)
        return (parse(trimmed) ?? TableCellText.leadingValue(of: trimmed).flatMap(parse))?.clear == true
    }
}

// MARK: - Versions

/// Dot-separated versions, where 1.10 is newer than 1.9 and 2.0.1 newer than
/// both.
///
/// A version compares part by part, which is not how a decimal compares: 1.10 is
/// one point ten, not 1.1. So a cell only reads as a version where the column
/// says it is one — three or more parts ("1.2.3"), a "v" ("v1.9"), a
/// pre-release or build suffix ("1.2.3-rc1"), a column of mostly such cells, or
/// a header that names it ("Version", "Release"). Anywhere else a
/// dotted value is the number it looks like: 0.25 and 0.5 stay decimals.
struct VersionValueReader: TableValueReader {
    let kind = TableValueKind.version

    /// Each part padded to six digits, so one key compares by place value and
    /// then by words: "1.10" is 000001.000010, ahead of "1.9" at 000001.000009.
    /// A pre-release or build suffix ("-rc1", "+42") is dropped.
    func value(ofCell text: String, in context: TableValueContext) -> TableValue? {
        guard let parsed = Self.parse(text) else { return nil }
        return .text(parsed.parts.map { String(repeating: "0", count: 6 - $0.count) + $0 }.joined(separator: "."))
    }

    /// A column of dotted values names it when at least half of the cells it
    /// reads are unmistakable versions, or when the header says version or
    /// release. "1.10" on its own is the number 1.1.
    func namesColumn(_ cells: [String], read: Int, majority: Int, header: String?) -> Bool {
        if TableValueReaders.hintedKind(for: header) == .version { return true }
        let clear = cells.filter { Self.isClear($0) }.count
        return clear * 2 >= read
    }

    /// A dotted value cut into its parts, and whether it says outright that it
    /// is a version rather than a decimal: three or more parts, a "v", or a
    /// suffix after a dash or a plus. A suffix counts after three or more parts
    /// or as a word ("1.2-beta"); "0.25-0.5" is a range of decimals.
    private static func parse(_ text: String) -> (parts: [String], clear: Bool)? {
        var body = text.lowercased()
        var marked = false
        for prefix in ["version ", "version", "v"] where body.hasPrefix(prefix) {
            let rest = body.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            if rest.first?.isNumber == true {
                body = rest
                marked = true
            }
            break
        }
        for marker in ["-", "+"] {
            if let index = body.firstIndex(of: Character(marker)) {
                let head = String(body[..<index])
                let parts = head.filter { $0 == "." }.count + 1
                let tag = body[body.index(after: index)...]
                if parts >= 3 || (parts == 2 && tag.first?.isLetter == true) {
                    body = head
                    marked = true
                }
            }
        }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard (2 ... 6).contains(parts.count),
              parts.allSatisfy({ (1 ... 4).contains($0.count) && $0.allSatisfy(\.isNumber) })
        else { return nil }
        return (parts, marked || parts.count >= 3)
    }

    /// Whether one cell is a version and not a decimal, reading it the way a
    /// key is read: its own text, or the value it leads with.
    private static func isClear(_ cell: String) -> Bool {
        let trimmed = cell.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = parse(trimmed) { return parsed.clear }
        guard let head = TableCellText.leadingValue(of: trimmed), let parsed = parse(head) else { return false }
        return parsed.clear
    }
}

// MARK: - Durations

/// Spans of time: "4:59" (minutes and seconds), "1:02:03" (hours), and the
/// written forms "1h 20m", "45 s", "250 ms", "2 min", "3 days".
struct DurationValueReader: TableValueReader {
    let kind = TableValueKind.duration

    /// The unit words a written duration may use, in seconds.
    private static let units: [String: Double] = [
        "ns": 1e-9, "µs": 1e-6, "us": 1e-6, "ms": 1e-3,
        "s": 1, "sec": 1, "secs": 1, "second": 1, "seconds": 1,
        "m": 60, "min": 60, "mins": 60, "minute": 60, "minutes": 60,
        "h": 3_600, "hr": 3_600, "hrs": 3_600, "hour": 3_600, "hours": 3_600,
        "d": 86_400, "day": 86_400, "days": 86_400,
        "w": 604_800, "wk": 604_800, "wks": 604_800, "week": 604_800, "weeks": 604_800,
        "mo": 2_592_000, "mos": 2_592_000, "month": 2_592_000, "months": 2_592_000,
        "y": 31_536_000, "yr": 31_536_000, "yrs": 31_536_000, "year": 31_536_000, "years": 31_536_000,
    ]

    func value(ofCell text: String, in context: TableValueContext) -> TableValue? {
        // Money is never a span of time: "$10M" is ten million dollars.
        guard !text.contains(where: TableNumber.currencies.contains) else { return nil }
        if let colon = Self.colonForm(text) { return .number(colon) }
        return Self.writtenForm(text).map { .number($0) }
    }

    /// "4:59" and "1:02:03" as seconds. A cell with anything around the colon
    /// form is not one: a range ("5:30–6:30") or a clock with meridiems reads
    /// as something else.
    private static func colonForm(_ text: String) -> Double? {
        let parts = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        var fraction: Double = 0
        if parts.count == 2 {
            let digits = parts[1]
            guard (1 ... 3).contains(digits.count), digits.allSatisfy(\.isNumber),
                  let value = Double(digits)
            else { return nil }
            fraction = value / pow(10, Double(digits.count))
        }
        let fields = parts[0].split(separator: ":", omittingEmptySubsequences: false)
        guard (2 ... 3).contains(fields.count) else { return nil }
        var values: [Double] = []
        for field in fields {
            guard (1 ... 2).contains(field.count), field.allSatisfy(\.isNumber), let value = Double(field)
            else { return nil }
            values.append(value)
        }
        guard values[values.count - 1] < 60, values.count < 3 || values[1] < 60 else { return nil }
        // Two fields are minutes and seconds, three hours, minutes and seconds.
        let seconds = values.count == 3
            ? values[0] * 3_600 + values[1] * 60 + values[2]
            : values[0] * 60 + values[1]
        return seconds + fraction
    }

    /// "1h 20m", "45 s", "250 ms", "3 days": number-and-unit pairs that fill the
    /// cell, added up. A sign on the first pair signs the whole span: "-1h 20m"
    /// is minus eighty minutes. A capital M is millions, not minutes.
    private static func writtenForm(_ text: String) -> Double? {
        var rest = text[...]
        var total: Double = 0
        var negative = false
        var read = false
        while true {
            rest = rest.drop { $0 == " " || $0 == "," }
            if rest.isEmpty { break }
            guard let parsed = TableNumber.leading(rest, multiplies: false) else { return nil }
            var tail = parsed.rest.drop { $0 == " " }
            var unit = ""
            while let first = tail.first, first.isLetter || first == "µ" {
                unit.append(first)
                tail = tail.dropFirst()
            }
            guard unit != "M", let multiplier = units[unit.lowercased()] else { return nil }
            if !read, parsed.value.sign == .minus { negative = true }
            total += abs(parsed.value) * multiplier
            read = true
            rest = tail
        }
        guard read else { return nil }
        return negative ? -total : total
    }
}

// MARK: - Text

/// Everything else: words, compared as the Finder compares file names, so
/// "item 2" comes before "item 10".
struct TextValueReader: TableValueReader {
    let kind = TableValueKind.text

    func value(ofCell text: String, in context: TableValueContext) -> TableValue? {
        .text(text)
    }
}

// MARK: - Number parsing

/// A number a cell leads with, and what follows it.
enum TableNumber {
    /// The value `text` starts with: a hedge ("about "), a sign, a currency, a
    /// thousands separator, a decimal mark, and, when `multiplies`, a trailing
    /// k/M/B attached to the digits ("1.2k" is 1200). The rest is returned for
    /// the reader that wants a unit after it.
    static func leading(_ text: Substring, multiplies: Bool) -> (value: Double, rest: Substring)? {
        var rest = text
        for hedge in hedges where rest.lowercased().hasPrefix(hedge) {
            rest = rest.dropFirst(hedge.count)
            break
        }
        while let first = rest.first, prefixes.contains(first) { rest = rest.dropFirst() }
        rest = rest.drop { $0 == " " }
        let digits = rest.prefix { ($0.isASCII && $0.isNumber) || $0 == "." || $0 == "," }
        guard !digits.isEmpty, let magnitude = decimal(String(digits)) else { return nil }
        rest = rest.dropFirst(digits.count)
        var value = magnitude
        if multiplies, let suffix = rest.first, let multiplier = multipliers[suffix] {
            // Only when the letter is the whole suffix: "1.2k" is 1200, "1 kb"
            // keeps its space and stays a unit.
            let after = rest.dropFirst()
            if after.first?.isLetter != true { value *= multiplier }
        }
        let negative = text[..<rest.startIndex].contains { $0 == "-" || $0 == "\u{2212}" }
        return (negative ? -value : value, rest)
    }

    /// Words that hedge a number without making it prose.
    private static let hedges = ["about ", "approx. ", "approx ", "around ", "roughly ", "ca. ", "up to "]
    /// The currency marks a number may lead with.
    static let currencies: Set<Character> = ["$", "€", "£", "¥"]
    private static let prefixes: Set<Character> = currencies.union(["~", "≈", "<", ">", "≤", "≥", "±", "+", "-", "−"])
    private static let multipliers: [Character: Double] = ["k": 1e3, "K": 1e3, "M": 1e6, "B": 1e9]

    /// Whether `suffix` on the digits is a count's multiplier ("1.2k", "500M").
    static func multiplies(_ suffix: String) -> Bool {
        suffix.count == 1 && suffix.first.map { multipliers[$0] != nil } == true
    }

    /// A number from digits and separators. A comma groups thousands when it
    /// sets off threes after a short leading group ("1,702" is 1702, "12,5" is
    /// 12.5, "0,123" is 0.123); a dot is the decimal point, and several of
    /// either group ("1.234.567"). A cell with both reads the later one as the
    /// decimal point.
    private static func decimal(_ text: String) -> Double? {
        let dots = text.filter { $0 == "." }.count
        let commas = text.filter { $0 == "," }.count
        if dots == 0, commas == 0 { return Double(text) }
        if dots == 0 {
            guard groupsThousands(text, separator: ",") else {
                return Double(text.replacingOccurrences(of: ",", with: "."))
            }
            return Double(String(text.filter { $0 != "," }))
        }
        if commas == 0 {
            return Double(dots == 1 ? text : String(text.filter { $0 != "." }))
        }
        guard let dot = text.lastIndex(of: "."), let comma = text.lastIndex(of: ",") else { return nil }
        let decimalMark: Character = dot > comma ? "." : ","
        let grouping: Character = decimalMark == "." ? "," : "."
        let split = text.split(separator: decimalMark, maxSplits: 1, omittingEmptySubsequences: false)
        guard split.count == 2 else { return nil }
        let whole = String(split[0].filter { $0 != grouping })
        let fraction = String(split[1].filter { $0 != grouping })
        return Double("\(whole).\(fraction)")
    }

    /// Whether a separator splits the digits into a short leading group and
    /// threes after it: `1,702` and `1,234,567` but not `12,5` or `0,123`.
    private static func groupsThousands(_ text: String, separator: Character) -> Bool {
        let groups = text.split(separator: separator, omittingEmptySubsequences: false)
        guard groups.count > 1, groups[0].count <= 3, groups[0] != "0",
              groups[0].allSatisfy(\.isNumber) else { return false }
        return groups.dropFirst().allSatisfy { $0.count == 3 && $0.allSatisfy(\.isNumber) }
    }
}
