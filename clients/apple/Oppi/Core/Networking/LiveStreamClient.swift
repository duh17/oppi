import Foundation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "LiveStream")

/// One device-token WebSocket to `/media/v1/streams/{name}` (`protocol/live-streams.json`):
/// its own socket per viewer, never the session or app-event stream, with no token in the URL.
/// Pinned and routed as the connection's other sockets, its access renewed as theirs is
/// (`auth_renew`), and pinged so a socket the network dropped is noticed while no frames come.
///
/// One `connect()` is one socket: its events end with `.closed`, and the viewer decides whether
/// to connect again (`LiveStreamPlayer`). `subscribe` says which tracks the socket gets; a
/// subscription made before the socket opens goes out first thing, and every new socket repeats
/// the last one.
///
/// The socket carries only what the viewer asks for. Its hello and a publish's first video
/// group are sent before a subscription can reach the relay, so a socket opened to listen gets
/// that group, which the player drops.
@MainActor
final class LiveStreamClient {
    enum Event {
        case control(LiveStreamServerMessage)
        /// A binary frame and the header it starts with.
        case frame(LiveStreamFrameHeader, Data)
        /// The socket is gone. `refused`: the server answered the upgrade 404, so the stream
        /// is not there for this device (no such stream, or Live Streams is off).
        case closed(refused: Bool)
    }

    /// Larger than any access unit the relay sends (its RTMP messages stop at 16 MiB); the
    /// task's default, 1 MiB, would end the socket at a large keyframe.
    nonisolated static let maximumMessageSize = 16 * 1024 * 1024

    private let url: URL
    private let token: @Sendable () async throws -> String
    private let renewer: StreamAuthRenewer?
    private let session: URLSession
    private let webSocketFactory: (URLRequest) -> PersistentWebSocketTransport
    private let pingInterval: Duration
    private var socket: PersistentWebSocketTransport?
    /// The tracks the viewer asked for last; nil before it asked, when the relay's default
    /// (video, no audio) holds.
    private var subscription: LiveStreamSubscription?
    private var loop: Task<Void, Never>?
    private var keepAlive: Task<Void, Never>?
    /// The last subscription send; the next waits for it (`send(_:on:)`).
    private var sending: Task<Void, Never>?

    init(
        url: URL,
        token: @escaping @Sendable () async throws -> String,
        renewer: StreamAuthRenewer?,
        tlsCertFingerprint: String?,
        tlsServerName: String?,
        tailnetRoute: TailnetTransportRoute.Snapshot,
        pingInterval: Duration = WebSocketRecoveryPolicy.pingInterval,
        webSocketFactory: ((URLRequest) -> PersistentWebSocketTransport)? = nil
    ) {
        self.url = url
        self.token = token
        self.renewer = renewer
        self.pingInterval = pingInterval
        let session = URLSession(
            configuration: TailnetTransportRoute.defaultSessionConfiguration(route: tailnetRoute),
            delegate: PinnedServerTrustDelegate(pinnedLeafFingerprint: tlsCertFingerprint, expectedServerName: tlsServerName),
            delegateQueue: nil
        )
        self.session = session
        self.webSocketFactory = webSocketFactory ?? { request in
            let task = session.webSocketTask(with: request)
            task.maximumMessageSize = Self.maximumMessageSize
            return PersistentWebSocketTransport(task: task)
        }
    }

    isolated deinit {
        disconnect()
        session.invalidateAndCancel()
    }

    /// The lane of stream `name` on the server at `baseURL`.
    static func url(baseURL: URL, name: String) -> URL? {
        guard LiveStreamWire.isValidName(name),
              var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        let base = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.percentEncodedPath = base + LiveStreamWire.pathPrefix + "/" + name
        return components.url
    }

    /// Opens a socket, replacing any open one. Its events arrive until `.closed`, the last.
    func connect() -> AsyncStream<Event> {
        disconnect()
        let (events, continuation) = AsyncStream<Event>.makeStream()
        loop = Task { [weak self] in
            await self?.run(continuation)
            continuation.finish()
        }
        return events
    }

    /// Asks the relay for these tracks from now on: on the open socket, or the next one's first.
    func subscribe(_ tracks: LiveStreamSubscription) {
        guard tracks != subscription else { return }
        subscription = tracks
        if let socket { send(tracks, on: socket) }
    }

    private func send(_ tracks: LiveStreamSubscription, on socket: PersistentWebSocketTransport) {
        guard let data = try? JSONEncoder().encode(tracks), let text = String(data: data, encoding: .utf8) else { return }
        // The transport's send is nonisolated and runs on the thread pool, so two sends started
        // in one turn can reach the socket in either order, and the relay keeps the last one it
        // reads: a muted viewer could stay on audio. Each send waits for the one before it.
        let previous = sending
        sending = Task {
            await previous?.value
            try? await socket.send(.string(text))
        }
    }

    /// Closes the socket with `goingAway`, so the server does not wait out its ping.
    func disconnect() {
        loop?.cancel()
        loop = nil
        keepAlive?.cancel()
        keepAlive = nil
        // A new socket's sends do not wait on the old one's.
        sending = nil
        renewer?.stop()
        socket?.cancel(.goingAway, nil)
        socket = nil
    }

    private func run(_ continuation: AsyncStream<Event>.Continuation) async {
        guard let token = try? await token(), !token.isEmpty, !Task.isCancelled else {
            continuation.yield(.closed(refused: false))
            return
        }
        var request = URLRequest(url: url)
        ServerAuthorization.apply(token: token, to: &request)
        let socket = webSocketFactory(request)
        self.socket = socket
        socket.resume()
        if let subscription { send(subscription, on: socket) }
        renewer?.start(token: token, send: { text in try await socket.send(.string(text)) }, onRenewed: { _ in })
        keepAlive = Task { [weak self, pingInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: pingInterval)
                guard !Task.isCancelled else { return }
                let answered = await WebSocketPingDeadline.wait(timeout: WebSocketRecoveryPolicy.pingTimeout) {
                    socket.sendPing($0)
                } == .succeeded
                guard !answered, !Task.isCancelled else { continue }
                logger.info("Live stream socket missed a pong; dropping it")
                self?.drop(socket)
                return
            }
        }
        defer {
            if self.socket?.identity == socket.identity {
                keepAlive?.cancel()
                keepAlive = nil
                renewer?.stop()
                self.socket = nil
            }
            socket.cancel(.goingAway, nil)
        }
        let decoder = JSONDecoder()
        do {
            while !Task.isCancelled {
                switch try await socket.receive() {
                case .data(let data):
                    guard let header = LiveStreamFrameHeader.parse(data) else { continue }
                    continuation.yield(.frame(header, data))
                case .string(let text):
                    guard let message = try? decoder.decode(LiveStreamServerMessage.self, from: Data(text.utf8)) else {
                        continue
                    }
                    if case .authRenewResult(let result) = message {
                        renewer?.handle(result)
                    } else {
                        continuation.yield(.control(message))
                    }
                @unknown default:
                    continue
                }
            }
        } catch {
            let status = (socket.response() as? HTTPURLResponse)?.statusCode
            logger.info("Live stream socket closed: \(error.localizedDescription, privacy: .public)")
            continuation.yield(.closed(refused: status == 404))
            return
        }
        continuation.yield(.closed(refused: false))
    }

    /// Ends a socket that is still the current one: its read fails, which closes it.
    private func drop(_ socket: PersistentWebSocketTransport) {
        guard self.socket?.identity == socket.identity else { return }
        socket.cancel(.goingAway, nil)
    }
}

extension ServerConnection {
    /// A socket to stream `name` of this server, made per viewer.
    func makeLiveStreamClient(name: String) -> LiveStreamClient? {
        guard let selection = endpointSelection, credentials != nil,
              let url = LiveStreamClient.url(baseURL: selection.baseURL, name: name) else { return nil }
        let access = streamAccess(role: "media")
        #if DEBUG
        let webSocketFactory = _liveStreamWebSocketFactoryForTesting
        #else
        let webSocketFactory: ((URLRequest) -> PersistentWebSocketTransport)? = nil
        #endif
        return LiveStreamClient(
            url: url,
            token: access.token,
            renewer: access.renewer,
            tlsCertFingerprint: credentials?.normalizedTLSCertFingerprint,
            tlsServerName: selection.tlsServerName,
            tailnetRoute: route.configuredTailnetRoute,
            webSocketFactory: webSocketFactory
        )
    }
}
