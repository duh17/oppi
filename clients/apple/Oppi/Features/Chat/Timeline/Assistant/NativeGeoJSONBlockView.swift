import UIKit

/// Inline GeoJSON/TopoJSON map for markdown fences.
///
/// Open fences stay a code block. Closed fences show the production MapKit
/// view. Tap opens the document-viewer chrome with Rendered/Source.
///
/// The map links with the other blocks of its document by column name
/// (`VegaLiteLinking`, `VegaLiteSelectionStore`), through its points'
/// `properties` and its lines' per-vertex `coordinateProperties`
/// (`GeoJSONLinkedFeatures`): a scrub on a pace chart puts a dot on the
/// route's nearest vertex, and a lap tap lights up that lap's stretch. A tap
/// on a point or the line shares that point's or vertex's category and
/// id-like columns (`VegaLiteLinking.tapColumns`); a tap elsewhere clears
/// the highlight, and with nothing to clear opens the map.
@MainActor
final class NativeGeoJSONBlockView: UIView, VegaLiteSelectionObserver {
    private let codeBlockView = NativeCodeBlockView()
    private var mapView: GeoJSONMapView?
    /// The document's chart categories a tap shares.
    private var categories: Set<String> = []
    /// The map's points and vertices with their fields, read from `linkPlan`
    /// the first time a link or a tap needs them (nil: not GeoJSON).
    private var linkPlan: GeoJSONViewerPlan?
    private var readFeatures: GeoJSONLinkedFeatures??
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
    /// The still an export shows instead of the live map (`applyAsStill`).
    private var stillView: UIImageView?
    private var reviewCommentSelectionRouter: ReviewCommentSelectionRouter?
    private var reviewCommentSourceContext: ReviewCommentSourceContext?

    /// The height a closed map block stands at, inline and in an export.
    static let inlineHeight: CGFloat = 220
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
        codeBlockView.apply(language: language, code: code, palette: palette, isOpen: isOpen)
        isAccessibilityElement = false
        accessibilityIdentifier = nil
    }

    /// Shows the map. `categories` are the fields the document's charts use as
    /// categories (`VegaLiteChartLoader.linkedColumns`).
    func applyAsMap(
        code: String,
        kind: GeoJSONViewerPlan.Kind,
        categories: Set<String> = [],
        palette: ThemePalette
    ) {
        currentCode = code
        currentKind = kind
        let plan = GeoJSONViewerPlan.resolved(
            path: kind == .topojson ? "inline.topojson" : "inline.geojson",
            text: code
        )
        self.categories = categories
        if let mapView, mapView.displays(plan) {
            showMap(mapView)
            return
        }
        mapView?.removeFromSuperview()
        let next = GeoJSONMapView(plan: plan, allowsInteraction: false)
        next.translatesAutoresizingMaskIntoConstraints = false
        addSubview(next)
        NSLayoutConstraint.activate([
            next.topAnchor.constraint(equalTo: topAnchor),
            next.leadingAnchor.constraint(equalTo: leadingAnchor),
            next.trailingAnchor.constraint(equalTo: trailingAnchor),
            next.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        mapView = next
        linkPlan = plan
        readFeatures = nil
        showLinks()
        showMap(next)
    }

    /// What the map links, read on first use.
    private var features: GeoJSONLinkedFeatures? {
        if let readFeatures { return readFeatures }
        let read = linkPlan?.geoJSONData.flatMap(GeoJSONLinkedFeatures.read)
        readFeatures = .some(read)
        return read
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        let store = enclosingVegaLiteSelections ?? ownSelections
        guard store !== self.store else { return }
        self.store?.removeObserver(self)
        self.store = store
        store.addObserver(self)
        showLinks()
    }

    func linkChanged(_ change: VegaLiteSelectionStore.Change) {
        showLinks()
    }

    /// Marks what the document shares: the scrub's vertex as a dot, a
    /// highlighted lap's vertices as a stretch of line.
    private func showLinks() {
        guard let mapView else { return }
        let shares = [(store?.scrub, true), (store?.highlight, false)].compactMap { shared, isScrub in shared.map { ($0, isScrub) } }
        guard !shares.isEmpty, let features else {
            mapView.highlight(GeoJSONLinkedFeatures.Marks(), in: GeoJSONLinkedFeatures.empty)
            updateSelectionSummary(nil)
            return
        }
        let rows = features.rows
        var marks = GeoJSONLinkedFeatures.Marks()
        var parts: [String] = []
        for (shared, isScrub) in shares {
            let matched: [Int] = isScrub ? rows.scrubRow(shared.fields).map { [$0] } ?? [] : rows.rows(matching: shared.fields) ?? []
            guard !matched.isEmpty else { continue }
            let own = features.marks(matched)
            marks.points += own.points
            marks.runs += own.runs
            let text = shared.fields.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.text)" }.joined(separator: ", ")
            parts.append("\(text), \(matched.count) points")
        }
        mapView.highlight(marks, in: features)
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
        guard let features, let mapView, let store else {
            _ = openMapPreview()
            return
        }
        let point = gesture.location(in: mapView)
        if let row = mapView.linkedRow(near: point, in: features, tolerance: Self.tapTolerance) {
            let rows = features.rows
            let shared = rows.share(row: row, columns: VegaLiteLinking.tapColumns(rows.table.fields, categories: categories))
            if !shared.isEmpty {
                AppHaptics.selectionChanged()
                store.toggleHighlight(shared, from: self)
                return
            }
        }
        if store.highlight != nil {
            store.toggleHighlight(nil, from: self)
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
    }

    /// The block as an image or PDF export captures it: the still of its map
    /// that export prepared (`GeoJSONMapSnapshot`), in place of the live map,
    /// which has no tiles to draw off screen. False when no still was prepared
    /// at `width`, so the caller applies the map itself.
    @discardableResult
    func applyAsStill(code: String, kind: GeoJSONViewerPlan.Kind, width: CGFloat) -> Bool {
        let plan = GeoJSONViewerPlan.resolved(
            path: kind == .topojson ? "inline.topojson" : "inline.geojson",
            text: code
        )
        let size = CGSize(width: width, height: Self.inlineHeight)
        guard width > 0, let image = GeoJSONMapSnapshot.cached(plan: plan, size: size) else { return false }
        currentCode = code
        currentKind = kind
        codeBlockView.isHidden = true
        mapView?.isHidden = true
        isShowingMap = false
        let still = stillView ?? UIImageView()
        still.image = image
        still.contentMode = .scaleAspectFill
        still.clipsToBounds = true
        still.isAccessibilityElement = false
        still.accessibilityIdentifier = "geojson.still"
        if still.superview == nil {
            still.translatesAutoresizingMaskIntoConstraints = false
            addSubview(still)
            NSLayoutConstraint.activate([
                still.topAnchor.constraint(equalTo: topAnchor),
                still.leadingAnchor.constraint(equalTo: leadingAnchor),
                still.trailingAnchor.constraint(equalTo: trailingAnchor),
                still.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        stillView = still
        unavailableHeightConstraint?.isActive = false
        mapHeightConstraint?.isActive = true
        invalidateIntrinsicContentSize()
        return true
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
