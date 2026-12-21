import Foundation
import PiDeviceKit

/// Registry mapping a `URLSessionConfiguration` token to its in-process `DeviceHostServer`.
///
/// Using per-client registry keys lets production run the app's device host while unit tests
/// spin up completely isolated `DeviceHostServer` instances in parallel without global collisions.
final class DeviceHostURLProtocolRegistry: @unchecked Sendable {
    static let shared = DeviceHostURLProtocolRegistry()
    static let headerKey = "X-Oppi-Device-Host-Key"

    private let lock = NSLock()
    private var hosts: [String: DeviceHostServer] = [:]

    func register(_ server: DeviceHostServer) -> String {
        let key = UUID().uuidString
        lock.withLock { hosts[key] = server }
        return key
    }

    func unregister(key: String) {
        lock.withLock { _ = hosts.removeValue(forKey: key) }
    }

    func server(for key: String) -> DeviceHostServer? {
        lock.withLock { hosts[key] }
    }
}

/// Delivers one in-process HTTP answer to `URLProtocol`'s client from the request task.
/// Guarded by a recursive lock so `stopLoading()` synchronously blocks any late callbacks
/// without deadlocking if a client callback re-enters `stopLoading()`.
private final class DeviceHostRequestDelivery: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var stopped = false
    private weak var urlProtocol: DeviceHostURLProtocol?
    private let client: URLProtocolClient?

    init(_ urlProtocol: DeviceHostURLProtocol) {
        self.urlProtocol = urlProtocol
        client = urlProtocol.client
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    func deliver(url: URL, response: DeviceHostHTTPResponse) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, let urlProtocol else { return }
        guard let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: response.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: response.headers
        ) else {
            client?.urlProtocol(urlProtocol, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(urlProtocol, didReceive: httpResponse, cacheStoragePolicy: .notAllowed)
        guard !stopped else { return }
        if !response.body.isEmpty {
            client?.urlProtocol(urlProtocol, didLoad: response.body)
            guard !stopped else { return }
        }
        client?.urlProtocolDidFinishLoading(urlProtocol)
    }
}

/// Narrow `URLProtocol` seam that routes HTTP requests targeting `device.oppi.local`
/// directly to `DeviceHostServer.handleHTTP(_:)` in-process — no sockets, no TLS, no network.
final class DeviceHostURLProtocol: URLProtocol {
    private let stateLock = NSLock()
    private var loadTask: Task<Void, Never>?
    private var delivery: DeviceHostRequestDelivery?

    override class func canInit(with request: URLRequest) -> Bool {
        DeviceHostIdentity.isDeviceHost(request.url)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let key = request.value(forHTTPHeaderField: DeviceHostURLProtocolRegistry.headerKey)
        guard let key, let server = DeviceHostURLProtocolRegistry.shared.server(for: key) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        let body = Self.readBody(from: request)
        let httpRequest = DeviceHostHTTPRequest(
            method: request.httpMethod ?? "GET",
            url: url,
            headers: request.allHTTPHeaderFields ?? [:],
            body: body
        )
        let delivery = DeviceHostRequestDelivery(self)
        stateLock.withLock {
            self.delivery = delivery
        }

        let task = Task {
            let response = await server.handleHTTP(httpRequest)
            guard !Task.isCancelled else { return }
            delivery.deliver(url: url, response: response)
        }
        stateLock.withLock {
            if self.delivery === delivery {
                self.loadTask = task
            } else {
                task.cancel()
            }
        }
    }

    override func stopLoading() {
        let (delivery, task) = stateLock.withLock { () -> (DeviceHostRequestDelivery?, Task<Void, Never>?) in
            let currentDelivery = self.delivery
            let currentTask = self.loadTask
            self.delivery = nil
            self.loadTask = nil
            return (currentDelivery, currentTask)
        }
        delivery?.stop()
        task?.cancel()
    }

    /// `URLSession` moves `httpBody` to `httpBodyStream` before invoking `URLProtocol`.
    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 16_384
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: bufferSize)
            if count < 0 { break }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// Sendable FIFO between the device host's frame sink and the WebSocket client's receive loop.
private final class DeviceHostFrameMailbox: @unchecked Sendable {
    typealias Message = URLSessionWebSocketTask.Message

    private let lock = NSLock()
    private var messages: [Message] = []
    private var waiter: CheckedContinuation<Message, Error>?
    private var failure: Error?
    private var finished = false

    func enqueue(_ message: Message) {
        lock.lock()
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: message)
            return
        }
        if !finished {
            messages.append(message)
        }
        lock.unlock()
    }

    func finish(throwing error: Error) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        failure = error
        let waiter = waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(throwing: error)
    }

    func next() async throws -> Message {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !messages.isEmpty {
                let message = messages.removeFirst()
                lock.unlock()
                continuation.resume(returning: message)
                return
            }
            if let failure {
                lock.unlock()
                continuation.resume(throwing: failure)
                return
            }
            if finished {
                lock.unlock()
                continuation.resume(throwing: URLError(.cancelled))
                return
            }
            waiter = continuation
            lock.unlock()
        }
    }
}

/// Narrow `PersistentWebSocketTransport` bridge wiring `WebSocketClient` and
/// `AppEventStreamClient` directly to `DeviceHostServer` in-process.
@MainActor
final class DeviceHostWebSocketBridge {
    private let id = UUID()
    private let url: URL
    private let server: DeviceHostServer
    private let mailbox = DeviceHostFrameMailbox()
    private var stateValue: URLSessionTask.State = .suspended
    private var closeCodeValue: URLSessionWebSocketTask.CloseCode = .invalid
    private var httpResponseValue: URLResponse?
    private var cancelled = false
    private var connectTask: Task<Bool, Never>?
    private var sendTail: Task<Void, Never>?

    private init(url: URL, server: DeviceHostServer) {
        self.url = url
        self.server = server
    }

    static func makeTransport(for request: URLRequest, server: DeviceHostServer) -> PersistentWebSocketTransport {
        let fallbackURL = URL(string: "wss://\(DeviceHostIdentity.host):\(DeviceHostIdentity.port)/")
        let url = request.url ?? fallbackURL ?? URL(fileURLWithPath: "/")
        let bridge = DeviceHostWebSocketBridge(url: url, server: server)
        return PersistentWebSocketTransport(
            identity: bridge,
            resume: { bridge.resume() },
            receive: { try await bridge.receive() },
            send: { message in try await bridge.send(message) },
            sendPing: { handler in handler(nil) },
            cancel: { code, _ in bridge.cancel(code: code) },
            state: { bridge.stateValue },
            response: { bridge.httpResponseValue },
            closeCode: { bridge.closeCodeValue }
        )
    }

    private func resume() {
        guard stateValue == .suspended, !cancelled else { return }
        stateValue = .running
        httpResponseValue = HTTPURLResponse(
            url: url,
            statusCode: 101,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )

        let id = id
        let url = url
        let server = server
        let mailbox = mailbox
        let close: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.closedByHost() }
        }
        connectTask = Task { @MainActor [weak self] in
            let accepted = await server.connectWebSocket(
                id: id,
                url: url,
                send: { text in mailbox.enqueue(.string(text)) },
                close: close
            )
            guard let self else {
                if accepted {
                    await server.disconnectWebSocket(id: id)
                }
                return false
            }
            if self.cancelled {
                if accepted {
                    await server.disconnectWebSocket(id: id)
                }
                return false
            }
            if !accepted {
                self.stateValue = .completed
                self.closeCodeValue = .policyViolation
                self.httpResponseValue = HTTPURLResponse(
                    url: url,
                    statusCode: 404,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )
                mailbox.finish(throwing: URLError(.fileDoesNotExist))
                return false
            }
            return true
        }
    }

    private func receive() async throws -> URLSessionWebSocketTask.Message {
        try await mailbox.next()
    }

    private func send(_ message: URLSessionWebSocketTask.Message) async throws {
        guard !cancelled, stateValue == .running else {
            throw URLError(.networkConnectionLost)
        }
        let text: String?
        switch message {
        case .string(let string):
            text = string
        case .data(let data):
            text = String(data: data, encoding: .utf8)
        @unknown default:
            text = nil
        }
        guard let text else { return }

        let previousSend = sendTail
        let connect = connectTask
        let id = id
        let server = server
        let operation = Task<Void, Error> { @MainActor [weak self] in
            if let previousSend {
                await previousSend.value
            }
            let connected = await (connect?.value ?? false)
            guard let self, connected, !self.cancelled else {
                throw URLError(.networkConnectionLost)
            }
            await server.receiveWebSocketText(id: id, text: text)
        }
        sendTail = Task { _ = try? await operation.value }
        try await operation.value
    }

    /// The host ended the socket, as a server going away closes it (1001): the client's receive fails
    /// and it reconnects.
    private func closedByHost() {
        guard !cancelled, stateValue == .running else { return }
        stateValue = .completed
        closeCodeValue = .goingAway
        mailbox.finish(throwing: URLError(.networkConnectionLost))
    }

    private func cancel(code: URLSessionWebSocketTask.CloseCode) {
        guard !cancelled else { return }
        cancelled = true
        stateValue = .canceling
        closeCodeValue = code
        mailbox.finish(throwing: URLError(.cancelled))
        let id = id
        let server = server
        let connect = connectTask
        let pendingSend = sendTail
        Task {
            if let connect { _ = await connect.value }
            if let pendingSend { await pendingSend.value }
            await server.disconnectWebSocket(id: id)
        }
    }
}

/// What the app needs to offer "This iPhone": its server-list record, how to build its
/// host, and whether it runs now (`PlatformCapabilities.onDeviceHost`).
/// `ConnectionCoordinator` builds the host and lists it only while that is true.
@MainActor
struct DeviceHostProvision {
    let server: PairedServer
    let makeTransport: @MainActor () -> DeviceHostTransport
    let isEnabled: @MainActor () -> Bool

    /// iOS and iPadOS: the app's own host behind the device's experiment switch. Nil on
    /// the Mac, which has no in-process host.
    static func appDefault() -> Self? {
        guard PlatformCapabilities.deviceHostAvailable else { return nil }
        return Self(
            server: DeviceHostIdentity.pairedServer(),
            makeTransport: { DeviceHostTransport.makeAppDefault() },
            isEnabled: { PlatformCapabilities.onDeviceHost }
        )
    }
}

/// Owns an in-process `DeviceHostServer` and provides the narrow `APIClient` +
/// `PersistentWebSocketTransport` factories that `ConnectionCoordinator` and `ServerConnection`
/// plug in for `"This iPhone"`.
@MainActor
final class DeviceHostTransport {
    let server: DeviceHostServer
    private let registryKey: String
    private var codemodeLifecycle: DeviceCodemodeLifecycle?

    init(server: DeviceHostServer) {
        self.server = server
        registryKey = DeviceHostURLProtocolRegistry.shared.register(server)
        if let runtime = server.runtime as? PiDeviceSessionRuntime {
            codemodeLifecycle = DeviceCodemodeLifecycle(runtime: runtime)
        }
    }

    deinit {
        DeviceHostURLProtocolRegistry.shared.unregister(key: registryKey)
    }

    /// The experiment turned off: in-process requests stop reaching the host, its sockets
    /// and side calls end, a prepare in flight finishes without opening or resuming more,
    /// and only then the runtime closes each open session's store. Closing stops a running
    /// turn in memory; what is on disk stays, and the turn resumes when a new host
    /// prepares, as after a kill. The stopped host refuses every later request and socket.
    func shutDown() async {
        DeviceHostURLProtocolRegistry.shared.unregister(key: registryKey)
        codemodeLifecycle?.stop()
        codemodeLifecycle = nil
        await server.stop()
        await server.runtime.close()
    }

    /// Seeds `connection` with this host's static capabilities before `/server/info` answers.
    /// Capability gates read a missing snapshot as on, so the staged in-process connection must
    /// carry This iPhone's surfaces (no plugin screens, no server page folders) from the start.
    func seedCapabilities(on connection: ServerConnection) {
        guard connection.serverCapabilities == nil else { return }
        connection.serverCapabilities = server.capabilities
    }

    func makeAPIClient(
        environment: OppiClientEnvironment,
        availabilityObserver: APIClientAvailabilityObserver? = nil
    ) -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DeviceHostURLProtocol.self]
        config.httpAdditionalHeaders = [DeviceHostURLProtocolRegistry.headerKey: registryKey]
        return APIClient(
            environment: environment,
            configuration: config,
            availabilityObserver: availabilityObserver
        )
    }

    func makeWebSocketFactory() -> (URLRequest) -> PersistentWebSocketTransport {
        let server = server
        return { request in
            DeviceHostWebSocketBridge.makeTransport(for: request, server: server)
        }
    }

    func makeLocalWorkspaceRootResolver(connection: ServerConnection) -> @MainActor (String) async -> URL? {
        let server = server
        return { [weak connection] workspaceId in
            if let mount = connection?.workspaceStore.workspaces.first(where: { $0.id == workspaceId })?.hostMount,
               !mount.isEmpty {
                return URL(fileURLWithPath: mount, isDirectory: true)
            }
            return await server.workspaceFolderURL(for: workspaceId)
        }
    }

    /// Configures `connection` for the in-process device host when `credentials` target it,
    /// returning the in-process `APIClient` factory; otherwise resets network transport state.
    func configure(
        _ connection: ServerConnection,
        for credentials: ServerCredentials
    ) -> ServerConnectionAPIClientFactory? {
        guard DeviceHostIdentity.isDeviceHost(credentials.normalizedServerFingerprint ?? "") else {
            connection.transportKind = .network
            connection.deviceHostWebSocketFactory = nil
            connection.localWorkspaceRootResolver = nil
            return nil
        }
        connection.transportKind = .inProcess
        connection.deviceHostWebSocketFactory = makeWebSocketFactory()
        connection.localWorkspaceRootResolver = makeLocalWorkspaceRootResolver(connection: connection)
        seedCapabilities(on: connection)
        return { [self] environment, observer in
            makeAPIClient(environment: environment, availabilityObserver: observer)
        }
    }

    #if DEBUG
    /// Reads `-oppi.deviceHostFauxSteps <json>`, or expresses `-oppi.deviceHostFauxReply <text>`
    /// as repeated text steps so the runtime keeps a single faux seam. The argument domain parses
    /// a value starting with `[` as a property list and drops JSON, so pass the JSON as a quoted
    /// property-list string: `-oppi.deviceHostFauxSteps '"[{\"type\":\"text\",…}]"'`, or
    /// store it with `defaults write … oppi.deviceHostFauxSteps -string '<json>'`.
    static func fauxStepsJSON(from defaults: UserDefaults = .standard) -> String? {
        if let steps = defaults.string(forKey: "oppi.deviceHostFauxSteps") {
            return steps
        }
        guard let reply = defaults.string(forKey: "oppi.deviceHostFauxReply") else {
            return nil
        }
        let steps = Array(repeating: ["type": "text", "text": reply], count: 64)
        guard let data = try? JSONEncoder().encode(steps) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    #endif

    /// Default in-process host for the app. In DEBUG builds, `-oppi.deviceHostFauxSteps <json>`
    /// runs real Pi on the faux provider with those model steps for simulator demos, and
    /// `-oppi.deviceHostFauxReply <text>` encodes that text as repeated faux steps.
    static func makeAppDefault() -> DeviceHostTransport {
        let model = DeviceHostIdentity.currentDeviceModel()
        let name = DeviceHostIdentity.displayName(deviceModel: model)
        let storage = DeviceHostStorage.appDefault()
        let endpointStore = FileDeviceModelEndpointStore(fileURL: storage.modelEndpointsURL)
        let proxyProvider: @Sendable (String) -> PiRuntimeProxyRoute? = { host in
            DeviceHostTailnetProxy.route(forHost: host)
        }
        let codemodeLimits = DeviceCodemodeLifecycle.limits
        let deviceKind = DeviceHostIdentity.deviceKind(deviceModel: model)
        // The `phone` MCP server, while phone tools are on (the Phone page's switch) when a session opens.
        let mcpServers: @Sendable () async -> [PiMCPServer] = {
            await PhoneToolsService.shared.inProcessMCPServers()
        }
        // The network MCP servers the owner added, checked when a session opens.
        let remoteMCPServers: @Sendable () async -> [PiRemoteMCPServer] = {
            await DeviceMcpService.shared.remoteServers()
        }
        let runtime: any DeviceSessionRuntime
        #if DEBUG
        runtime = PiDeviceSessionRuntime(configuration: .init(
            customEndpointsProvider: { endpointStore.list() },
            proxyRouteProvider: proxyProvider,
            codemodeLimits: codemodeLimits,
            fauxStepsJSON: Self.fauxStepsJSON(),
            deviceKind: deviceKind,
            mcpServers: mcpServers,
            remoteMCPServers: remoteMCPServers
        ))
        #else
        runtime = PiDeviceSessionRuntime(configuration: .init(
            customEndpointsProvider: { endpointStore.list() },
            proxyRouteProvider: proxyProvider,
            codemodeLimits: codemodeLimits,
            deviceKind: deviceKind,
            mcpServers: mcpServers,
            remoteMCPServers: remoteMCPServers
        ))
        #endif
        let server = DeviceHostServer(
            displayName: name,
            storage: storage,
            runtime: runtime,
            credentials: .app,
            endpointStore: endpointStore,
            proxyRouteProvider: proxyProvider
        )
        return DeviceHostTransport(server: server)
    }
}
