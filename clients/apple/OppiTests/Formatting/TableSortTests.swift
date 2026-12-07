import Foundation
import Testing
@testable import Oppi

/// A table's sort: how a column reads, the order it draws, and the cycle a
/// header tap walks.
@Suite("Table sort")
struct TableSortTests {
    // MARK: - Fixtures

    /// A fixed clock and locale, so a relative date and a numeric date read the
    /// same on every machine.
    private func context(
        locale: String = "en_US",
        timeZone: String = "UTC",
        now: String = "2026-12-04T12:00:00Z"
    ) -> TableValueContext {
        let formatter = ISO8601DateFormatter()
        return TableValueContext(
            now: formatter.date(from: now) ?? Date(timeIntervalSince1970: 0),
            locale: Locale(identifier: locale),
            timeZone: TimeZone(identifier: timeZone) ?? .gmt
        )
    }

    private func numbers(_ cells: [String], in context: TableValueContext) -> [Double?] {
        cells.map { cell in
            guard case let .number(value)? = NumberValueReader().key(for: cell, in: context) else { return nil }
            return value
        }
    }

    private func key(_ cell: String, as kind: TableValueKind, in context: TableValueContext) -> TableValue? {
        TableValueReaders.reader(for: kind).key(for: cell, in: context)
    }

    // MARK: - Numbers

    @Test func numbersReadThroughSeparatorsSignsUnitsHedgesAndMultipliers() {
        let context = context()
        let values = numbers(
            ["1,702", "1,234,567", "99.95%", "$7.76", "−3", "-12", "1,702 ms", "about 2.0 ms", "4x"],
            in: context
        )
        #expect(values == [1702, 1_234_567, 99.95, 7.76, -3, -12, 1702, 2.0, 4])
        let separators = numbers(["12,5", "0,123", "1.234.567", "1.234,56"], in: context)
        #expect(separators == [12.5, 0.123, 1_234_567, 1234.56], "A comma can hold a decimal, and the later mark is the point")
        let multipliers = numbers(["1.2k", "3.4M", "2.1B", "12 k"], in: context)
        #expect(multipliers == [1_200, 3_400_000, 2_100_000_000, 12], "A k/M/B attached to the digits multiplies; a spaced one is a unit")
    }

    @Test func cellsTheTableDoesNotReadAsNumbersHaveNoValue() {
        let context = context()
        #expect(numbers(["", "—", "n/a", "failed", "2 requests"], in: context) == [nil, nil, nil, nil, nil],
                "A placeholder is a blank, and a long unit is text")
    }

    // MARK: - Sizes

    @Test func sizesReadInBytesDecimalAndBinary() {
        let context = context()
        #expect(key("1.2 MB", as: .size, in: context) == .number(1_200_000))
        #expect(key("512 KB", as: .size, in: context) == .number(512_000))
        #expect(key("1 MiB", as: .size, in: context) == .number(1_048_576))
        #expect(key("1,024 bytes", as: .size, in: context) == .number(1_024))
        #expect(key("20 B", as: .size, in: context) == .number(20))
        #expect(key("12 ms", as: .size, in: context) == nil, "A duration unit is not a size")
        #expect(key("1.2 M", as: .size, in: context) == nil, "A bare M is not a size unit")
        #expect(key("4:59", as: .size, in: context) == nil)
    }

    // MARK: - Durations

    @Test func durationsReadColonAndWrittenForms() {
        let context = context()
        #expect(key("4:59", as: .duration, in: context) == .number(299), "Four minutes and fifty-nine seconds")
        #expect(key("1:02:03", as: .duration, in: context) == .number(3_723))
        #expect(key("00:38.5", as: .duration, in: context) == .number(38.5))
        #expect(key("1h 20m", as: .duration, in: context) == .number(4_800))
        #expect(key("45 s", as: .duration, in: context) == .number(45))
        #expect(key("250 ms", as: .duration, in: context) == .number(0.25))
        #expect(key("2 min", as: .duration, in: context) == .number(120))
        #expect(key("3 days", as: .duration, in: context) == .number(259_200))
        #expect(key("1.5 h", as: .duration, in: context) == .number(5_400))
        #expect(key("1 day 4 h", as: .duration, in: context) == .number(100_800))
    }

    @Test func rangesAndClocksAreNotDurations() {
        let context = context()
        #expect(key("5:22–7:08", as: .duration, in: context) == nil, "A range has two values")
        #expect(key("23:15–01:25", as: .duration, in: context) == nil)
        #expect(key("9:41 am", as: .duration, in: context) == nil, "A meridiem makes it a clock")
        #expect(key("4:75", as: .duration, in: context) == nil, "No seventy-five seconds")
        #expect(key("under 60", as: .duration, in: context) == nil)
    }

    @Test func aNegativeWrittenDurationIsNegativeAsAWhole() {
        let context = context()
        #expect(key("-1h 20m", as: .duration, in: context) == .number(-4_800), "Minus one hour twenty, not minus forty minutes")
        #expect(key("−2 min 30 s", as: .duration, in: context) == .number(-150))
    }

    // MARK: - Money

    @Test func moneyWithAMultiplierReadsAsMoneyNotATimeOrASize() {
        let context = context()
        let raised = ["$10M", "$20M", "$500M", "$1.2B", "$3M"]
        #expect(TableSort.kind(of: raised, context: context) == .number, "Not ten minutes")
        #expect(order(raised, kind: .number, direction: .descending) == [3, 2, 1, 0, 4])
        #expect(TableSort.kind(of: ["$1.2B", "$2B", "$3B", "$4B", "$500M"], context: context) == .number,
                "Not 1.2 bytes")
        #expect(TableSort.kind(of: ["1.2B", "2B", "3B", "4B", "500M"], context: context) == .number,
                "A B on the digits is billions")
        #expect(key("$10m", as: .duration, in: context) == nil, "Money is never a span of time")
        #expect(key("10M", as: .duration, in: context) == nil, "A capital M is millions, not minutes")
        #expect(key("20 B", as: .size, in: context) == .number(20), "A spaced B is bytes")
    }

    @Test func anLsColumnOfShortSizesReadsAsBytes() {
        let context = context()
        let sizes = ["1.2M", "512B", "3G", "4.0K"]
        #expect(TableSort.kind(of: sizes, header: "Size", context: context) == .size)
        #expect(TableSort.kind(of: sizes, context: context) == .size, "du -h prints no header")
        #expect(order(sizes, kind: .size, direction: .ascending, context: context) == [1, 3, 0, 2],
                "512B < 4.0K < 1.2M < 3G")
        #expect(order(sizes, kind: .size, direction: .descending, context: context) == [2, 0, 3, 1])
        let du = ["1.5T", "512", "4.0K", "3G", "512B"]
        #expect(TableSort.kind(of: du, context: context) == .size)
        #expect(order(du, kind: .size, direction: .descending, context: context) == [0, 3, 2, 1, 4],
                "A bare count in a size column is bytes, and 512 is 512B")
        #expect(TableSort.kind(of: ["1.2B", "2B", "4.0K", "500M"], header: "Revenue", context: context) == .number,
                "With no size in sight a B, K or M on the digits is a count's multiplier")
    }

    // MARK: - Percentages, versions, booleans

    @Test func percentagesReadWithTheirSign() {
        let context = context()
        #expect(key("99.95%", as: .percentage, in: context) == .number(99.95))
        #expect(key("0.5%", as: .percentage, in: context) == .number(0.5))
        #expect(key("−3%", as: .percentage, in: context) == .number(-3))
        #expect(key("99.95", as: .percentage, in: context) == nil, "No sign, no percentage")
    }

    @Test func versionsComparePartByPartSoOneTenIsNewerThanOneNine() {
        let context = context()
        let keys = ["1.9", "1.10", "2.0.1"].compactMap { key($0, as: .version, in: context) }
        #expect(keys.count == 3)
        #expect(keys.sorted(by: Self.less) == [keys[0], keys[1], keys[2]], "1.9 < 1.10 < 2.0.1")
        #expect(key("v1.2.3", as: .version, in: context) == key("1.2.3", as: .version, in: context))
        #expect(key("1.2.3-rc1", as: .version, in: context) == key("1.2.3", as: .version, in: context),
                "A pre-release suffix does not change the order")
        #expect(key("1", as: .version, in: context) == nil, "One number is not a version")
        #expect(key("1.2 MB", as: .version, in: context) == nil)
        #expect(key("2026-11-26", as: .version, in: context) == nil)
    }

    private static func less(_ lhs: TableValue, _ rhs: TableValue) -> Bool {
        guard case let .text(left) = lhs, case let .text(right) = rhs else { return false }
        return left.localizedStandardCompare(right) == .orderedAscending
    }

    @Test func aColumnOfPlainDecimalsStaysNumbers() {
        let context = context()
        #expect(TableSort.kind(of: ["0.25", "0.5", "0.125"], context: context) == .number)
        #expect(order(["0.25", "0.5", "0.125"], kind: .number, direction: .ascending) == [2, 0, 1],
                "0.125 < 0.25 < 0.5, the way decimals compare")
        #expect(TableSort.kind(of: ["47.8", "47.75"], context: context) == .number)
        #expect(order(["47.8", "47.75"], kind: .number, direction: .descending) == [0, 1])
        #expect(TableSort.kind(of: ["0.5", "99.95", "0.0"], header: "err_pct", context: context) == .number,
                "A header names a percentage, not a version")
    }

    @Test func aHeaderNamesAKindByItsWholeWordsOnly() {
        let context = context()
        #expect(TableValueReaders.hintedKind(for: "Conversion rate") == nil, "Conversion is not version")
        #expect(TableValueReaders.hintedKind(for: "Disk space") == .size, "Space is not pace")
        #expect(TableValueReaders.hintedKind(for: "Token count") == .number, "Token is not ok")
        #expect(TableValueReaders.hintedKind(for: "Run time (s)") == .duration)
        #expect(TableValueReaders.hintedKind(for: "err_pct") == .percentage)
        let decimals = ["0.25", "1.9", "1.10"]
        #expect(TableSort.kind(of: decimals, header: "Conversion rate", context: context) == .number)
        #expect(TableSort.kind(of: decimals, header: "Build cost", context: context) == .number,
                "A build's cost is a decimal, not a version")
    }

    @Test func aDecimalRangeIsNotAVersion() {
        let context = context()
        #expect(key("0.25-0.5", as: .version, in: context) == nil)
        #expect(TableSort.kind(of: ["0.25-0.5", "0.5-1.0", "1.5-2.0"], context: context) != .version)
        #expect(key("1.2-beta", as: .version, in: context) == key("1.2", as: .version, in: context),
                "A pre-release tag in words still marks a version")
    }

    @Test func aColumnThatShowsItHoldsVersionsReadsPartByPart() {
        let context = context()
        #expect(TableSort.kind(of: ["1.9", "1.10", "1.2"], header: "Version", context: context) == .version)
        #expect(order(["1.9", "1.10", "1.2"], kind: .version, direction: .descending) == [1, 0, 2],
                "1.10, then 1.9, then 1.2")
        #expect(TableSort.kind(of: ["1.2.3", "1.10"], context: context) == .version,
                "One unmistakable version is half of what the column reads")
        #expect(order(["1.2.3", "1.10"], kind: .version, direction: .descending) == [1, 0])
        #expect(TableSort.kind(of: ["v1.9", "v1.10"], context: context) == .version)
        #expect(TableSort.kind(of: ["1.2.3-rc1", "1.2.3", "2.0.0"], header: "Release", context: context) == .version)
        #expect(TableSort.kind(of: ["1.2.3", "47.8", "1.25"], context: context) == .number,
                "One version in three does not make a column of decimals a version column")
    }

    @Test func booleansReadBothWaysInWordsAndMarks() {
        let context = context()
        #expect(key("✓", as: .boolean, in: context) == .number(1))
        #expect(key("✗", as: .boolean, in: context) == .number(0))
        #expect(key("yes", as: .boolean, in: context) == .number(1))
        #expect(key("NO", as: .boolean, in: context) == .number(0))
        #expect(key("On", as: .boolean, in: context) == .number(1))
        #expect(key("off", as: .boolean, in: context) == .number(0))
        #expect(key("done", as: .boolean, in: context) == nil, "A status word is a word")
        #expect(key("1", as: .boolean, in: context) == nil, "A number stays a number")
    }

    // MARK: - Dates

    @Test func isoDatesAndClockTimesReadAsInstants() {
        let context = context()
        let iso = { (cell: String) in self.key(cell, as: .date, in: context) }
        #expect(Self.instant(iso("2026-11-24")) < Self.instant(iso("2026-11-26")))
        #expect(iso("2026-11-26") == iso("2026-11-26T00:00:00Z"))
        #expect(Self.instant(iso("2026-11-26T09:00:00Z")) < Self.instant(iso("2026-11-26T10:00:00Z")))
        #expect(Self.instant(iso("2026-11-26 09:00")) < Self.instant(iso("2026-11-26 09:30")))
        #expect(Self.instant(iso("9:41")) < Self.instant(iso("10:05")))
        #expect(Self.instant(iso("09:41:07")) > Self.instant(iso("09:41")))
        #expect(Self.instant(iso("23:59")) > Self.instant(iso("0:01")))
        #expect(iso("10:05:00Z") == nil, "A time of day carries no zone")
        #expect(iso("2026-13-01") == nil, "No thirteenth month")
        #expect(iso("last Tuesday") == nil)
    }

    private static func instant(_ value: TableValue?) -> Double {
        guard case let .number(seconds)? = value else { return .nan }
        return seconds
    }

    @Test func twelveHourClocksReadAsTimesOfDay() {
        let context = context()
        let clock = { (cell: String) in Self.instant(self.key(cell, as: .date, in: context)) }
        #expect(clock("9:41 am") == clock("9:41"))
        #expect(clock("9:41 pm") == 21 * 3_600 + 41 * 60.0)
        #expect(clock("12:00 am") == 0)
        #expect(clock("12:00 pm") == 43_200)
        #expect(clock("12:30 a.m.") == 1_800)
        #expect(clock("13:00 pm").isNaN, "A 12-hour clock has no thirteenth hour")
    }

    @Test func monthNamesReadWithOrWithoutAYear() {
        let context = context()
        let date = { (cell: String) in Self.instant(self.key(cell, as: .date, in: context)) }
        #expect(date("Nov 30") == date("30 Nov 2026"), "No year is the reader's year")
        #expect(date("Dec 1, 2026") == date("1 December 2026"))
        #expect(date("Dec 1, 2025") < date("Nov 30"))
        #expect(date("Nov 31").isNaN, "November has no thirty-first")
        #expect(date("Nov").isNaN, "A month alone is a word")
        #expect(date("30/11/2026").isNaN, "A mark, not a name")
    }

    @Test func numericDatesReadInTheReadersLocaleOrder() {
        let us = context(locale: "en_US")
        let uk = context(locale: "en_GB")
        let de = context(locale: "de_DE")
        let named = Self.instant(key("Nov 30, 2026", as: .date, in: us))
        #expect(Self.instant(key("11/30/2026", as: .date, in: us)) == named)
        #expect(Self.instant(key("30/11/2026", as: .date, in: uk)) == named)
        #expect(Self.instant(key("30.11.2026", as: .date, in: de)) == named)
        #expect(key("30/11/2026", as: .date, in: us) == nil, "en_US reads the first number as the month")
        #expect(key("11/30/2026", as: .date, in: de) == nil, "de_DE reads the first number as the day")
        #expect(Self.instant(key("11/30/26", as: .date, in: us)) == named, "A two-digit year is this century")
    }

    @Test func relativesReadAgainstTheReadersClock() {
        let context = context()
        let date = { (cell: String) in Self.instant(self.key(cell, as: .date, in: context)) }
        #expect(date("today") == date("Dec 4, 2026"))
        #expect(date("yesterday") == date("Dec 3, 2026"))
        #expect(date("tomorrow") == date("Dec 5, 2026"))
        #expect(date("3 days ago") < date("yesterday"))
        #expect(date("in 2 hours") > date("today"))
        #expect(date("in 2 hours") == context.now.timeIntervalSince1970 + 7_200)
        #expect(date("last fortnight").isNaN)
    }

    @Test func aCountThatIsNotANumberIsNoDate() {
        let context = context()
        #expect(key("nan days ago", as: .date, in: context) == nil)
        #expect(key("in inf hours", as: .date, in: context) == nil)
        let cells = ["yesterday", "nan days ago", "today", "3 days ago", "nan hours ago", "tomorrow"]
        #expect(order(cells, kind: .date, direction: .descending, context: context) == [5, 2, 0, 3, 1, 4],
                "Newest first, the unreadable ones after")
    }

    @Test func isoDatesWithoutAZoneReadInTheReadersZone() throws {
        let pacific = context(timeZone: "America/Los_Angeles")
        let date = { (cell: String) in Self.instant(self.key(cell, as: .date, in: pacific)) }
        #expect(date("2026-11-26") == date("Nov 26, 2026"), "The same midnight, written two ways")
        #expect(date("2026-11-26 05:00") > date("Nov 26, 2026"), "Five in the morning is after midnight")
        let utc = try #require(ISO8601DateFormatter().date(from: "2026-11-26T00:00:00Z"))
        #expect(date("2026-11-26T00:00:00Z") == utc.timeIntervalSince1970, "A zone says where it is")
        #expect(date("2026-02-31").isNaN, "February has no thirty-first")
        #expect(date("10 11 12").isNaN, "Three numbers with spaces are not a date")
    }

    // MARK: - Text

    @Test func textSortsByLocalizedStandardCompare() {
        #expect(order(["b", "A", "a10", "a2"], kind: .text, direction: .ascending) == [1, 3, 2, 0],
                "A case-insensitive, number-aware order")
        #expect(order(["b", "A", "a10", "a2"], kind: .text, direction: .descending) == [0, 2, 3, 1])
    }

    // MARK: - Reading a column

    @Test func aColumnIsTheReaderThatReadsItsMajority() {
        let context = context()
        #expect(TableSort.kind(of: ["12", "1,702 ms", "—", ""], context: context) == .number)
        #expect(TableSort.kind(of: ["2026-11-24", "2026-11-26", ""], context: context) == .date)
        #expect(TableSort.kind(of: ["9:41", "10:05", "—"], context: context) == .date)
        #expect(TableSort.kind(of: ["1.2 MB", "512 KB", "3.4 GiB"], context: context) == .size, "A size, not 1.2")
        #expect(TableSort.kind(of: ["4:59", "1:02:03", "45 s"], context: context) == .duration)
        #expect(TableSort.kind(of: ["99.95%", "0.5%"], context: context) == .percentage)
        #expect(TableSort.kind(of: ["1.9", "1.10"], header: "Version", context: context) == .version,
                "A version column reads part by part")
        #expect(TableSort.kind(of: ["1.9", "1.10"], context: context) == .number,
                "With nothing saying it holds versions, 1.10 is the number 1.1")
        #expect(TableSort.kind(of: ["✓", "✗", "✓"], context: context) == .boolean)
        #expect(TableSort.kind(of: ["alpha", "beta"], context: context) == .text)
    }

    @Test func oneUnreadableCellInFiveDoesNotChangeTheColumn() {
        let context = context()
        #expect(TableSort.kind(of: ["12", "9", "1,702", "47.8", "failed"], context: context) == .number,
                "Four of five is the majority")
        #expect(TableSort.kind(of: ["12", "9", "failed", "n/a-ish", "alpha"], context: context) == .text,
                "Three of five is not, and a column mostly of words sorts as words")
    }

    @Test func aColumnOfShortUnrelatedValuesHasNoKind() {
        let context = context()
        // The shape a health page uses: one measure per row, each value column
        // a different mix of values, so no order means anything. The measures'
        // names are words, and sort A→Z.
        #expect(TableSort.kind(of: [
            "Start time (mean)", "Lap pace (min/mi)", "Daily steps", "Flux reading", "Start spread (SD, min)",
        ], header: "Measure", context: context) == .text)
        #expect(TableSort.kind(of: ["03:45 (Nov 30)", "4:11 (Nov 30)", "83 (Dec 1)", "53 (Dec 1)", ""],
                                header: "Latest", context: context) == nil)
        #expect(TableSort.kind(of: ["02:35", "4:59", "4,701", "47.8", "69"], header: "7 d", context: context) == nil)
        #expect(TableSort.kind(of: ["00:38", "5:59", "10,573", "47.4", "100"], header: "30 d", context: context) == nil)
        #expect(TableSort.kind(of: ["23:15–01:25", "5:30–6:30", "8,000–12,000", "45–50", "under 60"],
                                header: "Normal", context: context) == nil)
    }

    @Test func pathsModelIdsBranchesAndLabelsSortAsText() {
        let context = context()
        #expect(TableSort.kind(of: ["README.md", "src/app.ts", "src/cli/help.ts"], header: "File", context: context) == .text)
        #expect(TableSort.kind(of: ["claude-opus-4-5", "gpt-5", "gemini-2.5-pro"], header: "Model", context: context) == .text)
        #expect(TableSort.kind(of: ["main", "feature/table-sort", "fix-42"], header: "Branch", context: context) == .text)
        #expect(TableSort.kind(of: ["Build", "Run tests", "Deploy to prod"], header: "Step", context: context) == .text)
    }

    @Test func shortWordsOfOneShapeStillReadAsText() {
        let context = context()
        #expect(TableSort.kind(of: ["build", "lint", "test"], header: "tool", context: context) == .text)
        #expect(TableSort.kind(of: ["Passed", "Failed", "Passed"], header: "Result", context: context) == .text)
        let prose = ["The build failed on the simulator", "It passed once the cache was cleared"]
        #expect(TableSort.kind(of: prose, header: "Note", context: context) == .text, "A sentence is not a jumble")
        #expect(TableSort.kind(of: ["", "—"], context: context) == nil, "A column with no value reads as nothing")
    }

    @Test func aLeadingValueSortsAColumnThatOnlyLeadsWithIt() {
        let context = context()
        #expect(TableValueReaders.reader(for: .number).key(for: "83 (Dec 1)", in: context) == .number(83))
        #expect(TableSort.kind(of: ["83 (Dec 1)", "4 (Nov 30)", "1,024 (Dec 1)"], context: context) == .number)
        #expect(order(["83 (Dec 1)", "4 (Nov 30)", "1,024 (Dec 1)"], kind: .number, direction: .descending) == [2, 0, 1])
        #expect(TableSort.kind(of: ["03:45 (Nov 30)", "02:35 (Dec 1)"], context: context) == .date)
        #expect(order(["03:45 (Nov 30)", "02:35 (Dec 1)"], kind: .date, direction: .ascending) == [1, 0])
    }

    @Test func aHeaderWordSettlesACellTwoReadersRead() {
        let context = context()
        let clock = ["4:59", "5:22", "6:15"]
        #expect(TableSort.kind(of: clock, context: context) == .date, "With no word for it a clock is a time of day")
        #expect(TableSort.kind(of: clock, header: "Lap pace (min/mi)", context: context) == .duration)
        #expect(TableSort.kind(of: clock, header: "Duration", context: context) == .duration)
        #expect(TableSort.kind(of: ["9:41", "10:05"], header: "Start time", context: context) == .date)
        #expect(TableSort.kind(of: ["12", "1,702"], header: "Duration", context: context) == .number,
                "A header cannot name a reader that does not read the column")

        // The two readings order a column with hours in it differently.
        let lap = ["4:59", "1:02:03"]
        #expect(order(lap, kind: .duration, direction: .descending) == [1, 0])
        #expect(order(lap, kind: .date, direction: .descending) == [0, 1])
    }

    // MARK: - Orders

    /// The rows' own indices, which a stable sort falls back on.
    private func order(
        _ cells: [String],
        kind: TableValueKind,
        direction: TableSort.Direction,
        context: TableValueContext = TableValueContext()
    ) -> [Int] {
        TableSort(column: 0, direction: direction, kind: kind)
            .order(rowCount: cells.count, context: context) { cells[$0] }
    }

    @Test func numbersSortByValueWithBlanksLast() {
        let cells = ["10", "1,702 ms", "", "99.95%", "—", "9"]
        #expect(order(cells, kind: .number, direction: .descending) == [1, 3, 0, 5, 2, 4])
        #expect(order(cells, kind: .number, direction: .ascending) == [5, 0, 3, 1, 2, 4], "Blanks stay last either way")
    }

    @Test func cellsTheReaderCannotReadComeAfterTheOnesItCan() {
        let cells = ["10", "failed", "", "9", "—"]
        #expect(order(cells, kind: .number, direction: .descending) == [0, 3, 1, 2, 4],
                "Readable first, then the unreadable one, then the blanks")
    }

    @Test func sizesDurationsPercentagesVersionsAndBooleansOrderByValue() {
        #expect(order(["512 KB", "3.4 GiB", "48 MB"], kind: .size, direction: .descending) == [1, 2, 0])
        #expect(order(["4:59", "1:02:03", "45 s", "250 ms"], kind: .duration, direction: .descending) == [1, 0, 2, 3])
        #expect(order(["99.95%", "0%", "100%"], kind: .percentage, direction: .descending) == [2, 0, 1])
        #expect(order(["1.9", "1.10", "2.0"], kind: .version, direction: .descending) == [2, 1, 0])
        #expect(order(["✗", "✓", "✓"], kind: .boolean, direction: .descending) == [1, 2, 0], "True first")
    }

    @Test func datesAndTimesSortChronologically() {
        let context = context()
        #expect(order(["12:30", "9:05", "10:00", "9:41"], kind: .date, direction: .ascending, context: context) == [1, 3, 2, 0])
        let dates = ["Dec 1, 2026", "2025-01-02", "Nov 24", "yesterday"]
        #expect(order(dates, kind: .date, direction: .descending, context: context) == [3, 0, 2, 1],
                "Newest first, a relative date on the same timeline")
    }

    @Test func rowsThatCompareEqualKeepTheTablesOrder() {
        #expect(order(["same", "other", "same", "same"], kind: .text, direction: .ascending) == [1, 0, 2, 3])
        #expect(order(["same", "other", "same", "same"], kind: .text, direction: .descending) == [0, 2, 3, 1],
                "Ties keep their order descending too")
        #expect(order(["2", "2", "1", "2"], kind: .number, direction: .descending) == [0, 1, 3, 2])
    }

    @Test func aTableOfOneRowOrNoneSortsToItself() {
        let text = TableSort(column: 0, direction: .ascending, kind: .text)
        #expect(text.order(rowCount: 0) { _ in "" }.isEmpty)
        #expect(text.order(rowCount: 1) { _ in "x" } == [0])
    }

    // MARK: - The cycle

    @Test func aNumberHeaderStartsLargestFirstThenSmallest() {
        let first = TableSort.afterTap(nil, column: 2, kind: .number)
        #expect(first == TableSort(column: 2, direction: .descending, kind: .number))
        let second = TableSort.afterTap(first, column: 2, kind: .number)
        #expect(second == TableSort(column: 2, direction: .ascending, kind: .number))
        #expect(TableSort.afterTap(second, column: 2, kind: .number) == nil, "The third tap restores the table's order")
    }

    @Test func aTextHeaderStartsAtAToZThenFallsBack() {
        let first = TableSort.afterTap(nil, column: 0, kind: .text)
        #expect(first == TableSort(column: 0, direction: .ascending, kind: .text))
        let second = TableSort.afterTap(first, column: 0, kind: .text)
        #expect(second == TableSort(column: 0, direction: .descending, kind: .text))
        #expect(TableSort.afterTap(second, column: 0, kind: .text) == nil)
    }

    @Test func everyOtherKindStartsAtItsLargestOrNewest() {
        for kind in TableValueKind.allCases where kind != .text {
            #expect(TableSort.firstDirection(for: kind) == .descending, "\(kind) starts descending")
        }
        #expect(TableSort.firstDirection(for: .text) == .ascending)
    }

    @Test func anotherColumnsHeaderStartsItsOwnCycle() {
        let onNumbers = TableSort(column: 1, direction: .descending, kind: .number)
        #expect(TableSort.afterTap(onNumbers, column: 3, kind: .boolean)
            == TableSort(column: 3, direction: .descending, kind: .boolean))
    }

    @Test func theSortedHeaderShowsItsGlyphAndState() {
        #expect(TableSort(column: 0, direction: .ascending, kind: .text).glyph == "▲")
        #expect(TableSort(column: 0, direction: .descending, kind: .number).glyph == "▼")
        #expect(TableSort(column: 0, direction: .ascending, kind: .text).stateDescription == "Sorted ascending")
        #expect(TableSort(column: 0, direction: .descending, kind: .number).stateDescription == "Sorted descending")
    }
}
