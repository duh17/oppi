import Foundation
import OSLog

private let appEventClientLogger = Logger(subsystem: AppIdentifiers.subsystem, category: "AppEventStreamClient")

/// Where a numbered app-event stream left off (capability `appEventStream` v2): the server
/// boot that numbered it and the newest event this connection applied. A socket that reopens
/// with it gets the events after `cursor` replayed, or a snapshot when the server no longer
/// holds them all.
struct AppEventResumePoint: Equatable, Sendable {
    let streamEpoch: String
    var cursor: Int64
}

/// One app event as the socket delivered it. A numbered stream adds `cursor` to every
/// broadcast event, and `streamEpoch` with the newest cursor sent to `app_events_connected`.
struct AppEventDelivery: Equatable, Sendable {
    let event: AppEventMessage
    var streamEpoch: String?
    var cursor: Int64?
}

/// One frame on the app-event socket: an app event, or the answer to this socket's
/// `auth_renew`, which is not one. Decoded in one pass.
enum AppEventStreamFrame: Decodable {
    case event(AppEventDelivery)
    case authRenewResult(StreamAuthRenewResult)

    private enum CodingKeys: String, CodingKey {
        case type, streamEpoch, cursor
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if try c.decode(String.self, forKey: .type) == "auth_renew_result" {
            self = .authRenewResult(try StreamAuthRenewResult(from: decoder))
        } else {
            self = .event(AppEventDelivery(
                event: try AppEventMessage(from: decoder),
                streamEpoch: try c.decodeIfPresent(String.self, forKey: .streamEpoch),
                cursor: try c.decodeIfPresent(Int64.self, forKey: .cursor)
            ))
        }
    }

    static func decode(from text: String) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(text.utf8))
    }
}

/// WebSocket client for the global app event stream.
///
/// It decodes `AppEventMessage` directly and never produces `ServerMessage`, so
/// focused timeline routing cannot accidentally consume global frames.
@MainActor
final class AppEventStreamClient {
    enum Status: Equatable {
        case disconnected
        case connecting
        case connected
        case reconnecting(attempt: Int)
    }

    private(set) var status: Status = .disconnected

    private let url: URL
    private var token: String
    private let leftoverExpiresAtMs: Int64?
    private let currentTokenProvider: (@Sendable () async throws -> String)?
    /// Distinct forced refresh used only after a 401. Static-token streams leave
    /// both providers nil and treat 401 as terminal.
    private let refreshTokenProvider: (@Sendable () async throws -> String)?
    private let trustDelegate: PinnedServerTrustDelegate
    private let urlSession: URLSession
    private let reconnectDelay: @MainActor (Int) -> TimeInterval
    private let webSocketFactory: (URLRequest) -> PersistentWebSocketTransport
    private let diagnosticRemoteIdentity: String?
    private let pingInterval: Duration
    private let pingTimeout: Duration
    /// Renews the live socket's access in band; nil when the server does not take `auth_renew`
    /// or the stream has no device auth session.
    private let authRenewer: StreamAuthRenewer?
    /// Set when the server numbers its events: each open asks for numbered frames and, once
    /// this returns a point, for the events after it.
    private let resumePoint: (@MainActor () -> AppEventResumePoint?)?
    var onTransportHealthFailure: (@MainActor @Sendable (PersistentStreamHealthFailure) async -> Void)?
    /// The socket dropped and another try is due; true when its pings went unanswered.
    var onReconnecting: (@MainActor (_ unanswered: Bool) -> Void)?

    private var webSocket: PersistentWebSocketTransport?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var healthReportTask: Task<Void, Never>?
    private var continuation: AsyncStream<AppEventDelivery>.Continuation?
    private var openStartedNs: UInt64?
    private var reconnectAttempt = 0

    /// Monotonic ID incremented on each `connect()` call.
    /// Prevents stale stream termination handlers from closing a newer socket.
    private var connectionID: UInt64 = 0

    /// True after a forced refresh has been consumed since the last successful
    /// frame. A second 401 on a socket that was already refreshed once is
    /// terminal, so a server that keeps rejecting freshly-issued tokens cannot
    /// recurse into an unbounded refresh/reconnect loop.
    private var didForceRefreshForConnection = false
    private let routeTags: NetworkRouteSnapshot
    let tunnelRoute: TunnelRoute.Snapshot

    init(
        url: URL,
        token: String,
        tlsCertFingerprint: String? = nil,
        tlsServerName: String? = nil,
        transportPath: ConnectionTransportPath = .paired,
        tunnelRoute: TunnelRoute.Snapshot? = nil,
        diagnosticRemoteIdentity: String? = nil,
        leftoverExpiresAtMs: Int64? = nil,
        currentTokenProvider: (@Sendable () async throws -> String)? = nil,
        refreshTokenProvider: (@Sendable () async throws -> String)? = nil,
        authRenewer: StreamAuthRenewer? = nil,
        resumePoint: (@MainActor () -> AppEventResumePoint?)? = nil,
        pingInterval: Duration = WebSocketRecoveryPolicy.pingInterval,
        pingTimeout: Duration = WebSocketRecoveryPolicy.pingTimeout,
        reconnectDelay: @escaping @MainActor (Int) -> TimeInterval = WebSocketRecoveryPolicy.reconnectDelay,
        onTransportHealthFailure: (@MainActor @Sendable (PersistentStreamHealthFailure) async -> Void)? = nil,
        webSocketFactory: ((URLRequest) -> PersistentWebSocketTransport)? = nil
    ) {
        self.url = url
        let route = tunnelRoute ?? .forHost(url.host)
        self.tunnelRoute = route
        self.routeTags = NetworkPathTelemetry.tags(selection: EndpointSelection(baseURL: url, transportPath: transportPath), socksGeneration: route.telemetryGeneration)
        self.token = token
        self.leftoverExpiresAtMs = leftoverExpiresAtMs
        self.currentTokenProvider = currentTokenProvider
        self.refreshTokenProvider = refreshTokenProvider
        self.authRenewer = authRenewer
        self.resumePoint = resumePoint
        self.reconnectDelay = reconnectDelay
        self.diagnosticRemoteIdentity = diagnosticRemoteIdentity
        self.pingInterval = pingInterval
        self.pingTimeout = pingTimeout
        self.onTransportHealthFailure = onTransportHealthFailure
        self.trustDelegate = PinnedServerTrustDelegate(
            pinnedLeafFingerprint: tlsCertFingerprint,
            expectedServerName: tlsServerName
        )
        let config = TunnelRoute.defaultSessionConfiguration(route: route)
        config.timeoutIntervalForRequest = 60
        let urlSession = URLSession(configuration: config, delegate: trustDelegate, delegateQueue: nil)
        self.urlSession = urlSession
        self.webSocketFactory = webSocketFactory ?? { request in
            PersistentWebSocketTransport.make(request: request, urlSession: urlSession)
        }
    }

    /// A session that is never invalidated keeps its delegate and connection
    /// pool until the app exits. Each stream restart replaces this client.
    deinit {
        urlSession.invalidateAndCancel()
    }

    func connect() -> AsyncStream<AppEventDelivery> {
        disconnect()
        connectionID &+= 1
        let thisConnection = connectionID
        didForceRefreshForConnection = false
        status = .connecting
        reconnectAttempt = 0

        return AsyncStream { [weak self] continuation in
            guard let self else {
                continuation.finish()
                return
            }
            self.continuation = continuation
            self.startConnection(
                thisConnection: thisConnection,
                continuation: continuation,
                currentTokenProvider: self.currentTokenProvider
            )

            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    guard self.connectionID == thisConnection else { return }
                    self.disconnect()
                }
            }
        }
    }

    private func startConnection(
        thisConnection: UInt64,
        continuation: AsyncStream<AppEventDelivery>.Continuation,
        currentTokenProvider: (@Sendable () async throws -> String)?
    ) {
        // Resolve first when a device-key session exists. Opening with a leftover
        // snapshot burns the connection's one 401 retry on a guaranteed miss after
        // the 10-minute access TTL.
        if let currentTokenProvider {
            Task { [weak self] in
                await self?.applyResolvedToken(
                    thisConnection: thisConnection,
                    continuation: continuation,
                    currentTokenProvider: currentTokenProvider
                )
            }
            return
        }
        if token.isEmpty {
            disconnect()
            return
        }
        open(continuation: continuation)
    }

    private func applyResolvedToken(
        thisConnection: UInt64,
        continuation: AsyncStream<AppEventDelivery>.Continuation,
        currentTokenProvider: @Sendable () async throws -> String
    ) async {
        do {
            let current = try await currentTokenProvider()
            guard connectionID == thisConnection, status != .disconnected else { return }
            let resolved = ServerAuthorization.resolvedToken(current, fallback: token)
            if resolved.isEmpty {
                disconnect()
                return
            }
            if webSocket == nil {
                token = resolved
                open(continuation: continuation)
                return
            }
            guard resolved != token else { return }
            token = resolved
            if status == .connecting {
                webSocket?.cancel(.goingAway, nil)
                open(continuation: continuation)
            }
        } catch {
            logStreamError("Initial device token resolution failed", error: error)
            guard connectionID == thisConnection else { return }
            // Mixed-update: keep a leftover/static snapshot so a failed device-key
            // session does not drop the stream. Do not open a known-empty leftover.
            if !DeviceAuthSession.leftoverIsUsable(
                token: token,
                expiresAtMs: leftoverExpiresAtMs
            ) {
                disconnect()
                return
            }
            if webSocket == nil {
                open(continuation: continuation)
            }
        }
    }

    /// Sends one client frame on the live socket (`render_provider`). False while no socket is
    /// up: the stream's next `app_events_connected` is the caller's cue to send it again.
    func send(_ text: String) async -> Bool {
        guard let webSocket, status == .connected else { return false }
        do {
            try await webSocket.send(.string(text))
            return true
        } catch {
            logStreamWarning("Client frame send failed", error: error)
            return false
        }
    }

    func disconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        healthReportTask?.cancel()
        healthReportTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        authRenewer?.stop()
        webSocket?.cancel(.normalClosure, nil)
        webSocket = nil
        continuation?.finish()
        continuation = nil
        status = .disconnected
    }

    private func open(continuation: AsyncStream<AppEventDelivery>.Continuation) {
        var request = URLRequest(url: requestURL())
        ServerAuthorization.apply(token: token, to: &request)

        let ws = webSocketFactory(request)
        webSocket = ws
        openStartedNs = DispatchTime.now().uptimeNanoseconds
        ws.resume()
        startReceiveLoop(ws: ws, continuation: continuation)
        startPingTimer(ws: ws)
        authRenewer?.start(
            token: token,
            send: { text in try await ws.send(.string(text)) },
            onRenewed: { [weak self] renewed in
                guard let self, self.webSocket?.identity == ws.identity else { return }
                self.token = renewed
            }
        )
    }

    /// `resume=1` asks for numbered frames; `streamEpoch` and `afterCursor` name where this
    /// connection left off. Read at each open, so a reconnect resumes from the newest event applied.
    private func requestURL() -> URL {
        guard let resumePoint,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "resume", value: "1"))
        if let point = resumePoint() {
            items.append(URLQueryItem(name: "streamEpoch", value: point.streamEpoch))
            items.append(URLQueryItem(name: "afterCursor", value: String(point.cursor)))
        }
        components.queryItems = items
        return components.url ?? url
    }

    private func startReceiveLoop(
        ws: PersistentWebSocketTransport,
        continuation: AsyncStream<AppEventDelivery>.Continuation
    ) {
        receiveTask = Task { [weak self] in
            var shouldAttemptReconnect = true
            var reconnectReason = AppAppEventStreamReconnect.Reason.receiveError
            var reconnectCloseCode: String?
            while !Task.isCancelled {
                do {
                    let message = try await ws.receive()
                    let text: String
                    switch message {
                    case .string(let value):
                        text = value
                    case .data(let data):
                        text = String(data: data, encoding: .utf8) ?? ""
                    @unknown default:
                        continue
                    }

                    let event: AppEventDelivery
                    do {
                        switch try AppEventStreamFrame.decode(from: text) {
                        case .event(let decoded):
                            event = decoded
                        case .authRenewResult(let result):
                            await MainActor.run { [weak self] in
                                guard self?.webSocket?.identity == ws.identity else { return }
                                self?.authRenewer?.handle(result)
                            }
                            continue
                        }
                    } catch {
                        appEventClientLogger.error("App event decode failed: \(error.localizedDescription, privacy: .public)")
                        await MainActor.run { [weak self] in
                            self?.recordDecodeErrorMetric(error: error)
                            self?.logStreamWarning("Decode failed", error: error)
                        }
                        continue
                    }

                    await MainActor.run { [weak self] in
                        switch self?.status {
                        case .connecting, .reconnecting:
                            self?.status = .connected
                            // A successfully received frame resets the forced-refresh
                            // budget so a later natural token expiry can refresh again.
                            self?.didForceRefreshForConnection = false
                        case .connected, .disconnected, nil:
                            break
                        }

                        if case .connected(_, let snapshotRequired) = event.event {
                            self?.recordConnectMetric(snapshotRequired: snapshotRequired)
                        }
                    }
                    continuation.yield(event)
                } catch {
                    if Task.isCancelled {
                        shouldAttemptReconnect = false
                        break
                    }

                    let statusCode = (ws.response() as? HTTPURLResponse)?.statusCode
                    reconnectReason = .receiveError
                    reconnectCloseCode = String(ws.closeCode().rawValue)
                    if let self, self.refreshTokenProvider != nil,
                       statusCode == 401 || WebSocketRecoveryPolicy.isAuthExpiredCloseCode(ws.closeCode()) {
                        // Expired access token: HTTP 401 on handshake or private
                        // 4001 on a live socket. Force-refresh exactly once, then
                        // reconnect exactly once. A failed/empty refresh or a repeated
                        // auth failure disconnects terminally. Never call `disconnect()`
                        // on the success path.
                        shouldAttemptReconnect = false
                        if await self.handleAuthFailure(ws: ws) {
                            return
                        }
                    } else if let statusCode, WebSocketRecoveryPolicy.isNonRetryableHandshakeStatus(statusCode) {
                        shouldAttemptReconnect = false
                        reconnectReason = .handshakeHttp
                        appEventClientLogger.error("App event stream handshake rejected with HTTP \(statusCode, privacy: .public)")
                        await MainActor.run { [weak self] in
                            self?.logStreamError(
                                "Handshake rejected",
                                error: error,
                                extra: ["httpStatusCode": String(statusCode)]
                            )
                        }
                    } else if WebSocketRecoveryPolicy.isTerminalReceiveFailure(error, closeCode: ws.closeCode()) {
                        shouldAttemptReconnect = false
                        reconnectReason = .protocolClose
                        appEventClientLogger.error("App event stream terminal close code \(ws.closeCode().rawValue, privacy: .public)")
                        await MainActor.run { [weak self] in
                            self?.logStreamError(
                                "Terminal protocol close",
                                error: error,
                                extra: ["closeCode": String(ws.closeCode().rawValue)]
                            )
                        }
                    } else if WebSocketRecoveryPolicy.isRecoverableReceiveError(error, closeCode: ws.closeCode()) {
                        reconnectReason = .recoverableReceive
                        appEventClientLogger.info("App event stream recoverable close: \(String(describing: error), privacy: .public)")
                    } else {
                        appEventClientLogger.warning("App event stream receive error: \(String(describing: error), privacy: .public)")
                        await MainActor.run { [weak self] in
                            self?.logStreamWarning("Receive error", error: error)
                        }
                    }
                    break
                }
            }

            await MainActor.run { [weak self] in
                guard let self, self.webSocket?.identity == ws.identity else { return }
                if shouldAttemptReconnect {
                    self.attemptReconnect(reason: reconnectReason, closeCode: reconnectCloseCode)
                } else {
                    self.disconnect()
                }
            }
        }
    }

    private func startPingTimer(ws: PersistentWebSocketTransport) {
        pingTask = Task { [weak self] in
            var consecutiveFailures = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.pingInterval ?? WebSocketRecoveryPolicy.pingInterval)
                guard !Task.isCancelled,
                      let self,
                      self.webSocket?.identity == ws.identity,
                      ws.state() == .running else { break }

                let result = await WebSocketPingDeadline.wait(timeout: self.pingTimeout) { callback in
                    ws.sendPing(callback)
                }
                guard !Task.isCancelled, self.webSocket?.identity == ws.identity else { break }

                switch result {
                case .succeeded:
                    consecutiveFailures = 0
                    continue

                case .failed:
                    consecutiveFailures += 1
                    guard consecutiveFailures >= WebSocketRecoveryPolicy.maxConsecutivePingFailures else {
                        continue
                    }
                    await self.onTransportHealthFailure?(.pingFailures(count: consecutiveFailures))

                case .timedOut:
                    await self.onTransportHealthFailure?(.pingTimeout)
                }

                guard !Task.isCancelled, self.webSocket?.identity == ws.identity else { break }
                appEventClientLogger.warning("App event ping watchdog detected an unhealthy socket")
                self.receiveTask?.cancel()
                self.receiveTask = nil
                ws.cancel(.goingAway, nil)
                self.webSocket = nil
                self.logStreamWarning(
                    "Ping watchdog reconnect",
                    extra: [
                        "consecutiveFailures": String(consecutiveFailures),
                        "result": result == .timedOut ? "timeout" : "callback_error",
                    ]
                )
                self.attemptReconnect(reason: .pingWatchdog)
                break
            }
        }
    }

    private func recordConnectMetric(snapshotRequired: Bool) {
        guard let startedNs = openStartedNs else { return }
        openStartedNs = nil
        Telemetry.record(
            AppAppEventStreamConnect(
                durationMs: Double((DispatchTime.now().uptimeNanoseconds &- startedNs) / 1_000_000),
                attempt: reconnectAttempt,
                snapshotRequired: snapshotRequired
            )
        )
    }

    private func recordDecodeErrorMetric(error: Error) {
        Telemetry.record(AppAppEventStreamDecodeError(errorKind: streamErrorKind(error)))
    }

    private func recordReconnectMetric(
        reason: AppAppEventStreamReconnect.Reason,
        attempt: Int,
        closeCode: String?
    ) {
        Telemetry.record(
            AppAppEventStreamReconnect(
                attempt: attempt,
                socksGeneration: routeTags.socksGeneration,
                route: routeTags.route,
                hostKind: routeTags.hostKind,
                pathType: routeTags.pathType,
                transport: routeTags.transport(as: AppAppEventStreamReconnect.Transport.self),
                reason: reason,
                closeCode: closeCode
            )
        )
    }

    private func streamErrorKind(_ error: Error) -> AppAppEventStreamDecodeError.ErrorKind {
        if error is DecodingError { return .decode }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain { return .network }
        return .other
    }

    private func streamLogMetadata(extra: [String: String] = [:]) -> [String: String] {
        var metadata: [String: String] = routeTags.logMetadata
        if let diagnosticRemoteIdentity {
            metadata["remoteIdentity"] = diagnosticRemoteIdentity
        } else {
            metadata.merge(ClientLog.endpointMetadata(url, prefix: "appStream")) { current, _ in current }
        }
        metadata["streamRole"] = "app_event_stream"
        metadata["status"] = String(describing: status)
        metadata["connectionID"] = String(connectionID)
        for (key, value) in extra {
            metadata[key] = value
        }
        return metadata
    }

    private func logStreamWarning(_ message: String, error: Error? = nil, extra: [String: String] = [:]) {
        var metadata = error.map(ClientLog.networkErrorMetadata) ?? [:]
        for (key, value) in extra {
            metadata[key] = value
        }
        ClientLog.warning("AppEventStream", message, metadata: streamLogMetadata(extra: metadata))
    }

    private func logStreamError(_ message: String, error: Error? = nil, extra: [String: String] = [:]) {
        var metadata = error.map(ClientLog.networkErrorMetadata) ?? [:]
        for (key, value) in extra {
            metadata[key] = value
        }
        ClientLog.error("AppEventStream", message, metadata: streamLogMetadata(extra: metadata))
    }

    /// Handle an auth 401 on `ws`: force-refresh exactly once, then reconnect
    /// exactly once on success. A failed refresh, an empty token, or a repeated
    /// 401 (already refreshed this connection) disconnects terminally.
    /// Returns `true` when the socket has been replaced (the caller must stop
    /// touching the old loop); `false` when the caller should disconnect.
    private func handleAuthFailure(ws: PersistentWebSocketTransport) async -> Bool {
        guard let refreshTokenProvider else { return false }
        guard webSocket?.identity == ws.identity, status != .disconnected else { return true }
        guard !didForceRefreshForConnection else {
            appEventClientLogger.error("Repeated 401 after forced refresh — disconnecting")
            return false
        }
        let outcome = await PersistentStreamAuthRefresh.resolve(
            appliedToken: { [weak self] in self?.token ?? "" },
            currentTokenProvider: currentTokenProvider,
            refreshTokenProvider: refreshTokenProvider,
            stillOwnsSocket: { [weak self] in
                guard let self else { return false }
                return self.webSocket?.identity == ws.identity && self.status != .disconnected
            }
        )
        switch outcome {
        case .token(let newToken, let forcedRefresh):
            // Sibling-minted or freshly refreshed: either way, reconnect. A sibling
            // mint spends none of this connection's one forced refresh.
            token = newToken
            if forcedRefresh {
                didForceRefreshForConnection = true
            }
            attemptReconnect(reason: forcedRefresh ? .authRefresh : .authCurrentToken)
            return true
        case .socketReplaced:
            return true
        case .emptyRefresh:
            appEventClientLogger.error("Refresh returned an empty access token — disconnecting")
            return false
        case .refreshThrew(let error):
            logStreamError(
                "Device-key refresh failed on 401",
                error: error
            )
            return false
        }
    }

    private func attemptReconnect(reason: AppAppEventStreamReconnect.Reason, closeCode: String? = nil) {
        guard status != .disconnected else { return }

        var attempt = 0
        if case .reconnecting(let currentAttempt) = status {
            attempt = currentAttempt
        }

        // This stream owns the list-repair snapshot contract. Keep retrying recoverable
        // outages until its coordinator explicitly disconnects it; otherwise cached list
        // state can remain stranded after the transport itself becomes reachable again.
        let nextAttempt = WebSocketRecoveryPolicy.nextReconnectAttempt(after: attempt)
        reconnectAttempt = nextAttempt
        recordReconnectMetric(reason: reason, attempt: nextAttempt, closeCode: closeCode)
        status = .reconnecting(attempt: nextAttempt)
        onReconnecting?(reason == .pingWatchdog)
        let delay = reconnectDelay(nextAttempt)
        if WebSocketRecoveryPolicy.shouldReportUnhealthyReconnect(attempt: nextAttempt),
           let onTransportHealthFailure {
            let reportingConnectionID = connectionID
            healthReportTask?.cancel()
            healthReportTask = Task { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.connectionID == reportingConnectionID,
                      self.status != .disconnected else { return }
                await onTransportHealthFailure(.reconnectThreshold(attempt: nextAttempt))
            }
        }

        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        authRenewer?.stop()
        reconnectTask?.cancel()
        webSocket?.cancel(.goingAway, nil)
        webSocket = nil

        // Auth recovery already chose the token to open with.
        let resolveToken = reason != .authCurrentToken && reason != .authRefresh
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.reopen(resolvingToken: resolveToken)
        }
    }

    /// Any other reconnect opens with the session's newest token. The one this client last used
    /// may have expired, or been replaced by a sibling's refresh, while the socket was down:
    /// opening with it would spend a 401 before the auth recovery found the newer one.
    private func reopen(resolvingToken: Bool) async {
        if resolvingToken, let currentTokenProvider {
            do {
                token = ServerAuthorization.resolvedToken(try await currentTokenProvider(), fallback: token)
            } catch {
                // Offline or refusing: open with what we have; a 401 still recovers once.
                logStreamWarning("Reconnect token resolution failed", error: error)
            }
        }
        guard !Task.isCancelled, let continuation else { return }
        open(continuation: continuation)
    }
}
