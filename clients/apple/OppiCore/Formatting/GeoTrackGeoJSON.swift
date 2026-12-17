import Foundation

/// One sample of an activity or route track, shared by XML and binary geo
/// adapters (`GPXAdapter`, `KMLAdapter`, `TCXAdapter`, `FITAdapter`) when
/// building the GeoJSON FeatureCollection the map and activity viewer read.
/// A sample without a position (an indoor workout's record) still carries
/// its time and sensor values.
struct GeoTrackPoint: Equatable, Sendable {
    let latitude: Double?
    let longitude: Double?
    let elevationMeters: Double?
    let timestamp: String?
    let heartRate: Double?
    let cadence: Double?
    /// The device's cumulative distance at this sample (FIT, TCX).
    let distanceMeters: Double?
    let power: Double?
    let speedMetersPerSecond: Double?
    /// The device lap the sample belongs to, from 1.
    let lap: Int?

    init(
        latitude: Double?,
        longitude: Double?,
        elevationMeters: Double? = nil,
        timestamp: String? = nil,
        heartRate: Double? = nil,
        cadence: Double? = nil,
        distanceMeters: Double? = nil,
        power: Double? = nil,
        speedMetersPerSecond: Double? = nil,
        lap: Int? = nil
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.elevationMeters = elevationMeters
        self.timestamp = timestamp
        self.heartRate = heartRate
        self.cadence = cadence
        self.distanceMeters = distanceMeters
        self.power = power
        self.speedMetersPerSecond = speedMetersPerSecond
        self.lap = lap
    }

    var isValidCoordinate: Bool {
        guard let latitude, let longitude else { return false }
        return latitude.isFinite && longitude.isFinite
            && (-90.0 ... 90.0).contains(latitude)
            && (-180.0 ... 180.0).contains(longitude)
    }

    /// The GeoJSON position; nil without a valid coordinate.
    var geoJSONPosition: [Double]? {
        guard isValidCoordinate, let latitude, let longitude else { return nil }
        if let elevationMeters, elevationMeters.isFinite {
            return [longitude, latitude, elevationMeters]
        }
        return [longitude, latitude]
    }

    /// The same sample in lap `lap`.
    func inLap(_ lap: Int?) -> Self {
        Self(
            latitude: latitude, longitude: longitude, elevationMeters: elevationMeters, timestamp: timestamp,
            heartRate: heartRate, cadence: cadence, distanceMeters: distanceMeters, power: power,
            speedMetersPerSecond: speedMetersPerSecond, lap: lap
        )
    }
}

/// Deterministic GeoJSON builder for geo format adapters.
///
/// Emits RFC 7946 GeoJSON with `properties.coordinateProperties` following the
/// togeojson convention (`times`, `elevation`, `heartRates`, `cadences`, plus
/// `distances`, `powers`, `speeds` and the per-sample `lap`), which
/// `GeoJSONLinkedFeatures` (chart linking) and `GeoActivity` read. An
/// activity's device laps ride in `properties.laps` (`GeoActivity.Lap`'s
/// keys) and its sport in `properties.sport`. Bytes are encoded with
/// `.sortedKeys` so identical inputs yield byte-equal plans
/// (`GeoJSONMapView.displays(_:)`).
enum GeoTrackGeoJSON {
    /// The per-sample series a track carries, by `coordinateProperties` key.
    private static let series: [(key: String, value: @Sendable (GeoTrackPoint) -> Any?)] = [
        ("times", { $0.timestamp }),
        ("elevation", { $0.elevationMeters }),
        ("heartRates", { $0.heartRate }),
        ("cadences", { $0.cadence }),
        ("distances", { $0.distanceMeters }),
        ("powers", { $0.power }),
        ("speeds", { $0.speedMetersPerSecond }),
        ("lap", { $0.lap }),
    ]

    /// The `coordinateProperties` of `segments`: each series some sample
    /// carries, one array per segment when there are several.
    private static func coordinateProperties(_ segments: [[GeoTrackPoint]]) -> [String: Any] {
        var properties: [String: Any] = [:]
        for (key, value) in series where segments.contains(where: { $0.contains { value($0) != nil } }) {
            let arrays = segments.map { segment in segment.map { value($0) ?? NSNull() } }
            properties[key] = arrays.count == 1 ? arrays[0] : arrays
        }
        return properties
    }

    /// Builds a `LineString` (1 segment) or `MultiLineString` (>1 segments)
    /// feature from track segments. A single-point-only track becomes a `Point`.
    /// Samples without a valid position are left out.
    static func trackFeature(
        segments rawSegments: [[GeoTrackPoint]],
        properties baseProperties: [String: Any]
    ) -> [String: Any]? {
        let segments = rawSegments
            .map { $0.filter(\.isValidCoordinate) }
            .filter { $0.count >= 2 }

        if segments.isEmpty {
            if let lone = rawSegments.flatMap({ $0 }).first(where: \.isValidCoordinate) {
                return pointFeature(lone, properties: baseProperties)
            }
            return nil
        }

        var properties = baseProperties
        let geometry: [String: Any] = segments.count == 1
            ? ["type": "LineString", "coordinates": segments[0].compactMap(\.geoJSONPosition)]
            : ["type": "MultiLineString", "coordinates": segments.map { $0.compactMap(\.geoJSONPosition) }]
        let perSample = coordinateProperties(segments)
        if !perSample.isEmpty {
            properties["coordinateProperties"] = perSample
        }
        return [
            "type": "Feature",
            "geometry": geometry,
            "properties": properties,
        ]
    }

    /// An activity recorded without positions (a treadmill run, a strength
    /// session): a feature with no geometry (RFC 7946 §3.2) whose
    /// `coordinateProperties` hold one value per sample. Nil without two
    /// timestamped samples.
    static func unlocatedFeature(samples: [GeoTrackPoint], properties baseProperties: [String: Any]) -> [String: Any]? {
        guard samples.lazy.filter({ $0.timestamp != nil }).prefix(2).count == 2 else { return nil }
        var properties = baseProperties
        properties["coordinateProperties"] = coordinateProperties([samples])
        return [
            "type": "Feature",
            "geometry": NSNull(),
            "properties": properties,
        ]
    }

    static func pointFeature(_ point: GeoTrackPoint, properties: [String: Any]) -> [String: Any]? {
        guard let position = GeoTrackPoint(
            latitude: point.latitude, longitude: point.longitude, elevationMeters: point.elevationMeters
        ).geoJSONPosition else { return nil }
        return [
            "type": "Feature",
            "geometry": [
                "type": "Point",
                "coordinates": position,
            ],
            "properties": properties,
        ]
    }

    static func polygonFeature(
        rings rawRings: [[[Double]]],
        properties: [String: Any]
    ) -> [String: Any]? {
        let rings = rawRings.compactMap { closedRing($0) }
        guard !rings.isEmpty else { return nil }
        return [
            "type": "Feature",
            "geometry": [
                "type": "Polygon",
                "coordinates": rings,
            ],
            "properties": properties,
        ]
    }

    static func encodeFeatureCollection(_ features: [[String: Any]]) throws(FormatAdapterFailure) -> Data {
        let collection: [String: Any] = [
            "type": "FeatureCollection",
            "features": features,
        ]
        do {
            return try JSONSerialization.data(withJSONObject: collection, options: [.sortedKeys])
        } catch {
            throw FormatAdapterFailure(reason: "Could not encode GeoJSON")
        }
    }

    /// Strips any XML namespace prefix (`gpxtpx:hr` → `hr`) and lowercases.
    static func localXMLName(_ elementName: String) -> String {
        if let colon = elementName.lastIndex(of: ":") {
            return elementName[elementName.index(after: colon)...].lowercased()
        }
        return elementName.lowercased()
    }

    /// Deterministic UTC ISO-8601 timestamp (`YYYY-MM-DDTHH:mm:ssZ`).
    static func iso8601String(from date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: false, timeZone: TimeZone(secondsFromGMT: 0) ?? .current))
    }

    /// Parses ISO-8601 timestamps with or without fractional seconds.
    static func parseISO8601(_ string: String) -> Date? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed) {
            return date
        }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(trimmed) {
            return date
        }
        return nil
    }

    private static func closedRing(_ ring: [[Double]]) -> [[Double]]? {
        guard ring.count >= 3 else { return nil }
        guard let first = ring.first, let last = ring.last else { return nil }
        if first.prefix(2).elementsEqual(last.prefix(2)) {
            return ring.count >= 4 ? ring : nil
        }
        var closed = ring
        closed.append(first)
        return closed.count >= 4 ? closed : nil
    }
}
