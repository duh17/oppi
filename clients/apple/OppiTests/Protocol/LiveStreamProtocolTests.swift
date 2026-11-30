import CoreMedia
import Foundation
import Testing
import VideoToolbox
@testable import Oppi

/// `protocol/live-streams.json`: the lane's control frames and media frames, as the server's relay
/// writes them (`server/tests/live-streams-fixtures.ts`). Its media are the first frames of two
/// real ffmpeg publishes, H.264 and HEVC, so this side decodes what the relay really sends, down
/// to VideoToolbox.
@Suite("Live stream protocol contract")
@MainActor
struct LiveStreamProtocolTests {
    private struct Fixture: Decodable {
        struct Media: Decodable {
            struct Header: Decodable {
                let codec: String
                let keyframe: Bool
                let config: Bool
                let sequence: UInt32
                let serverTimeMs: UInt64
                let dts: UInt32
                let cts: Int32
            }

            let header: Header
            let payloadHex: String
            let frameHex: String
        }

        struct HTTP: Decodable {
            let deviceList: LiveStreamList
            let paused: Paused

            struct Paused: Decodable { let stream: LiveStreamSummary }
        }

        let http: HTTP
        let control: [JSONValue]
        let media: [Media]
    }

    private static func fixture() throws -> Fixture {
        try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("live-streams.json"))
    }

    @Test func everyControlFrameDecodes() throws {
        let decoded = try Self.fixture().control.map {
            try JSONDecoder().decode(LiveStreamServerMessage.self, from: JSONEncoder().encode($0))
        }
        #expect(decoded == [
            .hello(name: "sim", live: true, paused: false),
            .hello(name: "desk", live: false, paused: false),
            .hello(name: "browser", live: false, paused: true),
            .state(live: false, paused: false),
            .state(live: true, paused: false),
            .state(live: false, paused: true),
            .ended(.removed),
            .ended(.off),
        ])
    }

    /// A device's stream list and its answer to a pause: states, never a publish URL.
    @Test func aDevicesListAndPauseAnswerDecode() throws {
        let http = try Self.fixture().http
        #expect(http.deviceList.streams.map(\.stateWords) == ["Live", "Not live", "Stopped"])
        #expect(http.paused.stream == LiveStreamSummary(name: "sim", live: false, paused: true, viewers: 1))
    }

    /// Who added each stream and who started its publish, as the server names them.
    @Test func aDevicesListSaysWhoStartedEachStream() throws {
        let streams = try Self.fixture().http.deviceList.streams
        let session = LiveStreamOrigin(
            kind: .session,
            sessionId: "2f8c1b7e-5d4a-4e3b-9c2d-1a0b9c8d7e6f",
            sessionName: "Simulator QA",
            agentName: "Tester"
        )
        #expect(streams.map(\.origin) == [
            LiveStreamOrigin(kind: .owner),
            nil,
            LiveStreamOrigin(kind: .plugin, sessionId: "7a6b5c4d-3e2f-4a1b-8c9d-0e1f2a3b4c5d"),
        ])
        #expect(streams.map(\.publisher) == [session, nil, nil])
    }

    @Test func everyFrameHeaderReadsBackWithItsPayload() throws {
        for media in try Self.fixture().media {
            let frame = Data(hexString: media.frameHex)
            let header = try #require(LiveStreamFrameHeader.parse(frame))
            #expect(header.codec.rawValue == media.header.codec)
            #expect(header.keyframe == media.header.keyframe)
            #expect(header.config == media.header.config)
            #expect(header.sequence == media.header.sequence)
            #expect(header.serverTimeMs == media.header.serverTimeMs)
            #expect(header.dts == media.header.dts)
            #expect(header.cts == media.header.cts)
            #expect(Data(frame[(frame.startIndex + header.payloadOffset)...]) == Data(hexString: media.payloadHex))
        }
        // A newer wire version is not read as this one.
        var newer = Data(hexString: try #require(try Self.fixture().media.first).frameHex)
        newer[0] = 2
        #expect(LiveStreamFrameHeader.parse(newer) == nil)
    }

    /// The relay's configuration, keyframe and P-frame of each stream decode in order. The P-frame
    /// is the one that fails when a sample does not say it depends on others.
    @Test(arguments: ["h264", "hevc"])
    func theRelaysFramesDecode(codec: String) throws {
        let decoder = LiveStreamDecoder()
        var samples: [CMSampleBuffer] = []
        for media in try Self.fixture().media where media.header.codec == codec && media.header.sequence < 2 {
            let frame = Data(hexString: media.frameHex)
            let header = try #require(LiveStreamFrameHeader.parse(frame))
            let payload = frame[(frame.startIndex + header.payloadOffset)...]
            if header.config {
                #expect(decoder.configure(codec: header.codec, record: payload))
            } else {
                samples.append(try #require(decoder.sampleBuffer(header: header, payload: payload)))
            }
        }
        #expect(decoder.dimensions == CGSize(width: 64, height: 64))
        #expect(samples.count == 2)
        #expect(try Self.decodedFrames(samples, format: try #require(decoder.format)) == 2)
    }

    @Test func aPFrameBeforeAnyKeyframeIsNotShown() throws {
        let decoder = LiveStreamDecoder()
        let media = try Self.fixture().media.filter { $0.header.codec == "h264" }
        for item in media {
            let frame = Data(hexString: item.frameHex)
            let header = try #require(LiveStreamFrameHeader.parse(frame))
            let payload = frame[(frame.startIndex + header.payloadOffset)...]
            if header.config {
                decoder.configure(codec: header.codec, record: payload)
            } else if !header.keyframe {
                #expect(decoder.sampleBuffer(header: header, payload: payload) == nil)
            }
        }
    }

    /// Decodes `samples` in order with VideoToolbox and counts the pictures it made.
    private static func decodedFrames(_ samples: [CMSampleBuffer], format: CMVideoFormatDescription) throws -> Int {
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: nil,
            outputCallback: nil,
            decompressionSessionOut: &created
        )
        let session = try #require(created, "VTDecompressionSessionCreate failed: \(status)")
        defer { VTDecompressionSessionInvalidate(session) }
        let pictures = DecodedPictures()
        for sample in samples {
            var info = VTDecodeInfoFlags()
            let decode = VTDecompressionSessionDecodeFrame(
                session, sampleBuffer: sample, flags: [], infoFlagsOut: &info
            ) { status, _, image, _, _ in
                if status == noErr, image != nil { pictures.add() }
            }
            #expect(decode == noErr)
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        return pictures.count
    }
}

private final class DecodedPictures: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }

    func add() {
        lock.withLock { value += 1 }
    }
}

private extension Data {
    init(hexString: String) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hexString.utf8.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            bytes.append(UInt8(hexString[index ..< next], radix: 16) ?? 0)
            index = next
        }
        self.init(bytes)
    }
}
