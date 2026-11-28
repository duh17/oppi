import AVFoundation
import Foundation
import Testing
@testable import Oppi

/// One viewer's stream over scripted sockets: what it shows, and when it opens another socket.
/// A socket that drops reconnects; a stream the server ended, or refused, or this device cannot
/// decode, stays as it is until Retry; a viewer off screen holds no socket. `.timeLimit` is a
/// hang guard.
@Suite("LiveStreamPlayer", .serialized)
@MainActor
struct LiveStreamPlayerTests {
    private func makePlayer(_ sockets: ScriptedStreamSockets) -> LiveStreamPlayer {
        LiveStreamPlayer(name: "sim", open: {
            LiveStreamClient(
                url: URL(string: "wss://127.0.0.1:7749/media/v1/streams/sim")!,
                token: { "test-token" },
                renewer: nil,
                tlsCertFingerprint: nil,
                tlsServerName: nil,
                tailnetRoute: .direct,
                pingInterval: .seconds(60),
                webSocketFactory: sockets.makeTransport
            )
        })
    }

    @Test(.timeLimit(.minutes(1)))
    func aPublishShowsLiveAndItsEndSaysNotLive() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        socket.yield(#"{"type":"hello","v":1,"name":"sim","live":true}"#)
        #expect(await waitForMainActorCondition { player.phase == .waiting })
        for frame in try ScriptedStreamSockets.h264Frames() { socket.yield(frame) }
        #expect(await waitForMainActorCondition { player.phase == .live })
        #expect(player.pictureSize == CGSize(width: 64, height: 64))
        socket.yield(#"{"type":"state","live":false}"#)
        #expect(await waitForMainActorCondition { player.phase == .notLive })
        player.setActive(false)
        #expect(socket.closeCode == .goingAway)
        #expect(player.phase == .idle)
    }

    @Test(.timeLimit(.minutes(1)))
    func aDroppedSocketReconnectsAndARefusedOneDoesNot() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        player.setActive(true)
        let first = try await sockets.socket(0)
        first.close()
        #expect(await waitForMainActorCondition { player.phase == .reconnecting })
        let second = try await sockets.socket(1)
        second.close(status: 404)
        #expect(await waitForMainActorCondition { player.phase == .unavailable })
        #expect(await waitForMainActorConditionToStayTrue(for: .seconds(1)) { sockets.count == 2 })

        player.retry()
        _ = try await sockets.socket(2)
        player.setActive(false)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStreamTheServerEndedStaysEndedUntilRetry() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        player.setActive(true)
        let socket = try await sockets.socket(0)
        socket.yield(#"{"type":"hello","v":1,"name":"sim","live":false}"#)
        #expect(await waitForMainActorCondition { player.phase == .notLive })
        socket.yield(#"{"type":"ended","reason":"off"}"#)
        #expect(await waitForMainActorCondition { player.phase == .ended(.off) })
        socket.close()
        // Leaving and coming back does not open it again either.
        player.setActive(false)
        player.setActive(true)
        #expect(await waitForMainActorConditionToStayTrue(for: .seconds(1)) { sockets.count == 1 })
        #expect(player.phase == .ended(.off))

        player.retry()
        _ = try await sockets.socket(1)
        player.setActive(false)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStreamThatNeverDecodesBacksOffThenStopsUntilRetry() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        let picture = LiveStreamPictureView()
        player.attach(picture)
        let renderer = try #require(Self.renderer(of: picture))
        // The configuration and the keyframe: each socket starts at the cached group.
        let frames = try Array(ScriptedStreamSockets.h264Frames().prefix(2))
        player.setActive(true)
        for index in 0 ..< 3 {
            let socket = try await sockets.socket(index)
            socket.yield(#"{"type":"hello","v":1,"name":"sim","live":true}"#)
            for frame in frames { socket.yield(frame) }
            #expect(await waitForMainActorCondition { player.phase == .live })
            // The renderer fails it, as it does a format this device cannot decode.
            NotificationCenter.default.post(name: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: renderer)
            if index < 2 {
                // Another socket after a pause, not at once.
                #expect(await waitForMainActorCondition { player.phase == .reconnecting })
                #expect(await waitForMainActorConditionToStayTrue(for: .milliseconds(300)) { sockets.count == index + 1 })
            }
        }
        // Three failures with no playback between them: it stops and says so, with Retry, and
        // nothing that spins.
        #expect(await waitForMainActorCondition { LiveStreamStatus.kind(player.phase) == "undecodable" })
        let status = LiveStreamStatus(player.phase, name: "sim")
        #expect(status.retries)
        #expect(status.pill == nil)
        #expect(await waitForMainActorConditionToStayTrue(for: .seconds(1)) { sockets.count == 3 })

        player.retry()
        _ = try await sockets.socket(3)
        player.setActive(false)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSecondOfPlaybackBetweenDecodeFailuresStartsTheirCountOver() async throws {
        let sockets = ScriptedStreamSockets()
        let player = makePlayer(sockets)
        let picture = LiveStreamPictureView()
        player.attach(picture)
        let renderer = try #require(Self.renderer(of: picture))
        // The configuration, the keyframe and the P-frame after it.
        let frames = try ScriptedStreamSockets.h264Frames()
        func open(_ index: Int) async throws -> ScriptedStreamSocket {
            let socket = try await sockets.socket(index)
            socket.yield(#"{"type":"hello","v":1,"name":"sim","live":true}"#)
            for frame in frames.prefix(2) { socket.yield(frame) }
            #expect(await waitForMainActorCondition { player.phase == .live })
            return socket
        }
        func failDecoding() async {
            NotificationCenter.default.post(name: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: renderer)
            #expect(await waitForMainActorCondition { player.phase == .reconnecting })
        }
        player.setActive(true)
        _ = try await open(0)
        await failDecoding()
        // This socket plays for a second before the network drops it.
        let playing = try await open(1)
        try await Task.sleep(for: .milliseconds(1100))
        playing.yield(frames[2])
        playing.close()
        #expect(await waitForMainActorCondition { player.phase == .reconnecting })
        // So it takes three more failures in a row, not two, to give up.
        for index in 2 ..< 4 {
            _ = try await open(index)
            await failDecoding()
        }
        _ = try await open(4)
        NotificationCenter.default.post(name: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: renderer)
        #expect(await waitForMainActorCondition { player.phase == .undecodable })
        player.setActive(false)
    }

    /// The renderer inside a picture view, whose failures the test posts as the system does.
    private static func renderer(of picture: LiveStreamPictureView) -> AVSampleBufferVideoRenderer? {
        func displayLayer(in layer: CALayer) -> AVSampleBufferDisplayLayer? {
            (layer as? AVSampleBufferDisplayLayer) ?? layer.sublayers?.lazy.compactMap(displayLayer(in:)).first
        }
        return displayLayer(in: picture.layer)?.sampleBufferRenderer
    }
}

/// Lane sockets a test scripts: each read waits for what the test yields, and `close` ends it,
/// with an upgrade status when the server refused it.
@MainActor
private final class ScriptedStreamSockets {
    private(set) var sockets: [ScriptedStreamSocket] = []

    var count: Int { sockets.count }

    func makeTransport(for request: URLRequest) -> PersistentWebSocketTransport {
        let socket = ScriptedStreamSocket()
        sockets.append(socket)
        return socket.transport
    }

    func socket(_ index: Int) async throws -> ScriptedStreamSocket {
        let opened = await waitForMainActorCondition(timeout: .seconds(5)) { sockets.count > index }
        try #require(opened, "socket \(index) never opened")
        return sockets[index]
    }

    /// The configuration, keyframe and P-frame of the fixture's H.264 stream, as binary frames.
    static func h264Frames() throws -> [Data] {
        struct Fixture: Decodable {
            struct Media: Decodable {
                struct Header: Decodable { let codec: String; let sequence: UInt32 }
                let header: Header
                let frameHex: String
            }
            let media: [Media]
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("live-streams.json"))
        return fixture.media.filter { $0.header.codec == "h264" && $0.header.sequence < 2 }.map { media in
            var bytes: [UInt8] = []
            var index = media.frameHex.startIndex
            while index < media.frameHex.endIndex {
                let next = media.frameHex.index(index, offsetBy: 2)
                bytes.append(UInt8(media.frameHex[index ..< next], radix: 16) ?? 0)
                index = next
            }
            return Data(bytes)
        }
    }
}

@MainActor
private final class ScriptedStreamSocket {
    typealias Message = URLSessionWebSocketTask.Message

    private(set) var closeCode: URLSessionWebSocketTask.CloseCode?
    private var queued: [Message] = []
    private var pendingReceive: CheckedContinuation<Message, Error>?
    private var status: Int?
    private var ended = false

    lazy var transport = PersistentWebSocketTransport(
        identity: self,
        resume: {},
        receive: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.receive()
        },
        sendPing: { handler in handler(nil) },
        cancel: { [weak self] code, _ in self?.cancel(code) },
        response: { [weak self] in
            self?.status.flatMap { HTTPURLResponse(url: URL(string: "wss://127.0.0.1")!, statusCode: $0, httpVersion: nil, headerFields: nil) }
        },
        closeCode: { [weak self] in self?.closeCode ?? .invalid }
    )

    func yield(_ text: String) { deliver(.string(text)) }

    func yield(_ data: Data) { deliver(.data(data)) }

    /// The socket ends: a close, or with `status` an upgrade the server refused.
    func close(status: Int? = nil) {
        self.status = status
        ended = true
        pendingReceive?.resume(throwing: URLError(.networkConnectionLost))
        pendingReceive = nil
    }

    private func deliver(_ message: Message) {
        if let pendingReceive {
            self.pendingReceive = nil
            pendingReceive.resume(returning: message)
        } else {
            queued.append(message)
        }
    }

    private func receive() async throws -> Message {
        if !queued.isEmpty { return queued.removeFirst() }
        if ended { throw URLError(.networkConnectionLost) }
        return try await withCheckedThrowingContinuation { pendingReceive = $0 }
    }

    private func cancel(_ code: URLSessionWebSocketTask.CloseCode) {
        closeCode = code
        close()
    }
}
