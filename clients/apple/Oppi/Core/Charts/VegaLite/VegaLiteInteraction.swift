import CoreGraphics

/// What a laid-out chart answers about touches, in layout coordinates:
/// which mark is under or nearest a finger, the selection a tap or scrub
/// on it sets, the readout for a row, and the selection layers drawn again
/// for the document's selections.
///
/// A param sits on the layer that takes its taps or scrubs (GRAMMAR:
/// "Define a param once per block, on one layer"). The readout reads the
/// first layer with a `tooltip`, else the first drawn layer with x and y.
struct VegaLiteInteraction: Sendable {
    typealias Spec = VegaLiteSpec

    /// A selection param and the layer whose marks set it.
    struct Site: Sendable {
        let layer: Int
        let param: Spec.Param
    }

    private let model: VegaLiteLayoutBuilder
    let size: CGSize
    let plot: CGRect
    /// Hit targets of the layers with params and of the readout layer.
    let indexes: [Int: VegaLiteHitIndex]
    let sites: [Site]
    let readoutLayer: Int?
    /// Params the selection layers' conditions read.
    let selectionParams: Set<String>
    /// Params a `filter {param}` reads: a change prepares the chart again.
    let filterParams: Set<String>

    init(model: VegaLiteLayoutBuilder, size: CGSize, plot: CGRect, indexes: [Int: VegaLiteHitIndex]) {
        self.model = model
        self.size = size
        self.plot = plot
        self.indexes = indexes
        let chart = model.chart
        sites = chart.layers.enumerated().flatMap { index, layer in layer.params.map { Site(layer: index, param: $0) } }
        readoutLayer = Self.readoutLayer(chart)
        var read = Set<String>()
        for layer in chart.layers {
            for def in layer.encoding.values {
                for condition in def.conditions { if case .param(let name, _) = condition.test { read.insert(name) } }
            }
        }
        selectionParams = read
        filterParams = chart.filterParams
    }

    /// Layers whose marks are hit-tested: every layer with a param, and the
    /// readout layer.
    static func hitLayers(_ chart: VegaLiteChart) -> Set<Int> {
        var layers = Set(chart.layers.indices.filter { !chart.layers[$0].params.isEmpty })
        if let readout = readoutLayer(chart) { layers.insert(readout) }
        return layers
    }

    static func readoutLayer(_ chart: VegaLiteChart) -> Int? {
        let layers = chart.layers
        if let index = layers.firstIndex(where: { !$0.tooltip.isEmpty || $0.mark.tooltip }) { return index }
        func has(_ layer: VegaLiteChart.Layer, _ channel: Spec.Channel) -> Bool { layer.encoding[channel]?.field.field != nil }
        let drawn = layers.indices.filter { layers[$0].mark.type != .rule && layers[$0].mark.type != .text }
        if let index = drawn.first(where: { has(layers[$0], .x) && has(layers[$0], .y) }) { return index }
        if let index = layers.firstIndex(where: { has($0, .x) && has($0, .y) }) { return index }
        return layers.firstIndex { has($0, .x) || has($0, .y) }
    }

    var scrubSites: [Site] { sites.filter { $0.param.trigger == .scrub } }
    var tapSites: [Site] { sites.filter { $0.param.trigger == .tap } }
    var brushSites: [Site] { sites.filter { $0.param.trigger == .drag } }

    /// The layer's mark type, for the cursor's dot.
    func markType(layer: Int) -> Spec.MarkType { model.chart.layers[layer].mark.type }

    /// The selection layers' marks for `selections`.
    func selectionItems(_ selections: VegaLiteSelections) -> [VegaLiteLayout.Item] {
        model.selectionItems(selections)
    }

    func readoutLines(layer: Int, row: Int) -> [String] {
        model.readoutLines(layer: layer, row: row)
    }

    /// The point selection a tap or scrub on `row` sets: the row's values
    /// of the param's fields. Nil when the layer's rows lack them all.
    func selection(_ site: Site, row: Int) -> VegaLiteSelection? {
        let table = model.chart.layers[site.layer].table
        guard table.rows.indices.contains(row) else { return nil }
        var fields: [String: VegaLiteValue] = [:]
        for field in site.param.fields where table.column(field) != nil {
            fields[field] = table.value(table.rows[row], field)
        }
        return fields.isEmpty ? nil : .point(fields)
    }

    /// The interval a brush from `start` to `end` (layout x) sets on a
    /// continuous x; nil on a category axis.
    func interval(_ site: Site, from start: CGFloat, to end: CGFloat) -> VegaLiteSelection? {
        guard let field = site.param.fields.first,
              let a = model.xValue(at: min(max(start, plot.minX), plot.maxX), layer: site.layer),
              let b = model.xValue(at: min(max(end, plot.minX), plot.maxX), layer: site.layer) else { return nil }
        return .interval(field: field, low: min(a, b), high: max(a, b))
    }

    /// The x span each interval this chart defines covers on its plot, for
    /// the brush band (another block's brush on the same field shows too).
    func brushSpans(_ selections: VegaLiteSelections) -> [ClosedRange<CGFloat>] {
        brushSites.compactMap { site in
            guard case .interval(let field, let low, let high)? = selections[site.param.name],
                  field == site.param.fields.first,
                  let a = model.xPosition(of: low, layer: site.layer),
                  let b = model.xPosition(of: high, layer: site.layer) else { return nil }
            let lower = max(min(a, b), plot.minX), upper = min(max(a, b), plot.maxX)
            return lower <= upper ? lower ... upper : nil
        }
    }

    /// Whether a scrub over this layer steps through categories (a tick per
    /// bar) rather than along a continuous axis.
    func stepsThroughCategories(layer: Int) -> Bool {
        model.stepsThroughCategories(layer: layer)
    }

    /// The layer's value along its scrub axis for `row`, to tell categories apart.
    func category(layer: Int, row: Int) -> VegaLiteValue? {
        let layer = model.chart.layers[layer]
        guard layer.table.rows.indices.contains(row),
              let field = layer.encoding[.x]?.field.field ?? layer.encoding[.y]?.field.field else { return nil }
        return layer.table.value(layer.table.rows[row], field)
    }
}
