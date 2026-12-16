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
    private let mapView = MKMapView(frame: .zero)
    /// The style of each added overlay, which the delegate's renderer request
    /// arrives with only the overlay itself.
    private var styles: [ObjectIdentifier: GeoJSONSimpleStyle] = [:]
    /// Shown instead of the map when nothing could be drawn: the same load
    /// state every other document block uses, never a decoder message.
    private let statusView = UIContentUnavailableView(loadState: .loading(nil))
    private let contents: GeoJSONMapModel.Contents
    /// The rows a linked selection marks, drawn over the features: a line of
    /// the matched stretches of each route, and a dot per matched point or
    /// lone vertex (a scrub's one vertex).
    private var highlightLine: MKMultiPolyline?
    private var highlightRuns: [Range<Int>] = []
    private var highlightDots: [GeoJSONHighlightAnnotation] = []
    /// Each linked row's map position, made on the first tap.
    private var linkedMapPoints: [MKMapPoint]?

    /// The most dots a highlight draws; a larger selection is a stretch of line.
    static let maxHighlightDots = 400

    init(plan: GeoJSONViewerPlan, allowsInteraction: Bool = true) {
        self.plan = plan
        contents = GeoJSONMapModel.load(plan)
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
            if let highlightLine { mapView.removeOverlay(highlightLine) }
            highlightRuns = marks.runs
            highlightLine = marks.runs.isEmpty ? nil : MKMultiPolyline(marks.runs.map { run in
                let coordinates = Array(features.coordinates[run])
                return MKPolyline(coordinates: coordinates, count: coordinates.count)
            })
            if let highlightLine { mapView.addOverlay(highlightLine, level: .aboveLabels) }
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
        if let line = overlay as? MKMultiPolyline, line === highlightLine {
            let renderer = MKMultiPolylineRenderer(multiPolyline: line)
            renderer.strokeColor = ThemeRuntimeState.currentUIKitPalette().yellow
            renderer.lineWidth = 6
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
        fitVisibleGeometry()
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

    private func fitVisibleGeometry() {
        if contents.overlays.isEmpty, contents.annotations.count == 1,
           let annotation = contents.annotations.first {
            mapView.setRegion(
                MKCoordinateRegion(
                    center: annotation.coordinate,
                    latitudinalMeters: 2_500,
                    longitudinalMeters: 2_500
                ),
                animated: false
            )
            return
        }

        var rect = MKMapRect.null
        for overlay in contents.overlays {
            rect = rect.union(overlay.overlay.boundingMapRect)
        }
        for annotation in contents.annotations {
            let point = MKMapPoint(annotation.coordinate)
            let pad = MKMapSize(width: 500, height: 500)
            rect = rect.union(MKMapRect(origin: MKMapPoint(x: point.x - pad.width / 2, y: point.y - pad.height / 2), size: pad))
        }
        guard !rect.isNull, !rect.isEmpty else { return }
        mapView.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: 36, left: 28, bottom: 36, right: 28), animated: false)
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
