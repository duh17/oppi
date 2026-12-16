import UIKit

/// Inline GeoJSON/TopoJSON map for markdown fences and embedded map files
/// (`![[route.geojson]]`).
///
/// Open fences stay a code block. Closed fences show the production MapKit
/// view. A file reads through the chart loader's versioned reads
/// (`VegaLiteChartLoader.loadMap`), shows "Loading map…" at the map's height
/// until it arrives, and a chart's card when it cannot be shown. Tap opens the
/// document-viewer chrome with Rendered/Source.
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
    private var currentData: Data?
    private var currentFormat: FormatID = .geojson
    private var isShowingMap = false
    /// The embedded file the block shows (`applyAsMap(file:)`), with the
    /// identity it reads through; nil for a fence.
    private var file: (embed: MarkdownDataEmbed, identity: MarkdownResourceAccess.Identity)?
    private var loadTask: Task<Void, Never>?
    /// Asks an embedded source again as its answer ages, through `reload`.
    private let sourceRefresh = LiveSourceRefresh()
    private var reload: (() -> Void)?
    /// "Loading map…" or the card, in the map's place.
    private var placeholder: UIView?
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
        forgetFile()
        currentData = Data(code.utf8)
        codeBlockView.isHidden = false
        mapView?.isHidden = true
        mapHeightConstraint?.isActive = false
        unavailableHeightConstraint?.isActive = false
        isShowingMap = false
        codeBlockView.apply(language: language, code: code, palette: palette, isOpen: isOpen)
        isAccessibilityElement = false
        accessibilityIdentifier = nil
    }

    /// Shows a closed fence's map. `categories` are the fields the document's
    /// charts use as categories (`VegaLiteChartLoader.linkedColumns`).
    func applyAsMap(
        code: String,
        format: FormatID,
        categories: Set<String> = [],
        palette: ThemePalette
    ) {
        forgetFile()
        drawMap(code: code, format: format, categories: categories)
    }

    /// Shows the map of a file the document embeds: the bytes last read at
    /// once, then asked for again holding its version, so an unchanged file
    /// answers `304` and nothing redraws. A file that cannot be read gets a
    /// chart's card; one that cannot be reached now keeps the map drawn. An
    /// export passes `stillWidth` for the still it prepared at that width.
    func applyAsMap(
        file embed: MarkdownDataEmbed,
        access: MarkdownResourceAccess,
        categories: Set<String>,
        palette: ThemePalette,
        stillWidth: CGFloat? = nil
    ) {
        if shows(embed, access: access), isShowingMap || placeholder != nil || loadTask != nil {
            self.categories = categories
            return
        }
        // The same map whose document's live data changed (a control's value)
        // stays drawn until the new one is read.
        let holdsMap = isShowingMap && file?.embed == embed && file?.identity.hasSameOrigin(as: access.identity) == true
        forgetFile()
        file = (embed, access.identity)
        if access.identity.liveData == .notLoaded, embed.sourcePath != nil {
            // Nothing reads a source before the person asks for the document's live data.
            showPlaceholder(
                VegaLiteFallbackCardView(liveDataGate: embed.filePath, title: nil, subject: .map, palette: palette),
                keepsMapHeight: false
            )
            return
        }
        guard case .map(let format) = embed.kind.presentation else {
            preconditionFailure("a \(embed.kind) table never draws as a map")
        }
        let draw = { [weak self] (data: Data) in
            guard let self else { return }
            if let stillWidth, self.applyAsStill(data: data, format: format, width: stillWidth) { return }
            self.drawMap(data: data, format: format, categories: categories)
        }
        if let data = VegaLiteChartLoader.cachedMap(embed, access: access) {
            draw(data)
        } else if let failure = VegaLiteChartLoader.preparedMapFailure(embed, access: access) {
            // An export prepared this map and could not read it: its draw
            // cannot wait, so the block shows the card now.
            showCard(failure, embed: embed, palette: palette)
            return
        } else if !holdsMap {
            showLoading(palette: palette)
        }
        sourceRefresh.onFire = { [weak self] in self?.reload?() }
        reload = { [weak self] in
            guard let self, self.loadTask == nil, self.shows(embed, access: access) else { return }
            self.loadTask = Task { [weak self] in
                let result = await VegaLiteChartLoader.loadMap(embed, access: access)
                guard !Task.isCancelled, let self, self.shows(embed, access: access) else { return }
                self.loadTask = nil
                if case .success(let data) = result, data != self.currentData { draw(data) }
                self.sourceRefresh.schedule(
                    at: VegaLiteChartLoader.sourceRefreshDeadline(embed, access: access),
                    for: self,
                    clock: access.liveSourceClock
                )
            }
        }
        loadTask = Task { [weak self] in
            let result = await VegaLiteChartLoader.loadMap(embed, access: access)
            guard !Task.isCancelled, let self, self.shows(embed, access: access) else { return }
            // Held through the settle wait too, so a block reused for another
            // file (`forgetFile`) cancels the whole load.
            defer {
                if !Task.isCancelled {
                    self.loadTask = nil
                    self.sourceRefresh.schedule(
                        at: VegaLiteChartLoader.sourceRefreshDeadline(embed, access: access),
                        for: self,
                        clock: access.liveSourceClock
                    )
                }
            }
            switch result {
            case .success(let data):
                if data != self.currentData || placeholder != nil { draw(data) }
            case .failure(.unavailable) where self.isShowingMap:
                return
            case .failure(let failure):
                self.showCard(failure, embed: embed, palette: palette)
                // A card for a file a write got in the way of gives way to the
                // settled map; one that stays unreadable keeps it, and one the
                // server answered for (not there, refused) is not asked again.
                guard case .unavailable(_, isFinal: false) = failure else { return }
                try? await access.liveSourceClock.sleep(for: VegaLiteChartLoader.settleDelay)
                guard !Task.isCancelled, self.shows(embed, access: access) else { return }
                guard case .success(let settled) = await VegaLiteChartLoader.loadMap(embed, access: access),
                      !Task.isCancelled, self.shows(embed, access: access) else { return }
                if settled != self.currentData || placeholder != nil { draw(settled) }
            }
        }
    }

    /// Whether the block holds this embedded file read through this identity: a
    /// reused block can hold the same embed from another workspace.
    private func shows(_ embed: MarkdownDataEmbed, access: MarkdownResourceAccess) -> Bool {
        file?.embed == embed && file?.identity == access.identity
    }

    private func forgetFile() {
        loadTask?.cancel()
        loadTask = nil
        sourceRefresh.cancel()
        reload = nil
        file = nil
        removePlaceholder()
    }

    private func drawMap(code: String, format: FormatID, categories: Set<String>) {
        drawMap(data: Data(code.utf8), format: format, categories: categories)
    }

    private func drawMap(data: Data, format: FormatID, categories: Set<String>) {
        removePlaceholder()
        currentData = data
        currentFormat = format
        let plan = GeoJSONViewerPlan.parsing(data: data, as: format)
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
        sourceRefresh.resume()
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
    func applyAsStill(code: String, format: FormatID, width: CGFloat) -> Bool {
        applyAsStill(data: Data(code.utf8), format: format, width: width)
    }

    @discardableResult
    func applyAsStill(data: Data, format: FormatID, width: CGFloat) -> Bool {
        let plan = GeoJSONViewerPlan.parsing(data: data, as: format)
        let size = CGSize(width: width, height: Self.inlineHeight)
        guard width > 0, let image = GeoJSONMapSnapshot.cached(plan: plan, size: size) else { return false }
        removePlaceholder()
        currentData = data
        currentFormat = format
        codeBlockView.isHidden = true
        mapView?.isHidden = true
        isShowingMap = false
        let still = stillView ?? UIImageView()
        still.image = image
        still.isHidden = false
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
            accessibilityLabel = FileKindTable.row(for: currentFormat).kind.displayLabel
            accessibilityHint = String(localized: "Opens map full screen")
            accessibilityTraits = [.button]
            accessibilityValue = selectionSummary
        }
        invalidateIntrinsicContentSize()
        ToolTimelineRowPresentationHelpers.forceInvalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    /// "Loading map…" at the map's height, so the block does not move when it draws.
    private func showLoading(palette: ThemePalette) {
        let label = UILabel()
        label.font = AppFont.systemSmall
        label.textAlignment = .center
        label.text = String(localized: "Loading map…")
        label.textColor = palette.ui.comment
        label.backgroundColor = palette.ui.bgHighlight
        label.layer.cornerRadius = 8
        label.clipsToBounds = true
        showPlaceholder(label, keepsMapHeight: true)
    }

    private func showCard(_ failure: VegaLiteFailure, embed: MarkdownDataEmbed, palette: ThemePalette) {
        let card = VegaLiteFallbackCardView(
            fallback: VegaLiteFallback(title: embed.fileName, failure: failure, source: ""),
            subject: .map, language: embed.kind.rawValue, palette: palette
        )
        showPlaceholder(card, keepsMapHeight: false)
    }

    private func showPlaceholder(_ view: UIView, keepsMapHeight: Bool) {
        removePlaceholder()
        codeBlockView.isHidden = true
        mapView?.isHidden = true
        stillView?.isHidden = true
        isShowingMap = false
        unavailableHeightConstraint?.isActive = false
        mapHeightConstraint?.isActive = keepsMapHeight
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor),
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        placeholder = view
        isAccessibilityElement = false
        accessibilityIdentifier = nil
        invalidateIntrinsicContentSize()
        ToolTimelineRowPresentationHelpers.forceInvalidateEnclosingCollectionViewLayout(startingAt: self)
    }

    private func removePlaceholder() {
        placeholder?.removeFromSuperview()
        placeholder = nil
    }

    @discardableResult
    private func openMapPreview() -> Bool {
        guard let data = currentData, isShowingMap,
              let document = DocumentFamily(
                  data: data,
                  filePath: file?.embed.sourcePath == nil ? file?.embed.filePath : nil,
                  format: ContentFormat(row: FileKindTable.row(for: currentFormat))
              ) else { return false }
        ToolTimelineRowPresentationHelpers.presentFullScreenContent(
            .document(document),
            from: self,
            reviewCommentSelectionRouter: reviewCommentSelectionRouter,
            reviewCommentSessionId: reviewCommentSourceContext?.sessionId,
            reviewCommentSourceLabel: reviewCommentSourceContext?.sourceLabel
        )
        return true
    }
}
