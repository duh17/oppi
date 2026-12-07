import Foundation

/// Instants: an ISO date with an optional time and zone, a clock time in 24- or
/// 12-hour form, a month name with a day, a numeric date written the way the
/// reader's locale writes dates, and the relative ones people write in tables
/// ("today", "3 days ago", "in 2 hours").
///
/// A clock time and a lap read the same text ("4:59"), so both this reader and
/// `DurationValueReader` answer for one; the column's kind takes the reader the
/// header names ("Duration", "Lap pace", else "Start time"), and with no word
/// for it the date reader, which is earlier in the registry, reads a bare clock.
struct DateValueReader: TableValueReader {
    let kind = TableValueKind.date

    /// English month names and abbreviations, as commands and files write them.
    private static let months: [String: Int] = [
        "jan": 1, "january": 1, "feb": 2, "february": 2, "mar": 3, "march": 3,
        "apr": 4, "april": 4, "may": 5, "jun": 6, "june": 6, "jul": 7, "july": 7,
        "aug": 8, "august": 8, "sep": 9, "sept": 9, "september": 9,
        "oct": 10, "october": 10, "nov": 11, "november": 11, "dec": 12, "december": 12,
    ]

    /// Units a relative date counts in, in seconds.
    private static let relatives: [String: Double] = [
        "s": 1, "sec": 1, "secs": 1, "second": 1, "seconds": 1,
        "min": 60, "mins": 60, "minute": 60, "minutes": 60,
        "h": 3_600, "hr": 3_600, "hrs": 3_600, "hour": 3_600, "hours": 3_600,
        "d": 86_400, "day": 86_400, "days": 86_400,
        "w": 604_800, "wk": 604_800, "week": 604_800, "weeks": 604_800,
        "mo": 2_592_000, "month": 2_592_000, "months": 2_592_000,
        "y": 31_536_000, "yr": 31_536_000, "year": 31_536_000, "years": 31_536_000,
    ]

    func value(ofCell text: String, in context: TableValueContext) -> TableValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let instant = Self.isoInstant(trimmed, in: context) { return .number(instant) }
        if let clock = Self.twelveHourClock(trimmed) { return .number(clock) }
        if let relative = Self.relativeInstant(trimmed, in: context) { return .number(relative) }
        if let named = Self.monthNameInstant(trimmed, in: context) { return .number(named) }
        if let numeric = Self.numericDateInstant(trimmed, in: context) { return .number(numeric) }
        return nil
    }

    // MARK: ISO dates, and clock times

    /// "2026-11-26", with an optional `T` or space time and a zone, or a bare
    /// time of day ("9:41", "09:41:07.5"). Nil for anything else, so a range or
    /// a date in words is not read here. A date with no zone is in the
    /// reader's, as a date in words is; one with a zone is where it says.
    private static func isoInstant(_ text: String, in context: TableValueContext) -> Double? {
        var scanner = InstantScanner(text)
        guard !scanner.isAtEnd else { return nil }
        // The date, then the time if one follows it.
        if let year = scanner.fixed(4),
           scanner.take("-"),
           let month = scanner.fixed(2),
           scanner.take("-"),
           let day = scanner.fixed(2) {
            var time: Double = 0
            // "T" or a space opens the time of day.
            if scanner.take("T") || scanner.take(" ") {
                guard let clock = scanner.timeOfDay() else { return nil }
                time = clock
            }
            let zone = scanner.zone()
            guard scanner.isAtEnd else { return nil }
            var calendar = context.calendar
            if let zone {
                guard let fixed = TimeZone(secondsFromGMT: zone) else { return nil }
                calendar.timeZone = fixed
            }
            return instant(year: year, month: month, day: day, seconds: time, in: calendar)
        }
        guard let time = scanner.timeOfDay(), scanner.isAtEnd else { return nil }
        return time
    }

    /// `seconds` into a Gregorian day in `calendar`'s zone, or nil for a day its
    /// month does not have ("2026-02-31").
    private static func instant(year: Int, month: Int, day: Int, seconds: Double, in calendar: Calendar) -> Double? {
        let whole = Int(seconds)
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = whole / 3_600
        components.minute = whole % 3_600 / 60
        components.second = whole % 60
        guard let date = calendar.date(from: components),
              calendar.component(.day, from: date) == day, calendar.component(.month, from: date) == month
        else { return nil }
        return date.timeIntervalSince1970 + seconds - Double(whole)
    }

    /// "9:41 am", "12:00 PM", "7:05 p.m." as seconds into the day.
    private static func twelveHourClock(_ text: String) -> Double? {
        let lowered = text.lowercased()
        for suffix in ["a.m.", "p.m.", "am", "pm"] where lowered.hasSuffix(suffix) {
            let body = lowered.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
            var scanner = InstantScanner(body)
            guard let time = scanner.timeOfDay(), scanner.isAtEnd else { return nil }
            let hour = Int(time / 3_600)
            guard (1 ... 12).contains(hour) else { return nil }
            let afternoon = suffix.contains("p")
            let hour24 = hour == 12 ? (afternoon ? 12 : 0) : (afternoon ? hour + 12 : hour)
            return Double(hour24) * 3_600 + time.truncatingRemainder(dividingBy: 3_600)
        }
        return nil
    }

    // MARK: Relative dates

    /// "today", "yesterday", "tomorrow", "now", and "3 days ago" or "in 2 hours",
    /// placed on the reader's own timeline.
    private static func relativeInstant(_ text: String, in context: TableValueContext) -> Double? {
        let lowered = text.lowercased()
        let calendar = context.calendar
        func startOfDay(offset: Int) -> Double? {
            guard let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: context.now))
            else { return nil }
            return day.timeIntervalSince1970
        }
        switch lowered {
        case "now": return context.now.timeIntervalSince1970
        case "today", "tonight", "this morning": return startOfDay(offset: 0)
        case "yesterday", "last night": return startOfDay(offset: -1)
        case "tomorrow": return startOfDay(offset: 1)
        default: break
        }
        var rest = lowered[...]
        let forward: Bool
        if rest.hasPrefix("in ") {
            forward = true
            rest = rest.dropFirst(3)
        } else {
            forward = false
        }
        let words = rest.split(separator: " ")
        let counted = forward ? words.count == 2 : words.count == 3 && words[2] == "ago"
        // A count is a number of units: "nan" and "inf" parse, and are not.
        guard counted, let count = Double(words[0]), count.isFinite, count >= 0,
              let unit = relatives[String(words[1])]
        else { return nil }
        let offset = count * unit
        return context.now.addingTimeInterval(forward ? offset : -offset).timeIntervalSince1970
    }

    // MARK: Month names

    /// "Nov 30", "Dec 1, 2026", "30 Nov 2026", "30 November": a month name with a
    /// day and an optional year. A date without a year is the reader's year.
    private static func monthNameInstant(_ text: String, in context: TableValueContext) -> Double? {
        let tokens = text.lowercased()
            .replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: { $0 == " " })
            .map(String.init)
        guard (2 ... 3).contains(tokens.count) else { return nil }
        var month: Int?
        var day: Int?
        var year: Int?
        for token in tokens {
            if let named = months[token] {
                guard month == nil else { return nil }
                month = named
            } else if token.allSatisfy(\.isNumber) {
                if token.count == 4, year == nil, let value = Int(token) {
                    year = value
                } else if token.count <= 2, day == nil, let value = Int(token) {
                    day = value
                } else {
                    return nil
                }
            } else {
                return nil
            }
        }
        guard let month, let day else { return nil }
        let calendar = context.calendar
        var components = DateComponents()
        components.year = year ?? calendar.component(.year, from: context.now)
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components),
              calendar.component(.day, from: date) == day, calendar.component(.month, from: date) == month
        else { return nil }
        return calendar.startOfDay(for: date).timeIntervalSince1970
    }

    // MARK: Numeric dates

    /// "11/30/2026" in en_US, "30/11/2026" in en_GB and "30.11.2026" in de_DE:
    /// three numbers split by one repeated mark, read in the locale's own order.
    /// Spaces are not a mark: "10 11 12" is three numbers.
    private static func numericDateInstant(_ text: String, in context: TableValueContext) -> Double? {
        var groups: [Int] = []
        var separators: [Character] = []
        var digits = ""
        for character in text {
            if character.isASCII, character.isNumber {
                digits.append(character)
                continue
            }
            guard ["/", ".", "-"].contains(character), !digits.isEmpty else { return nil }
            guard let value = Int(digits), groups.count < 3 else { return nil }
            groups.append(value)
            digits = ""
            separators.append(character)
        }
        guard !digits.isEmpty, let value = Int(digits), groups.count < 3 else { return nil }
        groups.append(value)
        guard groups.count == 3, Set(separators).count == 1 else { return nil }
        var components = DateComponents()
        for (index, field) in context.numericDateOrder.enumerated() {
            let number = groups[index]
            switch field {
            case .day: components.day = number
            case .month: components.month = number
            case .year: components.year = number < 100 ? 2_000 + number : number
            }
        }
        guard let year = components.year, (1_000 ... 2_999).contains(year),
              let month = components.month, (1 ... 12).contains(month),
              let day = components.day, (1 ... 31).contains(day)
        else { return nil }
        let calendar = context.calendar
        guard let date = calendar.date(from: components),
              calendar.component(.day, from: date) == day, calendar.component(.month, from: date) == month
        else { return nil }
        return calendar.startOfDay(for: date).timeIntervalSince1970
    }

    // MARK: - Scanning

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
            var seconds = Double(hour * 3_600 + minute * 60)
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
            let offset = hours * 3_600 + minutes * 60
            return negative ? -offset : offset
        }
    }
}
