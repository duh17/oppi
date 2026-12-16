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
        let plan = DelimitedTableViewerPlan.parsing(csv, as: .csv)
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
        let plan = DelimitedTableViewerPlan.parsing(csv, as: .csv)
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
        let plan = DelimitedTableViewerPlan.parsing(csv, as: .csv)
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

    // MARK: Large tables, filtering, and frozen first column

    @Test func large20000RowTableLoadsOffMainThreadAndVirtualizesCells() async throws {
        let csv = DelimitedTableTests.makeSyntheticCSV(rows: 20_000, columns: 20)
        let view = DelimitedTableRenderView(
            source: csv,
            format: .csv,
            palette: palette,
            configuration: .fullScreen
        )
        #expect(view.isLoading, "A 20,000-row CSV (~1.5 MB) parses off the main thread")

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        await view.waitForPendingWorkForTesting()
        view.layoutIfNeeded()
        let grid = try #require(timelineAllViews(in: view).compactMap { $0 as? UICollectionView }.first)
        grid.layoutIfNeeded()

        #expect(!view.isLoading)
        #expect(view.totalBodyRowCount == 20_000)
        #expect(view.displayedBodyRowCount == 20_000)

        let rowCount = try #require(timelineAllViews(in: view).compactMap { $0 as? UILabel }.first {
            $0.accessibilityIdentifier == "dataTable.rowCount"
        })
        #expect(rowCount.text == "20,000 rows")
        #expect(grid.visibleCells.count < 300, "20,001 × 20 (400,020 cells) must mount only visible cells (\(grid.visibleCells.count))")

        // Scroll deep into the table (around row 15,000) and verify cells render with headers.
        let deepY = grid.contentSize.height * 0.75
        grid.contentOffset = CGPoint(x: 0, y: deepY)
        grid.layoutIfNeeded()

        let labels = grid.visibleCells.compactMap(\.accessibilityLabel)
        let rowNumbers = labels.compactMap { label -> Int? in
            guard let range = label.range(of: ", row ") else { return nil }
            return Int(label[range.upperBound...].prefix { $0.isNumber })
        }
        #expect((rowNumbers.min() ?? 0) > 14_000, "Scrolled to 75%, got rows \(rowNumbers.min() ?? 0)...")
        #expect(labels.contains { $0.hasPrefix("id, row ") && $0.contains("ROW-") }, "VoiceOver reads cells with their column header")
    }

    @Test func filterBarFiltersCaseInsensitivelyWithDebounceAndShowsNOfMRows() async throws {
        let csv = DelimitedTableTests.makeSyntheticCSV(rows: 1_000, columns: 6)
        let view = DelimitedTableRenderView(
            source: csv,
            format: .csv,
            palette: palette,
            configuration: .fullScreen
        )
        view.filterDebounce = .milliseconds(20)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        await view.waitForPendingWorkForTesting()
        view.layoutIfNeeded()

        let filterField = try #require(timelineAllViews(in: view).compactMap { $0 as? UISearchTextField }.first {
            $0.accessibilityIdentifier == "dataTable.filter"
        })
        let rowCount = try #require(timelineAllViews(in: view).compactMap { $0 as? UILabel }.first {
            $0.accessibilityIdentifier == "dataTable.rowCount"
        })
        let emptyLabel = try #require(timelineAllViews(in: view).compactMap { $0 as? UILabel }.first {
            $0.accessibilityIdentifier == "dataTable.empty"
        })
        #expect(rowCount.text == "1,000 rows")
        #expect(emptyLabel.isHidden)

        // Filter case-insensitively across cells (200 of 1,000 rows are eu-west-1).
        filterField.text = "EU-WEST-1"
        filterField.sendActions(for: .editingChanged)
        await view.waitForPendingWorkForTesting()
        view.layoutIfNeeded()

        #expect(view.displayedBodyRowCount == 200)
        #expect(rowCount.text == "200 of 1,000 rows")
        #expect(emptyLabel.isHidden)

        // Filter matching nothing shows 0 of 1,000 rows and "No matching rows".
        filterField.text = "no-such-value-xyz"
        filterField.sendActions(for: .editingChanged)
        await view.waitForPendingWorkForTesting()
        view.layoutIfNeeded()

        #expect(view.displayedBodyRowCount == 0)
        #expect(rowCount.text == "0 of 1,000 rows")
        #expect(!emptyLabel.isHidden)
        #expect(emptyLabel.text == "No matching rows")

        // Clearing restores all rows immediately.
        filterField.text = ""
        filterField.sendActions(for: .editingChanged)
        await view.waitForPendingWorkForTesting()
        view.layoutIfNeeded()

        #expect(view.displayedBodyRowCount == 1_000)
        #expect(rowCount.text == "1,000 rows")
        #expect(emptyLabel.isHidden)
    }

    @Test func frozenFirstColumnStaysPinnedWhileScrollingHorizontallyAndVertically() async throws {
        let csv = DelimitedTableTests.makeSyntheticCSV(rows: 200, columns: 20)
        let view = DelimitedTableRenderView(
            source: csv,
            format: .csv,
            palette: palette,
            configuration: .fullScreen
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        await view.waitForPendingWorkForTesting()
        view.layoutIfNeeded()
        let grid = try #require(timelineAllViews(in: view).compactMap { $0 as? UICollectionView }.first)
        grid.layoutIfNeeded()

        // Scroll both horizontally and vertically.
        grid.contentOffset = CGPoint(x: 520, y: 600)
        grid.layoutIfNeeded()

        let expectedX = grid.contentOffset.x + grid.adjustedContentInset.left
        let expectedHeaderY = grid.contentOffset.y + grid.adjustedContentInset.top

        // Top-left corner (row 0, col 0) stays pinned at both x and y with top z-order.
        let corner = try #require(grid.cellForItem(at: IndexPath(item: 0, section: 0)))
        #expect(abs(corner.frame.minX - expectedX) < 0.5, "Frozen header corner minX \(corner.frame.minX) != \(expectedX)")
        #expect(abs(corner.frame.minY - expectedHeaderY) < 0.5, "Frozen header corner minY \(corner.frame.minY) != \(expectedHeaderY)")
        #expect(corner.accessibilityLabel == "id")

        // A visible body cell in column 0 stays pinned at expectedX, while later columns scroll.
        let frozenBody = try #require(grid.visibleCells.first { cell in
            guard let path = grid.indexPath(for: cell) else { return false }
            return path.item >= 20 && path.item % 20 == 0
        })
        #expect(abs(frozenBody.frame.minX - expectedX) < 0.5, "Frozen body cell minX \(frozenBody.frame.minX) != \(expectedX)")
        #expect(frozenBody.accessibilityLabel?.hasPrefix("id, row ") == true)
        #expect(frozenBody.backgroundColor != nil, "Frozen cell keeps opaque base background to prevent bleed-through")

        let scrolledHeader = try #require(grid.visibleCells.first { cell in
            guard let path = grid.indexPath(for: cell) else { return false }
            return path.item > 0 && path.item < 20
        })
        let scrolledBody = try #require(grid.visibleCells.first { cell in
            guard let path = grid.indexPath(for: cell) else { return false }
            return path.item >= 20 && path.item % 20 != 0
        })
        #expect(corner.layer.zPosition > scrolledHeader.layer.zPosition)
        #expect(scrolledHeader.layer.zPosition > frozenBody.layer.zPosition)
        #expect(frozenBody.layer.zPosition > scrolledBody.layer.zPosition)
    }

    @Test func inlineTableKeepsCompactFormWithoutFilterBarOrFrozenColumn() throws {
        let (view, _, window) = try makeGrid(rows: 5)
        defer { window.isHidden = true }

        #expect(!view.freezesFirstColumn)
        let filter = timelineAllViews(in: view).first { $0.accessibilityIdentifier == "dataTable.filter" }
        #expect(filter == nil)
    }

    @Test func inlineEmptyTableKeepsEmptyLabelVisibleInsideFittedHeight() throws {
        let plan = DelimitedTableViewerPlan.parsing("", as: .csv)
        let view = DelimitedTableRenderView(plan: plan, palette: palette)
        let fitted = view.systemLayoutSizeFitting(
            CGSize(width: 320, height: 0),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: fitted.height))
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        view.layoutIfNeeded()

        let emptyLabel = try #require(timelineAllViews(in: view).compactMap { $0 as? UILabel }.first {
            $0.accessibilityIdentifier == "dataTable.empty"
        })
        #expect(!emptyLabel.isHidden)
        #expect(emptyLabel.text == "Empty table")
        #expect(emptyLabel.frame.minY >= 0 && emptyLabel.frame.maxY <= fitted.height + 0.5,
                "Empty label \(emptyLabel.frame) clipped inside fitted height \(fitted.height)")
    }

    @Test func frozenColumnCullsHiddenColumnsAndHitTestsInZOrder() async throws {
        let csv = DelimitedTableTests.makeSyntheticCSV(rows: 100, columns: 20)
        let view = DelimitedTableRenderView(
            source: csv,
            format: .csv,
            palette: palette,
            configuration: .fullScreen
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        await view.waitForPendingWorkForTesting()
        view.layoutIfNeeded()
        let grid = try #require(timelineAllViews(in: view).compactMap { $0 as? UICollectionView }.first)
        grid.layoutIfNeeded()

        // Scroll right so several early non-zero columns sit completely behind frozen column 0.
        grid.contentOffset = CGPoint(x: 520, y: 200)
        grid.layoutIfNeeded()

        let corner = try #require(grid.cellForItem(at: IndexPath(item: 0, section: 0)))
        let frozenTrailing = corner.frame.maxX

        // Every mounted non-zero cell must extend past the frozen column's trailing edge.
        for cell in grid.visibleCells {
            guard let path = grid.indexPath(for: cell) else { continue }
            let col = path.item % 20
            if col > 0 {
                #expect(cell.frame.maxX > frozenTrailing - 0.5,
                        "Hidden column \(col) (maxX=\(cell.frame.maxX)) must be culled behind frozen edge \(frozenTrailing)")
            }
        }

        // Hit-testing on the frozen corner hits the corner cell, never a scrolled header behind it.
        let cornerPoint = CGPoint(x: corner.frame.midX, y: corner.frame.midY)
        let cornerHit = grid.hitTest(cornerPoint, with: nil)
        #expect(cornerHit?.isDescendant(of: corner) == true, "Corner hit must land on frozen corner cell")

        // Hit-testing on a frozen column-0 body cell hits that cell, never a peeking column behind it.
        let frozenBody = try #require(grid.visibleCells.first { cell in
            guard let path = grid.indexPath(for: cell) else { return false }
            return path.item >= 20 && path.item % 20 == 0
        })
        let bodyPoint = CGPoint(x: frozenBody.frame.maxX - 4, y: frozenBody.frame.midY)
        let bodyHit = grid.hitTest(bodyPoint, with: nil)
        #expect(bodyHit?.isDescendant(of: frozenBody) == true, "Frozen column body cell must win hitTest over overlapping scrolled cell")
    }

    @Test func rapidTypingCancelsSupersededFilterAndRowCountWaitsForResult() async throws {
        let csv = DelimitedTableTests.makeSyntheticCSV(rows: 500, columns: 6)
        let view = DelimitedTableRenderView(
            source: csv,
            format: .csv,
            palette: palette,
            configuration: .fullScreen
        )
        view.filterDebounce = .milliseconds(40)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        await view.waitForPendingWorkForTesting()
        let filterField = try #require(timelineAllViews(in: view).compactMap { $0 as? UISearchTextField }.first {
            $0.accessibilityIdentifier == "dataTable.filter"
        })
        let rowCount = try #require(timelineAllViews(in: view).compactMap { $0 as? UILabel }.first {
            $0.accessibilityIdentifier == "dataTable.rowCount"
        })

        // Rapidly type three queries without waiting between them.
        filterField.text = "us-west-2"
        filterField.sendActions(for: .editingChanged)
        // Before debounce finishes, label stays unfiltered (keyed on filteredRows != nil).
        #expect(rowCount.text == "500 rows")

        filterField.text = "ap-northeast-1"
        filterField.sendActions(for: .editingChanged)
        filterField.text = "ROW-00042"
        filterField.sendActions(for: .editingChanged)

        await view.waitForPendingWorkForTesting()
        view.layoutIfNeeded()

        #expect(view.displayedBodyRowCount == 1)
        #expect(rowCount.text == "1 of 500 rows")
    }

    @Test func filterAndSortComposeCleanlyAndAsyncSortCommitsOnCompletion() async throws {
        // 2,500 rows (> asyncSortRowThreshold) exercises async sort + pendingSort commit.
        let csv = DelimitedTableTests.makeSyntheticCSV(rows: 2_500, columns: 4)
        let view = DelimitedTableRenderView(
            source: csv,
            format: .csv,
            palette: palette,
            configuration: .fullScreen
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        await view.waitForPendingWorkForTesting()
        #expect(view.sort == nil)

        // Tap column 0 (id, words -> ascending first), then tap again (-> descending) before awaiting.
        #expect(view.sortColumn(0))
        #expect(view.sort == nil, "Async sort must not claim sorted before rows are reordered")
        #expect(view.sortColumn(0))
        await view.waitForPendingWorkForTesting()
        #expect(view.sort == TableSort(column: 0, direction: .descending, kind: .text))

        // Filter while sorted: order stays descending within the matching subset.
        view.setFilterQuery("eu-west-1", immediate: true)
        await view.waitForPendingWorkForTesting()
        view.layoutIfNeeded()
        #expect(view.displayedBodyRowCount == 500)

        let grid = try #require(timelineAllViews(in: view).compactMap { $0 as? UICollectionView }.first)
        grid.layoutIfNeeded()
        let firstRowCell = try #require(grid.cellForItem(at: IndexPath(item: 4, section: 0)))
        #expect(firstRowCell.accessibilityLabel == "id, row 1, ROW-02498", "Highest eu-west-1 row comes first when sorted descending")

        // Clearing filter keeps the active sort.
        view.setFilterQuery("", immediate: true)
        await view.waitForPendingWorkForTesting()
        #expect(view.displayedBodyRowCount == 2_500)
        #expect(view.sort == TableSort(column: 0, direction: .descending, kind: .text))
    }

    @Test func findClearsStaleMarksAfterFilterAndRoutesLargeTableToFilterField() async throws {
        // Small table: Find searches cells, and filtering clears stale marks and notifies session.
        let smallCSV = "id,region\n1,eu-west-1\n2,us-east-1\n3,eu-west-1\n"
        let smallView = DelimitedTableRenderView(
            source: smallCSV,
            format: .csv,
            palette: palette,
            configuration: .fullScreen
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        smallView.frame = window.bounds
        window.addSubview(smallView)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        #expect(!smallView.routesFindToFilterField)
        let session = SegmentedFindSession(body: smallView)
        session.performSearch(query: "eu-west-1", options: nil)
        let foundInitial = await waitForMainActorCondition(timeout: .seconds(5)) {
            session.resultCount == 2
        }
        #expect(foundInitial, "Find over small table should find both eu-west-1 rows (got \(session.resultCount))")

        smallView.setFilterQuery("us-east-1", immediate: true)
        await smallView.waitForPendingWorkForTesting()
        session.contentDidChange()
        session.highlightNextResult(in: .forward)
        let clearedAfterFilter = await waitForMainActorCondition(timeout: .seconds(5)) {
            session.resultCount == 0
        }
        #expect(clearedAfterFilter, "After filtering out eu-west-1, Find over the filtered rows finds 0 matches")

        // Large 20,000-row table (> findCellBudget): presentFind routes to filterField instead of OOM indexing.
        let largeCSV = DelimitedTableTests.makeSyntheticCSV(rows: 20_000, columns: 20)
        let largeView = DelimitedTableRenderView(
            source: largeCSV,
            format: .csv,
            palette: palette,
            configuration: .fullScreen
        )
        largeView.frame = window.bounds
        window.addSubview(largeView)
        await largeView.waitForPendingWorkForTesting()
        largeView.layoutIfNeeded()

        #expect(largeView.routesFindToFilterField)
        let filterField = try #require(timelineAllViews(in: largeView).compactMap { $0 as? UISearchTextField }.first {
            $0.accessibilityIdentifier == "dataTable.filter"
        })
        largeView.presentFind()
        #expect(filterField.isFirstResponder, "Find on a large table focuses the filter field")
        filterField.resignFirstResponder()
    }

    @Test func copyMenuReflectsLiveLoadingAndFilteredState() async throws {
        let csv = DelimitedTableTests.makeSyntheticCSV(rows: 3_000, columns: 6)
        let view = DelimitedTableRenderView(
            source: csv,
            format: .csv,
            palette: palette,
            configuration: .fullScreen
        )
        #expect(view.isLoading)
        let loadingActions = view.copyMenuActions(didCopy: { _ in }).compactMap { $0 as? UIAction }
        #expect(loadingActions.allSatisfy { $0.attributes.contains(.disabled) && $0.subtitle == "Loading…" })

        await view.waitForPendingWorkForTesting()
        let loadedActions = view.copyMenuActions(didCopy: { _ in }).compactMap { $0 as? UIAction }
        #expect(loadedActions.allSatisfy { !$0.attributes.contains(.disabled) && $0.subtitle == nil })

        view.setFilterQuery("eu-west-1", immediate: true)
        await view.waitForPendingWorkForTesting()
        let filteredActions = view.copyMenuActions(didCopy: { _ in }).compactMap { $0 as? UIAction }
        #expect(filteredActions.allSatisfy { $0.subtitle == "Filtered rows only" })
    }

    @Test func emptyCellsStayStaticTextAndAccessibilitySizeStacksFilterBar() throws {
        let csv = "a,b\nval,\n"
        let view = DelimitedTableRenderView(
            source: csv,
            format: .csv,
            palette: palette,
            configuration: .fullScreen
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        view.layoutIfNeeded()

        let grid = try #require(timelineAllViews(in: view).compactMap { $0 as? UICollectionView }.first)
        grid.layoutIfNeeded()
        let filledCell = try #require(grid.cellForItem(at: IndexPath(item: 2, section: 0)))
        let emptyCell = try #require(grid.cellForItem(at: IndexPath(item: 3, section: 0)))
        #expect(filledCell.accessibilityTraits.contains(.button))
        #expect(!emptyCell.accessibilityTraits.contains(.button))
        #expect(emptyCell.accessibilityTraits.contains(.staticText))

        let stack = try #require(timelineAllViews(in: view).compactMap { $0 as? UIStackView }.first)
        #expect(stack.axis == .horizontal)

        view.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        view.layoutIfNeeded()
        #expect(stack.axis == .vertical, "Accessibility text sizes stack the filter bar vertically so the search field is not crushed")
    }
}
