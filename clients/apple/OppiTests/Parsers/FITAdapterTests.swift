import Foundation
import Testing
@testable import Oppi

@Suite("FIT binary adapter")
struct FITAdapterTests {
    // MARK: - Minimal FIT binary encoder for synthetic test payloads

    private struct TestFITEncoder {
        private var records = Data()

        struct FieldDef {
            let number: UInt8
            let size: UInt8
            let baseType: UInt8
        }

        mutating func writeDefinition(
            localType: UInt8,
            globalMessageNumber: UInt16,
            bigEndian: Bool = false,
            fields: [FieldDef],
            developerFieldSizes: [UInt8] = []
        ) {
            let devFlag: UInt8 = developerFieldSizes.isEmpty ? 0x00 : 0x20
            records.append(0x40 | devFlag | (localType & 0x0F))
            records.append(0x00) // reserved
            records.append(bigEndian ? 0x01 : 0x00)
            appendU16(globalMessageNumber, bigEndian: bigEndian)
            records.append(UInt8(fields.count))
            for field in fields {
                records.append(field.number)
                records.append(field.size)
                records.append(field.baseType)
            }
            if !developerFieldSizes.isEmpty {
                records.append(UInt8(developerFieldSizes.count))
                for (idx, size) in developerFieldSizes.enumerated() {
                    records.append(UInt8(idx)) // field number
                    records.append(size)
                    records.append(0) // developer data index
                }
            }
        }

        mutating func writeDataHeader(localType: UInt8) {
            records.append(localType & 0x0F)
        }

        mutating func writeCompressedTimestampHeader(localType: UInt8, timeOffset: UInt8) {
            records.append(0x80 | ((localType & 0x03) << 5) | (timeOffset & 0x1F))
        }

        mutating func appendU8(_ value: UInt8) {
            records.append(value)
        }

        mutating func appendU16(_ value: UInt16, bigEndian: Bool = false) {
            if bigEndian {
                records.append(UInt8((value >> 8) & 0xFF))
                records.append(UInt8(value & 0xFF))
            } else {
                records.append(UInt8(value & 0xFF))
                records.append(UInt8((value >> 8) & 0xFF))
            }
        }

        mutating func appendU32(_ value: UInt32, bigEndian: Bool = false) {
            if bigEndian {
                records.append(UInt8((value >> 24) & 0xFF))
                records.append(UInt8((value >> 16) & 0xFF))
                records.append(UInt8((value >> 8) & 0xFF))
                records.append(UInt8(value & 0xFF))
            } else {
                records.append(UInt8(value & 0xFF))
                records.append(UInt8((value >> 8) & 0xFF))
                records.append(UInt8((value >> 16) & 0xFF))
                records.append(UInt8((value >> 24) & 0xFF))
            }
        }

        mutating func appendI32(_ value: Int32, bigEndian: Bool = false) {
            appendU32(UInt32(bitPattern: value), bigEndian: bigEndian)
        }

        mutating func appendBytes(_ bytes: [UInt8]) {
            records.append(contentsOf: bytes)
        }

        func finish(headerSize: UInt8 = 14, includeFileCRC: Bool = true) -> Data {
            var file = Data()
            file.append(headerSize)
            file.append(headerSize == 12 ? 0x10 : 0x20) // protocol version
            file.append(contentsOf: [0x3E, 0x08]) // profile version 2110 LE
            let dataSize = UInt32(records.count)
            file.append(UInt8(dataSize & 0xFF))
            file.append(UInt8((dataSize >> 8) & 0xFF))
            file.append(UInt8((dataSize >> 16) & 0xFF))
            file.append(UInt8((dataSize >> 24) & 0xFF))
            file.append(contentsOf: [0x2E, 0x46, 0x49, 0x54]) // ".FIT"
            if headerSize == 14 {
                file.append(contentsOf: [0x00, 0x00]) // header CRC
            }
            file.append(records)
            if includeFileCRC {
                file.append(contentsOf: [0x00, 0x00])
            }
            return file
        }

        static func semicircles(_ degrees: Double) -> Int32 {
            Int32((degrees * (2_147_483_648.0 / 180.0)).rounded())
        }

        static func fitTimestamp(unixSeconds: TimeInterval) -> UInt32 {
            UInt32((unixSeconds - FITAdapter.fitEpochUnixSeconds).rounded())
        }
    }

    // MARK: - Format table & registry resolution

    @Test func fitResolvesInFormatTableAndRegistry() throws {
        #expect(FileKind.detect(from: "morning.fit") == .fit)
        #expect(FileKind.detect(from: "TRAIL.FIT") == .fit)
        #expect(FileKind.fit.displayLabel == "FIT")
        #expect(FileKind.fit.previewCategory == .binary)
        #expect(FileKind.fit.syntaxLanguage == nil)

        let format = ContentFormat(path: "runs/morning.fit")
        #expect(format.family == .geo)
        #expect(format.id == .fit)
        #expect(RendererRegistry.fileRenderer(for: format) == GeoFileRenderer.self)

        let row = FileKindTable.row(for: .fit)
        #expect(row.isLinked)
        #expect(row.fences.isEmpty)
        #expect(MarkdownDataKind(row: row) == .fit)
        #expect(MarkdownDataKind(fence: "fit") == nil)
        #expect(MarkdownDataKind.fit.presentation == .map(.fit))

        let adapter = try #require(FormatAdapters.geo(for: .fit))
        let isBinary = adapter.isBinary
        #expect(isBinary)
    }

    // MARK: - Header variants & field decoding

    @Test func decodes12ByteAnd14ByteHeadersWithRecordFields() throws {
        let startUnix: TimeInterval = 1_791_815_400 // 2026-10-12T14:30:00Z
        var encoder = TestFITEncoder()
        encoder.writeDefinition(
            localType: 0,
            globalMessageNumber: 20,
            fields: [
                .init(number: 253, size: 4, baseType: 0x86), // timestamp
                .init(number: 0, size: 4, baseType: 0x85), // position_lat
                .init(number: 1, size: 4, baseType: 0x85), // position_long
                .init(number: 2, size: 2, baseType: 0x84), // altitude
                .init(number: 78, size: 4, baseType: 0x86), // enhanced_altitude
                .init(number: 5, size: 4, baseType: 0x86), // distance
                .init(number: 3, size: 1, baseType: 0x02), // heart_rate
            ]
        )

        // Point 1: both altitude (100 m) and enhanced_altitude (120 m) → enhanced_altitude wins.
        encoder.writeDataHeader(localType: 0)
        encoder.appendU32(TestFITEncoder.fitTimestamp(unixSeconds: startUnix))
        encoder.appendI32(TestFITEncoder.semicircles(45.5200))
        encoder.appendI32(TestFITEncoder.semicircles(-122.6700))
        encoder.appendU16(UInt16((100.0 + 500.0) * 5.0))
        encoder.appendU32(UInt32((120.0 + 500.0) * 5.0))
        encoder.appendU32(0) // 0.00 m
        encoder.appendU8(144)

        // Point 2: enhanced_altitude invalid (0xFFFFFFFF) → falls back to altitude (135 m).
        encoder.writeDataHeader(localType: 0)
        encoder.appendU32(TestFITEncoder.fitTimestamp(unixSeconds: startUnix + 60))
        encoder.appendI32(TestFITEncoder.semicircles(45.5220))
        encoder.appendI32(TestFITEncoder.semicircles(-122.6700))
        encoder.appendU16(UInt16((135.0 + 500.0) * 5.0))
        encoder.appendU32(0xFFFF_FFFF)
        encoder.appendU32(22_240) // 222.40 m
        encoder.appendU8(152)

        let fit12 = encoder.finish(headerSize: 12)
        let fit14 = encoder.finish(headerSize: 14)

        let geo12 = try FITAdapter.adapt(fit12)
        let geo14 = try FITAdapter.adapt(fit14)
        #expect(geo12 == geo14, "12-byte and 14-byte FIT headers with identical records must produce identical GeoJSON")

        let root = try #require(JSONSerialization.jsonObject(with: geo14) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        #expect(features.count == 1)

        let geom = try #require(features[0]["geometry"] as? [String: Any])
        #expect(geom["type"] as? String == "LineString")
        let coords = try #require(geom["coordinates"] as? [[Double]])
        #expect(coords.count == 2)
        #expect(abs(coords[0][0] - (-122.6700)) < 1e-6)
        #expect(abs(coords[0][1] - 45.5200) < 1e-6)
        #expect(abs(coords[0][2] - 120.0) < 0.01)
        #expect(abs(coords[1][2] - 135.0) < 0.01)

        let props = try #require(features[0]["properties"] as? [String: Any])
        let coordProps = try #require(props["coordinateProperties"] as? [String: Any])
        #expect(coordProps["times"] as? [String] == ["2026-10-12T14:30:00Z", "2026-10-12T14:31:00Z"])
        #expect(coordProps["heartRates"] as? [Double] == [144, 152])
        #expect(coordProps["distances"] as? [Double] == [0.0, 222.4])

        let linked = try #require(GeoJSONLinkedFeatures.read(geo14))
        #expect(linked.coordinates.count == 2)
    }

    // MARK: - Laps, session, and records without positions

    /// A run of `count` records a minute apart, 200 m each, with heart rate,
    /// cadence, power and speed, then `laps` lap messages (`nil` fields left
    /// out of a lap's definition) and a running session.
    private static func lapActivity(
        count: Int,
        positions: Bool = true,
        laps: [(startMinute: Int, endMinute: Int, distanceMeters: Double?, heartRate: UInt8?)]
    ) -> Data {
        let startUnix: TimeInterval = 1_791_815_400
        var encoder = TestFITEncoder()
        var fields: [TestFITEncoder.FieldDef] = [
            .init(number: 253, size: 4, baseType: 0x86),
            .init(number: 5, size: 4, baseType: 0x86), // distance
            .init(number: 3, size: 1, baseType: 0x02), // heart_rate
            .init(number: 4, size: 1, baseType: 0x02), // cadence
            .init(number: 7, size: 2, baseType: 0x84), // power
            .init(number: 6, size: 2, baseType: 0x84), // speed
        ]
        if positions {
            fields += [.init(number: 0, size: 4, baseType: 0x85), .init(number: 1, size: 4, baseType: 0x85)]
        }
        encoder.writeDefinition(localType: 0, globalMessageNumber: 20, fields: fields)
        for index in 0 ..< count {
            encoder.writeDataHeader(localType: 0)
            encoder.appendU32(TestFITEncoder.fitTimestamp(unixSeconds: startUnix + Double(index * 60)))
            encoder.appendU32(UInt32(index * 20_000))
            encoder.appendU8(UInt8(140 + index))
            encoder.appendU8(85)
            encoder.appendU16(UInt16(240 + index))
            encoder.appendU16(3_333) // 3.333 m/s
            if positions {
                encoder.appendI32(TestFITEncoder.semicircles(45.5 + Double(index) * 200 / 111_195))
                encoder.appendI32(TestFITEncoder.semicircles(-122.65))
            }
        }
        for (local, lap) in laps.enumerated() {
            var lapFields: [TestFITEncoder.FieldDef] = [
                .init(number: 253, size: 4, baseType: 0x86),
                .init(number: 2, size: 4, baseType: 0x86),
                .init(number: 8, size: 4, baseType: 0x86),
            ]
            if lap.distanceMeters != nil { lapFields.append(.init(number: 9, size: 4, baseType: 0x86)) }
            if lap.heartRate != nil { lapFields.append(.init(number: 15, size: 1, baseType: 0x02)) }
            let localType = UInt8(1 + local % 2)
            encoder.writeDefinition(localType: localType, globalMessageNumber: 19, fields: lapFields)
            encoder.writeDataHeader(localType: localType)
            encoder.appendU32(TestFITEncoder.fitTimestamp(unixSeconds: startUnix + Double(lap.endMinute * 60)))
            encoder.appendU32(TestFITEncoder.fitTimestamp(unixSeconds: startUnix + Double(lap.startMinute * 60)))
            encoder.appendU32(UInt32((lap.endMinute - lap.startMinute) * 60_000))
            if let distance = lap.distanceMeters { encoder.appendU32(UInt32(distance * 100)) }
            if let heartRate = lap.heartRate { encoder.appendU8(heartRate) }
        }
        encoder.writeDefinition(localType: 3, globalMessageNumber: 18, fields: [.init(number: 5, size: 1, baseType: 0x00)])
        encoder.writeDataHeader(localType: 3)
        encoder.appendU8(1) // running
        return encoder.finish()
    }

    private static func firstFeature(_ geoJSON: Data) throws -> [String: Any] {
        let root = try #require(JSONSerialization.jsonObject(with: geoJSON) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        return try #require(features.first)
    }

    @Test func decodesLapMessagesSportAndEachRecordsLap() throws {
        let geoJSON = try FITAdapter.adapt(Self.lapActivity(count: 6, laps: [
            (startMinute: 0, endMinute: 3, distanceMeters: 600, heartRate: 142),
            (startMinute: 3, endMinute: 5, distanceMeters: nil, heartRate: nil),
        ]))
        let feature = try Self.firstFeature(geoJSON)
        let props = try #require(feature["properties"] as? [String: Any])
        #expect(props["sport"] as? String == "running")
        let laps = try #require(props["laps"] as? [[String: Any]])
        #expect(laps.count == 2)
        #expect(laps[0]["startTime"] as? String == "2026-10-12T14:30:00Z")
        #expect(laps[0]["timerSeconds"] as? Double == 180)
        #expect(laps[0]["distanceMeters"] as? Double == 600)
        #expect(laps[0]["averageHeartRate"] as? Double == 142)
        // Fields a lap leaves out stay out.
        #expect(laps[1]["distanceMeters"] == nil)
        #expect(laps[1]["averageHeartRate"] == nil)

        let coordProps = try #require(props["coordinateProperties"] as? [String: Any])
        #expect(coordProps["lap"] as? [Int] == [1, 1, 1, 2, 2, 2])
        #expect(coordProps["powers"] as? [Double] == [240, 241, 242, 243, 244, 245])
        #expect(coordProps["speeds"] as? [Double] == Array(repeating: 3.333, count: 6))
        #expect(coordProps["cadences"] as? [Double] == Array(repeating: 85, count: 6))

        // The viewer fills a lap's missing values from its own samples.
        let activity = try #require(GeoActivity.read(geoJSON))
        let resolved = activity.tableLaps
        #expect(resolved.count == 2)
        #expect(resolved[0].distanceMeters == 600)
        #expect(abs((resolved[1].distanceMeters ?? 0) - 400) < 0.01)
        #expect(resolved[1].averageHeartRate == 144)
        #expect(resolved[1].durationSeconds == 120)
        // Running cadence is per leg; the viewer reads steps per minute.
        #expect(activity.averageCadence == 170)
    }

    @Test func fileWithNoOrOneLapHasNoLapsTable() throws {
        let none = try FITAdapter.adapt(Self.lapActivity(count: 4, laps: []))
        let noneProps = try #require(try Self.firstFeature(none)["properties"] as? [String: Any])
        #expect(noneProps["laps"] == nil)
        #expect((noneProps["coordinateProperties"] as? [String: Any])?["lap"] == nil)
        let noLaps = try #require(GeoActivity.read(none))
        #expect(noLaps.laps.isEmpty)
        #expect(noLaps.lapsTable(locale: Locale(identifier: "en_US")) == nil)

        let one = try FITAdapter.adapt(Self.lapActivity(count: 4, laps: [(0, 3, 600, 141)]))
        let oneLap = try #require(GeoActivity.read(one))
        #expect(oneLap.laps.count == 1)
        // One lap is the whole activity: no table, and no lap column to link.
        #expect(oneLap.lapsTable(locale: Locale(identifier: "en_US")) == nil)
        #expect(oneLap.linkColumns(locale: Locale(identifier: "en_US"))["lap"] == nil)
    }

    @Test func recordsWithoutPositionsBecomeAnActivityWithoutAMap() throws {
        let fitData = Self.lapActivity(count: 6, positions: false, laps: [(0, 3, 600, 142), (3, 5, 400, 146)])
        let geoJSON = try FITAdapter.adapt(fitData)
        let feature = try Self.firstFeature(geoJSON)
        #expect(feature["geometry"] is NSNull)

        // Nothing to draw on a map…
        let map = GeoJSONMapModel.load(GeoJSONViewerPlan.parsing(data: fitData, as: .fit))
        #expect(map.failure == .noCoordinates)

        // …but distance, pace and laps from the device's own distance.
        let activity = try #require(GeoActivity.read(geoJSON))
        #expect(!activity.hasPositions)
        let stats = try #require(activity.stats)
        #expect(abs(stats.distanceMeters - 1_000) < 0.01)
        #expect(stats.totalClimbMeters == nil)
        #expect(activity.tableLaps.count == 2)
        let charts = activity.charts(locale: Locale(identifier: "en_US"), colors: [:]).map(\.metric)
        #expect(charts == [.pace, .heartRate, .cadence, .power])
    }

    // MARK: - Compressed timestamp headers

    @Test func decodesCompressedTimestampsIncluding5BitRollover() throws {
        // Choose a base FIT timestamp whose low 5 bits are 28 (0x1C), so:
        //   offset 30 (0x1E) >= 28 → +2 s (no rollover)
        //   offset  3 (0x03) <  30 → +5 s (5-bit rollover: 30 -> 32 + 3 = 35, delta +5 s)
        let refFitTimestamp: UInt32 = 1_160_749_788 // 0x4530_27DC, low 5 bits = 28
        var encoder = TestFITEncoder()

        // Non-record event message (global 21) sets the reference timestamp via field 253.
        encoder.writeDefinition(
            localType: 0,
            globalMessageNumber: 21,
            fields: [
                .init(number: 253, size: 4, baseType: 0x86),
                .init(number: 0, size: 1, baseType: 0x00),
            ]
        )
        encoder.writeDataHeader(localType: 0)
        encoder.appendU32(refFitTimestamp)
        encoder.appendU8(0) // timer event

        // Record definition (local 1) with NO explicit timestamp field: relies on compressed headers.
        encoder.writeDefinition(
            localType: 1,
            globalMessageNumber: 20,
            fields: [
                .init(number: 0, size: 4, baseType: 0x85),
                .init(number: 1, size: 4, baseType: 0x85),
            ]
        )

        // Record 1: compressed offset = 30 (+2 s from ref)
        encoder.writeCompressedTimestampHeader(localType: 1, timeOffset: 30)
        encoder.appendI32(TestFITEncoder.semicircles(45.500))
        encoder.appendI32(TestFITEncoder.semicircles(-122.600))

        // Record 2: compressed offset = 3 (rolls over 5-bit counter: +5 s from Record 1, +7 s from ref)
        encoder.writeCompressedTimestampHeader(localType: 1, timeOffset: 3)
        encoder.appendI32(TestFITEncoder.semicircles(45.501))
        encoder.appendI32(TestFITEncoder.semicircles(-122.600))

        let geo = try FITAdapter.adapt(encoder.finish())
        let root = try #require(JSONSerialization.jsonObject(with: geo) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        let props = try #require(features[0]["properties"] as? [String: Any])
        let coordProps = try #require(props["coordinateProperties"] as? [String: Any])
        let times = try #require(coordProps["times"] as? [String])

        let expected1 = GeoTrackGeoJSON.iso8601String(
            from: Date(timeIntervalSince1970: FITAdapter.fitEpochUnixSeconds + Double(refFitTimestamp + 2))
        )
        let expected2 = GeoTrackGeoJSON.iso8601String(
            from: Date(timeIntervalSince1970: FITAdapter.fitEpochUnixSeconds + Double(refFitTimestamp + 7))
        )
        #expect(times == [expected1, expected2])
    }

    // MARK: - Invalid sentinels

    @Test func treatsInvalidValuesAsMissing() throws {
        let startUnix: TimeInterval = 1_791_815_400
        var encoder = TestFITEncoder()
        encoder.writeDefinition(
            localType: 0,
            globalMessageNumber: 20,
            fields: [
                .init(number: 253, size: 4, baseType: 0x86),
                .init(number: 0, size: 4, baseType: 0x85),
                .init(number: 1, size: 4, baseType: 0x85),
                .init(number: 2, size: 2, baseType: 0x84),
                .init(number: 5, size: 4, baseType: 0x86),
                .init(number: 3, size: 1, baseType: 0x02),
            ]
        )

        // Point 0: invalid position_lat (0x7FFFFFFF) → skipped completely.
        encoder.writeDataHeader(localType: 0)
        encoder.appendU32(TestFITEncoder.fitTimestamp(unixSeconds: startUnix))
        encoder.appendI32(Int32.max)
        encoder.appendI32(TestFITEncoder.semicircles(-122.67))
        encoder.appendU16(3000)
        encoder.appendU32(0)
        encoder.appendU8(130)

        // Point 1: valid coords, invalid altitude (0xFFFF), distance (0xFFFFFFFF), HR (0xFF).
        encoder.writeDataHeader(localType: 0)
        encoder.appendU32(TestFITEncoder.fitTimestamp(unixSeconds: startUnix + 10))
        encoder.appendI32(TestFITEncoder.semicircles(45.52))
        encoder.appendI32(TestFITEncoder.semicircles(-122.67))
        encoder.appendU16(0xFFFF)
        encoder.appendU32(0xFFFF_FFFF)
        encoder.appendU8(0xFF)

        // Point 2: valid coords, invalid timestamp (0xFFFFFFFF), valid HR.
        encoder.writeDataHeader(localType: 0)
        encoder.appendU32(0xFFFF_FFFF)
        encoder.appendI32(TestFITEncoder.semicircles(45.53))
        encoder.appendI32(TestFITEncoder.semicircles(-122.67))
        encoder.appendU16(0xFFFF)
        encoder.appendU32(0xFFFF_FFFF)
        encoder.appendU8(150)

        let geo = try FITAdapter.adapt(encoder.finish())
        let root = try #require(JSONSerialization.jsonObject(with: geo) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        let geom = try #require(features[0]["geometry"] as? [String: Any])
        let coords = try #require(geom["coordinates"] as? [[Double]])
        #expect(coords.count == 2)
        #expect(coords[0].count == 2, "Missing elevation should emit 2D [lon, lat] position")
        #expect(coords[1].count == 2)

        let props = try #require(features[0]["properties"] as? [String: Any])
        let coordProps = try #require(props["coordinateProperties"] as? [String: Any])
        #expect(coordProps["elevation"] == nil)
        #expect(coordProps["distances"] == nil)

        let hrs = try #require(coordProps["heartRates"] as? [Any])
        #expect(hrs.count == 2)
        #expect(hrs[0] is NSNull)
        #expect((hrs[1] as? NSNumber)?.doubleValue == 150)

        let times = try #require(coordProps["times"] as? [Any])
        #expect(times.count == 2)
        #expect(times[0] as? String == "2026-10-12T14:30:10Z")
        #expect(times[1] is NSNull)
    }

    // MARK: - Little-endian & big-endian

    @Test func littleEndianAndBigEndianProduceIdenticalOutput() throws {
        func build(bigEndian: Bool) -> Data {
            var encoder = TestFITEncoder()
            encoder.writeDefinition(
                localType: 2,
                globalMessageNumber: 20,
                bigEndian: bigEndian,
                fields: [
                    .init(number: 253, size: 4, baseType: 0x86),
                    .init(number: 0, size: 4, baseType: 0x85),
                    .init(number: 1, size: 4, baseType: 0x85),
                    .init(number: 2, size: 2, baseType: 0x84),
                    .init(number: 5, size: 4, baseType: 0x86),
                    .init(number: 3, size: 1, baseType: 0x02),
                ]
            )
            let startUnix: TimeInterval = 1_791_815_400
            for index in 0 ..< 3 {
                encoder.writeDataHeader(localType: 2)
                encoder.appendU32(TestFITEncoder.fitTimestamp(unixSeconds: startUnix + Double(index * 30)), bigEndian: bigEndian)
                encoder.appendI32(TestFITEncoder.semicircles(45.50 + Double(index) * 0.002), bigEndian: bigEndian)
                encoder.appendI32(TestFITEncoder.semicircles(-122.65 - Double(index) * 0.001), bigEndian: bigEndian)
                encoder.appendU16(UInt16((50.0 + Double(index * 10) + 500.0) * 5.0), bigEndian: bigEndian)
                encoder.appendU32(UInt32(index * 25_000), bigEndian: bigEndian)
                encoder.appendU8(UInt8(145 + index * 3))
            }
            return encoder.finish()
        }

        let leGeo = try FITAdapter.adapt(build(bigEndian: false))
        let beGeo = try FITAdapter.adapt(build(bigEndian: true))
        #expect(leGeo == beGeo)
    }

    // MARK: - Developer data fields skipped safely

    @Test func skipsDeveloperDataFieldsWithoutCorruptingStream() throws {
        let startUnix: TimeInterval = 1_791_815_400
        var encoder = TestFITEncoder()
        encoder.writeDefinition(
            localType: 0,
            globalMessageNumber: 20,
            fields: [
                .init(number: 253, size: 4, baseType: 0x86),
                .init(number: 0, size: 4, baseType: 0x85),
                .init(number: 1, size: 4, baseType: 0x85),
                .init(number: 3, size: 1, baseType: 0x02),
            ],
            developerFieldSizes: [4, 2] // 6 bytes of developer payload appended per message
        )

        for index in 0 ..< 3 {
            encoder.writeDataHeader(localType: 0)
            encoder.appendU32(TestFITEncoder.fitTimestamp(unixSeconds: startUnix + Double(index * 20)))
            encoder.appendI32(TestFITEncoder.semicircles(45.51 + Double(index) * 0.001))
            encoder.appendI32(TestFITEncoder.semicircles(-122.67))
            encoder.appendU8(UInt8(148 + index))
            // Arbitrary 6-byte developer data payload (e.g. Stryd power + form power)
            encoder.appendBytes([0xDE, 0xAD, 0xBE, 0xEF, 0x12, 0x34])
        }

        let geo = try FITAdapter.adapt(encoder.finish())
        let root = try #require(JSONSerialization.jsonObject(with: geo) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        let geom = try #require(features[0]["geometry"] as? [String: Any])
        let coords = try #require(geom["coordinates"] as? [[Double]])
        #expect(coords.count == 3)

        let props = try #require(features[0]["properties"] as? [String: Any])
        let coordProps = try #require(props["coordinateProperties"] as? [String: Any])
        #expect(coordProps["heartRates"] as? [Double] == [148, 149, 150])
    }

    // MARK: - Malformed & truncated files

    @Test func rejectsMalformedAndTruncatedFilesCleanly() {
        // Empty and too short
        #expect(throws: FormatAdapterFailure.self) { try FITAdapter.adapt(Data()) }
        #expect(throws: FormatAdapterFailure.self) { try FITAdapter.adapt(Data([14, 0x20, 0, 0])) }

        // Wrong signature
        let badSig = Data([14, 0x20, 0, 0, 0, 0, 0, 0, 0x2E, 0x4E, 0x4F, 0x54, 0, 0])
        #expect(throws: FormatAdapterFailure.self) { try FITAdapter.adapt(badSig) }

        // Invalid header size (13)
        let badHeaderSize = Data([13, 0x20, 0, 0, 0, 0, 0, 0, 0x2E, 0x46, 0x49, 0x54, 0])
        #expect(throws: FormatAdapterFailure.self) { try FITAdapter.adapt(badHeaderSize) }

        // Declared dataSize exceeds buffer length
        let oversizedDataLen = Data([14, 0x20, 0, 0, 0xFF, 0x00, 0x00, 0x00, 0x2E, 0x46, 0x49, 0x54, 0, 0, 0x40])
        #expect(throws: FormatAdapterFailure.self) { try FITAdapter.adapt(oversizedDataLen) }

        // Undefined local message type in data record
        let undefinedMsg = Data([12, 0x10, 0, 0, 1, 0, 0, 0, 0x2E, 0x46, 0x49, 0x54, 0x05])
        #expect(throws: FormatAdapterFailure.self) { try FITAdapter.adapt(undefinedMsg) }

        // Truncated valid FIT at every byte boundary inside the data payload
        var encoder = TestFITEncoder()
        encoder.writeDefinition(
            localType: 0,
            globalMessageNumber: 20,
            fields: [
                .init(number: 0, size: 4, baseType: 0x85),
                .init(number: 1, size: 4, baseType: 0x85),
            ],
            developerFieldSizes: [4]
        )
        encoder.writeDataHeader(localType: 0)
        encoder.appendI32(TestFITEncoder.semicircles(45.5))
        encoder.appendI32(TestFITEncoder.semicircles(-122.6))
        encoder.appendBytes([1, 2, 3, 4])
        let full = encoder.finish(headerSize: 14, includeFileCRC: false)

        // Truncate bytes off the end: declared dataSize no longer fits.
        for cut in 1 ..< full.count {
            let truncated = full.prefix(cut)
            #expect(throws: FormatAdapterFailure.self) {
                try FITAdapter.adapt(Data(truncated))
            }
        }

        // Also test truncated records where header dataSize IS shrunk to match the cut inside the record.
        let headerLen = 14
        let payloadLen = full.count - headerLen
        for cutPayload in 1 ..< payloadLen {
            var patched = Data(full.prefix(headerLen + cutPayload))
            patched[4] = UInt8(cutPayload & 0xFF)
            patched[5] = UInt8((cutPayload >> 8) & 0xFF)
            patched[6] = 0
            patched[7] = 0
            // Valid only at exact definition boundary; every mid-definition or mid-data cut must fail cleanly.
            let definitionLen = 1 + 5 + 2 * 3 + 1 + 3 // header(1) + fixed(5) + 2 fields(6) + devCount(1) + 1 dev(3) = 16
            if cutPayload != definitionLen {
                #expect(throws: FormatAdapterFailure.self, "cutPayload=\(cutPayload)") {
                    try FITAdapter.adapt(patched)
                }
            }
        }
    }

    // MARK: - Committed synthetic 5-mile FIT fixture & stats

    @Test func committedFiveMileFixtureComputesUSAndMetricStats() throws {
        let fitData = try ProtocolFixtures.data("fixtures/formats/fit/river-loop.fit")
        let plan = GeoJSONViewerPlan.parsing(data: fitData, as: .fit)
        #expect(plan.failureReason == nil)
        let geoJSON = try #require(plan.geoJSONData)

        let map = GeoJSONMapModel.load(plan)
        #expect(map.failureReason == nil)
        #expect(!map.overlays.isEmpty)

        let stats = try #require(map.activityStats)
        #expect(stats == GeoActivityStats.compute(from: geoJSON))
        // 60-sided loop around 5-mile circle: ~8043 m (4.998 mi)
        #expect(abs(stats.distanceMeters - 8_043.0) < 25.0)
        #expect(stats.movingTimeSeconds > 2_400 && stats.movingTimeSeconds < 2_700)
        #expect((stats.totalClimbMeters ?? 0) > 25.0)
        #expect(abs((stats.averageHeartRate ?? 0) - 153.0) < 2.0)

        let us = stats.formatted(locale: Locale(identifier: "en_US"))
        #expect(us.distance == "5.00 mi")
        #expect(us.averagePace.hasSuffix("/mi"))
        #expect(us.totalClimb?.hasSuffix(" ft") == true)
        #expect(us.averageHeartRate == "153 bpm")
        #expect(us.splits.count == 5)
        #expect(us.splits.map(\.label) == ["1", "2", "3", "4", "5"])
        #expect(us.splits.allSatisfy { !$0.isPartial })

        let de = stats.formatted(locale: Locale(identifier: "de_DE"))
        #expect(de.distance == "8,04 km")
        #expect(de.averagePace.hasSuffix("/km"))
        #expect(de.totalClimb?.hasSuffix(" m") == true)
        #expect(de.splits.count == 8)
        #expect(de.splits.allSatisfy { !$0.isPartial })
    }

    // MARK: - Additional edge cases

    @Test func decodesChainedSectionsAndIgnoresTrailingNonFITBytes() throws {
        func makeSection(latBase: Double, startOffset: TimeInterval) -> Data {
            var encoder = TestFITEncoder()
            encoder.writeDefinition(
                localType: 0,
                globalMessageNumber: 20,
                fields: [
                    .init(number: 253, size: 4, baseType: 0x86),
                    .init(number: 0, size: 4, baseType: 0x85),
                    .init(number: 1, size: 4, baseType: 0x85),
                ]
            )
            let baseUnix: TimeInterval = 1_791_815_400 + startOffset
            for index in 0 ..< 2 {
                encoder.writeDataHeader(localType: 0)
                encoder.appendU32(TestFITEncoder.fitTimestamp(unixSeconds: baseUnix + Double(index * 15)))
                encoder.appendI32(TestFITEncoder.semicircles(latBase + Double(index) * 0.001))
                encoder.appendI32(TestFITEncoder.semicircles(-122.67))
            }
            return encoder.finish(headerSize: 14, includeFileCRC: true)
        }

        var chained = Data()
        chained.append(makeSection(latBase: 45.50, startOffset: 0))
        chained.append(makeSection(latBase: 45.52, startOffset: 120))
        chained.append(contentsOf: [0x01, 0x02, 0x03, 0x04, 0x05]) // trailing non-FIT bytes

        let geo = try FITAdapter.adapt(chained)
        let root = try #require(JSONSerialization.jsonObject(with: geo) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        #expect(features.count == 1)
        let geom = try #require(features[0]["geometry"] as? [String: Any])
        #expect(geom["type"] as? String == "MultiLineString")
        let segments = try #require(geom["coordinates"] as? [[[Double]]])
        #expect(segments.count == 2)
        #expect(segments[0].count == 2)
        #expect(segments[1].count == 2)
    }

    @Test func supportsLocalMessageTypeRedefinition() throws {
        var encoder = TestFITEncoder()
        // First definition on local 0: little-endian lat/lon only
        encoder.writeDefinition(
            localType: 0,
            globalMessageNumber: 20,
            bigEndian: false,
            fields: [
                .init(number: 0, size: 4, baseType: 0x85),
                .init(number: 1, size: 4, baseType: 0x85),
            ]
        )
        encoder.writeDataHeader(localType: 0)
        encoder.appendI32(TestFITEncoder.semicircles(45.50), bigEndian: false)
        encoder.appendI32(TestFITEncoder.semicircles(-122.65), bigEndian: false)

        // Redefine local 0: big-endian lat/lon + heart_rate
        encoder.writeDefinition(
            localType: 0,
            globalMessageNumber: 20,
            bigEndian: true,
            fields: [
                .init(number: 0, size: 4, baseType: 0x85),
                .init(number: 1, size: 4, baseType: 0x85),
                .init(number: 3, size: 1, baseType: 0x02),
            ]
        )
        encoder.writeDataHeader(localType: 0)
        encoder.appendI32(TestFITEncoder.semicircles(45.51), bigEndian: true)
        encoder.appendI32(TestFITEncoder.semicircles(-122.64), bigEndian: true)
        encoder.appendU8(158)

        let geo = try FITAdapter.adapt(encoder.finish())
        let root = try #require(JSONSerialization.jsonObject(with: geo) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        let geom = try #require(features[0]["geometry"] as? [String: Any])
        let coords = try #require(geom["coordinates"] as? [[Double]])
        #expect(coords.count == 2)
        #expect(abs(coords[1][1] - 45.51) < 1e-6)
        let props = try #require(features[0]["properties"] as? [String: Any])
        let coordProps = try #require(props["coordinateProperties"] as? [String: Any])
        let hrs = try #require(coordProps["heartRates"] as? [Any])
        #expect(hrs[0] is NSNull)
        #expect((hrs[1] as? NSNumber)?.doubleValue == 158)
    }

    @Test func rejectsInvalidArchitectureByte() {
        // 12-byte header + definition with architecture = 2 (invalid; must be 0 or 1)
        let payload: [UInt8] = [0x40, 0x00, 0x02, 20, 0, 0]
        var file = Data([12, 0x10, 0, 0, UInt8(payload.count), 0, 0, 0, 0x2E, 0x46, 0x49, 0x54])
        file.append(contentsOf: payload)
        #expect(throws: FormatAdapterFailure.self) {
            try FITAdapter.adapt(file)
        }
    }

    @Test func compressedTimestampWithoutReferenceOmitsTimestamp() throws {
        var encoder = TestFITEncoder()
        encoder.writeDefinition(
            localType: 0,
            globalMessageNumber: 20,
            fields: [
                .init(number: 0, size: 4, baseType: 0x85),
                .init(number: 1, size: 4, baseType: 0x85),
            ]
        )
        // Two compressed-timestamp records with no prior field-253 reference timestamp
        encoder.writeCompressedTimestampHeader(localType: 0, timeOffset: 5)
        encoder.appendI32(TestFITEncoder.semicircles(45.50))
        encoder.appendI32(TestFITEncoder.semicircles(-122.65))

        encoder.writeCompressedTimestampHeader(localType: 0, timeOffset: 10)
        encoder.appendI32(TestFITEncoder.semicircles(45.51))
        encoder.appendI32(TestFITEncoder.semicircles(-122.65))

        let geo = try FITAdapter.adapt(encoder.finish())
        let root = try #require(JSONSerialization.jsonObject(with: geo) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        #expect(features.count == 1)
        let props = try #require(features[0]["properties"] as? [String: Any])
        #expect(props["coordinateProperties"] == nil, "Must not fabricate timestamps without a prior reference")
    }

    @Test func skipsOutOfRangeCoordinatesAndHandlesZeroTrackPoints() throws {
        var encoder = TestFITEncoder()
        encoder.writeDefinition(
            localType: 0,
            globalMessageNumber: 20,
            fields: [
                .init(number: 0, size: 4, baseType: 0x85),
                .init(number: 1, size: 4, baseType: 0x85),
            ]
        )
        // Out-of-range latitude (+120°) and (-105°) → skipped cleanly
        encoder.writeDataHeader(localType: 0)
        encoder.appendI32(TestFITEncoder.semicircles(120.0))
        encoder.appendI32(TestFITEncoder.semicircles(-122.65))

        encoder.writeDataHeader(localType: 0)
        encoder.appendI32(TestFITEncoder.semicircles(-105.0))
        encoder.appendI32(TestFITEncoder.semicircles(-122.65))

        let fitData = encoder.finish()
        let geo = try FITAdapter.adapt(fitData)
        let root = try #require(JSONSerialization.jsonObject(with: geo) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        #expect(features.isEmpty)

        let map = GeoJSONMapModel.load(GeoJSONViewerPlan.parsing(data: fitData, as: .fit))
        #expect(map.failure == .noCoordinates)
    }

    @Test func ignoresFieldsWithMismatchedProfileBaseType() throws {
        let refFitTimestamp: UInt32 = 1_160_749_788 // low 5 bits = 28
        var encoder = TestFITEncoder()

        // Valid reference timestamp on global 21 (uint32 = 0x86)
        encoder.writeDefinition(
            localType: 0,
            globalMessageNumber: 21,
            fields: [.init(number: 253, size: 4, baseType: 0x86)]
        )
        encoder.writeDataHeader(localType: 0)
        encoder.appendU32(refFitTimestamp)

        // Manufacturer message (global 65280) defining field 253 as float32 (0x88) and string (0x07):
        // must NOT overwrite lastTimestamp.
        encoder.writeDefinition(
            localType: 1,
            globalMessageNumber: 65_280,
            fields: [.init(number: 253, size: 4, baseType: 0x88)]
        )
        encoder.writeDataHeader(localType: 1)
        encoder.appendU32(0x1234_5678)

        // Record message where distance (5) has wrong baseType uint32z (0x8C) and
        // heart_rate (3) has wrong baseType sint8 (0x01) → both must be skipped.
        encoder.writeDefinition(
            localType: 2,
            globalMessageNumber: 20,
            fields: [
                .init(number: 0, size: 4, baseType: 0x85),
                .init(number: 1, size: 4, baseType: 0x85),
                .init(number: 5, size: 4, baseType: 0x8C), // uint32z, not uint32 (0x86)
                .init(number: 3, size: 1, baseType: 0x01), // sint8, not uint8 (0x02)
            ]
        )

        // Compressed timestamp offset 30 (+2 s from refFitTimestamp, NOT from 0x12345678)
        encoder.writeCompressedTimestampHeader(localType: 2, timeOffset: 30)
        encoder.appendI32(TestFITEncoder.semicircles(45.50))
        encoder.appendI32(TestFITEncoder.semicircles(-122.65))
        encoder.appendU32(50_000)
        encoder.appendU8(150)

        encoder.writeCompressedTimestampHeader(localType: 2, timeOffset: 31)
        encoder.appendI32(TestFITEncoder.semicircles(45.51))
        encoder.appendI32(TestFITEncoder.semicircles(-122.65))
        encoder.appendU32(60_000)
        encoder.appendU8(155)

        let geo = try FITAdapter.adapt(encoder.finish())
        let root = try #require(JSONSerialization.jsonObject(with: geo) as? [String: Any])
        let features = try #require(root["features"] as? [[String: Any]])
        let props = try #require(features[0]["properties"] as? [String: Any])
        let coordProps = try #require(props["coordinateProperties"] as? [String: Any])
        let expected1 = GeoTrackGeoJSON.iso8601String(
            from: Date(timeIntervalSince1970: FITAdapter.fitEpochUnixSeconds + Double(refFitTimestamp + 2))
        )
        let expected2 = GeoTrackGeoJSON.iso8601String(
            from: Date(timeIntervalSince1970: FITAdapter.fitEpochUnixSeconds + Double(refFitTimestamp + 3))
        )
        #expect(coordProps["times"] as? [String] == [expected1, expected2])
        #expect(coordProps["distances"] == nil)
        #expect(coordProps["heartRates"] == nil)
    }

    @Test func embeddedLatin1GPXStillDecodesLenientlyFromData() throws {
        // GPX containing a non-UTF-8 Latin-1 byte (0xE9 = 'é') inside a waypoint name
        var gpxBytes = Data(#"<?xml version="1.0" encoding="UTF-8"?><gpx version="1.1"><wpt lat="45.52" lon="-122.67"><name>Caf"#.utf8)
        gpxBytes.append(0xE9)
        gpxBytes.append(Data(#"</name></wpt></gpx>"#.utf8))

        let plan = GeoJSONViewerPlan.parsing(data: gpxBytes, as: .gpx)
        #expect(plan.failureReason == nil)
        let map = GeoJSONMapModel.load(plan)
        #expect(map.failureReason == nil)
        #expect(map.annotations.count == 1)
    }

    @MainActor
    @Test func geoFileRendererLoadsResolvedHostSymlinkWithoutExtensionAndThrowsForUnsupportedPath() async throws {
        let fitData = try ProtocolFixtures.data("fixtures/formats/fit/river-loop.fit")
        let routes = TestURLProtocol.routeScope { request in
            let url = try #require(request.url)
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/vnd.ant.fit",
                    "X-Oppi-Resolved-Path": "/data/blobs/abc123",
                ]
            ) else {
                throw URLError(.badServerResponse)
            }
            return (fitData, response)
        }
        defer { routes.end() }

        let client = makeTestURLProtocolClient(host: "geo-file-renderer.test")
        let hostAccess = FileViewerFileAccess(
            source: .hostFile,
            serverId: "srv-fit",
            workspaceId: "",
            worktreeId: nil,
            sessionId: nil,
            workspaceRuntime: nil
        )

        // Symlink `today.fit` resolves to `/data/blobs/abc123` (no extension): must fall back to `today.fit`.
        let symlinkInput = FileRenderInput(
            api: client,
            currentAPI: { client },
            access: hostAccess,
            path: "~/runs/today.fit",
            fileName: "today.fit",
            audioPlayer: nil,
            preread: nil,
            listedSize: fitData.count,
            isCurrent: { true }
        )
        let loaded = try await GeoFileRenderer.load(symlinkInput)
        #expect(loaded != nil, "Resolved symlink without .fit extension must still load as FIT")

        // Non-geo extension must throw FormatAdapterFailure rather than returning nil (which hangs on .loading).
        let unsupportedInput = FileRenderInput(
            api: client,
            currentAPI: { client },
            access: hostAccess,
            path: "~/runs/blob.bin",
            fileName: "blob.bin",
            audioPlayer: nil,
            preread: fitData,
            listedSize: fitData.count,
            isCurrent: { true }
        )
        await #expect(throws: FormatAdapterFailure.self) {
            _ = try await GeoFileRenderer.load(unsupportedInput)
        }
    }
}
