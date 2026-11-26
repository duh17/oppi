import UIKit

/// The live layer over a chart's still drawing: the selection layers drawn
/// for the document's selections, the scrub cursor and its readout, an
/// interval's brush band, and the gestures that set them.
///
/// Gestures (view grammar §4):
/// - In chat (`.inline`) the chart is a still card the timeline scrolls
///   past: a plain swipe scrolls. Touch and hold, then drag, to scrub.
///   Lifting keeps the cursor and readout (so they can be read, and a
///   later comment can anchor to them) until a tap on this chart or another
///   sharing the scrub param. A tap on a bar or point selects it (a tap param), a tap
///   on the selected one or on empty plot clears it, and a tap with nothing
///   to clear opens the chart full screen. Intervals are brushed full screen
///   only, so a drag in chat never fights the scroll.
/// - Full screen (`.fullScreen`) a one-finger drag on the plot scrubs, or
///   brushes when the chart defines an interval; two fingers pan and pinch.
///
/// The readout names the readout layer's `tooltip` fields, else its x and
/// y as the axes label them. A scrub ticks once per category (a bar) or
/// every `hapticSpacing` points along a continuous axis.
@MainActor
final class VegaLiteChartInteractionView: UIView, VegaLiteSelectionObserver {
    enum Mode { case inline, fullScreen }

    let mode: Mode
    /// A tap with nothing to select or clear, in chat.
    var onOpenFullScreen: (() -> Void)?
    /// A selection a `filter {param}` reads changed: prepare the chart again.
    var onFilterSelectionsChange: ((VegaLiteSelections) -> Void)?
    /// The readout or selection changed (accessibility value).
    var onSummaryChange: (() -> Void)?

    private(set) var layout: VegaLiteLayout?
    /// Where the layout draws, in this view's coordinates.
    private var contentRect: CGRect = .zero
    private var store: VegaLiteSelectionStore?
    private var palette: ThemePalette?

    private let canvas = SelectionCanvas()
    private let brushLayer = CAShapeLayer()
    private let cursorLayer = CAShapeLayer()
    private let dotLayer = CAShapeLayer()
    private let readoutView = ReadoutBubble()
    /// The scrub's selection ticks, while a scrub runs and haptics are on.
    private var haptics: UISelectionFeedbackGenerator?
    /// Touch and hold in chat, a one-finger pan full screen.
    let scrubGesture: UIGestureRecognizer
    let tapGesture = UITapGestureRecognizer()

    /// The readout's row, while one shows.
    private var readout: (layer: Int, row: Int, point: CGPoint)?
    /// What this chart's last scrub set, to notice another block taking over.
    private var scrubbed: VegaLiteSelections = [:]
    private var brushStart: CGFloat?
    private var tickKey: AnyHashable?

    static let hapticSpacing: CGFloat = 20
    /// How far a tap may miss a point, in screen points.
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
        for shape in [brushLayer, cursorLayer, dotLayer] { layer.addSublayer(shape) }
        cursorLayer.lineWidth = 1
        cursorLayer.fillColor = nil
        readoutView.isHidden = true
        addSubview(readoutView)

        tapGesture.addTarget(self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tapGesture)
        scrubGesture.addTarget(self, action: #selector(handleScrub(_:)))
        addGestureRecognizer(scrubGesture)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Configuration

    /// Shows `layout` drawn in `contentRect`. A new layout of the same chart
    /// (a new width, or rows filtered again) keeps the selections.
    func configure(layout: VegaLiteLayout, contentRect: CGRect, palette: ThemePalette) {
        let sameSize = self.layout?.size == layout.size
        self.layout = layout
        self.palette = palette
        self.contentRect = contentRect
        if !sameSize { hideReadout() }
        applyColors(palette)
        setNeedsLayout()
        redrawSelections()
    }

    func setContentRect(_ rect: CGRect) {
        guard rect != contentRect else { return }
        contentRect = rect
        setNeedsLayout()
    }

    /// Joins the document's selections; nil detaches.
    func attach(to store: VegaLiteSelectionStore?) {
        guard store !== self.store else { return }
        self.store?.removeObserver(self)
        self.store = store
        store?.addObserver(self)
        scrubbed = [:]
        hideReadout()
        redrawSelections()
    }

    var selections: VegaLiteSelections { store?.selections ?? [:] }

    private func applyColors(_ palette: ThemePalette) {
        cursorLayer.strokeColor = palette.ui.comment.cgColor
        dotLayer.fillColor = palette.ui.fg.cgColor
        dotLayer.strokeColor = palette.ui.bgHighlight.cgColor
        dotLayer.lineWidth = 2
        brushLayer.fillColor = palette.ui.fg.withAlphaComponent(0.12).cgColor
        brushLayer.strokeColor = palette.ui.comment.cgColor
        brushLayer.lineWidth = 0.5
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

    override func layoutSubviews() {
        super.layoutSubviews()
        canvas.frame = contentRect
        canvas.scale = scale
        for shape in [brushLayer, cursorLayer, dotLayer] {
            shape.frame = bounds
            shape.contentsScale = traitCollection.displayScale
        }
        updateBrush()
        updateCursor()
    }

    // MARK: Selections

    func selectionsChanged(_ names: Set<String>) {
        guard let interaction = layout?.interaction else { return }
        // Another block scrubbed or cleared this chart's scrub params.
        if readout != nil, interaction.scrubSites.contains(where: { selections[$0.param.name] != scrubbed[$0.param.name] }) {
            hideReadout()
        }
        if !names.isDisjoint(with: interaction.selectionParams) { redrawSelections() }
        if !names.isDisjoint(with: interaction.brushSites.map(\.param.name)) { updateBrush() }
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
    }

    private func set(_ changes: [String: VegaLiteSelection?]) {
        store?.update(changes)
    }

    // MARK: Scrub

    @objc private func handleScrub(_ gesture: UIGestureRecognizer) {
        guard let interaction = layout?.interaction else { return }
        let point = toLayout(gesture.location(in: self))
        let brushes = mode == .fullScreen ? interaction.brushSites : []
        switch gesture.state {
        case .began:
            haptics = AppHaptics.prepareSelectionTicks()
            tickKey = nil
            if !brushes.isEmpty {
                hideReadout()
                brushStart = point.x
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
            haptics = nil
        }
    }

    /// Moves the cursor to the mark nearest `point` (layout coordinates):
    /// sets this chart's scrub params from it and shows its readout.
    func scrub(at point: CGPoint) {
        guard let interaction = layout?.interaction else { return }
        var changes: [String: VegaLiteSelection?] = [:]
        for site in interaction.scrubSites {
            guard let target = interaction.indexes[site.layer]?.nearest(to: point) else { continue }
            changes[site.param.name] = interaction.selection(site, row: target.row)
        }
        scrubbed = changes.compactMapValues { $0 }
        if let layer = interaction.readoutLayer, let target = interaction.indexes[layer]?.nearest(to: point) {
            let key: AnyHashable = interaction.stepsThroughCategories(layer: layer)
                ? AnyHashable(interaction.category(layer: layer, row: target.row))
                : AnyHashable(Int((toView(target.point).x / Self.hapticSpacing).rounded(.down)))
            if tickKey != nil, key != tickKey { haptics?.selectionChanged() }
            tickKey = key
            readout = (layer, target.row, target.point)
        }
        set(changes)
        updateCursor()
        onSummaryChange?()
    }

    private func hideReadout() {
        readout = nil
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
        let top = toView(CGPoint(x: 0, y: interaction.plot.minY)).y
        let bottom = toView(CGPoint(x: 0, y: interaction.plot.maxY)).y
        // The chart's own scrub layer (a rule on a condition) is the cursor
        // when it has one; a chart without draws a plain rule.
        if interaction.scrubSites.isEmpty {
            let path = UIBezierPath()
            path.move(to: CGPoint(x: anchor.x, y: top))
            path.addLine(to: CGPoint(x: anchor.x, y: bottom))
            cursorLayer.path = path.cgPath
        } else {
            cursorLayer.path = nil
        }
        switch interaction.markType(layer: readout.layer) {
        case .line, .area, .point, .circle:
            dotLayer.path = UIBezierPath(ovalIn: CGRect(x: anchor.x - 4, y: anchor.y - 4, width: 8, height: 8)).cgPath
        default:
            dotLayer.path = nil
        }
        readoutView.text = interaction.readoutLines(layer: readout.layer, row: readout.row).joined(separator: "\n")
        readoutView.isHidden = readoutView.text.isEmpty
        let size = readoutView.sizeThatFits(CGSize(width: min(bounds.width - 8, 240), height: .greatestFiniteMagnitude))
        let x = min(max(anchor.x - size.width / 2, bounds.minX + 4), bounds.maxX - size.width - 4)
        // Above the plot, clear of the finger; over the title when it must.
        let y = max(bounds.minY + 4, top - size.height - 6)
        readoutView.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func updateBrush() {
        guard let interaction = layout?.interaction else {
            brushLayer.path = nil
            return
        }
        let path = UIBezierPath()
        for span in interaction.brushSpans(selections) {
            let a = toView(CGPoint(x: span.lowerBound, y: interaction.plot.minY))
            let b = toView(CGPoint(x: span.upperBound, y: interaction.plot.maxY))
            path.append(UIBezierPath(rect: CGRect(x: a.x, y: a.y, width: max(b.x - a.x, 1), height: b.y - a.y)))
        }
        brushLayer.path = path.isEmpty ? nil : path.cgPath
    }

    // MARK: Tap

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        tap(at: toLayout(gesture.location(in: self)))
    }

    /// A tap at `point` (layout coordinates): clears a scrub or brush, else
    /// selects or clears the tapped mark, else opens full screen in chat.
    func tap(at point: CGPoint) {
        guard let interaction = layout?.interaction else {
            if mode == .inline { onOpenFullScreen?() }
            return
        }
        var changes: [String: VegaLiteSelection?] = [:]
        let scrubbing = readout != nil || interaction.scrubSites.contains { selections[$0.param.name] != nil }
        let brushed = interaction.brushSites.contains { selections[$0.param.name] != nil }
        if scrubbing || brushed {
            for site in interaction.scrubSites + interaction.brushSites { changes[site.param.name] = .some(nil) }
            hideReadout()
            scrubbed = [:]
            set(changes)
            onSummaryChange?()
            return
        }
        for site in interaction.tapSites {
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
        if changes.isEmpty {
            if mode == .inline { onOpenFullScreen?() }
            return
        }
        set(changes)
        onSummaryChange?()
    }

    // MARK: Gesture arbitration

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === scrubGesture else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        // A scrub starts on the plot; a press elsewhere keeps the message's own menu.
        guard let interaction = layout?.interaction, interaction.readoutLayer != nil || !interaction.scrubSites.isEmpty
            || (mode == .fullScreen && !interaction.brushSites.isEmpty) else { return false }
        let point = toLayout(gestureRecognizer.location(in: self))
        return interaction.plot.insetBy(dx: -12, dy: -12).contains(point)
    }

    // MARK: Accessibility

    /// What the readout says, or which selections are set, for VoiceOver
    /// and UI tests; nil when nothing is selected.
    var summary: String? {
        if let interaction = layout?.interaction, let readout {
            return interaction.readoutLines(layer: readout.layer, row: readout.row).joined(separator: ", ")
        }
        guard let interaction = layout?.interaction else { return nil }
        let names = Set(interaction.sites.map(\.param.name)).union(interaction.selectionParams).sorted()
        let parts = names.compactMap { name -> String? in
            switch selections[name] {
            case .point(let fields)?:
                return fields.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.string)" }.joined(separator: ", ") + " selected"
            case .interval(let field, let low, let high)?:
                return "\(field) \(VegaLiteValue.formatNumber(low)) to \(VegaLiteValue.formatNumber(high)) selected"
            case nil:
                return nil
            }
        }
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

/// The readout: a small rounded label above the plot.
private final class ReadoutBubble: UIView {
    private let label = UILabel()
    private static let inset = UIEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)

    var text: String {
        get { label.text ?? "" }
        set { label.text = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.cornerRadius = 7
        layer.borderWidth = 0.5
        label.font = AppFont.systemSmall
        label.numberOfLines = 0
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func apply(_ palette: ThemePalette) {
        backgroundColor = palette.ui.bgDark.withAlphaComponent(0.94)
        layer.borderColor = palette.ui.comment.withAlphaComponent(0.5).cgColor
        label.textColor = palette.ui.fg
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
