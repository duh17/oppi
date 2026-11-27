import CoreGraphics
import Testing
import UIKit
@testable import Oppi

/// A ` ```csv ` table of a message draws a card that hugs its columns, as a
/// Markdown table does, and fills the message only when they do not fit
/// (`NativeDataTableBlockView`). The table shares `week` with the message's
/// chart, which is what makes a plain csv fence a linked table.
@Suite("Data table card width")
@MainActor
struct DataTableCardWidthTests {
    private static let chart = #"""
    ```vega-lite
    {"data": {"values": [{"week": 1, "km": 42, "phase": "Base"}]}, "mark": "bar",
     "encoding": {"x": {"field": "week", "type": "ordinal"}, "y": {"field": "km", "type": "quantitative"},
                  "color": {"field": "phase", "type": "nominal"}}}
    ```
    """#

    /// A message `width` wide holding the chart and one csv fence.
    private func mount(
        csv: String, width: CGFloat
    ) throws -> (block: NativeDataTableBlockView, grid: DelimitedTableRenderView, window: UIWindow) {
        let markdown = AssistantMarkdownContentView()
        markdown.translatesAutoresizingMaskIntoConstraints = false
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 900))
        window.addSubview(markdown)
        NSLayoutConstraint.activate([
            markdown.leadingAnchor.constraint(equalTo: window.leadingAnchor),
            markdown.topAnchor.constraint(equalTo: window.topAnchor),
            markdown.widthAnchor.constraint(equalToConstant: width),
        ])
        window.makeKeyAndVisible()
        markdown.hostLayoutWidth = width
        markdown.apply(configuration: .make(
            content: [Self.chart, "```csv\n\(csv)\n```"].joined(separator: "\n\n"),
            isStreaming: false,
            themeID: .dark
        ))
        // The card's width comes from the block's own layout: one pass more.
        window.layoutIfNeeded()
        window.layoutIfNeeded()
        let block = try #require(timelineAllViews(in: markdown).compactMap { $0 as? NativeDataTableBlockView }.first)
        let grid = try #require(timelineAllViews(in: block).compactMap { $0 as? DelimitedTableRenderView }.first)
        return (block, grid, window)
    }

    /// The width the columns take: the grid lays its content out at the measured
    /// column widths, whatever card it is given.
    private func columnsWidth(of grid: DelimitedTableRenderView) throws -> CGFloat {
        let view = try #require(timelineAllViews(in: grid).compactMap { $0 as? UICollectionView }.first)
        view.layoutIfNeeded()
        return view.contentSize.width
    }

    @Test func aCardIsTheSmallerOfItsColumnsAndTheSpaceItIsGiven() {
        #expect(NativeDataTableBlockView.cardWidth(content: 360, available: 700) == 360)
        #expect(NativeDataTableBlockView.cardWidth(content: 1_800, available: 700) == 700)
        #expect(NativeDataTableBlockView.cardWidth(content: 360, available: 0) == 360, "no width measured yet")
        #expect(NativeDataTableBlockView.cardWidth(content: 0, available: 390) == 390, "a table without columns")
    }

    @Test func aNarrowTableHugsItsColumnsAtTheMessageEdge() throws {
        let csv = "week,km,phase\n1,42,Base\n2,48,Base\n3,55,Build"
        let (block, grid, window) = try mount(csv: csv, width: 700)
        defer { hideTestWindow(window) }
        let columns = try columnsWidth(of: grid)

        #expect(columns < 700, "Fixture: the columns need \(columns) of 700")
        #expect(abs(grid.bounds.width - columns) < 0.5, "card \(grid.bounds.width) for columns \(columns)")
        let frame = grid.convert(grid.bounds, to: block)
        #expect(abs(frame.minX) < 0.5, "left aligned with the message, at \(frame.minX)")
        #expect(frame.maxX < block.bounds.width - 1, "no card past its last column, at \(frame.maxX) of \(block.bounds.width)")
    }

    @Test func aWideTableFillsTheMessageAndScrolls() throws {
        let headers = [
            "week", "kilometres_run", "training_phase", "heart_rate_average", "heart_rate_maximum", "cadence_average",
            "pace_median", "pace_ninety_five", "elevation_gain", "aerobic_load", "perceived_effort", "recovery_hours",
        ]
        let row = (1 ... 4).map { index in
            ([String(index)] + (1 ..< headers.count).map { "value-\($0)" }).joined(separator: ",")
        }
        let csv = ([headers.joined(separator: ",")] + row).joined(separator: "\n")
        let (block, grid, window) = try mount(csv: csv, width: 700)
        defer { hideTestWindow(window) }
        let columns = try columnsWidth(of: grid)

        #expect(columns > 700, "Fixture: the columns need \(columns) of 700")
        #expect(abs(grid.bounds.width - 700) < 0.5, "card \(grid.bounds.width) of 700")
        let frame = grid.convert(grid.bounds, to: block)
        #expect(abs(frame.minX) < 0.5, "left aligned with the message, at \(frame.minX)")
        #expect(columns > grid.bounds.width + 1, "the columns scroll: \(columns) in \(grid.bounds.width)")
    }
}
