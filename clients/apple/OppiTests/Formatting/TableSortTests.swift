import Foundation
import Testing
@testable import Oppi

/// A table's sort: how a column reads, the order it draws, and the cycle a
/// header tap walks.
@Suite("Table sort")
struct TableSortTests {
    // MARK: - Reading values

    @Test func numbersReadThroughSeparatorsSignsUnitsAndHedges() {
        #expect(TableSort.numberValue("1,702") == 1702)
        #expect(TableSort.numberValue("1,234,567") == 1_234_567)
        #expect(TableSort.numberValue("99.95%") == 99.95)
        #expect(TableSort.numberValue("$7.76") == 7.76)
        #expect(TableSort.numberValue("−3") == -3)
        #expect(TableSort.numberValue("-12") == -12)
        #expect(TableSort.numberValue("1,702 ms") == 1702)
        #expect(TableSort.numberValue("about 2.0 ms") == 2.0)
        #expect(TableSort.numberValue("4x") == 4)
        #expect(TableSort.numberValue("12,5") == 12.5, "One comma holding a decimal, not thousands")
        #expect(TableSort.numberValue("0,123") == 0.123)
        #expect(TableSort.numberValue("1.234.567") == 1_234_567)
        #expect(TableSort.numberValue("1.234,56") == 1234.56, "The later separator is the decimal point")
    }

    @Test func cellsTheTableDoesNotReadAsNumbersHaveNoValue() {
        #expect(TableSort.numberValue("") == nil)
        #expect(TableSort.numberValue("—") == nil, "A placeholder is a blank, not a zero")
        #expect(TableSort.numberValue("n/a") == nil)
        #expect(TableSort.numberValue("failed") == nil)
        #expect(TableSort.numberValue("2 requests") == nil, "A long unit reads as text")
    }

    @Test func datesAndTimesReadAsInstants() {
        #expect(TableSort.dateValue("2026-11-24")! < TableSort.dateValue("2026-11-26")!)
        #expect(TableSort.dateValue("2026-11-26")! == TableSort.dateValue("2026-11-26T00:00:00Z")!)
        #expect(TableSort.dateValue("2026-11-26T09:00:00Z")! < TableSort.dateValue("2026-11-26T10:00:00Z")!)
        #expect(TableSort.dateValue("2026-11-26 09:00")! < TableSort.dateValue("2026-11-26 09:30")!)
        #expect(TableSort.dateValue("9:41")! < TableSort.dateValue("10:05")!)
        #expect(TableSort.dateValue("09:41:07")! > TableSort.dateValue("09:41")!)
        #expect(TableSort.dateValue("23:59")! > TableSort.dateValue("0:01")!)
        #expect(TableSort.dateValue("10:05:00Z") == nil, "A time of day carries no zone")
        #expect(TableSort.dateValue("last Tuesday") == nil)
        #expect(TableSort.dateValue("2026-13-01") == nil, "No thirteenth month")
    }

    @Test func aColumnReadsAsNumbersDatesOrText() {
        #expect(TableSort.kind(of: ["12", "1,702 ms", "—", ""]) == .number)
        #expect(TableSort.kind(of: ["2026-11-24", "2026-11-26", ""]) == .date)
        #expect(TableSort.kind(of: ["9:41", "10:05", "—"]) == .date)
        #expect(TableSort.kind(of: ["12", "failed"]) == .text, "A mixed column reads as text")
        #expect(TableSort.kind(of: ["12", "2026-11-26"]) == .text)
        #expect(TableSort.kind(of: ["alpha", "beta"]) == .text)
        #expect(TableSort.kind(of: ["", "—"]) == .text, "A column with no value has no number to read")
    }

    // MARK: - Orders

    /// The rows' own indices, which a stable sort falls back on.
    private func order(_ cells: [String], kind: TableSort.Kind, direction: TableSort.Direction) -> [Int] {
        TableSort(column: 0, direction: direction, kind: kind).order(rowCount: cells.count) { cells[$0] }
    }

    @Test func numbersSortByValueWithBlanksLast() {
        let cells = ["10", "1,702 ms", "", "99.95%", "—", "9"]
        #expect(order(cells, kind: .number, direction: .descending) == [1, 3, 0, 5, 2, 4])
        #expect(order(cells, kind: .number, direction: .ascending) == [5, 0, 3, 1, 2, 4], "Blanks stay last either way")
    }

    @Test func datesAndTimesSortChronologically() {
        let times = ["12:30", "9:05", "10:00", "9:41"]
        #expect(order(times, kind: .date, direction: .ascending) == [1, 3, 2, 0])
        let dates = ["2026-11-26", "2025-01-02", "2026-11-24"]
        #expect(order(dates, kind: .date, direction: .descending) == [0, 2, 1])
    }

    @Test func textSortsByLocalizedStandardCompare() {
        let cells = ["b", "A", "a10", "a2"]
        #expect(order(cells, kind: .text, direction: .ascending) == [1, 3, 2, 0], "A case-insensitive, number-aware order")
        #expect(order(cells, kind: .text, direction: .descending) == [0, 2, 3, 1])
    }

    @Test func rowsThatCompareEqualKeepTheTablesOrder() {
        let cells = ["same", "other", "same", "same"]
        #expect(order(cells, kind: .text, direction: .ascending) == [1, 0, 2, 3])
        #expect(order(cells, kind: .text, direction: .descending) == [0, 2, 3, 1], "Ties keep their order descending too")
        let numbers = ["2", "2", "1", "2"]
        #expect(order(numbers, kind: .number, direction: .descending) == [0, 1, 3, 2])
    }

    @Test func aTableOfOneRowOrNoneSortsToItself() {
        #expect(TableSort(column: 0, direction: .ascending, kind: .text).order(rowCount: 0) { _ in "" } == [])
        #expect(TableSort(column: 0, direction: .ascending, kind: .text).order(rowCount: 1) { _ in "x" } == [0])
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

    @Test func aDateHeaderStartsNewestFirst() {
        #expect(TableSort.afterTap(nil, column: 1, kind: .date)?.direction == .descending)
    }

    @Test func anotherColumnsHeaderStartsItsOwnCycle() {
        let onNumbers = TableSort(column: 1, direction: .descending, kind: .number)
        #expect(TableSort.afterTap(onNumbers, column: 3, kind: .text) == TableSort(column: 3, direction: .ascending, kind: .text))
    }

    @Test func theSortedHeaderShowsItsGlyphAndState() {
        #expect(TableSort(column: 0, direction: .ascending, kind: .text).glyph == "▲")
        #expect(TableSort(column: 0, direction: .descending, kind: .number).glyph == "▼")
        #expect(TableSort(column: 0, direction: .ascending, kind: .text).stateDescription == "Sorted ascending")
        #expect(TableSort(column: 0, direction: .descending, kind: .number).stateDescription == "Sorted descending")
    }
}
