import Foundation

/// Mermaid's chart kinds (`pie`, `xychart`, `quadrantChart`) as Vega-Lite
/// specs with their data inline, so one engine draws every chart and every
/// chart gets the same touch interaction. Mermaid keeps the diagrams.
///
/// The specs stay inside the subset (`protocol/vega-lite-subset.json`) and
/// carry no colours: the theme's accents colour the series in declaration
/// order, as they colour any authored chart.
enum VegaLiteMermaidChart {
    typealias Spec = VegaLiteSpec

    /// The chart `diagram` draws as; nil for a diagram that is not a chart.
    /// Throws `.invalid` with the card's reason when the chart has nothing
    /// to draw.
    static func spec(_ diagram: MermaidDiagram) throws(Spec.Issue) -> Spec? {
        if let issue = diagram.chartIssue { throw .invalid(issue) }
        switch diagram {
        case .pie(let pie): return self.pie(pie)
        case .xyChart(let chart): return xy(chart)
        case .quadrantChart(let chart): return quadrant(chart)
        default: return nil
        }
    }

    // MARK: Pie

    /// Mermaid's pie radius. Slices keep declaration order (an `order`
    /// channel), clockwise from twelve o'clock; each slice's share sits
    /// just outside it, as Vega-Lite's labelled pie places them.
    static let pieRadius = 78.0
    static let pieLabelRadius = 95.0
    /// A slice under this share gets no label; its readout still has one.
    static let pieLabelMinShare = 0.06

    private static func pie(_ pie: PieDiagram) -> Spec {
        let total = pie.slices.reduce(0) { $0 + $1.value }
        let rows = pie.slices.enumerated().map { index, slice -> [VegaLiteValue] in
            let share = slice.value / total
            // `showData` names each slice with its value, as Mermaid's legend does.
            let label = pie.showData ? "\(slice.label) : \(MermaidTextUtils.formatDataValue(slice.value))" : slice.label
            return [
                .string(label), .number(slice.value), .number(share), .number(Double(index)),
                .string(share < pieLabelMinShare ? "" : "\(Int((share * 100).rounded()))%"),
            ]
        }
        var theta = field("value", .quantitative)
        theta.stack = "zero"
        var color = field("label", .nominal)
        color.sort = .none
        color.legend?.title = .hidden
        var shareDef = field("share", .quantitative, title: .text("Share"))
        shareDef.format = ".0%"
        var arc = Spec.View()
        arc.mark = Spec.Mark(type: .arc)
        arc.mark?.outerRadius = pieRadius
        arc.encoding = [
            .theta: Spec.ChannelDef(field: theta),
            .color: Spec.ChannelDef(field: color),
            .order: Spec.ChannelDef(field: field("order", .quantitative)),
        ]
        arc.groupingFields[.tooltip] = [field("label", .nominal, title: .hidden), field("value", .quantitative, title: .text("Value")), shareDef]
        var labels = Spec.View()
        labels.mark = Spec.Mark(type: .text)
        labels.mark?.radius = pieLabelRadius
        labels.encoding = [
            .theta: Spec.ChannelDef(field: theta),
            .order: Spec.ChannelDef(field: field("order", .quantitative)),
            .text: Spec.ChannelDef(field: field("shareLabel", .nominal)),
        ]
        var root = Spec.View()
        root.data = .table(VegaLiteTable(fields: ["label", "value", "share", "order", "shareLabel"], rows: rows))
        root.layers = [arc, labels]
        var spec = Spec(root: root)
        spec.title = pie.title
        spec.height = (pieLabelRadius + 12) * 2
        return spec
    }

    // MARK: XY chart

    /// Bars group side by side per category and lines draw over them, one
    /// colour per series in declaration order. Only named series get a
    /// legend, as in Mermaid. A declared y range is the scale's domain and
    /// clips what lies outside it.
    private static func xy(_ chart: XYChartDiagram) -> Spec {
        let prepared = XYPrepared(chart)
        let horizontal = chart.orientation == .horizontal
        let category: Spec.Channel = horizontal ? .y : .x
        let measure: Spec.Channel = horizontal ? .x : .y
        let names = prepared.seriesNames
        let isNamed = prepared.series.contains { $0.name?.isEmpty == false }

        func rows(_ kind: XYChartSeriesKind) -> [[VegaLiteValue]] {
            prepared.series.enumerated().flatMap { index, series -> [[VegaLiteValue]] in
                guard series.kind == kind else { return [] }
                return series.values.enumerated().map { position, value in
                    [.string(prepared.categories[position]), .string(names[index]), .number(value)]
                }
            }
        }

        var categoryDef = field("x", .nominal, title: prepared.xTitle.map { .text($0) } ?? .hidden)
        categoryDef.sort = .values(prepared.categories.map { .string($0) })
        var measureDef = field("value", .quantitative, title: prepared.yTitle.map { .text($0) } ?? .hidden)
        measureDef.stack = "none"
        if let domain = prepared.declaredDomain {
            measureDef.scale?.domain = [.number(domain.lowerBound), .number(domain.upperBound)]
        }
        var colorDef = field("series", .nominal)
        colorDef.sort = .values(names.map { .string($0) })
        colorDef.legend = isNamed ? Spec.Legend(title: .hidden) : nil
        let colored = prepared.series.count > 1 || isNamed

        func layer(_ kind: XYChartSeriesKind) -> Spec.View? {
            let data = rows(kind)
            guard !data.isEmpty else { return nil }
            var view = Spec.View()
            view.data = .table(VegaLiteTable(fields: ["x", "series", "value"], rows: data))
            var mark = Spec.Mark(type: kind == .bar ? .bar : .line)
            mark.clip = prepared.declaredDomain != nil
            if kind == .bar {
                mark.cornerRadiusEnd = 3
            } else {
                mark.point = true
                mark.strokeWidth = 2
            }
            view.mark = mark
            view.encoding = [category: Spec.ChannelDef(field: categoryDef), measure: Spec.ChannelDef(field: measureDef)]
            if colored { view.encoding[.color] = Spec.ChannelDef(field: colorDef) }
            let barCount = prepared.series.filter { $0.kind == .bar }.count
            if kind == .bar, barCount > 1 {
                var offset = field("series", .nominal)
                offset.sort = .values(names.map { .string($0) })
                view.encoding[horizontal ? .yOffset : .xOffset] = Spec.ChannelDef(field: offset)
            }
            return view
        }

        var root = Spec.View()
        // Bars draw behind lines.
        root.layers = [layer(.bar), layer(.line)].compactMap { $0 }
        var spec = Spec(root: root)
        spec.title = chart.title
        return spec
    }

    /// The categories, the series cut to them, and the y range, as Mermaid
    /// resolves them: a numeric x axis spreads its range over the longest
    /// series, and a series past the last category is cut.
    struct XYPrepared {
        var categories: [String]
        var series: [XYChartSeries]
        var xTitle: String?
        var yTitle: String?
        var declaredDomain: ClosedRange<Double>?

        init(_ chart: XYChartDiagram) {
            let finite = chart.series.map { XYChartSeries(kind: $0.kind, name: $0.name, values: $0.values.filter(\.isFinite)) }
                .filter { !$0.values.isEmpty }
            let longest = finite.map(\.values.count).max() ?? 0
            switch chart.xAxis {
            case .categorical(let title, let labels):
                xTitle = title?.isEmpty == false ? title : nil
                categories = labels.isEmpty ? (0..<longest).map { "\($0 + 1)" } : labels
            case .numeric(let title, let lower, let upper):
                xTitle = title?.isEmpty == false ? title : nil
                let count = max(longest, 1)
                let step = count > 1 ? (upper - lower) / Double(count - 1) : 0
                categories = (0..<count).map { MermaidTextUtils.formatDataValue(lower + Double($0) * step) }
            }
            let categoryCount = categories.count
            series = finite.map { XYChartSeries(kind: $0.kind, name: $0.name, values: Array($0.values.prefix(categoryCount))) }
            yTitle = chart.yAxis.title?.isEmpty == false ? chart.yAxis.title : nil
            let data = series.flatMap(\.values)
            if chart.yAxis.min != nil || chart.yAxis.max != nil {
                var low = chart.yAxis.min ?? min(0, data.min() ?? 0)
                var high = chart.yAxis.max ?? max(0, data.max() ?? 1)
                if low > high { swap(&low, &high) }
                if low == high { high = low == 0 ? 1 : high + abs(high) * 0.1 }
                declaredDomain = low...high
            }
        }

        /// One distinct name per series: its own, else `Series N`.
        var seriesNames: [String] {
            var seen: [String: Int] = [:]
            return series.enumerated().map { index, series in
                let base = series.name?.isEmpty == false ? series.name ?? "" : "Series \(index + 1)"
                seen[base, default: 0] += 1
                return seen[base] == 1 ? base : "\(base) (\(seen[base] ?? 1))"
            }
        }
    }

    // MARK: Quadrant chart

    /// The unit square in four tinted quadrants (accents one to four, as
    /// Mermaid numbers them: top right, top left, bottom left, bottom right)
    /// with their names at the top of each, the axis ends as labels at
    /// each half, and the points named beside them.
    private static func quadrant(_ chart: QuadrantChartDiagram) -> Spec {
        let populated = !chart.points.isEmpty
        let quadrants: [(Int, String?, Double, Double)] = [
            (1, chart.quadrant1, 0.5, 0.5), (2, chart.quadrant2, 0, 0.5),
            (3, chart.quadrant3, 0, 0), (4, chart.quadrant4, 0.5, 0),
        ]
        let quadrantRows = quadrants.map { quadrant, label, x, y -> [VegaLiteValue] in
            [
                .number(Double(quadrant)), .string(label ?? ""), .number(x), .number(x + 0.5), .number(y), .number(y + 0.5),
                .number(x + 0.25), .number(populated ? y + 0.5 : y + 0.25),
            ]
        }

        func position(_ name: String, low: String?, high: String?) -> Spec.FieldDef {
            var def = field(name, .quantitative, title: .hidden)
            def.scale = Spec.Scale(domain: [.number(0), .number(1)], zero: false, nice: false)
            if low != nil || high != nil {
                // Each end names its half of the axis.
                let isLow = VegaLiteExpression.binary("<", .field("value"), .literal(.number(0.5)))
                def.axis = Spec.Axis(
                    title: .hidden,
                    labelExpr: .conditional(isLow, .literal(.string(low ?? "")), .literal(.string(high ?? ""))),
                    values: [.number(0.25), .number(0.75)], grid: false, ticks: false
                )
            } else {
                def.axis = Spec.Axis(title: .hidden, grid: false, labels: false, ticks: false)
            }
            return def
        }
        let xDef = position("x", low: chart.xAxisLeft, high: chart.xAxisRight)
        let yDef = position("y", low: chart.yAxisBottom, high: chart.yAxisTop)
        func same(_ def: Spec.FieldDef, _ name: String) -> Spec.FieldDef {
            var def = def
            def.field = name
            return def
        }

        var tint = Spec.View()
        tint.mark = Spec.Mark(type: .rect)
        tint.mark?.opacity = 0.18
        var quadrantColor = field("q", .nominal)
        quadrantColor.scale?.domain = [1, 2, 3, 4].map { .number($0) }
        quadrantColor.legend = nil
        tint.encoding = [
            .x: Spec.ChannelDef(field: xDef), .x2: Spec.ChannelDef(field: same(xDef, "x2")),
            .y: Spec.ChannelDef(field: yDef), .y2: Spec.ChannelDef(field: same(yDef, "y2")),
            .color: Spec.ChannelDef(field: quadrantColor),
        ]

        var names = Spec.View()
        names.mark = Spec.Mark(type: .text)
        names.mark?.baseline = populated ? "top" : "middle"
        names.mark?.dy = populated ? 6 : 0
        names.mark?.fontSize = 12
        names.encoding = [
            .x: Spec.ChannelDef(field: same(xDef, "cx")), .y: Spec.ChannelDef(field: same(yDef, "ly")),
            .text: Spec.ChannelDef(field: field("label", .nominal)),
        ]

        func divider(_ channel: Spec.Channel) -> Spec.View {
            var rule = Spec.View()
            rule.mark = Spec.Mark(type: .rule)
            rule.mark?.opacity = 0.3
            var def = channel == .x ? xDef : yDef
            def.field = nil
            def.datum = .number(0.5)
            rule.encoding = [channel: Spec.ChannelDef(field: def)]
            return rule
        }

        var root = Spec.View()
        root.data = .table(VegaLiteTable(fields: ["q", "label", "x", "x2", "y", "y2", "cx", "ly"], rows: quadrantRows))
        root.layers = [tint, divider(.x), divider(.y), names]
        if populated {
            let pointTable = VegaLiteTable(
                fields: ["name", "x", "y"],
                rows: chart.points.map { [.string($0.name), .number($0.x), .number($0.y)] }
            )
            var xValue = same(xDef, "x")
            xValue.title = .text("x")
            var yValue = same(yDef, "y")
            yValue.title = .text("y")
            var points = Spec.View()
            points.data = .table(pointTable)
            points.mark = Spec.Mark(type: .circle)
            points.mark?.size = 80
            points.mark?.opacity = 1
            points.mark?.clip = true
            points.encoding = [.x: Spec.ChannelDef(field: xDef), .y: Spec.ChannelDef(field: yDef)]
            points.groupingFields[.tooltip] = [field("name", .nominal, title: .hidden), xValue, yValue]
            var pointNames = Spec.View()
            pointNames.data = .table(pointTable)
            pointNames.mark = Spec.Mark(type: .text)
            pointNames.mark?.baseline = "top"
            pointNames.mark?.dy = 8
            pointNames.mark?.clip = true
            pointNames.encoding = [
                .x: Spec.ChannelDef(field: xDef), .y: Spec.ChannelDef(field: yDef),
                .text: Spec.ChannelDef(field: field("name", .nominal)),
            ]
            root.layers += [points, pointNames]
        }
        var spec = Spec(root: root)
        spec.title = chart.title
        spec.height = 260
        return spec
    }

    // MARK: Building blocks

    private static func field(_ name: String, _ type: Spec.DataType, title: Spec.Title = .automatic) -> Spec.FieldDef {
        var def = Spec.FieldDef()
        def.field = name
        def.type = type
        def.title = title
        return def
    }
}
