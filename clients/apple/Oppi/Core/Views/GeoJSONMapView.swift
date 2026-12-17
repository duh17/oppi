import MapKit
import UIKit

/// Production MapKit surface for GeoJSON/TopoJSON. Tiles may fail offline;
/// annotations and overlays stay. Never shows the user location puck.
///
/// Each feature draws with its own simplestyle-spec properties, and overlays are
/// added in document order, so a later feature draws on top of an earlier one:
/// that is what layers are on this map.
final class GeoJSONMapView: UIView, MKMapViewDelegate, ReaderBody {
    private let plan: GeoJSONViewerPlan
    private let allowsInteraction: Bool
    private let showsActivitySummary: Bool
    private let mapView = MKMapView(frame: .zero)
    /// The style of each added overlay, which the delegate's renderer request
    /// arrives with only the overlay itself.
    private var styles: [ObjectIdentifier: GeoJSONSimpleStyle] = [:]
    /// Shown instead of the map when nothing could be drawn: the same load
    /// state every other document block uses, never a decoder message.
    private let statusView = UIContentUnavailableView(loadState: .loading(nil))
    private let contents: GeoJSONMapModel.Contents
    /// Activity stats computed from timestamped tracks in the adapted GeoJSON,
    /// for the inline pill; nil when the map shows none.
    let activityStats: GeoActivityStats?
    private var summaryView: GeoActivitySummaryView?
    /// The rows a linked selection marks, drawn over the features: a line of
    /// the matched stretches of each route, and a dot per matched point or
    /// lone vertex (a scrub's one vertex).
    private var highlightLines: [MKPolyline] = []
    /// A wider white line under each highlight line, so it stands off the
    /// route's own colour and the map in light and dark.
    private var highlightCasings: [MKPolyline] = []
    private var highlightRuns: [Range<Int>] = []
    private var highlightDots: [GeoJSONHighlightAnnotation] = []
    /// Each linked row's map position, made on the first tap.
    private var linkedMapPoints: [MKMapPoint]?
    /// The map size and card-covered bottom the geometry was last fitted to;
    /// a change in either fits it again.
    private var fittedLayout: (size: CGSize, coveredBottom: CGFloat)?

    /// The most dots a highlight draws; a larger selection is a stretch of line.
    static let maxHighlightDots = 400

    /// `showsActivitySummary` draws a timestamped track's one-line stats pill
    /// (inline maps; a full activity opens in `GeoActivityDetailView`).
    init(
        plan: GeoJSONViewerPlan,
        allowsInteraction: Bool = true,
        showsActivitySummary: Bool? = nil
    ) {
        self.plan = plan
        self.allowsInteraction = allowsInteraction
        self.showsActivitySummary = showsActivitySummary ?? !allowsInteraction
        contents = GeoJSONMapModel.load(plan, readsActivity: self.showsActivitySummary)
        activityStats = contents.activityStats
        super.init(frame: .zero)
        configure(allowsInteraction: allowsInteraction)
        applyContents()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func displays(_ other: GeoJSONViewerPlan) -> Bool {
        plan == other
    }

    /// Nothing could be drawn, so this shows the load state and no map.
    var isUnavailable: Bool {
        contents.failure != nil
    }

    func applyReaderPreferences(_ preferences: FullScreenReaderPreferences) {
        _ = preferences
    }

    // MARK: Linked selection

    /// Draws `marks` of `features` (`GeoJSONLinkedFeatures.marks`). The line is
    /// replaced only when its stretches change, and dots move in place, so a
    /// scrub moves one annotation a frame.
    func highlight(_ marks: GeoJSONLinkedFeatures.Marks, in features: GeoJSONLinkedFeatures) {
        if marks.runs != highlightRuns {
            mapView.removeOverlays(highlightCasings + highlightLines)
            highlightRuns = marks.runs
            func lines() -> [MKPolyline] {
                marks.runs.map { run in
                    let coordinates = Array(features.coordinates[run])
                    return MKPolyline(coordinates: coordinates, count: coordinates.count)
                }
            }
            highlightCasings = lines()
            highlightLines = lines()
            mapView.addOverlays(highlightCasings + highlightLines, level: .aboveLabels)
            // MapKit (iOS 27) draws an overlay added after the map is on screen
            // only once its renderer is told to: without this a tapped lap
            // never shows. Re-adding every overlay or re-setting the region
            // does not help.
            for line in highlightCasings + highlightLines {
                mapView.renderer(for: line)?.setNeedsDisplay()
            }
        }
        let dots = marks.points.prefix(Self.maxHighlightDots).map { features.coordinates[$0] }
        if dots.count != highlightDots.count {
            mapView.removeAnnotations(highlightDots)
            highlightDots = dots.map { GeoJSONHighlightAnnotation(coordinate: $0) }
            mapView.addAnnotations(highlightDots)
        } else {
            for (dot, coordinate) in zip(highlightDots, dots) { dot.coordinate = coordinate }
        }
    }

    /// Marks what `store` shares on `features`: the scrub's vertex as a dot, a
    /// highlighted lap's vertices as a stretch of line. Answers what is
    /// marked, for the accessibility value; nil when nothing is.
    @discardableResult
    func follow(_ store: VegaLiteSelectionStore?, in features: GeoJSONLinkedFeatures?) -> String? {
        let shares = [(store?.scrub, true), (store?.highlight, false)].compactMap { shared, isScrub in shared.map { ($0, isScrub) } }
        guard !shares.isEmpty, let features else {
            highlight(GeoJSONLinkedFeatures.Marks(), in: GeoJSONLinkedFeatures.empty)
            return nil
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
        highlight(marks, in: features)
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    /// The linked row nearest `point` (this view's coordinates) within
    /// `tolerance` points, for a tap.
    func linkedRow(near point: CGPoint, in features: GeoJSONLinkedFeatures, tolerance: CGFloat) -> Int? {
        guard !features.coordinates.isEmpty, mapView.bounds.width > 0 else { return nil }
        let points = linkedMapPoints ?? features.coordinates.map(MKMapPoint.init)
        linkedMapPoints = points
        let target = MKMapPoint(mapView.convert(convert(point, to: mapView), toCoordinateFrom: mapView))
        let reach = Double(tolerance) * mapView.visibleMapRect.width / Double(mapView.bounds.width)
        var best: (row: Int, distance: Double)?
        for (row, candidate) in points.enumerated() {
            let dx = candidate.x - target.x, dy = candidate.y - target.y
            let distance = dx * dx + dy * dy
            if distance <= reach * reach, distance < (best?.distance ?? .infinity) { best = (row, distance) }
        }
        return best?.row
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        if annotation is MKUserLocation {
            return nil
        }
        let palette = ThemeRuntimeState.currentUIKitPalette()
        if annotation is GeoJSONHighlightAnnotation {
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: "geojson.highlight")
                ?? MKAnnotationView(annotation: annotation, reuseIdentifier: "geojson.highlight")
            view.annotation = annotation
            view.image = Self.highlightDot(fill: palette.yellow, ring: palette.bgDark)
            view.displayPriority = .required
            view.zPriority = .max
            view.canShowCallout = false
            view.isAccessibilityElement = false
            return view
        }
        if annotation is MKClusterAnnotation {
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: "geojson.cluster") as? MKMarkerAnnotationView
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "geojson.cluster")
            view.annotation = annotation
            view.markerTintColor = palette.blue
            view.displayPriority = .required
            view.canShowCallout = true
            return view
        }
        let style = GeoJSONMapStyle(
            (annotation as? GeoJSONMapAnnotation)?.style ?? .none,
            isArea: false,
            palette: palette
        )
        let view = mapView.dequeueReusableAnnotationView(withIdentifier: "geojson.point") as? GeoJSONMarkerAnnotationView
            ?? GeoJSONMarkerAnnotationView(annotation: annotation, reuseIdentifier: "geojson.point")
        view.annotation = annotation
        view.clusteringIdentifier = "geojson.point"
        view.collisionMode = .circle
        view.displayPriority = .defaultHigh
        view.canShowCallout = true
        // A dequeued view carries the last feature's marker, so every part of
        // its look is set here, cleared ones included.
        view.markerTintColor = style.markerColor
        view.glyphText = nil
        view.glyphImage = nil
        switch style.glyph {
        case .symbol(let name):
            view.glyphImage = UIImage(systemName: name)
        case .character(let text):
            view.glyphText = text
        case nil:
            break
        }
        view.draw(at: style.markerScale)
        return view
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        if let line = overlay as? MKPolyline, highlightLines.contains(where: { $0 === line }) {
            let renderer = MKPolylineRenderer(polyline: line)
            renderer.strokeColor = ThemeRuntimeState.currentUIKitPalette().yellow
            renderer.lineWidth = 6
            renderer.lineCap = .round
            return renderer
        }
        if let line = overlay as? MKPolyline, highlightCasings.contains(where: { $0 === line }) {
            let renderer = MKPolylineRenderer(polyline: line)
            renderer.strokeColor = .white
            renderer.lineWidth = 10
            renderer.lineCap = .round
            return renderer
        }
        return Self.renderer(
            for: overlay,
            style: styles[ObjectIdentifier(overlay)] ?? .none,
            palette: ThemeRuntimeState.currentUIKitPalette()
        )
    }

    /// The renderer for one overlay in its feature's style, in the app's colours
    /// where the feature names none.
    static func renderer(
        for overlay: MKOverlay,
        style: GeoJSONSimpleStyle,
        palette: ThemeUIKitPalette
    ) -> MKOverlayRenderer {
        func paint(_ renderer: MKOverlayPathRenderer, isArea: Bool) {
            let resolved = GeoJSONMapStyle(style, isArea: isArea, palette: palette)
            renderer.strokeColor = resolved.stroke
            renderer.lineWidth = resolved.strokeWidth
            if isArea {
                renderer.fillColor = resolved.fill
            }
        }
        if let polygon = overlay as? MKPolygon {
            let renderer = MKPolygonRenderer(polygon: polygon)
            paint(renderer, isArea: true)
            return renderer
        }
        if let polygon = overlay as? MKMultiPolygon {
            let renderer = MKMultiPolygonRenderer(multiPolygon: polygon)
            paint(renderer, isArea: true)
            return renderer
        }
        if let polyline = overlay as? MKPolyline {
            let renderer = MKPolylineRenderer(polyline: polyline)
            paint(renderer, isArea: false)
            return renderer
        }
        if let polyline = overlay as? MKMultiPolyline {
            let renderer = MKMultiPolylineRenderer(multiPolyline: polyline)
            paint(renderer, isArea: false)
            return renderer
        }
        return MKOverlayRenderer(overlay: overlay)
    }

    private func configure(allowsInteraction: Bool) {
        backgroundColor = .secondarySystemBackground
        mapView.translatesAutoresizingMaskIntoConstraints = false
        mapView.delegate = self
        mapView.showsUserLocation = false
        mapView.isRotateEnabled = false
        mapView.isPitchEnabled = false
        mapView.isScrollEnabled = allowsInteraction
        mapView.isZoomEnabled = allowsInteraction
        mapView.accessibilityIdentifier = "geojson.map"
        mapView.accessibilityLabel = FileKindTable.row(for: plan.format).kind.displayLabel

        statusView.translatesAutoresizingMaskIntoConstraints = false
        statusView.isHidden = true

        addSubview(mapView)
        addSubview(statusView)
        NSLayoutConstraint.activate([
            mapView.topAnchor.constraint(equalTo: topAnchor),
            mapView.leadingAnchor.constraint(equalTo: leadingAnchor),
            mapView.trailingAnchor.constraint(equalTo: trailingAnchor),
            mapView.bottomAnchor.constraint(equalTo: bottomAnchor),
            statusView.topAnchor.constraint(equalTo: topAnchor),
            statusView.leadingAnchor.constraint(equalTo: leadingAnchor),
            statusView.trailingAnchor.constraint(equalTo: trailingAnchor),
            statusView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func applyContents() {
        if let failure = contents.failure {
            mapView.isHidden = true
            statusView.isHidden = false
            statusView.configuration = UIContentUnavailableConfiguration.loadState(
                loadState(failure),
                palette: ThemeRuntimeState.currentPalette()
            )
            accessibilityIdentifier = "geojson.map"
            accessibilityLabel = "\(failure.title). \(failure.detail)"
            isAccessibilityElement = true
            return
        }

        mapView.isHidden = false
        statusView.isHidden = true
        styles = Dictionary(
            contents.overlays.map { (ObjectIdentifier($0.overlay), $0.style) },
            uniquingKeysWith: { first, _ in first }
        )
        mapView.addAnnotations(contents.annotations)
        // Document order, so a later feature draws on top of an earlier one.
        mapView.addOverlays(contents.overlays.map(\.overlay), level: .aboveRoads)
        installActivitySummaryIfNeeded()
    }

    private func installActivitySummaryIfNeeded() {
        summaryView?.removeFromSuperview()
        summaryView = nil
        guard showsActivitySummary, let stats = activityStats else { return }
        let summary = GeoActivitySummaryView(stats: stats)
        summary.translatesAutoresizingMaskIntoConstraints = false
        addSubview(summary)
        summaryView = summary
        NSLayoutConstraint.activate([
            summary.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            summary.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            summary.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        var coveredBottom: CGFloat = 0
        if let summaryView {
            coveredBottom = max(0, mapView.bounds.maxY - convert(summaryView.frame, to: mapView).minY)
            // MapKit places its logo and Legal link inside the map's layout
            // margins (on top of the safe area), so the margin lifts them above
            // the stats card instead of under it.
            let inset = max(0, coveredBottom - mapView.safeAreaInsets.bottom)
            if mapView.layoutMargins.bottom != inset {
                mapView.layoutMargins.bottom = inset
            }
        }
        // Fitted once the map has a size and the pill its height, and again
        // when either changes (rotation, text size).
        let size = mapView.bounds.size
        guard contents.failure == nil, size.width > 0, size.height > 0,
              fittedLayout?.size != size || fittedLayout?.coveredBottom != coveredBottom else { return }
        fittedLayout = (size, coveredBottom)
        fitVisibleGeometry(coveredBottom: coveredBottom)
    }

    /// A map with no coordinates is empty; a map that did not decode failed.
    private func loadState(_ failure: GeoJSONMapModel.Failure) -> LoadState {
        switch failure {
        case .noCoordinates:
            return .empty(title: failure.title, systemImage: "map", message: failure.detail)
        case .invalidDocument:
            return .failed(title: failure.title, message: failure.detail, retry: nil)
        }
    }

    /// Fits every feature into the part of the map the card leaves clear
    /// (`coveredBottom` points from the bottom), with room for marker pins
    /// above their points and their titles to either side.
    private func fitVisibleGeometry(coveredBottom: CGFloat) {
        var rect = MKMapRect.null
        for overlay in contents.overlays {
            rect = rect.union(overlay.overlay.boundingMapRect)
        }
        // A lone point shows 2.5 km around it; a point among others, 500 m.
        let pointSpan = contents.overlays.isEmpty && contents.annotations.count == 1 ? 2_500.0 : 500.0
        for annotation in contents.annotations {
            let point = MKMapPoint(annotation.coordinate)
            let side = pointSpan * MKMapPointsPerMeterAtLatitude(annotation.coordinate.latitude)
            rect = rect.union(MKMapRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side))
        }
        guard !rect.isNull, !rect.isEmpty else { return }

        // MapKit pads inside the safe area and the layout margins, which
        // `layoutSubviews` raised above the card, so these are only the room
        // for pins and their titles.
        let size = mapView.bounds.size
        let safe = mapView.safeAreaInsets
        let titleFont = UIFont.preferredFont(forTextStyle: .caption1)
        let widestTitle = contents.annotations.compactMap(\.title).map {
            ($0 as NSString).size(withAttributes: [.font: titleFont]).width
        }.max() ?? 0
        let side = 28 + min(widestTitle / 2, size.width / 4)
        var top: CGFloat = contents.annotations.isEmpty ? 28 : 48
        var bottom: CGFloat = contents.annotations.isEmpty ? 20 : 28
        // A pill that leaves only a strip of map (a short inline map) keeps
        // the strip for the track.
        let clearHeight = size.height - safe.top - max(coveredBottom, safe.bottom)
        if clearHeight < top + bottom + 60 {
            top = 8
            bottom = 8
        }
        mapView.setVisibleMapRect(
            rect,
            edgePadding: UIEdgeInsets(top: top, left: side, bottom: bottom, right: side),
            animated: false
        )
    }
}

extension GeoJSONMapView {
    /// The dot a linked selection draws on a point or vertex.
    static func highlightDot(fill: UIColor, ring: UIColor) -> UIImage {
        let size = CGSize(width: 16, height: 16)
        return UIGraphicsImageRenderer(size: size).image { _ in
            ring.setFill()
            UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).fill()
            fill.setFill()
            UIBezierPath(ovalIn: CGRect(origin: .zero, size: size).insetBy(dx: 3, dy: 3)).fill()
        }
    }
}

/// A dot a linked selection draws: its own class, so it never clusters with
/// the document's markers and is never mistaken for one.
final class GeoJSONHighlightAnnotation: MKPointAnnotation {
    init(coordinate: CLLocationCoordinate2D) {
        super.init()
        self.coordinate = coordinate
    }
}

/// A point marker that draws at `marker-size`.
///
/// `MKMarkerAnnotationView` has one size, so a larger or smaller marker is the
/// view scaled. A scale is about the view's centre and a marker's tail hangs
/// below it, so the view moves up by half what it grew, which keeps the tail on
/// the coordinate it names.
final class GeoJSONMarkerAnnotationView: MKMarkerAnnotationView {
    private var markerScale: CGFloat = 1
    private var naturalCenterOffset: CGPoint?
    private var appliedScale: CGFloat = 1
    private var appliedOffset: CGPoint?

    func draw(at scale: CGFloat) {
        markerScale = scale
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // MapKit sets the offset that puts a marker's tail on its coordinate;
        // the first layout is where it is known.
        let natural = naturalCenterOffset ?? centerOffset
        naturalCenterOffset = natural
        guard appliedScale != markerScale || appliedOffset != natural else { return }
        appliedScale = markerScale
        appliedOffset = natural
        transform = CGAffineTransform(scaleX: markerScale, y: markerScale)
        centerOffset = CGPoint(
            x: natural.x,
            y: natural.y - (markerScale - 1) * bounds.height / 2
        )
    }
}
