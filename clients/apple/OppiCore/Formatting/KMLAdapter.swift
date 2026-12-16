import Foundation

/// KML 2.2 → GeoJSON FeatureCollection via Foundation `XMLParser` following
/// togeojson conventions (`Point`, `LineString`, `Polygon`, `MultiGeometry`,
/// `gx:Track`, `gx:MultiTrack`, and `Style` line/polygon colours).
enum KMLAdapter: GeoFormatAdapter {
    static let format = FormatID.kml

    static func adapt(_ text: String) throws(FormatAdapterFailure) -> Data {
        guard let data = text.data(using: .utf8), !data.isEmpty else {
            throw FormatAdapterFailure(reason: "Empty KML file")
        }
        let delegate = ParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.parseFailed else {
            throw FormatAdapterFailure(reason: "Invalid KML XML")
        }
        guard delegate.rootName == "kml" else {
            throw FormatAdapterFailure(reason: "Not a KML document")
        }
        return try GeoTrackGeoJSON.encodeFeatureCollection(delegate.resolvedFeatures())
    }

    private struct StyleProps {
        var stroke: String?
        var strokeOpacity: Double?
        var strokeWidth: Double?
        var fill: String?
        var fillOpacity: Double?

        func apply(to properties: inout [String: Any]) {
            if let stroke { properties["stroke"] = stroke }
            if let strokeOpacity { properties["stroke-opacity"] = strokeOpacity }
            if let strokeWidth { properties["stroke-width"] = strokeWidth }
            if let fill { properties["fill"] = fill }
            if let fillOpacity { properties["fill-opacity"] = fillOpacity }
        }
    }

    private struct PendingFeature {
        var feature: [String: Any]
        var styleURL: String?
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        var rootName: String?
        var parseFailed = false

        private var stylesByID: [String: StyleProps] = [:]
        private var styleMapNormal: [String: String] = [:]
        private var pendingFeatures: [PendingFeature] = []

        // Style parsing state
        private var currentStyleID: String?
        private var currentStyle: StyleProps?
        private var inLineStyle = false
        private var inPolyStyle = false

        // StyleMap parsing state
        private var currentStyleMapID: String?
        private var currentPairKey: String?
        private var currentPairStyleURL: String?

        // Placemark parsing state
        private var inPlacemark = false
        private var placemarkName: String?
        private var placemarkDesc: String?
        private var placemarkStyleURL: String?
        private var placemarkInlineStyle: StyleProps?
        private var placemarkGeometries: [ParsedGeometry] = []

        // Geometry parsing state
        private enum GeometryMode {
            case point
            case lineString
            case polygonOuter
            case polygonInner
        }

        private enum ParsedGeometry {
            case point(GeoTrackPoint)
            case line([GeoTrackPoint])
            case multiTrack([[GeoTrackPoint]])
            case polygon([[[Double]]])
        }

        private var geometryMode: GeometryMode?
        private var polygonRings: [[[Double]]] = []
        private var inPolygon = false

        // gx:Track / gx:MultiTrack state
        private var inMultiTrack = false
        private var multiTrackSegments: [[GeoTrackPoint]] = []
        private var inTrack = false
        private var trackWhens: [String] = []
        private var trackCoords: [(lat: Double, lon: Double, ele: Double?)] = []
        private var currentArrayName: String?
        private var trackArrays: [String: [Double?]] = [:]

        private var textBuffer = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let name = GeoTrackGeoJSON.localXMLName(elementName)
            if rootName == nil {
                rootName = name
            }
            textBuffer = ""

            switch name {
            case "style":
                currentStyleID = attributeDict["id"]
                currentStyle = StyleProps()
            case "linestyle" where currentStyle != nil:
                inLineStyle = true
            case "polystyle" where currentStyle != nil:
                inPolyStyle = true
            case "stylemap":
                currentStyleMapID = attributeDict["id"]
            case "pair" where currentStyleMapID != nil:
                currentPairKey = nil
                currentPairStyleURL = nil
            case "placemark":
                inPlacemark = true
                placemarkName = nil
                placemarkDesc = nil
                placemarkStyleURL = nil
                placemarkInlineStyle = nil
                placemarkGeometries = []
            case "point" where inPlacemark:
                geometryMode = .point
            case "linestring" where inPlacemark:
                geometryMode = .lineString
            case "polygon" where inPlacemark:
                inPolygon = true
                polygonRings = []
            case "outerboundaryis" where inPolygon:
                geometryMode = .polygonOuter
            case "innerboundaryis" where inPolygon:
                geometryMode = .polygonInner
            case "multitrack" where inPlacemark:
                inMultiTrack = true
                multiTrackSegments = []
            case "track" where inPlacemark:
                inTrack = true
                trackWhens = []
                trackCoords = []
                trackArrays = [:]
            case "simplearraydata" where inTrack:
                currentArrayName = attributeDict["name"]?.lowercased()
                if let key = currentArrayName, trackArrays[key] == nil {
                    trackArrays[key] = []
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            textBuffer.append(string)
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let name = GeoTrackGeoJSON.localXMLName(elementName)
            let value = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)

            switch name {
            case "color" where inLineStyle:
                if let (hex, opacity) = parseKMLColor(value) {
                    currentStyle?.stroke = hex
                    currentStyle?.strokeOpacity = opacity
                }
            case "width" where inLineStyle:
                if let width = Double(value), width.isFinite {
                    currentStyle?.strokeWidth = width
                }
            case "color" where inPolyStyle:
                if let (hex, opacity) = parseKMLColor(value) {
                    currentStyle?.fill = hex
                    currentStyle?.fillOpacity = opacity
                }
            case "linestyle":
                inLineStyle = false
            case "polystyle":
                inPolyStyle = false
            case "style":
                if let style = currentStyle {
                    if let id = currentStyleID, !id.isEmpty {
                        stylesByID[id] = style
                    } else if inPlacemark {
                        placemarkInlineStyle = style
                    }
                }
                currentStyle = nil
                currentStyleID = nil
            case "key" where currentStyleMapID != nil:
                currentPairKey = value
            case "styleurl":
                if currentStyleMapID != nil {
                    currentPairStyleURL = value
                } else if inPlacemark {
                    placemarkStyleURL = value
                }
            case "pair" where currentStyleMapID != nil:
                if currentPairKey == "normal", let id = currentStyleMapID, let target = currentPairStyleURL {
                    styleMapNormal[id] = target
                }
                currentPairKey = nil
                currentPairStyleURL = nil
            case "stylemap":
                currentStyleMapID = nil
            case "name" where inPlacemark:
                if placemarkName == nil, !value.isEmpty {
                    placemarkName = value
                }
            case "description" where inPlacemark:
                if placemarkDesc == nil, !value.isEmpty {
                    placemarkDesc = value
                }
            case "coordinates" where inPlacemark:
                let points = parseCoordinateTuples(value)
                switch geometryMode {
                case .point:
                    if let first = points.first {
                        placemarkGeometries.append(.point(first))
                    }
                case .lineString:
                    if !points.isEmpty {
                        placemarkGeometries.append(.line(points))
                    }
                case .polygonOuter:
                    if !points.isEmpty {
                        polygonRings.insert(points.map(\.geoJSONPosition), at: 0)
                    }
                case .polygonInner:
                    if !points.isEmpty {
                        polygonRings.append(points.map(\.geoJSONPosition))
                    }
                case nil:
                    break
                }
            case "point", "linestring", "outerboundaryis", "innerboundaryis":
                geometryMode = nil
            case "polygon" where inPolygon:
                if !polygonRings.isEmpty {
                    placemarkGeometries.append(.polygon(polygonRings))
                }
                polygonRings = []
                inPolygon = false
            case "when" where inTrack:
                trackWhens.append(value)
            case "coord" where inTrack:
                if let coord = parseGxCoord(value) {
                    trackCoords.append(coord)
                }
            case "value" where inTrack && currentArrayName != nil:
                if let key = currentArrayName {
                    trackArrays[key, default: []].append(Double(value))
                }
            case "simplearraydata":
                currentArrayName = nil
            case "track" where inTrack:
                let segment = buildTrackSegment()
                if !segment.isEmpty {
                    if inMultiTrack {
                        multiTrackSegments.append(segment)
                    } else {
                        placemarkGeometries.append(.line(segment))
                    }
                }
                inTrack = false
                trackWhens = []
                trackCoords = []
                trackArrays = [:]
            case "multitrack" where inMultiTrack:
                if !multiTrackSegments.isEmpty {
                    placemarkGeometries.append(.multiTrack(multiTrackSegments))
                }
                multiTrackSegments = []
                inMultiTrack = false
            case "placemark" where inPlacemark:
                emitPlacemark()
                inPlacemark = false
            default:
                break
            }

            textBuffer = ""
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            parseFailed = true
        }

        func resolvedFeatures() -> [[String: Any]] {
            pendingFeatures.map { pending in
                var feature = pending.feature
                if let ref = pending.styleURL, let style = resolveStyle(ref) {
                    var properties = feature["properties"] as? [String: Any] ?? [:]
                    style.apply(to: &properties)
                    feature["properties"] = properties
                }
                return feature
            }
        }

        private func resolveStyle(_ styleURL: String) -> StyleProps? {
            let trimmed = styleURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
            if let direct = stylesByID[id] {
                return direct
            }
            if let mapped = styleMapNormal[id] {
                let targetID = mapped.hasPrefix("#") ? String(mapped.dropFirst()) : mapped
                return stylesByID[targetID]
            }
            return nil
        }

        private func buildTrackSegment() -> [GeoTrackPoint] {
            let hrValues = trackArrays["heartrate"] ?? trackArrays["hr"] ?? trackArrays["heart_rate"]
            let cadValues = trackArrays["cadence"] ?? trackArrays["cad"]
            var points: [GeoTrackPoint] = []
            points.reserveCapacity(trackCoords.count)
            for (index, coord) in trackCoords.enumerated() {
                let time = index < trackWhens.count && !trackWhens[index].isEmpty ? trackWhens[index] : nil
                let hr = hrValues.flatMap { index < $0.count ? $0[index] : nil }
                let cad = cadValues.flatMap { index < $0.count ? $0[index] : nil }
                points.append(GeoTrackPoint(
                    latitude: coord.lat,
                    longitude: coord.lon,
                    elevationMeters: coord.ele,
                    timestamp: time,
                    heartRate: hr,
                    cadence: cad
                ))
            }
            return points
        }

        private func emitPlacemark() {
            var baseProperties: [String: Any] = [:]
            if let placemarkName { baseProperties["name"] = placemarkName }
            if let placemarkDesc { baseProperties["description"] = placemarkDesc }
            placemarkInlineStyle?.apply(to: &baseProperties)

            for geometry in placemarkGeometries {
                let feature: [String: Any]?
                switch geometry {
                case .point(let point):
                    feature = GeoTrackGeoJSON.pointFeature(
                        latitude: point.latitude,
                        longitude: point.longitude,
                        elevationMeters: point.elevationMeters,
                        properties: baseProperties
                    )
                case .line(let points):
                    feature = GeoTrackGeoJSON.trackFeature(
                        segments: [points],
                        properties: baseProperties
                    )
                case .multiTrack(let segments):
                    feature = GeoTrackGeoJSON.trackFeature(
                        segments: segments,
                        properties: baseProperties
                    )
                case .polygon(let rings):
                    feature = GeoTrackGeoJSON.polygonFeature(
                        rings: rings,
                        properties: baseProperties
                    )
                }
                if let feature {
                    pendingFeatures.append(PendingFeature(
                        feature: feature,
                        styleURL: placemarkInlineStyle == nil ? placemarkStyleURL : nil
                    ))
                }
            }
        }

        /// Parses KML `<coordinates>`: whitespace-separated `lon,lat[,alt]` tuples.
        private func parseCoordinateTuples(_ text: String) -> [GeoTrackPoint] {
            var points: [GeoTrackPoint] = []
            for token in text.split(whereSeparator: \.isWhitespace) {
                let parts = token.split(separator: ",", omittingEmptySubsequences: false)
                guard parts.count >= 2,
                      let lon = Double(parts[0]),
                      let lat = Double(parts[1]),
                      lat.isFinite, lon.isFinite else {
                    continue
                }
                let ele = parts.count >= 3 ? Double(parts[2]).flatMap { $0.isFinite ? $0 : nil } : nil
                let point = GeoTrackPoint(latitude: lat, longitude: lon, elevationMeters: ele)
                if point.isValidCoordinate {
                    points.append(point)
                }
            }
            return points
        }

        /// Parses `<gx:coord>`: whitespace-separated `lon lat [alt]`.
        private func parseGxCoord(_ text: String) -> (lat: Double, lon: Double, ele: Double?)? {
            let parts = text.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2,
                  let lon = Double(parts[0]),
                  let lat = Double(parts[1]),
                  lat.isFinite, lon.isFinite else {
                return nil
            }
            let ele = parts.count >= 3 ? Double(parts[2]).flatMap { $0.isFinite ? $0 : nil } : nil
            return (lat: lat, lon: lon, ele: ele)
        }

        /// KML colour is `aabbggrr` (8 hex digits) → `#rrggbb` + opacity 0...1.
        private func parseKMLColor(_ raw: String) -> (String, Double)? {
            let hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard hex.count == 8, let value = UInt32(hex, radix: 16) else { return nil }
            let alpha = Double((value >> 24) & 0xFF) / 255.0
            let blue = (value >> 16) & 0xFF
            let green = (value >> 8) & 0xFF
            let red = value & 0xFF
            return (String(format: "#%02x%02x%02x", red, green, blue), (alpha * 1000).rounded() / 1000)
        }
    }
}
