import Foundation

/// A table ordered by one of its columns: which column, which way, and how that
/// column's cells read.
///
/// View state only. The rows keep the order the file or the message gave them,
/// and a viewer draws them through this; nothing rewrites the source, and copy
/// or a full-screen open takes whatever order the reader is looking at.
struct TableSort: Equatable {
    enum Direction: Equatable {
        case ascending
        case descending
    }

    /// How a column's cells read, from the same classification that
    /// right-aligns a column of numbers (`MarkdownTableColumnAlignment.kind`).
    enum Kind: Equatable {
        /// Numbers and blanks: by value ("1,702 ms" is 1702).
        case number
        /// Dates and times: chronologically.
        case date
        /// Everything else, mixed columns included: by localized text.
        case text
    }

    let column: Int
    let direction: Direction
    let kind: Kind

    /// The sort after tapping `column`'s header, whose cells read as `kind`:
    /// largest first for numbers and dates and A→Z for text, then the other way,
    /// then the table's own order (nil).
    static func afterTap(_ current: Self?, column: Int, kind: Kind) -> Self? {
        let start = Self(column: column, direction: firstDirection(for: kind), kind: kind)
        guard let current, current.column == column else { return start }
        guard current.direction == start.direction else { return nil }
        return Self(column: column, direction: start.direction == .ascending ? .descending : .ascending, kind: kind)
    }

    /// Where a tap on the column starts: largest first for numbers and dates,
    /// A→Z for text.
    static func firstDirection(for kind: Kind) -> Direction {
        kind == .text ? .ascending : .descending
    }

    /// The mark the sorted column's header shows after its name.
    var glyph: String {
        direction == .ascending ? "▲" : "▼"
    }

    /// What the sorted header says for VoiceOver.
    var stateDescription: String {
        switch direction {
        case .ascending: String(localized: "Sorted ascending")
        case .descending: String(localized: "Sorted descending")
        }
    }

    // MARK: - Reading a column

    /// How the cells of one column read.
    static func kind(of cells: [String]) -> Kind {
        var numbers = 0
        var dates = 0
        var text = 0
        for cell in cells {
            switch MarkdownTableColumnAlignment.kind(of: cell) {
            case .number: numbers += 1
            case .empty: continue
            case .text:
                if dateValue(cell) == nil { text += 1 } else { dates += 1 }
            }
        }
        if text == 0, dates == 0, numbers > 0 { return .number }
        if text == 0, dates > 0, numbers == 0 { return .date }
        return .text
    }

    /// The rows' order under this sort: entry `i` is the table row drawn in
    /// position `i`. Stable, so rows that compare equal keep the table's order;
    /// blanks come last either way.
    func order(rowCount: Int, cell: (Int) -> String) -> [Int] {
        var ranks: [Rank] = []
        ranks.reserveCapacity(rowCount)
        for row in 0 ..< rowCount {
            ranks.append(Rank(cell(row), kind: kind))
        }
        let rows = Array(0 ..< rowCount)
        return rows.sorted { (left: Int, right: Int) -> Bool in
            let lhs = ranks[left], rhs = ranks[right]
            if lhs.isBlank != rhs.isBlank { return rhs.isBlank }
            guard !lhs.isBlank else { return left < right }
            switch kind {
            case .number, .date:
                guard lhs.number != rhs.number else { return left < right }
                return direction == .ascending ? lhs.number < rhs.number : lhs.number > rhs.number
            case .text:
                let comparison = lhs.text.localizedStandardCompare(rhs.text)
                guard comparison != .orderedSame else { return left < right }
                return direction == .ascending ? comparison == .orderedAscending : comparison == .orderedDescending
            }
        }
    }

    /// One cell read as its column's kind.
    private struct Rank {
        var isBlank = false
        var number: Double = 0
        var text = ""

        init(_ cell: String, kind: Kind) {
            switch kind {
            case .number:
                if let value = TableSort.numberValue(cell) { number = value } else { isBlank = true }
            case .date:
                if let value = TableSort.dateValue(cell) { number = value } else { isBlank = true }
            case .text:
                if MarkdownTableColumnAlignment.kind(of: cell) == .empty {
                    isBlank = true
                } else {
                    text = cell
                }
            }
        }
    }

    // MARK: - Numbers

    /// A cell the table reads as a number, as its value: sign, currency,
    /// thousands separators, a trailing "%", and a short unit dropped, so
    /// "1,702 ms", "99.95%", "$7.76", "about 2.0 ms", and "−3" compare as 1702,
    /// 99.95, 7.76, 2.0, and -3.
    static func numberValue(_ text: String) -> Double? {
        guard MarkdownTableColumnAlignment.kind(of: text) == .number else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let characters = Array(trimmed)
        guard let first = characters.firstIndex(where: { $0.isASCII && $0.isNumber }),
              let last = characters.lastIndex(where: { $0.isASCII && $0.isNumber })
        else { return nil }
        let negative = characters[..<first].contains { $0 == "-" || $0 == "\u{2212}" }
        let digits = String(characters[first ... last].filter { $0.isASCII && ($0.isNumber || $0 == "." || $0 == ",") })
        guard let magnitude = decimal(digits) else { return nil }
        return negative ? -magnitude : magnitude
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

    // MARK: - Dates and times

    /// A cell the table reads as an instant, in seconds: an ISO date
    /// ("2026-11-26", with an optional `T` time and zone), or a time of day
    /// ("9:41", "09:41:07.5"). Nil for anything else, so a column of these sorts
    /// chronologically.
    static func dateValue(_ text: String) -> Double? {
        var scanner = InstantScanner(text.trimmingCharacters(in: .whitespaces))
        guard !scanner.isAtEnd else { return nil }
        // The date, then the time if one follows it.
        if let year = scanner.fixed(4),
           scanner.take("-"),
           let month = scanner.fixed(2),
           scanner.take("-"),
           let day = scanner.fixed(2) {
            guard (1 ... 12).contains(month), (1 ... 31).contains(day) else { return nil }
            var seconds = Double(daysSince1970(year: year, month: month, day: day)) * 86_400
            // "T" or a space opens the time of day.
            if scanner.take("T") || scanner.take(" ") {
                guard let time = scanner.timeOfDay() else { return nil }
                seconds += time
            }
            if let zone = scanner.zone() { seconds -= Double(zone) }
            return scanner.isAtEnd ? seconds : nil
        }
        guard let time = scanner.timeOfDay(), scanner.isAtEnd else { return nil }
        return time
    }

    /// Days from 1970-01-01 to a Gregorian date, in UTC.
    private static func daysSince1970(year: Int, month: Int, day: Int) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components) else { return 0 }
        return Int((date.timeIntervalSince1970 / 86_400).rounded(.down))
    }

    /// Reads an ISO date, a time of day, or both, left to right.
    private struct InstantScanner {
        private let characters: [Character]
        private var index = 0

        init(_ text: String) {
            characters = Array(text)
        }

        var isAtEnd: Bool { index >= characters.count }

        /// Exactly `count` digits.
        mutating func fixed(_ count: Int) -> Int? {
            guard index + count <= characters.count else { return nil }
            var value = 0
            for character in characters[index ..< index + count] {
                guard let digit = character.wholeNumberValue else { return nil }
                value = value * 10 + digit
            }
            index += count
            return value
        }

        /// One to `count` digits.
        mutating func varying(_ count: Int) -> (value: Int, digits: Int)? {
            var value = 0
            var digits = 0
            while digits < count, index < characters.count, let digit = characters[index].wholeNumberValue {
                value = value * 10 + digit
                digits += 1
                index += 1
            }
            return digits > 0 ? (value, digits) : nil
        }

        mutating func take(_ character: Character) -> Bool {
            guard index < characters.count, characters[index] == character else { return false }
            index += 1
            return true
        }

        /// `H:mm` or `HH:mm:ss`, with an optional fraction of a second, as seconds.
        mutating func timeOfDay() -> Double? {
            guard let hour = varying(2)?.value, take(":"), let minute = varying(2)?.value,
                  (0 ... 23).contains(hour), (0 ... 59).contains(minute)
            else { return nil }
            var seconds = Double(hour * 3600 + minute * 60)
            guard take(":") else { return seconds }
            guard let second = varying(2), (0 ... 60).contains(second.value) else { return nil }
            seconds += Double(second.value)
            guard take(".") else { return seconds }
            guard let fraction = varying(6) else { return nil }
            return seconds + Double(fraction.value) / pow(10, Double(fraction.digits))
        }

        /// `Z`, or an offset from UTC as `+02:00` or `-0700`, in seconds east.
        mutating func zone() -> Int? {
            if take("Z") { return 0 }
            guard index < characters.count, characters[index] == "+" || characters[index] == "-" else { return nil }
            let negative = characters[index] == "-"
            index += 1
            guard let hours = fixed(2) else { return nil }
            _ = take(":")
            guard let minutes = fixed(2) else { return nil }
            let offset = hours * 3600 + minutes * 60
            return negative ? -offset : offset
        }
    }
}
