import CoreGraphics
import CoreText
import Foundation

/// Phone-tuned axis, label, and legend layout of the Vega-Lite renderer,
/// which draws every chart (Mermaid's chart kinds translate to it):
///
/// - Labels skip rather than overlap. First/last shrink (ellipsis) to stay
///   inside the bitmap; last is dropped if they still collide.
/// - A y tick whose label would land on the one above it is dropped; the
///   floor tick displaces a colliding middle tick.
/// - Legends wrap into rows within the content width.
/// - Chrome stays quiet: dim labels, a faint grid, theme tokens only.
enum ChartAxisLayout {
    // MARK: Layout constants (8pt rhythm, pie-like outer margin)

    static let outerMargin: CGFloat = 16
    static let titleGap: CGFloat = 8
    static let axisTitleGap: CGFloat = 6
    static let yLabelGap: CGFloat = 8
    static let xLabelGap: CGFloat = 6
    static let legendGap: CGFloat = 12
    static let swatchSize: CGFloat = 10
    static let swatchTextGap: CGFloat = 6
    static let legendItemGap: CGFloat = 12
    static let legendRowSpacing: CGFloat = 6
    static let xLabelMinGap: CGFloat = 6
    static let titleMaxLines = 2
    static let axisTitleMaxLines = 2
    static let legendMaxLines = 2
    /// Plot height at the 360pt chat-bubble design width.
    private static let inlinePlotHeight: CGFloat = 168
    private static let inlineMaxWidth: CGFloat = 360

    /// Keep the inline 360pt plot ratio when the canvas is wider (fullscreen).
    /// Chat bubbles stay at 168pt; an 800pt document canvas grows with width.
    nonisolated static func plotHeight(forMaxWidth maxWidth: CGFloat) -> CGFloat {
        let width = max(maxWidth, 1)
        return max(inlinePlotHeight, inlinePlotHeight * width / inlineMaxWidth)
    }

    // MARK: Chrome colours

    nonisolated static func gridColor(_ theme: RenderTheme) -> CGColor {
        theme.foregroundDim.copy(alpha: 0.22) ?? theme.foregroundDim
    }

    nonisolated static func axisLineColor(_ theme: RenderTheme) -> CGColor {
        theme.foregroundDim.copy(alpha: 0.45) ?? theme.foregroundDim
    }

    // MARK: Band labels

    /// How many categories one band-axis label covers: 1 when a label fits in
    /// each band's `step`, else the smallest uniform stride whose labels clear each
    /// other (`labelExtent` is a label's height on y, its width plus a gap on x).
    nonisolated static func bandLabelStride(step: CGFloat, labelExtent: CGFloat) -> Int {
        guard step > 0, labelExtent > step else { return 1 }
        return Int((labelExtent / step).rounded(.up))
    }

    // MARK: Y ticks

    /// The y ticks whose labels fit one column: walk down from the top tick — the range end, which a
    /// reader looks for first — and keep a tick only when it clears the last kept label. The floor
    /// tick is kept last, displacing a middle tick rather than losing the bottom of the axis.
    /// `positions` are the ticks' y coordinates, in tick order from the floor up.
    nonisolated static func shownYTickIndices(positions: [CGFloat], labelHeight: CGFloat) -> [Int] {
        guard positions.count > 1 else { return Array(positions.indices) }
        var kept: [Int] = [positions.count - 1]
        var lastY = positions[positions.count - 1]
        for index in stride(from: positions.count - 2, through: 0, by: -1) {
            let tickY = positions[index]
            guard abs(tickY - lastY) >= labelHeight else { continue }
            kept.append(index)
            lastY = tickY
        }
        guard kept.last != 0 else { return kept.sorted() }
        let floorY = positions[0]
        if kept.count > 1, let nearest = kept.last {
            // The floor's label is the axis's bottom edge: the colliding middle tick gives way.
            if abs(floorY - positions[nearest]) < labelHeight { kept.removeLast() }
        }
        kept.append(0)
        return kept.sorted()
    }

    // MARK: X labels

    /// One visible x-axis label after skip / clamp / ellipsis.
    struct ShownXLabel: Equatable, Sendable {
        let index: Int
        let text: String
        let x: CGFloat
        let width: CGFloat
    }

    /// Greedy first-and-last x labels; skip any middle label that would overlap.
    /// First and last stay inside `[0, maxWidth]` by shifting and ellipsizing.
    /// If they still collide after shrinking, last is dropped.
    nonisolated static func xLabelsToShow(
        labels: [String],
        widths: [CGFloat],
        slotCenters: [CGFloat],
        minGap: CGFloat,
        maxWidth: CGFloat = .greatestFiniteMagnitude,
        font: CTFont? = nil
    ) -> [ShownXLabel] {
        guard !labels.isEmpty, labels.count == widths.count, labels.count == slotCenters.count else {
            return labels.indices.map { index in
                ShownXLabel(
                    index: index,
                    text: labels[index],
                    x: 0,
                    width: 0
                )
            }
        }

        let minLabelWidth = font.map { MermaidTextUtils.lineWidth("…", font: $0) } ?? 0

        func fit(_ index: Int, _ minBound: CGFloat, _ maxBound: CGFloat) -> ShownXLabel? {
            let available = maxBound - minBound
            guard available > 0.5 else { return nil }
            var text = labels[index]
            var width = min(widths[index], available)
            if let font {
                text = truncateToWidth(labels[index], maxWidth: width, font: font)
                width = min(MermaidTextUtils.lineWidth(text, font: font), available)
            }
            guard width <= available + 0.01, width > 0 || minLabelWidth == 0 else { return nil }
            var x = slotCenters[index] - width / 2
            if x < minBound { x = minBound }
            if x + width > maxBound { x = maxBound - width }
            if x < minBound - 0.01 { return nil }
            return ShownXLabel(index: index, text: text, x: x, width: width)
        }

        guard var first = fit(0, 0, maxWidth) else { return [] }
        if labels.count == 1 { return [first] }

        let lastIndex = labels.count - 1
        var last = fit(lastIndex, 0, maxWidth)
        if let lastLabel = last, first.x + first.width + minGap > lastLabel.x {
            let span = lastLabel.x + lastLabel.width - first.x - minGap
            if span >= minLabelWidth * (minLabelWidth > 0 ? 2 : 0) || span > 0 {
                let firstBudget = min(first.width, max(minLabelWidth, span / 2))
                if let shrunkFirst = fit(0, first.x, first.x + firstBudget) {
                    first = shrunkFirst
                }
                last = fit(lastIndex, first.x + first.width + minGap, maxWidth)
            } else {
                last = nil
            }
        }

        var shown: [ShownXLabel] = [first]
        let middleLimit = last.map { $0.x - minGap } ?? maxWidth
        for index in 1..<lastIndex {
            guard let candidate = fit(index, 0, maxWidth) else { continue }
            let previous = shown[shown.count - 1]
            // A label that reads the same as the one before it tells the reader
            // nothing new: leave the slot to the next, which may name another day.
            // (A noon-and-midnight axis loses its dates to its own times otherwise.)
            if candidate.text == previous.text { continue }
            if candidate.x < previous.x + previous.width + minGap { continue }
            if candidate.x + candidate.width > middleLimit { continue }
            shown.append(candidate)
        }
        if let last {
            let previous = shown[shown.count - 1]
            if last.text != previous.text, last.x + 0.01 >= previous.x + previous.width + minGap {
                shown.append(last)
            }
        }
        return shown
    }

    nonisolated static func truncateToWidth(_ text: String, maxWidth: CGFloat, font: CTFont) -> String {
        if MermaidTextUtils.lineWidth(text, font: font) <= maxWidth { return text }
        if MermaidTextUtils.lineWidth("…", font: font) > maxWidth { return "…" }
        var stem = text
        while !stem.isEmpty, MermaidTextUtils.lineWidth(stem + "…", font: font) > maxWidth {
            stem.removeLast()
        }
        return stem.isEmpty ? "…" : stem + "…"
    }

    // MARK: Legend

    struct LegendItem: Sendable {
        /// The caller's index for the entry (series, category).
        let seriesIndex: Int
        let text: String
        let width: CGFloat
    }

    struct LegendRow: Sendable {
        let items: [LegendItem]
        let height: CGFloat
    }

    /// `itemPadding` is room each item takes beyond its swatch and text (a chip's padding).
    nonisolated static func wrapLegend(
        items: [(Int, String)],
        font: CTFont,
        fontSize: CGFloat,
        maxWidth: CGFloat,
        itemPadding: CGFloat = 0
    ) -> [LegendRow] {
        var rows: [LegendRow] = []
        var current: [LegendItem] = []
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = swatchSize

        for (index, name) in items {
            let text = MermaidTextUtils.wrapTextTruncated(
                name, font: font, fontSize: fontSize, maxWidth: maxWidth, maxLines: legendMaxLines
            )
            let textSize = MermaidTextUtils.measureText(text, font: font, fontSize: fontSize)
            let width = swatchSize + swatchTextGap + textSize.width
            let item = LegendItem(seriesIndex: index, text: text, width: width)
            let extra = (current.isEmpty ? width : width + legendItemGap) + itemPadding
            if !current.isEmpty, rowWidth + extra > maxWidth {
                rows.append(LegendRow(items: current, height: rowHeight + legendRowSpacing))
                current = [item]
                rowWidth = width + itemPadding
                rowHeight = max(swatchSize, textSize.height)
            } else {
                current.append(item)
                rowWidth += extra
                rowHeight = max(rowHeight, textSize.height)
            }
        }
        if !current.isEmpty {
            rows.append(LegendRow(items: current, height: rowHeight + legendRowSpacing))
        }
        return rows
    }
}
