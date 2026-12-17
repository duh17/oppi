import Foundation
import MapKit
import Testing
import UIKit
@testable import Oppi

@Suite("Geo activity stats and locale formatting")
struct GeoActivityStatsTests {
    /// Builds a straight north-south track whose Haversine distance is exact to
    /// sub-millimetre precision, moving at a constant pace, with a known climb.
    private static func makeSyntheticTrack(
        distanceMeters: Double,
        durationSeconds: TimeInterval,
        climbMeters: Double?,
        pointCount: Int = 50
    ) throws -> Data {
        let startLat = 45.0
        let lon = -122.0
        // Solve exact endLat such that haversineMeters(startLat, lon, endLat, lon) == distanceMeters
        let degreesPerMeter = 180.0 / (.pi * 6_371_000.0)
        let totalDeltaLat = distanceMeters * degreesPerMeter
        let startDate = Date(timeIntervalSince1970: 1_760_000_000)

        var points: [GeoTrackPoint] = []
        points.reserveCapacity(pointCount + 1)
        for index in 0 ... pointCount {
            let frac = Double(index) / Double(pointCount)
            let lat = startLat + totalDeltaLat * frac
            let ele: Double? = climbMeters.map { 100.0 + $0 * frac }
            let time = GeoTrackGeoJSON.iso8601String(from: startDate.addingTimeInterval(durationSeconds * frac))
            points.append(GeoTrackPoint(
                latitude: lat,
                longitude: lon,
                elevationMeters: ele,
                timestamp: time,
                heartRate: 152
            ))
        }
        let feature = try #require(GeoTrackGeoJSON.trackFeature(segments: [points], properties: ["name": "Exact Run"]))
        return try GeoTrackGeoJSON.encodeFeatureCollection([feature])
    }

    @Test func fiveMilesAtEightThirtyPerMileInUSAndMetricLocales() throws {
        // 5.00 mi = 8046.72 m; 5.00 * 8:30 = 42:30 = 2550 s; 128.016 m = 420.0 ft
        let distanceMeters = 5.0 * 1_609.344
        let durationSeconds: TimeInterval = 5.0 * 510.0 // 42:30
        let climbMeters = 420.0 * 0.3048 // 128.016 m

        let data = try Self.makeSyntheticTrack(
            distanceMeters: distanceMeters,
            durationSeconds: durationSeconds,
            climbMeters: climbMeters,
            pointCount: 100
        )
        let stats = try #require(GeoActivityStats.compute(from: data))
        #expect(abs(stats.distanceMeters - distanceMeters) < 0.5)
        #expect(abs(stats.movingTimeSeconds - durationSeconds) < 0.5)
        #expect(abs((stats.totalClimbMeters ?? 0) - climbMeters) < 0.5)

        // US locale (en_US): miles, min/mi, per-mile splits, feet
        let us = stats.formatted(locale: Locale(identifier: "en_US"))
        #expect(us.distance == "5.00 mi")
        #expect(us.movingTime == "42:30")
        #expect(us.averagePace == "8:30/mi")
        #expect(us.totalClimb == "420 ft")
        #expect(us.splits.count == 5)
        for (index, split) in us.splits.enumerated() {
            #expect(split.label == "\(index + 1)")
            #expect(split.pace == "8:30/mi")
            #expect(split.climb == "+84 ft")
            #expect(!split.isPartial)
        }
        #expect(us.inlineSummary == "5.00 mi · 42:30 · 8:30/mi · ↑ 420 ft")

        #expect(us.spoken.distance == "5.00 miles")
        #expect(us.spoken.averagePace == "8 minutes, 30 seconds per mile")
        #expect(us.spoken.totalClimb == "420 feet")
        #expect(us.spoken.averageHeartRate == "152 beats per minute")
        #expect(us.splits[0].spoken == "Split 1: 8 minutes, 30 seconds per mile, climb 84 feet")
        #expect(!us.spokenInlineSummary.contains("↑"))

        // en_GB: Foundation's road distances are miles in the UK.
        let gb = stats.formatted(locale: Locale(identifier: "en_GB"))
        #expect(gb.distance == "5.00 mi")
        #expect(gb.averagePace == "8:30/mi")
        #expect(gb.splits.count == 5)

        // de_DE: kilometres, metres, decimal comma.
        let de = stats.formatted(locale: Locale(identifier: "de_DE"))
        #expect(de.distance == "8,05 km")
        #expect(de.movingTime == "42:30")
        #expect(de.averagePace == "5:17/km")
        #expect(de.totalClimb == "128 m")
        #expect(de.splits.count == 8)
        #expect(de.splits.allSatisfy { !$0.isPartial })
        #expect(de.splits.dropLast().allSatisfy { $0.pace == "5:17/km" })
    }

    @Test func partialTrailingSplitIsIncludedWhenSignificant() throws {
        // 2.50 mi at 8:00/mi = 20:00
        let data = try Self.makeSyntheticTrack(
            distanceMeters: 2.5 * 1_609.344,
            durationSeconds: 2.5 * 480.0,
            climbMeters: nil,
            pointCount: 50
        )
        let stats = try #require(GeoActivityStats.compute(from: data))
        #expect(stats.totalClimbMeters == nil)

        let us = stats.formatted(locale: Locale(identifier: "en_US"))
        #expect(us.distance == "2.50 mi")
        #expect(us.averagePace == "8:00/mi")
        #expect(us.totalClimb == nil)
        #expect(us.splits.count == 3)
        #expect(us.splits[0].label == "1")
        #expect(us.splits[1].label == "2")
        #expect(us.splits[2].isPartial)
        #expect(us.splits[2].label == "0.50 mi")
        #expect(us.splits[2].pace == "8:00/mi")
        #expect(us.splits[2].climb == nil)

        // 2.50 mi = 4.023 km: the 0.023 km left (under 5% of a km) joins split 4,
        // so the splits still add up to the whole run.
        let de = stats.formatted(locale: Locale(identifier: "de_DE"))
        #expect(de.splits.count == 4)
        #expect(de.splits.allSatisfy { !$0.isPartial })
        let kmSplits = stats.splits(for: Locale(identifier: "de_DE"))
        #expect(abs(kmSplits.reduce(0) { $0 + $1.distanceMeters } - stats.distanceMeters) < 0.01)
        #expect(abs(kmSplits.reduce(0) { $0 + $1.movingTimeSeconds } - stats.movingTimeSeconds) < 0.01)
        #expect(abs(kmSplits[3].distanceMeters - 1_023.36) < 0.01)
    }

    @Test func loopEndingJustShortOfAWholeUnitNumbersItsLastSplit() throws {
        // 4.998 mi: the last 0.998 mi reads as 1.00 mi, so it is split 5, not a partial.
        let data = try Self.makeSyntheticTrack(
            distanceMeters: 4.998 * 1_609.344,
            durationSeconds: 4.998 * 510.0,
            climbMeters: nil
        )
        let stats = try #require(GeoActivityStats.compute(from: data))
        let us = stats.formatted(locale: Locale(identifier: "en_US"))
        #expect(us.splits.map(\.label) == ["1", "2", "3", "4", "5"])
        #expect(us.splits.allSatisfy { !$0.isPartial })
        // Its pace is over its own 0.998 mi (timestamps are whole seconds).
        #expect(abs((us.splits[4].paceSecondsPerUnit ?? 0) - 510) < 1.5)
    }

    @Test func movingTimeExcludesLongStationaryPause() throws {
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let degreesPerMeter = 180.0 / (.pi * 6_371_000.0)
        // Move 1000 m in 300 s, stop 120 s at same point, move another 1000 m in 300 s
        let points: [GeoTrackPoint] = [
            GeoTrackPoint(latitude: 45.0, longitude: -122.0, timestamp: GeoTrackGeoJSON.iso8601String(from: start)),
            GeoTrackPoint(latitude: 45.0 + 1_000 * degreesPerMeter, longitude: -122.0, timestamp: GeoTrackGeoJSON.iso8601String(from: start.addingTimeInterval(300))),
            GeoTrackPoint(latitude: 45.0 + 1_000 * degreesPerMeter, longitude: -122.0, timestamp: GeoTrackGeoJSON.iso8601String(from: start.addingTimeInterval(420))),
            GeoTrackPoint(latitude: 45.0 + 2_000 * degreesPerMeter, longitude: -122.0, timestamp: GeoTrackGeoJSON.iso8601String(from: start.addingTimeInterval(720))),
        ]
        let feature = try #require(GeoTrackGeoJSON.trackFeature(segments: [points], properties: [:]))
        let data = try GeoTrackGeoJSON.encodeFeatureCollection([feature])
        let stats = try #require(GeoActivityStats.compute(from: data))

        #expect(abs(stats.elapsedTimeSeconds - 720.0) < 0.5)
        #expect(abs(stats.movingTimeSeconds - 600.0) < 0.5)
        let de = stats.formatted(locale: Locale(identifier: "de_DE"))
        #expect(de.movingTime == "10:00")
        #expect(de.averagePace == "5:00/km")
    }

    /// One fix of a synthetic track near 45°N: seconds from the start, metres
    /// north and east of the start, elevation.
    private struct Fix {
        var time: TimeInterval
        var north: Double
        var east = 0.0
        var elevation: Double?
    }

    private static func denseTrack(_ fixes: [Fix]) -> [GeoActivityStats.TrackSample] {
        let degreesPerMeter = 180.0 / (.pi * 6_371_000.0)
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        return fixes.map { fix in
            GeoActivityStats.TrackSample(
                latitude: 45.0 + fix.north * degreesPerMeter,
                longitude: -122.0 + fix.east * degreesPerMeter / cos(45.0 * .pi / 180),
                elevationMeters: fix.elevation,
                timestamp: start.addingTimeInterval(fix.time)
            )
        }
    }

    /// Deterministic noise in [-amplitude, amplitude].
    private struct Noise {
        private var state: UInt64 = 0x9E37_79B9_7F4A_7C15

        mutating func next(_ amplitude: Double) -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Double(state >> 11) / Double(1 << 53) * 2 - 1) * amplitude
        }
    }

    @Test func flatTrackWithElevationNoiseHasNoClimb() throws {
        // 10.8 km at 3 m/s, sampled each second, ±1.5 m of altimeter noise.
        var noise = Noise()
        let track = Self.denseTrack((0 ... 3_600).map { second in
            Fix(time: TimeInterval(second), north: Double(second) * 3, elevation: 50 + noise.next(1.5))
        })
        let stats = try #require(GeoActivityStats.compute(segments: [track]))
        #expect(abs(stats.distanceMeters - 10_800) < 1)
        #expect((stats.totalClimbMeters ?? .infinity) < 5)
    }

    @Test func knownClimbWithElevationNoiseCountsTheClimb() throws {
        // 2 km rising a steady 100 m, then 1 km flat, at 3 m/s with ±1.5 m noise.
        var noise = Noise()
        let track = Self.denseTrack((0 ... 1_000).map { second in
            let north = Double(second) * 3
            let ground = min(north, 2_000) / 2_000 * 100
            return Fix(time: TimeInterval(second), north: north, elevation: 20 + ground + noise.next(1.5))
        })
        let stats = try #require(GeoActivityStats.compute(segments: [track]))
        #expect(abs((stats.totalClimbMeters ?? 0) - 100) < 4)
        let splits = stats.splits(for: Locale(identifier: "de_DE"))
        #expect(abs(splits.compactMap(\.elevationGainMeters).reduce(0, +) - (stats.totalClimbMeters ?? 0)) < 0.01)
    }

    @Test func standingDriftAddsNoMovingTimeOrDistance() throws {
        // 1 km in 300 s, 600 s standing while GPS drifts ±0.5 m, 1 km in 300 s.
        var noise = Noise()
        var fixes: [Fix] = []
        for second in 0 ... 1_200 {
            let north: Double
            var east = 0.0
            switch second {
            case ..<300:
                north = Double(second) * 1_000 / 300
            case 300 ..< 900:
                north = 1_000 + noise.next(0.5)
                east = noise.next(0.5)
            default:
                north = 1_000 + Double(second - 900) * 1_000 / 300
            }
            fixes.append(Fix(time: TimeInterval(second), north: north, east: east))
        }
        let stats = try #require(GeoActivityStats.compute(segments: [Self.denseTrack(fixes)]))
        #expect(abs(stats.elapsedTimeSeconds - 1_200) < 0.5)
        #expect(abs(stats.movingTimeSeconds - 600) < 12)
        #expect(abs(stats.distanceMeters - 2_000) < 15)
    }

    @Test func trackWithoutTimestampsHasNoActivityStats() throws {
        let points = [
            GeoTrackPoint(latitude: 45.0, longitude: -122.0, elevationMeters: 50),
            GeoTrackPoint(latitude: 45.01, longitude: -122.0, elevationMeters: 80),
        ]
        let feature = try #require(GeoTrackGeoJSON.trackFeature(segments: [points], properties: [:]))
        let data = try GeoTrackGeoJSON.encodeFeatureCollection([feature])
        #expect(GeoActivityStats.compute(from: data) == nil)
    }

    @MainActor
    @Test func onlyAnInlineMapCarriesTheStatsPill() throws {
        let gpxURL = try ProtocolFixtures.url("fixtures/formats/gpx/river-loop.gpx")
        let gpxText = try String(contentsOf: gpxURL, encoding: .utf8)
        let gpxPlan = GeoJSONViewerPlan.parsing(gpxText, as: .gpx)

        let inline = GeoJSONMapView(plan: gpxPlan, allowsInteraction: false)
        inline.frame = CGRect(x: 0, y: 0, width: 360, height: 220)
        inline.layoutIfNeeded()
        let pill = try #require(timelineFirstView(ofType: GeoActivitySummaryView.self, in: inline))
        #expect(pill.accessibilityIdentifier == "chat.map.activitySummary")

        // Full screen, the activity's stats live in the page under the map.
        let interactive = GeoJSONMapView(plan: gpxPlan, allowsInteraction: true)
        #expect(interactive.activityStats == nil)
        #expect(timelineFirstView(ofType: GeoActivitySummaryView.self, in: interactive) == nil)

        let plainGeoJSON = """
        {"type":"FeatureCollection","features":[{"type":"Feature","properties":{},"geometry":{"type":"LineString","coordinates":[[-122.34,47.68],[-122.33,47.69]]}}]}
        """
        let plainMap = GeoJSONMapView(plan: GeoJSONViewerPlan.parsing(plainGeoJSON, as: .geojson), allowsInteraction: false)
        #expect(plainMap.activityStats == nil)
        #expect(timelineFirstView(ofType: GeoActivitySummaryView.self, in: plainMap) == nil)
    }

    // MARK: - Units by locale

    /// Road distance and climb follow Foundation's choice for the locale's
    /// region and measurement system, whatever the language.
    private static let localeCases: [(identifier: String, distance: UnitLength, climb: UnitLength)] = [
        ("en_US", .miles, .feet),
        ("en_GB", .miles, .feet),
        ("de_DE", .kilometers, .meters),
        ("zh_Hans_US", .miles, .feet),
        ("zh-Hans_US", .miles, .feet),
        ("zh_Hans_CN", .kilometers, .meters),
        ("en_US@measure=metric", .kilometers, .meters),
        ("en_US@rg=dezzzz", .kilometers, .meters),
        ("zh_CN@rg=uszzzz", .miles, .feet),
        ("es_MX", .kilometers, .meters),
    ]

    @Test(arguments: localeCases)
    func unitsFollowTheLocale(identifier: String, distance: UnitLength, climb: UnitLength) {
        let locale = Locale(identifier: identifier)
        #expect(GeoActivityStats.distanceUnit(for: locale) == distance, "\(identifier)")
        #expect(GeoActivityStats.climbUnit(for: locale) == climb, "\(identifier)")
    }

    /// A metric measurement system on a US region (Settings > Language &
    /// Region > Measurement System) reads in kilometres, pace and splits included.
    @Test func metricMeasurementSystemOnAUSRegionReadsKilometres() throws {
        let data = try Self.makeSyntheticTrack(
            distanceMeters: 5.0 * 1_609.344, durationSeconds: 5.0 * 510.0, climbMeters: nil, pointCount: 100
        )
        let stats = try #require(GeoActivityStats.compute(from: data))
        let metric = stats.formatted(locale: Locale(identifier: "en_US@measure=metric"))
        #expect(metric.distance == "8.05 km")
        #expect(metric.averagePace == "5:17/km")
        #expect(metric.splits.count == 8)
        let us = stats.formatted(locale: Locale(identifier: "en_US"))
        #expect(us.distance == "5.00 mi")
    }

    // MARK: - Splits at unit boundaries

    /// An indoor track: samples a second apart at 4 m/s with the device's
    /// distance and no positions, ending at `meters`.
    private static func indoorTrack(meters: Double) -> [GeoActivityStats.TrackSample] {
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let seconds = Int((meters / 4).rounded(.up))
        return (0 ... seconds).map { second in
            GeoActivityStats.TrackSample(
                latitude: nil, longitude: nil, elevationMeters: nil,
                timestamp: start.addingTimeInterval(Double(second)),
                distanceMeters: min(meters, Double(second) * 4)
            )
        }
    }

    private static let mile = 1_609.344
    /// Track lengths and the split labels they read as.
    private static let boundaryCases: [(meters: Double, labels: [String])] = [
        // Exactly two miles: two whole splits, no zero-length remainder.
        (2 * mile, ["1", "2"]),
        // A few metres over: the remainder (under 5% of a mile) joins mile 2.
        (2 * mile + 30, ["1", "2"]),
        // 0.10 mi over: its own partial split.
        (2.1 * mile, ["1", "2", "0.10 mi"]),
        // A loop that ends a few metres short of 2 mi still has a numbered mile 2.
        (2 * mile - 5, ["1", "2"]),
        // Under one mile: one partial split.
        (0.5 * mile, ["0.50 mi"]),
    ]

    @Test(arguments: boundaryCases)
    func splitsAtUnitBoundaries(meters: Double, labels: [String]) throws {
        let stats = try #require(GeoActivityStats.compute(segments: [Self.indoorTrack(meters: meters)]))
        #expect(abs(stats.distanceMeters - meters) < 0.01)
        let splits = stats.formatted(locale: Locale(identifier: "en_US")).splits
        #expect(splits.map(\.label) == labels)
        let total = stats.splits(for: Locale(identifier: "en_US")).reduce(0) { $0 + $1.distanceMeters }
        #expect(abs(total - meters) < 0.01)
    }
}
