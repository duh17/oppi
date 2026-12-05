import Testing
import UIKit
@testable import Oppi

/// Regression test: CJK/emoji table columns must align correctly.
///
/// SF Mono is monospaced for ASCII but CJK characters fall back to a
/// different system font (PingFang SC etc.) whose glyph widths are NOT
/// exact multiples of the ASCII advance width. The old character-counting
/// approach (CJK = 2 columns) produced visible misalignment.
///
/// The fix uses NSTextTab stops so the text system places cells at exact
/// pixel positions. This test verifies each column's cells share an edge
/// across all rows.
@Suite("Table Column Alignment")
@MainActor
struct TableColumnAlignmentTests {

    // MARK: - CJK alignment (the original bug)

    @Test func cjkColumnsAlignAcrossRows() throws {
        let headers: [[MarkdownInline]] = [
            [.text("")],
            [.text("我们")],
            [.text("moona3k")],
        ]
        let rows: [[[MarkdownInline]]] = [
            [[.text("编码")], [.text("缓存完成的窗口，只编码尾部")], [.text("每个 chunk 重新跑 encoder")]],
            [[.text("Prefill")], [.text("Delta prefill, 逐元素比较")], [.text("无增量 prefill")]],
            [[.text("Rollback")], [.text("Token 级 rollback")], [.text("字符串拼接 + overlap")]],
        ]

        try assertColumnsAligned(headers: headers, rows: rows)
    }

    // MARK: - Mixed CJK + ASCII in the same column

    @Test func mixedCjkAsciiColumnAligns() throws {
        let headers: [[MarkdownInline]] = [
            [.text("名称")],
            [.text("Value")],
        ]
        let rows: [[[MarkdownInline]]] = [
            [[.text("延迟")], [.text("120ms")]],
            [[.text("Latency")], [.text("95ms")]],
            [[.text("吞吐量")], [.text("1000 req/s")]],
        ]

        try assertColumnsAligned(headers: headers, rows: rows)
    }

    // MARK: - Emoji columns

    @Test func emojiColumnsAlign() throws {
        let headers: [[MarkdownInline]] = [
            [.text("Icon")],
            [.text("Name")],
        ]
        let rows: [[[MarkdownInline]]] = [
            [[.text("🔥")], [.text("Fire")]],
            [[.text("AB")], [.text("Alpha Beta")]],
            [[.text("🎉🎊")], [.text("Party")]],
        ]

        try assertColumnsAligned(headers: headers, rows: rows)
    }

    // MARK: - Pure ASCII (sanity check — should always pass)

    @Test func pureAsciiColumnsAlign() throws {
        let headers: [[MarkdownInline]] = [
            [.text("Name")],
            [.text("Score")],
            [.text("Grade")],
        ]
        let rows: [[[MarkdownInline]]] = [
            [[.text("Alice")], [.text("95")], [.text("A")]],
            [[.text("Bob")], [.text("87")], [.text("B+")]],
            [[.text("Charlie")], [.text("100")], [.text("A+")]],
        ]

        try assertColumnsAligned(headers: headers, rows: rows)
    }

    /// The rule under the header spans the table: it ended short of the right
    /// edge when its dash width was rounded up before counting the dashes. It is
    /// a hairline the block draws along the table's own width now, not a row of
    /// dashes in the drawn text, so this reads the drawn rule and the text it
    /// left behind.
    @Test(arguments: [
        ["Area", "Owner"],
        ["Run", "Images", "Avg KB", "Total MB", "p50 ms", "p95 ms"],
    ])
    func headerRuleSpansTheTable(headerTexts: [String]) throws {
        let (table, window) = Self.mount(
            headers: headerTexts.map { [.text($0)] },
            rows: [headerTexts.map { [.text("\($0) value")] }]
        )
        defer { hideTestWindow(window) }

        let text = try #require(table.debugClipTextForTesting, "The table draws as tab-stop text, not a wrapping grid")
        #expect(!text.string.contains("─"), "The rule is not a row of dashes any more")

        // The table's width: its last tab stop plus the trailing pad.
        let style = try #require(text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let lastStop = try #require(style.tabStops.last).location
        let pad = ("  " as NSString).size(withAttributes: [.font: AppFont.messageBody]).width
        let tableWidth = lastStop + ceil(pad)

        let rule = table.debugClipDividerForTesting
        #expect(!rule.isHidden, "The header draws its rule")
        let hairline = 1 / max(table.traitCollection.displayScale, 1)
        #expect(abs(rule.frame.height - hairline) < 0.001, "a hairline, got \(rule.frame.height)")
        #expect(abs(rule.frame.width - tableWidth) <= 1, "rule \(rule.frame.width) vs table \(tableWidth)")
        let headerBottom = table.debugClipHeaderBottomForTesting
        #expect(abs(rule.frame.minY - headerBottom) <= 0.5, "On the header row's bottom, \(rule.frame.minY) of \(headerBottom)")
    }

    /// A table that fits its window draws as tab-stop text, not the grid. It
    /// used to put a box-drawing `│` between columns and leave a blank, ruleless
    /// line under the header (the old dash rule's line); it now draws clean
    /// columns with the rule on the header row's bottom, as the grid does.
    @Test func aClipTableDrawsNoPipesAndItsRuleUnderTheHeader() throws {
        let (table, window) = Self.mount(
            headers: [[.text("Measure")], [.text("7 d")], [.text("Normal")], [.text("Flag")]],
            rows: [
                [[.text("Asleep (h:mm)")], [.text("6:04")], [.text("6:41–7:51")], [.text("low")]],
                [[.text("Bedtime")], [.text("00:04")], [.text("22:46–23:54")], [.text("late")]],
            ]
        )
        defer { hideTestWindow(window) }

        let drawn = try #require(table.debugClipTextForTesting, "The table fits the window, so it draws as text")
        #expect(!drawn.string.contains("│"), "No pipe runs between columns")
        let divider = table.debugClipDividerForTesting
        #expect(!divider.isHidden)
        let headerBottom = table.debugClipHeaderBottomForTesting
        #expect(headerBottom > 0)
        #expect(
            abs(divider.frame.minY - headerBottom) <= 0.5,
            "The rule sits on the header's bottom, got \(divider.frame.minY) of \(headerBottom)"
        )
    }

    /// The table in a window at a width its columns fit, so it draws as text.
    private static func mount(
        headers: [[MarkdownInline]],
        rows: [[[MarkdownInline]]]
    ) -> (table: NativeTableBlockView, window: UIWindow) {
        let table = NativeTableBlockView()
        table.apply(headers: headers, rows: rows, palette: ThemePalettes.dark)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 900, height: 400))
        window.addSubview(table)
        window.makeKeyAndVisible()
        table.frame = CGRect(x: 0, y: 0, width: 900, height: table.debugMeasuredHeightForTesting)
        table.layoutIfNeeded()
        return (table, window)
    }

    // MARK: - Numbers align on their trailing edge

    @Test(arguments: [
        ("0.35 ms", MarkdownTableColumnAlignment.CellKind.number), ("1,702 ms", .number), ("99.95%", .number),
        ("$7.76", .number), ("−3", .number), ("4x", .number), ("182 MB", .number), ("12", .number),
        ("4.1 KB", .number), ("12%", .number), ("about 2.0 ms", .number), ("~3 s", .number),
        ("—", .empty), ("n/a", .empty), ("", .empty),
        ("about half", .text), ("2026-09-14", .text), ("iOS 27.1", .text), ("3f9c2a1", .text),
        ("Tue 09:00", .text), ("2 of 5", .text),
    ])
    func cellsReadAsNumbersOnlyWhenTheyAreNumbers(text: String, kind: MarkdownTableColumnAlignment.CellKind) {
        #expect(MarkdownTableColumnAlignment.kind(of: text) == kind)
    }

    /// A column is numeric while every filled cell is a number; one word in it
    /// makes it text, and a streamed row that is replaced takes its word along.
    @Test func aColumnOfNumbersStaysNumericAsRowsStream() {
        func row(_ cells: String...) -> [[MarkdownInline]] { cells.map { [.text($0)] } }
        var detector = MarkdownTableColumnAlignment.Detector()
        let rows = [row("6 KB message", "0.03 ms", "—"), row("67 KB report", "0.35 ms", "—")]
        detector.replaceRows(keeping: 0, with: rows, columnCount: 3)
        #expect(detector.alignments == [.leading, .trailing, .leading], "A column of dashes has no number to align")

        detector.replaceRows(keeping: 2, with: rows + [row("273 KB session", "pending", "2.0 ms")], columnCount: 3)
        #expect(detector.alignments == [.leading, .leading, .trailing])

        // The device report's table: every timing, hedged or not, under dashes.
        detector.replaceRows(keeping: 2, with: rows + [row("273 KB session", "1.1 ms", "about 2.0 ms")], columnCount: 3)
        #expect(detector.alignments == [.leading, .trailing, .trailing])
    }

    /// In the tab-stop text a numeric column's values, and its header, end at
    /// the column's right edge; a text column's start at its left edge.
    @Test func numericColumnsEndOnTheirRightEdgeInClipText() throws {
        let headers: [[MarkdownInline]] = [[.text("Input")], [.text("Median")]]
        let rows: [[[MarkdownInline]]] = [
            [[.text("6 KB message")], [.text("0.03 ms")]],
            [[.text("273 KB session")], [.text("1,702.4 ms")]],
        ]
        let text = try timelineClipTableText(headers: headers, rows: rows, palette: ThemePalettes.dark)
        let frames = try cellFrames(in: text)
        let numbers = (0 ... 2).compactMap { frames[TableSelectionText.CellPosition(row: $0, column: 1)] }
        let labels = (0 ... 2).compactMap { frames[TableSelectionText.CellPosition(row: $0, column: 0)] }
        try #require(numbers.count == 3 && labels.count == 3)
        for frame in numbers.dropFirst() {
            #expect(abs(frame.maxX - numbers[0].maxX) <= 1, "Right edges \(numbers.map(\.maxX))")
        }
        #expect(numbers[1].minX > numbers[2].minX + 5, "The shorter value starts further right")
        for frame in labels.dropFirst() {
            #expect(abs(frame.minX - labels[0].minX) <= 1, "Left edges \(labels.map(\.minX))")
        }
    }

    /// The source's delimiter row outranks detection: `:---` keeps numbers at
    /// the leading edge, `---:` and `:---:` place text; columns it leaves alone
    /// are detected.
    @Test func delimiterRowAlignmentWinsAndDetectionFillsTheRest() {
        #expect(MarkdownTableColumnAlignment.resolve(
            explicit: [.left, .right, .center, nil],
            detected: [.trailing, .leading, .leading, .trailing]
        ) == [.leading, .trailing, .center, .trailing])
        #expect(MarkdownTableColumnAlignment.resolve(explicit: [], detected: [.leading, .trailing]) == [.leading, .trailing])
    }

    /// A centered column's cells center on the column's middle in the tab-stop text.
    @Test func centeredColumnsCenterInClipText() throws {
        let headers: [[MarkdownInline]] = [[.text("Name")], [.text("Status")]]
        let rows: [[[MarkdownInline]]] = [
            [[.text("build")], [.text("ok")]],
            [[.text("tests")], [.text("passed again")]],
        ]
        let table = NativeTableBlockView()
        table.frame = CGRect(x: 0, y: 0, width: 600, height: 200)
        table.apply(headers: headers, rows: rows, alignments: [nil, .center], palette: ThemePalettes.dark)
        table.layoutIfNeeded()
        let text = try #require(table.debugClipTextForTesting)
        let frames = try cellFrames(in: text)
        let short = try #require(frames[TableSelectionText.CellPosition(row: 1, column: 1)])
        let long = try #require(frames[TableSelectionText.CellPosition(row: 2, column: 1)])
        #expect(abs(short.midX - long.midX) <= 1, "Centers \(short.midX) and \(long.midX)")
        #expect(table.tableText(.markdown).contains("| --- | :---: |"), "Copy keeps the alignment")
    }

    /// The wrapping grid right-aligns the same columns, header included, and
    /// draws digits tabular so they stack by place value.
    @Test func numericColumnsAlignRightInTheGrid() throws {
        let table = NativeTableBlockView()
        table.surface = .viewer
        table.apply(
            headers: [[.text("Device")], [.text("Cold launch")]],
            rows: [[[.text("iPhone 16 Pro")], [.text("412 ms")]], [[.text("iPhone SE")], [.text("1,702 ms")]]],
            palette: ThemePalettes.dark
        )
        let layout = try #require(table.debugGridViewForTesting.layout)
        func alignment(_ row: Int, _ column: Int) -> NSTextAlignment? {
            (layout.cells[row][column].attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.alignment
        }
        #expect((0 ... 2).allSatisfy { alignment($0, 1) == .right })
        #expect((0 ... 2).allSatisfy { alignment($0, 0) != .right })
        let font = try #require(layout.cells[1][1].attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        let one = ("1" as NSString).size(withAttributes: [.font: font]).width
        let eight = ("8" as NSString).size(withAttributes: [.font: font]).width
        #expect(abs(one - eight) < 0.01, "Tabular digits: 1 is \(one), 8 is \(eight)")
    }

    // MARK: - Helpers

    /// Each cell's laid-out frame in the tab-stop text, by its cell attribute.
    private func cellFrames(in text: NSAttributedString) throws -> [TableSelectionText.CellPosition: CGRect] {
        let storage = NSTextStorage(attributedString: text)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)
        layoutManager.ensureLayout(for: container)
        var frames: [TableSelectionText.CellPosition: CGRect] = [:]
        text.enumerateAttribute(TableSelectionText.cellAttribute, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let point = (value as? NSValue)?.cgPointValue else { return }
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            frames[TableSelectionText.CellPosition(row: Int(point.y), column: Int(point.x))] =
                layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
        }
        return frames
    }

    /// Assert that each column's cells share an edge at the tab stop: their
    /// left edge in a leading column, their right edge in a trailing one, or
    /// their middle in a centered one.
    private func assertColumnsAligned(
        headers: [[MarkdownInline]],
        rows: [[[MarkdownInline]]]
    ) throws {
        let text = try timelineClipTableText(headers: headers, rows: rows, palette: ThemePalettes.dark)
        let frames = try cellFrames(in: text)
        let rowCount = 1 + rows.count
        let columnCount = headers.count
        for column in 0 ..< columnCount {
            let cells = (0 ..< rowCount).compactMap {
                frames[TableSelectionText.CellPosition(row: $0, column: column)]
            }
            // An empty cell draws no characters, so it has no frame to compare.
            try #require(!cells.isEmpty, "Column \(column) has a frame in a row")
            let tolerance: CGFloat = 1
            let lefts = cells.map(\.minX)
            let rights = cells.map(\.maxX)
            let middles = cells.map(\.midX)
            func spread(_ values: [CGFloat]) -> CGFloat { (values.max() ?? 0) - (values.min() ?? 0) }
            #expect(
                spread(lefts) <= tolerance || spread(rights) <= tolerance || spread(middles) <= tolerance,
                """
                Column \(column) cells misaligned: lefts \(lefts), rights \(rights), middles \(middles)
                """
            )
        }
    }
}
