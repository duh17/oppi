import CoreGraphics
import Foundation

/// What a laid-out chart reads out under a finger: a row's lines, a series
/// readout's category and per-series lines, and the x positions a brush
/// reads, each formatted as its axis labels it.
extension VegaLiteLayoutBuilder {
    /// The readout for one row: the `tooltip` fields, else x and y (and with
    /// `tooltip: true`, the colour field), each formatted like its axis.
    func readoutLines(layer index: Int, row r: Int) -> [String] {
        let layer = chart.layers[index]
        guard layer.table.rows.indices.contains(r) else { return [] }
        let row = layer.table.rows[r]
        // A bin reads as its range: "40–50 km: 7" for a count, else the range over the measure.
        if layer.tooltip.isEmpty, let bin = binRange(layer: index, row: row) {
            let measure: Spec.Channel = bin.channel == .x ? .y : .x
            guard let def = layer.encoding[measure]?.field, let field = def.field else { return [bin.range] }
            let value = layer.table.value(row, field)
            let text = axisText(value, channel: measure, layer: index, def: def) ?? textValue(value, def: def)
            if def.aggregate == "count" { return ["\(bin.range): \(text)"] }
            return [bin.range, Self.title(def).map { "\($0): \(text)" } ?? text]
        }
        var defs: [(channel: Spec.Channel?, def: Spec.FieldDef)] = layer.tooltip.map { (nil, $0) }
        if defs.isEmpty {
            let channels: [Spec.Channel] = layer.mark.tooltip ? [.x, .y, .color, .xOffset] : [.x, .y]
            defs = channels.compactMap { channel in layer.encoding[channel].map { (channel, $0.field) } }
        }
        return defs.compactMap { channel, def -> String? in
            guard let field = def.field else { return nil }
            let value = layer.table.value(row, field)
            let text = channel.flatMap { axisText(value, channel: $0, layer: index, def: def) } ?? textValue(value, def: def)
            return Self.title(def).map { "\($0): \(text)" } ?? text
        }
    }

    /// A field's title in a readout: its own, else its default; nil when hidden.
    private static func title(_ def: Spec.FieldDef) -> String? {
        switch def.title {
        case .hidden: nil
        case .text(let text): text
        case .automatic: defaultTitle(def)
        }
    }

    /// Whether a layer draws values a series readout lists: a line, area, bar
    /// or point with fields on x and y.
    func isSeriesLayer(_ index: Int) -> Bool {
        let layer = chart.layers[index]
        guard [.line, .area, .bar, .point, .circle, .square].contains(layer.mark.type) else { return false }
        return layer.encoding[.x]?.field.field != nil && layer.encoding[.y]?.field.field != nil
    }

    /// The channel a layer's categories run along (x, or y for horizontal bars).
    func categoryChannel(_ index: Int) -> Spec.Channel { isHorizontal(index) ? .y : .x }

    /// The row's value along its category axis.
    func categoryValue(layer index: Int, row r: Int) -> VegaLiteValue? {
        let layer = chart.layers[index]
        guard layer.table.rows.indices.contains(r), let field = layer.encoding[categoryChannel(index)]?.field.field else { return nil }
        return layer.table.value(layer.table.rows[r], field)
    }

    /// The category a series readout is at, as its axis labels it; a bin is its range.
    func categoryText(layer index: Int, row r: Int) -> String? {
        let table = chart.layers[index].table
        if table.rows.indices.contains(r), let bin = binRange(layer: index, row: table.rows[r]),
           bin.channel == categoryChannel(index) {
            return bin.range
        }
        guard let value = categoryValue(layer: index, row: r),
              let def = chart.layers[index].encoding[categoryChannel(index)]?.field else { return nil }
        return axisText(value, channel: categoryChannel(index), layer: index, def: def) ?? textValue(value, def: def)
    }

    /// One series' line in a readout: its colour, its name (the legend's
    /// label, the `detail` values, else the measure's title), and its value,
    /// formatted as the layer's `tooltip` formats that field, else as its
    /// axis. A band (an area from y to y2, an error band) reads as its range.
    /// A series `detail` names reads its value from the row's other `tooltip`
    /// fields when there are any: such a chart has no legend, and its axis
    /// format is often too short for one value (`45M` for 45.2M).
    /// Legend series keep the measure.
    func seriesLine(layer index: Int, row r: Int) -> (color: CGColor, text: String)? {
        let layer = chart.layers[index]
        guard layer.table.rows.indices.contains(r), !finalScales.isEmpty else { return nil }
        let row = layer.table.rows[r]
        let measure: Spec.Channel = categoryChannel(index) == .x ? .y : .x
        guard let def = layer.encoding[measure]?.field, let field = def.field else { return nil }
        func formatted(_ field: String, _ def: Spec.FieldDef) -> String {
            let value = layer.table.value(row, field)
            if let tooltipDef = layer.tooltip.first(where: { $0.field == field }), tooltipDef.format != nil {
                return textValue(value, def: tooltipDef)
            }
            return axisText(value, channel: measure, layer: index, def: def) ?? textValue(value, def: def)
        }
        var text = formatted(field, def)
        if layer.mark.type == .area, let end = layer.encoding[measure == .y ? .y2 : .x2]?.field, let endField = end.field {
            text += "–" + formatted(endField, def)
        }
        let details = detailSeriesFields(index)
        let name: String?
        if !details.isEmpty {
            name = details.compactMap { def in def.field.map { textValue(layer.table.value(row, $0), def: def) } }.joined(separator: " · ")
            if let words = tooltipWords(layer: index, row: row, besides: details) { text = words }
        } else if let series = seriesValue(index, row) {
            name = legendChips.first { $0.value == series }?.label ?? series.string
        } else {
            name = Self.title(def)
        }
        let (fill, stroke) = colors(index, row, scales: scales(index))
        return (layer.mark.type == .line ? stroke : fill, name.map { "\($0): \(text)" } ?? text)
    }

    /// Whether the chart has series a readout card lists side by side: a
    /// series legend names them, or a layer's `detail` does.
    var hasSeries: Bool {
        seriesKey != nil || chart.layers.indices.contains { isSeriesLayer($0) && !detailSeriesFields($0).isEmpty }
    }

    /// The fields that name a layer's series when its colour comes from the
    /// data as is (`scale: null`): Vega-Lite draws no legend for such a
    /// colour, so the `detail` fields, which group its marks, name them.
    /// Without a legend there are no chips, so these series never hide.
    /// A layer whose own colour draws the series legend has none: the legend names them.
    func detailSeriesFields(_ index: Int) -> [Spec.FieldDef] {
        let layer = chart.layers[index]
        let literal = [Spec.Channel.color, .fill, .stroke].contains { channel in
            guard let def = layer.encoding[channel]?.field else { return false }
            return def.field != nil && def.scale == nil
        }
        guard literal, seriesChannel(index) == nil else { return [] }
        return layer.detail.filter { $0.field != nil }
    }

    /// A row's `tooltip` fields as its tooltip words them, less those the
    /// card already says (the category in its header, the series' name);
    /// nil when the layer has no others.
    private func tooltipWords(layer index: Int, row: [VegaLiteValue], besides naming: [Spec.FieldDef]) -> String? {
        let layer = chart.layers[index]
        let shown = (layer.encoding[categoryChannel(index)].map { [$0.field] } ?? []) + naming
        let said = Set(shown.flatMap { [$0.field, $0.sourceField].compactMap(\.self) })
        let words = layer.tooltip.compactMap { def -> String? in
            guard let field = def.field, !said.contains(field), !(def.sourceField.map(said.contains) ?? false) else { return nil }
            let text = textValue(layer.table.value(row, field), def: def)
            return Self.title(def).map { "\($0): \(text)" } ?? text
        }
        return words.isEmpty ? nil : words.joined(separator: " · ")
    }

    /// Whether a series readout lists a layer's rows at one category as its
    /// stack draws them, top (or left) first: a stack of series no legend
    /// orders. A legend's series read in their rows' order.
    func readsInStackOrder(_ index: Int) -> Bool {
        stacks[index] != nil && !detailSeriesFields(index).isEmpty
    }

    /// The bin a row of a binned layer is in, with what it bins: `40–50 km`,
    /// the ends formatted to the bins' step.
    private func binRange(layer index: Int, row: [VegaLiteValue]) -> (channel: Spec.Channel, range: String)? {
        let layer = chart.layers[index]
        for channel in [Spec.Channel.x, .y] {
            guard let def = layer.encoding[channel]?.field, let bins = def.bins else { continue }
            let specifier = def.format ?? VegaLiteNumberFormat.tickSpecifier(step: bins.step)
            let low = VegaLiteNumberFormat.format(layer.table.value(row, bins.startField).number, specifier)
            let high = VegaLiteNumberFormat.format(layer.table.value(row, bins.endField).number, specifier)
            let name: String? = switch def.title {
            case .hidden: nil
            case .text(let text): text
            case .automatic: def.sourceField ?? def.field
            }
            return (channel, "\(low)–\(high)" + (name.map { " \($0)" } ?? ""))
        }
        return nil
    }

    /// `value` as its axis labels it. Without a format, a number gets one
    /// decimal more than the ticks, less its trailing zeros (144, 18.4).
    private func axisText(_ value: VegaLiteValue, channel: Spec.Channel, layer: Int, def: Spec.FieldDef) -> String? {
        guard !finalScales.isEmpty else { return nil }
        let panelScales = scales(layer)
        guard let resolved = panelScales.scale(channel, layer: layer),
              let plan = finalAxes[min(chart.layers[layer].panel, finalAxes.count - 1)]
                .first(where: { $0.key == panelScales.key(channel, layer: layer) }) else { return nil }
        let source = def.type == .temporal ? VegaLiteScales.dateValue(value) : value
        // A share axis labels percentages; the readout gives the value itself.
        let format = plan.isShare ? nil : plan.axis.format
        var text = label(source, resolved: resolved, format: format, formatType: plan.axis.formatType, labelExpr: plan.axis.labelExpr, step: plan.step.map { $0 / 10 })
        if format == nil, plan.axis.labelExpr == nil, !resolved.isTime, text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text
    }

    /// The value of an x interval at `position`, on a continuous x scale.
    func xValue(at position: CGFloat, layer: Int) -> Double? {
        guard !finalScales.isEmpty, case .continuous(let scale)? = scales(layer).scale(.x, layer: layer)?.scale else { return nil }
        return scale.invert(Double(position))
    }

    /// Where an x value sits on the plot, on a continuous x scale.
    func xPosition(of value: Double, layer: Int) -> CGFloat? {
        guard !finalScales.isEmpty, case .continuous(let scale)? = scales(layer).scale(.x, layer: layer)?.scale else { return nil }
        return CGFloat(scale.map(value))
    }

    /// Whether a scrub along this layer steps through categories.
    func stepsThroughCategories(layer: Int) -> Bool {
        let channel: Spec.Channel = isHorizontal(layer) ? .y : .x
        if case .band? = scales(layer).scale(channel, layer: layer)?.scale { return true }
        return false
    }

    // MARK: Panels

    /// The scales and plot of the panel `layer` draws in.
    func scales(_ layer: Int) -> VegaLiteScales {
        finalScales[min(chart.layers[layer].panel, finalScales.count - 1)]
    }

    func plot(_ layer: Int) -> CGRect {
        finalPlots[min(chart.layers[layer].panel, finalPlots.count - 1)]
    }

    /// Whether `panel` labels `plan`'s axis. A scale the panels share is
    /// labelled on the outer panels only: y in the first (or last) column, x
    /// on the lowest panel of each column, as a Vega-Lite facet labels it.
    func showsLabels(_ plan: AxisPlan, panel: Int, grid: PanelGrid) -> Bool {
        guard plan.axis.labels else { return false }
        guard grid.count > 1, !chart.panelScales.contains(plan.key.channel) else { return true }
        switch plan.orient {
        case "left": return grid.column(panel) == 0
        case "right": return grid.isLastInRow(panel)
        case "top": return grid.row(panel) == 0
        default: return !grid.hasPanel(below: panel)
        }
    }

    /// Where a chart's panels go: `columns` to a row (the spec's, else as many
    /// as fit the width; a row-by-column facet keeps its columns), in reading
    /// order. One view is a grid of one.
    struct PanelGrid {
        static let gap: CGFloat = 16
        /// The narrowest a panel gets before the grid wraps, labels included.
        static let minPanelWidth: CGFloat = 120

        let count: Int
        let columns: Int
        let rows: Int
        /// A panel's plot width before label columns are measured.
        let estimatedPlotWidth: CGFloat

        init(chart: VegaLiteChart, contentWidth: CGFloat) {
            count = max(chart.panels.count, 1)
            if count == 1 {
                columns = 1
            } else if chart.fixedColumns, let columns = chart.columns {
                self.columns = max(1, min(columns, count))
            } else {
                let fit = max(1, Int((contentWidth + Self.gap) / (Self.minPanelWidth + Self.gap)))
                columns = max(1, min(chart.columns ?? count, fit, count))
            }
            rows = (count + columns - 1) / columns
            estimatedPlotWidth = (contentWidth - CGFloat(columns - 1) * Self.gap) / CGFloat(columns)
        }

        var panels: Range<Int> { 0 ..< count }
        func row(_ panel: Int) -> Int { panel / columns }
        func column(_ panel: Int) -> Int { panel % columns }
        func hasPanel(below panel: Int) -> Bool { panel + columns < count }
        func isLastInRow(_ panel: Int) -> Bool { column(panel) == columns - 1 || panel == count - 1 }
    }
}
