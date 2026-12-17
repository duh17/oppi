import Foundation

/// Minimal Garmin FIT binary activity decoder → GeoJSON FeatureCollection.
///
/// Decodes FIT 12- and 14-byte file headers (including chained FIT sections),
/// normal and compressed-timestamp record headers, little- and big-endian
/// definition messages (safely skipping developer-data fields), and three
/// messages of the public profile: `record` (20) samples, `lap` (19) device
/// laps and `session` (18) sport. Records become the same GeoJSON shape
/// `GPXAdapter`, `KMLAdapter`, and `TCXAdapter` emit, so `GeoJSONMapView`,
/// `GeoActivity`, and `GeoJSONLinkedFeatures` work unchanged; an activity with
/// no positions (treadmill, strength) becomes one feature without geometry
/// (`GeoTrackGeoJSON.unlocatedFeature`).
enum FITAdapter: GeoFormatAdapter {
    static let format = FormatID.fit
    static let isBinary = true

    /// FIT epoch: 1989-12-31T00:00:00Z in Unix seconds.
    static let fitEpochUnixSeconds: TimeInterval = 631_065_600
    /// Semicircles → degrees conversion factor (`180 / 2^31`).
    static let semicirclesToDegrees = 180.0 / 2_147_483_648.0

    /// Defensive caps against huge or malformed inputs.
    private static let maxFileBytes = 50 * 1_024 * 1_024
    private static let maxSections = 32
    private static let maxMessages = 250_000
    private static let maxTrackPoints = 100_000
    private static let maxLaps = 1_000

    private enum Message {
        static let session: UInt16 = 18
        static let lap: UInt16 = 19
        static let record: UInt16 = 20
    }

    /// FIT profile base type numbers (low 5 bits of `baseType` byte).
    private enum BaseType {
        static let enumeration: UInt8 = 0
        static let uint8: UInt8 = 2
        static let uint16: UInt8 = 4
        static let sint32: UInt8 = 5
        static let uint32: UInt8 = 6
    }

    static func adapt(_ text: String) throws(FormatAdapterFailure) -> Data {
        throw FormatAdapterFailure(reason: "FIT files are binary")
    }

    static func adapt(_ data: Data) throws(FormatAdapterFailure) -> Data {
        guard !data.isEmpty else {
            throw FormatAdapterFailure(reason: "Empty FIT file")
        }
        guard data.count <= maxFileBytes else {
            throw FormatAdapterFailure(reason: "FIT file too large")
        }

        let decoded: Result<Activity, FormatAdapterFailure> = data.withUnsafeBytes { buffer in
            do throws(FormatAdapterFailure) {
                return .success(try decodeSections(buffer))
            } catch {
                return .failure(error)
            }
        }
        let activity = try decoded.get()
        let laps = activity.laps.sorted { ($0.start ?? $0.end ?? 0) < ($1.start ?? $1.end ?? 0) }
        let starts = lapStarts(laps)
        let segments = activity.sections.map { section in
            section.map { $0.point(lap: laps.isEmpty ? nil : lapNumber(at: $0.timestamp, starts: starts)) }
        }

        var properties: [String: Any] = [:]
        if let sport = activity.sport.flatMap(sportName) { properties["sport"] = sport }
        if !laps.isEmpty { properties["laps"] = laps.map(\.geoJSON) }

        var features: [[String: Any]] = []
        if let feature = GeoTrackGeoJSON.trackFeature(segments: segments, properties: properties) {
            features.append(feature)
        } else if let feature = GeoTrackGeoJSON.unlocatedFeature(samples: segments.flatMap { $0 }, properties: properties) {
            features.append(feature)
        }
        return try GeoTrackGeoJSON.encodeFeatureCollection(features)
    }

    /// Where each lap begins, ascending, with its 1-based number: its start,
    /// or where the lap before ended when it records none.
    private static func lapStarts(_ laps: [LapMessage]) -> [(time: UInt32, number: Int)] {
        laps.indices.compactMap { index in
            (laps[index].start ?? (index > 0 ? laps[index - 1].end : nil)).map { (time: $0, number: index + 1) }
        }.sorted { $0.time < $1.time }
    }

    /// The 1-based lap `timestamp` falls in: the last that begins at or before
    /// it, else the first. A binary search, so a record costs log(laps).
    private static func lapNumber(at timestamp: UInt32?, starts: [(time: UInt32, number: Int)]) -> Int? {
        guard let timestamp else { return nil }
        var low = 0
        var high = starts.count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle].time <= timestamp { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? starts[low - 1].number : 1
    }

    /// The FIT `sport` enum names an activity view tells apart (cadence in
    /// steps, swim pace); others stay unnamed.
    private static func sportName(_ sport: UInt8) -> String? {
        switch sport {
        case 1: "running"
        case 2: "cycling"
        case 5: "swimming"
        case 11: "walking"
        case 17: "hiking"
        default: nil
        }
    }

    // MARK: - Section & Record Decoding

    private struct FieldDefinition {
        let number: UInt8
        let size: Int
        let baseType: UInt8
    }

    private struct MessageDefinition {
        let globalMessageNumber: UInt16
        let isBigEndian: Bool
        let fields: [FieldDefinition]
        let totalByteSize: Int
    }

    /// One `record` message, its values as the profile scales them.
    private struct Record {
        var timestamp: UInt32?
        var latitude: Int32?
        var longitude: Int32?
        var altitudeMeters: Double?
        var enhancedAltitudeMeters: Double?
        var heartRate: Double?
        var cadence: Double?
        var fractionalCadence: Double?
        var distanceMeters: Double?
        var speed: Double?
        var enhancedSpeed: Double?
        var power: Double?

        func point(lap: Int?) -> GeoTrackPoint {
            GeoTrackPoint(
                latitude: latitude.map { Double($0) * FITAdapter.semicirclesToDegrees },
                longitude: longitude.map { Double($0) * FITAdapter.semicirclesToDegrees },
                elevationMeters: enhancedAltitudeMeters ?? altitudeMeters,
                timestamp: timestamp.map { value in
                    GeoTrackGeoJSON.iso8601String(from: Date(timeIntervalSince1970: FITAdapter.fitEpochUnixSeconds + Double(value)))
                },
                heartRate: heartRate,
                cadence: cadence.map { $0 + (fractionalCadence ?? 0) },
                distanceMeters: distanceMeters,
                power: power,
                speedMetersPerSecond: enhancedSpeed ?? speed,
                lap: lap
            )
        }
    }

    /// One `lap` message: the device's own totals for the lap.
    private struct LapMessage {
        var start: UInt32?
        var end: UInt32?
        var elapsedSeconds: Double?
        var timerSeconds: Double?
        var distanceMeters: Double?
        var averageHeartRate: Double?

        /// `GeoActivity.Lap`'s keys; absent values are left out.
        var geoJSON: [String: Any] {
            var object: [String: Any] = [:]
            if let start {
                object["startTime"] = GeoTrackGeoJSON.iso8601String(
                    from: Date(timeIntervalSince1970: FITAdapter.fitEpochUnixSeconds + Double(start))
                )
            }
            let values: [(String, Double?)] = [
                ("elapsedSeconds", elapsedSeconds), ("timerSeconds", timerSeconds),
                ("distanceMeters", distanceMeters), ("averageHeartRate", averageHeartRate),
            ]
            for case let (key, value?) in values { object[key] = value }
            return object
        }
    }

    /// What the file holds: each section's records, the laps, and the sport.
    private struct Activity {
        var sections: [[Record]] = []
        var laps: [LapMessage] = []
        var sport: UInt8?
    }

    private static func decodeSections(_ bytes: UnsafeRawBufferPointer) throws(FormatAdapterFailure) -> Activity {
        let count = bytes.count
        var offset = 0
        var sectionCount = 0
        var totalMessages = 0
        var totalPoints = 0
        var activity = Activity()

        while offset < count {
            if sectionCount > 0 {
                // Stop cleanly if trailing bytes after a valid section don't start a chained FIT header.
                guard sectionCount < maxSections,
                      hasFITSignature(bytes, at: offset) else {
                    break
                }
            }

            let header = try parseHeader(bytes, at: offset)
            let dataStart = offset + header.headerSize
            let dataEnd = dataStart + header.dataSize
            sectionCount += 1

            let records = try decodeDataSection(
                bytes,
                start: dataStart,
                end: dataEnd,
                activity: &activity,
                totalMessages: &totalMessages,
                totalPoints: &totalPoints
            )
            if !records.isEmpty {
                activity.sections.append(records)
            }

            // Advance past data records and optional 2-byte trailing file CRC.
            if dataEnd <= count - 2 {
                offset = dataEnd + 2
            } else {
                offset = dataEnd
            }

            if totalMessages >= maxMessages || totalPoints >= maxTrackPoints {
                break
            }
        }

        return activity
    }

    private struct FileHeader {
        let headerSize: Int
        let dataSize: Int
    }

    private static func hasFITSignature(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> Bool {
        guard offset <= bytes.count - 12 else { return false }
        let headerSize = Int(bytes[offset])
        guard headerSize == 12 || headerSize == 14, offset <= bytes.count - headerSize else {
            return false
        }
        return bytes[offset + 8] == 0x2E // '.'
            && bytes[offset + 9] == 0x46 // 'F'
            && bytes[offset + 10] == 0x49 // 'I'
            && bytes[offset + 11] == 0x54 // 'T'
    }

    private static func parseHeader(_ bytes: UnsafeRawBufferPointer, at offset: Int) throws(FormatAdapterFailure) -> FileHeader {
        guard offset <= bytes.count - 12 else {
            throw FormatAdapterFailure(reason: "Truncated FIT header")
        }
        let headerSize = Int(bytes[offset])
        guard headerSize == 12 || headerSize == 14 else {
            throw FormatAdapterFailure(reason: "Invalid FIT header size")
        }
        guard offset <= bytes.count - headerSize else {
            throw FormatAdapterFailure(reason: "Truncated FIT header")
        }
        guard bytes[offset + 8] == 0x2E,
              bytes[offset + 9] == 0x46,
              bytes[offset + 10] == 0x49,
              bytes[offset + 11] == 0x54 else {
            throw FormatAdapterFailure(reason: "Not a FIT file")
        }

        let dataSize = Int(readUInt32(bytes, at: offset + 4, bigEndian: false))
        let dataStart = offset + headerSize
        guard dataSize >= 0, dataSize <= bytes.count - dataStart else {
            throw FormatAdapterFailure(reason: "Truncated FIT file")
        }
        return FileHeader(headerSize: headerSize, dataSize: dataSize)
    }

    private static func decodeDataSection(
        _ bytes: UnsafeRawBufferPointer,
        start: Int,
        end: Int,
        activity: inout Activity,
        totalMessages: inout Int,
        totalPoints: inout Int
    ) throws(FormatAdapterFailure) -> [Record] {
        var cursor = start
        var definitions = [MessageDefinition?](repeating: nil, count: 16)
        var lastTimestamp: UInt32?
        var records: [Record] = []

        while cursor < end, totalMessages < maxMessages, totalPoints < maxTrackPoints {
            totalMessages += 1

            let recordHeader = bytes[cursor]
            cursor += 1

            if (recordHeader & 0x80) != 0 {
                // Compressed timestamp data message (local message type 0..3, 5-bit offset).
                let localType = Int((recordHeader >> 5) & 0x03)
                let timeOffset = UInt32(recordHeader & 0x1F)
                let reconstructed: UInt32?
                if let reference = lastTimestamp {
                    let base = reference & ~UInt32(0x1F)
                    let value = timeOffset >= (reference & 0x1F)
                        ? base &+ timeOffset
                        : base &+ timeOffset &+ 0x20
                    lastTimestamp = value
                    reconstructed = value
                } else {
                    reconstructed = nil
                }

                try decodeDataMessage(
                    bytes,
                    cursor: &cursor,
                    end: end,
                    definition: definitions[localType],
                    compressedTimestamp: reconstructed,
                    lastTimestamp: &lastTimestamp,
                    records: &records,
                    activity: &activity,
                    totalPoints: &totalPoints
                )
            } else if (recordHeader & 0x40) != 0 {
                // Definition message.
                let hasDeveloperData = (recordHeader & 0x20) != 0
                let localType = Int(recordHeader & 0x0F)
                definitions[localType] = try parseDefinition(
                    bytes,
                    cursor: &cursor,
                    end: end,
                    hasDeveloperData: hasDeveloperData
                )
            } else {
                // Normal data message.
                let localType = Int(recordHeader & 0x0F)
                try decodeDataMessage(
                    bytes,
                    cursor: &cursor,
                    end: end,
                    definition: definitions[localType],
                    compressedTimestamp: nil,
                    lastTimestamp: &lastTimestamp,
                    records: &records,
                    activity: &activity,
                    totalPoints: &totalPoints
                )
            }
        }

        return records
    }

    private static func parseDefinition(
        _ bytes: UnsafeRawBufferPointer,
        cursor: inout Int,
        end: Int,
        hasDeveloperData: Bool
    ) throws(FormatAdapterFailure) -> MessageDefinition {
        guard cursor <= end - 5 else {
            throw FormatAdapterFailure(reason: "Truncated FIT definition")
        }
        // bytes[cursor] is reserved.
        let architecture = bytes[cursor + 1]
        guard architecture == 0 || architecture == 1 else {
            throw FormatAdapterFailure(reason: "Invalid FIT architecture")
        }
        let isBigEndian = architecture == 1
        let globalMsgNum = readUInt16(bytes, at: cursor + 2, bigEndian: isBigEndian)
        let fieldCount = Int(bytes[cursor + 4])
        cursor += 5

        let fieldsBytes = fieldCount * 3
        guard fieldsBytes <= end - cursor else {
            throw FormatAdapterFailure(reason: "Truncated FIT field definitions")
        }

        var fields: [FieldDefinition] = []
        fields.reserveCapacity(fieldCount)
        var totalSize = 0
        for _ in 0 ..< fieldCount {
            let number = bytes[cursor]
            let size = Int(bytes[cursor + 1])
            let baseType = bytes[cursor + 2]
            cursor += 3
            fields.append(FieldDefinition(number: number, size: size, baseType: baseType))
            totalSize += size
        }

        if hasDeveloperData {
            guard cursor < end else {
                throw FormatAdapterFailure(reason: "Truncated FIT developer field count")
            }
            let devFieldCount = Int(bytes[cursor])
            cursor += 1
            let devBytes = devFieldCount * 3
            guard devBytes <= end - cursor else {
                throw FormatAdapterFailure(reason: "Truncated FIT developer field definitions")
            }
            for _ in 0 ..< devFieldCount {
                let devSize = Int(bytes[cursor + 1])
                cursor += 3
                totalSize += devSize
            }
        }

        return MessageDefinition(
            globalMessageNumber: globalMsgNum,
            isBigEndian: isBigEndian,
            fields: fields,
            totalByteSize: totalSize
        )
    }

    private static func decodeDataMessage(
        _ bytes: UnsafeRawBufferPointer,
        cursor: inout Int,
        end: Int,
        definition: MessageDefinition?,
        compressedTimestamp: UInt32?,
        lastTimestamp: inout UInt32?,
        records: inout [Record],
        activity: inout Activity,
        totalPoints: inout Int
    ) throws(FormatAdapterFailure) {
        guard let definition else {
            throw FormatAdapterFailure(reason: "Undefined FIT message type")
        }
        guard definition.totalByteSize <= end - cursor else {
            throw FormatAdapterFailure(reason: "Truncated FIT data message")
        }

        let messageStart = cursor
        cursor += definition.totalByteSize
        let reader = FieldReader(bytes: bytes, bigEndian: definition.isBigEndian)

        switch definition.globalMessageNumber {
        case Message.record:
            guard totalPoints < maxTrackPoints else { return }
            var record = Record(timestamp: compressedTimestamp)
            reader.forEachField(of: definition, from: messageStart) { field, offset in
                switch field.number {
                case 253:
                    if let raw = reader.uint32(field, at: offset) {
                        record.timestamp = raw
                        lastTimestamp = raw
                    }
                case 0: record.latitude = reader.sint32(field, at: offset)
                case 1: record.longitude = reader.sint32(field, at: offset)
                case 2: record.altitudeMeters = reader.uint16(field, at: offset).map { Double($0) / 5 - 500 }
                case 78: record.enhancedAltitudeMeters = reader.uint32(field, at: offset).map { Double($0) / 5 - 500 }
                case 3: record.heartRate = reader.uint8(field, at: offset).flatMap { $0 > 0 ? Double($0) : nil }
                case 4: record.cadence = reader.uint8(field, at: offset).map(Double.init)
                case 53: record.fractionalCadence = reader.uint8(field, at: offset).map { Double($0) / 128 }
                case 5: record.distanceMeters = reader.uint32(field, at: offset).map { Double($0) / 100 }
                case 6: record.speed = reader.uint16(field, at: offset).map { Double($0) / 1_000 }
                case 73: record.enhancedSpeed = reader.uint32(field, at: offset).map { Double($0) / 1_000 }
                case 7: record.power = reader.uint16(field, at: offset).map(Double.init)
                default: break
                }
            }
            // A cadence of zero with no fraction is a stop, not a reading.
            if record.cadence == 0, (record.fractionalCadence ?? 0) == 0 { record.cadence = nil }
            records.append(record)
            totalPoints += 1
        case Message.lap:
            var lap = LapMessage()
            reader.forEachField(of: definition, from: messageStart) { field, offset in
                switch field.number {
                case 253:
                    lap.end = reader.uint32(field, at: offset)
                    if let end = lap.end { lastTimestamp = end }
                case 2: lap.start = reader.uint32(field, at: offset)
                case 7: lap.elapsedSeconds = reader.uint32(field, at: offset).map { Double($0) / 1_000 }
                case 8: lap.timerSeconds = reader.uint32(field, at: offset).map { Double($0) / 1_000 }
                case 9: lap.distanceMeters = reader.uint32(field, at: offset).map { Double($0) / 100 }
                case 15: lap.averageHeartRate = reader.uint8(field, at: offset).flatMap { $0 > 0 ? Double($0) : nil }
                default: break
                }
            }
            if activity.laps.count < maxLaps { activity.laps.append(lap) }
        case Message.session:
            reader.forEachField(of: definition, from: messageStart) { field, offset in
                switch field.number {
                case 253: if let raw = reader.uint32(field, at: offset) { lastTimestamp = raw }
                case 5: if activity.sport == nil { activity.sport = reader.enumeration(field, at: offset) }
                default: break
                }
            }
        default:
            // Track field 253 timestamps on other messages (event, device info) so
            // subsequent compressed-timestamp headers keep the right reference.
            reader.forEachField(of: definition, from: messageStart) { field, offset in
                if field.number == 253, let raw = reader.uint32(field, at: offset) { lastTimestamp = raw }
            }
        }
    }

    /// Reads a message's fields as the profile types them: a field whose base
    /// type or size is not its profile's reads as absent, and so does the
    /// base type's invalid value.
    private struct FieldReader {
        let bytes: UnsafeRawBufferPointer
        let bigEndian: Bool

        func forEachField(of definition: MessageDefinition, from start: Int, _ body: (FieldDefinition, Int) -> Void) {
            var offset = start
            for field in definition.fields {
                body(field, offset)
                offset += field.size
            }
        }

        private func base(_ field: FieldDefinition) -> UInt8 { field.baseType & 0x1F }

        func enumeration(_ field: FieldDefinition, at offset: Int) -> UInt8? {
            guard field.size == 1, base(field) == BaseType.enumeration, bytes[offset] != 0xFF else { return nil }
            return bytes[offset]
        }

        func uint8(_ field: FieldDefinition, at offset: Int) -> UInt8? {
            guard field.size == 1, base(field) == BaseType.uint8, bytes[offset] != 0xFF else { return nil }
            return bytes[offset]
        }

        func uint16(_ field: FieldDefinition, at offset: Int) -> UInt16? {
            guard field.size == 2, base(field) == BaseType.uint16 else { return nil }
            let raw = FITAdapter.readUInt16(bytes, at: offset, bigEndian: bigEndian)
            return raw == 0xFFFF ? nil : raw
        }

        func uint32(_ field: FieldDefinition, at offset: Int) -> UInt32? {
            guard field.size == 4, base(field) == BaseType.uint32 else { return nil }
            let raw = FITAdapter.readUInt32(bytes, at: offset, bigEndian: bigEndian)
            return raw == 0xFFFF_FFFF ? nil : raw
        }

        func sint32(_ field: FieldDefinition, at offset: Int) -> Int32? {
            guard field.size == 4, base(field) == BaseType.sint32 else { return nil }
            let raw = FITAdapter.readInt32(bytes, at: offset, bigEndian: bigEndian)
            return raw == Int32.max ? nil : raw
        }
    }

    // MARK: - Byte Readers

    fileprivate static func readUInt16(_ bytes: UnsafeRawBufferPointer, at offset: Int, bigEndian: Bool) -> UInt16 {
        let b0 = UInt16(bytes[offset])
        let b1 = UInt16(bytes[offset + 1])
        return bigEndian ? (b0 << 8) | b1 : b0 | (b1 << 8)
    }

    fileprivate static func readUInt32(_ bytes: UnsafeRawBufferPointer, at offset: Int, bigEndian: Bool) -> UInt32 {
        let b0 = UInt32(bytes[offset])
        let b1 = UInt32(bytes[offset + 1])
        let b2 = UInt32(bytes[offset + 2])
        let b3 = UInt32(bytes[offset + 3])
        return bigEndian
            ? (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            : b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    fileprivate static func readInt32(_ bytes: UnsafeRawBufferPointer, at offset: Int, bigEndian: Bool) -> Int32 {
        Int32(bitPattern: readUInt32(bytes, at: offset, bigEndian: bigEndian))
    }
}
