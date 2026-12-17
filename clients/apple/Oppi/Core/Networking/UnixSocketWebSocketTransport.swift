import CryptoKit
import Foundation
import Network
import Synchronization

/// Custom `NWProtocolFramer` that performs the RFC 6455 HTTP/1.1 WebSocket
/// upgrade over a Unix domain socket (`NWEndpoint.unix`), then switches to
/// passthrough so `NWProtocolWebSocket(skipHandshake: true)` handles framing,
/// masking, pings, pongs, and close codes.
///
/// Using an explicit upgrade framer solves two constraints of `NWEndpoint.unix`:
/// 1. `.unix(path:)` carries no request path or query string, so the framer
///    sends the exact target (e.g. `/app/events/stream?resume=1`) and `Authorization`.
/// 2. Any non-101 handshake response (e.g. `401 Unauthorized` or `404 Not Found`)
///    is captured as an `HTTPURLResponse` so the WebSocket clients' existing
///    401 refresh and 404 refusal logic works identically to `URLSessionWebSocketTask`.
final class UnixWebSocketUpgradeFramer: NWProtocolFramerImplementation, @unchecked Sendable {
    static let label = "OppiUnixWebSocketUpgrade"
    static let definition = NWProtocolFramer.Definition(implementation: UnixWebSocketUpgradeFramer.self)
    static let contextKey = "oppi.unix.ws.upgrade.context"

    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let maxHeaderBytes = 16 * 1024
    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    final class UpgradeContext: @unchecked Sendable {
        let requestURL: URL
        let requestTarget: String
        let headers: [(String, String)]
        let secWebSocketKey: String
        let onHTTPResponse: @Sendable (HTTPURLResponse) -> Void

        init(
            requestURL: URL,
            requestTarget: String,
            headers: [(String, String)],
            secWebSocketKey: String,
            onHTTPResponse: @escaping @Sendable (HTTPURLResponse) -> Void
        ) {
            self.requestURL = requestURL
            self.requestTarget = requestTarget
            self.headers = headers
            self.secWebSocketKey = secWebSocketKey
            self.onHTTPResponse = onHTTPResponse
        }
    }

    private let context: UpgradeContext?
    private var headerBuffer = Data()
    private var upgraded = false

    required init(framer: NWProtocolFramer.Instance) {
        self.context = framer.options[Self.contextKey] as? UpgradeContext
    }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        guard let context else {
            framer.markFailed(error: .posix(.EINVAL))
            return .ready
        }
        var lines: [String] = [
            "GET \(context.requestTarget) HTTP/1.1",
            "Host: localhost",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: \(context.secWebSocketKey)",
            "Sec-WebSocket-Version: 13",
        ]
        for (name, value) in context.headers {
            let sanitizedName = name
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
                .replacingOccurrences(of: ":", with: "")
                .trimmingCharacters(in: .whitespaces)
            guard !sanitizedName.isEmpty else { continue }
            let lower = sanitizedName.lowercased()
            if lower == "host" || lower == "upgrade" || lower == "connection"
                || lower == "sec-websocket-key" || lower == "sec-websocket-version" {
                continue
            }
            let sanitizedValue = value
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
            lines.append("\(sanitizedName): \(sanitizedValue)")
        }
        let payload = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        framer.writeOutput(data: payload)
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !upgraded else { return 0 }
        guard let context else {
            framer.markFailed(error: .posix(.EINVAL))
            return 0
        }

        while !upgraded {
            var completedHead: Data?
            var trailingBytes = Data()
            var parseError = false

            let parsed = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 4096) { buffer, isComplete in
                guard let buffer, !buffer.isEmpty else {
                    if isComplete { parseError = true }
                    return 0
                }
                let incoming = Data(buffer)
                headerBuffer.append(incoming)

                if let range = headerBuffer.range(of: Self.headerTerminator) {
                    completedHead = Data(headerBuffer.prefix(range.lowerBound))
                    trailingBytes = Data(headerBuffer.suffix(from: range.upperBound))
                    headerBuffer.removeAll(keepingCapacity: false)
                    return incoming.count
                }

                if headerBuffer.count > Self.maxHeaderBytes || isComplete {
                    parseError = true
                    return incoming.count
                }
                return incoming.count
            }

            if parseError {
                framer.markFailed(error: .posix(.EPROTO))
                return 0
            }

            if let completedHead {
                finishHandshake(
                    framer: framer,
                    context: context,
                    headBytes: completedHead,
                    trailingBytes: trailingBytes
                )
                return 0
            }

            if !parsed {
                return 1
            }
        }
        return 0
    }

    func handleOutput(
        framer: NWProtocolFramer.Instance,
        message: NWProtocolFramer.Message,
        messageLength: Int,
        isComplete: Bool
    ) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}

    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }

    func cleanup(framer: NWProtocolFramer.Instance) {}

    private func finishHandshake(
        framer: NWProtocolFramer.Instance,
        context: UpgradeContext,
        headBytes: Data,
        trailingBytes: Data
    ) {
        let text = String(decoding: headBytes, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            framer.markFailed(error: .posix(.EPROTO))
            return
        }
        let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2,
              parts[0].hasPrefix("HTTP/"),
              let statusCode = Int(parts[1]),
              (100...599).contains(statusCode) else {
            framer.markFailed(error: .posix(.EPROTO))
            return
        }

        var headers: [String: String] = [:]
        var acceptHeader: String?
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            headers[name] = value
            if name.caseInsensitiveCompare("Sec-WebSocket-Accept") == .orderedSame {
                acceptHeader = value
            }
        }

        if let response = HTTPURLResponse(
            url: context.requestURL,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) {
            context.onHTTPResponse(response)
        }

        let expectedAccept = Self.expectedAccept(for: context.secWebSocketKey)
        guard statusCode == 101, acceptHeader == expectedAccept else {
            framer.markFailed(error: .posix(.ECONNREFUSED))
            return
        }

        upgraded = true
        framer.passThroughOutput()
        framer.markReady()

        // Deliver any WebSocket frame bytes that arrived in the same read as the
        // 101 HTTP response headers before switching the input side to pass-through.
        if !trailingBytes.isEmpty {
            framer.deliverInput(
                data: trailingBytes,
                message: NWProtocolFramer.Message(instance: framer),
                isComplete: false
            )
        }

        // Drain any remaining bytes already buffered in the framer before pass-through.
        while true {
            var chunk = Data()
            var sawEOF = false
            let gotData = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 65_536) { buffer, isComplete in
                sawEOF = isComplete
                guard let buffer, !buffer.isEmpty else { return 0 }
                chunk = Data(buffer)
                return chunk.count
            }
            if !chunk.isEmpty {
                framer.deliverInput(
                    data: chunk,
                    message: NWProtocolFramer.Message(instance: framer),
                    isComplete: sawEOF
                )
            }
            if !gotData || chunk.isEmpty || sawEOF {
                break
            }
        }
        framer.passThroughInput()
    }

    static func expectedAccept(for key: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((key + wsGUID).utf8))
        return Data(digest).base64EncodedString()
    }

    static func makeRandomKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }
}

/// Persistent WebSocket transport over a same-Mac owner Unix socket using
/// `NWConnection(.unix)` + `NWProtocolWebSocket`.
final class UnixSocketWebSocketTransport: @unchecked Sendable {
    private static let ioQueue = DispatchQueue(label: "dev.chenda.oppi.unix-ws", qos: .userInitiated)

    private struct State {
        var connection: NWConnection?
        var isReady = false
        var taskState: URLSessionTask.State = .suspended
        var response: URLResponse?
        var closeCode: URLSessionWebSocketTask.CloseCode = .invalid
        var terminalError: Error?
        var pendingReceives: [CheckedContinuation<URLSessionWebSocketTask.Message, Error>] = []
    }

    private let socketPath: String
    private let request: URLRequest
    private let maximumMessageSize: Int?
    private let state = Mutex(State())

    private init(socketPath: String, request: URLRequest, maximumMessageSize: Int?) {
        self.socketPath = socketPath
        self.request = request
        self.maximumMessageSize = maximumMessageSize
    }

    deinit {
        let connection = state.withLock { state -> NWConnection? in
            let conn = state.connection
            state.connection = nil
            state.isReady = false
            return conn
        }
        connection?.cancel()
    }

    @MainActor
    static func makeTransport(
        socketPath: String,
        request: URLRequest,
        maximumMessageSize: Int? = nil
    ) -> PersistentWebSocketTransport {
        let transport = UnixSocketWebSocketTransport(
            socketPath: socketPath,
            request: request,
            maximumMessageSize: maximumMessageSize
        )
        return PersistentWebSocketTransport(
            identity: transport,
            resume: { transport.resume() },
            receive: { try await transport.receive() },
            send: { message in try await transport.send(message) },
            sendPing: { handler in transport.sendPing(handler) },
            cancel: { code, reason in transport.cancel(with: code, reason: reason) },
            state: { transport.currentState() },
            response: { transport.currentResponse() },
            closeCode: { transport.currentCloseCode() }
        )
    }

    private func resume() {
        let shouldStart = state.withLock { state -> Bool in
            guard state.taskState == .suspended else { return false }
            state.taskState = .running
            return true
        }
        guard shouldStart else { return }

        Self.ioQueue.async { [weak self] in
            self?.startConnection()
        }
    }

    private func startConnection() {
        guard let url = request.url else {
            fail(URLError(.badURL))
            return
        }

        do {
            try LocalSocketTrust.verifyOwnership(socketPath: socketPath)
        } catch let trustError as LocalSocketTrustError {
            let error = trustError.isSecurityViolation
                ? URLError(.serverCertificateUntrusted, userInfo: [NSLocalizedDescriptionKey: trustError.localizedDescription])
                : URLError(.cannotConnectToHost, userInfo: [NSLocalizedDescriptionKey: trustError.localizedDescription])
            fail(error)
            return
        } catch {
            fail(URLError(.cannotConnectToHost))
            return
        }

        let headers: [(String, String)] = (request.allHTTPHeaderFields ?? [:]).map { ($0.key, $0.value) }
        let upgradeContext = UnixWebSocketUpgradeFramer.UpgradeContext(
            requestURL: url,
            requestTarget: UnixSocketURLProtocol.requestTarget(for: url),
            headers: headers,
            secWebSocketKey: UnixWebSocketUpgradeFramer.makeRandomKey(),
            onHTTPResponse: { [weak self] httpResponse in
                self?.state.withLock { $0.response = httpResponse }
            }
        )

        let params = NWParameters.tcp
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.skipHandshake = true
        wsOptions.autoReplyPing = true
        if let maximumMessageSize {
            wsOptions.maximumMessageSize = maximumMessageSize
        }

        let upgradeOptions = NWProtocolFramer.Options(definition: UnixWebSocketUpgradeFramer.definition)
        upgradeOptions[UnixWebSocketUpgradeFramer.contextKey] = upgradeContext
        params.defaultProtocolStack.applicationProtocols = [wsOptions, upgradeOptions]

        let connection = NWConnection(to: .unix(path: socketPath), using: params)
        connection.stateUpdateHandler = { [weak self, weak connection] newState in
            guard let self else { return }
            switch newState {
            case .ready:
                self.state.withLock { state in
                    if let connection, state.connection === connection {
                        state.isReady = true
                    }
                }
            case .failed(let error):
                self.fail(Self.mapNWError(error))
            case .waiting(let error):
                self.fail(Self.mapNWError(error))
            case .cancelled:
                self.fail(URLError(.cancelled))
            default:
                break
            }
        }

        let installResult: (installed: Bool, pending: [CheckedContinuation<URLSessionWebSocketTask.Message, Error>], error: Error) = state.withLock { state in
            let pending = state.pendingReceives
            state.pendingReceives.removeAll()
            guard state.taskState == .running else {
                return (false, pending, state.terminalError ?? URLError(.cancelled))
            }
            state.connection = connection
            return (true, pending, URLError(.cancelled))
        }

        guard installResult.installed else {
            connection.cancel()
            for continuation in installResult.pending {
                continuation.resume(throwing: installResult.error)
            }
            return
        }

        connection.start(queue: Self.ioQueue)

        for continuation in installResult.pending {
            receiveNextMessage(over: connection, continuation: continuation)
        }
    }

    private func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { continuation in
            let action: (NWConnection?, Error?) = state.withLock { state in
                if let error = state.terminalError {
                    return (nil, error)
                }
                if state.taskState == .canceling || state.taskState == .completed {
                    return (nil, URLError(.cancelled))
                }
                if let connection = state.connection {
                    return (connection, nil)
                }
                state.pendingReceives.append(continuation)
                return (nil, nil)
            }
            if let error = action.1 {
                continuation.resume(throwing: error)
            } else if let connection = action.0 {
                receiveNextMessage(over: connection, continuation: continuation)
            }
        }
    }

    private func receiveNextMessage(
        over connection: NWConnection,
        continuation: CheckedContinuation<URLSessionWebSocketTask.Message, Error>,
        accumulatedOpcode: NWProtocolWebSocket.Opcode? = nil,
        accumulatedData: Data = Data()
    ) {
        connection.receiveMessage { [weak self] content, context, isComplete, error in
            guard let self else {
                continuation.resume(throwing: URLError(.cancelled))
                return
            }
            if let error {
                let mapped = Self.mapNWError(error)
                self.finishConnection(with: mapped)
                continuation.resume(throwing: mapped)
                return
            }

            if let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                switch wsMeta.opcode {
                case .text, .binary:
                    var payload = accumulatedData
                    if let content, !content.isEmpty {
                        payload.append(content)
                    }
                    if isComplete {
                        if wsMeta.opcode == .text {
                            continuation.resume(returning: .string(String(decoding: payload, as: UTF8.self)))
                        } else {
                            continuation.resume(returning: .data(payload))
                        }
                    } else {
                        self.receiveNextMessage(
                            over: connection,
                            continuation: continuation,
                            accumulatedOpcode: wsMeta.opcode,
                            accumulatedData: payload
                        )
                    }
                    return
                case .cont:
                    var payload = accumulatedData
                    if let content, !content.isEmpty {
                        payload.append(content)
                    }
                    if isComplete, let opcode = accumulatedOpcode {
                        if opcode == .text {
                            continuation.resume(returning: .string(String(decoding: payload, as: UTF8.self)))
                        } else {
                            continuation.resume(returning: .data(payload))
                        }
                    } else {
                        self.receiveNextMessage(
                            over: connection,
                            continuation: continuation,
                            accumulatedOpcode: accumulatedOpcode,
                            accumulatedData: payload
                        )
                    }
                    return
                case .close:
                    let code = Self.mapCloseCode(wsMeta.closeCode)
                    let closedError = URLError(.networkConnectionLost)
                    self.finishConnection(with: closedError, closeCode: code)
                    continuation.resume(throwing: closedError)
                    return
                case .ping, .pong:
                    self.receiveNextMessage(
                        over: connection,
                        continuation: continuation,
                        accumulatedOpcode: accumulatedOpcode,
                        accumulatedData: accumulatedData
                    )
                    return
                @unknown default:
                    self.receiveNextMessage(
                        over: connection,
                        continuation: continuation,
                        accumulatedOpcode: accumulatedOpcode,
                        accumulatedData: accumulatedData
                    )
                    return
                }
            }

            if isComplete {
                let eof = URLError(.networkConnectionLost)
                self.finishConnection(with: eof)
                continuation.resume(throwing: eof)
                return
            }

            if let content, !content.isEmpty {
                continuation.resume(returning: .data(content))
                return
            }
            self.receiveNextMessage(
                over: connection,
                continuation: continuation,
                accumulatedOpcode: accumulatedOpcode,
                accumulatedData: accumulatedData
            )
        }
    }

    private func send(_ message: URLSessionWebSocketTask.Message) async throws {
        let connection = try await waitForConnection()
        let (opcode, data): (NWProtocolWebSocket.Opcode, Data) = switch message {
        case .string(let text): (.text, Data(text.utf8))
        case .data(let payload): (.binary, payload)
        @unknown default: (.binary, Data())
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "unix.ws.send", metadata: [metadata])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: Self.mapNWError(error))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func waitForConnection() async throws -> NWConnection {
        if let existing = state.withLock({ $0.connection }) {
            return existing
        }
        // Resume starts connection creation on ioQueue; hop once through ioQueue so it is installed.
        return try await withCheckedThrowingContinuation { continuation in
            Self.ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: URLError(.cancelled))
                    return
                }
                let result: Result<NWConnection, Error> = self.state.withLock { state in
                    if let error = state.terminalError { return .failure(error) }
                    if let conn = state.connection { return .success(conn) }
                    return .failure(URLError(.cannotConnectToHost))
                }
                continuation.resume(with: result)
            }
        }
    }

    private func sendPing(_ handler: @escaping @Sendable (Error?) -> Void) {
        let once = Mutex(false)
        let complete: @Sendable (Error?) -> Void = { error in
            let first = once.withLock { fired -> Bool in
                guard !fired else { return false }
                fired = true
                return true
            }
            if first { handler(error) }
        }

        Self.ioQueue.async { [weak self] in
            guard let self else {
                complete(URLError(.cancelled))
                return
            }
            let connection = self.state.withLock { $0.connection }
            guard let connection else {
                complete(URLError(.notConnectedToInternet))
                return
            }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
            metadata.setPongHandler(Self.ioQueue) { error in
                complete(error.map(Self.mapNWError))
            }
            let context = NWConnection.ContentContext(identifier: "unix.ws.ping", metadata: [metadata])
            connection.send(content: Data(), contentContext: context, isComplete: true, completion: .contentProcessed { error in
                if let error {
                    complete(Self.mapNWError(error))
                }
            })
        }
    }

    private func cancel(with code: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let (connection, wasReady, pending) = state.withLock { state -> (NWConnection?, Bool, [CheckedContinuation<URLSessionWebSocketTask.Message, Error>]) in
            let conn = state.connection
            let ready = state.isReady
            let pending = state.pendingReceives
            state.pendingReceives.removeAll()
            state.taskState = .canceling
            if state.closeCode == .invalid {
                state.closeCode = code
            }
            if state.terminalError == nil {
                state.terminalError = URLError(.cancelled)
            }
            state.connection = nil
            state.isReady = false
            return (conn, ready, pending)
        }
        for continuation in pending {
            continuation.resume(throwing: URLError(.cancelled))
        }
        guard let connection else { return }

        Self.ioQueue.async {
            guard wasReady, let nwCode = Self.toNWCloseCode(code) else {
                connection.cancel()
                return
            }
            let cancelled = Mutex(false)
            let cancelOnce: @Sendable () -> Void = {
                let first = cancelled.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if first {
                    connection.cancel()
                }
            }

            // Guarantee cancellation even if the peer stopped reading and `.contentProcessed` never fires.
            Self.ioQueue.asyncAfter(deadline: .now() + .milliseconds(250), execute: cancelOnce)

            let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
            metadata.closeCode = nwCode
            let context = NWConnection.ContentContext(identifier: "unix.ws.close", metadata: [metadata])
            connection.send(content: reason, contentContext: context, isComplete: true, completion: .contentProcessed { _ in
                cancelOnce()
            })
        }
    }

    private func currentState() -> URLSessionTask.State {
        state.withLock { $0.taskState }
    }

    private func currentResponse() -> URLResponse? {
        state.withLock { $0.response }
    }

    private func currentCloseCode() -> URLSessionWebSocketTask.CloseCode {
        state.withLock { $0.closeCode }
    }

    private func finishConnection(
        with error: Error,
        closeCode: URLSessionWebSocketTask.CloseCode? = nil
    ) {
        let (connection, pending) = state.withLock { state -> (NWConnection?, [CheckedContinuation<URLSessionWebSocketTask.Message, Error>]) in
            let conn = state.connection
            let pending = state.pendingReceives
            state.pendingReceives.removeAll()
            state.connection = nil
            state.isReady = false
            state.taskState = .completed
            if let closeCode, state.closeCode == .invalid {
                state.closeCode = closeCode
            }
            if state.terminalError == nil {
                state.terminalError = error
            }
            return (conn, pending)
        }
        connection?.cancel()
        for continuation in pending {
            continuation.resume(throwing: error)
        }
    }

    private func fail(_ error: Error) {
        finishConnection(with: error)
    }

    private static func mapCloseCode(_ code: NWProtocolWebSocket.CloseCode) -> URLSessionWebSocketTask.CloseCode {
        let raw: UInt16
        switch code {
        case .protocolCode(let defined):
            raw = defined.rawValue
        case .applicationCode(let value):
            raw = value
        case .privateCode(let value):
            raw = value
        @unknown default:
            return .invalid
        }
        return URLSessionWebSocketTask.CloseCode(rawValue: Int(raw)) ?? .invalid
    }

    private static func toNWCloseCode(_ code: URLSessionWebSocketTask.CloseCode) -> NWProtocolWebSocket.CloseCode? {
        let raw = code.rawValue
        guard raw >= 1000, raw <= Int(UInt16.max) else { return nil }
        return try? NWProtocolWebSocket.CloseCode(rawValue: UInt16(raw))
    }

    private static func mapNWError(_ error: NWError) -> Error {
        if case .posix(let code) = error {
            if code == .EMSGSIZE {
                return NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(code.rawValue),
                    userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]
                )
            }
            if code == .ETIMEDOUT {
                return URLError(.timedOut)
            }
        }
        return URLError(
            .cannotConnectToHost,
            userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]
        )
    }
}
