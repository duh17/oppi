import Testing
import UIKit
@testable import Oppi

/// A long note of charts shows each chart, or the card of one whose data
/// cannot be read, at its full height. The reader measures a chart's segment
/// while it still says "Loading chart…", often ahead of the viewport with its
/// view parked; the chart or card that replaces it later must reach the
/// reader's height ledger, or the cell keeps the loading height and squeezes
/// the card's spec over its own rows.
@MainActor
@Suite("Vega-Lite block heights in a long note", .serialized)
struct VegaLiteFallbackCardLayoutTests {
    nonisolated private static let note: String = {
        let sections = (1...10).map { index in
            """
            * Section \(index)
            Text about chart \(index), long enough to wrap onto a second line in a phone-width reader column.

            #+begin_src vega-lite
            {"title": "Chart \(index)", "data": {"url": "training/weekly.csv"}, "height": 140, "mark": {"type": "bar", "width": 8},
             "encoding": {"x": {"field": "week", "type": "temporal", "title": null, "axis": {"format": "%b %d"}},
              "y": {"field": "load", "type": "quantitative", "title": "load"},
              "color": {"field": "sport", "type": "nominal", "title": null, "scale": {"domain": ["Run", "Ride"]}},
              "tooltip": [{"field": "week", "type": "temporal", "title": "week of"}, {"field": "sport"}, {"field": "load"}]}}
            #+end_src
            """
        }
        return "#+TITLE: Training\n\n" + sections.joined(separator: "\n\n") + "\n"
    }()

    enum DataRead: String, CaseIterable, CustomTestStringConvertible {
        /// The document has no reader for the file: the card shows on the next turn.
        case unreachable
        /// The server answers later that the file is gone.
        case missing
        /// The server answers later with the file: the charts draw.
        case present

        var testDescription: String { rawValue }

        @MainActor
        var resourceAccess: MarkdownResourceAccess {
            switch self {
            case .unreachable:
                return .empty
            case .missing:
                return MarkdownResourceAccess(fetchHostFile: { _, _ in
                    try await Task.sleep(for: .milliseconds(150))
                    throw CocoaError(.fileNoSuchFile)
                })
            case .present:
                return MarkdownResourceAccess(fetchHostFile: served { _ in
                    try await Task.sleep(for: .milliseconds(150))
                    return Data("week,sport,load\n2026-06-01,Run,225\n2026-06-01,Ride,457\n2026-06-08,Run,180\n".utf8)
                })
            }
        }
    }

    @Test("every chart or card in a long note is as tall as its content", .timeLimit(.minutes(1)), arguments: DataRead.allCases)
    func blocksKeepTheirHeight(_ read: DataRead) async throws {
        let body = NativeFullScreenMarkdownBody(
            content: Self.note,
            sourceFormat: .orgMode,
            palette: ThemeID.dark.palette,
            reviewCommentSelectionRouter: nil,
            reviewCommentSourceContext: nil,
            resourceAccess: read.resourceAccess,
            sourceFilePath: "/Users/someone/notes/training.org",
            centersReadingColumn: true
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(body)
        body.frame = window.bounds
        window.makeKeyAndVisible()
        defer { hideTestWindow(window) }

        await body.debugWaitForDocumentPreparationForTesting()
        let built = await waitForMainActorCondition(timeout: .seconds(20)) {
            body.layoutIfNeeded()
            return body.debugRenderedSegmentCountForTesting > 0 && !body.debugHasDeferredReaderWorkForTesting
        }
        try #require(built, "the reader built and measured the note")
        let charts = body.debugRenderedSegmentIDsForTesting.indices.filter {
            body.debugRenderedSegmentIDsForTesting[$0].kind == .vegaLite
        }
        try #require(charts.count == 10)
        let collectionView = try #require(body.subviews.compactMap { $0 as? UICollectionView }.first)

        for item in charts {
            body.debugScrollItemIntoViewForTesting(item)
            let shown = await waitForMainActorCondition(timeout: .seconds(5)) {
                body.layoutIfNeeded()
                guard let cell = collectionView.cellForItem(at: IndexPath(item: item, section: 0)) else { return false }
                let settled = read == .present ? Self.drawnChart(in: cell) : Self.card(in: cell) != nil
                return settled && !body.debugHasDeferredReaderWorkForTesting
            }
            try #require(shown, "chart \(item) settled")
            // Let a pending remeasure land before reading the settled geometry.
            _ = await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { true }
            body.layoutIfNeeded()

            let reserved = try #require(body.debugReservedHeightForTesting(item))
            let needed = try #require(body.debugFittingHeightForTesting(item))
            #expect(abs(reserved - needed) <= 1, "chart \(item): reader holds \(reserved) pt, the block needs \(needed) pt")

            let cell = try #require(collectionView.cellForItem(at: IndexPath(item: item, section: 0)))
            guard read != .present else { continue }
            let card = try #require(Self.card(in: cell))
            let fitting = card.systemLayoutSizeFitting(
                CGSize(width: card.bounds.width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            ).height
            #expect(card.bounds.height >= fitting - 0.5, "chart \(item): card \(card.bounds.height) pt, its rows need \(fitting) pt")

            let stack = try #require(card.subviews.first as? UIStackView)
            let rows = stack.arrangedSubviews.map { $0.convert($0.bounds, to: card) }
            for (above, below) in zip(rows, rows.dropFirst()) {
                #expect(below.minY >= above.maxY - 0.5, "chart \(item): a row overlaps the one above it")
            }
            #expect((rows.last?.maxY ?? 0) <= card.bounds.height, "chart \(item): the spec is cut off")
        }
    }

    private static func drawnChart(in view: UIView) -> Bool {
        if view is NativeVegaLiteBlockView { return view.accessibilityIdentifier == "vegaLite.chart.open" }
        return view.subviews.contains { drawnChart(in: $0) }
    }

    private static func card(in view: UIView) -> VegaLiteFallbackCardView? {
        if let card = view as? VegaLiteFallbackCardView { return card }
        for subview in view.subviews {
            if let card = card(in: subview) { return card }
        }
        return nil
    }
}
