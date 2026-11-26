import CoreGraphics
import CoreText
import Foundation

/// Renderer for Mermaid `xychart` / `xychart-beta` diagrams.
///
/// Phone-first Core Graphics chart: data is the hero, chrome stays quiet.
/// Layout bag is `MermaidFlowchartRenderer.FlowchartLayout` with
/// `customDraw` / `customSize`, same pattern as pie and gantt.
///
/// - Stay within `maxWidth`. Title and axis titles wrap/truncate.
/// - Official `horizontal` swaps the visual axes: categories on the left,
///   numeric values along the top, bars grow sideways.
/// - Leftover orientations become a visible placeholder.
/// - Labels skip rather than overlap and legends wrap (`ChartAxisLayout`).
/// - Values outside the declared y-range clip; they do not expand layout.
/// - Bars grow from the zero-adjacent edge (never invert from yMin).
/// - Bars draw behind lines. Legend only for named series.
/// - Theme tokens only: foreground / foregroundDim / background / accents.
enum MermaidXYChartRenderer {

    // MARK: - Layout constants (shared rhythm and label rules in ChartAxisLayout)

    private typealias Axis = ChartAxisLayout
    private static let barCornerRadius: CGFloat = 3
    private static let barSlotFraction: CGFloat = 0.56
    private static let lineWidth: CGFloat = 2
    private static let pointRadius: CGFloat = 3

    // MARK: - Public entry point

    nonisolated static func layout(
        _ diagram: XYChartDiagram,
        configuration: RenderConfiguration
    ) -> MermaidFlowchartRenderer.FlowchartLayout {
        let theme = configuration.theme
        let fontSize = configuration.fontSize

        if case .unsupported(let token) = diagram.orientation {
            return MermaidFlowchartRenderer().placeholderLayout(
                text: "Unsupported XY chart orientation: \(token)",
                configuration: configuration
            )
        }

        let prepared = prepare(diagram)
        guard !prepared.categories.isEmpty, !prepared.series.isEmpty else {
            return MermaidFlowchartRenderer().placeholderLayout(
                text: "Empty XY chart",
                configuration: configuration
            )
        }

        if diagram.orientation == .horizontal {
            return layoutHorizontal(
                diagram,
                prepared: prepared,
                configuration: configuration
            )
        }

        let maxWidth = max(configuration.maxWidth, 1)
        let contentWidth = max(maxWidth - Axis.outerMargin * 2, 40)
        let labelFont = CTFontCreateWithName("Helvetica" as CFString, fontSize * 0.75, nil)

        var y: CGFloat = Axis.outerMargin
        var nodePositions: [String: CGRect] = [:]
        var nodeLabels: [String: String] = [:]

        layoutHeader(
            diagram, prepared: prepared, fontSize: fontSize, contentWidth: contentWidth,
            y: &y, nodePositions: &nodePositions, nodeLabels: &nodeLabels
        )

        let yTicks = niceTicks(min: prepared.yMin, max: prepared.yMax)
        let yTickLabels = yTicks.map { formatAxisNumber($0) }
        let yLabelWidth = yTickLabels.reduce(CGFloat(0)) { widest, label in
            max(widest, MermaidTextUtils.lineWidth(label, font: labelFont))
        }
        let plotLeft = Axis.outerMargin + yLabelWidth + Axis.yLabelGap
        let plotWidth = max(maxWidth - plotLeft - Axis.outerMargin, 40)
        let plotHeight = Axis.plotHeight(forMaxWidth: maxWidth)
        let plotTop = y
        let plotRect = CGRect(x: plotLeft, y: plotTop, width: plotWidth, height: plotHeight)
        nodePositions["plot"] = plotRect
        nodePositions["yAxis"] = CGRect(
            x: Axis.outerMargin,
            y: plotTop,
            width: yLabelWidth,
            height: plotHeight
        )
        let yTickHeight = fontSize * 0.75 * 1.4
        // A tick whose label would land on the one above it is dropped, the way the x labels skip:
        // a chart ending at 42 painted its own max on top of the 40 tick below it.
        let shownY = Axis.shownYTickIndices(
            positions: yTicks.map { yPosition($0, min: prepared.yMin, max: prepared.yMax, plot: plotRect) },
            labelHeight: yTickHeight
        )
        for index in shownY {
            let label = yTickLabels[index]
            let width = MermaidTextUtils.lineWidth(label, font: labelFont)
            let tickY = yPosition(
                yTicks[index], min: prepared.yMin, max: prepared.yMax, plot: plotRect
            )
            nodeLabels["$y-\(index)"] = label
            nodePositions["y-\(index)"] = CGRect(
                x: Axis.outerMargin + yLabelWidth - width,
                y: tickY - yTickHeight / 2,
                width: width,
                height: yTickHeight
            )
        }
        y = plotRect.maxY + Axis.xLabelGap

        let slotWidth = plotWidth / CGFloat(prepared.categories.count)
        let xLabelSizes = prepared.categories.map { label in
            MermaidTextUtils.lineWidth(label, font: labelFont)
        }
        let slotCenters = prepared.categories.indices.map { index in
            plotLeft + (CGFloat(index) + 0.5) * slotWidth
        }
        let shownX = Axis.xLabelsToShow(
            labels: prepared.categories,
            widths: xLabelSizes,
            slotCenters: slotCenters,
            minGap: Axis.xLabelMinGap,
            maxWidth: maxWidth,
            font: labelFont
        )
        let xLabelHeight = fontSize * 0.75 * 1.4
        for item in shownX {
            nodeLabels["$x-\(item.index)"] = item.text
            nodePositions["x-\(item.index)"] = CGRect(
                x: item.x,
                y: y,
                width: item.width,
                height: xLabelHeight
            )
        }
        nodeLabels["$xLabels"] = shownX.map(\.text).joined(separator: "\n")
        nodePositions["xAxis"] = CGRect(
            x: plotLeft, y: y, width: plotWidth, height: xLabelHeight
        )
        y += xLabelHeight

        let legendRows = layoutFooter(
            prepared: prepared, fontSize: fontSize, plotLeft: plotLeft, plotWidth: plotWidth,
            contentWidth: contentWidth, y: &y, nodePositions: &nodePositions, nodeLabels: &nodeLabels
        )

        let size = CGSize(width: maxWidth, height: y + Axis.outerMargin)

        let chrome = Chrome(nodePositions: nodePositions, nodeLabels: nodeLabels, legendRows: legendRows)
        let capturedColors = seriesColors(theme: theme)
        let capturedPrepared = prepared
        let capturedYTicks = yTicks
        let capturedYTickLabels = yTickLabels
        let capturedShownYTicks = shownY
        // The grid follows the labels it belongs to, so a dropped tick leaves no stray line.
        let capturedGridTicks = shownY.map { yTicks[$0] }
        let capturedShownX = shownX
        let capturedSlotCenters = slotCenters
        let capturedSlotWidth = slotWidth

        let customDraw: @Sendable (CGContext, CGPoint) -> Void = { ctx, origin in
            let ox = origin.x
            let oy = origin.y

            drawHeader(chrome, origin: origin, fontSize: fontSize, theme: theme, in: ctx)

            let plot = plotRect.offsetBy(dx: ox, dy: oy)
            drawGridAndAxes(
                ctx: ctx,
                plot: plot,
                yTicks: capturedGridTicks,
                yMin: capturedPrepared.yMin,
                yMax: capturedPrepared.yMax,
                theme: theme
            )

            let labelFontLocal = CTFontCreateWithName("Helvetica" as CFString, fontSize * 0.75, nil)
            for index in capturedShownYTicks {
                let tick = capturedYTicks[index]
                let label = capturedYTickLabels[index]
                let tickY = yPosition(
                    tick, min: capturedPrepared.yMin, max: capturedPrepared.yMax, plot: plot
                )
                let labelSize = MermaidTextUtils.measureText(
                    label, font: labelFontLocal, fontSize: fontSize * 0.75
                )
                let labelWidth = MermaidTextUtils.lineWidth(label, font: labelFontLocal)
                MermaidTextUtils.drawText(
                    label,
                    at: CGPoint(
                        x: ox + Axis.outerMargin + yLabelWidth - labelWidth,
                        y: tickY - labelSize.height / 2
                    ),
                    width: labelWidth,
                    font: labelFontLocal,
                    fontSize: fontSize * 0.75,
                    foregroundColor: theme.foregroundDim,
                    alignment: .left,
                    in: ctx
                )
            }

            let bars = capturedPrepared.series.enumerated().filter { $0.element.kind == .bar }
            let barCount = max(bars.count, 1)
            let groupWidth = capturedSlotWidth * barSlotFraction
            let singleBarWidth = groupWidth / CGFloat(barCount)
            for (groupIndex, item) in bars.enumerated() {
                let color = capturedColors[item.offset % capturedColors.count]
                for (categoryIndex, value) in item.element.values.enumerated()
                where categoryIndex < capturedPrepared.categories.count {
                    let center = ox + capturedSlotCenters[categoryIndex]
                    let groupLeft = center - groupWidth / 2
                    let barX = groupLeft + CGFloat(groupIndex) * singleBarWidth
                    let barRect = barRectForValue(
                        value,
                        x: barX,
                        width: max(singleBarWidth - 1, 1),
                        yMin: capturedPrepared.yMin,
                        yMax: capturedPrepared.yMax,
                        plot: plot
                    )
                    guard barRect.height > 0.5 else { continue }
                    fillBar(barRect, color: color, in: ctx)
                }
            }

            let lines = capturedPrepared.series.enumerated().filter { $0.element.kind == .line }
            for item in lines {
                let color = capturedColors[item.offset % capturedColors.count]
                var points: [CGPoint] = []
                for (categoryIndex, value) in item.element.values.enumerated()
                where categoryIndex < capturedPrepared.categories.count {
                    let x = ox + capturedSlotCenters[categoryIndex]
                    let yPoint = yPosition(
                        value, min: capturedPrepared.yMin, max: capturedPrepared.yMax, plot: plot
                    )
                    points.append(CGPoint(x: x, y: yPoint))
                }
                strokeLineSeries(points, color: color, theme: theme, in: ctx)
            }

            for item in capturedShownX {
                MermaidTextUtils.drawText(
                    item.text,
                    at: CGPoint(
                        x: ox + item.x,
                        y: oy + plotRect.maxY + Axis.xLabelGap
                    ),
                    width: item.width,
                    font: labelFontLocal,
                    fontSize: fontSize * 0.75,
                    foregroundColor: theme.foregroundDim,
                    alignment: .center,
                    in: ctx
                )
            }

            drawFooter(chrome, origin: origin, colors: capturedColors, fontSize: fontSize, theme: theme, in: ctx)
        }

        return .custom(
            size: size,
            nodePositions: nodePositions,
            nodeLabels: nodeLabels,
            configuration: configuration,
            draw: customDraw
        )
    }

    /// Official horizontal orientation: categorical x-axis on the left,
    /// numeric y-axis along the top, bars grow sideways from the
    /// zero-adjacent edge.
    private static func layoutHorizontal(
        _ diagram: XYChartDiagram,
        prepared: PreparedChart,
        configuration: RenderConfiguration
    ) -> MermaidFlowchartRenderer.FlowchartLayout {
        let theme = configuration.theme
        let fontSize = configuration.fontSize
        let maxWidth = max(configuration.maxWidth, 1)
        let contentWidth = max(maxWidth - Axis.outerMargin * 2, 40)
        let labelFont = CTFontCreateWithName("Helvetica" as CFString, fontSize * 0.75, nil)

        var y: CGFloat = Axis.outerMargin
        var nodePositions: [String: CGRect] = [:]
        var nodeLabels: [String: String] = [:]

        layoutHeader(
            diagram, prepared: prepared, fontSize: fontSize, contentWidth: contentWidth,
            y: &y, nodePositions: &nodePositions, nodeLabels: &nodeLabels
        )

        let rawCategoryWidths = prepared.categories.map { MermaidTextUtils.lineWidth($0, font: labelFont) }
        let categoryCol = min(
            max(rawCategoryWidths.max() ?? 20, 20),
            max(contentWidth * 0.36, 40)
        )
        let plotLeft = Axis.outerMargin + categoryCol + Axis.yLabelGap
        let plotWidth = max(maxWidth - plotLeft - Axis.outerMargin, 40)
        let rowHeight = max(fontSize * 1.8, 24)
        let plotHeight = max(CGFloat(prepared.categories.count) * rowHeight, 80)

        let yTickHeight = fontSize * 0.75 * 1.4
        let yTicks = niceTicks(min: prepared.yMin, max: prepared.yMax)
        let yTickLabels = yTicks.map { formatAxisNumber($0) }
        let yTickWidths = yTickLabels.map { MermaidTextUtils.lineWidth($0, font: labelFont) }
        let tickCenters = yTicks.map { tick in
            xPosition(tick, min: prepared.yMin, max: prepared.yMax, plot: CGRect(
                x: plotLeft, y: 0, width: plotWidth, height: 1
            ))
        }
        let shownY = Axis.xLabelsToShow(
            labels: yTickLabels,
            widths: yTickWidths,
            slotCenters: tickCenters,
            minGap: Axis.xLabelMinGap,
            maxWidth: maxWidth,
            font: labelFont
        )
        for item in shownY {
            nodeLabels["$y-\(item.index)"] = item.text
            nodePositions["y-\(item.index)"] = CGRect(
                x: item.x,
                y: y,
                width: item.width,
                height: yTickHeight
            )
        }
        nodePositions["yAxis"] = CGRect(
            x: plotLeft, y: y, width: plotWidth, height: yTickHeight
        )
        y += yTickHeight + Axis.xLabelGap

        let plotTop = y
        let plotRect = CGRect(x: plotLeft, y: plotTop, width: plotWidth, height: plotHeight)
        nodePositions["plot"] = plotRect

        let slotHeight = plotHeight / CGFloat(max(prepared.categories.count, 1))
        let slotCenters = prepared.categories.indices.map { index in
            plotTop + (CGFloat(index) + 0.5) * slotHeight
        }
        let xLabelHeight = fontSize * 0.75 * 1.4
        for (index, label) in prepared.categories.enumerated() {
            let text = Axis.truncateToWidth(label, maxWidth: categoryCol, font: labelFont)
            let width = min(MermaidTextUtils.lineWidth(text, font: labelFont), categoryCol)
            nodeLabels["$x-\(index)"] = text
            nodePositions["x-\(index)"] = CGRect(
                x: Axis.outerMargin + categoryCol - width,
                y: slotCenters[index] - xLabelHeight / 2,
                width: width,
                height: xLabelHeight
            )
        }
        nodeLabels["$xLabels"] = prepared.categories.joined(separator: "\n")
        nodePositions["xAxis"] = CGRect(
            x: Axis.outerMargin, y: plotTop, width: categoryCol, height: plotHeight
        )
        y = plotRect.maxY

        let legendRows = layoutFooter(
            prepared: prepared, fontSize: fontSize, plotLeft: plotLeft, plotWidth: plotWidth,
            contentWidth: contentWidth, y: &y, nodePositions: &nodePositions, nodeLabels: &nodeLabels
        )

        let size = CGSize(width: maxWidth, height: y + Axis.outerMargin)

        let chrome = Chrome(nodePositions: nodePositions, nodeLabels: nodeLabels, legendRows: legendRows)
        let capturedColors = seriesColors(theme: theme)
        let capturedPrepared = prepared
        let capturedYTicks = yTicks
        let capturedShownY = shownY
        let capturedSlotCenters = slotCenters
        let capturedSlotHeight = slotHeight
        let capturedValueTickY = nodePositions["yAxis"]?.minY ?? 0
        let capturedCategoryItems: [(text: String, frame: CGRect)] = prepared.categories.indices.compactMap { index in
            guard let frame = nodePositions["x-\(index)"],
                  let text = nodeLabels["$x-\(index)"]
            else { return nil }
            return (text, frame)
        }

        let customDraw: @Sendable (CGContext, CGPoint) -> Void = { ctx, origin in
            let ox = origin.x
            let oy = origin.y

            drawHeader(chrome, origin: origin, fontSize: fontSize, theme: theme, in: ctx)

            let plot = plotRect.offsetBy(dx: ox, dy: oy)
            drawHorizontalGridAndAxes(
                ctx: ctx,
                plot: plot,
                ticks: capturedYTicks,
                yMin: capturedPrepared.yMin,
                yMax: capturedPrepared.yMax,
                theme: theme
            )

            let labelFontLocal = CTFontCreateWithName("Helvetica" as CFString, fontSize * 0.75, nil)
            for item in capturedShownY {
                MermaidTextUtils.drawText(
                    item.text,
                    at: CGPoint(x: ox + item.x, y: oy + capturedValueTickY),
                    width: item.width,
                    font: labelFontLocal,
                    fontSize: fontSize * 0.75,
                    foregroundColor: theme.foregroundDim,
                    alignment: .center,
                    in: ctx
                )
            }

            let bars = capturedPrepared.series.enumerated().filter { $0.element.kind == .bar }
            let barCount = max(bars.count, 1)
            let groupHeight = capturedSlotHeight * barSlotFraction
            let singleBarHeight = groupHeight / CGFloat(barCount)
            for (groupIndex, item) in bars.enumerated() {
                let color = capturedColors[item.offset % capturedColors.count]
                for (categoryIndex, value) in item.element.values.enumerated()
                where categoryIndex < capturedPrepared.categories.count {
                    let center = oy + capturedSlotCenters[categoryIndex]
                    let groupTop = center - groupHeight / 2
                    let barY = groupTop + CGFloat(groupIndex) * singleBarHeight
                    let barRect = barRectForHorizontalValue(
                        value,
                        y: barY,
                        height: max(singleBarHeight - 1, 1),
                        yMin: capturedPrepared.yMin,
                        yMax: capturedPrepared.yMax,
                        plot: plot
                    )
                    guard barRect.width > 0.5 else { continue }
                    fillBar(barRect, color: color, in: ctx)
                }
            }

            let lines = capturedPrepared.series.enumerated().filter { $0.element.kind == .line }
            for item in lines {
                let color = capturedColors[item.offset % capturedColors.count]
                var points: [CGPoint] = []
                for (categoryIndex, value) in item.element.values.enumerated()
                where categoryIndex < capturedPrepared.categories.count {
                    let x = xPosition(
                        value,
                        min: capturedPrepared.yMin,
                        max: capturedPrepared.yMax,
                        plot: plot
                    )
                    let yPoint = oy + capturedSlotCenters[categoryIndex]
                    points.append(CGPoint(x: x, y: yPoint))
                }
                strokeLineSeries(points, color: color, theme: theme, in: ctx)
            }

            for item in capturedCategoryItems {
                MermaidTextUtils.drawText(
                    item.text,
                    at: CGPoint(x: ox + item.frame.minX, y: oy + item.frame.minY),
                    width: item.frame.width,
                    font: labelFontLocal,
                    fontSize: fontSize * 0.75,
                    foregroundColor: theme.foregroundDim,
                    alignment: .right,
                    in: ctx
                )
            }

            drawFooter(chrome, origin: origin, colors: capturedColors, fontSize: fontSize, theme: theme, in: ctx)
        }

        return .custom(
            size: size,
            nodePositions: nodePositions,
            nodeLabels: nodeLabels,
            configuration: configuration,
            draw: customDraw
        )
    }

    // MARK: - Shared chrome (both orientations)

    /// Title, axis titles, and legend, positioned during layout and drawn
    /// around the plot.
    private struct Chrome: Sendable {
        let title: String?
        let titleRect: CGRect?
        let yTitle: String?
        let yTitleRect: CGRect?
        let xTitle: String?
        let xTitleRect: CGRect?
        let legendOrigin: CGPoint
        let legendRows: [Axis.LegendRow]

        init(nodePositions: [String: CGRect], nodeLabels: [String: String], legendRows: [Axis.LegendRow]) {
            title = nodeLabels["$title"]
            titleRect = nodePositions["title"]
            yTitle = nodeLabels["$yTitle"]
            yTitleRect = nodePositions["yTitle"]
            xTitle = nodeLabels["$xTitle"]
            xTitleRect = nodePositions["xTitle"]
            legendOrigin = nodePositions["legend"]?.origin ?? .zero
            self.legendRows = legendRows
        }
    }

    /// Chart title, then the value-axis title, above the plot.
    private static func layoutHeader(
        _ diagram: XYChartDiagram,
        prepared: PreparedChart,
        fontSize: CGFloat,
        contentWidth: CGFloat,
        y: inout CGFloat,
        nodePositions: inout [String: CGRect],
        nodeLabels: inout [String: String]
    ) {
        if let title = diagram.title, !title.isEmpty {
            let titleFont = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
            let wrapped = MermaidTextUtils.wrapTextTruncated(
                title, font: titleFont, fontSize: fontSize, maxWidth: contentWidth, maxLines: Axis.titleMaxLines
            )
            let titleSize = MermaidTextUtils.measureText(
                wrapped, font: titleFont, fontSize: fontSize
            )
            nodeLabels["$title"] = wrapped
            nodePositions["title"] = CGRect(
                x: Axis.outerMargin, y: y, width: contentWidth, height: titleSize.height
            )
            y += titleSize.height + Axis.titleGap
        }

        if let yTitle = prepared.yTitle {
            let size = layoutAxisTitle(
                yTitle, key: "yTitle", x: Axis.outerMargin, y: y, width: contentWidth, fontSize: fontSize,
                nodePositions: &nodePositions, nodeLabels: &nodeLabels
            )
            y += size.height + Axis.axisTitleGap
        }
    }

    /// Category-axis title under the plot, then the legend for named series.
    private static func layoutFooter(
        prepared: PreparedChart,
        fontSize: CGFloat,
        plotLeft: CGFloat,
        plotWidth: CGFloat,
        contentWidth: CGFloat,
        y: inout CGFloat,
        nodePositions: inout [String: CGRect],
        nodeLabels: inout [String: String]
    ) -> [Axis.LegendRow] {
        if let xTitle = prepared.xTitle {
            y += Axis.axisTitleGap
            let size = layoutAxisTitle(
                xTitle, key: "xTitle", x: plotLeft, y: y, width: plotWidth, fontSize: fontSize,
                nodePositions: &nodePositions, nodeLabels: &nodeLabels
            )
            y += size.height
        }

        let named = prepared.series.enumerated().compactMap { index, series -> (Int, String)? in
            guard let name = series.name, !name.isEmpty else { return nil }
            return (index, name)
        }
        guard !named.isEmpty else { return [] }
        y += Axis.legendGap
        let legendFont = CTFontCreateWithName("Helvetica" as CFString, fontSize * 0.85, nil)
        let rows = Axis.wrapLegend(
            items: named,
            font: legendFont,
            fontSize: fontSize * 0.85,
            maxWidth: contentWidth
        )
        let legendHeight = rows.reduce(CGFloat(0)) { $0 + $1.height }
        nodePositions["legend"] = CGRect(
            x: Axis.outerMargin, y: y, width: contentWidth, height: legendHeight
        )
        for (index, name) in named {
            nodeLabels["$legend-\(index)"] = name
        }
        y += legendHeight
        return rows
    }

    private static func layoutAxisTitle(
        _ title: String,
        key: String,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        fontSize: CGFloat,
        nodePositions: inout [String: CGRect],
        nodeLabels: inout [String: String]
    ) -> CGSize {
        let font = CTFontCreateWithName("Helvetica" as CFString, fontSize * 0.85, nil)
        let wrapped = MermaidTextUtils.wrapTextTruncated(
            title,
            font: font,
            fontSize: fontSize * 0.85,
            maxWidth: width,
            maxLines: Axis.axisTitleMaxLines
        )
        let size = MermaidTextUtils.measureText(wrapped, font: font, fontSize: fontSize * 0.85)
        nodeLabels["$\(key)"] = wrapped
        nodePositions[key] = CGRect(x: x, y: y, width: width, height: size.height)
        return size
    }

    private static func drawHeader(
        _ chrome: Chrome,
        origin: CGPoint,
        fontSize: CGFloat,
        theme: RenderTheme,
        in ctx: CGContext
    ) {
        if let title = chrome.title, let rect = chrome.titleRect {
            let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
            MermaidTextUtils.drawText(
                title,
                at: CGPoint(x: origin.x + rect.minX, y: origin.y + rect.minY),
                width: rect.width,
                font: font,
                fontSize: fontSize,
                foregroundColor: theme.foreground,
                alignment: .left,
                in: ctx
            )
        }
        if let yTitle = chrome.yTitle, let rect = chrome.yTitleRect {
            drawAxisTitle(yTitle, in: rect, origin: origin, alignment: .left, fontSize: fontSize, theme: theme, ctx: ctx)
        }
    }

    private static func drawFooter(
        _ chrome: Chrome,
        origin: CGPoint,
        colors: [CGColor],
        fontSize: CGFloat,
        theme: RenderTheme,
        in ctx: CGContext
    ) {
        if let xTitle = chrome.xTitle, let rect = chrome.xTitleRect {
            drawAxisTitle(xTitle, in: rect, origin: origin, alignment: .center, fontSize: fontSize, theme: theme, ctx: ctx)
        }
        guard !chrome.legendRows.isEmpty else { return }
        var legendY = origin.y + chrome.legendOrigin.y
        let font = CTFontCreateWithName("Helvetica" as CFString, fontSize * 0.85, nil)
        for row in chrome.legendRows {
            var x = origin.x + chrome.legendOrigin.x
            for item in row.items {
                let color = colors[item.seriesIndex % colors.count]
                let swatch = CGRect(
                    x: x,
                    y: legendY + 1,
                    width: Axis.swatchSize,
                    height: Axis.swatchSize
                )
                ctx.saveGState()
                ctx.setFillColor(color)
                ctx.addPath(CGPath(
                    roundedRect: swatch, cornerWidth: 2, cornerHeight: 2, transform: nil
                ))
                ctx.fillPath()
                ctx.restoreGState()
                MermaidTextUtils.drawText(
                    item.text,
                    at: CGPoint(x: swatch.maxX + Axis.swatchTextGap, y: legendY),
                    font: font,
                    fontSize: fontSize * 0.85,
                    foregroundColor: theme.foreground,
                    in: ctx
                )
                x += item.width + Axis.legendItemGap
            }
            legendY += row.height
        }
    }

    private static func drawAxisTitle(
        _ text: String,
        in rect: CGRect,
        origin: CGPoint,
        alignment: MermaidTextUtils.TextAlignment,
        fontSize: CGFloat,
        theme: RenderTheme,
        ctx: CGContext
    ) {
        let font = CTFontCreateWithName("Helvetica" as CFString, fontSize * 0.85, nil)
        MermaidTextUtils.drawText(
            text,
            at: CGPoint(x: origin.x + rect.minX, y: origin.y + rect.minY),
            width: rect.width,
            font: font,
            fontSize: fontSize * 0.85,
            foregroundColor: theme.foregroundDim,
            alignment: alignment,
            in: ctx
        )
    }

    private static func fillBar(_ rect: CGRect, color: CGColor, in ctx: CGContext) {
        let radius = min(barCornerRadius, rect.width / 2, rect.height / 2)
        ctx.saveGState()
        ctx.setFillColor(color.copy(alpha: 0.82) ?? color)
        ctx.addPath(CGPath(
            roundedRect: rect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        ))
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// Polyline through the series values with a dot on each point.
    private static func strokeLineSeries(
        _ points: [CGPoint],
        color: CGColor,
        theme: RenderTheme,
        in ctx: CGContext
    ) {
        guard points.count >= 1 else { return }
        ctx.saveGState()
        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        ctx.addLines(between: points)
        ctx.strokePath()
        ctx.setFillColor(color)
        ctx.setStrokeColor(theme.background)
        ctx.setLineWidth(1)
        for point in points {
            let dot = CGRect(
                x: point.x - pointRadius,
                y: point.y - pointRadius,
                width: pointRadius * 2,
                height: pointRadius * 2
            )
            ctx.fillEllipse(in: dot)
            ctx.strokeEllipse(in: dot)
        }
        ctx.restoreGState()
    }

    // MARK: - Prepared chart

    struct PreparedChart: Equatable, Sendable {
        let categories: [String]
        let series: [XYChartSeries]
        let xTitle: String?
        let yTitle: String?
        let yMin: Double
        let yMax: Double
        let orientation: XYChartOrientation
    }

    /// Resolve categories, trim series to the x-axis length, and lock the y-range.
    /// Declared y bounds win even when data sits outside them.
    nonisolated static func prepare(_ diagram: XYChartDiagram) -> PreparedChart {
        let rawSeries = diagram.series.map { series in
            XYChartSeries(
                kind: series.kind,
                name: series.name,
                values: series.values.filter(\.isFinite)
            )
        }.filter { !$0.values.isEmpty }

        let longest = rawSeries.map(\.values.count).max() ?? 0
        let categories: [String]
        let xTitle: String?
        switch diagram.xAxis {
        case .categorical(let title, let labels):
            xTitle = emptyToNil(title)
            if labels.isEmpty {
                categories = (0..<longest).map { "\($0 + 1)" }
            } else {
                categories = labels
            }
        case .numeric(let title, let lowerBound, let upperBound):
            xTitle = emptyToNil(title)
            let count = Swift.max(longest, 1)
            if count == 1 {
                categories = [formatAxisNumber(lowerBound)]
            } else {
                let step = (upperBound - lowerBound) / Double(count - 1)
                categories = (0..<count).map { formatAxisNumber(lowerBound + Double($0) * step) }
            }
        }

        let trimmed = rawSeries.map { series in
            XYChartSeries(
                kind: series.kind,
                name: series.name,
                values: Array(series.values.prefix(categories.count))
            )
        }

        let dataValues = trimmed.flatMap(\.values)
        let (yMin, yMax) = resolveYRange(declared: diagram.yAxis, data: dataValues)
        return PreparedChart(
            categories: categories,
            series: trimmed,
            xTitle: xTitle,
            yTitle: emptyToNil(diagram.yAxis.title),
            yMin: yMin,
            yMax: yMax,
            orientation: diagram.orientation
        )
    }

    /// Declared range is used as-is (after swap/pad). Auto range includes 0.
    nonisolated static func resolveYRange(
        declared: XYChartYAxis,
        data: [Double]
    ) -> (Double, Double) {
        if let min = declared.min, let max = declared.max, min.isFinite, max.isFinite {
            return paddedRange(min, max)
        }

        let finite = data.filter(\.isFinite)
        let dataMin = finite.min() ?? 0
        let dataMax = finite.max() ?? 1
        var min = declared.min ?? Swift.min(0, dataMin)
        var max = declared.max ?? Swift.max(0, dataMax)
        if let declaredMin = declared.min { min = declaredMin }
        if let declaredMax = declared.max { max = declaredMax }
        return paddedRange(min, max)
    }

    private static func paddedRange(_ minValue: Double, _ maxValue: Double) -> (Double, Double) {
        var min = minValue
        var max = maxValue
        if min > max { swap(&min, &max) }
        if min == max {
            if min == 0 {
                max = 1
            } else {
                let pad = abs(min) * 0.1
                min -= pad
                max += pad
            }
        }
        return (min, max)
    }

    // MARK: - Axis labels

    /// Pick a short increasing tick list that includes the range ends.
    nonisolated static func niceTicks(min: Double, max: Double, target: Int = 5) -> [Double] {
        let span = max - min
        guard span.isFinite, span > 0 else { return [min, max] }
        let desired = Swift.max(target, 2)
        let rough = span / Double(desired - 1)
        let exponent = floor(log10(rough))
        let magnitude = pow(10, exponent)
        let residual = rough / magnitude
        let step: Double
        if residual <= 1 {
            step = magnitude
        } else if residual <= 2 {
            step = 2 * magnitude
        } else if residual <= 5 {
            step = 5 * magnitude
        } else {
            step = 10 * magnitude
        }

        var ticks: [Double] = [min]
        var value = (floor(min / step) * step) + step
        // Step off exact-min duplicates caused by float residue.
        if abs(value - min) < step * 0.01 {
            value += step
        }
        while value < max - step * 0.01 {
            ticks.append(value)
            value += step
        }
        ticks.append(max)
        return ticks
    }

    /// Compact axis numbers so 120000 stays short on a phone (`120k`).
    nonisolated static func formatAxisNumber(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        if value == 0 { return "0" }
        let absValue = abs(value)
        if absValue >= 10_000 {
            let thousands = value / 1_000
            if abs(thousands - thousands.rounded()) < 0.05 {
                return "\(MermaidTextUtils.formatDataValue(thousands.rounded()))k"
            }
            return "\(MermaidTextUtils.formatDataValue(thousands))k"
        }
        return MermaidTextUtils.formatDataValue(value)
    }

    // MARK: - Geometry

    nonisolated static func clipY(_ value: Double, min: Double, max: Double) -> Double {
        Swift.min(Swift.max(value, min), max)
    }

    private static func yPosition(
        _ value: Double,
        min: Double,
        max: Double,
        plot: CGRect
    ) -> CGFloat {
        let span = max - min
        guard span > 0 else { return plot.midY }
        let clipped = clipY(value, min: min, max: max)
        let t = (clipped - min) / span
        return plot.maxY - CGFloat(t) * plot.height
    }

    private static func xPosition(
        _ value: Double,
        min: Double,
        max: Double,
        plot: CGRect
    ) -> CGFloat {
        let span = max - min
        guard span > 0 else { return plot.midX }
        let clipped = clipY(value, min: min, max: max)
        let t = (clipped - min) / span
        return plot.minX + CGFloat(t) * plot.width
    }

    private static func barRectForHorizontalValue(
        _ value: Double,
        y: CGFloat,
        height: CGFloat,
        yMin: Double,
        yMax: Double,
        plot: CGRect
    ) -> CGRect {
        let baseline = clipY(0, min: yMin, max: yMax)
        let start = xPosition(baseline, min: yMin, max: yMax, plot: plot)
        let end = xPosition(value, min: yMin, max: yMax, plot: plot)
        return CGRect(
            x: min(start, end),
            y: y,
            width: abs(end - start),
            height: height
        )
    }

    /// Public for conformance tests: negative-only charts must not treat
    /// `yMin` as the bar baseline (that inverts the bars).
    nonisolated static func barRectForValue(
        _ value: Double,
        x: CGFloat,
        width: CGFloat,
        yMin: Double,
        yMax: Double,
        plot: CGRect
    ) -> CGRect {
        // Grow from 0 when it sits in range; otherwise from the edge
        // closest to 0. Using yMin for negative-only charts inverts bars.
        let baseline = clipY(0, min: yMin, max: yMax)
        let top = yPosition(value, min: yMin, max: yMax, plot: plot)
        let bottom = yPosition(baseline, min: yMin, max: yMax, plot: plot)
        let minY = Swift.min(top, bottom)
        let height = abs(bottom - top)
        return CGRect(x: x, y: minY, width: width, height: height)
    }

    private static func drawGridAndAxes(
        ctx: CGContext,
        plot: CGRect,
        yTicks: [Double],
        yMin: Double,
        yMax: Double,
        theme: RenderTheme
    ) {
        ctx.saveGState()
        ctx.setStrokeColor(Axis.gridColor(theme))
        ctx.setLineWidth(0.5)
        for tick in yTicks {
            let y = yPosition(tick, min: yMin, max: yMax, plot: plot)
            ctx.move(to: CGPoint(x: plot.minX, y: y))
            ctx.addLine(to: CGPoint(x: plot.maxX, y: y))
        }
        ctx.strokePath()

        ctx.setStrokeColor(Axis.axisLineColor(theme))
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: plot.minX, y: plot.minY))
        ctx.addLine(to: CGPoint(x: plot.minX, y: plot.maxY))
        ctx.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawHorizontalGridAndAxes(
        ctx: CGContext,
        plot: CGRect,
        ticks: [Double],
        yMin: Double,
        yMax: Double,
        theme: RenderTheme
    ) {
        ctx.saveGState()
        ctx.setStrokeColor(Axis.gridColor(theme))
        ctx.setLineWidth(0.5)
        for tick in ticks {
            let x = xPosition(tick, min: yMin, max: yMax, plot: plot)
            ctx.move(to: CGPoint(x: x, y: plot.minY))
            ctx.addLine(to: CGPoint(x: x, y: plot.maxY))
        }
        ctx.strokePath()

        ctx.setStrokeColor(Axis.axisLineColor(theme))
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: plot.minX, y: plot.maxY))
        ctx.addLine(to: CGPoint(x: plot.minX, y: plot.minY))
        ctx.addLine(to: CGPoint(x: plot.maxX, y: plot.minY))
        ctx.strokePath()
        ctx.restoreGState()
    }

    // MARK: - Colors / legend

    private static func seriesColors(theme: RenderTheme) -> [CGColor] {
        [
            theme.accentBlue,
            theme.accentOrange,
            theme.accentGreen,
            theme.accentPurple,
            theme.accentRed,
            theme.accentYellow,
            theme.accentCyan,
        ]
    }

    private static func emptyToNil(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
