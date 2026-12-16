import Foundation

/// GPX 1.0/1.1 → GeoJSON FeatureCollection via Foundation `XMLParser`
/// following togeojson conventions (`<trk>` → LineString/MultiLineString with
/// `coordinateProperties` for `times`, `elevation`, `heartRates`, `cadences`;
/// `<rte>` → LineString; `<wpt>` → Point).
enum GPXAdapter: GeoFormatAdapter {
    static let format = FormatID.gpx

    static func adapt(_ text: String) throws(FormatAdapterFailure) -> Data {
        guard let data = text.data(using: .utf8), !data.isEmpty else {
            throw FormatAdapterFailure(reason: "Empty GPX file")
        }
        let delegate = ParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.parseFailed else {
            throw FormatAdapterFailure(reason: "Invalid GPX XML")
        }
        guard delegate.rootName == "gpx" else {
            throw FormatAdapterFailure(reason: "Not a GPX document")
        }
        return try GeoTrackGeoJSON.encodeFeatureCollection(delegate.features)
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        var rootName: String?
        var parseFailed = false
        var features: [[String: Any]] = []

        private enum Container {
            case track
            case route
            case waypoint
        }

        private var container: Container?
        private var currentName: String?
        private var currentDesc: String?
        private var currentType: String?
        private var trackSegments: [[GeoTrackPoint]] = []
        private var currentSegment: [GeoTrackPoint] = []
        private var inTrackSegment = false

        private struct ActivePoint {
            let lat: Double
            let lon: Double
            var ele: Double?
            var time: String?
            var hr: Double?
            var cad: Double?
        }

        private var activePoint: ActivePoint?
        private var inExtensions = false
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
            case "trk":
                container = .track
                currentName = nil
                currentDesc = nil
                currentType = nil
                trackSegments = []
            case "trkseg" where container == .track:
                inTrackSegment = true
                currentSegment = []
            case "trkpt" where container == .track && inTrackSegment:
                beginPoint(attributes: attributeDict)
            case "rte":
                container = .route
                currentName = nil
                currentDesc = nil
                currentType = nil
                currentSegment = []
            case "rtept" where container == .route:
                beginPoint(attributes: attributeDict)
            case "wpt":
                container = .waypoint
                currentName = nil
                currentDesc = nil
                currentType = nil
                beginPoint(attributes: attributeDict)
            case "extensions":
                inExtensions = true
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
            case "extensions":
                inExtensions = false
            case "ele" where activePoint != nil:
                if let ele = Double(value), ele.isFinite {
                    activePoint?.ele = ele
                }
            case "time" where activePoint != nil:
                if !value.isEmpty {
                    activePoint?.time = value
                }
            case "hr" where activePoint != nil && inExtensions:
                if let hr = Double(value), hr.isFinite {
                    activePoint?.hr = hr
                }
            case "cad" where activePoint != nil && inExtensions:
                if let cad = Double(value), cad.isFinite {
                    activePoint?.cad = cad
                }
            case "name" where container != nil:
                if activePoint == nil || container == .waypoint, !value.isEmpty {
                    currentName = value
                }
            case "desc" where container != nil:
                if activePoint == nil || container == .waypoint, !value.isEmpty {
                    currentDesc = value
                }
            case "type" where container != nil:
                if activePoint == nil || container == .waypoint, !value.isEmpty {
                    currentType = value
                }
            case "trkpt" where container == .track && inTrackSegment:
                if let point = finishPoint() {
                    currentSegment.append(point)
                }
            case "trkseg" where container == .track:
                if !currentSegment.isEmpty {
                    trackSegments.append(currentSegment)
                }
                currentSegment = []
                inTrackSegment = false
            case "trk" where container == .track:
                if let feature = GeoTrackGeoJSON.trackFeature(
                    segments: trackSegments,
                    properties: makeProperties()
                ) {
                    features.append(feature)
                }
                container = nil
                trackSegments = []
            case "rtept" where container == .route:
                if let point = finishPoint() {
                    currentSegment.append(point)
                }
            case "rte" where container == .route:
                if let feature = GeoTrackGeoJSON.trackFeature(
                    segments: [currentSegment],
                    properties: makeProperties()
                ) {
                    features.append(feature)
                }
                container = nil
                currentSegment = []
            case "wpt" where container == .waypoint:
                if let point = finishPoint(),
                   let feature = GeoTrackGeoJSON.pointFeature(
                       latitude: point.latitude,
                       longitude: point.longitude,
                       elevationMeters: point.elevationMeters,
                       properties: makeProperties()
                   ) {
                    features.append(feature)
                }
                container = nil
            default:
                break
            }

            textBuffer = ""
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            parseFailed = true
        }

        private func beginPoint(attributes: [String: String]) {
            guard let latStr = attributes["lat"], let lonStr = attributes["lon"],
                  let lat = Double(latStr), let lon = Double(lonStr),
                  lat.isFinite, lon.isFinite else {
                activePoint = nil
                return
            }
            activePoint = ActivePoint(lat: lat, lon: lon)
        }

        private func finishPoint() -> GeoTrackPoint? {
            defer { activePoint = nil }
            guard let activePoint else { return nil }
            return GeoTrackPoint(
                latitude: activePoint.lat,
                longitude: activePoint.lon,
                elevationMeters: activePoint.ele,
                timestamp: activePoint.time,
                heartRate: activePoint.hr,
                cadence: activePoint.cad
            )
        }

        private func makeProperties() -> [String: Any] {
            var properties: [String: Any] = [:]
            if let currentName {
                properties["name"] = currentName
            }
            if let currentDesc {
                properties["description"] = currentDesc
            }
            if let currentType {
                properties["type"] = currentType
            }
            return properties
        }
    }
}
