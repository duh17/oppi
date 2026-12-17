import Foundation

/// What the activity viewer shows, formatted for a locale: the headline
/// metrics, the laps and splits tables, and the charts as native Vega-Lite
/// specs. Distance, pace and splits use the unit Foundation's road-distance
/// formatting picks for the locale (`GeoActivityStats.distanceUnit`), climb
/// and elevation its general length unit (`climbUnit`); a swim's pace is per
/// 100 yd or 100 m.
///
/// Charts and the map link by column name (`VegaLiteLinking`): every chart row
/// carries the x column (`distance` in the display unit, or `minutes` when the
/// activity covers no distance), `lap` and `split`, and the viewer gives the
/// map's vertices the same columns (`linkColumns`), so a lap or split tapped
/// in a table highlights its stretch on the map and in every chart.
extension GeoActivity {
    struct Metric: Equatable, Sendable {
        let id: String
        let title: String
        let value: String
        /// What VoiceOver reads: long unit names, no symbols.
        let spoken: String
    }

    /// One row of the laps or splits table.
    struct TableRow: Equatable, Sendable {
        /// The value the row's tap highlights in its column (`lap` or `split`).
        let number: Int
        let cells: [String]
        let spoken: String
    }

    struct Table: Equatable, Sendable {
        /// The link column a row tap shares: `lap` or `split`.
        let column: String
        let title: String
        let headers: [String]
        let rows: [TableRow]
    }

    enum ChartMetric: String, CaseIterable, Sendable {
        case pace, heartRate, elevation, cadence, power
    }

    struct Chart: Equatable, Sendable {
        let metric: ChartMetric
        /// A native Vega-Lite spec with its rows inline.
        let spec: String
    }

    /// How pace reads: per mile or kilometre, or per 100 yd or 100 m for a swim.
    struct PaceUnit: Equatable, Sendable {
        let meters: Double
        let symbol: String
        let spokenUnit: String
    }

    /// The x column of every chart and of the map's linked vertices.
    enum Axis: Equatable, Sendable {
        /// Distance along the activity in the display unit (`distance`).
        case distance(UnitLength)
        /// Minutes since the start (`minutes`), for an activity with no distance.
        case minutes

        var field: String {
            switch self {
            case .distance: "distance"
            case .minutes: "minutes"
            }
        }
    }

    // MARK: Units

    func distanceUnit(locale: Locale) -> UnitLength { GeoActivityStats.distanceUnit(for: locale) }

    func paceUnit(locale: Locale) -> PaceUnit {
        let unit = distanceUnit(locale: locale)
        if isSwim {
            return unit == .miles
                ? PaceUnit(meters: 91.44, symbol: "100yd", spokenUnit: String(localized: "per 100 yards"))
                : PaceUnit(meters: 100, symbol: "100m", spokenUnit: String(localized: "per 100 meters"))
        }
        return PaceUnit(
            meters: Measurement(value: 1, unit: unit).converted(to: .meters).value,
            symbol: GeoActivityStats.unitSymbol(unit, locale: locale),
            spokenUnit: unit == .miles ? String(localized: "per mile") : String(localized: "per kilometer")
        )
    }

    func axis(locale: Locale) -> Axis {
        stats == nil ? .minutes : .distance(distanceUnit(locale: locale))
    }

    /// `8:30/mi`, or nil without a pace.
    static func paceText(secondsPer seconds: Double?, unit: PaceUnit, locale: Locale) -> (text: String, spoken: String)? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        let text = "\(GeoActivityStats.formatDuration(seconds, locale: locale))/\(unit.symbol)"
        let spoken = "\(GeoActivityStats.spokenDuration(seconds, locale: locale)) \(unit.spokenUnit)"
        return (text, spoken)
    }

    private func cadenceUnit() -> String {
        countsSteps ? String(localized: "spm") : String(localized: "rpm")
    }

    // MARK: Headline

    /// The headline metrics: distance, moving time, pace and climb when the
    /// activity covers distance, else its duration; then heart rate, cadence
    /// and power where the file has them.
    func metrics(locale: Locale) -> [Metric] {
        var metrics: [Metric] = []
        if let stats {
            let formatted = stats.formatted(locale: locale)
            metrics.append(Metric(id: "distance", title: String(localized: "Distance"),
                                  value: formatted.distance, spoken: formatted.spoken.distance))
            metrics.append(Metric(id: "movingTime", title: String(localized: "Moving Time"),
                                  value: formatted.movingTime, spoken: formatted.spoken.movingTime))
            let unit = paceUnit(locale: locale)
            if let pace = Self.paceText(secondsPer: stats.movingTimeSeconds / (stats.distanceMeters / unit.meters), unit: unit, locale: locale) {
                metrics.append(Metric(id: "pace", title: String(localized: "Avg Pace"), value: pace.text, spoken: pace.spoken))
            }
            if let climb = formatted.totalClimb, let spoken = formatted.spoken.totalClimb {
                metrics.append(Metric(id: "climb", title: String(localized: "Elevation Gain"), value: climb, spoken: spoken))
            }
        } else if elapsedSeconds > 0 {
            metrics.append(Metric(
                id: "duration", title: String(localized: "Duration"),
                value: GeoActivityStats.formatDuration(elapsedSeconds, locale: locale),
                spoken: GeoActivityStats.spokenDuration(elapsedSeconds, locale: locale)
            ))
        }
        let number = IntegerFormatStyle<Int>.number.locale(locale)
        if let heartRate = averageHeartRate.map({ Int($0.rounded()) }) {
            metrics.append(Metric(id: "heartRate", title: String(localized: "Avg Heart Rate"),
                                  value: String(localized: "\(heartRate.formatted(number)) bpm"),
                                  spoken: String(localized: "\(heartRate) beats per minute")))
        }
        if let heartRate = maxHeartRate.map({ Int($0.rounded()) }) {
            metrics.append(Metric(id: "maxHeartRate", title: String(localized: "Max Heart Rate"),
                                  value: String(localized: "\(heartRate.formatted(number)) bpm"),
                                  spoken: String(localized: "\(heartRate) beats per minute")))
        }
        if let cadence = averageCadence.map({ Int($0.rounded()) }) {
            let unit = cadenceUnit()
            metrics.append(Metric(id: "cadence", title: String(localized: "Avg Cadence"),
                                  value: "\(cadence.formatted(number)) \(unit)",
                                  spoken: countsSteps
                                      ? String(localized: "\(cadence) steps per minute")
                                      : String(localized: "\(cadence) revolutions per minute")))
        }
        if let power = averagePower.map({ Int($0.rounded()) }) {
            metrics.append(Metric(id: "power", title: String(localized: "Avg Power"),
                                  value: "\(power.formatted(number)) W",
                                  spoken: String(localized: "\(power) watts")))
        }
        return metrics
    }

    /// The sport and start, as a header: `Run · Dec 14, 2025 at 11:45 AM`.
    func heading(locale: Locale, timeZone: TimeZone = .current) -> String? {
        let sportName: String? = switch sport {
        case "running", "run": String(localized: "Run")
        case "cycling", "biking", "ride": String(localized: "Ride")
        case "swimming", "swim": String(localized: "Swim")
        case "walking", "walk": String(localized: "Walk")
        case "hiking", "hike": String(localized: "Hike")
        default: nil
        }
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)
        style.timeZone = timeZone
        let date = startTime.map { $0.formatted(style) }
        let parts = [sportName, date].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Tables

    /// The device laps (two or more), each with distance, time, pace, climb
    /// when the track has elevation, and average heart rate where any lap has
    /// one.
    func lapsTable(locale: Locale) -> Table? {
        let laps = tableLaps
        guard !laps.isEmpty else { return nil }
        let unit = paceUnit(locale: locale)
        let roadUnit = distanceUnit(locale: locale)
        let lapUnit = isSwim ? (roadUnit == .miles ? UnitLength.yards : .meters) : roadUnit
        let climbUnit = GeoActivityStats.climbUnit(for: locale)
        let showsClimb = laps.contains { $0.climbMeters != nil }
        let showsHeartRate = laps.contains { $0.averageHeartRate != nil }
        var headers = [String(localized: "Lap"), String(localized: "Distance"), String(localized: "Time"), String(localized: "Pace")]
        if showsClimb { headers.append(String(localized: "Elev")) }
        if showsHeartRate { headers.append(String(localized: "HR")) }
        let rows = laps.map { lap -> TableRow in
            let distance = lap.distanceMeters.map { Self.distanceText($0, unit: lapUnit, locale: locale) }
            let time = lap.durationSeconds.map { GeoActivityStats.formatDuration($0, locale: locale) }
            let pace: (text: String, spoken: String)? = if let seconds = lap.durationSeconds, let meters = lap.distanceMeters, meters > 0 {
                Self.paceText(secondsPer: seconds / (meters / unit.meters), unit: unit, locale: locale)
            } else {
                nil
            }
            let heartRate = lap.averageHeartRate.map { Int($0.rounded()) }
            var cells = ["\(lap.number)", distance?.text ?? "—", time ?? "—", pace?.text ?? "—"]
            if showsClimb {
                cells.append(lap.climbMeters.map { "+" + GeoActivityStats.climbText($0, unit: climbUnit, width: .abbreviated, locale: locale) } ?? "—")
            }
            if showsHeartRate { cells.append(heartRate.map(String.init) ?? "—") }
            var spoken = [String(localized: "Lap \(lap.number)")]
            if let distance { spoken.append(distance.spoken) }
            if let seconds = lap.durationSeconds { spoken.append(GeoActivityStats.spokenDuration(seconds, locale: locale)) }
            if let pace { spoken.append(pace.spoken) }
            if let climb = lap.climbMeters {
                spoken.append(String(localized: "climb \(GeoActivityStats.climbText(climb, unit: climbUnit, width: .wide, locale: locale))"))
            }
            if let heartRate { spoken.append(String(localized: "\(heartRate) beats per minute")) }
            return TableRow(number: lap.number, cells: cells, spoken: spoken.joined(separator: ", "))
        }
        return Table(column: "lap", title: String(localized: "Laps"), headers: headers, rows: rows)
    }

    /// Splits per mile or kilometre with pace, climb and average heart rate;
    /// nil for a swim, an activity with no distance, or one whose device laps
    /// already are the splits (every lap one unit long, the last no longer).
    func splitsTable(locale: Locale) -> Table? {
        guard let stats, !isSwim, !lapsAreSplits(locale: locale) else { return nil }
        let formatted = stats.formatted(locale: locale)
        guard !formatted.splits.isEmpty else { return nil }
        let heartRates = splitHeartRates(locale: locale)
        let showsClimb = formatted.splits.contains { $0.climb != nil }
        let showsHeartRate = !heartRates.isEmpty
        var headers = [formatted.unitSymbol.capitalized(with: locale), String(localized: "Pace")]
        if showsClimb { headers.append(String(localized: "Elev")) }
        if showsHeartRate { headers.append(String(localized: "HR")) }
        let rows = formatted.splits.map { split -> TableRow in
            var cells = [split.label, split.pace]
            if showsClimb { cells.append(split.climb ?? "—") }
            let heartRate = heartRates[split.number].map { Int($0.rounded()) }
            if showsHeartRate { cells.append(heartRate.map(String.init) ?? "—") }
            var spoken = split.spoken
            if let heartRate { spoken += ", " + String(localized: "\(heartRate) beats per minute") }
            return TableRow(number: split.number, cells: cells, spoken: spoken)
        }
        return Table(column: "split", title: String(localized: "Splits"), headers: headers, rows: rows)
    }

    /// Whether the laps table already shows the splits: every lap but the
    /// last within 1% of one display unit, and the last no longer.
    private func lapsAreSplits(locale: Locale) -> Bool {
        let laps = tableLaps
        guard let last = laps.last else { return false }
        let unitMeters = Measurement(value: 1, unit: distanceUnit(locale: locale)).converted(to: .meters).value
        let tolerance = unitMeters * 0.01
        return laps.dropLast().allSatisfy { abs(($0.distanceMeters ?? 0) - unitMeters) <= tolerance }
            && (last.distanceMeters ?? .infinity) <= unitMeters + tolerance
    }

    private static func distanceText(_ meters: Double, unit: UnitLength, locale: Locale) -> (text: String, spoken: String) {
        let digits = unit == .yards || unit == .meters ? 0 : 2
        let measurement = Measurement(value: meters, unit: UnitLength.meters).converted(to: unit)
        func text(_ width: Measurement<UnitLength>.FormatStyle.UnitWidth) -> String {
            measurement.formatted(.measurement(width: width, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(digits))).locale(locale))
        }
        return (text(.abbreviated), text(.wide))
    }

    /// The split each sample falls in, by the moving distance before it: the
    /// remainder a short last split folds in stays in that split.
    func splitNumbers(locale: Locale) -> [Int]? {
        guard let stats, let cumulative = cumulativeMeters() else { return nil }
        let unitMeters = Measurement(value: 1, unit: distanceUnit(locale: locale)).converted(to: .meters).value
        let lastSplit = stats.splits(for: locale).last?.number ?? 1
        return cumulative.map { min(lastSplit, Int(($0 / unitMeters).rounded(.down)) + 1) }
    }

    /// Mean heart rate per split number.
    private func splitHeartRates(locale: Locale) -> [Int: Double] {
        guard let numbers = splitNumbers(locale: locale) else { return [:] }
        var sums: [Int: (total: Double, count: Int)] = [:]
        for (sample, number) in zip(segments.joined(), numbers) {
            guard let heartRate = sample.heartRate else { continue }
            sums[number, default: (0, 0)].total += heartRate
            sums[number, default: (0, 0)].count += 1
        }
        return sums.mapValues { $0.total / Double($0.count) }
    }

    // MARK: Linking

    /// Each sample's values of the columns the charts and tables link by:
    /// the x column, `lap` and `split`. In the order of `segments.joined()`.
    func linkColumns(locale: Locale) -> [String: [Double?]] {
        let samples = Array(segments.joined())
        var columns: [String: [Double?]] = [:]
        switch axis(locale: locale) {
        case .distance(let unit):
            let meters = Measurement(value: 1, unit: unit).converted(to: .meters).value
            columns["distance"] = (cumulativeMeters() ?? []).map { $0 / meters }
        case .minutes:
            let start = startTime
            columns["minutes"] = samples.map { sample in
                guard let start, let time = sample.timestamp else { return nil }
                return time.timeIntervalSince(start) / 60
            }
        }
        if samples.contains(where: { $0.lap != nil }), tableLaps.count >= 2 {
            columns["lap"] = samples.map { $0.lap.map(Double.init) }
        }
        if !isSwim, let numbers = splitNumbers(locale: locale) {
            columns["split"] = numbers.map(Double.init)
        }
        return columns
    }

    // MARK: Charts

    /// One chart per metric the file has: pace (with distance), heart rate,
    /// elevation, cadence, power. Each carries at most
    /// `VegaLiteBudget.inlineRows` rows, every sample averaged into the bucket
    /// of the x axis it falls in. `colors` are CSS colours per metric.
    func charts(locale: Locale, colors: [ChartMetric: String]) -> [Chart] {
        let buckets = chartBuckets(locale: locale)
        guard buckets.count >= 2 else { return [] }
        let xAxis = axis(locale: locale)
        let xTitle: String = switch xAxis {
        case .distance(let unit): String(localized: "Distance (\(GeoActivityStats.unitSymbol(unit, locale: locale)))")
        case .minutes: String(localized: "Time (min)")
        }
        let climbSymbol = GeoActivityStats.unitSymbol(GeoActivityStats.climbUnit(for: locale), locale: locale)
        let pace = paceUnit(locale: locale)
        return ChartMetric.allCases.compactMap { metric -> Chart? in
            var values = buckets.compactMap { $0.values[metric] }
            guard values.count >= 2 else { return nil }
            // In a run or ride, pace slower than `slowPaceFactor` times the
            // median is walking: the line breaks there instead of stretching
            // the axis. A walk or hike keeps every moving pace, climbs too.
            var slowestPace = Double.infinity
            if metric == .pace {
                values.sort()
                if !isWalk {
                    slowestPace = values[values.count / 2] * Self.slowPaceFactor
                    values.removeAll { $0 > slowestPace }
                }
            }
            let title: String = switch metric {
            case .pace: String(localized: "Pace (/\(pace.symbol))")
            case .heartRate: String(localized: "Heart Rate (bpm)")
            case .elevation: String(localized: "Elevation (\(climbSymbol))")
            case .cadence: String(localized: "Cadence (\(cadenceUnit()))")
            case .power: String(localized: "Power (W)")
            }
            let field = metric.rawValue
            var rows: [[String: Any]] = []
            rows.reserveCapacity(buckets.count)
            for bucket in buckets {
                let value = bucket.values[metric].flatMap { $0 <= slowestPace ? $0 : nil }
                // A pace row without a value breaks the line; other metrics
                // join across their gaps.
                guard value != nil || metric == .pace else { continue }
                var row: [String: Any] = [xAxis.field: Self.rounded(bucket.x, digits: 3), field: value.map { Self.rounded($0, digits: 2) } ?? NSNull()]
                if metric == .pace, let value {
                    row["paceText"] = GeoActivityStats.formatDuration(value * 60, locale: locale)
                }
                if let lap = bucket.lap { row["lap"] = lap }
                if let split = bucket.split { row["split"] = split }
                rows.append(row)
            }
            var y: [String: Any] = [
                "field": field, "type": "quantitative", "title": NSNull(),
                "scale": ["zero": false],
            ]
            var tooltipValue: [String: Any] = ["field": field, "type": "quantitative", "title": title, "format": ".0f"]
            if metric == .pace {
                // Faster up; minutes as m:ss; every drawn pace inside the axis.
                let low = values[0]
                let high = values[values.count - 1]
                let pad = max(0.1, (high - low) * 0.05)
                y["scale"] = ["zero": false, "reverse": true, "nice": false,
                              "domain": [Self.rounded(max(0, low - pad), digits: 2), Self.rounded(high + pad, digits: 2)]]
                y["axis"] = ["tickCount": 5, "labelExpr": "floor(round(datum.value * 60) / 60) + ':' + format(round(datum.value * 60) % 60, '02d')"]
                tooltipValue = ["field": "paceText", "type": "nominal", "title": title]
            }
            let xDef: [String: Any] = [
                "field": xAxis.field, "type": "quantitative", "title": xTitle,
                "scale": ["nice": false, "zero": true],
            ]
            var mark: [String: Any] = ["type": metric == .elevation ? "area" : "line", "interpolate": "monotone"]
            if let color = colors[metric] {
                mark["color"] = color
            }
            if metric == .elevation { mark["opacity"] = 0.45 }
            let spec: [String: Any] = [
                "name": "activity\(field.prefix(1).uppercased())\(field.dropFirst())",
                "title": title,
                "height": 140,
                "data": ["values": rows],
                "mark": mark,
                "encoding": [
                    "x": xDef,
                    "y": y,
                    "tooltip": [
                        ["field": xAxis.field, "type": "quantitative", "title": xTitle, "format": xAxis == .minutes ? ".0f" : ".2f"],
                        tooltipValue,
                    ],
                ],
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys]) else { return nil }
            return Chart(metric: metric, spec: String(decoding: data, as: UTF8.self))
        }
    }

    private static func rounded(_ value: Double, digits: Int) -> Double {
        let scale = pow(10, Double(digits))
        return (value * scale).rounded() / scale
    }

    /// One averaged chart row: the mean x of its samples, each metric's mean
    /// (pace in minutes per pace unit, nil while stopped), and the lap and
    /// split of its first sample.
    struct ChartBucket: Equatable, Sendable {
        var x: Double
        var values: [ChartMetric: Double]
        var lap: Int?
        var split: Int?
    }

    /// The samples averaged into at most `VegaLiteBudget.inlineRows` buckets
    /// of equal width along the x axis.
    func chartBuckets(locale: Locale) -> [ChartBucket] {
        let samples = Array(segments.joined())
        let columns = linkColumns(locale: locale)
        let xAxis = axis(locale: locale)
        guard let xs = columns[xAxis.field], xs.count == samples.count else { return [] }
        let known = xs.compactMap { $0 }
        guard let x0 = known.min(), let x1 = known.max(), x1 > x0 else { return [] }
        let count = min(VegaLiteBudget.inlineRows, samples.count)
        let width = (x1 - x0) / Double(count)

        // Moving metres and seconds of the step that ends at each sample.
        var stepMeters = [Double](repeating: 0, count: samples.count)
        var stepSeconds = [Double](repeating: 0, count: samples.count)
        if let stats {
            var index = 0
            for steps in stats.steps {
                index += 1
                for step in steps {
                    stepMeters[index] = step.distanceMeters
                    stepSeconds[index] = step.movingSeconds
                    index += 1
                }
            }
        }
        let climbUnitMeters = Measurement(value: 1, unit: GeoActivityStats.climbUnit(for: locale)).converted(to: .meters).value
        let paceMeters = paceUnit(locale: locale).meters
        let hasSpeed = samples.contains { ($0.speedMetersPerSecond ?? 0) > 0 }

        struct Accumulator {
            var x = 0.0, n = 0
            var sums: [ChartMetric: (total: Double, count: Int)] = [:]
            var meters = 0.0, seconds = 0.0
            var lap: Int?, split: Int?
            mutating func add(_ metric: ChartMetric, _ value: Double?) {
                guard let value, value.isFinite else { return }
                sums[metric, default: (0, 0)].total += value
                sums[metric, default: (0, 0)].count += 1
            }
        }
        var accumulators = [Accumulator](repeating: Accumulator(), count: count)
        let laps = columns["lap"]
        let splits = columns["split"]
        for (index, sample) in samples.enumerated() {
            guard let x = xs[index] else { continue }
            let bucket = min(count - 1, Int((x - x0) / width))
            var accumulator = accumulators[bucket]
            if accumulator.n == 0 {
                accumulator.lap = laps?[index].map { Int($0) }
                accumulator.split = splits?[index].map { Int($0) }
            }
            accumulator.x += x
            accumulator.n += 1
            accumulator.add(.heartRate, sample.heartRate)
            accumulator.add(.elevation, sample.elevationMeters.map { $0 / climbUnitMeters })
            accumulator.add(.cadence, sample.cadence.flatMap { $0 > 0 ? $0 * (countsSteps ? 2 : 1) : nil })
            accumulator.add(.power, sample.power)
            if hasSpeed {
                accumulator.add(.pace, sample.speedMetersPerSecond)
            }
            accumulator.meters += stepMeters[index]
            accumulator.seconds += stepSeconds[index]
            accumulators[bucket] = accumulator
        }

        var buckets: [ChartBucket] = accumulators.compactMap { accumulator in
            guard accumulator.n > 0 else { return nil }
            var values: [ChartMetric: Double] = [:]
            for (metric, sum) in accumulator.sums where metric != .pace && sum.count > 0 {
                values[metric] = sum.total / Double(sum.count)
            }
            if stats != nil {
                // Pace from the device's speed where it records one, else from
                // the moving distance and time; stopped reads as no pace.
                let speed: Double? = if hasSpeed, let sum = accumulator.sums[.pace], sum.count > 0 {
                    sum.total / Double(sum.count)
                } else if accumulator.seconds > 0 {
                    accumulator.meters / accumulator.seconds
                } else {
                    nil
                }
                if let speed, speed >= Self.minimumPaceSpeed {
                    values[.pace] = paceMeters / speed / 60
                }
            }
            return ChartBucket(x: accumulator.x / Double(accumulator.n), values: values, lap: accumulator.lap, split: accumulator.split)
        }
        // A light rolling mean: GPS pace jumps from one short bucket to the next.
        let paces = buckets.map { $0.values[.pace] }
        for index in buckets.indices where paces[index] != nil {
            let window = paces[max(0, index - 1) ... min(paces.count - 1, index + 1)].compactMap { $0 }
            buckets[index].values[.pace] = window.reduce(0, +) / Double(window.count)
        }
        return buckets
    }

    /// Slower than this (m/s) reads as stopped, not a pace.
    private static let minimumPaceSpeed = 0.5
    /// In a run or ride, a chart bucket slower than this many times the median
    /// pace is walking: the pace line breaks there. Twice the median keeps an
    /// interval session's jog recoveries.
    private static let slowPaceFactor = 2.0
}
