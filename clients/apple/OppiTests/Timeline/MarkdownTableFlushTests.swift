import Testing
import UIKit
@testable import Oppi

/// A plugin page's table draws as rows on the card it sits on: no card of its own,
/// no header band, a hairline under each row, and short values on one line. The
/// chat keeps its table card.
@Suite("Flush page tables")
@MainActor
struct MarkdownTableFlushTests {
    private static let headers: [[MarkdownInline]] = [[.text("")], [.text("Studio")], [.text("Mac mini")]]
    private static let rows: [[[MarkdownInline]]] = [
        ["1-min load", "1.8 / 32 cores", "1.4 / 14 cores"],
        ["Memory pressure", "normal", "normal"],
        ["Free RAM", "147 GB of 512 GB", "30.5 GB of 64.0 GB"],
        ["Free disk", "385 GB of 1995 GB", "44.9 GB of 494 GB"],
    ].map { $0.map { [.text($0)] } }

    /// A table laid out at `width` the way a self-sizing cell does it.
    private static func mount(flush: Bool, width: CGFloat) -> NativeTableBlockView {
        let table = NativeTableBlockView()
        table.isFlush = flush
        table.apply(headers: headers, rows: rows, palette: ThemeRuntimeState.currentPalette())
        let height = table.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        table.frame = CGRect(x: 0, y: 0, width: width, height: height)
        table.layoutIfNeeded()
        return table
    }

    private static func layout(_ table: NativeTableBlockView) throws -> MarkdownTableGridLayout {
        try #require(table.debugGridViewForTesting.layout)
    }

    @Test func aPageTableDrawsItsRowsOnTheCardUnderItAcrossItsWidth() throws {
        let table = Self.mount(flush: true, width: 700)
        #expect(table.card.backgroundColor == .clear)
        #expect(table.card.layer.cornerRadius == 0)
        #expect(table.card.layer.borderWidth == 0)

        let layout = try Self.layout(table)
        #expect(layout.style.isFlush)
        // The cells start where the text around the table does, and the rows run
        // out to the card's edge.
        #expect(layout.columnOrigins.first == 0)
        #expect(layout.contentWidth == 700)

        // Drawn: no band behind the header, a hairline at the foot of a body row.
        let pixels = try Self.alphas(of: table.debugGridViewForTesting, layout: layout)
        let right = Int(layout.contentWidth) - 2
        #expect(pixels.alpha(x: right, y: Int(layout.rowOrigins[0] + layout.rowHeights[0] / 2)) == 0)
        #expect(pixels.alpha(x: right, y: Int(layout.rowOrigins[1] + layout.rowHeights[1] / 2)) == 0)
        #expect(pixels.alpha(x: right, y: Int(ceil(layout.rowOrigins[1] + layout.rowHeights[1])) - 1) > 0)
    }

    /// The fixture's width with every value on one line and `gutters` between columns.
    private static func oneLineWidth(gutters: MarkdownTableColumnLayout.Gutters) -> CGFloat {
        let natural = NativeTableBlockView.measureNaturalColumns(headers: headers, rows: rows)
        return ceil(MarkdownTableColumnLayout.gridContentWidth(columnWidths: natural.columnWidths, gutters: gutters))
    }

    /// The rows fit `width` and run out to its edge, to within a pixel: a fitted
    /// column's share is rounded down to the pixel grid.
    private static func fillsOut(_ layout: MarkdownTableGridLayout, width: CGFloat) -> Bool {
        layout.contentWidth <= width && layout.contentWidth > width - 1
    }

    private static func wrappedCells(_ layout: MarkdownTableGridLayout) -> [String] {
        layout.cells.flatMap { row in
            row.enumerated().filter { ceil($0.element.size().width) > layout.columnWidths[$0.offset] }.map(\.element.string)
        }
    }

    @Test func aPageTableTakesTighterGapsOnlyWhenThatMakesItFit() throws {
        let roomy = Self.oneLineWidth(gutters: .flush)
        #expect(Self.oneLineWidth(gutters: .flush.tight) < roomy - 4)

        // Too narrow for the roomy gaps, wide enough for the tight ones.
        let tight = try Self.layout(Self.mount(flush: true, width: roomy - 4))
        #expect(tight.style.gutters == .flush.tight)
        #expect(Self.fillsOut(tight, width: roomy - 4), "it fits, out to the edge")
        #expect(Self.wrappedCells(tight).isEmpty)
    }

    @Test func aPageTableWrapsLongerValuesBeforeItScrolls() throws {
        // Narrower than the one-line table with tight gaps: values past the chat's
        // protection wrap, and the table fits.
        let width = Self.oneLineWidth(gutters: .flush.tight) - 4
        let layout = try Self.layout(Self.mount(flush: true, width: width))
        #expect(Self.fillsOut(layout, width: width), "the rows fit, out to the edge")
        #expect(layout.style.gutters == .flush, "tight gaps that do not make it fit are not taken")
        #expect(!Self.wrappedCells(layout).isEmpty, "a value longer than the chat keeps whole wraps")
        #expect(layout.columnOrigins.first == 0)
    }

    @Test func aPageTableThatCannotFitScrollsWithEveryShortValueOnOneLineAndNoChip() throws {
        let table = Self.mount(flush: true, width: 150)
        let layout = try Self.layout(table)
        #expect(Self.wrappedCells(layout).isEmpty, "no value up to the page's protection wraps")
        #expect(layout.contentWidth > 150, "the rows scroll sideways")
        #expect(layout.style.gutters == .flush, "with the roomy gaps")
        #expect(layout.columnOrigins.first == 0)

        // The cut column's header shows uncovered: no chip over it.
        let overlay = try #require(timelineAllViews(in: table).compactMap { $0 as? TableOverflowOverlayView }.first)
        #expect(overlay.isCueVisible, "fixture must be cut")
        let chips = timelineAllViews(in: table).compactMap { $0 as? TableMoreColumnsButton }
        #expect(!chips.isEmpty)
        #expect(chips.filter { !$0.isHidden }.isEmpty)
    }

    @Test func aTouchedCellIsDrawnOnceUnderItsClearTextView() throws {
        let table = Self.mount(flush: true, width: 700)
        let grid = table.debugGridViewForTesting
        let layout = try Self.layout(table)
        let drawn = try #require(grid.layer.sublayers?.first { $0.delegate === grid.renderer })

        grid.activateCell(row: 2, column: 1)
        let textView = try #require(grid.activeTextView)
        #expect(textView.backgroundColor == .clear)
        let mask = try #require(drawn.mask as? CAShapeLayer)
        let path = try #require(mask.path)
        let touched = layout.cellFrame(row: 2, column: 1)
        let other = layout.cellFrame(row: 1, column: 1)
        #expect(!path.contains(CGPoint(x: touched.midX, y: touched.midY), using: .evenOdd), "its drawn text is hidden")
        #expect(path.contains(CGPoint(x: other.midX, y: other.midY), using: .evenOdd), "the other cells stay drawn")
        #expect(path.contains(CGPoint(x: touched.midX, y: touched.maxY - 0.1), using: .evenOdd), "and its row's hairline")

        grid.deactivateCell()
        #expect(drawn.mask == nil)
    }

    @Test func aPageRowDrawsItsTableFlushAndTheChatKeepsItsCard() throws {
        let markdown = "| | Studio |\n|---|---|\n| Free RAM | 147 GB of 512 GB |"
        let json: JSONValue = .object(["kind": .string("markdown"), "id": .string("doc"), "markdown": .string(markdown)])
        let row = try JSONDecoder().decode(PluginScreenRow.self, from: JSONEncoder().encode(json))
        let cell = PluginScreenMarkdownCell(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        cell.configure(row, identifier: "screen.test.doc", access: .empty, themeID: .dark)
        cell.layoutIfNeeded()
        let pageTable = try #require(timelineAllViews(in: cell).compactMap { $0 as? NativeTableBlockView }.first)
        #expect(pageTable.card.backgroundColor == .clear)

        let chat = AssistantMarkdownContentView()
        chat.apply(configuration: .make(content: markdown, isStreaming: false, themeID: .dark))
        let chatTable = try #require(timelineAllViews(in: chat).compactMap { $0 as? NativeTableBlockView }.first)
        #expect(chatTable.card.backgroundColor != .clear)
        #expect(chatTable.card.layer.cornerRadius > 0)
    }

    // MARK: - Pixels

    private struct Alphas {
        let width: Int
        let bytes: [UInt8]

        func alpha(x: Int, y: Int) -> UInt8 { bytes[(y * width + x) * 4 + 3] }
    }

    /// The grid drawn through its renderer at one pixel per point, over nothing.
    private static func alphas(of grid: MarkdownTableGridView, layout: MarkdownTableGridLayout) throws -> Alphas {
        let width = Int(ceil(layout.contentWidth))
        let height = Int(ceil(layout.contentHeight))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            // UIKit's top-left origin, as the layer draws.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            grid.renderer.draw(CALayer(), in: context)
            return true
        }
        try #require(drawn)
        return Alphas(width: width, bytes: bytes)
    }
}
