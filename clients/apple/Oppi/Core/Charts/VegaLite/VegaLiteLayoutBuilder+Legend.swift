import CoreGraphics
import CoreText
import Foundation

/// The chart's legends: the plans that read the colour scales, and their
/// drawing, with the series legend as chips a finger toggles.
extension VegaLiteLayoutBuilder {
    struct LegendPlan {
        enum Kind {
            case swatches([(value: VegaLiteValue, label: String, color: CGColor)], lines: Bool)
            case gradient(colors: [CGColor], labels: [(CGFloat, String)])
            case steps(colors: [CGColor], labels: [String])
            /// A shape scale of its own field: each category's symbol.
            case symbols([(label: String, shape: String)])
        }
        var key: VegaLiteScales.Key
        var title: String?
        var orient: String
        var kind: Kind
        /// The field the legend lists.
        var field: String?
        /// A shape scale on the same field as these swatches: each draws its symbol, as
        /// Vega-Lite merges the two legends.
        var shapes: VegaLiteScales.Scale?
    }

    /// The colour legend whose chips show and hide series: the first legend
    /// of categories. A chart has at most one; others stay plain legends.
    static func seriesKey(_ legends: [LegendPlan]) -> VegaLiteScales.Key? {
        legends.first { if case .swatches = $0.kind { true } else { false } }?.key
    }

    func legendPlans(_ scales: VegaLiteScales) -> [LegendPlan] {
        var plans: [LegendPlan] = []
        var seen = Set<String>()
        // Shape last, so a shape on a colour legend's field joins that legend.
        let order = { (key: VegaLiteScales.Key) in (key.channel == .shape ? 1 : 0, key.channel.rawValue, key.group) }
        for key in scales.resolved.keys.sorted(by: { order($0) < order($1) }) {
            guard VegaLiteScales.colorChannels.contains(key.channel) || key.channel == .shape,
                  let resolved = scales.resolved[key] else { continue }
            guard let primary = resolved.defs.first(where: { $0.field != nil }) ?? resolved.defs.first,
                  let legend = primary.legend else { continue }
            let title: String? = switch legend.title {
            case .hidden: nil
            case .text(let text): text
            case .automatic:
                if case .hidden = primary.title { nil } else if case .text(let text) = primary.title { text } else { primary.datum == nil ? Self.defaultTitle(primary) : nil }
            }
            let isLine = resolved.layers.allSatisfy { chart.layers[$0].mark.type == .line || chart.layers[$0].mark.type == .rule }
            func legendLabel(_ value: VegaLiteValue) -> String {
                label(value, resolved: resolved, format: legend.format, formatType: nil, labelExpr: legend.labelExpr, step: nil)
            }
            let kind: LegendPlan.Kind
            switch resolved.scale {
            case .ordinalColor(let domain, let colors):
                let shown = legend.values ?? domain
                _ = colors
                let entries = shown.compactMap { value -> (value: VegaLiteValue, label: String, color: CGColor)? in
                    resolved.scale.color(value).map { (value, legendLabel(value), $0) }
                }
                guard !entries.isEmpty else { continue }
                kind = .swatches(entries, lines: isLine)
            case .sequentialColor(let scale, let stops, _):
                let ticks = VegaLiteContinuousScale.linearTicks(scale.lowerDomain, scale.upperDomain, count: 3)
                let step = scale.tickStep(count: 3)
                let labels = ticks.map { tick -> (CGFloat, String) in
                    let t = CGFloat(scale.normalized(tick))
                    let text = legend.format.map { VegaLiteNumberFormat.format(tick, $0) } ?? VegaLiteNumberFormat.format(tick, VegaLiteNumberFormat.tickSpecifier(step: step))
                    return (t, text)
                }
                let colors = (0...8).map { VegaLiteScheme.interpolate(stops, Double($0) / 8).cgColor }
                kind = .gradient(colors: colors, labels: labels)
            case .thresholdColor(let thresholds, let colors):
                kind = .steps(colors: colors, labels: thresholds.map { legendLabel(.number($0)) })
            case .ordinalShape(let domain, let shapes) where !shapes.isEmpty:
                if let index = plans.firstIndex(where: { plan in
                    if case .swatches = plan.kind { plan.field != nil && plan.field == primary.field } else { false }
                }) {
                    plans[index].shapes = resolved.scale
                    continue
                }
                let entries = (legend.values ?? domain).compactMap { value -> (label: String, shape: String)? in
                    resolved.scale.shape(value).map { (legendLabel(value), $0) }
                }
                guard !entries.isEmpty else { continue }
                kind = .symbols(entries)
            default:
                continue
            }
            let id = "\(title ?? "")|\(key.channel.rawValue)"
            guard !seen.contains(id) else { continue }
            seen.insert(id)
            plans.append(LegendPlan(key: key, title: title, orient: legend.orient ?? "bottom", kind: kind, field: primary.field))
        }
        return plans
    }

    /// Draws `legend` from `y` and returns where it ends.
    func place(_ legend: LegendPlan, at top: CGFloat) -> CGFloat {
        var y = top
        let font = Self.font(size: smallSize)
        if let title = legend.title {
            front.append(.text(VegaLiteLayout.Text(string: title, origin: CGPoint(x: Axis.outerMargin, y: y), width: contentWidth, fontSize: smallSize, bold: true, color: theme.foregroundDim), clip: nil))
            y += smallSize * 1.4 + 2
        }
        switch legend.kind {
        case .swatches(let entries, let lines):
            // The series legend draws as chips a finger can toggle (`VegaLiteInteraction.legendChips`);
            // a hidden series keeps its chip, dimmed, with a hollow swatch.
            let isSeries = legend.key == seriesKey
            let padding = isSeries ? Self.chipPadding : 0
            let rows = Axis.wrapLegend(
                items: entries.enumerated().map { ($0.offset, $0.element.label) }, font: font, fontSize: smallSize,
                maxWidth: contentWidth - padding, itemPadding: padding
            )
            for row in rows {
                var x = Axis.outerMargin + (isSeries ? Self.chipPadding : 0)
                for item in row.items {
                    let entry = entries[item.seriesIndex]
                    let hidden = isSeries && chart.hiddenSeries.contains(entry.value)
                    let color = hidden ? entry.color.copy(alpha: entry.color.alpha * 0.35) ?? entry.color : entry.color
                    let swatch = CGRect(x: x, y: y + 1, width: Axis.swatchSize, height: Axis.swatchSize)
                    if isSeries {
                        let chip = CGRect(x: x - Self.chipPadding, y: y - 3, width: item.width + Self.chipPadding * 2, height: row.height - Axis.legendRowSpacing + 6)
                        let radius = chip.height / 2
                        front.append(.rect(chip, fill: theme.foreground.copy(alpha: hidden ? 0.03 : 0.08), stroke: nil, lineWidth: 0, corners: .init(topLeft: radius, topRight: radius, bottomRight: radius, bottomLeft: radius), clip: nil))
                        legendChips.append(VegaLiteInteraction.LegendChip(value: entry.value, label: entry.label, color: entry.color, rect: chip))
                    }
                    if let shape = legend.shapes?.shape(entry.value) {
                        let center = CGPoint(x: swatch.midX, y: swatch.midY)
                        front.append(.symbol(center, radius: swatch.width / 2.4, shape: shape, fill: hidden ? nil : color, stroke: hidden ? (color, 1.5) : nil, clip: nil))
                    } else if hidden {
                        front.append(.rect(swatch.insetBy(dx: 0.75, dy: 0.75), fill: nil, stroke: color, lineWidth: 1.5, corners: .init(topLeft: 2, topRight: 2, bottomRight: 2, bottomLeft: 2), clip: nil))
                    } else if lines {
                        front.append(.segment(CGPoint(x: swatch.minX, y: swatch.midY), CGPoint(x: swatch.maxX, y: swatch.midY), stroke: color, width: 2.5, dash: [], clip: nil))
                    } else {
                        front.append(.rect(swatch, fill: color, stroke: nil, lineWidth: 0, corners: .init(topLeft: 2, topRight: 2, bottomRight: 2, bottomLeft: 2), clip: nil))
                    }
                    front.append(.text(VegaLiteLayout.Text(string: item.text, origin: CGPoint(x: swatch.maxX + Axis.swatchTextGap, y: y), fontSize: smallSize, color: hidden ? theme.comment : theme.foreground), clip: nil))
                    x += item.width + Axis.legendItemGap + padding
                }
                // Chips stand 3 pt above and below their text; keep rows apart.
                y += row.height + (isSeries ? 4 : 0)
            }
            return y
        case .symbols(let entries):
            let rows = Axis.wrapLegend(
                items: entries.enumerated().map { ($0.offset, $0.element.label) }, font: font, fontSize: smallSize,
                maxWidth: contentWidth, itemPadding: 0
            )
            for row in rows {
                var x = Axis.outerMargin
                for item in row.items {
                    let swatch = CGRect(x: x, y: y + 1, width: Axis.swatchSize, height: Axis.swatchSize)
                    let center = CGPoint(x: swatch.midX, y: swatch.midY)
                    front.append(.symbol(center, radius: swatch.width / 2.4, shape: entries[item.seriesIndex].shape, fill: theme.foregroundDim, stroke: nil, clip: nil))
                    front.append(.text(VegaLiteLayout.Text(string: item.text, origin: CGPoint(x: swatch.maxX + Axis.swatchTextGap, y: y), fontSize: smallSize, color: theme.foreground), clip: nil))
                    x += item.width + Axis.legendItemGap
                }
                y += row.height
            }
            return y
        case .gradient(let colors, let labels):
            let bar = CGRect(x: Axis.outerMargin, y: y, width: min(contentWidth, 200), height: 10)
            front.append(.gradient(bar, colors: colors))
            y = bar.maxY + 3
            let labelFont = Self.font(size: labelSize)
            for (t, text) in labels {
                let w = MermaidTextUtils.lineWidth(text, font: labelFont)
                let x = min(max(bar.minX + t * bar.width - w / 2, bar.minX), bar.maxX - w)
                front.append(.text(VegaLiteLayout.Text(string: text, origin: CGPoint(x: x, y: y), width: w + 1, fontSize: labelSize, color: theme.foregroundDim), clip: nil))
            }
            return y + labelSize * 1.4
        case .steps(let colors, let labels):
            // A stepped legend: one block per zone, boundary labels between blocks.
            let count = CGFloat(max(colors.count, 1))
            let blockWidth = min(56, contentWidth / count)
            for (i, color) in colors.enumerated() {
                let rect = CGRect(x: Axis.outerMargin + CGFloat(i) * blockWidth, y: y, width: blockWidth - 1, height: 12)
                front.append(.rect(rect, fill: color, stroke: nil, lineWidth: 0, corners: .init(), clip: nil))
            }
            y += 15
            let labelFont = Self.font(size: labelSize)
            for (i, text) in labels.enumerated() {
                let boundary = Axis.outerMargin + CGFloat(i + 1) * blockWidth
                let w = MermaidTextUtils.lineWidth(text, font: labelFont)
                front.append(.text(VegaLiteLayout.Text(string: text, origin: CGPoint(x: boundary - w / 2, y: y), width: w + 1, align: .center, fontSize: labelSize, color: theme.foregroundDim), clip: nil))
            }
            return y + labelSize * 1.4
        }
    }
}
