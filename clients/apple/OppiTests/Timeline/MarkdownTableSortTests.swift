import Testing
import UIKit
@testable import Oppi

/// Sorting a Markdown table from its header, in both ways it draws: the text
/// view with tab stops, and the wrapping grid.
@Suite("Markdown table sort")
@MainActor
struct MarkdownTableSortTests {
    // MARK: - Fixtures

    private static let headers: [[MarkdownInline]] = [[.text("tool")], [.text("calls")]]
    /// Descending by calls is build (1702), test (120), lint (9): one row moves.
    private static let rows: [[[MarkdownInline]]] = [
        [[.text("build")], [.text("1702")]],
        [[.text("lint")], [.text("9")]],
        [[.text("test")], [.text("120")]],
    ]

    /// Wide enough by its notes column that the table wraps.
    private static let gridHeaders: [[MarkdownInline]] = [[.text("Name")], [.text("Value")]]
    private static let gridRows: [[[MarkdownInline]]] = [
        [[.text("b")], [.text("Long explanatory note for row 1 that keeps going past the readable clamp so it wraps")]],
        [[.text("a")], [.text("Long explanatory note for row 2 that keeps going past the readable clamp so it wraps")]],
        [[.text("c")], [.text("Long explanatory note for row 3 that keeps going past the readable clamp so it wraps")]],
    ]

    private static func mount(
        headers: [[MarkdownInline]],
        rows: [[[MarkdownInline]]],
        foldLimit: Int? = nil
    ) -> (table: NativeTableBlockView, window: UIWindow) {
        let table = NativeTableBlockView()
        table.rowFoldLimit = foldLimit
        table.apply(headers: headers, rows: rows, palette: ThemeRuntimeState.currentPalette())
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 370, height: 900))
        window.addSubview(table)
        window.makeKeyAndVisible()
        table.frame = CGRect(x: 0, y: 0, width: 370, height: table.debugMeasuredHeightForTesting)
        table.layoutIfNeeded()
        return (table, window)
    }

    /// The clip-mode header buttons, in column order.
    private static func headerButtons(in table: NativeTableBlockView) -> [UIButton] {
        timelineAllViews(in: table)
            .compactMap { $0 as? UIButton }
            .filter { $0.accessibilityIdentifier?.hasPrefix("markdown.table.header.") == true }
            .sorted { ($0.accessibilityIdentifier ?? "") < ($1.accessibilityIdentifier ?? "") }
    }

    /// Where a row's text first appears in the drawn clip-mode table.
    private static func position(of text: String, in table: NativeTableBlockView) -> Int? {
        guard let drawn = table.debugClipTextForTesting?.string, let range = drawn.range(of: text) else { return nil }
        return drawn.distance(from: drawn.startIndex, to: range.lowerBound)
    }

    // MARK: - Clip mode

    @Test func theHeaderSortsItsColumnAndShowsTheGlyph() throws {
        let (table, window) = Self.mount(headers: Self.headers, rows: Self.rows)
        defer { hideTestWindow(window) }

        #expect(table.sortColumn(1))
        table.layoutIfNeeded()

        let build = try #require(Self.position(of: "build", in: table))
        let test = try #require(Self.position(of: "test", in: table))
        let lint = try #require(Self.position(of: "lint", in: table))
        #expect(build < test, "1702 first")
        #expect(test < lint, "120 before 9")

        let drawn = try #require(table.debugClipTextForTesting?.string)
        #expect(drawn.contains("calls ▼"), "The sorted header carries its glyph")
        #expect(!drawn.contains("tool ▼") && !drawn.contains("tool ▲"), "Only the sorted column shows one")
    }

    @Test func theThirdTapRestoresTheTablesOwnOrder() throws {
        let (table, window) = Self.mount(headers: Self.headers, rows: Self.rows)
        defer { hideTestWindow(window) }

        _ = table.sortColumn(1) // descending: 1702, 120, 9
        _ = table.sortColumn(1) // ascending: 9, 120, 1702
        let lint = try #require(Self.position(of: "lint", in: table))
        let test = try #require(Self.position(of: "test", in: table))
        #expect(lint < test, "9 first ascending")

        #expect(table.sortColumn(1))
        #expect(table.sort == nil)
        let build = try #require(Self.position(of: "build", in: table))
        #expect(build < lint, "Back to the table's own order")
        let drawn = try #require(table.debugClipTextForTesting?.string)
        #expect(!drawn.contains("▼") && !drawn.contains("▲"))
    }

    @Test func eachClipHeaderIsAButtonWithItsColumnAndState() throws {
        let (table, window) = Self.mount(headers: Self.headers, rows: Self.rows)
        defer { hideTestWindow(window) }

        let buttons = Self.headerButtons(in: table)
        #expect(buttons.count == 2)
        let calls = try #require(buttons.last)
        #expect(calls.accessibilityIdentifier == "markdown.table.header.1")
        #expect(calls.accessibilityLabel == "calls")
        #expect(calls.accessibilityValue == nil)
        #expect(buttons.first?.accessibilityLabel == "tool")

        // A VoiceOver activation runs the same action a tap does.
        #expect(calls.accessibilityActivate())
        table.layoutIfNeeded()
        #expect(table.sort == TableSort(column: 1, direction: .descending, kind: .number))
        let sorted = try #require(Self.headerButtons(in: table).last)
        #expect(sorted.accessibilityValue == "Sorted descending")

        sorted.sendActions(for: .touchUpInside)
        #expect(table.sort?.direction == .ascending)
    }

    @Test func aFoldedTableSortsEveryRowAndShowsTheFirstOfThem() throws {
        let (table, window) = Self.mount(headers: Self.headers, rows: Self.rows, foldLimit: 2)
        defer { hideTestWindow(window) }

        _ = table.sortColumn(1) // descending over all three rows
        table.layoutIfNeeded()

        let drawn = try #require(table.debugClipTextForTesting?.string)
        #expect(drawn.contains("build") && drawn.contains("test"))
        #expect(!drawn.contains("lint"), "The folded table shows the first rows of the sorted set")
        let more = try #require(timelineAllViews(in: table).compactMap { $0 as? UIButton }.first {
            $0.accessibilityIdentifier == "markdown.table.showAll"
        })
        #expect(more.accessibilityLabel == "Show 1 more row")
    }

    @Test func anotherTableOnTheSameBlockStartsUnsorted() throws {
        let (table, window) = Self.mount(headers: Self.headers, rows: Self.rows)
        defer { hideTestWindow(window) }

        _ = table.sortColumn(1)
        #expect(table.sort != nil)
        // The timeline reuses a block view for another message's table.
        table.apply(
            headers: [[.text("host")], [.text("requests")]],
            rows: [[[.text("alpha")], [.text("3")]]],
            palette: ThemeRuntimeState.currentPalette()
        )
        table.layoutIfNeeded()

        #expect(table.sort == nil)
        let drawn = try #require(table.debugClipTextForTesting?.string)
        #expect(drawn.contains("host") && !drawn.contains("▼") && !drawn.contains("▲"))
    }

    // MARK: - Grid mode

    @Test func theWrapGridHeaderSortsAndReadsItsState() throws {
        let (table, window) = Self.mount(headers: Self.gridHeaders, rows: Self.gridRows)
        defer { hideTestWindow(window) }

        let grid = table.debugGridViewForTesting
        let layout = try #require(grid.layout)
        #expect(layout.cells.count == 4, "Fixture: the table wraps into the grid")

        // A tap on the header row names its column; one below it names none.
        let headerCell = layout.cellFrame(row: 0, column: 1)
        #expect(grid.headerColumn(at: CGPoint(x: headerCell.midX, y: headerCell.midY)) == 1)
        let bodyCell = layout.cellFrame(row: 1, column: 1)
        #expect(grid.headerColumn(at: CGPoint(x: bodyCell.midX, y: bodyCell.midY)) == nil)

        #expect(table.sortColumn(0))
        table.layoutIfNeeded()

        let drawn = try #require(grid.layout)
        #expect(drawn.cells[0][0].string == "Name ▲", "Text sorts A→Z first")
        let elements = try #require(grid.accessibilityElements) as? [UIAccessibilityElement]
        let first = try #require(elements?.first)
        #expect(first.accessibilityIdentifier == "markdown.table.header.0")
        #expect(first.accessibilityLabel == "Name", "The button reads the column's name, not its glyph")
        #expect(first.accessibilityValue == "Sorted ascending")
        #expect(first.accessibilityTraits.contains(.button))
        #expect(first.accessibilityTraits.contains(.header))
        #expect(first.accessibilityActivate(), "Every header sorts for VoiceOver too")
        #expect(table.sort?.direction == .descending)
    }

    @Test func theViewerAndCopyTakeTheOrderOnScreen() throws {
        let (table, window) = Self.mount(headers: Self.headers, rows: Self.rows)
        defer { hideTestWindow(window) }

        _ = table.sortColumn(1)
        let tsv = table.tableText(.tsv)
        #expect(tsv == "tool\tcalls\nbuild\t1702\ntest\t120\nlint\t9", "Copy takes the drawn order")
        #expect(table.document.rows.map { plainText(from: $0[0]) } == ["build", "test", "lint"])
        #expect(!tsv.contains("▼"), "The glyph is drawn, never copied")
    }
}
