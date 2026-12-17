import CryptoKit
import MapKit
import UIKit

/// A GeoJSON block's map as a still picture.
///
/// An image or PDF export cannot capture `MKMapView`: an offscreen map has no
/// tiles to draw, so it captures as an empty box. The export draws
/// `MKMapSnapshotter`'s picture of the block's map rect instead, with the
/// document's own features over it in the colours `GeoJSONMapView` draws them.
///
/// Tiles come from the network. A snapshotter that cannot reach it still leaves
/// the features on the export's background, so an offline export shows the
/// route rather than an empty box.
///
/// A still is prepared before an export captures (`MarkdownExportPreparation`)
/// and kept for that capture: the block draws it in the same turn, from `cached`.
@MainActor
enum GeoJSONMapSnapshot {
    /// How long tiles may take before a still draws without them.
    static let tileBudget: Duration = .seconds(2)

    /// How long a prepared still stands. An export draws its document once,
    /// right after preparing it.
    static let preparedLifetime: Duration = .seconds(20)

    private static var prepared: [String: (image: UIImage, at: ContinuousClock.Instant)] = [:]

    /// The still of `plan` at `size` for an export, drawn now and kept for it;
    /// nil when the map has nothing to draw, whose block shows its own load
    /// state wherever it is drawn.
    @discardableResult
    static func prepare(
        plan: GeoJSONViewerPlan,
        size: CGSize,
        scale: CGFloat,
        background: UIColor
    ) async -> UIImage? {
        let contents = GeoJSONMapModel.load(plan, readsActivity: false)
        guard contents.failure == nil, size.width > 0, size.height > 0,
              let rect = mapRect(for: contents, fitting: size) else { return nil }
        let palette = ThemeRuntimeState.currentUIKitPalette()
        let options = MKMapSnapshotter.Options()
        options.mapRect = rect
        options.size = size
        options.traitCollection = UITraitCollection(mutations: { traits in
            traits.userInterfaceStyle = Self.interfaceStyle
            traits.displayScale = scale
        })
        let snapshotter = MKMapSnapshotter(options: options)
        // An export waits for a map no longer than it waits for a chart: tiles
        // that do not arrive in time leave the features on the background,
        // rather than holding the share sheet open. A cancelled snapshotter
        // never calls its completion handler, so the wait ends from either the
        // handler or the budget, whichever comes first, and only once.
        let waiter = SnapshotWaiter()
        var budget: Task<Void, Never>?
        let result: SnapshotResult = await withCheckedContinuation { continuation in
            waiter.install(continuation)
            snapshotter.start(with: .main) { snapshot, _ in
                waiter.finish(with: SnapshotResult(snapshot: snapshot))
            }
            budget = Task {
                do {
                    try await Task.sleep(for: Self.tileBudget)
                } catch {
                    return
                }
                snapshotter.cancel()
                waiter.finish(with: SnapshotResult(snapshot: nil))
            }
        }
        budget?.cancel()
        let snapshot = result.snapshot
        let image = draw(
            contents,
            on: snapshot,
            mapRect: rect,
            size: size,
            scale: scale,
            palette: palette,
            background: background
        )
        let now = ContinuousClock.now
        prepared = prepared.filter { now - $0.value.at < preparedLifetime }
        prepared[key(plan: plan, size: size, palette: palette)] = (image, now)
        return image
    }

    /// The still prepared for `plan` at `size`, if one was prepared just now.
    static func cached(plan: GeoJSONViewerPlan, size: CGSize) -> UIImage? {
        guard let entry = prepared[key(plan: plan, size: size, palette: ThemeRuntimeState.currentUIKitPalette())],
              ContinuousClock.now - entry.at < preparedLifetime else { return nil }
        return entry.image
    }

    /// One still per plan, size and palette: the export that prepared it draws
    /// the same one, and a block of another theme or width asks for its own.
    private static func key(plan: GeoJSONViewerPlan, size: CGSize, palette: ThemeUIKitPalette) -> String {
        let digest = SHA256.hash(data: plan.sourceData).map { String(format: "%02x", $0) }.joined()
        // `palette.ui` is one object per theme (`ThemePalette.ui`), so its
        // identity stands for the colours a still was drawn in.
        return "\(digest)|\(Int(size.width.rounded()))x\(Int(size.height.rounded()))|\(ObjectIdentifier(palette).hashValue)"
    }

    /// Tiles and labels follow the theme the export is drawn in.
    private static var interfaceStyle: UIUserInterfaceStyle {
        ThemeRuntimeState.currentThemeID().preferredColorScheme == .light ? .light : .dark
    }

    // MARK: Map rect

    /// What the block's map frames: its features, with the room the inline map's
    /// edge padding gives one at the frame's edge, at the picture's aspect ratio
    /// so the features land where the draw puts them with or without tiles.
    private static func mapRect(for contents: GeoJSONMapModel.Contents, fitting size: CGSize) -> MKMapRect? {
        var rect = MKMapRect.null
        for overlay in contents.overlays {
            rect = rect.union(overlay.overlay.boundingMapRect)
        }
        for annotation in contents.annotations {
            let point = MKMapPoint(annotation.coordinate)
            let pad = MKMapSize(width: 1_000, height: 1_000)
            rect = rect.union(MKMapRect(
                x: point.x - pad.width / 2, y: point.y - pad.height / 2, width: pad.width, height: pad.height
            ))
        }
        guard !rect.isNull, !rect.isEmpty else { return nil }
        rect = rect.insetBy(dx: -max(rect.size.width * 0.06, 200), dy: -max(rect.size.height * 0.08, 200))
        let aspect = size.width / max(size.height, 1)
        if rect.size.width / max(rect.size.height, 1) > aspect {
            let height = rect.size.width / aspect
            rect = MKMapRect(x: rect.origin.x, y: rect.midY - height / 2, width: rect.size.width, height: height)
        } else {
            let width = rect.size.height * aspect
            rect = MKMapRect(x: rect.midX - width / 2, y: rect.origin.y, width: width, height: rect.size.height)
        }
        return rect
    }

    // MARK: Drawing

    private static func draw(
        _ contents: GeoJSONMapModel.Contents,
        on snapshot: MKMapSnapshotter.Snapshot?,
        mapRect: MKMapRect,
        size: CGSize,
        scale: CGFloat,
        palette: ThemeUIKitPalette,
        background: UIColor
    ) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            if let image = snapshot?.image {
                image.draw(in: CGRect(origin: .zero, size: size))
            } else {
                background.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
            }
            // The snapshotter knows where its own picture puts a coordinate; a
            // picture it did not make places them across the rect it was asked for.
            func point(_ coordinate: CLLocationCoordinate2D) -> CGPoint {
                if let snapshot { return snapshot.point(for: coordinate) }
                let mapPoint = MKMapPoint(coordinate)
                return CGPoint(
                    x: (mapPoint.x - mapRect.origin.x) / mapRect.size.width * size.width,
                    y: (mapPoint.y - mapRect.origin.y) / mapRect.size.height * size.height
                )
            }
            // Document order, so a later feature draws on top of an earlier one.
            for entry in contents.overlays {
                draw(entry.overlay, style: entry.style, point: point, palette: palette, in: ctx.cgContext)
            }
            for annotation in contents.annotations {
                let style = GeoJSONMapStyle(
                    (annotation as? GeoJSONMapAnnotation)?.style ?? .none,
                    isArea: false,
                    palette: palette
                )
                let center = point(annotation.coordinate)
                let radius = 6 * style.markerScale
                let dot = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                palette.bgDark.setFill()
                UIBezierPath(ovalIn: dot.insetBy(dx: -2, dy: -2)).fill()
                style.markerColor.setFill()
                UIBezierPath(ovalIn: dot).fill()
            }
        }
    }

    /// One feature's line or area. A hole in a polygon is drawn filled: this is
    /// a still of a route or a boundary, not an editing surface.
    private static func draw(
        _ overlay: MKOverlay,
        style: GeoJSONSimpleStyle,
        point: (CLLocationCoordinate2D) -> CGPoint,
        palette: ThemeUIKitPalette,
        in context: CGContext
    ) {
        let parts: [[CLLocationCoordinate2D]]
        let isArea: Bool
        if let polygon = overlay as? MKPolygon {
            parts = [polygon.coordinates]
            isArea = true
        } else if let polygon = overlay as? MKMultiPolygon {
            parts = polygon.polygons.map(\.coordinates)
            isArea = true
        } else if let line = overlay as? MKPolyline {
            parts = [line.coordinates]
            isArea = false
        } else if let line = overlay as? MKMultiPolyline {
            parts = line.polylines.map(\.coordinates)
            isArea = false
        } else {
            return
        }
        let resolved = GeoJSONMapStyle(style, isArea: isArea, palette: palette)
        context.saveGState()
        defer { context.restoreGState() }
        context.setLineWidth(resolved.strokeWidth)
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.setStrokeColor(resolved.stroke.cgColor)
        context.setFillColor(resolved.fill.cgColor)
        for coordinates in parts {
            guard let first = coordinates.first, coordinates.count > 1 else { continue }
            context.beginPath()
            context.move(to: point(first))
            for coordinate in coordinates.dropFirst() { context.addLine(to: point(coordinate)) }
            if isArea { context.closePath() }
            context.drawPath(using: isArea ? .fillStroke : .stroke)
        }
    }
}

/// `MKMapSnapshotter.Snapshot` is not `Sendable`, though it is only handed back
/// to the main actor that asked for it.
private struct SnapshotResult: @unchecked Sendable {
    let snapshot: MKMapSnapshotter.Snapshot?
}

/// Resumes a snapshot wait exactly once, from the completion handler or the
/// tile budget, whichever comes first.
private final class SnapshotWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<SnapshotResult, Never>?
    private var finished = false

    func install(_ continuation: CheckedContinuation<SnapshotResult, Never>) {
        lock.withLock { self.continuation = continuation }
    }

    func finish(with result: SnapshotResult) {
        let continuation: CheckedContinuation<SnapshotResult, Never>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(returning: result)
    }
}

private extension MKMultiPoint {
    var coordinates: [CLLocationCoordinate2D] {
        (0 ..< pointCount).map { points()[$0].coordinate }
    }
}
