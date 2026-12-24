#if DEBUG
import Foundation

/// The pane-restore server's Pinned (`PANE_RESTORE_PINS=1`): the view its `/server/info` lists as
/// the screen of the app's Pinned place, and that view's page, served in process on the screens
/// stream: one tile for each pin the fixture server keeps (`ChatRoutesPins`), read as each watch
/// starts, so a pin a test saves through the app shows the next time Pinned opens.
@MainActor
enum PaneRestorePinned {
    nonisolated static let entry = PluginScreenSidebarEntry(
        id: "acme.pinned", title: "Pinned", icon: "pin", order: 0, scopes: ["server"], at: "place", place: "pinned"
    )

    /// The stream `connection`'s screens share, which `PluginScreenStream` holds only weakly, and
    /// its socket, whose transport holds it only weakly.
    private static var stream: PluginScreenStream?
    private static var socket: PinnedPageSocket?

    /// Serves the page to `connection`'s screens.
    static func serve(on connection: ServerConnection) {
        guard let url = URL(string: "wss://pane-restore.invalid/screens/stream") else { return }
        let endpoint = PluginScreenStream.Endpoint(
            url: url, token: { "preview" }, renewer: nil, tlsCertFingerprint: nil, tlsServerName: nil,
            tunnelRoute: .direct
        )
        let stream = PluginScreenStream(
            endpoint: { endpoint },
            aiSharing: { AISharingGate(serverId: "pane-restore") },
            webSocketFactory: { _ in
                let socket = PinnedPageSocket()
                Self.socket = socket
                return socket.transport
            }
        )
        Self.stream = stream
        PluginScreenStream._installForTesting(stream, for: connection)
    }

    /// The page: the fixture's pins, as tiles opening their places.
    fileprivate static func page() -> [String: Any] {
        let pins = (try? JSONDecoder().decode(PinsList.self, from: ChatRoutesPins.list() ?? Data()))?.pins ?? []
        let rows: [[String: Any]] = pins.compactMap { pin in
            guard let link = PaneLinkCodec.encode(PaneLink(server: nil, route: pin.target)) else { return nil }
            return ["kind": "item", "id": pin.id, "title": pin.displayName(), "link": link.absoluteString]
        }
        return ["title": "Pinned", "sections": [["id": "default", "layout": "tiles", "rows": rows]]]
    }
}

/// One socket of the stream: it answers each `watch` with the page's value, and nothing else.
@MainActor
private final class PinnedPageSocket {
    typealias Message = URLSessionWebSocketTask.Message

    private var queued: [Message] = []
    private var waiting: CheckedContinuation<Message, Error>?
    private var closed = false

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
              let value = try? JSONSerialization.data(withJSONObject: [
                  "type": "value", "watch": watch, "value": PaneRestorePinned.page(),
              ]) else { return }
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
