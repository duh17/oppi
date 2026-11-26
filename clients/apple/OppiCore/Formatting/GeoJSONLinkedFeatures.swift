import CoreLocation
import Foundation

/// What a ` ```geojson ` map links by column name (view grammar §3,
/// `VegaLiteLinking`): each point feature with its `properties`, and each vertex of a line
/// with its line's `properties` and its own values from
/// `properties.coordinateProperties` (one array per field, one value per
/// coordinate: the togeojson GPX convention; a MultiLineString's are one array
/// per line). Rows run in document order, a line's vertices in its order.
struct GeoJSONLinkedFeatures {
    /// Each row's position.
    let coordinates: [CLLocationCoordinate2D]
    /// Each row's line, numbered in document order; nil for a point.
    let lines: [Int?]
    let rows: VegaLiteLinkedRows

    /// What a map draws for matched rows: a mark per point and per lone
    /// vertex, and each run of consecutive matched vertices of one line.
    struct Marks: Equatable {
        var points: [Int] = []
        var runs: [Range<Int>] = []
    }

    /// No rows: a map that links nothing.
    static var empty: GeoJSONLinkedFeatures {
        GeoJSONLinkedFeatures(coordinates: [], lines: [], rows: VegaLiteLinkedRows(count: 0, columns: [:]))
    }

    /// The linkable rows of a GeoJSON document; nil when it is not JSON.
    static func read(_ data: Data) -> GeoJSONLinkedFeatures? {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var reader = Reader()
        reader.visit(root, properties: [:], lineValues: [:])
        return GeoJSONLinkedFeatures(
            coordinates: reader.coordinates,
            lines: reader.lines,
            rows: VegaLiteLinkedRows(count: reader.coordinates.count, columns: reader.columns)
        )
    }

    /// `rows` (ascending) as the map draws them.
    func marks(_ rows: [Int]) -> Marks {
        var marks = Marks()
        var run: Range<Int>?
        func flush() {
            guard let current = run else { return }
            if current.count == 1 { marks.points.append(current.lowerBound) } else { marks.runs.append(current) }
            run = nil
        }
        for row in rows where lines.indices.contains(row) {
            guard let line = lines[row] else {
                flush()
                marks.points.append(row)
                continue
            }
            if let current = run, current.upperBound == row, lines[current.lowerBound] == line {
                run = current.lowerBound ..< row + 1
            } else {
                flush()
                run = row ..< row + 1
            }
        }
        flush()
        return marks
    }

    private struct Reader {
        var coordinates: [CLLocationCoordinate2D] = []
        var lines: [Int?] = []
        var columns: [String: [VegaLiteValue]] = [:]
        private var lineCount = 0

        /// A row with `fields`; every column stays one value per row.
        private mutating func append(_ coordinate: CLLocationCoordinate2D, line: Int?, fields: [String: VegaLiteValue]) {
            let row = coordinates.count
            coordinates.append(coordinate)
            lines.append(line)
            for (field, value) in fields {
                if columns[field] == nil { columns[field] = Array(repeating: .null, count: row) }
                columns[field]?.append(value)
            }
            for field in columns.keys where fields[field] == nil { columns[field]?.append(.null) }
        }

        mutating func visit(_ node: Any, properties: [String: VegaLiteValue], lineValues: [String: [Any]]) {
            guard let object = node as? [String: Any], let type = object["type"] as? String else { return }
            switch type {
            case "FeatureCollection":
                for feature in object["features"] as? [Any] ?? [] { visit(feature, properties: [:], lineValues: [:]) }
            case "Feature":
                let raw = object["properties"] as? [String: Any] ?? [:]
                var fields: [String: VegaLiteValue] = [:]
                for (key, value) in raw { if let scalar = Self.scalar(value) { fields[key] = scalar } }
                let values = (raw["coordinateProperties"] as? [String: Any] ?? [:]).compactMapValues { $0 as? [Any] }
                if let geometry = object["geometry"] { visit(geometry, properties: fields, lineValues: values) }
            case "GeometryCollection":
                for geometry in object["geometries"] as? [Any] ?? [] { visit(geometry, properties: properties, lineValues: [:]) }
            case "Point":
                if let coordinate = Self.position(object["coordinates"]) { append(coordinate, line: nil, fields: properties) }
            case "MultiPoint":
                for position in object["coordinates"] as? [Any] ?? [] {
                    if let coordinate = Self.position(position) { append(coordinate, line: nil, fields: properties) }
                }
            case "LineString":
                line(object["coordinates"] as? [Any] ?? [], properties: properties, values: lineValues)
            case "MultiLineString":
                let parts = object["coordinates"] as? [Any] ?? []
                for (index, part) in parts.enumerated() {
                    // One array per line, or one flat array over every line's coordinates.
                    var values: [String: [Any]] = [:]
                    var offset = 0
                    for earlier in parts.prefix(index) { offset += (earlier as? [Any])?.count ?? 0 }
                    for (field, array) in lineValues {
                        if array.first is [Any], array.count == parts.count {
                            values[field] = array[index] as? [Any] ?? []
                        } else {
                            values[field] = Array(array.dropFirst(offset))
                        }
                    }
                    line(part as? [Any] ?? [], properties: properties, values: values)
                }
            default:
                return
            }
        }

        private mutating func line(_ positions: [Any], properties: [String: VegaLiteValue], values: [String: [Any]]) {
            let id = lineCount
            lineCount += 1
            for (index, position) in positions.enumerated() {
                guard let coordinate = Self.position(position) else { continue }
                var fields = properties
                for (field, array) in values where index < array.count {
                    if let scalar = Self.scalar(array[index]) { fields[field] = scalar }
                }
                append(coordinate, line: id, fields: fields)
            }
        }

        private static func position(_ value: Any?) -> CLLocationCoordinate2D? {
            guard let values = value as? [Any], values.count >= 2,
                  let lon = (values[0] as? NSNumber)?.doubleValue, let lat = (values[1] as? NSNumber)?.doubleValue,
                  lon.isFinite, lat.isFinite else { return nil }
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }

        private static func scalar(_ value: Any) -> VegaLiteValue? {
            switch value {
            case is NSNull: return .null
            case let string as String: return .string(string)
            case let number as NSNumber:
                // JSON booleans arrive as NSNumber too.
                if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
                return .number(number.doubleValue)
            default: return nil
            }
        }
    }
}
