import Darwin
import Foundation

/// Minimal local HTTP/1.1 server on `127.0.0.1` for streaming hand-written Anthropic Messages SSE responses
/// over real TCP + URLSession sockets inside tests. Supports scripted sequential responses and mid-stream stalls.
final class AnthropicStubServer: @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data

        var jsonBody: [String: Any]? {
            (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        }
    }

    struct ScriptedResponse: @unchecked Sendable {
        let statusCode: Int
        let statusText: String
        let headers: [(String, String)]
        let chunks: [String]
        let chunkDelayMs: Int
        let stallAfterChunks: Bool
        let onStalled: (@Sendable () -> Void)?
        let onDisconnect: (@Sendable () -> Void)?
        /// Chunk index → a gate the response waits on before sending that chunk; `stop()` opens every gate.
        var holds: [Int: DispatchSemaphore] = [:]

        static func sse(
            _ chunks: [String],
            chunkDelayMs: Int = 2,
            holds: [Int: DispatchSemaphore] = [:],
            stallAfterChunks: Bool = false,
            onStalled: (@Sendable () -> Void)? = nil,
            onDisconnect: (@Sendable () -> Void)? = nil
        ) -> ScriptedResponse {
            ScriptedResponse(
                statusCode: 200,
                statusText: "OK",
                headers: [
                    ("Content-Type", "text/event-stream; charset=utf-8"),
                    ("Cache-Control", "no-cache"),
                ],
                chunks: chunks,
                chunkDelayMs: chunkDelayMs,
                stallAfterChunks: stallAfterChunks,
                onStalled: onStalled,
                onDisconnect: onDisconnect,
                holds: holds
            )
        }

        static func redirect(to location: String) -> ScriptedResponse {
            ScriptedResponse(
                statusCode: 302,
                statusText: "Found",
                headers: [("Location", location), ("Content-Length", "0")],
                chunks: [],
                chunkDelayMs: 0,
                stallAfterChunks: false,
                onStalled: nil,
                onDisconnect: nil
            )
        }

        static func json(status: Int, statusText: String, body: String) -> ScriptedResponse {
            ScriptedResponse(
                statusCode: status,
                statusText: statusText,
                headers: [("Content-Type", "application/json")],
                chunks: [body],
                chunkDelayMs: 0,
                stallAfterChunks: false,
                onStalled: nil,
                onDisconnect: nil
            )
        }
    }

    enum Failure: Error {
        case posix(String, Int32)
    }

    let port: UInt16
    var baseURL: String { "http://127.0.0.1:\(port)" }

    private let listenFD: Int32
    private let lock = NSLock()
    private var stopped = false
    private var responses: [ScriptedResponse]
    private var responseIndex = 0
    /// Answers each request in place of the scripted list, from any thread.
    private let handler: (@Sendable (RecordedRequest) -> ScriptedResponse)?
    private var recorded: [RecordedRequest] = []
    private var activeClients: Set<Int32> = []
    private var stallSemaphores: [DispatchSemaphore] = []
    private let acceptQueue = DispatchQueue(label: "PiDeviceKit.AnthropicStubServer.accept")
    private let workerQueue = DispatchQueue(label: "PiDeviceKit.AnthropicStubServer.worker", attributes: .concurrent)

    convenience init(responses: [ScriptedResponse]) throws {
        try self.init(responses: responses, handler: nil)
    }

    /// A server that answers every request with `handler`'s response.
    convenience init(handler: @escaping @Sendable (RecordedRequest) -> ScriptedResponse) throws {
        try self.init(responses: [], handler: handler)
    }

    private init(responses: [ScriptedResponse], handler: (@Sendable (RecordedRequest) -> ScriptedResponse)?) throws {
        self.responses = responses
        self.handler = handler

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.posix("socket", errno) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw Failure.posix("bind", err)
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw Failure.posix("listen", err)
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &addrLen)
            }
        }
        guard nameResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw Failure.posix("getsockname", err)
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    deinit {
        stop()
    }

    var requests: [RecordedRequest] {
        lock.withLock { recorded }
    }

    func stop() {
        let (clients, semaphores, shouldClose): ([Int32], [DispatchSemaphore], Bool) = lock.withLock {
            if stopped { return ([], [], false) }
            stopped = true
            let clients = Array(activeClients)
            let semaphores = stallSemaphores
            stallSemaphores.removeAll()
            return (clients, semaphores, true)
        }
        guard shouldClose else { return }
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        for fd in clients {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        for sem in semaphores {
            sem.signal()
        }
    }

    private func acceptLoop() {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let isStopped = lock.withLock { () -> Bool in
                if stopped { return true }
                activeClients.insert(clientFD)
                return false
            }
            if isStopped {
                Darwin.close(clientFD)
                break
            }
            workerQueue.async { [weak self] in
                self?.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer {
            lock.withLock { _ = activeClients.remove(fd) }
            Darwin.close(fd)
        }
        guard let request = readHTTPRequest(fd) else { return }
        let scripted: ScriptedResponse? = lock.withLock {
            recorded.append(request)
            if let handler { return handler(request) }
            guard responseIndex < responses.count else { return nil }
            let next = responses[responseIndex]
            responseIndex += 1
            return next
        }
        guard let response = scripted else {
            let body = Data(#"{"type":"error","error":{"type":"api_error","message":"no scripted response left"}}"#.utf8)
            let head = "HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            _ = sendAll(fd, Data(head.utf8))
            _ = sendAll(fd, body)
            return
        }

        var headerLines = ["HTTP/1.1 \(response.statusCode) \(response.statusText)"]
        for (name, value) in response.headers {
            headerLines.append("\(name): \(value)")
        }
        headerLines.append("Transfer-Encoding: chunked")
        headerLines.append("Connection: close")
        headerLines.append("")
        headerLines.append("")
        guard sendAll(fd, Data(headerLines.joined(separator: "\r\n").utf8)) else { return }

        for (index, chunk) in response.chunks.enumerated() {
            if let hold = response.holds[index] {
                let alreadyStopped = lock.withLock { () -> Bool in
                    if stopped { return true }
                    stallSemaphores.append(hold)
                    return false
                }
                if !alreadyStopped { hold.wait() }
            }
            let bytes = Data(chunk.utf8)
            guard sendChunk(fd, bytes) else { return }
            if response.chunkDelayMs > 0 {
                usleep(useconds_t(response.chunkDelayMs * 1000))
            }
        }

        if response.stallAfterChunks {
            let sem = DispatchSemaphore(value: 0)
            let alreadyStopped = lock.withLock { () -> Bool in
                if stopped { return true }
                stallSemaphores.append(sem)
                return false
            }
            response.onStalled?()
            var disconnected = false
            if !alreadyStopped {
                // Keep the TCP connection open until the server stops or the client disconnects.
                while !lock.withLock({ stopped }) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
                    let ready = poll(&pfd, 1, 50)
                    if ready > 0 {
                        var byte: UInt8 = 0
                        let n = Darwin.recv(fd, &byte, 1, MSG_PEEK)
                        if n <= 0 {
                            disconnected = true
                            break
                        }
                    }
                    if sem.wait(timeout: .now()) == .success { break }
                }
            }
            if disconnected { response.onDisconnect?() }
            return
        }

        _ = sendAll(fd, Data("0\r\n\r\n".utf8))
    }

    private func readHTTPRequest(_ fd: Int32) -> RecordedRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        var headerEndRange: Range<Data.Index>?

        while headerEndRange == nil {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(chunk, count: n)
            headerEndRange = buffer.range(of: separator)
        }

        guard let range = headerEndRange else { return nil }
        let headerData = buffer.subdata(in: 0 ..< range.lowerBound)
        var bodyData = buffer.subdata(in: range.upperBound ..< buffer.count)

        guard let headerString = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        if let lengthString = headers["content-length"], let contentLength = Int(lengthString) {
            while bodyData.count < contentLength {
                let n = Darwin.recv(fd, &chunk, chunk.count, 0)
                if n <= 0 { break }
                bodyData.append(chunk, count: n)
            }
            if bodyData.count > contentLength {
                bodyData = bodyData.prefix(contentLength)
            }
        } else if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            bodyData = decodeChunkedBody(fd, initial: bodyData)
        }

        return RecordedRequest(method: method, path: path, headers: headers, body: bodyData)
    }

    private func decodeChunkedBody(_ fd: Int32, initial: Data) -> Data {
        var raw = initial
        var decoded = Data()
        var temp = [UInt8](repeating: 0, count: 4096)
        let crlf = Data("\r\n".utf8)

        func ensureBytes(_ count: Int) -> Bool {
            while raw.count < count {
                let n = Darwin.recv(fd, &temp, temp.count, 0)
                if n <= 0 { return false }
                raw.append(temp, count: n)
            }
            return true
        }

        while true {
            var lineEnd = raw.range(of: crlf)
            while lineEnd == nil {
                let n = Darwin.recv(fd, &temp, temp.count, 0)
                if n <= 0 { return decoded }
                raw.append(temp, count: n)
                lineEnd = raw.range(of: crlf)
            }
            guard let end = lineEnd else { break }
            let sizeLine = String(decoding: raw[..<end.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init) ?? ""
            raw.removeSubrange(0 ..< end.upperBound)
            guard let size = Int(sizeLine.trimmingCharacters(in: .whitespaces), radix: 16) else { break }
            if size == 0 { break }
            guard ensureBytes(size + 2) else { break }
            decoded.append(raw.prefix(size))
            raw.removeFirst(size + 2)
        }
        return decoded
    }

    private func sendChunk(_ fd: Int32, _ data: Data) -> Bool {
        if data.isEmpty { return true }
        var frame = Data("\(String(data.count, radix: 16))\r\n".utf8)
        frame.append(data)
        frame.append(Data("\r\n".utf8))
        return sendAll(fd, frame)
    }

    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }
    }
}

/// Hand-written Anthropic Messages SSE frame builders.
enum AnthropicSSE {
    static func event(_ name: String, _ payload: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let json = String(decoding: data, as: UTF8.self)
        return "event: \(name)\ndata: \(json)\n\n"
    }

    static func toolUse(
        messageId: String = "msg_stub_tool_1",
        model: String = "claude-sonnet-5-5",
        toolCallId: String = "toolu_stub_1",
        toolName: String,
        input: [String: Any]
    ) throws -> [String] {
        let inputData = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
        let inputJSON = String(decoding: inputData, as: UTF8.self)
        // Split input JSON into multiple chunks to exercise incremental streaming.
        let chunkSize = max(1, inputJSON.count / 3)
        var jsonParts: [String] = []
        var cursor = inputJSON.startIndex
        while cursor < inputJSON.endIndex {
            let next = inputJSON.index(cursor, offsetBy: chunkSize, limitedBy: inputJSON.endIndex) ?? inputJSON.endIndex
            jsonParts.append(String(inputJSON[cursor ..< next]))
            cursor = next
        }

        var frames: [String] = []
        frames.append(try event("message_start", [
            "type": "message_start",
            "message": [
                "id": messageId,
                "type": "message",
                "role": "assistant",
                "model": model,
                "content": [],
                "stop_reason": NSNull(),
                "stop_sequence": NSNull(),
                "usage": ["input_tokens": 120, "output_tokens": 1],
            ],
        ]))
        frames.append(try event("content_block_start", [
            "type": "content_block_start",
            "index": 0,
            "content_block": [
                "type": "tool_use",
                "id": toolCallId,
                "name": toolName,
                "input": [String: Any](),
            ],
        ]))
        for part in jsonParts {
            frames.append(try event("content_block_delta", [
                "type": "content_block_delta",
                "index": 0,
                "delta": [
                    "type": "input_json_delta",
                    "partial_json": part,
                ],
            ]))
        }
        frames.append(try event("content_block_stop", [
            "type": "content_block_stop",
            "index": 0,
        ]))
        frames.append(try event("message_delta", [
            "type": "message_delta",
            "delta": [
                "stop_reason": "tool_use",
                "stop_sequence": NSNull(),
            ],
            "usage": ["output_tokens": 32],
        ]))
        frames.append(try event("message_stop", [
            "type": "message_stop",
        ]))
        return frames
    }

    static func text(
        messageId: String = "msg_stub_text_1",
        model: String = "claude-sonnet-5-5",
        chunks: [String]
    ) throws -> [String] {
        var frames = try partialText(messageId: messageId, model: model, chunks: chunks)
        frames.append(try event("content_block_stop", [
            "type": "content_block_stop",
            "index": 0,
        ]))
        frames.append(try event("message_delta", [
            "type": "message_delta",
            "delta": [
                "stop_reason": "end_turn",
                "stop_sequence": NSNull(),
            ],
            "usage": ["output_tokens": 18],
        ]))
        frames.append(try event("message_stop", [
            "type": "message_stop",
        ]))
        return frames
    }

    /// Streams the start of a text response and omits `message_stop`, for simulating a mid-stream stall.
    static func partialText(
        messageId: String = "msg_stub_partial_1",
        model: String = "claude-sonnet-5-5",
        chunks: [String]
    ) throws -> [String] {
        var frames: [String] = []
        frames.append(try event("message_start", [
            "type": "message_start",
            "message": [
                "id": messageId,
                "type": "message",
                "role": "assistant",
                "model": model,
                "content": [],
                "stop_reason": NSNull(),
                "stop_sequence": NSNull(),
                "usage": ["input_tokens": 140, "output_tokens": 1],
            ],
        ]))
        frames.append(try event("content_block_start", [
            "type": "content_block_start",
            "index": 0,
            "content_block": [
                "type": "text",
                "text": "",
            ],
        ]))
        for chunk in chunks {
            frames.append(try event("content_block_delta", [
                "type": "content_block_delta",
                "index": 0,
                "delta": [
                    "type": "text_delta",
                    "text": chunk,
                ],
            ]))
        }
        return frames
    }
}

/// Hand-written OpenAI Chat Completions (used by OpenRouter) SSE frame builders.
enum OpenAICompletionsSSE {
    static func chunk(_ payload: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let json = String(decoding: data, as: UTF8.self)
        return "data: \(json)\n\n"
    }

    static func toolCall(
        completionId: String = "chatcmpl_or_tool_1",
        model: String,
        toolCallId: String = "call_or_write_1",
        toolName: String,
        arguments: [String: Any]
    ) throws -> [String] {
        let argsData = try JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
        let argsJSON = String(decoding: argsData, as: UTF8.self)
        let chunkSize = max(1, argsJSON.count / 3)
        var argParts: [String] = []
        var cursor = argsJSON.startIndex
        while cursor < argsJSON.endIndex {
            let next = argsJSON.index(cursor, offsetBy: chunkSize, limitedBy: argsJSON.endIndex) ?? argsJSON.endIndex
            argParts.append(String(argsJSON[cursor ..< next]))
            cursor = next
        }

        var frames: [String] = []
        frames.append(try chunk([
            "id": completionId,
            "object": "chat.completion.chunk",
            "created": 1_770_000_000,
            "model": model,
            "choices": [[
                "index": 0,
                "delta": [
                    "role": "assistant",
                    "tool_calls": [[
                        "index": 0,
                        "id": toolCallId,
                        "type": "function",
                        "function": [
                            "name": toolName,
                            "arguments": "",
                        ],
                    ]],
                ],
                "finish_reason": NSNull(),
            ]],
        ]))
        for part in argParts {
            frames.append(try chunk([
                "id": completionId,
                "object": "chat.completion.chunk",
                "created": 1_770_000_000,
                "model": model,
                "choices": [[
                    "index": 0,
                    "delta": [
                        "tool_calls": [[
                            "index": 0,
                            "function": ["arguments": part],
                        ]],
                    ],
                    "finish_reason": NSNull(),
                ]],
            ]))
        }
        frames.append(try chunk([
            "id": completionId,
            "object": "chat.completion.chunk",
            "created": 1_770_000_000,
            "model": model,
            "choices": [[
                "index": 0,
                "delta": [String: Any](),
                "finish_reason": "tool_calls",
            ]],
            "usage": [
                "prompt_tokens": 110,
                "completion_tokens": 24,
                "total_tokens": 134,
                "cost": 0.00012,
            ],
        ]))
        frames.append("data: [DONE]\n\n")
        return frames
    }

    static func text(
        completionId: String = "chatcmpl_or_text_1",
        model: String,
        chunks: [String]
    ) throws -> [String] {
        var frames: [String] = []
        for (index, part) in chunks.enumerated() {
            var delta: [String: Any] = ["content": part]
            if index == 0 {
                delta["role"] = "assistant"
            }
            frames.append(try chunk([
                "id": completionId,
                "object": "chat.completion.chunk",
                "created": 1_770_000_000,
                "model": model,
                "choices": [[
                    "index": 0,
                    "delta": delta,
                    "finish_reason": NSNull(),
                ]],
            ]))
        }
        frames.append(try chunk([
            "id": completionId,
            "object": "chat.completion.chunk",
            "created": 1_770_000_000,
            "model": model,
            "choices": [[
                "index": 0,
                "delta": [String: Any](),
                "finish_reason": "stop",
            ]],
            "usage": [
                "prompt_tokens": 150,
                "completion_tokens": 12,
                "total_tokens": 162,
                "cost": 0.00008,
            ],
        ]))
        frames.append("data: [DONE]\n\n")
        return frames
    }
}
