import CoreGraphics
import CoreText
import Foundation

/// Lays one chart out for one width: header, top legends, value-axis titles,
/// the plot with its axes and marks, then bottom labels, legends, and the
/// reduction note. Scales are resolved twice: once on a provisional plot to
/// measure tick labels, then on the final plot.
///
/// Layers whose conditions read a selection param, and every layer after the
/// first of them, are the selection layers: they are laid out apart
/// (`VegaLiteLayout.selectionItems`), so an interactive chart draws its
/// still layers once and only the selection layers again when a selection
/// changes (`VegaLiteInteraction`).
struct VegaLiteLayoutBuilder {
    typealias Spec = VegaLiteSpec
    typealias Axis = ChartAxisLayout
    typealias Item = VegaLiteLayout.Item

    let chart: VegaLiteChart
    let theme: RenderTheme
    let width: CGFloat
    let fontSize: CGFloat
    var labelSize: CGFloat { fontSize * 0.75 }
    var smallSize: CGFloat { fontSize * 0.85 }
    var contentWidth: CGFloat { width - Axis.outerMargin * 2 }

    private var stacks: [Int: VegaLiteStack] = [:]
    private var back: [Item] = []
    private var marks: [Item] = []
    private var front: [Item] = []
    private var markCount = 0
    private var reducedFrom = 0
    private var reducedTo = 0

    /// Row tests for the layers whose conditions read a selection; none
    /// while nothing is selected.
    private var matchers: [Int: VegaLiteSelectionMatcher] = [:]
    /// Per selection layer drawn again, which rows can show at all (`rowsShown`).
    private var shownRows: [Int: [Bool]] = [:]
    /// Layers the interaction hit-tests, and where their marks were drawn.
    private var hitLayers: Set<Int> = []
    private var hits: [Int: [VegaLiteHitIndex.Target]] = [:]
    /// Kept from `build()` so the selection layers draw again on the same plot.
    private var finalScales: VegaLiteScales?
    private var finalPlot: CGRect = .zero
    private var finalAxes: [AxisPlan] = []
    private var selectionStart: Int?

    init(chart: VegaLiteChart, configuration: RenderConfiguration) {
        self.chart = chart
        theme = configuration.theme
        width = max(configuration.maxWidth, 160)
        fontSize = configuration.fontSize
    }

    static func font(size: CGFloat, bold: Bool = false) -> CTFont {
        CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
    }

    private var labelFont: CTFont { Self.font(size: labelSize) }

    // MARK: Axis model

    private struct AxisPlan {
        var key: VegaLiteScales.Key
        var orient: String
        var axis: Spec.Axis
        var title: String?
        var ticks: [VegaLiteValue] = []
        var labels: [String] = []
        /// The tick step of a continuous axis, for its label precision.
        var step: Double?
        var isFirstY = false
    }

    // MARK: Build

    mutating func build() -> VegaLiteLayout {
        for (index, layer) in chart.layers.enumerated() {
            if let stack = VegaLiteStack(layer: layer) { stacks[index] = stack }
        }
        var y = Axis.outerMargin
        var header: [Item] = []

        if let title = chart.title, !title.isEmpty {
            let font = Self.font(size: fontSize, bold: true)
            let wrapped = MermaidTextUtils.wrapTextTruncated(title, font: font, fontSize: fontSize, maxWidth: contentWidth, maxLines: Axis.titleMaxLines)
            let size = MermaidTextUtils.measureText(wrapped, font: font, fontSize: fontSize)
            header.append(.text(VegaLiteLayout.Text(string: wrapped, origin: CGPoint(x: Axis.outerMargin, y: y), width: contentWidth, fontSize: fontSize, bold: true, color: theme.foreground), clip: nil))
            y += size.height + 2
        }
        if let subtitle = chart.subtitle, !subtitle.isEmpty {
            let font = Self.font(size: smallSize)
            let wrapped = MermaidTextUtils.wrapTextTruncated(subtitle, font: font, fontSize: smallSize, maxWidth: contentWidth, maxLines: Axis.titleMaxLines)
            let size = MermaidTextUtils.measureText(wrapped, font: font, fontSize: smallSize)
            header.append(.text(VegaLiteLayout.Text(string: wrapped, origin: CGPoint(x: Axis.outerMargin, y: y), width: contentWidth, fontSize: smallSize, color: theme.foregroundDim), clip: nil))
            y += size.height
        }
        if !header.isEmpty { y += Axis.titleGap }

        // Provisional pass: the domain does not depend on the range, so tick
        // labels measured here size the label columns.
        let plotHeight = resolvedPlotHeight()
        let provisional = CGRect(x: Axis.outerMargin, y: 0, width: contentWidth, height: plotHeight)
        let provisionalScales = VegaLiteScales(chart: chart, stacks: stacks, plot: provisional, theme: theme)
        var axes = axisPlans(provisionalScales)
        for i in axes.indices { fillTicks(&axes[i], scales: provisionalScales, plot: provisional) }

        let legends = legendPlans(provisionalScales)
        let font = labelFont
        func columnWidth(_ orient: String) -> CGFloat {
            axes.filter { $0.orient == orient && $0.axis.labels }.flatMap(\.labels)
                .map { min(MermaidTextUtils.lineWidth($0, font: font), contentWidth * 0.4) }.max() ?? 0
        }
        let leftWidth = columnWidth("left"), rightWidth = columnWidth("right")
        let plotLeft = Axis.outerMargin + (leftWidth > 0 ? leftWidth + Axis.yLabelGap : 0)
        let plotRight = width - Axis.outerMargin - (rightWidth > 0 ? rightWidth + Axis.yLabelGap : 0)

        // Legends that asked for the top go above the plot.
        for legend in legends where legend.orient == "top" {
            y = place(legend, at: y) + Axis.legendGap / 2
        }

        // Value-axis titles sit above the plot, left and right.
        let titleFont = Self.font(size: smallSize)
        var titleRowHeight: CGFloat = 0
        for plan in axes where plan.orient == "left" || plan.orient == "right" {
            guard let title = plan.title else { continue }
            let half = contentWidth / (axes.contains { $0.orient == "right" && $0.title != nil } ? 2 : 1)
            let wrapped = MermaidTextUtils.wrapTextTruncated(title, font: titleFont, fontSize: smallSize, maxWidth: half, maxLines: Axis.axisTitleMaxLines)
            let size = MermaidTextUtils.measureText(wrapped, font: titleFont, fontSize: smallSize)
            let isRight = plan.orient == "right"
            front.append(.text(VegaLiteLayout.Text(
                string: wrapped,
                origin: CGPoint(x: isRight ? width - Axis.outerMargin - half : Axis.outerMargin, y: y),
                width: half, align: isRight ? .right : .left, fontSize: smallSize, color: theme.foregroundDim
            ), clip: nil))
            titleRowHeight = max(titleRowHeight, size.height)
        }
        if titleRowHeight > 0 { y += titleRowHeight + Axis.axisTitleGap }

        // An x axis on top takes its label row above the plot.
        let topAxes = axes.indices.filter { axes[$0].orient == "top" }
        let labelLine = labelSize * 1.4
        let xLabelHeight = xLabelBlockHeight(axes.first { $0.orient == "bottom" || $0.orient == "top" })
        if !topAxes.isEmpty, axes[topAxes[0]].axis.labels {
            y += xLabelHeight + Axis.xLabelGap
        }
        y += 4 // room for marks drawn at the plot's top edge
        let plot = CGRect(x: plotLeft, y: y, width: max(plotRight - plotLeft, 40), height: plotHeight)

        let scales = VegaLiteScales(chart: chart, stacks: stacks, plot: plot, theme: theme)
        for i in axes.indices { fillTicks(&axes[i], scales: scales, plot: plot) }

        drawGrid(axes, scales: scales, plot: plot)
        selectionStart = chart.layers.firstIndex(where: Self.readsSelections)
        hitLayers = VegaLiteInteraction.hitLayers(chart)
        let stillLayers = chart.layers.indices.prefix { $0 < (selectionStart ?? chart.layers.count) }
        for index in stillLayers { drawLayer(index, scales: scales, plot: plot) }
        let stillMarks = marks
        marks = []
        for index in chart.layers.indices.dropFirst(stillLayers.count) { drawLayer(index, scales: scales, plot: plot) }
        let selectionMarks = marks
        marks = stillMarks
        for plan in axes { drawAxis(plan, scales: scales, plot: plot, labelLine: labelLine) }
        finalScales = scales
        finalPlot = plot
        finalAxes = axes

        y = plot.maxY
        if axes.contains(where: { $0.orient == "bottom" && $0.axis.labels }) {
            y += Axis.xLabelGap + xLabelHeight
        }
        if let xTitle = axes.first(where: { $0.orient == "bottom" || $0.orient == "top" })?.title {
            y += Axis.axisTitleGap
            let wrapped = MermaidTextUtils.wrapTextTruncated(xTitle, font: titleFont, fontSize: smallSize, maxWidth: plot.width, maxLines: Axis.axisTitleMaxLines)
            let size = MermaidTextUtils.measureText(wrapped, font: titleFont, fontSize: smallSize)
            front.append(.text(VegaLiteLayout.Text(string: wrapped, origin: CGPoint(x: plot.minX, y: y), width: plot.width, align: .center, fontSize: smallSize, color: theme.foregroundDim), clip: nil))
            y += size.height
        }
        for legend in legends where legend.orient != "top" {
            y += Axis.legendGap
            y = place(legend, at: y)
        }
        var reduction: (from: Int, to: Int)?
        if reducedTo < reducedFrom {
            reduction = (reducedFrom, reducedTo)
            y += Axis.legendGap / 2
            let note = "Data reduced: \(reducedFrom.formatted()) → \(reducedTo.formatted()) points"
            front.append(.text(VegaLiteLayout.Text(string: note, origin: CGPoint(x: Axis.outerMargin, y: y), width: contentWidth, fontSize: labelSize, color: theme.comment), clip: nil))
            y += labelLine
        }
        let size = CGSize(width: width, height: ceil(y + Axis.outerMargin))
        return VegaLiteLayout(
            size: size,
            items: header + back + marks + front,
            selectionItems: selectionMarks,
            reduction: reduction,
            markCount: markCount,
            interaction: interaction(size: size)
        )
    }

    /// Whether a layer's look depends on a selection.
    static func readsSelections(_ layer: VegaLiteChart.Layer) -> Bool {
        layer.encoding.values.contains { def in
            def.conditions.contains { if case .param = $0.test { true } else { false } }
        }
    }

    private func interaction(size: CGSize) -> VegaLiteInteraction {
        var model = self
        model.back = []
        model.marks = []
        model.front = []
        model.hits = [:]
        model.hitLayers = []
        var indexes: [Int: VegaLiteHitIndex] = [:]
        for (index, targets) in hits {
            indexes[index] = VegaLiteHitIndex(targets, axis: isHorizontal(index) ? .y : .x)
        }
        return VegaLiteInteraction(model: model, size: size, plot: finalPlot, indexes: indexes)
    }

    /// A layer whose categories run down y (horizontal bars) scrubs along y.
    private func isHorizontal(_ index: Int) -> Bool {
        func isBand(_ channel: Spec.Channel) -> Bool {
            if case .band(let band)? = finalScales?.scale(channel, layer: index)?.scale { return !band.isPoint }
            return false
        }
        return isBand(.y) && !isBand(.x)
    }

    // MARK: Selection layers

    /// The selection layers' marks for `selections`, on the plot `build()`
    /// laid out. Scales do not depend on a selection, so nothing else moves.
    func selectionItems(_ selections: VegaLiteSelections) -> [Item] {
        guard let start = selectionStart, let scales = finalScales else { return [] }
        var builder = self
        builder.matchers = [:]
        if !selections.isEmpty {
            for (index, layer) in chart.layers.enumerated() where Self.readsSelections(layer) {
                builder.matchers[index] = VegaLiteSelectionMatcher(table: layer.table, selections: selections, nearest: chart.nearestParams)
            }
        }
        for index in start ..< chart.layers.count {
            builder.shownRows[index] = builder.rowsShown(index)
            builder.drawLayer(index, scales: scales, plot: finalPlot)
        }
        return builder.marks
    }

    /// A layer drawn row by row whose opacity is zero unless a selection
    /// condition holds (a scrub cursor, a highlight dot) shows only the rows
    /// a condition selects; one scan of them replaces a whole redraw, so a
    /// scrub frame stays cheap over thousands of rows. Nil: any row may show.
    private func rowsShown(_ index: Int) -> [Bool]? {
        let layer = chart.layers[index]
        guard layer.mark.type != .line, layer.mark.type != .area,
              let opacity = layer.encoding[.opacity], opacity.field.field == nil, opacity.field.datum == nil,
              opacity.field.value?.finiteNumber == 0, !opacity.conditions.isEmpty else { return nil }
        var tests: [([VegaLiteValue]) -> Bool] = []
        for condition in opacity.conditions {
            guard case .param(let name, let empty) = condition.test else { return nil }
            tests.append(matchers[index]?.rowTest(name, empty: empty) ?? { _ in empty })
        }
        return layer.table.rows.map { row in tests.contains { $0(row) } }
    }

    // MARK: Readout

    /// The readout for one row: the `tooltip` fields, else x and y (and with
    /// `tooltip: true`, the colour field), each formatted like its axis.
    func readoutLines(layer index: Int, row r: Int) -> [String] {
        let layer = chart.layers[index]
        guard layer.table.rows.indices.contains(r) else { return [] }
        let row = layer.table.rows[r]
        var defs: [(channel: Spec.Channel?, def: Spec.FieldDef)] = layer.tooltip.map { (nil, $0) }
        if defs.isEmpty {
            let channels: [Spec.Channel] = layer.mark.tooltip ? [.x, .y, .color, .xOffset] : [.x, .y]
            defs = channels.compactMap { channel in layer.encoding[channel].map { (channel, $0.field) } }
        }
        return defs.compactMap { channel, def -> String? in
            guard let field = def.field else { return nil }
            let value = layer.table.value(row, field)
            let text = channel.flatMap { axisText(value, channel: $0, layer: index, def: def) } ?? textValue(value, def: def)
            let title: String? = switch def.title {
            case .hidden: nil
            case .text(let text): text
            case .automatic: Self.defaultTitle(def)
            }
            return title.map { "\($0): \(text)" } ?? text
        }
    }

    /// `value` as its axis labels it. Without a format, a number gets one
    /// decimal more than the ticks, less its trailing zeros (144, 18.4).
    private func axisText(_ value: VegaLiteValue, channel: Spec.Channel, layer: Int, def: Spec.FieldDef) -> String? {
        guard let scales = finalScales, let resolved = scales.scale(channel, layer: layer),
              let plan = finalAxes.first(where: { $0.key == scales.key(channel, layer: layer) }) else { return nil }
        let source = def.type == .temporal ? VegaLiteScales.dateValue(value) : value
        var text = label(source, resolved: resolved, format: plan.axis.format, formatType: plan.axis.formatType, labelExpr: plan.axis.labelExpr, step: plan.step.map { $0 / 10 })
        if plan.axis.format == nil, plan.axis.labelExpr == nil, !resolved.isTime, text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text
    }

    /// The value of an x interval at `position`, on a continuous x scale.
    func xValue(at position: CGFloat, layer: Int) -> Double? {
        guard case .continuous(let scale)? = finalScales?.scale(.x, layer: layer)?.scale else { return nil }
        return scale.invert(Double(position))
    }

    /// Where an x value sits on the plot, on a continuous x scale.
    func xPosition(of value: Double, layer: Int) -> CGFloat? {
        guard case .continuous(let scale)? = finalScales?.scale(.x, layer: layer)?.scale else { return nil }
        return CGFloat(scale.map(value))
    }

    /// Whether a scrub along this layer steps through categories.
    func stepsThroughCategories(layer: Int) -> Bool {
        let channel: Spec.Channel = isHorizontal(layer) ? .y : .x
        if case .band? = finalScales?.scale(channel, layer: layer)?.scale { return true }
        return false
    }

    // MARK: Hit targets

    private mutating func recordHit(_ index: Int, row: Int, point: CGPoint, rect: CGRect? = nil) {
        guard hitLayers.contains(index), point.x.isFinite, point.y.isFinite else { return }
        hits[index, default: []].append(VegaLiteHitIndex.Target(row: row, point: point, rect: rect))
    }

    private func resolvedPlotHeight() -> CGFloat {
        if let height = chart.plotHeight, height > 0 { return CGFloat(min(height, 1200)) }
        // Discrete y without a height: Vega-Lite's 20 pt step per band, which a
        // yOffset splits into one 20 pt slot per group.
        for layer in chart.layers {
            if let def = layer.encoding[.y]?.field, def.type?.isDiscrete == true, let field = def.field {
                let count = Set(layer.table.rows.map { layer.table.value($0, field) }).count
                let groups = layer.encoding[.yOffset]?.field.field.map { offset in
                    Set(layer.table.rows.map { layer.table.value($0, offset) }).count
                } ?? 1
                return CGFloat(min(max(count * 20 * groups, 40), 800))
            }
        }
        return Axis.plotHeight(forMaxWidth: width)
    }

    // MARK: Axes

    private func axisPlans(_ scales: VegaLiteScales) -> [AxisPlan] {
        var plans: [AxisPlan] = []
        var yCount = 0
        for key in scales.resolved.keys.sorted(by: { ($0.channel.rawValue, $0.group) < ($1.channel.rawValue, $1.group) }) {
            guard key.channel == .x || key.channel == .y, let resolved = scales.resolved[key],
                  let axis = Self.mergedAxis(resolved.defs) else { continue }
            var orient = axis.orient ?? (key.channel == .x ? "bottom" : "left")
            if key.channel == .y, axis.orient == nil, yCount > 0 { orient = "right" }
            var plan = AxisPlan(key: key, orient: orient, axis: axis, title: axisTitle(axis.title, resolved.defs))
            plan.isFirstY = key.channel == .y && yCount == 0
            if key.channel == .y { yCount += 1 }
            plans.append(plan)
        }
        return plans
    }

    /// Layers sharing a scale share one axis: each property comes from the
    /// first layer that sets it. One layer's `axis: null` hides the axis for
    /// all of them, as in Vega-Lite, so a calendar heatmap's hidden grid axis
    /// does not come back from a text layer drawn over it.
    static func mergedAxis(_ defs: [Spec.FieldDef]) -> Spec.Axis? {
        let drawn = defs.filter { $0.field != nil || $0.datum != nil }
        guard !drawn.contains(where: \.hidesAxis) else { return nil }
        let axes = drawn.compactMap(\.axis)
        guard var merged = axes.first else { return nil }
        for axis in axes.dropFirst() {
            if case .automatic = merged.title { merged.title = axis.title }
            merged.orient = merged.orient ?? axis.orient
            merged.format = merged.format ?? axis.format
            merged.formatType = merged.formatType ?? axis.formatType
            merged.labelExpr = merged.labelExpr ?? axis.labelExpr
            merged.labelAngle = merged.labelAngle ?? axis.labelAngle
            merged.tickCount = merged.tickCount ?? axis.tickCount
            merged.values = merged.values ?? axis.values
            merged.grid = merged.grid ?? axis.grid
            merged.labels = merged.labels && axis.labels
            merged.domain = merged.domain && axis.domain
        }
        return merged
    }

    /// The axis title: the axis's own, else the titles the fields set
    /// (explicit ones outrank defaults; an explicit null hides), else the
    /// field names joined.
    private func axisTitle(_ setting: Spec.Title, _ defs: [Spec.FieldDef]) -> String? {
        switch setting {
        case .hidden: return nil
        case .text(let text): return text
        case .automatic:
            // Fields drawn without this axis (`axis: null`, x2, y2) do not title it.
            let fieldDefs = defs.filter { $0.field != nil && $0.axis != nil }
            let explicit = fieldDefs.filter { if case .automatic = $0.title { false } else { true } }
            let source = explicit.isEmpty ? fieldDefs : explicit
            var titles: [String] = []
            for def in source {
                let title: String? = switch def.title {
                case .hidden: nil
                case .text(let text): text
                case .automatic: Self.defaultTitle(def)
                }
                if let title, !titles.contains(title) { titles.append(title) }
            }
            return titles.isEmpty ? nil : titles.joined(separator: ", ")
        }
    }

    static func defaultTitle(_ def: Spec.FieldDef) -> String? {
        let name = def.sourceField ?? def.field
        if def.aggregate == "count" { return "Count of Records" }
        guard let name else { return nil }
        if let op = def.aggregate {
            let words = ["sum": "Sum", "mean": "Mean", "average": "Average", "median": "Median", "min": "Min", "max": "Max", "distinct": "Distinct"]
            return "\(words[op] ?? op) of \(name)"
        }
        if let unit = def.timeUnit { return "\(name) (\(unit.titleSuffix))" }
        return name
    }

    private func fillTicks(_ plan: inout AxisPlan, scales: VegaLiteScales, plot: CGRect) {
        guard let resolved = scales.resolved[plan.key] else { return }
        var ticks: [VegaLiteValue]
        var step: Double?
        switch resolved.scale {
        case .continuous(let scale):
            let length = plan.key.channel == .x ? plot.width : plot.height
            let count = plan.axis.tickCount ?? max(2, Int(ceil(length / 40)))
            if let values = plan.axis.values {
                ticks = values.map(VegaLiteScales.dateValue)
            } else {
                ticks = scale.ticks(count: count).map { .number($0) }
            }
            step = scale.tickStep(count: count)
        case .band(let band):
            ticks = plan.axis.values ?? band.domain
        default:
            ticks = []
        }
        plan.ticks = ticks
        plan.step = step
        plan.labels = ticks.map { label($0, resolved: resolved, format: plan.axis.format, formatType: plan.axis.formatType, labelExpr: plan.axis.labelExpr, step: step) }
    }

    func label(
        _ value: VegaLiteValue,
        resolved: VegaLiteScales.Resolved,
        format: String?,
        formatType: String?,
        labelExpr: VegaLiteExpression?,
        step: Double?
    ) -> String {
        var text: String
        let isTime = formatType == "time" || formatType == "utc" || (formatType == nil && resolved.isTime)
        let utc = formatType == "utc" || resolved.isUTC
        if isTime, let ms = value.finiteNumber {
            if let format {
                text = VegaLiteTimeFormat.format(ms, format, utc: utc)
            } else if let unit = resolved.timeUnit, resolved.type.isDiscrete || !(resolved.isTime && resolved.type == .temporal && unit.name == "yearmonthdate") {
                text = VegaLiteTimeFormat.format(ms, unit.defaultFormat, utc: unit.utc)
            } else {
                text = VegaLiteTimeFormat.multiFormat(ms, utc: utc)
            }
        } else if case .number(let n) = value, let format {
            text = VegaLiteNumberFormat.format(n, format)
        } else if case .number(let n) = value, let step, !resolved.type.isDiscrete {
            text = VegaLiteNumberFormat.format(n, VegaLiteNumberFormat.tickSpecifier(step: step))
        } else {
            text = value == .null ? "null" : value.string
        }
        if let labelExpr {
            let label = text
            text = labelExpr.evaluate { name in
                switch name {
                case "value": value
                case "label": .string(label)
                default: .null
                }
            }.string
        }
        return text
    }

    private func xLabelBlockHeight(_ plan: AxisPlan?) -> CGFloat {
        guard let plan, plan.axis.labels else { return 0 }
        let line = labelSize * 1.4
        let angle = abs((plan.axis.labelAngle ?? defaultLabelAngle(plan)) * .pi / 180)
        guard angle > 0.01 else { return line }
        let widest = plan.labels.map { min(MermaidTextUtils.lineWidth($0, font: labelFont), 120) }.max() ?? 0
        return min(widest * sin(angle) + line * cos(angle), 140)
    }

    private func defaultLabelAngle(_ plan: AxisPlan) -> Double {
        // Vega-Lite turns discrete x labels to -90° by default; a phone reads
        // them flat, skipping the ones that would collide.
        0
    }

    private mutating func drawGrid(_ axes: [AxisPlan], scales: VegaLiteScales, plot: CGRect) {
        for plan in axes {
            guard let resolved = scales.resolved[plan.key], case .continuous = resolved.scale else { continue }
            let showsGrid = plan.axis.grid ?? (plan.key.channel == .x || plan.isFirstY)
            guard showsGrid else { continue }
            for tick in plan.ticks {
                guard let p = resolved.scale.position(tick) else { continue }
                if plan.key.channel == .x {
                    guard p >= plot.minX - 0.5, p <= plot.maxX + 0.5 else { continue }
                    back.append(.segment(CGPoint(x: p, y: plot.minY), CGPoint(x: p, y: plot.maxY), stroke: Axis.gridColor(theme), width: 0.5, dash: [], clip: nil))
                } else {
                    guard p >= plot.minY - 0.5, p <= plot.maxY + 0.5 else { continue }
                    back.append(.segment(CGPoint(x: plot.minX, y: p), CGPoint(x: plot.maxX, y: p), stroke: Axis.gridColor(theme), width: 0.5, dash: [], clip: nil))
                }
            }
        }
    }

    private mutating func drawAxis(_ plan: AxisPlan, scales: VegaLiteScales, plot: CGRect, labelLine: CGFloat) {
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
}

// MARK: - Legends

extension VegaLiteLayoutBuilder {
    struct LegendPlan {
        enum Kind {
            case swatches([(String, CGColor)], lines: Bool)
            case gradient(colors: [CGColor], labels: [(CGFloat, String)])
            case steps(colors: [CGColor], labels: [String])
        }
        var title: String?
        var orient: String
        var kind: Kind
    }

    func legendPlans(_ scales: VegaLiteScales) -> [LegendPlan] {
        var plans: [LegendPlan] = []
        var seen = Set<String>()
        for key in scales.resolved.keys.sorted(by: { ($0.channel.rawValue, $0.group) < ($1.channel.rawValue, $1.group) }) {
            guard VegaLiteScales.colorChannels.contains(key.channel), let resolved = scales.resolved[key] else { continue }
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
                let entries = shown.compactMap { value -> (String, CGColor)? in
                    guard let color = resolved.scale.color(value) else { return nil }
                    _ = colors
                    return (legendLabel(value), color)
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
            default:
                continue
            }
            let id = "\(title ?? "")|\(key.channel.rawValue)"
            guard !seen.contains(id) else { continue }
            seen.insert(id)
            plans.append(LegendPlan(title: title, orient: legend.orient ?? "bottom", kind: kind))
        }
        return plans
    }

    /// Draws `legend` from `y` and returns where it ends.
    mutating func place(_ legend: LegendPlan, at top: CGFloat) -> CGFloat {
        var y = top
        let font = Self.font(size: smallSize)
        if let title = legend.title {
            front.append(.text(VegaLiteLayout.Text(string: title, origin: CGPoint(x: Axis.outerMargin, y: y), width: contentWidth, fontSize: smallSize, bold: true, color: theme.foregroundDim), clip: nil))
            y += smallSize * 1.4 + 2
        }
        switch legend.kind {
        case .swatches(let entries, let lines):
            let rows = Axis.wrapLegend(items: entries.enumerated().map { ($0.offset, $0.element.0) }, font: font, fontSize: smallSize, maxWidth: contentWidth)
            for row in rows {
                var x = Axis.outerMargin
                for item in row.items {
                    let color = entries[item.seriesIndex].1
                    let swatch = CGRect(x: x, y: y + 1, width: Axis.swatchSize, height: Axis.swatchSize)
                    if lines {
                        front.append(.segment(CGPoint(x: swatch.minX, y: swatch.midY), CGPoint(x: swatch.maxX, y: swatch.midY), stroke: color, width: 2.5, dash: [], clip: nil))
                    } else {
                        front.append(.rect(swatch, fill: color, stroke: nil, lineWidth: 0, corners: .init(topLeft: 2, topRight: 2, bottomRight: 2, bottomLeft: 2), clip: nil))
                    }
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

// MARK: - Marks

extension VegaLiteLayoutBuilder {
    /// A channel's def and value for one row, after its conditions. A param
    /// test reads the selections the layer was drawn for (none in `build()`).
    private func effective(_ channel: Spec.Channel, _ index: Int, _ row: [VegaLiteValue]) -> (def: Spec.FieldDef, value: VegaLiteValue)? {
        let layer = chart.layers[index]
        guard let channelDef = layer.encoding[channel] else { return nil }
        var def = channelDef.field
        for condition in channelDef.conditions {
            let holds: Bool = switch condition.test {
            case .param(let name, let empty): matchers[index]?.test(name, empty: empty, row: row) ?? empty
            case .expression(let expression): expression.evaluate(layer.table.lookup(row)).truthy
            }
            if holds {
                def = condition.def
                break
            }
        }
        if let field = def.field { return (def, layer.table.value(row, field)) }
        if let datum = def.datum { return (def, datum) }
        if let value = def.value { return (def, value) }
        return nil
    }

    private func position(_ channel: Spec.Channel, _ index: Int, _ row: [VegaLiteValue], scales: VegaLiteScales, plot: CGRect) -> CGFloat? {
        guard let (def, value) = effective(channel, index, row) else { return nil }
        if def.field == nil, def.datum == nil {
            // A pixel value inside the plot.
            let isX = channel == .x || channel == .x2
            if case .string(let text) = value { return text == "width" ? plot.maxX : (text == "height" ? plot.maxY : nil) }
            guard let n = value.finiteNumber else { return nil }
            return (isX ? plot.minX : plot.minY) + CGFloat(n)
        }
        let source = def.type == .temporal ? VegaLiteScales.dateValue(value) : value
        return scales.scale(channel, layer: index)?.scale.position(source)
    }

    private func band(_ channel: Spec.Channel, _ index: Int, _ row: [VegaLiteValue], scales: VegaLiteScales) -> (start: CGFloat, width: CGFloat)? {
        guard case .band(let band)? = scales.scale(channel, layer: index)?.scale, !band.isPoint,
              let (_, value) = effective(channel, index, row),
              let start = band.start(value) else { return nil }
        return (CGFloat(start), CGFloat(band.bandwidth))
    }

    private func colors(_ index: Int, _ row: [VegaLiteValue], scales: VegaLiteScales) -> (fill: CGColor, stroke: CGColor) {
        let layer = chart.layers[index]
        let mark = layer.mark
        func resolve(_ channel: Spec.Channel) -> CGColor? {
            guard let (def, value) = effective(channel, index, row) else { return nil }
            if def.field == nil, def.datum == nil { return VegaLiteColor(css: value.string)?.cgColor }
            return scales.scale(channel, layer: index)?.scale.color(value)
        }
        let defaultColor: CGColor = switch mark.type {
        case .rule, .text: theme.foreground
        default: theme.accentBlue
        }
        let base = resolve(.color) ?? mark.color.flatMap { VegaLiteColor(css: $0)?.cgColor } ?? defaultColor
        let fill = resolve(.fill) ?? mark.fill.flatMap { VegaLiteColor(css: $0)?.cgColor } ?? base
        let stroke = resolve(.stroke) ?? mark.stroke.flatMap { VegaLiteColor(css: $0)?.cgColor } ?? base
        return (fill, stroke)
    }

    private func number(_ channel: Spec.Channel, _ index: Int, _ row: [VegaLiteValue], scales: VegaLiteScales) -> Double? {
        guard let (def, value) = effective(channel, index, row) else { return nil }
        if def.field == nil, def.datum == nil { return value.finiteNumber }
        return scales.scale(channel, layer: index)?.scale.number(value)
    }

    /// Where one grouped bar sits inside its parent band.
    private enum Slot {
        case band(start: CGFloat, width: CGFloat)
        /// The row's offset value has no slot in the band; Vega-Lite draws no mark.
        case empty
    }

    /// The nested xOffset or yOffset band, as Vega-Lite lays it out: a band
    /// scale over the parent bandwidth, so the groups tile the parent band.
    /// A constant offset (`xOffset: {value: 4}`) nudges the whole band instead,
    /// and a layer without an offset scale draws in the whole band (nil).
    private func slot(
        _ channel: Spec.Channel,
        in parent: (start: CGFloat, width: CGFloat),
        _ index: Int,
        _ row: [VegaLiteValue],
        scales: VegaLiteScales
    ) -> Slot? {
        guard let (def, value) = effective(channel, index, row) else { return nil }
        if def.field == nil, def.datum == nil {
            return value.finiteNumber.map { .band(start: parent.start + CGFloat($0), width: parent.width) }
        }
        guard let offset = scales.scale(channel, layer: index), case .band(let band) = offset.scale else { return nil }
        guard let start = band.start(value) else { return .empty }
        return .band(start: parent.start + CGFloat(start), width: CGFloat(band.bandwidth))
    }

    private func opacity(_ index: Int, _ row: [VegaLiteValue], scales: VegaLiteScales) -> CGFloat {
        let mark = chart.layers[index].mark
        let defaultOpacity: Double = switch mark.type {
        case .point, .circle: 0.7
        case .area: 0.7
        default: 1
        }
        let value = number(.opacity, index, row, scales: scales) ?? mark.opacity ?? defaultOpacity
        return CGFloat(min(1, max(0, value)))
    }

    /// While the selection layers draw again (no hit targets to record), a
    /// row whose opacity resolves to zero is skipped before its geometry: a
    /// scrub rule over thousands of rows costs one opacity test per row.
    private func skipsHidden(_ index: Int, _ r: Int, _ row: [VegaLiteValue], shown: [Bool]?, scales: VegaLiteScales) -> Bool {
        if let shown, !shown[r] { return true }
        return !hitLayers.contains(index) && opacity(index, row, scales: scales) <= 0.001
    }

    private func faded(_ color: CGColor, _ opacity: CGFloat) -> CGColor {
        color.copy(alpha: color.alpha * opacity) ?? color
    }

    private mutating func drawLayer(_ index: Int, scales: VegaLiteScales, plot: CGRect) {
        let layer = chart.layers[index]
        let clip: CGRect? = layer.mark.clip ? plot : nil
        switch layer.mark.type {
        case .bar, .rect: drawBars(index, scales: scales, plot: plot, clip: clip)
        case .line, .area: drawLines(index, scales: scales, plot: plot, clip: clip)
        case .rule: drawRules(index, scales: scales, plot: plot, clip: clip)
        case .point, .circle: drawPoints(index, scales: scales, plot: plot, clip: clip)
        case .text: drawTexts(index, scales: scales, plot: plot, clip: clip)
        }
    }

    /// The edge a bar grows from: the scale's zero when it is in range, else
    /// the range edge nearest zero.
    private func baseline(_ channel: Spec.Channel, _ index: Int, scales: VegaLiteScales, plot: CGRect) -> CGFloat {
        guard case .continuous(let scale)? = scales.scale(channel, layer: index)?.scale else {
            return channel == .y ? plot.maxY : plot.minX
        }
        let zero = min(max(0, scale.lowerDomain), scale.upperDomain)
        return CGFloat(scale.map(zero))
    }

    private mutating func drawBars(_ index: Int, scales: VegaLiteScales, plot: CGRect, clip: CGRect?) {
        let layer = chart.layers[index]
        let mark = layer.mark
        let stack = stacks[index]
        let xBand = scales.scale(.x, layer: index).map { if case .band(let b) = $0.scale { !b.isPoint } else { false } } ?? false
        let yBand = scales.scale(.y, layer: index).map { if case .band(let b) = $0.scale { !b.isPoint } else { false } } ?? false
        let horizontal = mark.type == .bar && (yBand || (layer.encoding[.x2] != nil && layer.encoding[.y2] == nil && !xBand))
            && !(xBand && !yBand)
        let continuousThickness: CGFloat = {
            let length = horizontal ? plot.height : plot.width
            return min(max(length / CGFloat(max(layer.table.count, 1)) * 0.7, 1), 24)
        }()
        let shown = shownRows[index]
        for (r, row) in layer.table.rows.enumerated() {
            if skipsHidden(index, r, row, shown: shown, scales: scales) { continue }
            var xRange: (CGFloat, CGFloat)?
            var yRange: (CGFloat, CGFloat)?
            // Along x.
            if let b = band(.x, index, row, scales: scales) {
                switch slot(.xOffset, in: b, index, row, scales: scales) {
                case .empty?:
                    continue
                case .band(let start, let width)?:
                    // Vega-Lite hangs a fixed-width bar from the slot's edge.
                    if !horizontal, let thickness = mark.width ?? number(.size, index, row, scales: scales) {
                        xRange = (start, start + min(CGFloat(thickness), b.width * 4))
                    } else {
                        xRange = (start, start + width)
                    }
                case nil:
                    var w = b.width
                    if !horizontal, let thickness = mark.width ?? number(.size, index, row, scales: scales) { w = min(CGFloat(thickness), b.width * 4) }
                    xRange = (b.start + (b.width - w) / 2, b.start + (b.width + w) / 2)
                }
            } else if let s = stack, s.measure == .x, let a = s.starts[r], let e = s.ends[r],
                      case .continuous(let scale)? = scales.scale(.x, layer: index)?.scale {
                xRange = (CGFloat(scale.map(a)), CGFloat(scale.map(e)))
            } else if let x = position(.x, index, row, scales: scales, plot: plot) {
                if let x2 = position(.x2, index, row, scales: scales, plot: plot) {
                    xRange = (x, x2)
                } else if horizontal {
                    xRange = (baseline(.x, index, scales: scales, plot: plot), x)
                } else {
                    let w = CGFloat(mark.width ?? Double(continuousThickness))
                    xRange = (x - w / 2, x + w / 2)
                }
            } else if layer.encoding[.x] == nil {
                xRange = (plot.minX, plot.maxX)
            }
            // Along y.
            if let b = band(.y, index, row, scales: scales) {
                switch slot(.yOffset, in: b, index, row, scales: scales) {
                case .empty?:
                    continue
                case .band(let start, let width)?:
                    if horizontal, let thickness = mark.height ?? number(.size, index, row, scales: scales) {
                        yRange = (start, start + min(CGFloat(thickness), b.width * 4))
                    } else {
                        yRange = (start, start + width)
                    }
                case nil:
                    var h = b.width
                    if horizontal, let thickness = mark.height ?? number(.size, index, row, scales: scales) { h = min(CGFloat(thickness), b.width * 4) }
                    yRange = (b.start + (b.width - h) / 2, b.start + (b.width + h) / 2)
                }
            } else if let s = stack, s.measure == .y, let a = s.starts[r], let e = s.ends[r],
                      case .continuous(let scale)? = scales.scale(.y, layer: index)?.scale {
                yRange = (CGFloat(scale.map(a)), CGFloat(scale.map(e)))
            } else if let y = position(.y, index, row, scales: scales, plot: plot) {
                if let y2 = position(.y2, index, row, scales: scales, plot: plot) {
                    yRange = (y, y2)
                } else if !horizontal, mark.type == .bar {
                    yRange = (y, baseline(.y, index, scales: scales, plot: plot))
                } else {
                    let h = CGFloat(mark.height ?? Double(continuousThickness))
                    yRange = (y - h / 2, y + h / 2)
                }
            } else if layer.encoding[.y] == nil {
                yRange = (plot.minY, plot.maxY)
            }
            guard let xr = xRange, let yr = yRange else { continue }
            let rect = CGRect(x: min(xr.0, xr.1), y: min(yr.0, yr.1), width: abs(xr.1 - xr.0), height: abs(yr.1 - yr.0))
            guard rect.width.isFinite, rect.height.isFinite, rect.width > 0.01 || rect.height > 0.01 else { continue }
            recordHit(index, row: r, point: CGPoint(x: rect.midX, y: rect.midY), rect: rect)
            let alpha = opacity(index, row, scales: scales)
            guard alpha > 0.001 else { continue }
            let (fill, _) = colors(index, row, scales: scales)
            var corners = VegaLiteLayout.Corners()
            if let radius = mark.cornerRadius.map({ CGFloat($0) }) {
                corners = .init(topLeft: radius, topRight: radius, bottomRight: radius, bottomLeft: radius)
            }
            if let end = mark.cornerRadiusEnd.map({ CGFloat($0) }) {
                if horizontal {
                    // The end away from the baseline.
                    if xr.1 >= xr.0 { corners.topRight = end; corners.bottomRight = end } else { corners.topLeft = end; corners.bottomLeft = end }
                } else {
                    if yr.0 <= yr.1 { corners.topLeft = end; corners.topRight = end } else { corners.bottomLeft = end; corners.bottomRight = end }
                }
            }
            marks.append(.rect(rect, fill: faded(fill, alpha), stroke: nil, lineWidth: 0, corners: corners, clip: clip))
            markCount += 1
        }
    }

    private mutating func drawLines(_ index: Int, scales: VegaLiteScales, plot: CGRect, clip: CGRect?) {
        let layer = chart.layers[index]
        let mark = layer.mark
        let table = layer.table
        // Series: one per value of the field channels that split lines.
        let splitFields = ([Spec.Channel.color, .fill, .stroke, .strokeDash, .opacity, .size, .detail]).compactMap { channel -> String? in
            guard let def = layer.encoding[channel]?.field, def.aggregate == nil else { return nil }
            return def.field
        }
        var seriesOrder: [[VegaLiteValue]] = []
        var series: [[VegaLiteValue]: [Int]] = [:]
        for (r, row) in table.rows.enumerated() {
            let key = splitFields.map { table.value(row, $0) }
            if series[key] == nil { seriesOrder.append(key) }
            series[key, default: []].append(r)
        }
        let stack = stacks[index]
        let horizontal = layer.encoding[.y]?.field.type?.isDiscrete == true && layer.encoding[.x]?.field.type == .quantitative
        let orderField = layer.encoding[.order]?.field.field
        let curve: VegaLiteLayout.Curve = mark.interpolate == "monotone" ? .monotone : .linear
        for key in seriesOrder {
            guard let members = series[key], let firstRow = members.first.map({ table.rows[$0] }) else { continue }
            var points: [LinePoint] = []
            for r in members {
                let row = table.rows[r]
                var x = position(.x, index, row, scales: scales, plot: plot)
                var y = position(.y, index, row, scales: scales, plot: plot)
                var base: CGFloat?
                if let s = stack, let a = s.starts[r], let e = s.ends[r], case .continuous(let scale)? = scales.scale(s.measure, layer: index)?.scale {
                    if s.measure == .y { y = CGFloat(scale.map(e)); base = CGFloat(scale.map(a)) } else { x = CGFloat(scale.map(e)); base = CGFloat(scale.map(a)) }
                } else if mark.type == .area {
                    base = horizontal ? (position(.x2, index, row, scales: scales, plot: plot) ?? baseline(.x, index, scales: scales, plot: plot))
                        : (position(.y2, index, row, scales: scales, plot: plot) ?? baseline(.y, index, scales: scales, plot: plot))
                }
                guard let px = x ?? (layer.encoding[.x] == nil ? plot.midX : nil),
                      let py = y ?? (layer.encoding[.y] == nil ? plot.midY : nil) else { continue }
                recordHit(index, row: r, point: CGPoint(x: px, y: py))
                points.append(horizontal ? LinePoint(along: py, across: px, base: base, row: r) : LinePoint(along: px, across: py, base: base, row: r))
            }
            if let orderField {
                points.sort { VegaLiteValue.ascending(table.value(table.rows[$0.row], orderField), table.value(table.rows[$1.row], orderField)) }
            } else {
                points.sort { $0.along < $1.along }
            }
            guard !points.isEmpty else { continue }
            // Pixel budget: two points per pixel column at 2x (min and max).
            let columns = max(1, Int((horizontal ? plot.height : plot.width) * 2))
            let budget = columns * VegaLiteBudget.linePointsPerColumn
            if points.count > budget, orderField == nil {
                reducedFrom += points.count
                points = Self.minMaxReduce(points, columns: columns, start: horizontal ? plot.minY : plot.minX, length: horizontal ? plot.height : plot.width)
                reducedTo += points.count
            } else {
                reducedFrom += points.count
                reducedTo += points.count
            }
            let toPoint: (LinePoint) -> CGPoint = { horizontal ? CGPoint(x: $0.across, y: $0.along) : CGPoint(x: $0.along, y: $0.across) }
            var line = points.map(toPoint)
            var baseLine = points.map { p in horizontal ? CGPoint(x: p.base ?? p.across, y: p.along) : CGPoint(x: p.along, y: p.base ?? p.across) }
            switch mark.interpolate {
            case "step": (line, baseLine) = (Self.stepped(line, mode: 0, horizontal: horizontal), Self.stepped(baseLine, mode: 0, horizontal: horizontal))
            case "step-after": (line, baseLine) = (Self.stepped(line, mode: 1, horizontal: horizontal), Self.stepped(baseLine, mode: 1, horizontal: horizontal))
            case "step-before": (line, baseLine) = (Self.stepped(line, mode: -1, horizontal: horizontal), Self.stepped(baseLine, mode: -1, horizontal: horizontal))
            default: break
            }
            let alpha = opacity(index, firstRow, scales: scales)
            guard alpha > 0.001 else { continue }
            let (fill, stroke) = colors(index, firstRow, scales: scales)
            if mark.type == .area {
                marks.append(.area(top: line, bottom: baseLine, curve: curve, fill: faded(fill, alpha), clip: clip))
                if let strokeWidth = mark.strokeWidth, strokeWidth > 0, mark.stroke != nil {
                    marks.append(.line(line, curve: curve, stroke: faded(stroke, alpha), width: CGFloat(strokeWidth), dash: [], clip: clip))
                }
            } else {
                let width = number(.strokeWidth, index, firstRow, scales: scales) ?? mark.strokeWidth ?? 2
                let dash = (mark.strokeDash ?? []).map { CGFloat($0) }
                if line.count == 1 {
                    marks.append(.symbol(line[0], radius: CGFloat(width), shape: "circle", fill: faded(stroke, alpha), stroke: nil, clip: clip))
                } else {
                    marks.append(.line(line, curve: curve, stroke: faded(stroke, alpha), width: CGFloat(width), dash: dash, clip: clip))
                }
            }
            markCount += 1
            if mark.point, points.count <= 2_000 {
                for p in points.map(toPoint) {
                    marks.append(.symbol(p, radius: CGFloat((30 / Double.pi).squareRoot()), shape: "circle", fill: faded(stroke, alpha), stroke: nil, clip: clip))
                }
            }
        }
    }

    /// Keeps the first, lowest, highest, and last point of each pixel column,
    /// in order, so the stroked shape matches the full series at hairline width.
    /// One point of a line or area: along its x (or y, turned), across it,
    /// its area baseline, and the row it came from.
    struct LinePoint {
        var along: CGFloat
        var across: CGFloat
        var base: CGFloat?
        var row: Int
    }

    static func minMaxReduce(_ points: [LinePoint], columns: Int, start: CGFloat, length: CGFloat) -> [LinePoint] {
        guard length > 0 else { return points }
        var output: [LinePoint] = []
        output.reserveCapacity(columns * 2 + 2)
        var i = 0
        while i < points.count {
            let column = Int(((points[i].along - start) / length * CGFloat(columns)).rounded(.down))
            var j = i
            var low = i, high = i
            while j < points.count, Int(((points[j].along - start) / length * CGFloat(columns)).rounded(.down)) == column {
                if points[j].across < points[low].across { low = j }
                if points[j].across > points[high].across { high = j }
                j += 1
            }
            for k in Array(Set([low, high])).sorted() { output.append(points[k]) }
            i = j
        }
        return output
    }

    /// d3's step curves: 0 is the midpoint step, 1 step-after, -1 step-before.
    static func stepped(_ points: [CGPoint], mode: Int, horizontal: Bool) -> [CGPoint] {
        guard points.count > 1 else { return points }
        var out: [CGPoint] = [points[0]]
        for i in 1..<points.count {
            let a = points[i - 1], b = points[i]
            if horizontal {
                switch mode {
                case 1: out.append(CGPoint(x: a.x, y: b.y))
                case -1: out.append(CGPoint(x: b.x, y: a.y))
                default:
                    let mid = (a.y + b.y) / 2
                    out.append(CGPoint(x: a.x, y: mid)); out.append(CGPoint(x: b.x, y: mid))
                }
            } else {
                switch mode {
                case 1: out.append(CGPoint(x: b.x, y: a.y))
                case -1: out.append(CGPoint(x: a.x, y: b.y))
                default:
                    let mid = (a.x + b.x) / 2
                    out.append(CGPoint(x: mid, y: a.y)); out.append(CGPoint(x: mid, y: b.y))
                }
            }
            out.append(b)
        }
        return out
    }

    private mutating func drawRules(_ index: Int, scales: VegaLiteScales, plot: CGRect, clip: CGRect?) {
        let layer = chart.layers[index]
        let mark = layer.mark
        let enc = layer.encoding
        let shown = shownRows[index]
        for (r, row) in layer.table.rows.enumerated() {
            if skipsHidden(index, r, row, shown: shown, scales: scales) { continue }
            let x = position(.x, index, row, scales: scales, plot: plot)
            let y = position(.y, index, row, scales: scales, plot: plot)
            let x2 = position(.x2, index, row, scales: scales, plot: plot)
            let y2 = position(.y2, index, row, scales: scales, plot: plot)
            var a: CGPoint?, b: CGPoint?
            switch (x, y) {
            case let (x?, y?):
                a = CGPoint(x: x, y: y)
                b = y2.map { CGPoint(x: x, y: $0) } ?? x2.map { CGPoint(x: $0, y: y) } ?? a
            case let (x?, nil) where enc[.y] == nil:
                a = CGPoint(x: x, y: y2 ?? plot.minY); b = CGPoint(x: x2 ?? x, y: plot.maxY)
            case let (nil, y?) where enc[.x] == nil:
                a = CGPoint(x: x2 ?? plot.minX, y: y); b = CGPoint(x: plot.maxX, y: y2 ?? y)
            default:
                break
            }
            guard let a, let b else { continue }
            recordHit(index, row: r, point: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2))
            let alpha = opacity(index, row, scales: scales)
            guard alpha > 0.001, a != b else { continue }
            let (_, stroke) = colors(index, row, scales: scales)
            let width = number(.strokeWidth, index, row, scales: scales) ?? mark.strokeWidth ?? 1
            marks.append(.segment(a, b, stroke: faded(stroke, alpha), width: CGFloat(width), dash: (mark.strokeDash ?? []).map { CGFloat($0) }, clip: clip))
            markCount += 1
        }
    }

    private mutating func drawPoints(_ index: Int, scales: VegaLiteScales, plot: CGRect, clip: CGRect?) {
        let layer = chart.layers[index]
        let mark = layer.mark
        let filled = mark.filled ?? (mark.type == .circle)
        let shown = shownRows[index]
        for (r, row) in layer.table.rows.enumerated() {
            if skipsHidden(index, r, row, shown: shown, scales: scales) { continue }
            let x = position(.x, index, row, scales: scales, plot: plot) ?? (layer.encoding[.x] == nil ? plot.midX : nil)
            let y = position(.y, index, row, scales: scales, plot: plot) ?? (layer.encoding[.y] == nil ? plot.midY : nil)
            guard let x, let y else { continue }
            recordHit(index, row: r, point: CGPoint(x: x, y: y))
            let alpha = opacity(index, row, scales: scales)
            guard alpha > 0.001 else { continue }
            let area = number(.size, index, row, scales: scales) ?? mark.size ?? 30
            let radius = CGFloat((max(area, 1) / Double.pi).squareRoot())
            let (fill, stroke) = colors(index, row, scales: scales)
            let shape = effective(.shape, index, row).map(\.value.string) ?? mark.shape ?? "circle"
            // One fill per mark: a single path of thousands of circles is 23× slower.
            marks.append(.symbol(
                CGPoint(x: x, y: y), radius: radius, shape: shape,
                fill: filled ? faded(fill, alpha) : nil,
                stroke: filled ? nil : (faded(stroke, alpha), CGFloat(mark.strokeWidth ?? 2)), clip: clip
            ))
            markCount += 1
        }
    }

    private mutating func drawTexts(_ index: Int, scales: VegaLiteScales, plot: CGRect, clip: CGRect?) {
        let layer = chart.layers[index]
        let mark = layer.mark
        let resolvedText = layer.encoding[.text].flatMap { _ in scales.scale(.x, layer: index) }
        _ = resolvedText
        let shown = shownRows[index]
        for (r, row) in layer.table.rows.enumerated() {
            if skipsHidden(index, r, row, shown: shown, scales: scales) { continue }
            let x = position(.x, index, row, scales: scales, plot: plot) ?? (layer.encoding[.x] == nil ? plot.midX : nil)
            let y = position(.y, index, row, scales: scales, plot: plot) ?? (layer.encoding[.y] == nil ? plot.midY : nil)
            guard let x, let y else { continue }
            recordHit(index, row: r, point: CGPoint(x: x, y: y))
            let alpha = opacity(index, row, scales: scales)
            guard alpha > 0.001 else { continue }
            var string: String
            if let (def, value) = effective(.text, index, row) {
                string = textValue(value, def: def)
            } else if let text = mark.text {
                string = text
            } else {
                continue
            }
            if string.isEmpty { continue }
            let size = CGFloat(number(.size, index, row, scales: scales) ?? mark.fontSize ?? 11)
            let font = Self.font(size: size, bold: mark.fontWeight == "bold" || (Int(mark.fontWeight ?? "") ?? 0) >= 600)
            string = ChartAxisLayout.truncateToWidth(string, maxWidth: max(contentWidth, 40), font: font)
            let w = MermaidTextUtils.lineWidth(string, font: font)
            let line = size * 1.2
            let align = mark.align ?? "center"
            var originX = x + CGFloat(mark.dx)
            switch align {
            case "left": break
            case "right": originX -= w
            default: originX -= w / 2
            }
            var originY = y + CGFloat(mark.dy)
            switch mark.baseline ?? "middle" {
            case "top": break
            case "bottom", "alphabetic", "line-bottom": originY -= line
            default: originY -= line / 2
            }
            let (fill, _) = colors(index, row, scales: scales)
            let rotation: (CGPoint, CGFloat)? = mark.angle.flatMap { $0 == 0 ? nil : (CGPoint(x: x, y: y), CGFloat($0 * .pi / 180)) }
            marks.append(.text(VegaLiteLayout.Text(
                string: string, origin: CGPoint(x: originX, y: originY), width: w + 1, fontSize: size,
                bold: mark.fontWeight == "bold", color: faded(fill, alpha), rotation: rotation.map { (pivot: $0.0, radians: $0.1) }
            ), clip: clip))
            markCount += 1
        }
    }

    private func textValue(_ value: VegaLiteValue, def: Spec.FieldDef) -> String {
        if def.field == nil, def.datum == nil { return value.string }
        let isTime = def.formatType == "time" || def.formatType == "utc" || (def.formatType == nil && (def.type == .temporal || def.timeUnit != nil))
        if isTime, let ms = VegaLiteScales.dateValue(value).finiteNumber {
            let utc = def.formatType == "utc" || def.timeUnit?.utc == true
            return VegaLiteTimeFormat.format(ms, def.format ?? def.timeUnit?.defaultFormat ?? "%b %d, %Y", utc: utc)
        }
        if case .number(let n) = value {
            return VegaLiteNumberFormat.format(n, def.format ?? "")
        }
        if let format = def.format, def.type == .quantitative {
            return VegaLiteNumberFormat.format(value.number, format)
        }
        return value == .null ? "" : value.string
    }
}
