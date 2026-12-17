import Foundation
import Testing
import UIKit
@testable import Oppi

@Suite("Geo activity viewer: metrics, tables, chart series")
struct GeoActivityTests {
    private static let start = Date(timeIntervalSince1970: 1_791_815_400)
    private static let us = Locale(identifier: "en_US")

    /// A straight run north, a sample a second at 3 m/s, built by `values`
    /// per second (heart rate, cadence, power, elevation; nil leaves it out).
    private static func run(
        seconds: Int,
        located: Bool = true,
        sport: String? = "running",
        lap: (Int) -> Int? = { _ in nil },
        values: (Int) -> (heartRate: Double?, cadence: Double?, power: Double?, elevation: Double?)
    ) throws -> Data {
        let degreesPerMeter = 180.0 / (.pi * 6_371_000.0)
        let points = (0 ... seconds).map { second in
            let value = values(second)
            return GeoTrackPoint(
                latitude: located ? 45.5 + Double(second) * 3 * degreesPerMeter : nil,
                longitude: located ? -122.65 : nil,
                elevationMeters: value.elevation,
                timestamp: GeoTrackGeoJSON.iso8601String(from: start.addingTimeInterval(Double(second))),
                heartRate: value.heartRate,
                cadence: value.cadence,
                distanceMeters: located ? nil : Double(second) * 3,
                power: value.power
            ).inLap(lap(second))
        }
        var properties: [String: Any] = [:]
        if let sport { properties["sport"] = sport }
        let feature = located
            ? GeoTrackGeoJSON.trackFeature(segments: [points], properties: properties)
            : GeoTrackGeoJSON.unlocatedFeature(samples: points, properties: properties)
        return try GeoTrackGeoJSON.encodeFeatureCollection([try #require(feature)])
    }

    /// A workout without positions at `speeds[second]` m/s, the device's distance.
    private static func deviceDistance(speeds: [Double], sport: String) throws -> GeoActivity {
        var meters = 0.0
        let points = (0 ... speeds.count).map { second in
            if second > 0 { meters += speeds[second - 1] }
            return GeoTrackPoint(
                latitude: nil,
                longitude: nil,
                timestamp: GeoTrackGeoJSON.iso8601String(from: start.addingTimeInterval(Double(second))),
                distanceMeters: meters
            )
        }
        let feature = try #require(GeoTrackGeoJSON.unlocatedFeature(samples: points, properties: ["sport": sport]))
        return try #require(GeoActivity.read(GeoTrackGeoJSON.encodeFeatureCollection([feature])))
    }

    private static func paceRows(_ activity: GeoActivity) throws -> [[String: Any]] {
        try rows(try #require(activity.charts(locale: us, colors: [:]).first { $0.metric == .pace }))
    }

    private static func rows(_ chart: GeoActivity.Chart) throws -> [[String: Any]] {
        let spec = try #require(JSONSerialization.jsonObject(with: Data(chart.spec.utf8)) as? [String: Any])
        let data = try #require(spec["data"] as? [String: Any])
        return try #require(data["values"] as? [[String: Any]])
    }

    // MARK: - Series

    @Test func chartsOnlyForMetricsTheFileHasWithGapsLeftOut() throws {
        // 30 minutes; heart rate drops out between minutes 10 and 15; no cadence or power.
        let data = try Self.run(seconds: 1_800) { second in
            (heartRate: (600 ..< 900).contains(second) ? nil : 150, cadence: nil, power: nil,
             elevation: 20 + 10 * sin(Double(second) / 300))
        }
        let activity = try #require(GeoActivity.read(data))
        let charts = activity.charts(locale: Self.us, colors: [:])
        #expect(charts.map(\.metric) == [.pace, .heartRate, .elevation])

        let pace = try Self.rows(charts[0])
        let heartRate = try Self.rows(charts[1])
        #expect(pace.count <= VegaLiteBudget.inlineRows)
        #expect(pace.count > 150)
        // The gap's buckets have no heart rate row; the line skips them.
        #expect(heartRate.count < pace.count - 20)
        #expect(heartRate.allSatisfy { ($0["heartRate"] as? Double) == 150 })
        // Distance in miles along x; 3 m/s is 8:56/mi.
        let lastDistance = try #require(pace.last?["distance"] as? Double)
        #expect(abs(lastDistance - 5_400 / 1_609.344) < 0.02)
        let paceValue = try #require(pace[pace.count / 2]["pace"] as? Double)
        #expect(abs(paceValue - 1_609.344 / 3 / 60) < 0.01)
        #expect(pace[pace.count / 2]["paceText"] as? String == "8:56")
        // Rows carry the split they fall in, so a split's tap dims the rest.
        #expect(pace.first?["split"] as? Int == 1)
        #expect(pace.last?["split"] as? Int == 4)
    }

    @Test func chartSpecsDrawNativelyInTheLocalesUnits() throws {
        let data = try Self.run(seconds: 900) { second in
            (heartRate: 140 + Double(second % 20), cadence: 85, power: 250, elevation: 30 + Double(second) / 60)
        }
        let activity = try #require(GeoActivity.read(data))
        let usCharts = activity.charts(locale: Self.us, colors: [.pace: "#3366ff"])
        #expect(usCharts.map(\.metric) == [.pace, .heartRate, .elevation, .cadence, .power])
        for chart in usCharts {
            // Parsing fails for anything outside the native subset.
            _ = try VegaLiteSpec.parse(chart.spec)
            #expect(chart.spec.contains("\"title\":\"Distance (mi)\""), "\(chart.metric)")
        }
        #expect(usCharts[0].spec.contains("Pace (\\/mi)") || usCharts[0].spec.contains("Pace (/mi)"))
        #expect(usCharts[2].spec.contains("Elevation (ft)"))
        // Steps per minute for a run: per-leg cadence doubled.
        #expect(try Self.rows(usCharts[3]).allSatisfy { ($0["cadence"] as? Double) == 170 })

        let deCharts = activity.charts(locale: Locale(identifier: "de_DE"), colors: [:])
        #expect(deCharts[0].spec.contains("Distance (km)"))
        #expect(deCharts[2].spec.contains("Elevation (m)"))
    }

    @Test func paceAxisReadsMinutesAndSeconds() throws {
        let data = try Self.run(seconds: 600) { _ in (nil, nil, nil, nil) }
        let activity = try #require(GeoActivity.read(data))
        let chart = try #require(activity.charts(locale: Self.us, colors: [:]).first)
        let spec = try #require(JSONSerialization.jsonObject(with: Data(chart.spec.utf8)) as? [String: Any])
        let encoding = try #require(spec["encoding"] as? [String: Any])
        let y = try #require(encoding["y"] as? [String: Any])
        let axis = try #require(y["axis"] as? [String: Any])
        let expression = try VegaLiteExpression.parse(try #require(axis["labelExpr"] as? String))
        func label(_ minutes: Double) -> String {
            expression.evaluate { _ in .number(minutes) }.string
        }
        #expect(label(8.5) == "8:30")
        #expect(label(7.999) == "8:00")
        #expect(label(10) == "10:00")
        // Faster pace up.
        #expect((y["scale"] as? [String: Any])?["reverse"] as? Bool == true)
    }

    @Test func paceLineBreaksWhileWalkingAndKeepsItsFastestStretchOnTheAxis() throws {
        // 5 min walking at 1.2 m/s, 20 min running at 3 m/s with a 1-minute
        // surge at 4.5 m/s, 5 min walking: no positions, the device's distance.
        let speeds: [Double] = (0 ..< 1_800).map { second in
            switch second {
            case ..<300, 1_500...: 1.2
            case 900 ..< 960: 4.5
            default: 3
            }
        }
        let activity = try Self.deviceDistance(speeds: speeds, sport: "running")
        let chart = try #require(activity.charts(locale: Self.us, colors: [:]).first { $0.metric == .pace })
        let rows = try Self.rows(chart)
        let paces = rows.compactMap { $0["pace"] as? Double }

        // Walking rows stay, without a pace: the line breaks there.
        #expect(rows.first?["pace"] is NSNull)
        #expect(rows.last?["pace"] is NSNull)
        // No row reads the walk's 22:21/mi; only the rows where walking turns
        // to running blend the two.
        #expect(paces.allSatisfy { $0 < 20 })
        // The surge reads near its real 5:58/mi, and the axis holds every pace drawn.
        let fastest = try #require(paces.min())
        #expect(fastest < 6.1)
        let spec = try #require(JSONSerialization.jsonObject(with: Data(chart.spec.utf8)) as? [String: Any])
        let scale = try #require(((spec["encoding"] as? [String: Any])?["y"] as? [String: Any])?["scale"] as? [String: Any])
        let domain = try #require(scale["domain"] as? [Double])
        #expect(scale["clamp"] == nil)
        let slowest = try #require(paces.max())
        #expect(domain[0] <= fastest && domain[1] >= slowest)

        // A hike keeps its slow stretches: they are the activity.
        let hike = try Self.paceRows(Self.deviceDistance(speeds: speeds, sport: "hiking"))
        #expect(hike.allSatisfy { $0["pace"] is Double })
        #expect(try #require(hike.first?["pace"] as? Double) > 22)
    }

    @Test func intervalRecoveriesKeepTheirPace() throws {
        // Six 3-minute reps at 6:00/mi, each followed by a 2-minute jog at 9:30/mi.
        let mile = 1_609.344
        let speeds: [Double] = (0 ..< 1_800).map { $0 % 300 < 180 ? mile / 360 : mile / 570 }
        let rows = try Self.paceRows(Self.deviceDistance(speeds: speeds, sport: "running"))
        #expect(rows.allSatisfy { $0["pace"] is Double })
        // Mid-recovery rows read the jog's own 9:30.
        let paces = rows.compactMap { $0["pace"] as? Double }
        #expect(paces.contains { abs($0 - 9.5) < 0.05 })
        #expect(paces.contains { abs($0 - 6) < 0.05 })
    }

    // MARK: - Workouts without distance, laps or positions

    @Test func strengthSessionShowsDurationAndHeartRateOverTime() throws {
        let data = try Self.run(seconds: 2_400, located: false, sport: nil) { second in
            (heartRate: 100 + Double(second % 60), cadence: nil, power: nil, elevation: nil)
        }
        // No distance either: rebuild the feature without the device distance.
        var root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var features = try #require(root["features"] as? [[String: Any]])
        var props = try #require(features[0]["properties"] as? [String: Any])
        var coordProps = try #require(props["coordinateProperties"] as? [String: Any])
        coordProps["distances"] = nil
        props["coordinateProperties"] = coordProps
        features[0]["properties"] = props
        root["features"] = features
        let activity = try #require(GeoActivity.read(JSONSerialization.data(withJSONObject: root)))

        #expect(activity.stats == nil)
        #expect(!activity.hasPositions)
        let metrics = activity.metrics(locale: Self.us)
        #expect(metrics.map(\.id) == ["duration", "heartRate", "maxHeartRate"])
        #expect(metrics[0].value == "40:00")
        #expect(activity.lapsTable(locale: Self.us) == nil)
        #expect(activity.splitsTable(locale: Self.us) == nil)
        let charts = activity.charts(locale: Self.us, colors: [:])
        #expect(charts.map(\.metric) == [.heartRate])
        let rows = try Self.rows(try #require(charts.first))
        // The last bucket's mean time, within its width of the end.
        let lastMinute = try #require(rows.last?["minutes"] as? Double)
        #expect(lastMinute > 39.7 && lastMinute <= 40)
        #expect(charts[0].spec.contains("Time (min)"))
    }

    @Test func mileLapsLeaveOutTheSameMileSplits() throws {
        // 5,400 m at 3 m/s: three whole miles and a 573 m remainder.
        let data = try Self.run(seconds: 1_800) { _ in (nil, nil, nil, nil) }
        let read = try #require(GeoActivity.read(data))
        let mile = 1_609.344
        let mileLaps = [mile, mile + 5, mile - 5, 5_400 - 3 * mile].enumerated().map { index, meters in
            GeoActivity.Lap(number: index + 1, distanceMeters: meters)
        }
        let activity = GeoActivity(segments: read.segments, laps: mileLaps, sport: "running")
        #expect(activity.lapsTable(locale: Self.us)?.rows.count == 4)
        #expect(activity.splitsTable(locale: Self.us) == nil)
        // In kilometres the mile laps are not the splits.
        #expect(activity.splitsTable(locale: Locale(identifier: "de_DE"))?.rows.count == 6)

        // Laps of another length keep the splits.
        let halfMiles = (1 ... 7).map { GeoActivity.Lap(number: $0, distanceMeters: mile / 2) }
        let intervals = GeoActivity(segments: read.segments, laps: halfMiles, sport: "running")
        #expect(intervals.splitsTable(locale: Self.us) != nil)
    }

    @Test func lapsShowTheClimbTheLeftOutSplitsWouldHave() throws {
        // 5,400 m at 3 m/s in mile laps; a steady 30 m climb across the second.
        let secondsPerMile = 1_609.344 / 3
        let data = try Self.run(seconds: 1_800, lap: { min(4, Int(Double($0) / secondsPerMile) + 1) }) { second in
            (nil, nil, nil, 100 + 30 * min(1, max(0, Double(second) / secondsPerMile - 1)))
        }
        let read = try #require(GeoActivity.read(data))
        let laps = (1 ... 4).map { GeoActivity.Lap(number: $0) }
        let activity = GeoActivity(segments: read.segments, laps: laps, sport: "running")
        #expect(activity.splitsTable(locale: Self.us) == nil)

        let resolved = activity.resolvedLaps()
        let climbs = resolved.compactMap(\.climbMeters)
        #expect(climbs.count == 4)
        // The laps hold the whole climb, the second lap nearly all of it.
        #expect(abs(climbs.reduce(0, +) - (activity.stats?.totalClimbMeters ?? -1)) < 1e-6)
        #expect(climbs[1] > 25)
        #expect(climbs[0] == 0 && climbs[3] == 0)

        let table = try #require(activity.lapsTable(locale: Self.us))
        let elev = try #require(table.headers.firstIndex(of: "Elev"))
        let feet = Int((climbs[1] / 0.3048).rounded())
        #expect(table.rows[0].cells[elev] == "+0 ft")
        #expect(table.rows[1].cells[elev] == "+\(feet) ft")
        #expect(table.rows[1].spoken.contains("climb \(feet) feet"))
        let metric = try #require(activity.lapsTable(locale: Locale(identifier: "de_DE")))
        #expect(metric.rows[1].cells[elev].hasSuffix(" m"))

        // A track without elevation has no climb column.
        let flat = try #require(GeoActivity.read(Self.run(seconds: 1_800, lap: { min(4, $0 / 537 + 1) }) { _ in (nil, nil, nil, nil) }))
        let flatLaps = GeoActivity(segments: flat.segments, laps: laps, sport: "running")
        #expect(flatLaps.lapsTable(locale: Self.us)?.headers.contains("Elev") == false)
    }

    @Test func swimPaceReadsPerHundredAndHasNoSplits() throws {
        let data = try Self.run(seconds: 600, located: false, sport: "swimming") { _ in (nil, nil, nil, nil) }
        let activity = try #require(GeoActivity.read(data))
        // 3 m/s is 0:30 per 100 yd.
        let pace = try #require(activity.metrics(locale: Self.us).first { $0.id == "pace" })
        #expect(pace.value == "0:30/100yd")
        #expect(activity.splitsTable(locale: Self.us) == nil)
        let metricPace = try #require(activity.metrics(locale: Locale(identifier: "de_DE")).first { $0.id == "pace" })
        #expect(metricPace.value == "0:33/100m")
    }

    // MARK: - The viewer

    @MainActor
    @Test func tappingASplitHighlightsItOnTheMapAndInTheTable() throws {
        let gpx = try String(contentsOf: ProtocolFixtures.url("fixtures/formats/gpx/river-loop.gpx"), encoding: .utf8)
        let plan = GeoJSONViewerPlan.parsing(gpx, as: .gpx)
        let activity = try #require(plan.geoJSONData.flatMap(GeoActivity.read))
        let view = GeoActivityDetailView(plan: plan, activity: activity, locale: Self.us)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(view)
        window.isHidden = false
        defer { window.isHidden = true }
        view.frame = window.bounds
        view.layoutIfNeeded()

        #expect(timelineFirstView(ofType: GeoJSONMapView.self, in: view) != nil)
        let rows = timelineAllViews(in: view).compactMap { $0 as? ActivityTableRow }.filter(\.isAccessibilityElement)
        #expect(rows.map(\.accessibilityIdentifier) == (1 ... 5).map { "activity.split.\($0)" })
        rows[1].sendActions(for: .touchUpInside)
        #expect(view.vegaLiteSelections.highlight?.fields == ["split": .value(.number(2))])
        #expect(rows[1].isSelected)
        #expect(!rows[0].isSelected)
        let map = try #require(timelineFirstView(ofType: GeoJSONMapView.self, in: view))
        #expect(map.accessibilityValue?.hasPrefix("split 2") == true)

        // Tapped again, the highlight clears.
        rows[1].sendActions(for: .touchUpInside)
        #expect(view.vegaLiteSelections.highlight == nil)
        #expect(!rows[1].isSelected)
    }

    @MainActor
    @Test func workoutWithoutPositionsHasNoMap() throws {
        let data = try Self.run(seconds: 600, located: false) { _ in (140, nil, nil, nil) }
        let activity = try #require(GeoActivity.read(data))
        let plan = GeoJSONViewerPlan(format: .geojson, sourceData: data, geoJSONData: data, failureReason: nil)
        let view = GeoActivityDetailView(plan: plan, activity: activity, locale: Self.us)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        view.layoutIfNeeded()
        #expect(timelineFirstView(ofType: GeoJSONMapView.self, in: view) == nil)
        #expect(timelineFirstView(ofType: NativeVegaLiteBlockView.self, in: view) != nil)
    }
}
