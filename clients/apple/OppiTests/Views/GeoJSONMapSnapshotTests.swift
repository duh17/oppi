import Foundation
import Testing
import UIKit
@testable import Oppi

/// A map still waits at most its tile budget, whether the snapshotter answers
/// with tiles, fails, or never calls its completion handler at all.
@MainActor
@Suite("GeoJSON map snapshot")
struct GeoJSONMapSnapshotTests {
    private static let mapFence = """
    {"type":"FeatureCollection","features":[\
    {"type":"Feature","properties":{"name":"Lake loop"},"geometry":{"type":"LineString",\
    "coordinates":[[-122.40,47.60],[-122.35,47.62],[-122.30,47.60],[-122.25,47.63]]}},\
    {"type":"Feature","properties":{"name":"Start"},"geometry":{"type":"Point","coordinates":[-122.40,47.60]}}]}
    """

    @Test func stillPreparesWithinTheTileBudget() async {
        let plan = GeoJSONViewerPlan.parsing(Self.mapFence, as: .geojson)
        let size = CGSize(width: 320, height: 220)
        let clock = ContinuousClock()
        let start = clock.now
        let image = await GeoJSONMapSnapshot.prepare(
            plan: plan,
            size: size,
            scale: 2,
            background: .white
        )
        let elapsed = clock.now - start
        #expect(image != nil, "The map still draws its features even without tiles")
        #expect(image?.size == size)
        #expect(
            elapsed < GeoJSONMapSnapshot.tileBudget + .seconds(1),
            "Preparing a still waited \(elapsed) past its \(GeoJSONMapSnapshot.tileBudget) budget"
        )
    }
}
