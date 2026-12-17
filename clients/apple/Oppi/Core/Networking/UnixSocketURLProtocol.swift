import Foundation
import Network
import Synchronization

/// Incremental HTTP/1.1 response parser used by `UnixSocketURLProtocol` and
/// `UnixSocketFileUploader`. Supports `Content-Length`, `Transfer-Encoding: chunked`,
/// interim `1xx` responses, bodyless responses (`HEAD`, `204`, `304`), and
/// connection-close EOF framing.
struct UnixHTTPResponseParser: Sendable {
    struct ParsedHead: Equatable, Sendable {
        let statusCode: Int
        let headers: [String: String]
    }

    enum StepResult: Equatable, Sendable {
        case head(ParsedHead)
        case body(Data)
        case finished
    }

    enum ParseError: Error, Equatable {
        case malformedStatusLine
        case malformedChunkSize
        case malformedChunkTerminator
        case incompleteResponse
        case headerTooLarge
    }

    private enum BodyMode {
        case none
        case contentLength(remaining: Int)
        case chunked(ChunkState)
        case untilEOF
    }

    private enum ChunkState {
        case sizeLine
        case payload(remaining: Int)
        case payloadCRLF
        case trailers
    }

    private static let maxHeaderBytes = 64 * 1024
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let crlf = Data([0x0D, 0x0A])

    private let requestMethod: String
    private var buffer = Data()
    private var headParsed = false
    private var bodyMode: BodyMode = .untilEOF
    private(set) var isFinished = false

    init(requestMethod: String) {
        self.requestMethod = requestMethod.uppercased()
    }

    mutating func feed(_ chunk: Data) throws -> [StepResult] {
        guard !isFinished else { return [] }
        if !chunk.isEmpty {
            buffer.append(chunk)
        }

        var events: [StepResult] = []
        while !headParsed {
            guard let range = buffer.range(of: Self.headerTerminator) else {
                if buffer.count > Self.maxHeaderBytes {
                    throw ParseError.headerTooLarge
                }
                return events
            }
            let headData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
            buffer.removeSubrange(buffer.startIndex..<range.upperBound)
            let head = try Self.parseHead(headData)

            // Interim 1xx responses (e.g. 100 Continue, 102 Processing, 103 Early Hints)
            // have no body and are followed by another response head on the same stream.
            if (100...199).contains(head.statusCode), head.statusCode != 101 {
                continue
            }

            headParsed = true
            bodyMode = Self.resolveBodyMode(method: requestMethod, statusCode: head.statusCode, headers: head.headers)
            events.append(.head(head))

            if case .none = bodyMode {
                isFinished = true
                events.append(.finished)
                return events
            }
        }

        try drainBody(into: &events)
        return events
    }

    mutating func finishEOF() throws -> [StepResult] {
        guard !isFinished else { return [] }
        guard headParsed else {
            throw ParseError.incompleteResponse
        }
        var events: [StepResult] = []
        switch bodyMode {
        case .untilEOF:
            if !buffer.isEmpty {
                events.append(.body(buffer))
                buffer.removeAll()
            }
            isFinished = true
            events.append(.finished)
            return events
        case .none:
            isFinished = true
            events.append(.finished)
            return events
        case .contentLength(let remaining):
            if remaining == 0 {
                isFinished = true
                events.append(.finished)
                return events
            }
            throw ParseError.incompleteResponse
        case .chunked:
            throw ParseError.incompleteResponse
        }
    }

    private mutating func drainBody(into events: inout [StepResult]) throws {
        switch bodyMode {
        case .none:
            isFinished = true
            events.append(.finished)

        case .untilEOF:
            if !buffer.isEmpty {
                events.append(.body(buffer))
                buffer.removeAll()
            }

        case .contentLength(var remaining):
            if remaining == 0 {
                isFinished = true
                events.append(.finished)
                return
            }
            if !buffer.isEmpty {
                let take = min(remaining, buffer.count)
                let slice = buffer.prefix(take)
                buffer.removeFirst(take)
                remaining -= take
                events.append(.body(Data(slice)))
                bodyMode = .contentLength(remaining: remaining)
                if remaining == 0 {
                    isFinished = true
                    events.append(.finished)
                }
            }

        case .chunked(var state):
            while true {
                switch state {
                case .sizeLine:
                    guard let lineRange = buffer.range(of: Self.crlf) else {
                        bodyMode = .chunked(state)
                        return
                    }
                    let lineData = buffer.subdata(in: buffer.startIndex..<lineRange.lowerBound)
                    buffer.removeSubrange(buffer.startIndex..<lineRange.upperBound)
                    let line = String(decoding: lineData, as: UTF8.self)
                    let sizeText = line.split(separator: ";", maxSplits: 1).first?
                        .trimmingCharacters(in: .whitespaces) ?? ""
                    guard !sizeText.isEmpty, let chunkSize = Int(sizeText, radix: 16), chunkSize >= 0 else {
                        throw ParseError.malformedChunkSize
                    }
                    state = chunkSize == 0 ? .trailers : .payload(remaining: chunkSize)

                case .payload(var remaining):
                    guard !buffer.isEmpty else {
                        bodyMode = .chunked(.payload(remaining: remaining))
                        return
                    }
                    let take = min(remaining, buffer.count)
                    let slice = buffer.prefix(take)
                    buffer.removeFirst(take)
                    remaining -= take
                    events.append(.body(Data(slice)))
                    if remaining == 0 {
                        state = .payloadCRLF
                    } else {
                        bodyMode = .chunked(.payload(remaining: remaining))
                        return
                    }

                case .payloadCRLF:
                    guard buffer.count >= 2 else {
                        bodyMode = .chunked(.payloadCRLF)
                        return
                    }
                    let ending = buffer.prefix(2)
                    guard ending == Self.crlf else {
                        throw ParseError.malformedChunkTerminator
                    }
                    buffer.removeFirst(2)
                    state = .sizeLine

                case .trailers:
                    if buffer.starts(with: Self.crlf) {
                        buffer.removeFirst(2)
                        isFinished = true
                        events.append(.finished)
                        bodyMode = .none
                        return
                    }
                    guard let range = buffer.range(of: Self.headerTerminator) else {
                        bodyMode = .chunked(.trailers)
                        return
                    }
                    buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                    isFinished = true
                    events.append(.finished)
                    bodyMode = .none
                    return
                }
            }
        }
    }

    private static func parseHead(_ data: Data) throws -> ParsedHead {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { throw ParseError.malformedStatusLine }
        let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2,
              parts[0].hasPrefix("HTTP/"),
              let statusCode = Int(parts[1]),
              (100...599).contains(statusCode) else {
            throw ParseError.malformedStatusLine
        }

        var headers: [String: String] = [:]
        var canonicalNames: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let rawName = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !rawName.isEmpty else { continue }
            let lower = rawName.lowercased()
            if let existingName = canonicalNames[lower], let existingValue = headers[existingName] {
                headers[existingName] = "\(existingValue), \(value)"
            } else {
                canonicalNames[lower] = rawName
                headers[rawName] = value
            }
        }
        return ParsedHead(statusCode: statusCode, headers: headers)
    }

    private static func resolveBodyMode(method: String, statusCode: Int, headers: [String: String]) -> BodyMode {
        if method == "HEAD" || statusCode == 101 || statusCode == 204 || statusCode == 304 {
            return .none
        }
        for (name, value) in headers {
            if name.caseInsensitiveCompare("Transfer-Encoding") == .orderedSame,
               value.lowercased().contains("chunked") {
                return .chunked(.sizeLine)
            }
        }
        for (name, value) in headers {
            if name.caseInsensitiveCompare("Content-Length") == .orderedSame,
               let length = Int(value.trimmingCharacters(in: .whitespaces)), length >= 0 {
                return length == 0 ? .none : .contentLength(remaining: length)
            }
        }
        return .untilEOF
    }
}

/// `URLProtocol` that carries HTTP/1.1 requests addressed to a synthetic
/// `UnixSocketURL` (`http://<encoded>.unix.oppi.invalid/...`) over
/// `NWConnection(to: .unix(path:))` after verifying socket directory and file
/// ownership (`LocalSocketTrust.verifyOwnership`).
final class UnixSocketURLProtocol: URLProtocol {
    private static let streamChunkSize = 65_536

    private final class ClientBlockBox: NSObject {
        let driver: SessionDriver
        let block: () -> Void

        init(driver: SessionDriver, block: @escaping () -> Void) {
            self.driver = driver
            self.block = block
        }
    }

    private final class SessionDriver: @unchecked Sendable {
        private let ioQueue = DispatchQueue(label: "dev.chenda.oppi.unix-http.conn", qos: .userInitiated)
        private let fallbackDeliveryQueue = DispatchQueue(label: "dev.chenda.oppi.unix-http.deliver", qos: .userInitiated)
        private let lock = NSLock()
        private let deliveryStopped = Mutex(false)

        private weak var owner: UnixSocketURLProtocol?
        private let clientThread: Thread?
        private let runLoopModes: [String]
        private var connection: NWConnection?
        private var timeoutItem: DispatchWorkItem?
        private var timeoutInterval: TimeInterval = 15
        private var activeBodyStream: InputStream?
        private var finished = false
        private var parser: UnixHTTPResponseParser

        init(
            owner: UnixSocketURLProtocol,
            method: String,
            clientThread: Thread?,
            runLoopModes: [String]
        ) {
            self.owner = owner
            self.parser = UnixHTTPResponseParser(requestMethod: method)
            self.clientThread = clientThread
            self.runLoopModes = runLoopModes
        }

        private var isFinished: Bool {
            lock.withLock { finished }
        }

        var isDeliveryStopped: Bool {
            deliveryStopped.withLock { $0 }
        }

        func start(request: URLRequest, url: URL, socketPath: String) {
            let interval = request.timeoutInterval > 0 ? request.timeoutInterval : 15
            lock.withLock { timeoutInterval = interval }
            ioQueue.async { [weak self] in
                self?.performRequest(request, url: url, socketPath: socketPath)
            }
        }

        func stop() {
            deliveryStopped.withLock { $0 = true }
            let (conn, item, stream) = lock.withLock { () -> (NWConnection?, DispatchWorkItem?, InputStream?) in
                finished = true
                let conn = connection
                let item = timeoutItem
                let stream = activeBodyStream
                connection = nil
                timeoutItem = nil
                activeBodyStream = nil
                return (conn, item, stream)
            }
            item?.cancel()
            conn?.cancel()
            stream?.close()
            if clientThread == nil {
                // Ensure any in-flight fallback delivery block completes before `stopLoading()` returns.
                fallbackDeliveryQueue.sync {}
            }
        }

        private func resetIdleTimer() {
            let previousItem = lock.withLock { () -> DispatchWorkItem? in
                guard !finished else { return nil }
                let old = timeoutItem
                let item = DispatchWorkItem { [weak self] in
                    self?.finishWithError(URLError(.timedOut))
                }
                timeoutItem = item
                ioQueue.asyncAfter(deadline: .now() + timeoutInterval, execute: item)
                return old
            }
            previousItem?.cancel()
        }

        private func enqueueClient(_ block: @escaping () -> Void) {
            guard !isDeliveryStopped, let owner else { return }
            if let clientThread {
                let box = ClientBlockBox(driver: self, block: block)
                owner.perform(
                    #selector(UnixSocketURLProtocol.runClientBlock(_:)),
                    on: clientThread,
                    with: box,
                    waitUntilDone: false,
                    modes: runLoopModes
                )
            } else {
                fallbackDeliveryQueue.async { [weak self] in
                    guard let self, !self.isDeliveryStopped else { return }
                    block()
                }
            }
        }

        private func performRequest(_ request: URLRequest, url: URL, socketPath: String) {
            guard !isFinished else { return }

            do {
                try LocalSocketTrust.verifyOwnership(socketPath: socketPath)
            } catch let trustError as LocalSocketTrustError {
                finishWithError(UnixSocketURLProtocol.mapTrustError(trustError))
                return
            } catch {
                finishWithError(URLError(.cannotConnectToHost))
                return
            }

            guard !isFinished else { return }

            let bodyData = request.httpBody
            let bodyStream = bodyData == nil ? request.httpBodyStream : nil
            let headBytes = UnixSocketURLProtocol.serializeRequestHead(
                request,
                url: url,
                contentLength: bodyStream == nil ? (bodyData?.count ?? 0) : nil,
                chunked: bodyStream != nil
            )

            let conn = NWConnection(to: .unix(path: socketPath), using: .tcp)
            let installed = lock.withLock { () -> Bool in
                guard !finished else { return false }
                connection = conn
                activeBodyStream = bodyStream
                return true
            }
            guard installed else {
                conn.cancel()
                return
            }

            resetIdleTimer()

            conn.stateUpdateHandler = { [weak self] newState in
                guard let self else { return }
                switch newState {
                case .ready:
                    self.resetIdleTimer()
                    if self.hasActiveBodyStream {
                        self.sendStreamingRequest(headBytes: headBytes, over: conn, url: url)
                    } else {
                        var payload = headBytes
                        if let bodyData, !bodyData.isEmpty {
                            payload.append(bodyData)
                        }
                        self.sendBufferedRequest(payload, over: conn, url: url)
                    }
                case .failed(let error):
                    self.finishWithError(UnixSocketURLProtocol.mapNWError(error))
                case .waiting(let error):
                    self.finishWithError(UnixSocketURLProtocol.mapNWError(error))
                default:
                    break
                }
            }
            conn.start(queue: ioQueue)
        }

        private var hasActiveBodyStream: Bool {
            lock.withLock { activeBodyStream != nil }
        }

        private func sendBufferedRequest(_ requestBytes: Data, over conn: NWConnection, url: URL) {
            guard !isFinished else { return }
            conn.send(content: requestBytes, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error {
                    self.finishWithError(UnixSocketURLProtocol.mapNWError(error))
                    return
                }
                self.resetIdleTimer()
                self.receiveNext(over: conn, url: url)
            })
        }

        private func sendStreamingRequest(
            headBytes: Data,
            over conn: NWConnection,
            url: URL
        ) {
            guard !isFinished else { return }
            lock.withLock { activeBodyStream }?.open()
            conn.send(content: headBytes, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error {
                    self.finishWithError(UnixSocketURLProtocol.mapNWError(error))
                    return
                }
                self.resetIdleTimer()
                self.sendNextStreamChunk(over: conn, url: url)
            })
        }

        private func sendNextStreamChunk(
            over conn: NWConnection,
            url: URL
        ) {
            guard !isFinished else { return }
            guard let stream = lock.withLock({ activeBodyStream }) else {
                receiveNext(over: conn, url: url)
                return
            }
            var buffer = [UInt8](repeating: 0, count: UnixSocketURLProtocol.streamChunkSize)
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 {
                finishWithError(stream.streamError ?? URLError(.cannotOpenFile))
                return
            }
            if count == 0 {
                let closedStream = lock.withLock { () -> InputStream? in
                    let s = activeBodyStream
                    activeBodyStream = nil
                    return s
                }
                closedStream?.close()
                conn.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if let error {
                        self.finishWithError(UnixSocketURLProtocol.mapNWError(error))
                        return
                    }
                    self.resetIdleTimer()
                    self.receiveNext(over: conn, url: url)
                })
                return
            }

            var frame = Data(String(format: "%x\r\n", count).utf8)
            frame.append(buffer, count: count)
            frame.append(contentsOf: [0x0D, 0x0A])
            conn.send(content: frame, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error {
                    self.finishWithError(UnixSocketURLProtocol.mapNWError(error))
                    return
                }
                self.resetIdleTimer()
                self.sendNextStreamChunk(over: conn, url: url)
            })
        }

        private func receiveNext(over conn: NWConnection, url: URL) {
            guard !isFinished else { return }
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
                guard let self else { return }
                if let error {
                    self.finishWithError(UnixSocketURLProtocol.mapNWError(error))
                    return
                }
                do {
                    if let content, !content.isEmpty {
                        self.resetIdleTimer()
                        let events = try self.lock.withLock { () throws -> [UnixHTTPResponseParser.StepResult] in
                            guard !self.finished else { return [] }
                            return try self.parser.feed(content)
                        }
                        self.deliver(events, url: url)
                        if self.isFinished { return }
                    }
                    if isComplete {
                        let events = try self.lock.withLock { () throws -> [UnixHTTPResponseParser.StepResult] in
                            guard !self.finished else { return [] }
                            return try self.parser.finishEOF()
                        }
                        self.deliver(events, url: url)
                        return
                    }
                    self.receiveNext(over: conn, url: url)
                } catch {
                    self.finishWithError(URLError(.badServerResponse))
                }
            }
        }

        private func deliver(_ events: [UnixHTTPResponseParser.StepResult], url: URL) {
            for event in events {
                guard !isFinished else { return }
                switch event {
                case .head(let head):
                    if let response = HTTPURLResponse(
                        url: url,
                        statusCode: head.statusCode,
                        httpVersion: "HTTP/1.1",
                        headerFields: head.headers
                    ) {
                        enqueueClient { [weak owner] in
                            guard let owner else { return }
                            owner.client?.urlProtocol(owner, didReceive: response, cacheStoragePolicy: .notAllowed)
                        }
                    }
                case .body(let data):
                    if !data.isEmpty {
                        enqueueClient { [weak owner] in
                            guard let owner else { return }
                            owner.client?.urlProtocol(owner, didLoad: data)
                        }
                    }
                case .finished:
                    finishNormally()
                }
            }
        }

        private struct Teardown {
            let shouldNotify: Bool
            let connection: NWConnection?
            let timeoutItem: DispatchWorkItem?
            let stream: InputStream?
        }

        private func finishNormally() {
            let teardown = lock.withLock { () -> Teardown in
                guard !finished else {
                    return Teardown(shouldNotify: false, connection: nil, timeoutItem: nil, stream: nil)
                }
                finished = true
                let result = Teardown(
                    shouldNotify: true,
                    connection: connection,
                    timeoutItem: timeoutItem,
                    stream: activeBodyStream
                )
                connection = nil
                timeoutItem = nil
                activeBodyStream = nil
                return result
            }
            teardown.timeoutItem?.cancel()
            teardown.connection?.cancel()
            teardown.stream?.close()
            if teardown.shouldNotify {
                enqueueClient { [weak owner] in
                    guard let owner else { return }
                    owner.client?.urlProtocolDidFinishLoading(owner)
                }
            }
        }

        func finishWithError(_ error: Error) {
            let teardown = lock.withLock { () -> Teardown in
                guard !finished else {
                    return Teardown(shouldNotify: false, connection: nil, timeoutItem: nil, stream: nil)
                }
                finished = true
                let result = Teardown(
                    shouldNotify: true,
                    connection: connection,
                    timeoutItem: timeoutItem,
                    stream: activeBodyStream
                )
                connection = nil
                timeoutItem = nil
                activeBodyStream = nil
                return result
            }
            teardown.timeoutItem?.cancel()
            teardown.connection?.cancel()
            teardown.stream?.close()
            if teardown.shouldNotify {
                enqueueClient { [weak owner] in
                    guard let owner else { return }
                    owner.client?.urlProtocol(owner, didFailWithError: error)
                }
            }
        }
    }

    private let driverLock = Mutex<SessionDriver?>(nil)

    static func register(on configuration: URLSessionConfiguration) {
        var classes = configuration.protocolClasses ?? []
        if !classes.contains(where: { $0 == Self.self }) {
            classes.insert(Self.self, at: 0)
            configuration.protocolClasses = classes
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        UnixSocketURL.isUnixURL(request.url)
    }

    override class func canInit(with task: URLSessionTask) -> Bool {
        UnixSocketURL.isUnixURL(task.currentRequest?.url ?? task.originalRequest?.url)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let clientThread: Thread?
        let runLoopModes: [String]
        if let currentMode = RunLoop.current.currentMode {
            clientThread = Thread.current
            let defaultMode = RunLoop.Mode.default.rawValue
            runLoopModes = currentMode.rawValue == defaultMode
                ? [defaultMode]
                : [currentMode.rawValue, defaultMode]
        } else {
            clientThread = nil
            runLoopModes = []
        }

        let newDriver = SessionDriver(
            owner: self,
            method: request.httpMethod ?? "GET",
            clientThread: clientThread,
            runLoopModes: runLoopModes
        )
        driverLock.withLock { $0 = newDriver }

        guard let url = request.url, let socketPath = UnixSocketURL.socketPath(from: url) else {
            newDriver.finishWithError(URLError(.badURL))
            return
        }
        newDriver.start(request: request, url: url, socketPath: socketPath)
    }

    override func stopLoading() {
        let current = driverLock.withLock { driver -> SessionDriver? in
            let existing = driver
            driver = nil
            return existing
        }
        current?.stop()
    }

    @objc private func runClientBlock(_ box: ClientBlockBox) {
        guard !box.driver.isDeliveryStopped else { return }
        box.block()
    }

    /// Build the HTTP/1.1 request head for a Unix socket connection.
    /// Strips hop-by-hop, compression (`Accept-Encoding`), `Expect`, and caller-supplied
    /// `Content-Length` headers, and sanitizes both header names and values.
    static func serializeRequestHead(
        _ request: URLRequest,
        url: URL,
        contentLength: Int?,
        chunked: Bool
    ) -> Data {
        let method = (request.httpMethod ?? "GET").uppercased()
        let target = requestTarget(for: url)

        var lines: [String] = [
            "\(method) \(target) HTTP/1.1",
            "Host: localhost",
            "Connection: close",
        ]

        if let headers = request.allHTTPHeaderFields {
            for (name, value) in headers {
                let sanitizedName = name
                    .replacingOccurrences(of: "\r", with: "")
                    .replacingOccurrences(of: "\n", with: "")
                    .replacingOccurrences(of: ":", with: "")
                    .trimmingCharacters(in: .whitespaces)
                guard !sanitizedName.isEmpty else { continue }
                let lower = sanitizedName.lowercased()
                if lower == "host"
                    || lower == "connection"
                    || lower == "transfer-encoding"
                    || lower == "content-length"
                    || lower == "accept-encoding"
                    || lower == "expect" {
                    continue
                }
                let sanitizedValue = value
                    .replacingOccurrences(of: "\r", with: "")
                    .replacingOccurrences(of: "\n", with: "")
                lines.append("\(sanitizedName): \(sanitizedValue)")
            }
        }

        if chunked {
            lines.append("Transfer-Encoding: chunked")
        } else if let contentLength,
                  contentLength > 0 || method == "POST" || method == "PUT" || method == "PATCH" {
            lines.append("Content-Length: \(contentLength)")
        }

        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    static func requestTarget(for url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "/"
        }
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        if let query = components.percentEncodedQuery, !query.isEmpty {
            return "\(path)?\(query)"
        }
        return path
    }

    static func mapTrustError(_ error: LocalSocketTrustError) -> URLError {
        if error.isSecurityViolation {
            return URLError(
                .serverCertificateUntrusted,
                userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]
            )
        }
        return URLError(
            .cannotConnectToHost,
            userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]
        )
    }

    static func mapNWError(_ error: NWError) -> URLError {
        if case .posix(let code) = error, code == .ETIMEDOUT {
            return URLError(.timedOut)
        }
        return URLError(
            .cannotConnectToHost,
            userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]
        )
    }
}

/// Streams file or data attachment uploads directly over an owner Unix socket
/// (`NWConnection(.unix)`) in 64 KiB chunks with exact `Content-Length`,
/// per-chunk progress reporting, and an idle timer that resets whenever bytes
/// are sent or received.
enum UnixSocketFileUploader {
    private static let chunkSize = 65_536

    static func upload(
        _ request: URLRequest,
        fromFile fileURL: URL,
        socketPath: String,
        idleTimeout: TimeInterval,
        progress: AttachmentUploadTransport.Progress?
    ) async throws -> (Data, URLResponse) {
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let fileSize = (attributes[.size] as? NSNumber)?.intValue ?? 0
        let handle = try FileHandle(forReadingFrom: fileURL)
        return try await runUpload(
            request: request,
            socketPath: socketPath,
            totalBytes: fileSize,
            source: .file(handle),
            idleTimeout: idleTimeout,
            progress: progress
        )
    }

    static func upload(
        _ request: URLRequest,
        from data: Data,
        socketPath: String,
        idleTimeout: TimeInterval,
        progress: AttachmentUploadTransport.Progress?
    ) async throws -> (Data, URLResponse) {
        return try await runUpload(
            request: request,
            socketPath: socketPath,
            totalBytes: data.count,
            source: .data(data),
            idleTimeout: idleTimeout,
            progress: progress
        )
    }

    private enum BodySource {
        case file(FileHandle)
        case data(Data)
    }

    private final class UploadSession: @unchecked Sendable {
        private let ioQueue = DispatchQueue(label: "dev.chenda.oppi.unix-upload", qos: .userInitiated)
        private let lock = NSLock()
        private let request: URLRequest
        private let url: URL
        private let socketPath: String
        private let totalBytes: Int
        private let idleTimeout: TimeInterval
        private let progress: AttachmentUploadTransport.Progress?

        private var source: BodySource?
        private var dataOffset = 0
        private var sentBytes: Int64 = 0
        private var connection: NWConnection?
        private var timeoutItem: DispatchWorkItem?
        private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        private var parser: UnixHTTPResponseParser
        private var responseHead: HTTPURLResponse?
        private var responseBody = Data()
        private var finished = false

        init(
            request: URLRequest,
            url: URL,
            socketPath: String,
            totalBytes: Int,
            source: BodySource,
            idleTimeout: TimeInterval,
            progress: AttachmentUploadTransport.Progress?
        ) {
            self.request = request
            self.url = url
            self.socketPath = socketPath
            self.totalBytes = totalBytes
            self.source = source
            self.idleTimeout = idleTimeout > 0 ? idleTimeout : AttachmentUploadTransport.idleTimeout
            self.progress = progress
            self.parser = UnixHTTPResponseParser(requestMethod: request.httpMethod ?? "PUT")
        }

        func start(continuation: CheckedContinuation<(Data, URLResponse), Error>) {
            let alreadyCancelled = lock.withLock { () -> Bool in
                if finished { return true }
                self.continuation = continuation
                return false
            }
            if alreadyCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }

            ioQueue.async { [weak self] in
                self?.begin()
            }
        }

        func cancel() {
            finish(.failure(CancellationError()))
        }

        private func resetIdleTimer() {
            let previous = lock.withLock { () -> DispatchWorkItem? in
                guard !finished else { return nil }
                let old = timeoutItem
                let item = DispatchWorkItem { [weak self] in
                    self?.finish(.failure(URLError(.timedOut)))
                }
                timeoutItem = item
                ioQueue.asyncAfter(deadline: .now() + idleTimeout, execute: item)
                return old
            }
            previous?.cancel()
        }

        private func begin() {
            guard !lock.withLock({ finished }) else { return }

            do {
                try LocalSocketTrust.verifyOwnership(socketPath: socketPath)
            } catch let trustError as LocalSocketTrustError {
                finish(.failure(UnixSocketURLProtocol.mapTrustError(trustError)))
                return
            } catch {
                finish(.failure(URLError(.cannotConnectToHost)))
                return
            }

            let headBytes = UnixSocketURLProtocol.serializeRequestHead(
                request,
                url: url,
                contentLength: totalBytes,
                chunked: false
            )
            let conn = NWConnection(to: .unix(path: socketPath), using: .tcp)
            let installed = lock.withLock { () -> Bool in
                guard !finished else { return false }
                connection = conn
                return true
            }
            guard installed else {
                conn.cancel()
                return
            }

            resetIdleTimer()

            conn.stateUpdateHandler = { [weak self] newState in
                guard let self else { return }
                switch newState {
                case .ready:
                    self.resetIdleTimer()
                    conn.send(content: headBytes, completion: .contentProcessed { [weak self] error in
                        guard let self else { return }
                        if let error {
                            self.finish(.failure(UnixSocketURLProtocol.mapNWError(error)))
                            return
                        }
                        self.resetIdleTimer()
                        self.sendNextChunk(over: conn)
                    })
                case .failed(let error):
                    self.finish(.failure(UnixSocketURLProtocol.mapNWError(error)))
                case .waiting(let error):
                    self.finish(.failure(UnixSocketURLProtocol.mapNWError(error)))
                default:
                    break
                }
            }
            conn.start(queue: ioQueue)
        }

        private func sendNextChunk(over conn: NWConnection) {
            guard !lock.withLock({ finished }) else { return }

            let nextChunk: Data
            do {
                nextChunk = try readNextChunk()
            } catch {
                finish(.failure(error))
                return
            }

            if nextChunk.isEmpty {
                closeSource()
                receiveNext(over: conn)
                return
            }

            let chunkCount = Int64(nextChunk.count)
            conn.send(content: nextChunk, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error {
                    self.finish(.failure(UnixSocketURLProtocol.mapNWError(error)))
                    return
                }
                self.resetIdleTimer()
                let totalSent = self.lock.withLock { () -> Int64 in
                    self.sentBytes += chunkCount
                    return self.sentBytes
                }
                self.progress?(totalSent, Int64(self.totalBytes))
                self.sendNextChunk(over: conn)
            })
        }

        private func readNextChunk() throws -> Data {
            switch lock.withLock({ source }) {
            case .file(let handle):
                return try handle.read(upToCount: UnixSocketFileUploader.chunkSize) ?? Data()
            case .data(let data):
                guard dataOffset < data.count else { return Data() }
                let end = min(dataOffset + UnixSocketFileUploader.chunkSize, data.count)
                let slice = data.subdata(in: dataOffset..<end)
                dataOffset = end
                return slice
            case nil:
                return Data()
            }
        }

        private func closeSource() {
            let current = lock.withLock { () -> BodySource? in
                let s = source
                source = nil
                return s
            }
            if case .file(let handle) = current {
                try? handle.close()
            }
        }

        private func receiveNext(over conn: NWConnection) {
            guard !lock.withLock({ finished }) else { return }
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
                guard let self else { return }
                if let error {
                    self.finish(.failure(UnixSocketURLProtocol.mapNWError(error)))
                    return
                }
                do {
                    if let content, !content.isEmpty {
                        self.resetIdleTimer()
                        let events = try self.parser.feed(content)
                        if self.handleEvents(events) { return }
                    }
                    if isComplete {
                        let events = try self.parser.finishEOF()
                        if self.handleEvents(events) { return }
                        self.finish(.failure(URLError(.badServerResponse)))
                        return
                    }
                    self.receiveNext(over: conn)
                } catch {
                    self.finish(.failure(URLError(.badServerResponse)))
                }
            }
        }

        private func handleEvents(_ events: [UnixHTTPResponseParser.StepResult]) -> Bool {
            for event in events {
                switch event {
                case .head(let head):
                    responseHead = HTTPURLResponse(
                        url: url,
                        statusCode: head.statusCode,
                        httpVersion: "HTTP/1.1",
                        headerFields: head.headers
                    )
                case .body(let chunk):
                    responseBody.append(chunk)
                case .finished:
                    if let responseHead {
                        finish(.success((responseBody, responseHead)))
                    } else {
                        finish(.failure(URLError(.badServerResponse)))
                    }
                    return true
                }
            }
            return false
        }

        private struct UploadTeardown {
            let continuation: CheckedContinuation<(Data, URLResponse), Error>?
            let connection: NWConnection?
            let timeoutItem: DispatchWorkItem?
            let source: BodySource?
        }

        private func finish(_ result: Result<(Data, URLResponse), Error>) {
            let teardown = lock.withLock { () -> UploadTeardown in
                guard !finished else {
                    return UploadTeardown(continuation: nil, connection: nil, timeoutItem: nil, source: nil)
                }
                finished = true
                let out = UploadTeardown(
                    continuation: continuation,
                    connection: connection,
                    timeoutItem: timeoutItem,
                    source: source
                )
                continuation = nil
                connection = nil
                timeoutItem = nil
                source = nil
                return out
            }
            teardown.timeoutItem?.cancel()
            teardown.connection?.cancel()
            if case .file(let handle) = teardown.source {
                // Close on ioQueue so an in-flight readNextChunk finishes first.
                ioQueue.async { try? handle.close() }
            }
            teardown.continuation?.resume(with: result)
        }
    }

    private static func runUpload(
        request: URLRequest,
        socketPath: String,
        totalBytes: Int,
        source: BodySource,
        idleTimeout: TimeInterval,
        progress: AttachmentUploadTransport.Progress?
    ) async throws -> (Data, URLResponse) {
        guard let url = request.url else {
            if case .file(let handle) = source { try? handle.close() }
            throw URLError(.badURL)
        }
        let uploadSession = UploadSession(
            request: request,
            url: url,
            socketPath: socketPath,
            totalBytes: totalBytes,
            source: source,
            idleTimeout: idleTimeout,
            progress: progress
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                uploadSession.start(continuation: continuation)
            }
        } onCancel: {
            uploadSession.cancel()
        }
    }
}
