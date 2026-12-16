import Foundation

/// One point along an activity or route track, shared by XML and binary geo
/// adapters (`GPXAdapter`, `KMLAdapter`, `TCXAdapter`, `FITAdapter`) when
/// building the GeoJSON FeatureCollection the map and activity summary read.
struct GeoTrackPoint: Equatable, Sendable {
    let latitude: Double
    let longitude: Double
    let elevationMeters: Double?
    let timestamp: String?
    let heartRate: Double?
    let cadence: Double?
    let distanceMeters: Double?

    init(
        latitude: Double,
        longitude: Double,
        elevationMeters: Double? = nil,
        timestamp: String? = nil,
        heartRate: Double? = nil,
        cadence: Double? = nil,
        distanceMeters: Double? = nil
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.elevationMeters = elevationMeters
        self.timestamp = timestamp
        self.heartRate = heartRate
        self.cadence = cadence
        self.distanceMeters = distanceMeters
    }

    var isValidCoordinate: Bool {
        latitude.isFinite && longitude.isFinite
            && (-90.0 ... 90.0).contains(latitude)
            && (-180.0 ... 180.0).contains(longitude)
    }

    var geoJSONPosition: [Double] {
        if let elevationMeters, elevationMeters.isFinite {
            return [longitude, latitude, elevationMeters]
        }
        return [longitude, latitude]
    }
}

/// Deterministic GeoJSON builder for geo format adapters.
///
/// Emits RFC 7946 GeoJSON with `properties.coordinateProperties` following the
/// togeojson convention (`times`, `elevation`, `heartRates`, `cadences`), which
/// both `GeoJSONLinkedFeatures` (chart linking) and `GeoActivityStats` read.
/// Bytes are encoded with `.sortedKeys` so identical inputs yield byte-equal
/// plans (`GeoJSONMapView.displays(_:)`).
enum GeoTrackGeoJSON {
    /// Builds a `LineString` (1 segment) or `MultiLineString` (>1 segments)
    /// feature from track segments. A single-point-only track becomes a `Point`.
    static func trackFeature(
        segments rawSegments: [[GeoTrackPoint]],
        properties baseProperties: [String: Any]
    ) -> [String: Any]? {
        let segments = rawSegments
            .map { $0.filter(\.isValidCoordinate) }
            .filter { $0.count >= 2 }

        if segments.isEmpty {
            if let lone = rawSegments.flatMap({ $0 }).first(where: \.isValidCoordinate) {
                return pointFeature(
                    latitude: lone.latitude,
                    longitude: lone.longitude,
                    elevationMeters: lone.elevationMeters,
                    properties: baseProperties
                )
            }
            return nil
        }

        var properties = baseProperties
        let hasTimes = segments.contains { $0.contains { $0.timestamp != nil } }
        let hasElevation = segments.contains { $0.contains { $0.elevationMeters != nil } }
        let hasHeartRate = segments.contains { $0.contains { $0.heartRate != nil } }
        let hasCadence = segments.contains { $0.contains { $0.cadence != nil } }
        let hasDistance = segments.contains { $0.contains { $0.distanceMeters != nil } }

        let geometry: [String: Any]
        var coordinateProperties: [String: Any] = [:]

        if segments.count == 1, let segment = segments.first {
            geometry = [
                "type": "LineString",
                "coordinates": segment.map(\.geoJSONPosition),
            ]
            if hasTimes {
                coordinateProperties["times"] = segment.map { $0.timestamp.map { $0 as Any } ?? NSNull() }
            }
            if hasElevation {
                coordinateProperties["elevation"] = segment.map { $0.elevationMeters.map { $0 as Any } ?? NSNull() }
            }
            if hasHeartRate {
                coordinateProperties["heartRates"] = segment.map { $0.heartRate.map { $0 as Any } ?? NSNull() }
            }
            if hasCadence {
                coordinateProperties["cadences"] = segment.map { $0.cadence.map { $0 as Any } ?? NSNull() }
            }
            if hasDistance {
                coordinateProperties["distances"] = segment.map { $0.distanceMeters.map { $0 as Any } ?? NSNull() }
            }
        } else {
            geometry = [
                "type": "MultiLineString",
                "coordinates": segments.map { $0.map(\.geoJSONPosition) },
            ]
            if hasTimes {
                coordinateProperties["times"] = segments.map { seg in
                    seg.map { $0.timestamp.map { $0 as Any } ?? NSNull() }
                }
            }
            if hasElevation {
                coordinateProperties["elevation"] = segments.map { seg in
                    seg.map { $0.elevationMeters.map { $0 as Any } ?? NSNull() }
                }
            }
            if hasHeartRate {
                coordinateProperties["heartRates"] = segments.map { seg in
                    seg.map { $0.heartRate.map { $0 as Any } ?? NSNull() }
                }
            }
            if hasCadence {
                coordinateProperties["cadences"] = segments.map { seg in
                    seg.map { $0.cadence.map { $0 as Any } ?? NSNull() }
                }
            }
            if hasDistance {
                coordinateProperties["distances"] = segments.map { seg in
                    seg.map { $0.distanceMeters.map { $0 as Any } ?? NSNull() }
                }
            }
        }

        if !coordinateProperties.isEmpty {
            properties["coordinateProperties"] = coordinateProperties
        }

        return [
            "type": "Feature",
            "geometry": geometry,
            "properties": properties,
        ]
    }

    static func pointFeature(
        latitude: Double,
        longitude: Double,
        elevationMeters: Double? = nil,
        properties: [String: Any]
    ) -> [String: Any]? {
        let point = GeoTrackPoint(latitude: latitude, longitude: longitude, elevationMeters: elevationMeters)
        guard point.isValidCoordinate else { return nil }
        return [
            "type": "Feature",
            "geometry": [
                "type": "Point",
                "coordinates": point.geoJSONPosition,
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
