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
        try fixtureFrames { $0 == "h264" && $1 < 2 }
    }

    /// The fixture's AAC: its configuration, then two frames 46 ms apart, from 0.
    static func aacFrames() throws -> [Data] {
        try fixtureFrames { codec, _ in codec == "aac" }
    }

    private static func fixtureFrames(_ include: (String, UInt32) -> Bool) throws -> [Data] {
        struct Fixture: Decodable {
            struct Media: Decodable {
                struct Header: Decodable { let codec: String; let sequence: UInt32 }
                let header: Header
                let frameHex: String
            }
            let media: [Media]
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: ProtocolFixtures.data("live-streams.json"))
        return fixture.media.filter { include($0.header.codec, $0.header.sequence) }.map { media in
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
    /// The text frames the app sent on it, in the order they reached it.
    private(set) var sent: [String] = []
    /// How long each of the next sends takes to reach the socket, in turn: a slow first send.
    var sendDelays: [Duration] = []
    /// Runs with each text frame the app sent, for a script that answers it.
    var onText: ((String) -> Void)?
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
        // The transport's send is nonisolated: it records on the main actor, where `sent` is read.
        send: { [weak self] message in
            guard case .string(let text) = message else { return }
            await self?.record(text)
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
    func hello(live: Bool, paused: Bool = false, audio: Bool = false) {
        yield(#"{"type":"hello","v":1,"name":"sim","live":\#(live),"paused":\#(paused),"audio":\#(audio)}"#)
    }

    /// The publish's audio came after `hello` or `state`.
    func tracks(audio: Bool) {
        yield(#"{"type":"tracks","audio":\#(audio)}"#)
    }

    /// The tracks the app last asked for on this socket, as `video,audio`; nil before any.
    var subscription: (video: Bool, audio: Bool)? {
        guard let last = sent.last(where: { $0.contains(#""subscribe""#) }),
              let object = try? JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any],
              let video = object["video"] as? Bool, let audio = object["audio"] as? Bool else { return nil }
        return (video, audio)
    }

    /// A publisher came or went, or the stream was paused or resumed.
    func state(live: Bool, paused: Bool = false) {
        yield(#"{"type":"state","live":\#(live),"paused":\#(paused)}"#)
    }

    private func record(_ text: String) async {
        if !sendDelays.isEmpty { try? await Task.sleep(for: sendDelays.removeFirst()) }
        sent.append(text)
        onText?(text)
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
