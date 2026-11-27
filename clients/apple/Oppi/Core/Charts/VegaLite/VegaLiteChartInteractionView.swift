import UIKit

/// The live layer over a chart's still drawing: the selection layers drawn
/// for the chart's own selections, the scrub cursor and its readout card, an
/// interval's brush band, the legend chips, and the gestures that set them.
/// The chat timeline, the note reader and full screen all use this one view.
///
/// Links (`VegaLiteLinking`, the document's `VegaLiteSelectionStore`): a
/// scrub shares the chart's x value and a tap on a bar, point or slice its
/// categories. Another block's scrub moves this chart's cursor to its
/// nearest row (`VegaLiteInteraction.follow`); another block's
/// highlight goes to the owner (`onHighlightChange`), which draws the chart
/// again with the rest dimmed. The spec's own params stay in this chart.
///
/// Gestures (view grammar §4):
/// - In chat (`.inline`) the chart is a still card the timeline scrolls
///   past: a plain swipe scrolls. Touch and hold, then drag, to scrub.
///   Lifting keeps the cursor and readout (so they can be read, and a
///   later comment can anchor to them) until a tap on any chart showing
///   the scrub. A tap on a bar or point highlights it (and selects it for a
///   tap param), a tap on the highlighted one or on empty plot clears it,
///   and a tap with nothing to clear opens the chart full screen. Intervals
///   are brushed full screen only, so a drag in chat never fights the scroll.
/// - Full screen (`.fullScreen`) a one-finger drag on the plot scrubs, or
///   brushes when the chart defines an interval; two fingers pan and pinch.
/// - Everywhere, a tap on a legend chip hides or shows its series, and a
///   long press shows only it (again: every series). A spec that binds a
///   point param to its legend (`bind: "legend"`) gets that selection from
///   the chips instead. A tap on a pie's slice reads it.
///
/// The readout card lists every shown series at the scrubbed category, or
/// the readout layer's `tooltip` fields, else its x and y as the axes label
/// them (`VegaLiteInteraction.readout`). A scrub ticks as it crosses a mark:
/// once per category, and at most every `hapticSpacing` points along a
/// continuous axis.
@MainActor
final class VegaLiteChartInteractionView: UIView, VegaLiteSelectionObserver {
    enum Mode { case inline, fullScreen }

    let mode: Mode
    /// A tap with nothing to select or clear, in chat.
    var onOpenFullScreen: (() -> Void)?
    /// A selection a `filter {param}` reads changed: prepare the chart again.
    var onFilterSelectionsChange: ((VegaLiteSelections) -> Void)?
    /// The document's highlight changed: draw the chart again for it.
    var onHighlightChange: ((VegaLiteLinkFields?) -> Void)?
    /// The readout or selection changed (accessibility value).
    var onSummaryChange: (() -> Void)?
    /// The legend hid or showed series: lay the chart out again without them.
    var onHiddenSeriesChange: ((Set<VegaLiteValue>) -> Void)?

    private(set) var layout: VegaLiteLayout?
    /// Where the layout draws, in this view's coordinates.
    private var contentRect: CGRect = .zero
    private var store: VegaLiteSelectionStore?
    private var palette: ThemePalette?

    private let canvas = SelectionCanvas()
    private let brushLayer = CAShapeLayer()
    private let cursorLayer = CAShapeLayer()
    private let dotLayer = CAShapeLayer()
    /// Dims the chips a legend-bound selection leaves out.
    private let legendDimLayer = CAShapeLayer()
    private let readoutView = ReadoutCard()
    /// The scrub's selection ticks, while a scrub runs and haptics are on.
    private var haptics: UISelectionFeedbackGenerator?
    /// Touch and hold in chat, a one-finger pan full screen.
    let scrubGesture: UIGestureRecognizer
    let tapGesture = UITapGestureRecognizer()
    /// A long press on a legend chip: show only its series.
    let legendPress = UILongPressGestureRecognizer()

    /// The readout's row, while one shows.
    private var readout: (layer: Int, row: Int, point: CGPoint)?
    /// The readout follows another block's scrub: the cursor is a plain rule.
    private var following = false
    /// The chart's own params' selections; they never leave it.
    private(set) var selections: VegaLiteSelections = [:]
    private var brushStart: CGFloat?
    /// Where a brush began: it stays in that panel.
    private var brushPanelPoint: CGPoint?
    /// The mark the scrub last ticked on, and where along the axis.
    private var tickKey: AnyHashable?
    private var tickPosition: CGFloat?

    static let hapticSpacing: CGFloat = 8
    /// How far a tap may miss a point or chip, in screen points.
    private static let tapTolerance: CGFloat = 22

    init(mode: Mode) {
        self.mode = mode
        switch mode {
        case .inline:
            let press = UILongPressGestureRecognizer()
            press.minimumPressDuration = 0.3
            press.allowableMovement = 12
            scrubGesture = press
        case .fullScreen:
            let pan = UIPanGestureRecognizer()
            pan.maximumNumberOfTouches = 1
            scrubGesture = pan
        }
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        canvas.isUserInteractionEnabled = false
        addSubview(canvas)
        for shape in [brushLayer, legendDimLayer, cursorLayer, dotLayer] { layer.addSublayer(shape) }
        cursorLayer.lineWidth = 1
        cursorLayer.fillColor = nil
        readoutView.isHidden = true
        addSubview(readoutView)

        tapGesture.addTarget(self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tapGesture)
        scrubGesture.addTarget(self, action: #selector(handleScrub(_:)))
        addGestureRecognizer(scrubGesture)
        legendPress.minimumPressDuration = 0.4
        legendPress.addTarget(self, action: #selector(handleLegendPress(_:)))
        addGestureRecognizer(legendPress)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Configuration

    /// Shows `layout` drawn in `contentRect`. A new layout of the same chart
    /// (a new width, rows filtered again, series hidden) keeps the selections.
    func configure(layout: VegaLiteLayout, contentRect: CGRect, palette: ThemePalette) {
        let sameSize = self.layout?.size == layout.size
        self.layout = layout
        self.palette = palette
        self.contentRect = contentRect
        if !sameSize { hideReadout() }
        applyColors(palette)
        setNeedsLayout()
        redrawSelections()
        onSummaryChange?()
    }

    func setContentRect(_ rect: CGRect) {
        guard rect != contentRect else { return }
        contentRect = rect
        setNeedsLayout()
    }

    /// Joins the document's links; nil detaches.
    func attach(to store: VegaLiteSelectionStore?) {
        guard store !== self.store else { return }
        self.store?.removeObserver(self)
        self.store = store
        store?.addObserver(self)
        hideReadout()
        if store?.scrub != nil { linkChanged(.scrub) }
        onHighlightChange?(store?.highlight?.fields)
    }

    private func applyColors(_ palette: ThemePalette) {
        cursorLayer.strokeColor = palette.ui.comment.cgColor
        dotLayer.fillColor = palette.ui.fg.cgColor
        dotLayer.strokeColor = palette.ui.bgHighlight.cgColor
        dotLayer.lineWidth = 2
        brushLayer.fillColor = palette.ui.fg.withAlphaComponent(0.12).cgColor
        brushLayer.strokeColor = palette.ui.comment.cgColor
        brushLayer.lineWidth = 0.5
        legendDimLayer.fillColor = palette.ui.bgHighlight.withAlphaComponent(0.6).cgColor
        readoutView.apply(palette)
    }

    // MARK: Geometry

    private var scale: CGFloat {
        guard let layout, layout.size.width > 0 else { return 1 }
        return contentRect.width / layout.size.width
    }

    private func toLayout(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - contentRect.minX) / scale, y: (point.y - contentRect.minY) / scale)
    }

    private func toView(_ point: CGPoint) -> CGPoint {
        CGPoint(x: contentRect.minX + point.x * scale, y: contentRect.minY + point.y * scale)
    }

    private func toView(_ rect: CGRect) -> CGRect {
        CGRect(origin: toView(rect.origin), size: CGSize(width: rect.width * scale, height: rect.height * scale))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        canvas.frame = contentRect
        canvas.scale = scale
        for shape in [brushLayer, legendDimLayer, cursorLayer, dotLayer] {
            shape.frame = bounds
            shape.contentsScale = traitCollection.displayScale
        }
        updateBrush()
        updateLegendDim()
        updateCursor()
    }

    // MARK: Links

    func linkChanged(_ change: VegaLiteSelectionStore.Change) {
        switch change {
        case .highlight:
            onHighlightChange?(store?.highlight?.fields)
            onSummaryChange?()
        case .scrub:
            guard let interaction = layout?.interaction, store?.scrub?.source != ObjectIdentifier(self) else { return }
            // One cursor per document: another block's scrub replaces this chart's own.
            // A facet or concat repeats a param in each panel (one site each),
            // but the chart holds one selection per name: clear each name once.
            let ownScrub = Set(interaction.scrubSites.map(\.param.name)).filter { selections[$0] != nil }
            if !ownScrub.isEmpty { set(Dictionary(uniqueKeysWithValues: ownScrub.map { ($0, VegaLiteSelection?.none) })) }
            if let fields = store?.scrub?.fields, let target = interaction.follow(fields) {
                readout = target
                following = true
            } else if readout != nil {
                readout = nil
            }
            updateCursor()
            onSummaryChange?()
        }
    }

    // MARK: Selections

    private func selectionsChanged(_ names: Set<String>) {
        guard let interaction = layout?.interaction else { return }
        if !names.isDisjoint(with: interaction.selectionParams) { redrawSelections() }
        if !names.isDisjoint(with: interaction.brushSites.map(\.param.name)) { updateBrush() }
        if let site = interaction.legendSite, names.contains(site.param.name) { updateLegendDim() }
        if !names.isDisjoint(with: interaction.filterParams) { onFilterSelectionsChange?(selections) }
        onSummaryChange?()
    }

    private func redrawSelections() {
        guard let layout else {
            canvas.items = []
            return
        }
        canvas.layout = layout
        canvas.items = layout.interaction.selectionItems(selections)
        updateLegendDim()
    }

    /// Sets each of this chart's selections (nil empties it).
    private func set(_ changes: [String: VegaLiteSelection?]) {
        var changed = Set<String>()
        for (name, value) in changes where selections[name] != value {
            selections[name] = value
            changed.insert(name)
        }
        if !changed.isEmpty { selectionsChanged(changed) }
    }

    // MARK: Scrub

    @objc private func handleScrub(_ gesture: UIGestureRecognizer) {
        guard let interaction = layout?.interaction else { return }
        let point = toLayout(gesture.location(in: self))
        let brushes = mode == .fullScreen ? interaction.brushSites(at: brushPanelPoint ?? point) : []
        switch gesture.state {
        case .began:
            haptics = AppHaptics.prepareSelectionTicks()
            tickKey = nil
            tickPosition = nil
            if !brushes.isEmpty {
                hideReadout()
                brushStart = point.x
                brushPanelPoint = point
            }
            fallthrough
        case .changed:
            if let start = brushStart {
                var changes: [String: VegaLiteSelection?] = [:]
                for site in brushes { changes[site.param.name] = interaction.interval(site, from: start, to: point.x) }
                set(changes)
            } else {
                scrub(at: point)
            }
        default:
            brushStart = nil
            brushPanelPoint = nil
            haptics = nil
        }
    }

    /// Moves the cursor to the mark nearest `point` (layout coordinates):
    /// sets this chart's scrub params from it, shows its readout, and shares
    /// its x value with the document. On a pie, the slice under the finger;
    /// in a facet or concat, the marks of the panel under it.
    func scrub(at point: CGPoint) {
        guard let interaction = layout?.interaction else { return }
        var changes: [String: VegaLiteSelection?] = [:]
        for site in interaction.scrubSites(at: point) {
            guard let target = interaction.indexes[site.layer]?.nearest(to: point) else { continue }
            changes[site.param.name] = interaction.selection(site, row: target.row)
        }
        var shared: VegaLiteLinkFields?
        if let layer = interaction.readoutLayer(at: point), let target = readoutTarget(interaction, layer: layer, at: point) {
            tick(interaction, layer: layer, target: target)
            readout = (layer, target.row, target.point)
            following = false
            shared = interaction.scrubShare(layer: layer, row: target.row)
        }
        set(changes)
        store?.setScrub(shared, from: self)
        updateCursor()
        onSummaryChange?()
    }

    private func readoutTarget(_ interaction: VegaLiteInteraction, layer: Int, at point: CGPoint) -> VegaLiteHitIndex.Target? {
        if interaction.markType(layer: layer) == .arc { return interaction.slice(at: point)?.target }
        return interaction.nearest(layer: layer, to: point)
    }

    /// A haptic tick when the scrub reaches another mark: a new category, or
    /// a new point at least `hapticSpacing` points along from the last tick.
    private func tick(_ interaction: VegaLiteInteraction, layer: Int, target: VegaLiteHitIndex.Target) {
        // A slice is its own category.
        let isSlice = interaction.markType(layer: layer) == .arc
        let byCategory = isSlice || interaction.stepsThroughCategories(layer: layer)
        let key: AnyHashable = byCategory && !isSlice
            ? AnyHashable(interaction.category(layer: layer, row: target.row)) : AnyHashable(target.row)
        let position = toView(target.point).x
        defer { tickKey = key }
        guard let last = tickKey, key != last else { return }
        if !byCategory, let previous = tickPosition, abs(position - previous) < Self.hapticSpacing { return }
        haptics?.selectionChanged()
        tickPosition = position
    }

    private func hideReadout() {
        readout = nil
        following = false
        updateCursor()
    }

    private func updateCursor() {
        guard let interaction = layout?.interaction, let readout else {
            cursorLayer.path = nil
            dotLayer.path = nil
            readoutView.isHidden = true
            return
        }
        let anchor = toView(readout.point)
        let span = interaction.cursorSpan(layer: readout.layer, row: readout.row)
        let top = toView(CGPoint(x: 0, y: span.lowerBound)).y
        let bottom = toView(CGPoint(x: 0, y: span.upperBound)).y
        let card = interaction.readout(layer: readout.layer, row: readout.row, at: readout.point)
        // The chart's own scrub layer (a rule on a condition) is the cursor
        // when it has one; a chart without, or following another block,
        // draws a plain rule. A slice has none.
        let markType = interaction.markType(layer: readout.layer)
        if following || interaction.scrubSites.isEmpty, markType != .arc {
            let path = UIBezierPath()
            path.move(to: CGPoint(x: anchor.x, y: top))
            path.addLine(to: CGPoint(x: anchor.x, y: bottom))
            cursorLayer.path = path.cgPath
        } else {
            cursorLayer.path = nil
        }
        let dots = UIBezierPath()
        let dotted: [CGPoint] = card.header == nil
            ? ([.line, .area, .point, .circle].contains(markType) ? [readout.point] : [])
            : card.points
        for point in dotted.map(toView) {
            dots.append(UIBezierPath(ovalIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)))
        }
        dotLayer.path = dots.isEmpty ? nil : dots.cgPath
        // A follower shows the crosshair only; its readout is its accessibility value.
        guard !following else {
            readoutView.isHidden = true
            return
        }
        readoutView.show(card)
        readoutView.isHidden = card.lines.isEmpty && card.header == nil
        let size = readoutView.sizeThatFits(CGSize(width: min(bounds.width - 8, 260), height: .greatestFiniteMagnitude))
        let x = min(max(anchor.x - size.width / 2, bounds.minX + 4), bounds.maxX - size.width - 4)
        // Above the plot, clear of the finger; over the title when it must.
        // A slice's card sits beside the pie's top instead of over the slice.
        let y = max(bounds.minY + 4, (markType == .arc ? top : top - size.height - 6))
        readoutView.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func updateBrush() {
        guard let interaction = layout?.interaction else {
            brushLayer.path = nil
            return
        }
        let path = UIBezierPath()
        for span in interaction.brushSpans(selections) {
            let rect = toView(span)
            path.append(UIBezierPath(rect: CGRect(x: rect.minX, y: rect.minY, width: max(rect.width, 1), height: rect.height)))
        }
        brushLayer.path = path.isEmpty ? nil : path.cgPath
    }

    /// A legend-bound selection dims the chips it leaves out, as Vega-Lite
    /// fades its legend entries.
    private func updateLegendDim() {
        guard let interaction = layout?.interaction, let site = interaction.legendSite,
              let selected = selections[site.param.name] else {
            legendDimLayer.path = nil
            return
        }
        let path = UIBezierPath()
        for chip in interaction.legendChips where interaction.legendSelection(chip) != selected {
            let rect = toView(chip.rect)
            path.append(UIBezierPath(roundedRect: rect, cornerRadius: rect.height / 2))
        }
        legendDimLayer.path = path.isEmpty ? nil : path.cgPath
    }

    // MARK: Tap

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        tap(at: toLayout(gesture.location(in: self)))
    }

    /// A tap at `point` (layout coordinates): toggles a legend chip, else
    /// clears a scrub or brush, else highlights (and selects) or clears the
    /// tapped mark, else reads a pie's slice, else opens full screen in chat.
    func tap(at point: CGPoint) {
        guard let interaction = layout?.interaction else {
            if mode == .inline { onOpenFullScreen?() }
            return
        }
        if let chip = interaction.legendChip(at: point, tolerance: Self.tapTolerance / scale) {
            tapLegend(chip, interaction)
            return
        }
        // A tap on another slice moves the pie's readout there, and its highlight.
        if let readout, let slice = interaction.slice(at: point),
           slice.layer != readout.layer || slice.target.row != readout.row {
            self.readout = (slice.layer, slice.target.row, slice.target.point)
            following = false
            store?.toggleHighlight(interaction.tapShare(layer: slice.layer, row: slice.target.row), from: self)
            updateCursor()
            onSummaryChange?()
            return
        }
        var changes: [String: VegaLiteSelection?] = [:]
        let scrubbing = readout != nil || interaction.scrubSites.contains { selections[$0.param.name] != nil }
        let brushed = interaction.brushSites.contains { selections[$0.param.name] != nil }
        if scrubbing || brushed {
            let readSlice = readout.map { interaction.markType(layer: $0.layer) == .arc } ?? false
            for site in interaction.scrubSites + interaction.brushSites { changes[site.param.name] = .some(nil) }
            hideReadout()
            set(changes)
            if store?.scrub != nil { store?.setScrub(nil, from: self) }
            // A slice's readout and its highlight go together.
            if readSlice, store?.highlight?.source == ObjectIdentifier(self) { store?.toggleHighlight(nil, from: self) }
            onSummaryChange?()
            return
        }
        for site in interaction.tapSites(at: point) {
            let hit = interaction.indexes[site.layer]?.hit(at: point, tolerance: Self.tapTolerance / scale, nearest: site.param.nearest)
            let tapped = hit.flatMap { interaction.selection(site, row: $0.row) }
            if let tapped {
                // A tap on the selected mark clears it.
                let next: VegaLiteSelection? = selections[site.param.name] == tapped ? nil : tapped
                changes[site.param.name] = .some(next)
            } else if selections[site.param.name] != nil {
                changes[site.param.name] = .some(nil)
            }
        }
        // The document's highlight: the tapped item's categories, or a tap
        // off every item clears it.
        let shared = interaction.tapShare(at: point, tolerance: Self.tapTolerance / scale)
        let clears = shared == nil && store?.highlight != nil
        if shared != nil { AppHaptics.selectionChanged() }
        if shared != nil || clears { store?.toggleHighlight(shared, from: self) }
        if changes.isEmpty, let slice = interaction.slice(at: point) {
            readout = (slice.layer, slice.target.row, slice.target.point)
            following = false
            updateCursor()
            onSummaryChange?()
            return
        }
        if changes.isEmpty, shared == nil, !clears {
            if mode == .inline { onOpenFullScreen?() }
            return
        }
        set(changes)
        onSummaryChange?()
    }

    /// A chip's tap: sets a legend-bound selection (the selected chip again
    /// clears it), else hides or shows its series.
    private func tapLegend(_ chip: VegaLiteInteraction.LegendChip, _ interaction: VegaLiteInteraction) {
        AppHaptics.selectionChanged()
        if let site = interaction.legendSite, let selection = interaction.legendSelection(chip) {
            set([site.param.name: selections[site.param.name] == selection ? nil : selection])
            onSummaryChange?()
            return
        }
        changeHidden(interaction.toggling(chip), interaction)
    }

    @objc private func handleLegendPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, let interaction = layout?.interaction,
              let chip = interaction.legendChip(at: toLayout(gesture.location(in: self)), tolerance: Self.tapTolerance / scale) else { return }
        if interaction.legendSite != nil {
            tapLegend(chip, interaction)
            return
        }
        AppHaptics.impact(style: .medium)
        changeHidden(interaction.soloing(chip), interaction)
    }

    private func changeHidden(_ hidden: Set<VegaLiteValue>, _ interaction: VegaLiteInteraction) {
        guard hidden != interaction.hiddenSeries else { return }
        hideReadout()
        onHiddenSeriesChange?(hidden)
    }

    // MARK: Gesture arbitration

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let interaction = layout?.interaction else {
            return gestureRecognizer === tapGesture || super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        let point = toLayout(gestureRecognizer.location(in: self))
        let onChip = interaction.legendChip(at: point, tolerance: Self.tapTolerance / scale) != nil
        if gestureRecognizer === legendPress { return onChip }
        guard gestureRecognizer === scrubGesture else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        // A scrub starts on the plot; a press elsewhere keeps the message's own menu.
        guard !onChip, interaction.readoutLayer != nil || !interaction.scrubSites.isEmpty
            || (mode == .fullScreen && !interaction.brushSites.isEmpty) else { return false }
        return interaction.plots.contains { $0.insetBy(dx: -12, dy: -12).contains(point) }
    }

    // MARK: Accessibility

    /// What the readout card says, or which selections are set, and which
    /// series the legend hides, for VoiceOver and UI tests; nil when there
    /// is nothing to say.
    var summary: String? {
        guard let interaction = layout?.interaction else { return nil }
        var parts: [String] = []
        if let readout {
            parts.append(interaction.readout(layer: readout.layer, row: readout.row, at: readout.point).summary)
        } else {
            let names = Set(interaction.sites.map(\.param.name)).union(interaction.selectionParams).sorted()
            parts += names.compactMap { selections[$0]?.summary }
        }
        if let highlight = interaction.highlight {
            parts.append(highlight.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.text)" }.joined(separator: ", ") + " highlighted")
        }
        let hidden = interaction.legendChips.filter { interaction.hiddenSeries.contains($0.value) }.map(\.label)
        if !hidden.isEmpty { parts.append("Hidden: " + hidden.joined(separator: ", ")) }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    /// Whether VoiceOver can step the readout through the marks.
    var isAdjustable: Bool {
        guard let layer = layout?.interaction.readoutLayer else { return false }
        return layout?.interaction.indexes[layer]?.targets.isEmpty == false
    }

    override func accessibilityIncrement() { step(by: 1) }
    override func accessibilityDecrement() { step(by: -1) }

    /// Steps the readout to the next (or previous) mark along the axis.
    func step(by offset: Int) {
        guard let interaction = layout?.interaction, let layer = interaction.readoutLayer,
              let targets = interaction.indexes[layer]?.targets, !targets.isEmpty else { return }
        let current = readout.flatMap { readout in targets.firstIndex { $0.row == readout.row } }
        let next = current.map { min(max($0 + offset, 0), targets.count - 1) } ?? (offset >= 0 ? 0 : targets.count - 1)
        scrub(at: targets[next].point)
    }
}

/// Draws the selection layers' items, scaled from layout coordinates.
private final class SelectionCanvas: UIView {
    var layout: VegaLiteLayout?
    var items: [VegaLiteLayout.Item] = [] {
        didSet { setNeedsDisplay() }
    }
    var scale: CGFloat = 1 {
        didSet { if scale != oldValue { setNeedsDisplay() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ rect: CGRect) {
        guard let layout, !items.isEmpty, let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.scaleBy(x: scale, y: scale)
        layout.draw(items, in: ctx, at: .zero)
    }
}

/// The readout card: the category in bold, then one line per series with a
/// dot in its colour, or the readout fields.
private final class ReadoutCard: UIView {
    private let label = UILabel()
    private static let inset = UIEdgeInsets(top: 6, left: 9, bottom: 6, right: 9)
    private var textColor: UIColor = .label
    private var headerColor: UIColor = .label

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.cornerRadius = 8
        layer.borderWidth = 0.5
        label.numberOfLines = 0
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(_ palette: ThemePalette) {
        backgroundColor = palette.ui.bgDark.withAlphaComponent(0.94)
        layer.borderColor = palette.ui.comment.withAlphaComponent(0.5).cgColor
        textColor = palette.ui.fg
        headerColor = palette.ui.comment
    }

    func show(_ readout: VegaLiteInteraction.Readout) {
        let text = NSMutableAttributedString()
        let font = AppFont.systemSmall
        if let header = readout.header {
            text.append(NSAttributedString(string: header, attributes: [
                .font: UIFont.systemFont(ofSize: font.pointSize, weight: .semibold), .foregroundColor: headerColor,
            ]))
        }
        for line in readout.lines {
            if text.length > 0 { text.append(NSAttributedString(string: "\n")) }
            if let color = line.color {
                text.append(NSAttributedString(string: "● ", attributes: [.font: font, .foregroundColor: UIColor(cgColor: color)]))
            }
            text.append(NSAttributedString(string: line.text, attributes: [.font: font, .foregroundColor: textColor]))
        }
        label.attributedText = text
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let inner = CGSize(width: size.width - Self.inset.left - Self.inset.right, height: size.height)
        let fit = label.sizeThatFits(inner)
        return CGSize(width: ceil(fit.width) + Self.inset.left + Self.inset.right, height: ceil(fit.height) + Self.inset.top + Self.inset.bottom)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.inset(by: Self.inset)
    }
}
