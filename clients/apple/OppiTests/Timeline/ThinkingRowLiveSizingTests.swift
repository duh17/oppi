import Testing
import UIKit
@testable import Oppi

/// A live thinking row holds a fixed height while it streams, so its cell
/// reuses the height it measured while the width and text size stay put. Each
/// check feeds the same ticks to that cell and to one whose sizing cache is
/// dropped before every tick (a full measure each time); both must lay out
/// the same at every tick, including the tick the row finishes.
@MainActor
@Suite("Live thinking row sizing")
struct ThinkingRowLiveSizingTests {
    @Test("live ticks lay out as a per-tick measure does, and finishing re-measures")
    func liveTicksMatchAFullMeasureAndFinishingRemeasures() throws {
        let rig = Rig()
        defer { rig.tearDown() }

        // Empty (the bubble is hidden), first text, growth past the bubble and
        // across paragraphs (the live tail), then done.
        let empty = rig.tick(live(""), width: 360)
        #expect(empty.cached == empty.reference)

        let first = rig.tick(live(Self.text(paragraphs: 1)), width: 360)
        #expect(first.cached == first.reference)
        #expect(first.measures == 1, "the first visible tick measures")

        var liveMeasures = 0
        for paragraphs in 2...24 {
            let tick = rig.tick(live(Self.text(paragraphs: paragraphs)), width: 360)
            #expect(tick.cached == tick.reference, "tick with \(paragraphs) paragraphs")
            liveMeasures += tick.measures
        }
        #expect(liveMeasures == 0, "live ticks at one width reuse the fixed height")

        let done = rig.tick(
            ThinkingTimelineRowConfiguration(isDone: true, previewText: "Settled on the width key."),
            width: 360
        )
        #expect(done.measures == 1, "finishing re-measures")
        #expect(done.cached == done.reference)
        #expect(done.cached.height != first.cached.height, "the finished row is not the live height")
    }

    @Test("a width change re-measures the live row")
    func widthChangeRemeasures() {
        let rig = Rig()
        defer { rig.tearDown() }
        let config = live(Self.text(paragraphs: 12))
        _ = rig.tick(config, width: 360)

        for width: CGFloat in [744, 360] {
            let tick = rig.tick(config, width: width)
            #expect(tick.measures == 1, "measures at \(width) pt")
            #expect(tick.cached == tick.reference, "at \(width) pt")
            let again = rig.tick(live(Self.text(paragraphs: 13)), width: width)
            #expect(again.measures == 0, "reuses at \(width) pt")
            #expect(again.cached == again.reference, "next tick at \(width) pt")
        }
    }

    @Test("a text size change re-measures the live row")
    func textSizeChangeRemeasures() {
        let rig = Rig()
        defer { rig.tearDown() }
        let config = live(Self.text(paragraphs: 12))
        _ = rig.tick(config, width: 360)

        rig.setContentSizeCategory(.accessibilityExtraLarge)
        let tick = rig.tick(config, width: 360)
        #expect(tick.measures == 1)
        #expect(tick.cached == tick.reference)
        let again = rig.tick(live(Self.text(paragraphs: 13)), width: 360)
        #expect(again.measures == 0)
        #expect(again.cached == again.reference)
    }

    // MARK: - Fixture

    private func live(_ text: String) -> ThinkingTimelineRowConfiguration {
        ThinkingTimelineRowConfiguration(isDone: false, previewText: text)
    }

    private static func text(paragraphs: Int) -> String {
        (1...paragraphs).map { index in
            "Paragraph \(index): the cached height must follow the width and the text size it was measured at."
        }.joined(separator: "\n\n")
    }

    /// What a row shows after layout: its height and every view's frame in
    /// the cell, with scroll offsets and text.
    private struct Layout: Equatable {
        let height: CGFloat
        let frames: [CGRect]
        let contentOffsets: [CGPoint]
        let texts: [String]
    }

    @MainActor
    private final class Rig {
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 1_200, height: 1_600))
        let cached = SafeSizingCell(frame: CGRect(x: 0, y: 0, width: 360, height: 44))
        let reference = SafeSizingCell(frame: CGRect(x: 0, y: 800, width: 360, height: 44))

        init() {
            window.isHidden = false
            window.addSubview(cached)
            window.addSubview(reference)
        }

        func tearDown() {
            hideTestWindow(window)
        }

        func setContentSizeCategory(_ category: UIContentSizeCategory) {
            for cell in [cached, reference] {
                cell.traitOverrides.preferredContentSizeCategory = category
                cell.updateTraitsIfNeeded()
            }
        }

        /// One tick, as the timeline runs it: configure, size, lay out.
        func tick(
            _ configuration: ThinkingTimelineRowConfiguration,
            width: CGFloat
        ) -> (cached: Layout, reference: Layout, measures: Int) {
            let measuresBefore = ChatTimelinePerf.rowMeasureCount
            let cachedLayout = apply(configuration, to: cached, width: width)
            let measures = ChatTimelinePerf.rowMeasureCount - measuresBefore
            let referenceLayout = apply(configuration, to: reference, width: width, dropCache: true)
            return (cachedLayout, referenceLayout, measures)
        }

        private func apply(
            _ configuration: ThinkingTimelineRowConfiguration,
            to cell: SafeSizingCell,
            width: CGFloat,
            dropCache: Bool = false
        ) -> Layout {
            cell.contentConfiguration = configuration
            if dropCache { cell.invalidateStreamingHeightCache() }
            let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
            attributes.frame = CGRect(origin: cell.frame.origin, size: CGSize(width: width, height: cell.bounds.height))
            let height = cell.preferredLayoutAttributesFitting(attributes).size.height
            cell.frame = CGRect(origin: cell.frame.origin, size: CGSize(width: width, height: height))
            cell.layoutIfNeeded()

            var frames: [CGRect] = []
            var offsets: [CGPoint] = []
            var texts: [String] = []
            func visit(_ view: UIView) {
                frames.append(view.convert(view.bounds, to: cell))
                if let scroll = view as? UIScrollView { offsets.append(scroll.contentOffset) }
                if let text = view as? UITextView { texts.append(text.text ?? "") }
                view.subviews.forEach(visit)
            }
            visit(cell.contentView)
            return Layout(height: height, frames: frames, contentOffsets: offsets, texts: texts)
        }
    }
}
