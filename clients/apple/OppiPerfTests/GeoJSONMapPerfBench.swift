import Foundation
import MapKit
import Testing
import UIKit
@testable import Oppi

/// A route that a converter colours by pace: one LineString feature per segment,
/// each with its own `stroke`. Two thousand of them is a half marathon split
/// every 11 metres, and the map must open without a stall.
///
/// What these numbers cover is Oppi's own per-overlay work — decoding the
/// document and reading its styles, building one renderer per overlay, and
/// handing the overlays to a map view. MapKit's on-screen drawing is not
/// measurable here: its map content is its own layer, and `drawHierarchy`,
/// `MKOverlayRenderer.draw` and `snapshotView` + `layer.render` all come back
/// blank in a unit test. Debug, on an iPhone simulator: the slowest configuration
/// the overlay path ever runs in.
///
/// Output format: METRIC name=number (microseconds)
@Suite("GeoJSONMapPerfBench", .tags(.perf), .serialized)
@MainActor
struct GeoJSONMapPerfBench {
    private static let colors = ["#565f89", "#7aa2f7", "#9ece6a", "#e0af68", "#f7768e"]

    @Test
    func aTwoThousandSegmentTrackLoadsAndDraws() throws {
        let plan = Self.plan(2_000)
        let palette = ThemeRuntimeState.currentUIKitPalette()

        var loaded: GeoJSONMapModel.Contents?
        let load = RendererTestSupport.medianNs { loaded = GeoJSONMapModel.load(plan) }
        let contents = try #require(loaded)
        let lines = contents.overlays.compactMap { $0.overlay as? MKPolyline }
        let points = lines.reduce(0) { $0 + $1.pointCount }
        // Joined, one overlay per run of one colour: a joined run of n segments
        // holds n + 1 points.
        #expect(points - lines.count == 2_000)
        print("METRIC geojson.load_us=\(Self.us(load))")
        print("METRIC geojson.segment_count=2000")
        print("METRIC geojson.overlay_count=\(contents.overlays.count)")

        // What MapKit asks for once per overlay before it draws the map.
        var renderers: [MKOverlayRenderer] = []
        let build = RendererTestSupport.medianNs {
            renderers = contents.overlays.map {
                GeoJSONMapView.renderer(for: $0.overlay, style: $0.style, palette: palette)
            }
        }
        #expect(renderers.count == contents.overlays.count)
        print("METRIC geojson.renderers_us=\(Self.us(build))")

        // The whole map appearing in the timeline: decode, styles, overlays added
        // and the visible rect fitted, on the main thread. A map view of its own
        // is not free, so the same measurement runs for a single point and for
        // two hundred segments: what the track costs is the difference.
        print("METRIC geojson.map_view_us=\(Self.us(Self.showCost(plan)))")
        print("METRIC geojson.map_view_point_us=\(Self.us(Self.showCost(Self.onePoint)))")
        print("METRIC geojson.map_view_200_us=\(Self.us(Self.showCost(Self.plan(200))))")
    }

    /// One map view for a document, built and thrown away: what the timeline pays
    /// when the block appears.
    private static func showCost(_ plan: GeoJSONViewerPlan) -> Double {
        RendererTestSupport.medianNs(iterations: 3, warmup: 1) {
            _ = GeoJSONMapView(plan: plan, allowsInteraction: false)
        }
    }

    private static let onePoint = GeoJSONViewerPlan.resolved(
        path: "point.geojson",
        text: #"{"type":"FeatureCollection","features":[{"type":"Feature","properties":{"title":"Start"},"geometry":{"type":"Point","coordinates":[-122.33,47.68]}}]}"#
    )

    @Test
    func twoHundredSegmentsForComparison() throws {
        let plan = Self.plan(200)
        let palette = ThemeRuntimeState.currentUIKitPalette()
        var loaded: GeoJSONMapModel.Contents?
        let load = RendererTestSupport.medianNs { loaded = GeoJSONMapModel.load(plan) }
        let contents = try #require(loaded)
        let build = RendererTestSupport.medianNs {
            for overlay in contents.overlays {
                _ = GeoJSONMapView.renderer(for: overlay.overlay, style: overlay.style, palette: palette)
            }
        }
        print("METRIC geojson.load200_us=\(Self.us(load))")
        print("METRIC geojson.renderers200_us=\(Self.us(build))")
    }

    /// A loop around a centre, one feature per segment, coloured from five
    /// pace colours.
    private static func document(segments: Int) -> String {
        var features: [String] = []
        features.reserveCapacity(segments)
        var last = point(at: 0)
        for index in 1 ... segments {
            let next = point(at: Double(index) / Double(segments))
            let color = colors[Int(0.5 + 0.5 * sin(3 * Double(index) / Double(segments)) * 4.999) % colors.count]
            features.append(
                #"{"type":"Feature","properties":{"stroke":"\#(color)","stroke-width":4},"geometry":{"type":"LineString","coordinates":[\#(coordinates(last)),\#(coordinates(next))]}}"#
            )
            last = next
        }
        return #"{"type":"FeatureCollection","features":[\#(features.joined(separator: ","))]}"#
    }

    private static func point(at t: Double) -> (latitude: Double, longitude: Double) {
        let angle = 2 * Double.pi * t
        return (
            latitude: 47.68 + 0.009 * sin(angle),
            longitude: -122.33 + 0.015 * cos(angle)
        )
    }

    /// One GeoJSON position, `[lon,lat]`.
    private static func coordinates(_ point: (latitude: Double, longitude: Double)) -> String {
        String(format: "[%.5f,%.5f]", point.longitude, point.latitude)
    }

    private static func plan(_ segments: Int) -> GeoJSONViewerPlan {
        GeoJSONViewerPlan.resolved(path: "route.geojson", text: document(segments: segments))
    }

    private static func us(_ nanoseconds: Double) -> String {
        String(format: "%.1f", RendererTestSupport.nsToUs(nanoseconds))
    }
}
