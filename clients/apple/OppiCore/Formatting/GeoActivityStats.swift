import Foundation

/// Activity summary computed from any GeoJSON document whose tracks carry
/// per-vertex timestamps (`properties.coordinateProperties.times`).
///
/// Works uniformly across GPX, KML, TCX, FIT, and timestamped GeoJSON because
/// every geo adapter emits the same GeoJSON family model. All internal values
/// stay metric. Foundation picks the display units for the locale: distance in
/// the unit its road-distance formatting uses (miles for en_US and en_GB, km for
/// de_DE), pace and splits per that unit, and climb in the unit its general
/// length formatting uses.
struct GeoActivityStats: Equatable, Sendable {
    struct TrackSample: Equatable, Sendable {
        let latitude: Double
        let longitude: Double
        let elevationMeters: Double?
        let timestamp: Date?
    }

    /// One step between two consecutive samples of a segment, as it counts
    /// toward the totals: a step judged stationary adds no distance or time.
    struct Step: Equatable, Sendable {
        let distanceMeters: Double
        let movingSeconds: TimeInterval
        let climbMeters: Double
    }

    struct Split: Equatable, Sendable {
        let number: Int
        let distanceMeters: Double
        let movingTimeSeconds: TimeInterval
        let elevationGainMeters: Double?
        let isPartial: Bool

        /// Pace in seconds per unit of `unit` (`UnitLength.miles` or `.kilometers`).
        func paceSeconds(per unit: UnitLength) -> Double? {
            let units = Measurement(value: distanceMeters, unit: UnitLength.meters).converted(to: unit).value
            guard units > 0, movingTimeSeconds > 0 else { return nil }
            return movingTimeSeconds / units
        }
    }

    struct FormattedSplit: Equatable, Sendable {
        let number: Int
        let label: String
        let pace: String
        let climb: String?
        /// What VoiceOver reads for the row: long unit names, no symbols.
        let spoken: String
        let paceSecondsPerUnit: Double?
        let isPartial: Bool
    }

    struct Formatted: Equatable, Sendable {
        /// The headline values read aloud: long unit names, no symbols.
        struct Spoken: Equatable, Sendable {
            let distance: String
            let movingTime: String
            let averagePace: String
            let totalClimb: String?
            let averageHeartRate: String?
        }

        let distance: String
        let movingTime: String
        let averagePace: String
        let totalClimb: String?
        let averageHeartRate: String?
        let unitSymbol: String
        let splits: [FormattedSplit]
        let spoken: Spoken

        /// Compact single-line summary for inline map cards.
        var inlineSummary: String {
            var parts = [distance, movingTime, averagePace]
            if let totalClimb {
                parts.append("↑ \(totalClimb)")
            }
            return parts.joined(separator: " · ")
        }

        /// `inlineSummary` as VoiceOver reads it.
        var spokenInlineSummary: String {
            var parts = [spoken.distance, spoken.movingTime, spoken.averagePace]
            if let climb = spoken.totalClimb {
                parts.append(String(localized: "climb \(climb)"))
            }
            return parts.joined(separator: ", ")
        }
    }

    let distanceMeters: Double
    let movingTimeSeconds: TimeInterval
    let elapsedTimeSeconds: TimeInterval
    let totalClimbMeters: Double?
    let averageHeartRate: Double?
    /// Per segment, the steps between its samples.
    let steps: [[Step]]

    /// Speed (m/s) over the trailing window at or above which a step is moving.
    /// Standing GPS drift wanders well under this; a slow walk is ~1.2 m/s.
    private static let movingSpeedThresholdMPS = 0.5
    /// Seconds of track behind a step that judge whether it moves: net
    /// displacement over the window, so drift that jitters in place reads as
    /// stopped. A turnaround loses a couple of seconds.
    private static let movingWindowSeconds: TimeInterval = 10
    /// Half-width (m along the track) of the centred mean that smooths
    /// elevation before climb is summed.
    private static let elevationSmoothingHalfWindowMeters = 15.0
    /// A smoothed rise must clear this many metres above the lowest point since
    /// the last counted climb before it counts.
    private static let climbThresholdMeters = 2.5
    /// A trailing remainder shorter than 5% of one unit is folded into the last
    /// split rather than shown as its own row.
    private static let minPartialSplitFraction = 0.05
    /// Half the 0.01-unit step a split distance shows with.
    private static let wholeSplitRoundingFraction = 0.005
    /// One micrometre of slack so a track that ends exactly on a split does not
    /// leave a zero-length trailing partial from floating-point rounding.
    private static let splitDistanceTolerance = 1e-6

    /// Computes activity stats from GeoJSON bytes, or returns nil when no track
    /// has usable timestamps and positive distance.
    static func compute(from geoJSONData: Data) -> Self? {
        guard let root = try? JSONSerialization.jsonObject(with: geoJSONData) else { return nil }
        return compute(geoJSONObject: root)
    }

    /// Computes activity stats from an already parsed GeoJSON object. Only
    /// features with `coordinateProperties.times` are read.
    static func compute(geoJSONObject root: Any) -> Self? {
        var extractor = Extractor()
        extractor.visit(root)
        guard !extractor.segments.isEmpty else { return nil }
        return compute(segments: extractor.segments, heartRates: extractor.heartRates)
    }

    /// Computes activity stats directly from track segments and optional HR samples.
    static func compute(segments: [[TrackSample]], heartRates: [Double] = []) -> Self? {
        var firstTime: Date?
        var lastTime: Date?
        var timedPairCount = 0
        var hasElevation = false
        var allSteps: [[Step]] = []

        for segment in segments where segment.count >= 2 {
            if segment.lazy.filter({ $0.elevationMeters != nil }).prefix(2).count == 2 {
                hasElevation = true
            }
            for index in 1 ..< segment.count {
                guard let t0 = segment[index - 1].timestamp, let t1 = segment[index].timestamp else { continue }
                firstTime = min(firstTime ?? t0, t0)
                lastTime = max(lastTime ?? t1, t1)
                if t1 > t0 { timedPairCount += 1 }
            }
            allSteps.append(steps(of: segment))
        }

        let flatSteps = allSteps.joined()
        let totalDistance = flatSteps.reduce(0) { $0 + $1.distanceMeters }
        let movingTime = flatSteps.reduce(0) { $0 + $1.movingSeconds }
        let totalClimb = flatSteps.reduce(0) { $0 + $1.climbMeters }

        guard timedPairCount > 0,
              let start = firstTime,
              let end = lastTime,
              totalDistance > 0 else {
            return nil
        }

        let elapsed = max(0, end.timeIntervalSince(start))
        let effectiveMoving = movingTime > 0 ? movingTime : elapsed
        guard effectiveMoving > 0 else { return nil }

        let validHR = heartRates.filter { $0.isFinite && $0 > 0 }
        let avgHR = validHR.isEmpty ? nil : validHR.reduce(0, +) / Double(validHR.count)

        return Self(
            distanceMeters: totalDistance,
            movingTimeSeconds: effectiveMoving,
            elapsedTimeSeconds: elapsed,
            totalClimbMeters: hasElevation ? totalClimb : nil,
            averageHeartRate: avgHR,
            steps: allSteps
        )
    }

    /// Distance unit Foundation's road-distance formatting picks for `locale`:
    /// miles or kilometres. Pace and splits use the same unit.
    static func distanceUnit(for locale: Locale) -> UnitLength {
        let road = unitText(Measurement(value: 10, unit: UnitLength.kilometers), usage: .road, locale: locale)
        let miles = unitText(Measurement(value: 10, unit: UnitLength.miles), usage: .asProvided, locale: locale)
        return road == miles ? .miles : .kilometers
    }

    /// Climb unit Foundation's general length formatting picks for `locale`:
    /// feet or metres.
    static func climbUnit(for locale: Locale) -> UnitLength {
        let general = unitText(Measurement(value: 100, unit: UnitLength.meters), usage: .general, locale: locale)
        let feet = unitText(Measurement(value: 100, unit: UnitLength.feet), usage: .asProvided, locale: locale)
        return general == feet ? .feet : .meters
    }

    /// The unit part of `measurement` formatted for `locale` with `usage`.
    private static func unitText(
        _ measurement: Measurement<UnitLength>,
        usage: MeasurementFormatUnitUsage<UnitLength>,
        locale: Locale
    ) -> String {
        let attributed = measurement.formatted(.measurement(width: .abbreviated, usage: usage).locale(locale).attributed)
        return attributed.runs
            .filter { $0.measurement == .unit }
            .map { String(attributed[$0.range].characters) }
            .joined()
    }

    /// Average pace in seconds per unit of `locale`'s distance unit.
    func averagePaceSeconds(for locale: Locale = .current) -> Double? {
        let unit = Self.distanceUnit(for: locale)
        let units = Measurement(value: distanceMeters, unit: UnitLength.meters).converted(to: unit).value
        guard units > 0, movingTimeSeconds > 0 else { return nil }
        return movingTimeSeconds / units
    }

    /// Splits per unit of `locale`'s distance unit, interpolated across steps.
    /// They add up to the totals: a remainder under 5% of a unit joins the last
    /// split.
    func splits(for locale: Locale = .current) -> [Split] {
        let unit = Self.distanceUnit(for: locale)
        let splitLength = Measurement(value: 1, unit: unit).converted(to: .meters).value
        guard splitLength > 0, distanceMeters > 0 else { return [] }

        let trackHasElevation = totalClimbMeters != nil
        var result: [Split] = []
        var splitIndex = 1
        var accumDist = 0.0
        var accumMovingTime: TimeInterval = 0
        var accumClimb = 0.0

        for step in steps.joined() {
            var segDist = step.distanceMeters
            var segTime = step.movingSeconds
            var segClimb = step.climbMeters

            guard segDist > 0 else {
                accumMovingTime += segTime
                accumClimb += segClimb
                continue
            }

            while accumDist + segDist >= splitLength - Self.splitDistanceTolerance {
                let needed = splitLength - accumDist
                let fraction = max(0, min(1, needed / segDist))
                let usedTime = segTime * fraction
                let usedClimb = segClimb * fraction

                result.append(Split(
                    number: splitIndex,
                    distanceMeters: splitLength,
                    movingTimeSeconds: accumMovingTime + usedTime,
                    elevationGainMeters: trackHasElevation ? (accumClimb + usedClimb) : nil,
                    isPartial: false
                ))
                splitIndex += 1
                accumDist = 0
                accumMovingTime = 0
                accumClimb = 0
                segDist = max(0, segDist - needed)
                segTime = max(0, segTime - usedTime)
                segClimb = max(0, segClimb - usedClimb)
            }

            accumDist += segDist
            accumMovingTime += segTime
            accumClimb += segClimb
        }

        guard accumDist > 0 else { return result }
        if accumDist < splitLength * Self.minPartialSplitFraction, let last = result.popLast() {
            result.append(Split(
                number: last.number,
                distanceMeters: last.distanceMeters + accumDist,
                movingTimeSeconds: last.movingTimeSeconds + accumMovingTime,
                elevationGainMeters: last.elevationGainMeters.map { $0 + accumClimb },
                isPartial: false
            ))
        } else {
            // A remainder that reads as one whole unit at two decimals (0.995 mi
            // and up) is the last full split, numbered, not a "1.00 mi" partial:
            // a recorded loop ends a few metres short of its round distance.
            result.append(Split(
                number: splitIndex,
                distanceMeters: accumDist,
                movingTimeSeconds: accumMovingTime,
                elevationGainMeters: trackHasElevation ? accumClimb : nil,
                isPartial: accumDist < splitLength * (1 - Self.wholeSplitRoundingFraction)
            ))
        }
        return result
    }

    /// Formats all metrics and splits according to `locale`.
    func formatted(locale: Locale = .current) -> Formatted {
        let distUnit = Self.distanceUnit(for: locale)
        let elevUnit = Self.climbUnit(for: locale)

        func distance(_ meters: Double, width: Measurement<UnitLength>.FormatStyle.UnitWidth) -> String {
            Measurement(value: meters, unit: UnitLength.meters).converted(to: distUnit).formatted(.measurement(
                width: width,
                usage: .asProvided,
                numberFormatStyle: .number.precision(.fractionLength(2))
            ).locale(locale))
        }
        func climb(_ meters: Double, width: Measurement<UnitLength>.FormatStyle.UnitWidth) -> String {
            Measurement(value: meters, unit: UnitLength.meters).converted(to: elevUnit).formatted(.measurement(
                width: width,
                usage: .asProvided,
                numberFormatStyle: .number.precision(.fractionLength(0))
            ).locale(locale))
        }

        // `.short` answers the bare symbol (`mi`, `km`) for pace.
        let unitFormatter = MeasurementFormatter()
        unitFormatter.locale = locale
        unitFormatter.unitOptions = .providedUnit
        unitFormatter.unitStyle = .short
        let unitSymbol = unitFormatter.string(from: distUnit)

        func pace(_ seconds: Double?) -> (text: String, spoken: String) {
            guard let seconds else { return ("—", String(localized: "No pace")) }
            let text = "\(Self.formatDuration(seconds, locale: locale))/\(unitSymbol)"
            let spokenDuration = Self.spokenDuration(seconds, locale: locale)
            let spoken = distUnit == .miles
                ? String(localized: "\(spokenDuration) per mile")
                : String(localized: "\(spokenDuration) per kilometer")
            return (text, spoken)
        }

        let averagePace = pace(averagePaceSeconds(for: locale))
        let heartRate = averageHeartRate.map { Int($0.rounded()) }

        let formattedSplits = splits(for: locale).map { split -> FormattedSplit in
            let label = split.isPartial ? distance(split.distanceMeters, width: .abbreviated) : "\(split.number)"
            let paceSec = split.paceSeconds(per: distUnit)
            let splitPace = pace(paceSec)
            let spokenLabel = split.isPartial ? distance(split.distanceMeters, width: .wide) : "\(split.number)"
            var spoken = String(localized: "Split \(spokenLabel): \(splitPace.spoken)")
            if let gain = split.elevationGainMeters {
                spoken += ", " + String(localized: "climb \(climb(gain, width: .wide))")
            }
            return FormattedSplit(
                number: split.number,
                label: label,
                pace: splitPace.text,
                climb: split.elevationGainMeters.map { "+\(climb($0, width: .abbreviated))" },
                spoken: spoken,
                paceSecondsPerUnit: paceSec,
                isPartial: split.isPartial
            )
        }

        return Formatted(
            distance: distance(distanceMeters, width: .abbreviated),
            movingTime: Self.formatDuration(movingTimeSeconds, locale: locale),
            averagePace: averagePace.text,
            totalClimb: totalClimbMeters.map { climb($0, width: .abbreviated) },
            averageHeartRate: heartRate.map { String(localized: "\($0) bpm") },
            unitSymbol: unitSymbol,
            splits: formattedSplits,
            spoken: Formatted.Spoken(
                distance: distance(distanceMeters, width: .wide),
                movingTime: Self.spokenDuration(movingTimeSeconds, locale: locale),
                averagePace: averagePace.spoken,
                totalClimb: totalClimbMeters.map { climb($0, width: .wide) },
                averageHeartRate: heartRate.map { String(localized: "\($0) beats per minute") }
            )
        )
    }

    // MARK: - Formatting helpers

    /// `42:30` or `1:32:30` in `locale`'s digits.
    static func formatDuration(_ seconds: TimeInterval, locale: Locale) -> String {
        let total = max(0, Int(seconds.rounded()))
        let pattern: Duration.TimeFormatStyle.Pattern = total >= 3600 ? .hourMinuteSecond : .minuteSecond
        return Duration.seconds(total).formatted(.time(pattern: pattern).locale(locale))
    }

    /// `42 minutes, 30 seconds` in `locale`'s words.
    static func spokenDuration(_ seconds: TimeInterval, locale: Locale) -> String {
        let total = max(0, Int(seconds.rounded()))
        return Duration.seconds(total).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(locale))
    }

    // MARK: - Geometry & Motion helpers

    /// The steps of one segment: distance and time count only while moving;
    /// climb comes from the smoothed profile.
    private static func steps(of segment: [TrackSample]) -> [Step] {
        var cumulative = [Double](repeating: 0, count: segment.count)
        var stepDistances = [Double](repeating: 0, count: segment.count)
        for index in 1 ..< segment.count {
            stepDistances[index] = distance(segment[index - 1], segment[index])
            cumulative[index] = cumulative[index - 1] + stepDistances[index]
        }
        let climbs = climbSteps(segment, cumulativeMeters: cumulative)

        var result: [Step] = []
        result.reserveCapacity(segment.count - 1)
        for index in 1 ..< segment.count {
            var moving = true
            var dt: TimeInterval = 0
            if let t0 = segment[index - 1].timestamp, let t1 = segment[index].timestamp {
                dt = t1.timeIntervalSince(t0)
                if dt > 0 {
                    moving = isMoving(segment, endingAt: index, at: t1)
                }
            }
            result.append(Step(
                distanceMeters: moving ? stepDistances[index] : 0,
                movingSeconds: moving ? max(0, dt) : 0,
                climbMeters: climbs[index]
            ))
        }
        return result
    }

    /// Whether the track moves at the step ending at `index`: net displacement
    /// over the trailing `movingWindowSeconds` (or the one step, when it is
    /// longer) at `movingSpeedThresholdMPS` or more.
    private static func isMoving(_ segment: [TrackSample], endingAt index: Int, at time: Date) -> Bool {
        var start = index - 1
        var startTime = segment[start].timestamp ?? time
        while start > 0, time.timeIntervalSince(startTime) < movingWindowSeconds {
            start -= 1
            if let earlier = segment[start].timestamp { startTime = earlier }
        }
        let span = time.timeIntervalSince(startTime)
        guard span > 0 else { return true }
        return distance(segment[start], segment[index]) / span >= movingSpeedThresholdMPS
    }

    /// Elevation gain credited to each sample of `segment` (index 0 is always
    /// zero). Elevations are smoothed with a centred mean over
    /// ±`elevationSmoothingHalfWindowMeters` along the track (shrunk to stay
    /// centred near the ends), then a rise counts once it clears
    /// `climbThresholdMeters` above the lowest point since the last counted rise.
    private static func climbSteps(_ segment: [TrackSample], cumulativeMeters cumulative: [Double]) -> [Double] {
        var gains = [Double](repeating: 0, count: segment.count)
        let indices = segment.indices.filter { segment[$0].elevationMeters != nil }
        guard indices.count >= 2 else { return gains }

        var prefix = [Double](repeating: 0, count: indices.count + 1)
        for (position, index) in indices.enumerated() {
            prefix[position + 1] = prefix[position] + (segment[index].elevationMeters ?? 0)
        }

        var low = 0
        var high = 0
        var anchor: Double?
        for (position, index) in indices.enumerated() {
            while cumulative[index] - cumulative[indices[low]] > elevationSmoothingHalfWindowMeters { low += 1 }
            high = max(high, position)
            while high + 1 < indices.count,
                  cumulative[indices[high + 1]] - cumulative[index] <= elevationSmoothingHalfWindowMeters {
                high += 1
            }
            let reach = min(position - low, high - position)
            let smoothed = (prefix[position + reach + 1] - prefix[position - reach]) / Double(2 * reach + 1)
            guard let base = anchor else {
                anchor = smoothed
                continue
            }
            if smoothed < base {
                anchor = smoothed
            } else if smoothed - base >= climbThresholdMeters {
                gains[index] = smoothed - base
                anchor = smoothed
            }
        }
        return gains
    }

    private static func distance(_ from: TrackSample, _ to: TrackSample) -> Double {
        haversineMeters(lat1: from.latitude, lon1: from.longitude, lat2: to.latitude, lon2: to.longitude)
    }

    /// Great-circle distance in metres (Haversine, mean Earth radius 6,371,000 m).
    static func haversineMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let earthRadius = 6_371_000.0
        let dLat = (lat2 - lat1) * .pi / 180.0
        let dLon = (lon2 - lon1) * .pi / 180.0
        let rLat1 = lat1 * .pi / 180.0
        let rLat2 = lat2 * .pi / 180.0
        let sinHalfLat = sin(dLat / 2.0)
        let sinHalfLon = sin(dLon / 2.0)
        let a = sinHalfLat * sinHalfLat + cos(rLat1) * cos(rLat2) * sinHalfLon * sinHalfLon
        let c = 2.0 * atan2(sqrt(min(1.0, max(0.0, a))), sqrt(max(0.0, 1.0 - a)))
        return earthRadius * c
    }

    // MARK: - GeoJSON extraction

    /// Reads the tracks of features that carry `coordinateProperties.times`;
    /// every other feature is skipped without reading its coordinates.
    private struct Extractor {
        var segments: [[TrackSample]] = []
        var heartRates: [Double] = []

        mutating func visit(_ node: Any) {
            guard let object = node as? [String: Any], let type = object["type"] as? String else { return }
            switch type {
            case "FeatureCollection":
                for feature in object["features"] as? [Any] ?? [] {
                    visit(feature)
                }
            case "Feature":
                let props = object["properties"] as? [String: Any] ?? [:]
                guard let coordProps = props["coordinateProperties"] as? [String: Any],
                      coordProps["times"] != nil,
                      let geometry = object["geometry"] as? [String: Any] else { return }
                visitGeometry(geometry, coordProps: coordProps)
            default:
                break
            }
        }

        private mutating func visitGeometry(_ geometry: [String: Any], coordProps: [String: Any]) {
            guard let type = geometry["type"] as? String else { return }
            switch type {
            case "LineString":
                let coords = geometry["coordinates"] as? [Any] ?? []
                let times = coordProps["times"] as? [Any]
                let elevations = coordProps["elevation"] as? [Any]
                let hrs = (coordProps["heartRates"] ?? coordProps["heartRate"] ?? coordProps["hr"]) as? [Any]
                appendSegment(coords: coords, times: times, elevations: elevations, hrs: hrs)
            case "MultiLineString":
                let parts = geometry["coordinates"] as? [Any] ?? []
                let timesProp = coordProps["times"] as? [Any]
                let elevProp = coordProps["elevation"] as? [Any]
                let hrProp = (coordProps["heartRates"] ?? coordProps["heartRate"] ?? coordProps["hr"]) as? [Any]
                var offset = 0
                for (index, part) in parts.enumerated() {
                    let coords = part as? [Any] ?? []
                    let segTimes = slice(timesProp, partIndex: index, partCount: parts.count, offset: offset, length: coords.count)
                    let segElev = slice(elevProp, partIndex: index, partCount: parts.count, offset: offset, length: coords.count)
                    let segHR = slice(hrProp, partIndex: index, partCount: parts.count, offset: offset, length: coords.count)
                    appendSegment(coords: coords, times: segTimes, elevations: segElev, hrs: segHR)
                    offset += coords.count
                }
            default:
                break
            }
        }

        private func slice(_ array: [Any]?, partIndex: Int, partCount: Int, offset: Int, length: Int) -> [Any]? {
            guard let array else { return nil }
            if array.first is [Any], array.count == partCount {
                return array[partIndex] as? [Any]
            }
            guard offset < array.count else { return nil }
            return Array(array[offset ..< min(array.count, offset + length)])
        }

        private mutating func appendSegment(coords: [Any], times: [Any]?, elevations: [Any]?, hrs: [Any]?) {
            var samples: [TrackSample] = []
            samples.reserveCapacity(coords.count)
            for (index, rawCoord) in coords.enumerated() {
                guard let pair = rawCoord as? [Any], pair.count >= 2,
                      let lon = (pair[0] as? NSNumber)?.doubleValue,
                      let lat = (pair[1] as? NSNumber)?.doubleValue,
                      lat.isFinite, lon.isFinite else {
                    continue
                }
                let coordEle: Double? = pair.count >= 3 ? (pair[2] as? NSNumber)?.doubleValue : nil
                let propEle: Double? = elevations.flatMap { index < $0.count ? ($0[index] as? NSNumber)?.doubleValue : nil }
                let ele = coordEle ?? propEle
                let time: Date? = times.flatMap { index < $0.count ? ($0[index] as? String).flatMap(GeoTrackGeoJSON.parseISO8601) : nil }
                if let hrs, index < hrs.count, let hr = (hrs[index] as? NSNumber)?.doubleValue, hr.isFinite {
                    heartRates.append(hr)
                }
                samples.append(TrackSample(
                    latitude: lat,
                    longitude: lon,
                    elevationMeters: ele.flatMap { $0.isFinite ? $0 : nil },
                    timestamp: time
                ))
            }
            if samples.count >= 2 {
                segments.append(samples)
            }
        }
    }
}
