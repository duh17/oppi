import Foundation
import OSLog

private let dictationStreamLogger = Logger(subsystem: AppIdentifiers.subsystem, category: "DictationStream")

@MainActor
final class DictationStreamClient: DictationSocket {
    enum Status: Equatable {
        case disconnected
        case connecting
        case connected
    }

    private(set) var status: Status = .disconnected

    private let url: URL
    private var token: String
    private let currentTokenProvider: (@Sendable () async throws -> String)?
    private let refreshTokenProvider: (@Sendable () async throws -> String)?
    /// Renews the live socket's access in band; nil when the server does not take `auth_renew`
    /// or the stream has no device auth session.
    private let authRenewer: StreamAuthRenewer?
    private let urlSession: URLSession
    private let webSocketFactory: (URLRequest) -> PersistentWebSocketTransport
    private var task: PersistentWebSocketTransport?
    private var receiveTask: Task<Void, Never>?
    private var continuation: AsyncStream<ServerMessage>.Continuation?
    /// Queued until the current socket is writable, then replayed after a 401
    /// refresh or leftover-token rotate so start lands on the surviving socket.
    /// Stores the full immutable take payload so auth retry cannot drop hints.
    /// Cleared once the server accepts, completes, or fatally rejects the take
    /// so a later 4001 cannot start a phantom second recording.
    private var pendingDictationStart: ClientMessage?
    /// This device's permissions, which the start of a take carries.
    var aiSharing: AISharingGate?
    /// True only while a 401 refresh or leftover-token rotate is replacing the
    /// current socket. sendDictation may requeue dictation_start in that window.
    private var isRecoveringFromAuthFailure = false
    /// True after a forced refresh has been consumed on the current socket. A
    /// second 401 on a socket that was already refreshed once is terminal, so a
    /// server that keeps rejecting freshly-issued tokens cannot loop forever.
    private var didForceRefreshForConnection = false

    init?(
        baseURL: URL,
        token: String,
        tlsCertFingerprint: String?,
        tlsServerName: String? = nil,
        tunnelRoute: TunnelRoute.Snapshot? = nil,
        currentTokenProvider: (@Sendable () async throws -> String)? = nil,
        refreshTokenProvider: (@Sendable () async throws -> String)? = nil,
        authRenewer: StreamAuthRenewer? = nil,
        webSocketFactory: ((URLRequest) -> PersistentWebSocketTransport)? = nil
    ) {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        components.path = "/dictation/stream"
        guard let url = components.url else { return nil }
        self.url = url
        self.token = token
        self.currentTokenProvider = currentTokenProvider
        self.refreshTokenProvider = refreshTokenProvider
        self.authRenewer = authRenewer

        let config = TunnelRoute.defaultSessionConfiguration(route: tunnelRoute ?? .forHost(baseURL.host))
        config.timeoutIntervalForRequest = 60
        self.urlSession = URLSession(
            configuration: config,
            delegate: PinnedServerTrustDelegate(
                pinnedLeafFingerprint: tlsCertFingerprint,
                expectedServerName: tlsServerName
            ),
            delegateQueue: nil
        )
        self.webSocketFactory = webSocketFactory ?? { [urlSession] request in
            PersistentWebSocketTransport.make(request: request, urlSession: urlSession)
        }
    }

    /// A session that is never invalidated keeps its delegate and connection
    /// pool until the app exits. Each dictation take makes a new client.
    deinit {
        urlSession.invalidateAndCancel()
    }

    func connect() -> AsyncStream<ServerMessage> {
        disconnect()
        status = .connecting
        isRecoveringFromAuthFailure = false
        didForceRefreshForConnection = false

        return AsyncStream { [weak self] continuation in
            guard let self else { return }
            self.continuation = continuation
            self.startConnection(currentTokenProvider: self.currentTokenProvider)
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in
                    self?.disconnect()
                }
            }
        }
    }

    private func startConnection(
        currentTokenProvider: (@Sendable () async throws -> String)?
    ) {
        // A live device session can have a fresher token than the leftover
        // ServerConnection.credentials snapshot. Resolve that first so the
        // initial /dictation/stream socket is not opened with a stale bearer.
        // Leftover-open only when that resolve fails or returns empty.
        guard let currentTokenProvider else {
            if token.isEmpty {
                disconnect()
            } else {
                openSocket()
            }
            return
        }
        Task { [weak self] in
            await self?.applyResolvedToken(currentTokenProvider)
        }
    }

    private func applyResolvedToken(
        _ currentTokenProvider: @Sendable () async throws -> String
    ) async {
        do {
            let current = try await currentTokenProvider()
            guard status != .disconnected, continuation != nil else { return }
            let resolved = ServerAuthorization.resolvedToken(current, fallback: token)
            if resolved.isEmpty {
                disconnect()
                return
            }
            if task == nil {
                token = resolved
                openSocket()
                await replayPendingDictationStart()
                return
            }
            guard resolved != token else { return }
            // A 401-forced refresh has already installed a server-issued token on the
            // current socket. The cached value just resolved is necessarily <= that token
            // and may already be evicted server-side (unknown_token); do not regress
            // self.token or cancel/reopen the socket the 401 handler owns.
            guard !didForceRefreshForConnection else { return }
            isRecoveringFromAuthFailure = true
            token = resolved
            task?.cancel(.goingAway, nil)
            openSocket()
            await replayPendingDictationStart()
            isRecoveringFromAuthFailure = false
        } catch {
            dictationStreamLogger.error("Initial device token resolution failed: \(String(describing: error), privacy: .public)")
            // Re-check after the await. A disconnect during currentAccessToken()
            // must not leftover-open an unowned socket.
            guard status != .disconnected, continuation != nil else { return }
            if token.isEmpty {
                disconnect()
            } else if task == nil {
                openSocket()
                await replayPendingDictationStart()
            }
        }
    }

    private func openSocket() {
        var request = URLRequest(url: self.url)
        ServerAuthorization.apply(token: self.token, to: &request)
        let task = self.webSocketFactory(request)
        self.task = task
        task.resume()
        dictationStreamLogger.info("Connecting dictation stream: \(self.url.absoluteString, privacy: .public)")
        // Each socket owns exactly one receive loop. On a successful 401 refresh
        // the replacement socket is installed here and the old loop returns, so
        // no two loops ever read the same socket.
        receiveTask = Task { [weak self, task] in
            await self?.receiveLoop(task: task)
        }
        authRenewer?.start(
            token: token,
            send: { text in try await task.send(.string(text)) },
            onRenewed: { [weak self] renewed in
                guard let self, self.task?.identity == task.identity else { return }
                self.token = renewed
            }
        )
    }

    func sendDictation(_ message: ClientMessage) async throws {
        switch message {
        case .dictationStart:
            pendingDictationStart = message
        case .dictationStop, .dictationCancel:
            // User stop/cancel is terminal for replay even if the send later
            // suspends and a 4001 refresh installs a replacement socket.
            pendingDictationStart = nil
        default:
            break
        }
        guard let task else {
            // Queue dictation_start until the first writable socket exists.
            if case .dictationStart = message, status != .disconnected, continuation != nil {
                return
            }
            if case .dictationStart = message {
                pendingDictationStart = nil
            }
            throw WebSocketError.notConnected
        }
        do {
            try await sendEncoded(message, on: task)
        } catch {
            // Only a 401 refresh or leftover rotate may requeue start. A 403/500/
            // TLS/network handshake failure must fail enable immediately.
            if case .dictationStart = message,
               isRecoveringFromAuthFailure,
               status != .disconnected,
               continuation != nil {
                return
            }
            if case .dictationStart = message {
                pendingDictationStart = nil
            }
            throw error
        }
    }

    private func sendEncoded(_ message: ClientMessage, on task: PersistentWebSocketTransport) async throws {
        let data = try message.jsonData(sharing: aiSharing?.sharing())
        guard let text = String(data: data, encoding: .utf8) else {
            throw WebSocketError.encodingFailed
        }
        try await task.send(.string(text))
        if status == .connecting { status = .connected }
    }

    private func clearPendingStartIfAcceptedOrCompleted(_ message: ServerMessage) {
        switch message {
        case .dictationReady, .dictationFinal, .sharingRequired:
            pendingDictationStart = nil
        case .dictationError(_, let fatal) where fatal:
            pendingDictationStart = nil
        default:
            break
        }
    }

    private func replayPendingDictationStart() async {
        guard let pending = pendingDictationStart,
              let task,
              status != .disconnected,
              continuation != nil else {
            return
        }
        do {
            try await sendEncoded(pending, on: task)
        } catch {
            dictationStreamLogger.error(
                "Failed to send queued dictation_start: \(String(describing: error), privacy: .public)"
            )
        }
    }

    func sendDictationAudio(_ data: Data) async throws {
        guard let task else { throw WebSocketError.notConnected }
        try await task.send(.data(data))
        if status == .connecting { status = .connected }
    }

    #if DEBUG
    // periphery:ignore - used by OppiTests via @testable import
    func _setStatusForTesting(_ status: Status) { self.status = status }
    #endif

    func closeDictationTransport() {
        disconnect()
    }

    func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        authRenewer?.stop()
        task?.cancel(.normalClosure, nil)
        task = nil
        pendingDictationStart = nil
        isRecoveringFromAuthFailure = false
        continuation?.finish()
        continuation = nil
        status = .disconnected
    }

    private func decodeMessage(from text: String) throws -> ServerMessage {
        let data = Data(text.utf8)
        return try JSONDecoder().decode(ServerMessage.self, from: data)
    }

    /// Hand a decoded frame on: renewal answers go to the renewer, the rest to the take.
    /// A read that returns after its socket was replaced or closed is dropped: only the
    /// current socket's frames may promote the status or reach the renewer and the take.
    private func deliver(_ message: ServerMessage, from socket: PersistentWebSocketTransport) {
        guard self.task?.identity == socket.identity else { return }
        if status == .connecting { status = .connected }
        if case .authRenewResult(let result) = message {
            authRenewer?.handle(result)
            return
        }
        clearPendingStartIfAcceptedOrCompleted(message)
        continuation?.yield(message)
    }

    private func receiveLoop(task: PersistentWebSocketTransport) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                switch message {
                case .string(let text):
                    deliver(try decodeMessage(from: text), from: task)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        deliver(try decodeMessage(from: text), from: task)
                    }
                @unknown default:
                    break
                }
            } catch {
                let statusCode = (task.response() as? HTTPURLResponse)?.statusCode
                if let refreshTokenProvider,
                   statusCode == 401 || WebSocketRecoveryPolicy.isAuthExpiredCloseCode(task.closeCode()) {
                    // Expired/unknown device token: force exactly one refresh, then
                    // install exactly one replacement socket and end THIS loop.
                    // Revoked/unknown device, an empty token, or a repeated 401 is
                    // terminal (no reconnect loop).
                    guard !didForceRefreshForConnection else {
                        dictationStreamLogger.error("Repeated 401 after forced refresh — disconnecting")
                        break
                    }
                    isRecoveringFromAuthFailure = true
                    let outcome = await PersistentStreamAuthRefresh.resolve(
                        appliedToken: { [weak self] in self?.token ?? "" },
                        currentTokenProvider: currentTokenProvider,
                        refreshTokenProvider: refreshTokenProvider
                    )
                    switch outcome {
                    case .token(let newToken, let forcedRefresh):
                        // Re-check socket identity, cancellation, continuation, and
                        // connection state AFTER the await. A disconnect during the
                        // refresh must not resurrect a new unowned socket and receive loop.
                        guard !Task.isCancelled,
                              self.task?.identity == task.identity,
                              continuation != nil,
                              status != .disconnected else {
                            isRecoveringFromAuthFailure = false
                            dictationStreamLogger.info("Dictation disconnected during 401 refresh — not reopening")
                            return
                        }
                        token = newToken
                        if forcedRefresh {
                            didForceRefreshForConnection = true
                        }
                        openSocket()
                        await replayPendingDictationStart()
                        isRecoveringFromAuthFailure = false
                        return
                    case .socketReplaced, .emptyRefresh:
                        break
                    case .refreshThrew(let error):
                        dictationStreamLogger.error("Device-key refresh failed on 401: \(String(describing: error), privacy: .public)")
                    }
                    isRecoveringFromAuthFailure = false
                }
                dictationStreamLogger.warning("Dictation stream receive ended: \(String(describing: error), privacy: .public)")
                break
            }
        }
        // Terminal: this socket's loop owns the disconnect. On the success path
        // above we `return` before reaching here, leaving the replacement socket
        // and its continuation intact. A superseded loop must not tear down the
        // socket that replaced it.
        guard self.task?.identity == task.identity else { return }
        authRenewer?.stop()
        status = .disconnected
        continuation?.finish()
    }
}
