import UIKit

/// Inline GeoJSON/TopoJSON map for markdown fences.
///
/// Open fences stay a code block. Closed fences show the production MapKit
/// view. Tap opens the document-viewer chrome with Rendered/Source.
///
/// With `select=PARAM` (or a comma-separated list) the map joins selections
/// the ` ```vega-lite ` blocks of the same document define (`VegaLiteLinks`,
/// `VegaLiteSelectionStore`): the points and line vertices they hold are marked
/// (`GeoJSONLinkedFeatures`), so with `select=scrub,lap` a scrub on the pace
/// chart moves a dot along the route and a lap tap lights up that lap's
/// stretch. A tap on a point or the line sets each param from that point's or
/// vertex's fields; a tap elsewhere clears them, and with nothing to clear
/// opens the map. A param no block defines leaves a one-line note on the map.
@MainActor
final class NativeGeoJSONBlockView: UIView, VegaLiteSelectionObserver {
    private let codeBlockView = NativeCodeBlockView()
    private var mapView: GeoJSONMapView?
    private let noteLabel: UILabel = {
        let label = UILabel()
        label.font = AppFont.systemSmall
        label.numberOfLines = 0
        label.layer.cornerRadius = 6
        label.clipsToBounds = true
        label.isHidden = true
        label.translatesAutoresizingMaskIntoConstraints = false
        label.accessibilityIdentifier = "geojson.note"
        return label
    }()
    /// The selections this map joins, and what it links.
    private var link: (links: VegaLiteLinks, features: GeoJSONLinkedFeatures)?
    /// Selections when no enclosing document shares its own.
    private let ownSelections = VegaLiteSelectionStore()
    private var store: VegaLiteSelectionStore?
    private var selectionSummary: String?
    /// How far a tap may miss a point or the line, in points.
    private static let tapTolerance: CGFloat = 22
    private var mapHeightConstraint: NSLayoutConstraint?
    private var unavailableHeightConstraint: NSLayoutConstraint?
    private var currentCode: String?
    private var currentKind: GeoJSONViewerPlan.Kind = .geojson
    private var isShowingMap = false
    private var reviewCommentSelectionRouter: ReviewCommentSelectionRouter?
    private var reviewCommentSourceContext: ReviewCommentSourceContext?

    private static let inlineHeight: CGFloat = 220
    /// A block with no map has no map to look at: it says so at the height of a
    /// sentence instead of holding the map's box open.
    private static let unavailableHeight: CGFloat = 140

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configureReviewCommentSelection(
        router: ReviewCommentSelectionRouter?,
        sourceContext: ReviewCommentSourceContext?
    ) {
        reviewCommentSelectionRouter = router
        reviewCommentSourceContext = sourceContext
    }

    func applyAsCode(language: String?, code: String, palette: ThemePalette, isOpen: Bool) {
        currentCode = code
        codeBlockView.isHidden = false
        mapView?.isHidden = true
        mapHeightConstraint?.isActive = false
        unavailableHeightConstraint?.isActive = false
        isShowingMap = false
        noteLabel.isHidden = true
        codeBlockView.apply(language: language, code: code, palette: palette, isOpen: isOpen)
        isAccessibilityElement = false
        accessibilityIdentifier = nil
    }

    /// Shows the map. `select` is the fence's `select=`, and `params` the
    /// document's selection params (`VegaLiteChartLoader.linkedParams`).
    func applyAsMap(
        code: String,
        kind: GeoJSONViewerPlan.Kind,
        select: String? = nil,
        params: [String: VegaLiteLinkedParam] = [:],
        palette: ThemePalette
    ) {
        currentCode = code
        currentKind = kind
        let plan = GeoJSONViewerPlan.resolved(
            path: kind == .topojson ? "inline.topojson" : "inline.geojson",
            text: code
        )
        let links = VegaLiteLinks(select: select, params: params)
        noteLabel.textColor = palette.ui.fg
        noteLabel.backgroundColor = palette.ui.bgDark.withAlphaComponent(0.85)
        noteLabel.text = links.note.map { " " + $0.replacingOccurrences(of: "`", with: "") + " " }
        noteLabel.isHidden = links.note == nil
        if let mapView, mapView.displays(plan) {
            if link?.links != links { relink(links, plan: plan) }
            showMap(mapView)
            return
        }
        mapView?.removeFromSuperview()
        let next = GeoJSONMapView(plan: plan, allowsInteraction: false)
        next.translatesAutoresizingMaskIntoConstraints = false
        insertSubview(next, belowSubview: noteLabel)
        NSLayoutConstraint.activate([
            next.topAnchor.constraint(equalTo: topAnchor),
            next.leadingAnchor.constraint(equalTo: leadingAnchor),
            next.trailingAnchor.constraint(equalTo: trailingAnchor),
            next.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        mapView = next
        relink(links, plan: plan)
        showMap(next)
    }

    /// Reads what the map links when it joins a defined param.
    private func relink(_ links: VegaLiteLinks, plan: GeoJSONViewerPlan) {
        link = nil
        if !links.joined.isEmpty, let data = plan.geoJSONData, let features = GeoJSONLinkedFeatures.read(data) {
            link = (links, features)
        }
        showSelection()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        let store = enclosingVegaLiteSelections ?? ownSelections
        guard store !== self.store else { return }
        self.store?.removeObserver(self)
        self.store = store
        store.addObserver(self)
        showSelection()
    }

    func selectionsChanged(_ names: Set<String>) {
        guard let link, !names.isDisjoint(with: link.links.names) else { return }
        showSelection()
    }

    /// Marks what each joined selection holds: a scrub's vertex as a dot, a
    /// lap's vertices as a stretch of line.
    private func showSelection() {
        guard let mapView else { return }
        guard let link else {
            mapView.highlight(GeoJSONLinkedFeatures.Marks(), in: GeoJSONLinkedFeatures.empty)
            updateSelectionSummary(nil)
            return
        }
        let selections = store?.selections ?? [:]
        var marks = GeoJSONLinkedFeatures.Marks()
        var parts: [String] = []
        for (joined, rows) in zip(link.links.joined, link.links.rows(link.features.rows, in: selections)) {
            let own = link.features.marks(rows)
            marks.points += own.points
            marks.runs += own.runs
            if let selection = selections[joined.name] { parts.append("\(selection.summary), \(rows.count) points") }
        }
        mapView.highlight(marks, in: link.features)
        updateSelectionSummary(parts.isEmpty ? nil : parts.joined(separator: "; "))
    }

    /// The block's accessibility value: what is selected and how many points show it.
    private func updateSelectionSummary(_ summary: String?) {
        guard summary != selectionSummary else { return }
        selectionSummary = summary
        if isShowingMap { accessibilityValue = summary }
    }

    override func accessibilityActivate() -> Bool {
        openMapPreview()
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard let link, let mapView, let store else {
            _ = openMapPreview()
            return
        }
        let point = gesture.location(in: mapView)
        let selected = link.links.joined.filter { store.selections[$0.name] != nil }
        if let row = mapView.linkedRow(near: point, in: link.features, tolerance: Self.tapTolerance) {
            let held = link.links.rows(link.features.rows, in: store.selections).contains { $0.contains(row) }
            let changes = link.links.tap(row: row, of: link.features.rows, selected: held)
            if !changes.isEmpty {
                AppHaptics.selectionChanged()
                store.update(changes)
                return
            }
        }
        if !selected.isEmpty {
            store.update(Dictionary(uniqueKeysWithValues: selected.map { ($0.name, VegaLiteSelection?.none) }))
        } else {
            _ = openMapPreview()
        }
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        codeBlockView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(codeBlockView)
        NSLayoutConstraint.activate([
            codeBlockView.topAnchor.constraint(equalTo: topAnchor),
            codeBlockView.leadingAnchor.constraint(equalTo: leadingAnchor),
            codeBlockView.trailingAnchor.constraint(equalTo: trailingAnchor),
            codeBlockView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        let height = heightAnchor.constraint(equalToConstant: Self.inlineHeight)
        height.isActive = false
        mapHeightConstraint = height

        let unavailableHeight = heightAnchor.constraint(equalToConstant: Self.unavailableHeight)
        unavailableHeight.isActive = false
        unavailableHeightConstraint = unavailableHeight

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)

        addSubview(noteLabel)
        NSLayoutConstraint.activate([
            noteLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            noteLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            noteLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
        ])
    }

    private func showMap(_ view: GeoJSONMapView) {
        codeBlockView.isHidden = true
        view.isHidden = false
        let isUnavailable = view.isUnavailable
        mapHeightConstraint?.isActive = !isUnavailable
        unavailableHeightConstraint?.isActive = isUnavailable
        // An unavailable block has nothing to open full screen, so it is not a
        // control; the map's own load state reads the words to VoiceOver.
        isShowingMap = !isUnavailable
        isAccessibilityElement = false
        accessibilityIdentifier = nil
        accessibilityLabel = nil
        accessibilityHint = nil
        accessibilityTraits = []
        if !isUnavailable {
            isAccessibilityElement = true
            accessibilityIdentifier = "geojson.diagram.open"
            accessibilityLabel = currentKind.fileKind.displayLabel
            accessibilityHint = String(localized: "Opens map full screen")
            accessibilityTraits = [.button]
            accessibilityValue = selectionSummary
        }
        invalidateIntrinsicContentSize()
        ToolTimelineRowPresentationHelpers.forceInvalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    @discardableResult
    private func openMapPreview() -> Bool {
        guard let code = currentCode, isShowingMap else { return false }
        let content = FullScreenCodeContent.document(.geoJSON(text: code, filePath: nil))
        ToolTimelineRowPresentationHelpers.presentFullScreenContent(
            content,
            from: self,
            reviewCommentSelectionRouter: reviewCommentSelectionRouter,
            reviewCommentSessionId: reviewCommentSourceContext?.sessionId,
            reviewCommentSourceLabel: reviewCommentSourceContext?.sourceLabel
        )
        return true
    }
}
