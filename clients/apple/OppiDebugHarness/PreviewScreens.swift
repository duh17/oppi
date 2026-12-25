#if DEBUG
import Foundation

/// A preview server's screens stream, served in process.
@MainActor
enum PreviewScreens {
    /// The value of a page of an entry, read as each watch starts; nil: there is no such page.
    typealias Page = @MainActor (_ entry: String, _ page: String) -> [String: Any]?

    /// The stream `connection`'s screens share, which `PluginScreenStream` holds only weakly, and
    /// its socket, whose transport holds it only weakly.
    private static var stream: PluginScreenStream?
    private static var socket: PreviewScreensSocket?

    static func serve(on connection: ServerConnection, page: @escaping Page) {
        guard let url = URL(string: "wss://preview.invalid/screens/stream") else { return }
        let endpoint = PluginScreenStream.Endpoint(
            url: url, token: { "preview" }, renewer: nil, tlsCertFingerprint: nil, tlsServerName: nil,
            tunnelRoute: .direct
        )
        let stream = PluginScreenStream(
            endpoint: { endpoint },
            aiSharing: { AISharingGate(serverId: "preview") },
            webSocketFactory: { _ in
                let socket = PreviewScreensSocket(page: page)
                Self.socket = socket
                return socket.transport
            }
        )
        Self.stream = stream
        PluginScreenStream._installForTesting(stream, for: connection)
    }
}

/// One socket of the stream: it answers each `watch` with its page, and nothing else.
@MainActor
private final class PreviewScreensSocket {
    typealias Message = URLSessionWebSocketTask.Message

    private let page: PreviewScreens.Page
    private var queued: [Message] = []
    private var waiting: CheckedContinuation<Message, Error>?
    private var closed = false

    init(page: @escaping PreviewScreens.Page) { self.page = page }

    lazy var transport = PersistentWebSocketTransport(
        identity: self,
        resume: {},
        receive: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.next()
        },
        send: { @MainActor [weak self] message in self?.answer(message) },
        sendPing: { handler in handler(nil) },
        cancel: { [weak self] _, _ in self?.close() },
        response: { nil },
        closeCode: { [weak self] in self?.closed == true ? .normalClosure : .invalid }
    )

    private func answer(_ message: Message) {
        guard case .string(let text) = message,
              let frame = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              frame["type"] as? String == "watch", let watch = frame["watch"] as? String,
              let entry = frame["entry"] as? String, let name = frame["page"] as? String else { return }
        let value = page(entry, name)
        let answer: [String: Any] = value.map { ["type": "value", "watch": watch, "value": $0] }
            ?? ["type": "ended", "watch": watch, "reason": "gone"]
        guard let value = try? JSONSerialization.data(withJSONObject: answer) else { return }
        let reply = Message.string(String(decoding: value, as: UTF8.self))
        if let waiting {
            self.waiting = nil
            waiting.resume(returning: reply)
        } else {
            queued.append(reply)
        }
    }

    private func next() async throws -> Message {
        if closed { throw CancellationError() }
        if !queued.isEmpty { return queued.removeFirst() }
        return try await withCheckedThrowingContinuation { waiting = $0 }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        waiting?.resume(throwing: CancellationError())
        waiting = nil
    }
}
#endif
