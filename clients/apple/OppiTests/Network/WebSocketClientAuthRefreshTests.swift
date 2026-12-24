import Foundation
import Testing
@testable import Oppi

// MARK: - Fakes

private actor RecordingDeviceAuthTransport: DeviceAuthTransport {
    private var refreshCalls = 0
    let nextToken: String
    let refreshError: DeviceAuthError?

    init(nextToken: String, refreshError: DeviceAuthError? = nil) {
        self.nextToken = nextToken
        self.refreshError = refreshError
    }

    func requestChallenge(deviceId: String) async throws -> DeviceAuthChallenge {
        DeviceAuthChallenge(
            nonce: "n",
            audience: DeviceAuthSession.refreshAudience,
            expiresAt: Int(Date().timeIntervalSince1970 * 1000 + 60_000)
        )
    }

    func refresh(
        deviceId: String,
        nonce: String,
        signature: String
    ) async throws -> DeviceAuthRefreshResult {
        refreshCalls += 1
        if let refreshError { throw refreshError }
        return DeviceAuthRefreshResult(
            accessToken: nextToken,
            expiresAt: Int(Date().timeIntervalSince1970 * 1000 + 3_600_000),
            refreshChallenge: nil
        )
    }

    func refreshCallCount() -> Int { refreshCalls }
}

@MainActor
final class ScriptedFocusedWebSocketFactory {
    private(set) var requests: [URLRequest] = []
    private(set) var sockets: [ScriptedFocusedWebSocket] = []

    func makeTransport(for request: URLRequest) -> PersistentWebSocketTransport {
        let socket = ScriptedFocusedWebSocket()
        requests.append(request)
        sockets.append(socket)
        return socket.transport
    }
}

@MainActor
final class ScriptedFocusedWebSocket {
    typealias Message = URLSessionWebSocketTask.Message

    private var queuedResults: [Result<Message, Error>] = []
    private var pendingReceive: CheckedContinuation<Message, Error>?
    private var taskState: URLSessionTask.State = .suspended
    private var taskResponse: URLResponse?
    private var taskCloseCode: URLSessionWebSocketTask.CloseCode = .invalid

    lazy var transport = PersistentWebSocketTransport(
        identity: self,
        resume: { [weak self] in self?.taskState = .running },
        receive: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.receive()
        },
        send: { _ in },
        sendPing: { handler in handler(nil) },
        cancel: { [weak self] code, _ in self?.cancel(code: code) },
        state: { [weak self] in self?.taskState ?? .completed },
        response: { [weak self] in self?.taskResponse },
        closeCode: { [weak self] in self?.taskCloseCode ?? .invalid }
    )

    func yield(_ message: Message) {
        resolve(.success(message))
    }

    func fail(
        _ error: Error,
        responseStatusCode: Int? = nil,
        closeCode: URLSessionWebSocketTask.CloseCode
    ) {
        if let responseStatusCode {
            taskResponse = HTTPURLResponse(
                url: URL(string: "ws://127.0.0.1:7749/session/stream")!,
                statusCode: responseStatusCode,
                httpVersion: nil,
                headerFields: nil
            )
        }
        taskCloseCode = closeCode
        taskState = .completed
        resolve(.failure(error))
    }

    private func receive() async throws -> Message {
        if !queuedResults.isEmpty {
            return try queuedResults.removeFirst().get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            pendingReceive = continuation
        }
    }

    private func cancel(code: URLSessionWebSocketTask.CloseCode) {
        taskCloseCode = code
        taskState = .canceling
        resolve(.failure(CancellationError()))
    }

    private func resolve(_ result: Result<Message, Error>) {
        if let pendingReceive {
            self.pendingReceive = nil
            pendingReceive.resume(with: result)
        } else {
            queuedResults.append(result)
        }
    }
}

// MARK: - Auth refresh behavior

@Suite("WebSocketClient Auth Refresh", .serialized)
@MainActor
struct WebSocketClientAuthRefreshTests {

    @Test func authExpiredCloseForcesOneRefreshThenOneReconnect() async throws {
        let factory = ScriptedFocusedWebSocketFactory()
        let transport = RecordingDeviceAuthTransport(nextToken: "at_fresh")
        let client = makeClient(factory: factory, transport: transport)
        let stream = client.connect()
        let consumer = Task { @MainActor in
            for await _ in stream {}
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        let socket = try #require(factory.sockets.first)
        socket.fail(
            URLError(.networkConnectionLost),
            closeCode: URLSessionWebSocketTask.CloseCode(
                rawValue: WebSocketRecoveryPolicy.authExpiredCloseCodeRawValue
            ) ?? .goingAway
        )

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })
        #expect(await transport.refreshCallCount() == 1)
        #expect(factory.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer at_fresh")
        #expect(client.status != .disconnected)

        client.disconnect()
        await consumer.value
    }

    @Test func auth401ForcesOneRefreshThenOneReconnect() async throws {
        let factory = ScriptedFocusedWebSocketFactory()
        let transport = RecordingDeviceAuthTransport(nextToken: "at_fresh")
        let client = makeClient(factory: factory, transport: transport)
        let stream = client.connect()
        let consumer = Task { @MainActor in
            for await _ in stream {}
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        let socket = try #require(factory.sockets.first)
        socket.fail(
            URLError(.userAuthenticationRequired),
            responseStatusCode: 401,
            closeCode: .policyViolation
        )

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })
        #expect(await transport.refreshCallCount() == 1)
        #expect(factory.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer at_fresh")

        client.disconnect()
        await consumer.value
    }

    @Test func oversizedInboundFrameDisconnectsWithoutReconnectLoop() async throws {
        let factory = ScriptedFocusedWebSocketFactory()
        let transport = RecordingDeviceAuthTransport(nextToken: "at_fresh")
        let client = makeClient(factory: factory, transport: transport)
        let stream = client.connect()
        let consumer = Task { @MainActor in
            for await _ in stream {}
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        let socket = try #require(factory.sockets.first)
        // URLSession fails a frame over maximumMessageSize locally: EMSGSIZE, no close code.
        // The server would send the same frame to a new socket, so a reconnect only loops.
        socket.fail(
            NSError(domain: NSPOSIXErrorDomain, code: Int(EMSGSIZE)),
            responseStatusCode: 101,
            closeCode: .invalid
        )

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            client.status == .disconnected
        })
        try await Task.sleep(for: .milliseconds(300))
        #expect(factory.sockets.count == 1)
        #expect(await transport.refreshCallCount() == 0)

        client.disconnect()
        await consumer.value
    }

    @Test func authRefreshFailureDisconnectsTerminallyWithoutReconnect() async throws {
        let factory = ScriptedFocusedWebSocketFactory()
        let transport = RecordingDeviceAuthTransport(
            nextToken: "at_fresh",
            refreshError: .refreshRejected(code: "revoked")
        )
        let client = makeClient(factory: factory, transport: transport)
        let stream = client.connect()
        let consumer = Task { @MainActor in
            for await _ in stream {}
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        let socket = try #require(factory.sockets.first)
        socket.fail(
            URLError(.userAuthenticationRequired),
            responseStatusCode: 401,
            closeCode: .policyViolation
        )

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            client.status == .disconnected
        })
        #expect(await transport.refreshCallCount() == 1)
        #expect(factory.sockets.count == 1)

        client.disconnect()
        await consumer.value
    }

    @Test func repeatedAuth401CannotRefreshOrReconnectForever() async throws {
        let factory = ScriptedFocusedWebSocketFactory()
        let transport = RecordingDeviceAuthTransport(nextToken: "at_still_rejected")
        let client = makeClient(factory: factory, transport: transport)
        let stream = client.connect()
        let consumer = Task { @MainActor in
            for await _ in stream {}
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        let first = try #require(factory.sockets.first)
        first.fail(
            URLError(.userAuthenticationRequired),
            responseStatusCode: 401,
            closeCode: .policyViolation
        )
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })

        let second = try #require(factory.sockets.last)
        second.fail(
            URLError(.userAuthenticationRequired),
            responseStatusCode: 401,
            closeCode: .policyViolation
        )

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            client.status == .disconnected
        })
        #expect(await transport.refreshCallCount() == 1)
        #expect(factory.sockets.count == 2)

        client.disconnect()
        await consumer.value
    }

    @Test func refreshRejectionOpensWithLeftoverStaticToken() async throws {
        let factory = ScriptedFocusedWebSocketFactory()
        let transport = RecordingDeviceAuthTransport(
            nextToken: "at_fresh",
            refreshError: .refreshRejected(code: "revoked")
        )
        let authSession = DeviceAuthSession(
            deviceId: "dev_1",
            key: InMemoryP256DeviceKey(),
            accessToken: "at_expired",
            expiresAt: Date().addingTimeInterval(-1),
            transport: transport
        )
        let client = WebSocketClient(
            credentials: makeTestCredentials(token: "dt_leftover"),
            authSession: authSession,
            webSocketFactory: { request in factory.makeTransport(for: request) }
        )
        client.setStreamURL(URL(string: "ws://127.0.0.1:7749/session/stream")!)
        let stream = client.connect()
        let consumer = Task { @MainActor in
            for await _ in stream {}
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1 || client.status == .disconnected
        })
        #expect(await transport.refreshCallCount() == 1)
        #expect(factory.sockets.count == 1)
        #expect(factory.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer dt_leftover")
        #expect(client.status != .disconnected)

        client.disconnect()
        await consumer.value
    }

    @Test func siblingSessionTokenReuseDoesNotSpendMintBudget() async throws {
        let factory = ScriptedFocusedWebSocketFactory()
        let transport = RecordingDeviceAuthTransport(nextToken: "at_minted")
        let authSession = DeviceAuthSession(
            deviceId: "dev_1",
            key: InMemoryP256DeviceKey(),
            accessToken: "at_stale",
            expiresAt: Date().addingTimeInterval(600),
            transport: transport
        )
        let client = WebSocketClient(
            credentials: makeTestCredentials(token: "at_stale"),
            authSession: authSession,
            webSocketFactory: { request in factory.makeTransport(for: request) }
        )
        client.setStreamURL(URL(string: "ws://127.0.0.1:7749/session/stream")!)
        let stream = client.connect()
        let consumer = Task { @MainActor in
            for await _ in stream {}
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        _ = try await authSession.refreshAccessToken()
        #expect(await transport.refreshCallCount() == 1)

        try #require(factory.sockets.first).fail(
            URLError(.userAuthenticationRequired),
            responseStatusCode: 401,
            closeCode: .policyViolation
        )
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })
        #expect(await transport.refreshCallCount() == 1)

        try #require(factory.sockets.last).fail(
            URLError(.userAuthenticationRequired),
            responseStatusCode: 401,
            closeCode: .policyViolation
        )
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 3
        })
        #expect(await transport.refreshCallCount() == 2)
        #expect(client.status != .disconnected)

        client.disconnect()
        await consumer.value
    }

    @Test func unexpiredLeftoverCredentialStillOpensAfterRefreshRejection() async throws {
        let factory = ScriptedFocusedWebSocketFactory()
        let transport = RecordingDeviceAuthTransport(
            nextToken: "at_fresh",
            refreshError: .refreshRejected(code: "revoked")
        )
        let authSession = DeviceAuthSession(
            deviceId: "dev_1",
            key: InMemoryP256DeviceKey(),
            accessToken: "at_expired",
            expiresAt: Date().addingTimeInterval(-1),
            transport: transport
        )
        let futureMs = Int64((Date().timeIntervalSince1970 + 600) * 1000)
        let client = WebSocketClient(
            credentials: ServerCredentials(
                host: "localhost",
                port: 7749,
                token: "at_leftover",
                name: "Test",
                deviceCredential: DeviceCredential(
                    deviceId: "dev_1",
                    accessToken: "at_leftover",
                    expiresAt: futureMs,
                    refreshChallenge: nil
                )
            ),
            authSession: authSession,
            webSocketFactory: { request in factory.makeTransport(for: request) }
        )
        client.setStreamURL(URL(string: "ws://127.0.0.1:7749/session/stream")!)
        let stream = client.connect()
        let consumer = Task { @MainActor in
            for await _ in stream {}
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        #expect(factory.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer at_leftover")
        #expect(client.status != .disconnected)

        client.disconnect()
        await consumer.value
    }

    @Test func expiredLeftoverDoesNotOpenAfterRefreshRejection() async throws {
        let factory = ScriptedFocusedWebSocketFactory()
        let transport = RecordingDeviceAuthTransport(
            nextToken: "at_fresh",
            refreshError: .refreshRejected(code: "revoked")
        )
        let authSession = DeviceAuthSession(
            deviceId: "dev_1",
            key: InMemoryP256DeviceKey(),
            accessToken: "at_expired",
            expiresAt: Date().addingTimeInterval(-1),
            transport: transport
        )
        let expiredMs = Int64((Date().timeIntervalSince1970 - 120) * 1000)
        let client = WebSocketClient(
            credentials: ServerCredentials(
                host: "localhost",
                port: 7749,
                token: "at_expired_leftover",
                name: "Test",
                deviceCredential: DeviceCredential(
                    deviceId: "dev_1",
                    accessToken: "at_expired_leftover",
                    expiresAt: expiredMs,
                    refreshChallenge: nil
                )
            ),
            authSession: authSession,
            webSocketFactory: { request in factory.makeTransport(for: request) }
        )
        client.setStreamURL(URL(string: "ws://127.0.0.1:7749/session/stream")!)
        let stream = client.connect()
        let consumer = Task { @MainActor in
            for await _ in stream {}
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            client.status == .disconnected
        })
        #expect(await transport.refreshCallCount() == 1)
        #expect(factory.sockets.isEmpty, "Known-expired leftover must not open a socket")

        client.disconnect()
        await consumer.value
    }

    private func makeClient(
        factory: ScriptedFocusedWebSocketFactory,
        transport: any DeviceAuthTransport
    ) -> WebSocketClient {
        let authSession = DeviceAuthSession(
            deviceId: "dev_1",
            key: InMemoryP256DeviceKey(),
            accessToken: "at_stale",
            expiresAt: Date().addingTimeInterval(600),
            transport: transport
        )
        let client = WebSocketClient(
            credentials: makeTestCredentials(token: "at_stale"),
            authSession: authSession,
            webSocketFactory: { request in factory.makeTransport(for: request) }
        )
        client.setStreamURL(URL(string: "ws://127.0.0.1:7749/session/stream")!)
        return client
    }
}

@MainActor
private final class ScriptedDictationSocket {
    typealias Message = URLSessionWebSocketTask.Message

    private var pending: CheckedContinuation<Message, Error>?
    private var queuedResults: [Result<Message, Error>] = []
    private var response: URLResponse?
    private var sendFailure: Error?
    private var sendGate: LateTokenGate?
    private(set) var closeCode: URLSessionWebSocketTask.CloseCode?
    private(set) var sentTexts: [String] = []

    var sentDictationStartCount: Int {
        sentTexts.filter { $0.contains("\"type\":\"dictation_start\"") }.count
    }

    lazy var transport = PersistentWebSocketTransport(
        identity: self,
        resume: {},
        receive: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.receive()
        },
        send: { [weak self] message in
            guard let self else { throw CancellationError() }
            try await self.recordSend(message)
        },
        cancel: { [weak self] code, _ in self?.cancel(code) },
        response: { [weak self] in self?.response },
        closeCode: { [weak self] in self?.closeCode ?? .invalid }
    )

    func fail401() {
        sendFailure = URLError(.userAuthenticationRequired)
        response = HTTPURLResponse(
            url: URL(string: "wss://server.example.test/dictation/stream")!,
            statusCode: 401,
            httpVersion: nil,
            headerFields: nil
        )
        closeCode = .policyViolation
        resolve(.failure(URLError(.userAuthenticationRequired)))
    }

    func failAuthExpired() {
        closeCode = URLSessionWebSocketTask.CloseCode(
            rawValue: WebSocketRecoveryPolicy.authExpiredCloseCodeRawValue
        ) ?? .goingAway
        resolve(.failure(URLError(.networkConnectionLost)))
    }

    func deliverString(_ text: String) {
        resolve(.success(.string(text)))
    }

    func failSend(_ error: Error) {
        sendFailure = error
    }

    func holdSends(_ gate: LateTokenGate) {
        sendGate = gate
    }

    private func receive() async throws -> Message {
        if !queuedResults.isEmpty {
            return try queuedResults.removeFirst().get()
        }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }

    private func cancel(_ code: URLSessionWebSocketTask.CloseCode) {
        closeCode = code
        resolve(.failure(CancellationError()))
    }

    private func resolve(_ result: Result<Message, Error>) {
        if let pending {
            self.pending = nil
            pending.resume(with: result)
        } else {
            queuedResults.append(result)
        }
    }

    private func recordSend(_ message: URLSessionWebSocketTask.Message) async throws {
        if let sendGate {
            await sendGate.wait()
        }
        if let sendFailure {
            throw sendFailure
        }
        switch message {
        case .string(let text):
            sentTexts.append(text)
        case .data(let data):
            if let text = String(data: data, encoding: .utf8) {
                sentTexts.append(text)
            }
        @unknown default:
            break
        }
    }
}

@MainActor
private final class ScriptedDictationFactory {
    private(set) var requests: [URLRequest] = []
    private(set) var sockets: [ScriptedDictationSocket] = []

    func make(_ request: URLRequest) -> PersistentWebSocketTransport {
        let socket = ScriptedDictationSocket()
        requests.append(request)
        sockets.append(socket)
        return socket.transport
    }
}

private final class LockedCallCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() { lock.withLock { value += 1 } }
    func get() -> Int { lock.withLock { value } }
}

/// Holds `currentTokenProvider` until the 401-refresh socket is installed,
/// then releases so `applyResolvedToken` can resolve a stale snapshot late.
private actor LateTokenGate {
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if !entered {
            entered = true
            let waiters = enteredWaiters
            enteredWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enteredWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

@Suite("Dictation device auth", .serialized)
@MainActor
struct DictationDeviceAuthTests {
    @Test func resolvesCurrentTokenBeforeOpenAndUsesForcedRefreshAfter401() async throws {
        let factory = ScriptedDictationFactory()
        let currentCalls = LockedCallCount()
        let refreshCalls = LockedCallCount()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in
                currentCalls.increment()
                return "at_current"
            },
            refreshTokenProvider: { @Sendable in
                refreshCalls.increment()
                return "at_refreshed"
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")
        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        #expect(factory.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer at_current")
        #expect(currentCalls.get() == 1)
        #expect(refreshCalls.get() == 0)

        let first = try #require(factory.sockets.first)
        first.fail401()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })
        #expect(factory.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer at_refreshed")
        #expect(currentCalls.get() == 2)
        #expect(refreshCalls.get() == 1)

        client.disconnect()
        await consumer.value
    }

    @Test func authExpiredCloseForcesOneRefreshThenReplaysDictationStart() async throws {
        let factory = ScriptedDictationFactory()
        let refreshCalls = LockedCallCount()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "at_stale",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in "at_stale" },
            refreshTokenProvider: { @Sendable in
                refreshCalls.increment()
                return "at_refreshed"
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")
        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        try await client.sendDictation(.dictationStart())
        #expect(factory.sockets.first?.sentDictationStartCount == 1)

        let first = try #require(factory.sockets.first)
        first.failAuthExpired()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })
        #expect(refreshCalls.get() == 1)
        #expect(factory.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer at_refreshed")
        #expect(factory.sockets.last?.sentDictationStartCount == 1)
        #expect(client.status != .disconnected)

        client.disconnect()
        await consumer.value
    }

    @Test func authExpiredCloseReplaysCompleteDictationStartPayload() async throws {
        let factory = ScriptedDictationFactory()
        let refreshCalls = LockedCallCount()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "at_stale",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in "at_stale" },
            refreshTokenProvider: { @Sendable in
                refreshCalls.increment()
                return "at_refreshed"
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")
        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        try await client.sendDictation(.dictationStart(contextualStrings: ["Yuwp", "Foo Bar"]))
        let firstPayload = try #require(factory.sockets.first?.sentTexts.last)
        #expect(firstPayload.contains("\"type\":\"dictation_start\""))
        #expect(firstPayload.contains("Yuwp"))
        #expect(firstPayload.contains("Foo Bar"))

        let first = try #require(factory.sockets.first)
        first.failAuthExpired()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })
        #expect(refreshCalls.get() == 1)
        let replayed = try #require(factory.sockets.last?.sentTexts.last)
        #expect(replayed.contains("\"type\":\"dictation_start\""))
        #expect(replayed.contains("Yuwp"))
        #expect(replayed.contains("Foo Bar"))
        #expect(replayed.contains("contextualStrings"))

        client.disconnect()
        await consumer.value
    }

    @Test func acceptedDictationReadyDoesNotReplayStartAfterAuthExpiredClose() async throws {
        let factory = ScriptedDictationFactory()
        let refreshCalls = LockedCallCount()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "at_stale",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in "at_stale" },
            refreshTokenProvider: { @Sendable in
                refreshCalls.increment()
                return "at_refreshed"
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")
        var receivedReady = false
        let stream = client.connect()
        let consumer = Task { @MainActor in
            for await message in stream {
                if case .dictationReady = message {
                    receivedReady = true
                }
            }
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        try await client.sendDictation(.dictationStart())
        #expect(factory.sockets.first?.sentDictationStartCount == 1)

        let first = try #require(factory.sockets.first)
        first.deliverString(#"{"type":"dictation_ready","sttProvider":"test","sttModel":"mock"}"#)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { receivedReady })

        first.failAuthExpired()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })
        #expect(refreshCalls.get() == 1)
        #expect(
            factory.sockets.last?.sentDictationStartCount == 0,
            "Accepted dictation_ready must not replay dictation_start after 4001"
        )
        #expect(client.status != .disconnected)

        client.disconnect()
        await consumer.value
    }

    @Test func completedDictationFinalDoesNotReplayStartAfterAuthExpiredClose() async throws {
        let factory = ScriptedDictationFactory()
        let refreshCalls = LockedCallCount()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "at_stale",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in "at_stale" },
            refreshTokenProvider: { @Sendable in
                refreshCalls.increment()
                return "at_refreshed"
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")
        var receivedFinal = false
        let stream = client.connect()
        let consumer = Task { @MainActor in
            for await message in stream {
                if case .dictationFinal = message {
                    receivedFinal = true
                }
            }
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        try await client.sendDictation(.dictationStart())
        #expect(factory.sockets.first?.sentDictationStartCount == 1)

        let first = try #require(factory.sockets.first)
        first.deliverString(#"{"type":"dictation_final","text":"hello"}"#)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { receivedFinal })

        first.failAuthExpired()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })
        #expect(refreshCalls.get() == 1)
        #expect(
            factory.sockets.last?.sentDictationStartCount == 0,
            "Completed dictation_final must not replay dictation_start after 4001"
        )
        #expect(client.status != .disconnected)

        client.disconnect()
        await consumer.value
    }

    @Test func fatalDictationErrorDoesNotReplayStartAfterAuthExpiredClose() async throws {
        let factory = ScriptedDictationFactory()
        let refreshCalls = LockedCallCount()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "at_stale",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in "at_stale" },
            refreshTokenProvider: { @Sendable in
                refreshCalls.increment()
                return "at_refreshed"
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")
        var receivedFatal = false
        let stream = client.connect()
        let consumer = Task { @MainActor in
            for await message in stream {
                if case .dictationError(_, let fatal) = message, fatal {
                    receivedFatal = true
                }
            }
        }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        try await client.sendDictation(.dictationStart())
        #expect(factory.sockets.first?.sentDictationStartCount == 1)

        let first = try #require(factory.sockets.first)
        first.deliverString(#"{"type":"dictation_error","error":"STT failed to start","fatal":true}"#)
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) { receivedFatal })

        first.failAuthExpired()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })
        #expect(refreshCalls.get() == 1)
        #expect(
            factory.sockets.last?.sentDictationStartCount == 0,
            "Fatal dictation_error must not replay dictation_start after 4001"
        )
        #expect(client.status != .disconnected)

        client.disconnect()
        await consumer.value
    }

    @Test func cancelBeforeReadyDoesNotReplayStartAfterAuthExpiredClose() async throws {
        try await assertStopOrCancelBeforeReadyDoesNotReplayStart(.dictationCancel)
    }

    @Test func stopBeforeReadyDoesNotReplayStartAfterAuthExpiredClose() async throws {
        try await assertStopOrCancelBeforeReadyDoesNotReplayStart(.dictationStop)
    }

    private func assertStopOrCancelBeforeReadyDoesNotReplayStart(
        _ terminal: ClientMessage
    ) async throws {
        let factory = ScriptedDictationFactory()
        let refreshCalls = LockedCallCount()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "at_stale",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in "at_stale" },
            refreshTokenProvider: { @Sendable in
                refreshCalls.increment()
                return "at_refreshed"
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")
        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        try await client.sendDictation(.dictationStart())
        #expect(factory.sockets.first?.sentDictationStartCount == 1)

        let first = try #require(factory.sockets.first)
        let sendGate = LateTokenGate()
        first.holdSends(sendGate)
        let terminalTask = Task { @MainActor in
            try await client.sendDictation(terminal)
        }
        await sendGate.waitUntilEntered()

        first.failAuthExpired()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })
        #expect(refreshCalls.get() == 1)
        #expect(
            factory.sockets.last?.sentDictationStartCount == 0,
            "Stop/cancel before dictation_ready must not replay dictation_start after 4001"
        )
        #expect(client.status != .disconnected)

        await sendGate.release()
        _ = await terminalTask.result
        client.disconnect()
        await consumer.value
    }

    @Test func leftoverStaticTokenOpensWithoutADeviceSession() async throws {
        let factory = ScriptedDictationFactory()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "dt_leftover",
            tlsCertFingerprint: nil,
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")

        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        #expect(factory.sockets.count == 1)
        #expect(factory.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer dt_leftover")
        #expect(client.status == .connecting)

        try await client.sendDictation(.dictationStart())
        #expect(client.status == .connected)

        client.disconnect()
        await consumer.value
    }

    @Test func emptyCurrentTokenKeepsLeftoverAndStillOpens() async throws {
        let factory = ScriptedDictationFactory()
        let currentCalls = LockedCallCount()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "dt_leftover",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in
                currentCalls.increment()
                return ""
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")

        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1 || client.status == .disconnected
        })
        #expect(factory.sockets.count == 1)
        #expect(client.status != .disconnected)
        #expect(factory.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer dt_leftover")

        try await client.sendDictation(.dictationStart())
        #expect(client.status == .connected)

        client.disconnect()
        await consumer.value
    }

    @Test func refreshRejectionKeepsLeftoverDictationSnapshot() async throws {
        let factory = ScriptedDictationFactory()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "dt_leftover",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in
                throw DeviceAuthError.refreshRejected(code: "revoked")
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")

        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1 || client.status == .disconnected
        })
        #expect(factory.sockets.count == 1)
        #expect(client.status != .disconnected)
        try await client.sendDictation(.dictationStart())
        #expect(client.status == .connected)

        client.disconnect()
        await consumer.value
    }

    @Test func challengeUnavailableKeepsLeftoverDictationSnapshot() async throws {
        let factory = ScriptedDictationFactory()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "dt_leftover",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in
                throw DeviceAuthError.challengeUnavailable
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")

        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1 || client.status == .disconnected
        })
        #expect(factory.sockets.count == 1)
        #expect(client.status != .disconnected)
        try await client.sendDictation(.dictationStart())
        #expect(client.status == .connected)

        client.disconnect()
        await consumer.value
    }

    @Test func postMigrateSnapshotOpensWithReplacementTokenWithoutWaiting() async throws {
        let factory = ScriptedDictationFactory()
        let gate = LateTokenGate()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "at_replacement",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in
                await gate.wait()
                return "at_replacement"
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")

        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        // After dt_ -> at_ migrate the constructor already holds the replacement
        // snapshot. dictation_start is queued until currentAccessToken() resolves
        // so the first writable socket still receives start.
        await gate.waitUntilEntered()
        try await client.sendDictation(.dictationStart())
        await gate.release()

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
                && factory.sockets.first?.sentDictationStartCount == 1
                && client.status == .connected
        })
        #expect(factory.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer at_replacement")
        #expect(client.status == .connected)

        client.disconnect()
        await consumer.value
    }

    @Test func lateResolvedStaleTokenDoesNotRegressAfter401Refresh() async throws {
        let factory = ScriptedDictationFactory()
        let refreshCalls = LockedCallCount()
        let gate = LateTokenGate()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "at_stale",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in
                await gate.wait()
                return "at_stale"
            },
            refreshTokenProvider: { @Sendable in
                refreshCalls.increment()
                return "at_refreshed"
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")

        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        // Resolve-first: first socket waits for currentAccessToken. After 401
        // refresh, stay on the recovered token; do not open a third socket.
        await gate.waitUntilEntered()
        await gate.release()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        #expect(factory.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer at_stale")

        let first = try #require(factory.sockets.first)
        first.fail401()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })
        #expect(factory.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer at_refreshed")
        #expect(refreshCalls.get() == 1)
        #expect(factory.sockets.count == 2)
        #expect(client.status != .disconnected)

        client.disconnect()
        await consumer.value
    }

    @Test func leftoverSnapshotRotateReplaysDictationStartOnSurvivingSocket() async throws {
        let factory = ScriptedDictationFactory()
        let gate = LateTokenGate()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "at_leftover",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in
                await gate.wait()
                return "at_current"
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")

        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        // given start is sent while leftover != currentAccessToken is still resolving
        await gate.waitUntilEntered()
        try await client.sendDictation(.dictationStart())

        // when the live device token is used for the first socket (no leftover-open)
        await gate.release()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
                && factory.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer at_current"
                && factory.sockets.last?.sentDictationStartCount == 1
        })

        let surviving = try #require(factory.sockets.last)
        #expect(factory.sockets.count == 1, "Leftover snapshot must not open a first socket")
        #expect(factory.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer at_current")
        #expect(
            surviving.sentDictationStartCount == 1,
            "The current-token socket must receive dictation_start"
        )
        #expect(client.status != .disconnected)

        client.disconnect()
        await consumer.value
    }

    @Test func leftoverSnapshot401RefreshReplaysDictationStartOnRecoveredSocket() async throws {
        let factory = ScriptedDictationFactory()
        let refreshCalls = LockedCallCount()
        let refreshGate = LateTokenGate()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "at_expired",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in "at_expired" },
            refreshTokenProvider: { @Sendable in
                refreshCalls.increment()
                await refreshGate.wait()
                return "at_refreshed"
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")

        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        #expect(factory.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer at_expired")

        // when the leftover handshake 401s, send start during refresh (no writable socket yet)
        let first = try #require(factory.sockets.first)
        first.fail401()
        await refreshGate.waitUntilEntered()
        #expect(refreshCalls.get() == 1)
        #expect(factory.sockets.count == 1)

        var sendError: Error?
        do {
            try await client.sendDictation(.dictationStart())
        } catch {
            sendError = error
        }

        await refreshGate.release()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })

        let recovered = try #require(factory.sockets.last)
        #expect(sendError == nil, "First handshake 401 must not fail enable after the client recovered")
        #expect(factory.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer at_refreshed")
        #expect(
            recovered.sentDictationStartCount == 1,
            "Recovered socket must receive dictation_start after leftover 401 refresh"
        )
        #expect(client.status != .disconnected)

        client.disconnect()
        await consumer.value
    }

    @Test func nonAuthHandshakeSendFailureFailsDictationStartImmediately() async throws {
        let factory = ScriptedDictationFactory()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "dt_leftover",
            tlsCertFingerprint: nil,
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")

        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        #expect(factory.sockets.count == 1)
        let socket = try #require(factory.sockets.first)
        socket.failSend(URLError(.secureConnectionFailed))

        var sendError: Error?
        do {
            try await client.sendDictation(.dictationStart())
        } catch {
            sendError = error
        }

        #expect(sendError != nil, "TLS/network handshake send failure must fail enable immediately")
        #expect(socket.sentDictationStartCount == 0)
        #expect(factory.sockets.count == 1)

        client.disconnect()
        await consumer.value
    }

    @Test func thrownNonAuthStartSendDoesNotReplayAfterAuthExpiredClose() async throws {
        let factory = ScriptedDictationFactory()
        let refreshCalls = LockedCallCount()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "at_stale",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in "at_stale" },
            refreshTokenProvider: { @Sendable in
                refreshCalls.increment()
                return "at_refreshed"
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")
        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        let first = try #require(factory.sockets.first)
        first.failSend(URLError(.secureConnectionFailed))

        var sendError: Error?
        do {
            try await client.sendDictation(.dictationStart())
        } catch {
            sendError = error
        }

        #expect(sendError != nil, "Non-auth Start send failure must throw to the recording session")
        #expect(first.sentDictationStartCount == 0)

        first.failAuthExpired()
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })
        #expect(refreshCalls.get() == 1)
        #expect(
            factory.sockets.last?.sentDictationStartCount == 0,
            "Thrown Start send must not replay dictation_start after 4001"
        )
        #expect(client.status != .disconnected)

        client.disconnect()
        await consumer.value
    }

    @Test func failedCurrentTokenResolveDoesNotOpenAfterDisconnect() async throws {
        let factory = ScriptedDictationFactory()
        let gate = LateTokenGate()
        guard let client = DictationStreamClient(
            baseURL: URL(string: "https://server.example.test")!,
            token: "dt_leftover",
            tlsCertFingerprint: nil,
            currentTokenProvider: { @Sendable in
                await gate.wait()
                throw DeviceAuthError.challengeUnavailable
            },
            webSocketFactory: { factory.make($0) }
        ) else {
            Issue.record("Expected a valid dictation stream URL")
            return
        }
        client.aiSharing = AISharingGate(serverId: "sha256:dictation-auth")

        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        await gate.waitUntilEntered()
        #expect(factory.sockets.isEmpty)
        client.disconnect()
        await gate.release()

        _ = await waitForMainActorCondition(timeout: .seconds(1)) {
            factory.sockets.count == 1
        }
        #expect(factory.sockets.isEmpty, "Disconnect during a failed currentAccessToken() must not leftover-open")
        #expect(client.status == .disconnected)

        await consumer.value
    }
}

@Suite("WebSocketClient background", .serialized)
@MainActor
struct WebSocketClientBackgroundTests {
    @Test func backgroundCloseLeavesDisconnectedAndForegroundConnectOpensAgain() async throws {
        let factory = ScriptedFocusedWebSocketFactory()
        let client = WebSocketClient(
            credentials: makeTestCredentials(token: "at_current"),
            webSocketFactory: { request in factory.makeTransport(for: request) }
        )
        client.setStreamURL(URL(string: "ws://127.0.0.1:7749/session/stream")!)
        let stream = client.connect()
        let consumer = Task { @MainActor in for await _ in stream {} }

        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 1
        })
        let socket = try #require(factory.sockets.first)
        socket.yield(.string(#"{"type":"stream_connected","userName":"alex","serverDictationAvailable":false}"#))
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            client.status == .connected
        })

        client.prepareForBackground()

        // `connectStream()` skips a reconnect while the status still says connected.
        #expect(client.status == .disconnected)

        // The closed socket's read failure must not reopen a socket while backgrounded.
        try await Task.sleep(for: .milliseconds(900))
        #expect(factory.sockets.count == 1)
        #expect(client.status == .disconnected)

        let resumed = client.connect()
        let resumedConsumer = Task { @MainActor in for await _ in resumed {} }
        #expect(await waitForMainActorCondition(timeout: .seconds(2)) {
            factory.sockets.count == 2
        })

        client.disconnect()
        await consumer.value
        await resumedConsumer.value
    }
}

/// The one 401/4001 decision all three persistent sockets share. Each client's
/// suite proves its own wiring; this pins the branch order those suites rely on.
@Suite("Persistent stream auth refresh")
@MainActor
struct PersistentStreamAuthRefreshTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let testDescription: String
        /// `nil` means the stream has no current-token provider.
        let current: Result<String, URLError>?
        let refresh: Result<String, URLError>
        /// How many `stillOwnsSocket` checks pass before the socket is lost.
        let ownedChecks: Int
        let expected: String
        let expectedRefreshCalls: Int
    }

    nonisolated static let cases: [Case] = [
        Case(testDescription: "no current provider forces a refresh",
             current: nil, refresh: .success("minted"), ownedChecks: .max,
             expected: "token(minted, forced)", expectedRefreshCalls: 1),
        Case(testDescription: "newer sibling token is reused without a refresh",
             current: .success("sibling"), refresh: .success("minted"), ownedChecks: .max,
             expected: "token(sibling, reused)", expectedRefreshCalls: 0),
        Case(testDescription: "current equal to the applied token forces a refresh",
             current: .success("applied"), refresh: .success("minted"), ownedChecks: .max,
             expected: "token(minted, forced)", expectedRefreshCalls: 1),
        Case(testDescription: "empty current token forces a refresh",
             current: .success(""), refresh: .success("minted"), ownedChecks: .max,
             expected: "token(minted, forced)", expectedRefreshCalls: 1),
        Case(testDescription: "socket lost while resolving current stops before a refresh",
             current: .success("sibling"), refresh: .success("minted"), ownedChecks: 0,
             expected: "socketReplaced", expectedRefreshCalls: 0),
        Case(testDescription: "socket lost while refreshing drops the minted token",
             current: .success("applied"), refresh: .success("minted"), ownedChecks: 1,
             expected: "socketReplaced", expectedRefreshCalls: 1),
        Case(testDescription: "empty refresh is terminal",
             current: .success("applied"), refresh: .success(""), ownedChecks: .max,
             expected: "emptyRefresh", expectedRefreshCalls: 1),
        Case(testDescription: "current provider failure is terminal without a refresh",
             current: .failure(URLError(.badServerResponse)), refresh: .success("minted"), ownedChecks: .max,
             expected: "refreshThrew", expectedRefreshCalls: 0),
        Case(testDescription: "refresh failure is terminal",
             current: .success("applied"), refresh: .failure(URLError(.userAuthenticationRequired)), ownedChecks: .max,
             expected: "refreshThrew", expectedRefreshCalls: 1),
    ]

    @Test(arguments: cases)
    func resolvesEachBranch(_ testCase: Case) async {
        let probe = Probe()
        var currentProvider: (@MainActor @Sendable () async throws -> String)?
        if let current = testCase.current {
            currentProvider = { try current.get() }
        }
        let refresh = testCase.refresh
        let outcome = await PersistentStreamAuthRefresh.resolve(
            appliedToken: { "applied" },
            currentTokenProvider: currentProvider,
            refreshTokenProvider: { @MainActor in
                probe.refreshCalls += 1
                return try refresh.get()
            },
            stillOwnsSocket: {
                probe.ownershipChecks += 1
                return probe.ownershipChecks <= testCase.ownedChecks
            }
        )

        let summary = switch outcome {
        case .token(let token, let forced): "token(\(token), \(forced ? "forced" : "reused"))"
        case .socketReplaced: "socketReplaced"
        case .emptyRefresh: "emptyRefresh"
        case .refreshThrew: "refreshThrew"
        }
        #expect(summary == testCase.expected)
        #expect(probe.refreshCalls == testCase.expectedRefreshCalls)
    }

    @MainActor
    private final class Probe {
        var refreshCalls = 0
        var ownershipChecks = 0
    }
}
