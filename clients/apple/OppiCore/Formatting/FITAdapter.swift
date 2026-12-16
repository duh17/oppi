import Foundation

/// Minimal Garmin FIT binary activity decoder → GeoJSON FeatureCollection.
///
/// Decodes FIT 12- and 14-byte file headers (including chained FIT sections),
/// normal and compressed-timestamp record headers, little- and big-endian
/// definition messages (safely skipping developer-data fields), and `record`
/// (global message 20) data messages into the same GeoJSON shape `GPXAdapter`,
/// `KMLAdapter`, and `TCXAdapter` emit, so `GeoJSONMapView`, `GeoActivityStats`,
/// and `GeoJSONLinkedFeatures` work unchanged.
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

    private static let recordGlobalMessageNumber: UInt16 = 20

    /// FIT profile base type numbers (low 5 bits of `baseType` byte).
    private enum BaseType {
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

        let decoded: Result<[[GeoTrackPoint]], FormatAdapterFailure> = data.withUnsafeBytes { buffer in
            do throws(FormatAdapterFailure) {
                return .success(try decodeSections(buffer))
            } catch {
                return .failure(error)
            }
        }
        let segments = try decoded.get()

        var features: [[String: Any]] = []
        if let feature = GeoTrackGeoJSON.trackFeature(segments: segments, properties: [:]) {
            features.append(feature)
        }
        return try GeoTrackGeoJSON.encodeFeatureCollection(features)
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

    private static func decodeSections(_ bytes: UnsafeRawBufferPointer) throws(FormatAdapterFailure) -> [[GeoTrackPoint]] {
        let count = bytes.count
        var offset = 0
        var sectionCount = 0
        var totalMessages = 0
        var totalPoints = 0
        var segments: [[GeoTrackPoint]] = []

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

            let points = try decodeDataSection(
                bytes,
                start: dataStart,
                end: dataEnd,
                totalMessages: &totalMessages,
                totalPoints: &totalPoints
            )
            if !points.isEmpty {
                segments.append(points)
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

        return segments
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
        totalMessages: inout Int,
        totalPoints: inout Int
    ) throws(FormatAdapterFailure) -> [GeoTrackPoint] {
        var cursor = start
        var definitions = [MessageDefinition?](repeating: nil, count: 16)
        var lastTimestamp: UInt32?
        var points: [GeoTrackPoint] = []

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
                    points: &points,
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
                    points: &points,
                    totalPoints: &totalPoints
                )
            }
        }

        return points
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
        points: inout [GeoTrackPoint],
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

        if definition.globalMessageNumber != recordGlobalMessageNumber {
            // Track field 253 timestamps on non-record messages (e.g. event, lap) so
            // subsequent compressed-timestamp headers keep the right reference.
            var fieldOffset = messageStart
            for field in definition.fields {
                if field.number == 253, field.size == 4, (field.baseType & 0x1F) == BaseType.uint32 {
                    let raw = readUInt32(bytes, at: fieldOffset, bigEndian: definition.isBigEndian)
                    if raw != 0xFFFF_FFFF {
                        lastTimestamp = raw
                    }
                }
                fieldOffset += field.size
            }
            return
        }

        var timestamp = compressedTimestamp
        var latSemicircles: Int32?
        var lonSemicircles: Int32?
        var altitudeMeters: Double?
        var enhancedAltitudeMeters: Double?
        var heartRate: Double?
        var cadence: Double?
        var distanceMeters: Double?

        var fieldOffset = messageStart
        for field in definition.fields {
            defer { fieldOffset += field.size }
            let baseTypeNum = field.baseType & 0x1F
            switch field.number {
            case 253 where field.size == 4 && baseTypeNum == BaseType.uint32:
                let raw = readUInt32(bytes, at: fieldOffset, bigEndian: definition.isBigEndian)
                if raw != 0xFFFF_FFFF {
                    timestamp = raw
                    lastTimestamp = raw
                }
            case 0 where field.size == 4 && baseTypeNum == BaseType.sint32:
                let raw = readInt32(bytes, at: fieldOffset, bigEndian: definition.isBigEndian)
                if raw != Int32.max {
                    latSemicircles = raw
                }
            case 1 where field.size == 4 && baseTypeNum == BaseType.sint32:
                let raw = readInt32(bytes, at: fieldOffset, bigEndian: definition.isBigEndian)
                if raw != Int32.max {
                    lonSemicircles = raw
                }
            case 2 where field.size == 2 && baseTypeNum == BaseType.uint16:
                let raw = readUInt16(bytes, at: fieldOffset, bigEndian: definition.isBigEndian)
                if raw != 0xFFFF {
                    altitudeMeters = Double(raw) / 5.0 - 500.0
                }
            case 78 where field.size == 4 && baseTypeNum == BaseType.uint32:
                let raw = readUInt32(bytes, at: fieldOffset, bigEndian: definition.isBigEndian)
                if raw != 0xFFFF_FFFF {
                    enhancedAltitudeMeters = Double(raw) / 5.0 - 500.0
                }
            case 3 where field.size == 1 && baseTypeNum == BaseType.uint8:
                let raw = bytes[fieldOffset]
                if raw != 0xFF, raw > 0 {
                    heartRate = Double(raw)
                }
            case 4 where field.size == 1 && baseTypeNum == BaseType.uint8:
                let raw = bytes[fieldOffset]
                if raw != 0xFF, raw > 0 {
                    cadence = Double(raw)
                }
            case 5 where field.size == 4 && baseTypeNum == BaseType.uint32:
                let raw = readUInt32(bytes, at: fieldOffset, bigEndian: definition.isBigEndian)
                if raw != 0xFFFF_FFFF {
                    distanceMeters = Double(raw) / 100.0
                }
            default:
                break
            }
        }

        guard let latRaw = latSemicircles,
              let lonRaw = lonSemicircles,
              totalPoints < maxTrackPoints else {
            return
        }

        let latitude = Double(latRaw) * semicirclesToDegrees
        let longitude = Double(lonRaw) * semicirclesToDegrees
        let isoTime = timestamp.map { value in
            GeoTrackGeoJSON.iso8601String(from: Date(timeIntervalSince1970: fitEpochUnixSeconds + Double(value)))
        }
        let point = GeoTrackPoint(
            latitude: latitude,
            longitude: longitude,
            elevationMeters: enhancedAltitudeMeters ?? altitudeMeters,
            timestamp: isoTime,
            heartRate: heartRate,
            cadence: cadence,
            distanceMeters: distanceMeters
        )
        if point.isValidCoordinate {
            points.append(point)
            totalPoints += 1
        }
    }

    // MARK: - Byte Readers

    private static func readUInt16(_ bytes: UnsafeRawBufferPointer, at offset: Int, bigEndian: Bool) -> UInt16 {
        let b0 = UInt16(bytes[offset])
        let b1 = UInt16(bytes[offset + 1])
        return bigEndian ? (b0 << 8) | b1 : b0 | (b1 << 8)
    }

    private static func readUInt32(_ bytes: UnsafeRawBufferPointer, at offset: Int, bigEndian: Bool) -> UInt32 {
        let b0 = UInt32(bytes[offset])
        let b1 = UInt32(bytes[offset + 1])
        let b2 = UInt32(bytes[offset + 2])
        let b3 = UInt32(bytes[offset + 3])
        return bigEndian
            ? (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            : b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    private static func readInt32(_ bytes: UnsafeRawBufferPointer, at offset: Int, bigEndian: Bool) -> Int32 {
        Int32(bitPattern: readUInt32(bytes, at: offset, bigEndian: bigEndian))
    }
}
