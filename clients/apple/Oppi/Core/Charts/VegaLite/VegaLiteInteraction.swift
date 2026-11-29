import CoreGraphics
import Foundation

/// What a laid-out chart answers about touches, in layout coordinates:
/// which mark is under or nearest a finger, the selection a tap or scrub
/// on it sets, the readout for a row, the selection layers drawn again
/// for the chart's own selections, and what it shares with the other
/// blocks of its message or note and where it follows them
/// (`VegaLiteLinking`).
///
/// A param sits on the layer that takes its taps or scrubs (GRAMMAR:
/// "Define a param once per block, on one layer"). The readout reads the
/// first layer with a `tooltip`, else the first drawn layer with x and y.
///
/// A facet or concat answers per panel: a touch reads, scrubs and taps the
/// panel under the finger (else the nearest), never its neighbours. A param
/// a facet repeats in every panel is one selection, so a scrub in one panel
/// moves the cursor layers of all of them.
///
/// A chart the Vega engine drew (`VegaSceneLayout`) answers from its scene:
/// every interactive data mark is a target of one layer, its readout is the
/// item's tooltip, its legend chips hide series by colour, and it has no
/// selection params (the engine's own selections are not live). It neither
/// shares nor follows a link: its scene keeps no rows to match.
struct VegaLiteInteraction: Sendable {
    typealias Spec = VegaLiteSpec

    /// What a scene's targets read: one readout and one plot cell per target
    /// row, and the mark type the cursor treats the layer as.
    struct SceneReadouts: Sendable {
        let lines: [[String]]
        let cells: [CGRect]
        let markType: Spec.MarkType
        let hiddenSeries: Set<VegaLiteValue>
    }

    private enum Model: Sendable {
        case native(VegaLiteLayoutBuilder)
        case scene(SceneReadouts)
    }

    /// A selection param and the layer whose marks set it.
    struct Site: Sendable {
        let layer: Int
        let param: Spec.Param
    }

    /// One chip of the series legend: the series it names and where it is drawn.
    struct LegendChip: Equatable, Sendable {
        let value: VegaLiteValue
        let label: String
        let color: CGColor
        let rect: CGRect
    }

    /// What the readout card shows: the category it is at, then one line per
    /// series (with its colour) or the readout fields, and the marks to dot.
    struct Readout: Equatable, Sendable {
        struct Line: Equatable, Sendable {
            var color: CGColor?
            var text: String
        }
        var header: String?
        var lines: [Line]
        var points: [CGPoint]

        /// The card as one line of text, for VoiceOver and UI tests.
        var summary: String {
            ([header].compactMap { $0 } + lines.map(\.text)).joined(separator: ", ")
        }
    }

    /// The most series one card lists; the rest are counted.
    static let maxReadoutSeries = 8

    private let model: Model
    let size: CGSize
    /// The first panel's plot; `plots` holds every panel's.
    let plot: CGRect
    let plots: [CGRect]
    /// Each layer's panel.
    private let layerPanels: [Int]
    /// Each panel's readout layer.
    private let readoutLayers: [Int?]
    /// Where each hit-tested layer drew its marks, indexed on first touch.
    private let hits: HitIndexes
    let sites: [Site]
    let readoutLayer: Int?
    /// Params the selection layers' conditions read.
    let selectionParams: Set<String>
    /// Params a `filter {param}` reads: a change prepares the chart again.
    let filterParams: Set<String>
    /// The series legend's chips, in drawing order, and the field they name.
    let legendChips: [LegendChip]
    let legendField: String?
    /// Layers whose values a series readout lists. Their rows by category,
    /// and where each row's mark was drawn, are worked out on first touch.
    private let seriesLayers: [Int]
    private let seriesRows = SeriesRows()
    /// A scene's targets by view cell, sorted on first touch.
    private let sceneCells = SceneCells()

    init(
        model: VegaLiteLayoutBuilder, size: CGSize, plots: [CGRect],
        hits: [Int: [VegaLiteHitIndex.Target]], axes: [Int: VegaLiteHitIndex.Axis],
        legendChips: [LegendChip] = [], legendField: String? = nil
    ) {
        self.model = .native(model)
        self.size = size
        self.plots = plots.isEmpty ? [.zero] : plots
        plot = self.plots[0]
        self.hits = HitIndexes(targets: hits, axes: axes)
        self.legendChips = legendChips
        self.legendField = legendField
        let chart = model.chart
        layerPanels = chart.layers.map(\.panel)
        sites = chart.layers.enumerated().flatMap { index, layer in layer.params.map { Site(layer: index, param: $0) } }
        readoutLayers = Self.readoutLayers(chart)
        readoutLayer = readoutLayers.lazy.compactMap { $0 }.first
        seriesLayers = chart.layers.indices.filter { model.isSeriesLayer($0) && hits[$0] != nil }
        var read = Set<String>()
        for layer in chart.layers {
            for def in layer.encoding.values {
                for condition in def.conditions { if case .param(let name, _) = condition.test { read.insert(name) } }
            }
        }
        selectionParams = read
        filterParams = chart.filterParams
    }

    /// A scene's interaction: `targets` are layer 0, each target's `row`
    /// indexing `readouts`.
    init(scene readouts: SceneReadouts, size: CGSize, plot: CGRect, targets: [VegaLiteHitIndex.Target], legendChips: [LegendChip]) {
        model = .scene(readouts)
        self.size = size
        self.plot = plot
        plots = [plot]
        layerPanels = [0]
        hits = HitIndexes(targets: targets.isEmpty ? [:] : [0: targets], axes: [0: .x])
        self.legendChips = legendChips
        legendField = nil
        sites = []
        readoutLayer = targets.isEmpty ? nil : 0
        readoutLayers = [readoutLayer]
        seriesLayers = []
        selectionParams = []
        filterParams = []
    }

    /// Layers whose marks are hit-tested: every layer with a param, the
    /// readout layer, and every layer of values a series readout lists.
    static func hitLayers(_ chart: VegaLiteChart) -> Set<Int> {
        var layers = Set(chart.layers.indices.filter { !chart.layers[$0].params.isEmpty })
        layers.formUnion(readoutLayers(chart).compactMap { $0 })
        for (index, layer) in chart.layers.enumerated()
        where [.line, .area, .bar, .point, .circle, .square].contains(layer.mark.type)
            && layer.encoding[.x]?.field.field != nil && layer.encoding[.y]?.field.field != nil {
            layers.insert(index)
        }
        return layers
    }

    /// Each panel's readout layer: the first of its layers with a `tooltip`,
    /// else the first drawn layer with fields on x and y.
    static func readoutLayers(_ chart: VegaLiteChart) -> [Int?] {
        let layers = chart.layers
        return (0 ..< max(chart.panels.count, 1)).map { panel in
            let own = layers.indices.filter { layers[$0].panel == panel }
            if let index = own.first(where: { !layers[$0].tooltip.isEmpty || layers[$0].mark.tooltip }) { return index }
            func has(_ index: Int, _ channel: Spec.Channel) -> Bool { layers[index].encoding[channel]?.field.field != nil }
            let drawn = own.filter { layers[$0].mark.type != .rule && layers[$0].mark.type != .text }
            if let index = drawn.first(where: { has($0, .x) && has($0, .y) }) { return index }
            if let index = own.first(where: { has($0, .x) && has($0, .y) }) { return index }
            return own.first { has($0, .x) || has($0, .y) }
        }
    }

    // MARK: Panels

    /// The panel under `point`, else the nearest one.
    func panel(at point: CGPoint) -> Int {
        guard plots.count > 1 else { return 0 }
        return plots.indices.min { distance(plots[$0], point) < distance(plots[$1], point) } ?? 0
    }

    /// The plot `layer` draws in.
    func plot(layer: Int) -> CGRect {
        let panel = layerPanels.indices.contains(layer) ? layerPanels[layer] : 0
        return plots.indices.contains(panel) ? plots[panel] : plot
    }

    /// The readout layer of the panel at `point`.
    func readoutLayer(at point: CGPoint) -> Int? {
        let panel = panel(at: point)
        return readoutLayers.indices.contains(panel) ? readoutLayers[panel] : readoutLayer
    }

    /// The scrub and tap params of the panel at `point`: a facet repeats them
    /// in every panel, and only the touched one sets them.
    func scrubSites(at point: CGPoint) -> [Site] { sitesInPanel(scrubSites, at: point) }
    func tapSites(at point: CGPoint) -> [Site] { sitesInPanel(tapSites, at: point) }
    func brushSites(at point: CGPoint) -> [Site] { sitesInPanel(brushSites, at: point) }

    private func sitesInPanel(_ sites: [Site], at point: CGPoint) -> [Site] {
        guard plots.count > 1 else { return sites }
        let panel = panel(at: point)
        return sites.filter { layerPanels.indices.contains($0.layer) && layerPanels[$0.layer] == panel }
    }

    /// Hit targets of the layers with params and of the readout layer.
    var indexes: [Int: VegaLiteHitIndex] { hits.indexes }

    var scrubSites: [Site] { sites.filter { $0.param.trigger == .scrub } }
    var tapSites: [Site] { sites.filter { $0.param.trigger == .tap } }
    var brushSites: [Site] { sites.filter { $0.param.trigger == .drag } }

    /// The layer's mark type, for the cursor's dot.
    func markType(layer: Int) -> Spec.MarkType {
        switch model {
        case .native(let builder): builder.chart.layers[layer].mark.type
        case .scene(let scene): scene.markType
        }
    }

    /// The selection layers' marks for `selections`.
    func selectionItems(_ selections: VegaLiteSelections) -> [VegaLiteLayout.Item] {
        guard case .native(let builder) = model else { return [] }
        return builder.selectionItems(selections)
    }

    func readoutLines(layer: Int, row: Int) -> [String] {
        switch model {
        case .native(let builder): builder.readoutLines(layer: layer, row: row)
        case .scene(let scene): scene.lines.indices.contains(row) ? scene.lines[row] : []
        }
    }

    /// The mark of `layer` nearest `point` along its axis. On a scene, only
    /// among the marks of the view cell under the finger (a facet or concat
    /// view), else of the nearest cell, so the cursor never jumps between them.
    func nearest(layer: Int, to point: CGPoint) -> VegaLiteHitIndex.Target? {
        guard case .scene(let scene) = model else { return indexes[layer]?.nearest(to: point) }
        let cells = sceneCells.cells {
            var byCell: [(rect: CGRect, targets: [VegaLiteHitIndex.Target])] = []
            for target in indexes[layer]?.targets ?? [] {
                let rect = scene.cells.indices.contains(target.row) ? scene.cells[target.row] : .zero
                if let index = byCell.firstIndex(where: { $0.rect == rect }) {
                    byCell[index].targets.append(target)
                } else {
                    byCell.append((rect, [target]))
                }
            }
            return byCell.map { ($0.rect, VegaLiteHitIndex($0.targets, axis: .x)) }
        }
        func distance(_ rect: CGRect) -> CGFloat {
            hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY))
        }
        return cells.min { distance($0.rect) < distance($1.rect) }?.index.nearest(to: point)
    }

    /// How far the cursor runs for `row` of `layer`: its panel's plot, or a
    /// scene's cell (a facet or concat view) that holds the target.
    func cursorSpan(layer: Int, row: Int) -> ClosedRange<CGFloat> {
        guard case .scene(let scene) = model, scene.cells.indices.contains(row) else {
            let plot = plot(layer: layer)
            return plot.minY ... plot.maxY
        }
        return scene.cells[row].minY ... scene.cells[row].maxY
    }

    /// The readout card for `row` of `layer`. On a chart of several series
    /// it lists every shown series at that row's category (x, or y for
    /// horizontal bars), each in its colour, under the category; otherwise
    /// it is the row's `tooltip` fields, else its x and y.
    func readout(layer: Int, row: Int, at point: CGPoint) -> Readout {
        guard case .native(let model) = self.model, seriesLayers.contains(layer), model.hasSeries || seriesLayers.count > 1,
              let category = model.categoryValue(layer: layer, row: row) else {
            return Readout(header: nil, lines: readoutLines(layer: layer, row: row).map { .init(text: $0) }, points: [point])
        }
        var lines: [Readout.Line] = []
        var points: [CGPoint] = []
        var more = 0
        let axis = model.categoryChannel(layer)
        let maps = seriesRows.maps { seriesMaps(model) }
        // Only the series of the panel being read.
        for index in seriesLayers where layerPanels[index] == layerPanels[layer] {
            var rows = maps.rows[index]?[category] ?? []
            if rows.isEmpty, !model.stepsThroughCategories(layer: index), let nearest = indexes[index]?.nearest(to: point),
               abs(Self.along(nearest.point, axis) - Self.along(point, axis)) <= 12 {
                // Layers sampled at other x values: the mark nearest along x.
                rows = [nearest.row]
            }
            for r in rows {
                guard let line = model.seriesLine(layer: index, row: r) else { continue }
                guard lines.count < Self.maxReadoutSeries else {
                    more += 1
                    continue
                }
                lines.append(.init(color: line.color, text: line.text))
                if let mark = maps.points[index]?[r], [.line, .area, .point, .circle].contains(markType(layer: index)) {
                    points.append(mark)
                }
            }
        }
        if more > 0 { lines.append(.init(text: "+\(more) more")) }
        return Readout(header: model.categoryText(layer: layer, row: row), lines: lines, points: points)
    }

    /// The series layers' rows by category, and where each row's mark was drawn.
    private func seriesMaps(_ model: VegaLiteLayoutBuilder) -> SeriesRows.Maps {
        var maps = SeriesRows.Maps()
        let indexes = indexes
        for index in seriesLayers {
            guard let targets = indexes[index]?.targets else { continue }
            var marks: [VegaLiteValue: [VegaLiteHitIndex.Target]] = [:]
            var drawnAt: [Int: CGPoint] = [:]
            for target in targets {
                drawnAt[target.row] = target.point
                if let category = model.categoryValue(layer: index, row: target.row) { marks[category, default: []].append(target) }
            }
            if model.readsInStackOrder(index) {
                // Across the category axis: top first up a column, left first along a bar.
                let across: Spec.Channel = model.categoryChannel(index) == .x ? .y : .x
                for category in marks.keys {
                    marks[category]?.sort { Self.along($0.point, across) < Self.along($1.point, across) }
                }
            }
            maps.rows[index] = marks.mapValues { $0.map(\.row) }
            maps.points[index] = drawnAt
        }
        return maps
    }

    private static func along(_ point: CGPoint, _ channel: Spec.Channel) -> CGFloat {
        channel == .y ? point.y : point.x
    }

    // MARK: Legend

    /// The chip under a finger at `point`: inside it, or within a finger's
    /// reach of one (`tolerance`, in layout points).
    func legendChip(at point: CGPoint, tolerance: CGFloat) -> LegendChip? {
        if let inside = legendChips.first(where: { $0.rect.contains(point) }) { return inside }
        return legendChips
            .filter { $0.rect.insetBy(dx: -tolerance / 2, dy: -tolerance).contains(point) }
            .min { distance($0.rect, point) < distance($1.rect, point) }
    }

    private func distance(_ rect: CGRect, _ point: CGPoint) -> CGFloat {
        hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY))
    }

    /// The series the legend hides now.
    var hiddenSeries: Set<VegaLiteValue> {
        switch model {
        case .native(let builder): builder.chart.hiddenSeries
        case .scene(let scene): scene.hiddenSeries
        }
    }

    /// A point param the spec binds to its legend (`bind: "legend"`): chips
    /// set it instead of hiding series.
    var legendSite: Site? {
        guard let legendField else { return nil }
        return sites.first { $0.param.bindsLegend && $0.param.kind == .point && ($0.param.fields.isEmpty || $0.param.fields == [legendField]) }
    }

    /// The selection a chip sets for a legend-bound param.
    func legendSelection(_ chip: LegendChip) -> VegaLiteSelection? {
        legendField.map { .point([$0: chip.value]) }
    }

    /// The hidden series after a tap on `chip`: it hides, or shows again.
    /// The last series showing stays: a chart of nothing reads as broken.
    func toggling(_ chip: LegendChip) -> Set<VegaLiteValue> {
        var hidden = hiddenSeries
        if hidden.contains(chip.value) {
            hidden.remove(chip.value)
        } else if legendChips.contains(where: { $0.value != chip.value && !hidden.contains($0.value) }) {
            hidden.insert(chip.value)
        }
        return hidden
    }

    /// The hidden series after a long press on `chip`: only it shows, or,
    /// when it already shows alone, every series shows again.
    func soloing(_ chip: LegendChip) -> Set<VegaLiteValue> {
        let others = Set(legendChips.map(\.value)).subtracting([chip.value])
        return hiddenSeries == others ? [] : others
    }

    // MARK: Slices

    /// The slice of an arc layer under `point`, for a tap that reads it.
    func slice(at point: CGPoint) -> (layer: Int, target: VegaLiteHitIndex.Target)? {
        for (index, hit) in indexes where markType(layer: index) == .arc {
            if let target = hit.targets.first(where: { $0.sector?.contains(point) == true }) { return (index, target) }
        }
        return nil
    }

    /// The point selection a tap or scrub on `row` sets: the row's values
    /// of the param's fields. Nil when the layer's rows lack them all.
    func selection(_ site: Site, row: Int) -> VegaLiteSelection? {
        guard case .native(let model) = self.model else { return nil }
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
        let plot = plot(layer: site.layer)
        guard case .native(let model) = self.model, let field = site.param.fields.first,
              let a = model.xValue(at: min(max(start, plot.minX), plot.maxX), layer: site.layer),
              let b = model.xValue(at: min(max(end, plot.minX), plot.maxX), layer: site.layer) else { return nil }
        return .interval(field: field, low: min(a, b), high: max(a, b))
    }

    /// The band each interval this chart defines covers on its panel's plot.
    func brushSpans(_ selections: VegaLiteSelections) -> [CGRect] {
        guard case .native(let model) = self.model else { return [] }
        return brushSites.compactMap { site in
            let plot = plot(layer: site.layer)
            guard case .interval(let field, let low, let high)? = selections[site.param.name],
                  field == site.param.fields.first,
                  let a = model.xPosition(of: low, layer: site.layer),
                  let b = model.xPosition(of: high, layer: site.layer) else { return nil }
            let lower = max(min(a, b), plot.minX), upper = min(max(a, b), plot.maxX)
            return lower <= upper ? CGRect(x: lower, y: plot.minY, width: upper - lower, height: plot.height) : nil
        }
    }

    /// Whether a scrub over this layer steps through categories (a tick per
    /// bar) rather than along a continuous axis.
    func stepsThroughCategories(layer: Int) -> Bool {
        guard case .native(let model) = self.model else { return false }
        return model.stepsThroughCategories(layer: layer)
    }

    // MARK: Links

    /// Another block's highlight this layout draws, dimming the rest.
    var highlight: VegaLiteLinkFields? {
        guard case .native(let model) = self.model else { return nil }
        return model.chart.highlight
    }

    /// What a scrub at `row` of `layer` shares: the layer's x field at that
    /// row, by the name the spec gives it (before a time-unit, bin or
    /// aggregate rename), a bin as its range. Nil with no x field, or on a
    /// chart the engine drew.
    func scrubShare(layer: Int, row: Int) -> VegaLiteLinkFields? {
        guard case .native(let model) = self.model, let def = model.chart.layers[layer].encoding[.x]?.field,
              let shared = Self.shared(def, in: model.chart.layers[layer], row: row) else { return nil }
        return [shared.name: shared.value]
    }

    /// What a tap on `row` of `layer` shares: its categories (a nominal,
    /// ordinal or binned x or y, a colour series, its `detail` fields), never
    /// a measure. Nil when it has none.
    func tapShare(layer: Int, row: Int) -> VegaLiteLinkFields? {
        guard case .native(let model) = self.model else { return nil }
        let layer = model.chart.layers[layer]
        var fields: VegaLiteLinkFields = [:]
        let defs = layer.encoding.compactMap { VegaLiteLinking.isCategory($0.key, $0.value.field) ? $0.value.field : nil } + layer.detail
        for def in defs {
            if let shared = Self.shared(def, in: layer, row: row) { fields[shared.name] = shared.value }
        }
        return fields.isEmpty ? nil : fields
    }

    private static func shared(_ def: Spec.FieldDef, in layer: VegaLiteChart.Layer, row: Int) -> (name: String, value: VegaLiteLinkValue)? {
        guard let field = def.field, layer.table.rows.indices.contains(row) else { return nil }
        let values = layer.table.rows[row]
        let name = def.sourceField ?? field
        if let bins = def.bins, let low = layer.table.value(values, bins.startField).finiteNumber,
           let high = layer.table.value(values, bins.endField).finiteNumber {
            return (name, .range(low, high))
        }
        let value = layer.table.value(values, field)
        return value.isNull ? nil : (name, .value(value))
    }

    /// Where this chart follows another block's scrub: in the first of its
    /// readout layers (then any hit-tested layer) whose table has one of the
    /// fields, the row nearest the shared value, where its mark was drawn.
    func follow(_ fields: VegaLiteLinkFields) -> (layer: Int, row: Int, point: CGPoint)? {
        guard case .native(let model) = self.model else { return nil }
        var seen = Set<Int>()
        for layer in readoutLayers.compactMap({ $0 }) + hits.layers where seen.insert(layer).inserted {
            guard let row = model.chart.layers[layer].rowIndex.scrubRow(fields) else { continue }
            if let point = hits.point(layer: layer, row: row) { return (layer, row, point) }
        }
        return nil
    }

    /// The mark a tap at `point` shares from: in the readout layer under the
    /// finger, then any hit-tested layer, the first mark hit that has categories.
    func tapShare(at point: CGPoint, tolerance: CGFloat) -> VegaLiteLinkFields? {
        var seen = Set<Int>()
        for layer in [readoutLayer(at: point)].compactMap({ $0 }) + hits.layers where seen.insert(layer).inserted {
            guard let target = indexes[layer]?.hit(at: point, tolerance: tolerance, nearest: false),
                  let fields = tapShare(layer: layer, row: target.row) else { continue }
            return fields
        }
        return nil
    }

    /// The layer's value along its scrub axis for `row`, to tell categories apart.
    func category(layer: Int, row: Int) -> VegaLiteValue? {
        guard case .native(let model) = self.model else { return nil }
        let layer = model.chart.layers[layer]
        guard layer.table.rows.indices.contains(row),
              let field = layer.encoding[.x]?.field.field ?? layer.encoding[.y]?.field.field else { return nil }
        return layer.table.value(layer.table.rows[row], field)
    }
}

/// The hit targets of a laid-out chart, sorted into indexes the first time a
/// finger needs them: a chart that is only looked at, exported or scrolled
/// past never pays for the sort.
private final class HitIndexes: @unchecked Sendable {
    private let lock = NSLock()
    private var targets: [Int: [VegaLiteHitIndex.Target]]
    private let axes: [Int: VegaLiteHitIndex.Axis]
    private var built: [Int: VegaLiteHitIndex]?
    private var rowPoints: [Int: [Int: CGPoint]] = [:]

    init(targets: [Int: [VegaLiteHitIndex.Target]], axes: [Int: VegaLiteHitIndex.Axis]) {
        self.targets = targets
        self.axes = axes
    }

    /// The hit-tested layers, in order.
    var layers: [Int] {
        lock.withLock { (built.map { Array($0.keys) } ?? Array(targets.keys)).sorted() }
    }

    /// Where `row` of `layer` drew its mark, from a lookup made on first use.
    func point(layer: Int, row: Int) -> CGPoint? {
        let index = indexes[layer]
        return lock.withLock {
            if let points = rowPoints[layer] { return points[row] }
            var points: [Int: CGPoint] = [:]
            for target in index?.targets ?? [] where points[target.row] == nil { points[target.row] = target.point }
            rowPoints[layer] = points
            return points[row]
        }
    }

    var indexes: [Int: VegaLiteHitIndex] {
        lock.withLock {
            if let built { return built }
            var indexes: [Int: VegaLiteHitIndex] = [:]
            for (layer, layerTargets) in targets {
                indexes[layer] = VegaLiteHitIndex(layerTargets, axis: axes[layer] ?? .x)
            }
            built = indexes
            targets = [:]
            return indexes
        }
    }
}

/// A scene's hit indexes by view cell, made the first time a finger asks.
private final class SceneCells: @unchecked Sendable {
    private let lock = NSLock()
    private var built: [(rect: CGRect, index: VegaLiteHitIndex)]?

    func cells(_ make: () -> [(rect: CGRect, index: VegaLiteHitIndex)]) -> [(rect: CGRect, index: VegaLiteHitIndex)] {
        lock.withLock {
            if let built { return built }
            let cells = make()
            built = cells
            return cells
        }
    }
}

/// A series readout's lookups, made the first time a finger asks.
private final class SeriesRows: @unchecked Sendable {
    struct Maps {
        var rows: [Int: [VegaLiteValue: [Int]]] = [:]
        var points: [Int: [Int: CGPoint]] = [:]
    }

    private let lock = NSLock()
    private var built: Maps?

    func maps(_ make: () -> Maps) -> Maps {
        lock.withLock {
            if let built { return built }
            let maps = make()
            built = maps
            return maps
        }
    }
}
