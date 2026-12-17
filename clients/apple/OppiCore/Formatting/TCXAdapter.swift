import Foundation

/// TCX (Garmin Training Center XML) → GeoJSON FeatureCollection via Foundation
/// `XMLParser` following togeojson conventions (`<Activity>` / `<Course>` tracks
/// → LineString/MultiLineString with `coordinateProperties` for `times`,
/// `elevation`, `heartRates`, `cadences`, `distances`, `powers`, `speeds` and
/// each point's `lap`; `<CoursePoint>` → Point). An activity's `<Lap>` totals
/// ride in `properties.laps`; an activity with no positions (a treadmill run)
/// becomes a feature without geometry.
enum TCXAdapter: GeoFormatAdapter {
    static let format = FormatID.tcx

    static func adapt(_ text: String) throws(FormatAdapterFailure) -> Data {
        guard let data = text.data(using: .utf8), !data.isEmpty else {
            throw FormatAdapterFailure(reason: "Empty TCX file")
        }
        let delegate = ParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.parseFailed else {
            throw FormatAdapterFailure(reason: "Invalid TCX XML")
        }
        guard delegate.rootName == "trainingcenterdatabase" else {
            throw FormatAdapterFailure(reason: "Not a TCX document")
        }
        return try GeoTrackGeoJSON.encodeFeatureCollection(delegate.features)
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        var rootName: String?
        var parseFailed = false
        var features: [[String: Any]] = []

        private enum Container {
            case activity
            case course
        }

        private var container: Container?
        private var currentSport: String?
        private var currentName: String?
        private var currentNotes: String?
        private var segments: [[GeoTrackPoint]] = []
        private var currentSegment: [GeoTrackPoint] = []
        private var inTrack = false

        // Trackpoint state
        private var inTrackpoint = false
        private var inPosition = false
        private var inHeartRate = false
        private var pointDistance: Double?
        private var pointPower: Double?
        private var pointSpeed: Double?
        private var pointLat: Double?
        private var pointLon: Double?
        private var pointEle: Double?
        private var pointTime: String?
        private var pointHR: Double?
        private var pointCadence: Double?

        // CoursePoint state
        private var inCoursePoint = false
        private var coursePointName: String?
        private var coursePointType: String?
        private var coursePointLat: Double?
        private var coursePointLon: Double?

        // Lap state: the activity's laps, numbered from 1.
        private var laps: [[String: Any]] = []
        private var inLap = false
        private var inLapHeartRate = false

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
            case "activity":
                container = .activity
                currentSport = attributeDict["Sport"] ?? attributeDict["sport"]
                currentName = nil
                currentNotes = nil
                segments = []
                laps = []
            case "lap" where container == .activity:
                var lap: [String: Any] = [:]
                if let start = attributeDict["StartTime"], !start.isEmpty { lap["startTime"] = start }
                inLap = true
                laps.append(lap)
            case "averageheartratebpm" where inLap && !inTrackpoint:
                inLapHeartRate = true
            case "course":
                container = .course
                currentSport = nil
                currentName = nil
                currentNotes = nil
                segments = []
            case "track" where container != nil:
                inTrack = true
                currentSegment = []
            case "trackpoint" where inTrack:
                inTrackpoint = true
                pointLat = nil
                pointLon = nil
                pointEle = nil
                pointTime = nil
                pointHR = nil
                pointCadence = nil
                pointDistance = nil
                pointPower = nil
                pointSpeed = nil
            case "coursepoint" where container == .course:
                inCoursePoint = true
                coursePointName = nil
                coursePointType = nil
                coursePointLat = nil
                coursePointLon = nil
            case "position" where inTrackpoint || inCoursePoint:
                inPosition = true
            case "heartratebpm" where inTrackpoint:
                inHeartRate = true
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
            case "latitudedegrees" where inPosition:
                if let lat = Double(value), lat.isFinite {
                    if inTrackpoint { pointLat = lat } else if inCoursePoint { coursePointLat = lat }
                }
            case "longitudedegrees" where inPosition:
                if let lon = Double(value), lon.isFinite {
                    if inTrackpoint { pointLon = lon } else if inCoursePoint { coursePointLon = lon }
                }
            case "position":
                inPosition = false
            case "altitudemeters" where inTrackpoint:
                if let ele = Double(value), ele.isFinite {
                    pointEle = ele
                }
            case "time" where inTrackpoint:
                if !value.isEmpty {
                    pointTime = value
                }
            case "value" where inHeartRate:
                if let hr = Double(value), hr.isFinite {
                    pointHR = hr
                }
            case "value" where inLapHeartRate:
                if let hr = Double(value), hr.isFinite, hr > 0 { setLap("averageHeartRate", hr) }
            case "heartratebpm":
                inHeartRate = false
            case "averageheartratebpm":
                inLapHeartRate = false
            case "cadence" where inTrackpoint, "runcadence" where inTrackpoint:
                if let cad = Double(value), cad.isFinite {
                    pointCadence = cad
                }
            case "distancemeters" where inTrackpoint:
                if let distance = Double(value), distance.isFinite, distance >= 0 { pointDistance = distance }
            case "watts" where inTrackpoint:
                if let watts = Double(value), watts.isFinite, watts >= 0 { pointPower = watts }
            case "speed" where inTrackpoint:
                if let speed = Double(value), speed.isFinite, speed >= 0 { pointSpeed = speed }
            case "totaltimeseconds" where inLap:
                if let seconds = Double(value), seconds.isFinite, seconds >= 0 { setLap("timerSeconds", seconds) }
            case "distancemeters" where inLap:
                if let meters = Double(value), meters.isFinite, meters >= 0 { setLap("distanceMeters", meters) }
            case "lap" where inLap:
                inLap = false
            case "trackpoint" where inTrackpoint:
                let point = GeoTrackPoint(
                    latitude: pointLat,
                    longitude: pointLon,
                    elevationMeters: pointEle,
                    timestamp: pointTime,
                    heartRate: pointHR,
                    cadence: pointCadence,
                    distanceMeters: pointDistance,
                    power: pointPower,
                    speedMetersPerSecond: pointSpeed,
                    lap: container == .activity && !laps.isEmpty ? laps.count : nil
                )
                // A point with no position still carries an indoor activity's values.
                if point.isValidCoordinate || (pointLat == nil && pointLon == nil) {
                    currentSegment.append(point)
                }
                inTrackpoint = false
            case "track" where inTrack:
                if !currentSegment.isEmpty {
                    segments.append(currentSegment)
                }
                currentSegment = []
                inTrack = false
            case "name" where inCoursePoint:
                if !value.isEmpty { coursePointName = value }
            case "pointtype" where inCoursePoint:
                if !value.isEmpty { coursePointType = value }
            case "coursepoint" where inCoursePoint:
                if let lat = coursePointLat, let lon = coursePointLon {
                    var props: [String: Any] = [:]
                    if let coursePointName { props["name"] = coursePointName }
                    if let coursePointType { props["description"] = coursePointType }
                    if let feature = GeoTrackGeoJSON.pointFeature(GeoTrackPoint(latitude: lat, longitude: lon), properties: props) {
                        features.append(feature)
                    }
                }
                inCoursePoint = false
            case "name" where container == .course && !inCoursePoint:
                if !value.isEmpty { currentName = value }
            case "notes" where container != nil && !inTrackpoint && !inCoursePoint:
                if !value.isEmpty { currentNotes = value }
            case "id" where container == .activity && !inTrackpoint:
                if currentName == nil, !value.isEmpty { currentName = value }
            case "activity" where container == .activity, "course" where container == .course:
                var props: [String: Any] = [:]
                if let currentSport, !currentSport.isEmpty { props["sport"] = currentSport }
                if let title = currentNotes ?? currentName ?? currentSport {
                    props["name"] = title
                }
                if let currentNotes, currentNotes != props["name"] as? String {
                    props["description"] = currentNotes
                }
                if container == .activity, !laps.isEmpty { props["laps"] = laps }
                if let feature = GeoTrackGeoJSON.trackFeature(segments: segments, properties: props) {
                    features.append(feature)
                } else if container == .activity,
                          let feature = GeoTrackGeoJSON.unlocatedFeature(samples: segments.flatMap { $0 }, properties: props) {
                    features.append(feature)
                }
                container = nil
                segments = []
                laps = []
            default:
                break
            }

            textBuffer = ""
        }

        /// Sets `key` on the lap being read (the last one).
        private func setLap(_ key: String, _ value: Double) {
            guard inLap, !laps.isEmpty else { return }
            laps[laps.count - 1][key] = value
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            parseFailed = true
        }
    }
}
