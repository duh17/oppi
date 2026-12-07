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

    // MARK: - Scroll position

    /// The health page's shape: one measure a row, and every value column a mix
    /// of times, counts and decimals. Kept synthetic; no real page is copied.
    private static let mixedHeaders: [[MarkdownInline]] = ["Measure", "Latest", "7 d", "30 d", "90 d", "1 yr", "Normal"]
        .map { [.text($0)] }
    private static let mixedRows: [[[MarkdownInline]]] = [
        ["Start time (mean)", "03:45 (Nov 30)", "02:35", "00:38", "00:25", "00:10", "23:15–01:25"],
        ["Lap pace (min/mi)", "4:11 (Nov 30)", "4:59", "5:59", "6:15", "5:40", "5:30–6:30"],
        ["Daily steps", "83 (Dec 1)", "4,701", "10,573", "15,093", "12,400", "8,000–12,000"],
        ["Flux reading", "53 (Dec 1)", "47.8", "47.4", "49.5", "48.1", "45–50"],
        ["Start spread (SD, min)", "", "69", "100", "70", "65", "under 60"],
    ].map { $0.map { [.text($0)] } }

    /// Eight columns of plain values, wider than a phone: long row labels, then
    /// counts and a size, so a tapped column can start off screen.
    private static let wideHeaders: [[MarkdownInline]] = [
        "Surface", "Requests served", "Calls", "7 d", "30 d", "90 d", "1 yr", "Peak memory",
    ].map { [.text($0)] }
    private static let wideRows: [[[MarkdownInline]]] = [
        ["Session hydration on a cold start of the app", "1,248,400", "120,400", "235,500", "341,000", "410,000", "520,000", "1.2 GB"],
        ["Streaming reconnect after a dropped socket", "912,000", "98,000", "105,000", "130,000", "175,000", "190,000", "820 MB"],
        ["Timeline fold of a very long message", "470,100", "50,100", "60,200", "78,000", "91,000", "104,000", "640 MB"],
        ["Table sort of a wide Markdown table", "330,000", "40,000", "42,000", "48,000", "52,000", "58,000", "480 MB"],
        ["File search over a whole workspace", "210,000", "21,000", "26,000", "30,000", "35,000", "38,000", "310 MB"],
    ].map { $0.map { [.text($0)] } }

    /// The table inside a page that scrolls vertically, as a file viewer has it,
    /// with the page scrolled down to the table.
    private static func mountInPage(
        headers: [[MarkdownInline]],
        rows: [[[MarkdownInline]]]
    ) -> (table: NativeTableBlockView, rows: UIScrollView, page: UIScrollView, window: UIWindow) {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let page = UIScrollView(frame: window.bounds)
        window.addSubview(page)
        window.makeKeyAndVisible()
        let table = NativeTableBlockView()
        table.apply(headers: headers, rows: rows, palette: ThemeRuntimeState.currentPalette())
        page.addSubview(table)
        table.frame = CGRect(x: 0, y: 800, width: 390, height: table.debugMeasuredHeightForTesting)
        page.contentSize = CGSize(width: 390, height: 2000)
        page.contentOffset.y = 700
        table.layoutIfNeeded()
        let rowsScroll = timelineAllScrollViews(in: table).first { !($0 is UITextView) }!
        rowsScroll.layoutIfNeeded()
        return (table, rowsScroll, page, window)
    }

    /// Sorting on a column that was off screen keeps the rows where they were
    /// scrolled sideways, and the page where it was.
    @Test func aSortOnAnOffScreenColumnKeepsTheSidewaysScrollAndThePage() throws {
        let (table, rows, page, window) = Self.mountInPage(headers: Self.wideHeaders, rows: Self.wideRows)
        defer { hideTestWindow(window) }
        #expect(rows.contentSize.width > rows.bounds.width + 200, "Fixture: the table scrolls sideways")

        let header = try #require(Self.headerButtons(in: table).first { $0.accessibilityIdentifier == "markdown.table.header.3" })
        #expect(header.frame.minX > rows.bounds.width, "Fixture: the 7 d column starts off screen")
        let offset = header.frame.minX - 40
        #expect(offset < rows.contentSize.width - rows.bounds.width,
                "Fixture: the table scrolls past the tapped column, offset \(offset) of \(rows.contentSize.width) in \(rows.bounds.width)")
        rows.contentOffset.x = offset

        header.sendActions(for: .touchUpInside)
        table.layoutIfNeeded()
        rows.layoutIfNeeded()

        #expect(table.sort?.column == 3)
        #expect(try #require(table.debugClipTextForTesting?.string).contains("7 d ▼"))
        #expect(abs(rows.contentOffset.x - offset) < 0.5, "Sideways scroll kept, got \(rows.contentOffset.x)")
        #expect(page.contentOffset.y == 700, "The page stays put")

        // The next tap, and the one that restores the table's order, keep it too.
        Self.headerButtons(in: table)[3].sendActions(for: .touchUpInside)
        Self.headerButtons(in: table)[3].sendActions(for: .touchUpInside)
        table.layoutIfNeeded()
        #expect(table.sort == nil)
        #expect(abs(rows.contentOffset.x - offset) < 0.5, "Sideways scroll kept, got \(rows.contentOffset.x)")
        #expect(page.contentOffset.y == 700)
    }

    /// Scrolled to the last column, a sort that narrows the rows (its glyph goes
    /// away) leaves the scroll at the new end, not past it.
    @Test func aKeptScrollStaysInsideRowsThatNarrow() throws {
        let headers: [[MarkdownInline]] = ["Measure", "Latest", "7 d", "30 d", "90 d", "1 yr", "A long last header"]
            .map { [.text($0)] }
        let rows = Self.wideRows.map { Array($0.prefix(6)) + [[.text("1")]] }
        let (table, scroll, _, window) = Self.mountInPage(headers: headers, rows: rows)
        defer { hideTestWindow(window) }

        _ = table.sortColumn(6) // largest first: the header grows by its glyph
        table.layoutIfNeeded()
        scroll.layoutIfNeeded()
        let sortedEnd = scroll.contentSize.width - scroll.bounds.width
        scroll.contentOffset.x = sortedEnd

        _ = table.sortColumn(6)
        _ = table.sortColumn(6) // the table's own order: no glyph
        table.layoutIfNeeded()
        scroll.layoutIfNeeded()

        let end = scroll.contentSize.width - scroll.bounds.width
        #expect(end < sortedEnd - 1, "Fixture: the rows narrow without the glyph")
        #expect(abs(scroll.contentOffset.x - end) < 0.5, "At the new end, got \(scroll.contentOffset.x) of \(end)")
    }

    /// A streamed table that gains a row keeps where it is scrolled sideways.
    @Test func aRowArrivingKeepsTheSidewaysScroll() {
        let (table, rows, _, window) = Self.mountInPage(headers: Self.wideHeaders, rows: Array(Self.wideRows.prefix(3)))
        defer { hideTestWindow(window) }
        rows.contentOffset.x = 120

        table.apply(headers: Self.wideHeaders, rows: Self.wideRows, palette: ThemeRuntimeState.currentPalette())
        table.layoutIfNeeded()

        #expect(abs(rows.contentOffset.x - 120) < 0.5, "Sideways scroll kept, got \(rows.contentOffset.x)")
    }

    // MARK: - No sort

    /// The health page's shape: one measure a row, and every value a different
    /// mix of times, counts and decimals. No value column has an order that
    /// would mean anything, so its header sorts nothing, shows no arrow, and
    /// takes no tap. The measures' names still sort A→Z.
    @Test func aTableOfShortUnrelatedValuesSortsNothing() throws {
        let (table, window) = Self.mount(headers: Self.mixedHeaders, rows: Self.mixedRows)
        defer { hideTestWindow(window) }

        for column in Self.mixedHeaders.indices.dropFirst() {
            #expect(!table.sortColumn(column), "Column \(column) has no order to offer")
        }
        #expect(table.sort == nil)
        let drawn = try #require(table.debugClipTextForTesting?.string)
        #expect(!drawn.contains("▲") && !drawn.contains("▼"))

        let buttons = Self.headerButtons(in: table)
        #expect(buttons.count == Self.mixedHeaders.count, "The header row is still drawn")
        #expect(buttons.dropFirst().allSatisfy { !$0.isUserInteractionEnabled })
        #expect(buttons.dropFirst().allSatisfy { !$0.isAccessibilityElement }, "VoiceOver is offered no button")
        #expect(buttons.first?.isAccessibilityElement == true, "The names sort")
    }

    // MARK: - Streaming

    /// One count and one clock: no order means anything yet.
    private static let unsettledRows: [[[MarkdownInline]]] = [
        [[.text("build")], [.text("12")]],
        [[.text("lint")], [.text("4:59")]],
    ]

    /// Four more counts settle the column as numbers.
    private static let settledRows: [[[MarkdownInline]]] = unsettledRows + [
        [[.text("test")], [.text("120")]],
        [[.text("deploy")], [.text("9")]],
        [[.text("docs")], [.text("31")]],
        [[.text("bench")], [.text("7")]],
    ]

    @Test func aFoldedTableReadsTheRowsStreamedPastTheFold() {
        let (table, window) = Self.mount(headers: Self.headers, rows: Self.unsettledRows, foldLimit: 2)
        defer { hideTestWindow(window) }
        #expect(table.columnKind(1) == nil, "Fixture: a count and a clock sort nothing")

        table.apply(headers: Self.headers, rows: Self.settledRows, palette: ThemeRuntimeState.currentPalette())
        table.layoutIfNeeded()

        #expect(table.sortColumn(1), "The rows under the fold make the column numbers")
    }

    @Test func aSortedColumnThatStopsSortingDrawsTheTablesOwnOrder() throws {
        let (table, window) = Self.mount(headers: Self.headers, rows: Self.rows)
        defer { hideTestWindow(window) }
        #expect(table.sortColumn(1))

        let clocks: [[[MarkdownInline]]] = [
            [[.text("bench")], [.text("4:59")]],
            [[.text("docs")], [.text("02:35")]],
            [[.text("deploy")], [.text("1:02:03")]],
        ]
        table.apply(headers: Self.headers, rows: Self.rows + clocks, palette: ThemeRuntimeState.currentPalette())
        table.layoutIfNeeded()

        #expect(table.columnKind(1) == nil, "Fixture: counts and clocks sort nothing")
        #expect(table.sort == nil, "A header that no longer sorts holds no sort")
        let drawn = try #require(table.debugClipTextForTesting?.string)
        #expect(!drawn.contains("▼") && !drawn.contains("▲"))
        let build = try #require(Self.position(of: "build", in: table))
        let lint = try #require(Self.position(of: "lint", in: table))
        let test = try #require(Self.position(of: "test", in: table))
        #expect(build < lint && lint < test, "The table's own order")
    }

    @Test func aWrapGridHeaderSortsOnceStreamedRowsSettleItsColumn() throws {
        let headers: [[MarkdownInline]] = [[.text("Name")], [.text("Calls")], [.text("Note")]]
        let note = "Long explanatory note that keeps going past the readable clamp so the table wraps"
        // The rows that arrive are no wider than the first two, so the grid
        // keeps its columns and only appends them.
        let rows: [[[MarkdownInline]]] = [
            ["deploy", "1702"], ["bench", "4:59"], ["a", "9"], ["b", "7"], ["c", "3"], ["d", "5"],
        ].map { $0.map { [MarkdownInline.text($0)] } + [[.text(note)]] }
        let (table, window) = Self.mount(headers: headers, rows: Array(rows.prefix(2)))
        defer { hideTestWindow(window) }
        let grid = table.debugGridViewForTesting
        #expect(try #require(grid.layout).columnWidths.count == 3, "Fixture: the table wraps into the grid")
        func callsHeader() -> UIAccessibilityElement? {
            (grid.accessibilityElements as? [UIAccessibilityElement])?
                .first { $0.accessibilityIdentifier == "markdown.table.header.1" }
        }
        #expect(callsHeader() == nil, "Fixture: a count and a clock sort nothing")

        table.apply(headers: headers, rows: rows, palette: ThemeRuntimeState.currentPalette())
        table.layoutIfNeeded()

        let header = try #require(callsHeader(), "The settled column's header is a button")
        #expect(header.accessibilityTraits.contains(.button))
        #expect(header.accessibilityActivate())
        #expect(table.sort?.column == 1)
    }

    // MARK: - The header divider

    /// The header divider is a hairline on the header row's bottom, not a
    /// text-height row of dashes, and not a blank line above the first row.
    @Test func theClipHeaderDividerIsAHairline() throws {
        let (table, window) = Self.mount(headers: Self.headers, rows: Self.rows)
        defer { hideTestWindow(window) }

        let drawn = try #require(table.debugClipTextForTesting?.string)
        #expect(!drawn.contains("─"), "The dashes are gone")

        let divider = table.debugClipDividerForTesting
        #expect(!divider.isHidden)
        let hairline = 1 / max(table.traitCollection.displayScale, 1)
        #expect(abs(divider.frame.height - hairline) < 0.001, "A hairline, got \(divider.frame.height)")
        let rows = try #require(timelineAllScrollViews(in: table).first { !($0 is UITextView) })
        #expect(abs(divider.frame.width - rows.contentSize.width) < 1, "As wide as the table")

        // It sits on the header row's bottom, with no empty row under it.
        let headerBottom = table.debugClipHeaderBottomForTesting
        #expect(headerBottom > 0)
        #expect(abs(divider.frame.minY - headerBottom) <= 0.5, "On the header row's bottom, got \(divider.frame.minY) of \(headerBottom)")
    }

    /// The wrapping grid already draws a hairline; it stays a hairline.
    @Test func theWrapGridHeaderDividerIsAHairline() throws {
        let (table, window) = Self.mount(headers: Self.gridHeaders, rows: Self.gridRows)
        defer { hideTestWindow(window) }

        let grid = table.debugGridViewForTesting
        let layout = try #require(grid.layout)
        let hairline = 1 / max(grid.traitCollection.displayScale, 1)
        #expect(abs(layout.separatorHeight - hairline) < 0.001, "A hairline, got \(layout.separatorHeight)")
        #expect(layout.separatorOrigin > 0, "Under the header row")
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
