import Foundation

/// A recorded activity as the activity viewer shows it: the timestamped
/// samples of a GeoJSON document's tracks (with or without positions), the
/// device's laps, its sport, and the stats `GeoActivityStats` computes from
/// the samples.
///
/// Every geo adapter emits the same GeoJSON family model
/// (`GeoTrackGeoJSON`), so this reads GPX, KML, TCX, FIT and timestamped
/// GeoJSON alike: per-sample values from `properties.coordinateProperties`
/// (`times`, `elevation`, `heartRates`, `cadences`, `distances`, `powers`,
/// `speeds`, `lap`), laps from `properties.laps`, the sport from
/// `properties.sport` (or GPX's `type`). A feature without geometry is an
/// activity recorded without positions; it still has charts and laps.
struct GeoActivity: Equatable, Sendable {
    typealias Sample = GeoActivityStats.TrackSample

    /// A device lap. Values the file leaves out are filled from the lap's own
    /// samples (`resolvedLaps`).
    struct Lap: Equatable, Sendable {
        let number: Int
        var startTime: Date?
        /// Timer time (moving, pauses excluded) when the device recorded it,
        /// else elapsed time.
        var durationSeconds: Double?
        var distanceMeters: Double?
        var averageHeartRate: Double?
        /// Elevation gain over the lap's samples, counted the way splits count
        /// it; nil when the track has no elevation.
        var climbMeters: Double?
    }

    /// Samples per track segment, in document order.
    let segments: [[Sample]]
    /// The device laps as the file records them, in order.
    let laps: [Lap]
    /// The sport, lowercased (`running`, `cycling`, …), when the file names one.
    let sport: String?
    /// Distance, pace and splits; nil when the samples cover no distance (a
    /// strength session).
    let stats: GeoActivityStats?

    init(segments: [[Sample]], laps: [Lap], sport: String?) {
        self.segments = segments
        self.laps = laps
        self.sport = sport
        stats = GeoActivityStats.compute(segments: segments)
    }

    // MARK: Reading

    /// The activity in GeoJSON bytes; nil when no feature carries two timestamped samples.
    static func read(_ geoJSONData: Data) -> Self? {
        guard let root = try? JSONSerialization.jsonObject(with: geoJSONData) else { return nil }
        return read(geoJSONObject: root)
    }

    /// The activity in a parsed GeoJSON object; nil when no feature carries
    /// two timestamped samples.
    static func read(geoJSONObject root: Any) -> Self? {
        var reader = Reader()
        reader.visit(root)
        let segments = reader.segments.filter { $0.lazy.filter { $0.timestamp != nil }.prefix(2).count == 2 }
        guard !segments.isEmpty else { return nil }
        return Self(segments: segments, laps: reader.laps, sport: reader.sport)
    }

    // MARK: Derived values

    /// Whether any sample has a position: the map has a track to draw.
    var hasPositions: Bool {
        segments.contains { $0.contains { $0.latitude != nil && $0.longitude != nil } }
    }

    var startTime: Date? {
        segments.lazy.compactMap { $0.lazy.compactMap(\.timestamp).first }.first
    }

    /// First to last timestamp.
    var elapsedSeconds: TimeInterval {
        let times = segments.joined().compactMap(\.timestamp)
        guard let first = times.min(), let last = times.max() else { return 0 }
        return last.timeIntervalSince(first)
    }

    var averageHeartRate: Double? { Self.mean(segments.joined().compactMap(\.heartRate)) }
    var maxHeartRate: Double? { segments.joined().compactMap(\.heartRate).max() }
    var averagePower: Double? { Self.mean(segments.joined().compactMap(\.power)) }

    /// Mean cadence while moving, in the unit `cadenceUnit` names.
    var averageCadence: Double? {
        Self.mean(segments.joined().compactMap(\.cadence).filter { $0 > 0 }).map { $0 * cadenceScale }
    }

    /// Running, walking and hiking devices record cadence per leg (strides);
    /// people read steps per minute, both legs.
    var countsSteps: Bool {
        guard let sport else { return false }
        return ["running", "run", "walking", "walk", "hiking", "hike", "trail_running", "treadmill"].contains(sport)
    }

    private var cadenceScale: Double { countsSteps ? 2 : 1 }

    var isSwim: Bool { sport == "swimming" || sport == "swim" }

    /// A walk or hike: its slow stretches are the activity, not a break in it.
    var isWalk: Bool {
        guard let sport else { return false }
        return ["walking", "walk", "hiking", "hike"].contains(sport)
    }

    private static func mean(_ values: [Double]) -> Double? {
        let valid = values.filter(\.isFinite)
        return valid.isEmpty ? nil : valid.reduce(0, +) / Double(valid.count)
    }

    /// The laps worth a table: two or more (one lap is the whole activity).
    var tableLaps: [Lap] { laps.count >= 2 ? resolvedLaps() : [] }

    /// The laps with values the file left out filled from each lap's own
    /// samples: duration from its first to last timestamp, distance from its
    /// samples' distance, heart rate from their mean. Climb is always the sum
    /// of the activity's climb steps that end in the lap, as splits sum them.
    func resolvedLaps() -> [Lap] {
        var byLap: [Int: [Sample]] = [:]
        for sample in segments.joined() {
            if let lap = sample.lap { byLap[lap, default: []].append(sample) }
        }
        let hasClimb = stats?.totalClimbMeters != nil
        var climbByLap: [Int: Double] = [:]
        if hasClimb, let stats {
            // Each step ends at the sample after it; segments all have steps.
            for (segment, steps) in zip(segments, stats.steps) {
                for (sample, step) in zip(segment.dropFirst(), steps) {
                    if let lap = sample.lap { climbByLap[lap, default: 0] += step.climbMeters }
                }
            }
        }
        return laps.map { lap in
            var resolved = lap
            let samples = byLap[lap.number] ?? []
            let times = samples.compactMap(\.timestamp)
            if resolved.startTime == nil { resolved.startTime = times.min() }
            if resolved.durationSeconds == nil, let first = times.min(), let last = times.max(), last > first {
                resolved.durationSeconds = last.timeIntervalSince(first)
            }
            if resolved.distanceMeters == nil, samples.count >= 2 {
                let meters = GeoActivityStats.compute(segments: [samples])?.distanceMeters
                resolved.distanceMeters = meters
            }
            if resolved.averageHeartRate == nil { resolved.averageHeartRate = Self.mean(samples.compactMap(\.heartRate)) }
            resolved.climbMeters = hasClimb ? climbByLap[lap.number] ?? 0 : nil
            return resolved
        }
    }

    /// Each sample's distance along the activity in metres, in the order of
    /// `segments.joined()`: the moving distance `GeoActivityStats` counts, so a
    /// stop adds none and the split boundaries fall where the splits do. Nil
    /// when the activity covers no distance.
    func cumulativeMeters() -> [Double]? {
        guard let stats else { return nil }
        var result: [Double] = []
        result.reserveCapacity(segments.reduce(0) { $0 + $1.count })
        var total = 0.0
        // Every segment has two samples or more, so each has its steps.
        for steps in stats.steps {
            result.append(total)
            for step in steps {
                total += step.distanceMeters
                result.append(total)
            }
        }
        return result
    }

    // MARK: GeoJSON extraction

    /// Reads the features that carry `coordinateProperties.times`; every other
    /// feature is skipped without reading its coordinates.
    private struct Reader {
        var segments: [[Sample]] = []
        var laps: [Lap] = []
        var sport: String?

        mutating func visit(_ node: Any) {
            guard let object = node as? [String: Any], let type = object["type"] as? String else { return }
            switch type {
            case "FeatureCollection":
                for feature in object["features"] as? [Any] ?? [] {
                    visit(feature)
                }
            case "Feature":
                let props = object["properties"] as? [String: Any] ?? [:]
                guard let coordProps = props["coordinateProperties"] as? [String: Any], coordProps["times"] != nil else { return }
                let before = segments.count
                if let geometry = object["geometry"] as? [String: Any] {
                    visitGeometry(geometry, coordProps: coordProps)
                } else {
                    // No geometry: one value per sample, no positions.
                    let count = (coordProps["times"] as? [Any])?.count ?? 0
                    appendSegment(coords: Array(repeating: NSNull(), count: count), values: coordProps, located: false)
                }
                guard segments.count > before else { return }
                if laps.isEmpty { laps = Self.laps(props["laps"]) }
                if sport == nil {
                    sport = ((props["sport"] ?? props["type"]) as? String).map { $0.lowercased() }
                }
            default:
                break
            }
        }

        private static func laps(_ value: Any?) -> [Lap] {
            guard let objects = value as? [[String: Any]] else { return [] }
            return objects.enumerated().map { index, object in
                func number(_ key: String) -> Double? {
                    guard let value = (object[key] as? NSNumber)?.doubleValue, value.isFinite, value >= 0 else { return nil }
                    return value
                }
                return Lap(
                    number: index + 1,
                    startTime: (object["startTime"] as? String).flatMap(GeoTrackGeoJSON.parseISO8601),
                    durationSeconds: number("timerSeconds") ?? number("elapsedSeconds"),
                    distanceMeters: number("distanceMeters"),
                    averageHeartRate: number("averageHeartRate").flatMap { $0 > 0 ? $0 : nil }
                )
            }
        }

        private mutating func visitGeometry(_ geometry: [String: Any], coordProps: [String: Any]) {
            guard let type = geometry["type"] as? String else { return }
            switch type {
            case "LineString":
                appendSegment(coords: geometry["coordinates"] as? [Any] ?? [], values: coordProps, located: true)
            case "MultiLineString":
                let parts = geometry["coordinates"] as? [Any] ?? []
                var offset = 0
                for (index, part) in parts.enumerated() {
                    let coords = part as? [Any] ?? []
                    var values: [String: Any] = [:]
                    for (key, array) in coordProps {
                        values[key] = Self.slice(array as? [Any], partIndex: index, partCount: parts.count, offset: offset, length: coords.count)
                    }
                    appendSegment(coords: coords, values: values, located: true)
                    offset += coords.count
                }
            default:
                break
            }
        }

        /// One part's values: an array per part, or one flat array over every part.
        private static func slice(_ array: [Any]?, partIndex: Int, partCount: Int, offset: Int, length: Int) -> [Any]? {
            guard let array else { return nil }
            if array.first is [Any], array.count == partCount {
                return array[partIndex] as? [Any]
            }
            guard offset < array.count else { return nil }
            return Array(array[offset ..< min(array.count, offset + length)])
        }

        private mutating func appendSegment(coords: [Any], values: [String: Any], located: Bool) {
            let times = values["times"] as? [Any]
            let elevations = values["elevation"] as? [Any]
            let heartRates = (values["heartRates"] ?? values["heartRate"] ?? values["hr"]) as? [Any]
            let cadences = values["cadences"] as? [Any]
            let distances = values["distances"] as? [Any]
            let powers = values["powers"] as? [Any]
            let speeds = values["speeds"] as? [Any]
            let laps = values["lap"] as? [Any]
            func number(_ array: [Any]?, _ index: Int) -> Double? {
                guard let array, index < array.count, let value = (array[index] as? NSNumber)?.doubleValue,
                      value.isFinite else { return nil }
                return value
            }
            var samples: [Sample] = []
            samples.reserveCapacity(coords.count)
            for (index, rawCoord) in coords.enumerated() {
                var latitude: Double?
                var longitude: Double?
                var coordinateElevation: Double?
                if located {
                    guard let pair = rawCoord as? [Any], pair.count >= 2,
                          let lon = (pair[0] as? NSNumber)?.doubleValue,
                          let lat = (pair[1] as? NSNumber)?.doubleValue,
                          lat.isFinite, lon.isFinite else {
                        continue
                    }
                    latitude = lat
                    longitude = lon
                    coordinateElevation = pair.count >= 3 ? (pair[2] as? NSNumber)?.doubleValue : nil
                }
                let elevation = (coordinateElevation ?? number(elevations, index)).flatMap { $0.isFinite ? $0 : nil }
                let time: Date? = times.flatMap { index < $0.count ? ($0[index] as? String).flatMap(GeoTrackGeoJSON.parseISO8601) : nil }
                samples.append(Sample(
                    latitude: latitude,
                    longitude: longitude,
                    elevationMeters: elevation,
                    timestamp: time,
                    distanceMeters: number(distances, index).flatMap { $0 >= 0 ? $0 : nil },
                    heartRate: number(heartRates, index).flatMap { $0 > 0 ? $0 : nil },
                    cadence: number(cadences, index).flatMap { $0 >= 0 ? $0 : nil },
                    power: number(powers, index).flatMap { $0 >= 0 ? $0 : nil },
                    speedMetersPerSecond: number(speeds, index).flatMap { $0 >= 0 ? $0 : nil },
                    lap: number(laps, index).map { Int($0) }
                ))
            }
            if samples.count >= 2 {
                segments.append(samples)
            }
        }
    }
}
