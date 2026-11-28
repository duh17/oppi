import Foundation
import Testing
@testable import Oppi

/// One viewer's stream over scripted sockets: what it shows, and when it opens another socket.
/// A socket that drops reconnects; a stream the server ended, or refused, stays as it is until
/// Retry; a viewer off screen holds no socket. `.timeLimit` is a hang guard.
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
