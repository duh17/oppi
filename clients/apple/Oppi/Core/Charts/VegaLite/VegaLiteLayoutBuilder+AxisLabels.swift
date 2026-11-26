import CoreGraphics
import CoreText
import Foundation

/// An axis's line and labels: y labels in one column with collisions skipped,
/// x labels flat or turned, and a band axis labelled every `stride`-th
/// category with a tick on each.
extension VegaLiteLayoutBuilder {
    func xLabelBlockHeight(_ plan: AxisPlan?) -> CGFloat {
        guard let plan, plan.axis.labels else { return 0 }
        let line = labelSize * 1.4
        let angle = abs((plan.axis.labelAngle ?? defaultLabelAngle(plan)) * .pi / 180)
        guard angle > 0.01 else { return line }
        let widest = plan.labels.map { min(MermaidTextUtils.lineWidth($0, font: labelFont), 120) }.max() ?? 0
        return min(widest * sin(angle) + line * cos(angle), 140)
    }

    private func defaultLabelAngle(_ plan: AxisPlan) -> Double {
        // Vega-Lite turns discrete x labels to -90° by default; a phone reads
        // them flat, labelling every few when they would collide.
        0
    }

    func drawAxis(_ plan: AxisPlan, scales: VegaLiteScales, plot: CGRect, labelLine: CGFloat) {
        guard let resolved = scales.resolved[plan.key] else { return }
        let lineColor = Axis.axisLineColor(theme)
        if plan.axis.domain {
            switch plan.orient {
            case "left": front.append(.segment(CGPoint(x: plot.minX, y: plot.minY), CGPoint(x: plot.minX, y: plot.maxY), stroke: lineColor, width: 1, dash: [], clip: nil))
            case "right": front.append(.segment(CGPoint(x: plot.maxX, y: plot.minY), CGPoint(x: plot.maxX, y: plot.maxY), stroke: lineColor, width: 1, dash: [], clip: nil))
            case "top": front.append(.segment(CGPoint(x: plot.minX, y: plot.minY), CGPoint(x: plot.maxX, y: plot.minY), stroke: lineColor, width: 1, dash: [], clip: nil))
            default: front.append(.segment(CGPoint(x: plot.minX, y: plot.maxY), CGPoint(x: plot.maxX, y: plot.maxY), stroke: lineColor, width: 1, dash: [], clip: nil))
            }
        }
        guard plan.axis.labels, !plan.ticks.isEmpty else { return }
        let font = labelFont
        let positions = plan.ticks.map { resolved.scale.position($0) }
        if case .band(let band) = resolved.scale, plan.axis.values == nil,
           plan.key.channel == .y || abs(plan.axis.labelAngle ?? 0) < 0.01 {
            drawBandLabels(plan, band: band, positions: positions, plot: plot, labelLine: labelLine)
            return
        }
        if plan.key.channel == .y {
            // Keep labels inside the plot's span, then skip collisions from the top down.
            let indexed = positions.indices.compactMap { i -> (Int, CGFloat)? in
                guard let p = positions[i], p >= plot.minY - 1, p <= plot.maxY + 1 else { return nil }
                return (i, p)
            }.sorted { $0.1 > $1.1 }
            let shown = Axis.shownYTickIndices(positions: indexed.map(\.1), labelHeight: labelLine)
            for s in shown {
                let (i, p) = indexed[s]
                let text = ChartAxisLayout.truncateToWidth(plan.labels[i], maxWidth: contentWidth * 0.4, font: font)
                let isLeft = plan.orient != "right"
                let w = MermaidTextUtils.lineWidth(text, font: font)
                let x = isLeft ? plot.minX - Axis.yLabelGap - w : plot.maxX + Axis.yLabelGap
                front.append(.text(VegaLiteLayout.Text(string: text, origin: CGPoint(x: x, y: p - labelLine / 2 + 1), width: w + 1, align: isLeft ? .right : .left, fontSize: labelSize, color: theme.foregroundDim), clip: nil))
            }
            return
        }
        let labelY = plan.orient == "top" ? plot.minY - Axis.xLabelGap - xLabelBlockHeight(plan) : plot.maxY + Axis.xLabelGap
        let angle = (plan.axis.labelAngle ?? 0) * .pi / 180
        let indexed = positions.indices.compactMap { i -> (Int, CGFloat)? in
            guard let p = positions[i], p >= plot.minX - 1, p <= plot.maxX + 1 else { return nil }
            return (i, p)
        }
        if abs(angle) > 0.01 {
            // Turned labels: keep one per text height along the axis.
            let spacing = labelLine / max(abs(sin(angle)), 0.25)
            var lastX = -CGFloat.infinity
            for (i, p) in indexed where p - lastX >= spacing {
                lastX = p
                let text = ChartAxisLayout.truncateToWidth(plan.labels[i], maxWidth: 120, font: font)
                let w = MermaidTextUtils.lineWidth(text, font: font)
                let pivot = CGPoint(x: p, y: labelY + (plan.orient == "top" ? xLabelBlockHeight(plan) : 0))
                let origin = angle < 0 ? CGPoint(x: p - w, y: pivot.y - labelLine / 2) : CGPoint(x: p, y: pivot.y - labelLine / 2)
                front.append(.text(VegaLiteLayout.Text(string: text, origin: origin, width: w + 1, align: angle < 0 ? .right : .left, fontSize: labelSize, color: theme.foregroundDim, rotation: (pivot, angle)), clip: nil))
            }
            return
        }
        let labels = indexed.map { plan.labels[$0.0] }
        let shown = Axis.xLabelsToShow(
            labels: labels,
            widths: labels.map { MermaidTextUtils.lineWidth($0, font: font) },
            slotCenters: indexed.map(\.1),
            minGap: Axis.xLabelMinGap,
            // Keep the last label off the canvas edge: full screen has no margin around it.
            maxWidth: width - Axis.outerMargin / 2,
            font: font
        )
        for item in shown {
            front.append(.text(VegaLiteLayout.Text(string: item.text, origin: CGPoint(x: item.x, y: labelY), width: item.width + 1, align: .center, fontSize: labelSize, color: theme.foregroundDim), clip: nil))
        }
    }

    /// A band axis's labels. When they do not all fit, every `stride`-th
    /// category is labelled, counting from the first, and each category keeps a
    /// tick on the axis, so the step shows and no category vanishes unseen.
    private func drawBandLabels(_ plan: AxisPlan, band: VegaLiteBandScale, positions: [CGFloat?], plot: CGRect, labelLine: CGFloat) {
        let font = labelFont
        let isY = plan.key.channel == .y
        let maxWidth: CGFloat = isY ? contentWidth * 0.4 : 120
        let texts = plan.labels.map { ChartAxisLayout.truncateToWidth($0, maxWidth: maxWidth, font: font) }
        let widths = texts.map { MermaidTextUtils.lineWidth($0, font: font) }
        let extent = isY ? labelLine : (widths.max() ?? 0) + Axis.xLabelMinGap
        let stride = ChartAxisLayout.bandLabelStride(step: CGFloat(band.step), labelExtent: extent)
        let lineColor = Axis.axisLineColor(theme)
        for (i, position) in positions.enumerated() {
            guard let p = position else { continue }
            if stride > 1 {
                let tick: (CGPoint, CGPoint) = switch plan.orient {
                case "left": (CGPoint(x: plot.minX - 3, y: p), CGPoint(x: plot.minX, y: p))
                case "right": (CGPoint(x: plot.maxX, y: p), CGPoint(x: plot.maxX + 3, y: p))
                case "top": (CGPoint(x: p, y: plot.minY - 3), CGPoint(x: p, y: plot.minY))
                default: (CGPoint(x: p, y: plot.maxY), CGPoint(x: p, y: plot.maxY + 3))
                }
                front.append(.segment(tick.0, tick.1, stroke: lineColor, width: 1, dash: [], clip: nil))
            }
            guard i % stride == 0 else { continue }
            let w = widths[i]
            if isY {
                let isLeft = plan.orient != "right"
                let x = isLeft ? plot.minX - Axis.yLabelGap - w : plot.maxX + Axis.yLabelGap
                front.append(.text(VegaLiteLayout.Text(string: texts[i], origin: CGPoint(x: x, y: p - labelLine / 2 + 1), width: w + 1, align: isLeft ? .right : .left, fontSize: labelSize, color: theme.foregroundDim), clip: nil))
            } else {
                let labelY = plan.orient == "top" ? plot.minY - Axis.xLabelGap - xLabelBlockHeight(plan) : plot.maxY + Axis.xLabelGap
                let x = min(max(p - w / 2, 0), width - Axis.outerMargin / 2 - w)
                front.append(.text(VegaLiteLayout.Text(string: texts[i], origin: CGPoint(x: x, y: labelY), width: w + 1, align: .center, fontSize: labelSize, color: theme.foregroundDim), clip: nil))
            }
        }
    }
}
