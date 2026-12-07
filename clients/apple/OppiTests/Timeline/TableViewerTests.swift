import Testing
import UIKit
@testable import Oppi

@Suite("Table viewer grid")
@MainActor
struct TableViewerTests {
    private let palette = ThemeRuntimeState.currentPalette()

    // MARK: Grid viewer

    private func makeGrid(rows: Int) throws -> (view: DelimitedTableRenderView, grid: UICollectionView, window: UIWindow) {
        let csv = "alpha,beta,gamma\n" + (1 ... rows).map { "r\($0),v\($0),w\($0)" }.joined(separator: "\n")
        let plan = try #require(DelimitedTableViewerPlan.opening(path: "t.csv", text: csv))
        let view = DelimitedTableRenderView(plan: plan, palette: palette)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        view.layoutIfNeeded()
        let grid = try #require(timelineAllViews(in: view).compactMap { $0 as? UICollectionView }.first)
        grid.layoutIfNeeded()
        return (view, grid, window)
    }

    @Test func headerStaysPinnedWhileRowsScrollAndOnlyVisibleCellsExist() throws {
        let (_, grid, window) = try makeGrid(rows: 400)
        defer { window.isHidden = true }

        grid.contentOffset = CGPoint(x: 0, y: 3000)
        grid.layoutIfNeeded()

        let header = try #require(grid.cellForItem(at: IndexPath(item: 1, section: 0)))
        #expect(abs(header.frame.minY - (grid.contentOffset.y + grid.adjustedContentInset.top)) < 0.5)
        #expect(header.layer.zPosition >= 0)
        #expect(grid.visibleCells.count < 150, "A 401-row, 3-column table (1,203 cells) must mount only what is in view (\(grid.visibleCells.count))")

        // Far down the table: the rows in view are mounted, and so is the header.
        let labels = grid.visibleCells.compactMap(\.accessibilityLabel)
        let rowNumbers = labels.compactMap { label -> Int? in
            guard let range = label.range(of: ", row ") else { return nil }
            return Int(label[range.upperBound...].prefix { $0.isNumber })
        }
        #expect((rowNumbers.min() ?? 0) > 50, "Scrolled to y=3000, got rows \(rowNumbers.min() ?? 0)...")
        #expect(labels.contains("alpha"), "The header must stay mounted over the rows")
    }

    /// Under floating bars the header pins below the top inset. Rows scrolled
    /// past it must not show in the strip above it.
    @Test func rowsScrolledPastThePinnedHeaderDoNotShowAboveIt() throws {
        let (view, grid, window) = try makeGrid(rows: 400)
        defer { window.isHidden = true }
        grid.contentInset.top = 100
        grid.contentOffset = CGPoint(x: 0, y: 3000)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        grid.layoutIfNeeded()
        #expect(grid.visibleCells.contains { $0.frame.minY < grid.contentOffset.y + 90 }, "Fixture: rows sit under the inset")

        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return format
        }()).image { view.layer.render(in: $0.cgContext) }
        let data = try #require(image.cgImage?.dataProvider?.data as Data?)
        let bytesPerRow = try #require(image.cgImage?.bytesPerRow)
        let reference = data[(10 * bytesPerRow) ..< (10 * bytesPerRow + 4)]
        for y in 10 ..< 90 {
            for x in stride(from: 0, to: Int(view.bounds.width) * 4, by: 4) {
                let pixel = data[(y * bytesPerRow + x) ..< (y * bytesPerRow + x + 4)]
                if pixel != reference {
                    Issue.record("Row content shows above the pinned header at (\(x / 4), \(y))")
                    return
                }
            }
        }
    }

    /// The reader's body runs under its floating bar. A table shorter than the
    /// screen still has to start below the bar, not under the Back button.
    @Test func shortTableInTheReaderStartsBelowTheBar() throws {
        let controller = FullScreenCodeViewController(content: .document(.delimitedTable(
            text: "alpha,beta\nr1,v1\nr2,v2\n",
            filePath: "short.csv"
        )))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }
        window.layoutIfNeeded()

        let bar = try #require(timelineFirstView(ofType: UINavigationBar.self, in: window))
        let grid = try #require(timelineAllViews(in: window).compactMap { $0 as? UICollectionView }.first {
            $0.accessibilityIdentifier == "delimited-table.grid"
        })
        grid.layoutIfNeeded()
        #expect(grid.contentSize.height < grid.bounds.height, "Fixture: the rows fit without scrolling")
        let header = try #require(grid.cellForItem(at: IndexPath(item: 0, section: 0)))
        let headerTop = header.convert(header.bounds, to: window).minY
        let barBottom = bar.convert(bar.bounds, to: window).maxY
        #expect(headerTop >= barBottom - 0.5, "Header at \(headerTop) sits under the bar ending at \(barBottom)")
    }

    @Test func headerCellsAreHeadersForVoiceOverAndBodyCellsNameTheirColumnAndRow() throws {
        let (_, grid, window) = try makeGrid(rows: 5)
        defer { window.isHidden = true }

        let header = try #require(grid.cellForItem(at: IndexPath(item: 0, section: 0)))
        #expect(header.accessibilityTraits.contains(.header))
        #expect(header.accessibilityLabel == "alpha")
        let body = try #require(grid.cellForItem(at: IndexPath(item: 4, section: 0)))
        #expect(body.accessibilityLabel == "beta, row 1, v1")
    }

    @Test func viewerCopiesTheDisplayedTableAsTSVAndMarkdown() throws {
        let (view, _, window) = try makeGrid(rows: 2)
        defer { window.isHidden = true }

        #expect(view.copyText(.tsv) == "alpha\tbeta\tgamma\nr1\tv1\tw1\nr2\tv2\tw2")
        #expect(view.copyText(.markdown) == "| alpha | beta | gamma |\n| --- | --- | --- |\n| r1 | v1 | w1 |\n| r2 | v2 | w2 |")
    }

    // MARK: Sorting

    /// A table of the kind a tool report draws: a name, a count, a percentage.
    private func makeCountGrid() throws -> (view: DelimitedTableRenderView, grid: UICollectionView, window: UIWindow) {
        let csv = "tool,calls,err_pct\nbuild,1702,0.5\nlint,9,99.95\ntest,120,0.0"
        let plan = try #require(DelimitedTableViewerPlan.opening(path: "tools.csv", text: csv))
        let view = DelimitedTableRenderView(plan: plan, palette: palette)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 520, height: 400))
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        view.layoutIfNeeded()
        let grid = try #require(timelineAllViews(in: view).compactMap { $0 as? UICollectionView }.first)
        grid.layoutIfNeeded()
        return (view, grid, window)
    }

    /// Three columns, so column 0 of body `row` (from 1) sits at `row * 3`.
    private func toolCell(_ grid: UICollectionView, row: Int) throws -> UICollectionViewCell {
        try #require(grid.cellForItem(at: IndexPath(item: row * 3, section: 0)))
    }

    @Test func tappingTheCallsHeaderSortsByItLargestFirst() throws {
        let (view, grid, window) = try makeCountGrid()
        defer { window.isHidden = true }

        let header = try #require(grid.cellForItem(at: IndexPath(item: 1, section: 0)))
        #expect(header.accessibilityIdentifier == "dataTable.header.1")
        #expect(header.accessibilityTraits.contains(.button))
        #expect(header.accessibilityValue == nil)

        // The selection the collection view makes for a tap on a header cell.
        #expect(view.collectionView(grid, shouldSelectItemAt: IndexPath(item: 1, section: 0)))
        view.collectionView(grid, didSelectItemAt: IndexPath(item: 1, section: 0))
        grid.layoutIfNeeded()

        #expect(try toolCell(grid, row: 1).accessibilityLabel == "tool, row 1, build", "1702 first")
        #expect(try toolCell(grid, row: 2).accessibilityLabel == "tool, row 2, test")
        #expect(try toolCell(grid, row: 3).accessibilityLabel == "tool, row 3, lint")

        let sorted = try #require(grid.cellForItem(at: IndexPath(item: 1, section: 0)))
        #expect(sorted.accessibilityValue == "Sorted descending")
        // The header reads its column's name; the drawn text carries the glyph.
        #expect(sorted.accessibilityLabel == "calls")
        let drawn = sorted.contentView.subviews.compactMap { ($0 as? UILabel)?.text }.first
        #expect(drawn == "calls ▼", "The drawn header carries the glyph")

        // A second tap turns it around, a third restores the table's own order.
        view.collectionView(grid, didSelectItemAt: IndexPath(item: 1, section: 0))
        grid.layoutIfNeeded()
        #expect(try toolCell(grid, row: 1).accessibilityLabel == "tool, row 1, lint", "9 first ascending")
        view.collectionView(grid, didSelectItemAt: IndexPath(item: 1, section: 0))
        grid.layoutIfNeeded()
        #expect(try toolCell(grid, row: 1).accessibilityLabel == "tool, row 1, build")
        #expect((try #require(grid.cellForItem(at: IndexPath(item: 1, section: 0)))).accessibilityLabel == "calls")
        #expect((try #require(grid.cellForItem(at: IndexPath(item: 1, section: 0)))).contentView.subviews.compactMap { ($0 as? UILabel)?.text }.first == "calls")
    }

    @Test func aHeaderActivationSortsAndSaysSo() throws {
        let (view, grid, window) = try makeCountGrid()
        defer { window.isHidden = true }

        let header = try #require(grid.cellForItem(at: IndexPath(item: 2, section: 0)))
        #expect(header.accessibilityActivate(), "A VoiceOver activation runs the same action as a tap")
        grid.layoutIfNeeded()

        // 0.5, 99.95 and 0.0 are plain decimals, so they read as numbers.
        #expect(view.sort == TableSort(column: 2, direction: .descending, kind: .number))
        #expect(try toolCell(grid, row: 1).accessibilityLabel == "tool, row 1, lint", "99.95% first")
        #expect((try #require(grid.cellForItem(at: IndexPath(item: 2, section: 0)))).accessibilityValue == "Sorted descending")
    }

    @Test func aLinkedRowsHighlightFollowsItThroughASort() throws {
        let (view, grid, window) = try makeCountGrid()
        defer { window.isHidden = true }
        view.onActivateRow = { _ in }
        view.setHighlightedRows([0]) // build

        _ = view.sortColumn(1) // descending: build stays first
        _ = view.sortColumn(1) // ascending: build last
        grid.layoutIfNeeded()

        let moved = try toolCell(grid, row: 3)
        #expect(moved.accessibilityLabel == "tool, row 3, build")
        #expect(moved.accessibilityTraits.contains(.selected), "The highlight moved with its row")
        #expect(moved.accessibilityIdentifier == "dataTable.row.0.0", "The row keeps the table's own index")
        let first = try toolCell(grid, row: 1)
        #expect(!first.accessibilityTraits.contains(.selected))
    }

    @Test func copyTakesTheOrderOnScreen() throws {
        let (view, _, window) = try makeCountGrid()
        defer { window.isHidden = true }

        #expect(view.copyText(.tsv).hasPrefix("tool\tcalls\terr_pct\nbuild\t1702\t0.5"))
        _ = view.sortColumn(1)
        #expect(view.copyText(.tsv) == "tool\tcalls\terr_pct\nbuild\t1702\t0.5\ntest\t120\t0.0\nlint\t9\t99.95")
    }

    /// The header's rule is a hairline under the header cell, past its text.
    @Test func theHeaderDividerIsAHairline() throws {
        let (view, grid, window) = try makeCountGrid()
        defer { window.isHidden = true }

        let header = try #require(grid.cellForItem(at: IndexPath(item: 1, section: 0)))
        let divider = try #require(header.contentView.subviews.first { !($0 is UILabel) })
        #expect(!divider.isHidden)
        let hairline = 1 / max(view.traitCollection.displayScale, 1)
        grid.layoutIfNeeded()
        #expect(abs(divider.frame.height - hairline) < 0.001, "A hairline, got \(divider.frame.height)")
        #expect(abs(divider.frame.maxY - header.contentView.bounds.maxY) < 0.5, "Under the header cell")
    }

    /// A column of short unrelated values offers no sort: no button, no arrow,
    /// and a tap that selects nothing. The measures' names are words, and sort.
    @Test func aColumnWithNothingToSortIsNotAButton() throws {
        let csv = "measure,latest\nStart time (mean),03:45 (Nov 30)\nLap pace (min/mi),4:11 (Nov 30)\nDaily steps,83 (Dec 1)\nFlux reading,53 (Dec 1)\nStart spread (SD, min),"
        let plan = try #require(DelimitedTableViewerPlan.opening(path: "measures.csv", text: csv))
        let view = DelimitedTableRenderView(plan: plan, palette: palette)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 400))
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        view.layoutIfNeeded()
        defer { window.isHidden = true }
        let grid = try #require(timelineAllViews(in: view).compactMap { $0 as? UICollectionView }.first)
        grid.layoutIfNeeded()

        let latest = try #require(grid.cellForItem(at: IndexPath(item: 1, section: 0)))
        #expect(!latest.accessibilityTraits.contains(.button), "The values column is no button")
        #expect(latest.accessibilityIdentifier == nil)
        #expect(!view.collectionView(grid, shouldSelectItemAt: IndexPath(item: 1, section: 0)))
        #expect(!view.sortColumn(1))
        #expect(view.sort == nil)
        let measure = try #require(grid.cellForItem(at: IndexPath(item: 0, section: 0)))
        #expect(measure.accessibilityTraits.contains(.button), "The names sort A→Z")
    }
}
