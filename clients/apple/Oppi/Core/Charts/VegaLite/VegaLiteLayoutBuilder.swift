import CoreGraphics
import CoreText
import Foundation
import os

/// Lays one chart out for one width: header, top legends, value-axis titles,
/// the plot with its axes and marks, then bottom labels, legends, and the
/// reduction note. Scales are resolved once on a provisional plot, to measure
/// tick labels, then moved onto the final plot.
///
/// A facet or concat (`VegaLiteChart.panels`) lays its panels out in a grid
/// of equal plots (`PanelGrid`), each the single-view layout: its header, its
/// axes, its marks. A shared scale labels its axis on the outer panels only,
/// and titles that every panel shares are drawn once for the grid.
///
/// Layers whose conditions read a selection param, and every layer after the
/// first of them, are the selection layers: they are laid out apart
/// (`VegaLiteLayout.selectionItems`), so an interactive chart draws its
/// still layers once and only the selection layers again when a selection
/// changes (`VegaLiteInteraction`).
///
/// Another block's highlight (`VegaLiteChart.highlight`) dims marks outside it (`emphasis`).
///
/// A class, not a struct: a Debug build copies a struct `self` into every
/// closure a non-mutating method makes, and those copies of the whole
/// builder were a quarter of a layout. Once `build()` returns, the builder
/// is the interaction's model and is not changed again: a selection redraw
/// draws on a copy (`init(copying:)`), so it is safe to share.
final class VegaLiteLayoutBuilder: @unchecked Sendable {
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
    var front: [Item] = []
    private var markCount = 0
    private var reducedFrom = 0
    private var reducedTo = 0

    /// Row tests for the layers whose conditions read a selection; none
    /// while nothing is selected.
    private var matchers: [Int: VegaLiteSelectionMatcher] = [:]
    /// Per selection layer drawn again, the only rows that can show (`rowsShown`).
    private var shownRows: [Int: [Int]] = [:]
    /// Per layer, the rows another block's highlight holds; nil dims nothing.
    private let highlighted: [Set<Int>?]
    static let dimmedOpacity: CGFloat = 0.25
    /// Layers the interaction hit-tests, and where their marks were drawn.
    private var hitLayers: Set<Int> = []
    private var hits: [Int: [VegaLiteHitIndex.Target]] = [:]
    /// Kept from `build()` so the selection layers draw again on the same
    /// plots: per panel, its scales, its plot and its axes.
    private(set) var finalScales: [VegaLiteScales] = []
    private(set) var finalPlots: [CGRect] = []
    private(set) var finalAxes: [[AxisPlan]] = []
    private var selectionStart: Int?
    /// How each layer reads each channel (`ChannelPlan`), and its own colours.
    private var plans: [[ChannelPlan?]]
    private let markColors: [MarkColors]
    /// The legend of categories whose chips hide series, and its field.
    private(set) var seriesKey: VegaLiteScales.Key?
    private var seriesField: String?
    var legendChips: [VegaLiteInteraction.LegendChip] = []
    static let chipPadding: CGFloat = 7

    init(chart: VegaLiteChart, configuration: RenderConfiguration) {
        self.chart = chart
        theme = configuration.theme
        width = max(configuration.maxWidth, 160)
        fontSize = configuration.fontSize
        plans = Self.channelPlans(chart)
        markColors = Self.markColors(chart, theme: configuration.theme)
        highlighted = chart.layers.map { layer in chart.highlight.flatMap { layer.rowIndex.rows(matching: $0).map(Set.init) } }
    }

    /// A builder that draws the selection layers again on `other`'s plot:
    /// its state after `build()`, with nothing drawn and no hits recorded.
    private init(copying other: VegaLiteLayoutBuilder) {
        chart = other.chart
        theme = other.theme
        width = other.width
        fontSize = other.fontSize
        stacks = other.stacks
        finalScales = other.finalScales
        finalPlots = other.finalPlots
        finalAxes = other.finalAxes
        selectionStart = other.selectionStart
        seriesKey = other.seriesKey
        seriesField = other.seriesField
        plans = other.plans
        markColors = other.markColors
        highlighted = other.highlighted
    }

    /// Fonts by size and weight, made once: a chart asks for one per label.
    static func font(size: CGFloat, bold: Bool = false) -> CTFont {
        let key = FontKey(size: size, bold: bold)
        // CTFont is immutable and thread-safe, though not marked Sendable.
        return fonts.withLockUnchecked { cache in
            if let font = cache[key] { return font }
            let font = CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
            cache[key] = font
            return font
        }
    }

    private struct FontKey: Hashable {
        let size: CGFloat
        let bold: Bool
    }

    private static let fonts = OSAllocatedUnfairLock<[FontKey: CTFont]>(uncheckedState: [:])

    private var labelFont: CTFont { Self.font(size: labelSize) }

    // MARK: Axis model

    struct AxisPlan {
        var key: VegaLiteScales.Key
        var orient: String
        var axis: Spec.Axis
        var title: String?
        var ticks: [VegaLiteValue] = []
        var labels: [String] = []
        /// The tick step of a continuous axis, for its label precision.
        var step: Double?
        var isFirstY = false
        /// A normalized stack's axis: shares, labelled as percentages.
        var isShare = false
    }

    // MARK: Build

    func build() -> VegaLiteLayout {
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
        let grid = PanelGrid(chart: chart, contentWidth: contentWidth)
        let heights = grid.panels.map { resolvedPlotHeight(panel: $0, grid: grid) }
        let provisional = CGRect(x: Axis.outerMargin, y: 0, width: grid.estimatedPlotWidth, height: heights[0])
        let provisionalScales = VegaLiteScales(chart: chart, stacks: stacks, plot: provisional, theme: theme)
        var axes = axisPlans(provisionalScales)
        // The panels each axis draws in.
        var keyPanels: [VegaLiteScales.Key: [Int]] = [:]
        for plan in axes {
            keyPanels[plan.key] = Array(Set(provisionalScales.resolved[plan.key]?.layers.map { chart.layers[$0].panel } ?? [])).sorted()
        }
        // Before the plot is placed only the side columns' label widths, and
        // turned x labels' heights, are read: label just those axes twice.
        // A y axis counts its ticks on its first panel's height.
        for i in axes.indices where axes[i].key.channel == .y || abs(axes[i].axis.labelAngle ?? 0) > 0.01 {
            let height = heights[keyPanels[axes[i].key]?.first ?? 0]
            fillTicks(&axes[i], scales: provisionalScales, plot: CGRect(origin: provisional.origin, size: CGSize(width: provisional.width, height: height)))
        }

        let legends = legendPlans(provisionalScales)
        seriesKey = Self.seriesKey(legends)
        seriesField = seriesKey.flatMap { provisionalScales.resolved[$0]?.defs.first { $0.field != nil }?.field }
        // Scales span every series; stacked bars and areas close up over the
        // shown ones. A pie keeps its hidden slices' gap, so each share stays
        // a share of the whole its label names.
        if !chart.hiddenSeries.isEmpty {
            for (index, layer) in chart.layers.enumerated() where stacks[index] != nil && layer.mark.type != .arc {
                let rows = layer.table.rows
                stacks[index] = VegaLiteStack(layer: layer) { self.isHiddenSeries(index, rows[$0]) }
            }
        }
        // Each column of panels is as wide as the labels its panels show.
        let font = labelFont
        var leftWidths = [CGFloat](repeating: 0, count: grid.columns)
        var rightWidths = [CGFloat](repeating: 0, count: grid.columns)
        for plan in axes where plan.orient == "left" || plan.orient == "right" {
            let widest = plan.labels.map { min(MermaidTextUtils.lineWidth($0, font: font), contentWidth * 0.4) }.max() ?? 0
            for panel in keyPanels[plan.key] ?? [] where showsLabels(plan, panel: panel, grid: grid) {
                let column = grid.column(panel)
                if plan.orient == "left" { leftWidths[column] = max(leftWidths[column], widest) } else { rightWidths[column] = max(rightWidths[column], widest) }
            }
        }
        let sides = zip(leftWidths, rightWidths).reduce(CGFloat(0)) { total, pair in
            total + (pair.0 > 0 ? pair.0 + Axis.yLabelGap : 0) + (pair.1 > 0 ? pair.1 + Axis.yLabelGap : 0)
        }
        let plotWidth = max((contentWidth - sides - CGFloat(grid.columns - 1) * PanelGrid.gap) / CGFloat(grid.columns), 40)
        var plotLefts: [CGFloat] = []
        var columnX = Axis.outerMargin
        for column in 0 ..< grid.columns {
            columnX += leftWidths[column] > 0 ? leftWidths[column] + Axis.yLabelGap : 0
            plotLefts.append(columnX)
            columnX += plotWidth + (rightWidths[column] > 0 ? rightWidths[column] + Axis.yLabelGap : 0) + PanelGrid.gap
        }

        // Legends that asked for the top go above the plot.
        for legend in legends where legend.orient == "top" {
            y = place(legend, at: y) + Axis.legendGap / 2
        }

        // Value-axis titles sit above the plot, left and right: once for the
        // grid when every panel's axis has the same title, else over each panel.
        let gridYTitles = grid.count == 1 || Set(axes.filter { $0.key.channel == .y }.map(\.title)).count <= 1
        let gridXTitle = grid.count == 1 || Set(axes.filter { $0.key.channel == .x }.map(\.title)).count <= 1
        let titleFont = Self.font(size: smallSize)
        var titleRowHeight: CGFloat = 0
        var titledOrients = Set<String>()
        for plan in axes where gridYTitles && (plan.orient == "left" || plan.orient == "right") {
            guard let title = plan.title else { continue }
            if grid.count > 1, !titledOrients.insert(plan.orient).inserted { continue }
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

        // Row by row: each panel's header, its own titles, an x axis on top,
        // the plot, then its x labels and own x title. Panels in a row share
        // the tallest plot.
        let labelLine = labelSize * 1.4
        let xLabelHeight = xLabelBlockHeight(axes.first { $0.orient == "bottom" || $0.orient == "top" })
        let headerHeight = smallSize * 1.4 + 2
        let panelAxes: [[AxisPlan]] = grid.panels.map { panel in
            axes.filter { keyPanels[$0.key]?.contains(panel) == true }.map { plan in
                var plan = plan
                plan.axis.labels = showsLabels(plan, panel: panel, grid: grid)
                return plan
            }
        }
        func ownTitles(_ panel: Int, _ channel: Spec.Channel) -> [AxisPlan] {
            guard channel == .y ? !gridYTitles : !gridXTitle else { return [] }
            return panelAxes[panel].filter { $0.key.channel == channel && $0.title != nil }
        }
        func titleHeight(_ plan: AxisPlan, width: CGFloat) -> CGFloat {
            let wrapped = MermaidTextUtils.wrapTextTruncated(plan.title ?? "", font: titleFont, fontSize: smallSize, maxWidth: width, maxLines: Axis.axisTitleMaxLines)
            return MermaidTextUtils.measureText(wrapped, font: titleFont, fontSize: smallSize).height
        }
        var plots = [CGRect](repeating: .zero, count: grid.count)
        for row in 0 ..< grid.rows {
            let members = grid.panels.filter { grid.row($0) == row }
            var top: CGFloat = 0, bottom: CGFloat = 0, height: CGFloat = 0
            for panel in members {
                var above: CGFloat = chart.panels.indices.contains(panel) && chart.panels[panel].title != nil ? headerHeight : 0
                let yTitles = ownTitles(panel, .y).map { titleHeight($0, width: plotWidth) }
                if let tallest = yTitles.max() { above += tallest + Axis.axisTitleGap }
                if panelAxes[panel].contains(where: { $0.orient == "top" && $0.axis.labels }) { above += xLabelHeight + Axis.xLabelGap }
                var below: CGFloat = panelAxes[panel].contains(where: { $0.orient == "bottom" && $0.axis.labels }) ? Axis.xLabelGap + xLabelHeight : 0
                if let xTitle = ownTitles(panel, .x).first { below += Axis.axisTitleGap + titleHeight(xTitle, width: plotWidth) }
                top = max(top, above)
                bottom = max(bottom, below)
                height = max(height, heights[panel])
            }
            for panel in members {
                var cursor = y
                let left = plotLefts[grid.column(panel)]
                if chart.panels.indices.contains(panel), let title = chart.panels[panel].title {
                    let text = ChartAxisLayout.truncateToWidth(title, maxWidth: plotWidth, font: titleFont)
                    front.append(.text(VegaLiteLayout.Text(string: text, origin: CGPoint(x: left, y: cursor), width: plotWidth, align: .center, fontSize: smallSize, color: theme.foreground), clip: nil))
                    cursor += headerHeight
                }
                for plan in ownTitles(panel, .y) {
                    let isRight = plan.orient == "right"
                    let wrapped = MermaidTextUtils.wrapTextTruncated(plan.title ?? "", font: titleFont, fontSize: smallSize, maxWidth: plotWidth, maxLines: Axis.axisTitleMaxLines)
                    front.append(.text(VegaLiteLayout.Text(string: wrapped, origin: CGPoint(x: left, y: cursor), width: plotWidth, align: isRight ? .right : .left, fontSize: smallSize, color: theme.foregroundDim), clip: nil))
                }
            }
            // Room for marks drawn at the plot's top edge.
            let plotY = y + top + 4
            for panel in members {
                plots[panel] = CGRect(x: plotLefts[grid.column(panel)], y: plotY, width: plotWidth, height: height)
                if let xTitle = ownTitles(panel, .x).first?.title {
                    let labels: CGFloat = panelAxes[panel].contains(where: { $0.orient == "bottom" && $0.axis.labels }) ? Axis.xLabelGap + xLabelHeight : 0
                    let wrapped = MermaidTextUtils.wrapTextTruncated(xTitle, font: titleFont, fontSize: smallSize, maxWidth: plotWidth, maxLines: Axis.axisTitleMaxLines)
                    let origin = CGPoint(x: plots[panel].minX, y: plots[panel].maxY + labels + Axis.axisTitleGap)
                    front.append(.text(VegaLiteLayout.Text(string: wrapped, origin: origin, width: plotWidth, align: .center, fontSize: smallSize, color: theme.foregroundDim), clip: nil))
                }
            }
            y = plotY + height + bottom + (row < grid.rows - 1 ? PanelGrid.gap : 0)
        }

        finalScales = grid.panels.map { provisionalScales.moved(from: provisional, to: plots[$0]) }
        finalPlots = plots
        planScales()
        // Panels are as wide as each other, so x labels the same in each; y
        // kept the ticks of its provisional height.
        for i in axes.indices where axes[i].key.channel != .y {
            let panel = keyPanels[axes[i].key]?.first ?? 0
            fillTicks(&axes[i], scales: finalScales[panel], plot: plots[panel])
        }
        finalAxes = grid.panels.map { panel in
            panelAxes[panel].map { plan in
                var filled = axes.first { $0.key == plan.key } ?? plan
                filled.axis.labels = plan.axis.labels
                return filled
            }
        }

        for panel in grid.panels { drawGrid(finalAxes[panel], scales: finalScales[panel], plot: plots[panel]) }
        selectionStart = chart.layers.firstIndex(where: Self.readsSelections)
        hitLayers = VegaLiteInteraction.hitLayers(chart)
        let stillLayers = chart.layers.indices.prefix { $0 < (selectionStart ?? chart.layers.count) }
        for index in stillLayers { drawLayer(index, scales: scales(index), plot: plot(index)) }
        let stillMarks = marks
        marks = []
        for index in chart.layers.indices.dropFirst(stillLayers.count) { drawLayer(index, scales: scales(index), plot: plot(index)) }
        let selectionMarks = marks
        marks = stillMarks
        for panel in grid.panels {
            for plan in finalAxes[panel] { drawAxis(plan, scales: finalScales[panel], plot: plots[panel], labelLine: labelLine) }
        }

        if gridXTitle, let xTitle = axes.first(where: { $0.orient == "bottom" || $0.orient == "top" })?.title {
            y += Axis.axisTitleGap
            let span = CGRect(x: plots[0].minX, y: 0, width: plots[min(grid.columns, grid.count) - 1].maxX - plots[0].minX, height: 0)
            let wrapped = MermaidTextUtils.wrapTextTruncated(xTitle, font: titleFont, fontSize: smallSize, maxWidth: span.width, maxLines: Axis.axisTitleMaxLines)
            let size = MermaidTextUtils.measureText(wrapped, font: titleFont, fontSize: smallSize)
            front.append(.text(VegaLiteLayout.Text(string: wrapped, origin: CGPoint(x: span.minX, y: y), width: span.width, align: .center, fontSize: smallSize, color: theme.foregroundDim), clip: nil))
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
        let items = header + back + marks + front
        return VegaLiteLayout(
            size: size,
            items: items,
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

    /// The interaction over this layout. From here the builder is its model:
    /// it lets go of the drawn items and hit targets, which the layout and
    /// the interaction now hold.
    private func interaction(size: CGSize) -> VegaLiteInteraction {
        var axes: [Int: VegaLiteHitIndex.Axis] = [:]
        for index in hits.keys { axes[index] = isHorizontal(index) ? .y : .x }
        let drawnHits = hits
        back = []
        marks = []
        front = []
        hits = [:]
        hitLayers = []
        return VegaLiteInteraction(
            model: self, size: size, plots: finalPlots, hits: drawnHits, axes: axes,
            legendChips: legendChips, legendField: seriesField
        )
    }

    // MARK: Series

    /// The row's series: its value on the series legend's channel, or, in a
    /// layer that does not colour by it, the legend field's value (a pie's
    /// labels, a line's points), so a hidden series leaves nothing behind.
    func seriesValue(_ index: Int, _ row: [VegaLiteValue]) -> VegaLiteValue? {
        guard let seriesKey else { return nil }
        for channel in [Spec.Channel.color, .fill, .stroke] where chart.layers[index].encoding[channel] != nil {
            let group = chart.independentScales.contains(channel) ? index : 0
            if VegaLiteScales.Key(channel: channel, group: group) == seriesKey { return read(channel, index, row)?.value }
        }
        guard let seriesField, chart.layers[index].table.column(seriesField) != nil else { return nil }
        return chart.layers[index].table.value(row, seriesField)
    }

    private func isHiddenSeries(_ index: Int, _ row: [VegaLiteValue]) -> Bool {
        guard !chart.hiddenSeries.isEmpty, let value = seriesValue(index, row) else { return false }
        return chart.hiddenSeries.contains(value)
    }

    /// A layer whose categories run down y (horizontal bars) scrubs along y.
    func isHorizontal(_ index: Int) -> Bool {
        func isBand(_ channel: Spec.Channel) -> Bool {
            if case .band(let band)? = scales(index).scale(channel, layer: index)?.scale { return !band.isPoint }
            return false
        }
        return isBand(.y) && !isBand(.x)
    }

    // MARK: Selection layers

    /// The selection layers' marks for `selections`, on the plot `build()`
    /// laid out. Scales do not depend on a selection, so nothing else moves.
    func selectionItems(_ selections: VegaLiteSelections) -> [Item] {
        guard let start = selectionStart, !finalScales.isEmpty else { return [] }
        let builder = VegaLiteLayoutBuilder(copying: self)
        if !selections.isEmpty {
            for (index, layer) in chart.layers.enumerated() where Self.readsSelections(layer) {
                builder.matchers[index] = VegaLiteSelectionMatcher(
                    table: layer.table, selections: selections, nearest: chart.nearestParams, index: layer.rowIndex
                )
            }
        }
        for index in start ..< chart.layers.count {
            builder.shownRows[index] = builder.rowsShown(index)
            builder.drawLayer(index, scales: scales(index), plot: plot(index))
        }
        return builder.marks
    }

    /// A layer drawn row by row whose opacity is zero unless a selection
    /// condition holds (a scrub cursor, a highlight dot) shows only the rows
    /// a condition selects. They come from the layer's index
    /// (`VegaLiteSelectionMatcher.rows`), and only they are drawn again, so a
    /// follower's scrub frame costs a search, whatever its row count.
    /// Nil: any row may show.
    private func rowsShown(_ index: Int) -> [Int]? {
        let layer = chart.layers[index]
        guard layer.mark.type != .line, layer.mark.type != .area,
              let opacity = layer.encoding[.opacity], opacity.field.field == nil, opacity.field.datum == nil,
              opacity.field.value?.finiteNumber == 0, !opacity.conditions.isEmpty else { return nil }
        var shown = Set<Int>()
        for condition in opacity.conditions {
            guard case .param(let name, let empty) = condition.test else { return nil }
            guard let matcher = matchers[index] else {
                if empty { return nil }
                continue
            }
            guard let rows = matcher.rows(name, empty: empty) else { return nil }
            shown.formUnion(rows)
        }
        return shown.sorted()
    }

    /// The rows a draw of layer `index` walks: only those `rowsShown` allows
    /// on a selection redraw, else every row.
    private func drawnRows(_ index: Int) -> DrawnRows {
        DrawnRows(table: chart.layers[index].table, only: shownRows[index])
    }

    // MARK: Hit targets

    private func recordHit(_ index: Int, row: Int, point: CGPoint, rect: CGRect? = nil, sector: VegaLiteHitIndex.Sector? = nil) {
        guard hitLayers.contains(index), point.x.isFinite, point.y.isFinite else { return }
        hits[index, default: []].append(VegaLiteHitIndex.Target(row: row, point: point, rect: rect, sector: sector))
    }

    /// A panel's plot height: its view's `height`, the spec's, a discrete y's
    /// bands, else the phone's default (smaller for a grid of panels).
    private func resolvedPlotHeight(panel: Int, grid: PanelGrid) -> CGFloat {
        let own = chart.panels.indices.contains(panel) ? chart.panels[panel].height : nil
        if let height = own ?? chart.plotHeight, height > 0 { return CGFloat(min(height, 1200)) }
        // Discrete y without a height: Vega-Lite's 20 pt step per band, which a
        // yOffset splits into one 20 pt slot per group. A shared y counts every panel's bands.
        let ownY = chart.panelScales.contains(.y)
        for layer in chart.layers where !ownY || layer.panel == panel {
            if let def = layer.encoding[.y]?.field, def.type?.isDiscrete == true, let field = def.field {
                let count = Set(layer.table.rows.map { layer.table.value($0, field) }).count
                let groups = layer.encoding[.yOffset]?.field.field.map { offset in
                    Set(layer.table.rows.map { layer.table.value($0, offset) }).count
                } ?? 1
                return CGFloat(min(max(count * 20 * groups, 40), 800))
            }
        }
        guard grid.count > 1 else { return Axis.plotHeight(forMaxWidth: width) }
        return min(Axis.plotHeight(forMaxWidth: width), max(90, grid.estimatedPlotWidth * 0.62))
    }

    // MARK: Axes

    private func axisPlans(_ scales: VegaLiteScales) -> [AxisPlan] {
        var plans: [AxisPlan] = []
        var yCount = 0
        let order = { (key: VegaLiteScales.Key) in (key.channel.rawValue, key.group, key.panel) }
        for key in scales.resolved.keys.sorted(by: { order($0) < order($1) }) {
            guard key.channel == .x || key.channel == .y, let resolved = scales.resolved[key],
                  let axis = Self.mergedAxis(resolved.defs) else { continue }
            var orient = axis.orient ?? (key.channel == .x ? "bottom" : "left")
            // A second y of one view goes right; each panel's own y is on the left.
            if key.channel == .y, axis.orient == nil, yCount > 0, key.group != 0 { orient = "right" }
            var plan = AxisPlan(key: key, orient: orient, axis: axis, title: axisTitle(axis.title, resolved.defs))
            plan.isFirstY = key.channel == .y && (yCount == 0 || key.group == 0)
            plan.isShare = resolved.layers.contains { stacks[$0]?.isNormalized == true && stacks[$0]?.measure == key.channel }
            if plan.isShare, plan.axis.format == nil { plan.axis.format = ".0%" }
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
        if def.bin != nil { return "\(name) (binned)" }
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
            step = scale.tickStep(count: count)
            if let values = plan.axis.values {
                ticks = values.map(VegaLiteScales.dateValue)
            } else if let bins = resolved.defs.lazy.compactMap(\.bins).first, bins.step > 0 {
                // A binned axis ticks every bin boundary (Vega's scale `bins`).
                let count = Int(((bins.stop - bins.start) / bins.step).rounded())
                ticks = (0 ... max(count, 0)).map { .number(bins.start + Double($0) * bins.step) }
                step = bins.step
            } else {
                ticks = scale.ticks(count: count).map { .number($0) }
            }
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

    private func drawGrid(_ axes: [AxisPlan], scales: VegaLiteScales, plot: CGRect) {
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

    private func drawAxis(_ plan: AxisPlan, scales: VegaLiteScales, plot: CGRect, labelLine: CGFloat) {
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

// MARK: - Marks

extension VegaLiteLayoutBuilder {
    /// A channel's def and value for one row, after its conditions. A param
    /// test reads the selections the layer was drawn for (none in `build()`).
    private func effective(_ channel: Spec.Channel, _ index: Int, _ row: [VegaLiteValue]) -> (def: Spec.FieldDef, value: VegaLiteValue)? {
        // Reads the one channel; copying the whole layer per call dominated a chart's layout.
        guard let channelDef = chart.layers[index].encoding[channel] else { return nil }
        var def = channelDef.field
        for condition in channelDef.conditions {
            let holds: Bool = switch condition.test {
            case .param(let name, let empty): matchers[index]?.test(name, empty: empty, row: row) ?? empty
            case .expression(let expression): expression.evaluate(chart.layers[index].table.lookup(row)).truthy
            }
            if holds {
                def = condition.def
                break
            }
        }
        if let field = def.field { return (def, chart.layers[index].table.value(row, field)) }
        if let datum = def.datum { return (def, datum) }
        if let value = def.value { return (def, value) }
        return nil
    }

    /// How one layer reads one channel, worked out once per layout: a row
    /// then reads its column, or the constant, with no encoding lookup and no
    /// copy of the field definition. Channels with conditions go through
    /// `effective`, which tests them row by row.
    struct ChannelPlan {
        var column: Int?
        var hasField = false
        var constant: VegaLiteValue?
        var isLiteral = false
        var isTemporal = false
        var hasConditions = false
        /// The final scale this channel draws with, once the plot is placed.
        var scale: VegaLiteScales.Scale?
    }

    /// One plan per layer and channel, by `Channel.ordinal`.
    static func channelPlans(_ chart: VegaLiteChart) -> [[ChannelPlan?]] {
        chart.layers.map { layer in
            var plans = [ChannelPlan?](repeating: nil, count: Spec.Channel.allCases.count)
            for (channel, channelDef) in layer.encoding {
                let def = channelDef.field
                var plan = ChannelPlan(hasConditions: !channelDef.conditions.isEmpty)
                plan.isTemporal = def.type == .temporal
                if let field = def.field {
                    plan.hasField = true
                    plan.column = layer.table.column(field)
                } else if let datum = def.datum {
                    plan.constant = datum
                } else if let value = def.value {
                    plan.constant = value
                    plan.isLiteral = true
                }
                plans[Int(channel.ordinal)] = plan
            }
            return plans
        }
    }

    /// Gives every plan its panel's final scale, so a mark reads it by index.
    func planScales() {
        for index in plans.indices {
            let panelScales = scales(index)
            for channel in Spec.Channel.allCases where plans[index][Int(channel.ordinal)] != nil {
                plans[index][Int(channel.ordinal)]?.scale = panelScales.scale(channel, layer: index)?.scale
            }
        }
    }

    /// A channel's value for one row: whether it is a literal (`value`, not
    /// a field or datum), whether it is a date, and the scale it draws with.
    /// A struct, not a tuple: a Debug build looks a tuple's type up per call.
    struct Read {
        var value: VegaLiteValue
        var isLiteral: Bool
        var isTemporal: Bool
        var scale: VegaLiteScales.Scale?
    }

    private func read(_ channel: Spec.Channel, _ index: Int, _ row: [VegaLiteValue]) -> Read? {
        guard let plan = plans[index][Int(channel.ordinal)] else { return nil }
        if plan.hasConditions {
            guard let (def, value) = effective(channel, index, row) else { return nil }
            return Read(value: value, isLiteral: def.field == nil && def.datum == nil, isTemporal: def.type == .temporal, scale: plan.scale)
        }
        if plan.hasField {
            let value = plan.column.map { $0 < row.count ? row[$0] : .null } ?? .null
            return Read(value: value, isLiteral: false, isTemporal: plan.isTemporal, scale: plan.scale)
        }
        guard let constant = plan.constant else { return nil }
        return Read(value: constant, isLiteral: plan.isLiteral, isTemporal: plan.isTemporal, scale: plan.scale)
    }

    private func position(_ channel: Spec.Channel, _ index: Int, _ row: [VegaLiteValue], scales: VegaLiteScales, plot: CGRect) -> CGFloat? {
        guard let read = read(channel, index, row) else { return nil }
        if read.isLiteral {
            // A pixel value inside the plot.
            let isX = channel == .x || channel == .x2
            if case .string(let text) = read.value { return text == "width" ? plot.maxX : (text == "height" ? plot.maxY : nil) }
            guard let n = read.value.finiteNumber else { return nil }
            return (isX ? plot.minX : plot.minY) + CGFloat(n)
        }
        let source = read.isTemporal ? VegaLiteScales.dateValue(read.value) : read.value
        return (read.scale ?? scales.scale(channel, layer: index)?.scale)?.position(source)
    }

    private func band(_ channel: Spec.Channel, _ index: Int, _ row: [VegaLiteValue], scales: VegaLiteScales) -> (start: CGFloat, width: CGFloat)? {
        guard let read = read(channel, index, row),
              case .band(let band)? = read.scale ?? scales.scale(channel, layer: index)?.scale, !band.isPoint,
              let start = band.start(read.value) else { return nil }
        return (CGFloat(start), CGFloat(band.bandwidth))
    }

    func colors(_ index: Int, _ row: [VegaLiteValue], scales: VegaLiteScales) -> (fill: CGColor, stroke: CGColor) {
        func resolve(_ channel: Spec.Channel) -> CGColor? {
            guard let read = read(channel, index, row) else { return nil }
            if read.isLiteral { return VegaLiteColor(css: read.value.string)?.cgColor }
            return (read.scale ?? scales.scale(channel, layer: index)?.scale)?.color(read.value)
        }
        let own = markColors[index]
        let base = resolve(.color) ?? own.color
        let fill = resolve(.fill) ?? own.fill ?? base
        let stroke = resolve(.stroke) ?? own.stroke ?? base
        return (fill, stroke)
    }

    /// A layer's own colours, parsed once: `mark.color` (else the theme's
    /// default for the mark), `fill` and `stroke`.
    struct MarkColors {
        var color: CGColor
        var fill: CGColor?
        var stroke: CGColor?
    }

    static func markColors(_ chart: VegaLiteChart, theme: RenderTheme) -> [MarkColors] {
        chart.layers.map { layer in
            let mark = layer.mark
            let defaultColor: CGColor = switch mark.type {
            case .rule, .text: theme.foreground
            default: theme.accentBlue
            }
            return MarkColors(
                color: mark.color.flatMap { VegaLiteColor(css: $0)?.cgColor } ?? defaultColor,
                fill: mark.fill.flatMap { VegaLiteColor(css: $0)?.cgColor },
                stroke: mark.stroke.flatMap { VegaLiteColor(css: $0)?.cgColor }
            )
        }
    }

    private func number(_ channel: Spec.Channel, _ index: Int, _ row: [VegaLiteValue], scales: VegaLiteScales) -> Double? {
        guard let read = read(channel, index, row) else { return nil }
        if read.isLiteral { return read.value.finiteNumber }
        return (read.scale ?? scales.scale(channel, layer: index)?.scale)?.number(read.value)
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
        guard let read = read(channel, index, row) else { return nil }
        if read.isLiteral {
            return read.value.finiteNumber.map { .band(start: parent.start + CGFloat($0), width: parent.width) }
        }
        guard case .band(let band)? = read.scale ?? scales.scale(channel, layer: index)?.scale else { return nil }
        guard let start = band.start(read.value) else { return .empty }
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
    private func skipsHidden(_ index: Int, _ row: [VegaLiteValue], scales: VegaLiteScales) -> Bool {
        if isHiddenSeries(index, row) { return true }
        return !hitLayers.contains(index) && opacity(index, row, scales: scales) <= 0.001
    }

    /// The opacity share a mark of `rows` (a line's: its series) keeps: all unless a highlight holds none.
    private func emphasis(_ index: Int, _ rows: some Sequence<Int>) -> CGFloat {
        highlighted[index].map { held in rows.contains(where: held.contains) ? 1 : Self.dimmedOpacity } ?? 1
    }

    private func faded(_ color: CGColor, _ opacity: CGFloat) -> CGColor {
        color.copy(alpha: color.alpha * opacity) ?? color
    }

    private func drawLayer(_ index: Int, scales: VegaLiteScales, plot: CGRect) {
        let layer = chart.layers[index]
        let clip: CGRect? = layer.mark.clip ? plot : nil
        switch layer.mark.type {
        case .bar, .rect: drawBars(index, scales: scales, plot: plot, clip: clip)
        case .line, .area: drawLines(index, scales: scales, plot: plot, clip: clip)
        case .rule: drawRules(index, scales: scales, plot: plot, clip: clip)
        case .tick: drawTicks(index, scales: scales, plot: plot, clip: clip)
        case .point, .circle, .square: drawPoints(index, scales: scales, plot: plot, clip: clip)
        case .text: drawTexts(index, scales: scales, plot: plot, clip: clip)
        case .arc: drawArcs(index, plot: plot, scales: scales, clip: clip)
        }
    }

    /// A row's slice of the ring: its stacked theta as angles clockwise from
    /// twelve o'clock, as Vega-Lite's theta scale maps [0, total] onto a turn.
    /// Unstacked, each row sweeps from zero to its share of the largest.
    private func angles(_ index: Int, row r: Int) -> (start: CGFloat, end: CGFloat)? {
        let layer = chart.layers[index]
        if let stack = stacks[index], stack.measure == .theta {
            let total = stack.top
            guard total > 0, let a = stack.starts[r], let e = stack.ends[r] else { return nil }
            return (CGFloat(a / total) * 2 * .pi, CGFloat(e / total) * 2 * .pi)
        }
        guard let field = layer.encoding[.theta]?.field.field else { return nil }
        let values = layer.table.rows.compactMap { layer.table.value($0, field).finiteNumber }
        guard let largest = values.max(), largest > 0,
              let value = layer.table.value(layer.table.rows[r], field).finiteNumber else { return nil }
        return (0, CGFloat(value / largest) * 2 * .pi)
    }

    private func ringRadius(_ index: Int, plot: CGRect) -> CGFloat {
        chart.layers[index].mark.outerRadius.map { CGFloat($0) } ?? min(plot.width, plot.height) / 2
    }

    /// The point `radius` from the plot's centre at `angle` (clockwise from twelve o'clock).
    private static func polar(_ plot: CGRect, radius: CGFloat, angle: CGFloat) -> CGPoint {
        CGPoint(x: plot.midX + radius * sin(angle), y: plot.midY - radius * cos(angle))
    }

    private func drawArcs(_ index: Int, plot: CGRect, scales: VegaLiteScales, clip: CGRect?) {
        let radius = ringRadius(index, plot: plot)
        let center = CGPoint(x: plot.midX, y: plot.midY)
        for (r, row) in drawnRows(index) {
            if skipsHidden(index, row, scales: scales) { continue }
            guard let (start, end) = angles(index, row: r), end - start > 0.0001 else { continue }
            let sector = VegaLiteHitIndex.Sector(center: center, radius: radius, start: start, end: end)
            recordHit(index, row: r, point: Self.polar(plot, radius: radius * 0.6, angle: (start + end) / 2), sector: sector)
            let alpha = opacity(index, row, scales: scales) * emphasis(index, CollectionOfOne(r))
            guard alpha > 0.001 else { continue }
            let (fill, _) = colors(index, row, scales: scales)
            marks.append(.sector(sector, fill: faded(fill, alpha), clip: clip))
            markCount += 1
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

    private func drawBars(_ index: Int, scales: VegaLiteScales, plot: CGRect, clip: CGRect?) {
        let layer = chart.layers[index]
        let mark = layer.mark
        let stack = stacks[index]
        let xBand = scales.scale(.x, layer: index).map { if case .band(let b) = $0.scale { !b.isPoint } else { false } } ?? false
        let yBand = scales.scale(.y, layer: index).map { if case .band(let b) = $0.scale { !b.isPoint } else { false } } ?? false
        // A binned x spans its bins with an x2 and still stands up (Vega-Lite's orient).
        let binnedX = layer.encoding[.x]?.field.bins != nil, binnedY = layer.encoding[.y]?.field.bins != nil
        let horizontal = mark.type == .bar && !binnedX
            && (yBand || binnedY || (layer.encoding[.x2] != nil && layer.encoding[.y2] == nil && !xBand))
            && !(xBand && !yBand)
        let continuousThickness: CGFloat = {
            let length = horizontal ? plot.height : plot.width
            return min(max(length / CGFloat(max(layer.table.count, 1)) * 0.7, 1), 24)
        }()
        for (r, row) in drawnRows(index) {
            if skipsHidden(index, row, scales: scales) { continue }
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
            var rect = CGRect(x: min(xr.0, xr.1), y: min(yr.0, yr.1), width: abs(xr.1 - xr.0), height: abs(yr.1 - yr.0))
            // Vega-Lite's `binSpacing`: a point between neighbouring bins.
            if binnedX, rect.width > 1.25 { rect = rect.insetBy(dx: 0.5, dy: 0) }
            if binnedY, rect.height > 1.25 { rect = rect.insetBy(dx: 0, dy: 0.5) }
            guard rect.width.isFinite, rect.height.isFinite, rect.width > 0.01 || rect.height > 0.01 else { continue }
            recordHit(index, row: r, point: CGPoint(x: rect.midX, y: rect.midY), rect: rect)
            let alpha = opacity(index, row, scales: scales) * emphasis(index, CollectionOfOne(r))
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

    private func drawLines(_ index: Int, scales: VegaLiteScales, plot: CGRect, clip: CGRect?) {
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
            guard let members = series[key], let firstRow = members.first.map({ table.rows[$0] }),
                  !isHiddenSeries(index, firstRow) else { continue }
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
            let alpha = opacity(index, firstRow, scales: scales) * emphasis(index, members)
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

    private func drawRules(_ index: Int, scales: VegaLiteScales, plot: CGRect, clip: CGRect?) {
        let layer = chart.layers[index]
        let mark = layer.mark
        let enc = layer.encoding
        for (r, row) in drawnRows(index) {
            if skipsHidden(index, row, scales: scales) { continue }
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
            let alpha = opacity(index, row, scales: scales) * emphasis(index, CollectionOfOne(r))
            guard alpha > 0.001, a != b else { continue }
            let (_, stroke) = colors(index, row, scales: scales)
            let width = number(.strokeWidth, index, row, scales: scales) ?? mark.strokeWidth ?? 1
            marks.append(.segment(a, b, stroke: faded(stroke, alpha), width: CGFloat(width), dash: (mark.strokeDash ?? []).map { CGFloat($0) }, clip: clip))
            markCount += 1
        }
    }

    private func drawPoints(_ index: Int, scales: VegaLiteScales, plot: CGRect, clip: CGRect?) {
        let layer = chart.layers[index]
        let mark = layer.mark
        let filled = mark.filled ?? (mark.type == .circle || mark.type == .square)
        let defaultShape = mark.type == .square ? "square" : "circle"
        for (r, row) in drawnRows(index) {
            if skipsHidden(index, row, scales: scales) { continue }
            let x = position(.x, index, row, scales: scales, plot: plot) ?? (layer.encoding[.x] == nil ? plot.midX : nil)
            let y = position(.y, index, row, scales: scales, plot: plot) ?? (layer.encoding[.y] == nil ? plot.midY : nil)
            guard let x, let y else { continue }
            recordHit(index, row: r, point: CGPoint(x: x, y: y))
            let alpha = opacity(index, row, scales: scales) * emphasis(index, CollectionOfOne(r))
            guard alpha > 0.001 else { continue }
            let area = number(.size, index, row, scales: scales) ?? mark.size ?? 30
            let radius = CGFloat((max(area, 1) / Double.pi).squareRoot())
            let (fill, stroke) = colors(index, row, scales: scales)
            let shape = effective(.shape, index, row).map(\.value.string) ?? mark.shape ?? defaultShape
            // One fill per mark: a single path of thousands of circles is 23× slower.
            marks.append(.symbol(
                CGPoint(x: x, y: y), radius: radius, shape: shape,
                fill: filled ? faded(fill, alpha) : nil,
                stroke: filled ? nil : (faded(stroke, alpha), CGFloat(mark.strokeWidth ?? 2)), clip: clip
            ))
            markCount += 1
        }
    }

    /// Ticks: a short bar across the measure axis, `thickness` wide (1) and
    /// `size` long (three quarters of a category's step, else 15), as
    /// Vega-Lite draws them. A tick is vertical unless only y measures (or its
    /// mark says horizontal).
    private func drawTicks(_ index: Int, scales: VegaLiteScales, plot: CGRect, clip: CGRect?) {
        let layer = chart.layers[index]
        let mark = layer.mark
        func measures(_ channel: Spec.Channel) -> Bool {
            guard let def = layer.encoding[channel]?.field else { return false }
            return def.type == .quantitative && def.bins == nil
        }
        let vertical = mark.orient.map { $0 != "horizontal" }
            ?? (measures(.x) || !measures(.y) && layer.encoding[.y]?.field.type != .temporal)
        let thickness = CGFloat(mark.thickness ?? 1)
        for (r, row) in drawnRows(index) {
            if skipsHidden(index, row, scales: scales) { continue }
            let across: Spec.Channel = vertical ? .y : .x
            let length: CGFloat
            if let size = number(.size, index, row, scales: scales) ?? mark.size {
                length = CGFloat(size)
            } else if case .band(let categories)? = scales.scale(across, layer: index)?.scale {
                length = CGFloat(categories.step) * 0.75
            } else {
                length = 15
            }
            let x = position(.x, index, row, scales: scales, plot: plot) ?? (layer.encoding[.x] == nil ? plot.midX : nil)
            let y = position(.y, index, row, scales: scales, plot: plot) ?? (layer.encoding[.y] == nil ? plot.midY : nil)
            guard let x, let y else { continue }
            let rect = vertical
                ? CGRect(x: x - thickness / 2, y: y - length / 2, width: thickness, height: length)
                : CGRect(x: x - length / 2, y: y - thickness / 2, width: length, height: thickness)
            recordHit(index, row: r, point: CGPoint(x: x, y: y), rect: rect)
            let alpha = opacity(index, row, scales: scales) * emphasis(index, CollectionOfOne(r))
            guard alpha > 0.001 else { continue }
            let (fill, _) = colors(index, row, scales: scales)
            marks.append(.rect(rect, fill: faded(fill, alpha), stroke: nil, lineWidth: 0, corners: .init(), clip: clip))
            markCount += 1
        }
    }

    private func drawTexts(_ index: Int, scales: VegaLiteScales, plot: CGRect, clip: CGRect?) {
        let layer = chart.layers[index]
        let mark = layer.mark
        // What every row shares, read once.
        let hasX = layer.encoding[.x] != nil, hasY = layer.encoding[.y] != nil, onRing = layer.encoding[.theta] != nil
        let bold = mark.fontWeight == "bold" || (Int(mark.fontWeight ?? "") ?? 0) >= 600
        for (r, row) in drawnRows(index) {
            if skipsHidden(index, row, scales: scales) { continue }
            var x = position(.x, index, row, scales: scales, plot: plot) ?? (hasX ? nil : plot.midX)
            var y = position(.y, index, row, scales: scales, plot: plot) ?? (hasY ? nil : plot.midY)
            // A label on a ring sits at its slice's middle, `radius` out.
            if onRing {
                guard let (start, end) = angles(index, row: r) else { continue }
                let point = Self.polar(plot, radius: CGFloat(mark.radius ?? 0), angle: (start + end) / 2)
                (x, y) = (point.x, point.y)
            }
            guard let x, let y else { continue }
            recordHit(index, row: r, point: CGPoint(x: x, y: y))
            let alpha = opacity(index, row, scales: scales) * emphasis(index, CollectionOfOne(r))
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
            let font = Self.font(size: size, bold: bold)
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

    func textValue(_ value: VegaLiteValue, def: Spec.FieldDef) -> String {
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

/// The rows one draw walks, with their indexes: every row of the table, or
/// only `only` (ascending), so a selection redraw skips the rest unread.
private struct DrawnRows: Sequence {
    let table: VegaLiteTable
    let only: [Int]?

    struct Iterator: IteratorProtocol {
        let rows: [[VegaLiteValue]]
        let only: [Int]?
        var position = 0

        mutating func next() -> (Int, [VegaLiteValue])? {
            let count = only?.count ?? rows.count
            guard position < count else { return nil }
            let row = only?[position] ?? position
            position += 1
            return (row, rows[row])
        }
    }

    func makeIterator() -> Iterator {
        Iterator(rows: table.rows, only: only)
    }
}
