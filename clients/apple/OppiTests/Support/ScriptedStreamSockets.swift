import Foundation
import Testing
@testable import Oppi

/// An app root whose one ready server, `serverId`, offers Live Streams and keeps pins, reads
/// through `TestURLProtocol` (the test's route scope answers), and gives each stream viewer it
/// opens the next of `sockets`.
@MainActor
func makeLiveStreamTestRoot(serverId: String, sockets: ScriptedStreamSockets) async throws -> AppRootEnvironment {
    let root = try await makeTestAppRoot(readyServerId: serverId, apiClient: makeTestURLProtocolClient())
    let connection = try #require(root.coordinator.connection(for: serverId))
    connection.setSplitStreamCapabilitiesForTesting(pins: true, features: [ServerFeature.liveStreams.rawValue: true])
    connection._liveStreamWebSocketFactoryForTesting = sockets.makeTransport
    return root
}

/// Live stream lane sockets a test scripts: each read waits for what the test yields, and
/// `close` ends it, with an upgrade status when the server refused it. A player takes them as
/// its transport (`LiveStreamClient(webSocketFactory:)`), and so does a connection
/// (`ServerConnection._liveStreamWebSocketFactoryForTesting`).
@MainActor
final class ScriptedStreamSockets {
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
final class ScriptedStreamSocket {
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

    /// The lane's first frame, as the relay writes it (`protocol/live-streams.json`).
    func hello(live: Bool, paused: Bool = false) {
        yield(#"{"type":"hello","v":1,"name":"sim","live":\#(live),"paused":\#(paused)}"#)
    }

    /// A publisher came or went, or the stream was paused or resumed.
    func state(live: Bool, paused: Bool = false) {
        yield(#"{"type":"state","live":\#(live),"paused":\#(paused)}"#)
    }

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
