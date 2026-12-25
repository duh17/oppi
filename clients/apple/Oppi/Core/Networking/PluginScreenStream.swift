import Foundation
import Observation
import OSLog

private let logger = Logger(subsystem: AppIdentifiers.subsystem, category: "PluginScreenStream")

/// One server's `WS /screens/stream` (`protocol/screens.json`): open only while a plugin screen
/// watches a page, multiplexed by watch id. A screen watches its page and gets the page's first
/// value, then its changes as ops; its taps go out as `act` and come back as one `result`.
///
/// It reconnects with backoff while anything watches, and sends every watch again on connect,
/// which answers with the current value: nothing is replayed. An `act` whose socket closes
/// before its result fails with "connection lost" and is never sent again; the socket stays
/// open for a result still due after the last unwatch, but never past `Timing.actDeadline`.
/// An answer the person was told is on its way (`deliver`) goes out once the server has its page on the
/// socket, which is what it finds the answer's row by. Its watch stays until the answer is settled, also
/// once its page is left and while the app asks who may get it.
/// While a socket is open, the connection's `StreamAuthRenewer` renews its access (`auth_renew`).
///
/// A socket the network dropped without a close never fails its read, so nothing here may wait
/// on one: it is pinged every `pingInterval` (`WebSocketPingDeadline`, as the app-event and
/// session streams are), a new watch on an open socket pings it at once, and a missed pong or a
/// failed send drops it, which reconnects and sends every watch again. Backgrounding closes the
/// socket and keeps the watches (`prepareForBackground`); the foreground reopens it (`resume`).
@MainActor
final class PluginScreenStream {
    struct Result: Equatable, Sendable {
        var ok: Bool
        var message: String?
        var nav: PluginScreenNav?
        fileprivate var sharingRequired: AISharingRequired?

        init(ok: Bool, message: String? = nil, nav: PluginScreenNav? = nil) {
            self.ok = ok
            self.message = message
            self.nav = nav
        }
    }

    struct Timing {
        var pingInterval: Duration = WebSocketRecoveryPolicy.pingInterval
        var pingTimeout: Duration = WebSocketRecoveryPolicy.pingTimeout
        /// The longest an `act` waits for its result. Longer than any action a plugin runs (a
        /// sign-in may start a CLI on the host and read its source again), so only a lost result
        /// reaches it.
        var actDeadline: Duration = .seconds(120)
        /// The longest an answer waits for a connection. After that the person hears that it was not sent:
        /// what they answered may be long over.
        var deliverDeadline: Duration = .seconds(600)
        var backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)]
    }

    /// Which attempts of a reconnecting stream belong in the uploaded client log. A connect
    /// failure repeats for as long as the network is away, so only the run's first failure is
    /// written, and the first frame after a run writes one recovery line.
    struct AttemptLog {
        enum Event: Equatable {
            case failure
            case recovered
        }

        private var failureLogged = false

        /// The line this attempt adds, if any: `.failure` once per failure run, `.recovered` on
        /// the first frame after one. `opened` is true once a frame came.
        mutating func record(opened: Bool) -> Event? {
            if opened {
                guard failureLogged else { return nil }
                failureLogged = false
                return .recovered
            }
            guard !failureLogged else { return nil }
            failureLogged = true
            return .failure
        }
    }

    /// The stream's route and access, read before every connect attempt. A network path change
    /// moves the server (LAN to Tailscale) and its route rebuild replaces the auth session while
    /// the screens keep watching, so neither may be captured when the stream is made.
    struct Endpoint {
        let url: URL
        let token: @Sendable () async throws -> String
        let renewer: StreamAuthRenewer?
        let tlsCertFingerprint: String?
        let tlsServerName: String?
        let tunnelRoute: TunnelRoute.Snapshot
    }

    /// What a watching screen may say of the stream.
    @MainActor @Observable
    final class Health {
        /// The last try to reach the server failed; a dropped socket that opens again at once is no such try.
        fileprivate(set) var isLost = false
    }

    private struct Watch {
        let entry: String
        let scope: String
        let page: String
        let draws: [String]?
        /// Its page is gone: it is kept for an answer alone (`deliver`).
        var isLeft = false
        let onMessage: (PluginScreenServerMessage) -> Void
    }

    /// Something to send that waits for its page (`pageArrives`).
    private struct PageWait {
        let id: Int
        let watch: String
        let done: CheckedContinuation<String?, Never>
    }

    /// One stream per server connection, shared by its screens while any is alive. Keyed by the
    /// connection's identity, which a later connection can reuse: an entry counts only while its
    /// own connection is alive.
    private static var streams: [ObjectIdentifier: WeakStream] = [:]

    private let endpoint: @MainActor () -> Endpoint?
    /// This device's permissions for the server, and the question when it refuses an action. Without
    /// them no action goes: the server would take it for an older app's and check nothing.
    private let aiSharing: @MainActor () -> AISharingGate?
    /// Returns once the person can see a question: an answer can be refused while the app is away or locked.
    private let canAsk: @MainActor () async -> Void
    /// The last question; the next waits for it.
    private var asking: Task<Bool, Never>?
    private let webSocketFactory: ((URLRequest) -> PersistentWebSocketTransport)?
    private let timing: Timing
    let health = Health()
    private var socket: PersistentWebSocketTransport?
    /// The current attempt's URLSession, when the transport is not a test's factory. It carries
    /// the attempt's route and trust delegate, so a session from an older route is not reused.
    private var session: URLSession?
    private var renewer: StreamAuthRenewer?
    private var loop: Task<Void, Never>?
    /// The socket's keepalive; it drops the socket when a pong does not come.
    private var keepAlive: Task<Void, Never>?
    /// The last frame send; the next waits for it (`send(_:on:)`).
    private var sending: Task<Void, Never>?
    private var watches: [String: Watch] = [:]
    /// The watches whose page came on the current socket.
    private var shown: Set<String> = []
    private var pageWaits: [PageWait] = []
    /// How many answers each watch still carries (`deliver`).
    private var delivering: [String: Int] = [:]
    private var calls: [String: CheckedContinuation<Result, Never>] = [:]
    private var nextId = 0
    /// Last time `watch(...)` fired a `watch_ping` on the current socket (rate-limited).
    private var lastWatchPingAt: ContinuousClock.Instant?
    /// Backgrounded: no socket until `resume`, the watches kept for it.
    private var suspended = false
    /// This reconnect loop's log decisions; a new loop starts a new failure run.
    private var attemptLog = AttemptLog()

    init(
        endpoint: @escaping @MainActor () -> Endpoint?,
        aiSharing: @escaping @MainActor () -> AISharingGate? = { nil },
        canAsk: @escaping @MainActor () async -> Void = {},
        timing: Timing = Timing(),
        webSocketFactory: ((URLRequest) -> PersistentWebSocketTransport)? = nil
    ) {
        self.endpoint = endpoint
        self.aiSharing = aiSharing
        self.canAsk = canAsk
        self.timing = timing
        self.webSocketFactory = webSocketFactory
    }

    isolated deinit {
        loop?.cancel()
        keepAlive?.cancel()
        renewer?.stop()
        socket?.cancel(.goingAway, nil)
        session?.invalidateAndCancel()
    }

    /// The stream of `connection`'s server, made on first use.
    static func shared(for connection: ServerConnection) -> PluginScreenStream? {
        if let stream = existing(for: connection) { return stream }
        guard let stream = connection.makePluginScreenStream() else { return nil }
        streams = streams.filter { $0.value.stream != nil && $0.value.connection != nil }
        streams[ObjectIdentifier(connection)] = WeakStream(stream: stream, connection: connection)
        return stream
    }

    /// Makes `stream` the one `connection`'s screens share, as `shared` would have made it: a
    /// test's stream over scripted sockets.
    static func _installForTesting(_ stream: PluginScreenStream, for connection: ServerConnection) {
        streams[ObjectIdentifier(connection)] = WeakStream(stream: stream, connection: connection)
    }

    /// The stream of `connection`'s server while a screen holds it.
    static func existing(for connection: ServerConnection) -> PluginScreenStream? {
        guard let held = streams[ObjectIdentifier(connection)], held.connection === connection else { return nil }
        return held.stream
    }

    /// The stream URL of the server at `baseURL`.
    static func url(baseURL: URL) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        let base = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.percentEncodedPath = base + "/screens/stream"
        return components.url
    }

    /// Watches `page` of `entry` in `scope` (`server`, `workspace:<id>`); `onMessage` gets its
    /// `value`, `ops`, `failed` and `ended`. `draws` goes with an item's watch, and with one of a place or of
    /// the tree on a server that keeps their icons (`ServerConnection.placeDraws`). An open socket is
    /// pinged first thing so a silently dropped connection is replaced; list tally watches pass
    /// `coalescePing: true` to share one ping per 5 s window instead of flooding pings on scroll.
    func watch(
        entry: String, scope: String, page: String, draws: [String]? = nil,
        coalescePing: Bool = false,
        onMessage: @escaping (PluginScreenServerMessage) -> Void
    ) -> String {
        nextId += 1
        let id = "w\(nextId)"
        watches[id] = Watch(entry: entry, scope: scope, page: page, draws: draws, onMessage: onMessage)
        if let socket {
            send(.watch(watch: id, entry: entry, scope: scope, page: page, draws: draws), on: socket)
            let now = ContinuousClock.now
            if !coalescePing || lastWatchPingAt.map({ now - $0 >= .seconds(5) }) ?? true {
                lastWatchPingAt = now
                checkAlive(socket, reason: "watch_ping")
            }
        } else {
            startIfNeeded()
        }
        return id
    }

    func unwatch(_ id: String) {
        if delivering[id] != nil {
            watches[id]?.isLeft = true
            return
        }
        guard watches.removeValue(forKey: id) != nil else { return }
        if let socket { send(.unwatch(watch: id), on: socket) }
        stopWhenIdle()
    }

    /// Replaces the socket now, skipping any backoff: every watch is sent again on the new one,
    /// and a result still due fails as on a lost connection. A page that waited too long for its
    /// value asks for this.
    func reconnect() {
        ClientLog.info("PluginScreenStream", "Reconnecting on request", metadata: [
            "hadSocket": String(socket != nil), "suspended": String(suspended), "watches": String(watches.count),
        ])
        closeSocket()
        startIfNeeded()
    }

    /// The connection has no route: the socket closes and nothing reconnects, so no attempt
    /// retries a route that is gone. The watches stay; the next `reconnect` sends them again.
    func disconnect() {
        closeSocket()
    }

    /// The app goes to the background: the socket closes with `goingAway`, so the server does not
    /// wait out its ping, and the watches stay for `resume`. A result still due is lost with it.
    func prepareForBackground() {
        suspended = true
        closeSocket()
    }

    /// The app is back: watches kept through the background are sent again on a new socket. A
    /// socket kept open through a short absence is pinged, since the network may have changed.
    func resume() {
        suspended = false
        if let socket { checkAlive(socket, reason: "foreground_ping") } else { startIfNeeded() }
    }

    /// Pings `socket` now and drops it when no pong comes in time.
    private func checkAlive(_ socket: PersistentWebSocketTransport, reason: String) {
        Task { [weak self] in
            guard let self, await !self.answersPing(socket) else { return }
            self.drop(socket, reason: reason)
        }
    }

    /// Closes the socket once nothing watches and no result is due.
    private func stopWhenIdle() {
        if watches.isEmpty, calls.isEmpty { closeSocket() }
    }

    /// Sends one action on `watch` and waits for its result. One the server refuses because this
    /// device has not allowed who would get it asks, and goes once more after a yes. `willAsk` runs
    /// before the question: what the person entered is in the app alone until they answer it. After a yes
    /// it waits `patience` for its page.
    func act(
        watch: String, action: String, row: String?, section: String? = nil, values: [PluginScreenValue]?,
        order: [PluginScreenOrder]? = nil, patience: Duration = .seconds(10), willAsk: (@MainActor () -> Void)? = nil
    ) async -> Result {
        guard let allowing = aiSharing() else { return Result(ok: false, message: AISharingMissingError().errorDescription) }
        var gate = allowing
        gate.ask = { [weak self] recipient in
            willAsk?()
            guard let self, let ask = allowing.ask else { return false }
            return await inTurn { await ask(recipient) }
        }
        var isAgain = false
        do {
            return try await AISharingGate.sending(with: gate) {
                // The app may have been away during the question, so the socket can be a new one.
                if isAgain, let why = await pageArrives(on: watch, within: patience) { return Result(ok: false, message: why) }
                isAgain = true
                let result = await actOnce(
                    watch: watch, action: action, row: row, section: section, values: values, order: order,
                    sharing: allowing.sharing()
                )
                if let required = result.sharingRequired { throw AISharingRequiredError(required: required) }
                return result
            }
        } catch {
            return Result(ok: false, message: error.localizedDescription)
        }
    }

    /// Asks once the question before it is answered and the person can see it. One they allowed meanwhile
    /// is not asked about again (`AISharingConsentPrompt.request`).
    private func inTurn(_ ask: @escaping @MainActor () async -> Bool) async -> Bool {
        let (previous, canAsk) = (asking, canAsk)
        let question = Task {
            _ = await previous?.value
            await canAsk()
            return await ask()
        }
        asking = question
        return await question.value
    }

    /// Sends an answer the page has already taken from the person, as `act` does: at once, or as soon as the
    /// server has the page on a socket, whatever becomes of its screen meanwhile. A socket that closes after it
    /// took the answer says so in `completion`, which always runs once and holds the stream until then.
    func deliver(
        watch: String, action: String, row: String?, values: [PluginScreenValue]?,
        completion: @escaping @MainActor (Result) -> Void
    ) {
        guard watches[watch] != nil else { return completion(Self.connectionLost) }
        delivering[watch, default: 0] += 1
        startIfNeeded()
        Task { [self] in
            var result = Result(ok: false, message: await pageArrives(on: watch, within: timing.deliverDeadline))
            if result.message == nil {
                result = await act(watch: watch, action: action, row: row, values: values, patience: timing.deliverDeadline)
            }
            let left = delivering[watch, default: 1] - 1
            delivering[watch] = left > 0 ? left : nil
            if left == 0, watches[watch]?.isLeft == true { unwatch(watch) }
            completion(result)
        }
    }

    /// The server reads an action against the page it sent on this socket: that has to come first. Nil once
    /// it is there, else why nothing can be sent.
    private func pageArrives(on watch: String, within time: Duration) async -> String? {
        guard watches[watch] != nil else { return Self.nobodyWaits }
        if socket != nil, shown.contains(watch) { return nil }
        nextId += 1
        let (id, since) = (nextId, ContinuousClock.now)
        let late = String(localized: "There was no connection for too long, so it was not sent.")
        let deadline = Task { [weak self] in
            try? await Task.sleep(for: time)
            guard !Task.isCancelled else { return }
            self?.endWaits(late) { $0.id == id }
        }
        defer { deadline.cancel() }
        let why = await withCheckedContinuation { pageWaits.append(PageWait(id: id, watch: watch, done: $0)) }
        // The app may have slept past its time.
        return why ?? (ContinuousClock.now - since >= time ? late : nil)
    }

    private func endWaits(_ why: String?, where isOver: (PageWait) -> Bool) {
        let over = pageWaits.filter(isOver)
        pageWaits.removeAll(where: isOver)
        for wait in over { wait.done.resume(returning: why) }
    }

    private static var nobodyWaits: String { String(localized: "This question no longer waits for you. Nothing was sent.") }

    private static var connectionLost: Result {
        Result(ok: false, message: String(localized: "Connection lost. Try again."))
    }

    /// One send of an action, which waits at most `Timing.actDeadline` for its result.
    private func actOnce(
        watch: String, action: String, row: String?, section: String?, values: [PluginScreenValue]?,
        order: [PluginScreenOrder]?, sharing: AISharing
    ) async -> Result {
        guard let socket else { return Self.connectionLost }
        nextId += 1
        let call = "c\(nextId)"
        let deadline = Task { [weak self, timing] in
            try? await Task.sleep(for: timing.actDeadline)
            guard !Task.isCancelled else { return }
            self?.finish(call, Result(ok: false, message: String(localized: "The server did not answer. Try again.")))
        }
        defer { deadline.cancel() }
        return await withCheckedContinuation { continuation in
            calls[call] = continuation
            send(.act(
                watch: watch, call: call, action: action, row: row, section: section, values: values, order: order,
                sharing: sharing
            ), on: socket)
        }
    }

    private func finish(_ call: String, _ result: Result) {
        guard let continuation = calls.removeValue(forKey: call) else { return }
        continuation.resume(returning: result)
        stopWhenIdle()
    }

    private func startIfNeeded() {
        guard loop == nil, !suspended, !watches.isEmpty else { return }
        attemptLog = AttemptLog()
        loop = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self, !self.suspended, !self.watches.isEmpty else { break }
                let opened = await self.runOnce()
                failures = opened ? 0 : failures + 1
                guard !Task.isCancelled else { return }
                let delay = self.timing.backoff[min(failures, self.timing.backoff.count - 1)]
                try? await Task.sleep(for: delay)
            }
            // Ended by itself (nothing left to watch, or backgrounded): a later watch starts anew.
            if !Task.isCancelled { self?.loop = nil }
        }
    }

    private func closeSocket() {
        shown = []
        lastWatchPingAt = nil
        loop?.cancel()
        loop = nil
        keepAlive?.cancel()
        keepAlive = nil
        renewer?.stop()
        renewer = nil
        socket?.cancel(.goingAway, nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        sending = nil
        failCalls()
    }

    /// Ends a socket that is still the current one: its read fails, and the loop reconnects.
    private func drop(_ socket: PersistentWebSocketTransport, reason: String) {
        guard self.socket?.identity == socket.identity else { return }
        ClientLog.info("PluginScreenStream", "Dropping a socket that does not answer", metadata: ["reason": reason])
        socket.cancel(.goingAway, nil)
    }

    private func failCalls() {
        let pending = calls
        calls = [:]
        for continuation in pending.values {
            continuation.resume(returning: Self.connectionLost)
        }
    }

    /// A send that fails means the socket is gone: replace it rather than lose the frame. The
    /// transport's send is nonisolated and runs on the thread pool, so two sends started in one
    /// turn could reach the socket in either order (an `unwatch` before its `watch`): each waits
    /// for the one before it.
    private func send(_ message: PluginScreenClientMessage, on socket: PersistentWebSocketTransport) {
        guard let data = try? JSONEncoder().encode(message),
              let text = String(data: data, encoding: .utf8) else { return }
        let previous = sending
        sending = Task { [weak self] in
            await previous?.value
            do {
                try await socket.send(.string(text))
            } catch {
                self?.drop(socket, reason: "send_failed")
            }
        }
    }

    private func answersPing(_ socket: PersistentWebSocketTransport) async -> Bool {
        await WebSocketPingDeadline.wait(timeout: timing.pingTimeout) { socket.sendPing($0) } == .succeeded
    }

    /// One connection on the endpoint that is current now: every watch sent again, then frames
    /// until it closes. True once a frame came.
    private func runOnce() async -> Bool {
        let started = ContinuousClock.now
        guard let endpoint = endpoint() else {
            logFailure("Plugin screen stream has no route", endpoint: nil)
            return false
        }
        let token: String
        do {
            token = try await endpoint.token()
        } catch {
            guard !Task.isCancelled else { return false }
            logFailure(
                "Plugin screen stream auth failed",
                endpoint: endpoint,
                level: .error,
                metadata: ClientLog.networkErrorMetadata(error)
            )
            return false
        }
        guard !token.isEmpty, !Task.isCancelled else {
            if token.isEmpty, !Task.isCancelled {
                logFailure("Plugin screen stream has no access token", endpoint: endpoint)
            }
            return false
        }
        var request = URLRequest(url: endpoint.url)
        ServerAuthorization.apply(token: token, to: &request)
        let (socket, attemptSession) = makeSocket(for: request, endpoint: endpoint)
        session?.invalidateAndCancel()
        session = attemptSession
        self.socket = socket
        shown = []
        socket.resume()
        let attemptRenewer = endpoint.renewer
        renewer?.stop()
        renewer = attemptRenewer
        attemptRenewer?.start(
            token: token,
            send: { text in try await socket.send(.string(text)) },
            onRenewed: { _ in }
        )
        keepAlive = Task { [weak self, timing] in
            while !Task.isCancelled {
                try? await Task.sleep(for: timing.pingInterval)
                guard !Task.isCancelled, let self else { return }
                if await !self.answersPing(socket) {
                    guard !Task.isCancelled else { return }
                    self.drop(socket, reason: "keepalive_ping")
                    return
                }
            }
        }
        defer {
            if self.socket?.identity == socket.identity {
                keepAlive?.cancel()
                keepAlive = nil
                self.socket = nil
                failCalls()
                // It stayed open only for a result: nothing watches, so it is done.
                stopWhenIdle()
            }
            if self.renewer === attemptRenewer {
                renewer?.stop()
                renewer = nil
            }
            if self.session === attemptSession {
                session?.invalidateAndCancel()
                session = nil
            }
            socket.cancel(.goingAway, nil)
        }
        for (id, watch) in watches {
            send(.watch(watch: id, entry: watch.entry, scope: watch.scope, page: watch.page, draws: watch.draws), on: socket)
        }
        var opened = false
        do {
            while !Task.isCancelled {
                guard case .string(let text) = try await socket.receive(),
                      let message = try? JSONDecoder().decode(PluginScreenServerMessage.self, from: Data(text.utf8)) else { continue }
                if !opened {
                    opened = true
                    health.isLost = false
                    // How long the pages and counts of this server waited for their first word.
                    log("Plugin screen stream opened", endpoint: endpoint, level: .info, metadata: [
                        "firstFrameMs": String(Int((ContinuousClock.now - started) / .milliseconds(1))),
                        "watches": String(watches.count),
                    ])
                    if attemptLog.record(opened: true) == .recovered {
                        log("Plugin screen stream recovered", endpoint: endpoint, level: .info)
                    }
                }
                deliver(message)
            }
        } catch {
            logger.info("Plugin screen stream closed: \(error.localizedDescription, privacy: .public)")
            guard !Task.isCancelled else { return opened }
            if !opened { health.isLost = true }
            logFailure(
                opened ? "Plugin screen stream closed" : "Plugin screen stream connect failed",
                endpoint: endpoint,
                metadata: ClientLog.networkErrorMetadata(error)
            )
        }
        return opened
    }

    /// One socket on `endpoint`: a test's factory when given, otherwise a session routed and
    /// pinned as the attempt's endpoint says. A session keeps the configuration and trust
    /// delegate it was built with, so one built for an older route cannot be reused.
    private func makeSocket(
        for request: URLRequest,
        endpoint: Endpoint
    ) -> (socket: PersistentWebSocketTransport, session: URLSession?) {
        if let webSocketFactory {
            return (webSocketFactory(request), nil)
        }
        let session = URLSession(
            configuration: TunnelRoute.defaultSessionConfiguration(route: endpoint.tunnelRoute),
            delegate: PinnedServerTrustDelegate(
                pinnedLeafFingerprint: endpoint.tlsCertFingerprint,
                expectedServerName: endpoint.tlsServerName
            ),
            delegateQueue: nil
        )
        return (PersistentWebSocketTransport(task: session.webSocketTask(with: request)), session)
    }

    /// A connect or auth failure in the uploaded client log, once per failure run: the retries
    /// behind it write nothing, or at the backoff cap they would flood the log every 15 s.
    private func logFailure(
        _ message: String,
        endpoint: Endpoint?,
        level: ClientLogLevel = .warning,
        metadata extra: [String: String] = [:]
    ) {
        guard attemptLog.record(opened: false) == .failure else { return }
        log(message, endpoint: endpoint, level: level, metadata: extra)
    }

    /// One line in the uploaded client log: host class, not the address, and the error's domain
    /// and code, not its message (which can name a host or path).
    private func log(
        _ message: String,
        endpoint: Endpoint?,
        level: ClientLogLevel,
        metadata extra: [String: String] = [:]
    ) {
        var metadata = ClientLog.endpointMetadata(endpoint?.url, prefix: "pluginStream")
        metadata["streamRole"] = "screens"
        if let endpoint { metadata["socksGeneration"] = String(endpoint.tunnelRoute.telemetryGeneration) }
        for (key, value) in extra { metadata[key] = value }
        ClientLog.record(level, category: "PluginScreenStream", message: message, metadata: metadata)
    }

    private func tell(_ watch: Watch?, _ message: PluginScreenServerMessage) {
        if let watch, !watch.isLeft { watch.onMessage(message) }
    }

    private func deliver(_ message: PluginScreenServerMessage) {
        switch message {
        case .value(let id, _), .ops(let id, _):
            if case .value = message {
                shown.insert(id)
                endWaits(nil) { $0.watch == id }
            }
            tell(watches[id], message)
        case .failed(let id, let words):
            // Without a page there is no row to answer.
            if !shown.contains(id) { endWaits(words) { $0.watch == id } }
            tell(watches[id], message)
        case .ended(let id, _):
            // The server holds nothing for it any more; a later watch asks again.
            let watch = watches.removeValue(forKey: id)
            endWaits(Self.nobodyWaits) { $0.watch == id }
            tell(watch, message)
            stopWhenIdle()
        case let .result(call, ok, text, nav, sharingRequired):
            var result = Result(ok: ok, message: text, nav: nav)
            result.sharingRequired = sharingRequired
            finish(call, result)
        case .authRenewResult(let result):
            renewer?.handle(result)
        case .unknown:
            break
        }
    }
}

private struct WeakStream {
    weak var stream: PluginScreenStream?
    weak var connection: ServerConnection?
}

extension ServerConnection {
    /// The plugin screens' stream of this server: pinned and routed as the connection's other
    /// sockets, its access renewed as theirs is. Every attempt reads the current route and
    /// access, so a rebuilt route moves the socket without a new stream.
    func makePluginScreenStream() -> PluginScreenStream? {
        guard endpointSelection != nil, credentials != nil else { return nil }
        #if DEBUG
        let webSocketFactory = _pluginScreenWebSocketFactoryForTesting
        #else
        let webSocketFactory: ((URLRequest) -> PersistentWebSocketTransport)? = nil
        #endif
        return PluginScreenStream(
            endpoint: { [weak self] in self?.pluginScreenStreamEndpoint() },
            aiSharing: { [weak self] in self?.aiSharing },
            canAsk: AISharingConsentPrompt.waitForScreen,
            webSocketFactory: webSocketFactory
        )
    }

    private func pluginScreenStreamEndpoint() -> PluginScreenStream.Endpoint? {
        guard let selection = endpointSelection, let credentials,
              let url = PluginScreenStream.url(baseURL: selection.baseURL) else { return nil }
        let access = streamAccess(role: "screens")
        return PluginScreenStream.Endpoint(
            url: url,
            token: access.token,
            renewer: access.renewer,
            tlsCertFingerprint: credentials.normalizedTLSCertFingerprint,
            tlsServerName: selection.tlsServerName,
            tunnelRoute: route.configuredTunnelRoute
        )
    }
}
